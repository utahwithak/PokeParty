#if os(macOS) && BETA_SCAN
import BattleObservation
import Foundation
import Testing
@testable import PokeParty

@Suite struct BattleReplayTraceTests {
    private struct Reading: Encodable {
        var i: Int
        var t: Double
        var kind = "snapshot"
        var snapshot: BattleSnapshot
    }

    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let frame = #"{"i":1,"t":1,"file":"missing.jpg"}"#
        try (frame + "\n").write(to: folder.appendingPathComponent("frames.jsonl"), atomically: true, encoding: .utf8)
        let encoder = JSONEncoder()
        let initial = BattleSnapshot(myIcons: [])
        var result = initial
        result.result = .win
        let lines = try [Reading(i: 1, t: 1, snapshot: initial), Reading(i: 2, t: 2, snapshot: result)]
            .map { String(decoding: try encoder.encode($0), as: UTF8.self) }.joined(separator: "\n") + "\n"
        try lines.write(to: folder.appendingPathComponent("readings.jsonl"), atomically: true, encoding: .utf8)
        let future = BattleKnownOpponent(speciesId: "future", speciesName: "Future",
                                         fastMoveId: "FAST", fastConfirmed: true,
                                         chargedMoveIds: ["SECRET_MOVE"], shadow: false)
        try encoder.encode([future]).write(to: folder.appendingPathComponent("opponents.json"))
        return folder
    }

    @Test func replayExportPreservesUnknownsAndResultsWithoutFutureOpponents() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = try Data(contentsOf: folder.appendingPathComponent("readings.jsonl"))
        let output = folder.appendingPathComponent("decisions-replay.jsonl")
        _ = try await BattleReplay.rescore(folder, noTaps: true, decisionTrace: output)
        let frames = try String(contentsOf: output, encoding: .utf8).split(separator: "\n")
            .map { try JSONDecoder().decode(BattleDecisionFrame.self, from: Data($0.utf8)) }
        #expect(frames.count == 2)
        #expect(frames.first?.outcome == nil)
        #expect(frames.last?.outcome == "win")
        #expect(frames.first?.state.myHP == nil)
        #expect(frames.allSatisfy { $0.state.knownOpponents.isEmpty })
        #expect(try Data(contentsOf: folder.appendingPathComponent("readings.jsonl")) == source)
        let metadata = try #require(JSONSerialization.jsonObject(
            with: Data(contentsOf: output.appendingPathExtension("metadata.json"))) as? [String: Any])
        #expect(metadata["source"] as? String == "reconstructedReplay")
        #expect(metadata["hindsightOpponentsLoaded"] as? Bool == false)
    }

    @Test func replayExportRefusesToOverwriteAnExistingTrace() async throws {
        let folder = try fixture()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("existing.jsonl")
        let original = Data("original trace".utf8)
        try original.write(to: output)
        do {
            _ = try await BattleReplay.rescore(folder, noTaps: true, decisionTrace: output)
            Issue.record("Export should have refused an existing output file")
        } catch {
            #expect(try Data(contentsOf: output) == original)
        }
    }
}
#endif
