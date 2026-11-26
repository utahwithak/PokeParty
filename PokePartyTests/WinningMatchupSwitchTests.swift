import BattleCore
import Foundation
import Testing
@testable import PokeParty

@Suite struct WinningMatchupSwitchTests {
    private struct GameMaster: Decodable {
        var pokemon: [Pokemon]
        var moves: [Move]
    }

    private func advisor() throws -> BattleAdvisor {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("PokeParty/Resources")
        let data = try Data(contentsOf: resources.appendingPathComponent("seed_gamemaster.json"))
        let master = try JSONDecoder().decode(GameMaster.self, from: data)
        let rankings = try JSONDecoder().decode([RankingEntry].self, from:
            Data(contentsOf: resources.appendingPathComponent("seed_rankings_10000.json")))
        let moves = Dictionary(master.moves.map { ($0.moveId, $0) }, uniquingKeysWith: { first, _ in first })
        func member(_ id: String, fast: String, charged: [String]) throws -> (battler: BattlePokemon, speciesName: String) {
            let species = try #require(master.pokemon.first { $0.speciesId == id })
            let combatant = MatchupSimulator.Combatant(species: species, shadow: false,
                                                      fastMoveId: fast, chargedMoveIds: charged)
            let stats = try #require(MatchupSimulator.optimalStats(for: combatant, cpCap: 10000))
            let battler = try #require(MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: moves, shields: 2))
            return (battler, species.speciesName)
        }
        return BattleAdvisor(team: [
            try member("ursaluna", fast: "SCRATCH", charged: ["ICE_PUNCH", "HIGH_HORSEPOWER"]),
            try member("melmetal", fast: "THUNDER_SHOCK", charged: ["DOUBLE_IRON_BASH", "DYNAMIC_PUNCH"])
        ], pokemon: master.pokemon, rankings: rankings, moves: master.moves, cpCap: 10000, nets: (nil, nil, nil))
    }

    private func situation() -> ShadowBattler.Situation {
        var situation = ShadowBattler.Situation(
            opponent: "Metagross", opponentEnergy: 0, myEnergy: 0,
            opponentFastMove: "Shadow Claw", opponentSeenMoves: ["Meteor Mash", "Earthquake"],
            myName: "Ursaluna", myMoves: ["Ice Punch", "High Horsepower"],
            myShields: 2, opponentShields: 2, myHP: 1, opponentHP: 1)
        situation.myRoster = ["Ursaluna", "Melmetal", nil]
        situation.myFainted = [2]
        situation.myAlive = 2
        situation.opponentAlive = 3
        return situation
    }

    @Test func `Ursaluna keeps its winning alignment against Shadow Claw Metagross`() async throws {
        let advice = try #require(await advisor().switchAdvice(situation()))
        #expect(advice.switchTo == nil)
    }

    @Test func `A depleted Ursaluna can still escape a losing position`() async throws {
        var situation = situation()
        situation.myHP = 0.02
        situation.myShields = 0
        situation.opponentEnergy = 100
        let advice = try #require(await advisor().switchAdvice(situation))
        #expect(advice.switchTo == "Melmetal")
    }
}
