import BattleObservation
import BattleTracking
import Testing

struct SwitchTrackerTests {
    @Test func `Unknown bench mapping rejects a lead outside the configured team order`() {
        var tracker = SwitchTracker()
        tracker.teamNames = ["Palkia (Origin)", "Kyurem (White)", "Metagross"]
        var snapshot = BattleSnapshot(myIcons: [])
        snapshot.myName = "Kyurem"
        snapshot.battleStarted = true
        tracker.apply(snapshot, at: 30)

        #expect(tracker.benchSlot(forSpecies: "Metagross") == nil)
    }

    @Test func `A rematch inferred from the header gets a new battle number`() {
        var tracker = SwitchTracker()
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 2, myAlive: 3, opponentAlive: 3), at: 0)
        let first = tracker.battleNumber
        tracker.apply(BattleSnapshot(myIcons: [], myAlive: 2), at: 10)
        tracker.apply(BattleSnapshot(myIcons: [], myAlive: 3, opponentAlive: 3), at: 20)
        #expect(tracker.battleNumber == first + 1)
        #expect(tracker.fainted.isEmpty)
        #expect(tracker.lastVoluntarySwitch == nil)
    }

    @Test func `Party votes determine the bench and a tapped card identifies the switch`() {
        var tracker = SwitchTracker()
        let party = PartyScreen(title: "Party", members: [
            PartyMember(name: "Lapras", x: 0.23), PartyMember(name: "Blastoise", x: 0.5),
            PartyMember(name: "Crustle", x: 0.76)
        ])
        tracker.apply(BattleSnapshot(myIcons: [], partyScreen: party), at: 0)
        tracker.apply(BattleSnapshot(myName: "Lapras", myIcons: [], battleStarted: true), at: 1)
        #expect(tracker.bench.map(\.name) == ["Blastoise", "Crustle"])
        tracker.noteCardTap(1, at: 5)
        tracker.apply(BattleSnapshot(myName: "Crustle", myIcons: []), at: 5.1)
        #expect(tracker.active == 2)
        #expect(tracker.lastVoluntarySwitch == 5.1)
        #expect(tracker.bench.map(\.name) == ["Lapras", "Blastoise"])
    }
}
