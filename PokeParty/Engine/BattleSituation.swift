//
//  BattleSituation.swift
//  PokeParty
//
//  Values passed from battle observation to decision making. Keep these independent
//  of screen readers, tracker implementations, and the code that schedules advice.
//

import Foundation

/// What a shield or throw decision knows about the battle.
nonisolated struct BattleSituation: Codable, Sendable {
    var opponent: String
    /// The opponent's species with its form, as the opponent model resolved it ("Kyurem (White)" for "Kyurem").
    var opponentForm: String?
    /// For a shield: the most the opponent could have had before this throw. For a throw: their
    /// expected energy now. Nil: not tracked.
    var opponentEnergy: Double?
    /// The lower count of their energy now (the upper one runs high: it adds the move in flight at every pause).
    var opponentEnergyLow: Double?
    /// Seconds left in their current fast move (assumed phase; nil: not running / unknown).
    var opponentCooldown: TimeInterval?
    /// How long their Pokémon on the field has been in (nil: unknown).
    var opponentInFor: TimeInterval?
    /// Seconds until they can switch by choice again (0: they can now; `TempoTracker`).
    var opponentSwitchIn: TimeInterval = 0
    /// Seconds until we can switch by choice again (0: we can now; `SwitchTracker.switchReadyIn`).
    var mySwitchIn: TimeInterval = 0
    /// How long a charged move of ours has been ready (nil: none is).
    var myReadyFor: TimeInterval?
    /// Our energy (at least each ready move's cost) and the moves that are ready, by name.
    var myEnergy: Double?
    var myReady: [String] = []
    /// Their believed fast move, and the charged moves seen from them this battle.
    var opponentFastMove: String?
    var opponentSeenMoves: [String]
    /// Whether their fast move is known rather than guessed: a hit of it matched on our HP bar, or the tracker
    /// all but sure (one picked by hand). Nil: not tracked (taken as known). False holds voluntary switches
    /// (`BattleAdvisor.switchAdvice`).
    var opponentFastMoveSeen: Bool?
    /// The fast moves they may still have, most likely first (the guess behind `opponentFastMove`).
    var opponentFastCandidates: [String]?
    /// Our Pokémon, by name and by the charged moves on its buttons (nicknames hide the species).
    var myName: String?
    var myMoves: [String]
    var myShields: Int?
    var opponentShields: Int?
    /// HP as a share of the bar (nil: not read).
    var myHP: Double?
    var opponentHP: Double?

    // The rest of both teams, for 3v3 rollouts.
    /// Our party by party index (names as read; nil: not known), which have fainted, and the bench's
    /// HP from the switch cards by party index.
    var myRoster: [String?] = []
    var myFainted: Set<Int> = []
    /// How far ahead a throw call looks (`actionLag`): our fast moves that land before the tap does count.
    var lookAhead: TimeInterval = 0
    /// Our Pokémon left as the header shows it (nil: not read). Counts a faint the roster couldn't place.
    var myAlive: Int?
    /// Each side down to its last Pokémon (a 1v1 from here). By the header's count or the roster's faints:
    /// live 2026-11-24 a faint was missed by the roster while the header said 1 left.
    var isLastVsLast: Bool {
        (myAlive == 1 || myFainted.count >= 2) && opponentAlive == 1
    }
    /// Search as soon as every surviving opponent has been revealed, including a known 3v3.
    /// The advisor separately checks that the tracked HP / energy needed to build it are available.
    var hasKnownRemainingTeam: Bool {
        guard let alive = opponentAlive, alive > 0 else { return false }
        return alive == 1 || opponents.filter { !$0.fainted && ($0.hp.map { $0 >= 0.02 } ?? true) }.count == alive
    }
    var myBenchHP: [Int: Double] = [:]
    /// Energy banked per Pokémon, each known by its charged moves (`EnergyTracker.energies`).
    var myEnergies: [BattleEnergyState] = []
    /// Opponents revealed so far, in order, and how many they have left.
    var opponents: [BattleOpponentState] = []
    var opponentActive: Int?
    var opponentAlive: Int?
    /// The HUD's opponents (Opponent Check), for their exact movesets.
    var knownOpponents: [BattleKnownOpponent] = []
    /// The forced-switch prompt's options (names as read): exactly who's left to pick from.
    var promptOptions: [String] = []
    /// Their Pokémon on the field holds prey (Cramorant): true Arrokuda, false Pikachu, nil none.
    var opponentPrey: Bool?
    /// Seconds since "GO", and how many charged moves they've thrown at us before this one (for the shield net).
    var battleElapsed: TimeInterval?
    var shieldOpportunity = 0
    /// What the battle has shown so far, for the learned battle net's memory of the opponent's play
    /// (`BattleAdvisor.netCall`). Nil in recordings made before it.
    var publicEvents: [BattlePublicEvent]?
}

