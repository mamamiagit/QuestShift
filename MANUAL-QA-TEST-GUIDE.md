# QuestShift Manual QA Test Guide

This guide contains manual Windows and physical-headset procedures, including checks that complement the automated GitHub Actions suite. Some automated checks cover parsing, regression cases, and a controlled Windows APK build, but they do not replace real-app and headset validation. Work through the relevant sections and record each result. Do not mark a test as passed unless you complete the stated verification.

## 1. Test setup and safety

Use a Windows 10 or Windows 11 PC and a Meta Quest with Developer Mode enabled. Have a known-good USB data cable, an internet connection, and enough free disk space on both devices. QuestShift needs an Android `framework-res.apk` file so Apktool can rebuild APK manifests. When a Quest is connected and authorized, QuestShift now tries to retrieve and cache this file automatically. If no headset is connected, place a valid copy at `%LOCALAPPDATA%\\QuestApkRenamer\\framework-res.apk`. The automated Windows workflow provisions this file separately.

Use a small APK that you are legally allowed to modify. Prefer a harmless test app or a game you own that has a known-good backup. If testing OBB handling, use the matching OBB files from the same app version. Do not use your only copy of a game folder.

1. Back up the original APK and OBB folder.
2. Copy the test APK and OBB folder into a separate test directory.
3. Record the original package ID, APK filename, OBB filenames, and file sizes.
4. Choose a new package ID that is valid and clearly distinct from the original, such as `com.example.questshiftqa`.
5. Make sure that package ID is not already installed on the headset.
6. Keep the original app installed if you want to confirm that the renamed app installs separately. Do not uninstall or overwrite an app containing saves you need.
7. Connect the Quest, wake it, and accept the USB debugging prompt. Select **Always allow** only on a PC you trust.

Record the Windows version, PowerShell version, Java version, Quest model, headset OS version, and the QuestShift commit being tested.

## 2. Windows folder picker

Purpose: verify that the graphical folder picker opens, accepts a valid game folder, and passes the selected path to QuestShift.

1. Start QuestShift using the normal launcher or the documented manual method.
2. When prompted to choose the game folder, use the folder picker.
3. Select the copied test directory containing the APK and, if applicable, its matching OBB folder.
4. Confirm that QuestShift identifies the correct APK and original package ID.
5. Cancel the picker once and confirm that cancellation is handled cleanly. It should not silently select a different folder or start processing an unintended path.
6. Repeat with a folder that contains no APK and confirm that QuestShift reports the problem without modifying the folder.

Pass criteria: the picker opens on Windows, the chosen path is used correctly, cancellation is safe, and an invalid folder produces a clear error.

### 2.1 Installed Quest app source

Purpose: verify that QuestShift can use an app already installed on the headset without requiring a separate PC game folder.

1. Install a standalone APK app on the Quest. Confirm that it is not a split APK installation. Keep a backup of the original app and its data.
2. Connect the headset, wake it, and approve USB debugging.
3. Start QuestShift without -GameFolder or -InstalledPackageId.
4. Choose **A game already installed on the connected Quest**.
5. Select the test app from the installed third-party app list.
6. Confirm that QuestShift pulls the app's base.apk into its temporary working folder and identifies the original package ID.
7. If the app has a public /sdcard/Android/obb/<package-id> folder, confirm that its OBB files are copied and later included in the output. If no OBB folder exists, confirm that QuestShift continues without asking for an extra confirmation.
8. Confirm that a missing framework cache is populated automatically from the connected Quest.
9. If /sdcard/Android/data/<package-id> exists, confirm that QuestShift clearly warns that this folder is not copied. Do not treat the warning as proof that all app assets were retrieved.
10. Finish a build-only run first. Confirm that the output is written to the PC Desktop and that the installed original app remains untouched.
11. Repeat with a split APK app and confirm that QuestShift rejects it before attempting to rebuild a partial APK.

Pass criteria: the installed standalone APK is retrieved, the original app is not modified or uninstalled, OBB data is copied when present, APK-only apps proceed without an unnecessary prompt, and split APK installations are rejected clearly.

