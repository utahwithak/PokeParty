import BattleCore
import Foundation

/// Bounded counterfactual experiment. Video observations motivate the hypothesis;
/// the declared grid is synthetic and never treated as reconstructed gameplay.
enum VideoTacticLab {
    struct Configuration: Codable {
        let seed: UInt64
        let ownHP: [Double]
        let ownEnergy: [Int]
        let opponentHP: [Double]
        let opponentEnergy: [Int]
        let styles: [String]
        let rosterPairs: Int
    }
    struct Row: Codable, Equatable {
        let ownHP: Double
        let ownEnergy: Int
        let opponentHP: Double
        let opponentEnergy: Int
        let style: String
        let roster: Int
        let opposingBench: [String]
        let coachAction: Int
        let scores: [Double]
        let ratings: [Int]
    }

    static func run() throws {
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf:
            URL(fileURLWithPath: stringFlag("--video-tactic-protocol")!)))
        precondition(config.rosterPairs > 0 && config.styles.allSatisfy {
            ["balanced", "pressure", "patient", "champion"].contains($0)
        })
        func make(_ id: String, _ fast: String, _ charges: [String]) -> BattlePokemon {
            let species = speciesById[id]!
            precondition(species.fastMoves.contains(fast) && charges.allSatisfy { species.chargedMoves.contains($0) })
            let combatant = MatchupSimulator.Combatant(species: species, shadow: species.isShadow,
                fastMoveId: fast, chargedMoveIds: charges)
            let stats = MatchupSimulator.optimalStats(for: combatant, cpCap: 1500)!
            // The policy's public prior must contain each visible/own species.
            if !pool.contains(where: { $0.id == id }) { pool.append(PoolEntry(id: id, combatant: combatant, stats: stats)) }
            return MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: movesById, shields: 2)!
        }
        let luna = make("lunatone", "PSYWAVE", ["WEATHER_BALL_ICE", "ROCK_SLIDE"])
        let blast = make("blastoise", "BITE", ["HYDRO_CANNON", "ICE_BEAM"])
        let shelgon = make("shelgon", "DRAGON_BREATH", ["TWISTER", "FLAMETHROWER"])
        let kecleon = make("kecleon", "SUCKER_PUNCH", ["ICE_BEAM", "FOUL_PLAY"])
        let catalog = pool
        let lab = try BeliefSwitchLab(catalog: catalog, worlds: 1, seed: config.seed, weights: nil)
        guard let coach = lab.champion else { fatalError("public coach required") }
        var rng = SplitMix64(state: config.seed)
        var rosters: [[BattlePokemon]] = []
        for _ in 0..<config.rosterPairs {
            var ids = Set(["lunatone", "blastoise", "shelgon", "kecleon"])
            var members: [BattlePokemon] = []
            while members.count < 2 {
                let entry = catalog[rng.next(below: catalog.count)]
                let base = entry.id.replacingOccurrences(of: "_shadow", with: "")
                if ids.insert(base).inserted {
                    members.append(lab.prior(.init(species: entry.id, hpBar: 1, charged: [], knownFainted: false)))
                }
            }
            rosters.append(members)
        }
        var rows: [Row] = []
        var controlChecks = 0
        for hp in config.ownHP { for energy in config.ownEnergy { for enemyHP in config.opponentHP {
            precondition((0...1).contains(hp) && hp > 0 && (0...100).contains(energy))
            precondition(luna.chargedMoves.allSatisfy { $0.energy <= energy })
            var team = [luna, blast, shelgon]
            let ownHP = [hp, 0.3, 1.0]
            for i in team.indices {
                team[i].startHp = max(1, Int((ownHP[i] * Double(team[i].stats.hp)).rounded()))
                team[i].startEnergy = i == 0 ? energy : 0
            }
            let known = team.map { p in
                KnownCombatantState(species: p.speciesId, fast: p.fastMove.moveId, charged: p.chargedMoves.map(\.moveId),
                    attack: p.stats.atk, defense: p.stats.def, maxHP: p.stats.hp,
                    hp: Double(p.startHp) / Double(p.stats.hp), energy: p.startEnergy, buffs: [0, 0], alive: true)
            }
            // No later video move revelations, opponent energy, roster or style reach the coach query.
            let seen = SwitchLabObservation.Seen(species: "kecleon", hpBar: enemyHP, charged: [], knownFainted: false)
            let observation = SwitchLabObservation(own: known, active: 0, ownShields: 2, opponentShields: 2,
                opponent: seen, history: [seen], opponentOthers: 2, mandatory: false, locked: true, clock: 60_000,
                timing: SwitchTiming(ownCooldown: 30_000, opponentCooldown: 30_000, ownFast: nil,
                    opponentFast: nil, afterChargedMove: false), trackerMemory: nil, styleMemory: nil)
            let coachAction = coach.throwAction(known[0], opponent: seen, ownShields: 2, opponentShields: 2,
                ownBench: Array(known.dropFirst()), opponentOthers: 2, lab: lab).map { $0 + 1 } ?? 0
            precondition((0...2).contains(coachAction))
            for enemyEnergy in config.opponentEnergy { for style in config.styles { for (r, bench) in rosters.enumerated() {
                precondition((0...100).contains(enemyEnergy))
                func play(_ forced: Int?) -> (Double, Int) {
                    var battle = ThreeVThreeBattle(teamA: team, teamB: [kecleon] + bench,
                        shieldsA: 2, shieldsB: 2, switchPolicy: .teamOrder, optimalShields: false, voluntarySwitching: true)
                    for i in team.indices {
                        battle.startingHpFractionA[i] = ownHP[i]
                        battle.startingEnergyA[i] = i == 0 ? energy : 0
                    }
                    battle.startingHpFractionB[0] = enemyHP
                    battle.startingEnergyB[0] = enemyEnergy
                    battle.startingTime = 60_000
                    battle.startingSwitchCooldownA = 30_000
                    battle.startingSwitchCooldownB = 30_000
                    lab.installPolicies(&battle, learner: false, history: observation, opponentStyle: style)
                    let continuation = battle.blindPlayers[0]!
                    var first = true
                    battle.blindPlayers[0] = { b, i, view in
                        guard first else { return continuation(b, i, view) }
                        first = false
                        // Execute the regular public callback even in forced runs to preserve ledger updates.
                        let normal = continuation(b, i, view)
                        let actual = normal?.type == .charged ? normal!.value + 1 : 0
                        precondition(actual == coachAction && b.pokemon[i].speciesId == "lunatone")
                        guard let forced else { return normal }
                        precondition(forced == 0 || b.pokemon[i].energy >= b.pokemon[i].chargedMoves[forced - 1].energy)
                        return chargedAction(b, i, forced == 0 ? nil : forced - 1)
                    }
                    let result = battle.run()
                    precondition(!first, "root decision was not reached")
                    return (result.winner == .teamA ? 1 : result.winner == .tie ? 0.5 : 0, result.ratingA)
                }
                let outcomes = (0...2).map { play($0) }
                // One unchanged-action replay per public state, covering every field at that state.
                if enemyEnergy == config.opponentEnergy[0] && style == config.styles[0] && r == 0 {
                    let normal = play(nil)
                    precondition(normal == outcomes[coachAction], "forced-coach control changed outcome")
                    controlChecks += 1
                }
                rows.append(Row(ownHP: hp, ownEnergy: energy, opponentHP: enemyHP, opponentEnergy: enemyEnergy,
                    style: style, roster: r, opposingBench: bench.map(\.speciesId), coachAction: coachAction,
                    scores: outcomes.map { $0.0 }, ratings: outcomes.map { $0.1 }))
            } } }
            print("Completed public state \(hp)/\(energy)/\(enemyHP); \(rows.count) matched worlds")
        } } }
        struct Result: Encodable {
            let rules: String
            let protocolConfig: Configuration
            let controlChecks: Int
            let rows: [Row]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Result(rules: BattleRules.version, protocolConfig: config, controlChecks: controlChecks, rows: rows))
            .write(to: URL(fileURLWithPath: stringFlag("--out")!), options: .withoutOverwriting)
    }
}
