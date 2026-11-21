//
//  BattleDriver.swift
//  PokeParty
//
//  Phase 6 of the practice battler (docs/PLAN_practice_battler.md): the bot taps.
//  The Battle HUD's Read Screen runs the shadow battler on the phone's screen;
//  with Drive on, each snapshot asks it for its planned action
//  (`ShadowBattler.plannedAction`) and this carries it out through the
//  scanner's input session — one action at a time:
//    fast moves   a tap on open field every `fastMoveInterval`
//    a throw      a tap on the ready button, then the charge-up minigame: one
//                 long circling stroke until "EXCELLENT!" or the move's banner
//                 shows, the buttons come back, or `minigameLimit` passes
//    shields      the shield icon / NOT NOW
//    switches     the forced prompt's option; a bench card for a voluntary one
//  Each tap is also handed to the shadow battler as a click, so its trackers
//  know what was done (a throw, a shield) without waiting for the screen.
//
//  The bot owns the mouse while driving. Esc stops it, and it stops by itself
//  when a battle ends. Non-App Store builds only, like the rest of Beta Scan.
//

#if os(macOS) && BETA_SCAN

import AppKit
import Foundation

@MainActor
final class BattleDriver {
    /// Between fast-move taps. A human taps every ~0.17 s; the game queues one fast move at a time.
    static let fastMoveInterval: TimeInterval = 0.2
    /// The same shield / pick / switch isn't tapped again this soon (the screen takes a moment to change).
    static let repeatGuard: TimeInterval = 2.5
    /// Longest charge-up stroke (a human's lasts 5–6.5 s, ending on EXCELLENT).
    static let minigameLimit: Duration = .seconds(7)
    /// The minigame shows a moment after the button is pressed; the stroke starts after this.
    static let minigameDelay: Duration = .milliseconds(600)

    private(set) var isDriving = false
    /// What it did last ("Threw Ice Beam", "Shielded"), for the HUD.
    private(set) var lastAction: String?
    /// Why it stopped, if it stopped by itself.
    private(set) var stopReason: String?
    var onChange: (() -> Void)?

    private let scanner: ScreenScanner
    private var busy = false
    private var lastFastTap: TimeInterval = -100
    private var lastDone: (action: ShadowBattler.Action, t: TimeInterval)?
    private var keyMonitor: Any?
    /// Set from the snapshots while a stroke runs: the minigame is over.
    private let minigameOver = Flag()

    init(scanner: ScreenScanner) {
        self.scanner = scanner
    }

    func start() async throws {
        guard !isDriving else { return }
        try await scanner.beginInputSession()
        isDriving = true
        stopReason = nil
        lastAction = nil
        // Esc (anywhere — the phone's window is frontmost while driving) stops it.
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard event.keyCode == 53 else { return }
            MainActor.assumeIsolated { self?.stop(reason: "Esc pressed") }
        }
        onChange?()
    }

    func stop(reason: String? = nil) {
        guard isDriving else { return }
        isDriving = false
        stopReason = reason
        minigameOver.set()
        if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
        keyMonitor = nil
        Task { await scanner.endInputSession() }
        onChange?()
    }

    /// Called with each snapshot after the shadow battler has seen it. `t` is the shadow battler's clock.
    func step(_ shadow: inout ShadowBattler, snapshot: BattleSnapshot, reader: ShadowReader, at t: TimeInterval) {
        guard isDriving else { return }
        // The minigame's end: the rating has topped out, or the move went off.
        if let lines = snapshot.screenText,
           lines.contains(where: { $0.text.uppercased().hasPrefix("EXCELLENT") || $0.text.lowercased().contains(" used ") }) {
            minigameOver.set()
        }
        if snapshot.result != nil {
            stop(reason: "the battle ended")
            return
        }
        guard !busy, let action = shadow.plannedAction(at: t) else { return }
        if action == .fastMove {
            guard t - lastFastTap >= Self.fastMoveInterval else { return }
            lastFastTap = t
        } else if let done = lastDone, done.action.key == action.key, t - done.t < Self.repeatGuard {
            return
        }
        guard let point = reader.windowPoint(screenX: action.target.x, y: action.target.y) else { return }
        lastDone = (action, t)
        // The shadow battler hears about the tap now, as if the human had made it.
        shadow.click(x: action.target.x, y: action.target.y, at: t)
        if action != .fastMove { lastAction = Self.describe(action); onChange?() }
        busy = true
        let scanner = scanner, flag = minigameOver
        Task { [weak self] in
            do {
                _ = try await scanner.tapInSession(x: point.x, y: point.y)
                if case .charge = action {
                    flag.reset()
                    try await Task.sleep(for: Self.minigameDelay)
                    let path = Self.strokePath(reader: reader)
                    try await scanner.strokeInSession(path: path, maxDuration: Self.minigameLimit) { flag.isSet }
                }
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            self?.busy = false
        }
    }

    /// A circle round the middle of the screen (where a human's stroke goes: x 0.3–0.65, y 0.45–0.8), in
    /// window fractions, about 0.4 s per lap.
    private static func strokePath(reader: ShadowReader) -> [CGPoint] {
        (0..<24).compactMap { i in
            let angle = Double(i) / 24 * 2 * .pi
            return reader.windowPoint(screenX: 0.48 + 0.15 * cos(angle), y: 0.62 + 0.12 * sin(angle))
                .map { CGPoint(x: $0.x, y: $0.y) }
        }
    }

    private static func describe(_ action: ShadowBattler.Action) -> String {
        switch action {
        case .fastMove: "Fast move"
        case .charge(_, _, let move): "Threw \(move)"
        case .shield(let shield): shield ? "Shielded" : "Not now"
        case .pick(_, let name): "Picked \(name)"
        case .switchTo(_, let name): "Switched to \(name)"
        }
    }

}

/// A flag the charge-up stroke polls from another task.
nonisolated private final class Flag: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
    func reset() { lock.withLock { value = false } }
}

#endif
