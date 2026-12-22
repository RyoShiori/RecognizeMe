// SPDX-License-Identifier: GPL-3.0-only
//
//  LockScreenNotchGeometry.swift
//  RecognizeMe
//
//  Computes Lock-Screen Notch Island geometry and its continuous-curvature silhouette from
//  `NSScreen.safeAreaInsets` + `auxiliaryTopLeftArea` / `auxiliaryTopRightArea`, with a
//  top-center pill fallback for non-notch / external displays.
//
//  Geometry & appearance (Reports 66 & 67 final spec):
//  - Formula-based scaling from hardware notch (zero hardcoded screen constants):
//      * Rest / Collapsed : bodyWidth = notchWidth (179 pt on 1470x956@2x), height = notchHeight (32 pt),
//                           top concave shoulder rTop = 5.0 * hScale -> outer flare 7.643 pt/side (path 194.29 pt),
//                           continuous bottom corner rBot = 10.0 * hScale -> midpoint curvature 20.85 pt.
//      * Lock pill state  : bodyWidth = notchWidth + 74 pt (253 pt, replacing 59's +73/252), height = notchHeight (32 pt),
//                           top concave shoulder rTop = 8.0 * hScale -> outer flare 12.229 pt/side (path 277.46 pt),
//                           continuous bottom corner rBot = 11.5 * hScale -> midpoint curvature 23.98 pt (23.88 @ 251.2 pt).
//      * Expanded state   : bodyWidth = notchWidth + 166 pt (345 pt), height = notchHeight + 143 pt (175 pt),
//                           used for expanded->lock single-driven shrink and mid-flight expand interrupt continuity.
//  - Left lock icon       : runtime glyph bounds 10 x 14 pt inside 16 x 16 direct parent slot, vertically centered.
//  - Right biometric wing : 37.0 pt right wing outside physical notch; biometric glyph centered & baseline-aligned.
//  - Material & shadow    : pure opaque #000000, zero stroke/outline; ZERO in-layer shadow animation
//                           (visual drop shadow comes from standard WindowServer window shadow `hasShadow = true`).
//

import AppKit
import CoreGraphics
@preconcurrency import ObjectiveC
import SwiftUI

// MARK: - Island Presentation Failure Taxonomy (Issue #21)

nonisolated enum IslandPresentationFailureCategory: String, Codable, Equatable, Hashable, Sendable {
    case geometry = "geometry"
    case cgsSpace = "cgs_space"
    case panel = "panel"
}

nonisolated enum IslandPresentationFailureCode: String, Codable, Equatable, Hashable, Sendable {
    // Geometry calculation failures (`LockScreenNotchGeometry`)
    case geometryNoTargetScreen = "geometry_no_target_screen"
    case geometryInvalidScreenBounds = "geometry_invalid_screen_bounds"
    case geometryMissingAuxiliaryAreas = "geometry_missing_auxiliary_areas"
    case geometryCutoutWidthOutOfRange = "geometry_cutout_width_out_of_range"
    case geometryTransientSafeAreaTimeout = "geometry_transient_safe_area_timeout"

    // CGS Space creation / reclaim / attach failures (`LockScreenSpaceManager` / `SkyLightSpaceBridge`)
    case cgsSkylightSymbolsUnavailable = "cgs_skylight_symbols_unavailable"
    case cgsSpaceCreateFailed = "cgs_space_create_failed"
    case cgsSpaceAttachFailed = "cgs_space_attach_failed"
    case cgsWindowSpaceMembershipInvalid = "cgs_window_space_membership_invalid"

    // Panel allocation / display / visibility failures (`LockScreenIslandPanelController` / `LockScreenIslandController`)
    case panelAllocationFailed = "panel_allocation_failed"
    case panelInvalidWindowNumber = "panel_invalid_window_number"
    case panelNotVisibleAfterShow = "panel_not_visible_after_show"
    case panelPresentationCancelled = "panel_presentation_cancelled"
}

nonisolated struct IslandPresentationFailure: Error, Codable, Equatable, Hashable, Sendable {
    let category: IslandPresentationFailureCategory
    let code: IslandPresentationFailureCode
    let detail: String

    var logSummary: String {
        detail.isEmpty
            ? "category=\(category.rawValue) code=\(code.rawValue)"
            : "category=\(category.rawValue) code=\(code.rawValue) \(detail)"
    }
}

// MARK: - Island Timing Constants

nonisolated enum AlcoveIslandTiming {
    /// Brief success checkmark dwell before unlock choreography takes over when invoked standalone.
    static let defaultSuccessMarkDwellSeconds: TimeInterval = 0.35
}

// MARK: - Display-Adaptive Lock-Screen Island Metrics

