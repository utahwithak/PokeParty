import BattleCore
import Foundation

/// Cumulative, public behavior only. This state never stores an opponent's
/// simulator policy label, hidden energy, backline, IVs or unrevealed moves.
struct PublicOpponentStyleState: Codable, Equatable {
    var clock = 0
    var lastEventClock: Int?
    var running = false
    var runningMilliseconds = 0
    var lastOpponentChargeRunning = 0
    var opponentCharges = 0
    var ownCharges = 0
    var resolvedOpponentCharges = 0
    var opponentCost = 0
    var opponentPower = 0
    var expensiveCharges = 0
    var chargeRunningMilliseconds = 0
    var shields: Int?
    var shieldsSpent = 0
    var shieldHP = 0.0
    var shieldHPReadings = 0
    var earlyShields = 0
    var lateShields = 0
    var opponentSpecies: String?
    var opponentHP: Double?
    var hpBeforeOurCharge: Double?
    var fieldChanges = 0
    var relativePower = 0.0
    var relativeCost = 0.0
    var comparedCharges = 0

    static let featureNames = [
        "opponent_charges", "own_charges", "mean_revealed_charge_cost", "mean_revealed_charge_power",
        "expensive_charge_fraction", "mean_running_time_between_opponent_charges", "opponent_shields_spent",
        "shield_fraction_of_own_charges", "mean_visible_hp_before_shield", "early_shields", "late_shields",
        "visible_field_changes", "running_time", "resolved_opponent_charges",
        "mean_charge_power_rank_in_public_prior", "mean_charge_cost_rank_in_public_prior", "comparable_charge_fraction"
    ]

    var evidence: Int { opponentCharges + ownCharges + shieldsSpent + fieldChanges }

    var features: [Double] {
        [Double(opponentCharges) / 20, Double(ownCharges) / 20,
         Double(opponentCost) / Double(max(1, resolvedOpponentCharges)) / 100,
         Double(opponentPower) / Double(max(1, resolvedOpponentCharges)) / 200,
         Double(expensiveCharges) / Double(max(1, resolvedOpponentCharges)),
         Double(chargeRunningMilliseconds) / Double(max(1, opponentCharges)) / 20_000,
         Double(shieldsSpent) / 2, Double(shieldsSpent) / Double(max(1, ownCharges)),
         shieldHP / Double(max(1, shieldHPReadings)), Double(earlyShields) / 2, Double(lateShields) / 2,
         Double(fieldChanges) / 5, Double(runningMilliseconds) / 120_000, Double(resolvedOpponentCharges) / 20,
         relativePower / Double(max(1, comparedCharges)), relativeCost / Double(max(1, comparedCharges)),
         Double(comparedCharges) / Double(max(1, resolvedOpponentCharges))]
    }

    mutating func advance(to time: Int) {
        if running, let lastEventClock { runningMilliseconds += max(0, time - lastEventClock) }
        lastEventClock = time
        clock = time
    }

    mutating func visible(species: String, hp: Double?, shields newShields: Int?, at time: Int) {
        advance(to: time)
        if let opponentSpecies, opponentSpecies != species { fieldChanges += 1 }
        if opponentSpecies != species { opponentHP = nil }
        opponentSpecies = species
        if let hp { opponentHP = min(1, max(0, hp)) }
        if let newShields {
            if let shields, newShields < shields {
                let spent = shields - newShields
                shieldsSpent += spent
                if let hpBeforeOurCharge {
                    shieldHP += hpBeforeOurCharge * Double(spent)
                    shieldHPReadings += spent
                    if hpBeforeOurCharge >= 0.75 { earlyShields += spent }
                    if hpBeforeOurCharge <= 0.45 { lateShields += spent }
                }
            }
            shields = newShields
        }
    }
}

final class PublicOpponentStyleObserver {
    private let side: Int
    private let publicMoves: [String: [Move]]
    private(set) var state: PublicOpponentStyleState

    init(side: Int, state: PublicOpponentStyleState? = nil, publicMoves: [String: [Move]]) {
        self.side = side
        self.publicMoves = publicMoves
        self.state = state ?? PublicOpponentStyleState()
    }

    func visible(species: String, hp: Double?, shields: Int?, clock: Int) {
        state.visible(species: species, hp: hp, shields: shields, at: clock)
    }

