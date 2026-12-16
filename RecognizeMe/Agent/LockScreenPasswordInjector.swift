// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenPasswordInjector.swift
//  RecognizeMe
//
//  Strict fail-closed Accessibility focus verifier & per-character Unicode CGEvent injector:
//
//  HARD SECURITY & INJECTION DISCIPLINE:
//    1. Secret bytes are retrieved ONLY from `EscrowSecretVault` (macOS Keychain) after:
//         - Dual-Verdict agreement (`IdentityMatchInfo.receipt`)
//         - Independent verification via `UnlockAdjudicating.lookUpOutcome(operationID:)`
//         - Single-use receipt check + freshness window (`<= 5.0 s`) + key-tag match
//         - `AXIsProcessTrusted() == true`
//         - Focused UI element confirmed to be an enabled `AXSecureTextField` (and empty so manual
//           typing is never clobbered!)
//         - Active lock-screen session confirmed (`CGSSessionScreenIsLocked == true`) in production
//    2. Zero secret material EVER touches disk, logs, stdout/stderr, or diagnostic structures
//       (not even the secret's character count!). All transient buffers are explicitly zeroed via `memset_s`.
//    3. Character injection posts per-character Unicode strings (`CGEvent.keyboardSetUnicodeString`,
//       `virtualKey = 0`, `flags = []`) followed by Return (`kVK_Return`), NEVER using physical keycodes
//       for password characters (keyboard-layout & IME independent).
//    4. Re-checks Accessibility focus & session lock before EVERY character. If focus is lost or
//       Accessibility is unavailable, aborts immediately with ZERO retry and ZERO stray characters.
//

import ApplicationServices
import Carbon.HIToolbox
import CoreGraphics
import Darwin
import Foundation
import QuartzCore
@preconcurrency import Security
import Synchronization

// MARK: - Focus Verification & Injection Contracts

nonisolated enum PasswordFocusFailureReason: String, Codable, Equatable, Sendable {
    case accessibilityNotTrusted
    case sessionNotLocked
    case noFocusedElement
    case focusedElementNotSecureTextField
    case focusedElementDisabled
    case focusedElementOwnedBySelf
    case focusedElementNotLoginWindow
    case userAlreadyTyping
}

nonisolated enum PasswordFocusCheckResult: Equatable, Sendable {
    case focusedSecureField(ownerPID: pid_t)
    case notFocused(PasswordFocusFailureReason, detail: String = "")

    var isReadyForInjection: Bool {
        if case .focusedSecureField = self { return true }
        return false
    }
}

/// Secret-free diagnostic telemetry returned after injection (NEVER contains characters or length!).
nonisolated struct PasswordInjectionDiagnostics: Equatable, Sendable {
    let ownerPID: pid_t
    let postEventAccess: Bool
    let lockUIPrepMs: Double
    let wokeScreenSaver: Bool
    let revealedPasswordField: Bool
    let keychainMs: Double
    let typingMs: Double
    let fieldAcceptedInput: Bool?
    let fieldMatchedExpectedDelta: Bool?

    var summary: String {
        let acceptedStr = fieldAcceptedInput.map(String.init) ?? "unknown"
        let exactStr = fieldMatchedExpectedDelta.map(String.init) ?? "unknown"
        return String(
            format: "pid=%d postAccess=%@ prepMs=%.1f wokeSaver=%@ revealed=%@ keychainMs=%.1f typingMs=%.1f accepted=%@ exactDelta=%@",
            ownerPID,
            postEventAccess ? "true" : "false",
            lockUIPrepMs,
            wokeScreenSaver ? "true" : "false",
            revealedPasswordField ? "true" : "false",
            keychainMs,
            typingMs,
            acceptedStr,
            exactStr
        )
    }
}

nonisolated enum PasswordInjectionOutcome: Equatable, Sendable {
    case injected(PasswordInjectionDiagnostics)
    case aborted(PasswordInjectionAbortReason)
}

nonisolated enum PasswordInjectionAbortReason: String, Codable, Equatable, Sendable {
    case accessibilityNotTrusted
    case sessionNotLocked
    case lockUINotReady
    case modifiersHeld
    case focusLostBeforeInjection
    case focusLostDuringInjection
    case userAlreadyTyping
    case receiptAlreadyConsumed
    case receiptExpired
    case receiptAdjudicatorMismatch
    case receiptKeyTagMismatch
    case escrowSecretUnavailable
    case escrowSecretMalformed
    case eventCreationFailed
}

/// Testable abstraction over macOS Accessibility focused-element inspection & lock-UI readiness.
nonisolated protocol PasswordFocusChecking: Sendable {
    func permitsLockScreenControl() -> Bool
    func isSessionLocked() -> Bool
    /// True once `loginwindow` has raised the Lock UI (`com.apple.sessionagent.screenLockUIIsShowing == 1`).
    func isLockUIShowing() -> Bool
    /// Currently held interactive hardware modifiers (`Cmd`/`Ctrl`/`Opt`/`Shift`) that could turn
    /// injected characters into shortcuts (`Cmd+A`, `Ctrl+A`, etc.). Excludes latching Caps Lock.
    func activeInteractiveModifierFlags() -> CGEventFlags
    /// True if a physical hardware `.keyDown` occurred after `referenceMediaTime` (manual typing fallback
    /// for `NSSecureTextField`, which does not expose `kAXNumberOfCharactersAttribute`).
    func hasRecentHardwareKeyDown(since referenceMediaTime: CFTimeInterval) -> Bool
    /// True if a physical hardware `.keyDown` occurred strictly after `eventMediaTime` beyond `toleranceSeconds`
    /// (distinguishes a single Trigger-B intent keypress from ongoing manual password typing).
    func hasHardwareKeyDownAfter(_ eventMediaTime: CFTimeInterval, toleranceSeconds: CFTimeInterval) -> Bool
    func verifyPasswordFieldFocus(requireEmptyField: Bool) -> PasswordFocusCheckResult
    func verifyPasswordFieldFocus(requireEmptyField: Bool, maxAllowedExistingCharacters: Int) -> PasswordFocusCheckResult
    /// Fast focus-continuity check during character-by-character typing (defaults to full check).
    func verifyFocusContinuity() -> PasswordFocusCheckResult
    /// Reads ONLY the integer character count (`kAXNumberOfCharactersAttribute`) to verify delivery (NEVER value!).
    func focusedFieldCharacterCount() -> Int?
    /// Releases any cached Accessibility element reference after an injection attempt completes or aborts.
    func clearCachedFocus()
}

