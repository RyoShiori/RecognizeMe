// SPDX-License-Identifier: GPL-3.0-only
//
//  als_scene_collector.swift
//  RecognizeMe — Zero-Camera ALS CIE XYZ Readability Probe & Scene Logger
//
//  Strictly read-only IOKit HID Event System (`0xFF00 / 0x04`, event type 12, fields 7-9 CIE XYZ)
//  collector & diagnostic tool. Never opens any camera and logs strictly numeric sensor fields.
//
//  Usage:
//    als_scene_collector --verify-readability
//    als_scene_collector --capture-live <seconds> --label <scene> --output <file.jsonl>
//    als_scene_collector --interactive --output <file.jsonl>
//

import CoreGraphics
import Darwin
import Darwin.Mach
import Foundation
import QuartzCore

private nonisolated struct SecureInputBridge {
    private typealias EnableFn = @convention(c) () -> Int32
    private typealias DisableFn = @convention(c) () -> Int32
    private typealias IsEnabledFn = @convention(c) () -> DarwinBoolean

    private let handle: UnsafeMutableRawPointer?
    private let enableFn: EnableFn?
    private let disableFn: DisableFn?
    private let isEnabledFn: IsEnabledFn?

    init() {
        let h = dlopen("/System/Library/Frameworks/Carbon.framework/Carbon", RTLD_LAZY)
        self.handle = h
        if let h {
            self.enableFn = dlsym(h, "EnableSecureEventInput").map { unsafeBitCast($0, to: EnableFn.self) }
            self.disableFn = dlsym(h, "DisableSecureEventInput").map { unsafeBitCast($0, to: DisableFn.self) }
            self.isEnabledFn = dlsym(h, "IsSecureEventInputEnabled").map { unsafeBitCast($0, to: IsEnabledFn.self) }
        } else {
            self.enableFn = nil
            self.disableFn = nil
            self.isEnabledFn = nil
        }
    }

    var isEnabled: Bool {
        isEnabledFn?().boolValue ?? false
    }

    @discardableResult
    func enable() -> Bool {
        guard let fn = enableFn else { return false }
        return fn() == 0
    }

    func disable() {
        _ = disableFn?()
    }
}

private nonisolated struct LiveALSSampleRecord: Codable, Sendable {
    let timestampISO8601: String
    let epochSeconds: Double
    let elapsedMs: Double
    let provenance: String
    let sceneLabel: String
    let sessionLocked: Bool
    let secureInputEnabled: Bool
    let hidMinIdleSeconds: Double
    let serviceClass: String
    let clientType: String
    let isBuiltIn: Bool
    let levelLux: Int64
    let resolvedLux: Double
    let cieX: Double?
    let cieY: Double?
    let cieZ: Double?
    let chromaticityX: Double?
    let chromaticityY: Double?
    let blueRatioZOverY: Double?
    let cctKelvin: Double?
    let rawCh0: Int64?
    let rawCh1: Int64?
    let rawCh2: Int64?
    let rawCh3: Int64?
    let stateMachineState: String
    let stateMachineEvent: String
}

private nonisolated struct ReadabilityProbeReport: Codable, Sendable {
    let timestampISO8601: String
    let uid: UInt32
    let isRoot: Bool
    let hardwareModel: String
    let macOSVersion: String
    let isSessionLockedDuringProbe: Bool
    let alsHardwareAvailable: Bool
    let serviceDescription: String
    let isClamshellClosed: Bool?
    let normalSampleCount: Int
    let normalXYZValidCount: Int
    let normalMeanLux: Double
    let normalStdLux: Double
    let normalRelJitterPercent: Double
    let normalMeanChromaticityX: Double?
    let normalMeanChromaticityY: Double?
    let normalStdChromaticity: Double?
    let normalMeanCCTKelvin: Double?
    let estimatedADCUpdatePeriodMs: Double?
    let secureEventInputVerified: Bool
    let secureInputSampleCount: Int
    let secureInputXYZValidCount: Int
    let secureInputMeanLux: Double
    let historicalLockScreenALSHIDEventsCount: Int
    let historicalLockScreenALSHIDMinLux: Double?
    let historicalLockScreenALSHIDMaxLux: Double?
    let disabledFallbackReturnsNil: Bool
    let clamshellClosedSkipsBuiltIn: Bool
    let verdict: String
}

private nonisolated func readSysctl(_ name: String) -> String {
    var size: size_t = 0
    guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return "unknown" }
    var buf = [CChar](repeating: 0, count: size)
    guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return "unknown" }
    let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
    return String(decoding: bytes, as: UTF8.self)
}

