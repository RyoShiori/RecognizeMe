// SPDX-License-Identifier: GPL-3.0-only
//
//  FaceCaptureTypes.swift
//  RecognizeMe
//
//  Public data contracts, configuration, events, and sample types for the Face Capture Engine.
//
//  Architecture boundary:
//    - Engine -> UI: strictly via `FaceCaptureEvent` (zero direct UI/SwiftUI view references).
//    - Engine -> Recognition Pipeline: strictly via `EnrollmentSampleBatch` / `FaceEnrollmentSampleConsumer`.
//

import AVFoundation
import CoreGraphics
import CoreMediaIO
import CryptoKit
import Foundation
import Security
import Synchronization

// MARK: - Shared Camera Device Selection

nonisolated enum CameraSourceKind: String, Codable, Equatable, Sendable {
    case builtIn
    case appleDisplay
    case external

    /// Automatic post-unlock `inferredDynamic` template donations are restricted strictly to built-in Mac cameras.
    /// External sources (including external displays and approved UVC webcams) still retain `confirmedDynamic`
    /// updates after manual password / Touch ID unlock.
    var allowsInferredDynamicEvolution: Bool {
        self == .builtIn
    }
}

/// Stable device attributes persisted in Keychain and re-verified on lock screen & re-enrollment.
nonisolated struct ExternalCameraMatchIdentity: Equatable, Sendable {
    let uniqueID: String
    let modelID: String
    let manufacturer: String?

    init(uniqueID: String, modelID: String, manufacturer: String? = nil) {
        self.uniqueID = uniqueID
        self.modelID = modelID
        self.manufacturer = Self.normalizedManufacturer(manufacturer)
    }

    init(identity: CameraDeviceIdentity) {
        self.init(
            uniqueID: identity.uniqueID,
            modelID: identity.modelID,
            manufacturer: identity.manufacturer
        )
    }

    static func normalizedManufacturer(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    func matches(uniqueID: String, modelID: String, manufacturer: String?) -> Bool {
        guard !self.uniqueID.isEmpty, self.uniqueID == uniqueID else {
            return false
        }
        guard self.modelID == modelID else {
            return false
        }
        return self.manufacturer == Self.normalizedManufacturer(manufacturer)
    }

    func matches(_ other: ExternalCameraMatchIdentity) -> Bool {
        matches(
            uniqueID: other.uniqueID,
            modelID: other.modelID,
            manufacturer: other.manufacturer
        )
    }
}

nonisolated struct CameraDeviceIdentity: Equatable, Sendable {
    let uniqueID: String
    let localizedName: String
    let manufacturer: String?
    let modelID: String
    let source: CameraSourceKind

    init(
        uniqueID: String,
        localizedName: String,
        manufacturer: String? = nil,
        modelID: String,
        source: CameraSourceKind
    ) {
        self.uniqueID = uniqueID
        self.localizedName = localizedName
        self.manufacturer = ExternalCameraMatchIdentity.normalizedManufacturer(manufacturer)
        self.modelID = modelID
        self.source = source
    }

    var matchIdentity: ExternalCameraMatchIdentity {
        ExternalCameraMatchIdentity(identity: self)
    }

    var sanitizedModelID: String {
        Self.sanitizeAuditToken(modelID)
    }

    var uniqueIDAuditHash: String {
        Self.auditHash(forUniqueID: uniqueID)
    }

    /// Non-secret audit string combining camera source, sanitized `modelID`, and truncated SHA-256 of `uniqueID`.
    var auditSummary: String {
        "source=\(source.rawValue) modelID=\(sanitizedModelID) uidHash=\(uniqueIDAuditHash)"
    }

    static func sanitizeAuditToken(_ raw: String, maxLength: Int = 48) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, maxLength > 0 else { return "unknown" }
        var out = ""
        out.reserveCapacity(min(trimmed.unicodeScalars.count, maxLength))
        var scalarCount = 0
        for scalar in trimmed.unicodeScalars {
            if scalarCount >= maxLength { break }
            if CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.controlCharacters.contains(scalar)
                || scalar.value < 0x20
                || scalar.value == 0x7F {
                out.append("_")
            } else {
                out.unicodeScalars.append(scalar)
            }
            scalarCount += 1
        }
        return out.isEmpty ? "unknown" : out
    }

    /// Truncated 12-hex-char SHA-256 digest of `uniqueID` for secret-free audit correlation.
    static func auditHash(forUniqueID uniqueID: String) -> String {
        guard !uniqueID.isEmpty else { return "none" }
        let digest = SHA256.hash(data: Data(uniqueID.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated struct ExternalCameraConsentFlow: Equatable, Sendable {
    private(set) var confirmedCamera: CameraDeviceIdentity?
    private(set) var selectedCamera: CameraDeviceIdentity?

    mutating func confirm(_ identity: CameraDeviceIdentity) {
        guard identity.source == .external else { return }
        confirmedCamera = identity
    }

    mutating func recordSelection(_ identity: CameraDeviceIdentity) {
        selectedCamera = identity
    }

    func approvalIdentity(enrollmentSucceeded: Bool) -> CameraDeviceIdentity? {
        guard enrollmentSucceeded,
              let confirmedCamera,
              let selectedCamera,
              confirmedCamera.source == .external,
              selectedCamera.source == .external,
              confirmedCamera.matchIdentity.matches(selectedCamera.matchIdentity) else {
            return nil
        }
        return selectedCamera
    }

    mutating func reset() {
        confirmedCamera = nil
        selectedCamera = nil
    }
}

/// Selected `AVCaptureDevice` paired with its off-main-thread resolved `CameraDeviceIdentity`.
nonisolated struct CameraDeviceSelection: @unchecked Sendable {
    let device: AVCaptureDevice
    let identity: CameraDeviceIdentity
}

private nonisolated struct CMIODeviceMetadata: Sendable {
    let plugInBundleID: String?
    let manufacturer: String?
}

/// Single-pass snapshot of the CoreMediaIO device bus (`uniqueID -> CMIOObjectID`),
/// avoiding redundant $O(N^2)$ `kCMIOHardwarePropertyDevices` IPC scans per discovery pass.
private nonisolated struct CMIODeviceCatalog: Sendable {
    private let objectIDsByUniqueID: [String: CMIOObjectID]

    static func current() -> CMIODeviceCatalog {
        var devicesAddr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var dataSize: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(
            CMIOObjectID(kCMIOObjectSystemObject),
            &devicesAddr,
            0,
            nil,
            &dataSize
        ) == noErr,
        dataSize >= UInt32(MemoryLayout<CMIOObjectID>.size) else {
            return CMIODeviceCatalog(objectIDsByUniqueID: [:])
        }

        let count = Int(dataSize) / MemoryLayout<CMIOObjectID>.size
        var deviceIDs = [CMIOObjectID](repeating: 0, count: count)
        var dataUsed: UInt32 = 0
        guard CMIOObjectGetPropertyData(
            CMIOObjectID(kCMIOObjectSystemObject),
            &devicesAddr,
            0,
            nil,
            dataSize,
            &dataUsed,
            &deviceIDs
        ) == noErr else {
            return CMIODeviceCatalog(objectIDsByUniqueID: [:])
        }

        // Respect `dataUsed` in case a device hot-unplugged between size query and fetch.
        let actualCount = min(count, Int(dataUsed) / MemoryLayout<CMIOObjectID>.size)
        var map: [String: CMIOObjectID] = [:]
        map.reserveCapacity(actualCount)
        for deviceID in deviceIDs.prefix(actualCount) where deviceID != 0 {
            if let uid = readCFStringProperty(
                objectID: deviceID,
                selector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceUID)
            ) {
                map[uid] = deviceID
            }
        }
        return CMIODeviceCatalog(objectIDsByUniqueID: map)
    }

    private static func readCFStringProperty(
        objectID: CMIOObjectID,
        selector: CMIOObjectPropertySelector
    ) -> String? {
        var addr = CMIOObjectPropertyAddress(
            mSelector: selector,
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(objectID, &addr) else { return nil }
        let cfStringSize = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var ref: Unmanaged<CFString>?
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(objectID, &addr, 0, nil, cfStringSize, &used, &ref) == noErr,
              used == cfStringSize,
              let value = ref?.takeRetainedValue() as String? else {
            return nil
        }
        return value
    }

    func plugInBundleID(for uniqueID: String) -> String? {
        guard let deviceID = objectIDsByUniqueID[uniqueID] else { return nil }
        let objectIDSize = UInt32(MemoryLayout<CMIOObjectID>.size)
        var plugInAddr = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyPlugIn),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        guard CMIOObjectHasProperty(deviceID, &plugInAddr) else { return nil }
        var plugInID: CMIOObjectID = 0
        var plugInUsed: UInt32 = 0
        guard CMIOObjectGetPropertyData(deviceID, &plugInAddr, 0, nil, objectIDSize, &plugInUsed, &plugInID) == noErr,
              plugInUsed == objectIDSize,
              plugInID != 0 else {
            return nil
        }
        return Self.readCFStringProperty(
            objectID: plugInID,
            selector: CMIOObjectPropertySelector(kCMIOPlugInPropertyBundleID)
        )
    }

    func manufacturer(for uniqueID: String) -> String? {
        guard let deviceID = objectIDsByUniqueID[uniqueID],
              let raw = Self.readCFStringProperty(
                  objectID: deviceID,
                  selector: CMIOObjectPropertySelector(kCMIOObjectPropertyManufacturer)
              ) else {
            return nil
        }
        return ExternalCameraMatchIdentity.normalizedManufacturer(raw)
    }

    func resolvedManufacturer(for device: AVCaptureDevice) -> String? {
        manufacturer(for: device.uniqueID)
            ?? ExternalCameraMatchIdentity.normalizedManufacturer(device.manufacturer)
    }

    func metadata(for device: AVCaptureDevice) -> CMIODeviceMetadata {
        let uid = device.uniqueID
        return CMIODeviceMetadata(
            plugInBundleID: plugInBundleID(for: uid),
            manufacturer: resolvedManufacturer(for: device)
        )
    }
}

/// Selects built-in Mac cameras preferentially, permits Apple first-party external display cameras
/// (e.g. Studio Display) without extra consent, and only permits an explicitly approved third-party
/// physical external camera for lock-screen authentication.
nonisolated enum CameraDeviceSelector {
    /// CoreAudio `kAudioDeviceTransportTypeBuiltIn` (`'bltn'`).
    static let builtInTransportType: Int32 = 0x626c746e
    /// CoreAudio `kAudioDeviceTransportTypeVirtual` (`'virt'`).
    private static let virtualTransportType: Int32 = 0x76697274
    /// Wireless transport (`'wifi'`).
    private static let wirelessTransportType: Int32 = 0x77696669
    /// Bluetooth transport (`'blue'`).
    private static let bluetoothTransportType: Int32 = 0x626c7565
    /// AirPlay transport (`'airp'`).
    private static let airPlayTransportType: Int32 = 0x61697270

    private static let disallowedNonPhysicalTransportTypes: Set<Int32> = [
        virtualTransportType,
        wirelessTransportType,
        bluetoothTransportType,
        airPlayTransportType,
    ]

    private static let physicalExternalTransportTypes: Set<Int32> = [
        0x75736220, // USB ('usb ')
        0x7468756e, // Thunderbolt ('thun')
    ]

    /// Apple-signed built-in Mac camera CMIO providers across Apple Silicon ISP generations
    /// (`appleh13camerad` on H13/M1/M2/M3 Macs, `appleh16camerad` on H16 ISP Macs, `cameracaptured`
    /// on Exclaves-backed Macs) and legacy built-in `AppleCamera` DAL (covering Intel FaceTime HD).
    /// On Apple Silicon, USB UVC / external-display DAL plug-ins (`uvcassistantextension`, `DAL.VDC-4`)
    /// are excluded so external cameras never inherit built-in-only privileges. On Intel Macs, an
    /// internal FaceTime HD camera exposed over UVC/VDC is additionally permitted only when its
    /// transport is strictly `'bltn'`, its Apple signature verifies, and it is not a known Apple
    /// external display USB model ID.
    private static let approvedBuiltInPlugInPathsByBundleID: [String: [URL]] = [
        "com.apple.cameracaptured": [
            URL(fileURLWithPath: "/usr/libexec/cameracaptured"),
        ],
        "com.apple.appleh13camerad": [
            URL(fileURLWithPath: "/usr/sbin/appleh13camerad"),
        ],
        "com.apple.appleh16camerad": [
            URL(fileURLWithPath: "/usr/sbin/appleh16camerad"),
            URL(fileURLWithPath: "/usr/libexec/cameraispd"),
        ],
        "com.apple.cameraispd": [
            URL(fileURLWithPath: "/usr/libexec/cameraispd"),
        ],
        "com.apple.cmio.DAL.AppleCamera": [
            URL(fileURLWithPath: "/System/Library/Frameworks/CoreMediaIO.framework/Versions/A/Resources/AppleCamera.plugin"),
            URL(fileURLWithPath: "/Library/CoreMediaIO/Plug-Ins/DAL/AppleCamera.plugin"),
        ],
    ]

    /// Apple-signed physical UVC/display camera CMIO providers and their system bundle locations.
    /// `com.apple.cmio.DAL.VDC-4` is Apple's legacy UVC/display camera DAL plug-in (NOT a virtual/screen-capture plug-in).
    private static let approvedExternalPlugInPathsByBundleID: [String: [URL]] = [
        "com.apple.cmio.uvcassistantextension": [
            URL(fileURLWithPath: "/System/Library/Frameworks/CoreMediaIO.framework/Versions/A/Resources/UVCAssistant.systemextension"),
            URL(fileURLWithPath: "/System/Library/ExtensionKit/Extensions/UVCAssistant.systemextension"),
        ],
        "com.apple.cmio.DAL.VDC-4": [
            URL(fileURLWithPath: "/System/Library/Frameworks/CoreMediaIO.framework/Versions/A/Resources/VDC.plugin"),
            URL(fileURLWithPath: "/Library/CoreMediaIO/Plug-Ins/DAL/VDC.plugin"),
        ],
    ]

    private static let approvedExternalPlugInBundleIDs: Set<String> = Set(approvedExternalPlugInPathsByBundleID.keys)

    /// Apple-signed UVC/VDC CMIO plug-ins that may back an internal FaceTime HD camera on Intel
    /// Macs when macOS reports built-in transport (`'bltn'`). Never used on Apple Silicon.
    private static let intelBuiltInUVCPlugInBundleIDs: Set<String> = [
        "com.apple.cmio.uvcassistantextension",
        "com.apple.cmio.DAL.VDC-4",
    ]

    /// Device types queried when discovering Apple external display cameras and third-party external cameras.
    /// On macOS, `AVCaptureDALDevice.deviceType` reports `.builtInWideAngleCamera` (not `.external`) whenever
    /// `transportType` is `'bltn'`, `'usb '`, or `'pci '` and `manufacturer` starts with `"Apple"` (including
    /// Apple Studio Display backed by `com.apple.cmio.uvcassistantextension` and Apple displays backed by
    /// `com.apple.cmio.DAL.VDC-4`). Companion `.deskViewCamera` and `.continuityCamera` types remain excluded.
    static let externalCandidateDiscoveryDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .external,
    ]

    private static let appleFirstPartyManufacturers: Set<String> = [
        "Apple Inc.",
        "Apple",
        "Apple Computer, Inc.",
    ]

    /// Known Apple external display camera USB Product IDs under Apple Vendor ID `1452` (`0x05AC`),
    /// matching `AVFCapture` (`-[AVCaptureDevice_Tundra appleDisplayPID]`) and `UVCUserService.dext` / `VDCAssistant`:
    /// `4372` (`0x1114` Studio Display J327), `4374` (`0x1116` J427), `4376` (`0x1118` J527),
    /// `4359` (`0x1107` Thunderbolt Display), `34049` (`0x8501` LED Cinema Display), `34056` (`0x8508` Thunderbolt Display).
    private static let knownAppleDisplayUSBProductIDs: Set<Int> = [
        4359,
        4372,
        4374,
        4376,
        34049,
        34056,
    ]

    static let continuityCapturePlugInBundleID = "com.apple.cmio.ContinuityCaptureAgent"

    private static let disallowedPlugInBundleIDs: Set<String> = [
        continuityCapturePlugInBundleID,
        "com.apple.cmio.iOSScreenCaptureAssistant",
        "com.apple.cmio.DAL.iOSScreenCapture",
        "com.apple.cmio.videodriverkithostextension",
        "com.apple.cmio.LaunchCMIOUserExtensionsAgent",
    ]

    /// Per-process bounded cache for Apple system plug-in code-signature checks (SSV-immutable per boot).
    private static let maxPlugInSignatureCacheEntries = 32
    private static let plugInSignatureValidityCache = Mutex<[String: Bool]>([:])

    static func isContinuityCamera(
        deviceType: AVCaptureDevice.DeviceType,
        plugInBundleID: String?
    ) -> Bool {
        deviceType == .continuityCamera || plugInBundleID == continuityCapturePlugInBundleID
    }

    /// Matches Apple Silicon H-series built-in ISP camera daemon bundle IDs
    /// (`com.apple.appleh<digits>camerad`, e.g. `com.apple.appleh13camerad`, `com.apple.appleh16camerad`,
    /// or future generations) using strict non-zero-prefixed ASCII digits so candidate path lookup has
    /// zero traversal surface. Intel built-in cameras are covered separately by `AppleCamera` DAL and
    /// the Intel-only `'bltn'` UVC/VDC rule.
    static func isAppleSiliconBuiltInCameraDaemonBundleID(_ bundleID: String) -> Bool {
        let prefix = "com.apple.appleh"
        let suffix = "camerad"
        guard bundleID.hasPrefix(prefix),
              bundleID.hasSuffix(suffix),
              bundleID.count > prefix.count + suffix.count else {
            return false
        }
        let digits = bundleID.dropFirst(prefix.count).dropLast(suffix.count)
        guard (1...3).contains(digits.count),
              let first = digits.first,
              first != "0" else {
            return false
        }
        return digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    private static func builtInPlugInCandidateURLs(for bundleID: String) -> [URL]? {
        if let known = approvedBuiltInPlugInPathsByBundleID[bundleID] {
            return known
        }
        guard isAppleSiliconBuiltInCameraDaemonBundleID(bundleID) else {
            return nil
        }
        let daemonName = String(bundleID.dropFirst("com.apple.".count))
        return [
            URL(fileURLWithPath: "/usr/sbin/\(daemonName)"),
            URL(fileURLWithPath: "/usr/libexec/\(daemonName)"),
        ]
    }

    private static func makeDeviceIdentity(
        for device: AVCaptureDevice,
        source: CameraSourceKind,
        manufacturer: String?
    ) -> CameraDeviceIdentity {
        CameraDeviceIdentity(
            uniqueID: device.uniqueID,
            localizedName: device.localizedName,
            manufacturer: manufacturer,
            modelID: device.modelID,
            source: source
        )
    }

    static func cmioPlugInBundleID(for uniqueID: String) -> String? {
        CMIODeviceCatalog.current().plugInBundleID(for: uniqueID)
    }

    static func isVirtualCamera(_ device: AVCaptureDevice) -> Bool {
        isVirtualCamera(
            transportType: device.transportType,
            deviceType: device.deviceType,
            plugInBundleID: cmioPlugInBundleID(for: device.uniqueID),
            modelID: device.modelID,
            localizedName: device.localizedName
        )
    }

    static func isVirtualCamera(
        transportType: Int32,
        deviceType: AVCaptureDevice.DeviceType,
        plugInBundleID: String?,
        modelID: String,
        localizedName: String
    ) -> Bool {
        if transportType == virtualTransportType || deviceType == .continuityCamera {
            return true
        }
        if let plugInBundleID {
            if !plugInBundleID.hasPrefix("com.apple.") || disallowedPlugInBundleIDs.contains(plugInBundleID) {
                return true
            }
        }
        return hasVirtualName(modelID: modelID, localizedName: localizedName)
    }

    private static func hasVirtualName(modelID: String, localizedName: String) -> Bool {
        let model = modelID.lowercased()
        let name = localizedName.lowercased()
        return model.contains("virtual") || name.contains("virtual camera")
    }

    private static func isUsableBuiltInCamera(
        _ device: AVCaptureDevice,
        catalog: CMIODeviceCatalog
    ) -> Bool {
        // Short-circuit cheap in-memory device checks before querying CMIO or verifying code signatures.
        guard device.isConnected,
              !device.isSuspended,
              device.deviceType == .builtInWideAngleCamera,
              !disallowedNonPhysicalTransportTypes.contains(device.transportType) else {
            return false
        }
        return isUsableBuiltInCamera(device, plugInBundleID: catalog.plugInBundleID(for: device.uniqueID))
    }

    private static func isUsableBuiltInCamera(
        _ device: AVCaptureDevice,
        plugInBundleID: String?
    ) -> Bool {
        guard device.isConnected,
              !device.isSuspended,
              device.deviceType == .builtInWideAngleCamera,
              !disallowedNonPhysicalTransportTypes.contains(device.transportType),
              let plugInBundleID else {
            return false
        }
        let hasValidSignature = hasValidBuiltInPlugInSignature(bundleID: plugInBundleID)
            || (HostPlatform.current.isIntelHardware
                && intelBuiltInUVCPlugInBundleIDs.contains(plugInBundleID)
                && hasValidExternalPlugInSignature(bundleID: plugInBundleID))
        return isUsableBuiltInCamera(
            deviceType: device.deviceType,
            isConnected: device.isConnected,
            isSuspended: device.isSuspended,
            transportType: device.transportType,
            plugInBundleID: plugInBundleID,
            hasValidPluginSignature: hasValidSignature,
            modelID: device.modelID,
            localizedName: device.localizedName
        )
    }

    static func isUsableBuiltInCamera(
        deviceType: AVCaptureDevice.DeviceType,
        isConnected: Bool,
        isSuspended: Bool,
        transportType: Int32,
        plugInBundleID: String?,
        hasValidPluginSignature: Bool,
        modelID: String,
        localizedName: String,
        isIntelHost: Bool = HostPlatform.current.isIntelHardware
    ) -> Bool {
        guard isConnected,
              !isSuspended,
              deviceType == .builtInWideAngleCamera,
              !disallowedNonPhysicalTransportTypes.contains(transportType),
              !isVirtualCamera(
                transportType: transportType,
                deviceType: deviceType,
                plugInBundleID: plugInBundleID,
                modelID: modelID,
                localizedName: localizedName
              ),
              let plugInBundleID else {
            return false
        }
        if isAllowedBuiltInPlugIn(
            bundleID: plugInBundleID,
            hasValidAppleSignature: hasValidPluginSignature
        ) {
            return true
        }
        return isIntelHost
            && transportType == builtInTransportType
            && intelBuiltInUVCPlugInBundleIDs.contains(plugInBundleID)
            && hasValidPluginSignature
            && !isKnownAppleDisplayUSBModelID(modelID)
    }

    static func isKnownAppleDisplayUSBModelID(_ modelID: String) -> Bool {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "UVC Camera VendorID_1452 ProductID_",
            "USB Camera VID:1452 PID:",
        ]
        for prefix in prefixes where trimmed.hasPrefix(prefix) {
            let suffix = trimmed.dropFirst(prefix.count)
            let digits = suffix.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty,
                  digits.count <= 5,
                  let pid = Int(digits) else {
                return false
            }
            let remainder = suffix.dropFirst(digits.count)
            guard remainder.isEmpty || remainder.first?.isWhitespace == true else {
                return false
            }
            return knownAppleDisplayUSBProductIDs.contains(pid)
        }
        return false
    }

    static func isAppleFirstPartyDisplayIdentity(manufacturer: String?, modelID: String) -> Bool {
        if let normalized = ExternalCameraMatchIdentity.normalizedManufacturer(manufacturer) {
            if appleFirstPartyManufacturers.contains(normalized) {
                return true
            }
            // `UVCExtensionDevice` falls back `_manufacturerName` to `"Unknown"` if reading `"USB Vendor Name"`
            // times out during a busy Thunderbolt wake, while numeric VID/PID in `modelID` is always populated.
            if normalized.caseInsensitiveCompare("Unknown") == .orderedSame {
                return isKnownAppleDisplayUSBModelID(modelID)
            }
            return false
        }
        return isKnownAppleDisplayUSBModelID(modelID)
    }

    /// Apple first-party external display cameras (e.g. Apple Studio Display, Thunderbolt Display)
    /// remain exempt from extra consent/re-enrollment while still enforcing Apple-signed plug-in
    /// and non-virtual checks.
    ///
    /// On macOS, `AVCaptureDALDevice.deviceType` returns `.builtInWideAngleCamera` (not `.external`)
    /// for any USB/PCI camera whose manufacturer starts with `"Apple"`. Requiring an allowlisted
    /// external/display CMIO plug-in when `deviceType == .builtInWideAngleCamera` keeps true built-in
    /// Mac ISP cameras strictly disjoint (`.builtIn`) from Apple external displays (`.appleDisplay`).
    private static func isUsableAppleDisplayCamera(
        _ device: AVCaptureDevice,
        metadata: CMIODeviceMetadata
    ) -> Bool {
        guard device.isConnected,
              !device.isSuspended,
              (device.deviceType == .external || device.deviceType == .builtInWideAngleCamera),
              isAppleFirstPartyDisplayIdentity(manufacturer: metadata.manufacturer, modelID: device.modelID),
              !disallowedNonPhysicalTransportTypes.contains(device.transportType),
              let plugInBundleID = metadata.plugInBundleID,
              !disallowedPlugInBundleIDs.contains(plugInBundleID) else {
            return false
        }
        let hasValidSignature: Bool
        if device.deviceType == .builtInWideAngleCamera {
            hasValidSignature = hasValidExternalPlugInSignature(bundleID: plugInBundleID)
        } else {
            hasValidSignature = hasValidExternalPlugInSignature(bundleID: plugInBundleID)
                || hasValidBuiltInPlugInSignature(bundleID: plugInBundleID)
        }
        return isUsableAppleDisplayCamera(
            deviceType: device.deviceType,
            isConnected: device.isConnected,
            isSuspended: device.isSuspended,
            transportType: device.transportType,
            plugInBundleID: plugInBundleID,
            hasValidPluginSignature: hasValidSignature,
            manufacturer: metadata.manufacturer,
            modelID: device.modelID,
            localizedName: device.localizedName
        )
    }

    static func isUsableAppleDisplayCamera(
        deviceType: AVCaptureDevice.DeviceType,
        isConnected: Bool,
        isSuspended: Bool,
        transportType: Int32,
        plugInBundleID: String?,
        hasValidPluginSignature: Bool,
        manufacturer: String?,
        modelID: String,
        localizedName: String
    ) -> Bool {
        guard isConnected,
              !isSuspended,
              (deviceType == .external || deviceType == .builtInWideAngleCamera),
              isAppleFirstPartyDisplayIdentity(manufacturer: manufacturer, modelID: modelID),
              !disallowedNonPhysicalTransportTypes.contains(transportType),
              !hasVirtualName(modelID: modelID, localizedName: localizedName),
              let plugInBundleID,
              !disallowedPlugInBundleIDs.contains(plugInBundleID) else {
            return false
        }
        if deviceType == .builtInWideAngleCamera {
            return isAllowedExternalPlugIn(bundleID: plugInBundleID, hasValidAppleSignature: hasValidPluginSignature)
        }
        return isAllowedBuiltInPlugIn(bundleID: plugInBundleID, hasValidAppleSignature: hasValidPluginSignature)
            || isAllowedExternalPlugIn(bundleID: plugInBundleID, hasValidAppleSignature: hasValidPluginSignature)
    }

    /// External cameras require an Apple-signed physical UVC/display CMIO plug-in and physical transport.
    static func isUsableExternalCamera(_ device: AVCaptureDevice) -> Bool {
        guard device.isConnected,
              !device.isSuspended,
              (device.deviceType == .external || device.deviceType == .builtInWideAngleCamera),
              physicalExternalTransportTypes.contains(device.transportType) else {
            return false
        }
        let meta = CMIODeviceCatalog.current().metadata(for: device)
        return isUsableExternalCamera(device, metadata: meta)
    }

    private static func isUsableExternalCamera(
        _ device: AVCaptureDevice,
        metadata: CMIODeviceMetadata
    ) -> Bool {
        guard device.isConnected,
              !device.isSuspended,
              (device.deviceType == .external || device.deviceType == .builtInWideAngleCamera),
              physicalExternalTransportTypes.contains(device.transportType),
              let plugInBundleID = metadata.plugInBundleID else {
            return false
        }
        return isUsableExternalCamera(
            deviceType: device.deviceType,
            isConnected: device.isConnected,
            isSuspended: device.isSuspended,
            transportType: device.transportType,
            plugInBundleID: plugInBundleID,
            hasValidPluginSignature: hasValidExternalPlugInSignature(bundleID: plugInBundleID),
            modelID: device.modelID,
            localizedName: device.localizedName
        )
    }

    static func isUsableExternalCamera(
        deviceType: AVCaptureDevice.DeviceType,
        isConnected: Bool,
        isSuspended: Bool,
        transportType: Int32,
        plugInBundleID: String?,
        hasValidPluginSignature: Bool,
        modelID: String,
        localizedName: String
    ) -> Bool {
        guard isConnected,
              !isSuspended,
              (deviceType == .external || deviceType == .builtInWideAngleCamera),
              let plugInBundleID,
              isAllowedExternalPlugIn(
                bundleID: plugInBundleID,
                hasValidAppleSignature: hasValidPluginSignature
              ),
              physicalExternalTransportTypes.contains(transportType),
              transportType != virtualTransportType,
              !hasVirtualName(modelID: modelID, localizedName: localizedName) else {
            return false
        }
        return true
    }

    static func isAllowedBuiltInPlugIn(bundleID: String, hasValidAppleSignature: Bool) -> Bool {
        guard hasValidAppleSignature,
              !disallowedPlugInBundleIDs.contains(bundleID) else {
            return false
        }
        return approvedBuiltInPlugInPathsByBundleID[bundleID] != nil
            || isAppleSiliconBuiltInCameraDaemonBundleID(bundleID)
    }

    static func isAllowedExternalPlugIn(bundleID: String, hasValidAppleSignature: Bool) -> Bool {
        hasValidAppleSignature && approvedExternalPlugInBundleIDs.contains(bundleID)
    }

    static func hasValidBuiltInPlugInSignature(bundleID: String?) -> Bool {
        guard let bundleID,
              !disallowedPlugInBundleIDs.contains(bundleID),
              let candidateURLs = builtInPlugInCandidateURLs(for: bundleID) else {
            return false
        }
        let isKnownStaticKey = (approvedBuiltInPlugInPathsByBundleID[bundleID] != nil)
        return checkCachedApplePlugInSignature(
            cacheKey: "builtin:\(bundleID)",
            bundleID: bundleID,
            candidateURLs: candidateURLs,
            cacheNegativeResult: isKnownStaticKey
        )
    }

    static func hasValidExternalPlugInSignature(bundleID: String?) -> Bool {
        guard let bundleID,
              let candidateURLs = approvedExternalPlugInPathsByBundleID[bundleID] else {
            return false
        }
        return checkCachedApplePlugInSignature(
            cacheKey: "external:\(bundleID)",
            bundleID: bundleID,
            candidateURLs: candidateURLs,
            cacheNegativeResult: true
        )
    }

    private static func checkCachedApplePlugInSignature(
        cacheKey: String,
        bundleID: String,
        candidateURLs: [URL],
        cacheNegativeResult: Bool
    ) -> Bool {
        if let cached = plugInSignatureValidityCache.withLock({ $0[cacheKey] }) {
            return cached
        }
        let isValid = verifyApplePlugInSignatureUncached(bundleID: bundleID, candidateURLs: candidateURLs)
        if isValid || cacheNegativeResult {
            plugInSignatureValidityCache.withLock { cache in
                if cache[cacheKey] != nil || cache.count < maxPlugInSignatureCacheEntries {
                    cache[cacheKey] = isValid
                }
            }
        }
        return isValid
    }

    private static func isSafeSigningIdentifier(_ bundleID: String) -> Bool {
        guard !bundleID.isEmpty, bundleID.count <= 128 else { return false }
        return bundleID.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) // 0-9
                || (scalar.value >= 0x41 && scalar.value <= 0x5A) // A-Z
                || (scalar.value >= 0x61 && scalar.value <= 0x7A) // a-z
                || scalar == "."
                || scalar == "-"
        }
    }

    private static func verifyApplePlugInSignatureUncached(bundleID: String, candidateURLs: [URL]) -> Bool {
        guard isSafeSigningIdentifier(bundleID) else { return false }
        var requirement: SecRequirement?
        let requirementText = "anchor apple and identifier \"\(bundleID)\"" as CFString
        guard SecRequirementCreateWithString(requirementText, [], &requirement) == errSecSuccess,
              let requirement else {
            return false
        }
        let fm = FileManager.default
        for plugInURL in candidateURLs {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: plugInURL.path, isDirectory: &isDirectory) else {
                continue
            }
            // Directory bundles (`.plugin`, `.systemextension`) must also declare matching CFBundleIdentifier;
            // standalone Apple system executables (`/usr/sbin/appleh13camerad`, `/usr/libexec/cameracaptured`)
            // carry an embedded Info.plist verified directly by `SecStaticCodeCheckValidity`.
            if isDirectory.boolValue {
                guard Bundle(url: plugInURL)?.bundleIdentifier == bundleID else { continue }
            }
            var staticCode: SecStaticCode?
            guard SecStaticCodeCreateWithPath(plugInURL as CFURL, [], &staticCode) == errSecSuccess,
                  let staticCode else {
                continue
            }
            if SecStaticCodeCheckValidity(staticCode, [], requirement) == errSecSuccess {
                return true
            }
        }
        return false
    }

    /// Re-verifies a previously chosen camera right before opening its `AVCaptureDeviceInput`
    /// using a single CMIO catalog snapshot.
    static func revalidateSelectedDevice(
        _ device: AVCaptureDevice,
        expectedSource: CameraSourceKind,
        expectedExternalIdentity: ExternalCameraMatchIdentity?
    ) -> Bool {
        let catalog = CMIODeviceCatalog.current()
        switch expectedSource {
        case .builtIn:
            return isUsableBuiltInCamera(device, catalog: catalog)
        case .appleDisplay:
            return isUsableAppleDisplayCamera(device, metadata: catalog.metadata(for: device))
        case .external:
            guard let expectedExternalIdentity else { return false }
            let meta = catalog.metadata(for: device)
            return isUsableExternalCamera(device, metadata: meta)
                && expectedExternalIdentity.matches(
                    uniqueID: device.uniqueID,
                    modelID: device.modelID,
                    manufacturer: meta.manufacturer
                )
        }
    }

    private static func selectBuiltInCamera(using catalog: CMIODeviceCatalog) -> AVCaptureDevice? {
        if let builtIn = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .unspecified),
           isUsableBuiltInCamera(builtIn, catalog: catalog) {
            return builtIn
        }
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera],
            mediaType: .video,
            position: .unspecified
        )
        return discovery.devices.first { isUsableBuiltInCamera($0, catalog: catalog) }
    }

    nonisolated struct EvaluatedCameraDescriptor<Payload: Sendable>: Sendable {
        let payload: Payload
        let uniqueID: String
        let deviceType: AVCaptureDevice.DeviceType
        let isConnected: Bool
        let isSuspended: Bool
        let transportType: Int32
        let plugInBundleID: String?
        let hasValidBuiltInPlugInSignature: Bool
        let hasValidExternalPlugInSignature: Bool
        let manufacturer: String?
        let modelID: String
        let localizedName: String
    }

    /// Pure candidate partitioning mirroring live discovery priority:
    /// 1) Built-in Mac ISP camera (preferring `preferredDefaultUniqueID` when usable),
    /// 2) Apple first-party external display camera (preferring `preferredDefaultUniqueID` when usable),
    /// 3) Eligible physical third-party external cameras.
    static func partitionCandidates<Payload: Sendable>(
        _ descriptors: [EvaluatedCameraDescriptor<Payload>],
        preferredDefaultUniqueID: String? = nil
    ) -> (builtIn: Payload?, appleDisplay: Payload?, externals: [Payload]) {
        var preferredBuiltIn: Payload?
        var firstBuiltIn: Payload?
        var preferredAppleDisplay: Payload?
        var firstAppleDisplay: Payload?
        var externals: [Payload] = []

        for d in descriptors {
            if isUsableBuiltInCamera(
                deviceType: d.deviceType,
                isConnected: d.isConnected,
                isSuspended: d.isSuspended,
                transportType: d.transportType,
                plugInBundleID: d.plugInBundleID,
                hasValidPluginSignature: d.hasValidBuiltInPlugInSignature,
                modelID: d.modelID,
                localizedName: d.localizedName
            ) {
                if preferredDefaultUniqueID == d.uniqueID {
                    preferredBuiltIn = d.payload
                }
                if firstBuiltIn == nil {
                    firstBuiltIn = d.payload
                }
            } else if isUsableAppleDisplayCamera(
                deviceType: d.deviceType,
                isConnected: d.isConnected,
                isSuspended: d.isSuspended,
                transportType: d.transportType,
                plugInBundleID: d.plugInBundleID,
                hasValidPluginSignature: d.deviceType == .builtInWideAngleCamera
                    ? d.hasValidExternalPlugInSignature
                    : (d.hasValidExternalPlugInSignature || d.hasValidBuiltInPlugInSignature),
                manufacturer: d.manufacturer,
                modelID: d.modelID,
                localizedName: d.localizedName
            ) {
                if preferredDefaultUniqueID == d.uniqueID {
                    preferredAppleDisplay = d.payload
                }
                if firstAppleDisplay == nil {
                    firstAppleDisplay = d.payload
                }
            } else if isUsableExternalCamera(
                deviceType: d.deviceType,
                isConnected: d.isConnected,
                isSuspended: d.isSuspended,
                transportType: d.transportType,
                plugInBundleID: d.plugInBundleID,
                hasValidPluginSignature: d.hasValidExternalPlugInSignature,
                modelID: d.modelID,
                localizedName: d.localizedName
            ) {
                externals.append(d.payload)
            }
        }

        return (
            builtIn: preferredBuiltIn ?? firstBuiltIn,
            appleDisplay: preferredAppleDisplay ?? firstAppleDisplay,
            externals: externals
        )
    }

    /// Single-pass discovery of Apple display and eligible third-party external cameras using one
    /// `AVCaptureDevice.DiscoverySession` and one `CMIODeviceCatalog` snapshot.
    private static func discoverExternalCandidates(
        using catalog: CMIODeviceCatalog
    ) -> (appleDisplay: CameraDeviceSelection?, externals: [CameraDeviceSelection]) {
        let preferredDefaultID = AVCaptureDevice.default(
            .builtInWideAngleCamera,
            for: .video,
            position: .unspecified
        )?.uniqueID
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: externalCandidateDiscoveryDeviceTypes,
            mediaType: .video,
            position: .unspecified
        )
        var preferredAppleDisplay: CameraDeviceSelection?
        var firstAppleDisplay: CameraDeviceSelection?
        var externals: [CameraDeviceSelection] = []
        for device in discovery.devices {
            let meta = catalog.metadata(for: device)
            if isUsableBuiltInCamera(device, plugInBundleID: meta.plugInBundleID) {
                continue
            }
            if isUsableAppleDisplayCamera(device, metadata: meta) {
                let selection = CameraDeviceSelection(
                    device: device,
                    identity: makeDeviceIdentity(for: device, source: .appleDisplay, manufacturer: meta.manufacturer)
                )
                if preferredDefaultID == device.uniqueID {
                    preferredAppleDisplay = selection
                }
                if firstAppleDisplay == nil {
                    firstAppleDisplay = selection
                }
            } else if isUsableExternalCamera(device, metadata: meta) {
                externals.append(
                    CameraDeviceSelection(
                        device: device,
                        identity: makeDeviceIdentity(for: device, source: .external, manufacturer: meta.manufacturer)
                    )
                )
            }
        }
        return (preferredAppleDisplay ?? firstAppleDisplay, externals)
    }

    /// Runs strictly off `@MainActor` (on `sessionQueue`): discovers enrollment camera candidates
    /// using a single CMIO snapshot and at most one external `DiscoverySession`.
    static func discoverEnrollmentCandidates(
        preferredExternalApproval: ExternalCameraMatchIdentity?
    ) -> EnrollmentCameraCandidates<CameraDeviceSelection> {
        let catalog = CMIODeviceCatalog.current()
        if let builtIn = selectBuiltInCamera(using: catalog) {
            return EnrollmentCameraCandidates(
                builtIn: CameraDeviceSelection(
                    device: builtIn,
                    identity: makeDeviceIdentity(
                        for: builtIn,
                        source: .builtIn,
                        manufacturer: catalog.resolvedManufacturer(for: builtIn)
                    )
                ),
                appleDisplay: nil,
                external: nil
            )
        }
        let (appleDisplay, externals) = discoverExternalCandidates(using: catalog)
        if let appleDisplay {
            return EnrollmentCameraCandidates(
                builtIn: nil,
                appleDisplay: appleDisplay,
                external: nil
            )
        }
        let selectedExternal: CameraDeviceSelection?
        if let preferredExternalApproval,
           let preferred = externals.first(where: { preferredExternalApproval.matches($0.identity.matchIdentity) }) {
            selectedExternal = preferred
        } else {
            selectedExternal = externals.first
        }
        return EnrollmentCameraCandidates(
            builtIn: nil,
            appleDisplay: nil,
            external: selectedExternal
        )
    }

    enum SelectionPlan: Equatable, Sendable {
        case builtIn
        case appleDisplay
        case approvedExternal(String)
        case confirmationRequired(String)
        case unavailable
    }

    static func selectionPlan(
        builtInUniqueID: String?,
        externalUniqueID: String?,
        approvedExternalUniqueID: String?,
        allowsConfirmation: Bool
    ) -> SelectionPlan {
        selectionPlan(
            builtInUniqueID: builtInUniqueID,
            appleDisplayUniqueID: nil,
            externalCandidate: externalUniqueID.map {
                ExternalCameraMatchIdentity(uniqueID: $0, modelID: "", manufacturer: nil)
            },
            approvedExternalCamera: approvedExternalUniqueID.map {
                ExternalCameraMatchIdentity(uniqueID: $0, modelID: "", manufacturer: nil)
            },
            allowsConfirmation: allowsConfirmation
        )
    }

    static func selectionPlan(
        builtInUniqueID: String?,
        appleDisplayUniqueID: String? = nil,
        externalCandidate: ExternalCameraMatchIdentity?,
        approvedExternalCamera: ExternalCameraMatchIdentity?,
        allowsConfirmation: Bool
    ) -> SelectionPlan {
        if builtInUniqueID != nil {
            return .builtIn
        }
        if appleDisplayUniqueID != nil {
            return .appleDisplay
        }
        guard let externalCandidate else {
            return .unavailable
        }
        if let approvedExternalCamera, approvedExternalCamera.matches(externalCandidate) {
            return .approvedExternal(externalCandidate.uniqueID)
        }
        return allowsConfirmation ? .confirmationRequired(externalCandidate.uniqueID) : .unavailable
    }

    static func selectedExternalUniqueID(
        for plan: SelectionPlan,
        userConfirmed: Bool
    ) -> String? {
        switch plan {
        case .approvedExternal(let uniqueID):
            return uniqueID
        case .confirmationRequired(let uniqueID):
            return userConfirmed ? uniqueID : nil
        case .builtIn, .appleDisplay, .unavailable:
            return nil
        }
    }

    /// Lock-screen capture never prompts: built-in Mac camera is preferred, followed by Apple first-party
    /// external display cameras (exempt from approval), and finally an external camera matching the stored
    /// Keychain approval record (`uniqueID`, `modelID`, and `manufacturer`).
    /// Returns both the `AVCaptureDevice` and its pre-resolved `CameraDeviceIdentity` from a single CMIO pass.
    static func selectLockScreenCameraSelection(
        approvedExternalCamera: ExternalCameraMatchIdentity? = nil
    ) -> CameraDeviceSelection? {
        let catalog = CMIODeviceCatalog.current()
        if let builtIn = selectBuiltInCamera(using: catalog) {
            return CameraDeviceSelection(
                device: builtIn,
                identity: makeDeviceIdentity(
                    for: builtIn,
                    source: .builtIn,
                    manufacturer: catalog.resolvedManufacturer(for: builtIn)
                )
            )
        }
        let (appleDisplay, externals) = discoverExternalCandidates(using: catalog)
        if let appleDisplay {
            return appleDisplay
        }
        guard let approvedExternalCamera else {
            return nil
        }
        return externals.first { selection in
            let candidate = selection.identity.matchIdentity
            guard case .approvedExternal(let approvedID) = selectionPlan(
                builtInUniqueID: nil,
                appleDisplayUniqueID: nil,
                externalCandidate: candidate,
                approvedExternalCamera: approvedExternalCamera,
                allowsConfirmation: false
            ) else {
                return false
            }
            return candidate.uniqueID == approvedID
        }
    }

    /// Single-pass non-secret camera diagnostic metadata for `RecognizeMeDiagnosticExporter`
    /// (zero Keychain reads; one `CMIODeviceCatalog` snapshot across all discovered devices).
    nonisolated struct DiagnosticCameraRecord: @unchecked Sendable {
        let device: AVCaptureDevice
        let plugInBundleID: String?
        let manufacturer: String?
        let isVirtual: Bool
        let isUsableAppleCamera: Bool
        let isUsableExternalCamera: Bool
        let isSelectedDefault: Bool
    }

    static func collectDiagnosticCameraRecords() -> [DiagnosticCameraRecord] {
        let catalog = CMIODeviceCatalog.current()
        let preferredBuiltInID = AVCaptureDevice.default(
            .builtInWideAngleCamera,
            for: .video,
            position: .unspecified
        )?.uniqueID

        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera, .deskViewCamera],
            mediaType: .video,
            position: .unspecified
        )

        var preferredBuiltInUsableID: String?
        var firstBuiltInUsableID: String?
        var preferredAppleDisplayUsableID: String?
        var firstAppleDisplayUsableID: String?

        let evaluated: [(
            device: AVCaptureDevice,
            plugInBundleID: String?,
            manufacturer: String?,
            isVirtual: Bool,
            isAppleUsable: Bool,
            isExternalUsable: Bool
        )] = discovery.devices.map { device in
            let meta = catalog.metadata(for: device)
            let isVirtual = isVirtualCamera(
                transportType: device.transportType,
                deviceType: device.deviceType,
                plugInBundleID: meta.plugInBundleID,
                modelID: device.modelID,
                localizedName: device.localizedName
            )
            let isBuiltInUsable = isUsableBuiltInCamera(device, plugInBundleID: meta.plugInBundleID)
            let isAppleDisplayUsable = !isBuiltInUsable && isUsableAppleDisplayCamera(device, metadata: meta)
            let isAppleUsable = isBuiltInUsable || isAppleDisplayUsable
            let isExternalUsable = !isAppleUsable && isUsableExternalCamera(device, metadata: meta)

            if isBuiltInUsable {
                if preferredBuiltInID == device.uniqueID {
                    preferredBuiltInUsableID = device.uniqueID
                }
                if firstBuiltInUsableID == nil {
                    firstBuiltInUsableID = device.uniqueID
                }
            } else if isAppleDisplayUsable {
                if preferredBuiltInID == device.uniqueID {
                    preferredAppleDisplayUsableID = device.uniqueID
                }
                if firstAppleDisplayUsableID == nil {
                    firstAppleDisplayUsableID = device.uniqueID
                }
            }

            return (
                device: device,
                plugInBundleID: meta.plugInBundleID,
                manufacturer: meta.manufacturer,
                isVirtual: isVirtual,
                isAppleUsable: isAppleUsable,
                isExternalUsable: isExternalUsable
            )
        }

        let defaultSelectedID = preferredBuiltInUsableID
            ?? firstBuiltInUsableID
            ?? preferredAppleDisplayUsableID
            ?? firstAppleDisplayUsableID

        return evaluated.map { item in
            DiagnosticCameraRecord(
                device: item.device,
                plugInBundleID: item.plugInBundleID,
                manufacturer: item.manufacturer,
                isVirtual: item.isVirtual,
                isUsableAppleCamera: item.isAppleUsable,
                isUsableExternalCamera: item.isExternalUsable,
                isSelectedDefault: (defaultSelectedID != nil && item.device.uniqueID == defaultSelectedID)
            )
        }
    }

}

