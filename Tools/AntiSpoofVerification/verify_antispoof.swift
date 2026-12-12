// SPDX-License-Identifier: GPL-3.0-only
//
//  verify_antispoof.swift
//  RecognizeMe — End-to-End CoreML Anti-Spoofing Verification Harness
//
//  Verifies every runtime requirement of `antispoof-integration-brief-2026-12-02.md`:
//    T1. Bundled `manifest.json` (v1.0.0, τ = 0.5300, canonical SHA-256) in both `.app` & `.prefPane`
//        and absence of `AntiSpoofLiveness_fp32.mlpackage` from App bundle.
//    T2. Authoritative `REPORT.md §4.3` crop spec (`2.00x, dy = -0.15, minFaceWidth = 60 px`,
//        Rec.601 grayscale `384x384`, raw `[0, 255]` Float32 input) on real MacBook Air frames
//        (`live`, `print`, `phone`) via native Swift `MLModel` (`.all` compute units).
//    T3. Session-window median aggregation of `log_cosine` vs `τ = 0.5300` (clean live pass,
//        live with 1 motion-blurred frame pass via median, print & phone attacks rejected).
//    T4. Full Dual-Verdict `AuthenticationSession` end-to-end verification (real live passes,
//        print & phone attacks rejected with `.adjudicatorSpoofSuspected` even with identical
//        genuine identity embeddings & natural micro-motion).
//    T5. Strict fail-closed behavior & zero-image JSONL audit log on missing model, load failure,
//        runtime inference exception, and `modelProvider == nil` (no placeholder fallback).
//

import CoreGraphics
import CoreML
import CryptoKit
import Foundation
import ImageIO
import QuartzCore
import Vision

// MARK: - Isolated Test Doubles (Uses `Tools/SharedTestSupport/InMemoryTestKeyStore.swift`)

/// Deterministic genuine identity provider emitting slight natural inter-frame micro-variation
/// so we can test PAD independently of identity matching inside a full `AuthenticationSession`.
private nonisolated final class GenuineIdentityStubProvider: FacePrintModelProvider, @unchecked Sendable {
    let kind: FacePrintProviderKind = .coreMLArcFace
    let providerIdentifier: String = "stub.genuine_identity"
    let inputSideLength: Int = 112
    var isAvailable: Bool { true }

    private let baseVector: [Float]
    private let lock = NSLock()
    private var counter: Int = 0

    init(baseVector: [Float]) {
        self.baseVector = baseVector
    }

    func extractFacePrint(from crop: GrayscaleFaceCrop) throws -> FacePrintOutput {
        _ = crop
        let idx = lock.withLock { () -> Int in
            let c = counter
            counter += 1
            return c
        }
        var perturbed = baseVector
        // Add tiny natural inter-frame perturbation (~0.015 cosine shift) so frozen-frame heuristic
        // does not mask whether CoreML PAD itself catches the spoof.
        let delta: Float = 0.02 * Float((idx % 5) + 1)
        perturbed[idx % perturbed.count] += delta
        perturbed[(idx * 7 + 3) % perturbed.count] -= delta * 0.7
        let (unit, _) = FacePrintVectorMath.l2Normalize(perturbed)
        return FacePrintOutput(
            embedding: unit,
            confidence: 0.92,
            inferenceMilliseconds: 1.0,
            providerID: providerIdentifier
        )
    }
}

private nonisolated final class ThrowingAntiSpoofProvider: AntiSpoofingModelProvider, @unchecked Sendable {
    let modelIdentifier: String = "test.throwing_pad"
    let modelVersion: String = "1.0.0-test"
    let deploymentThreshold: Float = 0.5300
    let inputSideLength: Int = 384
    var isAvailable: Bool { true }

    func evaluateLiveness(
        grayscaleCrop384: GrayscaleFaceCrop,
        landmarks: FivePointFaceLandmarks?
    ) throws -> AntiSpoofModelOutput {
        _ = grayscaleCrop384
        _ = landmarks
        throw AntiSpoofProviderError.predictionFailed("Simulated CoreML ANE runtime failure")
    }
}

