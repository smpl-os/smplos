# AppCompat profiles

The compatibility database behind `smplos-appcompat`: one file per Windows app,
installed to `/usr/local/share/smplos/appcompat/`. The engine reads them, detects
what is installed, decides whether the current Wine can run that build, and
applies the shims it needs.

```
smplos-appcompat list              # what is installed
smplos-appcompat status fl-studio  # version, Wine, verdict, missing shims
smplos-appcompat apply fl-studio   # apply what is missing (safe to re-run)
smplos-appcompat launch fl-studio  # start it, warning when Wine cannot run it
```

## Adding an app

Create `<app-id>.profile`. Everything is plain shell data:

```bash
APP_ID="my-app"
APP_NAME="My App"
APP_PREFIX_NAME="my-app"                 # $SMPLOS_WINEPREFIXES/my-app
APP_SEARCH_ROOTS=("drive_c/Program Files/Acme")  # relative to the prefix
APP_EXES=(MyApp.exe)                     # preferred order

APP_WINE_MIN="9.0"                       # oldest Wine that runs any build
APP_WINE_RULES=(                         # "<app version>|<min wine>|<why>"
    "2.1.0|11.21|its signature check needs the fix in WineHQ bug 60273"
)
APP_SHIMS=(corefonts dxvk gated-launcher)

# Optional menu entry details
APP_WM_CLASS="myapp.exe"
APP_CATEGORIES="Audio;Music;"
APP_MENU_PATTERN='MyApp\.exe|My App [0-9]'   # matches Wine's own menu entries
```

The first matching rule (highest app version) decides the message; a build that
runs prints nothing. `APP_RECOMMENDED` is shown in the "install instead" hint.

## Shims

Built in: `corefonts`, `dxvk`, `gated-launcher`.

A profile may define its own, named `shim_<name>` (dashes become underscores),
taking the prefix and the detected app version. `shim_<name>_applied` is
optional and should return 0 when the shim is already in place, so that `apply`
stays idempotent and `status` can report what is missing:

```bash
shim_my_app_registry() {
    WINEPREFIX="$1" wine reg add 'HKCU\Software\Acme' /v Fixed /d 1 /f
}
shim_my_app_registry_applied() {
    WINEPREFIX="$1" wine reg query 'HKCU\Software\Acme' /v Fixed 2>/dev/null | grep -q 0x1
}
```

Session-level quirks (window rules, focus, scaling) are not prefix shims: they
belong in the compositor config, and migrations deliver them to existing
installs.
