//
//  LockScreenIslandViews.swift
//  RecognizeMe
//
//  Dual-layer SwiftUI presentation views for the Lock-Screen Notch Island:
//    - `LockScreenIslandBackdropView` (`CGShieldingWindowLevel()` = 2147483628):
//      Pure opaque `#000000` `AlcoveIslandShape` (continuous bottom corners + concave top
//      shoulders, zero stroke/outline) with drop shadow. Expands and collapses purely horizontally
//      (`height` constant = `notchHeight = 32 pt`) with critically damped `.spring(response: 0.35, dampingFraction: 1.0)`.
//    - `LockScreenIslandForegroundView` (`CGShieldingWindowLevel() + 1` = 2147483629):
//      Independent per-element opacity/scale animations: left lock symbol (`12 pt` left inset,
//      vertically centered) + right `BiometricGlyphCAStageView` (vertically centered and
//      baseline-aligned with the lock icon), supporting failure shake and `5.5 s` carousel.
//    - `LockScreenIslandCompositeView`: combined view for deterministic offscreen verification renders.
//

import CoreGraphics
import SwiftUI

// MARK: - Presentation State & Container Morphology

nonisolated enum LockScreenIslandState: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Completely hidden / collapsed (unlocked desktop or pre-lock).
    case hidden
    /// Lock screen standby (view state 0 -> t=0, radius `0.5210`, rings stationary).
    case idle
    /// Actively scanning face (view state 1 / Reticles -> t=1, radius `0.9436`, rings STRICTLY stationary).
    case authenticating
    /// Post-match authorization processing (view state 2 / Spinner -> t=3 dual-ring 3D or t=4 coplanar).
    case spinner
    /// Transition / convergence (view state 5 -> t=4 `coplanar<false>`, Z-axis `1000 ms`).
    case converging
    /// Match succeeded (view state 3 -> t=5, immediate ring stop + checkmark + `unlock.caf` + `0.55 s` horizontal retract).
    case success
    /// Match failed (view state 4 -> t=0, immediate ring stop + silent horizontal shake, `0.5 s` fallback).
    case failure
    /// Post-failure dual-biometric carousel: 5.50 s Face <-> Fingerprint loop.
    case carousel
    /// Finishing / tail state (view state 6/7 -> t=5/6; runs one-shot `coplanar<true>` ≤1000 ms if exiting coplanar).
    case finishing
    /// Max failures / timeout yield: pure horizontal retract flush into notch, leaving password box untouched.
    case yielded
}

/// Container silhouette target driven independently of inner glyph opacity/scale.
nonisolated enum LockScreenContainerMorphState: String, Equatable, Hashable, Sendable {
    /// Exact system notch silhouette (`179 x 32`, top shoulder `185`, zero shadow).
    case collapsed
    /// Active lock-screen pill (`252 x 32`, top shoulder `264`, calibrated drop shadow).
    case lockPill
}

/// Optional deterministic trajectory override used by 60 fps offscreen verification harness
/// to inspect container expansion/collapse and independent icon reveal/dismiss frame-by-frame.
nonisolated struct DeterministicAlcoveTrajectoryFrame: Equatable, Sendable {
    /// Continuous container morph progress `0.0` (collapsed `179x32`) ... `1.0` (lock pill `252x32`).
    let containerProgress: CGFloat
    /// Independent per-element icon opacity `0.0 ... 1.0`.
    let contentOpacity: Double
    /// Independent per-element icon scale (`0.82 ... 1.0`).
    let contentScale: CGFloat
    /// Shadow opacity factor `0.0 ... 1.0`.
    let shadowFactor: Double
}

/// Observable presentation model driving both primary & companion panels in lockstep.
@MainActor
@Observable
final class LockScreenIslandViewModel {
    var state: LockScreenIslandState = .hidden
    var metrics: LockScreenIslandMetrics = .referenceNotchedMacBook

    /// Independent container morphology (animates purely horizontally with `0.35 / 1.0` critically damped spring).
    var containerMorphState: LockScreenContainerMorphState = .collapsed
    /// Independent foreground icon visibility (enters at ~90% pill width over `~0.30 s`; hides in `1–2 frames` on unlock).
    var contentVisible: Bool = false
    /// Active animation curve for the current content reveal/dismiss transition (independent of container spring).
    var contentAnimation: Animation? = LockScreenIslandViewModel.contentEntrySpring
    /// Active animation curve for the current container morph (0.35/1.0 horizontal expand/retract, or 0.28s inter-state).
    var containerAnimation: Animation? = LockScreenIslandViewModel.horizontalMorphSpring

