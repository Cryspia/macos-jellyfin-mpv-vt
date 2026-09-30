#!/bin/zsh
# install.sh — set up the macOS VideoToolbox interpolation/super-resolution player.
#
#   ./install.sh install              install Homebrew runtime, both .apps, and the Jellyfin shim
#   ./install.sh install --danmaku    also install the optional dandanplay danmaku plugin
#   ./install.sh uninstall            remove what THIS installer added (see below)
#
# Design:
#   * Homebrew provides the runtime (mpv + vapoursynth); the .apps bundle only our config/plugins/shaders.
#   * No hard-coded paths: Homebrew is found via `brew`/HOMEBREW_PREFIX; everything else is relative.
#   * Idempotent. A manifest ($SUPPORT/.install-manifest) records ONLY what we add, so `uninstall`
#     removes exactly that and leaves anything that already existed (Homebrew formulae, credentials).
set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
APPS="$HOME/Applications"
SUPPORT="$HOME/Library/Application Support/jellyfin-mpv-shim"
VENV="$SUPPORT/venv"
STATE_DIR="$HOME/Library/Application Support/macos-jellyfin-mpv-vt"
MANIFEST="$SUPPORT/.install-manifest"
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
lsreg() { [ -x "$LSREGISTER" ] && "$LSREGISTER" "$@" 2>/dev/null || true; }

die()  { echo "error: $*" >&2; exit 1; }
info() { echo "==> $*"; }

# --- locate Homebrew without assuming a prefix -------------------------------------------------
BREW="$(command -v brew 2>/dev/null || true)"
if [ -z "$BREW" ]; then
    for p in "${HOMEBREW_PREFIX:-}" /opt/homebrew /usr/local; do
        [ -n "$p" ] && [ -x "$p/bin/brew" ] && BREW="$p/bin/brew" && break
    done
fi
BREW_PREFIX=""; [ -n "$BREW" ] && BREW_PREFIX="$("$BREW" --prefix 2>/dev/null)"

require_env() {
    [ "$(uname -m)" = "arm64" ] || die "Apple Silicon required"
    local ver; ver=$(sw_vers -productVersion | cut -d. -f1)
    [ "$ver" -ge 26 ] 2>/dev/null || echo "warning: macOS 26+ recommended (super-resolution needs 26.0); got $(sw_vers -productVersion)"
    [ -n "$BREW" ] || die "Homebrew not found (install from https://brew.sh, or set HOMEBREW_PREFIX)"
}

manifest_add() { mkdir -p "$SUPPORT"; grep -qxF "$1" "$MANIFEST" 2>/dev/null || echo "$1" >> "$MANIFEST"; }

# brew-install a formula only if absent; record it so uninstall can remove just our additions.
brew_need() {
    local f="$1"
    if "$BREW" list "$f" >/dev/null 2>&1; then
        info "upgrading $f if an update is available"
        "$BREW" upgrade "$f"
    else
        info "installing $f"
        "$BREW" install "$f"
        manifest_add "formula:$f"
    fi
}

install_runtime() {
    info "Installing Homebrew runtime (mpv + vapoursynth)…"
    brew_need mpv
    brew_need vapoursynth
    brew_need python
    # mpv/libmpv dlopen 'libvapoursynth-script.dylib'; brew names it 'libvsscript.dylib'.
    local vspkg
    vspkg="$(/bin/ls -d "$BREW_PREFIX"/opt/vapoursynth/libexec/lib/python*/site-packages/vapoursynth 2>/dev/null | head -1)"
    if [ -n "$vspkg" ] && [ ! -e "$vspkg/libvapoursynth-script.dylib" ] && [ -e "$vspkg/libvsscript.dylib" ]; then
        info "Creating libvapoursynth-script.dylib compat symlink"
        ln -sf "$vspkg/libvsscript.dylib" "$vspkg/libvapoursynth-script.dylib"
    fi
}

# mpv.conf source: by default the tracked stock template (so every install — including across version
# updates — is one-click and ships the latest recommended config). If the user has dropped in their own
# config/mpv/mpv.conf, that one is used instead and left untouched (they manage it across versions).
mpv_conf_src() {
    if [ -f "$HERE/config/mpv/mpv.conf" ]; then echo "$HERE/config/mpv/mpv.conf"
    else echo "$HERE/config/mpv/mpv.conf.example"; fi
}

