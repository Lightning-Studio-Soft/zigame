# Rehearse the signing of a release's Windows files on one of GitHub's machines, without the account: release.yml's
# `rehearsal-windows` job, in every trial (docs/PACKAGING.md -> "What signs a release").
#
#   pwsh tools/windows/sign_rehearsal.ps1 -Folder <the unsigned files> -Files <those to sign, a comma between>
#
# A certificate of the moment, trusted on this machine, takes the place of Microsoft's service; everything
# else is a release's own: the files, the list of what is signed, signtool, Microsoft's timestamps, the check
# after it, the zip. Then:
#   - the check has to refuse what is wrong: no signature, no timestamp, another publisher, a changed byte, and a
#     program that nobody signed, beside the others or in the zip;
#   - a game packaged by the signed zigame has to be, byte for byte, the one that the unsigned zigame packages,
#     name the publisher nowhere, and play;
#   - a person who signs their own games signs that game, and it plays;
#   - after all that the signed programs have to be as they were signed: nothing writes into them;
#   - the look into the installer has to pass it, and to refuse it when it holds another program than the release
#     or was changed to do more;
#   - the signed installer has to install a zigame that starts, and take it away again.
#
# Only for a machine that GitHub throws away: the certificates stay trusted there.
param(
    [Parameter(Mandatory)][string]$Folder,
    [Parameter(Mandatory)][string]$Files
)
$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
function Stop-Rehearsal([string]$Why) { Write-Host "::error title=Signing the Windows files does not work::$(($Why -replace '\s+', ' ').Trim().Replace('%', '%25'))"; exit 1 }
trap { Write-Host $_.ScriptStackTrace; Stop-Rehearsal $_.Exception.Message }
if ($env:RUNNER_ENVIRONMENT -ne 'github-hosted' -or -not $IsWindows) {
    Write-Host "tools/windows/sign_rehearsal.ps1: only on one of GitHub's own Windows machines: it trusts certificates made here"
    exit 2
}
$publisher = 'zigame rehearsal'
$person = 'A person who signs their games'
$timestamps = 'http://timestamp.acs.microsoft.com'
$work = Join-Path $env:RUNNER_TEMP 'rehearsal'
$null = New-Item -ItemType Directory -Force -Path $work
$Folder = (Resolve-Path -LiteralPath $Folder).Path
$signtool = Get-ChildItem -Path "${env:ProgramFiles(x86)}/Windows Kits/10/bin/*/x64/signtool.exe" |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1

