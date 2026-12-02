import BattleTracking
import BattleObservation
import BattleCore
import Foundation
import Testing
@testable import PokeParty

@Suite struct BotDecisionTests {
    private func move(_ name: String, power: Int, cost: Int = 0, gain: Int = 0) -> BattleMove {
        BattleMove(from: Move(moveId: name, name: name, type: "normal", power: power, energy: cost,
                              energyGain: gain, cooldown: 500, turns: 1,
                              buffs: nil, buffTarget: nil, buffApplyChance: nil))
    }

    private func pokemon(_ name: String, type: String = "normal", hp: Int = 200,
                         fastPower: Int = 3, charged: [BattleMove]? = nil) -> BattlePokemon {
        BattlePokemon(speciesId: name, speciesName: name, types: [type], shadow: false,
                      stats: .init(atk: 100, def: 100, hp: hp),
                      fastMove: move("fast", power: fastPower, gain: 4),
                      chargedMoves: charged ?? [move("cheap", power: 40, cost: 35), move("dear", power: 80, cost: 55)])
    }

    /// A deliberately overconfident learned hold reproduces the failure regardless of future trained weights.
    private func holdPolicy() throws -> LearnedThrow {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        let weights: [String: Any] = [
            "featureNames": ThrowObservation.featureNames, "hidden": 1,
            "W1": ThrowObservation.featureNames.map { _ in [0.0] }, "b1": [0.0],
            "W2": [[0.0]], "b2": [0.0], "W3": [[0.0, 0.0, 0.0]], "b3": [100.0, 0.0, 0.0]
        ]
        try JSONSerialization.data(withJSONObject: weights).write(to: url)
        return try LearnedThrow(nets: [ThrowPolicyNet(contentsOf: url)])
    }

    private func pair(hp: Int, energy: Int) -> (BattlePokemon, BattlePokemon) {
        var me = pokemon("ours"), them = pokemon("theirs", fastPower: 10)
        me.startHp = hp
        me.startEnergy = energy
        me.reset(opponent: them)
        them.reset(opponent: me)
        return (me, them)
    }

    @Test func learnedHoldCannotLoseTheCheaperMoveWaitingForANuke() throws {
        let (me, them) = pair(hp: 14, energy: 35)
        let view = BlindView(opponent: them, opponentSeenMoves: [], opponentsRevealed: 1,
                             myOthersAlive: 1, opponentOthersAlive: 1)
        let policy = try holdPolicy()
        let call = policy.decide(Battle(me, them), me: me, view: view, opponentEnergyKnown: true)
        #expect(call.move == "cheap")
    }

    @Test func emergencyStillThrowsWhenBothMovesAreReady() throws {
        let (me, them) = pair(hp: 7, energy: 55)
        let view = BlindView(opponent: them, opponentSeenMoves: [], opponentsRevealed: 3,
                             myOthersAlive: 0, opponentOthersAlive: 0)
        let policy = try holdPolicy()
        let call = policy.decide(Battle(me, them), me: me, view: view, opponentEnergyKnown: true)
        #expect(call.move == "dear")
    }

    @Test func tapDelayReservesTimeBeforeTheLastHit() {
        let (me, them) = pair(hp: 14, energy: 55)
        #expect(ThrowRules.urgentThrow(me, them) == nil)
        #expect(ThrowRules.urgentThrow(me, them, decisionDelay: 0.5)?.move == "dear")
    }

    @Test func safeFarmDownStillBanksEnergy() throws {
        var (me, them) = pair(hp: 100, energy: 55)
        them.hp = 1
        me.reset(opponent: them)
        let view = BlindView(opponent: them, opponentSeenMoves: [], opponentsRevealed: 2,
                             myOthersAlive: 1, opponentOthersAlive: 1)
        let policy = try holdPolicy()
        #expect(ThrowRules.urgentThrow(me, them) == nil)
        #expect(policy.decide(Battle(me, them), me: me, view: view, opponentEnergyKnown: true).move == nil)
    }

