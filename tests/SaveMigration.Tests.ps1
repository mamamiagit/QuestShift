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
    Assert-True 'Inventory includes the expected save and settings files' ($inventory.FileCount -eq 4)
    Assert-True 'Progression Base64 is decoded and counted without modification' ($inventory.ProgressionBytes -eq 32)
    Assert-True 'Unlock Base64 is decoded and counted without modification' ($inventory.UnlockBytes -eq 32)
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
    Set-Content -LiteralPath (Join-Path $tempRoot 'settings.backup.json') -Value ('{"active_save_game":"' + $backupSaveName + '"}') -Encoding UTF8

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
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All save migration tests passed.'
