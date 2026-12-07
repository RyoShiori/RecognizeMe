// SPDX-License-Identifier: GPL-3.0-only
//
//  FullWidthPillButton.swift
//  RecognizeMe
//
//  Full-width capsule button supporting prominent and secondary glass styles.
//

import SwiftUI

struct FullWidthPillButton: View {
    let title: String
    let isProminent: Bool
    var prominentColor: Color? = nil
    let action: () -> Void

    var body: some View {
        if #available(macOS 26.0, *) {
            if isProminent {
                Button(action: action) {
                    labelView
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.capsule)
                .tint(prominentColor ?? .accentColor)
            } else {
                Button(action: action) {
                    labelView
                }
                .buttonStyle(.glass)
                .buttonBorderShape(.capsule)
            }
        } else {
            Button(action: action) {
                labelView
            }
            .buttonStyle(
                LegacyFullWidthPillButtonStyle(
                    isProminent: isProminent,
                    prominentColor: prominentColor ?? .accentColor
                )
            )
        }
    }

    private var labelView: some View {
        Text(title)
            .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
            .font(.system(size: TutorialLayoutConstants.buttonFontSize))
            .fontWeight(.bold)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity)
            .frame(minHeight: TutorialLayoutConstants.buttonMinHeight)
    }
}

private struct LegacyFullWidthPillButtonStyle: ButtonStyle {
    let isProminent: Bool
    let prominentColor: Color
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let isPressed = configuration.isPressed
        configuration.label
            .padding(.horizontal, 16)
            .foregroundStyle(isProminent ? Color.white : Color(nsColor: .labelColor))
            .background(backgroundShape(isPressed: isPressed))
            .overlay(borderOverlay)
            .contentShape(Capsule())
            .opacity(isEnabled ? 1.0 : 0.45)
            .animation(.easeOut(duration: 0.12), value: isPressed)
    }

    @ViewBuilder
    private func backgroundShape(isPressed: Bool) -> some View {
        if isProminent {
            Capsule()
                .fill(prominentColor)
                .overlay(
                    Capsule()
                        .fill(Color.black.opacity(isPressed ? 0.15 : 0.0))
                )
        } else {
            let baseOpacity: Double = colorScheme == .dark ? 0.14 : 0.07
            let pressedOpacity: Double = colorScheme == .dark ? 0.22 : 0.13
            Capsule()
                .fill(Color.primary.opacity(isPressed ? pressedOpacity : baseOpacity))
        }
    }

    @ViewBuilder
    private var borderOverlay: some View {
        if !isProminent {
            Capsule()
                .strokeBorder(
                    Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.12),
                    lineWidth: 0.75
                )
        }
    }
}
