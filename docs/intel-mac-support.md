# Intel Mac Compatibility & Performance Guide

RecognizeMe ships Universal macOS binaries targeting both Apple Silicon (`arm64` / `arm64e`) and Intel (`x86_64`) Macs on **macOS 15–26** (macOS 27 is Apple Silicon only). Building from source still requires an **Apple Silicon Mac running Xcode 27+**, because Xcode 27 only installs and runs on Apple Silicon while cross-compiling Universal release artifacts.

## Binary & Installer Architecture Matrix

GitHub Actions builds the Universal binaries once in Xcode 27 and derives architecture-specific installers via `ditto --arch` prior to signing, producing three `.pkg` assets (each with a `.sha256` checksum) per release:

| Installer Variant | Asset Name | `RecognizeMe.app` + Sparkle Slices | Settings Hosts (`prefPane` / `Settings.app`) | `distribution.xml` `hostArchitectures` | Distribution |
|---|---|---|---|---|---|
| Universal | `RecognizeMe-<ver>-universal.pkg` | `arm64`, `x86_64` | `arm64`, `arm64e`, `x86_64` | `arm64,x86_64` | Manual download (all Macs) |
| Apple Silicon | `RecognizeMe-<ver>-arm64.pkg` | `arm64` | `arm64`, `arm64e` | `arm64` | Manual download + Sparkle `appcast.xml` |
| Intel | `RecognizeMe-<ver>-x86_64.pkg` | `x86_64` | `x86_64` | `x86_64` | Manual download + Sparkle `appcast-x86_64.xml` |

- `RecognizeMe.app` embeds `Sparkle.framework` (`arm64` / `x86_64`, no `arm64e`) and sets `LSRequiresNativeExecution = true` so Apple Silicon users cannot accidentally force the `x86_64` slice under Rosetta 2.
- Both Settings hosts retain `arm64e` pointer authentication in the `universal` and `arm64` variants (`x86_64` has no PAC hardware).

### Per-Architecture Sparkle Feeds

Sparkle 2.10.1 supports `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>` to hide Apple Silicon updates from Intel hosts, without an `x86_64`-only requirement tag. To preserve RecognizeMe's strict one-item-per-`sparkle:version` appcast invariant while pushing native per-architecture packages:

- **`appcast.xml`** (default `SUFeedURL`): serves `RecognizeMe-<ver>-arm64.pkg` and stamps `<sparkle:hardwareRequirements>arm64</sparkle:hardwareRequirements>` on every new release item, ensuring Intel clients never accept an `arm64` package while keeping all existing Apple Silicon installations seamlessly compatible.
- **`appcast-x86_64.xml`**: independently EdDSA-signed feed serving `RecognizeMe-<ver>-x86_64.pkg` without `<sparkle:hardwareRequirements>`. `SparkleUpdateController.feedURLString(for:)` selects this feed automatically when `HostPlatform.current.isIntelHardware` is `true` (via `SparkleUpdatePolicy.architectureFeedURLString`).

## Expected Behavioral Differences on Intel Macs

All core biometric features—enrollment, Dual-Verdict lock-screen authentication, Core ML neural presentation-attack detection (`AntiSpoofLiveness`), encrypted template vaulting, Keychain escrow, Edge Light, and both Settings hosts—remain enabled on Intel Macs. Hardware differences result in the following intentional fallbacks:

1. **No Apple Neural Engine (ANE)**: Both `ArcFaceCoreMLProvider` and `AntiSpoofCoreMLProvider` keep `MLComputeUnits.all`, which dispatches to ANE + GPU + CPU on Apple Silicon and GPU + CPU on Intel. Core ML load or inference failures continue to fail closed and yield to password entry.
2. **No Apple Silicon SPU Ambient Light Sensor (ALS)**:
   - `IOHIDAmbientLightSensorReader` queries AppleVendor HID `0xFF00/0x04`. Intel Macs generally do not expose a calibrated SPU HID ALS, so the reader backs off reconnects to 60 s and falls back cleanly.
   - Lock-screen presence operates in `interactionOnly` mode: the camera stays off in zero-camera standby until keyboard, mouse, or trackpad interaction wakes recognition.
   - With **Delay unlock after locking screen** enabled, manual lock requires user interaction rather than ALS "leave → return" detection.
   - Capture brightness feedback uses the EXIF + Y-plane fallback path; Edge Light low-light detection uses camera frame mean luminance while streaming.
