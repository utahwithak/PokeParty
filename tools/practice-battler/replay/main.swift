import Foundation
// usage: replay [--rescore [--buttons] [--hp] [--video-taps]] <session folder>
//   --rescore: re-run only the trackers over readings.jsonl; --buttons: and read the charged-move buttons again;
//   --hp: and the HP bars, at full precision (for the opponent model's damage evidence);
//   --video-taps: use the taps read off the frames' touch rings instead of the recorded clicks; --no-taps: none
let rescore = CommandLine.arguments.contains("--rescore"), rereadButtons = CommandLine.arguments.contains("--buttons")
let rereadHP = CommandLine.arguments.contains("--hp")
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
// The opponent model's species, moves and damage: the league from the highest CP read in the session.
struct GameMasterFile: Decodable { var pokemon: [Pokemon]; var moves: [Move] }
let readingsText = (try? String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8)) ?? ""
let maxCP = readingsText.split(separator: "\n").compactMap { line -> Int? in
    guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { return nil }
    if json["kind"] as? String == "opponent" { return json["cp"] as? Int }
    let members = ((json["snapshot"] as? [String: Any])?["partyScreen"] as? [String: Any])?["members"] as? [[String: Any]]
    return members?.compactMap { $0["cp"] as? Int }.max()
}.max() ?? 1500
let cap = maxCP <= 1500 ? 1500 : maxCP <= 2500 ? 2500 : 10000
let resources = gamemaster.deletingLastPathComponent()
var catalog: OpponentCatalog?
if let gm = try? JSONDecoder().decode(GameMasterFile.self, from: Data(contentsOf: gamemaster)),
   let rankings = try? JSONDecoder().decode([RankingEntry].self, from: Data(contentsOf: resources.appending(path: "seed_rankings_\(cap).json"))) {
    catalog = OpponentCatalog(pokemon: gm.pokemon, moves: gm.moves, rankings: rankings, cpCap: cap)
} else { print("warning: no opponent catalog") }
if rescore {
    do { print(try BattleReplay.rescore(folder, chargedMoveCosts: costs, chargedMovePowers: powers, catalog: catalog, rereadButtons: rereadButtons,
                                        rereadHP: rereadHP, videoTaps: videoTaps, noTaps: noTaps)) } catch { print("error: \(error)") }
    exit(0)
}
do {
    let summary = try BattleReplay.run(folder, chargedMoveCosts: costs, chargedMovePowers: powers, catalog: catalog) { _ in }
    print(summary.text)
} catch { print("error: \(error)") }
