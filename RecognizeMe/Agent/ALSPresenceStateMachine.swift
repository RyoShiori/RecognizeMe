// SPDX-License-Identifier: GPL-3.0-only
//
//  ALSPresenceStateMachine.swift
//  RecognizeMe
//
//  Pure, deterministic, non-ML human presence state machine driven strictly by read-only
//  Apple Silicon Ambient Light Sensor (ALS) CIE 1931 XYZ readings (`IOHIDServiceClientCopyEvent`,
//  event type 12, fields 7-9).
//
//  Design goals:
//    - Zero camera activation while monitoring for presence changes.
//    - Permissive recall-first detection: any sustained illuminance/colorimetry change beyond the
//      sensor noise band (human arrival, pass-by, curtain pull, room light switching) is reported as
//      presence (`sitDownConfirmed`) so a real person is never missed; identity and unlock remain
//      strictly decided by face verification (`AuthenticationSession`).
//    - When no face engages within the agent's verification window, the agent parks the camera and
//      re-anchors the ALS baseline (`reanchorAbsentAfterInteractionSession`) to the current light.
//    - Preserves post-manual-lock departure tracking (`presentAtLockOnset`) to prevent immediate
//      self-unlock, and tracks presence interruption -> resumption gaps (`resumedAfterInterruptionSeconds`).
//    - Isolates self-illumination transients while Lock-Screen Edge Light is active.
//    - Degrades explicitly to `.uncertain` / `.unavailable` on sensor saturation/invalid readings or
//      repeated hardware read failures so the lock-screen agent can fall back to interaction-only wake.
//

import Foundation

// MARK: - Normalized CIE XYZ Tristimulus Sample

nonisolated struct ALSTristimulusSample: Equatable, Sendable {
    let timestamp: TimeInterval
    let lux: Double
    let cieX: Double
    let cieY: Double
    let cieZ: Double
    let colorTemperatureKelvin: Double?
    let hasColorimetry: Bool

    /// CIE 1931 chromaticity `(x, y)` strictly when `X + Y + Z >= 0.05` (above dark noise floor).
    var chromaticityX: Double? {
        let sum = cieX + cieY + cieZ
        guard hasColorimetry, sum >= 0.05 else { return nil }
        return cieX / sum
    }

    var chromaticityY: Double? {
        let sum = cieX + cieY + cieZ
        guard hasColorimetry, sum >= 0.05 else { return nil }
        return cieY / sum
    }

    /// Blue-to-photopic ratio `Z / max(Y, 0.05)` capturing 6500K display reflection vs warm ambient light.
    var blueRatioZOverY: Double? {
        guard hasColorimetry, (cieY + cieZ) >= 0.05 else { return nil }
        return cieZ / max(cieY, 0.05)
    }

    init(
        timestamp: TimeInterval,
        lux: Double,
        cieX: Double,
        cieY: Double,
        cieZ: Double,
        colorTemperatureKelvin: Double? = nil,
        hasColorimetry: Bool = true
    ) {
        self.timestamp = timestamp
        self.lux = lux
        self.cieX = cieX
        self.cieY = cieY
        self.cieZ = cieZ
        self.colorTemperatureKelvin = colorTemperatureKelvin
        self.hasColorimetry = hasColorimetry
    }

    init(reading: ALSReading, timestamp: TimeInterval) {
        let safeLux = (reading.lux.isFinite && reading.lux >= 0.0) ? reading.lux : 0.0
        if let x = reading.cieX, let y = reading.cieYLux, let z = reading.cieZ,
           x.isFinite, y.isFinite, z.isFinite, x >= 0.0, y >= 0.0, z >= 0.0 {
            self.timestamp = timestamp
            self.lux = safeLux
            self.cieX = x
            self.cieY = y
            self.cieZ = z
            self.colorTemperatureKelvin = reading.colorTemperatureKelvin
            self.hasColorimetry = true
        } else {
            // Neutral D65 fallback tristimulus when sensor only provides scalar lux.
            self.timestamp = timestamp
            self.lux = safeLux
            self.cieX = safeLux * 0.95047
            self.cieY = safeLux
            self.cieZ = safeLux * 1.08883
            self.colorTemperatureKelvin = reading.colorTemperatureKelvin
            self.hasColorimetry = false
        }
    }

    func blended(toward other: ALSTristimulusSample, alpha: Double) -> ALSTristimulusSample {
        let a = max(0.0, min(1.0, alpha))
        let inv = 1.0 - a
        let blendedCCT: Double?
        if let c1 = colorTemperatureKelvin, let c2 = other.colorTemperatureKelvin {
            blendedCCT = c1 * inv + c2 * a
        } else {
            blendedCCT = other.colorTemperatureKelvin ?? colorTemperatureKelvin
        }
        return ALSTristimulusSample(
            timestamp: other.timestamp,
            lux: lux * inv + other.lux * a,
            cieX: cieX * inv + other.cieX * a,
            cieY: cieY * inv + other.cieY * a,
            cieZ: cieZ * inv + other.cieZ * a,
            colorTemperatureKelvin: blendedCCT,
            hasColorimetry: hasColorimetry && other.hasColorimetry
        )
    }

    static func chromaticityDistance(_ lhs: ALSTristimulusSample, _ rhs: ALSTristimulusSample) -> Double {
        guard let lx = lhs.chromaticityX, let ly = lhs.chromaticityY,
              let rx = rhs.chromaticityX, let ry = rhs.chromaticityY else {
            return 0.0
        }
        let dx = lx - rx
        let dy = ly - ry
        return (dx * dx + dy * dy).squareRoot()
    }
}