nonisolated struct LockScreenIslandMetrics: Equatable, Sendable {
    enum DisplayAnchorMode: String, Equatable, Sendable {
        case physicalNotch
        case floatingTopPill
    }

    let anchorMode: DisplayAnchorMode
    let screenFrame: CGRect
    let backingScaleFactor: CGFloat

    /// Physical camera cutout width (`auxRight.minX - auxLeft.maxX`, e.g. `179 pt` on 1470x956@2x),
    /// or `24 pt` central spacer on a non-notch floating top-center pill.
    let centerCutoutWidth: CGFloat
    /// Physical notch height (`safeAreaInsets.top`, e.g. `32 pt`), or `0` on non-notch display.
    let notchHeight: CGFloat

    /// Top inset below screen top edge (`0` when fused with physical notch; `10 pt` for floating pill).
    let topEdgeInset: CGFloat

    /// Symmetric extra width added to hardware notch in lock-pill state (`+74 pt` -> `253 pt` on 179 pt notch).
    let lockPillExtraWidth: CGFloat

    /// Collapsed / resting footprint: exact system notch width x height (`179 x 32` on this Mac),
    /// with top shoulder `rTop = 5.0` (`topExt = 7.643 pt/side`) and bottom `rBot = 10.0` (curvature `20.85 pt`).
    let retractedBodyWidth: CGFloat
    let retractedHeight: CGFloat
    let retractedBottomCornerRadius: CGFloat
    let retractedEarRadius: CGFloat

    /// Lock-screen pill dimensions (`253 x 32` on a 179 pt notch — zero failure/auth container bounce).
    let expandedBodyWidth: CGFloat
    let expandedHeight: CGFloat
    let expandedWingWidth: CGFloat
    let expandedBottomCornerRadius: CGFloat
    let expandedEarRadius: CGFloat

    /// Left lock glyph runtime bounds (`10 x 14 pt`, Report 67 §9) hosted inside its `16 x 16 pt` direct parent slot.
    let lockGlyphBounds: CGSize
    let lockIconSize: CGSize
    let lockLeftInset: CGFloat

    /// Right biometric glyph canvas (`touch_ID_animation.ca` + native CoreAnimation completion layers)
    /// placed cleanly inside the `37.0 pt` right wing, vertically centered & baseline-aligned with the lock icon.
    let biometricGlyphSize: CGFloat
    let biometricRightInset: CGFloat

    /// Right-side available span (`bodyWidth - leftInset - lockGlyphWidth`: `253 - 12 - 10 = 231.0 pt` on 179 pt notch).
    var rightAvailableRegionWidth: CGFloat {
        expandedBodyWidth - 12.0 - lockGlyphBounds.width
    }

    /// Standard borderless `NSPanel` frame anchored to top-center of the target display for lockscreen mode (`<= 96 pt` tall).
    let panelWindowFrame: CGRect

    /// Optional macOS 27+ Dynamic Island ("Center HUD") geometry rects reported by `NSScreen`
    /// (`_centerHUDDefaultFrame`, `_centerHUDMinimalObstructionFrame`, `_centerHUDHardwareFrame`),
    /// expressed in AppKit global screen coordinates (matching `screen.frame`).
    nonisolated struct CenterHUDDisplayFrames: Equatable, Sendable {
        let defaultFrame: CGRect?
        let minimalFrame: CGRect?
        let hardwareFrame: CGRect?

        static let none = CenterHUDDisplayFrames(defaultFrame: nil, minimalFrame: nil, hardwareFrame: nil)

        var primaryFrame: CGRect? {
            defaultFrame ?? minimalFrame ?? hardwareFrame
        }

        var hasAnyFrame: Bool {
            primaryFrame != nil
        }
    }

    /// Cached display-cutout snapshot used if a built-in cutout display transiently reports
    /// `safeAreaInsets.top == 0` during display wake or Fast User Switching handover.
    nonisolated struct CachedDisplayCutout: Equatable, Sendable {
        let anchorMode: DisplayAnchorMode
        let cutoutWidth: CGFloat
        let cutoutHeight: CGFloat
        let topEdgeInset: CGFloat
        let centerOffsetRatio: CGFloat
        let safeAreaTop: CGFloat
        let retractedWidth: CGFloat
        let retractedHeight: CGFloat
    }

    /// Strictly non-secret per-display geometry probe for diagnostic exports (`diagnostics-summary.json`).
    nonisolated struct DisplayGeometryDiagnostic: Equatable, Sendable {
        let safeAreaTop: Double
        let auxiliaryCutoutWidth: Double?
        let centerHUDDefaultFrame: CGRect?
        let centerHUDMinimalFrame: CGRect?
        let centerHUDHardwareFrame: CGRect?
        let resolvedAnchorMode: DisplayAnchorMode?
        let failureCode: IslandPresentationFailureCode?
    }

    /// Remembers built-in display IDs that have reported physical-notch / Center HUD geometry
    /// during this process lifetime so transient `safeAreaInsets.top == 0` ticks during lock/wake never
    /// flash a placeholder floating pill on frame 1.
    @MainActor
    private static var knownNotchedDisplayIDs: Set<CGDirectDisplayID> = []
    @MainActor
    private static var lastValidatedNotchGeometryByDisplayID: [CGDirectDisplayID: CachedDisplayCutout] = [:]

    /// Selects the target display for the lock-screen island without depending on `NSScreen.main`.
    @MainActor
    static func preferredTargetScreen(explicit screen: NSScreen? = nil) -> NSScreen? {
        if let screen {
            return screen
        }
        let screens = NSScreen.screens.filter { $0.frame.width > 0 && $0.frame.height > 0 }
        guard !screens.isEmpty else { return nil }

        // 1. Prefer built-in display with active physical notch or macOS 27 Center HUD cutout geometry.
        if let builtinNotch = screens.first(where: { s in
            guard let did = displayID(of: s), CGDisplayIsBuiltin(did) != 0 else { return false }
            return hasHardwareCutoutOrCenterHUD(s)
        }) {
            return builtinNotch
        }

        // 2. Next prefer any display currently reporting valid cutout / Center HUD geometry.
        if let anyNotch = screens.first(where: { hasHardwareCutoutOrCenterHUD($0) }) {
            return anyNotch
        }

        // 3. Next prefer built-in display (even if waiting for its notch insets to settle) or main display ID.
        if let builtin = screens.first(where: { s in
            guard let did = displayID(of: s) else { return false }
            return CGDisplayIsBuiltin(did) != 0
        }) {
            return builtin
        }
        let mainID = CGMainDisplayID()
        if let mainMatch = screens.first(where: { displayID(of: $0) == mainID }) {
            return mainMatch
        }
        return screens.first
    }

    /// Strict lock-screen geometry resolver returning a typed `IslandPresentationFailure` on failure
    /// so logs and diagnostic exports identify exact geometry failure codes.
    @MainActor
    static func resolveValidatedWithDiagnostics(
        for screen: NSScreen? = nil,
        allowCachedNotchFallback: Bool = false
    ) -> Result<LockScreenIslandMetrics, IslandPresentationFailure> {
        guard let target = preferredTargetScreen(explicit: screen) else {
            return .failure(IslandPresentationFailure(
                category: .geometry,
                code: .geometryNoTargetScreen,
                detail: "screens=\(NSScreen.screens.count)"
            ))
        }
        let did = displayID(of: target)
        let centerHUD = queryCenterHUDFrames(on: target)
        let isKnownNotched = did.map { knownNotchedDisplayIDs.contains($0) } ?? false
        let cached = did.flatMap { lastValidatedNotchGeometryByDisplayID[$0] }

        let result = resolveValidatedFromInputs(
            screenFrame: target.frame,
            backingScaleFactor: target.backingScaleFactor,
            safeAreaTop: target.safeAreaInsets.top,
            auxLeft: target.auxiliaryTopLeftArea,
            auxRight: target.auxiliaryTopRightArea,
            centerHUD: centerHUD,
            isKnownNotchedDisplay: isKnownNotched,
            cachedNotch: cached,
            allowFallbackAfterWait: allowCachedNotchFallback
        )
        switch result {
        case .success(let resolved):
            if let did, let cacheUpdate = resolved.cacheUpdate {
                knownNotchedDisplayIDs.insert(did)
                lastValidatedNotchGeometryByDisplayID[did] = cacheUpdate
            }
            return .success(resolved.metrics)
        case .failure(let error):
            return .failure(error)
        }
    }

    /// Pure, deterministic display geometry solver shared by production resolution and automated unit tests
    /// across traditional notches (`>= 60 pt`), macOS 27 PROLED XDR Dynamic Island ("Center HUD") displays,
    /// compact camera cutouts (`< 60 pt`), full-width top safe areas, and external displays.
    static func resolveValidatedFromInputs(
        screenFrame frame: CGRect,
        backingScaleFactor scale: CGFloat,
        safeAreaTop safeTop: CGFloat,
        auxLeft: CGRect?,
        auxRight: CGRect?,
        centerHUD: CenterHUDDisplayFrames = .none,
        isKnownNotchedDisplay: Bool = false,
        cachedNotch: CachedDisplayCutout? = nil,
        allowFallbackAfterWait: Bool = false
    ) -> Result<(metrics: LockScreenIslandMetrics, cacheUpdate: CachedDisplayCutout?), IslandPresentationFailure> {
        guard frame.width.isFinite, frame.height.isFinite, frame.width > 0, frame.height > 0,
              scale.isFinite, scale > 0 else {
            return .failure(IslandPresentationFailure(
                category: .geometry,
                code: .geometryInvalidScreenBounds,
                detail: "frame=\(Int(frame.width.rounded()))x\(Int(frame.height.rounded())) scale=\(String(format: "%.2f", Double(scale)))"
            ))
        }

        let maxCutoutWidth = frame.width * 0.5
        let validAuxCutout: (width: CGFloat, centerX: CGFloat)? = {
            guard let left = auxLeft, let right = auxRight else { return nil }
            let w = right.minX - left.maxX
            guard w.isFinite, w > 0 else { return nil }
            return (w, (left.maxX + right.minX) * 0.5)
        }()

        // 1. Detached macOS 27 Dynamic Island ("Center HUD") floating below the top bezel edge (`topGap >= 1 pt`).
        if let hudPrimary = centerHUD.primaryFrame {
            guard hudPrimary.width > 0, hudPrimary.height > 0, hudPrimary.width <= maxCutoutWidth else {
                return .failure(IslandPresentationFailure(
                    category: .geometry,
                    code: .geometryCutoutWidthOutOfRange,
                    detail: "hudW=\(String(format: "%.1f", Double(hudPrimary.width))) frameW=\(Int(frame.width.rounded()))"
                ))
            }
            let topGap = max(0.0, frame.maxY - hudPrimary.maxY)
            if topGap >= 1.0 {
                let effectiveCutoutW = max(
                    hudPrimary.width,
                    centerHUD.minimalFrame?.width ?? 0.0,
                    centerHUD.hardwareFrame?.width ?? 0.0,
                    validAuxCutout?.width ?? 0.0,
                    36.0
                )
                guard effectiveCutoutW <= maxCutoutWidth else {
                    return .failure(IslandPresentationFailure(
                        category: .geometry,
                        code: .geometryCutoutWidthOutOfRange,
                        detail: "detachedHudCutoutW=\(String(format: "%.1f", Double(effectiveCutoutW))) frameW=\(Int(frame.width.rounded()))"
                    ))
                }
                let effectiveSafeTop = max(safeTop, frame.maxY - hudPrimary.minY)
                let metrics = makeDynamicIslandMetrics(
                    screenFrame: frame,
                    backingScaleFactor: scale,
                    cutoutWidth: effectiveCutoutW,
                    retractedWidth: hudPrimary.width,
                    retractedHeight: hudPrimary.height,
                    topEdgeInset: topGap,
                    safeAreaTop: effectiveSafeTop,
                    anchorCenterX: hudPrimary.midX
                )
                let cache = CachedDisplayCutout(
                    anchorMode: .floatingTopPill,
                    cutoutWidth: effectiveCutoutW,
                    cutoutHeight: max(28.0, hudPrimary.height),
                    topEdgeInset: topGap,
                    centerOffsetRatio: (hudPrimary.midX - frame.minX) / frame.width,
                    safeAreaTop: effectiveSafeTop,
                    retractedWidth: hudPrimary.width,
                    retractedHeight: hudPrimary.height
                )
                return .success((metrics, cache))
            }
        }

        // 2. Top-edge-attached hardware notch or compact camera cutout (`safeAreaInsets.top > 0`).
        if safeTop > 0 {
            if let aux = validAuxCutout {
                guard aux.width <= maxCutoutWidth else {
                    return .failure(IslandPresentationFailure(
                        category: .geometry,
                        code: .geometryCutoutWidthOutOfRange,
                        detail: "auxCutoutW=\(String(format: "%.1f", Double(aux.width))) frameW=\(Int(frame.width.rounded())) safeTop=\(String(format: "%.1f", Double(safeTop)))"
                    ))
                }
                // Traditional MacBook notches (`>= 60 pt`) use exact `aux.width` unchanged (bit-for-bit identical).
                // Compact cutouts (`0 < aux.width < 60 pt`, e.g., punch-hole / attached Center HUD) expand their
                // center clearance to cover any reported Center HUD hardware/minimal frame with a 28 pt minimum.
                let effectiveCutoutW: CGFloat
                if aux.width >= 60.0 && !centerHUD.hasAnyFrame {
                    effectiveCutoutW = aux.width
                } else {
                    effectiveCutoutW = max(
                        aux.width,
                        centerHUD.defaultFrame?.width ?? 0.0,
                        centerHUD.minimalFrame?.width ?? 0.0,
                        centerHUD.hardwareFrame?.width ?? 0.0,
                        28.0
                    )
                }
                guard effectiveCutoutW <= maxCutoutWidth else {
                    return .failure(IslandPresentationFailure(
                        category: .geometry,
                        code: .geometryCutoutWidthOutOfRange,
                        detail: "effectiveCutoutW=\(String(format: "%.1f", Double(effectiveCutoutW))) frameW=\(Int(frame.width.rounded()))"
                    ))
                }
                let metrics = makePhysicalNotchMetrics(
                    screenFrame: frame,
                    backingScaleFactor: scale,
                    notchWidth: effectiveCutoutW,
                    notchHeight: safeTop,
                    anchorCenterX: aux.centerX
                )
                let cache = CachedDisplayCutout(
                    anchorMode: .physicalNotch,
                    cutoutWidth: effectiveCutoutW,
                    cutoutHeight: safeTop,
                    topEdgeInset: 0.0,
                    centerOffsetRatio: (aux.centerX - frame.minX) / frame.width,
                    safeAreaTop: safeTop,
                    retractedWidth: effectiveCutoutW,
                    retractedHeight: safeTop
                )
                return .success((metrics, cache))
            }

            // Attached Center HUD with `safeTop > 0` even when `auxiliaryTopLeftArea`/`RightArea` are absent.
            if let hudPrimary = centerHUD.primaryFrame {
                let effectiveCutoutW = max(
                    hudPrimary.width,
                    centerHUD.minimalFrame?.width ?? 0.0,
                    centerHUD.hardwareFrame?.width ?? 0.0,
                    28.0
                )
                guard effectiveCutoutW > 0, effectiveCutoutW <= maxCutoutWidth else {
                    return .failure(IslandPresentationFailure(
                        category: .geometry,
                        code: .geometryCutoutWidthOutOfRange,
                        detail: "attachedHudCutoutW=\(String(format: "%.1f", Double(effectiveCutoutW))) frameW=\(Int(frame.width.rounded()))"
                    ))
                }
                let metrics = makePhysicalNotchMetrics(
                    screenFrame: frame,
                    backingScaleFactor: scale,
                    notchWidth: effectiveCutoutW,
                    notchHeight: safeTop,
                    anchorCenterX: hudPrimary.midX
                )
                let cache = CachedDisplayCutout(
                    anchorMode: .physicalNotch,
                    cutoutWidth: effectiveCutoutW,
                    cutoutHeight: safeTop,
                    topEdgeInset: 0.0,
                    centerOffsetRatio: (hudPrimary.midX - frame.minX) / frame.width,
                    safeAreaTop: safeTop,
                    retractedWidth: effectiveCutoutW,
                    retractedHeight: safeTop
                )
                return .success((metrics, cache))
            }

            // `safeTop > 0` without valid auxiliary areas or Center HUD:
            // If `auxLeft`/`auxRight` exist with reversed/zero gap (`right.minX <= left.maxX`), wait first
            // before falling back; once the settle budget expires, restore cached geometry or fall back cleanly
            // to a floating top pill clearing `safeTop` rather than failing Face Unlock indefinitely.
            if allowFallbackAfterWait {
                if let cached = cachedNotch, cached.cutoutWidth > 0, cached.cutoutWidth <= maxCutoutWidth {
                    return .success((makeMetricsFromCachedCutout(cached, screenFrame: frame, backingScaleFactor: scale), nil))
                }
                let pillTopInset = max(10.0, (safeTop - 34.0) * 0.5)
                let metrics = makeFloatingPillMetrics(
                    screenFrame: frame,
                    backingScaleFactor: scale,
                    topInset: pillTopInset,
                    menuBarClearanceHeight: safeTop
                )
                return .success((metrics, nil))
            }
            return .failure(IslandPresentationFailure(
                category: .geometry,
                code: .geometryMissingAuxiliaryAreas,
                detail: "safeTop=\(String(format: "%.1f", Double(safeTop))) hasAuxLeft=\(auxLeft != nil) hasAuxRight=\(auxRight != nil) frame=\(Int(frame.width.rounded()))x\(Int(frame.height.rounded()))"
            ))
        }

        // 3. Known built-in cutout display momentarily reporting `safeAreaInsets.top == 0` during display wake/lock
        // or Fast User Switching handover: wait for live insets first, and only fall back to the exact cached
        // cutout geometry for this display ID if the caller's wait budget has expired.
        if isKnownNotchedDisplay {
            if allowFallbackAfterWait,
               let cached = cachedNotch,
               cached.cutoutWidth > 0,
               cached.cutoutWidth <= maxCutoutWidth {
                return .success((makeMetricsFromCachedCutout(cached, screenFrame: frame, backingScaleFactor: scale), nil))
            }
            return .failure(IslandPresentationFailure(
                category: .geometry,
                code: .geometryTransientSafeAreaTimeout,
                detail: "safeTop=0 knownNotched=true hasCache=\(cachedNotch != nil) frame=\(Int(frame.width.rounded()))x\(Int(frame.height.rounded()))"
            ))
        }

        // 4. External / non-notch display.
        return .success((
            makeFloatingPillMetrics(
                screenFrame: frame,
                backingScaleFactor: scale
            ),
            nil
        ))
    }

    /// Strict lock-screen geometry resolver: returns `nil` whenever display / notch geometry is
    /// unavailable or mid-transition so callers defer presentation rather than showing a drifting placeholder frame.
    @MainActor
    static func resolveValidated(
        for screen: NSScreen? = nil,
        allowCachedNotchFallback: Bool = false
    ) -> LockScreenIslandMetrics? {
        try? resolveValidatedWithDiagnostics(
            for: screen,
            allowCachedNotchFallback: allowCachedNotchFallback
        ).get()
    }

    @MainActor
    static func inspectDisplayGeometry(for screen: NSScreen) -> DisplayGeometryDiagnostic {
        let safeTop = screen.safeAreaInsets.top
        let auxLeft = screen.auxiliaryTopLeftArea
        let auxRight = screen.auxiliaryTopRightArea
        let auxW: Double? = {
            guard let left = auxLeft, let right = auxRight, right.minX > left.maxX else { return nil }
            return Double(right.minX - left.maxX)
        }()
        let centerHUD = queryCenterHUDFrames(on: screen)
        let did = displayID(of: screen)
        let result = resolveValidatedFromInputs(
            screenFrame: screen.frame,
            backingScaleFactor: screen.backingScaleFactor,
            safeAreaTop: safeTop,
            auxLeft: auxLeft,
            auxRight: auxRight,
            centerHUD: centerHUD,
            isKnownNotchedDisplay: did.map { knownNotchedDisplayIDs.contains($0) } ?? false,
            cachedNotch: did.flatMap { lastValidatedNotchGeometryByDisplayID[$0] },
            allowFallbackAfterWait: false
        )
        switch result {
        case .success(let resolved):
            return DisplayGeometryDiagnostic(
                safeAreaTop: Double(safeTop),
                auxiliaryCutoutWidth: auxW,
                centerHUDDefaultFrame: centerHUD.defaultFrame,
                centerHUDMinimalFrame: centerHUD.minimalFrame,
                centerHUDHardwareFrame: centerHUD.hardwareFrame,
                resolvedAnchorMode: resolved.metrics.anchorMode,
                failureCode: nil
            )
        case .failure(let error):
            return DisplayGeometryDiagnostic(
                safeAreaTop: Double(safeTop),
                auxiliaryCutoutWidth: auxW,
                centerHUDDefaultFrame: centerHUD.defaultFrame,
                centerHUDMinimalFrame: centerHUD.minimalFrame,
                centerHUDHardwareFrame: centerHUD.hardwareFrame,
                resolvedAnchorMode: nil,
                failureCode: error.code
            )
        }
    }

    @MainActor
    static func resolve(for screen: NSScreen?) -> LockScreenIslandMetrics {
        if let validated = resolveValidated(for: screen, allowCachedNotchFallback: true) {
            return validated
        }
        let target = preferredTargetScreen(explicit: screen)
        let frame = target?.frame ?? CGRect(x: 0, y: 0, width: 1470, height: 956)
        let scale = target?.backingScaleFactor ?? 2.0
        let safeTop = target?.safeAreaInsets.top ?? 0
        let auxLeft = target?.auxiliaryTopLeftArea
        let auxRight = target?.auxiliaryTopRightArea

        if safeTop > 0, let left = auxLeft, let right = auxRight, right.minX > left.maxX {
            let notchW = right.minX - left.maxX
            let anchorCenterX = (left.maxX + right.minX) * 0.5
            return makePhysicalNotchMetrics(
                screenFrame: frame,
                backingScaleFactor: scale,
                notchWidth: max(28.0, notchW),
                notchHeight: safeTop,
                anchorCenterX: anchorCenterX
            )
        } else {
            return makeFloatingPillMetrics(
                screenFrame: frame,
                backingScaleFactor: scale,
                menuBarClearanceHeight: safeTop
            )
        }
    }

    @MainActor
    private static func hasHardwareCutoutOrCenterHUD(_ screen: NSScreen) -> Bool {
        if queryCenterHUDFrames(on: screen).hasAnyFrame {
            return true
        }
        guard screen.safeAreaInsets.top > 0,
              let left = screen.auxiliaryTopLeftArea,
              let right = screen.auxiliaryTopRightArea,
              right.minX > left.maxX else {
            return false
        }
        let cutoutW = right.minX - left.maxX
        return cutoutW > 0.0 && cutoutW <= screen.frame.width * 0.5
    }

    /// Verifies that an Objective-C method type encoding returns `CGRect` / `NSRect` before
    /// casting its resolved `IMP` to `(AnyObject, Selector) -> NSRect`.
    nonisolated static func isRectReturningTypeEncoding(_ encoding: String) -> Bool {
        encoding.hasPrefix("{CGRect=")
    }

    /// Safely queries optional macOS 27+ `NSScreen` Center HUD (Dynamic Island) frames when exposed by AppKit.
    /// Calls the resolved method `IMP` directly through a typed `@convention(c) (AnyObject, Selector) -> NSRect`
    /// pointer after verifying `method_getTypeEncoding` starts with `"{CGRect="`. Direct `IMP` invocation
    /// is ABI-correct on both `arm64` and `x86_64` (the compiler emits the hidden `sret` return convention
    /// automatically, avoiding `objc_msgSend_stret`), and returned rects are validated for finiteness,
    /// non-empty bounds, and intersection with `screen.frame`.
    @MainActor
    static func queryCenterHUDFrames(on screen: NSScreen) -> CenterHUDDisplayFrames {
        func readOptionalRect(selectorName: String) -> CGRect? {
            let sel = NSSelectorFromString(selectorName)
            guard screen.responds(to: sel),
                  let cls: AnyClass = object_getClass(screen),
                  let method = class_getInstanceMethod(cls, sel),
                  let rawEncoding = method_getTypeEncoding(method),
                  isRectReturningTypeEncoding(String(cString: rawEncoding)) else {
                return nil
            }
            typealias RectGetter = @convention(c) (AnyObject, Selector) -> NSRect
            let imp = unsafeBitCast(method_getImplementation(method), to: RectGetter.self)
            let rect = imp(screen, sel)
            guard rect.origin.x.isFinite, rect.origin.y.isFinite,
                  rect.size.width.isFinite, rect.size.height.isFinite,
                  rect.size.width > 0.5, rect.size.height > 0.5,
                  rect.size.width <= screen.frame.width * 0.5,
                  screen.frame.intersects(rect) else {
                return nil
            }
            return rect
        }

        return CenterHUDDisplayFrames(
            defaultFrame: readOptionalRect(selectorName: "_centerHUDDefaultFrame"),
            minimalFrame: readOptionalRect(selectorName: "_centerHUDMinimalObstructionFrame"),
            hardwareFrame: readOptionalRect(selectorName: "_centerHUDHardwareFrame")
        )
    }

    private static func makeMetricsFromCachedCutout(
        _ cached: CachedDisplayCutout,
        screenFrame frame: CGRect,
        backingScaleFactor scale: CGFloat
    ) -> LockScreenIslandMetrics {
        let centerX = frame.minX + frame.width * cached.centerOffsetRatio
        if cached.anchorMode == .floatingTopPill && cached.topEdgeInset >= 1.0 {
            return makeDynamicIslandMetrics(
                screenFrame: frame,
                backingScaleFactor: scale,
                cutoutWidth: cached.cutoutWidth,
                retractedWidth: cached.retractedWidth,
                retractedHeight: cached.retractedHeight,
                topEdgeInset: cached.topEdgeInset,
                safeAreaTop: cached.safeAreaTop,
                anchorCenterX: centerX
            )
        }
        return makePhysicalNotchMetrics(
            screenFrame: frame,
            backingScaleFactor: scale,
            notchWidth: cached.cutoutWidth,
            notchHeight: cached.cutoutHeight,
            anchorCenterX: centerX
        )
    }

    @MainActor
    private static func displayID(of screen: NSScreen) -> CGDirectDisplayID? {
        guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return nil
        }
        return CGDirectDisplayID(num.uint32Value)
    }

    /// Reference MacBook notch metrics (`1470x956@2x`, `179x32` notch -> `253x32` lock pill) for tests & offscreen renders.
    static var referenceNotchedMacBook: LockScreenIslandMetrics {
        makePhysicalNotchMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1470, height: 956),
            backingScaleFactor: 2.0,
            notchWidth: 179.0,
            notchHeight: 32.0,
            anchorCenterX: 735.0
        )
    }

    /// Reference external non-notch display metrics (`1920x1080@2x`) for fallback verification.
    static var referenceExternalDisplay: LockScreenIslandMetrics {
        makeFloatingPillMetrics(
            screenFrame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
            backingScaleFactor: 2.0
        )
    }

    /// Formula-based physical notch metrics (Reports 66 & 67 final spec):
    /// - Rest / Collapsed : `notchW x notchH` (`179 x 32`), `rTop = 5.0 * hScale` (`topExt = 7.643 pt/side`), `rBot = 10.0 * hScale` (`curv = 20.85 pt`).
    /// - Lock pill        : `(notchW + 74) x notchH` (`253 x 32`), `rTop = 8.0 * hScale` (`topExt = 12.229 pt/side`), `rBot = 11.5 * hScale` (`curv = 23.98 pt`).
    /// - Expanded         : `(notchW + 166) x (notchH + 143)` (`345 x 175`).
    static func makePhysicalNotchMetrics(
        screenFrame: CGRect,
        backingScaleFactor: CGFloat,
        notchWidth: CGFloat,
        notchHeight: CGFloat,
        anchorCenterX: CGFloat
    ) -> LockScreenIslandMetrics {
        let hScale = max(0.75, notchHeight / 32.0)

        // Lock pill body width adds exactly 74 pt symmetrically (`37.0 pt` wing per side, Report 66 §4 C1).
        let lockPillExtraWidth: CGFloat = 74.0
        let lockBodyW = notchWidth + lockPillExtraWidth
        let lockWingW = lockPillExtraWidth * 0.5 // 37.0 pt per side

        // Exact Apple continuous-corner radii verified against `lock_rest_tag.ndjson` & `radius3_lock_rest.tsv`:
        let collapsedTopR = 5.0 * hScale
        let collapsedBottomR = 10.0 * hScale
        let lockTopR = 8.0 * hScale
        let lockBottomR = 11.5 * hScale

        // Left lock glyph: runtime bounds `10 x 14 pt` (Report 67 §9) inside `16 x 16 pt` direct parent slot.
        // Leading inset keeps the visual white ink pinned cleanly inside the `37.0 pt` left wing.
        let lockGlyphBounds = CGSize(width: 10.0, height: 14.0)
        let lockSlotSize = CGSize(width: 16.0, height: 16.0)
        let lockLeftInset: CGFloat = 10.0

        // Right biometric glyph: circular `UniformCubicBSpline` face ring and `touch_ID_animation.ca`,
        // optically balanced with the padlock inside the `37.0 pt` right wing (`9.0 pt` symmetric margin).
        let glyphSize: CGFloat = 19.0
        let rightInset: CGFloat = max(7.5, (lockWingW - glyphSize) * 0.5)

        // Standard lock-screen panel window frame: centered precisely on `anchorCenterX` with even width
        // so `panelWindowFrame.midX == anchorCenterX` with ZERO half-point offset, and height <= 96 pt.
        let topShoulderExtent = AlcoveIslandShape.continuousExtentFactor * lockTopR
        let horizPad: CGFloat = 64.0
        let bottomPad: CGFloat = 60.0

        let rawWinW = ceil(lockBodyW + topShoulderExtent * 2.0 + horizPad * 2.0)
        let winW = rawWinW.truncatingRemainder(dividingBy: 2.0) == 0 ? rawWinW : rawWinW + 1.0
        let winH = ceil(notchHeight + bottomPad)
        let pixelScale = max(1.0, backingScaleFactor)
        let winX = round((anchorCenterX - winW * 0.5) * pixelScale) / pixelScale
        let winY = screenFrame.maxY - winH

        return LockScreenIslandMetrics(
            anchorMode: .physicalNotch,
            screenFrame: screenFrame,
            backingScaleFactor: backingScaleFactor,
            centerCutoutWidth: notchWidth,
            notchHeight: notchHeight,
            topEdgeInset: 0.0,
            lockPillExtraWidth: lockPillExtraWidth,
            retractedBodyWidth: notchWidth,
            retractedHeight: notchHeight,
            retractedBottomCornerRadius: collapsedBottomR,
            retractedEarRadius: collapsedTopR,
            expandedBodyWidth: lockBodyW,
            expandedHeight: notchHeight,
            expandedWingWidth: lockWingW,
            expandedBottomCornerRadius: lockBottomR,
            expandedEarRadius: lockTopR,
            lockGlyphBounds: lockGlyphBounds,
            lockIconSize: lockSlotSize,
            lockLeftInset: lockLeftInset,
            biometricGlyphSize: glyphSize,
            biometricRightInset: rightInset,
            panelWindowFrame: CGRect(x: winX, y: winY, width: winW, height: winH)
        )
    }

    /// Detached Dynamic Island ("Center HUD") floating capsule anchored around the hardware cutout.
    static func makeDynamicIslandMetrics(
        screenFrame: CGRect,
        backingScaleFactor: CGFloat,
        cutoutWidth: CGFloat,
        retractedWidth: CGFloat,
        retractedHeight: CGFloat,
        topEdgeInset: CGFloat,
        safeAreaTop: CGFloat,
        anchorCenterX: CGFloat
    ) -> LockScreenIslandMetrics {
        let expandedWing: CGFloat = 37.0
        let expandedBodyW = cutoutWidth + expandedWing * 2.0
        let expandedH = max(28.0, retractedHeight)
        let retractedBodyW = max(28.0, min(expandedBodyW, retractedWidth))
        let retractedH = max(14.0, retractedHeight)

        let lockGlyphBounds = CGSize(width: 10.0, height: 14.0)
        let lockSlotSize = CGSize(width: 16.0, height: 16.0)
        let lockLeftInset: CGFloat = 10.0
        let glyphSize: CGFloat = 19.0
        let rightInset: CGFloat = max(7.5, (expandedWing - glyphSize) * 0.5)

        let horizPad: CGFloat = 48.0
        let bottomPad: CGFloat = 48.0
        let rawWinW = ceil(expandedBodyW + horizPad * 2.0)
        let winW = rawWinW.truncatingRemainder(dividingBy: 2.0) == 0 ? rawWinW : rawWinW + 1.0
        let winH = ceil(topEdgeInset + expandedH + bottomPad)
        let pixelScale = max(1.0, backingScaleFactor)
        let winX = round((anchorCenterX - winW * 0.5) * pixelScale) / pixelScale
        let winY = screenFrame.maxY - winH

        return LockScreenIslandMetrics(
            anchorMode: .floatingTopPill,
            screenFrame: screenFrame,
            backingScaleFactor: backingScaleFactor,
            centerCutoutWidth: cutoutWidth,
            notchHeight: max(0.0, safeAreaTop),
            topEdgeInset: topEdgeInset,
            lockPillExtraWidth: max(0.0, expandedBodyW - retractedBodyW),
            retractedBodyWidth: retractedBodyW,
            retractedHeight: retractedH,
            retractedBottomCornerRadius: retractedH * 0.5,
            retractedEarRadius: 0.0,
            expandedBodyWidth: expandedBodyW,
            expandedHeight: expandedH,
            expandedWingWidth: expandedWing,
            expandedBottomCornerRadius: expandedH * 0.5,
            expandedEarRadius: 0.0,
            lockGlyphBounds: lockGlyphBounds,
            lockIconSize: lockSlotSize,
            lockLeftInset: lockLeftInset,
            biometricGlyphSize: glyphSize,
            biometricRightInset: rightInset,
            panelWindowFrame: CGRect(x: winX, y: winY, width: winW, height: winH)
        )
    }

    /// External non-notch display fallback (also used as safe fallback for full-width top safe areas without auxiliary rects).
    private static func makeFloatingPillMetrics(
        screenFrame: CGRect,
        backingScaleFactor: CGFloat,
        topInset: CGFloat = 10.0,
        menuBarClearanceHeight: CGFloat = 0.0
    ) -> LockScreenIslandMetrics {
        let spacerW: CGFloat = 24.0
        let expandedWing: CGFloat = 40.0

        let expandedBodyW = spacerW + expandedWing * 2.0
        let expandedH: CGFloat = 34.0

        let horizPad: CGFloat = 48.0
        let bottomPad: CGFloat = 48.0

        let winW = ceil(expandedBodyW + horizPad * 2.0)
        let winH = ceil(topInset + expandedH + bottomPad)
        let winX = round(screenFrame.midX - winW * 0.5)
        let winY = screenFrame.maxY - winH

        let panelRect = CGRect(x: winX, y: winY, width: winW, height: winH)

        return LockScreenIslandMetrics(
            anchorMode: .floatingTopPill,
            screenFrame: screenFrame,
            backingScaleFactor: backingScaleFactor,
            centerCutoutWidth: spacerW,
            notchHeight: max(0.0, menuBarClearanceHeight),
            topEdgeInset: topInset,
            lockPillExtraWidth: expandedBodyW - 56.0,
            retractedBodyWidth: 56.0,
            retractedHeight: 14.0,
            retractedBottomCornerRadius: 7.0,
            retractedEarRadius: 0.0,
            expandedBodyWidth: expandedBodyW,
            expandedHeight: expandedH,
            expandedWingWidth: expandedWing,
            expandedBottomCornerRadius: expandedH * 0.5,
            expandedEarRadius: 0.0,
            lockGlyphBounds: CGSize(width: 10.0, height: 14.0),
            lockIconSize: CGSize(width: 16.0, height: 16.0),
            lockLeftInset: 10.0,
            biometricGlyphSize: 18.5,
            biometricRightInset: 10.5,
            panelWindowFrame: panelRect
        )
    }
}