nonisolated struct EnrollmentCameraCandidates<Candidate: Sendable>: Sendable {
    let builtIn: Candidate?
    let appleDisplay: Candidate?
    let external: Candidate?

    init(
        builtIn: Candidate?,
        appleDisplay: Candidate? = nil,
        external: Candidate?
    ) {
        self.builtIn = builtIn
        self.appleDisplay = appleDisplay
        self.external = external
    }
}

nonisolated enum EnrollmentCameraSelection<Candidate: Sendable>: Sendable {
    case builtIn(Candidate)
    case appleDisplay(Candidate)
    case external(Candidate, uniqueID: String)
    case cancelled
    case noCamera
    case unavailable
}

/// Shared enrollment camera-selection flow used by the capture engine and its verification tests.
nonisolated enum EnrollmentCameraSelectionFlow {
    static func resolve<Candidate: Sendable>(
        candidates: EnrollmentCameraCandidates<Candidate>,
        approvedExternalUniqueID: String?,
        uniqueID: @Sendable (Candidate) -> String,
        confirmExternal: (@MainActor @Sendable (Candidate) async -> Bool)?,
        revalidate: @Sendable (String) async -> EnrollmentCameraCandidates<Candidate>
    ) async -> EnrollmentCameraSelection<Candidate> {
        await resolve(
            candidates: candidates,
            approvedExternalCamera: approvedExternalUniqueID.map {
                ExternalCameraMatchIdentity(uniqueID: $0, modelID: "", manufacturer: nil)
            },
            matchIdentity: {
                ExternalCameraMatchIdentity(uniqueID: uniqueID($0), modelID: "", manufacturer: nil)
            },
            confirmExternal: confirmExternal,
            revalidate: { await revalidate($0.uniqueID) }
        )
    }

    static func resolve<Candidate: Sendable>(
        candidates: EnrollmentCameraCandidates<Candidate>,
        approvedExternalCamera: ExternalCameraMatchIdentity?,
        matchIdentity: @Sendable (Candidate) -> ExternalCameraMatchIdentity,
        confirmExternal: (@MainActor @Sendable (Candidate) async -> Bool)?,
        revalidate: @Sendable (ExternalCameraMatchIdentity) async -> EnrollmentCameraCandidates<Candidate>
    ) async -> EnrollmentCameraSelection<Candidate> {
        if let builtIn = candidates.builtIn {
            return .builtIn(builtIn)
        }
        if let appleDisplay = candidates.appleDisplay {
            return .appleDisplay(appleDisplay)
        }
        guard let external = candidates.external else {
            return .noCamera
        }

        let candidateIdentity = matchIdentity(external)
        let plan = CameraDeviceSelector.selectionPlan(
            builtInUniqueID: nil,
            appleDisplayUniqueID: nil,
            externalCandidate: candidateIdentity,
            approvedExternalCamera: approvedExternalCamera,
            allowsConfirmation: confirmExternal != nil
        )
        switch plan {
        case .builtIn, .appleDisplay:
            return .unavailable
        case .approvedExternal(let approvedUniqueID):
            return .external(external, uniqueID: approvedUniqueID)
        case .confirmationRequired:
            guard let confirmExternal, await confirmExternal(external) else {
                return .cancelled
            }
            let currentCandidates = await revalidate(candidateIdentity)
            if let builtIn = currentCandidates.builtIn {
                return .builtIn(builtIn)
            }
            if let appleDisplay = currentCandidates.appleDisplay {
                return .appleDisplay(appleDisplay)
            }
            guard let currentExternal = currentCandidates.external,
                  candidateIdentity.matches(matchIdentity(currentExternal)) else {
                return .unavailable
            }
            return .external(currentExternal, uniqueID: candidateIdentity.uniqueID)
        case .unavailable:
            return .unavailable
        }
    }
}

