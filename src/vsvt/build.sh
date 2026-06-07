#!/bin/zsh
# Build the VapourSynth↔VideoToolbox plugin (libvsvt.dylib).
set -e
BREW_PREFIX="${HOMEBREW_PREFIX:-$(brew --prefix 2>/dev/null)}"
[ -n "$BREW_PREFIX" ] || { echo "Homebrew not found; set HOMEBREW_PREFIX" >&2; exit 1; }
VSINC="$(/bin/ls -d "$BREW_PREFIX"/Cellar/vapoursynth/*/libexec/lib/python*/site-packages/vapoursynth/include 2>/dev/null | head -1)"
[ -z "$VSINC" ] && VSINC="$(/bin/ls -d "$BREW_PREFIX"/lib/python*/site-packages/vapoursynth/include 2>/dev/null | head -1)"
[ -n "$VSINC" ] || { echo "vapoursynth headers not found (brew install vapoursynth)" >&2; exit 1; }
clang++ -dynamiclib -fobjc-arc -O2 -std=c++17 vsvt.mm -o libvsvt.dylib -I"$VSINC" \
  -framework Foundation -framework VideoToolbox -framework CoreVideo -framework CoreMedia -framework AVFoundation
