import BattleObservation
import BattleTracking
import BattleCore
import Foundation
// usage: replay [--rescore [--buttons] [--hp] [--video-taps]] <session folder>
//   --rescore: re-run only the trackers over readings.jsonl; --buttons: and read the charged-move buttons again;
//   --hp: and the HP bars, at full precision (for the opponent model's damage evidence);
//   --video-taps: use the taps read off the frames' touch rings instead of the recorded clicks; --no-taps: none
let rescore = CommandLine.arguments.contains("--rescore"), rereadButtons = CommandLine.arguments.contains("--buttons")
let rereadHP = CommandLine.arguments.contains("--hp")
let videoTaps = CommandLine.arguments.contains("--video-taps"), noTaps = CommandLine.arguments.contains("--no-taps")
// --decision-trace <new-file> exports observations, without loading hindsight opponents.json.
// As with the other valued flags, place it before the final session-folder argument.
let decisionTrace: URL?
if let i = CommandLine.arguments.firstIndex(of: "--decision-trace") {
    guard rescore, i + 2 < CommandLine.arguments.count,
          !CommandLine.arguments[i + 1].hasPrefix("--") else {
        print("error: use --rescore --decision-trace <new-file> <session-folder>")
        exit(1)
    }
    decisionTrace = URL(fileURLWithPath: CommandLine.arguments[i + 1])
} else {
    decisionTrace = nil
}
let folder = URL(fileURLWithPath: CommandLine.arguments.dropFirst().last { !$0.hasPrefix("--") } ?? ".")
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
// Our team for the shield advisor: team.json (saved by the Battle HUD's recordings), else the party screen's
// names with the charged moves seen on the buttons (the fast move is the rankings').
// --no-advisor: the plain shield and throw rules, for comparison.
var advisor: BattleAdvisor?
if !CommandLine.arguments.contains("--no-advisor"), let gm = try? JSONDecoder().decode(GameMasterFile.self, from: Data(contentsOf: gamemaster)),
   let rankings = try? JSONDecoder().decode([RankingEntry].self, from: Data(contentsOf: resources.appending(path: "seed_rankings_\(cap).json"))) {
    let pokemonById = Dictionary(gm.pokemon.map { ($0.speciesId, $0) }, uniquingKeysWith: { a, _ in a })
    let movesById = Dictionary(gm.moves.map { ($0.moveId, $0) }, uniquingKeysWith: { a, _ in a })
    let entries = Dictionary(rankings.map { ($0.speciesId, $0) }, uniquingKeysWith: { a, _ in a })
    var members: [(speciesId: String, fast: String, charged: [String])] = []
    if let data = try? Data(contentsOf: folder.appending(path: "team.json")),
       let team = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
        members = team.compactMap { m in
            guard let id = m["speciesId"] as? String, let fast = m["fastMoveId"] as? String,
                  let charged = m["chargedMoveIds"] as? [String] else { return nil }
            return (id, fast, charged)
        }
    } else {
        var names: [String] = [], labels: Set<String> = [], headerNames: [String: Int] = [:]
        // The button labels seen while each name was out (the header can lag a switch, so counts decide).
        var labelsBy: [String: [String: Int]] = [:], current: String?
        for line in readingsText.split(separator: "\n") {
            guard let json = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let snapshot = json["snapshot"] as? [String: Any] else { continue }
            for m in ((snapshot["partyScreen"] as? [String: Any])?["members"] as? [[String: Any]]) ?? [] {
                if let name = m["name"] as? String, !names.contains(name) { names.append(name) }
            }
            if let name = snapshot["myName"] as? String { headerNames[name, default: 0] += 1; current = name }
            for m in (snapshot["chargedMoves"] as? [[String: Any]]) ?? [] {
                if let name = m["name"] as? String { labels.insert(name); if let current { labelsBy[current, default: [:]][name, default: 0] += 1 } }
            }
        }
        // No party screen (a rematch): the names the header showed often enough.
        if names.isEmpty { names = headerNames.filter { $0.value >= 20 }.sorted { $0.value > $1.value }.map(\.key) }
        let byKey = Dictionary(gm.pokemon.filter { !$0.isShadow }.map { (OpponentCatalog.key($0.speciesName), $0) }, uniquingKeysWith: { a, _ in a })
        for name in names {
            let key = OpponentCatalog.key(name)
            guard key.count >= 4, let species = byKey[key] ?? byKey.filter({ $0.key.hasPrefix(key) && entries[$0.value.speciesId] != nil })
                .min(by: { $0.key.count < $1.key.count })?.value else { continue }
            // Its two charged moves seen most while it was out (any seen, when it never was).
            let seen = labelsBy.filter { PokemonNameMatching.matches($0.key, name) }.values.reduce(into: [String: Int]()) { $0.merge($1, uniquingKeysWith: +) }
            func count(_ id: String) -> Int {
                guard let m = movesById[id] else { return 0 }
                return seen.filter { EnergyTracker.sameMove($0.key, m.name) }.values.reduce(0, +)
            }
            var charged = species.chargedMoves.filter { count($0) > 0 }.sorted { count($0) > count($1) }.prefix(2).map { $0 }
            if charged.isEmpty {
                charged = species.chargedMoves.filter { id in movesById[id].map { m in labels.contains { EnergyTracker.sameMove($0, m.name) } } ?? false }
            }
            guard let fast = entries[species.speciesId]?.moveset.first ?? species.fastMoves.first, !charged.isEmpty,
                  !members.contains(where: { $0.speciesId == species.speciesId }) else { continue }
            members.append((species.speciesId, fast, charged))
        }
    }
    let team = members.compactMap { m -> (battler: BattlePokemon, speciesName: String)? in
        guard let species = pokemonById[m.speciesId] else { return nil }
        let c = MatchupSimulator.Combatant(species: species, shadow: false, fastMoveId: m.fast, chargedMoveIds: m.charged)
        guard let stats = entries[m.speciesId]?.stats.map({ BattlePokemon.Stats(atk: $0.atk, def: $0.def, hp: Int($0.hp)) })
                ?? MatchupSimulator.optimalStats(for: c, cpCap: cap),
              let b = MatchupSimulator.makeBattlePokemon(c, stats: stats, movesById: movesById, shields: 2) else { return nil }
        return (b, species.speciesName)
    }
    if !team.isEmpty {
        // The rollouts' meta: the top 40 ranked (as `TeamFinderModel.buildPool`, which is app-side), and the
        // learned policies from the repo (no app bundle here). --no-rollouts: the quick shield calls only.
        var pool: [TeamFinder.Candidate] = []
        if !CommandLine.arguments.contains("--no-rollouts") {
            for entry in rankings where pool.count < 40 {
                guard entry.moveset.count >= 2,
                      let r = Pokemon.resolve(speciesId: entry.speciesId, pokemonById: pokemonById) else { continue }
                let combatant = MatchupSimulator.Combatant(species: r.species, shadow: r.shadow, fastMoveId: entry.moveset[0],
                                                           chargedMoveIds: Array(entry.moveset[1...].prefix(3)))
                guard let stats = entry.stats.map({ BattlePokemon.Stats(atk: $0.atk, def: $0.def, hp: Int($0.hp)) })
                        ?? MatchupSimulator.optimalStats(for: combatant, cpCap: cap) else { continue }
                let member = TeamMember(speciesId: r.species.speciesId, fastMoveId: combatant.fastMoveId,
                                        chargedMoveIds: combatant.chargedMoveIds, shadow: r.shadow)
                pool.append(.init(member: member, speciesName: r.species.speciesName, types: r.species.types.filter { $0 != "none" },
                                  shadow: r.shadow, familyId: r.species.family?.id, dex: r.species.dex, combatant: combatant,
                                  stats: stats, isMegaEvolution: r.species.isMegaEvolution,
                                  switchesScore: entry.switchesScore, closerScore: entry.closerScore))
            }
        }
        // --shield-weights <path>: a candidate shield net instead of the shipped one.
        let shieldPath = CommandLine.arguments.firstIndex(of: "--shield-weights").flatMap { i in
            i + 1 < CommandLine.arguments.count ? URL(fileURLWithPath: CommandLine.arguments[i + 1]) : nil
        } ?? resources.appending(path: "shield_policy.json")
        let nets = (shield: try? ShieldPolicyNet(contentsOf: shieldPath),
                    switch: try? SwitchPolicyNet(contentsOf: resources.appending(path: "switch_policy.json")),
                    farm: try? FarmPolicyNet(contentsOf: resources.appending(path: "farm_policy.json")))
        // --shield-net: shield calls from the learned shield policy instead of the rules (an experiment).
        advisor = BattleAdvisor(team: team, pokemon: gm.pokemon, rankings: rankings, moves: gm.moves, cpCap: cap,
                                pool: pool, nets: nets, shieldsByNet: CommandLine.arguments.contains("--shield-net"))
        // --throw-nets a.json,b.json: the learned throw player over the rules (the app loads them from its bundle);
        // without it the rules alone.
        if let i = CommandLine.arguments.firstIndex(of: "--throw-nets"), i + 1 < CommandLine.arguments.count {
            let nets = CommandLine.arguments[i + 1].split(separator: ",").compactMap {
                try? ThrowPolicyNet(contentsOf: URL(fileURLWithPath: String($0)))
            }
            advisor?.learnedThrow = nets.isEmpty ? nil : LearnedThrow(nets: nets)
            print("Throw nets: \(nets.count)")
        }
        print("Shield advisor team: " + team.map { "\($0.speciesName) (\($0.battler.chargedMoves.map(\.name).joined(separator: ", ")))" }.joined(separator: "; "))
    }
}
// --gallery <path>: the sprite prints to vote with (`FormPrintGallery`); default the app's seed. --no-gallery: none.
let galleryPath = CommandLine.arguments.firstIndex(of: "--gallery").flatMap { CommandLine.arguments.indices.contains($0 + 1) ? CommandLine.arguments[$0 + 1] : nil }
    ?? gamemaster.deletingLastPathComponent().appending(path: "form_prints.json").path
let formGallery: FormPrintGallery? = CommandLine.arguments.contains("--no-gallery") ? nil
    : FormPrintGallery(seed: [(try? Data(contentsOf: URL(fileURLWithPath: galleryPath))).flatMap { try? JSONDecoder().decode(FormPrintGallery.File.self, from: $0) }].compactMap { $0 })
if rescore {
    do { print(try await BattleReplay.rescore(folder, chargedMoveCosts: costs, chargedMovePowers: powers, catalog: catalog, advisor: advisor, formGallery: formGallery, rereadButtons: rereadButtons,
                                        rereadHP: rereadHP, videoTaps: videoTaps, noTaps: noTaps,
                                        decisionTrace: decisionTrace)) } catch { print("error: \(error)"); exit(1) }
    exit(0)
}
do {
    let summary = try BattleReplay.run(folder, chargedMoveCosts: costs, chargedMovePowers: powers, catalog: catalog, formGallery: formGallery) { _ in }
    print(summary.text)
} catch { print("error: \(error)") }
