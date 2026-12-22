<#
.SYNOPSIS
    Change an APK's package ID, rename its OBB folder, and install both on a Meta Quest.

.DESCRIPTION
    Works on COPIES only. The selected game folder is never written to.
    Pipeline: apktool (decode/rebuild) -> uber-apk-signer (zipalign + sign) -> adb.
    QuestShift's optional external APK Renamer is a desktop (GUI) app, so it is not scripted here.

.PARAMETER RenameMode
    Full          (default) Change the package ID AND move/rewrite the Java (smali) package.
    ApplicationId Change the package ID and identity strings; Java class names stay as they are.
    Manifest      Change only AndroidManifest.xml; compiled code is not edited. Fallback if rebuilding fails.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\QuestShift.ps1
.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\QuestShift.ps1 -RenameMode ApplicationId -SkipInstall

.NOTES
    Only use with apps you own or are allowed to modify.
    Windows 10/11, Windows PowerShell 5.1 or PowerShell 7. Requires Java JDK 17 or newer.
#>
[CmdletBinding()]
param(
    [string]$GameFolder,
    [string]$NewPackageId,
    [string]$OutputRoot,
    [ValidateSet('Full', 'ApplicationId', 'Manifest')]
    [string]$RenameMode = 'Full',
    [switch]$SkipInstall,   # build the renamed files only, no headset needed
    [switch]$HashCheck,     # also compare MD5 of every OBB after transfer (slow)
    [switch]$KeepWork       # keep the temporary decode folder for troubleshooting
)

Set-StrictMode -Version 1.0
$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------- paths and state
$script:AppRoot  = Join-Path $env:LOCALAPPDATA 'QuestApkRenamer'
$script:ToolDir  = Join-Path $AppRoot 'tools'
$script:KeyDir   = Join-Path $AppRoot 'keys'
$script:LogDir   = Join-Path $AppRoot 'logs'
foreach ($d in $ToolDir, $KeyDir, $LogDir) { [void][IO.Directory]::CreateDirectory($d) }
$script:LogFile  = Join-Path $LogDir ('run_{0:yyyyMMdd_HHmmss_fff}_{1}.log' -f (Get-Date), ([guid]::NewGuid().ToString('N').Substring(0, 8)))
$script:Summary  = New-Object System.Collections.Specialized.OrderedDictionary
$script:StepNo   = 0
$script:StepMax  = 10
$script:Current  = 'Startup'
$script:Adb      = $null
$script:Java     = $null
$script:Keytool  = $null

# Pinned tool downloads (SHA-256 checked). Change version, URL and hash together.
$Apktool = @{
    File = 'apktool_3.0.3.jar'
    Url  = 'https://github.com/iBotPeaches/Apktool/releases/download/v3.0.3/apktool_3.0.3.jar'
    Sha  = 'dbf930b076c6b9be08d57c449cacefc3bdd6b71ebd59b3066fc0e1f5b14f9423'
}
$Signer = @{
    File = 'uber-apk-signer-1.3.0.jar'
    Url  = 'https://github.com/patrickfav/uber-apk-signer/releases/download/v1.3.0/uber-apk-signer-1.3.0.jar'
    Sha  = 'e1299fd6fcf4da527dd53735b56127e8ea922a321128123b9c32d619bba1d835'
}
$PlatformToolsUrl = 'https://dl.google.com/android/repository/platform-tools-latest-windows.zip'

# ---------------------------------------------------------------- console helpers
function Write-Log {
    param([string]$Message, [string]$Color = 'Gray', [switch]$FileOnly)
    Add-Content -LiteralPath $script:LogFile -Value ('{0:HH:mm:ss} {1}' -f (Get-Date), $Message) -Encoding UTF8
    if (-not $FileOnly) { Write-Host $Message -ForegroundColor $Color }
}

function Start-Step {
    param([string]$Name)
    $script:StepNo++
    $script:Current = $Name
    $script:Summary[$Name] = 'NOT FINISHED'
    $pct = [Math]::Min(100, [int](100 * ($script:StepNo - 1) / $script:StepMax))
    Write-Progress -Id 1 -Activity 'QuestShift' -Status $Name -PercentComplete $pct
    Write-Log ''
    Write-Log ("[{0}/{1}] {2}" -f $script:StepNo, $script:StepMax, $Name) 'Cyan'
}

function Complete-Step {
    param([string]$Detail = '')
    $script:Summary[$script:Current] = ('OK ' + $Detail).Trim()
    Write-Log ('      OK ' + $Detail) 'Green'
}

function Read-YesNo {
    param([string]$Question)
    return ((Read-Host "$Question [y/N]") -match '^\s*y')
}

function Select-FromList {
    param([string]$Title, [string[]]$Items)
    Write-Log $Title 'Yellow'
    for ($i = 0; $i -lt $Items.Count; $i++) { Write-Log ('  {0}) {1}' -f ($i + 1), $Items[$i]) }
    while ($true) {
        $n = 0
        if ([int]::TryParse((Read-Host 'Number'), [ref]$n) -and $n -ge 1 -and $n -le $Items.Count) { return ($n - 1) }
        Write-Log 'Enter one of the listed numbers.' 'Red'
    }
}

# Run an .exe, capture stdout+stderr, never let stderr text abort the script.
function Invoke-Native {
    param([string]$Exe, [string[]]$Arguments)
    $shown = ($Arguments -join ' ') -replace '(--ksPass|--ksKeyPass|-storepass|-keypass) \S+', '$1 ****'
    Write-Log "> $Exe $shown" -FileOnly
    $ErrorActionPreference = 'Continue'   # local to this function
    $lines = @(& $Exe @Arguments 2>&1 | ForEach-Object { "$_" })
    $code = $LASTEXITCODE
    if ($lines.Count) { Write-Log ($lines -join [Environment]::NewLine) -FileOnly }
    Write-Log "exit code $code" -FileOnly
    return New-Object psobject -Property @{ Code = $code; Lines = $lines; Text = ($lines -join "`n") }
}

function Get-Tail {
    param($Result, [int]$Count = 25)
    return (@($Result.Lines) | Select-Object -Last $Count) -join [Environment]::NewLine
}

# ---------------------------------------------------------------- dependencies
function Get-VerifiedFile {
    param([hashtable]$Tool)
    $dest = Join-Path $script:ToolDir $Tool.File
    if ((Test-Path -LiteralPath $dest) -and (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash -eq $Tool.Sha) {
        return $dest
    }
    Write-Log "      Downloading $($Tool.File) ..."
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $ProgressPreference = 'SilentlyContinue'
    $part = "$dest.$([guid]::NewGuid().ToString('N')).part"
    try {
        Invoke-WebRequest -Uri $Tool.Url -OutFile $part -UseBasicParsing
        $hash = (Get-FileHash -LiteralPath $part -Algorithm SHA256).Hash
        if ($hash -ne $Tool.Sha) {
            throw "Checksum mismatch for $($Tool.File) (got $hash). Download it by hand from the official release page and check it."
        }
        Move-Item -LiteralPath $part -Destination $dest -Force
        return $dest
    } finally {
        if (Test-Path -LiteralPath $part -PathType Leaf) {
            Remove-Item -LiteralPath $part -Force -ErrorAction SilentlyContinue
        }
    }
}

function Find-Java {
    $candidates = @()
    $cmd = Get-Command java.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += @($cmd)[0].Source }
    if ($env:JAVA_HOME) { $candidates += (Join-Path $env:JAVA_HOME 'bin\java.exe') }
    foreach ($pattern in 'Eclipse Adoptium\*\bin\java.exe', 'Microsoft\jdk-*\bin\java.exe', 'Java\*\bin\java.exe') {
        $candidates += @(Get-ChildItem -Path (Join-Path $env:ProgramFiles $pattern) -ErrorAction SilentlyContinue |
            Sort-Object FullName -Descending | ForEach-Object { $_.FullName })
    }
    foreach ($java in $candidates) {
        if (-not (Test-Path -LiteralPath $java)) { continue }
        $keytool = Join-Path (Split-Path -Parent $java) 'keytool.exe'
        if (-not (Test-Path -LiteralPath $keytool)) { continue }

        $versionPreference = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        try {
            $versionOutput = @(& $java -version 2>&1 | ForEach-Object { "$_" }) -join "`n"
        } finally {
            $ErrorActionPreference = $versionPreference
        }
        if ($versionOutput -match 'version\s+"(?<major>\d+)') {
            $major = [int]$Matches['major']
            if ($major -ge 17) {
                $script:Java = $java
                $script:Keytool = $keytool
                return
            }
        }
    }
    throw "No Java JDK 17 or newer was found. Install one with:  winget install EclipseAdoptium.Temurin.17.JDK   then open a NEW PowerShell window."
}

