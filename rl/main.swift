//
//  main.swift — shield-policy data generator + evaluator (RL milestone 1).
//
//  Sweeps a ranked Great League pool pairwise, solves each matchup's optimal
//  shield play with ShieldSearch (the oracle/teacher), then replays the battle
//  under the oracle policy while logging a ShieldObservation feature vector and
//  the oracle's decision at every shield opportunity. Output is JSONL for the
//  Python behavioral-cloning trainer (rl/train_shield.py).
//
//  Compiled like Core/bench/: the real engine sources with -O (see rl/build.sh).
//
//  Usage:
//    ./generate <data-dir> [poolSize] [outDir]           generate training data
//    ./generate <data-dir> [poolSize] [outDir] --eval    play the trained net
//        (outDir/shield_policy.json) against the built-in heuristic on the
//        held-out validation matchups and report battle outcomes.
//    ./generate <data-dir> [poolSize] [outDir] --shield3-gen N [--min-gap 10]
//        shield labels from playing the rest of each 3v3 out shielded and not
//    ./generate <data-dir> [poolSize] [outDir] --shield3-eval N [--candidate p]
//        a candidate shield net vs the current one in 3v3s on held-out teams
//

import BattleCore
import Foundation

// MARK: - Parallelism

/// Worker threads for the parallel loops: all cores but two, so the machine stays usable while a run goes
/// (RL_WORKERS=n overrides).
let workerCount = ProcessInfo.processInfo.environment["RL_WORKERS"].flatMap(Int.init)
    ?? max(1, ProcessInfo.processInfo.activeProcessorCount - 2)

/// `DispatchQueue.concurrentPerform`, but on at most `workerCount` threads: each worker takes the next
/// iteration until none are left.
func parallelPerform(iterations: Int, execute work: (Int) -> Void) {
    let lock = NSLock()
    nonisolated(unsafe) var next = 0
    DispatchQueue.concurrentPerform(iterations: min(workerCount, max(iterations, 1))) { _ in
        while true {
            let i: Int = lock.withLock { defer { next += 1 }; return next }
            guard i < iterations else { return }
            work(i)
        }
    }
}

// MARK: - Data loading (mirrors Core/bench/main.swift)

struct GameMasterFile: Decodable {
    let pokemon: [Pokemon]
    let moves: [Move]
}

struct RankEntry: Decodable {
    let speciesId: String
    let moveset: [String]
}

let dataDir = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "data"
let poolSize = CommandLine.arguments.count > 2 ? Int(CommandLine.arguments[2]) ?? 150 : 150
let outDir = CommandLine.arguments.count > 3 ? CommandLine.arguments[3] : "data"

let gmData = try Data(contentsOf: URL(fileURLWithPath: "\(dataDir)/gamemaster.json"))
let rankData = try Data(contentsOf: URL(fileURLWithPath: "\(dataDir)/rankings-1500.json"))
let gm = try JSONDecoder().decode(GameMasterFile.self, from: gmData)
let rankings = try JSONDecoder().decode([RankEntry].self, from: rankData)

let movesById = Dictionary(uniqueKeysWithValues: gm.moves.map { ($0.moveId, $0) })
let speciesById = Dictionary(uniqueKeysWithValues: gm.pokemon.map { ($0.speciesId, $0) })

struct PoolEntry {
    let id: String
    let combatant: MatchupSimulator.Combatant
    let stats: BattlePokemon.Stats
}

var pool: [PoolEntry] = []
for entry in rankings {
    guard pool.count < poolSize else { break }
    guard let species = speciesById[entry.speciesId],
          entry.moveset.count >= 2 else { continue }
    let combatant = MatchupSimulator.Combatant(
        species: species,
        shadow: species.isShadow,
        fastMoveId: entry.moveset[0],
        chargedMoveIds: Array(entry.moveset.dropFirst()))
    guard let stats = MatchupSimulator.optimalStats(for: combatant, cpCap: 1500),
          movesById[combatant.fastMoveId] != nil,
          combatant.chargedMoveIds.allSatisfy({ movesById[$0] != nil })
    else { continue }
    pool.append(PoolEntry(id: entry.speciesId, combatant: combatant, stats: stats))
}
print("Pool: \(pool.count) Great League mons (ranked order, real movesets)")

// MARK: - Validation split (must match train_shield.py: crc32(key) % 10 == 0)

func crc32(_ s: String) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for b in Array(s.utf8) {
        crc ^= UInt32(b)
        for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
    }
    return ~crc
}

// MARK: - Eval mode: learned net vs the built-in heuristic on val matchups

if CommandLine.arguments.contains("--eval") {
    let net = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))

    var valPairs: [(Int, Int)] = []
    for i in 0..<pool.count {
        for j in (i + 1)..<pool.count where crc32("\(pool[i].id)|\(pool[j].id)") % 10 == 0 {
            valPairs.append((i, j))
        }
    }
    let evalConfigs: [(a: Int, b: Int)] = [(2, 2), (1, 1), (2, 1), (1, 2), (1, 0), (0, 1)]
    print("Eval: \(valPairs.count) held-out matchups × \(evalConfigs.count) shield configs")

    /// One battle; `netSides` says which sides the learned policy controls
    /// (the rest use the engine's built-in wouldShield heuristic).
    func play(_ i: Int, _ j: Int, _ config: (a: Int, b: Int), netSides: Set<Int>) -> (a: Int, b: Int)? {
        guard let pa = MatchupSimulator.makeBattlePokemon(
                  pool[i].combatant, stats: pool[i].stats, movesById: movesById, shields: config.a),
              let pb = MatchupSimulator.makeBattlePokemon(
                  pool[j].combatant, stats: pool[j].stats, movesById: movesById, shields: config.b)
        else { return nil }
        let battle = Battle(pa, pb)
        if !netSides.isEmpty {
            battle.shieldPolicy = { [unowned battle] d, o, move in
                guard netSides.contains(d) else { return nil }
                return net.decide(ShieldObservation.capture(
                    battle: battle, defenderIndex: d, opportunity: o, move: move))
            }
        }
        battle.simulate()
        return (battle.battleRating(forIndex: 0), battle.battleRating(forIndex: 1))
    }

    // Paired comparison per battle: same matchup + config, only the shield
    // brain differs. A "win" is rating > 500.
    var games = 0
    var winsBase = 0, winsNet = 0, winsMirror = 0
    var ratingBase = 0.0, ratingNet = 0.0, ratingMirror = 0.0
    var flipsUp = 0, flipsDown = 0

    for (i, j) in valPairs {
        for config in evalConfigs {
            // The net plays each side in turn so per-side biases cancel.
            for netSide in 0...1 {
                guard let base = play(i, j, config, netSides: []),
                      let swapped = play(i, j, config, netSides: [netSide]),
                      let mirror = play(i, j, config, netSides: [0, 1])
                else { continue }
                let baseR = netSide == 0 ? base.a : base.b
                let netR = netSide == 0 ? swapped.a : swapped.b
                let mirrorR = netSide == 0 ? mirror.a : mirror.b
                games += 1
                ratingBase += Double(baseR); ratingNet += Double(netR); ratingMirror += Double(mirrorR)
                if baseR > 500 { winsBase += 1 }
                if netR > 500 { winsNet += 1 }
                if mirrorR > 500 { winsMirror += 1 }
                if baseR <= 500 && netR > 500 { flipsUp += 1 }
                if baseR > 500 && netR <= 500 { flipsDown += 1 }
            }
        }
    }

    let n = Double(max(games, 1))
    print(String(format: "\n%d paired games (net side alternated)", games))
    print(String(format: "heuristic vs heuristic:  win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsBase) / n, ratingBase / n))
    print(String(format: "net       vs heuristic:  win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsNet) / n, ratingNet / n))
    print(String(format: "net       vs net:        win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsMirror) / n, ratingMirror / n))
    print(String(format: "outcome flips: +%d won that heuristic lost, -%d lost that heuristic won",
                 flipsUp, flipsDown))
    exit(0)
}

// MARK: - Work list: every pair × shield configs

// Mixed shield counts matter: the policy must learn 1-shield discipline and
// last-shield stinginess, not just the symmetric 2-2 game.
let shieldConfigs: [(a: Int, b: Int)] = [(2, 2), (1, 1), (2, 1), (1, 2), (1, 0), (0, 1)]

var pairs: [(Int, Int)] = []
for i in 0..<pool.count { for j in (i + 1)..<pool.count { pairs.append((i, j)) } }
print("\(pairs.count) pairs × \(shieldConfigs.count) shield configs = \(pairs.count * shieldConfigs.count) oracle battles")

// MARK: - Sample records

/// One shield decision: matchup key (for leakage-free splitting), side, config,
/// features, oracle label.
struct Sample: Encodable {
    let m: String       // matchup key: "speciesA|speciesB" (config-independent)
    let sa: Int         // shields A at battle start
    let sb: Int         // shields B
    let side: Int       // which side made this decision (0 = A)
    let o: Int          // opportunity index for that side
    let x: [Double]     // ShieldObservation features
    let y: Int          // oracle decision: 1 = shield
}

func writeJSONL(_ samples: [Sample], to path: String) throws {
    let encoder = JSONEncoder()
    var lines: [String] = []
    lines.reserveCapacity(samples.count)
    for s in samples {
        lines.append(String(data: try encoder.encode(s), encoding: .utf8)!)
    }
    try (lines.joined(separator: "\n") + "\n")
        .write(to: URL(fileURLWithPath: path), atomically: true, encoding: .utf8)
}

func printBalance(_ samples: [Sample]) {
    let positives = samples.filter { $0.y == 1 }.count
    print(String(format: "Class balance: %.1f%% shield / %.1f%% no-shield",
                 100 * Double(positives) / Double(max(samples.count, 1)),
                 100 * Double(samples.count - positives) / Double(max(samples.count, 1))))
}

// MARK: - DAgger mode: relabel the net's own visited states with the oracle

if CommandLine.arguments.contains("--dagger") {
    let net = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))

    // Training matchups only — the val split must stay untouched by aggregation.
    let trainPairs = pairs.filter { crc32("\(pool[$0.0].id)|\(pool[$0.1].id)") % 10 != 0 }
    print("DAgger: \(trainPairs.count) train matchups × \(shieldConfigs.count) configs, net plays both sides")

    /// The oracle's decision for THIS mid-battle state: re-solve the shield game
    /// from both mons' current carried state (attacker's energy restored to
    /// pre-throw), and read whether optimal play shields the next charged move.
    func oracleLabel(_ battle: Battle, _ d: Int, _ move: BattleMove) -> Int {
        let defender = battle.pokemon[d]
        let attacker = battle.pokemon[d == 0 ? 1 : 0]
        var dc = defender
        dc.startHp = max(defender.hp, 1)
        dc.startEnergy = defender.energy
        dc.startStatBuffs = defender.statBuffs
        dc.startingShields = defender.shields          // pre-decision: includes this one
        dc.startDisguiseConsumed = dc.hasDisguise && !defender.disguiseActive
        var ac = attacker
        ac.startHp = max(attacker.hp, 1)
        ac.startEnergy = min(attacker.energy + move.energy, 100)   // pre-throw
        ac.startStatBuffs = attacker.statBuffs
        ac.startingShields = attacker.shields
        ac.startDisguiseConsumed = ac.hasDisguise && !attacker.disguiseActive
        let sol = ShieldSearch.optimalSolution(dc, ac) // defender is side A here
        return sol.policyA.contains(0) ? 1 : 0
    }

    let dCores = ProcessInfo.processInfo.activeProcessorCount
    let dChunks = dCores * 4
    nonisolated(unsafe) var daggerChunks = [[Sample]](repeating: [], count: dChunks)

    let dStart = ContinuousClock.now
    parallelPerform(iterations: dChunks) { c in
        var local: [Sample] = []
        var k = c
        while k < trainPairs.count {
            let (i, j) = trainPairs[k]
            let a = pool[i], b = pool[j]
            for config in shieldConfigs {
                guard let pa = MatchupSimulator.makeBattlePokemon(
                          a.combatant, stats: a.stats, movesById: movesById, shields: config.a),
                      let pb = MatchupSimulator.makeBattlePokemon(
                          b.combatant, stats: b.stats, movesById: movesById, shields: config.b)
                else { continue }
                let battle = Battle(pa, pb)
                // On-policy: the current net decides both sides' shields...
                battle.shieldPolicy = { [unowned battle] d, o, move in
                    net.decide(ShieldObservation.capture(
                        battle: battle, defenderIndex: d, opportunity: o, move: move))
                }
                // ...while the oracle relabels every state the net reaches.
                let key = "\(a.id)|\(b.id)"
                battle.shieldDecisionObserver = { [unowned battle] d, o, move, _ in
                    let x = ShieldObservation.capture(battle: battle, defenderIndex: d, opportunity: o, move: move)
                    local.append(Sample(m: key, sa: config.a, sb: config.b,
                                        side: d, o: o, x: x, y: oracleLabel(battle, d, move)))
                }
                battle.simulate()
            }
            k += dChunks
        }
        daggerChunks[c] = local
    }

    let daggerSamples = daggerChunks.flatMap { $0 }
    let dElapsed = ContinuousClock.now - dStart
    print(String(format: "DAgger: %d relabeled samples in %.1fs", daggerSamples.count,
                 Double(dElapsed.components.seconds) + Double(dElapsed.components.attoseconds) / 1e18))
    printBalance(daggerSamples)
    try writeJSONL(daggerSamples, to: "\(outDir)/shield_dagger.jsonl")
    print("Wrote \(outDir)/shield_dagger.jsonl")
    exit(0)
}

// MARK: - Switch policy (RL milestone 2): shared team construction

/// Deterministic RNG so team sets are reproducible across gen/eval runs.
struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func next(below n: Int) -> Int { Int(next() % UInt64(n)) }
}

/// Random valid trios (no shared species/family, shadow variants collapse).
func buildTrios(count: Int, seed: UInt64, excluding: Set<String> = []) -> [[Int]] {
    func family(_ id: String) -> String {
        id.hasSuffix("_shadow") ? String(id.dropLast("_shadow".count)) : id
    }
    let available = min(pool.count, flagValue("--trio-top", default: pool.count))
    guard available > 0, Set(pool.prefix(available).map { family($0.id) }).count >= 3 else {
        print("error: team generation requires at least three distinct species"); exit(1)
    }
    var rng = SplitMix64(state: seed)
    var trios: [[Int]] = []
    var seen = Set<[Int]>()
    var attempts = 0
    while trios.count < count && attempts < count * 50 {
        attempts += 1
        var members: [Int] = []
        var families = Set<String>()
        while members.count < 3 {
            let i = rng.next(below: available)
            let f = family(pool[i].id)
            if families.insert(f).inserted { members.append(i) }
        }
        members.sort()   // better-ranked mon leads, matching the finder
        let key = rosterKey(members.map { pool[$0].id })
        if !excluding.contains(key), seen.insert(members).inserted { trios.append(members) }
    }
    return trios
}

func makeTrio(_ members: [Int]) -> [BattlePokemon]? {
    ThreeVThreeBattle.makeTeam(members.map { pool[$0].combatant },
                               stats: members.map { pool[$0].stats },
                               movesById: movesById)
}

func trioKey(_ members: [Int]) -> String { members.map { pool[$0].id }.joined(separator: "+") }

/// Conservatively hold out a species roster across lead order and shadow ID conventions.
func rosterKey(_ ids: [String]) -> String {
    ids.map { $0.hasSuffix("_shadow") ? String($0.dropLast(7)) : $0 }.sorted().joined(separator: "|")
}

/// One switch decision labeled by rollout search.
struct SwitchSample: Encodable {
    let g: String       // game key "teamA vs teamB" (for leakage-free splitting)
    let side: Int
    let x: [Double]     // SwitchObservation features
    let legal: [Int]    // canonical actions that were available
    let v: [Int]        // rollout value (deciding side's final rating) per legal action
    let y: Int          // best action (argmax v; ties prefer the lower action = stay)
}

/// Plays one 3v3 with a scripted switch hook: calls < `forceAt` defer to the
/// base policy (deterministic, so they replay identically), the call at
/// `forceAt` takes `forced`, everything after is the base policy again. Pass
/// `forceAt = -1` for a pure base-policy game. `observe` fires per hook call
/// (pass 1 uses it to record decision points). `base` nil = the built-in
/// heuristics (round 1); a net's `decide` = expert iteration round 2+.
func playSwitchGame(
    _ tA: [Int], _ tB: [Int],
    forceAt: Int = -1, forced: Int = 0,
    base: ((SwitchContext) -> SwitchDecision)? = nil,
    observe: ((Int, SwitchContext) -> Void)? = nil
) -> TeamBattleResult? {
    guard let a = makeTrio(tA), let b = makeTrio(tB) else { return nil }
    var battle = ThreeVThreeBattle(teamA: a, teamB: b, voluntarySwitching: true)
    var call = 0
    battle.switchDecisionHook = { ctx in
        defer { call += 1 }
        observe?(call, ctx)
        if call == forceAt { return SwitchObservation.decision(for: forced, ctx) }
        return base?(ctx) ?? .heuristic
    }
    return battle.run()
}

// MARK: - --switch-gen: rollout-teacher labels for switch decisions

/// The integer value following a flag (e.g. `--switch-gen 40`), else a default.
func flagValue(_ flag: String, default def: Int) -> Int {
    guard let i = CommandLine.arguments.firstIndex(of: flag),
          i + 1 < CommandLine.arguments.count,
          let v = Int(CommandLine.arguments[i + 1]) else { return def }
    return v
}

/// The string value following a flag (e.g. `--weights path.json`), else nil.
func stringFlag(_ flag: String) -> String? {
    guard let i = CommandLine.arguments.firstIndex(of: flag),
          i + 1 < CommandLine.arguments.count else { return nil }
    return CommandLine.arguments[i + 1]
}

/// Switch-net weights path (PPO passes candidates without touching the shipped file).
let switchWeightsPath = stringFlag("--weights") ?? "\(outDir)/switch_policy.json"

if CommandLine.arguments.contains("--switch-gen") {
    let teamCount = flagValue("--switch-gen", default: 120)
    let seed = UInt64(flagValue("--seed", default: 0xBEEF))
    let trios = buildTrios(count: teamCount, seed: seed)
    // Expert iteration: --base-net makes the current switch net the base policy
    // in pass 1 AND the branch continuations, so the search improves on the
    // net's own play instead of the heuristics'.
    let baseNet: SwitchPolicyNet? = CommandLine.arguments.contains("--base-net")
        ? try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
        : nil
    let base: ((SwitchContext) -> SwitchDecision)? = baseNet.map { net in { net.decide($0) } }
    let outName = baseNet == nil ? "switch_dataset.jsonl" : "switch_dataset_iter_seed\(seed).jsonl"
    var games: [(Int, Int)] = []
    for i in 0..<trios.count { for j in (i + 1)..<trios.count { games.append((i, j)) } }
    print("Switch-gen: \(trios.count) teams (seed \(seed)), \(games.count) games, "
          + "base policy: \(baseNet == nil ? "heuristics" : "current net")")

    let cores = ProcessInfo.processInfo.activeProcessorCount
    let chunks = cores * 4
    nonisolated(unsafe) var chunkOut = [[SwitchSample]](repeating: [], count: chunks)

    let t0 = ContinuousClock.now
    parallelPerform(iterations: chunks) { c in
        var local: [SwitchSample] = []
        var k = c
        while k < games.count {
            let (ti, tj) = games[k]
            let key = "\(trioKey(trios[ti])) vs \(trioKey(trios[tj]))"

            // Pass 1: record every decision point the base-policy game reaches.
            struct Point { let call: Int; let side: Int; let x: [Double]; let legal: [Int] }
            var points: [Point] = []
            guard playSwitchGame(trios[ti], trios[tj], base: base, observe: { call, ctx in
                let legal = SwitchObservation.legalActions(ctx)
                guard legal.count >= 2 else { return }
                points.append(Point(call: call, side: ctx.side,
                                    x: SwitchObservation.capture(ctx), legal: legal))
            }) != nil else { k += chunks; continue }

            // Branch rollouts: replay the game once per legal action per point.
            for p in points {
                var values: [Int] = []
                values.reserveCapacity(p.legal.count)
                for action in p.legal {
                    guard let r = playSwitchGame(trios[ti], trios[tj],
                                                 forceAt: p.call, forced: action,
                                                 base: base) else { break }
                    values.append(p.side == 0 ? r.ratingA : 1000 - r.ratingA)
                }
                guard values.count == p.legal.count else { continue }
                var best = 0
                for i in values.indices where values[i] > values[best] { best = i }
                local.append(SwitchSample(g: key, side: p.side, x: p.x,
                                          legal: p.legal, v: values, y: p.legal[best]))
            }
            k += chunks
        }
        chunkOut[c] = local
    }

    let samples = chunkOut.flatMap { $0 }
    let dt = ContinuousClock.now - t0
    print(String(format: "Switch-gen: %d labeled decisions in %.1fs",
                 samples.count,
                 Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18))
    var actionCounts = [0, 0, 0]
    for s in samples { actionCounts[s.y] += 1 }
    print("Label distribution: stay \(actionCounts[0]), backup1 \(actionCounts[1]), backup2 \(actionCounts[2])")

    let enc = JSONEncoder()
    var lines: [String] = []
    lines.reserveCapacity(samples.count)
    for s in samples { lines.append(String(data: try enc.encode(s), encoding: .utf8)!) }
    try (lines.joined(separator: "\n") + "\n")
        .write(to: URL(fileURLWithPath: "\(outDir)/\(outName)"), atomically: true, encoding: .utf8)

    struct SwitchMeta: Encodable { let featureNames: [String]; let sampleCount: Int; let teams: Int }
    let me = JSONEncoder(); me.outputFormatting = [.prettyPrinted, .sortedKeys]
    try me.encode(SwitchMeta(featureNames: SwitchObservation.featureNames,
                             sampleCount: samples.count, teams: trios.count))
        .write(to: URL(fileURLWithPath: "\(outDir)/switch_meta.json"))
    print("Wrote \(outDir)/\(outName) and switch_meta.json")
    exit(0)
}

// MARK: - --shield3-gen: shield labels from playing the rest of the 3v3 out both ways

/// One 3v3 with the given shield nets per side (nil: the engine's heuristic), seeing every shield decision
/// (call index across the game, side, features) and forcing call `forceAt` to `forced`.
func playShieldGame(
    _ tA: [Int], _ tB: [Int], nets: (ShieldPolicyNet?, ShieldPolicyNet?),
    forceAt: Int = -1, forced: Bool = false,
    observe: ((Int, Int, [Double]) -> Void)? = nil
) -> TeamBattleResult? {
    // `observe` gets the 1v1 features with the 3v3 context appended (what a context net is trained on).
    guard let a = makeTrio(tA), let b = makeTrio(tB) else { return nil }
    var battle = ThreeVThreeBattle(teamA: a, teamB: b, optimalShields: false, voluntarySwitching: true,
                                   learnedShieldNet: nets.0 ?? nets.1)
    final class Counter { var n = 0 }
    let counter = Counter()
    battle.shieldDecisionHook = { side, x, context in
        defer { counter.n += 1 }
        observe?(counter.n, side, x + context)
        if counter.n == forceAt { return forced }
        let net = side == 0 ? nets.0 : nets.1
        return net.map { $0.decide(x, context: context) }
    }
    return battle.run()
}

let shieldWeightsPath = stringFlag("--shield-weights") ?? "\(outDir)/shield_policy.json"

if CommandLine.arguments.contains("--shield3-gen") {
    // Base policy: the current shield net on both sides (and the engine's switching). Each shield decision
    // the game reaches is replayed shielded and not; the label is the better final rating for that side.
    // Near-ties (under `--min-gap` rating points apart) are dropped: either choice is fine there, and they
    // only add noise.
    let teamCount = flagValue("--shield3-gen", default: 80)
    let seed = UInt64(flagValue("--seed", default: 0x5E1D))
    let minGap = flagValue("--min-gap", default: 10)
    let trios = buildTrios(count: teamCount, seed: seed)
    let baseNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: shieldWeightsPath))
    var games: [(Int, Int)] = []
    for i in 0..<trios.count { for j in (i + 1)..<trios.count { games.append((i, j)) } }
    print("Shield3-gen: \(trios.count) teams (seed \(seed)), \(games.count) games, base: \(shieldWeightsPath)")

    let cores = ProcessInfo.processInfo.activeProcessorCount
    let chunks = cores * 4
    nonisolated(unsafe) var chunkOut = [[Sample]](repeating: [], count: chunks)
    nonisolated(unsafe) var chunkSeen = [Int](repeating: 0, count: chunks)
    let t0 = ContinuousClock.now
    parallelPerform(iterations: chunks) { c in
        var local: [Sample] = [], seen = 0
        var k = c
        while k < games.count {
            let (ti, tj) = games[k]
            let key = "\(trioKey(trios[ti])) vs \(trioKey(trios[tj]))"
            struct Point { let call: Int; let side: Int; let x: [Double] }
            var points: [Point] = []
            guard playShieldGame(trios[ti], trios[tj], nets: (baseNet, baseNet), observe: { call, side, x in
                points.append(Point(call: call, side: side, x: x))
            }) != nil else { k += chunks; continue }
            for p in points {
                seen += 1
                guard let yes = playShieldGame(trios[ti], trios[tj], nets: (baseNet, baseNet), forceAt: p.call, forced: true),
                      let no = playShieldGame(trios[ti], trios[tj], nets: (baseNet, baseNet), forceAt: p.call, forced: false)
                else { continue }
                let vYes = p.side == 0 ? yes.ratingA : 1000 - yes.ratingA
                let vNo = p.side == 0 ? no.ratingA : 1000 - no.ratingA
                guard abs(vYes - vNo) >= minGap else { continue }
                local.append(Sample(m: key, sa: 2, sb: 2, side: p.side, o: p.call, x: p.x, y: vYes > vNo ? 1 : 0))
            }
            k += chunks
        }
        chunkOut[c] = local
        chunkSeen[c] = seen
    }
    let samples = chunkOut.flatMap { $0 }
    let dt = ContinuousClock.now - t0
    print(String(format: "Shield3-gen: %d decisions seen, %d labeled (gap ≥ %d) in %.1fs",
                 chunkSeen.reduce(0, +), samples.count, minGap,
                 Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18))
    printBalance(samples)
    try writeJSONL(samples, to: "\(outDir)/shield3_dataset.jsonl")
    struct Shield3Meta: Encodable { let featureNames: [String]; let sampleCount: Int }
    let me = JSONEncoder(); me.outputFormatting = [.prettyPrinted, .sortedKeys]
    try me.encode(Shield3Meta(featureNames: ShieldObservation.featureNames + ShieldObservation.contextNames, sampleCount: samples.count))
        .write(to: URL(fileURLWithPath: "\(outDir)/shield3_meta.json"))
    print("Wrote \(outDir)/shield3_dataset.jsonl and shield3_meta.json (1v1 features + 3v3 context)")
    exit(0)
}

