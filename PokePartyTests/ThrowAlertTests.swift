import Testing
@testable import PokeParty

@Suite struct ThrowAlertTests {
    @Test() func wordingFollowsTheCall() {
        let lethal = ThrowAlert.Incoming(moveName: "Blast", call: .shield, damageShare: 1.2, lethal: true)
        #expect(lethal.headline == "Shield Blast")
        #expect(lethal.detail.contains("faint"))
        let chip = ThrowAlert.Incoming(moveName: "Poke", call: .takeIt, damageShare: 0.18, lethal: false)
        #expect(chip.headline == "Tank Poke")
        #expect(chip.detail.contains("18%"))
        let bare = ThrowAlert.Incoming(moveName: "Blast", call: .noShields, damageShare: 0.4, lethal: false)
        #expect(bare.detail.contains("No shields"))
    }
}