function Find-Adb {
    $candidates = @()
    $cmd = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($cmd) { $candidates += @($cmd)[0].Source }
    $candidates += (Join-Path $script:ToolDir 'platform-tools\adb.exe')
    $candidates += (Join-Path $env:LOCALAPPDATA 'Android\Sdk\platform-tools\adb.exe')
    $candidates += (Join-Path $env:APPDATA 'SideQuest\platform-tools\adb.exe')
    foreach ($c in $candidates) {
        if ((Test-Path -LiteralPath $c) -and (Invoke-Native $c @('version')).Code -eq 0) { return $c }
    }
    Write-Log 'ADB was not found.' 'Yellow'
    if (-not (Read-YesNo "Download Google's Android platform-tools now (you accept Google's SDK licence)?")) {
        throw 'ADB is required. Install platform-tools or add adb.exe to PATH.'
    }
    $zip = Join-Path $script:ToolDir 'platform-tools.zip'
    $ProgressPreference = 'SilentlyContinue'
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    Invoke-WebRequest -Uri $PlatformToolsUrl -OutFile $zip -UseBasicParsing
    Expand-Archive -LiteralPath $zip -DestinationPath $script:ToolDir -Force
    $adb = Join-Path $script:ToolDir 'platform-tools\adb.exe'
    if (-not (Test-Path -LiteralPath $adb)) { throw 'platform-tools downloaded but adb.exe is missing.' }
    return $adb
}

# ---------------------------------------------------------------- headset
function Connect-Quest {
    param([string]$Preferred)
    [void](Invoke-Native $script:Adb @('start-server'))
    while ($true) {
        $devices = @()
        foreach ($line in (Invoke-Native $script:Adb @('devices', '-l')).Lines) {
            if ($line -match '^(\S+)\s+(device|unauthorized|offline|no permissions)\b') {
                $devices += New-Object psobject -Property @{ Serial = $Matches[1]; State = $Matches[2] }
            }
        }
        $ready = @($devices | Where-Object { $_.State -eq 'device' })
        if ($Preferred) { $ready = @($ready | Where-Object { $_.Serial -eq $Preferred }) }

        if ($ready.Count -ge 1) {
            $serial = $ready[0].Serial
            if ($ready.Count -gt 1) {
                $serial = $ready[(Select-FromList 'Several devices found. Pick the Quest:' @($ready | ForEach-Object { $_.Serial }))].Serial
            }
            $maker = (Invoke-Native $script:Adb @('-s', $serial, 'shell', 'getprop ro.product.manufacturer')).Text.Trim()
            $model = (Invoke-Native $script:Adb @('-s', $serial, 'shell', 'getprop ro.product.model')).Text.Trim()
            Write-Log "      ADB status: connected and authorized - $maker $model ($serial)" 'Green'
            if (-not $Preferred -and $maker -notmatch 'Oculus|Meta' -and -not (Read-YesNo 'This does not look like a Quest. Continue anyway?')) {
                throw 'Cancelled: device is not a Quest.'
            }
            return $serial
        }

        if (@($devices | Where-Object { $_.State -eq 'unauthorized' }).Count) {
            Write-Log '      ADB status: UNAUTHORIZED. Put the headset on and accept "Allow USB debugging" (tick Always allow).' 'Yellow'
        } elseif (@($devices | Where-Object { $_.State -eq 'offline' }).Count) {
            Write-Log '      ADB status: OFFLINE. Unplug the cable, wake the headset, plug it in again.' 'Yellow'
        } else {
            Write-Log '      ADB status: NO HEADSET. Enable Developer Mode, use a data-capable USB cable.' 'Yellow'
        }
        if ((Read-Host 'Press Enter to retry, or type Q to quit') -match '^\s*q') { throw 'No authorized headset.' }
    }
}

function Wait-Quest {
    param([string]$Serial)
    if ((Invoke-Native $script:Adb @('-s', $Serial, 'get-state')).Text.Trim() -ne 'device') {
        [void](Connect-Quest -Preferred $Serial)
    }
}

# ---------------------------------------------------------------- file selection
function Select-GameFolder {
    try {
        Add-Type -AssemblyName System.Windows.Forms
        $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
        $dialog.Description = 'Select the ORIGINAL game folder (APK + OBB)'
        $dialog.ShowNewFolderButton = $false
        $owner = New-Object System.Windows.Forms.Form
        $owner.TopMost = $true
        $result = $dialog.ShowDialog($owner)
        $owner.Dispose()
        if ($result -eq [System.Windows.Forms.DialogResult]::OK) { return $dialog.SelectedPath }
        throw 'Folder selection was cancelled.'
    } catch {
        if ($_.Exception.Message -match 'cancelled') { throw }
        Write-Log "Folder dialog unavailable: $($_.Exception.Message)" 'Yellow'
        return (Read-Host 'Paste the game folder path').Trim('" ')
    }
}

# ---------------------------------------------------------------- apktool
function Invoke-Apktool {
    param([string[]]$Arguments, [string]$What)
    $r = Invoke-Native $script:Java (@('-jar', $script:ApktoolJar) + $Arguments)
    if ($r.Code -ne 0) { throw "apktool failed to $What.`n$(Get-Tail $r)" }
}

