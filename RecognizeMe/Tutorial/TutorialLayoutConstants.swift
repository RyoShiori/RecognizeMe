// SPDX-License-Identifier: GPL-3.0-only
//
//  TutorialLayoutConstants.swift
//  RecognizeMe
//
//  Layout and animation constants shared by `.welcome` and `.howToSetUp` tutorial states.
//

import CoreGraphics
import SwiftUI

enum TutorialPage: String, CaseIterable, Hashable, Sendable {
    case welcome
    case howToSetUp
}

enum TutorialLayoutWidth: Sendable {
    case standard
    case formSheet

    var horizontalPadding: CGFloat {
        switch self {
        case .standard: return TutorialLayoutConstants.standardHorizontalPadding
        case .formSheet: return TutorialLayoutConstants.formSheetHorizontalPadding
        }
    }

    var textMaxWidth: CGFloat? {
        switch self {
        case .standard: return nil
        case .formSheet: return TutorialLayoutConstants.formSheetTextMaxWidth
        }
    }

    var buttonMaxWidth: CGFloat? {
        switch self {
        case .standard: return nil
        case .formSheet: return TutorialLayoutConstants.formSheetButtonMaxWidth
        }
    }
}

enum TutorialLayoutConstants {

    // MARK: - Icon / Animation Container

    static let iconContainerHeight: CGFloat = 131.25
    static let iconPaddingTop: CGFloat = 16.0
    static let iconPaddingBottom: CGFloat = 16.0

    // MARK: - CAML Animation Driver

    static let animationResourceName = "faceAnimation_03"
    static let animationResourceExtension = "ca"
    static let animationStartStateName = "Start"
    static let animationTerminalStateName = "Finish"
    static let animationTransitionSpeed: Float = 1.0
    static let animationDwellDuration: Duration = .seconds(1)

    // MARK: - Content

    static let titleMessageSpacing: CGFloat = 0.0
    static let standardHorizontalPadding: CGFloat = 48.0
    static let formSheetHorizontalPadding: CGFloat = 88.0
    static let formSheetTextMaxWidth: CGFloat = 360.0
    static let formSheetButtonMaxWidth: CGFloat = 400.0

    // MARK: - Buttons

    static let buttonsTopPadding: CGFloat = 24.0
    static let buttonsVerticalSpacing: CGFloat = 16.0
    static let splitLayoutBottomPadding: CGFloat = 24.0
    static let buttonMinHeight: CGFloat = 40.0
    static let maxDynamicTypeSize: DynamicTypeSize = .accessibility1

    // MARK: - Typography

    static let titleFontSize: CGFloat = 20.0
    static let messageFontSize: CGFloat = 20.0
    static let buttonFontSize: CGFloat = 17.0

    // MARK: - Page Transition

    static let transitionSpringResponse: Double = 0.5
    static let transitionSpringDamping: Double = 1.0
    static let transitionSpringBlend: Double = 0.0

    static var pageTransitionAnimation: Animation {
        .spring(
            response: transitionSpringResponse,
            dampingFraction: transitionSpringDamping,
            blendDuration: transitionSpringBlend
        )
    }

    // MARK: - macOS Setup Window Sizing

    static let macWindowWidth: CGFloat = 416.0
    static let macWindowHeight: CGFloat = 560.0
}
