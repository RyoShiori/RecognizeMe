// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_platform_compat.swift
//  RecognizeMe
//
//  Standalone architecture & platform compatibility verification suite (P1–P8):
//    P1. HalfPrecision exactness (exhaustive 65,536-entry check + vImage parity + uint8 LUT)
//    P2. CoreMLMultiArrayBuffer fp16 contiguous & strided round-trip
//    P3. AntiSpoofCropExtractor vImage vs scalar Rec.601 bit-exactness across 8 random 384x384 tiles
//    P4. LockScreenIslandMetrics Obj-C CGRect type-encoding guard
//    P5. HostPlatform detection (native arm64 / Rosetta x86_64 / native Intel x86_64)
//    P6. IdentityMatcher.isQuorumGapStale pipeline latency compensation & cap table
//    P7. CameraDeviceSelector Intel-only `'bltn'` UVC/VDC rule & Apple Silicon isolation matrix
//    P8. (Optional, with `--app <RecognizeMe.app>`) Core ML `.cpuOnly` vs `.cpuAndGPU` vs `.all`
//        numerical parity + prewarm audit-silence check across 16 deterministic crops
//

import AVFoundation
import CoreML
import Foundation

@main
struct PlatformCompatVerifier {
    private static var failures = 0

    private static func check(_ condition: @autoclosure () -> Bool, _ message: String) {
        if !condition() {
            fputs("FAIL: \(message)\n", stderr)
            failures += 1
        }
    }

    static func main() {
        var appPath: String?
        var args = Array(CommandLine.arguments.dropFirst())
        while !args.isEmpty {
            let flag = args.removeFirst()
            switch flag {
            case "--app":
                guard !args.isEmpty else {
                    fputs("Usage: verify_platform_compat [--app <RecognizeMe.app>]\n", stderr)
                    exit(2)
                }
                appPath = args.removeFirst()
            default:
                fputs("Unknown argument: \(flag)\n", stderr)
                exit(2)
            }
        }

        print("=== Platform Compatibility Verification (\(HostPlatform.current.telemetrySummary)) ===")
        verifyP1HalfPrecision()
        verifyP2MultiArrayFloat16()
        verifyP3Rec601BitExact()
        verifyP4RectTypeEncoding()
        verifyP5HostPlatform()
        verifyP6QuorumLatencyCompensation()
        verifyP7IntelCameraRule()
        if let appPath {
            verifyP8CoreMLComputeParity(appURL: URL(fileURLWithPath: appPath))
        } else {
            print("[SKIP] P8: pass --app <RecognizeMe.app> to verify Core ML compute-unit parity.")
        }

        if failures > 0 {
            fputs("\nPLATFORM COMPATIBILITY VERIFICATION FAILED (\(failures) failure(s)).\n", stderr)
            exit(1)
        }
        print("\nALL PLATFORM COMPATIBILITY CHECKS PASSED (\(HostPlatform.current.processArchitecture.rawValue)).")
    }

    // MARK: - P1: HalfPrecision

