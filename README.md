<div align="center">
  <p>
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset="docs/app-icon-dark.png">
      <source media="(prefers-color-scheme: light)" srcset="docs/app-icon-light.png">
      <img src="docs/app-icon-light.png" alt="RecognizeMe App Icon" width="144" height="144">
    </picture>
  </p>
  <h1 align="center">RecognizeMe</h1>
  <p>English | <a href="README.zh-Hans.md">简体中文</a></p>
  <p>
    <a href="https://trendshift.io/repositories/392214?utm_source=trendshift-badge&amp;utm_medium=badge&amp;utm_campaign=badge-trendshift-392214" target="_blank" rel="noopener noreferrer">
      <picture>
        <source media="(prefers-color-scheme: dark)" srcset="https://trendshift.io/api/badge/trendshift/repositories/392214/daily?language=Swift&amp;theme=dark"/>
        <img src="https://trendshift.io/api/badge/trendshift/repositories/392214/daily?language=Swift" alt="RyoShiori%2FRecognizeMe | Trendshift" width="250" height="55"/>
      </picture>
    </a>
  </p>
</div>

RecognizeMe is a local lock-screen face recognition app for Mac (Apple Silicon and Intel).

## Installation

You can download the latest `.pkg` installer from the [Releases page](https://github.com/RyouDYFZ/RecognizeMe/releases). Each release provides three installer variants (each paired with a `.sha256` checksum):

- `RecognizeMe-<version>-universal.pkg` — Universal installer for both Apple Silicon and Intel Macs
- `RecognizeMe-<version>-arm64.pkg` — Apple Silicon Macs (`arm64` + `arm64e` settings hosts)
- `RecognizeMe-<version>-x86_64.pkg` — Intel Macs (`x86_64`)

Sparkle automatic updates deliver the matching architecture package automatically (`-arm64.pkg` on Apple Silicon via `appcast.xml`, `-x86_64.pkg` on Intel via `appcast-x86_64.xml`).

The installer places two bundles on your Mac:

- `/Applications/RecognizeMe.app` (the background lock-screen agent and setup window)
- `/Library/PreferencePanes/RecognizeMe.prefPane` (the pane under **System Settings** > **RecognizeMe**)

On a fresh install, the setup window opens automatically after installation finishes. Upgrades keep your existing face templates and Keychain password intact and restart the background agent.

After installing a signed release, you can verify the signature and notarization with:

```bash
spctl -a -vv /Applications/RecognizeMe.app
```

## System Requirements

RecognizeMe runs natively as a Universal binary on **Apple Silicon Macs (macOS 15 or later)** and **Intel Macs (macOS 15–26; macOS 27 is Apple Silicon only)**. A built-in camera (or Apple external display camera) is preferred; Macs without one can use a supported physical external camera after an in-app confirmation.

macOS 26+ uses Liquid Glass styling for the enrollment ring and setup buttons; macOS 15 uses a matching translucent fallback.

### Running on Intel Macs

RecognizeMe ships full face recognition, neural presentation-attack detection, and dual-host settings support on Intel Macs, with the following hardware differences compared to Apple Silicon (see [Intel Mac compatibility & performance guide](docs/intel-mac-support.md) for architecture details and real-device verification steps):

- **Core ML on CPU/GPU (no Neural Engine)**: Both models use `.all` compute units (CPU + GPU on Intel) with lock-onset prewarm, a one-shot unlocked background compute-cache warmup to avoid first-use GPU shader compilation stalls, integrated-GPU preference on dual-GPU MacBook Pros, and bounded quorum latency compensation / in-flight verdict grace.
- **No Apple Silicon SPU Ambient Light Sensor (ALS)**: Lock-screen presence automatically runs in interaction-only mode—the camera stays off until you press a key or move/click the mouse or trackpad. With **Delay unlock after locking screen** enabled, waking verification relies on user interaction rather than ALS "leave → return" detection.
- **Low-light & Edge Light**: Lighting feedback and Edge Light low-light detection automatically use camera exposure metadata and frame luminance fallback (active while the camera is streaming). On hosts or macOS releases where private `DisplayServices` brightness symbols are unavailable, Edge Light still illuminates the border without display brightness boost.
- **Display HUD geometry**: Intel Macs have no physical display notch and automatically use the floating top-pill HUD layout.
- **Built-in & external cameras**: Built-in FaceTime HD cameras match via `AppleCamera` DAL or a narrow Intel-only built-in-transport (`'bltn'`) UVC/VDC rule; confirm built-in detection via **Export Logs…** (`diagnostics-summary.json`). Approved physical external cameras remain supported.

## Screenshots

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Enrollment_Desktop_Dark.png">
  <source media="(prefers-color-scheme: light)" srcset="docs/screenshots/Enrollment_Desktop_Light.png">
  <img src="docs/screenshots/Enrollment_Desktop_Light.png" alt="RecognizeMe face enrollment overview on macOS">
</picture>

| Notch Enrollment HUD | Setup Window |
| :---: | :---: |
| <img src="docs/screenshots/Notch.png" alt="Notch enrollment HUD" width="330"> | <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/Setup_Window_Dark.png"><source media="(prefers-color-scheme: light)" srcset="docs/screenshots/Setup_Window_Light.png"><img src="docs/screenshots/Setup_Window_Light.png" alt="Setup window" width="300"></picture> |

<div align="center">

| RecognizeMe preference pane in System Settings |
| :---: |
| <picture><source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/System_Settings_Dark.png"><source media="(prefers-color-scheme: light)" srcset="docs/screenshots/System_Settings_Light.png"><img src="docs/screenshots/System_Settings_Light.png" alt="RecognizeMe preference pane in System Settings"></picture> |

</div>

## How to use it

### First-time setup

Open the setup window (automatically on first install, by opening RecognizeMe, or by clicking **Add Face** in **System Settings** > **RecognizeMe**) and work through each item:

1. Enable **Start RecognizeMe automatically at login** if you want it running after reboot.
2. Allow **Camera**. On macOS 27.3 or later, open **Privacy & Security > System & App Protection Override**, select RecognizeMe, and review **Control Your Entire Mac and All Apps**. Automatic unlock requires this full-control grant because **Ask First** requests cannot be confirmed on the lock screen. With **Choose Apps**, you can continue to unlock manually. On earlier macOS releases, use **Accessibility**.
3. Save your macOS login password to the local Keychain.
4. Enroll your **Primary Face** by following the on-screen head-pose ring. You can optionally add one **Alternate Face** later (for example, with glasses or different lighting).

### On the lock screen

When your Mac locks, RecognizeMe checks camera and lock-screen control permissions, the enrolled face template, and the login password stored in Keychain. If everything is ready, a compact HUD drops down from the notch (or top edge on displays without a notch) while keeping the camera off until human presence or device interaction is detected.

On Macs with a readable Ambient Light Sensor (built-in ALS while the MacBook lid is open, or an external display ALS), RecognizeMe continuously monitors presence on the lock screen via the read-only ALS: the camera turns on only when someone arrives in front of the screen and shuts off automatically when you step away, without relying on a continuous-camera idle timeout. On Macs without a readable ALS (or a closed-lid MacBook without an external display ALS), RecognizeMe keeps the camera off in standby and activates face recognition only on keyboard, mouse, or trackpad interaction.

By default, **Delay unlock after locking screen** is enabled so locking your Mac manually (via shortcut, Apple menu, or hot corner) while seated does not unlock it right back. RecognizeMe stays in zero-camera standby until either the Ambient Light Sensor detects you stepping away and returning, or you interact with the keyboard, mouse, or trackpad to signal unlock intent. Waking from sleep or dismissing the screen saver opens the camera immediately for verification. You can disable this option in **System Settings** > **RecognizeMe** if you prefer opening the camera immediately after every lock.

When your face matches, RecognizeMe checks that the loginwindow password field is focused and empty, retrieves your login password from Keychain, types it in character by character as Unicode events, and presses Return. If a non-matching face is detected, the HUD shakes horizontally and keeps scanning until you unlock, you step away, the display sleeps, or the failure limit is reached. If no face is in view, scanning never counts as a failed attempt and the camera turns off automatically when nobody is present.

### Settings

All day-to-day options live in **System Settings** > **RecognizeMe**:

| Setting | Behavior |
|---|---|
| **Use RecognizeMe to unlock your Mac** | Master switch for the lock-screen agent |
| **Delay unlock after locking screen** | Enabled by default. After manually locking your Mac, holds zero-camera standby until the Ambient Light Sensor detects you stepping away and returning (on ALS-capable setups with an open lid or external display ALS), or until you interact with the keyboard, mouse, or trackpad; waking from sleep still activates verification immediately |
| **Primary Face / Alternate Face** | Click a face to re-enroll it, or hover and click `×` to remove it. Removing the primary face automatically promotes the alternate face to primary. |
| **Approved external camera** | Shows the external camera approved during enrollment. Use **Remove** to revoke approval. |
| **Password** | Update or remove the login password stored in Keychain |
| **Failed attempts before lockout** | Consecutive non-matching attempts (`1`–`10`, default `5`) before RecognizeMe locks out and yields to manual password entry |
| **Require Touch ID or password after** | Optional reauthentication window (`Off`, `15` / `30` / `45` minutes, `1` hour, or `4` hours; default `Off`). When enabled, face unlock pauses once this time has elapsed since your last manual Touch ID or password unlock (including login) — face unlocks do not reset the timer, and the lock-screen notch shows the fingerprint icon without turning on the camera until you authenticate with Touch ID or your password again |
| **Gradual template evolution** | Optionally updates a separate evolved template during a short window after a verified unlock to adapt to gradual appearance or lighting changes |

When gradual template evolution is enabled, your original enrolled template is never overwritten. Evolved updates are rejected if their similarity to the original template drops below the configured anti-drift floor (`0.75`–`0.95`, default `0.85`). You can click **Restore Original** at any time to wipe the evolved template and revert bit-for-bit to the original enrollment.

### Security notes

All face recognition, anti-spoofing, template encryption, and Keychain operations run locally on your Mac. RecognizeMe never uploads biometrics, logs, crash reports, or usage telemetry. The only outbound network request is checking the EdDSA-signed Sparkle 2 update feed (`appcast.xml`) on GitHub Releases (on agent launch, every 24 hours, or when clicking **Check for Updates…** at the bottom of **System Settings** > **RecognizeMe**, with system profiling disabled). Raw face crops stay in memory during enrollment and are never written to disk; only AES-256-GCM encrypted templates are saved.

RecognizeMe uses standard 2D RGB camera video combined with a bundled CoreML neural presentation-attack detection model (`AntiSpoofLiveness`), multi-frame consistency, and frozen-frame checks; because standard cameras lack depth/infrared sensors, borderless high-definition monitor replays or 3D masks can still pose a presentation risk. Built-in cameras and Apple external display cameras are preferred without extra approval. A supported physical external camera is used only when no usable built-in or Apple display camera is available and the user confirms its use during enrollment. External cameras go through the same matching, anti-spoofing, and login-password checks as a built-in camera, but automatic post-unlock template donations (`inferredDynamic`) are disabled for external sources (manual-confirmation updates after password or Touch ID unlock remain supported). USB camera identifiers are not cryptographic hardware identities and can be cloned; the in-app confirmation warns about this limitation, and approval can be revoked in System Settings. See [the external-camera security policy](docs/external-camera-security.md) for the trust boundary and device allowlist. Virtual cameras, Continuity Camera, screen-capture sources, unsupported transports, and suspended or disconnected devices are rejected. When signed with a provisioned App ID, RecognizeMe stores keys and your escrowed login password in the SEP-backed Data Protection Keychain (`ThisDeviceOnly`, never synced via iCloud), falling back to code-signature-scoped items in the local login Keychain on unprofiled local builds. It is a convenience tool, not a replacement for Touch ID, FileVault, or your macOS password, and is not affiliated with Apple.

## Common Known Issues

### Doesn't unlock right after a cold reboot (FileVault / pre-boot login screen)

macOS does not launch user background agents until after you sign in once. After a restart or full logout, enter your password normally; RecognizeMe starts automatically after login and handles subsequent lock screens.

### Doesn't inject when you've already typed into the password field

By design, RecognizeMe refuses to inject your password if the password box already contains manual typing or is no longer focused by `loginwindow`, so it never clobbers manual input or types into another window (with **Delay unlock after locking screen** enabled, a single keypress used to trigger unlock is cleared automatically, while continuing to type still yields immediately). Clear the field or finish typing manually if you started entering your password before your face was recognized.

### Troubleshooting

After an update, automatic unlock can stop at startup or at the lock-screen permission check. Both conditions can occur together.

1. Lock and unlock your Mac once, or log out and back in.
2. In **System Settings > RecognizeMe**, check the startup, lockout, and permission messages. In an exported diagnostic archive, `agentStatus.startupPolicyState` identifies the startup state. On macOS 27.3 or later, `permissions.protectionOverride` reports the measured authorization scope and event-posting access. Use `permissions.source` to identify the process sampled. The resident agent reports its own grants. A standalone command-line process (`localProcess`) can inherit Terminal’s permissions. For a limited grant, the export dialog also lets you record the per-app rule shown in System Settings.
3. If the lockout state was triggered (too many failed attempts or anti-spoofing / static-frame replay detection), click **Reset** next to **Lockout** in **System Settings** > **RecognizeMe**, or unlock manually once.

#### Resetting camera and accessibility permissions on earlier macOS releases

```bash
tccutil reset Accessibility ryo.RecognizeMe
tccutil reset Camera ryo.RecognizeMe
```

Or do it manually without Terminal:

1. Quit RecognizeMe in Activity Monitor.
2. In **System Settings** > **Privacy & Security** > **Accessibility**, first toggle RecognizeMe off, then remove it with the minus (`-`) button.
3. Relaunch RecognizeMe and re-enable the permission when prompted.

## Checking Status & Logs

You can print a secret-free JSON status snapshot (permissions, enrolled template count, Keychain escrow presence, lockout counters) from Terminal:

```bash
/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe --status
```

Event, enrollment, anti-spoofing, template-evolution, and Sparkle update logs are written as JSONL under `~/Library/Application Support/RecognizeMe/`:

- `agent-events.jsonl`
- `enrollment-audit.jsonl`
- `anti-spoof-audit.jsonl`
- `template-evolution-audit.jsonl`
- `update-audit.jsonl`

To bundle all non-sensitive logs, settings, hardware/sensor diagnostics, and recent `ryo.RecognizeMe` unified system logs into a shareable `.zip` archive (excluding `Vault/`, Keychain items, camera images, and home-directory usernames), click **Export Logs…** in **System Settings** > **RecognizeMe**, or run:

```bash
/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe --export-logs
```

None of these files record passwords, images, face embeddings, or raw match scores.

## Preferences & Data Storage

RecognizeMe stores its local files in `~/Library/Application Support/RecognizeMe/`:

- `settings.json` – preferences written by **System Settings** > **RecognizeMe**
- `agent-status.json` – latest non-secret runtime status reported by the agent
- `Vault/` – AES-256-GCM encrypted original and evolved face templates (`template_<UUID>_original.enc`, `template_<UUID>_evolved.enc`)

Encryption keys, lockout state, and your escrowed login password are stored in the local macOS Keychain under the `ryo.RecognizeMe.adjudicator.*` services (`kSecAttrSynchronizable = false`; Data Protection Keychain `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` when provisioned, with automatic local Keychain fallback on unprofiled builds).

### Prerelease (Beta) Update Channel

By default, RecognizeMe only receives stable releases, and there is intentionally no prerelease toggle in the Settings UI. To opt in to beta builds via Sparkle:

1. Open `~/Library/Application Support/RecognizeMe/settings.json`.
2. Change `"receivePrereleaseUpdates"` from `false` to `true` (or add `"receivePrereleaseUpdates": true` inside the JSON object) and save.
3. Click **Check for Updates…** in RecognizeMe Settings (or wait for the next automatic check) — no app restart is needed.

Beta builds display a blue grid beta icon and a `-beta.N` version string (for example, `1.6.0-beta.1`). When you change `"receivePrereleaseUpdates"` back to `false`, RecognizeMe does **not** downgrade: you remain on the current beta build and automatically upgrade back to the stable channel (restoring the standard icon) when the next stable release is published. If `settings.json` is missing, malformed, or contains an invalid value for `receivePrereleaseUpdates`, RecognizeMe silently falls back to `false` (stable channel only).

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

RecognizeMe links [Sparkle 2](https://github.com/sparkle-project/Sparkle) via Swift Package Manager (`Package.resolved` pinned to `2.10.1`); the bundled CoreML face-recognition weights (`Resources/Models/FacePrintArcFace.mlmodelc/weights/weight.bin`) and the `Models/AntiSpoofLiveness` submodule use Git LFS.

```bash
git clone --recurse-submodules https://github.com/RyouDYFZ/RecognizeMe.git
cd RecognizeMe
git lfs pull
git submodule update --init --recursive
```

`RecognizeMe.xcodeproj/project.xcproj` uses the Xcode 27 JSON project format and macOS 26/27 SDK APIs, so building from source requires an **Apple Silicon Mac** running **Xcode 27+** (Xcode 27 only installs and runs on Apple Silicon). Release builds produce **Universal** binaries (`RecognizeMe.app`: `arm64 + x86_64`; `RecognizeMe.prefPane` and `RecognizeMe Settings.app`: `arm64 + arm64e + x86_64`). See [Intel Mac support & validation](docs/intel-mac-support.md) for cross-compiling standalone verification/benchmark binaries for Intel Macs.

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

RecognizeMe uses a **per-component licensing model** (see [LICENSES.md](LICENSES.md) for the path-by-path index):

| Component | License | Notes |
|---|---|---|
| **RecognizeMe App, Preference Pane & Scripts** (`RecognizeMe/`, `RecognizeMeSettings/`, `RecognizeMeShared/`, `Packaging/`, `Tools/`, `Models/AntiSpoofLiveness/scripts/`) | [`GPL-3.0-only`](LICENSE) | Original source code copyright © 2026 Ryo (`RyouDYFZ`) |
| **`AntiSpoofLiveness` Model Weights** (`Models/AntiSpoofLiveness/*.mlpackage`) | [Custom Non-Commercial Research License](Models/AntiSpoofLiveness/LICENSE) + `Apache-2.0` architecture notice | **Not GPL-3.0.** Fine-tuned on **CelebA-Spoof** from **ImageNet-1K** pretrained `tf_efficientnetv2_b0.in1k` (`timm` / Google `automl/efficientnetv2`) |
| **`FacePrintArcFace` Model Weights** (`Resources/Models/FacePrintArcFace.mlmodelc`) | [MIT Code + WebFace4M Non-Commercial Terms](Resources/Models/LICENSE.md) | **Not GPL-3.0.** Converted from [`minchul/cvlface_adaface_ir50_webface4m`](https://huggingface.co/minchul/cvlface_adaface_ir50_webface4m) (`mk-minchul/CVLface`, Copyright © 2022 Minchul Kim) |
| **Reference Animations, Sounds, Iconography & Verbatim System UI Terms** | All Rights Reserved by Upstream Owners (Excluded from GPL-3.0) | Rights remain with Apple Inc. / Alcove; retained solely for personal non-commercial evaluation |
| **`Sparkle` Update Framework** (SPM: `sparkle-project/Sparkle`) | [MIT + External Permissive Notices](Resources/Licenses/Sparkle-LICENSE.txt) | Embedded macOS updater framework (GPL-3.0 compatible) |

**Overall Non-Commercial Release Notice**: Because prebuilt `.pkg` releases and full builds bundle two non-commercial research model weights alongside excluded third-party reference assets, **the bundled release as a whole is strictly non-commercial**. Only the original source code itself is `GPL-3.0-only`; anyone forking RecognizeMe for commercial use **must replace both model weight packages and all non-GPL reference assets**.
