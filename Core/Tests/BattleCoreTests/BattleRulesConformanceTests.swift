import BattleCore
import Foundation
import Testing

/// Rule fixtures use forced actions, so policy quality cannot hide mechanics errors.
/// Expected behavior: https://pokemongo.com/news/pvp-updates2026
@Suite struct BattleRulesConformanceTests {
    private func move(_ id: String, power: Int = 1, energy: Int = 0, gain: Int = 5, turns: Int = 1) -> BattleMove {
        BattleMove(from: Move(moveId: id, name: id, type: "normal", power: power, energy: energy,
                              energyGain: gain, cooldown: turns * 500, turns: turns,
                              buffs: nil, buffTarget: nil, buffApplyChance: nil))
    }

    private func member(_ id: String, hp: Int = 10_000, fastTurns: Int = 1, attack: Double = 100) -> BattlePokemon {
        BattlePokemon(speciesId: id, speciesName: id, types: ["normal"], shadow: false,
                      stats: .init(atk: attack, def: 100, hp: hp),
                      fastMove: move("fast-\(id)", turns: fastTurns),
                      chargedMoves: [move("cheap", power: 20, energy: 35, gain: 0),
                                     move("expensive", power: 100, energy: 65, gain: 0)])
    }

    @Test(arguments: [1, 2, 3, 4, 5])
    func `Fast attacks award energy after their required number of turns`(duration: Int) {
        let battle = Battle(member("ours", fastTurns: duration), member("theirs"))
        battle.actionChooser = [{ _, _ in nil }, { _, _ in nil }]
        battle.interruptCheck = { $0.turns > duration }
        battle.simulate()
        #expect(battle.pokemon[0].energy == 5)
        #expect(battle.time == duration * 500)
    }

    @Test func `Energy is capped at 100`() {
        var own = member("ours")
        own.startEnergy = 99
        let battle = Battle(own, member("theirs"))
        battle.actionChooser = [{ _, _ in nil }, { _, _ in nil }]
        battle.interruptCheck = { $0.turns > 1 }
        battle.simulate()
        #expect(battle.pokemon[0].energy == 100)
    }

    @Test func `Holding an affordable charged attack can farm additional energy`() {
        var own = member("ours")
        own.startEnergy = 70
        let battle = Battle(own, member("theirs"), record: true)
        battle.actionChooser = [{ _, _ in nil }, { _, _ in nil }]
        battle.interruptCheck = { $0.turns > 3 }
        battle.simulate()
        #expect(battle.pokemon[0].energy == 85)
        #expect(!battle.makeLog().frames.contains { $0.event?.kind == .charged })
    }

    @Test(arguments: [0, 1])
    func `Both charged moves are selectable and consume their actual energy cost`(slot: Int) throws {
        var own = member("ours")
        own.startEnergy = 100
        var opponent = member("theirs")
        opponent.startingShields = 2
        let battle = Battle(own, opponent, record: true)
        battle.actionChooser = [{ b, i in
            TimelineAction(type: .charged, actor: i, turn: b.turns, value: slot, priority: 0)
        }, { _, _ in nil }]
        battle.shieldOverride = { _, _ in true }
        battle.interruptCheck = { $0.pokemon[0].energy < 100 }
        battle.simulate()
        let hit = try #require(battle.makeLog().frames.first { $0.event?.actor == 0 && $0.event?.kind == .charged })
        #expect(hit.event?.moveId == (slot == 0 ? "cheap" : "expensive"))
        #expect(hit.event?.shielded == true)
        #expect(battle.pokemon[0].energy == (slot == 0 ? 65 : 35))
        #expect(battle.pokemon[1].shields == 1)
    }

    @Test func `A policy can voluntarily switch to a living backup`() {
        var battle = ThreeVThreeBattle(teamA: [member("a0"), member("a1")], teamB: [member("b0")],
                                       optimalShields: false, voluntarySwitching: true)
        battle.blindPlayers = [{ _, _, _ in nil }, { _, _, _ in nil }]
        battle.switchDecisionHook = { ctx in
            ctx.side == 0 && ctx.active == 0 ? .switchTo(1) : .stay
        }
        let log = battle.runRecorded()
        #expect(Array(log.result.entrancesA.prefix(2)) == [0, 1])
        #expect(log.segments.first?.switchLostTurns == 1)
    }

