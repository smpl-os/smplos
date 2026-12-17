-- smplOS window + layer rules.
-- Mirrors src/compositors/hyprland/hypr/windows.conf, but expresses the
-- repetitive messenger rules as Lua loops to demonstrate the new system's
-- DRY benefits.

local theme = require("theme")

-- ============================================================================
-- Layer rules: native smpl-bar
-- ============================================================================

hl.layer_rule({ match = { namespace = "smpl-bar-reservation" }, no_anim = true })
hl.layer_rule({ match = { namespace = "smpl-bar-reservation" }, blur = false })
hl.layer_rule({ match = { namespace = "smpl-bar-reservation" }, xray = false })

-- Screenshot selection overlay (slurp). `grim` runs the moment slurp exits, so
-- an animated close gets captured half-faded: a washed-out white frame plus a
-- black border baked into the screenshot. Remove it instantly.
hl.layer_rule({ match = { namespace = "selection" }, no_anim = true })

-- Rofi launcher (layer surface; needs layer rules not window rules)
hl.layer_rule({ match = { namespace = "rofi" }, animation = "slide left" })
hl.layer_rule({ match = { namespace = "rofi" }, order = -1 })
hl.layer_rule({ match = { namespace = "rofi" }, blur = true })
hl.layer_rule({ match = { namespace = "rofi" }, blur_popups = true })
hl.layer_rule({ match = { namespace = "rofi" }, ignore_alpha = 0.1 })

-- Rofi dialogs (keybind-help, theme-picker use -normal-window for popin animation)
hl.window_rule({
    match = { class = "^(rofi)$" },
    float = true, center = true, pin = true,
    animation = "popin",
})

-- ============================================================================
-- Window rules
-- ============================================================================

-- Prevent maximize from apps
hl.window_rule({ match = { class = ".*" }, suppress_event = "maximize" })

-- ── Opacity model ──────────────────────────────────────────────────────────
--
-- Windows fall into one of three opacity classes, expressed as tags:
--
--   (untagged)         — regular apps. Theme active/inactive opacity. Default.
--   compositor-opaque  — Hyprland forces 1.0 (media, image editors, video
--                        webapps, pip, fs).
--   self-managed-alpha — App owns its own alpha channel (st ALPHA_PATCH, Slint
--                        ARGB surfaces). Hyprland must pass 1.0 override so the
--                        two don't compound (e.g. 0.85×0.85≈0.72). Adding a new
--                        Slint app? Append it to the slint_apps list below.

-- ── Tag assignment ────────────────────────────────────────────────────────

-- Terminals (st ALPHA_PATCH renders its own semi-transparent background)
hl.window_rule({
    match = { class = "^(terminal|st|st-256color|com\\.mitchellh\\.ghostty)$" },
    tag = "+self-managed-alpha",
})

-- Rust/Slint popup apps (ARGB surface, opacity set in-app)
local slint_apps = {
    "start-menu", "notif-center", "settings",
    "app-center", "webapp-center", "sync-center", "smpl-calendar",
    "smpl-calendar-details", "hints-overlay", "smpl-bar", "smpl-bar-preview",
}
hl.window_rule({
    match = { class = "^(" .. table.concat(slint_apps, "|") .. ")$" },
    tag = "+self-managed-alpha",
})

-- Native backgrounds and Rofi own alpha; whole-surface opacity fades text.
hl.window_rule({
    match = { class = "^(rofi|grafium|nemo|org\\.Nemo\\.nemo-float|openchamber)$" },
    tag = "+self-managed-alpha",
})

-- Media, image editors (Pinta, Satty annotation) and special — always fully opaque
hl.window_rule({
    match = { class = "^(mpv|imv|vlc|zoom|org\\.kde\\.kdenlive(\\.automation-preview)?|com\\.obsproject\\.Studio|com\\.github\\.PintaProject\\.Pinta|com\\.gabm\\.satty|org\\.gnome\\.NautilusPreviewer|steam|qemu)$" },
    tag = "+compositor-opaque",
})
hl.window_rule({ match = { tag = "pip" },           tag = "+compositor-opaque" })
hl.window_rule({ match = { fullscreen = 1 },        tag = "+compositor-opaque" })

-- Wine/Proton apps (DAWs, creative tools) — always fully opaque.
-- Wine window classes can be "foo.exe", "foo.Exe", "Wine", "wine", or just
-- the app name. Catch them all with .exe (case-insensitive) + "wine" class.
hl.window_rule({ match = { class = "(?i)\\.exe$" }, tag = "+compositor-opaque" })
hl.window_rule({ match = { class = "(?i)^wine$" }, tag = "+compositor-opaque" })

-- Video webapps
hl.window_rule({
    match = { initial_title = "((?i)(?:[a-z0-9-]+\\.)*youtube\\.com_/|app\\.zoom\\.us_/wc/home)" },
    tag = "+compositor-opaque",
})

