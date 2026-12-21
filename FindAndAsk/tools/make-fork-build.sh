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
#    - everything is re-signed ad hoc from the inside out (frameworks, the
#      Spotlight importer, plug-ins, extensions, tools, then the app), keeping
#      each item's entitlements, flags and hardened-runtime setting. The
#      nested items need it too: the build strips the frameworks' headers
#      after Xcode signed them, which breaks their seals;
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

resign() { # bundle; does nothing if it does not exist
    [ -e "$1" ] || return 0
    codesign --force --sign - --preserve-metadata=entitlements,flags,runtime "$1"
}

resign_tool() { # executable identifier; does nothing if it does not exist
    [ -e "$1" ] || return 0
    codesign --force --sign - --preserve-metadata=entitlements,flags,runtime -i "$2" "$1"
}

INFO="$APP/Contents/Info.plist"
OLD_ID=$("$PB" -c "Print :CFBundleIdentifier" "$INFO")
echo "app: $OLD_ID -> $BUNDLE_ID"
set_key "$INFO" CFBundleIdentifier string "$BUNDLE_ID"
set_key "$INFO" CFBundleDisplayName string "$DISPLAY_NAME"
"$PB" -c "Delete :SUFeedURL" "$INFO" 2>/dev/null || true
set_key "$INFO" SUEnableAutomaticChecks bool false
# Which commit this build is, for the live check's report (-SKAskLiveCheck YES)
COMMIT="${GITHUB_SHA:-$(git rev-parse HEAD 2>/dev/null || true)}"
if [ -n "$COMMIT" ]; then
    set_key "$INFO" SKAskGitCommit string "$(printf '%s' "$COMMIT" | cut -c1-7)"
fi

CONTENTS="$APP/Contents"

# Nested code first, innermost first (the order of Skim's own codesign_skim.sh).
for FRAMEWORK in "$CONTENTS"/Frameworks/*.framework; do
    [ -d "$FRAMEWORK" ] || continue
    CURRENT="$FRAMEWORK/Versions/Current"
    for XPC in "$CURRENT"/XPCServices/*.xpc; do
        resign "$XPC"
    done
    resign_tool "$CURRENT/Autoupdate" org.sparkle-project.Sparkle.Autoupdate
    resign "$CURRENT/Updater.app"
    resign "$FRAMEWORK"
done

IMPORTER="$CONTENTS/Library/Spotlight/SkimImporter.mdimporter"
for FRAMEWORK in "$IMPORTER"/Contents/Frameworks/*.framework; do
    resign "$FRAMEWORK"
done
resign "$IMPORTER"
resign "$CONTENTS/Library/QuickLook/Skim.qlgenerator"

for PLUGIN in "$CONTENTS"/PlugIns/*.plugin; do
    resign "$PLUGIN"
done

resign_tool "$CONTENTS/SharedSupport/skimnotes" net.sourceforge.skim-app.tool.skimnotes
resign_tool "$CONTENTS/SharedSupport/skimpdf" net.sourceforge.skim-app.tool.skimpdf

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
