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
    static let names = featureIndices.map { BeliefSwitchLab.names[$0] } + PublicOpponentStyleState.featureNames +
        ["decision_throw", "decision_shield", "decision_switch", "shield_opportunity", "switch_timing_available"]

    let lab: BeliefSwitchLab
    let policy: PolicyMLP
    let observer: PublicOpponentStyleObserver
    let ledger = SwitchLabLedger()
    let deterministic: Bool
    var rng: SplitMix64
    var own: [KnownCombatantState]
    var active = 0
    var transitions: [Transition] = []
    var decisionCounts: [String: Int] = [:]

    init(path: String, team: [BattlePokemon], side: Int, lab: BeliefSwitchLab, seed: UInt64, deterministic: Bool) throws {
        let header = try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [String: Any]
        guard header?["modelKind"] as? String == "public-battle-ppo-v1",
              (header?["b3"] as? [Double])?.count == 4 else {
            throw PolicyMLP.LoadError.malformed
        }
        self.policy = try PolicyMLP(contentsOf: URL(fileURLWithPath: path), expectedFeatures: Self.names)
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
            kinds.map { $0 == input.kind ? 1.0 : 0.0 } + [Double(input.opportunity) / 20, input.kind == "switch" ? 1 : 0]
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

    func decide(_ input: Input) -> Int {
        decisionCounts[input.kind, default: 0] += 1
        guard input.legal.count > 1 else { return input.legal[0] }
        let result = distribution(input)
        let chosen: Int
        if deterministic {
            chosen = input.legal.max { result.p[$0] < result.p[$1] } ?? input.legal[0]
        } else {
            let draw = Double(rng.next() >> 11) / 9007199254740992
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
        let action = decide(Input(observation: observation, kind: "throw", legal: [0] + ready.map { $0 + 1 }, opportunity: 0))
        return chargedAction(battle, index, action == 0 ? nil : action - 1)
    }

    func shield(_ prompt: PublicShieldPrompt) -> Bool {
        update(prompt.own)
        active = own.firstIndex { $0.species == prompt.own.species } ?? 0
        let observation = observation(species: prompt.opponentSpecies, hp: prompt.opponentHPBar,
            ownShields: prompt.ownShields, opponentShields: prompt.opponentShields,
            others: prompt.opponentOthers, clock: prompt.clock)
        return decide(Input(observation: observation, kind: "shield", legal: prompt.ownShields > 0 ? [0, 1] : [0],
                            opportunity: prompt.opportunity)) == 1
    }

    func switchAction(_ context: SwitchContext) -> SwitchDecision {
        let hp = context.opponent.startHp > 0 ? context.opponent.startHp : context.opponent.stats.hp
        observer.visible(species: context.opponent.speciesId,
            hp: (10 * Double(hp) / Double(max(1, context.opponent.stats.hp))).rounded() / 10,
            shields: context.opponentShields, clock: context.time)
        let observation = ledger.snapshot(context, styleMemory: observer.state)
        own = observation.own
        active = observation.active
        return SwitchObservation.decision(for: decide(Input(observation: observation, kind: "switch",
            legal: observation.legal, opportunity: 0)), context)
    }

    static func run() throws {
        guard let path = stringFlag("--out") else { fatalError("--out required") }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if CommandLine.arguments.contains("--agent-schema") {
            try encoder.encode(["featureNames": names]).write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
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
        let deterministic = CommandLine.arguments.contains("--agent-evaluate")
        var agents: [Int: PublicBattleAgent] = [:]
        agents[actor] = try PublicBattleAgent(path: policy, team: actor == 0 ? a : b, side: actor,
            lab: lab, seed: seed, deterministic: deterministic)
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
            return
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
        struct Episode: Encodable {
            let score: Double
            let featureNames: [String]
            let transitions: [Transition]
            let decisionCounts: [String: Int]
        }
        guard let agent = agents[actor] else { fatalError("missing learner") }
        try encoder.encode(Episode(score: score, featureNames: names,
            transitions: deterministic && !CommandLine.arguments.contains("--agent-collect") ? [] : agent.transitions,
            decisionCounts: agent.decisionCounts))
            .write(to: URL(fileURLWithPath: path), options: .withoutOverwriting)
    }
}
