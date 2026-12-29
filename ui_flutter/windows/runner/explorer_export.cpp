#include "explorer_export.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <cstring>
#include <string>
#include <vector>

#include "explorer_export_data.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using List = flutter::EncodableList;
using Channel = flutter::MethodChannel<Value>;
constexpr char kChannel[] = "hspterm/explorer_export";
// Dart opens a remote handle on request and reads through the shared limiter;
// a slow link may legitimately take a while per chunk, a dead one must not
// hang the OLE call forever.
constexpr DWORD kOpenTimeoutMs = 60 * 1000;
constexpr DWORD kReadTimeoutMs = 5 * 60 * 1000;
constexpr size_t kMaxDescriptors = 32768;
constexpr size_t kMaxNameUnits = 259;

// Every structured diagnostic also goes to the Windows debug output, so the
// exact call order (query/get/stream/release/end) can be watched live with
// DebugView/WinDbg even when the run log of the drag's launch is never
// exported. Fixed words and numbers only, same as the run log.
void DebugLine(const std::wstring& line) {
  OutputDebugStringW((L"[hspterm.explorer_export] " + line + L"\n").c_str());
}
std::wstring Hex(HRESULT hr) {
  // Manual formatting: the CRT format helpers are C4996 errors in this project.
  const unsigned int bits = static_cast<unsigned int>(hr);
  std::wstring text = L"0x";
  for (int shift = 28; shift >= 0; shift -= 4) {
    text += static_cast<wchar_t>(L"0123456789ABCDEF"[(bits >> shift) & 0xf]);
  }
  return text;
}
std::wstring Line(const hspterm::VirtualDragTrace& record) {
  std::wstring line;
  line += L"stage=";
  line += std::wstring(record.stage.begin(), record.stage.end());
  line += L" ms=" + std::to_wstring(record.ms);
  line += L" durationMs=" + std::to_wstring(record.duration_ms);
  line += L" index=" + std::to_wstring(record.index);
  line += L" stream=" + std::to_wstring(record.stream);
  line += L" hr=" + Hex(record.hr);
  line += L" bytes=" + std::to_wstring(record.bytes);
  line += L" count=" + std::to_wstring(record.count);
  line += L" effect=" + std::to_wstring(record.effect);
  return line;
}

const Value* Field(const Map* map, const char* key) {
  if (!map) return nullptr;
  const auto it = map->find(Value(key));
  return it == map->end() ? nullptr : &it->second;
}
const std::string* Text(const Map* map, const char* key) {
  const auto* value = Field(map, key);
  return value ? std::get_if<std::string>(value) : nullptr;
}
bool Flag(const Map* map, const char* key, bool fallback) {
  const auto* value = Field(map, key);
  return value && std::holds_alternative<bool>(*value) ? std::get<bool>(*value) : fallback;
}
bool Number(const Value* value, int64_t& into) {
  if (!value) return false;
  if (const auto* narrow_value = std::get_if<int32_t>(value)) {
    into = *narrow_value;
    return true;
  }
  if (const auto* wide_value = std::get_if<int64_t>(value)) {
    into = *wide_value;
    return true;
  }
  return false;
}
std::wstring Wide(const std::string& utf8, bool& valid) {
  valid = false;
  if (utf8.empty()) return {};
  const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                                       static_cast<int>(utf8.size()), nullptr, 0);
  if (size <= 0) return {};
  std::wstring wide(static_cast<size_t>(size), L'\0');
  if (MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                          static_cast<int>(utf8.size()), wide.data(), size) != size)
    return {};
  valid = true;
  return wide;
}

// One native→Dart request. Dart's reply arrives through the nested pump that
// the waiting COM call runs; nothing here is touched from another thread.
struct Request {
  std::atomic<bool> done{false};
  bool ok = false;
  std::vector<unsigned char> bytes;
  std::string error;
};
}  // namespace

