#!/usr/bin/env bash
# Builds ClawBar.app and signs it with a Developer ID identity.
#
#   ./Scripts/build.sh                 isolated development build, signed
#   BUILD_CHANNEL=release ./Scripts/build.sh  production build, signed
#   SIGN=0 ./Scripts/build.sh          skip signing (local testing only)
#
# VERSION comes from the VERSION file and changes only when cutting a release — not on
# every build. Bumping it per build makes the version track whoever is iterating rather
# than anything a user would recognise; this project once produced eight versions of
# which two were ever published.
#
# BUILD is the git commit count. Sparkle compares it to decide whether an update
# exists. The signed bundle also records the exact source revision for publication.
#
# Notarisation is a separate step — see Scripts/notarize.sh.

set -euo pipefail

APP_NAME="ClawBar"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$ROOT/dist"
BUILD_CHANNEL="${BUILD_CHANNEL:-development}"
case "$BUILD_CHANNEL" in
    development) DISPLAY_NAME="ClawBar Dev"; BUNDLE_ID="com.victorrodrigues.ClawBar.dev" ;;
    release) DISPLAY_NAME="ClawBar"; BUNDLE_ID="com.victorrodrigues.ClawBar" ;;
    *) echo "error: BUILD_CHANNEL must be development or release" >&2; exit 1 ;;
esac
APP="$DIST/$DISPLAY_NAME.app"

VERSION="${VERSION:-$(tr -d '[:space:]' < "$ROOT/VERSION" 2>/dev/null)}"
[ -n "$VERSION" ] || { echo "error: no VERSION file at $ROOT/VERSION" >&2; exit 1; }
SOURCE_REVISION="$(git -C "$ROOT" rev-parse --verify HEAD 2>/dev/null || echo unknown)"
BUILD="${BUILD:-$(git -C "$ROOT" rev-list --count "$SOURCE_REVISION" 2>/dev/null || echo 1)}"

# Auto-detected rather than hardcoded, so a fork signs with its own identity.
IDENTITY="${IDENTITY:-$(security find-identity -v -p codesigning 2>/dev/null \
    | awk -F'"' '/Developer ID Application/{print $2; exit}')}"
SIGN="${SIGN:-1}"
[[ "$SIGN" = "0" || "$SIGN" = "1" ]] || { echo "error: SIGN must be 0 or 1" >&2; exit 1; }
[ "$BUILD_CHANNEL" != "release" ] || [ "$SIGN" = "1" ] || {
    echo "error: release builds require signing" >&2; exit 1;
}
if [ "$BUILD_CHANNEL" = "release" ]; then
    if [ "$SOURCE_REVISION" = "unknown" ] || [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=normal)" ]; then
        echo "error: release builds require clean, committed source" >&2; exit 1
    fi
fi

PIDS=""
if PIDS="$(pgrep -x "$APP_NAME")"; then
    :
else
    pgrep_status="$?"
    [ "$pgrep_status" = "1" ] || { echo "error: cannot inspect running apps" >&2; exit 1; }
fi
for pid in $PIDS; do
    running_command="$(ps -ww -p "$pid" -o command=)"
    if [[ "$running_command" = "$APP/Contents/MacOS/$APP_NAME"* ]]; then
        echo "error: quit $DISPLAY_NAME (pid $pid) before rebuilding" >&2; exit 1
    fi
done

echo "==> Building $DISPLAY_NAME $VERSION ($BUILD) [$BUILD_CHANNEL]"
# Apple silicon only, deliberately. A plain `swift build` is host-architecture only, so this
# produces an arm64 binary that will not launch on an Intel Mac. That is the intended scope:
# adding `--arch arm64 --arch x86_64` costs 0.4 MB and two seconds and would work, but there
# is no Intel Mac to support, and every untested architecture you ship is a support burden
# for a machine you cannot reproduce a bug on. The README says Apple Silicon on the badge.
# Do not "fix" this without asking — it is a decision, not an oversight.
swift build -c release --package-path "$ROOT"

if [ "$BUILD_CHANNEL" = "release" ] &&
   { [ "$SOURCE_REVISION" != "$(git -C "$ROOT" rev-parse HEAD)" ] ||
     [ -n "$(git -C "$ROOT" status --porcelain --untracked-files=normal)" ]; }; then
    echo "error: source changed while building the release. Rebuild from a clean commit." >&2; exit 1
