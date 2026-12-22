# QuestShift launcher
# Downloads the current app script from this repository, caches it locally,
# and starts it in Windows PowerShell 5.1.

$ErrorActionPreference = 'Stop'

$repoRaw = 'https://raw.githubusercontent.com/mamamiagit/QuestShift/main'
$appName = 'QuestShift.ps1'
$appRoot = Join-Path $env:LOCALAPPDATA 'QuestApkRenamer'
$appPath = Join-Path $appRoot $appName
$tempPath = "$appPath.download"
$appUrl = "$repoRaw/$appName"

function Test-JavaJdk {
    $candidates = @()
    $isWindowsHost = $env:OS -eq 'Windows_NT'
    $javaName = if ($isWindowsHost) { 'java.exe' } else { 'java' }
    $keytoolName = if ($isWindowsHost) { 'keytool.exe' } else { 'keytool' }
    $cmd = Get-Command $javaName -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += @($cmd)[0].Source }
    if ($env:JAVA_HOME) { $candidates += (Join-Path (Join-Path $env:JAVA_HOME 'bin') $javaName) }
    if ($isWindowsHost -and $env:ProgramFiles) {
        foreach ($pattern in 'Eclipse Adoptium\*\bin\java.exe', 'Microsoft\jdk-*\bin\java.exe', 'Java\*\bin\java.exe') {
            $candidates += @(Get-ChildItem -Path (Join-Path $env:ProgramFiles $pattern) -ErrorAction SilentlyContinue |
                Sort-Object FullName -Descending | ForEach-Object { $_.FullName })
        }
    }
    foreach ($candidate in $candidates) {
        if (Test-Path -LiteralPath $candidate) {
            $keytool = Join-Path (Split-Path -Parent $candidate) $keytoolName
            if (-not (Test-Path -LiteralPath $keytool)) { continue }
            $versionPreference = $ErrorActionPreference
            $ErrorActionPreference = 'Continue'
            try {
                $versionOutput = @(& $candidate -version 2>&1 | ForEach-Object { "$_" }) -join "`n"
            } finally {
                $ErrorActionPreference = $versionPreference
            }
            if ($versionOutput -match 'version\s+"(?<major>\d+)' -and [int]$Matches['major'] -ge 17) {
                return $true
            }
        }
    }
    return $false
}

try {
    if (-not (Test-JavaJdk)) {
        Write-Host 'Java JDK 17 or newer is required but was not found.' -ForegroundColor Yellow
        $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
        if (-not $winget) {
            throw 'Windows Package Manager (winget) was not found. Install Java 17 JDK from https://adoptium.net/temurin/releases/ and run this command again.'
        }
        $answer = Read-Host 'Install Eclipse Temurin 17 JDK now using winget? [Y/n]'
        if ($answer -match '^\s*n') { throw 'Java setup was declined. Install a Java 17 JDK and run the launcher again.' }

        Write-Host 'Installing Eclipse Temurin 17 JDK. Windows may ask for permission...' -ForegroundColor Cyan
        & $winget.Source install --id EclipseAdoptium.Temurin.17.JDK --exact --accept-package-agreements --accept-source-agreements
        if ($LASTEXITCODE -ne 0) {
            throw "winget could not install Java (exit code $LASTEXITCODE). Install Java 17 JDK manually and retry."
        }
        if (-not (Test-JavaJdk)) {
            throw 'Java installation finished, but a JDK could not be detected. Restart PowerShell and run the launcher again.'
        }
        Write-Host 'Java JDK 17 is ready.' -ForegroundColor Green
    }
    if (-not (Test-Path -LiteralPath $appRoot -PathType Container)) {
        [void][IO.Directory]::CreateDirectory($appRoot)
    }

    # Use TLS 1.2 for Windows PowerShell 5.1 on older Windows configurations.
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

    Write-Host 'Downloading the latest QuestShift script...' -ForegroundColor Cyan
    $ProgressPreference = 'SilentlyContinue'
    Invoke-WebRequest -Uri $appUrl -OutFile $tempPath -UseBasicParsing

    if (-not (Test-Path -LiteralPath $tempPath -PathType Leaf)) {
        throw 'The download did not create a script file.'
    }

    $download = [IO.File]::ReadAllText($tempPath)
    if ($download.Length -lt 1000 -or
        $download -notmatch '(?m)^\[CmdletBinding\(\)\]' -or
        $download -notmatch 'QuestShift APK package renamer') {
        throw 'The downloaded file did not look like the expected QuestShift script.'
    }

    # Replace the cached copy only after the download passes basic validation.
    Move-Item -LiteralPath $tempPath -Destination $appPath -Force

    $powershell = Join-Path $env:WINDIR 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $powershell)) {
        throw 'Windows PowerShell 5.1 could not be found.'
    }

    Write-Host 'Starting QuestShift...' -ForegroundColor Green
    $process = Start-Process -FilePath $powershell -Wait -PassThru -ArgumentList @(
        '-NoProfile',
        '-ExecutionPolicy', 'Bypass',
        '-File', ('"' + $appPath + '"')
    )
    if ($process.ExitCode -ne 0) {
        Write-Warning "QuestShift exited with code $($process.ExitCode). Check its log under $appRoot\logs."
    }
} catch {
    if (Test-Path -LiteralPath $tempPath) {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
    Write-Error "Could not start QuestShift: $($_.Exception.Message)"
    throw
}
