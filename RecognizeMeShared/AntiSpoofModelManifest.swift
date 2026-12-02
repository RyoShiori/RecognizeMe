// SPDX-License-Identifier: GPL-3.0-only
//
//  AntiSpoofModelManifest.swift
//  RecognizeMeShared
//
//  Decodes the bundled `manifest.json` shipped inside the pinned `Models/AntiSpoofLiveness`
//  Git submodule (copied into both `RecognizeMe.app` and `RecognizeMe.prefPane` resources).
//  Both runtime threshold loading and the System Settings version row read strictly from this
//  manifest — never hardcoding model versions or silent fallback thresholds.
//

import Foundation

nonisolated struct AntiSpoofModelManifest: Codable, Equatable, Sendable {
    nonisolated struct DeploymentThreshold: Codable, Equatable, Sendable {
        let port: String
        let threshold: Float
        let exactValidationEerThreshold: Float?
        let sessionAggregation: String?
    }

    nonisolated struct CropSpec: Codable, Equatable, Sendable {
        let detector: String?
        let expansion: Double
        let dyRatio: Double
        let minFaceWidthPx: Double
        let landmarkAlignment: Bool
    }

    /// Structural fallback constant only for default-initialized `LivenessQuorumConfiguration`;
    /// production `AntiSpoofCoreMLProvider` always reads `deploymentThreshold.threshold` from
    /// bundled `manifest.json` and fails closed if the manifest is missing or invalid.
    static let defaultDeploymentThreshold: Float = 0.5300

    let schemaVersion: Int
    let modelName: String
    let modelVersion: String
    let tag: String?
    let repository: String?
    let releaseDate: String?
    let artifact: String
    let sha256: String
    let deploymentThreshold: DeploymentThreshold
    let cropSpec: CropSpec?

    /// Formatted version token for UI display, e.g. `"v1.0.0"`.
    var displayVersionString: String {
        let trimmed = modelVersion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed.hasPrefix("v") ? trimmed : "v\(trimmed)"
    }

    /// Loads `manifest.json` directly from a specific file URL.
    static func load(fromFileURL url: URL) throws -> AntiSpoofModelManifest {
        let data = try Data(contentsOf: url)
        return try JSONDecoder().decode(AntiSpoofModelManifest.self, from: data)
    }

    /// Locates and decodes `manifest.json` from `bundle`'s Resources.
    /// Returns `nil` if absent or malformed (never synthesizes a hardcoded version).
    static func load(from bundle: Bundle) -> AntiSpoofModelManifest? {
        let candidateURL =
            bundle.url(forResource: "manifest", withExtension: "json")
            ?? bundle.url(forResource: "manifest", withExtension: "json", subdirectory: "Models/AntiSpoofLiveness")
            ?? bundle.url(forResource: "manifest", withExtension: "json", subdirectory: "Models")
        guard let url = candidateURL else { return nil }
        return try? load(fromFileURL: url)
    }

    /// Loads `manifest.json` from `primaryBundle` first (e.g. `RecognizeMe.prefPane`), falling back
    /// to the installed `RecognizeMe.app` bundle if needed. Never returns a hardcoded version string.
    static func loadFromBundleOrInstalledApp(
        primaryBundle: Bundle,
        lastReportedAppPath: String? = nil
    ) -> AntiSpoofModelManifest? {
        if let local = load(from: primaryBundle) {
            return local
        }
        if let appURL = RecognizeMeSettingsStore.resolveAppBundleURL(lastReportedPath: lastReportedAppPath),
           let appBundle = Bundle(url: appURL),
           let fromApp = load(from: appBundle) {
            return fromApp
        }
        return nil
    }
}
