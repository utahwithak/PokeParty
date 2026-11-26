//
//  BetaScanView.swift
//  PokeParty
//
//  Beta Scan: the Scan tool plus auto-advance, which posts synthetic mouse
//  clicks into iPhone Mirroring to tap the next-Pokémon triangle. Synthesized
//  input into another app isn't allowed in App Store builds, so everything
//  here is compiled only when BETA_SCAN is defined (Debug and the "Direct"
//  configuration — never Release).
//

#if os(macOS) && BETA_SCAN

import AppKit
import ApplicationServices
import ScreenCaptureKit
import SwiftUI

enum BetaScanError: LocalizedError {
    case accessibilityDenied
    case inputSynthesisFailed
    case noInputSession
    case untypeableCharacter(Character)

    var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            "Accessibility permission is required to auto-advance. Grant access in System Settings → Privacy & Security → Accessibility, then try again."
        case .inputSynthesisFailed:
            "Couldn't send the tap to iPhone Mirroring."
        case .noInputSession:
            "No input session is open."
        case .untypeableCharacter(let character):
            "Can't type \"\(character)\" — only characters on a US keyboard are supported."
        }
    }
}

// MARK: - Input synthesis

/// Synthetic mouse input into the iPhone Mirroring window. Shared by Beta
/// Scan's auto-advance tap and the Gift Sender's tap/swipe sequences.
extension ScreenScanner {
    /// The iPhone Mirroring window's current on-screen frame, in the same
    /// global-display coordinate space `CGEventPost` expects.
    func mirroringWindowFrame() async throws -> CGRect {
        try await mirroringWindowTarget().frame
    }

    /// The window's frame plus the app that owns it.
    private func mirroringWindowTarget() async throws -> (frame: CGRect, app: NSRunningApplication?, windowID: CGWindowID) {
        let content = try await SCShareableContent.current
        guard let window = findMirroringWindow(in: content) else {
            throw ScanError.windowNotFound
        }
        let app = window.owningApplication.flatMap { NSRunningApplication(processIdentifier: $0.processID) }
        return (window.frame, app, window.windowID)
    }

