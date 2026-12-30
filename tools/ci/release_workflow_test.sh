#!/usr/bin/env bash
# Tests for what release.yml signs and what it says about it (docs/PACKAGING.md -> "What signs a
# release"). First the workflow is read: which jobs see a secret, that they see it only for a version
# tag's own run and compile nothing, which actions they use, what runs after what. Then its steps run
# here as they are written, with GitHub and Apple's side played by stand-ins: from the runtime job's
# unsigned Mac files to a runtimes.json that names the signed ones. Windows' files have a test of their own
# (tools/ci/release_windows_test.sh).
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
is "the jobs in an environment" "mac update windows windows-msi" "$(jobs_with '^    environment:')"
is "the jobs that may ask GitHub for a token that says which run they are, which Azure takes" "windows windows-msi" "$(jobs_with 'id-token')"
none "no run has that for all its jobs" "$(sed '/^jobs:/,$d' "$workflow" | grep -vE '^ *#' | grep id-token)"
for job in mac update windows windows-msi; do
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
    "$(grep -lE '(bin|MacOS)/zigame|\$ZIGAME|\$BIN|x86_64\.exe runtimes|sign_rehearsal|defender\.ps1' "$jobs"/* | xargs -r grep -lE 'GH_TOKEN|github\.token' | sed 's|.*/||')"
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
            release.*' ${{ steps.tag.outputs.ref }}' | *' ${{ needs.release.outputs.ref }}' | mac.*' ${{ github.sha }}' | update.*' ${{ github.sha }}' | windows*' ${{ github.sha }}') ;;
            *) echo "${file##*/}: \"$ref\"" ;;
        esac
    done)"
    none "no script has text in it that a person or a job wrote: it comes as a variable" "$(for file in "$jobs"/*.step*; do
        awk '/^        run:/ { on = 1; print; next } on && /^        [^ ]/ { on = 0 } on' "$file"
    done | grep -oE '\$\{\{[^}]*\}\}' | sort -u | grep -vE '^\$\{\{ (matrix\.[a-z_]+|needs\.[a-z-]+\.result) \}\}$')"
}

none "each action is pinned by its commit" "$(grep -E '^ *(- )?uses:' "$workflow" | grep -vE 'uses: [a-z-]+/[a-z/-]+@[0-9a-f]{40} # v[0-9]+\.[0-9]+\.[0-9]+$')"
none "each action has one commit in all of it" "$(grep -oE 'uses: [^ ]+' "$workflow" | sort -u | sed 's/@.*//' | uniq -d)"
# GitHub starts no job of a workflow that names an action which the repository's settings do not allow. The command
# in the docs allows these two by their commits, so another one, or another version, is allowed there and by an
# admin before it is merged: until then neither a trial nor a release starts, for any platform.
is "the actions that are not GitHub's are those that the command in docs/PACKAGING.md allows, which an admin of the repository has to run before the merge" \
    "$(sed -n "s/^ *-f 'patterns_allowed\[\]=\(.*\)'.*/\1/p" docs/PACKAGING.md | sort)" \
    "$(cat "$workflow" .github/workflows/ci.yml .github/actions/*/action.yml | grep -oE 'uses: [^ ]+' | sed 's/uses: //' | grep -vE '^(actions/|github/|\./)' | sort -u)"
none "the jobs with a secret use GitHub's own three actions" \
    "$(cat "$jobs"/mac.* "$jobs"/update.* 2> /dev/null | grep -oE 'uses: [^@]+' | sort -u | grep -vxE 'uses: actions/(checkout|download-artifact|upload-artifact)')"
