import BattleCore
import Foundation

/// Archived champion weights under an explicit public-information projection.
/// All opponent-dependent move caches are recomputed against public priors.
/// This adapter is a new policy, not a replay of the privileged archived champion.
struct PublicChampionPilot {
    let switches: SwitchPolicyNet
    let shields: ShieldPolicyNet
    let throwPlayer: BlindPlayer

    init(directory: String) throws {
        switches = try SwitchPolicyNet(contentsOf: URL(fileURLWithPath: "\(directory)/switch_policy.json"))
        shields = try ShieldPolicyNet(contentsOf: URL(fileURLWithPath: "\(directory)/shield_policy.json"))
        let chain = (0..<3).map { "\(directory)/throw_base_\($0).json" }.joined(separator: ",")
        throwPlayer = try throwChain(chain, margin: 40)
    }

    func pair(_ own: KnownCombatantState, opponent: SwitchLabObservation.Seen,
              ownShields: Int, opponentShields: Int, lab: BeliefSwitchLab) -> (BattlePokemon, BattlePokemon) {
        var me = lab.ownPokemon(own), them = lab.prior(opponent)
        me.startingShields = ownShields
        them.startingShields = opponentShields
        // Fixed broad-prior mean: never read simulator opponent energy or IVs.
        them.startEnergy = 40
        me.reset(opponent: them)
        them.reset(opponent: me)
        me.refreshMoves(opponent: them)
        return (me, them)
    }

    func switchAction(_ observation: SwitchLabObservation, lab: BeliefSwitchLab) -> Int {
        let team = observation.own.map { lab.ownPokemon($0) }
        var opponent = lab.prior(observation.opponent)
        opponent.startEnergy = 40
        let safe = lab.safeBaseline(observation)
        var context = SwitchContext(side: 0, team: team,
            fainted: Set(observation.own.indices.filter { !observation.own[$0].alive }),
            active: observation.active, opponent: opponent, teamShields: observation.ownShields,
            opponentShields: observation.opponentShields, time: observation.clock,
            opponentLocked: observation.locked, mandatory: observation.mandatory)
        context.suggestion = .some(safe == 0 ? nil : observation.target(safe))
        context.timing = observation.timing
        switch switches.decide(context) {
        case .stay: return observation.mandatory ? safe : 0
        case .switchTo(let target): return observation.backups.firstIndex(of: target).map { $0 + 1 } ?? safe
        case .heuristic: return safe
        }
    }

    func throwAction(_ own: KnownCombatantState, opponent: SwitchLabObservation.Seen, ownShields: Int,
                     opponentShields: Int, ownBench: [KnownCombatantState], opponentOthers: Int,
                     lab: BeliefSwitchLab) -> Int? {
        let (me, them) = pair(own, opponent: opponent, ownShields: ownShields, opponentShields: opponentShields, lab: lab)
        let battle = Battle(me, them)
        let view = BlindView(opponent: them, opponentSeenMoves: opponent.charged, opponentsRevealed: 1,
            myOthersAlive: ownBench.count, opponentOthersAlive: opponentOthers,
            ownBench: ownBench.map { lab.ownPokemon($0) })
        let action = throwPlayer(battle, 0, view)
        return action?.type == .charged ? action?.value : nil
    }

    func shield(_ prompt: PublicShieldPrompt, seen: [String], lab: BeliefSwitchLab) -> Bool {
        shieldLogit(prompt.own, opponent: .init(species: prompt.opponentSpecies, hpBar: prompt.opponentHPBar,
            charged: seen, knownFainted: false), ownShields: prompt.ownShields,
            opponentShields: prompt.opponentShields, ownOthers: prompt.ownOthers,
            opponentOthers: prompt.opponentOthers, ownOthersHP: prompt.ownOthersHP,
            clock: prompt.clock, opportunity: prompt.opportunity, lab: lab) > 0
    }

    func shieldLogit(_ own: KnownCombatantState, opponent: SwitchLabObservation.Seen, ownShields: Int,
                     opponentShields: Int, ownOthers: Int, opponentOthers: Int, ownOthersHP: Double,
                     clock: Int, opportunity: Int, lab: BeliefSwitchLab) -> Double {
        let (me, attacker) = pair(own, opponent: opponent, ownShields: ownShields, opponentShields: opponentShields, lab: lab)
        let context = ShieldObservation.context(defenderOthers: ownOthers, attackerOthers: opponentOthers, defenderOthersHP: ownOthersHP)
        let logits = attacker.chargedMoves.map { move in
            var sampled = attacker
            sampled.energy = max(0, attacker.energy - move.energy)
            let battle = Battle(me, sampled)
            var x = ShieldObservation.capture(battle: battle, defenderIndex: 0, opportunity: opportunity, move: move)
            x[22] = min(Double(clock) / 240_000, 1)
            return shields.logit(x, context: context)
        }
        // The shield prompt does not reveal which move is incoming. Average the
        // public move hypotheses; never feed the actual move or actual damage.
        return logits.reduce(0, +) / Double(max(logits.count, 1))
    }
}
