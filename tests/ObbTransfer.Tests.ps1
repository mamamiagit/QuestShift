$ErrorActionPreference = 'Stop'

function Assert-True {
    param([string]$Name, [bool]$Condition)
    if (-not $Condition) { throw "$Name failed." }
    Write-Host "PASS: $Name"
}

$scriptPath = Join-Path $PSScriptRoot '../QuestShift.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile((Resolve-Path -LiteralPath $scriptPath).Path,[ref]$tokens,[ref]$parseErrors)
if ($parseErrors.Count -gt 0) { throw "QuestShift.ps1 parse errors: $($parseErrors -join '; ')" }
foreach ($functionName in @('ConvertTo-ShellArg','Get-RemoteSize','Test-RemoteHash','Send-ObbFile')) {
    $node = $ast.Find({ param($candidate) $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $candidate.Name -eq $functionName },$true)
    if (-not $node) { throw "Could not find $functionName." }
    Invoke-Expression $node.Extent.Text
}

$script:Adb = 'adb'
$script:RemoteFiles = @{}
$script:NativeCalls = New-Object System.Collections.ArrayList
$script:CorruptNextPush = $false
function Get-TestHash {
    param([byte[]]$Bytes)
    $sha = [Security.Cryptography.SHA256]::Create()
    try { return ([BitConverter]::ToString($sha.ComputeHash($Bytes))).Replace('-','') }
    finally { $sha.Dispose() }
}
function Invoke-Native {
    param([string]$Exe,[string[]]$Arguments)
    [void]$script:NativeCalls.Add(@($Arguments))
    if ($Arguments.Count -ge 5 -and $Arguments[2] -eq 'push') {
        $local = $Arguments[3]; $remote = $Arguments[4]
        $bytes = [IO.File]::ReadAllBytes($local)
        if ($script:CorruptNextPush) { $bytes[0] = $bytes[0] -bxor 255; $script:CorruptNextPush = $false }
        $script:RemoteFiles[$remote] = $bytes
        return [pscustomobject]@{ Code=0; Text='pushed'; Lines=@('pushed') }
    }
    if ($Arguments.Count -ge 4 -and $Arguments[2] -eq 'shell') {
        $command = $Arguments[3]
        $paths = @([regex]::Matches($command,"'([^']*)'") | ForEach-Object { $_.Groups[1].Value })
        if ($command -match '^mkdir -p ') { return [pscustomobject]@{Code=0;Text='';Lines=@()} }
        if ($command -match '^stat -c %s ') {
            $path = $paths[0]
            if (-not $script:RemoteFiles.ContainsKey($path)) { return [pscustomobject]@{Code=1;Text='missing';Lines=@('missing')} }
            $size = $script:RemoteFiles[$path].Length
            return [pscustomobject]@{Code=0;Text=[string]$size;Lines=@([string]$size)}
        }
        if ($command -match '^sha256sum ') {
            $path = $paths[0]
            if (-not $script:RemoteFiles.ContainsKey($path)) { return [pscustomobject]@{Code=1;Text='missing';Lines=@('missing')} }
            $hash = Get-TestHash $script:RemoteFiles[$path]
            return [pscustomobject]@{Code=0;Text="$hash  $path";Lines=@("$hash  $path")}
        }
        if ($command -match '^mv -f ') {
            if ($paths.Count -ne 2 -or -not $script:RemoteFiles.ContainsKey($paths[0])) { return [pscustomobject]@{Code=1;Text='source missing';Lines=@('source missing')} }
            $script:RemoteFiles[$paths[1]] = $script:RemoteFiles[$paths[0]]
            [void]$script:RemoteFiles.Remove($paths[0])
            return [pscustomobject]@{Code=0;Text='';Lines=@()}
        }
        if ($command -match '^rm -f ') {
            if ($paths.Count -gt 0) { $script:RemoteFiles.Remove($paths[0]) }
            return [pscustomobject]@{Code=0;Text='';Lines=@()}
        }
    }
    return [pscustomobject]@{Code=1;Text="Unexpected mocked adb call: $($Arguments -join ' ')";Lines=@()}
}
function Wait-Quest { param([string]$Serial) }
function Write-Log { param([string]$Message,[string]$Color) }
function Read-Host { param([string]$Prompt) return '' }

$root = Join-Path ([IO.Path]::GetTempPath()) ('questshift-transfer-tests-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($root)
try {
    $local = Join-Path $root 'sample.obb'
    [IO.File]::WriteAllBytes($local,[byte[]](0..255))
    $remote = '/sdcard/Android/obb/org.questshift.qa/main.1.org.questshift.qa.obb'

    try { Send-ObbFile -Serial 'test-serial' -Local $local -Remote $remote } catch { foreach ($call in $script:NativeCalls) { Write-Host ('MOCK CALL: ' + ($call -join ' | ')) }; throw }
    Assert-True 'OBB staged transfer creates the final file' $script:RemoteFiles.ContainsKey($remote)
    Assert-True 'OBB staged transfer preserves exact bytes' ((Get-TestHash $script:RemoteFiles[$remote]) -eq (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash)
    $pushCalls = @($script:NativeCalls | Where-Object { $_[2] -eq 'push' })
    Assert-True 'OBB is pushed to a unique staging filename' ($pushCalls.Count -eq 1 -and $pushCalls[0][3] -match '\.questshift-part-')
    Assert-True 'Staging file is removed after promotion' (@($script:RemoteFiles.Keys | Where-Object { $_ -match '\.questshift-part-' }).Count -eq 0)

    $callCount = $script:NativeCalls.Count
    Send-ObbFile -Serial 'test-serial' -Local $local -Remote $remote
    Assert-True 'Verified existing OBB is skipped without another push' (@($script:NativeCalls | Where-Object { $_[2] -eq 'push' }).Count -eq 1)

    $retryRemote = '/sdcard/Android/obb/org.questshift.qa/patch.1.org.questshift.qa.obb'
    $script:CorruptNextPush = $true
    Send-ObbFile -Serial 'test-serial' -Local $local -Remote $retryRemote
    Assert-True 'Corrupt first transfer is retried and replaced with valid bytes' ((Get-TestHash $script:RemoteFiles[$retryRemote]) -eq (Get-FileHash -LiteralPath $local -Algorithm SHA256).Hash)
    Assert-True 'Retry leaves no temporary transfer files' (@($script:RemoteFiles.Keys | Where-Object { $_ -match '\.questshift-part-' }).Count -eq 0)
    Assert-True 'Retry performed a second push after the corrupted transfer' (@($script:NativeCalls | Where-Object { $_[1] -eq 'push' }).Count -eq 3)
} finally {
    Remove-Item -LiteralPath $root -Recurse -Force -ErrorAction SilentlyContinue
}
Write-Host 'All QuestShift staged OBB transfer tests passed.'
