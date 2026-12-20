#!/usr/bin/env bash
#
# install.sh — build, install, and register Filament (a macOS Quick Look app
# for 3MF/STL/OBJ/PLY/glTF files) on this Mac.
#
# Usage:
#   ./install.sh                 Build (signed to run locally) and install
#   DEVELOPMENT_TEAM=ABCDE12345 ./install.sh
#                                Build with your Apple Developer Team instead
#   ./install.sh --uninstall     Remove the installed app and reset Quick Look
#   ./install.sh --prefer-filament-stl
#                                Also use Filament (not Apple's built-in Hydra
#                                preview) for STL/OBJ/PLY Quick Look
#   ./install.sh --restore-apple-stl
#                                Undo --prefer-filament-stl
#
# No Apple Developer account is required for local use: by default the app is
# ad-hoc "signed to run locally", which is enough for macOS to load its Quick
# Look extensions on this machine.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$SCRIPT_DIR"
BUILD_DIR="$REPO_ROOT/build"
APP_NAME="Filament.app"
INSTALL_DIR="$HOME/Applications"
EXTENSION_IDS=(com.filament3d.Filament.ThumbnailExtension com.filament3d.Filament.PreviewExtension)
LSREGISTER="/System/Library/Frameworks/CoreServices.framework/Versions/A/Frameworks/LaunchServices.framework/Versions/A/Support/lsregister"

# --- pretty output -----------------------------------------------------------
if [ -t 1 ]; then
  BOLD=$'\033[1m'; GREEN=$'\033[32m'; YELLOW=$'\033[33m'; RED=$'\033[31m'; DIM=$'\033[2m'; RESET=$'\033[0m'
else
  BOLD=""; GREEN=""; YELLOW=""; RED=""; DIM=""; RESET=""
fi
step()  { printf "%s==>%s %s%s\n" "$BOLD$GREEN" "$RESET" "$BOLD" "$1$RESET"; }
info()  { printf "    %s\n" "$1"; }
warn()  { printf "%s!  %s%s\n" "$YELLOW" "$1" "$RESET"; }
die()   { printf "%serror:%s %s\n" "$RED$BOLD" "$RESET" "$1" >&2; exit 1; }

# --- Apple's built-in 3D Quick Look (Hydra) ---------------------------------
# On macOS 26+, Apple's HydraQLPreviewExtension claims the exact STL/OBJ/PLY
# types and always wins over third-party Quick Look extensions. The only
# supported way to let Filament preview them is to disable Hydra's election
# for this user with pluginkit (reversible; system files are not modified).
# Side effect: Hydra also previews USD/MaterialX/Alembic; those fall back to
# Apple's generic SceneKit Quick Look while Hydra is disabled.
HYDRA_ID="com.apple.HydraQLPreviewExtension"

# Capture pluginkit output before grepping: with `set -o pipefail`, piping it
# into `grep -q` can SIGPIPE pluginkit and report a false failure.
plugin_list() { pluginkit "$@" 2>/dev/null || true; }
extension_registered() {
  local out
  out="$(plugin_list -m -i "$1")"
  [[ "$out" == *"$1("* ]]
}
hydra_present() { [ -n "$(plugin_list -mA -i "$HYDRA_ID")" ]; }
hydra_ignored() {
  local state
  state="$(plugin_list -mAv -i "$HYDRA_ID")"
  [[ "$state" =~ ^[[:space:]]*- ]]
}

prefer_filament_stl() {
  if ! hydra_present; then
    info "Apple's Hydra 3D preview isn't present on this macOS — nothing to change."
    return 0
  fi
  pluginkit -e ignore -i "$HYDRA_ID" || { warn "pluginkit could not disable $HYDRA_ID"; return 0; }
  qlmanage -r >/dev/null 2>&1 || true
  qlmanage -r cache >/dev/null 2>&1 || true
  info "Disabled $HYDRA_ID for this user; Filament now previews STL/OBJ/PLY."
  info "Undo any time with: ./install.sh --restore-apple-stl"
}

restore_apple_stl() {
  if hydra_present && hydra_ignored; then
    pluginkit -e default -i "$HYDRA_ID" || true
    qlmanage -r >/dev/null 2>&1 || true
    qlmanage -r cache >/dev/null 2>&1 || true
    info "Re-enabled Apple's $HYDRA_ID."
  fi
}

