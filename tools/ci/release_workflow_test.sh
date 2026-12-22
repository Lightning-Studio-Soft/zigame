#!/usr/bin/env bash
# Tests for what release.yml signs and what it says about it (docs/PACKAGING.md -> "What signs a
# release"). First the workflow is read: which jobs see a secret, that they see it only for a version
# tag's own run and compile nothing, which actions they use, what runs after what. Then its steps run
# here as they are written, with GitHub and Apple's side played by stand-ins: from the runtime job's
# unsigned Mac files to a runtimes.json that names the signed ones.
#
#   bash tools/ci/release_workflow_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2
root="$PWD"
workflow="${WORKFLOW:-$root/.github/workflows/release.yml}"
command -v jq > /dev/null || { echo "tools/ci/release_workflow_test.sh: skipped, no jq on PATH"; exit 0; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
passed=0
failed=0
log=/dev/null
check() { # <what holds> <condition...>
    local name="$1"
    shift
    if "$@"; then passed=$((passed + 1)); else
        echo "FAIL $name"
        [ ! -s "$log" ] || sed 's/^/  | /' "$log" | tail -8
        failed=$((failed + 1))
    fi
}
is() { # <what> <want> <got>
    log=/dev/null
    check "$1: \"$2\" (it is \"$3\")" [ "$2" = "$3" ]
}
none() { is "$1" "" "$2"; }

# ── The workflow, read ───────────────────────────────────────────────────────────────────
# Each job without its comments: <job>.head up to its steps, then <job>.step01, .step02…
jobs="$work/jobs"
mkdir -p "$jobs"
awk -v dir="$jobs" '
    /^jobs:/ { reading = 1; next }
    !reading || /^ *#/ || /^ *$/ { next }
    /^  [a-z_-]+:$/ { name = $1; sub(/:/, "", name); part = dir "/" name ".head"; n = 0; next }
    /^      - / { part = sprintf("%s/%s.step%02d", dir, name, ++n) }
    { print > part }
' "$workflow"
# A field of a job, on one line: `if`, `needs`, `environment`.
field() { # <job> <field>
    awk -v field="$2" '
        $0 ~ "^    " field ":" { sub("^    " field ": *", ""); sub(/^>-$/, ""); text = $0; on = 1; next }
        on && /^    [^ ]/ { exit }
        on { gsub(/^ +| +$/, ""); text = text " " $0 }
        END { gsub(/  +/, " ", text); sub(/^ /, "", text); print text }
    ' "$jobs/$1.head" 2> /dev/null
}
# The names of the jobs with a line like this one in them.
jobs_with() { grep -lE -- "$1" "$jobs"/* 2> /dev/null | sed 's|.*/||; s/\..*//' | sort -u | paste -sd' ' -; }
step() { grep -lxF -- "      - name: $2" "$jobs/$1".step* 2> /dev/null; } # <job> <name>: its file
# The `run:` block of a step, comments included.
script() { # <name>
    awk -v name="      - name: $1" '
        $0 == name { found = 1; next }
        found && /^        run: \|/ { body = 1; next }
        found && !body && /^        run: / { sub(/^        run: /, ""); print; exit }
        body && /[^ ]/ && !/^          / { exit }
        body { print substr($0, 11) }
    ' "$workflow"
}

is "the jobs that see a secret" "mac update" "$(jobs_with 'secrets[^ ]')"
is "the jobs in an environment" "mac update" "$(jobs_with '^    environment:')"
for job in mac update; do
    is "$job's environment" release "$(field "$job" environment)"
    condition="$(field "$job" if)"
    # The last one: what the other jobs built is the commit that GitHub says this run is for.
    for part in "needs.release.result == 'success'" "needs.release.outputs.publish == 'true'" "needs.release.outputs.from_tag == 'true'" \
        "needs.release.outputs.ref == github.sha"; do
        check "$job runs only when $part" grep -qF -- "&& $part" <<< "$condition"
    done
    none "$job has no other way in" "$(grep -oE '\|\||always\(\)' <<< "$condition")"
done
is "the secrets of the job that signs the Mac's files" "APPLE_SIGN_IDENTITY ASC_ISSUER_ID ASC_KEY_ID ASC_KEY_P8 MACOS_CERT_P12 MACOS_CERT_PASSWORD" \
    "$(cat "$jobs"/mac.* 2> /dev/null | grep -oE 'secrets\.[A-Z0-9_]+' | sed 's/.*\.//' | sort -u | paste -sd' ' -)"
is "the secrets of the job that signs the update list, where a program of ours runs" ZIGAME_UPDATE_KEY \
    "$(cat "$jobs"/update.* 2> /dev/null | grep -oE 'secrets\.[A-Z0-9_]+' | sed 's/.*\.//' | sort -u | paste -sd' ' -)"
none "a secret is a step's environment variable and nothing else" \
    "$(grep -hE 'secrets[^ ]' "$jobs"/* | grep -vE "^          [A-Z0-9_]+: \\\$\{\{ secrets\.[A-Z0-9_]+( != '')? \}\}\$")"
none "a step that gets a secret gets no token of GitHub's, and is a script of ours" \
    "$(grep -lE 'secrets\.[A-Z0-9_]+ \}\}' "$jobs"/* | xargs -r grep -lE 'GH_TOKEN|github\.token|uses:')"
# shellcheck disable=SC2016 # the workflow's own variables, not this shell's
none "a step that starts a zigame has no token that could change the release" \
    "$(grep -lE '(bin|MacOS)/zigame|\$ZIGAME|\$BIN' "$jobs"/* | xargs -r grep -lE 'GH_TOKEN|github\.token' | sed 's|.*/||')"
is "how many steps get Apple's secrets" 1 "$(grep -lE 'secrets\.' "$jobs"/mac.* 2> /dev/null | wc -l | tr -d ' ')"
is "who else can start this workflow" "on: push: schedule: pull_request: workflow_dispatch:" \
    "$(awk '/^on:/ { on = 1 } on && /^[a-z]/ && !/^on:/ { exit } on && /^(  )?[a-z_]+:/ { print $1 }' "$workflow" | paste -sd' ' -)"

# The first job decides the commit, and every other one takes that: a branch can be called like the tag, and
# actions/checkout given the bare name takes the branch (tools/ci/release_runtime_test.sh runs that job's steps).
# shellcheck disable=SC2016 # GitHub's braces
{
    check "the commit is the one that the first job checked out" grep -qxF '      ref: ${{ steps.commit.outputs.ref }}' "$jobs/release.head"
    none "every checkout takes a commit, and never a name" "$(grep -l 'actions/checkout@' "$jobs"/* | while read -r file; do
        ref="$(sed -n 's/^          ref: //p' "$file")"
        case "${file##*/} $ref" in
            release.*' ${{ steps.tag.outputs.ref }}' | *' ${{ needs.release.outputs.ref }}' | mac.*' ${{ github.sha }}' | update.*' ${{ github.sha }}') ;;
            *) echo "${file##*/}: \"$ref\"" ;;
        esac
    done)"
    none "no script has text in it that a person or a job wrote: it comes as a variable" "$(for file in "$jobs"/*.step*; do
        awk '/^        run:/ { on = 1; print; next } on && /^        [^ ]/ { on = 0 } on' "$file"
    done | grep -oE '\$\{\{[^}]*\}\}' | sort -u | grep -vE '^\$\{\{ (matrix\.[a-z_]+|needs\.[a-z-]+\.result) \}\}$')"
}

