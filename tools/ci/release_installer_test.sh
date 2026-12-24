#!/usr/bin/env bash
# Tests for the look into a release's Windows installer before it is signed (tools/windows/check_installer.ps1,
# docs/PACKAGING.md -> "What signs a release"), without Windows: the check runs as it is written, over a stand-in for
# Windows' msi.dll and expand.exe that answers with the rows of tools/windows/installer.tsv, and counts the names in a
# small file made here. That list has to be whole, an installer that is as it says has to pass, and one with a row or a
# stream more, less, changed or twice has to be refused. A real installer is looked into on Windows, by every trial
# (tools/windows/sign_rehearsal.ps1). It needs pwsh: a computer without it skips this, and GitHub's, which have it, fail.
#
#   bash tools/ci/release_installer_test.sh
set -uo pipefail
cd "$(dirname "$0")/../.." || exit 2

# The rows of installer.tsv, whatever their order and the words above them. A row that got lost there would stop the next
# release, and one that got in would let through an installer that does more. So after a change that is meant (of
# tools/release/zigame.wxs, or of the wixl that reads it) write the new sum here: the trial says whether the new rows
# are a real installer's.
rows_sha256=bfe3669734e8dae1b766185bfede470dab51ed445c571aad33a6013a0aa9c5c9

pwsh="${PWSH:-$(command -v pwsh || true)}"
if [ -z "$pwsh" ]; then
    if [ "${GITHUB_ACTIONS:-}" = true ]; then
        echo "::error::tools/ci/release_installer_test.sh: no pwsh on PATH, so nothing tested what looks into the Windows installer"
        exit 1
    fi
    echo "tools/ci/release_installer_test.sh: skipped, no pwsh on PATH (set PWSH to one)"
    exit 0
fi
case "$(uname -s)" in MINGW* | MSYS* | CYGWIN*)
    echo "tools/ci/release_installer_test.sh: skipped on Windows, which has the real msi.dll (tools/windows/sign_rehearsal.ps1)"
    exit 0
    ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# What the installer holds, and a stand-in for Windows' expand.exe: <cabinet> -F:* <folder>.
mkdir -p "$work/zigame" "$work/packed" "$work/windows/System32"
printf 'MZ zigame' > "$work/zigame/zigame.exe"
echo licence > "$work/zigame/LICENSE"
echo notices > "$work/zigame/THIRD_PARTY_NOTICES.md"
cp "$work/zigame/zigame.exe" "$work/zigame/LICENSE" "$work/packed/"
cp "$work/zigame/THIRD_PARTY_NOTICES.md" "$work/packed/NOTICES"
printf '{"zigame_install":1,"kind":"msi"}\n' > "$work/packed/MARKER"
printf '#!/bin/sh\ncp "%s"/* "$3"\n' "$work/packed" > "$work/windows/System32/expand.exe"
chmod +x "$work/windows/System32/expand.exe"
# A computer without pwsh, as far as this test asks before it stops.
mkdir "$work/without"
ln -s "$(command -v dirname)" "$(command -v uname)" "$work/without/"

cat > "$work/test.ps1" << 'PS1'
param([string]$Work, [string]$Pinned)
$ErrorActionPreference = 'Stop'
$PSStyle.OutputRendering = 'PlainText'
$list = "$PWD/tools/windows/installer.tsv"
$check = "$PWD/tools/windows/check_installer.ps1"
$script:passed = 0
$script:failed = 0
function Assert-That([string]$What, [bool]$Holds, [string]$Said) {
    if ($Holds) { $script:passed++; return }
    $script:failed++
    Write-Host "FAIL $What"
    if ($Said) { Write-Host (($Said.Trim().Replace("::error", "error") -split '\r?\n' | Select-Object -Last 12) -replace '^', '  | ' -join "`n") }
}

$rows = [System.IO.File]::ReadAllLines($list) | Where-Object { $_ -and -not $_.StartsWith('#') }
$sorted = [string[]]$rows; [System.Array]::Sort($sorted, [System.StringComparer]::Ordinal)
$is = [System.Convert]::ToHexString([System.Security.Cryptography.SHA256]::HashData([System.Text.Encoding]::UTF8.GetBytes(($sorted -join "`n") + "`n"))).ToLowerInvariant()
Assert-That "tools/windows/installer.tsv has the rows it had when a real installer was last compared with it ($($rows.Count) rows, their sum is $is)" ($is -ceq $Pinned)
function Stop-Test { Write-Host "tools/ci/release_installer_test.sh: $passed passed, $failed failed"; exit [int]($failed -ne 0) }
if ($failed) { Stop-Test } # what follows changes rows by their names

