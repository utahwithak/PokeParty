//
//  ThrowRules.swift
//  PokeParty
//
//  When to throw, with what, and when to hold or farm: the battle AI's choice (`ActionLogic`) plus the rules the
//  practice battler learned from recorded battles (KO race, finishers, farming down, undercharging). Shared by the
//  live advisor (`BattleAdvisor.charge`, from what the screen shows) and the blind simulator players (rl/), so both
//  play the same way.
//

import BattleObservation
import BattleCore
import Foundation

nonisolated enum ThrowRules {
    struct Call: Equatable, Sendable {
        /// The charged move to throw, by name; nil: keep fast-moving.
        var move: String?
        var reason: String
        /// The move knocks them out even undercharged: stop the minigame at the first rating (NICE!).
        var undercharge = false
    }

    /// The rules on top of `ActionLogic`, each switchable (for measuring what each is worth in the simulator).
    struct Rules: OptionSet, Sendable {
        let rawValue: Int
        static let cramorant = Rules(rawValue: 1)
        static let farmDown = Rules(rawValue: 2)
        static let koRace = Rules(rawValue: 4)
        static let finisher = Rules(rawValue: 8)
        static let notWorthWaiting = Rules(rawValue: 16)
        static let atCap = Rules(rawValue: 32)
        static let all: Rules = [.cramorant, .farmDown, .koRace, .finisher, .notWorthWaiting, .atCap]
    }

    /// The share of a charged move's damage an undercharged throw (stopped at NICE!) is taken to deal. A guess:
    /// the game doesn't show the multiplier.
    static let underchargeShare = 0.5

    /// The call for `me` against `them` (both reset against each other; `them` as far as it's known — its energy an
    /// estimate, its moves the seen ones filled in from the meta). `opponentEnergyKnown`: their energy is tracked,
    /// not a default (farming down depends on it).
    static func decide(_ battle: Battle, me: BattlePokemon, them: BattlePokemon, opponentEnergyKnown: Bool,
                       rules: Rules = .all) -> Call {
        // Its counter (15% of our max HP + 1) would faint us: farm it down instead of throwing into it — unless
        // they'd knock us out first anyway, when a throw is still better than nothing.
        // (A shield on their side would block the hit and the counter with it.)
        if rules.contains(.cramorant), them.gulpMissileForm != .none, them.shields == 0, Int((0.15 * Double(me.stats.hp)).rounded(.down)) + 1 >= me.hp,
           !theyKO(me, them) {
            return .init(move: nil, reason: "Cramorant's catch would faint you: farm it down")
        }

        // They're nearly out and dry (just threw): fast moves finish them before they reach a charged move, so a
        // throw only wastes energy the next matchup could use. Only with their energy tracked.
        if rules.contains(.farmDown), opponentEnergyKnown, let farm = farmDown(me, them) { return farm }

        let action = ActionLogic.decideAction(battle, me, them)
        let move = action.flatMap { a in me.chargedMoves.indices.contains(a.value) ? me.chargedMoves[a.value] : nil }
        guard let move else {
            // Holding for more energy only pays if we live to spend it: when they'd KO us first (they're
            // farming us down), any ready move now beats the big one never thrown.
            if rules.contains(.koRace), let race = koRace(me, them) { return race }
            if rules.contains(.finisher), let finish = finisherNow(me, them) { return finish }
            if rules.contains(.notWorthWaiting), let better = notWorthWaiting(me, them) { return better }
            if rules.contains(.atCap), let spend = spendAtCap(me, them) { return spend }
            return .init(move: nil, reason: holdReason(me, them))
        }
        let damage = DamageCalculator.damage(me, them, move)
        let reason: String
        if them.shields == 0, damage >= them.hp {
            // Lethal with room to spare: undercharge (see `ThrowAdvice.undercharge`) — but only when they can't
            // answer. With a charged move ready, or one fast move away (a CMP tie, or theirs coming while we're in
            // the minigame), the KO has to be certain: full charge.
            let theyCanThrow = them.chargedMoves.contains { Double($0.energy) <= Double(them.energy + them.fastMove.energyGain) }
            if Double(damage) * underchargeShare >= Double(them.hp), !theyCanThrow {
                return .init(move: move.name, reason: "lethal even undercharged", undercharge: true)
            }
            reason = theyCanThrow ? "lethal — full charge, they can throw" : "lethal"
        } else if theyKO(me, them) {
            reason = "you'd faint first"
        } else if them.shields > 0, let best = me.bestChargedMove, best.moveId != move.moveId, move.energy < best.energy {
            reason = "bait before \(best.name)"
        } else {
            reason = "\(Int((Double(damage) / Double(max(them.hp, 1)) * 100).rounded()))% of their HP"
        }
        return .init(move: move.name, reason: reason)
    }

    /// A pure damage move cannot justify spending more energy for less damage. Keep
    /// status moves untouched: their buffs or debuffs can justify a different choice.
    static func replacingDominatedMove(_ call: Call, me: BattlePokemon, them: BattlePokemon) -> Call {
        guard let name = call.move,
              let selected = me.chargedMoves.first(where: { ObservationTextMatching.sameMove($0.name, name) }),
              selected.buffs?.contains(where: { $0 != 0 }) != true else { return call }
        let damage = DamageCalculator.damage(me, them, selected)
        let alternatives = me.chargedMoves.filter {
            $0.energy < selected.energy && $0.energy <= me.energy
                && $0.buffs?.contains(where: { $0 != 0 }) != true
                && DamageCalculator.damage(me, them, $0) >= damage
        }
        guard let better = alternatives.min(by: { $0.energy < $1.energy }) else { return call }
        return .init(move: better.name,
                     reason: String(localized: "\(better.name) deals at least as much damage for less energy",
                                    comment: "Battle advice: choose the cheaper charged move with equal or greater damage"))
    }

    /// Whether they'd faint us before we reach the move worth holding for (the dearest one, or the best): if so,
    /// the hardest-hitting ready move now. Their KO time: fast moves alone, or (with no shield left) fast moves
    /// up to a charged move that finishes us. Ours: fast moves to that move's energy, plus one move's slack.
    static func koRace(_ me: BattlePokemon, _ them: BattlePokemon) -> Call? {
        let ready = me.chargedMoves.filter { $0.energy <= me.energy }
        guard let now = ready.max(by: { DamageCalculator.damage(me, them, $0) < DamageCalculator.damage(me, them, $1) }),
              let target = me.chargedMoves.filter({ $0.energy > me.energy }).max(by: { $0.energy < $1.energy }),
              me.fastMove.energyGain > 0 else { return nil }
        let ourMoves = ceil(Double(target.energy - me.energy) / Double(me.fastMove.energyGain))
        let ourTime = (ourMoves + 1) * Double(me.fastMove.cooldown) / 1000

        let fast = max(1, DamageCalculator.damage(them, me, them.fastMove))
        let theirMove = Double(max(them.fastMove.cooldown, 500)) / 1000
        var theirTime = ceil(Double(me.hp) / Double(fast)) * theirMove
        if me.shields == 0, them.fastMove.energyGain > 0 {
            for m in them.chargedMoves {
                let needed = max(0, ceil(Double(m.energy - them.energy) / Double(them.fastMove.energyGain)))
                if Double(fast) * needed + Double(DamageCalculator.damage(them, me, m)) >= Double(me.hp) {
                    theirTime = min(theirTime, needed * theirMove)
                }
            }
        }
        guard theirTime <= ourTime else { return nil }
        return .init(move: now.name, reason: "you'd faint before \(target.name) (~\(Int(theirTime.rounded()))s vs \(Int(ourTime.rounded()))s)")
    }

    /// A learned hold must not erase a reachable throw just before a faint. Use only the believed opponent,
    /// and allow a safe fast-move finish; `decisionDelay` reserves time for the live reader and tap.
    static func urgentThrow(_ me: BattlePokemon, _ them: BattlePokemon, decisionDelay: Double = 0) -> Call? {
        let ready = me.chargedMoves.filter { $0.energy <= me.energy }
        guard !ready.isEmpty else { return nil }
        // A charged hit into Gulp Missile can itself faint us. Keep the existing catch rule in charge.
        if them.gulpMissileForm != .none, them.shields == 0,
           Int((0.15 * Double(me.stats.hp)).rounded(.down)) + 1 >= me.hp { return nil }
        if let farm = farmDown(me, them), farm.move == nil { return nil }
        if let race = koRace(me, them) { return race }
        if let finish = finisherNow(me, them) { return finish }

        let theirFast = max(1, DamageCalculator.damage(them, me, them.fastMove))
        let theirTurn = Double(max(them.fastMove.cooldown, 500)) / 1000
        var faintIn = ceil(Double(me.hp) / Double(theirFast)) * theirTurn
        if me.shields == 0, them.fastMove.energyGain > 0 {
            for move in them.chargedMoves {
                let hits = max(0, ceil(Double(move.energy - them.energy) / Double(them.fastMove.energyGain)))
                if hits * Double(theirFast) + Double(DamageCalculator.damage(them, me, move)) >= Double(me.hp) {
                    faintIn = min(faintIn, hits * theirTurn)
                }
            }
        }
        let nextDecision = Double(max(me.fastMove.cooldown, 500)) / 1000 + max(0, decisionDelay)
        guard faintIn <= nextDecision else { return nil }
        let fastDamage = DamageCalculator.damage(me, them, me.fastMove)
        if fastDamage > 0 {
            let finishIn = ceil(Double(them.hp) / Double(fastDamage)) * Double(max(me.fastMove.cooldown, 500)) / 1000
            if finishIn < faintIn { return nil }
        }
        let lethal = ready.filter { DamageCalculator.damage(me, them, $0) >= them.hp }
            .min { $0.energy < $1.energy }
        let strongest = ready.max { DamageCalculator.damage(me, them, $0) < DamageCalculator.damage(me, them, $1) }
        guard let move = lethal ?? strongest else { return nil }
        return .init(move: move.name, reason: "spend before fainting — another fast move risks losing the throw")
    }

    /// Farm them down instead of throwing: our fast moves knock them out with a fast move to spare before
    /// their fast moves reach their cheapest charged move, and theirs can't knock us out meanwhile.
    static func farmDown(_ me: BattlePokemon, _ them: BattlePokemon) -> Call? {
        let ourFast = DamageCalculator.damage(me, them, me.fastMove)
        guard ourFast > 0, me.fastMove.cooldown > 0, them.fastMove.energyGain > 0,
              me.chargedMoves.contains(where: { $0.energy <= me.energy }),
              let cheapest = them.chargedMoves.min(by: { $0.energy < $1.energy }) else { return nil }
        let ours = Double(me.fastMove.cooldown) / 1000, theirs = Double(max(them.fastMove.cooldown, 500)) / 1000
        let koTime = ceil(Double(them.hp) / Double(ourFast)) * ours
        let throwTime = ceil(Double(max(0, cheapest.energy - them.energy)) / Double(them.fastMove.energyGain)) * theirs
        guard throwTime > koTime + ours else { return nil }
        let theirFast = DamageCalculator.damage(them, me, them.fastMove)
        guard Double(theirFast) * ceil(koTime / theirs) < Double(me.hp) else { return nil }
        return .init(move: nil, reason: "farm down: fast moves KO in ~\(Int(koTime.rounded()))s, before \(cheapest.name) (~\(Int(throwTime.rounded()))s)")
    }

    /// A ready move that faints them unless they shield, while they can throw now (or after one fast move): throw
    /// it — it KOs or takes a shield, where holding for a bigger one hands them their throw first (Lapras holding
    /// for Ice Beam with Sparkling Aria up while a low Gourgeist threw Seed Bomb). The cheapest such move.
    static func finisherNow(_ me: BattlePokemon, _ them: BattlePokemon) -> Call? {
        let theyCanThrow = them.chargedMoves.contains { $0.energy <= them.energy + them.fastMove.energyGain }
        guard theyCanThrow, let move = me.chargedMoves
            .filter({ $0.energy <= me.energy && DamageCalculator.damage(me, them, $0) >= them.hp })
            .min(by: { $0.energy < $1.energy }) else { return nil }
        return .init(move: move.name, reason: them.shields > 0 ? "KOs or takes a shield — they can throw" : "lethal — they can throw")
    }

    /// Holding a ready move for a dearer one that does less damage per energy against this opponent (Blastoise
    /// waiting on Skull Bash with Hydro Cannon up) only gives them time: throw the ready one. Not when a bait is
    /// the point — a cheaper ready move while they have shields and the dearer one is the nuke stays a hold.
    static func notWorthWaiting(_ me: BattlePokemon, _ them: BattlePokemon) -> Call? {
        func dpe(_ m: BattleMove) -> Double { Double(DamageCalculator.damage(me, them, m)) / Double(max(m.energy, 1)) }
        let ready = me.chargedMoves.filter { $0.energy <= me.energy }
        guard let best = ready.max(by: { dpe($0) < dpe($1) }),
              let waiting = me.chargedMoves.filter({ $0.energy > me.energy }).max(by: { $0.energy < $1.energy }),
              dpe(best) >= dpe(waiting) else { return nil }
        return .init(move: best.name, reason: "\(best.name) hits harder per energy than \(waiting.name)")
    }

    /// Whether the next fast move would push energy past the cap (100): holding then throws energy away.
    static func atCap(_ me: BattlePokemon) -> Bool {
        me.fastMove.energyGain > 0 && me.energy + me.fastMove.energyGain > BattlePokemon.maxEnergy
            && me.chargedMoves.contains { $0.energy <= me.energy }
    }

    /// At the cap a hold only wastes the fast moves' energy (live 2026-11-24 Crustle sat at 100 for seconds,
    /// neither damaging nor burning the switch clock): throw. The cheaper move first while they have shields and
    /// the dearer one stays affordable after it (a bait that keeps the nuke); else the hardest-hitting ready move.
    /// Farming down and Cramorant's catch (checked before this) are the only holds left at the cap.
    static func spendAtCap(_ me: BattlePokemon, _ them: BattlePokemon) -> Call? {
        guard atCap(me) else { return nil }
        let ready = me.chargedMoves.filter { $0.energy <= me.energy }
        if them.shields > 0, let cheap = ready.min(by: { $0.energy < $1.energy }),
           let dear = me.chargedMoves.max(by: { $0.energy < $1.energy }), dear.moveId != cheap.moveId,
           me.energy - cheap.energy >= dear.energy {
            return .init(move: cheap.name, reason: "full energy: bait with \(cheap.name), \(dear.name) still banked")
        }
        guard let best = ready.max(by: { DamageCalculator.damage(me, them, $0) < DamageCalculator.damage(me, them, $1) }) else { return nil }
        return .init(move: best.name, reason: "full energy: holding wastes fast moves")
    }

    /// Could they faint us before our next fast move lands: a ready charged move through no shield, or fast moves.
    static func theyKO(_ me: BattlePokemon, _ them: BattlePokemon) -> Bool {
        let fast = DamageCalculator.damage(them, me, them.fastMove)
        let hitsBeforeOurs = max(1, Int(ceil(Double(me.fastMove.cooldown) / Double(max(them.fastMove.cooldown, 500)))))
        if fast * hitsBeforeOurs >= me.hp { return true }
        guard me.shields == 0 else { return false }
        return them.chargedMoves.contains { $0.energy <= them.energy && DamageCalculator.damage(them, me, $0) >= me.hp }
    }

    /// Why the engine kept fast-moving with a move ready.
    static func holdReason(_ me: BattlePokemon, _ them: BattlePokemon) -> String {
        let target = ChargeTiming.targetCooldown(pokeFastCooldown: me.fastMove.cooldown, opponentFastCooldown: them.fastMove.cooldown)
        if me.optimizeMoveTiming, target > 0, them.cooldown == 0 || them.cooldown > target {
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
}
