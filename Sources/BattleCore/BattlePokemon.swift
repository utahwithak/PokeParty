//
//  BattlePokemon.swift
//  PokeParty
//
//  Mutable battle state for one Pokémon, ported from PvPoke's Pokemon.js
//  battle methods (stats, buffs, move initialization & selection).
//

import Foundation

public nonisolated struct BattlePokemon: Sendable {
    /// The game's energy cap, shared by simulation and screen-based trackers.
    public static let maxEnergy = 100

    /// The immutable per-species data, held by reference so copying a
    /// `BattlePokemon` (hot in the AI/battle loops) is one retain rather than
    /// one per String/array field.
    public final class Profile: Sendable {
        public let speciesId: String
        public let speciesName: String
        public let types: [String]
        /// Indices of `types` in `TypeChart.allTypes` (excluding "none").
        public let typeIndices: [Int]
        /// Effectiveness of each attacking type against this Pokémon, indexed
        /// by `TypeChart.allTypes` position.
        public let typeEffectiveness: [Double]

        public init(speciesId: String, speciesName: String, types: [String]) {
            self.speciesId = speciesId
            self.speciesName = speciesName
            let lowered = types.map { $0.lowercased() }
            self.types = lowered
            let indices = lowered.map(TypeChart.index(of:)).filter { $0 >= 0 }
            self.typeIndices = indices
            let n = TypeChart.allTypes.count
            var cache = [Double](repeating: 1, count: n)
            for a in 0..<n {
                for d in indices { cache[a] *= TypeChart.matrix[a * n + d] }
            }
            self.typeEffectiveness = cache
        }
    }

    private let profile: Profile
    public var speciesId: String { profile.speciesId }
    public var speciesName: String { profile.speciesName }
    public var types: [String] { profile.types }
    public var typeIndices: [Int] { profile.typeIndices }
    public let shadow: Bool
    /// Has Mimikyu's Disguise (blocks one charged move).
    public let hasDisguise: Bool
    /// Whether the Disguise is still up this battle.
    public var disguiseActive: Bool = false
    /// Has Cramorant's Gulp Missile.
    public let hasGulpMissile: Bool
    /// Which prey Cramorant is currently holding (set by using Surf/Dive,
    /// cleared after firing a counterattack or when the 3v3 orchestrator
    /// starts a fresh segment — Gulp Missile's form resets on switch-out).
    public enum GulpMissileForm: Sendable { case none, gulping, gorging }
    public var gulpMissileForm: GulpMissileForm = .none
    /// Gulp Missile form carried into the next `reset()` — like `startHp`/
    /// `startStatBuffs`, this only changes on switch-out, not on every
    /// segment boundary the 3v3 orchestrator plays through.
    public var startGulpMissileForm: GulpMissileForm = .none

    // Permanent stats (effective at the chosen level/IVs).
    public struct Stats: Hashable, Sendable {
        public var atk: Double
        public var def: Double
        public var hp: Int

        public init(atk: Double, def: Double, hp: Int) {
            self.atk = atk
            self.def = def
            self.hp = hp
        }
    }
    /// Current effective stats — changes only through a form shift.
    public private(set) var stats: Stats

    /// An HP-triggered form shift (Minior's Shields Down): the Pokémon starts
    /// in the `initial` form and swaps to `shifted` once HP falls below
    /// `threshold` of max. HP is identical in both forms.
    public final class FormShift: Sendable {
        public let threshold: Double
        /// Battle-clock time (ms) the transformation adds.
        public let animationTime: Int
        public let initial: Stats
        public let shifted: Stats

        public init(threshold: Double, animationTime: Int, initial: Stats, shifted: Stats) {
            self.threshold = threshold
            self.animationTime = animationTime
            self.initial = initial
            self.shifted = shifted
        }
    }
    public let formShift: FormShift?
    /// Whether the shift has happened this battle.
    public private(set) var formShifted = false
    /// Form carried into the next `reset()` — PvPoke's `resetOnSwitch: false`,
    /// so a shifted Minior stays Core for the rest of the match.
    public var startFormShifted = false

    // Moves — var so the engine can update scratch fields (damage, stab, dpe,
    // buffApplyMeter) in-place without allocating new objects.
    public var fastMove: BattleMove
    /// All selected charged moves, in moveset order (the canonical index list).
    public var chargedMoves: [BattleMove]
    /// Charged moves sorted/reordered for AI use (value copies of chargedMoves).
    public private(set) var activeChargedMoves: [BattleMove] = []
    public private(set) var fastestChargedMove: BattleMove?
    public private(set) var bestChargedMove: BattleMove?

    // Mutable battle state
    public var hp: Int = 0
    public var energy: Int = 0
    public var shields: Int = 0
    public var startingShields: Int = 0
    public var startEnergy: Int = 0
    /// Starting HP for the next `reset()`. 0 means "full HP" (the normal 1v1 case);
    /// the 3v3 orchestrator sets this to carry a Pokémon's remaining HP across
    /// battle segments when it stays in after an opponent faints.
    public var startHp: Int = 0
    public var statBuffs: [Int] = [0, 0]
    public var startStatBuffs: [Int] = [0, 0]
    /// Whether the Disguise was already busted in an earlier 3v3 segment — it
    /// blocks only one charged move per MATCH, not per 1v1 segment.
    public var startDisguiseConsumed = false
    public var cooldown: Int = 0           // ms remaining on fast-move
    public var hasActed: Bool = false
    public var index: Int = 0
    public var priority: Int = 0
    public enum FaintSource: Sendable { case none, fast, charged }
    public var faintSource: FaintSource = .none

    // AI behavior flags
    public var baitShields: Int = 1        // 0 none, 1 selective, 2 always
    public var optimizeMoveTiming: Bool = true
    public var farmEnergy: Bool = false
    public let shadowAtkMult: Double
    public let shadowDefMult: Double

    public init(speciesId: String, speciesName: String, types: [String], shadow: Bool,
         hasDisguise: Bool = false, hasGulpMissile: Bool = false,
         stats: Stats, formShift: FormShift? = nil,
         fastMove: BattleMove, chargedMoves: [BattleMove]) {
        self.profile = Profile(speciesId: speciesId, speciesName: speciesName, types: types)
        self.shadow = shadow
        self.hasDisguise = hasDisguise
        self.hasGulpMissile = hasGulpMissile
        self.formShift = formShift
        self.stats = formShift?.initial ?? stats
        self.fastMove = fastMove
        self.chargedMoves = chargedMoves
        self.shadowAtkMult = shadow ? DamageMultiplier.shadowAtk : 1
        self.shadowDefMult = shadow ? DamageMultiplier.shadowDef : 1
    }

    // MARK: - Type effectiveness (as defender)

    /// Effectiveness of an attacking type (`TypeChart.allTypes` index) against
    /// this Pokémon; -1 (unknown type) is neutral.
    public func typeEffectiveness(forTypeIndex index: Int) -> Double {
        index >= 0 ? profile.typeEffectiveness[index] : 1
    }

    // MARK: - Stats & buffs

    private static let buffDivisor = 4.0

    public func getStatBuffMultiplier(_ index: Int, useStart: Bool = false) -> Double {
        let source = useStart ? startStatBuffs : statBuffs
        let stage = source[index]
        if stage > 0 {
            return (Self.buffDivisor + Double(stage)) / Self.buffDivisor
        } else {
            return Self.buffDivisor / (Self.buffDivisor - Double(stage))
        }
    }

    public func getEffectiveStat(_ index: Int, useStart: Bool = false) -> Double {
        var multiplier = getStatBuffMultiplier(index, useStart: useStart)
        if shadow {
            multiplier *= (index == 0) ? shadowAtkMult : shadowDefMult
        }
        return (index == 0 ? stats.atk : stats.def) * multiplier
    }

    public mutating func applyStatBuffs(_ buffs: [Int]) {
        for i in 0..<min(buffs.count, statBuffs.count) {
            statBuffs[i] = min(max(statBuffs[i] + buffs[i], -4), 4)
        }
    }

    private func stab(for move: BattleMove) -> Double {
        typeIndices.contains(move.typeIndex) ? DamageMultiplier.stab : 1
    }

    // MARK: - Move boost helper

    /// A guaranteed self-buffing charged move, used to "force throw" when farming.
    public func getBoostMove() -> BattleMove? {
        chargedMoves.first { $0.buffApplyChance >= 0.5 && $0.selfBuffing && !$0.selfDebuffing }
    }

    /// Returns the index in `chargedMoves` that matches `move` by moveId.
    public func chargedMoveIndex(_ move: BattleMove) -> Int {
        chargedMoves.firstIndex(where: { $0.moveId == move.moveId }) ?? 0
    }

    // MARK: - Reset & move initialization

    /// Resets battle state from the start* fields and initializes move scratch
    /// values against `opponent`. Call before each 1v1 segment.
    public mutating func reset(opponent: BattlePokemon) {
        applyStartForm()
        hp = startHp > 0 ? min(startHp, stats.hp) : stats.hp
        energy = startEnergy
        shields = startingShields
        statBuffs = startStatBuffs
        cooldown = 0
        hasActed = false
        faintSource = .none
        disguiseActive = hasDisguise && !startDisguiseConsumed
        gulpMissileForm = startGulpMissileForm
        // Reset probabilistic buff meters so ShieldSearch reruns are deterministic.
        for i in chargedMoves.indices
            where chargedMoves[i].buffApplyChance > 0 && chargedMoves[i].buffApplyChance < 1 {
            chargedMoves[i].buffApplyMeter =
                chargedMoves[i].buffApplyChance == 0.5 ? 0 : chargedMoves[i].buffApplyChance
        }
        if fastMove.buffApplyChance > 0 && fastMove.buffApplyChance < 1 {
            fastMove.buffApplyMeter = fastMove.buffApplyChance == 0.5 ? 0 : fastMove.buffApplyChance
        }
        resetMoves(opponent: opponent)
    }

    // Static so callers can pass an immutable snapshot of `self` as `attacker`,
    // avoiding Swift's exclusivity conflict when writing back to self's move arrays.
    private static func initializeMove(_ move: BattleMove, attacker: BattlePokemon, opponent: BattlePokemon) -> BattleMove {
        var m = move
        m.stab = attacker.stab(for: m)
        m.damage = DamageCalculator.damage(attacker, opponent, m)
        guard m.energy > 0 else { return m }
        m.dpe = Double(m.damage) / Double(m.energy)

        // Factor a rough buff value into DPE for move-selection purposes.
        if let buffs = m.buffs {
            var buffEffect = 0.0
            if m.buffTarget == "self", buffs.first ?? 0 > 0 {
                buffEffect = Double(buffs[0]) * (80.0 / Double(m.energy))
            } else if m.buffTarget == "opponent", buffs.count > 1, buffs[1] < 0 {
                buffEffect = Double(abs(buffs[1])) * (80.0 / Double(m.energy))
            }
            if buffEffect > 0 {
                let multiplier = (buffDivisor + buffEffect * m.buffApplyChance) / buffDivisor
                m.dpe *= multiplier
            }
        }
        return m
    }

    /// Puts a form-shifting Pokémon into its carried-over starting form. The
    /// battle calls this on both sides before either `reset(opponent:)`, so
    /// each side's move damage is computed against the opponent's real stats.
    public mutating func applyStartForm() {
        guard let formShift else { return }
        formShifted = startFormShifted
        stats = formShifted ? formShift.shifted : formShift.initial
    }

    /// Whether HP has just fallen below the form-shift threshold.
    public var shouldShiftForm: Bool {
        guard let formShift, !formShifted, hp > 0 else { return false }
        return Double(hp) / Double(stats.hp) < formShift.threshold
    }

    /// Swaps to the shifted form and recomputes move damage/DPE against
    /// `opponent` with the new Attack/Defense.
    public mutating func shiftForm(opponent: BattlePokemon) {
        guard let formShift, !formShifted else { return }
        formShifted = true
        stats = formShift.shifted
        resetMoves(opponent: opponent)
    }

    /// Recomputes move damage/DPE after the opponent's stats changed.
    public mutating func refreshMoves(opponent: BattlePokemon) {
        resetMoves(opponent: opponent)
    }

    private mutating func resetMoves(opponent: BattlePokemon) {
        // Snapshot self so initializeMove reads attacker state without conflicting
        // with the writes back to fastMove and chargedMoves[i].
        let attacker = self
        fastMove = Self.initializeMove(fastMove, attacker: attacker, opponent: opponent)
        for i in chargedMoves.indices {
            chargedMoves[i] = Self.initializeMove(chargedMoves[i], attacker: attacker, opponent: opponent)
        }

        activeChargedMoves = chargedMoves.sorted { $0.energy < $1.energy }
        guard !activeChargedMoves.isEmpty else { bestChargedMove = nil; fastestChargedMove = nil; return }
        fastestChargedMove = activeChargedMoves[0]

        if activeChargedMoves.count > 1 {
            reorderActiveChargedMoves()
        }

        // Best charged move = highest DPE with PvPoke's preference rules.
        var best = activeChargedMoves[0]
        for m in activeChargedMoves {
            if (m.dpe - best.dpe > 0.03 && m.moveId != "SUPER_POWER") || (m.dpe - best.dpe > 0.3) {
                if !best.selfBuffing || (best.selfBuffing && m.dpe - best.dpe > 0.3) {
                    best = m
                }
            }
            if abs(m.dpe - best.dpe) < 0.03, best.buffs != nil, m.buffs != nil,
               m.buffApplyChance > best.buffApplyChance, !m.selfDebuffing {
                best = m
            }
        }
        bestChargedMove = best
    }

    /// Port of Pokemon.js move-ordering heuristics (which move is the "bait").
    private mutating func reorderActiveChargedMoves() {
        let a0 = activeChargedMoves[0]
        let a1 = activeChargedMoves[1]

        if a1.energy == a0.energy, !a1.selfDebuffing {
            if a1.buffs != nil || a1.damage > a0.damage {
                activeChargedMoves.append(activeChargedMoves.removeFirst())
                reorderTail()
                return
            }
        }
        reorderTail()
    }

    private mutating func reorderTail() {
        guard activeChargedMoves.count > 1 else { return }
        let a0 = activeChargedMoves[0]
        let a1 = activeChargedMoves[1]

        if a1.energy == a0.energy, a0.buffs != nil, a1.buffs != nil, !a1.selfDebuffing,
           a1.buffApplyChance > a0.buffApplyChance {
            activeChargedMoves.append(activeChargedMoves.removeFirst())
        }

        let b0 = activeChargedMoves[0], b1 = activeChargedMoves[1]
        if b1.energy - b0.energy <= 10, !b1.selfDebuffing,
           b1.selfBuffing, b0.dpe - b1.dpe < 0.3 {
            activeChargedMoves.append(activeChargedMoves.removeFirst())
        }

        let c0 = activeChargedMoves[0], c1 = activeChargedMoves[1]
        if c1.energy - c0.energy <= 10, c0.selfAttackDebuffing, !c1.selfDebuffing {
            activeChargedMoves.append(activeChargedMoves.removeFirst())
        }

        let d0 = activeChargedMoves[0], d1 = activeChargedMoves[1]
        if d1.energy - d0.energy <= 10, d0.selfDebuffing, d0.energy > 50, !d1.selfDebuffing {
            activeChargedMoves.append(activeChargedMoves.removeFirst())
        }

        let e0 = activeChargedMoves[0], e1 = activeChargedMoves[1]
        if e1.energy - e0.energy <= 5, e1.selfBuffing {
            activeChargedMoves.append(activeChargedMoves.removeFirst())
        }
    }
}
