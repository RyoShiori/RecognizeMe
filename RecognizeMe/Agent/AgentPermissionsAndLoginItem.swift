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

import AppKit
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

    var isGranted: Bool {
        self == .authorized
    }
}

nonisolated enum AgentLoginItemState: String, Codable, Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
}

@MainActor
@Observable
final class AgentSystemPermissions {
    private(set) var cameraState: AgentCameraAuthorizationState = .notDetermined
    private(set) var isAccessibilityTrusted: Bool = false
    private(set) var loginItemState: AgentLoginItemState = .notRegistered
    private(set) var isRequestingCameraAccess: Bool = false

    @ObservationIgnored private var activeCameraRequestTask: Task<Bool, Never>?

    init() {
        refresh()
    }

    func refresh() {
        cameraState = Self.currentCameraAuthorization()
        isAccessibilityTrusted = Self.currentAccessibilityTrusted()
        Task { @MainActor [weak self] in
            let loginState = await Task.detached(priority: .utility) {
                AgentSystemPermissions.currentLoginItemState()
            }.value
            self?.loginItemState = loginState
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
        if let active = activeCameraRequestTask {
            return await active.value
        }

        let current = Self.currentCameraAuthorization()
        cameraState = current
        switch current {
        case .authorized:
            return true
        case .denied, .restricted:
            return false
        case .notDetermined:
            break
        }

        isRequestingCameraAccess = true
        let task = Task<Bool, Never> { @MainActor [weak self] in
            // Bring LSUIElement agent forward so macOS presents the Camera TCC prompt
            // visibly in front of System Settings or Installer rather than behind them.
            NSApp?.activate(ignoringOtherApps: true)
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            self?.refresh()
            return granted
        }
        activeCameraRequestTask = task
        defer {
            activeCameraRequestTask = nil
            isRequestingCameraAccess = false
        }
        return await task.value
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
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // Non-fatal: `SMAppService.mainApp.status` will reflect `.requiresApproval` or current state.
        }
        refresh()
    }
}
