# What Microsoft Defender makes of a release's Windows files, asked before anyone can download them
# (release.yml's `windows-files` job, in every run; docs/PACKAGING.md -> "What signs a release").
#
#   pwsh tools/ci/defender.ps1 -Program zig-out/bin/zigame.exe -Zip zigame-windows-x86_64.zip
#
# GitHub's Windows machines have Defender's live protection off and both drives left out of it
# (actions/runner-images, Configure-WindowsDefender.ps1). On such a machine, which is thrown away
# afterwards, this fetches today's definitions, turns the protection on as on a person's PC and
# checks with a test file that it works. Then zigame is used as a person would: unpacked from the
# zip, `--version`, `new`, `build`, and the packaged game played. Last, Defender's own scanner reads
# every file, archives too. On any other machine Defender's settings stay as they are.
#
# When the live protection cannot be turned on, the scanner alone decides and a warning says so: it has
# the same definitions, and a check that stopped every release on such a machine would only be skipped.
# It has to find the test file then.
#
# It fails when Defender takes one of our files for malware, and names the file, what it was taken
# for and the definitions. Those change every day and can be wrong, so every failure also says how to
# try again and how to publish without this check. It works on copies, so a file that Defender deletes
# is never one to attach. tools/ci/release_defender_test.sh plays every part of Defender.
#
# Its own limits add up to 18 minutes, and release.yml gives it 25: ended from outside, it could not say
# what to do.
param(
    [Parameter(Mandatory)][string]$Program,
    [Parameter(Mandatory)][string]$Zip
)
$ErrorActionPreference = 'Stop'
# Defender's commands come from a module, which does not see the line above.
$PSDefaultParameterValues = @{ '*-Mp*:ErrorAction' = 'Stop' }
$clock = [System.Diagnostics.Stopwatch]::StartNew()

# Names of eight letters at most: Defender can name a file by its short (8.3) path.
$temp = if ($env:RUNNER_TEMP) { $env:RUNNER_TEMP } else { [System.IO.Path]::GetTempPath() }
$work = [System.IO.Path]::GetFullPath((Join-Path $temp 'defender'))
$files = Join-Path $work 'files'
$settings = Join-Path $files 'home'

$hosted = $env:RUNNER_ENVIRONMENT -eq 'github-hosted'

$started = @{}  # our programs: process id -> path
$findings = @() # what Defender takes for malware
$broken = @()   # what did not work with Defender watching
$patience = 60  # seconds left to wait for a Defender that does not answer

function Write-Annotation([string]$Kind, [string]$Title, [string]$Text) {
    Write-Host "::$Kind title=${Title}::$(($Text -replace '\s+', ' ').Trim().Replace('%', '%25'))"
}

# Fails, with what a person can do about it.
function Stop-Check([string]$Why) {
    Write-Annotation error 'The Windows files did not pass Microsoft Defender' $Why
    if ($env:GITHUB_ACTIONS) {
        $tag = if ($env:TAG -like 'v*') { $env:TAG } else { '<tag>' }
        Write-Host @"
This run attaches nothing of Windows. What to do:
  - The definitions change every day, so try again first: gh run rerun $env:GITHUB_RUN_ID --failed --repo $env:GITHUB_REPOSITORY
  - Tell Microsoft about a false alarm: https://www.microsoft.com/wdsi/filesubmission
  - Publish without this check: gh workflow run release.yml --repo $env:GITHUB_REPOSITORY --ref $tag -f tag=$tag -f defender=skip
"@
    }
    exit 1
}
trap { Write-Host $_.ScriptStackTrace; Stop-Check "The check itself broke: $($_.Exception.Message)" }

# Asks Defender something, or tells it. It restarts now and then while it is switched on or brought up
# to date, and answers nothing until it is back.
function Invoke-Defender([scriptblock]$Call) {
    while ($true) {
        try { $answer = & $Call; return $answer }
        catch [System.Management.Automation.ParameterBindingException] { throw } # this version does not know the setting
        catch {
            if ($script:patience -le 0) { throw }
            $script:patience -= 5
            Write-Host "Defender did not answer: $($_.Exception.Message)"
        }
        if ($hosted) { try { Start-Service -Name WinDefend } catch { Write-Host "its service: $($_.Exception.Message)" } }
        Start-Sleep -Seconds 5
    }
}