    @Test func `A ready switch policy is offered decisions on each legal turn`() {
        var battle = ThreeVThreeBattle(teamA: [member("a0"), member("a1")], teamB: [member("b0")],
                                       optimalShields: false, voluntarySwitching: true)
        battle.startingEnergyA = [0: 100]
        var throwCalls = 0
        var switchCalls = 0
        battle.blindPlayers = [{ _, _, _ in throwCalls += 1; return nil }, { _, _, _ in nil }]
        battle.switchDecisionHook = { ctx in
            if ctx.side == 0 && !ctx.mandatory { switchCalls += 1 }
            return .stay
        }
        _ = battle.run()
        #expect(throwCalls > 100)
        #expect(switchCalls > 100)
    }

    @Test func `Charged attacks begin on the turn after the input`() throws {
        var own = member("ours")
        own.startEnergy = 35
        let battle = Battle(own, member("theirs"), record: true)
        battle.actionChooser = [{ b, i in
            b.pokemon[i].energy >= 35 ? TimelineAction(type: .charged, actor: i, turn: b.turns, value: 0, priority: 0) : nil
        }, { _, _ in nil }]
        battle.simulate()
        let charged = try #require(battle.makeLog().frames.first { $0.event?.kind == .charged })
        #expect(charged.turn == 2)
    }

    @Test func `A lethal fast attack does not cancel a charged attack used on the same turn`() {
        var own = member("ours", hp: 1)
        own.startEnergy = 35
        // Input on turn 1; the opponent's two-turn fast completes on the
        // charged attack's start turn (2), rather than killing us before it starts.
        let battle = Battle(own, member("theirs", fastTurns: 2), record: true)
        battle.actionChooser = [{ b, i in
            TimelineAction(type: .charged, actor: i, turn: b.turns, value: 0, priority: 0)
        }, { _, _ in nil }]
        battle.simulate()
        #expect(battle.makeLog().frames.contains { $0.event?.actor == 0 && $0.event?.kind == .charged && $0.turn == 2 })
    }

    @Test func `GBL switch cooldown is 45 seconds`() throws {
        var battle = ThreeVThreeBattle(teamA: [member("a0"), member("a1")],
                                       teamB: [member("b0"), member("b1")],
                                       optimalShields: false, voluntarySwitching: true)
        battle.blindPlayers = [{ _, _, _ in nil }, { _, _, _ in nil }]
        var observedCooldown: Int?
        var observedAt = 0
        battle.switchDecisionHook = { ctx in
            if ctx.side == 1 && ctx.opponentLocked && observedCooldown == nil {
                observedCooldown = ctx.timing?.opponentCooldown
                observedAt = ctx.time
            }
            return ctx.side == 0 && ctx.active == 0 ? .switchTo(1) : .stay
        }
        _ = battle.run()
        let remaining = try #require(observedCooldown)
        #expect(remaining + observedAt == 45_000)
    }

    @Test func `A fast attack carried across a swap can deal lethal damage`() {
        var attacker = member("attacker")
        var target = member("target")
        target.startHp = 1
        ThreeVThreeBattle.land(fastMoveOf: &attacker, on: &target)
        #expect(target.startHp == 0)
        #expect(target.hp == 0)
    }

    @Test func `A carried opponent fast attack can knock out the incoming backup`() {
        var battle = ThreeVThreeBattle(teamA: [member("a0"), member("a1")],
                                       teamB: [member("b0", fastTurns: 2)],
                                       optimalShields: false, voluntarySwitching: true)
        battle.startingHpFractionA = [1: 0.0001]
        battle.startingPendingFastB = .init(elapsedTurns: 1, cooldown: 500)
        battle.blindPlayers = [{ _, _, _ in nil }, { _, _, _ in nil }]
        battle.switchDecisionHook = { ctx in
            ctx.side == 0 && ctx.time == 0 && ctx.active == 0 ? .switchTo(1) : .stay
        }
        let log = battle.runRecorded()
        #expect(log.segments.first?.indexA == 1)
        #expect(log.segments.first?.log.hpA == 0)
        #expect(Array(log.result.entrancesA.prefix(3)) == [0, 1, 0])
    }

