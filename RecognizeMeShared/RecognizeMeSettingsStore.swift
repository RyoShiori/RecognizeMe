// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMeSettingsStore.swift
//  RecognizeMeShared
//
//  Cross-process configuration & non-secret status store shared between:
//    - `RecognizeMe.prefPane` (System Settings preference pane — Host A, writes settings)
//    - `RecognizeMe Settings.app` (standalone settings app — Host B, writes settings)
//    - `RecognizeMe.app` (resident lock-screen unlock agent — reads settings, publishes status)
//
//  Strict security discipline:
//    - `settings.json` and `agent-status.json` contain ZERO passwords, ZERO embeddings, and ZERO
//      calibrated floating-point probabilities.
//    - Passwords NEVER cross `DistributedNotificationCenter`; Keychain escrow writes stay strictly
//      inside `RecognizeMe.app` so macOS Keychain ACL ownership always belongs to `RecognizeMe.app`.
//

import AppKit
import CoreGraphics
import Foundation

// MARK: - Canonical Shared Paths & Identifiers

nonisolated enum RecognizeMeSharedPaths {
    static let appBundleIdentifier = "ryo.RecognizeMe"
    static let settingsAppBundleIdentifier = "ryo.RecognizeMe.settingsApp"
    static let settingsAppProcessName = "RecognizeMe Settings"
    /// Maximum supported enrolled faces for this Mac user (1 Primary Face + 1 Alternate Face).
    static let maxEnrolledFaces: Int = 2
    static let pkgReceiptIdentifiers: [String] = [
        "ryo.RecognizeMe.pkg.app",
        "ryo.RecognizeMe.pkg.prefpane",
        "ryo.RecognizeMe.pkg.settingsapp",
        "ryo.RecognizeMe.pkg",
    ]

    static let installedAppURL = URL(fileURLWithPath: "/Applications/RecognizeMe.app", isDirectory: true)
    static let installedSettingsAppURL = URL(fileURLWithPath: "/Applications/RecognizeMe Settings.app", isDirectory: true)
    static let systemPrefPaneURL = URL(fileURLWithPath: "/Library/PreferencePanes/RecognizeMe.prefPane", isDirectory: true)

    static let userPrefPaneURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/PreferencePanes/RecognizeMe.prefPane", isDirectory: true)
    static let userSettingsAppURL: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Applications/RecognizeMe Settings.app", isDirectory: true)

    static let applicationSupportDirectory: URL = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support", isDirectory: true)
        return base.appendingPathComponent("RecognizeMe", isDirectory: true)
    }()

    static let settingsFileURL: URL = applicationSupportDirectory.appendingPathComponent("settings.json")
    static let statusFileURL: URL = applicationSupportDirectory.appendingPathComponent("agent-status.json")
    static let vaultDirectoryURL: URL = applicationSupportDirectory.appendingPathComponent("Vault", isDirectory: true)
    static let agentEventLogFileURL: URL = applicationSupportDirectory.appendingPathComponent("agent-events.jsonl")
    static let enrollmentAuditLogFileURL: URL = applicationSupportDirectory.appendingPathComponent("enrollment-audit.jsonl")
    static let templateEvolutionAuditLogFileURL: URL = applicationSupportDirectory.appendingPathComponent("template-evolution-audit.jsonl")
    static let antiSpoofAuditLogFileURL: URL = applicationSupportDirectory.appendingPathComponent("anti-spoof-audit.jsonl")
    static let updateAuditLogFileURL: URL = applicationSupportDirectory.appendingPathComponent("update-audit.jsonl")
    static let keychainLegacyMigrationMarkerFileURL: URL = applicationSupportDirectory.appendingPathComponent("keychain-dp-migration-v1.json")
}

// MARK: - Shared Vault Filename Parser

nonisolated enum RecognizeMeVaultFileName {
    static let prefix = "template_"
    static let fileExtension = ".enc"

    /// Parses a Vault template filename (TemplateVault v2 `_static`, `_confirmed_dynamic`,
    /// `_inferred_dynamic`, or legacy v1/v1.1 `_original`, `_evolved`, bare `.enc`).
    static func parse(_ filename: String) -> (userID: UUID, isDynamic: Bool)? {
        guard filename.hasPrefix(prefix), filename.hasSuffix(fileExtension) else { return nil }
        let stem = filename.dropFirst(prefix.count).dropLast(fileExtension.count)
        let suffixes: [(suffix: String, isDynamic: Bool)] = [
            ("_static", false),
            ("_confirmed_dynamic", true),
            ("_inferred_dynamic", true),
            ("_original", false),
            ("_evolved", false),
        ]
        for entry in suffixes where stem.hasSuffix(entry.suffix) {
            let candidate = String(stem.dropLast(entry.suffix.count))
            if let uid = UUID(uuidString: candidate) {
                return (uid, entry.isDynamic)
            }
        }
        guard let uid = UUID(uuidString: String(stem)) else { return nil }
        return (uid, false)
    }
}

// MARK: - Canonical System Settings Deep Links

nonisolated enum RecognizeMeSystemSettingsURLs {
    static let privacyCamera = "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera"
    static let privacyAccessibility = "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    static let loginItems = "x-apple.systempreferences:com.apple.LoginItems-Settings.extension"
    static let prefPane = "x-apple.systempreferences:ryo.RecognizeMe.prefPane"

    @MainActor
    @discardableResult
    static func open(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL) else { return false }
        return NSWorkspace.shared.open(url)
    }
}

// MARK: - Lock-Screen Unlock Distance Preset & Face Proximity Geometry

/// User-configurable lock-screen face proximity preset controlling minimum normalized face span
/// before authentication or presence observation treats a face as within unlock range.
nonisolated enum UnlockDistancePreset: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    /// Close seating (~45–65 cm on MacBook): face span >= 28% of frame short side (>= 202 px @ 720p, zero PAD upscaling).
    case close
    /// Normal seating (~50–90 cm on MacBook, default): face span >= 22% of frame short side (>= 158 px @ 720p).
    case normal
    /// Any distance: disables proximity ratio gating (only keeps the hard 60 px neural PAD minimum).
    case any

    /// Minimum normalized face span ratio relative to the frame's short side (`max(bw, bh) / min(W, H)`).
    var minFaceSpanRatio: Double {
        switch self {
        case .close: return 0.28
        case .normal: return 0.22
        case .any: return 0.0
        }
    }

    /// Hysteresis exit threshold for `LockScreenUnlockGate` absence tracking (85% of enter threshold).
    /// Prevents tiny bounding-box jitter right at the boundary from falsely triggering absence -> arrival.
    var absenceExitFaceSpanRatio: Double {
        minFaceSpanRatio * 0.85
    }
}

