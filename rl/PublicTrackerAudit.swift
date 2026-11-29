import BattleCore
import Foundation

/// Passive research instrumentation. No tracker estimate influences a policy
/// until replay, timing and rollout-memory checks have passed.
final class PublicTrackerAudit {
    struct Sample: Encodable {
        let clock: Int
        let event: String
        let active: String?
        let opponents: [Opponent]
    }
    struct Opponent: Encodable {
        let name: String
        let hypotheses: [OpponentTracker.Hypothesis]
        let seenMoves: [String]
    }
    private var tracker: OpponentTracker
    private let side: Int
    private let moveNames: [String: String]
    private let speciesNames: [String: String]
    private(set) var samples: [Sample] = []

    init(side: Int) throws {
        let ranks = try JSONDecoder().decode([RankingEntry].self, from: rankData)
        let catalog = OpponentCatalog(pokemon: gm.pokemon, moves: gm.moves, rankings: ranks, cpCap: 1500)
        self.tracker = OpponentTracker(catalog: { catalog.species($0, clues: $1) })
        self.side = side
        self.moveNames = Dictionary(gm.moves.map { ($0.moveId, $0.name) }, uniquingKeysWith: { a, _ in a })
        // A screen name does not distinguish shadows; forms remain public
        // catalog priors rather than simulator stats or move assignments.
        self.speciesNames = Dictionary(gm.pokemon.map { ($0.speciesId, OpponentCatalog.screenName($0.speciesName)) },
            uniquingKeysWith: { a, _ in a })
    }

    func observe(_ observation: PublicBattleObservation) {
        let clock: Int
        let event: String
        switch observation {
        case .field(let time, let species):
            clock = time; event = "field"
            tracker.opponentIn(speciesNames[species[1 - side]] ?? species[1 - side], at: Double(time) / 1000)
        case .running(let time):
            clock = time; event = "running"
            tracker.setRunning(true, at: Double(time) / 1000)
        case .chargeStarted(let time, let actor):
            clock = time; event = actor == side ? "ownChargeStarted" : "opponentChargeStarted"
            tracker.setRunning(false, at: Double(time) / 1000)
            if actor != side { tracker.opponentThrew(at: Double(time) / 1000) }
        case .chargeResolved(let time, let actor, let move):
            clock = time; event = actor == side ? "ownChargeResolved" : "opponentChargeResolved"
            if actor != side, let active = tracker.active {
                tracker.moveBanner(user: tracker.pokemon[active].name, move: moveNames[move] ?? move, at: Double(time) / 1000)
            }
        }
        tracker.tick(at: Double(clock) / 1000)
        // Running ticks drive the clock but don't produce thousands of log rows.
        if event == "running" { return }
        samples.append(Sample(clock: clock, event: event,
            active: tracker.active.map { tracker.pokemon[$0].name },
            opponents: tracker.pokemon.indices.map { index in
                Opponent(name: tracker.pokemon[index].name,
                    hypotheses: tracker.hypotheses(for: index, at: Double(clock) / 1000),
                    seenMoves: tracker.pokemon[index].seenMoves)
            }))
    }
}
