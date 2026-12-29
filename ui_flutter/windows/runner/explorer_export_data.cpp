#include "explorer_export_data.h"

#include <ole2.h>
#include <shldisp.h>  // IDataObjectAsyncCapability (MSVC SDK and MinGW ship it here)
#include <shlobj.h>

#include <algorithm>
#include <atomic>
#include <cstddef>
#include <cstring>
#include <cwchar>
#include <memory>
#include <mutex>
#include <string>

namespace hspterm {
namespace {
// STGMEDIUM carries its payload in ONE union: hBitmap/hGlobal/pstm/pstg share
// the same storage. "Clearing the other member" after handing over the real
// one therefore nulls the payload the shell receives —GetData returned S_OK
// with a NULL FILEDESCRIPTORW HGLOBAL and a NULL FILECONTENTS IStream, which
// Explorer took as a failed copy ("cancelled, 0 B", nothing ever pulled).
// The compile-time alias check keeps that mistake from coming back.
static_assert(offsetof(STGMEDIUM, hGlobal) == offsetof(STGMEDIUM, pstm),
              "STGMEDIUM payload members alias; never assign a second member");

// Equivalent of wcsncpy without the MSVC deprecation warning: copies at
// most count wide characters and zero-fills the remainder of dst.
void copy_wide(wchar_t* dst, const wchar_t* src, size_t count) {
  size_t n = 0;
  for (; n < count && src[n]; ++n) dst[n] = src[n];
  for (; n < count; ++n) dst[n] = L'\0';
}

// Largest single pull per IStream::Read. A short read is legal and keeps one
// chunk per Dart round trip; the whole file is never buffered here.
constexpr uint32_t kChunk = 64 * 1024;
constexpr size_t kMaxDescriptors = 32768;
constexpr size_t kMaxNameUnits = 259;
// The watch window polls the end facts (explorer_export_timing.h) while the
// shell may still pull after DoDragDrop; a posted check wakes it at once.
constexpr wchar_t kWatchClass[] = L"HSPTermExplorerExportDelivery";
constexpr UINT_PTR kWatchTimerId = 1;
constexpr UINT kWatchIntervalMs = 250;
constexpr UINT kCheckMessage = WM_APP + 0x31;
// Progress is traced every 64 reads (4 MiB) per stream; milestones always.
constexpr uint32_t kProgressEveryReads = 64;

UINT DescriptorFormat() {
  static const UINT format = RegisterClipboardFormatW(CFSTR_FILEDESCRIPTORW);
  return format;
}
UINT ContentsFormat() {
  static const UINT format = RegisterClipboardFormatW(CFSTR_FILECONTENTS);
  return format;
}
UINT PerformedEffectFormat() {
  static const UINT format = RegisterClipboardFormatW(CFSTR_PERFORMEDDROPEFFECT);
  return format;
}
UINT LogicalPerformedEffectFormat() {
  static const UINT format = RegisterClipboardFormatW(CFSTR_LOGICALPERFORMEDDROPEFFECT);
  return format;
}
UINT PasteSucceededFormat() {
  static const UINT format = RegisterClipboardFormatW(CFSTR_PASTESUCCEEDED);
  return format;
}

// Fixed word for a clipboard format in the diagnostics (no names, no
// paths): the five this object answers, or "other" with the raw id.
enum class FormatKind : uint8_t {
  Descriptors,
  Contents,
  Performed,
  LogicalPerformed,
  PasteSucceeded,
  Other
};
FormatKind KindOf(UINT format) {
  if (format == DescriptorFormat()) return FormatKind::Descriptors;
  if (format == ContentsFormat()) return FormatKind::Contents;
  if (format == PerformedEffectFormat()) return FormatKind::Performed;
  if (format == LogicalPerformedEffectFormat()) return FormatKind::LogicalPerformed;
  if (format == PasteSucceededFormat()) return FormatKind::PasteSucceeded;
  return FormatKind::Other;
}

// The aspects this object answers for its two file formats. The shell asks
// with DVASPECT_CONTENT, but its copy engine may also tag the very same
// request DVASPECT_COPY (Shlobj.h: "the format represents a copy of the
// data"): a user log showed the copy engine's CFSTR_FILECONTENTS request
// (tymed 13 = HGLOBAL|ISTREAM|ISTORAGE, lindex 0) answered DV_E_DVASPECT,
// after which EndOperation failed with that HRESULT and nothing was ever
// pulled. DVASPECT_LINK (a shortcut to the data, which this object cannot
// be) and DVASPECT_SHORTNAME (CF_HDROP only) stay refused.
bool SupportedAspect(DWORD aspect) {
  return aspect == DVASPECT_CONTENT || aspect == DVASPECT_COPY;
}

// What a refused descriptor/contents request carried, for one trace line:
// the tymed mask with dwAspect above it (bytes = dwAspect << 8 | tymed), so
// the next log names both members the shell sent instead of leaving the
// refused one to guess at.
uint64_t RefusedBytes(DWORD aspect, DWORD tymed) {
  return (static_cast<uint64_t>(aspect) << 8) | (tymed & 0xffu);
}

// The file a CFSTR_FILECONTENTS request names: the shell addresses file i
// with lindex = i, and -1 (what the enumerator advertises) is the first file
// like 0. False for any other negative value or an index past the group.
bool ResolveIndex(LONG lindex, size_t count, size_t& index) {
  if (lindex < -1) return false;
  const size_t candidate = lindex == -1 ? 0 : static_cast<size_t>(lindex);
  if (candidate >= count) return false;
  index = candidate;
  return true;
}

class DataObject;

// State of one drag shared by the data object and every stream it handed out.
// All access is on the OLE STA thread (Flutter's platform thread): COM calls
// arrive through its message loop, and the watch window's messages too.
struct Shared final : std::enable_shared_from_this<Shared>, VirtualDelivery {
  std::vector<VirtualFileDescriptor> files;
  OpenStream open;
  ReadStream read;
  CloseStream close;
  std::function<bool()> cancel_requested;
  std::function<void(const VirtualDragReport&)> on_finished;
  Trace trace;

