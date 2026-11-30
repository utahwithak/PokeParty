import Testing
@testable import BattleCore

private func switchMember(_ id: String, hp: Int = 150, power: Int = 50) -> BattlePokemon {
    let fast = BattleMove(from: Move(moveId: "F", name: "F", type: "normal", power: power, energy: 0,
                                    energyGain: 5, cooldown: 500, turns: 1,
                                    buffs: nil, buffTarget: nil, buffApplyChance: nil))
    return BattlePokemon(speciesId: id, speciesName: id, types: ["normal"], shadow: false,
                         stats: .init(atk: Double(power + 100), def: Double(power + 100), hp: hp),
                         fastMove: fast, chargedMoves: [fast])
}

private func switchContext(_ opponent: BattlePokemon, suggestion: Int?? = nil,
                           fainted: Set<Int> = []) -> SwitchContext {
    SwitchContext(side: 0, team: [switchMember("a"), switchMember("b"), switchMember("c")],
                  fainted: fainted, active: 0, opponent: opponent, teamShields: 2,
                  opponentShields: 1, time: 5_000, opponentLocked: false,
                  mandatory: fainted.contains(0), suggestion: suggestion)
}

@Suite struct ObservableSwitchObservationTests {
    @Test func hiddenOpponentStateAndSuggestionsCannotChangeInputs() {
        var first = switchMember("opponent", hp: 150, power: 20)
        first.startHp = 75
        first.startEnergy = 1
        var second = switchMember("opponent", hp: 300, power: 100)
        second.startHp = 150
        second.startEnergy = 99
        second.startStatBuffs = [3, -2]
        let a = ObservableSwitchObservation.capture(switchContext(first, suggestion: .some(1)))
        let b = ObservableSwitchObservation.capture(switchContext(second, suggestion: .some(2)))
        #expect(a == b)
        #expect(a.count == ObservableSwitchObservation.featureNames.count)
        #expect(a.allSatisfy { $0.isFinite })
    }

    @Test func mandatoryAndMissingOwnSlotsAreExplicit() {
        let context = switchContext(switchMember("opponent"), fainted: [0, 2])
        let x = ObservableSwitchObservation.capture(context)
        #expect(x.prefix(14) == Array(repeating: 0.0, count: 14)[...])
        #expect(x[14] == 1)
        #expect(x[28..<42] == Array(repeating: 0.0, count: 14)[...])
        #expect(x[46] == 1)
        #expect(SwitchObservation.legalActions(context) == [1])
    }
}
