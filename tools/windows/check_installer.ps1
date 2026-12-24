# Look into a release's Windows installer before it is signed, and again before it is attached
# (docs/PACKAGING.md -> "What signs a release"):
#
#   pwsh tools/windows/check_installer.ps1 -Installer zigame-windows-x86_64.msi -Folder <the zigame/ folder it was made of>
#
# Another job made the installer, with tools from elsewhere, and a signature covers whatever is in it. So it
# has to hold the folder's files, byte for byte, and the mark that says it was installed by an installer, and
# nothing else that could run: no other file, no program anywhere else in it (the icon that Windows shows is
# taken from a copy of zigame.exe, which has to be the same one), nothing twice and no installer within it. What it
# does with them, where they go, what it removes and what the Start menu starts, stands in the tables of its
# database, so that has to be the one that tools/release/zigame.wxs describes, row for row (tools/windows/installer.tsv).
#
# Nothing in it is run or installed for this: its database is read through Windows' own msi.dll, which opens it
# for reading, and its cabinet is unpacked by Windows' own expand.exe, into a new folder. It changes nothing. What
# is wrong is an error a line.
param(
    [Parameter(Mandatory)][string]$Installer,
    [Parameter(Mandatory)][string]$Folder
)
$ErrorActionPreference = 'Stop'
$problems = @()
trap { Write-Host $_.ScriptStackTrace; Write-Host "::error title=The Windows installer does not hold the release's programs::The check itself broke: $($_.Exception.Message)"; exit 1 }

# What tools/release/make_msi.sh adds to the folder.
$mark_name = 'zigame-install.json'
$mark = "{`"zigame_install`":1,`"kind`":`"msi`"}`n"

Add-Type -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.IO;
using System.Runtime.InteropServices;
public static class Msi {
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiOpenDatabaseW(string path, IntPtr readOnly, out uint database);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiDatabaseOpenViewW(uint database, string query, out uint view);
    [DllImport("msi.dll")] static extern uint MsiViewExecute(uint view, uint record);
    [DllImport("msi.dll")] static extern uint MsiViewFetch(uint view, out uint record);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiRecordGetStringW(uint record, uint field, char[] text, ref uint length);
    [DllImport("msi.dll")] static extern uint MsiRecordGetFieldCount(uint record);
    [DllImport("msi.dll")] static extern uint MsiRecordReadStream(uint record, uint field, byte[] data, ref uint length);
    [DllImport("msi.dll")] static extern uint MsiCloseHandle(uint handle);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiGetSummaryInformationW(uint database, string path, uint updates, out uint summary);
    [DllImport("msi.dll", CharSet = CharSet.Unicode)] static extern uint MsiSummaryInfoGetPropertyW(uint summary, uint property, out uint type, out int number, IntPtr time, char[] text, ref uint length);

    static void Must(uint answer, string what) { if (answer != 0) throw new IOException(what + ": Windows Installer's error " + answer); }

    // Its summary's Word Count: 2 for files that are in the cabinet, and 8 for asking for no administrator.
    public static int WordCount(string path) {
        uint summary, type, length = 0;
        int number;
        Must(MsiGetSummaryInformationW(0, path, 0, out summary), "its summary");
        try { Must(MsiSummaryInfoGetPropertyW(summary, 15, out type, out number, IntPtr.Zero, null, ref length), "its summary"); return number; }
        finally { MsiCloseHandle(summary); }
    }