    private static func verifyP1HalfPrecision() {
        var allBits = [UInt16](repeating: 0, count: 65_536)
        var scalarDecoded = [Float](repeating: 0, count: 65_536)
        for raw in 0..<65_536 {
            let bits = UInt16(raw)
            allBits[raw] = bits
            scalarDecoded[raw] = HalfPrecision.float(fromHalfBits: bits)
        }

        // Known IEEE 754 binary16 vectors on every architecture.
        check(HalfPrecision.float(fromHalfBits: 0x0000).bitPattern == Float(0.0).bitPattern, "P1: +0.0 mismatch")
        check(HalfPrecision.float(fromHalfBits: 0x8000).bitPattern == (-Float(0.0)).bitPattern, "P1: -0.0 mismatch")
        check(HalfPrecision.float(fromHalfBits: 0x3C00) == 1.0, "P1: 0x3C00 != 1.0")
        check(HalfPrecision.float(fromHalfBits: 0xC000) == -2.0, "P1: 0xC000 != -2.0")
        check(HalfPrecision.float(fromHalfBits: 0x0001).bitPattern == Float(0x1p-24).bitPattern, "P1: 0x0001 != 2^-24")
        check(HalfPrecision.float(fromHalfBits: 0x7BFF) == 65_504.0, "P1: 0x7BFF != 65504.0")
        check(HalfPrecision.float(fromHalfBits: 0x7C00) == Float.infinity, "P1: 0x7C00 != +inf")
        check(HalfPrecision.float(fromHalfBits: 0xFC00) == -Float.infinity, "P1: 0xFC00 != -inf")
        check(HalfPrecision.float(fromHalfBits: 0x7E00).isNaN, "P1: 0x7E00 not NaN")

        // Vectorized vImage decode must match scalar decode across all 65,536 bit patterns.
        let vImageDecoded: [Float] = allBits.withUnsafeBufferPointer { src in
            Array(unsafeUninitializedCapacity: src.count) { dst, initialized in
                HalfPrecision.decode(src, into: dst)
                initialized = src.count
            }
        }
        var vImageMismatches = 0
        for i in 0..<65_536 {
            let a = scalarDecoded[i]
            let b = vImageDecoded[i]
            if a.isNaN || b.isNaN {
                if a.isNaN != b.isNaN {
                    vImageMismatches += 1
                }
            } else if a.bitPattern != b.bitPattern {
                vImageMismatches += 1
            }
        }
        check(vImageMismatches == 0, "P1: vImage decode mismatched scalar on \(vImageMismatches) / 65536 bit patterns")

        // uint8ToHalfBits LUT round-trip across 0...255.
        check(HalfPrecision.uint8ToHalfBits.count == 256, "P1: uint8ToHalfBits count != 256")
        for n in 0...255 {
            let bits = HalfPrecision.uint8ToHalfBits[n]
            let decoded = HalfPrecision.float(fromHalfBits: bits)
            check(decoded == Float(n), "P1: uint8ToHalfBits[\(n)] decoded to \(decoded)")
        }

        #if arch(arm64)
        var nativeMismatches = 0
        for raw in 0..<65_536 {
            let bits = UInt16(raw)
            let got = scalarDecoded[raw]
            let ref = Float(Float16(bitPattern: bits))
            if got.isNaN || ref.isNaN {
                if got.isNaN != ref.isNaN {
                    nativeMismatches += 1
                }
            } else if got.bitPattern != ref.bitPattern {
                nativeMismatches += 1
            }
        }
        check(nativeMismatches == 0, "P1: HalfPrecision.float mismatched Float16 on \(nativeMismatches) / 65536 patterns")

        for n in 0...255 {
            let expected = Float16(Float(n)).bitPattern
            check(
                HalfPrecision.uint8ToHalfBits[n] == expected,
                "P1: uint8ToHalfBits[\(n)] (0x\(String(HalfPrecision.uint8ToHalfBits[n], radix: 16))) != Float16 (0x\(String(expected, radix: 16)))"
            )
        }
        #endif
        print("[PASS] P1: HalfPrecision exhaustive 65,536-entry & uint8 LUT parity verified.")
    }

    // MARK: - P2: CoreMLMultiArrayBuffer fp16 contiguous & strided

