// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenSessionMonitor.swift
//  RecognizeMe
//
//  Three-channel macOS lock-screen state sensor:
//    1. Distributed notifications: `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`
//    2. Lock-UI notifications: `com.apple.screenLockUIIsShown` / `com.apple.screenLockUIIsHidden`
//    3. Ground-truth calibration: `CGSessionCopyCurrentDictionary()["CGSSessionScreenIsLocked"]`
//
//  Includes lock/unlock debounce timers (`lockDebounce` / `unlockDebounce`) and display-wake
//  recalibration so rapid loginwindow bursts never cause flicker or stale state.
//

import AppKit
import CoreGraphics
import Foundation
import notify
import Synchronization

nonisolated struct LockScreenSessionSnapshot: Equatable, Sendable {
    let isSessionLocked: Bool
    let isLockUIShown: Bool
    let isScreenSaverActive: Bool

    var shouldPresentLockIsland: Bool {
        isSessionLocked || isLockUIShown
    }
}

@MainActor
final class LockScreenSessionMonitor {
    typealias Handler = @MainActor (LockScreenSessionSnapshot) -> Void

    private static let screenIsLockedName = Notification.Name("com.apple.screenIsLocked")
    private static let screenIsUnlockedName = Notification.Name("com.apple.screenIsUnlocked")
    private static let screenLockUIIsShownName = Notification.Name("com.apple.screenLockUIIsShown")
    private static let screenLockUIIsHiddenName = Notification.Name("com.apple.screenLockUIIsHidden")
    private static let screenSaverDidStartName = Notification.Name("com.apple.screensaver.didstart")
    private static let screenSaverDidStopName = Notification.Name("com.apple.screensaver.didstop")

    private let lockDebounceInterval: TimeInterval
    private let unlockDebounceInterval: TimeInterval
    private let sessionLockedProvider: @Sendable () -> Bool
    private let lockUIShowingProvider: @Sendable () -> Bool
    private let screenSaverRunningProvider: @Sendable () -> Bool

    private(set) var snapshot: LockScreenSessionSnapshot
    var onChange: Handler?

    private(set) var isMonitoring = false
    private var isDisplayAsleep = false
    nonisolated(unsafe) private var distributedObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var notifyPushTokens: [Int32] = []
    nonisolated(unsafe) private var debounceWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var followUpRecalibrateWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var calibrationTimer: Timer?
    private var isLockedTimerRunning = false
    /// Monotonic timestamp when `CGSSessionScreenIsLocked` first flipped to `false` while waiting for
    /// `loginwindow` to tear down the Lock UI (`screenLockUIIsShowing -> 0`).
    private var sessionUnlockedSinceMediaTime: CFTimeInterval?

    /// Tighter safety cadence while locked & display-awake so a dropped unlock notification never leaves a lingering panel.
    /// While unlocked or during display sleep, zero periodic timer wakeups occur (Darwin `notifyd` + DNC push instead).
    private static let lockedCalibrationInterval: TimeInterval = 0.25
    private static let lockedCalibrationTolerance: TimeInterval = 0.05
    /// Single bounded retry when a notification arrives slightly ahead of WindowServer state propagation.
    private static let postNotificationRecalibrateDelay: TimeInterval = 0.06
    /// Safety ceiling waiting for `screenLockUIIsShowing` to clear after `CGSSessionScreenIsLocked == false`.
    private static let maxPostUnlockShieldWaitSeconds: TimeInterval = 1.5

    nonisolated private static let screenIsLockedNotifyKey = "com.apple.sessionagent.screenIsLocked"
    nonisolated private static let screenLockUIIsShowingNotifyKey = "com.apple.sessionagent.screenLockUIIsShowing"

    init(
        lockDebounce: TimeInterval = 0.08,
        unlockDebounce: TimeInterval = 0.08,
        deferInitialQuery: Bool = false,
        sessionLockedProvider: @escaping @Sendable () -> Bool = { LockScreenSessionMonitor.queryCGSessionIsLocked() },
        lockUIShowingProvider: @escaping @Sendable () -> Bool = { LockScreenSessionMonitor.queryLockUIIsShowingAssumingLocked() },
        screenSaverRunningProvider: @escaping @Sendable () -> Bool = { LockScreenSessionMonitor.isSystemScreenSaverRunning() }
    ) {
        self.lockDebounceInterval = lockDebounce
        self.unlockDebounceInterval = unlockDebounce
        self.sessionLockedProvider = sessionLockedProvider
        self.lockUIShowingProvider = lockUIShowingProvider
        self.screenSaverRunningProvider = screenSaverRunningProvider
        let initialLocked = deferInitialQuery ? false : sessionLockedProvider()
        let initialUIShown = initialLocked ? lockUIShowingProvider() : false
        self.snapshot = LockScreenSessionSnapshot(
            isSessionLocked: initialLocked,
            isLockUIShown: initialUIShown,
            isScreenSaverActive: false
        )
    }

