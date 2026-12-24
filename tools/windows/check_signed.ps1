# After a release's Windows files were signed, look at them (docs/PACKAGING.md -> "What signs a release"):
#
#   pwsh tools/windows/check_signed.ps1 -Folder <the files> -Publisher 'Lightning Studio LLC'
#
# Every program in the folder is looked at, those inside a zip too, and an installer. It goes by the files and
# never by what was asked to be signed, so a program that nobody signed is found. Each has to be on the
# list tools/windows/signed.txt, and Windows has to believe its signature by itself: `signtool verify /pa
# /all` and Get-AuthenticodeSignature. A program of ours has to name the publisher and carry a timestamp of
# Microsoft's. The certificates live three days, and a signature without a timestamp ends with them. Somebody
# else's program has to be signed by the publisher that the list names.
#
# It changes nothing. What is wrong is an error a line, and then the job fails, before anything is attached.
param(
    [Parameter(Mandatory)][string]$Folder,
    [Parameter(Mandatory)][string]$Publisher
)
$ErrorActionPreference = 'Stop'
$problems = @()
trap { Write-Host $_.ScriptStackTrace; Write-Host "::error title=The Windows files are not signed as they should be::The check itself broke: $($_.Exception.Message)"; exit 1 }

$signtool = Get-ChildItem -Path "${env:ProgramFiles(x86)}/Windows Kits/10/bin/*/x64/signtool.exe" |
    Sort-Object { [version]$_.Directory.Parent.Name } -Descending | Select-Object -First 1
if (-not $signtool) { throw 'this machine has no signtool.exe (Windows SDK)' }

# The list: a path -> who signs it.
$publishers = @{}
foreach ($line in Get-Content -LiteralPath (Join-Path $PSScriptRoot 'signed.txt')) {
    if ($line -match '^\s*(#|$)') { continue }
    $path, $by = $line.TrimEnd() -split ' by ', 2
    $publishers[$path] = $by ? $by : $Publisher
}

# Every program under a folder and in the zips there, told by its first bytes.
$unpacked = @()
function Get-Program([string]$Root, [string]$Shown) {
    foreach ($file in Get-ChildItem -LiteralPath $Root -File -Recurse -Force) {
        $path = [System.IO.Path]::GetRelativePath($Root, $file.FullName).Replace('\', '/')
        $stream = $file.OpenRead()
        try { $head = [byte[]]::new(8); $null = $stream.Read($head, 0, 8) } finally { $stream.Dispose() }
        $start = [System.Convert]::ToHexString($head)
        if ($start.StartsWith('504B0304')) {
            $inside = Join-Path ([System.IO.Path]::GetTempPath()) "check-signed-$([guid]::NewGuid())"
            $script:unpacked += $inside
            [System.IO.Compression.ZipFile]::ExtractToDirectory($file.FullName, $inside)
            Get-Program $inside "$Shown$path -> "
        } elseif ($start.StartsWith('4D5A') -or $start -eq 'D0CF11E0A1B11AE1') {
            [pscustomobject]@{ File = $file.FullName; Path = $path; Shown = "$Shown$path" }
        }
    }
}

try {
    $programs = @(Get-Program (Resolve-Path -LiteralPath $Folder).Path '')
    if (-not $programs) { throw "there is no program in $Folder" }
    foreach ($program in $programs) {
        $wrong = @()
        $wanted = $publishers[$program.Path]
        if (-not $wanted) { $wrong += 'the list tools/windows/signed.txt does not name it' }
        $signature = Get-AuthenticodeSignature -LiteralPath $program.File
        $signer = $signature.SignerCertificate ? $signature.SignerCertificate.GetNameInfo('SimpleName', $false) : 'nobody'
        $time = $signature.TimeStamperCertificate ? $signature.TimeStamperCertificate.GetNameInfo('SimpleName', $false) : ''
        if ($signature.Status -ne 'Valid') { $wrong += "Windows does not believe its signature: $($signature.Status), $($signature.StatusMessage)" }
        # A file of Windows' own can be signed in a catalog, which does not travel with it.
        elseif ($signature.SignatureType -ne 'Authenticode') { $wrong += "its signature is not in the file ($($signature.SignatureType))" }
        if ($wanted -and $signer -cne $wanted) { $wrong += "it is signed by $signer, not by $wanted" }
        if (-not $time) { $wrong += 'its signature has no timestamp, so it ends with its certificate' }
        elseif ($wanted -ceq $Publisher -and $time -notlike 'Microsoft *') { $wrong += "its timestamp is of $time, not of Microsoft" }

        $said = & $signtool.FullName verify /pa /all /v $program.File 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { $wrong += "signtool verify failed ($LASTEXITCODE): $((($said -split '\r?\n') -match 'Error') -join ' ')" }
        elseif ($wanted -ceq $Publisher -and $said -notmatch 'Hash of file \(sha256\)') { $wrong += 'signtool names no SHA-256 of it' }

        if ($wrong) {
            Write-Host $said
            foreach ($what in $wrong) { $problems += "$($program.Shown): $what" }
        } else { Write-Host "$($program.Shown): signed by $signer, timestamped by $time" }
    }
} finally { foreach ($inside in $unpacked) { Remove-Item -LiteralPath $inside -Recurse -Force -ErrorAction SilentlyContinue } }

foreach ($problem in $problems) { Write-Host "::error title=The Windows files are not signed as they should be::$(($problem -replace '\s+', ' ').Trim().Replace('%', '%25'))" }
if ($problems) { exit 1 }
Write-Host "$($programs.Count) programs, each signed as it should be"
exit 0