    private static func verifyP2MultiArrayFloat16() {
        let side = 8
        let pixels = (0..<(side * side)).map { UInt8(($0 * 4) & 0xFF) }
        let expected = pixels.map(Float.init)

        do {
            let contiguous = try MLMultiArray(shape: [1, 1, NSNumber(value: side), NSNumber(value: side)], dataType: .float16)
            try CoreMLMultiArrayBuffer.fillGrayscaleInputArray(contiguous, pixels: pixels, sideLength: side)
            let roundTrip = CoreMLMultiArrayBuffer.readFloatArray(contiguous)
            check(roundTrip == expected, "P2: contiguous fp16 MLMultiArray round-trip mismatch")

            let paddedRowStride = side + 4
            let totalCapacity = side * paddedRowStride
            let storage = UnsafeMutablePointer<UInt16>.allocate(capacity: totalCapacity)
            let sentinel: UInt16 = 0x5678
            storage.initialize(repeating: sentinel, count: totalCapacity)
            defer {
                storage.deinitialize(count: totalCapacity)
                storage.deallocate()
            }

            let strided = try MLMultiArray(
                dataPointer: storage,
                shape: [1, 1, NSNumber(value: side), NSNumber(value: side)],
                dataType: .float16,
                strides: [
                    NSNumber(value: totalCapacity),
                    NSNumber(value: totalCapacity),
                    NSNumber(value: paddedRowStride),
                    1,
                ],
                deallocator: nil
            )
            try CoreMLMultiArrayBuffer.fillGrayscaleInputArray(strided, pixels: pixels, sideLength: side)
            let stridedRoundTrip = CoreMLMultiArrayBuffer.readFloatArray(strided)
            check(stridedRoundTrip == expected, "P2: strided fp16 MLMultiArray round-trip mismatch")

            var sentinelIntact = true
            for y in 0..<side {
                for x in side..<paddedRowStride {
                    if storage[y * paddedRowStride + x] != sentinel {
                        sentinelIntact = false
                    }
                }
            }
            check(sentinelIntact, "P2: strided fp16 write clobbered row padding")
        } catch {
            check(false, "P2: unexpected CoreML error: \(error)")
        }
        print("[PASS] P2: CoreMLMultiArrayBuffer fp16 contiguous & strided round-trip verified.")
    }

    // MARK: - P3: Rec.601 luma bit-exactness

    private static func verifyP3Rec601BitExact() {
        check(AntiSpoofCropExtractor.isVImageRec601BitExact, "P3: isVImageRec601BitExact must be true")

        let side = 384
        let bytesPerRow = side * 4
        let byteCount = side * bytesPerRow
        for seed in 0..<8 {
            var state = UInt64(seed + 1) &* 0x9E37_79B9_7F4A_7C15
            var rgbx = [UInt8](repeating: 0, count: byteCount)
            for i in 0..<byteCount {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                rgbx[i] = UInt8(truncatingIfNeeded: state >> 33)
            }
            let scalar = AntiSpoofCropExtractor.rec601LumaScalar(rgbx: rgbx, side: side, bytesPerRow: bytesPerRow)
            let vImage = AntiSpoofCropExtractor.rec601LumaVImage(rgbx: rgbx, side: side, bytesPerRow: bytesPerRow)
            check(vImage != nil, "P3: vImage returned nil for seed \(seed)")
            if let vImage {
                check(vImage == scalar, "P3: vImage != scalar on 384x384 tile seed \(seed)")
            }
        }
        print("[PASS] P3: AntiSpoofCropExtractor Rec.601 vImage == scalar bit-exact across 8x 384x384 tiles.")
    }

    // MARK: - P4: Center HUD type encoding guard

    private static func verifyP4RectTypeEncoding() {
        check(
            LockScreenIslandMetrics.isRectReturningTypeEncoding("{CGRect={CGPoint=dd}{CGSize=dd}}16@0:8"),
            "P4: valid CGRect type encoding rejected"
        )
        check(
            !LockScreenIslandMetrics.isRectReturningTypeEncoding("d16@0:8"),
            "P4: double type encoding accepted"
        )
        check(
            !LockScreenIslandMetrics.isRectReturningTypeEncoding("@16@0:8"),
            "P4: id type encoding accepted"
        )
        check(
            !LockScreenIslandMetrics.isRectReturningTypeEncoding(""),
            "P4: empty type encoding accepted"
        )
        print("[PASS] P4: LockScreenIslandMetrics Obj-C CGRect type-encoding guard verified.")
    }

    // MARK: - P5: HostPlatform

