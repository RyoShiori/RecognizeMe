#!/usr/bin/env swift
// SPDX-License-Identifier: GPL-3.0-only
//
//  generate_prefpane_icns.swift
//  RecognizeMe Packaging
//
//  Generates a full-bleed multi-resolution `RecognizeMePrefPane.icns` (matching System Settings'
//  sidebar framing) directly from a compiled AppKit icon asset (`Assets.car` / `.icns`) inside
//  the built `RecognizeMe.app` bundle, so beta builds keep the App, standalone Settings app, and
//  System Settings preference pane icons visually identical without maintaining a second `.icns`.
//
//  Usage:
//    swift Packaging/generate_prefpane_icns.swift \
//      --app-bundle <path-to-RecognizeMe.app> \
//      --icon-name <RecognizeMeBeta> \
//      --output <path-to-RecognizeMePrefPane.icns>
//

import AppKit
import CoreGraphics
import Foundation
import ImageIO

private func fail(_ message: String) -> Never {
    fputs("ERROR: \(message)\n", stderr)
    exit(1)
}

private func parseArgs() -> (appBundlePath: String, iconName: String, outputPath: String) {
    let args = CommandLine.arguments
    var appBundlePath = ""
    var iconName = ""
    var outputPath = ""

    var i = 1
    while i < args.count {
        switch args[i] {
        case "--app-bundle":
            guard i + 1 < args.count else { fail("--app-bundle requires a value") }
            appBundlePath = args[i + 1]
            i += 2
        case "--icon-name":
            guard i + 1 < args.count else { fail("--icon-name requires a value") }
            iconName = args[i + 1]
            i += 2
        case "--output":
            guard i + 1 < args.count else { fail("--output requires a value") }
            outputPath = args[i + 1]
            i += 2
        default:
            fail("Unknown argument: \(args[i])")
        }
    }

    guard !appBundlePath.isEmpty, !iconName.isEmpty, !outputPath.isEmpty else {
        fail("Usage: generate_prefpane_icns.swift --app-bundle <app> --icon-name <name> --output <icns>")
    }
    let validIconName = iconName.unicodeScalars.allSatisfy { scalar in
        (scalar >= "A" && scalar <= "Z")
            || (scalar >= "a" && scalar <= "z")
            || (scalar >= "0" && scalar <= "9")
            || scalar == "." || scalar == "_" || scalar == "-"
    }
    guard validIconName, !iconName.hasPrefix("."), !iconName.contains("..") else {
        fail("Invalid --icon-name '\(iconName)'")
    }
    return (appBundlePath, iconName, outputPath)
}

/// Computes the centered square bounding box of opaque pixels (`alpha >= 128`) in a single pass,
/// returning `nil` if the image has no opaque pixels.
private func opaqueSquircleBounds(in image: CGImage) -> CGRect? {
    let w = image.width
    let h = image.height
    guard w > 0, h > 0 else { return nil }
    var data = [UInt8](repeating: 0, count: w * h * 4)
    guard let cs = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: &data,
              width: w,
              height: h,
              bitsPerComponent: 8,
              bytesPerRow: w * 4,
              space: cs,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        return nil
    }
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

    var minX = w
    var minY = h
    var maxX = -1
    var maxY = -1
    for y in 0..<h {
        let rowOffset = y * w * 4
        for x in 0..<w {
            if data[rowOffset + x * 4 + 3] >= 128 {
                if x < minX { minX = x }
                if x > maxX { maxX = x }
                if y < minY { minY = y }
                if y > maxY { maxY = y }
            }
        }
    }
    guard maxX >= minX, maxY >= minY else { return nil }

    let side = min(min(w, h), max(maxX - minX + 1, maxY - minY + 1))
    let centerX = (minX + maxX + 1) / 2
    let centerY = (minY + maxY + 1) / 2
    let originX = max(0, min(w - side, centerX - side / 2))
    let originY = max(0, min(h - side, centerY - side / 2))
    return CGRect(x: originX, y: originY, width: side, height: side)
}