// MARK: - Continuous-Curvature Silhouette Shape

/// Exact single-path Apple continuous-curvature (`kCACornerCurveContinuous`) notch island silhouette:
/// - Top concave shoulders: inverted 3-cubic Apple continuous corners flaring smoothly into `y = 0`
///   to seamlessly cover the bezel seam (`rTop = 5.0 -> 7.643 pt/side` rest; `rTop = 8.0 -> 12.229 pt/side` lock pill).
/// - Bottom convex corners: exact 3-cubic Apple continuous corners (`RoundedRectangle(style: .continuous)`
///   control-point ratios: `rBot = 10.0 -> curvature 20.85 pt` rest; `rBot = 11.5 -> curvature 23.98 pt` lock pill),
///   zero circular arcs, derived directly from the single progress path.
nonisolated struct AlcoveIslandShape: Shape {
    var bodyWidth: CGFloat
    var height: CGFloat
    var topShoulderRadius: CGFloat
    var bottomCornerRadius: CGFloat

    /// Exact Apple `kCACornerCurveContinuous` 3-cubic-Bezier normalized coefficients
    /// (verified against `lock_rest_tag.ndjson` & `radius3_lock_rest.tsv` to <= 0.01 pt).
    nonisolated static let continuousExtentFactor: CGFloat = 1.528665
    nonisolated private static let kC1: CGFloat = 1.088490
    nonisolated private static let kC2: CGFloat = 0.868407
    nonisolated private static let kP1Minor: CGFloat = 0.074911
    nonisolated private static let kP1Major: CGFloat = 0.631494
    nonisolated private static let kMidNear: CGFloat = 0.169060
    nonisolated private static let kMidFar: CGFloat = 0.372824

    /// Analytical midpoint curvature radius (`1/kappa` averaged across the 3 bottom-corner cubics, matching `radius3.py`).
    nonisolated static func bottomCornerMidpointCurvatureRadius(forCornerRadius r: CGFloat) -> (mean: Double, max: Double) {
        func cubicMidRadius(_ p0: (Double, Double), _ p1: (Double, Double), _ p2: (Double, Double), _ p3: (Double, Double)) -> Double {
            let x1 = 0.75 * (p1.0 - p0.0) + 1.5 * (p2.0 - p1.0) + 0.75 * (p3.0 - p2.0)
            let y1 = 0.75 * (p1.1 - p0.1) + 1.5 * (p2.1 - p1.1) + 0.75 * (p3.1 - p2.1)
            let x2 = 3.0 * (p2.0 - 2.0 * p1.0 + p0.0) + 3.0 * (p3.0 - 2.0 * p2.0 + p1.0)
            let y2 = 3.0 * (p2.1 - 2.0 * p1.1 + p0.1) + 3.0 * (p3.1 - 2.0 * p2.1 + p1.1)
            let denom = pow(x1 * x1 + y1 * y1, 1.5)
            guard denom > 1e-12 else { return 0.0 }
            let kappa = abs(x1 * y2 - y1 * x2) / denom
            return kappa > 1e-12 ? (1.0 / kappa) : 0.0
        }
        let scale = Double(r)
        let ext = Double(continuousExtentFactor)
        let c1 = Double(kC1), c2 = Double(kC2)
        let pm = Double(kP1Minor), pM = Double(kP1Major)
        let mn = Double(kMidNear), mF = Double(kMidFar)

        let r1 = cubicMidRadius((ext, 0), (c1, 0), (c2, 0), (pM, pm)) * scale
        let r2 = cubicMidRadius((pM, pm), (mF, mn), (mn, mF), (pm, pM)) * scale
        let r3 = cubicMidRadius((pm, pM), (0, c2), (0, c1), (0, ext)) * scale
        return ((r1 + r2 + r3) / 3.0, max(r1, max(r2, r3)))
    }

    var animatableData: AnimatablePair<AnimatablePair<CGFloat, CGFloat>, AnimatablePair<CGFloat, CGFloat>> {
        get {
            AnimatablePair(
                AnimatablePair(bodyWidth, height),
                AnimatablePair(topShoulderRadius, bottomCornerRadius)
            )
        }
        set {
            bodyWidth = newValue.first.first
            height = newValue.first.second
            topShoulderRadius = newValue.second.first
            bottomCornerRadius = newValue.second.second
        }
    }

    func path(in rect: CGRect) -> Path {
        let clampedH = max(2.0, min(height, rect.height))
        let ext = Self.continuousExtentFactor

        // Clamp top & bottom continuous corner extents only if curves would overlap vertically.
        // At rest (rTop=5, rBot=10 -> 22.93 <= 32) and lock (rTop=8, rBot=11.5 -> 29.81 <= 32),
        // zero clamping occurs and control points match Alcove's CAShapeLayer 1:1.
        var rTop = max(0.0, topShoulderRadius)
        var rBot = max(0.0, bottomCornerRadius)
        let totalVerticalExtent = (rTop + rBot) * ext
        if totalVerticalExtent > clampedH && totalVerticalExtent > 0.001 {
            let scale = clampedH / totalVerticalExtent
            rTop *= scale
            rBot *= scale
        }

        let maxBody = max(4.0, rect.width - rTop * ext * 2.0)
        let clampedBody = max(4.0, min(bodyWidth, maxBody))
        if rBot * ext * 2.0 > clampedBody {
            rBot = clampedBody / (ext * 2.0)
        }

        let centerX = rect.midX
        let leftWall = centerX - clampedBody * 0.5
        let rightWall = centerX + clampedBody * 0.5
        let topY = rect.minY
        let bottomY = topY + clampedH

        let topExt = rTop * ext
        let botExt = rBot * ext

        var path = Path()

        // 1. Start at top-left outer tangent point of the concave top shoulder (flush with y = 0).
        path.move(to: CGPoint(x: leftWall - topExt, y: topY))

        // 2. Concave top-left continuous shoulder: curves from `(leftWall - topExt, topY)` down to `(leftWall, topY + topExt)`.
        if rTop > 0.01 {
            path.addCurve(
                to: CGPoint(x: leftWall - Self.kP1Major * rTop, y: topY + Self.kP1Minor * rTop),
                control1: CGPoint(x: leftWall - Self.kC1 * rTop, y: topY),
                control2: CGPoint(x: leftWall - Self.kC2 * rTop, y: topY)
            )
            path.addCurve(
                to: CGPoint(x: leftWall - Self.kP1Minor * rTop, y: topY + Self.kP1Major * rTop),
                control1: CGPoint(x: leftWall - Self.kMidFar * rTop, y: topY + Self.kMidNear * rTop),
                control2: CGPoint(x: leftWall - Self.kMidNear * rTop, y: topY + Self.kMidFar * rTop)
            )
            path.addCurve(
                to: CGPoint(x: leftWall, y: topY + topExt),
                control1: CGPoint(x: leftWall, y: topY + Self.kC2 * rTop),
                control2: CGPoint(x: leftWall, y: topY + Self.kC1 * rTop)
            )
        }

        // 3. Left vertical wall down to start of bottom-left continuous corner.
        path.addLine(to: CGPoint(x: leftWall, y: bottomY - botExt))

        // 4. Convex bottom-left Apple continuous corner: `(leftWall, bottomY - botExt)` -> `(leftWall + botExt, bottomY)`.
        if rBot > 0.01 {
            path.addCurve(
                to: CGPoint(x: leftWall + Self.kP1Minor * rBot, y: bottomY - Self.kP1Major * rBot),
                control1: CGPoint(x: leftWall, y: bottomY - Self.kC1 * rBot),
                control2: CGPoint(x: leftWall, y: bottomY - Self.kC2 * rBot)
            )
            path.addCurve(
                to: CGPoint(x: leftWall + Self.kP1Major * rBot, y: bottomY - Self.kP1Minor * rBot),
                control1: CGPoint(x: leftWall + Self.kMidNear * rBot, y: bottomY - Self.kMidFar * rBot),
                control2: CGPoint(x: leftWall + Self.kMidFar * rBot, y: bottomY - Self.kMidNear * rBot)
            )
            path.addCurve(
                to: CGPoint(x: leftWall + botExt, y: bottomY),
                control1: CGPoint(x: leftWall + Self.kC2 * rBot, y: bottomY),
                control2: CGPoint(x: leftWall + Self.kC1 * rBot, y: bottomY)
            )
        }

        // 5. Bottom straight edge.
        path.addLine(to: CGPoint(x: rightWall - botExt, y: bottomY))

        // 6. Convex bottom-right Apple continuous corner: `(rightWall - botExt, bottomY)` -> `(rightWall, bottomY - botExt)`.
        if rBot > 0.01 {
            path.addCurve(
                to: CGPoint(x: rightWall - Self.kP1Major * rBot, y: bottomY - Self.kP1Minor * rBot),
                control1: CGPoint(x: rightWall - Self.kC1 * rBot, y: bottomY),
                control2: CGPoint(x: rightWall - Self.kC2 * rBot, y: bottomY)
            )
            path.addCurve(
                to: CGPoint(x: rightWall - Self.kP1Minor * rBot, y: bottomY - Self.kP1Major * rBot),
                control1: CGPoint(x: rightWall - Self.kMidFar * rBot, y: bottomY - Self.kMidNear * rBot),
                control2: CGPoint(x: rightWall - Self.kMidNear * rBot, y: bottomY - Self.kMidFar * rBot)
            )
            path.addCurve(
                to: CGPoint(x: rightWall, y: bottomY - botExt),
                control1: CGPoint(x: rightWall, y: bottomY - Self.kC2 * rBot),
                control2: CGPoint(x: rightWall, y: bottomY - Self.kC1 * rBot)
            )
        }

        // 7. Right vertical wall up to start of concave top-right continuous shoulder.
        path.addLine(to: CGPoint(x: rightWall, y: topY + topExt))

        // 8. Concave top-right continuous shoulder: `(rightWall, topY + topExt)` -> `(rightWall + topExt, topY)`.
        if rTop > 0.01 {
            path.addCurve(
                to: CGPoint(x: rightWall + Self.kP1Minor * rTop, y: topY + Self.kP1Major * rTop),
                control1: CGPoint(x: rightWall, y: topY + Self.kC1 * rTop),
                control2: CGPoint(x: rightWall, y: topY + Self.kC2 * rTop)
            )
            path.addCurve(
                to: CGPoint(x: rightWall + Self.kP1Major * rTop, y: topY + Self.kP1Minor * rTop),
                control1: CGPoint(x: rightWall + Self.kMidNear * rTop, y: topY + Self.kMidFar * rTop),
                control2: CGPoint(x: rightWall + Self.kMidFar * rTop, y: topY + Self.kMidNear * rTop)
            )
            path.addCurve(
                to: CGPoint(x: rightWall + topExt, y: topY),
                control1: CGPoint(x: rightWall + Self.kC2 * rTop, y: topY),
                control2: CGPoint(x: rightWall + Self.kC1 * rTop, y: topY)
            )
        }

        path.closeSubpath()
        return path
    }
}
