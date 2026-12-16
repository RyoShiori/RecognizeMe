// SPDX-License-Identifier: GPL-3.0-only
//
//  AmbientLightSensorReader.swift
//  RecognizeMe
//
//  Read-only Apple Silicon Ambient Light Sensor (ALS) reader via IOKit HID Event System:
//    - Matches `PrimaryUsagePage = 0xFF00, PrimaryUsage = 0x04` and polls
//      `IOHIDServiceClientCopyEvent(service, kIOHIDEventTypeAmbientLightSensor, nil, 0)`.
//    - Strictly read-only: never mutates `ReportInterval`, `BatchInterval`, or IORegistry/HID state.
//    - Gracefully falls back to EXIF ISO 2720 + Y-plane estimation when ALS is unavailable.
//

import Darwin
import Foundation
import IOKit
import os
import Synchronization

// MARK: - Lighting Supply Source & Fallback Contracts

/// Authoritative indicator of which signal path supplied `ExposureLightingEstimate.estimatedLux`.
/// Never mislabels EXIF estimation as hardware ALS.
nonisolated enum LightingSignalSource: String, Codable, Equatable, Hashable, Sendable {
    /// Direct hardware reading from Apple Silicon SPU Ambient Light Sensor via IOHIDEventSystem.
    case alsDirect = "als_hid"
    /// Fallback software estimation from camera EXIF exposure metadata (ISO 2720) + Y-plane luminance.
    case exifFallback = "exif_fallback"
}

/// Explicit machine-readable reason why direct ALS supply fell back to EXIF estimation.
nonisolated enum ALSFallbackReason: String, Codable, Equatable, Hashable, Sendable {
    /// Direct ALS disabled explicitly (e.g., `RECOGNIZEME_DISABLE_ALS=1` or configuration override).
    case disabledByConfiguration = "disabled_by_configuration"
    /// Private IOKit HID Event System C symbols could not be resolved via `dlopen`/`dlsym`.
    case iokitSymbolsUnavailable = "iokit_symbols_unavailable"
    /// `IOHIDEventSystemClient` creation failed (e.g., sandbox policy tightened by OS).
    case hidClientUnavailable = "hid_client_unavailable"
    /// No readable built-in ALS HID service matched `0xFF00 / 0x04` (e.g., Mac without ALS).
    case sensorServiceNotFound = "sensor_service_not_found"
    /// Built-in laptop lid is closed (clamshell mode) and no external display ALS is available.
    case clamshellClosed = "clamshell_closed"
    /// `IOHIDServiceClientCopyEvent` returned NULL or a non-finite/negative illuminance reading.
    case eventReadFailed = "event_read_failed"
}

