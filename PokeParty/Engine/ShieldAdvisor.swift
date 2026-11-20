//
//  ShieldAdvisor.swift
//  PokeParty
//
//  The practice battler's shield call when the team is known (the Battle HUD):
//  the incoming move's name only shows after the decision, so it's inferred —
//  the opponent's charged moves (seen this battle, else the rankings' moveset)
//  that the opponent model says they could afford — and each candidate goes
//  through `ThrowAlert.incoming` (lethal, or the engine's `wouldShield`).
//
//  All candidates agree → that call. They disagree → shield only if one that
//  wants a shield would faint us; otherwise let it through (a cheap move is
//  likelier then — a bait — and the shield is worth more later).
//

import Foundation

nonisolated struct ShieldAdvisor: Sendable {
    private struct Member: Sendable {
        var battler: BattlePokemon
        var names: [String]
    }

    private let team: [Member]
    private let pokemonByName: [String: Pokemon]
    private let entries: [String: RankingEntry]
    private let moves: [String: Move]
    private let moveIdsByName: [String: String]
    private let cpCap: Int

    /// `team` already built for battle (`TeamBuilderModel.buildTeam`), with each one's species name.
    init(team: [(battler: BattlePokemon, speciesName: String)], pokemon: [Pokemon], rankings: [RankingEntry],
         moves: [Move], cpCap: Int) {
        self.team = team.map { Member(battler: $0.battler, names: [$0.speciesName]) }
        pokemonByName = Dictionary(pokemon.filter { !$0.isShadow }.map { (OpponentCatalog.key($0.speciesName), $0) },
                                   uniquingKeysWith: { a, _ in a })
        entries = Dictionary(rankings.map { ($0.speciesId, $0) }, uniquingKeysWith: { a, _ in a })
        self.moves = Dictionary(moves.map { ($0.moveId, $0) }, uniquingKeysWith: { a, _ in a })
        moveIdsByName = Dictionary(moves.map { (EnergyTracker.key($0.name), $0.moveId) }, uniquingKeysWith: { a, _ in a })
        self.cpCap = cpCap
    }

    func advise(_ c: ShadowBattler.ShieldContext) -> ShadowBattler.ShieldAdvice? {
        if let left = c.myShields, left <= 0 { return .init(shield: false, reason: "no shields left") }
        guard let defender = ourPokemon(c), let attacker = theirPokemon(c) else { return nil }

        // What they could have thrown: everything known, cut to what the energy allows (if that leaves any).
        let all = attacker.chargedMoves
        let affordable = c.opponentEnergy.map { energy in all.filter { Double($0.energy) <= energy + 0.5 } } ?? all
        let candidates = affordable.isEmpty ? all : affordable
        let alerts = candidates.compactMap { move in
            ThrowAlert.incoming(moveId: move.moveId, attacker: attacker, defender: defender,
                                defenderShields: c.myShields ?? 1, attackerShields: c.opponentShields ?? 1,
                                defenderHP: c.myHP, attackerHP: c.opponentHP)
        }
        guard !alerts.isEmpty else { return nil }
        func share(_ a: ThrowAlert.Incoming) -> String { "\(a.moveName) \(Int((a.damageShare * 100).rounded()))%" }
        let shield = alerts.filter { $0.call == .shield }, take = alerts.filter { $0.call == .takeIt }
        if take.isEmpty {
            let lethal = shield.first { $0.lethal }
            return .init(shield: true, reason: lethal.map { "\($0.moveName) would faint you" }
                         ?? shield.map(share).joined(separator: " / "))
        }
        if shield.isEmpty {
            return .init(shield: false, reason: "take it: " + take.map(share).joined(separator: " / "))
        }
        if let lethal = shield.first(where: { $0.lethal }) {
            return .init(shield: true, reason: "\(lethal.moveName) would faint you")
        }
        return .init(shield: false, reason: "likely \(take.map(share).joined(separator: " / ")); \(shield.map(\.moveName).joined(separator: " / ")) would need it")
    }

    /// Ours: the member whose charged moves are on the buttons (most in common), else by name.
    private func ourPokemon(_ c: ShadowBattler.ShieldContext) -> BattlePokemon? {
        func overlap(_ m: Member) -> Int {
            m.battler.chargedMoves.filter { move in c.myMoves.contains { EnergyTracker.sameMove($0, move.name) } }.count
        }
        if let best = team.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0 { return best.battler }
        guard let name = c.myName else { return nil }
        let key = OpponentCatalog.key(name)
        return team.first { m in m.names.contains { OpponentCatalog.key($0).hasPrefix(key) || SwitchTracker.matches($0, name) } }?.battler
    }

    /// Theirs at the rankings' stats and moveset, with the believed fast move and the moves seen.
    private func theirPokemon(_ c: ShadowBattler.ShieldContext) -> BattlePokemon? {
        let key = OpponentCatalog.key(c.opponent)
        // Forms show without theirs ("Gourgeist" is "Gourgeist (Average)"): a ranked one starting with the name.
        guard let species = pokemonByName[key]
                ?? pokemonByName.first(where: { SwitchTracker.matches($0.key, key) })?.value
                ?? pokemonByName.filter({ key.count >= 4 && $0.key.hasPrefix(key) })
                    .min(by: { (entries[$0.value.speciesId] == nil ? 1 : 0, $0.key.count) < (entries[$1.value.speciesId] == nil ? 1 : 0, $1.key.count) })?.value
        else { return nil }
        let entry = entries[species.speciesId]
        let fast = c.opponentFastMove.flatMap { moveIdsByName[EnergyTracker.key($0)] }
            ?? entry?.moveset.first ?? species.fastMoves.first
        let seen = c.opponentSeenMoves.compactMap { name in
            species.chargedMoves.first { id in moves[id].map { EnergyTracker.sameMove($0.name, name) } ?? false }
        }
        var charged = seen
        for id in entry.map({ Array($0.moveset.dropFirst()) }) ?? Array(species.chargedMoves.prefix(2)) where !charged.contains(id) {
            charged.append(id)
        }
        guard let fast else { return nil }
        let combatant = MatchupSimulator.Combatant(species: species, shadow: false, fastMoveId: fast, chargedMoveIds: charged)
        let stats = entry?.stats.map { BattlePokemon.Stats(atk: $0.atk, def: $0.def, hp: Int($0.hp)) }
            ?? MatchupSimulator.optimalStats(for: combatant, cpCap: cpCap)
        guard let stats else { return nil }
        return MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: moves, shields: c.opponentShields ?? 1)
    }
}
