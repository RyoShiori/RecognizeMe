// SPDX-License-Identifier: GPL-3.0-only
//
//  RecognizeMePrefPane.swift
//  RecognizeMeSettings (RecognizeMe.prefPane)
//
//  `NSPreferencePane` principal class loaded by macOS System Settings (`Settings.app`)
//  inside `legacyLoader-arm64` (ViewBridge).
//
//  Key stability & sizing design:
//    - Pure Swift/SwiftUI (ZERO `.xib` / `NSMainNibFile`) using macOS's native grouped `Form`
//      (`.formStyle(.grouped)`) so every control, card, divider, picker, switch, button, and
//      confirmation dialog renders with 100% native macOS styling while System Settings' outer
//      `ScrollView(.vertical)` owns scrolling.
//    - Exact synchronous initial sizing in `loadMainView()` via a temporary offscreen `NSWindow`:
//      `NSPrefRemoteViewService` (`legacyLoader-arm64`) captures `mainView.frame` at initial
//      ViewBridge load as the service window size, and host-side `NSRemoteView.intrinsicContentSize`
//      returns that fixed `serviceViewSize` (ignoring `intrinsicContentSize.width == noIntrinsicMetric`).
//      In macOS System Settings (`PrefPaneViewRepresentable`), `NSRemoteView` is centered inside an
//      `NSStackView` within the detail column (`ceil(508 * _NSLocalizedUserInterfaceWidthFactor())`,
//      i.e. `508 pt` in EN/CJK and `582 pt` in RU on macOS 15 Sequoia). Using the legacy `668 pt`
//      width overflows Sequoia's narrow detail column and clips the right side of every row, while
//      enabling `NSPrefPaneSupportsAutoLayout` forces `H:[currentPrefView(668)]` inside
//      `PreferencePanes.framework`. Sizing the pane to `500 pt` (matching `NSPrefPaneMinimumWidth`
//      and modern System Settings' detail column) guarantees zero horizontal clipping across all
//      macOS versions and locales, and measuring the grouped `Form` document height upfront at that
//      exact width (without ever calling `window.setContentSize` after load) keeps the ViewBridge
//      service window height locked 1:1 with `NSRemoteView` so AppKit's bottom-left origin never
//      clips the top of the pane above the titlebar.
//    - If dynamic content later grows taller than the allocated pane height (e.g. status banner,
//      lockout row, or added face before pane reload), inner scrolling automatically enables as a
//      fallback so bottom controls remain reachable while the top stays anchored.
//    - Never clears `self.mainView` on `didUnselect()` (preventing `NSPrefRemoteViewService`
//      revisit `NSInternalInconsistencyException` when async `didUnselect` races with
//      `reloadMainViewWithCompletionBlock:`).
//

import AppKit
import PreferencePanes
import SwiftUI

