//
//  BattleAdvisor.swift
//  PokeParty
//
//  The practice battler's shield and throw calls when the team is known (the
//  Battle HUD), from the tracked state run through the battle engine.
//
//  Throws: while a charged move is ready, the 1v1 on the field is rebuilt —
//  both Pokémon (ours from the team, theirs at the rankings' stats with the
//  opponent model's fast move, energy and fast-move phase), HP from the bars,
//  shields — and `ActionLogic.decideAction` (PvPoke's battle AI) says throw or
//  keep fast-moving. The reason is worked out beside it: lethal, you'd faint
//  first, a bait, or a hold for timing / to build energy.
//
//  Shields: each move they may have thrown is played on both ways (shielded /
//  tanked) by `ShieldSearch`, so a boost that sets up more hits is weighed by
//  what follows, not just its damage. The sim decides when it's clear by
//  `shieldMargin`; when it's close a boost is tanked and anything else goes by
//  `wouldShield`. Lethal is always shielded.
//
//  Which move: the incoming move's name only shows after the decision, so it's
//  inferred — the opponent's charged moves (seen this battle, else the
//  rankings' moveset) that the opponent model says they could afford.
//
//  All candidates agree → that call. They disagree → shield only if one that
//  wants a shield would faint us; otherwise let it through (a cheap move is
//  likelier then — a bait — and the shield is worth more later).
//

import Foundation

