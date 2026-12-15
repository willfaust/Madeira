#!/bin/bash
# Apply a Dungeons compatibility patch only for the selected ARM64EC build.
# The Wine pin stays unchanged. Never revert a pre-existing local patch.
set -eu
here="$(cd "$(dirname "$0")" && pwd)"
wine="$here/../../../wine"
patch="$here/$1.patch"
shift
if git -C "$wine" apply --check --reverse "$patch" 2>/dev/null; then
    exec "$@"
fi
git -C "$wine" apply --check "$patch"
git -C "$wine" apply "$patch"
trap 'git -C "$wine" apply --reverse "$patch" || exit 1' EXIT
"$@"
