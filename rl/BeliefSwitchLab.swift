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
    /// Present only in tracked learner observations; reference policies and
    /// opponents retain their original observation contract.
    let trackerMemory: OpponentTracker.Snapshot?
    let styleMemory: PublicOpponentStyleState?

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

    func snapshot(_ context: SwitchContext, trackerMemory: OpponentTracker.Snapshot? = nil,
                  styleMemory: PublicOpponentStyleState? = nil) -> SwitchLabObservation {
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
            clock: context.time, timing: timing, trackerMemory: trackerMemory, styleMemory: styleMemory)
    }
}

final class BeliefSwitchLab {
    // Snapshot the public ranked catalog BEFORE supplied matchups append actual members to `pool`.
    let catalog: [PoolEntry]
    let worlds: Int
    let seed: UInt64
    let searchDepth: Int
    let followupWorlds: Int
    let maximumQueries: Int
    let querySchedule: String
    let confirmLater: Bool
    let confirmOpening: Bool
    struct LaterConfirmation: Encodable {
        let query: Int
        let clock: Int
        let coach: Int
        let proposed: Int
        let legal: [Int]
        let seeds: [UInt64]
        let scores: [[[Double]]]
        let batchMeans: [Double]
        let mean: Double
        let lower95: Double
        let accepted: Bool
    }
    var laterConfirmations: [LaterConfirmation] = []
    var searchProposals: [Int] = []
    struct QueryTrace: Encodable {
        let clock: Int
        let living: Int
        let phase: String
        let mandatory: Bool
    }
    var searchQueryTrace: [QueryTrace] = []
    var searchQueries = 0
    var followupSearches = 0
    let student: PolicyMLP?
    let champion: PublicChampionPilot?
    let threshold: Double
    let priorMode: String
    let backlinePrior: String
    let independentPriorStreams: Bool
    let continuationMode: String
    var usesAdaptiveStyles: Bool { ["adaptive", "adaptive-uniform", "adaptive-evidence", "adaptive-guarded"].contains(continuationMode) }
    let styleModel: PublicOpponentStyleModel?
    let stylePublicMoves: [String: [Move]]
    var usesTracker: Bool { priorMode == "tracked" || priorMode == "tracked-energy" }
    let trackerCatalog: OpponentCatalog
    let recordWorlds = CommandLine.arguments.contains("--belief-query")
    var searchDecisionMilliseconds: [Double] = []
    var appliedForcedSwitches: Set<Int> = []
    var searchOverrides = 0
    var sampledRosters: [[String]] = []
    var sampledActiveEnergy: [Int] = []
    var benchEnergyDraws = 0
    var sampledMoveChanges = 0
    var trackedSamples = 0
    var trackedFallbacks = 0
    var restoredRollouts = 0

    init(catalog: [PoolEntry], worlds: Int, seed: UInt64, weights: String?) throws {
        self.catalog = catalog
        self.stylePublicMoves = Dictionary(catalog.map { entry in
            (entry.id, entry.combatant.chargedMoveIds.compactMap { movesById[$0] })
        }, uniquingKeysWith: { a, _ in a })
        self.worlds = worlds
        let depth = flagValue("--belief-search-depth", default: 0)
        let followupWorlds = flagValue("--belief-followup-worlds", default: 4)
        guard (0...1).contains(depth), (1...8).contains(followupWorlds) else {
            throw NSError(domain: "BeliefSwitchLab", code: 8,
                          userInfo: [NSLocalizedDescriptionKey: "search depth must be 0 or 1; follow-up worlds must be 1 through 8"])
        }
        let maximumQueries = flagValue("--belief-max-queries", default: 10000)
        guard (0...10000).contains(maximumQueries) else {
            throw NSError(domain: "BeliefSwitchLab", code: 9,
                          userInfo: [NSLocalizedDescriptionKey: "invalid root search query budget"])
        }
        let schedule = stringFlag("--belief-query-schedule") ?? "early"
        guard ["early", "spaced"].contains(schedule) else {
            throw NSError(domain: "BeliefSwitchLab", code: 11,
                          userInfo: [NSLocalizedDescriptionKey: "invalid root query schedule"])
        }
        self.querySchedule = schedule
        self.confirmLater = CommandLine.arguments.contains("--belief-confirm-later")
        self.confirmOpening = CommandLine.arguments.contains("--belief-confirm-opening")
        self.maximumQueries = maximumQueries
        self.searchDepth = depth
        self.followupWorlds = followupWorlds
        self.seed = seed
        let ranks = try JSONDecoder().decode([RankingEntry].self, from: rankData)
        self.trackerCatalog = OpponentCatalog(pokemon: gm.pokemon, moves: gm.moves, rankings: ranks, cpCap: 1500)
        let margin = flagValue("--belief-margin-bps", default: 500)
        guard (0...10000).contains(margin), weights == nil || margin == 500 else {
            throw NSError(domain: "BeliefSwitchLab", code: 3,
                userInfo: [NSLocalizedDescriptionKey: "invalid search margin or incompatible student margin"])
        }
        self.threshold = Double(margin) / 10000
        let priorMode = stringFlag("--belief-prior") ?? "ranked"
        guard ["ranked", "bench", "moves", "both", "tracked", "tracked-energy"].contains(priorMode), weights == nil || priorMode == "ranked" else {
            throw NSError(domain: "BeliefSwitchLab", code: 4,
                userInfo: [NSLocalizedDescriptionKey: "unsupported belief prior or incompatible student targets"])
        }
        self.priorMode = priorMode
        let backlinePrior = stringFlag("--belief-backline-prior") ?? "uniform"
        guard ["uniform", "rank", "rank-coverage"].contains(backlinePrior),
              weights == nil || backlinePrior == "uniform" else {
            throw NSError(domain: "BeliefSwitchLab", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "invalid or incompatible back-line prior"])
        }
        self.backlinePrior = backlinePrior
        self.independentPriorStreams = CommandLine.arguments.contains("--belief-independent-prior-streams")
        let continuationMode = stringFlag("--belief-continuation") ?? "reference"
        guard ["reference", "mixture", "adaptive", "adaptive-uniform", "adaptive-evidence", "adaptive-guarded"].contains(continuationMode), weights == nil || continuationMode == "reference" else {
            throw NSError(domain: "BeliefSwitchLab", code: 5,
                userInfo: [NSLocalizedDescriptionKey: "unsupported rollout continuation or incompatible student targets"])
        }
        self.continuationMode = continuationMode
        guard !(confirmLater || confirmOpening) || (schedule == "spaced" && depth == 0 && weights == nil &&
            independentPriorStreams && continuationMode == "reference" &&
            CommandLine.arguments.contains("--belief-champion")) else {
            throw NSError(domain: "BeliefSwitchLab", code: 12,
                          userInfo: [NSLocalizedDescriptionKey: "confirmation requires spaced depth-zero public-coach search with independent resource streams"])
        }
        self.styleModel = try stringFlag("--belief-style-model").map { try PublicOpponentStyleModel(path: $0) }
        guard !["adaptive", "adaptive-evidence", "adaptive-guarded"].contains(continuationMode) || (styleModel != nil && CommandLine.arguments.contains("--belief-champion")) else {
            throw NSError(domain: "BeliefSwitchLab", code: 6,
                          userInfo: [NSLocalizedDescriptionKey: "adaptive continuations require a public style model and champion adapter"])
        }
        guard continuationMode != "adaptive-uniform" || CommandLine.arguments.contains("--belief-champion") else {
            throw NSError(domain: "BeliefSwitchLab", code: 7,
                          userInfo: [NSLocalizedDescriptionKey: "matched uniform control requires the champion adapter"])
        }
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