private nonisolated func stats(_ values: [Double]) -> (mean: Double, std: Double) {
    guard !values.isEmpty else { return (0, 0) }
    let m = values.reduce(0, +) / Double(values.count)
    let v = values.reduce(0) { $0 + ($1 - m) * ($1 - m) } / Double(values.count)
    return (m, v.squareRoot())
}

private nonisolated func stateLabel(_ state: ALSPresenceState) -> String {
    switch state {
    case .inactive: return "inactive"
    case .presentAtLockOnset: return "present_at_lock_onset"
    case .absent: return "absent"
    case .candidateChange: return "candidate_change"
    case .present: return "present"
    case .uncertain(let r): return "uncertain(\(r))"
    case .unavailable(let r): return "unavailable(\(r))"
    }
}

private nonisolated func eventLabel(_ event: ALSPresenceEvent) -> String {
    switch event {
    case .none: return "none"
    case .postLockDepartureConfirmed: return "post_lock_departure_confirmed"
    case .sitDownConfirmed: return "sit_down_confirmed"
    case .sustainedPresence: return "sustained_presence"
    case .departureConfirmed: return "departure_confirmed"
    case .passByRejected: return "pass_by_rejected"
    case .ambientLightingReanchored(let kind, _, _): return "ambient_reanchored(\(kind.rawValue))"
    case .degradedToUncertain(let r): return "degraded_uncertain(\(r))"
    case .degradedToUnavailable(let r): return "degraded_unavailable(\(r))"
    }
}