/// Single-pass physical measurement of a Vision normalized face bounding box.
nonisolated struct FaceProximityMetrics: Equatable, Sendable {
    let spanRatio: Double
    let widthPx: Double
    let heightPx: Double

    var roundedWidthPx: Int { max(0, Int(widthPx.rounded())) }
    var roundedHeightPx: Int { max(0, Int(heightPx.rounded())) }
}

/// Resolution- and aspect-ratio-independent face proximity measurements matching enrollment's
/// `FaceCapturePipelineWorker` short-side span definition (`max(bw, bh) / min(W, H)`).
nonisolated enum FaceProximityGeometry {
    /// Default minimum Vision face detection confidence aligned across enrollment and unlock gate.
    static let defaultMinDetectionConfidence: Double = 0.50
    /// Hard pixel floor matching `AntiSpoofCropSpec.minFaceWidthPx` (`60 px`).
    static let hardMinFacePixelDimension: Double = 60.0

    /// Measures exact pixel size and short-side span ratio (`max(bw, bh) / min(W, H)`) in a single pass.
    /// Returns `nil` when image or bounding-box dimensions are non-finite or non-positive.
    static func measure(
        visionBoundingBox: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> FaceProximityMetrics? {
        guard imageWidth > 0, imageHeight > 0,
              visionBoundingBox.width.isFinite, visionBoundingBox.height.isFinite,
              visionBoundingBox.width > 0, visionBoundingBox.height > 0 else {
            return nil
        }
        let w = Double(imageWidth)
        let h = Double(imageHeight)
        let bw = Double(visionBoundingBox.width) * w
        let bh = Double(visionBoundingBox.height) * h
        let span = max(bw, bh) / min(w, h)
        guard span.isFinite, span > 0.0 else { return nil }
        return FaceProximityMetrics(spanRatio: span, widthPx: bw, heightPx: bh)
    }

    /// Computes face span ratio relative to the frame's short side (`min(imageWidth, imageHeight)`),
    /// matching enrollment's 1:1 visible-crop `faceSpan` formula (`0.0` on invalid dimensions).
    static func faceSpanRatio(
        visionBoundingBox: CGRect,
        imageWidth: Int,
        imageHeight: Int
    ) -> Double {
        measure(visionBoundingBox: visionBoundingBox, imageWidth: imageWidth, imageHeight: imageHeight)?.spanRatio ?? 0.0
    }

    /// Returns whether measured face geometry passes both `minFaceSpanRatio` (`<= 0` disabled)
    /// and `minPixelDimension` (`<= 0` disabled).
    static func passesGate(
        _ metrics: FaceProximityMetrics,
        minFaceSpanRatio: Double,
        minPixelDimension: Double = 0.0
    ) -> Bool {
        if minPixelDimension.isFinite && minPixelDimension > 0.0 {
            guard metrics.widthPx >= minPixelDimension, metrics.heightPx >= minPixelDimension else {
                return false
            }
        }
        if minFaceSpanRatio.isFinite && minFaceSpanRatio > 0.0 {
            guard metrics.spanRatio >= minFaceSpanRatio else {
                return false
            }
        }
        return true
    }

    /// Resolves the effective minimum span ratio enforced on `imageWidth x imageHeight`
    /// (max of configured `minFaceSpanRatio` and `minPixelDimension / min(W, H)`).
    static func effectiveMinSpanRatio(
        minFaceSpanRatio: Double,
        minPixelDimension: Double,
        imageWidth: Int,
        imageHeight: Int
    ) -> Double {
        let configured = (minFaceSpanRatio.isFinite && minFaceSpanRatio > 0.0) ? minFaceSpanRatio : 0.0
        let shortSide = Double(min(imageWidth, imageHeight))
        let pixelFloorRatio = (minPixelDimension.isFinite && minPixelDimension > 0.0 && shortSide > 0.0)
            ? (minPixelDimension / shortSide)
            : 0.0
        return max(configured, pixelFloorRatio)
    }
}

// MARK: - Persisted Settings Schema (Panel Writes, Agent Reads)

nonisolated struct RecognizeMeSettings: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    /// Master enable/disable switch for the lock-screen recognition agent.
    var agentEnabled: Bool = true
    /// Prevents instant self-unlock after manual lock by requiring either absence->arrival (>= 1.5 s)
    /// or explicit key/click intent before releasing unlock (default `true`).
    var delayUnlockAfterLock: Bool = true
    /// Minimum lock-screen face proximity preset (`close` / `normal` / `any`, default `.normal`).
    var unlockDistance: UnlockDistancePreset = .normal
    /// Enables self-drawn Lock-Screen Edge Light illumination in low-light environments (default `true`).
    var edgeLightEnabled: Bool = true
    /// Maximum consecutive non-matching attempts before lockout & yield (`1...10`, default `5`).
    var maxFailedAttempts: Int = 5
    /// Master switch for dynamic observation template evolution (`false` = neither confirmation nor
    /// donation path writes, and no per-attempt RAM update window is opened).
    var templateEvolutionEnabled: Bool = true
    /// Safety idle timeout on unattended awake lock screen in seconds (`30...600`, default `120`).
    var idleTimeoutSeconds: TimeInterval = 120.0
    /// Optional reauthentication timeout in seconds since the last manual Touch ID / password unlock
    /// (`0` = disabled by default; presets `900`, `1800`, `2700` [45 min], `3600`, `14400`).
    /// Face unlocks never reset this timer; once elapsed, Touch ID or login password is required again.
    var reauthTimeoutSeconds: TimeInterval = 0.0
    /// Hidden Sparkle beta-channel opt-in flag (`false` by default; intentionally absent from all UI).
    /// Users who want prerelease builds manually set `"receivePrereleaseUpdates": true` in `settings.json`.
    var receivePrereleaseUpdates: Bool = false
    /// Last app version string (`MARKETING_VERSION (CFBundleVersion)`) seen at startup for one-shot upgrade finalization.
    var lastSeenAppVersion: String? = nil
    /// ISO-8601 timestamp of last modification.
    var updatedAtISO8601: String = RecognizeMeDateFormatting.iso8601String()

    /// Preset options surfaced in System Settings (`Off`, `15m`, `30m`, `45m`, `1h`, `4h`).
    static let reauthTimeoutPresetSeconds: [TimeInterval] = [0.0, 900.0, 1800.0, 2700.0, 3600.0, 14400.0]

    init(
        schemaVersion: Int = 1,
        agentEnabled: Bool = true,
        delayUnlockAfterLock: Bool = true,
        unlockDistance: UnlockDistancePreset = .normal,
        edgeLightEnabled: Bool = true,
        maxFailedAttempts: Int = 5,
        templateEvolutionEnabled: Bool = true,
        idleTimeoutSeconds: TimeInterval = 120.0,
        reauthTimeoutSeconds: TimeInterval = 0.0,
        receivePrereleaseUpdates: Bool = false,
        lastSeenAppVersion: String? = nil,
        updatedAtISO8601: String = RecognizeMeDateFormatting.iso8601String()
    ) {
        self.schemaVersion = schemaVersion
        self.agentEnabled = agentEnabled
        self.delayUnlockAfterLock = delayUnlockAfterLock
        self.unlockDistance = unlockDistance
        self.edgeLightEnabled = edgeLightEnabled
        self.maxFailedAttempts = maxFailedAttempts
        self.templateEvolutionEnabled = templateEvolutionEnabled
        self.idleTimeoutSeconds = idleTimeoutSeconds
        self.reauthTimeoutSeconds = reauthTimeoutSeconds
        self.receivePrereleaseUpdates = receivePrereleaseUpdates
        self.lastSeenAppVersion = lastSeenAppVersion
        self.updatedAtISO8601 = updatedAtISO8601
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion, agentEnabled, delayUnlockAfterLock, unlockDistance, edgeLightEnabled, maxFailedAttempts
        case templateEvolutionEnabled, idleTimeoutSeconds
        case reauthTimeoutSeconds, receivePrereleaseUpdates, lastSeenAppVersion, updatedAtISO8601
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        agentEnabled = try c.decodeIfPresent(Bool.self, forKey: .agentEnabled) ?? true
        delayUnlockAfterLock = try c.decodeIfPresent(Bool.self, forKey: .delayUnlockAfterLock) ?? true
        if let rawDistance = try c.decodeIfPresent(String.self, forKey: .unlockDistance),
           let parsedDistance = UnlockDistancePreset(rawValue: rawDistance) {
            unlockDistance = parsedDistance
        } else {
            unlockDistance = .normal
        }
        edgeLightEnabled = try c.decodeIfPresent(Bool.self, forKey: .edgeLightEnabled) ?? true
        maxFailedAttempts = try c.decodeIfPresent(Int.self, forKey: .maxFailedAttempts) ?? 5
        templateEvolutionEnabled = try c.decodeIfPresent(Bool.self, forKey: .templateEvolutionEnabled) ?? true
        idleTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .idleTimeoutSeconds) ?? 120.0
        reauthTimeoutSeconds = try c.decodeIfPresent(TimeInterval.self, forKey: .reauthTimeoutSeconds) ?? 0.0
        // Fault-tolerant decode: an invalid value type (e.g. `"true"` or `1`) falls back to `false`
        // without invalidating the rest of the user's persisted settings.
        receivePrereleaseUpdates = (try? c.decodeIfPresent(Bool.self, forKey: .receivePrereleaseUpdates)) ?? false
        lastSeenAppVersion = try c.decodeIfPresent(String.self, forKey: .lastSeenAppVersion)
        updatedAtISO8601 = try c.decodeIfPresent(String.self, forKey: .updatedAtISO8601) ?? RecognizeMeDateFormatting.iso8601String()
    }

    mutating func sanitize() {
        schemaVersion = 1
        maxFailedAttempts = max(1, min(10, maxFailedAttempts))
        idleTimeoutSeconds = max(30.0, min(600.0, idleTimeoutSeconds))
        if !reauthTimeoutSeconds.isFinite || reauthTimeoutSeconds <= 0.0 {
            reauthTimeoutSeconds = 0.0
        } else {
            reauthTimeoutSeconds = max(60.0, min(86400.0, reauthTimeoutSeconds))
        }
    }

    /// Compares all settings fields except `updatedAtISO8601` to avoid redundant UI invalidations.
    func isContentEquivalent(to other: RecognizeMeSettings) -> Bool {
        var lhs = self
        var rhs = other
        lhs.updatedAtISO8601 = ""
        rhs.updatedAtISO8601 = ""
        return lhs == rhs
    }
}