// MARK: - 9-Direction Pose Bucket Enum

/// 9 pose bucket directions (`center` + 4 cardinals + 4 diagonals).
nonisolated enum FacePoseDirection: Int, CaseIterable, Codable, Hashable, Identifiable, Sendable {
    case center = 0
    case north = 1
    case northEast = 2
    case east = 3
    case southEast = 4
    case south = 5
    case southWest = 6
    case west = 7
    case northWest = 8

    var id: Int { rawValue }

    /// Required buckets for standard enrollment (`center` + 4 cardinals = 5 buckets x 5 crops = 25 required).
    var isRequired: Bool {
        switch self {
        case .center, .north, .east, .south, .west:
            return true
        case .northEast, .southEast, .southWest, .northWest:
            return false
        }
    }

    var isCardinal: Bool {
        switch self {
        case .north, .east, .south, .west:
            return true
        default:
            return false
        }
    }

    /// Maps the 4 cardinal buckets to the 4 fixed 90° UI ring segments.
    /// `center` and the 4 opportunistic diagonal buckets intentionally occupy NO ring position.
    var ringSegment: RingSegment? {
        switch self {
        case .north: return .top
        case .east: return .right
        case .south: return .bottom
        case .west: return .left
        case .center, .northEast, .southEast, .southWest, .northWest:
            return nil
        }
    }

    var shortLabel: String {
        switch self {
        case .center: return "C"
        case .north: return "N"
        case .northEast: return "NE"
        case .east: return "E"
        case .southEast: return "SE"
        case .south: return "S"
        case .southWest: return "SW"
        case .west: return "W"
        case .northWest: return "NW"
        }
    }

    static let requiredDirections: [FacePoseDirection] = [.center, .north, .east, .south, .west]
    static let cardinalDirections: [FacePoseDirection] = [.north, .east, .south, .west]
}

