//
//  SwitchObservation.swift
//  PokeParty
//
//  RL milestone 2 (switch policy): the decision seam types and observation
//  vector for 3v3 switch decisions — boundary voluntary switches, counterswaps
//  onto a locked opponent, and faint replacements. Captured wherever
//  `ThreeVThreeBattle.switchDecisionHook` is consulted; used to log rollout-
//  teacher training data and to feed the learned policy at inference.
//
//  Revealed-info only: the vector sees our full team state, the opponent's
//  CURRENT mon (species, HP bar, counted energy, shields), and the battle
//  clock. It never consults the opponent's hidden backline.
//

import Foundation

/// What an external policy tells the 3v3 orchestrator to do at a switch
/// decision point.
public nonisolated enum SwitchDecision: Sendable {
    /// Keep the active Pokémon in (invalid for faint replacements).
    case stay
    /// Bring in this team index (must be alive and not the active one).
    case switchTo(Int)
    /// Defer to the built-in heuristics.
    case heuristic
}

/// Timing of a visible fast attack already underway at a segment boundary.
/// Research callers assume animation timing is tracked exactly; no move or damage is included.
public nonisolated struct PendingFastTiming: Codable, Equatable, Sendable {
    public let elapsedTurns: Int
    public let cooldown: Int

    public init(elapsedTurns: Int, cooldown: Int) {
        self.elapsedTurns = elapsedTurns
        self.cooldown = cooldown
    }
}

/// Clock/counter information needed to resume a switch decision without a fresh battle.
public nonisolated struct SwitchTiming: Codable, Equatable, Sendable {
    public let ownCooldown: Int
    public let opponentCooldown: Int
    public let ownFast: PendingFastTiming?
    public let opponentFast: PendingFastTiming?
    public let afterChargedMove: Bool

    public init(ownCooldown: Int, opponentCooldown: Int, ownFast: PendingFastTiming?,
                opponentFast: PendingFastTiming?, afterChargedMove: Bool) {
        self.ownCooldown = ownCooldown
        self.opponentCooldown = opponentCooldown
        self.ownFast = ownFast
        self.opponentFast = opponentFast
        self.afterChargedMove = afterChargedMove
    }
}

/// Everything a switch decision may legitimately look at.
public nonisolated struct SwitchContext: Sendable {
    public let side: Int                  // 0 = team A, 1 = team B
    public let team: [BattlePokemon]      // start* fields carry current state
    public let fainted: Set<Int>
    public let active: Int                // the mon on the field (just fainted if mandatory)
    public let opponent: BattlePokemon    // the opponent's revealed, current mon
    public let teamShields: Int
    public let opponentShields: Int
    public let time: Int                  // battle clock, ms
    public let opponentLocked: Bool       // opponent just switched: on its switch timer
    public let mandatory: Bool            // faint replacement: staying is not an option
    /// The built-in heuristic's choice (team index; nil = stay), when it was worked out — the net learns when
    /// to overrule it rather than rediscovering it from features too thin to rank the matchups.
    public var suggestion: Int?? = nil
    public var timing: SwitchTiming? = nil

    public init(
        side: Int,
        team: [BattlePokemon],
        fainted: Set<Int>,
        active: Int,
        opponent: BattlePokemon,
        teamShields: Int,
        opponentShields: Int,
        time: Int,
        opponentLocked: Bool,
        mandatory: Bool,
        suggestion: Int?? = nil
    ) {
        self.side = side
        self.team = team
        self.fainted = fainted
        self.active = active
        self.opponent = opponent
        self.teamShields = teamShields
        self.opponentShields = opponentShields
        self.time = time
        self.opponentLocked = opponentLocked
        self.mandatory = mandatory
        self.suggestion = suggestion
    }
}