    /// Brings `app` to the front and waits until it's frontmost. Goes
    /// through `NSWorkspace.openApplication` because, unlike
    /// `NSRunningApplication.activate`, it works while PokeParty itself is in
    /// the background.
    func bringToFront(_ app: NSRunningApplication) async {
        guard let url = app.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        for _ in 0..<20 where NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            try? await Task.sleep(for: .milliseconds(25))
        }
        // Let the window finish raising before events land on it.
        try? await Task.sleep(for: .milliseconds(100))
    }

    /// Raises iPhone Mirroring if it isn't already frontmost. Synthetic
    /// events land on whichever window is under the cursor, so a covered
    /// mirroring window would otherwise receive none of them (and whatever
    /// covers it would). Returns the pid of the app that was displaced, if
    /// any, so the caller can bring it back (`bringToFront(pid:)`) when done.
    /// With background input on, nothing is raised: the window is only
    /// remembered as where events go.
    func raiseMirroringIfNeeded() async throws -> pid_t? {
        let target = try await mirroringWindowTarget()
        if usesBackgroundInput, let app = target.app {
            backgroundTarget = BackgroundInput.Target(pid: app.processIdentifier, windowID: target.windowID)
            return nil
        }
        let previousApp = NSWorkspace.shared.frontmostApplication
        guard let app = target.app, previousApp?.processIdentifier != app.processIdentifier else { return nil }
        await bringToFront(app)
        return previousApp?.processIdentifier
    }

    /// `bringToFront(_:)` by pid — the form that can cross actor boundaries.
    func bringToFront(pid: pid_t) async {
        guard let app = NSRunningApplication(processIdentifier: pid) else { return }
        await bringToFront(app)
    }

    /// Whether this process has the Accessibility permission needed to post
    /// synthetic mouse events into other applications — separate from the
    /// Screen Recording permission used for capture. `prompt: true` shows
    /// the system dialog the first time.
    func hasAccessibilityAccess(prompt: Bool) -> Bool {
        // Literal value of `kAXTrustedCheckOptionPrompt`; the C global itself
        // is flagged as shared mutable state under Swift 6.
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    /// Taps the mirroring window at a point given as fractions of its frame
    /// (0,0 top-left … 1,1 bottom-right) — the same space OCR bounding boxes
    /// are reported in. Raises the window first if something covers it.
    func tapMirroring(x: Double, y: Double) async throws {
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        _ = try await raiseMirroringIfNeeded()
        // Re-read the frame: raising the window can move or resize it.
        let frame = try await mirroringWindowFrame()
        try await postTap(at: CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y))
    }

    /// When a click's events were posted, in `systemUptime` seconds.
    struct TapTiming: Sendable {
        /// The call began (before the window was raised and looked up).
        var start: TimeInterval
        var down: TimeInterval
        var up: TimeInterval
    }

    /// `tapMirroring`, reporting when its events went out — for timing how long the
    /// screen takes to respond, which starts at the click, not at the call.
    func tapMirroringTimed(x: Double, y: Double) async throws -> TapTiming {
        let start = ProcessInfo.processInfo.systemUptime
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        _ = try await raiseMirroringIfNeeded()
        let frame = try await mirroringWindowFrame()
        let point = CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y)
        return try await postTimed(at: point, start: start)
    }

    /// How long a click lingers. Measured on iPhone Mirroring: the screen answers about
    /// 140 ms after the press whether it's held for 15 or 40 ms, so `quick` only trims
    /// the click itself (and registered 60 of 60 taps on the map's menu button).
    enum ClickSpeed: Sendable {
        case standard, quick

        /// Between moving the cursor onto the target and pressing.
        var move: Duration { self == .standard ? .milliseconds(20) : .milliseconds(5) }
        /// Between pressing and releasing.
        var hold: Duration { self == .standard ? .milliseconds(40) : .milliseconds(15) }
    }

    /// `postTap`, noting when its events went out.
    private func postTimed(at point: CGPoint, start: TimeInterval, speed: ClickSpeed = .standard) async throws -> TapTiming {
        var down = 0.0, up = 0.0
        try await withDetachedCursor { post in
            try post(.mouseMoved, point)
            try await Task.sleep(for: speed.move)
            down = ProcessInfo.processInfo.systemUptime
            try post(.leftMouseDown, point)
            try await Task.sleep(for: speed.hold)
            up = ProcessInfo.processInfo.systemUptime
            try post(.leftMouseUp, point)
        }
        return TapTiming(start: start, down: down, up: up)
    }

    // MARK: Input session

    /// Raises the window once and remembers where it is, so a long run of taps (the
    /// practice battler) skips the window lookup `tapMirroring` repeats every time —
    /// about 100 ms, as long as the phone takes to answer. Taps go through
    /// `tapInSession`; call `endInputSession` when done. Sessions always raise the
    /// window and click for real, even with background input on: the battler's taps
    /// must land on time, and background taps only sometimes reach the phone.
    func beginInputSession() async throws {
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        inInputSession = true
        _ = try await raiseMirroringIfNeeded()
        let content = try await SCShareableContent.current
        guard let window = findMirroringWindow(in: content), let app = window.owningApplication else {
            throw ScanError.windowNotFound
        }
        inputTarget = InputSessionTarget(windowID: window.windowID, frame: window.frame, pid: app.processID)
    }

    func endInputSession() {
        inputTarget = nil
        inInputSession = false
    }

    /// Whether input goes through `BackgroundInput` right now.
    private var usesBackgroundInput: Bool {
        BackgroundInput.isEnabled && !inInputSession
    }

    /// A tap at a point given as fractions of the window, like `tapMirroring`, using the
    /// window found by `beginInputSession`. Each tap re-checks that the window hasn't
    /// moved and is still frontmost, which is far cheaper than looking it up again.
    func tapInSession(x: Double, y: Double, speed: ClickSpeed = .quick) async throws -> TapTiming {
        let start = ProcessInfo.processInfo.systemUptime
        guard var target = inputTarget else { throw BetaScanError.noInputSession }
        if !usesBackgroundInput, NSWorkspace.shared.frontmostApplication?.processIdentifier != target.pid {
            // Something covered it; bring it back (slow, but rare).
            _ = try await raiseMirroringIfNeeded()
        }
        guard let frame = Self.liveFrame(ofWindow: target.windowID) else { throw ScanError.windowNotFound }
        if frame != target.frame {
            target.frame = frame
            inputTarget = target
        }
        let point = CGPoint(x: frame.minX + frame.width * x, y: frame.minY + frame.height * y)
        return try await postTimed(at: point, start: start, speed: speed)
    }

    /// One point of a recorded gesture: when (seconds from its start), where (fractions of the session's
    /// window) and whether the finger is down there (false: lifted).
    struct GesturePoint: Sendable {
        var t: Double
        var x: Double
        var y: Double
        var down: Bool
    }

    /// Holds the mouse down for up to `maxDuration` and each `step` moves it toward `target(cursor)` (fractions of
    /// the session's window) — a bubble to swipe through — or, when that's nil, toward `base(elapsed)` (a
    /// recorded gesture or a circle). Moves at most `maxStep` of the window per step, a human swipe's speed.
    func steerInSession(maxDuration: Duration, step: Duration = .milliseconds(16), maxStep: Double = 0.025,
                        base: @Sendable (Double) -> CGPoint, target: @Sendable (CGPoint) -> CGPoint?,
                        shouldStop: @Sendable () -> Bool) async throws {
        guard let session = inputTarget else { throw BetaScanError.noInputSession }
        if !usesBackgroundInput, NSWorkspace.shared.frontmostApplication?.processIdentifier != session.pid {
            _ = try await raiseMirroringIfNeeded()
        }
        guard let frame = Self.liveFrame(ofWindow: session.windowID) else { throw ScanError.windowNotFound }
        func place(_ p: CGPoint) -> CGPoint { CGPoint(x: frame.minX + frame.width * p.x, y: frame.minY + frame.height * p.y) }
        let clock = ContinuousClock(), begin = clock.now, end = begin + maxDuration
        try await withDetachedCursor { post in
            var cursor = base(0)
            try post(.mouseMoved, place(cursor))
            try await Task.sleep(for: .milliseconds(10))
            try post(.leftMouseDown, place(cursor))
            while clock.now < end, !shouldStop(), !Task.isCancelled {
                let since = (clock.now - begin).components
                let elapsed = Double(since.seconds) + Double(since.attoseconds) / 1e18
                let goal = target(cursor) ?? base(elapsed)
                let dx = goal.x - cursor.x, dy = goal.y - cursor.y, d = hypot(dx, dy)
                cursor = d <= maxStep ? goal : CGPoint(x: cursor.x + dx / d * maxStep, y: cursor.y + dy / d * maxStep)
                try post(.leftMouseDragged, place(cursor))
                try await Task.sleep(for: step)
            }
            try post(.leftMouseUp, place(cursor))
        }
    }

    /// Where a window is now, in the global display space `CGEventPost` uses.
    private static func liveFrame(ofWindow id: CGWindowID) -> CGRect? {
        guard let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]])?.first,
              let bounds = info["kCGWindowBounds"] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// Drags across the mirroring window between two points given as
    /// fractions of its frame. A short `duration` reads as a fling (the list
    /// keeps scrolling after the drag ends); a longer one as a plain pan.
    func swipeMirroring(from start: CGPoint, to end: CGPoint, duration: Duration = .milliseconds(150)) async throws {
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        _ = try await raiseMirroringIfNeeded()
        let frame = try await mirroringWindowFrame()
        func place(_ p: CGPoint) -> CGPoint {
            CGPoint(x: frame.minX + frame.width * p.x, y: frame.minY + frame.height * p.y)
        }
        try await postDrag(from: place(start), to: place(end), duration: duration)
    }

    /// Taps the white "next" triangle at the right edge of the Pokémon
    /// detail screen, which advances to the next Pokémon much faster than a
    /// swipe. Located as a fraction of the mirroring window (right edge,
    /// ~81% down). If iPhone Mirroring isn't frontmost it's raised for the
    /// tap and the app the user was in is brought back afterward.
    func tapNextPokemon() async throws {
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        let previousPid = try await raiseMirroringIfNeeded()
        defer {
            if let previousPid {
                Task { await bringToFront(pid: previousPid) }
            }
        }
        try await tapMirroring(x: 0.96, y: 0.81)
    }

    /// Brings the capture window itself to the front and makes it main, not
    /// just its app: Device Hub can have several windows, and clicks or
    /// keystrokes meant for the phone's must not land on another one. When
    /// two windows are driven in turn (the Auto Trader), call this before
    /// each one's taps and typing.
    func focusMirroringWindow() async throws {
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        let content = try await SCShareableContent.current
        guard let window = findMirroringWindow(in: content), let owner = window.owningApplication,
              let app = NSRunningApplication(processIdentifier: owner.processID) else {
            throw ScanError.windowNotFound
        }
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != app.processIdentifier {
            await bringToFront(app)
        }
        // Find the same window through Accessibility by its frame (both are in
        // global, top-left-origin points), then raise it and make it main.
        let axApp = AXUIElementCreateApplication(owner.processID)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, "AXWindows" as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement] else { return }
        for axWindow in axWindows {
            guard let frame = Self.axFrame(of: axWindow),
                  abs(frame.minX - window.frame.minX) < 2, abs(frame.minY - window.frame.minY) < 2,
                  abs(frame.width - window.frame.width) < 2, abs(frame.height - window.frame.height) < 2
            else { continue }
            AXUIElementPerformAction(axWindow, "AXRaise" as CFString)
            AXUIElementSetAttributeValue(axWindow, "AXMain" as CFString, kCFBooleanTrue)
            break
        }
        try await Task.sleep(for: .milliseconds(80))
    }

    /// A window's frame as Accessibility reports it.
    private static func axFrame(of element: AXUIElement) -> CGRect? {
        func value(_ attribute: String) -> AXValue? {
            var ref: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
                  let ref, CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
            // The type ID check above makes this cast safe.
            return (ref as! AXValue)
        }
        // Concrete types (not a generic `T`) so the pointer AXValueGetValue writes through is to plain data.
        var origin = CGPoint.zero, size = CGSize.zero
        guard let position = value("AXPosition"), AXValueGetValue(position, .cgPoint, &origin),
              let extent = value("AXSize"), AXValueGetValue(extent, .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }

    // MARK: Keyboard

    /// Types `text` into whatever has focus on the phone, raising the window
    /// first so the keystrokes reach it. Each character is sent as its key on
    /// a US keyboard (plus Shift where needed) as well as the character itself:
    /// a window that forwards key codes to the phone, rather than characters,
    /// still gets the right text.
    func typeInMirroring(_ text: String) async throws {
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        let keys = try text.map { character in
            guard let key = Self.usKey(for: character) else { throw BetaScanError.untypeableCharacter(character) }
            return (character, key)
        }
        _ = try await raiseMirroringIfNeeded()
        for (character, key) in keys {
            try await postKey(key.code, shift: key.shift, text: String(character))
            try await Task.sleep(for: .milliseconds(40))
        }
    }

    /// Presses Return in the mirroring window (closes the phone's keyboard).
    func pressReturnInMirroring() async throws {
        guard hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }
        _ = try await raiseMirroringIfNeeded()
        try await postKey(36, shift: false, text: "\r")
    }

    private func postKey(_ code: CGKeyCode, shift: Bool, text: String) async throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw BetaScanError.inputSynthesisFailed
        }
        let background = usesBackgroundInput ? backgroundTarget : nil
        let previous = background.flatMap(BackgroundInput.activateWithoutRaising)
        defer { if let previous { BackgroundInput.restore(previous) } }
        if let background { BackgroundInput.makeKey(background) }
        func post(_ code: CGKeyCode, down: Bool, text: String?) throws {
            guard let event = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else {
                throw BetaScanError.inputSynthesisFailed
            }
            if shift { event.flags.insert(.maskShift) }
            if let text {
                let units = Array(text.utf16)
                event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            }
            if let background {
                BackgroundInput.postKey(event, to: background)
            } else {
                event.post(tap: .cghidEventTap)
            }
        }
        let shiftKey: CGKeyCode = 56
        if shift { try post(shiftKey, down: true, text: nil) }
        try post(code, down: true, text: text)
        try await Task.sleep(for: .milliseconds(20))
        try post(code, down: false, text: text)
        if shift { try post(shiftKey, down: false, text: nil) }
    }

    /// The key (ANSI US layout) that types `character`, and whether it needs Shift.
    private static func usKey(for character: Character) -> (code: CGKeyCode, shift: Bool)? {
        let plain: [Character: CGKeyCode] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9,
            "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
            "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26,
            "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35,
            "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44,
            "n": 45, "m": 46, ".": 47, " ": 49, "`": 50,
        ]
        let shifted: [Character: Character] = [
            "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8",
            "(": "9", ")": "0", "_": "-", "+": "=", ":": ";", "\"": "'", "<": ",", ">": ".",
            "?": "/", "~": "`", "|": "\\", "{": "[", "}": "]",
        ]
        if let code = plain[character] { return (code, false) }
        if let base = shifted[character], let code = plain[base] { return (code, true) }
        if character.isUppercase, let lower = character.lowercased().first, let code = plain[lower] {
            return (code, true)
        }
        return nil
    }

    /// Posts a mouse move, then a mouseDown/mouseUp pair at `point` —
    /// indistinguishable to the receiving app from a real click. iPhone
    /// Mirroring ignores events posted straight to its process (`postToPid`),
    /// so the click goes through the HID tap and moves the real cursor; it's
    /// decoupled from the mouse during the click and warped back to where it
    /// was afterward.
    private func postTap(at point: CGPoint) async throws {
        try await withDetachedCursor { post in
            try post(.mouseMoved, point)
            try await Task.sleep(for: .milliseconds(20))
            try post(.leftMouseDown, point)
            try await Task.sleep(for: .milliseconds(40))
            try post(.leftMouseUp, point)
        }
    }

    /// Posts a mouseDown at `start`, interpolated mouseDragged events toward
    /// `end` spread over `duration`, then a mouseUp — a real-looking drag.
    private func postDrag(from start: CGPoint, to end: CGPoint, duration: Duration, steps: Int = 12) async throws {
        try await withDetachedCursor { post in
            try post(.mouseMoved, start)
            try await Task.sleep(for: .milliseconds(20))
            try post(.leftMouseDown, start)
            let stepDelay = duration / steps
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                try post(.leftMouseDragged, point)
                try await Task.sleep(for: stepDelay)
            }
            // A brief hold before release keeps iOS from reading the final
            // sample's velocity as a flick when a plain pan was intended.
            try await Task.sleep(for: .milliseconds(30))
            try post(.leftMouseUp, end)
        }
    }

    /// Runs `body` with the cursor decoupled from the mouse, handing it a
    /// poster for HID-level mouse events; warps the cursor back to where it
    /// was afterward so the user's pointer doesn't end up in Mirroring.
    /// With background input on, the poster instead sends each event straight
    /// to the mirroring window and the cursor is left alone.
    private func withDetachedCursor(
        _ body: (_ post: (CGEventType, CGPoint) throws -> Void) async throws -> Void
    ) async throws {
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw BetaScanError.inputSynthesisFailed
        }
        if usesBackgroundInput {
            if backgroundTarget == nil { _ = try await raiseMirroringIfNeeded() }
            if var background = backgroundTarget {
                guard let frame = Self.liveFrame(ofWindow: background.windowID) else { throw ScanError.windowNotFound }
                background.origin = frame.origin
                // Re-asserted every gesture: a click elsewhere takes active and key status away.
                let previous = BackgroundInput.activateWithoutRaising(background)
                defer { if let previous { BackgroundInput.restore(previous) } }
                BackgroundInput.makeKey(background)
                let eventNumber = Int64.random(in: 1...Int64(Int32.max))
                try await body { type, point in
                    try BackgroundInput.postMouse(type, at: point, to: background, eventNumber: eventNumber, source: source)
                }
                return
            }
        }
        source.localEventsSuppressionInterval = 0
        let originalLocation = CGEvent(source: nil)?.location
        CGAssociateMouseAndMouseCursorPosition(0)
        defer {
            if let originalLocation {
                CGWarpMouseCursorPosition(originalLocation)
            }
            CGAssociateMouseAndMouseCursorPosition(1)
        }
        func post(_ type: CGEventType, _ point: CGPoint) throws {
            guard let event = CGEvent(
                mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left
            ) else {
                throw BetaScanError.inputSynthesisFailed
            }
            event.post(tap: .cghidEventTap)
        }
        try await body(post)
    }
}

