import Foundation
// usage: replay [--rescore [--buttons] [--video-taps]] <session folder>
//   --rescore: re-run only the trackers over readings.jsonl; --buttons: and read the charged-move buttons again;
//   --video-taps: use the taps read off the frames' touch rings instead of the recorded clicks; --no-taps: none
let rescore = CommandLine.arguments.contains("--rescore"), rereadButtons = CommandLine.arguments.contains("--buttons")
let videoTaps = CommandLine.arguments.contains("--video-taps"), noTaps = CommandLine.arguments.contains("--no-taps")
let folder = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first { !$0.hasPrefix("--") } ?? ".")
// Charged-move costs for the energy check, from the app's bundled game master.
// The binary is tools/practice-battler/bin/replay.
let gamemaster = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    .appending(path: "../../../PokeParty/Resources/seed_gamemaster.json")
var costs: [String: Int] = [:], powers: [String: Int] = [:]
if let data = try? Data(contentsOf: gamemaster),
   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
   let moves = json["moves"] as? [[String: Any]] {
    for move in moves {
        guard let name = move["name"] as? String, let energy = move["energy"] as? Int, energy > 0 else { continue }
        costs[EnergyTracker.key(name)] = energy
        powers[EnergyTracker.key(name)] = move["power"] as? Int
    }
}
if rescore {
    do { print(try BattleReplay.rescore(folder, chargedMoveCosts: costs, chargedMovePowers: powers, rereadButtons: rereadButtons, videoTaps: videoTaps, noTaps: noTaps)) } catch { print("error: \(error)") }
    exit(0)
}
do {
    let summary = try BattleReplay.run(folder, chargedMoveCosts: costs, chargedMovePowers: powers) { _ in }
    print(summary.text)
} catch { print("error: \(error)") }