Limitations: normal ADB access cannot retrieve private app data under /data/user/0. QuestShift also does not currently copy public Android/data files. Apps that store required downloaded assets in either location may not work after renaming.

## 3. Java and winget installation flow

Purpose: verify the launcher on a Windows system that does not already have a suitable JDK.

Use a Windows test machine or clean virtual machine where Java 17 or newer is not installed. Do not uninstall Java from your everyday PC just to run this test.

1. Open a fresh PowerShell window.
2. Run the QuestShift launcher using the command in the README.
3. Confirm that the launcher detects that a suitable JDK is missing.
4. Accept the offered winget installation only if you intend to install Java on that test machine.
5. Wait for winget to finish. Read any installer or Windows permission prompts.
6. Close and reopen PowerShell if the installer changed PATH.
7. Run `java -version` and `keytool -help` to confirm that Java and keytool are available.
8. Confirm that the reported Java version is 17 or newer.
9. Run the launcher again and confirm that it detects the installed JDK rather than repeatedly offering installation.
10. Repeat with an existing Java 17+ installation, if available, and confirm that no unnecessary installation is offered.

Pass criteria: missing Java is detected, the winget flow completes, the launcher recognizes the installed JDK on the next run, and Java versions below 17 are not accepted as suitable.

Record whether winget was available, whether installation required a terminal restart, and any exact error text. If winget is unavailable, record that as an environment limitation rather than a QuestShift pass.

## 4. Full APK decode, rename, rebuild, and signing

Purpose: validate the actual Windows APK processing pipeline with a real APK.

1. Start with the copied test APK, not the original backup.
2. Run QuestShift in build-only mode using `-SkipInstall`. This prevents installation while the APK output is being checked.
3. Select the test folder and enter the new package ID.
4. First test the default Full rename mode, provided the new ID is not a parent or child namespace of the original ID.
5. Let QuestShift decode, rewrite, rebuild, and sign the APK.
6. Confirm that the run finishes successfully and creates a separate output folder.
7. Confirm that the original APK and OBB files still exist and have unchanged hashes.
8. Record the output APK path and its size. Confirm that the output APK is not zero bytes.
9. Inspect the output package ID using an APK inspection tool, or install it in a later step and verify it with ADB.
10. Repeat with ApplicationId mode using a fresh copy of the original APK.
11. If practical, repeat with Manifest mode using another fresh copy. Treat this as a separate test because it changes fewer package references.
12. Save the QuestShift log for each run.

Pass criteria: each selected mode completes without an unhandled error, produces a non-empty APK, leaves source files unchanged, and uses the requested package ID where that mode is intended to change it.

If Full mode fails, do not immediately classify all modes as failed. Record the failure and test ApplicationId and Manifest separately. Keep the decoded work directory with `-KeepWork` when investigating a failure.

## 5. Verify the rebuilt APK signature

Purpose: confirm that the generated APK has a valid Android signature.

1. Locate `apksigner` from an installed Android SDK Build-Tools version. It is commonly found under the Android SDK's `build-tools\<version>` directory.
2. Run the following command, replacing the path with the actual path to `apksigner.bat` and the actual output APK:

```powershell
& "C:\Path\To\Android\Sdk\build-tools\VERSION\apksigner.bat" verify --verbose --print-certs "C:\Path\To\QuestRenamed\renamed.apk"
```

3. Confirm that verification exits successfully and reports the signing certificate details.
4. Record the signer certificate SHA-256 digest.
5. If the APK fails verification, preserve the output and QuestShift log. Do not attempt installation until the signing problem is understood.
6. If you rebuild the same package again, note that a different signing key can prevent an update over the earlier build. QuestShift's signing key and password file are stored under `%LOCALAPPDATA%\QuestApkRenamer\keys`. Keep this folder private and back it up securely.

Pass criteria: the independent Android SDK `apksigner verify` command succeeds and prints certificate information. A successful build message alone is not sufficient proof.

## 6. OBB output and filename checks

Purpose: verify that OBB data is preserved and placed under the renamed package ID.