none "each action is pinned by its commit" "$(grep -E '^ *(- )?uses:' "$workflow" | grep -vE 'uses: [a-z-]+/[a-z/-]+@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$')"
none "each action has one commit in all of it" "$(grep -oE 'uses: [^ ]+' "$workflow" | sort -u | sed 's/@.*//' | uniq -d)"
none "the jobs with a secret use GitHub's own three actions" \
    "$(cat "$jobs"/mac.* "$jobs"/update.* 2> /dev/null | grep -oE 'uses: [^@]+' | sort -u | grep -vxE 'uses: actions/(checkout|download-artifact|upload-artifact)')"
for job in mac update; do
    checkout="$(grep -l 'actions/checkout@' "$jobs/$job".step* 2> /dev/null)"
    # shellcheck disable=SC2016 # GitHub's braces, not the shell's
    check "$job reads the scripts of the commit it runs for" grep -qxF '          ref: ${{ github.sha }}' "${checkout:-/dev/null}"
    check "$job leaves no token in its checkout" grep -qxF '          persist-credentials: false' "${checkout:-/dev/null}"
    none "$job compiles nothing" "$(grep -hE '(^|[^a-z0-9_./-])(zig|cargo|npm|make|cc|clang|swiftc?)( |$)|zig_bump|actions/cache' "$jobs/$job".* 2> /dev/null)"
