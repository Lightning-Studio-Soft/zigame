#!/usr/bin/env bash
# Print the flags `gh release create` takes for an engine release tag (docs/PACKAGING.md -> "The
# engine's release"):
#
#   tools/ci/release_flags.sh <tag>
#
# A release tag, `v` and MAJOR.MINOR.PATCH (v1.1.0), takes none: it becomes the latest release.
# A pre-release tag, the same with a SemVer pre-release after a `-` (v1.1.0-rc.1), takes
# `--prerelease --latest=false`: it is marked a pre-release and never becomes the latest, so every
# `releases/latest/download/<asset>` link (the install lines, the updater, the version check) keeps
# naming the newest full release. Anything else, build metadata (`+…`) included, is not a tag
# src/version.zig can name: it prints an error and exits 2 (tools/ci/release_flags_test.sh).
set -euo pipefail

if [ $# != 1 ]; then
    echo "usage: tools/ci/release_flags.sh <tag>" >&2
    exit 2
fi
number='(0|[1-9][0-9]*)'
release="^v$number\.$number\.$number\$"
pre_release="^v$number\.$number\.$number-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*\$"
if [[ "$1" =~ $release ]]; then
    exit 0
elif [[ "$1" =~ $pre_release ]]; then
    echo "--prerelease --latest=false"
else
    echo "tools/ci/release_flags.sh: $1 is not a release tag (v1.1.0, or v1.1.0-rc.1 for a pre-release)" >&2
    exit 2
fi
