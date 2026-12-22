#!/usr/bin/env bash
# Tests tools/ci/defender.ps1 and the step of .github/workflows/release.yml that runs it. The step runs
# as GitHub runs it, under pwsh, in a folder of its own where stand-ins play Defender (its
# commands, its MpCmdRun.exe) and zigame. It needs pwsh, which GitHub's Ubuntu runners have, and never
# runs on Windows, where the real commands are a typo away.
#
#   bash tools/ci/release_defender_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

pwsh="${PWSH:-$(command -v pwsh || true)}"
if [ -z "$pwsh" ]; then
    echo "tools/ci/release_defender_test.sh: skipped, no pwsh on PATH (set PWSH to one)"
    exit 0
fi
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*)
    echo "tools/ci/release_defender_test.sh: skipped on Windows, which has the real Defender"
    exit 0
    ;;
esac

root="$(mktemp -d)"
trap 'rm -rf "$root"' EXIT
export POWERSHELL_TELEMETRY_OPTOUT=1 POWERSHELL_UPDATECHECK=Off
passed=0
failed=0

# ── Stand-ins ────────────────────────────────────────────────────────────────────────────
mkdir -p "$root/zip/zigame"
cat > "$root/zip/zigame/zigame.exe" <<'SH'
#!/bin/sh
echo "$0 $* settings=$APPDATA" >> "$STATE/calls"
echo $$ > "$STATE/last-pid"
case "$1" in
    new) [ -z "${NEW_FAILS:-}" ] || { echo "error: AccessDenied"; exit 3; }; mkdir -p "$2" ;;
    build) mkdir -p "$4/Smoke" && cp "$0" "$4/Smoke/Smoke.exe" ;;
esac
SH
chmod +x "$root/zip/zigame/zigame.exe"

cat > "$root/MpCmdRun.exe" <<'SH'
#!/bin/sh
echo "MpCmdRun $*" >> "$STATE/calls"
broken() { echo "CmdTool: Failed with hr = 0x80508023. Check MpCmdRun.log for more information"; exit 2; }
case "$1 ${SCAN:-}" in
    -SignatureUpdate*)
        [ -z "${NO_UPDATE:-}" ] || { echo "ERROR: Signature Update failed with hr=80072EE7"; exit 2; }
        : > "$STATE/updated"
        echo "Signature update finished."
        exit 0 ;;
    "-Scan fails") broken ;;
    "-Scan fails-once") if [ ! -e "$STATE/failed" ]; then : > "$STATE/failed"; broken; fi ;;
    "-Scan finds")
        printf '%s\n' "Scan finished." "Scanning $5 found 1 threats." "" \
            "<===========================LIST OF DETECTED THREATS==========================>" \
            "----------------------------- Threat information ------------------------------" \
            "Threat                  : Trojan:Win32/Wacatac.B!ml" \
            "Resources               : 2 total" \
            "    containerfile       : $5/zigame-windows-x86_64.zip" \
            "    file                : $5/zigame-windows-x86_64.zip->zigame/zigame.exe" \
            "-------------------------------------------------------------------------------"
        exit 2 ;;
esac
echo "Scanning $5 found no threats."
SH
chmod +x "$root/MpCmdRun.exe"

