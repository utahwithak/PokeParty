//
//  PublicBattleNet.swift
//  PokeParty
//
//  The outcome-trained joint battle agent (rl/PublicBattleAgent.swift, trained by
//  rl/autonomous_battle_training.py) for inference outside the research CLI. One
//  net answers throw/hold, shield/tank and stay/switch, from our known team, the
//  opponents' public state (species, HP bar, shields, revealed charged moves) and
//  their visible behavior so far. No opponent energy, IVs or back line.
//
//  The feature extractor is a port of `BeliefSwitchLab.features` without the
//  `base_*` hint columns, plus `PublicOpponentStyleState.features` and the
//  decision-kind columns. Species and move codes are indices into the training
//  gamemaster, and unrevealed opponent moves / stats come from its frozen ranked
//  prior (both in battle_agent_catalog.json): the app's newer gamemaster has a
//  different order. Damage terms use whatever move data the caller supplies.
//

import Foundation

public nonisolated struct PublicBattleNet: Sendable {
    /// An opponent as the public sees it. `charged` holds move ids, revealed order.
    public struct Seen: Codable, Equatable, Sendable {
        public var species: String
        public var hpBar: Double
        public var charged: [String]
        public var knownFainted: Bool

        public init(species: String, hpBar: Double, charged: [String], knownFainted: Bool) {
            self.species = species; self.hpBar = hpBar; self.charged = charged; self.knownFainted = knownFainted
        }
    }

    /// Mirrors rl's `SwitchLabObservation` (same JSON keys) without its tracker memory.
    public struct Observation: Codable, Equatable, Sendable {
        public var own: [KnownCombatantState]
        public var active: Int
        public var ownShields: Int
        public var opponentShields: Int
        public var opponent: Seen
        /// Every opponent seen this battle (including the active one), sorted by species id.
        public var history: [Seen]
        public var opponentOthers: Int
        public var mandatory: Bool
        public var locked: Bool
        /// Milliseconds since the battle started.
        public var clock: Int
        public var timing: SwitchTiming
        public var styleMemory: Style?

        public init(own: [KnownCombatantState], active: Int, ownShields: Int, opponentShields: Int, opponent: Seen,
                    history: [Seen], opponentOthers: Int, mandatory: Bool = false, locked: Bool = false, clock: Int,
                    timing: SwitchTiming = .init(ownCooldown: 0, opponentCooldown: 0, ownFast: nil, opponentFast: nil,
                                                 afterChargedMove: false),
                    styleMemory: Style?) {
            self.own = own; self.active = active; self.ownShields = ownShields; self.opponentShields = opponentShields
            self.opponent = opponent; self.history = history; self.opponentOthers = opponentOthers
            self.mandatory = mandatory; self.locked = locked; self.clock = clock; self.timing = timing
            self.styleMemory = styleMemory
        }

        /// Alive members other than the active one, in team order: switch actions 1 and 2.
        public var backups: [Int] { own.indices.filter { own[$0].alive && $0 != active } }
        public var switchLegal: [Int] { (mandatory ? [] : [0]) + backups.indices.map { $0 + 1 } }
    }

    public enum Kind: String, Codable, Sendable, CaseIterable {
        case `throw`, shield, `switch`
    }

    /// One decision. Actions: throw 0 hold / 1, 2 charged move by slot; shield 0 tank / 1 shield;
    /// switch 0 stay / 1, 2 the backups in team order (`Observation.backups`).
    public struct Input: Codable, Sendable {
        public var observation: Observation
        public var kind: Kind
        public var legal: [Int]
        /// Shield prompts so far this battle (rl's `PublicShieldPrompt.opportunity`); 0 otherwise.
        public var opportunity: Int

        public init(observation: Observation, kind: Kind, legal: [Int], opportunity: Int = 0) {
            self.observation = observation; self.kind = kind; self.legal = legal; self.opportunity = opportunity
        }
    }

    public struct Decision: Sendable {
        public var action: Int
        /// Probability per action 0…2 (0 for illegal ones).
        public var probabilities: [Double]
        /// The critic's expected result (−1 loss … +1 win).
        public var value: Double
    }

    /// The frozen public ranked prior and code tables.
    private struct CatalogFile: Decodable {
        struct Entry: Decodable { let speciesId: String; let moveset: [String] }
        let cpCap: Int
        let speciesOrder: [String]
        let moveOrder: [String]
        let prior: [Entry]
    }

    private struct Prior: Sendable {
        var combatant: MatchupSimulator.Combatant
        var stats: BattlePokemon.Stats
        var chargedMoves: [Move]
    }

    public enum LoadError: Error, Sendable { case malformed, missingResource }

    public static let featureNames: [String] = {
        let slot = ["alive", "source_slot", "hp", "energy", "attack", "defense", "max_hp", "species", "fast_id",
                    "charge0_id", "charge1_id", "attack_buff", "defense_buff", "fast_power", "fast_gain", "fast_turns",
                    "charge0_power", "charge0_cost", "charge1_power", "charge1_cost", "fast_damage_prior",
                    "charged_damage_prior", "incoming_fast_prior", "incoming_charged_prior"]
        return (0..<3).flatMap { i in slot.map { "own_\(i)_\($0)" } } +
            (0..<3).flatMap { i in ["species", "hp_bar", "charge0_id", "charge1_id", "known_fainted"].map { "seen_\(i)_\($0)" } } +
            ["opponent_species", "opponent_hp_bar", "opponent_attack_prior", "opponent_defense_prior", "opponent_hp_prior",
             "opponent_fast_prior", "opponent_charge0_prior", "opponent_charge1_prior", "own_shields", "opponent_shields",
             "opponent_others", "mandatory", "locked", "clock", "active_slot",
             "own_switch_cooldown", "opponent_switch_cooldown", "own_fast_pending", "own_fast_elapsed", "own_fast_cooldown",
             "opponent_fast_pending", "opponent_fast_elapsed", "opponent_fast_cooldown", "after_charged_move"] +
            Style.featureNames +
            ["decision_throw", "decision_shield", "decision_switch", "shield_opportunity", "switch_timing_available"]
    }()

    private let policy: PolicyMLP
    private let speciesCodes: [String: Int]
    private let moveCodes: [String: Int]
    private let priors: [String: Prior]
    private let pokemonById: [String: Pokemon]
    private let movesById: [String: Move]
    /// The training league's CP cap: the net knows nothing else.
    public let cpCap: Int

    /// `pokemon` / `moves`: the gamemaster to build battlers and damage from (the training one reproduces the
    /// research CLI exactly; the app's is today's game). `fallbackRankings`: priors for species outside the frozen
    /// catalog (the training CLI has none and refuses them), as (species id, moveset) in rank order.
    public init(policy policyURL: URL, catalog catalogURL: URL, pokemon: [Pokemon], moves: [Move],
                fallbackRankings: [(speciesId: String, moveset: [String])] = []) throws {
        let header = try JSONSerialization.jsonObject(with: Data(contentsOf: policyURL)) as? [String: Any]
        guard header?["modelKind"] as? String == "public-battle-ppo-v1", (header?["b3"] as? [Double])?.count == 4 else {
            throw LoadError.malformed
        }
        policy = try PolicyMLP(contentsOf: policyURL, expectedFeatures: Self.featureNames)
        let catalog = try JSONDecoder().decode(CatalogFile.self, from: Data(contentsOf: catalogURL))
        cpCap = catalog.cpCap
        speciesCodes = Dictionary(catalog.speciesOrder.enumerated().map { ($1, $0 + 1) }, uniquingKeysWith: { a, _ in a })
        moveCodes = Dictionary(catalog.moveOrder.enumerated().map { ($1, $0 + 1) }, uniquingKeysWith: { a, _ in a })
        let pokemonById = Dictionary(pokemon.map { ($0.speciesId, $0) }, uniquingKeysWith: { a, _ in a })
        let movesById = Dictionary(moves.map { ($0.moveId, $0) }, uniquingKeysWith: { a, _ in a })
        self.pokemonById = pokemonById
        self.movesById = movesById
        var priors: [String: Prior] = [:]
        func add(_ id: String, _ moveset: [String]) {
            guard priors[id] == nil, moveset.count >= 2,
                  let resolved = Pokemon.resolve(speciesId: id, pokemonById: pokemonById),
                  movesById[moveset[0]] != nil, moveset.dropFirst().allSatisfy({ movesById[$0] != nil }) else { return }
            let combatant = MatchupSimulator.Combatant(species: resolved.species, shadow: resolved.shadow,
                                                       fastMoveId: moveset[0], chargedMoveIds: Array(moveset.dropFirst()))
            guard let stats = MatchupSimulator.optimalStats(for: combatant, cpCap: catalog.cpCap) else { return }
            priors[id] = Prior(combatant: combatant, stats: stats, chargedMoves: combatant.chargedMoveIds.compactMap { movesById[$0] })
        }
        for entry in catalog.prior { add(entry.speciesId, entry.moveset) }
        for entry in fallbackRankings { add(entry.speciesId, entry.moveset) }
        self.priors = priors
    }

    /// The shipped net (round-951 research champion) with today's gamemaster.
    public static func bundled(pokemon: [Pokemon], moves: [Move],
                               fallbackRankings: [(speciesId: String, moveset: [String])] = []) -> PublicBattleNet? {
        guard let policy = Bundle.module.url(forResource: "battle_agent_policy", withExtension: "json"),
              let catalog = Bundle.module.url(forResource: "battle_agent_catalog", withExtension: "json") else { return nil }
        return try? PublicBattleNet(policy: policy, catalog: catalog, pokemon: pokemon, moves: moves,
                                    fallbackRankings: fallbackRankings)
    }

    /// Whether the net has a prior for an opponent species (else `features` returns nil).
    public func knows(species id: String) -> Bool { priors[id] != nil }

    /// The charged moves the prior expects for a species (the style tracker's comparison set).
    public func publicMoves(of species: String) -> [Move] { priors[species]?.chargedMoves ?? [] }

    public func move(_ id: String) -> Move? { movesById[id] }

    public func decide(_ input: Input) -> Decision? {
        guard !input.legal.isEmpty, let x = features(input) else { return nil }
        let logits = policy.forward(x)
        guard logits.count == 4, logits.allSatisfy(\.isFinite) else { return nil }
        let maximum = input.legal.map { logits[$0] }.max() ?? 0
        var p = (0..<3).map { input.legal.contains($0) ? exp(logits[$0] - maximum) : 0 }
        let total = p.reduce(0, +)
        p = p.map { $0 / total }
        let action = input.legal.max { p[$0] < p[$1] } ?? input.legal[0]
        return Decision(action: action, probabilities: p, value: logits[3])
    }

    /// The net's input vector; nil when a species or move falls outside the gamemaster / prior.
    public func features(_ input: Input) -> [Double]? {
        let o = input.observation
        guard (1...3).contains(o.own.count), o.own.indices.contains(o.active), let opponent = prior(o.opponent) else { return nil }
        func speciesCode(_ id: String) -> Double { Double(speciesCodes[id] ?? 0) / 5000 }
        func moveCode(_ id: String?) -> Double { Double(id.flatMap { moveCodes[$0] } ?? 0) / 1000 }
        let backups = o.backups
        let slots: [Int?] = [o.own[o.active].alive ? o.active : nil, backups.first, backups.count > 1 ? backups[1] : nil]
        var x: [Double] = []
        for slot in slots {
            guard let slot else { x += Array(repeating: 0, count: 24); continue }
            let m = o.own[slot]
            guard let p = ownPokemon(m) else { return nil }
            let charge0 = p.chargedMoves.first, charge1 = p.chargedMoves.count > 1 ? p.chargedMoves[1] : nil
            x += [1, Double(slot) / 3, m.hp, Double(m.energy) / 100, m.attack / 250, m.defense / 250, Double(m.maxHP) / 300,
                  speciesCode(m.species), moveCode(m.fast), moveCode(m.charged.first), moveCode(m.charged.count > 1 ? m.charged[1] : nil),
                  Double(m.buffs.first ?? 0) / 4, Double(m.buffs.last ?? 0) / 4,
                  Double(p.fastMove.power) / 50, Double(p.fastMove.energyGain) / 20, Double(p.fastMove.cooldown) / 2500,
                  Double(charge0?.power ?? 0) / 200, Double(charge0?.energy ?? 0) / 100,
                  Double(charge1?.power ?? 0) / 200, Double(charge1?.energy ?? 0) / 100,
                  Double(DamageCalculator.damage(p, opponent, p.fastMove)) / Double(max(opponent.stats.hp, 1)),
                  Double(p.chargedMoves.map { DamageCalculator.damage(p, opponent, $0) }.max() ?? 0) / Double(max(opponent.stats.hp, 1)),
                  Double(DamageCalculator.damage(opponent, p, opponent.fastMove)) / Double(max(p.stats.hp, 1)),
                  Double(opponent.chargedMoves.map { DamageCalculator.damage(opponent, p, $0) }.max() ?? 0) / Double(max(p.stats.hp, 1))]
        }
        for i in 0..<3 {
            guard i < o.history.count else { x += [0, 0, 0, 0, 0]; continue }
            let seen = o.history[i]
            x += [speciesCode(seen.species), seen.hpBar, moveCode(seen.charged.first),
                  moveCode(seen.charged.count > 1 ? seen.charged[1] : nil), seen.knownFainted ? 1 : 0]
        }
        x += [speciesCode(o.opponent.species), o.opponent.hpBar, opponent.stats.atk / 250,
              opponent.stats.def / 250, Double(opponent.stats.hp) / 300, moveCode(opponent.fastMove.moveId),
              moveCode(opponent.chargedMoves.first?.moveId),
              moveCode(opponent.chargedMoves.count > 1 ? opponent.chargedMoves[1].moveId : nil),
              Double(o.ownShields) / 2, Double(o.opponentShields) / 2, Double(o.opponentOthers) / 2,
              o.mandatory ? 1 : 0, o.locked ? 1 : 0, Double(o.clock) / 240_000, Double(o.active) / 3]
        let t = o.timing
        x += [Double(t.ownCooldown) / 30_000, Double(t.opponentCooldown) / 30_000,
              t.ownFast == nil ? 0 : 1, Double(t.ownFast?.elapsedTurns ?? 0) / 5, Double(t.ownFast?.cooldown ?? 0) / 2500,
              t.opponentFast == nil ? 0 : 1, Double(t.opponentFast?.elapsedTurns ?? 0) / 5,
              Double(t.opponentFast?.cooldown ?? 0) / 2500, t.afterChargedMove ? 1 : 0]
        x += o.styleMemory?.features ?? Array(repeating: 0, count: Style.featureNames.count)
        x += Kind.allCases.map { $0 == input.kind ? 1.0 : 0.0 } +
            [Double(input.opportunity) / 20, input.kind == .switch ? 1 : 0]
        guard x.count == Self.featureNames.count, x.allSatisfy(\.isFinite) else { return nil }
        return x
    }

    /// Theirs at the frozen prior's stats and moves, revealed charged moves first (`BeliefSwitchLab.prior`).
    private func prior(_ visible: Seen) -> BattlePokemon? {
        guard let entry = priors[visible.species] else { return nil }
        var charged: [String] = []
        for id in visible.charged + entry.combatant.chargedMoveIds where !charged.contains(id) { charged.append(id) }
        let combatant = MatchupSimulator.Combatant(species: entry.combatant.species, shadow: entry.combatant.shadow,
                                                   fastMoveId: entry.combatant.fastMoveId, chargedMoveIds: Array(charged.prefix(2)))
        guard var p = MatchupSimulator.makeBattlePokemon(combatant, stats: entry.stats, movesById: movesById, shields: 0) else { return nil }
        p.startHp = max(1, Int(visible.hpBar * Double(p.stats.hp)))
        return p
    }

    private func ownPokemon(_ m: KnownCombatantState) -> BattlePokemon? {
        guard let resolved = Pokemon.resolve(speciesId: m.species, pokemonById: pokemonById),
              var p = MatchupSimulator.makeBattlePokemon(
                .init(species: resolved.species, shadow: resolved.shadow, fastMoveId: m.fast, chargedMoveIds: m.charged),
                stats: .init(atk: m.attack, def: m.defense, hp: m.maxHP), movesById: movesById, shields: 0) else { return nil }
        p.startHp = max(1, Int((m.hp * Double(p.stats.hp)).rounded()))
        p.startEnergy = m.energy
        p.startStatBuffs = m.buffs
        return p
    }
}

