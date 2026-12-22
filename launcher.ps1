# Quest APK Renamer bootstrapper
# Downloads the current app script from this repository, caches it locally,
# and starts it in Windows PowerShell 5.1.

$ErrorActionPreference = 'Stop'

$repoRaw = 'https://raw.githubusercontent.com/mamamiagit/oculus-app-authorizer/main'
$appName = 'Rename-QuestApk.ps1'
$appRoot = Join-Path $env:LOCALAPPDATA 'QuestApkRenamer'
$appPath = Join-Path $appRoot $appName
$tempPath = "$appPath.download"
$appUrl = "$repoRaw/$appName"

try {
    if (-not (Test-Path -LiteralPath $appRoot -PathType Container)) {
        [void][IO.Directory]::CreateDirectory($appRoot)
    }

    # Use TLS 1.2 for Windows PowerShell 5.1 on older Windows configurations.
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    Write-Host 'Downloading the latest Quest APK Renamer script...' -ForegroundColor Cyan
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $appUrl -OutFile $tempPath -UseBasicParsing

    if (-not (Test-Path -LiteralPath $tempPath -PathType Leaf)) {
        throw 'The download did not create a script file.'
    }

    $download = [IO.File]::ReadAllText($tempPath)
    if ($download.Length -lt 1000 -or
        $download -notmatch '(?m)^\[CmdletBinding\(\)\]' -or
        $download -notmatch 'Quest APK package renamer') {
        throw 'The downloaded file did not look like the expected Quest APK Renamer script.'
    }

    # Replace the cached copy only after the download passes basic validation.
    Move-Item -LiteralPath $tempPath -Destination $appPath -Force

    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $powershell)) {
        throw 'Windows PowerShell 5.1 could not be found.'
    }

    Write-Host 'Starting Quest APK Renamer...' -ForegroundColor Green
    $process = Start-Process -FilePath $powershell -Wait -PassThru -ArgumentList @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', ('"' + $appPath + '"')
    )
    if ($process.ExitCode -ne 0) {
        Write-Warning "Quest APK Renamer exited with code $($process.ExitCode). Check its log under $appRoot\logs."
    }
} catch {
    if (Test-Path -LiteralPath $tempPath) {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
    Write-Error "Could not start Quest APK Renamer: $($_.Exception.Message)"
    throw
}