1. Compare the source OBB filenames with the files in the QuestShift output.
2. Confirm that only OBB files are copied into the renamed OBB directory.
3. Confirm that the output OBB directory name matches the new package ID exactly.
4. Confirm that each expected OBB file exists and has the same size as its source.
5. Calculate and record SHA-256 hashes for the source and output OBB files.

Example:

```powershell
Get-FileHash -Algorithm SHA256 "C:\Path\To\Original\main.obb"
Get-FileHash -Algorithm SHA256 "C:\Path\To\Output\main.obb"
```

Pass criteria: every expected OBB is present, its contents match the source hash, and the output directory uses the new package ID.

## 7. ADB connection and APK installation

Purpose: test the actual Quest installation path.

1. Connect the Quest over USB and wake the headset.
2. Accept the USB debugging prompt if it appears.
3. Check that ADB sees the headset:

```powershell
adb devices
```

4. Confirm that the device state is `device`, not `unauthorized` or `offline`.
5. Run QuestShift on the test folder without `-SkipInstall`.
6. Allow QuestShift to install the rebuilt APK and transfer its OBB data.
7. Watch for installation errors and transfer retries. Record the complete error text if anything fails.
8. Confirm that the new package is installed:

```powershell
adb shell pm path com.example.questshiftqa
```

Replace the example ID with the exact new package ID used in the test. A returned APK path indicates that Android Package Manager can find the installed package.

Pass criteria: QuestShift completes installation, ADB reports the package as installed, and the original package remains installed when the test is intended to keep both apps.

## 8. OBB transfer and headset hash verification

Purpose: verify that the transferred OBB files match the PC output.

1. List the OBB directory on the Quest:

```powershell
adb shell ls -l "/sdcard/Android/obb/com.example.questshiftqa/"
```

2. Confirm that every expected OBB filename is present.
3. Compare each PC output file hash with the corresponding file on the Quest. For example:

```powershell
Get-FileHash -Algorithm SHA256 "C:\Path\To\Output\main.obb"
adb shell sha256sum "/sdcard/Android/obb/com.example.questshiftqa/main.obb"
```

4. Compare the hexadecimal SHA-256 values. They must match exactly.
5. QuestShift now uses sha256sum on the headset and SHA-256 on the PC for every OBB transfer. Verification is mandatory. If the headset does not provide sha256sum, the transfer must fail rather than silently downgrade to a weaker check.
6. Confirm the log reports SHA-256 verification for every transferred OBB. The legacy -HashCheck switch remains accepted for compatibility but is no longer needed.

Pass criteria: all expected files are present and every independently comparable hash matches. A successful copy message by itself does not prove file integrity.

## 9. Interrupted transfer and recovery behavior

Purpose: confirm that a cable disconnect or interrupted transfer does not silently leave a corrupt OBB file in place.

1. Use a disposable test app and a small OBB file. Do not perform this test with an app containing saves you need.
2. Start a QuestShift installation and disconnect the USB cable during an OBB transfer.
3. Confirm that QuestShift reports the transfer failure and identifies the file that did not finish.
4. Reconnect the headset and run the operation again.
5. Confirm that an already-complete, matching OBB is skipped only after SHA-256 verification.
6. Confirm that the incomplete file is retransferred and verified.
7. Check that the original APK and OBB files on the PC remain unchanged.

Pass criteria: the interrupted transfer is reported as a failure, the incomplete file is not treated as verified, and a subsequent run can complete the transfer.

## 10. Split APK rejection

Purpose: confirm that known split APK layouts are rejected before any rebuild begins.

1. Prepare a test directory containing base.apk and a file such as split_config.arm64_v8a.apk.
2. Run QuestShift and select the base APK.
3. Confirm that QuestShift explains that split APK bundles are unsupported.
4. Repeat with a standalone APK in a separate directory and confirm that it is not rejected.

Pass criteria: known split APK layouts are rejected clearly, while a standalone APK continues to the normal inspection step.

## 11. Launch and basic app behavior

Purpose: confirm that the renamed app starts on the actual headset.