// MARK: - Configuration, States, and Output Events

nonisolated struct ALSPresenceConfiguration: Equatable, Sendable {
    /// Post-manual-lock continuous absence window before a returning person unlocks (aligned with unlock gate).
    var absenceThresholdSeconds: TimeInterval = LockScreenUnlockGateDefaults.absenceThresholdSeconds
    /// Minimum time an excursion must persist before it counts as presence (≈ two distinct ADC frames on
    /// AppleSPUVD6286's ~200 ms cadence): rejects single-frame glitches while still catching brisk walk-bys.
    var changeConfirmDwellSeconds: TimeInterval = 0.20
    /// Minimum sustained return-to-baseline duration required to confirm departure and shut off camera.
    var leaveConfirmDwellSeconds: TimeInterval = 1.10
    /// Boundary separating lit-room occlusion physics (>= 8 lx) from dark-room screen-backscatter physics (< 8 lx).
    var litRoomThresholdLux: Double = 8.0
    /// Minimum relative illuminance change (either direction) in lit rooms treated as presence (0.4%).
    /// Real AppleSPUVD6286 capture 2026-12-19 @550 lx: empty-room noise <= 0.16%, seated micro-motion <= 0.28%,
    /// pass-by dips 0.46-0.58%, seated-vs-away 0.8-2.0%.
    var minRelativeChangeLit: Double = 0.004
    /// Absolute floor for lit-room changes (filters ADC jitter in dim lit rooms).
    var minAbsoluteChangeLitLux: Double = 1.0
    /// Relative stationary band for lit-room baseline drift tracking / return-to-baseline (0.25%);
    /// must stay strictly below `minRelativeChangeLit`.
    var litStationaryRelativeTolerance: Double = 0.0025
    /// Minimum CIE Y or CIE Z change (either direction) in dark rooms (< 8 lx) treated as presence.
    var darkRoomMinDeltaLux: Double = 0.12
    var darkRoomMinDeltaZ: Double = 0.10
    /// Slow EMA factor for empty-desk baseline drift tracking strictly while stationary.
    var baselineDriftEMAAlpha: Double = 0.02
    /// Post-Edge-Light extinguish settle period before trusting ALS baselines again.
    var postSelfIlluminationSettleSeconds: TimeInterval = 0.60
    /// Upper ceiling above which ALS readings are considered saturated / unreliable.
    var saturationCeilingLux: Double = 180_000.0
    /// Consecutive nil/invalid hardware reads before transitioning to `.unavailable`.
    var maxConsecutiveReadFailures: Int = 4

    init() {}
}