// MARK: - --shield3-eval: a shield net vs another in full 3v3s, held-out teams

if CommandLine.arguments.contains("--shield3-eval") {
    // --candidate (default data/shield3_policy.json) vs --shield-weights (default data/shield_policy.json):
    // every pair of held-out teams played twice, each net on each side; the candidate's mean rating and wins.
    let teamCount = flagValue("--shield3-eval", default: 60)
    let seed = UInt64(flagValue("--seed", default: 0xE7A1))
    let trios = buildTrios(count: teamCount, seed: seed)
    let candidate = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: stringFlag("--candidate") ?? "\(outDir)/shield3_policy.json"))
    let incumbent = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: shieldWeightsPath))
    var games: [(Int, Int)] = []
    for i in 0..<trios.count { for j in (i + 1)..<trios.count { games.append((i, j)) } }
    let cores = ProcessInfo.processInfo.activeProcessorCount
    nonisolated(unsafe) var results = [(rating: Int, win: Double)?](repeating: nil, count: games.count * 2)
    parallelPerform(iterations: cores * 4) { c in
        var k = c
        while k < games.count * 2 {
            let (ti, tj) = games[k / 2]
            let candidateFirst = k % 2 == 0
            if let r = playShieldGame(trios[ti], trios[tj], nets: candidateFirst ? (candidate, incumbent) : (incumbent, candidate)) {
                let rating = candidateFirst ? r.ratingA : 1000 - r.ratingA
                let win: Double = switch r.winner { case .tie: 0.5; case .teamA: candidateFirst ? 1 : 0; case .teamB: candidateFirst ? 0 : 1 }
                results[k] = (rating, win)
            }
            k += cores * 4
        }
    }
    let done = results.compactMap { $0 }
    let wins = done.map(\.win).reduce(0, +), mean = Double(done.map(\.rating).reduce(0, +)) / Double(max(done.count, 1))
    print(String(format: "Shield3-eval: %d games, candidate wins %.1f%%, mean rating %.1f (500 = even)",
                 done.count, 100 * wins / Double(max(done.count, 1)), mean))
    exit(0)
}

// MARK: - Farm policy: farm-vs-switch rollout labels

/// One farm decision labeled by rollout search.
struct FarmSample: Encodable {
    let g: String       // game key "teamA vs teamB" (for leakage-free splitting)
    let side: Int
    let x: [Double]     // FarmObservation features
    let v: [Int]        // rollout value (deciding side's final rating): [switch now, farm]
    let y: Int          // best action (0 = switch now, 1 = farm; ties prefer 0)
}

/// Plays one 3v3 with farming on and a scripted farm hook: calls < `forceAt`
/// follow the base policy (the always-farm gate when nil — deterministic, so
/// they replay identically), the call at `forceAt` takes `forced`, everything
/// after is the base policy again. `forceAt = -1` is a pure base-policy game.
func playFarmGame(
    _ tA: [Int], _ tB: [Int],
    forceAt: Int = -1, forced: Bool = true,
    base: FarmPolicyNet? = nil,
    observe: ((Int, SwitchContext, Int) -> Void)? = nil
) -> TeamBattleResult? {
    guard let a = makeTrio(tA), let b = makeTrio(tB) else { return nil }
    var battle = ThreeVThreeBattle(teamA: a, teamB: b, voluntarySwitching: true)
    battle.farming = true
    var call = 0
    battle.farmDecisionHook = { ctx, window in
        defer { call += 1 }
        observe?(call, ctx, window)
        if call == forceAt { return forced }
        return base?.shouldFarm(ctx, window: window) ?? true
    }
    return battle.run()
}

// MARK: - --farm-gen: rollout-teacher labels for farm-vs-switch decisions

if CommandLine.arguments.contains("--farm-gen") {
    let teamCount = flagValue("--farm-gen", default: 120)
    let seed = UInt64(flagValue("--seed", default: 0xFA12))
    let trios = buildTrios(count: teamCount, seed: seed)
    var games: [(Int, Int)] = []
    for i in 0..<trios.count { for j in (i + 1)..<trios.count { games.append((i, j)) } }
    print("Farm-gen: \(trios.count) teams (seed \(seed)), \(games.count) games")

    let cores = ProcessInfo.processInfo.activeProcessorCount
    let chunks = cores * 4
    nonisolated(unsafe) var chunkOut = [[FarmSample]](repeating: [], count: chunks)

    let t0 = ContinuousClock.now
    parallelPerform(iterations: chunks) { c in
        var local: [FarmSample] = []
        var k = c
        while k < games.count {
            let (ti, tj) = games[k]
            let key = "\(trioKey(trios[ti])) vs \(trioKey(trios[tj]))"

            // Pass 1: record every farm decision point the base game reaches.
            struct Point { let call: Int; let side: Int; let x: [Double] }
            var points: [Point] = []
            guard playFarmGame(trios[ti], trios[tj], observe: { call, ctx, window in
                points.append(Point(call: call, side: ctx.side,
                                    x: FarmObservation.capture(ctx, window: window)))
            }) != nil else { k += chunks; continue }

            // Branch rollouts: replay once per option (switch now / farm) per point.
            for p in points {
                var values: [Int] = []
                for farm in [false, true] {
                    guard let r = playFarmGame(trios[ti], trios[tj],
                                               forceAt: p.call, forced: farm) else { break }
                    values.append(p.side == 0 ? r.ratingA : 1000 - r.ratingA)
                }
                guard values.count == 2 else { continue }
                local.append(FarmSample(g: key, side: p.side, x: p.x, v: values,
                                        y: values[1] > values[0] ? 1 : 0))
            }
            k += chunks
        }
        chunkOut[c] = local
    }

    let samples = chunkOut.flatMap { $0 }
    let dt = ContinuousClock.now - t0
    print(String(format: "Farm-gen: %d labeled decisions in %.1fs",
                 samples.count,
                 Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18))
    let farmBest = samples.filter { $0.y == 1 }.count
    print("Label distribution: switch now \(samples.count - farmBest), farm \(farmBest)")

    let enc = JSONEncoder()
    var lines: [String] = []
    lines.reserveCapacity(samples.count)
    for s in samples { lines.append(String(data: try enc.encode(s), encoding: .utf8)!) }
    try (lines.joined(separator: "\n") + "\n")
        .write(to: URL(fileURLWithPath: "\(outDir)/farm_dataset.jsonl"), atomically: true, encoding: .utf8)

    struct FarmMeta: Encodable { let featureNames: [String]; let sampleCount: Int; let teams: Int }
    let me = JSONEncoder(); me.outputFormatting = [.prettyPrinted, .sortedKeys]
    try me.encode(FarmMeta(featureNames: FarmObservation.featureNames,
                           sampleCount: samples.count, teams: trios.count))
        .write(to: URL(fileURLWithPath: "\(outDir)/farm_meta.json"))
    print("Wrote \(outDir)/farm_dataset.jsonl and farm_meta.json")
    exit(0)
}

