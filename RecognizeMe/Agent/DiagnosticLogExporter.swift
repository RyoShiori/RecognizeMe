// SPDX-License-Identifier: GPL-3.0-only
//
//  DiagnosticLogExporter.swift
//  RecognizeMe
//
//  Strictly allowlisted, non-secret diagnostic archive builder shared by the System Settings
//  "Export Logs…" button (delegated to `RecognizeMe.app`) and the `--export-logs` CLI flag.
//
//  Security & Privacy Guarantees:
//    - NEVER opens, traverses, or includes `Vault/` encrypted face templates or Keychain items.
//    - Strictly allowlists specific non-secret JSON/JSONL filenames and rejects symlinks (`lstat`).
//    - Caps per-file copy size and unified OSLog capture duration/bytes.
//    - Redacts the current user's `$HOME` prefix to `~` and masks Continuity Camera device names.
//

import AppKit
import AVFoundation
import CoreGraphics
import Darwin
import Foundation
import OSLog
import Synchronization

// MARK: - Diagnostic Snapshot Schema (Strictly Non-Secret)

nonisolated struct DiagnosticDisplayInfo: Codable, Equatable, Sendable {
    let localizedName: String
    let isBuiltIn: Bool
    let hasPhysicalNotch: Bool
    let width: Int
    let height: Int
    let backingScaleFactor: Double
    let isMain: Bool
    let safeAreaTop: Double?
    let auxiliaryCutoutWidth: Double?
    let centerHUDDefaultWidth: Double?
    let centerHUDDefaultHeight: Double?
    let centerHUDHardwareWidth: Double?
    let resolvedAnchorMode: String?
    let geometryFailureCode: String?

    init(
        localizedName: String,
        isBuiltIn: Bool,
        hasPhysicalNotch: Bool,
        width: Int,
        height: Int,
        backingScaleFactor: Double,
        isMain: Bool,
        safeAreaTop: Double? = nil,
        auxiliaryCutoutWidth: Double? = nil,
        centerHUDDefaultWidth: Double? = nil,
        centerHUDDefaultHeight: Double? = nil,
        centerHUDHardwareWidth: Double? = nil,
        resolvedAnchorMode: String? = nil,
        geometryFailureCode: String? = nil
    ) {
        self.localizedName = localizedName
        self.isBuiltIn = isBuiltIn
        self.hasPhysicalNotch = hasPhysicalNotch
        self.width = width
        self.height = height
        self.backingScaleFactor = backingScaleFactor
        self.isMain = isMain
        self.safeAreaTop = safeAreaTop
        self.auxiliaryCutoutWidth = auxiliaryCutoutWidth
        self.centerHUDDefaultWidth = centerHUDDefaultWidth
        self.centerHUDDefaultHeight = centerHUDDefaultHeight
        self.centerHUDHardwareWidth = centerHUDHardwareWidth
        self.resolvedAnchorMode = resolvedAnchorMode
        self.geometryFailureCode = geometryFailureCode
    }
}

nonisolated struct DiagnosticCameraInfo: Codable, Equatable, Sendable {
    let localizedName: String
    let modelID: String
    let manufacturer: String
    let deviceType: String
    let transportType: String
    let isConnected: Bool
    let isSuspended: Bool
    let cmioPlugInBundleID: String?
    let isVirtual: Bool
    let isUsableAppleCamera: Bool
    let isUsableExternalCamera: Bool
    let isSelectedForRecognizeMe: Bool
}

nonisolated struct DiagnosticPermissionInfo: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable {
        case residentAgent, residentSnapshot, localProcess
    }

    enum ReportedTargetSetting: String, Codable, CaseIterable, Sendable {
        case notListed, askFirst, always
    }

    let cameraAuthorization: String
    let accessibilityTrusted: Bool
    let loginItemState: String?
    let source: Source?
    let protectionOverride: LockScreenControlAccess?
    var userReportedLockScreenAppSetting: ReportedTargetSetting?
}

