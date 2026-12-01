import BattleCore
import Foundation

/// Outcome-trained research policy. Its input consists only of our known team,
/// visible opponents and public event history, with no teacher action hints.
final class PublicBattleAgent {
    struct Input: Codable {
        let observation: SwitchLabObservation
        let kind: String
        let legal: [Int]
        let opportunity: Int
        /// The coach's choice here (`--agent-hints`): an input, so the net starts as the coach and learns corrections.
        var coach: Int? = nil
    }
    struct Transition: Encodable {
        let input: Input
        let x: [Double]
        let a: Int
        let lp: Double
        let value: Double
    }
    static let kinds = ["throw", "shield", "switch"]
    static let featureIndices = BeliefSwitchLab.names.indices.filter { !BeliefSwitchLab.names[$0].hasPrefix("base_") }
    /// `--agent-hints`: the coach's choice is an input (`Input.coach`), one-hot.
    static let usesHints = CommandLine.arguments.contains("--agent-hints")
    static let names = featureIndices.map { BeliefSwitchLab.names[$0] } + PublicOpponentStyleState.featureNames +
        ["decision_throw", "decision_shield", "decision_switch", "shield_opportunity", "switch_timing_available"] +
        (usesHints ? ["coach_action_0", "coach_action_1", "coach_action_2"] : [])

    let lab: BeliefSwitchLab
    let policy: PolicyMLP
    let observer: PublicOpponentStyleObserver
    let ledger = SwitchLabLedger()
    let deterministic: Bool
    let qMargin: Double?
    /// Per decision kind margins overriding `qMargin` (a kind can be switched off with a large one).
    let kindMargins: [String: Double]
    /// Research control: cap q-margin changes per battle; nil keeps the usual policy.
    let maximumOverrides: Int?
    private(set) var policyOverrides = 0
    var rng: SplitMix64
    var own: [KnownCombatantState]
    var active = 0
    var transitions: [Transition] = []
    var decisionCounts: [String: Int] = [:]
    /// Coach mode: the coach (`PublicChampionPilot`) picks every action; transitions record its choices
    /// with this agent's features, for behavior cloning.
    var followsCoach = false
    /// Branch replays: the action to force at a multi-choice decision, by its index.
    var forced: [Int: Int] = [:]
    /// Multi-choice decisions so far (the index `forced` uses).
    var choiceIndex = 0
    /// Counterfactual rollout control: keep the original prefix, then sample a
    /// fresh continuation after the selected multi-choice decision.
    var continuation: (after: Int, seed: UInt64)?

    init(path: String, team: [BattlePokemon], side: Int, lab: BeliefSwitchLab, seed: UInt64, deterministic: Bool) throws {
        let header = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
        guard header?["modelKind"] as? String == "public-battle-ppo-v1",
              (header?["b3"] as? [Double])?.count == 4 else {
            throw PolicyMLP.LoadError.malformed
        }
        self.policy = try PolicyMLP(contentsOf: URL(fileURLWithPath: path), expectedFeatures: Self.names)
        // A value policy (rl/coach_iteration.py): outputs are each action's expected result; keep the coach's
        // choice unless another beats it by the margin.
        self.qMargin = header?["decision"] as? String == "q-margin" ? header?["margin"] as? Double : nil
        self.kindMargins = header?["kindMargins"] as? [String: Double] ?? [:]
        if let limit = header?["maximumOverrides"] {
            guard let count = limit as? Int, count >= 0 else { throw PolicyMLP.LoadError.malformed }
            self.maximumOverrides = count
        } else {
            self.maximumOverrides = nil
        }
        self.lab = lab
        self.observer = PublicOpponentStyleObserver(side: side, publicMoves: lab.stylePublicMoves)
        self.rng = SplitMix64(state: seed)
        self.deterministic = deterministic
        self.own = team.map { member in
            KnownCombatantState(species: member.speciesId, fast: member.fastMove.moveId,
                charged: member.chargedMoves.map(\.moveId), attack: member.stats.atk, defense: member.stats.def,
                maxHP: member.stats.hp, hp: 1, energy: member.startEnergy, buffs: member.startStatBuffs, alive: true)
        }
    }

