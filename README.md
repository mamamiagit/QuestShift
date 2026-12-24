<div align="center">

# QuestShift

**Rename Meta Quest APK package IDs, rebuild and sign APKs, transfer OBBs, and optionally migrate supported saves.**

[![Latest release](https://img.shields.io/github/v/release/mamamiagit/QuestShift?display_name=tag&sort=semver)](https://github.com/mamamiagit/QuestShift/releases/latest)
[![License](https://img.shields.io/github/license/mamamiagit/QuestShift)](LICENSE)
[![PowerShell validation](https://github.com/mamamiagit/QuestShift/actions/workflows/powershell-validation.yml/badge.svg?branch=main)](https://github.com/mamamiagit/QuestShift/actions/workflows/powershell-validation.yml)
[![Windows APK integration](https://github.com/mamamiagit/QuestShift/actions/workflows/windows-apk-integration.yml/badge.svg?branch=main)](https://github.com/mamamiagit/QuestShift/actions/workflows/windows-apk-integration.yml)
[![GitHub stars](https://img.shields.io/github/stars/mamamiagit/QuestShift?style=flat)](https://github.com/mamamiagit/QuestShift/stargazers)
[![PowerShell](https://img.shields.io/badge/PowerShell-5.1%2B-blue?logo=powershell&logoColor=white)](https://learn.microsoft.com/powershell/)
[![Platform](https://img.shields.io/badge/platform-Windows-0078D6?logo=windows&logoColor=white)](https://github.com/mamamiagit/QuestShift)

[**Latest Release**](https://github.com/mamamiagit/QuestShift/releases/latest) · [**Documentation**](#usage) · [**Manual QA Guide**](MANUAL-QA-TEST-GUIDE.md) · [**License**](LICENSE) · [**Contributing**](CONTRIBUTING.md) · [**Security**](SECURITY.md) · [**Activity**](https://github.com/mamamiagit/QuestShift/pulse)

</div>

---

QuestShift is a PowerShell tool for changing the package ID of a Meta Quest APK and renaming its matching OBB folder. It can also install the renamed app on a connected headset. Your original files are left unchanged.

## Usage

> [!WARNING]
> A renamed app installs as a separate app with separate save data. Back up anything you need before installing. Some games may not work with a changed package ID, and store licensing, purchases, sign-in, or online features may stop working.

### Quick method

Run the launcher directly from PowerShell. It downloads the latest script and starts it for you.

1. Open PowerShell or Windows Terminal.
2. Run:

```powershell
irm https://raw.githubusercontent.com/mamamiagit/QuestShift/main/QuestShift-Launcher.ps1 | iex
```

3. Choose whether the game is already installed on your Quest or stored in a PC folder. If it is on the Quest, select it from the installed-app list.
4. Enter a new package ID, such as `com.example.game`.
5. The tool creates a `QuestRenamed_...` output folder on your Desktop when the source is the headset, or beside the original PC folder.

The launcher checks for Java and offers to install Eclipse Temurin 17 with winget if it is missing. It also downloads the required build tools automatically.

> [!TIP]
> Start with `-SkipInstall` to rebuild and sign the APK without installing anything on your headset. This is the safest way to test a game first.

Only run the launcher if you trust the repository's current contents. It downloads the script over HTTPS and checks its basic structure, but does not verify a cryptographic signature. Review the scripts before running them if you want to inspect what will execute.

### Manual method

For an app already installed on the Quest, save migration can be enabled explicitly:

```powershell
powershell -ExecutionPolicy Bypass -File .\QuestShift.ps1 -InstalledPackageId com.example.original -NewPackageId com.example.renamed -MigrateSaves
```

QuestShift will ask you to confirm that the original game was closed normally, inventory the save files, and validate the active-save references in both `settings.json` and `settings.backup.json` when present. The two files may select different saves. QuestShift preserves both settings files byte-for-byte, checks storage, and asks before changing the renamed installation.

1. Download `QuestShift.ps1` and `QuestShift-Launcher.ps1` from this repository.
2. Install Java JDK 17 if it is not already installed.
3. Open PowerShell in the folder containing the script.
4. Run:

```powershell
powershell -ExecutionPolicy Bypass -File .\QuestShift.ps1
```

If Windows blocks the downloaded file, open its **Properties** and select **Unblock**.

### Requirements

- Windows with Windows PowerShell 5.1 or PowerShell 7.
- Java JDK 17 or newer.
- An internet connection for the launcher and automatic tool downloads.
- A USB data cable and a Meta Quest headset for installation.
- Developer Mode enabled and USB debugging approved on the headset.

The launcher downloads Apktool 3.0.3 and uber-apk-signer 1.3.0 and verifies both with SHA-256. When a Quest is connected, QuestShift can retrieve `framework-res.apk` automatically if it is not already cached. If ADB is missing, the launcher offers to download Google's Android platform-tools.

To enable headset access, turn on Developer Mode in the Meta Horizon phone app, connect the headset, put it on, and accept **Allow USB debugging**. Select **Always allow** if you want the computer to remain authorized.

The launcher does not change Quest settings or bypass USB debugging approval. If you run the main script directly, install Java 17 first.

## Features

### Source options

- Select an installed third-party app from the connected Quest. QuestShift pulls its installed `base.apk` and checks the public OBB and Android/data locations.
- Or select a PC folder containing the APK and optional OBB files.
- Split APK installations are detected and rejected with an explanation.
- Optional -MigrateSaves copies the source app's Saves folder and recognized save-selection settings (settings.json, settings.backup.json, and mod_settings.json) from an installed Quest app to the renamed installation.
- Save migration preserves the source installation, checks that the selected save exists, checks available headset and PC storage, backs up any destination save/settings items before replacing them, and verifies every transferred file with SHA-256.
- Save migration does not copy Mods, ModsStaging, Unity/IL2CPP data, or Android's private /data/user/0 sandbox. It is not a full app-data clone.
- If no OBB files are found, QuestShift continues with an APK-only build without requiring an extra confirmation.

### APK package ID

- Changes the APK package ID.
- Supports three rename modes: `Full`, `ApplicationId`, and `Manifest`.
- Can move Java packages in Full mode or preserve Java class names in ApplicationId mode.
- Warns when native-code references may depend on existing Java class names.

### OBB files

- Renames the OBB folder to match the new package ID.
- Preserves the original OBB files.
- Verifies every transferred OBB with SHA-256 using the headset's `sha256sum` command. Transfers fail closed if a remote hash cannot be checked.
- Verifies copied APK and OBB outputs with SHA-256.

### Installation

- Signs the rebuilt APK.
- Can install the APK and transfer its OBB files to a connected Quest.
- Retries interrupted OBB transfers.
- Supports a build-only test with `-SkipInstall`.

### Output and recovery

- Leaves the original game files unchanged.
- Writes results to a separate output folder.
- Saves logs under `%LOCALAPPDATA%\QuestApkRenamer\logs`.
- Keeps signing keys under `%LOCALAPPDATA%\QuestApkRenamer\keys`.

> [!IMPORTANT]
> Back up both `quest-rename.jks` and `quest-rename.pass.txt` from `%LOCALAPPDATA%\QuestApkRenamer\keys`. Updating a renamed app without uninstalling it requires the same signing key. The password file is plain text, so protect that folder and do not share it publicly. If either file is lost, restore the matching backup pair. A newly generated key cannot update an app signed with the old key. If no backup exists, back up app data before uninstalling the renamed app and installing a newly signed build.

## Options

| Option | Description |
|---|---|
| `-RenameMode Full` | Default. Changes the package ID and moves the Java package. |
| `-RenameMode ApplicationId` | Changes the package ID while keeping Java class names. |
| `-RenameMode Manifest` | Edits only the manifest. Use as a fallback if rebuilding fails. |
| `-GameFolder` | Sets the source game folder on the PC. |
| `-InstalledPackageId` | Pulls a standalone APK and public OBB folder from an app installed on the connected Quest. |
| `-MigrateSaves` | After installing from a Quest source, optionally copies the original app's Saves folder and save-selection settings to the renamed app. Requires enough free storage and confirmation. |
| `-NewPackageId` | Sets the new package ID. |
| `-OutputRoot` | Sets the output location. |
| `-SkipInstall` | Builds and signs the APK without installing it. |
| `-HashCheck` | Legacy compatibility switch. OBB SHA-256 verification is now mandatory, whether or not this switch is supplied. |
| `-KeepWork` | Keeps decoded files for troubleshooting. |

## What to expect

- The renamed app installs separately from the original and normally starts with separate save data. Use -MigrateSaves when you want QuestShift to transfer supported save files and the active-save selection from an installed source app.
- Copying only a game's save folder may not be enough. Some games, including the tested BONELAB build, use a separate settings.json field named active_save_game to choose which save loads.
- Store license checks, online play, purchases, and sign-in may not work with a new package ID.
- Some games check their package name or signature and may refuse to start.
- Split APK sets are not supported. Common `base.apk`, `split_config*.apk`, `config*.apk`, and `split_*.apk` layouts are detected and rejected before rebuilding.
- The default Full mode also renames Java packages. Native code can depend on the original class names, so the tool may recommend ApplicationId mode instead.
- Full mode does not support changing to a parent or child namespace of the original package ID. Use ApplicationId or Manifest mode for that case, or choose a separate namespace.

## Troubleshooting

Full logs are saved in:

```text
%LOCALAPPDATA%\QuestApkRenamer\logs
```

### ADB and headset connection

| Problem | Fix |
|---|---|
| No headset listed | Try another cable or USB port. Check that Developer Mode is enabled. |
| `unauthorized` | Accept the USB debugging prompt in the headset. If it does not appear, revoke USB debugging authorizations or run `adb kill-server`, then reconnect. |
| `offline` | Wake the headset and reconnect it. |
| ADB server version mismatch | Close SideQuest and other tools that use ADB. |

### Rebuilding and signing

| Problem | Fix |
|---|---|
| Decode or build fails | Retry with `-RenameMode ApplicationId`, then `Manifest`. |
| Out of memory | Install 64-bit Java and close other apps. |
| Path too long | Move the game folder to a shorter path or set `-OutputRoot C:\QR`. |
| Signing fails or password file is missing | Restore your signing-key backup. A new key requires uninstalling the renamed app before reinstalling. |
| Checksum mismatch | Delete the affected file from the `tools` folder and retry on a reliable connection. |

### Save migration

| Problem | Fix |
|---|---|
| Save migration reports a missing active save | Keep the original app installed. Check that its settings.json points to a file present in its Saves folder, then retry. QuestShift stops before replacing destination data if the active save reference is missing. |
| Not enough headset storage | Free space before retrying. Save migration copies only Saves and the recognized settings files, not large Mods or Unity data. |
| Save migration SHA-256 verification fails | Do not launch the renamed app. QuestShift attempts to restore the previous destination save/settings items. Keep the original installation and its backup intact. |

### Installing and launching

| Error | Fix |
|---|---|
| `INSTALL_FAILED_UPDATE_INCOMPATIBLE` | The package ID is installed with another signing key. Use a new ID or back up your saves and uninstall the existing app. |
| `INSTALL_FAILED_CONFLICTING_PROVIDER` | Try Full mode or uninstall the original app. |
| `INSTALL_FAILED_DUPLICATE_PERMISSION` | Uninstall the original app after backing up its saves. |
| `INSTALL_FAILED_INSUFFICIENT_STORAGE` | Free space on the headset. |
| `INSTALL_PARSE_FAILED_*` | The rebuilt APK may be invalid. Try another rename mode. |
| OBB transfer stops partway | Reconnect the headset and press Enter to retry the current file. |
| `Permission denied` under `Android/obb` | Unlock the headset, open the app once, close it, then retry the transfer. |
| App crashes on launch | Try ApplicationId mode. Use `adb logcat -b crash` to inspect the crash. |
| App reports missing data | Check that the files in `/sdcard/Android/obb/<new id>/` have the names the game expects. |

## Testing

The following results are separated by test type. Passing automated tests does not establish compatibility with every Quest game or replace physical-headset testing.

**Automated GitHub Actions on the v0.1.0 target commit:**

- PowerShell parsing and regression tests on Windows PowerShell 5.1, PowerShell 7, and Linux PowerShell 7. Headset interactions are mocked.
- Windows startup and dependency smoke tests.
- Windows APK decode, package rewrite, rebuild, alignment, and signing tests using a controlled test APK in all three rename modes.
- Independent signature verification and OBB preservation/hash checks in the Windows integration workflow.

These Windows integration tests use a test APK. They do not establish that a rebuilt app will install or run correctly on a physical Quest headset.

**Save migration test coverage:**

- Automated tests check save-file inventory, JSON save data, Base64 progression/unlock payload handling, and independent active-save references in `settings.json` and `settings.backup.json`, including distinct selections, missing referenced files, missing backup settings, and identical selections.
- The tests do not execute the complete migration transfer, destination backup, SHA-256 verification, or rollback process.
- The `-MigrateSaves` workflow has not been validated end to end on a physical headset. Treat it as experimental, keep an independent backup, and do not rely on it for irreplaceable saves.

**Physical Quest 2 testing recorded on earlier development builds, not re-run on the v0.1.0 commit:**

- **Job Simulator:** The renamed app was installed and launched. A job was completed, and progress remained after normal exit/relaunch and a full headset restart. No public OBB files were present, so this did not test OBB transfer.
- **BONELAB:** A further physical Quest 2 test on December 22, 2026 used BONELAB version 1.3590.65350 and the renamed package `com.questshift.bonelab`. The renamed app loaded its OBB assets, completed shader prewarming, reached the main menu, and loaded the existing campaign and avatar after the 10 original save files and both save-selection settings files were copied manually. All 10 transferred saves matched the PC source snapshot by SHA-256, and the distinct active-save references in `settings.json` and `settings.backup.json` remained intact. The user then confirmed that the renamed game saved different player height and shirt-size calibrations, while the original BONELAB installation retained its own campaign, avatar, and separate data. This validates BONELAB save compatibility and side-by-side data isolation on the tested Quest 2. It does **not** validate QuestShift's automated `-MigrateSaves` workflow, because the files were staged manually with ADB.

**Not yet verified or not recorded on physical hardware:** the Windows folder picker, Java/winget installation flow, end-to-end automated save migration, and interrupted-transfer recovery. The physical tests above cover specific game versions and one Quest 2. They do not guarantee that other games will work.


## Manual QA guide

A step-by-step checklist for the remaining Windows and physical-headset tests is available in [MANUAL-QA-TEST-GUIDE.md](MANUAL-QA-TEST-GUIDE.md). It covers the folder picker, Java/winget setup, real APK rebuilding and signing, OBB integrity, ADB installation, headset hash checks, and launch testing.

## License

This project is licensed under the MIT License. See [LICENSE](LICENSE) for the full license text.
