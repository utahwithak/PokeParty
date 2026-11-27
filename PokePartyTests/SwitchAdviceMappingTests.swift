import BattleObservation
import BattleTracking
import Testing
@testable import PokeParty

@Suite struct SwitchAdviceMappingTests {
    @Test(arguments: [
        ("Palkia", "Palkia (Origin)", "Kyurem (White)"),
        ("Kyurem", "Kyurem (White)", "Palkia (Origin)")
    ])
    func `Switch advice reaches the bench card when the header omits the lead form`(
        header: String, lead: String, backup: String
    ) throws {
        var shadow = ShadowBattler()
        shadow.switches.teamNames = [lead, backup, "Metagross"]
        shadow.wantsSwitchAdvice = true
        var snapshot = BattleSnapshot(myIcons: [])
        snapshot.myName = header
        snapshot.battleStarted = true
        snapshot.chargedMoves = [.init(name: "Aqua Tail", x: 0.7)]
        shadow.apply(snapshot, at: 30)

        let pendingRequest = shadow.takeSwitchRequest()
        let request = try #require(pendingRequest)
        shadow.refineSwitch(.init(switchTo: "Metagross", reason: "Better matchup"), id: request.id, at: 30.1)

        #expect(shadow.switches.roster == [header, nil, nil])
        #expect(shadow.plannedAction(at: 30.2) == .switchTo(card: 1, name: "Metagross"))
    }

}
