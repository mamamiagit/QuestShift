# Rename-QuestApk.ps1

Changes an APK's package ID, renames its OBB folder, and installs both on a Meta Quest. Your original files are only read.

**Status:** tested with PowerShell 7.4 on Linux using a small test APK and a simulated headset. It has **not** been run on Windows, with Windows PowerShell 5.1, with a real game, or on a real Quest. Do your first run with `-SkipInstall`. Use it only with apps you own or are allowed to modify.

## Setup (once)

1. **Java:** open PowerShell and run `winget install EclipseAdoptium.Temurin.17.JDK`, then open a new window.
2. **Quest:** turn on Developer Mode in the Meta Horizon phone app, connect a USB data cable, and accept **Allow USB debugging** inside the headset (tick *Always allow*).
3. **Everything else is fetched by the script** into `%LOCALAPPDATA%\QuestApkRenamer\tools`: Apktool 3.0.3 and uber-apk-signer 1.3.0 (checksum-checked), plus Google's platform-tools if ADB isn't found (it asks first).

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

## About "Java package renaming"

The default does what Quest APK Renamer calls *Also rename Java packages*. That app labels it legacy and leaves it off, because native code can depend on the old class names. If the script finds such references, it stops and recommends keeping the class names.

Quest APK Renamer itself is a desktop app and I found no command-line interface in its packaging, so the script uses Apktool and uber-apk-signer directly.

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