3. **Display HUD Geometry**: Intel Macs do not have a physical display notch and automatically use the `floatingTopPill` layout. Private AppKit `_centerHUD*` selectors are guarded with `responds(to:)` and `method_getTypeEncoding` (`"{CGRect="`) before direct `IMP` invocation (which is ABI-correct via `sret` on both `arm64` and `x86_64`).
4. **Edge Light Display Brightness Boost**: `DisplayServices.framework` symbols are loaded dynamically; if absent on a specific Intel host or macOS release, `SystemDisplayBrightnessDriver.isAvailable` is `false` and Edge Light still renders border illumination without changing display brightness.
5. **Built-in Camera Classification**:
   - Standard Intel built-in FaceTime HD cameras backed by `com.apple.cmio.DAL.AppleCamera` pass the standard built-in allowlist.
   - If an Intel Mac exposes its integrated FaceTime HD camera via `com.apple.cmio.uvcassistantextension` or `com.apple.cmio.DAL.VDC-4`, a narrow Intel-only rule permits it as `.builtIn` only when transport is strictly `'bltn'`, Apple's system code signature verifies, and `modelID` does not match a known Apple external display USB product ID.
   - Apple external displays (`'usb '` / `'thun'`) and approved physical external cameras continue to work through their existing paths.
6. **Pointer Authentication**: `arm64e` pointer authentication remains active for both Settings hosts on Apple Silicon; `x86_64` has no equivalent hardware instruction set.

## Performance Architecture for CPU/GPU Hosts

Profiling Core ML `.cpuAndGPU` / `.all` without ANE revealed that the dominant latency hazard is **first-ever Metal/Core ML shader graph compilation** (~2.8–3.9 s per model on a cold OS cache), which is cached to disk by Core ML across process launches. RecognizeMe addresses this and slower steady-state inference through five coordinated mechanisms:

1. **Lock-onset model prewarm (`RecognitionPipelineRuntime.preloadModels`)**: Concurrently loads and runs a zero-frame warmup prediction (`CoreMLPrewarmable.prewarm()`) on both ArcFace and AntiSpoof during lock settle and camera ISP warmup, without emitting PAD audit events. Timing is logged via `model_prewarm_complete`.
2. **One-shot unlocked background compute-cache warmup (`warmComputeCaches`)**: 10 seconds after the resident agent is ready with at least one enrolled face while unlocked, RecognizeMe precompiles the OS Core ML/Metal kernel cache in `.utility` detached tasks using independent, uncached provider instances and immediately drops them—preserving idle RSS eviction semantics while keeping the first real lock-screen unlock fast.
3. **Integrated GPU preference on dual-GPU Intel MacBook Pros**: `HostPlatform.preferredCoreMLMetalDevice()` selects the non-removable low-power GPU (`isLowPower && !isRemovable`) on native Intel hardware so lock-screen recognition does not wake a discrete GPU. Single-GPU Intel Macs (e.g., iMac / Mac Pro) return `nil` and use the default device.
4. **Bounded quorum inter-frame latency compensation (`IdentityMatcher.isQuorumGapStale`)**: Keeps the 1.5 s base quorum timeout unchanged while compensating for the measured processing duration of the previous accepted frame (capped at `+1.5 s`, total ≤ `3.0 s`), preventing slow single-frame inference from continuously resetting the 3-frame quorum.
5. **In-flight verdict grace period (`inFlightVerdictGraceSeconds = 4.0`)**: Prevents the 5 s no-face verification window from parking the camera while a frame verdict is actively in flight (e.g., if OS compute caches were purged before lock).
6. **Adaptive camera exposure settle cap**: `LockScreenCameraFeed` extends `maxExposureSettleDurationSeconds` from `1.10 s` to `1.6 s` on native Intel hardware while keeping `isAdjustingExposure || isAdjustingWhiteBalance` early-exit behavior intact.
7. **Unchanged security & capture thresholds**:
   - AntiSpoof temporal thresholds (`minTemporalIdentityConsistency = 0.45`, `maxStaticIdenticalCosine = 0.99995`, `minLandmarkMicroMotionPixels = 0.25`) remain unchanged: longer inter-frame intervals naturally yield more micro-motion, CPU/GPU inference remains deterministic for static-replay detection, and `0.45` stays well below genuine p01.
   - Enrollment timeouts (`60 s` cardinal / `120 s` overall) remain unchanged because live enrollment capture runs Vision only; Core ML ArcFace runs once in batch on the completed crops.