// MARK: - --farm-eval: does farming help, and does the net beat the gate alone?

if CommandLine.arguments.contains("--farm-eval") {
    let netPath = stringFlag("--farm-weights") ?? "\(outDir)/farm_policy.json"
    let net = try? FarmPolicyNet(contentsOf: URL(fileURLWithPath: netPath))
    let teamCount = flagValue("--farm-eval", default: 120)
    // A different --seed builds teams never seen in training in any pairing.
    let seed = UInt64(flagValue("--seed", default: 0xFA77))
    let trios = buildTrios(count: teamCount, seed: seed)
    var games: [(Int, Int)] = []
    for i in 0..<trios.count {
        for j in (i + 1)..<trios.count {
            let key = "\(trioKey(trios[i])) vs \(trioKey(trios[j]))"
            if crc32(key) % 10 == 0 { games.append((i, j)) }   // held-out split
        }
    }
    print("Farm-eval: \(games.count) held-out games\(net == nil ? " (no farm net found — gate-only)" : "")")

    enum Mode { case off, gate, net }
    /// One game where only `farmSide` may farm (so the effect is attributable).
    func play(_ ti: Int, _ tj: Int, farmSide: Int, mode: Mode) -> Int? {
        guard let a = makeTrio(trios[ti]), let b = makeTrio(trios[tj]) else { return nil }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, voluntarySwitching: true)
        if mode != .off {
            battle.farming = true
            battle.farmDecisionHook = { ctx, window in
                guard ctx.side == farmSide else { return false }
                if mode == .net, let net { return net.shouldFarm(ctx, window: window) }
                return true
            }
        }
        let r = battle.run().ratingA
        return farmSide == 0 ? r : 1000 - r
    }

    var n = 0
    var wins = [0, 0, 0], rating = [0.0, 0.0, 0.0]
    for (ti, tj) in games {
        for farmSide in 0...1 {
            guard let off = play(ti, tj, farmSide: farmSide, mode: .off),
                  let gate = play(ti, tj, farmSide: farmSide, mode: .gate),
                  let learned = play(ti, tj, farmSide: farmSide, mode: .net) else { continue }
            n += 1
            for (i, r) in [off, gate, learned].enumerated() {
                rating[i] += Double(r)
                if r > 500 { wins[i] += 1 }
            }
        }
    }
    let d = Double(max(n, 1))
    print(String(format: "\n%d paired games (farming side alternated)", n))
    for (i, label) in ["never farm (switch now)", "always farm when safe", "learned farm policy"].enumerated() {
        print(String(format: "%-26@ win rate %5.1f%%   mean rating %6.1f",
                     label as NSString, 100 * Double(wins[i]) / d, rating[i] / d))
    }
    exit(0)
}

// MARK: - --switch-eval: learned switch policy vs heuristics, held-out teams

