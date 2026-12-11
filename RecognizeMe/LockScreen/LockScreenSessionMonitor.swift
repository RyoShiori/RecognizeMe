// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenSessionMonitor.swift
//  RecognizeMe
//
//  Three-channel macOS lock-screen state sensor:
//    1. Distributed notifications: `com.apple.screenIsLocked` / `com.apple.screenIsUnlocked`
//    2. Lock-UI notifications: `com.apple.screenLockUIIsShown` / `com.apple.screenLockUIIsHidden`
//       plus Darwin `notifyd` SessionAgent push keys
//    3. Ground-truth calibration: `CGSessionCopyCurrentDictionary()` (`CGSSessionScreenIsLocked`
//       + `CGSSessionScreenLockedTime` grace-period filtering)
//
//  Includes lock/unlock debounce timers (`lockDebounce` / `unlockDebounce`), non-immediate password
//  grace-period handling (when "Require password after screen saver begins or display is turned off"
//  is not "Immediately"), and display-wake recalibration so rapid loginwindow bursts or pre-lock
//  lid-open wakes never cause flicker or stale lock state.
//

import AppKit
import CoreGraphics
import Foundation
import notify
import Synchronization

nonisolated struct CGSessionLockState: Equatable, Sendable {
    /// Raw `CGSSessionScreenIsLocked` boolean from WindowServer.
    let rawScreenIsLocked: Bool
    /// Raw `CGSSessionScreenLockedTime` Unix epoch seconds written by `-[LWScreenLock setCGScreenLocked]`.
    /// Equals `floor(now)` for immediate/manual locks (or 0 s delay) and `floor(now) + delay`
    /// for non-immediate delayed locks (including `floor(now) + INT_MAX` when set to Never).
    let screenLockedTimeEpoch: TimeInterval?

    static let unlocked = CGSessionLockState(rawScreenIsLocked: false, screenLockedTimeEpoch: nil)
}