1. Put on the Quest and open the app library.
2. Locate the renamed app. Confirm that it appears separately from the original if the original was left installed.
3. Launch the renamed app from the headset.
4. Wait for the app to finish loading. Note whether it reaches its normal title screen or first usable screen.
5. Test a basic action that does not require a purchase, online account, or irreversible save change.
6. Close the app and launch it a second time.
7. If it crashes or reports missing data, capture the exact on-screen message and collect a crash log where possible:

```powershell
adb logcat -b crash -d
```

8. If the app fails, repeat from a clean copy of the original APK using ApplicationId mode. Do not overwrite the previous output. Some apps depend on their original Java class names or package identity.
9. Record whether the original app still launches normally.

Pass criteria: the renamed app launches twice and reaches a usable screen without a package or OBB error. A successful installation does not count as a successful launch test.

Note: some apps may refuse to work after a package ID change because of licensing, purchase checks, sign-in, online services, hard-coded package references, or signature checks. Record these as compatibility failures for that app, not automatically as QuestShift processing defects.

## 12.1 Recorded physical Quest 2 validation (December 22, 2026)

This record documents a completed physical test of the installed-app workflow using Job Simulator. The original installation was kept on the headset.

Environment and source:
- Headset: Meta Quest 2.
- ADB device state: connected and authorized.
- Original app: `com.owlchemylabs.jobsimulator`, version 1.4.0.6515, versionCode 49.
- Source: APK extracted directly from the installed Quest app.
- Extracted APK size reported by QuestShift: approximately 959 MB.
- QuestShift revision tested: `0d57b2125d19c1b4863e173d4e4312f695a431f6`.
- Windows version, headset OS version, and Java version were not recorded.

Observed results:
- PASS: QuestShift detected the connected Quest 2.
- PASS: extracted the installed app's base APK.
- PASS: detected no public OBB folder and continued with an APK-only build.
- PASS: detected no public Android/data folder. This does not establish that private app data or downloaded assets are absent.
- PASS: imported the Quest's `framework-res.apk` into Apktool's framework cache.
- PASS: Full mode rebuilt the APK with the requested package ID.
- PASS: signed and verified the rebuilt APK.
- PASS: installed the renamed APK on the Quest.
- PASS: verified the installed package ID using the headset's package manager.
- PASS: launched the renamed app and reached the Job Simulator tutorial.
- PASS: launched a second renamed build using the direct installed-app workflow and confirmed it also reached the tutorial.
- PASS: original Job Simulator installation remained installed and untouched.

Test package IDs:
- First launch test: `com.questshift.jobsimulator`.
- Full direct-extraction installation test: `com.questshift.jobsimulator.installtest`.

Follow-up gameplay and persistence results:
- PASS: The renamed app launched a job and gameplay could be entered.
- PASS: Progress remained available after the app was exited normally and reopened.
- PASS: Progress remained available after a full Quest 2 headset restart and reopening the renamed app.
- PASS: The original Job Simulator installation remained installed and its data was not overwritten by the renamed installation.
- NOT RUN: uninstall/reinstall persistence, cloud-save behavior, and long-term save reliability.

Data and coverage limitations:
- No public OBB or Android/data folder was found. Private app data under `/data/user/0` was not accessible through normal ADB, so this test does not prove that all app assets are contained in the APK.
- OBB transfer integrity was not exercised because this app exposed no public OBB files.
- This validates the tested Job Simulator version and Quest 2 combination only. It does not establish compatibility with every Quest app.

Relevant local log from the complete build-and-install run:
`run_20261222_133728_924_ec459c91.log` (stored on the test PC, not included in the repository).

## 13. Final test record

For each test, record:

- Date and time
- QuestShift commit SHA
- Windows version and PowerShell version
- Java version
- Quest model and headset OS version
- Original and new package IDs
- Rename mode
- Source APK and OBB filenames
- Output APK size
- APK signature verification result and certificate digest
- Whether interrupted-transfer recovery and split-APK rejection tests passed
- Source, output, and headset OBB SHA-256 values
- ADB installation result
- First and second launch results
- Relevant QuestShift log and ADB error output
- Pass, fail, blocked, or not run

Use these status definitions:

