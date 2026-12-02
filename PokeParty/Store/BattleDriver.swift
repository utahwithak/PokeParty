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
//    the party    on the party-select screen: checks the party shown is the HUD's
//                 team (in order), swipes the carousel to find it if not, and
//                 taps "USE THIS PARTY" to start the battle (`stepParty`)
//  Each tap is also handed to the shadow battler as a click, so its trackers
//  know what was done (a throw, a shield) without waiting for the screen.
//
//  The bot owns the mouse while driving. Esc stops it, and it stops by itself
//  when a battle ends. Non-App Store builds only, like the rest of Beta Scan.
//

#if os(macOS) && BETA_SCAN

import BattleTracking
import BattleObservation
import AppKit
import Foundation
import DeviceControl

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
        if case .switchTo = action { return fastMoveInterval }
        return repeatGuard
    }
    /// Longest charge-up stroke (a human's lasts 5–6.5 s, ending on EXCELLENT).
    static let minigameLimit: Duration = .milliseconds(8500)
    /// If the buttons still show this long after a charge tap, it didn't throw.
    static let throwCheck: TimeInterval = 1.5
    /// Back and untouched this long after their charged move, the buttons mean ours wasn't queued behind it.
    static let buttonsBackFor: TimeInterval = 0.4
    /// A throw called lost, for `lostChargeWatch` after: its move and tap time, and when it was called. If its
    /// minigame shows after all, the stroke still runs for it.
    private var lostCharge: (move: String, tapped: TimeInterval, at: TimeInterval)?
    static let lostChargeWatch: TimeInterval = 3
    /// Fast-move taps resume this long after a charge tap while its buttons still show (the charge tap lands first:
    /// ~0.15 s from press to the game).
    static let chargeTapGrace: TimeInterval = 0.25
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
    var onDecisionInput: ((BattleDecisionFrame) -> Void)?
    /// Each tap other than a fast move, described with the shadow's reason for it, for the battle log.
    var onAction: ((String) -> Void)?

    private struct RecordedTouch: Sendable {
        var t: Double
        var x: Double
        var y: Double
        var down: Bool
    }

    private let device: any DeviceInput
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
    /// The frame queue's watch for "Get Ready!" (`ShadowReader.watchGetReady`): the uptime it was first seen.
    private let getReadySeen = Stamp()
    /// The banner's uptime for the stroke about to start (its clock runs from the banner), when the watch saw it.
    private var getReadyUptime: TimeInterval?
    /// The stroke starts this long after "Get Ready!" (the bubbles follow it), or after `minigameFallback` with no banner read.
    static let getReadyLead: TimeInterval = 0.4
    static let minigameFallback: TimeInterval = 1.8
    /// After their move (a lost CMP tie) the fallback waits longer: the gaps between their prompt, "… used …",
    /// "BLOCKED!" and our "Get Ready!" run up to ~3 s, and a stroke started in one swipes over their animation.
    static let minigameFallbackAfterTheirs: TimeInterval = 5
    /// Who was out when the pending throw was tapped (party slot): if that changes (a faint, the last one sent in),
    /// it's gone. The tracker's slot, not the header's name — OCR slips ("apras") would drop a throw that's coming.
    private var pendingActive: Int?
    /// How many of ours had fainted when the pending throw was tapped.
    private var pendingFainted = 0

    // MARK: Party select state (`stepParty`)

    /// Reads of one party alike before it's trusted (the carousel settles; OCR misses a name now and then).
    static let partyReads = 2
    /// After a swipe, the carousel's slide before the next read counts.
    static let swipeSettle: TimeInterval = 1.2
    /// "USE THIS PARTY" is tapped again if the party screen is still up this long after (at most `partyUseTries`).
    static let partyUseRetry: TimeInterval = 4
    static let partyUseTries = 3
    /// Swipes before giving up (both ends of the carousel reached, or this many).
    static let maxPartySwipes = 16

    /// The party being read: its title, names, and how many reads in a row agreed.
    private var partyRead: (title: String, names: [String], count: Int)?
    /// The title shown before the last swipe: the same one after it means the carousel's end.
    private var titleBeforeSwipe: String?
    /// Swiping toward later parties (finger right to left) or back.
    private var swipingForward = true
    private var partySwipes = 0
    private var partyUsedAt: TimeInterval?
    private var partyUses = 0
    private var partyWaitUntil: TimeInterval = -100
    /// Parties seen that hold the team in another order (named when giving up).
    private var wrongOrderParties: [String] = []

    init(scanner: any DeviceInput) {
        self.device = scanner
    }

    func start() async throws {
        guard !isDriving else { return }
        try await device.beginSession()
        // Make the phone's own window key: a click on a window that isn't can just activate it (Device Hub
        // has several), so the first taps would go nowhere.
        try? await device.focusInputTarget()
        isDriving = true
        stopReason = nil
        lastAction = nil
        // Each session's clock starts at 0 again, so times from the last one would hold taps back until this one
        // caught up (2026-11-27: a 3-minute session left `lastFastTap` at ~180 s, and the next battle's 37 s got
        // no fast moves). `busy` and `stroking` belong to a tap or stroke still in flight, which clears them.
        lastFastTap = -100
        lastDone = nil
        shieldTries = 0
        pendingCharge = nil
        lostCharge = nil
        pendingActive = nil
        pendingFainted = 0
        undercharging = false
        promptSeenAt = -100
        getReadyAt = nil
        getReadyUptime = nil
        getReadySeen.clear()
        resetParty()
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
        Task { await device.endSession() }
        onChange?()
    }

    /// Called with each snapshot after the shadow battler has seen it. `t` is the shadow battler's clock.
    func step(_ shadow: inout ShadowBattler, snapshot: BattleSnapshot, reader: ShadowReader, at t: TimeInterval) {
        guard isDriving else { return }
        if let party = snapshot.partyScreen {
            let catalog = shadow.catalog
            stepParty(party, team: shadow.switches.teamNames, family: catalog.map { c in { c.family($0) } }, reader: reader, at: t)
            return
        }
        if shadow.switches.inBattle, partyUses + partySwipes > 0 { resetParty() }
        // The minigame's end: the rating has topped out, or our move went off. (Their "… used …" banner after a
        // lost CMP tie isn't ours: the name before " used " must be our Pokémon's.)
        if let lines = snapshot.screenText, lines.contains(where: { line in
            if line.text.uppercased().hasPrefix("EXCELLENT") { return true }
            if undercharging, line.text.uppercased().hasPrefix("NICE") { return true }
            guard let r = line.text.range(of: " used ", options: .caseInsensitive), let mine = shadow.switches.activeName else { return false }
            return PokemonNameMatching.samePokemon(String(line.text[..<r.lowerBound]), mine)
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
        } else if pendingCharge != nil, (pendingActive.map { was in shadow.switches.active.map { $0 != was } ?? false } ?? false)
                    || shadow.switches.prompt != nil || shadow.switches.fainted.count > pendingFainted {
            // Ours fainted before ours went (their move, or the fast move that landed first) — the pick-a-Pokémon
            // prompt or a faint shows it before anyone new is out — or the tap missed and a switch went: nothing to
            // swipe for. (Live 2026-11-24 the fallback stroke circled over the pick prompt for 8.5 s, twice, and
            // the bot, busy stroking, never picked.)
            pendingCharge = nil
            minigameOver.set()
            lastAction = "Throw lost (\(pendingActive.flatMap { shadow.switches.roster[$0] } ?? "ours") went out)"
            onChange?()
        } else if let pending = pendingCharge, let miss = throwMiss(pending, shadow: shadow, snapshot: snapshot, at: t) {
            // The buttons never went, or came back once their move was over: the tap didn't throw (a tap as they
            // threw is lost). Stop the stroke — a fallback one may be running — and decide again on the next frame
            // with fresh advice: throw now, or fast moves for the timing. Not held back by the repeat guard.
            pendingCharge = nil
            minigameOver.set()
            shadow.throwDidNotGo(lostToTheirs: miss == .lostToTheirs)
            lostCharge = (pending.move, pending.t, t)
            lastDone = nil
            lastAction = miss == .lostToTheirs ? "Their move came first and ours didn't follow" : "Throw didn't go"
            onChange?()
            return
        }
        if snapshot.result != nil {
            stop(reason: "the battle ended")
            return
        }
        // Our minigame starts when "Get Ready!" shows — not on a timer after the tap: if they won the tie their move
        // comes first (the prompt), and if the tap didn't take nothing comes. Without the banner read, 2.5 s after the
        // tap (or after their prompt went) with the buttons gone and no prompt up.
        // The frame queue's banner watch runs while a throw waits for its minigame; it sees the banner on the frame
        // it shows, where the background OCR (`screenText`) can be 2 s late.
        // A throw just called lost is watched for too: if its minigame comes after all, it's stroked.
        let recentlyLost = pendingCharge == nil && (lostCharge.map { t - $0.at <= Self.lostChargeWatch } ?? false)
        let watching = (pendingCharge != nil || recentlyLost) && !stroking
        if watching {
            let seen = getReadySeen
            reader.watchGetReady { seen.setIfEmpty($0) }
        } else {
            reader.watchGetReady(nil)
            getReadySeen.clear()
        }
        if watching, let uptime = getReadySeen.value {
            let at = t - (ProcessInfo.processInfo.systemUptime - uptime)
            if getReadyAt.map({ at < $0 }) ?? true { getReadyAt = at; getReadyUptime = uptime }
        }
        if pendingCharge != nil || recentlyLost, getReadyAt == nil, let lines = snapshot.screenText,
           lines.contains(where: { GetReadyReader.isGetReady($0.text) }) {
            getReadyAt = t
            getReadyUptime = nil
        }
        if recentlyLost, getReadyAt != nil, let lost = lostCharge {
            pendingCharge = (lost.move, lost.tapped)
            pendingActive = shadow.switches.active
            pendingFainted = shadow.switches.fainted.count
            lostCharge = nil
            lastAction = "\(lost.move) went after all"
            onChange?()
        }
        if let pending = pendingCharge, !busy, !stroking, shadow.shields.prompt == nil, snapshot.shieldPrompt == nil,
           !shadow.buttonsUp {
            let since = max(pending.t, promptSeenAt)
            if let ready = getReadyAt, ready > since - 0.1, t - ready >= Self.getReadyLead {
                getReadyAt = nil
                getReadySeen.clear()
                runStroke(reader: reader, move: pending.move, fromTap: promptSeenAt < pending.t, readyUptime: getReadyUptime)
                return
            }
            let fallback = promptSeenAt < pending.t ? Self.minigameFallback : Self.minigameFallbackAfterTheirs
            if getReadyAt == nil, t - since >= fallback {
                runStroke(reader: reader, move: pending.move, fromTap: promptSeenAt < pending.t, readyUptime: nil)
                return
            }
        }
        // Waiting for our minigame: no taps (only a shield answer, if their move came first) — except fast moves
        // while the buttons still show (`fastTapsWhileThrowPending`).
        let tapsWhilePending = fastTapsWhileThrowPending(shadow, at: t)
        if pendingCharge != nil, !stroking, !tapsWhilePending, shadow.shields.prompt == nil, snapshot.shieldPrompt == nil,
           shadow.switches.prompt == nil { return }
        guard !busy, let action = shadow.plannedAction(at: t) else { return }
        if case .switchTo = action {
            // A switch card only answers while the battle is live (the move buttons showing): not in a minigame,
            // a charged move's animation or their shield prompt, when the bot's taps were lost.
            if shadow.energy.moves.isEmpty { return }
            // Let the pending switch finish without queuing another fast move.
            if let done = lastDone, done.action.key == action.key, t - done.t < Self.guardTime(for: action) { return }
        }
        if action == .fastMove {
            // No taps while a throw's minigame is still to come or under way: only the stroke touches the screen.
            guard pendingCharge == nil || tapsWhilePending, t - lastFastTap >= Self.fastMoveInterval else { return }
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
        let decision = shadow.decisionFrame(at: t, source: .inputAttempt, action: action)
        // Why, from the shadow's advice as it stood when deciding (before the tap below updates it).
        var actionNote: String?
        if action != .fastMove {
            var note = Self.describe(action)
            if case .switchTo(let card, _) = action { note += " (card \(card + 1))" }
            if let reason = shadow.reason(for: action), !reason.isEmpty { note += " — \(reason)" }
            actionNote = note
        }
        onDecisionInput?(decision)
        // The shadow battler hears about the tap now, as if the human had made it — except a shield answer: that's
        // only known to have taken when the prompt goes (and the count drops), so the offer keeps asking until then.
        if case .shield(let shield) = action {
            shadow.noteBotShieldAnswer(shield, at: t)
        } else {
            shadow.click(x: action.target.x, y: action.target.y, at: t)
        }
        if action != .fastMove {
            lastAction = Self.describe(action)
            onChange?()
            if let actionNote { onAction?(actionNote) }
        }
        busy = true
        let device = device, activeSlot = shadow.switches.active, faintedCount = shadow.switches.fainted.count
        let onDecisionInput = onDecisionInput, submittedAt = ProcessInfo.processInfo.systemUptime
        Task { [weak self] in
            do {
                try await device.tap(x: point.x, y: point.y)
                var delivered = decision
                delivered.source = .inputDelivered
                delivered.inputCompletedAfter = ProcessInfo.processInfo.systemUptime - submittedAt
                onDecisionInput?(delivered)
            } catch {
                var failed = decision
                failed.source = .inputFailed
                failed.inputCompletedAfter = ProcessInfo.processInfo.systemUptime - submittedAt
                onDecisionInput?(failed)
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            guard let self else { return }
            busy = false
            if case .charge(_, _, let move, let under) = action, isDriving {
                // The stroke waits for "Get Ready!" (see `step`).
                pendingCharge = (move, t)
                lostCharge = nil
                pendingActive = activeSlot
                pendingFainted = faintedCount
                undercharging = under
                getReadyAt = nil
            }
        }
    }

    private enum ThrowMiss { case missed, lostToTheirs }

    /// Whether the pending throw is known not to be coming, from the buttons (`ShadowBattler.buttonsUp`: the names'
    /// band, every frame — a pressed button or a hidden one isn't up). Up and untouched `buttonsBackFor` since their
    /// charged move went in after our tap: ours wasn't queued behind theirs (`lostToTheirs`). Up and untouched
    /// `throwCheck` after the tap with nothing of theirs: the tap missed. Live 2026-12-02 114237 190 s the old check,
    /// on the OCR'd names, called a Foul Play that had gone (pressed at 190.4 s, hidden by 191.1 s) a miss at 191.55 s
    /// and tapped Dazzling Gleam over its minigame.
    private func throwMiss(_ pending: (move: String, t: TimeInterval), shadow: ShadowBattler, snapshot: BattleSnapshot,
                           at t: TimeInterval) -> ThrowMiss? {
        guard shadow.shields.prompt == nil, snapshot.shieldPrompt == nil,
              let since = shadow.buttonsShownSince, t - since >= Self.buttonsBackFor else { return nil }
        if promptSeenAt > pending.t, since > pending.t { return .lostToTheirs }
        return t - max(pending.t, promptSeenAt) > Self.throwCheck ? .missed : nil
    }

    /// A throw tapped but its buttons still up: it hasn't gone yet (a tap mid-fast-move waits for that move to end;
    /// one that didn't take is only known after `throwCheck`). Fast-move taps go on meanwhile — a queued charged
    /// move still goes first — once the charge tap has had `chargeTapGrace` to reach the game, and stop when the
    /// buttons hide or "Get Ready!" is seen.
    private func fastTapsWhileThrowPending(_ shadow: ShadowBattler, at t: TimeInterval) -> Bool {
        guard let pending = pendingCharge, !stroking, getReadyAt == nil, getReadySeen.value == nil else { return false }
        return shadow.buttonsUp && t - pending.t >= Self.chargeTapGrace
    }

    /// The charge-up minigame, until it ends, their prompt interrupts, or the time's up: the human's recorded
    /// gesture for the move's type (`MinigameGestures`, replayed from the button tap — or from its first stroke
    /// when resuming after their move), then the circle for whatever time is left; the circle alone for a type
    /// with no recording.
    private func runStroke(reader: ShadowReader, move: String, fromTap: Bool, readyUptime: TimeInterval?) {
        busy = true
        stroking = true
        minigameOver.reset()
        let device = device, flag = minigameOver, promptBefore = promptSeenAt
        let moveType = moveTypes[EnergyTracker.key(move)]
        let gesture = moveType.flatMap { MinigameGestures.shared[$0] }
            .map { points -> [RecordedTouch] in
                // Resuming: start at its first stroke, not after the human's wait for "Get Ready!".
                let shift = fromTap ? 0 : (points.first?.t ?? 0)
                return points.compactMap { p in
                    reader.windowPoint(screenX: p.x, y: p.y).map { RecordedTouch(t: p.t - shift, x: $0.x, y: $0.y, down: p.down) }
                }
            }
        // Steering: chase the bubbles seen on screen; with none, follow the recorded gesture (or the circle).
        // Ground waves change direction quickly; the old 250 ms prediction
        // repeatedly aimed beyond the discs on the Android recording.
        let tracker = BubbleTracker(predictionLead: moveType == "ground" ? 0.08 : BubbleTracker.lead)
        reader.readBubbles(moveType: moveType) { bubbles, t in
            tracker.update(bubbles.compactMap { b in reader.windowPoint(screenX: b.x, y: b.y).map { CGPoint(x: $0.x, y: $0.y) } }, at: t)
        }
        let ellipse = moveTypes[EnergyTracker.key(move)].flatMap { MinigameGestures.ellipses[$0] }
        let circle = Self.strokePath(reader: reader, around: ellipse)
        // Fire (hold in the middle) and fairy (one ring) hit every bubble by the pattern alone: chasing pulls off it.
        let chase = ellipse?.chase ?? true, cluster = ellipse?.cluster ?? false
        let path = (gesture ?? []).filter(\.down)
        let useGesture = Self.followGestures
        let timed = ellipse.flatMap { Self.timedPath(reader: reader, $0) }
        // A timed path's clock runs from the banner: when the watch saw it, else as if it showed `getReadyLead` ago.
        let started = ProcessInfo.processInfo.systemUptime, maxShift = Self.syncShift
        let lead = readyUptime.map { max(0, started - $0) } ?? Self.getReadyLead
        let base: @Sendable (Double) -> CGPoint = { elapsed in
            // A timed path (normal's W): where the bubbles show at this moment, clocked from "Get Ready!" and moved
            // to the first bubble seen at its sync point.
            if let timed {
                var dt = elapsed + lead
                if let sync = timed.sync {
                    let earliest = started + sync.t - maxShift - lead
                    let seen = tracker.firstSeen(near: sync.point, within: sync.radius, after: earliest).map { $0 - started + lead }
                    // Not seen yet: hold the timeline at the sync point until it's late.
                    dt = seen.map { dt - min(max($0 - sync.t, -maxShift), maxShift) } ?? min(dt, sync.t + maxShift)
                }
                return BattleDriver.position(on: timed.keys, at: dt)
            }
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
                    // The tracker sees the cursor either way (its log goes in the recording), but only steers a chase.
                    try await device.steer(maxDuration: Self.minigameLimit, base: base,
                                                     target: { cursor in let t = tracker.target(near: cursor, cluster: cluster); return chase ? t : nil },
                                                     shouldStop: { flag.isSet })
                }
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            reader.readBubbles(nil)
            self?.onStrokeLog?(tracker.drainLog(move: move))
            self?.stroking = false
            self?.busy = false
            // One stroke per throw, unless their shield prompt cut in (a lost CMP tie: ours resumes after theirs).
            // Run to its limit or stopped by the end of the minigame, it's done — not started again on whatever
            // screen comes next.
            if let self, self.promptSeenAt == promptBefore { self.pendingCharge = nil }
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
            return mine.map { !PokemonNameMatching.samePokemon(String(line.text[..<r.lowerBound]), $0) } ?? false
        }
    }

    /// An ellipse round where the human swipes for the move's type (`MinigameGestures.ellipses`), else round the
    /// middle of the screen (x 0.3–0.65, y 0.45–0.8), in window fractions, about 0.4 s per lap. Zero radii hold
    /// the finger still.
    private static func strokePath(reader: ShadowReader, around ellipse: MinigameGestures.Ellipse? = nil) -> [CGPoint] {
        let e = ellipse ?? MinigameGestures.Ellipse(x: 0.48, y: 0.62, rx: 0.15, ry: 0.12)
        if let path = e.path {
            // Out along the path and back, evenly spaced by real distance (a screen height is ~2.17 widths).
            let pass = resample(path, count: e.lapPoints)
            return (pass + pass.reversed().dropFirst().dropLast()).compactMap { p in
                reader.windowPoint(screenX: p.x, y: p.y).map { CGPoint(x: $0.x, y: $0.y) }
            }
        }
        return (0..<e.lapPoints).compactMap { i in
            // Screen y points down, so a rising angle runs clockwise on screen.
            let angle = Double(i) / Double(e.lapPoints) * 2 * .pi * (e.clockwise ? 1 : -1)
            return reader.windowPoint(screenX: e.x + e.rx * cos(angle), y: e.y + e.ry * sin(angle))
                .map { CGPoint(x: $0.x, y: $0.y) }
        }
    }

    /// A timed path's sync may move its clock this far either way (normal's first bubbles showed 1.25–2.0 s after
    /// "Get Ready!" over 12 minigames).
    static let syncShift: TimeInterval = 0.5

    /// A type's timed path (`MinigameGestures.Ellipse.timed`) in window fractions, with its sync point and a
    /// radius around it in window units.
    private static func timedPath(reader: ShadowReader, _ e: MinigameGestures.Ellipse)
        -> (keys: [(t: Double, point: CGPoint)], sync: (point: CGPoint, radius: Double, t: Double)?)? {
        guard let timed = e.timed else { return nil }
        let keys = timed.compactMap { k in reader.windowPoint(screenX: k.x, y: k.y).map { (t: k.t, point: CGPoint(x: $0.x, y: $0.y)) } }
        guard keys.count >= 2 else { return nil }
        let sync = e.sync.flatMap { s -> (point: CGPoint, radius: Double, t: Double)? in
            guard let p = reader.windowPoint(screenX: s.x, y: s.y), let q = reader.windowPoint(screenX: s.x + s.radius, y: s.y) else { return nil }
            return (CGPoint(x: p.x, y: p.y), abs(q.x - p.x), s.t)
        }
        return (keys, sync)
    }

    /// Linear between the keys around `t` (the first before them, the last after).
    nonisolated private static func position(on keys: [(t: Double, point: CGPoint)], at t: Double) -> CGPoint {
        guard let next = keys.firstIndex(where: { $0.t > t }) else { return keys[keys.count - 1].point }
        guard next > 0 else { return keys[0].point }
        let a = keys[next - 1], b = keys[next]
        let f = (t - a.t) / max(b.t - a.t, 0.001)
        return CGPoint(x: a.point.x + (b.point.x - a.point.x) * f, y: a.point.y + (b.point.y - a.point.y) * f)
    }

    /// `count` points along a polyline (screen fractions), equally spaced in real units, both ends included.
    private static func resample(_ path: [SIMD2<Double>], count: Int) -> [SIMD2<Double>] {
        let aspect = SIMD2(1, 2.17)
        let lengths = zip(path, path.dropFirst()).map { let d = ($1 - $0) * aspect; return (d * d).sum().squareRoot() }
        let total = lengths.reduce(0, +)
        guard total > 0, count >= 2 else { return path }
        return (0..<count).map { i in
            var along = total * Double(i) / Double(count - 1)
            for (j, length) in lengths.enumerated() {
                if along <= length || j == lengths.count - 1 {
                    return path[j] + (path[j + 1] - path[j]) * min(1, length > 0 ? along / length : 0)
                }
                along -= length
            }
            return path[path.count - 1]
        }
    }

    /// The party-select screen: the party shown is checked against the HUD's team (`PokemonNameMatching.partyMatch`);
    /// ours is started with "USE THIS PARTY", anything else is swiped past to find it.
    private func stepParty(_ screen: PartyScreen, team: [String], family: ((String) -> String?)?, reader: ShadowReader,
                           at t: TimeInterval) {
        guard !busy, t >= partyWaitUntil else { return }
        guard team.count == 3 else { stop(reason: "no team in the HUD to check the party against"); return }
        let names = screen.members.map(\.name)
        guard names.count == 3, let title = screen.title else { return }
        if let read = partyRead, read.title == title, zip(read.names, names).allSatisfy({ PokemonNameMatching.samePokemon($0, $1) }) {
            partyRead?.count += 1
        } else {
            partyRead = (title, names, 1)
        }
        guard let read = partyRead, read.count >= Self.partyReads else { return }

        switch PokemonNameMatching.partyMatch(names, team: team, family: family) {
        case .matches:
            if let used = partyUsedAt, t - used < Self.partyUseRetry { return }
            guard partyUses < Self.partyUseTries else {
                stop(reason: "\"Use this party\" didn't start a battle")
                return
            }
            let x = screen.useButtonX ?? 0.5, y = screen.useButtonY ?? Self.useButtonY
            guard let point = reader.windowPoint(screenX: x, y: y) else { return }
            partyUsedAt = t
            partyUses += 1
            lastAction = "Using party \(title) (\(names.joined(separator: ", ")))"
            onChange?()
            tap(point)
        case let match:
            if match == .wrongOrder, !wrongOrderParties.contains(title) { wrongOrderParties.append(title) }
            if titleBeforeSwipe == title {
                // The carousel didn't move: an end. Back the other way once, then there's nowhere left to look.
                guard swipingForward else { giveUpOnParty(); return }
                swipingForward = false
            }
            guard partySwipes < Self.maxPartySwipes else { giveUpOnParty(); return }
            titleBeforeSwipe = title
            partySwipes += 1
            partyRead = nil
            partyWaitUntil = t + Self.swipeSettle
            lastAction = "Party \(title) isn't the team — looking for it"
            onChange?()
            swipeParty(reader: reader, forward: swipingForward)
        }
    }

    /// Where "USE THIS PARTY" sits when its text wasn't read (fractions of the screen; measured 2026-11-20).
    static let useButtonY = 0.872

    private func giveUpOnParty() {
        let order = wrongOrderParties.isEmpty ? ""
            : " (\(wrongOrderParties.joined(separator: ", ")) has it in another order — the lead must come first)"
        stop(reason: "no party on the phone matches the team\(order)")
    }

    private func resetParty() {
        partyRead = nil
        titleBeforeSwipe = nil
        swipingForward = true
        partySwipes = 0
        partyUsedAt = nil
        partyUses = 0
        partyWaitUntil = -100
        wrongOrderParties = []
    }

    private func tap(_ point: (x: Double, y: Double)) {
        busy = true
        let device = device
        Task { [weak self] in
            do {
                try await device.tap(x: point.x, y: point.y)
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            self?.busy = false
        }
    }

    /// One party along the carousel: a held drag across the middle of the party (a pan, not a fling, so it
    /// moves one party). Forward = finger right to left.
    private func swipeParty(reader: ShadowReader, forward: Bool) {
        guard let a = reader.windowPoint(screenX: forward ? 0.8 : 0.2, y: Self.swipeY),
              let b = reader.windowPoint(screenX: forward ? 0.2 : 0.8, y: Self.swipeY) else { return }
        busy = true
        let start = CGPoint(x: a.x, y: a.y), end = CGPoint(x: b.x, y: b.y), device = device
        Task { [weak self] in
            do {
                try await device.steer(maxDuration: .milliseconds(700), maxStep: 0.03,
                                                 base: { $0 < 0.05 ? start : end }, target: { _ in nil }, shouldStop: { false })
            } catch {
                self?.stop(reason: "input failed: \(error.localizedDescription)")
            }
            self?.busy = false
        }
    }

    /// The swipe's height: across the portraits (names at ~0.80, CPs at ~0.69).
    static let swipeY = 0.74

    private static func describe(_ action: ShadowBattler.Action) -> String {
        switch action {
        case .fastMove: "Fast move"
        case .charge(_, _, let move, let under):
            under
                ? String(localized: "Tapped \(move) (undercharge planned)", comment: "Battle driver status after tapping a charged move button")
                : String(localized: "Tapped \(move)", comment: "Battle driver status after tapping a charged move button; the throw is not yet confirmed")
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
    private let predictionLead: TimeInterval

    init(predictionLead: TimeInterval = BubbleTracker.lead) {
        self.predictionLead = max(0, predictionLead)
    }

    /// Recent frames' detections (all, for the static test; moving ones, for motion), newest last.
    private var frames: [(all: [CGPoint], moving: [CGPoint], t: TimeInterval)] = []
    private var targets: [(point: CGPoint, t: TimeInterval)] = []
    /// Every detection's first sighting (uptime), for a timed path's sync (`firstSeen`).
    private var sightings: [(point: CGPoint, t: TimeInterval)] = []

    /// When a new detection was first seen within `radius` of `point` (window fractions, x units) at or after
    /// `after` (uptime: the first frames, the finger's ring touching down among them, all read as new); nil: not yet.
    func firstSeen(near point: CGPoint, within radius: Double, after: TimeInterval) -> TimeInterval? {
        lock.withLock {
            sightings.first { $0.t >= after && hypot($0.point.x - point.x, $0.point.y - point.y) < radius }?.t
        }
    }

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
                let k = predictionLead / (t - back.t)
                return (CGPoint(x: p.x + (p.x - q.x) * k, y: p.y + (p.y - q.y) * k), t)
            }
            // New detections only: the finger's own ring sits still where it waits, so it turns static.
            let now = ProcessInfo.processInfo.systemUptime
            for p in moving where !sightings.contains(where: { hypot($0.point.x - p.x, $0.point.y - p.y) < 0.005 }) {
                sightings.append((p, now))
            }
            frames.append((points, moving, t))
            frames.removeAll { t - $0.t > 0.5 }
        }
    }

    /// The bubble the stroke is going for: it sticks with one (the nearest live target to where that one was)
    /// until the cursor reaches it — then it's taken as hit and the next nearest is chosen — or it's lost.
    /// Choosing the nearest afresh every step had the cursor turn away just short of each bubble.
    func target(near cursor: CGPoint, cluster: Bool = false) -> CGPoint? {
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
            if cluster {
                current = clusterCentre(live, previous: current)
                if now - (log.last?.t ?? -1) >= 0.05 { log.append((now, cursor, current, live.count)) }
                return current
            }
            if let current, let next = live.min(by: { d($0, current) < d($1, current) }), d(next, current) < Self.sameBubble {
                self.current = next
            } else {
                current = live.min { d($0, cursor) < d($1, cursor) }
            }
            if now - (log.last?.t ?? -1) >= 0.05 { log.append((now, cursor, current, live.count)) }
            return current
        }
    }

    /// Bubbles within this of each other (chained) are one group, for `cluster` aim.
    static let groupRadius = 0.15

    /// The centre of a group of bubbles (dragon's come 4–5 together, user 2026-11-26: aim at the group's centre,
    /// not each bubble): the group holding the bubble nearest the last centre, while it lasts, else the biggest.
    private func clusterCentre(_ live: [CGPoint], previous: CGPoint?) -> CGPoint? {
        func d(_ a: CGPoint, _ b: CGPoint) -> Double { hypot(a.x - b.x, a.y - b.y) }
        var groups: [[CGPoint]] = []
        for p in live {
            let joined = groups.indices.filter { g in groups[g].contains { d($0, p) < Self.groupRadius } }
            var merged = joined.flatMap { groups[$0] } + [p]
            for g in joined.reversed() { groups.remove(at: g) }
            merged.sort { ($0.x, $0.y) < ($1.x, $1.y) }
            groups.append(merged)
        }
        let kept = previous.flatMap { prev in
            groups.first { g in g.contains { d($0, prev) < Self.groupRadius } }
        }
        guard let group = kept ?? groups.max(by: { $0.count < $1.count }) else { return nil }
        let n = Double(group.count)
        return CGPoint(x: group.map(\.x).reduce(0, +) / n, y: group.map(\.y).reduce(0, +) / n)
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
    /// `path`: a polyline traced back and forth instead of the ellipse (normal's bubbles come in a W), `lapPoints`
    /// then being one pass end to end.
    struct Ellipse: Sendable {
        var x: Double; var y: Double; var rx: Double; var ry: Double
        var lapPoints = 24
        var clockwise = true
        var chase = true
        /// Steer at the centre of the group of bubbles rather than each one (`"aim": "cluster"`).
        var cluster = false
        var path: [SIMD2<Double>]?
        /// `timed`: where to be when (seconds since "Get Ready!", screen fractions), straight between keys — for a
        /// type whose bubbles show in a set order (normal's W); `sync`: the clock moves to the first bubble seen
        /// within `radius` (screen widths) of the point, expected at `t`.
        var timed: [(t: Double, x: Double, y: Double)]?
        var sync: (x: Double, y: Double, radius: Double, t: Double)?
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
        let chase = entry["chase"] as? Bool ?? true
        if let keys = (entry["timed"] as? [[Double]])?.compactMap({ $0.count == 3 ? (t: $0[0], x: $0[1], y: $0[2]) : nil }), keys.count >= 2 {
            var e = Ellipse(x: 0, y: 0, rx: 0, ry: 0, chase: chase)
            e.timed = keys
            e.sync = (entry["sync"] as? [Double]).flatMap { $0.count == 4 ? (x: $0[0], y: $0[1], radius: $0[2], t: $0[3]) : nil }
            return e
        }
        if let path = (entry["path"] as? [[Double]])?.compactMap({ $0.count == 2 ? SIMD2($0[0], $0[1]) : nil }), path.count >= 2 {
            return Ellipse(x: 0, y: 0, rx: 0, ry: 0, lapPoints: max(8, entry["pathPoints"] as? Int ?? 40), chase: chase, path: path)
        }
        return (entry["ellipse"] as? [Double]).flatMap { e in
            guard e.count >= 4 else { return nil }
            var ellipse = Ellipse(x: e[0], y: e[1], rx: e[2], ry: e[3], lapPoints: e.count > 4 ? max(8, Int(e[4])) : 24,
                                  clockwise: entry["direction"] as? String != "ccw", chase: chase)
            ellipse.cluster = entry["aim"] as? String == "cluster"
            return ellipse
        }
    }
}

/// A time stamp set from the reader's queue and read on the main actor.
nonisolated private final class Stamp: @unchecked Sendable {   // guarded by `lock`
    private let lock = NSLock()
    private var stamp: TimeInterval?
    var value: TimeInterval? { lock.withLock { stamp } }
    func setIfEmpty(_ t: TimeInterval) { lock.withLock { if stamp == nil { stamp = t } } }
    func clear() { lock.withLock { stamp = nil } }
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