fi

BIN="$ROOT/.build/release/$APP_NAME"
[ -x "$BIN" ] || { echo "error: no binary at $BIN" >&2; exit 1; }

echo "==> Assembling bundle"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/$APP_NAME"

sed -e "s/__VERSION__/$VERSION/g" -e "s/__BUILD__/$BUILD/g" \
    -e "s/__APP_DISPLAY_NAME__/$DISPLAY_NAME/g" \
    -e "s/__BUNDLE_ID__/$BUNDLE_ID/g" \
    -e "s/__BUILD_CHANNEL__/$BUILD_CHANNEL/g" -e "s/__SOURCE_REVISION__/$SOURCE_REVISION/g" \
    "$ROOT/Resources/Info.plist" > "$APP/Contents/Info.plist"

if [ "$BUILD_CHANNEL" = "development" ]; then
    /usr/libexec/PlistBuddy -c 'Delete :SUFeedURL' "$APP/Contents/Info.plist"
    /usr/libexec/PlistBuddy -c 'Set :SUEnableAutomaticChecks false' "$APP/Contents/Info.plist"
fi

# Info.plist already declares CFBundleIconFile; regenerate the .icns with
# `swift Scripts/make-icon.swift && iconutil -c icns dist/AppIcon.iconset -o Resources/AppIcon.icns`
if [ -f "$ROOT/Resources/AppIcon.icns" ]; then
    cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/"
else
    echo "warning: Resources/AppIcon.icns missing — the app will use the generic icon" >&2
fi

# ---- Sparkle -----------------------------------------------------------------
# The framework carries its own nested code: two XPC services, a helper app and the
# Autoupdate binary. Each needs signing in its own right, innermost first, because a
# signature covers everything beneath it — sign the framework before its XPC services
# and the outer signature is immediately invalid.
SPARKLE_FW="$(find "$ROOT/.build/artifacts/sparkle" -type d -name 'Sparkle.framework' -path '*macos*' 2>/dev/null | head -1)"
if [ -n "$SPARKLE_FW" ]; then
    echo "==> Embedding Sparkle ($(basename "$(dirname "$SPARKLE_FW")"))"
    mkdir -p "$APP/Contents/Frameworks"
    rm -rf "$APP/Contents/Frameworks/Sparkle.framework"
    # ditto, not cp: the framework is a symlink farm and cp -R flattens it.
    ditto "$SPARKLE_FW" "$APP/Contents/Frameworks/Sparkle.framework"
else
    echo "error: Sparkle.framework not found — run 'swift package resolve' first" >&2
    exit 1
fi

if [ "$SIGN" = "1" ] && [ -z "$IDENTITY" ]; then
    echo "error: no 'Developer ID Application' identity in your keychain." >&2
    echo "       Set IDENTITY=… explicitly, or SIGN=0 to build unsigned for local use." >&2
    exit 1
fi

if [ "$SIGN" = "1" ]; then
    echo "==> Signing with: $IDENTITY"
    FW="$APP/Contents/Frameworks/Sparkle.framework/Versions/B"

    # --preserve-metadata=entitlements: the XPC services ship with their own
    # entitlements and re-signing without this silently drops them.
    for xpc in Installer Downloader; do
        codesign --force --options runtime --timestamp \
                 --preserve-metadata=entitlements \
                 --sign "$IDENTITY" "$FW/XPCServices/$xpc.xpc"
    done
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$FW/Autoupdate"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" "$FW/Updater.app"
    codesign --force --options runtime --timestamp --sign "$IDENTITY" \
             "$APP/Contents/Frameworks/Sparkle.framework"

    # --options runtime is the hardened runtime, required for notarisation.
    # --timestamp is required too; without it notarisation is rejected.
    codesign --force --options runtime --timestamp \
             --sign "$IDENTITY" "$APP"
    codesign --verify --strict --deep --verbose=2 "$APP"
    echo "==> Gatekeeper assessment (expected to fail until notarised):"
    spctl --assess --type execute --verbose=4 "$APP" 2>&1 || true
else
    echo "==> Skipping signing (SIGN=0). Ad-hoc signing so it will at least launch."
    codesign --force --sign - "$APP"
fi

echo
echo "Built: $APP"
du -sh "$APP" | awk '{print "Size:  " $1}'
