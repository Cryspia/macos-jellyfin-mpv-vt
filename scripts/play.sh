#!/bin/zsh
# play.sh — dev launcher: run mpv with the VideoToolbox interp/super-res config from the repo.
#   ./scripts/play.sh <video>        F9 = toggle interpolation (x2),  F8 = toggle super-resolution
set -e
DIR=$(cd "$(dirname "$0")/.." && pwd)
BREW_PREFIX="${HOMEBREW_PREFIX:-$(brew --prefix 2>/dev/null)}"
[ -n "$BREW_PREFIX" ] || { echo "Homebrew not found; set HOMEBREW_PREFIX" >&2; exit 1; }
VSDIR="$(/bin/ls -d "$BREW_PREFIX"/Cellar/vapoursynth/*/libexec/lib/python*/site-packages/vapoursynth 2>/dev/null | head -1)"
[ -z "$VSDIR" ] && VSDIR="$(/bin/ls -d "$BREW_PREFIX"/lib/python*/site-packages/vapoursynth 2>/dev/null | head -1)"
# mpv dlopens 'libvapoursynth-script.dylib'; brew names it 'libvsscript.dylib'
[ -e "$VSDIR/libvapoursynth-script.dylib" ] || ln -sf "$VSDIR/libvsscript.dylib" "$VSDIR/libvapoursynth-script.dylib"
exec env DYLD_LIBRARY_PATH="$VSDIR" "$BREW_PREFIX/bin/mpv" --config-dir="$DIR/config/mpv" "$@"