# Populate an installed .app's Resources/config from our single-source config/mpv tree.
seed_app_config() {
    local dest="$1/Contents/Resources/config"
    mkdir -p "$dest"
    cp -f  "$(mpv_conf_src)"            "$dest/mpv.conf"
    cp -f  "$HERE/config/mpv/vt.vpy"   "$dest/vt.vpy"
    cp -fR "$HERE/config/mpv/scripts"  "$dest/"
    cp -fR "$HERE/config/mpv/shaders"  "$dest/"
    cp -fR "$HERE/config/mpv/plugins"  "$dest/"
}

install_apps() {
    info "Installing apps to $APPS"
    mkdir -p "$APPS"
    # Sources are *.app.tmpl (not *.app) so Spotlight/LaunchServices never index the repo skeletons as
    # launchable apps — the real .app exists only under ~/Applications. We assemble it here.
    for name in "MPV.app" "Jellyfin MPV Shim.app"; do
        rm -rf "$APPS/$name"
        cp -R "$HERE/packaging/$name.tmpl" "$APPS/$name"
        seed_app_config "$APPS/$name"
        codesign --force --deep --sign - "$APPS/$name" 2>/dev/null || true
        xattr -dr com.apple.quarantine "$APPS/$name" 2>/dev/null || true
        lsreg -f "$APPS/$name"
        manifest_add "app:$name"
    done
}

install_shim() {
    info "Installing jellyfin-mpv-shim into a venv at $VENV"
    mkdir -p "$SUPPORT"
    # Shim 3 renders its GUI through mpv/Pillow; Tk is no longer required.
    local python="$BREW_PREFIX/bin/python3"
    local current_ver venv_ver
    current_ver="$("$python" -c 'import sys;print(sys.version_info[:2])')"
    venv_ver="$("$VENV/bin/python" -c 'import sys;print(sys.version_info[:2])' 2>/dev/null || true)"
    # Homebrew can remove the interpreter an old venv points to during upgrades.
    if [ -d "$VENV" ] && [ "$current_ver" != "$venv_ver" ]; then
        info "Recreating the shim venv for the current Homebrew Python (config is kept)"
        rm -rf "$VENV"
    fi
    if [ ! -d "$VENV" ]; then
        "$python" -m venv "$VENV"
        manifest_add "venv:created"
    fi
    "$VENV/bin/python" -m pip install --quiet --upgrade pip
    "$VENV/bin/python" -m pip install --upgrade -r "$HERE/requirements-shim.txt"
    "$VENV/bin/python" -m pip check
    info "Seeding shim mpv config (preserves existing conf.json)"
    cp -f  "$(mpv_conf_src)"           "$SUPPORT/mpv.conf"
    cp -fR "$HERE/config/mpv/scripts" "$HERE/config/mpv/shaders" "$HERE/config/mpv/plugins" "$SUPPORT/"
    cp -f  "$HERE/config/mpv/vt.vpy"  "$SUPPORT/vt.vpy"
}

# Optional: dandanplay danmaku plugin (Cryspia/mpv-dandanplay-danmaku). Needs python3 (stdlib only).
install_danmaku() {
    info "Installing optional danmaku plugin (dandanplay)…"
    local tmp; tmp="$(mktemp -d)"
    if ! git clone --depth 1 https://github.com/Cryspia/mpv-dandanplay-danmaku.git "$tmp/ddp" >/dev/null 2>&1; then
        rm -rf "$tmp"; die "could not download the danmaku plugin (network/git required)"
    fi
    # The bundle is a script directory: config/mpv/scripts/dandanplay/{main.lua,danmaku_helper.py}.
    rm -rf "$HERE/config/mpv/scripts/dandanplay"
    cp -R "$tmp/ddp/scripts/dandanplay" "$HERE/config/mpv/scripts/dandanplay"
    # Seed example configs into the mpv config root if absent (never overwrite user edits/credentials).
    for f in danmaku-config.json danmaku-settings.json; do
        [ -e "$HERE/config/mpv/$f" ] || cp "$tmp/ddp/examples/$f" "$HERE/config/mpv/$f" 2>/dev/null || true
    done
    rm -rf "$tmp"
    manifest_add "danmaku:installed"
    info "Danmaku installed. Keys: F10 toggle · Shift+F10 settings · Ctrl+F10 search."
}