-- ── Opacity rules (one per class, nothing else sets opacity) ────────────────

local default_opacity = theme.themeOpacityActive .. " override "
                     .. theme.themeOpacityInactive .. " override"

-- Default: theme opacity for all windows
hl.window_rule({ match = { class = ".*" }, opacity = default_opacity })

-- Browsers: force same value active & inactive (override prevents focus-dim)
hl.window_rule({ match = { class = ".*", tag = "chromium-based-browser" }, opacity = default_opacity })
hl.window_rule({ match = { class = ".*", tag = "firefox-based-browser" },  opacity = default_opacity })

-- compositor-opaque: always fully opaque
hl.window_rule({ match = { class = ".*", tag = "compositor-opaque" },  opacity = "1.0 override 1.0 override" })

-- self-managed-alpha: pass through untouched — app owns its ARGB alpha
hl.window_rule({ match = { class = ".*", tag = "self-managed-alpha" }, opacity = "1.0 override 1.0 override" })

-- FL Studio (Wine) maps a stray, untitled 800x800 VCL surface ("TApplication")
-- as a visible top-level window. It is not part of FL's UI, but it covers the
-- arrangement and steals focus/clicks. Hide it.
-- This MUST come after the catch-all opacity rules above: the `class = .*`
-- default would otherwise put it straight back on screen (last rule wins).
hl.window_rule({
    match = { class = "^(?i)(fl64|fl)\\.exe$", title = "^$" },
    opacity = "0.0 override 0.0 override",
    no_initial_focus = true,
    no_focus = true,
})

-- Fix some dragging issues with XWayland
hl.window_rule({
    match = {
        class    = "^$",
        title    = "^$",
        xwayland = 1,
        float    = 1,
        fullscreen = 0,
        pin      = 0,
    },
    no_focus = true,
})

-- ============================================================================
-- Application-specific rules
-- ============================================================================

-- File picker dialogs
hl.window_rule({ match = { title = "^(Open File)(.*)$" }, float = true, center = true })
hl.window_rule({ match = { title = "^(Save File)(.*)$" }, float = true, center = true })
hl.window_rule({ match = { title = "^(Select)(.*)$"   }, float = true })

-- Calculator
hl.window_rule({
    match = { class = "^(gnome-calculator)$" },
    float = true, size = "400 500",
})

-- Image viewer
hl.window_rule({ match = { class = "^(imv)$" }, float = true, center = true })

-- Pavucontrol
hl.window_rule({
    match = { class = "^(pavucontrol)$" },
    float = true, size = "800 600",
})

-- Network Manager
hl.window_rule({ match = { class = "^(nm-connection-editor)$" }, float = true })

-- Polkit
hl.window_rule({
    match = { class = "^(polkit-gnome-authentication-agent-1)$" },
    float = true, center = true,
})

-- Floating terminal windows (theme picker, etc.)
hl.window_rule({
    match = { class = "^(floating)$" },
    float = true, center = true, size = "500 600",
})

-- Start Menu (bottom-left, above bar)
hl.window_rule({
    match = { class = "^(start-menu)$" },
    float = true,
    move = "2 (monitor_h-window_h-37)",
    no_shadow = true,
    animation = "slide left",
    stay_focused = true,
})

-- Notification Center
hl.window_rule({
    match = { class = "^(notif-center)$" },
    float = true,
    move = "(monitor_w-window_w-2) (monitor_h-window_h-34)",
    no_shadow = true,
    animation = "slide",
})

-- Settings
hl.window_rule({
    match = { class = "^(settings)$" },
    float = true, center = true,
    no_shadow = true,
    animation = "popin",
})

-- Native panel. The visible xdg-toplevel is placed directly by smpl-bar; the
-- transparent smpl-bar-reservation layer surface owns the exclusive zone.
local smpl_bar_panel = "^smpl-bar(:panel-(top|bottom|left|right)-(pinned|floating))?$"
hl.window_rule({
    match = { class = "^(smpl-bar)$", title = smpl_bar_panel },
    float = true, pin = true, no_shadow = true,
    border_size = 0, rounding = 0,
})
hl.window_rule({
    match = {
        class = "^(smpl-bar)$",
        title = "^smpl-bar(:panel-(top|bottom)-(pinned|floating))?$",
    },
    size = "(monitor_w-4) 32",
    move = "2 (monitor_h-window_h-2)",
})

hl.window_rule({
    match = { class = "^(smpl-bar-preview)$", title = "^smpl-bar-preview$" },
    float = true, pin = true, no_focus = true, no_shadow = true,
    border_size = 0, rounding = 0,
})

local smpl_bar_popups =
    "^smpl-bar:(quick-settings|usb|workspace-overview|window-switcher|keypad-cheatsheet|tray-menu|identify(:.*)?)$"
