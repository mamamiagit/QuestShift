$ErrorActionPreference = 'Stop'

function Assert-True {
    param([string]$Name, [bool]$Condition)
    if (-not $Condition) { throw "$Name failed." }
    Write-Host "PASS: $Name"
}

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

$node = $ast.Find({
    param($candidate)
    $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $candidate.Name -eq 'Ensure-ApktoolFrameworkMetadata'
}, $true)
if (-not $node) { throw 'Could not find Ensure-ApktoolFrameworkMetadata in QuestShift.ps1.' }
Invoke-Expression $node.Extent.Text

$tempRoot = Join-Path ([IO.Path]::GetTempPath()) ('questshift-framework-tests-' + [guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($tempRoot)
$lf = [string][char]10
$crlf = [string][char]13 + [string][char]10
try {
    $path = Join-Path $tempRoot 'apktool.yml'

    [IO.File]::WriteAllText($path, ('versionInfo:' + $lf + "  versionCode: '1'" + $lf), (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Missing usesFramework section is added' ($changed -and $text -match '(?m)^usesFramework:$')
    Assert-True 'Missing section receives framework ID 1' ($text -match '(?m)^\s+- 1$')
    Assert-True 'Missing section receives a null tag' ($text -match '(?m)^\s+tag: null$')

    $emptyIds = 'usesFramework:' + $lf + '  ids:' + $lf + '  tag: null' + $lf
    [IO.File]::WriteAllText($path, $emptyIds, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Empty ids list is populated' ($changed -and $text -match '(?m)^\s+- 1$')
    Assert-True 'Existing tag is preserved for empty ids' ($text -match '(?m)^\s+tag: null$')

    $existingIds = 'usesFramework:' + $lf + '  ids:' + $lf + '  - 2' + $lf + '  - 3' + $lf + '  tag: null' + $lf
    [IO.File]::WriteAllText($path, $existingIds, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Framework ID 1 is added to an existing list' ($changed -and $text -match '(?m)^\s+- 1$')
    Assert-True 'Existing framework ID 2 is preserved' ($text -match '(?m)^\s+- 2$')
    Assert-True 'Existing framework ID 3 is preserved' ($text -match '(?m)^\s+- 3$')
    Assert-True 'Existing tag is preserved with existing IDs' ($text -match '(?m)^\s+tag: null$')

    $alreadyPresent = 'usesFramework:' + $lf + '  ids:' + $lf + '  - 1' + $lf + '  - 2' + $lf + '  tag: null' + $lf
    [IO.File]::WriteAllText($path, $alreadyPresent, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-Equal 'Existing framework ID 1 does not cause a rewrite' 'False' ([string]$changed)
    Assert-Equal 'Existing framework ID 1 is not duplicated' '1' ([string]([regex]::Matches($text, '(?m)^\s+- 1$').Count))

    $inlineIds = 'usesFramework:' + $lf + '  ids: [2, 3]' + $lf + '  tag: null' + $lf
    [IO.File]::WriteAllText($path, $inlineIds, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Inline framework IDs are retained when ID 1 is added' ($changed -and $text -match '(?m)^\s+- 2$' -and $text -match '(?m)^\s+- 3$' -and $text -match '(?m)^\s+- 1$')

    $missingIds = 'usesFramework:' + $lf + '  tag: custom' + $lf
    [IO.File]::WriteAllText($path, $missingIds, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Missing ids key is inserted before existing tag' ($changed -and $text -match '(?ms)usesFramework:\s+ids:\s+- 1\s+tag: custom')

    $nullSection = 'usesFramework: null' + $lf + 'versionInfo:' + $lf + "  versionCode: '1'" + $lf
    [IO.File]::WriteAllText($path, $nullSection, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Null usesFramework section is converted to a mapping' ($changed -and $text -match '(?m)^usesFramework:
    [IO.File]::WriteAllText($path, $crlfText, (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'CRLF line endings are preserved' ($text.Contains($crlf) -and ([regex]::Matches($text, '(?<!' + [char]13 + ')' + [char]10).Count -eq 0))

    [IO.File]::WriteAllText($path, 'versionInfo:', (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Missing final newline remains missing' (-not ($text.EndsWith($lf) -or $text.EndsWith([string][char]13)))
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All QuestShift framework metadata tests passed.'
)
    Assert-True 'Null usesFramework section receives framework ID 1' ($text -match '(?m)^  - 1
    [IO.File]::WriteAllText($path, $crlfText, (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'CRLF line endings are preserved' ($text.Contains($crlf) -and ([regex]::Matches($text, '(?<!' + [char]13 + ')' + [char]10).Count -eq 0))

    [IO.File]::WriteAllText($path, 'versionInfo:', (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Missing final newline remains missing' (-not ($text.EndsWith($lf) -or $text.EndsWith([string][char]13)))
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All QuestShift framework metadata tests passed.'
)
    Assert-True 'Following top-level metadata remains outside usesFramework' ($text -match '(?ms)usesFramework:\s+ids:\s+- 1\s+tag: null\s+versionInfo:')

    $emptyInlineIds = 'usesFramework:' + $lf + '  ids: []' + $lf + '  tag: null' + $lf
    [IO.File]::WriteAllText($path, $emptyInlineIds, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Empty inline ids list is populated' ($changed -and $text -match '(?m)^  - 1
    [IO.File]::WriteAllText($path, $crlfText, (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'CRLF line endings are preserved' ($text.Contains($crlf) -and ([regex]::Matches($text, '(?<!' + [char]13 + ')' + [char]10).Count -eq 0))

    [IO.File]::WriteAllText($path, 'versionInfo:', (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Missing final newline remains missing' (-not ($text.EndsWith($lf) -or $text.EndsWith([string][char]13)))
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All QuestShift framework metadata tests passed.'
)

    $commentedId = 'usesFramework:' + $lf + '  ids:' + $lf + '  - 1 # Android framework' + $lf + '  tag: null' + $lf
    [IO.File]::WriteAllText($path, $commentedId, (New-Object System.Text.UTF8Encoding($false)))
    $changed = Ensure-ApktoolFrameworkMetadata -Path $path
    $text = [IO.File]::ReadAllText($path)
    Assert-Equal 'Commented framework ID 1 is not duplicated' 'False' ([string]$changed)
    Assert-Equal 'Commented framework ID 1 remains a single entry' '1' ([string]([regex]::Matches($text, '(?m)^\s*-\s*1\b').Count))

    $crOnly = 'versionInfo:' + [string][char]13 + "  versionCode: '1'" + [string][char]13
    [IO.File]::WriteAllText($path, $crOnly, (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'CR-only line endings are preserved' ($text.Contains([string][char]13) -and -not $text.Contains($lf))

    $crlfText = 'versionInfo:' + $crlf + "  versionCode: '1'" + $crlf
    [IO.File]::WriteAllText($path, $crlfText, (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'CRLF line endings are preserved' ($text.Contains($crlf) -and ([regex]::Matches($text, '(?<!' + [char]13 + ')' + [char]10).Count -eq 0))

    [IO.File]::WriteAllText($path, 'versionInfo:', (New-Object System.Text.UTF8Encoding($false)))
    [void](Ensure-ApktoolFrameworkMetadata -Path $path)
    $text = [IO.File]::ReadAllText($path)
    Assert-True 'Missing final newline remains missing' (-not ($text.EndsWith($lf) -or $text.EndsWith([string][char]13)))
} finally {
    Remove-Item -LiteralPath $tempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

Write-Host 'All QuestShift framework metadata tests passed.'
