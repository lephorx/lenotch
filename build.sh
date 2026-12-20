#!/usr/bin/env bash
# Builds build/Lenotch.app.
#   ./build.sh           build only
#   ./build.sh run       build and (re)launch from build/
#   ./build.sh install   build, copy to /Applications and launch
#   ./build.sh dmg       build and package build/Lenotch.dmg
#
# Environment:
#   CONFIG=debug|release      build configuration (default release)
#   ARCHS="arm64 x86_64"      architectures (default: this Mac's)
#   VERSION=2.1 BUILD=42      override the app's version and build number
#   SIGN_IDENTITY="…"          signing identity (default: the Lenotch cert, else Apple Development, else ad-hoc)
#   CHANNEL=nightly           build "Lenotch Nightly": its own bundle ID, name, icon and
#                             update feed (the `nightly` release), installed next to Lenotch
set -euo pipefail
cd "$(dirname "$0")"

CONFIG="${CONFIG:-release}"
CHANNEL="${CHANNEL:-stable}"
if [ "$CHANNEL" = nightly ]; then
  NAME="Lenotch Nightly"
else
  NAME="Lenotch"
fi
APP="build/$NAME.app"

ARCH_FLAGS=()
for arch in ${ARCHS:-}; do ARCH_FLAGS+=(--arch "$arch"); done

swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"}
BIN_DIR="$(swift build -c "$CONFIG" ${ARCH_FLAGS[@]+"${ARCH_FLAGS[@]}"} --show-bin-path)"

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN_DIR/Lenotch" "$APP/Contents/MacOS/"
install_name_tool -add_rpath @executable_path/../Frameworks "$APP/Contents/MacOS/Lenotch"
cp Resources/Info.plist "$APP/Contents/"
cp -R Vendor/MediaRemoteAdapter "$APP/Contents/Resources/"
cp -R release-notes "$APP/Contents/Resources/"
cp Resources/logo-white.png Resources/glyph-amp.svg Resources/glyph-deepseek.svg Resources/glyph-copilot.svg Resources/glyph-antigravity.svg "$APP/Contents/Resources/"
if [ "${1:-}" = dmg ]; then
  cp Resources/installer-background.png "$APP/Contents/Resources/"
fi
PLIST="$APP/Contents/Info.plist"
if [ "$CHANNEL" = nightly ]; then
  cp Resources/AppIcon-Nightly.icns "$APP/Contents/Resources/AppIcon.icns"
  /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier com.lephorx.Lenotch.nightly" \
    -c "Set :CFBundleName Lenotch Nightly" -c "Set :CFBundleDisplayName Lenotch Nightly" \
    -c "Set :SUFeedURL https://github.com/lephorx/lenotch/releases/download/nightly/appcast.xml" \
    -c "Add :LenotchChannel string nightly" "$PLIST"
  # Nightly builds aren't releases: no What's New, and the version says which build it is.
  if [ -n "${VERSION:-}" ]; then
    /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$PLIST"
  fi
  unset VERSION
else
  cp Resources/AppIcon.icns "$APP/Contents/Resources/"
fi
if [ -n "${VERSION:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
  # Only released versions show What's New after an update.
  /usr/libexec/PlistBuddy -c "Add :LenotchRelease bool true" "$APP/Contents/Info.plist"
fi
if [ -n "${BUILD:-}" ]; then
  /usr/libexec/PlistBuddy -c "Set :CFBundleVersion $BUILD" "$APP/Contents/Info.plist"
fi
SPARKLE_SOURCE=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
SPARKLE_DEST="$APP/Contents/Frameworks/Sparkle.framework"
mkdir -p "$APP/Contents/Frameworks"
ditto "$SPARKLE_SOURCE" "$SPARKLE_DEST"
# Lenotch is not sandboxed, so Sparkle's XPC services are unnecessary.
rm -rf "$SPARKLE_DEST/Versions/B/XPCServices" "$SPARKLE_DEST/XPCServices"
codesign --force --sign - "$SPARKLE_DEST/Versions/B/Autoupdate"
codesign --force --sign - "$SPARKLE_DEST/Versions/B/Updater.app"
codesign --force --sign - "$SPARKLE_DEST"
# Sign with a real certificate when there is one: macOS keeps permissions (calendar,
# camera, automation…) for the same signer across builds and updates. Ad-hoc signatures
# are tied to the exact binary, so every rebuild or update would lose them.
# Releases use the self-signed "Lenotch" certificate (imported on CI from secrets); it's
# not trusted by the system, so it's looked up without -v. SIGN_IDENTITY=- forces ad-hoc.
# `|| true`: with set -e, a lookup that finds nothing (e.g. CI for a fork's pull request)
# would end the script here instead of falling back to ad-hoc.
IDENTITY="${SIGN_IDENTITY:-$(security find-identity -p codesigning 2>/dev/null \
  | grep -q '"Lenotch"' && echo Lenotch || true)}"
IDENTITY="${IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
  | sed -n 's/.*"\(Apple Development: [^"]*\)".*/\1/p' | head -1 || true)}"
