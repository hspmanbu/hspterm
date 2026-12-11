#!/usr/bin/env bash
# HSPTerm Android: regenerate the Android-only Noto Sans CJK SC subset.
#
# pubspec.yaml ships the full ui_flutter/assets/fonts/NotoSansCJKsc-Regular.otf
# (16.4 MB, 65k glyphs) to every platform. Android instead overlays the GB2312
# subset produced here onto the merged Flutter assets (see the
# overlayAndroidFontSubset* task in ui_flutter/android/app/build.gradle.kts), so
# the APK carries ~3 MB instead of 16 MB. Windows/Linux keep the full font.
#
# Character set (see the python block below for the exact ranges):
#   - all 6763 GB2312 hanzi, decoded straight from the GB2312 code table
#   - ASCII, Latin-1 Supplement, fullwidth ASCII variants
#   - Chinese punctuation (、。〈〉《》「」『』【】〔〕, curly quotes, —, …, ℃, ※)
#   - common symbols (→←↑↓ ★☆ √ ×÷ ± ≤ ≥ ≠ ≈ ∞ ①-⑳ ▸▾●○■□ …)
#   - the pinyin tone vowels that GB2312 itself carries (āáǎà ēéěè …)
# Characters outside the set are not in the bundled font; on Android Flutter
# falls back to the system CJK font for them.
#
# Requirements: python3 with fonttools (auto-installed with `pip install --user
# fonttools` when missing). Reproduce: bash tools/subset_android_font.sh
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SRC="$ROOT/ui_flutter/assets/fonts/NotoSansCJKsc-Regular.otf"
OUT_DIR="$ROOT/ui_flutter/android/font-subset"
OUT="$OUT_DIR/NotoSansCJKsc-AndroidSubset.otf"

[ -f "$SRC" ] || { echo "source font missing: $SRC" >&2; exit 1; }

if ! python3 -c "import fontTools" >/dev/null 2>&1; then
    echo "==> fonttools not found; installing with pip (--user)"
    python3 -m pip install --user fonttools >/dev/null 2>&1 \
        || python3 -m pip install --user fonttools --break-system-packages >/dev/null
fi
python3 -c "import fontTools; print('==> fonttools', fontTools.version)"

mkdir -p "$OUT_DIR"
TMP_CHARSET=$(mktemp "${TMPDIR:-/tmp}/hspterm-font-charset.XXXXXX")
trap 'rm -f "$TMP_CHARSET"' EXIT

python3 - "$SRC" "$OUT" "$TMP_CHARSET" <<'PY'
import sys
from fontTools import subset
from fontTools.ttLib import TTFont

src, out, charset_file = sys.argv[1:4]

# --- character set -----------------------------------------------------------
codepoints = set()

def add_range(first, last=None):
    codepoints.update(range(first, (last if last is not None else first) + 1))

# All 6763 GB2312 hanzi: lead byte 0xB0-0xF7 (rows 16-87), trail 0xA1-0xFE.
hanzi = set()
for lead in range(0xB0, 0xF8):
    for trail in range(0xA1, 0xFF):
        try:
            hanzi.add(bytes([lead, trail]).decode("gb2312"))
        except UnicodeDecodeError:
            pass
assert len(hanzi) == 6763, len(hanzi)
codepoints.update(ord(c) for c in hanzi)

add_range(0x0020, 0x007E)   # ASCII (basic Latin)
add_range(0x00A0, 0x00FF)   # Latin-1 Supplement (©®°±µ¶·×÷ …)
add_range(0x2000, 0x206F)   # General Punctuation (‘’“”‐―…‰′″•※ ‥ …)
add_range(0x2190, 0x2193)   # ← ↑ → ↓
for cp in (0x221A, 0x221E, 0x2260, 0x2264, 0x2265, 0x2248):  # √ ∞ ≠ ≤ ≥ ≈
    add_range(cp)
add_range(0x25A0, 0x25FF)   # ■□▪▲△▼▽◂▸▾ ●○◆◇ …
add_range(0x2605, 0x2606)   # ★ ☆
add_range(0x2103)           # ℃
add_range(0x20AC)           # €
add_range(0x3000, 0x303F)   # 、。〃〈〉《》「」『』【】〔〕〖〗 …
add_range(0xFF01, 0xFF5E)   # ！＂＃％＆＇（）＊＋，－．／０-９：；＜＝＞？＠Ａ-Ｚ［＼］＾＿｀ａ-ｚ｛｜｝～
add_range(0x2460, 0x2473)   # ①-⑳
# Pinyin tone vowels (GB2312 row 08): āáǎà ēéěè īíǐì ōóǒò ūúǔù ǖǘǚǜ
codepoints.update(ord(c) for c in "āáǎàēéěèīíǐìōóǒòūúǔùǖǘǚǜ")

font = TTFont(src)
cmap = font.getBestCmap()
present = codepoints & set(cmap)
missing = sorted(codepoints - set(cmap))
font.close()
with open(charset_file, "w", encoding="utf-8") as f:
    f.write(",".join(f"U+{cp:04X}" for cp in sorted(codepoints)))
print(f"==> charset: {len(codepoints)} code points ({len(hanzi)} GB2312 hanzi), "
      f"{len(present)} in the source font, {len(missing)} absent")

# --- subset ------------------------------------------------------------------
# pyftsubset's default layout-feature list (locl, ccmp, kern, vert, ...) is
# kept; Noto's opt-in-only features (trad/jp78/fwid/...) are dropped. Hinting is
# kept so glyph rasterisation is identical to the full font, and the .notdef
# outline is kept so an unresolved glyph renders as the font's own box.
subset.main([
    src,
    f"--unicodes-file={charset_file}",
    f"--output-file={out}",
    "--notdef-outline",
])
PY

echo "==> wrote $OUT ($(du -h "$OUT" | cut -f1))"