nonisolated enum ALSPresenceState: Equatable, Sendable {
    case inactive
    case presentAtLockOnset(
        anchor: ALSTristimulusSample,
        departureCandidateSince: TimeInterval?
    )
    case absent(
        emptyBaseline: ALSTristimulusSample,
        hadPriorPresenceInCycle: Bool,
        absentSince: TimeInterval
    )
    case candidateChange(
        emptyBaseline: ALSTristimulusSample,
        onsetTime: TimeInterval,
        hadPriorPresenceInCycle: Bool,
        absentSince: TimeInterval
    )
    case present(
        occupiedAnchor: ALSTristimulusSample,
        emptyBaseline: ALSTristimulusSample?,
        enteredAt: TimeInterval,
        leaveCandidateSince: TimeInterval?
    )
    case uncertain(reason: String)
    case unavailable(reason: String)
}

nonisolated enum ALSPresenceEvent: Equatable, Sendable {
    case none
    case postLockDepartureConfirmed(emptyBaselineLux: Double, elapsedAbsenceSeconds: Double)
    /// Presence change confirmed (arrival, pass-by, or ambient change; permissive recall-first detection).
    case sitDownConfirmed(
        baselineLux: Double,
        currentLux: Double,
        relativeDeltaY: Double,
        chromaticityShift: Double,
        resumedAfterInterruptionSeconds: TimeInterval?
    )
    case sustainedPresence
    case departureConfirmed(
        occupiedLux: Double,
        restoredBaselineLux: Double,
        dwellSeconds: TimeInterval
    )
    case degradedToUncertain(reason: String)
    case degradedToUnavailable(reason: String)
}

// MARK: - Pure Deterministic ALS Presence State Machine

