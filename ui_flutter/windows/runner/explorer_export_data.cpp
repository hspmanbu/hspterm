#include "explorer_export_data.h"

#include <ole2.h>
#include <shlobj.h>

#include <algorithm>
#include <atomic>
#include <cstring>
#include <cwchar>
#include <memory>
#include <mutex>

namespace hspterm {
namespace {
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

struct Shared {
  std::vector<VirtualFileDescriptor> files;
  OpenStream open;
  ReadStream read;
  CloseStream close;
  std::function<bool()> cancel_requested;
  std::function<void(const VirtualDragReport&)> on_finished;
  std::vector<std::atomic<uint64_t>> delivered;
  std::atomic<uint32_t> errors{0};
  std::atomic<uint32_t> next_stream{1};
  std::atomic<bool> object_alive{true};
  std::atomic<int> live_streams{0};
  std::atomic<bool> drag_returned{false};
  std::atomic<bool> finished{false};
  std::atomic<DWORD> drop_effect{DROPEFFECT_NONE};
  std::atomic<DWORD> performed_effect{DROPEFFECT_NONE};
  std::atomic<bool> performed_set{false};
  std::atomic<bool> dropped{false};

  explicit Shared(std::vector<VirtualFileDescriptor> descriptors)
      : files(std::move(descriptors)), delivered(files.size()) {}

  VirtualDragReport Snapshot() const {
    VirtualDragReport report;
    report.dropped = dropped.load();
    report.errors = errors.load();
    report.effect = performed_set.load() ? performed_effect.load() : drop_effect.load();
    report.delivered.resize(files.size());
    for (size_t i = 0; i < files.size(); ++i) report.delivered[i] = delivered[i].load();
    return report;
  }

  // The delivery is over once the gesture ended and the shell holds neither
  // the data object nor any stream. Explorer may keep reading long after
  // DoDragDrop returned, so the gesture alone is not the end.
  void MaybeFinished() {
    if (drag_returned.load() && !object_alive.load() && live_streams.load() == 0 &&
        !finished.exchange(true)) {
      if (on_finished) on_finished(Snapshot());
    }
  }
};

// One ISequentialStream/IStream per FILECONTENTS request. The shell reads
// sequentially; Read blocks in a nested message pump until Dart answers.
class StreamReader final : public IStream {
 public:
  StreamReader(std::shared_ptr<Shared> shared, size_t index, uint32_t stream)
      : shared_(std::move(shared)), index_(index), stream_(stream), size_(shared_->files[index].bytes) {
    shared_->live_streams.fetch_add(1);
  }
  ~StreamReader() {
    if (shared_->close) shared_->close(stream_, static_cast<uint32_t>(index_));
    shared_->live_streams.fetch_sub(1);
    shared_->MaybeFinished();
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
    if (position_ >= size_) return S_FALSE;  // EOF
    const uint64_t remaining = size_ - position_;
    const uint32_t length = static_cast<uint32_t>((std::min)((uint64_t)kChunk, (std::min)((uint64_t)capacity, remaining)));
    // All calls arrive on this STA thread, but the nested pump below can
    // dispatch another incoming call. A second Read on the SAME stream would
    // interleave positional state; refuse it rather than wait on ourselves
    // (the outer frame cannot resume until this one returns).
    if (busy_.exchange(true)) {
      shared_->errors.fetch_add(1);
      return E_FAIL;
    }
    std::vector<unsigned char> bytes;
    std::wstring error;
    const bool ok = shared_->read && shared_->read(stream_, static_cast<uint32_t>(index_), position_, length, bytes, error);
    busy_ = false;
    if (!ok || bytes.empty() || bytes.size() > length) {
      shared_->errors.fetch_add(1);
      return E_FAIL;
    }
    std::memcpy(target, bytes.data(), bytes.size());
    position_ += bytes.size();
    uint64_t known = shared_->delivered[index_].load();
    while (position_ > known && !shared_->delivered[index_].compare_exchange_weak(known, position_)) {
    }
    if (read) *read = static_cast<ULONG>(bytes.size());
    return bytes.size() == capacity ? S_OK : S_FALSE;
  }
  HRESULT STDMETHODCALLTYPE Write(const void*, ULONG, ULONG* written) override {
    if (written) *written = 0;
    return STG_E_ACCESSDENIED;  // A drag-out never modifies the source.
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
  HRESULT STDMETHODCALLTYPE CopyTo(IStream*, ULARGE_INTEGER, ULARGE_INTEGER*, ULARGE_INTEGER*) override {
    return E_NOTIMPL;
  }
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
  std::shared_ptr<Shared> shared_;
  const size_t index_;
  const uint32_t stream_;
  const uint64_t size_;
  uint64_t position_ = 0;
};


class DataObject final : public IDataObject, public IDropSource {
 public:
  explicit DataObject(std::shared_ptr<Shared> shared) : shared_(std::move(shared)) {}
  ~DataObject() {
    shared_->object_alive = false;
    shared_->MaybeFinished();
  }

