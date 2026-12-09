// SPDX-License-Identifier: GPL-3.0-only
//
//  SharedTypes.swift
//  FacePreprocessPreview
//
//  Mirrors the project's `FivePointFaceLandmarks` value type (defined in
//  `RecognizeMe/Capture/Engine/FaceCaptureTypes.swift`). The preview app links only the pipeline
//  files, and the capture engine file cannot be compiled standalone because it pulls in the whole
//  enrollment UI stack. Keep this struct in sync with the project definition (same five points,
//  same top-left pixel convention).
//

import CoreGraphics

nonisolated struct FivePointFaceLandmarks: Equatable, Sendable {
    let leftEye: CGPoint
    let rightEye: CGPoint
    let noseTip: CGPoint
    let leftMouth: CGPoint
    let rightMouth: CGPoint

    var asArray: [CGPoint] {
        [leftEye, rightEye, noseTip, leftMouth, rightMouth]
    }
}