// MARK: - Auto-advance model

@MainActor
@Observable
final class AutoAdvanceModel {
    /// Master toggle; off by default so opening Beta Scan doesn't start
    /// swiping through the box unexpectedly.
    var isEnabled = false
    /// Per-league stop criteria: auto-advance stops once the current
    /// Pokémon ranks `maxRank` or better in a league *and* its build there
    /// reaches at least `minCP`.
    struct LeagueCriteria: Codable {
        var maxRank: Int
        var minCP: Int
    }
    private static let defaultCriteria: [CheckLeague: LeagueCriteria] = [
        .great: LeagueCriteria(maxRank: 100, minCP: 1400),
        .ultra: LeagueCriteria(maxRank: 100, minCP: 2300),
        .master: LeagueCriteria(maxRank: 100, minCP: 3000),
    ]
    private static let criteriaDefaultsKey = "betaScan.autoAdvanceCriteria"

    /// Persisted to UserDefaults (keyed by league cap) on every change.
    var criteria: [CheckLeague: LeagueCriteria] {
        didSet {
            let encodable = Dictionary(uniqueKeysWithValues: criteria.map { (String($0.key.rawValue), $0.value) })
            if let data = JSONFileStore.encode(encodable) {
                UserDefaults.standard.set(data, forKey: Self.criteriaDefaultsKey)
            }
        }
    }

