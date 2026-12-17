#!/usr/bin/env bash
# Tests for the Windows jobs' "Real-time scanning off" step in .github/workflows/ci.yml. Turning
# Defender's scanning off only makes a job faster, so the step never fails it: it switches the
# scanning off only when it is on, and anything that goes wrong (the service not running, the
# change refused, no Defender at all) is a warning. Each step runs as GitHub runs it, under pwsh,
# with Defender's commands played by stand-ins. It needs pwsh (GitHub's Ubuntu runners have it)
# and never runs on Windows, where the real commands are a typo away.
#
#   bash tools/ci/defender_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

pwsh="${PWSH:-$(command -v pwsh || true)}"
if [ -z "$pwsh" ]; then
    echo "tools/ci/defender_test.sh: skipped, no pwsh on PATH (set PWSH to one)"
    exit 0
fi
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*)
    echo "tools/ci/defender_test.sh: skipped on Windows, which has the real Defender"
    exit 0
    ;;
esac

scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
passed=0
failed=0
ok() { passed=$((passed + 1)); }
fail() { # <name> [output file]
    echo "FAIL $1"
    [ -n "${2:-}" ] && sed 's/^/  | /' "$2" | tail -12
    failed=$((failed + 1))
}

# Every step named "Real-time scanning off": its run block, one file each.
awk -v dir="$scratch" '
    block && $0 !~ /^[[:space:]]*$/ { match($0, /^ */); if (RLENGTH <= indent) block = 0 }
    block { print > (dir "/step" n ".ps1"); next }
    /- name: Real-time scanning off/ { step = 1; n++; next }
    step && /^ *run: *\|/ { match($0, /^ */); indent = RLENGTH; block = 1; step = 0; next }
    step && /^ *run: / { sub(/^ *run: */, ""); print > (dir "/step" n ".ps1"); step = 0; next }
' .github/workflows/ci.yml
steps=("$scratch"/step*.ps1)
calls="$(grep -c "Set-MpPreference" .github/workflows/*.yml | awk -F: '{ s += $2 } END { print s + 0 }')"
in_steps="$(cat "${steps[@]}" 2>/dev/null | grep -c "Set-MpPreference")"
if [ -f "${steps[0]}" ] && [ "$calls" = "$in_steps" ]; then ok; else
    fail "every workflow line that changes Defender is in a step named \"Real-time scanning off\" ($in_steps of $calls)"
fi

# play <step> <name> <stand-ins>: the step as GitHub runs a pwsh step (stop on any error, exit with
# the last program's code), after the stand-ins; sets $code and $out.
play() {
    out="$scratch/out-$2"
    {
        echo "\$ErrorActionPreference = 'stop'"
        echo "\$PSStyle.OutputRendering = 'PlainText'"
        echo "$3"
        cat "$1"
        echo
        echo "if ((Test-Path -LiteralPath variable:\\LASTEXITCODE)) { exit \$LASTEXITCODE }"
    } > "$scratch/$2.ps1"
    "$pwsh" -NoProfile -NonInteractive -Command ". '$scratch/$2.ps1'" > "$out" 2>&1
    code=$?
}

not_running="throw 'Operation failed with the following error: 0x800106ba. Operation: Set-MpPreference. Target: DisableRealtimeMonitoring.'"
records="function Set-MpPreference { param([bool]\$DisableRealtimeMonitoring) \"set DisableRealtimeMonitoring=\$DisableRealtimeMonitoring\" }"
for step in "${steps[@]}"; do
    name="$(basename "$step" .ps1)"

    play "$step" "$name-not-running" "function Get-MpComputerStatus { $not_running }
function Set-MpPreference { $not_running }"
    if [ "$code" = 0 ] && grep -q "^::warning::.*0x800106ba" "$out"; then ok; else
        fail "$name: a runner whose Defender is not running goes on, with a warning that says why" "$out"
    fi

    play "$step" "$name-on" "function Get-MpComputerStatus { [pscustomobject]@{ RealTimeProtectionEnabled = \$true } }
$records"
    if [ "$code" = 0 ] && grep -qx "set DisableRealtimeMonitoring=True" "$out" && ! grep -q "::warning::" "$out"; then ok; else
        fail "$name: scanning that is on is switched off" "$out"
    fi

    play "$step" "$name-off" "function Get-MpComputerStatus { [pscustomobject]@{ RealTimeProtectionEnabled = \$false } }
$records"
    if [ "$code" = 0 ] && ! grep -q "^set " "$out" && ! grep -q "::warning::" "$out"; then ok; else
        fail "$name: scanning that is already off is left alone" "$out"
    fi

    play "$step" "$name-refused" "function Get-MpComputerStatus { [pscustomobject]@{ RealTimeProtectionEnabled = \$true } }
function Set-MpPreference { throw 'Access is denied.' }"
    if [ "$code" = 0 ] && grep -q "^::warning::.*Access is denied" "$out"; then ok; else
        fail "$name: a change Defender refuses is a warning, not a failure" "$out"
    fi

    play "$step" "$name-absent" ""
    if [ "$code" = 0 ] && grep -q "^::warning::" "$out"; then ok; else
        fail "$name: a runner without Defender's commands goes on, with a warning" "$out"
    fi
done

echo "tools/ci/defender_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