private func loadCroppedHighResIcon(appBundleURL: URL, iconName: String) -> (source: CGImage, cropped: CGImage) {
    // 1. Prefer the compiled Liquid Glass / Asset Catalog image inside `Assets.car` (1024x1024).
    if let bundle = Bundle(url: appBundleURL),
       let nsImage = bundle.image(forResource: iconName) {
        let targetSide = 1024
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: targetSide,
            pixelsHigh: targetSide,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) {
            rep.size = NSSize(width: targetSide, height: targetSide)
            NSGraphicsContext.saveGraphicsState()
            if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
                ctx.imageInterpolation = .high
                NSGraphicsContext.current = ctx
                NSAppearance(named: .aqua)?.performAsCurrentDrawingAppearance {
                    nsImage.draw(
                        in: NSRect(x: 0, y: 0, width: targetSide, height: targetSide),
                        from: .zero,
                        operation: .sourceOver,
                        fraction: 1.0
                    )
                }
            }
            NSGraphicsContext.restoreGraphicsState()
            if let cg = rep.cgImage,
               let cropRect = opaqueSquircleBounds(in: cg),
               let cropped = cg.cropping(to: cropRect) {
                return (cg, cropped)
            }
        }
    }

    // 2. Fallback to the compiled `.icns` file in `Contents/Resources/` (pure ImageIO, zero UI dependency).
    let icnsURL = appBundleURL
        .appendingPathComponent("Contents/Resources", isDirectory: true)
        .appendingPathComponent("\(iconName).icns")
    guard let src = CGImageSourceCreateWithURL(icnsURL as CFURL, nil) else {
        fail("Unable to load '\(iconName)' from Assets.car or \(icnsURL.path)")
    }
    var bestImage: CGImage?
    for idx in 0..<CGImageSourceGetCount(src) {
        if let img = CGImageSourceCreateImageAtIndex(src, idx, nil) {
            if bestImage == nil || img.width > bestImage!.width {
                bestImage = img
            }
        }
    }
    guard let resolved = bestImage,
          let cropRect = opaqueSquircleBounds(in: resolved),
          let cropped = resolved.cropping(to: cropRect) else {
        fail("No opaque bitmap representations found in \(icnsURL.path)")
    }
    return (resolved, cropped)
}

private func writeScaledPNG(_ source: CGImage, pixels: Int, to url: URL) {
    guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
          let ctx = CGContext(
              data: nil,
              width: pixels,
              height: pixels,
              bitsPerComponent: 8,
              bytesPerRow: 0,
              space: srgb,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
          ) else {
        fail("Failed to create \(pixels)x\(pixels) sRGB CGContext")
    }
    ctx.interpolationQuality = .high
    ctx.draw(source, in: CGRect(x: 0, y: 0, width: pixels, height: pixels))
    guard let scaled = ctx.makeImage() else {
        fail("Failed to extract \(pixels)x\(pixels) CGImage")
    }
    let rep = NSBitmapImageRep(cgImage: scaled)
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        fail("Failed to encode \(pixels)x\(pixels) PNG")
    }
    do {
        try pngData.write(to: url, options: [.atomic])
    } catch {
        fail("Failed to write \(url.path): \(error)")
    }
}

let (appBundlePath, iconName, outputPath) = parseArgs()
let appBundleURL = URL(fileURLWithPath: appBundlePath, isDirectory: true)
let outputURL = URL(fileURLWithPath: outputPath)

let (highRes, fullBleed) = loadCroppedHighResIcon(appBundleURL: appBundleURL, iconName: iconName)

let fm = FileManager.default
let tempRoot = fm.temporaryDirectory
    .appendingPathComponent("recognizeme-prefpane-icns-\(UUID().uuidString)", isDirectory: true)
let iconsetURL = tempRoot.appendingPathComponent("RecognizeMePrefPane.iconset", isDirectory: true)
let stagedIcnsURL = tempRoot.appendingPathComponent("RecognizeMePrefPane.icns")

do {
    try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    try fm.createDirectory(at: iconsetURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
} catch {
    fail("Failed to create temp iconset directory: \(error)")
}
defer { try? fm.removeItem(at: tempRoot) }

// Exact size matrix matching `RecognizeMeSettings/Resources/RecognizeMePrefPane.icns`.
let sizes: [(filename: String, pixels: Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
]

for entry in sizes {
    writeScaledPNG(
        fullBleed,
        pixels: entry.pixels,
        to: iconsetURL.appendingPathComponent(entry.filename)
    )
}

let proc = Process()
proc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
proc.arguments = ["-c", "icns", iconsetURL.path, "-o", stagedIcnsURL.path]
do {
    try proc.run()
    proc.waitUntilExit()
} catch {
    fail("Failed to launch iconutil: \(error)")
}
guard proc.terminationStatus == 0, fm.fileExists(atPath: stagedIcnsURL.path) else {
    fail("iconutil exited with status \(proc.terminationStatus)")
}

do {
    try fm.createDirectory(at: outputURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    let icnsData = try Data(contentsOf: stagedIcnsURL)
    try icnsData.write(to: outputURL, options: [.atomic])
} catch {
    fail("Failed to write output icns to \(outputURL.path): \(error)")
}
print("PREFPANE_ICNS_OK path=\(outputURL.path) source=\(highRes.width)x\(highRes.height) cropped=\(fullBleed.width)x\(fullBleed.height)")
