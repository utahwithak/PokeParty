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
//                 shows, or `minigameLimit` passes. If they threw at the same
//                 moment and won the priority tie (CMP), their move comes first:
//                 the stroke stops for their shield prompt, which is answered,
//                 and starts again once it's gone — ours follows theirs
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

    /// After their move's prompt goes, their animation runs before our minigame comes back.
    static let resumeDelay: TimeInterval = 1.5
    /// If the buttons still show this long after a charge tap, it didn't throw.
    static let throwCheck: TimeInterval = 1.5
    /// A throw still waiting for its minigame is given up after this long (the buttons came back, or it was lost).
    static let pendingLimit: TimeInterval = 20

    /// Charged moves' types by `EnergyTracker.key(name)`, for picking the recorded gesture (set by the host).
    var moveTypes: [String: String] = [:]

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
    /// Set from the snapshots while a stroke runs: stop it (the minigame is over, or their shield prompt is up).
    private let minigameOver = Flag()
    /// A throw of ours whose minigame isn't done: when it was tapped, and whether a stroke is running for it.
    private var pendingCharge: (move: String, t: TimeInterval)?
    private var stroking = false
    /// The pending throw is lethal even undercharged: the minigame stops at the first rating.
    private var undercharging = false
    /// When their shield prompt was last seen (a CMP loss: our minigame resumes after it).
    private var promptSeenAt: TimeInterval = -100

    init(scanner: ScreenScanner) {
        self.scanner = scanner
    }

    func start() async throws {
        guard !isDriving else { return }
        try await scanner.beginInputSession()
        // Make the phone's own window key: a click on a window that isn't can just activate it (Device Hub
        // has several), so the first taps would go nowhere.
        try? await scanner.focusMirroringWindow()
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
        // The minigame's end: the rating has topped out, or our move went off. (Their "… used …" banner after a
        // lost CMP tie isn't ours: the name before " used " must be our Pokémon's.)
        if let lines = snapshot.screenText, lines.contains(where: { line in
            if line.text.uppercased().hasPrefix("EXCELLENT") { return true }
            if undercharging, line.text.uppercased().hasPrefix("NICE") { return true }
            guard let r = line.text.range(of: " used ", options: .caseInsensitive), let mine = shadow.switches.activeName else { return false }
            return ShadowBattler.samePokemon(String(line.text[..<r.lowerBound]), mine)
        }) {
            minigameOver.set()
            pendingCharge = nil
        }
        // Their charged move came first (they won the tie): stop stroking, answer the shield, resume after.
        if snapshot.shieldPrompt != nil {
            promptSeenAt = t
            if stroking { minigameOver.set() }
        }
        if let pending = pendingCharge, t - pending.t > Self.pendingLimit {
            pendingCharge = nil
        } else if let pending = pendingCharge, !shadow.energy.moves.isEmpty, t - pending.t > Self.throwCheck,
                  promptSeenAt < pending.t {
            // The buttons never went: the tap didn't throw. Stop the stroke and carry on with fast moves.
            pendingCharge = nil
            minigameOver.set()
            shadow.throwDidNotGo()
            lastAction = "Throw didn't go"
            onChange?()
        }
        if snapshot.result != nil {
            stop(reason: "the battle ended")
            return
        }
        // Our minigame back after their move: stroke again.
        if let pending = pendingCharge, !busy, shadow.shields.prompt == nil, shadow.energy.moves.isEmpty,
           t - promptSeenAt >= Self.resumeDelay, promptSeenAt > pending.t {
            runStroke(reader: reader, delay: .zero, move: pending.move, fromTap: false)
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
        let scanner = scanner
        Task { [weak self] in
            do {
                _ = try await scanner.tapInSession(x: point.x, y: point.y)
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            guard let self else { return }
            busy = false
            if case .charge(_, _, let move, let under) = action, isDriving {
                pendingCharge = (move, t)
                undercharging = under
                runStroke(reader: reader, delay: Self.minigameDelay, move: move, fromTap: true)
            }
        }
    }

    /// The charge-up minigame, until it ends, their prompt interrupts, or the time's up: the human's recorded
    /// gesture for the move's type (`MinigameGestures`, replayed from the button tap — or from its first stroke
    /// when resuming after their move), then the circle for whatever time is left; the circle alone for a type
    /// with no recording.
    private func runStroke(reader: ShadowReader, delay: Duration, move: String, fromTap: Bool) {
        busy = true
        stroking = true
        minigameOver.reset()
        let scanner = scanner, flag = minigameOver
        let gesture = moveTypes[EnergyTracker.key(move)].flatMap { MinigameGestures.shared[$0] }
            .map { points -> [ScreenScanner.GesturePoint] in
                // Resuming: start at its first stroke, not after the human's wait for "Get Ready!".
                let shift = fromTap ? 0 : (points.first?.t ?? 0)
                return points.compactMap { p in
                    reader.windowPoint(screenX: p.x, y: p.y).map { ScreenScanner.GesturePoint(t: p.t - shift, x: $0.x, y: $0.y, down: p.down) }
                }
            }
        Task { [weak self] in
            do {
                if let gesture, !gesture.isEmpty {
                    try await scanner.gestureInSession(gesture) { flag.isSet }
                } else {
                    try await Task.sleep(for: delay)
                }
                if !flag.isSet {
                    let path = Self.strokePath(reader: reader)
                    try await scanner.strokeInSession(path: path, maxDuration: Self.minigameLimit) { flag.isSet }
                }
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            self?.stroking = false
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
        case .charge(_, _, let move, let under): under ? "Threw \(move) (undercharged)" : "Threw \(move)"
        case .shield(let shield): shield ? "Shielded" : "Not now"
        case .pick(_, let name): "Picked \(name)"
        case .switchTo(_, let name): "Switched to \(name)"
        }
    }

}

/// The human's charge-up gestures, one per move type (Resources/minigame_strokes.json, extracted from the
/// Mirroring recordings by `tools/practice-battler/bin/bubbles --strokes`: each the quickest to EXCELLENT).
/// Points are seconds since the button tap and screen fractions.
nonisolated enum MinigameGestures {
    struct Point: Sendable { var t: Double; var x: Double; var y: Double; var down: Bool }

    static let shared: [String: [Point]] = {
        guard let url = Bundle.main.url(forResource: "minigame_strokes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [:] }
        return json.compactMapValues { entry in
            (entry["points"] as? [[Double]])?.compactMap { p in p.count == 4 ? Point(t: p[0], x: p[1], y: p[2], down: p[3] > 0) : nil }
        }
    }()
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
