#ifndef RUNNER_EXPLORER_EXPORT_DATA_H_
#define RUNNER_EXPLORER_EXPORT_DATA_H_

#include <windows.h>
#include <cstdint>
#include <functional>
#include <memory>
#include <string>
#include <vector>

#include "explorer_export_timing.h"

// Pure OLE virtual-file drag source: CFSTR_FILEDESCRIPTORW plus
// CFSTR_FILECONTENTS delivered as IStream objects whose Read pulls data on
// demand, the way Outlook attachments or browser downloads are dragged out.
// The shell owns pacing, progress and cancellation (its copy dialog); this
// side only answers requests. No Flutter types live here, so the file can be
// cross-checked with real MinGW headers on Linux.
//
// Lifecycle: DoDragDrop returning ends the GESTURE only. Explorer accepts a
// drop, returns from IDropTarget::Drop and only then pulls the streams from
// its copy engine (IDataObjectAsyncCapability lets it say so). The data
// object therefore outlives DoDragDrop, every IStream opens its source lazily
// on the first Read, and the delivery is final (on_finished) only when the
// shell signalled EndOperation (or read everything and reported its effect),
// or explicitly aborted through CFSTR_PERFORMEDDROPEFFECT=NONE, or released
// the data object and every stream, or stayed silent past the bounds in
// explorer_export_timing.h.
//
// Two contract details that decided whether Explorer ever pulled a byte:
// - STGMEDIUM payload members alias (one union): after assigning the real
//   member nothing else may be assigned, or the shell receives NULL with
//   S_OK (static_assert in the .cpp).
// - IStream::Read returns S_FALSE only at EOF, never for a short read at
//   the chunk boundary; CopyTo is implemented (not E_NOTIMPL).
// - The shell's copy engine may tag its CFSTR_FILEDESCRIPTORW /
//   CFSTR_FILECONTENTS request DVASPECT_COPY (Shlobj.h) instead of
//   DVASPECT_CONTENT, asks with tymed = HGLOBAL|ISTREAM|ISTORAGE and lets
//   the source pick, and addresses the first file as lindex 0 or -1: each
//   of those is served; only a request without the offered tymed bit is
//   DV_E_TYMED, without the aspect DV_E_DVASPECT, past the group
//   DV_E_LINDEX (see SupportedAspect/ResolveIndex in the .cpp).
// [UNVERIFIED native/platform] authored and syntax-checked on Linux only;
// Windows 11 drag/drop behaviour still needs a real machine.
namespace hspterm {

struct VirtualFileDescriptor {
  std::wstring name;
  unsigned long long bytes;
  bool directory;
};

// The shell reads descriptor `index` for the first time; `stream` identifies
// the native IStream that will issue later Read/Close calls. Called from
// inside IStream::Read (never from GetData, which must answer at once), so
// it may block for a bounded time. Return false with a UTF-16 `error`.
using OpenStream = std::function<bool(uint32_t index, uint32_t stream, std::wstring& error)>;
// Append up to `length` bytes read at absolute `offset`. Return false on any
// failure; the stream then reports an error to the shell.
using ReadStream = std::function<bool(uint32_t stream, uint32_t index, uint64_t offset,
                                       uint32_t length, std::vector<unsigned char>& bytes,
                                       std::wstring& error)>;
// The shell released a stream. Best effort; nothing is reportable here.
using CloseStream = std::function<void(uint32_t stream, uint32_t index)>;

// One structured diagnostic record: a fixed stage word plus numbers only.
// `ms` is when it happened (ms since DoDragDrop started), `duration_ms` how
// long the step took, `hr` a HRESULT where one applies.
struct VirtualDragTrace {
  std::string stage;
  int32_t index = -1;      // descriptor index, -1 when none
  uint32_t stream = 0;     // native stream id, 0 when none
  HRESULT hr = S_OK;
  DWORD ms = 0;
  DWORD duration_ms = 0;
  uint64_t bytes = 0;
  uint32_t count = 0;
  DWORD effect = DROPEFFECT_NONE;
};
using Trace = std::function<void(const VirtualDragTrace&)>;

struct VirtualDragReport {
  // DoDragDrop returned DRAGDROP_S_DROP: the target accepted a Drop.
  bool dropped = false;
  // The effect the target actually performed (CFSTR_PERFORMEDDROPEFFECT when
  // the target set it, otherwise the DoDragDrop effect).
  DWORD effect = DROPEFFECT_NONE;
  // Failed stream opens or reads observed on any IStream.
  uint32_t errors = 0;
  // Highest byte offset delivered, per descriptor index.
  std::vector<uint64_t> delivered;
  // Every descriptor reached its full size (EOF read) at least once.
  bool all_delivered = false;
  // How the delivery ended (explorer_export_timing.h); the final report
  // carries one of ExplorerDone/ExplorerReleased/Cancelled/*Timeout, the
  // gesture-time snapshot carries NotYet.
  DeliveryEnd end = DeliveryEnd::NotYet;
  // The shell negotiated IDataObjectAsyncCapability and what EndOperation said.
  bool async_mode = false;
  HRESULT end_hr = S_FALSE;
  DWORD end_effects = DROPEFFECT_NONE;
  // FILECONTENTS streams handed out and IStream::Read calls served.
  uint32_t streams = 0;
  uint32_t read_calls = 0;
  // Durations, all from DoDragDrop start: the gesture itself, the first
  // GiveFeedback with a non-NONE effect (the hover turned into "copy"), the
  // first IStream::Read, and the whole delivery.
  uint32_t gesture_ms = 0;
  uint32_t first_accept_ms = 0;  // 0 = never
  uint32_t first_read_ms = 0;    // 0 = never
  uint32_t total_ms = 0;
};

enum class VirtualDragResult { Dropped, Cancelled, Failed };

// Handle on a delivery that may still be running after RunVirtualFileDrag
// returned. Keep it until on_finished ran; Abort() ends it now (window
// closing): later shell reads fail and on_finished runs once.
class VirtualDelivery {
 public:
  virtual ~VirtualDelivery() = default;
  virtual void Abort() = 0;
  virtual bool finished() const = 0;
};

// Runs DoDragDrop on the current STA thread. Blocks in the OLE modal loop
// until the GESTURE ends; `report` then describes the gesture and the bytes
// delivered so far. `delivery` receives the handle to the still-running
// delivery (null when the gesture could not start); `on_finished` runs
// exactly once when the delivery is really over (see the header comment),
// possibly long after this returned, always on this thread while it pumps
// messages. Callbacks run on this thread and must pump messages while
// waiting for the Dart side (PumpMessagesUntil); a plain wait deadlocks the
// reply.
VirtualDragResult RunVirtualFileDrag(const std::vector<VirtualFileDescriptor>& files,
                                     OpenStream open, ReadStream read, CloseStream close,
                                     std::function<bool()> cancel_requested, Trace trace,
                                     std::function<void(const VirtualDragReport&)> on_finished,
                                     VirtualDragReport& report,
                                     std::shared_ptr<VirtualDelivery>& delivery);

// Pumps this thread's window and COM messages until `done` or `timeout_ms`
// (INFINITE waits forever). Returns done(). WM_QUIT is preserved for the outer
// loop. Nested dispatch is what lets Flutter deliver a Dart reply while a
// synchronous COM call waits.
bool PumpMessagesUntil(const std::function<bool()>& done, DWORD timeout_ms);

}  // namespace hspterm

#endif  // RUNNER_EXPLORER_EXPORT_DATA_H_
