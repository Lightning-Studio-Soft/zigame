# What Microsoft Defender makes of a release's Windows files, asked before anyone can download them
# (release.yml's runtime job, in every run; docs/PACKAGING.md -> "What signs a release").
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
# It fails when Defender takes one of our files for malware, and names the file, what it was taken
# for and the definitions. Those change every day and can be wrong, so it also says how to publish
# without this check. It works on copies, so a file that Defender deletes is never one to attach.
# tools/ci/release_defender_test.sh plays every part of Defender.
param(
    [Parameter(Mandatory)][string]$Program,
    [Parameter(Mandatory)][string]$Zip
)
$ErrorActionPreference = 'Stop'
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
    foreach ($threat in Get-MpThreat) { $names["$($threat.ThreatID)"] = $threat.ThreatName }
    foreach ($detection in Get-MpThreatDetection) {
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
try {
    $status = Get-MpComputerStatus
    $known = @(Get-MpThreatDetection | ForEach-Object { "$($_.DetectionID)" })
} catch { Stop-Check "Defender does not answer on this machine: $($_.Exception.Message)" }
# Its command-line program: the newest version it updated itself to, else the one Windows came with.
$scanner = @(Get-ChildItem -Path "$env:ProgramData/Microsoft/Windows Defender/Platform/*/MpCmdRun.exe" -ErrorAction SilentlyContinue |
        Sort-Object { [version]($_.Directory.Name -replace '-.*') } -Descending) +
    @(Get-Item -LiteralPath "$env:ProgramFiles/Windows Defender/MpCmdRun.exe" -ErrorAction SilentlyContinue) | Select-Object -First 1
if (-not $scanner) { Stop-Check 'Defender has no MpCmdRun.exe on this machine' }

# Copied while the protection is off.
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
$null = New-Item -ItemType Directory -Path $files, $settings, (Join-Path $work 'canary')
Copy-Item -LiteralPath $Program, $Zip -Destination $files
$program_copy = Join-Path $files (Split-Path -Leaf $Program)
$zip_copy = Join-Path $files (Split-Path -Leaf $Zip)

# ── Defender as on a person's PC ────────────────────────────────────────────────────────
Write-Host '== definitions'
$update = Invoke-Program $scanner.FullName @('-SignatureUpdate', '-MMPC') 90
Write-Host $update.Output

$refused = @()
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
    foreach ($change in $changes) {
        try { & $change } catch { $refused += $_.Exception.Message; Write-Host "refused: $($_.Exception.Message)" }
    }
} else {
    Write-Host "== live protection: not one of GitHub's own machines, so its settings are left alone"
}
# Defender takes a moment to do what it was told.
for ($i = 0; $i -lt 30; $i++) {
    $status = Get-MpComputerStatus
    $live = $status.RealTimeProtectionEnabled -and $status.BehaviorMonitorEnabled
    if ($live -or -not $hosted) { break }
    Start-Sleep -Seconds 1
}
$definitions = 'definitions {0} of {1:yyyy-MM-dd HH:mm}' -f $status.AntivirusSignatureVersion, $status.AntivirusSignatureLastUpdated
Write-Host "$definitions, engine $($status.AMEngineVersion), mode $($status.AMRunningMode), live protection $($status.RealTimeProtectionEnabled), behaviour monitoring $($status.BehaviorMonitorEnabled)"
if ($update.Code -ne 0) { Write-Annotation warning "Defender's definitions are not today's" "They could not be fetched, so the Windows files were checked with $definitions. $($update.Output)" }

# A file that every virus scanner agrees to take for a virus (eicar.org): if it gets through, so
# would anything. In two halves, or this script would be such a file.
if ($live -and $hosted) {
    $canary = 'X5O!P%@AP[4\PZX54(P^)7CC)7}$EICAR' + '-STANDARD-ANTIVIRUS-TEST-FILE!$H+H*'
    try { [System.IO.File]::WriteAllText((Join-Path $work 'canary/eicar.com'), $canary) } catch { Write-Host "the test file: $($_.Exception.Message)" }
    $live = $false
    for ($i = 0; $i -lt 20 -and -not $live; $i++) {
        $caught = Get-NewDetection | Where-Object Canary | Select-Object -First 1
        if ($caught) { $live = $true; Write-Host "it caught the test file: $($caught.Name)" } else { Start-Sleep -Seconds 1 }
    }
    if (-not $live) { $refused += 'it says that it is on, and let a virus test file through' }
}
if (-not $live) {
    Write-Annotation warning "Defender's live protection did not watch the Windows files" "It could not be turned on here, so only its scanner looked at them (mode $($status.AMRunningMode)). $(($refused | Select-Object -Unique) -join '; ')"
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
# It ignores exclusions and opens archives. Now and then it fails for no reason, with the exit code of a find.
Write-Host '== scanned'
$scanned = $false
for ($try = 1; $try -le 2 -and -not $scanned; $try++) {
    $scan = Invoke-Program $scanner.FullName @('-Scan', '-ScanType', '3', '-File', $files, '-DisableRemediation') 120
    Write-Host $scan.Output
    $scanned = $scan.Code -eq 0
    $name = $null
    foreach ($line in $scan.Output -split '\r?\n') {
        if ($line -match '^Threat\s+:\s*(.+?)\s*$') { $name = $Matches[1]; $scanned = $true }
        elseif ($name -and $line -match '^\s+\w+\s+:\s*(.+?)\s*$') { $findings += "$name in $($Matches[1])" }
    }
}

# ── What the live protection recorded ───────────────────────────────────────────────────
# What a program did is judged some seconds later, partly by Microsoft's servers.
$wait = [math]::Ceiling(15 - ($clock.Elapsed.TotalSeconds - $ended))
if ($wait -gt 0) { Start-Sleep -Seconds $wait }
foreach ($detection in Get-NewDetection) {
    if ($detection.Ours) { $findings += "$($detection.Name) in $($detection.Where) (live protection)" }
    elseif (-not $detection.Canary) {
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
$passed = "Microsoft Defender found nothing in ``$(Split-Path -Leaf $Program)``, ``$(Split-Path -Leaf $Zip)`` and a game packaged with them: $definitions, live protection $(if ($live) { 'on' } else { 'off' })"
Write-Host "$passed ($seconds s)"
if ($env:GITHUB_STEP_SUMMARY) { Add-Content -LiteralPath $env:GITHUB_STEP_SUMMARY -Value "$passed." }
