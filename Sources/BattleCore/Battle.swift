//
//  Battle.swift
//  PokeParty
//
//  The 1v1 simulation loop, ported from PvPoke's Battle.js (simulate mode only:
//  no players/teams, switching, sandbox, or emulate).
//

import Foundation

public nonisolated final class Battle {
    public private(set) var pokemon: [BattlePokemon]
    public private(set) var turns = 1
    public private(set) var time = 0
    public private(set) var queuedActions: [TimelineAction] = []

    private let deltaTime = 500
    private let chargedMinigameTime = 10000
    private var lastProcessedTurn = 0
    private var previousTurnActions: [TimelineAction] = []
    private var turnActions: [TimelineAction] = []
    private var roundChargedMoveUsed = 0
    private var roundShieldUsed = false
    private var usePriority = false
    /// Clock offset the battle starts at. The 3v3 orchestrator passes the elapsed
    /// time so consecutive segments share the single 240s battle limit; defaults to
    /// 0 for standalone 1v1 battles.
    private let startTime: Int

    /// When true, a `BattleFrame` is captured at each key event (for the timeline
    /// viewer). Off by default — keep it off in the analyzer/finder hot loops.
    private let record: Bool
    private var frames: [BattleFrame] = []

    /// M8 shield-search hook. Given (defenderIndex, shieldOpportunityIndex) — the
    /// n-th charged move this defender has faced while holding a shield — return
    /// true = shield, false = don't, nil = use the built-in heuristic. Lets a search
    /// drive shield timing instead of the greedy default.
    public var shieldOverride: ((Int, Int) -> Bool?)?
    /// How many shield opportunities each side has faced (readable after
    /// `simulate()` — ShieldSearch uses it to dedupe equivalent policies).
    public private(set) var shieldOpportunities = [0, 0]

    /// RL/data-collection hook: called at every shield opportunity, after the
    /// decision is final, with (defenderIndex, opportunityIndex, incoming move,
    /// decision). Note: the attacker's energy has already been debited for the
    /// move when this fires (observers should add `move.energy` back to see the
    /// pre-throw value).
    public var shieldDecisionObserver: ((Int, Int, BattleMove, Bool) -> Void)?

    /// Learned shield policy hook (RL milestone 1): like `shieldOverride` but also
    /// receives the incoming move so the policy can build its observation.
    /// Consulted only when `shieldOverride` doesn't force the decision;
    /// nil = fall through to the built-in heuristic.
    public var shieldPolicy: ((Int, Int, BattleMove) -> Bool?)?

    /// M8.3(b) mid-battle switch hook. Called after each turn while both Pokémon
    /// are alive; return true to stop the simulation at this point (the 3v3
    /// orchestrator then performs a voluntary switch and continues in a new
    /// segment). `interrupted` reports whether the battle ended this way.
    public var interruptCheck: ((Battle) -> Bool)?
    public private(set) var interrupted = false

    /// Carried in from the segment before (3v3, see `ThreeVThreeBattle`), per side: a fast move under way when
    /// that segment stopped — turns since it started; it lands on whoever is in now, its energy to its user — and
    /// the milliseconds before the side may act (its cooldown at the start: 500 acts on the first turn, 1000
    /// on the second — a quick swap's lost turn).
    public var carriedFastMove: [Int?] = [nil, nil]
    public var startCooldown = [0, 0]
    /// Whether the last turn played had a charged move: a swap at the end of the charged sequence is free.
    public private(set) var lastTurnHadChargedMove = false

    /// Per side, the fast move under way when the battle stopped (turns since it started), and its cooldown —
    /// what `carriedFastMove` and `startCooldown` take to pick it up in the next segment.
    public func pendingFastMove(_ i: Int) -> (elapsedTurns: Int, cooldown: Int)? {
        guard let action = queuedActions.first(where: { $0.actor == i && $0.type == .fast }) else { return nil }
        return (turns - action.turn, pokemon[i].cooldown)
    }

    /// Farming: a side flagged here only throws fast moves (the AI's charged-move
    /// choices are downgraded to fast), banking energy while it waits out a bad
    /// matchup. The 3v3 orchestrator sets this for the duration of a farm window.
    public var holdChargedMoves = [false, false]

    /// Per side: decides that side's action when it's free to act (charged move or fast), in place of the engine's
    /// `ActionLogic` — a player that sees only what the screen would show (rl/ blind players). Return nil for a
    /// fast move. Nil hook: `ActionLogic`.
    public var actionChooser: [((Battle, Int) -> TimelineAction?)?] = [nil, nil]
    /// Called with (attacker index, move) each time a move is used — what both players see on screen.
    public var moveObserver: ((Int, BattleMove) -> Void)?
    /// Public timing/banner stream, separate from the privileged move callback.
    public var publicObservationHook: ((PublicBattleObservation) -> Void)?

    public init(_ a: BattlePokemon, _ b: BattlePokemon, startTime: Int = 0, record: Bool = false) {
        var a = a
        var b = b
        a.index = 0
        b.index = 1
        pokemon = [a, b]
        self.startTime = startTime
        self.record = record
    }

    // MARK: - Run

    public func simulate() {
        start()
        while pokemon[0].hp > 0 && pokemon[1].hp > 0 && time <= 240000 {
            step()
            if let interruptCheck, pokemon[0].hp > 0, pokemon[1].hp > 0, interruptCheck(self) {
                interrupted = true
                break
            }
        }
    }

    private func start() {
        interrupted = false
        pokemon[0].applyStartForm()
        pokemon[1].applyStartForm()
        pokemon[0].reset(opponent: pokemon[1])
        pokemon[1].reset(opponent: pokemon[0])
        usePriority = pokemon[0].stats.atk != pokemon[1].stats.atk
        time = startTime
        turns = 1
        lastProcessedTurn = 0
        queuedActions = []
        turnActions = []
        previousTurnActions = []
        lastTurnHadChargedMove = false
        for i in 0..<2 {
            pokemon[i].cooldown = startCooldown[i]
            if let elapsed = carriedFastMove[i] {
                // Started `elapsed` turns ago: resolves when its full duration has passed, as if never stopped.
                queuedActions.append(TimelineAction(type: .fast, actor: i, turn: turns - elapsed, value: 0,
                                                    priority: pokemon[i].priority))
            }
        }
        shieldOpportunities = [0, 0]
        frames = []
        publicObservationHook?(.field(clock: time, species: pokemon.map(\.speciesId)))
        recordFrame(nil)   // initial full-state frame
    }

    // MARK: - Timeline recording

    private func recordFrame(_ event: BattleEvent?) {
        guard record else { return }
        frames.append(BattleFrame(
            turn: turns, timeMs: time,
            hp: [pokemon[0].hp, pokemon[1].hp],
            energy: [pokemon[0].energy, pokemon[1].energy],
            shields: [pokemon[0].shields, pokemon[1].shields],
            buffs: [pokemon[0].statBuffs, pokemon[1].statBuffs],
            event: event))
    }

    /// The recorded timeline + end-state residuals. Call after `simulate()`.
    /// Only meaningful when the battle was created with `record: true`.
    public func makeLog() -> BattleLog {
        BattleLog(
            frames: frames,
            ratingA: battleRating(forIndex: 0), ratingB: battleRating(forIndex: 1),
            hpA: pokemon[0].hp, hpB: pokemon[1].hp,
            energyA: pokemon[0].energy, energyB: pokemon[1].energy,
            shieldsA: pokemon[0].shields, shieldsB: pokemon[1].shields)
    }

    // MARK: - Turn step

    private func step() {
        publicObservationHook?(.running(clock: time))
        roundChargedMoveUsed = 0
        roundShieldUsed = false

        if turns > lastProcessedTurn { turnActions = [] }

        for i in pokemon.indices {
            pokemon[i].cooldown = max(0, pokemon[i].cooldown - deltaTime)
            if turns > lastProcessedTurn { pokemon[i].hasActed = false }
        }

        var cooldownsToSet = [pokemon[0].cooldown, pokemon[1].cooldown]

        if turns > lastProcessedTurn {
            for i in 0..<2 {
                guard let action = getTurnAction(i) else { continue }
                let di = i == 0 ? 1 : 0
                if pokemon[i].hp > 0 && pokemon[di].hp > 0 {
                    if action.type == .fast { cooldownsToSet[i] += pokemon[i].fastMove.cooldown }
                    queuedActions.append(action)
                }
            }
        }

        pokemon[0].cooldown = cooldownsToSet[0]
        pokemon[1].cooldown = cooldownsToSet[1]

        let chargedMoveQueuedThisTurn = queuedActions.contains { $0.type == .charged }

        // Move eligible queued actions into this turn's action list.
        var i = 0
        while i < queuedActions.count {
            var action = queuedActions[i]
            var valid = false
            if action.type == .fast {
                let timeSinceActivated = (turns - action.turn) * 500
                let requiredTimeToPass = pokemon[action.actor].fastMove.cooldown - 500
                if timeSinceActivated >= requiredTimeToPass {
                    action.priority += 20
                    valid = true
                } else if chargedMoveQueuedThisTurn {
                    action.priority -= 20
                    valid = true
                }
            } else {
                valid = true // charged / wait
            }
            if valid {
                turnActions.append(action)
                queuedActions.remove(at: i)
            } else {
                i += 1
            }
        }

        turnActions.sort { $0.priority > $1.priority }

        for i in turnActions.indices {
            let ai = turnActions[i].actor
            let di = ai == 0 ? 1 : 0
            switch turnActions[i].type {
            case .fast:
                turnActions[i].valid = pokemon[di].hp >= 1 && !(pokemon[ai].hp < 1 && pokemon[ai].faintSource == .charged)
            case .charged:
                let move = pokemon[ai].chargedMoves[turnActions[i].value]
                turnActions[i].valid = pokemon[ai].energy >= move.energy
                if usePriority && pokemon[ai].hp <= 0 && pokemon[ai].faintSource == .charged { turnActions[i].valid = false }
                // Prevent a charged move on the same turn a lethal fast move lands.
                var lethalFastMove = false
                var opponentChargedMoveThisTurn = false
                for other in turnActions where other.actor != ai {
                    if other.type == .fast {
                        if (pokemon[di].cooldown == 0 && pokemon[ai].hp <= pokemon[di].fastMove.damage) || pokemon[ai].hp < 1 {
                            lethalFastMove = true
                        }
                    } else if other.type == .charged {
                        opponentChargedMoveThisTurn = true
                    }
                }
                if lethalFastMove && !opponentChargedMoveThisTurn { turnActions[i].valid = false }
            case .wait:
                turnActions[i].valid = true
            }
            processAction(&turnActions[i])
        }

        previousTurnActions = turnActions
        turnActions = []

        if roundChargedMoveUsed == 0 {
            time += deltaTime
        } else if roundShieldUsed {
            time += chargedMinigameTime * (roundChargedMoveUsed - 1)
        } else {
            time += chargedMinigameTime
        }

        lastProcessedTurn = turns
        turns += 1
        lastTurnHadChargedMove = roundChargedMoveUsed > 0

        // After a charged move, both Pokémon's fast-move cooldowns reset.
        if roundChargedMoveUsed > 0 {
            pokemon[0].cooldown = 0
            pokemon[1].cooldown = 0
        }
    }

    // MARK: - Action selection

    private func getTurnAction(_ i: Int) -> TimelineAction? {
        guard pokemon[i].cooldown == 0 && !pokemon[i].hasActed else { return nil }
        pokemon[i].hasActed = true

        let di = i == 0 ? 1 : 0
        let chosen = actionChooser[i].map { $0(self, i) } ?? ActionLogic.decideAction(self, pokemon[i], pokemon[di])
        var action = chosen ?? TimelineAction(type: .fast, actor: i, turn: turns, value: 0, priority: pokemon[i].priority)
        if action.type == .charged && holdChargedMoves[i] {
            action = TimelineAction(type: .fast, actor: i, turn: turns, value: 0, priority: pokemon[i].priority)
        }
        if action.type == .charged {
            action.priority += 10
            if pokemon[i].stats.atk > pokemon[di].stats.atk { action.priority += 1 }
        }
        return action
    }

    private func processAction(_ action: inout TimelineAction) {
        guard action.valid && !action.processed else { return }
        action.processed = true

        let ai = action.actor
        let di = ai == 0 ? 1 : 0

        switch action.type {
        case .fast:
            useMove(ai: ai, di: di, move: pokemon[ai].fastMove, chargedIdx: nil)
        case .charged:
            let move = pokemon[ai].chargedMoves[action.value]
            if pokemon[ai].energy >= move.energy {
                useMove(ai: ai, di: di, move: move, chargedIdx: action.value)
                roundChargedMoveUsed += 1
            }
        case .wait:
            break
        }
    }

    // MARK: - Apply a move

    private func useMove(ai: Int, di: Int, move: BattleMove, chargedIdx: Int?) {
        var damage = DamageCalculator.damage(pokemon[ai], pokemon[di], move)
        // Write the computed damage back to the move's scratch field.
        if let chargedIdx {
            pokemon[ai].chargedMoves[chargedIdx].damage = damage
        } else {
            pokemon[ai].fastMove.damage = damage
        }
        var defenderUsedShield = false
        moveObserver?(ai, move)

        if move.energy > 0 {
            publicObservationHook?(.chargeStarted(clock: time, actor: ai))
            pokemon[ai].energy -= move.energy
            if usePriority && roundChargedMoveUsed > 0 && !roundShieldUsed { time += chargedMinigameTime }

            // Cramorant catches prey on Surf/Dive: Gulping (Arrokuda) above half
            // HP, Gorging (Pikachu) at or below — regardless of whether it's shielded.
            if pokemon[ai].hasGulpMissile, pokemon[ai].gulpMissileForm == .none,
               move.moveId == "SURF" || move.moveId == "DIVE" {
                let hpFraction = Double(pokemon[ai].hp) / Double(pokemon[ai].stats.hp)
                pokemon[ai].gulpMissileForm = hpFraction > 0.5 ? .gulping : .gorging
            }

            if pokemon[di].shields > 0 {
                var useShield = true
                let shieldDecision = ActionLogic.wouldShield(self, pokemon[ai], pokemon[di], move)

                // Don't shield early self-buffing / opponent-debuffing moves.
                if move.buffs != nil, move.selfBuffing {
                    if (move.buffTarget == "self" && (move.buffs?.first ?? 0) > 0)
                        || (move.buffTarget == "opponent" && (move.buffs?.count ?? 0) > 1 && (move.buffs?[1] ?? 0) < 0) {
                        useShield = shieldDecision.value
                    }
                }

                // Don't over-shield against a defender with a self-defense-debuffing move.
                if let dBest = pokemon[di].bestChargedMove, dBest.selfDefenseDebuffing {
                    if pokemon[ai].shields > 0 {
                        useShield = shieldDecision.value
                    } else if pokemon[ai].bestChargedMove != nil {
                        let fastToNextCharged = Int(ceil(Double(dBest.energy - pokemon[di].energy) / Double(pokemon[di].fastMove.energyGain)))
                        let turnsToNextCharged = fastToNextCharged * pokemon[di].fastMove.turns
                        let cycleDamage = fastToNextCharged * pokemon[di].fastMove.damage + dBest.damage
                        var attackerTurnsToNextCharged = Int(ceil(Double(pokemon[ai].activeChargedMoves[0].energy - pokemon[ai].energy) / Double(pokemon[ai].fastMove.energyGain))) * pokemon[ai].fastMove.turns
                        if pokemon[ai].stats.atk > pokemon[di].stats.atk { attackerTurnsToNextCharged -= 1 }
                        if turnsToNextCharged >= attackerTurnsToNextCharged && pokemon[di].hp <= cycleDamage {
                            useShield = shieldDecision.value
                        }
                    }
                }

                // Cramorant: defer to wouldShield's own Gulp Missile awareness
                // (its damage-ratio thresholds live there only, so tuning them
                // can't drift out of sync with this override), overriding a
                // forced-true decision above (PvPoke's Battle.js order).
                if pokemon[di].hasGulpMissile, pokemon[di].gulpMissileForm != .none {
                    useShield = shieldDecision.value
                }
                if pokemon[ai].hasGulpMissile {
                    useShield = shieldDecision.value
                }

                // M8: let an external search force the decision for this shield
                // opportunity, overriding the heuristic above.
                let opportunity = shieldOpportunities[di]
                shieldOpportunities[di] += 1
                if let forced = shieldOverride?(di, opportunity) {
                    useShield = forced
                } else if let learned = shieldPolicy?(di, opportunity, move) {
                    useShield = learned
                }

                shieldDecisionObserver?(di, opportunity, move, useShield)

                if useShield {
                    damage = 1
                    pokemon[di].shields -= 1
                    roundShieldUsed = true
                    defenderUsedShield = true
                    if roundChargedMoveUsed == 0 { time += chargedMinigameTime }
                }
            }

            // Mimikyu's Disguise blocks the first charged move (a free, one-time
            // shield), but busting it drops Mimikyu's Defense one stage for the
            // rest of the match (PvPoke's "Busted" form; carries across switches).
            if !defenderUsedShield && pokemon[di].disguiseActive {
                damage = 1
                pokemon[di].disguiseActive = false
                pokemon[di].statBuffs[1] = max(pokemon[di].statBuffs[1] - 1, -4)
                roundShieldUsed = true
                if roundChargedMoveUsed == 0 { time += chargedMinigameTime }
            }

            // Cramorant's Gulp Missile: an unshielded charged hit while holding
            // prey fires a fixed counterattack (15% of the attacker's max HP)
            // and a guaranteed debuff, then Cramorant drops its catch.
            if !defenderUsedShield, pokemon[di].hasGulpMissile, pokemon[di].gulpMissileForm != .none {
                let form = pokemon[di].gulpMissileForm
                let counterDamage = Int((0.15 * Double(pokemon[ai].stats.hp)).rounded(.down)) + 1
                pokemon[ai].hp = max(0, pokemon[ai].hp - counterDamage)
                if pokemon[ai].hp <= 0 { pokemon[ai].faintSource = .charged }
                if form == .gulping {
                    pokemon[ai].statBuffs[1] = max(pokemon[ai].statBuffs[1] - 1, -4)   // Arrokuda: Defense -1
                } else {
                    pokemon[ai].statBuffs[0] = max(pokemon[ai].statBuffs[0] - 2, -4)   // Pikachu: Attack -2
                }
                pokemon[di].gulpMissileForm = .none
            }
        } else {
            pokemon[ai].energy = min(100, pokemon[ai].energy + move.energyGain)
        }

        pokemon[di].hp = max(0, pokemon[di].hp - damage)
        if pokemon[di].hp <= 0 { pokemon[di].faintSource = move.energy > 0 ? .charged : .fast }

        // Minior's Shields Down: dropping below the HP threshold swaps forms
        // (Meteor → Core). Both sides re-evaluate move damage with the new
        // stats, and the animation adds to the battle clock like PvPoke's.
        if pokemon[di].shouldShiftForm {
            pokemon[di].shiftForm(opponent: pokemon[ai])
            pokemon[ai].refreshMoves(opponent: pokemon[di])
            time += pokemon[di].formShift?.animationTime ?? 0
        }

        applyBuffs(move, ai: ai, di: di, shielded: defenderUsedShield, chargedIdx: chargedIdx)
        if move.energy > 0 {
            publicObservationHook?(.chargeResolved(clock: time, actor: ai, move: move.moveId))
        }

        if record {
            recordFrame(BattleEvent(
                actor: ai,
                kind: move.energy > 0 ? .charged : .fast,
                moveId: move.moveId, damage: damage, shielded: defenderUsedShield))
            if pokemon[di].hp <= 0 {
                recordFrame(BattleEvent(
                    actor: di, kind: .faint,
                    moveId: nil, damage: nil, shielded: false))
            }
        }
    }

    /// Deterministic buff application (guaranteed buffs always apply; probabilistic
    /// buffs accumulate via a meter, matching PvPoke's `buffChanceModifier == -1` mode).
    private func applyBuffs(_ move: BattleMove, ai: Int, di: Int, shielded: Bool, chargedIdx: Int?) {
        guard let buffs = move.buffs else { return }

        var apply = false
        if move.buffApplyChance >= 1 {
            apply = true
        } else if move.buffApplyChance > 0 {
            // Write buffApplyMeter back through the owning array so it persists.
            if let chargedIdx {
                let startCount = floor(pokemon[ai].chargedMoves[chargedIdx].buffApplyMeter)
                pokemon[ai].chargedMoves[chargedIdx].buffApplyMeter += move.buffApplyChance
                if floor(pokemon[ai].chargedMoves[chargedIdx].buffApplyMeter) > startCount { apply = true }
            } else {
                let startCount = floor(pokemon[ai].fastMove.buffApplyMeter)
                pokemon[ai].fastMove.buffApplyMeter += move.buffApplyChance
                if floor(pokemon[ai].fastMove.buffApplyMeter) > startCount { apply = true }
            }
        }
        guard apply else { return }

        switch move.buffTarget {
        case "self":
            pokemon[ai].applyStatBuffs(buffs)
        case "opponent":
            if !shielded { pokemon[di].applyStatBuffs(buffs) } // shielding negates opponent debuffs
        case "both":
            pokemon[ai].applyStatBuffs(buffs)
        default:
            break
        }
    }

    // MARK: - Result

    /// PvPoke's battle rating for `pokemon[index]` (0–1000, 500 = even).
    public func battleRating(forIndex index: Int) -> Int {
        let me = pokemon[index]
        let opp = pokemon[index == 0 ? 1 : 0]
        let healthRating = Double(me.hp) / Double(me.stats.hp)
        let damageRating = Double(opp.stats.hp - opp.hp) / Double(opp.stats.hp)
        return Int(((healthRating + damageRating) * 500).rounded(.down))
    }
}
