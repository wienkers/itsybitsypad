#!/bin/bash
set -euo pipefail

# Build Notepad.app using ONLY the Swift toolchain that ships with the
# Xcode Command Line Tools – no Xcode.app and no xcodegen required.
#
#   ./scripts/build-app.sh            # release build  (recommended)
#   ./scripts/build-app.sh debug      # faster, unoptimised build
#
# Output: dist/Notepad.app  (real app icon, installable into /Applications)

CONFIG="${1:-release}"
APP_NAME="Notepad"
BUNDLE_ID="com.wienkers.notepad"
# Keep in sync with project.yml (MARKETING_VERSION / CURRENT_PROJECT_VERSION).
VERSION="$(grep -m1 'MARKETING_VERSION:' project.yml | sed 's/.*"\(.*\)".*/\1/')"
BUILD="$(grep -m1 'CURRENT_PROJECT_VERSION:' project.yml | sed 's/.*"\(.*\)".*/\1/')"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$SCRIPT_DIR")"
cd "$ROOT"

echo "==> swift build -c $CONFIG"
swift build -c "$CONFIG"
BIN_DIR="$(swift build -c "$CONFIG" --show-bin-path)"

APP="$ROOT/dist/$APP_NAME.app"
echo "==> Assembling $APP (v$VERSION build $BUILD, id $BUNDLE_ID)"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

# Executable
cp "$BIN_DIR/$APP_NAME" "$APP/Contents/MacOS/$APP_NAME"

# SwiftPM resource bundle(s). The generated Bundle.module accessor resolves these
# at Bundle.main.bundleURL/<name>.bundle, i.e. the .app's top level (next to
# Contents/), NOT inside Contents/Resources – so copy them there.
# Also copy compiled localisations into Contents/Resources so String(localized:) on Bundle.main resolves them,
# and give the resource bundle a reverse-DNS CFBundleIdentifier.
shopt -s nullglob
for b in "$BIN_DIR/${APP_NAME}_"*.bundle; do
    BUNDLE_NAME="$(basename "$b")"
    cp -R "$b" "$APP/$BUNDLE_NAME"
    if [ -f "$APP/$BUNDLE_NAME/Contents/Info.plist" ]; then
        /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID.resources" "$APP/$BUNDLE_NAME/Contents/Info.plist" 2>/dev/null || true
    elif [ -f "$APP/$BUNDLE_NAME/Info.plist" ]; then
        /usr/libexec/PlistBuddy -c "Set :CFBundleIdentifier $BUNDLE_ID.resources" "$APP/$BUNDLE_NAME/Info.plist" 2>/dev/null || true
    fi
    for lproj in "$b"/*.lproj "$b"/Contents/Resources/*.lproj "$b"/*.loctable "$b"/Contents/Resources/*.loctable; do
        [ -e "$lproj" ] && cp -R "$lproj" "$APP/Contents/Resources/"
    done
done
shopt -u nullglob

# App icon. SwiftPM only copies Assets.xcassets (it doesn't compile it), so compile the
# asset catalog with actool when Xcode is present (falls back to iconutil on CLT-only Macs).
ASSETS_SRC="Sources/Resources/Assets.xcassets"
ICONSET_SRC="$ASSETS_SRC/AppIcon.appiconset"
ACTOOL_PARTIAL=""
if xcrun --find actool >/dev/null 2>&1 && [ -d "$ASSETS_SRC" ]; then
    ACTOOL_TMP="$(mktemp -d)"
    ACTOOL_PARTIAL="$ACTOOL_TMP/partial.plist"
    xcrun actool --compile "$APP/Contents/Resources" \
        --platform macosx \
        --minimum-deployment-target 26.0 \
        --app-icon AppIcon \
        --output-partial-info-plist "$ACTOOL_PARTIAL" \
        "$ASSETS_SRC" >/dev/null
elif [ -d "$ICONSET_SRC" ]; then
    ICONSET="$(mktemp -d)/AppIcon.iconset"
    mkdir -p "$ICONSET"
    cp "$ICONSET_SRC/icon_16x16.png"     "$ICONSET/icon_16x16.png"
    cp "$ICONSET_SRC/icon_32x32.png"     "$ICONSET/icon_16x16@2x.png"
    cp "$ICONSET_SRC/icon_32x32.png"     "$ICONSET/icon_32x32.png"
    cp "$ICONSET_SRC/icon_64x64.png"     "$ICONSET/icon_32x32@2x.png"
    cp "$ICONSET_SRC/icon_128x128.png"   "$ICONSET/icon_128x128.png"
    cp "$ICONSET_SRC/icon_256x256.png"   "$ICONSET/icon_128x128@2x.png"
    cp "$ICONSET_SRC/icon_256x256.png"   "$ICONSET/icon_256x256.png"
    cp "$ICONSET_SRC/icon_512x512.png"   "$ICONSET/icon_256x256@2x.png"
    cp "$ICONSET_SRC/icon_512x512.png"   "$ICONSET/icon_512x512.png"
    cp "$ICONSET_SRC/icon_1024x1024.png" "$ICONSET/icon_512x512@2x.png"
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
fi

# Info.plist – the source uses Xcode $(...) build variables, so substitute real
# values. (A bundled Contents/Info.plist takes precedence over the copy embedded
# in the binary, giving the app a clean bundle identifier and version.)
sed -e "s/\$(DEVELOPMENT_LANGUAGE)/en/g" \
    -e "s/\$(EXECUTABLE_NAME)/$APP_NAME/g" \
    -e "s/\$(PRODUCT_BUNDLE_IDENTIFIER)/$BUNDLE_ID/g" \
    -e "s/\$(PRODUCT_NAME)/$APP_NAME/g" \
    -e "s/\$(MARKETING_VERSION)/$VERSION/g" \
    -e "s/\$(CURRENT_PROJECT_VERSION)/$BUILD/g" \
    Sources/Info.plist > "$APP/Contents/Info.plist"
if [ -n "$ACTOOL_PARTIAL" ] && [ -f "$ACTOOL_PARTIAL" ]; then
    /usr/libexec/PlistBuddy -c "Merge $ACTOOL_PARTIAL" "$APP/Contents/Info.plist" 2>/dev/null || true
    rm -rf "$(dirname "$ACTOOL_PARTIAL")"
fi
# Point the bundle at the icon we just built.
/usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :CFBundleIconFile AppIcon" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Add :CFBundleIconName string AppIcon" "$APP/Contents/Info.plist" 2>/dev/null || \
    /usr/libexec/PlistBuddy -c "Set :CFBundleIconName AppIcon" "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# No codesign step needed: `swift build` already ad-hoc signs the executable via the
# linker (required to run on Apple Silicon), and that signature is preserved by the
# copy above. We deliberately do NOT seal the whole .app bundle, because SwiftPM's
# Bundle.module resolves resources at the .app's top level and a sealed bundle
# disallows content outside Contents/. (The ad-hoc signature changes every build, so
# macOS may ask you to re-grant Accessibility after a rebuild.)

# Refresh the Finder/Dock icon cache for this path.
touch "$APP"

echo "==> Done: $APP"
echo "    Run it with:      open \"$APP\""
echo "    Install with:     cp -R \"$APP\" /Applications/"