nonisolated extension PasswordFocusChecking {
    func isSessionLocked() -> Bool {
        true
    }

    func isLockUIShowing() -> Bool {
        true
    }

    func activeInteractiveModifierFlags() -> CGEventFlags {
        []
    }

    func hasRecentHardwareKeyDown(since referenceMediaTime: CFTimeInterval) -> Bool {
        false
    }

    func hasHardwareKeyDownAfter(_ eventMediaTime: CFTimeInterval, toleranceSeconds: CFTimeInterval) -> Bool {
        false
    }

    func verifyPasswordFieldFocus(requireEmptyField: Bool, maxAllowedExistingCharacters: Int) -> PasswordFocusCheckResult {
        verifyPasswordFieldFocus(requireEmptyField: requireEmptyField)
    }

    func verifyFocusContinuity() -> PasswordFocusCheckResult {
        verifyPasswordFieldFocus(requireEmptyField: false)
    }

    func focusedFieldCharacterCount() -> Int? {
        nil
    }

    func clearCachedFocus() {}
}

/// Testable abstraction over per-character Unicode CGEvent posting & non-character lock-UI wake events.
nonisolated protocol KeystrokeEventPosting: Sendable {
    func postScreenSaverWakeShift() -> Bool
    func postScreenSaverWakeCursorNudge() -> Bool
    func postDeleteKey() -> Bool
    func postUnicodeCharacter(_ utf16Units: [UniChar]) -> Bool
    func postReturnKey() -> Bool
}

nonisolated extension KeystrokeEventPosting {
    func postScreenSaverWakeShift() -> Bool {
        true
    }

    func postScreenSaverWakeCursorNudge() -> Bool {
        true
    }

    func postDeleteKey() -> Bool {
        true
    }
}

// MARK: - Production macOS Accessibility Focus Checker

