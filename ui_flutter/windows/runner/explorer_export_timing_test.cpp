// Host-only unit test for the delivery end decision (no Windows headers).
// Run on any machine with g++ (one command, see the repository notes):
//   g++ -std=c++17 -Wall -Wextra -Werror explorer_export_timing_test.cpp
// followed by ./a.out. It is not part of the runner CMake target; the OLE
// objects themselves can only be exercised on Windows
// ([UNVERIFIED native/platform]).
#include "explorer_export_timing.h"

#include <cstdio>
#include <cstdlib>

namespace {
using hspterm::DeliveryEnd;
int failures = 0;
void expect(DeliveryEnd actual, DeliveryEnd wanted, const char* what, uint32_t now) {
  if (actual != wanted) {
    std::fprintf(stderr, "FAIL %s (now=%u): got %s, wanted %s\n", what, now,
                 hspterm::Name(actual), hspterm::Name(wanted));
    ++failures;
  }
}
}  // namespace

int main() {
  using hspterm::DeliveryEnd;
  using hspterm::DeliveryFacts;
  // A drop accepted at t=1000; the shell still holds the data object.
  auto dropped = [](uint32_t now) {
    DeliveryFacts f;
    f.drag_returned = true;
    f.external_refs = 1;
    f.returned_at_ms = 1000;
    f.last_activity_ms = 1000;
    f.now_ms = now;
    return f;
  };

  // The gesture alone never ends a delivery: not at return, not after the
  // settle delay, not before the no-pull bound.
  {
    DeliveryFacts f = dropped(1000);
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "at return", f.now_ms);
    f.now_ms = 1000 + hspterm::kSettleMs;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "after settle, held", f.now_ms);
  }
  // Explorer pulled a stream right after the drop and keeps reading: the
  // delivery stays open as long as streams are live, whatever the clock.
  {
    DeliveryFacts f = dropped(1000 + hspterm::kSettleMs);
    f.streams_opened = 1;
    f.live_streams = 1;
    f.last_activity_ms = f.now_ms;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "live stream", f.now_ms);
    f.now_ms += 10 * 60 * 1000;
    f.last_activity_ms = f.now_ms - 1000;
    f.active_reads = 1;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "reading for hours", f.now_ms);
  }
  // Streams were handed out, read to EOF and released, then EndOperation:
  // that is the completion signal, even if the object is still referenced.
  {
    DeliveryFacts f = dropped(1500);
    f.streams_opened = 3;
    f.end_operation = true;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::ExplorerDone, "EndOperation", f.now_ms);
  }
  // Same, but the shell simply releases everything without EndOperation:
  // done once the external reference count settles at zero.
  {
    DeliveryFacts f = dropped(1000 + hspterm::kSettleMs - 1);
    f.streams_opened = 3;
    f.external_refs = 0;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "released, before settle", f.now_ms);
    f.now_ms = 1000 + hspterm::kSettleMs;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::ExplorerReleased, "released", f.now_ms);
  }
  // Nothing was ever pulled: cancelled by the no-pull bound, not before.
  {
    DeliveryFacts f = dropped(1000 + hspterm::kNoPullTimeoutMs - 1);
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "no pull, early", f.now_ms);
    f.now_ms = 1000 + hspterm::kNoPullTimeoutMs;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NoPullTimeout, "no pull, bound", f.now_ms);
  }
  // Streams were pulled, all released, but the shell keeps the object and
  // never says done: the idle bound ends it (bytes already delivered).
  {
    DeliveryFacts f = dropped(2000);
    f.streams_opened = 2;
    f.last_activity_ms = 2000;
    f.now_ms = 2000 + hspterm::kIdleTimeoutMs - 1;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "idle, early", f.now_ms);
    f.now_ms = 2000 + hspterm::kIdleTimeoutMs;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::IdleTimeout, "idle, bound", f.now_ms);
  }
  // A stream is held open but never read: the idle bound still applies.
  {
    DeliveryFacts f = dropped(2000);
    f.streams_opened = 1;
    f.live_streams = 1;
    f.last_activity_ms = 2000;
    f.now_ms = 2000 + hspterm::kIdleTimeoutMs;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::IdleTimeout, "held stream idle", f.now_ms);
    // Recent activity keeps it alive.
    f.last_activity_ms = f.now_ms - 1;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "held stream active", f.now_ms);
  }
  // An explicit stop ends it at once unless a Read is being served.
  {
    DeliveryFacts f = dropped(1200);
    f.cancel_requested = true;
    f.live_streams = 2;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::Cancelled, "cancel", f.now_ms);
    f.active_reads = 1;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "cancel during read", f.now_ms);
    f.active_reads = 0;
    f.end_operation = true;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::ExplorerDone, "shell wins over cancel", f.now_ms);
  }
  // Tick wrap-around (GetTickCount wraps every 49.7 days) is harmless.
  {
    DeliveryFacts f;
    f.drag_returned = true;
    f.external_refs = 0;
    f.returned_at_ms = 0xfffffff0u;
    f.last_activity_ms = 0xfffffff0u;
    f.now_ms = 0xfffffff0u + hspterm::kSettleMs;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::ExplorerReleased, "tick wrap", f.now_ms);
  }
  // Before DoDragDrop returns nothing ends, whatever else is true.
  {
    DeliveryFacts f;
    f.end_operation = true;
    f.cancel_requested = true;
    expect(hspterm::DecideDeliveryEnd(f), DeliveryEnd::NotYet, "gesture in progress", f.now_ms);
  }
  if (failures) {
    std::fprintf(stderr, "%d failure(s)\n", failures);
    return EXIT_FAILURE;
  }
  std::puts("explorer_export_timing: all cases passed");
  return EXIT_SUCCESS;
}