    // The names in the file's own directory, by which Windows finds what the file keeps, and how often each stands
    // there. Windows Installer packs two letters of a name into one character, so that a name has several spellings:
    // here they are one name.
    const string Letters = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz._";
    public static SortedDictionary<string, int> Names(string path) {
        byte[] all = File.ReadAllBytes(path);
        Func<int, uint> number = at => BitConverter.ToUInt32(all, at);
        if (number(0) != 0xE011CFD0 || number(4) != 0xE11AB1A1) throw new IOException("it is no installer");
        int power = BitConverter.ToUInt16(all, 30);
        if (power != 9 && power != 12) throw new IOException("its sectors are neither of 512 nor of 4,096 bytes");
        int size = 1 << power, left = all.Length / size; // of a sector, and how many there are at most
        uint each = (uint)size / 4, last = 0xFFFFFFFA; // numbers in a sector, and what is no sector's number
        Func<uint, int> place = sector => checked((int)((sector + 1L) * size));
        // Which sector follows on which stands in a table, whose own sectors are listed in the header, and from there on.
        var table = new List<uint>();
        for (int at = 76; at < 512; at += 4) table.Add(number(at));
        for (uint more = number(68); more < last; more = number(place(more) + size - 4)) {
            if (left-- == 0) throw new IOException("its table of sectors does not end");
            for (int at = 0; at < size - 4; at += 4) table.Add(number(place(more) + at));
        }
        var names = new SortedDictionary<string, int>(StringComparer.Ordinal);
        for (uint sector = number(48); sector < last; sector = number(place(table[(int)(sector / each)]) + (int)(sector % each) * 4)) {
            if (left-- == 0) throw new IOException("its directory does not end");
            for (int entry = place(sector), end = entry + size; entry < end; entry += 128) {
                var name = new System.Text.StringBuilder();
                int at = entry;
                for (int one; at < entry + 62 && (one = BitConverter.ToUInt16(all, at)) != 0; at += 2) { // 31 at most, and a zero
                    if (one < 0x3800 || one >= 0x4840) name.Append((char)one);
                    else if (one >= 0x4800) name.Append(Letters[one - 0x4800]);
                    else name.Append(Letters[(one - 0x3800) & 63]).Append(Letters[(one - 0x3800) >> 6]);
                }
                if (at == entry && all[entry + 66] == 0) continue; // an entry that is free
                // The length is written after the name, the zero with it, and a name is looked for by its length first. So one
                // that does not fit could be another name to Windows than it is here.
                if (BitConverter.ToUInt16(all, entry + 64) != at - entry + 2) throw new IOException("a name in its directory is not as long as it says");
                int times;
                names.TryGetValue(name.ToString(), out times);
                names[name.ToString()] = times + 1;
            }
        }
        return names;
    }

    // The rows of a query, every column as text, and a ? for what is no text or a very long one. With a folder, the
    // last column is written there, each row's to a file named by its number.
    public static List<string[]> Rows(string path, string query, string folder) {
        bool written = !string.IsNullOrEmpty(folder); // PowerShell hands on its $null as ""
        uint database, view = 0;
        Must(MsiOpenDatabaseW(path, IntPtr.Zero, out database), "it is no installer");
        try {
            Must(MsiDatabaseOpenViewW(database, query, out view), query);
            Must(MsiViewExecute(view, 0), query);
            var rows = new List<string[]>();
            while (true) {
                uint record, answer = MsiViewFetch(view, out record);
                if (answer == 259) return rows; // ERROR_NO_MORE_ITEMS
                Must(answer, query);
                try {
                    uint texts = MsiRecordGetFieldCount(record) - (written ? 1u : 0u);
                    var row = new string[texts];
                    for (uint at = 0; at < texts; at++) {
                        var text = new char[4096];
                        uint length = (uint)text.Length;
                        row[at] = MsiRecordGetStringW(record, at + 1, text, ref length) == 0 ? new string(text, 0, (int)length) : "?";
                    }
                    if (written) {
                        using (var file = File.Create(Path.Combine(folder, rows.Count.ToString()))) {
                            var data = new byte[1 << 20];
                            while (true) {
                                uint length = (uint)data.Length;
                                Must(MsiRecordReadStream(record, texts + 1, data, ref length), query);
                                if (length == 0) break;
                                file.Write(data, 0, (int)length);
                            }
                        }
                    }
                    rows.Add(row);
                } finally { MsiCloseHandle(record); }
            }
        } finally { if (view != 0) MsiCloseHandle(view); MsiCloseHandle(database); }
    }
}
'@