nonisolated final class SystemPasswordFocusChecker: PasswordFocusChecking, Sendable {
    private struct FocusCache: @unchecked Sendable {
        var element: AXUIElement?
        var ownerPID: pid_t = 0
    }

    static let interactiveModifierMask: CGEventFlags = [
        .maskCommand,
        .maskControl,
        .maskAlternate,
        .maskShift,
    ]

    let requireLockedSession: Bool
    let allowSelfProcessForTesting: Bool
    let permitsControlProvider: @Sendable () -> Bool
    let isSessionLockedProvider: @Sendable () -> Bool
    let isLockUIShowingProvider: @Sendable () -> Bool
    let isScreenSaverRunningProvider: @Sendable () -> Bool
    let interactiveModifiersProvider: @Sendable () -> CGEventFlags
    let secondsSinceHardwareKeyDownProvider: @Sendable () -> CFTimeInterval
    let focusedSecureFieldOverrideForTesting: (@Sendable () -> PasswordFocusCheckResult)?

    private let focusCache = Mutex<FocusCache>(FocusCache())

    init(
        requireLockedSession: Bool = true,
        allowSelfProcessForTesting: Bool = false,
        permitsControlProvider: @escaping @Sendable () -> Bool = {
            AgentSystemPermissions.currentControlAccess().permitsLockScreenControl
        },
        isSessionLockedProvider: @escaping @Sendable () -> Bool = { LockScreenSessionMonitor.queryCGSessionIsLocked() },
        isLockUIShowingProvider: @escaping @Sendable () -> Bool = { LockScreenSessionMonitor.queryLockUIIsShowing() },
        isScreenSaverRunningProvider: @escaping @Sendable () -> Bool = { LockScreenSessionMonitor.isSystemScreenSaverRunning() },
        interactiveModifiersProvider: @escaping @Sendable () -> CGEventFlags = {
            CGEventSource.flagsState(.hidSystemState).intersection(SystemPasswordFocusChecker.interactiveModifierMask)
        },
        secondsSinceHardwareKeyDownProvider: @escaping @Sendable () -> CFTimeInterval = {
            CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: .keyDown)
        },
        focusedSecureFieldOverrideForTesting: (@Sendable () -> PasswordFocusCheckResult)? = nil
    ) {
        self.requireLockedSession = requireLockedSession
        self.allowSelfProcessForTesting = allowSelfProcessForTesting
        self.permitsControlProvider = permitsControlProvider
        self.isSessionLockedProvider = isSessionLockedProvider
        self.isLockUIShowingProvider = isLockUIShowingProvider
        self.isScreenSaverRunningProvider = isScreenSaverRunningProvider
        self.interactiveModifiersProvider = interactiveModifiersProvider
        self.secondsSinceHardwareKeyDownProvider = secondsSinceHardwareKeyDownProvider
        self.focusedSecureFieldOverrideForTesting = focusedSecureFieldOverrideForTesting
    }

    func permitsLockScreenControl() -> Bool {
        permitsControlProvider()
    }

    func isSessionLocked() -> Bool {
        !requireLockedSession || isSessionLockedProvider()
    }

    func isLockUIShowing() -> Bool {
        if !requireLockedSession || isLockUIShowingProvider() {
            return true
        }
        // Global `notifyd` `com.apple.sessionagent.screenLockUIIsShowing` can be overwritten to `0`
        // by another logged-in user profile's `loginwindow` during Fast User Switching. If no system
        // ScreenSaver is running and our session's verified `com.apple.loginwindow` already holds
        // focus on an enabled `AXSecureTextField`, Lock UI is authoritatively ready.
        guard (!allowSelfProcessForTesting || focusedSecureFieldOverrideForTesting != nil),
              !isScreenSaverRunningProvider() else {
            return false
        }
        if case .focusedSecureField = verifyPasswordFieldFocus(requireEmptyField: false) {
            return true
        }
        return false
    }

    func activeInteractiveModifierFlags() -> CGEventFlags {
        interactiveModifiersProvider().intersection(Self.interactiveModifierMask)
    }

    func hasRecentHardwareKeyDown(since referenceMediaTime: CFTimeInterval) -> Bool {
        // Ignore keyDown events at or immediately around lock / wake transitions (e.g. Ctrl+Cmd+Q).
        let graceSeconds: CFTimeInterval = 0.25
        let elapsedSinceReference = CACurrentMediaTime() - referenceMediaTime
        guard elapsedSinceReference > graceSeconds else { return false }
        let sinceKeyDown = secondsSinceHardwareKeyDownProvider()
        guard sinceKeyDown.isFinite, sinceKeyDown >= 0 else { return false }
        return sinceKeyDown < (elapsedSinceReference - graceSeconds)
    }

    func hasHardwareKeyDownAfter(_ eventMediaTime: CFTimeInterval, toleranceSeconds: CFTimeInterval) -> Bool {
        let sinceKeyDown = secondsSinceHardwareKeyDownProvider()
        let now = CACurrentMediaTime()
        guard sinceKeyDown.isFinite, sinceKeyDown >= 0 else { return false }
        let lastKeyDownMediaTime = now - sinceKeyDown
        return lastKeyDownMediaTime > (eventMediaTime + max(0.0, toleranceSeconds))
    }

    func verifyPasswordFieldFocus(requireEmptyField: Bool) -> PasswordFocusCheckResult {
        verifyPasswordFieldFocus(requireEmptyField: requireEmptyField, maxAllowedExistingCharacters: 0)
    }

    func verifyPasswordFieldFocus(requireEmptyField: Bool, maxAllowedExistingCharacters: Int) -> PasswordFocusCheckResult {
        guard permitsLockScreenControl() else {
            return .notFocused(.accessibilityNotTrusted, detail: "lock_screen_control_not_authorized")
        }

        if requireLockedSession && !isSessionLockedProvider() {
            return .notFocused(.sessionNotLocked, detail: "CGSSessionScreenIsLocked=false")
        }

        if let override = focusedSecureFieldOverrideForTesting {
            return override()
        }

        let (focusedElement, focusStatus) = Self.copyCurrentFocusedElement()
        guard let focusedElement else {
            return .notFocused(focusStatus == .apiDisabled ? .accessibilityNotTrusted : .noFocusedElement,
                               detail: "axErr=\(focusStatus.rawValue)")
        }

        // Ensure we never inject the user's password into our own process or a spoofed non-loginwindow process.
        var ownerPID: pid_t = 0
        AXUIElementGetPid(focusedElement, &ownerPID)
        if !allowSelfProcessForTesting && ownerPID == getpid() {
            return .notFocused(.focusedElementOwnedBySelf, detail: "ownerPID=\(ownerPID)")
        }
        if requireLockedSession && !allowSelfProcessForTesting {
            guard Self.isTrustedLoginWindowProcess(pid: ownerPID) else {
                return .notFocused(.focusedElementNotLoginWindow, detail: "ownerPID=\(ownerPID)")
            }
        }

        // Verify the focused control is a password / secure text field (`AXSubrole == AXSecureTextField`).
        let role = Self.copyStringAttribute(kAXRoleAttribute as CFString, from: focusedElement)
        let subrole = Self.copyStringAttribute(kAXSubroleAttribute as CFString, from: focusedElement)
        let isSecureField = (subrole == (kAXSecureTextFieldSubrole as String))
            || (role == (kAXSecureTextFieldSubrole as String))
        guard isSecureField else {
            return .notFocused(
                .focusedElementNotSecureTextField,
                detail: "ownerPID=\(ownerPID) role=\(role ?? "nil") subrole=\(subrole ?? "nil")"
            )
        }

        // Verify the field is not disabled.
        if let enabled = Self.copyBoolAttribute(kAXEnabledAttribute as CFString, from: focusedElement), !enabled {
            return .notFocused(.focusedElementDisabled, detail: "ownerPID=\(ownerPID)")
        }

        // Before starting injection, if the user has already started typing manually into the
        // password box, yield immediately so manual input is never corrupted!
        // NOTE: Only reads the integer count attribute — NEVER reads `kAXValueAttribute`.
        let allowedChars = max(0, maxAllowedExistingCharacters)
        if requireEmptyField,
           let charCount = Self.copyIntAttribute(kAXNumberOfCharactersAttribute as CFString, from: focusedElement),
           charCount > allowedChars {
            return .notFocused(.userAlreadyTyping, detail: "ownerPID=\(ownerPID) nonEmptyField=true")
        }

        focusCache.withLock { cache in
            cache.element = focusedElement
            cache.ownerPID = ownerPID
        }
        return .focusedSecureField(ownerPID: ownerPID)
    }

    /// Fast 1-IPC continuity check between consecutive characters: confirms session is still locked
    /// and the currently focused AX element equals the previously verified `AXSecureTextField`.
    func verifyFocusContinuity() -> PasswordFocusCheckResult {
        guard permitsLockScreenControl() else {
            return .notFocused(.accessibilityNotTrusted, detail: "lock_screen_control_not_authorized")
        }
        if requireLockedSession && !isSessionLockedProvider() {
            return .notFocused(.sessionNotLocked, detail: "CGSSessionScreenIsLocked=false")
        }

        let cached = focusCache.withLock { $0 }
        guard let cachedElement = cached.element else {
            return verifyPasswordFieldFocus(requireEmptyField: false)
        }

        let (currentFocused, status) = Self.copyCurrentFocusedElement()
        guard let currentFocused else {
            return .notFocused(status == .apiDisabled ? .accessibilityNotTrusted : .noFocusedElement,
                               detail: "axErr=\(status.rawValue)")
        }
        if CFEqual(currentFocused, cachedElement) {
            return .focusedSecureField(ownerPID: cached.ownerPID)
        }
        // Focused element reference changed -> run full role/subrole verification before deciding.
        return verifyPasswordFieldFocus(requireEmptyField: false)
    }

    func focusedFieldCharacterCount() -> Int? {
        let cached = focusCache.withLock { $0 }
        guard let el = cached.element ?? Self.copyCurrentFocusedElement().0 else { return nil }
        return Self.copyIntAttribute(kAXNumberOfCharactersAttribute as CFString, from: el)
    }

    func clearCachedFocus() {
        focusCache.withLock { cache in
            cache.element = nil
            cache.ownerPID = 0
        }
    }

    private struct VerifiedLoginWindowIdentity: Equatable, Sendable {
        let pid: pid_t
        let startSec: Int
        let startUsec: Int32
    }

    private static let axMessagingTimeoutSeconds: Float = 0.35
    private static let cachedTrustedLoginWindow = Mutex<VerifiedLoginWindowIdentity?>(nil)

    nonisolated(unsafe) private static let systemWideElement: AXUIElement = {
        let element = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(element, axMessagingTimeoutSeconds)
        return element
    }()

    nonisolated(unsafe) private static let loginWindowRequirement: SecRequirement? = {
        let expr = #"anchor apple and identifier "com.apple.loginwindow""# as CFString
        var req: SecRequirement?
        guard SecRequirementCreateWithString(expr, [], &req) == errSecSuccess else {
            return nil
        }
        return req
    }()

    private static func processStartTime(pid: pid_t) -> (sec: Int, usec: Int32)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        let rc = sysctl(&mib, u_int(mib.count), &info, &size, nil, 0)
        guard rc == 0, size == MemoryLayout<kinfo_proc>.size else { return nil }
        let tv = info.kp_proc.p_starttime
        return (tv.tv_sec, tv.tv_usec)
    }

    private static func isTrustedLoginWindowProcess(pid: pid_t) -> Bool {
        guard pid > 0, let req = loginWindowRequirement else { return false }
        let identity = processStartTime(pid: pid).map {
            VerifiedLoginWindowIdentity(pid: pid, startSec: $0.sec, startUsec: $0.usec)
        }
        if let identity, cachedTrustedLoginWindow.withLock({ $0 == identity }) {
            return true
        }
        let attrs: [CFString: Any] = [kSecGuestAttributePid: NSNumber(value: pid)]
        var code: SecCode?
        guard SecCodeCopyGuestWithAttributes(nil, attrs as CFDictionary, [], &code) == errSecSuccess,
              let code,
              SecCodeCheckValidity(code, [], req) == errSecSuccess else {
            return false
        }
        if let identity {
            cachedTrustedLoginWindow.withLock { $0 = identity }
        }
        return true
    }

    private static func copyCurrentFocusedElement() -> (AXUIElement?, AXError) {
        let systemWide = systemWideElement
        var focusedRef: CFTypeRef?
        var focusStatus = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )

        if focusStatus != .success || focusedRef == nil {
            var appRef: CFTypeRef?
            let appStatus = AXUIElementCopyAttributeValue(
                systemWide,
                kAXFocusedApplicationAttribute as CFString,
                &appRef
            )
            if appStatus == .success, let appObj = appRef, CFGetTypeID(appObj) == AXUIElementGetTypeID() {
                let appElement = unsafeDowncast(appObj, to: AXUIElement.self)
                AXUIElementSetMessagingTimeout(appElement, axMessagingTimeoutSeconds)
                focusStatus = AXUIElementCopyAttributeValue(
                    appElement,
                    kAXFocusedUIElementAttribute as CFString,
                    &focusedRef
                )
            }
        }

        guard focusStatus == .success,
              let focusedObj = focusedRef,
              CFGetTypeID(focusedObj) == AXUIElementGetTypeID() else {
            return (nil, focusStatus)
        }
        let focusedElement = unsafeDowncast(focusedObj, to: AXUIElement.self)
        AXUIElementSetMessagingTimeout(focusedElement, axMessagingTimeoutSeconds)
        return (focusedElement, .success)
    }

    private static func copyStringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return value as? String
    }

    private static func copyBoolAttribute(_ attribute: CFString, from element: AXUIElement) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        if let num = value as? NSNumber {
            return num.boolValue
        }
        return value as? Bool
    }

    private static func copyIntAttribute(_ attribute: CFString, from element: AXUIElement) -> Int? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else { return nil }
        return (value as? NSNumber)?.intValue
    }
}