  std::vector<std::atomic<uint64_t>> delivered;
  std::atomic<uint32_t> errors{0};
  std::atomic<uint32_t> next_stream{1};
  std::atomic<uint32_t> streams_opened{0};
  std::atomic<uint32_t> read_calls{0};
  std::atomic<int> live_streams{0};
  std::atomic<int> active_reads{0};
  std::atomic<bool> cancel{false};
  std::atomic<bool> drag_returned{false};
  std::atomic<bool> done{false};
  std::atomic<bool> end_operation{false};
  // Asynchronous extraction is supported unconditionally: the shell reads
  // on its copy thread after Drop returned, EndOperation is its "done".
  std::atomic<bool> async_mode{true};
  std::atomic<bool> operation_started{false};
  std::atomic<HRESULT> end_hr{S_FALSE};
  std::atomic<DWORD> end_effects{DROPEFFECT_NONE};
  std::atomic<DWORD> drop_effect{DROPEFFECT_NONE};
  std::atomic<DWORD> performed_effect{DROPEFFECT_NONE};
  std::atomic<bool> performed_set{false};
  // The shell accepted the drop and then reported DROPEFFECT_NONE: it
  // aborted its own copy and reads nothing more.
  std::atomic<bool> shell_aborted{false};
  std::atomic<bool> dropped{false};
  std::atomic<DWORD> started_at{0};
  std::atomic<DWORD> returned_at{0};
  std::atomic<DWORD> finished_at{0};
  std::atomic<DWORD> last_activity{0};
  std::atomic<DWORD> first_accept_at{0};
  std::atomic<DWORD> first_read_at{0};
  std::atomic<DeliveryEnd> end_kind{DeliveryEnd::NotYet};
  // The data object is kept alive past DoDragDrop so the shell can keep
  // pulling; this is the only reference this code owns, released in Finish.
  DataObject* object = nullptr;
  HWND watch = nullptr;

  explicit Shared(std::vector<VirtualFileDescriptor> descriptors, Trace sink)
      : files(std::move(descriptors)), trace(std::move(sink)), delivered(files.size()) {}
  ~Shared() {
    // Finish() stops it; only a delivery dropped before any finalization
    // (engine gone during the gesture) still owns one here.
    StopWatching();
  }

  void Touch() { last_activity = GetTickCount(); }

  // Numbers and fixed words only; `ms` (since the drag started) is stamped
  // here, `duration_ms` is the step's own latency when it has one.
  void Note(const std::string& stage, int32_t index = -1, uint32_t stream = 0,
             HRESULT hr = S_OK, uint64_t bytes = 0, DWORD duration_ms = 0,
             uint32_t count = 0, DWORD effect = DROPEFFECT_NONE) {
    if (!trace) return;
    VirtualDragTrace record;
    record.stage = stage;
    record.index = index;
    record.stream = stream;
    record.hr = hr;
    record.ms = GetTickCount() - started_at.load();
    record.duration_ms = duration_ms;
    record.bytes = bytes;
    record.count = count;
    record.effect = effect;
    trace(record);
  }

  int ExternalRefs() const;  // defined after DataObject

  bool AllDelivered() const {
    for (size_t i = 0; i < files.size(); ++i) {
      if (delivered[i].load() < files[i].bytes) return false;
    }
    return true;
  }

  uint64_t TotalDelivered(const VirtualDragReport& report) const {
    uint64_t total = 0;
    for (uint64_t bytes : report.delivered) total += bytes;
    return total;
  }

  VirtualDragReport Snapshot() const {
    VirtualDragReport report;
    report.dropped = dropped.load();
    report.errors = errors.load();
    report.effect = performed_set.load() ? performed_effect.load() : drop_effect.load();
    report.delivered.resize(files.size());
    for (size_t i = 0; i < files.size(); ++i) report.delivered[i] = delivered[i].load();
    report.all_delivered = AllDelivered();
    report.end = end_kind.load();
    report.async_mode = async_mode.load();
    report.end_hr = end_hr.load();
    report.end_effects = end_effects.load();
    report.streams = streams_opened.load();
    report.read_calls = read_calls.load();
    const DWORD start = started_at.load();
    report.gesture_ms = returned_at.load() ? returned_at.load() - start : 0;
    report.first_accept_ms = first_accept_at.load() ? first_accept_at.load() - start : 0;
    report.first_read_ms = first_read_at.load() ? first_read_at.load() - start : 0;
    report.total_ms = (finished_at.load() ? finished_at.load() : GetTickCount()) - start;
    return report;
  }

  DeliveryFacts Facts() const {
    DeliveryFacts facts;
    facts.drag_returned = drag_returned.load();
    facts.end_operation = end_operation.load();
    facts.cancel_requested = cancel.load() || (cancel_requested && cancel_requested());
    facts.shell_aborted = shell_aborted.load();
    facts.all_delivered = AllDelivered();
    facts.performed_reported = performed_set.load();
    facts.live_streams = live_streams.load();
    facts.active_reads = active_reads.load();
    facts.external_refs = ExternalRefs();
    facts.streams_opened = streams_opened.load();
    facts.now_ms = GetTickCount();
    facts.returned_at_ms = returned_at.load();
    facts.last_activity_ms = last_activity.load();
    return facts;
  }

  // Every caller holds a shared_ptr (watch window handler, Abort, or the
  // gesture's own stack): Finish may drop the last other owner.
  void MaybeFinish() {
    if (done.load()) return;
    const DeliveryEnd end = DecideDeliveryEnd(Facts());
    if (end == DeliveryEnd::NotYet) return;
    Finish(end);
  }

  void Finish(DeliveryEnd end);  // defined after DataObject