/// Two sequential bucket sets: Group A (`Center`) -> Group B (`Cardinals`).
nonisolated enum PoseBucketSetPhase: Equatable, Sendable {
    /// Set A: `center` required (`5` crops). Ring segments immediately on the first qualified face frame.
    case center
    /// Set B: `north`, `east`, `south`, `west` required (`5` crops each); diagonals opportunistic (`5` each).
    case cardinals
}

/// Closed angular bounds `(pitchRange, yawRange)` in degrees.
nonisolated struct PoseAngleBounds: Equatable, Sendable {
    let pitchRange: ClosedRange<Double>
    let yawRange: ClosedRange<Double>
}

// MARK: - FrameCheckConditions

nonisolated struct FrameCheckConditions: OptionSet, Sendable {
    let rawValue: UInt8

    static let eyeClosed = FrameCheckConditions(rawValue: 1 << 1)
    static let framingAndPose = FrameCheckConditions(rawValue: 1 << 2)
    static let occlusionAndEyewear = FrameCheckConditions(rawValue: 1 << 3)
    static let quality = FrameCheckConditions(rawValue: 1 << 4)
    static let lighting = FrameCheckConditions(rawValue: 1 << 5)

    static let all: FrameCheckConditions = [
        .eyeClosed,
        .framingAndPose,
        .occlusionAndEyewear,
        .quality,
        .lighting,
    ]
}

