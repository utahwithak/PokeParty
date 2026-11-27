import BattleObservation
import Foundation
import Testing

struct SnapshotCompatibilityTests {
    @Test func legacyHeaderSnapshotStillDecodes() throws {
        let data = Data(#"{"myIcons":[],"fainted":[],"myName":"Lapras","myShields":2}"#.utf8)
        let snapshot = try JSONDecoder().decode(BattleSnapshot.self, from: data)
        #expect(snapshot.myName == "Lapras")
        #expect(snapshot.myShields == 2)
        #expect(snapshot.hpBars == nil)
        #expect(snapshot.chargedButtons == nil)
        #expect(snapshot.switchPromptShowing == nil)
        #expect(snapshot.shieldPromptShowing == nil)
    }

    @Test func recordedHUDSnapshotKeepsItsWireFormat() throws {
        let data = Data(#"""
        {
            "myIcons": [{"r":111,"g":166,"b":215}], "fainted": [],
            "flash":"superEffective", "result":"win",
            "screenText":[{"text":"Lapras used Surf!","y":0.4}],
            "hpBars":[{"x":0.1,"y":0.2,"fill":0.7}],
            "chargedButtons":[{"slot":0,"fill":0.8,"ready":true}],
            "switchCards":[{"slot":1,"hp":0.5,"lit":0.2}],
            "switchPrompt":{"options":[{"name":"Lapras","x":0.23}],"secondsLeft":9},
            "shieldPrompt":"offer", "shieldPromptShowing":true,
            "futurePeerField":"ignored"
        }
        """#.utf8)
        let snapshot = try JSONDecoder().decode(BattleSnapshot.self, from: data)
        #expect(snapshot.result == .win)
        #expect(snapshot.flash == .superEffective)
        #expect(snapshot.shieldPrompt == .offer)
        #expect(snapshot.hpBars?.first?.fill == 0.7)
        #expect(snapshot.chargedButtons?.first?.ready == true)
        #expect(snapshot.switchPrompt?.options.first?.cp == nil)
        #expect(snapshot.screenText?.first?.x == nil)

        let encoded = try JSONEncoder().encode(snapshot)
        let restored = try JSONDecoder().decode(BattleSnapshot.self, from: encoded)
        #expect(restored == snapshot)
        let wire = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        #expect(wire["result"] as? String == "win")
        #expect(wire["shieldPrompt"] as? String == "offer")
    }

    @Test func explicitDismissalStaysDistinctFromAnUnreadPrompt() throws {
        let unread = BattleSnapshot(myIcons: [])
        let dismissed = BattleSnapshot(
            myIcons: [], hpBars: [], chargedButtons: [],
            switchPromptShowing: false, shieldPromptShowing: false)
        let decoder = JSONDecoder(), encoder = JSONEncoder()
        let restoredUnread = try decoder.decode(BattleSnapshot.self, from: encoder.encode(unread))
        let restoredDismissed = try decoder.decode(BattleSnapshot.self, from: encoder.encode(dismissed))
        #expect(restoredUnread.switchPromptShowing == nil)
        #expect(restoredDismissed.switchPromptShowing == false)
        #expect(restoredUnread.hpBars == nil)
        #expect(restoredDismissed.hpBars == [])
        #expect(restoredUnread.shieldPromptShowing == nil)
        #expect(restoredDismissed.shieldPromptShowing == false)
    }
}
