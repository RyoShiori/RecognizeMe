// SPDX-License-Identifier: GPL-3.0-only
//
//  FaceImagePreprocessor.swift
//  RecognizeMe
//
//  Probe-side image conditioning shared by enrollment and lock-screen authentication through
//  `FaceAligner` (both paths must apply the exact same preprocessing so template and probe
//  embeddings stay comparable):
//
//    1. Face zoom (`FaceZoomPlanner`): when the face occupies only a small part of the camera
//       frame (user sitting far from the display), the region the ArcFace warp actually samples
//       is inverse-mapped from the 112 px template, cropped, and Lanczos-resampled up to a fixed
//       working resolution (interocular distance = half of the embedding input side). The 5-point
//       landmarks are re-mapped into the enlarged crop, so the similarity transform still solves
//       the identical alignment problem - just from real detail instead of a handful of pixels.
//
//    2. Adaptive luminance normalization (`FaceLuminanceNormalizer`): the aligned grayscale crop
//       is measured and gamma-corrected toward a well-exposed mean (128-132 / 255) so a dim room,
//       a bright window behind the user, or an overexposed face still produces a usable snapshot
//       for the embedding model. Both adjustments are no-ops inside a dead band, which keeps the
//       pipeline bit-identical for already well-framed, well-exposed faces.
//
//  The anti-spoofing crop is intentionally NOT touched: it has a frozen deployment contract
//  (`AntiSpoofCropSpec`) and must stay bit-exact with the model's training preprocessing.
//

import CoreGraphics
import Foundation

// MARK: - Configuration

nonisolated struct FacePreprocessConfiguration: Sendable, Equatable {
    /// Working resolution of the face region before the ArcFace warp, expressed as the interocular
    /// distance relative to the embedding input side length (`0.5` -> 56 px at a 112 px input, i.e.
    /// ~1.6x the 35.2 px interocular of the standard 112 px ArcFace template).
    var targetInterocularRatio: Double = 0.5

    /// Upper bound for the soft zoom so very distant faces are not magnified beyond useful detail.
    var maxZoomFactor: Double = 3.0

    /// Zooms below this factor are skipped, keeping already well-framed faces on the fast path
    /// (and their embeddings identical to the previous pipeline).
    var minZoomFactor: Double = 1.25

    /// Extra context kept around the inverse-mapped alignment region (fraction of its longest side).
    var cropMarginRatio: Double = 0.12

    /// Mean 8-bit luminance targeted by the photometric normalizer.
    var targetMeanLuminance: Double = 132.0

    /// No-op dead band in 8-bit luminance units (keeps normally lit faces untouched, so their
    /// embeddings stay identical to the previous pipeline).
    var luminanceDeadband: Double = 18.0

    /// Gamma bounds: `< 1` lifts dark faces, `> 1` tames backlit / overexposed faces.
    var minGammaPower: Double = 0.45
    var maxGammaPower: Double = 2.2

    /// Residual linear gain applied after a clamped gamma (heavily overexposed or near-black frames)
    /// so the target mean is still reached without an extreme tone curve.
    var minToneGain: Double = 0.45
    var maxToneGain: Double = 1.8

    /// Lower bound on the raw face luminance that the tone curve may condition. Below this the
    /// frame carries almost no face detail, and lifting it would only amplify noise.
    var minConditionableMeanLuminance: Double = 8.0

    static let `default` = FacePreprocessConfiguration()
}

// MARK: - 1. Distance Compensation (Face Zoom)

/// Geometry of the enlarged face crop: the top-left source rect to extract, the uniform scale to
/// resample it by, and the 5-point landmarks re-projected into the resampled crop's pixel space.
nonisolated struct FaceZoomPlan: Sendable {
    let cropRectTopLeft: CGRect
    let scale: Double
    let fivePoints: FivePointFaceLandmarks

    var zoomFactor: Double { scale }
}

