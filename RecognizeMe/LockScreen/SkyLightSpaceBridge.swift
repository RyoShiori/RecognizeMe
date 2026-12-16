// SPDX-License-Identifier: GPL-3.0-only
//
//  SkyLightSpaceBridge.swift
//  RecognizeMe
//
//  Dynamic `dlopen` / `dlsym` bridge to SkyLight's CGS space APIs used to place the
//  lock-screen Notch Island onto a dedicated high-level space (`CGSSpaceSetAbsoluteLevel = 401`)
//  that continues compositing while macOS screenshield / loginwindow is active.
//
//  - Requires non-sandboxed execution (`com.apple.security.app-sandbox = false`).
//  - Reports `.unavailable` gracefully if any symbol cannot be resolved.
//

import CoreGraphics
import Darwin
import Foundation

/// Snapshot entry for a single WindowServer space returned by `CGSCopySpaces`.
nonisolated struct CGSSpaceInfo: Equatable, Hashable, Sendable, Codable {
    let spaceID: UInt64
    let type: Int32
    let absoluteLevel: Int32
}

/// Typed wrapper around SkyLight CGS space functions.
nonisolated final class SkyLightSpaceBridge: @unchecked Sendable {
    static let shared = SkyLightSpaceBridge()

    private typealias CGSMainConnectionIDFn = @convention(c) () -> UInt32
    private typealias CGSSpaceCreateFn = @convention(c) (UInt32, Int32, CFDictionary?) -> UInt64
    private typealias CGSSpaceSetAbsoluteLevelFn = @convention(c) (UInt32, UInt64, Int32) -> Void
    private typealias CGSSpaceGetAbsoluteLevelFn = @convention(c) (UInt32, UInt64) -> Int32
    private typealias CGSSpaceGetTypeFn = @convention(c) (UInt32, UInt64) -> Int32
    private typealias CGSShowSpacesFn = @convention(c) (UInt32, CFArray) -> Void
    private typealias CGSHideSpacesFn = @convention(c) (UInt32, CFArray) -> Void
    private typealias CGSSpaceDestroyFn = @convention(c) (UInt32, UInt64) -> Void
    private typealias CGSAddWindowsToSpacesFn = @convention(c) (UInt32, CFArray, CFArray) -> Void
    private typealias CGSRemoveWindowsFromSpacesFn = @convention(c) (UInt32, CFArray, CFArray) -> Void
    private typealias CGSCopySpacesFn = @convention(c) (UInt32, Int32) -> Unmanaged<CFArray>?
    private typealias CGSCopySpacesForWindowsFn = @convention(c) (UInt32, Int32, CFArray) -> Unmanaged<CFArray>?

    private let handle: UnsafeMutableRawPointer?
    private let fnMainConnectionID: CGSMainConnectionIDFn?
    private let fnSpaceCreate: CGSSpaceCreateFn?
    private let fnSpaceSetAbsoluteLevel: CGSSpaceSetAbsoluteLevelFn?
    private let fnSpaceGetAbsoluteLevel: CGSSpaceGetAbsoluteLevelFn?
    private let fnSpaceGetType: CGSSpaceGetTypeFn?
    private let fnShowSpaces: CGSShowSpacesFn?
    private let fnHideSpaces: CGSHideSpacesFn?
    private let fnSpaceDestroy: CGSSpaceDestroyFn?
    private let fnAddWindowsToSpaces: CGSAddWindowsToSpacesFn?
    private let fnRemoveWindowsFromSpaces: CGSRemoveWindowsFromSpacesFn?
    private let fnCopySpaces: CGSCopySpacesFn?
    private let fnCopySpacesForWindows: CGSCopySpacesForWindowsFn?

    /// `true` when all required SkyLight symbols resolved cleanly.
    let isAvailable: Bool

    /// `true` when `CGSCopySpacesForWindows` resolved and can verify per-window space membership.
    var canQueryWindowSpaces: Bool {
        fnCopySpacesForWindows != nil
    }

    private init() {
        let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        let opened = dlopen(skyLightPath, RTLD_NOW)
            ?? dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW)
        self.handle = opened

        func load<T>(_ symbol: String, as type: T.Type) -> T? {
            guard let opened, let sym = dlsym(opened, symbol) else { return nil }
            return unsafeBitCast(sym, to: type)
        }

        let mainCID = load("CGSMainConnectionID", as: CGSMainConnectionIDFn.self)
        let create = load("CGSSpaceCreate", as: CGSSpaceCreateFn.self)
        let setAbs = load("CGSSpaceSetAbsoluteLevel", as: CGSSpaceSetAbsoluteLevelFn.self)
        let getAbs = load("CGSSpaceGetAbsoluteLevel", as: CGSSpaceGetAbsoluteLevelFn.self)
        let getType = load("CGSSpaceGetType", as: CGSSpaceGetTypeFn.self)
        let show = load("CGSShowSpaces", as: CGSShowSpacesFn.self)
        let hide = load("CGSHideSpaces", as: CGSHideSpacesFn.self)
        let destroy = load("CGSSpaceDestroy", as: CGSSpaceDestroyFn.self)
        let addWin = load("CGSAddWindowsToSpaces", as: CGSAddWindowsToSpacesFn.self)
        let remWin = load("CGSRemoveWindowsFromSpaces", as: CGSRemoveWindowsFromSpacesFn.self)
        let copySpaces = load("CGSCopySpaces", as: CGSCopySpacesFn.self)
        let copySpacesForWindows = load("CGSCopySpacesForWindows", as: CGSCopySpacesForWindowsFn.self)

        self.fnMainConnectionID = mainCID
        self.fnSpaceCreate = create
        self.fnSpaceSetAbsoluteLevel = setAbs
        self.fnSpaceGetAbsoluteLevel = getAbs
        self.fnSpaceGetType = getType
        self.fnShowSpaces = show
        self.fnHideSpaces = hide
        self.fnSpaceDestroy = destroy
        self.fnAddWindowsToSpaces = addWin
        self.fnRemoveWindowsFromSpaces = remWin
        self.fnCopySpaces = copySpaces
        self.fnCopySpacesForWindows = copySpacesForWindows

        self.isAvailable = (
            mainCID != nil &&
            create != nil &&
            setAbs != nil &&
            getAbs != nil &&
            getType != nil &&
            show != nil &&
            hide != nil &&
            destroy != nil &&
            addWin != nil &&
            remWin != nil &&
            copySpaces != nil
        )
    }

    func mainConnectionID() -> UInt32? {
        guard let fnMainConnectionID else { return nil }
        let cid = fnMainConnectionID()
        return cid != 0 ? cid : nil
    }

    /// Creates a new custom space (`type = 1`), assigns `absoluteLevel`, and shows it so
    /// WindowServer composites windows placed inside.
    func createAndShowSpace(absoluteLevel: Int32) -> UInt64? {
        guard isAvailable,
              let cid = mainConnectionID(),
              let fnSpaceCreate,
              let fnSpaceSetAbsoluteLevel,
              let fnSpaceGetAbsoluteLevel,
              let fnShowSpaces else {
            return nil
        }
        let spaceID = fnSpaceCreate(cid, 1, nil)
        guard spaceID != 0 else { return nil }
        fnSpaceSetAbsoluteLevel(cid, spaceID, absoluteLevel)
        if fnSpaceGetAbsoluteLevel(cid, spaceID) != absoluteLevel {
            // Roll back immediately if WindowServer did not apply the requested absolute level.
            fnSpaceDestroy?(cid, spaceID)
            return nil
        }
        let array = [NSNumber(value: spaceID)] as CFArray
        fnShowSpaces(cid, array)
        return spaceID
    }

    /// Ensures an existing custom space is marked shown/visible in WindowServer (idempotent across console switches).
    func showSpace(_ spaceID: UInt64) {
        guard spaceID != 0,
              let cid = mainConnectionID(),
              let fnShowSpaces else {
            return
        }
        let array = [NSNumber(value: spaceID)] as CFArray
        fnShowSpaces(cid, array)
    }

    /// Hides and destroys a space created via `CGSSpaceCreate`.
    @discardableResult
    func hideAndDestroySpace(_ spaceID: UInt64) -> Bool {
        guard spaceID != 0,
              let cid = mainConnectionID(),
              let fnHideSpaces,
              let fnSpaceDestroy else {
            return false
        }
        let array = [NSNumber(value: spaceID)] as CFArray
        fnHideSpaces(cid, array)
        fnSpaceDestroy(cid, spaceID)
        return info(for: spaceID) == nil
    }

    /// Attaches one or more `NSWindow.windowNumber` IDs exclusively to `spaceID`.
    ///
    /// WindowServer invariant:
    ///   NEVER call `CGSRemoveWindowsFromSpaces(..., [spaceID])` before `CGSAddWindowsToSpaces`:
    ///   removing an onscreen `.canJoinAllSpaces` window from its only custom space leaves its space set
    ///   transiently empty, causing WindowServer to immediately assign it to every user desktop space
    ///   (`type = 0 / 4`, `absoluteLevel = 0`) — which subjects the panel to macOS's `0.90x` lock/unlock
    ///   space zoom transform and horizontal Space-swipe translations.
    ///
    ///   Instead, add `spaceID` first (idempotent) so membership is never empty, then strip any
    ///   non-target spaces reported by `CGSCopySpacesForWindows` so membership stays strictly `[spaceID]`.
    func attachWindows(_ windowNumbers: [Int], to spaceID: UInt64) {
        let valid = windowNumbers.filter { $0 > 0 }
        guard !valid.isEmpty,
              spaceID != 0,
              let cid = mainConnectionID(),
              let fnAddWindowsToSpaces else {
            return
        }
        let winArr = valid.map { NSNumber(value: $0) } as CFArray
        let spaceArr = [NSNumber(value: spaceID)] as CFArray
        fnAddWindowsToSpaces(cid, winArr, spaceArr)

        guard let fnRemoveWindowsFromSpaces else { return }
        for winNum in valid {
            let extraneousSpaces = spacesForWindow(winNum).filter { $0 != spaceID }
            guard !extraneousSpaces.isEmpty else { continue }
            let singleWinArr = [NSNumber(value: winNum)] as CFArray
            let removeSpaceArr = extraneousSpaces.map { NSNumber(value: $0) } as CFArray
            fnRemoveWindowsFromSpaces(cid, singleWinArr, removeSpaceArr)
        }
    }

    /// Returns all WindowServer spaces currently containing `windowNumber` via `CGSCopySpacesForWindows`.
    func spacesForWindow(_ windowNumber: Int, mask: Int32 = 0xff) -> [UInt64] {
        guard windowNumber > 0,
              let cid = mainConnectionID(),
              let fnCopySpacesForWindows else {
            return []
        }
        let winArr = [NSNumber(value: windowNumber)] as CFArray
        guard let cfArray = fnCopySpacesForWindows(cid, mask, winArr)?.takeRetainedValue() as? [NSNumber] else {
            return []
        }
        var seen = Set<UInt64>()
        var result: [UInt64] = []
        result.reserveCapacity(cfArray.count)
        for num in cfArray {
            let sid = num.uint64Value
            if sid != 0, seen.insert(sid).inserted {
                result.append(sid)
            }
        }
        return result
    }

    /// Detaches one or more `NSWindow.windowNumber` IDs from `spaceID`.
    func detachWindows(_ windowNumbers: [Int], from spaceID: UInt64) {
        let valid = windowNumbers.filter { $0 > 0 }
        guard !valid.isEmpty,
              spaceID != 0,
              let cid = mainConnectionID(),
              let fnRemoveWindowsFromSpaces else {
            return
        }
        let winArr = valid.map { NSNumber(value: $0) } as CFArray
        let spaceArr = [NSNumber(value: spaceID)] as CFArray
        fnRemoveWindowsFromSpaces(cid, winArr, spaceArr)
    }

    /// Enumerates all live WindowServer spaces using `CGSCopySpaces(cid, mask)`.
    func enumerateAllSpaces(mask: Int32 = 0xf) -> [CGSSpaceInfo] {
        guard let cid = mainConnectionID(),
              let fnCopySpaces,
              let fnSpaceGetType,
              let fnSpaceGetAbsoluteLevel,
              let cfArray = fnCopySpaces(cid, mask)?.takeRetainedValue() as? [NSNumber] else {
            return []
        }
        var seen = Set<UInt64>()
        var result: [CGSSpaceInfo] = []
        result.reserveCapacity(cfArray.count)
        for num in cfArray {
            let sid = num.uint64Value
            guard seen.insert(sid).inserted else { continue }
            result.append(
                CGSSpaceInfo(
                    spaceID: sid,
                    type: fnSpaceGetType(cid, sid),
                    absoluteLevel: fnSpaceGetAbsoluteLevel(cid, sid)
                )
            )
        }
        return result
    }

    /// Returns metadata for a specific space if it currently exists in WindowServer.
    func info(for spaceID: UInt64) -> CGSSpaceInfo? {
        enumerateAllSpaces().first { $0.spaceID == spaceID }
    }
}