function New-Publisher([string]$Name) {
    $certificate = New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=$Name" -CertStoreLocation Cert:\CurrentUser\My -NotAfter (Get-Date).AddDays(3)
    $store = [System.Security.Cryptography.X509Certificates.X509Store]::new('Root', 'LocalMachine')
    $store.Open('ReadWrite')
    $store.Add([System.Security.Cryptography.X509Certificates.X509Certificate2]::new($certificate.RawData))
    $store.Close()
    $certificate.Thumbprint
}
function Invoke-Sign([string]$Thumbprint, [string[]]$Paths, [switch]$NoTimestamp) {
    $stamp = $NoTimestamp ? @() : @('/tr', $timestamps, '/td', 'SHA256')
    foreach ($wait in 5, 20, 60, 0) { # the timestamps come over the network
        $said = & $signtool.FullName sign /fd SHA256 /sha1 $Thumbprint @stamp $Paths 2>&1 | Out-String
        if ($LASTEXITCODE -eq 0) { return }
        if ($wait) { Write-Host "signtool failed, again in $wait s: $said"; Start-Sleep -Seconds $wait }
    }
    throw "signtool did not sign: $said"
}
# The release's own check, in a process of its own, so that what it refuses here is no error of this run.
function Test-Signed([string]$Where, [string]$By = $publisher) {
    $script:said = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'check_signed.ps1') -Folder $Where -Publisher $By 2>&1 | Out-String
    $passed = $LASTEXITCODE -eq 0
    Write-Host ($script:said.Trim() -replace '(?m)^', '  | ' -replace '::error', 'error')
    $passed
}
function Assert-Refused([string]$What, [string]$Words, [string]$Where, [string]$By = $publisher) {
    Write-Host "== refused: $What"
    if (Test-Signed $Where $By) { throw "the check let through $What" }
    if (-not $said.Contains($Words)) { throw "the check refused $What for another reason than `"$Words`"" }
}
# And what looks into the installer, the same way.
function Test-Installer([string]$Path, [string]$Holds) {
    $script:said = & pwsh -NoProfile -File (Join-Path $PSScriptRoot 'check_installer.ps1') -Installer $Path -Folder $Holds 2>&1 | Out-String
    $passed = $LASTEXITCODE -eq 0
    Write-Host ($script:said.Trim() -replace '(?m)^', '  | ' -replace '::error', 'error')
    $passed
}
function Assert-InstallerRefused([string]$What, [string]$Words, [string]$Path, [string]$Holds) {
    Write-Host "== refused: $What"
    if (Test-Installer $Path $Holds) { throw "the check let through $What" }
    if (-not $said.Contains($Words)) { throw "the check refused $What for another reason than `"$Words`"" }
}
# A copy of the installer with rows changed, and with a program more in it, as an icon or under a name of its own.
function Edit-Installer([string]$Path, [string]$Name, [string[]]$Queries, [string]$Program, [int]$WordCount, [string]$Stream) {
    function Use-Member($Object, [string]$Member, [string]$Kind, [object[]]$Values) {
        $bare = [object[]]::new($Values.Count)
        for ($at = 0; $at -lt $Values.Count; $at++) { $bare[$at] = $Values[$at].psobject.BaseObject }
        $Object.GetType().InvokeMember($Member, $Kind, $null, $Object, $bare)
    }
    $to = Join-Path $work "$Name.msi"
    Copy-Item -LiteralPath $Path -Destination $to
    $windows_installer = New-Object -ComObject WindowsInstaller.Installer
    $database = Use-Member $windows_installer 'OpenDatabase' 'InvokeMethod' @($to, 1) # written at Commit
    foreach ($query in $Queries) {
        $view = Use-Member $database 'OpenView' 'InvokeMethod' @($query)
        $null = Use-Member $view 'Execute' 'InvokeMethod' @()
        $null = Use-Member $view 'Close' 'InvokeMethod' @()
    }
    if ($Program) {
        $record = Use-Member $windows_installer 'CreateRecord' 'InvokeMethod' @(2)
        $null = Use-Member $record 'StringData' 'SetProperty' @(1, ($Stream ? $Stream : "Icon.$(Split-Path -Leaf $Program)"))
        $null = Use-Member $record 'SetStream' 'InvokeMethod' @(2, $Program)
        $view = Use-Member $database 'OpenView' 'InvokeMethod' @('SELECT `Name`, `Data` FROM `_Streams`')
        $null = Use-Member $view 'Execute' 'InvokeMethod' @()
        $null = Use-Member $view 'Modify' 'InvokeMethod' @(3, $record) # msiViewModifyAssign
        $null = Use-Member $view 'Close' 'InvokeMethod' @()
    }
    if ($WordCount) {
        $summary = Use-Member $database 'SummaryInformation' 'GetProperty' @(1)
        $null = Use-Member $summary 'Property' 'SetProperty' @(15, $WordCount)
        $null = Use-Member $summary 'Persist' 'InvokeMethod' @()
    }
    $null = Use-Member $database 'Commit' 'InvokeMethod' @()
    # The file stays open until every one of these is gone.
    foreach ($object in $record, $summary, $view, $database, $windows_installer) { if ($object) { $null = [System.Runtime.InteropServices.Marshal]::FinalReleaseComObject($object) } }
    [System.GC]::Collect(); [System.GC]::WaitForPendingFinalizers()
    $to
}
# And one with a second stream of a name that it has. No tool of Windows' makes that: the stream comes in under another
# name of that length, and in the file that one is then written over.
function Add-SecondStream([string]$Path, [string]$Name, [string]$Program, [string]$Stream, [string]$Stands, [string]$Becomes) {
    $to = Edit-Installer $Path $Name @() $Program 0 $Stream
    $latin = [System.Text.Encoding]::Latin1
    $old, $new = $Stands, $Becomes | ForEach-Object { $latin.GetString([System.Text.Encoding]::Unicode.GetBytes("$_`0")) }
    $before = $latin.GetString([System.IO.File]::ReadAllBytes($to))
    $after = $before.Replace($old, $new)
    if ([string]::Equals($after, $before)) { throw "$to has no stream $Stream" }
    [System.IO.File]::WriteAllBytes($to, $latin.GetBytes($after))
    $to
}
function Copy-Files([string]$Name) {
    $to = Join-Path $work $Name
    Copy-Item -LiteralPath $Folder -Destination $to -Recurse
    $to
}
# Runs a program to its end; a game is a window program, for which PowerShell does not wait by itself.
function Invoke-Program([string]$Path, [string[]]$Arguments) {
    $start = [System.Diagnostics.ProcessStartInfo]::new($Path)
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    $process = [System.Diagnostics.Process]::Start($start)
    $output = $process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit(300000)) { $process.Kill($true); throw "$Path $Arguments had not ended after 300 s" }
    $text = "$($output[0].Result)$($output[1].Result)".Trim()
    if ($process.ExitCode -ne 0) { throw "$Path $Arguments failed ($($process.ExitCode)): $text" }
    Write-Host "  $(Split-Path -Leaf $Path) $($Arguments[0]): $(($text -split '\r?\n')[0])"
}

