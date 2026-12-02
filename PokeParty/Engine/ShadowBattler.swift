//
//  ShadowBattler.swift
//  PokeParty
//
//  Phase 4 of the practice battler (docs/PLAN_practice_battler.md): reads the
//  battle through the switch, shield and energy trackers, decides what it would
//  do at each choice the game offers, and logs that beside what the human did
//  (from their clicks, or — with none, as in a recording made on the phone —
//  from what the game shows next: the shield count, a "… used <move>!" banner,
//  the next Pokémon in). No input is sent; the same code runs live and over a
//  recording, so a policy change can be scored offline first.
//
//  Decisions are still simple and need no team or matchup knowledge: throw the
//  moment a move is ready — the hardest hitter (base power × the game's
//  effectiveness label), or, while the opponent has a shield, a cheaper ready
//  move first as a called bait — shield while shields last, and take the first
//  option after a faint. Voluntary switches aren't considered yet. Smarter calls
//  (`ShieldPolicyNet`, `BattleCoach`) plug into `decide…` later.
//
//  Foundation only; times are seconds on any steady clock, clicks are fractions
//  of the phone's screen (top-left origin).
//

import BattleTracking
import BattleObservation
import BattleCore
import Foundation

nonisolated struct ShadowBattler: Sendable {
    /// One choice the game offered, what we'd have done, and what the human did.
    struct Call: Equatable, Sendable, Codable {
        enum Kind: String, Sendable, Codable { case charge, shield, forcedSwitch, `switch` }
        var kind: Kind
        /// When the choice came up (a move turned ready, the shield offer, the prompt).
        var t: TimeInterval
        var intended: String
        /// Why, when the decision had one ("Hydro Cannon would faint you").
        var reason: String?
        /// A charge call that began as a hold: when the bot would have thrown after all, and why.
        var botAt: TimeInterval?
        var botReason: String?
        /// For a charge call, the move it would throw (a bait or not); what the human threw is compared with it.
        var move: String?
        /// What the human did, once it's known; nil while open.
        var human: String?
        /// When the human acted (a tap); nil for "did nothing".
        var humanAt: TimeInterval?
        var agrees: Bool?
        /// The learned battle net's call at the same moment (`BattleAdvisor.netCall`), and its probability.
        var net: String?
        var netP: Double?
        /// The rule or model behind `intended`, and the options it scored (`BattleAdviceTrace`); nil/empty for the
        /// built-in rules (first option, shield while shields last).
        var decider: String?
        var options: [BattleOption] = []

        /// Takes `advice`'s reason, decider and scored options.
        mutating func explain(by advice: some BattleAdviceTrace, reason: String) {
            self.reason = reason
            decider = advice.decider
            options = advice.options
        }

        var line: String {
            let delay = humanAt.map { String(format: " +%.2fs", $0 - t) } ?? ""
            let verdict = agrees.map { $0 ? "agree" : "DIFFER" } ?? "open"
            let later = botAt.map { String(format: ", then +%.2fs throw \(move ?? "?")", $0 - t) + (botReason.map { " (\($0))" } ?? "") } ?? ""
            let learned = net.map { " · net \($0)" + (netP.map { " \(Int(($0 * 100).rounded()))%" } ?? "") } ?? ""
            return String(format: "%7.2fs ", t) + "\(kind.rawValue): would \(intended)\(reason.map { " (\($0))" } ?? "")\(later); you \(human ?? "…")\(delay) · \(verdict)\(learned)"
        }
    }

    var switches = SwitchTracker()
    var shields = ShieldTracker()
    var energy: EnergyTracker
    /// The opponent's fast move and energy, from timing and our HP bar (`OpponentTracker`).
    var opponent: OpponentTracker
    var hp = HPTracker()
    /// What we'd do right now, for display ("Throw PSYSHOCK", "Shield", …); nil: just fast moves.
    private(set) var intent: String?
    /// Every call so far, oldest first.
    private(set) var calls: [Call] = []

    /// The open charge call's slot, so the human's tap can be matched to it.
    private var chargeCall: (index: Int, slot: Int)?
    /// A move thrown in this showing of the buttons: no new charge call until they hide, and its
    /// cost comes off the energy then (the buttons still read full until they go).
    private var thrownSlot: Int?
    /// The shield call and which of the tracker's throws it's for.
    private var shieldCall: (index: Int, throwIndex: Int)?
    private var switchCall: Int?
    /// A charge call whose buttons hid with no tap seen: what happened is read from what follows
    /// (a shield prompt for us: their move came first; a "… used <move>!" banner: ours).
    private var hiddenCharge: (index: Int, t: TimeInterval, ready: [EnergyTracker.Move], active: Int?, alive: Int?,
                               energy: Double?)?
    /// The opponent's throw hid the buttons of `hiddenCharge` (ours may still follow it, after a lost CMP tie).
    private var theirsFirst = false
    /// A forced-switch call whose prompt went with no tap seen: the next Pokémon in is the pick.
    private var pickedAfter: (index: Int, t: TimeInterval, before: String?, options: [String])?
    /// The forced prompt's options seen while it was up (the pick has to be one of them); cleared per prompt.
    private var lastPromptOptions: [String] = []
    /// The Pokémon out when the forced prompt came up (the one that fainted).
    private var fainted: String?
    private var myAlive: Int?
    private var opponentAlive: Int?
    /// The slots that were ready on the last update, for when the buttons have just gone.
    private var readyAtHide: Set<Int> = []
    /// The energy on the last update while the buttons showed (nil when only a floor was known).
    private var energyAtHide: Double?

    /// Less than this between a call and their throw, and the human couldn't have acted on it.
    static let reactionTime: TimeInterval = 1.0
    /// How long after the buttons hide a move banner is looked for.
    static let outcomeWindow: TimeInterval = 3
    /// A shield prompt this soon after the buttons hide means the opponent's move hid them.
    static let theirThrowWindow: TimeInterval = 1.5
    /// How long after the buttons hide to wait for them to be read again (for the energy drop).
    static let energyWindow: TimeInterval = 20
    /// How long after the forced prompt goes the new Pokémon's name is looked for.
    static let pickWindow: TimeInterval = 6

    /// Charged moves' base power by name (the same keys as `EnergyTracker.costs`).
    var powers: [String: Int]
    /// The effectiveness labels under the buttons ("SUPER EFFECTIVE"), by slot, as last read.
    private(set) var effects: [Int: EffectivenessFlash] = [:]

    /// Species, moves and damage for the opponent model; without it the model has no candidates.
    let catalog: OpponentCatalog?
    /// Labelled sprite prints for telling forms apart (`opponentSprite`); nil: sprites aren't used.
    var formGallery: FormPrintGallery?
    /// What the sprites did, per opponent name: prints kept as labels, and votes by form.
    private(set) var spriteLabels: [String: Int] = [:]
    private(set) var spriteVotes: [String: [String: Int]] = [:]
    /// Labelled prints wait this long before going into the gallery, and are dropped if the opponent changes
    /// first: the sprite changes before the name read does (195301: Keldeo's send-in at 59.3 s, name read 59.5 s;
    /// 114050: Giratina on screen at 63.6 s, name read 65.1 s — 1.5 s wasn't enough).
    static let labelSettle: TimeInterval = 2.5
    private var pendingLabels: [(t: TimeInterval, print: [Float], form: String, name: String)] = []
    /// When the battle's first opponent was first read (the countdown's still on), and how long that lasts.
    private var leadSeenAt: TimeInterval?
    static let countdown: TimeInterval = 3
    /// Our team's fast moves by species name (from the advisor), for telling our effectiveness labels from theirs.
    var myFastMoves: [String: String] = [:]
    /// When an effectiveness label was last seen (a label stays up for a few frames: one per appearance).
    private var lastLabelAt: TimeInterval = -100
    /// Before the battle: when an opponent's send-in banner ("Go, Girafarig!") was read. The countdown follows it
    /// ("3", "2", "1" aren't read by Vision), so fast moves are tapped from here — taps before "GO" do nothing,
    /// and "GO" itself is read late or missed now and then (live 2026-11-24 the bot sat idle at the start).
    private var sendInAt: TimeInterval?
    /// Their fast move counts as known (not guessed) at this probability, without a hit of it on our bar.
    static let fastMoveSureAt = 0.9
    /// Fast moves are tapped this long after an opponent's send-in banner while the battle isn't seen to start.
    static let preStartTaps: TimeInterval = 8
    /// Our HP-bar drops already passed to the opponent model, and whose they were.
    private var dropsSeen = 0
    private var hpFor: String?
    private var throwsSeen = 0

    init(costs: [String: Int] = [:], powers: [String: Int] = [:], catalog: OpponentCatalog? = nil) {
        energy = EnergyTracker(costs: costs)
        self.powers = powers
        self.catalog = catalog
        opponent = OpponentTracker(catalog: { name, clues in catalog?.species(name, clues: clues) })
    }

    // MARK: - Driving

    /// One tap (or the charge-up stroke after it) the bot would make now. Screen fractions.
    enum Action: Equatable, Sendable {
        /// Tap open field: queues a fast move.
        case fastMove
        /// Tap a ready charged-move button; the charge-up minigame follows.
        case charge(slot: Int, x: Double, move: String, undercharge: Bool = false)
        case shield(Bool)
        /// A forced-switch pick: the option under `x`.
        case pick(x: Double, name: String)
        /// A voluntary switch: tap the bench card (0 upper, 1 lower).
        case switchTo(card: Int, name: String)

        /// What it does, without where (a prompt option's x drifts between reads): for not repeating it.
        var key: String {
            switch self {
            case .fastMove: "fast"
            case .charge(let slot, _, _, _): "charge \(slot)"
            case .shield(let shield): "shield \(shield)"
            case .pick(_, let name): "pick \(name)"
            case .switchTo(let card, _): "switch \(card)"
            }
        }

        /// Where it taps (screen fractions, top-left origin).
        var target: (x: Double, y: Double) {
            switch self {
            case .fastMove: ShadowBattler.fieldTap
            case .charge(let slot, let x, _, _): (x, ChargedButtonReader.centreY(slot: slot))
            case .shield(let shield): ShieldTracker.tapTarget(shield: shield)
            case .pick(let x, _): (x, ShadowBattler.pickY)
            case .switchTo(let card, _): (ShadowBattler.cardX, card == 0 ? ShadowBattler.cardY.upper : ShadowBattler.cardY.lower)
            }
        }
    }

    /// Capture the same observed state the player uses, before the driver mutates its trackers.
    func decisionFrame(at t: TimeInterval, source: BattleDecisionFrame.Source = .observation,
                       action: Action? = nil, outcome: String? = nil) -> BattleDecisionFrame {
        let observedEnergy = shields.awaitingDecision
            ? opponent.energyBeforeLastThrow() : opponent.estimate(at: t)?.energy
        return BattleDecisionFrame(
            battleNumber: switches.battleNumber, t: t, source: source,
            state: situation(opponentEnergy: observedEnergy, at: t),
            action: (action ?? plannedAction(at: t)).map { action in
                switch action {
                case .fastMove:
                    .init(kind: .fastMove)
                case .charge(let slot, _, let name, let undercharge):
                    .init(kind: .charge, slot: slot, name: name, undercharge: undercharge)
                case .shield(let shield):
                    .init(kind: .shield, shield: shield)
                case .pick(_, let name):
                    .init(kind: .pick, name: name)
                case .switchTo(let card, let name):
                    .init(kind: .switchTo, slot: card, name: name)
                }
            }, outcome: outcome)
    }

    /// Open field for fast-move taps: clear of the buttons (y ≥ 0.85), the switch cards (x ≥ 0.84) and the header.
    static let fieldTap = (x: 0.45, y: 0.5)
    /// The forced prompt's portraits sit just above the names (y ≈ 0.915).
    static let pickY = 0.87
    /// Switch card centres (measured, plan "Switching").
    static let cardX = 0.906
    static let cardY = (upper: 0.608, lower: 0.698)
    /// The shield offer is answered this long after it shows, and a throw waits this long after the buttons do.
    static let offerSettle: TimeInterval = 0.35
    static let buttonsSettle: TimeInterval = 0.4
    /// The settle only matters this soon after one of ours came in (a switch, a pick, the lead). When the buttons
    /// come back after a charged move the game takes a throw at once — and a Pokémon on its last hit can't wait:
    /// live 2026-11-24 Crustle at 4% fainted to the fast move that landed in those 0.4 s.
    static let settleAfterSwitch: TimeInterval = 3
    /// With the buttons unread, fast-move taps go on this long after our HP bar was last seen (both minigames,
    /// a shield and the banners run ~6–8 s).
    static let battleViewMemory: TimeInterval = 10
    /// From a frame to the game taking our tap: capture, reading, deciding and the tap (~0.15 s) add up to about a
    /// turn. Throw calls are made for the opponent as they'll be then (`estimate(at: t + actionLag)`), so "they can
    /// throw" trips a turn sooner — live 2026-11-24 a hold-then-bait called at the last safe moment lost the tap
    /// to Golurk's Shadow Punch.
    static let actionLag: TimeInterval = 0.5
    /// A forced pick waits this long for the rollouts' choice, then takes the quick one.
    static let pickWait: TimeInterval = 1.5
    /// Effectiveness labels read less than this apart are the same label on consecutive frames.
    static let labelGap: TimeInterval = 0.3

    /// What the bot would do now, from the same decisions as the calls: a shield answer while the offer is up,
    /// the forced pick, a throw, a switch, else fast moves while the buttons show. Nil: nothing to do (an
    /// animation, the minigame, a menu, not in battle).
    func plannedAction(at t: TimeInterval) -> Action? {
        guard switches.inBattle else { return sendInAt.map { t - $0 <= Self.preStartTaps } ?? false ? .fastMove : nil }
        // The shield answer once the offer has settled (its text is read before the icon takes taps).
        if shields.awaitingDecision {
            guard let offer = shields.throwsAtUs.last?.offerAt, t - offer >= Self.offerSettle else { return nil }
            return .shield(decideShield().shield)
        }
        if let prompt = switches.prompt, !prompt.options.isEmpty {
            guard let i = switchCall, calls[i].human == nil, calls[i].reason != nil || t - calls[i].t >= Self.pickWait,
                  case let name = String(calls[i].intended.dropFirst("pick ".count)),
                  // Someone already came in (the pick went, and the prompt is read on for a moment): no second pick.
                  switches.activeName.map({ active in fainted.map { PokemonNameMatching.samePokemon(active, $0) } ?? true }) ?? true,
                  let option = prompt.options.first(where: { PokemonNameMatching.samePokemon($0.name, name) })
                      // The first option only when the pick's name wasn't read on the prompt at all — not when it
                      // was and has gone (it's the one coming in; the option left is the wrong Pokémon).
                      ?? (lastPromptOptions.contains { PokemonNameMatching.samePokemon($0, name) } ? nil : prompt.options.first)
            else { return nil }
            return .pick(x: option.x, name: option.name)
        }
        // Keep tapping the same switch card through the current fast move. Never
        // queue a field tap or change targets before this switch is confirmed.
        if switches.cardTapPending(at: t) {
            guard switchTapWouldTake(at: t), let card = switches.pendingCard,
                  let slot = switches.bench.first(where: { $0.card == card }) else { return nil }
            let name = slot.name ?? (switches.teamNames.indices.contains(slot.partyIndex)
                ? switches.teamNames[slot.partyIndex] : currentSwitchAdvice(at: t)?.switchTo)
            return name.map { .switchTo(card: card, name: $0) }
        }
        // A charged button tapped: while the buttons still show, the throw hasn't gone (it waits out a fast move
        // under way, or the tap didn't take) — fast moves meanwhile; once they hide, the minigame is coming.
        guard thrownSlot == nil else { return energy.moves.isEmpty ? nil : .fastMove }
        // Buttons not read (a charged move's animation, a switch-in, names still being read): keep tapping while
        // the battle view was seen lately. The game ignores taps during animations, so a spare one costs nothing,
        // and our HP bar hides through a whole charged-move sequence — a 1 s window lost fast moves after it.
        guard !energy.moves.isEmpty else {
            return t - hp.mine.lastSeen < Self.battleViewMemory && shields.prompt == nil ? .fastMove : nil
        }
        // A throw: the advisor's move if it's ready, else (no advisor) the plain choice. Not in the buttons' first
        // moments — after a switch they show before the game takes a throw (a snipe tapped then doesn't go).
        let cameIn = [switches.lastVoluntarySwitch, switches.lastForcedSwitch, battleStartedAt].compactMap { $0 }.max()
        let settle = cameIn.map { t - $0 < Self.settleAfterSwitch } ?? true ? Self.buttonsSettle : 0
        if let directive = endgameDirective {
            let current = situation(opponentEnergy: opponent.estimate(at: t)?.energy, at: t)
            if let action = Self.winningAction(directive.call, position: directive.position,
                                               current: current, age: t - directive.askedAt) {
                switch action {
                case .farm: return .fastMove
                case .throwMove(let name):
                    if energy.shownFor(at: t) >= settle,
                       let move = energy.moves.first(where: { EnergyTracker.sameMove($0.name, name)
                           && energy.isReady($0.slot) && energy.energyAllows($0.slot) }) {
                        return .charge(slot: move.slot, x: move.x, move: move.name)
                    }
                    // Not ready (or settling) yet: build energy toward it. Standing still would also keep the
                    // position — energy included — unchanged, so the same directive held the bot idle again and again.
                    return .fastMove
                case .switchTo(let name):
                    if switches.switchReadyIn(at: t) == 0, !switches.cardTapPending(at: t), switchTapWouldTake(at: t),
                       let slot = switches.bench.first(where: { $0.name.map { PokemonNameMatching.samePokemon($0, name) } ?? false })
                           ?? switches.benchSlot(forSpecies: name) {
                        return .switchTo(card: slot.card, name: slot.name ?? name)
                    }
                    // The timer or a card tap still pending: fast moves meanwhile, as without a directive.
                    return .fastMove
                }
            }
        }
        // Carry out an actionable switch before starting another charge or fast move.
        if let target = currentSwitchAdvice(at: t)?.switchTo, let slot = liveSwitchSlot(target, at: t),
           switchTapWouldTake(at: t) {
            return .switchTo(card: slot.card, name: slot.name ?? target)
        }
        if energy.shownFor(at: t) >= settle {
            if let advice = throwAdvice {
                if let name = advice.move,
                   let move = energy.moves.first(where: { EnergyTracker.sameMove($0.name, name) && energy.isReady($0.slot)
                       && energy.energyAllows($0.slot) }) {
                    return .charge(slot: move.slot, x: move.x, move: move.name, undercharge: advice.undercharge)
                }
                // A move with no button the reader knows (a Mega's third charged move sits raised between the
                // other two): the plain choice among the buttons instead of fast moves with a throw advised —
                // live 2026-12-02 114237 174.5 s, "throw Night Shade+" left Mega Sableye fast-moving for 3.4 s.
                if let name = advice.move, !energy.moves.contains(where: { EnergyTracker.sameMove($0.name, name) }),
                   let (move, _) = decideThrow(), energy.energyAllows(move.slot) {
                    return .charge(slot: move.slot, x: move.x, move: move.name)
                }
            } else if let (move, _) = decideThrow(), energy.energyAllows(move.slot) {
                return .charge(slot: move.slot, x: move.x, move: move.name)
            }
        }
        return .fastMove
    }

    /// Why the bot takes `action`, for the battle log: the advice behind it, and for a switch the fast move
    /// believed for their active (a switch decided on a guessed fast move reads as such).
    func reason(for action: Action) -> String? {
        switch action {
        case .fastMove:
            return nil
        case .charge:
            return throwAdvice?.reason
        case .shield:
            return decideShield().reason
        case .pick:
            return switchCall.flatMap { calls[$0].reason }
        case .switchTo(_, let name):
            let advice = switchAdvice.flatMap { a in a.advice.switchTo.map { PokemonNameMatching.samePokemon($0, name) } ?? false ? a.advice.reason : nil }
                ?? endgameCall?.call.text
            let belief = opponent.active.map { i in
                let p = opponent.pokemon[i]
                return p.ranked.first.map { "\(p.name): \($0.move.name) \(Int(($0.probability * 100).rounded()))%" }
                    ?? "\(p.name): fast move unknown"
            }
            return [advice, belief.map { "believed \($0)" }].compactMap { $0 }.joined(separator: " · ")
        }
    }

    /// The driver tapped a charged button but the buttons stayed up: the throw didn't go (not ready after all,
    /// a missed tap). Forget it, so fast moves and the next decision carry on.
    /// `lostToTheirs`: their charged move came first and ours wasn't queued behind it — the ready read was right,
    /// so the move can go again straight away.
    mutating func throwDidNotGo(lostToTheirs: Bool = false) {
        // Its "ready" was wrong (a misread ring latches for the whole showing): it must be seen ready again.
        if let slot = thrownSlot, !lostToTheirs { energy.forgetReady(slot) }
        if let call = chargeCall {
            close(call.index, human: String(localized: "tap didn't throw", comment: "Battle log: an attempted charged move did not activate"),
                  at: nil, agrees: nil)
            chargeCall = nil
        }
        thrownSlot = nil
        // A retry must calculate advice again from the current opponent and energy.
        throwAdvice = nil
        throwAdviceAt = -100
    }

    /// What the trackers know that the HUD coach's inputs want (`BattleCoachModel.setTracked`).
    struct Tracked: Equatable, Sendable {
        /// Ours on the field: the header's name and the charged moves on its buttons (nicknames hide the species).
        var myName: String?
        var myMoves: [String]
        var myHP: Double?
        /// Benched HP by the roster's names (last bar while it was out, else the cards' median).
        var myBenchHP: [String: Double]
        var opponentName: String?
        var opponentHP: Double?
    }

    var tracked: Tracked {
        let s = situation(opponentEnergy: nil, at: nil)
        var bench: [String: Double] = [:]
        for (index, hp) in s.myBenchHP where s.myRoster.indices.contains(index) {
            if let name = s.myRoster[index] { bench[name] = hp }
        }
        return Tracked(myName: switches.activeName, myMoves: s.myMoves, myHP: hp.mine.level, myBenchHP: bench,
                       opponentName: opponent.active.map { opponent.pokemon[$0].name }, opponentHP: hp.theirs.level)
    }

    /// Opponents holding prey (Cramorant after Surf or Dive), by name: true = Arrokuda (caught above half HP),
    /// false = Pikachu. An unshielded charged hit on one fires a counter at us (15% of our max HP + 1).
    private(set) var preyHeld: [String: Bool] = [:]
    /// Our last banner while one held prey: cleared once we know whether they shielded it.
    private var ourHitOnPrey: (name: String, t: TimeInterval)?

    private mutating func notePrey(user: String, move: String, at t: TimeInterval) {
        let key = EnergyTracker.key(move)
        if let a = opponent.active, PokemonNameMatching.matches(opponent.pokemon[a].name, user) {
            // Their Surf / Dive: a catch (only Cramorant's counts — others' are just moves, and harmless to track).
            if key == "SURF" || key == "DIVE", OpponentCatalog.key(opponent.pokemon[a].name).hasPrefix("cramorant") {
                preyHeld[opponent.pokemon[a].name] = (hp.theirs.level ?? 1) > 0.5
            }
        } else if let mine = switches.activeName, PokemonNameMatching.samePokemon(user, mine), let a = opponent.active,
                  preyHeld[opponent.pokemon[a].name] != nil, ourHitOnPrey == nil {
            ourHitOnPrey = (opponent.pokemon[a].name, t)
        }
    }

    /// Our hit on a prey-holder: shielded (their count dropped around it) keeps the prey, else the counter fired.
    private mutating func settlePrey(at t: TimeInterval) {
        guard let hit = ourHitOnPrey, t - hit.t > 8 else { return }
        if !shields.opponentShieldsUsed.contains(where: { abs($0 - hit.t) < 10 }) { preyHeld[hit.name] = nil }
        ourHitOnPrey = nil
    }

    /// The opponent model's line for the opponent on the field ("Empoleon: Metal Sound 59% · energy ~35 (25–40)").
    func opponentLine(at t: TimeInterval) -> String? { opponent.estimate(at: t)?.line }

    /// The HUD's opponents. A hand-picked fast move is handed to the opponent model as certain.
    private(set) var knownOpponents: [BattleKnownOpponent] = []

    mutating func setKnownOpponents(_ known: [BattleKnownOpponent]) {
        knownOpponents = known
        opponent.knownFastMoves = Dictionary(
            known.compactMap { k in k.fastConfirmed ? k.fastMoveName.map { (k.screenKey, $0) } : nil },
            uniquingKeysWith: { a, _ in a })
    }

    /// The opponent on the field, by the name read off the screen (`OpponentStripReader`).
    /// `cp` and `icons` (the header's) tell apart forms that share the name ("Kyurem").
    /// A feature print of the opponent's sprite (`OpponentSprite`, a clean view). When the CP, icons or moves
    /// seen already settled its form among those sharing the name, the print is a labelled example for the
    /// gallery; when several still fit, it votes among them (`OpponentTracker.spriteVote`).
    mutating func opponentSprite(_ print: [Float], at t: TimeInterval) {
        guard formGallery != nil, let catalog, let a = opponent.active else { return }
        commitLabels(before: t - Self.labelSettle)
        // Not during the countdown: its frames show an empty field under their bar (114714: two "3" frames taken
        // for Zygarde; the buttons already show then). After "GO" when it was read, else the lead's first
        // `countdown` seconds.
        if let start = battleStartedAt { guard t > start + 0.3 else { return } }
        else if let lead = leadSeenAt, a == 0, t - lead < Self.countdown { return }
        let p = opponent.pokemon[a]
        var clues = p.clues
        clues.seenMoves = p.seenMoves
        clues.sprite = nil
        clues.picked = nil
        let fitting = catalog.fittingForms(p.name, clues: clues)
        // Settled by the clues, or picked by hand among those still fitting: a labelled print.
        let label = fitting.count == 1 ? fitting[0] : p.clues.picked.flatMap { fitting.contains($0) ? $0 : nil }
        if let label {
            pendingLabels.append((t, print, label, p.name))
        } else if fitting.count > 1, let vote = formGallery?.vote(print, among: fitting) {
            spriteVotes[p.name, default: [:]][vote.form, default: 0] += 1
            opponent.spriteVote(vote.form, for: a)
        }
    }

    /// Moves the labelled prints older than `cutoff` into the gallery.
    private mutating func commitLabels(before cutoff: TimeInterval) {
        guard formGallery != nil else { return }
        while let first = pendingLabels.first, first.t <= cutoff {
            pendingLabels.removeFirst()
            if formGallery?.add(first.print, form: first.form) == true { spriteLabels[first.name, default: 0] += 1 }
        }
    }

    /// The labelled prints still waiting go into the gallery (the battle's over: nothing more will come in).
    mutating func commitPendingLabels() { commitLabels(before: .infinity) }

    /// A form picked by hand in Opponent Check (species id), for the opponent shown as `screenName`.
    mutating func formPicked(_ speciesId: String, screenName: String) {
        opponent.formPicked(speciesId, screenName: screenName)
    }

    mutating func opponentSeen(_ name: String, cp: Int? = nil, icons: [IconColor] = [], at t: TimeInterval) {
        let before = opponent.active, wasEmpty = opponent.pokemon.isEmpty
        opponent.opponentIn(name, clues: OpponentCatalog.FormClues(cp: cp, icons: icons), at: t)
        if wasEmpty, !opponent.pokemon.isEmpty { leadSeenAt = t }
        // A new opponent: the prints just before its name read may already show it.
        if opponent.active != before || (cp != nil && cp != opponent.active.flatMap({ opponent.pokemon[$0].clues.cp })) {
            pendingLabels.removeAll { t - $0.t < Self.labelSettle }
        }
        if opponent.active != before {
            hp.reset(.theirs, expected: opponent.active.map { opponentLastHP[opponent.pokemon[$0].name] ?? 1 })
            opponentEnteredAt = t
            if let a = opponent.active {
                opponentBefore = (before, t)
                tempo.setActive(.theirs, index: a, at: t)
            }
        }
    }

    /// Their switch timer (a swap by choice starts it, one after a faint doesn't), and who was out before the
    /// latest change and when — a faint read just after the change belongs to that one.
    private var tempo = TempoTracker()
    private var opponentBefore: (index: Int?, at: TimeInterval)?
    private var opponentFainted: Set<Int> = []

    /// When "GO" showed (the battle clock's zero).
    private var battleStartedAt: TimeInterval?
    /// When their Pokémon on the field came in, and the latest update's time.
    private var opponentEnteredAt: TimeInterval?
    private var lastUpdate: TimeInterval = 0

    // MARK: - Decisions

    /// The move we'd throw now, of the ready ones: the hardest hitter going by base power and the
    /// game's effectiveness label under its button (super effective ×1.6, not very ×0.625; STAB and
    /// stats aren't known here). Within 10% of each other, the cheaper one; unknown power counts as equal.
    ///
    /// While the opponent still has a shield, a cheaper ready move than that is thrown first as a
    /// bait (`bait` true): if they shield it, the harder one follows unshielded; if they don't, it
    /// still lands. With no shields left there's nothing to bait, so the hardest hitter goes.
    func decideThrow() -> (move: EnergyTracker.Move, bait: Bool)? {
        let ready = energy.moves.filter { energy.isReady($0.slot) }
        func hit(_ move: EnergyTracker.Move) -> Double {
            let multiplier = switch effects[move.slot] {
            case .superEffective: 1.6
            case .notVeryEffective: 0.625
            case nil: 1.0
            }
            return Double(powers[move.name] ?? 100) * multiplier
        }
        func cheaper(_ a: EnergyTracker.Move, _ b: EnergyTracker.Move) -> Bool { (a.cost ?? 0, a.slot) < (b.cost ?? 0, b.slot) }
        guard let best = ready.map(hit).max(),
              let nuke = ready.filter({ hit($0) >= best / 1.1 }).min(by: cheaper) else { return nil }
        // Unread shields count as some left (the start of a battle).
        if (shields.opponentShields ?? 2) > 0, let nukeCost = nuke.cost,
           let bait = ready.filter({ ($0.cost ?? .max) < nukeCost }).min(by: cheaper) {
            return (bait, true)
        }
        return (nuke, false)
    }

    /// Decides a shield from the battle state (the HUD builds one from the team and the engine's shield
    /// logic). Nil, or nil returned: the plain rule below.
    var shieldAdvisor: (@Sendable (BattleSituation) -> BattleShieldAdvice?)?
    /// Decides throws from the battle state (the engine's battle AI); nil, or nil returned: `decideThrow`.
    var throwAdvisor: (@Sendable (BattleSituation) -> BattleThrowAdvice?)?
    /// The latest throw advice while a move is ready, and when it was worked out.
    private var throwAdvice: BattleThrowAdvice?
    private var throwAdviceAt: TimeInterval = -100
    /// Since when a charged move has been ready without a throw (the catch watch's extra fast moves count from it).
    private var readySince: TimeInterval?
    /// How often the throw advice is worked out again while a move is ready.
    static let throwAdviceInterval: TimeInterval = 0.25
    /// The advice for the throw it was asked about (the tracker's index), so it's worked out once.
    private var shieldAdvice: (throwIndex: Int, advice: BattleShieldAdvice)?
    /// Ask the host for 3v3 shield rollouts at each throw (`takeRolloutRequest` / `refineShield`).
    var wantsShieldRollouts = false
    /// A throw at us the host should roll out: its index in `shields.throwsAtUs`, and the state then.
    private var rolloutRequest: (throwIndex: Int, situation: BattleSituation)?
    /// Rollout advice per throw, which beats the quick advisor's.
    private var rolledShield: [Int: BattleShieldAdvice] = [:]
    /// Ask the host for stay-or-switch advice while a switch is available (`takeSwitchRequest` / `refineSwitch`).
    var wantsSwitchAdvice = false
    /// How often the switch advice is asked for again while nothing changes.
    static let switchAdviceInterval: TimeInterval = 5
    /// How long a "switch" call waits for the human to switch.
    static let switchCallWindow: TimeInterval = 10
    /// When the charged-move buttons were last on a frame (the pixel reader, every frame; the move names come
    /// from slower OCR and stand for a while after the buttons go), and when "Attack incoming" last showed.
    private var buttonsSeenAt: TimeInterval?
    private var incomingSeenAt: TimeInterval?
    /// The charged buttons are up and untouched, by the names' band on the latest frame
    /// (`BattleSnapshot.buttonsShowing`). Unlike the move names (`energy.moves`, from OCR that clears a few passes
    /// late) this goes false as soon as a charged move, a switch or the minigame takes the battle view away, or a
    /// button is pressed.
    private(set) var buttonsUp = false
    /// Since when `buttonsUp` has held (nil while it doesn't).
    private(set) var buttonsShownSince: TimeInterval?
    private var buttonsHiddenAt: TimeInterval?
    /// Since when the band check has failed (nil: it passes).
    private var buttonsMissedSince: TimeInterval?
    /// The band check failing this long is a hide. Live 2026-12-02 113852 it dipped for 0.1–0.24 s with the buttons
    /// up; the real hides held (and were seen 0.2–0.5 s before OCR cleared the names).
    static let buttonsDownAfter: TimeInterval = 0.3

    /// The switch advice's age doesn't run while the battle view is away: nothing can be tapped then, and
    /// their charged move can take 10 s (live 2026-12-02 113852: "switch to Mimikyu, 89 vs stay 12" at 93.9 s
    /// expired at 101.9 s inside Skeledirge's Torch Song, before the buttons were back at 104.3 s). Our HP
    /// changing meanwhile asks again (`switchAskKey`); the newer advice replaces this.
    private mutating func pauseSwitchAdvice(hiddenFrom hidden: TimeInterval, at t: TimeInterval) {
        guard let advice = switchAdvice, advice.t <= hidden, advice.advice.switchTo != nil else { return }
        switchAdvice = (advice.key, advice.t + (t - hidden), advice.advice)
    }

    /// A card tap went nowhere when the battle view comes back after it (their charged move ate it) and stays
    /// `cardTapBackFor` with the same Pokémon out, or never left in `cardTapNoSwap` (a missed tap: a swap hides the
    /// buttons at once). Live 2026-12-02 113852 94.1 s: the Mimikyu tap went into Skeledirge's Torch Song and,
    /// held as pending, was never tried again — Mandibuzz sat in a 12-vs-89 matchup for 45 s.
    static let cardTapBackFor: TimeInterval = 0.8
    static let cardTapNoSwap: TimeInterval = 3
    private var cardTapBy: String?

    private mutating func checkCardTap(_ s: BattleSnapshot, at t: TimeInterval) {
        guard let tapAt = switches.cardTapAt, switches.cardTapPending(at: t) else { cardTapBy = nil; return }
        if cardTapBy == nil { cardTapBy = switches.activeName }
        // A new name on the header is the swap going through (the tracker resolves the tap itself).
        if let name = s.myName, let by = cardTapBy, !PokemonNameMatching.samePokemon(name, by) { return }
        guard shields.prompt == nil, switches.prompt == nil, let since = buttonsShownSince else { return }
        if since > tapAt ? t - since >= Self.cardTapBackFor : t - tapAt >= Self.cardTapNoSwap {
            switches.cardTapLost()
            cardTapBy = nil
            // The advice that tap carried out stands for another go: the interruption can outlast its
            // `switchAdviceMaxAge`. Our HP changing still asks again (`switchAskKey`), and newer advice replaces it.
            if let advice = switchAdvice, advice.key == matchupKey, advice.advice.switchTo != nil {
                switchAdvice = (advice.key, t, advice.advice)
            }
        }
    }
    /// A switch card tap only takes in the battle view itself. Taps go nowhere once a charged move starts (their
    /// "Attack incoming!" can show while the buttons still do), and a lost one holds the next for
    /// `SwitchTracker.tapWindow`: live 2026-11-30 015911 7.4 s and 012516 143.4 s tapped into the incoming banner.
    static let switchTapButtonsFresh: TimeInterval = 0.35
    static let switchTapAfterIncoming: TimeInterval = 2
    private func switchTapWouldTake(at t: TimeInterval) -> Bool {
        shields.prompt == nil
            && buttonsSeenAt.map { t - $0 <= Self.switchTapButtonsFresh } ?? false
            && incomingSeenAt.map { t - $0 > Self.switchTapAfterIncoming } ?? true
    }

    /// Switch advice stands this long for the matchup it was worked out for, unless newer advice replaces it.
    /// Rollouts take seconds, and our HP moves meanwhile: keyed by HP too, advice went stale before the driver
    /// could tap it (live 2026-11-30 003207 called "switch to Ursaluna, 88 vs stay 41" six times and never switched).
    static let switchAdviceMaxAge: TimeInterval = 8
    private var switchRequest: (id: Int, situation: BattleSituation)?
    /// A forced pick for the host to work out: the call, the state, and who fainted.
    private var pickRequest: (callIndex: Int, situation: BattleSituation, fainted: String?)?
    private var switchRequestsMade = 0
    /// The request key (matchup and our HP) and matchup the last request was for, when, and whether one is still out.
    private var switchAskedFor: (key: String, matchup: String, t: TimeInterval)?
    private var switchInFlight = false
    /// The latest switch advice, for the matchup it was worked out for.
    private(set) var switchAdvice: (key: String, t: TimeInterval, advice: BattleSwitchAdvice)?
    /// Who the switch advice for the matchup on screen says to bring in; nil: stay, or not advised yet.
    /// Not while the switch timer runs, nor for one that isn't a live bench card (it fainted, or the advice was
    /// for a stale team).
    var adviceSwitchTarget: String? {
        guard let advice = currentSwitchAdvice(at: lastUpdate), let target = advice.switchTo,
              liveSwitchSlot(target, at: lastUpdate) != nil else { return nil }
        return target
    }

    /// The switch advice for the matchup on screen, while it's fresh (`switchAdviceMaxAge`).
    private func currentSwitchAdvice(at t: TimeInterval) -> BattleSwitchAdvice? {
        guard let switchAdvice, switchAdvice.key == matchupKey, t - switchAdvice.t <= Self.switchAdviceMaxAge else { return nil }
        return switchAdvice.advice
    }

    /// The bench card a switch to `target` would tap, if a switch can be made now: in battle, the timer clear,
    /// and `target` on the bench — by name, by the team's order, or the one card left when its name is unknown
    /// (no party screen). A named card that isn't `target` means `target` fainted: none.
    private func liveSwitchSlot(_ target: String, at t: TimeInterval) -> SwitchTracker.BenchSlot? {
        guard switches.inBattle, switches.myAlive != 1, switches.switchReadyIn(at: t) == 0 else { return nil }
        let bench = switches.bench
        return bench.first(where: { $0.name.map { PokemonNameMatching.samePokemon($0, target) } ?? false })
            ?? switches.benchSlot(forSpecies: target)
            ?? (bench.count == 1 && bench[0].name == nil ? bench.first : nil)
    }
    /// Ask the host for the win con once their remaining team is known (`takeEndgameRequest` /
    /// `refineEndgame`, `BattleAdvisor.endgame`).
    var wantsEndgameAdvice = false
    /// How often the win con is worked out again while the endgame lasts (a replay may ask more often).
    static let endgameAdviceInterval: TimeInterval = 2
    var endgameInterval = Self.endgameAdviceInterval
    private var endgameRequest: (id: Int, situation: BattleSituation)?
    private var endgameRequestsMade = 0
    private var endgameAskedAt: TimeInterval?
    private var endgamePosition: EndgamePosition?
    private var endgameDirective: (call: EndgameSolver.Call, position: EndgamePosition, askedAt: TimeInterval)?
    private var endgameInFlight = false
    /// The latest win con, and when it came back.
    private(set) var endgameCall: (t: TimeInterval, call: EndgameSolver.Call)?
    /// Each change of win con this battle, for the report.
    private(set) var endgameLog: [(t: TimeInterval, call: EndgameSolver.Call)] = []

    /// The open "switch to …" call, and the voluntary switch last seen.
    private var voluntaryCall: Int?
    private var lastVoluntarySeen: TimeInterval?
    /// The last HP seen on each opponent (by name), kept while it's benched.
    private var opponentLastHP: [String: Double] = [:]
    /// The same for ours, by the header's name.
    private var myLastHP: [String: Double] = [:]

    /// A charged move seen thrown ("X used Y!"), until it's known whether it was shielded (`resolveHit`). Its
    /// damage then stands in for the bar, which charged moves and shields hide for seconds on end (live 175757:
    /// High Horsepower took Kyogre from 52% to 8% and no bar was read before it swapped out).
    private struct PendingHit {
        /// Our move hitting them (else theirs hitting us).
        var onTheirs: Bool
        var defender: String
        var move: String
        var share: Double
        var at: TimeInterval
        var levelBefore: Double?
        var shieldsBefore: Int?
        var blocked = false
    }
    private var pendingHit: PendingHit?
    /// The driver's shield answers, by throw at us (`noteBotShieldAnswer`). Not taps the tracker hears about:
    /// the offer keeps asking until the prompt goes, so the driver can tap again.
    private var botShieldAnswers: [Int: (shield: Bool, t: TimeInterval)] = [:]
    private var lastHitBanner: (user: String, move: String, t: TimeInterval)?

    /// The learned battle net's calls beside the coach's (`BattleAdvisor.netCall`): kind, state, and for a forced
    /// pick who fainted. Nil: none (only scored and shown, never acted on).
    var netAdvisor: (@Sendable (PublicBattleNet.Kind, BattleSituation, String?) -> BattleNetCall?)?
    /// The net's throw call from the latest throw advice.
    private var throwNet: BattleNetCall?
    /// The net's switch answer for the switch request out.
    private var switchNet: (id: Int, call: BattleNetCall)?
    /// What the net would do right now, for display ("Throw Hydro Cannon · 97%"); nil: no call.
    private(set) var netIntent: String?
    /// Each throw-advice tick and switch answer: the coach's call beside the net's (the report compares them).
    private(set) var netTicks: [(t: TimeInterval, kind: Call.Kind, coach: String, net: String)] = []
    /// What the battle has shown (`BattleSituation.publicEvents`), and what was last noted of it.
    private var publicEvents: [BattlePublicEvent] = []
    private var publicRunning = false
    private var publicShown: (opponent: String?, shields: Int?) = (nil, nil)
    private var ourChargeNotedAt: TimeInterval?
    private var lastPublicBanner: (user: String, move: String, t: TimeInterval)?
    /// "BLOCKED!" follows the banner by about a second; with none by then, the move landed.
    static let hitBlockWindow: TimeInterval = 2.5
    /// The banner shows again over the shield's animation (175757: Twister at 203.6 s and 205.3 s).
    static let sameBannerWindow: TimeInterval = 6
    /// Each charged move's damage put in for the bar, for the report.
    private(set) var hpEstimates: [(t: TimeInterval, text: String)] = []


    /// Shield or not, and why. Without an advisor (or with no team to go on): shield while shields last.
    func decideShield() -> BattleShieldAdvice {
        if let rolled = rolledShield[shields.throwsAtUs.count - 1] { return rolled }
        if let shieldAdvice, shieldAdvice.throwIndex == shields.throwsAtUs.count - 1 { return shieldAdvice.advice }
        let left = shields.myShields ?? 0
        return BattleShieldAdvice(shield: left > 0, reason: left > 0 ? "shields left" : "no shields left").by("shield-while-left")
    }

    private mutating func adviseShield() {
        let index = shields.throwsAtUs.count - 1
        guard let shieldAdvisor, index >= 0, shieldAdvice?.throwIndex != index else { return }
        if let advice = shieldAdvisor(situation(opponentEnergy: opponent.energyBeforeLastThrow(), at: nil)) {
            shieldAdvice = (index, advice)
        }
    }

    /// The matchup a switch decision is about: who's out on each side. Advice applies while it holds.
    private var matchupKey: String {
        "\(switches.activeName ?? "?")|\(opponent.active.map { opponent.pokemon[$0].name } ?? "?")"
    }

    /// When to ask again sooner than `switchAdviceInterval`: a new matchup, or our HP down a tenth — a switch can
    /// become right as ours runs low (the two-left doomed swap). The answer replaces the advice standing.
    private var switchAskKey: String {
        matchupKey + "|\(hp.mine.level.map { Int($0 * 10) } ?? -1)"
    }

    /// A forced pick for the host to work out (`BattleAdvisor.forcedPick`), once per prompt.
    mutating func takePickRequest() -> (callIndex: Int, situation: BattleSituation, fainted: String?)? {
        defer { pickRequest = nil }
        return pickRequest
    }

    /// The host's forced pick: the open call takes it.
    mutating func refinePick(_ advice: BattleSwitchAdvice?, callIndex: Int) {
        guard let advice, let target = advice.switchTo, calls.indices.contains(callIndex), calls[callIndex].human == nil else { return }
        calls[callIndex].intended = "pick \(target)"
        calls[callIndex].explain(by: advice, reason: advice.reason)
    }

    /// A stay-or-switch question for the host, if one is due.
    mutating func takeSwitchRequest() -> (id: Int, situation: BattleSituation)? {
        defer { switchRequest = nil }
        return switchRequest
    }

    /// The host's stay-or-switch advice for request `id`. A "switch" opens a call (once per matchup).
    mutating func refineSwitch(_ advice: BattleSwitchAdvice?, id: Int, at t: TimeInterval) {
        guard id == switchRequestsMade else { return }
        switchInFlight = false
        let net = switchNet.flatMap { $0.id == id ? $0.call : nil }
        if let advice, let net {
            netTicks.append((t, .switch, advice.switchTo.map { "switch to \($0)" } ?? "stay", net.intended))
        }
        guard let advice, let asked = switchAskedFor, asked.matchup == matchupKey,
              switches.myAlive != 1, switches.switchReadyIn(at: t) == 0,
              advice.switchTo.map({ liveSwitchSlot($0, at: t) != nil }) ?? true else { return }
        switchAdvice = (asked.matchup, t, advice)
        if let target = advice.switchTo, voluntaryCall == nil,
           !calls.contains(where: { $0.kind == .switch && $0.human == nil }) {
            calls.append(Call(kind: .switch, t: t, intended: "switch to \(target)"))
            calls[calls.count - 1].explain(by: advice, reason: advice.reason)
            calls[calls.count - 1].net = net?.intended
            calls[calls.count - 1].netP = net?.probability
            voluntaryCall = calls.count - 1
        } else if advice.switchTo == nil, let i = voluntaryCall {
            // It changed its mind before the human switched.
            close(i, human: "stayed", at: nil, agrees: false)
            voluntaryCall = nil
        }
    }

    /// Asks for switch advice while a voluntary switch is possible, and scores the human's switches.
    private mutating func trackSwitches(at t: TimeInterval) {
        // A voluntary switch by the human: score it against the advice.
        if let last = switches.lastVoluntarySwitch, last != lastVoluntarySeen {
            lastVoluntarySeen = last
            let into = switches.activeName ?? "?"
            if let i = voluntaryCall {
                let intended = String(calls[i].intended.dropFirst("switch to ".count))
                close(i, human: "switched to \(into)", at: last, agrees: PokemonNameMatching.samePokemon(intended, into))
                voluntaryCall = nil
            } else if let advice = switchAdvice, advice.advice.switchTo == nil, last - advice.t < Self.switchCallWindow,
                      // Advice within a reaction time of the switch showing came after the tap (the header lags it).
                      last - advice.t >= Self.reactionTime {
                calls.append(Call(kind: .switch, t: advice.t, intended: "stay"))
                calls[calls.count - 1].explain(by: advice.advice, reason: advice.advice.reason)
                close(calls.count - 1, human: "switched to \(into)", at: last, agrees: false)
            }
            switchAdvice = nil
        }
        if let i = voluntaryCall, t - calls[i].t > Self.switchCallWindow {
            close(i, human: "stayed", at: nil, agrees: false)
            voluntaryCall = nil
        }
        // Ask while a switch is possible: buttons up, timer clear, someone on the bench, nothing else on screen.
        guard wantsSwitchAdvice, !switchInFlight, switches.inBattle, !energy.moves.isEmpty,
              switches.myAlive != 1,
              switches.switchReadyIn(at: t) == 0, !switches.bench.isEmpty,
              switches.prompt == nil, shields.prompt == nil else { return }
        let key = switchAskKey
        if let asked = switchAskedFor, asked.key == key, t - asked.t < Self.switchAdviceInterval { return }
        switchAskedFor = (key, matchupKey, t)
        switchInFlight = true
        switchRequestsMade += 1
        switchRequest = (switchRequestsMade, situation(opponentEnergy: opponent.estimate(at: t)?.energy, at: t))
        switchNet = switchRequest.flatMap { request in netAdvisor?(.switch, request.situation, nil).map { (request.id, $0) } }
    }

    /// A win-con question for the host, if one is due.
    mutating func takeEndgameRequest() -> (id: Int, situation: BattleSituation)? {
        defer { endgameRequest = nil }
        return endgameRequest
    }

    /// The host's win con for request `id`.
    mutating func refineEndgame(_ call: EndgameSolver.Call?, id: Int, at t: TimeInterval) {
        guard id == endgameRequestsMade else { return }
        endgameInFlight = false
        let current = situation(opponentEnergy: opponent.estimate(at: t)?.energy, at: t)
        guard let call, current.hasKnownRemainingTeam else { return }
        endgameCall = (t, call)
        if let position = endgamePosition, let askedAt = endgameAskedAt {
            endgameDirective = (call, position, askedAt)
        }
        if endgameLog.last?.call != call { endgameLog.append((t, call)) }
        // Let the driver act on a fresh result without waiting for the next periodic throw calculation.
        throwAdviceAt = -100
        adviseThrow(at: t)
    }

    /// Search immediately when the remaining team is known, and again when the inputs change.
    private mutating func trackEndgame(at t: TimeInterval) {
        let situation = situation(opponentEnergy: opponent.estimate(at: t)?.energy, at: t)
        if !situation.hasKnownRemainingTeam {
            endgameCall = nil
            endgamePosition = nil
            endgameDirective = nil
        }
        guard wantsEndgameAdvice, !endgameInFlight, situation.hasKnownRemainingTeam, switches.inBattle, !energy.moves.isEmpty,
              switches.prompt == nil, shields.prompt == nil else { return }
        let position = EndgamePosition(situation)
        if let asked = endgameAskedAt, t - asked < endgameInterval, position == endgamePosition { return }
        if position != endgamePosition {
            endgameCall = nil
            endgameDirective = nil
        }
        endgameAskedAt = t
        endgameInFlight = true
        endgameRequestsMade += 1
        endgamePosition = position
        endgameRequest = (endgameRequestsMade, situation)
    }

    /// A solver result describes one position, not a plan to keep executing as HP, energy or survivors change.
    /// Exact observed values deliberately invalidate it on new evidence; timer buckets cover at most one turn.
    struct EndgamePosition: Equatable {
        var names: [String?]
        var moves: [String]
        var ready: [String]
        var hp: [Double?]
        var energy: [Double?]
        var shields: [Int?]
        var alive: [Int?]
        var fainted: Set<Int>
        var benchHP: [Int: Double]
        var benchEnergy: [String: Int]
        var switchTurns: [Int]
        var knownOpponents: [BattleKnownOpponent]
        var opponentPrey: Bool?
        var opponents: [BattleOpponentState]
        var opponentActive: Int?
        var opponentFastTurns: Int?
        var battleTurn: Int?

        init(_ c: BattleSituation) {
            names = [c.myName, c.opponent, c.opponentForm] + c.myRoster
            moves = c.myMoves + c.opponentSeenMoves + [c.opponentFastMove ?? ""]
            ready = c.myReady
            hp = [c.myHP, c.opponentHP]
            energy = [c.myEnergy, c.opponentEnergy]
            shields = [c.myShields, c.opponentShields]
            alive = [c.myAlive, c.opponentAlive]
            fainted = c.myFainted
            benchHP = c.myBenchHP
            benchEnergy = Dictionary(c.myEnergies.map { ($0.moves.sorted().joined(separator: "|"), Int($0.energy.rounded())) },
                                     uniquingKeysWith: { a, _ in a })
            switchTurns = [c.mySwitchIn, c.opponentSwitchIn].map { Int(ceil(max(0, $0) / 0.5)) }
            knownOpponents = c.knownOpponents
            opponentPrey = c.opponentPrey
            opponents = c.opponents
            opponentActive = c.opponentActive
            opponentFastTurns = c.opponentCooldown.map { Int(ceil(max(0, $0) / 0.5)) }
            battleTurn = c.battleElapsed.map { Int($0 / 0.5) }
        }
    }

    static func winningAction(_ call: EndgameSolver.Call, position: EndgamePosition,
                              current: BattleSituation, age: TimeInterval) -> EndgameSolver.Directive? {
        guard age >= 0, age <= 1.2, call.winnable == true, position == EndgamePosition(current) else { return nil }
        return call.action
    }

    static func endgameThrow(_ call: EndgameSolver.Call, position: EndgamePosition,
                             current: BattleSituation, age: TimeInterval) -> String? {
        guard age >= 0, age <= actionLag, call.winnable == true, position == EndgamePosition(current),
              let move = call.requiredThrow, current.myReady.contains(where: { EnergyTracker.sameMove($0, move) }) else { return nil }
        return move
    }

    /// The throw at us the host should roll out (once per throw), if any.
    mutating func takeRolloutRequest() -> (throwIndex: Int, situation: BattleSituation)? {
        defer { rolloutRequest = nil }
        return rolloutRequest
    }

    /// The host's 3v3 rollout advice for throw `throwIndex`: it replaces the quick call, and an open shield
    /// call for that throw takes it.
    mutating func refineShield(_ advice: BattleShieldAdvice, throwIndex: Int) {
        rolledShield[throwIndex] = advice
        if let call = shieldCall, call.throwIndex == throwIndex, calls[call.index].human == nil {
            calls[call.index].intended = advice.shield ? "shield" : "not shield"
            calls[call.index].explain(by: advice, reason: advice.reason)
        }
    }

    /// The opponent's HP on the field: its bar, else — one coming back in, its bar fading in under "Go, X!" — what it
    /// had when it last went out. Nil only for one never read: assumed full. (Live 2026-11-24 a ~30% Ho-Oh back
    /// in was taken as full, and Reshiram threw Draco Meteor into it.)
    private func theirHP(_ name: String?) -> Double? {
        hp.theirs.level ?? name.flatMap { opponentLastHP[$0] }
    }

    private func situation(opponentEnergy: Double?, at t: TimeInterval?) -> BattleSituation {
        let them = opponent.active.map { opponent.pokemon[$0] }
        let ready = energy.moves.filter { energy.isReady($0.slot) }
        let readyCost = ready.compactMap(\.cost).max().map(Double.init)
        var s = BattleSituation(
            opponent: them?.name ?? "", opponentEnergy: opponentEnergy,
            opponentCooldown: t.flatMap { opponent.fastMoveRemaining(at: $0) },
            myEnergy: [energy.energy, readyCost].compactMap { $0 }.max(), myReady: ready.map(\.name),
            opponentFastMove: them?.ranked.first?.move.name, opponentSeenMoves: them?.seenMoves ?? [],
            myName: switches.activeName, myMoves: (energy.moves.isEmpty ? energy.lastMoves : energy.moves).map(\.name),
            myShields: shields.myShields, opponentShields: shields.opponentShields,
            myHP: hp.mine.level, opponentHP: theirHP(them?.name))
        s.opponentForm = them?.species?.name
        if let them {
            let ranked = them.ranked
            s.opponentFastMoveSeen = opponent.dropsUsed.contains { $0.pokemon == them.name }
                || (ranked.first?.probability ?? 0) >= Self.fastMoveSureAt
            s.opponentFastCandidates = ranked.filter { $0.probability >= OpponentTracker.rangeCutoff }.map(\.move.name)
        }
        s.myRoster = switches.roster
        s.myFainted = switches.fainted
        s.myAlive = switches.myAlive
        // A benched Pokémon's HP: its bar from when it was last out; one that hasn't been out is full. (The
        // switch cards' HP reads are biased low — a full Blastoise read 0.34–0.66 — so they aren't used.)
        s.myBenchHP = Dictionary(switches.bench.compactMap { slot in
            slot.name.flatMap { name in myLastHP.first { PokemonNameMatching.matches($0.key, name) }?.value }.map { (slot.partyIndex, $0) }
        }, uniquingKeysWith: { a, _ in a })
        s.myEnergies = energy.energies.map { BattleEnergyState(moves: $0.moves, energy: $0.energy) }
        let at = t ?? 0
        s.opponents = opponent.pokemon.indices.map { i in
            let estimate = opponent.estimate(for: i, at: at)
            let p = opponent.pokemon[i]
            return BattleOpponentState(name: p.name, energy: estimate.energy, fastMove: p.ranked.first?.move.name,
                                 seenMoves: p.seenMoves, hp: i == opponent.active ? theirHP(p.name) : opponentLastHP[p.name],
                                 form: p.species?.name, fainted: opponentFainted.contains(i),
                                 energyLow: estimate.energyRange.lowerBound)
        }
        if t != nil, let a = opponent.active { s.opponentEnergyLow = opponent.estimate(for: a, at: at).energyRange.lowerBound }
        s.opponentActive = opponent.active
        s.opponentAlive = opponentAlive
        s.knownOpponents = knownOpponents
        s.opponentInFor = opponentEnteredAt.map { (t ?? lastUpdate) - $0 }
        s.opponentSwitchIn = tempo.switchRemaining(.theirs, at: t ?? lastUpdate)
        s.mySwitchIn = switches.switchReadyIn(at: t ?? lastUpdate)
        s.myReadyFor = readySince.map { (t ?? lastUpdate) - $0 }
        s.promptOptions = switches.prompt?.options.map(\.name) ?? []
        s.opponentPrey = them.flatMap { preyHeld[$0.name] }
        s.battleElapsed = battleStartedAt.map { (t ?? lastUpdate) - $0 }
        s.shieldOpportunity = max(0, shields.throwsAtUs.count - 1)
        s.publicEvents = publicEvents
        return s
    }

    /// The throw advice, worked out again every `throwAdviceInterval` while a move is ready.
    private mutating func adviseThrow(at t: TimeInterval) {
        guard let throwAdvisor, thrownSlot == nil, energy.moves.contains(where: { energy.isReady($0.slot) }) else {
            throwAdvice = nil
            throwNet = nil
            readySince = nil
            return
        }
        if readySince == nil { readySince = t }
        guard t - throwAdviceAt >= Self.throwAdviceInterval else { return }
        throwAdviceAt = t
        var situation = situation(opponentEnergy: opponent.estimate(at: t + Self.actionLag)?.energy, at: t)
        situation.lookAhead = Self.actionLag
        throwAdvice = throwAdvisor(situation)
        throwNet = netAdvisor?(.throw, situation, nil)
        // Scored on the advice as it stands when this returns (the endgame below may replace it).
        defer {
            if let net = throwNet, let advice = throwAdvice {
                netTicks.append((t, .charge, advice.move.map { "throw \($0)" } ?? "hold", net.intended))
            }
        }
        if let directive = endgameDirective {
            let current = self.situation(opponentEnergy: opponent.estimate(at: t)?.energy, at: t)
            if let action = Self.winningAction(directive.call, position: directive.position,
                                              current: current, age: t - directive.askedAt) {
                let move: String? = if case .throwMove(let name) = action { name } else { nil }
                throwAdvice = BattleThrowAdvice(move: move,
                                                reason: String(localized: "win con: follow the winning continuation",
                                                               comment: "Battle bot follows the current known-team search result"),
                                                decider: "endgame-solver")
                return
            }
            if let move = Self.endgameThrow(directive.call, position: directive.position, current: current, age: t - directive.askedAt) {
                throwAdvice = BattleThrowAdvice(move: move, reason: "endgame: holding loses; \(move) keeps a winning line",
                                                decider: "endgame-solver")
            }
        }
    }

    func decidePick(_ prompt: SwitchPrompt) -> SwitchOption? {
        prompt.options.first
    }

    /// "Next game" on the HUD: drop this battle's opponents, advice and trackers now rather than waiting for the
    /// next "GO" (which can be missed). The next battle start — "GO", or a full header — starts it over.
    mutating func startNextGame() {
        invalidatePendingAdvice()
        resetBattle(startedAt: nil, keepingLead: false)
        switches.endBattle()
        intent = nil
    }

    /// A rematch must not inherit in-flight latches or results from the previous battle.
    private mutating func invalidatePendingAdvice() {
        switchRequest = nil
        switchInFlight = false
        switchAskedFor = nil
        switchAdvice = nil
        switchRequestsMade += 1
        pickRequest = nil
        rolloutRequest = nil
        shieldAdvice = nil
        rolledShield = [:]
        throwAdvice = nil
        endgameRequest = nil
        endgameInFlight = false
        endgameAskedAt = nil
        endgamePosition = nil
        endgameDirective = nil
        endgameCall = nil
        endgameRequestsMade += 1
    }

    // MARK: - Input

    mutating func apply(_ s: BattleSnapshot, at t: TimeInterval) {
        noteSendIn(s, at: t)
        if let buttons = s.chargedButtons {
            // No band check (an older recording, or no template yet): the names stand for the buttons, as before.
            let wasUp = buttonsUp
            let seen = !buttons.isEmpty && s.buttonsShowing != false
            if seen { buttonsMissedSince = nil } else if buttonsMissedSince == nil { buttonsMissedSince = t }
            // A band check that fails for a moment (a fast move's effect over the names) isn't a hide; the names
            // gone from OCR are.
            buttonsUp = seen || (!buttons.isEmpty && buttonsMissedSince.map { t - $0 < Self.buttonsDownAfter } ?? false)
            if buttonsUp {
                if !wasUp, let hidden = buttonsHiddenAt { pauseSwitchAdvice(hiddenFrom: hidden, at: t) }
                if seen { buttonsSeenAt = t }
                if buttonsShownSince == nil { buttonsShownSince = t }
                buttonsHiddenAt = nil
            } else {
                if wasUp { buttonsHiddenAt = buttonsMissedSince ?? t }
                buttonsShownSince = nil
            }
        }
        if s.screenText?.contains(where: { $0.text.range(of: "incoming", options: .caseInsensitive) != nil }) == true {
            incomingSeenAt = t
        }
        // A label belongs to the button it sits under (a single move's button is centred).
        if let labels = s.moveEffects {
            effects = [:]
            for label in labels {
                let buttons = energy.moves.isEmpty ? ChargedButtonReader.centresX.enumerated().map { ($0.offset, $0.element) }
                                                   : energy.moves.map { ($0.slot, $0.x) }
                if let slot = buttons.min(by: { abs($0.1 - label.x) < abs($1.1 - label.x) })?.0 { effects[slot] = label.effect }
            }
        }
        let previousBattle = switches.battleNumber
        switches.apply(s, at: t)
        checkCardTap(s, at: t)
        let newBattle = switches.battleNumber != previousBattle
        if newBattle { invalidatePendingAdvice() }
        shields.apply(s, at: t)
        energy.apply(s, at: t)
        _ = switches.takeNotes()
        _ = shields.takeNotes()
        _ = energy.takeNotes()
        trackOpponent(s, newBattle: newBattle, at: t)
        if let alive = s.myAlive { myAlive = alive }
        // Register a newly hidden charge before looking for its outcome: OCR can deliver
        // the move banner in the very same snapshot that hides the buttons.
        update(at: t)
        resolveOutcomes(s, at: t)
    }

    /// Before the battle: an opponent's "Go, X!" (not one of ours) starts the pre-start taps; a party screen, a
    /// result or the battle starting ends them.
    private mutating func noteSendIn(_ s: BattleSnapshot, at t: TimeInterval) {
        if s.partyScreen != nil || s.result != nil || switches.inBattle { sendInAt = nil }
        guard !switches.inBattle, s.partyScreen == nil, s.result == nil, let lines = s.screenText else { return }
        for line in lines {
            let text = line.text.trimmingCharacters(in: .whitespaces)
            guard text.lowercased().hasPrefix("go,") else { continue }
            let name = String(text.dropFirst(3)).trimmingCharacters(in: CharacterSet(charactersIn: " !."))
            guard name.filter(\.isLetter).count >= 3,
                  !switches.teamNames.contains(where: { PokemonNameMatching.samePokemon($0, name) }),
                  !switches.roster.contains(where: { $0.map { PokemonNameMatching.samePokemon($0, name) } ?? false }) else { continue }
            sendInAt = t
        }
    }

    /// Forgets the battle so far, for one starting at `t` (nil: not yet — "Next game" before the "GO").
    private mutating func resetBattle(startedAt t: TimeInterval?, keepingLead: Bool) {
        battleStartedAt = t
        opponent.reset(keepingLead: keepingLead)
        tempo = TempoTracker()
        opponentBefore = nil
        opponentFainted = []
        hp = HPTracker()
        dropsSeen = 0
        throwsSeen = 0
        rolledShield = [:]
        endgameCall = nil
        endgameLog = []
        endgameAskedAt = nil
        endgamePosition = nil
        endgameDirective = nil
        endgameInFlight = false
        endgameRequestsMade += 1
        opponentLastHP = [:]
        pendingHit = nil
        botShieldAnswers = [:]
        lastHitBanner = nil
        publicEvents = []
        publicRunning = false
        publicShown = (nil, nil)
        ourChargeNotedAt = nil
        lastPublicBanner = nil
        hpEstimates = []
        preyHeld = [:]
        ourHitOnPrey = nil
        myLastHP = [:]
    }

    /// Feeds the opponent model: when fast moves run (our buttons show), their throws (a shield
    /// prompt for us), move banners, and our HP-bar drops (their fast moves landing).
    /// `newBattle`: the switch tracker started a battle this frame — on "GO", or inferred from a full header
    /// after losses when back-to-back battles skip the "GO" frame, which would otherwise keep last battle's opponents.
    private mutating func trackOpponent(_ s: BattleSnapshot, newBattle: Bool, at t: TimeInterval) {
        if s.battleStarted == true || newBattle { resetBattle(startedAt: t, keepingLead: s.battleStarted == true) }
        opponent.setRunning(!energy.moves.isEmpty, at: t)
        notePublicRunning(!energy.moves.isEmpty, at: t)
        if shields.throwsAtUs.count < throwsSeen { throwsSeen = 0 }
        while throwsSeen < shields.throwsAtUs.count {
            opponent.opponentThrew(at: shields.throwsAtUs[throwsSeen].start)
            notePublic({ .chargeStarted(t: $0, ours: false) }, at: shields.throwsAtUs[throwsSeen].start)
            if wantsShieldRollouts {
                rolloutRequest = (throwsSeen, situation(opponentEnergy: opponent.energyBeforeLastThrow(), at: t))
            }
            throwsSeen += 1
        }
        if let alive = s.opponentAlive {
            // A faint: the one out, or — read just after the change — the one it replaced (that swap was forced).
            if let was = opponentAlive, alive < was {
                let recent = opponentBefore.flatMap { t - $0.at <= TempoTracker.lateFaintWindow ? $0.index : nil }
                if let fainted = recent ?? opponent.active {
                    tempo.fainted(.theirs, index: fainted, at: t)
                    opponentFainted.insert(fainted)
                }
                opponentBefore = nil
            }
            opponentAlive = alive
        }
        if let level = hp.theirs.level, let a = opponent.active { opponentLastHP[opponent.pokemon[a].name] = level }
        // Under the name the bar belongs to (`hpFor`): the header may already show the next one in.
        if let level = hp.mine.level, let name = hpFor { myLastHP[name] = level }
        // Before the banners: a fragment of the banner on the same frame mustn't resolve the hit first.
        if s.screenText?.contains(where: { $0.text.uppercased().filter(\.isLetter).contains("BLOCKED") }) == true,
           let hit = pendingHit, t >= hit.at {
            pendingHit?.blocked = true
        }
        for line in s.screenText ?? [] {
            guard let range = line.text.range(of: " used ", options: .caseInsensitive) else { continue }
            let user = String(line.text[..<range.lowerBound])
            let move = String(line.text[range.upperBound...]).trimmingCharacters(in: CharacterSet(charactersIn: "!. •"))
            opponent.moveBanner(user: user, move: move, at: t)
            notePrey(user: user, move: move, at: t)
            noteHit(user: user, move: move, at: t)
            notePublicBanner(user: user, move: move, at: t)
        }
        notePublicField(at: t)
        // Our bar's drops belong to the Pokémon out; a new one starts afresh, and its damage shares with it.
        if let name = switches.activeName, name != hpFor {
            hpFor = name
            let expected = myLastHP.first { PokemonNameMatching.samePokemon($0.key, name) }?.value
            hp.reset(.mine, expected: expected ?? 1)
            dropsSeen = 0
            let catalog = catalog
            opponent.mine = name
            opponent.hitShare = { them, move in catalog?.hitShare(opponent: them, fastMove: move, mine: name) }
            opponent.hitEffect = { them, move in catalog?.effectiveness(attacker: them, fastMove: move, defender: name) }
            let ours = myFastMoves.first { PokemonNameMatching.samePokemon($0.key, name) }?.value
            opponent.ourEffect = { them in ours.flatMap { catalog?.effectiveness(attacker: name, fastMove: $0, defender: them) } }
        }
        if let flash = s.flash {
            if t - lastLabelAt > Self.labelGap { opponent.effectivenessLabel(superEffective: flash == .superEffective, at: t) }
            lastLabelAt = t
        }
        resolveHit(at: t)
        if let bars = s.hpBars {
            hp.apply(bars, at: t)
            if hp.mine.drops.count < dropsSeen { dropsSeen = 0 }
            for drop in hp.mine.drops.dropFirst(dropsSeen) { opponent.ourDrop(drop.amount, at: drop.t) }
            dropsSeen = hp.mine.drops.count
        }
        settlePrey(at: t)
        opponent.tick(at: t)
        _ = opponent.takeNotes()
    }

    /// Which of the ready moves went, from the energy once the buttons are back: it fell by about the
    /// move's cost (a fast move or two may have landed since, so up to ~12 less). Nil until the energy
    /// has been read again, or when the energy before wasn't known exactly.
    private func thrownByEnergyDrop(_ ready: [EnergyTracker.Move], before: Double?) -> EnergyTracker.Move? {
        guard let before, energy.estimatedAt != nil, let after = energy.energy,
              energy.moves.allSatisfy({ move in ready.contains { $0.slot == move.slot && EnergyTracker.sameMove($0.name, move.name) } })
        else { return nil }
        let drop = before - after
        let fits = ready.filter { move in move.cost.map { Double($0) >= drop - 2 && Double($0) <= drop + 14 } ?? false }
        return fits.count == 1 ? fits.first : nil
    }

    /// Fills in what the human did when no tap was seen for it (a recording made on the phone, a
    /// missed click), from what the game shows next.
    private mutating func resolveOutcomes(_ s: BattleSnapshot, at t: TimeInterval) {
        if let hidden = hiddenCharge {
            let thrown = (s.screenText ?? []).compactMap { item -> EnergyTracker.Move? in
                let line = item.text
                guard let range = line.range(of: " used ", options: .caseInsensitive) else { return nil }
                let mine = hidden.active.flatMap { switches.roster[$0] } ?? switches.activeName
                guard let mine, PokemonNameMatching.samePokemon(String(line[..<range.lowerBound]), mine) else { return nil }
                let move = EnergyTracker.key(String(line[range.upperBound...]))
                return hidden.ready.first { EnergyTracker.sameMove($0.name, move) }
            }.first
            let index = hidden.index
            // Their throw hides the buttons and brings the prompt within about a second; after ours the
            // minigame and animation run for seconds first, so a prompt later than that is their next move.
            if s.shieldPrompt == .incoming || s.shieldPrompt == .offer || s.shieldPrompt == .noneLeft,
               t - hidden.t <= Self.theirThrowWindow, !theirsFirst {
                // Their move hid the buttons. Either we didn't throw, or we did and lost the charged-move priority
                // tie (CMP) — then ours still goes, after theirs: wait for its banner or the energy drop.
                theirsFirst = true
            } else if let thrown {
                close(index, human: theirsFirst ? "threw \(thrown.name) after theirs (lost CMP)" : "threw \(thrown.name)",
                      at: hidden.t, agrees: Self.same(calls[index].move, thrown.name))
                hiddenCharge = nil
                theirsFirst = false
            } else if theirsFirst {
                // Ours would follow their move's shield decision and animation (seconds): judge once the buttons
                // are back, by the energy.
                guard energy.estimatedAt != nil || t - hidden.t > Self.energyWindow else { return }
                if let thrown = thrownByEnergyDrop(hidden.ready, before: hidden.energy) {
                    close(index, human: "threw \(thrown.name) after theirs (lost CMP)", at: hidden.t,
                          agrees: Self.same(calls[index].move, thrown.name))
                } else {
                    // A hold call agrees (the bot hadn't wanted to throw yet either). A throw call their move beat by
                    // less than a reaction time wasn't the human's choice: unknown.
                    let agrees: Bool? = calls[index].move == nil ? true : (hidden.t - (calls[index].botAt ?? calls[index].t) < Self.reactionTime ? nil : false)
                    close(index, human: "held (their move came first)", at: nil, agrees: agrees)
                }
                hiddenCharge = nil
                theirsFirst = false
            } else if t - hidden.t > Self.outcomeWindow {
                // An attempted tap isn't proof. Give its minigame and banner time to
                // finish before falling back to energy evidence or an unknown result.
                if energy.moves.isEmpty, t - hidden.t < Self.energyWindow {
                    return
                }
                if switches.active != hidden.active {
                    close(index, human: "switched instead", at: nil, agrees: false)
                } else if let alive = myAlive, let before = hidden.alive, alive < before {
                    close(index, human: "fainted first", at: nil, agrees: nil)
                } else if hidden.ready.count == 1, let only = hidden.ready.first {
                    // No banner read, but only one move could have gone.
                    close(index, human: "threw \(only.name)", at: hidden.t, agrees: Self.same(calls[index].move, only.name))
                } else if let thrown = thrownByEnergyDrop(hidden.ready, before: hidden.energy) {
                    close(index, human: "threw \(thrown.name)", at: hidden.t, agrees: Self.same(calls[index].move, thrown.name))
                } else if energy.estimatedAt == nil, t - hidden.t < Self.energyWindow {
                    return      // wait for the buttons to be read again
                } else {
                    close(index, human: "threw (move not read)", at: nil, agrees: nil)
                }
                hiddenCharge = nil
            }
        }
        // A shield call settles with the throw: our count dropped, or it didn't.
        if let call = shieldCall, call.throwIndex < shields.throwsAtUs.count, shields.throwsAtUs[call.throwIndex].settled {
            let item = shields.throwsAtUs[call.throwIndex]
            let human = item.shielded ? "shielded" : "didn't shield"
            close(call.index, human: human, at: item.shieldTapAt ?? item.notNowAt,
                  agrees: calls[call.index].intended == (item.shielded ? "shield" : "not shield"))
            shieldCall = nil
        }
        // A forced pick: the next Pokémon in.
        // Every option seen while the prompt is up (the last reads, as the panel slides away, can miss one) — each
        // spelling, so a misread first one ("erave er") doesn't hide the species name a pick is checked against.
        for option in switches.prompt?.options ?? [] where !lastPromptOptions.contains(option.name) {
            lastPromptOptions.append(option.name)
        }
        if let pick = pickedAfter {
            // The next name in that's one of the options (the header shows other text mid-animation).
            if let name = switches.activeName, !(pick.before.map { PokemonNameMatching.matches($0, name) } ?? false),
               pick.options.isEmpty || pick.options.contains(where: { PokemonNameMatching.samePokemon($0, name) }) {
                let intended = calls[pick.index].intended.dropFirst("pick ".count)
                close(pick.index, human: "picked \(name)", at: nil, agrees: PokemonNameMatching.samePokemon(String(intended), name))
                pickedAfter = nil
            } else if t - pick.t > Self.pickWindow {
                close(pick.index, human: "no pick seen", at: nil, agrees: nil)
                pickedAfter = nil
            }
        }
    }

    /// The driver answered the shield offer for the latest throw at us. Kept apart from `click`: the offer stays
    /// open (and may be answered again) until the prompt goes, but the hit's damage shouldn't go in meanwhile.
    mutating func noteBotShieldAnswer(_ shield: Bool, at t: TimeInterval) {
        guard let index = shields.throwsAtUs.indices.last, botShieldAnswers[index] == nil || shield else { return }
        botShieldAnswers[index] = (shield, t)
    }

    /// A human tap on the phone's screen.
    mutating func click(x: Double, y: Double, at t: TimeInterval) {
        // Record voluntary switches as attempts too. Without this the driver kept
        // fast-tapping between repeated card taps through a four-turn Volt Switch.
        if x > 0.84, abs(y - Self.cardY.upper) < 0.04 || abs(y - Self.cardY.lower) < 0.04,
           switches.inBattle, shields.prompt == nil, switches.prompt == nil {
            // Retries share the first attempt's clock so a missed switch can still expire.
            if !switches.cardTapPending(at: t) {
                switches.noteCardTap(abs(y - Self.cardY.upper) < abs(y - Self.cardY.lower) ? 0 : 1, at: t)
            }
            return
        }
        // A forced-switch pick: the option nearest the tap, in the panel at the bottom.
        if let i = switchCall, let prompt = switches.prompt, y > 0.76, y < 0.96,
           let option = prompt.options.min(by: { abs($0.x - x) < abs($1.x - x) }) {
            close(i, human: "picked \(option.name)", at: t,
                  agrees: PokemonNameMatching.samePokemon(String(calls[i].intended.dropFirst("pick ".count)), option.name))
            switchCall = nil
            return
        }
        // Shield prompt: the icon or "NOT NOW".
        if shields.prompt == .offer {
            let icon = ShieldPromptText.shieldButton, notNow = ShieldPromptText.notNowButton
            if abs(x - icon.x) < 0.12, abs(y - icon.y) < 0.055 {
                shields.noteShieldTap(at: t)
                if let call = shieldCall { close(call.index, human: "shielded", at: t, agrees: calls[call.index].intended == "shield"); shieldCall = nil }
            } else if abs(x - notNow.x) < 0.15, abs(y - notNow.y) < 0.025 {
                shields.noteNotNow(at: t)
                if let call = shieldCall { close(call.index, human: "didn't shield", at: t, agrees: calls[call.index].intended == "not shield"); shieldCall = nil }
            }
            return
        }
        // A tap on a ready charged button throws it.
        // Within a ready (swollen) button's radius of its centre: 0.0975 of the width, ~0.045 of the height (a
        // Mega's third button is raised).
        guard energy.showing(at: t),
              let move = energy.moves.min(by: { abs($0.x - x) < abs($1.x - x) }),
              abs(move.x - x) < 0.0975, abs(y - move.y) < 0.045, energy.isReady(move.slot) else { return }
        guard thrownSlot == nil else { return }
        if let call = chargeCall {
            // A tap can be ignored during a switch or launch a different move. Keep the call
            // open until the buttons hide and the banner or energy change confirms the outcome.
            close(call.index, human: String(localized: "tapped \(move.name) (unconfirmed)",
                                           comment: "Battle log: charged move button tapped, awaiting the observed outcome"),
                  at: t, agrees: nil)
        }
        thrownSlot = move.slot
    }

    // MARK: - Calls

    private mutating func update(at t: TimeInterval) {
        lastUpdate = t
        trackSwitches(at: t)
        trackEndgame(at: t)
        if let slot = thrownSlot, energy.moves.isEmpty {
            energy.noteThrow(slot: slot)
            thrownSlot = nil
        }
        adviseThrow(at: t)
        // Charge: a move turned ready.
        if chargeCall == nil, hiddenCharge == nil, thrownSlot == nil, let (move, bait) = decideThrow() {
            if let advice = throwAdvice {
                calls.append(Call(kind: .charge, t: t, intended: advice.move.map { "throw \($0)" } ?? "hold", move: advice.move))
                calls[calls.count - 1].explain(by: advice, reason: advice.reason)
            } else {
                calls.append(Call(kind: .charge, t: t, intended: bait ? "bait with \(move.name)" : "throw \(move.name)", move: move.name))
            }
            calls[calls.count - 1].net = throwNet?.intended
            calls[calls.count - 1].netP = throwNet?.probability
            chargeCall = (calls.count - 1, move.slot)
        } else if let call = chargeCall, !energy.moves.isEmpty, calls[call.index].move == nil,
                  let advice = throwAdvice, let move = advice.move {
            // It held at first, and would throw now.
            calls[call.index].move = move
            calls[call.index].botAt = t
            calls[call.index].botReason = advice.reason
        } else if let call = chargeCall, energy.moves.isEmpty {
            // The buttons went with no tap seen on a ready one: read what happened from what follows.
            let ready = energy.lastMoves.filter { readyAtHide.contains($0.slot) }
            hiddenCharge = (call.index, t, ready, switches.active, myAlive, energyAtHide)
            theirsFirst = false
            chargeCall = nil
        }
        readyAtHide = Set(energy.moves.map(\.slot).filter { energy.isReady($0) })
        if !energy.moves.isEmpty { energyAtHide = energy.energyIsLowerBound ? nil : energy.energy }
        // Shield: the offer is up.
        if shieldCall == nil, shields.awaitingDecision, shields.throwsAtUs.last.map({ $0.offerAt != nil }) ?? false,
           !calls.contains(where: { $0.kind == .shield && $0.t == shields.throwsAtUs.last?.offerAt }) {
            let offer = shields.throwsAtUs.last?.offerAt ?? t
            adviseShield()
            let advice = decideShield()
            calls.append(Call(kind: .shield, t: offer, intended: advice.shield ? "shield" : "not shield"))
            calls[calls.count - 1].explain(by: advice, reason: advice.reason)
            let net = netAdvisor?(.shield, situation(opponentEnergy: opponent.energyBeforeLastThrow(), at: nil), nil)
            calls[calls.count - 1].net = net?.intended
            calls[calls.count - 1].netP = net?.probability
            shieldCall = (calls.count - 1, shields.throwsAtUs.count - 1)
        }
        // Forced switch: the prompt is up.
        if switchCall == nil, let prompt = switches.prompt, !prompt.options.isEmpty,
           !calls.contains(where: { $0.kind == .forcedSwitch && t - $0.t < 15 }),
           let pick = decidePick(prompt) {
            calls.append(Call(kind: .forcedSwitch, t: t, intended: "pick \(pick.name)"))
            switchCall = calls.count - 1
            fainted = switches.activeName
            if let fainted, let net = netAdvisor?(.switch, situation(opponentEnergy: opponent.estimate(at: t)?.energy, at: t), fainted) {
                calls[calls.count - 1].net = net.intended
                calls[calls.count - 1].netP = net.probability
            }
            lastPromptOptions = prompt.options.map(\.name)
            if wantsSwitchAdvice {
                pickRequest = (calls.count - 1, situation(opponentEnergy: opponent.estimate(at: t)?.energy, at: t), fainted)
            }
        } else if let i = switchCall, switches.prompt == nil {
            // Gone with no tap on an option seen: whoever comes in next was the pick (or the game's, when
            // the countdown ran out).
            pickedAfter = (i, t, fainted, lastPromptOptions)
            switchCall = nil
        }

        if let advice = throwAdvice {
            intent = (advice.move.map { "Throw \($0)" } ?? "Hold") + " — \(advice.reason)"
        } else if thrownSlot == nil, let (move, bait) = decideThrow() {
            intent = bait ? "Bait with \(move.name)" : "Throw \(move.name)"
        } else if shields.awaitingDecision {
            let advice = decideShield()
            intent = (advice.shield ? "Shield" : "Don't shield") + " — \(advice.reason)"
        } else if let i = switchCall, calls[i].reason != nil {
            intent = "\(calls[i].intended.prefix(1).uppercased())\(calls[i].intended.dropFirst()) — \(calls[i].reason ?? "")"
        } else if let prompt = switches.prompt, let pick = decidePick(prompt) {
            intent = "Pick \(pick.name)"
        } else if let advice = currentSwitchAdvice(at: t), let target = advice.switchTo,
                  liveSwitchSlot(target, at: t) != nil {
            intent = "Switch to \(target) — \(advice.reason)"
        } else {
            intent = nil
        }
        let net: (String, Double)? = if throwAdvice != nil, let n = throwNet { (n.intended, n.probability) }
            else if shields.awaitingDecision, let i = shieldCall?.index, let n = calls[i].net { (n, calls[i].netP ?? 0) }
            else if let i = switchCall, let n = calls[i].net { (n, calls[i].netP ?? 0) }
            else if let n = switchNet?.call, n.intended != "stay" { (n.intended, n.probability) }
            else { nil }
        netIntent = net.map { "\($0.0.prefix(1).uppercased())\($0.0.dropFirst()) · \(Int(($0.1 * 100).rounded()))%" }
    }

    /// Whether a call's move is the one thrown (engine names vs button names: "Rock Wrecker" / "ROCKWRECKER").
    private static func same(_ intended: String?, _ thrown: String) -> Bool {
        intended.map { EnergyTracker.sameMove($0, thrown) } ?? false
    }

    private mutating func close(_ index: Int, human: String, at t: TimeInterval?, agrees: Bool?) {
        calls[index].human = human
        calls[index].humanAt = t
        calls[index].agrees = agrees
    }

    // MARK: - Report

    /// A charged move's banner: the hit to put in once it's known whether a shield took it.
    private mutating func noteHit(user: String, move: String, at t: TimeInterval) {
        guard let ours = switches.activeName else { return }
        if PokemonNameMatching.samePokemon(user, ours) { energy.noteThrow(named: move) }
        guard let catalog, let a = opponent.active else { return }
        // The banner shows again over the shield's animation, and OCR may split it ("Rayquaza used Drago" +
        // "Ascent!"): the same user within the window is the same move, whatever the name read. A fragment taken
        // for a new move forced the hit in before its BLOCKED! (live 2026-11-30 015911 130.4 s: shielded Ho-Oh
        // believed at 17%, bar 70%).
        if let last = lastHitBanner, t - last.t < Self.sameBannerWindow, PokemonNameMatching.samePokemon(last.user, user) { return }
        let them = opponent.pokemon[a], form = them.species?.name ?? them.name
        // Only a banner from one of the two out is a new move: a fragment of the user's name ("rior used Rock…",
        // "h used Brave Bird!") is the banner again (013837 174.5 s, 014222 135.3 s forced a shielded hit in).
        guard PokemonNameMatching.samePokemon(user, ours) || PokemonNameMatching.samePokemon(user, them.name) else { return }
        resolveHit(at: t, force: true)
        if PokemonNameMatching.samePokemon(user, ours), let share = catalog.chargedShare(attacker: ours, move: move, defender: form) {
            pendingHit = PendingHit(onTheirs: true, defender: them.name, move: move, share: share, at: t,
                                    levelBefore: hp.theirs.level, shieldsBefore: shields.opponentShields)
        } else if PokemonNameMatching.samePokemon(user, them.name), let share = catalog.chargedShare(attacker: form, move: move, defender: ours) {
            pendingHit = PendingHit(onTheirs: false, defender: ours, move: move, share: share, at: t,
                                    levelBefore: hp.mine.level, shieldsBefore: shields.myShields)
        } else {
            return
        }
        lastHitBanner = (user, move, t)
    }

    // MARK: - Public events (the learned net's memory of the opponent's play)

    /// An event timed since "GO"; none before the battle starts.
    private mutating func notePublic(_ event: (TimeInterval) -> BattlePublicEvent, at t: TimeInterval? = nil) {
        guard let start = battleStartedAt else { return }
        publicEvents.append(event(max(0, (t ?? lastUpdate) - start)))
    }

    private mutating func notePublicRunning(_ running: Bool, at t: TimeInterval) {
        if running, !publicRunning { notePublic({ .running(t: $0) }, at: t) }
        publicRunning = running
    }

    /// Their Pokémon on the field or their shield count changed. A shield of theirs used before our move's
    /// banner was read means our charged move started first.
    private mutating func notePublicField(at t: TimeInterval) {
        guard let a = opponent.active else { return }
        let name = opponent.pokemon[a].name, count = shields.opponentShields, hp = theirHP(name)
        let shieldsChanged = count != nil && count != publicShown.shields
        guard name != publicShown.opponent || shieldsChanged else { return }
        if name == publicShown.opponent, let count, let before = publicShown.shields, count < before,
           ourChargeNotedAt.map({ t - $0 > Self.sameBannerWindow }) ?? true {
            notePublic({ .visible(t: $0, opponent: name, hp: hp, shields: nil) }, at: t)
            notePublic({ .chargeStarted(t: $0, ours: true) }, at: t)
            ourChargeNotedAt = t
        }
        notePublic({ .visible(t: $0, opponent: name, hp: hp, shields: count) }, at: t)
        publicShown = (name, count ?? publicShown.shields)
    }

    /// "X used Y!": ours starts our charged move (once, with their HP before it); theirs names their move.
    private mutating func notePublicBanner(user: String, move: String, at t: TimeInterval) {
        if let last = lastPublicBanner, t - last.t < Self.sameBannerWindow,
           PokemonNameMatching.samePokemon(last.user, user), EnergyTracker.sameMove(last.move, move) { return }
        lastPublicBanner = (user, move, t)
        if let ours = switches.activeName, PokemonNameMatching.samePokemon(user, ours) {
            guard ourChargeNotedAt.map({ t - $0 > Self.sameBannerWindow }) ?? true, let a = opponent.active else { return }
            let name = opponent.pokemon[a].name, hp = theirHP(name)
            notePublic({ .visible(t: $0, opponent: name, hp: hp, shields: nil) }, at: t)
            notePublic({ .chargeStarted(t: $0, ours: true) }, at: t)
            ourChargeNotedAt = t
        } else if let a = opponent.active, PokemonNameMatching.samePokemon(user, opponent.pokemon[a].name) {
            notePublic({ .chargeResolved(t: $0, move: move) }, at: t)
        }
    }

    /// Puts the pending hit's damage in for the defender's bar once it's settled that no shield took it — unless
    /// the bar has been read since (and shows it), or the defender has gone.
    private mutating func resolveHit(at t: TimeInterval, force: Bool = false) {
        guard let hit = pendingHit else { return }
        let shieldsNow = hit.onTheirs ? shields.opponentShields : shields.myShields
        var shielded = hit.blocked || hit.shieldsBefore.flatMap { before in shieldsNow.map { $0 < before } } == true
        // Our own call on their move is known before its banner: the shield tapped, or not.
        if !hit.onTheirs, let last = shields.throwsAtUs.last, last.start <= hit.at, hit.at - last.start < 20, last.shieldTapAt != nil {
            shielded = true
        }
        // Our own shield answer for this throw, given by the driver (it doesn't go through `click`).
        if !hit.onTheirs, let index = shields.throwsAtUs.indices.last, let last = shields.throwsAtUs.last,
           last.start <= hit.at, hit.at - last.start < 20, botShieldAnswers[index]?.shield == true {
            shielded = true
        }
        guard shielded || force || t - hit.at >= Self.hitBlockWindow else { return }
        pendingHit = nil
        guard !shielded else { return }
        let bar = hit.onTheirs ? hp.theirs : hp.mine
        let out = hit.onTheirs ? opponent.active.map { opponent.pokemon[$0].name } : switches.activeName
        guard let out, PokemonNameMatching.samePokemon(out, hit.defender), let level = bar.level, let before = hit.levelBefore,
              level > before - hit.share / 2 else { return }
        let estimate = max(0, before - hit.share)
        hp.estimate(hit.onTheirs ? .theirs : .mine, level: estimate, at: t)
        hpEstimates.append((t, "\(hit.defender) hit by \(hit.move): \(Int((before * 100).rounded()))% → \(Int((estimate * 100).rounded()))%"))
    }

    func report() -> String {
        var text = "\nShadow calls (\(calls.count)):"
        for kind in [Call.Kind.charge, .shield, .forcedSwitch, .switch] {
            let these = calls.filter { $0.kind == kind }
            let agree = these.filter { $0.agrees == true }.count, differ = these.filter { $0.agrees == false }.count
            let delays = these.compactMap { call in call.agrees == true ? call.humanAt.map { $0 - call.t } : nil }.sorted()
            let median = delays.isEmpty ? "—" : String(format: "%.2fs", delays[delays.count / 2])
            text += "\n  \(kind.rawValue): \(agree) agree, \(differ) differ, \(these.count - agree - differ) unknown; human's median delay \(median)"
        }
        text += "\n" + calls.map { "  " + $0.line }.joined(separator: "\n") + "\n"
        text += netReport()
        if !hpEstimates.isEmpty {
            text += "\nHP from charged-move damage (\(hpEstimates.count)):\n"
                + hpEstimates.map { String(format: "  %7.2fs ", $0.t) + $0.text }.joined(separator: "\n") + "\n"
        }
        if !endgameLog.isEmpty {
            text += "\nEndgame (\(endgameLog.count) changes of win con):\n"
                + endgameLog.map { String(format: "  %7.2fs ", $0.t) + "\($0.call.text) [\($0.call.assumes)]"
                    + ($0.call.energyNote.map { " — \($0)" } ?? "") }.joined(separator: "\n") + "\n"
        }
        return text
    }

    /// `report()` as data, saved as shadow.json beside shadow.txt so a battle can be diagnosed offline.
    struct Trace: Codable, Sendable {
        struct Endgame: Codable, Sendable {
            var t: TimeInterval
            var text: String
            var assumes: String
            var winnable: Bool?
            var energyNote: String?
        }
        struct HPEstimate: Codable, Sendable {
            var t: TimeInterval
            var text: String
        }
        var schemaVersion = 1
        var calls: [Call]
        var endgame: [Endgame]
        var hpEstimates: [HPEstimate]
    }

    func trace() -> Trace {
        Trace(calls: calls,
              endgame: endgameLog.map { .init(t: $0.t, text: $0.call.text, assumes: $0.call.assumes,
                                              winnable: $0.call.winnable, energyNote: $0.call.energyNote) },
              hpEstimates: hpEstimates.map { .init(t: $0.t, text: $0.text) })
    }

    /// `trace()` as pretty-printed JSON (nil only if encoding fails).
    func traceJSON() -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try? encoder.encode(trace())
    }
}