/// Single calibrated hardware reading from the macOS Ambient Light Sensor.
nonisolated struct ALSReading: Equatable, Sendable {
    /// Calibrated photopic ambient illuminance in lux (`lx`).
    /// Uses continuous CIE Y (`ColorComponent1`, `ColorSpace == 1`) when consistent with integer `Level`,
    /// preserving sub-lux precision around the 14/10 lux threshold; otherwise uses `Double(levelLux)`.
    let lux: Double
    /// Integer `kIOHIDEventFieldAmbientLightSensorLevel` (`0x0C0000`) reported by the driver (`lx`).
    let levelLux: Int64
    /// Floating-point `kIOHIDEventFieldAmbientLightColorComponent0` (`0x0C0007`, CIE 1931 X) when `ColorSpace == 1`.
    let cieX: Double?
    /// Floating-point `kIOHIDEventFieldAmbientLightColorComponent1` (`0x0C0008`, CIE 1931 Y in `lx`) when `ColorSpace == 1`.
    let cieYLux: Double?
    /// Floating-point `kIOHIDEventFieldAmbientLightColorComponent2` (`0x0C0009`, CIE 1931 Z) when `ColorSpace == 1`.
    let cieZ: Double?
    /// Driver-reported Correlated Color Temperature in Kelvin (`0x0C000A`) when finite and positive.
    let colorTemperatureKelvin: Double?
    /// Optional 4-channel raw spectral sensor counts (`0x0C0001...0x0C0004`, e.g., `AppleSPUVD6286`).
    let rawChannels: SIMD4<Int64>?
    /// Mach absolute timestamp ticks reported on the HID event (`IOHIDEventGetTimeStamp`).
    let timestampTicks: UInt64
    /// Matched IOKit driver class / descriptor (e.g., `"AppleSPUVD6286"`).
    let serviceClass: String
    /// Active HID event system client mode (e.g., `"RateControlled"` or `"Monitor"`).
    let clientTypeName: String
    /// Whether the matched HID ALS service reports `Built-In == true`.
    let isBuiltIn: Bool

    init(
        lux: Double,
        levelLux: Int64,
        cieYLux: Double?,
        timestampTicks: UInt64,
        serviceClass: String,
        clientTypeName: String,
        isBuiltIn: Bool = false,
        cieX: Double? = nil,
        cieZ: Double? = nil,
        colorTemperatureKelvin: Double? = nil,
        rawChannels: SIMD4<Int64>? = nil
    ) {
        self.lux = lux
        self.levelLux = levelLux
        self.cieX = cieX
        self.cieYLux = cieYLux
        self.cieZ = cieZ
        self.colorTemperatureKelvin = colorTemperatureKelvin
        self.rawChannels = rawChannels
        self.timestampTicks = timestampTicks
        self.serviceClass = serviceClass
        self.clientTypeName = clientTypeName
        self.isBuiltIn = isBuiltIn
    }

    /// `true` when all three finite non-negative CIE 1931 XYZ tristimulus components are present.
    var hasTristimulusXYZ: Bool {
        guard let x = cieX, let y = cieYLux, let z = cieZ else { return false }
        return x.isFinite && y.isFinite && z.isFinite && x >= 0.0 && y >= 0.0 && z >= 0.0
    }

    /// Sum `X + Y + Z` of CIE 1931 tristimulus components when available.
    var tristimulusSum: Double? {
        guard let x = cieX, let y = cieYLux, let z = cieZ,
              x.isFinite, y.isFinite, z.isFinite, x >= 0.0, y >= 0.0, z >= 0.0 else {
            return nil
        }
        return x + y + z
    }

    /// CIE 1931 `(x, y, z)` chromaticity coordinates strictly when `X + Y + Z >= 0.05` (above dark-current noise floor).
    var chromaticity: (x: Double, y: Double, z: Double)? {
        guard let x = cieX, let y = cieYLux, let z = cieZ,
              let sum = tristimulusSum, sum >= 0.05 else {
            return nil
        }
        return (x / sum, y / sum, z / sum)
    }

    /// Ratio `Z / max(Y, 0.05)` capturing blue-band screen backscatter enrichment when `(Y + Z) >= 0.05`.
    var blueRatioZOverY: Double? {
        guard let y = cieYLux, let z = cieZ,
              y.isFinite, z.isFinite, y >= 0.0, z >= 0.0, (y + z) >= 0.05 else {
            return nil
        }
        return z / max(y, 0.05)
    }
}

/// Strictly read-only diagnostic summary for a single discovered HID ambient light sensor.
nonisolated struct ALSServiceDiagnostic: Codable, Equatable, Sendable {
    let ioClass: String
    let product: String?
    let isBuiltIn: Bool
    let clientTypeName: String
    let levelLux: Int64?
    let cieX: Double?
    let cieYLux: Double?
    let cieZ: Double?
    let colorTemperatureKelvin: Double?
    let resolvedLux: Double?
    let timestampTicks: UInt64?

    init(
        ioClass: String,
        product: String?,
        isBuiltIn: Bool,
        clientTypeName: String,
        levelLux: Int64?,
        cieYLux: Double?,
        resolvedLux: Double?,
        timestampTicks: UInt64?,
        cieX: Double? = nil,
        cieZ: Double? = nil,
        colorTemperatureKelvin: Double? = nil
    ) {
        self.ioClass = ioClass
        self.product = product
        self.isBuiltIn = isBuiltIn
        self.clientTypeName = clientTypeName
        self.levelLux = levelLux
        self.cieX = cieX
        self.cieYLux = cieYLux
        self.cieZ = cieZ
        self.colorTemperatureKelvin = colorTemperatureKelvin
        self.resolvedLux = resolvedLux
        self.timestampTicks = timestampTicks
    }
}

/// Strictly read-only snapshot of all ambient light sensors and laptop lid state for diagnostics.
nonisolated struct ALSDiagnosticsSnapshot: Codable, Equatable, Sendable {
    let appleClamshellClosed: Bool?
    let activeServiceDescription: String
    let unavailableReason: String?
    let services: [ALSServiceDiagnostic]
}