// MARK: - Visible behavior

extension PublicBattleNet {
    /// Cumulative public behavior of the opponent (a port of rl's `PublicOpponentStyleState`, same JSON keys).
    /// Fed by `visible` (the field as shown), `running` (fast moves resumed), `chargeStarted` (a charged move
    /// begins, either side) and `chargeResolved` (their move's name shows, after the shield decision).
    public struct Style: Codable, Equatable, Sendable {
        public var clock = 0
        public var lastEventClock: Int?
        public var running = false
        public var runningMilliseconds = 0
        public var lastOpponentChargeRunning = 0
        public var opponentCharges = 0
        public var ownCharges = 0
        public var resolvedOpponentCharges = 0
        public var opponentCost = 0
        public var opponentPower = 0
        public var expensiveCharges = 0
        public var chargeRunningMilliseconds = 0
        public var shields: Int?
        public var shieldsSpent = 0
        public var shieldHP = 0.0
        public var shieldHPReadings = 0
        public var earlyShields = 0
        public var lateShields = 0
        public var opponentSpecies: String?
        public var opponentHP: Double?
        public var hpBeforeOurCharge: Double?
        public var fieldChanges = 0
        public var relativePower = 0.0
        public var relativeCost = 0.0
        public var comparedCharges = 0

        public init() {}