    func prior(_ visible: SwitchLabObservation.Seen, chargedOverride: [String]? = nil, fastOverride: String? = nil) -> BattlePokemon {
        guard let entry = catalog.first(where: { $0.id == visible.species }) else {
            fatalError("visible species outside frozen public prior catalog: \(visible.species)")
        }
        let charged = chargedOverride ?? Array((visible.charged + entry.combatant.chargedMoveIds).reduce(into: [String]()) { ids, id in
            if !ids.contains(id) { ids.append(id) }
        }.prefix(2))
        let combatant = MatchupSimulator.Combatant(species: entry.combatant.species, shadow: entry.combatant.shadow,
            fastMoveId: fastOverride ?? entry.combatant.fastMoveId, chargedMoveIds: charged)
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

    func tracker(memory: OpponentTracker.Snapshot? = nil) -> OpponentTracker {
        let catalog = trackerCatalog
        var tracker = OpponentTracker(catalog: { catalog.species($0, clues: $1) })
        if let memory {
            do { try tracker.restore(memory) }
            catch { preconditionFailure("invalid public tracker snapshot: \(error)") }
        }
        return tracker
    }

    struct TrackedDraw: Codable, Equatable {
        let species: String
        let fast: String
        let energy: Int
        let lowEnergy: Double
        let highEnergy: Double
        let probability: Double
    }
    var trackedDraws: [TrackedDraw] = []
    var sampledContinuations: [String] = []
    struct StyleSample: Codable {
        let clock: Int
        let evidence: Int
        let x: [Double]
    }
    var styleSamples: [StyleSample] = []

    func styleProbabilities(_ memory: PublicOpponentStyleState?) -> [Double] {
        continuationMode == "adaptive-uniform" ? Array(repeating: 0.25, count: 4) :
            styleModel?.probabilities(memory) ?? Array(repeating: 0.25, count: 4)
    }

    /// The task's public opponent-style prior, independent of the actual
    /// opponent's style. Balance each block of worlds and use a separate stream
    /// so continuation ablations preserve all sampled rosters and resources.
    func continuationStyles(_ observation: SwitchLabObservation) -> [String] {
        // Keep the existing reference search until visible behavior supports
        // adaptation. A uniform classifier posterior alone is not evidence.
        if continuationMode == "adaptive-evidence", (observation.styleMemory?.evidence ?? 0) == 0 {
            return Array(repeating: "champion", count: worlds)
        }
        guard continuationMode != "reference" else {
            return Array(repeating: champion == nil ? "balanced" : "champion", count: worlds)
        }
        var rng = SplitMix64(state: seed ^ 0xC0171A)
        let styles = ["balanced", "pressure", "patient"] + (champion == nil ? [] : ["champion"])
        if usesAdaptiveStyles, let memory = observation.styleMemory, memory.evidence > 0 {
            precondition(champion != nil, "the four-style model requires the public champion adapter")
            let probabilities = styleProbabilities(memory)
            let offset = Double(rng.next() >> 11) / 9007199254740992 / Double(worlds)
            var selected: [String] = []
            for world in 0..<worlds {
                let draw = offset + Double(world) / Double(worlds)
                var cumulative = 0.0
                var index = probabilities.count - 1
                for i in probabilities.indices {
                    cumulative += probabilities[i]
                    if draw < cumulative { index = i; break }
                }
                selected.append(PublicOpponentStyleModel.classes[index])
            }
            for i in stride(from: selected.count - 1, through: 1, by: -1) {
                selected.swapAt(i, rng.next(below: i + 1))
            }
            return selected
        }
        var result: [String] = []
        while result.count < worlds {
            var block = styles
            for i in stride(from: block.count - 1, through: 1, by: -1) {
                block.swapAt(i, rng.next(below: i + 1))
            }
            result += block
        }
        return Array(result.prefix(worlds))
    }

    /// Draw a fast move and its energy range together. A screen name may leave
    /// a form ambiguous; condition on moves legal for this sampled public form.
    /// Never replace a hypothesis's energy with the simulator's true resource.
    func trackedPrior(_ visible: SwitchLabObservation.Seen, tracker: OpponentTracker,
                      clock: Int, rng: inout SplitMix64) -> BattlePokemon? {
        guard let entry = catalog.first(where: { $0.id == visible.species }),
              let index = tracker.pokemon.firstIndex(where: {
                  OpponentCatalog.key($0.name) == OpponentCatalog.key(OpponentCatalog.screenName(entry.combatant.species.speciesName))
              }) else { trackedFallbacks += 1; return nil }
        // Resource-only ablation: condition on the reference's ranked fast move
        // while retaining that candidate's own tracked energy bounds.
        let legal = priorMode == "tracked-energy" ? Set([entry.combatant.fastMoveId]) :
            Set(entry.combatant.species.fastMoves + [entry.combatant.fastMoveId])
        let hypotheses = tracker.hypotheses(for: index, at: Double(clock) / 1000).compactMap { hypothesis -> (OpponentTracker.Hypothesis, String)? in
            guard let move = gm.moves.first(where: {
                legal.contains($0.moveId) && OpponentCatalog.key($0.name) == OpponentCatalog.key(hypothesis.fastMove)
            }), hypothesis.probability.isFinite, hypothesis.probability > 0,
                  0 <= hypothesis.lowEnergy, hypothesis.lowEnergy <= hypothesis.highEnergy,
                  hypothesis.highEnergy <= 100 else { return nil }
            return (hypothesis, move.moveId)
        }
        let total = hypotheses.reduce(0.0) { $0 + $1.0.probability }
        guard total > 0 else { trackedFallbacks += 1; return nil }
        var draw = Double(rng.next() >> 11) / 9007199254740992 * total
        var selected = hypotheses[hypotheses.count - 1]
        for hypothesis in hypotheses {
            draw -= hypothesis.0.probability
            if draw < 0 { selected = hypothesis; break }
        }
        let low = Int(selected.0.lowEnergy.rounded(.up))
        let high = max(low, Int(selected.0.highEnergy.rounded(.down)))
        let energy = low + rng.next(below: high - low + 1)
        var member = prior(visible, fastOverride: selected.1)
        member.startEnergy = energy
        trackedSamples += 1
        if recordWorlds {
            trackedDraws.append(TrackedDraw(species: visible.species, fast: selected.1, energy: energy,
                lowEnergy: selected.0.lowEnergy, highEnergy: selected.0.highEnergy, probability: selected.0.probability / total))
        }
        return member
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

    func features(_ observation: SwitchLabObservation, includeBaseline: Bool = true) -> [Double] {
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
        let base = includeBaseline ? baseline(observation) : -1
        x += [speciesCode(observation.opponent.species), observation.opponent.hpBar, opponent.stats.atk / 250,
              opponent.stats.def / 250, Double(opponent.stats.hp) / 300, moveCode(opponent.fastMove.moveId),
              moveCode(opponent.chargedMoves.first?.moveId), moveCode(opponent.chargedMoves.count > 1 ? opponent.chargedMoves[1].moveId : nil),
              Double(observation.ownShields) / 2, Double(observation.opponentShields) / 2, Double(observation.opponentOthers) / 2,
              observation.mandatory ? 1 : 0, observation.locked ? 1 : 0, Double(observation.clock) / 240_000, Double(observation.active) / 3,
              base == 0 ? 1 : 0, base == 1 ? 1 : 0, base == 2 ? 1 : 0]
        let timing = observation.timing
        x += [Double(timing.ownCooldown) / Double(BattleRules.switchCooldownMilliseconds),
              Double(timing.opponentCooldown) / Double(BattleRules.switchCooldownMilliseconds),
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

    /// Rank is a strength heuristic, not observed usage. Coverage follows the
    /// app's bounded type-synergy heuristic, using only publicly revealed species
    /// and already sampled hypothetical partners. Actual opposing teams never
    /// enter this function. Uniform mode retains the original RNG draw exactly.
    private func backlineCandidate(knownTypes: [[String]], rng: inout SplitMix64) -> PoolEntry {
        if backlinePrior == "uniform" { return catalog[rng.next(below: catalog.count)] }
        let weaknesses = TypeChart.allTypes.map { attack in
            knownTypes.filter { TypeChart.effectiveness(moveType: attack, targetTypes: $0) > 1.01 }.count
        }
        let weights = catalog.enumerated().map { index, entry in
            var score = 0.0
            if backlinePrior == "rank-coverage" {
                for (attack, count) in zip(TypeChart.allTypes, weaknesses) where count > 0 {
                    let multiplier = TypeChart.effectiveness(moveType: attack, targetTypes: entry.combatant.species.types)
                    if multiplier < 0.99 { score += Double(count) }
                    else if multiplier > 1.01 { score -= 0.5 * Double(count) }
                }
            }
            let synergy = min(3.0, max(0.4, exp(0.35 * score)))
            return synergy / Double(index + 5)
        }
        var roll = Double(rng.next(below: 1_000_000_000)) / 1_000_000_000 * weights.reduce(0, +)
        for (index, weight) in weights.enumerated() {
            if roll < weight { return catalog[index] }
            roll -= weight
        }
        return catalog[catalog.count - 1]
    }

    /// Reserve a later query using public time and observed team losses only.
    /// A delayed first opportunity must not permit another query on the next tick.
    static func scheduleAllowsQuery(_ schedule: String, previousClock: Int?, previousLiving: Int?,
                                    clock: Int, living: Int) -> Bool {
        guard schedule == "spaced", let previousClock, let previousLiving else { return true }
        return living < previousLiving || clock >= max(60_000, previousClock + 30_000)
    }

    static func confirmationStatistics(_ batches: [[Double]]) -> (means: [Double], mean: Double, lower: Double, accepted: Bool) {
        precondition(batches.count == 2 && batches.allSatisfy { $0.count == 32 })
        let means = batches.map { $0.reduce(0, +) / Double($0.count) }
        let values = batches.flatMap { $0 }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(values.count - 1)
        let lower = mean - 1.96 * sqrt(variance / Double(values.count))
        // This is a conditional Monte Carlo stability check, not calibrated
        // confidence in an actual opponent roster or real battle outcome.
        return (means, mean, lower, means.allSatisfy { $0 > 0 } && mean >= 0.05 - 1e-12 && lower > 0)
    }

    private func confirm(_ observation: SwitchLabObservation, proposed: Int, coach: Int, index: Int) -> Bool {
        precondition(proposed != coach && observation.legal.contains(proposed) && observation.legal.contains(coach))
        var seedGenerator = SplitMix64(state: seed ^ 0xC0F1_4A71_0A5E ^
            (UInt64(index) &* 0x9E37_79B9_7F4A_7C15) ^ UInt64(observation.clock))
        var seeds: [UInt64] = [], scores: [[[Double]]] = []
        for _ in 0..<2 {
            let sampleSeed = seedGenerator.next()
            seeds.append(sampleSeed)
            var paired = Array(repeating: Array(repeating: -1.0, count: 2), count: 32)
            // Freeze the proposal before these new draws. They may veto it,
            // but may not choose a different winning action from this sample.
            _ = rolloutValues(observation, continuations: Array(repeating: "champion", count: 32), depth: 0,
                sampleSeed: sampleSeed, choices: [coach, proposed]) { world, choice, score in
                    paired[world][choice == coach ? 0 : 1] = score
                }
            precondition(paired.allSatisfy { $0.allSatisfy { [0.0, 0.5, 1.0].contains($0) } })
            scores.append(paired)
        }
        let result = Self.confirmationStatistics(scores.map { $0.map { $0[1] - $0[0] } })
        laterConfirmations.append(LaterConfirmation(query: searchQueries, clock: observation.clock, coach: coach,
            proposed: proposed, legal: observation.legal, seeds: seeds, scores: scores, batchMeans: result.means,
            mean: result.mean, lower95: result.lower, accepted: result.accepted))
        return result.accepted
    }

    /// All inputs to sampling come from the serialized observation and frozen public catalog.
    /// This is root-sampling rollout search, not a complete POMCP implementation.
    func values(_ observation: SwitchLabObservation) -> [Double] {
        let started = ProcessInfo.processInfo.systemUptime
        defer { searchDecisionMilliseconds.append((ProcessInfo.processInfo.systemUptime - started) * 1000) }
        return values(observation, depth: searchDepth, count: worlds)
    }

    private func values(_ observation: SwitchLabObservation, depth: Int, count: Int) -> [Double] {
        observation.validate()
        let styles = continuationStyles(observation)
        let continuations = (0..<count).map { styles[$0 % styles.count] }
        let adaptive = rolloutValues(observation, continuations: continuations, depth: depth)
        guard continuationMode == "adaptive-guarded" else { return adaptive }
        // Reuse identical public roster/resource worlds under reference behavior.
        // Veto only a reference-predicted loss greater than the existing margin;
        // neither the actual opponent label nor a simulator outcome enters here.
        let reference = rolloutValues(observation, continuations: Array(repeating: "champion", count: count), depth: depth)
        let base = baseline(observation)
        func proposed(_ values: [Double]) -> Int {
            let best = observation.legal.max { values[$0] < values[$1] } ?? base
            return values[best] - values[base] > threshold ? best : base
        }
        let adaptiveAction = proposed(adaptive)
        let referenceAction = proposed(reference)
        return reference[referenceAction] - reference[adaptiveAction] > threshold ? reference : adaptive
    }

    private func rolloutValues(_ observation: SwitchLabObservation, continuations: [String], depth: Int,
                               sampleSeed: UInt64? = nil, choices: [Int]? = nil,
                               record: ((Int, Int, Double) -> Void)? = nil) -> [Double] {
        let seed = sampleSeed ?? self.seed
        let worlds = continuations.count
        var result = [Double](repeating: 0, count: 3)
        precondition(!usesTracker || observation.trackerMemory != nil,
                     "tracked search requires serialized public observation memory")
        var rng = SplitMix64(state: seed)
        var activeEnergyRng = SplitMix64(state: seed ^ 0xAC71E)
        // Separate streams preserve the exact sampled roster worlds across prior ablations.
        var energyRng = SplitMix64(state: seed ^ 0xE9E271)
        var moveRng = SplitMix64(state: seed ^ 0xC4A69E)
        var trackedRng = SplitMix64(state: seed ^ 0x7A4C4ED)
        let memory = usesTracker ? observation.trackerMemory.map { tracker(memory: $0) } : nil
        let ownIndices = observation.own.indices.filter { observation.own[$0].alive }
        let own = ownIndices.map { ownPokemon(observation.own[$0]) }
        if recordWorlds { sampledContinuations += continuations }
        for world in 0..<worlds {
            var opponent = [sampledPrior(observation.opponent, rng: &moveRng)]
            opponent[0].startEnergy = Int(independentPriorStreams ? activeEnergyRng.next(below: 5) : rng.next(below: 5)) * 20
            // Keep the original roster RNG consumption exactly unchanged.
            if let memory, let tracked = trackedPrior(observation.opponent, tracker: memory, clock: observation.clock, rng: &trackedRng) {
                opponent[0] = tracked
            }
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
                    if let memory, let tracked = trackedPrior(member, tracker: memory, clock: observation.clock, rng: &trackedRng) {
                        known = tracked
                    }
                    opponent.append(known)
                }
            }
            var attempts = 0
            while opponent.count < min(3, observation.opponentOthers + 1) && attempts < 1000 {
                attempts += 1
                let candidate = backlineCandidate(knownTypes: opponent.map { $0.types }, rng: &rng)
                if used.insert(candidate.id.replacingOccurrences(of: "_shadow", with: "")).inserted {
                    opponent.append(sampledPrior(.init(species: candidate.id, hpBar: 1, charged: [], knownFainted: false), rng: &moveRng))
                }
            }
            if recordWorlds {
                sampledRosters.append(opponent.map(\.speciesId))
                sampledActiveEnergy.append(opponent[0].startEnergy)
            }
            // Common sampled worlds for every root action; never optimize actions separately per hidden truth.
            for choice in choices ?? observation.legal {
                precondition(observation.legal.contains(choice))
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
                if memory != nil, let pending = observation.timing.opponentFast {
                    // Public elapsed animation time is kept, but a sampled fast
                    // move must carry its own duration, never the true move's.
                    let duration = opponent[0].fastMove.cooldown
                    battle.startingPendingFastB = PendingFastTiming(
                        elapsedTurns: min(pending.elapsedTurns, max(0, duration / 500 - 1)), cooldown: duration)
                }
                battle.startingAfterChargedMove = observation.timing.afterChargedMove
                // Let the orchestrator execute the root swap: its outgoing fast attack and
                // charged-end timing must follow the same rules as the actual episode.
                let opening: SwitchDecision? = observation.mandatory ? nil : choice == 0 ? .stay : .switchTo(targetIndex)
                installPolicies(&battle, learner: true, opening: opening, history: observation,
                    opponentStyle: continuations[world], planningDepth: depth)
                let outcome = battle.run()
                let score = outcome.winner == .teamA ? 1.0 : outcome.winner == .tie ? 0.5 : 0.0
                result[choice] += score
                record?(world, choice, score)
            }
        }
        return result.map { $0 / Double(worlds) }
    }

    /// Multi-world root values for any decision kind (rl/coach_iteration.py `--agent-worlds`). Each of `worlds`
    /// public-belief worlds (as `rolloutValues`: sampled opponent energy, unrevealed moves and unseen back line)
    /// is played once per legal root action, the coach continuing for us and `opponentStyle` for them. A throw
    /// root forces our first throw choice (0 hold, k the k-th charged move); a shield root has their active throw
    /// a sampled move it can afford at once and forces our shield choice (0 tank, 1 shield).
    func rootValues(_ observation: SwitchLabObservation, kind: String, legal: [Int], worlds count: Int,
                    opponentStyle: String, seed: UInt64) -> [Double?] {
        var rng = SplitMix64(state: seed), moveRng = SplitMix64(state: seed ^ 0xC4A69E)
        var result: [Double?] = [nil, nil, nil]
        var sums = [0.0, 0.0, 0.0]
        let ownIndices = observation.own.indices.filter { observation.own[$0].alive }
        let own = ownIndices.map { ownPokemon(observation.own[$0]) }
        guard let activeIndex = ownIndices.firstIndex(of: observation.active) ?? (observation.mandatory ? 0 : nil) else { return result }
        for _ in 0..<count {
            var opponent = [sampledPrior(observation.opponent, rng: &moveRng)]
            opponent[0].startEnergy = Int(rng.next(below: 5)) * 20
            var used = Set([observation.opponent.species.replacingOccurrences(of: "_shadow", with: "")])
            used.formUnion(observation.history.filter(\.knownFainted).map { $0.species.replacingOccurrences(of: "_shadow", with: "") })
            for member in observation.history.filter({ $0.species != observation.opponent.species && !$0.knownFainted })
                .prefix(max(0, observation.opponentOthers)) where used.insert(member.species.replacingOccurrences(of: "_shadow", with: "")).inserted {
                var known = sampledPrior(member, rng: &moveRng)
                known.startEnergy = Int(rng.next(below: 6)) * 20
                opponent.append(known)
            }
            var attempts = 0
            while opponent.count < min(3, observation.opponentOthers + 1) && attempts < 1000 {
                attempts += 1
                let candidate = catalog[rng.next(below: catalog.count)]
                if used.insert(candidate.id.replacingOccurrences(of: "_shadow", with: "")).inserted {
                    opponent.append(sampledPrior(.init(species: candidate.id, hpBar: 1, charged: [], knownFainted: false), rng: &moveRng))
                }
            }
            // Their incoming move at a shield root: one of their (sampled) charged moves, affordable now.
            let incoming = kind == "shield" ? rng.next(below: max(1, opponent[0].chargedMoves.count)) : 0
            if kind == "shield" { opponent[0].startEnergy = max(opponent[0].startEnergy, opponent[0].chargedMoves[incoming].energy) }
            for choice in legal {
                var lead = activeIndex
                var opening: SwitchDecision? = nil
                if kind == "switch" {
                    let target = observation.target(choice)
                    guard let targetIndex = ownIndices.firstIndex(of: target) else { continue }
                    if observation.mandatory { lead = targetIndex } else { opening = choice == 0 ? .stay : .switchTo(targetIndex) }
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
                battle.startingPendingFastB = observation.timing.opponentFast.map { pending in
                    let duration = opponent[0].fastMove.cooldown
                    let elapsed = min(pending.elapsedTurns, max(0, duration / 500 - 1))
                    return PendingFastTiming(elapsedTurns: elapsed,
                                             cooldown: max(500, duration - max(0, elapsed - 1) * 500))
                }
                battle.startingAfterChargedMove = observation.timing.afterChargedMove
                installPolicies(&battle, learner: false, opening: opening, history: observation, opponentStyle: opponentStyle)
                if kind == "throw" || kind == "shield" {
                    // Our first throw choice: the root (throw) or a fast move while their move comes (shield).
                    let ours = battle.blindPlayers[0]
                    var first = true
                    battle.blindPlayers[0] = { b, i, view in
                        guard first else { return ours?(b, i, view) }
                        first = false
                        return chargedAction(b, i, kind == "throw" && choice > 0 ? choice - 1 : nil)
                    }
                }
                if kind == "shield" {
                    let theirs = battle.blindPlayers[1]
                    var first = true
                    battle.blindPlayers[1] = { b, i, view in
                        guard first else { return theirs?(b, i, view) }
                        first = false
                        return chargedAction(b, i, b.pokemon[i].chargedMoves.indices.contains(incoming) ? incoming : 0)
                    }
                    let shields = battle.publicShieldDecisionHook
                    var prompted = false
                    battle.publicShieldDecisionHook = { prompt in
                        guard prompt.side == 0, !prompted else { return shields?(prompt) ?? false }
                        prompted = true
                        return choice == 1
                    }
                }
                let outcome = battle.run()
                sums[choice] += outcome.winner == .teamA ? 1 : outcome.winner == .tie ? 0.5 : 0
                result[choice] = sums[choice]
            }
        }
        return result.map { $0.map { $0 / Double(count) } }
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
                         forced: [Int: Int] = [:], maximumChanges: Int = 10000,
                         planningDepth: Int = 0) {
        let ledgers = [SwitchLabLedger(), SwitchLabLedger()]
        let recordStyle = stringFlag("--belief-style-trace") != nil
        let styleObserver = usesAdaptiveStyles || recordStyle ?
            PublicOpponentStyleObserver(side: learnerSide, state: history?.styleMemory, publicMoves: stylePublicMoves) : nil
        if let styleObserver {
            let previous = battle.publicObservationHook
            battle.publicObservationHook = { event in previous?(event); styleObserver.observe(event) }
        }
        let publicTracker: PublicTrackerAudit?
        if usesTracker {
            publicTracker = PublicTrackerAudit(side: learnerSide, tracker: tracker(memory: history?.trackerMemory))
            if history?.trackerMemory != nil { restoredRollouts += 1 }
            let previous = battle.publicObservationHook
            battle.publicObservationHook = { event in previous?(event); publicTracker?.observe(event) }
        } else { publicTracker = nil }
        if let history {
            ledgers[learnerSide].seen = Dictionary(uniqueKeysWithValues: history.history.map { ($0.species, $0) })
            ledgers[learnerSide].others = history.opponentOthers
            ledgers[learnerSide].lastActive = history.opponent.species
        }
        var opening = opening
        var nextDecision = 0
        var changes = 0
        var followupUsed = false
        let spam: (Int) -> BlindPlayer = { side in
            { b, i, view in
                if side == learnerSide {
                    let hp = (10 * Double(view.opponent.hp) / Double(max(1, view.opponent.stats.hp))).rounded() / 10
                    styleObserver?.visible(species: view.opponent.speciesId, hp: hp,
                                           shields: view.opponent.shields, clock: b.time)
                }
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
            if context.side == learnerSide, let styleObserver {
                let hp = context.opponent.startHp > 0 ? context.opponent.startHp : context.opponent.stats.hp
                let bar = (10 * Double(hp) / Double(max(1, context.opponent.stats.hp))).rounded() / 10
                styleObserver.visible(species: context.opponent.speciesId, hp: bar,
                                      shields: context.opponentShields, clock: context.time)
                if history == nil && recordStyle {
                    let state = styleObserver.state
                    self.styleSamples.append(StyleSample(clock: context.time, evidence: state.evidence, x: state.features))
                }
            }
            if context.side == learnerSide, let publicTracker {
                // The orchestrator can ask for a counter-swap/replacement
                // before constructing the next 1v1 segment (which emits the
                // field event). The context already exposes these identities
                // publicly. Synchronize them before interpreting active/bench
                // energy; never copy opponent resources from the context.
                var species = ["", ""]
                species[context.side] = context.team[context.active].speciesId
                species[1 - context.side] = context.opponent.speciesId
                publicTracker.observe(.field(clock: context.time, species: species))
            }
            let observation = ledgers[context.side].snapshot(context,
                trackerMemory: context.side == learnerSide ? publicTracker?.snapshot() : nil,
                styleMemory: context.side == learnerSide ? styleObserver?.state : nil)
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
            // At most one follow-up search per simulated root continuation. The
            // child planner receives only a newly serialized public observation,
            // then resamples its own worlds; it cannot inspect this world's truth.
            // Depth decreases, so leaf continuations remain the unchanged coach.
            if planningDepth > 0 && !followupUsed && observation.legal.count > 1 {
                followupUsed = true
                self.followupSearches += 1
                let values = self.values(observation, depth: planningDepth - 1, count: self.followupWorlds)
                let best = observation.legal.max { values[$0] < values[$1] } ?? base
                chosen = values[best] - values[base] > self.threshold ? best : base
            }
            let living = observation.own.filter(\.alive).count + observation.opponentOthers + (observation.opponent.hpBar > 0 ? 1 : 0)
            let lastQuery = self.searchQueryTrace.last
            let scheduled = Self.scheduleAllowsQuery(self.querySchedule, previousClock: lastQuery?.clock,
                previousLiving: lastQuery?.living, clock: observation.clock, living: living)
            if observation.legal.count > 1 && (collect != nil || (search && changes < maximumChanges)) && self.searchQueries < self.maximumQueries && scheduled {
                self.searchQueries += 1
                let phase = living <= 2 || observation.clock >= 120_000 ? "endgame" :
                    living < 6 || observation.clock >= 60_000 ? "midgame" : "opening"
                self.searchQueryTrace.append(QueryTrace(clock: observation.clock, living: living,
                    phase: phase, mandatory: observation.mandatory))
                let rootStarted = ProcessInfo.processInfo.systemUptime
                let values = self.values(observation)
                let best = observation.legal.max { values[$0] < values[$1] } ?? base
                var target = values[best] - values[base] > self.threshold ? best : base
                self.searchProposals.append(target)
                let needsConfirmation = self.searchQueries == 1 ? self.confirmOpening : self.confirmLater
                if needsConfirmation && target != base {
                    if !self.confirm(observation, proposed: target, coach: base, index: index) { target = base }
                    self.searchDecisionMilliseconds[self.searchDecisionMilliseconds.count - 1] =
                        (ProcessInfo.processInfo.systemUptime - rootStarted) * 1000
                }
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
        if CommandLine.arguments.contains("--belief-confirmation-self-check") {
            let yes = confirmationStatistics([Array(repeating: 0.5, count: 32), Array(repeating: 0.5, count: 32)])
            let tie = confirmationStatistics([Array(repeating: 0.0, count: 32), Array(repeating: 0.0, count: 32)])
            let split = confirmationStatistics([Array(repeating: 1.0, count: 32), Array(repeating: -0.5, count: 32)])
            let noisy = confirmationStatistics([Array(repeating: 1.0, count: 18) + Array(repeating: -1.0, count: 14),
                                                Array(repeating: 1.0, count: 18) + Array(repeating: -1.0, count: 14)])
            let checks = [yes.accepted, !tie.accepted, !split.accepted, !noisy.accepted]
            guard checks.allSatisfy({ $0 }) else { fatalError("confirmation statistics failed") }
            try encoder.encode(["checksPassed": checks.count])
                .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            return
        }
        if CommandLine.arguments.contains("--belief-schedule-self-check") {
            let checks = [
                scheduleAllowsQuery("early", previousClock: 0, previousLiving: 6, clock: 500, living: 6),
                scheduleAllowsQuery("spaced", previousClock: nil, previousLiving: nil, clock: 0, living: 6),
                !scheduleAllowsQuery("spaced", previousClock: 0, previousLiving: 6, clock: 59_500, living: 6),
                scheduleAllowsQuery("spaced", previousClock: 0, previousLiving: 6, clock: 60_000, living: 6),
                scheduleAllowsQuery("spaced", previousClock: 0, previousLiving: 6, clock: 5_000, living: 5),
                !scheduleAllowsQuery("spaced", previousClock: 80_000, previousLiving: 5, clock: 80_500, living: 5),
                scheduleAllowsQuery("spaced", previousClock: 80_000, previousLiving: 5, clock: 110_000, living: 5)
            ]
            guard checks.allSatisfy({ $0 }) else { fatalError("query schedule self-check failed") }
            try encoder.encode(["checksPassed": checks.count])
                .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            return
        }
        if CommandLine.arguments.contains("--belief-style-self-check") {
            try encoder.encode(checkPublicStyleObserver(publicMoves: lab.stylePublicMoves))
                .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            return
        }
        if let query = stringFlag("--belief-query") {
            let observation = try JSONDecoder().decode(SwitchLabObservation.self, from: Data(contentsOf: URL(fileURLWithPath: query)))
            struct Query: Encodable {
                let featureNames: [String]; let x: [Double]; let legal: [Int]; let c: Int; let v: [Double]
                let championThrow: Int?; let championShieldLogit: Double?
                let beliefPrior: String; let backlinePrior: String; let independentPriorStreams: Bool
                let sampledRosters: [[String]]; let sampledActiveEnergy: [Int]
                let sampledMoveChanges: Int; let benchEnergyDraws: Int
                let trackedDraws: [TrackedDraw]
                let sampledContinuations: [String]
                let styleProbabilities: [Double]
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
                               beliefPrior: lab.priorMode, backlinePrior: lab.backlinePrior,
                               independentPriorStreams: lab.independentPriorStreams, sampledRosters: lab.sampledRosters,
                               sampledActiveEnergy: lab.sampledActiveEnergy,
                               sampledMoveChanges: lab.sampledMoveChanges, benchEnergyDraws: lab.benchEnergyDraws,
                               trackedDraws: lab.trackedDraws, sampledContinuations: lab.sampledContinuations,
                               styleProbabilities: lab.styleProbabilities(observation.styleMemory))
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
        if let trackerAudit {
            let previous = battle.publicObservationHook
            battle.publicObservationHook = { event in previous?(event); trackerAudit.observe(event) }
        }
        let result = battle.run()
        if let trace = stringFlag("--belief-style-trace") {
            struct StyleTrace: Encodable { let featureNames: [String]; let samples: [StyleSample] }
            try encoder.encode(StyleTrace(featureNames: PublicOpponentStyleState.featureNames, samples: lab.styleSamples))
                .write(to: URL(fileURLWithPath: trace), options: .withoutOverwriting)
        }
        if let failure = trackerAudit?.continuationFailure {
            throw NSError(domain: "PublicTrackerAudit", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: failure])
        }
        if let trackerAudit, let trackerPath = stringFlag("--belief-tracker-log") {
            try encoder.encode(trackerAudit.samples).write(to: URL(fileURLWithPath: trackerPath), options: .withoutOverwriting)
            if CommandLine.arguments.contains("--belief-tracker-restore-check") {
                try encoder.encode(["continuationChecks": trackerAudit.continuationChecks])
                    .write(to: URL(fileURLWithPath: trackerPath + ".continuation.json"), options: .withoutOverwriting)
            }
        }
        guard lab.appliedForcedSwitches == Set(forced.keys) else { fatalError("forced switch decision was not reached") }
        struct Episode: Encodable {
            let featureNames: [String]; let score: Double; let labels: [Label]
            let searchDecisionMilliseconds: [Double]
            let actorSide: Int
            let forcedApplied: [Int]
            let searchOverrides: Int
            let searchDepth: Int
            let searchQueries: Int
            let querySchedule: String
            let searchQueryTrace: [QueryTrace]
            let confirmLater: Bool
            let confirmOpening: Bool
            let searchProposals: [Int]
            let laterConfirmations: [LaterConfirmation]
            let maximumQueries: Int
            let followupWorlds: Int
            let followupSearches: Int
            let rulesVersion = BattleRules.version
            let beliefPrior: String
            let backlinePrior: String
            let independentPriorStreams: Bool
            let trackedSamples: Int
            let trackedFallbacks: Int
            let restoredRollouts: Int
            let beliefContinuation: String
            let information = "public observation + ranked priors; restricted simulator research task"
        }
        let ownWinner: TeamBattleResult.Winner = learnerSide == 0 ? .teamA : .teamB
        let score: Double = result.winner == ownWinner ? 1 : result.winner == .tie ? 0.5 : 0
        try encoder.encode(Episode(featureNames: names, score: score, labels: labels,
                                   searchDecisionMilliseconds: lab.searchDecisionMilliseconds, actorSide: learnerSide,
                                   forcedApplied: lab.appliedForcedSwitches.sorted(), searchOverrides: lab.searchOverrides,
                                   searchDepth: lab.searchDepth, searchQueries: lab.searchQueries,
                                   querySchedule: lab.querySchedule, searchQueryTrace: lab.searchQueryTrace,
                                   confirmLater: lab.confirmLater, confirmOpening: lab.confirmOpening,
                                   searchProposals: lab.searchProposals, laterConfirmations: lab.laterConfirmations,
                                   maximumQueries: lab.maximumQueries,
                                   followupWorlds: lab.followupWorlds,
                                   followupSearches: lab.followupSearches,
                                   beliefPrior: lab.priorMode, backlinePrior: lab.backlinePrior,
                                   independentPriorStreams: lab.independentPriorStreams, trackedSamples: lab.trackedSamples,
                                   trackedFallbacks: lab.trackedFallbacks, restoredRollouts: lab.restoredRollouts,
                                   beliefContinuation: lab.continuationMode))
            .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}