    /// Incremented each time a failure shake should fire on the glyph backing layer.
    var shakeNonce: UInt64 = 0
    /// Selected glyph style (`0...9`; defaults to `style = 0` -> `speed0` + 4-stop color band).
    var glyphStyle: LAUIGlyphStyle = .recognizeMeDefault
    /// Optional Reduce Motion / Reduce Transparency override (`nil` reads system accessibility setting).
    var reduceBlurOverride: Bool? = nil
    /// Optional subtle diagnostic tag (e.g., `"SPACE=400"`, `nil` in production).
    var diagnosticBadgeText: String? = nil
    /// Non-nil overrides live timers for deterministic 60 fps offscreen verification rendering.
    var deterministicTime: TimeInterval? = nil
    /// Optional stateful `LAUIDualRingAnimator` supplied by the verification harness for continuous
    /// multi-state 60 fps transition captures (nil in production).
    var deterministicAnimator: LAUIDualRingAnimator? = nil
    /// Optional explicit frame override for deterministic trajectory verification (nil uses discrete `containerMorphState`).
    var deterministicTrajectory: DeterministicAlcoveTrajectoryFrame? = nil
    /// Callback forwarding newly constructed shake animations for unit inspection.
    var onShakeApplied: ((BuiltLAUIShakeAnimation) -> Void)? = nil

    // MARK: - Transition Springs

    /// Primary horizontal expand & retract spring: critically damped `response: 0.35, dampingFraction: 1.0`
    /// (~0.55 s monotonic, zero overshoot).
    static let horizontalMorphSpring: Animation = .spring(
        response: AlcoveIslandTiming.primarySpringResponse,
        dampingFraction: AlcoveIslandTiming.primarySpringDampingFraction,
        blendDuration: 0.0
    )

    /// Foreground content fade/scale-in spring (`~0.30 s` settle starting at ~90% width).
    static let contentEntrySpring: Animation = .spring(
        response: AlcoveIslandTiming.contentEntrySpringResponse,
        dampingFraction: 1.0,
        blendDuration: 0.0
    )

    /// Unlock icon fast dismiss (`1–2 frames <= 33 ms`).
    static let contentDismissFast: Animation = .linear(
        duration: AlcoveIslandTiming.unlockContentDismissSeconds
    )

    /// Convenience alias preserved for callers referencing the primary morph curve.
    static let morphSpring: Animation = horizontalMorphSpring

    // MARK: - Derived Properties

    var isExpanded: Bool {
        switch state {
        case .idle, .authenticating, .spinner, .converging, .success, .failure, .carousel, .finishing:
            return true
        case .hidden, .yielded:
            return false
        }
    }

    var isRetracted: Bool {
        state == .hidden || state == .yielded
    }

    var isLockUnlocked: Bool {
        state == .success || state == .finishing
    }

    var iconsVisible: Bool {
        if let traj = deterministicTrajectory {
            return traj.contentOpacity > 0.001
        }
        if deterministicTime != nil {
            return !isRetracted
        }
        return contentVisible
    }

    var biometricStageMode: BiometricStageMode {
        switch state {
        case .hidden, .yielded: return .hidden
        case .idle: return .idleBreathing
        case .authenticating: return .authenticating
        case .spinner: return .spinner
        case .converging: return .converging
        case .success: return .success
        case .failure: return .failure
        case .carousel: return .carousel
        case .finishing: return .finishing
        }
    }

    /// Continuous container interpolation factor `0` (collapsed) ... `1` (lock pill).
    var resolvedContainerProgress: CGFloat {
        if let traj = deterministicTrajectory {
            return max(0.0, min(1.0, traj.containerProgress))
        }
        if deterministicTime != nil {
            return isRetracted ? 0.0 : 1.0
        }
        return containerMorphState == .lockPill ? 1.0 : 0.0
    }

    var resolvedContentOpacity: Double {
        if let traj = deterministicTrajectory {
            return max(0.0, min(1.0, traj.contentOpacity))
        }
        if deterministicTime != nil {
            return isRetracted ? 0.0 : 1.0
        }
        return contentVisible ? 1.0 : 0.0
    }

    var resolvedContentScale: CGFloat {
        if let traj = deterministicTrajectory {
            return traj.contentScale
        }
        if deterministicTime != nil {
            return isRetracted ? AlcoveIslandTiming.contentHiddenScale : 1.0
        }
        return contentVisible ? 1.0 : AlcoveIslandTiming.contentHiddenScale
    }

    var resolvedShadowFactor: Double {
        if let traj = deterministicTrajectory {
            return max(0.0, min(1.0, traj.shadowFactor))
        }
        return Double(resolvedContainerProgress)
    }