        public static let featureNames = [
            "opponent_charges", "own_charges", "mean_revealed_charge_cost", "mean_revealed_charge_power",
            "expensive_charge_fraction", "mean_running_time_between_opponent_charges", "opponent_shields_spent",
            "shield_fraction_of_own_charges", "mean_visible_hp_before_shield", "early_shields", "late_shields",
            "visible_field_changes", "running_time", "resolved_opponent_charges",
            "mean_charge_power_rank_in_public_prior", "mean_charge_cost_rank_in_public_prior", "comparable_charge_fraction"
        ]

        public var evidence: Int { opponentCharges + ownCharges + shieldsSpent + fieldChanges }

        public var features: [Double] {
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

        public mutating func advance(to time: Int) {
            if running, let lastEventClock { runningMilliseconds += max(0, time - lastEventClock) }
            lastEventClock = time
            clock = time
        }

        public mutating func visible(species: String, hp: Double?, shields newShields: Int?, at time: Int) {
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

        public mutating func running(at time: Int) {
            advance(to: time)
            running = true
        }

        public mutating func chargeStarted(ours: Bool, at time: Int) {
            advance(to: time)
            running = false
            if ours {
                ownCharges += 1
                hpBeforeOurCharge = opponentHP
            } else {
                opponentCharges += 1
                chargeRunningMilliseconds += max(0, runningMilliseconds - lastOpponentChargeRunning)
                lastOpponentChargeRunning = runningMilliseconds
            }
        }

        /// Their move, once its name shows. `ranked`: the prior's charged moves for the species on the field.
        public mutating func chargeResolved(_ move: Move, ranked: [Move], at time: Int) {
            advance(to: time)
            resolvedOpponentCharges += 1
            opponentCost += move.energy
            opponentPower += move.power
            if move.energy >= 60 { expensiveCharges += 1 }
            guard !ranked.isEmpty else { return }
            let alternatives = ranked + [move]
            let powers = alternatives.map(\.power), costs = alternatives.map(\.energy)
            let lowPower = powers.min() ?? move.power, highPower = powers.max() ?? move.power
            let lowCost = costs.min() ?? move.energy, highCost = costs.max() ?? move.energy
            if highPower > lowPower || highCost > lowCost {
                relativePower += highPower > lowPower ? Double(move.power - lowPower) / Double(highPower - lowPower) : 0.5
                relativeCost += highCost > lowCost ? Double(move.energy - lowCost) / Double(highCost - lowCost) : 0.5
                comparedCharges += 1
            }
        }
    }
}
