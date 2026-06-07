# vt.vpy — VideoToolbox interpolation (+ optional super-resolution) pipeline for mpv.
#
# Architecture (chroma-preserving): original frames pass through in their native YUV (untouched,
# pristine chroma — KrigBilateral upsamples them to 4:4:4 later in mpv's render stage). Only the
# synthesized in-between frames go through RGB + VideoToolbox. For >1080p sources the interpolation
# is computed at 1080p then upscaled (dgxspark-style), keeping it realtime while originals stay native.
#
# Color handling follows the dgxspark project (matrix/transfer/primaries from frame props, resolution
# fallback, skip-if-unrecognized) EXCEPT we do NOT force chroma to 4:4:4 (no native Krig in VS —
# KrigBilateral runs at mpv's render stage). Originals never round-trip, so their color is untouched.
#
# Runtime config comes from mpv's `user-data` (JSON), with safe defaults so it also runs standalone.

import os
import vapoursynth as vs
core = vs.core

# ---- config (overridable via mpv --vf=vapoursynth=...:user-data=<json>) ----
cfg = {"interp": True, "factor": 2, "sr": False, "interp_max_h": 1080}
_ud = {}
try:
    import json
    if user_data:                       # injected by mpv when set
        _ud = json.loads(user_data)
        cfg.update(_ud)
except Exception:
    pass

# Locate plugins relatively so the same config works in dev and inside the .app bundle.
_plugindir = _ud.get("plugindir")
if not _plugindir:
    try:
        _plugindir = os.path.join(os.path.dirname(os.path.abspath(__file__)), "plugins")
    except Exception:
        _brew = os.environ.get("HOMEBREW_PREFIX", "/opt/homebrew")
        _plugindir = os.path.join(_brew, "lib", "vapoursynth")
core.std.LoadPlugin(os.path.join(_plugindir, "libvsvt.dylib"))

src = video_in
try:
    fps = float(container_fps)
except Exception:
    fps = 24.0
W, H = src.width, src.height
fam = src.format.color_family

# ---- source color characteristics: read from frame props, infer if unspecified ----
def _gp(p, k):
    try:
        return p[k]
    except Exception:
        return None
try:
    _pp = src.get_frame(0).props
except Exception:
    _pp = {}
MAT = _gp(_pp, "_Matrix"); TRC = _gp(_pp, "_Transfer"); PRM = _gp(_pp, "_Primaries")
if MAT is None or MAT == 2:                          # unspecified -> infer from resolution/transfer
    if H <= 576:
        MAT = 6                                      # SD  -> BT.601 (SMPTE 170M)
    elif TRC in (16, 18) or PRM == 9:
        MAT = 9                                      # HDR / wide gamut -> BT.2020 non-constant-luma
    else:
        MAT = 1                                      # HD/UHD SDR -> BT.709

def _cargs(to_yuv):
    """resize color args; preserves transfer/primaries through the YUV->RGB->YUV round-trip."""
    a = {"matrix": MAT} if to_yuv else {"matrix_in": MAT}
    if TRC is not None and TRC != 2:
        a["transfer" if to_yuv else "transfer_in"] = TRC
    if PRM is not None and PRM != 2:
        a["primaries" if to_yuv else "primaries_in"] = PRM
    return a

clip = src

# ---- optional super-resolution (whole-image upscale for low-res sources; YUV-native, no matrix) ----
if cfg["sr"] and fam == vs.YUV and src.format.bits_per_sample == 8 and max(W, H) <= 960:
    clip = core.vt.SuperResLL(clip)                  # 2x, YUV420P8 native, ~2ms
    W, H = clip.width, clip.height

# ---- interpolation (x2), chroma-preserving interleave; >1080p downscales for realtime ----
# Skip entirely for unrecognized families (e.g. GRAY) — passthrough.
if cfg["interp"] and clip.num_frames >= 2 and fam in (vs.YUV, vs.RGB):
    n = clip.num_frames
    sc = min(1920.0 / W, float(cfg["interp_max_h"]) / H)   # cap to 1080p for realtime
    iw, ih = (max(2, int(W * sc) // 2 * 2), max(2, int(H * sc) // 2 * 2)) if sc < 1.0 else (W, H)
    f = int(cfg["factor"])
    if fam == vs.YUV:
        rgb = core.resize.Bicubic(clip, iw, ih, format=vs.RGBH, **_cargs(False))
        interp = core.vt.Interp(rgb, factor=f)
        interp_yuv = core.resize.Lanczos(interp, W, H, format=clip.format.id, filter_param_a=3, **_cargs(True))
    else:  # already RGB — no matrix conversion needed
        rgb = core.resize.Bicubic(clip, iw, ih, format=vs.RGBH)
        interp = core.vt.Interp(rgb, factor=f)
        interp_yuv = core.resize.Lanczos(interp, W, H, format=clip.format.id, filter_param_a=3)
    # interleave: native originals + each in-between phase j=1..f-1.
    base = core.std.Trim(clip, first=0, last=n - 2)
    groups = [base] + [core.std.SelectEvery(interp_yuv, cycle=f, offsets=[j]) for j in range(1, f)]
    out = core.std.Interleave(groups)
    out = core.std.AssumeFPS(out, fpsnum=int(round(fps * f)), fpsden=1)
    clip = out

clip.set_output()