# The stand-in: tables with their columns and rows, streams and storages, asked as check_installer.ps1 asks. What it
# reads from the file itself, it reads here too, by its own code.
$source = [regex]::Match([System.IO.File]::ReadAllText($check), "(?s)Add-Type -TypeDefinition @'\r?\n(.*?)\r?\n'@").Groups[1].Value
Add-Type -TypeDefinition ($source.Replace('public static class Msi {', 'public static class Windows {') + @'

public static class Msi {
    public static SortedDictionary<string, int> Names(string path) { return Windows.Names(path); }
    public static SortedDictionary<string, List<string[]>> Tables; // the first row of each is its columns' names
    public static List<KeyValuePair<string, byte[]>> Streams;
    public static List<string> Storages;
    public static int Count;
    public static int WordCount(string path) { return Count; }
    public static List<string[]> Rows(string path, string query, string folder) {
        var asked = System.Text.RegularExpressions.Regex.Match(query, "^SELECT (.*) FROM `([^`]*)`(?: WHERE `Table` = '([^']*)')?$");
        if (!asked.Success) throw new IOException("the stand-in knows no such query: " + query);
        string from = asked.Groups[2].Value, what = asked.Groups[1].Value;
        var rows = new List<string[]>();
        if (from == "_Tables") { foreach (var table in Tables.Keys) rows.Add(new[] { table }); return rows; }
        if (from == "_Storages") { foreach (var storage in Storages) rows.Add(new[] { storage }); return rows; }
        if (from == "_Columns") {
            var names = Tables[asked.Groups[3].Value][0];
            for (int at = names.Length; at > 0; at--) rows.Add(new[] { at.ToString(), names[at - 1] }); // in no order
            return rows;
        }
        if (from == "_Streams") {
            foreach (var stream in Streams) { File.WriteAllBytes(Path.Combine(folder, rows.Count.ToString()), stream.Value); rows.Add(new[] { stream.Key }); }
            return rows;
        }
        var all = Tables[from];
        for (int row = 1; row < all.Count; row++) {
            if (what == "*") { rows.Add(all[row]); continue; }
            var wanted = what.Split(new[] { ", " }, StringSplitOptions.None);
            for (int at = 0; at < wanted.Length; at++) wanted[at] = all[row][Array.IndexOf(all[0], wanted[at].Trim('`'))];
            rows.Add(wanted);
        }
        return rows;
    }
}
'@)
function Add-Type { } # check_installer.ps1 brings the real one, which is Windows' own

# An installer as the list says, around the files of the folder. Of a file that is no Windows program .NET on Linux says
# the version 0.0.0.
$program = [System.IO.File]::ReadAllBytes("$Work/zigame/zigame.exe")
$filled = @{ '<version>' = '0.0.0'; '<product code>' = '{0A1B2C3D-0000-1111-2222-333344445555}'; '<none>' = '' }
foreach ($file in 'zigame.exe', 'LICENSE', 'NOTICES', 'MARKER') {
    $name = @{ NOTICES = 'THIRD_PARTY_NOTICES.md'; MARKER = 'zigame-install.json' }[$file] ?? $file
    $bytes = [System.IO.File]::ReadAllBytes("$Work/packed/$file")
    $sum = [System.Security.Cryptography.MD5]::HashData($bytes)
    $filled["<size $name>"] = "$($bytes.Length)"
    $filled["<hash $name>"] = (0, 4, 8, 12 | ForEach-Object { [System.BitConverter]::ToInt32($sum, $_) }) -join "`t"
}
# A cabinet's head as far as it is read: where its list of files is, how many there are, and their names.
$cabinet = [System.Collections.Generic.List[byte]]::new([byte[]]::new(36))
$at = 0; foreach ($byte in [System.Text.Encoding]::ASCII.GetBytes('MSCF')) { $cabinet[$at++] = $byte }
$cabinet[16] = 36; $cabinet[28] = 4
foreach ($file in 'zigame.exe', 'LICENSE', 'NOTICES', 'MARKER') { $cabinet.AddRange([byte[]]::new(16)); $cabinet.AddRange([System.Text.Encoding]::ASCII.GetBytes("$file`0")) }
$cabinet = $cabinet.ToArray()
# The names in the file's own directory, as Windows Installer spells them: two letters to a character.
$spelled = @{ cabinet = "`u{433d}`u{412a}`u{4230}`u{41be}`u{4164}"; icon = "`u{4192}`u{4472}`u{477e}`u{42ac}`u{4424}`u{47a8}`u{46e8}`u{4828}"; table = "`u{4840}`u{4559}`u{44f2}`u{4568}`u{4737}" }
$usual = 'Root Entry', $spelled.table, $spelled.icon, "`u{5}SummaryInformation", $spelled.cabinet
# The file as far as its directory goes: the head, the table that says which sector follows on which, and the names,
# each with its length and as a stream. The last sector is followed by none, or by the one that is given.
function Set-Directory([string[]]$Names, [int]$Last = -2, [int]$Size = 512) {
    $sectors = [int][System.Math]::Ceiling($Names.Count / ($Size / 128))
    $bytes = [byte[]]::new($Size * (2 + $sectors))
    $numbers = @{ 0 = 0xE011CFD0; 4 = 0xE11AB1A1; 48 = 1; 68 = -2; $Size = -3 }
    foreach ($at in 80..508 + ($Size + 4)..(2 * $Size - 4) | Where-Object { $_ % 4 -eq 0 }) { $numbers[$at] = -1 }
    for ($sector = 1; $sector -le $sectors; $sector++) { $numbers[$Size + 4 * $sector] = $sector -lt $sectors ? $sector + 1 : $Last }
    foreach ($at in $numbers.Keys) { [System.BitConverter]::GetBytes([int]$numbers[$at]).CopyTo($bytes, $at) }
    $bytes[30] = $Size -eq 4096 ? 12 : 9
    for ($entry = 0; $entry -lt $Names.Count; $entry++) {
        $at = 2 * $Size + 128 * $entry
        [System.Text.Encoding]::Unicode.GetBytes($Names[$entry]).CopyTo($bytes, $at)
        $bytes[$at + 64] = 2 * $Names[$entry].Length + 2
        $bytes[$at + 66] = 2
    }
    [System.IO.File]::WriteAllBytes("$Work/msi/zigame.msi", $bytes)
}
function Set-Byte([int]$At, [int]$Value) {
    $bytes = [System.IO.File]::ReadAllBytes("$Work/msi/zigame.msi")
    $bytes[$At] = $Value
    [System.IO.File]::WriteAllBytes("$Work/msi/zigame.msi", $bytes)
}
$null = New-Item -ItemType Directory -Force "$Work/msi"
function Reset-Installer {
    Set-Directory $usual
    [Msi]::Tables = [System.Collections.Generic.SortedDictionary[string, System.Collections.Generic.List[string[]]]]::new([System.StringComparer]::Ordinal)
    foreach ($line in $rows) {
        $table, $cells = $line -split "`t", 2
        if ($cells.StartsWith('<columns>')) { [Msi]::Tables[$table] = [System.Collections.Generic.List[string[]]]::new(); $cells = $cells.Substring(10) }
        foreach ($name in $filled.Keys) { $cells = $cells.Replace($name, $filled[$name]) }
        [Msi]::Tables[$table].Add([string[]]($cells -split "`t"))
    }
    [Msi]::Streams = [System.Collections.Generic.List[System.Collections.Generic.KeyValuePair[string, byte[]]]]::new()
    Add-Stream 'Icon.zigame.exe' $program
    Add-Stream 'zigame.cab' $cabinet
    Add-Stream "`u{5}SummaryInformation" ([byte[]](0xFE, 0xFF))
    [Msi]::Storages = [System.Collections.Generic.List[string]]::new()
    [Msi]::Count = 10
}
function Add-Stream([string]$Name, [byte[]]$Data) { [Msi]::Streams.Add([System.Collections.Generic.KeyValuePair[string, byte[]]]::new($Name, $Data)) }
function Remove-Stream([string]$Name) { $null = [Msi]::Streams.RemoveAll([Predicate[System.Collections.Generic.KeyValuePair[string, byte[]]]] { param($stream) $stream.Key -ceq $Name }) }
function Find-Row([string]$Table, [string]$Key) { [Msi]::Tables[$Table].FindIndex([Predicate[string[]]] { param($row) $row[0] -ceq $Key }) }

# It runs in this process, in which the stand-in is: its `exit` ends the script alone.
$env:SystemRoot = "$Work/windows"
function Test-Installer {
    $script:said = & $check -Installer "$Work/msi/zigame.msi" -Folder "$Work/zigame" *>&1 | Out-String -Width 4000
    $LASTEXITCODE -eq 0
}
function Assert-Refused([string]$What, [string]$Words, [scriptblock]$Change) {
    Reset-Installer
    . $Change
    $passes = Test-Installer
    Assert-That "refused: $What (`"$Words`")" (-not $passes -and $said.Contains($Words)) $said
}
Reset-Installer
Assert-That 'an installer that is as the list says passes' (Test-Installer) $said
Set-Directory $usual -Size 4096
Assert-That 'and one with sectors of 4,096 bytes' (Test-Installer) $said

$more = 'its database has a row that tools/windows/installer.tsv lacks'
$less = 'its database lacks a row of tools/windows/installer.tsv'
Assert-Refused 'a table more' "${more}: CustomAction | Step | 34 | INSTALLDIR | where.exe" { [Msi]::Tables['CustomAction'] = [System.Collections.Generic.List[string[]]]::new([string[][]](@('Action', 'Type', 'Source', 'Target'), @('Step', '34', 'INSTALLDIR', 'where.exe'))) }
Assert-Refused 'a row more' "${more}: InstallExecuteSequence | ForceReboot | <none> | 6700" { [Msi]::Tables['InstallExecuteSequence'].Add([string[]]('ForceReboot', '', '6700')) }
Assert-Refused 'a row less' "${less}: InstallExecuteSequence | RemoveExistingProducts |" { [Msi]::Tables['InstallExecuteSequence'].RemoveAt((Find-Row 'InstallExecuteSequence' 'RemoveExistingProducts')) }
Assert-Refused 'a table less' "${less}: Upgrade |" { $null = [Msi]::Tables.Remove('Upgrade') }
Assert-Refused 'a changed cell, by the row that is new' "${more}: Property | ProductVersion | 9.9.9" { [Msi]::Tables['Property'][(Find-Row 'Property' 'ProductVersion')][1] = '9.9.9' }
Assert-Refused 'a changed cell, by the row that is gone' "${less}: Property | ProductVersion | 0.0.0" { [Msi]::Tables['Property'][(Find-Row 'Property' 'ProductVersion')][1] = '9.9.9' }
Assert-Refused 'a row twice' 'its database has a row twice: RemoveFile | RemoveInstallDir |' { [Msi]::Tables['RemoveFile'].Add([Msi]::Tables['RemoveFile'][1]) }
Assert-Refused 'the same cells under other names' "${more}: Media | <columns> | LastSequence | DiskId |" { $names = [Msi]::Tables['Media'][0]; $names[0], $names[1] = $names[1], $names[0] }
Assert-Refused 'files that are not in the cabinet' "its summary's Word Count is 8, not 10" { [Msi]::Count = 8 }

# What it keeps, by the names in the file itself: each once, in whatever spelling.
Assert-Refused 'no cabinet' 'it has no zigame.cab in it' { Set-Directory ($usual -cne $spelled.cabinet) }
Assert-Refused 'no icon' 'it has no Icon.zigame.exe in it' { Set-Directory ($usual -cne $spelled.icon) }
Assert-Refused 'its cabinet twice' 'it has zigame.cab in it 2 times' { Set-Directory ($usual + $spelled.cabinet) }
Assert-Refused 'its icon twice' 'it has Icon.zigame.exe in it 2 times' { Set-Directory ($usual + $spelled.icon) }
Assert-Refused 'its cabinet in two spellings' 'it has zigame.cab in it 2 times' { Set-Directory (@('zigame.cab') + $usual) }
Assert-Refused 'its icon in two spellings' 'it has Icon.zigame.exe in it 2 times' { Set-Directory ($usual + "`u{4192}`u{4472}.zigame.exe") }
Assert-Refused 'a table twice' 'it has ?Property in it 2 times' { Set-Directory ($usual + $spelled.table) }
Assert-Refused 'a directory without an end' 'its directory does not end' { Set-Directory $usual 1 }
Assert-Refused 'its cabinet twice, one of them marked as free' 'it has zigame.cab in it 2 times' { Set-Directory ($usual + $spelled.cabinet); Set-Byte (1024 + 128 * 5 + 66) 0 }
$length = 'a name in its directory is not as long as it says'
Assert-Refused 'a name that says it is longer' $length { Set-Byte (1024 + 128 * 4 + 64) 14 }
Assert-Refused 'a name that says it is shorter' $length { Set-Byte (1024 + 128 * 4 + 64) 10 }
Assert-Refused 'a name of 32 characters' $length { Set-Directory ($usual + 'x' * 32) }
foreach ($power in 2, 8, 10, 13) { Assert-Refused "sectors of $(1 -shl $power) bytes" 'its sectors are neither of 512 nor of 4,096 bytes' { Set-Byte 30 $power } }
Assert-Refused 'sectors of a size far beyond' 'its sectors are neither of 512 nor of 4,096 bytes' { Set-Byte 31 1 }
Assert-Refused 'a file of another kind' 'it is no installer' { [System.IO.File]::WriteAllBytes("$Work/msi/zigame.msi", [byte[]]($program + [byte[]]::new(1024))) }

# And by msi.dll's list, which has what is in the streams.
Assert-Refused 'a cabinet that Windows does not find' 'Windows Installer does not find its zigame.cab' { Remove-Stream 'zigame.cab' }
Assert-Refused 'an icon that Windows does not find' 'Windows Installer does not find its Icon.zigame.exe' { Remove-Stream 'Icon.zigame.exe' }
Assert-Refused 'an icon of another program' "its icon is taken from another program than the release's zigame.exe" { Remove-Stream 'Icon.zigame.exe'; Add-Stream 'Icon.zigame.exe' ([System.Text.Encoding]::ASCII.GetBytes('MZ another')) }
Assert-Refused 'a stream of another name' 'it keeps Binary.more, which is neither its cabinet nor its icon' { Add-Stream 'Binary.more' ([byte[]](1, 2, 3)) }
Assert-Refused 'a program for its summary' 'its SummaryInformation is a program' { Remove-Stream "`u{5}SummaryInformation"; Add-Stream "`u{5}SummaryInformation" $program }
Assert-Refused 'an installer in it' 'it has another installer in it, more' { [Msi]::Storages.Add('more') }

# And the files in the cabinet.
Assert-Refused 'a file more in the cabinet' 'its cabinet holds' { $bytes = [byte[]]$cabinet.Clone(); $bytes[28] = 5; Remove-Stream 'zigame.cab'; Add-Stream 'zigame.cab' ([byte[]]($bytes + [byte[]]::new(16) + [System.Text.Encoding]::ASCII.GetBytes("more.dll`0"))) }
[System.IO.File]::WriteAllText("$Work/packed/LICENSE", 'another licence')
Assert-Refused 'another file under a name' "its LICENSE is another file than the release's" { }

# Without pwsh this test does nothing, which must not look like a pass where it always runs.
function Test-Without([string]$OnGitHub) {
    $script:said = & env "PATH=$Work/without" PWSH= "GITHUB_ACTIONS=$OnGitHub" (Get-Command bash).Source tools/ci/release_installer_test.sh 2>&1 | Out-String
    $LASTEXITCODE
}
Assert-That 'without pwsh it fails on GitHub' ((Test-Without 'true') -eq 1 -and $said.Contains('no pwsh on PATH, so nothing tested')) $said
Assert-That 'without pwsh it is skipped elsewhere' ((Test-Without '') -eq 0 -and $said.Contains('skipped, no pwsh on PATH')) $said

Stop-Test
PS1
"$pwsh" -NoProfile -NonInteractive -File "$work/test.ps1" -Work "$work" -Pinned "$rows_sha256"