// MARK: - Engine Configuration

nonisolated struct FaceCaptureConfiguration: Sendable {
    /// Crops required per bucket (`5`). Required total = 25; all-9 cap = 45.
    var requiredCropsPerBucket: Int = 5

    /// Normalized ROI in the visible 1:1 square (`origin (0.15, 0.15)`, `size (0.70, 0.70)`).
    var rectOfInterest: CGRect = CGRect(x: 0.15, y: 0.15, width: 0.70, height: 0.70)

    /// Minimum Vision face detection confidence (`0.50`).
    var minDetectionConfidence: Double = 0.50

    /// Minimum face capture quality (`0.30`).
    var minCaptureQuality: Double = 0.30

    /// Continuous no-face duration before emitting `.noFaceDetected` (`1.0 s`).
    var noFaceTimeoutSeconds: TimeInterval = 1.0

    /// Cardinal poses timer (`60.0 s`) -> timeout recovery / fewer-angles path.
    var cardinalTimeoutSeconds: TimeInterval = 60.0

    /// Overall enrollment capture timeout (`120.0 s`).
    var overallTimeoutSeconds: TimeInterval = 120.0

    /// Pitch offset formula coefficients:
    /// `offset = pitchCorrelationMultiplier * (displayAngle - displayBaseAngle) + pitchOffset`.
    var pitchCorrelationMultiplier: Double = -0.1
    var pitchOffsetDegrees: Double = -5.0
    var displayBaseAngleDegrees: Double = 0.0

    /// Ambient lighting lux thresholds. When direct hardware ALS is active, these act directly
    /// on the ALS signal; under EXIF fallback, they are cross-checked with Y-plane luminance.
    var minEstimatedLux: Double = 14.0
    var maxEstimatedLux: Double = 200_000.0

    /// Active frame check gates.
    var frameCheckConditions: FrameCheckConditions = .all

    /// Enables read-only hardware ALS direct reading (`IOHIDEventSystem` -> SPU `0xFF00/0x04`).
    /// Overridable via `RECOGNIZEME_DISABLE_ALS=1` for deterministic EXIF-fallback verification.
    var enablesDirectALS: Bool = true

    /// ALS dark hysteresis thresholds:
    /// - Dark warning tier (`sceneTooDark`): enters when ALS `< 14.0 lx`, exits when `>= 24.0 lx`.
    /// - Severe dark tier: enters when ALS `< 10.0 lx`, exits when `>= 20.0 lx`.
    var alsDarkWarningEnterLux: Double = 14.0
    var alsDarkWarningExitLux: Double = 24.0
    var alsSevereDarkEnterLux: Double = 10.0
    var alsSevereDarkExitLux: Double = 20.0

    /// Default MacBook display tilt angle relative to vertical (`15°` ≈ standard `105°` lid angle).
    /// Produces `effectivePitchOffset = -0.1 * 15.0 - 5.0 = -6.5°`.
    var macDisplayAngleDegrees: Double = 15.0

    /// Feedback persistence debounce (`0.30 s`; cleared immediately on a qualified frame).
    var feedbackDebounceSeconds: TimeInterval = 0.30

    /// Distance proxy bounds (face bounding box span relative to visible 1:1 square crop):
    /// `< 0.20` -> `.faceTooFar`, `> 0.68` -> `.faceTooClose`.
    var minFaceSpanRatio: Double = 0.20
    var maxFaceSpanRatio: Double = 0.68

    /// Extreme pose envelope beyond outer bucket bounds (`±50°` yaw, `±40°` pitch + offset).
    var extremeYawLimitDegrees: Double = 50.0
    var extremePitchHalfSpanDegrees: Double = 40.0

    /// Y-plane luminance fallback thresholds (`0...255`) paired with exposure-metadata lux estimate.
    var darkLuminanceThreshold: Double = 26.0
    var darkLuminanceWithLowLuxCeiling: Double = 58.0
    var brightLuminanceThreshold: Double = 236.0
    var brightClippedPixelRatioThreshold: Double = 0.60

    /// Minimum eye aspect ratio (EAR) for frontal eye-closed detection via Vision landmarks.
    var minFrontalEyeAspectRatio: Double = 0.085

    /// Minimum interval between consecutive samples accepted into the same bucket.
    var minBucketSampleIntervalSeconds: TimeInterval = 0.08

    /// Face crop framing margin (`22%` around face box) and max pixel dimension (`256 px`).
    var cropContextMarginRatio: Double = 0.22
    var cropMaxPixelDimension: Int = 256

    /// Computed pitch offset applied strictly to bucket pitch bounds.
    var effectivePitchOffsetDegrees: Double {
        pitchCorrelationMultiplier * (macDisplayAngleDegrees - displayBaseAngleDegrees) + pitchOffsetDegrees
    }

    static var defaultMac: FaceCaptureConfiguration {
        var config = FaceCaptureConfiguration()
        #if DEBUG
        if let raw = ProcessInfo.processInfo.environment["RECOGNIZEME_TIMEOUT_SECONDS"],
           let parsed = TimeInterval(raw), parsed > 0 {
            config.cardinalTimeoutSeconds = parsed
        }
        if let raw = ProcessInfo.processInfo.environment["RECOGNIZEME_OVERALL_TIMEOUT_SECONDS"],
           let parsed = TimeInterval(raw), parsed > 0 {
            config.overallTimeoutSeconds = parsed
        }
        if let raw = ProcessInfo.processInfo.environment["RECOGNIZEME_DISPLAY_ANGLE"],
           let parsed = Double(raw) {
            config.macDisplayAngleDegrees = parsed
        }
        if ProcessInfo.processInfo.environment["RECOGNIZEME_DISABLE_ALS"] == "1" {
            config.enablesDirectALS = false
        }
        #endif
        return config
    }
}