nonisolated struct DiagnosticExportedFileEntry: Codable, Equatable, Sendable {
    let relativePath: String
    let bytes: Int
    let lineCount: Int?
}

nonisolated struct DiagnosticPlatformInfo: Codable, Equatable, Sendable {
    let processArchitecture: String
    let isTranslated: Bool
    let hasNeuralEngine: Bool
    let cpuBrand: String?
}

nonisolated struct DiagnosticEnvironmentSummary: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let exportedAtISO8601: String
    let appVersion: String
    let bundleIdentifier: String
    let bundlePath: String
    let antiSpoofModelVersion: String?
    let macOSVersion: String
    let hardwareModel: String?
    let architecture: String
    let platform: DiagnosticPlatformInfo?
    let uptimeSeconds: Int
    let displays: [DiagnosticDisplayInfo]
    let cameras: [DiagnosticCameraInfo]
    let ambientLightSensors: ALSDiagnosticsSnapshot?
    let permissions: DiagnosticPermissionInfo?
    let settings: RecognizeMeSettings?
    let agentStatus: RecognizeMeAgentStatusSnapshot?
    let includedFiles: [DiagnosticExportedFileEntry]
    let skippedFiles: [String]
}

nonisolated struct DiagnosticExportOptions: Sendable {
    let appSupportDirectory: URL
    let destinationZipURL: URL
    let includeOSLog: Bool
    let includeHardwareProbes: Bool
    let maxBytesPerLogFile: Int
    let maxOSLogBytes: Int
    let homeDirectoryPathToRedact: String
    let displaysSnapshot: [DiagnosticDisplayInfo]
    let permissionsSnapshot: DiagnosticPermissionInfo?

    init(
        appSupportDirectory: URL = RecognizeMeSharedPaths.applicationSupportDirectory,
        destinationZipURL: URL,
        includeOSLog: Bool = true,
        includeHardwareProbes: Bool = true,
        maxBytesPerLogFile: Int = 2 * 1024 * 1024,
        maxOSLogBytes: Int = 512 * 1024,
        homeDirectoryPathToRedact: String = FileManager.default.homeDirectoryForCurrentUser.path,
        displaysSnapshot: [DiagnosticDisplayInfo] = [],
        permissionsSnapshot: DiagnosticPermissionInfo? = nil
    ) {
        self.appSupportDirectory = appSupportDirectory
        self.destinationZipURL = destinationZipURL
        self.includeOSLog = includeOSLog
        self.includeHardwareProbes = includeHardwareProbes
        self.maxBytesPerLogFile = maxBytesPerLogFile
        self.maxOSLogBytes = maxOSLogBytes
        self.homeDirectoryPathToRedact = homeDirectoryPathToRedact
        self.displaysSnapshot = displaysSnapshot
        self.permissionsSnapshot = permissionsSnapshot
    }
}

nonisolated struct DiagnosticExportResult: Codable, Equatable, Sendable {
    let exportedPath: String
    let archiveBytes: Int
    let includedFiles: [DiagnosticExportedFileEntry]
    let skippedFiles: [String]
}

nonisolated enum DiagnosticExportError: Error, LocalizedError, Sendable {
    case destinationIsSymlink(String)
    case zipArchiveCreationFailed(String)

    var errorDescription: String? {
        switch self {
        case .destinationIsSymlink(let path):
            return "Refusing to overwrite symlink at destination: \(path)"
        case .zipArchiveCreationFailed(let detail):
            return detail
        }
    }
}

// MARK: - Exporter Implementation

