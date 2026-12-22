$ErrorActionPreference = 'Stop'

function Assert-True {
    param([string]$Name, [bool]$Condition)
    if (-not $Condition) { throw "$Name failed." }
    Write-Host "PASS: $Name"
}

$scriptPath = Join-Path $PSScriptRoot '../QuestShift.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $scriptPath).Path,
    [ref]$tokens,
    [ref]$parseErrors
)
if ($parseErrors.Count -gt 0) { throw "QuestShift.ps1 parse errors: $($parseErrors -join '; ')" }

foreach ($functionName in @('Get-InstalledPackageSource', 'Select-InstalledPackage')) {
    $node = $ast.Find({
        param($candidate)
        $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $candidate.Name -eq $functionName
    }, $true)
    if (-not $node) { throw "Could not find $functionName." }
    Invoke-Expression $node.Extent.Text
}

$script:Adb = 'adb'
$script:TestPackageId = 'com.questshift.fixture'
$script:MockSplit = $false
$script:MockObbExists = $false
$script:MockDataExists = $false
$script:CapturedLogs = @()

function Write-Log {
    param([string]$Message, [string]$Color = 'Gray', [switch]$FileOnly)
    $script:CapturedLogs += $Message
}

function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $code = 0
    $lines = @()
    $text = ''
    if ($Arguments -contains 'path') {
        if ($script:MockSplit) {
            $lines = @(
                'package:/data/app/example/base.apk',
                'package:/data/app/example/split_config.arm64_v8a.apk'
            )
        } else {
            $lines = @('package:/data/app/example/base.apk')
        }
    } elseif ($Arguments -contains 'pull') {
        $remote = $Arguments[-2]
        $destination = $Arguments[-1]
        if ($remote -match '/Android/obb/') {
            $obbFolder = Join-Path $destination $script:TestPackageId
            [void][IO.Directory]::CreateDirectory($obbFolder)
            [IO.File]::WriteAllText((Join-Path $obbFolder 'main.1.com.questshift.fixture.obb'), 'fixture obb')
        } else {
            [IO.File]::WriteAllText($destination, 'fixture apk')
        }
    } elseif ($Arguments -contains 'ls') {
        $remote = $Arguments[-1]
        if ($remote -match '/Android/obb/' -and -not $script:MockObbExists) { $code = 1 }
        elseif ($remote -match '/Android/data/' -and -not $script:MockDataExists) { $code = 1 }
        else { $lines = @('directory listing') }
    }
    return New-Object psobject -Property @{ Code = $code; Lines = $lines; Text = $text }
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('questshift-installed-source-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tempRoot)
try {
    $script:MockSplit = $false
    $script:MockObbExists = $false
    $script:MockDataExists = $false
    $script:CapturedLogs = @()
    $result = Get-InstalledPackageSource -Serial 'quest-test' -PackageId $script:TestPackageId -Destination (Join-Path $tempRoot 'apk-only')
    Assert-True 'Installed base APK is pulled to the working folder' (Test-Path -LiteralPath $result.ApkPath -PathType Leaf)
    Assert-True 'APK-only apps continue without a public OBB folder' (@($script:CapturedLogs | Where-Object { $_ -like '*No public OBB folder was found*' }).Count -gt 0)
    Assert-True 'Missing Android/data is reported without failing' (@($script:CapturedLogs | Where-Object { $_ -like '*No public Android/data folder was found*' }).Count -gt 0)

    $script:MockObbExists = $true
    $script:MockDataExists = $true
    $script:CapturedLogs = @()
    $withObb = Get-InstalledPackageSource -Serial 'quest-test' -PackageId $script:TestPackageId -Destination (Join-Path $tempRoot 'with-obb')
    $localObb = Join-Path $withObb.Source $script:TestPackageId
    Assert-True 'Public OBB folder is pulled from the headset' (Test-Path -LiteralPath (Join-Path $localObb 'main.1.com.questshift.fixture.obb') -PathType Leaf)
    Assert-True 'Public Android/data presence is clearly reported as not copied' (@($script:CapturedLogs | Where-Object { $_ -like '*QuestShift does not copy this folder*' }).Count -gt 0)

    $script:MockSplit = $true
    $splitRejected = $false
    try {
        [void](Get-InstalledPackageSource -Serial 'quest-test' -PackageId $script:TestPackageId -Destination (Join-Path $tempRoot 'split'))
    } catch {
        $splitRejected = $_.Exception.Message -match 'uses split APKs'
    }
    Assert-True 'Split APK installations are rejected with a clear explanation' $splitRejected

    $invalidRejected = $false
    try {
        [void](Get-InstalledPackageSource -Serial 'quest-test' -PackageId 'not-a-package' -Destination (Join-Path $tempRoot 'invalid'))
    } catch {
        $invalidRejected = $_.Exception.Message -match 'Invalid installed package ID'
    }
    Assert-True 'Invalid package IDs are rejected before ADB access' $invalidRejected
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All installed Quest source tests passed.'
