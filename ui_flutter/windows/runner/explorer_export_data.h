#ifndef RUNNER_EXPLORER_EXPORT_DATA_H_
#define RUNNER_EXPLORER_EXPORT_DATA_H_

#include <windows.h>
#include <cstdint>
#include <functional>
#include <string>
#include <vector>

// Pure OLE virtual-file drag source: CFSTR_FILEDESCRIPTORW plus
// CFSTR_FILECONTENTS delivered as IStream objects whose Read pulls data on
// demand, the way Outlook attachments or browser downloads are dragged out.
// The shell owns pacing, progress and cancellation (its copy dialog); this
// side only answers requests. No Flutter types live here, so the file can be
// cross-checked with real MinGW headers on Linux.
// [UNVERIFIED native/platform] authored and syntax-checked on Linux only;
// Windows 11 drag/drop behaviour still needs a real machine.
namespace hspterm {

struct VirtualFileDescriptor {
  std::wstring name;
  unsigned long long bytes;
  bool directory;
};

// The shell requested the contents of descriptor `index`; `stream` identifies
// the new native IStream for later Read/Close calls. Return false with a
// UTF-16 `error` when no stream can be provided.
using OpenStream = std::function<bool(uint32_t index, uint32_t stream, std::wstring& error)>;
// Append up to `length` bytes read at absolute `offset`. Return false on any
// failure; the stream then reports an error to the shell.
using ReadStream = std::function<bool(uint32_t stream, uint32_t index, uint64_t offset,
                                       uint32_t length, std::vector<unsigned char>& bytes,
                                       std::wstring& error)>;
// The shell released a stream. Best effort; nothing is reportable here.
using CloseStream = std::function<void(uint32_t stream, uint32_t index)>;

struct VirtualDragReport {
  // DoDragDrop returned DRAGDROP_S_DROP: the target accepted a Drop.
  bool dropped;
  // The effect the target actually performed (CFSTR_PERFORMEDDROPEFFECT when
  // the target set it, otherwise the DoDragDrop effect).
  DWORD effect;
  // Failed stream opens or reads observed on any IStream.
  uint32_t errors;
  // Highest byte offset delivered, per descriptor index.
  std::vector<uint64_t> delivered;
};

enum class VirtualDragResult { Dropped, Cancelled, Failed };

// Runs DoDragDrop on the current STA thread. Blocks in the OLE modal loop until
// the gesture ends; `report` then describes the gesture. `on_finished` runs
// exactly once after the gesture ended AND the shell released every object of
// this drag (so no further read can arrive), possibly before this returns.
// Callbacks run on this thread and must pump messages while waiting for the
// Dart side (PumpMessagesUntil); a plain wait deadlocks the reply.
VirtualDragResult RunVirtualFileDrag(const std::vector<VirtualFileDescriptor>& files,
                                     OpenStream open, ReadStream read, CloseStream close,
                                     std::function<bool()> cancel_requested,
                                     std::function<void(const VirtualDragReport&)> on_finished,
                                     VirtualDragReport& report);

// Pumps this thread's window and COM messages until `done` or `timeout_ms`
// (INFINITE waits forever). Returns done(). WM_QUIT is preserved for the outer
// loop. Nested dispatch is what lets Flutter deliver a Dart reply while a
// synchronous COM call waits.
bool PumpMessagesUntil(const std::function<bool()>& done, DWORD timeout_ms);

}  // namespace hspterm

#endif  // RUNNER_EXPLORER_EXPORT_DATA_H_
