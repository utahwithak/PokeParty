//
//  BattleMove.swift
//  PokeParty
//
//  A move in its battle-ready form, with derived flags and per-battle scratch
//  values. Ported from PvPoke's move objects (GameMaster.js + Pokemon.js).
//

import Foundation

/// Value type — the engine mutates `damage`, `dpe`, `stab`, and
/// `buffApplyMeter` during simulation (written back through the owning
/// BattlePokemon's stored arrays, eliminating ARC overhead).
public nonisolated struct BattleMove: Sendable {
    /// The immutable, string-heavy half of a move. Held by reference so copying
    /// a `BattleMove` (which the engine does constantly) is one retain instead
    /// of one per String/array field.
    public final class Static: Sendable {
        public let moveId: String
        public let name: String
        public let type: String
        public let buffs: [Int]?
        public let buffTarget: String?

        public init(moveId: String, name: String, type: String, buffs: [Int]?, buffTarget: String?) {
            self.moveId = moveId
            self.name = name
            self.type = type
            self.buffs = buffs
            self.buffTarget = buffTarget
        }
    }

    private let shared: Static
    public var moveId: String { shared.moveId }
    public var name: String { shared.name }
    public var type: String { shared.type }
    /// Index of `type` in `TypeChart.allTypes` (-1 if unknown) for flat lookups.
    public let typeIndex: Int
    public let power: Int
    public let energy: Int          // charged-move cost; 0 for fast moves
    public let energyGain: Int      // fast-move energy gained
    public let cooldown: Int        // milliseconds
    public let turns: Int           // duration in 500ms turns (fast moves)

    // Buff effects
    public var buffs: [Int]? { shared.buffs }
    public var buffTarget: String? { shared.buffTarget }
    public let buffApplyChance: Double
    public let selfDebuffing: Bool
    public let selfBuffing: Bool
    public let selfAttackDebuffing: Bool
    public let selfDefenseDebuffing: Bool

    // Per-battle scratch values
    public var stab: Double = 1
    public var damage: Int = 0
    public var dpe: Double = 0      // damage per energy
    public var buffApplyMeter: Double = 0

    /// Damage multiplier for a Mega's "+" move at its mega level (PvPoke's
    /// `MEGA_BONUS`); 1 for every other move.
    public let megaBonus: Double

    /// PvPoke's `DamageMultiplier.MEGA_BONUS`, indexed by `megaLevel - 1`.
    public static let megaBonuses: [Double] = [1, 1.10000002384185791015625, 1.2000000476837158203125, 1.2999999523162841796875]

    public var isFast: Bool { energy == 0 }

    public init(from move: Move, megaLevel: Int = 3) {
        if move.isMegaMove == true {
            megaBonus = Self.megaBonuses[min(max(megaLevel, 1), Self.megaBonuses.count) - 1]
        } else {
            megaBonus = 1
        }
        let lowercasedType = move.type.lowercased()
        typeIndex = TypeChart.index(of: lowercasedType)
        power = move.power
        energy = move.energy
        energyGain = move.energyGain
        // Fast-move turn count: prefer explicit `turns`, else derive from cooldown.
        turns = move.turns ?? max(move.cooldown / 500, 1)
        cooldown = move.cooldown

        let b = move.buffs
        shared = Static(
            moveId: move.moveId, name: move.name, type: lowercasedType,
            buffs: b, buffTarget: move.buffTarget)
        let chance = Double(move.buffApplyChanceValue ?? 0)
        buffApplyChance = chance

        // Derived flags (GameMaster.js logic).
        if let b, move.buffTarget == "self",
           chance >= 0.5, move.moveId != "DRAGON_ASCENT", (b.first ?? 0) < 0 || (b.count > 1 && b[1] < 0) {
            selfDebuffing = true
        } else {
            selfDebuffing = false
        }
        // PvPoke sets these for ANY move carrying a negative attack/defense buff,
        // regardless of target or apply chance (used by move-ordering and shield AI).
        selfAttackDebuffing = (b?.first ?? 0) < 0
        selfDefenseDebuffing = (b?.count ?? 0) > 1 && (b?[1] ?? 0) < 0

        if let b, chance == 1,
           (move.buffTarget == "opponent" || (move.buffTarget == "self" && ((b.first ?? 0) > 0 || (b.count > 1 && b[1] > 0)))) {
            selfBuffing = true
        } else {
            selfBuffing = false
        }

        if b != nil, chance < 1, chance > 0 {
            // Deterministic buff accumulator (PvPoke seeds the meter at the chance).
            buffApplyMeter = chance == 0.5 ? 0 : chance
        }
    }
}
