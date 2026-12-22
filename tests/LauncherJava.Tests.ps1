$ErrorActionPreference = 'Stop'

$launcherPath = Join-Path $PSScriptRoot '..\QuestShift-Launcher.ps1'
$tokens = $null
$parseErrors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile(
    (Resolve-Path -LiteralPath $launcherPath).Path,
    [ref]$tokens,
    [ref]$parseErrors
)
if ($parseErrors.Count -gt 0) {
    throw "QuestShift-Launcher.ps1 contains parse errors: $($parseErrors -join '; ')"
}

$node = $ast.Find({
    param($candidate)
    $candidate -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $candidate.Name -eq 'Test-JavaJdk'
}, $true)
if (-not $node) { throw 'Could not find Test-JavaJdk in the launcher.' }
Invoke-Expression $node.Extent.Text

if (-not (Test-JavaJdk)) {
    throw 'The launcher did not detect the configured Java 17+ JDK.'
}
Write-Host 'PASS: Launcher detects the configured Java 17+ JDK.'
