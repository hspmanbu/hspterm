#ifndef RUNNER_EXPLORER_EXPORT_H_
#define RUNNER_EXPLORER_EXPORT_H_

#include <flutter/binary_messenger.h>
#include <windows.h>
#include <memory>

// Outgoing Explorer virtual files: the runner owns the OLE data object and
// DoDragDrop; Dart answers every on-demand stream request with a bounded chunk
// read from the SFTP source. Nothing is written to this app's local disk.
// [UNVERIFIED native/platform] authored on Linux; needs a Windows 11 machine.
class ExplorerExportBridge {
 public:
  ExplorerExportBridge(flutter::BinaryMessenger* messenger, HWND view);
  ~ExplorerExportBridge();
  ExplorerExportBridge(const ExplorerExportBridge&) = delete;
  ExplorerExportBridge& operator=(const ExplorerExportBridge&) = delete;

 private:
  struct Impl;
  std::unique_ptr<Impl> impl_;
};

#endif  // RUNNER_EXPLORER_EXPORT_H_
