// SPDX-License-Identifier: GPL-3.0-only
//
//  CAPackageBridge.swift
//  RecognizeMe
//
//  Runtime bridge to QuartzCore's `CAPackage` and `CAStateController`
//  used to load and drive `faceAnimation_03.ca`.
//

import Foundation
import ObjectiveC.runtime
import QuartzCore

/// Result of loading a CAML bundle via `CAPackage`.
nonisolated struct LoadedCAPackage {
    let packageObject: AnyObject
    let rootLayer: CALayer
    let isGeometryFlipped: Bool
}

/// Thin, typed wrapper around QuartzCore's `CAPackage` + `CAStateController`.
nonisolated enum CAPackageBridge {

    /// `kCAPackageTypeCAMLBundle` string value.
    static let camlBundleType = "com.apple.coreanimation-bundle"

    /// Loads a `.ca` CAML bundle using `+[CAPackage packageWithContentsOfURL:type:options:error:]`.
    static func loadCAMLBundle(at url: URL) -> LoadedCAPackage? {
        guard let pkgClass = NSClassFromString("CAPackage") as? NSObject.Type else {
            return nil
        }
        let sel = NSSelectorFromString("packageWithContentsOfURL:type:options:error:")
        guard pkgClass.responds(to: sel) else { return nil }

        // Pass `nil` via `UnsafeRawPointer?` for the ObjC `NSError * __autoreleasing *` out-parameter so
        // Swift ARC never over-releases an unretained `+0` autoreleased `NSError` on load failure.
        typealias LoadIMP = @convention(c) (
            AnyObject,
            Selector,
            NSURL,
            NSString,
            NSDictionary?,
            UnsafeRawPointer?
        ) -> AnyObject?

        let imp = pkgClass.method(for: sel)
        let loadFn = unsafeBitCast(imp, to: LoadIMP.self)
        guard let pkg = loadFn(pkgClass, sel, url as NSURL, camlBundleType as NSString, nil, nil),
              let rootLayer = pkg.value(forKey: "rootLayer") as? CALayer else {
            return nil
        }
        let isGeometryFlipped = (pkg.value(forKey: "geometryFlipped") as? Bool) ?? false
        return LoadedCAPackage(
            packageObject: pkg,
            rootLayer: rootLayer,
            isGeometryFlipped: isGeometryFlipped
        )
    }

    /// Creates a `CAStateController` bound to `layer` (`[[CAStateController alloc] initWithLayer:]`).
    static func makeStateController(layer: CALayer, delegate: AnyObject?) -> AnyObject? {
        guard let ctrlClass: AnyClass = NSClassFromString("CAStateController") else {
            return nil
        }
        let allocSel = NSSelectorFromString("alloc")
        let initSel = NSSelectorFromString("initWithLayer:")
        guard let metaClass = object_getClass(ctrlClass),
              class_respondsToSelector(metaClass, allocSel),
              class_respondsToSelector(ctrlClass, initSel),
              let allocIMP = class_getMethodImplementation(metaClass, allocSel),
              let initIMP = class_getMethodImplementation(ctrlClass, initSel) else {
            return nil
        }

        typealias AllocFn = @convention(c) (AnyClass, Selector) -> Unmanaged<AnyObject>?
        typealias InitFn = @convention(c) (UnsafeMutableRawPointer, Selector, CALayer) -> Unmanaged<AnyObject>?

        let allocFn = unsafeBitCast(allocIMP, to: AllocFn.self)
        let initFn = unsafeBitCast(initIMP, to: InitFn.self)

        guard let rawAllocated = allocFn(ctrlClass, allocSel) else {
            return nil
        }
        // `initWithLayer:` consumes the +1 owning reference from `+alloc` and returns a +1 reference (or nil).
        guard let controller = initFn(rawAllocated.toOpaque(), initSel, layer)?.takeRetainedValue() else {
            return nil
        }
        if let delegate {
            (controller as? NSObject)?.setValue(delegate, forKey: "delegate")
        }
        return controller
    }

    /// Queries `[layer stateWithName:]`.
    static func state(named name: String, on layer: CALayer) -> AnyObject? {
        let sel = NSSelectorFromString("stateWithName:")
        guard layer.responds(to: sel) else { return nil }
        return layer.perform(sel, with: name)?.takeUnretainedValue()
    }

    /// Calls `-[CAStateController setState:ofLayer:transitionSpeed:]`.
    static func setState(
        _ state: AnyObject?,
        of layer: CALayer,
        using controller: AnyObject,
        transitionSpeed: Float
    ) {
        let sel = NSSelectorFromString("setState:ofLayer:transitionSpeed:")
        guard let cls = object_getClass(controller),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return
        }
        typealias Fn = @convention(c) (AnyObject, Selector, AnyObject?, CALayer, Float) -> Void
        unsafeBitCast(imp, to: Fn.self)(controller, sel, state, layer, transitionSpeed)
    }

    /// Calls `-[CAStateController setInitialStatesOfLayer:transitionSpeed:]`.
    static func setInitialStates(
        of layer: CALayer,
        using controller: AnyObject,
        transitionSpeed: Float
    ) {
        let sel = NSSelectorFromString("setInitialStatesOfLayer:transitionSpeed:")
        guard let cls = object_getClass(controller),
              class_respondsToSelector(cls, sel),
              let imp = class_getMethodImplementation(cls, sel) else {
            return
        }
        typealias Fn = @convention(c) (AnyObject, Selector, CALayer, Float) -> Void
        unsafeBitCast(imp, to: Fn.self)(controller, sel, layer, transitionSpeed)
    }

    /// Calls `-[CAStateController cancelTimers]`.
    static func cancelTimers(on controller: AnyObject) {
        let sel = NSSelectorFromString("cancelTimers")
        if (controller as? NSObject)?.responds(to: sel) == true {
            _ = controller.perform(sel)
        }
    }

    /// Clears `CAStateController.delegate` before teardown to prevent dangling callbacks.
    static func clearDelegate(on controller: AnyObject) {
        (controller as? NSObject)?.setValue(nil, forKey: "delegate")
    }

    /// Reads `fromState` / `toState` string names from a `CAStateTransition`.
    static func transitionEndpoints(_ transition: AnyObject) -> (from: String?, to: String?) {
        let from = transition.value(forKey: "fromState") as? String
        let to = transition.value(forKey: "toState") as? String
        return (from, to)
    }
}