// State shared between the bridge and the callbacks of a delivery that may
// outlive the gesture — and, when the engine goes away inside DoDragDrop's
// modal loop, the bridge object itself. Every callback holds `link`, never
// `this`; `alive` is cleared before the channel goes away, on this thread.
struct ExplorerExportBridge::Link {
  std::atomic<bool> alive{true};
  std::atomic<bool> active{false};
  std::atomic<bool> cancel_requested{false};
  Channel* channel = nullptr;  // owned by the bridge; null once it starts dying
  // Gestures that ended while Explorer may still be pulling data; each is
  // retired by its own finalization (Finished) or by Abort below.
  std::vector<std::shared_ptr<hspterm::VirtualDelivery>> deliveries;
};

struct ExplorerExportBridge::Impl {
  std::shared_ptr<Link> link = std::make_shared<Link>();
  std::unique_ptr<Channel> channel;

  Impl(flutter::BinaryMessenger* messenger, HWND) {
    channel = std::make_unique<Channel>(messenger, kChannel,
                                        &flutter::StandardMethodCodec::GetInstance());
    link->channel = channel.get();
    channel->SetMethodCallHandler([link = this->link](const auto& call, auto result) {
      Handle(link, call, std::move(result));
    });
  }
  ~Impl() {
    // No Dart reply can arrive any more: callbacks see alive=false first.
    link->alive = false;
    link->channel = nullptr;
    auto pending = std::move(link->deliveries);
    link->deliveries.clear();
    for (auto& delivery : pending) delivery->Abort();
    if (channel) channel->SetMethodCallHandler(nullptr);
    channel.reset();
  }

  static std::shared_ptr<Request> Invoke(const std::shared_ptr<Link>& link, const char* method,
                                         Map args, DWORD timeout) {
    auto request = std::make_shared<Request>();
    if (!link->alive.load() || !link->channel) {
      request->error = "窗口正在关闭";
      request->done = true;
      return request;
    }
    try {
      link->channel->InvokeMethod(
          method, std::make_unique<Value>(std::move(args)),
          std::make_unique<flutter::MethodResultFunctions<Value>>(
              [request](const Value* value) {
                // openStream replies null; readStream replies a Uint8List.
                if (const auto* bytes = value ? std::get_if<std::vector<uint8_t>>(value) : nullptr) {
                  request->bytes.assign(bytes->begin(), bytes->end());
                  request->ok = true;
                } else if (!value || value->IsNull()) {
                  request->ok = true;
                } else {
                  request->error = "Dart返回了无法识别的拖出数据";
                }
                request->done = true;
              },
              [request](const std::string& code, const std::string& message, const Value*) {
                request->error = code + ": " + message;
                request->done = true;
              },
              [request]() {
                request->error = "Dart侧没有Explorer拖出处理器";
                request->done = true;
              }));
    } catch (const std::exception& error) {
      request->error = error.what();
      request->done = true;
    } catch (...) {
      request->error = "Explorer拖出请求未能发送";
      request->done = true;
    }
    // Dart answers on this same thread; the OLE modal loop that dispatched
    // this COM call is blocked here, so pump until the reply lands.
    hspterm::PumpMessagesUntil([request] { return request->done.load(); }, timeout);
    if (!request->done.load()) request->error = "等待SFTP数据超时；源读取已停止";
    return request;
  }

  static bool Open(const std::shared_ptr<Link>& link, uint32_t index, uint32_t stream,
                   std::wstring& error) {
    auto request = Invoke(link, "openStream",
                          Map{{Value("index"), Value(static_cast<int32_t>(index))},
                              {Value("stream"), Value(static_cast<int32_t>(stream))}},
                          kOpenTimeoutMs);
    if (request->done.load() && request->ok) return true;
    error = L"SFTP源未能打开数据流";
    return false;
  }
  static bool Read(const std::shared_ptr<Link>& link, uint32_t stream, uint32_t index,
                   uint64_t offset, uint32_t length, std::vector<unsigned char>& bytes,
                   std::wstring& error) {
    auto request = Invoke(link, "readStream",
                          Map{{Value("stream"), Value(static_cast<int32_t>(stream))},
                              {Value("index"), Value(static_cast<int32_t>(index))},
                              {Value("offset"), Value(static_cast<int64_t>(offset))},
                              {Value("length"), Value(static_cast<int32_t>(length))}},
                          kReadTimeoutMs);
    if (!request->done.load() || !request->ok || request->bytes.empty() ||
        request->bytes.size() > length) {
      error = L"SFTP数据读取未完成";
      return false;
    }
    bytes = std::move(request->bytes);
    return true;
  }
  static void Close(const std::shared_ptr<Link>& link, uint32_t stream, uint32_t index) {
    if (!link->alive.load() || !link->channel) return;
    try {
      link->channel->InvokeMethod("closeStream",
                                  std::make_unique<Value>(Map{
                                      {Value("stream"), Value(static_cast<int32_t>(stream))},
                                      {Value("index"), Value(static_cast<int32_t>(index))}}));
    } catch (...) {
      // Release paths cannot report; the delivery end retires every stream.
    }
  }