// MARK: - Enrolled Face Slot Metadata (Non-Secret)

/// Slot role for an enrolled face belonging to this Mac user (`primary` + optional `alternate`).
nonisolated enum EnrolledFaceRole: String, Codable, Equatable, Hashable, Sendable, CaseIterable {
    case primary
    case alternate

    var sortOrder: Int {
        switch self {
        case .primary: return 0
        case .alternate: return 1
        }
    }
}

/// Non-secret per-face runtime status snapshot published by `RecognizeMe.app` for RecognizeMe's settings hosts.
/// Contains ZERO passwords, ZERO embeddings, and ZERO calibrated floating-point probabilities.
nonisolated struct EnrolledFaceSlotSnapshot: Codable, Equatable, Hashable, Identifiable, Sendable {
    static let defaultMaxDynamicObservations: Int = 40

    var id: UUID { userID }
    let userID: UUID
    let role: EnrolledFaceRole
    let createdAtISO8601: String?
    let confirmedDynamicCount: Int
    let inferredDynamicCount: Int
    let maxDynamicObservations: Int

    var totalDynamicCount: Int {
        confirmedDynamicCount + inferredDynamicCount
    }

    var hasDynamicObservations: Bool {
        totalDynamicCount > 0
    }

    init(
        userID: UUID,
        role: EnrolledFaceRole,
        createdAtISO8601: String?,
        confirmedDynamicCount: Int = 0,
        inferredDynamicCount: Int = 0,
        maxDynamicObservations: Int = EnrolledFaceSlotSnapshot.defaultMaxDynamicObservations
    ) {
        self.userID = userID
        self.role = role
        self.createdAtISO8601 = createdAtISO8601
        self.confirmedDynamicCount = max(0, confirmedDynamicCount)
        self.inferredDynamicCount = max(0, inferredDynamicCount)
        self.maxDynamicObservations = max(1, maxDynamicObservations)
    }

    private enum CodingKeys: String, CodingKey {
        case userID, role, createdAtISO8601
        case confirmedDynamicCount, inferredDynamicCount, maxDynamicObservations
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        userID = try c.decode(UUID.self, forKey: .userID)
        role = try c.decodeIfPresent(EnrolledFaceRole.self, forKey: .role) ?? .primary
        createdAtISO8601 = try c.decodeIfPresent(String.self, forKey: .createdAtISO8601)
        confirmedDynamicCount = max(0, try c.decodeIfPresent(Int.self, forKey: .confirmedDynamicCount) ?? 0)
        inferredDynamicCount = max(0, try c.decodeIfPresent(Int.self, forKey: .inferredDynamicCount) ?? 0)
        maxDynamicObservations = max(1, try c.decodeIfPresent(Int.self, forKey: .maxDynamicObservations) ?? Self.defaultMaxDynamicObservations)
    }
}

/// Non-secret camera identity shown in Settings; the unique device identifier stays in Keychain.
nonisolated struct ExternalCameraApprovalSummary: Codable, Equatable, Sendable {
    let localizedName: String
    let manufacturer: String?
    let modelID: String
    let approvedAtISO8601: String
}

// MARK: - Non-Secret Runtime Status Snapshot (Agent Writes, Panel Reads)

