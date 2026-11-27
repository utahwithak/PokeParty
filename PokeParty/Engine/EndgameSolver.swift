//
//  EndgameSolver.swift
//  PokeParty
//
//  Win conditions once the remaining opposing team is known. Both sides can
//  throw, shield, switch and replace fainted Pokémon; carried HP, energy and
//  switch timers matter across the whole team. A bounded search reports a win,
//  loss or unknown under the tracked inputs and the decision timing below.
//
//  The tree's nodes are the moments a choice matters: a side reaches a charged
//  move's cost (or two moves' worth), a charged move has just resolved (a free
//  swap), or our switch timer runs out. Between them both sides fast-move. Each
//  stretch is played on the battle engine itself (`Battle`, restarted from the
//  carried state the way `ThreeVThreeBattle` restarts its segments), with the
//  2026 swap rules: a quick swap costs the newcomer a turn, one right after a
//  charged move costs nothing, and a fast move under way still lands.
//
//  At a node we pick first and they reply knowing our pick (then our shield, then
//  theirs), so a win found is a win however they play — within the model: their
//  moveset and energy are the tracker's beliefs, and holding a throw for a turn
//  of timing isn't a choice. A tie counts as a loss, as does the clock running out.
//

import BattleTracking
import BattleCore
import Foundation