codesign --force --sign "${IDENTITY:--}" "$APP"
echo "Signed with: ${IDENTITY:-ad-hoc}"

echo "Built $APP"

# Quit a running copy (either channel: only one can own the notch) and wait for it to exit.
quit_running() {
  # LephorNotch is the app's old name.
  pkill -x Lenotch || true
  pkill -x LephorNotch || true
  while pgrep -x Lenotch >/dev/null || pgrep -x LephorNotch >/dev/null; do sleep 0.1; done
}

case "${1:-}" in
  run)
    quit_running
    open "$APP"
    ;;
  install)
    quit_running
    if [ "$CHANNEL" = nightly ]; then
      rm -rf "/Applications/$NAME.app"
    else
      rm -rf /Applications/Lenotch.app /Applications/LephorNotch.app
    fi
    cp -R "$APP" /Applications/
    open "/Applications/$NAME.app"
    echo "Installed to /Applications"
    ;;
  dmg)
    if ! command -v create-dmg >/dev/null 2>&1; then
      echo "create-dmg is required to package the installer (brew install create-dmg)" >&2
      exit 1
    fi
    if [ "$CHANNEL" = nightly ]; then DMG="build/Lenotch-Nightly.dmg"; else DMG="build/Lenotch.dmg"; fi
    STAGE="$(mktemp -d)"
    MOUNT="$(mktemp -d)"
    trap 'hdiutil detach "$MOUNT" -quiet 2>/dev/null || true; rm -rf "$STAGE" "$MOUNT"' EXIT
    cp -R "$APP" "$STAGE/"
    rm -f "$DMG"
    create-dmg \
      --volname "$NAME Installer" \
      --window-pos 160 120 \
      --window-size 600 340 \
      --text-size 14 \
      --icon-size 112 \
      --icon "$NAME.app" 155 165 \
      --hide-extension "$NAME.app" \
      --app-drop-link 445 165 \
      --skip-finalize \
      "$DMG" "$STAGE"
    # Finder/diskimages-helper can briefly keep the image busy after create-dmg
    # detaches it. Retry EBUSY only; other mount errors must still fail the build.
    for attempt in 1 2 3 4 5; do
      if hdiutil attach -readwrite -nobrowse -mountpoint "$MOUNT" "$DMG"; then
        break
      else
        mount_status=$?
        if [ "$mount_status" -ne 16 ] || [ "$attempt" -eq 5 ]; then
          exit "$mount_status"
        fi
        echo "Disk image is still busy; retrying mount ($attempt/5)..."
        sleep 2
      fi
    done
    STYLED=0
    for attempt in 1 2 3 4 5; do
      if osascript scripts/style_dmg.applescript "$(basename "$MOUNT")" "$MOUNT" "$NAME"; then
        STYLED=1
        break
      fi
      sleep 2
    done
    if [ "$STYLED" -ne 1 ]; then
      echo "Finder could not style the installer window" >&2
      exit 1
    fi
    hdiutil detach "$MOUNT" -quiet
    rm -f "${DMG%.dmg}-compressed.dmg"
    hdiutil convert "$DMG" -format UDBZ -o "${DMG%.dmg}-compressed.dmg" -quiet
    mv "${DMG%.dmg}-compressed.dmg" "$DMG"
    echo "Built $DMG"
    ;;
esac