# Who may sign in to Azure has two more, Microsoft's own, and each of them once.
for job in windows windows-msi; do
    is "the actions of $job that are not GitHub's" "azure/artifact-signing-action azure/login" \
        "$(cat "$jobs/$job".step* 2> /dev/null | grep -oE 'uses: [^@]+' | sed 's/uses: //' | grep -vxE 'actions/(checkout|download-artifact|upload-artifact)' | sort | paste -sd' ' -)"
    is "what $job may do" "contents: read id-token: write" "$(awk '/^    permissions:/ { on = 1; next } on && /^    [^ ]/ { exit } on { gsub(/^ +/, ""); print }' "$jobs/$job.head" | paste -sd' ' -)"
    none "$job has no token that could change the release" "$(grep -hE 'GH_TOKEN|github\.token' "$jobs/$job".*)"
    none "$job starts no program of ours" "$(grep -hE '^ +(run: |  ).*(\.(exe|msi)([^.a-z]|$)|zigame (new|build|run|runtimes))' "$jobs/$job".step* | grep -v '^        run: \./tools/windows/check_installer\.ps1 ')"
    # The app has a role on the certificate profile alone. Whether Azure shows it the subscription then, nobody
    # says, and a sign-in that names one, or that expects one, stops without it.
    login="$(step "$job" "Sign in to Azure")"
    check "$job signs in where Azure shows its app no subscription" grep -qxF "          allow-no-subscriptions: true" "${login:-/dev/null}"
    none "and names none" "$(grep -i 'subscription-id' "${login:-/dev/null}")"
    signing="$(step "$job" "Have Artifact Signing sign them")"
    check "what signs in $job reads no cache: others can write one" grep -qxF "          cache-dependencies: false" "${signing:-/dev/null}"
    check "the signatures of $job outlive their certificates, which live three days" grep -qxF "          timestamp-rfc3161: http://timestamp.acs.microsoft.com" "${signing:-/dev/null}"
    for name in "Sign in to Azure" "Have Artifact Signing sign them" "Look at every signature"; do
        file="$(step "$job" "$name")"
        check "$job: \"$name\" is left out only when the repository has no variables" grep -qxF "        if: steps.ready.outputs.ready == 'true'" "${file:-/dev/null}"
    done