done

order() { # <job> <step name...>: they come in this order
    local job="$1" last=0 file number wanted
    shift
    for wanted in "$@"; do
        file="$(step "$job" "$wanted")"
        number="${file##*step}"
        [ -n "$file" ] && [ "$((10#$number))" -gt "$last" ] || return 1
        last=$((10#$number))
    done
}
check "the Mac's files are signed, the keychain goes, and then they are attached" \
    order mac "Make a keychain of this run's own from the secrets" "Sign and notarize the runtime, zigame.app and the .dmg" "Remove the keychain" "Attach the Mac's files to the release"
removal="$(step mac "Remove the keychain")"
check "the keychain is removed whatever happened" grep -qxF '        if: always()' "${removal:-/dev/null}"
check "and by the script" grep -qxF '        run: tools/mac/ci_keychain.sh remove' "${removal:-/dev/null}"
signing="$(step mac "Sign and notarize the runtime, zigame.app and the .dmg")"
check "nothing is signed without a certificate" grep -qxF "        if: steps.keychain.outputs.ready == 'true'" "${signing:-/dev/null}"
limit="$(sed -n 's/^        timeout-minutes: //p' "${signing:-/dev/null}")"
check "a signing that hangs ends before the job does, so the keychain goes then too" [ "${limit:-999}" -lt "$(field mac timeout-minutes)" ] 2> /dev/null
attaching="$(step mac "Attach the Mac's files to the release")"
none "after a failed signing nothing is attached" "$(grep -E 'if:.*(always|failure|cancelled)' "${attaching:-/dev/null}")"
check "the list is gathered, signed and attached" \
    order update "Gather the downloads the list names, and check each" "Let this release's zigame write and sign the list" "Attach the list, and point channel-pre at a pre-release"

needs() { # <job> <other...>
    local job="$1" other
    shift
    for other in "$@"; do grep -qxF -- "$other" <<< "$(field "$job" needs | tr -d "[]," | tr " " "\n")" || return 1; done
}
check "the Mac's files are signed after they are built" needs mac release runtime
check "runtimes.json is put together after the Mac's files are signed" needs pin runtime web mac
check "the update list comes after everything that makes a file" needs update web runtime msi mac try-mac pin
condition="$(field update if)"
# One that failed now can have left the files of an earlier attempt on the release, and their digests
# in this run: what Defender or Apple's notary refused today would be offered to every installed copy.
# And a release with its list is finished: what failed, the browser module too, could not be made again.
for job in web runtime msi mac pin; do
    check "no list when the job $job failed" grep -qF "&& needs.$job.result == 'success'" <<< "$condition"
done
# It ran, or there is none to try. A try that was cancelled, or ran out of time, says neither.
check "no list of a Mac download that was not seen to run" \
    grep -qF "&& contains(fromJSON('[\"success\", \"skipped\"]'), needs.try-mac.result)" <<< "$condition"
check "the summary comes last" needs summary web runtime mac try-mac msi pin update

# `always()` and `!cancelled()` also run a job after the first one refused the tag.
for job in $(jobs_with 'gh release (upload|create|delete)|release_mac\.sh|release_list\.sh|channel_pre\.sh'); do
    condition="$(field "$job" if)"
    case "$condition" in *'always()'* | *'cancelled()'* | *'failure()'*)
        check "$job writes nothing to a release that was refused" grep -qF "needs.release.result == 'success'" <<< "$condition" ;;
    esac
done
# shellcheck disable=SC2016
check "the runtime job leaves the Mac's runtime to the job that signs it, when there is one" \
    grep -qxF "      MAC_JOB_ATTACHES: \${{ matrix.target == 'macos-aarch64' && needs.release.outputs.from_tag == 'true' }}" "$jobs/runtime.head"
is "how many steps of the runtime job ask that" 2 "$(grep -lE "^        if: .*env\.MAC_JOB_ATTACHES != 'true'" "$jobs"/runtime.step* | wc -l | tr -d ' ')"
is "when the signing keychain is rehearsed" "needs.release.outputs.publish != 'true'" "$(field rehearsal if)"

# Two runs of one tag would replace each other's files, so they take turns: the group goes by the tag.
# shellcheck disable=SC2016
is "what takes turns" "group: release-\${{ github.event_name == 'pull_request' && github.ref || github.event.inputs.tag || github.ref_type == 'tag' && github.ref_name || github.run_id }}" \
    "$(sed -n '/^concurrency:/,/^$/s/^  group: /group: /p' "$workflow")"

# Zig does not hash a package it finds in zig-pkg/, so a run that publishes takes none from the cache, which
# others write. It has them checked instead.
none "a run that publishes reads no cache" "$(grep -l 'uses: actions/cache' "$jobs"/* | xargs -r grep -LxF "        if: needs.release.outputs.publish != 'true'" | sed 's|.*/||')"
packages="Take a release's packages from where each one is checked"
for job in $(jobs_with '^            (zig|  *zig) build'); do
    file="$(step "$job" "$packages")"
    check "$job, which compiles, has its packages checked in a run that publishes" grep -qxF "        if: needs.release.outputs.publish == 'true'" "${file:-/dev/null}"
    check "$job has them before it compiles" [ -n "$file" -a "$file" \< "$(grep -lE '^            (  *)?zig build' "$jobs/$job".step* | head -1)" ]
done

# Defender looks at the Windows files in every run, before any of them is attached.
defender="$(step runtime "Have Microsoft Defender look at the Windows files")"
is "when Defender looks" "        if: matrix.target == 'windows-x86_64'" "$(grep -E '^        if:' "${defender:-/dev/null}")"
check "Defender looks before the first upload" [ -n "$defender" -a "$defender" \< "$(grep -lE 'gh release upload|actions/upload-artifact' "$jobs"/runtime.step* | head -1)" ]
# shellcheck disable=SC2016
is "what is done when nobody says otherwise, as when a tag is pushed" "DEFENDER: \${{ github.event.inputs.defender || 'check' }}" "$(sed -n 's/^          DEFENDER: /DEFENDER: /p' "${defender:-/dev/null}")"
is "a trial runs for a change to" '[".github/workflows/release.yml", "tools/ci/defender.ps1", "tools/mac/*.sh"]' "$(sed -n 's/^    paths: //p' "$workflow")"

none "every script it names is there, and one it starts by its name alone may be run" \
    "$(grep -vE '^ *#' "$workflow" | grep -oE '(bash |-f |Test-Path )?(\./)?tools/[a-z_/0-9]+\.(sh|ps1)' | sort -u | while read -r call; do
        file="${call##* }"
        if [ ! -f "$file" ]; then echo "no $file"; fi
        case "$call" in *' '* | *.ps1) ;; *) [ -x "$file" ] || echo "$file is not executable" ;; esac
    done)"