    var targetBodyWidth: CGFloat {
        let p = resolvedContainerProgress
        return metrics.retractedBodyWidth + (metrics.expandedBodyWidth - metrics.retractedBodyWidth) * p
    }

    /// Strictly constant `notchHeight` (`32 pt`) on physical notch displays — ZERO vertical suck-back!
    var targetHeight: CGFloat {
        if metrics.anchorMode == .physicalNotch {
            return metrics.expandedHeight
        }
        let p = resolvedContainerProgress
        return metrics.retractedHeight + (metrics.expandedHeight - metrics.retractedHeight) * p
    }

    var targetEarRadius: CGFloat {
        let p = resolvedContainerProgress
        return metrics.retractedEarRadius + (metrics.expandedEarRadius - metrics.retractedEarRadius) * p
    }

    var targetBottomCornerRadius: CGFloat {
        let p = resolvedContainerProgress
        return metrics.retractedBottomCornerRadius + (metrics.expandedBottomCornerRadius - metrics.retractedBottomCornerRadius) * p
    }

    var targetWingWidth: CGFloat {
        metrics.expandedWingWidth
    }

    /// Directly snaps both container and content state without animation (used for initial mount / deterministic renders).
    func snapToCollapsed() {
        containerMorphState = .collapsed
        contentVisible = false
    }

    /// Directly snaps to fully presented lock pill (used for deterministic static snapshots).
    func snapToLockPill() {
        containerMorphState = .lockPill
        contentVisible = true
    }
}

// MARK: - Primary Panel View (Backdrop Silhouette @ `CGShieldingWindowLevel()`)

struct LockScreenIslandBackdropView: View {
    @Bindable var model: LockScreenIslandViewModel

    var body: some View {
        let m = model.metrics
        let isDeterministic = (model.deterministicTime != nil || model.deterministicTrajectory != nil)
        let containerAnim: Animation? = isDeterministic ? nil : model.containerAnimation
        let shadowFactor = model.resolvedShadowFactor
        let isHiddenCompletely = (model.state == .hidden && model.resolvedContainerProgress <= 0.001 && model.deterministicTrajectory == nil && model.deterministicTime == nil)

        ZStack(alignment: .top) {
            if m.anchorMode == .physicalNotch {
                AlcoveIslandShape(
                    bodyWidth: model.targetBodyWidth,
                    height: model.targetHeight,
                    topShoulderRadius: model.targetEarRadius,
                    bottomCornerRadius: model.targetBottomCornerRadius
                )
                .fill(Color.black)
                .shadow(
                    color: Color.black.opacity(AlcoveIslandTiming.shadowOpacity * shadowFactor),
                    radius: AlcoveIslandTiming.shadowRadius,
                    x: 0,
                    y: AlcoveIslandTiming.shadowOffsetY
                )
                .opacity(isHiddenCompletely ? 0.0 : 1.0)
            } else {
                // External non-notch floating pill fallback.
                let pillRect = Capsule(style: .continuous)
                let retracted = model.resolvedContainerProgress <= 0.001
                pillRect
                    .fill(Color.black)
                    .frame(width: model.targetBodyWidth, height: model.targetHeight)
                    .shadow(
                        color: Color.black.opacity(retracted ? 0.0 : AlcoveIslandTiming.shadowOpacity),
                        radius: AlcoveIslandTiming.shadowRadius,
                        x: 0,
                        y: AlcoveIslandTiming.shadowOffsetY
                    )
                    .padding(.top, m.topEdgeInset)
                    .opacity(retracted ? 0.0 : 1.0)
            }
        }
        .frame(
            width: m.panelWindowFrame.width,
            height: m.panelWindowFrame.height,
            alignment: .top
        )
        .animation(containerAnim, value: model.containerMorphState)
    }
}

// MARK: - Companion Panel View (Foreground Glyphs @ `CGShieldingWindowLevel() + 1`)

struct LockScreenIslandForegroundView: View {
    @Bindable var model: LockScreenIslandViewModel

