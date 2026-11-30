import Foundation
import Testing
@testable import PokeParty

@Suite struct OpponentTrackerSnapshotTests {
    private func tracker() -> OpponentTracker {
        var tracker = OpponentTracker(catalog: { name, _ in
            OpponentTracker.Species(name: name, fastMoves: [
                .init(name: "Slow", duration: 2, energyGain: 8, prior: 0.6),
                .init(name: "Quick", duration: 1, energyGain: 5, prior: 0.4)
            ], chargedCosts: ["CHEAP": 35, "COSTLY": 60])
        })
        tracker.hitShare = { _, move in move == "Slow" ? 0.04 : 0.02 }
        tracker.hitEffect = { _, move in move == "Slow" ? 1.6 : 1 }
        tracker.ourEffect = { _ in nil }
        return tracker
    }

    private func roundTrip(_ source: OpponentTracker) throws -> OpponentTracker {
        let data = try JSONEncoder().encode(source.snapshot())
        let snapshot = try JSONDecoder().decode(OpponentTracker.Snapshot.self, from: data)
        var restored = tracker()
        try restored.restore(snapshot)
        return restored
    }

    private func compare(_ a: OpponentTracker, _ b: OpponentTracker, at time: Double) throws {
        #expect(a.estimates(at: time) == b.estimates(at: time))
        #expect(a.fastMoveRemaining(at: time) == b.fastMoveRemaining(at: time))
        #expect(a.energyBeforeLastThrow() == b.energyBeforeLastThrow())
        #expect(a.throwsAtUs == b.throwsAtUs)
        for index in a.pokemon.indices {
            #expect(a.hypotheses(for: index, at: time) == b.hypotheses(for: index, at: time))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        #expect(try encoder.encode(a.snapshot()) == encoder.encode(b.snapshot()))
    }

    @Test func runningPhaseAndBenchReturn() throws {
        var original = tracker()
        original.opponentIn("A", at: 100)
        original.setRunning(true, at: 100)
        original.ourDrop(0.04, at: 102)
        original.ourDrop(0.04, at: 104)
        #expect(original.fastMoveRemaining(at: 104.5) != nil)
        var restored = try roundTrip(original)
        try compare(original, restored, at: 104.5)
        for time in [105.0, 106.5, 108.0] {
            original.tick(at: time)
            restored.tick(at: time)
            try compare(original, restored, at: time)
        }
        original.opponentIn("B", at: 108)
        restored.opponentIn("B", at: 108)
        let bank = original.hypotheses(for: 0, at: 108)
        restored = try roundTrip(restored)
        original.tick(at: 115)
        restored.tick(at: 115)
        #expect(original.hypotheses(for: 0, at: 115) == bank)
        try compare(original, restored, at: 115)
        original.opponentIn("A", at: 116)
        restored.opponentIn("A", at: 116)
        try compare(original, restored, at: 120)
    }

    @Test(arguments: [false, true])
    func pendingBannerAndChargePause(ownCharge: Bool) throws {
        var original = tracker()
        original.opponentIn("A", at: 0)
        original.setRunning(true, at: 0)
        original.setRunning(false, at: 9.5)
        if !ownCharge { original.opponentThrew(at: 9.5) }
        var restored = try roundTrip(original)
        if !ownCharge {
            original.moveBanner(user: "A", move: "costly", at: 11)
            restored.moveBanner(user: "A", move: "costly", at: 11)
            #expect(original.pokemon[0].seenMoves == ["costly"])
        }
        original.tick(at: 12)
        restored.tick(at: 12)
        try compare(original, restored, at: 12)
        restored = try roundTrip(restored)
        original.setRunning(true, at: 14)
        restored.setRunning(true, at: 14)
        try compare(original, restored, at: 18)
    }

    @Test func shortHideAndUnnamedThrowTimeout() throws {
        var original = tracker()
        original.opponentIn("A", at: 0)
        original.setRunning(true, at: 0)
        original.setRunning(false, at: 5)
        var restored = try roundTrip(original)
        original.setRunning(true, at: 5.5)
        restored.setRunning(true, at: 5.5)
        try compare(original, restored, at: 8)
        original.opponentThrew(at: 8)
        restored.opponentThrew(at: 8)
        restored = try roundTrip(restored)
        original.tick(at: 20)
        restored.tick(at: 20)
        #expect(original.throwsAtUs.last?.settled == true)
        try compare(original, restored, at: 20)
    }

    @Test func pendingEffectivenessEvidenceAndDependencies() throws {
        var original = tracker()
        original.opponentIn("A", at: 0)
        original.setRunning(true, at: 0)
        original.ourDrop(0.04, at: 2)
        original.effectivenessLabel(superEffective: true, at: 2.1)
        var restored = try roundTrip(original)
        original.tick(at: 3)
        restored.tick(at: 3)
        #expect(original.labelChecks.count == 1)
        #expect(original.labelChecks[0].expected.contains("—"))
        try compare(original, restored, at: 3)
        // Callbacks come from the destination tracker, including when a new
        // species appears or fresh damage evidence arrives after restoration.
        original.opponentIn("B", at: 4)
        restored.opponentIn("B", at: 4)
        original.ourDrop(0.02, at: 6)
        restored.ourDrop(0.02, at: 6)
        try compare(original, restored, at: 6)
    }

    @Test func snapshotIsIndependentAndRejectsFutureVersion() throws {
        var original = tracker()
        original.opponentIn("A", at: 0)
        original.setRunning(true, at: 0)
        let snapshot = original.snapshot()
        original.opponentThrew(at: 10)
        var restored = tracker()
        try restored.restore(snapshot)
        #expect(restored.throwsAtUs.isEmpty)
        let data = try JSONEncoder().encode(snapshot)
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["version"] = 999
        let future = try JSONDecoder().decode(OpponentTracker.Snapshot.self,
            from: JSONSerialization.data(withJSONObject: object))
        #expect(throws: OpponentTracker.SnapshotError.self) { try restored.restore(future) }
        #expect(restored.throwsAtUs.isEmpty)
    }
}
