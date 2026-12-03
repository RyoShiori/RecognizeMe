// SPDX-License-Identifier: GPL-3.0-only
//
//  generate_installer_backgrounds.swift
//  RecognizeMe Packaging
//
//  Renders crisp 1x (220x440) and 2x (440x880) Light & Dark macOS Installer sidebar
//  watermark images reusing `CircularFaceIconRenderer` (`FaceGlyphPaths` + `UniformCubicBSpline`).
//  Combined into multi-representation Retina TIFFs via `tiffutil -cathidpicheck`.
//

import AppKit
import CoreGraphics
import Foundation

private func drawCircularFace(
    in ctx: CGContext,
    rect: CGRect,
    tint: CGColor,
    strokeBoost: CGFloat = 1.0
) {
    let diameter = Double(min(rect.width, rect.height))
    let refDiam = FaceGlyphGeometry.innerRingCenterlineDiameter + FaceGlyphGeometry.innerRingStrokeWidth
    let s = diameter / refDiam
    let center = CGPoint(x: Double(rect.midX), y: Double(rect.midY))

    ctx.saveGState()
    ctx.translateBy(x: 0, y: rect.minY + rect.maxY)
    ctx.scaleBy(x: 1, y: -1)

    let innerCenter = CGPoint(
        x: center.x + FaceGlyphGeometry.innerRingOffset.x * s,
        y: center.y - FaceGlyphGeometry.innerRingOffset.y * s
    )
    let ringPath = UniformCubicBSpline.closedRingPath(
        center: innerCenter,
        diameter: FaceGlyphGeometry.innerRingCenterlineDiameter * s,
        stateScale: UniformCubicBSpline.restingStateScale
    )
    ctx.addPath(ringPath.cgPath)
    ctx.setStrokeColor(tint)
    ctx.setLineWidth(CGFloat(FaceGlyphGeometry.innerRingStrokeWidth * s) * strokeBoost)
    ctx.setLineCap(.round)
    ctx.setLineJoin(.round)
    ctx.strokePath()

    let features = [
        FaceGlyphGeometry.leftEyePath(faceCenter: center, scale: s),
        FaceGlyphGeometry.rightEyePath(faceCenter: center, scale: s),
        FaceGlyphGeometry.nosePath(faceCenter: center, scale: s),
        FaceGlyphGeometry.mouthPath(faceCenter: center, scale: s),
    ]
    ctx.setFillColor(tint)
    for f in features {
        ctx.addPath(f.cgPath)
        ctx.fillPath()
    }
    ctx.restoreGState()
}

struct WatermarkTheme {
    let name: String
    let strokeAndFillColor: CGColor
    let haloColor: CGColor
}

func renderWatermarkPNG(
    to url: URL,
    pointSize: CGSize,
    scale: CGFloat,
    theme: WatermarkTheme
) throws {
    let pixelW = Int(pointSize.width * scale)
    let pixelH = Int(pointSize.height * scale)
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    guard let ctx = CGContext(
        data: nil,
        width: pixelW,
        height: pixelH,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw NSError(domain: "GenerateWatermark", code: 1, userInfo: [NSLocalizedDescriptionKey: "CGContext creation failed"])
    }

    ctx.scaleBy(x: scale, y: scale)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    ctx.interpolationQuality = .high
    ctx.clear(CGRect(origin: .zero, size: pointSize))

    // Positioned gracefully in the lower-left Installer sidebar zone so it never crowds
    // the step list on the upper left while echoing Apple's native macOS Installer aesthetic.
    let glyphDiameter: CGFloat = 152.0
    let glyphOrigin = CGPoint(
        x: (pointSize.width - glyphDiameter) * 0.5 - 10.0,
        y: 34.0
    )
    let glyphRect = CGRect(origin: glyphOrigin, size: CGSize(width: glyphDiameter, height: glyphDiameter))

    // Subtle radial halo behind the circular face glyph for gentle depth.
    let center = CGPoint(x: glyphRect.midX, y: glyphRect.midY)
    if let gradient = CGGradient(
        colorsSpace: colorSpace,
        colors: [theme.haloColor, CGColor(colorSpace: colorSpace, components: [0, 0, 0, 0])!] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawRadialGradient(
            gradient,
            startCenter: center,
            startRadius: 0.0,
            endCenter: center,
            endRadius: glyphDiameter * 0.72,
            options: [.drawsBeforeStartLocation]
        )
    }

    drawCircularFace(
        in: ctx,
        rect: glyphRect,
        tint: theme.strokeAndFillColor,
        strokeBoost: 0.92
    )

    guard let cgImage = ctx.makeImage() else {
        throw NSError(domain: "GenerateWatermark", code: 2, userInfo: [NSLocalizedDescriptionKey: "makeImage failed"])
    }
    let rep = NSBitmapImageRep(cgImage: cgImage)
    rep.size = pointSize
    guard let pngData = rep.representation(using: .png, properties: [:]) else {
        throw NSError(domain: "GenerateWatermark", code: 3, userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed"])
    }
    try pngData.write(to: url, options: [.atomic])
}

@main
struct WatermarkGeneratorMain {
    static func main() throws {
        let defaultOutDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent().path
        let outDirPath = CommandLine.arguments.count > 1
            ? CommandLine.arguments[1]
            : defaultOutDir
        let outDir = URL(fileURLWithPath: outDirPath, isDirectory: true)
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
        let themes: [WatermarkTheme] = [
            WatermarkTheme(
                name: "background-light",
                strokeAndFillColor: CGColor(colorSpace: sRGB, components: [0.10, 0.14, 0.22, 0.13])!,
                haloColor: CGColor(colorSpace: sRGB, components: [0.05, 0.45, 0.96, 0.06])!
            ),
            WatermarkTheme(
                name: "background-dark",
                strokeAndFillColor: CGColor(colorSpace: sRGB, components: [0.92, 0.95, 1.00, 0.16])!,
                haloColor: CGColor(colorSpace: sRGB, components: [0.22, 0.62, 1.00, 0.08])!
            ),
        ]

        let canvasSize = CGSize(width: 220.0, height: 440.0)
        for theme in themes {
            let url1x = outDir.appendingPathComponent("\(theme.name)@1x.png")
            let url2x = outDir.appendingPathComponent("\(theme.name)@2x.png")
            try renderWatermarkPNG(to: url1x, pointSize: canvasSize, scale: 1.0, theme: theme)
            try renderWatermarkPNG(to: url2x, pointSize: canvasSize, scale: 2.0, theme: theme)
            print("Generated \(url1x.lastPathComponent) & \(url2x.lastPathComponent)")
        }
    }
}