    @Test func rolloutsUseHeaderSurvivorCountWhenRosterMissesAFaint() async {
        let advisor = makeAdvisor()
        var situation = situation()
        situation.myAlive = 3
        let available = await advisor.switchAdvice(situation)
        #expect(available?.switchTo != nil)
        situation.myAlive = 1
        situation.myFainted = []
        let unavailable = await advisor.switchAdvice(situation)
        #expect(unavailable == nil)
    }

    @Test func switchAdviceDoesNotOfferAnEscapeDuringCooldown() async {
        var situation = situation()
        situation.mySwitchIn = 15
        let advice = await makeAdvisor().switchAdvice(situation)
        #expect(advice == nil)
    }

    @Test func winningEndgameThrowReachesTheDriverOnlyForTheSameFreshPosition() {
        var current = situation()
        current.myReady = ["cheap"]
        let position = ShadowBattler.EndgamePosition(current)
        let call = EndgameSolver.Call(text: "winning throw", assumes: "current position", winnable: true, requiredThrow: "cheap")
        #expect(ShadowBattler.endgameThrow(call, position: position, current: current, age: 0.1) == "cheap")
        #expect(ShadowBattler.endgameThrow(call, position: position, current: current, age: 0.6) == nil)
        current.opponentEnergy = 4
        #expect(ShadowBattler.endgameThrow(call, position: position, current: current, age: 0.1) == nil)
        current.opponentEnergy = 0
        current.myReady = []
        #expect(ShadowBattler.endgameThrow(call, position: position, current: current, age: 0.1) == nil)
    }

