//
//  TeamOptimizer.swift
//  PokeParty
//
//  Hill-climbing team builder: searches (Pokémon × moveset) space for teams
//  with the highest expected score against a weighted meta field, evaluated
//  by the same AI battle engine used by the Party Finder tournament.
//
//  Algorithm:
//  1. Expand the ranked meta pool into candidates: one per viable (fast, c1, c2)
//     moveset combination, using per-move usage weights from the ranking data.
//     The recommended moveset is always included; alternates are added when
//     their simulated usage meets the threshold (default 5 %) and
//     `exploreAlternateMovesets` is on (off by default — recommended movesets
//     only, for a smaller search space and faster runs).
//  2. Build a meta field: the top `metaSize` ranked Pokémon (recommended
//     movesets), each paired with its two best coverage partners, weighted by
//     meta rank (1/rank, normalized) so beating the top threats matters most.
//     These are the opponent teams candidates are evaluated against. Up to 4
//     user-picked "strong against" Pokémon are appended the same way, each
//     weighted equal to the single top-ranked automatic threat so a large
//     `metaSize` can't dilute them away.
//  3. Hill-climb from `restarts` diverse starting teams. Each step evaluates
//     every valid single-swap neighbor (different species or different moveset
//     of the same species, at any of the three positions) in parallel chunks
//     and accepts the best improvement. Climbers run in parallel; converged
//     local optima are pooled, deduplicated, and ranked by meta score.
//

import BattleCore
import Foundation