if CommandLine.arguments.contains("--switch-eval") {
    let net = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let teamCount = flagValue("--switch-eval", default: 120)
    // A different --seed builds teams never seen in training in any pairing.
    let seed = UInt64(flagValue("--seed", default: 0xBEEF))
    let trios = buildTrios(count: teamCount, seed: seed)
    var games: [(Int, Int)] = []
    for i in 0..<trios.count {
        for j in (i + 1)..<trios.count {
            let key = "\(trioKey(trios[i])) vs \(trioKey(trios[j]))"
            if crc32(key) % 10 == 0 { games.append((i, j)) }   // held-out split
        }
    }
    print("Switch-eval: \(games.count) held-out games")

    /// One game; `netSides` = which sides the learned policy controls.
    func play(_ ti: Int, _ tj: Int, netSides: Set<Int>) -> Int? {
        guard let a = makeTrio(trios[ti]), let b = makeTrio(trios[tj]) else { return nil }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, voluntarySwitching: true)
        if !netSides.isEmpty {
            battle.switchDecisionHook = { ctx in
                netSides.contains(ctx.side) ? net.decide(ctx) : .heuristic
            }
        }
        return battle.run().ratingA
    }

    var n = 0
    var winsBase = 0, winsNet = 0, winsMirror = 0
    var ratingBase = 0.0, ratingNet = 0.0, ratingMirror = 0.0
    var flipsUp = 0, flipsDown = 0
    for (ti, tj) in games {
        for netSide in 0...1 {
            guard let base = play(ti, tj, netSides: []),
                  let swapped = play(ti, tj, netSides: [netSide]),
                  let mirror = play(ti, tj, netSides: [0, 1]) else { continue }
            let baseR = netSide == 0 ? base : 1000 - base
            let netR = netSide == 0 ? swapped : 1000 - swapped
            let mirrorR = netSide == 0 ? mirror : 1000 - mirror
            n += 1
            ratingBase += Double(baseR); ratingNet += Double(netR); ratingMirror += Double(mirrorR)
            if baseR > 500 { winsBase += 1 }
            if netR > 500 { winsNet += 1 }
            if mirrorR > 500 { winsMirror += 1 }
            if baseR <= 500 && netR > 500 { flipsUp += 1 }
            if baseR > 500 && netR <= 500 { flipsDown += 1 }
        }
    }
    let d = Double(max(n, 1))
    print(String(format: "\n%d paired games (net side alternated)", n))
    print(String(format: "heuristics vs heuristics:  win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsBase) / d, ratingBase / d))
    print(String(format: "net switch vs heuristics:  win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsNet) / d, ratingNet / d))
    print(String(format: "net switch vs net switch:  win rate %5.1f%%   mean rating %6.1f  (side-bias check: expect ~50%%)",
                 100 * Double(winsMirror) / d, ratingMirror / d))
    print(String(format: "outcome flips: +%d / -%d", flipsUp, flipsDown))
    exit(0)
}

// MARK: - --full-eval: the whole learned stack vs the all-heuristic engine

if CommandLine.arguments.contains("--full-eval") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let teamCount = flagValue("--full-eval", default: 120)
    let seed = UInt64(flagValue("--seed", default: 424242))
    let trios = buildTrios(count: teamCount, seed: seed)
    var games: [(Int, Int)] = []
    for i in 0..<trios.count {
        for j in (i + 1)..<trios.count {
            let key = "\(trioKey(trios[i])) vs \(trioKey(trios[j]))"
            if crc32(key) % 10 == 0 { games.append((i, j)) }
        }
    }
    print("Full-stack eval: \(games.count) games (learned switches + shields vs heuristics)")

    // Matches the app's Team Finder fast path: greedy shields for the heuristic
    // side (optimalShields off), learned shields + switches for the AI side.
    func play(_ ti: Int, _ tj: Int, netSides: Set<Int>) -> Int? {
        guard let a = makeTrio(trios[ti]), let b = makeTrio(trios[tj]) else { return nil }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b,
                                       optimalShields: false, voluntarySwitching: true)
        if !netSides.isEmpty {
            battle.switchDecisionHook = { ctx in
                netSides.contains(ctx.side) ? switchNet.decide(ctx) : .heuristic
            }
            battle.learnedShieldNet = shieldNet
            battle.learnedShieldSides = netSides
        }
        return battle.run().ratingA
    }

    var n = 0
    var winsBase = 0, winsNet = 0, winsMirror = 0
    var ratingBase = 0.0, ratingNet = 0.0
    var flipsUp = 0, flipsDown = 0
    for (ti, tj) in games {
        for netSide in 0...1 {
            guard let base = play(ti, tj, netSides: []),
                  let swapped = play(ti, tj, netSides: [netSide]),
                  let mirror = play(ti, tj, netSides: [0, 1]) else { continue }
            let baseR = netSide == 0 ? base : 1000 - base
            let netR = netSide == 0 ? swapped : 1000 - swapped
            let mirrorR = netSide == 0 ? mirror : 1000 - mirror
            n += 1
            ratingBase += Double(baseR); ratingNet += Double(netR)
            if baseR > 500 { winsBase += 1 }
            if netR > 500 { winsNet += 1 }
            if mirrorR > 500 { winsMirror += 1 }
            if baseR <= 500 && netR > 500 { flipsUp += 1 }
            if baseR > 500 && netR <= 500 { flipsDown += 1 }
        }
    }
    let d = Double(max(n, 1))
    print(String(format: "\n%d paired games (net side alternated)", n))
    print(String(format: "heuristic engine vs itself:  win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsBase) / d, ratingBase / d))
    print(String(format: "FULL AI STACK vs heuristics: win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsNet) / d, ratingNet / d))
    print(String(format: "AI stack mirror:             win rate %5.1f%%  (side-bias check: expect ~50%%)",
                 100 * Double(winsMirror) / d))
    print(String(format: "outcome flips: +%d / -%d", flipsUp, flipsDown))
    exit(0)
}

// MARK: - Blind play: shared setup (--blind-league, --throw-gen)

typealias BlindPlayer = (Battle, Int, BlindView) -> TimelineAction?

/// Stable experiment identity, without app-side UUIDs or unrelated team settings.
struct TrainingTeamMember: Encodable {
    let speciesId: String
    let fastMoveId: String
    let chargedMoveIds: [String]
    let shadow: Bool
}

/// Teams for blind play (some members off-meta, fixed per team) and the meta guess of an opponent's unseen moves.
struct BlindSetup {
    let trios: [[Int]]
    let members: [[TrainingTeamMember]]
    let team: (Int) -> [BattlePokemon]?
    let guess: (BattlePokemon, [String]) -> [BattleMove]
}

func makeBlindSetup(teamCount: Int, seed: UInt64, offMeta: Int) -> BlindSetup {
    func readTeams(_ path: String) -> [[TeamMember]] {
        do {
            let teams = try JSONDecoder().decode([[TeamMember]].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
            guard teams.count >= 2, teams.allSatisfy({ $0.count == 3 }) else {
                print("error: --teams expects at least two teams of three members"); exit(1)
            }
            return teams
        } catch { print("error reading teams at \(path): \(error)"); exit(1) }
    }
    let excluded = Set(stringFlag("--exclude-teams").map(readTeams)?.map {
        rosterKey($0.map(\.speciesId))
    } ?? [])
    let trios: [[Int]]
    if let path = stringFlag("--teams") {
        trios = readTeams(path).map { members in
            let key = rosterKey(members.map(\.speciesId))
            guard !excluded.contains(key) else { print("error: supplied team overlaps excluded teams"); exit(1) }
            guard Set(members.map { $0.speciesId.replacingOccurrences(of: "_shadow", with: "") }).count == 3 else {
                print("error: supplied team contains duplicate species"); exit(1)
            }
            var indices: [Int] = []
            for member in members {
                guard member.ivs == nil, !member.isBestBuddy, member.megaLevel == nil else {
                    print("error: training teams currently require default PvP-optimal stats (no IV, buddy or mega overrides)"); exit(1)
                }
                // Rankings can include special moves absent from the species' ordinary move list
                // (for example Return on Noctowl). Accept the same moves used to construct the ranked pool.
                let rankedCharged = rankings.first { $0.speciesId == member.speciesId }.map { Array($0.moveset.dropFirst()) } ?? []
                guard let species = speciesById[member.speciesId],
                      species.fastMoves.contains(member.fastMoveId),
                      !member.chargedMoveIds.isEmpty, member.chargedMoveIds.count <= 2,
                      Set(member.chargedMoveIds).count == member.chargedMoveIds.count,
                      member.chargedMoveIds.allSatisfy({ movesById[$0] != nil && (species.chargedMoves.contains($0) || rankedCharged.contains($0)) }) else {
                    print("error: invalid species or moves in supplied team: \(member.speciesId)"); exit(1)
                }
                let c = MatchupSimulator.Combatant(species: species, shadow: member.shadow,
                                                  fastMoveId: member.fastMoveId, chargedMoveIds: member.chargedMoveIds)
                guard let stats = MatchupSimulator.optimalStats(for: c, cpCap: 1500) else {
                    print("error: cannot build supplied team member \(member.speciesId)"); exit(1)
                }
                indices.append(pool.count)
                pool.append(PoolEntry(id: member.speciesId, combatant: c, stats: stats))
            }
            return indices
        }
    } else {
        trios = buildTrios(count: teamCount, seed: seed, excluding: excluded)
        guard trios.count == teamCount else {
            print("error: could not generate requested number of distinct teams; increase the pool or reduce team count"); exit(1)
        }
    }
    guard trios.count >= 2 else { print("error: need at least two teams after exclusions"); exit(1) }
    // Off-meta movesets, fixed per team (both seats play the same teams): one charged move swapped for another
    // the species learns, so the meta guess is wrong about it until it's thrown.
    var offMetaMoves: [[Int: [String]]] = Array(repeating: [:], count: trios.count)
    var offRng = SplitMix64(state: seed ^ 0x0FF)
    for t in trios.indices {
        for (slot, member) in trios[t].enumerated() where Int(offRng.next(below: 100)) < offMeta {
            let c = pool[member].combatant
            let others = c.species.chargedMoves.filter { !c.chargedMoveIds.contains($0) && movesById[$0] != nil }
            guard !others.isEmpty else { continue }
            var ids = c.chargedMoveIds
            ids[offRng.next(below: ids.count)] = others[offRng.next(below: others.count)]
            offMetaMoves[t][slot] = ids
        }
    }
    let team: (Int) -> [BattlePokemon]? = { t in
        ThreeVThreeBattle.makeTeam(trios[t].enumerated().map { slot, m in
            var c = pool[m].combatant
            if let ids = offMetaMoves[t][slot] { c = MatchupSimulator.Combatant(species: c.species, shadow: c.shadow, fastMoveId: c.fastMoveId, chargedMoveIds: ids) }
            return c
        }, stats: trios[t].map { pool[$0].stats }, movesById: movesById)
    }
    let rankMoves = Dictionary(rankings.map { ($0.speciesId, Array($0.moveset.dropFirst())) }, uniquingKeysWith: { a, _ in a })
    // Believed charged moves: the thrown ones, then the meta's, two in all (cached; read from many threads).
    final class GuessCache: @unchecked Sendable {   // guarded by `lock`
        var moves: [String: [BattleMove]] = [:]
        let lock = NSLock()
    }
    let cache = GuessCache()
    let guess: (BattlePokemon, [String]) -> [BattleMove] = { truth, seen in
        let key = truth.speciesId + "|" + seen.joined(separator: ",")
        if let hit = cache.lock.withLock({ cache.moves[key] }) { return hit }
        var ids = seen
        for id in rankMoves[truth.speciesId] ?? truth.chargedMoves.map(\.moveId) where ids.count < 2 && !ids.contains(id) {
            ids.append(id)
        }
        var moves = truth.chargedMoves
        if let species = speciesById[truth.speciesId], let made = MatchupSimulator.makeBattlePokemon(
            MatchupSimulator.Combatant(species: species, shadow: species.isShadow,
                                       fastMoveId: truth.fastMove.moveId, chargedMoveIds: ids),
            stats: truth.stats, movesById: movesById, shields: 0) {
            moves = made.chargedMoves
        }
        cache.lock.withLock { cache.moves[key] = moves }
        return moves
    }
    let members = trios.enumerated().map { t, indices in
        indices.enumerated().map { slot, index in
            let c = pool[index].combatant
            return TrainingTeamMember(speciesId: pool[index].id, fastMoveId: c.fastMoveId,
                                      chargedMoveIds: offMetaMoves[t][slot] ?? c.chargedMoveIds, shadow: c.shadow)
        }
    }
    if let path = stringFlag("--team-manifest") {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(members).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        catch { print("error writing team manifest: \(error)"); exit(1) }
    }
    return BlindSetup(trios: trios, members: members, team: team, guess: guess)
}

func chargedAction(_ b: Battle, _ i: Int, _ index: Int?) -> TimelineAction? {
    guard let index else { return nil }
    return TimelineAction(type: .charged, actor: i, turn: b.turns, value: index, priority: b.pokemon[i].priority)
}

func rulesBlindPlayer(_ rules: ThrowRules.Rules = .all) -> BlindPlayer {
    { b, i, v in
        let me = b.pokemon[i]
        let call = ThrowRules.decide(b, me: me, them: v.opponent, opponentEnergyKnown: true, rules: rules)
        return chargedAction(b, i, call.move.flatMap { name in me.chargedMoves.firstIndex { $0.name == name } })
    }
}

/// The throw net's pick, or — with a `base` — the base's pick unless the net predicts another action beats it by
/// more than `margin` rating (conservative improvement: the net's values are "this, then the base plays on", so
/// small differences are mostly error, and acting on them every turn compounds).
/// Experiment-only schema selection. Shipped ThrowPolicyNet continues to require the original 39 features.
struct ExperimentThrowNet {
    let mlp: PolicyMLP
    let teamContext: Bool
    static let teamFeatureNames = ThrowObservation.featureNames + BlindTeamContext.featureNames

    init(contentsOf url: URL) throws {
        struct Header: Decodable { let featureNames: [String] }
        let names = try JSONDecoder().decode(Header.self, from: Data(contentsOf: url)).featureNames
        teamContext = names == Self.teamFeatureNames
        mlp = try PolicyMLP(contentsOf: url, expectedFeatures: teamContext ? Self.teamFeatureNames : ThrowObservation.featureNames)
    }

    func values(me: BattlePokemon, view: BlindView) -> [Double] {
        mlp.forward(ThrowObservation.capture(me: me, view: view) + (teamContext ? BlindTeamContext.capture(view) : []))
    }
}

func trainingThrowFeatures(me: BattlePokemon, view: BlindView) -> [Double] {
    ThrowObservation.capture(me: me, view: view) +
        (CommandLine.arguments.contains("--team-context") ? BlindTeamContext.capture(view) : [])
}

struct ObservableSwitchNet {
    let mlp: PolicyMLP

    init(contentsOf url: URL) throws {
        mlp = try PolicyMLP(contentsOf: url, expectedFeatures: ObservableSwitchObservation.featureNames)
    }

    func decide(_ context: SwitchContext) -> SwitchDecision {
        let values = mlp.forward(ObservableSwitchObservation.capture(context))
        let legal = SwitchObservation.legalActions(context)
        let best = legal.max { values[$0] < values[$1] } ?? 0
        return SwitchObservation.decision(for: best, context)
    }
}

func throwNetPlayer(_ net: ExperimentThrowNet, base: BlindPlayer? = nil, margin: Double = 0, keepLethal: Bool = false) -> BlindPlayer {
    { b, i, v in
        let me = b.pokemon[i]
        let legal = ThrowObservation.legal(me)
        guard legal.count > 1 else { return base?(b, i, v) }
        guard !net.teamContext || v.ownBench != nil else { return base?(b, i, v) }
        let q = net.values(me: me, view: v)
        let best = legal.max { q[$0.rawValue] < q[$1.rawValue] } ?? .hold
        guard let base else { return chargedAction(b, i, ThrowObservation.moveIndex(best, me)) }
        let baseChoice = base(b, i, v)
        let index = baseChoice?.type == .charged ? baseChoice?.value : nil
        let baseAction = legal.first { ThrowObservation.moveIndex($0, me) == index } ?? .hold
        // Values are in units of 100 rating (train_throw.py).
        guard (q[best.rawValue] - q[baseAction.rawValue]) * 100 > margin else { return baseChoice }
        // Experiment (`keepLethal`): never turn a throw that knocks out a shieldless opponent into a hold.
        if keepLethal, best == .hold, let index, v.opponent.shields == 0,
           DamageCalculator.damage(me, v.opponent, me.chargedMoves[index]) >= v.opponent.hp { return baseChoice }
        return chargedAction(b, i, ThrowObservation.moveIndex(best, me))
    }
}

/// Nets stacked over the rules, each conservative over the one below: "a.json,b.json" = b over (a over rules).
func throwChain(_ paths: String, margin: Double, keepLethal: Bool = false) throws -> BlindPlayer {
    var player = rulesBlindPlayer()
    for path in paths.split(separator: ",") {
        player = throwNetPlayer(try ExperimentThrowNet(contentsOf: URL(fileURLWithPath: String(path))), base: player,
                                margin: margin, keepLethal: keepLethal)
    }
    return player
}

/// The league's players by name. Throw nets: `--throw-weights` (default data/throw_policy.json) as "throw-net",
/// `--throw-candidate` as "throw-cand", when the files exist.
func blindPlayerRegistry() -> [(name: String, play: BlindPlayer?)] {
    var players: [(name: String, play: BlindPlayer?)] = [
        ("engine", nil),
        ("engine-blind", { b, i, v in ActionLogic.decideAction(b, b.pokemon[i], v.opponent) }),
        ("rules-blind", rulesBlindPlayer()),
        ("-cramorant", rulesBlindPlayer(ThrowRules.Rules.all.subtracting(.cramorant))),
        ("-farmDown", rulesBlindPlayer(ThrowRules.Rules.all.subtracting(.farmDown))),
        ("-koRace", rulesBlindPlayer(ThrowRules.Rules.all.subtracting(.koRace))),
        ("-finisher", rulesBlindPlayer(ThrowRules.Rules.all.subtracting(.finisher))),
        ("-notWorth", rulesBlindPlayer(ThrowRules.Rules.all.subtracting(.notWorthWaiting))),
        ("nuke", { b, i, _ in
            let me = b.pokemon[i]
            guard let best = me.chargedMoves.indices.max(by: { me.chargedMoves[$0].damage < me.chargedMoves[$1].damage }),
                  me.chargedMoves[best].energy <= me.energy else { return nil }
            return chargedAction(b, i, best)
        }),
        ("spam", { b, i, _ in
            let me = b.pokemon[i]
            return chargedAction(b, i, me.chargedMoves.indices.filter { me.chargedMoves[$0].energy <= me.energy }
                .min { me.chargedMoves[$0].energy < me.chargedMoves[$1].energy })
        }),
    ]
    // Throw nets: greedy ("throw-net") and conservative over the rules ("throw-net+", margin `--margin` rating).
    let margin = Double(flagValue("--margin", default: 10))
    for (name, path) in [("throw-net", stringFlag("--throw-weights") ?? "\(outDir)/throw_policy.json"),
                         ("throw-cand", stringFlag("--throw-candidate"))] {
        guard let path, let net = try? ExperimentThrowNet(contentsOf: URL(fileURLWithPath: path)) else { continue }
        players.append((name, throwNetPlayer(net)))
        players.append((name + "+", throwNetPlayer(net, base: rulesBlindPlayer(), margin: margin)))
    }
    // A chain of nets (`--throw-chain a.json,b.json`): each round conservative over the one before.
    if let chain = stringFlag("--throw-chain"), let player = try? throwChain(chain, margin: margin) {
        players.append(("chain", player))
        if let keep = try? throwChain(chain, margin: margin, keepLethal: true) { players.append(("chain-keepKO", keep)) }
    }
    // A second chain to play against the first (`--throw-chain2`).
    if let chain = stringFlag("--throw-chain2"), let player = try? throwChain(chain, margin: margin) {
        players.append(("chain2", player))
    }
    return players
}

/// One blind 3v3 (both sides on the learned shield + switch nets): team A's rating.
func playBlind(_ setup: BlindSetup, _ ti: Int, _ tj: Int, _ a: BlindPlayer?, _ b: BlindPlayer?, bias: Int,
               shieldNet: ShieldPolicyNet, switchNet: SwitchPolicyNet) -> Int? {
    playBlindResult(setup, ti, tj, a, b, bias: bias, shieldNet: shieldNet, switchNet: switchNet)?.ratingA
}

func playBlindResult(_ setup: BlindSetup, _ ti: Int, _ tj: Int, _ a: BlindPlayer?, _ b: BlindPlayer?, bias: Int,
                     shieldNet: ShieldPolicyNet, switchNet: SwitchPolicyNet,
                     observableSwitch: ObservableSwitchNet? = nil, observableSides: Set<Int> = []) -> TeamBattleResult? {
    guard let ta = setup.team(ti), let tb = setup.team(tj) else { return nil }
    var battle = ThreeVThreeBattle(teamA: ta, teamB: tb, optimalShields: false, voluntarySwitching: true,
                                   learnedShieldNet: shieldNet)
    battle.switchDecisionHook = { context in
        if observableSides.contains(context.side), let observableSwitch { return observableSwitch.decide(context) }
        return switchNet.decide(context)
    }
    battle.blindPlayers = [a, b]
    battle.blindMoveGuess = setup.guess
    battle.blindEnergyBias = bias
    return battle.run()
}

if CommandLine.arguments.contains("--battle-agent") {
    try PublicBattleAgent.run()
    exit(0)
}

if CommandLine.arguments.contains("--belief-lab") {
    try BeliefSwitchLab.run()
    exit(0)
}

// Diagnostic best-response search on one frozen matchup. Opponent behavior stays
// fixed; full simulator outcomes rank scripts, so these are privileged results.
if CommandLine.arguments.contains("--tactical-search") {
    guard stringFlag("--teams") != nil, let output = stringFlag("--out") else {
        print("error: tactical search requires --teams and --out"); exit(1)
    }
    let setup = makeBlindSetup(teamCount: 2, seed: 1, offMeta: 0)
    let side = flagValue("--seat", default: 0), bias = flagValue("--bias", default: 0)
    let depth = flagValue("--search-depth", default: 3)
    let width = flagValue("--beam-width", default: 6)
    let budget = flagValue("--search-budget", default: 1600)
    guard setup.trios.count == 2, (0...1).contains(side), (1...4).contains(depth),
          (1...32).contains(width), budget > 0 else { print("error: invalid tactical search bounds"); exit(1) }
    let registry = blindPlayerRegistry()
    func required(_ name: String) -> BlindPlayer {
        guard let play = registry.first(where: { $0.name == name })?.play else {
            print("error: unavailable player \(name)"); exit(1)
        }
        return play
    }
    let player = required("chain"), opponent = required(stringFlag("--opponent") ?? "rules-blind")
    let shield = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let switches = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    struct Step: Codable, Equatable { let index: Int; let kind: String; let action: Int }
    struct Decision: Codable, Equatable {
        let index: Int; let kind: String; let legal: [Int]; let base: Int; let chosen: Int
        let observableSwitchFeatures: [Double]?
    }
    struct Outcome: Codable, Equatable { let score: Double; let rating: Int }
    struct Replay: Codable, Equatable { let outcome: Outcome; let decisions: [Decision] }
    func run(_ script: [Step]) -> Replay? {
        guard let a = setup.team(0), let b = setup.team(1) else { return nil }
        var trace: [Decision] = [], used = 0, valid = true
        func choose(_ kind: String, _ legal: [Int], _ base: Int, features: [Double]? = nil) -> Int {
            guard legal.count > 1 else { return base }
            let index = trace.count
            var choice = base
            if used < script.count, script[used].index == index {
                let step = script[used]
                if step.kind != kind || !legal.contains(step.action) { valid = false }
                else { choice = step.action }
                used += 1
            }
            if !legal.contains(base) { valid = false }
            trace.append(Decision(index: index, kind: kind, legal: legal, base: base, chosen: choice,
                                  observableSwitchFeatures: features))
            return choice
        }
        let throwPlayer: BlindPlayer = { battle, index, view in
            let me = battle.pokemon[index], legal = ThrowObservation.legal(me)
            let action = player(battle, index, view)
            let move = action?.type == .charged ? action?.value : nil
            let base = legal.first { ThrowObservation.moveIndex($0, me) == move } ?? .hold
            let choice = choose("throw", legal.map(\.rawValue), base.rawValue)
            guard let canonical = ThrowObservation.Action(rawValue: choice) else { valid = false; return action }
            return chargedAction(battle, index, ThrowObservation.moveIndex(canonical, me))
        }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, optimalShields: false,
                                       voluntarySwitching: true, learnedShieldNet: shield)
        battle.blindPlayers = side == 0 ? [throwPlayer, opponent] : [opponent, throwPlayer]
        battle.blindMoveGuess = setup.guess
        battle.blindEnergyBias = bias
        battle.shieldDecisionHook = { defender, x, context in
            guard defender == side else { return nil }
            let base = shield.decide(x, context: context)
            return choose("shield", [0, 1], base ? 1 : 0) == 1
        }
        battle.switchDecisionHook = { context in
            let normal = switches.decide(context)
            guard context.side == side else { return normal }
            let legal = SwitchObservation.legalActions(context)
            let base: Int
            switch normal {
            case .stay: base = 0
            case .switchTo(let target):
                base = SwitchObservation.backups(context).firstIndex(of: target).map { $0 + 1 } ?? -1
            case .heuristic:
                if let suggestion = context.suggestion, let target = suggestion {
                    base = SwitchObservation.backups(context).firstIndex(of: target).map { $0 + 1 } ?? -1
                } else { base = 0 }
            }
            return SwitchObservation.decision(for: choose("switch", legal, base,
                                                          features: ObservableSwitchObservation.capture(context)), context)
        }
        let result = battle.run()
        guard valid, used == script.count else { return nil }
        let scoreA: Double = result.winner == .teamA ? 1 : result.winner == .tie ? 0.5 : 0
        return Replay(outcome: Outcome(score: side == 0 ? scoreA : 1 - scoreA,
                                      rating: side == 0 ? result.ratingA : 1000 - result.ratingA), decisions: trace)
    }
    func better(_ a: Outcome, _ b: Outcome) -> Bool {
        a.score != b.score ? a.score > b.score : a.rating > b.rating
    }
    guard let baseline = run([]), run([]) == baseline else { print("error: unstable baseline"); exit(1) }
    // Force every original choice, ensuring instrumentation cannot itself improve play.
    for decision in baseline.decisions {
        guard run([Step(index: decision.index, kind: decision.kind, action: decision.chosen)]) == baseline else {
            print("error: forced original choice failed replay"); exit(1)
        }
    }
    struct Node { let script: [Step]; let replay: Replay }
    struct Search: Codable {
        let categories: [String]; let best: Outcome; let script: [Step]
        let decisions: [Decision]; let rollouts: Int; let completedDepth: Int
        let budgetExhausted: Bool; let replayVerified: Bool
    }
    var results: [String: Search] = [:]
    let modes = CommandLine.arguments.contains("--switch-teacher") ? [("switch", ["switch"])] :
        [("throw", ["throw"]), ("shield", ["shield"]), ("switch", ["switch"]), ("combined", ["throw", "shield", "switch"])]
    for (name, categories) in modes {
        let allowed = Set(categories)
        var beam = [Node(script: [], replay: baseline)], best = beam[0]
        var rollouts = 0, completed = 0, exhausted = false
        for level in 1...depth {
            var next: [Node] = []
            expansion: for node in beam {
                let after = node.script.last?.index ?? -1
                for decision in node.replay.decisions where decision.index > after && allowed.contains(decision.kind) {
                    for action in decision.legal where action != decision.chosen {
                        if rollouts == budget { exhausted = true; break expansion }
                        let script = node.script + [Step(index: decision.index, kind: decision.kind, action: action)]
                        guard let replay = run(script) else { print("error: script prefix failed replay"); exit(1) }
                        rollouts += 1
                        let child = Node(script: script, replay: replay)
                        next.append(child)
                        if better(replay.outcome, best.replay.outcome) { best = child }
                    }
                }
            }
            // Stable tie breaking preserves enumeration order and reproducible budgets.
            next = next.enumerated().sorted {
                if $0.element.replay.outcome == $1.element.replay.outcome { return $0.offset < $1.offset }
                return better($0.element.replay.outcome, $1.element.replay.outcome)
            }.prefix(width).map(\.element)
            if !exhausted { completed = level }
            if next.isEmpty || exhausted { break }
            beam = next
        }
        guard run(best.script) == best.replay else { print("error: best script failed verification"); exit(1) }
        results[name] = Search(categories: categories, best: best.replay.outcome, script: best.script,
                               decisions: best.replay.decisions, rollouts: rollouts, completedDepth: completed,
                               budgetExhausted: exhausted, replayVerified: true)
    }
    struct Report: Encodable {
        let schemaVersion = 1
        let information = "privileged simulator best-response search; not an observable or deployable policy"
        let baseline: Replay; let originalChoiceChecks: Int
        let observableSwitchFeatureNames = ObservableSwitchObservation.featureNames
        let depth: Int; let width: Int; let budgetPerCategory: Int
        let searches: [String: Search]
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(Report(baseline: baseline, originalChoiceChecks: baseline.decisions.count,
                             depth: depth, width: width, budgetPerCategory: budget, searches: results))
        .write(to: URL(fileURLWithPath: output), options: .withoutOverwriting)
    print("Tactical search verified \(baseline.decisions.count) original choices → \(output)")
    exit(0)
}

// MARK: - --throw-gen: rollout labels for blind throw decisions

/// One blind throw decision: features, legal canonical actions (hold / cheap / dear) and the labelled side's final
/// rating after each (the rest of the game played by the base policies).
struct ThrowSample: Encodable {
    let g: String
    let game: Int
    let side: Int
    let decision: Int
    let x: [Double]
    let legal: [Int]
    let v: [Int]
    /// The base policy's own choice (canonical action).
    let c: Int
}

// Replay an exact reviewed matchup. Every branch changes one eligible throw decision,
// then resumes the candidate policy; decision indices refer to the unchanged candidate prefix.
if CommandLine.arguments.contains("--label-decisions") {
    guard stringFlag("--teams") != nil, let path = stringFlag("--out") else {
        print("error: --label-decisions requires --teams and --out"); exit(1)
    }
    let setup = makeBlindSetup(teamCount: 2, seed: 1, offMeta: 0)
    let registry = blindPlayerRegistry()
    func requiredPlayer(_ name: String) -> BlindPlayer {
        guard let entry = registry.first(where: { $0.name == name }), let play = entry.play else {
            print("error: missing blind player \(name)"); exit(1)
        }
        return play
    }
    let candidate = requiredPlayer("chain2"), baseline = requiredPlayer("chain")
    let opponent = requiredPlayer(stringFlag("--opponent") ?? "rules-blind")
    let side = flagValue("--seat", default: 0), bias = flagValue("--bias", default: 0)
    guard setup.trios.count == 2, (0...1).contains(side) else { print("error: invalid matchup"); exit(1) }
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    struct Outcome: Codable, Equatable { let rating: Int; let score: Double }
    struct Position {
        let call: Int
        let x: [Double]
        let legal: [ThrowObservation.Action]
        let chosen: ThrowObservation.Action
        let baseline: ThrowObservation.Action
    }
    struct Label: Encodable {
        let sample: ThrowSample
        let baselineAction: Int
        let outcomes: [Outcome]
        let replayVerified: Bool
    }
    struct Report: Encodable {
        let schemaVersion = 1
        let featureNames = CommandLine.arguments.contains("--team-context") ? ExperimentThrowNet.teamFeatureNames : ThrowObservation.featureNames
        let candidate: Outcome
        let baseline: Outcome
        let labels: [Label]
    }
    func canonical(_ action: TimelineAction?, _ me: BattlePokemon,
                   _ legal: [ThrowObservation.Action]) -> ThrowObservation.Action {
        let index = action?.type == .charged ? action?.value : nil
        return legal.first { ThrowObservation.moveIndex($0, me) == index } ?? .hold
    }
    func run(policy: @escaping BlindPlayer, force: (Int, ThrowObservation.Action)? = nil,
             record: ((Position) -> Void)? = nil) -> Outcome? {
        var call = 0
        var forced = false
        let labelled: BlindPlayer = { b, i, view in
            let me = b.pokemon[i], legal = ThrowObservation.legal(b.pokemon[i])
            guard legal.count > 1 else { return policy(b, i, view) }
            defer { call += 1 }
            if let force, force.0 == call {
                guard legal.contains(force.1) else { return policy(b, i, view) }
                forced = true
                return chargedAction(b, i, ThrowObservation.moveIndex(force.1, me))
            }
            let action = policy(b, i, view)
            if let record {
                record(Position(call: call, x: trainingThrowFeatures(me: me, view: view), legal: legal,
                                chosen: canonical(action, me, legal),
                                baseline: canonical(baseline(b, i, view), me, legal)))
            }
            return action
        }
        guard let result = playBlindResult(setup, 0, 1, side == 0 ? labelled : opponent,
                                           side == 0 ? opponent : labelled, bias: bias,
                                           shieldNet: shieldNet, switchNet: switchNet),
              force == nil || forced else { return nil }
        let scoreA: Double = result.winner == .teamA ? 1 : result.winner == .tie ? 0.5 : 0
        return Outcome(rating: side == 0 ? result.ratingA : 1000 - result.ratingA,
                       score: side == 0 ? scoreA : 1 - scoreA)
    }
    var positions: [Position] = []
    guard let original = run(policy: candidate, record: { positions.append($0) }),
          let baselineOutcome = run(policy: baseline) else { print("error: failed replay"); exit(1) }
    var labels: [Label] = []
    let group = stringFlag("--group") ?? "reviewed-matchup"
    for position in positions {
        // Check every position, including forcing its original action, before publishing any labels.
        var outcomes: [Outcome] = []
        for action in position.legal {
            guard let outcome = run(policy: candidate, force: (position.call, action)) else {
                print("error: branch did not reach the expected decision"); exit(1)
            }
            if action == position.chosen && outcome != original {
                print("error: original-action branch failed deterministic replay"); exit(1)
            }
            outcomes.append(outcome)
        }
        labels.append(Label(sample: ThrowSample(g: group, game: 0, side: side, decision: position.call,
                                                x: position.x, legal: position.legal.map(\.rawValue),
                                                v: outcomes.map(\.rating), c: position.chosen.rawValue),
                            baselineAction: position.baseline.rawValue, outcomes: outcomes, replayVerified: true))
    }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(Report(candidate: original, baseline: baselineOutcome, labels: labels))
        .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    print("Verified \(labels.count) decision positions → \(path)")
    exit(0)
}

// Usage: --throw-gen N [--seed S] [--sample P%] [--offmeta P%] [--base-throw net.json] [--out file]
if CommandLine.arguments.contains("--throw-gen") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let teamCount = flagValue("--throw-gen", default: 60)
    let seed = UInt64(flagValue("--seed", default: 1001))
    let sampleRate = flagValue("--sample", default: 15)
    let setup = makeBlindSetup(teamCount: teamCount, seed: seed, offMeta: flagValue("--offmeta", default: 30))
    let base: BlindPlayer
    if let path = stringFlag("--base-throw") {
        // A net over the rules with a margin (see `throwNetPlayer`): an expert-iteration round's base.
        let margin = Double(flagValue("--base-margin", default: 20))
        base = try throwChain(path, margin: margin)
        print("Base throw policy: \(path) over rules-blind, margin \(Int(margin))")
    } else {
        base = rulesBlindPlayer()
        print("Base throw policy: rules-blind")
    }
    let registry = blindPlayerRegistry()
    func named(_ n: String) -> BlindPlayer? { registry.first { $0.name == n }?.play ?? nil }
    // Opponents: a mix of styles, so the labels hold against more than one way of playing.
    var opponents: [BlindPlayer] = [base, rulesBlindPlayer(), named("engine-blind")!, named("nuke")!, named("spam")!]
    // Archived policies are fixed for the entire experiment. Python snapshots and verifies every stage.
    if let path = stringFlag("--opponent-chains") {
        let chains = try JSONDecoder().decode([[String]].self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard (1...16).contains(chains.count), chains.allSatisfy({ !$0.isEmpty }) else {
            print("error: expected 1...16 nonempty opponent chains"); exit(1)
        }
        let margin = Double(flagValue("--base-margin", default: 40))
        for chain in chains { opponents.append(try throwChain(chain.joined(separator: ","), margin: margin)) }
        print("Archived opponent population: \(chains.count) policies plus 5 existing opponents")
    }
    // Opponent-energy estimate error per game, around the live tracker's (+25 on recordings): `--bias-center`.
    let center = flagValue("--bias-center", default: 25)
    let biases = [-10, -5, 0, 5, 10].map { center + $0 }

    var games: [(ti: Int, tj: Int, side: Int)] = []
    for i in 0..<setup.trios.count {
        for j in (i + 1)..<setup.trios.count { games.append((i, j, 0)); games.append((i, j, 1)) }
    }
    print("Throw labels: \(games.count) games, \(sampleRate)% of decisions, \(setup.trios.count) teams")

    final class Out: @unchecked Sendable {   // guarded by `lock`
        var samples: [ThrowSample] = []
        var rollouts = 0
        var nondeterministic = 0
        let lock = NSLock()
    }
    let out = Out()
    let started = Date()
    parallelPerform(iterations: games.count) { k in
        let (ti, tj, side) = games[k]
        let opponent = opponents[k % opponents.count]
        let bias = biases[(k / opponents.count) % biases.count]
        // Plays the game with the labelled side's k-th throw decision forced (nil: none), recording each decision.
        func run(force: (call: Int, action: ThrowObservation.Action)?,
                 record: ((Int, [Double], [ThrowObservation.Action], ThrowObservation.Action) -> Void)?) -> Int? {
            var call = 0
            let labelled: BlindPlayer = { b, i, v in
                let me = b.pokemon[i]
                let legal = ThrowObservation.legal(me)
                guard legal.count > 1 else { return base(b, i, v) }
                defer { call += 1 }
                if let force, force.call == call { return chargedAction(b, i, ThrowObservation.moveIndex(force.action, me)) }
                let chosen = base(b, i, v)
                if let record {
                    let index = chosen?.type == .charged ? chosen?.value : nil
                    let action = legal.first { ThrowObservation.moveIndex($0, me) == index } ?? .hold
                    record(call, trainingThrowFeatures(me: me, view: v), legal, action)
                }
                return chosen
            }
            let r = side == 0
                ? playBlind(setup, ti, tj, labelled, opponent, bias: bias, shieldNet: shieldNet, switchNet: switchNet)
                : playBlind(setup, ti, tj, opponent, labelled, bias: bias, shieldNet: shieldNet, switchNet: switchNet)
            return r.map { side == 0 ? $0 : 1000 - $0 }
        }
        var decisions: [(call: Int, x: [Double], legal: [ThrowObservation.Action], chosen: ThrowObservation.Action)] = []
        guard let baseRating = run(force: nil, record: { decisions.append(($0, $1, $2, $3)) }) else { return }
        var rng = SplitMix64(state: seed &+ UInt64(k) &* 0x9E37)
        var samples: [ThrowSample] = [], rollouts = 0
        // Replays must be deterministic for the labels to mean anything: forcing the base's own choice must give
        // the base game back (spot-checked on every 20th game).
        if k % 20 == 0, let d = decisions.first, run(force: (d.call, d.chosen), record: nil) != baseRating {
            out.lock.withLock { out.nondeterministic += 1 }
        }
        let key = "\(trioKey(setup.trios[ti])) vs \(trioKey(setup.trios[tj]))"
        for d in decisions where Int(rng.next(below: 100)) < sampleRate {
            var v: [Int] = []
            for a in d.legal {
                if a == d.chosen { v.append(baseRating); continue }
                rollouts += 1
                v.append(run(force: (d.call, a), record: nil) ?? baseRating)
            }
            samples.append(ThrowSample(g: key, game: k, side: side, decision: d.call, x: d.x,
                                       legal: d.legal.map(\.rawValue), v: v, c: d.chosen.rawValue))
        }
        out.lock.withLock { out.samples += samples; out.rollouts += rollouts }
    }
    let path = stringFlag("--out") ?? "\(outDir)/throw_dataset.jsonl"
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    var text = ""
    // Worker completion order must not change the trainer's minibatches on repeated seeded runs.
    let orderedSamples = out.samples.sorted {
        if $0.g != $1.g { return $0.g < $1.g }
        if $0.game != $1.game { return $0.game < $1.game }
        if $0.side != $1.side { return $0.side < $1.side }
        return $0.decision < $1.decision
    }
    for sample in orderedSamples { text += String(decoding: try encoder.encode(sample), as: UTF8.self) + "\n" }
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    // How much is at stake per decision: best minus worst action.
    let stakes = out.samples.map { ($0.v.max() ?? 0) - ($0.v.min() ?? 0) }
    let real = stakes.filter { $0 >= 25 }.count
    print(String(format: "%d decisions (%d rollouts) in %.0fs → %@; %d%% with stakes ≥ 25 rating",
                 out.samples.count, out.rollouts, Date().timeIntervalSince(started), path,
                 100 * real / max(stakes.count, 1)))
    print("replay check: \(out.nondeterministic) of \(games.count / 20 + 1) spot checks differed")
    guard out.nondeterministic == 0, !out.samples.isEmpty else {
        print("error: training labels are empty or failed deterministic replay checks"); exit(1)
    }
    let featurePath = "\(outDir)/throw_meta.json"
    try JSONSerialization.data(withJSONObject: ["featureNames": CommandLine.arguments.contains("--team-context") ? ExperimentThrowNet.teamFeatureNames : ThrowObservation.featureNames]).write(to: URL(fileURLWithPath: featurePath))
    exit(0)
}

// MARK: - --throw-rank: do learned throws change which teams come out on top?

// Every pair of N teams, both ways round, once with the engine's throws on both sides and once with the learned
// chain (`--throw-chain`) on both; each team's mean rating per mode; rank correlation and top-k overlap.
if CommandLine.arguments.contains("--throw-rank") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let setup = makeBlindSetup(teamCount: flagValue("--throw-rank", default: 80), seed: UInt64(flagValue("--seed", default: 4242)),
                               offMeta: flagValue("--offmeta", default: 0))
    // The two players compared (registry names): `--rank-a` (default engine), `--rank-b` (default chain).
    let registry = blindPlayerRegistry()
    func player(_ flag: String, _ def: String) -> (name: String, play: BlindPlayer?) {
        let name = stringFlag(flag) ?? def
        guard let p = registry.first(where: { $0.name == name }) else { print("no player \(name)"); exit(1) }
        return p
    }
    let pa = player("--rank-a", "engine"), pb = player("--rank-b", "chain")
    print("ranking under \(pa.name) vs under \(pb.name)")
    let bias = flagValue("--bias", default: 25)
    let n = setup.trios.count
    func scores(_ player: BlindPlayer?) -> [Double] {
        final class Acc: @unchecked Sendable { var sum: [Double]; var games: [Int]; let lock = NSLock()
            init(_ n: Int) { sum = Array(repeating: 0, count: n); games = Array(repeating: 0, count: n) } }
        let acc = Acc(n)
        var pairs: [(Int, Int)] = []
        for i in 0..<n { for j in 0..<n where j != i { pairs.append((i, j)) } }
        parallelPerform(iterations: pairs.count) { k in
            let (i, j) = pairs[k]
            guard let r = playBlind(setup, i, j, player, player, bias: bias, shieldNet: shieldNet, switchNet: switchNet) else { return }
            acc.lock.withLock {
                acc.sum[i] += Double(r); acc.games[i] += 1
                acc.sum[j] += Double(1000 - r); acc.games[j] += 1
            }
        }
        return (0..<n).map { acc.sum[$0] / Double(max(acc.games[$0], 1)) }
    }
    let started = Date()
    let engine = scores(pa.play)
    let t1 = Date().timeIntervalSince(started)
    let net = scores(pb.play)
    let t2 = Date().timeIntervalSince(started) - t1
    func ranks(_ x: [Double]) -> [Double] {
        var r = [Double](repeating: 0, count: x.count)
        for (rank, i) in x.indices.sorted(by: { x[$0] > x[$1] }).enumerated() { r[i] = Double(rank) }
        return r
    }
    let re = ranks(engine), rn = ranks(net)
    let d2 = zip(re, rn).map { ($0 - $1) * ($0 - $1) }.reduce(0, +)
    let spearman = 1 - 6 * d2 / Double(n * (n * n - 1))
    for k in [5, 10, 20] where k < n {
        let topE = Set(engine.indices.sorted { engine[$0] > engine[$1] }.prefix(k))
        let topN = Set(net.indices.sorted { net[$0] > net[$1] }.prefix(k))
        print("top \(k) overlap: \(topE.intersection(topN).count)/\(k)")
    }
    print(String(format: "%d teams: Spearman %.3f · time engine %.1fs, learned %.1fs (×%.2f)", n, spearman, t1, t2, t2 / max(t1, 0.001)))
    let biggest = engine.indices.sorted { abs(re[$0] - rn[$0]) > abs(re[$1] - rn[$1]) }.prefix(6)
    for i in biggest {
        print(String(format: "  %@: rank %d → %d (rating %.0f → %.0f)", trioKey(setup.trios[i]), Int(re[i]) + 1, Int(rn[i]) + 1, engine[i], net[i]))
    }
    exit(0)
}

// MARK: - --blind-league: players that only see what the screen shows

// Every player plays with the same learned shield + switch nets; they differ in how they throw. "engine" is the
// classic all-seeing battle AI; the others see the opponent as believed (`ThreeVThreeBattle.blindPlayers`): its
// thrown charged moves plus the meta's moveset for the rest, its energy off by `--bias`. Round robin over random
// teams, both seats. Prints each pairing's win rate and mean rating, and each player's average.
if CommandLine.arguments.contains("--blind-league") {
    let observableSwitch = try stringFlag("--observable-switch-candidate").map {
        try ObservableSwitchNet(contentsOf: URL(fileURLWithPath: $0))
    }
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let teamCount = flagValue("--blind-league", default: 30)
    let seed = UInt64(flagValue("--seed", default: 777))
    let bias = flagValue("--bias", default: 0)
    let offMeta = flagValue("--offmeta", default: 0)   // % of team members with a non-meta charged move
    let setup = makeBlindSetup(teamCount: teamCount, seed: seed, offMeta: offMeta)
    let trios = setup.trios
    let players = blindPlayerRegistry()
    let only = stringFlag("--players").map { Set($0.split(separator: ",").map(String.init)) }
    let active = players.indices.filter { only?.contains(players[$0].name) ?? true }
    if let only, !only.isSubset(of: Set(players.map(\.name))) {
        print("error: requested league player unavailable (check weight paths)"); exit(1)
    }
    guard active.count >= 2 else { print("error: league needs at least two players"); exit(1) }

    struct LeagueGame: Encodable {
        let playerA: String
        let playerB: String
        let teamA: Int
        let teamB: Int
        let scoreA: Double
        let ratingA: Int
    }
    struct LeagueReport: Encodable {
        let schemaVersion = 1
        let seed: UInt64
        let energyBias: Int
        let offMetaPercent: Int
        let teams: [[TrainingTeamMember]]
        let players: [String]
        let games: [LeagueGame]
    }

    var pairs: [(Int, Int)] = []
    for i in 0..<trios.count { for j in (i + 1)..<trios.count { pairs.append((i, j)) } }
    print("Blind league: \(active.map { players[$0].name }.joined(separator: ", ")) · \(trios.count) teams, \(pairs.count) pairings × 2 seats · energy bias \(bias) · off-meta \(offMeta)%")

    final class Tally: @unchecked Sendable {   // guarded by `lock`
        var wins: [[Double]], rating: [[Double]], games: [[Int]]
        var records: [LeagueGame] = []
        let lock = NSLock()
        init(_ n: Int) {
            wins = Array(repeating: Array(repeating: 0, count: n), count: n)
            rating = wins; games = Array(repeating: Array(repeating: 0, count: n), count: n)
        }
    }
    let n = players.count, tally = Tally(n)
    var matchups: [(Int, Int)] = []
    for x in active.indices { for y in active.indices where y > x { matchups.append((active[x], active[y])) } }
    let started = Date()
    for (p, q) in matchups {
        parallelPerform(iterations: pairs.count) { k in
            let (ti, tj) = pairs[k]
            // Both seats, and both team assignments: p plays each team once from each side.
            for (x, y, ta, tb) in [(p, q, ti, tj), (q, p, ti, tj), (p, q, tj, ti), (q, p, tj, ti)] {
                guard let result = playBlindResult(setup, ta, tb, players[x].play, players[y].play,
                                                   bias: bias, shieldNet: shieldNet, switchNet: switchNet,
                                                   observableSwitch: observableSwitch,
                                                   observableSides: Set([players[x].name == "chain2" ? 0 : -1,
                                                                         players[y].name == "chain2" ? 1 : -1].filter { $0 >= 0 })) else { continue }
                let r = result.ratingA
                let scoreA: Double = result.winner == .teamA ? 1 : result.winner == .tie ? 0.5 : 0
                let rp = x == p ? r : 1000 - r
                tally.lock.withLock {
                    tally.games[p][q] += 1
                    tally.rating[p][q] += Double(rp)
                    tally.wins[p][q] += x == p ? scoreA : 1 - scoreA
                    if stringFlag("--league-report") != nil {
                        tally.records.append(LeagueGame(playerA: players[x].name, playerB: players[y].name,
                                                        teamA: ta, teamB: tb, scoreA: scoreA, ratingA: r))
                    }
                }
            }
        }
        let g = Double(max(tally.games[p][q], 1))
        print(String(format: "  %-13@ vs %-13@  win %5.1f%%  rating %6.1f  (%d games)",
                      players[p].name, players[q].name, 100 * tally.wins[p][q] / g, tally.rating[p][q] / g, tally.games[p][q]))
    }
    print("\nAverage over its pairings (win rate, rating):")
    var rows: [(String, Double, Double)] = []
    for p in active {
        var w = 0.0, r = 0.0, g = 0.0
        for q in active where q != p {
            let (a, b) = p < q ? (p, q) : (q, p)
            let games = Double(tally.games[a][b]); guard games > 0 else { continue }
            let wr = tally.wins[a][b] / games, rr = tally.rating[a][b] / games
            w += p < q ? wr : 1 - wr; r += p < q ? rr : 1000 - rr; g += 1
        }
        rows.append((players[p].name, 100 * w / max(g, 1), r / max(g, 1)))
    }
    for row in rows.sorted(by: { $0.1 > $1.1 }) { print(String(format: "  %-13@ %5.1f%%  %6.1f", row.0, row.1, row.2)) }
    if let path = stringFlag("--league-report") {
        guard tally.records.count == matchups.count * pairs.count * 4 else {
            print("error: incomplete league; refusing to report it as an evaluation"); exit(1)
        }
        let records = tally.records.sorted {
            if $0.playerA != $1.playerA { return $0.playerA < $1.playerA }
            if $0.playerB != $1.playerB { return $0.playerB < $1.playerB }
            if $0.teamA != $1.teamA { return $0.teamA < $1.teamA }
            return $0.teamB < $1.teamB
        }
        let report = LeagueReport(seed: seed, energyBias: bias, offMetaPercent: offMeta,
                                  teams: setup.members, players: active.map { players[$0].name }, games: records)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(report).write(to: URL(fileURLWithPath: path), options: .atomic)
    }
    print(String(format: "(%.0fs)", Date().timeIntervalSince(started)))
    exit(0)
}

// MARK: - --lead-eval: is choosing your lead by expected value worth it?

// Leads are picked blind in GBL (no revealed info), so a team's best lead is
// the one maximizing expected outcome over the opponent distribution. This
// computes each team's best-expected lead by rollouts (full learned stack on
// both sides), iterates once so opponents lead intelligently too, then
// measures the payoff with the usual paired protocol.
if CommandLine.arguments.contains("--lead-eval") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let teamCount = flagValue("--lead-eval", default: 120)
    let seed = UInt64(flagValue("--seed", default: 424242))
    let trios = buildTrios(count: teamCount, seed: seed)
    let sampleOpponents = 30

    func playLead(_ ti: Int, _ tj: Int, _ leadA: Int, _ leadB: Int) -> Int? {
        guard let a = makeTrio(trios[ti]), let b = makeTrio(trios[tj]) else { return nil }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, leadA: leadA, leadB: leadB,
                                       optimalShields: false, voluntarySwitching: true)
        battle.switchDecisionHook = { switchNet.decide($0) }
        battle.learnedShieldNet = shieldNet
        return battle.run().ratingA
    }

    // Fixed-point iteration: round 0 assumes opponents lead slot 0 (the
    // finder's rank-order default), round 1 re-solves against the round-0 leads.
    var bestLead = [Int](repeating: 0, count: trios.count)
    for iteration in 0..<2 {
        nonisolated(unsafe) var newBest = bestLead
        let current = bestLead
        parallelPerform(iterations: trios.count) { t in
            var rng = SplitMix64(state: seed ^ UInt64(t) &* 0x9E37_79B9)
            var sums = [0.0, 0.0, 0.0]
            var counted = 0
            while counted < sampleOpponents {
                let o = rng.next(below: trios.count)
                if o == t { continue }
                counted += 1
                for lead in 0..<3 {
                    if let r = playLead(t, o, lead, current[o]) { sums[lead] += Double(r) }
                }
            }
            var best = 0
            for l in 1..<3 where sums[l] > sums[best] { best = l }
            newBest[t] = best
        }
        bestLead = newBest
        let moved = bestLead.enumerated().filter { $0.element != 0 }.count
        print("lead iteration \(iteration): \(moved)/\(trios.count) teams prefer a non-default lead")
    }

    // Paired payoff: best-expected lead vs the rank-order default.
    var games: [(Int, Int)] = []
    for i in 0..<trios.count {
        for j in (i + 1)..<trios.count {
            let key = "\(trioKey(trios[i])) vs \(trioKey(trios[j]))"
            if crc32(key) % 10 == 0 { games.append((i, j)) }
        }
    }
    var n = 0
    var winsBase = 0, winsLead = 0, winsMirror = 0
    var ratingBase = 0.0, ratingLead = 0.0
    for (i, j) in games {
        for side in 0...1 {
            guard let base = playLead(i, j, 0, 0),
                  let test = playLead(i, j, side == 0 ? bestLead[i] : 0, side == 1 ? bestLead[j] : 0),
                  let mirror = playLead(i, j, bestLead[i], bestLead[j]) else { continue }
            let baseR = side == 0 ? base : 1000 - base
            let testR = side == 0 ? test : 1000 - test
            let mirrorR = side == 0 ? mirror : 1000 - mirror
            n += 1
            ratingBase += Double(baseR); ratingLead += Double(testR)
            if baseR > 500 { winsBase += 1 }
            if testR > 500 { winsLead += 1 }
            if mirrorR > 500 { winsMirror += 1 }
        }
    }
    let d = Double(max(n, 1))
    print(String(format: "\n%d paired games (lead side alternated, full AI stack both sides)", n))
    print(String(format: "default lead vs default:   win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsBase) / d, ratingBase / d))
    print(String(format: "expected-value lead:       win rate %5.1f%%   mean rating %6.1f",
                 100 * Double(winsLead) / d, ratingLead / d))
    print(String(format: "both sides EV leads:       win rate %5.1f%%  (side-bias check: expect ~50%%)",
                 100 * Double(winsMirror) / d))
    exit(0)
}

// MARK: - --faint-diag: at a faint replacement, who picks the better backup?

// Counterfactual replay: the sim is deterministic, so for each game (both sides
// never switching voluntarily, built-in faint picks) we re-run it forcing my
// first two-backup faint replacement to each option, and score the heuristic's
// pick, the net's pick, the better of the two and the worse against the truth.
if CommandLine.arguments.contains("--faint-diag") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let trios = buildTrios(count: flagValue("--faint-diag", default: 120), seed: UInt64(flagValue("--seed", default: 424242)))
    let n = trios.count
    final class Acc {
        var games = 0.0, heur = 0.0, net = 0.0, best = 0.0, worst = 0.0
        var agree = 0.0, disagree = 0.0, heurWhenDis = 0.0, netWhenDis = 0.0, tied = 0.0
    }
    let acc = Acc()
    let lock = NSLock()
    parallelPerform(iterations: n) { i in
        let local = Acc()
        for j in 0..<n where j != i {
            for side in 0...1 {
                func run(force: Int?, capture: ((SwitchContext) -> Void)?) -> (rating: Int, entrances: [Int])? {
                    guard let mine = makeTrio(trios[i]), let theirs = makeTrio(trios[j]) else { return nil }
                    var battle = ThreeVThreeBattle(teamA: side == 0 ? mine : theirs, teamB: side == 0 ? theirs : mine,
                                                   optimalShields: false, voluntarySwitching: true)
                    battle.learnedShieldNet = shieldNet
                    var seen = false
                    battle.switchDecisionHook = { c in
                        guard c.mandatory else { return .stay }
                        guard c.side == side, !seen, SwitchObservation.backups(c).count == 2 else { return .heuristic }
                        seen = true
                        capture?(c)
                        if let force { return .switchTo(SwitchObservation.backups(c)[force]) }
                        return .heuristic
                    }
                    let r = battle.run()
                    let rating = side == 0 ? r.ratingA : 1000 - r.ratingA
                    return (rating, side == 0 ? r.entrancesA : r.entrancesB)
                }
                var ctxCopy: SwitchContext?
                guard let base = run(force: nil, capture: { ctxCopy = $0 }), let ctx = ctxCopy,
                      let v0 = run(force: 0, capture: nil), let v1 = run(force: 1, capture: nil)
                else { continue }
                let backups = SwitchObservation.backups(ctx)
                // The heuristic's pick = the entrance after this faint; the net's = its argmax.
                let heurIdx = base.entrances.count > ctx.fainted.count ? base.entrances[ctx.fainted.count] : backups[0]
                guard let heurPos = backups.firstIndex(of: heurIdx) else { continue }
                var netPos = heurPos
                if case .switchTo(let t) = switchNet.decide(ctx), let p = backups.firstIndex(of: t) { netPos = p }
                let values = [Double(v0.rating), Double(v1.rating)]
                local.games += 1
                local.heur += values[heurPos]; local.net += values[netPos]
                local.best += values.max()!; local.worst += values.min()!
                if heurPos == netPos { local.agree += 1 } else {
                    local.disagree += 1; local.heurWhenDis += values[heurPos]; local.netWhenDis += values[netPos]
                }
                if values[0] == values[1] { local.tied += 1 }
            }
        }
        lock.lock()
        acc.games += local.games; acc.heur += local.heur; acc.net += local.net; acc.best += local.best
        acc.worst += local.worst; acc.agree += local.agree; acc.disagree += local.disagree
        acc.heurWhenDis += local.heurWhenDis; acc.netWhenDis += local.netWhenDis; acc.tied += local.tied
        lock.unlock()
    }
    let g = max(acc.games, 1), d = max(acc.disagree, 1)
    print(String(format: "%.0f first-faint decisions with two backups (%.0f%% outcome-tied)", acc.games, 100 * acc.tied / g))
    print(String(format: "mean final rating (0-1000): heuristic %.1f | net %.1f | oracle best %.1f | worst %.1f",
                 acc.heur / g, acc.net / g, acc.best / g, acc.worst / g))
    print(String(format: "net agrees with heuristic %.1f%%; when they disagree (%.0f games): heuristic %.1f vs net %.1f",
                 100 * acc.agree / g, acc.disagree, acc.heurWhenDis / d, acc.netWhenDis / d))
    exit(0)
}

// MARK: - --skill-gap: how much does each team depend on playing well?

// Plays every team against the rest of the field with *its* side degraded to
// each skill tier while the field plays at --field-tier (default perfect), then
// reports per-team win rate by tier and the skill gap (perfect − novice-ish).
// Tiers, per side:
//   3 perfect : shield net + switch net
//   2 classic : built-in wouldShield + built-in switch heuristics
//   1 basic   : built-in wouldShield, never voluntarily switches
//   0 novice  : shields every charged move, never voluntarily switches
if CommandLine.arguments.contains("--skill-gap") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let teamCount = flagValue("--skill-gap", default: 120)
    let seed = UInt64(flagValue("--seed", default: 424242))
    let fieldTier = flagValue("--field-tier", default: 3)
    let trios = buildTrios(count: teamCount, seed: seed)
    let n = trios.count
    let tiers = [0, 1, 2, 3]
    print("Skill gap: \(n) teams, field at tier \(fieldTier), \(n * (n - 1) * 2 * tiers.count) games")

    /// Switch brain for a tier (nil side-brain = fall through to the heuristics).
    func switchBrain(_ tier: Int) -> (SwitchContext) -> SwitchDecision {
        switch tier {
        case 3: return { switchNet.decide($0) }
        case 2: return { _ in .heuristic }
        default: return { $0.mandatory ? .heuristic : .stay }
        }
    }

    /// Win value (1 / 0.5 / 0) for team `me` at `tier` against `opp` at the field tier.
    func play(me: Int, opp: Int, tier: Int, meSide: Int) -> Double? {
        guard let mine = makeTrio(trios[me]), let theirs = makeTrio(trios[opp]) else { return nil }
        var battle = ThreeVThreeBattle(teamA: meSide == 0 ? mine : theirs,
                                       teamB: meSide == 0 ? theirs : mine,
                                       optimalShields: false, voluntarySwitching: true)
        battle.learnedShieldNet = shieldNet
        // The net shields for whichever sides are at tier 3; the rest use wouldShield.
        let tierOf = [meSide: tier, 1 - meSide: fieldTier]
        battle.learnedShieldSides = Set(tierOf.filter { $0.value == 3 }.keys)
        battle.alwaysShieldSides = Set(tierOf.filter { $0.value == 0 }.keys)
        let hooks = [0: switchBrain(tierOf[0]!), 1: switchBrain(tierOf[1]!)]
        battle.switchDecisionHook = { hooks[$0.side]!($0) }
        let r = battle.run().ratingA
        let mineRating = meSide == 0 ? r : 1000 - r
        return mineRating > 500 ? 1 : (mineRating == 500 ? 0.5 : 0)
    }

    // winRate[tier][team]
    var winRate = [[Double]](repeating: [Double](repeating: 0, count: n), count: tiers.count)
    let cores = ProcessInfo.processInfo.activeProcessorCount
    for tier in tiers {
        let t0 = ContinuousClock.now
        nonisolated(unsafe) var rates = [Double](repeating: 0, count: n)
        nonisolated(unsafe) var diffs = 0
        nonisolated(unsafe) let lock = NSLock()
        parallelPerform(iterations: cores * 4) { c in
            var team = c
            while team < n {
                var total = 0.0, games = 0.0
                for opp in 0..<n where opp != team {
                    for side in 0...1 {
                        if let v = play(me: team, opp: opp, tier: tier, meSide: side) {
                            total += v; games += 1
                            // Diagnostic: does shielding every move ever change an outcome vs wouldShield?
                            if tier == 0, let v1 = play(me: team, opp: opp, tier: 1, meSide: side), v1 != v {
                                lock.lock(); diffs += 1; lock.unlock()
                            }
                        }
                    }
                }
                lock.lock(); rates[team] = games > 0 ? total / games : 0; lock.unlock()
                team += cores * 4
            }
        }
        winRate[tier] = rates
        if tier == 0 { print("  (tier 0 vs tier 1 outcome differs in \(diffs) games)") }
        let d = ContinuousClock.now - t0
        print(String(format: "  tier %d: mean win rate %.3f  (%.1fs)", tier,
                     rates.reduce(0, +) / Double(n),
                     Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18))
    }

    // Rank agreement between tiers (do the same teams look good?).
    func ranks(_ scores: [Double]) -> [Int] {
        var r = [Int](repeating: 0, count: n)
        for (rank, i) in (0..<n).sorted(by: { scores[$0] > scores[$1] }).enumerated() { r[i] = rank }
        return r
    }
    func spearman(_ a: [Double], _ b: [Double]) -> Double {
        let ra = ranks(a), rb = ranks(b)
        let dSq = (0..<n).reduce(0.0) { $0 + pow(Double(ra[$1] - rb[$1]), 2) }
        return 1 - 6 * dSq / Double(n * (n * n - 1))
    }
    func pearson(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(n), mb = b.reduce(0, +) / Double(n)
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for i in 0..<n { sab += (a[i] - ma) * (b[i] - mb); saa += pow(a[i] - ma, 2); sbb += pow(b[i] - mb, 2) }
        return sab / max((saa * sbb).squareRoot(), 1e-9)
    }
    print("\nrank correlation (Spearman) vs perfect play:")
    for t in 0..<3 { print(String(format: "  tier %d: %.3f", t, spearman(winRate[t], winRate[3]))) }

    // Skill gap = perfect − basic (tier 1): the cost of not switching/baiting well.
    let gap = (0..<n).map { winRate[3][$0] - winRate[1][$0] }
    let floor = winRate[0]
    // Team bulk (mean HP×Def) and attack (mean Atk) as sanity proxies for "easy" teams.
    let bulk = trios.map { t in t.map { Double(pool[$0].stats.hp) * pool[$0].stats.def }.reduce(0, +) / 3 }
    let atk = trios.map { t in t.map { pool[$0].stats.atk }.reduce(0, +) / 3 }
    print(String(format: "\nmean gap %.3f (perfect − tier 1); corr(gap, bulk) %.2f, corr(gap, atk) %.2f, corr(tier1 wr, bulk) %.2f",
                 gap.reduce(0, +) / Double(n), pearson(gap, bulk), pearson(gap, atk), pearson(winRate[1], bulk)))

    func row(_ i: Int) -> String {
        String(format: "  gap %+.3f | wr by tier %.2f %.2f %.2f %.2f | %@", gap[i],
               winRate[0][i], winRate[1][i], winRate[2][i], winRate[3][i], trioKey(trios[i]))
    }
    print("\nsmallest skill gap among teams that win ≥50% at perfect play (easy to play):")
    for i in (0..<n).filter({ winRate[3][$0] >= 0.5 }).sorted(by: { gap[$0] < gap[$1] }).prefix(8) { print(row(i)) }
    print("\nlargest skill gap (hard to play):")
    for i in (0..<n).sorted(by: { gap[$0] > gap[$1] }).prefix(8) { print(row(i)) }
    print("\nbest teams at tier 1 (what a casual player should pick):")
    for i in (0..<n).sorted(by: { winRate[1][$0] > winRate[1][$1] }).prefix(8) { print(row(i)) }
    _ = floor
    exit(0)
}

// MARK: - --switch-diag: switch brain vs switch brain (is the net really the best brain?)

// Head-to-head matrix over the same random trios: row brain's win rate against
// the column brain, shield net on both sides, sides alternated.
if CommandLine.arguments.contains("--switch-diag") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let trios = buildTrios(count: flagValue("--switch-diag", default: 120), seed: UInt64(flagValue("--seed", default: 424242)))
    let n = trios.count
    let names = ["net", "stay", "heuristic"]
    let brains: [(SwitchContext) -> SwitchDecision] = [
        { switchNet.decide($0) },
        { $0.mandatory ? .heuristic : .stay },
        { _ in .heuristic },
    ]
    var matrix = [[Double]](repeating: [Double](repeating: 0.5, count: 3), count: 3)
    for x in 0..<3 { for y in 0..<3 where x != y {
        nonisolated(unsafe) var total = 0.0
        nonisolated(unsafe) var games = 0.0
        nonisolated(unsafe) let lock = NSLock()
        parallelPerform(iterations: n) { i in
            var t = 0.0, g = 0.0
            for j in 0..<n where j != i {
                for xSide in 0...1 {
                    guard let a = makeTrio(trios[i]), let b = makeTrio(trios[j]) else { continue }
                    var battle = ThreeVThreeBattle(teamA: a, teamB: b, optimalShields: false, voluntarySwitching: true)
                    battle.learnedShieldNet = shieldNet
                    battle.switchDecisionHook = { ctx in (ctx.side == xSide ? brains[x] : brains[y])(ctx) }
                    // Team i is on side xSide in this game's frame: put i's team on A when xSide == 0.
                    if xSide == 1 { battle = ThreeVThreeBattle(teamA: b, teamB: a, optimalShields: false, voluntarySwitching: true)
                        battle.learnedShieldNet = shieldNet
                        battle.switchDecisionHook = { ctx in (ctx.side == xSide ? brains[x] : brains[y])(ctx) } }
                    let r = battle.run().ratingA
                    let mine = xSide == 0 ? r : 1000 - r
                    t += mine > 500 ? 1 : (mine == 500 ? 0.5 : 0); g += 1
                }
            }
            lock.lock(); total += t; games += g; lock.unlock()
        }
        matrix[x][y] = total / games
    } }
    print("row brain's win rate vs column brain (\(n) teams, same team pool, sides alternated):")
    print("            " + names.map { $0.padding(toLength: 10, withPad: " ", startingAt: 0) }.joined())
    for x in 0..<3 {
        print(names[x].padding(toLength: 12, withPad: " ", startingAt: 0)
              + matrix[x].enumerated().map { x == $0.offset ? "   -      " : String(format: "%.3f     ", $0.element) }.joined())
    }
    exit(0)
}

// MARK: - --skill-noise: a one-number skill slider (switch decisions go erratic)

// Skill = 1 − ε. At each switch decision the player's brain is replaced, with
// probability ε, by a random legal action (over-switching / bad faint picks) —
// the way people actually err. Seeded per game, so different ε levels replay the
// same games and the per-team drop is a paired difference. Shield play is left
// alone: --skill-gap showed it barely moves outcomes.
//   --base net|stay   the player's un-noised brain (default net)
//   --field net|stay  the opposing field's brain (default net)
if CommandLine.arguments.contains("--skill-noise") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let n = flagValue("--skill-noise", default: 200)
    let trios = buildTrios(count: n, seed: UInt64(flagValue("--seed", default: 424242)))
    let baseName = stringFlag("--base") ?? "net"
    let fieldName = stringFlag("--field") ?? "net"
    func brain(_ name: String) -> (SwitchContext) -> SwitchDecision {
        name == "stay" ? { $0.mandatory ? .heuristic : .stay } : { switchNet.decide($0) }
    }
    let epsilons = [0.0, 0.1, 0.25, 0.5, 1.0]
    print("Skill noise: \(trios.count) teams, base \(baseName), field \(fieldName), ε \(epsilons)")

    final class Box { var rng: SplitMix64; init(_ s: UInt64) { rng = SplitMix64(state: s) } }

    func play(me: Int, opp: Int, side: Int, eps: Double) -> Double? {
        guard let mine = makeTrio(trios[me]), let theirs = makeTrio(trios[opp]) else { return nil }
        var battle = ThreeVThreeBattle(teamA: side == 0 ? mine : theirs, teamB: side == 0 ? theirs : mine,
                                       optimalShields: false, voluntarySwitching: true)
        battle.learnedShieldNet = shieldNet
        let base = brain(baseName), field = brain(fieldName)
        let box = Box(UInt64(me) &* 1_000_003 &+ UInt64(opp) &* 7919 &+ UInt64(side) &+ 17)
        battle.switchDecisionHook = { ctx in
            guard ctx.side == side else { return field(ctx) }
            // Always draw, so the stream stays aligned across ε levels.
            let roll = Double(box.rng.next() >> 11) / Double(1 << 53)
            let pick = box.rng.next(below: 3)
            guard roll < eps else { return base(ctx) }
            let legal = SwitchObservation.legalActions(ctx)
            guard !legal.isEmpty else { return .heuristic }
            let a = legal[pick % legal.count]
            let backups = SwitchObservation.backups(ctx)
            return a == 0 ? .stay : (a - 1 < backups.count ? .switchTo(backups[a - 1]) : .heuristic)
        }
        let r = battle.run().ratingA
        let mineRating = side == 0 ? r : 1000 - r
        return mineRating > 500 ? 1 : (mineRating == 500 ? 0.5 : 0)
    }

    var winRate = [[Double]](repeating: [Double](repeating: 0, count: n), count: epsilons.count)
    let cores = ProcessInfo.processInfo.activeProcessorCount
    for (k, eps) in epsilons.enumerated() {
        nonisolated(unsafe) var rates = [Double](repeating: 0, count: n)
        nonisolated(unsafe) let lock = NSLock()
        parallelPerform(iterations: cores * 4) { c in
            var team = c
            while team < n {
                var total = 0.0, games = 0.0
                for opp in 0..<n where opp != team {
                    for side in 0...1 {
                        if let v = play(me: team, opp: opp, side: side, eps: eps) { total += v; games += 1 }
                    }
                }
                lock.lock(); rates[team] = games > 0 ? total / games : 0; lock.unlock()
                team += cores * 4
            }
        }
        winRate[k] = rates
        print(String(format: "  ε=%.2f: mean win rate %.3f", eps, rates.reduce(0, +) / Double(n)))
    }

    func pearson(_ a: [Double], _ b: [Double]) -> Double {
        let ma = a.reduce(0, +) / Double(n), mb = b.reduce(0, +) / Double(n)
        var sab = 0.0, saa = 0.0, sbb = 0.0
        for i in 0..<n { sab += (a[i] - ma) * (b[i] - mb); saa += pow(a[i] - ma, 2); sbb += pow(b[i] - mb, 2) }
        return sab / max((saa * sbb).squareRoot(), 1e-9)
    }
    let bulk = trios.map { t in t.map { Double(pool[$0].stats.hp) * pool[$0].stats.def }.reduce(0, +) / 3 }
    let atk = trios.map { t in t.map { pool[$0].stats.atk }.reduce(0, +) / 3 }
    let last = epsilons.count - 1
    for k in 1...last {
        let drop = (0..<n).map { winRate[0][$0] - winRate[k][$0] }
        print(String(format: "  ε=%.2f: mean drop %+.3f  corr(drop,bulk) %+.2f  corr(drop,atk) %+.2f  corr(wr@ε,bulk) %+.2f",
                     epsilons[k], drop.reduce(0, +) / Double(n), pearson(drop, bulk), pearson(drop, atk),
                     pearson(winRate[k], bulk)))
    }
    if let csv = stringFlag("--csv") {
        func fast(_ id: String) -> Move? { movesById[id] }
        var lines = ["key,wr0,wr10,wr25,wr50,wr100,hp,def,atk,bulk,fastEPT,fastDPT,cheapCharge,avgCharge,shadows"]
        for i in 0..<n {
            let mons = trios[i].map { pool[$0] }
            func mean(_ f: (PoolEntry) -> Double) -> Double { mons.map(f).reduce(0, +) / 3 }
            func turns(_ m: Move) -> Double { Double(m.turns ?? max(1, m.cooldown / 500)) }
            lines.append(([trioKey(trios[i])] + winRate.map { String(format: "%.4f", $0[i]) } + [
                mean { Double($0.stats.hp) }, mean { $0.stats.def }, mean { $0.stats.atk },
                mean { Double($0.stats.hp) * $0.stats.def },
                mean { fast($0.combatant.fastMoveId).map { Double($0.energyGain) / turns($0) } ?? 0 },
                mean { fast($0.combatant.fastMoveId).map { Double($0.power) / turns($0) } ?? 0 },
                mean { Double($0.combatant.chargedMoveIds.compactMap { movesById[$0]?.energy }.min() ?? 0) },
                mean { e in Double(e.combatant.chargedMoveIds.compactMap { movesById[$0]?.energy }.reduce(0, +)) / Double(max(1, e.combatant.chargedMoveIds.count)) },
                mean { $0.combatant.shadow ? 1 : 0 },
            ].map { String(format: "%.4f", $0) }).joined(separator: ","))
        }
        try lines.joined(separator: "\n").write(toFile: csv, atomically: true, encoding: .utf8)
        print("wrote \(csv)")
    }
    let drop = (0..<n).map { winRate[0][$0] - winRate[3][$0] }
    func row(_ i: Int) -> String {
        String(format: "  drop@0.5 %+.3f | wr by ε %@ | %@", drop[i],
               (0...last).map { String(format: "%.2f", winRate[$0][i]) }.joined(separator: " "), trioKey(trios[i]))
    }
    print("\nmost robust to erratic switching (wr@0 ≥ 0.5):")
    for i in (0..<n).filter({ winRate[0][$0] >= 0.5 }).sorted(by: { drop[$0] < drop[$1] }).prefix(6) { print(row(i)) }
    print("\nmost fragile:")
    for i in (0..<n).sorted(by: { drop[$0] > drop[$1] }).prefix(6) { print(row(i)) }
    exit(0)
}

// MARK: - --switch-kinds: which KIND of voluntary switch helps or hurts?

// Each row brain plays the same teams against two fields (never-switch, full
// net). Voluntary switches are split by situation: turn-0 boundary swap,
// counterswap (opponent just switched), later boundary (escape / catch / sac).
// Faint replacements are split out too (net pick vs the built-in best-matchup).
if CommandLine.arguments.contains("--switch-kinds") {
    let ratesCarriedState = CommandLine.arguments.contains("--carried")
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let trios = buildTrios(count: flagValue("--switch-kinds", default: 120), seed: UInt64(flagValue("--seed", default: 424242)))
    let n = trios.count
    enum Kind { case turn0, counter, later }
    func kind(_ c: SwitchContext) -> Kind { c.opponentLocked ? .counter : (c.time == 0 ? .turn0 : .later) }
    /// Brain with a chosen set of voluntary kinds on net control and faint picks by net or built-in.
    func make(kinds: Set<Int>, netFaint: Bool, builtIn: Bool = false) -> (SwitchContext) -> SwitchDecision {
        return { c in
            if c.mandatory { return netFaint ? switchNet.decide(c) : .heuristic }
            let k = kind(c)
            let id = k == .turn0 ? 0 : (k == .counter ? 1 : 2)
            guard kinds.contains(id) else { return .stay }
            return builtIn ? .heuristic : switchNet.decide(c)
        }
    }
    let rows: [(String, (SwitchContext) -> SwitchDecision)] = [
        ("stay + heuristic faint", make(kinds: [], netFaint: false)),
        ("stay + net faint", make(kinds: [], netFaint: true)),
        ("net all", make(kinds: [0, 1, 2], netFaint: true)),
        ("net all, heuristic faint", make(kinds: [0, 1, 2], netFaint: false)),
        ("net turn0 only", make(kinds: [0], netFaint: true)),
        ("net counter only", make(kinds: [1], netFaint: true)),
        ("net later only", make(kinds: [2], netFaint: true)),
        ("net turn0+counter", make(kinds: [0, 1], netFaint: true)),
        ("net counter+later", make(kinds: [1, 2], netFaint: true)),
        ("built-in turn0 only", make(kinds: [0], netFaint: false, builtIn: true)),
        ("built-in counter only", make(kinds: [1], netFaint: false, builtIn: true)),
        ("built-in later only", make(kinds: [2], netFaint: false, builtIn: true)),
        ("built-in all", make(kinds: [0, 1, 2], netFaint: false, builtIn: true)),
    ]
    let fields: [(String, (SwitchContext) -> SwitchDecision)] = [rows[0], rows[2]]
    print("row win rate vs field (\(n) teams, sides alternated):")
    print("brain".padding(toLength: 28, withPad: " ", startingAt: 0) + fields.map { $0.0.padding(toLength: 26, withPad: " ", startingAt: 0) }.joined())
    for (name, brain) in rows {
        var line = name.padding(toLength: 28, withPad: " ", startingAt: 0)
        for (_, field) in fields {
            nonisolated(unsafe) var total = 0.0
            nonisolated(unsafe) var games = 0.0
            nonisolated(unsafe) let lock = NSLock()
            parallelPerform(iterations: n) { i in
                var t = 0.0, g = 0.0
                for j in 0..<n where j != i {
                    for side in 0...1 {
                        guard let mine = makeTrio(trios[i]), let theirs = makeTrio(trios[j]) else { continue }
                        var battle = ThreeVThreeBattle(teamA: side == 0 ? mine : theirs, teamB: side == 0 ? theirs : mine,
                                                       optimalShields: false, voluntarySwitching: true)
                        battle.ratesCarriedState = ratesCarriedState
                        battle.learnedShieldNet = shieldNet
                        battle.switchDecisionHook = { c in c.side == side ? brain(c) : field(c) }
                        let r = battle.run().ratingA
                        let m = side == 0 ? r : 1000 - r
                        t += m > 500 ? 1 : (m == 500 ? 0.5 : 0); g += 1
                    }
                }
                lock.lock(); total += t; games += g; lock.unlock()
            }
            line += String(format: "%.3f", total / games).padding(toLength: 26, withPad: " ", startingAt: 0)
        }
        print(line)
    }
    exit(0)
}

// MARK: - --teamrank: team rankings under heuristic vs AI play + Nash metagame

// The finder's leaderboard is only as good as the play inside the battles.
// This runs one full round robin under heuristic play and one under the full
// learned stack, compares the leaderboards, then treats the AI-play win matrix
// as a zero-sum team-selection metagame and solves it by fictitious play:
// the principled "best team" is the one with the highest win rate against the
// equilibrium meta, not the one that best farms weak teams.
if CommandLine.arguments.contains("--teamrank") {
    let switchNet = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let teamCount = flagValue("--teamrank", default: 120)
    let seed = UInt64(flagValue("--seed", default: 424242))
    let trios = buildTrios(count: teamCount, seed: seed)
    let n = trios.count
    print("Team rank: \(n) teams, \(n * (n - 1) / 2) games per config")

    func winMatrix(ai: Bool) -> [[Double]] {
        var pairs: [(Int, Int)] = []
        for i in 0..<n { for j in (i + 1)..<n { pairs.append((i, j)) } }
        let cores = ProcessInfo.processInfo.activeProcessorCount
        let chunks = cores * 4
        nonisolated(unsafe) var results = [[(Int, Int, Double)]](repeating: [], count: chunks)
        parallelPerform(iterations: chunks) { c in
            var local: [(Int, Int, Double)] = []
            var k = c
            while k < pairs.count {
                let (i, j) = pairs[k]
                k += chunks
                guard let a = makeTrio(trios[i]), let b = makeTrio(trios[j]) else { continue }
                var battle = ThreeVThreeBattle(teamA: a, teamB: b,
                                               optimalShields: false, voluntarySwitching: true)
                if ai {
                    battle.switchDecisionHook = { switchNet.decide($0) }
                    battle.learnedShieldNet = shieldNet
                }
                let r = battle.run().ratingA
                local.append((i, j, r > 500 ? 1 : (r == 500 ? 0.5 : 0)))
            }
            results[c] = local
        }
        var w = [[Double]](repeating: [Double](repeating: 0.5, count: n), count: n)
        for chunk in results {
            for (i, j, v) in chunk { w[i][j] = v; w[j][i] = 1 - v }
        }
        return w
    }

    let t0 = ContinuousClock.now
    let wH = winMatrix(ai: false)
    let tH = ContinuousClock.now - t0
    let t1 = ContinuousClock.now
    let wA = winMatrix(ai: true)
    let tA = ContinuousClock.now - t1
    func secs(_ d: Duration) -> Double {
        Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }
    print(String(format: "round robin: heuristics %.1fs, AI play %.1fs (%.1fx cost)",
                 secs(tH), secs(tA), secs(tA) / max(secs(tH), 0.001)))

    func winRates(_ w: [[Double]]) -> [Double] {
        (0..<n).map { i in (0..<n).filter { $0 != i }.reduce(0.0) { $0 + w[i][$1] } / Double(n - 1) }
    }
    let rateH = winRates(wH), rateA = winRates(wA)
    func ranks(_ scores: [Double]) -> [Int] {
        var r = [Int](repeating: 0, count: n)
        for (rank, i) in (0..<n).sorted(by: { scores[$0] > scores[$1] }).enumerated() { r[i] = rank }
        return r
    }
    let rankH = ranks(rateH), rankA = ranks(rateA)

    // Spearman rank correlation.
    let dSq = (0..<n).reduce(0.0) { $0 + pow(Double(rankH[$1] - rankA[$1]), 2) }
    let spearman = 1 - 6 * dSq / Double(n * (n * n - 1))
    print(String(format: "\nSpearman rank correlation heuristic vs AI play: %.3f", spearman))
    let topH = Set((0..<n).sorted { rateH[$0] > rateH[$1] }.prefix(10))
    let topA = Set((0..<n).sorted { rateA[$0] > rateA[$1] }.prefix(10))
    print("top-10 overlap: \(topH.intersection(topA).count)/10")

    let movers = (0..<n).sorted { abs(rankH[$0] - rankA[$0]) > abs(rankH[$1] - rankA[$1]) }.prefix(5)
    print("\nbiggest movers (heuristic rank → AI rank):")
    for i in movers {
        print(String(format: "  %@: #%d → #%d", trioKey(trios[i]), rankH[i] + 1, rankA[i] + 1))
    }

    // MARK: Nash metagame on the AI-play matrix (fictitious play, symmetric game).
    var counts = [Double](repeating: 1, count: n)
    for _ in 0..<200_000 {
        let total = counts.reduce(0, +)
        var best = 0
        var bestV = -Double.infinity
        for i in 0..<n {
            var v = 0.0
            for j in 0..<n { v += wA[i][j] * counts[j] }
            v /= total
            if v > bestV { bestV = v; best = i }
        }
        counts[best] += 1
    }
    let total = counts.reduce(0, +)
    let mix = counts.map { $0 / total }
    // Each team's win rate against the equilibrium meta — the principled ranking.
    let metaScore = (0..<n).map { i in (0..<n).reduce(0.0) { $0 + wA[i][$1] * mix[$1] } }

    print("\nequilibrium meta (support ≥ 2%):")
    for i in (0..<n).sorted(by: { mix[$0] > mix[$1] }) where mix[i] >= 0.02 {
        print(String(format: "  %5.1f%%  %@", 100 * mix[i], trioKey(trios[i])))
    }
    print("\ntop 12 teams by win rate VS THE EQUILIBRIUM META (AI play):")
    for (k, i) in (0..<n).sorted(by: { metaScore[$0] > metaScore[$1] }).prefix(12).enumerated() {
        print(String(format: "  %2d. %.3f  (raw RR: #%d)  %@", k + 1, metaScore[i], rankA[i] + 1, trioKey(trios[i])))
    }
    print("\ntop 5 by raw round-robin win rate (AI play), for contrast:")
    for (k, i) in (0..<n).sorted(by: { rateA[$0] > rateA[$1] }).prefix(5).enumerated() {
        print(String(format: "  %2d. %.3f  %@", k + 1, rateA[i], trioKey(trios[i])))
    }
    // TEAMRANK_DUMP=path: every team's raw round-robin win rate under AI play, for comparing runs.
    if let path = ProcessInfo.processInfo.environment["TEAMRANK_DUMP"] {
        try (0..<n).map { String(format: "%.4f\t%@", rateA[$0], trioKey(trios[$0])) }.joined(separator: "\n")
            .write(toFile: path, atomically: true, encoding: .utf8)
    }
    exit(0)
}

// MARK: - --duel: two switch nets head-to-head (argmax play, sides alternated)

if let dIdx = CommandLine.arguments.firstIndex(of: "--duel"),
   dIdx + 2 < CommandLine.arguments.count {
    let netX = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: CommandLine.arguments[dIdx + 1]))
    let netY = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: CommandLine.arguments[dIdx + 2]))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    let seed = UInt64(flagValue("--seed", default: 424242))
    let trios = buildTrios(count: 120, seed: seed)
    var games: [(Int, Int)] = []
    for i in 0..<trios.count {
        for j in (i + 1)..<trios.count {
            let key = "\(trioKey(trios[i])) vs \(trioKey(trios[j]))"
            if crc32(key) % 10 == 0 { games.append((i, j)) }
        }
    }
    print("Duel: \(games.count) games × 2 side assignments")

    func play(_ ti: Int, _ tj: Int, xSide: Int) -> Int? {
        guard let a = makeTrio(trios[ti]), let b = makeTrio(trios[tj]) else { return nil }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b,
                                       optimalShields: false, voluntarySwitching: true)
        battle.learnedShieldNet = shieldNet
        battle.switchDecisionHook = { ctx in
            (ctx.side == xSide ? netX : netY).decide(ctx)
        }
        let r = battle.run().ratingA
        return xSide == 0 ? r : 1000 - r
    }

    var n = 0, winsX = 0, ties = 0
    var ratingX = 0.0
    for (i, j) in games {
        for xSide in 0...1 {
            guard let r = play(i, j, xSide: xSide) else { continue }
            n += 1
            ratingX += Double(r)
            if r > 500 { winsX += 1 } else if r == 500 { ties += 1 }
        }
    }
    let d = Double(max(n, 1))
    print(String(format: "net X (%@) vs net Y (%@):", CommandLine.arguments[dIdx + 1], CommandLine.arguments[dIdx + 2]))
    print(String(format: "X win rate %5.1f%%  (ties %.1f%%)  mean rating %6.1f over %d games",
                 100 * Double(winsX) / d, 100 * Double(ties) / d, ratingX / d, n))
    exit(0)
}

