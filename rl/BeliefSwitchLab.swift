import BattleCore
import Foundation

/// Research-only boundary. No opponent BattlePokemon or opposing roster crosses it.
struct SwitchLabObservation: Codable, Equatable {
    typealias Own = KnownCombatantState
    struct Seen: Codable, Equatable {
        let species: String
        let hpBar: Double
        let charged: [String]
        let knownFainted: Bool
    }
    let own: [Own]
    let active: Int
    let ownShields: Int
    let opponentShields: Int
    let opponent: Seen
    let history: [Seen]
    let opponentOthers: Int
    let mandatory: Bool
    let locked: Bool
    let clock: Int
    let timing: SwitchTiming

    var backups: [Int] { own.indices.filter { own[$0].alive && $0 != active } }
    var legal: [Int] { (mandatory ? [] : [0]) + backups.indices.map { $0 + 1 } }
    func target(_ action: Int) -> Int { action == 0 ? active : backups[action - 1] }

    func validate() {
        precondition((1...3).contains(own.count) && own.indices.contains(active))
        precondition(history.count <= 3 && (0...2).contains(opponentOthers))
        precondition(mandatory || timing.ownCooldown == 0)
        precondition(!legal.isEmpty && opponent.charged.count <= 2 && history.allSatisfy { $0.charged.count <= 2 })
        precondition(own.allSatisfy { $0.charged.count <= 2 && !$0.charged.isEmpty && (0...100).contains($0.energy) && $0.maxHP > 0 })
    }
}

final class SwitchLabLedger {
    var seen: [String: SwitchLabObservation.Seen] = [:]
    var others = 2
    var lastActive: String?

    func observe(_ view: BlindView) {
        let p = view.opponent
        if view.opponentOthersAlive < others, let lastActive, lastActive != p.speciesId, let old = seen[lastActive] {
            seen[lastActive] = .init(species: old.species, hpBar: 0, charged: old.charged, knownFainted: true)
        }
        let bar = (10 * Double(p.hp) / Double(max(p.stats.hp, 1))).rounded() / 10
        // A resumed engine ledger starts empty. Its first view must not erase moves
        // already revealed before the rollout snapshot.
        let charged = (seen[p.speciesId]?.charged ?? []) + view.opponentSeenMoves
        let unique = charged.reduce(into: [String]()) { ids, id in if !ids.contains(id) { ids.append(id) } }
        seen[p.speciesId] = .init(species: p.speciesId, hpBar: bar, charged: Array(unique.prefix(2)), knownFainted: false)
        others = view.opponentOthersAlive
        lastActive = p.speciesId
    }

    func snapshot(_ context: SwitchContext) -> SwitchLabObservation {
        guard let timing = context.timing else { preconditionFailure("switch timing is required by the belief lab") }
        let p = context.opponent
        let hp = p.startHp > 0 ? p.startHp : p.stats.hp
        let visible = SwitchLabObservation.Seen(species: p.speciesId,
            hpBar: (10 * Double(hp) / Double(max(p.stats.hp, 1))).rounded() / 10,
            charged: seen[p.speciesId]?.charged ?? [], knownFainted: false)
        seen[p.speciesId] = visible
        let own = context.team.enumerated().map { index, member in
            SwitchLabObservation.Own(species: member.speciesId, fast: member.fastMove.moveId,
                charged: member.chargedMoves.map(\.moveId), attack: member.stats.atk, defense: member.stats.def,
                maxHP: member.stats.hp, hp: Double(member.startHp > 0 ? member.startHp : member.stats.hp) / Double(max(member.stats.hp, 1)),
                energy: member.startEnergy, buffs: member.startStatBuffs, alive: !context.fainted.contains(index))
        }
        return SwitchLabObservation(own: own, active: context.active, ownShields: context.teamShields,
            opponentShields: context.opponentShields, opponent: visible,
            history: seen.values.sorted { $0.species < $1.species }, opponentOthers: others,
            mandatory: context.mandatory, locked: timing.opponentCooldown > 0,
            clock: context.time, timing: timing)
    }
}