    private static func verifyP5HostPlatform() {
        let p = HostPlatform.current
        #if arch(arm64)
        check(p.processArchitecture == .arm64, "P5: expected arm64 processArchitecture")
        check(!p.isTranslated, "P5: native arm64 must not be translated")
        check(!p.isIntelHardware, "P5: arm64 must not report isIntelHardware")
        check(p.hasNeuralEngine, "P5: arm64 must report hasNeuralEngine")
        check(p.cameraExposureSettleCapSeconds == 1.10, "P5: arm64 settle cap != 1.10")
        #elseif arch(x86_64)
        check(p.processArchitecture == .x86_64, "P5: expected x86_64 processArchitecture")
        if p.isTranslated {
            check(!p.isIntelHardware, "P5: Rosetta x86_64 must not report isIntelHardware")
            check(p.hasNeuralEngine, "P5: Rosetta on Apple Silicon must report hasNeuralEngine")
            check(p.cameraExposureSettleCapSeconds == 1.10, "P5: Rosetta settle cap != 1.10")
        } else {
            check(p.isIntelHardware, "P5: native x86_64 must report isIntelHardware")
            check(!p.hasNeuralEngine, "P5: native Intel must report hasNeuralEngine == false")
            check(p.cameraExposureSettleCapSeconds == 1.6, "P5: native Intel settle cap != 1.6")
        }
        #endif
        print("[PASS] P5: HostPlatform verified (\(p.telemetrySummary)).")
    }

    // MARK: - P6: Quorum gap staleness table

    private static func verifyP6QuorumLatencyCompensation() {
        let base: TimeInterval = 100.0
        let maxGap: TimeInterval = 1.5
        let cases: [(name: String, gap: TimeInterval, proc: TimeInterval, expectStale: Bool)] = [
            ("gap1.4_proc0", 1.4, 0.0, false),
            ("gap1.6_proc0", 1.6, 0.0, true),
            ("gap2.4_proc1.0", 2.4, 1.0, false),
            ("gap2.6_proc1.0", 2.6, 1.0, true),
            ("gap2.9_proc5.0_capped", 2.9, 5.0, false),
            ("gap3.2_proc5.0_capped", 3.2, 5.0, true),
            ("clock_regression", -0.05, 0.5, true),
            ("nan_proc_within_base", 1.4, .nan, false),
            ("nan_proc_over_base", 1.6, .nan, true),
        ]
        for c in cases {
            let got = IdentityMatcher.isQuorumGapStale(
                frameTimestamp: base + c.gap,
                lastAcceptedTimestamp: base,
                lastAcceptedProcessingSeconds: c.proc,
                maxGapSeconds: maxGap
            )
            check(got == c.expectStale, "P6[\(c.name)]: expected \(c.expectStale), got \(got)")
        }
        print("[PASS] P6: IdentityMatcher.isQuorumGapStale latency compensation & cap verified.")
    }

    // MARK: - P7: Intel built-in camera rule

    private static func verifyP7IntelCameraRule() {
        let bltn = CameraDeviceSelector.builtInTransportType
        let usb: Int32 = 0x7573_6220
        let appleDisplayModel = "UVC Camera VendorID_1452 ProductID_4372"
        let builtInModel = "FaceTime HD Camera"

        let plugIns = [
            "com.apple.cmio.DAL.VDC-4",
            "com.apple.cmio.uvcassistantextension",
            "com.apple.cmio.unknown",
        ]
        let intelFlags = [false, true]
        let transports = [bltn, usb]
        let sigFlags = [false, true]
        let models = [builtInModel, appleDisplayModel]

        for isIntel in intelFlags {
            for transport in transports {
                for plugIn in plugIns {
                    for sigValid in sigFlags {
                        for model in models {
                            let expected = isIntel
                                && transport == bltn
                                && (plugIn == "com.apple.cmio.DAL.VDC-4" || plugIn == "com.apple.cmio.uvcassistantextension")
                                && sigValid
                                && model != appleDisplayModel
                            let actual = CameraDeviceSelector.isUsableBuiltInCamera(
                                deviceType: .builtInWideAngleCamera,
                                isConnected: true,
                                isSuspended: false,
                                transportType: transport,
                                plugInBundleID: plugIn,
                                hasValidPluginSignature: sigValid,
                                modelID: model,
                                localizedName: "FaceTime HD Camera",
                                isIntelHost: isIntel
                            )
                            check(
                                actual == expected,
                                "P7: intel=\(isIntel) transport=\(transport) plugIn=\(plugIn) sig=\(sigValid) model=\(model) expected=\(expected) got=\(actual)"
                            )
                        }
                    }
                }
            }
        }

        let standardBuiltInPlugIns = [
            "com.apple.cameracaptured",
            "com.apple.appleh13camerad",
            "com.apple.appleh16camerad",
            "com.apple.cmio.DAL.AppleCamera",
        ]
        for isIntel in intelFlags {
            for plugIn in standardBuiltInPlugIns {
                let allowed = CameraDeviceSelector.isUsableBuiltInCamera(
                    deviceType: .builtInWideAngleCamera,
                    isConnected: true,
                    isSuspended: false,
                    transportType: bltn,
                    plugInBundleID: plugIn,
                    hasValidPluginSignature: true,
                    modelID: builtInModel,
                    localizedName: "FaceTime HD Camera",
                    isIntelHost: isIntel
                )
                check(allowed, "P7: standard built-in plugIn '\(plugIn)' must stay allowed for isIntelHost=\(isIntel)")
            }
        }
        print("[PASS] P7: Intel-only `'bltn'` UVC/VDC camera rule & Apple Silicon isolation matrix verified.")
    }

