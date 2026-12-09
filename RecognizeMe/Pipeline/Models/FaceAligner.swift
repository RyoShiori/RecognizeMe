// SPDX-License-Identifier: GPL-3.0-only
//
//  FaceAligner.swift
//  RecognizeMe
//
//  Vision 5-point landmark similarity aligner producing single-channel uint8 grayscale square
//  `GrayscaleFaceCrop`s (`[1, 1, side, side]`) for FacePrint models:
//    - Primary path: extracts 5 canonical facial landmarks (left eye, right eye, nose tip,
//      left mouth corner, right mouth corner) via `VNDetectFaceLandmarksRequest` rev 3 and
//      solves the exact 4-DOF Umeyama similarity transform (scale + rotation + translation)
//      mapping them onto the standard ArcFace 112x112 reference template (proportionally
//      scaled for any target `sideLength`).
//    - Fallback path: when an extreme profile lacks reliable eye/mouth landmarks, performs
//      a centered square crop around the face bounding box.
//

import CoreGraphics
import CoreImage
import Foundation
import Synchronization
import Vision

/// Outcome of Stage-1/Stage-2 primary face detection in `FaceAligner`.
nonisolated enum PrimaryFaceDetectionOutcome: @unchecked Sendable {
    case noFace
    case faceTooFar(spanRatio: Double, faceWidthPx: Int, faceHeightPx: Int, detectedFaceCount: Int)
    case detected(observation: VNFaceObservation, captureQuality: Double?, detectedFaceCount: Int)
}