# Apktool needs Android's framework resource table to rebuild even a minimal APK.
# Use the SDK copy instead of an empty private framework directory.
function Initialize-ApktoolFramework {
    $sdkRoots = @()
    if ($env:ANDROID_HOME) { $sdkRoots += $env:ANDROID_HOME }
    if ($env:ANDROID_SDK_ROOT) { $sdkRoots += $env:ANDROID_SDK_ROOT }
    if ($env:LOCALAPPDATA) { $sdkRoots += (Join-Path $env:LOCALAPPDATA 'Android\Sdk') }
    $frameworkApks = @()
    $appFramework = Join-Path $script:AppRoot 'framework-res.apk'
    if (Test-Path -LiteralPath $appFramework -PathType Leaf) { $frameworkApks += $appFramework }
    foreach ($root in @($sdkRoots | Select-Object -Unique)) {
        $platforms = Join-Path $root 'platforms'
        if (Test-Path -LiteralPath $platforms -PathType Container) {
            $frameworkApks += @(Get-ChildItem -LiteralPath $platforms -Directory -ErrorAction SilentlyContinue |
                Sort-Object Name -Descending | ForEach-Object {
                    $candidate = Join-Path $_.FullName 'data\res\framework-res.apk'
                    if (Test-Path -LiteralPath $candidate -PathType Leaf) { $candidate }
                })
        }
    }
    $frameworkApk = @($frameworkApks | Select-Object -First 1)
    if (-not $frameworkApk.Count) {
        throw "Android framework resources were not found. Place framework-res.apk at '$appFramework', or pull it from a connected Android device with: adb pull /system/framework/framework-res.apk `"$appFramework`". You can also point ANDROID_HOME or ANDROID_SDK_ROOT at an SDK tree containing platforms/<version>/data/res/framework-res.apk."
    }
    [void][IO.Directory]::CreateDirectory($script:Framework)
    Write-Log "      Installing Android framework resources from $frameworkApk ..."
    $r = Invoke-Native $script:Java @('-jar', $script:ApktoolJar, 'if', '-p', $script:Framework, $frameworkApk)
    Write-Log ("      Apktool framework import exit code: {0}" -f $r.Code)
    if ($r.Text) { Write-Log $r.Text }
    $cachedFrameworkFiles = @(Get-ChildItem -LiteralPath $script:Framework -File -ErrorAction SilentlyContinue)
    $cachedFrameworks = @($cachedFrameworkFiles | ForEach-Object { $_.Name })
    Write-Log ("      Apktool framework cache: " + ($cachedFrameworks -join ', '))
    if ($r.Code -ne 0) { throw "Could not install Android framework resources for Apktool.`n$(Get-Tail $r)" }
    $cachedFramework = Join-Path $script:Framework '1.apk'
    if (-not (Test-Path -LiteralPath $cachedFramework -PathType Leaf)) { throw 'Apktool did not create framework cache entry 1.apk.' }
    Write-Log ("      Cached framework size: {0} bytes" -f (Get-Item -LiteralPath $cachedFramework).Length)
    if ($env:ANDROID_HOME) {
        $aapt = Join-Path $env:ANDROID_HOME 'build-tools\35.0.0\aapt.exe'
        if (Test-Path -LiteralPath $aapt -PathType Leaf) {
            $resourceCheck = Invoke-Native $aapt @('dump', 'resources', $cachedFramework)
            if ($resourceCheck.Code -ne 0) { throw "Cached framework resource table is unreadable.`n$(Get-Tail $resourceCheck)" }
            $foundAttrs = @($resourceCheck.Lines | Where-Object { $_ -match 'android:attr/(compileSdkVersion|versionCode|minSdkVersion|label)' })
            Write-Log ("      Cached framework manifest attributes: " + ($foundAttrs -join ' | '))
        }
    }
}

# Ensure Apktool's YAML includes Android framework resource ID 1 for manifest linking.
# Preserve existing framework IDs, tags, and the file's original newline style.
function Ensure-ApktoolFrameworkMetadata {
    param([Parameter(Mandatory = $true)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) {
        throw "Apktool metadata file was not found: $Path"
    }

    $text = [IO.File]::ReadAllText($Path)
    $lf = [string][char]10
    $cr = [string][char]13
    $crlf = $cr + $lf
    $newline = $lf
    if ($text.Contains($crlf)) { $newline = $crlf }
    elseif ($text.Contains($cr)) { $newline = $cr }
    $hasFinalNewline = $text.EndsWith($lf) -or $text.EndsWith($cr)

    $rawLines = [regex]::Split($text, '\r\n|\n|\r')
    if ($hasFinalNewline -and $rawLines.Count -gt 0) {
        $rawLines = $rawLines[0..($rawLines.Count - 2)]
    }
    $lines = New-Object 'System.Collections.Generic.List[string]'
    foreach ($line in $rawLines) { [void]$lines.Add($line) }

    $section = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $isFrameworkSection = ($lines[$i] -match '^usesFramework:\s*(?:#.*)?
            $section = $i
            break
        }
    }

    $changed = $false
    if ($section -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne '') {
            [void]$lines.Add('')
        }
        [void]$lines.Add('usesFramework:')
        [void]$lines.Add('  ids:')
        [void]$lines.Add('  - 1')
        [void]$lines.Add('  tag: null')
        $changed = $true
    } else {
        if ($lines[$section] -match '^usesFramework:\s*null') {
            $lines[$section] = 'usesFramework:'
            $changed = $true
        }

        $sectionEnd = $lines.Count
        for ($i = $section + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^[^\s#][^:]*:') {
                $sectionEnd = $i
                break
            }
        }

        $idsIndex = -1
        for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^(\s+)ids:\s*(.*?)\s*$') {
                $idsIndex = $i
                break
            }
        }

        if ($idsIndex -lt 0) {
            $insertAt = $sectionEnd
            for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
                if ($lines[$i] -match '^\s+tag:') { $insertAt = $i; break }
            }
            $lines.Insert($insertAt, '  - 1')
            $lines.Insert($insertAt, '  ids:')
            $changed = $true
        } else {
            $indent = $Matches[1]
            $inline = $Matches[2]
            if ($inline -match '^\[(.*?)\]$') {
                $inlineValues = $Matches[1]
                $values = @()
                foreach ($value in ($inlineValues -split ',')) {
                    $value = $value.Trim()
                    if ($value -match '^\d+$' -and $values -notcontains $value) {
                        $values += $value
                    }
                }
                if ($values -notcontains '1') { $values += '1' }
                $lines[$idsIndex] = $indent + 'ids:'
                $insertAt = $idsIndex + 1
                foreach ($value in $values) {
                    $lines.Insert($insertAt, $indent + '- ' + $value)
                    $insertAt++
                }
                $changed = $true
            } else {
                $listEnd = $idsIndex + 1
                $hasFrameworkId = $false
                while ($listEnd -lt $sectionEnd -and $lines[$listEnd] -match '^\s*-\s*(\d+)\s*(?:#.*)?$') {
                    if ($Matches[1] -eq '1') { $hasFrameworkId = $true }
                    $listEnd++
                }
                if (-not $hasFrameworkId) {
                    $lines.Insert($listEnd, $indent + '- 1')
                    $changed = $true
                }
            }
        }
    }

    if ($changed) {
        $result = $lines -join $newline
        if ($hasFinalNewline) { $result += $newline }
        [IO.File]::WriteAllText($Path, $result, (New-Object System.Text.UTF8Encoding($false)))
    }
    return $changed
}

# Decode only the manifest/resources and report what the APK really contains.
function Get-ApkInfo {
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        if (Ensure-ApktoolFrameworkMetadata -Path $apktoolYml) {
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode -or
            $lines[$i] -match '^usesFramework:\s*null\s*(?:#.*)?
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
            $section = $i
            break
        }
    }

    $changed = $false
    if ($section -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne '') {
            [void]$lines.Add('')
        }
        [void]$lines.Add('usesFramework:')
        [void]$lines.Add('  ids:')
        [void]$lines.Add('  - 1')
        [void]$lines.Add('  tag: null')
        $changed = $true
    } else {
        if ($lines[$section] -match '^usesFramework:\s*null') {
            $lines[$section] = 'usesFramework:'
            $changed = $true
        }

        $sectionEnd = $lines.Count
        for ($i = $section + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^[^\s#][^:]*:') {
                $sectionEnd = $i
                break
            }
        }

        $idsIndex = -1
        for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^(\s+)ids:\s*(.*?)\s*
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                $idsIndex = $i
                break
            }
        }

        if ($idsIndex -lt 0) {
            $insertAt = $sectionEnd
            for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
                if ($lines[$i] -match '^\s+tag:') { $insertAt = $i; break }
            }
            $lines.Insert($insertAt, '  - 1')
            $lines.Insert($insertAt, '  ids:')
            $changed = $true
        } else {
            $indent = $Matches[1]
            $inline = $Matches[2]
            if ($inline -match '^\[(.*?)\]
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                $values = @()
                $inlineValues = $Matches[1]
                foreach ($value in ($inlineValues -split ',')) {
                    $value = $value.Trim()
                    if ($value -match '^\d+
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode -and $values -notcontains $value) { $values += $value }
                }
                if ($values -notcontains '1') { $values += '1' }
                $lines[$idsIndex] = $indent + 'ids:'
                $insertAt = $idsIndex + 1
                foreach ($value in $values) {
                    $lines.Insert($insertAt, $indent + '- ' + $value)
                    $insertAt++
                }
                $changed = $true
            } else {
                $listEnd = $idsIndex + 1
                $hasFrameworkId = $false
                while ($listEnd -lt $sectionEnd -and $lines[$listEnd] -match '^\s*-\s*(\d+)\s*(?:#.*)?
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                    if ($Matches[1] -eq '1') { $hasFrameworkId = $true }
                    $listEnd++
                }
                if (-not $hasFrameworkId) {
                    $lines.Insert($listEnd, $indent + '- 1')
                    $changed = $true
                }
            }
        }
    }

    if ($changed) {
        $result = $lines -join $newline
        if ($hasFinalNewline) { $result += $newline }
        [IO.File]::WriteAllText($Path, $result, (New-Object System.Text.UTF8Encoding($false)))
    }
    return $changed
}