    init() {
        var loaded = Self.defaultCriteria
        if let data = UserDefaults.standard.data(forKey: Self.criteriaDefaultsKey),
           let stored = JSONFileStore.decode([String: LeagueCriteria].self, from: data) {
            for (key, value) in stored {
                if let raw = Int(key), let league = CheckLeague(rawValue: raw) { loaded[league] = value }
            }
        }
        criteria = loaded
    }
    static let criteriaLeagues: [CheckLeague] = [.great, .ultra, .master]

    private func criteriaBinding(_ league: CheckLeague) -> LeagueCriteria {
        criteria[league] ?? LeagueCriteria(maxRank: 0, minCP: 0)
    }

    func maxRankBinding(_ league: CheckLeague) -> Binding<Int> {
        Binding(
            get: { self.criteriaBinding(league).maxRank },
            set: { self.criteria[league, default: self.criteriaBinding(league)].maxRank = $0 })
    }

    func minCPBinding(_ league: CheckLeague) -> Binding<Int> {
        Binding(
            get: { self.criteriaBinding(league).minCP },
            set: { self.criteria[league, default: self.criteriaBinding(league)].minCP = $0 })
    }
    /// Why auto-advance stopped or is holding off; cleared when it resumes.
    var pausedReason: String?
    /// Set when the swipe itself fails — kept apart from the scan's live
    /// status so a swipe failure doesn't hide the Pokémon just found.
    var swipeError: String?
    /// True when `swipeError` is the missing-Accessibility case, so the view
    /// can offer a shortcut into System Settings.
    var swipeErrorNeedsAccessibility = false