    static func features(_ input: Input, lab: BeliefSwitchLab) -> [Double] {
        precondition(kinds.contains(input.kind) && !input.legal.isEmpty && Set(input.legal).count == input.legal.count)
        precondition(input.legal.allSatisfy { (0..<3).contains($0) } && (input.kind != "shield" || !input.legal.contains(2)))
        let base = lab.features(input.observation, includeBaseline: false)
        let x = featureIndices.map { base[$0] } +
            (input.observation.styleMemory?.features ?? Array(repeating: 0, count: PublicOpponentStyleState.featureNames.count)) +
            kinds.map { $0 == input.kind ? 1.0 : 0.0 } + [Double(input.opportunity) / 20, input.kind == "switch" ? 1 : 0] +
            (usesHints ? (0..<3).map { input.coach == $0 ? 1.0 : 0.0 } : [])
        precondition(x.count == names.count && x.allSatisfy(\.isFinite))
        return x
    }

    func distribution(_ input: Input) -> (x: [Double], p: [Double], value: Double) {
        let x = Self.features(input, lab: lab)
        let logits = policy.forward(x)
        precondition(logits.count == 4 && logits.allSatisfy(\.isFinite))
        let maximum = input.legal.map { logits[$0] }.max() ?? 0
        var p = (0..<3).map { input.legal.contains($0) ? exp(logits[$0] - maximum) : 0 }
        let total = p.reduce(0, +)
        p = p.map { $0 / total }
        return (x, p, logits[3])
    }

    func decide(_ input: Input, coach: Int? = nil) -> Int {
        decisionCounts[input.kind, default: 0] += 1
        guard input.legal.count > 1 else { return input.legal[0] }
        let result = distribution(input)
        let index = choiceIndex
        choiceIndex += 1
        if let continuation, index == continuation.after + 1 {
            rng = SplitMix64(state: continuation.seed)
            self.continuation = nil
        }
        // Consume the same stochastic draw for an audited forced choice. This
        // keeps later draws aligned with the unmodified learner's replay.
        let stochasticDraw = deterministic ? 0 : Double(rng.next() >> 11) / 9007199254740992
        var chosen: Int
        if let forcedAction = forced[index] {
            precondition(input.legal.contains(forcedAction), "forced action is illegal at the requested decision")
            chosen = forcedAction
        } else if followsCoach, let coach {
            chosen = input.legal.contains(coach) ? coach : input.legal[0]
        } else if let margin = kindMargins[input.kind] ?? qMargin, let coach = input.coach, input.legal.contains(coach) {
            let q = policy.forward(result.x)
            let best = input.legal.max { q[$0] < q[$1] } ?? coach
            let withinBudget = maximumOverrides.map { policyOverrides < $0 } ?? true
            chosen = withinBudget && q[best] - q[coach] > margin ? best : coach
            if chosen != coach { policyOverrides += 1 }
        } else if deterministic {
            chosen = input.legal.max { result.p[$0] < result.p[$1] } ?? input.legal[0]
        } else {
            let draw = stochasticDraw
            var cumulative = 0.0
            var sampled = input.legal.last ?? 0
            for action in input.legal {
                cumulative += result.p[action]
                if draw < cumulative { sampled = action; break }
            }
            chosen = sampled
        }
        transitions.append(Transition(input: input, x: result.x, a: chosen,
                                      lp: log(max(result.p[chosen], 1e-300)), value: result.value))
        return chosen
    }

    func update(_ member: KnownCombatantState) {
        guard let index = own.firstIndex(where: { $0.species == member.species }) else {
            preconditionFailure("own member outside known roster")
        }
        own[index] = member
    }

    func observation(species: String, hp: Double, ownShields: Int, opponentShields: Int,
                     others: Int, clock: Int) -> SwitchLabObservation {
        observer.visible(species: species, hp: hp, shields: opponentShields, clock: clock)
        let old = ledger.seen[species]
        let seen = SwitchLabObservation.Seen(species: species, hpBar: hp, charged: old?.charged ?? [], knownFainted: false)
        ledger.seen[species] = seen
        return SwitchLabObservation(own: own, active: active, ownShields: ownShields,
            opponentShields: opponentShields, opponent: seen, history: ledger.seen.values.sorted { $0.species < $1.species },
            opponentOthers: others, mandatory: false, locked: false, clock: clock,
            timing: .init(ownCooldown: 0, opponentCooldown: 0, ownFast: nil, opponentFast: nil, afterChargedMove: false),
            trackerMemory: nil, styleMemory: observer.state)
    }

