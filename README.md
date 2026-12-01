# RecognizeMe

English | [简体中文](README.zh-Hans.md)

RecognizeMe is a local lock-screen face recognition app for Apple Silicon Macs.

## Screenshots

![RecognizeMe face enrollment overview on macOS](docs/screenshots/enrollment-desktop.jpg)

| Notch Enrollment HUD | Setup Window |
| :---: | :---: |
| <img src="docs/screenshots/notch-enrollment-hud.png" alt="Notch enrollment HUD" width="356"> | <img src="docs/screenshots/setup-window.png" alt="Setup window" width="300"> |

![RecognizeMe preference pane in System Settings](docs/screenshots/system-settings.png)

## System Requirements

RecognizeMe requires an Apple Silicon Mac with a camera running macOS 15 or later.

macOS 26+ uses Liquid Glass styling for the enrollment ring and setup buttons; macOS 15 uses a matching translucent fallback.

## Installation

You can download the latest `.pkg` installer from the [Releases page](https://github.com/RyouDYFZ/RecognizeMe/releases).

The installer places two bundles on your Mac:

- `/Applications/RecognizeMe.app` (the background lock-screen agent and setup window)
- `/Library/PreferencePanes/RecognizeMe.prefPane` (the pane under **System Settings** > **RecognizeMe**)

On a fresh install, the setup window opens automatically after installation finishes. Upgrades keep your existing face templates and Keychain password intact and restart the background agent.

After installing a signed release, you can verify the signature and notarization with:

```bash
spctl -a -vv /Applications/RecognizeMe.app
```

## How to use it

### First-time setup

Open the setup window (or click **Open Setup…** at the bottom of **System Settings** > **RecognizeMe**) and work through each item:

1. Enable **Start RecognizeMe automatically at login** if you want it running after reboot.
2. Grant **Camera** and **Accessibility** permissions.
3. Save your macOS login password to the local Keychain.
4. Enroll your **Primary Face** by following the on-screen head-pose ring. You can optionally add one **Alternate Face** later (for example, with glasses or different lighting).

### On the lock screen

When your Mac locks, RecognizeMe checks that Camera and Accessibility permissions are granted, a face template is enrolled, and a login password is saved in Keychain. If everything is ready, a compact HUD drops down from the notch (or top edge on displays without a notch) and starts scanning with the front camera.

When your face matches, RecognizeMe checks that the loginwindow password field is focused and empty, retrieves your login password from Keychain, types it in character by character as Unicode events, and presses Return. If a non-matching face is detected, the HUD shakes horizontally and keeps scanning until you unlock, the display sleeps, or the failure limit is reached. If no face is in view, scanning does not count as a failed attempt and stops automatically after the idle camera timeout.

### Settings

All day-to-day options live in **System Settings** > **RecognizeMe**:

| Setting | Behavior |
|---|---|
| **Use RecognizeMe to unlock your Mac** | Master switch for the lock-screen agent |
| **Primary Face / Alternate Face** | Click a face to re-enroll it, or hover and click `×` to remove it. Removing the primary face automatically promotes the alternate face to primary. |
| **Password** | Update or remove the login password stored in Keychain |
| **Failed attempts before lockout** | Consecutive non-matching attempts (`1`–`10`, default `5`) before RecognizeMe locks out and yields to manual password entry |
| **Idle camera timeout on lock screen** | Stops the camera on an unattended awake lock screen (`1`, `2`, or `5` minutes; default `2` minutes) |
| **Gradual template evolution** | Optionally updates a separate evolved template during a short window after a verified unlock to adapt to gradual appearance or lighting changes |

When gradual template evolution is enabled, your original enrolled template is never overwritten. Evolved updates are rejected if their similarity to the original template drops below the configured anti-drift floor (`0.75`–`0.95`, default `0.85`). You can click **Restore Original** at any time to wipe the evolved template and revert bit-for-bit to the original enrollment.

### Security notes

Everything runs locally on your Mac. RecognizeMe makes no network connections and does not send logs, crash reports, or usage data anywhere. Raw face crops stay in memory during enrollment and are never written to disk; only AES-256-GCM encrypted templates are saved.

RecognizeMe works by keeping your login password in the local macOS Keychain (`ThisDeviceOnly`, never synced via iCloud) and typing it into the lock-screen password box after face verification. It is a convenience tool, not a replacement for Touch ID, FileVault, or your macOS password, and is not affiliated with Apple.

## Common Known Issues

### Doesn't unlock right after a cold reboot (FileVault / pre-boot login screen)

macOS does not launch user background agents until after you sign in once. After a restart or full logout, enter your password normally; RecognizeMe starts automatically after login and handles subsequent lock screens.

### Doesn't inject when you've already typed into the password field

By design, RecognizeMe refuses to inject your password if the password box already contains text or is no longer focused by `loginwindow`, so it never clobbers manual typing or types into another window. Clear the field (or finish typing manually) if you started typing before your face was recognized.

### Troubleshooting

If RecognizeMe isn't appearing on the lock screen or stops typing your password after an update, it is usually a stale macOS permission entry.

1. Lock and unlock your Mac once, or log out and back in.
2. Check **System Settings** > **RecognizeMe** to see whether Camera, Accessibility, Password, or Lockout is flagged.
3. If the lockout state was triggered (too many failed attempts or suspected spoofing), click **Reset** next to **Lockout** in **System Settings** > **RecognizeMe**, or unlock manually once.

#### Resetting macOS Camera and Accessibility permissions

```bash
tccutil reset Accessibility ryo.RecognizeMe
tccutil reset Camera ryo.RecognizeMe
```

Or do it manually without Terminal:

1. Quit RecognizeMe.
2. In **System Settings** > **Privacy & Security** > **Accessibility**, first toggle RecognizeMe off, then remove it with the minus (`-`) button.
3. Relaunch RecognizeMe and re-enable the permission when prompted.

## Checking Status & Logs

You can print a secret-free JSON status snapshot (permissions, enrolled template count, Keychain escrow presence, lockout counters) from Terminal:

```bash
/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe --status
```

Event and template-evolution logs are written as JSONL under `~/Library/Application Support/RecognizeMe/`:

- `agent-events.jsonl`
- `template-evolution-audit.jsonl`

Neither file records passwords, images, face embeddings, or raw match scores.

## Preferences & Data Storage

RecognizeMe stores its local files in `~/Library/Application Support/RecognizeMe/`:

- `settings.json` – preferences written by **System Settings** > **RecognizeMe**
- `agent-status.json` – latest non-secret runtime status reported by the agent
- `Vault/` – AES-256-GCM encrypted original and evolved face templates (`template_<UUID>_original.enc`, `template_<UUID>_evolved.enc`)

Encryption keys, lockout state, and your escrowed login password are stored in the local macOS Keychain under the `ryo.RecognizeMe.adjudicator.*` services (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, `kSecAttrSynchronizable = false`).

## Uninstallation

Open **System Settings** > **RecognizeMe** and click **Uninstall…** at the bottom.

After one administrator password prompt, RecognizeMe stops the background agent, unregisters its Login Item, quits System Settings, removes `/Library/PreferencePanes/RecognizeMe.prefPane` and `/Applications/RecognizeMe.app`, wipes `~/Library/Application Support/RecognizeMe/` and its Keychain entries, and forgets the installer package receipts.

---

## Contributing

### Localization

All 40 localizations live in `RecognizeMeShared/Localizable.xcstrings` (with app display name localization in `RecognizeMe/InfoPlist.xcstrings`).

After adding or editing strings, run the verification script to check key coverage and format specifiers across all languages:

```bash
python3 Tools/verify_localization.py
```

Pull requests for translation improvements are welcome.

### Building from source (for developers)

RecognizeMe has no third-party Swift package dependencies, though the bundled CoreML model weights (`Resources/Models/FacePrintArcFace.mlmodelc/weights/weight.bin`) are stored in Git LFS.

```bash
git clone https://github.com/RyouDYFZ/RecognizeMe.git
cd RecognizeMe
git lfs pull
```

`RecognizeMe.xcodeproj/project.xcproj` uses the Xcode 27 JSON project format and macOS 26/27 SDK APIs, so building locally requires Xcode 27+.

```bash
xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMe -configuration Release build
xcodebuild -project RecognizeMe.xcodeproj -scheme RecognizeMeSettings -configuration Release build
```

To assemble the unified `.pkg` installer locally into `build/`:

```bash
bash Packaging/build_pkg.sh
```

By default `build_pkg.sh` signs with your local Apple Development identity (or `DEVELOPER_ID_APP` / `DEVELOPER_ID_INSTALLER` / `NOTARY_PROFILE` if exported). If you don't have a signing certificate configured, pass `--no-xcode-signing --allow-adhoc`. Note that an ad-hoc build gets a different code-signing identity on every rebuild, so macOS will require re-granting Camera and Accessibility permissions and re-authorizing Keychain access each time.

## License

RecognizeMe is released under the [GNU General Public License v3.0](LICENSE).
