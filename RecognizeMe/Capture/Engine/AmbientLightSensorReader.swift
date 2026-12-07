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
    /// Floating-point `kIOHIDEventFieldAmbientLightColorComponent1` (`0x0C0008`, CIE Y in `lx`) when `ColorSpace == 1`.
    let cieYLux: Double?
    /// Mach absolute timestamp ticks reported on the HID event (`IOHIDEventGetTimeStamp`).
    let timestampTicks: UInt64
    /// Matched IOKit driver class / descriptor (e.g., `"AppleSPUVD6286"`).
    let serviceClass: String
    /// Active HID event system client mode (e.g., `"RateControlled"` or `"Monitor"`).
    let clientTypeName: String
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
        static let fieldColorSpace: UInt32 = fieldBase | 6
        static let fieldColorComponent1: UInt32 = fieldBase | 8 // CIE Y (photopic lux) when ColorSpace == 1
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
        var activeClientTypeName: String = "none"
        var lastUnavailableReason: ALSFallbackReason?
        var lastReprobeTime: CFAbsoluteTime = 0
    }

    private static let logger = Logger(subsystem: "ryo.RecognizeMe", category: "Lighting")

    private let state = Mutex<SensorState>(SensorState())
    private let iokitHandle: UnsafeMutableRawPointer?
    private let symbols: ResolvedSymbols?
    private let reprobeCooldownSeconds: CFAbsoluteTime = 2.0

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

    init() {
        guard let handle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_LAZY) else {
            self.iokitHandle = nil
            self.symbols = nil
            self.state.withLock { $0.lastUnavailableReason = .iokitSymbolsUnavailable }
            Self.logger.notice("[ALS] Unavailable: dlopen(IOKit) failed -> source=exif_fallback reason=iokit_symbols_unavailable")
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
            Self.logger.notice("[ALS] Unavailable: required IOHIDEventSystem symbols missing -> source=exif_fallback reason=iokit_symbols_unavailable")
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

        let (initialReading, desc, reason) = state.withLock { s -> (ALSReading?, String, ALSFallbackReason?) in
            let reading = Self.connectLocked(state: &s, symbols: resolvedSymbols)
            return (reading, Self.describeLocked(state: s), s.lastUnavailableReason)
        }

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

    func readCurrentLux() -> ALSReading? {
        let syms = symbols
        let cooldown = reprobeCooldownSeconds
        return state.withLock { s in
            guard let syms else {
                s.lastUnavailableReason = .iokitSymbolsUnavailable
                return nil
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
                if let recovered = Self.connectLocked(state: &s, symbols: syms) {
                    s.lastUnavailableReason = nil
                    return recovered
                }
            }

            return nil
        }
    }

    // MARK: - Private IOHID Helpers (Strictly Read-Only, Called Under `state` Mutex)

    private static func connectLocked(state s: inout SensorState, symbols syms: ResolvedSymbols?) -> ALSReading? {
        releaseClientLocked(state: &s)
        guard let syms else {
            s.lastUnavailableReason = .iokitSymbolsUnavailable
            return nil
        }

        let matching: CFDictionary = [
            "PrimaryUsagePage": HIDConstants.appleVendorUsagePage,
            "PrimaryUsage": HIDConstants.ambientLightUsage,
        ] as CFDictionary

        // Lazily construct IOHID clients in priority order (`RateControlled` first -> zero unsolicited
        // background HID event dispatch; `Monitor` / `Default` allocated ONLY if `RateControlled` fails).
        var candidateFactories: [(name: String, make: () -> UnsafeMutableRawPointer?)] = []
        if let createWithType = syms.createWithType {
            candidateFactories.append(("RateControlled", {
                createWithType(kCFAllocatorDefault, HIDConstants.clientTypeRateControlled, nil)
            }))
            candidateFactories.append(("Monitor", {
                createWithType(kCFAllocatorDefault, HIDConstants.clientTypeMonitor, nil)
            }))
        } else if let createClient = syms.createClient {
            candidateFactories.append(("Default", {
                createClient(kCFAllocatorDefault)
            }))
        }

        guard !candidateFactories.isEmpty else {
            s.lastUnavailableReason = .hidClientUnavailable
            return nil
        }

        var sawAnyClient = false
        var sawAnyService = false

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

            // Prefer built-in SPU ALS service if multiple ALS services exist (e.g., Studio Display + MacBook).
            let sortedServices = services.sorted { lhs, rhs in
                let lhsBuiltIn = boolProperty(lhs, key: "Built-In", copyProperty: syms.copyProperty) ?? false
                let rhsBuiltIn = boolProperty(rhs, key: "Built-In", copyProperty: syms.copyProperty) ?? false
                return lhsBuiltIn && !rhsBuiltIn
            }

            for svcObj in sortedServices {
                let ioClass = stringProperty(svcObj, key: "IOClass", copyProperty: syms.copyProperty)
                    ?? stringProperty(svcObj, key: "Product", copyProperty: syms.copyProperty)
                    ?? "IOHIDService"

                s.matchedServiceClass = ioClass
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
        s.activeClientTypeName = "none"
        if !sawAnyClient {
            s.lastUnavailableReason = .hidClientUnavailable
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
        let cieY: Double?
        if colorSpace == HIDConstants.colorSpaceXYZ {
            let yVal = syms.getFloat(eventPtr, HIDConstants.fieldColorComponent1)
            cieY = (yVal.isFinite && yVal >= 0.0) ? yVal : nil
        } else {
            cieY = nil
        }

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
            clientTypeName: s.activeClientTypeName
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