/// Injectable abstraction over hardware ALS reading for production and deterministic fallback/hysteresis tests.
nonisolated protocol AmbientLightSensorProviding: AnyObject, Sendable {
    /// `true` when an ALS HID service handle is currently connected and ready to read.
    var isHardwareAvailable: Bool { get }
    /// Non-nil reason when hardware ALS is disabled or could not be connected / read.
    var unavailableReason: ALSFallbackReason? { get }
    /// Human-readable service descriptor for diagnostics and logs.
    var serviceDescription: String { get }
    /// Performs a fast, read-only poll of the current ambient illuminance in lux.
    /// Returns `nil` whenever direct ALS is disabled, unavailable, or fails to produce a valid sample.
    func readCurrentLux() -> ALSReading?
    /// Current laptop clamshell state (`true` when built-in lid is closed, `nil` on desktops or unavailable).
    var isClamshellClosed: Bool? { get }
}

nonisolated extension AmbientLightSensorProviding {
    var isClamshellClosed: Bool? { nil }
}

// MARK: - Disabled / Static Stub Provider (For Fallback Testing & Opt-Out Config)

nonisolated final class DisabledAmbientLightSensorReader: AmbientLightSensorProviding {
    let isHardwareAvailable: Bool = false
    let unavailableReason: ALSFallbackReason?
    let serviceDescription: String

    init(reason: ALSFallbackReason = .disabledByConfiguration) {
        self.unavailableReason = reason
        self.serviceDescription = "disabled(\(reason.rawValue))"
    }

    func readCurrentLux() -> ALSReading? {
        nil
    }
}

// MARK: - Production Read-Only IOHIDEventSystem ALS Reader

