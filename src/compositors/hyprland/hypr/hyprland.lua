-- smplOS Hyprland configuration entry point (Lua).
--
-- This is the modern equivalent of hyprland.conf. Both files can coexist;
-- Hyprland 0.55+ prefers hyprland.lua when present, so we keep hyprland.conf
-- around as a one-rename rollback path.
--
-- Module load order intentionally matches the source order of hyprland.conf:
--   monitors → theme variables → envs → input → looknfeel → windows →
--   bindings (shared + messenger) → apps → autostart
-- The one addition is pointer.conf (Settings → Mouse), loaded straight after
-- input; hyprland.conf cannot source it, see README.md ("pointer.conf contract").

-- Allow `require("…")` to find modules in this directory and apps/.
package.path = (os.getenv("HOME") or "") .. "/.config/hypr/?.lua;"
            .. (os.getenv("HOME") or "") .. "/.config/hypr/?/init.lua;"
            .. package.path

-- ── Monitors ───────────────────────────────────────────────────────────────
-- Fallback so first boot (no monitors.conf yet) still gets a usable layout.
hl.monitor({ output = "", mode = "preferred", position = "auto", scale = "auto" })
-- User-saved overrides (written by Settings → Display). A loader failure must
-- never abort the rest of the config (bindings, autostart), so it is isolated.
local monitors_ok, monitors_err = pcall(function()
    require("monitors_loader").load((os.getenv("HOME") or "") .. "/.config/hypr/monitors.conf")
end)
if not monitors_ok then print("monitors_loader failed: " .. tostring(monitors_err)) end
require("workspace_policy")

-- ── Configuration modules ──────────────────────────────────────────────────
require("envs")
require("input")
local keyboard_ok, keyboard_err = pcall(function()
    require("keyboard_loader").load(
        (os.getenv("HOME") or "") .. "/.config/hypr/input.conf"
    )
end)
if not keyboard_ok then print("keyboard_loader failed: " .. tostring(keyboard_err)) end
-- User-saved pointer options (written by Settings → Mouse) go on top of the
-- input defaults above. Isolated like the monitors loader: a failure here
-- must never abort the rest of the config.
local pointer_ok, pointer_err = pcall(function()
    require("pointer_loader").load((os.getenv("HOME") or "") .. "/.config/hypr/pointer.conf")
end)
if not pointer_ok then print("pointer_loader failed: " .. tostring(pointer_err)) end
require("looknfeel")
require("windows")
-- Scrolling column_width is a global; this hook rewrites it live per focused
-- monitor so ultrawides get a 50/50 split while 16:9/portrait keep the sliver.
require("aspect_column")

-- ── Keybindings ────────────────────────────────────────────────────────────
-- bindings.conf is the cross-compositor source of truth; the loader translates
-- hyprlang bind directives into hl.bind() calls. messenger-bindings.conf is
-- regenerated at startup by generate-messenger-bindings (autostart), so on the
-- very first reload after boot it may be empty — that's fine, the next reload
-- will pick it up.
local bindings = require("bindings_loader")
local home     = os.getenv("HOME") or ""

local primary_bindings = home .. "/.config/smplos/bindings.conf"
local fallback_bindings = home .. "/.config/hypr/bindings.conf"
local f = io.open(primary_bindings, "r")
if f then f:close(); bindings.load(primary_bindings)
else            bindings.load(fallback_bindings) end

local mb = home .. "/.config/hypr/messenger-bindings.conf"
local fm = io.open(mb, "r")
if fm then fm:close(); bindings.load(mb) end

-- VITURE XR glasses — recenter/toggle keybinds (inert until glasses connected).
-- bindings_loader translates the hyprlang `bind =` directives in this file.
local xr = home .. "/.config/hypr/xr-workspace.conf"
local fx = io.open(xr, "r")
if fx then fx:close(); bindings.load(xr) end

-- Emergency recovery bindings — always loaded last (Ctrl+Alt+T/U/R/A), restored
-- by smplos-os-update when missing. Last-resort path if bindings.conf is broken.
local emergency = home .. "/.config/hypr/emergency.conf"
local fe = io.open(emergency, "r")
if fe then fe:close(); bindings.load(emergency) end

-- Always-on click-outside-to-dismiss watcher for popup apps (start-menu,
-- smpl-calendar). Must come AFTER bindings.load so the user-facing binds
-- on mouse:272 (e.g. `bindmd = SUPER, mouse:272, ...`) are registered
-- first; the non-consuming bind here coexists with them.
require("popup_watchers")

-- ── App rules, autostart, then final opacity safety exemptions ──
require("apps")
require("autostart")
require("opacity-policy")
