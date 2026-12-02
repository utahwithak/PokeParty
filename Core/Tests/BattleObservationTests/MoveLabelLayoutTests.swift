import BattleObservation
import Testing

struct MoveLabelLayoutTests {
    @Test func twoButtonsSitOnTheRow() {
        // Mandibuzz, live 2026-12-02 113852: names at y 0.947.
        let left = MoveLabel(name: "DARK PULSE", x: 0.31, y: 0.947)
        let right = MoveLabel(name: "SHADOW BALL", x: 0.69, y: 0.947)
        #expect(left.slot == 0 && left.buttonX == 0.31 && left.buttonY == MoveLabel.rowY)
        #expect(right.slot == 1 && right.buttonX == 0.69 && right.buttonY == MoveLabel.rowY)
    }

    @Test func aMegasThreeButtonsHaveTheirOwnLayout() {
        // Mega Sableye, live 2026-12-02 114237: the side names further out, the third raised in the middle.
        let left = MoveLabel(name: "FOUL PLAY", x: 0.216, y: 0.947)
        let middle = MoveLabel(name: "NIGHT SHADE+", x: 0.498, y: 0.892)
        let right = MoveLabel(name: "DAZZLING GLEAM", x: 0.784, y: 0.947)
        #expect(left.slot == 0 && left.buttonX == 0.214 && left.buttonY == MoveLabel.rowY)
        #expect(middle.slot == 2 && middle.buttonX == 0.5 && middle.buttonY == MoveLabel.raisedY)
        #expect(right.slot == 1 && right.buttonX == 0.786 && right.buttonY == MoveLabel.rowY)
        // Ready, the labels sit lower (0.905 / 0.96): still the same buttons.
        #expect(MoveLabel(name: "NIGHT SHADE+", x: 0.5, y: 0.905).slot == 2)
        #expect(MoveLabel(name: "FOUL PLAY", x: 0.214, y: 0.96).slot == 0)
    }

    @Test func aSingleMoveAndOldRecordingsAreUnchanged() {
        let only = MoveLabel(name: "SURF", x: 0.5, y: 0.947)
        #expect(only.slot == 0 && only.buttonX == 0.5)
        // No y (recorded before it was kept): on the row.
        let old = MoveLabel(name: "SURF", x: 0.5)
        #expect(old.slot == 0 && old.buttonY == MoveLabel.rowY)
    }
}
