import BattleCore
import Foundation

/// Exact best response to a fixed, state-dependent coach opponent in small
/// zero-shield 1v1s. This is neither minimax nor an optimal full-game player.
enum EndgameDiagnostic {
    struct Member: Codable { let species: String; let fast: String; let charged: [String] }
    struct Pair: Codable { let own: Member; let opponent: Member }
    struct Configuration: Codable {
        let pairs: [Pair]
        let ownHP: [Double]
        let opponentHP: [Double]
        let ownEnergy: [Int]
        let opponentEnergy: [Int]
        let maximumReplaysPerState: Int
    }
    struct Node: Codable { let path: [Int]; let legal: [Int]; let state: String }
    struct Leaf: Codable, Equatable { let path: [Int]; let score: Double; let rating: Int; let end: String }
    struct Row: Codable {
        let pair: Int; let ownHP: Double; let opponentHP: Double
        let publicOwnHP: Double; let publicOpponentHPBar: Double
        let ownEnergy: Int; let opponentEnergy: Int
        let legal: [Int]; let coachAction: Int; let coachScore: Double
        let coachRating: Int; let coachedRootScores: [Double?]
        let nodes: [Node]; let leaves: [Leaf]; let bestReplay: Leaf
        let replays: Int; let prefixChecks: Int
    }
    /// Public per-side quantities at optimal IVs with the revealed moves: what a
    /// player can compute before the battle. Damage is against the paired opponent
    /// at neutral buffs; it is emitted for features, never read back by the solver.
    struct Side: Codable {
        let maxHP: Int
        let fastDamage: Int; let fastEnergy: Int; let fastTurns: Int
        let chargedDamage: [Int]; let chargedEnergy: [Int]
        let chargedSelfAttackBuff: [Int]; let chargedOpponentDefenseBuff: [Int]
    }
    struct Mechanics: Codable { let own: Side; let opponent: Side }