// MARK: - Helpers

private func loadCGImage(at url: URL) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

private func makeUnitVector(seed: Int, dim: Int = FacePrintOutput.embeddingDimension) -> [Float] {
    var v = [Float](repeating: 0, count: dim)
    for i in 0..<dim {
        v[i] = sinf(Float((i + 1) * (seed + 1)) * 0.1731) + cosf(Float(i * 3 + seed) * 0.0917)
    }
    return FacePrintVectorMath.l2Normalize(v).normalized
}

private func makeLandmarks(offsetPx: Double) -> FivePointFaceLandmarks {
    FivePointFaceLandmarks(
        leftEye: CGPoint(x: 200 + offsetPx, y: 200),
        rightEye: CGPoint(x: 280 + offsetPx, y: 200),
        noseTip: CGPoint(x: 240 + offsetPx, y: 250),
        leftMouth: CGPoint(x: 210 + offsetPx, y: 295),
        rightMouth: CGPoint(x: 270 + offsetPx, y: 295)
    )
}

private func assertCheck(_ cond: Bool, _ msg: String) {
    if !cond {
        fputs("FAIL: \(msg)\n", stderr)
        exit(1)
    }
}

// MARK: - Main Verification Entrypoint

@main
struct AntiSpoofVerificationMain {
    static func main() async {
        let args = CommandLine.arguments
        guard args.count >= 4 else {
            fputs("Usage: verify_antispoof <RecognizeMe.app> <RecognizeMe.prefPane> <mac_ood_frames_dir>\n", stderr)
            exit(2)
        }

        let appURL = URL(fileURLWithPath: args[1], isDirectory: true)
        let prefPaneURL = URL(fileURLWithPath: args[2], isDirectory: true)
        let framesDir = URL(fileURLWithPath: args[3], isDirectory: true)

        guard let appBundle = Bundle(url: appURL),
              let prefPaneBundle = Bundle(url: prefPaneURL) else {
            fputs("FAIL: Could not open app/prefPane bundles.\n", stderr)
            exit(1)
        }

        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rm-antispoof-verify-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let auditURL = tempRoot.appendingPathComponent("anti-spoof-audit.jsonl")

        // =====================================================================
        // T1: Bundle Manifest & Artifact Integrity
        // =====================================================================
        print("=== T1: Bundle Manifest & Artifact Integrity ===")
        guard let appManifest = AntiSpoofModelManifest.load(from: appBundle) else {
            assertCheck(false, "RecognizeMe.app missing manifest.json")
            return
        }
        guard let paneManifest = AntiSpoofModelManifest.load(from: prefPaneBundle) else {
            assertCheck(false, "RecognizeMe.prefPane missing manifest.json")
            return
        }
        assertCheck(appManifest == paneManifest, "App and PrefPane manifest.json mismatch")
        assertCheck(appManifest.modelVersion == "1.0.0", "Expected modelVersion 1.0.0, got \(appManifest.modelVersion)")
        assertCheck(appManifest.displayVersionString == "v1.0.0", "Expected display v1.0.0, got \(appManifest.displayVersionString)")
        assertCheck(abs(appManifest.deploymentThreshold.threshold - 0.5300) < 1e-6, "Expected τ=0.5300")
        assertCheck(
            appManifest.sha256 == "28b028c5eb2734198110f4b166eaa5f443f229c1d0c60852f0df26df0c950dc1",
            "Unexpected canonical SHA-256"
        )
        let compiledModelURL = appURL.appendingPathComponent("Contents/Resources/AntiSpoofLiveness.mlmodelc")
        assertCheck(FileManager.default.fileExists(atPath: compiledModelURL.path), "Missing AntiSpoofLiveness.mlmodelc in .app")
        let fp32InApp = appURL.appendingPathComponent("Contents/Resources/AntiSpoofLiveness_fp32.mlmodelc")
        let fp32PkgInApp = appURL.appendingPathComponent("Contents/Resources/AntiSpoofLiveness_fp32.mlpackage")
        assertCheck(!FileManager.default.fileExists(atPath: fp32InApp.path), "FP32 mlmodelc must NOT be bundled")
        assertCheck(!FileManager.default.fileExists(atPath: fp32PkgInApp.path), "FP32 mlpackage must NOT be bundled")
        print("PASS T1: App & PrefPane manifests match (v\(appManifest.modelVersion), τ=\(appManifest.deploymentThreshold.threshold)), .mlmodelc bundled, FP32 excluded.")

        // =====================================================================
        // T2: CoreML 3-Port Provider & REPORT.md §4.3 Crop Parity on Real Mac Frames
        // =====================================================================
        print("\n=== T2: Real MacBook Air Frames (CoreML .all + Vision 2.00x, dy=-0.15) ===")
        let provider: AntiSpoofCoreMLProvider
        do {
            provider = try AntiSpoofCoreMLProvider(
                bundle: appBundle,
                computeUnits: .all,
                auditLogURL: auditURL
            )
        } catch {
            assertCheck(false, "AntiSpoofCoreMLProvider init failed: \(error)")
            return
        }
        assertCheck(provider.isAvailable, "Provider must report isAvailable=true")
        assertCheck(provider.modelVersion == "1.0.0", "Provider modelVersion mismatch")
        assertCheck(abs(provider.deploymentThreshold - 0.5300) < 1e-6, "Provider threshold mismatch")

        let aligner = FaceAligner()
        var scoresByCat: [String: [(name: String, logCos: Float, raw: Float, embNorm: Float, ms: Double)]] = [:]
        var loadedImagesByCat: [String: [(name: String, image: CGImage)]] = [:]
        var skippedTinyByCat: [String: Int] = [:]

        for cat in ["live", "print", "phone"] {
            let catDir = framesDir.appendingPathComponent(cat, isDirectory: true)
            let files = ((try? FileManager.default.contentsOfDirectory(at: catDir, includingPropertiesForKeys: nil)) ?? [])
                .filter { ["jpg", "jpeg", "png"].contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            assertCheck(!files.isEmpty, "No images found in \(catDir.path)")

            for url in files {
                guard let cgImg = loadCGImage(at: url) else { continue }
                // Test through the exact same FaceAligner Vision observation path used by IdentityMatcher!
                let rectObs = AntiSpoofCropExtractor.detectLargestFace(in: cgImg)
                let lmObs = aligner.detectPrimaryFaceWithLandmarksAndQuality(in: cgImg)?.observation

                guard let obs = rectObs else {
                    skippedTinyByCat[cat, default: 0] += 1
                    continue
                }
                guard let cropRect = AntiSpoofCropSpec.cropRect(
                    visionBoundingBox: obs.boundingBox,
                    imageWidth: CGFloat(cgImg.width),
                    imageHeight: CGFloat(cgImg.height)
                ) else {
                    skippedTinyByCat[cat, default: 0] += 1
                    continue
                }

                // Verify landmarks observation box matches face rectangles observation box closely when both exist.
                if let lmBox = lmObs?.boundingBox {
                    let dx = abs(lmBox.origin.x - obs.boundingBox.origin.x)
                    let dy = abs(lmBox.origin.y - obs.boundingBox.origin.y)
                    let dw = abs(lmBox.width - obs.boundingBox.width)
                    let dh = abs(lmBox.height - obs.boundingBox.height)
                    assertCheck(max(dx, dy, dw, dh) < 0.05, "Vision Rect vs Landmark box diverged on \(url.lastPathComponent)")
                }

                guard let crop = AntiSpoofCropExtractor.extractGrayscaleCrop(
                    from: cgImg,
                    cropRectTopLeft: cropRect,
                    targetSideLength: 384
                ) else {
                    assertCheck(false, "Crop extraction failed unexpectedly on \(url.lastPathComponent)")
                    return
                }

                let t0 = CACurrentMediaTime()
                let out: AntiSpoofModelOutput
                do {
                    out = try provider.evaluateLiveness(grayscaleCrop384: crop, landmarks: nil)
                } catch {
                    assertCheck(false, "Inference failed on \(url.lastPathComponent): \(error)")
                    return
                }
                let ms = (CACurrentMediaTime() - t0) * 1000.0
                let embNorm = sqrt(out.embedding256.reduce(Float(0)) { $0 + $1 * $1 })
                assertCheck(abs(embNorm - 1.0) < 1e-2, "Port 2 embedding not L2-normalized: \(embNorm)")
                assertCheck(out.livenessScore >= 0.0, "Port 1 raw score negative: \(out.livenessScore)")

                scoresByCat[cat, default: []].append((url.lastPathComponent, out.logCosine, out.livenessScore, embNorm, ms))
                loadedImagesByCat[cat, default: []].append((url.lastPathComponent, cgImg))
                let catPad = cat.padding(toLength: 5, withPad: " ", startingAt: 0)
                let namePad = url.lastPathComponent.padding(toLength: 14, withPad: " ", startingAt: 0)
                print("  [\(catPad)] \(namePad)  log_cosine=\(String(format: "%.6f", out.logCosine))  raw=\(String(format: "%.6f", out.livenessScore))  ||emb||=\(String(format: "%.5f", embNorm))  \(String(format: "%.2f", ms)) ms")
            }
        }

        let liveScores = (scoresByCat["live"] ?? []).map(\.logCos)
        let printScores = (scoresByCat["print"] ?? []).map(\.logCos)
        let phoneScores = (scoresByCat["phone"] ?? []).map(\.logCos)
        let liveMedian = AntiSpoofingEvaluator.computeMedian(liveScores) ?? -1
        let printMax = printScores.max() ?? 1
        let phoneMax = phoneScores.max() ?? 1
        let allMs = scoresByCat.values.flatMap { $0.map(\.ms) }.dropFirst().sorted()
        let p50Ms = allMs.isEmpty ? 0 : allMs[allMs.count / 2]

        print(String(format: "Summary: live(n=%d) median=%.6f | print(n=%d, skippedTiny=%d) max=%.6f | phone(n=%d) max=%.6f | warm p50=%.2f ms",
                     liveScores.count, liveMedian, printScores.count, skippedTinyByCat["print", default: 0],
                     printMax, phoneScores.count, phoneMax, p50Ms))
        assertCheck(liveScores.count == 10, "Expected 10 live frames detected")
        assertCheck(liveMedian >= 0.90, "Expected live median >= 0.90, got \(liveMedian)")
        assertCheck(printScores.count >= 2 && printMax < 0.01, "Expected print attack max < 0.01, got \(printMax)")
        assertCheck(phoneScores.count == 10 && phoneMax < 0.01, "Expected phone attack max < 0.01, got \(phoneMax)")
        print("PASS T2: Swift CoreML matches Python REPORT.md §3.4 parity (live median \(String(format: "%.4f", liveMedian)), print/phone max <= \(String(format: "%.6f", max(printMax, phoneMax)))).")

        // =====================================================================
        // T3: Session-Window Median Aggregation (Clean Live, Mixed-Blur Live, Print, Phone)
        // =====================================================================
        print("\n=== T3: Session-Window Median Aggregation (τ = 0.5300) ===")
        let eval = AntiSpoofingEvaluator(modelProvider: provider, auditLogURL: auditURL)
        let baseVec = makeUnitVector(seed: 42)

        func runEvaluatorSequence(frames: [CGImage]) -> AntiSpoofSessionVerdict {
            eval.reset()
            for (idx, img) in frames.enumerated() {
                let obs = AntiSpoofCropExtractor.detectLargestFace(in: img)!
                let crop = AntiSpoofCropExtractor.extractGrayscaleCrop(from: img, visionBoundingBox: obs.boundingBox)!
                var emb = baseVec
                emb[idx] += 0.03 * Float(idx + 1)
                let (unit, _) = FacePrintVectorMath.l2Normalize(emb)
                _ = eval.ingestFrame(
                    embedding: unit,
                    landmarks: makeLandmarks(offsetPx: Double(idx) * 2.5),
                    grayscaleCrop384: crop
                )
            }
            return eval.evaluateVerdict(minFramesRequired: 3)
        }

        let liveMap = Dictionary(uniqueKeysWithValues: (loadedImagesByCat["live"] ?? []).map {
            (URL(fileURLWithPath: $0.name).deletingPathExtension().lastPathComponent, $0.image)
        })
        let printImgs = (loadedImagesByCat["print"] ?? []).map(\.image)
        let phoneImgs = (loadedImagesByCat["phone"] ?? []).map(\.image)

        let vLiveClean = runEvaluatorSequence(frames: [liveMap["live_000"]!, liveMap["live_001"]!, liveMap["live_002"]!])
        assertCheck(vLiveClean.antiSpoofingVerified && vLiveClean.livenessModelAttached && !vLiveClean.staticReplaySuspected,
                    "Clean live 3-frame quorum should PASS: \(vLiveClean)")
        print("  Clean live [000,001,002]: verified=\(vLiveClean.antiSpoofingVerified) attached=\(vLiveClean.livenessModelAttached) median=\(String(format: "%.4f", vLiveClean.medianLogCosine ?? -1))")

        let vLiveMixedBlur = runEvaluatorSequence(frames: [liveMap["live_000"]!, liveMap["live_006"]!, liveMap["live_002"]!])
        assertCheck(vLiveMixedBlur.antiSpoofingVerified && vLiveMixedBlur.livenessModelAttached && !vLiveMixedBlur.staticReplaySuspected,
                    "Live quorum with 1 blurry frame [000,006,002] should PASS via median: \(vLiveMixedBlur)")
        print("  Mixed-blur live [000,006,002]: verified=\(vLiveMixedBlur.antiSpoofingVerified) attached=\(vLiveMixedBlur.livenessModelAttached) median=\(String(format: "%.4f", vLiveMixedBlur.medianLogCosine ?? -1))")

        let vPrint = runEvaluatorSequence(frames: [printImgs[0], printImgs[1], printImgs[0]])
        assertCheck(!vPrint.antiSpoofingVerified && vPrint.livenessModelAttached && vPrint.spoofSuspected && vPrint.padModelRejected,
                    "Print attack quorum MUST be rejected: \(vPrint)")
        print("  Print attack [000,007,000]: verified=\(vPrint.antiSpoofingVerified) spoof=\(vPrint.spoofSuspected) median=\(String(format: "%.6f", vPrint.medianLogCosine ?? -1))")

        let vPhone = runEvaluatorSequence(frames: [phoneImgs[0], phoneImgs[1], phoneImgs[2]])
        assertCheck(!vPhone.antiSpoofingVerified && vPhone.livenessModelAttached && vPhone.spoofSuspected && vPhone.padModelRejected,
                    "Phone attack quorum MUST be rejected: \(vPhone)")
        print("  Phone attack [000,001,002]: verified=\(vPhone.antiSpoofingVerified) spoof=\(vPhone.spoofSuspected) median=\(String(format: "%.6f", vPhone.medianLogCosine ?? -1))")
        print("PASS T3: Median aggregation verified across clean live, blurred live, print, and phone.")

        // =====================================================================
        // T4: Full Dual-Verdict AuthenticationSession Integration
        // =====================================================================
        print("\n=== T4: Full Dual-Verdict AuthenticationSession End-to-End ===")
        let lutURL = appURL.appendingPathComponent("Contents/Resources/Models/calibration_lut.json")
        guard let calibrator = ProbabilityCalibrator.loadFromBundle(fileURL: lutURL) else {
            assertCheck(false, "Failed to load bundled calibration_lut.json")
            return
        }
        let vaultDir = tempRoot.appendingPathComponent("Vault", isDirectory: true)
        let templateVault = TemplateVault(
            vaultDirectoryURL: vaultDir,
            keychainService: "ryo.RecognizeMe.test.antispoof.vault",
            keyStore: InMemoryTestKeyStore()
        )
        let escrowService = "ryo.RecognizeMe.test.antispoof.escrow.\(UUID().uuidString.prefix(8))"
        let escrowVault = EscrowSecretVault(service: escrowService, account: "test-secret")
        let evolutionAuditLog = TemplateEvolutionAuditLog(
            fileURL: tempRoot.appendingPathComponent("evolution-audit.jsonl")
        )
        let adjudicator = UnlockAdjudicator(
            templateVault: templateVault,
            escrowVault: escrowVault,
            calibrator: calibrator,
            maxConsecutiveFailures: 5,
            auditLog: evolutionAuditLog,
            persistLockoutState: false,
            reauthPolicy: .disabled
        )
        try? await adjudicator.storeEscrowedSecret(Data("test-pass".utf8))
        defer {
            try? escrowVault.clearSecret()
        }
        let enrolledUserID = UUID()
        let enrollSamples = (0..<6).map { i -> EnrollmentFeatureSample in
            var v = baseVec
            v[i] += 0.01
            let (unit, _) = FacePrintVectorMath.l2Normalize(v)
            return EnrollmentFeatureSample(
                direction: .center,
                embedding: unit,
                rawQualityScore: 0.92,
                captureQuality: 0.90,
                detectionConfidence: 0.98
            )
        }
        do {
            _ = try await adjudicator.registerEnrolledTemplate(
                userID: enrolledUserID,
                samples: enrollSamples,
                providerID: "stub.genuine_identity",
                usedFewerAngles: true
            )
        } catch {
            assertCheck(false, "Failed to register test template: \(error)")
            return
        }

        func runFullSession(frames: [CGImage], usePrecomputedRectObs: Bool = false) async -> DualVerdictResult? {
            let session = AuthenticationSession(
                provider: GenuineIdentityStubProvider(baseVector: baseVec),
                adjudicator: adjudicator,
                aligner: FaceAligner(),
                antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: provider, auditLogURL: auditURL)
            )
            let started = await session.start(onResult: { _ in })
            assertCheck(started, "AuthenticationSession failed to start")
            var finalResult: DualVerdictResult? = nil
            for (i, frame) in frames.enumerated() {
                let preObs = usePrecomputedRectObs ? AntiSpoofCropExtractor.detectLargestFace(in: frame) : nil
                if let res = await session.submitFrame(
                    frame,
                    timestamp: Double(i) * 0.12,
                    precomputedObservation: preObs
                ) {
                    finalResult = res
                    break
                }
            }
            return finalResult
        }

        let liveSessionRes = await runFullSession(frames: [liveMap["live_000"]!, liveMap["live_001"]!, liveMap["live_002"]!])
        if case .unlocked(let uid, _, _, let padOK, _) = liveSessionRes {
            assertCheck(uid == enrolledUserID && padOK, "Expected unlocked with antiSpoofingVerified=true")
            print("  Full session (live clean): UNLOCKED ✅ (antiSpoofingVerified=\(padOK))")
        } else {
            assertCheck(false, "Expected live clean session to unlock, got \(String(describing: liveSessionRes))")
        }

        let blurSessionRes = await runFullSession(frames: [liveMap["live_000"]!, liveMap["live_006"]!, liveMap["live_002"]!])
        if case .unlocked(let uid, _, _, let padOK, _) = blurSessionRes {
            assertCheck(uid == enrolledUserID && padOK, "Expected blurred-frame live session to unlock via median")
            print("  Full session (live + 1 blurry frame): UNLOCKED ✅ (median passed, antiSpoofingVerified=\(padOK))")
        } else {
            assertCheck(false, "Expected blurred-frame live session to unlock via median, got \(String(describing: blurSessionRes))")
        }

        let phoneSessionRes = await runFullSession(frames: [phoneImgs[0], phoneImgs[1], phoneImgs[2]])
        if case .rejected(_, _, .adjudicatorSpoofSuspected(let change)) = phoneSessionRes {
            print("  Full session (phone attack, genuine ID): REJECTED ✅ (.adjudicatorSpoofSuspected(\(change)))")
        } else {
            assertCheck(false, "Phone attack MUST be rejected with .adjudicatorSpoofSuspected, got \(String(describing: phoneSessionRes))")
        }

        await adjudicator.resetLockoutAfterPasscodeAuth()
        // For far/tiny 63px Mac print frames, pass precomputed Vision rectangle observation so quorum reaches 3 frames
        // and verifies CoreML PAD rejection directly; also verify unprecomputed path never unlocks!
        let printUnprecomputedRes = await runFullSession(frames: [printImgs[0], printImgs[1], printImgs[0]])
        assertCheck(printUnprecomputedRes?.isUnlocked != true, "Far print attack MUST NEVER unlock")
        print("  Full session (Mac print unprecomputed, ~63px face): \(printUnprecomputedRes == nil ? "SKIPPED (<60px/no-landmarks, fail-closed ✅)" : "\(printUnprecomputedRes!)")")

        await adjudicator.resetLockoutAfterPasscodeAuth()
        let printSessionRes = await runFullSession(
            frames: [printImgs[0], printImgs[1], printImgs[0]],
            usePrecomputedRectObs: true
        )
        if case .rejected(_, _, .adjudicatorSpoofSuspected(let change)) = printSessionRes {
            print("  Full session (Mac print attack, genuine ID): REJECTED ✅ (.adjudicatorSpoofSuspected(\(change)))")
        } else {
            assertCheck(false, "Print attack MUST be rejected with .adjudicatorSpoofSuspected, got \(String(describing: printSessionRes))")
        }

        if args.count >= 5 {
            let sampleDir = URL(fileURLWithPath: args[4], isDirectory: true)
            if let f1 = loadCGImage(at: sampleDir.appendingPathComponent("image_F1.jpg")),
               let f2 = loadCGImage(at: sampleDir.appendingPathComponent("image_F2.jpg")) {
                await adjudicator.resetLockoutAfterPasscodeAuth()
                let closeupPrintRes = await runFullSession(frames: [f1, f2, f1])
                if case .rejected(_, _, .adjudicatorSpoofSuspected(let change)) = closeupPrintRes {
                    print("  Full session (close-up print attack F1/F2, genuine ID): REJECTED ✅ (.adjudicatorSpoofSuspected(\(change)))")
                } else {
                    assertCheck(false, "Close-up print attack MUST be rejected with .adjudicatorSpoofSuspected, got \(String(describing: closeupPrintRes))")
                }
            }
        }
        print("PASS T4: Full Dual-Verdict AuthenticationSession unlocks real user and blocks print/phone spoofs.")

        // =====================================================================
        // T5: Strict Fail-Closed & Zero-Image Audit Log Verification
        // =====================================================================
        print("\n=== T5: Fail-Closed & Audit Log Verification ===")

        // 5a. Missing model / manifest load failure
        let missingDir = tempRoot.appendingPathComponent("empty_bundle", isDirectory: true)
        try? FileManager.default.createDirectory(at: missingDir, withIntermediateDirectories: true)
        var loadThrew = false
        do {
            _ = try AntiSpoofCoreMLProvider(
                modelURL: missingDir.appendingPathComponent("NonExistent.mlmodelc"),
                manifestURL: missingDir.appendingPathComponent("missing_manifest.json"),
                auditLogURL: auditURL
            )
        } catch {
            loadThrew = true
        }
        assertCheck(loadThrew, "Missing model/manifest MUST throw fail-closed")

        // 5b. Runtime inference exception -> MUST fail closed (NO heuristic fallback!)
        let throwingEval = AntiSpoofingEvaluator(modelProvider: ThrowingAntiSpoofProvider(), auditLogURL: auditURL)
        let dummyCrop = GrayscaleFaceCrop(sideLength: 384, pixels: [UInt8](repeating: 128, count: 384 * 384), usedFivePointAlignment: false)
        for idx in 0..<3 {
            var emb = baseVec
            emb[idx] += 0.03 * Float(idx + 1)
            let (unit, _) = FacePrintVectorMath.l2Normalize(emb)
            _ = throwingEval.ingestFrame(embedding: unit, landmarks: makeLandmarks(offsetPx: Double(idx) * 2.5), grayscaleCrop384: dummyCrop)
        }
        let throwingVerdict = throwingEval.evaluateVerdict(minFramesRequired: 3)
        assertCheck(!throwingVerdict.antiSpoofingVerified, "Inference exception MUST fail closed")

        // 5c. Nil model provider -> MUST fail closed (NO heuristic fallback!)
        let nilEval = AntiSpoofingEvaluator(modelProvider: nil, auditLogURL: auditURL)
        for idx in 0..<3 {
            var emb = baseVec
            emb[idx] += 0.03 * Float(idx + 1)
            let (unit, _) = FacePrintVectorMath.l2Normalize(emb)
            _ = nilEval.ingestFrame(embedding: unit, landmarks: makeLandmarks(offsetPx: Double(idx) * 2.5), grayscaleCrop384: nil)
        }
        let nilVerdict = nilEval.evaluateVerdict(minFramesRequired: 3)
        assertCheck(!nilVerdict.antiSpoofingVerified && !nilVerdict.livenessModelAttached, "Nil provider MUST fail closed")

        // 5d. AuthenticationSession with nil model provider MUST refuse start fail-closed
        await adjudicator.resetLockoutAfterPasscodeAuth()
        let nilSession = AuthenticationSession(
            provider: GenuineIdentityStubProvider(baseVector: baseVec),
            adjudicator: adjudicator,
            aligner: FaceAligner(),
            antiSpoofingEvaluator: AntiSpoofingEvaluator(modelProvider: nil, auditLogURL: auditURL)
        )
        let nilStarted = await nilSession.start(onResult: { _ in })
        assertCheck(!nilStarted, "AuthenticationSession MUST refuse start when PAD model is unavailable")

        // 5e. Inspect JSONL audit log for all required events & zero-image hygiene
        guard let auditText = try? String(contentsOf: auditURL, encoding: .utf8) else {
            assertCheck(false, "Audit log file not written at \(auditURL.path)")
            return
        }
        let lines = auditText.split(separator: "\n").map(String.init)
        var eventsFound = Set<String>()
        for line in lines {
            guard let data = line.data(using: .utf8),
                  let ev = try? JSONDecoder().decode(AntiSpoofAuditEvent.self, from: data) else {
                assertCheck(false, "Malformed JSONL audit line: \(line)")
                return
            }
            assertCheck(line.count < 512, "Audit line unexpectedly large (possible image/embedding leak): \(line.count) B")
            eventsFound.insert(ev.event)
        }
        print("  Audit events recorded (\(lines.count) lines): \(eventsFound.sorted())")
        for req in ["pad_spoof_rejected", "pad_model_load_failed", "pad_inference_failed", "pad_model_unavailable_fail_closed"] {
            assertCheck(eventsFound.contains(req), "Missing required audit event '\(req)' in \(eventsFound)")
        }
        print("PASS T5: All fail-closed paths refused unlock and recorded clean zero-image JSONL audit events.")
        print("\nALL 5 END-TO-END ANTI-SPOOFING VERIFICATION SUITES PASSED!")
    }
}