// MARK: - Production Per-Character Unicode CGEvent Poster

nonisolated struct SystemCGEventKeystrokePoster: KeystrokeEventPosting {
    let eventTapLocation: CGEventTapLocation
    let keyDownToUpMicros: useconds_t

    init(
        eventTapLocation: CGEventTapLocation = .cghidEventTap,
        keyDownToUpMicros: useconds_t = 3_000
    ) {
        self.eventTapLocation = eventTapLocation
        self.keyDownToUpMicros = keyDownToUpMicros
    }

    /// Creates an isolated `.privateState` event source (immune to live hardware modifier state)
    /// while preserving hardware `keyboardType` for `loginwindow`.
    private static func makeCleanEventSource() -> CGEventSource? {
        if let source = CGEventSource(stateID: .privateState) {
            if source.keyboardType == 0,
               let hid = CGEventSource(stateID: .hidSystemState),
               hid.keyboardType != 0 {
                source.keyboardType = hid.keyboardType
            }
            return source
        }
        return CGEventSource(stateID: .hidSystemState)
    }

    /// Posts a non-character Shift `.flagsChanged` tap to dismiss an active ScreenSaver (`SACScreenSaverStopNow`)
    /// without inserting any character into the password box or putting the display to sleep.
    func postScreenSaverWakeShift() -> Bool {
        let source = Self.makeCleanEventSource()
        let shiftKeyCode = CGKeyCode(kVK_Shift)
        guard let shiftDown = CGEvent(keyboardEventSource: source, virtualKey: shiftKeyCode, keyDown: true),
              let shiftUp = CGEvent(keyboardEventSource: source, virtualKey: shiftKeyCode, keyDown: false) else {
            return false
        }
        shiftDown.type = .flagsChanged
        shiftDown.flags = .maskShift
        shiftDown.post(tap: eventTapLocation)

        usleep(12_000)

        shiftUp.type = .flagsChanged
        shiftUp.flags = []
        shiftUp.post(tap: eventTapLocation)
        return true
    }

    /// Fallback non-character cursor nudge toward the main display center (avoiding hot corners)
    /// in case `ScreenSaverDaemon` ignored modifier-only `flagsChanged` events.
    func postScreenSaverWakeCursorNudge() -> Bool {
        let source = Self.makeCleanEventSource()
        let currentPos = CGEvent(source: nil)?.location ?? CGPoint(x: 400, y: 400)
        let bounds = CGDisplayBounds(CGMainDisplayID())
        let deltaX: CGFloat = (currentPos.x > bounds.midX) ? -32 : 32
        let nudgedPos = CGPoint(x: currentPos.x + deltaX, y: currentPos.y)
        guard let moveOut = CGEvent(
            mouseEventSource: source,
            mouseType: .mouseMoved,
            mouseCursorPosition: nudgedPos,
            mouseButton: .left
        ) else {
            return false
        }
        moveOut.setIntegerValueField(.mouseEventDeltaX, value: Int64(deltaX))
        moveOut.setIntegerValueField(.mouseEventDeltaY, value: 0)
        moveOut.post(tap: eventTapLocation)

        // Restore cursor position only when it wasn't resting on a screen edge / potential Hot Corner.
        let safeMargin: CGFloat = 24
        let nearEdge = currentPos.x < bounds.minX + safeMargin
            || currentPos.x > bounds.maxX - safeMargin
            || currentPos.y < bounds.minY + safeMargin
            || currentPos.y > bounds.maxY - safeMargin
        if !nearEdge,
           let moveBack = CGEvent(
               mouseEventSource: source,
               mouseType: .mouseMoved,
               mouseCursorPosition: currentPos,
               mouseButton: .left
           ) {
            usleep(15_000)
            moveBack.setIntegerValueField(.mouseEventDeltaX, value: Int64(-deltaX))
            moveBack.setIntegerValueField(.mouseEventDeltaY, value: 0)
            moveBack.post(tap: eventTapLocation)
        }
        return true
    }

    /// Posts Backspace (`kVK_Delete`, `flags = []`) to erase the benign reveal character before typing the password.
    func postDeleteKey() -> Bool {
        let source = Self.makeCleanEventSource()
        let deleteKeyCode = CGKeyCode(kVK_Delete)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: deleteKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: deleteKeyCode, keyDown: false) else {
            return false
        }
        keyDown.flags = []
        keyDown.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        keyDown.post(tap: eventTapLocation)

        if keyDownToUpMicros > 0 {
            usleep(max(keyDownToUpMicros, 5_000))
        }

        keyUp.flags = []
        keyUp.post(tap: eventTapLocation)
        return true
    }

    /// Posts ONE character via `CGEvent.keyboardSetUnicodeString` (`virtualKey = 0`, `flags = []`).
    /// Uses `.privateState` source (preserves `keyboardType` while staying isolated from hardware modifiers)
    /// and clears modifier flags (`flags = []`) so Caps Lock / Cmd / Ctrl / Shift never corrupt Unicode output.
    func postUnicodeCharacter(_ utf16Units: [UniChar]) -> Bool {
        guard !utf16Units.isEmpty else { return false }
        let source = Self.makeCleanEventSource()
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            return false
        }

        var units = utf16Units
        defer { RecognizeMeSecureMemory.zeroOut(&units) }

        keyDown.flags = []
        keyDown.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        keyDown.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        keyDown.post(tap: eventTapLocation)

        if keyDownToUpMicros > 0 {
            usleep(keyDownToUpMicros)
        }

        keyUp.flags = []
        keyUp.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
        keyUp.post(tap: eventTapLocation)
        return true
    }

    /// Posts Return (`kVK_Return`, `flags = []`) to submit the password field.
    func postReturnKey() -> Bool {
        let source = Self.makeCleanEventSource()
        let returnKeyCode = CGKeyCode(kVK_Return)
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: returnKeyCode, keyDown: false) else {
            return false
        }
        keyDown.flags = []
        keyDown.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        keyDown.post(tap: eventTapLocation)

        if keyDownToUpMicros > 0 {
            usleep(max(keyDownToUpMicros, 10_000))
        }

        keyUp.flags = []
        keyUp.post(tap: eventTapLocation)
        return true
    }
}

