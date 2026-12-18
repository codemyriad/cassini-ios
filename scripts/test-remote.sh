#!/bin/sh
# Runs scripts/test.sh on the Mac named by ZIRMETO_MAC, over SSH: scripts/test-remote.sh [tier] [xcodebuild arguments].
# The tiers are scripts/test.sh's fast, app, ui and all (default all, as there; changed needs git, which the copy
# lacks): the string catalog check and swift test, then xcodegen, the build for testing and the hosted and UI tests on
# simulator clones. Without ZIRMETO_MAC the same tier runs here. The remote Mac needs Xcode 26 or newer, xcodegen and
# the iOS simulators (iPhone 17, iPad Pro 13-inch (M5)); the script checks the Xcode version before it copies anything.
# The tree is synced to ~/dev/zirmeto-ios there, with ../cassini-format beside it so the conformance vectors cannot be
# skipped (ZIRMETO_CONFORMANCE_REQUIRED=1). Builds and caches stay on the remote Mac between runs (DerivedData.noindex,
# .build and .test-cache under ~/dev/zirmeto-ios). The gitignored .tools (local runtime builds, models, benchmarks) is
# not copied: the tiers link the released runtime, which the remote Mac downloads once when it resolves the packages.
set -eu
here="$(cd "$(dirname "$0")/.." && pwd)"
if [ -z "${ZIRMETO_MAC:-}" ]; then
    ZIRMETO_CONFORMANCE_REQUIRED=1 exec "$here/scripts/test.sh" "$@"
fi
host="$ZIRMETO_MAC"
tier="${1:-all}"; [ $# -gt 0 ] && shift

version=$(ssh "$host" 'export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH; xcodebuild -version' | sed -n 's/^Xcode \([0-9]*\).*/\1/p')
if [ "${version:-0}" -lt 26 ]; then
    echo "error: $host has Xcode ${version:-?}; Zirmeto needs Xcode 26 or newer" >&2
    exit 1
fi

ssh "$host" 'mkdir -p ~/dev'
rsync -az --delete --exclude .build --exclude .git --exclude DerivedData --exclude DerivedData.noindex --exclude .test-cache --exclude .tools --exclude '*.xcodeproj' \
    "$here/" "$host:dev/zirmeto-ios/"
format="$here/../zirmeto-format"
[ -d "$format" ] || format="$here/../cassini-format"
# A worktree can sit away from the main checkout.
[ -d "$format" ] || format="$(dirname "$(git -C "$here" rev-parse --path-format=absolute --git-common-dir)")/../zirmeto-format"
[ -d "$format" ] || format="$(dirname "$(git -C "$here" rev-parse --path-format=absolute --git-common-dir)")/../cassini-format"
rsync -az --delete --exclude .git --exclude site --exclude node_modules "$format/" "$host:dev/cassini-format/"
quoted=""
for argument in "$@"; do quoted="$quoted '$(printf '%s' "$argument" | sed "s/'/'\\\\''/g")'"; done
ssh "$host" "export PATH=/opt/homebrew/bin:/usr/local/bin:\$PATH; cd ~/dev/zirmeto-ios && ZIRMETO_CONFORMANCE_REQUIRED=1 scripts/test.sh $tier$quoted"
