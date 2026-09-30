# macos-jellyfin-mpv-vt

English | [简体中文](README.zh-CN.md)

A macOS (Apple Silicon) player setup that adds **VideoToolbox frame interpolation** and
**super-resolution** to mpv, and a Jellyfin casting client that uses the same pipeline. It ships two
apps:

- **MPV.app** — a local player for files on your Mac.
- **Jellyfin MPV Shim.app** — a menu-bar client that plays media cast from the Jellyfin app/web UI.

## Features

- **Frame interpolation (2×)** via Apple VideoToolbox. Original frames pass through untouched; only the
  synthesized in-between frames go through the VideoToolbox path. Sources above 1080p are interpolated
  at 1080p and upscaled back, to stay realtime.
- **Super-resolution**: VideoToolbox low-latency 2× (Apple Neural Engine) for small sources, and an
  FSRCNNX GLSL shader (HD→display) otherwise.
- **KrigBilateral** chroma reconstruction to 4:4:4, applied only when the source chroma is subsampled.
- **Color handling**: matrix / transfer / primaries are read from the source (or inferred) and
  preserved through the pipeline; unrecognized formats are passed through untouched.
- **Per-source smart defaults**, with **switches that are remembered across videos and restarts**
  (shared between both apps):
  - interpolation is on by default, off when source fps > 25 (already smooth);
  - super-resolution is on by default, off when source pixels > 4K (3840×2160);
  - once you toggle a switch, your choice is kept for all later videos until you toggle it again.
- **Optional danmaku plugin** ([Cryspia/mpv-dandanplay-danmaku](https://github.com/Cryspia/mpv-dandanplay-danmaku)),
  installed on request.
- A VapourSynth↔VideoToolbox bridge plugin (`libvsvt.dylib`) drives the interpolation / SR from mpv's
  `vapoursynth` video filter.

## Requirements

- Apple Silicon Mac.
- macOS 26 or newer (super-resolution requires macOS 26; interpolation requires 15.4+).
- [Homebrew](https://brew.sh).
- Xcode Command Line Tools with macOS SDK 26+ (`xcode-select --install`); the VT plugin is rebuilt during installation.

## Install

```sh
git clone https://github.com/Cryspia/macos-jellyfin-mpv-vt.git && cd macos-jellyfin-mpv-vt
./install.sh install            # runtime + both apps + Jellyfin shim
./install.sh install --danmaku  # also install the optional danmaku plugin
```

The installer:

- installs or upgrades `mpv`, `vapoursynth` and Python via Homebrew;
- copies **MPV.app** and **Jellyfin MPV Shim.app** to `~/Applications`;
- creates or repairs a Python virtual environment and installs the versions in `requirements-shim.txt` (Tk is no longer required);
- rebuilds the VideoToolbox plugin using the active SDK, with macOS 26 as the deployment target;
- with `--danmaku`, downloads and installs the danmaku plugin.

Rerun `./install.sh install` to upgrade an existing installation. It keeps `conf.json` and `cred.json`,
including server logins. Python minor-version changes recreate only the managed venv. Existing
`python-tk` formulae are kept but no longer needed by Shim 3.

The tested versions are Shim 3.0.0, Jellyfin API Client 1.19.0, python-mpv 1.0.8,
python-mpv-jsonipc 1.4.0, Pillow 12.3.0, pystray 0.19.5 and PyObjC Cocoa/Quartz 12.2.2.
Homebrew supplies the current stable runtime (tested: mpv 0.41.0, VapourSynth R80, Python 3.14.7).
VideoToolbox ships with macOS; it is updated through macOS, not pip or Homebrew. The plugin uses the
system's default interpolation revision and explicitly requests 2× NV12 low-latency SR, so newer SDK
capability lists do not change its output. Library images and audio-only media bypass VT filters.

## Usage

- **MPV.app** — open it and play local files.
- **Jellyfin MPV Shim.app** — launch it, then use the **menu-bar icon** to add your Jellyfin server.
  Use **Show Library Browser** or **Configure Servers** from the tray menu for the mpv-rendered interface.
  Cast to "jellyfin-mpv-shim" from the Jellyfin app or web UI. Quit from the menu-bar icon's **Quit**.
  Launching the app again surfaces the existing browser.

Keys (both apps):

| Key | Action |
| --- | --- |
| `F9` | toggle frame interpolation |
| `F8` | toggle super-resolution |
| `F10` | toggle danmaku *(if installed)* |
| `Shift+F10` | danmaku settings *(if installed)* |
| `Ctrl+F10` | danmaku search *(if installed)* |

## Configuration

By default, install ships the stock mpv config (`config/mpv/mpv.conf.example`) straight to the apps —
so every install, including across version updates, is one-click and gives you the latest recommended
settings. You don't need to touch anything.

To customize, copy the template to `config/mpv/mpv.conf` and edit that copy. Install then uses your
`config/mpv/mpv.conf` and leaves it untouched (it is git-ignored, so it survives `git pull`); across
version updates you manage your own config.

At runtime, **MPV.app** reads its own `Contents/Resources/config`, and **Jellyfin MPV Shim** re-syncs
that config into `~/Library/Application Support/jellyfin-mpv-shim/` on each launch (your Jellyfin
`conf.json` credentials there are preserved). Toggle memory lives in
`~/Library/Application Support/macos-jellyfin-mpv-vt/toggles.json`.

## Uninstall

```sh
./install.sh uninstall
```

Removes the two apps, the shim's virtual environment, and the config it added. It removes **only** the
Homebrew formulae this installer added — anything that was already installed is left in place — and it
keeps your Jellyfin credentials.

## Performance

The current settings were tuned and tested only on an **M4 Max** GPU. On weaker GPUs the interpolation
and super-resolution may not sustain realtime playback. Turn interpolation (`F9`) and super-resolution
(`F8`) on or off to match your hardware; your choices are remembered.
