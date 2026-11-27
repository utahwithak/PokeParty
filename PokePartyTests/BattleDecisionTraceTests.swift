import Foundation
import Testing
@testable import PokeParty

@Suite struct BattleDecisionTraceTests {
    @Test func roundTripPreservesUnknownsEnergyBoundsAndBenchState() throws {
        var state = BattleSituation(opponent: "opponent", opponentEnergy: 55,
                                    opponentSeenMoves: ["seen"], myMoves: ["cheap", "dear"])
        state.opponentEnergyLow = 35
        state.myShields = 0
        state.myRoster = ["ours", nil, "bench"]
        state.myFainted = [1]
        state.myBenchHP = [2: 0.4]
        state.myEnergies = [BattleEnergyState(moves: ["banked"], energy: 73)]
        state.opponents = [BattleOpponentState(name: "opponent", energy: 55,
                                               seenMoves: ["seen"], energyLow: 35)]
        let frame = BattleDecisionFrame(
            battleNumber: 2, t: 45, source: .inputAttempt, state: state,
            action: .init(kind: .charge, slot: 1, name: "dear", undercharge: true))
        let decoded = try JSONDecoder().decode(BattleDecisionFrame.self, from: JSONEncoder().encode(frame))
        #expect(decoded.schemaVersion == 1)
        #expect(decoded.battleNumber == 2)
        #expect(decoded.state.myHP == nil)
        #expect(decoded.state.myEnergy == nil)
        #expect(decoded.state.myShields == 0)
        #expect(decoded.state.opponentEnergyLow == 35)
        #expect(decoded.state.opponentEnergy == 55)
        #expect(decoded.state.myRoster[1] == nil)
        #expect(decoded.state.myFainted == [1])
        #expect(decoded.state.myBenchHP[2] == 0.4)
        #expect(decoded.state.myEnergies.first?.energy == 73)
        #expect(decoded.state.opponents.first?.energyLow == 35)
        #expect(decoded.action == frame.action)
        #expect(decoded.outcome == nil)
    }

    @Test func capturingAFrameDoesNotChangeThePlayersAction() throws {
        let player = ShadowBattler()
        let before = player.plannedAction(at: 10)
        let frame = player.decisionFrame(at: 10)
        #expect(player.plannedAction(at: 10) == before)
        #expect(frame.action == nil)
        let failed = player.decisionFrame(at: 10, source: .inputFailed,
                                         action: .shield(false), outcome: nil)
        #expect(failed.action?.kind == .shield)
        #expect(failed.action?.shield == false)
        #expect(failed.outcome == nil)
    }

    #if os(macOS) && BETA_SCAN
    @Test func recordingReportsUnencodableFramesAndKeepsValidOnes() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = try RecordingWriter(folder: folder, name: "test", started: Date(), source: "test")
        let state = BattleSituation(opponent: "opponent", opponentSeenMoves: [], myMoves: [])
        let valid = BattleDecisionFrame(battleNumber: 1, t: 1, source: .observation,
                                        state: state, outcome: "win")
        var invalid = valid
        invalid.state.myHP = .nan
        await writer.writeDecisions([invalid, valid], appBuild: "test-build")
        let summary = await writer.finish(at: Date())
        #expect(summary.decisionFrames == 1)
        #expect(summary.decisionWriteFailures == 1)
        let lines = try String(contentsOf: folder.appendingPathComponent("decisions.jsonl"), encoding: .utf8)
            .split(separator: "\n")
        #expect(lines.count == 1)
        let recorded = try JSONDecoder().decode(BattleDecisionFrame.self, from: Data(lines[0].utf8))
        #expect(recorded.outcome == "win")
    }
    #endif
}
