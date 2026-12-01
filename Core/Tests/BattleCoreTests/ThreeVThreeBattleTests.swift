//
//  ThreeVThreeBattleTests.swift
//  PokePartyTests
//
//  Tests for the Milestone 2 3v3 orchestrator. Uses synthetic Pokémon so the
//  tests need no network / gamemaster data.
//

import BattleCore
import Testing
@testable import BattleCore

private func makeMove(_ id: String, type: String, power: Int, energy: Int, gain: Int) -> BattleMove {
    BattleMove(from: Move(moveId: id, name: id, type: type, power: power, energy: energy,
                          energyGain: gain, cooldown: 500, turns: 1,
                          buffs: nil, buffTarget: nil, buffApplyChance: nil))
}

private func makePoke(_ id: String, type: String, atk: Double, def: Double, hp: Int) -> BattlePokemon {
    BattlePokemon(speciesId: id, speciesName: id, types: [type], shadow: false,
                  stats: .init(atk: atk, def: def, hp: hp),
                  fastMove: makeMove("fast_" + id, type: type, power: 3, energy: 0, gain: 4),
                  chargedMoves: [makeMove("cm_" + id, type: type, power: 60, energy: 35, gain: 0)])
}

private func team(_ prefix: String, atk: Double, def: Double, hp: Int) -> [BattlePokemon] {
    ["fire", "water", "grass"].enumerated().map { i, t in
        makePoke("\(prefix)\(i)", type: t, atk: atk, def: def, hp: hp)
    }
}

@Suite struct ThreeVThreeBattleTests {

    @Test func publicChargeBannerFollowsShieldDecisionAndPreservesPhysics() {
        var own = makePoke("own", type: "normal", atk: 100, def: 100, hp: 150)
        own.startingShields = 2
        var enemy = makePoke("enemy", type: "normal", atk: 120, def: 100, hp: 150)
        enemy.startEnergy = 100
        func run(observing: Bool) -> (BattleLog, [String]) {
            let battle = Battle(own, enemy, record: true)
            var events: [String] = []
            if observing {
                battle.publicObservationHook = { event in
                    switch event {
                    case .chargeStarted(_, let actor): events.append("start\(actor)")
                    case .chargeResolved(_, let actor, let move): events.append("banner\(actor):\(move)")
                    case .field(_, let species): #expect(species == ["own", "enemy"])
                    case .running: break
                    }
                }
            }
            battle.shieldPolicy = { side, _, _ in
                if observing {
                    let actor = 1 - side
                    #expect(events.last == "start\(actor)")
                    events.append("shield\(side)")
                }
                return true
            }
            battle.simulate()
            return (battle.makeLog(), events)
        }
        let (observed, events) = run(observing: true)
        let (control, _) = run(observing: false)
        #expect(events.prefix(3) == ["start1", "shield0", "banner1:cm_enemy"])
        #expect(observed.frames == control.frames)
        #expect(observed.ratingA == control.ratingA)
        #expect(observed.ratingB == control.ratingB)
    }