# ── Its steps, run ───────────────────────────────────────────────────────────────────────
mkdir -p "$work/bin"
ln -s "$root/tools/ci/release_fake_gh.sh" "$work/bin/gh"
printf '#!/bin/sh\nexit 0\n' > "$work/bin/sudo" # nothing is installed here
chmod +x "$work/bin/sudo"
number=0
scene() { # <name>: a GitHub with no release yet, and a checkout of the scripts with Apple's side played
    scene="$1"
    number=$((number + 1))
    at="$work/scene$number"
    log="$at/log"
    release="$at/releases/v1.1.0"
    mkdir -p "$at/releases" "$at/temp" "$at/checkout/tools/mac" "$at/checkout/src"
    cp -r tools/ci "$at/checkout/tools/"
    cp src/version.zig "$at/checkout/src/"
    sed -i.bak 's/^pub const engine = .*/pub const engine = "1.1.0";/' "$at/checkout/src/version.zig"
    : > "$at/output"
}
# Runs a step as it is written, in the checkout; sets $status.
run() { # <step name> [NAME=value...]
    local text
    text="$(script "$1")"
    shift
    text="${text//\$\{\{ matrix.asset \}\}/zigame-windows-x86_64.exe}"
    text="${text//\$\{\{ matrix.target \}\}/windows-x86_64}"
    status=0
    # What the runner's bash is given: it stops at the first failure.
    (cd "$at/checkout" && env PATH="$work/bin:$PATH" RELEASES="$at/releases" GH_TOKEN=not-a-token TAG=v1.1.0 RUNNER_TEMP="$at/temp" \
        GITHUB_REPOSITORY=o/r GITHUB_RUN_ID=77 GITHUB_OUTPUT="$at/output" "$@" bash -eo pipefail -c "${text:-exit 9}") > "$log" 2>&1 || status=$?
}
good() { check "$scene: $1" "${@:2}"; }
says() { grep -qF -- "$1" "$log"; }
assets() { (cd "$release" 2> /dev/null && echo *); }
put() { mkdir -p "$release" && for file in "$@"; do echo "$file of before" > "$release/$file"; done; }
sha() { if command -v sha256sum > /dev/null; then sha256sum < "$1"; else shasum -a 256 < "$1"; fi | cut -d' ' -f1; }
entry() { # <target> <asset> <file>
    printf '{"target":"%s","asset":"%s","size":%s,"sha256":"%s"}\n' "$1" "$2" "$(wc -c < "$3" | tr -d ' ')" "$(sha "$3")" > "$at/checkout/pin/$1.json"
}
make_release="Make the release for this tag"

