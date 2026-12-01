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

    private(set) var snapshot: LockScreenSessionSnapshot
    var onChange: Handler?

    private var isMonitoring = false
    nonisolated(unsafe) private var distributedObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var debounceWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var calibrationTimer: Timer?
    private var calibrationTimerIsLockedCadence: Bool?

    /// Low-power fallback cadence when unlocked (lock events arrive immediately via DistributedNotificationCenter).
    private static let unlockedCalibrationInterval: TimeInterval = 5.0
    private static let unlockedCalibrationTolerance: TimeInterval = 1.5
    /// Tighter safety cadence while locked so a dropped unlock notification never leaves a lingering panel.
    private static let lockedCalibrationInterval: TimeInterval = 0.5
    private static let lockedCalibrationTolerance: TimeInterval = 0.1

    nonisolated private static let screenIsLockedNotifyKey = "com.apple.sessionagent.screenIsLocked"
    nonisolated private static let screenLockUIIsShowingNotifyKey = "com.apple.sessionagent.screenLockUIIsShowing"

    init(
        lockDebounce: TimeInterval = 0.08,
        unlockDebounce: TimeInterval = 0.08,
        deferInitialQuery: Bool = false
    ) {
        self.lockDebounceInterval = lockDebounce
        self.unlockDebounceInterval = unlockDebounce
        let initialLocked = deferInitialQuery ? false : Self.queryCGSessionIsLocked()
        let initialUIShown = initialLocked ? Self.queryLockUIIsShowing() : false
        self.snapshot = LockScreenSessionSnapshot(
            isSessionLocked: initialLocked,
            isLockUIShown: initialUIShown,
            isScreenSaverActive: false
        )
    }

    deinit {
        debounceWorkItem?.cancel()
        calibrationTimer?.invalidate()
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

    /// Reads a Darwin `notifyd` boolean state key published by `loginwindow`'s `SessionAgentNotificationCenter`.
    nonisolated private static func queryNotifyBool(_ name: String) -> Bool? {
        var token: Int32 = 0
        guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else {
            return nil
        }
        defer { _ = notify_cancel(token) }
        var state: UInt64 = 0
        guard notify_get_state(token, &state) == NOTIFY_STATUS_OK else {
            return nil
        }
        return state != 0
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
        // Only treat `screenLockUIIsShowing == 0` as authoritative when the SessionAgent
        // notify namespace confirms `screenIsLocked == 1` (future-proof fallback if Apple
        // ever renames these keys on a later macOS release).
        if queryNotifyBool(screenIsLockedNotifyKey) == true,
           let uiShowing = queryNotifyBool(screenLockUIIsShowingNotifyKey) {
            return uiShowing
        }
        return true
    }

    func start() {
        guard !isMonitoring else { return }
        isMonitoring = true

        let dnc = DistributedNotificationCenter.default()
        let names: [(Notification.Name, (LockScreenSessionMonitor) -> Void)] = [
            (Self.screenIsLockedName, { $0.handleNotificationLocked(true, uiShown: nil) }),
            (Self.screenIsUnlockedName, { $0.handleNotificationLocked(false, uiShown: false) }),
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

        let wsnc = NSWorkspace.shared.notificationCenter
        let wakeNames: [Notification.Name] = [
            NSWorkspace.screensDidWakeNotification,
            NSWorkspace.didWakeNotification,
            NSWorkspace.sessionDidBecomeActiveNotification,
        ]
        for name in wakeNames {
            let token = wsnc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.recalibrateNow()
                }
            }
            workspaceObservers.append(token)
        }

        recalibrateNow()
        updateCalibrationTimerCadence(isLocked: snapshot.shouldPresentLockIsland)
    }

    func stop() {
        guard isMonitoring else { return }
        isMonitoring = false

        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        calibrationTimer?.invalidate()
        calibrationTimer = nil
        calibrationTimerIsLockedCadence = nil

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

    func recalibrateNow() {
        let locked = Self.queryCGSessionIsLocked()
        let uiShown = locked ? Self.queryLockUIIsShowing() : false
        let saverActive: Bool
        if !locked || uiShown {
            saverActive = false
        } else {
            saverActive = snapshot.isScreenSaverActive
        }
        let next = LockScreenSessionSnapshot(
            isSessionLocked: locked,
            isLockUIShown: uiShown,
            isScreenSaverActive: saverActive
        )
        commitIfChanged(next)
    }

    private func updateCalibrationTimerCadence(isLocked: Bool) {
        guard isMonitoring, calibrationTimerIsLockedCadence != isLocked else { return }
        calibrationTimerIsLockedCadence = isLocked
        calibrationTimer?.invalidate()

        let interval = isLocked ? Self.lockedCalibrationInterval : Self.unlockedCalibrationInterval
        let tolerance = isLocked ? Self.lockedCalibrationTolerance : Self.unlockedCalibrationTolerance
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.recalibrateNow()
            }
        }
        timer.tolerance = tolerance
        RunLoop.main.add(timer, forMode: .common)
        calibrationTimer = timer
    }

    // MARK: - Private

    private func handleNotificationLocked(_ lockedOverride: Bool?, uiShown: Bool?) {
        let isLockingEvent = (lockedOverride == true) || (uiShown == true)
        let delay = isLockingEvent ? lockDebounceInterval : unlockDebounceInterval

        let candidateLocked = lockedOverride ?? snapshot.isSessionLocked
        let candidateUI = uiShown ?? snapshot.isLockUIShown
        let candidateSaver: Bool
        if !candidateLocked || uiShown == true {
            candidateSaver = false
        } else {
            candidateSaver = snapshot.isScreenSaverActive
        }

        debounceWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                let calibratedLocked = Self.queryCGSessionIsLocked()
                let resolvedLocked = candidateLocked || calibratedLocked
                let resolvedUI: Bool
                if !resolvedLocked || (lockedOverride == false && !calibratedLocked) {
                    resolvedUI = false
                } else {
                    let calibratedUI = Self.queryLockUIIsShowing()
                    if uiShown == true {
                        resolvedUI = true
                    } else if uiShown == false {
                        resolvedUI = calibratedUI
                    } else {
                        resolvedUI = candidateUI || calibratedUI
                    }
                }
                let resolvedSaver = (resolvedLocked && !resolvedUI) ? candidateSaver : false
                let finalSnapshot = LockScreenSessionSnapshot(
                    isSessionLocked: resolvedLocked,
                    isLockUIShown: resolvedUI,
                    isScreenSaverActive: resolvedSaver
                )
                self.commitIfChanged(finalSnapshot)
            }
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func handleScreenSaverChanged(_ active: Bool) {
        let next = LockScreenSessionSnapshot(
            isSessionLocked: snapshot.isSessionLocked,
            isLockUIShown: active ? false : snapshot.isLockUIShown,
            isScreenSaverActive: active
        )
        commitIfChanged(next)
    }

    private func commitIfChanged(_ next: LockScreenSessionSnapshot) {
        guard next != snapshot else { return }
        snapshot = next
        updateCalibrationTimerCadence(isLocked: next.shouldPresentLockIsland)
        onChange?(next)
    }
}