    @Test func publicFieldEventsIncludeReplacementSegments() {
        let a = team("a", atk: 100, def: 100, hp: 50)
        let b = team("b", atk: 110, def: 100, hp: 50)
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, optimalShields: false)
        var fields: [[String]] = []
        var clocks: [Int] = []
        battle.publicObservationHook = { event in
            switch event {
            case .field(let clock, let species): fields.append(species); clocks.append(clock)
            case .running(let clock), .chargeStarted(let clock, _), .chargeResolved(let clock, _, _): clocks.append(clock)
            }
        }
        _ = battle.run()
        #expect(fields.first == ["a0", "b0"])
        #expect(fields.count > 1)
        #expect(fields.contains { $0 != ["a0", "b0"] })
        #expect(clocks == clocks.sorted())
    }

    @Test func knownOwnStateExcludesOpponentDependentMoveCaches() {
        var pokemon = makePoke("own", type: "normal", atk: 100, def: 100, hp: 150)
        let before = KnownCombatantState(pokemon)
        pokemon.fastMove.damage = 999
        pokemon.chargedMoves[0].damage = 999
        #expect(KnownCombatantState(pokemon) == before)
    }

    @Test func publicShieldPromptDoesNotRevealIncomingMoveOrOpponentEnergy() {
        func firstPrompt(power: Int, energy: Int) -> PublicShieldPrompt? {
            let own = makePoke("own", type: "normal", atk: 100, def: 100, hp: 200)
            var enemy = makePoke("enemy", type: "normal", atk: 120, def: 100, hp: 200)
            enemy.chargedMoves = [makeMove("hidden", type: "normal", power: power, energy: 35, gain: 0)]
            var battle = ThreeVThreeBattle(teamA: [own], teamB: [enemy], optimalShields: false)
            battle.startingEnergyB = [0: energy]
            battle.blindPlayers = [{ _, _, _ in nil }, { b, i, _ in
                guard b.pokemon[i].energy >= 35 else { return nil }
                return TimelineAction(type: .charged, actor: i, turn: b.turns, value: 0, priority: b.pokemon[i].priority)
            }]
            var first: PublicShieldPrompt?
            battle.publicShieldDecisionHook = { prompt in
                if prompt.side == 0 && first == nil { first = prompt }
                return false
            }
            _ = battle.run()
            return first
        }
        let a = firstPrompt(power: 20, energy: 35), b = firstPrompt(power: 200, energy: 100)
        #expect(a != nil && b != nil)
        #expect(a?.own == b?.own)
        #expect(a?.opponentSpecies == b?.opponentSpecies)
        #expect(a?.opponentHPBar == b?.opponentHPBar)
        #expect(a?.opponentShields == b?.opponentShields)
        #expect(a?.clock == b?.clock)
        #expect(a?.opportunity == b?.opportunity)
    }

    @Test func resumedBattleUsesRemainingSharedClock() {
        let a = team("A", atk: 100, def: 200, hp: 1000)
        let b = team("B", atk: 100, def: 200, hp: 1000)
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, optimalShields: false)
        battle.startingTime = 239_000
        battle.blindPlayers = [{ _, _, _ in nil }, { _, _, _ in nil }]
        let log = battle.runRecorded()
        #expect(log.result.timedOut)
        #expect(log.result.survivorsA == 3 && log.result.survivorsB == 3)
        #expect(log.segments.first?.log.frames.first?.timeMs == 239_000)
        #expect((log.segments.last?.log.frames.last?.timeMs ?? 0) <= 240_500)
    }

    @Test func forcedReplacementPreservesRemainingSwitchTimers() {
        let a = team("A", atk: 100, def: 100, hp: 200)
        let b = team("B", atk: 200, def: 100, hp: 200)
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, optimalShields: false, voluntarySwitching: true)
        battle.startingTime = 200_000
        battle.startingHpFractionA = [0: 1.0 / 200]
        battle.startingSwitchCooldownA = 5_000
        battle.startingSwitchCooldownB = 17_000
        battle.blindPlayers = [{ _, _, _ in nil }, { _, _, _ in nil }]
        var replacement: SwitchContext?
        battle.switchDecisionHook = { context in
            if context.side == 0 && context.mandatory && replacement == nil { replacement = context }
            return context.mandatory ? .switchTo(SwitchObservation.backups(context)[0]) : .stay
        }
        _ = battle.run()
        #expect(replacement != nil)
        if let context = replacement {
            let elapsed = context.time - 200_000
            #expect(context.timing?.ownCooldown == max(0, 5_000 - elapsed))
            #expect(context.timing?.opponentCooldown == max(0, 17_000 - elapsed))
            #expect(context.timing?.ownFast == nil)
        }
    }

    @Test func resumedPendingAttackStillLandsBeforeTimeout() {
        var a = makePoke("A", type: "normal", atk: 100, def: 100, hp: 1000)
        a.fastMove = BattleMove(from: Move(moveId: "slow", name: "Slow", type: "normal", power: 20,
            energy: 0, energyGain: 0, cooldown: 2500, turns: 5, buffs: nil, buffTarget: nil, buffApplyChance: nil))
        let b = makePoke("B", type: "normal", atk: 100, def: 100, hp: 1000)
        func remainingHP(carried: Bool) -> Double {
            var battle = ThreeVThreeBattle(teamA: [a], teamB: [b], optimalShields: false)
            battle.startingTime = 239_000
            battle.blindPlayers = [{ _, _, _ in nil }, { _, _, _ in nil }]
            if carried { battle.startingPendingFastA = .init(elapsedTurns: 4, cooldown: 500) }
            return battle.run().hpRemainingB
        }
        #expect(remainingHP(carried: true) < remainingHP(carried: false))
    }

    @Test func strongerTeamWins() {
        let a = team("A", atk: 150, def: 115, hp: 160)
        let b = team("B", atk: 128, def: 100, hp: 135)
        let r = ThreeVThreeBattle(teamA: a, teamB: b).run()

        #expect(r.winner == .teamA)
        #expect(r.survivorsB == 0)
        #expect(r.survivorsA > 0)
        #expect(r.ratingA > 500)
        #expect(!r.timedOut)
    }

    @Test func mirrorMatchIsEven() {
        let a = team("X", atk: 140, def: 110, hp: 150)
        let b = team("Y", atk: 140, def: 110, hp: 150)
        let r = ThreeVThreeBattle(teamA: a, teamB: b).run()

        #expect(r.winner == .tie)
        #expect(r.ratingA == 500)
        // Equal teams remain even when separate charged sequences exhaust the clock.
    }

    @Test func battleTerminatesAndBringsInReplacements() {
        // A clearly stronger team should faint several of B's Pokémon, forcing
        // B to bring in replacements (more than one entrance).
        let a = team("A", atk: 160, def: 120, hp: 170)
        let b = team("B", atk: 120, def: 95, hp: 130)
        let r = ThreeVThreeBattle(teamA: a, teamB: b).run()

        #expect(r.entrancesB.count > 1)          // B switched after faints
        #expect(r.entrancesA.first == 0)         // lead A entered first
        #expect(r.survivorsA + r.entrancesA.count <= a.count + 3) // sanity bound
    }

    @Test func shieldsArePerTeamPool() {
        // With only 2 shields per team, a team can never end with more than it started.
        let a = team("A", atk: 150, def: 115, hp: 160)
        let b = team("B", atk: 140, def: 110, hp: 150)
        let r = ThreeVThreeBattle(teamA: a, teamB: b, shieldsA: 2, shieldsB: 2).run()

        #expect(r.shieldsA >= 0 && r.shieldsA <= 2)
        #expect(r.shieldsB >= 0 && r.shieldsB <= 2)
    }

    @Test func bestMatchupBringsInTheCounter() {
        // Team A is all Fire. Team B's lead is Grass (loses to Fire); its bench has a
        // neutral Normal (#1) and a Water counter (#2). Best-matchup switching should
        // bring in the Water counter over the Normal after the Grass lead faints;
        // team-order would bring in the Normal (#1).
        let a = [makePoke("A0", type: "fire", atk: 155, def: 115, hp: 165),
                 makePoke("A1", type: "fire", atk: 150, def: 115, hp: 160),
                 makePoke("A2", type: "fire", atk: 150, def: 115, hp: 160)]
        let b = [makePoke("B0", type: "grass", atk: 120, def: 100, hp: 130),
                 makePoke("B1", type: "normal", atk: 130, def: 110, hp: 150),
                 makePoke("B2", type: "water", atk: 145, def: 115, hp: 160)]

        let best = ThreeVThreeBattle(teamA: a, teamB: b, switchPolicy: .bestMatchup).run()
        #expect(best.entrancesB.count >= 2)
        #expect(best.entrancesB[1] == 2)   // Water counter chosen over Normal

        let ordered = ThreeVThreeBattle(
            teamA: a, teamB: b,
            switchPolicy: .teamOrder).run()
        #expect(ordered.entrancesB.count >= 2)
        #expect(ordered.entrancesB[1] == 1)   // team order brings in the Normal
    }

    @Test func concurrentBattlesKeepTheirOwnBackupRatingPolicy() async {
        let fresh = Self.carriedRatingBattle(false)
        let carried = Self.carriedRatingBattle(true)
        // Full-health ratings prefer Water; its actual 1 HP makes Normal the better backup.
        #expect(fresh.entrancesB.dropFirst().first == 2)
        #expect(carried.entrancesB.dropFirst().first == 1)
        await withTaskGroup(of: (Bool, TeamBattleResult).self) { group in
            for _ in 0..<4 {
                for ratesCarried in [false, true] {
                    group.addTask { (ratesCarried, Self.carriedRatingBattle(ratesCarried)) }
                }
            }
            for await (ratesCarried, result) in group {
                #expect(result == (ratesCarried ? carried : fresh))
            }
        }
    }

    private static func carriedRatingBattle(_ ratesCarried: Bool) -> TeamBattleResult {
        let a = [makePoke("A0", type: "fire", atk: 155, def: 115, hp: 165),
                 makePoke("A1", type: "fire", atk: 150, def: 115, hp: 160),
                 makePoke("A2", type: "fire", atk: 150, def: 115, hp: 160)]
        let b = [makePoke("B0", type: "grass", atk: 120, def: 100, hp: 130),
                 makePoke("B1", type: "normal", atk: 130, def: 110, hp: 150),
                 makePoke("B2", type: "water", atk: 145, def: 115, hp: 160)]
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, shieldsA: 0, shieldsB: 0,
                                       switchPolicy: .bestMatchup)
        battle.startingHpFractionB = [2: 1.0 / 160]
        battle.ratesCarriedState = ratesCarried
        return battle.run()
    }

    @Test func battleRecordsTimeline() {
        let a = makePoke("A", type: "fire", atk: 155, def: 115, hp: 160)
        let b = makePoke("B", type: "grass", atk: 115, def: 100, hp: 130)
        let battle = Battle(a, b, record: true)
        battle.simulate()
        let log = battle.makeLog()

        #expect(!log.frames.isEmpty)
        #expect(log.frames.first?.event == nil)                        // initial frame
        #expect(log.frames.contains { $0.event?.kind == .fast })        // fast moves logged
        #expect(log.frames.contains { $0.event?.kind == .charged })     // charged move logged
        #expect(log.frames.contains { $0.event?.kind == .faint })       // grass faints to fire
        #expect(log.hpA >= 0 && log.hpB == 0)                           // A wins, B fainted
        // Frames are time-ordered.
        let times = log.frames.map(\.timeMs)
        #expect(times == times.sorted())
    }

    @Test func recordingIsOffByDefault() {
        let a = makePoke("A", type: "fire", atk: 150, def: 110, hp: 150)
        let b = makePoke("B", type: "water", atk: 150, def: 110, hp: 150)
        let battle = Battle(a, b)   // no record flag
        battle.simulate()
        #expect(battle.makeLog().frames.isEmpty)
    }

    @Test func recordedTeamBattleHasSegments() {
        let a = team("A", atk: 155, def: 115, hp: 165)
        let b = team("B", atk: 120, def: 95, hp: 130)
        let tlog = ThreeVThreeBattle(teamA: a, teamB: b).runRecorded()

        #expect(!tlog.segments.isEmpty)
        #expect(tlog.result.winner == .teamA)
        #expect(tlog.segments.allSatisfy { !$0.log.frames.isEmpty })
        #expect(tlog.segments.allSatisfy { $0.indexA >= 0 && $0.indexB >= 0 })
        // First segment is the two leads.
        #expect(tlog.segments.first?.indexA == 0)
        #expect(tlog.segments.first?.indexB == 0)
    }

    // MARK: - M8.3 voluntary switching

    @Test func safeSwapSwitchesLosingLead() {
        // A's lead is Grass (loses to B's Fire lead); A has a Water backup that beats
        // Fire. With voluntary switching on, A should safe-swap the lead for the Water
        // counter at the start; with it off, A keeps its lead.
        func teamA() -> [BattlePokemon] {
            [makePoke("A-grass", type: "grass", atk: 120, def: 110, hp: 150),
             makePoke("A-normal", type: "normal", atk: 130, def: 110, hp: 150),
             makePoke("A-water", type: "water", atk: 145, def: 115, hp: 160)]
        }
        func teamB() -> [BattlePokemon] {
            [makePoke("B-fire", type: "fire", atk: 150, def: 115, hp: 160),
             makePoke("B-rock", type: "rock", atk: 130, def: 110, hp: 150),
             makePoke("B-ice", type: "ice", atk: 130, def: 110, hp: 150)]
        }

        let off = ThreeVThreeBattle(teamA: teamA(), teamB: teamB(), voluntarySwitching: false).runRecorded()
        #expect(off.segments.first?.indexA == 0)   // no swap: Grass lead stays in

        let on = ThreeVThreeBattle(teamA: teamA(), teamB: teamB(), voluntarySwitching: true).runRecorded()
        #expect(on.segments.first?.indexA == 2)    // safe-swapped to the Water counter
    }

    @Test func counterSwapPunishesSwitchLockedOpponent() {
        // A's Grass lead safe-swaps out of B's Fire lead into its Water counter at
        // turn 0, which locks A's switch. B's bench holds a Grass that dominates
        // Water, so B should counterswap it in before the first segment plays out.
        func teamA() -> [BattlePokemon] {
            [makePoke("A-grass", type: "grass", atk: 120, def: 110, hp: 150),
             makePoke("A-normal", type: "normal", atk: 130, def: 110, hp: 150),
             makePoke("A-water", type: "water", atk: 145, def: 115, hp: 160)]
        }
        func teamB() -> [BattlePokemon] {
            [makePoke("B-fire", type: "fire", atk: 150, def: 115, hp: 160),
             makePoke("B-normal", type: "normal", atk: 125, def: 105, hp: 140),
             makePoke("B-grass", type: "grass", atk: 145, def: 115, hp: 160)]
        }

        let log = ThreeVThreeBattle(teamA: teamA(), teamB: teamB(), voluntarySwitching: true).runRecorded()
        #expect(log.segments.first?.indexA == 2)   // A safe-swaps to Water
        #expect(log.segments.first?.indexB == 2)   // B counterswaps Grass onto the locked Water
        // Both leads entered before their swaps, so each entrance list starts [0, 2].
        #expect(Array(log.result.entrancesA.prefix(2)) == [0, 2])
        #expect(Array(log.result.entrancesB.prefix(2)) == [0, 2])
    }

    @Test func carriedFastMoveResumesAsIfNeverStopped() {
        // A 4-turn and a 3-turn fast move, so their cycles are out of step. A battle stopped mid-move and
        // continued with the move under way carried over (and each side's cooldown) must play out exactly like
        // one that never stopped — the move lands once, on time, with its energy.
        func slow(_ id: String, type: String, turns: Int, gain: Int) -> BattlePokemon {
            let fast = BattleMove(from: Move(moveId: "fast_" + id, name: id, type: type, power: 12, energy: 0,
                                             energyGain: gain, cooldown: 500 * turns, turns: turns,
                                             buffs: nil, buffTarget: nil, buffApplyChance: nil))
            return BattlePokemon(speciesId: id, speciesName: id, types: [type], shadow: false,
                                 stats: .init(atk: 120, def: 130, hp: 400), fastMove: fast,
                                 chargedMoves: [makeMove("cm_" + id, type: type, power: 60, energy: 80, gain: 0)])
        }
        let a = slow("A", type: "electric", turns: 4, gain: 16), b = slow("B", type: "normal", turns: 3, gain: 10)

        let whole = Battle(a, b)
        whole.interruptCheck = { $0.time >= 9_000 }
        whole.simulate()

        let first = Battle(a, b)
        first.interruptCheck = { $0.time >= 3_500 }
        first.simulate()
        let pending = [first.pendingFastMove(0), first.pendingFastMove(1)]
        #expect(pending.contains { $0 != nil })   // stopped with a move under way
        var a2 = a, b2 = b
        a2.startHp = first.pokemon[0].hp; a2.startEnergy = first.pokemon[0].energy
        b2.startHp = first.pokemon[1].hp; b2.startEnergy = first.pokemon[1].energy
        let rest = Battle(a2, b2, startTime: first.time)
        rest.carriedFastMove = pending.map { $0?.elapsedTurns }
        rest.startCooldown = pending.map { $0?.cooldown ?? 0 }
        rest.interruptCheck = { $0.time >= 9_000 }
        rest.simulate()

        #expect(rest.pokemon[0].hp == whole.pokemon[0].hp && rest.pokemon[1].hp == whole.pokemon[1].hp)
        #expect(rest.pokemon[0].energy == whole.pokemon[0].energy && rest.pokemon[1].energy == whole.pokemon[1].energy)
    }

    @Test func startCooldownCostsATurn() {
        // A side starting 1000 ms behind (a quick swap) acts on the second turn, not the first.
        let a = makePoke("A", type: "water", atk: 120, def: 130, hp: 180)
        let b = makePoke("B", type: "normal", atk: 120, def: 130, hp: 180)
        let battle = Battle(a, b)
        battle.startCooldown = [1000, 0]
        battle.interruptCheck = { $0.turns > 1 }   // stop after the first turn
        battle.simulate()
        #expect(battle.pokemon[0].energy == 0)    // A lost the turn
        #expect(battle.pokemon[1].energy == 4)    // B's 1-turn move landed
    }

    @Test func quickSwapAtTheStartCostsOneTurn() {
        // The safe swap at turn 0 (Grass lead out for Water) is a quick swap: the Water loses one turn.
        let teamA = [makePoke("A-grass", type: "grass", atk: 120, def: 110, hp: 150),
                     makePoke("A-normal", type: "normal", atk: 130, def: 110, hp: 150),
                     makePoke("A-water", type: "water", atk: 145, def: 115, hp: 160)]
        let teamB = [makePoke("B-fire", type: "fire", atk: 150, def: 115, hp: 160),
                     makePoke("B-rock", type: "rock", atk: 130, def: 110, hp: 150),
                     makePoke("B-ice", type: "ice", atk: 130, def: 110, hp: 150)]
        let log = ThreeVThreeBattle(teamA: teamA, teamB: teamB, voluntarySwitching: true).runRecorded()
        #expect(log.segments.first?.voluntarySwitchSide == 0)
        #expect(log.segments.first?.switchLostTurns == ThreeVThreeBattle.quickSwapTurns)
    }

    @Test func interruptCheckStopsBattleMidFight() {
        // Two bulky, evenly matched mons: the battle runs long, so an interrupt at
        // 10s should stop it with both alive.
        let a = makePoke("A", type: "water", atk: 120, def: 130, hp: 180)
        let b = makePoke("B", type: "normal", atk: 120, def: 130, hp: 180)
        let battle = Battle(a, b)
        battle.interruptCheck = { $0.time >= 10_000 }
        battle.simulate()

        #expect(battle.interrupted)
        #expect(battle.pokemon[0].hp > 0 && battle.pokemon[1].hp > 0)
        #expect(battle.time >= 10_000)
    }

    @Test func trappedMonEscapesWhenSwitchTimerExpires() {
        // A's Grass lead safe-swaps into its Water at turn 0 (locking A's switch);
        // B counterswaps a bulky Grass onto the locked Water. Water is stuck losing.
        // When A's 30s timer expires the segment should be interrupted and A should
        // escape to its Fire — so Water leaves the field alive, mid-battle.
        func teamA() -> [BattlePokemon] {
            [makePoke("A-grass", type: "grass", atk: 118, def: 108, hp: 145),
             makePoke("A-fire", type: "fire", atk: 145, def: 120, hp: 170),
             makePoke("A-water", type: "water", atk: 140, def: 125, hp: 175)]
        }
        func teamB() -> [BattlePokemon] {
            [makePoke("B-fire", type: "fire", atk: 148, def: 115, hp: 160),
             makePoke("B-normal", type: "normal", atk: 120, def: 105, hp: 140),
             makePoke("B-grass", type: "grass", atk: 138, def: 135, hp: 190)]
        }

        let log = ThreeVThreeBattle(teamA: teamA(), teamB: teamB(),
                                    voluntarySwitching: true).runRecorded()
        // Turn 0: A safe-swaps to Water (2), B counterswaps to Grass (2).
        #expect(log.segments.first?.indexA == 2)
        #expect(log.segments.first?.indexB == 2)
        // The trapped Water escaped to Fire (1) at the timer, without fainting:
        // Water never re-enters, so if it escaped it must survive the whole battle.
        #expect(log.result.entrancesA.contains(1))
        let waterEscaped = log.segments.contains { $0.indexA == 1 }
        #expect(waterEscaped)
        // Two consecutive segments share B's Grass while A changes mons — the
        // signature of a mid-segment escape rather than a faint.
        let pairs = log.segments.map { ($0.indexA, $0.indexB) }
        let escapeBoundary = zip(pairs, pairs.dropFirst()).contains { prev, next in
            prev.0 == 2 && next.0 == 1 && prev.1 == next.1
        }
        #expect(escapeBoundary)
    }

    @Test func catchSwapAbsorbsSuperEffectiveMove() throws {
        // B's lead is a Normal mon carrying a 35-energy WATER charged move. A's Fire
        // lead wins the open matchup (so no safe swap), but once B banks 35 energy
        // the water throw would be super effective — A should interrupt the segment
        // and "catch" it with its Grass, which resists water and still beats B.
        // The third A mon is neutral to water, so it's never a catch candidate.
        func teamA() -> [BattlePokemon] {
            [makePoke("A-fire", type: "fire", atk: 160, def: 125, hp: 170),
             makePoke("A-grass", type: "grass", atk: 150, def: 115, hp: 160),
             makePoke("A-normal", type: "normal", atk: 120, def: 100, hp: 130)]
        }
        func teamB() -> [BattlePokemon] {
            [BattlePokemon(speciesId: "B-caster", speciesName: "B-caster", types: ["normal"], shadow: false,
                           stats: .init(atk: 120, def: 100, hp: 135),
                           fastMove: makeMove("fast_B", type: "normal", power: 3, energy: 0, gain: 4),
                           chargedMoves: [makeMove("cm_B", type: "water", power: 60, energy: 35, gain: 0)]),
             makePoke("B-n1", type: "normal", atk: 115, def: 95, hp: 125),
             makePoke("B-n2", type: "normal", atk: 115, def: 95, hp: 125)]
        }

        // Without voluntary switching the Fire lead just stays in.
        let off = ThreeVThreeBattle(teamA: teamA(), teamB: teamB(), voluntarySwitching: false).runRecorded()
        #expect(off.segments.first?.indexA == 0)
        #expect(off.segments.count < 2 || off.segments[1].indexA == 0)

        let on = ThreeVThreeBattle(teamA: teamA(), teamB: teamB(), voluntarySwitching: true).runRecorded()
        // First segment: the leads, interrupted before the water move is ever
        // thrown — no charged move lands in it.
        let firstSegment = try #require(on.segments.first)
        #expect(firstSegment.indexA == 0)
        #expect(firstSegment.indexB == 0)
        #expect(!firstSegment.log.frames.contains { $0.event?.kind == .charged })
        // The Grass catcher (1) enters against the same opponent, mid-fight.
        #expect(on.segments.count >= 2)
        #expect(on.segments[1].indexA == 1)
        #expect(on.segments[1].indexB == 0)
        #expect(Array(on.result.entrancesA.prefix(2)) == [0, 1])
    }

    @Test func sacSwapOffersNearlyFaintedMonAsShield() {
        // Decision-level check of the sac boundary rule: out of shields, the active
        // Water is beating a nearly-dead opponent that has banked energy for a
        // charged move worth half the active's remaining HP. The 10%-HP backup
        // should be offered as the sac; with a shield still in the pool, or without
        // low-HP sac material, there's no sac.
        var active = makePoke("A-water", type: "water", atk: 155, def: 120, hp: 160)
        active.startHp = 90
        var sac = makePoke("A-sac", type: "normal", atk: 120, def: 100, hp: 140)
        sac.startHp = 14
        let third = makePoke("A-full", type: "normal", atk: 120, def: 100, hp: 140)
        var team = [active, sac, third]

        var opponent = makePoke("B-normal", type: "normal", atk: 150, def: 100, hp: 130)
        opponent.startHp = 40
        opponent.startEnergy = 40               // the 35-energy charged move is banked
        let battle = ThreeVThreeBattle(teamA: team, teamB: [opponent])

        #expect(battle.boundarySwitchTarget(team: team, fainted: [], active: 0,
                                            opponent: opponent, teamShields: 0, opponentShields: 0) == 1)
        // A real shield in the pool → no sac.
        #expect(battle.boundarySwitchTarget(team: team, fainted: [], active: 0,
                                            opponent: opponent, teamShields: 1, opponentShields: 0) == nil)
        // No nearly-fainted backup → no sac.
        team[1].startHp = 0
        #expect(battle.boundarySwitchTarget(team: team, fainted: [], active: 0,
                                            opponent: opponent, teamShields: 0, opponentShields: 0) == nil)
    }

    // MARK: - M8 shield search

    @Test func shieldOverrideForcesDecision() {
        func run(shieldB: Bool) -> (hp: Int, shields: Int) {
            let a = makePoke("A", type: "water", atk: 160, def: 110, hp: 150)
            var b = makePoke("B", type: "grass", atk: 110, def: 120, hp: 170)
            b.startingShields = 2
            let battle = Battle(a, b)
            battle.shieldOverride = { defenderIndex, _ in defenderIndex == 1 ? shieldB : nil }
            battle.simulate()
            return (battle.pokemon[1].hp, battle.pokemon[1].shields)
        }
        let never = run(shieldB: false)
        let always = run(shieldB: true)

        // Forced no-shield never spends a shield; shielding blocks damage.
        #expect(never.shields == 2)
        #expect(always.shields < 2)
        #expect(always.hp >= never.hp)
    }

    @Test func shieldSearchReturnsSolution() throws {
        let fast = Move(moveId: "f", name: "Fast", type: "water", power: 3, energy: 0,
                        energyGain: 8, cooldown: 500, turns: 1, buffs: nil, buffTarget: nil, buffApplyChance: nil)
        let charged = Move(moveId: "c", name: "Charged", type: "water", power: 60, energy: 35,
                           energyGain: 0, cooldown: 0, turns: 0, buffs: nil, buffTarget: nil, buffApplyChance: nil)
        let moves = ["f": fast, "c": charged]
        func species(_ id: String) -> Pokemon {
            Pokemon(dex: 1, speciesName: id, speciesId: id,
                    baseStats: .init(atk: 150, def: 120, hp: 150),
                    types: ["water"], fastMoves: ["f"], chargedMoves: ["c"],
                    eliteMoves: nil, legacyMoves: nil,
                    tags: nil, released: true, family: nil, formChange: nil)
        }
        let a = MatchupSimulator.Combatant(species: species("a"), shadow: false, fastMoveId: "f", chargedMoveIds: ["c"])
        let b = MatchupSimulator.Combatant(species: species("b"), shadow: false, fastMoveId: "f", chargedMoveIds: ["c"])
        let stats = BattlePokemon.Stats(atk: 150, def: 120, hp: 150)

        let sol = ShieldSearch.optimal(a, statsA: stats, b, statsB: stats, movesById: moves, shieldsA: 2, shieldsB: 2)
        #expect(sol != nil)
        let s = try #require(sol)
        #expect(s.ratingA >= 0 && s.ratingA <= 1000)
        #expect(s.policyA.count <= 2)   // never shields more than the pool
        // Scenario distribution is complete and self-consistent.
        #expect(s.scenarioCount > 0)
        #expect(s.scenarioWins + s.scenarioLosses + s.scenarioTies == s.scenarioCount)
        #expect(s.bestCaseA >= s.worstCaseA)
        #expect(s.ratingA >= s.worstCaseA && s.ratingA <= s.bestCaseA)

        let log = ShieldSearch.optimalLog(a, statsA: stats, b, statsB: stats, movesById: moves, shieldsA: 2, shieldsB: 2)
        #expect(log != nil)
        #expect(!(log?.frames.isEmpty ?? true))
    }
}
