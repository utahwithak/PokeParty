//
//  OpponentTracker.swift
//  PokeParty
//
//  The practice battler's opponent model (docs/HANDOFF_practice_battler.md,
//  "What's left" 1): which fast move each opponent Pokémon has and how much
//  energy it has banked. The screen shows neither; both come from timing.
//
//  Fast moves run while our charged-move buttons show and stop for a charged
//  move (theirs or ours). After one, both sides' fast moves start again as the
//  buttons come back. So a running stretch of D seconds gives an opponent with
//  a fast move of cooldown d between floor(D/d) moves and one more (the move in
//  flight when the stretch ends still lands). Measured on 54 opponent throws in
//  the recordings: the upper count never fell short of the move they threw
//  (with the most-used fast move or the best-fitting one), while the lower one
//  fell short at 18 of them. So the upper count is the estimate and the lower
//  one its floor. A hide of the buttons shorter than `shortHide` doesn't stop
//  the fast moves (a misread, or our switch).
//
//  Each candidate fast move (from the species' moves, weighted by usage) is
//  tracked on its own, and evidence moves weight between them:
//    - a throw: a candidate whose upper estimate is below the thrown move's
//      cost couldn't have thrown it (the move is named by the "… used <move>!"
//      banner; unnamed, the species' cheapest charged move is the least it
//      cost);
//    - our HP lost per hit: each drop on our bar while fast moves run is one
//      of their fast moves landing (two when the bar was hidden between them),
//      so the drop should be about the candidate's damage share (`hitShare`).
//
//    - effectiveness labels: a super-effective or resisted fast move puts
//      "SUPER EFFECTIVE!" / "NOT VERY EFFECTIVE" up with its hits, a neutral one
//      never does — each drop is checked against the labels read around it
//      (one our own fast move could have made says nothing).
//
//  Energy is kept per opponent Pokémon while it's benched. Foundation only;
//  times are seconds on any steady clock.
//

import BattleObservation
import BattleTracking
import BattleCore
import Foundation

