import BattleObservation
import Testing
@testable import PokeParty

@Suite struct MoveLabelTests {
    @Test() func moveNamesAreCapitalsAndNotLabels() {
        #expect(MoveLabel.isMoveName("PSYSHOCK"))
        #expect(MoveLabel.isMoveName("PSYSHOEK"))
        #expect(!MoveLabel.isMoveName("SURER EFFECTIVE"))
        #expect(!MoveLabel.isMoveName("Kyurem"))
        #expect(!MoveLabel.isMoveName("Switch in a new Pokémon?"))
        #expect(!MoveLabel.isMoveName("NOT NOW"))
        #expect(MoveLabel(name: "SECRET SWORD", x: 0.49).buttonX == 0.5)
        #expect(MoveLabel(name: "FLAMETHROWER", x: 0.68).slot == 1)
    }
}
