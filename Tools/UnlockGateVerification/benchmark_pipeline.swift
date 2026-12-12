// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation
import Synchronization

/// Measures production listeners and model code using synthetic pixels and temporary stores.
@MainActor
func benchmarkPipeline(appURL: URL) async throws {
    guard let bundle = Bundle(url: appURL) else { throw CocoaError(.fileReadNoSuchFile) }
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("recognizeme-benchmark-\(UUID())")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let backend = InMemoryKeychainBackend()
    let adjudicator = UnlockAdjudicator(
        templateVault: TemplateVault(vaultDirectoryURL: dir.appendingPathComponent("vault"), keyStore: InMemoryTestKeyStore()),
        escrowVault: EscrowSecretVault(keychainBackend: backend),
        lockoutStore: KeychainLockoutStateStore(backend: backend)
    )
    let runtime = RecognitionPipelineRuntime(adjudicator: adjudicator, bundle: bundle,
                                             antiSpoofAuditLogURL: dir.appendingPathComponent("pad.jsonl"))
    let now = { DispatchTime.now().uptimeNanoseconds }
    var durations: [String: [UInt64]] = [:]
    let userID = UUID()
    let pixels = Data((0..<(112 * 112)).map { UInt8(truncatingIfNeeded: $0 * 13) })
    guard let source = CGDataProvider(data: pixels as CFData),
          let image = CGImage(width: 112, height: 112, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: 112,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: [], provider: source, decode: nil,
                              shouldInterpolate: false, intent: .defaultIntent) else { throw CocoaError(.coderInvalidValue) }
    let points = FaceAligner.arcFaceTemplate112
    let landmarks = FivePointFaceLandmarks(leftEye: points[0], rightEye: points[1], noseTip: points[2],
                                           leftMouth: points[3], rightMouth: points[4])
    var samples: [FacePoseDirection: [FaceCropSample]] = [:]
    for direction in FacePoseDirection.requiredDirections {
        for index in 0..<5 {
            let metadata = FaceSampleMetadata(direction: direction, bucketIndex: index, capturedAt: Date(),
                                              rawPitchDegrees: 0, effectivePitchOffsetDegrees: 0, yawDegrees: 0,
                                              rollDegrees: 0, detectionConfidence: 1, captureQuality: 1,
                                              normalizedBoundingBox: CGRect(x: 0, y: 0, width: 1, height: 1),
                                              estimatedLux: nil, exposureISO: nil, exposureDurationSeconds: nil, meanLuminance: 128)
            samples[direction, default: []].append(FaceCropSample(id: UUID(), direction: direction, image: image,
                                                                  metadata: metadata, fivePoints: landmarks))
        }
    }
    let batch = EnrollmentSampleBatch(enrollmentID: userID, createdAt: Date(), usedFewerAngles: false,
                                      configurationDisplayAngle: 0, effectivePitchOffsetDegrees: 0, samplesByDirection: samples)
    for iteration in 0..<10 {
        let firstCalibration = Mutex<UInt64?>(nil)
        let monitor = LockScreenSessionMonitor(deferInitialQuery: true, sessionLockStateProvider: {
            firstCalibration.withLock { if $0 == nil { $0 = DispatchTime.now().uptimeNanoseconds } }
            return .unlocked
        }, lockUIShowingProvider: { false }, screenSaverRunningProvider: { false })
        let agent = LockScreenUnlockAgent(
            configuration: .init(attachToCGSSpace: false, startIslandController: false, publishSystemStatusSnapshots: false,
                                 muteAudio: true, eventLogURL: dir.appendingPathComponent("events.jsonl")),
            initialSettings: RecognizeMeSettings(agentEnabled: false), pipelineRuntime: runtime,
            externalCameraApprovalStore: ExternalCameraApprovalStore(keychainBackend: backend), sessionMonitor: monitor,
            legacyKeychainMigrationHandler: { .alreadyCompleted }
        )
        let start = now()
        agent.start()
        await agent.waitForStartupReady()
        guard agent.hasInstalledWorkspaceObservers, monitor.isMonitoring,
              let listening = firstCalibration.withLock({ $0 }) else { throw CocoaError(.coderInvalidValue) }
        agent.stop()

        // A lock-cycle preload and an enrollment request can ask for the same cold model.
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
        if iteration > 0 {
            durations["start_to_listener_calibration", default: []].append(listening - start)
            durations["two_concurrent_faceprint_loads", default: []].append(loaded - loading)
            durations["enroll_25_crops", default: []].append(saved - saving)
        }
    }
    for name in durations.keys.sorted() {
        let values = durations[name]!.sorted().map { Double($0) / 1_000_000 }
        print("\(name) n=\(values.count) median_ms=\(values[values.count / 2]) min_ms=\(values.first!) max_ms=\(values.last!)")
    }
}