    @Test func `A switch cannot interrupt the users own fast attack`() throws {
        var battle = ThreeVThreeBattle(teamA: [member("a0", fastTurns: 4), member("a1")],
                                       teamB: [member("b0")], optimalShields: false, voluntarySwitching: true)
        battle.startingPendingFastA = .init(elapsedTurns: 1, cooldown: 1500)
        battle.blindPlayers = [{ _, _, _ in nil }, { _, _, _ in nil }]
        var firstQuery: Int?
        battle.switchDecisionHook = { ctx in
            if ctx.side == 0 && ctx.active == 0 {
                firstQuery = firstQuery ?? ctx.time
                return .switchTo(1)
            }
            return .stay
        }
        _ = battle.run()
        #expect(try #require(firstQuery) >= 1500)
    }

    @Test func `A queued charged attack survives a segment boundary`() {
        var own = member("ours")
        own.startEnergy = 35
        let first = Battle(own, member("theirs"))
        first.actionChooser = [{ b, i in TimelineAction(type: .charged, actor: i, turn: b.turns, value: 0, priority: 0) },
                               { _, _ in nil }]
        first.interruptCheck = { $0.turns > 1 }
        first.simulate()
        #expect(first.pendingChargedMove(0) == 0)
        own.startHp = first.pokemon[0].hp
        own.startEnergy = first.pokemon[0].energy
        var enemy = member("theirs")
        enemy.startHp = first.pokemon[1].hp
        enemy.startEnergy = first.pokemon[1].energy
        let rest = Battle(own, enemy, startTime: first.time, record: true)
        rest.carriedChargedMove = [first.pendingChargedMove(0), nil]
        rest.actionChooser = [{ _, _ in nil }, { _, _ in nil }]
        rest.interruptCheck = { $0.turns > 1 }
        rest.simulate()
        #expect(rest.makeLog().frames.contains { $0.event?.kind == .charged && $0.event?.actor == 0 })
        #expect(rest.pokemon[0].energy == 0)
    }

    @Test func `Finishing a carried fast attack cannot start an overlapping attack`() {
        let battle = Battle(member("ours", fastTurns: 2), member("theirs"))
        battle.carriedFastMove = [1, nil]
        battle.startCooldown = [500, 0]
        var choices = 0
        battle.actionChooser = [{ _, _ in choices += 1; return nil }, { _, _ in nil }]
        battle.interruptCheck = { $0.turns > 1 }
        battle.simulate()
        #expect(choices == 0)
        #expect(battle.pokemon[0].energy == 5)
        #expect(battle.pendingFastMove(0) == nil)
    }

    @Test func `Fainting before a queued charged attack starts cancels the input`() {
        var own = member("ours", hp: 1)
        own.startEnergy = 35
        let battle = Battle(own, member("theirs"), record: true)
        battle.actionChooser = [{ b, i in TimelineAction(type: .charged, actor: i, turn: b.turns, value: 0, priority: 0) },
                               { _, _ in nil }]
        battle.simulate()
        #expect(!battle.makeLog().frames.contains { $0.event?.actor == 0 && $0.event?.kind == .charged })
        #expect(battle.pokemon[0].energy == 35)
    }

    @Test func `Higher Attack wins priority for charged inputs committed together`() throws {
        var own = member("ours", attack: 120)
        own.startEnergy = 35
        var opponent = member("theirs")
        opponent.startEnergy = 35
        let battle = Battle(own, opponent, record: true)
        battle.actionChooser = (0..<2).map { _ in
            { b, i in
                b.pokemon[i].energy >= 35 ? TimelineAction(type: .charged, actor: i, turn: b.turns, value: 0, priority: 0) : nil
            }
        }
        battle.interruptCheck = { $0.turns > 2 }
        battle.simulate()
        let charges = battle.makeLog().frames.filter { $0.event?.kind == .charged }
        #expect(charges.count == 2)
        #expect(try #require(charges.first).event?.actor == 0)
        #expect(charges.allSatisfy { $0.turn == 2 })
    }
}
