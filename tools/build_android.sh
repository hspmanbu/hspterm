#!/usr/bin/env bash
# HSPTerm Android stage 1: build the installable arm64-v8a release APK.
#
# flutter build apk --release --target lib/workbench_main.dart --target-platform android-arm64
#
# The Gradle task cargoBuildAndroid (ui_flutter/android/app/build.gradle.kts) runs
#   cargo build -p hspterm-frb-bridge --release --locked --target aarch64-linux-android
# with the pinned NDK 25.2.9519653 toolchain injected through environment variables only
# (.cargo/config.toml and the Linux/Windows CMake builds stay untouched), then copies and
# strips the cdylib to ui_flutter/android/app/src/main/jniLibs/arm64-v8a/libhspterm_frb_bridge.so.
# Nothing is downloaded when NDK 25.2.9519653 is already installed under $ANDROID_HOME/ndk.
#
# Size (Android only, desktop untouched):
#   - the Rust cdylib is built with thin LTO, one codegen unit and debuginfo stripped
#     (CARGO_PROFILE_RELEASE_* overrides; no panic=abort, the FRB/FFI boundary keeps unwind)
#   - the 16.4 MB Noto Sans CJK SC asset is replaced by the GB2312 subset from
#     tools/subset_android_font.sh inside the APK (overlayAndroidFontSubset* in Gradle)
#   - Dart DWARF symbols go to ui_flutter/build/symbols/android-arm64 (--split-debug-info,
#     no --obfuscate: Dart names/messages stay readable; `flutter symbolize` resolves frames)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
NDK_VERSION=25.2.9519653
RUST_TARGET=aarch64-linux-android
SYMBOLS_DIR="$ROOT/ui_flutter/build/symbols/android-arm64"
FONT_SUBSET="$ROOT/ui_flutter/android/font-subset/NotoSansCJKsc-AndroidSubset.otf"
FONT_FULL="$ROOT/ui_flutter/assets/fonts/NotoSansCJKsc-Regular.otf"

case "$(uname -s)" in
    Linux) HOST_TAG=linux-x86_64 ;;
    Darwin) HOST_TAG=darwin-x86_64 ;;
    *) echo "unsupported build host: $(uname -s)" >&2; exit 1 ;;
esac

: "${ANDROID_HOME:=/opt/android-sdk}"
export ANDROID_HOME
export ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-$ANDROID_HOME}"
export ANDROID_NDK_HOME="${ANDROID_NDK_HOME:-$ANDROID_HOME/ndk/$NDK_VERSION}"
# rustup proxies (cargo/rustup) and flutter/dart must be on PATH: flutter build apk forwards PATH
# to Gradle, and the cargokit build tool used by super_native_extensions resolves rustup and dart
# through it.
export PATH="$HOME/.cargo/bin:/opt/flutter/bin:$PATH"

# Cargo applies CARGO_PROFILE_RELEASE_* on top of the [profile.release] defaults for every
# cargo invocation of this build chain (the Gradle task sets the same three values itself).
export CARGO_PROFILE_RELEASE_LTO=thin
export CARGO_PROFILE_RELEASE_CODEGEN_UNITS=1
export CARGO_PROFILE_RELEASE_STRIP=debuginfo

TOOLCHAIN="$ANDROID_HOME/ndk/$NDK_VERSION/toolchains/llvm/prebuilt/$HOST_TAG/bin"
for tool in "$TOOLCHAIN/clang" "$TOOLCHAIN/llvm-ar" "$TOOLCHAIN/llvm-strip"; do
    [ -x "$tool" ] || { echo "missing NDK $NDK_VERSION tool: $tool" >&2; exit 1; }
done
command -v cargo >/dev/null 2>&1 || { echo "cargo not found; install Rustup (https://rustup.rs)" >&2; exit 1; }
command -v flutter >/dev/null 2>&1 || { echo "flutter not found (expected /opt/flutter/bin)" >&2; exit 1; }

# rust-toolchain.toml in $ROOT pins the Rust toolchain; the Android target must be installed.
rustup target list --installed | grep -qx "$RUST_TARGET" || rustup target add "$RUST_TARGET"

# Android-only CJK font subset (needs python3 + fonttools only when (re)generated).
if [ ! -f "$FONT_SUBSET" ] || [ "$FONT_FULL" -nt "$FONT_SUBSET" ]; then
    echo "==> tools/subset_android_font.sh (Android-only Noto Sans CJK SC subset)"
    "$ROOT/tools/subset_android_font.sh"
fi

echo "==> flutter build apk --release (lib/workbench_main.dart, android-arm64, NDK $NDK_VERSION, thin-LTO cdylib, GB2312 CJK font)"
(cd "$ROOT/ui_flutter" && flutter build apk --release --target lib/workbench_main.dart --target-platform android-arm64 --split-debug-info="$SYMBOLS_DIR")

APK="$ROOT/ui_flutter/build/app/outputs/flutter-apk/app-release.apk"
[ -f "$APK" ] || { echo "APK missing: $APK" >&2; exit 1; }
# Collect the listing first: grep -q closes the pipe early and set -o pipefail would turn the
# resulting SIGPIPE into a failure.
APK_LIBS=$(unzip -l "$APK" | grep "lib/" || true)
grep "lib/arm64-v8a/libhspterm_frb_bridge.so" <<< "$APK_LIBS" > /dev/null || {
    echo "lib/arm64-v8a/libhspterm_frb_bridge.so missing in $APK" >&2; exit 1;
}
APK_FONT=$(unzip -l "$APK" | grep "assets/flutter_assets/assets/fonts/NotoSansCJKsc-Regular.otf" || true)
[ -n "$APK_FONT" ] || { echo "NotoSansCJKsc-Regular.otf missing in $APK" >&2; exit 1; }
# The subset is ~3 MB; the full asset is 16.4 MB. Fail if the overlay did not land.
APK_FONT_BYTES=$(awk '{print $1}' <<< "$APK_FONT")
[ "$APK_FONT_BYTES" -lt 6000000 ] || {
    echo "APK still carries the full CJK font ($APK_FONT_BYTES bytes); overlayAndroidFontSubsetRelease did not run" >&2; exit 1;
}
[ -f "$SYMBOLS_DIR/app.android-arm64.symbols" ] || {
    echo "Dart symbols missing: $SYMBOLS_DIR/app.android-arm64.symbols" >&2; exit 1;
}
echo "APK: $APK ($(du -h "$APK" | cut -f1))"
echo "$APK_LIBS"
echo "CJK font in APK: ${APK_FONT_BYTES} bytes (GB2312 subset; full font is $(stat -c %s "$FONT_FULL") bytes)"
echo "Dart symbols (flutter symbolize -d): $SYMBOLS_DIR/app.android-arm64.symbols"
