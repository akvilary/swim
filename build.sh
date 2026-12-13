#!/bin/bash
set -e
# The destination is on sudo's secure_path, so a from-source build is
# `sudo swim`-capable out of the box — the same destination install.sh
# uses. DESTDIR is the same override vocabulary (an unprivileged
# prefix like DESTDIR=~/.local/bin keeps the old behavior for CI and
# containers). Guarded BEFORE the build: a bad destination fails in
# seconds, not after a full compile.
DEST="${DESTDIR:-/usr/local/bin}"
if [ ! -d "$DEST" ]; then
    echo "error: $DEST does not exist — create it, or set DESTDIR to an existing prefix" >&2
    exit 1
fi
if [ ! -w "$DEST" ] && ! command -v sudo >/dev/null 2>&1; then
    echo "error: $DEST is not writable and sudo is unavailable — set DESTDIR to a writable prefix" >&2
    exit 1
fi
if [ "$(uname -s)" = "Linux" ]; then
    swift build -c release --static-swift-stdlib
else
    swift build -c release
fi
# Atomic rename: a plain cp fails with ETXTBSY while swim is running;
# mv swaps the inode, the running process keeps the old binary. sudo
# only when the destination needs it — a writable DESTDIR (CI, a user
# prefix) must not receive a root-owned binary.
if [ -w "$DEST" ]; then
    cp .build/release/Swim "$DEST/swim.new" && mv "$DEST/swim.new" "$DEST/swim"
else
    sudo cp .build/release/Swim "$DEST/swim.new" && sudo mv "$DEST/swim.new" "$DEST/swim"
fi
echo "Installed swim to $DEST/swim"