nonisolated struct ALSPresenceStateMachine: Equatable, Sendable {
    let configuration: ALSPresenceConfiguration
    private(set) var state: ALSPresenceState = .inactive
    private(set) var cycleStartTime: TimeInterval?
    private(set) var lastSample: ALSTristimulusSample?
    private(set) var presenceResumptionCount: Int = 0
    private(set) var isSelfIlluminationActive: Bool = false

    private var selfIlluminationClearedAt: TimeInterval = -.infinity
    private var consecutiveReadFailures: Int = 0
    private var consecutiveAnomalousSamples: Int = 0

    init(configuration: ALSPresenceConfiguration = ALSPresenceConfiguration()) {
        self.configuration = configuration
    }

    /// `true` while ALS presence sensing is actively governing camera lifecycle without fallback timeout.
    var isConfidentMode: Bool {
        switch state {
        case .presentAtLockOnset, .absent, .candidateChange, .present:
            return true
        case .inactive, .uncertain, .unavailable:
            return false
        }
    }

    var isCurrentlyPresent: Bool {
        if case .present = state { return true }
        return false
    }

    var isCurrentlyAbsentOrCandidate: Bool {
        switch state {
        case .absent, .candidateChange, .presentAtLockOnset:
            return true
        default:
            return false
        }
    }

    var stateLabel: String {
        switch state {
        case .inactive: return "inactive"
        case .presentAtLockOnset: return "presentAtLockOnset"
        case .absent: return "absent"
        case .candidateChange: return "candidateChange"
        case .present: return "present"
        case .uncertain: return "uncertain"
        case .unavailable: return "unavailable"
        }
    }

    mutating func reset() {
        state = .inactive
        cycleStartTime = nil
        lastSample = nil
        presenceResumptionCount = 0
        isSelfIlluminationActive = false
        selfIlluminationClearedAt = -.infinity
        consecutiveReadFailures = 0
        consecutiveAnomalousSamples = 0
    }

    mutating func beginCycle(
        timestamp: TimeInterval,
        initialReading: ALSReading?,
        entryMode: LockScreenUnlockGateEntryMode,
        userPresentAtLockOnset: Bool
    ) {
        reset()
        cycleStartTime = timestamp

        guard let reading = initialReading else {
            state = .unavailable(reason: "initial_read_nil")
            return
        }
        guard reading.lux.isFinite, reading.lux >= 0.0, reading.lux < configuration.saturationCeilingLux else {
            state = .uncertain(reason: "initial_reading_saturated_or_invalid")
            return
        }

        let sample = ALSTristimulusSample(reading: reading, timestamp: timestamp)
        lastSample = sample

        switch entryMode {
        case .wakePassthrough, .gateDisabled:
            state = .presentAtLockOnset(
                anchor: sample,
                departureCandidateSince: nil
            )
        case .strictObservation:
            if userPresentAtLockOnset {
                state = .presentAtLockOnset(
                    anchor: sample,
                    departureCandidateSince: nil
                )
            } else {
                state = .absent(
                    emptyBaseline: sample,
                    hadPriorPresenceInCycle: false,
                    absentSince: timestamp
                )
            }
        }
    }

    /// Freezes ALS baseline/departure classification while Lock-Screen Edge Light illuminates the display.
    mutating func setSelfIlluminationActive(_ active: Bool, timestamp: TimeInterval) {
        if active {
            isSelfIlluminationActive = true
        } else if isSelfIlluminationActive {
            isSelfIlluminationActive = false
            selfIlluminationClearedAt = timestamp
        }
    }

    /// Re-anchors the unoccupied baseline after a camera session finishes without an engaged face.
    mutating func reanchorAbsentAfterInteractionSession(
        reading: ALSReading?,
        timestamp: TimeInterval
    ) {
        guard isConfidentMode else { return }
        let hadPrior: Bool
        switch state {
        case .present, .presentAtLockOnset:
            hadPrior = true
        case .absent(_, let prior, _), .candidateChange(_, _, let prior, _):
            hadPrior = prior
        case .inactive, .uncertain, .unavailable:
            hadPrior = false
        }

        let anchor: ALSTristimulusSample
        if let reading, reading.lux.isFinite, reading.lux >= 0.0 {
            anchor = ALSTristimulusSample(reading: reading, timestamp: timestamp)
            lastSample = anchor
        } else if let existing = lastSample {
            anchor = existing
        } else {
            state = .unavailable(reason: "reanchor_no_reading")
            return
        }

        state = .absent(
            emptyBaseline: anchor,
            hadPriorPresenceInCycle: hadPrior,
            absentSince: timestamp
        )
    }

    /// Vetoes a departure transition when active face engagement or Edge Light confirms the user is still present.
    mutating func vetoDeparture(
        reading: ALSReading?,
        timestamp: TimeInterval
    ) {
        guard isConfidentMode else { return }

        let occupied: ALSTristimulusSample
        if let reading, reading.lux.isFinite, reading.lux >= 0.0 {
            occupied = ALSTristimulusSample(reading: reading, timestamp: timestamp)
            lastSample = occupied
        } else if let existing = lastSample {
            occupied = existing
        } else {
            return
        }

        state = .present(
            occupiedAnchor: occupied,
            emptyBaseline: nil,
            enteredAt: timestamp,
            leaveCandidateSince: nil
        )
    }

    /// Records a failed hardware poll (`nil` reading) and degrades cleanly after `maxConsecutiveReadFailures`.
    @discardableResult
    mutating func ingestReadFailure(reason: String, timestamp: TimeInterval) -> ALSPresenceEvent {
        guard isConfidentMode else { return .none }
        consecutiveReadFailures += 1
        if consecutiveReadFailures >= configuration.maxConsecutiveReadFailures {
            state = .unavailable(reason: reason)
            return .degradedToUnavailable(reason: reason)
        }
        return .none
    }

    /// Evaluates one live ALS sample at monotonic `timestamp`.
    @discardableResult
    mutating func ingest(
        reading: ALSReading,
        timestamp: TimeInterval,
        recentHIDActivity: Bool = false
    ) -> ALSPresenceEvent {
        guard isConfidentMode else { return .none }
        if let start = cycleStartTime, timestamp < start {
            return .none
        }

        consecutiveReadFailures = 0

        // Validate finite, non-saturated sensor output.
        if !reading.lux.isFinite || reading.lux < 0.0 || reading.lux >= configuration.saturationCeilingLux {
            consecutiveAnomalousSamples += 1
            if consecutiveAnomalousSamples >= 3 {
                state = .uncertain(reason: "sensor_saturated_or_invalid")
                return .degradedToUncertain(reason: "sensor_saturated_or_invalid")
            }
            return .none
        }
        consecutiveAnomalousSamples = 0

        let sample = ALSTristimulusSample(reading: reading, timestamp: timestamp)
        lastSample = sample

        // Isolate self-illumination while Lock-Screen Edge Light is lit or restoring brightness.
        if isSelfIlluminationActive
            || (timestamp - selfIlluminationClearedAt) < configuration.postSelfIlluminationSettleSeconds {
            if case .present = state {
                return .sustainedPresence
            }
            return .none
        }

        switch state {
        case .inactive, .uncertain, .unavailable:
            return .none

        case .presentAtLockOnset(var anchor, var departureCandidateSince):
            return evaluatePresentAtLockOnset(
                sample: sample,
                anchor: &anchor,
                departureCandidateSince: &departureCandidateSince,
                recentHIDActivity: recentHIDActivity
            )

        case .absent(let emptyBaseline, let hadPrior, let absentSince):
            return evaluateAbsent(
                sample: sample,
                emptyBaseline: emptyBaseline,
                hadPriorPresenceInCycle: hadPrior,
                absentSince: absentSince
            )

        case .candidateChange(let emptyBaseline, let onsetTime, let hadPrior, let absentSince):
            return evaluateCandidateChange(
                sample: sample,
                emptyBaseline: emptyBaseline,
                onsetTime: onsetTime,
                hadPriorPresenceInCycle: hadPrior,
                absentSince: absentSince
            )

        case .present(let occupiedAnchor, let emptyBaseline, let enteredAt, let leaveCandidateSince):
            return evaluatePresent(
                sample: sample,
                occupiedAnchor: occupiedAnchor,
                emptyBaseline: emptyBaseline,
                enteredAt: enteredAt,
                leaveCandidateSince: leaveCandidateSince,
                recentHIDActivity: recentHIDActivity
            )
        }
    }

    // MARK: - Per-State Transition Evaluators

    private mutating func evaluatePresentAtLockOnset(
        sample: ALSTristimulusSample,
        anchor: inout ALSTristimulusSample,
        departureCandidateSince: inout TimeInterval?,
        recentHIDActivity: Bool
    ) -> ALSPresenceEvent {
        let timestamp = sample.timestamp
        let deltaY = sample.lux - anchor.lux
        let deltaZ = sample.cieZ - anchor.cieZ
        let isLit = anchor.lux >= configuration.litRoomThresholdLux
        let significant = isSignificantExcursion(sample: sample, from: anchor)

        // 1. Check departure (user stands up & walks away after manual lock):
        //    - Lit room: un-occlusion rise (body stops blocking forward hemisphere light).
        //    - Dark room: screen backscatter drop (body stops reflecting display light into notch).
        let indicatesDeparture: Bool
        if recentHIDActivity {
            indicatesDeparture = false
        } else if isLit {
            indicatesDeparture = significant && deltaY > 0.0
        } else {
            indicatesDeparture = (deltaY <= -configuration.darkRoomMinDeltaLux * 0.85
                || deltaZ <= -configuration.darkRoomMinDeltaZ * 0.80)
        }

        if indicatesDeparture {
            let depStart = departureCandidateSince ?? timestamp
            let elapsedDep = timestamp - depStart
            if elapsedDep >= configuration.absenceThresholdSeconds {
                state = .absent(
                    emptyBaseline: sample,
                    hadPriorPresenceInCycle: true,
                    absentSince: depStart
                )
                return .postLockDepartureConfirmed(
                    emptyBaselineLux: sample.lux,
                    elapsedAbsenceSeconds: elapsedDep
                )
            }
            state = .presentAtLockOnset(anchor: anchor, departureCandidateSince: depStart)
            return .none
        }

        // Departure did not hold -> reset departure timer.
        departureCandidateSince = nil

        // 2. Any other obvious change after the post-lock grace period (e.g., user locked while already
        //    standing/away and later returned) becomes a permissive presence candidate.
        let elapsedSinceLock = timestamp - (cycleStartTime ?? timestamp)
        let sitGrace = max(3.0, configuration.absenceThresholdSeconds * 2.0)
        if elapsedSinceLock >= sitGrace && significant && !(isLit && deltaY > 0.0) {
            state = .candidateChange(
                emptyBaseline: anchor,
                onsetTime: timestamp,
                hadPriorPresenceInCycle: true,
                absentSince: cycleStartTime ?? timestamp
            )
            return .none
        }

        // Adapt anchor gently when stationary so slow room drift doesn't create phantom departure.
        let tol = stationaryTolerance(for: anchor.lux)
        if abs(deltaY) <= tol {
            anchor = anchor.blended(toward: sample, alpha: configuration.baselineDriftEMAAlpha)
        }
        state = .presentAtLockOnset(anchor: anchor, departureCandidateSince: nil)
        return .none
    }

    private mutating func evaluateAbsent(
        sample: ALSTristimulusSample,
        emptyBaseline: ALSTristimulusSample,
        hadPriorPresenceInCycle: Bool,
        absentSince: TimeInterval
    ) -> ALSPresenceEvent {
        if isSignificantExcursion(sample: sample, from: emptyBaseline) {
            state = .candidateChange(
                emptyBaseline: emptyBaseline,
                onsetTime: sample.timestamp,
                hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                absentSince: absentSince
            )
            return .none
        }

        // Strictly stationary -> slowly track natural daylight drift without eroding step sensitivity.
        let deltaY = abs(sample.lux - emptyBaseline.lux)
        let chrShift = ALSTristimulusSample.chromaticityDistance(sample, emptyBaseline)
        if deltaY <= stationaryTolerance(for: emptyBaseline.lux) && chrShift <= 0.0020 {
            let updatedBaseline = emptyBaseline.blended(toward: sample, alpha: configuration.baselineDriftEMAAlpha)
            state = .absent(
                emptyBaseline: updatedBaseline,
                hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                absentSince: absentSince
            )
        }
        return .none
    }

    private mutating func evaluateCandidateChange(
        sample: ALSTristimulusSample,
        emptyBaseline: ALSTristimulusSample,
        onsetTime: TimeInterval,
        hadPriorPresenceInCycle: Bool,
        absentSince: TimeInterval
    ) -> ALSPresenceEvent {
        // Excursion collapsed back inside the noise band before the confirm dwell -> sensor jitter; keep baseline.
        guard isSignificantExcursion(sample: sample, from: emptyBaseline) else {
            state = .absent(
                emptyBaseline: emptyBaseline,
                hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                absentSince: absentSince
            )
            return .none
        }
        guard sample.timestamp - onsetTime >= configuration.changeConfirmDwellSeconds else {
            return .none
        }
        let relDeltaY = (sample.lux - emptyBaseline.lux) / max(emptyBaseline.lux, 1.0)
        let chrShift = ALSTristimulusSample.chromaticityDistance(sample, emptyBaseline)
        let interruptionSec: TimeInterval? = hadPriorPresenceInCycle
            ? max(0.0, onsetTime - absentSince)
            : nil
        if hadPriorPresenceInCycle {
            presenceResumptionCount += 1
        }
        state = .present(
            occupiedAnchor: sample,
            emptyBaseline: emptyBaseline,
            enteredAt: sample.timestamp,
            leaveCandidateSince: nil
        )
        return .sitDownConfirmed(
            baselineLux: emptyBaseline.lux,
            currentLux: sample.lux,
            relativeDeltaY: relDeltaY,
            chromaticityShift: chrShift,
            resumedAfterInterruptionSeconds: interruptionSec
        )
    }

    private mutating func evaluatePresent(
        sample: ALSTristimulusSample,
        occupiedAnchor: ALSTristimulusSample,
        emptyBaseline: ALSTristimulusSample?,
        enteredAt: TimeInterval,
        leaveCandidateSince: TimeInterval?,
        recentHIDActivity: Bool
    ) -> ALSPresenceEvent {
        let timestamp = sample.timestamp

        if recentHIDActivity {
            let updatedAnchor = occupiedAnchor.blended(toward: sample, alpha: 0.05)
            state = .present(
                occupiedAnchor: updatedAnchor,
                emptyBaseline: emptyBaseline,
                enteredAt: enteredAt,
                leaveCandidateSince: nil
            )
            return .sustainedPresence
        }

        let indicatesLeave: Bool
        if let base = emptyBaseline {
            let sitDeltaY = occupiedAnchor.lux - base.lux
            let sitDeltaZ = occupiedAnchor.cieZ - base.cieZ
            let tol = stationaryTolerance(for: base.lux)

            if abs(sitDeltaY) >= 0.10 {
                let currentDistFromEmpty = abs(sample.lux - base.lux)
                let movedPastEmpty = (sitDeltaY < 0.0 && sample.lux >= base.lux - tol)
                    || (sitDeltaY > 0.0 && sample.lux <= base.lux + tol)
                let closeToEmpty = currentDistFromEmpty <= max(tol, 0.42 * abs(sitDeltaY))
                indicatesLeave = movedPastEmpty || closeToEmpty
            } else if abs(sitDeltaZ) >= 0.08 {
                indicatesLeave = abs(sample.cieZ - base.cieZ) <= 0.42 * abs(sitDeltaZ)
            } else {
                indicatesLeave = false
            }
        } else {
            // Entered via departure veto without a prior empty baseline.
            let deltaFromOccupied = sample.lux - occupiedAnchor.lux
            let relDeltaFromOccupied = deltaFromOccupied / max(occupiedAnchor.lux, 1.0)
            let isLit = occupiedAnchor.lux >= configuration.litRoomThresholdLux
            if isLit {
                indicatesLeave = (relDeltaFromOccupied >= 0.05
                    && deltaFromOccupied >= 1.2
                    && relDeltaFromOccupied <= 0.60)
            } else {
                let deltaZ = occupiedAnchor.cieZ - sample.cieZ
                indicatesLeave = ((occupiedAnchor.lux - sample.lux) >= 0.10 || deltaZ >= 0.08)
            }
        }

        if indicatesLeave {
            let start = leaveCandidateSince ?? timestamp
            let dwell = timestamp - start
            if dwell >= configuration.leaveConfirmDwellSeconds {
                state = .absent(
                    emptyBaseline: sample,
                    hadPriorPresenceInCycle: true,
                    absentSince: start
                )
                return .departureConfirmed(
                    occupiedLux: occupiedAnchor.lux,
                    restoredBaselineLux: sample.lux,
                    dwellSeconds: dwell
                )
            }
            state = .present(
                occupiedAnchor: occupiedAnchor,
                emptyBaseline: emptyBaseline,
                enteredAt: enteredAt,
                leaveCandidateSince: start
            )
            return .sustainedPresence
        }

        // Still clearly occupied -> gently track slow seated posture drift.
        let updatedAnchor = occupiedAnchor.blended(toward: sample, alpha: 0.04)
        state = .present(
            occupiedAnchor: updatedAnchor,
            emptyBaseline: emptyBaseline,
            enteredAt: enteredAt,
            leaveCandidateSince: nil
        )
        return .sustainedPresence
    }

    // MARK: - Signal Feature Helpers

    private func stationaryTolerance(for baseLux: Double) -> Double {
        if baseLux >= configuration.litRoomThresholdLux {
            return max(0.50, configuration.litStationaryRelativeTolerance * baseLux)
        }
        return 0.07
    }

    private func isSignificantExcursion(
        sample: ALSTristimulusSample,
        from baseline: ALSTristimulusSample
    ) -> Bool {
        let deltaY = sample.lux - baseline.lux
        if baseline.lux >= configuration.litRoomThresholdLux {
            return abs(deltaY) >= max(
                configuration.minAbsoluteChangeLitLux,
                configuration.minRelativeChangeLit * baseline.lux
            )
        }
        return abs(deltaY) >= configuration.darkRoomMinDeltaLux
            || abs(sample.cieZ - baseline.cieZ) >= configuration.darkRoomMinDeltaZ
    }
}
