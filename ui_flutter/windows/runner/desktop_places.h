#ifndef RUNNER_DESKTOP_PLACES_H_
#define RUNNER_DESKTOP_PLACES_H_

#include <flutter/encodable_value.h>

// The desktop's well-known folders and mounted drive letters for the
// 本地文件 panel's location menu (the `desktopPlaces` method of
// hspterm/prototype_window): {"folders": {"home", "desktop", "documents",
// "downloads"}, "drives": [{"path": "C:", "kind": "fixed" | "removable" |
// "remote" | "cdrom" | "ramdisk" | "other"}]}. A folder the profile does
// not have comes back empty; a letter with no volume behind it (an empty
// card-reader slot) is left out.
flutter::EncodableMap DesktopPlacesReply();

#endif  // RUNNER_DESKTOP_PLACES_H_
