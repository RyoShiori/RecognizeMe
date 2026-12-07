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
    #if DEBUG
    @State private var didApplyDemoScenario = false
    #endif

    init(coordinator: CaptureCoordinator) {
        self.coordinator = coordinator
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

            case .capturing:
                if coordinator.isExternalCameraConfirmationPresented {
                    ExternalCameraConfirmationView(
                        isSaving: coordinator.isSavingExternalCameraApproval,
                        saveFailed: coordinator.externalCameraApprovalSaveFailed,
                        language: coordinator.language,
                        onUseCamera: coordinator.approveExternalCameraUse,
                        onCancel: coordinator.rejectExternalCameraUse
                    )
                    .transition(.opacity)
                } else {
                    AppWaitingView(language: coordinator.language)
                        .transition(.opacity)
                }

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
                if reason == .noCameraDetected {
                    NoCameraDetectedView(
                        language: coordinator.language,
                        onTryAgain: {
                            coordinator.startCapture()
                        },
                        onCancel: {
                            coordinator.returnToTutorial(.welcome)
                        }
                    )
                    .transition(.opacity)
                } else {
                    EnrollmentFailureView(
                        reason: reason,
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
        }
        .frame(
            width: TutorialLayoutConstants.macWindowWidth,
            height: TutorialLayoutConstants.macWindowHeight
        )
        .animation(.easeInOut(duration: 0.28), value: coordinator.step)
        .animation(.spring(response: 0.35, dampingFraction: 0.86), value: coordinator.isExternalCameraConfirmationPresented)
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
