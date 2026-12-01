//
//  RecognizeMePrefPane.swift
//  RecognizeMeSettings (RecognizeMe.prefPane)
//
//  `NSPreferencePane` principal class loaded by macOS System Settings (`Settings.app`)
//  inside `legacyLoader-arm64` (ViewBridge).
//
//  Key stability & sizing design:
//    - Pure Swift/SwiftUI (ZERO `.xib` / `NSMainNibFile`) using macOS's native grouped `Form`
//      (`.formStyle(.grouped)` + `.scrollDisabled(true)`) so every control, card, divider,
//      picker, switch, button, and confirmation dialog renders with 100% native macOS styling
//      while System Settings' outer `ScrollView(.vertical)` owns scrolling.
//    - Fluid horizontal sizing (`intrinsicContentSize.width == noIntrinsicMetric`, `sizingOptions = []`,
//      four-edge Auto Layout constraints): automatically adapts to any host width (`460 pt`,
//      `508 pt`, `668 pt`, or dynamic resize) while reporting exact content height via
//      `.onScrollGeometryChange` so Auto Layout / `NSStackView` hosts never collapse to zero height.
//    - Never clears `self.mainView` on `didUnselect()` (preventing `NSPrefRemoteViewService`
//      revisit `NSInternalInconsistencyException` when async `didUnselect` races with
//      `reloadMainViewWithCompletionBlock:`).
//

import AppKit
import PreferencePanes
import SwiftUI

@objc(RecognizeMePrefPane)
@MainActor
final class RecognizeMePrefPane: NSPreferencePane {
    private let viewModel = PrefPaneViewModel()
    private var containerView: PrefPaneContainerView?
    /// Tracks whether this pane is actively selected so a delayed/out-of-order `didUnselect()`
    /// arriving from a previous XPC connection during fast tab switching cannot deactivate a newly
    /// selected session.
    private var isPaneSelected: Bool = false

    override func loadMainView() -> NSView {
        if let existing = containerView {
            self.mainView = existing
            return existing
        }

        let container = PrefPaneContainerView(model: viewModel)
        self.containerView = container
        self.mainView = container
        self.mainViewDidLoad()
        return container
    }

    override func mainViewDidLoad() {
        super.mainViewDidLoad()
    }

    override func willSelect() {
        super.willSelect()
        isPaneSelected = true
        containerView?.setPaneActive(true)
        viewModel.activate()
        containerView?.scheduleHeightSyncIfNeeded()
    }

    override func didSelect() {
        super.didSelect()
        // Always ensure observation & refresh are active after `reloadMainView` completes,
        // even if a delayed `didUnselect` from the previous XPC connection arrived mid-switch.
        isPaneSelected = true
        containerView?.setPaneActive(true)
        viewModel.activate()
        viewModel.requestAgentStatusRefresh(skipLocalReload: true)
        containerView?.scheduleHeightSyncIfNeeded()
    }

    override func willUnselect() {
        super.willUnselect()
        isPaneSelected = false
        containerView?.setPaneActive(false)
        viewModel.deactivate()
    }

    override func didUnselect() {
        super.didUnselect()
        // Only deactivate if we haven't already been re-selected by a newer `willSelect`/`didSelect`
        // racing ahead of an async `didUnselect` from the previous XPC connection.
        guard !isPaneSelected else { return }
        containerView?.setPaneActive(false)
        viewModel.deactivate()
    }
}

// MARK: - Responsive, Non-Reentrant ViewBridge Host Container

@MainActor
private final class PrefPaneContainerView: NSView {
    private let hostingView: NSHostingView<RecognizeMePrefPaneView>
    private var measuredContentHeight: CGFloat = 0
    private var pendingHeightSync: Bool = false
    private var lastAppliedWidth: CGFloat = 0
    private var isPaneActive: Bool = false

    /// Default legacy System Settings detail width (`+[NSPrefPaneUtils showAllScrollViewWidth]`).
    /// Used strictly as an initial measurement seed; the container adapts freely to any host width.
    private static let initialSeedWidth: CGFloat = 668
    private static let minimumHeight: CGFloat = 420

    init(model: PrefPaneViewModel) {
        let placeholderRoot = RecognizeMePrefPaneView(model: model, onMeasuredHeightChange: { _ in })
        let hosting = NSHostingView(rootView: placeholderRoot)
        hosting.wantsLayer = true
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        self.hostingView = hosting

        // Measure exact initial height at the seed width before handing the view to ViewBridge,
        // keeping `sizingOptions = []` so `NSHostingView` never locks the host window's width.
        hosting.sizingOptions = []
        hosting.frame = NSRect(x: 0, y: 0, width: Self.initialSeedWidth, height: 1200)
        hosting.layoutSubtreeIfNeeded()
        let measured = ceil(Self.findFormDocumentHeight(in: hosting) ?? hosting.fittingSize.height)

        let initialHeight = max(Self.minimumHeight, measured.isFinite && measured > 200 ? measured : 680)
        self.measuredContentHeight = initialHeight
        self.lastAppliedWidth = Self.initialSeedWidth

        super.init(frame: NSRect(x: 0, y: 0, width: Self.initialSeedWidth, height: initialHeight))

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

        hosting.rootView = RecognizeMePrefPaneView(model: model) { [weak self] newHeight in
            self?.handleMeasuredHeightChange(newHeight)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Report fluid width (`noIntrinsicMetric`) and exact measured height so Auto Layout /
    /// `NSStackView` / SwiftUI `ScrollView` hosts never collapse the pane to zero height
    /// while still allowing arbitrary horizontal resizing.
    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: measuredContentHeight)
    }

    func setPaneActive(_ active: Bool) {
        isPaneActive = active
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if abs(newSize.width - lastAppliedWidth) >= 1.0 {
            lastAppliedWidth = newSize.width
            scheduleHeightSyncIfNeeded()
        }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil {
            scheduleHeightSyncIfNeeded()
        }
    }

    private func handleMeasuredHeightChange(_ height: CGFloat) {
        guard height.isFinite, height >= 200 else { return }
        let clamped = max(Self.minimumHeight, ceil(height))
        guard abs(clamped - measuredContentHeight) >= 1.5 else { return }
        measuredContentHeight = clamped
        invalidateIntrinsicContentSize()
        scheduleHeightSyncIfNeeded()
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

    func scheduleHeightSyncIfNeeded() {
        guard !pendingHeightSync else { return }
        pendingHeightSync = true
        // Defer strictly to the next main runloop turn so we NEVER resize inside SwiftUI's
        // layout/render pass (preventing reentrant NSHostingView layout faults).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pendingHeightSync = false
            self.applyPreferredHeightIfNeeded()
        }
    }

    private func applyPreferredHeightIfNeeded() {
        guard isPaneActive, let window else { return }
        let currentContentSize = window.contentLayoutRect.size
        guard currentContentSize.width >= 320 else { return }

        let targetHeight = max(Self.minimumHeight, measuredContentHeight)
        guard abs(currentContentSize.height - targetHeight) >= 1.5 else { return }
        window.setContentSize(NSSize(width: currentContentSize.width, height: targetHeight))
    }
}