/// A public battle event, timed in seconds since "GO" (`PublicBattleNet.Style` replays them).
nonisolated enum BattlePublicEvent: Codable, Sendable, Equatable {
    /// Their Pokémon on the field as shown, its HP share and their shields (nil: not read).
    case visible(t: TimeInterval, opponent: String, hp: Double?, shields: Int?)
    /// Fast moves under way again (our buttons back).
    case running(t: TimeInterval)
    /// A charged move began: ours (its banner, or their shield used first) or theirs (the shield prompt).
    case chargeStarted(t: TimeInterval, ours: Bool)
    /// Their charged move's name, from its banner.
    case chargeResolved(t: TimeInterval, move: String)
}

/// A named value rather than a tuple so observed bench energy survives recording and replay.
nonisolated struct BattleEnergyState: Codable, Sendable {
    var moves: [String]
    var energy: Double
}

/// A trace records beliefs at decision time, never a reconstructed hidden opponent state.
/// Attempts and successful transport delivery are distinct from the game accepting an action.
nonisolated struct BattleDecisionFrame: Codable, Sendable {
    enum Source: String, Codable, Sendable {
        case observation, inputAttempt, inputDelivered, inputFailed
    }

    struct Action: Codable, Sendable, Equatable {
        enum Kind: String, Codable, Sendable {
            case fastMove, charge, shield, pick, switchTo
        }

        var kind: Kind
        var slot: Int?
        var name: String?
        var shield: Bool?
        var undercharge: Bool?
    }

    var schemaVersion = 1
    var battleNumber: Int
    /// Seconds on the recording clock, shared with frames.jsonl and clicks.jsonl.
    var t: TimeInterval
    var source: Source
    var state: BattleSituation
    var action: Action?
    /// Present on an observation of the result screen; absent means unknown.
    var outcome: String?
    /// Transport completion latency; t and state remain those from the original decision.
    var inputCompletedAfter: TimeInterval?
}

/// An opponent as the HUD's Opponent Check has it (picked, detected, or guessed from the rankings).
nonisolated struct BattleKnownOpponent: Codable, Sendable, Equatable {
    var speciesId: String
    var speciesName: String
    var fastMoveId: String
    var fastMoveName: String?
    /// The fast move was picked by hand: trusted over the opponent model's inference.
    var fastConfirmed: Bool
    var chargedMoveIds: [String]
    var shadow: Bool
}

/// One revealed opponent as the trackers see it.
nonisolated struct BattleOpponentState: Codable, Sendable, Equatable {
    var name: String
    /// Expected energy now, believed fast move, charged moves seen, last HP seen (nil: assume full).
    var energy: Double
    var fastMove: String?
    var seenMoves: [String]
    var hp: Double?
    /// The species with its form, when the opponent model resolved one (see `BattleSituation.opponentForm`).
    var form: String? = nil
    /// Seen to faint (the header's count dropped while it was out, or just after it went).
    var fainted = false
    /// The lower count of its energy (see `BattleSituation.opponentEnergyLow`).
    var energyLow: Double? = nil
}

/// One alternative a decision weighed and its score, for the recording's calls.jsonl. Scores compare only
/// within one call (a rollout's blended score, a net's logit, a sim rating); higher is better for that option.
nonisolated struct BattleOption: Codable, Sendable, Equatable {
    var label: String
    var score: Double
    /// How likely the situation it answers is (a shield call's incoming move), when the call weighs odds.
    var odds: Double? = nil
}

/// Which rule or model made a call and what it weighed, so a recording can be diagnosed afterwards.
nonisolated protocol BattleAdviceTrace {
    /// The rule or model that made the call ("shield-net", "rollout", "endgame-solver", …).
    var decider: String? { get set }
    var options: [BattleOption] { get set }
}

nonisolated extension BattleAdviceTrace {
    /// This advice, marked as made by `decider` after weighing `options`.
    func by(_ decider: String, _ options: [BattleOption] = []) -> Self {
        var copy = self
        copy.decider = decider
        copy.options = options
        return copy
    }
}

nonisolated struct BattleShieldAdvice: Equatable, Sendable, BattleAdviceTrace {
    let shield: Bool
    let reason: String
    var decider: String? = nil
    var options: [BattleOption] = []
}

/// A voluntary-switch decision: the Pokémon to switch to (species name), or nil to stay, and why.
nonisolated struct BattleSwitchAdvice: Equatable, Sendable, BattleAdviceTrace {
    let switchTo: String?
    let reason: String
    var decider: String? = nil
    var options: [BattleOption] = []
}

/// A throw decision: the move to throw now, or nil to hold (keep fast-moving), and why.
nonisolated struct BattleThrowAdvice: Equatable, Sendable, BattleAdviceTrace {
    let move: String?
    let reason: String
    /// The move knocks them out even undercharged: stop the minigame at the first rating (NICE!), and
    /// get back to fast moves (energy for the next one) sooner.
    let undercharge: Bool
    var decider: String?
    var options: [BattleOption]

    init(move: String?, reason: String, undercharge: Bool = false, decider: String? = nil, options: [BattleOption] = []) {
        self.move = move
        self.reason = reason
        self.undercharge = undercharge
        self.decider = decider
        self.options = options
    }
}