nonisolated struct BattleAdvisor: Sendable {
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

    /// A shielded hit must be worth this much more battle rating (0–1000) than tanking it: the 1v1 sim
    /// doesn't value a shield kept for the back line. A guess, not tuned.
    static let shieldMargin = 50

    /// One move they may have thrown: what it does, and the sim's call.
    private struct Verdict {
        var name: String
        var share: Double
        var lethal: Bool
        /// It raises their attack (or drops our defence): tanking it can save the shield for what follows.
        var boosts: Bool
        var shield: Bool
        /// Our battle rating shielding / tanking it (both sides shielding optimally afterwards).
        var ratingShield: Int
        var ratingTake: Int
    }

    func shield(_ c: ShadowBattler.Situation) -> ShadowBattler.ShieldAdvice? {
        if let left = c.myShields, left <= 0 { return .init(shield: false, reason: "no shields left") }
        guard var me = ourPokemon(c), var them = theirPokemon(c) else { return nil }
        me.startingShields = c.myShields ?? 1
        them.startingShields = c.opponentShields ?? 1
        me.startHp = Self.hp(c.myHP, of: me)
        them.startHp = Self.hp(c.opponentHP, of: them)
        me.startEnergy = Int((c.myEnergy ?? 0).rounded())
        them.startEnergy = Int((c.opponentEnergy ?? 0).rounded())
        me.reset(opponent: them)
        them.reset(opponent: me)

        // What they could have thrown: everything known, cut to what the energy allows (if that leaves any).
        let all = them.chargedMoves
        let affordable = c.opponentEnergy.map { energy in all.filter { Double($0.energy) <= energy + 0.5 } } ?? all
        let verdicts = (affordable.isEmpty ? all : affordable).map { verdict(me, them, $0) }
        guard !verdicts.isEmpty else { return nil }

        func share(_ v: Verdict) -> String { "\(v.name) \(Int((v.share * 100).rounded()))%" }
        let shield = verdicts.filter(\.shield), take = verdicts.filter { !$0.shield }
        if take.isEmpty {
            return .init(shield: true, reason: shield.first(where: \.lethal).map { "\($0.name) would faint you" }
                         ?? shield.map(share).joined(separator: " / "))
        }
        if shield.isEmpty {
            // A boost worth tanking: say so (the sim saw what it sets up).
            if let boost = take.first(where: \.boosts) {
                return .init(shield: false, reason: "tank \(share(boost)), save the shield for what follows")
            }
            return .init(shield: false, reason: "take it: " + take.map(share).joined(separator: " / "))
        }
        if let lethal = shield.first(where: \.lethal) {
            return .init(shield: true, reason: "\(lethal.name) would faint you")
        }
        return .init(shield: false, reason: "likely \(take.map(share).joined(separator: " / ")); \(shield.map(\.name).joined(separator: " / ")) would need it")
    }

    /// Plays the matchup on from their throw of `move` both ways — shielded, and taken — with both sides
    /// shielding optimally after (`ShieldSearch`), so a boost (Power-Up Punch, Flame Charge) is weighed by
    /// what it sets up, not just its damage.
    private func verdict(_ me: BattlePokemon, _ them: BattlePokemon, _ move: BattleMove) -> Verdict {
        let damage = DamageCalculator.damage(them, me, move)
        let lethal = damage >= me.hp
        let buffs = move.buffs ?? []
        let certain = move.buffApplyChance >= 1 && buffs.count >= 2
        let boosts = certain && ((move.buffTarget == "self" || move.buffTarget == "both") && buffs[0] > 0
                                 || move.buffTarget == "opponent" && buffs[1] < 0)

        func after(shielded: Bool) -> Int {
            var a = me, b = them
            b.startEnergy = max(0, them.energy - move.energy)
            a.startHp = shielded ? max(1, me.hp - 1) : me.hp - damage
            a.startingShields = me.shields - (shielded ? 1 : 0)
            b.startingShields = them.shields
            a.startStatBuffs = me.statBuffs
            b.startStatBuffs = them.statBuffs
            if certain {
                switch move.buffTarget {
                case "self", "both": b.startStatBuffs = Self.add(b.startStatBuffs, buffs)
                case "opponent": if !shielded { a.startStatBuffs = Self.add(a.startStatBuffs, buffs) }
                default: break
                }
            }
            guard a.startHp > 0 else { return 0 }
            return ShieldSearch.optimalSolution(a, b).ratingA
        }
        let ratingShield = after(shielded: true), ratingTake = after(shielded: false)
        // The sim decides when it's clear either way; close, a boost is tanked (the shield is for what it sets
        // up) and anything else goes by the engine's usual rule (`wouldShield`).
        let gain = ratingShield - ratingTake
        let shield = lethal || gain >= Self.shieldMargin
            || (gain > -Self.shieldMargin && !boosts && ActionLogic.wouldShield(Battle(them, me), them, me, move).value)
        return Verdict(name: move.name, share: Double(damage) / Double(max(1, me.hp)), lethal: lethal, boosts: boosts,
                       shield: shield, ratingShield: ratingShield, ratingTake: ratingTake)
    }

    private static func add(_ a: [Int], _ b: [Int]) -> [Int] {
        [min(max(a[0] + b[0], -4), 4), min(max(a[1] + b[1], -4), 4)]
    }

    func charge(_ c: ShadowBattler.Situation) -> ShadowBattler.ThrowAdvice? {
        guard var me = ourPokemon(c), var them = theirPokemon(c) else { return nil }
        me.startingShields = c.myShields ?? 1
        them.startingShields = c.opponentShields ?? 1
        me.startHp = Self.hp(c.myHP, of: me)
        them.startHp = Self.hp(c.opponentHP, of: them)
        me.startEnergy = Int((c.myEnergy ?? 0).rounded())
        them.startEnergy = Int((c.opponentEnergy ?? 0).rounded())
        me.reset(opponent: them)
        them.reset(opponent: me)
        me.index = 0
        them.index = 1
        // Throw timing (hold until their fast move lands) needs their fast-move phase, which is only
        // assumed so far (`OpponentTracker.fastMoveRemaining`), so it's off until that's measured.
        me.optimizeMoveTiming = false
        // Mid-move, in whole turns: the engine's timing logic works in 500 ms steps.
        them.cooldown = c.opponentCooldown.map { Int(($0 / 0.5).rounded()) * 500 } ?? 0
        let battle = Battle(me, them)

        let action = ActionLogic.decideAction(battle, me, them)
        let move = action.flatMap { a in me.chargedMoves.indices.contains(a.value) ? me.chargedMoves[a.value] : nil }
        guard let move else { return .init(move: nil, reason: holdReason(me, them)) }
        let damage = DamageCalculator.damage(me, them, move)
        let reason: String
        if them.shields == 0, damage >= them.hp {
            reason = "lethal"
        } else if theyKO(me, them) {
            reason = "you'd faint first"
        } else if them.shields > 0, let best = me.bestChargedMove, best.moveId != move.moveId, move.energy < best.energy {
            reason = "bait before \(best.name)"
        } else {
            reason = "\(Int((Double(damage) / Double(max(them.hp, 1)) * 100).rounded()))% of their HP"
        }
        return .init(move: move.name, reason: reason)
    }

    /// Could they faint us before our next fast move lands: a ready charged move through no shield, or fast moves.
    private func theyKO(_ me: BattlePokemon, _ them: BattlePokemon) -> Bool {
        let fast = DamageCalculator.damage(them, me, them.fastMove)
        let hitsBeforeOurs = max(1, Int(ceil(Double(me.fastMove.cooldown) / Double(max(them.fastMove.cooldown, 500)))))
        if fast * hitsBeforeOurs >= me.hp { return true }
        guard me.shields == 0 else { return false }
        return them.chargedMoves.contains { $0.energy <= them.energy && DamageCalculator.damage(them, me, $0) >= me.hp }
    }

    /// Why the engine kept fast-moving with a move ready.
    private func holdReason(_ me: BattlePokemon, _ them: BattlePokemon) -> String {
        let target = ChargeTiming.targetCooldown(pokeFastCooldown: me.fastMove.cooldown, opponentFastCooldown: them.fastMove.cooldown)
        if me.optimizeMoveTiming, target > 0, them.cooldown == 0 || them.cooldown > target {
            // (Off for now: see `charge`.)
            return "timing: throw as their fast move lands"
        }
        if let best = me.bestChargedMove, me.energy < best.energy, them.shields > 0 {
            return "build to \(best.name)"
        }
        if let best = me.bestChargedMove, best.selfDebuffing, me.energy < 100 {
            return "stack energy for \(best.name)"
        }
        return "keep fast-moving"
    }

    private static func hp(_ fraction: Double?, of pokemon: BattlePokemon) -> Int {
        guard let fraction else { return 0 }   // 0 = full
        return max(1, Int((min(max(fraction, 0), 1) * Double(pokemon.stats.hp)).rounded()))
    }

    /// Ours: the member whose charged moves are on the buttons (most in common), else by name.
    private func ourPokemon(_ c: ShadowBattler.Situation) -> BattlePokemon? {
        func overlap(_ m: Member) -> Int {
            m.battler.chargedMoves.filter { move in c.myMoves.contains { EnergyTracker.sameMove($0, move.name) } }.count
        }
        if let best = team.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0 { return best.battler }
        guard let name = c.myName else { return nil }
        let key = OpponentCatalog.key(name)
        return team.first { m in m.names.contains { OpponentCatalog.key($0).hasPrefix(key) || SwitchTracker.matches($0, name) } }?.battler
    }

    /// Theirs at the rankings' stats and moveset, with the believed fast move and the moves seen.
    private func theirPokemon(_ c: ShadowBattler.Situation) -> BattlePokemon? {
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

nonisolated extension ShadowBattler {
    /// Shield and throw calls from `advisor` (the HUD's team).
    mutating func use(_ advisor: BattleAdvisor) {
        shieldAdvisor = { advisor.shield($0) }
        throwAdvisor = { advisor.charge($0) }
    }
}
