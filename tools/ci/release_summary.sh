#!/usr/bin/env bash
# What a release holds, what it lacks and why, and what is left to do by hand: Markdown for the page
# of the run that made it (release.yml's `summary` job; docs/PACKAGING.md -> "The engine's release").
#
#   NEEDS=<toJSON(needs)> tools/ci/release_summary.sh <tag> >> "$GITHUB_STEP_SUMMARY"
#
# It reads the release as it is on GitHub now, and from NEEDS how each job ended. It changes
# nothing. $GH names another gh (tools/ci/release_summary_test.sh has a stand-in).
set -euo pipefail

[ $# = 1 ] || { echo "usage: NEEDS=<json> tools/ci/release_summary.sh <tag>" >&2; exit 2; }
tag="$1"
version="${tag#v}"
gh="${GH:-gh}"
here="$(cd "$(dirname "$0")" && pwd)"
repo="${GITHUB_REPOSITORY:?}"
: "${NEEDS:?}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

release="$("$gh" release view "$tag" --repo "$repo" --json assets,url)"
case "$("$here/release_flags.sh" "$tag")" in *--prerelease*) pre=1 ;; *) pre="" ;; esac
result() { jq -r --arg job "$1" '.[$job].result // ""' <<< "$NEEDS"; }
output() { jq -r --arg job "$1" --arg name "$2" '.[$job].outputs[$name] // ""' <<< "$NEEDS"; }
size() { jq -r --arg name "$1" '.assets[] | select(.name == $name) | .size' <<< "$release"; }
from_tag="$(output release from_tag)"
mac_signed="$(output mac signed)"
# The number of the artifact with the signed programs, or nothing.
if [ -n "$(output windows signed)" ]; then windows="signed"; else windows="not signed"; fi

# Why a file is not there, for one that is not.
why_not() { # <name>
    case "$1" in
        zigame-windows-x86_64.msi) if [ -n "$pre" ]; then echo "a pre-release has none"; return; fi ;;
        zigame-macos-aarch64.dmg | zigame-macos-aarch64.app.tar.gz)
            if [ "$from_tag" != true ]; then echo "**missing**: this run was not the tag's own, so it could not sign"; return; fi
            if [ "$mac_signed" = false ]; then echo "**missing**: the environment \`release\` holds no certificate to sign it with"; return; fi ;;
        zigame-update.json)
            if [ "$from_tag" != true ]; then echo "**missing**: this run was not the tag's own, so it could not sign"; return; fi
            if [ "$(result update)" = success ]; then echo "**missing**: the environment \`release\` holds no ZIGAME_UPDATE_KEY"; return; fi
            echo "**missing**: not signed, because a job before it failed or its own did"; return ;;
    esac
    echo "**missing**: the job that makes it failed"
}

row() { # <name> <what it is>
    local bytes
    bytes="$(size "$1")"
    if [ -n "$bytes" ]; then
        echo "| \`$1\` | $2 | $(awk -v bytes="$bytes" 'BEGIN { if (bytes < 1e5) printf "%.1f kB", bytes / 1e3; else printf "%.1f MB", bytes / 1e6 }') |"
    else
        echo "| \`$1\` | $2 | $(why_not "$1") |"
    fi
}

# Signed or not, this run's Windows files are on the release only once `windows-files` put them there. When it
# did not, what is there is an earlier run's, and nothing here says how that ended.
windows_row() { # <name> <what it is>
    if [ "$(result windows-files)" = success ]; then row "$1" "$2, $windows"
    elif [ -n "$(size "$1")" ]; then row "$1" "$2, **of an earlier run**: this one did not get to attach its own"
    else row "$1" "$2"; fi
}

echo "## zigame $tag"
echo
echo "What is on [the release]($(jq -r .url <<< "$release")) now:"
echo
echo "| File | What it is | |"
echo "| --- | --- | --- |"
row zigame-macos-aarch64.dmg "the Mac download, signed and notarized"
windows_row zigame-windows-x86_64.zip "the Windows download"
windows_row zigame-windows-x86_64.msi "the Windows installer"
row zigame-linux-x86_64.AppImage "the Linux download"
row zigame-linux-x86_64.tar.gz "the Linux download, a folder"
row zigame-macos-aarch64.app.tar.gz "the signed Mac app, for updates"
row zigame-update.json "the signed list that installed copies update from"
row runtimes.json "the pin of the files below"
if [ "$mac_signed" = true ]; then signed="signed and notarized"; else signed="not signed"; fi
row zigame-macos-aarch64 "the Mac runtime, $signed"
windows_row zigame-windows-x86_64.exe "the Windows runtime"
row zigame-linux-x86_64 "the Linux runtime"
row zigame.wasm "the browser module"
row libzigame-web.a "the engine archive for the browser"
echo

