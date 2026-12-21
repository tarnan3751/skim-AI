#!/bin/sh
#
#  make-fork-build.sh
#  Skim - Find and Ask
#
#  Turns a freshly built, ad-hoc signed Skim.app into a "Skim (Find and Ask)"
#  build that cannot be mistaken for, or auto-update into, official Skim.
#  The Xcode project and Info.plist in the repository stay untouched; only the
#  built copy is changed:
#
#    - CFBundleIdentifier  -> $SKASK_BUNDLE_ID (default below), and the
#      embedded app extensions get ids under it (Apple requires the prefix);
#    - CFBundleDisplayName -> "Skim (Find and Ask)" (CFBundleName stays
#      "Skim", which Skim uses for its Application Support folder);
#    - Sparkle: SUFeedURL removed and SUEnableAutomaticChecks = NO, so the
#      app never checks the official feed or replaces itself with official
#      Skim;
#    - the modified bundles are re-signed ad hoc, keeping their entitlements,
#      flags and hardened-runtime setting; nested frameworks keep the
#      signatures Xcode gave them;
#    - the bundle is renamed "Skim (Find and Ask).app" so dragging it to
#      /Applications does not replace an installed official Skim.app.
#
#  macOS only. Usage: make-fork-build.sh path/to/Skim.app
#  Prints the path of the renamed app on its last line.

set -eu

APP=${1:?usage: $0 path/to/Skim.app}
BUNDLE_ID=${SKASK_BUNDLE_ID:-net.sourceforge.skim-app.skim-findandask}
DISPLAY_NAME=${SKASK_DISPLAY_NAME:-Skim (Find and Ask)}
OFFICIAL_ID=net.sourceforge.skim-app.skim
PB=/usr/libexec/PlistBuddy

[ -d "$APP/Contents" ] || { echo "error: $APP is not an app bundle" >&2; exit 1; }

set_key() { # plist key type value
    if "$PB" -c "Print :$2" "$1" >/dev/null 2>&1; then
        "$PB" -c "Set :$2 $4" "$1"
    else
        "$PB" -c "Add :$2 $3 $4" "$1"
    fi
}

resign() { # bundle
    codesign --force --sign - --preserve-metadata=entitlements,flags,runtime "$1"
}

INFO="$APP/Contents/Info.plist"
OLD_ID=$("$PB" -c "Print :CFBundleIdentifier" "$INFO")
echo "app: $OLD_ID -> $BUNDLE_ID"
set_key "$INFO" CFBundleIdentifier string "$BUNDLE_ID"
set_key "$INFO" CFBundleDisplayName string "$DISPLAY_NAME"
"$PB" -c "Delete :SUFeedURL" "$INFO" 2>/dev/null || true
set_key "$INFO" SUEnableAutomaticChecks bool false

# App extensions: ids must start with the containing app's id.
for EXT in "$APP"/Contents/PlugIns/*.appex; do
    [ -d "$EXT" ] || continue
    EINFO="$EXT/Contents/Info.plist"
    EID=$("$PB" -c "Print :CFBundleIdentifier" "$EINFO")
    case "$EID" in
        "$OFFICIAL_ID".*) NEW_EID="$BUNDLE_ID.${EID#"$OFFICIAL_ID".}" ;;
        *) NEW_EID="$BUNDLE_ID.$(basename "$EXT" .appex)" ;;
    esac
    echo "extension $(basename "$EXT"): $EID -> $NEW_EID"
    set_key "$EINFO" CFBundleIdentifier string "$NEW_EID"
    resign "$EXT"
done

resign "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign --display --verbose=2 "$APP" 2>&1 | grep -E "^(Identifier|Signature|CodeDirectory|Runtime)" || true

DEST="$(dirname "$APP")/$DISPLAY_NAME.app"
if [ "$APP" != "$DEST" ]; then
    rm -rf "$DEST"
    mv "$APP" "$DEST"
fi
echo "$DEST"
