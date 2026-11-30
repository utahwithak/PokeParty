//
//  MatchupScenarioSolver.swift
//  PokeParty
//
//  Solves the simulator's nine shield scenarios independently of UI state.
//

import Foundation

public nonisolated enum MatchupScenarioSolver: Sendable {
    public typealias PreparedSide = (combatant: MatchupSimulator.Combatant, stats: BattlePokemon.Stats)

    public struct Results: Sendable {
        /// Indexed [shieldsA][shieldsB], with both indices in 0...2.
        public let solutions: [[ShieldSearch.Solution]]
        public let logs: [[BattleLog]]

        public init(solutions: [[ShieldSearch.Solution]], logs: [[BattleLog]]) {
            self.solutions = solutions
            self.logs = logs
        }
    }

    /// Each scenario gets optimal shield timing and a recorded battle under
    /// those policies. Cancellation discards the incomplete grid; callers must
    /// also check cancellation before publishing a completed result.
    public static func solve(a: PreparedSide, b: PreparedSide, movesById: [String: Move]) -> Results? {
        var solutions: [[ShieldSearch.Solution]] = []
        var logs: [[BattleLog]] = []
        for shieldsA in 0...2 {
            var solutionRow: [ShieldSearch.Solution] = []
            var logRow: [BattleLog] = []
            for shieldsB in 0...2 {
                guard !Task.isCancelled,
                      let solution = ShieldSearch.optimal(
                        a.combatant, statsA: a.stats, b.combatant, statsB: b.stats,
                        movesById: movesById, shieldsA: shieldsA, shieldsB: shieldsB),
                      !Task.isCancelled,
                      let log = ShieldSearch.play(
                        a.combatant, statsA: a.stats, b.combatant, statsB: b.stats,
                        movesById: movesById, shieldsA: shieldsA, shieldsB: shieldsB,
                        policyA: solution.policyA, policyB: solution.policyB, record: true)?.log
                else { return nil }
                solutionRow.append(solution)
                logRow.append(log)
            }
            solutions.append(solutionRow)
            logs.append(logRow)
        }
        guard !Task.isCancelled else { return nil }
        return Results(solutions: solutions, logs: logs)
    }
}