# Runs a program to its end, or for so many seconds. A program that Defender blocks does not start.
function Invoke-Program([string]$Path, [string[]]$Arguments, [int]$Seconds, [hashtable]$Environment = @{}) {
    $start = [System.Diagnostics.ProcessStartInfo]::new($Path)
    foreach ($argument in $Arguments) { $start.ArgumentList.Add($argument) }
    foreach ($name in $Environment.Keys) { $start.Environment[$name] = $Environment[$name] }
    $start.RedirectStandardOutput = $true
    $start.RedirectStandardError = $true
    try { $process = [System.Diagnostics.Process]::Start($start) }
    catch { return [pscustomobject]@{ Id = 0; Code = $null; Output = "it did not start: $($_.Exception.GetBaseException().Message)" } }
    $output = $process.StandardOutput.ReadToEndAsync(), $process.StandardError.ReadToEndAsync()
    if (-not $process.WaitForExit($Seconds * 1000)) {
        $process.Kill($true)
        return [pscustomobject]@{ Id = $process.Id; Code = $null; Output = "it had not ended after $Seconds s" }
    }
    # A program that it left running may hold the other end open.
    $null = [System.Threading.Tasks.Task]::WaitAll($output, 5000)
    $text = ($output | Where-Object IsCompletedSuccessfully | ForEach-Object Result) -join ''
    [pscustomobject]@{ Id = $process.Id; Code = $process.ExitCode; Output = $text.Trim() }
}

# One of our programs. Its settings and temporary files go to the folder under test too.
function Start-Ours([string]$Path, [string[]]$Arguments) {
    $what = "$(Split-Path -Leaf $Path) $($Arguments[0])"
    $run = Invoke-Program $Path $Arguments 60 @{ APPDATA = $settings; LOCALAPPDATA = $settings; TEMP = $settings; TMP = $settings }
    $started[$run.Id] = $Path
    if ($run.Code -eq 0) { Write-Host "  $what"; return }
    $script:broken += "``$what`` failed$(if ($null -ne $run.Code) { " (exit code $($run.Code))" }): $($run.Output)"
}

