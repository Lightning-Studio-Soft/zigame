#!/usr/bin/env bash
# Put the Mac's files on the release, in release.yml's `mac` job (docs/PACKAGING.md -> "What signs
# a release"):
#
#   tools/ci/release_mac.sh <tag> signed <folder>       what tools/mac/sign_release.sh left in <folder>:
#                                                       the runtime, the .dmg and the .app.tar.gz
#   tools/ci/release_mac.sh <tag> unsigned <runtime>    the runtime alone, when there is no certificate
#
# Once they are attached it writes what the rest of the run goes by, from those same files: the
# runtime's entry for runtimes.json ($RUNNER_TEMP/pin/macos-aarch64.json) and every file's SHA-256
# ($RUNNER_TEMP/sums/sums-macos-aarch64.txt), then `signed=true` or `signed=false` to $GITHUB_OUTPUT.
# When something is missing or cannot be attached it writes none of them, so nothing names it.
#
# An unsigned runtime has no .dmg beside it, and never takes the place of a signed one. $GH names
# another gh (tools/ci/release_mac_test.sh has a stand-in). bash 3.2, the one a Mac has.
set -euo pipefail

usage() { echo "usage: tools/ci/release_mac.sh <tag> signed <folder> | unsigned <runtime>" >&2; exit 2; }
die() { echo "::error title=The Mac's files are not on the release::$*" >&2; exit 1; }
[ $# = 3 ] || usage
tag="$1"
gh="${GH:-gh}"
: "${RUNNER_TEMP:?}" "${GITHUB_REPOSITORY:?}" "${GITHUB_OUTPUT:?}"
runtime="zigame-macos-aarch64"
only_signed="zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz"
there="$("$gh" release view "$tag" --repo "$GITHUB_REPOSITORY" --json assets -q '.assets[].name')" || die "there is no release $tag"
on_release() { grep -qxF "$1" <<< "$there"; }
# Installed copies believe the list, and it names the Mac's app by its digest.
! on_release zigame-update.json || die "$tag already has its signed update list: this release is finished"

digest() { if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d' ' -f1; }

case "$2" in
    signed)
        folder="$3"
        names="$runtime $only_signed"
        signed=true
        ;;
    unsigned)
        [ -s "$3" ] || die "there is no runtime at $3"
        # A release that was signed before, by this workflow or by hand.
        for name in $only_signed; do
            ! on_release "$name" || die "$tag has its signed $name, and this run has no certificate: its unsigned runtime does not replace the signed one"
        done
        folder="$RUNNER_TEMP/unsigned-runtime"
        rm -rf "$folder"
        mkdir -p "$folder"
        cp "$3" "$folder/$runtime"
        names="$runtime"
        signed=false
        ;;
    *) usage ;;
esac

rm -f "$RUNNER_TEMP/pin/macos-aarch64.json" "$RUNNER_TEMP/sums/sums-macos-aarch64.txt"
files=()
for name in $names; do
    [ -s "$folder/$name" ] || die "there is no $name in $folder"
    files+=("$folder/$name")
done
# The pin of an earlier try names the runtime that goes now. The `pin` job attaches the new one.
if on_release runtimes.json; then "$gh" release delete-asset "$tag" runtimes.json --repo "$GITHUB_REPOSITORY" --yes; fi
"$gh" release upload "$tag" "${files[@]}" --repo "$GITHUB_REPOSITORY" --clobber || die "they could not be attached to $tag"

mkdir -p "$RUNNER_TEMP/pin" "$RUNNER_TEMP/sums"
printf '{"target":"macos-aarch64","asset":"%s","size":%s,"sha256":"%s"}\n' \
    "$runtime" "$(wc -c < "$folder/$runtime" | tr -d '[:space:]')" "$(digest "$folder/$runtime")" > "$RUNNER_TEMP/pin/macos-aarch64.json"
for name in $names; do echo "$(digest "$folder/$name")  $name"; done > "$RUNNER_TEMP/sums/sums-macos-aarch64.txt"
cat "$RUNNER_TEMP/pin/macos-aarch64.json" "$RUNNER_TEMP/sums/sums-macos-aarch64.txt"
echo "signed=$signed" >> "$GITHUB_OUTPUT"