@objc(RecognizeMePrefPane)
nonisolated final class RecognizeMePrefPane: NSPreferencePane, @unchecked Sendable {
    @MainActor private var viewModel: SettingsViewModel?
    @MainActor private var containerView: PrefPaneContainerView?
    /// Tracks whether this pane is actively selected so a delayed/out-of-order `didUnselect()`
    /// arriving from a previous XPC connection during fast tab switching cannot deactivate a newly
    /// selected session.
    @MainActor private var isPaneSelected: Bool = false

    @MainActor
    private func ensureViewModel() -> SettingsViewModel {
        if let existing = viewModel {
            return existing
        }
        let created = SettingsViewModel(
            hostKind: .prefPane,
            hostBundle: Bundle(for: RecognizeMePrefPane.self)
        )
        viewModel = created
        return created
    }

    override func loadMainView() -> NSView {
        MainActor.assumeIsolated {
            if let existing = containerView {
                self.mainView = existing
                return existing
            }

            let container = PrefPaneContainerView(model: ensureViewModel())
            self.containerView = container
            self.mainView = container
            self.mainViewDidLoad()
            return container
        }
    }

    override func mainViewDidLoad() {
        super.mainViewDidLoad()
    }

    override func willSelect() {
        super.willSelect()
        MainActor.assumeIsolated {
            isPaneSelected = true
            containerView?.setPaneActive(true)
            ensureViewModel().activate()
            containerView?.scheduleScrollModeSyncIfNeeded()
        }
    }

    override func didSelect() {
        super.didSelect()
        MainActor.assumeIsolated {
            // Always ensure observation & refresh are active after `reloadMainView` completes,
            // even if a delayed `didUnselect` from the previous XPC connection arrived mid-switch.
            isPaneSelected = true
            containerView?.setPaneActive(true)
            let model = ensureViewModel()
            model.activate()
            model.requestAgentStatusRefresh(skipLocalReload: true)
            containerView?.scheduleScrollModeSyncIfNeeded()
        }
    }

    override func willUnselect() {
        super.willUnselect()
        MainActor.assumeIsolated {
            isPaneSelected = false
            containerView?.setPaneActive(false)
            viewModel?.deactivate()
        }
    }

    override func didUnselect() {
        super.didUnselect()
        MainActor.assumeIsolated {
            // Only deactivate if we haven't already been re-selected by a newer `willSelect`/`didSelect`
            // racing ahead of an async `didUnselect` from the previous XPC connection.
            guard !isPaneSelected else { return }
            containerView?.setPaneActive(false)
            viewModel?.deactivate()
        }
    }
}

// MARK: - Responsive, Non-Reentrant ViewBridge Host Container

@MainActor
private final class PrefPaneContainerView: NSView {
    private let hostingView: NSHostingView<RecognizeMeSettingsView>
    private let layoutState = SettingsLayoutState(isInnerScrollDisabled: true)
    private let initialContentHeight: CGFloat
    private var measuredContentHeight: CGFloat
    private var pendingScrollModeSync: Bool = false
    private var isPaneActive: Bool = false

    /// Modern System Settings detail-column width (`500 pt`, comfortably within macOS System
    /// Settings' `ceil(508 * _NSLocalizedUserInterfaceWidthFactor())` detail column and aligned
    /// with `NSPrefPaneMinimumWidth = 500` in Info.plist). `NSPrefRemoteViewService` locks the
    /// ViewBridge `serviceViewSize` to `mainView.frame`, so both initial height measurement and
    /// initial frame width MUST use this width rather than the legacy `668 pt` System Preferences
    /// width (which overflows and clips the right side on macOS 15 Sequoia).
    private static let preferredWidth: CGFloat = 500
    private static let minimumHeight: CGFloat = 420
    private static let fallbackHeight: CGFloat = 860
    private static let measurementProbeHeight: CGFloat = 2400

    init(model: SettingsViewModel) {
        let initialHeight = Self.measureInitialContentHeight(
            model: model,
            width: Self.preferredWidth
        )
        self.initialContentHeight = initialHeight
        self.measuredContentHeight = initialHeight

        let rootView = RecognizeMeSettingsView(model: model, layoutState: layoutState)
        let hosting = NSHostingView(rootView: rootView)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.sizingOptions = []
        self.hostingView = hosting

        super.init(frame: NSRect(x: 0, y: 0, width: Self.preferredWidth, height: initialHeight))

        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
        self.autoresizingMask = [.width, .height]

        hosting.translatesAutoresizingMaskIntoConstraints = false
        addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: trailingAnchor),
            hosting.topAnchor.constraint(equalTo: topAnchor),
            hosting.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        layoutState.onMeasuredHeightChange = { [weak self] newHeight in
            self?.handleMeasuredHeightChange(newHeight)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Report fluid width (`noIntrinsicMetric`) and the stable initial height so Auto Layout /
    /// `NSStackView` hosts never collapse the pane to zero height and ViewBridge never triggers an
    /// implicit service-window resize that desynchronizes from System Settings' `NSRemoteView`.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: initialContentHeight)
    }