private nonisolated func countHistoricalLockScreenALSHIDEvents() -> (count: Int, minLux: Double?, maxLux: Double?) {
    let url = RecognizeMeSharedPaths.agentEventLogFileURL
    guard let text = try? String(contentsOf: url, encoding: .utf8) else {
        return (0, nil, nil)
    }
    var count = 0
    var minL: Double? = nil
    var maxL: Double? = nil
    let luxRegex = try? NSRegularExpression(pattern: #"lux=([0-9]+(?:\.[0-9]+)?)"#)
    for line in text.split(separator: "\n") {
        guard line.contains("source=als_hid"),
              (line.contains("\"phase\":\"authenticating\"") || line.contains("\"phase\":\"failureShakingAndCarousel\"")) else {
            continue
        }
        count += 1
        let s = String(line)
        if let match = luxRegex?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let r = Range(match.range(at: 1), in: s),
           let val = Double(s[r]) {
            minL = minL.map { min($0, val) } ?? val
            maxL = maxL.map { max($0, val) } ?? val
        }
    }
    return (count, minL, maxL)
}

private nonisolated func runVerifyReadability() -> Int32 {
    let reader = IOHIDAmbientLightSensorReader(logOnInit: false)
    let secureBridge = SecureInputBridge()

    var normalLux: [Double] = []
    var normalChrX: [Double] = []
    var normalChrY: [Double] = []
    var normalCCT: [Double] = []
    var normalXYZValid = 0

    // High-rate burst (20 ms x 40 = 800 ms) to estimate actual hardware ADC update period.
    var prevY: Double? = nil
    var adcChangeTimes: [CFTimeInterval] = []
    for _ in 0..<40 {
        if let r = reader.readCurrentLux() {
            let now = CACurrentMediaTime()
            if let py = prevY, abs(r.lux - py) > 1e-6 {
                adcChangeTimes.append(now)
            }
            prevY = r.lux
        }
        Thread.sleep(forTimeInterval: 0.02)
    }
    var adcPeriodMs: Double? = nil
    if adcChangeTimes.count >= 2 {
        let span = adcChangeTimes.last! - adcChangeTimes.first!
        adcPeriodMs = (span / Double(adcChangeTimes.count - 1)) * 1000.0
    }

    // 20 samples @ 100 ms (2.0 s) normal mode.
    for _ in 0..<20 {
        if let r = reader.readCurrentLux() {
            normalLux.append(r.lux)
            if r.hasTristimulusXYZ {
                normalXYZValid += 1
                if let chr = r.chromaticity {
                    normalChrX.append(chr.x)
                    normalChrY.append(chr.y)
                }
            }
            if let cct = r.colorTemperatureKelvin {
                normalCCT.append(cct)
            }
        }
        Thread.sleep(forTimeInterval: 0.10)
    }

    // 10 samples @ 100 ms under Carbon EnableSecureEventInput() (matching loginwindow secure input).
    let enabledOK = secureBridge.enable()
    var secureLux: [Double] = []
    var secureXYZValid = 0
    let isSecureActive = secureBridge.isEnabled
    for _ in 0..<10 {
        if let r = reader.readCurrentLux() {
            secureLux.append(r.lux)
            if r.hasTristimulusXYZ { secureXYZValid += 1 }
        }
        Thread.sleep(forTimeInterval: 0.10)
    }
    if enabledOK {
        secureBridge.disable()
    }

    // Fallback capability checks.
    let disabledReader = DisabledAmbientLightSensorReader(reason: .iokitSymbolsUnavailable)
    let disabledNil = (disabledReader.readCurrentLux() == nil && !disabledReader.isHardwareAvailable)

    let closedReader = IOHIDAmbientLightSensorReader(clamshellStateProvider: { true }, logOnInit: false)
    let closedReading = closedReader.readCurrentLux()
    let closedSafe = (closedReading == nil || closedReading?.isBuiltIn == false)

    let luxStats = stats(normalLux)
    let relJitter = luxStats.mean > 0 ? (luxStats.std / luxStats.mean) * 100.0 : 0.0
    let chrXStats = stats(normalChrX)
    let chrYStats = stats(normalChrY)
    let chrStd: Double? = (!normalChrX.isEmpty && !normalChrY.isEmpty)
        ? (chrXStats.std * chrXStats.std + chrYStats.std * chrYStats.std).squareRoot()
        : nil
    let cctMean: Double? = normalCCT.isEmpty ? nil : stats(normalCCT).mean
    let secureStats = stats(secureLux)
    let hist = countHistoricalLockScreenALSHIDEvents()

    let pass = reader.isHardwareAvailable
        && normalXYZValid == 20
        && secureXYZValid == 10
        && isSecureActive
        && disabledNil
        && closedSafe

    let report = ReadabilityProbeReport(
        timestampISO8601: RecognizeMeDateFormatting.iso8601String(),
        uid: getuid(),
        isRoot: getuid() == 0,
        hardwareModel: readSysctl("hw.model"),
        macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
        isSessionLockedDuringProbe: LockScreenSessionMonitor.queryCGSessionIsLocked(),
        alsHardwareAvailable: reader.isHardwareAvailable,
        serviceDescription: reader.serviceDescription,
        isClamshellClosed: reader.isClamshellClosed,
        normalSampleCount: normalLux.count,
        normalXYZValidCount: normalXYZValid,
        normalMeanLux: luxStats.mean,
        normalStdLux: luxStats.std,
        normalRelJitterPercent: relJitter,
        normalMeanChromaticityX: normalChrX.isEmpty ? nil : chrXStats.mean,
        normalMeanChromaticityY: normalChrY.isEmpty ? nil : chrYStats.mean,
        normalStdChromaticity: chrStd,
        normalMeanCCTKelvin: cctMean,
        estimatedADCUpdatePeriodMs: adcPeriodMs,
        secureEventInputVerified: enabledOK && isSecureActive,
        secureInputSampleCount: secureLux.count,
        secureInputXYZValidCount: secureXYZValid,
        secureInputMeanLux: secureStats.mean,
        historicalLockScreenALSHIDEventsCount: hist.count,
        historicalLockScreenALSHIDMinLux: hist.minLux,
        historicalLockScreenALSHIDMaxLux: hist.maxLux,
        disabledFallbackReturnsNil: disabledNil,
        clamshellClosedSkipsBuiltIn: closedSafe,
        verdict: pass ? "PASS_READABLE_CIE_XYZ" : "FAIL_UNAVAILABLE"
    )

    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted, .sortedKeys]
    if let data = try? enc.encode(report), let json = String(data: data, encoding: .utf8) {
        print(json)
    }
    return pass ? 0 : 1
}