scene "a new tag"
run "$make_release" FROM_TAG=true
good "it makes the release" [ -d "$release" ]
good "which is not the latest" grep -qF -- "--latest=false" "$release/.created"
good "and says nothing" [ ! -s "$log" ]

scene "a tag whose release was half made"
put zigame-macos-aarch64 runtimes.json zigame-windows-x86_64.zip
run "$make_release" FROM_TAG=true
good "it goes on" [ "$status" = 0 ]
good "without the earlier pin, which names files that change now" [ "$(assets)" = "zigame-macos-aarch64 zigame-windows-x86_64.zip" ]

scene "a finished release"
put zigame-update.json runtimes.json zigame-macos-aarch64
run "$make_release" FROM_TAG=true
good "it stops" [ "$status" = 1 ]
good "and says why" says "::error::v1.1.0 already has its signed update list: this release is finished"
good "nothing changed" [ "$(assets)" = "runtimes.json zigame-macos-aarch64 zigame-update.json" ]

# One call that fails says nothing about the release: only "release not found" means that there is none.
scene "a finished release that GitHub does not show at once"
put zigame-update.json runtimes.json zigame-macos-aarch64
run "$make_release" FROM_TAG=true GH_FAILS="release view" GH_FAILS_ONCE=1
good "it stops" [ "$status" = 1 ]
good "and says what GitHub said" says "::error::GitHub did not say what v1.1.0 has, so nothing was changed: gh: HTTP 502: Bad Gateway"
good "nothing changed" [ "$(assets)" = "runtimes.json zigame-macos-aarch64 zigame-update.json" ]

scene "a run from a branch"
run "$make_release" FROM_TAG=false
good "it makes the release" [ -d "$release" ]
good "and says that nothing is signed, and which run would" says "gh workflow run release.yml --repo o/r --ref v1.1.0 -f tag=v1.1.0"
put zigame-macos-aarch64.dmg runtimes.json
run "$make_release" FROM_TAG=false
good "a release with its signed Mac download is left alone" [ "$status" = 1 ]
good "all of it" [ "$(assets)" = "runtimes.json zigame-macos-aarch64.dmg" ]