// MARK: - Sample Artifacts & Downstream Pipeline Interface

/// Per-crop metadata attached to every qualified face crop passed to the embedding provider.
nonisolated struct FaceSampleMetadata: Codable, Equatable, Sendable {
    let direction: FacePoseDirection
    let bucketIndex: Int
    let capturedAt: Date
    let rawPitchDegrees: Double
    let effectivePitchOffsetDegrees: Double
    let yawDegrees: Double
    let rollDegrees: Double
    let detectionConfidence: Double
    let captureQuality: Double
    let normalizedBoundingBox: CGRect
    /// Active illuminance in lux supplied by `lightingSource` (true hardware ALS when `.alsDirect`, EXIF estimate when `.exifFallback`).
    let estimatedLux: Double?
    /// Explicit provenance of `estimatedLux` (`.alsDirect` vs `.exifFallback`).
    let lightingSource: LightingSignalSource
    /// Raw camera EXIF ISO 2720 estimate preserved alongside ALS for diagnostics and auditability.
    let exifEstimatedLux: Double?
    let exposureISO: Float?
    let exposureDurationSeconds: Double?
    let meanLuminance: Double

    init(
        direction: FacePoseDirection,
        bucketIndex: Int,
        capturedAt: Date,
        rawPitchDegrees: Double,
        effectivePitchOffsetDegrees: Double,
        yawDegrees: Double,
        rollDegrees: Double,
        detectionConfidence: Double,
        captureQuality: Double,
        normalizedBoundingBox: CGRect,
        estimatedLux: Double?,
        lightingSource: LightingSignalSource = .exifFallback,
        exifEstimatedLux: Double? = nil,
        exposureISO: Float?,
        exposureDurationSeconds: Double?,
        meanLuminance: Double
    ) {
        self.direction = direction
        self.bucketIndex = bucketIndex
        self.capturedAt = capturedAt
        self.rawPitchDegrees = rawPitchDegrees
        self.effectivePitchOffsetDegrees = effectivePitchOffsetDegrees
        self.yawDegrees = yawDegrees
        self.rollDegrees = rollDegrees
        self.detectionConfidence = detectionConfidence
        self.captureQuality = captureQuality
        self.normalizedBoundingBox = normalizedBoundingBox
        self.estimatedLux = estimatedLux
        self.lightingSource = lightingSource
        self.exifEstimatedLux = exifEstimatedLux
        self.exposureISO = exposureISO
        self.exposureDurationSeconds = exposureDurationSeconds
        self.meanLuminance = meanLuminance
    }

    private enum CodingKeys: String, CodingKey {
        case direction, bucketIndex, capturedAt, rawPitchDegrees, effectivePitchOffsetDegrees
        case yawDegrees, rollDegrees, detectionConfidence, captureQuality, normalizedBoundingBox
        case estimatedLux, lightingSource, exifEstimatedLux, exposureISO, exposureDurationSeconds, meanLuminance
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        direction = try c.decode(FacePoseDirection.self, forKey: .direction)
        bucketIndex = try c.decode(Int.self, forKey: .bucketIndex)
        capturedAt = try c.decode(Date.self, forKey: .capturedAt)
        rawPitchDegrees = try c.decode(Double.self, forKey: .rawPitchDegrees)
        effectivePitchOffsetDegrees = try c.decode(Double.self, forKey: .effectivePitchOffsetDegrees)
        yawDegrees = try c.decode(Double.self, forKey: .yawDegrees)
        rollDegrees = try c.decode(Double.self, forKey: .rollDegrees)
        detectionConfidence = try c.decode(Double.self, forKey: .detectionConfidence)
        captureQuality = try c.decode(Double.self, forKey: .captureQuality)
        normalizedBoundingBox = try c.decode(CGRect.self, forKey: .normalizedBoundingBox)
        estimatedLux = try c.decodeIfPresent(Double.self, forKey: .estimatedLux)
        lightingSource = try c.decodeIfPresent(LightingSignalSource.self, forKey: .lightingSource) ?? .exifFallback
        exifEstimatedLux = try c.decodeIfPresent(Double.self, forKey: .exifEstimatedLux)
        exposureISO = try c.decodeIfPresent(Float.self, forKey: .exposureISO)
        exposureDurationSeconds = try c.decodeIfPresent(Double.self, forKey: .exposureDurationSeconds)
        meanLuminance = try c.decode(Double.self, forKey: .meanLuminance)
    }
}

