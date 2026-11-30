import BattleObservation
import Testing

struct PartyMatchTests {
    private static let families: [String: String] = [
        "lapras": "lapras", "blastoise": "squirtle", "crustle": "dwebble", "medicham": "meditite",
        "gastrodon": "shellos", "shellos": "shellos", "togekiss": "togepi", "togetic": "togepi",
        "lechonk": "lechonk", "oinkologne": "lechonk",
    ]
    private static func family(_ name: String) -> String? {
        let key = PokemonNameMatching.normalized(name)
        return families.first { key.hasPrefix($0.key) || $0.key.hasPrefix(key) && key.count >= 4 }?.value
    }

    @Test(arguments: [
            (["Lapras730", "Blastoise", "Crustle"], ["Lapras", "Blastoise", "Crustle"]),
            (["Lapras730", "Shellos41", "Crustle"], ["Lapras", "Gastrodon", "Crustle"]),
            (["Lappy", "Gastro9", "Crustle37"], ["Lapras", "Gastrodon", "Crustle"]),
            (["Ninetales29", "Togetic335", "Jumpluff114"], ["Ninetales", "Togekiss", "Jumpluff"]),
            // "Lantum14" is an OCR slip for Lanturn; the Toxapex was read in Cyrillic letters.
            (["Lechenk19", "Lantum14", "\u{0422}\u{043e}\u{0445}\u{0430}\u{0440}\u{0435}\u{0445}"],
             ["Oinkologne (Female)", "Lanturn", "Toxapex"]),
        ])
    func ourPartyMatchesThroughNicknamesAndSlips(names: [String], team: [String]) {
        #expect(PokemonNameMatching.partyMatch(names, team: team, family: Self.family) == .matches)
    }

    @Test func anotherPartyDoesNot() {
        let team = ["Lapras", "Blastoise", "Crustle"]
        #expect(PokemonNameMatching.partyMatch(["Char3", "AmoonguGL1", "Sableye35"], team: team, family: Self.family) == .noMatch)
        // Two of ours and a different species: the left-over slot isn't taken on trust.
        #expect(PokemonNameMatching.partyMatch(["Lapras730", "Blastoise", "Medicham"], team: team, family: Self.family) == .noMatch)
        // Two names that match nothing: no guessing.
        #expect(PokemonNameMatching.partyMatch(["ML 2", "Vigor 66", "Crustle"], team: team, family: Self.family) == .noMatch)
        // A name missed by OCR: wait for a full read.
        #expect(PokemonNameMatching.partyMatch(["Lapras730", "Crustle"], team: team, family: Self.family) == .noMatch)
    }

    @Test func ourTeamInAnotherOrderIsFlagged() {
        #expect(PokemonNameMatching.partyMatch(["Blastoise", "Lapras730", "Crustle"], team: ["Lapras", "Blastoise", "Crustle"],
                                         family: Self.family) == .wrongOrder)
    }
}
