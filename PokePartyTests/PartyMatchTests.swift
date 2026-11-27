//
//  PartyMatchTests.swift
//  PokePartyTests
//
//  The driver starts a battle only with the HUD's team on the party-select screen
//  (`SwitchTracker.partyMatch`). Names are as Vision read them off real party screens:
//  nicknames, OCR slips, Cyrillic look-alike letters.
//

import BattleObservation
import Testing
@testable import PokeParty

@Suite struct PartyMatchTests {
    /// Families by name, as `OpponentCatalog.family` gives them; nil for a name that's no species.
    private static let families: [String: String] = [
        "lapras": "lapras", "blastoise": "squirtle", "crustle": "dwebble", "medicham": "meditite",
        "gastrodon": "shellos", "shellos": "shellos", "togekiss": "togepi", "togetic": "togepi",
        "lechonk": "lechonk", "oinkologne": "lechonk",
    ]
    private static func family(_ name: String) -> String? {
        let key = SwitchTracker.normalized(name)
        return families.first { key.hasPrefix($0.key) || $0.key.hasPrefix(key) && key.count >= 4 }?.value
    }

    @Test func ourPartyMatchesThroughNicknamesAndSlips() {
        let cases: [([String], [String])] = [
            (["Lapras730", "Blastoise", "Crustle"], ["Lapras", "Blastoise", "Crustle"]),
            (["Lapras730", "Shellos41", "Crustle"], ["Lapras", "Gastrodon", "Crustle"]),
            (["Lappy", "Gastro9", "Crustle37"], ["Lapras", "Gastrodon", "Crustle"]),
            (["Ninetales29", "Togetic335", "Jumpluff114"], ["Ninetales", "Togekiss", "Jumpluff"]),
            // "Lantum14" is an OCR slip for Lanturn; the Toxapex was read in Cyrillic letters.
            (["Lechenk19", "Lantum14", "\u{0422}\u{043e}\u{0445}\u{0430}\u{0440}\u{0435}\u{0445}"],
             ["Oinkologne (Female)", "Lanturn", "Toxapex"]),
        ]
        for (names, team) in cases {
            #expect(SwitchTracker.partyMatch(names, team: team, family: Self.family) == .matches, "\(names)")
        }
    }

    @Test func anotherPartyDoesNot() {
        let team = ["Lapras", "Blastoise", "Crustle"]
        #expect(SwitchTracker.partyMatch(["Char3", "AmoonguGL1", "Sableye35"], team: team, family: Self.family) == .noMatch)
        // Two of ours and a different species: the left-over slot isn't taken on trust.
        #expect(SwitchTracker.partyMatch(["Lapras730", "Blastoise", "Medicham"], team: team, family: Self.family) == .noMatch)
        // Two names that match nothing: no guessing.
        #expect(SwitchTracker.partyMatch(["ML 2", "Vigor 66", "Crustle"], team: team, family: Self.family) == .noMatch)
        // A name missed by OCR: wait for a full read.
        #expect(SwitchTracker.partyMatch(["Lapras730", "Crustle"], team: team, family: Self.family) == .noMatch)
    }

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

    @Test func `Unknown bench mapping rejects a lead outside the configured team order`() {
        var tracker = SwitchTracker()
        tracker.teamNames = ["Palkia (Origin)", "Kyurem (White)", "Metagross"]
        var snapshot = BattleSnapshot(myIcons: [])
        snapshot.myName = "Kyurem"
        snapshot.battleStarted = true
        tracker.apply(snapshot, at: 30)

        #expect(tracker.benchSlot(forSpecies: "Metagross") == nil)
    }

    @Test func ourTeamInAnotherOrderIsFlagged() {
        #expect(SwitchTracker.partyMatch(["Blastoise", "Lapras730", "Crustle"], team: ["Lapras", "Blastoise", "Crustle"],
                                         family: Self.family) == .wrongOrder)
    }
}