    /// Only used for input synthesis; capture/OCR live on ScanModel's own scanner.
    private let scanner = ScreenScanner()

    func setEnabled(_ enabled: Bool) {
        isEnabled = enabled
        if !enabled { pausedReason = nil }
    }

    /// Hooks into `scan` so each newly committed reading can trigger a swipe.
    func attach(to scan: ScanModel, store: RankingsStore) {
        scan.onReadingCommitted = { [weak self, weak scan] in
            guard let self, let scan else { return }
            await self.handleCommittedReading(scan: scan, store: store)
        }
    }

    func detach(from scan: ScanModel) {
        scan.onReadingCommitted = nil
        isEnabled = false
        pausedReason = nil
    }

    /// Swipes to the next Pokémon once the scan has determined a species and
    /// IVs — never on a still-resolving or unrecognized read. Turns itself
    /// off once the current Pokémon's best rank meets `threshold`, so a good
    /// find can't start swiping again on its own. Holds off (without
    /// disabling) while the mouse is outside the mirroring window, since a
    /// swipe visibly relocates the real cursor.
    private func handleCommittedReading(scan: ScanModel, store: RankingsStore) async {
        guard isEnabled else { return }
        guard case .found(let live) = scan.liveStatus, live.speciesId != nil else { return }
        let barsComplete = live.barIVs?.atk != nil && live.barIVs?.def != nil && live.barIVs?.hp != nil
        guard barsComplete || !live.candidates.isEmpty else { return }
        let criteria = criteria
        let hit = scan.bestRankHit(store: store) { league, result in
            guard let c = criteria[league] else { return false }
            return result.rank <= c.maxRank && result.combo.cp >= c.minCP
        }
        if let hit {
            pausedReason = "Rank #\(hit.rank) in \(hit.league.title) League as \(hit.speciesName) — auto-advance stopped."
            isEnabled = false
            return
        }
        guard scan.bestRankHit(store: store) != nil else { return }
        pausedReason = nil
        if !(await performSwipe()) {
            // Swiping is broken (e.g. permission not granted) — stop
            // retrying and surfacing the same failure over and over.
            isEnabled = false
        }
    }