nonisolated struct LockScreenControlAccess: Codable, Equatable, Sendable {
    enum Scope: String, Codable, Sendable {
        case legacyAccessibility
        case allApplications
        case limitedApplications
        case noCurrentAccess
        case undetermined

        init(allApplicationsTrusted: Bool?, anyApplicationTrusted: Bool) {
            switch allApplicationsTrusted {
            case true?: self = .allApplications
            case false?: self = anyApplicationTrusted ? .limitedApplications : .noCurrentAccess
            case nil: self = .undetermined
            }
        }
    }

    /// Structured permission morphology across macOS < 27.3 Accessibility and macOS 27.3+
    /// System & App Protection Override (`Bypass` / `Choose Apps + Always|Ask First` / `Not Allowed` / `Undetermined`).
    enum Morphology: Equatable, Sendable {
        case legacyAuthorized
        case legacyDenied
        case bypassAllApplications
        case postingDenied
        case chooseAppsWithLockScreenTarget
        case chooseAppsWithoutLockScreenTarget
        case noAccess
        case undetermined
    }

    let scope: Scope
    let accessibilityTrusted: Bool
    /// Sampled for limited grants. macOS does not expose the per-app Ask First / Always selection.
    let lockScreenTargetTrusted: Bool?
    let postEventAccess: Bool?

    var permitsLockScreenControl: Bool {
        switch scope {
        case .legacyAccessibility: accessibilityTrusted
        case .allApplications: accessibilityTrusted && postEventAccess == true
        default: false
        }
    }

    var morphology: Morphology {
        switch scope {
        case .legacyAccessibility:
            return accessibilityTrusted ? .legacyAuthorized : .legacyDenied
        case .allApplications:
            guard accessibilityTrusted else { return .undetermined }
            return postEventAccess == true ? .bypassAllApplications : .postingDenied
        case .limitedApplications:
            if postEventAccess == false { return .postingDenied }
            return lockScreenTargetTrusted == true
                ? .chooseAppsWithLockScreenTarget
                : .chooseAppsWithoutLockScreenTarget
        case .noCurrentAccess:
            return .noAccess
        case .undetermined:
            return .undetermined
        }
    }

    /// Single-source-of-truth macOS 27.3+ notice key shared by Settings and First-Launch Setup.
    /// Returns `nil` strictly when `permitsLockScreenControl` is true (never silent when unverified/limited).
    var protectionOverrideNoticeKey: String? {
        switch morphology {
        case .legacyAuthorized, .bypassAllApplications:
            return nil
        case .postingDenied:
            return "protectionOverride.postingDenied"
        case .chooseAppsWithLockScreenTarget, .chooseAppsWithoutLockScreenTarget:
            return "protectionOverride.limited"
        case .noAccess, .legacyDenied:
            return "protectionOverride.noAccess"
        case .undetermined:
            return "protectionOverride.unverified"
        }
    }

    /// Morphology-specific macOS 27.3+ remediation guidance shared by Settings and First-Launch Setup.
    var protectionOverrideGuidanceKey: String {
        switch morphology {
        case .chooseAppsWithLockScreenTarget:
            return "protectionOverride.limitedAskFirstUnverifiable"
        default:
            return "protectionOverride.guidance"
        }
    }
}

/// Structured readiness state decoded from `RecognizeMeAgentStatusSnapshot.readinessState` wire strings
/// so UI/host layers never rely on ad-hoc string-prefix parsing.
nonisolated enum AgentReadinessSnapshotState: Equatable, Hashable, Sendable {
    enum LockoutReason: Equatable, Hashable, Sendable {
        case consecutiveFailures
        case spoofSuspected
        case system
        case reauthTimeout
        case passcode
        case unknown(String)

        init(wireValue: String) {
            switch wireValue {
            case "consecutiveFailures": self = .consecutiveFailures
            case "spoofSuspected": self = .spoofSuspected
            case "system": self = .system
            case "reauthTimeout": self = .reauthTimeout
            case "passcode": self = .passcode
            default: self = .unknown(wireValue)
            }
        }
    }

    case ready
    case noEnrolledTemplate
    case vaultUnavailable
    case noEscrowedSecret
    case disabled
    case lockedOut(LockoutReason)
    case unknown(String)

    init(wireValue: String) {
        if wireValue.hasPrefix("lockedOut:") {
            self = .lockedOut(LockoutReason(wireValue: String(wireValue.dropFirst("lockedOut:".count))))
            return
        }
        switch wireValue {
        case "ready": self = .ready
        case "noEnrolledTemplate": self = .noEnrolledTemplate
        case "vaultUnavailable": self = .vaultUnavailable
        case "noEscrowedSecret": self = .noEscrowedSecret
        case "disabled": self = .disabled
        default: self = .unknown(wireValue)
        }
    }

    var isLockedOut: Bool {
        if case .lockedOut = self { return true }
        return false
    }
}