nonisolated enum FaceZoomPlanner {
    /// Plans a Lanczos re-render of exactly the source region the similarity warp samples, so the
    /// aligned 112 px crop is built from the face's full native resolution instead of being
    /// interpolated from a few pixels. Returns `nil` when the input already resolves the face.
    static func plan(
        imageWidth: Int,
        imageHeight: Int,
        fivePoints: FivePointFaceLandmarks,
        targetSideLength: Int,
        configuration: FacePreprocessConfiguration = .default
    ) -> FaceZoomPlan? {
        guard imageWidth > 16, imageHeight > 16, targetSideLength > 0 else { return nil }
        let width = Double(imageWidth)
        let height = Double(imageHeight)

        // Interocular distance is a pose-stable proxy for the face's on-sensor size.
        let interocular = hypot(
            Double(fivePoints.rightEye.x - fivePoints.leftEye.x),
            Double(fivePoints.rightEye.y - fivePoints.leftEye.y)
        )
        guard interocular.isFinite, interocular >= 0.5 else { return nil }

        let desiredInterocular = Double(targetSideLength) * configuration.targetInterocularRatio
        let zoom = min(max(desiredInterocular / interocular, 1.0), configuration.maxZoomFactor)
        guard zoom >= configuration.minZoomFactor else { return nil }

        // Inverse-map the destination template square back into source pixels so the crop covers
        // every pixel the warp reads (including rotated / rolled faces).
        guard let transform = FaceAligner.alignmentTransform(
            sourcePointsTopLeft: fivePoints.asArray,
            imageHeight: imageHeight,
            targetSideLength: targetSideLength
        ) else { return nil }
        let inverse = transform.inverted()
        let side = Double(targetSideLength)
        let sourceCorners = [
            CGPoint(x: 0, y: 0),
            CGPoint(x: side, y: 0),
            CGPoint(x: 0, y: side),
            CGPoint(x: side, y: side),
        ].map { $0.applying(inverse) }

        // CoreImage bottom-left coordinates -> top-left pixel coordinates.
        let xs = sourceCorners.map { Double($0.x) }
        let ys = sourceCorners.map { height - Double($0.y) }
        guard let rawMinX = xs.min(), let rawMaxX = xs.max(),
              let rawMinY = ys.min(), let rawMaxY = ys.max() else {
            return nil
        }

        let margin = configuration.cropMarginRatio * max(rawMaxX - rawMinX, rawMaxY - rawMinY)
        let minX = max(0.0, floor(rawMinX - margin))
        let minY = max(0.0, floor(rawMinY - margin))
        let maxX = min(width, ceil(rawMaxX + margin))
        let maxY = min(height, ceil(rawMaxY + margin))
        guard maxX - minX >= 16, maxY - minY >= 16 else { return nil }

        // Nothing to gain when the warp already reads essentially the whole frame.
        if (maxX - minX) > width * 0.98 && (maxY - minY) > height * 0.98 { return nil }

        func map(_ point: CGPoint) -> CGPoint {
            CGPoint(
                x: (Double(point.x) - minX) * zoom,
                y: (Double(point.y) - minY) * zoom
            )
        }

        let mapped = FivePointFaceLandmarks(
            leftEye: map(fivePoints.leftEye),
            rightEye: map(fivePoints.rightEye),
            noseTip: map(fivePoints.noseTip),
            leftMouth: map(fivePoints.leftMouth),
            rightMouth: map(fivePoints.rightMouth)
        )

        return FaceZoomPlan(
            cropRectTopLeft: CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY),
            scale: zoom,
            fivePoints: mapped
        )
    }
}

// MARK: - 2. Adaptive Luminance Normalization

/// Single tone curve (`out = 255 * (in/255)^gamma * gain`) shared by:
///   - the grayscale crop normalizer that feeds the face model, and
///   - the enrollment preview conditioning that lets Vision judge quality on the image the model
///     will actually receive (dim rooms are no longer rejected before this step can run).
nonisolated struct FaceToneCurve: Sendable, Equatable {
    let gamma: Double
    let gain: Double

    static let identity = FaceToneCurve(gamma: 1.0, gain: 1.0)

    var isIdentity: Bool {
        abs(gamma - 1.0) <= 0.02 && abs(gain - 1.0) <= 0.02
    }

    /// Maps one 8-bit luminance value through the curve.
    func map(_ luminance: Double) -> Double {
        let normalized = min(1.0, max(0.0, luminance / 255.0))
        return min(255.0, max(0.0, pow(normalized, gamma) * gain * 255.0))
    }
}