/// 5-point facial landmarks in top-left-origin pixel coordinates of the source image.
nonisolated struct FivePointFaceLandmarks: Equatable, Sendable {
    let leftEye: CGPoint
    let rightEye: CGPoint
    let noseTip: CGPoint
    let leftMouth: CGPoint
    let rightMouth: CGPoint

    var asArray: [CGPoint] {
        [leftEye, rightEye, noseTip, leftMouth, rightMouth]
    }
}

/// Qualified cropped face sample stored in a pose bucket for downstream embedding extraction.
nonisolated struct FaceCropSample: Identifiable, Sendable {
    let id: UUID
    let direction: FacePoseDirection
    let image: CGImage
    let metadata: FaceSampleMetadata
    let fivePoints: FivePointFaceLandmarks?

    init(
        id: UUID,
        direction: FacePoseDirection,
        image: CGImage,
        metadata: FaceSampleMetadata,
        fivePoints: FivePointFaceLandmarks? = nil
    ) {
        self.id = id
        self.direction = direction
        self.image = image
        self.metadata = metadata
        self.fivePoints = fivePoints
    }
}

/// Finalized sample bundle produced upon normal completion (25..45 samples) or forced fewer-angles completion.
/// Kept strictly in memory until `FaceEnrollmentSampleConsumer` produces the encrypted template.
nonisolated struct EnrollmentSampleBatch: Sendable {
    let enrollmentID: UUID
    let createdAt: Date
    let usedFewerAngles: Bool
    let configurationDisplayAngle: Double
    let effectivePitchOffsetDegrees: Double
    let samplesByDirection: [FacePoseDirection: [FaceCropSample]]

    var totalSampleCount: Int {
        samplesByDirection.values.reduce(0) { $0 + $1.count }
    }

    var requiredSampleCount: Int {
        FacePoseDirection.requiredDirections.reduce(0) { $0 + (samplesByDirection[$1]?.count ?? 0) }
    }

    var allSamplesOrdered: [FaceCropSample] {
        FacePoseDirection.allCases.flatMap { samplesByDirection[$0] ?? [] }
    }
}