nonisolated struct RecognizeMeAgentStatusSnapshot: Codable, Equatable, Sendable {
    var updatedAtISO8601: String = RecognizeMeDateFormatting.iso8601String()
    var appVersion: String = ""
    var appBundlePath: String = RecognizeMeSharedPaths.installedAppURL.path
    var agentPID: Int32 = 0
    var isAgentRunning: Bool = false
    var agentEnabled: Bool = true
    var phase: String = "stopped"

    var cameraState: String = "notDetermined"
    var cameraAuthorized: Bool = false
    var accessibilityTrusted: Bool = false
    var protectionOverride: LockScreenControlAccess?
    var loginItemState: String = "notRegistered"
    var approvedExternalCamera: ExternalCameraApprovalSummary? = nil

    var enrolledUserCount: Int = 0
    /// Ordered per-face status snapshots (`primary` first, optional `alternate` second).
    var enrolledFaces: [EnrolledFaceSlotSnapshot] = []
    var hasEscrowedSecret: Bool = false
    var readinessState: String = "noEnrolledTemplate"
    /// Optional for snapshots from agents predating startup recovery diagnostics.
    var startupPolicyState: String?
    var vaultLoadError: String?
    /// Non-nil when the resident agent failed to read the escrowed secret from Keychain (e.g. post-update ACL mismatch).
    var escrowReadError: String? = nil
    /// Non-nil when the most recent lock-screen island presentation failed, encoding category (`geometry`, `cgs_space`, `panel`) and code.
    var lastIslandPresentationError: String? = nil

    var hasDynamicObservations: Bool = false
    var confirmedDynamicCount: Int = 0
    var inferredDynamicCount: Int = 0
    var maxDynamicObservations: Int = EnrolledFaceSlotSnapshot.defaultMaxDynamicObservations

    var totalUnlocked: UInt64 = 0
    var totalNoMatch: UInt64 = 0
    var lastUnlockTotalDurationMs: Double? = nil
    var activeSpaceID: UInt64? = nil
    var spaceAbsoluteLevel: Int32 = 401

    var totalDynamicCount: Int {
        confirmedDynamicCount + inferredDynamicCount
    }

    var parsedReadinessState: AgentReadinessSnapshotState {
        AgentReadinessSnapshotState(wireValue: readinessState)
    }

    init(
        updatedAtISO8601: String = RecognizeMeDateFormatting.iso8601String(),
        appVersion: String = "",
        appBundlePath: String = RecognizeMeSharedPaths.installedAppURL.path,
        agentPID: Int32 = 0,
        isAgentRunning: Bool = false,
        agentEnabled: Bool = true,
        phase: String = "stopped",
        cameraState: String = "notDetermined",
        cameraAuthorized: Bool = false,
        accessibilityTrusted: Bool = false,
        protectionOverride: LockScreenControlAccess? = nil,
        loginItemState: String = "notRegistered",
        approvedExternalCamera: ExternalCameraApprovalSummary? = nil,
        enrolledUserCount: Int = 0,
        enrolledFaces: [EnrolledFaceSlotSnapshot] = [],
        hasEscrowedSecret: Bool = false,
        readinessState: String = "noEnrolledTemplate",
        startupPolicyState: String? = nil,
        vaultLoadError: String? = nil,
        escrowReadError: String? = nil,
        lastIslandPresentationError: String? = nil,
        hasDynamicObservations: Bool = false,
        confirmedDynamicCount: Int = 0,
        inferredDynamicCount: Int = 0,
        maxDynamicObservations: Int = EnrolledFaceSlotSnapshot.defaultMaxDynamicObservations,
        totalUnlocked: UInt64 = 0,
        totalNoMatch: UInt64 = 0,
        lastUnlockTotalDurationMs: Double? = nil,
        activeSpaceID: UInt64? = nil,
        spaceAbsoluteLevel: Int32 = 401
    ) {
        self.updatedAtISO8601 = updatedAtISO8601
        self.appVersion = appVersion
        self.appBundlePath = appBundlePath
        self.agentPID = agentPID
        self.isAgentRunning = isAgentRunning
        self.agentEnabled = agentEnabled
        self.phase = phase
        self.cameraState = cameraState
        self.cameraAuthorized = cameraAuthorized
        self.accessibilityTrusted = accessibilityTrusted
        self.protectionOverride = protectionOverride
        self.loginItemState = loginItemState
        self.approvedExternalCamera = approvedExternalCamera
        self.enrolledUserCount = enrolledUserCount
        self.enrolledFaces = enrolledFaces
        self.hasEscrowedSecret = hasEscrowedSecret
        self.readinessState = readinessState
        self.startupPolicyState = startupPolicyState
        self.vaultLoadError = vaultLoadError
        self.escrowReadError = escrowReadError
        self.lastIslandPresentationError = lastIslandPresentationError
        self.hasDynamicObservations = hasDynamicObservations
        self.confirmedDynamicCount = max(0, confirmedDynamicCount)
        self.inferredDynamicCount = max(0, inferredDynamicCount)
        self.maxDynamicObservations = max(1, maxDynamicObservations)
        self.totalUnlocked = totalUnlocked
        self.totalNoMatch = totalNoMatch
        self.lastUnlockTotalDurationMs = lastUnlockTotalDurationMs
        self.activeSpaceID = activeSpaceID
        self.spaceAbsoluteLevel = spaceAbsoluteLevel
    }

    private enum CodingKeys: String, CodingKey {
        case updatedAtISO8601, appVersion, appBundlePath, agentPID, isAgentRunning, agentEnabled, phase
        case cameraState, cameraAuthorized, accessibilityTrusted, loginItemState, approvedExternalCamera
        case protectionOverride
        case enrolledUserCount, enrolledFaces, hasEscrowedSecret, readinessState
        case startupPolicyState, vaultLoadError, escrowReadError, lastIslandPresentationError
        case hasDynamicObservations, confirmedDynamicCount, inferredDynamicCount, maxDynamicObservations
        case totalUnlocked, totalNoMatch, lastUnlockTotalDurationMs, activeSpaceID, spaceAbsoluteLevel
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        updatedAtISO8601 = try c.decodeIfPresent(String.self, forKey: .updatedAtISO8601) ?? RecognizeMeDateFormatting.iso8601String()
        appVersion = try c.decodeIfPresent(String.self, forKey: .appVersion) ?? ""
        appBundlePath = try c.decodeIfPresent(String.self, forKey: .appBundlePath) ?? RecognizeMeSharedPaths.installedAppURL.path
        agentPID = try c.decodeIfPresent(Int32.self, forKey: .agentPID) ?? 0
        isAgentRunning = try c.decodeIfPresent(Bool.self, forKey: .isAgentRunning) ?? false
        agentEnabled = try c.decodeIfPresent(Bool.self, forKey: .agentEnabled) ?? true
        phase = try c.decodeIfPresent(String.self, forKey: .phase) ?? "stopped"
        cameraState = try c.decodeIfPresent(String.self, forKey: .cameraState) ?? "notDetermined"
        cameraAuthorized = try c.decodeIfPresent(Bool.self, forKey: .cameraAuthorized) ?? false
        accessibilityTrusted = try c.decodeIfPresent(Bool.self, forKey: .accessibilityTrusted) ?? false
        // An older agent or an unfamiliar scope cannot attest to unattended control.
        protectionOverride = try? c.decode(LockScreenControlAccess.self, forKey: .protectionOverride)
        loginItemState = try c.decodeIfPresent(String.self, forKey: .loginItemState) ?? "notRegistered"
        approvedExternalCamera = try c.decodeIfPresent(ExternalCameraApprovalSummary.self, forKey: .approvedExternalCamera)
        enrolledUserCount = try c.decodeIfPresent(Int.self, forKey: .enrolledUserCount) ?? 0
        enrolledFaces = try c.decodeIfPresent([EnrolledFaceSlotSnapshot].self, forKey: .enrolledFaces) ?? []
        guard Set(enrolledFaces.map(\.userID)).count == enrolledFaces.count else {
            throw DecodingError.dataCorruptedError(forKey: .enrolledFaces, in: c, debugDescription: "Duplicate face identifiers")
        }
        hasEscrowedSecret = try c.decodeIfPresent(Bool.self, forKey: .hasEscrowedSecret) ?? false
        readinessState = try c.decodeIfPresent(String.self, forKey: .readinessState) ?? "noEnrolledTemplate"
        startupPolicyState = try c.decodeIfPresent(String.self, forKey: .startupPolicyState)
        vaultLoadError = try c.decodeIfPresent(String.self, forKey: .vaultLoadError)
        escrowReadError = try c.decodeIfPresent(String.self, forKey: .escrowReadError)
        lastIslandPresentationError = try c.decodeIfPresent(String.self, forKey: .lastIslandPresentationError)
        hasDynamicObservations = try c.decodeIfPresent(Bool.self, forKey: .hasDynamicObservations) ?? false
        confirmedDynamicCount = max(0, try c.decodeIfPresent(Int.self, forKey: .confirmedDynamicCount) ?? 0)
        inferredDynamicCount = max(0, try c.decodeIfPresent(Int.self, forKey: .inferredDynamicCount) ?? 0)
        maxDynamicObservations = max(1, try c.decodeIfPresent(Int.self, forKey: .maxDynamicObservations) ?? EnrolledFaceSlotSnapshot.defaultMaxDynamicObservations)
        totalUnlocked = try c.decodeIfPresent(UInt64.self, forKey: .totalUnlocked) ?? 0
        totalNoMatch = try c.decodeIfPresent(UInt64.self, forKey: .totalNoMatch) ?? 0
        lastUnlockTotalDurationMs = try c.decodeIfPresent(Double.self, forKey: .lastUnlockTotalDurationMs)
        activeSpaceID = try c.decodeIfPresent(UInt64.self, forKey: .activeSpaceID)
        spaceAbsoluteLevel = try c.decodeIfPresent(Int32.self, forKey: .spaceAbsoluteLevel) ?? 401
    }

    /// Compares all runtime status fields except `updatedAtISO8601` to avoid redundant disk writes and IPC broadcasts.
    func isContentEquivalent(to other: RecognizeMeAgentStatusSnapshot) -> Bool {
        var lhs = self
        var rhs = other
        lhs.updatedAtISO8601 = ""
        rhs.updatedAtISO8601 = ""
        return lhs == rhs
    }
}