# What the list offers, read from the list itself.
listed=""
if [ -n "$(size zigame-update.json)" ]; then
    "$gh" release download "$tag" --repo "$repo" --pattern zigame-update.json --dir "$work" > /dev/null
    listed="$(jq -r '[.targets[].url | sub(".*/"; "")] | join(" ")' "$work/zigame-update.json")"
    echo "The update list names \`${listed// /\`, \`}\`."
    left_out=""
    for name in zigame-macos-aarch64.app.tar.gz zigame-windows-x86_64.zip zigame-windows-x86_64.msi zigame-linux-x86_64.AppImage zigame-linux-x86_64.tar.gz; do
        case " $listed " in *" $name "*) continue ;; esac
        if [ "$name" = zigame-windows-x86_64.msi ] && [ -n "$pre" ]; then continue; fi
        left_out="$left_out${left_out:+, }\`$name\`"
    done
    [ -z "$left_out" ] || echo "**It does not name $left_out**: those installs show that $version is out, with a link, and do not update themselves."
    echo
fi

echo "### Left to do"
echo
failed="$(jq -r '{web: "browser module", runtime: "runtime", mac: "sign the Mac'"'"'s files", "try-mac": "try the signed Mac download",
        windows: "sign the Windows programs", msi: "Windows installer", "windows-msi": "sign the Windows installer",
        "windows-files": "try the Windows files and attach them", pin: "runtimes.json", update: "zigame-update.json"} as $names
    | [to_entries[] | select(.value.result == "failure" or .value.result == "cancelled") | $names[.key] // .key] | join(", ")' <<< "$NEEDS")"
if [ -n "$failed" ]; then
    echo "- [ ] **These jobs failed: $failed.** Once the cause is gone, run them again, and with them what comes after: \`gh run rerun ${GITHUB_RUN_ID:-<run>} --failed --repo $repo\`"
fi
if [ "$from_tag" != true ]; then
    echo "- [ ] Let the tag's own run sign the Mac's and Windows' files and the update list, which this one could not: \`gh workflow run release.yml --repo $repo --ref $tag -f tag=$tag\`"
else
    if [ "$mac_signed" = false ]; then
        if [ -n "$listed" ]; then again=", attach what it leaves, and sign the update list again with the app in it"; else again=", and attach what it leaves"; fi
        echo "- [ ] Sign the Mac's files on a Mac, \`tools/mac/sign_release.sh $tag\`$again"
    fi
    if [ -z "$listed" ] && [ "$(result update)" = success ]; then
        echo "- [ ] Sign the update list, or no installed zigame updates to $version (docs/PACKAGING.md, \"Signing a release's list\")"
    fi
fi
echo "- [ ] Try the downloads"
if [ -n "$pre" ]; then
    channel=""
    if "$gh" release download channel-pre --repo "$repo" --pattern zigame-update.json --dir "$work/channel" > /dev/null 2>&1; then
        channel="$(jq -r '.version // ""' "$work/channel/zigame-update.json")"
    fi
    if [ "$channel" = "$version" ]; then
        echo "- [x] The pre-release channel names $version: who chose pre-releases is offered it from now on"
    else
        echo "- [ ] The pre-release channel names ${channel:-nothing}, not $version. Once the list is on the release: \`tools/release/channel_pre.sh $tag\`"
    fi
else
    echo "- [ ] Then make it the latest, which every \`releases/latest\` link and installed copy goes by: \`gh release edit $tag --repo $repo --latest\`"
    echo "- [ ] And point the pre-release channel at it: \`tools/release/channel_pre.sh $tag\`"
fi
echo "- [ ] Pin its runtimes in the source, by a pull request: \`zigame runtimes pin $tag --out src/package/runtimes/$version.json\`"