nonisolated struct CGSessionLockEvaluation: Equatable, Sendable {
    let isLocked: Bool
    let isLockUIConfirmed: Bool
    let isInGracePeriod: Bool
    /// When `isInGracePeriod == true`, the `CGSSessionScreenLockedTime` epoch that triggered deferral.
    let graceLockTimeEpoch: TimeInterval?
}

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
    private let sessionLockStateProvider: @Sendable () -> CGSessionLockState
    private let lockUIShowingProvider: @Sendable () -> Bool
    private let confirmedLockUIShowingProvider: @Sendable () -> Bool
    private let screenSaverRunningProvider: @Sendable () -> Bool
    private let wallClockEpochProvider: @Sendable () -> TimeInterval

    private(set) var snapshot: LockScreenSessionSnapshot
    var onChange: Handler?

    private(set) var isMonitoring = false
    private var isDisplayAsleep = false
    nonisolated(unsafe) private var distributedObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var workspaceObservers: [NSObjectProtocol] = []
    nonisolated(unsafe) private var notifyPushTokens: [Int32] = []
    nonisolated(unsafe) private var debounceWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var followUpRecalibrateWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var graceExpiryWorkItem: DispatchWorkItem?
    nonisolated(unsafe) private var calibrationTimer: Timer?
    private var isLockedTimerRunning = false
    /// Monotonic timestamp when `CGSSessionScreenIsLocked` first flipped to `false` while waiting for
    /// `loginwindow` to tear down the Lock UI (`screenLockUIIsShowing -> 0`).
    private var sessionUnlockedSinceMediaTime: CFTimeInterval?
    /// Scheduled `CGSSessionScreenLockedTime` observed while strictly in the future (or during a
    /// wake-boundary deferral), proving the active `startScreenLock:` session is non-immediate.
    private var pendingGraceLockTimeEpoch: TimeInterval?
    private var scheduledGraceTargetEpoch: TimeInterval?

    /// Tighter safety cadence while locked & display-awake so a dropped unlock notification never leaves a lingering panel.
    /// While unlocked or during display sleep, zero periodic timer wakeups occur (Darwin `notifyd` + DNC push instead).
    private static let lockedCalibrationInterval: TimeInterval = 0.25
    private static let lockedCalibrationTolerance: TimeInterval = 0.05
    /// Single bounded retry when a notification arrives slightly ahead of WindowServer state propagation.
    private static let postNotificationRecalibrateDelay: TimeInterval = 0.06
    /// Safety ceiling waiting for `screenLockUIIsShowing` to clear after `CGSSessionScreenIsLocked == false`.
    private static let maxPostUnlockShieldWaitSeconds: TimeInterval = 1.5
    /// `-[LWScreenLock setCGScreenLocked]` truncates `gettimeofday().tv_usec` before adding
    /// `_preferredScreenLockDelay`, so `CGSSessionScreenLockedTime` can precede actual Keybag lock
    /// by up to ~1.0 s. Applied only for delayed locks while `screenLockUIIsShowing == 0`.
    nonisolated static let delayedLockBoundarySlackSeconds: TimeInterval = 1.0
    /// Upper bound for scheduling a one-shot grace-expiry timer on an awake display (covers macOS's
    /// 8-hour maximum finite delay while skipping `INT_MAX` / "Never").
    private static let maxGraceExpiryScheduleSeconds: TimeInterval = 86_400.0
    private static let graceExpiryTimerCushionSeconds: TimeInterval = 0.05

    nonisolated private static let screenIsLockedNotifyKey = "com.apple.sessionagent.screenIsLocked"
    nonisolated private static let screenIsUnlockedNotifyKey = "com.apple.sessionagent.screenIsUnlocked"
    nonisolated private static let screenLockUIIsShownNotifyKey = "com.apple.sessionagent.screenLockUIIsShown"
    nonisolated private static let screenLockUIIsHiddenNotifyKey = "com.apple.sessionagent.screenLockUIIsHidden"
    nonisolated private static let screenLockUIIsShowingNotifyKey = "com.apple.sessionagent.screenLockUIIsShowing"

    init(
        lockDebounce: TimeInterval = 0.08,
        unlockDebounce: TimeInterval = 0.08,
        deferInitialQuery: Bool = false,
        sessionLockedProvider: (@Sendable () -> Bool)? = nil,
        sessionLockStateProvider: (@Sendable () -> CGSessionLockState)? = nil,
        lockUIShowingProvider: (@Sendable () -> Bool)? = nil,
        confirmedLockUIShowingProvider: (@Sendable () -> Bool)? = nil,
        screenSaverRunningProvider: @escaping @Sendable () -> Bool = { LockScreenSessionMonitor.isSystemScreenSaverRunning() },
        wallClockEpochProvider: @escaping @Sendable () -> TimeInterval = { Date().timeIntervalSince1970 }
    ) {
        self.lockDebounceInterval = lockDebounce
        self.unlockDebounceInterval = unlockDebounce
        let resolvedStateProvider: @Sendable () -> CGSessionLockState
        if let sessionLockStateProvider {
            resolvedStateProvider = sessionLockStateProvider
        } else if let sessionLockedProvider {
            resolvedStateProvider = {
                CGSessionLockState(rawScreenIsLocked: sessionLockedProvider(), screenLockedTimeEpoch: nil)
            }
        } else {
            resolvedStateProvider = { LockScreenSessionMonitor.queryCGSessionLockState() }
        }
        let resolvedLockUIProvider = lockUIShowingProvider ?? { LockScreenSessionMonitor.queryLockUIIsShowingAssumingLocked() }
        let resolvedConfirmedUIProvider = confirmedLockUIShowingProvider
            ?? lockUIShowingProvider
            ?? { LockScreenSessionMonitor.queryConfirmedLockUIIsShowing() }
        self.sessionLockStateProvider = resolvedStateProvider
        self.lockUIShowingProvider = resolvedLockUIProvider
        self.confirmedLockUIShowingProvider = resolvedConfirmedUIProvider
        self.screenSaverRunningProvider = screenSaverRunningProvider
        self.wallClockEpochProvider = wallClockEpochProvider

        let initialLocked: Bool
        let initialUIShown: Bool
        if deferInitialQuery {
            initialLocked = false
            initialUIShown = false
        } else {
            let evaluation = Self.evaluateSessionLock(
                state: resolvedStateProvider(),
                nowEpoch: wallClockEpochProvider(),
                confirmedLockUIShowing: resolvedConfirmedUIProvider
            )
            self.pendingGraceLockTimeEpoch = evaluation.graceLockTimeEpoch
            initialLocked = evaluation.isLocked
            initialUIShown = initialLocked ? (evaluation.isLockUIConfirmed || resolvedLockUIProvider()) : false
        }
        self.snapshot = LockScreenSessionSnapshot(
            isSessionLocked: initialLocked,
            isLockUIShown: initialUIShown,
            isScreenSaverActive: false
        )
    }

    deinit {
        debounceWorkItem?.cancel()
        followUpRecalibrateWorkItem?.cancel()
        graceExpiryWorkItem?.cancel()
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

    /// Reads the raw WindowServer lock flag and scheduled lock epoch from `CGSessionCopyCurrentDictionary()`.
    nonisolated static func queryCGSessionLockState() -> CGSessionLockState {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else {
            return .unlocked
        }
        let rawLocked: Bool
        if let boolVal = dict["CGSSessionScreenIsLocked"] as? Bool {
            rawLocked = boolVal
        } else if let numVal = dict["CGSSessionScreenIsLocked"] as? NSNumber {
            rawLocked = numVal.boolValue
        } else {
            rawLocked = false
        }
        guard rawLocked else {
            return .unlocked
        }
        let lockedTimeEpoch: TimeInterval?
        if let numVal = dict["CGSSessionScreenLockedTime"] as? NSNumber {
            lockedTimeEpoch = numVal.doubleValue
        } else if let dblVal = dict["CGSSessionScreenLockedTime"] as? Double {
            lockedTimeEpoch = dblVal
        } else if let int64Val = dict["CGSSessionScreenLockedTime"] as? Int64 {
            lockedTimeEpoch = TimeInterval(int64Val)
        } else if let intVal = dict["CGSSessionScreenLockedTime"] as? Int {
            lockedTimeEpoch = TimeInterval(intVal)
        } else {
            lockedTimeEpoch = nil
        }
        return CGSessionLockState(rawScreenIsLocked: true, screenLockedTimeEpoch: lockedTimeEpoch)
    }

    /// Pure single-source-of-truth evaluation distinguishing a genuinely locked session from macOS's
    /// non-immediate password grace period (`CGSSessionScreenIsLocked == true` while
    /// `CGSSessionScreenLockedTime > now` and `loginwindow` has not raised the Lock UI).
    nonisolated static func evaluateSessionLock(
        state: CGSessionLockState,
        nowEpoch: TimeInterval,
        confirmedLockUIShowing: () -> Bool,
        graceBoundarySlackSeconds: TimeInterval = 0.0
    ) -> CGSessionLockEvaluation {
        guard state.rawScreenIsLocked else {
            return CGSessionLockEvaluation(
                isLocked: false,
                isLockUIConfirmed: false,
                isInGracePeriod: false,
                graceLockTimeEpoch: nil
            )
        }
        // Authoritative override: if `loginwindow` has already raised Lock UI (`screenLockUIIsShowing == 1`),
        // the session is genuinely locked regardless of wall-clock skew / NTP adjustments or grace escalation.
        if confirmedLockUIShowing() {
            return CGSessionLockEvaluation(
                isLocked: true,
                isLockUIConfirmed: true,
                isInGracePeriod: false,
                graceLockTimeEpoch: nil
            )
        }
        if let lockedTimeEpoch = state.screenLockedTimeEpoch,
           lockedTimeEpoch.isFinite,
           nowEpoch < (lockedTimeEpoch + max(0.0, graceBoundarySlackSeconds)) {
            return CGSessionLockEvaluation(
                isLocked: false,
                isLockUIConfirmed: false,
                isInGracePeriod: true,
                graceLockTimeEpoch: lockedTimeEpoch
            )
        }
        return CGSessionLockEvaluation(
            isLocked: true,
            isLockUIConfirmed: false,
            isInGracePeriod: false,
            graceLockTimeEpoch: nil
        )
    }

    nonisolated static func evaluateSessionLocked(
        state: CGSessionLockState,
        nowEpoch: TimeInterval,
        confirmedLockUIShowing: () -> Bool,
        graceBoundarySlackSeconds: TimeInterval = 0.0
    ) -> Bool {
        evaluateSessionLock(
            state: state,
            nowEpoch: nowEpoch,
            confirmedLockUIShowing: confirmedLockUIShowing,
            graceBoundarySlackSeconds: graceBoundarySlackSeconds
        ).isLocked
    }

    /// Ground-truth calibration query from the WindowServer session dictionary.
    /// Returns `false` during macOS's non-immediate password grace period (when display sleep or
    /// screensaver has begun, `CGSSessionScreenLockedTime` is still in the future, and Lock UI is down).
    nonisolated static func queryCGSessionIsLocked() -> Bool {
        evaluateSessionLock(
            state: queryCGSessionLockState(),
            nowEpoch: Date().timeIntervalSince1970,
            confirmedLockUIShowing: { queryConfirmedLockUIIsShowing() }
        ).isLocked
    }

    /// Startup recovery can run before notification observers have been installed.
    var isCurrentlyLocked: Bool {
        Self.evaluateSessionLock(
            state: sessionLockStateProvider(), nowEpoch: wallClockEpochProvider(),
            confirmedLockUIShowing: confirmedLockUIShowingProvider
        ).isLocked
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

    /// Returns `true` strictly when `loginwindow`'s `SessionAgentNotificationCenter` positively confirms
    /// `com.apple.sessionagent.screenLockUIIsShowing == 1` (never falls back to `true` when unavailable).
    nonisolated static func queryConfirmedLockUIIsShowing() -> Bool {
        queryNotifyBool(screenLockUIIsShowingNotifyKey) == true
    }

    /// Ground-truth query indicating whether `loginwindow` has raised the Lock UI assuming the caller
    /// already confirmed the session is genuinely locked (avoids redundant WindowServer dictionary IPC).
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
        let evaluation = evaluateSessionLock(
            state: queryCGSessionLockState(),
            nowEpoch: Date().timeIntervalSince1970,
            confirmedLockUIShowing: { queryConfirmedLockUIIsShowing() }
        )
        guard evaluation.isLocked else {
            return false
        }
        return evaluation.isLockUIConfirmed || queryLockUIIsShowingAssumingLocked()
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

        // Darwin `notifyd` push observers for zero-wakeup detection when unlocked and instant
        // Lock UI visibility transitions (`screenLockUIIsShown` / `screenLockUIIsHidden` / `screenIsUnlocked`).
        // Note: `screenLockUIIsShowing` is state-only (`notify_set_state`, never `notify_post`), so only
        // the four keys actually posted by `loginwindow`'s `SessionAgentNotificationCenter` are registered.
        let pushKeys = [
            Self.screenIsLockedNotifyKey,
            Self.screenIsUnlockedNotifyKey,
            Self.screenLockUIIsShownNotifyKey,
            Self.screenLockUIIsHiddenNotifyKey,
        ]
        for key in pushKeys {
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
                    self.cancelGraceExpiryTimer()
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
                    if name == NSWorkspace.didWakeNotification,
                       self.isDisplayAsleep,
                       CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
                        // Ignore Dark Wake while display remains powered off.
                        return
                    }
                    self.recalibrateForWake()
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
        clearPendingGraceState()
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
        if confirmedLockUIShowingProvider() {
            return true
        }
        sessionUnlockedSinceMediaTime = nil
        return false
    }

    private func resolveSessionLockedNow(deferBoundaryOnWake: Bool = false) -> CGSessionLockEvaluation {
        let state = sessionLockStateProvider()
        let nowEpoch = wallClockEpochProvider()
        let matchesRecordedGrace: Bool = {
            guard let recorded = pendingGraceLockTimeEpoch,
                  let lockedTime = state.screenLockedTimeEpoch else {
                return false
            }
            return abs(recorded - lockedTime) < 0.5
        }()
        // Apply the `<= 1.0 s` `tv_usec` truncation boundary slack only when this session was already
        // seen in its pre-lock grace period or on wake from an unlocked state (fast lid-close sleep).
        let boundarySlack = (matchesRecordedGrace || (deferBoundaryOnWake && !snapshot.isSessionLocked))
            ? Self.delayedLockBoundarySlackSeconds
            : 0.0
        let evaluation = Self.evaluateSessionLock(
            state: state,
            nowEpoch: nowEpoch,
            confirmedLockUIShowing: confirmedLockUIShowingProvider,
            graceBoundarySlackSeconds: boundarySlack
        )

        if let graceEpoch = evaluation.graceLockTimeEpoch {
            pendingGraceLockTimeEpoch = graceEpoch
            scheduleGraceExpiryRecalibrationIfNeeded(
                targetEpoch: graceEpoch + Self.delayedLockBoundarySlackSeconds,
                nowEpoch: nowEpoch
            )
        } else {
            clearPendingGraceState()
        }
        return evaluation
    }

    private func cancelGraceExpiryTimer() {
        graceExpiryWorkItem?.cancel()
        graceExpiryWorkItem = nil
        scheduledGraceTargetEpoch = nil
    }

    private func clearPendingGraceState() {
        pendingGraceLockTimeEpoch = nil
        cancelGraceExpiryTimer()
    }

    private func scheduleGraceExpiryRecalibrationIfNeeded(targetEpoch: TimeInterval, nowEpoch: TimeInterval) {
        guard isMonitoring, !isDisplayAsleep else {
            cancelGraceExpiryTimer()
            return
        }
        let remaining = targetEpoch - nowEpoch
        guard remaining > 0.0, remaining <= Self.maxGraceExpiryScheduleSeconds else {
            cancelGraceExpiryTimer()
            return
        }
        if let scheduled = scheduledGraceTargetEpoch, abs(scheduled - targetEpoch) < 0.05, graceExpiryWorkItem != nil {
            return
        }
        cancelGraceExpiryTimer()
        scheduledGraceTargetEpoch = targetEpoch
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.graceExpiryWorkItem = nil
                self.scheduledGraceTargetEpoch = nil
                self.recalibrateNow()
            }
        }
        graceExpiryWorkItem = work
        let delayMs = max(20, Int(ceil((remaining + Self.graceExpiryTimerCushionSeconds) * 1000.0)))
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(delayMs), execute: work)
    }

    func recalibrateNow() {
        recalibrateNow(fromWake: false)
    }

    /// Synchronous display/system wake recalibration shared by `LockScreenUnlockAgent` so wake
    /// handling never bypasses non-immediate grace-period or `tv_usec` boundary filtering.
    func recalibrateForWake() {
        isDisplayAsleep = false
        recalibrateNow(fromWake: true)
        updateCalibrationTimerCadence(isLocked: snapshot.shouldPresentLockIsland)
    }

    private func buildSnapshot(
        from evaluation: CGSessionLockEvaluation,
        uiShownOverride: Bool? = nil,
        candidateScreenSaver: Bool
    ) -> LockScreenSessionSnapshot {
        let locked = evaluation.isLocked
        let uiShown: Bool
        if !locked {
            if uiShownOverride == false {
                sessionUnlockedSinceMediaTime = nil
                uiShown = false
            } else {
                uiShown = resolvePostUnlockLockUIShowing()
            }
        } else {
            sessionUnlockedSinceMediaTime = nil
            uiShown = evaluation.isLockUIConfirmed || lockUIShowingProvider()
        }
        let saverActive = (locked && !uiShown)
            ? (candidateScreenSaver || screenSaverRunningProvider())
            : false
        return LockScreenSessionSnapshot(
            isSessionLocked: locked,
            isLockUIShown: uiShown,
            isScreenSaverActive: saverActive
        )
    }

    private func recalibrateNow(fromWake: Bool) {
        let evaluation = resolveSessionLockedNow(deferBoundaryOnWake: fromWake)
        let next = buildSnapshot(
            from: evaluation,
            candidateScreenSaver: snapshot.isScreenSaverActive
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
                // Anchor strictly to WindowServer ground truth (+ grace-period check) so spoofed
                // DistributedNotifications or non-immediate password grace windows can never force
                // camera startup or lock-island UI.
                let evaluation = self.resolveSessionLockedNow()
                let finalSnapshot = self.buildSnapshot(
                    from: evaluation,
                    uiShownOverride: uiShown,
                    candidateScreenSaver: candidateSaver
                )
                self.commitIfChanged(finalSnapshot)

                let needsFollowUp = (isLockingEvent && !finalSnapshot.isSessionLocked && (!evaluation.isInGracePeriod || uiShown == true))
                    || (lockedOverride == false && finalSnapshot.isSessionLocked)
                    || (finalSnapshot.isSessionLocked && uiShown != nil && finalSnapshot.isLockUIShown != uiShown)
                if needsFollowUp {
                    self.scheduleFollowUpRecalibration()
                }
            }
        }
        debounceWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func handleScreenSaverChanged(_ active: Bool) {
        let resolution = resolveSessionLockedNow()
        guard resolution.isLocked else {
            if snapshot.isScreenSaverActive {
                recalibrateNow()
            }
            return
        }
        let uiShown = resolution.isLockUIConfirmed || lockUIShowingProvider()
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
