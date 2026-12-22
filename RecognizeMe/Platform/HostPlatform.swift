// SPDX-License-Identifier: GPL-3.0-only
//
//  HostPlatform.swift
//  RecognizeMe
//
//  Single source of truth for host CPU architecture, Rosetta 2 translation state, Neural Engine
//  availability, and platform-calibrated hardware defaults.
//

import Darwin
import Foundation
import Metal

nonisolated struct HostPlatform: Equatable, Sendable {
    enum ProcessArchitecture: String, Codable, Equatable, Sendable {
        case arm64
        case x86_64
    }

    let processArchitecture: ProcessArchitecture
    let isTranslated: Bool

    var isIntelHardware: Bool {
        processArchitecture == .x86_64 && !isTranslated
    }

    /// Every Apple Silicon Mac includes a hardware Neural Engine; Intel Macs run Core ML on CPU/GPU.
    var hasNeuralEngine: Bool {
        !isIntelHardware
    }

    /// Upper bound for waiting on `AVCaptureDevice` ISP exposure/white-balance convergence before
    /// emitting lock-screen authentication frames.
    var cameraExposureSettleCapSeconds: TimeInterval {
        isIntelHardware ? 1.6 : 1.10
    }

    static let current: HostPlatform = HostPlatform.detect()

    static func detect() -> HostPlatform {
        let arch: ProcessArchitecture
        #if arch(arm64)
        arch = .arm64
        #elseif arch(x86_64)
        arch = .x86_64
        #else
        #error("Unsupported macOS CPU architecture")
        #endif

        return HostPlatform(
            processArchitecture: arch,
            isTranslated: queryProcessTranslated()
        )
    }

    var telemetrySummary: String {
        "arch=\(processArchitecture.rawValue) translated=\(isTranslated) ane=\(hasNeuralEngine)"
    }

    /// On Intel Macs with dual GPUs (e.g., 15"/16" Intel MacBook Pro), prefers the integrated
    /// low-power GPU for Core ML so lock-screen authentication does not wake the discrete GPU.
    /// Returns `nil` on Apple Silicon or single-dGPU Intel Macs to keep the system default.
    static func preferredCoreMLMetalDevice(for platform: HostPlatform = .current) -> (any MTLDevice)? {
        guard platform.isIntelHardware else { return nil }
        return MTLCopyAllDevices().first { $0.isLowPower && !$0.isRemovable }
    }

    private static func queryProcessTranslated() -> Bool {
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        let rc = sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0)
        return rc == 0 && translated == 1
    }
}
