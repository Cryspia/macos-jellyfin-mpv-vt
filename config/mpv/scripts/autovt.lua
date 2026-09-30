-- autovt.lua — auto-enable + toggle the VideoToolbox interpolation/super-res pipeline.
--
-- Per-source smart defaults (always the baseline, judged independently for interp and SR):
--   * interpolation default ON, but OFF when source fps > 25 (already smooth: 30/50/60…).
--   * super-resolution  default ON, but OFF when source pixels > 4K (3840×2160).
--   * >1080p interpolation runs at 1080p then upscales (handled in vt.vpy).
--
-- Cross-video memory is ASYMMETRIC, and only governs the "default-ON" class of videos:
--   * For a video whose default is ON, a remembered choice applies (so you can keep it OFF for all
--     such videos), persisted across videos and restarts and shared between both apps.
--   * For a video whose default is OFF (high-fps / >4K), it stays OFF; turning it on is per-video
--     only — it is NOT remembered and never forces itself onto other default-OFF videos.
--   * Toggling on a default-ON video is remembered; toggling on a default-OFF video is transient.
--
-- Toggles: F9 = interpolation, F8 = super-resolution.

local mp    = require 'mp'
local msg   = require 'mp.msg'
local utils = require 'mp.utils'

local VPY     = mp.command_native({"expand-path", "~~/vt.vpy"})
local FSRCNNX = mp.command_native({"expand-path", "~~/shaders/FSRCNNX_x2_16-0-4-1.glsl"})
local PLUGINS = mp.command_native({"expand-path", "~~/plugins"})
local FOURK   = 3840 * 2160        -- super-res cutoff (pixel product)
local FPS_MAX = 25.0               -- above this, source is already smooth → no interpolation

-- Remembered preference for the default-ON class only. nil = "no override" → follow the default (ON).
local STATE_DIR  = (os.getenv("HOME") or "") .. "/Library/Application Support/macos-jellyfin-mpv-vt"
local STATE_FILE = STATE_DIR .. "/toggles.json"
local pref  = { interp = nil, sr = nil }                 -- persisted; only consulted for default-ON videos
local def   = { interp = true, sr = true }               -- this video's smart defaults (set on load)
local state = { interp = true, sr = true, factor = 2, glsl = false }

local function load_pref()
    local f = io.open(STATE_FILE, "r")
    if not f then return end
    local data = f:read("*a"); f:close()
    local ok, t = pcall(utils.parse_json, data)
    if ok and type(t) == "table" then
        if type(t.interp) == "boolean" then pref.interp = t.interp end
        if type(t.sr)     == "boolean" then pref.sr     = t.sr     end
    end
end

local function save_pref()
    os.execute(string.format('mkdir -p %q', STATE_DIR))
    local f = io.open(STATE_FILE, "w")
    if not f then msg.warn("could not persist toggle state to " .. STATE_FILE); return end
    f:write(utils.format_json({ interp = pref.interp, sr = pref.sr }))
    f:close()
end

local function set_glsl(on)
    if on and not state.glsl then
        mp.commandv("change-list", "glsl-shaders", "append", FSRCNNX); state.glsl = true
    elseif (not on) and state.glsl then
        mp.commandv("change-list", "glsl-shaders", "remove", FSRCNNX); state.glsl = false
    end
end

local function apply()
    local w = mp.get_property_number("width") or 0
    local h = mp.get_property_number("height") or 0
    -- Shim 3 also uses this player for its library UI, books and music.
    -- Still images/cover art and audio-only items cannot feed the VT video pipeline.
    local moving_video = false
    for _, track in ipairs(mp.get_property_native("track-list") or {}) do
        if track.type == "video" and track.selected and not track.image and not track.albumart then
            moving_video = true
            break
        end
    end
    if not moving_video or w <= 0 or h <= 0 then
        set_glsl(false)
        mp.commandv("vf", "set", "")
        return
    end
    local px = w * h
    -- VT SuperResLL (ANE, 2x) for small sources; FSRCNNX GLSL (self-gated HD→display) otherwise.
    local want_vt_sr   = state.sr and h > 0 and math.max(w, h) <= 960
    local want_glsl_sr = state.sr and math.max(w, h) > 960 and px <= FOURK
    set_glsl(want_glsl_sr)

    if not (state.interp or want_vt_sr) then
        mp.commandv("vf", "set", "")
    else
        local cfg = string.format('{"interp":%s,"sr":%s,"factor":%d,"plugindir":"%s"}',
            tostring(state.interp), tostring(want_vt_sr), state.factor, PLUGINS)
        local ud = "%" .. #cfg .. "%" .. cfg          -- mpv percent-escape (literal #cfg bytes)
        mp.commandv("vf", "set", string.format('vapoursynth=file="%s":user-data=%s', VPY, ud))
    end

    local srmsg
    if not state.sr then srmsg = "off"
    elseif want_vt_sr   then srmsg = string.format("VT-ANE %dx%d→2x", w, h)
    elseif want_glsl_sr then srmsg = string.format("FSRCNNX %dx%d", w, h)
    else srmsg = string.format("off (>%dx%d)", 3840, 2160) end
    mp.osd_message(string.format("VT  interp:%s  SR:%s",
        state.interp and ("on x" .. state.factor) or "off", srmsg))
end

-- A manual toggle is remembered only when this video is in the default-ON class for that switch;
-- on a default-OFF video the toggle is transient (this video only) and never persisted.
mp.add_key_binding("F9", "vt-toggle-interp", function()
    state.interp = not state.interp
    if def.interp then pref.interp = state.interp; save_pref() end
    apply()
end)
mp.add_key_binding("F8", "vt-toggle-sr", function()
    state.sr = not state.sr
    if def.sr then pref.sr = state.sr; save_pref() end
    apply()
end)

-- On load: baseline = smart default; for the default-ON class, honor a remembered choice.
mp.register_event("file-loaded", function()
    local fps = mp.get_property_number("container-fps") or mp.get_property_number("estimated-vf-fps") or 24
    local w   = mp.get_property_number("width") or 0
    local h   = mp.get_property_number("height") or 0
    def.interp = (fps <= FPS_MAX)
    def.sr     = (w * h > 0 and w * h <= FOURK)
    -- default-ON videos follow the remembered pref (nil → stay ON); default-OFF videos stay OFF.
    if def.interp then
        if pref.interp ~= nil then state.interp = pref.interp else state.interp = true end
    else
        state.interp = false
    end
    if def.sr then
        if pref.sr ~= nil then state.sr = pref.sr else state.sr = true end
    else
        state.sr = false
    end
    apply()
end)

load_pref()
