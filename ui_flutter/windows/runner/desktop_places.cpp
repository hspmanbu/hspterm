#include "desktop_places.h"

#include <windows.h>

#include <objbase.h>
#include <shlobj.h>

#include <string>

namespace {

// The shell's known folder, wherever the profile keeps it (a Desktop or
// Documents redirected to OneDrive is found there, which no environment
// variable knows); empty when the profile has none.
std::wstring KnownFolder(REFKNOWNFOLDERID id) {
  PWSTR path = nullptr;
  std::wstring result;
  if (SUCCEEDED(SHGetKnownFolderPath(id, KF_FLAG_DEFAULT, nullptr, &path)) &&
      path != nullptr) {
    result = path;
    CoTaskMemFree(path);
  }
  return result;
}

std::string Utf8(const std::wstring& wide) {
  if (wide.empty()) return {};
  const int size = WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS,
                                       wide.c_str(), -1, nullptr, 0, nullptr,
                                       nullptr);
  if (size <= 0) return {};
  std::string out(static_cast<size_t>(size), '\0');
  WideCharToMultiByte(CP_UTF8, WC_ERR_INVALID_CHARS, wide.c_str(), -1,
                      out.data(), size, nullptr, nullptr);
  out.resize(static_cast<size_t>(size - 1));
  return out;
}

const char* DriveKind(UINT type) {
  switch (type) {
    case DRIVE_REMOVABLE:
      return "removable";
    case DRIVE_FIXED:
      return "fixed";
    case DRIVE_REMOTE:
      return "remote";
    case DRIVE_CDROM:
      return "cdrom";
    case DRIVE_RAMDISK:
      return "ramdisk";
    default:
      return "other";
  }
}

}  // namespace

flutter::EncodableMap DesktopPlacesReply() {
  flutter::EncodableMap folders;
  folders.emplace(flutter::EncodableValue("home"),
                  flutter::EncodableValue(Utf8(KnownFolder(FOLDERID_Profile))));
  folders.emplace(
      flutter::EncodableValue("desktop"),
      flutter::EncodableValue(Utf8(KnownFolder(FOLDERID_Desktop))));
  folders.emplace(
      flutter::EncodableValue("documents"),
      flutter::EncodableValue(Utf8(KnownFolder(FOLDERID_Documents))));
  folders.emplace(
      flutter::EncodableValue("downloads"),
      flutter::EncodableValue(Utf8(KnownFolder(FOLDERID_Downloads))));

  // The lettered drives as the system lists them (no media access: an
  // empty card-reader slot or a disconnected network drive costs nothing),
  // typed by GetDriveTypeW; a letter with no volume is left out.
  flutter::EncodableList drives;
  const DWORD length = GetLogicalDriveStringsW(0, nullptr);
  if (length > 0) {
    std::wstring buffer(static_cast<size_t>(length) + 1, L'\0');
    const DWORD written =
        GetLogicalDriveStringsW(length + 1, buffer.data());
    if (written > 0 && written <= length + 1) {
      for (size_t i = 0; i < written;) {
        const std::wstring entry(buffer.c_str() + i);
        i += entry.size() + 1;
        if (entry.size() < 2 || entry[1] != L':') continue;
        const UINT type = GetDriveTypeW(entry.c_str());
        if (type == DRIVE_NO_ROOT_DIR || type == DRIVE_UNKNOWN) continue;
        flutter::EncodableMap drive;
        drive.emplace(flutter::EncodableValue("path"),
                      flutter::EncodableValue(Utf8(entry.substr(0, 2))));
        drive.emplace(flutter::EncodableValue("kind"),
                      flutter::EncodableValue(DriveKind(type)));
        drives.emplace_back(flutter::EncodableValue(drive));
      }
    }
  }

  flutter::EncodableMap reply;
  reply.emplace(flutter::EncodableValue("folders"), flutter::EncodableValue(folders));
  reply.emplace(flutter::EncodableValue("drives"), flutter::EncodableValue(drives));
  return reply;
}
