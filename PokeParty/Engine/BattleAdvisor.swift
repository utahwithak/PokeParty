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

import BattleObservation
import BattleCore
import Foundation

nonisolated struct BattleAdvisor: Sendable {
    private struct Member: Sendable {
        var battler: BattlePokemon
        var names: [String]
    }

    private let team: [Member]
    /// Throw calls refined by the learned throw nets (`LearnedThrow`); nil: the rules alone.
    var learnedThrow: LearnedThrow? = LearnedThrow.bundled
    /// The outcome-trained battle net (`PublicBattleNet`), for its calls beside the coach's (`netCall`).
    /// Great League only: it was trained there. Nil: none.
    var publicNet: PublicBattleNet?
    /// Our team's species names, for matching the battle's names to the party screen's nicknames.
    var teamNames: [String] { team.map { $0.names[0] } }
    /// Each member's fast move by species name (whose effectiveness labels are ours: `OpponentTracker.ourEffect`).
    var teamFastMoves: [String: String] {
        Dictionary(team.map { ($0.names[0], $0.battler.fastMove.name) }, uniquingKeysWith: { a, _ in a })
    }
    /// Each member's fast move as energy per move and seconds per move, known by its charged moves (`EnergyTracker.fastMoves`).
    var teamFastMoveRates: [(charged: [String], gain: Double, seconds: Double)] {
        team.map { ($0.battler.chargedMoves.map(\.name), Double($0.battler.fastMove.energyGain), Double($0.battler.fastMove.cooldown) / 1000) }
    }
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
        pokemonByName = Dictionary(pokemon.filter { !$0.isShadow }.map { (PokemonNameMatching.speciesKey($0.speciesName), $0) },
                                   uniquingKeysWith: { a, _ in a })
        entries = Dictionary(rankings.map { ($0.speciesId, $0) }, uniquingKeysWith: { a, _ in a })
        self.moves = Dictionary(moves.map { ($0.moveId, $0) }, uniquingKeysWith: { a, _ in a })
        moveIdsByName = Dictionary(moves.map { (ObservationTextMatching.moveKey($0.name), $0.moveId) }, uniquingKeysWith: { a, _ in a })
        self.cpCap = cpCap
        // Today's top ranked fill in priors for species the net's frozen catalog lacks.
        publicNet = PublicBattleNet.bundled(pokemon: pokemon, moves: moves,
                                            fallbackRankings: rankings.prefix(Self.netFallbackPriors).map { ($0.speciesId, $0.moveset) })
            .flatMap { $0.cpCap == cpCap ? $0 : nil }
    }

    /// Ranked species given a prior when the net's own catalog has none.
    static let netFallbackPriors = 300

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

    func shield(_ c: BattleSituation) -> BattleShieldAdvice? {
        if let left = c.myShields, left <= 0 { return BattleShieldAdvice(shield: false, reason: "no shields left").by("no-shields") }
        guard var me = ourPokemon(c), var them = theirPokemon(c) else { return nil }
        me.startingShields = c.myShields ?? 1
        them.startingShields = c.opponentShields ?? 1
        me.startHp = Self.hp(c.myHP, of: me)
        them.startHp = Self.hp(c.opponentHP, of: them)
        me.startEnergy = Int((c.myEnergy ?? 0).rounded())
        them.startEnergy = Int((c.opponentEnergy ?? 0).rounded())
        me.reset(opponent: them)
        them.reset(opponent: me)

        // What they could have thrown, and how likely each is (`incoming`).
        let (moves, odds) = incoming(them, me: me, c)
        let verdicts = moves.map { verdict(me, them, $0) }
        guard !verdicts.isEmpty else { return nil }

        func share(_ v: Verdict) -> String { "\(v.name) \(Int((v.share * 100).rounded()))%" }
        // Done for even if shielded — it faints before reaching a move, and its fast moves would barely
        // scratch them — while others are still to come: let it go, the shield is for them.
        if 3 - c.myFainted.count > 1, let doomed = doomedEvenShielded(me, them, moves) {
            return BattleShieldAdvice(shield: false, reason: doomed).by("doomed-even-shielded")
        }
        // Last against last: the 1v1 sim is the rest of the game, so weigh each choice by how often it wins over the
        // moves they could be throwing — not by the likeliest move's own call. A wrong guess costs differently
        // either way: live 2026-11-24 Crustle took a "90% Ice Beam" (fine to tank) that was Sparkling Aria (89% of
        // its HP) and fainted just short of the Rock Wrecker that won; shielded, it won against both.
        if c.isLastVsLast, let endgame = endgameShield(verdicts, odds) {
            return endgame
        }
        // Both shields left and a likely big hit (≥ 40% of what's left) on a Pokémon that still matters: shield.
        // (The 1v1 sim, which doesn't value this one's HP for later, would often take it.)
        // (Not with the net: on the recordings this rule disagreed with the human more than the net did.)
        if !shieldsByNet, (c.myShields ?? 0) >= 2 {
            let big = zip(verdicts, odds).filter { $0.0.share >= Self.bigHit }
            if big.map(\.1).reduce(0, +) >= 0.5, let worst = big.max(by: { $0.0.share < $1.0.share })?.0 {
                return BattleShieldAdvice(shield: true, reason: "two shields: \(share(worst)) is too much to tank").by("two-shields-big-hit")
            }
        }
        // Otherwise the learned shield net, when it's the one in use.
        if shieldsByNet, let net = nets.shield {
            return netShield(net, me: me, them: them, moves: moves, odds: odds, c)
        }
        let shield = verdicts.filter(\.shield), take = verdicts.filter { !$0.shield }
        // The 1v1 sim's rating either way, per incoming move.
        let simOptions = zip(verdicts, odds).flatMap { v, p in
            [BattleOption(label: "\(v.name) shield", score: Double(v.ratingShield), odds: p),
             BattleOption(label: "\(v.name) tank", score: Double(v.ratingTake), odds: p)]
        }
        if take.isEmpty {
            return BattleShieldAdvice(shield: true, reason: shield.first(where: \.lethal).map { "\($0.name) would faint you" }
                                      ?? shield.map(share).joined(separator: " / ")).by("sim-1v1", simOptions)
        }
        if shield.isEmpty {
            // A boost worth tanking: say so (the sim saw what it sets up).
            if let boost = take.first(where: \.boosts) {
                return BattleShieldAdvice(shield: false, reason: "tank \(share(boost)), save the shield for what follows").by("sim-1v1", simOptions)
            }
            return BattleShieldAdvice(shield: false, reason: "tank it: " + take.map(share).joined(separator: " / ")).by("sim-1v1", simOptions)
        }
        if let lethal = shield.first(where: \.lethal) {
            return BattleShieldAdvice(shield: true, reason: "\(lethal.name) would faint you").by("sim-1v1", simOptions)
        }
        // Mixed: which one is it likely to be?
        let shieldOdds = zip(verdicts, odds).filter { $0.0.shield }.map(\.1).reduce(0, +)
        func pct(_ p: Double) -> String { "\(Int((p * 100).rounded()))%" }
        let detail = zip(verdicts, odds).map { "\(share($0.0)) (\(pct($0.1)))" }.joined(separator: " / ")
        if shieldOdds >= 0.5 {
            return BattleShieldAdvice(shield: true, reason: "likely \(shield.map(\.name).joined(separator: " / ")): \(detail)")
                .by("sim-1v1", simOptions)
        }
        return BattleShieldAdvice(shield: false, reason: "likely \(take.map(\.name).joined(separator: " / ")): \(detail)")
            .by("sim-1v1", simOptions)
    }

    /// Shield or take in a 1v1 endgame: the choice that wins more often over `odds` (a rating over 500 is a win),
    /// then the better expected rating. Nil when the sims can't tell them apart.
    private func endgameShield(_ verdicts: [Verdict], _ odds: [Double]) -> BattleShieldAdvice? {
        func value(_ rating: Int) -> Double { (rating > 500 ? 1000 : 0) + Double(rating) }
        let shield = zip(verdicts, odds).map { value($0.ratingShield) * $1 }.reduce(0, +)
        let take = zip(verdicts, odds).map { value($0.ratingTake) * $1 }.reduce(0, +)
        guard abs(shield - take) >= 1 else { return nil }
        let wins = { (pick: (Verdict) -> Int) in zip(verdicts, odds).filter { pick($0.0) > 500 }.map(\.1).reduce(0, +) }
        func pct(_ p: Double) -> String { "\(Int((p * 100).rounded()))%" }
        let detail = "shielding wins \(pct(wins(\.ratingShield))), tanking \(pct(wins(\.ratingTake)))"
        return BattleShieldAdvice(shield: shield > take, reason: "last vs last: \(detail) — "
                                  + zip(verdicts, odds).map { "\($0.0.name) \(pct($0.1))" }.joined(separator: " / "))
            .by("endgame-1v1", [BattleOption(label: "shield", score: shield), BattleOption(label: "tank", score: take)])
    }

    /// The learned shield policy's call: for each move they could afford, its decision on the state the game
    /// would be in (their energy already spent on it); shield when the moves it would shield are at least half
    /// as likely as `throwOdds` makes them. The battle clock (which a fresh `Battle` doesn't have) is put in by hand.
    private func netShield(_ net: ShieldPolicyNet, me: BattlePokemon, them: BattlePokemon, moves: [BattleMove],
                           odds: [Double], _ c: BattleSituation) -> BattleShieldAdvice {
        let timeIndex = ShieldObservation.featureNames.firstIndex(of: "time_frac")
        var shieldOdds = 0.0, parts: [String] = [], options: [BattleOption] = []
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
            options.append(BattleOption(label: "\(move.name) shield", score: logit, odds: p))
            parts.append("\(move.name) \(logit > 0 ? "shield" : "tank") (\(Int((p * 100).rounded()))%)")
        }
        return BattleShieldAdvice(shield: shieldOdds >= 0.5, reason: "net: " + parts.joined(separator: " / "))
            .by("shield-net", options)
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

    /// A move this far over their energy estimate can still be the one coming: the estimate counts fast moves off
    /// our HP drops, and a few missed (or a slower fast move believed) put a move they had out of reach. Live
    /// 2026-11-24 a Quagsire's Stone Edge (55) was cut that way, and the call was not to shield it.
    static let affordSlack = 15.0
    /// How likely a move over the estimate is, against one it covers.
    static let overEstimateWeight = 0.35
    /// An unseen move dearer than every move seen, when they've banked past those by this many fast moves: that's
    /// what they're saving for.
    static let bankedFastMoves = 2.0
    /// How likely a dominated move is (see `throwOdds`): a misjudged damage or a player's habit.
    static let dominatedOdds = 0.1
    static let bankedWeight = 2.0

    /// The moves they could be throwing at us and how likely each is: their moves (seen, the HUD's, or the
    /// rankings' moveset filling the slots not seen yet) within `affordSlack` of the energy estimate, weighted by
    /// `throwOdds` (bait vs nuke), by reach (`overEstimateWeight`), by how likely an unseen move is to be in the
    /// unseen slot at all (the rankings' usage), and up when banked energy points at an unseen dearer one.
    func incoming(_ them: BattlePokemon, me: BattlePokemon, _ c: BattleSituation) -> (moves: [BattleMove], odds: [Double]) {
        let all = them.chargedMoves
        let energy = c.opponentEnergy
        let near = energy.map { e in all.filter { Double($0.energy) <= e + Self.affordSlack } } ?? all
        let moves = near.isEmpty ? all : near
        guard moves.count > 1 else { return (moves, moves.map { _ in 1 }) }

        // Known for sure: thrown this battle, or set in the HUD's Opponent Check.
        let key = PokemonNameMatching.speciesKey(c.opponent)
        let known = c.knownOpponents.first { $0.screenKey == key || PokemonNameMatching.matches($0.screenKey, key) }?.chargedMoveIds ?? []
        func isKnown(_ m: BattleMove) -> Bool {
            known.contains(m.moveId) || c.opponentSeenMoves.contains { ObservationTextMatching.sameMove($0, m.name) }
        }
        let knownCount = all.filter(isKnown).count
        let unseen = all.filter { !isKnown($0) }
        let hiddenSlots = Double(max(0, 2 - knownCount))
        // The rankings' usage of each unseen move, for its chance of filling a hidden slot.
        let usage = Dictionary((entries[them.speciesId]?.moves?.chargedMoves ?? []).map { ($0.moveId, Double($0.uses ?? 0)) },
                               uniquingKeysWith: { a, _ in a })
        let unseenUse = unseen.map { usage[$0.moveId] ?? 0 }.reduce(0, +)
        let knownMax = all.filter(isKnown).map(\.energy).max()

        let base = Self.throwOdds(moves, me: me, them: them, c)
        let weights = zip(moves, base).map { move, p -> Double in
            var w = p
            if let energy, Double(move.energy) > energy + 0.5 { w *= Self.overEstimateWeight }
            if !isKnown(move), unseen.count > Int(hiddenSlots) {
                w *= unseenUse > 0 ? min(1, hiddenSlots * (usage[move.moveId] ?? 0) / unseenUse) : hiddenSlots / Double(unseen.count)
            }
            if !isKnown(move), let knownMax, let energy, move.energy > knownMax, them.fastMove.energyGain > 0,
               (energy - Double(knownMax)) / Double(them.fastMove.energyGain) >= Self.bankedFastMoves {
                w *= Self.bankedWeight
            }
            return w
        }
        let total = weights.reduce(0, +)
        return (moves, total > 0 ? weights.map { $0 / total } : base)
    }

    /// How likely each move they could afford is the one coming (same order as `moves`, summing to 1).
    /// Same cost (within 5): the one that hurts us most — the super-effective one. Otherwise the dearest
    /// affordable (the nuke) starts at 40% against the cheaper one (a bait), and gets likelier when they've
    /// already thrown the cheap one this battle (the bait came, the nuke follows), when they sat on the cheap
    /// one's energy for two fast moves or more (saving up), or when they've only just come in with the energy
    /// banked (a switch in to snipe).
    static func throwOdds(_ moves: [BattleMove], me: BattlePokemon, them: BattlePokemon, _ c: BattleSituation) -> [Double] {
        guard moves.count > 1 else { return moves.map { _ in 1 } }
        let damage = moves.map { DamageCalculator.damage(them, me, $0) }
        let costs = moves.map(\.energy)
        if (costs.max() ?? 0) - (costs.min() ?? 0) <= 5 {
            let best = damage.indices.max { damage[$0] < damage[$1] }!
            return moves.indices.map { $0 == best ? 1 : 0 }
        }
        // A move another one beats outright on us — cheaper (or no dearer) and hitting at least as hard — isn't a
        // nuke worth saving for: the better one is what they throw, again and again (Lapras' Sparkling Aria on Crustle,
        // 45 energy for 89% of its HP, against Ice Beam's 55 for 63%). Self-buffing moves are kept out of it.
        let dominated = moves.indices.filter { j in
            moves.indices.contains { i in
                i != j && costs[i] <= costs[j] && damage[i] >= damage[j] && (costs[i] < costs[j] || damage[i] > damage[j])
            } && (moves[j].buffs ?? []).allSatisfy { $0 <= 0 }
        }
        if !dominated.isEmpty, dominated.count < moves.count {
            let live = moves.count - dominated.count
            return moves.indices.map { dominated.contains($0) ? Self.dominatedOdds / Double(dominated.count)
                                                              : (1 - Self.dominatedOdds) / Double(live) }
        }
        let nuke = costs.indices.max { costs[$0] < costs[$1] }!
        let cheap = costs.indices.min { costs[$0] < costs[$1] }!
        var p = 0.4
        if c.opponentSeenMoves.contains(where: { ObservationTextMatching.sameMove($0, moves[cheap].name) }) { p += 0.3 }
        if let energy = c.opponentEnergy, them.fastMove.energyGain > 0,
           (energy - Double(costs[cheap])) / Double(them.fastMove.energyGain) >= 2 { p += 0.3 }
        if let since = c.opponentInFor, since < 12 { p += 0.3 }
        p = min(p, 0.9)
        // Three or more (an unseen slot with several candidates): the rest share what the nuke leaves.
        return moves.indices.map { i in i == nuke ? p : (1 - p) / Double(moves.count - 1) }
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

    private func rolloutState(_ c: BattleSituation) -> RolloutState? {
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
            if !isActive, o.fainted || (o.hp.map { $0 < 0.02 } ?? false) { continue }
            guard let p = isActive ? them : opponentPokemon(name: o.name, form: o.form, fastMove: o.fastMove, seenMoves: o.seenMoves,
                                                           shields: c.opponentShields, known: c.knownOpponents)
            else { continue }
            if isActive { theirActive = revealed.count }
            if let hp = isActive ? c.opponentHP : o.hp { theirHP[revealed.count] = hp }
            theirEnergy[revealed.count] = Int(o.energy.rounded())
            revealed.append(p)
        }
        if revealed.isEmpty { revealed = [them]; theirActive = 0 }
        // A team is 3: more means stale entries (e.g. a missed battle start). Keep the active and the latest seen.
        while revealed.count > 3 {
            let drop = theirActive == 0 ? 1 : 0
            revealed.remove(at: drop)
            theirHP = Dictionary(uniqueKeysWithValues: theirHP.compactMap { $0 == drop ? nil : ($0 > drop ? $0 - 1 : $0, $1) })
            theirEnergy = Dictionary(uniqueKeysWithValues: theirEnergy.compactMap { $0 == drop ? nil : ($0 > drop ? $0 - 1 : $0, $1) })
            if theirActive > drop { theirActive -= 1 }
        }
        let theirSize = max(revealed.count, min(3, c.opponentAlive ?? 3))
        return RolloutState(mine: mine, myHP: myHP, myEnergy: myEnergy, myActive: myActive, them: them, revealed: revealed,
                            theirHP: theirHP, theirEnergy: theirEnergy, theirActive: theirActive, theirSize: theirSize)
    }

    /// Opponent teams sampled per rollout, and how much better (blended score, see `BattleCoach.Option`)
    /// shielding must come out to spend the shield. Both guesses.
    static let rolloutSamples = 32
    static let rolloutMargin = 0.03
    /// Rollouts decide only when a candidate move would faint us, or a likely one is super effective on ours with
    /// more of theirs to come — whether ours is needed for their back line is what the 1v1 calls can't see
    /// (2026-11-24: Stone Edge on the Lapras kept for a Toxapex). See `shieldByRollout`.
    static let rolloutsOnlyForKOs = true
    /// A super-effective move at least this likely brings the rollouts in.
    static let rolloutSuperEffectiveOdds = 0.3

    /// A switch must score this much better (blended, 0…1) than staying: it burns the switch timer, and
    /// rollouts are noisy. As `BattleCoach.switchMargin`.
    static let switchMargin = 0.06

    /// Stay in or switch, from 3v3 rollouts on the tracked state. A quick swap costs our newcomer a turn
    /// (`ThreeVThreeBattle.quickSwapTurns`), as the engine's own switches pay. Slow; run it off the main
    /// thread. Nil when the state can't be set up.
    func switchAdvice(_ c: BattleSituation) async -> BattleSwitchAdvice? {
        guard !Task.isCancelled else { return nil }
        guard c.mySwitchIn <= 0 else { return nil }
        // A revealed bench threat can need our active more than this matchup does.
        if let reserve = reserveCounterSwap(c) { return reserve }
        // Preserve a winning alignment before considering emergency rules or speculative back-line rollouts.
        if let winning = winningMatchup(c) { return winning }
        // Their fast move still a guess (none of its hits read yet): a switch on it is a switch on the guess —
        // live 2026-11-29 Xerneas swapped to Metagross into Ho-Oh, on Ho-Oh's 0.4 s-old fast move, and Incinerate
        // burned it down. Hold unless staying loses badly whichever fast move it turns out to be.
        if !fastMoveKnown(c), !losesBadlyWhateverFastMove(c) {
            return BattleSwitchAdvice(switchTo: nil, reason: String(localized: "stay: their fast move isn't seen yet",
                                                                    comment: "Battle advice: no voluntary switch before the opponent's fast move has been observed."))
                .by("fast-move-unseen")
        }
        if let shredded = shreddedSwap(c) { return shredded }
        if let doomed = doomedSwap(c) { return doomed }
        guard let s = rolloutState(c), s.mine.count > 1,
              let fields = sampleFields(c, revealed: s.revealed, size: s.theirSize) else { return nil }
        let myShields = c.myShields ?? 1, theirShields = c.opponentShields ?? 1
        let base = Line(team: s.mine, lead: s.myActive, myHP: s.myHP, myEnergy: s.myEnergy, myShields: myShields,
                        theirHP: s.theirHP, theirEnergy: s.theirEnergy, theirActive: s.theirActive,
                        theirShields: theirShields, locked: true, theirSwitchIn: Int(c.opponentSwitchIn * 1000))
        var stay = base
        stay.locked = true
        let stayScore = await score(stay, against: fields)
        var best: (name: String, score: Double)?
        var options = [BattleOption(label: "stay", score: stayScore)]
        for j in s.mine.indices where j != s.myActive {
            guard !Task.isCancelled else { return nil }
            var line = base
            line.lead = j
            line.swappingIn = true
            let value = await score(line, against: fields)
            options.append(BattleOption(label: s.mine[j].speciesName, score: value))
            if value > best?.score ?? -1 { best = (s.mine[j].speciesName, value) }
        }
        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))" }
        guard !Task.isCancelled else { return nil }
        guard let best, best.score - stayScore >= Self.switchMargin else {
            return BattleSwitchAdvice(switchTo: nil, reason: "stay \(pct(stayScore))" + (best.map { " vs \($0.name) \(pct($0.score))" } ?? ""))
                .by("rollout", options)
        }
        return BattleSwitchAdvice(switchTo: best.name, reason: "\(best.name) \(pct(best.score)) vs stay \(pct(stayScore))")
            .by("rollout", options)
    }

    /// Answer a locked-in opponent with the bench when our active is the only remaining answer
    /// to a revealed threat. Current HP, banked energy and swap tempo all count; unseen opponents
    /// cannot trigger this rule. Live 2026-12-01: save Mega Sableye for Starmie, use Marowak on Charjabug.
    private func reserveCounterSwap(_ c: BattleSituation) -> BattleSwitchAdvice? {
        guard fastMoveKnown(c), c.opponentSwitchIn >= 10,
              let s = rolloutState(c), s.mine.count > 1, s.revealed.count > 1 else { return nil }
        func rating(_ member: Int, against opponent: Int, swapping: Bool = false, shields: Int? = nil) -> Int {
            var me = s.mine[member], them = s.revealed[opponent]
            me.startHp = Self.hp(s.myHP[member], of: me)
            me.startEnergy = s.myEnergy[member] ?? 0
            me.startingShields = shields ?? c.myShields ?? 1
            them.startHp = Self.hp(s.theirHP[opponent], of: them)
            them.startEnergy = s.theirEnergy[opponent] ?? 0
            them.startingShields = c.opponentShields ?? 1
            let battle = Battle(me, them)
            if swapping { battle.startCooldown[0] = 500 * (ThreeVThreeBattle.quickSwapTurns + 1) }
            battle.simulate()
            return battle.battleRating(forIndex: 0)
        }
        let bench = s.mine.indices.filter { $0 != s.myActive }
        let threats = s.revealed.indices.filter { $0 != s.theirActive }
        let needed = threats.filter { opponent in
            rating(s.myActive, against: opponent) > 500
                && bench.allSatisfy { rating($0, against: opponent) < 450 }
        }
        guard let threat = needed.first else { return nil }
        // Do not trade away a second unique answer to save the first one.
        let candidates = bench.filter { member in
            !threats.contains { opponent in
                rating(member, against: opponent) > 500
                    && s.mine.indices.filter { $0 != member }.allSatisfy { rating($0, against: opponent) < 450 }
            }
        }.compactMap { member -> (Int, Int)? in
            // Require a win with our available shields. Prefer a winner that needs fewer shields,
            // then the one that holds up best if we save some for the reserved counter.
            let available = max(0, c.myShields ?? 1)
            let values = (0...available).map { rating(member, against: s.theirActive, swapping: true, shields: $0) }
            guard let full = values.last, full > 500,
                  let needed = values.firstIndex(where: { $0 > 500 }) else { return nil }
            let resilience = values.reduce(0, +) / values.count
            return (member, (available - needed) * 1000 + resilience)
        }
        guard let best = candidates.max(by: { $0.1 < $1.1 }) else { return nil }
        let saved = s.mine[s.myActive].speciesName
        let target = s.revealed[threat].speciesName
        let replacement = s.mine[best.0].speciesName
        return BattleSwitchAdvice(switchTo: replacement,
                                  reason: String(localized: "save \(saved) for \(target): \(replacement) wins the current matchup",
                                                 comment: "Battle advice: switch to a teammate to preserve the only counter to a revealed opponent on the bench."))
    }

    /// Keep a matchup we can win from the tracked state, regardless of sampled back-line advantages.
    private func winningMatchup(_ c: BattleSituation) -> BattleSwitchAdvice? {
        guard let battle = stayingIn(c), battle.pokemon[0].hp > 0, battle.pokemon[1].hp <= 0 else { return nil }
        return BattleSwitchAdvice(switchTo: nil, reason: String(localized: "stay: winning the current matchup", comment: "Battle advice: keep the active Pokémon because it wins against the current opponent."))
            .by("winning-matchup")
    }

    /// The current 1v1 played out from the tracked state, ours staying in. Nil without a bench to switch to,
    /// or when either side can't be set up.
    private func stayingIn(_ c: BattleSituation) -> Battle? {
        guard let active = ourIndex(c), aliveMembers(c, active: active).count > 1,
              var me = ourPokemon(c), var them = theirPokemon(c) else { return nil }
        me.startHp = Self.hp(c.myHP, of: me)
        them.startHp = Self.hp(c.opponentHP, of: them)
        me.startEnergy = Int((c.myEnergy ?? 0).rounded())
        them.startEnergy = Int((c.opponentEnergy ?? 0).rounded())
        me.startingShields = c.myShields ?? 1
        them.startingShields = c.opponentShields ?? 1
        let battle = Battle(me, them)
        battle.startCooldown[1] = c.opponentCooldown.map { Int(($0 / 0.5).rounded()) * 500 } ?? 0
        battle.simulate()
        return battle
    }

    /// Their fast move is known rather than the tracker's guess: seen (`BattleSituation.opponentFastMoveSeen`),
    /// or confirmed by hand in the HUD.
    private func fastMoveKnown(_ c: BattleSituation) -> Bool {
        if c.opponentFastMoveSeen ?? true { return true }
        let key = PokemonNameMatching.speciesKey(c.opponent)
        return c.knownOpponents.contains { $0.fastConfirmed && ($0.screenKey == key || PokemonNameMatching.matches($0.screenKey, key)) }
    }

    /// Staying in loses the 1v1 badly (below `shreddedStay`) with each fast move they may have: then a switch
    /// is worth weighing before the fast move shows.
    private func losesBadlyWhateverFastMove(_ c: BattleSituation) -> Bool {
        let candidates = c.opponentFastCandidates.flatMap { $0.isEmpty ? nil : $0 } ?? c.opponentFastMove.map { [$0] } ?? []
        guard !candidates.isEmpty else { return false }
        return candidates.allSatisfy { move in
            var s = c
            s.opponentFastMove = move
            return stayingIn(s).map { $0.battleRating(forIndex: 0) < Self.shreddedStay } ?? false
        }
    }

    /// Being shredded: their fast move hits ours super effectively, the 1v1 from here is lost badly, and someone on
    /// the bench does clearly better against them (after the switch's tempo cost) — swap at once. Gastrodon farming
    /// into a Leafeon's Razor Leaf; Primeape, two moves banked, into a Flamigo (banked energy stays on the bench).
    /// Checked before the rollouts: they take seconds, and in a game that looks lost they score staying and
    /// switching both near zero (stay 9 vs 6, 5 vs 3), so they don't tell the two apart.
    private func shreddedSwap(_ c: BattleSituation) -> BattleSwitchAdvice? {
        guard let s = rolloutState(c), s.mine.count > 1 else { return nil }
        let active = s.mine[s.myActive]
        var them = s.them
        guard TypeChart.effectiveness(moveType: them.fastMove.type, targetTypes: active.types) > 1.5 else { return nil }
        them.startHp = Self.hp(c.opponentHP, of: them)
        them.startEnergy = s.theirEnergy[s.theirActive] ?? Int((c.opponentEnergy ?? 0).rounded())
        them.startingShields = c.opponentShields ?? 1
        // Our member `j` against them from now, 1v1 (500 = even); `switching` loses the quick swap's turn first.
        func rating(_ j: Int, switching: Bool) -> Int {
            var me = s.mine[j], opp = them
            me.startHp = Self.hp(s.myHP[j], of: me)
            me.startEnergy = s.myEnergy[j] ?? 0
            me.startingShields = c.myShields ?? 1
            me.reset(opponent: opp)
            opp.reset(opponent: me)
            let battle = Battle(me, opp)
            if switching { battle.startCooldown = [500 * (ThreeVThreeBattle.quickSwapTurns + 1), 0] }
            battle.simulate()
            return battle.battleRating(forIndex: 0)
        }
        let stay = rating(s.myActive, switching: false)
        guard stay < Self.shreddedStay else { return nil }
        guard let best = s.mine.indices.filter({ $0 != s.myActive }).map({ ($0, rating($0, switching: true)) })
            .max(by: { $0.1 < $1.1 }), best.1 >= Self.shreddedBackup, best.1 - stay >= Self.shreddedGain else { return nil }
        let name = s.mine[best.0].speciesName
        return BattleSwitchAdvice(switchTo: name, reason: "shredded: \(them.fastMove.name) is super effective on \(active.speciesName) (1v1 \(stay); \(name) \(best.1))").by("shredded-swap")
    }

    /// `shreddedSwap`: staying loses the 1v1 at least this badly (rating, 500 = even), the backup reaches this, and
    /// beats staying by this much. Guesses.
    static let shreddedStay = 300
    static let shreddedBackup = 400
    static let shreddedGain = 250

    /// Two left and ours is done for: no charged move ready, and they'd knock it out before it reaches one.
    /// Then switch to the other even though it locks the switch — it would faint anyway, so they don't get to
    /// farm energy off it, and it keeps its last HP to come back and take a charged move later (a sac).
    private func doomedSwap(_ c: BattleSituation) -> BattleSwitchAdvice? {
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
        return BattleSwitchAdvice(switchTo: other, reason: "\(me.speciesName) faints before \(cheapest.name) (~\(Int(theirTime.rounded()))s vs \(Int(ourTime.rounded()))s): swap so they can't farm it; it can come back to take a hit").by("doomed-swap")
    }

    /// The forced pick after a faint: whichever of our others plays out best from here, staying in against their
    /// active (no switch cost — a forced switch is free). Nil when the state can't be set up.
    func forcedPick(_ c: BattleSituation, fainted: String?) async -> BattleSwitchAdvice? {
        guard !Task.isCancelled else { return nil }
        var c = c
        // The fainted one is out of the reckoning: mark it so `rolloutState` drops it.
        if let fainted, let index = c.myRoster.firstIndex(where: { $0.map { PokemonNameMatching.matches($0, fainted) } ?? false }) {
            c.myFainted.insert(index)
        }
        // The prompt lists exactly who's left; the roster's faints are a fallback (without a party screen the
        // tracker can pin a faint on the wrong slot).
        let listed = team.indices.filter { m in c.promptOptions.contains { member(m, isNamed: $0) } }
        let slots = rosterMembers(c)
        let others = !listed.isEmpty ? listed : team.indices.filter { m in
            !(fainted.map { member(m, isNamed: $0) } ?? false) && !c.myFainted.contains { slots[$0] == m }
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
            if !isActive, o.fainted || (o.hp.map { $0 < 0.02 } ?? false) { continue }
            guard let p = isActive ? them : opponentPokemon(name: o.name, form: o.form, fastMove: o.fastMove, seenMoves: o.seenMoves,
                                                             shields: c.opponentShields, known: c.knownOpponents) else { continue }
            if isActive { theirActive = revealed.count }
            if let hp = isActive ? c.opponentHP : o.hp { theirHP[revealed.count] = hp }
            theirEnergy[revealed.count] = Int(o.energy.rounded())
            revealed.append(p)
        }
        if revealed.isEmpty { revealed = [them] }
        guard mine.count > 1 else { return BattleSwitchAdvice(switchTo: mine.first?.speciesName, reason: "only one left").by("only-one-left") }
        if c.hasKnownRemainingTeam {
            var pickSituation = c
            pickSituation.myHP = myHP[0] ?? 1
            pickSituation.myEnergy = Double(myEnergy[0] ?? 0)
            let setup = RolloutState(mine: mine, myHP: myHP, myEnergy: myEnergy, myActive: 0, them: them,
                                     revealed: revealed, theirHP: theirHP, theirEnergy: theirEnergy,
                                     theirActive: theirActive, theirSize: revealed.count)
            if var state = searchState(pickSituation, setup) {
                state.mustPick = true
                let analysis = EndgameSolver.analyze(state)
                if let win = analysis.wins.first, case .switchTo(let j) = win.action {
                    return BattleSwitchAdvice(switchTo: state.mine[j].speciesName,
                                              reason: String(localized: "win con: this replacement keeps a winning continuation",
                                                             comment: "Battle bot replacement advice from a search of the known teams"))
                        .by("endgame-solver")
                }
            }
        }
        guard let fields = sampleFields(c, revealed: revealed, size: max(revealed.count, min(3, c.opponentAlive ?? 3))) else { return nil }
        var scored: [(name: String, score: Double)] = []
        for j in mine.indices {
            guard !Task.isCancelled else { return nil }
            // Locked in like `switchAdvice`'s lines: each pick has to face their active first. Unlocked, the
            // rollout switches straight to whoever it likes and the pick barely counts — it chose Crustle into
            // Swalot, then the switch call said Gastrodon a few seconds later.
            let line = Line(team: mine, lead: j, myHP: myHP, myEnergy: myEnergy, myShields: c.myShields ?? 0,
                            theirHP: theirHP, theirEnergy: theirEnergy, theirActive: theirActive, theirShields: c.opponentShields ?? 1,
                            locked: true, theirSwitchIn: Int(c.opponentSwitchIn * 1000))
            scored.append((mine[j].speciesName, await score(line, against: fields)))
        }
        guard !Task.isCancelled else { return nil }
        scored.sort { $0.score > $1.score }
        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))" }
        return BattleSwitchAdvice(switchTo: scored[0].name, reason: scored.map { "\($0.name) \(pct($0.score))" }.joined(separator: " vs "))
            .by("rollout", scored.map { BattleOption(label: $0.name, score: $0.score) })
    }

    /// Shield or not, from the whole battle: for each move they may have thrown, the rest of the game is
    /// played out from both outcomes — shielded, or taken (a KO brings in the best of our others, which may
    /// farm their spent-energy Pokémon down) — with the learned shield / switch / farm policies, against
    /// opponent teams completed from the meta. So "it would faint you" isn't an automatic shield: losing
    /// the Pokémon can be the better line. Slow (tens of 3v3 battles per move): run it off the main thread.
    /// Nil when the state can't be set up (team / opponent unknown); then the quick call stands.
    func shieldByRollout(_ c: BattleSituation) async -> BattleShieldAdvice? {
        guard !Task.isCancelled else { return nil }
        if let left = c.myShields, left <= 0 { return BattleShieldAdvice(shield: false, reason: "no shields left").by("no-shields") }
        // Search the actual remaining team first, including on neutral, nonlethal hits. The learned
        // policy must not spend a shield that belongs to a proven farm-down / back-line continuation.
        if let advice = winningShield(c) { return advice }
        // Last against last is a 1v1 the quick call solves outright (`endgameShield`); sampled games only add noise.
        if c.isLastVsLast { return nil }
        guard let state = rolloutState(c) else { return nil }
        let mine = state.mine, myHP = state.myHP, myEnergy = state.myEnergy, myActive = state.myActive
        let them = state.them, revealed = state.revealed, theirHP = state.theirHP, theirEnergy = state.theirEnergy
        let theirActive = state.theirActive, theirSize = state.theirSize

        guard let fields = sampleFields(c, revealed: revealed, size: theirSize) else { return nil }

        let (candidates, odds) = incoming(them, me: mine[myActive], c)
        let myShields = c.myShields ?? 1, theirShields = c.opponentShields ?? 1

        struct Outcome { var name: String; var shield: Double; var take: Double; var lethal: Bool; var next: String? }
        var outcomes: [Outcome] = []
        for move in candidates {
            guard !Task.isCancelled else { return nil }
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
            func play(team: [BattlePokemon], lead: Int, hp: [Int: Double], energy: [Int: Int], shields: Int, shielded: Bool) async -> Double {
                var theirE = theirEnergy, theirBuffs: [Int: [Int]] = [:], myBuffs: [Int: [Int]] = [:]
                theirE[theirActive] = energyAfter
                if certain {
                    switch move.buffTarget {
                    case "self", "both": theirBuffs[theirActive] = Self.add([0, 0], buffs)
                    case "opponent": if !shielded, team.indices.contains(lead), lead == myActive { myBuffs[lead] = Self.add([0, 0], buffs) }
                    default: break
                    }
                }
                return await score(Line(team: team, lead: lead, myHP: hp, myEnergy: energy, myShields: shields, myBuffs: myBuffs,
                                  theirHP: theirHP, theirEnergy: theirE, theirActive: theirActive,
                                  theirShields: theirShields, theirBuffs: theirBuffs,
                                  mySwitchIn: Int(c.mySwitchIn * 1000), theirSwitchIn: Int(c.opponentSwitchIn * 1000)), against: fields)
            }

            // Shielded: a chip of 1 HP, one shield fewer.
            var shieldHP = myHP
            shieldHP[myActive] = max(0.01, (c.myHP ?? 1) - 1 / Double(max(me.stats.hp, 1)))
            let shield = await play(team: mine, lead: myActive, hp: shieldHP, energy: myEnergy, shields: myShields - 1, shielded: true)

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
                        let score = await play(team: team, lead: others.firstIndex(of: o)!, hp: remap(myHP), energy: remapE(myEnergy),
                                         shields: myShields, shielded: false)
                        if score > best { best = score; next = mine[o].speciesName }
                    }
                    take = best
                }
            } else {
                var takeHP = myHP
                takeHP[myActive] = max(0.01, Double(me.hp - damage) / Double(max(me.stats.hp, 1)))
                take = await play(team: mine, lead: myActive, hp: takeHP, energy: myEnergy, shields: myShields, shielded: false)
            }
            outcomes.append(Outcome(name: move.name, shield: shield, take: take, lethal: lethal, next: next))
        }
        guard !Task.isCancelled else { return nil }
        // Only a hit that would faint us is the rollouts' call (take the KO and farm with the next one, or
        // not): elsewhere the quick 1v1 call matched the human far better (30/44 vs 20/44 on 11 HUD sessions).
        let superEffective = zip(candidates, odds).contains { move, p in
            p >= Self.rolloutSuperEffectiveOdds && (c.opponentAlive ?? theirSize) > 1
                && TypeChart.effectiveness(moveType: move.type, targetTypes: mine[myActive].types) > 1.01
        }
        guard outcomes.contains(where: \.lethal) || superEffective || !Self.rolloutsOnlyForKOs else { return nil }

        // No clear difference either way (often: the game's decided whatever we do): no opinion, the 1v1 call stands.
        guard outcomes.contains(where: { abs($0.shield - $0.take) >= Self.rolloutMargin }) else { return nil }

        func pct(_ x: Double) -> String { "\(Int((x * 100).rounded()))" }
        let wantShield = outcomes.filter { $0.shield - $0.take >= Self.rolloutMargin }
        // Brought in by a super-effective hit, not a KO: the rollouts may only add a shield (ours is needed later),
        // never call one off — 32 sampled games are too noisy to overrule the quick call there. Live 2026-11-24 they
        // scored a double super-effective Energy Ball on Gastrodon 10 vs 10 and talked the net's shield out of it.
        if !outcomes.contains(where: \.lethal), wantShield.isEmpty { return nil }
        let detail = outcomes.map { "\($0.name) \(pct($0.shield)) vs \(pct($0.take))" }.joined(separator: ", ")
        let options = zip(outcomes, odds).flatMap { o, p in
            [BattleOption(label: "\(o.name) shield", score: o.shield, odds: p), BattleOption(label: "\(o.name) tank", score: o.take, odds: p)]
        }
        if wantShield.count == outcomes.count {
            return BattleShieldAdvice(shield: true, reason: "3v3 shield vs tank: \(detail)").by("rollout", options)
        }
        if wantShield.isEmpty {
            if let ko = outcomes.first(where: { $0.lethal }), let next = ko.next {
                return BattleShieldAdvice(shield: false, reason: "tank the KO, \(next) comes in: \(detail)").by("rollout", options)
            }
            return BattleShieldAdvice(shield: false, reason: "3v3 shield vs tank: \(detail)").by("rollout", options)
        }
        // Mixed: a lethal one that's clearly worth it is shielded; else shield when the moves worth it are the likelier.
        if wantShield.contains(where: \.lethal) {
            return BattleShieldAdvice(shield: true, reason: "3v3, a KO worth shielding: \(detail)").by("rollout", options)
        }
        let shieldOdds = zip(outcomes, odds).filter { o, _ in o.shield - o.take >= Self.rolloutMargin }.map(\.1).reduce(0, +)
        if shieldOdds >= 0.5 {
            return BattleShieldAdvice(shield: true, reason: "3v3, likely \(wantShield.map(\.name).joined(separator: " / ")): \(detail)").by("rollout", options)
        }
        return BattleShieldAdvice(shield: false, reason: "3v3, likely the lighter one: \(detail)").by("rollout", options)
    }

    /// The opponent teams every option is played against (the same ones for each, so the gap between
    /// options is signal): the revealed ones filled from the meta. Seeded from the names (stable across
    /// runs, unlike `hashValue`), so a replay gives the same calls.
    private func sampleFields(_ c: BattleSituation, revealed: [BattlePokemon], size: Int) -> [[BattlePokemon]]? {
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
        /// Our lead comes in on a quick swap: it loses the swap's turn (`ThreeVThreeBattle.quickSwapTurns`).
        var swappingIn = false
        /// Remaining live switch cooldowns; shield comparisons must not invent an immediate escape.
        var mySwitchIn: Int?
        var theirSwitchIn: Int?
    }

    /// The line's blended score (wins + HP margin, as `BattleCoach.Option.score`), averaged over `fields`,
    /// playing both sides with the learned shield / switch / farm policies.
    private func score(_ line: Line, against fields: [[BattlePokemon]]) async -> Double {
        let shieldNet = nets.shield, switchNet = nets.switch, farmNet = nets.farm
        guard !Task.isCancelled else { return 0 }
        let scores = await Self.parallelMap(fields.count) { k in
            var battle = ThreeVThreeBattle(
                teamA: line.team, teamB: fields[k], leadA: line.lead, leadB: line.theirActive,
                shieldsA: line.myShields, shieldsB: line.theirShields, switchPolicy: .bestMatchup,
                optimalShields: false, voluntarySwitching: true, learnedShieldNet: shieldNet)
            battle.teamASwitchLockedAtStart = line.locked
            battle.startingSwitchCooldownA = line.swappingIn ? nil : line.mySwitchIn
            battle.startingSwitchCooldownB = line.theirSwitchIn
            battle.teamASwappingIn = line.swappingIn
            battle.startingHpFractionA = line.myHP
            battle.startingHpFractionB = line.theirHP
            battle.startingEnergyA = line.myEnergy
            battle.startingEnergyB = line.theirEnergy
            battle.startingStatBuffsA = line.myBuffs
            battle.startingStatBuffsB = line.theirBuffs
            if let switchNet { battle.switchDecisionHook = { switchNet.decide($0) } }
            battle.applyFarmNet(farmNet)
            battle.applyLearnedThrows(learnedThrow)
            let r = battle.run()
            let win: Double = switch r.winner { case .teamA: 1; case .tie: 0.5; case .teamB: 0 }
            let size = Double(max(line.team.count, fields[k].count))
            let rating = min(max(500 + 500 * (r.hpRemainingA - r.hpRemainingB) / size, 0), 1000)
            return win * 0.75 + rating / 1000 * 0.25
        }
        return scores.reduce(0, +) / Double(max(scores.count, 1))
    }

    /// Our active Pokémon's team index (by the moves on its buttons, else its name).
    private func ourIndex(_ c: BattleSituation) -> Int? {
        guard let p = ourPokemon(c) else { return nil }
        return team.firstIndex { $0.battler.speciesId == p.speciesId }
    }

    /// Team members still alive: all but those the roster says fainted (`rosterMembers`).
    private func aliveMembers(_ c: BattleSituation, active: Int) -> [Int] {
        let slots = rosterMembers(c)
        let faintedMembers = Set(c.myFainted.compactMap { slots[$0] })
        var alive = team.indices.filter { $0 == active || !faintedMembers.contains($0) }
        // Faints on a slot no member could be pinned to: drop from the end until the count fits.
        // The header can see a faint before the roster can assign it to a slot. All rollouts, not only the
        // endgame display, must honor that count or they can spend a shield assuming a dead counter survives.
        let expected = min(3 - c.myFainted.count, c.myAlive ?? 3)
        while alive.count > max(expected, 1), let drop = alive.last(where: { $0 != active }) { alive.removeAll { $0 == drop } }
        return alive
    }

    /// The team member in each party slot: by name (nickname prefix) first, then by elimination — one slot and
    /// one member left over pair up, and otherwise a leftover slot takes the member at its own index (the party
    /// is in team order). The party screen's name needn't be the team's species: "Togetic335" for a Togekiss
    /// on the team matched nothing, so its faint went to the last member and the advice switched to it.
    private func rosterMembers(_ c: BattleSituation) -> [Int: Int] {
        var slots: [Int: Int] = [:]
        for (i, name) in c.myRoster.enumerated() {
            guard let name else { continue }
            if let m = team.indices.first(where: { !slots.values.contains($0) && member($0, isNamed: name) }) { slots[i] = m }
        }
        var spareSlots = c.myRoster.indices.filter { slots[$0] == nil }
        let spareMembers = team.indices.filter { !slots.values.contains($0) }
        if spareSlots.count == 1, spareMembers.count == 1 {
            slots[spareSlots[0]] = spareMembers[0]
            spareSlots = []
        }
        for i in spareSlots where spareMembers.contains(i) && !slots.values.contains(i) { slots[i] = i }
        return slots
    }

    private func member(_ m: Int, isNamed name: String) -> Bool {
        let key = PokemonNameMatching.speciesKey(name)
        return team[m].names.contains { PokemonNameMatching.speciesKey($0).hasPrefix(key) || PokemonNameMatching.matches($0, name) }
    }

    private func benchHP(_ c: BattleSituation, member m: Int) -> Double? {
        let slots = rosterMembers(c)
        return c.myBenchHP.first { index, _ in slots[index] == m }?.value
    }

    /// Banked energy for a benched member, by its charged moves.
    private func energy(_ c: BattleSituation, member m: Int) -> Double? {
        let names = team[m].battler.chargedMoves.map(\.name)
        return c.myEnergies.first { e in e.moves.contains { move in names.contains { ObservationTextMatching.sameMove($0, move) } } }?.energy
    }

    /// `body(0..<count)` across the cores, results in order.
    private static func parallelMap(_ count: Int, _ body: @escaping @Sendable (Int) -> Double) async -> [Double] {
        await withTaskGroup(of: (Int, Double).self) { group in
            for index in 0..<count {
                group.addTask { (index, Task.isCancelled ? 0 : body(index)) }
            }
            // Only the parent mutates the array. Preserve sample order so floating
            // point aggregation stays deterministic regardless of task completion.
            var values = [Double](repeating: 0, count: count)
            for await (index, value) in group { values[index] = value }
            return values
        }
    }

    private static func add(_ a: [Int], _ b: [Int]) -> [Int] {
        [min(max(a[0] + b[0], -4), 4), min(max(a[1] + b[1], -4), 4)]
    }

    func charge(_ c: BattleSituation) -> BattleThrowAdvice? {
        guard var me = ourPokemon(c), var them = theirPokemon(c) else { return nil }
        me.startingShields = c.myShields ?? 1
        them.startingShields = c.opponentShields ?? 1
        me.startHp = Self.hp(c.myHP, of: me)
        them.startHp = Self.hp(c.opponentHP, of: them)
        // Our fast moves that land before the tap does (`lookAhead`): a full move's energy is ours by then.
        let landing = me.fastMove.cooldown > 0 ? Int(c.lookAhead * 1000) / me.fastMove.cooldown : 0
        me.startEnergy = min(100, Int((c.myEnergy ?? 0).rounded()) + landing * me.fastMove.energyGain)
        them.startEnergy = Int((c.opponentEnergy ?? 0).rounded())
        // A Cramorant holding prey (seen use Surf / Dive): the engine knows what a charged hit on it costs.
        if let prey = c.opponentPrey, them.hasGulpMissile { them.startGulpMissileForm = prey ? .gulping : .gorging }
        me.reset(opponent: them)
        them.reset(opponent: me)
        me.index = 0
        them.index = 1
        // Throw timing (hold until their fast move lands) needs their fast-move phase: only when the HP bar
        // has locked it (`OpponentTracker.fastMoveRemaining` is nil otherwise).
        me.optimizeMoveTiming = c.opponentCooldown != nil
        // Mid-move, in whole turns: the engine's timing logic works in 500 ms steps.
        them.cooldown = c.opponentCooldown.map { Int(($0 / 0.5).rounded()) * 500 } ?? 0
        let battle = Battle(me, them)
        // The look-ahead energy above is useful for planning, but an emergency throw must be affordable now.
        var current = me
        current.energy = Int((c.myEnergy ?? 0).rounded())
        if let urgent = ThrowRules.urgentThrow(current, them, decisionDelay: c.lookAhead) {
            return BattleThrowAdvice(move: urgent.move, reason: urgent.reason, decider: "urgent-throw")
        }
        let call: ThrowRules.Call
        if let learnedThrow {
            // What a blind player knows (the nets were trained on it): the opponent as believed, the counts left.
            let view = BlindView(opponent: them, opponentSeenMoves: [], opponentsRevealed: c.opponents.count,
                                 myOthersAlive: max(0, 2 - c.myFainted.count),
                                 opponentOthersAlive: max(0, (c.opponentAlive ?? 3) - 1))
            call = learnedThrow.decide(battle, me: me, view: view, opponentEnergyKnown: c.opponentEnergy != nil)
        } else {
            call = ThrowRules.decide(battle, me: me, them: them, opponentEnergyKnown: c.opponentEnergy != nil)
        }
        if call.move != nil, let farm = farmCatcher(c, me: me, them: them) { return farm }
        if call.move != nil, let watch = catchWatch(c, me: me, them: them) { return watch }
        let efficient = ThrowRules.replacingDominatedMove(call, me: current, them: them)
        return BattleThrowAdvice(move: efficient.move, reason: efficient.reason, undercharge: efficient.undercharge,
                                 decider: learnedThrow != nil ? "throw-net" : "throw-rules")
    }

    /// Search the known remaining teams with their carried resources. Run off the main thread.
    /// Nil when the remaining roster or the required current-state readings are unavailable.
    func endgame(_ c: BattleSituation, budget: Int = EndgameSolver.defaultBudget) -> EndgameSolver.Call? {
        guard !Task.isCancelled else { return nil }
        guard let state = endgameState(c) else { return nil }
        let analysis = EndgameSolver.analyze(state, budget: budget)
        // Do not delay a live directive for repeated energy-sensitivity searches.
        let call = EndgameSolver.call(analysis, state: state)
        guard call.winnable == false, let low = lowEnergy(c), let lowState = endgameState(low),
              lowState.them.startEnergy < state.them.startEnergy
                || zip(lowState.theirBench, state.theirBench).contains(where: { $0.startEnergy < $1.startEnergy }) else { return call }
        // Their energy is counted high (the move in flight at every pause). With none at the high count, a line that
        // wins at the low one is still the one to play: every line loses if they really have that much.
        let lowAnalysis = EndgameSolver.analyze(lowState, budget: budget)
        guard !lowAnalysis.wins.isEmpty else { return call }
        var lowCall = EndgameSolver.call(lowAnalysis, state: lowState)
        let name = state.them.speciesName
        lowCall.text = String(localized: "Win con if \(name) has ≤\(lowState.them.startEnergy) energy (counted \(lowState.them.startEnergy)–\(state.them.startEnergy)): \(lowAnalysis.line.joined(separator: " → "))",
                              comment: "Battle HUD: a winning line that needs the opponent's energy at the low end of its estimate")
        lowCall.energyNote = String(localized: "at the high count: \(call.text)", comment: "Battle HUD: the endgame call if the opponent's energy is at the high end")
        return lowCall
    }

    /// `c` with every opponent's energy at its lower count; nil when it isn't tracked.
    private func lowEnergy(_ c: BattleSituation) -> BattleSituation? {
        guard let low = c.opponentEnergyLow else { return nil }
        var s = c
        s.opponentEnergy = low
        for i in s.opponents.indices { if let e = s.opponents[i].energyLow { s.opponents[i].energy = e } }
        return s
    }

    /// The solver's state from the tracked one. Nil unless both HP bars have been read: a bar missed (after a
    /// minigame) would otherwise count as full, and the search's answer is only as good as its HP.
    func endgameState(_ c: BattleSituation) -> EndgameSolver.State? {
        guard let setup = rolloutState(c) else { return nil }
        return searchState(c, setup)
    }

    private func searchState(_ c: BattleSituation, _ setup: RolloutState) -> EndgameSolver.State? {
        var s = setup
        guard c.hasKnownRemainingTeam, c.myHP != nil, c.opponentHP != nil,
              s.revealed.count == c.opponentAlive else { return nil }
        if s.revealed.count > 1 {
            guard c.myEnergy != nil, c.opponentEnergy != nil, c.myShields != nil, c.opponentShields != nil,
                  s.revealed.indices.allSatisfy({ s.theirHP[$0] != nil }) else { return nil }
        }
        // The header's count beats the roster's faints (live 145629: a faint the roster missed left a fainted
        // Gastrodon on the bench, and the search found wins through it). Drop from the end, as `aliveMembers` does.
        if let alive = c.myAlive {
            while s.mine.count > max(alive, 1), let drop = s.mine.indices.last(where: { $0 != s.myActive }) {
                s.mine.remove(at: drop)
                s.myHP = Self.shifted(s.myHP, removing: drop)
                s.myEnergy = Self.shifted(s.myEnergy, removing: drop)
                if drop < s.myActive { s.myActive -= 1 }
            }
        }
        var mine = s.mine, hp: [Int] = []
        for i in mine.indices {
            mine[i].startEnergy = min(max(s.myEnergy[i] ?? 0, 0), 100)
            mine[i].startStatBuffs = [0, 0]
            let full = mine[i].stats.hp
            let left = s.myHP[i].map { max(1, Int((min(max($0, 0), 1) * Double(full)).rounded())) } ?? full
            mine[i].startHp = left
            hp.append(left)
        }
        var them = s.them
        let full = them.stats.hp
        let theirHP = c.opponentHP.map { max(1, Int((min(max($0, 0), 1) * Double(full)).rounded())) } ?? full
        them.startHp = theirHP
        them.startEnergy = min(max(Int((c.opponentEnergy ?? s.theirEnergy[s.theirActive].map(Double.init) ?? 0).rounded()), 0), 100)
        them.startStatBuffs = [0, 0]
        var state = EndgameSolver.State(mine: mine, hp: hp, active: s.myActive, them: them, theirHP: theirHP,
                                        myShields: c.myShields ?? 0, theirShields: c.opponentShields ?? 0)
        state.switchUnlockAt = Int(c.mySwitchIn * 1000)
        state.theirSwitchUnlockAt = Int(c.opponentSwitchIn * 1000)
        for i in s.revealed.indices where i != s.theirActive {
            var opponent = s.revealed[i]
            opponent.startHp = Self.hp(s.theirHP[i], of: opponent)
            opponent.startEnergy = min(max(s.theirEnergy[i] ?? 0, 0), 100)
            state.theirBench.append(opponent)
        }
        state.time = Int((c.battleElapsed ?? 0) * 1000)
        state.switchUnlockAt += state.time
        state.theirSwitchUnlockAt += state.time
        if let cooldown = c.opponentCooldown, cooldown > 0 {
            let remaining = min(them.fastMove.cooldown, Int(ceil(cooldown / 0.5)) * 500)
            state.carried[1] = .init(elapsedTurns: max(0, (them.fastMove.cooldown - remaining) / 500), cooldown: remaining)
        }
        return state
    }

    /// Unlike the net, this compares winning continuations with the same shield choice for every
    /// candidate move. Never uses a future move banner to decide whether to shield now.
    func winningShield(_ c: BattleSituation, budget: Int = EndgameSolver.defaultBudget) -> BattleShieldAdvice? {
        guard !Task.isCancelled else { return nil }
        guard let state = endgameState(c), state.myShields > 0 else { return nil }
        var me = state.mine[state.active], them = state.them
        me.reset(opponent: them)
        them.reset(opponent: me)
        let incoming = incoming(them, me: me, c).moves
        let indices = incoming.compactMap { move in state.them.chargedMoves.firstIndex(where: { $0.moveId == move.moveId }) }
        let analysis = EndgameSolver.analyzeShield(state, moves: indices, budget: budget)
        guard let shield = analysis.decision else { return nil }
        return BattleShieldAdvice(shield: shield, reason: shield
                                  ? String(localized: "win con: shielding preserves a winning continuation", comment: "Battle bot shield advice from a search of the known teams")
                                  : String(localized: "win con: take the hit and keep the shield", comment: "Battle bot found a winning continuation without shielding"))
            .by("endgame-solver")
    }

    /// `values` keyed by team index with `index` taken out: the ones after it move down one.
    private static func shifted<T>(_ values: [Int: T], removing index: Int) -> [Int: T] {
        Dictionary(uniqueKeysWithValues: values.compactMap { k, v in k == index ? nil : (k > index ? k - 1 : k, v) })
    }

    /// A benched opponent at most this share of its HP is one they'd sacrifice to catch a charged move.
    static let catchHP = 0.25
    /// Our fast moves past the moment a throw became ready that the catch watch holds for.
    static let catchFarmMoves = 2

    /// The catcher came in (a nearly fainted one, just swapped in by choice): our fast moves finish it in
    /// `catchFarmMoves`, so a charged move on it is the energy they swapped it in to waste — farm it, unless what it
    /// can throw meanwhile (and its fast moves) would faint us. (ThrowRules' `finisherNow` throws the cheapest lethal
    /// move whenever they can throw.)
    private func farmCatcher(_ c: BattleSituation, me: BattlePokemon, them: BattlePokemon) -> BattleThrowAdvice? {
        guard let hp = c.opponentHP, hp <= Self.catchHP, (c.opponentAlive ?? 0) >= 2, c.opponentSwitchIn > 0,
              let inFor = c.opponentInFor, inFor < 10, me.fastMove.cooldown > 0 else { return nil }
        let ourFast = DamageCalculator.damage(me, them, me.fastMove)
        guard ourFast > 0 else { return nil }
        let moves = Int(ceil(Double(them.hp) / Double(ourFast)))
        guard moves <= Self.catchFarmMoves else { return nil }
        let window = Double(me.fastMove.cooldown * moves) / 1000
        let hits = Int(ceil(window / (Double(max(them.fastMove.cooldown, 500)) / 1000)))
        let fast = DamageCalculator.damage(them, me, them.fastMove) * hits
        let worst = them.chargedMoves.filter { $0.energy <= them.energy + hits * them.fastMove.energyGain }
            .map { me.shields > 0 ? 0 : DamageCalculator.damage(them, me, $0) }.max() ?? 0
        guard fast + worst < me.hp else { return nil }
        return BattleThrowAdvice(move: nil, reason: "farm the catcher: \(me.fastMove.name) KOs \(c.opponent) in \(moves), keep the charged move").by("farm-catcher")
    }

    /// The catch: they've saved a nearly fainted Pokémon, have no shields, and sit on energy they could have
    /// thrown — they're waiting for our throw to swap that one in and let it soak the move (live 115440: Gyarados
    /// at 14% caught Melmetal's Dynamic Punch meant for Palkia; a sixth Thunder Shock would have hit it instead and
    /// farmed it down). Throw in the middle of their fast move (they can't swap before it lands; never with a
    /// one-turn move), else farm `catchFarmMoves` more fast moves first. Nil: no catch to watch for, or a hold
    /// isn't safe.
    private func catchWatch(_ c: BattleSituation, me: BattlePokemon, them: BattlePokemon) -> BattleThrowAdvice? {
        guard c.opponentShields == 0, c.opponentSwitchIn <= 0, (c.opponentAlive ?? 0) >= 2, let readyFor = c.myReadyFor,
              let cheapest = them.chargedMoves.map(\.energy).min(), them.energy >= cheapest,
              let catcher = c.opponents.indices.filter({ $0 != c.opponentActive && !c.opponents[$0].fainted })
                  .compactMap({ i in c.opponents[i].hp.map { (name: c.opponents[i].name, hp: $0) } })
                  .filter({ $0.hp > 0.02 && $0.hp <= Self.catchHP }).min(by: { $0.hp < $1.hp }) else { return nil }
        let who = "\(catcher.name) (\(Int((catcher.hp * 100).rounded()))%) saved to catch"
        // Mid-move: their move must still be running when the throw lands (`lookAhead` after the call).
        if them.fastMove.cooldown >= 1000, let left = c.opponentCooldown, left >= c.lookAhead + 0.25 { return nil }
        let window = Double(me.fastMove.cooldown) / 1000 * Double(Self.catchFarmMoves)
        guard readyFor < window else { return nil }
        // Only a hold they can't punish: their fast moves over the window, or (no shield left) a charged move
        // they can afford by its end, mustn't faint us.
        let theirFast = Double(max(them.fastMove.cooldown, 500)) / 1000
        let hits = Int(ceil((window - readyFor) / theirFast))
        if DamageCalculator.damage(them, me, them.fastMove) * hits >= me.hp { return nil }
        if me.shields == 0, them.chargedMoves.contains(where: {
            $0.energy <= them.energy + hits * them.fastMove.energyGain && DamageCalculator.damage(them, me, $0) >= me.hp
        }) { return nil }
        let left = max(1, Int(ceil((window - readyFor) / (Double(me.fastMove.cooldown) / 1000))))
        return BattleThrowAdvice(move: nil, reason: "catch watch: \(who), no shields — farm \(left) more" + (them.fastMove.cooldown >= 1000 ? " or throw mid-\(them.fastMove.name)" : "")).by("catch-watch")
    }

    private static func hp(_ fraction: Double?, of pokemon: BattlePokemon) -> Int {
        guard let fraction else { return 0 }   // 0 = full
        return max(1, Int((min(max(fraction, 0), 1) * Double(pokemon.stats.hp)).rounded()))
    }

    /// Ours: the member whose charged moves are on the buttons (most in common), else by name.
    private func ourPokemon(_ c: BattleSituation) -> BattlePokemon? {
        func overlap(_ m: Member) -> Int {
            m.battler.chargedMoves.filter { move in c.myMoves.contains { ObservationTextMatching.sameMove($0, move.name) } }.count
        }
        if let best = team.max(by: { overlap($0) < overlap($1) }), overlap(best) > 0 { return best.battler }
        guard let name = c.myName else { return nil }
        let key = PokemonNameMatching.speciesKey(name)
        return team.first { m in m.names.contains { PokemonNameMatching.speciesKey($0).hasPrefix(key) || PokemonNameMatching.matches($0, name) } }?.battler
    }

    /// Theirs at the rankings' stats and moveset, with the believed fast move and the moves seen.
    private func theirPokemon(_ c: BattleSituation) -> BattlePokemon? {
        opponentPokemon(name: c.opponent, form: c.opponentForm, fastMove: c.opponentFastMove, seenMoves: c.opponentSeenMoves,
                        shields: c.opponentShields, known: c.knownOpponents)
    }

    private func opponentPokemon(name: String, form: String? = nil, fastMove: String?, seenMoves: [String], shields: Int?,
                                 known: [BattleKnownOpponent] = []) -> BattlePokemon? {
        let key = PokemonNameMatching.speciesKey(name)
        // As the HUD has it (exact species and form, moveset, shadow): the believed fast move unless it was
        // picked by hand, and charged moves seen thrown first.
        if let k = known.first(where: { $0.screenKey == key || PokemonNameMatching.matches($0.screenKey, key) }),
           let species = pokemonByName[PokemonNameMatching.speciesKey(k.speciesName)] ?? pokemonByName.values.first(where: { $0.speciesId == k.speciesId }) {
            let fast = k.fastConfirmed ? k.fastMoveId : (fastMove.flatMap { moveIdsByName[ObservationTextMatching.moveKey($0)] } ?? k.fastMoveId)
            var charged = seenMoves.compactMap { name in
                species.chargedMoves.first { id in moves[id].map { ObservationTextMatching.sameMove($0.name, name) } ?? false }
            }
            for id in k.chargedMoveIds where !charged.contains(id) { charged.append(id) }
            let combatant = MatchupSimulator.Combatant(species: species, shadow: k.shadow, fastMoveId: fast, chargedMoveIds: charged)
            let entry = entries[k.shadow ? "\(species.speciesId)_shadow" : species.speciesId] ?? entries[species.speciesId]
            if let stats = entry?.stats.map({ BattlePokemon.Stats(atk: $0.atk, def: $0.def, hp: Int($0.hp)) })
                ?? MatchupSimulator.optimalStats(for: combatant, cpCap: cpCap) {
                return MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: moves, shields: shields ?? 1)
            }
        }
        // The form the opponent model resolved from the CP, icons and moves seen ("Kyurem" → Kyurem (White)).
        // Else forms show without theirs ("Gourgeist" is "Gourgeist (Average)"): a ranked one starting with the name.
        guard let species = form.flatMap({ pokemonByName[PokemonNameMatching.speciesKey($0)] })
                ?? pokemonByName[key]
                ?? pokemonByName.first(where: { PokemonNameMatching.matches($0.key, key) })?.value
                ?? pokemonByName.filter({ key.count >= 4 && $0.key.hasPrefix(key) })
                    .min(by: { (entries[$0.value.speciesId] == nil ? 1 : 0, $0.key.count) < (entries[$1.value.speciesId] == nil ? 1 : 0, $1.key.count) })?.value
        else { return nil }
        let entry = entries[species.speciesId]
        let fast = fastMove.flatMap { moveIdsByName[ObservationTextMatching.moveKey($0)] }
            ?? entry?.moveset.first ?? species.fastMoves.first
        let seen = seenMoves.compactMap { name in
            species.chargedMoves.first { id in moves[id].map { ObservationTextMatching.sameMove($0.name, name) } ?? false }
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

// MARK: - Learned battle net

/// The learned net's call at one decision, phrased as the coach's calls are ("throw X", "hold", "shield",
/// "not shield", "stay", "switch to X", "pick X").
nonisolated struct BattleNetCall: Equatable, Sendable {
    var intended: String
    /// The net's probability for that action.
    var probability: Double
    /// Its expected result from here (−1 loss … +1 win).
    var value: Double
}

nonisolated extension BattleAdvisor {
    /// What the learned battle net would do. `kind` `.switch` with `fainted` set is a forced pick. Nil: no net,
    /// or the state is missing something it needs (our active Pokémon, the opponent, a species outside its prior).
    func netCall(_ kind: PublicBattleNet.Kind, _ c: BattleSituation, fainted: String? = nil) -> BattleNetCall? {
        guard let net = publicNet else { return nil }
        let forced = kind == .switch && fainted != nil
        let active: Int?
        if let fainted {
            let key = PokemonNameMatching.speciesKey(fainted)
            active = team.indices.first { m in team[m].names.contains { PokemonNameMatching.speciesKey($0).hasPrefix(key) || PokemonNameMatching.matches($0, fainted) } }
        } else {
            active = ourIndex(c)
        }
        guard let active, let them = theirPokemon(c) else { return nil }
        let alive = Set(aliveMembers(c, active: active))
        func id(_ p: BattlePokemon) -> String { p.shadow && !p.speciesId.hasSuffix("_shadow") ? p.speciesId + "_shadow" : p.speciesId }
        func bar(_ hp: Double?) -> Double { (10 * min(max(hp ?? 1, 0), 1)).rounded() / 10 }
        func moveIds(_ names: [String]) -> [String] {
            var ids: [String] = []
            for name in names { if let id = moveIdsByName[ObservationTextMatching.moveKey(name)], !ids.contains(id) { ids.append(id) } }
            return Array(ids.prefix(2))
        }
        let own = team.indices.map { m -> KnownCombatantState in
            let b = team[m].battler
            let hp = m == active ? (forced ? 0 : c.myHP ?? 1) : benchHP(c, member: m) ?? 1
            let energy = m == active ? c.myEnergy : self.energy(c, member: m)
            return KnownCombatantState(species: id(b), fast: b.fastMove.moveId, charged: b.chargedMoves.map(\.moveId),
                                       attack: b.stats.atk, defense: b.stats.def, maxHP: b.stats.hp, hp: min(max(hp, 0), 1),
                                       energy: min(100, max(0, Int((energy ?? 0).rounded()))), buffs: [0, 0],
                                       alive: m == active ? !forced : alive.contains(m))
        }
        let opponent = PublicBattleNet.Seen(species: id(them), hpBar: bar(c.opponentHP), charged: moveIds(c.opponentSeenMoves),
                                            knownFainted: false)
        // Every one seen (the active one as it is now), as the training ledger keeps them: by species id.
        var history: [String: PublicBattleNet.Seen] = [:]
        for (i, o) in c.opponents.enumerated() {
            guard i != c.opponentActive, let p = opponentPokemon(name: o.name, form: o.form, fastMove: o.fastMove,
                                                                 seenMoves: o.seenMoves, shields: c.opponentShields,
                                                                 known: c.knownOpponents) else { continue }
            history[id(p)] = .init(species: id(p), hpBar: o.fainted ? 0 : bar(o.hp), charged: moveIds(o.seenMoves), knownFainted: o.fainted)
        }
        history[opponent.species] = opponent
        let clock = Int(((c.battleElapsed ?? 0) * 1000).rounded())
        let timing = kind == .switch
            ? SwitchTiming(ownCooldown: forced ? Int((c.mySwitchIn * 1000).rounded()) : 0,
                           opponentCooldown: Int((c.opponentSwitchIn * 1000).rounded()), ownFast: nil, opponentFast: nil,
                           afterChargedMove: false)
            : SwitchTiming(ownCooldown: 0, opponentCooldown: 0, ownFast: nil, opponentFast: nil, afterChargedMove: false)
        let observation = PublicBattleNet.Observation(
            own: own, active: active, ownShields: c.myShields ?? 1, opponentShields: c.opponentShields ?? 1, opponent: opponent,
            history: history.values.sorted { $0.species < $1.species }.suffix(3).map { $0 },
            opponentOthers: min(2, max(0, (c.opponentAlive ?? 3) - 1)), mandatory: forced,
            locked: kind == .switch && timing.opponentCooldown > 0, clock: clock, timing: timing,
            styleMemory: netStyle(c, net: net, current: opponent, clock: clock))
        let legal: [Int]
        switch kind {
        case .throw:
            let ready = team[active].battler.chargedMoves.indices.filter { i in
                c.myReady.contains { ObservationTextMatching.sameMove($0, team[active].battler.chargedMoves[i].name) }
            }
            guard !ready.isEmpty else { return nil }
            legal = [0] + ready.map { $0 + 1 }
        case .shield:
            legal = (c.myShields ?? 0) > 0 ? [0, 1] : [0]
        case .switch:
            legal = observation.switchLegal
        }
        guard !legal.isEmpty, let decision = net.decide(.init(observation: observation, kind: kind, legal: legal,
                                                               opportunity: kind == .shield ? c.shieldOpportunity : 0))
        else { return nil }
        let a = decision.action
        let intended: String
        switch kind {
        case .throw: intended = a == 0 ? "hold" : "throw \(team[active].battler.chargedMoves[a - 1].name)"
        case .shield: intended = a == 1 ? "shield" : "not shield"
        case .switch:
            let name = a == 0 ? nil : team[observation.backups[a - 1]].names[0]
            intended = forced ? "pick \(name ?? "?")" : name.map { "switch to \($0)" } ?? "stay"
        }
        return BattleNetCall(intended: intended, probability: decision.probabilities[a], value: decision.value)
    }

    /// The opponent's visible play so far (`BattleSituation.publicEvents`), as the net's training observer kept it.
    private func netStyle(_ c: BattleSituation, net: PublicBattleNet, current: PublicBattleNet.Seen, clock: Int) -> PublicBattleNet.Style {
        var style = PublicBattleNet.Style()
        var species: String?
        func ms(_ t: TimeInterval) -> Int { max(0, Int((t * 1000).rounded())) }
        for event in c.publicEvents ?? [] {
            switch event {
            case .visible(let t, let name, let hp, let shields):
                let p = opponentPokemon(name: name, fastMove: nil, seenMoves: [], shields: nil, known: c.knownOpponents)
                species = p.map { $0.shadow && !$0.speciesId.hasSuffix("_shadow") ? $0.speciesId + "_shadow" : $0.speciesId } ?? name
                style.visible(species: species ?? name, hp: hp, shields: shields, at: ms(t))
            case .running(let t):
                style.running(at: ms(t))
            case .chargeStarted(let t, let ours):
                style.chargeStarted(ours: ours, at: ms(t))
            case .chargeResolved(let t, let name):
                guard let move = moveIdsByName[ObservationTextMatching.moveKey(name)].flatMap({ net.move($0) }) else { continue }
                style.chargeResolved(move, ranked: species.map { net.publicMoves(of: $0) } ?? [], at: ms(t))
            }
        }
        style.visible(species: current.species, hp: current.hpBar, shields: c.opponentShields, at: max(clock, style.clock))
        return style
    }
}