# Decode only the manifest/resources and report what the APK really contains.
function Get-ApkInfo {
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) -or ($lines[$i] -match '^usesFramework:\s*null\s*(?:#.*)?
            $section = $i
            break
        }
    }

    $changed = $false
    if ($section -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne '') {
            [void]$lines.Add('')
        }
        [void]$lines.Add('usesFramework:')
        [void]$lines.Add('  ids:')
        [void]$lines.Add('  - 1')
        [void]$lines.Add('  tag: null')
        $changed = $true
    } else {
        if ($lines[$section] -match '^usesFramework:\s*null') {
            $lines[$section] = 'usesFramework:'
            $changed = $true
        }

        $sectionEnd = $lines.Count
        for ($i = $section + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^[^\s#][^:]*:') {
                $sectionEnd = $i
                break
            }
        }

        $idsIndex = -1
        for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^(\s+)ids:\s*(.*?)\s*$') {
                $idsIndex = $i
                break
            }
        }

        if ($idsIndex -lt 0) {
            $insertAt = $sectionEnd
            for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
                if ($lines[$i] -match '^\s+tag:') { $insertAt = $i; break }
            }
            $lines.Insert($insertAt, '  - 1')
            $lines.Insert($insertAt, '  ids:')
            $changed = $true
        } else {
            $indent = $Matches[1]
            $inline = $Matches[2]
            if ($inline -match '^\[(.*?)\]$') {
                $inlineValues = $Matches[1]
                $values = @()
                foreach ($value in ($inlineValues -split ',')) {
                    $value = $value.Trim()
                    if ($value -match '^\d+$' -and $values -notcontains $value) {
                        $values += $value
                    }
                }
                if ($values -notcontains '1') { $values += '1' }
                $lines[$idsIndex] = $indent + 'ids:'
                $insertAt = $idsIndex + 1
                foreach ($value in $values) {
                    $lines.Insert($insertAt, $indent + '- ' + $value)
                    $insertAt++
                }
                $changed = $true
            } else {
                $listEnd = $idsIndex + 1
                $hasFrameworkId = $false
                while ($listEnd -lt $sectionEnd -and $lines[$listEnd] -match '^\s*-\s*(\d+)\s*(?:#.*)?$') {
                    if ($Matches[1] -eq '1') { $hasFrameworkId = $true }
                    $listEnd++
                }
                if (-not $hasFrameworkId) {
                    $lines.Insert($listEnd, $indent + '- 1')
                    $changed = $true
                }
            }
        }
    }

    if ($changed) {
        $result = $lines -join $newline
        if ($hasFinalNewline) { $result += $newline }
        [IO.File]::WriteAllText($Path, $result, (New-Object System.Text.UTF8Encoding($false)))
    }
    return $changed
}

# Decode only the manifest/resources and report what the APK really contains.
function Get-ApkInfo {
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        if (Ensure-ApktoolFrameworkMetadata -Path $apktoolYml) {
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode -or
            $lines[$i] -match '^usesFramework:\s*null\s*(?:#.*)?
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
            $section = $i
            break
        }
    }

    $changed = $false
    if ($section -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne '') {
            [void]$lines.Add('')
        }
        [void]$lines.Add('usesFramework:')
        [void]$lines.Add('  ids:')
        [void]$lines.Add('  - 1')
        [void]$lines.Add('  tag: null')
        $changed = $true
    } else {
        if ($lines[$section] -match '^usesFramework:\s*null') {
            $lines[$section] = 'usesFramework:'
            $changed = $true
        }

        $sectionEnd = $lines.Count
        for ($i = $section + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^[^\s#][^:]*:') {
                $sectionEnd = $i
                break
            }
        }

        $idsIndex = -1
        for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^(\s+)ids:\s*(.*?)\s*
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                $idsIndex = $i
                break
            }
        }

        if ($idsIndex -lt 0) {
            $insertAt = $sectionEnd
            for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
                if ($lines[$i] -match '^\s+tag:') { $insertAt = $i; break }
            }
            $lines.Insert($insertAt, '  - 1')
            $lines.Insert($insertAt, '  ids:')
            $changed = $true
        } else {
            $indent = $Matches[1]
            $inline = $Matches[2]
            if ($inline -match '^\[(.*?)\]
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                $values = @()
                $inlineValues = $Matches[1]
                foreach ($value in ($inlineValues -split ',')) {
                    $value = $value.Trim()
                    if ($value -match '^\d+
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode -and $values -notcontains $value) { $values += $value }
                }
                if ($values -notcontains '1') { $values += '1' }
                $lines[$idsIndex] = $indent + 'ids:'
                $insertAt = $idsIndex + 1
                foreach ($value in $values) {
                    $lines.Insert($insertAt, $indent + '- ' + $value)
                    $insertAt++
                }
                $changed = $true
            } else {
                $listEnd = $idsIndex + 1
                $hasFrameworkId = $false
                while ($listEnd -lt $sectionEnd -and $lines[$listEnd] -match '^\s*-\s*(\d+)\s*(?:#.*)?
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                    if ($Matches[1] -eq '1') { $hasFrameworkId = $true }
                    $listEnd++
                }
                if (-not $hasFrameworkId) {
                    $lines.Insert($listEnd, $indent + '- 1')
                    $changed = $true
                }
            }
        }
    }

    if ($changed) {
        $result = $lines -join $newline
        if ($hasFinalNewline) { $result += $newline }
        [IO.File]::WriteAllText($Path, $result, (New-Object System.Text.UTF8Encoding($false)))
    }
    return $changed
}

# Decode only the manifest/resources and report what the APK really contains.
function Get-ApkInfo {
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode)
        if ($isFrameworkSection) {
            $section = $i
            break
        }
    }

    $changed = $false
    if ($section -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne '') {
            [void]$lines.Add('')
        }
        [void]$lines.Add('usesFramework:')
        [void]$lines.Add('  ids:')
        [void]$lines.Add('  - 1')
        [void]$lines.Add('  tag: null')
        $changed = $true
    } else {
        if ($lines[$section] -match '^usesFramework:\s*null') {
            $lines[$section] = 'usesFramework:'
            $changed = $true
        }

        $sectionEnd = $lines.Count
        for ($i = $section + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^[^\s#][^:]*:') {
                $sectionEnd = $i
                break
            }
        }

        $idsIndex = -1
        for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^(\s+)ids:\s*(.*?)\s*$') {
                $idsIndex = $i
                break
            }
        }

        if ($idsIndex -lt 0) {
            $insertAt = $sectionEnd
            for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
                if ($lines[$i] -match '^\s+tag:') { $insertAt = $i; break }
            }
            $lines.Insert($insertAt, '  - 1')
            $lines.Insert($insertAt, '  ids:')
            $changed = $true
        } else {
            $indent = $Matches[1]
            $inline = $Matches[2]
            if ($inline -match '^\[(.*?)\]$') {
                $inlineValues = $Matches[1]
                $values = @()
                foreach ($value in ($inlineValues -split ',')) {
                    $value = $value.Trim()
                    if ($value -match '^\d+$' -and $values -notcontains $value) {
                        $values += $value
                    }
                }
                if ($values -notcontains '1') { $values += '1' }
                $lines[$idsIndex] = $indent + 'ids:'
                $insertAt = $idsIndex + 1
                foreach ($value in $values) {
                    $lines.Insert($insertAt, $indent + '- ' + $value)
                    $insertAt++
                }
                $changed = $true
            } else {
                $listEnd = $idsIndex + 1
                $hasFrameworkId = $false
                while ($listEnd -lt $sectionEnd -and $lines[$listEnd] -match '^\s*-\s*(\d+)\s*(?:#.*)?$') {
                    if ($Matches[1] -eq '1') { $hasFrameworkId = $true }
                    $listEnd++
                }
                if (-not $hasFrameworkId) {
                    $lines.Insert($listEnd, $indent + '- 1')
                    $changed = $true
                }
            }
        }
    }

    if ($changed) {
        $result = $lines -join $newline
        if ($hasFinalNewline) { $result += $newline }
        [IO.File]::WriteAllText($Path, $result, (New-Object System.Text.UTF8Encoding($false)))
    }
    return $changed
}