# `gh run rerun <run> --failed` leaves out the first job, which stops a run for a finished release. So an older
# run's jobs would replace files under the signed list, and every step that attaches one asks for itself.
# shellcheck disable=SC2016 # the stand-ins' own $1 and $3
ours() { # what a run's jobs hand to these steps: all of it, on this machine
    local name
    mkdir -p "$at/temp/editor" "$at/temp/sums" "$at/checkout/pin" "$at/checkout/tools/release"
    for name in zigame-windows-x86_64.exe editor/zigame-windows-x86_64.zip zigame.wasm libzigame-web.a; do echo "${name##*/} of this run" > "$at/temp/$name"; done
    # The installer of this stand-in is the zip it is made from.
    printf '#!/bin/sh\nmkdir -p "$3" && cp "$1" "$3/zigame-windows-x86_64.msi"\n' > "$at/checkout/tools/release/make_msi.sh"
    printf '#!/bin/sh\ntest -f "$1"\n' > "$at/checkout/tools/release/check_msi.sh"
    chmod +x "$at/checkout/tools/release/"*.sh
}
theirs() { ! grep -qv ' of before$' "$release"/*; } # nothing on the release is of this run
attached() { # <file>: what the release holds as it
    cat "$release/$1" 2> /dev/null
}
uploads=()
while read -r file; do uploads+=("$(sed -n 's/^      - name: //p' "$file")"); done < <(grep -l 'gh release upload' "$jobs"/*.step* | grep -v '/release\.')
is "how many steps outside the first job attach something" 5 "${#uploads[@]}"
for name in "${uploads[@]}"; do
    scene "\"$name\""
    ours
    put zigame-windows-x86_64.exe zigame-windows-x86_64.zip zigame-windows-x86_64.msi zigame.wasm libzigame-web.a runtimes.json zigame-update.json
    echo "$(sha "$release/zigame-windows-x86_64.zip")  zigame-windows-x86_64.zip" > "$at/temp/sums/sums-windows-x86_64.txt"
    entry windows-x86_64 zigame-windows-x86_64.exe "$release/zigame-windows-x86_64.exe"
    run "$name" PUBLISH=true
    good "a finished release stops it" [ "$status" = 1 ]
    good "and it says so" says "::error::v1.1.0 already has its signed update list: this release is finished"
    good "with nothing changed" theirs
    run "$name" PUBLISH=true GH_FAILS="release view"
    good "it stops when GitHub does not say" [ "$status" = 1 ]
    good "with nothing changed then either" theirs
    rm "$release/zigame-update.json"
    : > "$at/releases/uploads.log"
    run "$name" PUBLISH=true
    good "one that is not finished gets the file" [ "$status" = 0 -a -s "$at/releases/uploads.log" ]
done

# The signed list vouches for the installer, so that is made from the zip this run's own job made.
installer="Make the MSI from the Windows zip, check it and attach it"
for mark in " " "*"; do # Git Bash on Windows writes the second
    scene "the installer, from digests with \"$mark\" before the name"
    ours
    mkdir -p "$release" && cp "$at/temp/editor/zigame-windows-x86_64.zip" "$release/"
    echo "$(sha "$release/zigame-windows-x86_64.zip") ${mark}zigame-windows-x86_64.zip" > "$at/temp/sums/sums-windows-x86_64.txt"
    run "$installer"
    good "it is made from this run's zip" [ "$status" = 0 -a "$(attached zigame-windows-x86_64.msi)" = "zigame-windows-x86_64.zip of this run" ]
    good "and its digest is written down" grep -qx "$(sha "$release/zigame-windows-x86_64.zip")  zigame-windows-x86_64.msi" "$at/temp/sums-msi.txt"
    rm "$release/zigame-windows-x86_64.msi" "$at/temp/sums-msi.txt"
    echo "somebody else's program" > "$release/zigame-windows-x86_64.zip"
    run "$installer"
    good "a zip that was swapped stops it" [ "$status" = 1 ]
    good "with the reason" says "::error::zigame-windows-x86_64.zip on v1.1.0 is not the file this run made: something replaced it since"
    good "and there is no installer" [ "$(assets)" = zigame-windows-x86_64.zip -a ! -e "$at/temp/sums-msi.txt" ]
done
scene "the installer, when this run made no zip"
ours
put zigame-windows-x86_64.zip
run "$installer"
good "an earlier run's zip is not taken for it" [ "$status" = 0 -a "$(assets)" = zigame-windows-x86_64.zip ]
good "and it says so" says "::warning::this run made no Windows zip: its job failed, so there is no MSI"
echo "$(sha "$release/zigame-windows-x86_64.zip")  zigame-windows-x86_64.zip" > "$at/temp/sums/sums-windows-x86_64.txt"
run "$installer" GH_FAILS="release download"
good "a zip that cannot be fetched is a failure, so running what failed again makes the installer" [ "$status" = 1 ]
run "$installer" TAG=v1.1.0-rc.1
good "a pre-release has none" [ "$status" = 0 ]
sums="$(grep -l 'uses: actions/download-artifact@' "$jobs"/msi.step* 2> /dev/null)"
check "the digests are those of the Windows job, and there may be none" grep -qxF '          pattern: sums-windows-x86_64' "${sums:-/dev/null}"

scene "the packages of a release"
# shellcheck disable=SC2016 # the stand-in's own arguments and environment
printf 'echo "packages.sh $*"\nexit "${REFUSED:-0}"\n' > "$at/checkout/tools/ci/packages.sh"
run "$packages"
good "each is checked" [ "$status" = 0 -a "$(cat "$log")" = "packages.sh restore" ]
run "$packages" REFUSED=1
good "one that is not what its hash says stops the build" [ "$status" = 1 ]
rm "$at/checkout/tools/ci/packages.sh"
run "$packages"
good "a tag from before that script lets the build fetch them, which checks them too" [ "$status" = 0 ]

# The runtime job's Mac files. A program of ours that is started where the certificate is leaves a trace.
built() {
    mkdir -p "$at/checkout/zig-out/bin" "$at/temp/downloads/zigame.app/Contents/MacOS"
    printf '#!/bin/sh\ntouch "%s"\n' "$at/started" > "$at/checkout/zig-out/bin/zigame"
    chmod +x "$at/checkout/zig-out/bin/zigame"
    cp "$at/checkout/zig-out/bin/zigame" "$at/temp/downloads/zigame.app/Contents/MacOS/zigame"
    run "Pack the Mac's unsigned runtime and app for the job that signs them"
    good "the runtime and the app are packed" [ "$status" = 0 ]
    # The other job is on another machine.
    mv "$at/temp" "$at/temp-of-the-runtime-job"
    mkdir "$at/temp"
    cp "$at/temp-of-the-runtime-job/unsigned-macos-aarch64.tar" "$at/temp/" 2> /dev/null
    put zigame-windows-x86_64.exe
    run "Unpack the unsigned runtime and app"
    good "and unpacked" [ "$status" = 0 ]
    good "as programs" [ -x "$at/temp/unsigned/zigame" -a -x "$at/temp/unsigned/zigame.app/Contents/MacOS/zigame" ]
    # What sign_release.sh does with them is its own test's: here it notes what it was given.
    cat > "$at/checkout/tools/mac/sign_release.sh" <<'SH'
#!/usr/bin/env bash
set -e
echo "$1 $(cd "$(dirname "$2")" && pwd)/$(basename "$2") app=$UNSIGNED_APP token=${GH_TOKEN-none}" > "$OUT_DIR.given"
[ -z "${APPLE_REFUSES:-}" ] || { echo "sign_release: notarization failed" >&2; exit 1; }
mkdir -p "$OUT_DIR"
for name in zigame-macos-aarch64 zigame-macos-aarch64.dmg zigame-macos-aarch64.app.tar.gz; do echo "signed $name" > "$OUT_DIR/$name"; done
SH
    chmod +x "$at/checkout/tools/mac/sign_release.sh"
}
# The pin job, on its own machine too: it has the entries that the others left.
pin() { # [NAME=value...]
    rm -rf "$at/checkout/pin"
    mkdir -p "$at/checkout/pin"
    cp "$at/temp/pin/"*.json "$at/checkout/pin/" 2> /dev/null
    entry windows-x86_64 zigame-windows-x86_64.exe "$release/zigame-windows-x86_64.exe"
    run "Assemble runtimes.json and attach it" PUBLISH=true "$@"
}
pinned() { jq -r "$1" "$release/runtimes.json" 2> /dev/null; }
sign="Sign and notarize the runtime, zigame.app and the .dmg"
attach="Attach the Mac's files to the release"

scene "a release with a certificate"
built
run "$sign" GH_TOKEN=
good "it signs the runtime, and the app that was made before" grep -qxF "v1.1.0 $at/temp/unsigned/zigame app=$at/temp/unsigned/zigame.app token=" "$at/temp/signed.given"
run "$attach" READY=true
good "the signed files are attached" [ "$(assets)" = "zigame-macos-aarch64 zigame-macos-aarch64.app.tar.gz zigame-macos-aarch64.dmg zigame-windows-x86_64.exe" ]
good "and the runtime is the signed one" grep -qx "signed zigame-macos-aarch64" "$release/zigame-macos-aarch64"
good "no program of ours ran in that job" [ ! -e "$at/started" ]
pin
good "runtimes.json is attached" [ "$status" = 0 ]
good "it names the signed runtime, by its size and digest" [ "$(pinned '.targets["macos-aarch64"] | "\(.url) \(.size) \(.sha256)"')" = \
    "https://github.com/o/r/releases/download/v1.1.0/zigame-macos-aarch64 $(wc -c < "$release/zigame-macos-aarch64" | tr -d ' ') $(sha "$release/zigame-macos-aarch64")" ]

scene "a release without one"
built
run "$attach" READY=false
good "the unsigned runtime is attached, and no .dmg" [ "$(assets)" = "zigame-macos-aarch64 zigame-windows-x86_64.exe" ]
good "it is the one that was built" cmp -s "$at/checkout/zig-out/bin/zigame" "$release/zigame-macos-aarch64"
pin
good "runtimes.json names it" [ "$(pinned '.targets["macos-aarch64"].sha256')" = "$(sha "$release/zigame-macos-aarch64")" ]

scene "a release whose notarization is refused"
built
run "$sign" APPLE_REFUSES=1
good "the job fails" [ "$status" != 0 ]
good "nothing of the Mac's is attached" [ "$(assets)" = "zigame-windows-x86_64.exe" ]
pin
good "runtimes.json comes without a Mac runtime" [ "$status" = 0 -a "$(pinned '.targets | keys | join(" ")')" = windows-x86_64 ]
good "and the run says so" says "::warning::no macos-aarch64 runtime in this release"

scene "an entry of a file that is not on the release"
put zigame-windows-x86_64.exe zigame.wasm
mkdir -p "$at/temp/pin" "$at/checkout/pin"
entry macos-aarch64 zigame-macos-aarch64 "$release/zigame.wasm"
entry web zigame.wasm "$release/zigame.wasm"
mv "$at/checkout/pin/"* "$at/temp/pin/"
echo "another module by now" > "$release/zigame.wasm"
pin
good "runtimes.json leaves it out, and one whose bytes changed" [ "$(pinned '[(.targets | keys[]), .web] | tostring')" = '["windows-x86_64",null]' ]
good "the run fails and names both" says "::error::v1.1.0 does not have zigame-macos-aarch64, zigame.wasm as this run made it"
good "with what to do" says "gh run rerun 77 --failed --repo o/r"
rm "$release/runtimes.json"
pin PUBLISH=false TAG=trial
good "a trial puts together what was built" [ "$(jq -r '.targets | keys | join(" ")' "$at/checkout/runtimes.json")" = "macos-aarch64 windows-x86_64" ]
good "and attaches nothing" [ "$status" = 0 -a ! -e "$release/runtimes.json" ]

# A Windows runner's RUNNER_TEMP has backslashes, and sha256sum marks a name that has one.
scene "the digests for the update list"
mkdir -p "$at/D:\\a\\_temp/editor"
echo "a runtime" > "$at/D:\\a\\_temp/zigame-windows-x86_64.exe"
echo "a zip" > "$at/D:\\a\\_temp/editor/zigame-windows-x86_64.zip"
run "Write down the SHA-256 of what is attached" RUNNER_TEMP="$at/D:\\a\\_temp"
good "each file by its bare name" [ "$(cat "$at/D:\\a\\_temp/sums/sums-windows-x86_64.txt" 2> /dev/null)" = \
    "$(sha "$at/D:\\a\\_temp/zigame-windows-x86_64.exe")  zigame-windows-x86_64.exe"$'\n'"$(sha "$at/D:\\a\\_temp/editor/zigame-windows-x86_64.zip")  zigame-windows-x86_64.zip" ]

echo "tools/ci/release_workflow_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
