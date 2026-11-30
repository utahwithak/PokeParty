import BattleObservation
import Testing

struct ObservationTextMatchingTests {
    @Test(arguments: [
        ("Ice Punch", "ICE_PUNCH", true),
        ("PSYSHOCK", "PSYSHOEK", true),
        ("Surf", "Earthquake", false),
        ("SURF", "SURE", true)
    ])
    func recognizesMoveNamesDespiteFormattingAndOCRSlips(a: String, b: String, expected: Bool) {
        #expect(ObservationTextMatching.sameMove(a, b) == expected)
    }
}
