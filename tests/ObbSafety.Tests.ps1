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

foreach ($functionName in @('ConvertTo-ShellArg', 'Test-RemoteHash', 'Test-SplitApkSet')) {
    $node = $ast.Find({
        param($candidate)
        $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $candidate.Name -eq $functionName
    }, $true)
    if (-not $node) { throw "Could not find $functionName." }
    Invoke-Expression $node.Extent.Text
}

$script:Adb = 'adb'
$script:MockRemoteHash = ''
$script:LastNativeArguments = @()
function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $script:LastNativeArguments = $Arguments
    return New-Object psobject -Property @{
        Code = 0
        Lines = @($script:MockRemoteHash)
        Text = $script:MockRemoteHash
    }
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('questshift-obb-tests-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tempRoot)
try {
    $local = Join-Path $tempRoot 'sample.obb'
    [IO.File]::WriteAllBytes($local, [byte[]](0..127))
    $expected = (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash
    $script:MockRemoteHash = "$($expected.ToLowerInvariant())  /sdcard/Android/obb/sample.obb"
    Assert-True 'Remote SHA-256 matches local OBB' (Test-RemoteHash -Serial 'quest-serial' -Remote '/sdcard/Android/obb/sample.obb' -Local $local)
    Assert-True 'Remote command uses sha256sum' ($script:LastNativeArguments -contains 'shell' -and $script:LastNativeArguments[-1] -match '^sha256sum ')
    $script:MockRemoteHash = ('0' * 64) + '  /sdcard/Android/obb/sample.obb'
    Assert-True 'Remote SHA-256 mismatch is rejected' (-not (Test-RemoteHash -Serial 'quest-serial' -Remote '/sdcard/Android/obb/sample.obb' -Local $local))
    $script:MockRemoteHash = 'unsupported command'
    Assert-True 'Unparseable remote hash is rejected' (-not (Test-RemoteHash -Serial 'quest-serial' -Remote '/sdcard/Android/obb/sample.obb' -Local $local))

    $setDir = Join-Path $tempRoot 'split-set'
    [void][IO.Directory]::CreateDirectory($setDir)
    $base = Join-Path $setDir 'base.apk'
    $split = Join-Path $setDir 'split_config.arm64_v8a.apk'
    [IO.File]::WriteAllText($base, 'fixture')
    [IO.File]::WriteAllText($split, 'fixture')
    Assert-True 'base.apk with split_config APK is rejected' (Test-SplitApkSet -Apk (Get-Item -LiteralPath $base))
    Assert-True 'split_config APK is rejected directly' (Test-SplitApkSet -Apk (Get-Item -LiteralPath $split))

    $standaloneDir = Join-Path $tempRoot 'standalone'
    [void][IO.Directory]::CreateDirectory($standaloneDir)
    $standalone = Join-Path $standaloneDir 'game.apk'
    [IO.File]::WriteAllText($standalone, 'fixture')
    Assert-True 'Standalone APK is accepted' (-not (Test-SplitApkSet -Apk (Get-Item -LiteralPath $standalone)))
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All QuestShift OBB and split APK safety tests passed.'