    var body: some View {
        let m = model.metrics
        let isDeterministic = (model.deterministicTime != nil || model.deterministicTrajectory != nil)
        let contentAnim: Animation? = isDeterministic ? nil : model.contentAnimation
        let containerAnim: Animation? = isDeterministic ? nil : model.containerAnimation
        let pillBodyW = m.expandedBodyWidth
        let islandH = m.expandedHeight
        let contentOpacity = model.resolvedContentOpacity
        let contentScale = model.resolvedContentScale

        ZStack(alignment: .top) {
            // Fixed lock-pill coordinate frame (`bodyWidth x notchHeight`, e.g. `252 x 32`) centered at panel top.
            // Left lock: exact `9 x 13 pt`, left inset `12 pt` from body left wall, vertically centered (`y = 9.5..22.5`).
            // Center cutout: `179 pt` hardware camera notch — strictly clear.
            // Right biometric glyph: inside the `36.5 pt` right wing (within the `231 pt` right available region),
            // vertically centered & baseline-aligned with the lock icon.
            HStack(spacing: 0) {
                // Left wing (`36.5 pt` on 1470x956@2x): SF Symbol `lock.fill` / `lock.open.fill`
                // pinned at `12 pt` left inset, pure `#FFFFFF` white, vertically centered.
                HStack(spacing: 0) {
                    Spacer().frame(width: m.lockLeftInset)
                    AlcoveLockSymbolView(
                        isUnlocked: model.isLockUnlocked,
                        animated: !isDeterministic
                    )
                    .frame(width: m.lockIconSize.width, height: m.lockIconSize.height, alignment: .leading)
                    Spacer(minLength: 0)
                }
                .frame(width: m.expandedWingWidth, height: islandH, alignment: .leading)
                .opacity(contentOpacity)
                .scaleEffect(contentScale, anchor: .center)
                .animation(contentAnim, value: model.contentVisible)

                // Center physical notch cutout (`179 pt` on 1470x956@2x; zero obstruction).
                ZStack {
                    if let badge = model.diagnosticBadgeText, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color.yellow)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.75), in: Capsule())
                            .offset(y: m.anchorMode == .physicalNotch ? (islandH * 0.5 + 10) : 0)
                    }
                }
                .frame(width: m.centerCutoutWidth, height: islandH)

                // Right wing (`36.5 pt` on 1470x956@2x): FaceID / TouchID / Completion `.ca` stage.
                // Optical vertical center matches the `9 x 13` lock icon (`y = 16.0 pt`), with symmetric wing margins.
                HStack(spacing: 0) {
                    Spacer(minLength: 0)
                    BiometricGlyphCAStageView(
                        mode: model.biometricStageMode,
                        shakeNonce: model.shakeNonce,
                        glyphDiameter: m.biometricGlyphSize,
                        glyphStyle: model.glyphStyle,
                        reduceBlurOverride: model.reduceBlurOverride,
                        deterministicTime: model.deterministicTime,
                        deterministicAnimator: model.deterministicAnimator,
                        onShakeApplied: model.onShakeApplied
                    )
                    .frame(width: m.biometricGlyphSize, height: m.biometricGlyphSize)
                    Spacer().frame(width: m.biometricRightInset)
                }
                .frame(width: m.expandedWingWidth, height: islandH, alignment: .trailing)
                .opacity(contentOpacity)
                .scaleEffect(contentScale, anchor: .center)
                .animation(contentAnim, value: model.contentVisible)
            }
            .frame(width: pillBodyW, height: islandH, alignment: .center)
            .padding(.top, m.topEdgeInset)
        }
        .frame(
            width: m.panelWindowFrame.width,
            height: m.panelWindowFrame.height,
            alignment: .top
        )
        .environment(\.colorScheme, .dark)
        .animation(containerAnim, value: model.containerMorphState)
    }
}

// MARK: - SF Symbol Padlock View (`lock.fill` / `lock.open.fill`)

/// Pure white native macOS SF Symbol padlock (`.system(size: 14.0, weight: .medium)` at `.imageScale(.medium)`),
/// vertically centered with native unlock transition.
struct AlcoveLockSymbolView: View {
    var isUnlocked: Bool
    var animated: Bool = true

    var body: some View {
        Image(systemName: isUnlocked ? "lock.open.fill" : "lock.fill")
            .font(.system(size: 14.0, weight: .medium))
            .imageScale(.medium)
            .symbolRenderingMode(.monochrome)
            .foregroundStyle(Color.white)
            .contentTransition(animated ? .symbolEffect(.replace.upUp.byLayer) : .identity)
    }
}

// MARK: - Combined View (For Deterministic Offscreen Verification & Previews)

struct LockScreenIslandCompositeView: View {
    @Bindable var model: LockScreenIslandViewModel

    var body: some View {
        ZStack(alignment: .top) {
            LockScreenIslandBackdropView(model: model)
            LockScreenIslandForegroundView(model: model)
        }
        .frame(
            width: model.metrics.panelWindowFrame.width,
            height: model.metrics.panelWindowFrame.height,
            alignment: .top
        )
    }
}