  HRESULT STDMETHODCALLTYPE QueryInterface(REFIID iid, void** value) override {
    if (!value) return E_POINTER;
    *value = nullptr;
    if (IsEqualIID(iid, IID_IUnknown) || IsEqualIID(iid, IID_IDataObject)) {
      *value = static_cast<IDataObject*>(this);
    } else if (IsEqualIID(iid, IID_IDropSource)) {
      *value = static_cast<IDropSource*>(this);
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

  // IDataObject
  HRESULT STDMETHODCALLTYPE GetData(FORMATETC* format, STGMEDIUM* medium) override {
    if (!format || !medium) return E_POINTER;
    if (format->cfFormat == DescriptorFormat()) {
      return Descriptors(format, medium);
    }
    if (format->cfFormat == ContentsFormat()) {
      if (format->dwAspect != DVASPECT_CONTENT) return DV_E_DVASPECT;
      if (!(format->tymed & TYMED_ISTREAM)) return DV_E_TYMED;
      if (format->lindex < 0 || static_cast<size_t>(format->lindex) >= shared_->files.size())
        return DV_E_LINDEX;
      const size_t index = static_cast<size_t>(format->lindex);
      if (shared_->files[index].directory) return E_FAIL;
      const uint32_t stream = shared_->next_stream.fetch_add(1);
      std::wstring error;
      if (!shared_->open || !shared_->open(static_cast<uint32_t>(index), stream, error)) {
        shared_->errors.fetch_add(1);
        return E_FAIL;
      }
      auto* reader = new StreamReader(shared_, index, stream);
      medium->tymed = TYMED_ISTREAM;
      medium->pstm = reader;  // ReleaseStgMedium releases it; that is the end signal.
      medium->pUnkForRelease = nullptr;
      medium->hGlobal = nullptr;
      return S_OK;
    }
    return DV_E_FORMATETC;
  }
  HRESULT STDMETHODCALLTYPE GetDataHere(FORMATETC*, STGMEDIUM*) override {
    return DATA_E_FORMATETC;
  }
  HRESULT STDMETHODCALLTYPE QueryGetData(FORMATETC* format) override {
    if (!format) return E_POINTER;
    if (format->dwAspect != DVASPECT_CONTENT) return DV_E_DVASPECT;
    if (format->cfFormat == DescriptorFormat()) {
      if (format->lindex != -1) return DV_E_LINDEX;
      return (format->tymed & TYMED_HGLOBAL) ? S_OK : DV_E_TYMED;
    }
    if (format->cfFormat == ContentsFormat()) {
      if (format->lindex != -1 &&
          (format->lindex < 0 || static_cast<size_t>(format->lindex) >= shared_->files.size()))
        return DV_E_LINDEX;
      return (format->tymed & TYMED_ISTREAM) ? S_OK : DV_E_TYMED;
    }
    return DV_E_FORMATETC;
  }
  HRESULT STDMETHODCALLTYPE GetCanonicalFormatEtc(FORMATETC*, FORMATETC*) override {
    return E_NOTIMPL;
  }
  HRESULT STDMETHODCALLTYPE SetData(FORMATETC* format, STGMEDIUM* medium, BOOL release) override {
    if (!format || !medium) return E_POINTER;
    const bool performed = format->cfFormat == PerformedEffectFormat();
    if (!performed && format->cfFormat != LogicalPerformedEffectFormat()) return E_NOTIMPL;
    // Explorer reports what it really did here (NONE when the user cancels its
    // copy dialog). Both formats carry one DWORD in an HGLOBAL.
    if (format->tymed != TYMED_HGLOBAL || !medium->hGlobal) return DV_E_TYMED;
    const auto* effect = static_cast<const DWORD*>(GlobalLock(medium->hGlobal));
    if (!effect) return E_FAIL;
    const DWORD value = *effect;
    GlobalUnlock(medium->hGlobal);
    if (performed) {
      shared_->performed_effect = value;
      shared_->performed_set = true;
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

  // IDropSource
  HRESULT STDMETHODCALLTYPE QueryContinueDrag(BOOL escape, DWORD keys) override {
    if (escape || (shared_->cancel_requested && shared_->cancel_requested()))
      return DRAGDROP_S_CANCEL;
    if (!(keys & (MK_LBUTTON | MK_RBUTTON))) return DRAGDROP_S_DROP;
    return S_OK;
  }
  HRESULT STDMETHODCALLTYPE GiveFeedback(DWORD) override { return DRAGDROP_S_USEDEFAULTCURSORS; }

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

  HRESULT Descriptors(const FORMATETC* format, STGMEDIUM* medium) {
    if (!(format->tymed & TYMED_HGLOBAL)) return DV_E_TYMED;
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
    medium->hGlobal = memory;  // The caller owns and frees it.
    medium->pUnkForRelease = nullptr;
    medium->pstm = nullptr;
    return S_OK;
  }

  std::atomic<ULONG> references_{1};
  std::shared_ptr<Shared> shared_;
};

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
                                     std::function<bool()> cancel_requested,
                                     std::function<void(const VirtualDragReport&)> on_finished,
                                     VirtualDragReport& report) {
  report = VirtualDragReport{false, DROPEFFECT_NONE, 0, {}};
  if (files.empty() || files.size() > kMaxDescriptors) return VirtualDragResult::Failed;
  for (const VirtualFileDescriptor& file : files) {
    if (file.name.empty() || file.name.size() > kMaxNameUnits ||
        file.name.find(L'\0') != std::wstring::npos)
      return VirtualDragResult::Failed;
  }
  auto shared = std::make_shared<Shared>(files);
  shared->open = std::move(open);
  shared->read = std::move(read);
  shared->close = std::move(close);
  shared->cancel_requested = std::move(cancel_requested);
  shared->on_finished = std::move(on_finished);
  auto* object = new DataObject(shared);
  DWORD effect = DROPEFFECT_NONE;
  const HRESULT result = DoDragDrop(object, object, DROPEFFECT_COPY, &effect);
  shared->drop_effect = effect;
  shared->dropped = result == DRAGDROP_S_DROP;
  // Publish before dropping our own reference: its Release may be the last.
  shared->drag_returned = true;
  object->Release();
  shared->MaybeFinished();
  report = shared->Snapshot();
  if (result == DRAGDROP_S_DROP) return VirtualDragResult::Dropped;
  if (result == DRAGDROP_S_CANCEL) return VirtualDragResult::Cancelled;
  return VirtualDragResult::Failed;
}

}  // namespace hspterm
