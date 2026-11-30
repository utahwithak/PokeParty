import Testing
@testable import BattleCore

private func contextPokemon(_ id: String) -> BattlePokemon {
    let fast = BattleMove(from: Move(moveId: "F", name: "F", type: "normal", power: 3, energy: 0,
                                    energyGain: 5, cooldown: 500, turns: 1,
                                    buffs: nil, buffTarget: nil, buffApplyChance: nil))
    let charge = BattleMove(from: Move(moveId: "C", name: "C", type: "normal", power: 50, energy: 35,
                                      energyGain: 0, cooldown: 500, turns: 1,
                                      buffs: nil, buffTarget: nil, buffApplyChance: nil))
    return BattlePokemon(speciesId: id, speciesName: id, types: ["normal"], shadow: false,
                         stats: .init(atk: 130, def: 110, hp: 150), fastMove: fast, chargedMoves: [charge])
}

@Suite struct BlindTeamContextTests {
    @Test func unavailableAndKnownEmptyAreDistinct() {
        let opponent = contextPokemon("opponent")
        var view = BlindView(opponent: opponent, opponentSeenMoves: [], opponentsRevealed: 1,
                             myOthersAlive: 0, opponentOthersAlive: 2)
        #expect(BlindTeamContext.capture(view) == Array(repeating: 0, count: 15))
        view.ownBench = []
        #expect(BlindTeamContext.capture(view) == [1] + Array(repeating: 0, count: 14))
    }

    @Test func ownHealthEnergyAndMoveReadinessAreCaptured() {
        var bench = contextPokemon("bench")
        bench.hp = 75
        bench.energy = 40
        let view = BlindView(opponent: contextPokemon("opponent"), opponentSeenMoves: [], opponentsRevealed: 1,
                             myOthersAlive: 1, opponentOthersAlive: 2, ownBench: [bench])
        let features = BlindTeamContext.capture(view)
        #expect(features.count == BlindTeamContext.featureNames.count)
        #expect(features[0...3] == [1, 1, 0.5, 0.4])
        #expect(features[7] == 1)
        #expect(features[8...] == Array(repeating: 0, count: 7)[...])
        #expect(features.allSatisfy { $0.isFinite })
    }

    @Test func blindPlayersReceiveOnlyTheirOwnSurvivingBenchState() {
        let a = [contextPokemon("a0"), contextPokemon("a1"), contextPokemon("a2")]
        let b = [contextPokemon("b0"), contextPokemon("b1"), contextPokemon("b2")]
        var battle = ThreeVThreeBattle(teamA: a, teamB: b)
        battle.startingHpFractionA = [1: 27.0 / 150]
        battle.startingEnergyA = [1: 55]
        var first: [BattlePokemon]?
        battle.blindPlayers[0] = { _, _, view in
            if first == nil { first = view.ownBench }
            return nil
        }
        _ = battle.run()
        #expect(first?.map(\.speciesId) == ["a1", "a2"])
        #expect(first?.first?.hp == 27)
        #expect(first?.first?.energy == 55)
    }
}