    func throwAction(_ battle: Battle, _ index: Int, _ view: BlindView) -> TimelineAction? {
        let me = KnownCombatantState(battle.pokemon[index])
        update(me)
        active = own.firstIndex { $0.species == me.species } ?? 0
        view.ownBench?.forEach { update(KnownCombatantState($0)) }
        ledger.observe(view)
        let hp = (10 * Double(view.opponent.hp) / Double(max(1, view.opponent.stats.hp))).rounded() / 10
        let observation = observation(species: view.opponent.speciesId, hp: hp,
            ownShields: battle.pokemon[index].shields, opponentShields: view.opponent.shields,
            others: view.opponentOthersAlive, clock: battle.time)
        let ready = battle.pokemon[index].chargedMoves.indices.filter { battle.pokemon[index].chargedMoves[$0].energy <= me.energy }
        var coach: Int?
        if followsCoach || Self.usesHints, let champion = lab.champion, let seen = ledger.seen[view.opponent.speciesId] {
            coach = champion.throwAction(me, opponent: seen, ownShields: battle.pokemon[index].shields,
                opponentShields: view.opponent.shields, ownBench: view.ownBench?.map { KnownCombatantState($0) } ?? [],
                opponentOthers: view.opponentOthersAlive, lab: lab).map { $0 + 1 } ?? 0
        }
        let action = decide(Input(observation: observation, kind: "throw", legal: [0] + ready.map { $0 + 1 }, opportunity: 0, coach: coach), coach: coach)
        return chargedAction(battle, index, action == 0 ? nil : action - 1)
    }

    func shield(_ prompt: PublicShieldPrompt) -> Bool {
        update(prompt.own)
        active = own.firstIndex { $0.species == prompt.own.species } ?? 0
        let observation = observation(species: prompt.opponentSpecies, hp: prompt.opponentHPBar,
            ownShields: prompt.ownShields, opponentShields: prompt.opponentShields,
            others: prompt.opponentOthers, clock: prompt.clock)
        let coach = followsCoach || Self.usesHints ? lab.champion.map { $0.shield(prompt, seen: ledger.seen[prompt.opponentSpecies]?.charged ?? [], lab: lab) ? 1 : 0 } : nil
        return decide(Input(observation: observation, kind: "shield", legal: prompt.ownShields > 0 ? [0, 1] : [0],
                            opportunity: prompt.opportunity, coach: coach), coach: coach) == 1
    }

    func switchAction(_ context: SwitchContext) -> SwitchDecision {
        let hp = context.opponent.startHp > 0 ? context.opponent.startHp : context.opponent.stats.hp
        observer.visible(species: context.opponent.speciesId,
            hp: (10 * Double(hp) / Double(max(1, context.opponent.stats.hp))).rounded() / 10,
            shields: context.opponentShields, clock: context.time)
        let observation = ledger.snapshot(context, styleMemory: observer.state)
        own = observation.own
        active = observation.active
        let coach = followsCoach || Self.usesHints ? lab.baseline(observation) : nil
        return SwitchObservation.decision(for: decide(Input(observation: observation, kind: "switch",
            legal: observation.legal, opportunity: 0, coach: coach), coach: coach), context)
    }