- **PASS**: the stated verification was completed and met its pass criteria.
- **FAIL**: the test ran and did not meet its pass criteria.
- **BLOCKED**: the test could not be run because of an external requirement or environment issue.
- **NOT RUN**: the test has not been attempted.

Do not combine blocked or not-run tests with passed tests in a summary. Keep the original test files, logs, and hashes until the results have been reviewed.

## 12.2 Recorded physical Quest 2 save-persistence validation (December 22, 2026)

The renamed Job Simulator installation was launched on the Quest 2, a job was completed, and the game was exited and reopened. The user confirmed that progress was still present after reopening.

- PASS: A job could be launched and played.
- PASS: Game progress remained available after a normal game exit and relaunch.
- NOT RUN: Persistence across a full headset restart.
- NOT RUN: Save behavior after uninstalling/reinstalling the renamed package.
- Scope: This confirms normal relaunch persistence only. It does not independently establish cloud backup or long-term save reliability.

## 12.3 Recorded physical Quest 2 reboot validation (December 22, 2026)

The user fully restarted the Quest 2 after testing the renamed Job Simulator. The renamed installation launched successfully after the reboot, and previously saved game progress remained available.

- PASS: Renamed application launches after a full headset restart.
- PASS: Previously saved progress remains available after the restart.
- Scope: This confirms the tested installation and save state survived one reported full reboot. It does not establish reliability across repeated reboot cycles or app updates.

## 12.4 Recorded physical Quest 2 installation-isolation validation (December 22, 2026)

The user confirmed that the original Job Simulator and the QuestShift-renamed installation coexist on the same Quest 2. Both installations retain their own game data, and using one does not overwrite the other's progress.

- PASS: Original and renamed package installations coexist.
- PASS: Each installation retains separate game progress.
- Scope: This records the user's physical test. It does not establish isolation for every application or every type of app-private data.



## 12.5 Recorded physical Quest 2 BONELAB package and save validation (December 22, 2026)

This test used the installed-app extraction workflow and a physical Meta Quest 2.

Environment:
- Headset: Meta Quest 2.
- Original package: com.StressLevelZero.BONELAB.
- Renamed package: com.questshift.bonelab.
- BONELAB version reported in log: 1.3590.65350.
- Original installation and original PC backup were retained.

Observed results:
- PASS: QuestShift extracted the installed standalone APK (approximately 72 MB).
- PASS: Both public OBB files were retrieved, renamed for the new package ID, transferred, and SHA-256 verified.
- PASS: Renamed BONELAB completed shader prewarming, reached the main menu, loaded a level, and rendered game assets and audio.
- PASS: BONELAB's built-in mod system worked in the renamed installation.
- PASS: The original 100% campaign save loaded in the renamed installation when it was the only file in the active Saves directory.
- PASS: Changing player height and shirt/measurement settings caused BONELAB to create a new save.
- PASS: The new save had the same Base64 progression and unlock payloads as the original save, verified by exact string comparison.
- PASS: The new save stored the changed player settings (height 176.0 and measurement presets 4, compared with original height 167.0 and presets 0).
- PASS: The game restarted and retained the 100% campaign progress and changed settings.
- FINDING: Copying the Saves directory alone did not guarantee BONELAB selected the original save. The renamed installation's fresh settings.json continued to point at a fresh save. The original settings.json active-save pointer must accompany the save files.
- FINDING: BONELAB can create a new save while preserving the original progression and unlock payloads. A new filename or timestamp does not by itself indicate lost progress.

Scope and limitations:
- The test validates APK/OBB package renaming and BONELAB save compatibility on this Quest 2.
- It does not prove every Quest game supports package renaming or external save migration.
- This physical test manually copied and isolated save files. It did not exercise the new QuestShift -MigrateSaves automation.
- Mods and ModsStaging were not migrated. The original app's approximately 18 GB data backup was preserved separately.
- The original BONELAB package was not uninstalled or modified.

## 12.6 Manual end-to-end validation of Quest save migration