// MARK: - --selfplay-batch: PPO rollouts (both sides sample from the policy)

// Plays N self-play games with STOCHASTIC switch decisions (softmax over legal
// actions) so PPO gets exploration, and writes one transition per decision:
// features, sampled action, its log-prob under the acting policy, legal mask,
// and the terminal reward (final rating from the deciding side, centered).
// Shields stay on the frozen learned net for both sides; moves stay on the DP.
if CommandLine.arguments.contains("--selfplay-batch") {
    let gameCount = flagValue("--selfplay-batch", default: 2000)
    let seed = UInt64(flagValue("--seed", default: 1))
    let outPath = stringFlag("--out") ?? "\(outDir)/selfplay_batch.jsonl"
    let net = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: switchWeightsPath))
    let shieldNet = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(outDir)/shield_policy.json"))
    // League anchor: a frozen net (e.g. EXIT r3). When set, half the games are
    // self-play and the other half pit the learner against the anchor or the
    // heuristics — pure self-play drifts into self-referential equilibria that
    // lose to everyone else (measured: 45.7% vs the anchor after 50 iters).
    let anchor: SwitchPolicyNet? = try stringFlag("--anchor").map {
        try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: $0))
    }
    // Fresh random teams every batch (seed-dependent) for coverage.
    let trios = buildTrios(count: 150, seed: 0xD1CE &+ seed)

    struct Transition: Encodable {
        let x: [Double]     // SwitchObservation features
        let a: Int          // sampled canonical action
        let lp: Double      // log π(a|x) under the acting policy
        let legal: [Int]
        let r: Double       // terminal reward: rating/1000 − 0.5 (deciding side)
    }

    let cores = ProcessInfo.processInfo.activeProcessorCount
    let chunks = cores * 4
    nonisolated(unsafe) var chunkOut = [[Transition]](repeating: [], count: chunks)

    let t0 = ContinuousClock.now
    parallelPerform(iterations: chunks) { c in
        var local: [Transition] = []
        var rng = SplitMix64(state: seed &* 0x9E37_79B9_7F4A_7C15 &+ UInt64(c))
        var g = c
        while g < gameCount {
            g += chunks
            let ti = rng.next(below: trios.count)
            var tj = rng.next(below: trios.count)
            while tj == ti { tj = rng.next(below: trios.count) }
            guard let a = makeTrio(trios[ti]), let b = makeTrio(trios[tj]) else { continue }

            // Game modes with an anchor: 0-1 self-play, 2 vs anchor, 3 vs heuristics.
            let mode = anchor != nil ? rng.next(below: 4) : 0
            let learnerSide = Int(rng.next(below: 2))

            var battle = ThreeVThreeBattle(teamA: a, teamB: b,
                                           optimalShields: false, voluntarySwitching: true)
            battle.learnedShieldNet = shieldNet
            var episode: [(x: [Double], a: Int, lp: Double, legal: [Int], side: Int)] = []
            battle.switchDecisionHook = { ctx in
                // Frozen opposition plays deterministically and is never recorded.
                if mode >= 2 && ctx.side != learnerSide {
                    return mode == 2 ? anchor!.decide(ctx) : .heuristic
                }
                let legal = SwitchObservation.legalActions(ctx)
                guard legal.count >= 2 else {
                    return legal.first.map { SwitchObservation.decision(for: $0, ctx) } ?? .heuristic
                }
                let x = SwitchObservation.capture(ctx)
                let z = net.logits(x)
                // Masked softmax + sample.
                var maxZ = -Double.infinity
                for i in legal { maxZ = max(maxZ, z[i]) }
                var probs = [Double](repeating: 0, count: legal.count)
                var sum = 0.0
                for (k, i) in legal.enumerated() { probs[k] = exp(z[i] - maxZ); sum += probs[k] }
                var u = Double(rng.next() >> 11) * (1.0 / 9007199254740992.0) * sum
                var pick = legal.count - 1
                for k in probs.indices { if u < probs[k] { pick = k; break }; u -= probs[k] }
                let action = legal[pick]
                episode.append((x, action, log(probs[pick] / sum), legal, ctx.side))
                return SwitchObservation.decision(for: action, ctx)
            }
            let result = battle.run()
            let rA = Double(result.ratingA) / 1000.0 - 0.5
            for e in episode {
                local.append(Transition(x: e.x, a: e.a, lp: e.lp, legal: e.legal,
                                        r: e.side == 0 ? rA : -rA))
            }
        }
        chunkOut[c] = local
    }

    let transitions = chunkOut.flatMap { $0 }
    let dt = ContinuousClock.now - t0
    let enc = JSONEncoder()
    var lines: [String] = []
    lines.reserveCapacity(transitions.count)
    for t in transitions { lines.append(String(data: try enc.encode(t), encoding: .utf8)!) }
    try (lines.joined(separator: "\n") + "\n")
        .write(to: URL(fileURLWithPath: outPath), atomically: true, encoding: .utf8)
    print(String(format: "selfplay: %d games → %d transitions in %.1fs → %@",
                 gameCount, transitions.count,
                 Double(dt.components.seconds) + Double(dt.components.attoseconds) / 1e18,
                 outPath))
    exit(0)
}

