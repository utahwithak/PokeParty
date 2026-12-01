//
//  ThreeVThreeBattle.swift
//  PokeParty
//
//  Milestone 2 of the 3v3 work (see docs/TeamBuilder-Plan.md §4). A true team
//  battle between two full teams, built on top of the existing 1v1 `Battle`
//  engine: it runs consecutive 1v1 segments and carries each Pokémon's HP,
//  energy, shields and stat buffs across faints, sharing one 240s clock.
//
//  Scope (M2 base + M8.3 switching refinements):
//   - Leads are specified by the caller (the finder will enumerate lead combos).
//   - Shields are a per-team pool (default 2) shared across a team's Pokémon.
//   - Switching on faint picks the next in team order or the best matchup.
//   - With `voluntarySwitching`: turn-0 safe swaps, counterswaps punishing a
//     switch-locked opponent, mid-segment escapes from a losing matchup the
//     moment the switch timer allows (via `Battle.interruptCheck`), catch swaps
//     that answer an expected super-effective charged move with a resist, and
//     sac swaps that spend a nearly-fainted mon as one more shield.
//   - Each segment plays out as an optimal 1v1 via the existing `ActionLogic` AI.
//

import Foundation

/// The outcome of a 3v3 team battle, from Team A's perspective where noted.
public nonisolated struct TeamBattleResult: Hashable, Sendable {
    public enum Winner: Hashable, Sendable { case teamA, teamB, tie }

    public let winner: Winner
    /// Pokémon still standing on each team at the end.
    public let survivorsA: Int
    public let survivorsB: Int
    /// Total remaining HP as a fraction of max, summed over surviving Pokémon
    /// (0…teamSize). A rough "how much did the winner have left" measure.
    public let hpRemainingA: Double
    public let hpRemainingB: Double
    /// Shields left in each team's pool.
    public let shieldsA: Int
    public let shieldsB: Int
    /// Resource margin from A's perspective, 0…1000 (500 = even).
    public let ratingA: Int
    /// True if the battle hit the 240s limit with both teams still alive.
    public let timedOut: Bool
    /// The order Pokémon entered the field (team indices), for a simple timeline.
    public let entrancesA: [Int]
    public let entrancesB: [Int]

    public init(
        winner: Winner,
        survivorsA: Int,
        survivorsB: Int,
        hpRemainingA: Double,
        hpRemainingB: Double,
        shieldsA: Int,
        shieldsB: Int,
        ratingA: Int,
        timedOut: Bool,
        entrancesA: [Int],
        entrancesB: [Int]
    ) {
        self.winner = winner
        self.survivorsA = survivorsA
        self.survivorsB = survivorsB
        self.hpRemainingA = hpRemainingA
        self.hpRemainingB = hpRemainingB
        self.shieldsA = shieldsA
        self.shieldsB = shieldsB
        self.ratingA = ratingA
        self.timedOut = timedOut
        self.entrancesA = entrancesA
        self.entrancesB = entrancesB
    }
}

/// A recorded 3v3 battle: one `BattleLog` per 1v1 segment (with the team indices
/// that were active) plus the overall result (plan M7.4).
public nonisolated struct TeamBattleLog: Sendable, Hashable {
    public struct Segment: Sendable, Hashable {
        public let indexA: Int          // team A Pokémon active this segment
        public let indexB: Int          // team B Pokémon active this segment
        public let log: BattleLog
        /// Shield-scenario distribution for this segment (when optimal shields were used).
        public let shieldScenario: ShieldSearch.Solution?
        /// Side (0 = team A, 1 = team B) that voluntarily switched into this segment, if any. Faint-forced
        /// replacements leave this nil (they're free).
        public let voluntarySwitchSide: Int?
        /// Turns `voluntarySwitchSide`'s new Pokémon waited before it could act: 1 for a quick swap, 0 for a
        /// swap at the end of a charged move (free), plus any turns its predecessor's fast move still had to run.
        public let switchLostTurns: Int

        public init(
            indexA: Int,
            indexB: Int,
            log: BattleLog,
            shieldScenario: ShieldSearch.Solution?,
            voluntarySwitchSide: Int?,
            switchLostTurns: Int
        ) {
            self.indexA = indexA
            self.indexB = indexB
            self.log = log
            self.shieldScenario = shieldScenario
            self.voluntarySwitchSide = voluntarySwitchSide
            self.switchLostTurns = switchLostTurns
        }
    }
    public let segments: [Segment]
    public let result: TeamBattleResult

    public init(segments: [Segment], result: TeamBattleResult) {
        self.segments = segments
        self.result = result
    }
}