// MARK: - Offline Vault Summary (Fallback when Agent is Stopped)

nonisolated struct VaultOfflineSummary: Equatable, Sendable {
    let isUnavailable: Bool
    let enrolledUserCount: Int
    let hasDynamicFile: Bool
    /// Ordered enrolled template UUIDs discovered in Vault (oldest creation date first).
    let enrolledUserIDs: [UUID]
    /// Subset of `enrolledUserIDs` that currently have a dynamic observation artifact on disk.
    let dynamicUserIDs: Set<UUID>

    init(
        enrolledUserCount: Int,
        hasDynamicFile: Bool,
        enrolledUserIDs: [UUID] = [],
        dynamicUserIDs: Set<UUID> = [],
        isUnavailable: Bool = false
    ) {
        self.enrolledUserCount = enrolledUserCount
        self.hasDynamicFile = hasDynamicFile
        self.enrolledUserIDs = enrolledUserIDs
        self.dynamicUserIDs = dynamicUserIDs
        self.isUnavailable = isUnavailable
    }
}

// MARK: - Cross-Process IPC (Authenticated Socket Commands + Read-Only Change Notifications)

nonisolated enum RecognizeMeIPC {
    /// Read-only broadcast notifications carrying no commands or secrets.
    static let settingsDidChangeNotification = Notification.Name("ryo.RecognizeMe.settingsDidChange")
    static let statusDidUpdateNotification = Notification.Name("ryo.RecognizeMe.statusDidUpdate")

    enum Command: String, Sendable {
        case openSetup = "openSetup"
        case requestCameraAccess = "requestCameraAccess"
        case openPasscodeSetup = "openPasscodeSetup"
        case openReenroll = "openReenroll"
        case openAddAlternateFace = "openAddAlternateFace"
        case deleteTemplate = "deleteTemplate.v2"
        case revokeExternalCameraApproval = "revokeExternalCameraApproval"
        /// Triggers `resetDynamic` (wipes `confirmedDynamic` + `inferredDynamic` without touching `static`).
        case rollbackEvolution = "rollbackEvolution.v2"
        case clearEscrowSecret = "clearEscrowSecret.v2"
        // Older agents acknowledge the legacy command before performing it.
        case resetLockout = "resetLockoutWithPassword"
        case setLoginItem = "setLoginItem.v2"
        case refreshStatus = "refreshStatus"
        case checkForUpdates = "checkForUpdates"
        case exportDiagnosticLogs = "exportDiagnosticLogs"
        case prepareUninstall = "prepareUninstall.v2"
        /// An old resident rejects the v2 mutations instead of acknowledging them before execution.
        /// A new resident can still serve a settings host that was open during an upgrade.
        init?(received value: String) {
            switch value {
            case "deleteTemplate": self = .deleteTemplate
            case "rollbackEvolution": self = .rollbackEvolution
            case "clearEscrowSecret": self = .clearEscrowSecret
            case "setLoginItem": self = .setLoginItem
            case "resetLockout": self = .resetLockout
            case "prepareUninstall": self = .prepareUninstall
            default: self.init(rawValue: value)
            }
        }
    }

    static func postSettingsDidChange(object: String = RecognizeMeSharedPaths.appBundleIdentifier) {
        DistributedNotificationCenter.default().postNotificationName(
            settingsDidChangeNotification,
            object: object,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    static func postStatusDidUpdate(object: String = RecognizeMeSharedPaths.appBundleIdentifier) {
        DistributedNotificationCenter.default().postNotificationName(
            statusDidUpdateNotification,
            object: object,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// Dispatches an authenticated control command to `RecognizeMe.app` over the local Unix socket.
    static func postCommand(_ command: Command, extra: [String: String] = [:]) {
        RecognizeMeCommandClient.sendAsync(command: command.rawValue, extra: extra)
    }

    /// Sends an authenticated control command and awaits completion on the local Unix socket.
    @discardableResult
    static func sendCommandAndWait(
        _ command: Command,
        extra: [String: String] = [:],
        timeoutSeconds: TimeInterval = 2.5
    ) async -> Bool {
        await RecognizeMeCommandClient.sendAndWait(
            command: command.rawValue,
            extra: extra,
            timeoutSeconds: timeoutSeconds
        )
    }

    /// Sends an authenticated control command and returns a detailed outcome distinguishing
    /// connection failures from explicit server `busy` / `err` / `denied` replies.
    @discardableResult
    static func sendCommandAndWaitResult(
        _ command: Command,
        extra: [String: String] = [:],
        timeoutSeconds: TimeInterval = 2.5
    ) async -> RecognizeMeIPCResult {
        await RecognizeMeCommandClient.sendAndWaitDetailed(
            command: command.rawValue,
            extra: extra,
            timeoutSeconds: timeoutSeconds
        )
    }
}

// MARK: - Atomic Settings & Status Store

private nonisolated struct RecognizeMeSettingsDecodeEnvelope: Decodable {
    let settings: RecognizeMeSettings
    let hadLegacyExternalCameraApproval: Bool

    private enum LegacyKey: String, CodingKey {
        case approvedExternalCameraID
    }

    init(from decoder: Decoder) throws {
        self.settings = try RecognizeMeSettings(from: decoder)
        let legacyContainer = try decoder.container(keyedBy: LegacyKey.self)
        self.hadLegacyExternalCameraApproval = legacyContainer.contains(.approvedExternalCameraID)
    }
}

private nonisolated struct RecognizeMeOnDiskMetadataEnvelope: Decodable {
    let receivePrereleaseUpdates: Bool
    let lastSeenAppVersion: String?

    private enum CodingKeys: String, CodingKey {
        case receivePrereleaseUpdates
        case lastSeenAppVersion
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.receivePrereleaseUpdates = (try? container.decodeIfPresent(Bool.self, forKey: .receivePrereleaseUpdates)) ?? false
        self.lastSeenAppVersion = try? container.decodeIfPresent(String.self, forKey: .lastSeenAppVersion)
    }
}

nonisolated enum RecognizeMeSettingsStore {
    private static let maxSettingsFileBytes: Int = 256 * 1024

    private static func loadOnDiskMetadata(
        from fileURL: URL
    ) -> RecognizeMeOnDiskMetadataEnvelope? {
        guard let data = RecognizeMeSecureFileIO.readBoundedRegularFile(
            at: fileURL,
            maxBytes: maxSettingsFileBytes,
            requireCurrentUserOwner: true
        ), !data.isEmpty else {
            return nil
        }
        return try? JSONDecoder().decode(RecognizeMeOnDiskMetadataEnvelope.self, from: data)
    }

    /// Reads ONLY the hidden `receivePrereleaseUpdates` boolean key freshly from disk (`settings.json`),
    /// refusing symlinks, foreign-owned files, and oversized files. Missing, corrupted, or non-boolean
    /// values fail closed to `false` without throwing or crashing so Sparkle safely stays on the stable channel.
    static func loadReceivePrereleaseUpdates(
        from fileURL: URL = RecognizeMeSharedPaths.settingsFileURL
    ) -> Bool {
        loadOnDiskMetadata(from: fileURL)?.receivePrereleaseUpdates ?? false
    }

    static func loadSettings(
        from fileURL: URL = RecognizeMeSharedPaths.settingsFileURL,
        stripLegacyFields: Bool = true
    ) -> RecognizeMeSettings {
        guard let data = RecognizeMeSecureFileIO.readBoundedRegularFile(
            at: fileURL,
            maxBytes: maxSettingsFileBytes,
            requireCurrentUserOwner: true
        ), !data.isEmpty,
              let envelope = try? JSONDecoder().decode(RecognizeMeSettingsDecodeEnvelope.self, from: data) else {
            return RecognizeMeSettings()
        }
        var decoded = envelope.settings
        decoded.sanitize()
        if stripLegacyFields, envelope.hadLegacyExternalCameraApproval, !saveSettings(decoded, to: fileURL, notify: false) {
            NSLog("RecognizeMe: failed to remove legacy external camera approval from settings.json")
        }
        return decoded
    }

    @discardableResult
    static func saveSettings(
        _ settings: RecognizeMeSettings,
        to fileURL: URL = RecognizeMeSharedPaths.settingsFileURL,
        notify: Bool = true,
        notificationObject: String = RecognizeMeSharedPaths.appBundleIdentifier,
        preserveOnDiskPrereleaseFlag: Bool = false,
        preserveOnDiskLastSeenVersion: Bool = false
    ) -> Bool {
        var clean = settings
        if preserveOnDiskPrereleaseFlag || preserveOnDiskLastSeenVersion {
            // Single atomic `O_NOFOLLOW` read ensures UI toggles never clobber manual edits to
            // `receivePrereleaseUpdates` or a newer `lastSeenAppVersion` written by `RecognizeMe.app`.
            let diskMeta = loadOnDiskMetadata(from: fileURL)
            if preserveOnDiskPrereleaseFlag {
                clean.receivePrereleaseUpdates = diskMeta?.receivePrereleaseUpdates ?? false
            }
            if preserveOnDiskLastSeenVersion, let diskVersion = diskMeta?.lastSeenAppVersion {
                clean.lastSeenAppVersion = diskVersion
            }
        }
        clean.sanitize()
        clean.updatedAtISO8601 = RecognizeMeDateFormatting.iso8601String()

        do {
            try writePrivateJSON(clean, to: fileURL)
            if notify {
                RecognizeMeIPC.postSettingsDidChange(object: notificationObject)
            }
            return true
        } catch {
            return false
        }
    }

    static func loadStatusSnapshot(
        from fileURL: URL = RecognizeMeSharedPaths.statusFileURL
    ) -> RecognizeMeAgentStatusSnapshot? {
        guard let data = RecognizeMeSecureFileIO.readBoundedRegularFile(
            at: fileURL,
            maxBytes: maxSettingsFileBytes,
            requireCurrentUserOwner: true
        ), !data.isEmpty,
              let decoded = try? JSONDecoder().decode(RecognizeMeAgentStatusSnapshot.self, from: data) else {
            return nil
        }
        return decoded
    }

    /// Returns `true` when `fileURL` already records a DIFFERENT live resident PID (`kill(pid, 0) == 0`),
    /// preventing an exiting pre-update/duplicate instance from clobbering a newer live agent's status snapshot.
    static func isStatusSnapshotOwnedByDifferentLivePID(
        at fileURL: URL = RecognizeMeSharedPaths.statusFileURL,
        currentPID: Int32 = getpid()
    ) -> Bool {
        guard let existing = loadStatusSnapshot(from: fileURL),
              existing.isAgentRunning,
              existing.agentPID > 0,
              existing.agentPID != currentPID else {
            return false
        }
        return kill(existing.agentPID, 0) == 0 || errno == EPERM
    }

    @discardableResult
    static func saveStatusSnapshot(
        _ snapshot: RecognizeMeAgentStatusSnapshot,
        to fileURL: URL = RecognizeMeSharedPaths.statusFileURL,
        notify: Bool = true,
        notificationObject: String = RecognizeMeSharedPaths.appBundleIdentifier
    ) -> Bool {
        do {
            try writePrivateJSON(snapshot, to: fileURL)
            if notify {
                RecognizeMeIPC.postStatusDidUpdate(object: notificationObject)
            }
            return true
        } catch {
            return false
        }
    }

    private static func writePrivateJSON<T: Encodable>(_ value: T, to fileURL: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        try RecognizeMeSecureFileIO.writePrivateAtomic(data, to: fileURL)
    }

    /// Inspects encrypted vault file presence directly on disk when the agent is stopped.
    /// Recognizes TemplateVault v2 files (`_static`, `_confirmed_dynamic`, `_inferred_dynamic`)
    /// as well as unmigrated legacy v1/v1.1 files (`_original`, `_evolved`, bare `.enc`).
    static func probeOfflineVaultSummary(
        vaultDirectoryURL: URL = RecognizeMeSharedPaths.vaultDirectoryURL
    ) -> VaultOfflineSummary {
        let fm = FileManager.default
        let files: [URL]
        do {
            files = try fm.contentsOfDirectory(
                at: vaultDirectoryURL,
                includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey]
            )
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return VaultOfflineSummary(enrolledUserCount: 0, hasDynamicFile: false)
        } catch {
            return VaultOfflineSummary(enrolledUserCount: 0, hasDynamicFile: false, isUnavailable: true)
        }

        var earliestDateByUserID: [UUID: Date] = [:]
        var dynamicUserIDs = Set<UUID>()
        for url in files where url.lastPathComponent.hasPrefix(RecognizeMeVaultFileName.prefix) && url.pathExtension == "enc" {
            guard let parsed = RecognizeMeVaultFileName.parse(url.lastPathComponent) else {
                return VaultOfflineSummary(enrolledUserCount: 0, hasDynamicFile: false, isUnavailable: true)
            }
            let uid = parsed.userID
            if parsed.isDynamic {
                dynamicUserIDs.insert(uid)
            } else {
                let values = try? url.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
                let fileDate = values?.creationDate ?? values?.contentModificationDate ?? Date.distantFuture
                if let existing = earliestDateByUserID[uid] {
                    earliestDateByUserID[uid] = min(existing, fileDate)
                } else {
                    earliestDateByUserID[uid] = fileDate
                }
            }
        }
        let orderedIDs = earliestDateByUserID.sorted { lhs, rhs in
            lhs.value == rhs.value ? lhs.key.uuidString < rhs.key.uuidString : lhs.value < rhs.value
        }.map(\.key)
        return VaultOfflineSummary(
            enrolledUserCount: orderedIDs.count, hasDynamicFile: !dynamicUserIDs.isEmpty, enrolledUserIDs: orderedIDs,
            dynamicUserIDs: dynamicUserIDs, isUnavailable: !dynamicUserIDs.isSubset(of: earliestDateByUserID.keys)
        )
    }

    static func currentBundleVersionString(bundle: Bundle = .main) -> String {
        let short = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "1.0"
        let build = (bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String) ?? "1"
        return "\(short) (\(build))"
    }

    /// Resolves the best available `RecognizeMe.app` bundle URL (prefers canonical non-symlink
    /// `/Applications/RecognizeMe.app`, then last reported `appBundlePath`, then LaunchServices lookup).
    static func resolveAppBundleURL(lastReportedPath: String? = nil) -> URL? {
        if RecognizeMeSecureFileIO.isNonSymlinkDirectory(at: RecognizeMeSharedPaths.installedAppURL) {
            return RecognizeMeSharedPaths.installedAppURL
        }
        if let reported = lastReportedPath, !reported.isEmpty {
            let reportedURL = URL(fileURLWithPath: reported, isDirectory: true)
            if RecognizeMeSecureFileIO.isNonSymlinkDirectory(at: reportedURL) {
                return reportedURL
            }
        }
        if let lsURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: RecognizeMeSharedPaths.appBundleIdentifier) {
            return lsURL
        }
        return nil
    }

    /// Resolves the installed `RecognizeMe.prefPane` bundle URL (canonical `/Library/PreferencePanes` first, then user dir; refuses symlinks).
    static func resolvePrefPaneBundleURL() -> URL? {
        if RecognizeMeSecureFileIO.isNonSymlinkDirectory(at: RecognizeMeSharedPaths.systemPrefPaneURL) {
            return RecognizeMeSharedPaths.systemPrefPaneURL
        }
        if RecognizeMeSecureFileIO.isNonSymlinkDirectory(at: RecognizeMeSharedPaths.userPrefPaneURL) {
            return RecognizeMeSharedPaths.userPrefPaneURL
        }
        return nil
    }

    /// Resolves the canonical root-installed `/Applications/RecognizeMe Settings.app` bundle URL
    /// (refuses symlinks and ignores unprivileged `~/Applications` copies so they can never shadow
    /// `/Library/PreferencePanes/RecognizeMe.prefPane`).
    static func resolveSettingsAppBundleURL(
        installedURL: URL = RecognizeMeSharedPaths.installedSettingsAppURL
    ) -> URL? {
        guard RecognizeMeSecureFileIO.isNonSymlinkDirectory(at: installedURL) else {
            return nil
        }
        return installedURL
    }

    /// Opens the standalone `RecognizeMe Settings.app` if installed.
    @MainActor
    @discardableResult
    static func openSettingsApp() -> Bool {
        guard let settingsAppURL = resolveSettingsAppBundleURL() else {
            return false
        }
        return NSWorkspace.shared.open(settingsAppURL)
    }

    /// Opens whichever installed settings host is available: prefers `RecognizeMe Settings.app`
    /// when the user opted to install it (immune to macOS's prefPane blank-view issue), otherwise
    /// opens `/Library/PreferencePanes/RecognizeMe.prefPane` in System Settings.
    @MainActor
    @discardableResult
    static func openPreferredSettingsHost() -> Bool {
        if openSettingsApp() {
            return true
        }
        if let paneURL = resolvePrefPaneBundleURL() {
            return NSWorkspace.shared.open(paneURL)
        }
        return false
    }

    /// Checks whether any live `RecognizeMe.app` process is running right now.
    @MainActor
    static func isMainAppRunning() -> Bool {
        !NSRunningApplication.runningApplications(
            withBundleIdentifier: RecognizeMeSharedPaths.appBundleIdentifier
        ).filter { !$0.isTerminated }.isEmpty
    }

    @MainActor
    static func isLiveAgentSnapshot(_ snapshot: RecognizeMeAgentStatusSnapshot, expectedBundleURL: URL? = nil) -> Bool {
        guard snapshot.isAgentRunning, snapshot.agentPID > 0, snapshot.appBundlePath.hasPrefix("/"),
              let app = NSRunningApplication(processIdentifier: snapshot.agentPID), !app.isTerminated,
              app.bundleIdentifier == RecognizeMeSharedPaths.appBundleIdentifier,
              let actualURL = app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
              actualURL == URL(fileURLWithPath: snapshot.appBundlePath).resolvingSymlinksInPath().standardizedFileURL else {
            return false
        }
        return expectedBundleURL.map { $0.resolvingSymlinksInPath().standardizedFileURL == actualURL } ?? true
    }

    /// Launches `RecognizeMe.app` with optional CLI arguments (e.g. `["--open-setup"]` or `["--background"]`).
    @MainActor
    static func launchMainApp(
        arguments: [String] = [],
        activates: Bool? = nil,
        lastReportedPath: String? = nil,
        completion: (@Sendable (Bool) -> Void)? = nil
    ) {
        guard let appURL = resolveAppBundleURL(lastReportedPath: lastReportedPath) else {
            completion?(false)
            return
        }
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = arguments
        cfg.activates = activates ?? !arguments.contains("--background")
        NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { app, _ in
            completion?(app != nil)
        }
    }
}