  // VirtualDelivery: the window is closing or the queue asked to stop.
  void Abort() override {
    cancel = true;
    if (!drag_returned.load()) {
      // QueryContinueDrag ends the gesture; RunVirtualFileDrag's tail runs
      // the first check right after it returns.
      RequestCheck();
      return;
    }
    auto keep = shared_from_this();
    MaybeFinish();
  }

  bool finished() const override { return done.load(); }

  void RequestCheck() {
    if (watch) PostMessageW(watch, kCheckMessage, 0, 0);
  }

  // Destroys the watch window; a stale posted check can then no longer reach
  // this object (posted messages of a destroyed window are discarded).
  void StopWatching() {
    if (!watch) return;
    KillTimer(watch, kWatchTimerId);
    SetWindowLongPtrW(watch, GWLP_USERDATA, 0);
    DestroyWindow(watch);
    watch = nullptr;
  }

  // After DoDragDrop returned: poll the end facts on this thread.
  bool StartWatching() {
    if (watch) return true;
    if (!EnsureWatchClass()) return false;
    watch = CreateWindowExW(0, kWatchClass, L"", 0, 0, 0, 0, 0, HWND_MESSAGE, nullptr,
                            GetModuleHandleW(nullptr), this);
    if (!watch) return false;
    if (!SetTimer(watch, kWatchTimerId, kWatchIntervalMs, nullptr)) {
      DestroyWindow(watch);
      watch = nullptr;
      return false;
    }
    return true;
  }

 private:
  static bool EnsureWatchClass() {
    static std::once_flag once;
    static bool registered = false;
    std::call_once(once, [] {
      WNDCLASSEXW wc;
      std::memset(&wc, 0, sizeof(wc));
      wc.cbSize = sizeof(wc);
      wc.lpfnWndProc = &Shared::WatchProc;
      wc.hInstance = GetModuleHandleW(nullptr);
      wc.lpszClassName = kWatchClass;
      registered = RegisterClassExW(&wc) != 0;
    });
    return registered;
  }

  static LRESULT CALLBACK WatchProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
    Shared* self = reinterpret_cast<Shared*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (message == WM_NCCREATE) {
      self = static_cast<Shared*>(static_cast<const CREATESTRUCTW*>(
                                      reinterpret_cast<void*>(lparam))->lpCreateParams);
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    if (!self) return DefWindowProcW(hwnd, message, wparam, lparam);
    if (message == kCheckMessage || message == WM_TIMER) {
      auto keep = self->shared_from_this();
      self->MaybeFinish();
      return 0;
    }
    return DefWindowProcW(hwnd, message, wparam, lparam);
  }
};

// One ISequentialStream/IStream per FILECONTENTS request. GetData hands it
// out at once; the first Read opens the source (blocking, bounded, in a
// nested message pump until Dart answers) and every Read pulls one chunk.
class StreamReader final : public IStream {
 public:
  StreamReader(std::shared_ptr<Shared> shared, size_t index, uint32_t stream)
      : shared_(std::move(shared)), index_(index), stream_(stream), size_(shared_->files[index].bytes) {
    shared_->live_streams.fetch_add(1);
  }
  ~StreamReader() {
    if (shared_->close) shared_->close(stream_, static_cast<uint32_t>(index_));
    shared_->live_streams.fetch_sub(1);
    const uint64_t bytes = shared_->delivered[index_].load();
    // Every release is traced: the order of stream releases against
    // EndOperation and the performed effect is what tells how the shell
    // finished (the partial note alone did not show a complete release).
    shared_->Note("stream_released", static_cast<int32_t>(index_), stream_, S_OK, bytes);
    if (bytes < size_) shared_->Note("stream_partial", static_cast<int32_t>(index_), stream_, S_OK, bytes);
    shared_->Touch();
    shared_->RequestCheck();
  }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** value) override {
    if (!value) return E_POINTER;
    *value = nullptr;
    if (IsEqualIID(iid, IID_IUnknown) || IsEqualIID(iid, IID_ISequentialStream)) {
      *value = static_cast<ISequentialStream*>(this);
    } else if (IsEqualIID(iid, IID_IStream)) {
      *value = static_cast<IStream*>(this);
    } else {
      return E_NOINTERFACE;
    }
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++references_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG left = --references_;
    if (!left) delete this;
    return left;
  }