public nonisolated struct ThreeVThreeBattle {
    /// How a team picks its next Pokémon after one faints.
    public enum SwitchPolicy: Sendable {
        /// Next non-fainted Pokémon in team order (cheap, deterministic).
        case teamOrder
        /// The alive teammate that scores best in a quick 1v1 against the
        /// opponent's current state (more realistic; runs throwaway sims).
        case bestMatchup
    }

    public var teamA: [BattlePokemon]
    public var teamB: [BattlePokemon]
    public var leadA: Int
    public var leadB: Int
    public var shieldsA: Int
    public var shieldsB: Int
    public var switchPolicy: SwitchPolicy
    /// Search the optimal shield play for each 1v1 segment (both sides) instead of
    /// the engine's greedy default. Information-legitimate — shields are decided for
    /// the currently-revealed matchup only.
    public var optimalShields: Bool
    /// Learned shield policy (RL milestone 1) used when `optimalShields` is off:
    /// a middle tier between the greedy heuristic and the (slow) ShieldSearch.
    /// Also drives the throwaway switch-decision sims so both layers agree.
    public var learnedShieldNet: ShieldPolicyNet?
    /// Which sides `learnedShieldNet` shields for in the real segment battles
    /// (0 = team A, 1 = team B). Both by default; evaluation harnesses restrict
    /// it to one side so improvements can be attributed fairly.
    public var learnedShieldSides: Set<Int> = [0, 1]
    /// Sees every shield decision in the real segment battles (side, `ShieldObservation` features, its 3v3
    /// context) and may force it (nil: the usual brain decides). For labelling shield decisions by playing the
    /// rest of the 3v3 out both ways (rl/ `--shield3-gen`).
    public var shieldDecisionHook: ((Int, [Double], [Double]) -> Bool?)?
    /// Public-information alternative: does not expose the identity or damage of the incoming move.
    public var publicShieldDecisionHook: ((PublicShieldPrompt) -> Bool)?
    /// Sides (0 = team A, 1 = team B) that shield every charged move while they
    /// have a shield — a novice's play. Takes precedence over every other shield
    /// brain for that side; the other side is unaffected. Used by skill-tier
    /// experiments; empty (perfect-ish play) by default.
    public var alwaysShieldSides: Set<Int> = []

    /// RL milestone 2: external switch policy, consulted at every switch
    /// decision point (boundary voluntary switch, counterswap, and faint
    /// replacement) before the built-in heuristics. Return `.heuristic` to
    /// fall through; invalid targets also fall through.
    public var switchDecisionHook: ((SwitchContext) -> SwitchDecision)?
    /// Visible field identities and charge timing/banners for public trackers.
    public var publicObservationHook: ((PublicBattleObservation) -> Void)?
    /// Allow reactive, revealed-info-only voluntary switching at segment boundaries
    /// (turn-0 safe-swap, counter-switch when the opponent reveals a new mon, a
    /// counterswap punishing an opponent locked by its own voluntary switch, catch
    /// swaps onto a resist when the opponent has banked energy for a super-effective
    /// charged move, and sac swaps that use a nearly-fainted mon as an extra shield).
    /// The switch timer prevents thrashing. Off by default (M8.3).
    public var voluntarySwitching: Bool
    /// Farming: when a voluntary escape from a losing matchup is available but the
    /// opponent can't hurt us yet (no charged move affordable, only light fast-move
    /// chip), stay in and throw only fast moves for a short window to bank energy —
    /// and let the opponent's switch timer drain — before reassessing. The immediate
    /// escape stays the fallback: the window ends the moment the opponent could throw.
    /// Requires `voluntarySwitching`. Off by default.
    public var farming: Bool = false
    /// Optional veto/confirm seam for farm-vs-switch (e.g. a learned model): given
    /// the switch context and the proposed window (ms), return true to farm, false
    /// to switch immediately. Nil = the built-in safety gate alone decides.
    public var farmDecisionHook: ((SwitchContext, Int) -> Bool)?

    /// Blind play (rl/): per side (0 = A, 1 = B), a player that chooses throws from what the screen would show —
    /// the opponent as believed (`BlindView`) — in place of the engine's all-seeing `ActionLogic`. Return nil for
    /// a fast move. Nil: the engine. Shields and switches are decided as usual (the learned nets use revealed info).
    public var blindPlayers: [((Battle, Int, BlindView) -> TimelineAction?)?] = [nil, nil]
    /// The believed charged moves of an opponent: the ones it has thrown (ids, in order) filled in as a player would
    /// guess the rest (the meta's moveset). Nil: the thrown ones plus its real others (moves not hidden).
    public var blindMoveGuess: ((BattlePokemon, [String]) -> [BattleMove])?
    /// Error in a blind player's opponent-energy estimate: added to the true energy (the live tracker's upper
    /// count runs ~+25 on recordings). 0: exact.
    public var blindEnergyBias = 0

    /// Starting HP as a fraction of max (0…1), by team index, for Pokémon whose
    /// health is known going in — the live coach reads it off the HP bars. Any
    /// Pokémon not listed starts at full HP.
    public var startingHpFractionA: [Int: Double] = [:]
    public var startingHpFractionB: [Int: Double] = [:]
    /// Energy (0…100) each Pokémon starts with, by team index — what a live battle has banked on
    /// them, the active one's and benched ones' alike (energy stays while benched). Unlisted start at 0.
    public var startingEnergyA: [Int: Int] = [:]
    public var startingEnergyB: [Int: Int] = [:]
    /// Stat stages ([attack, defence], −4…4) each Pokémon starts with, by team index — a live battle's
    /// boosts (Power-Up Punch) or drops. Unlisted start at [0, 0].
    public var startingStatBuffsA: [Int: [Int]] = [:]
    public var startingStatBuffsB: [Int: [Int]] = [:]

    /// Team A begins with its switch timer already running, so it can't swap out
    /// of `leadA` at turn 0. The live coach sets it: its "stay" option means
    /// *fight on with this Pokémon* (not "stay, then swap out for free"), and a
    /// "switch" option has just paid for its swap. Off by default, which lets the
    /// finder's leads make a turn-0 safe swap.
    public var teamASwitchLockedAtStart = false
    /// Remaining cooldowns when resuming a live battle (ms). Nil keeps the simulation's normal start.
    public var startingSwitchCooldownA: Int?
    public var startingSwitchCooldownB: Int?
    /// Team A's lead is coming in on a quick swap (a coach weighing "switch now"): it loses the swap's turn
    /// before it can act (`quickSwapTurns`), while team B's active carries on.
    public var teamASwappingIn = false

    /// Resume a research rollout on the original shared clock (zero preserves normal battles).
    public var startingTime = 0
    public var startingPendingFastA: PendingFastTiming?
    public var startingPendingFastB: PendingFastTiming?
    public var startingPendingChargedA: Int?
    public var startingPendingChargedB: Int?
    public var startingAfterChargedMove = false

    /// Turns farming on, driven by the learned farm-vs-switch policy. A no-op when
    /// `net` is nil: ungated farming (every safe window) measured as a wash in
    /// rl `--farm-eval`, so farming is only worth enabling with the policy picking
    /// the moments. Has no effect unless `voluntarySwitching` is also on.
    public mutating func applyFarmNet(_ net: FarmPolicyNet?) {
        guard let net else { return }
        farming = true
        farmDecisionHook = { ctx, window in net.shouldFarm(ctx, window: window) }
    }

    /// EXPERIMENT: rate backups from their carried HP/energy/buffs instead of
    /// pretending every switch-in arrives fresh (full HP, no energy).
    /// Per simulation, so concurrent battles can use different rating policies.
    public var ratesCarriedState = false

    private let battleTimeLimit = 240_000
    /// Longest single farm window (battle-ms); the boundary re-evaluates afterwards.
    private static let maxFarmMs = 10_000
    /// Max share of the farmer's current HP the opponent's fast moves may chip away
    /// over a farm window — past that it isn't "free" energy any more.
    private static let farmDamageBudget = 0.2
    /// A farm window must fit at least this many of our fast moves…
    private static let minFarmFastMoves = 3
    /// …and bank at least this much energy (after the 100 cap) to be worth it.
    private static let minFarmEnergyGain = 15
    /// Farming is considered up to this matchup rating — i.e. neutral (500) and a
    /// little better, not just losing ones — since a neutral mon often still wants
    /// to bank energy before a switch lands.
    private static let farmMaxRating = 575
    private static let switchTimerMs = BattleRules.switchCooldownMilliseconds
    /// A backup must beat the current active by at least this rating to be worth a
    /// voluntary switch (hysteresis to avoid marginal flip-flopping).
    private static let switchHysteresis = 75
    /// A counter-switch (into an opponent that just switched and is now locked) must
    /// reach at least this rating: it spends our own switch clock even though the
    /// target can't escape, so only a dominant answer is worth it.
    private static let counterSwitchDominance = 650
    /// What a voluntary switch costs, per the 2026 battle system (pokemongo.com/news/pvp-updates2026): a quick
    /// swap costs one turn; a swap at the end of a charged move's sequence and a forced swap after a faint cost
    /// none. Damage and energy land at the end of a fast move's last turn, and swaps resolve first — so a fast
    /// move already under way finishes on whoever is in by then (its energy to its user), and a side can't swap
    /// in the middle of its own fast move. The side staying in gets no free moves beyond that lost turn.
    public static let quickSwapTurns = 1
    /// A catch swap must bring in a backup that beats this rating — dodging one
    /// super-effective move isn't worth 30s locked into a losing matchup.
    private static let catchMinRating = 475
    /// A backup at or below this fraction of its max HP counts as sac material
    /// (worth spending as a pseudo-shield).
    private static let sacMaxHpFraction = 0.25
    /// A sac swap needs the expected charged move to threaten at least this fraction
    /// of the active mon's remaining HP — smaller hits aren't worth a switch clock.
    private static let sacDangerFraction = 0.5

    public init(teamA: [BattlePokemon], teamB: [BattlePokemon],
         leadA: Int = 0, leadB: Int = 0, shieldsA: Int = 2, shieldsB: Int = 2,
         switchPolicy: SwitchPolicy = .bestMatchup, optimalShields: Bool = true,
         voluntarySwitching: Bool = false, learnedShieldNet: ShieldPolicyNet? = nil) {
        self.teamA = teamA
        self.teamB = teamB
        self.leadA = leadA
        self.leadB = leadB
        self.shieldsA = shieldsA
        self.shieldsB = shieldsB
        self.switchPolicy = switchPolicy
        self.optimalShields = optimalShields
        self.voluntarySwitching = voluntarySwitching
        self.learnedShieldNet = learnedShieldNet
    }

    /// Wires the blind players into a segment's battle: both see each charged move thrown (the ledger), and each
    /// blind side decides against its belief of the opponent.
    private func installBlindPlayers(_ battle: Battle, active: [Int], ledger: BlindLedger, othersAlive: [Int], ownBenches: [[BattlePokemon]]) {
        battle.moveObserver = { [unowned ledger] side, move in
            guard move.energy > 0 else { return }
            ledger.saw(move.moveId, side: side, member: active[side])
        }
        let guess = blindMoveGuess, bias = blindEnergyBias
        for side in 0..<2 {
            guard let player = blindPlayers[side] else { continue }
            let other = 1 - side
            let bench = ownBenches[side]
            battle.actionChooser[side] = { [unowned ledger] b, i in
                // Nothing affordable: a fast move is the only action (a charged one would be refused).
                guard b.pokemon[i].chargedMoves.contains(where: { $0.energy <= b.pokemon[i].energy }) else { return nil }
                let truth = b.pokemon[other]
                let seen = ledger.seen(side: other, member: active[other])
                var belief = truth
                if let guess {
                    belief.chargedMoves = guess(truth, seen)
                } else {
                    belief.chargedMoves = seen.compactMap { id in truth.chargedMoves.first { $0.moveId == id } }
                        + truth.chargedMoves.filter { !seen.contains($0.moveId) }
                }
                belief.energy = min(max(truth.energy + bias, 0), 100)
                belief.refreshMoves(opponent: b.pokemon[i])
                return player(b, i, BlindView(opponent: belief, opponentSeenMoves: seen,
                                              opponentsRevealed: ledger.revealed(side: other, current: active[other]),
                                              myOthersAlive: othersAlive[side], opponentOthersAlive: othersAlive[other], ownBench: bench))
            }
        }
    }

    public func run() -> TeamBattleResult {
        var copy = self
        return copy.simulateCore(record: false).result
    }

    public func runRecorded() -> TeamBattleLog {
        var copy = self
        let out = copy.simulateCore(record: true)
        return TeamBattleLog(segments: out.segments, result: out.result)
    }

    private mutating func simulateCore(record: Bool) -> (result: TeamBattleResult, segments: [TeamBattleLog.Segment]) {
        var segments: [TeamBattleLog.Segment] = []
        // Every Pokémon starts fresh; the loop updates start* to carry state.
        for i in teamA.indices {
            teamA[i].startHp = 0; teamA[i].startEnergy = 0
            teamA[i].startStatBuffs = [0, 0]; teamA[i].startDisguiseConsumed = false
            teamA[i].startGulpMissileForm = .none; teamA[i].startFormShifted = false
        }
        for i in teamB.indices {
            teamB[i].startHp = 0; teamB[i].startEnergy = 0
            teamB[i].startStatBuffs = [0, 0]; teamB[i].startDisguiseConsumed = false
            teamB[i].startGulpMissileForm = .none; teamB[i].startFormShifted = false
        }
        for (i, fraction) in startingHpFractionA where teamA.indices.contains(i) {
            teamA[i].startHp = max(1, Int((min(max(fraction, 0), 1) * Double(teamA[i].stats.hp)).rounded()))
        }
        for (i, fraction) in startingHpFractionB where teamB.indices.contains(i) {
            teamB[i].startHp = max(1, Int((min(max(fraction, 0), 1) * Double(teamB[i].stats.hp)).rounded()))
        }
        for (i, energy) in startingEnergyA where teamA.indices.contains(i) { teamA[i].startEnergy = min(max(energy, 0), 100) }
        for (i, energy) in startingEnergyB where teamB.indices.contains(i) { teamB[i].startEnergy = min(max(energy, 0), 100) }
        for (i, buffs) in startingStatBuffsA where teamA.indices.contains(i) && buffs.count == 2 { teamA[i].startStatBuffs = buffs }
        for (i, buffs) in startingStatBuffsB where teamB.indices.contains(i) && buffs.count == 2 { teamB[i].startStatBuffs = buffs }

        var teamAShields = shieldsA
        var teamBShields = shieldsB
        var faintedA = Set<Int>()
        var faintedB = Set<Int>()
        var activeA = min(max(leadA, 0), teamA.count - 1)
        var activeB = min(max(leadB, 0), teamB.count - 1)
        var entrancesA = [activeA]
        var entrancesB = [activeB]
        var globalTime = max(0, startingTime)
        var timedOut = false
        // Time of each side's last voluntary switch (for the switch timer). Start
        // off-cooldown so a turn-0 safe-swap is allowed.
        var lastSwitchA = startingSwitchCooldownA.map { globalTime + max(0, $0) - Self.switchTimerMs }
            ?? (teamASwitchLockedAtStart ? globalTime : globalTime - Self.switchTimerMs)
        var lastSwitchB = startingSwitchCooldownB.map { globalTime + max(0, $0) - Self.switchTimerMs }
            ?? globalTime - Self.switchTimerMs

        // Safety bound: at most (all Pokémon faint) + 1 faint-ended segments, plus —
        // with voluntary switching — one interrupt-ended segment per switch-timer
        // window per side, plus the energy-triggered (catch/sac) interrupts. Each of
        // those needs the opponent to re-bank a charged move's cost, so they're
        // bounded by total energy income over the clock; the /1500 term covers it.
        let maxSegments = teamA.count + teamB.count + 1
            + (voluntarySwitching ? 2 * (battleTimeLimit / Self.switchTimerMs) + battleTimeLimit / 1500 : 0)
            // Each farm window lasts at least `minFarmFastMoves` fast moves (≥ 1.5s).
            + (voluntarySwitching && farming ? 2 * battleTimeLimit / (Self.minFarmFastMoves * 500) : 0)
        var segment = 0
        let ledger = BlindLedger()
        // Each side's fast move under way when the last segment stopped short of a faint (an interrupt), and
        // whether that stop came right after a charged move (a swap then is free).
        var carried: [(elapsedTurns: Int, cooldown: Int)?] = [startingPendingFastA, startingPendingFastB].map {
            $0.map { (elapsedTurns: $0.elapsedTurns, cooldown: $0.cooldown) }
        }
        var afterChargedMove = startingAfterChargedMove
        var carriedCharged = [startingPendingChargedA, startingPendingChargedB]
        var pendingSwitches: [Int?] = [nil, nil]
        var lastSwitchQuery = [-1, -1]

        func timing(_ side: Int, switchedA: Bool = false, switchedB: Bool = false) -> SwitchTiming {
            let pending = carried.enumerated().map { i, value -> PendingFastTiming? in
                guard !(i == 0 ? switchedA : switchedB), let value else { return nil }
                return PendingFastTiming(elapsedTurns: value.elapsedTurns, cooldown: value.cooldown)
            }
            let cooldowns = [max(0, lastSwitchA + Self.switchTimerMs - globalTime),
                             max(0, lastSwitchB + Self.switchTimerMs - globalTime)]
            return SwitchTiming(ownCooldown: cooldowns[side], opponentCooldown: cooldowns[1 - side],
                ownFast: pending[side], opponentFast: pending[1 - side], afterChargedMove: afterChargedMove)
        }

        while segment < maxSegments && globalTime <= battleTimeLimit {
            segment += 1

            // Which side (if any) voluntarily switched into this segment, and the
            // tempo cost it paid (see the "Tempo cost" block below) — carried through
            // to the recorded segment so the UI can show the turn's cost.
            var voluntarySwitchSide: Int?
            var switchLostTurns = 0
            var switchedA = false, switchedB = false
            // End time (battle-ms) of a farm window per side; 0 = not farming.
            var farmEndA = 0
            var farmEndB = 0

            // Voluntary switching at the boundary (turn-0 safe-swap + counter-switch
            // vs the revealed opponent). Both sides decide simultaneously from the
            // current on-field mons; the switch timer prevents thrashing.
            if voluntarySwitching {
                let aCanSwitch = globalTime - lastSwitchA >= Self.switchTimerMs && carried[0] == nil && carriedCharged[0] == nil
                let bCanSwitch = globalTime - lastSwitchB >= Self.switchTimerMs && carried[1] == nil && carriedCharged[1] == nil
                var aTarget = pendingSwitches[0] ?? (aCanSwitch && lastSwitchQuery[0] != globalTime ? resolvedSwitchTarget(
                    side: 0, team: teamA, fainted: faintedA, active: activeA,
                    opponent: teamB[activeB], teamShields: teamAShields, opponentShields: teamBShields,
                    time: globalTime, opponentLocked: false, mandatory: false, timing: timing(0)) {
                        boundarySwitchTarget(
                            team: teamA, fainted: faintedA, active: activeA,
                            opponent: teamB[activeB], teamShields: teamAShields, opponentShields: teamBShields)
                    } : nil)
                var bTarget = pendingSwitches[1] ?? (bCanSwitch && lastSwitchQuery[1] != globalTime ? resolvedSwitchTarget(
                    side: 1, team: teamB, fainted: faintedB, active: activeB,
                    opponent: teamA[activeA], teamShields: teamBShields, opponentShields: teamAShields,
                    time: globalTime, opponentLocked: false, mandatory: false, timing: timing(1)) {
                        boundarySwitchTarget(
                            team: teamB, fainted: faintedB, active: activeB,
                            opponent: teamA[activeA], teamShields: teamBShields, opponentShields: teamAShields)
                    } : nil)
                if aCanSwitch { lastSwitchQuery[0] = globalTime }
                if bCanSwitch { lastSwitchQuery[1] = globalTime }
                pendingSwitches = [nil, nil]
                // Farm instead of switching right now when the opponent can't punish
                // us — also covers waiting out a planned catch with no escape target.
                if farming {
                    if aCanSwitch, let w = farmWindowMs(
                        side: 0, team: teamA, fainted: faintedA, active: activeA,
                        opponent: teamB[activeB], teamShields: teamAShields, opponentShields: teamBShields,
                        time: globalTime, switchOnTable: aTarget != nil,
                        opponentUnlockAt: lastSwitchB + Self.switchTimerMs) {
                        farmEndA = globalTime + w; aTarget = nil
                    }
                    if bCanSwitch, let w = farmWindowMs(
                        side: 1, team: teamB, fainted: faintedB, active: activeB,
                        opponent: teamA[activeA], teamShields: teamBShields, opponentShields: teamAShields,
                        time: globalTime, switchOnTable: bTarget != nil,
                        opponentUnlockAt: lastSwitchA + Self.switchTimerMs) {
                        farmEndB = globalTime + w; bTarget = nil
                    }
                }
                if let aTarget { activeA = aTarget; lastSwitchA = globalTime; entrancesA.append(aTarget) }
                if let bTarget { activeB = bTarget; lastSwitchB = globalTime; entrancesB.append(bTarget) }
                var aSwitched = aTarget != nil
                var bSwitched = bTarget != nil
                // Counterswap: a side that just switched is locked for the switch
                // timer, so the other side (if off cooldown) re-evaluates against the
                // newly revealed mon. This can mean escaping a matchup that only
                // turned bad because of what the opponent just revealed (the earlier
                // voluntary-switch check above only saw the opponent's old mon), or
                // punishing an even/winning matchup with a dominant answer the locked
                // mon can't escape. (Approximates deciding a turn or two in.)
                if aSwitched != bSwitched && switchDecisionHook == nil {
                    if aSwitched, bCanSwitch, let c = resolvedSwitchTarget(
                        side: 1, team: teamB, fainted: faintedB, active: activeB,
                        opponent: teamA[activeA], teamShields: teamBShields, opponentShields: teamAShields,
                        time: globalTime, opponentLocked: true, mandatory: false,
                        timing: timing(1, switchedA: true), heuristic: {
                            reactiveSwitchTarget(
                                team: teamB, fainted: faintedB, active: activeB,
                                opponent: teamA[activeA], teamShields: teamBShields, opponentShields: teamAShields)
                        }) {
                        if farming, let w = farmWindowMs(
                            side: 1, team: teamB, fainted: faintedB, active: activeB,
                            opponent: teamA[activeA], teamShields: teamBShields, opponentShields: teamAShields,
                            time: globalTime, switchOnTable: true,
                            opponentUnlockAt: globalTime + Self.switchTimerMs) {
                            farmEndB = globalTime + w
                        } else {
                            activeB = c; lastSwitchB = globalTime; entrancesB.append(c); bSwitched = true
                        }
                    } else if bSwitched, aCanSwitch, let c = resolvedSwitchTarget(
                        side: 0, team: teamA, fainted: faintedA, active: activeA,
                        opponent: teamB[activeB], teamShields: teamAShields, opponentShields: teamBShields,
                        time: globalTime, opponentLocked: true, mandatory: false,
                        timing: timing(0, switchedB: true), heuristic: {
                            reactiveSwitchTarget(
                                team: teamA, fainted: faintedA, active: activeA,
                                opponent: teamB[activeB], teamShields: teamAShields, opponentShields: teamBShields)
                        }) {
                        if farming, let w = farmWindowMs(
                            side: 0, team: teamA, fainted: faintedA, active: activeA,
                            opponent: teamB[activeB], teamShields: teamAShields, opponentShields: teamBShields,
                            time: globalTime, switchOnTable: true,
                            opponentUnlockAt: globalTime + Self.switchTimerMs) {
                            farmEndA = globalTime + w
                        } else {
                            activeA = c; lastSwitchA = globalTime; entrancesA.append(c); aSwitched = true
                        }
                    }
                }
                switchedA = aSwitched
                switchedB = bSwitched
                if aSwitched != bSwitched { voluntarySwitchSide = aSwitched ? 0 : 1 }
            }

            teamA[activeA].startingShields = teamAShields
            teamB[activeB].startingShields = teamBShields

            // Only ready sides may swap. The other side keeps any attack under way,
            // which resolves on the incoming Pokémon in the ordinary turn loop.
            var startCooldown = [0, 0], carriedFast: [Int?] = [nil, nil]
            for side in 0..<2 {
                let switched = side == 0 ? switchedA : switchedB
                guard let pending = carried[side] else {
                    if switched && !afterChargedMove { startCooldown[side] = 500 * (Self.quickSwapTurns + 1) }
                    continue
                }
                if !switched {
                    carriedFast[side] = pending.elapsedTurns
                    startCooldown[side] = pending.cooldown
                }
            }
            if segment == 1 && teamASwappingIn { startCooldown[0] = max(startCooldown[0], 500 * (Self.quickSwapTurns + 1)) }
            if let side = voluntarySwitchSide { switchLostTurns = max(0, startCooldown[side] / 500 - 1) }

            let battle = Battle(teamA[activeA], teamB[activeB], startTime: globalTime, record: record)
            battle.publicObservationHook = publicObservationHook
            battle.carriedFastMove = carriedFast
            battle.carriedChargedMove = carriedCharged
            battle.startCooldown = startCooldown
            // Mid-segment escape (M8.3b): a side that enters this segment stuck in a
            // losing matchup because its switch timer is still running gets the
            // segment stopped the moment the timer expires, so the boundary logic
            // above can offer it a voluntary switch. A side already off cooldown
            // never arms this — it just declined a switch at this boundary.
            if voluntarySwitching && switchDecisionHook == nil {
                var interruptAt = Int.max
                let aUnlock = lastSwitchA + Self.switchTimerMs
                if aUnlock > globalTime, Self.hasBackup(count: teamA.count, fainted: faintedA, active: activeA),
                   rate(teamA[activeA], vs: teamB[activeB], myShields: teamAShields, oppShields: teamBShields, fresh: false) < 500 {
                    interruptAt = min(interruptAt, aUnlock)
                }
                let bUnlock = lastSwitchB + Self.switchTimerMs
                if bUnlock > globalTime, Self.hasBackup(count: teamB.count, fainted: faintedB, active: activeB),
                   rate(teamB[activeB], vs: teamA[activeA], myShields: teamBShields, oppShields: teamAShields, fresh: false) < 500 {
                    interruptAt = min(interruptAt, bUnlock)
                }
                // Catch/sac triggers: stop the segment when the opponent's banked
                // energy first affords a charged move this side's bench could catch
                // on a resist or absorb with a sac, once the switch timer allows.
                // Armed only while currently false, so a boundary that just declined
                // the offer can't immediately re-interrupt — it re-arms only after
                // the opponent's energy dips (it threw the move).
                var aEnergyAt = Int.max
                if let t = energyInterruptThreshold(team: teamA, fainted: faintedA, active: activeA,
                                                    opponent: teamB[activeB], teamShields: teamAShields),
                   !(globalTime >= aUnlock && teamB[activeB].startEnergy >= t) {
                    aEnergyAt = t
                }
                var bEnergyAt = Int.max
                if let t = energyInterruptThreshold(team: teamB, fainted: faintedB, active: activeB,
                                                    opponent: teamA[activeA], teamShields: teamBShields),
                   !(globalTime >= bUnlock && teamA[activeA].startEnergy >= t) {
                    bEnergyAt = t
                }
                if interruptAt < Int.max || aEnergyAt < Int.max || bEnergyAt < Int.max {
                    battle.interruptCheck = {
                        $0.time >= interruptAt
                            || ($0.time >= aUnlock && $0.pokemon[1].energy >= aEnergyAt)
                            || ($0.time >= bUnlock && $0.pokemon[0].energy >= bEnergyAt)
                    }
                }
            }
            // Farm windows: the farming side holds its charged moves, and the segment
            // stops when the window ends or the opponent first affords a charged move.
            if farmEndA > 0 || farmEndB > 0 {
                battle.holdChargedMoves = [farmEndA > 0, farmEndB > 0]
                let aEnd = farmEndA, bEnd = farmEndB
                let aThreat = teamB[activeB].chargedMoves.map(\.energy).min() ?? Int.max
                let bThreat = teamA[activeA].chargedMoves.map(\.energy).min() ?? Int.max
                let existing = battle.interruptCheck
                battle.interruptCheck = {
                    (existing?($0) ?? false)
                        || (aEnd > 0 && ($0.time >= aEnd || $0.pokemon[1].energy >= aThreat))
                        || (bEnd > 0 && ($0.time >= bEnd || $0.pokemon[0].energy >= bThreat))
                }
            }
            if voluntarySwitching, let hook = switchDecisionHook {
                let existing = battle.interruptCheck
                let active = [activeA, activeB]
                let teams = [teamA, teamB]
                battle.interruptCheck = { current in
                    let lastSwitch = [lastSwitchA, lastSwitchB]
                    let fainted = [faintedA, faintedB]
                    for side in 0..<2 {
                        guard current.time - lastSwitch[side] >= Self.switchTimerMs,
                              lastSwitchQuery[side] != current.time,
                              current.pendingFastMove(side) == nil,
                              current.pendingChargedMove(side) == nil,
                              current.pokemon[side].cooldown <= 500,
                              Self.hasBackup(count: teams[side].count, fainted: fainted[side], active: active[side])
                        else { continue }
                        var ownTeam = teams[side]
                        ownTeam[active[side]] = Self.carriedState(current.pokemon[side])
                        let other = 1 - side
                        let opponentCooldown = max(0, lastSwitch[other] + Self.switchTimerMs - current.time)
                        var context = SwitchContext(side: side, team: ownTeam, fainted: fainted[side], active: active[side],
                            opponent: Self.carriedState(current.pokemon[other]), teamShields: current.pokemon[side].shields,
                            opponentShields: current.pokemon[other].shields, time: current.time,
                            opponentLocked: opponentCooldown > 0, mandatory: false, suggestion: .some(nil))
                        context.timing = SwitchTiming(ownCooldown: 0, opponentCooldown: opponentCooldown, ownFast: nil,
                            opponentFast: current.pendingFastMove(other).map {
                                PendingFastTiming(elapsedTurns: $0.elapsedTurns, cooldown: $0.cooldown)
                            }, afterChargedMove: current.lastTurnHadChargedMove)
                        lastSwitchQuery[side] = current.time
                        if case .switchTo(let target) = hook(context), ownTeam.indices.contains(target),
                           target != active[side], !fainted[side].contains(target) {
                            pendingSwitches[side] = target
                        }
                    }
                    return pendingSwitches.contains { $0 != nil } || (existing?(current) ?? false)
                }
            }
            // Each side's back line for the shield net's context: alive besides the active, and their HP.
            func backLine(_ team: [BattlePokemon], _ fainted: Set<Int>, _ active: Int) -> (count: Int, hp: Double) {
                let others = team.indices.filter { $0 != active && !fainted.contains($0) }
                let hp = others.map { i in team[i].startHp > 0 ? Double(team[i].startHp) / Double(max(team[i].stats.hp, 1)) : 1 }
                return (others.count, hp.reduce(0, +))
            }
            let backA = backLine(teamA, faintedA, activeA), backB = backLine(teamB, faintedB, activeB)
            let shieldContext: [[Double]] = [
                ShieldObservation.context(defenderOthers: backA.count, attackerOthers: backB.count, defenderOthersHP: backA.hp),
                ShieldObservation.context(defenderOthers: backB.count, attackerOthers: backA.count, defenderOthersHP: backB.hp),
            ]
            var shieldSolution: ShieldSearch.Solution?
            if optimalShields {
                let sol = ShieldSearch.optimalSolution(teamA[activeA], teamB[activeB])
                shieldSolution = sol
                battle.shieldOverride = { defenderIndex, opportunity in
                    defenderIndex == 0 ? sol.policyA.contains(opportunity) : sol.policyB.contains(opportunity)
                }
            } else if let net = learnedShieldNet {
                let sides = learnedShieldSides
                battle.shieldPolicy = { [unowned battle] d, o, move in
                    guard sides.contains(d) else { return nil }   // heuristic side
                    return net.decide(ShieldObservation.capture(battle: battle, defenderIndex: d, opportunity: o, move: move),
                                      context: shieldContext[d])
                }
            }
            if let hook = shieldDecisionHook {
                let prior = battle.shieldPolicy
                battle.shieldPolicy = { [unowned battle] d, o, move in
                    let x = ShieldObservation.capture(battle: battle, defenderIndex: d, opportunity: o, move: move)
                    return hook(d, x, shieldContext[d]) ?? prior?(d, o, move)
                }
            }
            if let hook = publicShieldDecisionHook {
                battle.shieldPolicy = { [unowned battle] side, opportunity, _ in
                    let own = battle.pokemon[side], opponent = battle.pokemon[1 - side]
                    let back = side == 0 ? backA : backB
                    return hook(PublicShieldPrompt(side: side, own: KnownCombatantState(own), ownShields: own.shields,
                        opponentSpecies: opponent.speciesId,
                        opponentHPBar: (10 * Double(opponent.hp) / Double(max(opponent.stats.hp, 1))).rounded() / 10,
                        opponentShields: opponent.shields, ownOthers: back.count,
                        opponentOthers: side == 0 ? backB.count : backA.count, ownOthersHP: back.hp,
                        clock: battle.time, opportunity: opportunity))
                }
            }
            if !alwaysShieldSides.isEmpty {
                let naive = alwaysShieldSides
                let prior = battle.shieldPolicy
                battle.shieldPolicy = { d, o, move in
                    naive.contains(d) ? true : prior?(d, o, move)
                }
            }
            if blindPlayers.contains(where: { $0 != nil }) {
                // Benched teammates do not act during a segment. Snapshot only this side's surviving
                // bench, using the HP/energy carried across previous segments, never the opposing bench.
                func ownBench(_ team: [BattlePokemon], _ fainted: Set<Int>, _ active: Int) -> [BattlePokemon] {
                    team.indices.filter { $0 != active && !fainted.contains($0) }.map { index in
                        var member = team[index]
                        member.hp = member.startHp > 0 ? min(member.startHp, member.stats.hp) : member.stats.hp
                        member.energy = member.startEnergy
                        member.statBuffs = member.startStatBuffs
                        return member
                    }
                }
                installBlindPlayers(battle, active: [activeA, activeB], ledger: ledger,
                                    othersAlive: [teamA.count - faintedA.count - 1, teamB.count - faintedB.count - 1],
                                    ownBenches: [ownBench(teamA, faintedA, activeA), ownBench(teamB, faintedB, activeB)])
            }
            battle.simulate()
            globalTime = battle.time
            // A fast move under way only carries over an interrupt; after a faint the fresh matchup starts clean.
            carried = (0..<2).map { battle.pokemon[$0].hp > 0 ? battle.pendingFastMove($0) : nil }
            carriedCharged = (0..<2).map { battle.pokemon[$0].hp > 0 ? battle.pendingChargedMove($0) : nil }
            afterChargedMove = battle.lastTurnHadChargedMove
            if record {
                segments.append(.init(indexA: activeA, indexB: activeB,
                                      log: battle.makeLog(), shieldScenario: shieldSolution,
                                      voluntarySwitchSide: voluntarySwitchSide,
                                      switchLostTurns: switchLostTurns))
            }

            // Carry each combatant's state forward from the battle's internal copies.
            let postA = battle.pokemon[0], postB = battle.pokemon[1]
            teamA[activeA].hp = postA.hp
            teamA[activeA].startHp = max(0, postA.hp)
            teamA[activeA].startEnergy = postA.energy
            teamA[activeA].startStatBuffs = postA.statBuffs
            teamA[activeA].startDisguiseConsumed = postA.hasDisguise && !postA.disguiseActive
            teamA[activeA].startGulpMissileForm = postA.gulpMissileForm
            teamA[activeA].startFormShifted = postA.formShifted
            teamAShields = postA.shields
            teamB[activeB].hp = postB.hp
            teamB[activeB].startHp = max(0, postB.hp)
            teamB[activeB].startEnergy = postB.energy
            teamB[activeB].startStatBuffs = postB.statBuffs
            teamB[activeB].startDisguiseConsumed = postB.hasDisguise && !postB.disguiseActive
            teamB[activeB].startGulpMissileForm = postB.gulpMissileForm
            teamB[activeB].startFormShifted = postB.formShifted
            teamBShields = postB.shields

            let aFainted = postA.hp <= 0
            let bFainted = postB.hp <= 0

            // Neither fainted → either a mid-segment interrupt (back to the boundary
            // so the freed side can voluntarily switch) or the shared clock ran out.
            if !aFainted && !bFainted {
                if battle.interrupted && globalTime <= battleTimeLimit { continue }
                timedOut = true
                break
            }
            if aFainted { faintedA.insert(activeA) }
            if bFainted { faintedB.insert(activeB) }

            // Bring in a replacement for whichever team lost one. If both fell this
            // segment there's no clean "current opponent" to counter, so fall back
            // to team order for both.
            if aFainted && bFainted {
                if let n = Self.nextAlive(count: teamA.count, fainted: faintedA) { activeA = n; entrancesA.append(n) }
                if let n = Self.nextAlive(count: teamB.count, fainted: faintedB) { activeB = n; entrancesB.append(n) }
            } else if aFainted {
                if let n = resolvedSwitchTarget(
                    side: 0, team: teamA, fainted: faintedA, active: activeA,
                    opponent: teamB[activeB], teamShields: teamAShields, opponentShields: teamBShields,
                    time: globalTime, opponentLocked: false, mandatory: true, timing: timing(0), heuristic: {
                        chooseNext(team: teamA, fainted: faintedA, teamShields: teamAShields,
                                   opponent: teamB[activeB], opponentShields: teamBShields)
                    }) {
                    activeA = n; entrancesA.append(n)
                }
            } else if bFainted {
                if let n = resolvedSwitchTarget(
                    side: 1, team: teamB, fainted: faintedB, active: activeB,
                    opponent: teamA[activeA], teamShields: teamBShields, opponentShields: teamAShields,
                    time: globalTime, opponentLocked: false, mandatory: true, timing: timing(1), heuristic: {
                        chooseNext(team: teamB, fainted: faintedB, teamShields: teamBShields,
                                   opponent: teamA[activeA], opponentShields: teamAShields)
                    }) {
                    activeB = n; entrancesB.append(n)
                }
            }

            if faintedA.count >= teamA.count || faintedB.count >= teamB.count { break }
            if globalTime > battleTimeLimit { timedOut = true; break }
        }

        if globalTime > battleTimeLimit { timedOut = true }
        let result = Self.tally(
            teamA: teamA, teamB: teamB,
            faintedA: faintedA, faintedB: faintedB,
            entrancesA: entrancesA, entrancesB: entrancesB,
            shieldsA: teamAShields, shieldsB: teamBShields,
            timedOut: timedOut)
        return (result, segments)
    }

    // MARK: - Voluntary switching (information-aware, revealed-only)

    /// Consults `switchDecisionHook` (when set and a real choice exists) before
    /// the given built-in heuristic. Returns the team index to bring in, or nil
    /// to keep the active mon.
    private func resolvedSwitchTarget(
        side: Int, team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int,
        time: Int, opponentLocked: Bool, mandatory: Bool,
        timing: SwitchTiming? = nil,
        heuristic: () -> Int?
    ) -> Int? {
        guard let hook = switchDecisionHook,
              Self.hasBackup(count: team.count, fainted: fainted, active: active)
        else { return heuristic() }
        let suggested = heuristic()
        var ctx = SwitchContext(
            side: side, team: team, fainted: fainted, active: active,
            opponent: opponent, teamShields: teamShields,
            opponentShields: opponentShields, time: time,
            opponentLocked: opponentLocked, mandatory: mandatory)
        ctx.suggestion = .some(suggested)
        ctx.timing = timing
        switch hook(ctx) {
        case .heuristic:
            return suggested
        case .stay:
            // Staying isn't an option when replacing a faint.
            return mandatory ? suggested : nil
        case .switchTo(let i):
            guard team.indices.contains(i), i != active, !fainted.contains(i)
            else { return suggested }
            return i
        }
    }

    /// Length (ms) of a safe farm window for `active`, or nil when farming isn't
    /// worth it. Worth considering when the matchup is neutral or worse
    /// (`farmMaxRating`) and a switch is on the table (`switchOnTable`: an escape or
    /// counterswap target exists) or a catch is planned (a bench resist to a
    /// super-effective move the opponent is charging toward). Safe = the opponent
    /// can't afford any charged move yet and its fast-move chip over the window
    /// stays within `farmDamageBudget` of our HP.
    ///
    /// The window ends one opposing fast move before it could first throw (exactly
    /// when it could, for a planned catch — we want to be there for the throw),
    /// rounded down to whole fast moves of ours, and never outlasts the opponent's
    /// switch lock (`opponentUnlockAt`) so a counterswap still lands while it's
    /// stuck. Uses revealed info only (counted energy).
    private func farmWindowMs(
        side: Int, team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int, time: Int,
        switchOnTable: Bool, opponentUnlockAt: Int
    ) -> Int? {
        let me = team[active]
        let oppFast = opponent.fastMove
        guard let cheapest = opponent.chargedMoves.map(\.energy).min(),
              opponent.startEnergy < cheapest,
              me.fastMove.cooldown > 0, me.fastMove.energyGain > 0,
              oppFast.cooldown > 0, oppFast.energyGain > 0,
              rate(me, vs: opponent, myShields: teamShields, oppShields: opponentShields, fresh: false) < Self.farmMaxRating
        else { return nil }
        let catchPlanned = catchEnergyThreshold(team: team, fainted: fainted, active: active, opponent: opponent) != nil
        guard switchOnTable || catchPlanned else { return nil }

        // Opposing fast moves until it can first throw (minus a safety margin
        // unless we're deliberately waiting to catch the throw).
        let toThrow = (cheapest - opponent.startEnergy + oppFast.energyGain - 1) / oppFast.energyGain
        let margin = catchPlanned ? 0 : 1
        var window = min(max(0, toThrow - margin) * oppFast.cooldown, Self.maxFarmMs, battleTimeLimit - time)
        if opponentUnlockAt > time { window = min(window, opponentUnlockAt - time) }

        // Cap the chip damage we're willing to eat while farming.
        let chip = DamageCalculator.damage(opponent, me, oppFast)
        if chip > 0 {
            let budget = Self.farmDamageBudget * Double(Self.carriedHp(me))
            let maxHits = Int(budget) / chip
            window = min(window, maxHits * oppFast.cooldown)
        }

        let cycles = window / me.fastMove.cooldown
        guard cycles >= Self.minFarmFastMoves else { return nil }
        window = cycles * me.fastMove.cooldown
        guard min(100, me.startEnergy + cycles * me.fastMove.energyGain) - me.startEnergy
                >= Self.minFarmEnergyGain else { return nil }

        if let hook = farmDecisionHook {
            let ctx = SwitchContext(
                side: side, team: team, fainted: fainted, active: active,
                opponent: opponent, teamShields: teamShields,
                opponentShields: opponentShields, time: time,
                opponentLocked: opponentUnlockAt > time, mandatory: false)
            guard hook(ctx, window) else { return nil }
        }
        return window
    }

    /// Whether to voluntarily switch the active mon, and to whom, given only the
    /// currently-revealed opponent. Returns a backup index that beats the opponent by
    /// the hysteresis margin when the current active is losing; otherwise nil. Never
    /// consults the opponent's hidden backline.
    private func voluntarySwitchTarget(
        team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int
    ) -> Int? {
        let backups = (0..<team.count).filter { !fainted.contains($0) && $0 != active }
        guard !backups.isEmpty else { return nil }

        // Only switch out of a losing matchup.
        let currentRating = rate(team[active], vs: opponent,
                                 myShields: teamShields, oppShields: opponentShields, fresh: false)
        guard currentRating < 500 else { return nil }

        var bestIndex: Int?
        var bestRating = currentRating + Self.switchHysteresis
        for i in backups {
            let r = rate(team[i], vs: opponent, myShields: teamShields, oppShields: opponentShields, fresh: true)
            if r > bestRating && r > 500 { bestRating = r; bestIndex = i }
        }
        return bestIndex
    }

    /// Reactive check run against a newly revealed opponent (one that just voluntarily
    /// switched in). First checks whether the reveal has put us in a losing matchup we
    /// should simply escape — the earlier boundary check only saw the opponent's old
    /// mon, so a now-bad matchup hasn't been evaluated yet. Failing that, falls back to
    /// `counterSwitchTarget` to consider punishing the switch-locked opponent from an
    /// even or winning position.
    private func reactiveSwitchTarget(
        team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int
    ) -> Int? {
        if let t = voluntarySwitchTarget(team: team, fainted: fainted, active: active,
                                         opponent: opponent, teamShields: teamShields,
                                         opponentShields: opponentShields) { return t }
        return counterSwitchTarget(team: team, fainted: fainted, active: active,
                                   opponent: opponent, teamShields: teamShields,
                                   opponentShields: opponentShields)
    }

    /// Counterswap check against an opponent that just voluntarily switched in and is
    /// therefore switch-locked. Because the locked mon can't escape for the timer,
    /// this considers switching even out of an even or winning matchup — but only for
    /// a backup with a dominant matchup (`counterSwitchDominance`), not merely a
    /// better one, since it spends this side's own switch clock.
    private func counterSwitchTarget(
        team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int
    ) -> Int? {
        let backups = (0..<team.count).filter { !fainted.contains($0) && $0 != active }
        guard !backups.isEmpty else { return nil }

        let currentRating = rate(team[active], vs: opponent,
                                 myShields: teamShields, oppShields: opponentShields, fresh: false)
        var bestIndex: Int?
        var bestRating = max(currentRating + Self.switchHysteresis, Self.counterSwitchDominance)
        for i in backups {
            let r = rate(team[i], vs: opponent, myShields: teamShields, oppShields: opponentShields, fresh: true)
            if r > bestRating { bestRating = r; bestIndex = i }
        }
        return bestIndex
    }

    /// Full voluntary-switch decision at a segment boundary, in priority order:
    /// escape a losing matchup, catch an expected super-effective charged move on
    /// a resist, or sac-shield a winning mon. Internal (not private) so tests can
    /// drive boundary decisions directly.
    public func boundarySwitchTarget(
        team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int
    ) -> Int? {
        if let t = voluntarySwitchTarget(team: team, fainted: fainted, active: active,
                                         opponent: opponent, teamShields: teamShields,
                                         opponentShields: opponentShields) { return t }
        if let t = catchSwitchTarget(team: team, fainted: fainted, active: active,
                                     opponent: opponent, teamShields: teamShields,
                                     opponentShields: opponentShields) { return t }
        return sacSwitchTarget(team: team, fainted: fainted, active: active,
                               opponent: opponent, teamShields: teamShields,
                               opponentShields: opponentShields)
    }

    /// Catch swap: the revealed opponent has banked energy for a charged move that
    /// is super-effective against our active, so swap into a backup that resists it
    /// and survives the throw ("catching" the move). Energy counts are revealed
    /// information — players track them by counting fast moves. Once the resist is
    /// on the field the opponent may hold the move instead; deterring it is the
    /// same win. Only a backup beating `catchMinRating` is worth the switch clock.
    private func catchSwitchTarget(
        team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int
    ) -> Int? {
        guard let threat = expectedChargedMove(from: opponent, against: team[active]),
              team[active].typeEffectiveness(forTypeIndex: threat.typeIndex) > 1 else { return nil }

        var bestIndex: Int?
        var bestRating = Self.catchMinRating
        for i in 0..<team.count where !fainted.contains(i) && i != active {
            let backup = team[i]
            guard backup.typeEffectiveness(forTypeIndex: threat.typeIndex) < 1,
                  Self.carriedHp(backup) > DamageCalculator.damage(opponent, backup, threat)
            else { continue }
            let r = rate(backup, vs: opponent, myShields: teamShields, oppShields: opponentShields, fresh: true)
            if r > bestRating { bestRating = r; bestIndex = i }
        }
        return bestIndex
    }

    /// Sac swap: out of shields with the active mon winning but about to eat a heavy
    /// charged move, throw a nearly-fainted backup in front of it as one more shield.
    /// The faint replacement afterwards is free (no switch clock), so the protected
    /// mon returns once the sac has soaked the throw — or the opponent burns time
    /// fast-moving the sac down while holding it, which also buys the winner turns.
    private func sacSwitchTarget(
        team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int, opponentShields: Int
    ) -> Int? {
        guard teamShields == 0,
              let threat = expectedChargedMove(from: opponent, against: team[active]),
              Double(DamageCalculator.damage(opponent, team[active], threat))
                >= Self.sacDangerFraction * Double(Self.carriedHp(team[active])),
              rate(team[active], vs: opponent, myShields: teamShields,
                   oppShields: opponentShields, fresh: false) >= 500
        else { return nil }

        var sacIndex: Int?
        var sacFraction = Self.sacMaxHpFraction
        for i in 0..<team.count where !fainted.contains(i) && i != active {
            let fraction = Double(Self.carriedHp(team[i])) / Double(team[i].stats.hp)
            if fraction <= sacFraction { sacFraction = fraction; sacIndex = i }
        }
        return sacIndex
    }

    /// The charged move the revealed opponent would most plausibly throw right now:
    /// its most damaging move against `target` among those its carried energy affords.
    private func expectedChargedMove(from opponent: BattlePokemon, against target: BattlePokemon) -> BattleMove? {
        var best: BattleMove?
        var bestDamage = 0
        for move in opponent.chargedMoves where move.energy <= opponent.startEnergy {
            let d = DamageCalculator.damage(opponent, target, move)
            if d > bestDamage { bestDamage = d; best = move }
        }
        return best
    }

    /// The cheapest opposing charged move that's super-effective against `active`
    /// and resisted by a living backup (type math only), i.e. the energy level at
    /// which a catch swap becomes possible. Nil when the bench can't catch anything.
    private func catchEnergyThreshold(
        team: [BattlePokemon], fainted: Set<Int>, active: Int, opponent: BattlePokemon
    ) -> Int? {
        let backups = (0..<team.count).filter { !fainted.contains($0) && $0 != active }
        return opponent.chargedMoves
            .filter { move in
                team[active].typeEffectiveness(forTypeIndex: move.typeIndex) > 1
                    && backups.contains { team[$0].typeEffectiveness(forTypeIndex: move.typeIndex) < 1 }
            }
            .map(\.energy).min()
    }

    /// The opponent-energy level that should interrupt this side's segment: the
    /// cheapest revealed charged move its bench could catch (super-effective vs the
    /// active, resisted by a living backup) or — out of shields with sac material
    /// benched — absorb with a sac. Nil when the bench offers neither. Type math
    /// only; the boundary decision does the sim-based validation.
    private func energyInterruptThreshold(
        team: [BattlePokemon], fainted: Set<Int>, active: Int,
        opponent: BattlePokemon, teamShields: Int
    ) -> Int? {
        let backups = (0..<team.count).filter { !fainted.contains($0) && $0 != active }
        guard !backups.isEmpty else { return nil }

        var threshold = Int.max
        for move in opponent.chargedMoves where move.energy < threshold {
            if team[active].typeEffectiveness(forTypeIndex: move.typeIndex) > 1,
               backups.contains(where: { team[$0].typeEffectiveness(forTypeIndex: move.typeIndex) < 1 }) {
                threshold = move.energy
            }
        }
        if teamShields == 0,
           backups.contains(where: { Double(Self.carriedHp(team[$0])) / Double(team[$0].stats.hp) <= Self.sacMaxHpFraction }) {
            for move in opponent.chargedMoves { threshold = min(threshold, move.energy) }
        }
        return threshold == Int.max ? nil : threshold
    }

    /// Rating of `mon` vs `opponent` from a throwaway 1v1 on clones (no mutation).
    /// `fresh` = the mon enters at full HP/energy (a switch-in); otherwise it uses its
    /// carried state (the mon currently on the field).
    private func rate(_ mon: BattlePokemon, vs opponent: BattlePokemon,
                      myShields: Int, oppShields: Int, fresh: Bool) -> Int {
        var m = mon
        if fresh && !ratesCarriedState { m.startHp = 0; m.startEnergy = 0; m.startStatBuffs = [0, 0] }
        m.startingShields = myShields
        var o = opponent
        o.startingShields = oppShields
        let battle = Battle(m, o)
        if let net = learnedShieldNet, !optimalShields { battle.useLearnedShieldPolicy(net) }
        battle.simulate()
        return battle.battleRating(forIndex: 0)
    }

    // MARK: - Helpers

    /// First team-order index that hasn't fainted, or nil if the team is wiped.
    private static func nextAlive(count: Int, fainted: Set<Int>) -> Int? {
        (0..<count).first { !fainted.contains($0) }
    }

    /// Whether the team has a living Pokémon besides the active one.
    private static func hasBackup(count: Int, fainted: Set<Int>, active: Int) -> Bool {
        (0..<count).contains { !fainted.contains($0) && $0 != active }
    }

    /// A mon's carried HP between segments (`startHp == 0` means it never fought → full).
    private static func carriedHp(_ p: BattlePokemon) -> Int {
        p.startHp > 0 ? min(p.startHp, p.stats.hp) : p.stats.hp
    }

    private static func carriedState(_ pokemon: BattlePokemon) -> BattlePokemon {
        var copy = pokemon
        copy.startHp = pokemon.hp
        copy.startEnergy = pokemon.energy
        copy.startStatBuffs = pokemon.statBuffs
        copy.startDisguiseConsumed = pokemon.hasDisguise && !pokemon.disguiseActive
        copy.startGulpMissileForm = pokemon.gulpMissileForm
        copy.startFormShifted = pokemon.formShifted
        return copy
    }

    /// A completed fast move's damage on `target` and energy to `attacker`. The caller must process a knockout
    /// before starting another segment; zero HP must not be interpreted as a fresh full-health member. Uses each side's
    /// carried stat-buff stage — the state `Battle.reset` would load.
    public static func land(fastMoveOf attacker: inout BattlePokemon, on target: inout BattlePokemon) {
        var a = attacker, d = target
        a.statBuffs = a.startStatBuffs
        d.statBuffs = d.startStatBuffs
        let damage = DamageCalculator.damage(a, d, a.fastMove)
        target.startHp = max(0, carriedHp(target) - damage)
        target.hp = target.startHp
        attacker.startEnergy = min(100, attacker.startEnergy + attacker.fastMove.energyGain)
    }

    /// Chooses which Pokémon a team brings in next. For `.bestMatchup`, each alive
    /// teammate is simulated (fresh) against a clone of the opponent's current state
    /// and the highest-rated one is picked (ties → earliest in team order).
    private func chooseNext(team: [BattlePokemon], fainted: Set<Int>, teamShields: Int,
                            opponent: BattlePokemon, opponentShields: Int) -> Int? {
        let alive = (0..<team.count).filter { !fainted.contains($0) }
        guard let first = alive.first else { return nil }
        guard switchPolicy == .bestMatchup, alive.count > 1 else { return first }

        var bestIndex = first
        var bestRating = Int.min
        for i in alive {
            var cand = team[i]
            if !ratesCarriedState { cand.startHp = 0; cand.startEnergy = 0; cand.startStatBuffs = [0, 0] }
            cand.startingShields = teamShields
            var opp = opponent                         // carries the opponent's current state
            opp.startingShields = opponentShields
            let battle = Battle(cand, opp)
            if let net = learnedShieldNet, !optimalShields { battle.useLearnedShieldPolicy(net) }
            battle.simulate()
            let rating = battle.battleRating(forIndex: 0)   // candidate's perspective
            if rating > bestRating { bestRating = rating; bestIndex = i }
        }
        return bestIndex
    }

    private static func tally(
        teamA: [BattlePokemon], teamB: [BattlePokemon],
        faintedA: Set<Int>, faintedB: Set<Int>,
        entrancesA: [Int], entrancesB: [Int],
        shieldsA: Int, shieldsB: Int,
        timedOut: Bool
    ) -> TeamBattleResult {
        let survivorsA = teamA.count - faintedA.count
        let survivorsB = teamB.count - faintedB.count

        func hpRemaining(_ team: [BattlePokemon], fainted: Set<Int>, entered: [Int]) -> Double {
            var sum = 0.0
            for i in 0..<team.count where !fainted.contains(i) {
                let p = team[i]
                // Entered-and-alive Pokémon carry their remaining HP; Pokémon that
                // never entered are at full HP.
                sum += entered.contains(i) ? Double(max(0, p.hp)) / Double(p.stats.hp) : 1.0
            }
            return sum
        }

        let hpA = hpRemaining(teamA, fainted: faintedA, entered: entrancesA)
        let hpB = hpRemaining(teamB, fainted: faintedB, entered: entrancesB)

        let winner: TeamBattleResult.Winner
        if survivorsA > 0 && survivorsB == 0 {
            winner = .teamA
        } else if survivorsB > 0 && survivorsA == 0 {
            winner = .teamB
        } else if survivorsA == 0 && survivorsB == 0 {
            winner = .tie
        } else if survivorsA != survivorsB {
            winner = survivorsA > survivorsB ? .teamA : .teamB
        } else if abs(hpA - hpB) > 0.0001 {
            winner = hpA > hpB ? .teamA : .teamB
        } else {
            winner = .tie
        }

        let totalHP = hpA + hpB
        let ratingA = totalHP > 0 ? Int((hpA / totalHP * 1000).rounded()) : 500

        return TeamBattleResult(
            winner: winner,
            survivorsA: survivorsA, survivorsB: survivorsB,
            hpRemainingA: hpA, hpRemainingB: hpB,
            shieldsA: shieldsA, shieldsB: shieldsB,
            ratingA: ratingA, timedOut: timedOut,
            entrancesA: entrancesA, entrancesB: entrancesB)
    }

    // MARK: - Team construction

    /// Builds a team of battle-ready Pokémon from combatants + precomputed stats.
    /// Returns nil if any member can't be built (missing moves, etc.).
    public static func makeTeam(
        _ combatants: [MatchupSimulator.Combatant],
        stats: [BattlePokemon.Stats],
        movesById: [String: Move]
    ) -> [BattlePokemon]? {
        guard combatants.count == stats.count, !combatants.isEmpty else { return nil }
        var team: [BattlePokemon] = []
        team.reserveCapacity(combatants.count)
        for (c, s) in zip(combatants, stats) {
            guard let bp = MatchupSimulator.makeBattlePokemon(
                c, stats: s, movesById: movesById, shields: 2) else { return nil }
            team.append(bp)
        }
        return team
    }

    /// Convenience: build both teams and run a single 3v3 with the given leads.
    public static func run(
        teamA: [MatchupSimulator.Combatant], statsA: [BattlePokemon.Stats],
        teamB: [MatchupSimulator.Combatant], statsB: [BattlePokemon.Stats],
        movesById: [String: Move],
        leadA: Int = 0, leadB: Int = 0,
        shieldsA: Int = 2, shieldsB: Int = 2,
        switchPolicy: SwitchPolicy = .bestMatchup
    ) -> TeamBattleResult? {
        guard let a = makeTeam(teamA, stats: statsA, movesById: movesById),
              let b = makeTeam(teamB, stats: statsB, movesById: movesById) else { return nil }
        return ThreeVThreeBattle(
            teamA: a, teamB: b,
            leadA: leadA, leadB: leadB,
            shieldsA: shieldsA, shieldsB: shieldsB,
            switchPolicy: switchPolicy).run()
    }

    /// Convenience: build both teams and run a recorded 3v3 (for the timeline).
    /// `baitShieldsA`/`baitShieldsB` control each side's AI (`BattlePokemon.baitShields`):
    /// true = selective baiting (the pvpoke default), false = always throw the best move.
    public static func runRecorded(
        teamA: [MatchupSimulator.Combatant], statsA: [BattlePokemon.Stats],
        teamB: [MatchupSimulator.Combatant], statsB: [BattlePokemon.Stats],
        movesById: [String: Move],
        leadA: Int = 0, leadB: Int = 0,
        shieldsA: Int = 2, shieldsB: Int = 2,
        switchPolicy: SwitchPolicy = .bestMatchup,
        voluntarySwitching: Bool = false,
        baitShieldsA: Bool = true, baitShieldsB: Bool = true
    ) -> TeamBattleLog? {
        guard let tempA = makeTeam(teamA, stats: statsA, movesById: movesById),
              let tempB = makeTeam(teamB, stats: statsB, movesById: movesById) else { return nil }
        var a = tempA, b = tempB
        for i in a.indices { a[i].baitShields = baitShieldsA ? 1 : 0 }
        for i in b.indices { b[i].baitShields = baitShieldsB ? 1 : 0 }
        return ThreeVThreeBattle(
            teamA: a, teamB: b,
            leadA: leadA, leadB: leadB,
            shieldsA: shieldsA, shieldsB: shieldsB,
            switchPolicy: switchPolicy, voluntarySwitching: voluntarySwitching).runRecorded()
    }
}