# A setting that Defender does not know, or a value, is an error here as it is there.
cat > "$root/stand-ins.ps1" <<'PS1'
$Played = @{ Live = $false; Behaviour = $false; Excluded = @('C:\', $env:RUNNER_TEMP) }
function Note([string]$Line) { Add-Content -LiteralPath "$env:STATE/calls" -Value $Line }
function Start-Sleep([int]$Seconds) { }
function Get-MpComputerStatus {
    if ($env:NO_DEFENDER) { throw 'Operation failed with the following error: 0x800106ba.' }
    [pscustomobject]@{
        RealTimeProtectionEnabled = $Played.Live; BehaviorMonitorEnabled = $Played.Behaviour; AMRunningMode = 'Normal'; AMEngineVersion = '1.1.26110.6'
        AntivirusSignatureVersion = $(if (Test-Path "$env:STATE/updated") { '1.465.22.0' } else { '1.460.1.0' }); AntivirusSignatureLastUpdated = [datetime]'2026-12-09T21:00:00'
    }
}
function Get-MpPreference { [pscustomobject]@{ ExclusionPath = $Played.Excluded } }
function Add-MpPreference { param([Parameter(Mandatory)][string[]]$ExclusionPath) Note "exclude $ExclusionPath"; $Played.Excluded += $ExclusionPath }
function Remove-MpPreference { param([Parameter(Mandatory)][string[]]$ExclusionPath) Note "include $ExclusionPath"; $Played.Excluded = @($Played.Excluded | Where-Object { $_ -notin $ExclusionPath }) }
function Set-MpPreference {
    param(
        [bool]$DisableRealtimeMonitoring, [bool]$DisableBehaviorMonitoring, [bool]$DisableIOAVProtection, [bool]$DisableScriptScanning,
        [bool]$DisableArchiveScanning, [bool]$DisableBlockAtFirstSeen, [ValidateSet('Disabled', 'Basic', 'Advanced')][string]$MAPSReporting,
        [ValidateSet('AlwaysPrompt', 'SendSafeSamples', 'NeverSend', 'SendAllSamples')][string]$SubmitSamplesConsent,
        [ValidateSet('Disabled', 'Enabled', 'AuditMode')][string]$PUAProtection
    )
    foreach ($name in $PSBoundParameters.Keys) { Note "set $name=$($PSBoundParameters[$name])" }
    if ($env:REFUSES) { throw 'Access is denied.' }
    if ($PSBoundParameters.ContainsKey('DisableRealtimeMonitoring')) { $Played.Live = -not $DisableRealtimeMonitoring }
    if ($PSBoundParameters.ContainsKey('DisableBehaviorMonitoring')) { $Played.Behaviour = -not $DisableBehaviorMonitoring }
}
function Get-MpThreat {
    [pscustomobject]@{ ThreatID = 1; ThreatName = 'Virus:DOS/EICAR_Test_File' }
    [pscustomobject]@{ ThreatID = 2; ThreatName = 'Behavior:Win32/DefenseEvasion.A!ml' }
    [pscustomobject]@{ ThreatID = 3; ThreatName = 'Trojan:Win32/Wacatac.B!ml' }
}
function Get-MpThreatDetection {
    [pscustomobject]@{ DetectionID = '{from-before}'; ThreatID = 3; Resources = @('file:_D:\a\_temp\defender\files\zigame.exe'); ProcessName = 'Unknown' }
    if (-not $Played.Live) { return }
    $folder = "$env:RUNNER_TEMP/defender"
    if ((Test-Path "$folder/canary/eicar.com") -and -not $env:SLEEPS) {
        [pscustomobject]@{ DetectionID = '{canary}'; ThreatID = 1; Resources = @("file:_$folder/canary/eicar.com"); ProcessName = '/bin/pwsh' }
    }
    if (-not (Test-Path "$env:STATE/last-pid")) { return }
    $id = Get-Content "$env:STATE/last-pid"
    switch ($env:RECORDS) {
        behaviour { [pscustomobject]@{ DetectionID = '{b}'; ThreatID = 2; Resources = @("behavior:_pid:${id}:111820579542652", "process:_pid:$id,ProcessStart:133076508002529669"); ProcessName = '' } }
        file { [pscustomobject]@{ DetectionID = '{f}'; ThreatID = 3; Resources = @("file:_$folder/files/unpacked/zigame/zigame.exe"); ProcessName = '/bin/pwsh' } }
        other { [pscustomobject]@{ DetectionID = '{o}'; ThreatID = 2; Resources = @('process:_pid:1,ProcessStart:133'); ProcessName = 'D:\a\zigame\zigame\.zig-cache\o\1234\build.exe' } }
    }
}
PS1

"$pwsh" -NoProfile -NonInteractive -Command "[IO.Compression.ZipFile]::CreateFromDirectory('$root/zip', '$root/zigame-windows-x86_64.zip')"

# The step's own lines, with what GitHub fills in.
awk '
    /- name: Have Microsoft Defender look at the Windows files/ { step = 1; next }
    step && /^      - / { exit }
    step && /^        run: \|/ { block = 1; next }
    block { sub(/^          /, ""); print }
' .github/workflows/release.yml | sed 's/\${{ matrix.binary }}/zigame.exe/' > "$root/step.ps1"

# ── Cases, all at once ───────────────────────────────────────────────────────────────────
# play <name> [NAME=value...]: the step in a workspace of its own; leaves out, code and state/calls.
play() {
    local at="$root/$1"
    shift
    mkdir -p "$at/work/tools/ci" "$at/work/zig-out/bin" "$at/temp/editor" "$at/state" "$at/home" "$at/files/Windows Defender" \
        "$at/data/Microsoft/Windows Defender/Platform/4.18.26100.4-0" "$at/data/Microsoft/Windows Defender/Platform/4.18.9999.8-0"
    cp tools/ci/defender.ps1 "$at/work/tools/ci/" 2> /dev/null
    cp "$root/zip/zigame/zigame.exe" "$at/work/zig-out/bin/"
    cp "$root/zigame-windows-x86_64.zip" "$at/temp/editor/"
    cp "$root/MpCmdRun.exe" "$at/data/Microsoft/Windows Defender/Platform/4.18.26100.4-0/"
    # Neither an older version nor the one that came with Windows is asked.
    printf '#!/bin/sh\necho "an old MpCmdRun ran"\nexit 7\n' | tee "$at/files/Windows Defender/MpCmdRun.exe" > "$at/data/Microsoft/Windows Defender/Platform/4.18.9999.8-0/MpCmdRun.exe"
    chmod +x "$at/files/Windows Defender/MpCmdRun.exe" "$at/data/Microsoft/Windows Defender/Platform/4.18.9999.8-0/MpCmdRun.exe"
    {
        echo "\$ErrorActionPreference = 'stop'"
        echo ". '$root/stand-ins.ps1'"
        cat "$root/step.ps1"
        echo "if ((Test-Path -LiteralPath variable:\\LASTEXITCODE)) { exit \$LASTEXITCODE }"
    } > "$at/run.ps1"
    (
        cd "$at/work" || exit
        env -i PATH="$PATH" HOME="$at/home" STATE="$at/state" RUNNER_TEMP="$at/temp" ProgramData="$at/data" ProgramFiles="$at/files" SystemDrive=C: \
            POWERSHELL_TELEMETRY_OPTOUT=1 POWERSHELL_UPDATECHECK=Off GITHUB_ACTIONS=true GITHUB_REPOSITORY=a-studio/zigame GITHUB_RUN_ID=77 \
            GITHUB_STEP_SUMMARY="$at/summary" RUNNER_ENVIRONMENT=github-hosted DEFENDER=check TAG=v1.2.3 "$@" \
            "$pwsh" -NoProfile -NonInteractive -Command ". '$at/run.ps1'" > "$at/out" 2>&1
        echo $? > "$at/code"
    ) &
}
play clean
play behaviour RECORDS=behaviour
play file RECORDS=file
play other RECORDS=other
play zip SCAN=finds
play refused REFUSES=1
play refused-zip REFUSES=1 SCAN=finds
play asleep SLEEPS=1
play no-update NO_UPDATE=1
play scan-fails-once SCAN=fails-once
play scan-fails SCAN=fails
play program-fails NEW_FAILS=1
play trial TAG=trial RECORDS=file
play own-machine RUNNER_ENVIRONMENT=self-hosted
play no-defender NO_DEFENDER=1
play skip DEFENDER=skip RECORDS=file
wait

now="" # the case being checked
of() { now="$root/$1"; title="$2"; }
check() { # <condition...>
    if "$@"; then passed=$((passed + 1)); else
        echo "FAIL $title: $*"
        sed 's/^/  | /' "$now/out" | tail -25
        failed=$((failed + 1))
    fi
}
passes() { [ "$(cat "$now/code")" = 0 ]; }
fails() { [ "$(cat "$now/code")" = 1 ]; }
says() { grep -qF -- "$1" "$now/out"; }
silent() { ! grep -qE -- "$1" "$now/out"; }
did() { grep -qF -- "$1" "$now/state/calls"; }
never() { ! grep -qF -- "$1" "$now/state/calls" 2> /dev/null; }
once() { [ "$(grep -c -- "$1" "$now/out")" = 1 ]; }
order() { [ "$(grep -nF -- "$1" "$now/state/calls" | head -1 | cut -d: -f1)" -lt "$(grep -nF -- "$2" "$now/state/calls" | head -1 | cut -d: -f1)" ]; }
unpacked="defender/files/unpacked/zigame/zigame.exe"

of clean "nothing found"
check passes
check silent '^::'
check says "Microsoft Defender found nothing in \`zigame.exe\`, \`zigame-windows-x86_64.zip\` and a game packaged with them: definitions 1.465.22.0 of 2026-12-09 21:00, live protection on"
check grep -qF "definitions 1.465.22.0" "$now/summary"
for setting in DisableRealtimeMonitoring=False DisableBehaviorMonitoring=False DisableIOAVProtection=False DisableBlockAtFirstSeen=False MAPSReporting=Advanced; do
    check did "set $setting"
done
check did "include $now/temp"        # the folder under test is watched
check never "include C:"             # and what GitHub's agent is in is not
check did 'exclude C:\Users\*\AppData\Local\Temp\provjobd.exe*'
check order "MpCmdRun -SignatureUpdate" "set DisableRealtimeMonitoring"
check order "exclude C:" "include $now/temp"
check order "include $now/temp" "files/zigame.exe --version"
check did "$unpacked --version settings=$now/temp/defender/files/home"
check did "$unpacked new $now/temp/defender/files/project"
check did "$unpacked build $now/temp/defender/files/project"
check did "defender/files/dist/Smoke/Smoke.exe --headless --seconds 2"
check did "MpCmdRun -Scan -ScanType 3 -File $now/temp/defender/files -DisableRemediation"
check order "Smoke.exe --headless" "MpCmdRun -Scan"
check says "it caught the test file: Virus:DOS/EICAR_Test_File"
check silent "an old MpCmdRun ran"
check silent "from-before|Wacatac"   # a detection that was there before

of behaviour "what a program did is taken for malware, and only its process id is recorded"
check fails
check says "::error title=Microsoft Defender takes a Windows file for malware::Behavior:Win32/DefenseEvasion.A!ml in behavior:_pid:"
check says "defender/files/dist/Smoke/Smoke.exe (live protection), by definitions 1.465.22.0"
check says "gh workflow run release.yml --repo a-studio/zigame --ref v1.2.3 -f tag=v1.2.3 -f defender=skip"
check says "gh run rerun 77 --failed --repo a-studio/zigame"
check [ ! -e "$now/summary" ]

of file "a file is taken for malware when it is used"
check fails
check says "::error title=Microsoft Defender takes a Windows file for malware::Trojan:Win32/Wacatac.B!ml in file:_$now/temp/$unpacked"

of other "a detection of something else stops no release"
check passes
check says "::notice title=Defender recorded something else::Behavior:Win32/DefenseEvasion.A!ml in process:_pid:1,ProcessStart:133, D:\\a\\zigame\\zigame\\.zig-cache\\o\\1234\\build.exe"

of zip "the scanner finds malware inside the zip"
check fails
check says "::error title=Microsoft Defender takes a Windows file for malware::Trojan:Win32/Wacatac.B!ml in $now/temp/defender/files/zigame-windows-x86_64.zip->zigame/zigame.exe, by definitions 1.465.22.0"

of refused "the live protection cannot be turned on: one warning, and the scan counts"
check passes
check once '^::'
check grep -qxF "::warning title=Defender's live protection did not watch the Windows files::It could not be turned on here, so only its scanner looked at them (mode Normal). Access is denied." "$now/out"
check did "MpCmdRun -Scan"
check says "live protection off"
of refused-zip "the live protection cannot be turned on, and the scan finds something"
check fails
check says "Trojan:Win32/Wacatac.B!ml"

of asleep "a live protection that lets the test file through is not one"
check passes
check once '^::'
check says "it says that it is on, and let a virus test file through"
check says "live protection off"

of no-update "today's definitions cannot be fetched"
check passes
check once '^::'
check says "::warning title=Defender's definitions are not today's::They could not be fetched, so the Windows files were checked with definitions 1.460.1.0 of 2026-12-09 21:00. ERROR: Signature Update failed with hr=80072EE7"

of scan-fails-once "a scan that fails for no reason is tried again"
check passes
check silent '^::'
of scan-fails "a scan that fails twice is no pass"
check fails
check says "Defender's scanner failed twice"
check says "-f defender=skip"

of program-fails "a program that does not work with Defender watching"
check fails
check says "\`zigame.exe new\` failed (exit code 3): error: AccessDenied"

of trial "a trial says how the release would be published"
check fails
check says "gh workflow run release.yml --repo a-studio/zigame --ref <tag> -f tag=<tag> -f defender=skip"

of own-machine "on a machine that is not thrown away no setting changes"
check passes
check never "set "
check never "include "
check never "exclude "
check [ ! -e "$now/temp/defender/canary/eicar.com" ]
check did "MpCmdRun -Scan"

of no-defender "without Defender nothing passes by accident"
check fails
check says "Defender does not answer on this machine: Operation failed with the following error: 0x800106ba."

of skip "published without the check, by hand"
check passes
check once '^::'
check says "::warning title=Microsoft Defender did not look at the Windows files::"
check never "MpCmdRun"
check never "set "

echo "tools/ci/release_defender_test.sh: $passed passed, $failed failed"
[ "$failed" = 0 ]
