#!/usr/bin/env bash
# A release's Windows files, in release.yml's jobs that sign and attach them (docs/PACKAGING.md ->
# "What signs a release"):
#
#   tools/ci/release_windows.sh programs <folder>       print the programs in <folder> that a release
#                                                       signs, one a line, by their paths in it
#   tools/ci/release_windows.sh ready <folder>          whether this run can sign them, and which
#   tools/ci/release_windows.sh installer <from> <folder>
#                                                       take the installer out of what its job handed over
#   tools/ci/release_windows.sh attach <tag> <folder>   put the runtime, the zip and the installer on
#                                                       the release, and write down what they are
#
# programs   goes by tools/windows/signed.txt. A program that the list does not name is a failure: it would
#            reach people without a signature. A program is told by its first bytes, never by its name.
# ready      reads the repository's variables, given as its environment (names, below). With all of them it
#            writes ready=true and files=<paths, a comma between> to $GITHUB_OUTPUT, and takes the zip of the
#            unsigned files away: it is made again from the signed ones. With none (a fork, or
#            no account yet) it says so in one notice and writes ready=false, and the release has its Windows
#            files unsigned. With only some it fails: a release meant to be signed is never left
#            unsigned without a word. None of the six is a secret.
# installer  <from> has to hold the installer and nothing else. Its job works with tools from elsewhere: a
#            program that came beside it would be signed with it, and replace the one of that name in <folder>.
# attach     with PUBLISH=true they are attached; in a trial only written down. SIGNED says which they are, for
#            the log. Then it writes what the rest of the run goes by, from those same files: the runtime's
#            entry for runtimes.json ($RUNNER_TEMP/pin/windows-x86_64.json) and every file's SHA-256
#            ($RUNNER_TEMP/sums/sums-windows-x86_64.txt). When something is missing or cannot be attached
#            it writes neither, so nothing names it. $GH names another gh.
#
# It runs in Git's bash on Windows, and its tests anywhere (tools/ci/release_windows_test.sh).
set -euo pipefail

names="AZURE_CLIENT_ID AZURE_TENANT_ID WINDOWS_SIGNING_ENDPOINT WINDOWS_SIGNING_ACCOUNT WINDOWS_SIGNING_PROFILE WINDOWS_SIGNING_PUBLISHER"
runtime="zigame-windows-x86_64.exe"
zip="zigame-windows-x86_64.zip"
installer="zigame-windows-x86_64.msi"

usage() { echo "usage: tools/ci/release_windows.sh programs <folder> | ready <folder> | installer <from> <folder> | attach <tag> <folder>" >&2; exit 2; }
die() { echo "::error title=$1::$2" >&2; exit 1; }
here="$(cd "$(dirname "$0")" && pwd)"
list="${SIGNED_LIST:-$here/../windows/signed.txt}"

is_program() { # <file>: a Windows program or library, or an installer (an OLE file)
    case "$(LC_ALL=C od -An -tx1 -N8 < "$1" | tr -d ' \n')" in 4d5a* | d0cf11e0a1b11ae1) return 0 ;; esac
    return 1
}

programs() { # <folder>
    [ -d "$1" ] || die "There are no Windows files to sign" "there is no folder $1"
    local file path ours="" line known
    while IFS= read -r file; do
        path="${file#"$1"/}"
        is_program "$file" || continue
        known=""
        while IFS= read -r line || [ -n "$line" ]; do
            line="${line%$'\r'}"
            case "$line" in
                "$path") known=1; ours="$ours$path"$'\n' ;;
                "$path by "*) known=1 ;;
            esac
        done < "$list"
        [ -n "$known" ] || die "A program in the Windows files is not on the list of what is signed" "$path. Name it in tools/windows/signed.txt: alone when it is ours and the release has to sign it, or with \`by <publisher>\` when it comes signed by somebody else"
    done < <(find "$1" -type f | LC_ALL=C sort)
    [ -n "$ours" ] || die "There are no Windows files to sign" "$1 has no program of ours in it"
    printf '%s' "$ours"
}

