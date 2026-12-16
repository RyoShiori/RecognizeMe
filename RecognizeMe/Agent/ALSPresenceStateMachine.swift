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
//    - Zero camera activation while monitoring for human arrival/departure.
//    - Distinguishes seated arrival (`sitDown`), sustained presence (`present`), departure
//      (`departureConfirmed`), transient walk-by (`passByRejected`), room light switching
//      (`lightTurnedOn` / `lightTurnedOff`), and slow curtain/daylight ramps (`curtainOrDaylightShift`).
//    - Tracks presence interruption -> resumption gaps (`resumedAfterInterruptionSeconds`) without
//      making any identity claim (identity verification remains strictly in AuthenticationSession).
//    - Isolates self-illumination transients while Lock-Screen Edge Light is active.
//    - Degrades explicitly to `.uncertain` / `.unavailable` when ALS hardware is absent, saturated,
//      or flickering erratically so the lock-screen agent can fall back to legacy timeout behavior.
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

nonisolated enum ALSAmbientChangeKind: String, Codable, Equatable, Sendable {
    case lightTurnedOn = "light_turned_on"
    case lightTurnedOff = "light_turned_off"
    case curtainOrDaylightShift = "curtain_or_daylight_shift"
}

nonisolated struct ALSPresenceConfiguration: Equatable, Sendable {
    /// Post-manual-lock continuous absence window before a returning person unlocks (aligned with unlock gate).
    var absenceThresholdSeconds: TimeInterval = LockScreenUnlockGateDefaults.absenceThresholdSeconds
    /// Minimum sustained displacement duration required to confirm a sit-down (rejects transient pass-by).
    var sitConfirmDwellSeconds: TimeInterval = 0.85
    /// Extended dwell ceiling when a candidate excursion is actively rebounding (resolves slow 1.0-1.4 s pass-bys).
    var maxPassByResolveSeconds: TimeInterval = 1.45
    /// Minimum sustained return-to-baseline duration required to confirm departure and shut off camera.
    var leaveConfirmDwellSeconds: TimeInterval = 1.10
    /// Continuous monotonic dimming ramp longer than this threshold classifies as curtain/daylight change.
    var maxHumanSitRampSeconds: TimeInterval = 1.85
    /// Boundary separating lit-room occlusion physics (>= 8 lx) from dark-room screen-backscatter physics (< 8 lx).
    var litRoomThresholdLux: Double = 8.0
    /// Minimum relative illuminance drop in lit rooms to treat as candidate human occlusion (4.5%).
    var minSitRelativeDropLit: Double = 0.045
    /// Minimum absolute lux change in lit rooms to filter ADC quantization jitter.
    var minSitAbsoluteDeltaLitLux: Double = 1.0
    /// Upper bound of plausible human occlusion drop in lit rooms; drops deeper than 54% classify as light OFF.
    var maxHumanOcclusionDropLit: Double = 0.54
    /// Positive illuminance jump threshold in lit rooms classifying as room light turned ON / curtain opened.
    var ambientLightOnRelativeJump: Double = 0.28
    var ambientLightOnMinDeltaLux: Double = 12.0
    /// Maximum positive reflectance change from high-albedo clothing under front lighting (requires chromaticity shift).
    var frontLitShirtMaxPositiveRelDelta: Double = 0.25
    var frontLitShirtMinChromaticityShift: Double = 0.0030
    /// Minimum CIE Y or CIE Z backscatter rise from a human face/chest facing an awake display in a dark room.
    var darkRoomMinBackscatterDeltaLux: Double = 0.12
    var darkRoomMinDeltaZ: Double = 0.10
    /// Maximum dark-room rise still attributable to display backscatter (above +15 lx is room light ON).
    var darkRoomLightOnThresholdLux: Double = 15.0
    /// Minimum fraction of peak excursion retained at confirmation time; below this indicates receding pass-by.
    var passByReboundKeepRatio: Double = 0.52
    /// Single-step fraction + flat plateau relative std distinguishing electronic wall-switch OFF from human motion.
    var wallSwitchSingleStepFraction: Double = 0.70
    var flatPlateauRelativeStd: Double = 0.0035
    /// Slow EMA factor for empty-desk baseline drift tracking strictly while stationary.
    var baselineDriftEMAAlpha: Double = 0.02
    /// Post-Edge-Light extinguish settle period before trusting ALS baselines again.
    var postSelfIlluminationSettleSeconds: TimeInterval = 0.60
    /// Upper ceiling above which ALS readings are considered saturated / unreliable.
    var saturationCeilingLux: Double = 180_000.0
    /// Consecutive nil/invalid hardware reads before transitioning to `.unavailable`.
    var maxConsecutiveReadFailures: Int = 4
    /// Maximum rapid erratic oscillation bursts within `erraticWindowSeconds` before transitioning to `.uncertain`.
    var maxErraticOscillationsBeforeUncertain: Int = 5
    var erraticWindowSeconds: TimeInterval = 10.0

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
    case passByRejected(durationSeconds: Double, peakRelativeDeltaY: Double)
    case ambientLightingReanchored(
        kind: ALSAmbientChangeKind,
        previousLux: Double,
        newLux: Double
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
    private var candidateSamples: [ALSTristimulusSample] = []
    private var candidatePeakAbsDeltaY: Double = 0.0
    private var candidatePeakSignedDeltaY: Double = 0.0
    private var candidateMaxSingleStepAbsDeltaY: Double = 0.0
    private var candidateLastActiveRampTime: TimeInterval = 0.0
    private var ambientReanchorSettleUntil: TimeInterval = -.infinity
    private var recentAmbientChurnTimestamps: [TimeInterval] = []
    private var recentTailLuxWindow: [Double] = []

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

    mutating func reset() {
        state = .inactive
        cycleStartTime = nil
        lastSample = nil
        presenceResumptionCount = 0
        isSelfIlluminationActive = false
        selfIlluminationClearedAt = -.infinity
        consecutiveReadFailures = 0
        consecutiveAnomalousSamples = 0
        clearCandidateTracking()
        ambientReanchorSettleUntil = -.infinity
        recentAmbientChurnTimestamps.removeAll()
        recentTailLuxWindow.removeAll()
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
        appendTailLux(sample.lux)

        switch entryMode {
        case .wakePassthrough, .gateDisabled:
            state = .present(
                occupiedAnchor: sample,
                emptyBaseline: nil,
                enteredAt: timestamp,
                leaveCandidateSince: nil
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

    /// Re-anchors the unoccupied baseline after a bounded camera check verified no face is present.
    mutating func reanchorAbsentAfterNoFaceCameraCheck(
        reading: ALSReading?,
        timestamp: TimeInterval
    ) {
        guard isConfidentMode else { return }
        clearCandidateTracking()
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
            recentTailLuxWindow = [anchor.lux]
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

    /// Marks the state machine as `.present` when explicit HID device interaction wakes the camera.
    mutating func markPresentFromHIDWake(
        reading: ALSReading?,
        timestamp: TimeInterval
    ) {
        guard isConfidentMode else { return }
        clearCandidateTracking()

        let preservedEmpty: ALSTristimulusSample?
        switch state {
        case .absent(let base, _, _), .candidateChange(let base, _, _, _):
            preservedEmpty = base
        case .present(_, let base, _, _):
            preservedEmpty = base
        case .presentAtLockOnset, .inactive, .uncertain, .unavailable:
            preservedEmpty = nil
        }

        let occupied: ALSTristimulusSample
        if let reading, reading.lux.isFinite, reading.lux >= 0.0 {
            occupied = ALSTristimulusSample(reading: reading, timestamp: timestamp)
            lastSample = occupied
            appendTailLux(occupied.lux)
        } else if let existing = lastSample {
            occupied = existing
        } else {
            return
        }

        state = .present(
            occupiedAnchor: occupied,
            emptyBaseline: preservedEmpty,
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
            clearCandidateTracking()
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
                clearCandidateTracking()
                state = .uncertain(reason: "sensor_saturated_or_invalid")
                return .degradedToUncertain(reason: "sensor_saturated_or_invalid")
            }
            return .none
        }
        consecutiveAnomalousSamples = 0

        let sample = ALSTristimulusSample(reading: reading, timestamp: timestamp)
        let previousSample = lastSample
        lastSample = sample
        appendTailLux(sample.lux)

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
                previousSample: previousSample ?? emptyBaseline,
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
        let relDeltaY = deltaY / max(anchor.lux, 1.0)
        let deltaZ = sample.cieZ - anchor.cieZ
        let isLit = anchor.lux >= configuration.litRoomThresholdLux

        // Large environmental light ON / OFF while sitting right after manual lock: re-anchor cleanly.
        if isLit && deltaY >= configuration.ambientLightOnMinDeltaLux && relDeltaY >= 0.65 {
            state = .presentAtLockOnset(anchor: sample, departureCandidateSince: nil)
            return recordAmbientChurnOrReanchor(
                kind: .lightTurnedOn,
                previousLux: anchor.lux,
                newLux: sample.lux,
                timestamp: timestamp
            )
        }
        if isLit && anchor.lux >= 15.0 && relDeltaY <= -configuration.maxHumanOcclusionDropLit {
            state = .presentAtLockOnset(anchor: sample, departureCandidateSince: nil)
            return recordAmbientChurnOrReanchor(
                kind: .lightTurnedOff,
                previousLux: anchor.lux,
                newLux: sample.lux,
                timestamp: timestamp
            )
        }

        // 1. Check departure (user stands up & walks away after manual lock):
        //    - Lit room: un-occlusion rise (body stops blocking forward hemisphere light).
        //    - Dark room: screen backscatter drop (body stops reflecting display light into notch).
        let indicatesDeparture: Bool
        if recentHIDActivity {
            indicatesDeparture = false
        } else if isLit {
            indicatesDeparture = (relDeltaY >= configuration.minSitRelativeDropLit
                && deltaY >= configuration.minSitAbsoluteDeltaLitLux)
        } else {
            indicatesDeparture = (deltaY <= -configuration.darkRoomMinBackscatterDeltaLux * 0.85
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

        // 2. Edge case: user locked while already standing/away so `anchor` was actually the empty room,
        //    then returned >= 3.0 s later and sat down (causing a clean downward occlusion in a lit room).
        let elapsedSinceLock = timestamp - (cycleStartTime ?? timestamp)
        let sitGrace = max(3.0, configuration.absenceThresholdSeconds * 2.0)
        if elapsedSinceLock >= sitGrace && isLit
            && relDeltaY <= -configuration.minSitRelativeDropLit
            && deltaY <= -configuration.minSitAbsoluteDeltaLitLux
            && relDeltaY > -configuration.maxHumanOcclusionDropLit {
            // Transition into candidateChange using `anchor` as empty baseline so pass-by & curtain guards apply!
            state = .candidateChange(
                emptyBaseline: anchor,
                onsetTime: timestamp,
                hadPriorPresenceInCycle: true,
                absentSince: cycleStartTime ?? timestamp
            )
            startCandidateTracking(baseline: anchor, firstSample: sample, onsetTime: timestamp)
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
        // After an ambient lighting / curtain re-anchor, absorb any trailing 0.80 s tail of the
        // same environmental transition into `emptyBaseline` so the last 100-200 ms of a curtain
        // pull cannot immediately re-enter candidateChange as a phantom sit-down.
        if sample.timestamp < ambientReanchorSettleUntil {
            state = .absent(
                emptyBaseline: sample,
                hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                absentSince: absentSince
            )
            return .none
        }

        if isSignificantExcursion(sample: sample, from: emptyBaseline) {
            state = .candidateChange(
                emptyBaseline: emptyBaseline,
                onsetTime: sample.timestamp,
                hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                absentSince: absentSince
            )
            startCandidateTracking(baseline: emptyBaseline, firstSample: sample, onsetTime: sample.timestamp)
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
        previousSample: ALSTristimulusSample,
        emptyBaseline: ALSTristimulusSample,
        onsetTime: TimeInterval,
        hadPriorPresenceInCycle: Bool,
        absentSince: TimeInterval
    ) -> ALSPresenceEvent {
        let timestamp = sample.timestamp
        let elapsed = timestamp - onsetTime
        let deltaY = sample.lux - emptyBaseline.lux
        let absDeltaY = abs(deltaY)
        let relDeltaY = deltaY / max(emptyBaseline.lux, 1.0)
        let stepDelta = sample.lux - previousSample.lux
        let absStepDelta = abs(stepDelta)

        candidateSamples.append(sample)
        if candidateSamples.count > 40 {
            candidateSamples.removeFirst()
        }
        if absDeltaY > candidatePeakAbsDeltaY {
            candidatePeakAbsDeltaY = absDeltaY
            candidatePeakSignedDeltaY = deltaY
        }
        if absStepDelta > candidateMaxSingleStepAbsDeltaY {
            candidateMaxSingleStepAbsDeltaY = absStepDelta
        }
        let rampStepFloor = max(0.35, 0.012 * max(emptyBaseline.lux, 1.0))
        if absStepDelta > rampStepFloor && ((deltaY >= 0 && stepDelta > 0) || (deltaY < 0 && stepDelta < 0)) {
            candidateLastActiveRampTime = timestamp
        }

        let isLit = emptyBaseline.lux >= configuration.litRoomThresholdLux

        // 1. Early rejection for room Light Turned ON / Curtain Opened (large positive jump impossible for passive human).
        let isLargeLightOn = (isLit
            && deltaY >= configuration.ambientLightOnMinDeltaLux
            && relDeltaY >= configuration.ambientLightOnRelativeJump)
            || (!isLit && deltaY >= configuration.darkRoomLightOnThresholdLux)
        if isLargeLightOn {
            let settledStep = absStepDelta <= max(1.0, 0.03 * max(sample.lux, 1.0))
            if (elapsed >= 0.30 && settledStep) || elapsed >= 0.90 {
                let rampDur = max(0.0, candidateLastActiveRampTime - onsetTime)
                let kind: ALSAmbientChangeKind = (rampDur >= 0.55) ? .curtainOrDaylightShift : .lightTurnedOn
                clearCandidateTracking()
                state = .absent(
                    emptyBaseline: sample,
                    hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                    absentSince: absentSince
                )
                return recordAmbientChurnOrReanchor(
                    kind: kind,
                    previousLux: emptyBaseline.lux,
                    newLux: sample.lux,
                    timestamp: timestamp
                )
            }
            return .none
        }

        // 2. Pass-by rejection ("dip-and-recover" transient shadow pulse returning to emptyBaseline).
        let peakAbs = max(candidatePeakAbsDeltaY, 1e-6)
        let tol = stationaryTolerance(for: emptyBaseline.lux)
        let reboundedToBaseline = (absDeltaY <= tol)
            || (absDeltaY < configuration.passByReboundKeepRatio * peakAbs)
        if elapsed >= 0.25 && reboundedToBaseline {
            let peakRel = candidatePeakSignedDeltaY / max(emptyBaseline.lux, 1.0)
            clearCandidateTracking()
            state = .absent(
                emptyBaseline: emptyBaseline,
                hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                absentSince: absentSince
            )
            return .passByRejected(durationSeconds: elapsed, peakRelativeDeltaY: peakRel)
        }

        // Wait until minimum sit-down confirmation dwell has elapsed.
        guard elapsed >= configuration.sitConfirmDwellSeconds else {
            return .none
        }

        // 3. Rebound-slope guard: if the excursion is actively receding back toward baseline at dwell boundary
        //    (e.g., slow 1.0-1.35 s walk-by), defer briefly up to `maxPassByResolveSeconds` instead of false-opening.
        if elapsed < configuration.maxPassByResolveSeconds,
           let recentBack = candidateSamples.dropLast().last(where: { (timestamp - $0.timestamp) >= 0.25 }) {
            let prevAbs = abs(recentBack.lux - emptyBaseline.lux)
            if (prevAbs - absDeltaY) > 0.22 * peakAbs {
                return .none
            }
        }

        // 4. Slow curtain-close monotonic ramp guard: if irradiance is still actively dropping smoothly,
        //    wait up to `maxHumanSitRampSeconds` to distinguish a 2-3 s curtain close from a 0.5-1.2 s sit-down.
        let activelyDropping = isLit && (stepDelta < -max(0.30, 0.01 * max(emptyBaseline.lux, 1.0)))
        if activelyDropping && elapsed < configuration.maxHumanSitRampSeconds {
            return .none
        }

        let rampDuration = max(0.0, candidateLastActiveRampTime - onsetTime)
        let totalAbsDelta = max(absDeltaY, 1e-6)
        let maxStepFraction = candidateMaxSingleStepAbsDeltaY / totalAbsDelta
        let tailRelStd = trailingRelativeStd(sampleCount: 4)
        let chrShift = ALSTristimulusSample.chromaticityDistance(sample, emptyBaseline)
        let blueRatioDelta: Double = {
            if let curB = sample.blueRatioZOverY, let baseB = emptyBaseline.blueRatioZOverY {
                return curB - baseB
            }
            return 0.0
        }()

        // 5. Light Turned OFF discrimination (deep drop > 54%, or sharp 1-2 frame switch drop >= 35% to dead-flat plateau).
        if isLit && emptyBaseline.lux >= 15.0 {
            let deepCollapse = (relDeltaY <= -configuration.maxHumanOcclusionDropLit)
            let sharpSwitchPlateau = (relDeltaY <= -0.35
                && maxStepFraction >= configuration.wallSwitchSingleStepFraction
                && tailRelStd <= configuration.flatPlateauRelativeStd)
            if deepCollapse || sharpSwitchPlateau {
                clearCandidateTracking()
                state = .absent(
                    emptyBaseline: sample,
                    hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                    absentSince: absentSince
                )
                return recordAmbientChurnOrReanchor(
                    kind: .lightTurnedOff,
                    previousLux: emptyBaseline.lux,
                    newLux: sample.lux,
                    timestamp: timestamp
                )
            }
        }

        // 6. Curtain close / prolonged slow environmental dimming (> 1.35-1.85 s smooth ramp without D65 screen blue shift).
        if isLit && emptyBaseline.lux >= 15.0 && relDeltaY < -0.15 {
            let prolongedMonotonicRamp = (elapsed >= configuration.maxHumanSitRampSeconds && rampDuration >= 1.35)
            let smoothCurtainPlateau = (rampDuration >= 1.35
                && maxStepFraction <= 0.18
                && blueRatioDelta <= 0.015)
            if prolongedMonotonicRamp || smoothCurtainPlateau {
                clearCandidateTracking()
                state = .absent(
                    emptyBaseline: sample,
                    hadPriorPresenceInCycle: hadPriorPresenceInCycle,
                    absentSince: absentSince
                )
                return recordAmbientChurnOrReanchor(
                    kind: .curtainOrDaylightShift,
                    previousLux: emptyBaseline.lux,
                    newLux: sample.lux,
                    timestamp: timestamp
                )
            }
        }

        // 7. Human Sit-Down Confirmation.
        let deltaZ = sample.cieZ - emptyBaseline.cieZ
        let confirmedSitDown: Bool
        if isLit {
            let occlusionSit = (relDeltaY <= -configuration.minSitRelativeDropLit
                && deltaY <= -configuration.minSitAbsoluteDeltaLitLux
                && relDeltaY > -configuration.maxHumanOcclusionDropLit)
            let frontLitShirtSit = (relDeltaY >= configuration.minSitRelativeDropLit
                && relDeltaY <= configuration.frontLitShirtMaxPositiveRelDelta
                && deltaY < configuration.ambientLightOnMinDeltaLux
                && chrShift >= configuration.frontLitShirtMinChromaticityShift)
            confirmedSitDown = occlusionSit || frontLitShirtSit
        } else {
            let screenBackscatterSit = ((deltaY >= configuration.darkRoomMinBackscatterDeltaLux
                || deltaZ >= configuration.darkRoomMinDeltaZ)
                && deltaY < configuration.darkRoomLightOnThresholdLux)
            let dimOcclusionSit = (emptyBaseline.lux >= 1.5
                && relDeltaY <= -0.08
                && deltaY <= -0.20)
            confirmedSitDown = screenBackscatterSit || dimOcclusionSit
        }

        if confirmedSitDown {
            let interruptionSec: TimeInterval? = hadPriorPresenceInCycle
                ? max(0.0, onsetTime - absentSince)
                : nil
            if hadPriorPresenceInCycle {
                presenceResumptionCount += 1
            }
            clearCandidateTracking()
            state = .present(
                occupiedAnchor: sample,
                emptyBaseline: emptyBaseline,
                enteredAt: timestamp,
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

        // Sub-threshold or unclassifiable drift -> re-anchor quietly without opening camera.
        clearCandidateTracking()
        state = .absent(
            emptyBaseline: sample,
            hadPriorPresenceInCycle: hadPriorPresenceInCycle,
            absentSince: absentSince
        )
        return .none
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
            // Entered via wakePassthrough/gateDisabled without prior empty baseline.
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
            return max(0.50, 0.025 * baseLux)
        }
        return 0.07
    }

    private func isSignificantExcursion(
        sample: ALSTristimulusSample,
        from baseline: ALSTristimulusSample
    ) -> Bool {
        let deltaY = sample.lux - baseline.lux
        let absDeltaY = abs(deltaY)
        let relDeltaY = absDeltaY / max(baseline.lux, 1.0)

        if baseline.lux >= configuration.litRoomThresholdLux {
            if relDeltaY >= configuration.minSitRelativeDropLit
                && absDeltaY >= configuration.minSitAbsoluteDeltaLitLux {
                return true
            }
            return false
        } else {
            let deltaZ = sample.cieZ - baseline.cieZ
            if deltaY >= configuration.darkRoomMinBackscatterDeltaLux
                || deltaZ >= configuration.darkRoomMinDeltaZ {
                return true
            }
            if baseline.lux >= 1.5 && deltaY <= -0.20 && relDeltaY >= 0.08 {
                return true
            }
            return false
        }
    }

    private mutating func startCandidateTracking(
        baseline: ALSTristimulusSample,
        firstSample: ALSTristimulusSample,
        onsetTime: TimeInterval
    ) {
        let delta = firstSample.lux - baseline.lux
        candidateSamples = [baseline, firstSample]
        candidatePeakAbsDeltaY = abs(delta)
        candidatePeakSignedDeltaY = delta
        candidateMaxSingleStepAbsDeltaY = abs(delta)
        candidateLastActiveRampTime = onsetTime
    }

    private mutating func clearCandidateTracking() {
        candidateSamples.removeAll()
        candidatePeakAbsDeltaY = 0.0
        candidatePeakSignedDeltaY = 0.0
        candidateMaxSingleStepAbsDeltaY = 0.0
        candidateLastActiveRampTime = 0.0
    }

    private mutating func appendTailLux(_ lux: Double) {
        recentTailLuxWindow.append(lux)
        if recentTailLuxWindow.count > 8 {
            recentTailLuxWindow.removeFirst()
        }
    }

    private func trailingRelativeStd(sampleCount: Int) -> Double {
        let slice = recentTailLuxWindow.suffix(sampleCount)
        guard slice.count >= 2 else { return 0.0 }
        let mean = slice.reduce(0.0, +) / Double(slice.count)
        let variance = slice.reduce(0.0) { acc, v in
            let d = v - mean
            return acc + d * d
        } / Double(slice.count)
        return variance.squareRoot() / max(abs(mean), 1.0)
    }

    private mutating func recordAmbientChurnOrReanchor(
        kind: ALSAmbientChangeKind,
        previousLux: Double,
        newLux: Double,
        timestamp: TimeInterval
    ) -> ALSPresenceEvent {
        ambientReanchorSettleUntil = timestamp + 0.45
        recentAmbientChurnTimestamps.append(timestamp)
        let cutoff = timestamp - configuration.erraticWindowSeconds
        recentAmbientChurnTimestamps.removeAll { $0 < cutoff }
        if recentAmbientChurnTimestamps.count >= configuration.maxErraticOscillationsBeforeUncertain {
            clearCandidateTracking()
            state = .uncertain(reason: "erratic_lighting_oscillation")
            return .degradedToUncertain(reason: "erratic_lighting_oscillation")
        }
        return .ambientLightingReanchored(kind: kind, previousLux: previousLux, newLux: newLux)
    }
}
