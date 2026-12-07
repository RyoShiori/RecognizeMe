# External camera security policy

RecognizeMe prefers a usable built-in Mac camera and does not ask for consent to use it. When no usable built-in camera is available, enrollment may use a supported physical external camera only after the user reviews the camera name and accepts an in-app warning. Until then, the camera session and preview are not opened.

## Device eligibility

External devices must be connected, not suspended, use an explicitly supported physical transport (USB or Thunderbolt), and be exposed by the Apple-signed `com.apple.cmio.uvcassistantextension` system extension. The extension's bundle identifier and Apple code signature are checked against the installed system extension. Apple external-display cameras that use this UVC path remain eligible. Names suggesting a virtual camera, virtual transport, Continuity Camera, screen-capture providers, VideoDriverKit virtual-camera providers, unsupported CMIO plug-ins, and devices that disconnect or become suspended are rejected.

The policy intentionally does not trust a `com.apple.` identifier prefix, a manufacturer string, or a device name as evidence that a camera is physical. Built-in camera devices use their separate built-in selection path.

## Approval, authentication, and revocation

An approved external device's `AVCaptureDevice.uniqueID` and display metadata are stored in the app-owned, device-local Keychain namespace, never in `settings.json`. A signed local IPC command is required to revoke that record from System Settings. Approval is written only after enrollment persistence succeeds, is removed when the final face template is deleted, and is revalidated against current camera discovery after consent. If the approved device is unavailable or fails validation, lock-screen authentication fails closed to manual authentication.

The approved source is recorded in lock-screen audit events and travels with camera frames. External camera frames use the same face matcher, presentation-attack detection, password-injection checks, and optional template-evolution policy as built-in camera frames. This is an explicit user-selected convenience policy, not a claim that external hardware has built-in-camera security.

## Identity limitation

For ordinary UVC cameras, `uniqueID` is generally derived from device descriptors and connection location. It is not a cryptographic identity: another device can copy those descriptors and may appear to RecognizeMe as the approved camera. Keychain storage protects the approval record from arbitrary settings-file edits and unauthenticated notifications; it cannot prevent a physically cloned UVC identity. The consent screen calls out this risk. Users who do not accept it should cancel and use Touch ID or their macOS password instead.

When a built-in camera is unavailable (including a clamshell configuration where macOS reports it as unavailable), an approved, eligible external camera may be selected. A usable built-in camera always takes priority. Virtual and screen-capture sources remain denied regardless of the selected camera policy.
