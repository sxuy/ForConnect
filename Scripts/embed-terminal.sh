#!/bin/bash
set -euo pipefail
cd "$SRCROOT"
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin"
dest="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/Helpers"
mkdir -p "$dest" "$DERIVED_FILE_DIR"/TerminalSlices
terminal_slices=()
for arch in ${ARCHS:-arm64}; do
    slice="$DERIVED_FILE_DIR/TerminalSlices/ForConnectTerminal-$arch"
    xcrun clang -arch "$arch" -mmacosx-version-min=15.0 -O2 -Wall -Wextra -Werror Native/RemoteTerminal/main.c -o "$slice"
    terminal_slices+=("$slice")
done
xcrun lipo -create "${terminal_slices[@]}" -output "$dest/ForConnectTerminal"
chmod 755 "$dest/ForConnectTerminal"
if [[ "${CODE_SIGNING_ALLOWED:-YES}" != NO ]]; then
    codesign --force --options runtime --timestamp --sign "${EXPANDED_CODE_SIGN_IDENTITY:--}" "$dest/ForConnectTerminal"
fi