  // Structured diagnostics for the run log: fixed stage words and numbers
  // only (stage, descriptor/stream ids, HRESULT, ms since drag start, step
  // latency, bytes). Also mirrored to the Windows debug output so the call
  // order can be followed live. Fire and forget; Dart forwards them to
  // AppRunLog.
  static void Trace(const std::shared_ptr<Link>& link, const hspterm::VirtualDragTrace& record) {
    DebugLine(L"native " + Line(record));
    if (!link->alive.load() || !link->channel) return;
    try {
      link->channel->InvokeMethod("diagnostic", std::make_unique<Value>(Map{
          {Value("stage"), Value(record.stage)},
          {Value("index"), Value(record.index)},
          {Value("stream"), Value(static_cast<int32_t>(record.stream))},
          {Value("hr"), Value(static_cast<int32_t>(record.hr))},
          {Value("ms"), Value(static_cast<int32_t>(record.ms))},
          {Value("durationMs"), Value(static_cast<int32_t>(record.duration_ms))},
          {Value("bytes"), Value(static_cast<int64_t>(record.bytes))},
          {Value("count"), Value(static_cast<int32_t>(record.count))},
          {Value("effect"), Value(static_cast<int32_t>(record.effect))}}));
    } catch (...) {
      // Diagnostics cannot report.
    }
  }

  // The delivery is final: the shell signalled EndOperation, or released
  // the data object and every stream, or a bound ran out (explorer_export_
  // timing.h). This is the ONLY end signal; the startDrag reply below only
  // says the gesture (DoDragDrop) ended.
  static void Finished(const std::shared_ptr<Link>& link, const hspterm::VirtualDragReport& report) {
    // The handle is spent; erase by flag since `report` may be running
    // inside that very delivery's finalization.
    auto& deliveries = link->deliveries;
    deliveries.erase(std::remove_if(deliveries.begin(), deliveries.end(),
                                    [](const std::shared_ptr<hspterm::VirtualDelivery>& delivery) {
                                      return delivery->finished();
                                    }),
                     deliveries.end());
    const std::string end(hspterm::Name(report.end));
    uint64_t total = 0;
    for (uint64_t bytes : report.delivered) total += bytes;
    DebugLine(L"finished end=" + std::wstring(end.begin(), end.end()) +
              L" dropped=" + std::to_wstring(report.dropped ? 1 : 0) +
              L" effect=" + std::to_wstring(report.effect) +
              L" errors=" + std::to_wstring(report.errors) +
              L" streams=" + std::to_wstring(report.streams) +
              L" reads=" + std::to_wstring(report.read_calls) +
              L" bytes=" + std::to_wstring(total) +
              L" async=" + std::to_wstring(report.async_mode ? 1 : 0) +
              L" endHr=" + Hex(report.end_hr) +
              L" endEffects=" + std::to_wstring(report.end_effects) +
              L" gestureMs=" + std::to_wstring(report.gesture_ms) +
              L" firstAcceptMs=" + std::to_wstring(report.first_accept_ms) +
              L" firstReadMs=" + std::to_wstring(report.first_read_ms) +
              L" totalMs=" + std::to_wstring(report.total_ms));
    if (!link->alive.load() || !link->channel) return;
    List delivered;
    for (uint64_t bytes : report.delivered)
      delivered.emplace_back(Value(static_cast<int64_t>(bytes)));
    try {
      link->channel->InvokeMethod("finished",
                                  std::make_unique<Value>(Map{
                                      {Value("dropped"), Value(report.dropped)},
                                      {Value("effect"), Value(static_cast<int32_t>(report.effect))},
                                      {Value("errors"), Value(static_cast<int32_t>(report.errors))},
                                      {Value("delivered"), Value(std::move(delivered))},
                                      {Value("end"), Value(end)},
                                      {Value("allDelivered"), Value(report.all_delivered)},
                                      {Value("asyncMode"), Value(report.async_mode)},
                                      {Value("endHr"), Value(static_cast<int32_t>(report.end_hr))},
                                      {Value("endEffects"),
                                       Value(static_cast<int32_t>(report.end_effects))},
                                      {Value("streams"), Value(static_cast<int32_t>(report.streams))},
                                      {Value("readCalls"),
                                       Value(static_cast<int32_t>(report.read_calls))},
                                      {Value("gestureMs"),
                                       Value(static_cast<int32_t>(report.gesture_ms))},
                                      {Value("firstAcceptMs"),
                                       Value(static_cast<int32_t>(report.first_accept_ms))},
                                      {Value("firstReadMs"),
                                       Value(static_cast<int32_t>(report.first_read_ms))},
                                      {Value("totalMs"), Value(static_cast<int32_t>(report.total_ms))}}));
    } catch (...) {
      // Dart still learns the gesture result from the startDrag reply.
    }
  }

