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
import LocalAuthentication
import Observation
import Security
import ServiceManagement

@MainActor
enum LockoutPasswordConfirmation {
    static func confirm() async -> Bool {
        guard let access = SecAccessControlCreateWithFlags(
            nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .devicePasscode, nil
        ) else { return false }
        let context = LAContext()
        let timeout = Task {
            try await Task.sleep(for: .seconds(60))
            context.invalidate()
        }
        defer {
            timeout.cancel()
            context.invalidate()
        }
        do {
            try await context.evaluateAccessControl(
                access, operation: .useItem, localizedReason: L10n.string("pane.security.confirmReset")
            )
            return true
        } catch {
            return false
        }
    }
}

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
    private(set) var controlAccess = LockScreenControlAccess(
        scope: .undetermined, accessibilityTrusted: false, lockScreenTargetTrusted: nil, postEventAccess: nil
    )
    private(set) var loginItemState: AgentLoginItemState = .notRegistered
    private(set) var isRequestingCameraAccess: Bool = false

    @ObservationIgnored private var activeCameraRequestTask: Task<Bool, Never>?

    init() {
        refresh()
    }

    func refresh() {
        cameraState = Self.currentCameraAuthorization()
        refreshControlAccess()
        Task { @MainActor [weak self] in
            let loginState = await Task.detached(priority: .utility) {
                AgentSystemPermissions.currentLoginItemState()
            }.value
            self?.loginItemState = loginState
        }
    }

    func refreshAsync() async {
        let loginState = await Task.detached(priority: .utility) {
            AgentSystemPermissions.currentLoginItemState()
        }.value
        cameraState = Self.currentCameraAuthorization()
        refreshControlAccess()
        loginItemState = loginState
    }

    @discardableResult
    func refreshControlAccess() -> LockScreenControlAccess {
        let current = Self.currentControlAccess()
        if current != controlAccess { controlAccess = current }
        return current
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

    // Resolve the two public 27.3 AXUIElement.h constants on demand so builds made with
    // an older SDK can use them too. Only the constants are cached, never a trust decision.
    private nonisolated static let scopedAXOptions: (key: String, all: String)? = {
        guard let framework = CFBundleGetBundleWithIdentifier("com.apple.HIServices" as CFString) else { return nil }
        func constant(_ name: String) -> String? {
            guard let address = CFBundleGetDataPointerForName(framework, name as CFString) else { return nil }
            return address.load(as: Unmanaged<CFString>?.self)?.takeUnretainedValue() as String?
        }
        guard let key = constant("kAXTrustedCheckOptionTargetBundleIdentifier"),
              let all = constant("kAXTrustedCheckTargetAllApplications") else { return nil }
        return (key, all)
    }()

    nonisolated static func currentControlAccess() -> LockScreenControlAccess {
        guard #available(macOS 27.3, *) else {
            return LockScreenControlAccess(scope: .legacyAccessibility, accessibilityTrusted: AXIsProcessTrusted(),
                                           lockScreenTargetTrusted: nil, postEventAccess: nil)
        }
        let all = scopedAXOptions.map { AXIsProcessTrustedWithOptions([$0.key: $0.all] as CFDictionary) }
        let trusted = all == true || AXIsProcessTrusted()
        let targetTrusted: Bool? = all == true ? nil : scopedAXOptions.map {
            AXIsProcessTrustedWithOptions([$0.key: "com.apple.loginwindow"] as CFDictionary)
        }
        return LockScreenControlAccess(
            scope: .init(allApplicationsTrusted: all, anyApplicationTrusted: trusted || targetTrusted == true),
            accessibilityTrusted: trusted,
            lockScreenTargetTrusted: targetTrusted,
            postEventAccess: CGPreflightPostEventAccess()
        )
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

    @discardableResult
    func setLoginItemEnabled(_ enabled: Bool) -> Bool {
        defer { refresh() }
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
            return true
        } catch {
            // Non-fatal: `SMAppService.mainApp.status` will reflect `.requiresApproval` or current state.
            return false
        }
    }
}