nonisolated struct OpponentTracker: Sendable, Codable {
    /// A fast move an opponent species may have.
    struct FastMove: Codable, Equatable, Sendable {
        var name: String
        /// Seconds per move (cooldown).
        var duration: TimeInterval
        var energyGain: Int
        /// How likely it is before any evidence (usage share in the rankings; sums to 1 per species).
        var prior: Double
    }

    /// What the caller knows about a species, from the game master and rankings.
    struct Species: Codable, Equatable, Sendable {
        var name: String
        var fastMoves: [FastMove]
        /// Charged-move costs by `EnergyTracker.key(name)`.
        var chargedCosts: [String: Int]
    }

    /// One candidate fast move of one opponent Pokémon, and its energy.
    struct Candidate: Codable, Equatable, Sendable {
        var move: FastMove
        /// Energy banked before the current running stretch: whole moves only / with the move in flight.
        fileprivate var lowBase: Double = 0
        fileprivate var highBase: Double = 0
        var logWeight: Double
    }

    /// A charged move the opponent threw at us.
    struct Throw: Codable, Equatable, Sendable {
        var t: TimeInterval
        var pokemon: String
        /// The move, once a banner named it.
        var move: String?
        /// The cost taken off (the named move's, else the species' cheapest).
        var cost: Int?
        /// Each candidate's energy just before it (upper, lower), in candidate order.
        var highs: [Double]
        var lows: [Double]
        /// Evidence applied (named, or `nameWindow` passed).
        var settled = false
    }

    struct Pokemon: Codable, Equatable, Sendable {
        var name: String
        var species: Species?
        var candidates: [Candidate]
        /// Charged moves seen thrown (banner names), in order.
        var seenMoves: [String] = []
        /// What told its form apart (CP, type icons); seen moves are added when resolving.
        var clues = OpponentCatalog.FormClues()
        /// Sprite votes among the forms sharing its name (`FormPrintGallery.vote`).
        var votes = FormVotes()
        /// The species' name with its form ("Kyurem (White)"), else the name as read.
        var speciesName: String { species?.name ?? name }

        /// Candidates by probability, highest first.
        var ranked: [(move: FastMove, probability: Double)] {
            let top = candidates.map(\.logWeight).max() ?? 0
            let weights = candidates.map { exp($0.logWeight - top) }
            let total = weights.reduce(0, +)
            return zip(candidates, weights).map { ($0.move, total > 0 ? $1 / total : 0) }.sorted { $0.probability > $1.probability }
        }
    }

    /// The estimate for one opponent Pokémon.
    struct Estimate: Equatable, Sendable {
        var name: String
        var fastMove: String?
        var probability: Double
        /// Expected energy (probability-weighted upper count) and the range over likely candidates.
        var energy: Double
        var energyRange: ClosedRange<Double>

        /// One line for the HUD: "Empoleon: Metal Sound 59% · energy ~35 (25–40)".
        var line: String {
            let move = fastMove.map { "\($0) \(Int((probability * 100).rounded()))%" } ?? "fast move unknown"
            return "\(name): \(move) · energy ~\(Int(energy.rounded())) (\(Int(energyRange.lowerBound))–\(Int(energyRange.upperBound)))"
        }
    }

    /// Coupled fast-move and energy hypotheses, derived solely from public
    /// observations. Keep these paired when sampling a possible opponent.
    struct Hypothesis: Codable, Equatable, Sendable {
        let fastMove: String
        let probability: Double
        let lowEnergy: Double
        let highEnergy: Double
    }

    /// A hide of the buttons shorter than this doesn't stop the fast moves.
    static let shortHide: TimeInterval = 1.5
    /// How long after a throw a banner naming the move still counts for it.
    static let nameWindow: TimeInterval = 10
    /// Weight kept by a candidate that couldn't have afforded a throw (not 0: perception slips).
    static let impossibleThrow = log(0.05)
    /// Drops in the first second after the fast moves resume may be a charged move's damage read late.
    static let resumeSettle: TimeInterval = 1.0
    /// A drop's spread around the expected share: a pixel or two of the bar, plus IVs / buffs / shadow.
    static let shareSpread = (absolute: 0.008, relative: 0.15)
    /// Drops smaller than this are a pixel of jitter on the bar (0.008–0.009 is common), not a hit;
    /// counted, they'd favour the weakest fast moves.
    static let minDrop = 0.012
    /// Each drop counts this much: drops aren't independent (IVs, a shadow, buffs shift them all alike).
    static let dropWeight = 0.5
    /// Share of drops that are noise (a bar misread, a charged move's tail).
    static let outlierRate = 0.1
    /// Candidates below this probability don't widen the energy range.
    static let rangeCutoff = 0.1
    static let maxEnergy = 100.0

    /// Looks up a species by the name read off the screen.
    var catalog: @Sendable (String, OpponentCatalog.FormClues) -> Species? = { _, _ in nil }
    /// Share of our current Pokémon's HP bar one hit of `fastMove` by `opponent` takes; nil when unknown.
    var hitShare: @Sendable (_ opponent: String, _ fastMove: String) -> Double? = { _, _ in nil }
    /// Type effectiveness of `opponent`'s `fastMove` on our current Pokémon; nil when unknown.
    var hitEffect: @Sendable (_ opponent: String, _ fastMove: String) -> Double? = { _, _ in nil }
    /// Type effectiveness of our current Pokémon's fast move on `opponent`; nil when unknown.
    var ourEffect: @Sendable (_ opponent: String) -> Double? = { _ in nil }

    /// An effectiveness label: true = super effective, false = not very effective; nil = no label.
    typealias Label = Bool?
    /// Labels read (each once, when it appears), for the drops around them.
    private var labels: [TimedLabel] = []
    /// Drops waiting for the labels around them: when, whose, the label each candidate's hit would show, and
    /// the label ours would (a label that could be ours says nothing).
    private var pendingLabelChecks: [PendingLabelCheck] = []
    /// A label shows this long around the drop it belongs to (it pops up as the bar moves; reads lag both).
    static let labelWindow = (before: 0.5, after: 0.8)
    /// Of hits that put up a label, the share whose label was read (Vision misses some of the floating text).
    static let labelRecall = 0.6
    /// Each drop's label check counts this much (like `dropWeight`: not independent).
    static let labelWeight = 0.5
    /// Per drop, the label read for it vs expected by each candidate (reports: expected / seen).
    private(set) var labelChecks: [LabelCheck] = []

    /// Fast moves known for certain (picked by hand in the HUD), by `OpponentCatalog.key` of the species
    /// name as the screen shows it: that candidate takes all the weight, so its energy count is the estimate.
    var knownFastMoves: [String: String] = [:] {
        didSet { for i in pokemon.indices { applyKnown(i) } }
    }

    /// Revealed opponent Pokémon, in order.
    private(set) var pokemon: [Pokemon] = []
    private(set) var active: Int?
    private(set) var throwsAtUs: [Throw] = []
    /// Our HP-bar drops used as evidence: whose, how much, and each candidate's expected share (for reports).
    private(set) var dropsUsed: [Drop] = []
    /// For measuring the fast-move phase: each drop's time since the fast moves resumed, with the believed
    /// fast move's duration then (reports only).
    private(set) var dropPhases: [DropPhase] = []
    /// Our Pokémon's name, for the drop log.
    var mine: String?
    private(set) var notes: [String] = []

    /// When the current running stretch began (nil: fast moves stopped).
    private var runningSince: TimeInterval?
    /// The buttons hid at this time; nil while they show. A stretch only ends once the hide outlasts `shortHide`.
    private var hiddenAt: TimeInterval?
    /// When the fast moves last resumed (after a real stop).
    private var resumedAt: TimeInterval = -100
    /// Drops on our bar in the current stretch (for the phase lock).
    private var stretchDrops: [TimeInterval] = []

    // Closures are environment dependencies, not observation memory. Restoring
    // into an existing tracker keeps its catalog and damage/effect callbacks.
    private enum CodingKeys: String, CodingKey {
        case labels, pendingLabelChecks, labelChecks, knownFastMoves
        case pokemon, active, throwsAtUs, dropsUsed, dropPhases, mine, notes
        case runningSince, hiddenAt, resumedAt, stretchDrops, pickedForms
    }

    struct Snapshot: Codable, Equatable, Sendable {
        fileprivate let version: Int
        fileprivate let state: OpponentTracker

        /// Equality covers observation memory; environment callbacks are not
        /// serialized and are deliberately excluded.
        static func == (lhs: Self, rhs: Self) -> Bool {
            let a = lhs.state, b = rhs.state
            return lhs.version == rhs.version && a.labels == b.labels &&
                a.pendingLabelChecks == b.pendingLabelChecks && a.labelChecks == b.labelChecks &&
                a.knownFastMoves == b.knownFastMoves && a.pokemon == b.pokemon && a.active == b.active &&
                a.throwsAtUs == b.throwsAtUs && a.dropsUsed == b.dropsUsed && a.dropPhases == b.dropPhases &&
                a.mine == b.mine && a.notes == b.notes && a.runningSince == b.runningSince &&
                a.hiddenAt == b.hiddenAt && a.resumedAt == b.resumedAt && a.stretchDrops == b.stretchDrops &&
                a.pickedForms == b.pickedForms
        }
    }

    enum SnapshotError: Error {
        case unsupportedVersion
    }

    /// Times retain the original steady-clock origin. Rollouts must continue
    /// that clock rather than restarting elapsed time at zero. Do not bank the
    /// active stretch here: doing so counts the move in flight a second time.
    func snapshot() -> Snapshot { Snapshot(version: 1, state: self) }

    mutating func restore(_ snapshot: Snapshot) throws {
        guard snapshot.version == 1 else { throw SnapshotError.unsupportedVersion }
        let catalog = self.catalog
        let hitShare = self.hitShare
        let hitEffect = self.hitEffect
        let ourEffect = self.ourEffect
        self = snapshot.state
        self.catalog = catalog
        self.hitShare = hitShare
        self.hitEffect = hitEffect
        self.ourEffect = ourEffect
    }

    struct TimedLabel: Codable, Equatable, Sendable {
        let t: TimeInterval
        let superEffective: Bool
    }

    private struct PendingLabelCheck: Codable, Equatable, Sendable {
        let t: TimeInterval
        let pokemon: Int
        // Nested optionals distinguish unknown effectiveness from a known
        // neutral hit. Encode that distinction explicitly; Codable's optional
        // decoding otherwise collapses both states to nil.
        private let expectedCodes: [Int]
        private let oursCode: Int
        var expected: [Label?] { expectedCodes.map(Self.label) }
        var ours: Label? { Self.label(oursCode) }

        init(t: TimeInterval, pokemon: Int, expected: [Label?], ours: Label?) {
            self.t = t
            self.pokemon = pokemon
            expectedCodes = expected.map(Self.code)
            oursCode = Self.code(ours)
        }

        private static func code(_ label: Label?) -> Int {
            guard let label else { return -1 }
            guard let label else { return 0 }
            return label ? 2 : 1
        }

        private static func label(_ code: Int) -> Label? {
            code == -1 ? nil : .some(code == 0 ? nil : code == 2)
        }
    }

    struct LabelCheck: Codable, Equatable, Sendable {
        let t: TimeInterval
        let pokemon: String
        let expected: [String]
        let seen: String
    }

    struct Drop: Codable, Equatable, Sendable {
        let t: TimeInterval
        let pokemon: String
        let mine: String?
        let amount: Double
        let shares: [Double?]
    }

    struct DropPhase: Codable, Equatable, Sendable {
        let sinceResume: TimeInterval
        let duration: TimeInterval
        let pokemon: String
    }

    init(catalog: @escaping @Sendable (String, OpponentCatalog.FormClues) -> Species? = { _, _ in nil }) {
        self.catalog = catalog
    }

    // MARK: - Input

    /// A new battle: nobody has any energy. `keepingLead` is for a reset on "GO": the lead's name is often read
    /// just before it. A start inferred later (the "GO" frame was missed) has last battle's active, so nothing stays.
    mutating func reset(keepingLead: Bool = true) {
        // The lead's name is often read before "GO"; it stays, with nothing banked.
        let lead = keepingLead ? active.map { pokemon[$0] } : nil
        // A form picked by hand was for last battle's opponent (the lead's may have been picked already).
        pickedForms = pickedForms.filter { key, _ in lead.map { OpponentCatalog.key($0.name) == key } ?? false }
        pokemon = []
        active = nil
        throwsAtUs = []
        dropsUsed = []
        dropPhases = []
        labels = []
        pendingLabelChecks = []
        labelChecks = []
        runningSince = nil
        hiddenAt = nil
        if let lead {
            pokemon = [Pokemon(name: lead.name, species: lead.species,
                               candidates: lead.species?.fastMoves.map { Candidate(move: $0, logWeight: log(max($0.prior, 0.01))) } ?? [],
                               clues: lead.clues)]
            active = 0
        }
    }

    /// The opponent Pokémon on the field, by the name read off the screen.
    mutating func opponentIn(_ name: String, clues: OpponentCatalog.FormClues = OpponentCatalog.FormClues(),
                             at t: TimeInterval) {
        guard !name.isEmpty else { return }
        // The CP can come a frame after the name: look again at the form once it shows.
        if let a = active, PokemonNameMatching.matches(pokemon[a].name, name) {
            if pokemon[a].clues.cp == nil, clues.cp != nil {
                pokemon[a].clues.cp = clues.cp
                if !clues.icons.isEmpty { pokemon[a].clues.icons = clues.icons }
                resolveForm(a)
            }
            return
        }
        let running = runningSince != nil
        if running { endStretch(at: hiddenAt ?? t) }
        if let i = pokemon.firstIndex(where: { PokemonNameMatching.matches($0.name, name) }) {
            active = i
        } else {
            var clues = clues
            clues.picked = pickedForms[OpponentCatalog.key(name)]
            let species = catalog(name, clues)
            let moves = species?.fastMoves ?? []
            pokemon.append(Pokemon(name: name, species: species,
                                   candidates: moves.map { Candidate(move: $0, logWeight: log(max($0.prior, 0.01))) },
                                   clues: clues))
            active = pokemon.count - 1
            applyKnown(pokemon.count - 1)
            if species == nil { note("\(name): species not found") }
        }
        // A stretch in progress carries on for the new one (a pending hide resumes it later).
        if running, hiddenAt == nil { runningSince = t }
        stretchDrops = []
    }

    /// Whether the fast moves are running (our charged-move buttons show).
    mutating func setRunning(_ running: Bool, at t: TimeInterval) {
        if running {
            if let hidden = hiddenAt {
                hiddenAt = nil
                if runningSince == nil {
                    start(at: t)
                } else if t - hidden >= Self.shortHide {
                    endStretch(at: hidden)
                    start(at: t)
                }
                // Else a short hide: the stretch never stopped.
            } else if runningSince == nil {
                start(at: t)
            }
        } else if hiddenAt == nil {
            hiddenAt = t
        }
    }

    /// The opponent threw a charged move at us (the shield prompt or its banner came up).
    mutating func opponentThrew(at t: TimeInterval) {
        guard let a = active else { return }
        // The buttons hid for it: the stretch ended there, and starts again when they're back.
        if runningSince != nil { endStretch(at: hiddenAt ?? t) }
        if hiddenAt == nil { hiddenAt = t }
        let p = pokemon[a]
        let cheapest = p.species?.chargedCosts.values.min()
        throwsAtUs.append(Throw(t: t, pokemon: p.name, cost: cheapest,
                                highs: p.candidates.map(\.highBase), lows: p.candidates.map(\.lowBase)))
        if let cheapest { spend(Double(cheapest), pokemon: a) }
    }

    /// A "<name> used <move>!" banner. Names the latest throw by that opponent, if it's recent.
    mutating func moveBanner(user: String, move: String, at t: TimeInterval) {
        guard let i = throwsAtUs.lastIndex(where: { !$0.settled && PokemonNameMatching.matches($0.pokemon, user) }),
              t - throwsAtUs[i].t <= Self.nameWindow,
              let p = pokemon.firstIndex(where: { PokemonNameMatching.matches($0.name, user) }) else { return }
        // A move this form doesn't know: another form sharing the name may ("Kyurem used Fusion Flare").
        if EnergyTracker.match(move, in: pokemon[p].species?.chargedCosts ?? [:]) == nil { resolveForm(p, seen: move) }
        let costs = pokemon[p].species?.chargedCosts ?? [:]
        let match = EnergyTracker.match(move, in: costs)
        throwsAtUs[i].move = match.map { _ in move } ?? move
        if let match {
            // The provisional cost was the cheapest; the rest of this one comes off now.
            let extra = match.cost - (throwsAtUs[i].cost ?? 0)
            throwsAtUs[i].cost = match.cost
            if extra > 0 { spend(Double(extra), pokemon: p) }
            if !pokemon[p].seenMoves.contains(where: { EnergyTracker.sameMove($0, move) }) { pokemon[p].seenMoves.append(move) }
        }
        settle(i)
    }

    /// Our HP bar dropped by `amount` (share of the bar) at `t`: an opponent fast move landed, if they're running.
    mutating func ourDrop(_ amount: Double, at t: TimeInterval) {
        guard let a = active, runningSince != nil, hiddenAt == nil, t - resumedAt >= Self.resumeSettle,
              amount >= Self.minDrop else { return }
        let name = pokemon[a].name, form = pokemon[a].speciesName
        let shares = pokemon[a].candidates.map { hitShare(form, $0.move.name) }
        dropsUsed.append(Drop(t: t, pokemon: name, mine: mine, amount: amount, shares: shares))
        stretchDrops.append(t)
        if let since = runningSince, let move = pokemon[a].ranked.first?.move {
            dropPhases.append(DropPhase(sinceResume: t - since, duration: move.duration, pokemon: name))
        }
        for (c, share) in shares.enumerated() {
            guard let share, share > 0 else { continue }
            pokemon[a].candidates[c].logWeight += Self.dropWeight * Self.dropLikelihood(amount, share: share)
        }
        let expected = pokemon[a].candidates.map { c in hitEffect(form, c.move.name).map(Self.label(for:)) }
        // Only worth checking when the candidates disagree on the label.
        if Set(expected.compactMap { $0.map { $0.map { $0 ? 1 : 0 } ?? 2 } }).count > 1 {
            pendingLabelChecks.append(PendingLabelCheck(t: t, pokemon: a, expected: expected,
                ours: ourEffect(form).map(Self.label(for:)) ?? nil))
        }
    }

    /// An effectiveness label read on the screen at `t` (a new one, not the same label on the next frame).
    mutating func effectivenessLabel(superEffective: Bool, at t: TimeInterval) {
        labels.append(TimedLabel(t: t, superEffective: superEffective))
    }

    private static func label(for multiplier: Double) -> Label {
        multiplier > 1.01 ? true : (multiplier < 0.99 ? false : nil)
    }

    /// Weighs the drops whose label window has passed by the labels read around them.
    private mutating func checkLabels(at t: TimeInterval) {
        while let check = pendingLabelChecks.first, t - check.t > Self.labelWindow.after {
            pendingLabelChecks.removeFirst()
            guard pokemon.indices.contains(check.pokemon) else { continue }
            let near = labels.filter { $0.t >= check.t - Self.labelWindow.before && $0.t <= check.t + Self.labelWindow.after }
            // Both kinds read (theirs and ours at once): the one ours couldn't make is theirs.
            let seen: Label = (near.first { $0.superEffective != check.ours } ?? near.first)?.superEffective
            func text(_ l: Label?) -> String { l.map { $0.map { $0 ? "SE" : "NVE" } ?? "—" } ?? "?" }
            labelChecks.append(LabelCheck(t: check.t, pokemon: pokemon[check.pokemon].name,
                expected: check.expected.map(text), seen: text(seen)))
            // A label ours could have made, with no other read: it may be ours — no evidence either way.
            if let seen, seen == check.ours { continue }
            for (c, expected) in check.expected.enumerated() where c < pokemon[check.pokemon].candidates.count {
                guard let expected else { continue }
                let p: Double
                if let seen {
                    // A label for this hit: right if it's the candidate's; else a misread (rare).
                    p = expected == seen ? Self.labelRecall : (expected == nil ? 0.05 : 0.02)
                } else {
                    // None read: a neutral hit shows none; an effective one's label was missed.
                    p = expected == nil ? 1 : 1 - Self.labelRecall
                }
                pokemon[check.pokemon].candidates[c].logWeight += Self.labelWeight * log(p)
            }
        }
        labels.removeAll { t - $0.t > 5 }
    }

    /// Settles throws whose naming window has passed (call regularly).
    mutating func tick(at t: TimeInterval) {
        checkLabels(at: t)
        for i in throwsAtUs.indices where !throwsAtUs[i].settled && t - throwsAtUs[i].t > Self.nameWindow { settle(i) }
    }

    mutating func takeNotes() -> [String] {
        defer { notes = [] }
        return notes
    }

    // MARK: - Reading

    /// The opponent on the field's estimate.
    func estimate(at t: TimeInterval) -> Estimate? {
        active.map { estimate(for: $0, at: t) }
    }

    /// Every revealed opponent's estimate, in revealed order.
    func estimates(at t: TimeInterval) -> [Estimate] {
        pokemon.indices.map { estimate(for: $0, at: t) }
    }

    /// Includes benched opponents without adding energy while they are absent.
    func hypotheses(for index: Int, at t: TimeInterval) -> [Hypothesis] {
        let p = pokemon[index]
        let top = p.candidates.map(\.logWeight).max() ?? 0
        let weights = p.candidates.map { exp($0.logWeight - top) }
        let total = weights.reduce(0, +)
        return zip(p.candidates, weights).map { candidate, weight in
            let bounds = index == active ? energy(candidate, at: t) : (high: candidate.highBase, low: candidate.lowBase)
            return Hypothesis(fastMove: candidate.move.name, probability: total > 0 ? weight / total : 0,
                lowEnergy: bounds.low, highEnergy: bounds.high)
        }
    }

    func estimate(for index: Int, at t: TimeInterval) -> Estimate {
        let p = pokemon[index]
        let ranked = p.ranked
        let probability = Dictionary(ranked.map { ($0.move.name, $0.probability) }, uniquingKeysWith: { a, _ in a })
        let isActive = index == active
        var expected = 0.0, low = Self.maxEnergy, high = 0.0
        for c in p.candidates {
            let e = isActive ? energy(c, at: t) : (high: c.highBase, low: c.lowBase)
            let w = probability[c.move.name] ?? 0
            expected += w * e.high
            if w >= Self.rangeCutoff || c.move.name == ranked.first?.move.name {
                low = min(low, e.low)
                high = max(high, e.high)
            }
        }
        return Estimate(name: p.name, fastMove: ranked.first?.move.name, probability: ranked.first?.probability ?? 0,
                        energy: expected, energyRange: p.candidates.isEmpty ? 0...0 : min(low, high)...high)
    }

    /// The most energy the opponent could have had just before their latest throw (the upper count of
    /// every candidate fast move that's still likely), for working out which move it can be.
    func energyBeforeLastThrow() -> Double? {
        guard let item = throwsAtUs.last,
              let p = pokemon.first(where: { PokemonNameMatching.matches($0.name, item.pokemon) }), !p.candidates.isEmpty else { return nil }
        let probability = Dictionary(p.ranked.map { ($0.move.name, $0.probability) }, uniquingKeysWith: { a, _ in a })
        let best = p.ranked.first?.move.name
        return zip(p.candidates, item.highs)
            .filter { c, _ in (probability[c.move.name] ?? 0) >= Self.rangeCutoff || c.move.name == best }
            .map(\.1).max()
    }

    /// Seconds until the opponent's next fast move lands, when the phase is locked: the last two drops on our
    /// bar in this stretch were a whole number of the believed move apart (±`phaseTolerance`), so the last one
    /// marks the beat. Nil otherwise — measured, consecutive drops fit the grid only ~46% of the time (chance
    /// ~27%), so the phase is only trusted when the bar has just confirmed it.
    func fastMoveRemaining(at t: TimeInterval) -> TimeInterval? {
        guard let a = active, runningSince != nil, hiddenAt == nil, stretchDrops.count >= 2,
              let move = pokemon[a].ranked.first?.move, move.duration >= 1 else { return nil }
        let last = stretchDrops[stretchDrops.count - 1], gap = last - stretchDrops[stretchDrops.count - 2]
        let k = (gap / move.duration).rounded()
        guard k >= 1, abs(gap - k * move.duration) <= Self.phaseTolerance else { return nil }
        return move.duration - max(0, t - last).truncatingRemainder(dividingBy: move.duration)
    }

    /// How close a gap between drops must be to a whole number of moves for the phase to count as locked.
    static let phaseTolerance: TimeInterval = 0.15

    // MARK: - Internals

    /// Forms picked by hand, by screen-name key: applied to that opponent now or when it shows.
    private var pickedForms: [String: String] = [:]

    /// A form picked by hand (species id) for the opponent shown as `screenName`.
    mutating func formPicked(_ speciesId: String, screenName: String) {
        let key = OpponentCatalog.key(screenName)
        pickedForms[key] = speciesId
        for i in pokemon.indices where OpponentCatalog.key(pokemon[i].name) == key {
            pokemon[i].clues.picked = speciesId
            resolveForm(i)
        }
    }

    /// A sprite vote for the opponent at `index` (a species id). When the votes settle on a form, or change
    /// their mind, the form is looked up again with it.
    mutating func spriteVote(_ form: String, for index: Int) {
        guard pokemon.indices.contains(index) else { return }
        let before = pokemon[index].votes.decided
        pokemon[index].votes.add(form)
        let after = pokemon[index].votes.decided
        guard after != before else { return }
        pokemon[index].clues.sprite = after
        resolveForm(index)
    }

    /// Looks the species up again with what's now known (a CP, a move `seen`); a different form replaces the
    /// old one, carrying over the evidence for the fast moves both know.
    private mutating func resolveForm(_ i: Int, seen: String? = nil) {
        var clues = pokemon[i].clues
        clues.seenMoves = pokemon[i].seenMoves + (seen.map { [$0] } ?? [])
        guard let species = catalog(pokemon[i].name, clues), species.name != pokemon[i].species?.name,
              seen.map({ EnergyTracker.match($0, in: species.chargedCosts) != nil }) ?? true else { return }
        note("\(pokemon[i].name): taken for \(species.name)")
        let old = pokemon[i].candidates
        pokemon[i].species = species
        pokemon[i].candidates = species.fastMoves.map { move in
            old.first { $0.move.name == move.name }.map { Candidate(move: move, lowBase: $0.lowBase, highBase: $0.highBase,
                                                                     logWeight: $0.logWeight) }
                ?? Candidate(move: move, logWeight: log(max(move.prior, 0.01)))
        }
        // Its throws keep energies per candidate in candidate order: carry them to the new order by move. A move the
        // old form didn't have could have afforded anything (no evidence against it).
        let order = pokemon[i].candidates.map { c in old.firstIndex { $0.move.name == c.move.name } }
        for t in throwsAtUs.indices where PokemonNameMatching.matches(throwsAtUs[t].pokemon, pokemon[i].name) {
            let highs = throwsAtUs[t].highs, lows = throwsAtUs[t].lows
            throwsAtUs[t].highs = order.map { $0.flatMap { highs.indices.contains($0) ? highs[$0] : nil } ?? Self.maxEnergy }
            throwsAtUs[t].lows = order.map { $0.flatMap { lows.indices.contains($0) ? lows[$0] : nil } ?? 0 }
        }
        applyKnown(i)
    }

    private mutating func applyKnown(_ i: Int) {
        let key = OpponentCatalog.key(pokemon[i].name)
        guard let move = knownFastMoves.first(where: { PokemonNameMatching.matches($0.key, key) })?.value,
              pokemon[i].candidates.contains(where: { EnergyTracker.sameMove($0.move.name, move) }) else { return }
        for c in pokemon[i].candidates.indices {
            pokemon[i].candidates[c].logWeight = EnergyTracker.sameMove(pokemon[i].candidates[c].move.name, move) ? 0 : -100
        }
    }

    /// A candidate's energy now: banked plus the moves of the running stretch (upper counts the one in flight).
    private func energy(_ c: Candidate, at t: TimeInterval) -> (high: Double, low: Double) {
        guard let since = runningSince, c.move.duration > 0 else { return (c.highBase, c.lowBase) }
        let end = hiddenAt ?? t
        let moves = ((max(0, end - since)) / c.move.duration).rounded(.down)
        let gain = Double(c.move.energyGain)
        return (min(Self.maxEnergy, c.highBase + (moves + 1) * gain), min(Self.maxEnergy, c.lowBase + moves * gain))
    }

    private mutating func start(at t: TimeInterval) {
        runningSince = t
        resumedAt = t
        stretchDrops = []
    }

    /// Ends the running stretch at `t`, banking its moves (and the one in flight, for the upper count)
    /// into the active Pokémon's candidates.
    private mutating func endStretch(at t: TimeInterval) {
        defer { runningSince = nil }
        guard let a = active, let since = runningSince else { return }
        for c in pokemon[a].candidates.indices {
            let move = pokemon[a].candidates[c].move
            guard move.duration > 0 else { continue }
            let moves = (max(0, t - since) / move.duration).rounded(.down), gain = Double(move.energyGain)
            pokemon[a].candidates[c].highBase = min(Self.maxEnergy, pokemon[a].candidates[c].highBase + (moves + 1) * gain)
            pokemon[a].candidates[c].lowBase = min(Self.maxEnergy, pokemon[a].candidates[c].lowBase + moves * gain)
        }
    }

    private mutating func spend(_ cost: Double, pokemon a: Int) {
        for c in pokemon[a].candidates.indices {
            // Below the cost means the model fell short; they had at least that, so nothing is left.
            pokemon[a].candidates[c].highBase = max(0, pokemon[a].candidates[c].highBase - cost)
            pokemon[a].candidates[c].lowBase = max(0, pokemon[a].candidates[c].lowBase - cost)
        }
    }

    /// A candidate that couldn't have afforded the throw loses weight.
    private mutating func settle(_ i: Int) {
        throwsAtUs[i].settled = true
        guard let cost = throwsAtUs[i].cost,
              let p = pokemon.firstIndex(where: { PokemonNameMatching.matches($0.name, throwsAtUs[i].pokemon) }) else { return }
        for (c, high) in throwsAtUs[i].highs.enumerated() where c < pokemon[p].candidates.count && high < Double(cost) {
            pokemon[p].candidates[c].logWeight += Self.impossibleThrow
        }
    }

    /// Log-likelihood of a drop of `amount` for a hit of `share`: one hit, or two merged (the bar was
    /// hidden for one), with some drops being noise.
    static func dropLikelihood(_ amount: Double, share: Double) -> Double {
        func normal(_ x: Double, _ mean: Double) -> Double {
            let sd = shareSpread.absolute + shareSpread.relative * mean
            return exp(-0.5 * pow((x - mean) / sd, 2)) / (sd * 2.5066)
        }
        // Noise: uniform over a quarter of the bar.
        let p = (1 - outlierRate) * (0.8 * normal(amount, share) + 0.2 * normal(amount, 2 * share)) + outlierRate * 4
        return log(p)
    }

    private mutating func note(_ text: String) { notes.append(text) }
}