nonisolated final class FaceAligner: @unchecked Sendable {
    private struct VisionRequests: @unchecked Sendable {
        let rectRequest: VNDetectFaceRectanglesRequest = {
            let req = VNDetectFaceRectanglesRequest()
            req.revision = VNDetectFaceRectanglesRequestRevision3
            return req
        }()
        let landmarksRequest: VNDetectFaceLandmarksRequest = {
            let req = VNDetectFaceLandmarksRequest()
            req.revision = VNDetectFaceLandmarksRequestRevision3
            return req
        }()
        let qualityRequest = VNDetectFaceCaptureQualityRequest()
    }

    private struct ObservationBox: @unchecked Sendable {
        let observation: VNFaceObservation?
        let quality: Double?
        let faceCount: Int
    }

    /// Standard InsightFace / ArcFace / AdaFace 5-point template in 112x112 top-left pixel coordinates.
    static let arcFaceTemplate112: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963), // left eye (viewer's left)
        CGPoint(x: 73.5318, y: 51.5014), // right eye (viewer's right)
        CGPoint(x: 56.0252, y: 71.7366), // nose tip
        CGPoint(x: 41.5493, y: 92.3655), // left mouth corner
        CGPoint(x: 70.7299, y: 92.2041), // right mouth corner
    ]

    private static let grayColorSpace: CGColorSpace = CGColorSpaceCreateDeviceGray()

    private let ciContext: CIContext
    private let visionRequests = Mutex<VisionRequests>(VisionRequests())

    init() {
        self.ciContext = CIContext(options: [
            .useSoftwareRenderer: false,
            .cacheIntermediates: false,
        ])
    }

    /// Detects landmarks on `image` (if not supplied) and returns an aligned grayscale square crop.
    func alignAndExtractGrayscale(
        from image: CGImage,
        targetSideLength: Int = 112,
        precomputedObservation: VNFaceObservation? = nil,
        precomputedFivePoints: FivePointFaceLandmarks? = nil
    ) -> GrayscaleFaceCrop? {
        let observation: VNFaceObservation?
        if let precomputed = precomputedObservation, precomputed.landmarks != nil {
            observation = precomputed
        } else if precomputedFivePoints != nil {
            observation = precomputedObservation
        } else {
            observation = detectPrimaryFaceWithLandmarks(in: image)
        }

        let fivePts: FivePointFaceLandmarks?
        if let precomputedFivePoints {
            fivePts = precomputedFivePoints
        } else if let obs = observation {
            fivePts = Self.extractFivePoints(from: obs, imageWidth: image.width, imageHeight: image.height)
        } else {
            fivePts = nil
        }

        if let fivePts,
           let aligned = renderSimilarityAlignedGrayscale(
               image: image,
               sourcePointsTopLeft: fivePts.asArray,
               targetSideLength: targetSideLength
           ) {
            return aligned
        }

        // Graceful fallback: centered square crop (using face box if available, else full image).
        return renderCenteredSquareGrayscale(
            image: image,
            faceBoundingBoxBottomLeft: observation?.boundingBox,
            targetSideLength: targetSideLength
        )
    }

    /// Two-stage primary face landmark detection: locates the largest face rectangle first so
    /// 76-point landmarks run strictly on the primary subject instead of small background faces.
    func detectPrimaryFaceWithLandmarks(in image: CGImage) -> VNFaceObservation? {
        visionRequests.withLock { reqs -> ObservationBox in
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            do {
                try handler.perform([reqs.rectRequest])
            } catch {
                return ObservationBox(observation: nil, quality: nil, faceCount: 0)
            }
            guard let faces = reqs.rectRequest.results,
                  let primaryRect = faces.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }) else {
                return ObservationBox(observation: nil, quality: nil, faceCount: 0)
            }
            reqs.landmarksRequest.inputFaceObservations = [primaryRect]
            do {
                try handler.perform([reqs.landmarksRequest])
            } catch {
                return ObservationBox(observation: primaryRect, quality: nil, faceCount: faces.count)
            }
            return ObservationBox(
                observation: reqs.landmarksRequest.results?.first ?? primaryRect,
                quality: nil,
                faceCount: faces.count
            )
        }.observation
    }

    /// Two-stage primary face detection + batched `[landmarks, captureQuality]` in a SINGLE shared
    /// `VNImageRequestHandler` so Vision reuses the image pyramid and runs landmarks/quality strictly
    /// on the single largest face.
    func detectPrimaryFaceWithLandmarksAndQuality(
        in image: CGImage
    ) -> (observation: VNFaceObservation, captureQuality: Double?)? {
        guard let result = detectPrimaryFaceWithLandmarksQualityAndCount(in: image) else {
            return nil
        }
        return (result.observation, result.captureQuality)
    }

    /// Two-stage primary face detection + batched `[landmarks, captureQuality]` plus total detected
    /// face count in a SINGLE shared `VNImageRequestHandler` so single-person evolution gates can
    /// invalidate the active update window immediately when a second person appears in frame.
    func detectPrimaryFaceWithLandmarksQualityAndCount(
        in image: CGImage
    ) -> (observation: VNFaceObservation, captureQuality: Double?, detectedFaceCount: Int)? {
        switch detectPrimaryFaceWithLandmarksQualityAndCount(
            in: image,
            minFaceSpanRatio: 0.0,
            minDetectionConfidence: 0.0,
            minFacePixelDimension: 0.0
        ) {
        case .detected(let observation, let captureQuality, let detectedFaceCount):
            return (observation, captureQuality, detectedFaceCount)
        case .noFace, .faceTooFar:
            return nil
        }
    }

    /// Two-stage primary face detection with Stage-1 proximity & confidence early exit:
    /// runs `VNDetectFaceRectanglesRequest` first and immediately returns `.faceTooFar` without
    /// invoking Stage-2 76-point landmarks or capture quality when the largest face is below
    /// `minFaceSpanRatio` or `minFacePixelDimension`.
    func detectPrimaryFaceWithLandmarksQualityAndCount(
        in image: CGImage,
        minFaceSpanRatio: Double,
        minDetectionConfidence: Double = 0.0,
        minFacePixelDimension: CGFloat = 0.0
    ) -> PrimaryFaceDetectionOutcome {
        visionRequests.withLock { reqs -> PrimaryFaceDetectionOutcome in
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            do {
                try handler.perform([reqs.rectRequest])
            } catch {
                return .noFace
            }
            guard let rawFaces = reqs.rectRequest.results, !rawFaces.isEmpty else {
                return .noFace
            }
            let validFaces: [VNFaceObservation]
            if minDetectionConfidence.isFinite && minDetectionConfidence > 0.0 {
                validFaces = rawFaces.filter { Double($0.confidence) >= minDetectionConfidence }
            } else {
                validFaces = rawFaces
            }
            guard let primaryRect = validFaces.max(by: {
                ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height)
            }) else {
                return .noFace
            }

            let faceCount = validFaces.count
            guard let metrics = FaceProximityGeometry.measure(
                visionBoundingBox: primaryRect.boundingBox,
                imageWidth: image.width,
                imageHeight: image.height
            ) else {
                return .noFace
            }
            if !FaceProximityGeometry.passesGate(
                metrics,
                minFaceSpanRatio: minFaceSpanRatio,
                minPixelDimension: Double(minFacePixelDimension)
            ) {
                return .faceTooFar(
                    spanRatio: metrics.spanRatio,
                    faceWidthPx: metrics.roundedWidthPx,
                    faceHeightPx: metrics.roundedHeightPx,
                    detectedFaceCount: faceCount
                )
            }

            reqs.landmarksRequest.inputFaceObservations = [primaryRect]
            reqs.qualityRequest.inputFaceObservations = [primaryRect]
            _ = try? handler.perform([reqs.landmarksRequest, reqs.qualityRequest])

            let observation = reqs.landmarksRequest.results?.first ?? primaryRect
            let quality: Double?
            if let q = reqs.qualityRequest.results?.first?.faceCaptureQuality {
                quality = Double(q)
            } else if let existing = observation.faceCaptureQuality {
                quality = Double(existing)
            } else {
                quality = nil
            }
            return .detected(observation: observation, captureQuality: quality, detectedFaceCount: faceCount)
        }
    }

    /// Evaluates capture quality for a precomputed `VNFaceObservation` using the persistent Vision request.
    func evaluateCaptureQuality(for observation: VNFaceObservation, in image: CGImage) -> Double? {
        if let existing = observation.faceCaptureQuality {
            return Double(existing)
        }
        return visionRequests.withLock { reqs in
            reqs.qualityRequest.inputFaceObservations = [observation]
            let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
            guard (try? handler.perform([reqs.qualityRequest])) != nil,
                  let q = reqs.qualityRequest.results?.first?.faceCaptureQuality else {
                return nil
            }
            return Double(q)
        }
    }

    /// Extracts canonical 5 landmarks in **top-left-origin pixel coordinates** from a `VNFaceObservation`.
    static func extractFivePoints(
        from face: VNFaceObservation,
        imageWidth: Int,
        imageHeight: Int
    ) -> FivePointFaceLandmarks? {
        guard let lm = face.landmarks, imageWidth > 0, imageHeight > 0 else { return nil }
        let box = face.boundingBox
        let imgW = Double(imageWidth)
        let imgH = Double(imageHeight)

        func toTopLeftPixel(_ normalizedInBox: CGPoint) -> CGPoint {
            let normX = Double(box.minX) + Double(normalizedInBox.x) * Double(box.width)
            let normYBottom = Double(box.minY) + Double(normalizedInBox.y) * Double(box.height)
            return CGPoint(x: normX * imgW, y: (1.0 - normYBottom) * imgH)
        }

        func centroid(of region: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let region, region.pointCount > 0 else { return nil }
            let pts = region.normalizedPoints
            var sx = 0.0
            var sy = 0.0
            for p in pts {
                sx += Double(p.x)
                sy += Double(p.y)
            }
            let n = Double(pts.count)
            return toTopLeftPixel(CGPoint(x: sx / n, y: sy / n))
        }

        // Prefer pupil centers when available, falling back to eye contour centroids.
        guard let eyeA = centroid(of: lm.leftPupil) ?? centroid(of: lm.leftEye),
              let eyeB = centroid(of: lm.rightPupil) ?? centroid(of: lm.rightEye) else {
            return nil
        }
        // Order strictly as viewer's left eye (smaller x) and viewer's right eye (larger x).
        let leftEye = eyeA.x <= eyeB.x ? eyeA : eyeB
        let rightEye = eyeA.x <= eyeB.x ? eyeB : eyeA

        // Nose tip: prefer lowest / tip point of noseCrest, else centroid of nose region.
        let noseTip: CGPoint
        if let crest = lm.noseCrest, crest.pointCount > 0 {
            let pts = crest.normalizedPoints.map(toTopLeftPixel)
            noseTip = pts.max(by: { $0.y < $1.y }) ?? pts[pts.count - 1]
        } else if let noseCenter = centroid(of: lm.nose) {
            noseTip = noseCenter
        } else {
            return nil
        }

        // Mouth corners: leftmost and rightmost points of outerLips.
        guard let lips = lm.outerLips, lips.pointCount >= 4 else { return nil }
        let lipPts = lips.normalizedPoints.map(toTopLeftPixel)
        guard let leftMouth = lipPts.min(by: { $0.x < $1.x }),
              let rightMouth = lipPts.max(by: { $0.x < $1.x }) else {
            return nil
        }

        // Basic geometric sanity check (eyes separated horizontally, mouth below eyes).
        let interocular = hypot(rightEye.x - leftEye.x, rightEye.y - leftEye.y)
        guard interocular >= 6.0 else { return nil }
        let eyeMidY = (leftEye.y + rightEye.y) * 0.5
        let mouthMidY = (leftMouth.y + rightMouth.y) * 0.5
        guard mouthMidY > eyeMidY else { return nil }

        return FivePointFaceLandmarks(
            leftEye: leftEye,
            rightEye: rightEye,
            noseTip: noseTip,
            leftMouth: leftMouth,
            rightMouth: rightMouth
        )
    }

    /// Solves the exact 2D similarity transform (`x' = a*x - b*y + tx`, `y' = b*x + a*y + ty`)
    /// minimizing `sum ||T(src_i) - dst_i||^2` (closed-form 2D Umeyama Procrustes).
    static func estimateSimilarityTransform(
        source: [CGPoint],
        destination: [CGPoint]
    ) -> CGAffineTransform? {
        guard source.count == destination.count, source.count >= 2 else { return nil }
        let n = Double(source.count)

        var srcMeanX = 0.0, srcMeanY = 0.0
        var dstMeanX = 0.0, dstMeanY = 0.0
        for i in 0..<source.count {
            srcMeanX += Double(source[i].x)
            srcMeanY += Double(source[i].y)
            dstMeanX += Double(destination[i].x)
            dstMeanY += Double(destination[i].y)
        }
        srcMeanX /= n; srcMeanY /= n
        dstMeanX /= n; dstMeanY /= n

        var denom = 0.0
        var numA = 0.0
        var numB = 0.0
        for i in 0..<source.count {
            let sx = Double(source[i].x) - srcMeanX
            let sy = Double(source[i].y) - srcMeanY
            let dx = Double(destination[i].x) - dstMeanX
            let dy = Double(destination[i].y) - dstMeanY
            denom += sx * sx + sy * sy
            numA += sx * dx + sy * dy
            numB += sx * dy - sy * dx
        }
        guard denom > 1e-6 else { return nil }

        let a = numA / denom
        let b = numB / denom
        let tx = dstMeanX - (a * srcMeanX - b * srcMeanY)
        let ty = dstMeanY - (b * srcMeanX + a * srcMeanY)

        // CoreGraphics CGAffineTransform uses row-vector `[x y 1] * [a b; c d; tx ty]`:
        // x' = a*x + c*y + tx, y' = b*x + d*y + ty -> c = -b, d = a.
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty)
    }

    private func renderSimilarityAlignedGrayscale(
        image: CGImage,
        sourcePointsTopLeft: [CGPoint],
        targetSideLength: Int
    ) -> GrayscaleFaceCrop? {
        let scale = Double(targetSideLength) / 112.0
        let dstTopLeft = Self.arcFaceTemplate112.map {
            CGPoint(x: Double($0.x) * scale, y: Double($0.y) * scale)
        }

        // Convert both source and destination points into CoreImage bottom-left coordinates.
        let srcH = Double(image.height)
        let dstH = Double(targetSideLength)
        let srcBottomLeft = sourcePointsTopLeft.map { CGPoint(x: $0.x, y: srcH - Double($0.y)) }
        let dstBottomLeft = dstTopLeft.map { CGPoint(x: $0.x, y: dstH - Double($0.y)) }

        guard let transform = Self.estimateSimilarityTransform(source: srcBottomLeft, destination: dstBottomLeft) else {
            return nil
        }

        let ciImage = CIImage(cgImage: image)
        let clamped = ciImage.clampedToExtent()
        let warped = clamped
            .transformed(by: transform)
            .cropped(to: CGRect(x: 0, y: 0, width: targetSideLength, height: targetSideLength))

        return rasterizeGrayscaleUint8(ciImage: warped, sideLength: targetSideLength, usedAlignment: true)
    }

    private func renderCenteredSquareGrayscale(
        image: CGImage,
        faceBoundingBoxBottomLeft: CGRect?,
        targetSideLength: Int
    ) -> GrayscaleFaceCrop? {
        let imgW = CGFloat(image.width)
        let imgH = CGFloat(image.height)
        let cropRect: CGRect

        if let box = faceBoundingBoxBottomLeft, box.width > 0.05, box.height > 0.05 {
            let cx = box.midX * imgW
            let cy = box.midY * imgH
            let side = max(box.width * imgW, box.height * imgH) * 1.25
            let raw = CGRect(x: cx - side * 0.5, y: cy - side * 0.5, width: side, height: side)
            cropRect = raw.intersection(CGRect(x: 0, y: 0, width: imgW, height: imgH))
        } else {
            let side = min(imgW, imgH)
            cropRect = CGRect(x: (imgW - side) * 0.5, y: (imgH - side) * 0.5, width: side, height: side)
        }

        guard cropRect.width >= 8, cropRect.height >= 8 else { return nil }

        let ciImage = CIImage(cgImage: image)
            .cropped(to: cropRect)
            .transformed(by: CGAffineTransform(translationX: -cropRect.origin.x, y: -cropRect.origin.y))
        let sx = CGFloat(targetSideLength) / cropRect.width
        let sy = CGFloat(targetSideLength) / cropRect.height
        let scaled = ciImage
            .transformed(by: CGAffineTransform(scaleX: sx, y: sy))
            .cropped(to: CGRect(x: 0, y: 0, width: targetSideLength, height: targetSideLength))

        return rasterizeGrayscaleUint8(ciImage: scaled, sideLength: targetSideLength, usedAlignment: false)
    }

    private func rasterizeGrayscaleUint8(
        ciImage: CIImage,
        sideLength: Int,
        usedAlignment: Bool
    ) -> GrayscaleFaceCrop? {
        let rect = CGRect(x: 0, y: 0, width: sideLength, height: sideLength)
        // `CIContext.render(_:toBitmap:...)` writes top-down row-major uint8 grayscale directly
        // into `[UInt8]` in ONE pass, matching `createCGImage` + `CGContext.draw` without extra copies.
        var pixels = [UInt8](repeating: 0, count: sideLength * sideLength)
        let rendered: Bool = pixels.withUnsafeMutableBytes { rawBuf in
            guard let ptr = rawBuf.baseAddress else { return false }
            ciContext.render(
                ciImage,
                toBitmap: ptr,
                rowBytes: sideLength,
                bounds: rect,
                format: .L8,
                colorSpace: Self.grayColorSpace
            )
            return true
        }
        guard rendered else { return nil }
        return GrayscaleFaceCrop(
            sideLength: sideLength,
            pixels: pixels,
            usedFivePointAlignment: usedAlignment
        )
    }
}
