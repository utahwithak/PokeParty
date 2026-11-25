//
//  BackgroundInput.swift
//  PokeParty
//
//  Mouse and key events delivered straight to a window that stays in the
//  background, the way computer-use agents drive apps without touching the
//  user's pointer. Experimental and BETA_SCAN-only: it relies on SkyLight,
//  a private framework.
//
//  Posting an event to a process (`postToPid`) skips the window server's
//  hit-testing, so the event arrives naming no window and AppKit drops it —
//  why a bare `postToPid` never reached iPhone Mirroring. What it takes,
//  measured against a logging test window and then Device Hub:
//  - each event stamped with the target window's number (field 51 — 91/92
//    alone deliver nothing) and its window-relative location;
//  - a gesture's down/drag/up sharing one event number;
//  - the target app made active without raising its window. AppKit delivers
//    clicks to an inactive app's plain views, but Device Hub's phone view
//    ignored them until its app was active. The app the user was in is made
//    active again after each gesture, so typing elsewhere is barely interrupted.
//

#if os(macOS) && BETA_SCAN

import AppKit
import CoreGraphics
import Darwin
import Foundation
import os

nonisolated enum BackgroundInput {
    /// UserDefaults key for the opt-in toggle.
    static let defaultsKey = "betaScan.backgroundInput"

    static var isEnabled: Bool {
        UserDefaults.standard.bool(forKey: defaultsKey)
    }

    static let log = Logger(subsystem: "PokeParty", category: "BackgroundInput")

    struct Target: Sendable, Equatable {
        var pid: pid_t
        var windowID: CGWindowID
        /// The window's top-left corner in global coordinates, for each
        /// event's window-relative location.
        var origin: CGPoint = .zero
    }

    /// A mouse event at `point` (global display coordinates, top-left origin)
    /// delivered to `target`'s window. The real cursor doesn't move.
    /// Events of one gesture share `eventNumber`, as a real press, its drags
    /// and its release do.
    static func postMouse(_ type: CGEventType, at point: CGPoint, to target: Target,
                          eventNumber: Int64, source: CGEventSource?) throws {
        guard let event = CGEvent(mouseEventSource: source, mouseType: type,
                                  mouseCursorPosition: point, mouseButton: .left) else {
            throw BetaScanError.inputSynthesisFailed
        }
        let window = Int64(target.windowID)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: window)
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: window)
        // Undocumented field 51 is the window number AppKit routes the event
        // by. Without it a directed event reaches the process but is dropped
        // (measured with a logging test window: fields 91/92 alone deliver nothing).
        if let windowNumber = CGEventField(rawValue: 51) {
            event.setIntegerValueField(windowNumber, value: window)
        }
        if type == .leftMouseDown || type == .leftMouseUp || type == .leftMouseDragged {
            event.setIntegerValueField(.mouseEventClickState, value: 1)
            event.setIntegerValueField(.mouseEventNumber, value: eventNumber)
        }
        // The window server fills in the window-relative location only for
        // events it hit-tests; without it AppKit places the click wrongly.
        Symbols.setWindowLocation?(event, CGPoint(x: point.x - target.origin.x, y: point.y - target.origin.y))
        event.postToPid(target.pid)
    }

    /// Posts an already-built key event to `target`'s process.
    static func postKey(_ event: CGEvent, to target: Target) {
        event.postToPid(target.pid)
    }

    /// Makes `target`'s app the active one without raising any of its windows
    /// (SkyLight's set-front with "no windows"), returning the app and window
    /// that were active so `restore(_:)` can hand focus back afterward. Nil
    /// when `target`'s app was already active.
    static func activateWithoutRaising(_ target: Target) -> Target? {
        let previous = frontmostTarget()
        guard previous?.pid != target.pid else { return nil }
        setFront(target)
        return previous
    }

    /// Makes `previous` (from `activateWithoutRaising`) active and key again,
    /// again without moving any window.
    static func restore(_ previous: Target) {
        setFront(previous)
        makeKey(previous)
    }

    /// The active app and its frontmost window.
    private static func frontmostTarget() -> Target? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        // On-screen windows come front to back; layer 0 is ordinary windows.
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let window = windows.first { $0["kCGWindowOwnerPID"] as? pid_t == pid && $0["kCGWindowLayer"] as? Int == 0 }
        let windowID = window?["kCGWindowNumber"] as? CGWindowID ?? 0
        return Target(pid: pid, windowID: windowID)
    }

    private static func setFront(_ target: Target) {
        guard let setFront = Symbols.setFrontProcess, let processForPID = Symbols.getProcessForPID else {
            log.error("setFront: SkyLight entry point not found")
            return
        }
        var psn = ProcessSerialNumberRecord()
        guard processForPID(target.pid, &psn) == 0 else { return }
        // 0x400: kCPSNoWindows — activate the process, leave window order alone.
        let result = setFront(&psn, target.windowID, 0x400)
        if result != 0 { log.error("setFront(\(target.pid)) returned \(result)") }
    }

    /// Tells `target`'s window it's the key window without raising it or
    /// activating its app — the two-record "focus without raise" sequence
    /// window managers such as yabai post. Returns false if SkyLight's entry
    /// point couldn't be found (the events are still worth trying).
    @discardableResult
    static func makeKey(_ target: Target) -> Bool {
        guard let postRecord = Symbols.postEventRecordTo, let processForPID = Symbols.getProcessForPID else {
            log.error("makeKey: SkyLight/GetProcessForPID not found (SLPSPostEventRecordTo \(Symbols.postEventRecordTo != nil), GetProcessForPID \(Symbols.getProcessForPID != nil))")
            return false
        }
        var psn = ProcessSerialNumberRecord()
        let status = processForPID(target.pid, &psn)
        guard status == 0 else {
            log.error("makeKey: GetProcessForPID(\(target.pid)) failed: \(status)")
            return false
        }
        for kind: UInt8 in [0x01, 0x02] {
            // Layout of the 0xF8-byte record (reverse-engineered by yabai):
            // size at 0x04, kind at 0x08 (posted as 1 then 2), flags at
            // 0x3A, an all-ones mask at 0x20, the window number at 0x3C.
            var bytes = [UInt8](repeating: 0, count: 0xF8)
            bytes[0x04] = 0xF8
            bytes[0x08] = kind
            bytes[0x3A] = 0x10
            for i in 0x20..<0x30 { bytes[i] = 0xFF }
            withUnsafeBytes(of: target.windowID.littleEndian) { window in
                for (i, byte) in window.enumerated() { bytes[0x3C + i] = byte }
            }
            let result = bytes.withUnsafeMutableBytes { postRecord(&psn, $0.baseAddress!) }
            if result != 0 { log.error("makeKey: SLPSPostEventRecordTo kind \(kind) returned \(result)") }
        }
        return true
    }

    /// Carbon's `ProcessSerialNumber`, declared locally so the deprecated
    /// Process Manager API it belongs to isn't referenced.
    private struct ProcessSerialNumberRecord {
        var high: UInt32 = 0
        var low: UInt32 = 0
    }

    /// Looked up at runtime: SkyLight is private, and `GetProcessForPID` is
    /// deprecated (calling it directly would add a warning).
    private enum Symbols {
        typealias PostEventRecordTo = @convention(c) (UnsafeMutableRawPointer, UnsafeMutableRawPointer) -> Int32
        typealias GetProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> Int32
        typealias SetWindowLocation = @convention(c) (CGEvent, CGPoint) -> Void
        typealias SetFrontProcess = @convention(c) (UnsafeMutableRawPointer, CGWindowID, UInt32) -> Int32

        /// A SkyLight function, or nil. (`dlopen` is reference-counted, so
        /// opening it per lookup is cheap; each lookup runs once.)
        static func skyLight(_ name: String) -> UnsafeMutableRawPointer? {
            dlsym(dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY), name)
        }

        static let setFrontProcess: SetFrontProcess? = skyLight("_SLPSSetFrontProcessWithOptions")
            .map { unsafeBitCast($0, to: SetFrontProcess.self) }

        static let setWindowLocation: SetWindowLocation? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGEventSetWindowLocation") else {
                log.error("CGEventSetWindowLocation not found")
                return nil
            }
            return unsafeBitCast(symbol, to: SetWindowLocation.self)
        }()

        static let postEventRecordTo: PostEventRecordTo? = {
            guard let symbol = skyLight("SLPSPostEventRecordTo") else { return nil }
            return unsafeBitCast(symbol, to: PostEventRecordTo.self)
        }()

        static let getProcessForPID: GetProcessForPID? = {
            guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID") else { return nil }
            return unsafeBitCast(symbol, to: GetProcessForPID.self)
        }()
    }
}

#endif