    func setPaneActive(_ active: Bool) {
        isPaneActive = active
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scheduleScrollModeSyncIfNeeded()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            scheduleScrollModeSyncIfNeeded()
        }
    }

    private func handleMeasuredHeightChange(_ height: CGFloat) {
        guard height.isFinite, height >= 200 else { return }
        let clamped = max(Self.minimumHeight, ceil(height))
        guard abs(clamped - measuredContentHeight) >= 1.0 else { return }
        measuredContentHeight = clamped
        scheduleScrollModeSyncIfNeeded()
    }

    /// Synchronously measures the grouped `Form` document height inside a temporary offscreen
    /// `NSWindow` (never ordered on screen) because SwiftUI's `HostingScrollView` only populates
    /// its `DocumentView` frame once attached to a window.
    private static func measureInitialContentHeight(model: SettingsViewModel, width: CGFloat) -> CGFloat {
        let probeLayoutState = SettingsLayoutState(isInnerScrollDisabled: true)
        let probeView = NSHostingView(
            rootView: RecognizeMeSettingsView(
                model: model,
                layoutState: probeLayoutState
            )
        )
        probeView.sizingOptions = []
        probeView.frame = NSRect(x: 0, y: 0, width: width, height: Self.measurementProbeHeight)

        let measurementWindow = NSWindow(
            contentRect: NSRect(x: -10_000, y: -10_000, width: width, height: Self.measurementProbeHeight),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        measurementWindow.isReleasedWhenClosed = false
        measurementWindow.contentView = probeView
        measurementWindow.layoutIfNeeded()
        probeView.layoutSubtreeIfNeeded()

        var measured = Self.findFormDocumentHeight(in: probeView)
        if measured == nil {
            probeView.sizingOptions = [.intrinsicContentSize]
            probeView.layoutSubtreeIfNeeded()
            let fittingHeight = probeView.fittingSize.height
            if fittingHeight.isFinite && fittingHeight >= 200 {
                measured = fittingHeight
            }
        }

        measurementWindow.contentView = nil
        measurementWindow.close()

        let resolved = ceil(measured ?? Self.fallbackHeight)
        return max(Self.minimumHeight, resolved.isFinite && resolved >= 200 ? resolved : Self.fallbackHeight)
    }

    private static func findFormScrollView(in view: NSView) -> NSScrollView? {
        if let scrollView = view as? NSScrollView {
            return scrollView
        }
        for subview in view.subviews {
            if let found = findFormScrollView(in: subview) {
                return found
            }
        }
        return nil
    }

    private static func findFormDocumentHeight(in view: NSView) -> CGFloat? {
        if let scrollView = view as? NSScrollView,
           let docHeight = scrollView.documentView?.frame.height,
           docHeight.isFinite, docHeight >= 200 {
            return docHeight
        }
        for subview in view.subviews {
            if let found = findFormDocumentHeight(in: subview) {
                return found
            }
        }
        return nil
    }

    func scheduleScrollModeSyncIfNeeded() {
        guard !pendingScrollModeSync else { return }
        pendingScrollModeSync = true
        // Defer strictly to the next main runloop turn so we NEVER mutate SwiftUI state inside
        // SwiftUI's layout/render pass (preventing reentrant NSHostingView layout faults).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingScrollModeSync = false
            self.applyScrollModeIfNeeded()
        }
    }

    private func applyScrollModeIfNeeded() {
        guard isPaneActive, window != nil else { return }
        let availableHeight = bounds.height
        guard availableHeight >= 200 else { return }

        // Keep inner scrolling disabled whenever content fits in the ViewBridge-allocated height
        // so System Settings' outer ScrollView handles all scroll events cleanly. Only enable
        // inner scrolling as a safety fallback if dynamic content exceeds the allocated height.
        let shouldDisableInnerScroll = measuredContentHeight <= availableHeight + 2.0
        if layoutState.isInnerScrollDisabled != shouldDisableInnerScroll {
            layoutState.isInnerScrollDisabled = shouldDisableInnerScroll
        }

        if shouldDisableInnerScroll,
           let scrollView = Self.findFormScrollView(in: hostingView),
           abs(scrollView.contentView.bounds.origin.y) > 0.5 {
            scrollView.contentView.scroll(to: .zero)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
    }
}