/// What a blind player knows about its opponent (see `ThreeVThreeBattle.blindPlayers`).
public nonisolated struct BlindView: Sendable {
    /// The opponent on the field as believed: true species, HP, shields and fast move (all on screen), its charged
    /// moves the thrown ones plus a guess, its energy an estimate.
    public var opponent: BattlePokemon
    /// Charged moves (ids) the opponent on the field has thrown so far this battle.
    public var opponentSeenMoves: [String]
    /// How many of the opponent's team have been on the field.
    public var opponentsRevealed: Int
    /// Pokémon left besides the one on the field, each side (the header's balls).
    public var myOthersAlive: Int
    public var opponentOthersAlive: Int
    /// Own surviving bench in team-slot order. Nil means unavailable; [] means known to be empty.
    /// This carries no unrevealed opponent state. Legacy callers may omit it.
    public var ownBench: [BattlePokemon]?

    public init(
        opponent: BattlePokemon,
        opponentSeenMoves: [String],
        opponentsRevealed: Int,
        myOthersAlive: Int,
        opponentOthersAlive: Int,
        ownBench: [BattlePokemon]? = nil
    ) {
        self.opponent = opponent
        self.opponentSeenMoves = opponentSeenMoves
        self.opponentsRevealed = opponentsRevealed
        self.myOthersAlive = myOthersAlive
        self.opponentOthersAlive = opponentOthersAlive
        self.ownBench = ownBench
    }
}

/// Who has shown what, across a 3v3's segments: charged moves thrown per (side, team member) and members seen.
public nonisolated final class BlindLedger {
    public init() {}

    private var moves: [[Int: [String]]] = [[:], [:]]
    private var seenMembers: [Set<Int>] = [[], []]

    public func saw(_ moveId: String, side: Int, member: Int) {
        seenMembers[side].insert(member)
        if !(moves[side][member]?.contains(moveId) ?? false) { moves[side][member, default: []].append(moveId) }
    }

    public func seen(side: Int, member: Int) -> [String] { moves[side][member] ?? [] }

    public func revealed(side: Int, current: Int) -> Int {
        seenMembers[side].insert(current)
        return seenMembers[side].count
    }
}