# Decode only the manifest/resources and report what the APK really contains.
function Get-ApkInfo {
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        if (Ensure-ApktoolFrameworkMetadata -Path $apktoolYml) {
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode -or
            $lines[$i] -match '^usesFramework:\s*null\s*(?:#.*)?
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
            $section = $i
            break
        }
    }

    $changed = $false
    if ($section -lt 0) {
        if ($lines.Count -gt 0 -and $lines[$lines.Count - 1] -ne '') {
            [void]$lines.Add('')
        }
        [void]$lines.Add('usesFramework:')
        [void]$lines.Add('  ids:')
        [void]$lines.Add('  - 1')
        [void]$lines.Add('  tag: null')
        $changed = $true
    } else {
        if ($lines[$section] -match '^usesFramework:\s*null') {
            $lines[$section] = 'usesFramework:'
            $changed = $true
        }

        $sectionEnd = $lines.Count
        for ($i = $section + 1; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '^[^\s#][^:]*:') {
                $sectionEnd = $i
                break
            }
        }

        $idsIndex = -1
        for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
            if ($lines[$i] -match '^(\s+)ids:\s*(.*?)\s*
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                $idsIndex = $i
                break
            }
        }

        if ($idsIndex -lt 0) {
            $insertAt = $sectionEnd
            for ($i = $section + 1; $i -lt $sectionEnd; $i++) {
                if ($lines[$i] -match '^\s+tag:') { $insertAt = $i; break }
            }
            $lines.Insert($insertAt, '  - 1')
            $lines.Insert($insertAt, '  ids:')
            $changed = $true
        } else {
            $indent = $Matches[1]
            $inline = $Matches[2]
            if ($inline -match '^\[(.*?)\]
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                $values = @()
                $inlineValues = $Matches[1]
                foreach ($value in ($inlineValues -split ',')) {
                    $value = $value.Trim()
                    if ($value -match '^\d+
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode -and $values -notcontains $value) { $values += $value }
                }
                if ($values -notcontains '1') { $values += '1' }
                $lines[$idsIndex] = $indent + 'ids:'
                $insertAt = $idsIndex + 1
                foreach ($value in $values) {
                    $lines.Insert($insertAt, $indent + '- ' + $value)
                    $insertAt++
                }
                $changed = $true
            } else {
                $listEnd = $idsIndex + 1
                $hasFrameworkId = $false
                while ($listEnd -lt $sectionEnd -and $lines[$listEnd] -match '^\s*-\s*(\d+)\s*(?:#.*)?
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode) {
                    if ($Matches[1] -eq '1') { $hasFrameworkId = $true }
                    $listEnd++
                }
                if (-not $hasFrameworkId) {
                    $lines.Insert($listEnd, $indent + '- 1')
                    $changed = $true
                }
            }
        }
    }

    if ($changed) {
        $result = $lines -join $newline
        if ($hasFinalNewline) { $result += $newline }
        [IO.File]::WriteAllText($Path, $result, (New-Object System.Text.UTF8Encoding($false)))
    }
    return $changed
}

# Decode only the manifest/resources and report what the APK really contains.
function Get-ApkInfo {
    param([string]$Apk, [string]$OutDir)
    Invoke-Apktool @('d', '-s', '-f', '-p', $script:Framework, '-o', $OutDir, $Apk) 'read the APK'
    $xml = New-Object System.Xml.XmlDocument
    $xml.Load((Join-Path $OutDir 'AndroidManifest.xml'))
    $yml = [IO.File]::ReadAllText((Join-Path $OutDir 'apktool.yml'))
    $xmlPackage = $xml.DocumentElement.GetAttribute('package')
    $effective = $xmlPackage
    if ($yml -match '(?m)^\s*renameManifestPackage:\s*[''"]?([A-Za-z][\w.]*)' -and $Matches[1] -ne 'null') {
        $effective = $Matches[1]
    }
    $versionCode = ''
    if ($yml -match '(?m)^\s*versionCode:\s*\D?(\d+)') { $versionCode = $Matches[1] }
    $split = $xml.OuterXml -match 'isSplitRequired="true"|requiredSplitTypes="[^"]+"|com\.android\.vending\.splits\.required'
    return New-Object psobject -Property @{
        Package = $effective; XmlPackage = $xmlPackage; VersionCode = $versionCode; IsSplit = $split
    }
}

function Test-PackagePathCompatibility {
    param([string]$Old, [string]$New, [string]$Mode)
    if ($Mode -ne 'Full') { return $true }
    if ($New.StartsWith($Old + '.', [StringComparison]::Ordinal)) { return $false }
    if ($Old.StartsWith($New + '.', [StringComparison]::Ordinal)) { return $false }
    return $true
}

# ---------------------------------------------------------------- package rewriting
# True when a dotted name is (or is inside) one of the app's own Java classes.
function Test-IsClassName {
    param([string]$Name, $Classes, [string]$Old)
    $parts = $Name.Split('.')
    for ($i = $Old.Split('.').Count; $i -lt $parts.Count; $i++) {
        if ($Classes.Contains(($parts[0..$i] -join '.'))) { return $true }
    }
    return $false
}

# Replace the package ID in a piece of text. Matching is case-sensitive and on whole
# tokens, so renaming com.a.game leaves com.a.gamepad alone.
function Convert-PackageText {
    param([string]$Text, [string]$Old, [string]$New, [string]$Mode, $Classes)
    if ($Mode -eq 'Full') {
        $oldPath = $Old.Replace('.', '/')
        $newPath = $New.Replace('.', '/')
        $Text = $Text.Replace("L$oldPath/", "L$newPath/")                       # Lcom/old/Class;
        $Text = [regex]::Replace($Text, '(?<![\w$/])' + [regex]::Escape($oldPath) + '(?=/)', $newPath)
    }
    $pattern = '(?<![\w$.])' + [regex]::Escape($Old) + '(?:\.[\w$]+)*(?![\w$])'
    $evaluator = [System.Text.RegularExpressions.MatchEvaluator] {
        param($m)
        if ($Mode -ne 'Full' -and (Test-IsClassName $m.Value $Classes $Old)) { return $m.Value }
        return $New + $m.Value.Substring($Old.Length)
    }
    return [regex]::Replace($Text, $pattern, $evaluator)
}

function Update-Manifest {
    param([string]$Path, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)
    $ns = 'http://schemas.android.com/apk/res/android'
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.Load($Path)
    $components = 'application', 'activity', 'activity-alias', 'service', 'receiver', 'provider', 'instrumentation'
    $classAttrs = 'targetActivity', 'parentActivityName', 'backupAgent', 'manageSpaceActivity',
                  'appComponentFactory', 'zygotePreloadName'

    foreach ($node in @($doc.SelectNodes('//*'))) {
        # <queries> names OTHER apps; leave the whole block alone.
        if ($node.SelectNodes('ancestor-or-self::queries').Count) { continue }
        foreach ($attr in @($node.Attributes)) {
            if ($attr.Name -eq 'package' -or $attr.Prefix -eq 'xmlns') { continue }
            # meta-data names are often class names, which cannot be checked without smali.
            if ($Mode -eq 'Manifest' -and $node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'name') { continue }
            $isClass = $attr.NamespaceURI -eq $ns -and (
                ($attr.LocalName -eq 'name' -and $components -contains $node.LocalName) -or
                ($classAttrs -contains $attr.LocalName))
            if ($node.LocalName -eq 'meta-data' -and $attr.LocalName -eq 'value' -and
                $node.GetAttribute('name', $ns) -match 'PARENT_ACTIVITY$') { $isClass = $true }
            $value = $attr.Value
            if ($isClass -and $value) {
                # ".Main" and "Main" are relative to the ORIGINAL package: make them absolute first.
                if ($value.StartsWith('.')) { $value = $XmlPackage + $value }
                elseif (-not $value.Contains('.')) { $value = "$XmlPackage.$value" }
                if ($Mode -eq 'Full') { $value = Convert-PackageText $value $Old $New $Mode $Classes }
            } else {
                $value = Convert-PackageText $value $Old $New $Mode $Classes
            }
            if ($value -cne $attr.Value) { $attr.Value = $value }
        }
    }
    $doc.DocumentElement.SetAttribute('package', $New)
    $writer = New-Object System.IO.StreamWriter($Path, $false, (New-Object System.Text.UTF8Encoding($false)))
    try { $doc.Save($writer) } finally { $writer.Close() }
}

# Search a (possibly huge) binary file for ASCII strings, 4 MB at a time.
function Test-FileContains {
    param([string]$Path, [string[]]$Needles)
    $latin1 = [System.Text.Encoding]::GetEncoding(28591)
    $buffer = New-Object byte[] (4MB)
    $tail = ''
    $stream = [IO.File]::OpenRead($Path)
    try {
        while (($read = $stream.Read($buffer, 0, $buffer.Length)) -gt 0) {
            $chunk = $tail + $latin1.GetString($buffer, 0, $read)
            foreach ($n in $Needles) {
                if ($chunk.IndexOf($n, [StringComparison]::Ordinal) -ge 0) { return $true }
            }
            $tail = $chunk.Substring([Math]::Max(0, $chunk.Length - 512))
        }
    } finally { $stream.Close() }
    return $false
}

