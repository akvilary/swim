#!/usr/bin/env bash
# From-scratch build census of the swim package, in a throwaway scratch path
# (the developer's .build cache is left alone). The gate: both configurations
# exit 0 and emit NO warning under Sources/. Warnings in Tests/ are reported,
# not gated — three pre-existing ones live in old test files.
#
# Usage: scripts/verify/build_check.sh
set -u
cd "$(dirname "$0")/../.." || exit 2
scratch="$(mktemp -d /tmp/swim-build-check.XXXXXX)"
status=0
for config in debug release; do
    args=(--scratch-path "$scratch/$config")
    [ "$config" = release ] && args+=(-c release)
    [ "$config" = debug ] && args+=(--build-tests)
    log="$scratch/$config.log"
    swift build "${args[@]}" >"$log" 2>&1
    code=$?
    # Swift prints diagnostics as <path>:<line>:<col>: warning: … (ANSI-coloured)
    # and overwrites its progress line with \r: split on \r, strip the colour and
    # the diagnostic-id trailer, keep one line per diagnostic.
    plain="$(tr '\r' '\n' < "$log" | sed -E 's/\x1B\[[0-9;]*[a-zA-Z]//g; s/\[#.*//' | grep -E 'error:|warning:' | grep -vE '^[ |]*[|]' | sort -u)"
    sources=$(printf '%s\n' "$plain" | grep -c '/Sources/')
    tests=$(printf '%s\n' "$plain" | grep -c '/Tests/')
    errors=$(printf '%s\n' "$plain" | grep -c 'error:')
    printf '%-8s exit=%s  warnings: Sources %s, Tests %s  errors: %s\n' "$config" "$code" "$sources" "$tests" "$errors"
    if [ -n "$plain" ]; then
        printf '%s\n' "$plain" | cut -c1-200 | sed 's/^/         /'
    fi
    if [ "$code" -ne 0 ] || [ "$sources" -ne 0 ]; then
        status=1
    fi
done
rm -rf "$scratch"
if [ "$status" -ne 0 ]; then
    echo "FAIL: a build failed or Sources/ is not warning-free"
else
    echo "ok: both configurations build from scratch with zero warnings under Sources/"
fi
exit "$status"
