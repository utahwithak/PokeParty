import BattleCore
import Testing
@testable import BattleCore

@Suite struct MatchupScenarioSolverTests {
    private let moves: [String: Move] = [
        "fast": Move(moveId: "fast", name: "Fast", type: "normal", power: 4,
                     energy: 0, energyGain: 8, cooldown: 1000, turns: 2,
                     buffs: nil, buffTarget: nil, buffApplyChance: nil),
        "charged": Move(moveId: "charged", name: "Charged", type: "normal", power: 70,
                        energy: 40, energyGain: 0, cooldown: 0, turns: 0,
                        buffs: nil, buffTarget: nil, buffApplyChance: nil)
    ]

    private func side(_ id: String, attack: Int) -> MatchupScenarioSolver.PreparedSide {
        let species = Pokemon(
            dex: 1, speciesName: id, speciesId: id,
            baseStats: .init(atk: attack, def: 110, hp: 150), types: ["normal"],
            fastMoves: ["fast"], chargedMoves: ["charged"],
            eliteMoves: nil, legacyMoves: nil, tags: nil, released: true,
            family: nil, formChange: nil)
        return (
            .init(species: species, shadow: false, fastMoveId: "fast", chargedMoveIds: ["charged"]),
            .init(atk: Double(attack), def: 110, hp: 150)
        )
    }

    @Test func `Every shield scenario records the chosen optimal policies`() throws {
        let a = side("a", attack: 140), b = side("b", attack: 125)
        let result = try #require(MatchupScenarioSolver.solve(a: a, b: b, movesById: moves))
        try #require(result.solutions.count == 3)
        try #require(result.logs.count == 3)
        for shieldsA in 0...2 {
            try #require(result.solutions[shieldsA].count == 3)
            try #require(result.logs[shieldsA].count == 3)
            for shieldsB in 0...2 {
                let solution = result.solutions[shieldsA][shieldsB]
                let expected = try #require(ShieldSearch.optimal(
                    a.combatant, statsA: a.stats, b.combatant, statsB: b.stats,
                    movesById: moves, shieldsA: shieldsA, shieldsB: shieldsB))
                #expect(solution == expected)
                let log = result.logs[shieldsA][shieldsB]
                #expect(log.ratingA == solution.ratingA)
                #expect(!log.frames.isEmpty)
                #expect(log.shieldsA <= shieldsA)
                #expect(log.shieldsB <= shieldsB)
            }
        }
    }

    @Test func `Invalid moves never publish a partial grid`() {
        #expect(MatchupScenarioSolver.solve(
            a: side("a", attack: 140), b: side("b", attack: 125), movesById: [:]) == nil)
    }

    @Test func `Cancelled work never returns a scenario grid`() async {
        let a = side("a", attack: 140), b = side("b", attack: 125)
        let moves = moves
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return MatchupScenarioSolver.solve(a: a, b: b, movesById: moves)
        }.value
        #expect(result == nil)
    }
}
