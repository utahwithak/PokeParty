import BattleObservation
import Testing

struct PokemonNameMatchingTests {
    @Test(arguments: [
        ("Тохарех", "Toxapex", true),
        ("Flabébé42", "Flabebe", true),
        ("Palkia", "Palkia (Origin)", true),
        ("Kyurem", "Kyurem (White)", true),
        ("Lapras730", "Lapras", true),
        ("", "", false),
        ("ML 2", "Mewtwo", false),
        ("Lapras", "Crustle", false)
    ])
    func matchesSpeciesNicknamesAndOCR(a: String, b: String, expected: Bool) {
        #expect(PokemonNameMatching.samePokemon(a, b) == expected)
        #expect(PokemonNameMatching.samePokemon(b, a) == expected)
    }

    @Test func closestRosterMatchWinsOverAnotherToleratedOCRReading() {
        #expect(PokemonNameMatching.bestMatch("Lapras", in: [nil, "Lapres", "Lapras730"]) == 2)
        #expect(PokemonNameMatching.bestMatch("Crustle", in: [nil, "Lapras", nil]) == nil)
    }

    @Test func incompletePartyReadUsesPositionWithoutShiftingTheSlots() {
        let screen = PartyScreen(members: [
            PartyMember(name: "Lapras", x: 0.23),
            PartyMember(name: "Crustle", x: 0.76),
        ])
        #expect(screen.slots.map(\.slot) == [0, 2])
        #expect(screen.slots.map { $0.member.name } == ["Lapras", "Crustle"])
        // An unrelated label must not become a roster member.
        let noise = PartyScreen(members: [PartyMember(name: "Label", x: 0.1)])
        #expect(noise.slots.isEmpty)
    }
}