nonisolated enum EndgameSolver {

    /// One of our choices at a decision point.
    enum Action: Hashable, Sendable {
        /// Throw this charged move (index into the active Pokémon's `chargedMoves`) as soon as it can.
        case throwMove(Int)
        /// Fast moves until the next decision point.
        case keepGoing
        /// Swap in this team member.
        case switchTo(Int)
    }

    /// One of their replies: a charged move (index into their `chargedMoves`), or nil to keep fast-moving.
    struct Reply: Hashable, Sendable {
        var move: Int?
        /// Whether we shield their move / they shield ours (false when there's nothing to shield).
        var weShield = false
        var theyShield = false
        /// Index in the opponent's bench; switching replaces its active Pokémon.
        var switchTo: Int? = nil
    }

    enum Outcome: Sendable, Equatable { case win, loss, unknown }

    /// The battle at a decision point. `mine[i].start*` fields carry each member's energy, buffs and form;
    /// `hp` is the real HP (0 = fainted), kept in step with `startHp` for the living.
    struct State {
        var mine: [BattlePokemon]
        var hp: [Int]
        var active: Int
        var them: BattlePokemon
        var theirHP: Int
        var myShields: Int
        var theirShields: Int
        /// Battle clock (ms) — the 240 s limit — and when our switch timer lets us swap again.
        var time = 0
        var switchUnlockAt = 0
        /// Per side, a fast move under way (turns since it started) and its cooldown, from the stop before.
        var carried: [Pending?] = [nil, nil]
        /// The stop came right after a charged move: a swap now is free.
        var afterChargedMove = false
        /// Our active Pokémon just fainted: the next choice is the forced pick.
        var mustPick = false
        /// Known living opponents besides `them`, carrying their HP, energy, buffs and forms.
        var theirBench: [BattlePokemon] = []
        var theirSwitchUnlockAt = 0
        var theyMustPick = false
    }

    struct Pending: Hashable, Sendable {
        var elapsedTurns: Int
        var cooldown: Int
    }

    /// What one of our choices at the root comes to.
    struct Option: Sendable {
        var action: Action
        var outcome: Outcome
        /// Their replies that beat it (only when it doesn't win).
        var refutations: [Reply]
    }

    struct Analysis: Sendable {
        var options: [Option]
        /// Each winning option's line, by action (the first one's is `line`).
        var lines: [Action: [String]] = [:]
        /// The winning line from the first winning option, as steps ("Meteor Mash (they shield)", "Earthquake").
        var line: [String]
        /// Stretches played; the search gave up (unknowns) when it hit the budget.
        var segments: Int
        var exhausted: Bool

        var wins: [Option] { options.filter { $0.outcome == .win } }
    }

    /// Stretches of battle the search may play before giving up on the rest (unknown).
    static let defaultBudget = 60_000
    /// Our switch timer as the game runs it (`TempoTracker`; the 3v3 sims keep their own, shorter one).
    static let switchTimerMs = Int(TempoTracker.switchTimer * 1000)

    /// Searches `state` (a normal decision point, ours to act) and rates each of our choices.
    static func analyze(_ state: State, budget: Int = defaultBudget) -> Analysis {
        let search = Search(budget: budget)
        var options: [Option] = []
        for action in search.actions(state) {
            let rated = search.rate(state, action, collect: true)
            options.append(Option(action: action, outcome: rated.outcome, refutations: rated.refutations))
        }
        var lines: [Action: [String]] = [:]
        for option in options where option.outcome == .win { lines[option.action] = search.line(from: state, first: option.action) }
        let line = options.first(where: { $0.outcome == .win }).flatMap { lines[$0.action] } ?? []
        guard !Task.isCancelled else {
            return Analysis(options: [], line: [], segments: search.segments, exhausted: true)
        }
        return Analysis(options: options, lines: lines, line: line, segments: search.segments, exhausted: search.exhausted)
    }

    struct ShieldAnalysis {
        var shield: Outcome
        var take: Outcome
        /// Prefer retaining the shield whenever that is a proven win. Unknowns never become directives.
        var decision: Bool? {
            if take == .win { return false }
            if shield == .win { return true }
            return nil
        }
    }

    /// At the shield offer the move is hidden: one decision must survive every plausible incoming move.
    /// The continuation includes every known opponent, not just the current matchup.
    static func analyzeShield(_ state: State, moves: [Int], budget: Int = defaultBudget) -> ShieldAnalysis {
        guard !moves.isEmpty else { return ShieldAnalysis(shield: .unknown, take: .unknown) }
        let search = Search(budget: budget)
        func outcome(shield: Bool) -> Outcome {
            if shield && state.myShields <= 0 { return .loss }
            var result = Outcome.win
            for move in moves {
                var incoming = state
                incoming.carried[1] = nil
                // A move admitted by the tracker's energy slack was actually affordable if it is the
                // hidden incoming move. Do not simulate it as an unaffordable throw.
                incoming.them.startEnergy = max(incoming.them.startEnergy, incoming.them.chargedMoves[move].energy)
                result = and(result, search.value(after: incoming, .keepGoing, Reply(move: move, weShield: shield)))
                if result == .loss { break }
            }
            return result
        }
        let take = outcome(shield: false)
        // A proven tanking win already answers the resource decision.
        let shield = take == .win ? Outcome.unknown : outcome(shield: true)
        guard !Task.isCancelled else { return ShieldAnalysis(shield: .unknown, take: .unknown) }
        return ShieldAnalysis(shield: shield, take: take)
    }

    /// Plays one stretch from `state` (for tracing a line by hand): the next decision point, or nil when the
    /// battle ended — `won` says how.
    static func next(_ state: State, _ action: Action, _ reply: Reply) -> (state: State?, won: Bool) {
        switch Search(budget: 1).play(state, action, reply) {
        case .won: return (nil, true)
        case .lost: return (nil, false)
        case .next(let s): return (s, false)
        }
    }

    /// The most energy they can have (0…100) with a win con still there, all else as in `state`; nil when there's
    /// none even at 0. More energy for them never helps us, so it's a binary search; each step is a full search.
    static func energyLimit(_ state: State, budget: Int = defaultBudget) -> Int? {
        func winnable(_ energy: Int) -> Bool {
            var s = state
            s.them.startEnergy = energy
            return !analyze(s, budget: budget).wins.isEmpty
        }
        guard winnable(0) else { return nil }
        if winnable(100) { return 100 }
        var low = 0, high = 100   // winnable at low, not at high
        while high - low > 2 {
            guard !Task.isCancelled else { return nil }
            let mid = (low + high) / 2
            if winnable(mid) { low = mid } else { high = mid }
        }
        return low
    }

    static func and(_ a: Outcome, _ b: Outcome) -> Outcome {
        if a == .loss || b == .loss { return .loss }
        return a == .win && b == .win ? .win : .unknown
    }

    static func or(_ a: Outcome, _ b: Outcome) -> Outcome {
        if a == .win || b == .win { return .win }
        return a == .loss && b == .loss ? .loss : .unknown
    }

    // MARK: - Search

    private final class Search {
        let budget: Int
        var segments = 0
        private let deadline = ProcessInfo.processInfo.systemUptime + 0.8
        var exhausted: Bool { Task.isCancelled || segments >= budget || ProcessInfo.processInfo.systemUptime >= deadline }
        private var memo: [Key: Outcome] = [:]
        /// A winning choice at each node solved as a win (for spelling out the line).
        private var winning: [Key: Action] = [:]

        init(budget: Int) { self.budget = budget }

        /// Our choices at a normal decision point: each affordable charged move, fast-moving on while there's
        /// energy still to build (or nothing to throw), and a swap to each living member once the timer allows.
        func actions(_ s: State) -> [Action] {
            if s.mustPick { return s.mine.indices.filter { s.hp[$0] > 0 }.map(Action.switchTo) }
            let me = s.mine[s.active]
            var result: [Action] = []
            var seen = Set<String>()
            // Hardest-hitting first: wins tend to be found sooner.
            let order = me.chargedMoves.indices.sorted { me.chargedMoves[$0].power > me.chargedMoves[$1].power }
            for k in order where me.chargedMoves[k].energy <= me.startEnergy && seen.insert(me.chargedMoves[k].moveId).inserted {
                result.append(.throwMove(k))
            }
            if me.startEnergy < 100 || result.isEmpty { result.append(.keepGoing) }
            if s.time >= s.switchUnlockAt {
                for j in s.mine.indices where j != s.active && s.hp[j] > 0 { result.append(.switchTo(j)) }
            }
            return result
        }

        /// Their replies to `action`: each affordable charged move or building on, crossed with the shield calls
        /// (ours on their move, theirs on ours).
        func replies(_ s: State, _ action: Action) -> [Reply] {
            let them = s.them
            var moves: [Int?] = []
            var seen = Set<String>()
            let order = them.chargedMoves.indices.sorted { them.chargedMoves[$0].power > them.chargedMoves[$1].power }
            for k in order where them.chargedMoves[k].energy <= them.startEnergy && seen.insert(them.chargedMoves[k].moveId).inserted {
                moves.append(k)
            }
            if them.startEnergy < 100 || moves.isEmpty { moves.append(nil) }
            let weThrow: Bool = if case .throwMove = action { true } else { false }
            var result: [Reply] = []
            for move in moves {
                for theyShield in (weThrow && s.theirShields > 0) ? [true, false] : [false] {
                    for weShield in (move != nil && s.myShields > 0) ? [true, false] : [false] {
                        result.append(Reply(move: move, weShield: weShield, theyShield: theyShield))
                    }
                }
            }
            if s.time >= s.theirSwitchUnlockAt {
                for j in s.theirBench.indices where s.theirBench[j].startHp > 0 {
                    for shield in (weThrow && s.theirShields > 0) ? [true, false] : [false] {
                        result.append(Reply(move: nil, theyShield: shield, switchTo: j))
                    }
                }
            }
            return result
        }

        /// Our value at `s`: some choice wins against all their replies.
        func value(_ s: State) -> Outcome {
            guard !exhausted else { return .unknown }
            if s.mustPick {
                var best = Outcome.loss
                for j in s.mine.indices where s.hp[j] > 0 {
                    var next = s
                    next.active = j
                    next.mustPick = false
                    best = EndgameSolver.or(best, value(next))
                    if best == .win { break }
                }
                return best
            }
            if s.theyMustPick {
                var worst = Outcome.win
                for j in s.theirBench.indices where s.theirBench[j].startHp > 0 {
                    var next = s
                    next.them = next.theirBench.remove(at: j)
                    next.theirHP = next.them.startHp
                    next.theyMustPick = false
                    worst = EndgameSolver.and(worst, value(next))
                    if worst == .loss { break }
                }
                return worst
            }
            let key = Key(s)
            if let known = memo[key] { return known }
            guard !exhausted else { return .unknown }
            var best = Outcome.loss
            for action in actions(s) {
                let all = rate(s, action).outcome
                if all == .win { winning[key] = action }
                best = EndgameSolver.or(best, all)
                if best == .win { break }
            }
            if best != .unknown { memo[key] = best }
            return best
        }

        /// One shield policy must survive all hidden incoming moves and their shield / switch choices.
        /// `collect` retains refutations for the explanation instead of stopping at the first one.
        func rate(_ s: State, _ action: Action, collect: Bool = false) -> (outcome: Outcome, refutations: [Reply]) {
            var best = Outcome.loss
            var refutations: [Reply] = []
            let replies = replies(s, action)
            // We see that they throw, but not which move: never prove a win by shielding only the nuke.
            for weShield in s.myShields > 0 ? [false, true] : [false] {
                var all = Outcome.win
                for reply in replies where reply.move == nil || reply.weShield == weShield {
                    let v = value(after: s, action, reply)
                    if v == .loss { refutations.append(reply) }
                    all = EndgameSolver.and(all, v)
                    if all == .loss && !collect { break }
                }
                best = EndgameSolver.or(best, all)
                if best == .win { break }
            }
            return (best, best == .win ? [] : refutations)
        }

        func value(after s: State, _ action: Action, _ reply: Reply) -> Outcome {
            guard !exhausted else { return .unknown }
            switch play(s, action, reply) {
            case .won: return .win
            case .lost: return .loss
            case .next(let next): return value(next)
            }
        }

        // MARK: Playing a stretch

        enum Result { case won, lost, next(State) }

        /// Plays from `s` with our `action` and their `reply` to the next decision point.
        func play(_ s: State, _ action: Action, _ reply: Reply) -> Result {
            segments += 1
            var s = s
            var startCooldown = [0, 0], carriedFast: [Int?] = [nil, nil]
            var myThrow: Int?
            switch action {
            case .throwMove(let k): myThrow = k
            case .keepGoing: break
            case .switchTo(let j):
                if s.mustPick {
                    s.active = j
                    s.mustPick = false
                    return .next(s)
                }
                // A fast move under way finishes on them first (its energy to the one going out); the newcomer
                // loses the swap's turn unless it came right after a charged move.
                let quick = 500 * ThreeVThreeBattle.quickSwapTurns
                if let pending = s.carried[0] {
                    ThreeVThreeBattle.land(fastMoveOf: &s.mine[s.active], on: &s.them)
                    s.theirHP = s.them.startHp
                    startCooldown[0] = max(quick + 500, pending.cooldown + quick)
                } else if !s.afterChargedMove {
                    startCooldown[0] = quick + 500
                }
                s.carried[0] = nil
                s.active = j
                s.switchUnlockAt = s.time + EndgameSolver.switchTimerMs
            }
            if let j = reply.switchTo {
                let quick = 500 * ThreeVThreeBattle.quickSwapTurns
                if let pending = s.carried[1] {
                    ThreeVThreeBattle.land(fastMoveOf: &s.them, on: &s.mine[s.active])
                    s.hp[s.active] = max(0, s.mine[s.active].startHp)
                    startCooldown[1] = max(quick + 500, pending.cooldown + quick)
                } else if !s.afterChargedMove {
                    startCooldown[1] = quick + 500
                }
                s.them.startHp = s.theirHP
                let incoming = s.theirBench[j]
                s.theirBench[j] = s.them
                s.them = incoming
                s.theirHP = incoming.startHp
                s.carried[1] = nil
                s.theirSwitchUnlockAt = s.time + EndgameSolver.switchTimerMs
            }
            for side in 0..<2 {
                guard let pending = s.carried[side] else { continue }
                carriedFast[side] = pending.elapsedTurns
                startCooldown[side] = pending.cooldown
            }

            var me = s.mine[s.active], them = s.them
            me.startHp = s.hp[s.active]
            them.startHp = s.theirHP
            me.startingShields = s.myShields
            them.startingShields = s.theirShields
            let battle = Battle(me, them, startTime: s.time)
            battle.carriedFastMove = carriedFast
            battle.startCooldown = startCooldown

            // Each side throws its chosen move the first turn it's free; otherwise fast moves.
            let pending = Throws(mine: myThrow, theirs: reply.move)
            for side in 0..<2 {
                battle.actionChooser[side] = { b, i in
                    guard let k = side == 0 ? pending.mine : pending.theirs else { return nil }
                    if side == 0 { pending.mine = nil } else { pending.theirs = nil }
                    return TimelineAction(type: .charged, actor: i, turn: b.turns, value: k, priority: b.pokemon[i].priority)
                }
            }
            let weShield = reply.weShield, theyShield = reply.theyShield
            battle.shieldOverride = { defender, _ in defender == 0 ? weShield : theyShield }

            // The next decision point: once both chosen throws are out, a charged move resolving, either side
            // reaching a new threshold, or our switch timer running out (with someone to swap to).
            let thresholds = [Self.thresholds(me), Self.thresholds(them)]
            let startEnergy = [me.startEnergy, them.startEnergy]
            let unlockAt = s.switchUnlockAt, startTime = s.time
            let canSwapLater = s.mine.indices.contains { $0 != s.active && s.hp[$0] > 0 } && unlockAt > startTime
            let theirUnlockAt = s.theirSwitchUnlockAt
            let theyCanSwapLater = !s.theirBench.isEmpty && theirUnlockAt > startTime
            battle.interruptCheck = { b in
                guard pending.mine == nil, pending.theirs == nil else { return false }
                if b.lastTurnHadChargedMove { return true }
                for side in 0..<2 {
                    let e = b.pokemon[side].energy
                    if thresholds[side].contains(where: { startEnergy[side] < $0 && $0 <= e }) { return true }
                }
                return (canSwapLater && b.time >= unlockAt) || (theyCanSwapLater && b.time >= theirUnlockAt)
            }
            battle.simulate()

            // Carry the state on, as `ThreeVThreeBattle` does between segments.
            let a = battle.pokemon[0], b = battle.pokemon[1]
            Self.carry(a, into: &s.mine[s.active])
            Self.carry(b, into: &s.them)
            s.hp[s.active] = max(0, a.hp)
            s.theirHP = max(0, b.hp)
            s.myShields = a.shields
            s.theirShields = b.shields
            s.time = battle.time
            s.afterChargedMove = battle.lastTurnHadChargedMove

            let anotherLeft = s.mine.indices.contains { $0 != s.active && s.hp[$0] > 0 }
            if b.hp <= 0 {
                guard a.hp > 0 || anotherLeft else { return .lost }
                if s.theirBench.isEmpty { return .won }
                s.theyMustPick = true
                s.carried = [nil, nil]
                s.afterChargedMove = false
                s.mustPick = a.hp <= 0
                return .next(s)
            }
            if a.hp <= 0 {
                guard anotherLeft else { return .lost }
                s.carried = [nil, nil]
                s.afterChargedMove = false
                s.mustPick = true
                return .next(s)
            }
            guard battle.interrupted, s.time <= 240_000 else { return .lost }
            s.carried = [battle.pendingFastMove(0).map { Pending(elapsedTurns: $0.elapsedTurns, cooldown: $0.cooldown) },
                         battle.pendingFastMove(1).map { Pending(elapsedTurns: $0.elapsedTurns, cooldown: $0.cooldown) }]
            return .next(s)
        }

        private final class Throws {
            var mine: Int?
            var theirs: Int?
            init(mine: Int?, theirs: Int?) { self.mine = mine; self.theirs = theirs }
        }

        /// Energy levels where a new choice opens up: each charged move's cost, two moves' worth, and full.
        private static func thresholds(_ p: BattlePokemon) -> [Int] {
            let costs = Set(p.chargedMoves.map(\.energy))
            var levels = costs
            for x in costs { for y in costs where x + y <= 100 { levels.insert(x + y) } }
            levels.insert(100)
            return levels.sorted()
        }

        private static func carry(_ post: BattlePokemon, into p: inout BattlePokemon) {
            p.hp = post.hp
            p.startHp = max(0, post.hp)
            p.startEnergy = post.energy
            p.startStatBuffs = post.statBuffs
            p.startDisguiseConsumed = post.hasDisguise && !post.disguiseActive
            p.startGulpMissileForm = post.gulpMissileForm
            p.startFormShifted = post.formShifted
        }

        // MARK: The line

        /// Our winning line from `s` after `first`, spelled out a few steps deep. They're played as a strong
        /// opponent would: shielding when they can, throwing their hardest-hitting move when they can afford it.
        /// When their shield call changes our next step, the other branch is noted.
        func line(from s: State, first: Action, maxSteps: Int = 5) -> [String] {
            var steps: [String] = []
            var state = s, action = first
            for _ in 0..<maxSteps {
                let replies = replies(state, action)
                guard let main = replies.first(where: { value(after: state, action, $0) == .win }) else { break }
                var text = describe(action, in: state)
                if case .throwMove = action, state.theirShields > 0 {
                    text += main.theyShield ? " (they shield)" : " (they tank it)"
                    var other = main
                    other.theyShield.toggle()
                    if let alt = nextAction(after: state, action, other), let next = nextAction(after: state, action, main),
                       alt != next, case .next(let altState) = play(state, action, other) {
                        text += "; if they \(main.theyShield ? "tank it" : "shield"): \(describe(alt, in: altState))"
                    }
                }
                if let move = main.move { text += " · they throw \(state.them.chargedMoves[move].name)" }
                if let j = main.switchTo { text += " · they switch to \(state.theirBench[j].speciesName)" }
                steps.append(text)
                guard case .next(var next) = play(state, action, main) else { break }
                if next.mustPick, let pick = next.mine.indices.first(where: { next.hp[$0] > 0 && value(picking: $0, in: next) == .win }) {
                    steps.append("\(next.mine[pick].speciesName) in")
                    next.active = pick
                    next.mustPick = false
                }
                if next.theyMustPick, !next.theirBench.isEmpty {
                    next.them = next.theirBench.removeFirst()
                    next.theirHP = next.them.startHp
                    next.theyMustPick = false
                    steps.append("\(next.them.speciesName) in for them")
                    _ = value(next)
                }
                guard let chosen = winning[Key(next)] else { break }
                state = next
                action = chosen
            }
            return steps
        }

        private func value(picking j: Int, in s: State) -> Outcome {
            var next = s
            next.active = j
            next.mustPick = false
            return value(next)
        }

        private func nextAction(after s: State, _ action: Action, _ reply: Reply) -> Action? {
            guard case .next(var next) = play(s, action, reply) else { return nil }
            if next.mustPick { return nil }
            next.mustPick = false
            return value(next) == .win ? winning[Key(next)] : nil
        }

        private func describe(_ action: Action, in s: State) -> String { EndgameSolver.describe(action, in: s) }
    }

    /// The state in a line, for logs: each of ours (HP/max, energy; * = active), theirs, shields, switch timer.
    static func summary(_ s: State) -> String {
        let mine = s.mine.indices.map { i in
            "\(i == s.active ? "*" : "")\(s.mine[i].speciesName) \(s.hp[i])/\(s.mine[i].stats.hp) \(s.mine[i].startEnergy)e"
        }
        return mine.joined(separator: ", ") + " vs \(s.them.speciesName) \(s.theirHP)/\(s.them.stats.hp) \(s.them.startEnergy)e"
            + " · shields \(s.myShields)–\(s.theirShields)" + (s.switchUnlockAt > s.time ? " · swap in \((s.switchUnlockAt - s.time) / 1000)s" : "")
    }

    static func describe(_ action: Action, in s: State) -> String {
        switch action {
        case .throwMove(let k): return s.mine[s.active].chargedMoves[k].name
        case .keepGoing: return "fast moves"
        case .switchTo(let j): return "swap to \(s.mine[j].speciesName)"
        }
    }

    // MARK: - The call

    /// The endgame call for the HUD.
    struct Call: Sendable, Equatable {
        /// "Only win con: Meteor Mash (they shield) → Earthquake", "No win con: …".
        var text: String
        /// What the search took as given: their energy and moveset (both beliefs).
        var assumes: String
        /// True: a line wins against every reply; false: none does; nil: the search ran out first.
        var winnable: Bool?
        /// Their energy is a belief (the tracker's count runs high): with a win con, how high it can go and the
        /// con still hold; without one, how low it would have to be for one to exist, and that line.
        var energyNote: String?
        /// A winning ready throw when continuing with fast moves is proven to lose in this position.
        /// The driver may use it only while the input position is still current.
        var requiredThrow: String?
        /// A proven first action, interpreted by name rather than a transient simulation index.
        var action: Directive? = nil
    }

    enum Directive: Sendable, Equatable {
        case throwMove(String)
        case farm
        case switchTo(String)
    }

    /// Words for `analysis` of `state`.
    static func call(_ analysis: Analysis, state: State, energyLimit: Int? = nil, limitLine: [String] = []) -> Call {
        let them = state.them
        let activeAssumptions = "\(them.speciesName) at \(them.startEnergy) energy, \(them.chargedMoves.map(\.name).joined(separator: "/"))"
            + (state.theirShields > 0 ? ", \(state.theirShields) shield\(state.theirShields == 1 ? "" : "s")" : ", no shields")
        let bench = state.theirBench.map { "\($0.speciesName) \($0.startHp) HP / \($0.startEnergy) energy" }.joined(separator: "; ")
        let assumes = bench.isEmpty ? activeAssumptions : "\(activeAssumptions); bench: \(bench)"
        let wins = analysis.wins
        if !wins.isEmpty {
            var text = "\(wins.count == 1 && !analysis.options.contains(where: { $0.outcome == .unknown }) ? "Only win con" : "Win con"): \(analysis.line.joined(separator: " → "))"
            let others = wins.dropFirst().map { describe($0.action, in: state) }
            if !others.isEmpty { text += " (also wins: \(others.joined(separator: ", ")) first)" }
            var note: String?
            if let limit = energyLimit, limit < 100 { note = "holds while \(them.speciesName) has ≤\(limit) energy" }
            let holdingLoses = analysis.options.contains { $0.action == .keepGoing && $0.outcome == .loss }
            let winningThrows = wins.compactMap { option -> BattleMove? in
                guard case .throwMove(let k) = option.action else { return nil }
                return state.mine[state.active].chargedMoves[k]
            }
            let required = holdingLoses ? winningThrows.min { $0.energy < $1.energy }?.name : nil
            let action: Directive? = wins.first.map {
                switch $0.action {
                case .throwMove(let k): .throwMove(state.mine[state.active].chargedMoves[k].name)
                case .keepGoing: .farm
                case .switchTo(let j): .switchTo(state.mine[j].speciesName)
                }
            }
            return Call(text: text, assumes: assumes, winnable: true, energyNote: note, requiredThrow: required, action: action)
        }
        if analysis.options.contains(where: { $0.outcome == .unknown }) {
            return Call(text: "Win con: unclear (search ran out after \(analysis.segments) stretches)", assumes: assumes, winnable: nil)
        }
        // None: the choice that loses to the fewest replies, and what they'd have to get wrong.
        var text = "No win con: \(them.speciesName) wins every line"
        if let best = analysis.options.min(by: { $0.refutations.count < $1.refutations.count }) {
            let beaten = Set(best.refutations.map { reply -> String in
                var parts: [String] = []
                if let j = reply.switchTo { return "switch to \(state.theirBench[j].speciesName)" }
                if case .throwMove = best.action, state.theirShields > 0 { parts.append(reply.theyShield ? "shield" : "tank it") }
                parts.append(reply.move.map { "throw \(them.chargedMoves[$0].name)" } ?? "keep fast-moving")
                return parts.joined(separator: " and ")
            }).sorted()
            text += " — best try \(describe(best.action, in: state)), beaten if they \(beaten.joined(separator: " or "))"
        }
        let note = energyLimit.map { "a win con exists if \(them.speciesName) has ≤\($0) energy: \(limitLine.joined(separator: " → "))" }
        return Call(text: text, assumes: assumes, winnable: false, energyNote: note)
    }

    /// The memo key: everything that decides what happens next.
    private struct Key: Hashable {
        var hp: [Int]
        var energy: [Int]
        var buffs: [Int]
        var active: Int
        var theirHP: Int
        var theirEnergy: Int
        var theirBuffs: [Int]
        var shields: Int
        var time: Int
        var unlock: Int
        var carried: [Pending?]
        var afterChargedMove: Bool
        var theirBench: [String]
        var theirUnlock: Int
        var forms: [String]
        var theirSpecies: String

        init(_ s: State) {
            hp = s.hp
            energy = s.mine.map(\.startEnergy)
            buffs = s.mine.flatMap(\.startStatBuffs)
            active = s.active
            theirHP = s.theirHP
            theirEnergy = s.them.startEnergy
            theirBuffs = s.them.startStatBuffs
            shields = s.myShields * 4 + s.theirShields
            time = s.time / 500
            unlock = max(0, s.switchUnlockAt - s.time) / 500
            carried = s.carried
            afterChargedMove = s.afterChargedMove
            theirBench = s.theirBench.map {
                "\($0.speciesId)|\($0.startHp)|\($0.startEnergy)|\($0.startStatBuffs)|\($0.startDisguiseConsumed)|\($0.startFormShifted)|\($0.startGulpMissileForm)"
            }
            theirUnlock = max(0, s.theirSwitchUnlockAt - s.time) / 500
            theirSpecies = s.them.speciesId
            forms = (s.mine + [s.them]).map {
                "\($0.startDisguiseConsumed)|\($0.startFormShifted)|\($0.startGulpMissileForm)"
            }
        }
    }
}