# What Defender's live protection recorded since this began. A file comes with its path, what a
# program did often with that program's process id alone ("behavior:_pid:4964:1118…").
function Get-NewDetection {
    $names = @{}
    foreach ($threat in Invoke-Defender { Get-MpThreat }) { $names["$($threat.ThreatID)"] = $threat.ThreatName }
    foreach ($detection in Invoke-Defender { Get-MpThreatDetection }) {
        if ($known -contains "$($detection.DetectionID)") { continue }
        $where = (@($detection.Resources) + $detection.ProcessName | Where-Object { $_ }) -join ', '
        foreach ($id in [regex]::Matches($where, 'pid:(\d+)').ForEach({ [int]$_.Groups[1].Value })) {
            if ($started[$id] -and -not $where.Contains($started[$id])) { $where += ", $($started[$id])" }
        }
        $name = $names["$($detection.ThreatID)"]
        if (-not $name) { $name = "threat $($detection.ThreatID)" }
        $path = $where.Replace('/', '\')
        [pscustomobject]@{ Name = $name; Where = $where; Ours = $path -like '*\defender\files\*'; Canary = $path -like '*\defender\canary\*' }
    }
}

# ── Defender as it is here ──────────────────────────────────────────────────────────────
function Get-State { ('RealTimeProtectionEnabled', 'BehaviorMonitorEnabled', 'IoavProtectionEnabled', 'IsTamperProtected', 'AMRunningMode' | ForEach-Object { "$_ $($status.$_)" }) -join ', ' }
try {
    $status = Invoke-Defender { Get-MpComputerStatus }
    $known = @(Invoke-Defender { Get-MpThreatDetection } | ForEach-Object { "$($_.DetectionID)" })
} catch { Stop-Check "Defender does not answer on this machine: $($_.Exception.Message)" }
# Its command-line program: the newest version it updated itself to, else the one Windows came with. Beside
# the versions there can be a link to the newest, `CurrentVersion`.
$scanner = @(Get-ChildItem -Path "$env:ProgramData/Microsoft/Windows Defender/Platform/*/MpCmdRun.exe" -ErrorAction SilentlyContinue |
        Where-Object { $_.Directory.Name -match '^\d+(\.\d+){1,3}(-|$)' } |
        Sort-Object { [version]($_.Directory.Name -replace '-.*') } -Descending) +
    @(Get-Item -LiteralPath "$env:ProgramFiles/Windows Defender/MpCmdRun.exe" -ErrorAction SilentlyContinue) | Select-Object -First 1
if (-not $scanner) { Stop-Check 'Defender has no MpCmdRun.exe on this machine' }
Write-Host "Defender $($status.AMProductVersion) as it was: $(Get-State)"

# Copied while the protection is off.
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
$null = New-Item -ItemType Directory -Path $files, $settings, (Join-Path $work 'canary')
Copy-Item -LiteralPath $Program, $Zip -Destination $files
$program_copy = Join-Path $files (Split-Path -Leaf $Program)
$zip_copy = Join-Path $files (Split-Path -Leaf $Zip)

# ── Defender as on a person's PC ────────────────────────────────────────────────────────
Write-Host '== definitions'
foreach ($source in @('-MMPC'), @()) { # straight from Microsoft, else from wherever this machine gets them
    $update = Invoke-Program $scanner.FullName (@('-SignatureUpdate') + $source) 90
    Write-Host $update.Output
    if ($update.Code -eq 0) { break }
}

$changes = @()
if ($hosted) {
    Write-Host '== live protection'
    $changes = @(
        { Set-MpPreference -DisableRealtimeMonitoring $false }
        { Set-MpPreference -DisableBehaviorMonitoring $false }
        { Set-MpPreference -DisableIOAVProtection $false }
        { Set-MpPreference -DisableScriptScanning $false }
        { Set-MpPreference -DisableArchiveScanning $false }
        # The answer to a file that is new to Microsoft, as every release is, comes from the cloud.
        { Set-MpPreference -MAPSReporting Advanced -SubmitSamplesConsent SendSafeSamples }
        { Set-MpPreference -DisableBlockAtFirstSeen $false }
        { Set-MpPreference -PUAProtection Enabled }
        # GitHub's own agent, on C:. Defender takes it for malware, and without it the job hangs
        # (actions/runner-images#15272). For the same reason only our folder loses its exclusion.
        { Add-MpPreference -ExclusionPath "$env:SystemDrive\Users\*\AppData\Local\Temp\provjobd.exe*" }
        {
            foreach ($path in (Get-MpPreference).ExclusionPath) {
                $over = $path.Replace('/', '\').TrimEnd('\') + '\'
                if ("$files\".Replace('/', '\').StartsWith($over, [System.StringComparison]::OrdinalIgnoreCase)) { Remove-MpPreference -ExclusionPath $path }
            }
        }
    )
} else {
    Write-Host "== live protection: not one of GitHub's own machines, so its settings are left alone"
}
# Defender takes a setting before it does it, and can lose one while it restarts, so it is told twice.
$live = $false
$rounds, $seconds = if ($hosted) { 2, 30 } else { 1, 1 }
for ($round = 1; $round -le $rounds -and -not $live; $round++) {
    $refused = @()
    foreach ($change in $changes) {
        try { Invoke-Defender $change } catch { $refused += $_.Exception.Message; Write-Host "refused: $($_.Exception.Message)" }
    }
    for ($i = 0; $i -lt $seconds -and -not $live; $i++) {
        if ($i) { Start-Sleep -Seconds 1 }
        $status = Invoke-Defender { Get-MpComputerStatus }
        $live = $status.RealTimeProtectionEnabled -and $status.BehaviorMonitorEnabled
    }
}
$definitions = 'definitions {0} of {1:yyyy-MM-dd HH:mm}' -f $status.AntivirusSignatureVersion, $status.AntivirusSignatureLastUpdated
Write-Host "$definitions, engine $($status.AMEngineVersion): $(Get-State)"
if ($update.Code -ne 0) { Write-Annotation warning "Defender's definitions are not today's" "They could not be fetched, so the Windows files were checked with $definitions. $($update.Output)" }

# A file that every virus scanner agrees to take for a virus (eicar.org): if it gets through, so
# would anything. In two halves, or this script would be such a file. It is written again each second,
# since the exclusion over it goes away a moment later, and by a command: PowerShell shows Defender what a
# method is called with, so that call could be refused and no file ever be there.
$off = if ($hosted) { 'It could not be turned on' } else { 'It is off on this machine' }
$tried = $false # whether Defender showed that it finds the test file
if ($hosted) {
    $canary = 'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR' + '-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'
    for ($i = 0; $i -lt 30 -and -not $tried; $i++) {
        try { Set-Content -LiteralPath (Join-Path $work 'canary/eicar.com') -Value $canary -NoNewline -Encoding ascii } catch { Write-Host "the test file: $($_.Exception.Message)" }
        if (-not $live) { break } # it is there for the scanner
        Start-Sleep -Seconds 1
        $caught = Get-NewDetection | Where-Object Canary | Select-Object -First 1
        if ($caught) { $tried = $true; Write-Host "it caught the test file: $($caught.Name)" }
    }
    if ($live -and -not $tried) { $live = $false; $off = 'It says that it is on, and let a virus test file through' }
    # What is new to Defender, as every release is, Microsoft's servers judge.
    $cloud = Invoke-Program $scanner.FullName @('-ValidateMapsConnection') 30
    if ($cloud.Code -ne 0) { Write-Annotation warning "Defender could not ask Microsoft's servers" "They judge what is new, as every release is, so people can still see a warning that this check did not. $($cloud.Output)" }
}
if (-not $live) {
    Write-Annotation warning "Defender's live protection did not watch the Windows files" "$off, so only its scanner looked at them ($(Get-State)). $(($refused | Select-Object -Unique) -join ' ')"
}

# ── A person downloads zigame, makes a game and plays it ────────────────────────────────
Write-Host '== started'
try {
    # What came from the internet is marked so, and what is unpacked from it, and Defender looks harder at it.
    function Set-Downloaded([string]$Path) { if ($IsWindows) { Set-Content -LiteralPath $Path -Stream Zone.Identifier -Value "[ZoneTransfer]`r`nZoneId=3" } }
    Set-Downloaded $program_copy
    Set-Downloaded $zip_copy
    $unpacked = Join-Path $files 'unpacked'
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zip_copy, $unpacked)
    $zigame = [System.IO.Path]::GetFullPath((Join-Path $unpacked 'zigame/zigame.exe'))
    Set-Downloaded $zigame
    Start-Ours $program_copy @('--version')
    Start-Ours $zigame @('--version')
    Start-Ours $zigame @('new', (Join-Path $files 'project'), '--template', 'platformer', '--name', 'Smoke')
    Start-Ours $zigame @('build', (Join-Path $files 'project'), '--out', (Join-Path $files 'dist'))
    Start-Ours ([System.IO.Path]::GetFullPath((Join-Path $files 'dist/Smoke/Smoke.exe'))) @('--headless', '--seconds', '2')
} catch { $broken += "the zip could not be used: $($_.Exception.GetBaseException().Message)" }
$ended = $clock.Elapsed.TotalSeconds

# ── Defender's scanner reads every file, and changes none ───────────────────────────────
# It ignores exclusions and opens archives, and finds the test file if that is still there. Now and then it
# fails for no reason, with the exit code of a find.
Write-Host '== scanned'
$scanned = $false
for ($try = 1; $try -le 2 -and -not $scanned; $try++) {
    if ($try -gt 1) { Start-Sleep -Seconds 10 }
    $scan = Invoke-Program $scanner.FullName @('-Scan', '-ScanType', '3', '-File', $work, '-DisableRemediation') 120
    Write-Host $scan.Output
    $scanned = $scan.Code -eq 0
    $name = $null
    foreach ($line in $scan.Output -split '\r?\n') {
        if ($line -match '^Threat\s+:\s*(.+?)\s*$') { $name = $Matches[1]; $scanned = $true }
        elseif ($name -and $line -match '^\s+\w+\s+:\s*(.+?)\s*$') {
            if ($Matches[1].Replace('/', '\') -like '*\defender\canary\*') { $tried = $true } else { $findings += "$name in $($Matches[1])" }
        }
    }
}

# ── What the live protection recorded ───────────────────────────────────────────────────
# What a program did is judged some seconds later, partly by Microsoft's servers.
$wait = [math]::Ceiling(15 - ($clock.Elapsed.TotalSeconds - $ended))
if ($wait -gt 0) { Start-Sleep -Seconds $wait }
foreach ($detection in Get-NewDetection) {
    if ($detection.Ours) { $findings += "$($detection.Name) in $($detection.Where) (live protection)" }
    elseif ($detection.Canary) { $tried = $true }
    else {
        Write-Annotation notice 'Defender recorded something else' "$($detection.Name) in $($detection.Where): none of the files to attach"
    }
}

$seconds = [math]::Round($clock.Elapsed.TotalSeconds)
if ($findings) {
    foreach ($finding in $findings | Select-Object -Unique) { Write-Annotation error 'Microsoft Defender takes a Windows file for malware' "$finding, by $definitions" }
    foreach ($line in $broken) { Write-Host $line }
    Stop-Check "Defender takes them for malware ($definitions)"
}
if ($broken) { Stop-Check "With Defender watching ($definitions), which recorded nothing: $($broken -join '; ')" }
if (-not $scanned) { Stop-Check "Defender's scanner failed twice ($definitions): $($scan.Output)" }
if ($hosted -and -not $tried) { Stop-Check "Defender's live protection is off here and its scanner missed the test file too, so nothing looked at the Windows files ($definitions)" }
$passed = "Microsoft Defender found nothing in ``$(Split-Path -Leaf $Program)``, ``$(Split-Path -Leaf $Zip)`` and a game packaged with them: $definitions, live protection $(if ($live) { 'on' } else { 'off' })"
Write-Host "$passed ($seconds s)"
if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "$passed." }