  HRESULT STDMETHODCALLTYPE Read(void* target, ULONG capacity, ULONG* read) override {
    if (read) *read = 0;
    if (!target) return capacity ? E_POINTER : S_OK;
    if (capacity == 0) return S_OK;
    if (dead_ || shared_->done.load()) return E_FAIL;  // this stream or the delivery is over
    if (position_ >= size_) {
      shared_->Touch();
      return S_FALSE;  // EOF; an empty file never opens a source
    }
    const uint64_t remaining = size_ - position_;
    const uint32_t length = static_cast<uint32_t>((std::min)((uint64_t)kChunk, (std::min)((uint64_t)capacity, remaining)));
    // All calls arrive on this STA thread, but the nested pump below can
    // dispatch another incoming call. A second Read on the SAME stream would
    // interleave positional state; refuse it rather than wait on ourselves
    // (the outer frame cannot resume until this one returns).
    if (busy_.exchange(true)) {
      shared_->errors.fetch_add(1);
      shared_->Note("read_reentered", static_cast<int32_t>(index_), stream_, E_FAIL);
      return E_FAIL;
    }
    shared_->active_reads.fetch_add(1);
    struct Guard {
      std::atomic<bool>& busy;
      std::atomic<int>& active;
      ~Guard() {
        active.fetch_sub(1);
        busy.store(false);
      }
    } guard{busy_, shared_->active_reads};
    shared_->Touch();
    if (shared_->first_read_at.load() == 0) {
      shared_->first_read_at = GetTickCount();
      shared_->Note("first_read", static_cast<int32_t>(index_), stream_);
    }
    if (!opened_) {
      // Lazy open: the source handle is acquired on the shell's first pull,
      // not in GetData, so the drop itself never waits on Dart.
      std::wstring error;
      const DWORD begun = GetTickCount();
      const bool ok = shared_->open && shared_->open(static_cast<uint32_t>(index_), stream_, error);
      shared_->Note(ok ? "stream_opened" : "stream_open_failed", static_cast<int32_t>(index_),
                     stream_, ok ? S_OK : E_FAIL, 0, GetTickCount() - begun);
      if (!ok) {
        dead_ = true;
        shared_->errors.fetch_add(1);
        return E_FAIL;
      }
      opened_ = true;
    }
    std::vector<unsigned char> bytes;
    std::wstring error;
    const DWORD begun = GetTickCount();
    const bool ok = shared_->read && shared_->read(stream_, static_cast<uint32_t>(index_), position_,
                                                   length, bytes, error);
    if (!ok || bytes.empty() || bytes.size() > length) {
      dead_ = true;
      shared_->errors.fetch_add(1);
      shared_->Note("read_failed", static_cast<int32_t>(index_), stream_, E_FAIL, position_,
                     GetTickCount() - begun);
      return E_FAIL;
    }
    std::memcpy(target, bytes.data(), bytes.size());
    position_ += bytes.size();
    uint64_t known = shared_->delivered[index_].load();
    while (position_ > known && !shared_->delivered[index_].compare_exchange_weak(known, position_)) {
    }
    const uint32_t calls = shared_->read_calls.fetch_add(1) + 1;
    if (position_ >= size_) {
      shared_->Note("stream_eof", static_cast<int32_t>(index_), stream_, S_OK, position_,
                     GetTickCount() - begun);
    } else if (calls % kProgressEveryReads == 1) {
      shared_->Note("read_progress", static_cast<int32_t>(index_), stream_, S_OK, position_,
                     GetTickCount() - begun, calls);
    }
    shared_->Touch();
    if (read) *read = static_cast<ULONG>(bytes.size());
    // S_FALSE means "the end of the stream has been reached", not "fewer
    // bytes than asked": a short read at the 64 KiB chunk boundary with a
    // larger buffer is NOT the end, and a copy engine that stops on S_FALSE
    // would truncate the file at the first chunk. S_FALSE only once this read
    // ran into EOF; the next Read then reports 0 bytes with S_FALSE.
    return position_ >= size_ ? S_FALSE : S_OK;
  }
  HRESULT STDMETHODCALLTYPE Write(const void*, ULONG, ULONG* written) override {
    if (written) *written = 0;
    return STG_E_ACCESSDENIED;  // A drag-out never modifies the source.
  }
  // The shell's copy engine may copy a FILECONTENTS stream through
  // CopyTo rather than its own Read/Write loop; E_NOTIMPL here failed such
  // copies. Implemented as bounded Read/Write chunks; S_FALSE when the
  // stream ended before `count` bytes (count 0 = copy to EOF).
  HRESULT STDMETHODCALLTYPE CopyTo(IStream* destination, ULARGE_INTEGER count, ULARGE_INTEGER* read,
                                   ULARGE_INTEGER* written) override {
    if (!destination) return STG_E_INVALIDPOINTER;
    if (read) read->QuadPart = 0;
    if (written) written->QuadPart = 0;
    if (dead_ || shared_->done.load()) return E_FAIL;
    std::vector<unsigned char> buffer(kChunk);
    uint64_t total = 0;
    for (;;) {
      const uint64_t wanted =
          count.QuadPart != 0 ? (std::min)(static_cast<uint64_t>(kChunk), count.QuadPart - total)
                              : kChunk;
      ULONG got = 0;
      const HRESULT pulled = Read(buffer.data(), static_cast<ULONG>(wanted), &got);
      if (FAILED(pulled)) return pulled;
      if (got == 0) break;  // EOF
      ULONG put = 0;
      const HRESULT stored = destination->Write(buffer.data(), got, &put);
      if (FAILED(stored)) return stored;
      total += put;
      if (read) read->QuadPart = total;
      if (written) written->QuadPart = total;
      if (put < got) return STG_E_MEDIUMFULL;
      if (count.QuadPart != 0 && total >= count.QuadPart) return S_OK;
    }
    // Ran into EOF: complete only when everything asked for was copied.
    return count.QuadPart != 0 && total < count.QuadPart ? S_FALSE : S_OK;
  }
  HRESULT STDMETHODCALLTYPE Seek(LARGE_INTEGER distance, DWORD origin, ULARGE_INTEGER* position) override {
    uint64_t base;
    switch (origin) {
      case STREAM_SEEK_SET: base = 0; break;
      case STREAM_SEEK_CUR: base = position_; break;
      case STREAM_SEEK_END: base = size_; break;
      default: return STG_E_INVALIDFUNCTION;
    }
    const int64_t target = static_cast<int64_t>(base) + distance.QuadPart;
    if (target < 0) return STG_E_INVALIDFUNCTION;
    position_ = static_cast<uint64_t>(target);
    if (position) position->QuadPart = position_;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE Stat(STATSTG* stat, DWORD flag) override {
    if (!stat) return STG_E_INVALIDPOINTER;
    std::memset(stat, 0, sizeof(*stat));
    stat->type = STGTY_STREAM;
    stat->cbSize.QuadPart = static_cast<ULONGLONG>(size_);
    stat->grfMode = STGM_READ;
    stat->grfLocksSupported = 0;
    if (!(flag & STATFLAG_NONAME)) {
      const std::wstring& name = shared_->files[index_].name;
      stat->pwcsName = static_cast<LPOLESTR>(CoTaskMemAlloc((name.size() + 1) * sizeof(wchar_t)));
      if (!stat->pwcsName) return E_OUTOFMEMORY;
      std::memcpy(stat->pwcsName, name.c_str(), (name.size() + 1) * sizeof(wchar_t));
    }
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE SetSize(ULARGE_INTEGER) override { return STG_E_ACCESSDENIED; }
  HRESULT STDMETHODCALLTYPE Commit(DWORD) override { return S_OK; }
  HRESULT STDMETHODCALLTYPE Revert() override { return S_OK; }
  HRESULT STDMETHODCALLTYPE LockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override {
    return STG_E_INVALIDFUNCTION;
  }
  HRESULT STDMETHODCALLTYPE UnlockRegion(ULARGE_INTEGER, ULARGE_INTEGER, DWORD) override {
    return STG_E_INVALIDFUNCTION;
  }
  HRESULT STDMETHODCALLTYPE Clone(IStream** copy) override {
    if (copy) *copy = nullptr;
    return E_NOTIMPL;
  }

 private:
  std::atomic<ULONG> references_{1};
  std::atomic<bool> busy_{false};
  bool opened_ = false;  // source acquired on the first Read
  bool dead_ = false;    // a failed open/read; later Reads fail at once
  std::shared_ptr<Shared> shared_;
  const size_t index_;
  const uint32_t stream_;
  const uint64_t size_;
  uint64_t position_ = 0;
};


class DataObject final : public IDataObject, public IDropSource, public IDataObjectAsyncCapability {
 public:
  explicit DataObject(std::shared_ptr<Shared> shared) : shared_(std::move(shared)) {}
  ~DataObject() {
    // Nobody holds the object any more, not even this process: the shell
    // released it long ago or Finish let it go.
    shared_->RequestCheck();
  }

  ULONG references() const { return references_.load(); }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** value) override {
    if (!value) return E_POINTER;
    *value = nullptr;
    if (IsEqualIID(iid, IID_IUnknown) || IsEqualIID(iid, IID_IDataObject)) {
      *value = static_cast<IDataObject*>(this);
    } else if (IsEqualIID(iid, IID_IDropSource)) {
      *value = static_cast<IDropSource*>(this);
    } else if (IsEqualIID(iid, IID_IDataObjectAsyncCapability)) {
      // The target asking for this is what decides whether it pulls after
      // Drop returned; traced so a log shows whether Explorer negotiated
      // the asynchronous protocol at all.
      if (!async_queried_.exchange(true)) shared_->Note("async_queried");
      *value = static_cast<IDataObjectAsyncCapability*>(this);
    } else {
      return E_NOINTERFACE;
    }
    AddRef();
    return S_OK;
  }
  ULONG STDMETHODCALLTYPE AddRef() override { return ++references_; }
  ULONG STDMETHODCALLTYPE Release() override {
    const ULONG left = --references_;
    if (!left) {
      delete this;
      return 0;
    }
    // Only this process' own reference remains: the shell let go.
    if (left == 1) shared_->RequestCheck();
    return left;
  }

  // IDataObject
  HRESULT STDMETHODCALLTYPE GetData(FORMATETC* format, STGMEDIUM* medium) override {
    if (!format || !medium) return E_POINTER;
    const FormatKind kind = KindOf(format->cfFormat);
    // Each refusal names the one member that failed — aspect, then tymed,
    // then index — with the HRESULT that belongs to it, and the line carries
    // both dwAspect and tymed (RefusedBytes) so a log shows the request.
    const uint64_t refused = RefusedBytes(format->dwAspect, format->tymed);
    if (kind == FormatKind::Descriptors) {
      if (!SupportedAspect(format->dwAspect)) {
        shared_->Note("get_rejected", format->lindex, 0, DV_E_DVASPECT, refused, 0, format->cfFormat);
        return DV_E_DVASPECT;
      }
      // Any tymed that includes HGLOBAL is served as HGLOBAL; the group is
      // not tied to one lindex, so none is required here.
      if (!(format->tymed & TYMED_HGLOBAL)) {
        shared_->Note("get_rejected", format->lindex, 0, DV_E_TYMED, refused, 0, format->cfFormat);
        return DV_E_TYMED;
      }
      if (!descriptors_served_.exchange(true)) {
        shared_->Note("descriptors_served", -1, 0, S_OK, 0, 0, static_cast<uint32_t>(shared_->files.size()));
      }
      shared_->Touch();
      // Every call is traced: the order of the shell's descriptor reads
      // against the gesture (hover, drop, copy thread) is diagnostic.
      shared_->Note("get_descriptors", -1, 0, S_OK, refused, 0, static_cast<uint32_t>(shared_->files.size()));
      return Descriptors(format, medium);
    }
    if (kind == FormatKind::Contents) {
      if (!SupportedAspect(format->dwAspect)) {
        shared_->Note("get_rejected", format->lindex, 0, DV_E_DVASPECT, refused, 0, format->cfFormat);
        return DV_E_DVASPECT;
      }
      // The shell asks with every mechanism it can take (HGLOBAL | ISTREAM |
      // ISTORAGE) and lets the source choose; ISTREAM anywhere in the mask
      // is enough, and the medium then says ISTREAM.
      if (!(format->tymed & TYMED_ISTREAM)) {
        shared_->Note("get_rejected", format->lindex, 0, DV_E_TYMED, refused, 0, format->cfFormat);
        return DV_E_TYMED;
      }
      size_t index;
      if (!ResolveIndex(format->lindex, shared_->files.size(), index)) {
        shared_->Note("get_rejected", format->lindex, 0, DV_E_LINDEX, refused, 0, format->cfFormat);
        return DV_E_LINDEX;
      }
      if (shared_->done.load()) {  // the delivery is final; nothing is served any more
        shared_->Note("get_rejected", format->lindex, 0, E_FAIL, refused, 0, format->cfFormat);
        return E_FAIL;
      }
      if (shared_->files[index].directory) {  // a folder has no contents stream
        shared_->Note("get_rejected", format->lindex, 0, E_FAIL, refused, 0, format->cfFormat);
        return E_FAIL;
      }
      const uint32_t stream = shared_->next_stream.fetch_add(1);
      // No Dart round trip here: Explorer calls this on its drop thread and
      // expects an answer at once. The stream opens its source on first Read.
      auto* reader = new StreamReader(shared_, index, stream);
      shared_->streams_opened.fetch_add(1);
      shared_->Touch();
      shared_->Note("stream_handled", static_cast<int32_t>(index), stream, S_OK, refused);
      medium->tymed = TYMED_ISTREAM;
      // ReleaseStgMedium releases it; that is the end signal. pstm is the
      // STGMEDIUM union payload: nothing else may be assigned after it.
      medium->pstm = reader;
      medium->pUnkForRelease = nullptr;
      return S_OK;
    }
    if (!rejected_other_.exchange(true)) {
      shared_->Note("get_rejected", format->lindex, 0, DV_E_FORMATETC, format->tymed, 0, format->cfFormat);
    }
    return DV_E_FORMATETC;
  }
  HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override {
    return DATA_E_FORMATETC;
  }
  HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* format) override {
    if (!format) return E_POINTER;
    const FormatKind kind = KindOf(format->cfFormat);
    // The first query per format is what places the shell's interest on the
    // timeline (before the first GiveFeedback, after the drop, ...); later
    // ones repeat every DragOver and are not traced.
    switch (kind) {
      case FormatKind::Descriptors:
        if (!queried_descriptors_.exchange(true)) shared_->Note("query_descriptors", format->lindex, 0, S_OK, RefusedBytes(format->dwAspect, format->tymed));
        break;
      case FormatKind::Contents:
        if (!queried_contents_.exchange(true)) shared_->Note("query_contents", format->lindex, 0, S_OK, RefusedBytes(format->dwAspect, format->tymed));
        break;
      default:
        if (!queried_other_.exchange(true)) shared_->Note("query_other", format->lindex, 0, S_OK, format->tymed, 0, format->cfFormat);
        break;
    }
    if (!queried_.exchange(true)) shared_->Note("first_query");
    // A format this object does not carry is DV_E_FORMATETC whatever its
    // other members say; aspect, tymed and index only refine a format that
    // is offered, each with its own code.
    if (kind != FormatKind::Descriptors && kind != FormatKind::Contents) return DV_E_FORMATETC;
    if (!SupportedAspect(format->dwAspect)) return DV_E_DVASPECT;
    if (kind == FormatKind::Descriptors) {
      if (!(format->tymed & TYMED_HGLOBAL)) return DV_E_TYMED;
      return format->lindex == -1 || format->lindex == 0 ? S_OK : DV_E_LINDEX;
    }
    if (!(format->tymed & TYMED_ISTREAM)) return DV_E_TYMED;
    size_t index;
    return ResolveIndex(format->lindex, shared_->files.size(), index) ? S_OK : DV_E_LINDEX;
  }
  HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*, FORMATETC*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE SetData(FORMATETC* format, STGMEDIUM* medium, BOOL release) override {
    if (!format || !medium) return E_POINTER;
    const FormatKind kind = KindOf(format->cfFormat);
    if (kind != FormatKind::Performed && kind != FormatKind::LogicalPerformed &&
        kind != FormatKind::PasteSucceeded) {
      // The shell may push its own formats (drag image bits, drop context);
      // the first one is traced, repeats are not.
      if (!set_other_.exchange(true)) {
        shared_->Note("set_other", -1, 0, E_NOTIMPL, 0, 0, format->cfFormat);
      }
      return E_NOTIMPL;
    }
    // Explorer reports what it really did here (NONE when the user cancels
    // its copy dialog or the copy fails). All three formats carry one DWORD
    // in an HGLOBAL; a mask that includes HGLOBAL is served as HGLOBAL.
    if (!(format->tymed & TYMED_HGLOBAL) || !medium->hGlobal) {
      shared_->Note("set_rejected", -1, 0, DV_E_TYMED, format->tymed, 0, format->cfFormat);
      return DV_E_TYMED;
    }
    const auto* effect = static_cast<const DWORD*>(GlobalLock(medium->hGlobal));
    if (!effect) return E_FAIL;
    const DWORD value = *effect;
    GlobalUnlock(medium->hGlobal);
    if (kind == FormatKind::Performed) {
      shared_->performed_effect = value;
      shared_->performed_set = true;
      shared_->Note("performed_effect", -1, 0, S_OK, 0, 0, 0, value);
      // An accepted drop followed by "performed NONE" is the shell's explicit
      // abort of its own copy (its dialog cancelled, or the copy failed):
      // nothing more is read, so the delivery is final once the Read being
      // served has returned instead of waiting for a release that may be
      // late or never come.
      if (value == DROPEFFECT_NONE && shared_->dropped.load() && !shared_->end_operation.load()) {
        shared_->shell_aborted = true;
        shared_->Note("shell_aborted");
        shared_->RequestCheck();
      }
    } else if (kind == FormatKind::LogicalPerformed) {
      shared_->Note("logical_performed_effect", -1, 0, S_OK, 0, 0, 0, value);
    } else {
      // CFSTR_PASTESUCCEEDED is the target's notice that a delete-on-paste
      // (a cut) succeeded and the source may delete its original. This
      // object only ever offers copies (DoDragDrop allows DROPEFFECT_COPY,
      // no CFSTR_PREFERREDDROPEFFECT), so there is nothing to delete; the
      // value is recorded so a log shows whether the shell used the format
      // at all, and accepting it keeps the object within the protocol.
      shared_->Note("paste_succeeded", -1, 0, S_OK, 0, 0, 0, value);
    }
    if (release) ReleaseStgMedium(medium);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE EnumFormatEtc(DWORD direction, IEnumFORMATETC** enumerator) override {
    if (!enumerator) return E_POINTER;
    *enumerator = nullptr;
    if (direction != DATADIR_GET) return E_NOTIMPL;
    FORMATETC formats[2] = {
        {static_cast<CLIPFORMAT>(DescriptorFormat()), nullptr, DVASPECT_CONTENT, -1, TYMED_HGLOBAL},
        {static_cast<CLIPFORMAT>(ContentsFormat()), nullptr, DVASPECT_CONTENT, -1, TYMED_ISTREAM},
    };
    *enumerator = new FormatEnumerator(formats, 2);
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE DAdvise(FORMATETC*, DWORD, IAdviseSink*, DWORD*) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }
  HRESULT STDMETHODCALLTYPE DUnadvise(DWORD) override { return OLE_E_ADVISENOTSUPPORTED; }
  HRESULT STDMETHODCALLTYPE EnumDAdvise(IEnumSTATDATA**) override {
    return OLE_E_ADVISENOTSUPPORTED;
  }

  // IDataObjectAsyncCapability: tells Explorer it may pull CFSTR_FILECONTENTS
  // on its copy thread after Drop returned, and EndOperation is its "done".
  // Without this interface Explorer has no way to say when it stopped.
  HRESULT STDMETHODCALLTYPE SetAsyncMode(BOOL do_async) override {
    shared_->async_mode = do_async != FALSE;
    shared_->Note(do_async ? "async_on" : "async_off");
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GetAsyncMode(BOOL* is_async) override {
    if (!is_async) return E_POINTER;
    *is_async = shared_->async_mode.load() ? TRUE : FALSE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE StartOperation(IBindCtx*) override {
    shared_->operation_started = true;
    shared_->Touch();
    shared_->Note("operation_started");
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE InOperation(BOOL* in_async_op) override {
    if (!in_async_op) return E_POINTER;
    *in_async_op = shared_->operation_started.load() && !shared_->end_operation.load() ? TRUE : FALSE;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE EndOperation(HRESULT result, IBindCtx*, DWORD effects) override {
    shared_->end_hr = result;
    shared_->end_effects = effects;
    shared_->end_operation = true;
    shared_->Touch();
    shared_->Note("end_operation", -1, 0, result, 0, 0, 0, effects);
    shared_->RequestCheck();
    return S_OK;
  }

  // IDropSource
  HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL escape, DWORD keys) override {
    if (escape || shared_->cancel.load() ||
        (shared_->cancel_requested && shared_->cancel_requested()))
      return DRAGDROP_S_CANCEL;
    if (!(keys & (MK_LBUTTON | MK_RBUTTON))) return DRAGDROP_S_DROP;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD effect) override {
    // OLE passes the effect the target returned from DragOver: the first
    // non-NONE value is the moment the hover turned into "copy". The very
    // first call (whatever the effect) marks when OLE's loop took over.
    if (!feedback_seen_.exchange(true)) {
      shared_->Note("feedback_first", -1, 0, S_OK, 0, 0, 0, effect);
    }
    if (effect != DROPEFFECT_NONE && shared_->first_accept_at.load() == 0) {
      shared_->first_accept_at = GetTickCount();
      shared_->Note("target_accepts", -1, 0, S_OK, 0, 0, 0, effect);
    }
    return DRAGDROP_S_USEDEFAULTCURSORS;
  }

 private:
  class FormatEnumerator final : public IEnumFORMATETC {
   public:
    FormatEnumerator(const FORMATETC* formats, size_t count) : cursor_(0) {
      for (size_t i = 0; i < count; ++i) items_.push_back(formats[i]);
    }
    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** value) override {
      if (!value) return E_POINTER;
      *value = nullptr;
      if (IsEqualIID(iid, IID_IUnknown) || IsEqualIID(iid, IID_IEnumFORMATETC)) {
        *value = static_cast<IEnumFORMATETC*>(this);
        AddRef();
        return S_OK;
      }
      return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return ++references_; }
    ULONG STDMETHODCALLTYPE Release() override {
      const ULONG left = --references_;
      if (!left) delete this;
      return left;
    }
    HRESULT STDMETHODCALLTYPE Next(ULONG count, FORMATETC* items, ULONG* fetched) override {
      if (!items) return E_POINTER;
      ULONG copied = 0;
      while (copied < count && cursor_ < items_.size()) items[copied++] = items_[cursor_++];
      if (fetched) *fetched = copied;
      return copied == count ? S_OK : S_FALSE;
    }
    HRESULT STDMETHODCALLTYPE Skip(ULONG count) override {
      cursor_ = (std::min)(items_.size(), cursor_ + count);
      return cursor_ < items_.size() ? S_OK : S_FALSE;
    }
    HRESULT STDMETHODCALLTYPE Reset() override {
      cursor_ = 0;
      return S_OK;
    }
    HRESULT STDMETHODCALLTYPE Clone(IEnumFORMATETC** copy) override {
      if (!copy) return E_POINTER;
      *copy = new FormatEnumerator(items_.data(), items_.size());
      return S_OK;
    }

   private:
    std::vector<FORMATETC> items_;
    size_t cursor_;
    std::atomic<ULONG> references_{1};
  };

  HRESULT Descriptors(const FORMATETC*, STGMEDIUM* medium) {
    const size_t count = shared_->files.size();
    const size_t bytes = sizeof(FILEGROUPDESCRIPTORW) + (count - 1) * sizeof(FILEDESCRIPTORW);
    HGLOBAL memory = GlobalAlloc(GMEM_MOVEABLE | GMEM_ZEROINIT, bytes);
    if (!memory) return E_OUTOFMEMORY;
    auto* group = static_cast<FILEGROUPDESCRIPTORW*>(GlobalLock(memory));
    if (!group) {
      GlobalFree(memory);
      return E_FAIL;
    }
    std::memset(group, 0, bytes);
    group->cItems = static_cast<UINT>(count);
    for (size_t i = 0; i < count; ++i) {
      FILEDESCRIPTORW& descriptor = group->fgd[i];
      const VirtualFileDescriptor& file = shared_->files[i];
      descriptor.dwFlags = FD_ATTRIBUTES | FD_FILESIZE | FD_PROGRESSUI;
      descriptor.dwFileAttributes = file.directory ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL;
      descriptor.nFileSizeHigh = static_cast<DWORD>(file.bytes >> 32);
      descriptor.nFileSizeLow = static_cast<DWORD>(file.bytes & 0xffffffffull);
      // Names were validated to fit cFileName including the terminator.
      copy_wide(descriptor.cFileName, file.name.c_str(), kMaxNameUnits);
    }
    GlobalUnlock(memory);
    medium->tymed = TYMED_HGLOBAL;
    // The caller owns and frees it. hGlobal is the STGMEDIUM union payload:
    // nothing else may be assigned after it (a trailing `pstm = nullptr`
    // handed Explorer a NULL descriptor block with S_OK).
    medium->hGlobal = memory;
    medium->pUnkForRelease = nullptr;
    return S_OK;
  }

  std::atomic<ULONG> references_{1};
  std::atomic<bool> descriptors_served_{false};
  std::atomic<bool> queried_{false};
  std::atomic<bool> queried_descriptors_{false};
  std::atomic<bool> queried_contents_{false};
  std::atomic<bool> queried_other_{false};
  std::atomic<bool> rejected_other_{false};
  std::atomic<bool> set_other_{false};
  std::atomic<bool> async_queried_{false};
  std::atomic<bool> feedback_seen_{false};
  std::shared_ptr<Shared> shared_;
};

int Shared::ExternalRefs() const {
  return object ? static_cast<int>(object->references()) - 1 : 0;
}

void Shared::Finish(DeliveryEnd end) {
  if (done.exchange(true)) return;
  end_kind = end;
  finished_at = GetTickCount();
  StopWatching();
  const VirtualDragReport report = Snapshot();
  Note(std::string("finished.") + Name(end), -1, 0, end_hr.load(), TotalDelivered(report), 0,
       report.streams, report.effect);
  // Release after the report; streams the shell still holds keep `this`
  // alive through their own shared_ptr and fail from here on.
  if (object) {
    DataObject* release = object;
    object = nullptr;
    release->Release();
  }
  if (on_finished) on_finished(report);
}

}  // namespace

bool PumpMessagesUntil(const std::function<bool()>& done, DWORD timeout_ms) {
  const DWORD start = GetTickCount();
  for (;;) {
    if (done()) return true;
    MSG message;
    while (PeekMessageW(&message, nullptr, 0, 0, PM_REMOVE)) {
      if (message.message == WM_QUIT) {
        // Preserve the outer loop's termination; this nested wait is over.
        PostQuitMessage(static_cast<int>(message.wParam));
        return done();
      }
      TranslateMessage(&message);
      DispatchMessageW(&message);
      if (done()) return true;
    }
    if (timeout_ms != INFINITE && GetTickCount() - start >= timeout_ms) return done();
    MsgWaitForMultipleObjectsEx(0, nullptr, 50, QS_ALLINPUT, MWMO_INPUTAVAILABLE);
  }
}

VirtualDragResult RunVirtualFileDrag(const std::vector<VirtualFileDescriptor>& files,
                                     OpenStream open, ReadStream read, CloseStream close,
                                     std::function<bool()> cancel_requested, Trace trace,
                                     std::function<void(const VirtualDragReport&)> on_finished,
                                     VirtualDragReport& report,
                                     std::shared_ptr<VirtualDelivery>& delivery) {
  report = VirtualDragReport{};
  delivery.reset();
  if (files.empty() || files.size() > kMaxDescriptors) return VirtualDragResult::Failed;
  for (const VirtualFileDescriptor& file : files) {
    if (file.name.empty() || file.name.size() > kMaxNameUnits ||
        file.name.find(L'\0') != std::wstring::npos)
      return VirtualDragResult::Failed;
  }
  auto shared = std::make_shared<Shared>(files, std::move(trace));
  shared->open = std::move(open);
  shared->read = std::move(read);
  shared->close = std::move(close);
  shared->cancel_requested = std::move(cancel_requested);
  shared->on_finished = std::move(on_finished);
  // The one reference comes from new and belongs to the delivery; it outlives
  // DoDragDrop so the shell's copy thread can keep pulling after the drop.
  shared->object = new DataObject(shared);
  DataObject* object = static_cast<DataObject*>(shared->object);
  shared->started_at = GetTickCount();
  shared->Note("drag_started", -1, 0, S_OK, 0, 0, static_cast<uint32_t>(files.size()));
  DWORD effect = DROPEFFECT_NONE;
  const HRESULT result = DoDragDrop(object, object, DROPEFFECT_COPY, &effect);
  const DWORD now = GetTickCount();
  shared->drop_effect = effect;
  shared->dropped = result == DRAGDROP_S_DROP && effect != DROPEFFECT_NONE;
  shared->drag_returned = true;
  shared->returned_at = now;
  shared->last_activity = now;
  // The gesture is over; the delivery is not. From here the watch window
  // decides when the shell is really finished (explorer_export_timing.h).
  shared->Note("drag_returned", -1, 0, result, 0, now - shared->started_at.load(),
                shared->streams_opened.load(), effect);
  const bool watching = shared->StartWatching();
  if (!watching) {
    shared->Note("watch_failed", -1, 0, HRESULT_FROM_WIN32(GetLastError()));
  }
  report = shared->Snapshot();
  if (result != DRAGDROP_S_DROP && result != DRAGDROP_S_CANCEL) {
    // OLE could not run the gesture: nothing can be delivered afterwards.
    shared->Finish(DeliveryEnd::Cancelled);
    return VirtualDragResult::Failed;
  }
  if (!watching) {
    // The shell's post-drop behaviour cannot be observed: end now rather than
    // leave the task open forever (bytes already pulled are still reported).
    shared->Finish(DeliveryEnd::Cancelled);
    return result == DRAGDROP_S_DROP ? VirtualDragResult::Dropped : VirtualDragResult::Cancelled;
  }
  delivery = shared;
  shared->RequestCheck();
  if (result == DRAGDROP_S_DROP) return VirtualDragResult::Dropped;
  return VirtualDragResult::Cancelled;
}

}  // namespace hspterm