ready() { # <folder>
    : "${GITHUB_OUTPUT:?}"
    local name missing="" there=0 ours path files=""
    for name in $names; do
        if [ -n "${!name:-}" ]; then there=$((there + 1)); else missing="$missing${missing:+, }$name"; fi
    done
    if [ "$there" = 0 ]; then
        echo "::notice title=The Windows files are not signed::The repository has none of the variables $missing. So this release has its Windows files unsigned, and Windows names no publisher when one is started (docs/PACKAGING.md -> What signs a release)."
        echo "ready=false" >> "$GITHUB_OUTPUT"
        return 0
    fi
    [ -z "$missing" ] || die "The Windows files are not signed" "the repository has some of the variables that say how to sign them, but not $missing. Add them and run this job again (or take all six away for a release with unsigned Windows files)"
    for name in $names; do
        case "${!name}" in *[[:cntrl:]]*) die "The Windows files are not signed" "the variable $name has a line break or another control character in it" ;; esac
    done
    case "$WINDOWS_SIGNING_ENDPOINT" in https://*.codesigning.azure.net | https://*.codesigning.azure.net/) ;; *) die "The Windows files are not signed" "WINDOWS_SIGNING_ENDPOINT is no address of Artifact Signing, like https://weu.codesigning.azure.net" ;; esac
    ours="$(programs "$1")"
    while IFS= read -r path; do
        path="$1/$path"
        # What signs them is a Windows program.
        if command -v cygpath > /dev/null; then path="$(cygpath -w "$path")"; fi
        case "$path" in *,*) die "The Windows files are not signed" "$path has a comma in it, which parts one path from the next" ;; esac
        files="$files${files:+,}$path"
    done <<< "$ours"
    rm -f "$1/$zip"
    printf 'to sign:\n%s\n' "$ours"
    printf '%s\n' "ready=true" "files=$files" >> "$GITHUB_OUTPUT"
}

take_installer() { # <from> <folder>
    local came title="The installer is not taken over"
    came="$(cd "$1" 2> /dev/null && find . -mindepth 1 | sed 's|^\./||' | LC_ALL=C sort)" || true
    [ "$came" = "$installer" ] || die "$title" "its job may hand over $installer and nothing else, and it handed over: $(paste -sd, - <<< "$came" | sed 's/,/, /g')"
    [ -f "$1/$installer" ] && [ ! -L "$1/$installer" ] || die "$title" "$installer is no file"
    mkdir -p "$2"
    [ ! -e "$2/$installer" ] || die "$title" "there is one in $2 already"
    mv "$1/$installer" "$2/"
}

digest() { if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d' ' -f1; }

attach() { # <tag> <folder>
    : "${RUNNER_TEMP:?}" "${GITHUB_REPOSITORY:?}"
    local tag="$1" folder="$2" gh="${GH:-gh}" title="The Windows files are not on the release" there="" name all files=()
    rm -f "$RUNNER_TEMP/pin/windows-x86_64.json" "$RUNNER_TEMP/sums/sums-windows-x86_64.txt"
    all="$runtime $zip"
    if [ -s "$folder/$installer" ]; then all="$all $installer"; fi
    for name in $all; do
        [ -s "$folder/$name" ] || die "$title" "there is no $name in $folder"
        files+=("$folder/$name")
    done
    if [ "${PUBLISH:-}" = true ]; then
        there="$("$gh" release view "$tag" --repo "$GITHUB_REPOSITORY" --json assets -q '.assets[].name')" || die "$title" "there is no release $tag"
        # Installed copies believe the list, and it names these files by their digests.
        ! grep -qxF zigame-update.json <<< "$there" || die "$title" "$tag already has its signed update list: this release is finished"
        # The pin of an earlier try names the runtime that goes now, and an installer of one holds other programs.
        for name in runtimes.json "$installer"; do
            if grep -qxF "$name" <<< "$there"; then "$gh" release delete-asset "$tag" "$name" --repo "$GITHUB_REPOSITORY" --yes; fi
        done
        "$gh" release upload "$tag" "${files[@]}" --repo "$GITHUB_REPOSITORY" --clobber || die "$title" "they could not be attached to $tag"
        echo "on $tag, $(if [ "${SIGNED:-}" = true ]; then echo signed; else echo unsigned; fi): $all"
    fi
    mkdir -p "$RUNNER_TEMP/pin" "$RUNNER_TEMP/sums"
    printf '{"target":"windows-x86_64","asset":"%s","size":%s,"sha256":"%s"}\n' \
        "$runtime" "$(wc -c < "$folder/$runtime" | tr -d '[:space:]')" "$(digest "$folder/$runtime")" > "$RUNNER_TEMP/pin/windows-x86_64.json"
    for name in $all; do echo "$(digest "$folder/$name")  $name"; done > "$RUNNER_TEMP/sums/sums-windows-x86_64.txt"
    cat "$RUNNER_TEMP/pin/windows-x86_64.json" "$RUNNER_TEMP/sums/sums-windows-x86_64.txt"
}

case "${1:-} $#" in
    "programs 2") programs "$2" ;;
    "ready 2") ready "$2" ;;
    "installer 3") take_installer "$2" "$3" ;;
    "attach 3") attach "$2" "$3" ;;
    *) usage ;;
esac
