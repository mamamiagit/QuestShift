$ErrorActionPreference = 'Stop'

function Assert-Equal {
    param([string]$Name, [string]$Expected, [string]$Actual)
    if ($Expected -cne $Actual) {
        throw "$Name failed. Expected: [$Expected] Actual: [$Actual]"
    }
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
if ($parseErrors.Count -gt 0) {
    throw "QuestShift.ps1 contains parse errors: $($parseErrors -join '; ')"
}

$requiredFunctions = @('Test-IsClassName', 'Convert-PackageText', 'Update-Manifest', 'Test-PackagePathCompatibility')
foreach ($functionName in $requiredFunctions) {
    $node = $ast.Find({
        param($candidate)
        $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
            $candidate.Name -eq $functionName
    }, $true)
    if (-not $node) { throw "Could not find function $functionName in QuestShift.ps1." }
    Invoke-Expression $node.Extent.Text
}

Assert-Equal 'Full mode allows a separate package namespace' 'True' ([string](Test-PackagePathCompatibility 'com.old.game' 'org.new.game' 'Full'))
Assert-Equal 'Full mode rejects a child package namespace' 'False' ([string](Test-PackagePathCompatibility 'com.old.game' 'com.old.game.child' 'Full'))
Assert-Equal 'Full mode rejects a parent package namespace' 'False' ([string](Test-PackagePathCompatibility 'com.old.game' 'com.old' 'Full'))
Assert-Equal 'ApplicationId mode permits parent-child package names' 'True' ([string](Test-PackagePathCompatibility 'com.old.game' 'com.old' 'ApplicationId'))
Assert-Equal 'Manifest mode permits parent-child package names' 'True' ([string](Test-PackagePathCompatibility 'com.old.game' 'com.old.game.child' 'Manifest'))

$classes = New-Object 'System.Collections.Generic.HashSet[string]'
[void]$classes.Add('com.old.game.MainActivity')
[void]$classes.Add('com.old.game.FileProvider')

$fullInput = 'Lcom/old/game/MainActivity; com.old.game.MainActivity com.old.gamepad'
$fullExpected = 'Lorg/new/game/MainActivity; org.new.game.MainActivity com.old.gamepad'
$fullActual = Convert-PackageText $fullInput 'com.old.game' 'org.new.game' 'Full' $classes
Assert-Equal 'Full mode rewrites package descriptors and dotted names without partial matches' $fullExpected $fullActual

$appIdInput = 'com.old.game.MainActivity com.old.game.BuildConfig'
$appIdExpected = 'com.old.game.MainActivity org.new.game.BuildConfig'
$appIdActual = Convert-PackageText $appIdInput 'com.old.game' 'org.new.game' 'ApplicationId' $classes
Assert-Equal 'ApplicationId mode preserves known class names' $appIdExpected $appIdActual

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('questshift-tests-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tempRoot)
try {
    $manifestPath = Join-Path $tempRoot 'AndroidManifest.xml'
    $manifestText = '<manifest xmlns:android="http://schemas.android.com/apk/res/android" package="com.old.game"><application android:name=".MainActivity"><provider android:name=".FileProvider" android:authorities="com.old.game.files" /></application><queries><package android:name="com.old.game" /></queries></manifest>'
    [IO.File]::WriteAllText($manifestPath, $manifestText, (New-Object System.Text.UTF8Encoding($false)))
    Update-Manifest $manifestPath 'com.old.game' 'com.old.game' 'org.new.game' 'Full' $classes
    $doc = New-Object System.Xml.XmlDocument
    $doc.Load($manifestPath)
    $ns = 'http://schemas.android.com/apk/res/android'
    Assert-Equal 'Full mode updates manifest package' 'org.new.game' $doc.DocumentElement.GetAttribute('package')
    Assert-Equal 'Full mode updates component class names' 'org.new.game.MainActivity' $doc.SelectSingleNode('/manifest/application').GetAttribute('name', $ns)
    Assert-Equal 'Full mode updates provider authority' 'org.new.game.files' $doc.SelectSingleNode('/manifest/application/provider').GetAttribute('authorities', $ns)
    Assert-Equal 'Full mode leaves queried third-party package names unchanged' 'com.old.game' $doc.SelectSingleNode('/manifest/queries/package').GetAttribute('name', $ns)

    [IO.File]::WriteAllText($manifestPath, $manifestText, (New-Object System.Text.UTF8Encoding($false)))
    Update-Manifest $manifestPath 'com.old.game' 'com.old.game' 'org.new.game' 'ApplicationId' $classes
    $doc.Load($manifestPath)
    Assert-Equal 'ApplicationId mode updates manifest package' 'org.new.game' $doc.DocumentElement.GetAttribute('package')
    Assert-Equal 'ApplicationId mode preserves component class names' 'com.old.game.MainActivity' $doc.SelectSingleNode('/manifest/application').GetAttribute('name', $ns)
    Assert-Equal 'ApplicationId mode updates provider authority' 'org.new.game.files' $doc.SelectSingleNode('/manifest/application/provider').GetAttribute('authorities', $ns)
    Assert-Equal 'ApplicationId mode leaves queried third-party package names unchanged' 'com.old.game' $doc.SelectSingleNode('/manifest/queries/package').GetAttribute('name', $ns)
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All QuestShift package rewrite tests passed.'