Write-Host '== a certificate of the moment, trusted on this machine'
$certificate = New-Publisher $publisher
$unsigned = Copy-Files 'unsigned'
$named = @($Files -split ',')
if ($named | Where-Object { -not (Test-Path -LiteralPath $_) }) { throw "a file to sign is not there: $Files" }

Assert-Refused 'files that nobody signed' 'NotSigned' $unsigned
$bare = Copy-Files 'bare'
Invoke-Sign $certificate @(Join-Path $bare 'zigame/zigame.exe') -NoTimestamp
Assert-Refused 'a signature without a timestamp' 'zigame/zigame.exe: its signature has no timestamp' $bare

Write-Host '== signed'
Invoke-Sign $certificate $named
if (-not (Test-Signed $Folder)) { throw 'what was just signed does not pass the check' }

Assert-Refused 'another publisher' "it is signed by $publisher, not by Somebody Else" $Folder 'Somebody Else'
$changed = Copy-Files 'changed'
$stream = [System.IO.File]::Open((Join-Path $changed 'zigame/zigame.exe'), 'Open', 'ReadWrite')
$null = $stream.Seek(-200000, 'End'); $byte = $stream.ReadByte(); $null = $stream.Seek(-1, 'Current'); $stream.WriteByte($byte -bxor 1); $stream.Dispose()
Assert-Refused 'a byte that changed after signing' 'HashMismatch' $changed
$more = Copy-Files 'more'
Copy-Item -LiteralPath (Join-Path $unsigned 'zigame/zigame.exe') -Destination (Join-Path $more 'zigame/new.dll')
Assert-Refused 'a new library that nobody signed' 'zigame/new.dll: the list tools/windows/signed.txt does not name it' $more
$in_zip = Join-Path $work 'in-zip'
$null = New-Item -ItemType Directory -Path $in_zip
[System.IO.Compression.ZipFile]::CreateFromDirectory((Join-Path $unsigned 'zigame'), (Join-Path $in_zip 'zigame-windows-x86_64.zip'), 'Fastest', $true)
Assert-Refused 'a program in the zip that nobody signed' 'zigame-windows-x86_64.zip -> zigame/zigame.exe: Windows does not believe its signature: NotSigned' $in_zip

Write-Host '== the zip, made again by the signed runtime'
Invoke-Program (Join-Path $Folder 'zigame-windows-x86_64.exe') @('runtimes', 'bundle', '--signed', (Join-Path $Folder 'zigame'), '--out', $Folder)
if (-not (Test-Signed $Folder)) { throw 'the zip of the signed files does not pass the check' }
$download = Join-Path $work 'download'
[System.IO.Compression.ZipFile]::ExtractToDirectory((Join-Path $Folder 'zigame-windows-x86_64.zip'), $download)

Write-Host '== a game packaged by the signed zigame, and by the same one unsigned'
$project = Join-Path $work 'project'
$zigames = @{ signed = Join-Path $download 'zigame/zigame.exe'; unsigned = Join-Path $unsigned 'zigame/zigame.exe' }
Invoke-Program $zigames.signed @('--version')
Invoke-Program $zigames.unsigned @('new', $project, '--template', 'platformer', '--name', 'Smoke')
foreach ($kind in 'unsigned', 'signed') { Invoke-Program $zigames[$kind] @('build', $project, '--single-file', '--out', (Join-Path $work "dist-$kind")) }
foreach ($game in 'Smoke/Smoke.exe', 'Smoke-single/Smoke.exe') {
    $path = Join-Path $work "dist-signed/$game"
    $signature = Get-AuthenticodeSignature -LiteralPath $path
    if ($signature.Status -ne 'NotSigned') { throw "$game, packaged by a signed zigame, has a signature: $($signature.Status), $($signature.SignerCertificate.Subject)" }
    if ([System.Text.Encoding]::Latin1.GetString([System.IO.File]::ReadAllBytes($path)).Contains($publisher)) { throw "$game still has $publisher in it" }
    if ((Get-FileHash -LiteralPath $path).Hash -ne (Get-FileHash -LiteralPath (Join-Path $work "dist-unsigned/$game")).Hash) { throw "$game is another file when the zigame that packages it is signed" }
    Write-Host "  ${game}: not signed, and the same file either way"
    Invoke-Program $path @('--headless', '--seconds', '2')
}