done
# All that a signing job is, in order: whatever is in it can sign in the publisher's name. For a step its name,
# or its action, and then each of its keys but the comments, the scripts' surroundings and the action's inputs. Who
# adds a step, or lets one run otherwise, changes this list too, and says why.
shape() { # <job>
    local file
    awk '/^    [a-z-]+:/ { sub(/:.*/, ""); sub(/^ +/, ""); printf "%s%s", (n++ ? " " : "the job: "), $0 } END { print "" }' "$jobs/$1.head"
    for file in "$jobs/$1".step*; do
        awk '
            { line = $0; sub(/^      - /, "        ", line) }
            line ~ /^        [a-z-]+:/ { sub(/^ +/, "", line); sub(/@[0-9a-f]+ # v.*/, "", line); if (line !~ /^(id|shell|env|with):/) text = text (text == "" ? "" : " | ") line; next }
            line ~ /^          (artifact-ids|name|path): / { sub(/^ +/, "", line); text = text ", " line; next }
            text ~ /run: \|/ { sub(/^ +/, "", line); text = text " " line }
            END { print text }' "$file"
    done
}
# shellcheck disable=SC2016 # GitHub's braces
{
    signing_steps='name: Look which files to sign, and whether this repository can | run: bash tools/ci/release_windows.sh ready "$RUNNER_TEMP/windows"
name: Sign in to Azure | if: steps.ready.outputs.ready == '"'true'"' | uses: azure/login
name: Have Artifact Signing sign them | if: steps.ready.outputs.ready == '"'true'"' | uses: azure/artifact-signing-action
name: Sign out of Azure | if: always() && steps.ready.outputs.ready == '"'true'"' | run: az logout || true
name: Look at every signature | if: steps.ready.outputs.ready == '"'true'"' | run: ./tools/windows/check_signed.ps1 -Folder "$env:RUNNER_TEMP/windows" -Publisher $env:PUBLISHER
name: Hand the signed THESE over | if: steps.ready.outputs.ready == '"'true'"' | uses: actions/upload-artifact, name: signed-THESE, path: ${{ runner.temp }}/windows'
    keys="the job: name needs if runs-on environment timeout-minutes permissions outputs steps"
    is "all that the job which signs the programs does" "$keys
uses: actions/checkout
uses: actions/download-artifact, artifact-ids: \${{ needs.runtime.outputs.unsigned_windows }}, path: \${{ runner.temp }}/windows
${signing_steps//THESE/windows-x86_64}" "$(shape windows)"
    is "all that the job which signs the installer does" "$keys
uses: actions/checkout
uses: actions/download-artifact, artifact-ids: \${{ needs.msi.outputs.unsigned }}, path: \${{ runner.temp }}/msi
uses: actions/download-artifact, artifact-ids: \${{ needs.windows.outputs.signed }}, path: \${{ runner.temp }}/signed
name: Take the installer, which has to have come alone | run: bash tools/ci/release_windows.sh installer \"\$RUNNER_TEMP/msi\" \"\$RUNNER_TEMP/windows\"
name: Look into the installer, which has to hold the signed programs | run: ./tools/windows/check_installer.ps1 -Installer \"\$env:RUNNER_TEMP/windows/zigame-windows-x86_64.msi\" -Folder \"\$env:RUNNER_TEMP/signed/zigame\"
${signing_steps//THESE/msi}" "$(shape windows-msi)"
}
# One list of steps, written twice: the installer is made from the signed programs, so it is signed after them.
steps_of() { for file in "$jobs/$1".step*; do cat "$file"; done | sed '/^      - name: Look which files to sign/,$!d' | sed "s/$2/THESE/"; }
check "the installer is signed as the programs are" [ -n "$(steps_of windows windows-x86_64)" -a "$(steps_of windows windows-x86_64)" = "$(steps_of windows-msi msi)" ]

for job in mac update windows windows-msi; do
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

for job in windows:windows-x86_64 windows-msi:msi; do
    check "the files of ${job%%:*} are signed, looked at, and only then handed on" order "${job%%:*}" "Look which files to sign, and whether this repository can" "Sign in to Azure" \
        "Have Artifact Signing sign them" "Sign out of Azure" "Look at every signature" "Hand the signed ${job#*:} over"
done
check "Windows' files are zipped, looked at in the zip, tried, and only then attached" order windows-files "Look into the installer, which has to hold these programs" "Make the zip again around the signed program" \
    "Look at every signature, in the zip too" "Have Microsoft Defender look at the Windows files" "Attach the Windows files to the release"

needs() { # <job> <other...>
    local job="$1" other
    shift
    for other in "$@"; do grep -qxF -- "$other" <<< "$(field "$job" needs | tr -d "[]," | tr " " "\n")" || return 1; done
}
check "the Mac's files are signed after they are built" needs mac release runtime
check "Windows' programs are signed after they are built" needs windows release runtime
check "the installer is made of the signed programs" needs msi runtime windows
check "and signed after that" needs windows-msi windows msi
check "Windows' files are attached after all of it" needs windows-files runtime windows msi windows-msi
check "runtimes.json is put together after the Mac's and Windows' files are signed" needs pin runtime web mac windows-files
check "the update list comes after everything that makes a file" needs update web runtime windows msi windows-msi windows-files mac try-mac pin
condition="$(field update if)"
# One that failed now can have left the files of an earlier attempt on the release, and their digests
# in this run: what Defender or Apple's notary refused today would be offered to every installed copy.
# And a release with its list is finished: what failed, the browser module too, could not be made again.
for job in web runtime windows msi windows-files mac pin; do
    check "no list when the job $job failed" grep -qF "&& needs.$job.result == 'success'" <<< "$condition"
done
# It ran, or there is none to try. A try that was cancelled, or ran out of time, says neither.
check "no list of a Mac download that was not seen to run" \
    grep -qF "&& contains(fromJSON('[\"success\", \"skipped\"]'), needs.try-mac.result)" <<< "$condition"
# A pre-release has no installer, and a release without the repository's variables none that is signed.
check "no list of an installer that should have been signed" \
    grep -qF "&& contains(fromJSON('[\"success\", \"skipped\"]'), needs.windows-msi.result)" <<< "$condition"
check "the summary comes last" needs summary web runtime windows mac try-mac msi windows-msi windows-files pin update
# A failed signing is no reason to publish them unsigned, and neither is one that was called off.
for job in msi windows-files; do
    check "$job goes on with signed files or, when nothing can sign, with unsigned ones" \
        grep -qF "&& contains(fromJSON('[\"success\", \"skipped\"]'), needs.windows.result)" <<< "$(field "$job" if)"
    check "$job takes the signed ones when there are any" grep -qxF "          artifact-ids: \${{ needs.windows.outputs.signed || needs.runtime.outputs.unsigned_windows }}" \
        "$(grep -l 'uses: actions/download-artifact@' "$jobs/$job".step* | head -1)"
done
# wixl is a package of its own on Ubuntu, and without it there is no installer.
check "msi installs what makes the installer and what reads it back" grep -qE "apt-get install .* msitools wixl$" "$(step msi "Make the MSI from the Windows files and check it")"
# shellcheck disable=SC2016
is "which installer goes with them" "\${{ needs.windows.outputs.signed != '' && needs.windows-msi.outputs.signed || needs.windows.outputs.signed == '' && needs.msi.outputs.unsigned || '' }}" \
    "$(sed -n 's/^      INSTALLER: //p' "$jobs/windows-files.head")"
# Another job of the run can put other files under an artifact's name, and none under its number. So every
# download of the workflow goes by the numbers that the jobs which made the files give as their outputs: a new one
# that goes by a name, a pattern or nothing fails here. Asked for an empty number the action fetches every
# artifact of the run, so whoever fetches one asks first that there is one.
numbers() { # <job> <text>: the outputs that it names, those behind the job's own `env` too, as job.output
    local text="$2" name
    for name in $(grep -oE 'env\.[A-Z_]+' <<< "$text" | sort -u); do
        text="$text $(sed -n "s/^      ${name#env.}: //p" "$jobs/$1.head")"
    done
    grep -oE 'needs\.[a-z_-]+\.outputs\.[a-z_]+' <<< "$text" | sed 's/^needs\.//; s/\.outputs\./ /' | sort -u
}
given=""
# shellcheck disable=SC2016
for file in $(grep -lE 'uses: actions/download-artifact@' "$jobs"/*.step*); do
    job="$(basename "${file%.step*}")"
    asked="$(sed -n 's/^          artifact-ids: //p' "$file")"
    keys="$(sed -n '/^        with:/,$p' "$file" | sed -n 's/^          \([a-z-]*\): .*/\1/p' | sort | paste -sd' ' -)"
    condition="$(sed -n 's/^        if: //p' "$file") $(field "$job" if)"
    what="$job fetches ${asked:-its files without a number}"
    case "$asked" in
        # More than one, with commas between them. A job that failed leaves its place empty, and with no number at all
        # the action stops, so whoever can do without them asks first, and whoever cannot waits for those jobs.
        '${{ env.PINS }}') is "$what" "artifact-ids path" "$keys"
            check "$what: when there is any" grep -qF "env.PINS != '$(sed -n 's/^      PINS: //p' "$jobs/$job.head" | sed 's/\${{[^}]*}}//g')'" <<< "$condition" ;;
        '${{ env.SUMS }}') is "$what" "artifact-ids merge-multiple path" "$keys"
            for other in $(numbers "$job" "$asked" | cut -d' ' -f1); do
                check "$what: after $other gave them" grep -qF "needs.$other.result == 'success'" <<< "$condition"
            done ;;
        *) is "$what" "artifact-ids path" "$keys"
            # The last of `a || b` is the one that is there in any case.
            wanted="${asked##*|| }"; wanted="${wanted#\$\{\{ }"; wanted="${wanted% \}\}}"
            check "$what: only when there is one" grep -qF "${wanted:-nothing} != ''" <<< "$condition" ;;
    esac
    check "$what: from an output" [ -n "$(numbers "$job" "$asked")" ]
    while read -r other output; do
        [ -n "$other" ] || continue
        check "$what: after $other" needs "$job" "$other"
        given="$given$other $output"$'\n'
    done <<< "$(numbers "$job" "$asked")"
done
none "nothing is fetched past that action" "$(cat "$jobs"/*.step* | grep -E 'gh run download|/artifacts')"
is "how many downloads there are" "$(cat "$jobs"/* | grep -c 'uses: actions/download-artifact@')" "$(cat "$jobs"/*.step* | grep -cE '^          artifact-ids: ')"
# What each number is of: an artifact that this job has just made, and that has something in it.
is "the numbers that are handed on" "mac pin, mac sums, msi unsigned, runtime pin_linux, runtime pin_mac, runtime sums_linux, runtime unsigned_mac, runtime unsigned_windows, web pin, windows signed, windows-files pin, windows-files sums, windows-msi signed" \
    "$(LC_ALL=C sort -u <<< "$given" | sed '/^$/d' | paste -sd, - | sed 's/,/, /g')"
while read -r job output; do
    [ -n "$job" ] || continue
    from="$(sed -n "s/^      $output: \${{ .*steps\.\([a-z_]*\)\.outputs\.artifact-id.* }}$/\1/p" "$jobs/$job.head")"
    file="$(grep -lxF "        id: ${from:-none}" "$jobs/$job".step*)"
    check "$job gives $output, the number of an artifact" grep -qE 'uses: actions/upload-artifact@' "${file:-/dev/null}"
    check "$job makes no empty one for $output" grep -qxF "          if-no-files-found: error" "${file:-/dev/null}"
done <<< "$(sort -u <<< "$given")"
# Of two platforms that fill one output, the last wins.
for name in linux:linux-x86_64 mac:macos-aarch64; do
    is "runtime gives the pin of ${name#*:} apart" "\${{ matrix.target == '${name#*:}' && steps.pin.outputs.artifact-id || '' }}" "$(sed -n "s/^      pin_${name%%:*}: //p" "$jobs/runtime.head")"
done
is "whose entries runtimes.json is made of" "mac pin, runtime pin_linux, runtime pin_mac, web pin, windows-files pin" "$(numbers pin env.PINS | paste -sd, - | sed 's/,/, /g')"
is "whose digests the update list goes by" "mac sums, runtime sums_linux, windows-files sums" "$(numbers update env.SUMS | paste -sd, - | sed 's/,/, /g')"
check "that every entry came is seen before runtimes.json is made" order pin "See that every entry came, each for its own platform" "Assemble runtimes.json and attach it"

# What came with the installer would lie among the programs that are signed or attached, over the one of its name. So
# it comes into a folder of its own, and the installer is taken out of it before anything looks at the files.
for job in windows-msi windows-files rehearsal-windows; do
    fetch="$(grep -lE '^          artifact-ids: \$\{\{ (env\.INSTALLER|needs\.msi\.outputs\.unsigned) \}\}' "$jobs/$job".step*)"
    take="$(step "$job" "Take the installer, which has to have come alone")"
    check "$job fetches the installer into a folder of its own" grep -qxF '          path: ${{ runner.temp }}/msi' "${fetch:-/dev/null}"
    check "$job takes it, and nothing else, out of that" grep -qxF '        run: bash tools/ci/release_windows.sh installer "$RUNNER_TEMP/msi" "$RUNNER_TEMP/windows"' "${take:-/dev/null}"
    is "$job takes it whenever it fetched it" "$(sed -n 's/^        if: //p' "${fetch:-/dev/null}")" "$(sed -n 's/^        if: //p' "${take:-/dev/null}")"
    none "$job looks for it there only" "$(grep -hF '/msi' "$jobs/$job".step* | grep -vxF -e '          path: ${{ runner.temp }}/msi' -e '        run: bash tools/ci/release_windows.sh installer "$RUNNER_TEMP/msi" "$RUNNER_TEMP/windows"')"
done
check "windows-files takes it before it is looked into" order windows-files "Take the installer, which has to have come alone" "Look into the installer, which has to hold these programs"
none "no job unpacks two artifacts into one folder" "$(for job in $(jobs_with 'actions/download-artifact@'); do
    cat $(grep -l 'uses: actions/download-artifact@' "$jobs/$job".step*) | sed -n "s/^          path: /$job: /p" | sort | uniq -d
done)"
# Its job works with tools from elsewhere, and has nothing to write.
is "what msi may do" "contents: read" "$(awk '/^    permissions:/ { on = 1; next } on && /^    [^ ]/ { exit } on { gsub(/^ +/, ""); print }' "$jobs/msi.head" | paste -sd' ' -)"
none "msi has no token" "$(grep -hE 'GH_TOKEN|github\.token' "$jobs/msi".*)"
check "msi leaves none in its checkout" grep -qxF '          persist-credentials: false' "$(grep -l 'actions/checkout@' "$jobs/msi".step*)"

# The job that attaches them signs nothing, and trusts nobody: whatever the ones before it said, signed files are
# looked at here, and an installer always. SIGNED goes by the programs: a pre-release is signed and has no installer.
# shellcheck disable=SC2016
is "when Windows' files are signed ones" "\${{ needs.windows.outputs.signed != '' }}" "$(sed -n 's/^      SIGNED: //p' "$jobs/windows-files.head")"
condition_of() { sed -n 's/^        if: //p' "$(step windows-files "$1")" 2> /dev/null; } # <step's name>
is "when the zip is made again" "env.SIGNED == 'true'" "$(condition_of "Make the zip again around the signed program")"
is "when the signatures are looked at before they are attached" "env.SIGNED == 'true'" "$(condition_of "Look at every signature, in the zip too")"
is "when the installer is looked into before it is attached" "env.INSTALLER != ''" "$(condition_of "Look into the installer, which has to hold these programs")"
is "when they are attached" "" "$(condition_of "Attach the Windows files to the release")"
none "nothing that fails there is passed over" "$(cat "$jobs"/windows-files.* | grep -E 'continue-on-error|\|\| true|(always|failure)\(\)')"
for look in "check_signed.ps1 -Folder \"\$env:RUNNER_TEMP/windows\" -Publisher \$env:PUBLISHER" \
    "check_installer.ps1 -Installer \"\$env:RUNNER_TEMP/windows/zigame-windows-x86_64.msi\" -Folder \"\$env:RUNNER_TEMP/windows/zigame\""; do
    is "how often windows-files runs ${look%% *}" 1 "$(cat "$jobs"/windows-files.step* | grep -cxF "        run: ./tools/windows/$look")"
done

# `always()` and `!cancelled()` also run a job after the first one refused the tag.
for job in $(jobs_with 'gh release (upload|create|delete)|release_mac\.sh|release_windows\.sh attach|release_list\.sh|channel_pre\.sh'); do
    condition="$(field "$job" if)"
    case "$condition" in *'always()'* | *'cancelled()'* | *'failure()'*)
        check "$job writes nothing to a release that was refused" grep -qF "needs.release.result == 'success'" <<< "$condition" ;;
    esac
done
# With `always()` a trial that a newer push cancelled went on for 40 minutes, and the new one waited for it.
for job in runtime pin; do
    check "$job ends with a run that is cancelled" grep -qF '!cancelled()' <<< "$(field "$job" if)"
done
# shellcheck disable=SC2016
check "the runtime job leaves Windows' files to the job that attaches them, and the Mac's runtime to the one that signs it, when there is one" \
    grep -qxF "      ANOTHER_JOB_ATTACHES: \${{ matrix.target == 'windows-x86_64' || matrix.target == 'macos-aarch64' && needs.release.outputs.from_tag == 'true' }}" "$jobs/runtime.head"
is "how many steps of the runtime job ask that" 3 "$(grep -lE "^        if: .*env\.ANOTHER_JOB_ATTACHES != 'true'" "$jobs"/runtime.step* | wc -l | tr -d ' ')"
none "the runtime job attaches nothing else but Linux's" "$(grep -lE 'gh release upload' "$jobs"/runtime.step* | xargs -r grep -LE "^        if: .*(env\.ANOTHER_JOB_ATTACHES != 'true'|matrix\.target == 'linux-x86_64')" | sed 's|.*/||')"
is "when the signing keychain is rehearsed" "needs.release.outputs.publish != 'true' && vars.MAC_CHECKS == 'on'" "$(field rehearsal if)"
check "signing Windows' files is rehearsed in every trial" grep -qF "&& needs.release.outputs.publish != 'true'" <<< "$(field rehearsal-windows if)"
check "with the installer of that trial" needs rehearsal-windows runtime msi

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
defender="$(step windows-files "Have Microsoft Defender look at the Windows files")"
none "Defender looks whatever they are, signed or not, a trial's or a release's" "$(grep -E '^        if:' "${defender:-/dev/null}")"
check "Defender looks before the first upload" [ -n "$defender" -a "$defender" \< "$(grep -lE 'release_windows\.sh attach|actions/upload-artifact' "$jobs"/windows-files.step* | head -1)" ]
# shellcheck disable=SC2016
is "what is done when nobody says otherwise, as when a tag is pushed" "DEFENDER: \${{ github.event.inputs.defender || 'check' }}" "$(sed -n 's/^          DEFENDER: /DEFENDER: /p' "${defender:-/dev/null}")"
is "a trial runs for a change to" '[".github/workflows/release.yml", "tools/ci/defender.ps1", "tools/ci/release_windows.sh", "tools/mac/*.sh", "tools/release/*msi*", "tools/release/zigame.wxs", "tools/windows/*"]' "$(sed -n 's/^    paths: //p' "$workflow")"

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
# The Mac's signing failed there and Windows' did not: those are signed, or a run of the tag's can sign them.
for name in zigame-windows-x86_64.exe zigame-windows-x86_64.zip zigame-windows-x86_64.msi; do
    scene "a run from a branch over $name"
    put "$name" runtimes.json
    run "$make_release" FROM_TAG=false SIGNS_WINDOWS=true
    good "is stopped where the repository can sign it" [ "$status" = 1 ]
    good "and told which run signs it" says "::error::v1.1.0 already has Windows downloads, and only the tag's own run can sign them: gh workflow run release.yml --repo o/r --ref v1.1.0 -f tag=v1.1.0"
    good "nothing changed" [ "$(assets)" = "runtimes.json $name" ]
    run "$make_release" FROM_TAG=false SIGNS_WINDOWS=false
    good "goes on where nothing can" [ "$status" = 0 ]
    put runtimes.json
    run "$make_release" FROM_TAG=true SIGNS_WINDOWS=true
    good "the tag's own run goes on" [ "$status" = 0 ]
done
# shellcheck disable=SC2016
is "where the repository can sign them" '${{ vars.WINDOWS_SIGNING_PUBLISHER != '"''"' }}' "$(sed -n 's/^          SIGNS_WINDOWS: //p' "$(step release "$make_release")")"

# `gh run rerun <run> --failed` leaves out the first job, which stops a run for a finished release. So an older
# run's jobs would replace files under the signed list, and every step that attaches one asks for itself.
# shellcheck disable=SC2016 # the stand-ins' own $1 and $3
ours() { # what a run's jobs hand to these steps: all of it, on this machine
    local name
    mkdir -p "$at/temp/editor" "$at/temp/windows/zigame" "$at/checkout/pin" "$at/checkout/tools/release"
    for name in zigame-windows-x86_64.exe editor/zigame-windows-x86_64.zip windows/zigame-windows-x86_64.zip zigame.wasm libzigame-web.a; do echo "${name##*/} of this run" > "$at/temp/$name"; done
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
is "how many steps outside the first job attach something, beside the scripts for the Mac and Windows" 4 "${#uploads[@]}"
for name in "${uploads[@]}"; do
    scene "\"$name\""
    ours
    put zigame-windows-x86_64.exe zigame-windows-x86_64.zip zigame-windows-x86_64.msi zigame.wasm libzigame-web.a runtimes.json zigame-update.json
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

# The installer, from the files of this run and from no others: signed, they come without a zip.
installer="Make the MSI from the Windows files and check it"
scene "the installer of unsigned files"
ours
run "$installer" PUBLISH=true
good "it is made from the zip that the runtime job made" [ "$status" = 0 -a "$(cat "$at/temp/msi/zigame-windows-x86_64.msi" 2> /dev/null)" = "zigame-windows-x86_64.zip of this run" ]
good "and handed on" grep -qx "made=true" "$at/output"
good "nothing is attached here" [ ! -e "$release" ]
if command -v zip > /dev/null && command -v unzip > /dev/null; then
    scene "the installer of signed files"
    ours
    rm "$at/temp/windows/zigame-windows-x86_64.zip"
    echo "a signed program" > "$at/temp/windows/zigame/zigame.exe"
    run "$installer" PUBLISH=true
    good "the signed program is in it" [ "$status" = 0 -a "$(unzip -p "$at/temp/msi/zigame-windows-x86_64.msi" zigame/zigame.exe 2> /dev/null)" = "a signed program" ]
fi
scene "the installer of a pre-release"
ours
run "$installer" TAG=v1.1.0-rc.1 PUBLISH=true
good "there is none" [ "$status" = 0 -a ! -s "$at/output" -a ! -e "$at/temp/msi" ]
good "and it says why" says "::notice::v1.1.0-rc.1 is a pre-release"
scene "the installer of a trial"
ours
sed -i.bak 's/^pub const engine = .*/pub const engine = "1.2.0-rc.3";/' "$at/checkout/src/version.zig"
printf '#!/bin/sh\necho "$2" > "%s"\nmkdir -p "$3" && cp "$1" "$3/zigame-windows-x86_64.msi"\n' "$at/version" > "$at/checkout/tools/release/make_msi.sh"
run "$installer" TAG=trial PUBLISH=false
good "one is made, under the numbers of its version" [ "$status" = 0 -a "$(cat "$at/version" 2> /dev/null)" = 1.2.0 ]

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
three='[{"target":"windows-x86_64"},{"target":"linux-x86_64"},{"target":"macos-aarch64"}]' # what a release builds
# The pin job, on its own machine too: it has the entries that the others left.
pin() { # [NAME=value...]
    rm -rf "$at/checkout/pin"
    mkdir -p "$at/checkout/pin"
    cp "$at/temp/pin/"*.json "$at/checkout/pin/" 2> /dev/null
    entry windows-x86_64 zigame-windows-x86_64.exe "$release/zigame-windows-x86_64.exe"
    run "Assemble runtimes.json and attach it" PUBLISH=true PLATFORMS="$three" "$@"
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
rm "$at/temp/pin/macos-aarch64.json"
pin PUBLISH=false TAG=trial PLATFORMS='[{"target":"windows-x86_64"},{"target":"linux-x86_64"}]'
good "one that built nothing for the Mac says nothing of it" [ "$status" = 0 -a "$(grep -c "no macos-aarch64 runtime" "$log")" = 0 ]

# The browser module and the engine archive come under one number.
came="See that every entry came, each for its own platform"
entries() { # <entry...>: as the action unpacks several, each into a folder of its artifact's name
    rm -rf "${at:?}/checkout/pin"
    mkdir -p "$at/checkout/pin"
    local one into
    for one in "$@"; do
        entry "$one" "zigame-$one" "$release/zigame.wasm"
        case "$one" in web_archive) into="pin-web" ;; *) into="pin-$one" ;; esac
        mkdir -p "$at/checkout/pin/$into"
        mv "$at/checkout/pin/$one.json" "$at/checkout/pin/$into/"
    done
}
scene "the entries of three jobs"
put zigame.wasm
entries web web_archive linux-x86_64 macos-aarch64
run "$came" PINS=11,22,33,,
good "each for its own platform, and the browser module's two" [ "$status" = 0 ]
run "$came" PINS=11,22,33,,44
good "one that did not come stops it" [ "$status" = 1 ]
good "and it says so" says "::error::4 jobs of this run gave a pin entry, and 3 came"
run "Assemble runtimes.json and attach it" PUBLISH=false TAG=trial PLATFORMS="$three"
good "runtimes.json is made of them all" [ "$(jq -r '[(.targets | keys[]), .web != null, .web_archive != null] | join(" ")' "$at/checkout/runtimes.json")" = "linux-x86_64 macos-aarch64 true true" ]
cat "$at/checkout/pin/pin-macos-aarch64/macos-aarch64.json" >> "$at/checkout/pin/pin-web/web.json"
run "$came" PINS=11,22,33,,
good "one with another job's entry in its file stops it" [ "$status" = 1 ]
good "and is named" says "::error::pin/pin-web/web.json pins what another job made"
entries web web_archive linux-x86_64
mv "$at/checkout/pin/pin-linux-x86_64/linux-x86_64.json" "$at/checkout/pin/pin-web/"
run "$came" PINS=11,22,,,
good "and so does a file of another platform" [ "$status" = 1 ]
entries web linux-x86_64
sed 's/"web"/"macos-aarch64"/' "$at/checkout/pin/pin-web/web.json" > "$at/web" && mv "$at/web" "$at/checkout/pin/pin-web/web.json"
run "$came" PINS=11,22,,,
good "and a file with only another's entry" [ "$status" = 1 ]
entries linux-x86_64
mv "$at/checkout/pin/pin-linux-x86_64/linux-x86_64.json" "$at/checkout/pin/"
rmdir "$at/checkout/pin/pin-linux-x86_64"
run "$came" PINS=,22,,,
good "a single one comes without a folder" [ "$status" = 0 ]
rm -r "${at:?}/checkout/pin"
run "$came" PINS=,,,,
good "none is what a run without a single platform has" [ "$status" = 0 ]

# A Windows runner's RUNNER_TEMP has backslashes, and sha256sum marks a name that has one.
scene "the digests for the update list"
mkdir -p "$at/D:\\a\\_temp/editor"
echo "a runtime" > "$at/D:\\a\\_temp/zigame-windows-x86_64.exe"
echo "a download" > "$at/D:\\a\\_temp/editor/zigame-linux-x86_64.tar.gz"
run "Write down the SHA-256 of what is attached" RUNNER_TEMP="$at/D:\\a\\_temp"
good "each file by its bare name" [ "$(cat "$at/D:\\a\\_temp/sums/sums-windows-x86_64.txt" 2> /dev/null)" = \
    "$(sha "$at/D:\\a\\_temp/zigame-windows-x86_64.exe")  zigame-windows-x86_64.exe"$'\n'"$(sha "$at/D:\\a\\_temp/editor/zigame-linux-x86_64.tar.gz")  zigame-linux-x86_64.tar.gz" ]

echo "tools/ci/release_workflow_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
