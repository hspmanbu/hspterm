#ifndef RUNNER_EXPLORER_EXPORT_H_
#define RUNNER_EXPLORER_EXPORT_H_

#include <flutter/binary_messenger.h>
#include <windows.h>
#include <memory>

// Outgoing Explorer virtual files: the runner owns the OLE data object and
// DoDragDrop; Dart answers every on-demand stream request with a bounded chunk
// read from the SFTP source. Nothing is written to this app's local disk.
// The gesture (startDrag reply) and the delivery (finished) are separate: the
// data object outlives DoDragDrop because Explorer pulls CFSTR_FILECONTENTS
// from its copy thread after Drop returned. Diagnostics go native→Dart as
// fixed stage words plus numbers (`diagnostic`), never paths or names; every
// native stage and every Dart decision (`trace`) is also written to the
// Windows debug output with OutputDebugStringW, so the call order of one
// drag is readable with DebugView even when the launch's run log is lost.
// [UNVERIFIED native/platform] authored on Linux; needs a Windows 11 machine.
class ExplorerExportBridge {
 public:
  ExplorerExportBridge(flutter::BinaryMessenger* messenger, HWND view);
  ~ExplorerExportBridge();
  ExplorerExportBridge(const ExplorerExportBridge&) = delete;
  ExplorerExportBridge& operator=(const ExplorerExportBridge&) = delete;

 private:
  struct Impl;
  struct Link;  // state shared with deliveries that outlive the gesture
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_EXPLORER_EXPORT_H_
