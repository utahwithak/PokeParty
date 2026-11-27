//
//  TempoTrackerTests.swift
//  PokePartyTests
//

import Testing
import BattleTracking

@Suite struct TempoTrackerTests {
    @Test() func aVoluntarySwitchStartsTheTimer() {
        var tracker = TempoTracker()
        tracker.setActive(.mine, index: 0, at: 0)
        #expect(tracker.switchRemaining(.mine, at: 5) == 0)         // the lead isn't a switch
        tracker.setActive(.mine, index: 1, at: 10)
        #expect(tracker.switchRemaining(.mine, at: 10) == TempoTracker.switchTimer)
        #expect(tracker.switchRemaining(.mine, at: 15) == TempoTracker.switchTimer - 5)
        #expect(tracker.switchRemaining(.mine, at: 10 + TempoTracker.switchTimer) == 0)
        #expect(tracker.switchRemaining(.theirs, at: 15) == 0)      // the other side is unaffected
    }

    @Test() func settingTheSameActiveAgainDoesNothing() {
        var tracker = TempoTracker()
        tracker.setActive(.theirs, index: 0, at: 0)
        tracker.setActive(.theirs, index: 0, at: 10)
        #expect(tracker.switchRemaining(.theirs, at: 10) == 0)
    }

    @Test() func aSwitchAfterAFaintDoesNotStartTheTimer() {
        var tracker = TempoTracker()
        tracker.setActive(.theirs, index: 0, at: 0)
        tracker.fainted(.theirs, index: 0, at: 10)
        tracker.setActive(.theirs, index: 1, at: 20)
        #expect(tracker.switchRemaining(.theirs, at: 20) == 0)
    }
    @Test func aLateFaintRestoresThePreviousSwitchTimer() {
        var tracker = TempoTracker()
        tracker.setActive(.mine, index: 0, at: 0)
        tracker.setActive(.mine, index: 1, at: 10)
        tracker.setActive(.mine, index: 2, at: 20)
        tracker.fainted(.mine, index: 1, at: 22)
        #expect(tracker.active(.mine) == 2)
        #expect(tracker.switchRemaining(.mine, at: 22) == TempoTracker.switchTimer - 12)
    }
}