Write-Host '== the same game, signed by the person who made it'
$theirs = New-Publisher $person
Invoke-Program $zigames.signed @('signing', 'set', "{`"windows`":{`"thumbprint`":`"$theirs`",`"timestamp_url`":`"$timestamps`"}}")
Invoke-Program $zigames.signed @('build', $project, '--single-file', '--out', (Join-Path $work 'dist-theirs'))
foreach ($game in 'Smoke/Smoke.exe', 'Smoke-single/Smoke.exe') {
    $path = Join-Path $work "dist-theirs/$game"
    $signature = Get-AuthenticodeSignature -LiteralPath $path
    $signer = $signature.SignerCertificate ? $signature.SignerCertificate.GetNameInfo('SimpleName', $false) : 'nobody'
    if ($signature.Status -ne 'Valid' -or $signer -cne $person) { throw "$game is signed by $signer ($($signature.Status)), not by $person" }
    Write-Host "  ${game}: signed by $signer"
    Invoke-Program $path @('--headless', '--seconds', '2')
}

Write-Host '== the signed programs, after they were used'
if (-not (Test-Signed $Folder)) { throw 'a signed program was written to when it ran' }
if (-not (Get-AuthenticodeSignature -LiteralPath $zigames.signed).Status.Equals([System.Management.Automation.SignatureStatus]::Valid)) { throw 'the downloaded zigame was written to when it ran' }

