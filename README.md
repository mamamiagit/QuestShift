# Rename-QuestApk.ps1

Renames a Quest APK's package ID and matching OBB folder, then optionally installs them on your headset. Original files are left unchanged.

**Test status:** The current script has passed local functional tests reported by the maintainer using a small test APK, the real Apktool and uber-apk-signer, and a simulated headset. These tests covered package-ID changes, Java package relocation in Full mode, preserving Java class names in ApplicationId mode, OBB renaming and byte-for-byte preservation, multiple APK selection, invalid package IDs, native-code warnings, recovery from unauthorized ADB and interrupted transfers, and clear reporting of signature-mismatch install failures.

Those functional tests were run with PowerShell 7.4 on Linux. A separate GitHub Actions Windows smoke test has now passed under both Windows PowerShell 5.1 and PowerShell 7. It installs Java 17, runs the script on a Windows runner, verifies the pinned Apktool and signer downloads, confirms a Windows log is written, and checks that the script reaches the expected folder-validation error. This is a startup and dependency smoke test, not a full APK rebuild or headset test.

**Not yet verified:** the Windows folder picker, launcher-side Java detection and winget installation, ADB discovery and platform-tools download on Windows, ADB push with Windows paths, full APK decode/rebuild/signing on Windows, and real-game startup on a physical Quest. The Windows workflow also checks PowerShell parser compatibility. These checks do not prove that every game can be renamed or will launch.

The script also normalizes source, OBB, and output paths with .NET path handling, and rejects an output directory nested inside the original game folder.

Start with `-SkipInstall`. Only try a full install with an app whose save data you have backed up or can afford to lose. A renamed app installs as a separate app and starts with separate save data.

## Setup

When launched with the one-command launcher below, setup is mostly automatic:

1. **Java:** the launcher checks for a Java JDK. If missing, it offers to install Eclipse Temurin 17 using winget. You must approve the install. If winget is unavailable, install Java 17 manually from [Adoptium](https://adoptium.net/temurin/releases/).
2. **Build tools:** Apktool 3.0.3 and uber-apk-signer 1.3.0 are downloaded automatically and verified with SHA-256. If ADB is missing, the app offers to download Google's Android platform-tools.
3. **Quest setup:** this part must be done manually. Enable Developer Mode in the Meta Horizon phone app, connect a USB data cable, put on the headset, and accept **Allow USB debugging** (tick *Always allow*).

Java installation and ADB download require an internet connection. The launcher does not change Quest settings or bypass the headset's USB debugging approval. If you run `Rename-QuestApk.ps1` directly instead of using the launcher, install Java 17 first.

## Run without manually downloading the script

Open PowerShell and run:

```powershell
irm https://raw.githubusercontent.com/mamamiagit/oculus-app-authorizer/main/launcher.ps1 | iex
```

The launcher downloads the latest `Rename-QuestApk.ps1` from this repository each time, validates that the response looks like the expected script, saves it under `%LOCALAPPDATA%\\QuestApkRenamer`, and starts it in Windows PowerShell 5.1. You do not need to clone the repository or manually download either file. An internet connection is required when launching.

Only run this command if you trust the repository's current contents. The launcher uses HTTPS and checks the downloaded file's basic structure, but that check is not a cryptographic signature or an independent authenticity check. Review the launcher and app script before running them if you want to inspect what will execute.

## Run

In the folder that holds the script:

```powershell
powershell -ExecutionPolicy Bypass -File .\Rename-QuestApk.ps1
```

If Windows blocks the file, right-click it, open **Properties** and tick **Unblock**.

Pick the game folder, then type a new ID such as `com.hello.batman`. Results go to a new `QuestRenamed_...` folder next to the game folder, containing the signed APK and the renamed OBB folder.

First test, with no headset needed:

```powershell
powershell -ExecutionPolicy Bypass -File .\Rename-QuestApk.ps1 -SkipInstall
```

| Option | Use |
|---|---|
| `-RenameMode Full` | Default. Changes the ID and moves the Java package |
| `-RenameMode ApplicationId` | Changes the ID, keeps Java class names |
| `-RenameMode Manifest` | Edits only the manifest. Fallback if rebuilding fails |
| `-GameFolder`, `-NewPackageId`, `-OutputRoot` | Skip the prompts or choose where output goes |
| `-HashCheck` | MD5-check every OBB after transfer (slow) |
| `-KeepWork` | Keep the decoded files for troubleshooting |

## About Java package renaming

The default does what Quest APK Renamer calls *Also rename Java packages*. That app labels it legacy and leaves it off, because native code can depend on the old class names. If the script finds such references, it stops and recommends keeping the class names.

Quest APK Renamer itself is a desktop (GUI) app, so this script uses Apktool and uber-apk-signer directly.

## What to expect from a renamed app

- It installs as a **separate app** with empty save data.
- Store licence checks, online play, purchases and sign-in will often fail under a new ID.
- Some games check their own package name or signature and will refuse to start.
- Split APK sets are not supported.

**Back up `%LOCALAPPDATA%\QuestApkRenamer\keys`.** Updating a renamed app without uninstalling it needs the same signing key.

## Troubleshooting

The full tool output is in `%LOCALAPPDATA%\QuestApkRenamer\logs`.

### ADB and connection

| Problem | Fix |
|---|---|
| No headset listed | Try another cable or USB port; check Developer Mode |
| `unauthorized` | Accept the prompt in the headset. No prompt: revoke USB debugging authorisations, or run `adb kill-server` and replug |
| `offline` | Wake the headset and replug |
| "adb server version doesn't match" | Close SideQuest and other tools that use ADB |

### Rebuilding and signing

| Problem | Fix |
|---|---|
| Decode or build fails | Retry with `-RenameMode ApplicationId`, then `Manifest` |
| Out of memory | Install 64-bit Java and close other apps |
| Path too long | Use a shorter game folder path and `-OutputRoot C:\QR` |
| Signing fails or password file missing | Restore your key backup. A brand-new key means uninstalling the renamed app before reinstalling |
| Checksum mismatch | Delete the file in `tools` and retry on a reliable connection |

### Installing

| Error | Fix |
|---|---|
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` | That ID is installed with another key. Use a new ID, or back up saves and uninstall it |
| `INSTALL_FAILED_CONFLICTING_PROVIDER` | Try `Full` mode, or uninstall the original |
| `INSTALL_FAILED_DUPLICATE_PERMISSION` | Uninstall the original (back up saves first) |
| `INSTALL_FAILED_INSUFFICIENT_STORAGE` | Free space on the headset |
| `INSTALL_PARSE_FAILED_*` | Rebuild problem; try another mode |

### OBB transfer and startup

| Problem | Fix |
|---|---|
| Transfer stops partway | Reconnect and press Enter. It retries the current file |
| `Permission denied` under `Android/obb` | Unlock the headset, open the app once, close it, then run again with a fresh ID or transfer again |
| App crashes on launch | Try `ApplicationId` mode. `adb logcat -b crash` shows the cause |
| App says data is missing | Check the file names in `/sdcard/Android/obb/<new id>/` match what the game expects |
