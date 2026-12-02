import BattleObservation
import BattleTracking
import Testing

@Suite struct HPTrackerTests {
    private func bars(mine: Double, theirs: Double) -> [HPBar] {
        [HPBar(x: 0.06, y: 0.1, fill: mine), HPBar(x: 0.5, y: 0.1, fill: theirs)]
    }

    @Test func aDropMustHoldAndIsTimedAtItsFirstFrame() throws {
        var tracker = HPTracker()
        tracker.apply(bars(mine: 1, theirs: 1), at: 0)
        #expect(tracker.mine.level == nil)
        tracker.apply(bars(mine: 1, theirs: 1), at: 0.1)
        #expect(tracker.mine.level == 1)
        // A single bad reading must not register as damage.
        tracker.apply(bars(mine: 0.7, theirs: 1), at: 0.2)
        tracker.apply(bars(mine: 1, theirs: 1), at: 0.3)
        #expect(tracker.mine.drops.isEmpty)
        tracker.apply(bars(mine: 1, theirs: 1), at: 0.35)
        tracker.apply(bars(mine: 0.9, theirs: 1), at: 0.4)
        tracker.apply(bars(mine: 0.9, theirs: 1), at: 0.5)
        let drop = try #require(tracker.mine.drops.last)
        #expect(abs(drop.amount - 0.1) < 0.0001)
        #expect(drop.t == 0.4)
        #expect(tracker.theirs.drops.isEmpty)
    }

    @Test func aCameraSwingDoesNotGiveTheIncomingOpponentOurHP() {
        var tracker = HPTracker()
        tracker.apply(bars(mine: 0.12, theirs: 0.8), at: 0)
        tracker.apply(bars(mine: 0.12, theirs: 0.8), at: 0.1)
        tracker.reset(.theirs, expected: 1)
        // Our nearly fainted bar has swung over to the opponent's usual position.
        let swung = [HPBar(x: 0.5, y: 0.1, fill: 0.12)]
        tracker.apply(swung, at: 0.2)
        tracker.apply(swung, at: 0.3)
        #expect(tracker.theirs.level == nil)
        #expect(tracker.mine.level == 0.12)
        tracker.apply(bars(mine: 0.12, theirs: 1), at: 0.4)
        tracker.apply(bars(mine: 0.12, theirs: 1), at: 0.5)
        #expect(tracker.theirs.level == 1)
    }

    @Test func chargedDamageWaitsForTheBarToFinishDraining() {
        var tracker = HPTracker()
        tracker.apply(bars(mine: 1, theirs: 1), at: 0)
        tracker.apply(bars(mine: 1, theirs: 1), at: 0.1)
        tracker.estimate(.mine, level: 0.5, at: 1)
        tracker.apply(bars(mine: 1, theirs: 1), at: 1.1)
        tracker.apply(bars(mine: 1, theirs: 1), at: 1.2)
        #expect(tracker.mine.level == 0.5)
        #expect(tracker.mine.estimated != nil)
        // Two agreeing readings replace the estimate without counting fast-move damage.
        tracker.apply(bars(mine: 0.52, theirs: 1), at: 1.3)
        tracker.apply(bars(mine: 0.52, theirs: 1), at: 1.4)
        #expect(tracker.mine.level == 0.52)
        #expect(tracker.mine.estimated == nil)
        #expect(tracker.mine.drops.isEmpty)
    }
    @Test func `Repeated full readings cannot heal an active Pokemon`() {
        var tracker = HPTracker()
        for t in [0.0, 0.1] { tracker.apply(bars(mine: 0.3, theirs: 0.6), at: t) }
        for t in [1.0, 1.1, 1.2, 5.0, 5.1, 5.2] {
            tracker.apply(bars(mine: 1, theirs: 1), at: t)
        }
        #expect(tracker.mine.level == 0.3)
        #expect(tracker.theirs.level == 0.6)
        #expect(tracker.mine.drops.isEmpty)
        for t in [6.0, 6.1, 6.2] { tracker.apply(bars(mine: 0.2, theirs: 0.5), at: t) }
        #expect(tracker.mine.level == 0.2)
        #expect(tracker.theirs.level == 0.5)
        tracker.reset(.mine, expected: 1)
        for t in [7.0, 7.1] { tracker.apply(bars(mine: 1, theirs: 0.5), at: t) }
        #expect(tracker.mine.level == 1)
    }

    @Test func `Returning Pokemon rejects full readings above its saved HP`() {
        var tracker = HPTracker()
        tracker.reset(.mine, expected: 0.4)
        for t in [0.0, 0.1, 0.2] { tracker.apply(bars(mine: 1, theirs: 1), at: t) }
        #expect(tracker.mine.level == nil)
        for t in [1.0, 1.1] { tracker.apply(bars(mine: 0.38, theirs: 1), at: t) }
        #expect(tracker.mine.level == 0.38)
    }

    @Test func `Invalid measurements cannot poison HP or create damage`() {
        var tracker = HPTracker()
        for t in [0.0, 0.1] { tracker.apply(bars(mine: 0.5, theirs: 0.5), at: t) }
        for (i, value) in [Double.nan, .infinity, -1, 2].enumerated() {
            tracker.apply(bars(mine: value, theirs: value), at: Double(i + 1))
        }
        #expect(tracker.mine.level == 0.5)
        #expect(tracker.theirs.level == 0.5)
        #expect(tracker.mine.drops.isEmpty)
    }

}
