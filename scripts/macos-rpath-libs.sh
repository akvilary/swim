#!/bin/bash
# macOS: the libraries a binary reaches through @rpath travel with it.
#
#     scripts/macos-rpath-libs.sh <binary> <directory>
#
# Prints the names of the files it copied into <directory>, one per line.
#
# A binary built for macOS 13 uses Swift 6.2's Span — swift-subprocess
# does — through a compatibility library, libswiftCompatibilitySpan.dylib,
# which macOS 26 carries in /usr/lib/swift and macOS 13-15 does not.
# SwiftPM links it as @rpath/... and points the rpath at the BUILD
# machine's toolchain: the binary runs there and dies at launch anywhere
# else ("Library not loaded: @rpath/libswiftCompatibilitySpan.dylib").
# A CI runner has Xcode, so it cannot see that either.
#
# So every library the binary needs through @rpath is taken from where the
# build found it — the toolchain directory named in the binary's own rpath
# list — and put next to the binary, where dyld finds it through the
# @loader_path rpath (SwiftPM's default for executables). Where the system
# has the library of its own, that copy stays preferred: /usr/lib/swift
# comes first in the rpath list. The binary itself is not touched.
set -euo pipefail

if [ $# -ne 2 ]; then
    echo "usage: $0 <binary> <directory>" >&2
    exit 2
fi
BIN=$1
OUT=$2
[ -f "$BIN" ] || { echo "error: no binary at $BIN" >&2; exit 1; }
mkdir -p "$OUT"

RPATHS=$(otool -l "$BIN" | awk '/LC_RPATH/{take=1; next} take && / path /{print $2; take=0}' | sort -u)
LIBS=$(otool -L "$BIN" | awk '$1 ~ /^@rpath\//{sub(/^@rpath\//, "", $1); print $1}' | sort -u)

# Nothing reaches through @rpath (a deployment target of 26 or newer):
# nothing to ship.
[ -n "$LIBS" ] || exit 0

if ! printf '%s\n' "$RPATHS" | grep -qx '@loader_path'; then
    echo "error: $BIN has no @loader_path rpath: a library put next to it would not be found" >&2
    exit 1
fi

ARCHS=$(lipo -archs "$BIN")
while IFS= read -r lib; do
    found=
    while IFS= read -r dir; do
        # @loader_path and the like are the user's side, not the build's.
        case "$dir" in @*) continue ;; esac
        if [ -f "$dir/$lib" ]; then found="$dir/$lib"; break; fi
    done <<< "$RPATHS"
    if [ -z "$found" ]; then
        echo "error: $BIN needs @rpath/$lib and no rpath of the binary holds it — nothing to ship" >&2
        exit 1
    fi
    cp "$found" "$OUT/$lib"
    for arch in $ARCHS; do
        if ! lipo -archs "$OUT/$lib" | tr ' ' '\n' | grep -qx "$arch"; then
            echo "error: $lib has no $arch slice ($BIN does)" >&2
            exit 1
        fi
    done
    # The binary on Apple Silicon only loads a library that carries a
    # signature: a broken one here is a crash at launch on the user's Mac.
    codesign --verify "$OUT/$lib"
    echo "$lib"
done <<< "$LIBS"
