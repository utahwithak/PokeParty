import BattleCore
import Foundation

/// Public-event bridge shared by passive audits and learner-only experiments.
/// The simulator's private opponent resources never enter this tracker.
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
    private var resumedTracker: OpponentTracker?
    private(set) var continuationChecks = 0
    private(set) var continuationFailure: String?
    private let side: Int
    private let moveNames: [String: String]
    private let speciesNames: [String: String]
    private let recordSamples: Bool
    private(set) var samples: [Sample] = []

    convenience init(side: Int) throws {
        let ranks = try JSONDecoder().decode([RankingEntry].self, from: rankData)
        let catalog = OpponentCatalog(pokemon: gm.pokemon, moves: gm.moves, rankings: ranks, cpCap: 1500)
        self.init(side: side, tracker: OpponentTracker(catalog: { catalog.species($0, clues: $1) }),
                  recordSamples: true, verifyContinuation: CommandLine.arguments.contains("--belief-tracker-restore-check"))
    }

    init(side: Int, tracker: OpponentTracker, recordSamples: Bool = false, verifyContinuation: Bool = false) {
        self.tracker = tracker
        self.recordSamples = recordSamples
        if verifyContinuation {
            self.resumedTracker = self.tracker
        }
        self.side = side
        self.moveNames = Dictionary(gm.moves.map { ($0.moveId, $0.name) }, uniquingKeysWith: { a, _ in a })
        // A screen name does not distinguish shadows; forms remain public
        // catalog priors rather than simulator stats or move assignments.
        self.speciesNames = Dictionary(gm.pokemon.map { ($0.speciesId, OpponentCatalog.screenName($0.speciesName)) },
            uniquingKeysWith: { a, _ in a })
    }

    func snapshot() -> OpponentTracker.Snapshot { tracker.snapshot() }

    func observe(_ observation: PublicBattleObservation) {
        let (clock, event) = apply(observation, to: &tracker)
        if var resumed = resumedTracker, continuationFailure == nil {
            _ = apply(observation, to: &resumed)
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                let uninterrupted = try encoder.encode(tracker.snapshot())
                let continued = try encoder.encode(resumed.snapshot())
                let time = Double(clock) / 1000
                guard uninterrupted == continued,
                      tracker.estimates(at: time) == resumed.estimates(at: time),
                      tracker.fastMoveRemaining(at: time) == resumed.fastMoveRemaining(at: time),
                      tracker.energyBeforeLastThrow() == resumed.energyBeforeLastThrow() else {
                    throw NSError(domain: "PublicTrackerAudit", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "tracker continuation diverged at \(clock): \(event)"])
                }
                let snapshot = try JSONDecoder().decode(OpponentTracker.Snapshot.self, from: uninterrupted)
                // Restore into a fresh environment, not a copy carrying hidden
                // observer memory. The public catalog callback is reattached.
                var fresh = OpponentTracker(catalog: tracker.catalog)
                try fresh.restore(snapshot)
                resumedTracker = fresh
                continuationChecks += 1
            } catch {
                continuationFailure = String(describing: error)
            }
        }
        // Running ticks drive the clock but don't produce thousands of log rows.
        if !recordSamples || event == "running" { return }
        samples.append(Sample(clock: clock, event: event,
            active: tracker.active.map { tracker.pokemon[$0].name },
            opponents: tracker.pokemon.indices.map { index in
                Opponent(name: tracker.pokemon[index].name,
                    hypotheses: tracker.hypotheses(for: index, at: Double(clock) / 1000),
                    seenMoves: tracker.pokemon[index].seenMoves)
            }))
    }

    private func apply(_ observation: PublicBattleObservation, to tracker: inout OpponentTracker) -> (Int, String) {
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
        return (clock, event)
    }
}
