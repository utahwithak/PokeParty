//
//  MatchupSimulator.swift
//  PokeParty
//
//  Bridges the app's data model to the battle engine: builds BattlePokemon from
//  a species + moveset and runs 1v1 matchups for a shield scenario.
//
//  Stat computation (the expensive IV optimization) is separated from battle
//  setup so callers can compute a Pokémon's stats once and reuse them across
//  many battles.
//

import Foundation

public nonisolated enum MatchupSimulator: Sendable {

    /// A combatant specification drawn from the app's data.
    public struct Combatant: Sendable {
        public let species: Pokemon
        public let shadow: Bool
        public let fastMoveId: String
        public let chargedMoveIds: [String]
        /// The player's mega level (1–4); nil uses the species default.
        public var megaLevel: Int? = nil

        public init(
            species: Pokemon,
            shadow: Bool,
            fastMoveId: String,
            chargedMoveIds: [String],
            megaLevel: Int? = nil
        ) {
            self.species = species
            self.shadow = shadow
            self.fastMoveId = fastMoveId
            self.chargedMoveIds = chargedMoveIds
            self.megaLevel = megaLevel
        }
    }

    /// The IV-optimal battle stats for a combatant at a CP cap (compute once).
    /// `levelCap` defaults to the species' own cap (50, or 52 for a super Mega in Master League).
    public static func optimalStats(for c: Combatant, cpCap: Int, levelCap: Double? = nil) -> BattlePokemon.Stats? {
        let levelCap = levelCap ?? c.species.levelCap(megaLevel: c.megaLevel, isBestBuddy: false, cpCap: cpCap)
        let base = c.species.baseStats
        guard let s = IVCalculator.optimalStats(
            baseAtk: base.atk, baseDef: base.def, baseHp: base.hp,
            cpCap: cpCap, levelCap: levelCap
        ) else { return nil }
        return .init(atk: s.atk, def: s.def, hp: s.hp)
    }

    /// Builds a battle-ready Pokémon from precomputed stats (cheap — no IV work).
    /// Each call makes fresh move/state objects, so it's safe to reuse stats.
    public static func makeBattlePokemon(
        _ c: Combatant,
        stats: BattlePokemon.Stats,
        movesById: [String: Move],
        shields: Int,
        startEnergy: Int = 0
    ) -> BattlePokemon? {
        guard let fastMoveData = movesById[c.fastMoveId] else { return nil }
        let chargedData = c.chargedMoveIds.compactMap { movesById[$0] }
        guard !chargedData.isEmpty else { return nil }

        var bp = BattlePokemon(
            speciesId: c.species.speciesId,
            speciesName: c.species.speciesName,
            types: c.species.types,
            shadow: c.shadow,
            hasDisguise: c.species.hasDisguise,
            hasGulpMissile: c.species.hasGulpMissile,
            stats: stats,
            formShift: formShift(for: c.species, stats: stats),
            fastMove: BattleMove(from: fastMoveData),
            chargedMoves: chargedData.map { BattleMove(from: $0, megaLevel: c.megaLevel ?? c.species.megaLevel) }
        )
        bp.startingShields = shields
        bp.startEnergy = startEnergy
        return bp
    }

    /// Minior-style form shift: the same level/IVs behind `stats` re-applied to
    /// the initial and shifted forms' base stats. Nil for species without a
    /// shift, or if `stats` can't be traced back to a level/IV combination.
    private static func formShift(for species: Pokemon, stats: BattlePokemon.Stats) -> BattlePokemon.FormShift? {
        guard let shift = species.hpFormShift else { return nil }
        let own = (atk: species.baseStats.atk, def: species.baseStats.def, hp: species.baseStats.hp)
        let given = (atk: stats.atk, def: stats.def, hp: stats.hp)
        func converted(_ base: Pokemon.BaseStats) -> BattlePokemon.Stats? {
            guard let s = IVCalculator.stats(given, from: own, to: (base.atk, base.def, base.hp)) else { return nil }
            return .init(atk: s.atk, def: s.def, hp: s.hp)
        }
        guard let initial = converted(shift.initialBase), let shifted = converted(shift.shiftedBase) else { return nil }
        return .init(threshold: shift.threshold, animationTime: shift.animationTime,
                     initial: initial, shifted: shifted)
    }

    /// Runs a 1v1 between two prepared sides and returns each side's rating.
    /// `shieldNet` swaps the greedy shield heuristic for the learned policy.
    public static func rate(
        _ a: Combatant, statsA: BattlePokemon.Stats,
        _ b: Combatant, statsB: BattlePokemon.Stats,
        movesById: [String: Move],
        shieldsA: Int, shieldsB: Int,
        startEnergyA: Int = 0, startEnergyB: Int = 0,
        shieldNet: ShieldPolicyNet? = nil
    ) -> (a: Int, b: Int)? {
        guard let pa = makeBattlePokemon(a, stats: statsA, movesById: movesById, shields: shieldsA, startEnergy: startEnergyA),
              let pb = makeBattlePokemon(b, stats: statsB, movesById: movesById, shields: shieldsB, startEnergy: startEnergyB)
        else { return nil }
        let battle = Battle(pa, pb)
        if let shieldNet { battle.useLearnedShieldPolicy(shieldNet) }
        battle.simulate()
        return (battle.battleRating(forIndex: 0), battle.battleRating(forIndex: 1))
    }

    /// Rates two already-built sides. Callers that run many battles against
    /// the same Pokémon (the ranker's N×N matrix, moveset selection) build
    /// each `BattlePokemon` once and reuse it here — `Battle` copies its
    /// inputs and `reset` re-derives all battle state, so reuse is safe.
    public static func rate(
        prepared pa: BattlePokemon, _ pb: BattlePokemon
    ) -> (a: Int, b: Int) {
        let battle = Battle(pa, pb)
        battle.simulate()
        return (battle.battleRating(forIndex: 0), battle.battleRating(forIndex: 1))
    }

    /// Convenience: computes stats then rates (used in one-off simulations).
    public static func rate(
        _ a: Combatant, _ b: Combatant,
        cpCap: Int, movesById: [String: Move],
        shieldsA: Int, shieldsB: Int, levelCap: Double = 50
    ) -> (a: Int, b: Int)? {
        guard let sa = optimalStats(for: a, cpCap: cpCap, levelCap: levelCap),
              let sb = optimalStats(for: b, cpCap: cpCap, levelCap: levelCap)
        else { return nil }
        return rate(a, statsA: sa, b, statsB: sb, movesById: movesById, shieldsA: shieldsA, shieldsB: shieldsB)
    }
}