# --- option parsing ----------------------------------------------------------
SET_DEFAULTS=1
PREFER_FILAMENT_STL=0
MODE=install
for arg in "$@"; do
  case "$arg" in
    --no-defaults) SET_DEFAULTS=0 ;;
    --prefer-filament-stl) PREFER_FILAMENT_STL=1 ;;
    --restore-apple-stl) MODE=restore-stl ;;
    --uninstall) MODE=uninstall ;;
    *) die "unknown option: $arg (use --no-defaults, --prefer-filament-stl, --restore-apple-stl, or --uninstall)" ;;
  esac
done

# --- uninstall ---------------------------------------------------------------
if [ "$MODE" = "uninstall" ]; then
  step "Uninstalling Filament"
  osascript -e 'tell application "Filament" to quit' >/dev/null 2>&1 || true
  rm -rf "$INSTALL_DIR/$APP_NAME"
  "$LSREGISTER" -u "$INSTALL_DIR/$APP_NAME" >/dev/null 2>&1 || true
  restore_apple_stl
  qlmanage -r >/dev/null 2>&1 || true
  qlmanage -r cache >/dev/null 2>&1 || true
  info "Removed $INSTALL_DIR/$APP_NAME and reset Quick Look."
  exit 0
fi

if [ "$MODE" = "restore-stl" ]; then
  step "Restoring Apple's built-in STL/OBJ/PLY Quick Look"
  if hydra_present && hydra_ignored; then
    restore_apple_stl
  else
    info "Apple's Hydra preview is already enabled — nothing to change."
  fi
  exit 0
fi

# --- 1. prerequisites --------------------------------------------------------
step "Checking prerequisites"

[ "$(uname -s)" = "Darwin" ] || die "Filament only runs on macOS."

os_major="$(sw_vers -productVersion | cut -d. -f1)"
[ "$os_major" -ge 14 ] || die "macOS 14 (Sonoma) or later is required (found $(sw_vers -productVersion))."
info "macOS $(sw_vers -productVersion)"

# Full Xcode (not just Command Line Tools) is needed to build app extensions.
if ! /usr/bin/xcrun --find xcodebuild >/dev/null 2>&1 || ! xcodebuild -version >/dev/null 2>&1; then
  XCODE_APP="$(ls -d /Applications/Xcode*.app 2>/dev/null | head -1 || true)"
  if [ -n "$XCODE_APP" ] && [ -d "$XCODE_APP/Contents/Developer" ]; then
    export DEVELOPER_DIR="$XCODE_APP/Contents/Developer"
    info "Using Xcode at $XCODE_APP"
  else
    die "Full Xcode is required (Command Line Tools alone can't build app extensions).
       Install Xcode from the App Store, then run:
         sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  fi
fi
info "$(xcodebuild -version | head -1)"

# XcodeGen generates the .xcodeproj from project.yml.
if ! command -v xcodegen >/dev/null 2>&1; then
  if command -v brew >/dev/null 2>&1; then
    step "Installing XcodeGen (via Homebrew)"
    brew install xcodegen
  else
    die "XcodeGen is required but not installed, and Homebrew was not found.
       Install Homebrew from https://brew.sh and re-run, or install XcodeGen manually:
       https://github.com/yonaskolb/XcodeGen"
  fi
fi

# --- 2. generate the Xcode project ------------------------------------------
step "Generating Xcode project"
( cd "$REPO_ROOT" && xcodegen generate )

# --- 3. build ----------------------------------------------------------------
step "Building Filament + Quick Look extensions (Release)"
SIGN_ARGS=(CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED=YES)
if [ -n "${DEVELOPMENT_TEAM:-}" ]; then
  info "Signing with Development Team ${DEVELOPMENT_TEAM}"
  SIGN_ARGS+=(CODE_SIGN_STYLE=Automatic "DEVELOPMENT_TEAM=${DEVELOPMENT_TEAM}")
else
  info "Signing to run locally (ad-hoc). Set DEVELOPMENT_TEAM=... to use your Apple team."
  SIGN_ARGS+=(CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=)
fi

xcodebuild build \
  -project "$REPO_ROOT/Filament.xcodeproj" \
  -scheme Filament \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath "$BUILD_DIR" \
  "${SIGN_ARGS[@]}"

APP_SRC="$BUILD_DIR/Build/Products/Release/$APP_NAME"
[ -d "$APP_SRC" ] || die "Build succeeded but $APP_NAME was not found at $APP_SRC"

