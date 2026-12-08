// SPDX-License-Identifier: GPL-3.0-only
//
//  ExternalCameraConfirmationView.swift
//  RecognizeMe
//
//  Native macOS consent dialog shown before using a physical external camera.
//

import AppKit
import SwiftUI

struct ExternalCameraConfirmationView: View {
    /// Resolved copy bundle used by standalone layout verification outside `.app` bundles.
    struct Copy: Equatable, Sendable {
        let title: String
        let message: String
        let useButtonTitle: String
        let cancelButtonTitle: String
    }

    let identity: CameraDeviceIdentity?
    let language: AppLocaleOverride?
    let onUseCamera: () -> Void
    let onCancel: () -> Void
    var windowWidth: CGFloat = TutorialLayoutConstants.macWindowWidth
    var maxWindowHeight: CGFloat = TutorialLayoutConstants.macWindowHeight
    var onMeasuredContentSize: ((NSSize) -> Void)? = nil
    var copyOverride: Copy? = nil

    @Environment(\.colorScheme) private var colorScheme
    @State private var measuredContentHeight: CGFloat = 0
    @State private var measuredFooterHeight: CGFloat = 54

    private static let horizontalPadding: CGFloat = 28.0
    private static let paragraphSpacing: CGFloat = 10.0

    private var resolvedCopy: Copy {
        copyOverride ?? Copy(
            title: CaptureStrings.externalCameraConfirmationTitle(language: language),
            message: CaptureStrings.externalCameraConfirmationMessage(language: language),
            useButtonTitle: CaptureStrings.externalCameraUseButton(language: language),
            cancelButtonTitle: CaptureStrings.externalCameraCancelButton(language: language)
        )
    }

    /// Visible device-card lines: strictly device name + optional manufacturer (never technical IDs).
    var displayedDeviceLines: [String] {
        guard let identity else { return [] }
        var lines = [identity.localizedName]
        if let manufacturer = identity.manufacturer,
           manufacturer != identity.localizedName {
            lines.append(manufacturer)
        }
        return lines
    }

    private var paragraphs: [String] {
        resolvedCopy.message
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private var maxScrollableHeight: CGFloat {
        max(160, maxWindowHeight - measuredFooterHeight)
    }

    private var preferredScrollHeight: CGFloat? {
        guard measuredContentHeight > 0 else { return nil }
        return min(measuredContentHeight, maxScrollableHeight)
    }

    private var preferredWindowHeight: CGFloat {
        guard measuredContentHeight > 0 else { return 0 }
        return min(maxWindowHeight, measuredContentHeight + measuredFooterHeight)
    }

    var body: some View {
        let copy = resolvedCopy
        VStack(spacing: 0) {
            ScrollView(.vertical) {
                contentColumn(copy: copy)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        ceil(proxy.size.height)
                    } action: { _, newHeight in
                        guard newHeight > 0, abs(newHeight - measuredContentHeight) >= 1 else { return }
                        measuredContentHeight = newHeight
                    }
            }
            .scrollIndicators(.visible)
            .scrollBounceBehavior(.basedOnSize)
            .frame(height: preferredScrollHeight)

            Spacer(minLength: 0)

            footerActionBar(copy: copy)
                .onGeometryChange(for: CGFloat.self) { proxy in
                    ceil(proxy.size.height)
                } action: { _, newHeight in
                    guard newHeight > 0, abs(newHeight - measuredFooterHeight) >= 1 else { return }
                    measuredFooterHeight = newHeight
                }
        }
        .frame(width: windowWidth)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
        .onChange(of: preferredWindowHeight, initial: true) { _, totalHeight in
            guard totalHeight >= 220 else { return }
            onMeasuredContentSize?(NSSize(width: windowWidth, height: totalHeight))
        }
    }

    private func contentColumn(copy: Copy) -> some View {
        VStack(spacing: 0) {
            Image(systemName: "camera.fill")
                .font(.system(size: 40, weight: .regular))
                .foregroundStyle(.secondary)
                .padding(.top, 8)
                .padding(.bottom, 10)
                .accessibilityHidden(true)

            Text(copy.title)
                .font(.system(size: 19, weight: .bold))
                .foregroundStyle(.primary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)

            if !displayedDeviceLines.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(displayedDeviceLines.enumerated()), id: \.offset) { index, line in
                        Text(line)
                            .font(.system(size: index == 0 ? 13.5 : 12, weight: index == 0 ? .semibold : .regular))
                            .foregroundStyle(index == 0 ? .primary : .secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(nsColor: .separatorColor).opacity(0.6), lineWidth: 0.75)
                )
                .padding(.top, 16)
            }

            VStack(alignment: .leading, spacing: Self.paragraphSpacing) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { _, paragraph in
                    Text(paragraph)
                        .font(.body)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.top, 14)
            .padding(.bottom, 20)
        }
        .dynamicTypeSize(...TutorialLayoutConstants.maxDynamicTypeSize)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Self.horizontalPadding)
    }

    private func footerActionBar(copy: Copy) -> some View {
        VStack(spacing: 0) {
            Divider()

            HStack(spacing: 10) {
                Spacer()

                Button(copy.cancelButtonTitle) {
                    onCancel()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)

                Button(copy.useButtonTitle) {
                    onUseCamera()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
    }
}