private nonisolated func runLiveCapture(
    durationSeconds: Double,
    label: String,
    outputPath: String,
    provenance: String
) -> Int32 {
    let reader = IOHIDAmbientLightSensorReader(logOnInit: false)
    let hidReader = SystemLockScreenHIDInputReader()
    let secureBridge = SecureInputBridge()
    var sm = ALSPresenceStateMachine()

    let outURL = URL(fileURLWithPath: outputPath)
    try? FileManager.default.createDirectory(
        at: outURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
    )

    let t0 = CACurrentMediaTime()
    let initial = reader.readCurrentLux()
    sm.beginCycle(
        timestamp: t0,
        initialReading: initial,
        entryMode: .strictObservation,
        userPresentAtLockOnset: label == "using_computer"
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var lines: [String] = []
    let totalSamples = max(1, Int((durationSeconds / 0.10).rounded()))

    for idx in 0..<totalSamples {
        let now = CACurrentMediaTime()
        let elapsedMs = (now - t0) * 1000.0
        let hidSnap = hidReader.readSnapshot()
        let locked = LockScreenSessionMonitor.queryCGSessionIsLocked()
        let secInput = secureBridge.isEnabled

        if let r = reader.readCurrentLux() {
            let ev = (idx == 0)
                ? ALSPresenceEvent.none
                : sm.ingest(reading: r, timestamp: now, recentHIDActivity: hidSnap.minInteractionAgeSeconds < 1.5)
            let chr = r.chromaticity
            let rec = LiveALSSampleRecord(
                timestampISO8601: RecognizeMeDateFormatting.iso8601String(),
                epochSeconds: Date().timeIntervalSince1970,
                elapsedMs: (elapsedMs * 10.0).rounded() / 10.0,
                provenance: provenance,
                sceneLabel: label,
                sessionLocked: locked,
                secureInputEnabled: secInput,
                hidMinIdleSeconds: (min(hidSnap.minInteractionAgeSeconds, 9999.0) * 100.0).rounded() / 100.0,
                serviceClass: r.serviceClass,
                clientType: r.clientTypeName,
                isBuiltIn: r.isBuiltIn,
                levelLux: r.levelLux,
                resolvedLux: r.lux,
                cieX: r.cieX,
                cieY: r.cieYLux,
                cieZ: r.cieZ,
                chromaticityX: chr?.x,
                chromaticityY: chr?.y,
                blueRatioZOverY: r.blueRatioZOverY,
                cctKelvin: r.colorTemperatureKelvin,
                rawCh0: r.rawChannels?[0],
                rawCh1: r.rawChannels?[1],
                rawCh2: r.rawChannels?[2],
                rawCh3: r.rawChannels?[3],
                stateMachineState: stateLabel(sm.state),
                stateMachineEvent: eventLabel(ev)
            )
            if let data = try? encoder.encode(rec), let s = String(data: data, encoding: .utf8) {
                lines.append(s)
            }
        }
        if idx + 1 < totalSamples {
            Thread.sleep(forTimeInterval: 0.10)
        }
    }

    do {
        let payload = lines.joined(separator: "\n") + "\n"
        try payload.write(to: outURL, atomically: true, encoding: .utf8)
        print("Captured \(lines.count) live hardware ALS samples (\(label)) -> \(outURL.path)")
        return 0
    } catch {
        fputs("ERROR writing \(outURL.path): \(error)\n", stderr)
        return 1
    }
}

private nonisolated func runInteractiveCapture(outputPath: String) -> Int32 {
    let labelMap: [Character: String] = [
        "0": "empty_baseline",
        "1": "sit_down",
        "2": "using_computer",
        "3": "leave",
        "4": "pass_by",
        "5": "light_on",
        "6": "light_off",
        "7": "curtain_open",
        "8": "curtain_close",
    ]
    print("ALS Interactive Scene Collector (zero camera, numeric CIE XYZ only)")
    print("Keys: 0=empty_baseline 1=sit_down 2=using_computer 3=leave 4=pass_by 5=light_on 6=light_off 7=curtain_open 8=curtain_close q=quit")
    print("Output: \(outputPath)")

    var origTerm = termios()
    let hasTTY = (isatty(STDIN_FILENO) != 0)
    if hasTTY {
        tcgetattr(STDIN_FILENO, &origTerm)
        var raw = origTerm
        raw.c_lflag &= ~UInt(ICANON | ECHO)
        tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    }
    defer {
        if hasTTY {
            tcsetattr(STDIN_FILENO, TCSANOW, &origTerm)
        }
    }
    let origFlags = fcntl(STDIN_FILENO, F_GETFL)
    _ = fcntl(STDIN_FILENO, F_SETFL, origFlags | O_NONBLOCK)
    defer { _ = fcntl(STDIN_FILENO, F_SETFL, origFlags) }

    let reader = IOHIDAmbientLightSensorReader(logOnInit: false)
    let hidReader = SystemLockScreenHIDInputReader()
    let secureBridge = SecureInputBridge()
    var sm = ALSPresenceStateMachine()
    let t0 = CACurrentMediaTime()
    sm.beginCycle(
        timestamp: t0,
        initialReading: reader.readCurrentLux(),
        entryMode: .strictObservation,
        userPresentAtLockOnset: false
    )

    var currentLabel = "empty_baseline"
    var lines: [String] = []
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]

    while true {
        var ch: UInt8 = 0
        while read(STDIN_FILENO, &ch, 1) == 1 {
            let scalar = Character(UnicodeScalar(ch))
            if scalar == "q" || scalar == "Q" {
                let outURL = URL(fileURLWithPath: outputPath)
                try? FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                let payload = lines.joined(separator: "\n") + "\n"
                try? payload.write(to: outURL, atomically: true, encoding: .utf8)
                print("\nSaved \(lines.count) labeled samples -> \(outputPath)")
                return 0
            }
            if let mapped = labelMap[scalar] {
                currentLabel = mapped
                print("\n[LABEL -> \(currentLabel)]")
            }
        }

        let now = CACurrentMediaTime()
        if let r = reader.readCurrentLux() {
            let hidSnap = hidReader.readSnapshot()
            let ev = sm.ingest(reading: r, timestamp: now, recentHIDActivity: hidSnap.minInteractionAgeSeconds < 1.5)
            let chr = r.chromaticity
            let rec = LiveALSSampleRecord(
                timestampISO8601: RecognizeMeDateFormatting.iso8601String(),
                epochSeconds: Date().timeIntervalSince1970,
                elapsedMs: ((now - t0) * 10000.0).rounded() / 10.0,
                provenance: "hardware_live_manual_session",
                sceneLabel: currentLabel,
                sessionLocked: LockScreenSessionMonitor.queryCGSessionIsLocked(),
                secureInputEnabled: secureBridge.isEnabled,
                hidMinIdleSeconds: (min(hidSnap.minInteractionAgeSeconds, 9999.0) * 100.0).rounded() / 100.0,
                serviceClass: r.serviceClass,
                clientType: r.clientTypeName,
                isBuiltIn: r.isBuiltIn,
                levelLux: r.levelLux,
                resolvedLux: r.lux,
                cieX: r.cieX,
                cieY: r.cieYLux,
                cieZ: r.cieZ,
                chromaticityX: chr?.x,
                chromaticityY: chr?.y,
                blueRatioZOverY: r.blueRatioZOverY,
                cctKelvin: r.colorTemperatureKelvin,
                rawCh0: r.rawChannels?[0],
                rawCh1: r.rawChannels?[1],
                rawCh2: r.rawChannels?[2],
                rawCh3: r.rawChannels?[3],
                stateMachineState: stateLabel(sm.state),
                stateMachineEvent: eventLabel(ev)
            )
            if let data = try? encoder.encode(rec), let s = String(data: data, encoding: .utf8) {
                lines.append(s)
            }
            if lines.count % 5 == 0 {
                print(String(
                    format: "\r[%@] t=%.1fs Y=%.2f X=%.2f Z=%.2f state=%@ event=%@     ",
                    currentLabel, now - t0, r.lux, r.cieX ?? -1, r.cieZ ?? -1, stateLabel(sm.state), eventLabel(ev)
                ), terminator: "")
                fflush(stdout)
            }
        }
        Thread.sleep(forTimeInterval: 0.10)
    }
}

@main
struct ALSSceneCollectorMain {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--verify-readability") {
            exit(runVerifyReadability())
        }

        if let capIdx = args.firstIndex(of: "--capture-live"), capIdx + 1 < args.count {
            let secs = Double(args[capIdx + 1]) ?? 5.0
            let label = args.firstIndex(of: "--label").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } ?? "using_computer"
            let outPath = args.firstIndex(of: "--output").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                ?? "docs/als-presence-experiment/logs/hardware_live_als_xyz.jsonl"
            exit(runLiveCapture(
                durationSeconds: max(1.0, secs),
                label: label,
                outputPath: outPath,
                provenance: "hardware_live_apple_spu_vd6286"
            ))
        }

        if args.contains("--interactive") {
            let outPath = args.firstIndex(of: "--output").flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
                ?? "docs/als-presence-experiment/logs/manual_scene_capture.jsonl"
            exit(runInteractiveCapture(outputPath: outPath))
        }

        print("Usage:")
        print("  als_scene_collector --verify-readability")
        print("  als_scene_collector --capture-live <seconds> --label <scene> --output <file.jsonl>")
        print("  als_scene_collector --interactive --output <file.jsonl>")
        exit(2)
    }
}