final class BeliefSwitchLab {
    // Snapshot the public ranked catalog BEFORE supplied matchups append actual members to `pool`.
    let catalog: [PoolEntry]
    let worlds: Int
    let seed: UInt64
    let student: PolicyMLP?
    let champion: PublicChampionPilot?
    let threshold: Double
    let priorMode: String
    let recordWorlds = CommandLine.arguments.contains("--belief-query")
    var searchDecisionMilliseconds: [Double] = []
    var appliedForcedSwitches: Set<Int> = []
    var searchOverrides = 0
    var sampledRosters: [[String]] = []
    var benchEnergyDraws = 0
    var sampledMoveChanges = 0

    init(catalog: [PoolEntry], worlds: Int, seed: UInt64, weights: String?) throws {
        self.catalog = catalog
        self.worlds = worlds
        self.seed = seed
        let margin = flagValue("--belief-margin-bps", default: 500)
        guard (0...10000).contains(margin), weights == nil || margin == 500 else {
            throw NSError(domain: "BeliefSwitchLab", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "invalid search margin or incompatible student margin"])
        }
        self.threshold = Double(margin) / 10000
        let priorMode = stringFlag("--belief-prior") ?? "ranked"
        guard ["ranked", "bench", "moves", "both"].contains(priorMode), weights == nil || priorMode == "ranked" else {
            throw NSError(domain: "BeliefSwitchLab", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "unsupported belief prior or incompatible student targets"])
        }
        self.priorMode = priorMode
        if CommandLine.arguments.contains("--belief-champion") {
            guard weights == nil else {
                throw NSError(domain: "BeliefSwitchLab", code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "safe-baseline students cannot override a different reference policy"])
            }
            self.champion = try PublicChampionPilot(directory: outDir)
        } else {
            self.champion = nil
        }
        if let weights {
            let header = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: weights))) as? [String: Any]
            guard header?["modelKind"] as? String == "belief-action-advantages-v1",
                  header?["overrideMargin"] as? Double == 0.05 else {
                throw NSError(domain: "BeliefSwitchLab", code: 1, userInfo: [NSLocalizedDescriptionKey: "incompatible student objective or margin"])
            }
        }
        self.student = try weights.map { try PolicyMLP(contentsOf: URL(fileURLWithPath: $0), expectedFeatures: Self.names) }
    }

    static let slotNames = ["alive", "source_slot", "hp", "energy", "attack", "defense", "max_hp", "species", "fast_id", "charge0_id", "charge1_id",
                            "attack_buff", "defense_buff", "fast_power", "fast_gain", "fast_turns", "charge0_power", "charge0_cost", "charge1_power", "charge1_cost",
                            "fast_damage_prior", "charged_damage_prior", "incoming_fast_prior", "incoming_charged_prior"]
    static let names = (0..<3).flatMap { i in slotNames.map { "own_\(i)_\($0)" } } +
        (0..<3).flatMap { i in ["species", "hp_bar", "charge0_id", "charge1_id", "known_fainted"].map { "seen_\(i)_\($0)" } } +
        ["opponent_species", "opponent_hp_bar", "opponent_attack_prior", "opponent_defense_prior", "opponent_hp_prior",
         "opponent_fast_prior", "opponent_charge0_prior", "opponent_charge1_prior", "own_shields", "opponent_shields",
         "opponent_others", "mandatory", "locked", "clock", "active_slot", "base_stay", "base_backup1", "base_backup2",
         "own_switch_cooldown", "opponent_switch_cooldown", "own_fast_pending", "own_fast_elapsed", "own_fast_cooldown",
         "opponent_fast_pending", "opponent_fast_elapsed", "opponent_fast_cooldown", "after_charged_move"]

    func prior(_ visible: SwitchLabObservation.Seen, chargedOverride: [String]? = nil) -> BattlePokemon {
        guard let entry = catalog.first(where: { $0.id == visible.species }) else {
            fatalError("visible species outside frozen public prior catalog: \(visible.species)")
        }
        let charged = chargedOverride ?? Array((visible.charged + entry.combatant.chargedMoveIds).reduce(into: [String]()) { ids, id in
            if !ids.contains(id) { ids.append(id) }
        }.prefix(2))
        let combatant = MatchupSimulator.Combatant(species: entry.combatant.species, shadow: entry.combatant.shadow,
            fastMoveId: entry.combatant.fastMoveId, chargedMoveIds: charged)
        guard var p = MatchupSimulator.makeBattlePokemon(combatant, stats: entry.stats, movesById: movesById, shields: 0) else {
            fatalError("invalid public prior")
        }
        p.startHp = max(1, Int(visible.hpBar * Double(p.stats.hp)))
        return p
    }

    /// Sample only public legal moves. This approximate task prior allows at most
    /// one off-meta replacement and never replaces a move already revealed.
    func sampledPrior(_ visible: SwitchLabObservation.Seen, rng: inout SplitMix64) -> BattlePokemon {
        let original = prior(visible)
        guard priorMode == "moves" || priorMode == "both", visible.charged.count < 2,
              let entry = catalog.first(where: { $0.id == visible.species }) else { return original }
        let ranked = entry.combatant.chargedMoveIds
        var ids = original.chargedMoves.map(\.moveId)
        let nonRankedSeen = visible.charged.filter { !ranked.contains($0) }
        if !nonRankedSeen.isEmpty {
            // The one replacement is already revealed; sample which ranked move survived.
            ids = visible.charged
            let remaining = ranked.filter { !ids.contains($0) }
            if ids.count < ranked.count && !remaining.isEmpty { ids.append(remaining[rng.next(below: remaining.count)]) }
        } else {
            let unknown = ids.indices.filter { !visible.charged.contains(ids[$0]) }
            let alternatives = entry.combatant.species.chargedMoves.filter { !ranked.contains($0) && movesById[$0] != nil }
            // A compatible prior under the field generator's 30% replacement rate.
            // This omits the opponent action-selection likelihood; it is not a calibrated posterior.
            let mass = 0.3 * Double(unknown.count) / Double(max(ranked.count, 1))
            let probability = mass / (0.7 + mass)
            if !unknown.isEmpty && !alternatives.isEmpty && rng.next(below: 10000) < Int(probability * 10000) {
                ids[unknown[rng.next(below: unknown.count)]] = alternatives[rng.next(below: alternatives.count)]
            }
        }
        precondition(Set(visible.charged).isSubset(of: Set(ids)) && ids.count <= 2 && Set(ids).count == ids.count)
        if ids != original.chargedMoves.map(\.moveId) { sampledMoveChanges += 1 }
        return prior(visible, chargedOverride: ids)
    }

    func ownPokemon(_ member: SwitchLabObservation.Own) -> BattlePokemon {
        guard let species = speciesById[member.species], var p = MatchupSimulator.makeBattlePokemon(
            .init(species: species, shadow: species.isShadow, fastMoveId: member.fast, chargedMoveIds: member.charged),
            stats: .init(atk: member.attack, def: member.defense, hp: member.maxHP), movesById: movesById, shields: 0) else {
            fatalError("invalid known own member")
        }
        p.startHp = max(1, Int((member.hp * Double(p.stats.hp)).rounded()))
        p.startEnergy = member.energy
        p.startStatBuffs = member.buffs
        return p
    }

    func baseline(_ observation: SwitchLabObservation) -> Int {
        champion?.switchAction(observation, lab: self) ?? safeBaseline(observation)
    }

    func safeBaseline(_ observation: SwitchLabObservation) -> Int {
        let opponent = prior(observation.opponent)
        func strength(_ index: Int) -> Double {
            let member = ownPokemon(observation.own[index])
            let outgoing = Double(DamageCalculator.damage(member, opponent, member.fastMove)) / Double(max(member.fastMove.cooldown, 500))
            let incoming = Double(DamageCalculator.damage(opponent, member, opponent.fastMove)) / Double(max(opponent.fastMove.cooldown, 500))
            return outgoing / max(incoming, 0.0001) * observation.own[index].hp
        }
        let best = observation.legal.max { strength(observation.target($0)) < strength(observation.target($1)) } ?? 0
        if !observation.mandatory && strength(observation.target(best)) < 1.4 * strength(observation.active) { return 0 }
        return best
    }

    func features(_ observation: SwitchLabObservation) -> [Double] {
        observation.validate()
        let opponent = prior(observation.opponent)
        func speciesCode(_ id: String) -> Double { Double((gm.pokemon.firstIndex { $0.speciesId == id } ?? -1) + 1) / 5000 }
        func moveCode(_ id: String?) -> Double { guard let id else { return 0 }; return Double((gm.moves.firstIndex { $0.moveId == id } ?? -1) + 1) / 1000 }
        let slots: [Int?] = [observation.own[observation.active].alive ? observation.active : nil,
                            observation.backups.first, observation.backups.count > 1 ? observation.backups[1] : nil]
        var x: [Double] = []
        for slot in slots {
            guard let slot else { x += Array(repeating: 0, count: Self.slotNames.count); continue }
            let m = observation.own[slot], p = ownPokemon(m)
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
            guard i < observation.history.count else { x += [0, 0, 0, 0, 0]; continue }
            let seen = observation.history[i]
            x += [speciesCode(seen.species), seen.hpBar, moveCode(seen.charged.first), moveCode(seen.charged.count > 1 ? seen.charged[1] : nil), seen.knownFainted ? 1 : 0]
        }
        let base = baseline(observation)
        x += [speciesCode(observation.opponent.species), observation.opponent.hpBar, opponent.stats.atk / 250,
              opponent.stats.def / 250, Double(opponent.stats.hp) / 300, moveCode(opponent.fastMove.moveId),
              moveCode(opponent.chargedMoves.first?.moveId), moveCode(opponent.chargedMoves.count > 1 ? opponent.chargedMoves[1].moveId : nil),
              Double(observation.ownShields) / 2, Double(observation.opponentShields) / 2, Double(observation.opponentOthers) / 2,
              observation.mandatory ? 1 : 0, observation.locked ? 1 : 0, Double(observation.clock) / 240_000, Double(observation.active) / 3,
              base == 0 ? 1 : 0, base == 1 ? 1 : 0, base == 2 ? 1 : 0]
        let timing = observation.timing
        x += [Double(timing.ownCooldown) / 30_000, Double(timing.opponentCooldown) / 30_000,
              timing.ownFast == nil ? 0 : 1, Double(timing.ownFast?.elapsedTurns ?? 0) / 5,
              Double(timing.ownFast?.cooldown ?? 0) / 2500,
              timing.opponentFast == nil ? 0 : 1, Double(timing.opponentFast?.elapsedTurns ?? 0) / 5,
              Double(timing.opponentFast?.cooldown ?? 0) / 2500, timing.afterChargedMove ? 1 : 0]
        precondition(x.count == Self.names.count)
        return x
    }

    func action(_ observation: SwitchLabObservation) -> Int {
        let base = baseline(observation)
        guard let student else { return base }
        let values = student.forward(features(observation))
        let best = observation.legal.max { values[$0] < values[$1] } ?? base
        return values[best] - values[base] > threshold ? best : base
    }

    /// All inputs to sampling come from the serialized observation and frozen public catalog.
    /// This is root-sampling rollout search, not a complete POMCP implementation.
    func values(_ observation: SwitchLabObservation) -> [Double] {
        let started = ProcessInfo.processInfo.systemUptime
        defer { searchDecisionMilliseconds.append((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        observation.validate()
        var result = [Double](repeating: 0, count: 3)
        var rng = SplitMix64(state: seed)
        // Separate streams preserve the exact sampled roster worlds across prior ablations.
        var energyRng = SplitMix64(state: seed ^ 0xE9E271)
        var moveRng = SplitMix64(state: seed ^ 0xC4A69E)
        let ownIndices = observation.own.indices.filter { observation.own[$0].alive }
        let own = ownIndices.map { ownPokemon(observation.own[$0]) }
        for _ in 0..<worlds {
            var opponent = [sampledPrior(observation.opponent, rng: &moveRng)]
            opponent[0].startEnergy = Int(rng.next(below: 5)) * 20
            var used = Set([observation.opponent.species.replacingOccurrences(of: "_shadow", with: "")])
            let known = observation.history.filter { $0.species != observation.opponent.species && !$0.knownFainted }
            used.formUnion(observation.history.filter(\.knownFainted).map { $0.species.replacingOccurrences(of: "_shadow", with: "") })
            for member in known.prefix(max(0, observation.opponentOthers)) {
                if used.insert(member.species.replacingOccurrences(of: "_shadow", with: "")).inserted {
                    var known = sampledPrior(member, rng: &moveRng)
                    if priorMode == "bench" || priorMode == "both" {
                        known.startEnergy = Int(energyRng.next(below: 6)) * 20
                        benchEnergyDraws += 1
                    }
                    opponent.append(known)
                }
            }
            var attempts = 0
            while opponent.count < min(3, observation.opponentOthers + 1) && attempts < 1000 {
                attempts += 1
                let candidate = catalog[rng.next(below: catalog.count)]
                if used.insert(candidate.id.replacingOccurrences(of: "_shadow", with: "")).inserted {
                    opponent.append(sampledPrior(.init(species: candidate.id, hpBar: 1, charged: [], knownFainted: false), rng: &moveRng))
                }
            }
            if recordWorlds { sampledRosters.append(opponent.map(\.speciesId)) }
            // Common sampled worlds for every root action; never optimize actions separately per hidden truth.
            for choice in observation.legal {
                let target = observation.target(choice)
                guard let targetIndex = ownIndices.firstIndex(of: target) else { continue }
                guard let lead = observation.mandatory ? targetIndex : ownIndices.firstIndex(of: observation.active) else {
                    preconditionFailure("voluntary switch requires a living active member")
                }
                var battle = ThreeVThreeBattle(teamA: own, teamB: opponent, leadA: lead,
                    shieldsA: observation.ownShields, shieldsB: observation.opponentShields,
                    switchPolicy: .teamOrder, optimalShields: false, voluntarySwitching: true)
                for (i, member) in own.enumerated() {
                    battle.startingHpFractionA[i] = Double(member.startHp) / Double(max(member.stats.hp, 1))
                    battle.startingEnergyA[i] = member.startEnergy
                    battle.startingStatBuffsA[i] = member.startStatBuffs
                }
                for (i, member) in opponent.enumerated() {
                    battle.startingHpFractionB[i] = Double(member.startHp) / Double(max(member.stats.hp, 1))
                    battle.startingEnergyB[i] = member.startEnergy
                }
                battle.startingTime = observation.clock
                battle.startingSwitchCooldownA = observation.timing.ownCooldown
                battle.startingSwitchCooldownB = observation.timing.opponentCooldown
                battle.startingPendingFastA = observation.timing.ownFast
                battle.startingPendingFastB = observation.timing.opponentFast
                battle.startingAfterChargedMove = observation.timing.afterChargedMove
                // Let the orchestrator execute the root swap: its outgoing fast attack and
                // charged-end timing must follow the same rules as the actual episode.
                let opening: SwitchDecision? = observation.mandatory ? nil : choice == 0 ? .stay : .switchTo(targetIndex)
                installPolicies(&battle, learner: true, opening: opening, history: observation,
                    opponentStyle: champion == nil ? "balanced" : "champion")
                let outcome = battle.run()
                result[choice] += outcome.winner == .teamA ? 1 : outcome.winner == .tie ? 0.5 : 0
            }
        }
        return result.map { $0 / Double(worlds) }
    }

    struct Label: Codable {
        let index: Int
        let observation: SwitchLabObservation
        let x: [Double]
        let legal: [Int]
        let c: Int
        let chosen: Int
        let v: [Double]
        let y: Int
    }

    func installPolicies(_ battle: inout ThreeVThreeBattle, learner: Bool, opening: SwitchDecision? = nil,
                         history: SwitchLabObservation? = nil, collect: ((Label) -> Void)? = nil,
                         search: Bool = false, opponentStyle: String = "balanced", learnerSide: Int = 0,
                         forced: [Int: Int] = [:], maximumChanges: Int = 10000) {
        let ledgers = [SwitchLabLedger(), SwitchLabLedger()]
        if let history {
            ledgers[learnerSide].seen = Dictionary(uniqueKeysWithValues: history.history.map { ($0.species, $0) })
            ledgers[learnerSide].others = history.opponentOthers
            ledgers[learnerSide].lastActive = history.opponent.species
        }
        var opening = opening
        var nextDecision = 0
        var changes = 0
        let spam: (Int) -> BlindPlayer = { side in
            { b, i, view in
                ledgers[side].observe(view)
                if let champion = self.champion, side == learnerSide || opponentStyle == "champion" {
                    guard let observation = ledgers[side].seen[view.opponent.speciesId] else {
                        preconditionFailure("public active opponent must be observed")
                    }
                    let choice = champion.throwAction(KnownCombatantState(b.pokemon[i]), opponent: observation,
                        ownShields: b.pokemon[i].shields, opponentShields: view.opponent.shields,
                        ownBench: view.ownBench?.map { KnownCombatantState($0) } ?? [],
                        opponentOthers: view.opponentOthersAlive, lab: self)
                    return chargedAction(b, i, choice)
                }
                let me = b.pokemon[i]
                let ready = me.chargedMoves.indices.filter { me.chargedMoves[$0].energy <= me.energy }
                if side != learnerSide && opponentStyle == "patient" {
                    let strongest = me.chargedMoves.indices.max { me.chargedMoves[$0].power < me.chargedMoves[$1].power }
                    return chargedAction(b, i, strongest.flatMap { ready.contains($0) ? $0 : nil })
                }
                return chargedAction(b, i, ready.min { me.chargedMoves[$0].energy < me.chargedMoves[$1].energy })
            }
        }
        battle.blindPlayers = [spam(0), spam(1)]
        battle.blindMoveGuess = { truth, seen in self.prior(.init(species: truth.speciesId, hpBar: 1, charged: seen, knownFainted: false)).chargedMoves }
        // Own HP, own energy and visible shield count only; no incoming move identity/damage.
        battle.shieldDecisionHook = { side, x, _ in
            if side != learnerSide && opponentStyle == "pressure" { return true }
            if side != learnerSide && opponentStyle == "patient" { return x[0] < 0.45 }
            return x[0] < 0.6 || x[3] > 0.5
        }
        if let champion {
            battle.publicShieldDecisionHook = { prompt in
                guard prompt.side == learnerSide || opponentStyle == "champion" else {
                    if opponentStyle == "pressure" { return true }
                    if opponentStyle == "patient" { return prompt.own.hp < 0.45 }
                    return prompt.own.hp < 0.6 || prompt.own.energy > 50
                }
                return champion.shield(prompt, seen: ledgers[prompt.side].seen[prompt.opponentSpecies]?.charged ?? [], lab: self)
            }
        }
        battle.switchDecisionHook = { context in
            let observation = ledgers[context.side].snapshot(context)
            let base = self.baseline(observation)
            if context.side == learnerSide, let decision = opening { opening = nil; return decision }
            guard context.side == learnerSide else {
                let opponentBase = opponentStyle == "champion" ? base : self.safeBaseline(observation)
                return SwitchObservation.decision(for: opponentBase, context)
            }
            let index = nextDecision
            nextDecision += 1
            if let forcedAction = forced[index], !observation.legal.contains(forcedAction) {
                preconditionFailure("forced switch action is illegal at the requested decision")
            }
            var chosen = learner ? self.action(observation) : base
            if observation.legal.count > 1 && (collect != nil || (search && changes < maximumChanges)) {
                let values = self.values(observation)
                let best = observation.legal.max { values[$0] < values[$1] } ?? base
                let target = values[best] - values[base] > self.threshold ? best : base
                if search && changes < maximumChanges { chosen = target }
                if let forcedAction = forced[index] { chosen = forcedAction }
                collect?(Label(index: index, observation: observation, x: self.features(observation), legal: observation.legal,
                               c: base, chosen: chosen, v: values, y: target))
            }
            if let forcedAction = forced[index] {
                chosen = forcedAction
                self.appliedForcedSwitches.insert(index)
            }
            if search && chosen != base && forced[index] == nil {
                changes += 1
                self.searchOverrides += 1
            }
            return SwitchObservation.decision(for: chosen, context)
        }
    }

    static func run() throws {
        let catalog = Array(pool)
        let worlds = flagValue("--worlds", default: 8)
        guard worlds > 0, worlds <= 64, let path = stringFlag("--out") else { fatalError("invalid belief lab bounds") }
        let lab = try BeliefSwitchLab(catalog: catalog, worlds: worlds,
            seed: UInt64(flagValue("--belief-seed", default: 7001)), weights: stringFlag("--belief-student"))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let query = stringFlag("--belief-query") {
            let observation = try JSONDecoder().decode(SwitchLabObservation.self, from: Data(contentsOf: URL(fileURLWithPath: query)))
            struct Query: Encodable {
                let featureNames: [String]; let x: [Double]; let legal: [Int]; let c: Int; let v: [Double]
                let championThrow: Int?; let championShieldLogit: Double?
                let beliefPrior: String; let sampledRosters: [[String]]
                let sampledMoveChanges: Int; let benchEnergyDraws: Int
            }
            let active = observation.own[observation.active]
            let thrown = active.alive ? lab.champion?.throwAction(active, opponent: observation.opponent,
                ownShields: observation.ownShields, opponentShields: observation.opponentShields,
                ownBench: observation.backups.map { observation.own[$0] }, opponentOthers: observation.opponentOthers, lab: lab) : nil
            let shielded = active.alive ? lab.champion?.shieldLogit(active, opponent: observation.opponent,
                ownShields: observation.ownShields, opponentShields: observation.opponentShields,
                ownOthers: observation.backups.count, opponentOthers: observation.opponentOthers,
                ownOthersHP: observation.backups.map { observation.own[$0].hp }.reduce(0, +),
                clock: observation.clock, opportunity: 0, lab: lab) : nil
            let result = Query(featureNames: names, x: lab.features(observation), legal: observation.legal,
                               c: lab.baseline(observation), v: lab.values(observation),
                               championThrow: thrown, championShieldLogit: shielded,
                               beliefPrior: lab.priorMode, sampledRosters: lab.sampledRosters,
                               sampledMoveChanges: lab.sampledMoveChanges, benchEnergyDraws: lab.benchEnergyDraws)
            try encoder.encode(result).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            return
        }
        let setup = makeBlindSetup(teamCount: 2, seed: 1, offMeta: 0)
        let seat = flagValue("--seat", default: 0)
        guard (0...1).contains(seat), let a = setup.team(seat), let b = setup.team(1 - seat) else { fatalError("invalid lab matchup") }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, switchPolicy: .teamOrder,
                                       optimalShields: false, voluntarySwitching: true)
        var labels: [Label] = []
        let collect = CommandLine.arguments.contains("--collect")
        let opponentStyle = stringFlag("--belief-opponent") ?? "balanced"
        let learnerSide = flagValue("--belief-actor", default: 0)
        let maximumChanges = flagValue("--belief-max-changes", default: 10000)
        guard (0...1).contains(learnerSide) else { fatalError("invalid learner engine seat") }
        guard (0...10000).contains(maximumChanges) else { fatalError("invalid intervention budget") }
        guard ["balanced", "pressure", "patient", "champion"].contains(opponentStyle),
              opponentStyle != "champion" || lab.champion != nil else { fatalError("unknown or unavailable observable opponent") }
        struct ForcedSwitch: Decodable { let index: Int; let action: Int }
        let forced: [Int: Int]
        if let path = stringFlag("--belief-forced-switches") {
            let rows = try JSONDecoder().decode([ForcedSwitch].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            guard Set(rows.map(\.index)).count == rows.count,
                  rows.allSatisfy({ $0.index >= 0 && (0...2).contains($0.action) }) else { fatalError("invalid forced switch script") }
            forced = Dictionary(uniqueKeysWithValues: rows.map { ($0.index, $0.action) })
        } else { forced = [:] }
        lab.installPolicies(&battle, learner: lab.student != nil,
            collect: collect ? { labels.append($0) } : nil, search: CommandLine.arguments.contains("--belief-search-player"),
            opponentStyle: opponentStyle, learnerSide: learnerSide, forced: forced, maximumChanges: maximumChanges)
        let trackerAudit = try stringFlag("--belief-tracker-log").map { _ in try PublicTrackerAudit(side: learnerSide) }
        if let trackerAudit { battle.publicObservationHook = { trackerAudit.observe($0) } }
        let result = battle.run()
        if let trackerAudit, let trackerPath = stringFlag("--belief-tracker-log") {
            try encoder.encode(trackerAudit.samples).write(to: URL(fileURLWithPath: trackerPath), options: .withoutOverwriting)
        }
        guard lab.appliedForcedSwitches == Set(forced.keys) else { fatalError("forced switch decision was not reached") }
        struct Episode: Encodable {
            let featureNames: [String]; let score: Double; let labels: [Label]
            let searchDecisionMilliseconds: [Double]
            let actorSide: Int
            let forcedApplied: [Int]
            let searchOverrides: Int
            let beliefPrior: String
            let information = "public observation + ranked priors; restricted simulator research task"
        }
        let ownWinner: TeamBattleResult.Winner = learnerSide == 0 ? .teamA : .teamB
        let score: Double = result.winner == ownWinner ? 1 : result.winner == .tie ? 0.5 : 0
        try encoder.encode(Episode(featureNames: names, score: score, labels: labels,
                                   searchDecisionMilliseconds: lab.searchDecisionMilliseconds, actorSide: learnerSide,
                                   forcedApplied: lab.appliedForcedSwitches.sorted(), searchOverrides: lab.searchOverrides,
                                   beliefPrior: lab.priorMode))
            .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}