nonisolated final class IOHIDAmbientLightSensorReader: AmbientLightSensorProviding, @unchecked Sendable {

    // Private IOKit HID Event System C function signatures (resolved dynamically via `dlsym`).
    private typealias CreateWithTypeFn = @convention(c) (CFAllocator?, Int32, CFDictionary?) -> UnsafeMutableRawPointer?
    private typealias CreateClientFn = @convention(c) (CFAllocator?) -> UnsafeMutableRawPointer?
    private typealias SetMatchingFn = @convention(c) (UnsafeMutableRawPointer, CFDictionary) -> Void
    private typealias CopyServicesFn = @convention(c) (UnsafeMutableRawPointer) -> UnsafeMutableRawPointer?
    private typealias ServiceCopyPropertyFn = @convention(c) (UnsafeMutableRawPointer, CFString) -> UnsafeMutableRawPointer?
    private typealias ServiceCopyEventFn = @convention(c) (UnsafeMutableRawPointer, Int64, UnsafeMutableRawPointer?, Int32) -> UnsafeMutableRawPointer?
    private typealias EventGetFloatFn = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Double
    private typealias EventGetIntFn = @convention(c) (UnsafeMutableRawPointer, UInt32) -> Int64
    private typealias EventGetTimestampFn = @convention(c) (UnsafeMutableRawPointer) -> UInt64

    /// Apple HID Event constants for `kIOHIDEventTypeAmbientLightSensor = 12`.
    private enum HIDConstants {
        static let appleVendorUsagePage = 0xFF00 // 65280
        static let ambientLightUsage = 0x04      // 4
        static let eventTypeAmbientLightSensor: Int64 = 12
        static let fieldBase: UInt32 = 12 << 16  // 0x000C0000
        static let fieldLevel: UInt32 = fieldBase | 0
        static let fieldChannel0: UInt32 = fieldBase | 1
        static let fieldChannel1: UInt32 = fieldBase | 2
        static let fieldChannel2: UInt32 = fieldBase | 3
        static let fieldChannel3: UInt32 = fieldBase | 4
        static let fieldColorSpace: UInt32 = fieldBase | 6
        static let fieldColorComponent0: UInt32 = fieldBase | 7 // CIE X when ColorSpace == 1
        static let fieldColorComponent1: UInt32 = fieldBase | 8 // CIE Y (photopic lux) when ColorSpace == 1
        static let fieldColorComponent2: UInt32 = fieldBase | 9 // CIE Z when ColorSpace == 1
        static let fieldColorTemperature: UInt32 = fieldBase | 10 // Correlated Color Temperature (K)
        static let colorSpaceXYZ: Int64 = 1

        // IOHIDEventSystemClient type values:
        // 0=Administrative, 1=Monitor, 2=Passive, 3=Rate Controlled, 4=Simple
        static let clientTypeMonitor: Int32 = 1
        static let clientTypeRateControlled: Int32 = 3
    }

    private struct ResolvedSymbols {
        let createWithType: CreateWithTypeFn?
        let createClient: CreateClientFn?
        let setMatching: SetMatchingFn
        let copyServices: CopyServicesFn
        let copyProperty: ServiceCopyPropertyFn?
        let copyEvent: ServiceCopyEventFn
        let getFloat: EventGetFloatFn
        let getInt: EventGetIntFn
        let getTimestamp: EventGetTimestampFn?
    }

    private struct SensorState: @unchecked Sendable {
        var clientRef: UnsafeMutableRawPointer?
        var serviceObject: AnyObject?
        var matchedServiceClass: String = "unavailable"
        var matchedServiceIsBuiltIn: Bool = false
        var activeClientTypeName: String = "none"
        var lastUnavailableReason: ALSFallbackReason?
        var lastReprobeTime: CFAbsoluteTime = 0
        var cachedClamshellClosed: Bool? = nil
        var lastClamshellQueryTime: CFAbsoluteTime = 0
    }

    private static let logger = Logger(subsystem: "ryo.RecognizeMe", category: "Lighting")

    private let state = Mutex<SensorState>(SensorState())
    private let iokitHandle: UnsafeMutableRawPointer?
    private let symbols: ResolvedSymbols?
    private let reprobeCooldownSeconds: CFAbsoluteTime = 2.0
    private let clamshellCacheTTLSeconds: CFAbsoluteTime
    private let clamshellStateProvider: @Sendable () -> Bool?

    /// Read-only query of `IOPMrootDomain`'s `AppleClamshellState` (`true` when built-in laptop lid is closed).
    static func queryAppleClamshellState() -> Bool? {
        guard let matching = IOServiceMatching("IOPMrootDomain") else { return nil }
        let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        guard service != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(service) }
        guard let prop = IORegistryEntryCreateCFProperty(
            service,
            "AppleClamshellState" as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        return (prop as? NSNumber)?.boolValue
    }

    /// Factory respecting `FaceCaptureConfiguration.enablesDirectALS` (and `RECOGNIZEME_DISABLE_ALS=1` in Debug).
    static func makeDefault(enabled: Bool = true) -> any AmbientLightSensorProviding {
        #if DEBUG
        let envDisabled = ProcessInfo.processInfo.environment["RECOGNIZEME_DISABLE_ALS"] == "1"
        #else
        let envDisabled = false
        #endif
        guard enabled && !envDisabled else {
            logger.info("[ALS] Disabled by configuration/env -> using exif_fallback (reason=disabled_by_configuration)")
            return DisabledAmbientLightSensorReader(reason: .disabledByConfiguration)
        }
        return IOHIDAmbientLightSensorReader()
    }

    init(
        clamshellStateProvider: (@Sendable () -> Bool?)? = nil,
        clamshellCacheTTLSeconds: CFAbsoluteTime? = nil,
        logOnInit: Bool = true
    ) {
        if let customProvider = clamshellStateProvider {
            self.clamshellStateProvider = customProvider
            self.clamshellCacheTTLSeconds = clamshellCacheTTLSeconds ?? 0.0
        } else {
            self.clamshellStateProvider = IOHIDAmbientLightSensorReader.queryAppleClamshellState
            self.clamshellCacheTTLSeconds = clamshellCacheTTLSeconds ?? 0.5
        }
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            self.iokitHandle = nil
            self.symbols = nil
            self.state.withLock { $0.lastUnavailableReason = .iokitSymbolsUnavailable }
            if logOnInit {
                Self.logger.notice("[ALS] Unavailable: dlopen(IOKit) failed -> source=exif_fallback reason=iokit_symbols_unavailable")
            }
            return
        }
        self.iokitHandle = handle

        let createWithType = Self.loadSymbol(handle, "IOHIDEventSystemClientCreateWithType", as: CreateWithTypeFn.self)
        let createClient = Self.loadSymbol(handle, "IOHIDEventSystemClientCreate", as: CreateClientFn.self)

        guard (createWithType != nil || createClient != nil),
              let setMatching = Self.loadSymbol(handle, "IOHIDEventSystemClientSetMatching", as: SetMatchingFn.self),
              let copyServices = Self.loadSymbol(handle, "IOHIDEventSystemClientCopyServices", as: CopyServicesFn.self),
              let copyEvent = Self.loadSymbol(handle, "IOHIDServiceClientCopyEvent", as: ServiceCopyEventFn.self),
              let getFloat = Self.loadSymbol(handle, "IOHIDEventGetFloatValue", as: EventGetFloatFn.self),
              let getInt = Self.loadSymbol(handle, "IOHIDEventGetIntegerValue", as: EventGetIntFn.self) else {
            self.symbols = nil
            self.state.withLock { $0.lastUnavailableReason = .iokitSymbolsUnavailable }
            if logOnInit {
                Self.logger.notice("[ALS] Unavailable: required IOHIDEventSystem symbols missing -> source=exif_fallback reason=iokit_symbols_unavailable")
            }
            return
        }

        let resolvedSymbols = ResolvedSymbols(
            createWithType: createWithType,
            createClient: createClient,
            setMatching: setMatching,
            copyServices: copyServices,
            copyProperty: Self.loadSymbol(handle, "IOHIDServiceClientCopyProperty", as: ServiceCopyPropertyFn.self),
            copyEvent: copyEvent,
            getFloat: getFloat,
            getInt: getInt,
            getTimestamp: Self.loadSymbol(handle, "IOHIDEventGetTimeStamp", as: EventGetTimestampFn.self)
        )
        self.symbols = resolvedSymbols

        let initialClamshell = self.clamshellStateProvider()
        let now = CFAbsoluteTimeGetCurrent()
        let (initialReading, desc, reason) = state.withLock { s -> (ALSReading?, String, ALSFallbackReason?) in
            s.cachedClamshellClosed = initialClamshell
            s.lastClamshellQueryTime = now
            let reading = Self.connectLocked(state: &s, symbols: resolvedSymbols, clamshellClosed: initialClamshell == true)
            return (reading, Self.describeLocked(state: s), s.lastUnavailableReason)
        }

        if logOnInit {
            if let reading = initialReading {
                let luxFormatted = String(format: "%.2f", reading.lux)
                Self.logger.info(
                    "[ALS] Connected: source=als_hid service=\(desc, privacy: .public) initialLux=\(luxFormatted, privacy: .public) level=\(reading.levelLux, privacy: .public)"
                )
            } else {
                let unavailableReason = reason ?? .sensorServiceNotFound
                if unavailableReason == .sensorServiceNotFound {
                    Self.logger.info("[ALS] No hardware sensor detected; using exif_fallback")
                } else {
                    Self.logger.notice(
                        "[ALS] Unavailable on startup: source=exif_fallback reason=\(unavailableReason.rawValue, privacy: .public)"
                    )
                }
            }
        }
    }

    deinit {
        state.withLock { Self.releaseClientLocked(state: &$0) }
        if let handle = iokitHandle {
            dlclose(handle)
        }
    }

    var isHardwareAvailable: Bool {
        state.withLock { $0.clientRef != nil && $0.serviceObject != nil }
    }

    var unavailableReason: ALSFallbackReason? {
        state.withLock { $0.lastUnavailableReason }
    }

    var serviceDescription: String {
        state.withLock { Self.describeLocked(state: $0) }
    }

    var isClamshellClosed: Bool? {
        cachedClamshellState()
    }

    private func cachedClamshellState() -> Bool? {
        let now = CFAbsoluteTimeGetCurrent()
        let ttl = clamshellCacheTTLSeconds
        if ttl > 0 {
            let cached: (valid: Bool, value: Bool?) = state.withLock { s in
                if s.lastClamshellQueryTime > 0 && (now - s.lastClamshellQueryTime) < ttl {
                    return (true, s.cachedClamshellClosed)
                }
                return (false, nil)
            }
            if cached.valid {
                return cached.value
            }
        }
        let fresh = clamshellStateProvider()
        state.withLock { s in
            s.cachedClamshellClosed = fresh
            s.lastClamshellQueryTime = now
        }
        return fresh
    }

    func readCurrentLux() -> ALSReading? {
        let syms = symbols
        let cooldown = reprobeCooldownSeconds
        let clamshellClosed = (cachedClamshellState() == true)
        return state.withLock { s in
            guard let syms else {
                s.lastUnavailableReason = .iokitSymbolsUnavailable
                return nil
            }

            // Never trust a built-in MacBook ALS while the laptop lid is closed (it reads 0 lx inside
            // the closed clamshell); drop it immediately and probe for an external display ALS instead.
            if s.serviceObject != nil && s.matchedServiceIsBuiltIn && clamshellClosed {
                Self.releaseClientLocked(state: &s)
                s.matchedServiceClass = "unavailable"
                s.matchedServiceIsBuiltIn = false
                s.activeClientTypeName = "none"
                s.lastUnavailableReason = .clamshellClosed
            }

            if let svcObj = s.serviceObject {
                if let reading = Self.readFromServiceLocked(svcObj, symbols: syms, state: s) {
                    s.lastUnavailableReason = nil
                    return reading
                }
                // Service handle stopped returning valid events (e.g., sleep/wake or clamshell transition).
                s.lastUnavailableReason = .eventReadFailed
            }

            // Throttled reconnect attempt: back off to 60 s on cameraless desktops lacking ALS hardware
            // (`.sensorServiceNotFound`, while still re-checking slowly in case a Studio Display is plugged in).
            let effectiveCooldown = (s.lastUnavailableReason == .sensorServiceNotFound)
                ? max(cooldown, 60.0)
                : cooldown
            let now = CFAbsoluteTimeGetCurrent()
            if now - s.lastReprobeTime >= effectiveCooldown {
                s.lastReprobeTime = now
                if let recovered = Self.connectLocked(state: &s, symbols: syms, clamshellClosed: clamshellClosed) {
                    s.lastUnavailableReason = nil
                    return recovered
                }
            }

            return nil
        }
    }

    /// Collects a strictly read-only snapshot of all HID ambient light sensors and clamshell state
    /// for diagnostic exports without mutating any IOKit/HID properties.
    static func collectDiagnosticsSnapshot() -> ALSDiagnosticsSnapshot {
        let clamshell = queryAppleClamshellState()
        let reader = IOHIDAmbientLightSensorReader(logOnInit: false)
        let activeDesc = reader.serviceDescription
        let unavailReason = reader.unavailableReason?.rawValue

        guard let syms = reader.symbols else {
            return ALSDiagnosticsSnapshot(
                appleClamshellClosed: clamshell,
                activeServiceDescription: activeDesc,
                unavailableReason: unavailReason,
                services: []
            )
        }

        let matching: CFDictionary = [
            "PrimaryUsagePage": HIDConstants.appleVendorUsagePage,
            "PrimaryUsage": HIDConstants.ambientLightUsage,
        ] as CFDictionary

        let candidateFactories = makeCandidateClientFactories(symbols: syms)
        var fallbackCollected: [ALSServiceDiagnostic] = []
        for candidate in candidateFactories {
            guard let ref = candidate.make() else { continue }
            defer { Unmanaged<AnyObject>.fromOpaque(ref).release() }
            syms.setMatching(ref, matching)
            guard let servicesPtr = syms.copyServices(ref),
                  let services = Unmanaged<AnyObject>.fromOpaque(servicesPtr).takeRetainedValue() as? [AnyObject],
                  !services.isEmpty else {
                continue
            }

            var currentCollected: [ALSServiceDiagnostic] = []
            for svcObj in services {
                let ioClass = stringProperty(svcObj, key: "IOClass", copyProperty: syms.copyProperty) ?? "IOHIDService"
                let product = stringProperty(svcObj, key: "Product", copyProperty: syms.copyProperty)
                let isBuiltIn = boolProperty(svcObj, key: "Built-In", copyProperty: syms.copyProperty) ?? false
                var probeState = SensorState()
                probeState.matchedServiceClass = ioClass
                probeState.matchedServiceIsBuiltIn = isBuiltIn
                probeState.activeClientTypeName = candidate.name
                let reading = readFromServiceLocked(svcObj, symbols: syms, state: probeState)
                currentCollected.append(ALSServiceDiagnostic(
                    ioClass: ioClass,
                    product: product,
                    isBuiltIn: isBuiltIn,
                    clientTypeName: candidate.name,
                    levelLux: reading?.levelLux,
                    cieYLux: reading?.cieYLux,
                    resolvedLux: reading?.lux,
                    timestampTicks: reading?.timestampTicks,
                    cieX: reading?.cieX,
                    cieZ: reading?.cieZ,
                    colorTemperatureKelvin: reading?.colorTemperatureKelvin
                ))
            }
            if currentCollected.contains(where: { $0.resolvedLux != nil }) {
                return ALSDiagnosticsSnapshot(
                    appleClamshellClosed: clamshell,
                    activeServiceDescription: activeDesc,
                    unavailableReason: unavailReason,
                    services: currentCollected
                )
            }
            if fallbackCollected.isEmpty {
                fallbackCollected = currentCollected
            }
        }

        return ALSDiagnosticsSnapshot(
            appleClamshellClosed: clamshell,
            activeServiceDescription: activeDesc,
            unavailableReason: unavailReason,
            services: fallbackCollected
        )
    }

    // MARK: - Private IOHID Helpers (Strictly Read-Only, Called Under `state` Mutex)

    /// Lazily constructs IOHID client factories in priority order (`RateControlled` first -> zero unsolicited
    /// background HID event dispatch; `Monitor` / `Default` allocated ONLY if `RateControlled` fails).
    private static func makeCandidateClientFactories(
        symbols syms: ResolvedSymbols
    ) -> [(name: String, make: () -> UnsafeMutableRawPointer?)] {
        var factories: [(name: String, make: () -> UnsafeMutableRawPointer?)] = []
        if let createWithType = syms.createWithType {
            factories.append(("RateControlled", {
                createWithType(kCFAllocatorDefault, HIDConstants.clientTypeRateControlled, nil)
            }))
            factories.append(("Monitor", {
                createWithType(kCFAllocatorDefault, HIDConstants.clientTypeMonitor, nil)
            }))
        } else if let createClient = syms.createClient {
            factories.append(("Default", {
                createClient(kCFAllocatorDefault)
            }))
        }
        return factories
    }

    private static func connectLocked(
        state s: inout SensorState,
        symbols syms: ResolvedSymbols?,
        clamshellClosed: Bool
    ) -> ALSReading? {
        releaseClientLocked(state: &s)
        guard let syms else {
            s.lastUnavailableReason = .iokitSymbolsUnavailable
            return nil
        }

        let matching: CFDictionary = [
            "PrimaryUsagePage": HIDConstants.appleVendorUsagePage,
            "PrimaryUsage": HIDConstants.ambientLightUsage,
        ] as CFDictionary

        let candidateFactories = makeCandidateClientFactories(symbols: syms)
        guard !candidateFactories.isEmpty else {
            s.lastUnavailableReason = .hidClientUnavailable
            return nil
        }

        var sawAnyClient = false
        var sawAnyService = false
        var skippedBuiltInDueToClamshell = false

        for candidate in candidateFactories {
            guard let ref = candidate.make() else { continue }
            sawAnyClient = true
            syms.setMatching(ref, matching)
            guard let servicesPtr = syms.copyServices(ref),
                  let services = Unmanaged<AnyObject>.fromOpaque(servicesPtr).takeRetainedValue() as? [AnyObject],
                  !services.isEmpty else {
                Unmanaged<AnyObject>.fromOpaque(ref).release()
                continue
            }
            sawAnyService = true

            // Prefer built-in SPU ALS when lid is open; skip built-in ALS when clamshell lid is closed
            // so external displays (e.g. Studio Display) or EXIF/luminance fallback take over cleanly.
            let annotatedServices: [(service: AnyObject, isBuiltIn: Bool)] = services.map { svc in
                (svc, boolProperty(svc, key: "Built-In", copyProperty: syms.copyProperty) ?? false)
            }
            let eligibleServices: [(service: AnyObject, isBuiltIn: Bool)]
            if clamshellClosed {
                let externalOnly = annotatedServices.filter { !$0.isBuiltIn }
                if externalOnly.count < annotatedServices.count {
                    skippedBuiltInDueToClamshell = true
                }
                eligibleServices = externalOnly
            } else {
                eligibleServices = annotatedServices.sorted { lhs, rhs in
                    lhs.isBuiltIn && !rhs.isBuiltIn
                }
            }

            for entry in eligibleServices {
                let svcObj = entry.service
                let ioClass = stringProperty(svcObj, key: "IOClass", copyProperty: syms.copyProperty)
                    ?? stringProperty(svcObj, key: "Product", copyProperty: syms.copyProperty)
                    ?? "IOHIDService"

                s.matchedServiceClass = ioClass
                s.matchedServiceIsBuiltIn = entry.isBuiltIn
                s.activeClientTypeName = candidate.name

                if let reading = readFromServiceLocked(svcObj, symbols: syms, state: s) {
                    s.clientRef = ref
                    s.serviceObject = svcObj
                    s.lastUnavailableReason = nil
                    return reading
                }
            }
            Unmanaged<AnyObject>.fromOpaque(ref).release()
        }

        s.matchedServiceClass = "unavailable"
        s.matchedServiceIsBuiltIn = false
        s.activeClientTypeName = "none"
        if !sawAnyClient {
            s.lastUnavailableReason = .hidClientUnavailable
        } else if skippedBuiltInDueToClamshell && clamshellClosed {
            s.lastUnavailableReason = .clamshellClosed
        } else {
            s.lastUnavailableReason = sawAnyService ? .eventReadFailed : .sensorServiceNotFound
        }
        return nil
    }

    private static func readFromServiceLocked(
        _ svcObj: AnyObject,
        symbols syms: ResolvedSymbols,
        state s: SensorState
    ) -> ALSReading? {
        let svcPtr = Unmanaged.passUnretained(svcObj).toOpaque()
        guard let eventPtr = syms.copyEvent(svcPtr, HIDConstants.eventTypeAmbientLightSensor, nil, 0) else {
            return nil
        }
        defer {
            Unmanaged<AnyObject>.fromOpaque(eventPtr).release()
        }

        let level = syms.getInt(eventPtr, HIDConstants.fieldLevel)
        guard level >= 0 else {
            return nil
        }

        let colorSpace = syms.getInt(eventPtr, HIDConstants.fieldColorSpace)
        let cieX: Double?
        let cieY: Double?
        let cieZ: Double?
        if colorSpace == HIDConstants.colorSpaceXYZ {
            let xVal = syms.getFloat(eventPtr, HIDConstants.fieldColorComponent0)
            let yVal = syms.getFloat(eventPtr, HIDConstants.fieldColorComponent1)
            let zVal = syms.getFloat(eventPtr, HIDConstants.fieldColorComponent2)
            cieX = (xVal.isFinite && xVal >= 0.0) ? xVal : nil
            cieY = (yVal.isFinite && yVal >= 0.0) ? yVal : nil
            cieZ = (zVal.isFinite && zVal >= 0.0) ? zVal : nil
        } else {
            cieX = nil
            cieY = nil
            cieZ = nil
        }

        let rawCCT = syms.getFloat(eventPtr, HIDConstants.fieldColorTemperature)
        let cctKelvin: Double? = (rawCCT.isFinite && rawCCT >= 500.0 && rawCCT <= 50_000.0) ? rawCCT : nil

        let ch0 = syms.getInt(eventPtr, HIDConstants.fieldChannel0)
        let ch1 = syms.getInt(eventPtr, HIDConstants.fieldChannel1)
        let ch2 = syms.getInt(eventPtr, HIDConstants.fieldChannel2)
        let ch3 = syms.getInt(eventPtr, HIDConstants.fieldChannel3)
        let channels: SIMD4<Int64>? = (ch0 >= 0 && ch1 >= 0 && ch2 >= 0 && ch3 >= 0 && (ch0 | ch1 | ch2 | ch3) > 0)
            ? SIMD4<Int64>(ch0, ch1, ch2, ch3)
            : nil

        // Prefer continuous CIE Y lux when consistent with integer `Level` for smooth fractional resolution.
        let levelDouble = Double(level)
        let resolvedLux: Double
        if let y = cieY, abs(y - levelDouble) <= max(2.0, levelDouble * 0.05) {
            resolvedLux = y
        } else {
            resolvedLux = levelDouble
        }

        guard resolvedLux.isFinite && resolvedLux >= 0.0 else {
            return nil
        }

        let timestamp = syms.getTimestamp?(eventPtr) ?? 0
        return ALSReading(
            lux: resolvedLux,
            levelLux: level,
            cieYLux: cieY,
            timestampTicks: timestamp,
            serviceClass: s.matchedServiceClass,
            clientTypeName: s.activeClientTypeName,
            isBuiltIn: s.matchedServiceIsBuiltIn,
            cieX: cieX,
            cieZ: cieZ,
            colorTemperatureKelvin: cctKelvin,
            rawChannels: channels
        )
    }

    private static func releaseClientLocked(state s: inout SensorState) {
        s.serviceObject = nil
        if let ref = s.clientRef {
            Unmanaged<AnyObject>.fromOpaque(ref).release()
            s.clientRef = nil
        }
    }

    private static func describeLocked(state s: SensorState) -> String {
        guard s.clientRef != nil, s.serviceObject != nil else {
            return "unavailable(\(s.lastUnavailableReason?.rawValue ?? "unknown"))"
        }
        return "\(s.matchedServiceClass) (IOHIDEventSystem/\(s.activeClientTypeName), 0xFF00/0x04)"
    }

    private static func loadSymbol<T>(_ handle: UnsafeMutableRawPointer, _ name: String, as type: T.Type) -> T? {
        guard let sym = dlsym(handle, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    private static func stringProperty(
        _ svcObj: AnyObject,
        key: String,
        copyProperty: ServiceCopyPropertyFn?
    ) -> String? {
        guard let copyProperty else { return nil }
        let svcPtr = Unmanaged.passUnretained(svcObj).toOpaque()
        guard let raw = copyProperty(svcPtr, key as CFString) else { return nil }
        return Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue() as? String
    }

    private static func boolProperty(
        _ svcObj: AnyObject,
        key: String,
        copyProperty: ServiceCopyPropertyFn?
    ) -> Bool? {
        guard let copyProperty else { return nil }
        let svcPtr = Unmanaged.passUnretained(svcObj).toOpaque()
        guard let raw = copyProperty(svcPtr, key as CFString) else { return nil }
        return (Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue() as? NSNumber)?.boolValue
    }
}