hl.window_rule({
    match = { class = "^(smpl-bar)$" },
    float = true, pin = true, no_shadow = true,
})
-- Quick settings, USB and tray menus keep their frame like notif-center
hl.window_rule({
    match = {
        class = "^(smpl-bar)$",
        title = "^smpl-bar:(workspace-overview|window-switcher|keypad-cheatsheet|identify(:.*)?)$",
    },
    border_size = 0,
})
hl.window_rule({
    match = {
        class = "^(smpl-bar)$",
        title = "^smpl-bar:(keypad-cheatsheet|identify(:.*)?)$",
    },
    no_focus = true,
})
hl.window_rule({
    match = { class = "^(smpl-bar)$", title = "^smpl-bar:(quick-settings|usb|tray-menu)$" },
    move = "(monitor_w-window_w-2) (monitor_h-window_h-34)",
})
hl.window_rule({
    match = { class = "^(smpl-bar)$", title = "^smpl-bar:quick-settings$" },
    stay_focused = true,
})
hl.window_rule({
    match = { class = "^(smpl-bar)$", title = "^smpl-bar:window-switcher$" },
    stay_focused = true,
})
hl.window_rule({
    match = {
        class = "^(smpl-bar)$",
        title = "^smpl-bar:(workspace-overview|window-switcher|keypad-cheatsheet|identify(:.*)?)$",
    },
    center = true,
})
hl.window_rule({
    match = { class = "^(smpl-bar)$", title = "^smpl-bar:" },
    animation = "popin",
})

-- smpl Calendar (bottom-right, above bar)
hl.window_rule({
    match = { class = "^(smpl-calendar)$" },
    float = true,
    move = "(monitor_w-window_w-2) (monitor_h-window_h-34)",
    no_shadow = true,
    animation = "slide",
    stay_focused = true,
})

-- smpl Calendar — standalone details window (spawned by the compact popup's
-- "Details" button). Full Teams-style calendar; centered, floating, freely
-- resizable, animated with a popin. NOT click-outside dismissed (that watcher
-- is scoped to `smpl-calendar`, not this variant).
hl.window_rule({
    match = { class = "^(smpl-calendar-details)$" },
    float = true, center = true,
    size = "1100 700",
    no_shadow = true,
    animation = "popin",
})

-- ============================================================================
-- Messengers — float + center at a comfortable chat size
-- ============================================================================
--
-- One table drives ALL messenger rules: tag assignment, opacity, float layout.
-- To add a new messenger app, just append its match-class regex to this list.

local messengers = {
    -- Native apps
    "^(signal)$",
    "^(org\\.telegram\\.desktop|telegramdesktop)$",
    "^(Slack|slack)$",
    "^(discord|WebCord|vesktop)$",
    -- Chromium --app webapps (class = "brave-<domain>-Default")
    "^(brave-discord)(.*)$",
    "^(brave-web\\.whatsapp)(.*)$",
    "^(brave-web\\.telegram)(.*)$",
    "^(brave-teams\\.microsoft\\.com)(.*)$",
}
-- github.com is a special case (centered + larger) — handled below.

-- Tag assignment + default float layout
for _, class in ipairs(messengers) do
    hl.window_rule({ match = { class = class }, tag = "+messenger" })
    hl.window_rule({
        match = { class = class },
        float = true,
        move  = "(monitor_w-482) (monitor_h-754)",
        size  = "480 720",
    })
end
-- GitHub webapp also belongs to +messenger tag (per windows.conf)
hl.window_rule({ match = { class = "^(brave-github\\.com)(.*)$" }, tag = "+messenger" })
hl.window_rule({
    match = { class = "^(brave-github\\.com)(.*)$" },
    float = true, center = true, size = "1200 800",
})

-- Default opacity for all messenger windows
local messenger_opacity = theme.themeMessengerOpacity .. " override "
                       .. theme.themeMessengerOpacity .. " override"
hl.window_rule({ match = { class = ".*", tag = "messenger" }, opacity = messenger_opacity })

-- Per-app opacity overrides (last matching rule wins, so these come after the
-- tag rule). Uncomment by adding entries to this table.
local opacity_overrides = {
    -- ["^(signal)$"]                                   = "0.70 override 0.70 override",
    -- ["^(org\\.telegram\\.desktop|telegramdesktop)$"] = "0.75 override 0.75 override",
    -- ["^(Slack|slack)$"]                              = "0.80 override 0.80 override",
    -- ["^(discord|WebCord|vesktop)$"]                  = "0.65 override 0.65 override",
    -- ["^(brave-teams\\.microsoft\\.com)(.*)$"]        = "0.80 override 0.80 override",
    -- ["^(brave-web\\.whatsapp)(.*)$"]                 = "0.75 override 0.75 override",
    -- ["^(brave-discord)(.*)$"] = "0.85 override 0.85 override",
    -- ["^(brave-github\\.com)(.*)$"] = "0.85 override 0.85 override",
}
for class, opacity in pairs(opacity_overrides) do
    hl.window_rule({ match = { class = class }, opacity = opacity })
end
