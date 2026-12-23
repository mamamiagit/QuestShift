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

foreach ($functionName in @('Test-SaveMigrationSettings', 'Get-SaveMigrationInventory', 'Copy-QuestSaveData')) {
    $node = $ast.Find({
        param($candidate)
        $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $candidate.Name -eq $functionName
    }, $true)
    if (-not $node) { throw "Could not find $functionName." }
    if ($functionName -ne 'Copy-QuestSaveData') { Invoke-Expression $node.Extent.Text }
}

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('questshift-save-tests-' + [guid]::NewGuid().ToString('N'))
$saves = Join-Path $tempRoot 'Saves'
[void][IO.Directory]::CreateDirectory($saves)
try {
    $progression = [Convert]::ToBase64String([byte[]](1..32))
    $unlocks = [Convert]::ToBase64String([byte[]](33..64))
    $saveName = 'save_fixture.save.json'
    $save = [ordered]@{
        version = 16
        modified = '2026-12-22 20:00:00Z'
        player_settings = @{ player_height = 167.0 }
        progression = $progression
        unlocks = $unlocks
    }
    $save | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $saves $saveName) -Encoding UTF8
    @{
        version = 2
        active_save_game = $saveName
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $tempRoot 'settings.json') -Encoding UTF8
    Set-Content -LiteralPath (Join-Path $tempRoot 'settings.backup.json') -Value '{"active_save_game":"save_fixture.save.json"}' -Encoding UTF8
    $backupSaveName = 'save_backup_fixture.save.json'
    Copy-Item -LiteralPath (Join-Path $saves $saveName) -Destination (Join-Path $saves $backupSaveName)
    Set-Content -LiteralPath (Join-Path $tempRoot 'mod_settings.json') -Value '{}' -Encoding UTF8

    $settings = Test-SaveMigrationSettings -LocalFilesRoot $tempRoot
    Assert-True 'Active save selection is read from settings.json' ($settings.ActiveSave -eq $saveName)
    Assert-True 'Backup active save selection is read independently' ($settings.BackupActiveSave -eq $saveName)
    Assert-True 'Backup settings presence is reported' $settings.HasBackupSettings
    $inventory = Get-SaveMigrationInventory -LocalFilesRoot $tempRoot
    Assert-True 'Inventory includes the Saves folder and recognized settings files' ($inventory.Items.Count -eq 4)
    Assert-True 'Inventory includes both save files and recognized settings files' ($inventory.FileCount -eq 5)
    Assert-True 'Progression Base64 is decoded and counted without modification' ($inventory.ProgressionBytes -eq 64)
    Assert-True 'Unlock Base64 is decoded and counted without modification' ($inventory.UnlockBytes -eq 64)
    Assert-True 'Active save file is present in the migration inventory' ($inventory.ActiveSave -eq $saveName)
    Assert-True 'Backup active save is included in the migration inventory' ($inventory.BackupActiveSave -eq $saveName)
    Assert-True 'Migration inventory reports the complete byte size' ($inventory.ByteCount -gt 0)

    Remove-Item -LiteralPath (Join-Path $saves $saveName)
    $missingActiveRejected = $false
    try { [void](Test-SaveMigrationSettings -LocalFilesRoot $tempRoot) }
    catch { $missingActiveRejected = $_.Exception.Message -match 'settings.json selects.*missing' }
    Assert-True 'A settings pointer to a missing save is rejected' $missingActiveRejected
    Copy-Item -LiteralPath (Join-Path $saves $backupSaveName) -Destination (Join-Path $saves $saveName)

    @'
{"active_save_game":"save_backup_fixture.save.json"}
'@ | Set-Content -LiteralPath (Join-Path $tempRoot 'settings.backup.json') -Encoding UTF8
    Remove-Item -LiteralPath (Join-Path $saves $backupSaveName)
    $missingBackupRejected = $false
    try { [void](Test-SaveMigrationSettings -LocalFilesRoot $tempRoot) }
    catch { $missingBackupRejected = $_.Exception.Message -match 'settings.backup.json selects.*missing' }
    Assert-True 'A backup settings pointer to a missing save is rejected' $missingBackupRejected
    Copy-Item -LiteralPath (Join-Path $saves $saveName) -Destination (Join-Path $saves $backupSaveName)

    Remove-Item -LiteralPath (Join-Path $tempRoot 'settings.backup.json')
    $withoutBackup = Test-SaveMigrationSettings -LocalFilesRoot $tempRoot
    Assert-True 'Missing backup settings are allowed' (-not $withoutBackup.HasBackupSettings -and $null -eq $withoutBackup.BackupActiveSave)
    @'
{"active_save_game":"save_backup_fixture.save.json"}
'@ | Set-Content -LiteralPath (Join-Path $tempRoot 'settings.backup.json') -Encoding UTF8
    $distinctInventory = Get-SaveMigrationInventory -LocalFilesRoot $tempRoot
    Assert-True 'Different main and backup selections are preserved independently' (
        $distinctInventory.ActiveSave -eq $saveName -and $distinctInventory.BackupActiveSave -eq $backupSaveName
    )
    @'
{"active_save_game":"save_fixture.save.json"}
'@ | Set-Content -LiteralPath (Join-Path $tempRoot 'settings.backup.json') -Encoding UTF8
    $sameInventory = Get-SaveMigrationInventory -LocalFilesRoot $tempRoot
    Assert-True 'Identical main and backup selections are accepted' (
        $sameInventory.ActiveSave -eq $saveName -and $sameInventory.BackupActiveSave -eq $saveName
    )


    @{
        version = 2
        active_save_game = '..\outside.save.json'
    } | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Join-Path $tempRoot 'settings.json') -Encoding UTF8
    $unsafePathRejected = $false
    try { [void](Test-SaveMigrationSettings -LocalFilesRoot $tempRoot) }
    catch { $unsafePathRejected = $_.Exception.Message -match 'not a safe save filename' }
    Assert-True 'Path traversal in active_save_game is rejected' $unsafePathRejected

    $source = [IO.File]::ReadAllText($scriptPath)
    Assert-True 'MigrateSaves is exposed as an explicit opt-in switch' ($source -match '\[switch\]\$MigrateSaves')
    Assert-True 'Migration stops the source and target apps before copying' ($source -match "'force-stop'")
    Assert-True 'Migration verifies transferred files with SHA-256' ($source -match 'Test-RemoteHash -Serial \$Serial')
    Assert-True 'Migration preserves existing destination data in a backup folder' ($source -match 'QuestShiftBackup_')

    # Run the real migration function against a local filesystem-backed ADB mock.
    $copyNode = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Copy-QuestSaveData' }, $true)
    $hashNode = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Test-RemoteHash' }, $true)
    $shellNode = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'ConvertTo-ShellArg' }, $true)
    Invoke-Expression $copyNode.Extent.Text
    Invoke-Expression $hashNode.Extent.Text
    Invoke-Expression $shellNode.Extent.Text

    function Write-Log { param($Message, $Color, [switch]$FileOnly) }
    function Read-YesNo { param($Prompt) return $true }

    $script:Adb = 'mock-adb'
    $script:MockSource = Join-Path $tempRoot 'mock-source'
    $script:MockTarget = Join-Path $tempRoot 'mock-target'
    [void][IO.Directory]::CreateDirectory((Join-Path $script:MockSource 'Saves'))
    [void][IO.Directory]::CreateDirectory((Join-Path $script:MockTarget 'Saves'))
    $mockMain = 'mock-main.save.json'
    $mockBackup = 'mock-backup.save.json'
    Set-Content (Join-Path (Join-Path $script:MockSource 'Saves') $mockMain) '{"version":16,"progression":"AQID","unlocks":"BAUG"}'
    Set-Content (Join-Path (Join-Path $script:MockSource 'Saves') $mockBackup) '{"version":16,"progression":"BwgJ","unlocks":"CgsM"}'
    Set-Content (Join-Path $script:MockSource 'settings.json') ('{"active_save_game":"' + $mockMain + '"}')
    Set-Content (Join-Path $script:MockSource 'settings.backup.json') ('{"active_save_game":"' + $mockBackup + '"}')
    Set-Content (Join-Path $script:MockSource 'mod_settings.json') '{"test":true}'
    Set-Content (Join-Path (Join-Path $script:MockTarget 'Saves') 'old-target.save.json') '{"old":true}'
    Set-Content (Join-Path $script:MockTarget 'settings.json') '{"old_target":true}'

    function Get-MockPath {
        param([string]$Path)
        $path = $Path.Replace('/','\')
        if ($path.StartsWith('\sdcard\Android\data\com.mock.source\files')) {
            return $path.Replace('\sdcard\Android\data\com.mock.source\files', $script:MockSource)
        }
        if ($path.StartsWith('\sdcard\Android\data\com.mock.target\files')) {
            return $path.Replace('\sdcard\Android\data\com.mock.target\files', $script:MockTarget)
        }
        throw "Unknown mock path: $Path"
    }

    function Invoke-Native {
        param([string]$Exe, [string[]]$Arguments)
        $joined = $Arguments -join ' '
        if ($joined -match 'force-stop') { return [pscustomobject]@{Code=0;Lines=@();Text=''} }
        if ($joined -match '\spull\s') {
            Copy-Item -LiteralPath (Get-MockPath $Arguments[3]) -Destination $Arguments[4] -Recurse -Force
            return [pscustomobject]@{Code=0;Lines=@('pulled');Text='pulled'}
        }
        if ($joined -match '\spush\s') {
            if ($script:FailMockPush) {
                $script:FailMockPush = $false
                return [pscustomobject]@{Code=1;Lines=@('simulated push failure');Text='simulated push failure'}
            }
            $destination = Get-MockPath $Arguments[4]
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $destination))
            Copy-Item -LiteralPath $Arguments[3] -Destination (Split-Path -Parent $destination) -Recurse -Force
            return [pscustomobject]@{Code=0;Lines=@('pushed');Text='pushed'}
        }
        if ($joined -match 'df -Pk /sdcard') {
            $lines=@('Filesystem 1024-blocks Used Available Capacity Mounted on','/dev/mock 100000 100 90000 1% /')
            return [pscustomobject]@{Code=0;Lines=$lines;Text=($lines -join [Environment]::NewLine)}
        }
        $command=$Arguments[3]
        $quoted=[regex]::Matches($command,"'([^']*)'")
        $paths=@($quoted | ForEach-Object {$_.Groups[1].Value})
        if ($command -match 'sha256sum') {
            $p=Get-MockPath $paths[0]; $h=(Get-FileHash $p -Algorithm SHA256).Hash.ToLowerInvariant()
            return [pscustomobject]@{Code=0;Lines=@("$h  $p");Text="$h  $p"}
        }
        if ($command -match 'find .* -type f') {
            $count=@(Get-ChildItem -LiteralPath (Get-MockPath $paths[0]) -Recurse -File).Count
            return [pscustomobject]@{Code=0;Lines=@("$count");Text="$count"}
        }
        if ($command -match '^mkdir -p') {
            [void][IO.Directory]::CreateDirectory((Get-MockPath $paths[0]))
            return [pscustomobject]@{Code=0;Lines=@();Text=''}
        }
        if ($command -match '^test -d|^test -e|^test -f') {
            $ok=Test-Path -LiteralPath (Get-MockPath $paths[0])
            if ($command -match '^test -d') {$ok=Test-Path -LiteralPath (Get-MockPath $paths[0]) -PathType Container}
            if ($command -match '^test -f') {$ok=Test-Path -LiteralPath (Get-MockPath $paths[0]) -PathType Leaf}
            $out=if($ok){'EXISTS'}else{''}
            return [pscustomobject]@{Code=$(if($ok){0}else{1});Lines=@($out);Text=$out}
        }
        if ($command -match '^mv ') {
            $from=Get-MockPath $paths[0]; $to=Get-MockPath $paths[1]
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $from -Destination $to -Force
            return [pscustomobject]@{Code=0;Lines=@();Text=''}
        }
        if ($command -match '^rm -rf') {
            $p=Get-MockPath $paths[0]
            if(Test-Path $p){Remove-Item -LiteralPath $p -Recurse -Force}
            return [pscustomobject]@{Code=0;Lines=@();Text=''}
        }
        throw "Unhandled mock ADB command: $joined"
    }

    $mockStage=Join-Path $tempRoot 'mock-stage'
    [void](Copy-QuestSaveData -Serial 'MOCK' -SourcePackageId 'com.mock.source' -TargetPackageId 'com.mock.target' -LocalRoot $mockStage)
    Assert-True 'Automated migration transfers both save files' (@(Get-ChildItem (Join-Path $script:MockTarget 'Saves') -File).Count -eq 2)
    Assert-True 'Automated migration preserves distinct active-save pointers' (
        ((Get-Content (Join-Path $script:MockTarget 'settings.json') -Raw) -match $mockMain) -and
        ((Get-Content (Join-Path $script:MockTarget 'settings.backup.json') -Raw) -match $mockBackup)
    )
    Assert-True 'Automated migration transfers mod settings' (Test-Path (Join-Path $script:MockTarget 'mod_settings.json'))
    Assert-True 'Automated migration backs up pre-existing destination data' (
        @(Get-ChildItem $script:MockTarget -Directory -Filter 'QuestShiftBackup_*').Count -eq 1
    )

    # Fail a transfer after the old target has been backed up. Verify rollback.
    $rollbackTarget = Join-Path $tempRoot 'mock-rollback-target'
    [void][IO.Directory]::CreateDirectory((Join-Path $rollbackTarget 'Saves'))
    Set-Content (Join-Path (Join-Path $rollbackTarget 'Saves') 'preserve-this.save.json') '{"preserve":true}'
    Set-Content (Join-Path $rollbackTarget 'settings.json') '{"old_target_settings":true}'
    $script:MockTarget = $rollbackTarget
    $script:FailMockPush = $true
    $rollbackError = $null
    try {
        [void](Copy-QuestSaveData -Serial 'MOCK' -SourcePackageId 'com.mock.source' -TargetPackageId 'com.mock.target' -LocalRoot (Join-Path $tempRoot 'rollback-stage'))
    } catch {
        $rollbackError = $_.Exception.Message
    }
    Assert-True 'A failed automated transfer reports its error' ($rollbackError -match 'simulated push failure')
    Assert-True 'Rollback restores the previous target save data' (
        Test-Path (Join-Path (Join-Path $rollbackTarget 'Saves') 'preserve-this.save.json') -PathType Leaf
    )
    Assert-True 'Rollback restores the previous target settings' (
        (Get-Content (Join-Path $rollbackTarget 'settings.json') -Raw) -match 'old_target_settings'
    )

} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All save migration tests passed.'
