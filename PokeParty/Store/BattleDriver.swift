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
//                 held stroke that steers at the bubbles seen on screen
//                 (`BubbleReader` → `BubbleTracker`), circling the middle when
//                 none are seen, until "EXCELLENT!" or the move's banner shows, or
//                 `minigameLimit` passes. If they threw at the same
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
    /// A shield answer is retried this often while the offer is still up, at most `shieldTries` taps per offer.
    static let shieldRetry: TimeInterval = 0.7
    static let shieldTries = 3

    private static func guardTime(for action: ShadowBattler.Action) -> TimeInterval {
        if case .shield = action { return shieldRetry }
        return repeatGuard
    }
    /// Longest charge-up stroke (a human's lasts 5–6.5 s, ending on EXCELLENT).
    static let minigameLimit: Duration = .milliseconds(8500)
    /// If the buttons still show this long after a charge tap, it didn't throw.
    static let throwCheck: TimeInterval = 1.5
    /// A throw still waiting for its minigame is given up after this long (the buttons came back, or it was lost).
    static let pendingLimit: TimeInterval = 20

    /// Follow the human's recorded gesture for the type when no bubble is seen (else the circle). Off: the circle
    /// did better live.
    static let followGestures = false
    /// Charged moves' types by `EnergyTracker.key(name)`, for picking the recorded gesture (set by the host).
    var moveTypes: [String: String] = [:]

    private(set) var isDriving = false
    /// What it did last ("Threw Ice Beam", "Shielded"), for the HUD.
    private(set) var lastAction: String?
    /// Why it stopped, if it stopped by itself.
    private(set) var stopReason: String?
    var onChange: (() -> Void)?
    /// Each charge-up stroke's steering log (`BubbleTracker.drainLog`), for the recording.
    var onStrokeLog: (([String]) -> Void)?

    private let scanner: ScreenScanner
    private var busy = false
    private var lastFastTap: TimeInterval = -100
    /// Taps on the current shield offer.
    private var shieldTries = 0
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
    /// When "Get Ready!" was read for the pending throw (our minigame is starting).
    private var getReadyAt: TimeInterval?
    /// The stroke starts this long after "Get Ready!" (the bubbles follow it), or after `minigameFallback` with no banner read.
    static let getReadyLead: TimeInterval = 0.4
    static let minigameFallback: TimeInterval = 1.8
    /// After their move (a lost CMP tie) the fallback waits longer: the gaps between their prompt, "… used …",
    /// "BLOCKED!" and our "Get Ready!" run up to ~3 s, and a stroke started in one swipes over their animation.
    static let minigameFallbackAfterTheirs: TimeInterval = 5
    /// Who was out when the pending throw was tapped (party slot): if that changes (a faint, the last one sent in),
    /// it's gone. The tracker's slot, not the header's name — OCR slips ("apras") would drop a throw that's coming.
    private var pendingActive: Int?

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
        } else if snapshot.shieldPromptShowing == true || Self.showsTheirMove(snapshot, mine: shadow.switches.activeName) {
            // Their move is still playing out after the prompt (its band, "… used …", "BLOCKED!"): ours, if it's
            // queued, comes after it, so the wait for our minigame counts from here.
            promptSeenAt = t
        }
        if let pending = pendingCharge, t - pending.t > Self.pendingLimit {
            pendingCharge = nil
        } else if pendingCharge != nil, let was = pendingActive, let now = shadow.switches.active, was != now {
            // Ours fainted to their move before ours went (or the tap missed and a switch went): nothing to swipe for.
            pendingCharge = nil
            minigameOver.set()
            lastAction = "Throw lost (\(shadow.switches.roster[was] ?? "ours") went out)"
            onChange?()
        } else if let pending = pendingCharge, !shadow.energy.moves.isEmpty, t - max(pending.t, promptSeenAt) > Self.throwCheck {
            // The buttons never went, or came back once their move was over: the tap didn't throw (a tap as they
            // threw is lost). Stop the stroke — a fallback one may be running — and carry on with fast moves.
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
        // Our minigame starts when "Get Ready!" shows — not on a timer after the tap: if they won the tie their move
        // comes first (the prompt), and if the tap didn't take nothing comes. Without the banner read, 2.5 s after the
        // tap (or after their prompt went) with the buttons gone and no prompt up.
        if pendingCharge != nil, let lines = snapshot.screenText,
           lines.contains(where: { $0.text.uppercased().filter(\.isLetter).hasPrefix("GETREADY") }) {
            getReadyAt = t
        }
        if let pending = pendingCharge, !busy, !stroking, shadow.shields.prompt == nil, snapshot.shieldPrompt == nil,
           shadow.energy.moves.isEmpty {
            let since = max(pending.t, promptSeenAt)
            if let ready = getReadyAt, ready > since - 0.1, t - ready >= Self.getReadyLead {
                getReadyAt = nil
                runStroke(reader: reader, move: pending.move, fromTap: promptSeenAt < pending.t)
                return
            }
            let fallback = promptSeenAt < pending.t ? Self.minigameFallback : Self.minigameFallbackAfterTheirs
            if getReadyAt == nil, t - since >= fallback {
                runStroke(reader: reader, move: pending.move, fromTap: promptSeenAt < pending.t)
                return
            }
        }
        // Waiting for our minigame: no taps (only a shield answer, if their move came first).
        if pendingCharge != nil, !stroking, shadow.shields.prompt == nil, snapshot.shieldPrompt == nil,
           shadow.switches.prompt == nil { return }
        guard !busy, let action = shadow.plannedAction(at: t) else { return }
        if case .switchTo = action, shadow.energy.moves.isEmpty {
            // A switch card only answers while the battle is live (the move buttons showing): not in a minigame,
            // a charged move's animation or their shield prompt, when the bot's taps were lost.
            return
        }
        if action == .fastMove {
            // No taps while a throw's minigame is still to come or under way: only the stroke touches the screen.
            guard pendingCharge == nil, t - lastFastTap >= Self.fastMoveInterval else { return }
            lastFastTap = t
        } else if let done = lastDone, done.action.key == action.key, t - done.t < Self.guardTime(for: action) {
            return
        }
        if case .shield = action {
            // A shield tap that didn't take is tried again while the offer is still up, a few times. (Taps more
            // than a few seconds apart are different offers.)
            let sameOffer = lastDone.map { $0.action.key == action.key && t - $0.t < 3 } ?? false
            if sameOffer, shieldTries >= Self.shieldTries { return }
            shieldTries = sameOffer ? shieldTries + 1 : 1
        }
        guard let point = reader.windowPoint(screenX: action.target.x, y: action.target.y) else { return }
        lastDone = (action, t)
        // The shadow battler hears about the tap now, as if the human had made it — except a shield answer: that's
        // only known to have taken when the prompt goes (and the count drops), so the offer keeps asking until then.
        if case .shield = action {} else { shadow.click(x: action.target.x, y: action.target.y, at: t) }
        if action != .fastMove { lastAction = Self.describe(action); onChange?() }
        busy = true
        let scanner = scanner, activeSlot = shadow.switches.active
        Task { [weak self] in
            do {
                _ = try await scanner.tapInSession(x: point.x, y: point.y)
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            guard let self else { return }
            busy = false
            if case .charge(_, _, let move, let under) = action, isDriving {
                // The stroke waits for "Get Ready!" (see `step`).
                pendingCharge = (move, t)
                pendingActive = activeSlot
                undercharging = under
                getReadyAt = nil
            }
        }
    }

    /// The charge-up minigame, until it ends, their prompt interrupts, or the time's up: the human's recorded
    /// gesture for the move's type (`MinigameGestures`, replayed from the button tap — or from its first stroke
    /// when resuming after their move), then the circle for whatever time is left; the circle alone for a type
    /// with no recording.
    private func runStroke(reader: ShadowReader, move: String, fromTap: Bool) {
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
        // Steering: chase the bubbles seen on screen; with none, follow the recorded gesture (or the circle).
        let tracker = BubbleTracker()
        reader.readBubbles { bubbles, t in
            tracker.update(bubbles.compactMap { b in reader.windowPoint(screenX: b.x, y: b.y).map { CGPoint(x: $0.x, y: $0.y) } }, at: t)
        }
        let ellipse = moveTypes[EnergyTracker.key(move)].flatMap { MinigameGestures.ellipses[$0] }
        let circle = Self.strokePath(reader: reader, around: ellipse)
        // Fire (hold in the middle) and fairy (one ring) hit every bubble by the pattern alone: chasing pulls off it.
        let chase = ellipse?.chase ?? true
        let path = (gesture ?? []).filter(\.down)
        let useGesture = Self.followGestures
        let base: @Sendable (Double) -> CGPoint = { elapsed in
            // The circle — it reached EXCELLENT on all 10 throws of the first two driven battles (water included);
            // the recorded gesture instead only with `followGestures` (it missed bubbles on water).
            if useGesture, let last = path.last, elapsed <= last.t, let p = path.last(where: { $0.t <= elapsed }) ?? path.first {
                return CGPoint(x: p.x, y: p.y)
            }
            if !circle.isEmpty { return circle[Int(elapsed / 0.016) % circle.count] }
            return CGPoint(x: 0.5, y: 0.6)
        }
        Task { [weak self] in
            do {
                if !flag.isSet {
                    try await scanner.steerInSession(maxDuration: Self.minigameLimit, base: base,
                                                     target: { chase ? tracker.target(near: $0) : nil }, shouldStop: { flag.isSet })
                }
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            reader.readBubbles(nil)
            self?.onStrokeLog?(tracker.drainLog(move: move))
            self?.stroking = false
            self?.busy = false
        }
    }

    /// Their charged move on screen past its prompt: "BLOCKED!", or a "… used …" banner naming anyone but ours.
    private static func showsTheirMove(_ snapshot: BattleSnapshot, mine: String?) -> Bool {
        guard let lines = snapshot.screenText else { return false }
        return lines.contains { line in
            let text = line.text.uppercased()
            if text.hasPrefix("BLOCKED") || text.contains("ATTACK INCOMING") || text.contains("PROTECT SHIELD")
                || text.hasPrefix("NOT NOW") { return true }
            guard let r = line.text.range(of: " used ", options: .caseInsensitive) else { return false }
            return mine.map { !ShadowBattler.samePokemon(String(line.text[..<r.lowerBound]), $0) } ?? false
        }
    }

    /// An ellipse round where the human swipes for the move's type (`MinigameGestures.ellipses`), else round the
    /// middle of the screen (x 0.3–0.65, y 0.45–0.8), in window fractions, about 0.4 s per lap. Zero radii hold
    /// the finger still.
    private static func strokePath(reader: ShadowReader, around ellipse: MinigameGestures.Ellipse? = nil) -> [CGPoint] {
        let e = ellipse ?? MinigameGestures.Ellipse(x: 0.48, y: 0.62, rx: 0.15, ry: 0.12)
        return (0..<e.lapPoints).compactMap { i in
            // Screen y points down, so a rising angle runs clockwise on screen.
            let angle = Double(i) / Double(e.lapPoints) * 2 * .pi * (e.clockwise ? 1 : -1)
            return reader.windowPoint(screenX: e.x + e.rx * cos(angle), y: e.y + e.ry * sin(angle))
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

/// The minigame's bubbles as the stroke should see them (window fractions): the reader's detections minus white
/// patches that don't move and our own swipe trail (where the cursor was in the last `trailFor`) — each led by
/// `lead` along its motion, since a frame is ~0.05 s old when read and a move takes ~0.14 s to show. The stroke
/// sticks with one bubble until it reaches it (`target(near:)`).
nonisolated final class BubbleTracker: @unchecked Sendable {   // guarded by `lock`
    static let lead: TimeInterval = 0.25
    static let fingerRadius = 0.05
    /// The trail shows the cursor's path this far back (capture + display lag).
    static let trailFor: TimeInterval = 0.5
    /// A target older than this is dropped (the bubble popped or flew off).
    static let maxAge: TimeInterval = 0.3

    /// Motion is measured against the frame about this long before (at 30 fps, a few frames: less noisy than one).
    static let motionSpan: TimeInterval = 0.1

    private let lock = NSLock()
    /// Recent frames' detections (all, for the static test; moving ones, for motion), newest last.
    private var frames: [(all: [CGPoint], moving: [CGPoint], t: TimeInterval)] = []
    private var targets: [(point: CGPoint, t: TimeInterval)] = []

    func update(_ points: [CGPoint], at t: TimeInterval) {
        lock.withLock {
            // Static: near a detection in most recent frames (within 0.3 s).
            let recent = frames.filter { t - $0.t <= 0.3 }
            let moving = points.filter { p in
                recent.count < 3 || recent.filter { f in f.all.contains { hypot($0.x - p.x, $0.y - p.y) < 0.025 } }.count * 2 < recent.count
            }
            // Lead each along its motion since the frame ~`motionSpan` ago, when it can be matched there.
            let back = frames.last { t - $0.t >= Self.motionSpan } ?? frames.first
            targets = moving.map { p in
                guard let back, t - back.t > 0.01,
                      let q = back.moving.min(by: { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) }),
                      hypot(q.x - p.x, q.y - p.y) < 1.5 * (t - back.t) else { return (p, t) }
                let k = Self.lead / (t - back.t)
                return (CGPoint(x: p.x + (p.x - q.x) * k, y: p.y + (p.y - q.y) * k), t)
            }
            frames.append((points, moving, t))
            frames.removeAll { t - $0.t > 0.5 }
        }
    }

    /// The bubble the stroke is going for: it sticks with one (the nearest live target to where that one was)
    /// until the cursor reaches it — then it's taken as hit and the next nearest is chosen — or it's lost.
    /// Choosing the nearest afresh every step had the cursor turn away just short of each bubble.
    func target(near cursor: CGPoint) -> CGPoint? {
        lock.withLock {
            let now = ProcessInfo.processInfo.systemUptime
            func d(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
            popped.removeAll { now - $0.t > Self.poppedFor }
            // Reached the one it was going for: that's a hit.
            if let reached = current, d(reached, cursor) < Self.reach {
                popped.append((reached, now))
                current = nil
            }
            trail.append((cursor, now))
            trail.removeAll { now - $0.t > Self.trailFor }
            // Not our own swipe trail / touch ring (it shows where the cursor was a moment ago), and not a bubble
            // just hit.
            let live = targets.filter { target in
                now - target.t <= Self.maxAge
                    && !trail.contains { d($0.point, target.point) < Self.fingerRadius }
                    && !popped.contains { d($0.point, target.point) < Self.sameBubble }
            }.map(\.point)
            if let current, let next = live.min(by: { d($0, current) < d($1, current) }), d(next, current) < Self.sameBubble {
                self.current = next
            } else {
                current = live.min { d($0, cursor) < d($1, cursor) }
            }
            if now - (log.last?.t ?? -1) >= 0.05 { log.append((now, cursor, current, live.count)) }
            return current
        }
    }

    /// Within this of the cursor a target counts as reached (the swipe passes through the bubble); a later
    /// detection this close to a reached one is the same bubble, ignored for `poppedFor`.
    static let reach = 0.05
    static let sameBubble = 0.1
    static let poppedFor: TimeInterval = 0.5
    private var current: CGPoint?
    private var popped: [(point: CGPoint, t: TimeInterval)] = []
    private var trail: [(point: CGPoint, t: TimeInterval)] = []

    /// The stroke's log (uptime, cursor, target or nil, live targets), as JSON lines in window fractions.
    private var log: [(t: TimeInterval, cursor: CGPoint, target: CGPoint?, live: Int)] = []

    func drainLog(move: String) -> [String] {
        lock.withLock {
            defer { log = [] }
            return log.map { e in
                let target = e.target.map { String(format: "[%.3f,%.3f]", $0.x, $0.y) } ?? "null"
                return String(format: "{\"t\":%.3f,\"move\":\"%@\",\"cursor\":[%.3f,%.3f],\"target\":%@,\"live\":%d}",
                              e.t, move, e.cursor.x, e.cursor.y, target, e.live)
            }
        }
    }
}

/// The human's charge-up gestures, one per move type (Resources/minigame_strokes.json, extracted from the
/// Mirroring recordings by `tools/practice-battler/bin/bubbles --strokes`: each the quickest to EXCELLENT).
/// Points are seconds since the button tap and screen fractions.
nonisolated enum MinigameGestures {
    struct Point: Sendable { var t: Double; var x: Double; var y: Double; var down: Bool }

    /// Where the stroke circles for a type: centre and radii (screen fractions) — the human's strokes' centre and
    /// 1.2 × their spread, or fitted to the bubbles seen (electric). `lapPoints`: one lap's points, 16 ms apart
    /// (fewer = faster; 24 ≈ 0.38 s a lap). `clockwise` on screen (fairy's ring runs counterclockwise); `chase`:
    /// steer toward the bubbles seen, off by the user's word for fire (hold still in the middle) and fairy.
    struct Ellipse: Sendable {
        var x: Double; var y: Double; var rx: Double; var ry: Double
        var lapPoints = 24
        var clockwise = true
        var chase = true
    }

    /// The resource, read once by each table below (the parsed JSON isn't Sendable, so it isn't kept).
    private static func load() -> [String: [String: Any]] {
        guard let url = Bundle.main.url(forResource: "minigame_strokes", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: [String: Any]] else { return [:] }
        return json
    }

    static let shared: [String: [Point]] = load().compactMapValues { entry in
        (entry["points"] as? [[Double]])?.compactMap { p in p.count == 4 ? Point(t: p[0], x: p[1], y: p[2], down: p[3] > 0) : nil }
    }

    static let ellipses: [String: Ellipse] = load().compactMapValues { entry in
        (entry["ellipse"] as? [Double]).flatMap { e in
            e.count >= 4 ? Ellipse(x: e[0], y: e[1], rx: e[2], ry: e[3], lapPoints: e.count > 4 ? max(8, Int(e[4])) : 24,
                                   clockwise: entry["direction"] as? String != "ccw", chase: entry["chase"] as? Bool ?? true) : nil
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