# Refresh the danmaku plugin from upstream and re-deploy it into the already-installed apps + shim,
# WITHOUT touching the Homebrew runtime, the venv, or the shim package. User danmaku settings and
# credentials are preserved (install_danmaku only seeds example configs when they are absent).
update_danmaku() {
    install_danmaku
    local src="$HERE/config/mpv/scripts/dandanplay"
    for name in "MPV.app" "Jellyfin MPV Shim.app"; do
        local d="$APPS/$name/Contents/Resources/config/scripts"
        if [ -d "$APPS/$name" ]; then
            rm -rf "$d/dandanplay"; mkdir -p "$d"; cp -R "$src" "$d/dandanplay"
            codesign --force --deep --sign - "$APPS/$name" 2>/dev/null || true
            info "refreshed danmaku in $name"
        fi
    done
    # The shim re-syncs scripts from its app Resources on each launch; refresh its live copy now too.
    [ -d "$SUPPORT/scripts" ] && { rm -rf "$SUPPORT/scripts/dandanplay"; cp -R "$src" "$SUPPORT/scripts/dandanplay"; }
    info "Danmaku updated to the latest upstream. Relaunch the apps to pick it up."
}

uninstall() {
    info "Uninstalling (removing only what this installer added; credentials preserved)…"
    # Apps (unregister from LaunchServices first so no ghost entry lingers)
    for name in "MPV.app" "Jellyfin MPV Shim.app"; do
        lsreg -u "$APPS/$name"
        [ -e "$APPS/$name" ] && { rm -rf "$APPS/$name"; info "removed $APPS/$name"; }
    done
    # venv + the config files/dirs we seeded into SUPPORT (keep conf.json + credentials)
    rm -rf "$VENV"
    rm -f  "$SUPPORT/mpv.conf" "$SUPPORT/vt.vpy" "$SUPPORT/mpv-vt"
    rm -rf "$SUPPORT/scripts" "$SUPPORT/shaders" "$SUPPORT/plugins"
    # Our persisted toggle state
    rm -rf "$STATE_DIR"
    # Homebrew formulae — ONLY those we installed (recorded in the manifest); never the pre-existing ones.
    if [ -f "$MANIFEST" ] && [ -n "$BREW" ]; then
        while IFS= read -r line; do
            case "$line" in
                formula:*)
                    local f="${line#formula:}"
                    info "uninstalling Homebrew formula we added: $f"
                    "$BREW" uninstall "$f" 2>/dev/null || echo "  (kept $f — still depended on by something else)";;
            esac
        done < "$MANIFEST"
    else
        info "no install manifest — leaving all Homebrew formulae in place"
    fi
    # Optional: drop the downloaded danmaku bundle from the repo working tree.
    rm -rf "$HERE/config/mpv/scripts/dandanplay"
    rm -f  "$MANIFEST"
    info "Done. (Jellyfin credentials kept in $SUPPORT/conf.json)"
}

case "${1:-install}" in
    install)
        require_env
        install_runtime
        # Download the optional danmaku bundle BEFORE seeding the apps/shim, so it flows into both.
        case " ${@} " in *" --danmaku "*) install_danmaku;; esac
        info "Rebuilding VideoToolbox plugin with the active macOS SDK…"
        "$HERE/src/vsvt/build.sh" "$HERE/config/mpv/plugins/libvsvt.dylib"
        install_shim; install_apps
        info "Done. Apps in $APPS. Launch 'MPV' for local files, 'Jellyfin MPV Shim' to cast."
        info "F9 = toggle interpolation · F8 = toggle super-resolution (choices are remembered)."
        ;;
    uninstall) uninstall ;;
    update-danmaku) update_danmaku ;;
    *) die "usage: $0 [install [--danmaku] | update-danmaku | uninstall]" ;;
esac
