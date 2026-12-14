#!/bin/bash
set -e
# The default destination is on sudo's secure_path, so a from-source build
# is `sudo swim`-capable out of the box. DESTDIR is the same override
# vocabulary as install.sh's (an unprivileged prefix like
# DESTDIR=~/.local/bin keeps the old behavior for CI and containers).
DEST="${DESTDIR:-/usr/local/bin}"
# Guarded BEFORE the build: a bad destination fails in seconds, not after
# a full compile. The guard covers the destination this script knows now —
# a DESTDIR given, or the default when the shell runs no swim yet. With a
# swim in PATH the new version goes where that one is (the installer's
# rule, decided after the build), and the installer says what is wrong
# with that place.
if [ -n "${DESTDIR:-}" ] || ! command -v swim >/dev/null 2>&1; then
    if [ ! -d "$DEST" ]; then
        echo "error: $DEST does not exist — create it, or set DESTDIR to an existing prefix" >&2
        exit 1
    fi
    if [ ! -w "$DEST" ] && ! command -v sudo >/dev/null 2>&1; then
        echo "error: $DEST is not writable and sudo is unavailable — set DESTDIR to a writable prefix" >&2
        exit 1
    fi
fi
if [ "$(uname -s)" = "Linux" ]; then
    swift build -c release --static-swift-stdlib
else
    swift build -c release
fi
# Placement is the installer's (its --local door): the ONE rule for where
# swim goes — in place where the shell already runs it from, else the
# destination above — and the check that `swim` in PATH runs what was
# built. sudo only where the destination needs it: a writable user prefix
# must not receive a root-owned binary.
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT
cp .build/release/Swim "$stage/swim"
bash "$(dirname "$0")/install.sh" --local "$stage"