# Names of the app's own Java classes, taken from the decoded smali folders.
function Get-OwnClasses {
    param([string]$Decoded, [string]$Old)
    $set = New-Object 'System.Collections.Generic.HashSet[string]'
    foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
        $dir = Join-Path $smali.FullName $Old.Replace('.', '\')
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Recurse -File -Filter '*.smali') {
            $rel = $f.FullName.Substring($smali.FullName.Length + 1)
            $name = ($rel -replace '(\.\d+)?\.smali$', '') -replace '[\\/]', '.'
            [void]$set.Add($name)
        }
    }
    return , $set
}

function Update-DecodedApp {
    param([string]$Decoded, [string]$Old, [string]$XmlPackage, [string]$New, [string]$Mode, $Classes)

    Update-Manifest (Join-Path $Decoded 'AndroidManifest.xml') $Old $XmlPackage $New $Mode $Classes

    # Resource XML (file providers, layouts, shortcuts) and, unless Manifest mode, smali code.
    # Manifest mode skips this: layouts can name classes and we have no class list.
    $files = @()
    if ($Mode -ne 'Manifest') {
        $res = Join-Path $Decoded 'res'
        if (Test-Path -LiteralPath $res) { $files += @(Get-ChildItem -LiteralPath $res -Recurse -File -Filter '*.xml') }
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $files += @(Get-ChildItem -LiteralPath $smali.FullName -Recurse -File -Filter '*.smali')
        }
    }
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $oldPath = $Old.Replace('.', '/')
    $i = 0; $changed = 0
    foreach ($f in $files) {
        $i++
        if ($i % 500 -eq 0) {
            Write-Progress -Id 2 -ParentId 1 -Activity 'Rewriting references' -Status "$i / $($files.Count)" -PercentComplete (100 * $i / $files.Count)
        }
        $text = [IO.File]::ReadAllText($f.FullName)
        if ($text.IndexOf($Old, [StringComparison]::Ordinal) -lt 0 -and
            $text.IndexOf($oldPath, [StringComparison]::Ordinal) -lt 0) { continue }
        $updated = Convert-PackageText $text $Old $New $Mode $Classes
        if ($updated -cne $text) { [IO.File]::WriteAllText($f.FullName, $updated, $utf8); $changed++ }
    }
    Write-Progress -Id 2 -Activity 'Rewriting references' -Completed

    # Full mode: move smali folders com\old\app -> com\new\app (via a holding folder,
    # which also handles a new ID nested inside the old one).
    if ($Mode -eq 'Full') {
        foreach ($smali in @(Get-ChildItem -LiteralPath $Decoded -Directory | Where-Object { $_.Name -like 'smali*' })) {
            $from = Join-Path $smali.FullName $Old.Replace('.', '\')
            if (-not (Test-Path -LiteralPath $from)) { continue }
            $hold = Join-Path $Decoded ('_hold_' + $smali.Name)
            $to = Join-Path $smali.FullName $New.Replace('.', '\')
            Move-Item -LiteralPath $from -Destination $hold
            if (Test-Path -LiteralPath $to) {
                if (@(Get-ChildItem -LiteralPath $to -Force).Count) {
                    throw "The new ID collides with code already in the APK ($New). Choose another ID."
                }
                Remove-Item -LiteralPath $to
            }
            [void][IO.Directory]::CreateDirectory((Split-Path -Parent $to))
            Move-Item -LiteralPath $hold -Destination $to
        }
    }

    # apktool.yml must not override the package we just wrote.
    $ymlPath = Join-Path $Decoded 'apktool.yml'
    $yml = [IO.File]::ReadAllText($ymlPath)
    $yml = [regex]::Replace($yml, '(?m)^([ \t]*renameManifestPackage:)[^\r\n]*', '$1 null')
    [IO.File]::WriteAllText($ymlPath, $yml, $utf8)
    Write-Log "      Updated the manifest and $changed other file(s)."
}

# ---------------------------------------------------------------- signing
# One key is created per PC and reused, so later rebuilds can update in place.
function Get-SigningKey {
    $store = Join-Path $script:KeyDir 'quest-rename.jks'
    $passFile = Join-Path $script:KeyDir 'quest-rename.pass.txt'
    if (-not (Test-Path -LiteralPath $store)) {
        $password = [guid]::NewGuid().ToString('N')
        [IO.File]::WriteAllText($passFile, $password)
        $r = Invoke-Native $script:Keytool @('-genkeypair', '-keystore', $store, '-storetype', 'JKS', '-alias', 'questrename',
            '-keyalg', 'RSA', '-keysize', '2048', '-validity', '10000', '-storepass', $password, '-keypass', $password,
            '-dname', 'CN=Quest APK Rename')
        if ($r.Code -ne 0) { throw "Could not create the signing key.`n$(Get-Tail $r)" }
        Write-Log "      New signing key created. BACK UP this folder: $($script:KeyDir)" 'Yellow'
    }
    if (-not (Test-Path -LiteralPath $passFile)) { throw "Password file missing: $passFile" }
    return @{ Store = $store; Password = [IO.File]::ReadAllText($passFile).Trim() }
}

# ---------------------------------------------------------------- transfer
function ConvertTo-ShellArg {
    param([string]$Value)
    return "'" + ($Value -replace "'", "'\''") + "'"
}

function Get-RemoteSize {
    param([string]$Serial, [string]$Remote)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "stat -c %s $(ConvertTo-ShellArg $Remote)")
    $size = [int64]0
    if ($r.Code -eq 0 -and [int64]::TryParse($r.Text.Trim(), [ref]$size)) { return $size }
    return [int64]-1
}

function Test-RemoteHash {
    param([string]$Serial, [string]$Remote, [string]$Local)
    $r = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "md5sum $(ConvertTo-ShellArg $Remote)")
    if ($r.Code -ne 0) { return $false }
    return ($r.Text.Trim().Split(' ')[0] -eq (Get-FileHash -LiteralPath $Local -Algorithm MD5).Hash)
}

function Send-ObbFile {
    param([string]$Serial, [string]$Local, [string]$Remote)
    $length = (Get-Item -LiteralPath $Local).Length
    $parent = $Remote.Substring(0, $Remote.LastIndexOf('/'))
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        $mk = Invoke-Native $script:Adb @('-s', $Serial, 'shell', "mkdir -p $(ConvertTo-ShellArg $parent)")
        if ($mk.Code -ne 0) { Write-Log "      mkdir failed: $($mk.Text)" 'Yellow' }
        # Resume support: skip a file that is already there and identical.
        if ((Get-RemoteSize $Serial $Remote) -eq $length -and (Test-RemoteHash $Serial $Remote $Local)) {
            Write-Log '      Already on the headset and identical, skipped.'
            return
        }
        # Start-Process keeps adb's own percentage display visible.
        $p = Start-Process -FilePath $script:Adb -NoNewWindow -Wait -PassThru `
            -ArgumentList ('-s {0} push "{1}" "{2}"' -f $Serial, $Local, $Remote)
        if ($p.ExitCode -eq 0 -and (Get-RemoteSize $Serial $Remote) -eq $length) {
            if (-not $HashCheck -or (Test-RemoteHash $Serial $Remote $Local)) { return }
        }
        Write-Log "      Transfer attempt $try failed or incomplete." 'Yellow'
        if ($try -lt 3) { [void](Read-Host 'Check the cable and headset, then press Enter to retry') }
    }
    throw "Could not transfer $Local after 3 attempts."
}

function Install-Apk {
    param([string]$Serial, [string]$Apk)
    for ($try = 1; $try -le 3; $try++) {
        Wait-Quest $Serial
        Write-Log '      Installing (large APKs can take several minutes) ...'
        $r = Invoke-Native $script:Adb @('-s', $Serial, 'install', '-r', $Apk)
        if ($r.Code -eq 0 -and $r.Text -match '(?m)^Success') { return }
        $hint = 'See the troubleshooting section of the README.'
        if ($r.Text -match 'UPDATE_INCOMPATIBLE') { $hint = 'This ID is already installed with a different signing key. Pick another ID, or back up saves and uninstall it yourself.' }
        elseif ($r.Text -match 'CONFLICTING_PROVIDER') { $hint = 'A content provider name clashes with an installed app. Try -RenameMode Full, or uninstall the original.' }
        elseif ($r.Text -match 'DUPLICATE_PERMISSION') { $hint = 'A custom permission is still owned by the original app. Uninstall the original (back up saves first).' }
        elseif ($r.Text -match 'INSUFFICIENT_STORAGE') { $hint = 'Free some space on the headset.' }
        elseif ($r.Text -match 'VERSION_DOWNGRADE') { $hint = 'A newer version of this ID is installed.' }
        if ($r.Text -match 'device offline|not found|closed|no devices|protocol fault|failed to read' -and $try -lt 3) {
            Write-Log '      Connection dropped during install, retrying.' 'Yellow'
            continue
        }
        throw "APK install failed. $hint`n$(Get-Tail $r 8)"
    }
}