## Real-Device Intel Validation Checklist

Because Apple Silicon Rosetta 2 executes x86_64 user code while Core ML still dispatches to Apple Silicon GPU/ANE, final sign-off on real Intel hardware should verify the following items:

### 1. Cross-compile standalone verification & benchmark binaries (on Apple Silicon build host)

```bash
mkdir -p /tmp/recognizeme-intel-kit

SUITE_ARCH=x86_64 bash Tools/SharedTestSupport/compile_suite.sh \
    /tmp/recognizeme-intel-kit/verify_platform_compat_x86_64 app \
    Tools/PlatformCompatibilityVerification/verify_platform_compat.swift

SUITE_ARCH=x86_64 bash Tools/SharedTestSupport/compile_suite.sh \
    /tmp/recognizeme-intel-kit/verify_unlock_gate_x86_64 app \
    Tools/UnlockGateVerification/benchmark_pipeline.swift \
    Tools/UnlockGateVerification/verify_unlock_gate.swift
```

Copy the signed Universal `.pkg` and both `*_x86_64` binaries to the target Intel Mac and install the `.pkg`.

### 2. Run platform compatibility (P1–P8) and pipeline benchmark on the Intel Mac

```bash
/path/to/verify_platform_compat_x86_64 --app /Applications/RecognizeMe.app
/path/to/verify_unlock_gate_x86_64 --benchmark /Applications/RecognizeMe.app
```

Verify:
- `P5` prints `arch=x86_64 translated=false ane=false`.
- `P3` confirms `isVImageRec601BitExact == true` on x86_64 SSE/AVX.
- `P8` passes numerical parity tolerances (`.cpuOnly` vs `.cpuAndGPU` vs `.all`).
- Record `frame_crop_and_infer_parallel`, `model_preload_both_concurrent`, and `first_frame_after_preload` medians for the Intel CPU/GPU baseline.

### 3. Inspect runtime telemetry and Diagnostic Export

```bash
/Applications/RecognizeMe.app/Contents/MacOS/RecognizeMe --export-logs
```

Check:
- `diagnostics-summary.json`:
  - `platform`: `processArchitecture == "x86_64"`, `isTranslated == false`, `hasNeuralEngine == false`, `cpuBrand` populated.
  - `cameras`: verify the built-in FaceTime HD camera's `cmioPlugInBundleID`, `transportType`, `isUsableAppleCamera == true`, and `isSelectedForRecognizeMe == true`.
  - `ambientLightSensors`: confirm clean fallback reason on Intel / T2 hardware (or record whether a specific Intel model exposes HID ALS).
- `agent-events.jsonl`:
  - `compute_cache_warmup_complete` fires ~10 s after agent readiness while unlocked.
  - `model_prewarm_complete` shows bounded lock-onset load + warm times.
  - `auth_camera_source` records the expected built-in camera source.

### 4. End-to-end functional & stability test

- Complete fresh **Primary Face** enrollment (confirm smooth Vision capture and batch template save).
- Perform **20 lock-screen unlock attempts** across:
  - Cold start right after install/reboot (testing background cache warmup and in-flight grace).
  - Normal room light and low light (confirming Edge Light luminance fallback and non-crashing DisplayServices handling).
  - Manual lock with **Delay unlock after locking screen** enabled (confirming zero-camera standby and immediate wake on keyboard/trackpad interaction).
  - Confirm System Settings pane (`RecognizeMe.prefPane`) and standalone `RecognizeMe Settings.app` both open and sync settings cleanly.
