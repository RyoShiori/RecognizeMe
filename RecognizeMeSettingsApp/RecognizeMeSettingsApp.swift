// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMeSettingsApp.swift
//  RecognizeMeSettingsApp (RecognizeMe Settings.app)
//
//  Standalone `/Applications/RecognizeMe Settings.app` host for RecognizeMe's shared
//  settings interface (`RecognizeMeSettingsView` + `SettingsViewModel`).
//
//  Design invariants:
//    - Renders the exact same SwiftUI `Form` view tree (`RecognizeMeSettingsView`) and
//      view model (`SettingsViewModel`) as `RecognizeMe.prefPane` — zero separate UI,
//      zero added or removed settings items.
//    - Communicates with the resident `RecognizeMe.app` agent over the same authenticated
//      local Unix socket (`RecognizeMeCommandIPC`) and shared `settings.json` / `agent-status.json`.
//    - Never embeds Sparkle or accesses the camera directly; update checks, enrollment,
//      Keychain writes, and TCC prompts are strictly delegated to `RecognizeMe.app`.
//

import AppKit
import SwiftUI

@main
struct RecognizeMeSettingsApp: App {
    @NSApplicationDelegateAdaptor(RecognizeMeSettingsAppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {}
        }
    }
}

@MainActor
final class RecognizeMeSettingsAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private static let defaultContentSize = NSSize(width: 520, height: 740)
    private static let minContentSize = NSSize(width: 500, height: 480)
    private static let maxContentSize = NSSize(width: 680, height: 1400)

    let model = SettingsViewModel(hostKind: .settingsApp, hostBundle: .main)
    let layoutState = SettingsLayoutState(isInnerScrollDisabled: false)
    private var settingsWindow: NSWindow?
    private var skipNextActivationRefresh: Bool = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        skipNextActivationRefresh = true
        model.activate()
        model.requestAgentStatusRefresh(skipLocalReload: true)
        showSettingsWindow()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if skipNextActivationRefresh {
            skipNextActivationRefresh = false
            return
        }
        model.activate()
        model.requestAgentStatusRefresh()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showSettingsWindow()
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.deactivate()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === settingsWindow else { return }
        closing.delegate = nil
        closing.contentViewController = nil
        settingsWindow = nil
        model.deactivate()
    }

    private func showSettingsWindow() {
        if let existing = settingsWindow {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }

        let visibleHeight = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height ?? 900
        let initialHeight = min(Self.defaultContentSize.height, max(Self.minContentSize.height, floor(visibleHeight * 0.85)))
        let initialSize = NSSize(width: Self.defaultContentSize.width, height: initialHeight)

        let rootView = RecognizeMeSettingsView(model: model, layoutState: layoutState)
        let hosting = NSHostingController(rootView: rootView)
        // Disable SwiftUI's automatic intrinsic-width window sizing so grouped `Form` subtitle text
        // wraps cleanly inside the native 520 pt macOS Settings column instead of stretching the window.
        hosting.sizingOptions = []

        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.string("window.settings.title")
        window.contentMinSize = Self.minContentSize
        window.contentMaxSize = Self.maxContentSize
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentViewController = hosting
        window.setContentSize(initialSize)
        window.center()

        self.settingsWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }
}