  static bool Descriptors(const Map* map, std::vector<hspterm::VirtualFileDescriptor>& files) {
    const auto* value = Field(map, "files");
    const auto* list = value ? std::get_if<List>(value) : nullptr;
    if (!list || list->empty() || list->size() > kMaxDescriptors) return false;
    for (const auto& entry : *list) {
      const auto* item = std::get_if<Map>(&entry);
      const auto* name = Text(item, "name");
      int64_t bytes = -1;
      bool valid = false;
      if (!name || !Number(Field(item, "bytes"), bytes) || bytes < 0) return false;
      const bool directory = Flag(item, "directory", false);
      if (directory && bytes != 0) return false;
      const std::wstring wide = Wide(*name, valid);
      if (!valid || wide.empty() || wide.size() > kMaxNameUnits ||
          wide.find(L'\0') != std::wstring::npos || wide.front() == L'\\' ||
          wide.back() == L'\\')
        return false;
      size_t start = 0;
      while (start <= wide.size()) {
        const size_t slash = wide.find(L'\\', start);
        const std::wstring part = wide.substr(start, slash == std::wstring::npos ? slash : slash - start);
        if (part.empty() || part == L"." || part == L"..") return false;
        if (slash == std::wstring::npos) break;
        start = slash + 1;
      }
      files.push_back({wide, static_cast<unsigned long long>(bytes), directory});
    }
    return true;
  }

  // A Dart-side decision (hand-off, preparation, discard, end) mirrored to
  // the Windows debug output so native and Dart stages interleave in call
  // order. Same fixed words and numbers as `diagnostic`; nothing to answer.
  static void DartTrace(const Map* map) {
    hspterm::VirtualDragTrace record;
    record.stage = Text(map, "stage") ? *Text(map, "stage") : "unknown";
    int64_t number = 0;
    if (Number(Field(map, "index"), number)) record.index = static_cast<int32_t>(number);
    if (Number(Field(map, "stream"), number)) record.stream = static_cast<uint32_t>(number);
    if (Number(Field(map, "hr"), number)) record.hr = static_cast<HRESULT>(number);
    if (Number(Field(map, "ms"), number)) record.ms = static_cast<DWORD>(number);
    if (Number(Field(map, "durationMs"), number)) record.duration_ms = static_cast<DWORD>(number);
    if (Number(Field(map, "bytes"), number)) record.bytes = static_cast<uint64_t>(number);
    if (Number(Field(map, "count"), number)) record.count = static_cast<uint32_t>(number);
    if (Number(Field(map, "effect"), number)) record.effect = static_cast<DWORD>(number);
    DebugLine(L"dart " + Line(record));
  }