// MARK: - Lock-Screen Password Injector

nonisolated final class LockScreenPasswordInjector: Sendable {
    private let escrowVault: EscrowSecretVault
    private let focusChecker: any PasswordFocusChecking
    private let eventPoster: any KeystrokeEventPosting
    private let interCharacterDelayNanoseconds: UInt64
    private let preReturnDelayNanoseconds: UInt64
    private let postWakeSettleNanoseconds: UInt64
    private let initialLockUISettleMilliseconds: Double
    private let revealPasswordFieldBeforeTyping: Bool
    private let revealFieldSettleNanoseconds: UInt64
    private let postDeleteSettleNanoseconds: UInt64
    private let screenSaverWakeTimeoutMilliseconds: Double
    private let modifierReleaseTimeoutMilliseconds: Double
    private let focusSettleTimeoutMilliseconds: Double
    private let maxReceiptAgeSeconds: TimeInterval
    private let monotonicNowProvider: @Sendable () -> TimeInterval?

    private let consumedReceiptTimestamps = Mutex<[UUID: TimeInterval]>([:])
    private static let injectionQueue = DispatchQueue(
        label: "ryo.RecognizeMe.passwordInjector",
        qos: .userInteractive
    )
    private static let maxConsumedReceiptRetentionCount = 64
    private static let pollIntervalNanoseconds: UInt64 = 15_000_000 // 15 ms
    private static let wakeCursorFallbackMilliseconds: Double = 150.0

    init(
        escrowVault: EscrowSecretVault = EscrowSecretVault(),
        focusChecker: any PasswordFocusChecking = SystemPasswordFocusChecker(),
        eventPoster: any KeystrokeEventPosting = SystemCGEventKeystrokePoster(),
        interCharacterDelayMilliseconds: Double = 12.0,
        preReturnDelayMilliseconds: Double = 60.0,
        postWakeSettleMilliseconds: Double = 260.0,
        initialLockUISettleMilliseconds: Double = 650.0,
        revealPasswordFieldBeforeTyping: Bool = true,
        revealFieldSettleMilliseconds: Double = 100.0,
        postDeleteSettleMilliseconds: Double = 35.0,
        screenSaverWakeTimeoutMilliseconds: Double = 1_200.0,
        modifierReleaseTimeoutMilliseconds: Double = 600.0,
        focusSettleTimeoutMilliseconds: Double = 360.0,
        maxReceiptAgeSeconds: TimeInterval = 5.0,
        monotonicNowProvider: @escaping @Sendable () -> TimeInterval? = { RecognizeMeMonotonicClock.continuousSeconds() }
    ) {
        self.escrowVault = escrowVault
        self.focusChecker = focusChecker
        self.eventPoster = eventPoster
        self.interCharacterDelayNanoseconds = UInt64(max(0.0, interCharacterDelayMilliseconds) * 1_000_000.0)
        self.preReturnDelayNanoseconds = UInt64(max(0.0, preReturnDelayMilliseconds) * 1_000_000.0)
        self.postWakeSettleNanoseconds = UInt64(max(0.0, postWakeSettleMilliseconds) * 1_000_000.0)
        self.initialLockUISettleMilliseconds = max(0.0, initialLockUISettleMilliseconds)
        self.revealPasswordFieldBeforeTyping = revealPasswordFieldBeforeTyping
        self.revealFieldSettleNanoseconds = UInt64(max(0.0, revealFieldSettleMilliseconds) * 1_000_000.0)
        self.postDeleteSettleNanoseconds = UInt64(max(0.0, postDeleteSettleMilliseconds) * 1_000_000.0)
        self.screenSaverWakeTimeoutMilliseconds = max(100.0, screenSaverWakeTimeoutMilliseconds)
        self.modifierReleaseTimeoutMilliseconds = max(50.0, modifierReleaseTimeoutMilliseconds)
        self.focusSettleTimeoutMilliseconds = max(0.0, focusSettleTimeoutMilliseconds)
        self.maxReceiptAgeSeconds = max(0.5, maxReceiptAgeSeconds)
        self.monotonicNowProvider = monotonicNowProvider
    }

    /// Pre-checks Accessibility permission & password field focus without touching Keychain.
    /// When `allowPendingLockUI` is `true` and either an idle ScreenSaver is active (`isLockUIShowing == false`)
    /// or `loginwindow` has not yet transferred AX focus onto its `AXSecureTextField` (`.noFocusedElement`,
    /// e.g. immediately after Fast User Switching or global `notifyd` clobbering), confirms AX trust and locked
    /// session while deferring final `AXSecureTextField` focus verification to `redeemAndInject`'s bounded settle loop.
    /// Untrusted focus targets, self-PID focus, and `.userAlreadyTyping` still abort immediately.
    func preflightFocusCheck(
        allowPendingLockUI: Bool = false,
        maxAllowedExistingCharacters: Int = 0
    ) -> PasswordFocusCheckResult {
        if allowPendingLockUI && !focusChecker.isLockUIShowing() {
            guard focusChecker.permitsLockScreenControl() else {
                return .notFocused(.accessibilityNotTrusted, detail: "lock_screen_control_not_authorized")
            }
            guard focusChecker.isSessionLocked() else {
                return .notFocused(.sessionNotLocked, detail: "CGSSessionScreenIsLocked=false")
            }
            return .focusedSecureField(ownerPID: 0)
        }
        let result = focusChecker.verifyPasswordFieldFocus(
            requireEmptyField: true,
            maxAllowedExistingCharacters: maxAllowedExistingCharacters
        )
        if allowPendingLockUI,
           case .notFocused(.noFocusedElement, _) = result,
           focusChecker.permitsLockScreenControl(),
           focusChecker.isSessionLocked() {
            return .focusedSecureField(ownerPID: 0)
        }
        return result
    }

    /// Verifies the single-use `UnlockAuthorizationReceipt` against `adjudicator`, ensures the Lock UI
    /// is awake and settled (preventing `LWScreenLock startUnlock:` from wiping the field mid-typing),
    /// confirms Accessibility + password-box focus + no held modifiers, reads the secret strictly from
    /// `EscrowSecretVault`, reveals the hidden password field, injects per-character Unicode CGEvents
    /// + Return, and scrubs all secret bytes before returning.
    ///
    /// When `intentTriggerKeyDownAt` is non-nil (Trigger B opened the unlock gate via a single `.keyDown`),
    /// that single keypress is permitted instead of aborting as `.userAlreadyTyping`, any subsequent `.keyDown`
    /// still aborts immediately, and one extra `kVK_Delete` clears any single character it may have inserted.
    ///
    /// Runs blocking AX IPC, Keychain reads, and timed per-character `CGEvent` posting on a
    /// dedicated serial GCD queue (`Self.injectionQueue`) so neither `@MainActor` nor Swift's
    /// cooperative thread pool is ever blocked by `usleep` / synchronous Accessibility calls.
    func redeemAndInject(
        receipt: UnlockAuthorizationReceipt,
        adjudicator: any UnlockAdjudicating,
        lockUIShownAt: CFTimeInterval? = nil,
        intentTriggerKeyDownAt: CFTimeInterval? = nil,
        isWakePassthrough: Bool = false
    ) async -> PasswordInjectionOutcome {
        // 1. Validate receipt freshness via continuous monotonic clock & key tag before any Keychain or UI work.
        guard let monoNow = monotonicNowProvider(),
              monoNow.isFinite,
              let issuedMono = receipt.issuedAtMonotonicSeconds,
              issuedMono.isFinite else {
            return .aborted(.receiptExpired)
        }
        let age = monoNow - issuedMono
        guard age >= 0.0 && age <= maxReceiptAgeSeconds else {
            return .aborted(.receiptExpired)
        }
        guard receipt.escrowKeyTag == escrowVault.escrowKeyTag else {
            return .aborted(.receiptKeyTagMismatch)
        }

        // 2. Independently confirm with UnlockAdjudicator that this receipt is genuinely recorded as `.unlocked`.
        let lookup = await adjudicator.lookUpOutcome(operationID: receipt.operationID)
        guard case .success(.unlocked(let recordedReceipt, _)) = lookup,
              recordedReceipt == receipt else {
            return .aborted(.receiptAdjudicatorMismatch)
        }

        // 3-7. Run all blocking AX/Keychain/CGEvent work on the dedicated serial injection queue.
        return await withCheckedContinuation { continuation in
            Self.injectionQueue.async { [self] in
                let outcome = self.executeInjectionOnDedicatedQueue(
                    receipt: receipt,
                    validationMonotonicNow: monoNow,
                    lockUIShownAt: lockUIShownAt,
                    intentTriggerKeyDownAt: intentTriggerKeyDownAt,
                    isWakePassthrough: isWakePassthrough
                )
                continuation.resume(returning: outcome)
            }
        }
    }

    private func executeInjectionOnDedicatedQueue(
        receipt: UnlockAuthorizationReceipt,
        validationMonotonicNow monoNow: TimeInterval,
        lockUIShownAt: CFTimeInterval?,
        intentTriggerKeyDownAt: CFTimeInterval?,
        isWakePassthrough: Bool
    ) -> PasswordInjectionOutcome {
        defer { focusChecker.clearCachedFocus() }

        // 3. Single-use receipt check (read-only pre-check before waking UI; atomic reserve before Keychain load).
        let alreadyConsumed = consumedReceiptTimestamps.withLock { $0[receipt.receiptID] != nil }
        guard !alreadyConsumed else {
            return .aborted(.receiptAlreadyConsumed)
        }

        // 4a. Confirm Accessibility trust & active lock session before preparing Lock UI.
        guard focusChecker.permitsLockScreenControl() else {
            return .aborted(.accessibilityNotTrusted)
        }
        guard focusChecker.isSessionLocked() else {
            return .aborted(.sessionNotLocked)
        }

        // 4b. Prepare Lock UI:
        //   - If an idle ScreenSaver is active (`screenLockUIIsShowing == 0`), dismiss it with a harmless
        //     non-character wake event and wait for `LWScreenLock startUnlock:` -> `hidePasswordField` ->
        //     `setPasswordFieldString: ""` -> `showScreenLock:` to finish BEFORE typing character #1!
        //   - If Lock UI just appeared, wait out `_screenLockWindowDidShow`'s async `setPasswordFieldString: ""`.
        //   - Wait briefly for any physically held interactive modifier keys (Cmd/Ctrl/Opt/Shift) to release.
        let prepStart = CACurrentMediaTime()
        var wokeScreenSaver = false
        var effectiveLockUIShownAt = lockUIShownAt

        if !focusChecker.isLockUIShowing() {
            wokeScreenSaver = true
            guard eventPoster.postScreenSaverWakeShift() else {
                return .aborted(.eventCreationFailed)
            }

            let wakeDeadline = CACurrentMediaTime() + (screenSaverWakeTimeoutMilliseconds / 1_000.0)
            let cursorFallbackAt = CACurrentMediaTime() + (Self.wakeCursorFallbackMilliseconds / 1_000.0)
            var didNudgeCursor = false

            while !focusChecker.isLockUIShowing() {
                guard focusChecker.permitsLockScreenControl() else {
                    return .aborted(.accessibilityNotTrusted)
                }
                guard focusChecker.isSessionLocked() else {
                    return .aborted(.sessionNotLocked)
                }
                let currentTime = CACurrentMediaTime()
                if currentTime >= wakeDeadline {
                    return .aborted(.lockUINotReady)
                }
                if !didNudgeCursor && currentTime >= cursorFallbackAt {
                    didNudgeCursor = true
                    _ = eventPoster.postScreenSaverWakeCursorNudge()
                }
                Self.sleepNanoseconds(Self.pollIntervalNanoseconds)
            }

            effectiveLockUIShownAt = CACurrentMediaTime()
            if postWakeSettleNanoseconds > 0 {
                Self.sleepNanoseconds(postWakeSettleNanoseconds)
            }
        } else if let shownAt = lockUIShownAt, initialLockUISettleMilliseconds > 0 {
            let elapsedMs = (CACurrentMediaTime() - shownAt) * 1_000.0
            let remainingMs = initialLockUISettleMilliseconds - elapsedMs
            if remainingMs > 0 {
                let remainingNs = UInt64(remainingMs * 1_000_000.0)
                Self.sleepNanoseconds(remainingNs)
            }
        }

        // Wait for any held interactive physical modifier keys (`Cmd`/`Ctrl`/`Opt`/`Shift`, e.g. from Ctrl+Cmd+Q)
        // so `.cghidEventTap` never merges them into our Unicode keystrokes and triggers `Cmd+A` / `Ctrl+A`.
        if !focusChecker.activeInteractiveModifierFlags().isEmpty {
            let modDeadline = CACurrentMediaTime() + (modifierReleaseTimeoutMilliseconds / 1_000.0)
            while !focusChecker.activeInteractiveModifierFlags().isEmpty {
                guard focusChecker.permitsLockScreenControl() else {
                    return .aborted(.accessibilityNotTrusted)
                }
                guard focusChecker.isSessionLocked() else {
                    return .aborted(.sessionNotLocked)
                }
                if CACurrentMediaTime() >= modDeadline {
                    return .aborted(.modifiersHeld)
                }
                Self.sleepNanoseconds(Self.pollIntervalNanoseconds)
            }
        }
        let lockUIPrepMs = (CACurrentMediaTime() - prepStart) * 1_000.0

        // 4c. Confirm Accessibility trust, focused empty password box, and zero manual typing BEFORE touching Keychain!
        //     During Fast User Switching or global `notifyd` clobbering, `loginwindow` may briefly report
        //     `.noFocusedElement` while handing focus onto its `AXSecureTextField`; wait boundedly without
        //     ever relaxing trusted-owner, empty-field, or manual-typing invariants.
        let maxAllowedExistingCharacters = (intentTriggerKeyDownAt != nil || isWakePassthrough) ? 1 : 0
        var focusCheckResult = focusChecker.verifyPasswordFieldFocus(
            requireEmptyField: true,
            maxAllowedExistingCharacters: maxAllowedExistingCharacters
        )
        if case .notFocused(.noFocusedElement, _) = focusCheckResult,
           focusSettleTimeoutMilliseconds > 0 {
            let settleStart = CACurrentMediaTime()
            let settleDeadline = settleStart + (focusSettleTimeoutMilliseconds / 1_000.0)
            let wakeNudgeAt = settleStart + (focusSettleTimeoutMilliseconds * 0.5 / 1_000.0)
            var sentWakeShift = wokeScreenSaver

            while CACurrentMediaTime() < settleDeadline {
                guard focusChecker.permitsLockScreenControl() else {
                    return .aborted(.accessibilityNotTrusted)
                }
                guard focusChecker.isSessionLocked() else {
                    return .aborted(.sessionNotLocked)
                }
                if !sentWakeShift && CACurrentMediaTime() >= wakeNudgeAt {
                    sentWakeShift = true
                    _ = eventPoster.postScreenSaverWakeShift()
                }
                Self.sleepNanoseconds(Self.pollIntervalNanoseconds)
                focusChecker.clearCachedFocus()
                focusCheckResult = focusChecker.verifyPasswordFieldFocus(
                    requireEmptyField: true,
                    maxAllowedExistingCharacters: maxAllowedExistingCharacters
                )
                switch focusCheckResult {
                case .focusedSecureField:
                    break
                case .notFocused(.noFocusedElement, _):
                    continue
                case .notFocused:
                    break
                }
                break
            }
        }

        let verifiedOwnerPID: pid_t
        switch focusCheckResult {
        case .focusedSecureField(let pid):
            verifiedOwnerPID = pid
        case .notFocused(.accessibilityNotTrusted, _):
            return .aborted(.accessibilityNotTrusted)
        case .notFocused(.sessionNotLocked, _):
            return .aborted(.sessionNotLocked)
        case .notFocused(.userAlreadyTyping, _):
            return .aborted(.userAlreadyTyping)
        case .notFocused:
            return .aborted(.focusLostBeforeInjection)
        }

        // Fallback manual-typing check because `NSSecureTextField` does not expose `kAXNumberOfCharactersAttribute`.
        // - Trigger B `.keyDown`: permit that single keypress, abort if any subsequent key was pressed.
        // - `.wakePassthrough`: permit one isolated display-wake tap (e.g. a second Spacebar tap while the
        //   backlight turns on within `0.85 s` of `shownAt`, provided no key was pressed in the last `0.15 s`),
        //   clearing it with a single `kVK_Delete` below while still aborting immediately on active typing.
        var hadIsolatedWakeKeyTap = false
        if let triggerKeyAt = intentTriggerKeyDownAt {
            if focusChecker.hasHardwareKeyDownAfter(
                triggerKeyAt,
                toleranceSeconds: LockScreenUnlockGateDefaults.postIntentSecondKeyDownToleranceSeconds
            ) {
                return .aborted(.userAlreadyTyping)
            }
        } else if let shownAt = effectiveLockUIShownAt,
                  focusChecker.hasRecentHardwareKeyDown(since: shownAt) {
            if isWakePassthrough {
                let checkNow = CACurrentMediaTime()
                let keyAfterWakeWindow = focusChecker.hasHardwareKeyDownAfter(shownAt, toleranceSeconds: 0.85)
                let activelyTypingNow = focusChecker.hasHardwareKeyDownAfter(checkNow - 0.15, toleranceSeconds: 0.0)
                if keyAfterWakeWindow || activelyTypingNow {
                    return .aborted(.userAlreadyTyping)
                }
                hadIsolatedWakeKeyTap = true
            } else {
                return .aborted(.userAlreadyTyping)
            }
        }

        // Atomically reserve single-use receipt right before reading the escrowed secret from Keychain.
        let pruneHorizon = maxReceiptAgeSeconds * 2.0
        let reserved = consumedReceiptTimestamps.withLock { seen -> Bool in
            if seen[receipt.receiptID] != nil {
                return false
            }
            if seen.count >= Self.maxConsumedReceiptRetentionCount {
                seen = seen.filter { _, seenAt in
                    let elapsed = monoNow - seenAt
                    return elapsed < 0.0 || elapsed <= pruneHorizon
                }
            }
            seen[receipt.receiptID] = monoNow
            return true
        }
        guard reserved else {
            return .aborted(.receiptAlreadyConsumed)
        }

        let charCountBefore = focusChecker.focusedFieldCharacterCount()

        // 5. Retrieve secret exclusively from Keychain EscrowSecretVault and scrub on every exit path.
        let kcStart = CACurrentMediaTime()
        var secretData: Data
        do {
            secretData = try escrowVault.loadSecretInternal()
        } catch {
            return .aborted(.escrowSecretUnavailable)
        }
        let keychainMs = (CACurrentMediaTime() - kcStart) * 1000.0
        defer {
            RecognizeMeSecureMemory.zeroOut(&secretData)
        }

        // Decode UTF-8 directly into per-scalar UTF-16 slices without allocating an immutable Swift `String`,
        // keeping surrogate pairs intact and allowing every byte of secret material to be scrubbed via `memset_s`.
        guard !secretData.isEmpty,
              var characterSlices = Self.decodeUTF8ToPerScalarUTF16(secretData) else {
            return .aborted(.escrowSecretMalformed)
        }
        let expectedSliceCount = characterSlices.count
        defer {
            RecognizeMeSecureMemory.zeroOutNested(&characterSlices)
        }

        let typingStart = CACurrentMediaTime()

        // 5.5. Reveal & clear hidden lock-screen password field before injecting any real password character.
        // On macOS with Touch ID / Apple Watch enabled, `LWDefaultScreenLockUI` initially hides the password
        // text field (`_setPasswordTextFieldHidden: 1`). The first keypress synchronously runs `Prewarm SPS`
        // (5–30+ ms), deactivates Apple Watch AutoUnlock, unhides the field, and calls `setPasswordFieldString:`.
        // Isolating that transition on a benign `"a"` + `kVK_Delete` (with an AX main-thread barrier in between)
        // guarantees password character #1 and #2 are never dropped, overwritten, or reordered.
        var revealedField = false
        if revealPasswordFieldBeforeTyping {
            if let abortReason = checkLiveInjectionSafety() {
                return .aborted(abortReason)
            }
            guard eventPoster.postUnicodeCharacter([0x0061]) else {
                return .aborted(.eventCreationFailed)
            }
            revealedField = true

            if revealFieldSettleNanoseconds > 0 {
                Self.sleepNanoseconds(revealFieldSettleNanoseconds)
            }

            // Synchronous AX check also barriers against `loginwindow`'s main thread completing `keyPressed:`.
            if let abortReason = checkLiveInjectionSafety() {
                return .aborted(abortReason)
            }
            guard eventPoster.postDeleteKey() else {
                return .aborted(.eventCreationFailed)
            }

            if postDeleteSettleNanoseconds > 0 {
                Self.sleepNanoseconds(postDeleteSettleNanoseconds)
            }
        }

        // If Trigger B opened the gate via a single `.keyDown` (e.g. Spacebar or a letter key),
        // `loginwindow` may have inserted 1 character into the focused `NSSecureTextField`.
        // Clear at most that 1 character with a single `kVK_Delete` (silent no-op if already empty).
        var clearedIntentCharacter = false
        if (intentTriggerKeyDownAt != nil || hadIsolatedWakeKeyTap) && (charCountBefore == nil || (charCountBefore ?? 0) > 0) {
            if let abortReason = checkLiveInjectionSafety() {
                return .aborted(abortReason)
            }
            guard eventPoster.postDeleteKey() else {
                return .aborted(.eventCreationFailed)
            }
            clearedIntentCharacter = true

            if postDeleteSettleNanoseconds > 0 {
                Self.sleepNanoseconds(postDeleteSettleNanoseconds)
            }
        }

        // 6. Inject strictly character-by-character, re-verifying focus continuity & clean modifiers before every character!
        for slice in characterSlices {
            if let abortReason = checkLiveInjectionSafety() {
                return .aborted(abortReason)
            }

            guard eventPoster.postUnicodeCharacter(slice) else {
                return .aborted(.eventCreationFailed)
            }

            if interCharacterDelayNanoseconds > 0 {
                Self.sleepNanoseconds(interCharacterDelayNanoseconds)
            }
        }

        if preReturnDelayNanoseconds > 0 {
            Self.sleepNanoseconds(preReturnDelayNanoseconds)
        }

        // Secret-free delivery telemetry: ONLY booleans (`charsIncreased`, `exactDelta`), NEVER values or counts.
        let charCountAfter = focusChecker.focusedFieldCharacterCount()
        let acceptedAny: Bool?
        let matchedDelta: Bool?
        let effectiveCharCountBefore: Int?
        if let before = charCountBefore {
            effectiveCharCountBefore = (clearedIntentCharacter && before > 0) ? (before - 1) : before
        } else {
            effectiveCharCountBefore = nil
        }
        if let before = effectiveCharCountBefore, let after = charCountAfter {
            acceptedAny = (after > before)
            matchedDelta = (after - before) == expectedSliceCount
        } else {
            acceptedAny = nil
            matchedDelta = nil
        }

        // 7. Final focus & modifier verification before pressing Return.
        if let abortReason = checkLiveInjectionSafety() {
            return .aborted(abortReason)
        }

        guard eventPoster.postReturnKey() else {
            return .aborted(.eventCreationFailed)
        }
        let typingMs = (CACurrentMediaTime() - typingStart) * 1000.0

        let diagnostics = PasswordInjectionDiagnostics(
            ownerPID: verifiedOwnerPID,
            postEventAccess: CGPreflightPostEventAccess(),
            lockUIPrepMs: lockUIPrepMs,
            wokeScreenSaver: wokeScreenSaver,
            revealedPasswordField: revealedField,
            keychainMs: keychainMs,
            typingMs: typingMs,
            fieldAcceptedInput: acceptedAny,
            fieldMatchedExpectedDelta: matchedDelta
        )
        return .injected(diagnostics)
    }

    private static func sleepNanoseconds(_ ns: UInt64) {
        guard ns > 0 else { return }
        var req = timespec(
            tv_sec: Int(ns / 1_000_000_000),
            tv_nsec: Int(ns % 1_000_000_000)
        )
        var rem = timespec()
        while nanosleep(&req, &rem) == -1 && errno == EINTR {
            req = rem
        }
    }

    private func checkLiveInjectionSafety() -> PasswordInjectionAbortReason? {
        switch focusChecker.verifyFocusContinuity() {
        case .focusedSecureField:
            break
        case .notFocused(.accessibilityNotTrusted, _):
            return .accessibilityNotTrusted
        case .notFocused(.sessionNotLocked, _):
            return .sessionNotLocked
        case .notFocused:
            return .focusLostDuringInjection
        }

        if !focusChecker.activeInteractiveModifierFlags().isEmpty {
            return .modifiersHeld
        }
        return nil
    }

    private static func decodeUTF8ToPerScalarUTF16(_ data: Data) -> [[UniChar]]? {
        var decoder = UTF8()
        var iterator = data.makeIterator()
        var slices: [[UniChar]] = []
        slices.reserveCapacity(data.count)

        while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar):
                var units: [UniChar] = []
                units.reserveCapacity(2)
                for unit in scalar.utf16 {
                    units.append(unit)
                }
                slices.append(units)
            case .emptyInput:
                return slices.isEmpty ? nil : slices
            case .error:
                RecognizeMeSecureMemory.zeroOutNested(&slices)
                return nil
            }
        }
    }
}
