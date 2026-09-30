#!/bin/zsh
# Build against the active SDK and Homebrew VapourSynth; optional output path.
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
OUTPUT="${1:-$HERE/libvsvt.dylib}"
BREW_PREFIX="${HOMEBREW_PREFIX:-$(brew --prefix 2>/dev/null)}"
[ -n "$BREW_PREFIX" ] || { echo "Homebrew not found; set HOMEBREW_PREFIX" >&2; exit 1; }
SDK="$(xcrun --sdk macosx --show-sdk-path)"
SDK_VERSION="$(xcrun --sdk macosx --show-sdk-version)"
[ "${SDK_VERSION%%.*}" -ge 26 ] || { echo "macOS SDK 26+ required (install current Command Line Tools)" >&2; exit 1; }
VSINC="$(/bin/ls -d "$BREW_PREFIX"/opt/vapoursynth/libexec/lib/python*/site-packages/vapoursynth/include 2>/dev/null | head -1)"
[ -z "$VSINC" ] && VSINC="$(/bin/ls -d "$BREW_PREFIX"/lib/python*/site-packages/vapoursynth/include 2>/dev/null | head -1)"
[ -n "$VSINC" ] || { echo "vapoursynth headers not found (brew install vapoursynth)" >&2; exit 1; }
# Keep macOS 26 compatibility even when building with a newer SDK.
TEMP_OUTPUT="$(mktemp "${OUTPUT}.XXXXXX")"
trap 'rm -f "$TEMP_OUTPUT"' EXIT
xcrun --sdk macosx clang++ -dynamiclib -fobjc-arc -O2 -std=c++17 \
  -isysroot "$SDK" -mmacosx-version-min=26.0 -Wl,-install_name,@rpath/libvsvt.dylib "$HERE/vsvt.mm" -o "$TEMP_OUTPUT" -I"$VSINC" \
  -framework Foundation -framework VideoToolbox -framework CoreVideo -framework CoreMedia -framework AVFoundation
chmod 755 "$TEMP_OUTPUT"
mv -f "$TEMP_OUTPUT" "$OUTPUT"
echo "Built $OUTPUT (macOS SDK $SDK_VERSION, deployment target 26.0)"