    @Test func `Cancelled searches never produce winning advice`() async {
        let (me, them) = pair(hp: 14, energy: 35)
        let state = EndgameSolver.State(mine: [me], hp: [me.hp], active: 0, them: them, theirHP: them.hp,
                                        myShields: 0, theirShields: 1)
        let worker = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return (EndgameSolver.analyze(state), EndgameSolver.analyzeShield(state, moves: [0]))
        }
        let (analysis, shields) = await worker.value
        #expect(analysis.exhausted)
        #expect(analysis.segments == 0)
        #expect(analysis.wins.isEmpty)
        #expect(shields.decision == nil)
    }

    @Test func `A new battle can request advice while the old battle request is unfinished`() throws {
        var shadow = ShadowBattler()
        shadow.wantsSwitchAdvice = true
        let start = BattleSnapshot(myName: "Lapras", myIcons: [], myAlive: 3, opponentAlive: 3,
                                   battleStarted: true, chargedMoves: [.init(name: "Surf", x: 0.5)])
        shadow.apply(start, at: 1)
        let firstPending = shadow.takeSwitchRequest()
        let first = try #require(firstPending)
        shadow.apply(BattleSnapshot(myIcons: [], result: .win), at: 20)
        shadow.apply(start, at: 30)
        let secondPending = shadow.takeSwitchRequest()
        let second = try #require(secondPending)
        #expect(first.id != second.id)
        shadow.refineSwitch(.init(switchTo: "Wrong", reason: "old battle"), id: first.id, at: 30.1)
        #expect(shadow.switchAdvice == nil)
        shadow.refineSwitch(.init(switchTo: nil, reason: "new battle"), id: second.id, at: 30.2)
        #expect(shadow.switchAdvice?.advice.reason == "new battle")
    }

    @Test func endgameRequiresAThrowOnlyWhenHoldingIsKnownToLose() {
        let (me, them) = pair(hp: 14, energy: 35)
        let state = EndgameSolver.State(mine: [me], hp: [me.hp], active: 0, them: them, theirHP: them.hp,
                                        myShields: 0, theirShields: 1)
        var analysis = EndgameSolver.Analysis(options: [
            .init(action: .throwMove(0), outcome: .win, refutations: []),
            .init(action: .keepGoing, outcome: .loss, refutations: [])
        ], line: ["cheap"], segments: 1, exhausted: false)
        #expect(EndgameSolver.call(analysis, state: state).requiredThrow == "cheap")
        analysis.options[1].outcome = .unknown
        #expect(EndgameSolver.call(analysis, state: state).requiredThrow == nil)
        analysis.options[1].outcome = .win
        #expect(EndgameSolver.call(analysis, state: state).requiredThrow == nil)
    }

    @Test func resumedSimulationsHonorBothRemainingSwitchCooldowns() {
        // A durable losing lead keeps both sides alive through the unlocks; a mirror can end without
        // another switch decision, making the cooldown assertion vacuous.
        let weakCharge = [move("weak", power: 1, cost: 100)]
        var battle = ThreeVThreeBattle(teamA: [pokemon("a", hp: 1000, fastPower: 1, charged: weakCharge), pokemon("a-bench")],
                                       teamB: [pokemon("b", hp: 1000, fastPower: 4, charged: weakCharge), pokemon("b-bench")],
                                       optimalShields: false, voluntarySwitching: true)
        battle.startingSwitchCooldownA = 45_000
        battle.startingSwitchCooldownB = 10_000
        var opportunities: [[Int]] = [[], []]
        battle.switchDecisionHook = { context in
            if !context.mandatory { opportunities[context.side].append(context.time) }
            return .stay
        }
        _ = battle.run()
        #expect(!opportunities[0].isEmpty)
        #expect(!opportunities[1].isEmpty)
        #expect(opportunities[0].allSatisfy { $0 >= 45_000 })
        #expect(opportunities[1].allSatisfy { $0 >= 10_000 })
    }

    @Test func `Search starts with two or three known opponents instead of waiting for the last`() {
        var c = situation()
        c.opponentAlive = 2
        c.opponents = [
            .init(name: "theirs", energy: 0, fastMove: "fast", seenMoves: [], hp: 0.5),
            .init(name: "backup", energy: 40, fastMove: "fast", seenMoves: [], hp: 0.8)
        ]
        #expect(c.hasKnownRemainingTeam)
        c.opponentAlive = 3
        #expect(!c.hasKnownRemainingTeam)
        c.opponents.append(.init(name: "third", energy: 0, fastMove: "fast", seenMoves: [], hp: 1))
        #expect(c.hasKnownRemainingTeam)
        c.opponents[1].fainted = true
        #expect(!c.hasKnownRemainingTeam)
        c.opponentAlive = 2
        #expect(c.hasKnownRemainingTeam)
    }

    @Test func `Winning actions expire when the opposing bench changes`() {
        var c = situation()
        c.opponents = [.init(name: "backup", energy: 40, fastMove: "fast", seenMoves: [], hp: 0.8)]
        let position = ShadowBattler.EndgamePosition(c)
        let call = EndgameSolver.Call(text: "farm", assumes: "known team", winnable: true, action: .farm)
        #expect(ShadowBattler.winningAction(call, position: position, current: c, age: 0.1) == .farm)
        c.opponents[0].energy = 44
        #expect(ShadowBattler.winningAction(call, position: position, current: c, age: 0.1) == nil)
        c.opponents[0].energy = 40
        c.opponents[0].hp = 0.7
        #expect(ShadowBattler.winningAction(call, position: position, current: c, age: 0.1) == nil)
    }

    @Test func `Shield search keeps the last shield for the known opposing closer`() {
        var me = pokemon("closer", hp: 100, fastPower: 10, charged: [move("unused", power: 1, cost: 100)])
        me.startHp = 100
        var lead = pokemon("spent lead", hp: 10, fastPower: 1, charged: [move("small hit", power: 20, cost: 35)])
        lead.startHp = 10
        lead.startEnergy = 35
        var closer = pokemon("dangerous closer", hp: 10, fastPower: 1, charged: [move("lethal hit", power: 200, cost: 35)])
        closer.startHp = 10
        closer.startEnergy = 35
        var state = EndgameSolver.State(mine: [me], hp: [100], active: 0, them: lead, theirHP: 10,
                                        myShields: 1, theirShields: 0)
        state.theirBench = [closer]
        state.theirSwitchUnlockAt = 50_000
        let result = EndgameSolver.analyzeShield(state, moves: [0])
        #expect(result.take == .win)
        #expect(result.decision == false)
    }

    @Test func `Defeating the active opponent is not a win while their bench survives`() {
        var me = pokemon("ours", hp: 100, fastPower: 10, charged: [move("unused", power: 1, cost: 100)])
        me.startHp = 100
        var lead = pokemon("lead", hp: 1, fastPower: 1, charged: [move("unused", power: 1, cost: 100)])
        lead.startHp = 1
        var closer = pokemon("closer", hp: 100, fastPower: 200, charged: [move("unused", power: 1, cost: 100)])
        closer.startHp = 100
        var state = EndgameSolver.State(mine: [me], hp: [100], active: 0, them: lead, theirHP: 1,
                                        myShields: 0, theirShields: 0)
        state.theirBench = [closer]
        state.theirSwitchUnlockAt = 50_000
        let analysis = EndgameSolver.analyze(state)
        #expect(analysis.wins.isEmpty)
        #expect(analysis.options.allSatisfy { $0.outcome == .loss })
    }

    @Test func `Exhausted shield search never invents a winning directive`() {
        let (me, them) = pair(hp: 14, energy: 35)
        let state = EndgameSolver.State(mine: [me], hp: [me.hp], active: 0, them: them, theirHP: them.hp,
                                        myShields: 1, theirShields: 0)
        let result = EndgameSolver.analyzeShield(state, moves: [0], budget: 0)
        #expect(result.take == .unknown)
        #expect(result.shield == .unknown)
        #expect(result.decision == nil)
    }

    @Test func `Melmetal saves its shield for White Kyurem rather than a survivable Origin Pulse`() async throws {
        // The recording's species and moves, with explicit carried state. This verifies the known-team
        // search; these HP/energy inputs are a reproducible fixture, not an exact OCR replay.
        struct GameMaster: Decodable { var pokemon: [Pokemon]; var moves: [Move] }
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("PokeParty/Resources")
        let master = try JSONDecoder().decode(GameMaster.self, from:
            Data(contentsOf: resources.appendingPathComponent("seed_gamemaster.json")))
        let rankings = try JSONDecoder().decode([RankingEntry].self, from:
            Data(contentsOf: resources.appendingPathComponent("seed_rankings_10000.json")))
        let moves = Dictionary(master.moves.map { ($0.moveId, $0) }, uniquingKeysWith: { a, _ in a })
        func battler(_ id: String, fast: String, charged: [String], hp: Double, energy: Int) throws -> BattlePokemon {
            let matchingSpecies = master.pokemon.first { $0.speciesId == id }
            let matchingStats = rankings.first { $0.speciesId == id }?.stats
            let species = try #require(matchingSpecies)
            let stats = try #require(matchingStats)
            let combatant = MatchupSimulator.Combatant(species: species, shadow: false, fastMoveId: fast, chargedMoveIds: charged)
            let matchingBattler = MatchupSimulator.makeBattlePokemon(combatant,
                stats: .init(atk: stats.atk, def: stats.def, hp: Int(stats.hp)), movesById: moves, shields: 0)
            var result = try #require(matchingBattler)
            result.startHp = max(1, Int(Double(result.stats.hp) * hp))
            result.startEnergy = energy
            return result
        }
        let me = try battler("melmetal", fast: "THUNDER_SHOCK", charged: ["DOUBLE_IRON_BASH", "DYNAMIC_PUNCH"], hp: 0.93, energy: 27)
        let kyogre = try battler("kyogre", fast: "WATERFALL", charged: ["AVALANCHE", "ORIGIN_PULSE"], hp: 0.15, energy: 75)
        let kyurem = try battler("kyurem_white", fast: "DRAGON_BREATH", charged: ["FUSION_FLARE", "ICE_BURN"], hp: 1, energy: 0)
        var state = EndgameSolver.State(mine: [me], hp: [me.startHp], active: 0, them: kyogre,
                                        theirHP: kyogre.startHp, myShields: 1, theirShields: 0)
        state.theirBench = [kyurem]
        state.theirSwitchUnlockAt = 30_000
        let advice = EndgameSolver.analyzeShield(state, moves: [0, 1])
        #expect(advice.take == .win)
        #expect(advice.decision == false)

        let advisor = BattleAdvisor(team: [(me, me.speciesName)], pokemon: master.pokemon, rankings: rankings,
                                    moves: master.moves, cpCap: 10000, nets: (nil, nil, nil))
        var c = BattleSituation(opponent: kyogre.speciesName, opponentEnergy: 75, myEnergy: 27,
            opponentFastMove: kyogre.fastMove.name, opponentSeenMoves: kyogre.chargedMoves.map(\.name),
            myName: me.speciesName, myMoves: me.chargedMoves.map(\.name), myShields: 1, opponentShields: 0,
            myHP: 0.93, opponentHP: 0.15)
        c.myRoster = [me.speciesName]
        c.myAlive = 1
        c.opponentAlive = 2
        c.opponentActive = 0
        c.opponentSwitchIn = 30
        c.opponents = [
            .init(name: kyogre.speciesName, energy: 75, fastMove: kyogre.fastMove.name,
                  seenMoves: kyogre.chargedMoves.map(\.name), hp: 0.15),
            .init(name: kyurem.speciesName, energy: 0, fastMove: kyurem.fastMove.name,
                  seenMoves: kyurem.chargedMoves.map(\.name), hp: 1, form: kyurem.speciesName)
        ]
        let tracked = try #require(advisor.endgameState(c))
        #expect(tracked.theirBench.first?.speciesId == "kyurem_white")
        #expect(tracked.theirSwitchUnlockAt == 30_000)
        // This path runs even without a sampled meta pool and bypasses the nonlethal rollout veto.
        let recommendation = try #require(await advisor.shieldByRollout(c))
        #expect(!recommendation.shield)
        #expect(recommendation.reason.hasPrefix("win con:"))
    }

    @Test func `Cheaper neutral Steel move replaces resisted Fighting damage`() throws {
        func typedMove(_ name: String, type: String, power: Int, cost: Int, buffs: [Int]? = nil) -> BattleMove {
            BattleMove(from: Move(moveId: name, name: name, type: type, power: power, energy: cost,
                                  energyGain: 0, cooldown: 500, turns: 1, buffs: buffs,
                                  buffTarget: buffs == nil ? nil : "self", buffApplyChance: buffs == nil ? nil : "1"))
        }
        let bash = typedMove("Double Iron Bash", type: "steel", power: 50, cost: 35)
        let punch = typedMove("Dynamic Punch", type: "fighting", power: 90, cost: 50)
        var me = pokemon("Melmetal", type: "steel", charged: [bash, punch])
        var them = BattlePokemon(speciesId: "lunala", speciesName: "Lunala", types: ["psychic", "ghost"],
                                 shadow: false, stats: .init(atk: 100, def: 100, hp: 200),
                                 fastMove: move("fast", power: 3, gain: 4), chargedMoves: [move("charge", power: 40, cost: 35)])
        me.startEnergy = 50
        me.reset(opponent: them)
        them.reset(opponent: me)
        let choice = ThrowRules.Call(move: punch.name, reason: "deliberately wrong choice", undercharge: true)
        let guarded = ThrowRules.replacingDominatedMove(choice, me: me, them: them)
        #expect(guarded.move == bash.name)
        #expect(!guarded.undercharge)
        #expect(DamageCalculator.damage(me, them, bash) > DamageCalculator.damage(me, them, punch))

        // The same move can be correct against another type; don't hard-code its name.
        var steel = pokemon("Steel opponent", type: "steel")
        me.reset(opponent: steel)
        steel.reset(opponent: me)
        #expect(ThrowRules.replacingDominatedMove(choice, me: me, them: steel).move == punch.name)
        #expect(ThrowRules.replacingDominatedMove(.init(move: nil, reason: "farm"), me: me, them: them).move == nil)

        let buffingPunch = typedMove(punch.name, type: "fighting", power: 90, cost: 50, buffs: [1, 0])
        me.chargedMoves = [bash, buffingPunch]
        #expect(ThrowRules.replacingDominatedMove(choice, me: me, them: them).move == punch.name)
    }

    @Test func `Unshielded Melmetal gets the lethal Earthquake instead of resisted Rock damage`() throws {
        func charged(_ name: String, type: String, power: Int, cost: Int) -> BattleMove {
            BattleMove(from: Move(moveId: name, name: name, type: type, power: power, energy: cost,
                                  energyGain: 0, cooldown: 500, turns: 1,
                                  buffs: nil, buffTarget: nil, buffApplyChance: nil))
        }
        let stoneEdge = charged("Stone Edge", type: "rock", power: 100, cost: 55)
        let earthquake = charged("Earthquake", type: "ground", power: 140, cost: 65)
        var me = pokemon("Clodsire", type: "poison", charged: [stoneEdge, earthquake])
        var them = pokemon("Melmetal", type: "steel", hp: 100)
        me.startEnergy = 100
        me.startingShields = 0
        them.startingShields = 0
        them.startHp = 90
        them.startEnergy = 100
        me.reset(opponent: them)
        them.reset(opponent: me)
        #expect(DamageCalculator.damage(me, them, stoneEdge) < them.hp)
        #expect(DamageCalculator.damage(me, them, earthquake) >= them.hp)
        let urgent = try #require(ThrowRules.urgentThrow(me, them))
        #expect(urgent.move == earthquake.name)
        #expect(ThrowRules.decide(Battle(me, them), me: me, them: them, opponentEnergyKnown: true).move == earthquake.name)
    }

    private func readyMelmetal() -> ShadowBattler {
        var shadow = ShadowBattler(costs: ["DOUBLEIRONBASH": 35, "DYNAMICPUNCH": 50],
                                   powers: ["DOUBLEIRONBASH": 50, "DYNAMICPUNCH": 90])
        shadow.throwAdvisor = { _ in .init(move: "Double Iron Bash", reason: "neutral damage") }
        var labels = BattleSnapshot(myName: "Melmetal", myIcons: [], myAlive: 3, opponentAlive: 3)
        labels.chargedMoves = [.init(name: "Double Iron Bash", x: 0.31), .init(name: "Dynamic Punch", x: 0.69)]
        shadow.apply(labels, at: 0)
        var buttons = BattleSnapshot(myIcons: [])
        buttons.chargedButtons = [.init(slot: 0, fill: 1, ready: true), .init(slot: 1, fill: 1, ready: true)]
        for t in [1.0, 1.1, 1.2] { shadow.apply(buttons, at: t) }
        return shadow
    }

    @Test func `Charge tap stays unconfirmed until our actual move banner`() throws {
        var shadow = readyMelmetal()
        shadow.click(x: 0.31, y: ChargedButtonReader.centreY, at: 1.3)
        let attempted = try #require(shadow.calls.last)
        #expect(attempted.agrees == nil)
        #expect(attempted.human?.contains("unconfirmed") == true)
        var hidden = BattleSnapshot(myIcons: [])
        hidden.chargedMoves = []
        shadow.apply(hidden, at: 1.4)
        // The minigame is still running: never infer success merely from the tap.
        shadow.apply(BattleSnapshot(myIcons: []), at: 5)
        #expect(shadow.calls.last?.agrees == nil)
        var banner = BattleSnapshot(myIcons: [])
        banner.screenText = [.init(text: "Lunala used Dynamic Punch!", y: 0.2)]
        shadow.apply(banner, at: 8)
        #expect(shadow.calls.last?.agrees == nil)
        banner.screenText = [.init(text: "Melmetal used Dynamic Punch!", y: 0.2)]
        shadow.apply(banner, at: 9)
        #expect(shadow.calls.last?.human == "threw DYNAMICPUNCH")
        #expect(shadow.calls.last?.agrees == false)
    }

    @Test func `Throw banner on the first hidden frame confirms the call`() throws {
        var shadow = readyMelmetal()
        var hidden = BattleSnapshot(myIcons: [])
        hidden.chargedMoves = []
        hidden.screenText = [
            .init(text: "Lunala used Shadow Ball!", y: 0.2),
            .init(text: "Melmetal used Double Iron Bash!", y: 0.3)
        ]
        shadow.apply(hidden, at: 1.4)
        let call = try #require(shadow.calls.last)
        #expect(call.human == "threw DOUBLEIRONBASH")
        #expect(call.agrees == true)
    }

    @Test func `Unobserved tap waits through the minigame for the move banner`() throws {
        var shadow = readyMelmetal()
        var hidden = BattleSnapshot(myIcons: [])
        hidden.chargedMoves = []
        shadow.apply(hidden, at: 1.4)
        shadow.apply(BattleSnapshot(myIcons: []), at: 5)
        #expect(shadow.calls.last?.human == nil)
        var banner = BattleSnapshot(myIcons: [])
        banner.screenText = [.init(text: "Melmetal used Double Iron Bash!", y: 0.2)]
        shadow.apply(banner, at: 9)
        #expect(shadow.calls.last?.human == "threw DOUBLEIRONBASH")
        #expect(shadow.calls.last?.agrees == true)
    }

    @Test func `Failed charge tap clears the attempt and refreshes retry advice`() throws {
        var shadow = readyMelmetal()
        let before = try #require(shadow.energy.energy)
        shadow.click(x: 0.31, y: ChargedButtonReader.centreY, at: 1.3)
        shadow.throwDidNotGo()
        #expect(shadow.calls.last?.human == "tap didn't throw")
        #expect(shadow.calls.last?.agrees == nil)
        #expect(shadow.energy.energy == before)
        #expect(!shadow.energy.isReady(0))
        var buttons = BattleSnapshot(myIcons: [])
        buttons.chargedButtons = [.init(slot: 0, fill: 1, ready: true), .init(slot: 1, fill: 1, ready: true)]
        shadow.apply(buttons, at: 3)
        #expect(shadow.calls.count == 2)
        #expect(shadow.calls.last?.move == "Double Iron Bash")
        #expect(shadow.calls.last?.human == nil)
    }

    private func makeAdvisor() -> BattleAdvisor {
        let fast = Move(moveId: "fast", name: "fast", type: "dragon", power: 20, energy: 0,
                        energyGain: 4, cooldown: 500, turns: 1, buffs: nil, buffTarget: nil, buffApplyChance: nil)
        let charge = Move(moveId: "cheap", name: "cheap", type: "normal", power: 40, energy: 35,
                          energyGain: 0, cooldown: 500, turns: 1, buffs: nil, buffTarget: nil, buffApplyChance: nil)
        let opponent = Pokemon(dex: 1, speciesName: "theirs", speciesId: "theirs",
                               baseStats: .init(atk: 100, def: 100, hp: 200), types: ["dragon"],
                               fastMoves: ["fast"], chargedMoves: ["cheap"], eliteMoves: nil, legacyMoves: nil,
                               tags: nil, released: true, family: nil, formChange: nil)
        return BattleAdvisor(team: [(pokemon("ours", type: "dragon"), "ours"),
                                    (pokemon("backup", type: "fairy"), "backup"),
                                    (pokemon("fainted", type: "steel"), "fainted")],
                             pokemon: [opponent], rankings: [], moves: [fast, charge], cpCap: 10000,
                             nets: (nil, nil, nil))
    }

    private func situation() -> BattleSituation {
        var situation = BattleSituation(
            opponent: "theirs", opponentEnergy: 0, myEnergy: 35, opponentFastMove: "fast", opponentSeenMoves: [],
            myName: "ours", myMoves: ["cheap", "dear"], myShields: 1, opponentShields: 0, myHP: 0.5, opponentHP: 0.5)
        situation.myRoster = ["ours", "backup", "fainted"]
        situation.opponentAlive = 1
        return situation
    }
}