# The names in a cabinet, read from its own list of files, before anything is unpacked by those names.
function Get-CabinetName([string]$Path) {
    $bytes = [System.IO.File]::ReadAllBytes($Path)
    if ([System.Text.Encoding]::ASCII.GetString($bytes, 0, 4) -cne 'MSCF') { throw 'its cabinet is no cabinet' }
    $at = [System.BitConverter]::ToUInt32($bytes, 16)
    for ($left = [System.BitConverter]::ToUInt16($bytes, 28); $left -gt 0; $left--) {
        $start = $at + 16
        $end = [System.Array]::IndexOf($bytes, [byte]0, $start)
        if ($end -lt 0) { throw "its cabinet's list of files does not end" }
        [System.Text.Encoding]::Latin1.GetString($bytes, $start, $end - $start)
        $at = $end + 1
    }
}
function Test-Program([string]$Path) {
    $stream = [System.IO.File]::OpenRead($Path)
    try { $head = [byte[]]::new(2); $stream.Read($head, 0, 2) -eq 2 -and $head[0] -eq 0x4D -and $head[1] -eq 0x5A } finally { $stream.Dispose() }
}
function Get-Digest([string]$Path) { (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash }

# Says what is wrong so far, an error a line, and ends the check if there is anything.
function Stop-AtProblem {
    foreach ($problem in $problems) { Write-Host "::error title=The Windows installer does not hold the release's programs::$(($problem -replace '\s+', ' ').Trim().Replace('%', '%25'))" }
    if ($problems) { exit 1 }
}

# The row's cells as tools/windows/installer.tsv has them. What it does not have in any row becomes a ?.
function Get-Line([string[]]$Cells) { ($Cells | ForEach-Object { $_ -ceq '' ? '<none>' : $_ -creplace '[^ -~]|<', '?' }) -join "`t" }

$Installer = (Resolve-Path -LiteralPath $Installer).ProviderPath

# The cabinet and the icon have to be in it, and nothing twice, or what is read below might not be what is installed.
# There can be a second stream of one name, and Windows Installer does not say so:
#   - Under another spelling, plain letters for instance, in a file that is otherwise as it should be. msiexec takes
#     the one that is spelled as Windows Installer does it, whatever the other holds. msi.dll fails to list the streams
#     of such a file (error 1615).
#   - Under the same spelling, in a file that was altered by hand. msi.dll and msiexec both find the same one of the two,
#     and no list shows the other.
# So the names are counted in the file itself, before Windows is asked about it.
$entries = [Msi]::Names($Installer)
foreach ($name in 'zigame.cab', 'Icon.zigame.exe') { if (-not $entries.ContainsKey($name)) { $problems += "it has no $name in it" } }
foreach ($name in $entries.Keys) { if ($entries[$name] -ne 1) { $problems += "it has $($name -creplace '[^ -~]', '?') in it $($entries[$name]) times" } }
Stop-AtProblem

$work = Join-Path ([System.IO.Path]::GetTempPath()) "check-installer-$([guid]::NewGuid())"
try {
    $streams = (New-Item -ItemType Directory -Path (Join-Path $work 'streams')).FullName
    $files = (New-Item -ItemType Directory -Path (Join-Path $work 'files')).FullName

    # What it should hold: a name -> its SHA-256, and what stands in the rows for it.
    $wanted = [ordered]@{}
    $filled_in = @{}
    [System.IO.File]::WriteAllText((Join-Path $work $mark_name), $mark)
    foreach ($entry in @(Get-ChildItem -LiteralPath $Folder -Force) + @(Get-Item -LiteralPath (Join-Path $work $mark_name))) {
        if ($entry.PSIsContainer) { throw "$Folder has a folder in it, $($entry.Name), which this check knows nothing of" }
        $sum = [System.Security.Cryptography.MD5]::HashData([System.IO.File]::ReadAllBytes($entry.FullName))
        $wanted[$entry.Name] = Get-Digest $entry.FullName
        $filled_in["<size $($entry.Name)>"] = "$($entry.Length)"
        $filled_in["<hash $($entry.Name)>"] = (0, 4, 8, 12 | ForEach-Object { [System.BitConverter]::ToInt32($sum, $_) }) -join "`t"
        if ($entry.Name -ceq 'zigame.exe') { $filled_in['<version>'] = $entry.VersionInfo.FileVersionRaw.ToString(3) }
    }
    if (-not $wanted['zigame.exe']) { throw "$Folder has no zigame.exe" }

    # Its database, row for row. A picture is no text, so of the icons it is their names, and the pictures below.
    $has = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($table in [Msi]::Rows($Installer, 'SELECT `Name` FROM `_Tables`', $null)) {
        $query = $table[0] -ceq 'Icon' ? 'SELECT `Name` FROM `Icon`' : "SELECT * FROM ``$($table[0])``"
        $rows = [Msi]::Rows($Installer, $query, $null)
        if ($rows.Count) { # under other names the same cells would say something else
            $columns = [Msi]::Rows($Installer, "SELECT ``Number``, ``Name`` FROM ``_Columns`` WHERE ``Table`` = '$($table[0])'", $null) | Sort-Object { [int]$_[0] } | ForEach-Object { $_[1] }
            $null = $has.Add("$(Get-Line $table)`t<columns>`t$(Get-Line $columns)")
        }
        foreach ($row in $rows) {
            $line = Get-Line ($table + $row)
            if ($line -cmatch '^Property\tProductCode\t(\{[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}\})$') { $filled_in['<product code>'] = $Matches[1] }
            if (-not $has.Add($line)) { $problems += "its database has a row twice: $($line -replace '\t', ' | ')" }
        }
    }
    $should = [System.Collections.Generic.HashSet[string]]::new()
    foreach ($line in [System.IO.File]::ReadAllLines((Join-Path $PSScriptRoot 'installer.tsv'))) {
        if ($line -eq '' -or $line.StartsWith('#')) { continue }
        foreach ($name in $filled_in.Keys) { $line = $line.Replace($name, $filled_in[$name]) }
        $null = $should.Add($line)
    }
    foreach ($line in $has) { if (-not $should.Contains($line)) { $problems += "its database has a row that tools/windows/installer.tsv lacks: $($line -replace '\t', ' | ')" } }
    foreach ($line in $should) { if (-not $has.Contains($line)) { $problems += "its database lacks a row of tools/windows/installer.tsv: $($line -replace '\t', ' | ')" } }
    $count = [Msi]::WordCount($Installer)
    if ($count -ne 10) { $problems += "its summary's Word Count is $count, not 10: its files are not in its cabinet, or it asks for an administrator" }

    # Everything it keeps beside its tables: the cabinet, the icon, its summary and its signature.
    $kept = @([Msi]::Rows($Installer, 'SELECT `Name`, `Data` FROM `_Streams`', $streams) | ForEach-Object { $_[0] })
    for ($number = 0; $number -lt $kept.Count; $number++) {
        $path = Join-Path $streams "$number"
        switch -CaseSensitive -Regex ($kept[$number]) {
            '^zigame\.cab\z' { break }
            '^Icon\.zigame\.exe\z' { if ((Get-Digest $path) -ne $wanted['zigame.exe']) { $problems += "its icon is taken from another program than the release's zigame.exe" }; break }
            '^\x05(SummaryInformation|DigitalSignature|MsiDigitalSignatureEx)\z' { if (Test-Program $path) { $problems += "its $($_.Substring(1)) is a program" }; break }
            default { $problems += "it keeps $($_ -creplace '[^ -~]', '?'), which is neither its cabinet nor its icon" }
        }
    }
    foreach ($row in [Msi]::Rows($Installer, 'SELECT `Name` FROM `_Storages`', $null)) { $problems += "it has another installer in it, $($row[0])" }
    foreach ($name in 'zigame.cab', 'Icon.zigame.exe') { if ([System.Array]::IndexOf($kept, $name) -lt 0) { throw "Windows Installer does not find its $name" } }
    $cabinet = Join-Path $streams "$([System.Array]::IndexOf($kept, 'zigame.cab'))"

    # The files that it installs. A cabinet has them by the keys of the table `File`, which has their names,
    # the short one and the long one.
    $names = @{}
    foreach ($row in [Msi]::Rows($Installer, 'SELECT `File`, `FileName` FROM `File`', $null)) { $names[$row[0]] = ($row[1] -split '\|')[-1] }
    $packed = @(Get-CabinetName $cabinet)
    foreach ($key in $packed) {
        if ($key -notmatch '^[A-Za-z0-9_][A-Za-z0-9_.]*$') { throw "its cabinet has a file with the name $($key -replace '[^ -~]', '?')" }
    }
    $listed = (@($names.Keys) | Sort-Object -CaseSensitive) -join ', '
    if ((($packed | Sort-Object -CaseSensitive) -join ', ') -cne $listed) { throw "its cabinet holds $($packed -join ', '), and it installs $listed" }
    $said = & "$env:SystemRoot/System32/expand.exe" $cabinet '-F:*' $files 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0) { throw "its cabinet does not unpack: $said" }
    $held = @{}
    foreach ($key in $names.Keys) { $held[$names[$key]] = Get-Digest (Join-Path $files $key) }
    if ($held.Count -ne $names.Count) { $problems += 'it installs two files under one name' }
    foreach ($name in $wanted.Keys) {
        if (-not $held[$name]) { $problems += "it does not install $name" }
        elseif ($held[$name] -ne $wanted[$name]) { $problems += "its $name is another file than the release's" }
    }
    foreach ($name in $held.Keys) { if (-not $wanted[$name]) { $problems += "it installs $name, which the release does not have" } }
} finally { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue }

Stop-AtProblem
Write-Host "$(Split-Path -Leaf $Installer): holds $($wanted.Keys -join ', '), as the release has them, and nothing else that runs"
exit 0