nonisolated enum TeamOptimizer {

    // MARK: - Public types

    struct Candidate: TeamCandidate, Sendable {
        let member: TeamMember
        let speciesName: String
        let types: [String]
        let shadow: Bool
        let familyId: String?
        let dex: Int
        let combatant: MatchupSimulator.Combatant
        let stats: BattlePokemon.Stats
        var isMegaEvolution: Bool = false
        /// True when this moveset differs from the entry's recommended moveset.
        let isAlternateMoveset: Bool
    }

    struct OptimizedTeam: Identifiable, Sendable, Codable {
        struct Member: Sendable, Codable {
            let member: TeamMember
            let speciesName: String
            let types: [String]
            let shadow: Bool
            let isAlternateMoveset: Bool
        }
        let members: [Member]
        /// Weighted expected score vs the meta field (0 = always loses, 1 = always wins).
        let metaScore: Double
        let wins: Int
        let losses: Int
        let ties: Int
        /// Indices into the candidate pool this run was built from — lets a
        /// later broad-field validation pass rebuild the exact battle team
        /// without re-deriving it from `members`.
        let poolIndices: [Int]

        /// Record against a much larger, randomly sampled field of meta teams
        /// (set by `TeamOptimizer.evaluateBroadField`; nil until that
        /// validation pass runs against this team).
        var broadWins: Int?
        var broadLosses: Int?
        var broadTies: Int?

        /// Order-independent identity: same 3 species + movesets = same team.
        var id: String {
            members.map { m in
                let charged = m.member.chargedMoveIds.sorted().joined(separator: ",")
                return "\(m.member.speciesId)+\(m.member.fastMoveId)+\(charged)"
            }.sorted().joined(separator: "|")
        }
        var gamesPlayed: Int { wins + losses + ties }

        var broadGamesPlayed: Int? {
            guard let broadWins, let broadLosses, let broadTies else { return nil }
            return broadWins + broadLosses + broadTies
        }
        var broadWinRate: Double? {
            guard let broadWins, let broadTies, let games = broadGamesPlayed, games > 0 else { return nil }
            return (Double(broadWins) + Double(broadTies) * 0.5) / Double(games)
        }
    }

    struct Results: Sendable {
        var teams: [OptimizedTeam]
        var completedClimbers: Int
        var totalClimbers: Int
        var isComplete: Bool
    }

    /// Progress/output of validating optimizer teams against a large, randomly
    /// sampled field of meta teams — a noisier but far broader check than the
    /// curated `metaSize`-team field used during hill-climbing. `teams` stays
    /// sorted by broad win rate (best first) as results stream in.
    struct BroadFieldResults: Sendable {
        var teams: [OptimizedTeam]
        var fieldSize: Int
        var completedTeams: Int
        var totalTeams: Int
        var isComplete: Bool
    }

    /// An opponent the user has actually faced, with its weight relative to
    /// the top-ranked automatic threat (1.0).
    struct ObservedThreat: Sendable {
        let member: TeamMember
        let weight: Double
    }

    /// With `observedFocus`, the ranked-meta threats are only a backfill: their
    /// weights shrink by this factor, so the user's logged opponents (weighted
    /// relative to the top ranked threat at 1.0) dominate the field.
    static let observedFocusAutoScale = 0.25

    /// How a confidence (see `OpponentSample`) scales the field: the weight
    /// multiplier on the user's logged opponents, and the scale on the ranked
    /// meta threats. At zero confidence the logged opponents vanish and the
    /// ranked meta keeps full weight (a plain optimizer run); at full confidence
    /// "My Meta" shrinks the ranked meta to `observedFocusAutoScale`.
    static func observedScales(confidence: Double, focus: Bool) -> (observedWeight: Double, autoScale: Double) {
        let c = min(max(confidence, 0), 1)
        return (c, focus ? 1 - (1 - observedFocusAutoScale) * c : 1.0)
    }

    // MARK: - Entry point

    /// Runs the multi-start hill-climb and returns the best teams found.
    /// `onProgress` (0…1) fires as the meta field is built and climbers converge;
    /// `onResults` fires after each climber converges with the current best list.
    static func findTeams(
        entries: [RankingEntry],
        poolSize: Int,
        cpCap: Int,
        pokemonById: [String: Pokemon],
        movesById: [String: Move],
        lockedMembers: [TeamMember] = [],
        strongAgainstMembers: [TeamMember] = [],
        /// Species/forms that may not join a searched team. They stay in the
        /// pool, so they still count in the meta field the teams are scored against.
        excludedMembers: [TeamMember] = [],
        observedMeta: [ObservedThreat] = [],
        observedFocus: Bool = false,
        /// 0…1 trust in `observedMeta` (from how many battles back it); scales
        /// its weights and, in focus mode, how much the ranked meta recedes.
        observedConfidence: Double = 1.0,
        metaSize: Int = 15,
        restarts: Int = 20,
        maxResults: Int = 50,
        learnedShields: Bool = true,
        learnedSwitches: Bool = true,
        learnedFarming: Bool = false,
        learnedThrows: Bool = false,
        voluntarySwitching: Bool = false,
        optimalShields: Bool = false,
        playSkill: PlaySkill = .perfect,
        exploreAlternateMovesets: Bool = false,
        prefilterTopK: Int = 30,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onResults: (@Sendable (Results) -> Void)? = nil
    ) async -> Results {
        let empty = Results(teams: [], completedClimbers: 0, totalClimbers: restarts, isComplete: false)
        let built = buildPool(
            entries: entries, poolSize: poolSize, cpCap: cpCap, pokemonById: pokemonById,
            exploreAlternateMovesets: exploreAlternateMovesets, lockedMembers: lockedMembers)
        let pool = built.pool
        let lockedIndices = built.lockedIndices
        let excluded = excludedPoolIndices(
            pool: pool, excluded: excludedMembers, pokemonById: pokemonById, keeping: lockedIndices)
        guard pool.count >= 3 else {
            return Results(teams: [], completedClimbers: 0, totalClimbers: restarts, isComplete: true)
        }

        let shieldNet = learnedShields ? ShieldPolicyNet.bundled : nil
        let switchNet = learnedSwitches ? SwitchPolicyNet.bundled : nil
        let farmNet = learnedFarming ? FarmPolicyNet.bundled : nil
        let learnedThrow = learnedThrows ? LearnedThrow.bundled : nil

        let strongAgainstCandidates = strongAgainstMembers.prefix(4).compactMap {
            makeLockedCandidate(member: $0, cpCap: cpCap, pokemonById: pokemonById)
        }

        // Opponents seen in the user's own meta join the field too, weighted
        // by how often they appeared (leads count extra).
        let scales = observedScales(confidence: observedConfidence, focus: observedFocus)
        let observedCandidates: [(Candidate, Double)] = observedMeta.compactMap { threat in
            makeLockedCandidate(member: threat.member, cpCap: cpCap, pokemonById: pokemonById)
                .map { ($0, threat.weight * scales.observedWeight) }
        }
        let extraTargets: [(Candidate, Double)] =
            strongAgainstCandidates.map { ($0, 1.0) } + observedCandidates

        onProgress?(0.0)
        let metaField = await buildMetaField(
            pool: pool, metaSize: metaSize, movesById: movesById, shieldNet: shieldNet,
            extraTargets: extraTargets,
            autoWeightScale: scales.autoScale)
        guard !metaField.isEmpty else {
            return Results(teams: [], completedClimbers: 0, totalClimbers: restarts, isComplete: true)
        }
        if Task.isCancelled { return empty }
        onProgress?(0.1)

        let prefilterData = prefilterTopK > 0
            ? await buildPrefilterData(
                pool: pool, metaField: metaField, movesById: movesById,
                shieldNet: shieldNet, topK: prefilterTopK)
            : nil
        if Task.isCancelled { return empty }

        let starts = generateStarts(
            pool: pool, count: restarts, lockedIndices: lockedIndices, excluded: excluded)
        guard !starts.isEmpty else {
            return Results(teams: [], completedClimbers: 0, totalClimbers: 0, isComplete: true)
        }
        let total = starts.count

        // Signal that climbing has begun (0 done) so the UI can switch from
        // "Building meta field…" to the climber count display immediately.
        onResults?(Results(teams: [], completedClimbers: 0, totalClimbers: total, isComplete: false))

        var best: [OptimizedTeam] = []
        var completed = 0

        // Shared by every climber: prebuilt battle teams plus a memo of
        // (team, meta team) outcomes, so work one climber did isn't redone.
        let env = EvalEnv(
            pool: pool, metaField: metaField, movesById: movesById,
            shieldNet: shieldNet, switchNet: switchNet, farmNet: farmNet, learnedThrow: learnedThrow,
            voluntarySwitching: voluntarySwitching, optimalShields: optimalShields,
            mistakeRate: playSkill.mistakeRate)

        await withTaskGroup(of: OptimizedTeam?.self) { group in
            for start in starts {
                group.addTask {
                    guard !Task.isCancelled else { return nil }
                    return await climb(
                        start: start, env: env,
                        prefilter: prefilterData, lockedCount: lockedIndices.count,
                        excluded: excluded)
                }
            }
            for await result in group {
                completed += 1
                if let team = result, !best.contains(where: { $0.id == team.id }) {
                    best.append(team)
                    best.sort { $0.metaScore > $1.metaScore }
                    if best.count > maxResults { best.removeLast() }
                }
                let fraction = 0.1 + 0.9 * Double(completed) / Double(max(total, 1))
                onProgress?(fraction)
                onResults?(Results(
                    teams: best,
                    completedClimbers: completed,
                    totalClimbers: total,
                    isComplete: completed == total))
            }
        }

        return Results(teams: best, completedClimbers: completed, totalClimbers: total, isComplete: true)
    }

    // MARK: - Broad-field validation

    /// Battles every one of `teams` against a randomly sampled field of up to
    /// `fieldSize` distinct meta-team trios drawn from `pool` (the same pool
    /// the teams were hill-climbed from — see `OptimizedTeam.poolIndices`).
    /// Where the curated `metaSize`-team field used during optimization is a
    /// handful of best-coverage trios, this is a much larger, unweighted
    /// random sample — noisier per-battle, but a broader check of which
    /// optimized team actually holds up best across the metagame. Returns
    /// `teams` with `broadWins`/`broadLosses`/`broadTies` filled in, sorted by
    /// broad win rate (best first); `onResults` streams the same ordering as
    /// each team's validation completes.
    static func evaluateBroadField(
        teams: [OptimizedTeam],
        pool: [Candidate],
        movesById: [String: Move],
        fieldSize: Int,
        learnedShields: Bool = true,
        learnedSwitches: Bool = true,
        learnedFarming: Bool = false,
        learnedThrows: Bool = false,
        voluntarySwitching: Bool = false,
        optimalShields: Bool = false,
        playSkill: PlaySkill = .perfect,
        onProgress: (@Sendable (Double) -> Void)? = nil,
        onResults: (@Sendable (BroadFieldResults) -> Void)? = nil
    ) async -> BroadFieldResults {
        let empty = BroadFieldResults(
            teams: teams, fieldSize: 0, completedTeams: 0, totalTeams: teams.count, isComplete: true)
        guard !teams.isEmpty else { return empty }

        let field = TeamFinder.randomField(pool: pool, size: fieldSize)
        guard !field.isEmpty else { return empty }

        let shieldNet = learnedShields ? ShieldPolicyNet.bundled : nil
        let switchNet = learnedSwitches ? SwitchPolicyNet.bundled : nil
        let farmNet = learnedFarming ? FarmPolicyNet.bundled : nil
        let learnedThrow = learnedThrows ? LearnedThrow.bundled : nil

        var results = teams
        var completed = 0
        let total = teams.count

        onResults?(BroadFieldResults(
            teams: results, fieldSize: field.count, completedTeams: 0, totalTeams: total, isComplete: false))

        await withTaskGroup(of: (index: Int, wins: Int, losses: Int, ties: Int).self) { group in
            for (index, team) in teams.enumerated() {
                group.addTask {
                    guard !Task.isCancelled else { return (index, 0, 0, 0) }
                    let members = team.poolIndices.map { pool[$0] }
                    guard let battleTeam = makeTeam(members, movesById: movesById) else {
                        return (index, 0, 0, 0)
                    }
                    var wins = 0, losses = 0, ties = 0
                    for (opponentIndex, opponent) in field.enumerated() {
                        if Task.isCancelled { break }
                        let oppMembers = opponent.map { pool[$0] }
                        guard let oppTeam = makeTeam(oppMembers, movesById: movesById) else { continue }
                        var battle = ThreeVThreeBattle(
                            teamA: battleTeam, teamB: oppTeam,
                            switchPolicy: .bestMatchup,
                            optimalShields: optimalShields,
                            voluntarySwitching: voluntarySwitching,
                            learnedShieldNet: shieldNet)
                        if let switchNet { battle.switchDecisionHook = { switchNet.decide($0) } }
                        if playSkill != .perfect {
                            // Our side slips; the field plays normally. One noisy game
                            // per opponent — the large field averages the luck out.
                            let normal: (SwitchContext) -> SwitchDecision =
                                { switchNet?.decide($0) ?? .heuristic }
                            let fallible = PlaySkill.fallible(
                                base: normal, mistakeRate: playSkill.mistakeRate,
                                seed: PlaySkill.seed(index, opponentIndex))
                            battle.switchDecisionHook = { $0.side == 0 ? fallible($0) : normal($0) }
                        }
                        battle.applyFarmNet(farmNet)
                        battle.applyLearnedThrows(learnedThrow)
                        switch battle.run().winner {
                        case .teamA: wins += 1
                        case .teamB: losses += 1
                        case .tie: ties += 1
                        }
                    }
                    return (index, wins, losses, ties)
                }
            }
            for await result in group {
                completed += 1
                results[result.index].broadWins = result.wins
                results[result.index].broadLosses = result.losses
                results[result.index].broadTies = result.ties
                let ranked = results.sorted { ($0.broadWinRate ?? -1) > ($1.broadWinRate ?? -1) }
                onProgress?(Double(completed) / Double(max(total, 1)))
                onResults?(BroadFieldResults(
                    teams: ranked, fieldSize: field.count,
                    completedTeams: completed, totalTeams: total,
                    isComplete: completed == total))
            }
        }

        return BroadFieldResults(
            teams: results.sorted { ($0.broadWinRate ?? -1) > ($1.broadWinRate ?? -1) },
            fieldSize: field.count, completedTeams: completed, totalTeams: total, isComplete: true)
    }

    // MARK: - Candidate pool construction

    /// Builds the ranked candidate pool plus, when `lockedMembers` is non-empty
    /// (the Party Finder's "lock a Pokémon" picker), appends a candidate for
    /// each locked member and reports their indices — so `findTeams` can pin
    /// them to fixed team slots instead of searching over them. Kept separate
    /// from `buildCandidates` so callers that only need the plain ranked pool
    /// (e.g. broad-field validation setup) aren't forced through this path.
    static func buildPool(
        entries: [RankingEntry],
        poolSize: Int,
        cpCap: Int,
        pokemonById: [String: Pokemon],
        exploreAlternateMovesets: Bool = false,
        lockedMembers: [TeamMember] = []
    ) -> (pool: [Candidate], lockedIndices: [Int]) {
        var pool = buildCandidates(
            entries: entries, poolSize: poolSize, cpCap: cpCap, pokemonById: pokemonById,
            exploreAlternateMovesets: exploreAlternateMovesets)
        let lockedCandidates = lockedMembers.prefix(2).compactMap {
            makeLockedCandidate(member: $0, cpCap: cpCap, pokemonById: pokemonById)
        }
        let lockedIndices = Array(pool.count..<(pool.count + lockedCandidates.count))
        pool.append(contentsOf: lockedCandidates)
        return (pool, lockedIndices)
    }

    /// Pool indices of candidates matching an excluded species/form, so the
    /// search can keep them off teams while they stay in the meta field.
    /// Locked picks are never excluded.
    static func excludedPoolIndices(
        pool: [Candidate], excluded: [TeamMember], pokemonById: [String: Pokemon], keeping locked: [Int]
    ) -> Set<Int> {
        guard !excluded.isEmpty else { return [] }
        let keys = Set(excluded.map { Pokemon.formKey(speciesId: $0.speciesId, shadow: $0.shadow) })
        return Set(pool.indices.filter { i in
            !locked.contains(i)
                && keys.contains(Pokemon.formKey(speciesId: pool[i].member.speciesId, shadow: pool[i].shadow))
        })
    }

    /// A hill-climbable candidate for a user-locked Pokémon: uses its bench
    /// IVs (with Best Buddy level cap) when present, otherwise IV-optimal
    /// stats for the format's CP cap — mirrors `TeamFinderModel.benchCandidate`.
    static func makeLockedCandidate(
        member: TeamMember, cpCap: Int, pokemonById: [String: Pokemon]
    ) -> Candidate? {
        guard let r = Pokemon.resolve(speciesId: member.speciesId, pokemonById: pokemonById) else { return nil }
        let combatant = MatchupSimulator.Combatant(
            species: r.species, shadow: member.shadow,
            fastMoveId: member.fastMoveId, chargedMoveIds: member.chargedMoveIds,
            megaLevel: member.megaLevel)
        let levelCap = r.species.levelCap(megaLevel: member.megaLevel, isBestBuddy: member.isBestBuddy, cpCap: cpCap)
        let stats: BattlePokemon.Stats
        if let ivs = member.ivs,
           let s = IVCalculator.stats(
               baseAtk: r.species.baseStats.atk, baseDef: r.species.baseStats.def, baseHp: r.species.baseStats.hp,
               ivs: ivs, cpCap: cpCap, levelCap: levelCap) {
            stats = BattlePokemon.Stats(atk: s.atk, def: s.def, hp: s.hp)
        } else if let s = MatchupSimulator.optimalStats(for: combatant, cpCap: cpCap, levelCap: levelCap) {
            stats = s
        } else {
            return nil
        }
        return Candidate(
            member: member,
            speciesName: r.species.speciesName,
            types: r.species.types.filter { $0 != "none" },
            shadow: member.shadow,
            familyId: r.species.family?.id,
            dex: r.species.dex,
            combatant: combatant,
            stats: stats,
            isMegaEvolution: r.species.isMegaEvolution,
            isAlternateMoveset: false)
    }

    /// Expands the top `poolSize` ranking entries into (Pokémon × moveset) candidates.
    /// The recommended moveset is always first; when `exploreAlternateMovesets` is on,
    /// alternates with simulated usage ≥ `usageThreshold` are appended. Species with
    /// fewer than 2 viable charged moves fall back to just the recommended moveset.
    static func buildCandidates(
        entries: [RankingEntry],
        poolSize: Int,
        cpCap: Int,
        pokemonById: [String: Pokemon],
        exploreAlternateMovesets: Bool = false,
        usageThreshold: Double = 0.05
    ) -> [Candidate] {
        var result: [Candidate] = []
        var speciesCount = 0

        for entry in entries {
            guard speciesCount < poolSize else { break }
            guard entry.moveset.count >= 2,
                  let r = Pokemon.resolve(speciesId: entry.speciesId, pokemonById: pokemonById)
            else { continue }
            speciesCount += 1

            let recFast = entry.moveset[0]
            let recCharged = Array(entry.moveset[1...].prefix(3))

            guard exploreAlternateMovesets else {
                addCandidate(entry: entry, r: r, fast: recFast, charged: recCharged,
                             cpCap: cpCap, isAlternate: false, to: &result)
                continue
            }

            // Collect viable fast moves; always include recommended.
            var viableFast: [String] = entry.moves?.fastMoves
                .filter { ($0.uses ?? 0) >= usageThreshold }
                .map(\.moveId) ?? []
            if !viableFast.contains(recFast) { viableFast.insert(recFast, at: 0) }

            // Collect viable charged moves; always include both recommended.
            var viableCharged: [String] = entry.moves?.chargedMoves
                .filter { ($0.uses ?? 0) >= usageThreshold }
                .map(\.moveId) ?? []
            // A Mega's third-slot move rides along with every moveset rather
            // than competing for one of the two searched slots.
            let thirdCharged = Array(recCharged.dropFirst(2))
            viableCharged.removeAll { thirdCharged.contains($0) }
            for c in recCharged.prefix(2) where !viableCharged.contains(c) { viableCharged.append(c) }

            // Must have at least 2 charged moves to build a valid moveset.
            if viableCharged.count < 2 {
                addCandidate(entry: entry, r: r, fast: recFast, charged: recCharged,
                             cpCap: cpCap, isAlternate: false, to: &result)
                continue
            }

            // Recommended moveset first, then all distinct alternates.
            var seen = Set<String>()
            let recKey = movesetKey(recFast, recCharged[0], recCharged[1])
            seen.insert(recKey)
            addCandidate(entry: entry, r: r, fast: recFast, charged: recCharged,
                         cpCap: cpCap, isAlternate: false, to: &result)

            for fast in viableFast {
                for i in 0..<viableCharged.count {
                    for j in (i + 1)..<viableCharged.count {
                        let c1 = viableCharged[i], c2 = viableCharged[j]
                        let k = movesetKey(fast, c1, c2)
                        guard !seen.contains(k) else { continue }
                        seen.insert(k)
                        addCandidate(entry: entry, r: r, fast: fast, charged: [c1, c2] + thirdCharged,
                                     cpCap: cpCap, isAlternate: true, to: &result)
                    }
                }
            }
        }
        return result
    }

    // MARK: - Meta field construction

    private struct MetaTeam: Sendable {
        let members: [Candidate]
        let weight: Double
    }

    // MARK: - Pre-filter support

    /// Pre-computed 1v1 ratings for every (pool candidate × unique meta mon) pair.
    /// Drives the per-step swap pre-filter: expensive 3v3 evals are reserved for
    /// the topK candidates ranked by this fast coverage estimate.
    private struct PrefilterData: Sendable {
        let poolScores: [[Int]]   // [poolIdx][metaMonIdx] = 1v1 rating 0…1000
        let teamLookup: [[Int]]   // [metaTeamIdx] = indices into poolScores columns
        let weights: [Double]     // [metaTeamIdx]
        let topK: Int

        /// Estimates the meta score of a candidate team: for each meta mon,
        /// take the team's best 1v1 counter, then average across teams.
        func estimate(_ team: [Int]) -> Double {
            var total = 0.0
            for (t, monIndices) in teamLookup.enumerated() {
                var coverage = 0.0
                for monIdx in monIndices {
                    let best = team.reduce(0) { max($0, poolScores[$1][monIdx]) }
                    coverage += Double(best)
                }
                coverage /= Double(monIndices.count * 1000)
                total += weights[t] * coverage
            }
            return total
        }
    }

    /// Builds representative opponent teams: the top `metaSize` unique species
    /// (recommended movesets) are the "threats" a good meta field must cover;
    /// each gets its two best coverage partners, searched across the *entire*
    /// pool (not just the other top-`metaSize` threats — in a Mega-legal cup,
    /// the top of the rankings can be almost entirely Mega Evolutions, and
    /// since only one Mega is allowed per team, restricting the partner search
    /// to that same top slice can leave every threat with no legal partner at
    /// all, emptying the meta field). Teams are weighted by the rank of their
    /// lead species (1/rank, normalized), so beating the very top meta threats
    /// counts far more toward the score than beating the bottom of the field.
    ///
    /// `extraTargets` are user-picked "strong against" Pokémon (see
    /// `findTeams`): they get their own coverage-partner team built the same
    /// way, each weighted equal to the single top-ranked automatic threat
    /// (`1.0` raw, vs. that threat's own `1.0`) so they can't be diluted away
    /// by a large `metaSize` — but they're never eligible to be *someone
    /// else's* coverage partner, since partner search only ever draws from
    /// `pool`.
    private static func buildMetaField(
        pool: [Candidate],
        metaSize: Int,
        movesById: [String: Move],
        shieldNet: ShieldPolicyNet?,
        extraTargets: [(Candidate, Double)] = [],
        autoWeightScale: Double = 1.0
    ) async -> [MetaTeam] {
        // One recommended-moveset candidate per unique species, up to metaSize.
        var metaCandidates: [Candidate] = []
        var metaCandidateIndices: [Int] = []  // each candidate's index into `matrixPool`
        var seenDex = Set<Int>()
        for (idx, c) in pool.enumerated() where !c.isAlternateMoveset {
            guard seenDex.insert(c.dex).inserted else { continue }
            metaCandidates.append(c)
            metaCandidateIndices.append(idx)
            if metaCandidates.count >= metaSize { break }
        }
        guard metaCandidates.count >= 3 else { return [] }
        let autoCount = metaCandidates.count

        // Extra "strong against" targets are appended as additional threats,
        // skipping any that duplicate an automatic threat already in the field.
        let autoKeys = Set(metaCandidates.map(candidateKey))
        var seenExtraKeys = autoKeys
        let dedupedPairs = extraTargets.filter { seenExtraKeys.insert(candidateKey($0.0)).inserted }
        let dedupedExtras = dedupedPairs.map(\.0)
        let extraWeights = dedupedPairs.map(\.1)
        for (i, extra) in dedupedExtras.enumerated() {
            metaCandidates.append(extra)
            metaCandidateIndices.append(pool.count + i)
        }
        let matrixPool = pool + dedupedExtras

        // 1v1 ratings between every pool/extra-target candidate and every meta threat.
        let n = metaCandidates.count
        let poolCount = matrixPool.count
        var matrix = Array(repeating: Array(repeating: 500, count: n), count: poolCount)
        // Frozen copy: the task-group closures must not capture the mutable var.
        let threats = metaCandidates
        await withTaskGroup(of: (Int, Int, Int)?.self) { group in
            for p in 0..<poolCount {
                for t in 0..<n {
                    group.addTask {
                        guard !Task.isCancelled,
                              let r = MatchupSimulator.rate(
                                matrixPool[p].combatant, statsA: matrixPool[p].stats,
                                threats[t].combatant, statsB: threats[t].stats,
                                movesById: movesById, shieldsA: 1, shieldsB: 1,
                                shieldNet: shieldNet)
                        else { return nil }
                        return (p, t, r.a)
                    }
                }
            }
            for await r in group where r != nil {
                let (p, t, score) = r!
                matrix[p][t] = score
            }
        }
        if Task.isCancelled { return [] }

        // For each meta threat i (as lead), greedily find its 2 best coverage
        // partners — drawn only from the real pool, never from `extraTargets`.
        // A target that turns out to be the partner itself is excluded from
        // that partner's coverage credit (covering yourself is meaningless).
        let metaIndexByPoolIndex = Dictionary(
            uniqueKeysWithValues: metaCandidateIndices.enumerated().map { ($1, $0) })
        func targetIndex(ofPoolIndex idx: Int) -> Int? { metaIndexByPoolIndex[idx] }

        var teams: [MetaTeam] = []
        var rawWeights: [Double] = []
        let realPoolCount = pool.count
        for i in 0..<n {
            let leadIdx = metaCandidateIndices[i]
            var bestJ = -1, bestJCov = -1
            for p in 0..<realPoolCount where p != leadIdx && distinct(metaCandidates[i], matrixPool[p]) {
                var excluded: Set<Int> = [i]
                if let t = targetIndex(ofPoolIndex: p) { excluded.insert(t) }
                let cov = (0..<n).filter { !excluded.contains($0) }
                    .reduce(0) { $0 + max(matrix[leadIdx][$1], matrix[p][$1]) }
                if cov > bestJCov { bestJCov = cov; bestJ = p }
            }
            guard bestJ >= 0 else { continue }
            var bestK = -1, bestKCov = -1
            for k in 0..<realPoolCount where k != leadIdx && k != bestJ
                    && distinct(metaCandidates[i], matrixPool[k])
                    && distinct(matrixPool[bestJ], matrixPool[k]) {
                var excluded: Set<Int> = [i]
                if let t = targetIndex(ofPoolIndex: bestJ) { excluded.insert(t) }
                if let t = targetIndex(ofPoolIndex: k) { excluded.insert(t) }
                let cov = (0..<n).filter { !excluded.contains($0) }
                    .reduce(0) { $0 + max(max(matrix[leadIdx][$1], matrix[bestJ][$1]), matrix[k][$1]) }
                if cov > bestKCov { bestKCov = cov; bestK = k }
            }
            guard bestK >= 0 else { continue }
            teams.append(MetaTeam(
                members: [metaCandidates[i], matrixPool[bestJ], matrixPool[bestK]],
                weight: 1.0))
            rawWeights.append(i < autoCount ? autoWeightScale / Double(i + 1) : extraWeights[i - autoCount])
        }
        guard !teams.isEmpty else { return [] }
        let totalWeight = rawWeights.reduce(0, +)
        return zip(teams, rawWeights).map { team, raw in
            MetaTeam(members: team.members, weight: raw / totalWeight)
        }
    }

    /// Identity key for deduplicating candidates by species + moveset.
    private static func candidateKey(_ c: Candidate) -> String {
        "\(c.member.speciesId)|\(c.member.fastMoveId)|\(c.member.chargedMoveIds.sorted().joined(separator: ","))"
    }

    /// Builds the pre-filter matrix: 1v1 ratings for all (pool candidate × unique
    /// meta mon) pairs, computed in parallel. Called once before hill-climbing starts.
    private static func buildPrefilterData(
        pool: [Candidate],
        metaField: [MetaTeam],
        movesById: [String: Move],
        shieldNet: ShieldPolicyNet?,
        topK: Int
    ) async -> PrefilterData {
        // Deduplicate meta mons that appear across multiple teams.
        var metaMonsList: [Candidate] = []
        var metaMonKeyToIdx: [String: Int] = [:]
        var teamLookup: [[Int]] = []

        for meta in metaField {
            var indices: [Int] = []
            for member in meta.members {
                let key = "\(member.member.speciesId)|\(member.member.fastMoveId)|\(member.member.chargedMoveIds.sorted().joined(separator: ","))"
                if let idx = metaMonKeyToIdx[key] {
                    indices.append(idx)
                } else {
                    let idx = metaMonsList.count
                    metaMonKeyToIdx[key] = idx
                    metaMonsList.append(member)
                    indices.append(idx)
                }
            }
            teamLookup.append(indices)
        }

        let N = pool.count, M = metaMonsList.count
        var poolScores = Array(repeating: Array(repeating: 500, count: M), count: N)

        await withTaskGroup(of: (Int, Int, Int)?.self) { group in
            for i in 0..<N {
                for j in 0..<M {
                    let pi = pool[i], mj = metaMonsList[j]
                    group.addTask {
                        guard !Task.isCancelled,
                              let r = MatchupSimulator.rate(
                                pi.combatant, statsA: pi.stats,
                                mj.combatant, statsB: mj.stats,
                                movesById: movesById, shieldsA: 1, shieldsB: 1,
                                shieldNet: shieldNet)
                        else { return nil }
                        return (i, j, r.a)
                    }
                }
            }
            for await r in group where r != nil {
                let (i, j, score) = r!
                poolScores[i][j] = score
            }
        }

        return PrefilterData(
            poolScores: poolScores,
            teamLookup: teamLookup,
            weights: metaField.map(\.weight),
            topK: topK)
    }

    // MARK: - Diverse starting teams

    /// Generates up to `count` starting trios by cycling through unique lead
    /// species and rotating companion offsets for diversity. When
    /// `lockedIndices` is non-empty (1–2 user-locked Pokémon), those pool
    /// indices occupy the first slots of every start and only the remaining
    /// slot(s) vary — the climb below then only searches for partners.
    private static func generateStarts(
        pool: [Candidate], count: Int, lockedIndices: [Int] = [], excluded: Set<Int> = []
    ) -> [[Int]] {
        guard !lockedIndices.isEmpty else {
            return generateUnlockedStarts(pool: pool, count: count, excluded: excluded)
        }

        let lockedCandidates = lockedIndices.map { pool[$0] }
        var firstByDex: [Int: Int] = [:]
        for (i, c) in pool.enumerated() where !c.isAlternateMoveset && !excluded.contains(i) {
            if firstByDex[c.dex] == nil { firstByDex[c.dex] = i }
        }
        let unique = firstByDex.values.sorted().filter { !lockedIndices.contains($0) }
        let needed = 3 - lockedIndices.count
        let n = unique.count
        guard n >= needed else { return [] }

        var starts: [[Int]] = []
        var used = Set<String>()

        for r in 0..<max(count * 4, n * n) {
            if starts.count >= count { break }
            var chosen: [Int] = []
            for d in 0..<n {
                if chosen.count == needed { break }
                let idx = unique[(r + d) % n]
                let candidate = pool[idx]
                guard lockedCandidates.allSatisfy({ distinct(candidate, $0) }),
                      chosen.allSatisfy({ distinct(candidate, pool[$0]) })
                else { continue }
                chosen.append(idx)
            }
            guard chosen.count == needed else { continue }

            let full = lockedIndices + chosen
            let key = full.sorted().map(String.init).joined(separator: "+")
            if used.insert(key).inserted {
                starts.append(full)
            }
        }
        return starts
    }

    private static func generateUnlockedStarts(
        pool: [Candidate], count: Int, excluded: Set<Int> = []
    ) -> [[Int]] {
        var firstByDex: [Int: Int] = [:]
        for (i, c) in pool.enumerated() where !c.isAlternateMoveset && !excluded.contains(i) {
            if firstByDex[c.dex] == nil { firstByDex[c.dex] = i }
        }
        let unique = firstByDex.values.sorted()  // pool indices of recommended candidates
        let n = unique.count
        guard n >= 3 else { return [] }

        var starts: [[Int]] = []
        var used = Set<String>()

        for r in 0..<max(count * 4, n * n) {
            if starts.count >= count { break }
            let leadSlot = r % n
            let leadIdx = unique[leadSlot]
            let lead = pool[leadIdx]

            let offset = (r / n + 1) % n
            var companions: [Int] = []
            for d in 0..<n {
                if companions.count == 2 { break }
                let slot = (leadSlot + offset + d) % n
                guard slot != leadSlot else { continue }
                let cidx = unique[slot]
                let c = pool[cidx]
                guard distinct(c, lead) else { continue }
                if companions.isEmpty || distinct(c, pool[companions[0]]) {
                    companions.append(cidx)
                }
            }
            guard companions.count == 2 else { continue }

            let key = ([leadIdx] + companions).sorted().map(String.init).joined(separator: "+")
            if used.insert(key).inserted {
                starts.append([leadIdx] + companions)
            }
        }
        return starts
    }

    // MARK: - Hill climbing

    private static func climb(
        start: [Int],
        env: EvalEnv,
        prefilter: PrefilterData?,
        lockedCount: Int = 0,
        excluded: Set<Int> = []
    ) async -> OptimizedTeam {
        let pool = env.pool
        var current = start
        var currentScore = await env.score(team: current)

        // When pre-filtering: evaluate only the topK most-promising swaps per step,
        // then validate with a full sweep once the filtered climb stalls. If the
        // full sweep finds an improvement the filter missed, accept and resume
        // filtered climbing; repeat until the full sweep confirms a true local optimum.
        var useFilter = prefilter != nil

        while !Task.isCancelled {
            // All valid single-swap neighbors (different species or different moveset).
            // Locked positions (the user's pinned Pokémon, always the first
            // `lockedCount` slots — see `generateStarts`) are never swapped.
            var swaps: [[Int]] = []
            for position in lockedCount..<3 {
                let others = (0..<3).filter { $0 != position }.map { pool[current[$0]] }
                for ci in 0..<pool.count {
                    if current.contains(ci) || excluded.contains(ci) { continue }
                    guard others.allSatisfy({ distinct(pool[ci], $0) }) else { continue }
                    var neighbor = current
                    neighbor[position] = ci
                    swaps.append(neighbor)
                }
            }
            guard !swaps.isEmpty else { break }

            // Pre-filter: rank by 1v1 estimate and keep only the topK most-promising.
            // Disabled during validation sweeps (useFilter == false).
            let candidates: [[Int]]
            if useFilter, let pf = prefilter, swaps.count > pf.topK {
                candidates = swaps.sorted { pf.estimate($0) > pf.estimate($1) }
                                 .prefix(pf.topK).map { $0 }
            } else {
                candidates = swaps
            }

            // Branch-and-bound order: neighbors resemble `current`, so they tend
            // to lose the matchups `current` loses. Playing those first lets most
            // neighbors be rejected after a handful of battles (exact — a neighbor
            // is only dropped once it provably can't beat the best score).
            let order = await env.matchupOrder(for: current)
            let threshold = SharedThreshold(currentScore)

            // Evaluate in parallel chunks; keep the best improvement found.
            let chunkSize = 16
            var bestScore = currentScore
            var bestSwap: [Int]? = nil

            await withTaskGroup(of: (score: Double, team: [Int])?.self) { group in
                var s = 0
                while s < candidates.count {
                    let chunk = Array(candidates[s..<min(s + chunkSize, candidates.count)])
                    s += chunkSize
                    group.addTask {
                        if Task.isCancelled { return nil }
                        var localBest: (Double, [Int])? = nil
                        for neighbor in chunk {
                            guard let sc = await env.score(
                                team: neighbor, order: order, threshold: threshold) else { continue }
                            await threshold.raise(to: sc)
                            if sc > (localBest?.0 ?? -.infinity) {
                                localBest = (sc, neighbor)
                            }
                        }
                        return localBest
                    }
                }
                for await result in group {
                    if let (sc, team) = result, sc > bestScore {
                        bestScore = sc; bestSwap = team
                    }
                }
            }

            if let best = bestSwap {
                // Improvement found: accept. Keep useFilter unchanged — don't reset
                // it to true after a full-sweep step, or every step ping-pongs between
                // a useless filtered attempt and an expensive full sweep.
                current = best
                currentScore = bestScore
            } else if useFilter {
                // Filtered step found nothing — switch to full sweep permanently.
                // Quality guarantee: we now run the same algorithm as the unfiltered
                // baseline until convergence.
                useFilter = false
            } else {
                // Full sweep found no improvement — true local optimum.
                break
            }
        }

        // Free the lead/switch/closer order for display — locking only pins
        // which 3 species are chosen, not which one leads. Cheap: 6 orderings.
        var bestOrder = current
        var bestOrderScore = currentScore
        for perm in orderPermutations(current) where perm != current {
            let sc = await env.score(team: perm)
            if sc > bestOrderScore { bestOrderScore = sc; bestOrder = perm }
        }
        current = bestOrder
        currentScore = bestOrderScore

        // Win/loss/tie breakdown vs meta field for display.
        let outcomes = await env.outcomes(team: current)
        let wins = outcomes.filter { $0 == .win }.count
        let losses = outcomes.filter { $0 == .loss }.count
        let ties = outcomes.filter { $0 == .tie }.count

        return OptimizedTeam(
            members: current.map { i in
                let c = pool[i]
                return OptimizedTeam.Member(
                    member: c.member, speciesName: c.speciesName,
                    types: c.types, shadow: c.shadow,
                    isAlternateMoveset: c.isAlternateMoveset)
            },
            metaScore: currentScore,
            wins: wins, losses: losses, ties: ties,
            poolIndices: current)
    }

    // MARK: - Score evaluation

    enum Outcome: UInt8, Sendable { case loss = 0, tie = 1, win = 2 }

    /// Best score seen so far in the current climb step, shared by the parallel
    /// chunks so each can reject neighbors against the global best.
    private actor SharedThreshold {
        private(set) var current: Double
        init(_ value: Double) { current = value }
        func raise(to value: Double) { current = max(current, value) }
    }

    /// Everything the climbers share while scoring teams against the meta field:
    /// the battle settings, and a memo of (ordered team, meta team) → outcome.
    /// The engine is deterministic, so a memoized outcome is exact.
    private final class EvalEnv: Sendable {
        let pool: [Candidate]
        private let metaWeights: [Double]
        private let totalWeight: Double
        private let movesById: [String: Move]
        private let metaMembers: [[Candidate]]
        private let shieldNet: ShieldPolicyNet?
        private let switchNet: SwitchPolicyNet?
        private let farmNet: FarmPolicyNet?
        private let learnedThrow: LearnedThrow?
        private let voluntarySwitching: Bool
        private let optimalShields: Bool
        /// Chance the player's own switch decisions are replaced by random legal
        /// ones (see `PlaySkill`). 0 = flawless play, the classic behavior.
        private let mistakeRate: Double

        // Memo actors keep independent shards available while simulations run outside them.
        // Outcomes pack 2 bits per meta team into `outcomes`; `known` marks which
        // meta teams have been simulated. Disabled past 32 meta teams.
        private struct Key: Hashable, Sendable { let a: Int32, b: Int32, c: Int32 }
        private struct Entry: Sendable { var known: UInt32 = 0; var outcomes: UInt64 = 0 }
        private actor Shard {
            private var map: [Key: Entry] = [:]

            func entry(for key: Key) -> Entry { map[key] ?? Entry() }

            func merge(_ entry: Entry, for key: Key) {
                guard map.count < EvalEnv.maxEntriesPerShard || map[key] != nil else { return }
                var merged = map[key] ?? Entry()
                merged.known |= entry.known
                merged.outcomes |= entry.outcomes
                map[key] = merged
            }
        }
        private let shards: [Shard]
        private let memoEnabled: Bool
        private static let maxEntriesPerShard = 60_000

        init(
            pool: [Candidate], metaField: [MetaTeam], movesById: [String: Move],
            shieldNet: ShieldPolicyNet?, switchNet: SwitchPolicyNet?, farmNet: FarmPolicyNet?, learnedThrow: LearnedThrow? = nil,
            voluntarySwitching: Bool, optimalShields: Bool, mistakeRate: Double = 0
        ) {
            self.pool = pool
            self.metaWeights = metaField.map(\.weight)
            self.totalWeight = metaField.reduce(0) { $0 + $1.weight }
            self.movesById = movesById
            self.metaMembers = metaField.map(\.members)
            self.shieldNet = shieldNet
            self.switchNet = switchNet
            self.farmNet = farmNet
            self.learnedThrow = learnedThrow
            self.voluntarySwitching = voluntarySwitching
            self.optimalShields = optimalShields
            self.mistakeRate = mistakeRate
            self.memoEnabled = metaField.count <= 32
            self.shards = (0..<64).map { _ in Shard() }
        }

        private func shard(for key: Key) -> Shard {
            shards[Int(truncatingIfNeeded: key.hashValue) & 63]
        }

        // Teams are built fresh per evaluation rather than shared: BattlePokemon
        // holds arrays, and every thread retaining/releasing the same buffers
        // costs more in atomic contention than rebuilding does.
        private func simulate(_ team: [BattlePokemon], key: Key, meta: Int) -> Outcome? {
            guard mistakeRate > 0 else { return play(team, meta: meta, seed: nil) }
            // A fallible player: average a few seeded noisy games into one outcome.
            // Seeds come from the ordered team and meta team, so the result is
            // deterministic and the memo stays exact.
            var total = 0.0
            for draw in 0..<PlaySkill.rolloutsPerMatchup {
                let seed = PlaySkill.seed(Int(key.a), Int(key.b), Int(key.c), meta, draw)
                guard let outcome = play(team, meta: meta, seed: seed) else { return nil }
                total += value(outcome)
            }
            let mean = total / Double(PlaySkill.rolloutsPerMatchup)
            return mean >= 0.6 ? .win : (mean <= 0.4 ? .loss : .tie)
        }

        /// One battle against meta team `meta`; `seed` non-nil makes our side slip.
        private func play(_ team: [BattlePokemon], meta: Int, seed: UInt64?) -> Outcome? {
            guard let opp = makeTeam(metaMembers[meta], movesById: movesById) else { return nil }
            var battle = ThreeVThreeBattle(
                teamA: team, teamB: opp,
                switchPolicy: .bestMatchup,
                optimalShields: optimalShields,
                voluntarySwitching: voluntarySwitching,
                learnedShieldNet: shieldNet)
            if let seed {
                let normal: (SwitchContext) -> SwitchDecision = { [switchNet] in
                    switchNet?.decide($0) ?? .heuristic
                }
                let fallible = PlaySkill.fallible(base: normal, mistakeRate: mistakeRate, seed: seed)
                battle.switchDecisionHook = { $0.side == 0 ? fallible($0) : normal($0) }
            } else if let switchNet {
                battle.switchDecisionHook = { switchNet.decide($0) }
            }
            battle.applyFarmNet(farmNet)
            battle.applyLearnedThrows(learnedThrow)
            switch battle.run().winner {
            case .teamA: return .win
            case .teamB: return .loss
            case .tie: return .tie
            }
        }

        private func value(_ o: Outcome) -> Double {
            switch o {
            case .win: return 1
            case .tie: return 0.5
            case .loss: return 0
            }
        }

        /// Meta-team evaluation order for neighbors of `team`: matchups `team`
        /// doesn't win first (losses, then ties), so neighbors that fail to flip
        /// them are pruned immediately.
        func matchupOrder(for team: [Int]) async -> [Int] {
            let results = await outcomes(team: team)
            return results.indices.sorted { results[$0].rawValue < results[$1].rawValue }
        }

        /// Per-meta-team outcomes for `team`, simulating whatever isn't memoized.
        /// Meta teams that can't be built count as losses (matching a score of 0).
        func outcomes(team: [Int]) async -> [Outcome] {
            var out = [Outcome](repeating: .loss, count: metaWeights.count)
            _ = await evaluate(team: team, order: Array(out.indices), threshold: nil, outcomes: &out)
            return out
        }

        /// Weighted win rate vs the meta field (0…1), no pruning.
        func score(team: [Int]) async -> Double {
            var out = [Outcome](repeating: .loss, count: metaWeights.count)
            return await evaluate(team: team, order: Array(out.indices), threshold: nil, outcomes: &out) ?? 0
        }

        /// Weighted win rate, or nil when the team provably can't exceed
        /// `threshold`'s current value (remaining battles can't make up the gap).
        func score(team: [Int], order: [Int], threshold: SharedThreshold) async -> Double? {
            // A stale lower bound only reduces pruning; it cannot discard a better team.
            let lowerBound = await threshold.current
            var out = [Outcome](repeating: .loss, count: metaWeights.count)
            return await evaluate(team: team, order: order, threshold: lowerBound, outcomes: &out)
        }

        private func evaluate(
            team: [Int], order: [Int], threshold: Double?, outcomes out: inout [Outcome]
        ) async -> Double? {
            guard team.count == 3,
                  let battleTeam = makeTeam(team.map { pool[$0] }, movesById: movesById)
            else { return threshold == nil ? 0 : nil }

            let key = Key(a: Int32(team[0]), b: Int32(team[1]), c: Int32(team[2]))
            var entry = Entry()
            if memoEnabled {
                let s = shard(for: key)
                entry = await s.entry(for: key)
            }
            let startKnown = entry.known

            var partial = 0.0
            var remaining = totalWeight
            var pruned = false
            for m in order {
                if Task.isCancelled { pruned = true; break }
                remaining -= metaWeights[m]
                let outcome: Outcome
                if memoEnabled, entry.known & (1 << UInt32(m)) != 0 {
                    outcome = Outcome(rawValue: UInt8((entry.outcomes >> UInt64(2 * m)) & 3)) ?? .loss
                } else if let o = simulate(battleTeam, key: key, meta: m) {
                    outcome = o
                    if memoEnabled {
                        entry.known |= 1 << UInt32(m)
                        entry.outcomes |= UInt64(o.rawValue) << UInt64(2 * m)
                    }
                } else {
                    outcome = .loss   // unbuildable opponent: contributes nothing
                }
                out[m] = outcome
                partial += metaWeights[m] * value(outcome)
                if let threshold, partial + remaining + 1e-9 <= threshold {
                    pruned = true
                    break
                }
            }

            if memoEnabled, entry.known != startKnown {
                let s = shard(for: key)
                await s.merge(entry, for: key)
            }

            if pruned { return nil }
            // Sum in canonical meta order so the result is independent of `order`.
            var total = 0.0
            for m in out.indices { total += metaWeights[m] * value(out[m]) }
            return total
        }
    }

    // MARK: - Helpers

    static func distinct(_ a: Candidate, _ b: Candidate) -> Bool { teamCandidatesDistinct(a, b) }

    /// The 6 orderings of a 3-member team (lead/switch/closer permutations).
    private static func orderPermutations(_ team: [Int]) -> [[Int]] {
        guard team.count == 3 else { return [team] }
        let a = team[0], b = team[1], c = team[2]
        return [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]]
    }

    private static func movesetKey(_ fast: String, _ c1: String, _ c2: String) -> String {
        fast + "|" + [c1, c2].sorted().joined(separator: ",")
    }

    private static func addCandidate(
        entry: RankingEntry,
        r: (species: Pokemon, shadow: Bool),
        fast: String,
        charged: [String],
        cpCap: Int,
        isAlternate: Bool,
        to result: inout [Candidate]
    ) {
        let combatant = MatchupSimulator.Combatant(
            species: r.species, shadow: r.shadow,
            fastMoveId: fast, chargedMoveIds: charged)
        let stats = entry.stats.map {
            BattlePokemon.Stats(atk: $0.atk, def: $0.def, hp: Int($0.hp))
        } ?? MatchupSimulator.optimalStats(for: combatant, cpCap: cpCap)
        guard let stats else { return }
        result.append(Candidate(
            member: TeamMember(
                speciesId: r.species.speciesId,
                fastMoveId: fast, chargedMoveIds: charged,
                shadow: r.shadow),
            speciesName: r.species.speciesName,
            types: r.species.types.filter { $0 != "none" },
            shadow: r.shadow,
            familyId: r.species.family?.id,
            dex: r.species.dex,
            combatant: combatant, stats: stats,
            isMegaEvolution: r.species.isMegaEvolution,
            isAlternateMoveset: isAlternate))
    }

    private static func makeTeam(
        _ members: [Candidate], movesById: [String: Move]
    ) -> [BattlePokemon]? {
        makeBattleTeam(members, movesById: movesById)
    }

}
