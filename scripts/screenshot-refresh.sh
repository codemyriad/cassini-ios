#!/bin/bash
# Regenerates all committed iOS screenshots under docs/screenshots/ in place for the nightly
# screenshot-refresh workflow (D-1138 / D-1239).
#
# Wraps scripts/screenshots.sh (full iPhone + iPad, light + dark, English), which updates
# docs/screenshots/ in place, deletes obsolete PNGs when the full run succeeds, and exits
# non-zero on any failure. Removes only this run's simulator clones on exit unless
# ZIRMETO_KEEP_SIMS=1.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
screenshots_script="${ZIRMETO_SCREENSHOTS_SCRIPT:-$root/scripts/screenshots.sh}"
test_script="${ZIRMETO_TEST_SCRIPT:-$root/scripts/test.sh}"

if [ -z "${DEVELOPER_DIR:-}" ] && [ -d /Applications/Xcode_27.0.app/Contents/Developer ]; then
    export DEVELOPER_DIR=/Applications/Xcode_27.0.app/Contents/Developer
fi

export ZIRMETO_LOCK_MINUTES="${ZIRMETO_LOCK_MINUTES:-90}"
export ZIRMETO_KEEP_SIMS="${ZIRMETO_KEEP_SIMS:-0}"

if [ -z "${ZIRMETO_SIM_PREFIX:-}" ]; then
    if [ -n "${RUNNER_NAME:-}" ]; then
        runner_slug=$(printf '%s' "$RUNNER_NAME" | tr -cs 'A-Za-z0-9._-' '-' | sed 's/^-*//; s/-*$//')
        export ZIRMETO_SIM_PREFIX="ts-ci-shot-refresh-${runner_slug:-runner}"
    else
        ZIRMETO_SIM_PREFIX="ts-$(basename "$root")"
        export ZIRMETO_SIM_PREFIX
    fi
fi

cleanup() {
    local rc=$?
    trap - EXIT
    if [ "${ZIRMETO_KEEP_SIMS:-0}" != 1 ]; then
        "$test_script" clean || true
    fi
    exit "$rc"
}
trap cleanup EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

"$screenshots_script" "$@"
