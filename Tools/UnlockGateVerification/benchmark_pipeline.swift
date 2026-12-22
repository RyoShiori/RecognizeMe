// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation
import Synchronization

/// Measures production listeners, model loading, 25-crop enrollment, and per-frame authentication
/// compute using synthetic pixels and temporary stores (zero real camera/Keychain mutations).
@MainActor
func benchmarkPipeline(appURL: URL) async throws {
    print("platform \(HostPlatform.current.telemetrySummary)")
    guard let bundle = Bundle(url: appURL) else { throw CocoaError(.fileReadNoSuchFile) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recognizeme-benchmark-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let backend = InMemoryKeychainBackend()
    let adjudicator = UnlockAdjudicator(
        templateVault: TemplateVault(vaultDirectoryURL: dir.appendingPathComponent("vault"), keyStore: InMemoryTestKeyStore()),
        escrowVault: EscrowSecretVault(keychainBackend: backend),
        calibrator: ProbabilityCalibrator.loadFromBundle(bundle: bundle),
        lockoutStore: KeychainLockoutStateStore(backend: backend)
    )
    try await adjudicator.storeEscrowedSecret(Data("benchmark-secret".utf8))
    await adjudicator.updateRuntimePolicy(maxConsecutiveFailures: 5, templateEvolutionEnabled: false, reauthTimeoutSeconds: 0)

    let runtime = RecognitionPipelineRuntime(
        adjudicator: adjudicator,
        bundle: bundle,
        antiSpoofAuditLogURL: dir.appendingPathComponent("pad.jsonl")
    )
    let now = { DispatchTime.now().uptimeNanoseconds }
    var durations: [String: [UInt64]] = [:]

    let userID = UUID()
    let pixels112 = Data((0..<(112 * 112)).map { UInt8(truncatingIfNeeded: $0 * 13) })
    guard let source112 = CGDataProvider(data: pixels112 as CFData),
          let image112 = CGImage(
              width: 112, height: 112, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 112,
              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: source112, decode: nil,
              shouldInterpolate: false, intent: .defaultIntent
          ) else { throw CocoaError(.coderInvalidValue) }

    let width720 = 1280, height720 = 720, bpr720 = 1280 * 4
    var rgba720 = [UInt8](repeating: 0, count: height720 * bpr720)
    for y in 0..<height720 {
        for x in 0..<width720 {
            let idx = y * bpr720 + x * 4
            let v = UInt8(truncatingIfNeeded: (x * 3 + y * 5) ^ 0x5A)
            rgba720[idx] = v
            rgba720[idx + 1] = v &+ 17
            rgba720[idx + 2] = v &+ 43
            rgba720[idx + 3] = 255
        }
    }
    guard let source720 = CGDataProvider(data: Data(rgba720) as CFData),
          let image720 = CGImage(
              width: width720, height: height720, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: bpr720,
              space: CGColorSpaceCreateDeviceRGB(),
              bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
              provider: source720, decode: nil, shouldInterpolate: false, intent: .defaultIntent
          ) else { throw CocoaError(.coderInvalidValue) }

    let points = FaceAligner.arcFaceTemplate112
    let landmarks = FivePointFaceLandmarks(
        leftEye: points[0], rightEye: points[1], noseTip: points[2], leftMouth: points[3], rightMouth: points[4]
    )
    let landmarks720 = FivePointFaceLandmarks(
        leftEye: CGPoint(x: 560, y: 290), rightEye: CGPoint(x: 720, y: 290),
        noseTip: CGPoint(x: 640, y: 370), leftMouth: CGPoint(x: 580, y: 455), rightMouth: CGPoint(x: 700, y: 455)
    )
    let faceBBox720 = CGRect(x: 0.36, y: 0.22, width: 0.28, height: 0.50)

    var samples: [FacePoseDirection: [FaceCropSample]] = [:]
    for direction in FacePoseDirection.requiredDirections {
        for index in 0..<5 {
            let metadata = FaceSampleMetadata(
                direction: direction, bucketIndex: index, capturedAt: Date(),
                rawPitchDegrees: 0, effectivePitchOffsetDegrees: 0, yawDegrees: 0, rollDegrees: 0,
                detectionConfidence: 1, captureQuality: 1, normalizedBoundingBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                estimatedLux: nil, exposureISO: nil, exposureDurationSeconds: nil, meanLuminance: 128
            )
            samples[direction, default: []].append(FaceCropSample(
                id: UUID(), direction: direction, image: image112, metadata: metadata, fivePoints: landmarks
            ))
        }
    }
    let batch = EnrollmentSampleBatch(
        enrollmentID: userID, createdAt: Date(), usedFewerAngles: false,
        configurationDisplayAngle: 0, effectivePitchOffsetDegrees: 0, samplesByDirection: samples
    )

    guard let padRect = AntiSpoofCropSpec.cropRect(
        visionBoundingBox: faceBBox720,
        imageWidth: CGFloat(width720),
        imageHeight: CGFloat(height720)
    ) else { throw CocoaError(.coderInvalidValue) }

    // 1. Startup, cold model loads, and cold-after-evict 25-crop enrollment (1 warmup + 9 measured).
    for iteration in 0..<10 {
        let firstCalibration = Mutex<UInt64?>(nil)
        let monitor = LockScreenSessionMonitor(deferInitialQuery: true, sessionLockStateProvider: {
            firstCalibration.withLock { if $0 == nil { $0 = DispatchTime.now().uptimeNanoseconds } }
            return .unlocked
        }, lockUIShowingProvider: { false }, screenSaverRunningProvider: { false })
        let agent = LockScreenUnlockAgent(
            configuration: .init(
                attachToCGSSpace: false, startIslandController: false, publishSystemStatusSnapshots: false,
                muteAudio: true, eventLogURL: dir.appendingPathComponent("events.jsonl")
            ),
            initialSettings: RecognizeMeSettings(agentEnabled: false), pipelineRuntime: runtime,
            externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: backend), sessionMonitor: monitor,
            legacyKeychainMigrationHandler: { .alreadyCompleted }
        )
        let start = now()
        agent.start()
        await agent.waitForStartupReady()
        guard agent.hasInstalledWorkspaceObservers, monitor.isMonitoring,
              let listening = firstCalibration.withLock({ $0 }) else { throw CocoaError(.coderInvalidValue) }
        let fullStartupDone = now()
        agent.stop()

        let realMonitor = LockScreenSessionMonitor(deferInitialQuery: true)
        let realAgent = LockScreenUnlockAgent(
            configuration: .init(
                attachToCGSSpace: false, startIslandController: false, publishSystemStatusSnapshots: false,
                muteAudio: true, eventLogURL: dir.appendingPathComponent("events-real.jsonl")
            ),
            initialSettings: RecognizeMeSettings(agentEnabled: false), pipelineRuntime: runtime,
            externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: backend), sessionMonitor: realMonitor,
            legacyKeychainMigrationHandler: { .alreadyCompleted }
        )
        let realStart = now()
        realAgent.start()
        await realAgent.waitForStartupReady()
        let realDone = now()
        realAgent.stop()

        // Concurrent cold load of FacePrint + concurrent preload of both models.
        runtime.evictModels()
        let loading = now()
        async let first = Task.detached { try runtime.resolveProvider() }.value
        async let second = Task.detached { try runtime.resolveProvider() }.value
        let pair = try await (first, second)
        guard pair.0 === pair.1 else { throw CocoaError(.coderInvalidValue) }
        let loaded = now()

        let session = try runtime.makeEnrollmentSession()
        let saving = now()
        guard await session.consumeEnrollmentBatch(batch) else { throw CocoaError(.fileWriteUnknown) }
        let saved = now()

        let warmSession = try runtime.makeEnrollmentSession()
        let warmSaving = now()
        guard await warmSession.consumeEnrollmentBatch(batch) else { throw CocoaError(.fileWriteUnknown) }
        let warmSaved = now()

        runtime.evictModels()
        let preloadStart = now()
        await runtime.preloadModels()
        let preloadEnd = now()

        let firstFrameStart = now()
        let postPreloadFP = try runtime.resolveProvider()
        let postPreloadPAD = try runtime.resolveAntiSpoofingProvider()
        let postPreloadAligner = runtime.resolveAligner()
        let postPreloadEvaluator = AntiSpoofingEvaluator(
            modelProvider: postPreloadPAD,
            auditLogURL: dir.appendingPathComponent("pad-first-frame.jsonl")
        )
        let firstPadTask = Task.detached(priority: .userInitiated) {
            let crop = AntiSpoofCropExtractor.extractGrayscaleCrop(
                from: image720, cropRectTopLeft: padRect, targetSideLength: 384
            )
            return postPreloadEvaluator.evaluateFrameLivenessPure(grayscaleCrop384: crop, landmarks: landmarks720)
        }
        guard let firstAligned = postPreloadAligner.alignAndExtractGrayscale(
            from: image720, targetSideLength: 112, precomputedFivePoints: landmarks720
        ) else { throw CocoaError(.coderInvalidValue) }
        let firstFPOut = try postPreloadFP.extractFacePrint(from: firstAligned)
        let firstPadEval = await firstPadTask.value
        _ = postPreloadEvaluator.commitPrecomputedFrame(firstPadEval, embedding: firstFPOut.embedding, landmarks: landmarks720)
        let firstFrameEnd = now()

        if iteration > 0 {
            durations["start_to_listener_calibration", default: []].append(listening - start)
            durations["start_to_startup_ready_mock", default: []].append(fullStartupDone - start)
            durations["start_to_startup_ready_real", default: []].append(realDone - realStart)
            durations["two_concurrent_faceprint_loads", default: []].append(loaded - loading)
            durations["model_preload_both_concurrent", default: []].append(preloadEnd - preloadStart)
            durations["first_frame_after_preload", default: []].append(firstFrameEnd - firstFrameStart)
            durations["enroll_25_crops", default: []].append(saved - saving)
            durations["enroll_25_crops_warm", default: []].append(warmSaved - warmSaving)
        }
    }

    // 2. Steady-state per-frame auth compute: sequential reference vs production parallel branch + 3-frame adjudicator.
    let fpProvider = try runtime.resolveProvider()
    let padProvider = try runtime.resolveAntiSpoofingProvider()
    let aligner = runtime.resolveAligner()

    // Warm up CoreML plans once before steady-state timing.
    if let warmAlign = aligner.alignAndExtractGrayscale(from: image720, targetSideLength: 112, precomputedFivePoints: landmarks720),
       let warmPad = AntiSpoofCropExtractor.extractGrayscaleCrop(from: image720, cropRectTopLeft: padRect, targetSideLength: 384) {
        _ = try fpProvider.extractFacePrint(from: warmAlign)
        _ = try padProvider.evaluateLiveness(grayscaleCrop384: warmPad, landmarks: landmarks720)
    }

    let evaluator = AntiSpoofingEvaluator(
        modelProvider: padProvider,
        auditLogURL: dir.appendingPathComponent("pad-bench.jsonl")
    )
    var probeEmbedding: [Float] = []

    for iteration in 0..<12 {
        let s0 = now()
        guard let aligned = aligner.alignAndExtractGrayscale(
            from: image720, targetSideLength: 112, precomputedFivePoints: landmarks720
        ),
              let padCrop = AntiSpoofCropExtractor.extractGrayscaleCrop(
                  from: image720, cropRectTopLeft: padRect, targetSideLength: 384
              ) else { throw CocoaError(.coderInvalidValue) }
        let fpOut = try fpProvider.extractFacePrint(from: aligned)
        _ = try padProvider.evaluateLiveness(grayscaleCrop384: padCrop, landmarks: landmarks720)
        let s1 = now()
        probeEmbedding = fpOut.embedding

        evaluator.reset()
        let p0 = now()
        let padTask = Task.detached(priority: .userInitiated) {
            let crop = AntiSpoofCropExtractor.extractGrayscaleCrop(
                from: image720, cropRectTopLeft: padRect, targetSideLength: 384
            )
            return evaluator.evaluateFrameLivenessPure(grayscaleCrop384: crop, landmarks: landmarks720)
        }
        guard let parAligned = aligner.alignAndExtractGrayscale(
            from: image720, targetSideLength: 112, precomputedFivePoints: landmarks720
        ) else { throw CocoaError(.coderInvalidValue) }
        let parFP = try fpProvider.extractFacePrint(from: parAligned)
        let parEval = await padTask.value
        _ = evaluator.commitPrecomputedFrame(parEval, embedding: parFP.embedding, landmarks: landmarks720)
        let p1 = now()

        let a0 = now()
        let opID = UUID()
        try await adjudicator.beginAuthenticationOperation(operationID: opID)
        for frameIdx in 0..<3 {
            let probe = AdjudicationProbeFrame(
                operationID: opID, frameIndex: frameIdx, timestamp: Double(frameIdx) * 0.1,
                embedding: probeEmbedding, rawQualityScore: 0.9, poseDirection: .center,
                antiSpoofingFramePassed: true, detectionConfidence: 0.99, captureQuality: 0.9,
                isExtremePose: false, detectedFaceCount: 1, perFrameLivenessPassed: true, cameraSource: .builtIn
            )
            _ = try await adjudicator.submitProbeFrame(probe)
        }
        _ = await adjudicator.finalizeOperation(
            operationID: opID, antiSpoofingVerified: true, spoofSuspected: false
        )
        let a1 = now()

        if iteration >= 2 {
            durations["frame_crop_and_infer_sequential", default: []].append(s1 - s0)
            durations["frame_crop_and_infer_parallel", default: []].append(p1 - p0)
            durations["adjudicator_3frame_submit_finalize", default: []].append(a1 - a0)
        }
    }

    for name in durations.keys.sorted() {
        let values = durations[name]!.sorted().map { Double($0) / 1_000_000 }
        print(String(format: "%@ n=%d median_ms=%.3f min_ms=%.3f max_ms=%.3f",
                     name, values.count, values[values.count / 2], values.first!, values.last!))
    }
}