# ================================================================ main
$work = Join-Path $env:TEMP ('qar_' + [guid]::NewGuid().ToString('N').Substring(0, 8))
$script:Framework = Join-Path $work 'framework'
$out = $null
$exitCode = 1
try {
    Write-Log '=== QuestShift APK package renamer ===' 'White'
    Write-Log 'Your original files are only read. Everything new goes to a separate output folder.'
    Write-Log "Log file: $($script:LogFile)"
    if ($SkipInstall) { $script:StepMax = 7 }

    Start-Step 'Check tools'
    Find-Java
    $script:ApktoolJar = Get-VerifiedFile $Apktool
    $signerJar = Get-VerifiedFile $Signer
    $serial = $null
    if (-not $SkipInstall) { $script:Adb = Find-Adb }
    Complete-Step 'Java, apktool, signer ready'

    if (-not $SkipInstall) {
        Start-Step 'Check headset'
        $serial = Connect-Quest
        Complete-Step $serial
    }

    Start-Step 'Select game files'
    if (-not $GameFolder) { $GameFolder = Select-GameFolder }
    if (-not (Test-Path -LiteralPath $GameFolder -PathType Container)) { throw "Folder not found: $GameFolder" }
    $source = [IO.Path]::GetFullPath((Get-Item -LiteralPath $GameFolder).FullName)

    $apks = @(Get-ChildItem -LiteralPath $source -Recurse -File | Where-Object { $_.Extension -eq '.apk' })
    if (-not $apks.Count) { throw "No .apk file found in $source" }
    $apk = $apks[0]
    if ($apks.Count -gt 1) {
        $apk = $apks[(Select-FromList 'Several APKs found. Which one is the game?' @($apks | ForEach-Object { $_.FullName }))]
    }
    if (@(Get-ChildItem -LiteralPath $apk.DirectoryName -File -Filter 'split_*.apk').Count) {
        throw 'This is a split APK set (split_*.apk). This script only supports a single, complete APK.'
    }

    [void][IO.Directory]::CreateDirectory($work)
    Initialize-ApktoolFramework
    $info = Get-ApkInfo $apk.FullName (Join-Path $work 'original')
    $old = $info.Package
    if (-not $old) { throw 'Could not read the original package ID.' }
    if ($info.IsSplit) { throw 'The manifest says this APK needs split APKs. A single APK cannot be rebuilt from it safely.' }
    Write-Log "      APK: $($apk.Name)"
    Write-Log "      Original package ID: $old (versionCode $($info.VersionCode))" 'White'
    Complete-Step

    # ---------- new ID
    Start-Step 'Choose the new package ID'
    $keywords = 'abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null' -split ' '
    while ($true) {
        if (-not $NewPackageId) {
            $typed = Read-Host 'New package ID (example: com.hello.batman)'
            if ($null -eq $typed) { throw 'No package ID was entered.' }
            $NewPackageId = $typed.Trim()
        }
        $problem = $null
        if ($NewPackageId -notmatch '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z][A-Za-z0-9_]*)+$') {
            $problem = 'Use 2+ parts separated by dots; each starts with a letter; letters, digits, _ only.'
        } elseif ($NewPackageId.Length -gt 200) { $problem = 'Too long.' }
        elseif (@($NewPackageId.Split('.') | Where-Object { $keywords -ccontains $_ }).Count) { $problem = 'A part is a reserved Java word.' }
        elseif ($NewPackageId -eq $old) { $problem = 'That is the current ID.' }
        elseif (-not (Test-PackagePathCompatibility $old $NewPackageId $RenameMode)) {
            $problem = 'Full mode cannot safely move a package to a parent or child of the original ID. Use ApplicationId or Manifest mode, or choose a separate package namespace.'
        }
        if (-not $problem) { break }
        Write-Log "      $problem" 'Red'
        $NewPackageId = $null
    }
    $new = $NewPackageId
    if (-not $SkipInstall) {
        $existing = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if ($existing -ccontains "package:$new" -and -not (Read-YesNo "$new is already installed. Try to update it?")) {
            throw 'Cancelled: package ID already in use.'
        }
    }
    Complete-Step "$old -> $new"

    # ---------- find OBB data
    Start-Step 'Locate OBB data'
    $dirs = @(Get-ChildItem -LiteralPath $source -Recurse -Directory)
    if ((Split-Path -Leaf $source) -eq $old) { $dirs += Get-Item -LiteralPath $source }
    $obbDirs = @($dirs | Where-Object { $_.Name -eq $old })
    if (-not $obbDirs.Count) {
        $obbDirs = @(@($dirs) + @(Get-Item -LiteralPath $source) | Where-Object {
            @(Get-ChildItem -LiteralPath $_.FullName -File -Filter '*.obb').Count })
    }
    $obbRoot = $null
    $obbFiles = @()
    if ($obbDirs.Count) {
        $chosen = $obbDirs[0]
        if ($obbDirs.Count -gt 1) {
            $chosen = $obbDirs[(Select-FromList 'Several possible OBB folders:' @($obbDirs | ForEach-Object { $_.FullName }))]
        }
        $obbRoot = [IO.Path]::GetFullPath($chosen.FullName)
        if ($chosen.Name -ne $old) {
            # Loose OBBs (not in a package-named folder): take only the .obb files.
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -File -Filter '*.obb')
        } else {
            $obbFiles = @(Get-ChildItem -LiteralPath $obbRoot -Recurse -File | Where-Object { $_.Extension -eq '.obb' })
        }
    }

    # Work out the new relative name of every file.
    $plan = @()
    $seen = @{}
    foreach ($f in $obbFiles) {
        $rel = $f.FullName.Substring($obbRoot.Length + 1)
        $newRel = $rel
        if ($rel -notmatch '[\\/]') {
            $m = [regex]::Match($rel, '^(main|patch)\.(\d+)\.' + [regex]::Escape($old) + '\.obb$')
            if ($m.Success) {
                $newRel = '{0}.{1}.{2}.obb' -f $m.Groups[1].Value, $m.Groups[2].Value, $new
            } elseif ($rel.Contains($old)) {
                Write-Log "      Non-standard file name contains the old ID: $rel" 'Yellow'
                Write-Log '      The game may look for this exact name. If unsure, answer N.' 'Yellow'
                if (Read-YesNo '      Rename it?') { $newRel = $rel.Replace($old, $new) }
            }
        }
        if ($seen.ContainsKey($newRel)) { throw "Two OBB files would get the same name: $newRel" }
        $seen[$newRel] = $true
        $plan += New-Object psobject -Property @{ Source = $f.FullName; Rel = $newRel; Length = $f.Length }
    }
    if ($plan.Count) {
        Complete-Step "$($plan.Count) file(s) in $obbRoot"
    } else {
        if (-not (Read-YesNo 'No OBB data found. Continue with the APK only?')) { throw 'Cancelled: no OBB data.' }
        Complete-Step 'none (APK only)'
    }

    # ---------- output folder
    if (-not $OutputRoot) { $OutputRoot = Split-Path -Parent $source }
    if (-not $OutputRoot) { $OutputRoot = [Environment]::GetFolderPath('MyDocuments') }
    $OutputRoot = [IO.Path]::GetFullPath($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($OutputRoot))
    $out = Join-Path $OutputRoot ('QuestRenamed_{0}_{1:yyyyMMdd_HHmmss}' -f $new, (Get-Date))
    $sourcePrefix = [IO.Path]::GetFullPath($source)
    if (-not $sourcePrefix.EndsWith([string][IO.Path]::DirectorySeparatorChar)) { $sourcePrefix += [IO.Path]::DirectorySeparatorChar }
    $outFullPath = [IO.Path]::GetFullPath($out)
    if ($outFullPath.StartsWith($sourcePrefix, [StringComparison]::OrdinalIgnoreCase)) {
        throw 'The output folder must not be inside the original game folder. Use -OutputRoot.'
    }
    [void][IO.Directory]::CreateDirectory($out)
    Write-Log "      Output folder: $out"

    # ---------- modify, rebuild, sign
    Start-Step "Rename package and rebuild APK ($RenameMode mode)"
    $decoded = Join-Path $work 'decoded'
    $decodeArgs = @('d', '-f', '-p', $script:Framework, '-o', $decoded)
    if ($RenameMode -eq 'Manifest') { $decodeArgs += '-s' }
    Invoke-Apktool ($decodeArgs + $apk.FullName) 'decode the APK'
    $apktoolYml = Join-Path $decoded 'apktool.yml'
    if (Test-Path -LiteralPath $apktoolYml -PathType Leaf) {
        $ymlText = [IO.File]::ReadAllText($apktoolYml)
        if ($ymlText -notmatch '(?m)^usesFramework:') {
            # A minimal APK may not reference framework resources from resources.arsc,
            # so Apktool can omit this section even though its manifest needs Android attrs.
            $ymlText = $ymlText.TrimEnd() + "`r`nusesFramework:`r`n  ids:`r`n  - 1`r`n  tag: null`r`n"
            [IO.File]::WriteAllText($apktoolYml, $ymlText, [Text.UTF8Encoding]::new($false))
            Write-Log '      Added Android framework ID 1 to apktool.yml for manifest linking.'
        }
        $frameworkMetadata = @(Get-Content -LiteralPath $apktoolYml | Select-String -Pattern 'usesFramework|ids:|tag:' -Context 0, 2)
        Write-Log ("      Decoded framework metadata: " + (($frameworkMetadata | ForEach-Object { $_.ToString() }) -join ' | '))
    }

    $mode = $RenameMode
    $classes = Get-OwnClasses $decoded $old
    $mangled = 'Java_' + $old.Replace('_', '_1').Replace('.', '_') + '_'
    $libDir = Join-Path $decoded 'lib'
    $bound = @()
    if (Test-Path -LiteralPath $libDir) {
        $bound = @(Get-ChildItem -LiteralPath $libDir -Recurse -File -Filter '*.so' | Where-Object {
            Test-FileContains $_.FullName @($mangled, ($old.Replace('.', '/') + '/')) })
    }
    if ($mode -eq 'Full' -and $bound.Count) {
        Write-Log "      WARNING: native libraries refer to Java classes in ${old}:" 'Yellow'
        $bound | ForEach-Object { Write-Log "        $($_.Name)" 'Yellow' }
        Write-Log '      Moving the Java package would very likely crash the game.' 'Yellow'
        $pick = Select-FromList 'What do you want to do?' @(
            'Change the package ID but keep Java class names (recommended)',
            'Rename the Java packages anyway',
            'Cancel')
        if ($pick -eq 0) { $mode = 'ApplicationId' }
        if ($pick -eq 2) { throw 'Cancelled by user.' }
    }
    $metadata = @(Get-ChildItem -LiteralPath $decoded -Recurse -File -Filter 'global-metadata.dat')
    if (@($metadata | Where-Object { Test-FileContains $_.FullName @("$old.") }).Count) {
        Write-Log "      WARNING: compiled game data mentions '$old.' and is not edited. Test the game carefully." 'Yellow'
    }

    if ($mode -eq 'Manifest') {
        Write-Log '      NOTE: compiled code is not edited, so it may still use old provider names and crash.' 'Yellow'
    }
    Update-DecodedApp $decoded $old $info.XmlPackage $new $mode $classes
    $unsigned = Join-Path $work 'unsigned.apk'
    Invoke-Apktool @('b', '-p', $script:Framework, '-o', $unsigned, $decoded) 'rebuild the APK (try -RenameMode Manifest)'
    Complete-Step "mode used: $mode"

    Start-Step 'Align, sign and verify the new manifest'
    $key = Get-SigningKey
    $signedDir = Join-Path $work 'signed'
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--apks', $unsigned, '--ks', $key.Store, '--ksAlias', 'questrename',
        '--ksPass', $key.Password, '--ksKeyPass', $key.Password, '--out', $signedDir)
    if ($r.Code -ne 0) { throw "Signing failed.`n$(Get-Tail $r)" }
    $signed = @(Get-ChildItem -LiteralPath $signedDir -File -Filter '*.apk')
    if ($signed.Count -ne 1) { throw 'The signer did not produce exactly one APK.' }
    $r = Invoke-Native $script:Java @('-jar', $signerJar, '--onlyVerify', '--apks', $signed[0].FullName)
    if ($r.Code -ne 0) { throw "Signature verification failed.`n$(Get-Tail $r)" }

    $check = Get-ApkInfo $signed[0].FullName (Join-Path $work 'verify')
    if ($check.Package -cne $new -or $check.XmlPackage -cne $new) {
        throw "Verification failed: rebuilt APK reports '$($check.Package)', expected '$new'. Nothing was installed."
    }
    $finalApk = Join-Path $out "$new.apk"
    [IO.File]::Copy($signed[0].FullName, $finalApk, $false)
    Complete-Step "manifest package is $new"

    # ---------- copy OBBs
    Start-Step 'Copy OBB data to the output folder'
    $outObb = Join-Path $out $new
    foreach ($item in $plan) {
        $dest = Join-Path $outObb $item.Rel
        [void][IO.Directory]::CreateDirectory((Split-Path -Parent $dest))
        Write-Log "      $($item.Rel)"
        [IO.File]::Copy($item.Source, $dest, $false)
        if ((Get-Item -LiteralPath $dest).Length -ne $item.Length) { throw "Copy is incomplete: $dest" }
    }
    Complete-Step "$($plan.Count) file(s)"

    # ---------- install
    if (-not $SkipInstall) {
        Start-Step 'Install APK and transfer OBB'
        Install-Apk $serial $finalApk
        Write-Log '      APK installed.' 'Green'
        $remoteDir = "/sdcard/Android/obb/$new"
        if ($plan.Count) {
            $n = 0
            foreach ($item in $plan) {
                $n++
                Write-Log ("      OBB {0}/{1}: {2} ({3:N0} MB)" -f $n, $plan.Count, $item.Rel, ($item.Length / 1MB))
                Send-ObbFile $serial (Join-Path $outObb $item.Rel) ($remoteDir + '/' + $item.Rel.Replace('\', '/'))
            }
        }
        Complete-Step

        Start-Step 'Verify on the headset'
        Wait-Quest $serial
        $list = (Invoke-Native $script:Adb @('-s', $serial, 'shell', "pm list packages $new")).Lines
        if (-not ($list -ccontains "package:$new")) { throw "The headset does not list $new as installed." }
        Write-Log "      Installed package ID: $new" 'Green'
        if ($plan.Count) {
            $r = Invoke-Native $script:Adb @('-s', $serial, 'shell', "ls -d $remoteDir")
            if ($r.Code -ne 0) { throw "OBB directory is missing: $remoteDir" }
            foreach ($item in $plan) {
                $remote = $remoteDir + '/' + $item.Rel.Replace('\', '/')
                if ((Get-RemoteSize $serial $remote) -ne $item.Length) { throw "Size mismatch on headset: $remote" }
            }
            Write-Log "      OBB directory and all file sizes confirmed: $remoteDir" 'Green'
        }
        Complete-Step
    }
    $exitCode = 0
} catch {
    $script:Summary[$script:Current] = 'FAILED'
    Write-Log ''
    Write-Log "ERROR during '$($script:Current)': $($_.Exception.Message)" 'Red'
    Write-Log $_.ScriptStackTrace -FileOnly
} finally {
    Write-Progress -Id 1 -Activity 'QuestShift' -Completed
    Write-Log ''
    Write-Log '=================== SUMMARY ===================' 'White'
    foreach ($k in $script:Summary.Keys) {
        $color = 'Green'
        if ($script:Summary[$k] -notlike 'OK*') { $color = 'Red' }
        Write-Log ('{0,-48} {1}' -f $k, $script:Summary[$k]) $color
    }
    if ($exitCode -eq 0) { Write-Log 'RESULT: SUCCESS. On the Quest, look under Library > Unknown Sources.' 'Green' }
    else { Write-Log 'RESULT: FAILED (or interrupted). Original files were not changed.' 'Red' }
    if ($out -and (Test-Path -LiteralPath $out)) {
        Write-Log "Output folder: $out"
    }
    Write-Log "Log: $($script:LogFile)"
    if (-not $KeepWork -and (Test-Path -LiteralPath $work)) {
        Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue
    }
}
exit $exitCode