    deinit {
        debounceWorkItem?.cancel()
        followUpRecalibrateWorkItem?.cancel()
        calibrationTimer?.invalidate()
        for token in notifyPushTokens {
            _ = notify_cancel(token)
        }
        let dnc = DistributedNotificationCenter.default()
        for token in distributedObservers {
            dnc.removeObserver(token)
        }
        let wsnc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsnc.removeObserver(token)
        }
    }

    /// Ground-truth calibration query from the WindowServer session dictionary.
    nonisolated static func queryCGSessionIsLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return false
        }
        if let boolVal = dict["CGSSessionScreenIsLocked"] as? Bool {
            return boolVal
        }
        if let numVal = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            return numVal.boolValue
        }
        return false
    }

    nonisolated private static let cachedNotifyTokens = Mutex<[String: Int32]>([:])

    /// Reads a Darwin `notifyd` boolean state key published by `loginwindow`'s `SessionAgentNotificationCenter`,
    /// reusing a long-lived shared-memory registration token per key to avoid Mach IPC churn during lock polling.
    nonisolated private static func queryNotifyBool(_ name: String) -> Bool? {
        let token: Int32? = cachedNotifyTokens.withLock { tokens in
            if let existing = tokens[name] {
                return existing
            }
            var newToken: Int32 = 0
            guard notify_register_check(name, &newToken) == NOTIFY_STATUS_OK else {
                return nil
            }
            tokens[name] = newToken
            return newToken
        }
        guard let token else { return nil }
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else {
            cachedNotifyTokens.withLock { tokens in
                if tokens[name] == token {
                    _ = notify_cancel(token)
                    tokens.removeValue(forKey: name)
                }
            }
            return nil
        }
        return state != 0
    }

    /// Ground-truth query indicating whether `loginwindow` has raised the Lock UI assuming the caller
    /// already confirmed `CGSSessionScreenIsLocked == true` (avoids redundant WindowServer dictionary IPC).
    nonisolated static func queryLockUIIsShowingAssumingLocked() -> Bool {
        // Only treat `screenLockUIIsShowing == 0` as authoritative when the SessionAgent
        // notify namespace confirms `screenIsLocked == 1` (future-proof fallback if Apple
        // ever renames these keys on a later macOS release).
        if queryNotifyBool(screenIsLockedNotifyKey) == true,
           let uiShowing = queryNotifyBool(screenLockUIIsShowingNotifyKey) {
            return uiShowing
        }
        return true
    }

    /// Ground-truth query indicating whether `loginwindow` has actually raised the Lock UI
    /// (`LWScreenLock startUnlock:` -> `showScreenLock:` completed, `screenLockUIIsShowing == 1`).
    ///
    /// During an idle ScreenSaver lock, `CGSSessionScreenIsLocked` is `true` while
    /// `com.apple.sessionagent.screenLockUIIsShowing` stays `0` until ScreenSaver stops and
    /// `startUnlock:` finishes hiding/clearing the password field and presenting the lock UI.
    nonisolated static func queryLockUIIsShowing() -> Bool {
        guard queryCGSessionIsLocked() else {
            return false
        }
        return queryLockUIIsShowingAssumingLocked()
    }

    /// Checks whether the SIP-protected macOS ScreenSaver host process is currently running.
    nonisolated static func isSystemScreenSaverRunning() -> Bool {
        let bundleIDs = [
            "com.apple.ScreenSaver.Engine",
            "com.apple.ScreenSaver.Engine.legacyScreenSaver",
        ]
        for id in bundleIDs {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: id)
            where !app.isTerminated {
                if let path = app.bundleURL?.path, path.hasPrefix("/System/Library/") {
                    return true
                }
            }
        }
        return false
    }

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true

        let dnc = DistributedNotificationCenter.default()
        let names: [(Notification.Name, @MainActor @Sendable (LockScreenSessionMonitor) -> Void)] = [
            (Self.screenIsLockedName, { $0.handleNotificationLocked(true, uiShown: nil) }),
            (Self.screenIsUnlockedName, { $0.handleNotificationLocked(false, uiShown: nil) }),
            (Self.screenLockUIIsShownName, { $0.handleNotificationLocked(true, uiShown: true) }),
            (Self.screenLockUIIsHiddenName, { $0.handleNotificationLocked(nil, uiShown: false) }),
            (Self.screenSaverDidStartName, { $0.handleScreenSaverChanged(true) }),
            (Self.screenSaverDidStopName, { $0.handleScreenSaverChanged(false) }),
        ]

        for (name, action) in names {
            let token = dnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    action(self)
                }
            }
            distributedObservers.append(token)
        }

        // Darwin `notifyd` push observers for zero-wakeup detection when unlocked.
        for key in [Self.screenIsLockedNotifyKey, Self.screenLockUIIsShowingNotifyKey] {
            var token: Int32 = 0
            let status = notify_register_dispatch(key, &token, .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recalibrateNow()
                }
            }
            if status == NOTIFY_STATUS_OK {
                notifyPushTokens.append(token)
            }
        }

        let wsnc = NSWorkspace.shared.notificationCenter
        let sleepNames: [Notification.Name] = [
            NSWorkspace.screensDidSleepNotification,
            NSWorkspace.willSleepNotification,
        ]
        for name in sleepNames {
            let token = wsnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDisplayAsleep = true
                    self.updateCalibrationTimerCadence(isLocked: self.snapshot.shouldPresentLockIsland)
                }
            }
            workspaceObservers.append(token)
        }

        let wakeNames: [Notification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in wakeNames {
            let token = wsnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.isDisplayAsleep = false
                    self.recalibrateNow()
                    self.updateCalibrationTimerCadence(isLocked: self.snapshot.shouldPresentLockIsland)
                }
            }
            workspaceObservers.append(token)
        }

        isDisplayAsleep = false
        recalibrateNow()
        updateCalibrationTimerCadence(isLocked: snapshot.shouldPresentLockIsland)
    }

    func stop() {
        guard isMonitoring else { return }
        isMonitoring = false
        isDisplayAsleep = false

        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        followUpRecalibrateWorkItem?.cancel()
        followUpRecalibrateWorkItem = nil
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        isLockedTimerRunning = false
        sessionUnlockedSinceMediaTime = nil

        for token in notifyPushTokens {
            _ = notify_cancel(token)
        }
        notifyPushTokens.removeAll()

        let dnc = DistributedNotificationCenter.default()
        for token in distributedObservers {
            dnc.removeObserver(token)
        }
        distributedObservers.removeAll()

        let wsnc = NSWorkspace.shared.notificationCenter
        for token in workspaceObservers {
            wsnc.removeObserver(token)
        }
        workspaceObservers.removeAll()
    }

    /// Checks whether `loginwindow`'s Lock UI (`com.apple.sessionagent.screenLockUIIsShowing`) is still
    /// covering the desktop right after `CGSSessionScreenIsLocked` flips to `false`, bounded by `1.5 s`.
    private func resolvePostUnlockLockUIShowing() -> Bool {
        guard snapshot.isSessionLocked || snapshot.isLockUIShown else {
            sessionUnlockedSinceMediaTime = nil
            return false
        }
        let now = CACurrentMediaTime()
        let unlockedSince = sessionUnlockedSinceMediaTime ?? now
        sessionUnlockedSinceMediaTime = unlockedSince

        guard (now - unlockedSince) < Self.maxPostUnlockShieldWaitSeconds else {
            sessionUnlockedSinceMediaTime = nil
            return false
        }
        if Self.queryNotifyBool(Self.screenLockUIIsShowingNotifyKey) == true {
            return true
        }
        sessionUnlockedSinceMediaTime = nil
        return false
    }

    func recalibrateNow() {
        let locked = sessionLockedProvider()
        let uiShown: Bool
        if locked {
            sessionUnlockedSinceMediaTime = nil
            uiShown = lockUIShowingProvider()
        } else {
            uiShown = resolvePostUnlockLockUIShowing()
        }
        let saverActive: Bool
        if !locked || uiShown {
            saverActive = false
        } else {
            saverActive = snapshot.isScreenSaverActive || screenSaverRunningProvider()
        }
        let next = LockScreenSessionSnapshot(
            isSessionLocked: locked,
            isLockUIShown: uiShown,
            isScreenSaverActive: saverActive
        )
        commitIfChanged(next)
    }

    private func updateCalibrationTimerCadence(isLocked: Bool) {
        let shouldRunTimer = isMonitoring && isLocked && !isDisplayAsleep
        guard shouldRunTimer != isLockedTimerRunning else { return }
        isLockedTimerRunning = shouldRunTimer
        calibrationTimer?.invalidate()
        calibrationTimer = nil

        guard shouldRunTimer else { return }
        let timer = Timer(timeInterval: Self.lockedCalibrationInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recalibrateNow()
            }
        }
        timer.tolerance = Self.lockedCalibrationTolerance
        RunLoop.main.add(timer, forMode: .common)
        calibrationTimer = timer
    }

    // MARK: - Private

    private func handleNotificationLocked(_ lockedOverride: Bool?, uiShown: Bool?) {
        let isLockingEvent = (lockedOverride == true) || (uiShown == true)
        let delay = isLockingEvent ? lockDebounceInterval : unlockDebounceInterval

        let candidateSaver: Bool
        if lockedOverride == false || uiShown == true {
            candidateSaver = false
        } else {
            candidateSaver = snapshot.isScreenSaverActive
        }

        debounceWorkItem?.cancel()
        followUpRecalibrateWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Anchor strictly to WindowServer ground truth so spoofed DistributedNotifications
                // from unprivileged local processes can never force camera startup or lock-island UI.
                let resolvedLocked = self.sessionLockedProvider()

                let resolvedUI: Bool
                if !resolvedLocked {
                    if uiShown == false {
                        self.sessionUnlockedSinceMediaTime = nil
                        resolvedUI = false
                    } else {
                        resolvedUI = self.resolvePostUnlockLockUIShowing()
                    }
                } else {
                    self.sessionUnlockedSinceMediaTime = nil
                    resolvedUI = self.lockUIShowingProvider()
                }
                let resolvedSaver = (resolvedLocked && !resolvedUI)
                    ? (candidateSaver || self.screenSaverRunningProvider())
                    : false
                let finalSnapshot = LockScreenSessionSnapshot(
                    isSessionLocked: resolvedLocked,
                    isLockUIShown: resolvedUI,
                    isScreenSaverActive: resolvedSaver
                )
                self.commitIfChanged(finalSnapshot)

                let needsFollowUp = (isLockingEvent && !resolvedLocked)
                    || (lockedOverride == false && resolvedLocked)
                    || (resolvedLocked && uiShown != nil && resolvedUI != uiShown)
                if needsFollowUp {
                    self.scheduleFollowUpRecalibration()
                }
            }
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func handleScreenSaverChanged(_ active: Bool) {
        let locked = sessionLockedProvider()
        guard locked else {
            if snapshot.isScreenSaverActive {
                recalibrateNow()
            }
            return
        }
        let uiShown = lockUIShowingProvider()
        if active {
            // Only honor screensaver activation while locked when Lock UI is actually down or the
            // system ScreenSaverEngine process is verified running; retry once if notifyd lags.
            guard !uiShown || screenSaverRunningProvider() else {
                scheduleFollowUpRecalibration()
                return
            }
            let next = LockScreenSessionSnapshot(
                isSessionLocked: true,
                isLockUIShown: false,
                isScreenSaverActive: true
            )
            commitIfChanged(next)
        } else {
            let stillSaver = !uiShown && screenSaverRunningProvider()
            let next = LockScreenSessionSnapshot(
                isSessionLocked: true,
                isLockUIShown: uiShown,
                isScreenSaverActive: stillSaver
            )
            commitIfChanged(next)
            if !uiShown {
                scheduleFollowUpRecalibration()
            }
        }
    }

    private func scheduleFollowUpRecalibration() {
        followUpRecalibrateWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.recalibrateNow()
            }
        }
        followUpRecalibrateWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.postNotificationRecalibrateDelay, execute: work)
    }

    private func commitIfChanged(_ next: LockScreenSessionSnapshot) {
        guard next != snapshot else { return }
        snapshot = next
        updateCalibrationTimerCadence(isLocked: next.shouldPresentLockIsland)
        onChange?(next)
    }
}
