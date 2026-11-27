import BattleObservation
import BattleTracking
import Testing

@Suite struct ShieldTrackerTests {
    @Test func aDelayedHeaderDropBelongsToThePromptThatJustClosed() throws {
        var tracker = ShieldTracker()
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 2), at: 0)
        tracker.apply(BattleSnapshot(myIcons: [], shieldPrompt: .incoming), at: 1)
        #expect(!tracker.awaitingDecision)
        tracker.apply(BattleSnapshot(myIcons: [], shieldPrompt: .offer), at: 2)
        tracker.apply(BattleSnapshot(myIcons: [], shieldPrompt: .offer), at: 2.1)
        #expect(tracker.throwsAtUs.count == 1)
        #expect(tracker.awaitingDecision)
        tracker.noteShieldTap(at: 2.2)
        #expect(!tracker.awaitingDecision)
        tracker.apply(BattleSnapshot(myIcons: [], shieldPromptShowing: false), at: 3)
        // The header can remain hidden throughout the charged-move animation.
        tracker.apply(BattleSnapshot(myIcons: []), at: 8)
        #expect(tracker.throwsAtUs.last?.settled == false)
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 1), at: 9)
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 1), at: 12)
        let incoming = try #require(tracker.throwsAtUs.last)
        #expect(incoming.shieldsBefore == 2)
        #expect(incoming.shieldedAt == 9)
        #expect(incoming.settled)
        #expect(tracker.unexplainedDrops.isEmpty)
    }

    @Test func anOpponentShieldDoesNotShieldTheirAttack() {
        var tracker = ShieldTracker()
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 2, opponentShields: 2), at: 0)
        tracker.apply(BattleSnapshot(myIcons: [], shieldPrompt: .offer), at: 1)
        tracker.noteNotNow(at: 1.1)
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 2, opponentShields: 1, shieldPromptShowing: false), at: 2)
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 2), at: 5)
        #expect(tracker.throwsAtUs.last?.shielded == false)
        #expect(tracker.throwsAtUs.last?.settled == true)
        #expect(tracker.opponentShieldsUsed == [2])
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 1), at: 6)
        #expect(tracker.unexplainedDrops == [6])
    }

    @Test func aNewBattleClearsPromptsThrowsAndCounts() {
        var tracker = ShieldTracker()
        tracker.apply(BattleSnapshot(myIcons: [], myShields: 0, shieldPrompt: .noneLeft), at: 0)
        #expect(tracker.throwsAtUs.last?.noneLeft == true)
        #expect(!tracker.awaitingDecision)
        tracker.apply(BattleSnapshot(myIcons: [], battleStarted: true), at: 10)
        #expect(tracker.prompt == nil)
        #expect(tracker.throwsAtUs.isEmpty)
        #expect(tracker.myShields == nil)
        #expect(tracker.notes.isEmpty)
    }
}