    static func run() throws {
        guard let path = stringFlag("--out") else { fatalError("--out required") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if CommandLine.arguments.contains("--agent-schema") {
            struct Schema: Encodable {
                let featureNames = PublicBattleAgent.names
                let rulesVersion = BattleRules.version
                let switchCooldownMilliseconds = BattleRules.switchCooldownMilliseconds
            }
            try encoder.encode(Schema()).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            return
        }
        guard let policy = stringFlag("--agent-policy"), CommandLine.arguments.contains("--belief-champion") else {
            fatalError("--agent-policy and --belief-champion required")
        }
        let lab = try BeliefSwitchLab(catalog: Array(pool), worlds: 1, seed: 1, weights: nil)
        let setup = makeBlindSetup(teamCount: 2, seed: 1, offMeta: 0)
        let seat = flagValue("--seat", default: 0)
        let actor = flagValue("--agent-actor", default: 0)
        guard (0...1).contains(actor), (0...1).contains(seat), let a = setup.team(seat), let b = setup.team(1 - seat) else {
            fatalError("invalid agent matchup")
        }
        let seed = UInt64(flagValue("--agent-seed", default: 1))
        let deterministic = CommandLine.arguments.contains("--agent-evaluate") || CommandLine.arguments.contains("--agent-branch")
        let coachMode = CommandLine.arguments.contains("--agent-coach")
        let auditChoices: [Int: Int]
        if let choicesPath = stringFlag("--agent-force-choices") {
            guard !CommandLine.arguments.contains("--agent-branch"),
                  !CommandLine.arguments.contains("--agent-stochastic-branch") else {
                fatalError("audit choices cannot be combined with branch collection")
            }
            auditChoices = try JSONDecoder().decode([Int: Int].self, from: Data(contentsOf: URL(fileURLWithPath: choicesPath)))
            guard auditChoices.keys.allSatisfy({ $0 >= 0 }), auditChoices.values.allSatisfy({ (0...2).contains($0) }) else {
                fatalError("invalid audit choice index or action")
            }
        } else {
            auditChoices = [:]
        }
        func play(forced: [Int: Int], continuation: (after: Int, seed: UInt64)? = nil) throws -> (score: Double, agent: PublicBattleAgent) {
        var agents: [Int: PublicBattleAgent] = [:]
        agents[actor] = try PublicBattleAgent(path: policy, team: actor == 0 ? a : b, side: actor,
            lab: lab, seed: seed, deterministic: deterministic)
        agents[actor]?.followsCoach = coachMode
        agents[actor]?.forced = forced.merging(auditChoices) { _, audited in audited }
        agents[actor]?.continuation = continuation
        if let opponent = stringFlag("--agent-opponent-policy") {
            agents[1 - actor] = try PublicBattleAgent(path: opponent, team: actor == 0 ? b : a,
                side: 1 - actor, lab: lab, seed: seed ^ 0xA671, deterministic: deterministic)
        }
        if let query = stringFlag("--agent-query"), let agent = agents[actor] {
            let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: URL(fileURLWithPath: query)))
            let distribution = agent.distribution(input)
            struct Query: Encodable { let x: [Double]; let p: [Double]; let value: Double }
            try encoder.encode(Query(x: distribution.x, p: distribution.p, value: distribution.value))
                .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            exit(0)
        }
        var battle = ThreeVThreeBattle(teamA: a, teamB: b, switchPolicy: .teamOrder,
            optimalShields: false, voluntarySwitching: true)
        let opponentStyle = stringFlag("--agent-opponent") ?? "balanced"
        guard ["balanced", "pressure", "patient", "champion"].contains(opponentStyle) else { fatalError("invalid opponent style") }
        lab.installPolicies(&battle, learner: false, opponentStyle: opponentStyle, learnerSide: actor)
        let originalShields = battle.publicShieldDecisionHook
        let originalSwitches = battle.switchDecisionHook
        let originalEvents = battle.publicObservationHook
        for (side, agent) in agents {
            battle.blindPlayers[side] = { battle, index, view in
                var visible = view
                if CommandLine.arguments.contains("--agent-hidden-view-control") {
                    // Audit only: poison private contents of the view copy,
                    // preserving the visible HP/species/shields and real game.
                    visible.opponent.energy = 99
                    visible.opponent.chargedMoves = []
                }
                return agent.throwAction(battle, index, visible)
            }
        }
        battle.publicObservationHook = { event in
            originalEvents?(event)
            for agent in agents.values { agent.observer.observe(event) }
        }
        battle.publicShieldDecisionHook = { prompt in agents[prompt.side]?.shield(prompt) ?? originalShields?(prompt) ?? false }
        battle.switchDecisionHook = { context in agents[context.side]?.switchAction(context) ?? originalSwitches?(context) ?? .stay }
        let result = battle.run()
        let score = result.winner == .tie ? 0.5 : result.winner == (actor == 0 ? .teamA : .teamB) ? 1.0 : 0.0
        guard let agent = agents[actor] else { fatalError("missing learner") }
        return (score, agent)
        }
        let (score, agent) = try play(forced: [:])
        let stochasticBranches = stringFlag("--agent-stochastic-branch").flatMap(Int.init)
        if let branches = stochasticBranches ?? stringFlag("--agent-branch").flatMap(Int.init) {
            // Each sampled multi-choice decision, every legal action: the same game replayed with that action
            // forced (everything else deterministic), so the outcomes differ only by that choice.
            struct Label: Encodable {
                let x: [Double]; let kind: String; let legal: [Int]; let base: Int; let q: [Double?]; let clock: Int
                let decisionIndex: Int
                var rolloutScores: [[Double?]]? = nil
            }
            struct Branched: Encodable {
                let rulesVersion = BattleRules.version
                let score: Double; let featureNames: [String]; let decisions: Int; let labels: [Label]
                let replays: Int; let prefixMismatches: Int
                let stochastic: Bool
                let continuations: Int
            }
            let worlds = flagValue("--agent-worlds", default: 0)
            let branchKind = stringFlag("--agent-branch-kind")
            let continuations = flagValue("--agent-replay-continuations", default: 1)
            guard branches >= 0, worlds >= 0, (1...16).contains(continuations),
                  stochasticBranches == nil ? continuations == 1 : worlds == 0 && !deterministic,
                  branchKind.map({ Self.kinds.contains($0) }) ?? true else {
                fatalError("invalid branch count, world count or decision kind")
            }
            var rng = SplitMix64(state: seed ^ 0xB4A9C4)
            var indices = agent.transitions.indices.filter { branchKind == nil || agent.transitions[$0].input.kind == branchKind }
            for i in stride(from: indices.count - 1, through: 1, by: -1) { indices.swapAt(i, rng.next(below: i + 1)) }
            var labels: [Label] = [], replays = 0, mismatches = 0
            for k in indices.prefix(branches).sorted() {
                let t = agent.transitions[k]
                var q: [Double?] = [nil, nil, nil]
                var rolloutScores = Array(repeating: Array<Double?>(repeating: nil, count: 3), count: continuations)
                q[t.a] = score
                if worlds > 0 {
                    // Public-belief worlds rebuilt from the observation, every legal action in each (`rootValues`).
                    q = lab.rootValues(t.input.observation, kind: t.input.kind, legal: t.input.legal, worlds: worlds,
                                       opponentStyle: stringFlag("--agent-opponent") ?? "balanced", seed: seed ^ UInt64(k + 1) &* 0x9E3779B97F4A7C15)
                    replays += worlds * t.input.legal.count
                    labels.append(Label(x: t.x, kind: t.input.kind, legal: t.input.legal, base: t.a, q: q,
                                        clock: t.input.observation.clock, decisionIndex: k))
                    continue
                }
                if stochasticBranches != nil {
                    let control = try play(forced: [k: t.a])
                    replays += 1
                    if control.score != score || control.agent.transitions.count != agent.transitions.count ||
                        !zip(control.agent.transitions, agent.transitions).allSatisfy({ pair in pair.0.x == pair.1.x && pair.0.a == pair.1.a }) {
                        mismatches += 1
                    }
                }
                for alternative in t.input.legal {
                    var outcomes: [Double] = []
                    for rollout in 0..<continuations {
                        if rollout == 0 && alternative == t.a {
                            outcomes.append(score)
                            rolloutScores[rollout][alternative] = score
                            continue
                        }
                        let fresh: (after: Int, seed: UInt64)? = rollout == 0 ? nil :
                            (k, seed ^ UInt64(k + 1) &* 0x9E3779B97F4A7C15 ^ UInt64(rollout) &* 0xD1B54A32D192ED03)
                        let replay = try play(forced: [k: alternative], continuation: fresh)
                        replays += 1
                        // Every state/action before the fork must reproduce, including stochastic draws.
                        guard replay.agent.transitions.count > k,
                              replay.agent.transitions[k].x == t.x,
                              replay.agent.transitions[k].input.legal == t.input.legal,
                              replay.agent.transitions[k].a == alternative,
                              zip(replay.agent.transitions.prefix(k), agent.transitions.prefix(k))
                                .allSatisfy({ pair in pair.0.x == pair.1.x && pair.0.a == pair.1.a }) else {
                            mismatches += 1
                            continue
                        }
                        outcomes.append(replay.score)
                        rolloutScores[rollout][alternative] = replay.score
                    }
                    if outcomes.count == continuations { q[alternative] = outcomes.reduce(0, +) / Double(continuations) }
                }
                labels.append(Label(x: t.x, kind: t.input.kind, legal: t.input.legal, base: t.a, q: q,
                                    clock: t.input.observation.clock, decisionIndex: k, rolloutScores: rolloutScores))
            }
            try encoder.encode(Branched(score: score, featureNames: names, decisions: agent.transitions.count, labels: labels,
                                        replays: replays, prefixMismatches: mismatches,
                                        stochastic: stochasticBranches != nil, continuations: continuations))
                .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
            return
        }
        struct Episode: Encodable {
            let rulesVersion = BattleRules.version
            let score: Double
            let featureNames: [String]
            let transitions: [Transition]
            let decisionCounts: [String: Int]
            let policyOverrides: Int
        }
        try encoder.encode(Episode(score: score, featureNames: names,
            transitions: deterministic && !CommandLine.arguments.contains("--agent-collect") && !coachMode ? [] : agent.transitions,
            decisionCounts: agent.decisionCounts, policyOverrides: agent.policyOverrides))
            .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}
