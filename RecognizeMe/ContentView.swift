// SPDX-License-Identifier: GPL-3.0-only
//
//  ContentView.swift
//  RecognizeMe
//
//  Root App window host managing all enrollment presentation states:
//    - `.tutorial(.welcome / .howToSetUp)`: Page 1 tutorial (zero camera startup)
//    - `.capturing`: App window shows Waiting State until camera setup completes and the Notch panel opens
//    - `.completed`: Wake-up completion state after Notch checkmark & retract
//    - `.cardinalTimeout`: 60.0 s timeout full-page recovery (Try Again / Fewer Angles / Cancel)
//    - `.failed`: Failure full-page recovery (Try Again / Cancel)
//

import AppKit
import SwiftUI

struct ContentView: View {
    @Bindable var coordinator: CaptureCoordinator
    var onPreferredWindowSizeChange: ((NSSize, Bool) -> Void)? = nil
    #if DEBUG
    @State private var didApplyDemoScenario = false
    #endif

    init(
        coordinator: CaptureCoordinator,
        onPreferredWindowSizeChange: ((NSSize, Bool) -> Void)? = nil
    ) {
        self.coordinator = coordinator
        self.onPreferredWindowSizeChange = onPreferredWindowSizeChange
    }

    /// Convenience initializer for SwiftUI previews and standalone usage.
    init(initialPage: TutorialPage? = nil) {
        let resolvedPage: TutorialPage
        if let initialPage {
            resolvedPage = initialPage
        } else {
            #if DEBUG
            if let envPage = ProcessInfo.processInfo.environment["RECOGNIZEME_PAGE"],
               let parsed = TutorialPage(rawValue: envPage) {
                resolvedPage = parsed
            } else {
                resolvedPage = .welcome
            }
            #else
            resolvedPage = .welcome
            #endif
        }
        let resolvedLang = ContentView.resolveEnvironmentLanguage()
        self.coordinator = CaptureCoordinator(
            initialStep: .tutorial(resolvedPage),
            language: resolvedLang
        )
    }

    static func resolveEnvironmentLanguage() -> AppLocaleOverride? {
        L10n.environmentLocaleOverride
    }

    static func resolveInitialTutorialPage() -> TutorialPage {
        #if DEBUG
        if let envPage = ProcessInfo.processInfo.environment["RECOGNIZEME_PAGE"],
           let parsed = TutorialPage(rawValue: envPage) {
            return parsed
        }
        #endif
        return .welcome
    }

    private var tutorialPageBinding: Binding<TutorialPage> {
        Binding(
            get: {
                if case .tutorial(let page) = coordinator.step {
                    return page
                }
                return .welcome
            },
            set: { newPage in
                coordinator.step = .tutorial(newPage)
            }
        )
    }

    var body: some View {
        ZStack {
            switch coordinator.step {
            case .tutorial:
                TutorialView(
                    page: tutorialPageBinding,
                    layoutWidth: .standard,
                    language: coordinator.language,
                    isAlternateFace: coordinator.enrollmentTarget.isAlternate,
                    onCompleteWelcome: {},
                    onCompleteTutorial: {
                        coordinator.startCapture()
                    },
                    onCancel: {
                        let win = coordinator.hostAppWindow ?? NSApplication.shared.keyWindow
                        coordinator.shutdown()
                        win?.close()
                    }
                )
                .transition(.opacity)

            case .confirmingExternalCamera:
                ExternalCameraConfirmationView(
                    identity: coordinator.externalCameraIdentity,
                    language: coordinator.language,
                    onUseCamera: coordinator.approveExternalCameraUse,
                    onCancel: coordinator.rejectExternalCameraUse,
                    windowWidth: TutorialLayoutConstants.macWindowWidth,
                    maxWindowHeight: TutorialLayoutConstants.macWindowHeight,
                    onMeasuredContentSize: { targetSize in
                        onPreferredWindowSizeChange?(targetSize, true)
                    }
                )
                .transition(.opacity)

            case .capturing:
                AppWaitingView(language: coordinator.language)
                    .transition(.opacity)

            case .completed(let usedFewerAngles):
                EnrollmentCompleteView(
                    usedFewerAngles: usedFewerAngles,
                    language: coordinator.language,
                    isAlternateFace: coordinator.enrollmentTarget.isAlternate,
                    onDone: {
                        let win = coordinator.hostAppWindow ?? NSApplication.shared.keyWindow
                        coordinator.shutdown()
                        win?.close()
                    },
                    onSetUpAgain: {
                        coordinator.setUpAgainForCurrentRole()
                    }
                )
                .transition(.opacity)

            case .cardinalTimeout:
                CardinalPosesTimeoutView(
                    language: coordinator.language,
                    onTryAgain: {
                        coordinator.startCapture()
                    },
                    onContinueWithFewerAngles: {
                        coordinator.continueWithFewerAngles()
                    },
                    onCancel: {
                        coordinator.returnToTutorial(.welcome)
                    }
                )
                .transition(.opacity)

            case .failed(let reason):
                EnrollmentFailureView(
                    reason: reason,
                    showsCameraIcon: reason == .noCameraDetected,
                    language: coordinator.language,
                    onTryAgain: {
                        coordinator.startCapture()
                    },
                    onCancel: {
                        coordinator.returnToTutorial(.welcome)
                    }
                )
                .transition(.opacity)
            }
        }
        .frame(
            width: TutorialLayoutConstants.macWindowWidth,
            height: coordinator.step == .confirmingExternalCamera ? nil : TutorialLayoutConstants.macWindowHeight
        )
        .frame(maxHeight: .infinity, alignment: .top)
        .animation(.easeInOut(duration: 0.28), value: coordinator.step)
        .onChange(of: coordinator.step) { oldStep, newStep in
            if oldStep == .confirmingExternalCamera && newStep != .confirmingExternalCamera {
                onPreferredWindowSizeChange?(
                    NSSize(
                        width: TutorialLayoutConstants.macWindowWidth,
                        height: TutorialLayoutConstants.macWindowHeight
                    ),
                    true
                )
            }
        }
        .background(
            HostWindowAccessor { window in
                coordinator.attachHostWindow(window)
                #if DEBUG
                if !didApplyDemoScenario {
                    didApplyDemoScenario = true
                    coordinator.applyDemoScenarioIfConfigured()
                }
                #endif
            }
        )
        .onDisappear {
            coordinator.shutdown()
        }
    }
}

/// Captures the hosting `NSWindow` so `CaptureCoordinator` anchors the Notch Black Panel to the exact active display.
private struct HostWindowAccessor: NSViewRepresentable {
    let onWindowAttached: (NSWindow?) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = WindowObservingNSView()
        view.onWindowAttached = onWindowAttached
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let v = nsView as? WindowObservingNSView {
            v.onWindowAttached = onWindowAttached
            v.notifyWindowIfChanged()
        }
    }
}

private final class WindowObservingNSView: NSView {
    var onWindowAttached: ((NSWindow?) -> Void)?
    private weak var lastReportedWindow: NSWindow?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        notifyWindowIfChanged()
    }

    func notifyWindowIfChanged() {
        guard window !== lastReportedWindow else { return }
        lastReportedWindow = window
        onWindowAttached?(window)
    }
}

#Preview("Light") {
    ContentView()
        .preferredColorScheme(.light)
}

#Preview("Dark") {
    ContentView()
        .preferredColorScheme(.dark)
}