    /// Fires one swipe regardless of the toggle — backs "Tap Next".
    func advanceManually() {
        Task { await performSwipe() }
    }

    @discardableResult
    private func performSwipe() async -> Bool {
        do {
            try await scanner.tapNextPokemon()
            swipeError = nil
            swipeErrorNeedsAccessibility = false
            return true
        } catch BetaScanError.accessibilityDenied {
            swipeError = BetaScanError.accessibilityDenied.localizedDescription
            swipeErrorNeedsAccessibility = true
        } catch let error as LocalizedError {
            swipeError = error.errorDescription
            swipeErrorNeedsAccessibility = false
        } catch {
            swipeError = "Couldn't send the tap: \(error.localizedDescription)"
            swipeErrorNeedsAccessibility = false
        }
        return false
    }
}

// MARK: - Content column

/// The regular live scan view with the auto-advance controls above it.
/// The opt-in for `BackgroundInput`, shared by every screen that drives the phone.
struct BackgroundInputToggle: View {
    @AppStorage(BackgroundInput.defaultsKey) private var isOn = false

    var body: some View {
        Toggle("Background Input", isOn: $isOn)
            .help("Experimental: send taps straight to the iPhone Mirroring window without raising it or moving the pointer.")
    }
}

struct BetaScanLiveView: View {
    let store: RankingsStore
    let model: ScanModel
    @Bindable var autoAdvance: AutoAdvanceModel

