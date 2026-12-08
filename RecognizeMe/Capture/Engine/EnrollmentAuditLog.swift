// SPDX-License-Identifier: GPL-3.0-only
//
//  EnrollmentAuditLog.swift
//  RecognizeMe
//
//  Strictly non-secret, zero-image structured JSONL audit log for face enrollment sessions
//  (`~/Library/Application Support/RecognizeMe/enrollment-audit.jsonl`).
//  Records session lifecycle, selected camera & lighting sensor metadata, lighting source
//  transitions, debounced feedback changes, and throttled fault heartbeats so lighting/camera/
//  cancellation issues can be diagnosed without ever storing images, embeddings, or passwords.
//

import Foundation

nonisolated struct EnrollmentAuditRecord: Codable, Equatable, Sendable {
    let timestampISO8601: String
    let sessionID: String
    let event: String
    let detail: String?
    let feedback: String?
    let rawFault: String?
    let lightingSource: String?
    let fallbackReason: String?
    let alsService: String?
    let alsIsBuiltIn: Bool?
    let clamshellClosed: Bool?
    let estimatedLux: Double?
    let alsLevelLux: Int64?
    let alsTimestampTicks: UInt64?
    let exifEstimatedLux: Double?
    let exposureISO: Float?
    let exposureDurationSeconds: Double?
    let meanLuminance: Double?
    let faceMeanLuminance: Double?
    let brightClippedRatio: Double?
    let validFaceCount: Int?
    let faceSpan: Double?
    let captureQuality: Double?
    let elapsedMs: Int?

    init(
        timestampISO8601: String = RecognizeMeDateFormatting.iso8601String(),
        sessionID: String,
        event: String,
        detail: String? = nil,
        feedback: String? = nil,
        rawFault: String? = nil,
        lightingSource: String? = nil,
        fallbackReason: String? = nil,
        alsService: String? = nil,
        alsIsBuiltIn: Bool? = nil,
        clamshellClosed: Bool? = nil,
        estimatedLux: Double? = nil,
        alsLevelLux: Int64? = nil,
        alsTimestampTicks: UInt64? = nil,
        exifEstimatedLux: Double? = nil,
        exposureISO: Float? = nil,
        exposureDurationSeconds: Double? = nil,
        meanLuminance: Double? = nil,
        faceMeanLuminance: Double? = nil,
        brightClippedRatio: Double? = nil,
        validFaceCount: Int? = nil,
        faceSpan: Double? = nil,
        captureQuality: Double? = nil,
        elapsedMs: Int? = nil
    ) {
        self.timestampISO8601 = timestampISO8601
        self.sessionID = sessionID
        self.event = event
        self.detail = detail
        self.feedback = feedback
        self.rawFault = rawFault
        self.lightingSource = lightingSource
        self.fallbackReason = fallbackReason
        self.alsService = alsService
        self.alsIsBuiltIn = alsIsBuiltIn
        self.clamshellClosed = clamshellClosed
        self.estimatedLux = Self.round2(estimatedLux)
        self.alsLevelLux = alsLevelLux
        self.alsTimestampTicks = alsTimestampTicks
        self.exifEstimatedLux = Self.round2(exifEstimatedLux)
        self.exposureISO = Self.roundFloat1(exposureISO)
        self.exposureDurationSeconds = Self.round4(exposureDurationSeconds)
        self.meanLuminance = Self.round1(meanLuminance)
        self.faceMeanLuminance = Self.round1(faceMeanLuminance)
        self.brightClippedRatio = Self.round3(brightClippedRatio)
        self.validFaceCount = validFaceCount
        self.faceSpan = Self.round3(faceSpan)
        self.captureQuality = Self.round3(captureQuality)
        self.elapsedMs = elapsedMs
    }

    private static func roundFloat1(_ value: Float?) -> Float? {
        guard let value, value.isFinite else { return nil }
        let rounded = (Double(value) * 10.0).rounded() / 10.0
        guard rounded.isFinite else { return nil }
        return Float(rounded)
    }

    private static func round1(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return (value * 10.0).rounded() / 10.0
    }

    private static func round2(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return (value * 100.0).rounded() / 100.0
    }

    private static func round3(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return (value * 1000.0).rounded() / 1000.0
    }

    private static func round4(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return (value * 10000.0).rounded() / 10000.0
    }
}

nonisolated struct EnrollmentAuditLog: Sendable {
    let fileURL: URL
    let maxFileBytes: Int
    let synchronousWrites: Bool

    static let shared = EnrollmentAuditLog()

    init(
        fileURL: URL = RecognizeMeSharedPaths.enrollmentAuditLogFileURL,
        maxFileBytes: Int = 512 * 1024,
        synchronousWrites: Bool = false
    ) {
        self.fileURL = fileURL
        self.maxFileBytes = maxFileBytes
        self.synchronousWrites = synchronousWrites
    }

    func append(_ record: EnrollmentAuditRecord) {
        if synchronousWrites {
            RecognizeMeJSONLLogger.appendSync(
                record,
                to: fileURL,
                maxFileBytes: maxFileBytes,
                sortedKeys: true
            )
        } else {
            RecognizeMeJSONLLogger.appendAsync(
                record,
                to: fileURL,
                maxFileBytes: maxFileBytes,
                sortedKeys: true
            )
        }
    }

    func flush() {
        RecognizeMeJSONLLogger.flush()
    }
}