# --- 4. install --------------------------------------------------------------
step "Installing to $INSTALL_DIR"
mkdir -p "$INSTALL_DIR"
osascript -e 'tell application "Filament" to quit' >/dev/null 2>&1 || true
# Copy next to the destination first, so a failed copy leaves the installed
# version in place.
STAGING="$INSTALL_DIR/$APP_NAME.installing"
BACKUP="$INSTALL_DIR/$APP_NAME.previous"
rm -rf "$STAGING" "$BACKUP"
ditto "$APP_SRC" "$STAGING" || { rm -rf "$STAGING"; die "Could not copy $APP_NAME into $INSTALL_DIR"; }
if [ -e "$INSTALL_DIR/$APP_NAME" ]; then
  mv "$INSTALL_DIR/$APP_NAME" "$BACKUP" || { rm -rf "$STAGING"; die "Could not replace $INSTALL_DIR/$APP_NAME"; }
fi
if ! mv "$STAGING" "$INSTALL_DIR/$APP_NAME"; then
  [ -e "$BACKUP" ] && mv "$BACKUP" "$INSTALL_DIR/$APP_NAME"
  rm -rf "$STAGING"
  die "Could not install $INSTALL_DIR/$APP_NAME"
fi
rm -rf "$BACKUP"
info "Installed $INSTALL_DIR/$APP_NAME"

# --- 5. register + reset Quick Look -----------------------------------------
step "Registering the app and its Quick Look extensions"
# Xcode's build step registers the app at its *build* location with Launch
# Services. If that copy is left registered, deleting the build directory
# leaves a stale registration that can shadow the installed app and cause
# Finder to report "preview extension is not found". Unregister the build copy
# (and any other stale Filament copies that no longer exist on disk), then
# register only the installed app.
"$LSREGISTER" -u "$APP_SRC" >/dev/null 2>&1 || true
while IFS= read -r stale; do
  [ -n "$stale" ] || continue
  case "$stale" in
    "$INSTALL_DIR/$APP_NAME") ;;                 # keep the installed copy
    *) [ -e "$stale" ] || "$LSREGISTER" -u "$stale" >/dev/null 2>&1 || true ;;
  esac
done < <("$LSREGISTER" -dump 2>/dev/null \
          | sed -n 's/^[[:space:]]*path:[[:space:]]*\(.*Filament\.app\) (0x.*/\1/p' \
          | sort -u)

"$LSREGISTER" -f "$INSTALL_DIR/$APP_NAME" >/dev/null 2>&1 || true
# Launching the app once is what makes macOS load its embedded extensions.
open "$INSTALL_DIR/$APP_NAME"
sleep 3
qlmanage -r >/dev/null 2>&1 || true
qlmanage -r cache >/dev/null 2>&1 || true

# --- 6. verify ---------------------------------------------------------------
step "Verifying"
registered=""
filament_plugins=""
for _ in 1 2 3 4 5 6 7 8; do
  filament_plugins=""
  registered=1
  for id in "${EXTENSION_IDS[@]}"; do
    if extension_registered "$id"; then
      filament_plugins+="$id"$'\n'
    else
      registered=""
    fi
  done
  if [ -n "$registered" ]; then break; fi
  sleep 2
done
if [ -n "$registered" ]; then
  info "Quick Look extensions are registered:"
  printf '%s' "$filament_plugins" | sed 's/^/      /'
else
  warn "Extensions not listed yet — they may take a moment. Try re-running, or log out/in once."
fi

# --- 7. set default app for 3MF + STL ---------------------------------------
if [ "$SET_DEFAULTS" = "1" ]; then
  step "Setting Filament as the default app for 3MF and STL"
  if xcrun swift "$REPO_ROOT/scripts/set-default-apps.swift" "$INSTALL_DIR/$APP_NAME"; then
    info "Double-clicking a .3mf or .stl now opens Filament. (Skip with --no-defaults.)"
  else
    warn "Could not set defaults automatically. In Finder: select a file, Get Info, 'Open with' > Filament > Change All."
  fi
fi

# --- 8. optionally take over STL/OBJ/PLY previews from Apple -----------------
if [ "$PREFER_FILAMENT_STL" = "1" ]; then
  step "Using Filament for STL/OBJ/PLY Quick Look"
  prefer_filament_stl
fi

printf "\n%s%sFilament is installed.%s\n" "$BOLD" "$GREEN" "$RESET"
if [ "$PREFER_FILAMENT_STL" != "1" ] && hydra_present && ! hydra_ignored; then
  info "Note: Apple's built-in preview handles STL/OBJ/PLY on this macOS."
  info "To use Filament for those too: ./install.sh --prefer-filament-stl"
fi
cat <<EOF
${DIM}
  • Select a .3mf, .stl, .obj, .ply, .glb, or .gltf file in Finder and press Space for the preview.
  • Double-click a file (or open the Filament app) to view it in a window.
  • If Space-bar previews don't appear immediately, log out/in once so Finder
    reloads the Quick Look extensions.
  • To remove: ./install.sh --uninstall${RESET}
EOF