    var body: some View {
        VStack(spacing: 0) {
            ScanToggleButton(store: store, model: model)
                .padding(.horizontal, 20)
                .padding(.top, 12)
            controls
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            Divider()
            ScanLiveView(store: store, model: model, showsScanButton: false)
        }
        .navigationTitle("Beta Scan")
        .onAppear { autoAdvance.attach(to: model, store: store) }
        .onDisappear { autoAdvance.detach(from: model) }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom) {
                Toggle("Auto-Advance", isOn: Binding(
                    get: { autoAdvance.isEnabled },
                    set: { autoAdvance.setEnabled($0) }
                ))
                .toggleStyle(.switch)
                BackgroundInputToggle()
                    .toggleStyle(.switch)
                Spacer()
                Button("Tap Next") { autoAdvance.advanceManually() }
                    .buttonStyle(.bordered)
            }
            if autoAdvance.isEnabled {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(AutoAdvanceModel.criteriaLeagues) { league in
                        HStack(spacing: 6) {
                            Text("\(league.short): pause at rank")
                            TextField("Rank", value: autoAdvance.maxRankBinding(league), format: .number)
                                .frame(width: 50)
                                .textFieldStyle(.roundedBorder)
                                .labelsHidden()
                            Text("or better, CP ≥")
                            TextField("CP", value: autoAdvance.minCPBinding(league), format: .number)
                                .frame(width: 60)
                                .textFieldStyle(.roundedBorder)
                                .labelsHidden()
                        }
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            if let reason = autoAdvance.pausedReason {
                Label(reason, systemImage: "pause.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let error = autoAdvance.swipeError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                if autoAdvance.swipeErrorNeedsAccessibility {
                    Button("Open Accessibility Settings") { openAccessibilitySettings() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
        }
    }

    /// Deep-links straight to Privacy & Security → Accessibility.
    private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
}

#endif