public nonisolated enum SwitchObservation: Sendable {

    /// Canonical action order: 0 = stay, 1 = first alive backup, 2 = second
    /// (alive non-active team indices, ascending). Returns the backup indices.
    public static func backups(_ ctx: SwitchContext) -> [Int] {
        (0..<ctx.team.count).filter { !ctx.fainted.contains($0) && $0 != ctx.active }
    }

    /// Valid canonical actions for this context (stay excluded when mandatory).
    public static func legalActions(_ ctx: SwitchContext) -> [Int] {
        var result = [Int]()
        result.reserveCapacity(3)
        if !ctx.mandatory { result.append(0) }
        let b = backups(ctx)
        for i in b.indices { result.append(i + 1) }
        return result
    }

    /// Maps a canonical action to a `SwitchDecision`.
    public static func decision(for action: Int, _ ctx: SwitchContext) -> SwitchDecision {
        guard action > 0 else { return .stay }
        let b = backups(ctx)
        guard b.indices.contains(action - 1) else { return .heuristic }
        return .switchTo(b[action - 1])
    }

    /// Stable feature order (shared with rl/train_switch.py via metadata).
    /// Slot 0 is the active mon; slots 1–2 the canonical backups (zeroed when
    /// absent). Damage estimates are the largest charged hit each way, normalised
    /// by the target's max HP — a sim-free proxy for matchup quality.
    public static let featureNames: [String] = baseFeatureNames + matchupFeatureNames + ["sugg_stay", "sugg_b1", "sugg_b2"]

    /// Per slot, the fast-move matchup with the opponent the base features miss (they only look at charged hits):
    /// effectiveness each way, and fast damage per turn each way over the target's HP.
    public static let matchupFeatureNames: [String] = (0..<3).flatMap { s in
        ["s\(s)_fast_eff_out", "s\(s)_fast_eff_in", "s\(s)_fast_dpt_out", "s\(s)_fast_dpt_in"]
    }

    /// The state features alone (also the farm net's, `FarmObservation`).
    public static let baseFeatureNames: [String] = {
        var names: [String] = []
        for s in 0..<3 {
            names += ["s\(s)_alive", "s\(s)_hp_frac", "s\(s)_energy",
                      "s\(s)_dmg_out", "s\(s)_dmg_in"]
        }
        names += ["team_shields", "opp_shields", "opp_hp_frac", "opp_energy",
                  "alive_frac", "time_frac", "opp_locked", "mandatory"]
        return names
    }()

    public static var featureCount: Int { featureNames.count }

    public static func capture(_ ctx: SwitchContext) -> [Double] {
        var x = captureBase(ctx)
        let b = backups(ctx)
        for s in 0..<3 {
            let index: Int? = s == 0 ? (ctx.fainted.contains(ctx.active) ? nil : ctx.active) : (s - 1 < b.count ? b[s - 1] : nil)
            guard let index else { x += [0, 0, 0, 0]; continue }
            x += fastMatchup(ctx.team[index], ctx.opponent)
        }
        // The heuristic's choice, one-hot in canonical action order (all zero when not worked out).
        var suggested = [0.0, 0.0, 0.0]
        if let choice = ctx.suggestion {
            if let target = choice {
                if let k = backups(ctx).firstIndex(of: target) { suggested[k + 1] = 1 }
            } else {
                suggested[0] = 1
            }
        }
        x += suggested
        return x
    }

    public static func captureBase(_ ctx: SwitchContext) -> [Double] {
        // Pre-allocate full zeroed buffer — avoids append/resize overhead and
        // eliminates the [0,0,0,0,0] temporary arrays for absent slots.
        var x = [Double](repeating: 0, count: baseFeatureNames.count)
        var i = 0

        fillSlot(&x, into: &i, ctx.team[ctx.active], ctx, alive: !ctx.fainted.contains(ctx.active))
        let b = backups(ctx)
        for s in 0..<2 {
            if s < b.count {
                fillSlot(&x, into: &i, ctx.team[b[s]], ctx, alive: true)
            } else {
                i += 5  // zeros already in place
            }
        }

        let aliveCount = ctx.team.count - ctx.fainted.count
        x[i] = Double(ctx.teamShields) / 2;                                     i += 1
        x[i] = Double(ctx.opponentShields) / 2;                                 i += 1
        x[i] = Double(carriedHp(ctx.opponent)) / Double(ctx.opponent.stats.hp); i += 1
        x[i] = Double(ctx.opponent.startEnergy) / 100;                          i += 1
        x[i] = Double(aliveCount) / 3;                                          i += 1
        x[i] = min(Double(ctx.time) / 240_000, 1);                              i += 1
        x[i] = ctx.opponentLocked ? 1 : 0;                                      i += 1
        x[i] = ctx.mandatory ? 1 : 0
        return x
    }

    /// Fast-move effectiveness each way (÷ 2.56, the most there is) and damage per turn each way over the
    /// target's current HP (capped at 0.25 a turn → 1).
    private static func fastMatchup(_ mon: BattlePokemon, _ opponent: BattlePokemon) -> [Double] {
        let effOut = TypeChart.effectiveness(moveType: mon.fastMove.type, targetTypes: opponent.types)
        let effIn = TypeChart.effectiveness(moveType: opponent.fastMove.type, targetTypes: mon.types)
        let turnsOut = Double(max(mon.fastMove.cooldown / 500, 1)), turnsIn = Double(max(opponent.fastMove.cooldown / 500, 1))
        let dptOut = Double(DamageCalculator.damage(mon, opponent, mon.fastMove)) / turnsOut / Double(carriedHp(opponent))
        let dptIn = Double(DamageCalculator.damage(opponent, mon, opponent.fastMove)) / turnsIn / Double(carriedHp(mon))
        return [effOut / 2.56, effIn / 2.56, min(dptOut / 0.25, 1), min(dptIn / 0.25, 1)]
    }

    private static func fillSlot(_ x: inout [Double], into i: inout Int,
                                  _ mon: BattlePokemon, _ ctx: SwitchContext, alive: Bool) {
        guard alive else { i += 5; return }  // zeros already in place
        let maxHp = Double(mon.stats.hp)
        let oppMaxHp = Double(ctx.opponent.stats.hp)

        // Biggest charged hit each way (any energy — a "matchup shape" signal).
        var dmgOut = 0.0
        for m in mon.chargedMoves {
            dmgOut = max(dmgOut, Double(DamageCalculator.damage(mon, ctx.opponent, m)))
        }
        var dmgIn = 0.0
        for m in ctx.opponent.chargedMoves {
            dmgIn = max(dmgIn, Double(DamageCalculator.damage(ctx.opponent, mon, m)))
        }

        x[i] = 1;                                                i += 1
        x[i] = Double(carriedHp(mon)) / maxHp;                  i += 1
        x[i] = Double(mon.startEnergy) / 100;                   i += 1
        x[i] = min(dmgOut / oppMaxHp, 2) / 2;                   i += 1
        x[i] = min(dmgIn / Double(carriedHp(mon)), 2) / 2;      i += 1
    }

    /// Carried HP between segments (`startHp == 0` = never entered = full).
    private static func carriedHp(_ p: BattlePokemon) -> Int {
        p.startHp > 0 ? min(p.startHp, p.stats.hp) : p.stats.hp
    }
}