  static void Handle(const std::shared_ptr<Link>& link, const flutter::MethodCall<Value>& call,
                     std::unique_ptr<flutter::MethodResult<Value>> result) {
    const auto& method = call.method_name();
    if (method == "trace") {
      const auto* args = call.arguments();
      DartTrace(args ? std::get_if<Map>(args) : nullptr);
      result->Success();
      return;
    }
    if (method == "cancelDrag") {
      DebugLine(L"cancelDrag active=" + std::to_wstring(link->active.load() ? 1 : 0) +
                L" deliveries=" + std::to_wstring(link->deliveries.size()));
      link->cancel_requested = true;
      // A gesture in progress ends through IDropSource; a delivery already
      // past its gesture is finalized now (a Read being served lands first).
      for (auto& delivery : link->deliveries) delivery->Abort();
      result->Success();
      return;
    }
    if (method != "startDrag") {
      result->NotImplemented();
      return;
    }
    const auto* args = call.arguments();
    const auto* map = args ? std::get_if<Map>(args) : nullptr;
    std::vector<hspterm::VirtualFileDescriptor> files;
    if (!Descriptors(map, files)) {
      DebugLine(L"startDrag rejected: invalid descriptors");
      result->Error("drag_files", "拖出描述符无效；请刷新后重新选择");
      return;
    }
    if (link->active.exchange(true)) {
      DebugLine(L"startDrag rejected: busy");
      result->Error("drag_busy", "已有一次Explorer拖出正在进行");
      return;
    }
    link->cancel_requested = false;
    DebugLine(L"startDrag files=" + std::to_wstring(files.size()));
    hspterm::VirtualDragReport report;
    hspterm::VirtualDragResult outcome;
    std::shared_ptr<hspterm::VirtualDelivery> delivery;
    try {
      // Flutter may still hold the mouse capture from the pointer-down; OLE's
      // drag loop needs raw mouse input.
      ReleaseCapture();
      // Blocks only for the gesture. Explorer pulls the streams afterwards;
      // the delivery stays alive (deliveries) and reports through Finished.
      outcome = hspterm::RunVirtualFileDrag(
          files,
          [link](uint32_t index, uint32_t stream, std::wstring& error) {
            return Open(link, index, stream, error);
          },
          [link](uint32_t stream, uint32_t index, uint64_t offset, uint32_t length,
                 std::vector<unsigned char>& bytes, std::wstring& error) {
            return Read(link, stream, index, offset, length, bytes, error);
          },
          [link](uint32_t stream, uint32_t index) { Close(link, stream, index); },
          [link] { return link->cancel_requested.load(); },
          [link](const hspterm::VirtualDragTrace& record) { Trace(link, record); },
          [link](const hspterm::VirtualDragReport& report) { Finished(link, report); },
          report, delivery);
    } catch (...) {
      outcome = hspterm::VirtualDragResult::Failed;
    }
    link->active = false;
    if (!link->alive.load()) {
      // The engine went away during the modal loop: end the delivery now so
      // its callbacks never reach a dead channel (nothing can be reported).
      if (delivery) delivery->Abort();
      return;
    }
    if (delivery) link->deliveries.push_back(std::move(delivery));
    DebugLine(L"gesture_reply outcome=" +
              std::wstring(outcome == hspterm::VirtualDragResult::Dropped     ? L"Dropped"
                           : outcome == hspterm::VirtualDragResult::Cancelled ? L"Cancelled"
                                                                             : L"Failed") +
              L" dropped=" + std::to_wstring(report.dropped ? 1 : 0) +
              L" effect=" + std::to_wstring(report.effect) +
              L" streams=" + std::to_wstring(report.streams) +
              L" reads=" + std::to_wstring(report.read_calls) +
              L" gestureMs=" + std::to_wstring(report.gesture_ms) +
              L" firstAcceptMs=" + std::to_wstring(report.first_accept_ms));
    if (outcome == hspterm::VirtualDragResult::Failed) {
      result->Error("drag_failed", "Windows未能开始或完成拖动；请重试或改用下载");
      return;
    }
    // The gesture result only: `finished` arrives later, when the shell is
    // done pulling (or never pulled within the bound).
    result->Success(Value(Map{
        {Value("dropped"), Value(report.dropped)},
        {Value("copied"), Value(report.effect == DROPEFFECT_COPY)},
    }));
  }
};

ExplorerExportBridge::ExplorerExportBridge(flutter::BinaryMessenger* messenger, HWND view)
    : impl_(std::make_unique<Impl>(messenger, view)) {}
ExplorerExportBridge::~ExplorerExportBridge() = default;
