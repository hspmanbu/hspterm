#ifndef RUNNER_EXPLORER_EXPORT_TIMING_H_
#define RUNNER_EXPLORER_EXPORT_TIMING_H_

#include <cstdint>

// When is a virtual-file delivery over? Pure decision logic, no Windows
// types, so it compiles and runs on any host (see
// explorer_export_timing_test.cpp); explorer_export_data.cpp feeds it live
// facts from the OLE objects.
//
// DoDragDrop returning says only that the GESTURE ended. Explorer accepts a
// drop, returns from IDropTarget::Drop and pulls CFSTR_FILECONTENTS streams
// afterwards from its copy engine, so the delivery ends when the shell says
// so (IDataObjectAsyncCapability::EndOperation), or lets go (releases the
// data object and every IStream), or stayed silent past a bounded wait.
namespace hspterm {

// Explorer accepted the drop but never asked for a single stream: that long
// after DoDragDrop returned the delivery is declared untaken.
constexpr uint32_t kNoPullTimeoutMs = 15 * 1000;
// The shell holds the data object or a stream but nothing happens (no Read,
// open, release): its copy is stuck or waiting on a dialog nobody answers.
constexpr uint32_t kIdleTimeoutMs = 120 * 1000;
// Right after DoDragDrop returns OLE and the target still tear down their
// own references; a zero external count is only believed after this long.
constexpr uint32_t kSettleMs = 1 * 1000;

enum class DeliveryEnd : uint8_t {
  NotYet,
  // IDataObjectAsyncCapability::EndOperation, or every descriptor read to
  // EOF and the shell reported the effect it performed: the shell finished
  // (or aborted) its copy and will not touch the object again.
  ExplorerDone,
  // Nobody but this process holds the data object and no stream is open.
  ExplorerReleased,
  // The application asked to stop (queue cancel, exit).
  Cancelled,
  // Dropped, then the shell reported DROPEFFECT_NONE through
  // CFSTR_PERFORMEDDROPEFFECT: it aborted its own copy (its dialog was
  // cancelled, or the copy failed) and will read nothing more.
  ExplorerAborted,
  // Dropped, but the shell never requested a stream before the bound.
  NoPullTimeout,
  // Streams were handed out, then nothing happened before the bound.
  IdleTimeout,
};

inline bool TimedOut(DeliveryEnd end) {
  return end == DeliveryEnd::NoPullTimeout || end == DeliveryEnd::IdleTimeout;
}

inline const char* Name(DeliveryEnd end) {
  switch (end) {
    case DeliveryEnd::NotYet: return "NotYet";
    case DeliveryEnd::ExplorerDone: return "ExplorerDone";
    case DeliveryEnd::ExplorerReleased: return "ExplorerReleased";
    case DeliveryEnd::Cancelled: return "Cancelled";
    case DeliveryEnd::ExplorerAborted: return "ExplorerAborted";
    case DeliveryEnd::NoPullTimeout: return "NoPullTimeout";
    case DeliveryEnd::IdleTimeout: return "IdleTimeout";
  }
  return "Unknown";
}

// One snapshot of the delivery, all ticks in GetTickCount milliseconds
// (wraps are handled by unsigned subtraction).
struct DeliveryFacts {
  bool drag_returned = false;     // DoDragDrop returned
  bool end_operation = false;     // the shell signalled EndOperation
  bool cancel_requested = false;  // the application asked to stop
  // The shell accepted the drop and later set CFSTR_PERFORMEDDROPEFFECT to
  // DROPEFFECT_NONE: its copy is over and nothing more will be read.
  bool shell_aborted = false;
  bool all_delivered = false;     // every descriptor reached EOF at least once
  bool performed_reported = false;  // the shell set CFSTR_PERFORMEDDROPEFFECT
  int live_streams = 0;           // IStream objects the shell still holds
  int active_reads = 0;           // IStream::Read calls being served now
  int external_refs = 0;          // data object references held by others
  uint32_t streams_opened = 0;    // FILECONTENTS streams ever handed out
  uint32_t now_ms = 0;
  uint32_t returned_at_ms = 0;    // when DoDragDrop returned
  uint32_t last_activity_ms = 0;  // last open/read/release by the shell
};

inline DeliveryEnd DecideDeliveryEnd(const DeliveryFacts& f) {
  if (!f.drag_returned) return DeliveryEnd::NotYet;
  if (f.end_operation) return DeliveryEnd::ExplorerDone;
  // An explicit stop waits for the Read being served (its bytes are already
  // on the wire) and nothing else.
  if (f.cancel_requested) return f.active_reads > 0 ? DeliveryEnd::NotYet : DeliveryEnd::Cancelled;
  // The shell's own abort (performed effect NONE) ends it the same way: no
  // read follows it, so waiting for a release or EndOperation only delays
  // the queue's final state.
  if (f.shell_aborted) return f.active_reads > 0 ? DeliveryEnd::NotYet : DeliveryEnd::ExplorerAborted;
  if (f.active_reads > 0) return DeliveryEnd::NotYet;
  const uint32_t since_return = f.now_ms - f.returned_at_ms;
  const uint32_t idle = f.now_ms - f.last_activity_ms;
  if (since_return < kSettleMs) return DeliveryEnd::NotYet;
  // Every byte was pulled, no stream is open and the shell said what it did:
  // the copy is over even if the shell keeps the object referenced without
  // ever calling EndOperation (then the idle bound would keep the queue
  // "delivering" for two minutes).
  if (f.live_streams == 0 && f.streams_opened > 0 && f.all_delivered && f.performed_reported) {
    return DeliveryEnd::ExplorerDone;
  }
  if (f.live_streams > 0) {
    return idle >= kIdleTimeoutMs ? DeliveryEnd::IdleTimeout : DeliveryEnd::NotYet;
  }
  if (f.external_refs > 0) {
    if (f.streams_opened == 0) {
      return since_return >= kNoPullTimeoutMs ? DeliveryEnd::NoPullTimeout : DeliveryEnd::NotYet;
    }
    return idle >= kIdleTimeoutMs ? DeliveryEnd::IdleTimeout : DeliveryEnd::NotYet;
  }
  return DeliveryEnd::ExplorerReleased;
}

}  // namespace hspterm

#endif  // RUNNER_EXPLORER_EXPORT_TIMING_H_