Purpose: verify on a physical Quest that -MigrateSaves transfers supported save files and save-selection settings without changing the original installation. Automated tests do not perform this complete transfer, backup, remote hash-verification, rollback, or in-game validation sequence. This test remains unverified until it has been completed on a physical headset.

1. Use a disposable app or a game with a verified backup. Do not use an irreplaceable save for the first automation test.
2. Install the source app on the Quest and confirm its package ID.
3. Close the source app normally so pending writes are flushed.
4. Run QuestShift using the installed-app source and add -MigrateSaves.
5. Confirm the source Saves folder and any recognized settings files are inventoried.
6. Confirm every nonempty `active_save_game` reference in both `settings.json` and `settings.backup.json` resolves to a file in the source Saves folder. The two settings files may point to different saves. A missing referenced save must stop migration before destination files are changed.
7. Confirm QuestShift checks available PC and headset storage and asks for confirmation before writing.
8. Confirm any existing destination Saves, settings.json, settings.backup.json, and mod_settings.json are preserved in a QuestShiftBackup_* folder.
9. Confirm all copied save and settings files pass remote SHA-256 verification.
10. Launch the renamed app and verify that the intended save loads.
11. Change a harmless setting, exit normally, and relaunch. Confirm progress and settings persist.
12. Confirm the original app still launches and its original save files remain unchanged.

Pass criteria: source files remain untouched, each nonempty active-save pointer in `settings.json` and `settings.backup.json` resolves to a transferred save (the pointers may differ), both settings files are preserved byte-for-byte, all transferred files pass SHA-256 verification, existing destination files remain recoverable, and the renamed game loads and persists the intended save.

The option copies only Saves, settings.json, settings.backup.json, and mod_settings.json. It does not copy Mods, ModsStaging, Unity/IL2CPP files, or Android's private /data/user/0 app sandbox.

## 12.7 Recorded physical Quest 2 BONELAB save compatibility and isolation test (December 22, 2026)

This follow-up test used a manually staged save migration to verify BONELAB's save compatibility and side-by-side behavior. It did not invoke QuestShift's automated `-MigrateSaves` option.

Environment:
- Headset: Meta Quest 2.
- Original package: `com.StressLevelZero.BONELAB`.
- Renamed package: `com.questshift.bonelab`.
- BONELAB version reported by Android package information: versionName `1.3590.65350`, versionCode `3590`.
- Original BONELAB installation and original save data were retained.
- Renamed APK was installed alongside the original package.
- Both renamed public OBB files were transferred to the renamed package's OBB directory.

Save staging and integrity:
- PASS: The renamed app was launched once to initialize its app-data directory, then closed.
- PASS: The renamed app's initial data was backed up to the PC before save files or settings were replaced.
- PASS: All 10 original save files were copied into the renamed app's Saves directory.
- PASS: The original `settings.json` and `settings.backup.json` were copied byte-for-byte. Their active-save references intentionally differed: `save_20261222.204321.save.json` and `save_20261222.204154.save.json`, respectively.
- PASS: Both referenced save files existed in the transferred set.
- PASS: SHA-256 comparison confirmed that all 10 transferred save files matched the PC source snapshot.
- PASS: Two small first-launch save files created by the renamed app were removed from the renamed app only after the original 10 saves were verified. The original installation was not changed.

In-game results:
- PASS: Renamed BONELAB completed shader prewarming and reached the main menu.
- PASS: The existing campaign progress and avatar loaded in the renamed installation.
- PASS: The user changed player height and shirt-size calibrations in the renamed installation, and BONELAB saved those changes.
- PASS: The original BONELAB was launched afterward and retained its own campaign and avatar.
- PASS: The user confirmed that the two installations maintained separate calibration data and save behavior.

Scope and limitations:
- This verifies BONELAB save compatibility and side-by-side data isolation for the tested Quest 2 and BONELAB build.
- Save files and settings were copied manually with ADB. QuestShift's automated `-MigrateSaves` workflow, including its own destination backup, transfer, verification, and rollback logic, was not executed in this test.
- The test does not establish compatibility with every Quest game or every BONELAB version.
- The original app and original save data were preserved. No original save files were deleted or overwritten.