nonisolated enum RecognizeMeDiagnosticExporter {
    /// Strict filename allowlist inside `~/Library/Application Support/RecognizeMe/`.
    /// `Vault/` and all unknown files are NEVER opened or included.
    static let allowlistedLogFilenames: [String] = [
        "agent-events.jsonl",
        "enrollment-audit.jsonl",
        "anti-spoof-audit.jsonl",
        "template-evolution-audit.jsonl",
        "update-audit.jsonl",
        "agent-status.json",
        "settings.json",
    ]

    static func defaultArchiveFilename(now: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return "RecognizeMe-Diagnostics-\(formatter.string(from: now)).zip"
    }

    static func defaultDesktopArchiveURL(now: Date = Date()) -> URL {
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        return desktop.appendingPathComponent(defaultArchiveFilename(now: now))
    }

    /// Captures current display geometry on `@MainActor` prior to running the off-main export task.
    @MainActor
    static func captureDisplayDiagnosticsOnMain() -> [DiagnosticDisplayInfo] {
        let mainScreen = NSScreen.main
        return NSScreen.screens.map { screen in
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)
                .map { CGDirectDisplayID($0.uint32Value) } ?? 0
            let isBuiltIn = displayID != 0 && (CGDisplayIsBuiltin(displayID) != 0)
            let geom = LockScreenIslandMetrics.inspectDisplayGeometry(for: screen)
            let hasNotch = (geom.auxiliaryCutoutWidth != nil && geom.safeAreaTop > 0) || geom.centerHUDDefaultFrame != nil
            return DiagnosticDisplayInfo(
                localizedName: screen.localizedName,
                isBuiltIn: isBuiltIn,
                hasPhysicalNotch: hasNotch,
                width: Int(screen.frame.width.rounded()),
                height: Int(screen.frame.height.rounded()),
                backingScaleFactor: Double(screen.backingScaleFactor),
                isMain: screen === mainScreen,
                safeAreaTop: geom.safeAreaTop,
                auxiliaryCutoutWidth: geom.auxiliaryCutoutWidth,
                centerHUDDefaultWidth: geom.centerHUDDefaultFrame.map { Double($0.width) },
                centerHUDDefaultHeight: geom.centerHUDDefaultFrame.map { Double($0.height) },
                centerHUDHardwareWidth: geom.centerHUDHardwareFrame.map { Double($0.width) },
                resolvedAnchorMode: geom.resolvedAnchorMode?.rawValue,
                geometryFailureCode: geom.failureCode?.rawValue
            )
        }
    }

    /// Builds a strictly non-secret `.zip` diagnostic bundle at `options.destinationZipURL`.
    /// Safe to run off `@MainActor`.
    static func exportArchive(options: DiagnosticExportOptions) throws -> DiagnosticExportResult {
        RecognizeMeJSONLLogger.flush()

        let fm = FileManager.default
        let stagingParent = fm.temporaryDirectory
            .appendingPathComponent("recognizeme-diag-\(UUID().uuidString)", isDirectory: true)
        try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: stagingParent)
        defer { try? fm.removeItem(at: stagingParent) }

        let archiveStem: String
        let destStem = options.destinationZipURL.deletingPathExtension().lastPathComponent
        if !destStem.isEmpty
            && !destStem.hasPrefix(".")
            && !destStem.contains("/")
            && !destStem.contains("..")
            && !destStem.contains("\0") {
            archiveStem = destStem
        } else {
            archiveStem = "RecognizeMe-Diagnostics"
        }

        let bundleRoot = stagingParent.appendingPathComponent(archiveStem, isDirectory: true)
        let logsDir = bundleRoot.appendingPathComponent("logs", isDirectory: true)
        try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: bundleRoot)
        try RecognizeMeSecureFileIO.ensurePrivateDirectory(at: logsDir)

        var includedFiles: [DiagnosticExportedFileEntry] = []
        var skippedFiles: [String] = []
        var cachedRawFiles: [String: Data] = [:]

        // 1. Verify support directory is a genuine directory (not a symlink) before reading allowlisted logs.
        var supportStat = stat()
        let supportDirValid: Bool
        if lstat(options.appSupportDirectory.path, &supportStat) == 0 {
            if (supportStat.st_mode & S_IFMT) == S_IFDIR {
                supportDirValid = true
            } else {
                supportDirValid = false
                skippedFiles.append("appSupportDirectory (symlink_or_non_directory_rejected)")
            }
        } else {
            supportDirValid = false
            skippedFiles.append("appSupportDirectory (missing)")
        }

        // Copy strictly allowlisted non-secret files (atomic O_NOFOLLOW + bounded tail read).
        if supportDirValid {
            for filename in allowlistedLogFilenames {
                let sourceURL = options.appSupportDirectory.appendingPathComponent(filename)
                guard let outcome = readRegularFileBounded(at: sourceURL, maxBytes: options.maxBytesPerLogFile) else {
                    skippedFiles.append("\(filename) (missing)")
                    continue
                }
                switch outcome {
                case .rejected(let reason):
                    skippedFiles.append("\(filename) (\(reason))")
                case .loaded(let rawData, let truncated):
                    if !truncated && (filename == "settings.json" || filename == "agent-status.json") {
                        cachedRawFiles[filename] = rawData
                    }
                    let sanitizedData = redactHomePaths(in: rawData, homePath: options.homeDirectoryPathToRedact)
                    let destURL = logsDir.appendingPathComponent(filename)
                    try RecognizeMeSecureFileIO.writePrivateAtomic(sanitizedData, to: destURL)
                    includedFiles.append(DiagnosticExportedFileEntry(
                        relativePath: "logs/\(filename)",
                        bytes: sanitizedData.count,
                        lineCount: countLines(in: sanitizedData)
                    ))
                    if truncated {
                        skippedFiles.append("\(filename) (truncated_to_tail_\(options.maxBytesPerLogFile)_bytes)")
                    }
                }
            }
        }

        // 2. Capture recent unified system logs (`subsystem == "ryo.RecognizeMe"`), retaining the newest tail.
        if options.includeOSLog {
            let osLogText = collectUnifiedOSLogText(maxBytes: options.maxOSLogBytes)
            let sanitized = redactHomePath(in: osLogText, homePath: options.homeDirectoryPathToRedact)
            let osLogData = Data(sanitized.utf8)
            if !osLogData.isEmpty {
                let destURL = logsDir.appendingPathComponent("unified-oslog-24h.txt")
                try RecognizeMeSecureFileIO.writePrivateAtomic(osLogData, to: destURL)
                includedFiles.append(DiagnosticExportedFileEntry(
                    relativePath: "logs/unified-oslog-24h.txt",
                    bytes: osLogData.count,
                    lineCount: countLines(in: osLogData)
                ))
            } else {
                skippedFiles.append("unified-oslog-24h.txt (empty)")
            }
        }

        // 3. Decode settings & status snapshots from the exact bytes copied in step 1 (zero double-read / skew).
        let loadedSettings: RecognizeMeSettings? = cachedRawFiles["settings.json"].flatMap {
            try? JSONDecoder().decode(RecognizeMeSettings.self, from: $0)
        }
        var rawReportedAppPath: String? = nil
        let loadedStatus: RecognizeMeAgentStatusSnapshot? = cachedRawFiles["agent-status.json"].flatMap { data in
            guard var decoded = try? JSONDecoder().decode(RecognizeMeAgentStatusSnapshot.self, from: data) else {
                return nil
            }
            rawReportedAppPath = decoded.appBundlePath
            decoded.appBundlePath = redactHomePath(in: decoded.appBundlePath, homePath: options.homeDirectoryPathToRedact)
            return decoded
        }

        // 4. Probe hardware cameras & ambient light sensors (strictly read-only).
        let cameras = options.includeHardwareProbes ? collectCameraDiagnostics() : []
        let alsSnapshot = options.includeHardwareProbes ? IOHIDAmbientLightSensorReader.collectDiagnosticsSnapshot() : nil
        let antiSpoofManifest = AntiSpoofModelManifest.loadFromBundleOrInstalledApp(
            primaryBundle: .main,
            lastReportedAppPath: rawReportedAppPath
        )

        // 5. Write human-readable privacy notice `README.txt`.
        let readmeText = """
        RecognizeMe Diagnostic Archive
        ==============================

        This archive contains strictly non-secret diagnostic data for troubleshooting:
          - diagnostics-summary.json : App/model versions, macOS & hardware metadata, display/camera/ALS probes, settings, and status
          - logs/*.jsonl             : Structured event, enrollment, anti-spoof, template-evolution, and Sparkle update logs
          - logs/unified-oslog-24h.txt : Recent macOS unified log entries for subsystem ryo.RecognizeMe

        Excluded for your privacy and security:
          - No macOS login passwords or Keychain items
          - No raw camera frames or face images
          - No encrypted face templates (Vault/ is never accessed)
          - No face embeddings or raw similarity scores
          - User home directory prefixes are redacted to '~'
        """
        let readmeData = Data(readmeText.utf8)
        let readmeURL = bundleRoot.appendingPathComponent("README.txt")
        try RecognizeMeSecureFileIO.writePrivateAtomic(readmeData, to: readmeURL)
        includedFiles.append(DiagnosticExportedFileEntry(
            relativePath: "README.txt",
            bytes: readmeData.count,
            lineCount: countLines(in: readmeData)
        ))

        // 6. Write `diagnostics-summary.json`.
        let summaryPath = "diagnostics-summary.json"
        let bundlePathRedacted = redactHomePath(in: Bundle.main.bundleURL.path, homePath: options.homeDirectoryPathToRedact)
        let summary = DiagnosticEnvironmentSummary(
            schemaVersion: 1,
            exportedAtISO8601: RecognizeMeDateFormatting.iso8601String(),
            appVersion: RecognizeMeSettingsStore.currentBundleVersionString(),
            bundleIdentifier: Bundle.main.bundleIdentifier ?? RecognizeMeSharedPaths.appBundleIdentifier,
            bundlePath: bundlePathRedacted,
            antiSpoofModelVersion: antiSpoofManifest?.displayVersionString,
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            hardwareModel: readSysctlString("hw.model"),
            architecture: readSysctlString("hw.machine") ?? HostPlatform.current.processArchitecture.rawValue,
            platform: DiagnosticPlatformInfo(
                processArchitecture: HostPlatform.current.processArchitecture.rawValue,
                isTranslated: HostPlatform.current.isTranslated,
                hasNeuralEngine: HostPlatform.current.hasNeuralEngine,
                cpuBrand: readSysctlString("machdep.cpu.brand_string")
            ),
            uptimeSeconds: Int(ProcessInfo.processInfo.systemUptime.rounded()),
            displays: options.displaysSnapshot,
            cameras: cameras,
            ambientLightSensors: alsSnapshot,
            permissions: options.permissionsSnapshot,
            settings: loadedSettings,
            agentStatus: loadedStatus,
            includedFiles: includedFiles,
            skippedFiles: skippedFiles
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let summaryData = try encoder.encode(summary)
        let summaryURL = bundleRoot.appendingPathComponent(summaryPath)
        try RecognizeMeSecureFileIO.writePrivateAtomic(summaryData, to: summaryURL)
        includedFiles.append(DiagnosticExportedFileEntry(
            relativePath: summaryPath,
            bytes: summaryData.count,
            lineCount: countLines(in: summaryData)
        ))

        // 7. Create `.zip` archive via macOS built-in `/usr/bin/ditto` with owner-only `0600` permissions,
        //    refusing to overwrite any pre-existing symlink and supporting cross-volume destinations cleanly.
        let tempZipURL = stagingParent.appendingPathComponent("archive.zip")
        try createZipArchive(sourceDirectory: bundleRoot, destinationZipURL: tempZipURL)
        _ = chmod(tempZipURL.path, 0o600)

        let destParent = options.destinationZipURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: destParent.path) {
            try fm.createDirectory(at: destParent, withIntermediateDirectories: true)
        }
        var destStat = stat()
        if lstat(options.destinationZipURL.path, &destStat) == 0,
           (destStat.st_mode & S_IFMT) == S_IFLNK {
            throw DiagnosticExportError.destinationIsSymlink(options.destinationZipURL.path)
        }

        if fm.fileExists(atPath: options.destinationZipURL.path) {
            do {
                _ = try fm.replaceItemAt(options.destinationZipURL, withItemAt: tempZipURL)
            } catch {
                // Cross-volume fallback (e.g., saving from `$TMPDIR` onto an external drive or iCloud Drive).
                let zipBytes = try Data(contentsOf: tempZipURL)
                try zipBytes.write(to: options.destinationZipURL, options: [.atomic])
            }
        } else {
            try fm.moveItem(at: tempZipURL, to: options.destinationZipURL)
        }
        _ = chmod(options.destinationZipURL.path, 0o600)

        let archiveBytes = (try? options.destinationZipURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return DiagnosticExportResult(
            exportedPath: options.destinationZipURL.path,
            archiveBytes: archiveBytes,
            includedFiles: includedFiles,
            skippedFiles: skippedFiles
        )
    }

    // MARK: - Private Helpers

    private enum BoundedFileRead {
        case loaded(data: Data, truncated: Bool)
        case rejected(reason: String)
    }

    /// Atomically opens `url` with `O_NOFOLLOW | O_CLOEXEC` (eliminating symlink TOCTOU races),
    /// confirms `S_IFREG` via `fstat`, and reads strictly at most the newest `maxBytes` via `lseek`.
    private static func readRegularFileBounded(at url: URL, maxBytes: Int) -> BoundedFileRead? {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                return nil
            }
            if err == ELOOP {
                return .rejected(reason: "symlink_rejected")
            }
            return .rejected(reason: "unreadable")
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else {
            return .rejected(reason: "unreadable")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            return .rejected(reason: "not_regular_file")
        }

        let fileSize = max(0, Int64(st.st_size))
        var truncated = false
        let bytesToRead: Int
        if maxBytes > 0 && fileSize > Int64(maxBytes) {
            truncated = true
            let offset = fileSize - Int64(maxBytes)
            guard lseek(fd, offset, SEEK_SET) == offset else {
                return .rejected(reason: "unreadable")
            }
            bytesToRead = maxBytes
        } else {
            bytesToRead = Int(fileSize)
        }

        var data = Data()
        data.reserveCapacity(bytesToRead)
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        var remaining = bytesToRead
        while remaining > 0 {
            let toRead = min(chunk.count, remaining)
            let n = read(fd, &chunk, toRead)
            if n < 0 {
                if errno == EINTR { continue }
                return .rejected(reason: "unreadable")
            }
            if n == 0 { break }
            data.append(contentsOf: chunk[0..<n])
            remaining -= n
        }

        if truncated {
            data = tailSliceAlignedToNewline(data, maxBytes: data.count, forceDropPartialFirstLine: true)
        }
        return .loaded(data: data, truncated: truncated)
    }

    private static func countLines(in data: Data) -> Int {
        guard !data.isEmpty else { return 0 }
        let newlines = data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        return data.last == 0x0A ? newlines : (newlines + 1)
    }

    private static func tailSliceAlignedToNewline(
        _ data: Data,
        maxBytes: Int,
        forceDropPartialFirstLine: Bool = false
    ) -> Data {
        guard !data.isEmpty else { return data }
        let needsTrim = (maxBytes > 0 && data.count > maxBytes)
        guard needsTrim || forceDropPartialFirstLine else { return data }
        let start = needsTrim ? (data.count - maxBytes) : 0
        if let nl = data[start...].firstIndex(of: 0x0A), nl + 1 < data.count {
            return Data(data[(nl + 1)...])
        }
        return Data(data[start...])
    }

    static func redactHomePath(in text: String, homePath: String) -> String {
        let trimmed = homePath.hasSuffix("/") ? String(homePath.dropLast()) : homePath
        guard !trimmed.isEmpty, trimmed != "/" else { return text }
        let escapedSlash = trimmed.replacingOccurrences(of: "/", with: "\\/")
        var result = text.replacingOccurrences(of: trimmed, with: "~", options: [.caseInsensitive])
        if escapedSlash != trimmed {
            result = result.replacingOccurrences(of: escapedSlash, with: "~", options: [.caseInsensitive])
        }
        return result
    }

    private static func redactHomePaths(in data: Data, homePath: String) -> Data {
        guard let text = String(data: data, encoding: .utf8) else {
            return data
        }
        return Data(redactHomePath(in: text, homePath: homePath).utf8)
    }

    static func collectCameraDiagnostics() -> [DiagnosticCameraInfo] {
        CameraDeviceSelector.collectDiagnosticCameraRecords().map { record in
            let device = record.device
            let isContinuity = CameraDeviceSelector.isContinuityCamera(
                deviceType: device.deviceType,
                plugInBundleID: record.plugInBundleID
            )
            let safeName = isContinuity ? "<redacted-continuity-camera>" : device.localizedName
            let transportHex = String(format: "0x%08x", UInt32(bitPattern: device.transportType))
            return DiagnosticCameraInfo(
                localizedName: safeName,
                modelID: device.modelID,
                manufacturer: record.manufacturer ?? device.manufacturer,
                deviceType: device.deviceType.rawValue,
                transportType: transportHex,
                isConnected: device.isConnected,
                isSuspended: device.isSuspended,
                cmioPlugInBundleID: record.plugInBundleID,
                isVirtual: record.isVirtual,
                isUsableAppleCamera: record.isUsableAppleCamera,
                isUsableExternalCamera: record.isUsableExternalCamera,
                isSelectedForRecognizeMe: record.isSelectedDefault
            )
        }
    }

    private static func collectUnifiedOSLogText(maxBytes: Int) -> String {
        if let cliOutput = runLogShowCommand(maxBytes: maxBytes),
           cliOutput.split(separator: "\n").count > 1 {
            return cliOutput
        }
        return collectInProcessOSLogStore(maxBytes: maxBytes)
    }

    private enum SubprocessStream {
        case stdout
        case stderr
    }

    private struct BoundedSubprocessResult {
        let terminationStatus: Int32
        let timedOut: Bool
        let wasTrimmed: Bool
        let output: Data
    }

    /// Runs a subprocess with concurrent pipe draining (preventing pipe-buffer deadlocks),
    /// rolling tail retention, monotonic timeout, and `SIGTERM -> SIGKILL` escalation.
    private static func runBoundedSubprocess(
        executablePath: String,
        arguments: [String],
        timeoutSeconds: TimeInterval,
        maxOutputBytes: Int,
        stream: SubprocessStream
    ) throws -> BoundedSubprocessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executablePath)
        proc.arguments = arguments

        let pipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        switch stream {
        case .stdout:
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
        case .stderr:
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = pipe
        }

        try proc.run()

        let readerHandle = pipe.fileHandleForReading
        let stateBox = Mutex<(data: Data, trimmed: Bool)>((Data(), false))
        let highWaterMark = max(maxOutputBytes, 16 * 1024) + 64 * 1024
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = readerHandle.availableData
                if chunk.isEmpty { break }
                stateBox.withLock { state in
                    state.data.append(chunk)
                    if maxOutputBytes > 0 && state.data.count > highWaterMark {
                        state.data.removeSubrange(0..<(state.data.count - maxOutputBytes))
                        state.trimmed = true
                    }
                }
            }
            readGroup.leave()
        }

        let deadline = RecognizeMeMonotonicClock.continuousSeconds().map { $0 + timeoutSeconds }
        var timedOut = false
        while proc.isRunning,
              let dl = deadline,
              let now = RecognizeMeMonotonicClock.continuousSeconds(),
              now < dl {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if proc.isRunning {
            timedOut = true
            proc.terminate()
            let killDeadline = RecognizeMeMonotonicClock.continuousSeconds().map { $0 + 0.5 }
            while proc.isRunning,
                  let kdl = killDeadline,
                  let now = RecognizeMeMonotonicClock.continuousSeconds(),
                  now < kdl {
                Thread.sleep(forTimeInterval: 0.025)
            }
            if proc.isRunning {
                _ = kill(proc.processIdentifier, SIGKILL)
            }
        }
        proc.waitUntilExit()
        _ = readGroup.wait(timeout: .now() + 1.0)
        try? readerHandle.close()

        let finalState = stateBox.withLock { $0 }
        return BoundedSubprocessResult(
            terminationStatus: proc.terminationStatus,
            timedOut: timedOut,
            wasTrimmed: finalState.trimmed,
            output: finalState.data
        )
    }

    private static func runLogShowCommand(maxBytes: Int) -> String? {
        guard let result = try? runBoundedSubprocess(
            executablePath: "/usr/bin/log",
            arguments: [
                "show",
                "--predicate", "subsystem == \"ryo.RecognizeMe\"",
                "--last", "24h",
                "--style", "compact",
            ],
            timeoutSeconds: 5.0,
            maxOutputBytes: maxBytes,
            stream: .stdout
        ), !result.output.isEmpty else {
            return nil
        }
        let trimmed = tailSliceAlignedToNewline(
            result.output,
            maxBytes: maxBytes,
            forceDropPartialFirstLine: result.wasTrimmed
        )
        return String(decoding: trimmed, as: UTF8.self)
    }

    private static func collectInProcessOSLogStore(maxBytes: Int) -> String {
        guard let store = try? OSLogStore(scope: .currentProcessIdentifier) else {
            return ""
        }
        let since = store.position(date: Date().addingTimeInterval(-24 * 3600))
        let predicate = NSPredicate(format: "subsystem == %@", "ryo.RecognizeMe")
        guard let entries = try? store.getEntries(at: since, matching: predicate) else {
            return ""
        }
        // Keep a rolling window of the newest entries within `maxBytes`.
        var lines: [String] = []
        var headIndex = 0
        var totalBytes = 0
        for entry in entries {
            guard let logEntry = entry as? OSLogEntryLog else { continue }
            let ts = RecognizeMeDateFormatting.iso8601String(from: logEntry.date)
            let line = "\(ts) [\(logEntry.category)] \(logEntry.composedMessage)"
            let lineBytes = line.utf8.count + 1
            lines.append(line)
            totalBytes += lineBytes
            while totalBytes > maxBytes && headIndex < lines.count {
                totalBytes -= (lines[headIndex].utf8.count + 1)
                headIndex += 1
            }
            if headIndex >= 256 && headIndex * 2 >= lines.count {
                lines.removeFirst(headIndex)
                headIndex = 0
            }
        }
        let retained = headIndex > 0 ? Array(lines[headIndex...]) : lines
        return retained.isEmpty ? "" : (retained.joined(separator: "\n") + "\n")
    }

    private static func createZipArchive(sourceDirectory: URL, destinationZipURL: URL) throws {
        let result = try runBoundedSubprocess(
            executablePath: "/usr/bin/ditto",
            arguments: [
                "-c", "-k",
                "--norsrc",
                "--keepParent",
                sourceDirectory.path,
                destinationZipURL.path,
            ],
            timeoutSeconds: 30.0,
            maxOutputBytes: 16 * 1024,
            stream: .stderr
        )
        guard !result.timedOut else {
            throw DiagnosticExportError.zipArchiveCreationFailed("ditto timed out while creating archive")
        }
        guard result.terminationStatus == 0 else {
            let errMsg = String(decoding: result.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DiagnosticExportError.zipArchiveCreationFailed(
                errMsg.isEmpty ? "ditto exited with status \(result.terminationStatus)" : errMsg
            )
        }
    }

    private static func readSysctlString(_ name: String) -> String? {
        var size: size_t = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        let bytes = buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
