#!/bin/sh
# Build Verbatim.app (menu bar front end for `verbatim record`), ad-hoc sign, install to ~/Applications.
set -eu
cd "$(dirname "$0")"
swift build -c release --product verbatim-bar
BIN="$(swift build -c release --show-bin-path)/verbatim-bar"
STAGE="$(swift build -c release --show-bin-path)/Verbatim.app"
rm -rf "$STAGE"
mkdir -p "$STAGE/Contents/MacOS" "$STAGE/Contents/Resources"
cp "$BIN" "$STAGE/Contents/MacOS/Verbatim"
cp Sources/verbatim-bar/Info.plist "$STAGE/Contents/Info.plist"
printf 'APPL????' > "$STAGE/Contents/PkgInfo"
# Stable identifier so macOS remembers notification / calendar / login-item choices across rebuilds.
codesign --force --sign - --identifier dev.verbatim.bar "$STAGE"
DEST="$HOME/Applications/Verbatim.app"
mkdir -p "$HOME/Applications"
pkill -x Verbatim 2>/dev/null && sleep 1 || true
rm -rf "$DEST"
cp -R "$STAGE" "$DEST"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$DEST" || true
echo "installed: $DEST  (start it with: open \"$DEST\")"
