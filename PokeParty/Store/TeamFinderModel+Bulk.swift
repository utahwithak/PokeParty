//
//  TeamFinderModel+Bulk.swift
//  PokeParty
//
//  The "Bulk preference" re-rank for suggested teams. Glassy trios (often
//  several shadows) can top a simulated ranking yet be hard to pilot, so the
//  user can tilt any method's list toward bulkier (or glassier) teams. Bulk is
//  the Team Builder's measure — mean effective Def × HP, shadow Def included.
//

import BattleCore
import Foundation

extension TeamFinderModel {

    /// One team member as far as bulk is concerned.
    struct BulkMember {
        let speciesId: String
        let shadow: Bool
    }

    /// The CP cap the shown results were found for.
    private var resultsCPCap: Int { (resultsFormat ?? format).cp }

    /// Mean effective Def × HP of a team at IV-optimal stats, or nil if no
    /// member resolves. Cached per form and CP cap.
    func teamBulk(_ members: [BulkMember], pokemonById: [String: Pokemon]) -> Double? {
        let cpCap = resultsCPCap
        let values = members.compactMap { memberBulk($0, cpCap: cpCap, pokemonById: pokemonById) }
        guard !values.isEmpty else { return nil }
        return values.reduce(0, +) / Double(values.count)
    }

    /// The team's Bulk letter grade against the league goal (same as the Team Builder).
    func teamBulkGrade(_ members: [BulkMember], pokemonById: [String: Pokemon]) -> LetterGrade? {
        teamBulk(members, pokemonById: pokemonById).map {
            LetterGrade.grade(value: $0, goal: TeamAnalyzer.bulkGoal(cpCap: resultsCPCap))
        }
    }

    private func memberBulk(_ m: BulkMember, cpCap: Int, pokemonById: [String: Pokemon]) -> Double? {
        guard let r = Pokemon.resolve(speciesId: m.speciesId, pokemonById: pokemonById) else { return nil }
        let shadow = m.shadow || r.shadow
        let key = "\(cpCap)|\(Pokemon.formKey(speciesId: r.species.speciesId, shadow: shadow))"
        if let cached = bulkCache[key] { return cached }
        let combatant = MatchupSimulator.Combatant(
            species: r.species, shadow: shadow, fastMoveId: "", chargedMoveIds: [])
        guard let stats = MatchupSimulator.optimalStats(for: combatant, cpCap: cpCap) else { return nil }
        let bulk = stats.def * (shadow ? DamageMultiplier.shadowDef : 1) * Double(stats.hp)
        bulkCache[key] = bulk
        return bulk
    }

    /// `teams` re-ranked by `bulkPreference`. Each team's method score and its
    /// bulk are standardized (z-scores) across the list, then combined as
    /// z(score) + preference × z(bulk) — so at ±1 bulk counts as much as the
    /// method's own score, whatever its scale. At 0 the list is unchanged.
    /// `score` is higher-is-better; ties keep the original order.
    func bulkRanked<T>(
        _ teams: [T],
        pokemonById: [String: Pokemon],
        score: (T) -> Double,
        members: (T) -> [BulkMember]
    ) -> [T] {
        let weight = bulkPreference
        guard weight != 0, teams.count > 1 else { return teams }
        let scores = teams.map(score)
        let bulks = teams.map { teamBulk(members($0), pokemonById: pokemonById) }

        func standardizer(_ values: [Double]) -> (Double) -> Double {
            guard !values.isEmpty else { return { _ in 0 } }
            let mean = values.reduce(0, +) / Double(values.count)
            let variance = values.reduce(0) { $0 + ($1 - mean) * ($1 - mean) } / Double(values.count)
            let sd = variance.squareRoot()
            return sd > 0 ? { ($0 - mean) / sd } : { _ in 0 }
        }
        let zScore = standardizer(scores)
        let zBulk = standardizer(bulks.compactMap { $0 })
        // A team whose bulk can't be resolved counts as average bulk.
        let combined = teams.indices.map { i in
            zScore(scores[i]) + weight * (bulks[i].map(zBulk) ?? 0)
        }
        return teams.indices
            .sorted { combined[$0] != combined[$1] ? combined[$0] > combined[$1] : $0 < $1 }
            .map { teams[$0] }
    }

    /// Short label for the slider's current position.
    static func bulkPreferenceLabel(_ value: Double) -> String {
        switch value {
        case ..<(-0.5): return "Glassy"
        case ..<(-0.05): return "Lean glassy"
        case ..<0.05: return "Neutral"
        case ..<0.5: return "Lean bulky"
        default: return "Bulky"
        }
    }
}

extension TeamFinder.RankedTeam.Member {
    var bulkMember: TeamFinderModel.BulkMember { .init(speciesId: member.speciesId, shadow: shadow) }
}

extension TeamOptimizer.OptimizedTeam.Member {
    var bulkMember: TeamFinderModel.BulkMember { .init(speciesId: member.speciesId, shadow: shadow) }
}