// MARK: - Generation (parallel, chunked like bench)

let cores = ProcessInfo.processInfo.activeProcessorCount
let chunkCount = cores * 4
nonisolated(unsafe) var chunkSamples = [[Sample]](repeating: [], count: chunkCount)

let start = ContinuousClock.now
parallelPerform(iterations: chunkCount) { c in
    var local: [Sample] = []
    var k = c
    while k < pairs.count {
        let (i, j) = pairs[k]
        let a = pool[i], b = pool[j]
        for config in shieldConfigs {
            // Teacher: the game-theoretic optimum for this matchup + config.
            guard let sol = ShieldSearch.optimal(
                a.combatant, statsA: a.stats, b.combatant, statsB: b.stats,
                movesById: movesById, shieldsA: config.a, shieldsB: config.b)
            else { continue }

            // Student data: replay under the oracle policy, logging the
            // observation at every shield opportunity that actually arises.
            guard let pa = MatchupSimulator.makeBattlePokemon(
                      a.combatant, stats: a.stats, movesById: movesById, shields: config.a),
                  let pb = MatchupSimulator.makeBattlePokemon(
                      b.combatant, stats: b.stats, movesById: movesById, shields: config.b)
            else { continue }

            let battle = Battle(pa, pb)
            battle.shieldOverride = { d, o in
                d == 0 ? sol.policyA.contains(o) : sol.policyB.contains(o)
            }
            let key = "\(a.id)|\(b.id)"
            battle.shieldDecisionObserver = { [unowned battle] d, o, move, decision in
                let x = ShieldObservation.capture(battle: battle, defenderIndex: d, opportunity: o, move: move)
                local.append(Sample(m: key, sa: config.a, sb: config.b,
                                    side: d, o: o, x: x, y: decision ? 1 : 0))
            }
            battle.simulate()
        }
        k += chunkCount
    }
    chunkSamples[c] = local
}

let samples = chunkSamples.flatMap { $0 }
let elapsed = ContinuousClock.now - start
print(String(format: "Generated %d samples in %.1fs", samples.count,
             Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18))

printBalance(samples)

// MARK: - Write JSONL + metadata

let datasetPath = "\(outDir)/shield_dataset.jsonl"
try writeJSONL(samples, to: datasetPath)

struct Meta: Encodable {
    let featureNames: [String]
    let sampleCount: Int
    let poolSize: Int
    let shieldConfigs: [[Int]]
}
let metaEncoder = JSONEncoder()
metaEncoder.outputFormatting = [.prettyPrinted, .sortedKeys]
let meta = Meta(featureNames: ShieldObservation.featureNames,
                sampleCount: samples.count,
                poolSize: pool.count,
                shieldConfigs: shieldConfigs.map { [$0.a, $0.b] })
try metaEncoder.encode(meta).write(to: URL(fileURLWithPath: "\(outDir)/shield_meta.json"))

print("Wrote \(datasetPath) and shield_meta.json")