nonisolated enum FaceLuminanceNormalizer {
    struct Result: Sendable {
        let crop: GrayscaleFaceCrop
        let appliedGamma: Double
        let appliedGain: Double
        let measuredMeanLuminance: Double

        var didAdjust: Bool { appliedGamma != 1.0 || appliedGain != 1.0 }
    }

    /// Gamma-corrects the aligned 8-bit grayscale crop toward `targetMeanLuminance`.
    /// Working directly on the pixels the embedding model consumes keeps the mapping exact
    /// (no color-space ambiguity) and costs a single 256-entry LUT pass.
    static func normalize(
        _ crop: GrayscaleFaceCrop,
        configuration: FacePreprocessConfiguration = .default
    ) -> Result {
        let pixels = crop.pixels
        guard pixels.count == crop.sideLength * crop.sideLength,
              !pixels.isEmpty else {
            return Result(crop: crop, appliedGamma: 1.0, appliedGain: 1.0, measuredMeanLuminance: 0)
        }

        var sum = 0
        for value in pixels {
            sum += Int(value)
        }
        let mean = Double(sum) / Double(pixels.count)
        guard mean.isFinite, mean > 1.0, mean < 254.0 else {
            return Result(crop: crop, appliedGamma: 1.0, appliedGain: 1.0, measuredMeanLuminance: mean)
        }

        let curve = toneCurve(forMeanLuminance: mean, configuration: configuration)
        guard !curve.isIdentity else {
            return Result(crop: crop, appliedGamma: 1.0, appliedGain: 1.0, measuredMeanLuminance: mean)
        }

        // Uniform tone curve: lifts shadow detail on dark frames, pulls highlights down on
        // backlit/overexposed frames, and preserves the face's relative structure either way.
        var lookup = [UInt8](repeating: 0, count: 256)
        for index in 0..<256 {
            lookup[index] = UInt8(curve.map(Double(index)).rounded())
        }

        var adjusted = pixels
        for index in 0..<adjusted.count {
            adjusted[index] = lookup[Int(adjusted[index])]
        }

        return Result(
            crop: GrayscaleFaceCrop(
                sideLength: crop.sideLength,
                pixels: adjusted,
                usedFivePointAlignment: crop.usedFivePointAlignment
            ),
            appliedGamma: curve.gamma,
            appliedGain: curve.gain,
            measuredMeanLuminance: mean
        )
    }

    /// Tone curve that brings `mean` toward `targetMeanLuminance` (identity inside the dead band
    /// and for degenerate inputs). Shared with the enrollment quality conditioning.
    static func toneCurve(
        forMeanLuminance mean: Double,
        configuration: FacePreprocessConfiguration = .default
    ) -> FaceToneCurve {
        guard mean.isFinite, mean > 1.0, mean < 254.0 else { return .identity }

        let target = configuration.targetMeanLuminance
        guard abs(mean - target) > configuration.luminanceDeadband else { return .identity }

        let normalizedMean = mean / 255.0
        let normalizedTarget = target / 255.0
        guard normalizedMean > 0, normalizedTarget > 0 else { return .identity }

        let rawGamma = log(normalizedTarget) / log(normalizedMean)
        guard rawGamma.isFinite else { return .identity }
        let gamma = min(max(rawGamma, configuration.minGammaPower), configuration.maxGammaPower)

        // When the gamma cap prevents reaching the target (near-black frame or a heavily
        // overexposed face), apply a residual linear gain so the snapshot still lands on target.
        var gain = 1.0
        if abs(gamma - rawGamma) > 1e-6 {
            let predicted = pow(normalizedMean, gamma) * 255.0
            if predicted > 1.0 {
                gain = min(max(target / predicted, configuration.minToneGain), configuration.maxToneGain)
            }
        }

        let curve = FaceToneCurve(gamma: gamma, gain: gain)
        return curve.isIdentity ? .identity : curve
    }
}
