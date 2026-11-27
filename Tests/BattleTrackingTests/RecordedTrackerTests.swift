import BattleObservation
import BattleTracking
import Foundation
import Testing

struct RecordedTrackerTests {
    @Test func recordedPartyAndForcedSwitchPreserveRosterOrder() throws {
        let fixture = try load("party-and-forced-switch")
        var tracker = SwitchTracker()
        for event in fixture.events { tracker.apply(event.snapshot, at: event.t) }
        // The party card reads Ursaluna2, Lunala, Melmetal1; Lunala then faints and Melmetal enters.
        #expect(tracker.roster.map { PokemonNameMatching.normalized($0 ?? "") } == ["ursaluna", "lunala", "melmetal"])
        #expect(tracker.active == 2)
        #expect(tracker.fainted == [1])
        #expect(tracker.bench.map { PokemonNameMatching.normalized($0.name ?? "") } == ["ursaluna"])
    }

    @Test func recordedShieldIsAttributedAfterTheHeaderReturns() throws {
        let fixture = try load("delayed-shield-header")
        var tracker = ShieldTracker()
        for event in fixture.events { tracker.apply(event.snapshot, at: event.t) }
        // Incoming at 63.997 s, offer at 64.747 s, count returns as one shield at 71.960 s.
        #expect(tracker.throwsAtUs.count == 1)
        let incoming = try #require(tracker.throwsAtUs.first)
        #expect(incoming.shieldsBefore == 2)
        #expect(incoming.shielded)
        #expect(incoming.settled)
        #expect(tracker.myShields == 1)
        #expect(tracker.unexplainedDrops.isEmpty)
    }

    @Test func recordedPartialMoveLabelsDoNotResetEnergy() throws {
        let fixture = try load("partial-energy-labels")
        var tracker = EnergyTracker(costs: fixture.costs)
        var firstEstimateAt: TimeInterval?
        var previousEnergy: Double?
        for event in fixture.events {
            tracker.apply(event.snapshot, at: event.t)
            if let estimate = tracker.estimatedAt {
                if firstEstimateAt == nil { firstEstimateAt = estimate }
                #expect(estimate == firstEstimateAt)
            }
            if let before = previousEnergy, let current = tracker.energy { #expect(current >= before) }
            previousEnergy = tracker.energy
        }
        #expect(firstEstimateAt != nil)
        #expect(Set(tracker.moves.map(\.name)) == ["HIGHHORSEPOWER", "ICEPUNCH"])
    }

    @Test func recordedOwnThrowSpendsEnergyWhileTheButtonsAreHidden() throws {
        let fixture = try load("recorded-energy-spend")
        var tracker = EnergyTracker(costs: fixture.costs)
        var throwsObserved = 0
        for event in fixture.events {
            tracker.apply(event.snapshot, at: event.t)
            if let move = event.ownThrow {
                #expect(event.evidence == "Ursaluna used High Horsepower")
                let before = try #require(tracker.energy)
                #expect(before >= 55)
                #expect(tracker.moves.isEmpty)
                tracker.noteThrow(named: move)
                let after = try #require(tracker.energy)
                #expect(abs(before - after - 55) < 0.001)
                throwsObserved += 1
            }
        }
        #expect(throwsObserved == 1)
    }

    private func load(_ name: String) throws -> RecordingFixture {
        let url = try #require(Bundle.module.url(forResource: name, withExtension: "json"))
        return try JSONDecoder().decode(RecordingFixture.self, from: Data(contentsOf: url))
    }
}

private struct RecordingFixture: Decodable {
    let costs: [String: Int]
    let events: [Event]

    struct Event: Decodable {
        let t: TimeInterval
        let snapshot: BattleSnapshot
        let ownThrow: String?
        let evidence: String?
    }
}