# A pre-release has no installer.
$installer = Join-Path $Folder 'zigame-windows-x86_64.msi'
if (Test-Path -LiteralPath $installer) {
    # A trial makes it of the unsigned files, so those are what it has to hold.
    $holds = Join-Path $unsigned 'zigame'
    Write-Host '== the signed installer, looked into'
    if (-not (Test-Installer $installer $holds)) { throw 'the installer does not hold the files it was made of' }
    Assert-InstallerRefused 'an installer with a program that nobody signed' "its zigame.exe is another file than the release's" $installer (Join-Path $Folder 'zigame')
    $program = "$env:SystemRoot\System32\where.exe"
    Assert-InstallerRefused 'an installer with a program more' 'it keeps Icon.where.exe, which is neither its cabinet nor its icon' (Edit-Installer $installer 'program' @() $program) $holds
    # A second stream of one name: in Windows Installer's own spelling, two letters to a character, and in plain letters.
    foreach ($case in @(
            @('cabinet-twice', 'its cabinet twice', 'zigame.cab', 'zigame.cbb', "`u{433d}`u{412a}`u{4230}`u{41be}`u{4165}", "`u{433d}`u{412a}`u{4230}`u{41be}`u{4164}"),
            @('cabinet-plain', 'its cabinet in two spellings', 'zigame.cab', '----------', '----------', 'zigame.cab'),
            @('icon-twice', 'its icon twice', 'Icon.zigame.exe', 'Icon.zigame.exf', "`u{4192}`u{4472}`u{477e}`u{42ac}`u{4424}`u{47a8}`u{46e8}`u{4829}", "`u{4192}`u{4472}`u{477e}`u{42ac}`u{4424}`u{47a8}`u{46e8}`u{4828}"),
            @('icon-plain', 'its icon in two spellings', 'Icon.zigame.exe', '---------------', '---------------', 'Icon.zigame.exe'))) {
        Assert-InstallerRefused "an installer with $($case[1])" "it has $($case[2]) in it 2 times" (Add-SecondStream $installer $case[0] $program $case[3] $case[4] $case[5]) $holds
    }
    # Its database: each of these changes what it does on a person's machine, and nothing about its files.
    $more = 'its database has a row that tools/windows/installer.tsv lacks'
    foreach ($case in @(
            @('step', 'a step of its own', "${more}: CustomAction | Step |", 'INSERT INTO `CustomAction` (`Action`, `Type`, `Source`, `Target`) VALUES (''Step'', 34, ''INSTALLDIR'', ''where.exe'')'),
            @('restart', 'a restart at the end', "${more}: InstallExecuteSequence | ForceReboot |", 'INSERT INTO `InstallExecuteSequence` (`Action`, `Sequence`) VALUES (''ForceReboot'', 6700)'),
            @('elsewhere', 'a shortcut that starts what lies elsewhere', "${more}: Property | INSTALLDIR |", 'INSERT INTO `Property` (`Property`, `Value`) VALUES (''INSTALLDIR'', ''C:\elsewhere\'')'),
            @('shortcut', 'a shortcut that says more', "${more}: Shortcut | StartMenuShortcut |", 'UPDATE `Shortcut` SET `Arguments` = ''more'''),
            @('startup', 'a shortcut that starts at every sign-in', "${more}: Shortcut | StartMenuShortcut | StartupFolder |", 'UPDATE `Shortcut` SET `Directory_` = ''StartupFolder'''),
            @('beside', 'a program that is taken from beside it', "${more}: File | zigame.exe |", 'UPDATE `File` SET `Attributes` = 8704 WHERE `File` = ''zigame.exe'''),
            @('removes', 'other files to remove', "${more}: RemoveFile | More |", 'INSERT INTO `RemoveFile` (`FileKey`, `Component_`, `FileName`, `DirProperty`, `InstallMode`) VALUES (''More'', ''Program'', ''*.*'', ''PersonalFolder'', 1)'),
            @('replaces', 'another product to replace', "${more}: Upgrade | {11111111-1111-1111-1111-111111111111} |", 'INSERT INTO `Upgrade` (`UpgradeCode`, `VersionMin`, `Attributes`, `ActionProperty`) VALUES (''{11111111-1111-1111-1111-111111111111}'', ''0.0.1'', 1, ''OTHER'')'),
            @('version', 'another version than its zigame.exe', "${more}: Property | ProductVersion | 99.0.0", 'UPDATE `Property` SET `Value` = ''99.0.0'' WHERE `Property` = ''ProductVersion'''),
            @('columns', 'the same cells under other names', "${more}: Media | <columns> | DiskId | LastSequence | Cabinet |", 'DROP TABLE `Media`',
                'CREATE TABLE `Media` (`DiskId` SHORT NOT NULL, `LastSequence` LONG NOT NULL, `Cabinet` CHAR(64), `DiskPrompt` CHAR(255), `VolumeLabel` CHAR(32), `Source` CHAR(72) PRIMARY KEY `DiskId`)',
                'INSERT INTO `Media` (`DiskId`, `LastSequence`, `DiskPrompt`) VALUES (1, 4, ''#zigame.cab'')'),
            @('no-cabinet', 'no cabinet', 'it has no zigame.cab in it', 'DELETE FROM `_Streams` WHERE `Name` = ''zigame.cab'''),
            @('no-icon', 'no icon', 'it has no Icon.zigame.exe in it', 'DELETE FROM `_Streams` WHERE `Name` = ''Icon.zigame.exe'''),
            @('lacks', 'less than it should have', 'its database lacks a row of tools/windows/installer.tsv: RemoveFile |', 'DELETE FROM `RemoveFile`'))) {
        Assert-InstallerRefused "an installer with $($case[1])" $case[2] (Edit-Installer $installer $case[0] $case[3..($case.Count - 1)]) $holds
    }
    Assert-InstallerRefused 'an installer whose files are not in its cabinet' "its summary's Word Count is 8, not 10" (Edit-Installer $installer 'count' @() '' 8) $holds

    Write-Host '== the signed installer, used'
    $installed = Join-Path $env:LOCALAPPDATA 'Programs/zigame/zigame.exe'
    Invoke-Program "$env:SystemRoot/System32/msiexec.exe" @('/i', $installer, '/qn', '/norestart')
    Invoke-Program $installed @('--version')
    Invoke-Program "$env:SystemRoot/System32/msiexec.exe" @('/x', $installer, '/qn', '/norestart')
    if (Test-Path -LiteralPath $installed) { throw "$installed is still there after it was uninstalled" }
}
Write-Host 'signing the Windows files works on this machine'
exit 0