    // MARK: - P8: Core ML compute-unit parity

    private static func syntheticCrop(side: Int, seed: Int) -> GrayscaleFaceCrop {
        var pixels = [UInt8](repeating: 0, count: side * side)
        var state = UInt64(seed &* 2_654_435_761 &+ 1)
        let half = Float(side) * 0.5
        let fSide = Float(side)
        for y in 0..<side {
            let cy = Float(y) - half
            for x in 0..<side {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                let noise = Float((state >> 33) % 32)
                let cx = Float(x) - half
                let r = (cx * cx + cy * cy).squareRoot() / fSide
                let val = min(255.0, max(0.0, 200.0 - 260.0 * r + 40.0 * sin(Float(x + seed) * 0.07) + noise))
                pixels[y * side + x] = UInt8(val.rounded())
            }
        }
        return GrayscaleFaceCrop(sideLength: side, pixels: pixels, usedFivePointAlignment: false)
    }

    private static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return -1.0 }
        var dot: Float = 0
        var na: Float = 0
        var nb: Float = 0
        for i in a.indices {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        let denom = na.squareRoot() * nb.squareRoot()
        return denom > 0 ? dot / denom : -1.0
    }

    private static func verifyP8CoreMLComputeParity(appURL: URL) {
        guard let bundle = Bundle(url: appURL) else {
            check(false, "P8: could not open bundle at \(appURL.path)")
            return
        }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("recognizeme-p8-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let auditURL = tempDir.appendingPathComponent("pad-audit.jsonl")

        do {
            let afCPU = try ArcFaceCoreMLProvider(bundle: bundle, computeUnits: .cpuOnly)
            let afGPU = try ArcFaceCoreMLProvider(bundle: bundle, computeUnits: .cpuAndGPU)
            let afAll = try ArcFaceCoreMLProvider(bundle: bundle, computeUnits: .all)

            let padCPU = try AntiSpoofCoreMLProvider(bundle: bundle, computeUnits: .cpuOnly, auditLogURL: auditURL)
            let padGPU = try AntiSpoofCoreMLProvider(bundle: bundle, computeUnits: .cpuAndGPU, auditLogURL: auditURL)
            let padAll = try AntiSpoofCoreMLProvider(bundle: bundle, computeUnits: .all, auditLogURL: auditURL)

            // Verify prewarm succeeds and writes zero audit records.
            _ = try afAll.prewarm()
            _ = try padAll.prewarm()
            check(!FileManager.default.fileExists(atPath: auditURL.path), "P8: AntiSpoof prewarm must not write audit logs")

            var minAFCosGPU: Float = 1.0
            var minAFCosAll: Float = 1.0
            var minPadCosGPU: Float = 1.0
            var minPadCosAll: Float = 1.0
            var maxDeltaScoreGPU: Float = 0.0
            var maxDeltaScoreAll: Float = 0.0
            var maxDeltaLogCosGPU: Float = 0.0
            var maxDeltaLogCosAll: Float = 0.0

            for seed in 0..<16 {
                let c112 = syntheticCrop(side: 112, seed: seed)
                let c384 = syntheticCrop(side: 384, seed: seed)

                let eCPU = try afCPU.extractFacePrint(from: c112).embedding
                let eGPU = try afGPU.extractFacePrint(from: c112).embedding
                let eAll = try afAll.extractFacePrint(from: c112).embedding
                minAFCosGPU = min(minAFCosGPU, cosine(eCPU, eGPU))
                minAFCosAll = min(minAFCosAll, cosine(eCPU, eAll))

                let pCPU = try padCPU.evaluateLiveness(grayscaleCrop384: c384, landmarks: nil)
                let pGPU = try padGPU.evaluateLiveness(grayscaleCrop384: c384, landmarks: nil)
                let pAll = try padAll.evaluateLiveness(grayscaleCrop384: c384, landmarks: nil)

                minPadCosGPU = min(minPadCosGPU, cosine(pCPU.embedding256, pGPU.embedding256))
                minPadCosAll = min(minPadCosAll, cosine(pCPU.embedding256, pAll.embedding256))
                maxDeltaScoreGPU = max(maxDeltaScoreGPU, abs(pCPU.livenessScore - pGPU.livenessScore))
                maxDeltaScoreAll = max(maxDeltaScoreAll, abs(pCPU.livenessScore - pAll.livenessScore))
                maxDeltaLogCosGPU = max(maxDeltaLogCosGPU, abs(pCPU.logCosine - pGPU.logCosine))
                maxDeltaLogCosAll = max(maxDeltaLogCosAll, abs(pCPU.logCosine - pAll.logCosine))
            }

            check(minAFCosGPU >= 0.999, "P8: ArcFace cpuOnly vs cpuAndGPU minCos=\(minAFCosGPU) < 0.999")
            check(minAFCosAll >= 0.999, "P8: ArcFace cpuOnly vs all minCos=\(minAFCosAll) < 0.999")
            check(minPadCosGPU >= 0.999, "P8: AntiSpoof cpuOnly vs cpuAndGPU minCos=\(minPadCosGPU) < 0.999")
            check(minPadCosAll >= 0.999, "P8: AntiSpoof cpuOnly vs all minCos=\(minPadCosAll) < 0.999")
            check(maxDeltaScoreGPU <= 1e-3, "P8: AntiSpoof cpuOnly vs cpuAndGPU maxΔlivenessScore=\(maxDeltaScoreGPU) > 1e-3")
            check(maxDeltaScoreAll <= 1e-3, "P8: AntiSpoof cpuOnly vs all maxΔlivenessScore=\(maxDeltaScoreAll) > 1e-3")
            check(maxDeltaLogCosGPU <= 5e-3, "P8: AntiSpoof cpuOnly vs cpuAndGPU maxΔlogCosine=\(maxDeltaLogCosGPU) > 5e-3")
            check(maxDeltaLogCosAll <= 5e-3, "P8: AntiSpoof cpuOnly vs all maxΔlogCosine=\(maxDeltaLogCosAll) > 5e-3")

            print(String(
                format: "[PASS] P8: Core ML parity (16 crops): ArcFace minCos gpu=%.6f all=%.6f | AntiSpoof minCos gpu=%.6f all=%.6f maxΔscore gpu=%.6f all=%.6f maxΔlogCos gpu=%.6f all=%.6f",
                minAFCosGPU, minAFCosAll,
                minPadCosGPU, minPadCosAll,
                maxDeltaScoreGPU, maxDeltaScoreAll,
                maxDeltaLogCosGPU, maxDeltaLogCosAll
            ))
        } catch {
            check(false, "P8: Core ML parity execution failed: \(error)")
        }
    }
}
