//
//  ThrowObservation.swift
//  PokeParty
//
//  What a blind player knows at a throw decision (a charged move is affordable and it's free to act), as features
//  for the learned throw policy (`ThrowPolicyNet`): its own Pokémon in full, the opponent as believed (`BlindView`:
//  thrown moves plus the meta's guess, an energy estimate), the counts left on each side. Actions are canonical so
//  move order doesn't matter: hold (fast move), the cheaper charged move, the dearer one.
//

import Foundation

nonisolated enum ThrowObservation {
    enum Action: Int, CaseIterable { case hold = 0, cheap = 1, dear = 2 }

    static let featureNames: [String] = {
        var names = ["my_hp", "my_energy", "my_shields", "my_fast_ko", "my_fast_gain", "my_fast_turns"]
        for m in ["cheap", "dear"] {
            names += ["my_\(m)_cost", "my_\(m)_ready", "my_\(m)_ko", "my_\(m)_dmg_max", "my_\(m)_self_buff",
                      "my_\(m)_self_debuff", "my_\(m)_opp_debuff"]
        }
        names += ["opp_hp", "opp_energy", "opp_shields", "opp_fast_ko", "opp_fast_gain", "opp_fast_turns"]
        for m in ["cheap", "dear"] { names += ["opp_\(m)_cost", "opp_\(m)_ready", "opp_\(m)_ko"] }
        names += ["cmp", "my_others", "opp_others", "my_atk_stage", "my_def_stage", "opp_atk_stage", "opp_def_stage"]
        return names
    }()

    /// The charged-move indices for `cheap` and `dear` (by energy; the same index twice with one move).
    static func slots(_ p: BattlePokemon) -> (cheap: Int, dear: Int)? {
        guard !p.chargedMoves.isEmpty else { return nil }
        let order = p.chargedMoves.indices.sorted {
            (p.chargedMoves[$0].energy, $0) < (p.chargedMoves[$1].energy, $1)
        }
        return (order[0], order[order.count - 1])
    }

    /// Legal actions now: hold always, a charged move when affordable.
    static func legal(_ me: BattlePokemon) -> [Action] {
        guard let s = slots(me) else { return [.hold] }
        var out: [Action] = [.hold]
        if me.chargedMoves[s.cheap].energy <= me.energy { out.append(.cheap) }
        if s.dear != s.cheap, me.chargedMoves[s.dear].energy <= me.energy { out.append(.dear) }
        return out
    }

    /// The charged-move index an action throws (nil: hold).
    static func moveIndex(_ action: Action, _ me: BattlePokemon) -> Int? {
        guard let s = slots(me) else { return nil }
        switch action {
        case .hold: return nil
        case .cheap: return s.cheap
        case .dear: return s.dear
        }
    }

    static func capture(me: BattlePokemon, view: BlindView) -> [Double] {
        let them = view.opponent
        func frac(_ hp: Int, _ max: Int) -> Double { Double(hp) / Double(Swift.max(max, 1)) }
        func ko(_ damage: Int, _ hp: Int) -> Double { min(Double(damage) / Double(Swift.max(hp, 1)), 2) / 2 }
        var x: [Double] = []
        x += [frac(me.hp, me.stats.hp), Double(me.energy) / 100, Double(me.shields) / 2,
              ko(DamageCalculator.damage(me, them, me.fastMove), them.hp),
              Double(me.fastMove.energyGain) / 20, Double(me.fastMove.turns) / 5]
        let mine = slots(me)
        for index in [mine?.cheap, mine?.dear] {
            guard let index else { x += Array(repeating: 0, count: 7); continue }
            let m = me.chargedMoves[index]
            let damage = DamageCalculator.damage(me, them, m)
            let selfBuff = m.buffTarget == "self" && (m.buffs?.contains { $0 > 0 } ?? false)
            let oppDebuff = m.buffTarget == "opponent" && m.buffApplyChance > 0
            x += [Double(m.energy) / 100, m.energy <= me.energy ? 1 : 0, ko(damage, them.hp),
                  frac(damage, them.stats.hp), selfBuff ? m.buffApplyChance : 0, m.selfDebuffing ? 1 : 0,
                  oppDebuff ? m.buffApplyChance : 0]
        }
        x += [frac(them.hp, them.stats.hp), Double(them.energy) / 100, Double(them.shields) / 2,
              ko(DamageCalculator.damage(them, me, them.fastMove), me.hp),
              Double(them.fastMove.energyGain) / 20, Double(them.fastMove.turns) / 5]
        let theirs = slots(them)
        for index in [theirs?.cheap, theirs?.dear] {
            guard let index else { x += [0, 0, 0]; continue }
            let m = them.chargedMoves[index]
            x += [Double(m.energy) / 100, m.energy <= them.energy ? 1 : 0, ko(DamageCalculator.damage(them, me, m), me.hp)]
        }
        let cmp: Double = me.stats.atk > them.stats.atk ? 1 : (me.stats.atk == them.stats.atk ? 0.5 : 0)
        x += [cmp, Double(view.myOthersAlive) / 2, Double(view.opponentOthersAlive) / 2,
              Double(me.statBuffs[0]) / 4, Double(me.statBuffs[1]) / 4,
              Double(them.statBuffs[0]) / 4, Double(them.statBuffs[1]) / 4]
        return x
    }
}

/// The learned throw policy: predicts the final rating of each canonical action from `ThrowObservation` features
/// (trained on rollout values in rl/, `train_throw.py`) and takes the best legal one.
nonisolated struct ThrowPolicyNet: Sendable {
    private let mlp: PolicyMLP

    init(contentsOf url: URL) throws {
        mlp = try PolicyMLP(contentsOf: url, expectedFeatures: ThrowObservation.featureNames)
    }

    /// Predicted value (rating / 1000) per action: hold, cheap, dear.
    func values(_ x: [Double]) -> [Double] { mlp.forward(x) }

    func decide(_ x: [Double], legal: [ThrowObservation.Action]) -> ThrowObservation.Action {
        let v = values(x)
        return legal.max { v[$0.rawValue] < v[$1.rawValue] } ?? .hold
    }
}
