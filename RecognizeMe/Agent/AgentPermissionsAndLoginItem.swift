// SPDX-License-Identifier: GPL-3.0-only
//
//  AgentPermissionsAndLoginItem.swift
//  RecognizeMe
//
//  Minimal permission & Login Item managers for the RecognizeMe resident agent:
//    - Camera authorization status (`AVCaptureDevice`) + System Settings deep link
//    - Accessibility authorization status (`AXIsProcessTrusted`) + prompt + System Settings deep link
//    - Resident Login Item registration via `SMAppService.mainApp`
//

import ApplicationServices
import AVFoundation
import Foundation
import Observation
import ServiceManagement

nonisolated enum AgentCameraAuthorizationState: String, Codable, Equatable, Sendable {
    case authorized
    case notDetermined
    case denied
    case restricted

    var displayName: String {
        switch self {
        case .authorized: return L10n.string("permissions.camera.authorized")
        case .notDetermined: return L10n.string("permissions.camera.notRequested")
        case .denied: return L10n.string("permissions.camera.denied")
        case .restricted: return L10n.string("permissions.camera.restricted")
        }
    }

    var isGranted: Bool {
        self == .authorized
    }
}

nonisolated enum AgentLoginItemState: String, Codable, Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound

    var displayName: String {
        switch self {
        case .enabled: return L10n.string("permissions.loginItem.enabled")
        case .requiresApproval: return L10n.string("permissions.loginItem.requiresApproval")
        case .notRegistered: return L10n.string("permissions.loginItem.notRegistered")
        case .notFound: return L10n.string("permissions.loginItem.unavailable")
        }
    }

    var isEnabled: Bool {
        self == .enabled
    }
}

nonisolated struct AgentPermissionsSnapshot: Codable, Equatable, Sendable {
    let camera: AgentCameraAuthorizationState
    let accessibilityTrusted: Bool
    let loginItem: AgentLoginItemState

    var allRuntimePermissionsGranted: Bool {
        camera.isGranted && accessibilityTrusted
    }
}

@MainActor
@Observable
final class AgentSystemPermissions {
    private(set) var cameraState: AgentCameraAuthorizationState = .notDetermined
    private(set) var isAccessibilityTrusted: Bool = false
    private(set) var loginItemState: AgentLoginItemState = .notRegistered
    private(set) var lastLoginItemError: String? = nil

    var snapshot: AgentPermissionsSnapshot {
        AgentPermissionsSnapshot(
            camera: cameraState,
            accessibilityTrusted: isAccessibilityTrusted,
            loginItem: loginItemState
        )
    }

    init() {
        refresh()
    }

    func refresh() {
        cameraState = Self.currentCameraAuthorization()
        isAccessibilityTrusted = Self.currentAccessibilityTrusted()
        Task { @MainActor [weak self] in
            await self?.refreshAsync()
        }
    }

    func refreshAsync() async {
        let cam = Self.currentCameraAuthorization()
        let ax = Self.currentAccessibilityTrusted()
        let loginState = await Task.detached(priority: .utility) {
            AgentSystemPermissions.currentLoginItemState()
        }.value
        cameraState = cam
        isAccessibilityTrusted = ax
        loginItemState = loginState
    }

    // MARK: - Live Queries (Safe on Lock Screen — Zero UI Prompts)

    nonisolated static func currentCameraAuthorization() -> AgentCameraAuthorizationState {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return .authorized
        case .notDetermined: return .notDetermined
        case .denied: return .denied
        case .restricted: return .restricted
        @unknown default: return .denied
        }
    }

    nonisolated static func currentAccessibilityTrusted() -> Bool {
        AXIsProcessTrusted()
    }

    nonisolated static func currentLoginItemState() -> AgentLoginItemState {
        switch SMAppService.mainApp.status {
        case .enabled: return .enabled
        case .requiresApproval: return .requiresApproval
        case .notRegistered: return .notRegistered
        case .notFound: return .notFound
        @unknown default: return .notFound
        }
    }

    // MARK: - Interactive User-Triggered Permission & Login Item Actions (Desktop Only)

    func requestCameraAccess() async -> Bool {
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        refresh()
        return granted
    }

    /// Prompts macOS to register this app in System Settings > Privacy & Security > Accessibility.
    func requestAccessibilityPrompt() {
        let promptKey = "AXTrustedCheckOptionPrompt" as CFString
        let options = [promptKey: kCFBooleanTrue as Any] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        refresh()
    }

    func openCameraPrivacySettings() {
        RecognizeMeSystemSettingsURLs.open(RecognizeMeSystemSettingsURLs.privacyCamera)
    }

    func openAccessibilityPrivacySettings() {
        RecognizeMeSystemSettingsURLs.open(RecognizeMeSystemSettingsURLs.privacyAccessibility)
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func setLoginItemEnabled(_ enabled: Bool) {
        lastLoginItemError = nil
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            lastLoginItemError = error.localizedDescription
        }
        refresh()
    }
}