nonisolated extension ShadowBattler {
    /// Shield and throw calls from `advisor` (the HUD's team). With a pool the host is asked for 3v3
    /// shield rollouts at each throw (`takeRolloutRequest`, `BattleAdvisor.shieldByRollout`, `refineShield`).
    mutating func use(_ advisor: BattleAdvisor) {
        shieldAdvisor = { advisor.shield($0) }
        throwAdvisor = { advisor.charge($0) }
        if advisor.publicNet != nil {
            netAdvisor = { kind, situation, fainted in advisor.netCall(kind, situation, fainted: fainted) }
        }
        // Known-team shield search takes precedence over learned advice, including nonlethal hits,
        // and needs no sampled meta pool. Unknown-team rollouts retain their existing scope.
        wantsShieldRollouts = true
        wantsSwitchAdvice = advisor.canRollOut
        wantsEndgameAdvice = true
        switches.teamNames = advisor.teamNames
        myFastMoves = advisor.teamFastMoves
        energy.fastMoves = advisor.teamFastMoveRates
    }
}

// MARK: - Learned net vs coach

nonisolated extension ShadowBattler {
    /// Whether two calls are the same action: the same verb, and for a throw / switch / pick the same move or Pokémon.
    /// A bait is a throw of that move.
    static func sameCall(_ a: String, _ b: String) -> Bool {
        func parts(_ call: String) -> (verb: String, object: String?) {
            let call = call.hasPrefix("bait with ") ? "throw " + call.dropFirst("bait with ".count) : call
            for verb in ["throw ", "switch to ", "pick "] where call.hasPrefix(verb) {
                return (verb, String(call.dropFirst(verb.count)))
            }
            return (call, nil)
        }
        let x = parts(a), y = parts(b)
        guard x.verb == y.verb else { return false }
        guard let p = x.object, let q = y.object else { return true }
        return x.verb == "throw " ? EnergyTracker.sameMove(p, q) : PokemonNameMatching.samePokemon(p, q)
    }

    /// The net's calls beside the coach's and the human's. One machine-readable line ("Net vs coach: …") for
    /// summing over sessions, then the differences.
    func netReport() -> String {
        guard netAdvisor != nil else { return "" }
        func tally(_ pairs: [(String, String)]) -> String { "\(pairs.filter { Self.sameCall($0.0, $0.1) }.count)/\(pairs.count)" }
        func netCalls(_ kind: Call.Kind) -> [Call] { calls.filter { $0.kind == kind && $0.net != nil } }
        let charge = netCalls(.charge), shield = netCalls(.shield), forced = netCalls(.forcedSwitch)
        let throwTicks = netTicks.filter { $0.kind == .charge }, switchTicks = netTicks.filter { $0.kind == .switch }
        // A first-ready call agrees on hold vs throw (and the move) at the moment the move turned ready.
        let chargeFirst = charge.map { ($0.intended, $0.net ?? "") }
        // Which move the coach ended up throwing, against the net's first throw call.
        let moves = charge.compactMap { c -> (String, String)? in
            guard let move = c.move, let net = c.net, net.hasPrefix("throw ") else { return nil }
            return ("throw \(move)", net)
        }
        // The human: shields and picks (charge timing is the coach's own scoring above).
        func human(_ call: Call) -> String? {
            guard let h = call.human else { return nil }
            if h == "shielded" { return "shield" }
            if h == "didn't shield" { return "not shield" }
            if h.hasPrefix("picked ") { return "pick " + h.dropFirst("picked ".count) }
            if h.hasPrefix("threw "), !h.contains("not read") { return "throw " + h.dropFirst("threw ".count) }
            return nil
        }
        let humanShield = shield.compactMap { c in human(c).map { ($0, c.net ?? "") } }
        let coachShieldVsHuman = shield.compactMap { c in human(c).map { ($0, c.intended) } }
        let humanForced = forced.compactMap { c in human(c).map { ($0, c.net ?? "") } }
        let coachForcedVsHuman = forced.compactMap { c in human(c).map { ($0, c.intended) } }
        let humanThrow = charge.compactMap { c in human(c).flatMap { h in c.net.map { (h, $0) } } }
        let netHoldsCoachThrows = throwTicks.filter { $0.net == "hold" && $0.coach != "hold" }.count
        let coachHoldsNetThrows = throwTicks.filter { $0.coach == "hold" && $0.net != "hold" }.count
        var text = "\nNet vs coach: charge \(tally(chargeFirst)) · throw ticks \(tally(throwTicks.map { ($0.coach, $0.net) }))"
            + " (net holds/coach throws \(netHoldsCoachThrows), coach holds/net throws \(coachHoldsNetThrows))"
            + " · moves \(tally(moves)) · shield \(tally(shield.map { ($0.intended, $0.net ?? "") }))"
            + " (net shields \(shield.filter { $0.net == "shield" }.count), coach \(shield.filter { $0.intended == "shield" }.count))"
            + " · forced \(tally(forced.map { ($0.intended, $0.net ?? "") }))"
            + " · switch answers \(tally(switchTicks.map { ($0.coach, $0.net) }))"
            + " (net switches \(switchTicks.filter { $0.net != "stay" }.count), coach \(switchTicks.filter { $0.coach != "stay" }.count))"
        text += "\nNet vs human: shield \(tally(humanShield)) (coach \(tally(coachShieldVsHuman)))"
            + " · forced \(tally(humanForced)) (coach \(tally(coachForcedVsHuman))) · thrown move \(tally(humanThrow))\n"
        let differ = calls.filter { c in c.net.map { !Self.sameCall(c.intended, $0) } ?? false }
        if !differ.isEmpty {
            text += "Net differs (\(differ.count)):\n" + differ.map { "  " + $0.line }.joined(separator: "\n") + "\n"
        }
        let switchDiffer = switchTicks.filter { !Self.sameCall($0.coach, $0.net) }
        if !switchDiffer.isEmpty {
            text += "Switch answers that differ (\(switchDiffer.count)):\n"
                + switchDiffer.map { String(format: "  %7.2fs ", $0.t) + "coach \($0.coach) · net \($0.net)" }.joined(separator: "\n") + "\n"
        }
        return text
    }
}
