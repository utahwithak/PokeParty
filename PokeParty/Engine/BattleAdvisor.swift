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
    /// Our team's species names, for matching the battle's names to the party screen's nicknames.
    var teamNames: [String] { team.map { $0.names[0] } }
    private let pokemonByName: [String: Pokemon]
    private let entries: [String: RankingEntry]
    private let moves: [String: Move]
    private let moveIdsByName: [String: String]
    private let cpCap: Int
    /// The meta the rollouts fill unrevealed opponents from (`TeamFinderModel.buildPool`).
    private let pool: [TeamFinder.Candidate]
    /// The learned policies the rollouts play with (the app's bundled ones; a CLI loads its own).
    private let nets: (shield: ShieldPolicyNet?, switch: SwitchPolicyNet?, farm: FarmPolicyNet?)
    /// Shield calls from the learned shield policy (`ShieldPolicyNet` with its 3v3 context, trained on 3v3
    /// rollout labels by rl/ `--shield3-gen`) after the doomed-Pokémon rule, instead of the rules. The live HUD
    /// uses it: on the recordings it matched the human 63/90 against the rules' 61/90 (`replay --shield-net`).
    private let shieldsByNet: Bool

    /// `team` already built for battle (`TeamBuilderModel.buildTeam`), with each one's species name.
    init(team: [(battler: BattlePokemon, speciesName: String)], pokemon: [Pokemon], rankings: [RankingEntry],
         moves: [Move], cpCap: Int, pool: [TeamFinder.Candidate] = [],
         nets: (shield: ShieldPolicyNet?, switch: SwitchPolicyNet?, farm: FarmPolicyNet?) =
            (ShieldPolicyNet.bundled, SwitchPolicyNet.bundled, FarmPolicyNet.bundled),
         shieldsByNet: Bool = false) {
        self.pool = pool
        self.nets = nets
        self.shieldsByNet = shieldsByNet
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

    /// Whether `shieldByRollout` has a meta to fill unrevealed opponents from.
    var canRollOut: Bool { !pool.isEmpty }
    /// Shield calls come from the learned net (then the 3v3 shield rollouts aren't used).
    var usesShieldNet: Bool { shieldsByNet && nets.shield != nil }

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
        let moves = affordable.isEmpty ? all : affordable
        let odds = Self.throwOdds(moves, me: me, them: them, c)
        // Done for even if shielded — it faints before reaching a move, and its fast moves would barely
        // scratch them — while others are still to come: let it go, the shield is for them.
        if 3 - c.myFainted.count > 1, let doomed = doomedEvenShielded(me, them, moves) {
            return .init(shield: false, reason: doomed)
        }
        // Both shields left and a likely big hit (≥ 40% of what's left) on a Pokémon that still matters: shield.
        // (The 1v1 sim, which doesn't value this one's HP for later, would often take it.)
        // (Not with the net: on the recordings this rule disagreed with the human more than the net did.)
        if !shieldsByNet, (c.myShields ?? 0) >= 2 {
            let big = zip(verdicts, odds).filter { $0.0.share >= Self.bigHit }
            if big.map(\.1).reduce(0, +) >= 0.5, let worst = big.max(by: { $0.0.share < $1.0.share })?.0 {
                return .init(shield: true, reason: "two shields: \(share(worst)) is too much to take")
            }
        }
        // Otherwise the learned shield net, when it's the one in use.
        if shieldsByNet, let net = nets.shield {
            return netShield(net, me: me, them: them, moves: moves, odds: odds, c)
        }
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
        // Mixed: which one is it likely to be?
        let shieldOdds = zip(verdicts, odds).filter { $0.0.shield }.map(\.1).reduce(0, +)
        func pct(_ p: Double) -> String { "\(Int((p * 100).rounded()))%" }
        let detail = zip(verdicts, odds).map { "\(share($0.0)) (\(pct($0.1)))" }.joined(separator: " / ")
        if shieldOdds >= 0.5 {
            return .init(shield: true, reason: "likely \(shield.map(\.name).joined(separator: " / ")): \(detail)")
        }
        return .init(shield: false, reason: "likely \(take.map(\.name).joined(separator: " / ")): \(detail)")
    }

    /// The learned shield policy's call: for each move they could afford, its decision on the state the game
    /// would be in (their energy already spent on it); shield when the moves it would shield are at least half
    /// as likely as `throwOdds` makes them. The battle clock (which a fresh `Battle` doesn't have) is put in by hand.
    private func netShield(_ net: ShieldPolicyNet, me: BattlePokemon, them: BattlePokemon, moves: [BattleMove],
                           odds: [Double], _ c: ShadowBattler.Situation) -> ShadowBattler.ShieldAdvice {
        let timeIndex = ShieldObservation.featureNames.firstIndex(of: "time_frac")
        var shieldOdds = 0.0, parts: [String] = []
        for (move, p) in zip(moves, odds) {
            var attacker = them
            attacker.energy = max(0, them.energy - move.energy)
            let battle = Battle(me, attacker)
            var features = ShieldObservation.capture(battle: battle, defenderIndex: 0, opportunity: c.shieldOpportunity, move: move)
            if let timeIndex, let elapsed = c.battleElapsed { features[timeIndex] = min(elapsed / 240, 1) }
            // What's left behind each side (alive besides the active, our bench's HP).
            let mineLeft = max(0, 3 - c.myFainted.count - 1), theirsLeft = max(0, (c.opponentAlive ?? 3) - 1)
            let benchHP = Double(mineLeft) - c.myBenchHP.values.reduce(0) { $0 + (1 - $1) }
            let logit = net.logit(features, context: ShieldObservation.context(defenderOthers: mineLeft, attackerOthers: theirsLeft,
                                                                                 defenderOthersHP: max(0, benchHP)))
            if logit > 0 { shieldOdds += p }
            parts.append("\(move.name) \(logit > 0 ? "shield" : "take") (\(Int((p * 100).rounded()))%)")
        }
        return .init(shield: shieldOdds >= 0.5, reason: "net: " + parts.joined(separator: " / "))
    }

    /// A hit at least this big (share of current HP) is shielded while both shields are left.
    static let bigHit = 0.4
    /// Fast-move damage below this share of their HP, before ours faints, isn't worth a shield.
    static let meaningfulDamage = 0.15

    /// Whether ours is done for even if it shields this throw: shielded (1 HP lost, a shield fewer), they'd still
    /// knock it out — fast moves alone, or a charged move once no shield is left — before it reaches a charged move
    /// of its own, and its fast moves meanwhile would do under `meaningfulDamage` of their HP. The reason, if so.
    private func doomedEvenShielded(_ me: BattlePokemon, _ them: BattlePokemon, _ moves: [BattleMove]) -> String? {
        guard !me.chargedMoves.contains(where: { $0.energy <= me.energy }),
              let cheapest = me.chargedMoves.min(by: { $0.energy < $1.energy }), me.fastMove.energyGain > 0,
              let thrown = moves.min(by: { $0.energy < $1.energy }) else { return nil }
        let hp = max(1, me.hp - 1), shieldsAfter = me.shields - 1
        let theirEnergy = max(0, them.energy - thrown.energy)
        let ourMove = Double(me.fastMove.cooldown) / 1000, theirMove = Double(max(them.fastMove.cooldown, 500)) / 1000
        let ourTime = ceil(Double(cheapest.energy - me.energy) / Double(me.fastMove.energyGain)) * ourMove
        let fast = max(1, DamageCalculator.damage(them, me, them.fastMove))
        var theirTime = ceil(Double(hp) / Double(fast)) * theirMove
        if shieldsAfter == 0, them.fastMove.energyGain > 0 {
            for m in them.chargedMoves {
                let needed = max(0, ceil(Double(m.energy - theirEnergy) / Double(them.fastMove.energyGain)))
                if Double(fast) * needed + Double(DamageCalculator.damage(them, me, m)) >= Double(hp) {
                    theirTime = min(theirTime, needed * theirMove)
                }
            }
        }
        guard theirTime < ourTime else { return nil }
        let ourDamage = floor(theirTime / ourMove) * Double(DamageCalculator.damage(me, them, me.fastMove))
        guard ourDamage < Self.meaningfulDamage * Double(them.hp) else { return nil }
        return "save the shield: \(me.speciesName) faints before \(cheapest.name) even if it shields"
    }

    /// How likely each move they could afford is the one coming (same order as `moves`, summing to 1).
    /// Same cost (within 5): the one that hurts us most — the super-effective one. Otherwise the dearest
    /// affordable (the nuke) starts at 40% against the cheaper one (a bait), and gets likelier when they've
    /// already thrown the cheap one this battle (the bait came, the nuke follows), when they sat on the cheap
    /// one's energy for two fast moves or more (saving up), or when they've only just come in with the energy
    /// banked (a switch in to snipe).
    static func throwOdds(_ moves: [BattleMove], me: BattlePokemon, them: BattlePokemon, _ c: ShadowBattler.Situation) -> [Double] {
        guard moves.count > 1 else { return moves.map { _ in 1 } }
        let damage = moves.map { DamageCalculator.damage(them, me, $0) }
        let costs = moves.map(\.energy)
        if (costs.max() ?? 0) - (costs.min() ?? 0) <= 5 {
            let best = damage.indices.max { damage[$0] < damage[$1] }!
            return moves.indices.map { $0 == best ? 1 : 0 }
        }
        let nuke = costs.indices.max { costs[$0] < costs[$1] }!
        let cheap = costs.indices.min { costs[$0] < costs[$1] }!
        var p = 0.4
        if c.opponentSeenMoves.contains(where: { EnergyTracker.sameMove($0, moves[cheap].name) }) { p += 0.3 }
        if let energy = c.opponentEnergy, them.fastMove.energyGain > 0,
           (energy - Double(costs[cheap])) / Double(them.fastMove.energyGain) >= 2 { p += 0.3 }
        if let since = c.opponentInFor, since < 12 { p += 0.3 }
        p = min(p, 0.9)
        return moves.indices.map { i in i == nuke ? p : (i == cheap ? 1 - p : 0) }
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

    // MARK: - 3v3 rollouts

    /// Both teams as the trackers see them, ready for `ThreeVThreeBattle` / `BattleCoach`.
    private struct RolloutState {
        var mine: [BattlePokemon]
        var myHP: [Int: Double]
        var myEnergy: [Int: Int]
        var myActive: Int
        var them: BattlePokemon
        var revealed: [BattlePokemon]
        var theirHP: [Int: Double]
        var theirEnergy: [Int: Int]
        var theirActive: Int
        var theirSize: Int
    }

    private func rolloutState(_ c: ShadowBattler.Situation) -> RolloutState? {
        guard let active = ourIndex(c), let them = theirPokemon(c) else { return nil }

        // Our side: who's alive, their HP and banked energy.
        let alive = aliveMembers(c, active: active)
        guard alive.contains(active) else { return nil }
        var mine: [BattlePokemon] = [], myHP: [Int: Double] = [:], myEnergy: [Int: Int] = [:]
        for m in alive {
            let i = mine.count
            mine.append(team[m].battler)
            if m == active {
                if let hp = c.myHP { myHP[i] = hp }
                myEnergy[i] = Int((c.myEnergy ?? 0).rounded())
            } else {
                if let hp = benchHP(c, member: m) { myHP[i] = hp }
                if let e = energy(c, member: m) { myEnergy[i] = Int(e.rounded()) }
            }
        }
        let myActive = alive.firstIndex(of: active) ?? 0

        // Theirs: the revealed ones (the active one with the moves we're weighing).
        var revealed: [BattlePokemon] = [], theirHP: [Int: Double] = [:], theirEnergy: [Int: Int] = [:]
        var theirActive = 0
        for (i, o) in c.opponents.enumerated() {
            let isActive = i == c.opponentActive
            // A benched one whose bar was last seen empty has fainted.
            if !isActive, let hp = o.hp, hp < 0.02 { continue }
            guard let p = isActive ? them : opponentPokemon(name: o.name, fastMove: o.fastMove, seenMoves: o.seenMoves, shields: c.opponentShields)
            else { continue }
            if isActive { theirActive = revealed.count }
            if let hp = isActive ? c.opponentHP : o.hp { theirHP[revealed.count] = hp }
            theirEnergy[revealed.count] = Int(o.energy.rounded())
            revealed.append(p)
        }
        if revealed.isEmpty { revealed = [them]; theirActive = 0 }
        let theirSize = max(revealed.count, min(3, c.opponentAlive ?? 3))
        return RolloutState(mine: mine, myHP: myHP, myEnergy: myEnergy, myActive: myActive, them: them, revealed: revealed,
                            theirHP: theirHP, theirEnergy: theirEnergy, theirActive: theirActive, theirSize: theirSize)
    }

    /// The share of a charged move's damage an undercharged throw (stopped at NICE!) is taken to deal. A guess:
    /// the game doesn't show the multiplier.
    static let underchargeShare = 0.5

    /// Opponent teams sampled per rollout, and how much better (blended score, see `BattleCoach.Option`)
    /// shielding must come out to spend the shield. Both guesses.
    static let rolloutSamples = 32
    static let rolloutMargin = 0.03
    /// Rollouts decide only when a candidate move would faint us (see `shieldByRollout`).
    static let rolloutsOnlyForKOs = true

    /// A switch must score this much better (blended, 0…1) than staying: it burns the switch timer, and
    /// rollouts are noisy. As `BattleCoach.switchMargin`.
    static let switchMargin = 0.06

    /// Stay in or switch, from 3v3 rollouts on the tracked state. A switch isn't free: while ours comes in,
    /// theirs gets `ThreeVThreeBattle.switchTempoFastMoves` fast moves (damage on the newcomer, energy for
    /// them), as the engine's own switches pay — `BattleCoach.advise` leaves that out, which favours
    /// switching. Slow; run it off the main thread. Nil when the state can't be set up.
    func switchAdvice(_ c: ShadowBattler.Situation) async -> ShadowBattler.SwitchAdvice? {
        if let doomed = doomedSwap(c) { return doomed }
        guard let s = rolloutState(c), s.mine.count > 1,
              let fields = sampleFields(c, revealed: s.revealed, size: s.theirSize) else { return nil }
        let myShields = c.myShields ?? 1, theirShields = c.opponentShields ?? 1
        let base = Line(team: s.mine, lead: s.myActive, myHP: s.myHP, myEnergy: s.myEnergy, myShields: myShields,
                        theirHP: s.theirHP, theirEnergy: s.theirEnergy, theirActive: s.theirActive,
                        theirShields: theirShields, locked: true)
        var stay = base
        stay.locked = true
        let stayScore = score(stay, against: fields)
        var best: (name: String, score: Double)?
        let tempo = ThreeVThreeBattle.switchTempoFastMoves
        for j in s.mine.indices where j != s.myActive {
            var line = base
            line.lead = j
            var incoming = s.mine[j], them = s.them
            incoming.startHp = Self.hp(s.myHP[j], of: incoming)
            incoming.reset(opponent: them)
            them.reset(opponent: incoming)
            let chip = DamageCalculator.damage(them, incoming, them.fastMove) * tempo
            line.myHP[j] = max(0.01, Double(incoming.hp - chip) / Double(max(incoming.stats.hp, 1)))
            line.theirEnergy[s.theirActive] = min(100, (s.theirEnergy[s.theirActive] ?? 0) + them.fastMove.energyGain * tempo)
            let value = score(line, against: fields)
            if value > best?.score ?? -1 { best = (s.mine[j].speciesName, value) }
        }
        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))" }
        guard let best, best.score - stayScore >= Self.switchMargin else {
            return .init(switchTo: nil, reason: "stay \(pct(stayScore))" + (best.map { " vs \($0.name) \(pct($0.score))" } ?? ""))
        }
        return .init(switchTo: best.name, reason: "\(best.name) \(pct(best.score)) vs stay \(pct(stayScore))")
    }

    /// Two left and ours is done for: no charged move ready, and they'd knock it out before it reaches one.
    /// Then switch to the other even though it locks the switch — it would faint anyway, so they don't get to
    /// farm energy off it, and it keeps its last HP to come back and take a charged move later (a sac).
    private func doomedSwap(_ c: ShadowBattler.Situation) -> ShadowBattler.SwitchAdvice? {
        guard let s = rolloutState(c), s.mine.count == 2 else { return nil }
        var me = s.mine[s.myActive], them = s.them
        me.startHp = Self.hp(c.myHP, of: me)
        them.startHp = Self.hp(c.opponentHP, of: them)
        me.startEnergy = Int((c.myEnergy ?? 0).rounded())
        them.startEnergy = Int((c.opponentEnergy ?? 0).rounded())
        me.startingShields = c.myShields ?? 0
        me.reset(opponent: them)
        them.reset(opponent: me)
        guard !me.chargedMoves.contains(where: { $0.energy <= me.energy }),
              let cheapest = me.chargedMoves.min(by: { $0.energy < $1.energy }), me.fastMove.energyGain > 0 else { return nil }
        let ourTime = ceil(Double(cheapest.energy - me.energy) / Double(me.fastMove.energyGain)) * Double(me.fastMove.cooldown) / 1000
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
        guard theirTime < ourTime else { return nil }
        let other = s.mine[1 - s.myActive].speciesName
        return .init(switchTo: other, reason: "\(me.speciesName) faints before \(cheapest.name) (~\(Int(theirTime.rounded()))s vs \(Int(ourTime.rounded()))s): swap so they can't farm it; it can come back to take a hit")
    }

    /// The forced pick after a faint: whichever of our others plays out best from here, staying in against their
    /// active (no switch cost — a forced switch is free). Nil when the state can't be set up.
    func forcedPick(_ c: ShadowBattler.Situation, fainted: String?) -> ShadowBattler.SwitchAdvice? {
        var c = c
        // The fainted one is out of the reckoning: mark it so `rolloutState` drops it.
        if let fainted, let index = c.myRoster.firstIndex(where: { $0.map { SwitchTracker.matches($0, fainted) } ?? false }) {
            c.myFainted.insert(index)
        }
        // The prompt lists exactly who's left; the roster's faints are a fallback (without a party screen the
        // tracker can pin a faint on the wrong slot).
        let listed = team.indices.filter { m in c.promptOptions.contains { member(m, isNamed: $0) } }
        let others = !listed.isEmpty ? listed : team.indices.filter { m in
            !(fainted.map { member(m, isNamed: $0) } ?? false)
                && !c.myFainted.contains { i in c.myRoster.indices.contains(i) && c.myRoster[i].map { member(m, isNamed: $0) } == true }
        }
        guard !others.isEmpty, let them = theirPokemon(c) else { return nil }
        var mine: [BattlePokemon] = [], myHP: [Int: Double] = [:], myEnergy: [Int: Int] = [:]
        for m in others {
            if let hp = benchHP(c, member: m) { myHP[mine.count] = hp }
            if let e = energy(c, member: m) { myEnergy[mine.count] = Int(e.rounded()) }
            mine.append(team[m].battler)
        }
        var revealed: [BattlePokemon] = [], theirHP: [Int: Double] = [:], theirEnergy: [Int: Int] = [:], theirActive = 0
        for (i, o) in c.opponents.enumerated() {
            let isActive = i == c.opponentActive
            if !isActive, let hp = o.hp, hp < 0.02 { continue }
            guard let p = isActive ? them : opponentPokemon(name: o.name, fastMove: o.fastMove, seenMoves: o.seenMoves,
                                                             shields: c.opponentShields, known: c.knownOpponents) else { continue }
            if isActive { theirActive = revealed.count }
            if let hp = isActive ? c.opponentHP : o.hp { theirHP[revealed.count] = hp }
            theirEnergy[revealed.count] = Int(o.energy.rounded())
            revealed.append(p)
        }
        if revealed.isEmpty { revealed = [them] }
        guard mine.count > 1 else { return .init(switchTo: mine.first?.speciesName, reason: "only one left") }
        guard let fields = sampleFields(c, revealed: revealed, size: max(revealed.count, min(3, c.opponentAlive ?? 3))) else { return nil }
        var scored: [(name: String, score: Double)] = []
        for j in mine.indices {
            // Locked in like `switchAdvice`'s lines: each pick has to face their active first. Unlocked, the
            // rollout switches straight to whoever it likes and the pick barely counts — it chose Crustle into
            // Swalot, then the switch call said Gastrodon a few seconds later.
            let line = Line(team: mine, lead: j, myHP: myHP, myEnergy: myEnergy, myShields: c.myShields ?? 0,
                            theirHP: theirHP, theirEnergy: theirEnergy, theirActive: theirActive, theirShields: c.opponentShields ?? 1,
                            locked: true)
            scored.append((mine[j].speciesName, score(line, against: fields)))
        }
        scored.sort { $0.score > $1.score }
        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))" }
        return .init(switchTo: scored[0].name, reason: scored.map { "\($0.name) \(pct($0.score))" }.joined(separator: " vs "))
    }

    /// Shield or not, from the whole battle: for each move they may have thrown, the rest of the game is
    /// played out from both outcomes — shielded, or taken (a KO brings in the best of our others, which may
    /// farm their spent-energy Pokémon down) — with the learned shield / switch / farm policies, against
    /// opponent teams completed from the meta. So "it would faint you" isn't an automatic shield: losing
    /// the Pokémon can be the better line. Slow (tens of 3v3 battles per move): run it off the main thread.
    /// Nil when the state can't be set up (team / opponent unknown); then the quick call stands.
    func shieldByRollout(_ c: ShadowBattler.Situation) -> ShadowBattler.ShieldAdvice? {
        if let left = c.myShields, left <= 0 { return .init(shield: false, reason: "no shields left") }
        guard let state = rolloutState(c) else { return nil }
        let mine = state.mine, myHP = state.myHP, myEnergy = state.myEnergy, myActive = state.myActive
        let them = state.them, revealed = state.revealed, theirHP = state.theirHP, theirEnergy = state.theirEnergy
        let theirActive = state.theirActive, theirSize = state.theirSize

        guard let fields = sampleFields(c, revealed: revealed, size: theirSize) else { return nil }

        let all = them.chargedMoves
        let affordable = c.opponentEnergy.map { energy in all.filter { Double($0.energy) <= energy + 0.5 } } ?? all
        let candidates = affordable.isEmpty ? all : affordable
        let myShields = c.myShields ?? 1, theirShields = c.opponentShields ?? 1

        struct Outcome { var name: String; var shield: Double; var take: Double; var lethal: Bool; var next: String? }
        var outcomes: [Outcome] = []
        for move in candidates {
            var me = mine[myActive], attacker = them
            me.startHp = Self.hp(c.myHP, of: me)
            me.reset(opponent: attacker)
            attacker.reset(opponent: me)
            let damage = DamageCalculator.damage(attacker, me, move)
            let lethal = damage >= me.hp
            let buffs = move.buffs ?? []
            let certain = move.buffApplyChance >= 1 && buffs.count >= 2
            let energyAfter = max(0, Int((c.opponentEnergy ?? Double(move.energy)).rounded()) - move.energy)

            /// One line of play from after their throw: our team (with `lead` in), and A's blended score.
            func play(team: [BattlePokemon], lead: Int, hp: [Int: Double], energy: [Int: Int], shields: Int, shielded: Bool) -> Double {
                var theirE = theirEnergy, theirBuffs: [Int: [Int]] = [:], myBuffs: [Int: [Int]] = [:]
                theirE[theirActive] = energyAfter
                if certain {
                    switch move.buffTarget {
                    case "self", "both": theirBuffs[theirActive] = Self.add([0, 0], buffs)
                    case "opponent": if !shielded, team.indices.contains(lead), lead == myActive { myBuffs[lead] = Self.add([0, 0], buffs) }
                    default: break
                    }
                }
                return score(Line(team: team, lead: lead, myHP: hp, myEnergy: energy, myShields: shields, myBuffs: myBuffs,
                                  theirHP: theirHP, theirEnergy: theirE, theirActive: theirActive,
                                  theirShields: theirShields, theirBuffs: theirBuffs), against: fields)
            }

            // Shielded: a chip of 1 HP, one shield fewer.
            var shieldHP = myHP
            shieldHP[myActive] = max(0.01, (c.myHP ?? 1) - 1 / Double(max(me.stats.hp, 1)))
            let shield = play(team: mine, lead: myActive, hp: shieldHP, energy: myEnergy, shields: myShields - 1, shielded: true)

            // Taken: the damage lands; a KO brings in whichever of the others plays out best.
            let take: Double
            var next: String?
            if lethal {
                let others = mine.indices.filter { $0 != myActive }
                if others.isEmpty {
                    take = 0
                } else {
                    var best = -1.0
                    for o in others {
                        let team = others.map { mine[$0] }
                        let remap = { (d: [Int: Double]) in Dictionary(uniqueKeysWithValues: others.enumerated().compactMap { j, i in d[i].map { (j, $0) } }) }
                        let remapE = { (d: [Int: Int]) in Dictionary(uniqueKeysWithValues: others.enumerated().compactMap { j, i in d[i].map { (j, $0) } }) }
                        let score = play(team: team, lead: others.firstIndex(of: o)!, hp: remap(myHP), energy: remapE(myEnergy),
                                         shields: myShields, shielded: false)
                        if score > best { best = score; next = mine[o].speciesName }
                    }
                    take = best
                }
            } else {
                var takeHP = myHP
                takeHP[myActive] = max(0.01, Double(me.hp - damage) / Double(max(me.stats.hp, 1)))
                take = play(team: mine, lead: myActive, hp: takeHP, energy: myEnergy, shields: myShields, shielded: false)
            }
            outcomes.append(Outcome(name: move.name, shield: shield, take: take, lethal: lethal, next: next))
        }
        // Only a hit that would faint us is the rollouts' call (take the KO and farm with the next one, or
        // not): elsewhere the quick 1v1 call matched the human far better (30/44 vs 20/44 on 11 HUD sessions).
        guard outcomes.contains(where: \.lethal) || !Self.rolloutsOnlyForKOs else { return nil }

        // No clear difference either way (often: the game's decided whatever we do): no opinion, the 1v1 call stands.
        guard outcomes.contains(where: { abs($0.shield - $0.take) >= Self.rolloutMargin }) else { return nil }

        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))" }
        let wantShield = outcomes.filter { $0.shield - $0.take >= Self.rolloutMargin }
        let detail = outcomes.map { "\($0.name) \(pct($0.shield)) vs \(pct($0.take))" }.joined(separator: ", ")
        if wantShield.count == outcomes.count {
            return .init(shield: true, reason: "3v3 shield vs take: \(detail)")
        }
        if wantShield.isEmpty {
            if let ko = outcomes.first(where: { $0.lethal }), let next = ko.next {
                return .init(shield: false, reason: "take the KO, \(next) comes in: \(detail)")
            }
            return .init(shield: false, reason: "3v3 shield vs take: \(detail)")
        }
        // Mixed: only a lethal one that's clearly worth it is shielded (the cheaper one is likelier then).
        if wantShield.contains(where: \.lethal) {
            return .init(shield: true, reason: "3v3, a KO worth shielding: \(detail)")
        }
        return .init(shield: false, reason: "3v3, likely the lighter one: \(detail)")
    }

    /// The opponent teams every option is played against (the same ones for each, so the gap between
    /// options is signal): the revealed ones filled from the meta. Seeded from the names (stable across
    /// runs, unlike `hashValue`), so a replay gives the same calls.
    private func sampleFields(_ c: ShadowBattler.Situation, revealed: [BattlePokemon], size: Int) -> [[BattlePokemon]]? {
        var seed: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in (c.opponents.map(\.name) + [c.opponent]).joined(separator: "|").utf8 { seed = (seed ^ UInt64(byte)) &* 0x0000_0100_0000_01B3 }
        var rng = SeededGenerator(seed: seed)
        var fields: [[BattlePokemon]] = []
        for _ in 0..<Self.rolloutSamples {
            guard let team = BattleCoach.completedOpponentTeam(revealed: revealed, teamSize: size, pool: pool,
                                                               movesById: moves, using: &rng) else { return nil }
            fields.append(team)
        }
        return fields
    }

    /// One line of play to score: both teams' state from a moment on.
    private struct Line {
        var team: [BattlePokemon]
        var lead: Int
        var myHP: [Int: Double]
        var myEnergy: [Int: Int]
        var myShields: Int
        var myBuffs: [Int: [Int]] = [:]
        var theirHP: [Int: Double]
        var theirEnergy: [Int: Int]
        var theirActive: Int
        var theirShields: Int
        var theirBuffs: [Int: [Int]] = [:]
        /// Our lead can't switch out at once (a switch just happened, or "stay" means fight on).
        var locked = false
    }

    /// The line's blended score (wins + HP margin, as `BattleCoach.Option.score`), averaged over `fields`,
    /// playing both sides with the learned shield / switch / farm policies.
    private func score(_ line: Line, against fields: [[BattlePokemon]]) -> Double {
        let shieldNet = nets.shield, switchNet = nets.switch, farmNet = nets.farm
        let scores = Self.parallelMap(fields.count) { k in
            var battle = ThreeVThreeBattle(
                teamA: line.team, teamB: fields[k], leadA: line.lead, leadB: line.theirActive,
                shieldsA: line.myShields, shieldsB: line.theirShields, switchPolicy: .bestMatchup,
                optimalShields: false, voluntarySwitching: true, learnedShieldNet: shieldNet)
            battle.teamASwitchLockedAtStart = line.locked
            battle.startingHpFractionA = line.myHP
            battle.startingHpFractionB = line.theirHP
            battle.startingEnergyA = line.myEnergy
            battle.startingEnergyB = line.theirEnergy
            battle.startingStatBuffsA = line.myBuffs
            battle.startingStatBuffsB = line.theirBuffs
            if let switchNet { battle.switchDecisionHook = { switchNet.decide($0) } }
            battle.applyFarmNet(farmNet)
            let r = battle.run()
            let win: Double = switch r.winner { case .teamA: 1; case .tie: 0.5; case .teamB: 0 }
            let size = Double(max(line.team.count, fields[k].count))
            let rating = min(max(500 + 500 * (r.hpRemainingA - r.hpRemainingB) / size, 0), 1000)
            return win * 0.75 + rating / 1000 * 0.25
        }
        return scores.reduce(0, +) / Double(max(scores.count, 1))
    }

    /// Our active Pokémon's team index (by the moves on its buttons, else its name).
    private func ourIndex(_ c: ShadowBattler.Situation) -> Int? {
        guard let p = ourPokemon(c) else { return nil }
        return team.firstIndex { $0.battler.speciesId == p.speciesId }
    }

    /// Team members still alive: all but those the roster says fainted (matched by name, nickname prefix).
    private func aliveMembers(_ c: ShadowBattler.Situation, active: Int) -> [Int] {
        let faintedNames = c.myFainted.compactMap { c.myRoster.indices.contains($0) ? c.myRoster[$0] : nil }
        var alive = team.indices.filter { m in
            m == active || !faintedNames.contains { member(m, isNamed: $0) }
        }
        // Unmatched faints (nicknames): drop from the end until the count fits.
        let expected = 3 - c.myFainted.count
        while alive.count > max(expected, 1), let drop = alive.last(where: { $0 != active }) { alive.removeAll { $0 == drop } }
        return alive
    }

    private func member(_ m: Int, isNamed name: String) -> Bool {
        let key = OpponentCatalog.key(name)
        return team[m].names.contains { OpponentCatalog.key($0).hasPrefix(key) || SwitchTracker.matches($0, name) }
    }

    private func benchHP(_ c: ShadowBattler.Situation, member m: Int) -> Double? {
        c.myBenchHP.first { index, _ in c.myRoster.indices.contains(index) && c.myRoster[index].map { member(m, isNamed: $0) } == true }?.value
    }

    /// Banked energy for a benched member, by its charged moves.
    private func energy(_ c: ShadowBattler.Situation, member m: Int) -> Double? {
        let names = team[m].battler.chargedMoves.map(\.name)
        return c.myEnergies.first { e in e.moves.contains { move in names.contains { EnergyTracker.sameMove($0, move) } } }?.energy
    }

    /// `body(0..<count)` across the cores, results in order.
    private static func parallelMap(_ count: Int, _ body: @Sendable (Int) -> Double) -> [Double] {
        final class Results: @unchecked Sendable {   // each index written once, guarded by `lock`
            var values: [Double]
            let lock = NSLock()
            init(_ count: Int) { values = Array(repeating: 0, count: count) }
        }
        let results = Results(count)
        DispatchQueue.concurrentPerform(iterations: count) { k in
            let value = body(k)
            results.lock.withLock { results.values[k] = value }
        }
        return results.values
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
        // A Cramorant holding prey (seen use Surf / Dive): the engine knows what a charged hit on it costs.
        if let prey = c.opponentPrey, them.hasGulpMissile { them.startGulpMissileForm = prey ? .gulping : .gorging }
        me.reset(opponent: them)
        them.reset(opponent: me)
        me.index = 0
        them.index = 1
        // Its counter (15% of our max HP + 1) would faint us: farm it down instead of throwing into it — unless
        // they'd knock us out first anyway, when a throw is still better than nothing.
        // (A shield on their side would block the hit and the counter with it.)
        if them.gulpMissileForm != .none, them.shields == 0, Int((0.15 * Double(me.stats.hp)).rounded(.down)) + 1 >= me.hp,
           !theyKO(me, them) {
            return .init(move: nil, reason: "Cramorant's catch would faint you: farm it down")
        }
        // Throw timing (hold until their fast move lands) needs their fast-move phase: only when the HP bar
        // has locked it (`OpponentTracker.fastMoveRemaining` is nil otherwise).
        me.optimizeMoveTiming = c.opponentCooldown != nil
        // Mid-move, in whole turns: the engine's timing logic works in 500 ms steps.
        them.cooldown = c.opponentCooldown.map { Int(($0 / 0.5).rounded()) * 500 } ?? 0
        let battle = Battle(me, them)

        // They're nearly out and dry (just threw): fast moves finish them before they reach a charged move, so a
        // throw only wastes energy the next matchup could use. Only with their energy tracked.
        if c.opponentEnergy != nil, let farm = farmDown(me, them) { return farm }

        let action = ActionLogic.decideAction(battle, me, them)
        let move = action.flatMap { a in me.chargedMoves.indices.contains(a.value) ? me.chargedMoves[a.value] : nil }
        guard let move else {
            // Holding for more energy only pays if we live to spend it: when they'd KO us first (they're
            // farming us down), any ready move now beats the big one never thrown.
            if let race = koRace(me, them) { return race }
            if let finish = finisherNow(me, them) { return finish }
            if let better = notWorthWaiting(me, them) { return better }
            return .init(move: nil, reason: holdReason(me, them))
        }
        let damage = DamageCalculator.damage(me, them, move)
        let reason: String
        if them.shields == 0, damage >= them.hp {
            // Lethal with room to spare: undercharge (see `ThrowAdvice.undercharge`) — but only when they can't
            // answer. With a charged move ready, or one fast move away (a CMP tie, or theirs coming while we're in
            // the minigame), the KO has to be certain: full charge.
            let theyCanThrow = them.chargedMoves.contains { Double($0.energy) <= Double(them.energy + them.fastMove.energyGain) }
            if Double(damage) * Self.underchargeShare >= Double(them.hp), !theyCanThrow {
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

    /// Whether they'd faint us before we reach the move worth holding for (the dearest one, or the best): if so,
    /// the hardest-hitting ready move now. Their KO time: fast moves alone, or (with no shield left) fast moves
    /// up to a charged move that finishes us. Ours: fast moves to that move's energy, plus one move's slack.
    private func koRace(_ me: BattlePokemon, _ them: BattlePokemon) -> ShadowBattler.ThrowAdvice? {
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

    /// Farm them down instead of throwing: our fast moves knock them out with a fast move to spare before
    /// their fast moves reach their cheapest charged move, and theirs can't knock us out meanwhile.
    private func farmDown(_ me: BattlePokemon, _ them: BattlePokemon) -> ShadowBattler.ThrowAdvice? {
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
    private func finisherNow(_ me: BattlePokemon, _ them: BattlePokemon) -> ShadowBattler.ThrowAdvice? {
        let theyCanThrow = them.chargedMoves.contains { $0.energy <= them.energy + them.fastMove.energyGain }
        guard theyCanThrow, let move = me.chargedMoves
            .filter({ $0.energy <= me.energy && DamageCalculator.damage(me, them, $0) >= them.hp })
            .min(by: { $0.energy < $1.energy }) else { return nil }
        return .init(move: move.name, reason: them.shields > 0 ? "KOs or takes a shield — they can throw" : "lethal — they can throw")
    }

    /// Holding a ready move for a dearer one that does less damage per energy against this opponent (Blastoise
    /// waiting on Skull Bash with Hydro Cannon up) only gives them time: throw the ready one. Not when a bait is
    /// the point — a cheaper ready move while they have shields and the dearer one is the nuke stays a hold.
    private func notWorthWaiting(_ me: BattlePokemon, _ them: BattlePokemon) -> ShadowBattler.ThrowAdvice? {
        func dpe(_ m: BattleMove) -> Double { Double(DamageCalculator.damage(me, them, m)) / Double(max(m.energy, 1)) }
        let ready = me.chargedMoves.filter { $0.energy <= me.energy }
        guard let best = ready.max(by: { dpe($0) < dpe($1) }),
              let waiting = me.chargedMoves.filter({ $0.energy > me.energy }).max(by: { $0.energy < $1.energy }),
              dpe(best) >= dpe(waiting) else { return nil }
        return .init(move: best.name, reason: "\(best.name) hits harder per energy than \(waiting.name)")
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
        opponentPokemon(name: c.opponent, fastMove: c.opponentFastMove, seenMoves: c.opponentSeenMoves,
                        shields: c.opponentShields, known: c.knownOpponents)
    }

    private func opponentPokemon(name: String, fastMove: String?, seenMoves: [String], shields: Int?,
                                 known: [ShadowBattler.KnownOpponent] = []) -> BattlePokemon? {
        let key = OpponentCatalog.key(name)
        // As the HUD has it (exact species and form, moveset, shadow): the believed fast move unless it was
        // picked by hand, and charged moves seen thrown first.
        if let k = known.first(where: { $0.screenKey == key || SwitchTracker.matches($0.screenKey, key) }),
           let species = pokemonByName[OpponentCatalog.key(k.speciesName)] ?? pokemonByName.values.first(where: { $0.speciesId == k.speciesId }) {
            let fast = k.fastConfirmed ? k.fastMoveId : (fastMove.flatMap { moveIdsByName[EnergyTracker.key($0)] } ?? k.fastMoveId)
            var charged = seenMoves.compactMap { name in
                species.chargedMoves.first { id in moves[id].map { EnergyTracker.sameMove($0.name, name) } ?? false }
            }
            for id in k.chargedMoveIds where !charged.contains(id) { charged.append(id) }
            let combatant = MatchupSimulator.Combatant(species: species, shadow: k.shadow, fastMoveId: fast, chargedMoveIds: charged)
            let entry = entries[k.shadow ? "\(species.speciesId)_shadow" : species.speciesId] ?? entries[species.speciesId]
            if let stats = entry?.stats.map({ BattlePokemon.Stats(atk: $0.atk, def: $0.def, hp: Int($0.hp)) })
                ?? MatchupSimulator.optimalStats(for: combatant, cpCap: cpCap) {
                return MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: moves, shields: shields ?? 1)
            }
        }
        // Forms show without theirs ("Gourgeist" is "Gourgeist (Average)"): a ranked one starting with the name.
        guard let species = pokemonByName[key]
                ?? pokemonByName.first(where: { SwitchTracker.matches($0.key, key) })?.value
                ?? pokemonByName.filter({ key.count >= 4 && $0.key.hasPrefix(key) })
                    .min(by: { (entries[$0.value.speciesId] == nil ? 1 : 0, $0.key.count) < (entries[$1.value.speciesId] == nil ? 1 : 0, $1.key.count) })?.value
        else { return nil }
        let entry = entries[species.speciesId]
        let fast = fastMove.flatMap { moveIdsByName[EnergyTracker.key($0)] }
            ?? entry?.moveset.first ?? species.fastMoves.first
        let seen = seenMoves.compactMap { name in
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
        return MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: moves, shields: shields ?? 1)
    }
}

nonisolated extension ShadowBattler {
    /// Shield and throw calls from `advisor` (the HUD's team). With a pool the host is asked for 3v3
    /// shield rollouts at each throw (`takeRolloutRequest`, `BattleAdvisor.shieldByRollout`, `refineShield`).
    mutating func use(_ advisor: BattleAdvisor) {
        shieldAdvisor = { advisor.shield($0) }
        throwAdvisor = { advisor.charge($0) }
        // The learned shield net (with its 3v3 context) decides shields on its own; measured without rollouts.
        wantsShieldRollouts = advisor.canRollOut && !advisor.usesShieldNet
        wantsSwitchAdvice = advisor.canRollOut
        switches.teamNames = advisor.teamNames
    }
}