/// Decoupled handoff protocol for any downstream recognition / embedding pipeline provider.
nonisolated protocol FaceEnrollmentSampleConsumer: AnyObject, Sendable {
    /// Consumes transient in-memory enrollment face crops to build and persist the encrypted
    /// biometric template (zero raw images touch disk). Return `true` on success.
    func consumeEnrollmentBatch(_ batch: EnrollmentSampleBatch) async -> Bool
}

// MARK: - Engine -> UI Events (Strict Event Boundary)

/// Diagnostic per-frame telemetry emitted alongside UI events (useful for logging & self-test reports).
nonisolated struct FaceCaptureFrameTelemetry: Sendable {
    let timestamp: TimeInterval
    let validFaceCount: Int
    let pitchDegrees: Double?
    let yawDegrees: Double?
    let effectivePitchOffset: Double
    let classifiedDirection: FacePoseDirection?
    let detectionConfidence: Double?
    let captureQuality: Double?
    let faceSpan: Double?
    /// Active illuminance in lux (`als_hid` when hardware ALS is active, `exif_fallback` otherwise).
    let estimatedLux: Double?
    /// Explicit provenance of `estimatedLux` (`.alsDirect` vs `.exifFallback`).
    let lightingSource: LightingSignalSource
    /// Raw camera EXIF ISO 2720 lux estimate (kept alongside ALS for side-by-side comparison).
    let exifEstimatedLux: Double?
    /// Non-nil when `lightingSource == .exifFallback`.
    let alsFallbackReason: ALSFallbackReason?
    let meanLuminance: Double
    let faceMeanLuminance: Double?
    let activeFeedback: CaptureFeedback?

    init(
        timestamp: TimeInterval,
        validFaceCount: Int,
        pitchDegrees: Double?,
        yawDegrees: Double?,
        effectivePitchOffset: Double,
        classifiedDirection: FacePoseDirection?,
        detectionConfidence: Double?,
        captureQuality: Double?,
        faceSpan: Double?,
        estimatedLux: Double?,
        lightingSource: LightingSignalSource = .exifFallback,
        exifEstimatedLux: Double? = nil,
        alsFallbackReason: ALSFallbackReason? = nil,
        meanLuminance: Double,
        faceMeanLuminance: Double? = nil,
        activeFeedback: CaptureFeedback?
    ) {
        self.timestamp = timestamp
        self.validFaceCount = validFaceCount
        self.pitchDegrees = pitchDegrees
        self.yawDegrees = yawDegrees
        self.effectivePitchOffset = effectivePitchOffset
        self.classifiedDirection = classifiedDirection
        self.detectionConfidence = detectionConfidence
        self.captureQuality = captureQuality
        self.faceSpan = faceSpan
        self.estimatedLux = estimatedLux
        self.lightingSource = lightingSource
        self.exifEstimatedLux = exifEstimatedLux
        self.alsFallbackReason = alsFallbackReason
        self.meanLuminance = meanLuminance
        self.faceMeanLuminance = faceMeanLuminance
        self.activeFeedback = activeFeedback
    }
}

/// Pure event stream emitted by `FaceCaptureEngine` to the UI coordinator.
nonisolated enum FaceCaptureEvent: @unchecked Sendable {
    /// Camera identity selected after policy checks and, for external devices, user consent.
    case cameraSelected(CameraDeviceIdentity)
    /// A camera was disconnected while external-camera consent was pending.
    case externalCameraDisconnected
    /// The user explicitly cancelled external-camera consent.
    case enrollmentCancelled
    /// Shared preview layer ready (same `AVCaptureSession` as frame capture).
    case previewLayerReady(AVCaptureVideoPreviewLayer)
    /// First real video buffer arrived from the camera.
    case firstFrameRendered
    /// First frame passing all engine frame gates (`validFaceCount == 1 && isQualifiedFrame`):
    /// IMMEDIATE one-shot trigger for morphing the unbroken ring into 4 segments (never waits for 5 center crops).
    case qualifiedFaceRecognized
    /// Center bucket reached `5/5` — transitions guidance text from center positioning to cardinal head turns.
    case centerBucketCompleted(sampleCount: Int)
    /// Current target bucket updated (`center` -> unfilled cardinals -> `nil`).
    case targetBucketChanged(FacePoseDirection?)
    /// A qualified sample was accepted into `direction`.
    case bucketCountUpdated(
        direction: FacePoseDirection,
        count: Int,
        requiredCount: Int,
        totalSampleCount: Int,
        countsByDirection: [FacePoseDirection: Int]
    )
    /// A bucket reached its full capacity (`5/5`). `cardinalFillOrder` is `1...4` for N/E/S/W, `nil` otherwise.
    case bucketCompleted(direction: FacePoseDirection, cardinalFillOrder: CardinalFillOrder?)
    /// All 5 required buckets (`C, N, E, S, W`) finished capturing — immediate trigger for camera blur & saving ring
    /// while encrypted persistence and downstream template generation run off `@MainActor`.
    case allRequiredBucketsCaptured(totalSampleCount: Int)
    /// Single arbitrated, 0.3 s debounced feedback update (`nil` clears immediately on valid frame).
    case feedbackChanged(CaptureFeedback?)
    /// Normalized primary-face center (`0...1`, Vision bottom-left) in the visible 1:1 camera square,
    /// emitted strictly for display-only Center Stage follow in the enrollment preview (`nil` when no single face is present).
    case previewFaceCenterChanged(CGPoint?)
    /// 60.0 s cardinal timer fired -> UI transitions to 3-button `CardinalPosesTimeoutView`.
    case cardinalTimeoutReached(collectedSampleCount: Int, filledCardinalCount: Int)
    /// Encrypted batch persisted (and purged if consumed by pipeline) -> enrollment finalized.
    case enrollmentCompleted(EnrollmentSampleBatch)
    /// Fatal camera error or 120.0 s overall enrollment timeout.
    case enrollmentFailed(EnrollmentFailureReason)
    /// Optional frame-level telemetry (for self-test logging / diagnostics).
    case frameTelemetry(FaceCaptureFrameTelemetry)
}