    static func run() throws {
        guard let configPath = stringFlag("--endgame-protocol"), let outputPath = stringFlag("--out") else {
            throw NSError(domain: "EndgameDiagnostic", code: 1)
        }
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: URL(fileURLWithPath: configPath)))
        func make(_ member: Member) -> BattlePokemon {
            guard let species = speciesById[member.species], species.fastMoves.contains(member.fast),
                  member.charged.allSatisfy({ species.chargedMoves.contains($0) }) else {
                preconditionFailure("invalid endgame species/moves")
            }
            let combatant = MatchupSimulator.Combatant(species: species, shadow: species.isShadow,
                fastMoveId: member.fast, chargedMoveIds: member.charged)
            guard let stats = MatchupSimulator.optimalStats(for: combatant, cpCap: 1500),
                  let pokemon = MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: movesById, shields: 0) else {
                preconditionFailure("invalid endgame stats")
            }
            // These fast/charged moves are publicly known in this diagnostic.
            pool.removeAll { $0.id == member.species }
            pool.append(PoolEntry(id: member.species, combatant: combatant, stats: stats))
            return pokemon
        }
        let teams = config.pairs.map { [make($0.own), make($0.opponent)] }
        func side(_ mine: BattlePokemon, _ theirs: BattlePokemon) -> Side {
            // Reset copies so STAB and type effectiveness are initialized as in battle.
            var me = mine, them = theirs
            me.reset(opponent: theirs); them.reset(opponent: mine)
            func buff(_ move: BattleMove, _ target: String, _ index: Int) -> Int {
                move.buffTarget == target && move.buffApplyChance >= 1 ? move.buffs?[index] ?? 0 : 0
            }
            return Side(maxHP: me.stats.hp, fastDamage: DamageCalculator.damage(me, them, me.fastMove),
                        fastEnergy: me.fastMove.energyGain, fastTurns: me.fastMove.turns,
                        chargedDamage: me.chargedMoves.map { DamageCalculator.damage(me, them, $0) },
                        chargedEnergy: me.chargedMoves.map(\.energy),
                        chargedSelfAttackBuff: me.chargedMoves.map { buff($0, "self", 0) },
                        chargedOpponentDefenseBuff: me.chargedMoves.map { buff($0, "opponent", 1) })
        }
        let mechanics = teams.map { Mechanics(own: side($0[0], $0[1]), opponent: side($0[1], $0[0])) }
        let lab = try BeliefSwitchLab(catalog: pool, worlds: 1, seed: 12010201, weights: nil)
        guard let coach = lab.champion else { preconditionFailure("coach required") }
        func state(_ b: Battle) -> String {
            "\(b.turns):\(b.time):" + b.pokemon.map {
                "\($0.hp),\($0.energy),\($0.cooldown),\($0.statBuffs)"
            }.joined(separator: ";") + ":" + String(describing: b.queuedActions)
        }
        func action(_ b: Battle, _ side: Int) -> Int {
            let me = b.pokemon[side], opponent = b.pokemon[1 - side]
            let bar = (10 * Double(opponent.hp) / Double(opponent.stats.hp)).rounded() / 10
            return coach.throwAction(KnownCombatantState(me), opponent: .init(species: opponent.speciesId,
                hpBar: bar, charged: opponent.chargedMoves.map(\.moveId), knownFainted: false),
                ownShields: 0, opponentShields: 0, ownBench: [], opponentOthers: 0, lab: lab).map { $0 + 1 } ?? 0
        }
        var rows: [Row] = []
        for (pair, members) in teams.enumerated() {
            for hp in config.ownHP { for enemyHP in config.opponentHP {
                for energy in config.ownEnergy { for enemyEnergy in config.opponentEnergy {
                    var own = members[0], enemy = members[1]
                    precondition(hp > 0 && hp <= 1 && enemyHP > 0 && enemyHP <= 1)
                    precondition((0...100).contains(energy) && (0...100).contains(enemyEnergy))
                    own.startHp = max(1, Int((hp * Double(own.stats.hp)).rounded()))
                    enemy.startHp = max(1, Int((enemyHP * Double(enemy.stats.hp)).rounded()))
                    own.startEnergy = energy; enemy.startEnergy = enemyEnergy
                    var expected: [[Int]: String] = [:]
                    var prefixChecks = 0
                    var replays = 0
                    var rootCoach: Int?
                    func play(_ prefix: [Int], discover: Bool) -> (Node?, Leaf) {
                        replays += 1
                        precondition(replays <= config.maximumReplaysPerState, "exhaustive replay budget exceeded; no partial solution allowed")
                        let battle = Battle(own, enemy)
                        var position = 0
                        var first = true
                        var unresolved: Node?
                        battle.actionChooser[1] = { b, side in
                            let chosen = action(b, side)
                            return chargedAction(b, side, chosen == 0 ? nil : chosen - 1)
                        }
                        battle.actionChooser[0] = { b, side in
                            let legal = [0] + b.pokemon[side].chargedMoves.indices.filter {
                                b.pokemon[side].chargedMoves[$0].energy <= b.pokemon[side].energy
                            }.map { $0 + 1 }
                            let normal = action(b, side)
                            precondition(legal.contains(normal))
                            if first {
                                if let rootCoach { precondition(rootCoach == normal) } else { rootCoach = normal }
                            }
                            let counts = first || legal.count > 1
                            first = false
                            guard counts, unresolved == nil else { return chargedAction(b, side, normal == 0 ? nil : normal - 1) }
                            let path = Array(prefix.prefix(position))
                            if position < prefix.count {
                                precondition(legal.contains(prefix[position]))
                                if let saved = expected[path] {
                                    precondition(saved == state(b), "replayed decision state differs")
                                    prefixChecks += 1
                                }
                                let chosen = prefix[position]
                                position += 1
                                return chargedAction(b, side, chosen == 0 ? nil : chosen - 1)
                            }
                            if discover {
                                let node = Node(path: path, legal: legal, state: state(b))
                                expected[path] = node.state
                                unresolved = node
                            }
                            return chargedAction(b, side, normal == 0 ? nil : normal - 1)
                        }
                        if discover { battle.interruptCheck = { _ in unresolved != nil } }
                        battle.simulate()
                        if unresolved == nil {
                            precondition(position == prefix.count)
                            precondition(battle.pokemon.contains { $0.hp <= 0 }, "timeout is not an exact terminal solution")
                        }
                        let a = battle.pokemon[0].hp > 0, b = battle.pokemon[1].hp > 0
                        let score: Double = a && !b ? 1 : !a && b ? 0 : 0.5
                        return (unresolved, Leaf(path: prefix, score: score, rating: battle.battleRating(forIndex: 0), end: state(battle)))
                    }
                    let baseline = play([], discover: false).1
                    var frontier: [[Int]] = [[]], nodes: [Node] = [], leaves: [Leaf] = []
                    while let path = frontier.popLast() {
                        let (node, leaf) = play(path, discover: true)
                        if let node {
                            nodes.append(node)
                            frontier.append(contentsOf: node.legal.reversed().map { path + [$0] })
                        } else { leaves.append(leaf) }
                    }
                    guard let root = nodes.first(where: { $0.path.isEmpty }), let rootCoach,
                          let best = leaves.max(by: { $0.score < $1.score }) else {
                        preconditionFailure("missing complete endgame tree")
                    }
                    var coachedRootScores: [Double?] = [nil, nil, nil]
                    for choice in root.legal { coachedRootScores[choice] = play([choice], discover: false).1.score }
                    let unchanged = play([rootCoach], discover: false).1
                    precondition(unchanged.score == baseline.score && unchanged.rating == baseline.rating && unchanged.end == baseline.end)
                    let replay = play(best.path, discover: false).1
                    precondition(replay == best, "best complete script did not replay identically")
                    rows.append(Row(pair: pair, ownHP: hp, opponentHP: enemyHP,
                        publicOwnHP: Double(own.startHp) / Double(own.stats.hp),
                        publicOpponentHPBar: (10 * Double(enemy.startHp) / Double(enemy.stats.hp)).rounded() / 10,
                        ownEnergy: energy,
                        opponentEnergy: enemyEnergy, legal: root.legal, coachAction: rootCoach,
                        coachScore: baseline.score, coachRating: baseline.rating, coachedRootScores: coachedRootScores,
                        nodes: nodes, leaves: leaves, bestReplay: replay, replays: replays, prefixChecks: prefixChecks))
                } }
            } }
            print("Endgame pair \(pair + 1)/\(teams.count) complete: \(rows.count) solved states")
        }
        struct Result: Encodable { let rules: String; let config: Configuration; let mechanics: [Mechanics]; let rows: [Row] }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Result(rules: BattleRules.version, config: config, mechanics: mechanics, rows: rows))
            .write(to: URL(fileURLWithPath: outputPath), options: .withoutOverwriting)
    }
}
