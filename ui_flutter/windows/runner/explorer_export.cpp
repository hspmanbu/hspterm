#include "explorer_export.h"

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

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

struct ExplorerExportBridge::Impl {
  std::unique_ptr<Channel> channel;
  std::atomic<bool> alive{true};
  std::atomic<bool> active{false};
  std::atomic<bool> cancel_requested{false};

  Impl(flutter::BinaryMessenger* messenger, HWND) {
    channel = std::make_unique<Channel>(messenger, kChannel,
                                        &flutter::StandardMethodCodec::GetInstance());
    channel->SetMethodCallHandler([this](const auto& call, auto result) {
      Handle(call, std::move(result));
    });
  }
  ~Impl() {
    alive = false;
    if (channel) channel->SetMethodCallHandler(nullptr);
    channel.reset();
  }

  std::shared_ptr<Request> Invoke(const char* method, Map args, DWORD timeout) {
    auto request = std::make_shared<Request>();
    if (!alive.load() || !channel) {
      request->error = "窗口正在关闭";
      request->done = true;
      return request;
    }
    try {
      channel->InvokeMethod(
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

  bool Open(uint32_t index, uint32_t stream, std::wstring& error) {
    auto request = Invoke("openStream",
                          Map{{Value("index"), Value(static_cast<int32_t>(index))},
                              {Value("stream"), Value(static_cast<int32_t>(stream))}},
                          kOpenTimeoutMs);
    if (request->done.load() && request->ok) return true;
    error = L"SFTP源未能打开数据流";
    return false;
  }
  bool Read(uint32_t stream, uint32_t index, uint64_t offset, uint32_t length,
            std::vector<unsigned char>& bytes, std::wstring& error) {
    auto request = Invoke("readStream",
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
  void Close(uint32_t stream, uint32_t index) {
    if (!alive.load() || !channel) return;
    try {
      channel->InvokeMethod("closeStream",
                            std::make_unique<Value>(Map{
                                {Value("stream"), Value(static_cast<int32_t>(stream))},
                                {Value("index"), Value(static_cast<int32_t>(index))}}));
    } catch (...) {
      // Release paths cannot report; the delivery end retires every stream.
    }
  }
  void Finished(const hspterm::VirtualDragReport& report) {
    if (!alive.load() || !channel) return;
    List delivered;
    for (uint64_t bytes : report.delivered)
      delivered.emplace_back(Value(static_cast<int64_t>(bytes)));
    try {
      channel->InvokeMethod("finished",
                            std::make_unique<Value>(Map{
                                {Value("dropped"), Value(report.dropped)},
                                {Value("effect"), Value(static_cast<int32_t>(report.effect))},
                                {Value("errors"), Value(static_cast<int32_t>(report.errors))},
                                {Value("delivered"), Value(std::move(delivered))}}));
    } catch (...) {
      // Dart still learns the gesture result from the startDrag reply.
    }
  }

  bool Descriptors(const Map* map, std::vector<hspterm::VirtualFileDescriptor>& files) {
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

  void Handle(const flutter::MethodCall<Value>& call,
              std::unique_ptr<flutter::MethodResult<Value>> result) {
    const auto& method = call.method_name();
    if (method == "cancelDrag") {
      cancel_requested = true;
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
      result->Error("drag_files", "拖出描述符无效；请刷新后重新选择");
      return;
    }
    if (active.exchange(true)) {
      result->Error("drag_busy", "已有一次Explorer拖出正在进行");
      return;
    }
    cancel_requested = false;
    hspterm::VirtualDragReport report;
    hspterm::VirtualDragResult outcome;
    try {
      // Flutter may still hold the mouse capture from the pointer-down; OLE's
      // drag loop needs raw mouse input.
      ReleaseCapture();
      outcome = hspterm::RunVirtualFileDrag(
          files,
          [this](uint32_t index, uint32_t stream, std::wstring& error) {
            return Open(index, stream, error);
          },
          [this](uint32_t stream, uint32_t index, uint64_t offset, uint32_t length,
                 std::vector<unsigned char>& bytes, std::wstring& error) {
            return Read(stream, index, offset, length, bytes, error);
          },
          [this](uint32_t stream, uint32_t index) { Close(stream, index); },
          [this] { return cancel_requested.load(); },
          [this](const hspterm::VirtualDragReport& report) { Finished(report); },
          report);
    } catch (...) {
      outcome = hspterm::VirtualDragResult::Failed;
    }
    active = false;
    if (!alive.load()) return;  // The engine went away during the modal loop.
    if (outcome == hspterm::VirtualDragResult::Failed) {
      result->Error("drag_failed", "Windows未能开始或完成拖动；请重试或改用下载");
      return;
    }
    result->Success(Value(Map{
        {Value("dropped"), Value(report.dropped)},
        {Value("copied"), Value(report.effect == DROPEFFECT_COPY)},
    }));
  }
};

ExplorerExportBridge::ExplorerExportBridge(flutter::BinaryMessenger* messenger, HWND view)
    : impl_(std::make_unique<Impl>(messenger, view)) {}
ExplorerExportBridge::~ExplorerExportBridge() = default;
