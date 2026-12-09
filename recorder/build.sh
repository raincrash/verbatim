#!/bin/sh
# Build verbatim-rec (release), embed Info.plist (privacy prompts), ad-hoc sign, install to ~/.local/bin.
set -eu
cd "$(dirname "$0")"
swift build -c release \
  -Xlinker -sectcreate -Xlinker __TEXT -Xlinker __info_plist -Xlinker "$PWD/Sources/verbatim-rec/Info.plist"
BIN="$(swift build -c release --show-bin-path)/verbatim-rec"
# Ad-hoc signature with a stable identifier so macOS remembers the mic / system-audio / calendar permissions.
codesign --force --sign - --identifier dev.verbatim.recorder "$BIN"
mkdir -p "$HOME/.local/bin"
cp "$BIN" "$HOME/.local/bin/verbatim-rec"
codesign --force --sign - --identifier dev.verbatim.recorder "$HOME/.local/bin/verbatim-rec"
echo "installed: $HOME/.local/bin/verbatim-rec"

# Menu bar app (Verbatim.app → ~/Applications). Skip with VERBATIM_NO_APP=1.
[ "${VERBATIM_NO_APP:-}" = 1 ] || ./build-app.sh