    func observe(_ event: PublicBattleObservation) {
        switch event {
        case .field(let clock, let species):
            state.visible(species: species[1 - side], hp: nil, shields: nil, at: clock)
        case .running(let clock):
            state.advance(to: clock)
            state.running = true
        case .chargeStarted(let clock, let actor):
            state.advance(to: clock)
            state.running = false
            if actor == side {
                state.ownCharges += 1
                state.hpBeforeOurCharge = state.opponentHP
            } else {
                state.opponentCharges += 1
                state.chargeRunningMilliseconds += max(0, state.runningMilliseconds - state.lastOpponentChargeRunning)
                state.lastOpponentChargeRunning = state.runningMilliseconds
            }
        case .chargeResolved(let clock, let actor, let move):
            state.advance(to: clock)
            // Move identity is public only at this post-shield banner event.
            if actor != side, let move = movesById[move] {
                state.resolvedOpponentCharges += 1
                state.opponentCost += move.energy
                state.opponentPower += move.power
                if move.energy >= 60 { state.expensiveCharges += 1 }
                if let species = state.opponentSpecies, let ranked = publicMoves[species], !ranked.isEmpty {
                    // The observed move is now public, including an off-meta
                    // move. Alternatives remain the frozen ranked prior; the
                    // true unrevealed charged moves never enter this comparison.
                    let alternatives = ranked + [move]
                    let powers = alternatives.map(\.power), costs = alternatives.map(\.energy)
                    let lowPower = powers.min() ?? move.power, highPower = powers.max() ?? move.power
                    let lowCost = costs.min() ?? move.energy, highCost = costs.max() ?? move.energy
                    if highPower > lowPower || highCost > lowCost {
                        state.relativePower += highPower > lowPower ? Double(move.power - lowPower) / Double(highPower - lowPower) : 0.5
                        state.relativeCost += highCost > lowCost ? Double(move.energy - lowCost) / Double(highCost - lowCost) : 0.5
                        state.comparedCharges += 1
                    }
                }
            }
        }
    }
}

struct PublicOpponentStyleModel: Decodable {
    static let classes = ["balanced", "pressure", "patient", "champion"]
    let modelKind: String
    let featureNames: [String]
    let classes: [String]
    let weights: [[Double]]
    let bias: [Double]
    let temperature: Double

    init(path: String) throws {
        self = try JSONDecoder().decode(Self.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard modelKind == "public-opponent-style-v1", featureNames == PublicOpponentStyleState.featureNames,
              classes == Self.classes, weights.count == classes.count, bias.count == classes.count,
              weights.allSatisfy({ $0.count == featureNames.count && $0.allSatisfy(\.isFinite) }),
              bias.allSatisfy(\.isFinite), temperature.isFinite, temperature > 0 else {
            throw NSError(domain: "PublicOpponentStyle", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "incompatible public opponent style model"])
        }
    }

    func probabilities(_ state: PublicOpponentStyleState?) -> [Double] {
        // An opening species or team must never act as a shortcut to the
        // training label. Before behavior is observed, keep the uniform prior.
        guard let state, state.evidence > 0 else { return Array(repeating: 0.25, count: 4) }
        let x = state.features
        let logits = zip(weights, bias).map { row, b in (zip(row, x).reduce(b) { $0 + $1.0 * $1.1 }) / temperature }
        let top = logits.max() ?? 0
        let values = logits.map { exp($0 - top) }
        let total = values.reduce(0, +)
        return values.map { $0 / total }
    }
}

/// Native contract check for pauses, public shield observations and restored
/// observer memory. It uses public move definitions, never battle truth.
func checkPublicStyleObserver(publicMoves: [String: [Move]]) throws -> [String: Int] {
    guard let species = publicMoves.keys.sorted().first(where: { !(publicMoves[$0] ?? []).isEmpty }),
          let move = publicMoves[species]?.first else {
        throw NSError(domain: "PublicOpponentStyle", code: 2)
    }
    let observer = PublicOpponentStyleObserver(side: 0, publicMoves: publicMoves)
    observer.visible(species: species, hp: 1, shields: 2, clock: 0)
    observer.observe(.running(clock: 0))
    observer.observe(.running(clock: 1000))
    observer.observe(.chargeStarted(clock: 1000, actor: 0))
    observer.observe(.chargeResolved(clock: 10_000, actor: 0, move: move.moveId))
    observer.observe(.running(clock: 20_000))
    observer.observe(.running(clock: 20_500))
    observer.visible(species: species, hp: 0.2, shields: 1, clock: 20_500)
    guard observer.state.runningMilliseconds == 1500, observer.state.shieldsSpent == 1,
          observer.state.earlyShields == 1, observer.state.lateShields == 0 else {
        throw NSError(domain: "PublicOpponentStyle", code: 3,
                      userInfo: [NSLocalizedDescriptionKey: "charge pauses or visible shield evidence drifted"])
    }
    let memory = try JSONDecoder().decode(PublicOpponentStyleState.self, from: JSONEncoder().encode(observer.state))
    let restored = PublicOpponentStyleObserver(side: 0, state: memory, publicMoves: publicMoves)
    for event in [PublicBattleObservation.running(clock: 22_000), .chargeStarted(clock: 22_000, actor: 1),
                  .chargeResolved(clock: 23_000, actor: 1, move: move.moveId), .field(clock: 23_000, species: ["own", species])] {
        observer.observe(event)
        restored.observe(event)
        guard observer.state == restored.state else {
            throw NSError(domain: "PublicOpponentStyle", code: 4,
                          userInfo: [NSLocalizedDescriptionKey: "restored public style observer diverged"])
        }
    }
    guard observer.state.opponentCost == move.energy, observer.state.opponentPower == move.power,
          observer.state.fieldChanges == 0 else { throw NSError(domain: "PublicOpponentStyle", code: 5) }
    return ["continuationChecks": 4, "runningMillisecondsBeforePauseCheck": 1500, "publicShieldChecks": 1]
}
