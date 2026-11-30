//
//  BattleCoachModel.swift
//  PokeParty
//
//  Observable state behind the Battle HUD banner: the coach's view of the
//  battle and the latest `BattleCoach` advice for it. The view is filled in
//  from the iPhone's battle snapshots (shields, Pokémon left, your active
//  Pokémon, effectiveness labels) and can be overridden by hand. Any change to
//  the inputs re-runs the coach, cancelling a run still in flight.
//

import BattleTracking
import BattleObservation
import BattleCore
import SwiftUI

@MainActor
@Observable
final class BattleCoachModel {

    /// What the coach knows about the battle.
    struct Inputs: Equatable {
        var myShields = 2
        var opponentShields = 2
        /// Index into the team builder's members of the Pokémon on the field.
        var myActive = 0
        /// Indices into the team builder's members that have fainted.
        var fainted: Set<Int> = []
        /// Index into the revealed opponents of the one on the field.
        var opponentActive = 0
        /// Indices into the revealed opponents that have fainted.
        var opponentFainted: Set<Int> = []
        /// Pokémon the opponent has left, revealed or not.
        var opponentAlive = 3
        /// Last HP fraction (0…1) seen for each Pokémon, by team / revealed-opponent
        /// index. Kept after a Pokémon swaps out. Unlisted ones are assumed full.
        var myHP: [Int: Double] = [:]
        var opponentHP: [Int: Double] = [:]
        /// Energy banked (0…100) on each Pokémon, by team / revealed-opponent index, when it's
        /// known (read off the charged-move buttons; kept while benched). In steps of 5.
        var myEnergy: [Int: Int] = [:]
        var opponentEnergy: [Int: Int] = [:]

        /// The same state in the form the battle log reads.
        var observation: BattleObservation {
            BattleObservation(
                myActive: myActive, opponentActive: opponentActive,
                myFainted: fainted, opponentFainted: opponentFainted,
                myShields: myShields, opponentShields: opponentShields,
                myHP: myHP, opponentHP: opponentHP)
        }
    }

    enum Phase: Equatable {
        case needsTeam
        case needsOpponent
        case needsActive          // the active Pokémon is marked fainted
        case thinking
        case ready
        case failed(String)
    }

    var inputs = Inputs()
    /// The screen-reading bot's switch advice while Read Screen runs: `.some(name)` = switch to it, `.some(nil)` =
    /// stay (or not advised yet), nil = no bot. A switch the coach calls is only passed on when the bot agrees — on
    /// a 3v3 coin flip the two can pull opposite ways (Lapras into Shelgon: coach Hypno 24 vs stay 21, bot stay).
    var botSwitchTarget: String?? = nil {
        didSet { if botSwitchTarget != oldValue { lastNarrated = nil; narrate() } }
    }
    private(set) var phase: Phase = .needsTeam
    private(set) var advice: BattleCoach.Advice?
    /// Opponent fast moves inferred from effectiveness labels, by species id.
    private(set) var observedFastMoves: [String: String] = [:]
    /// Charged moves actually seen thrown by each opponent species this game, in
    /// the order seen. The coach plays these instead of the ranked guess.
    private(set) var seenOpponentMoves: [String: [String]] = [:]
    /// The most recent thing the phone told us that changed the picture.
    private(set) var note: String?
    /// Whether a phone snapshot has been applied this session.
    private(set) var hasPhoneData = false
    /// The switch timers, for both sides.
    private(set) var tempo = TempoTracker()
    /// The shield call for the latest charged move they threw, and when.
    private(set) var incomingThrow: ThrowAlert.Incoming?
    private(set) var incomingThrowAt: TimeInterval = 0

    /// Every game seen, grouped into sets; the one in progress is logged live.
    let history: BattleHistoryStore
    /// The sim's review of a game, for the one last asked about.
    private(set) var review: BattleReviewer.Review?
    private(set) var reviewedBattleId: UUID?
    private(set) var isReviewing = false
    private(set) var reviewMessage: String?
    private var reviewTask: Task<Void, Never>?
    /// Whether the last snapshot that said showed both sides at three Pokémon.
    private var atFullTeams = false
    private var lastOpponentCount = 0
    private var awaitingOpponentClear = false
    /// Whether a Pokémon has been seen on the field since the game was reset, so
    /// `myActive` / `opponentActive` are real readings and not the reset default
    /// (slot 1). Until then a lower Pokémon-left count must not be read as "the
    /// one that was out fainted" — that always blamed the first slot.
    var myActiveEstablished = false
    var opponentActiveEstablished = false
    /// The "<name> fainted" messages in the latest snapshot.
    private var lastFaintMessages: [String] = []
    /// Faint messages that were already on screen when the game was reset. They're
    /// the last game's, so they're ignored until they leave the screen.
    private var staleFaints: Set<String> = []

    private var runTask: Task<Void, Never>?
    /// The last recommendation and the pairing it was for: your active and their
    /// active Pokémon (team / revealed indices), and the team index it said to
    /// switch to (nil = stay). Cleared when a new battle starts.
    private var incumbent: (active: Int, opponentActive: Int, target: Int?)?

    /// The script for the lead matchup — set only while it's still the lead.
    private(set) var leadPlan: LeadCoach.Plan?
    /// Whether the lead matchup is still on: the leads haven't swapped or fainted.
    private(set) var inLead = false
    /// Shields, endgame prep and rules of thumb for after the lead.
    private(set) var midGame: MidGameCoach.Plan?
    private var leadPair: (myActive: Int, opponentId: String)?
    private var leadEnded = false
    private var midInsight: MidGameCoach.Insight?
    private var latestSituation: MidGameCoach.Situation?
    private var midKey: MidKey?
    private var midTask: Task<Void, Never>?
    private var leadKey: LeadKey?
    private var leadTask: Task<Void, Never>?

    // What the coach writes into the log (see `narrate`).
    /// What `refresh` is working from, for the entries written when a sim lands later.
    private var narration: (team: [TeamMember], opponents: [TeamMember], store: RankingsStore)?
    /// The matchup (your active, their active) that `advice` and `midInsight` were computed for.
    private var adviceMatchup: String?
    private var midInsightMatchup: String?
    /// The matchup and call last written to the log, so the same one isn't written twice.
    private var lastNarrated: String?
    /// Meta pool for filling unrevealed opponent slots, per format id.
    private var poolCache: [String: [TeamFinder.Candidate]] = [:]

    init(history: BattleHistoryStore = BattleHistoryStore()) {
        self.history = history
    }

    /// `members` with the charged moves seen thrown put first, topped up from the
    /// guessed set (a Pokémon has two, so one sighting keeps one guess).
    static func applying(seen: [String: [String]], to members: [TeamMember]) -> [TeamMember] {
        var result = members
        for index in result.indices {
            guard let thrown = seen[result[index].speciesId], !thrown.isEmpty else { continue }
            let guessed = result[index].chargedMoveIds.filter { !thrown.contains($0) }
            result[index].chargedMoveIds = Array((thrown + guessed).prefix(max(2, thrown.count)))
        }
        return result
    }

    /// Re-reads what's been seen thrown in the game in progress.
    private func updateSeenMoves() {
        let seen = history.current?.observedOpponentMoves ?? [:]
        if seen != seenOpponentMoves { seenOpponentMoves = seen }
    }

    /// Forgets everything about the current battle: shields, who's fainted, HP,
    /// what's been inferred. Your team and the league are untouched. The game
    /// just played stays in the history.
    func newBattle(format: RankingFormat, newSet: Bool = false) {
        history.addGame(format: format, newSet: newSet)
        awaitingOpponentClear = lastOpponentCount > 0
        inputs = Inputs()
        observedFastMoves = [:]
        seenOpponentMoves = [:]
        tempo = TempoTracker()
        incomingThrow = nil
        lastThrowAt = [:]
        pendingShield = [:]
        shieldReading = [:]
        staleFaints = Set(lastFaintMessages)
        myActiveEstablished = false
        opponentActiveEstablished = false
        atFullTeams = false
        note = nil
        incumbent = nil
        leadTask?.cancel()
        leadKey = nil
        leadPlan = nil
        leadPair = nil
        leadEnded = false
        inLead = false
        midTask?.cancel()
        midKey = nil
        midInsight = nil
        midGame = nil
        adviceMatchup = nil
        midInsightMatchup = nil
        lastNarrated = nil
    }

    /// Deletes a game. If it was the one in progress, the opponents still on
    /// screen mustn't start it over again straight away.
    func deleteBattle(_ id: UUID) {
        if history.currentId == id { awaitingOpponentClear = lastOpponentCount > 0 }
        history.delete(id)
        updateSeenMoves()
    }

    // MARK: - History and review

    /// Marks the game won or lost (nil clears it) and, once there's a result,
    /// has the sim take a look at it.
    func mark(_ battle: RecordedBattle, as outcome: BattleOutcome?, store: RankingsStore) {
        history.mark(battle.id, as: outcome)
        if outcome != nil { reviewBattle(battle.id, store: store) }
    }

    /// Plays the game's two teams through the sim and compares with what happened.
    func reviewBattle(_ id: UUID, store: RankingsStore) {
        // The result screen is reported more than once; one review is enough.
        if isReviewing, reviewedBattleId == id { return }
        reviewTask?.cancel()
        guard let battle = history.battles.first(where: { $0.id == id }) else { return }
        reviewedBattleId = id
        review = nil
        reviewMessage = nil

        guard battle.cup == store.format.cup, battle.cp == store.format.cp else {
            reviewMessage = "This game was played in another league. Switch to it to review it."
            return
        }
        // Where an opponent's charged moves were read off the screen, play those
        // (topping up from the ranked set when only one was seen) instead of the guess.
        let opponentMembers = Self.applying(seen: battle.observedOpponentMoves, to: battle.opponents)

        guard let mine = TeamBuilderModel.buildTeam(battle.team, store: store), mine.combatants.count == battle.team.count,
              let theirs = TeamBuilderModel.buildTeam(opponentMembers, store: store),
              theirs.combatants.count == battle.opponents.count else {
            reviewMessage = "Couldn't build one of the Pokémon for simulation."
            return
        }
        let movesById = store.movesById
        let moveNames = movesById.mapValues(\.name)
        let teamNames = battle.team.map { store.name(forSpeciesId: $0.speciesId) }
        let opponentNames = battle.opponents.map { store.name(forSpeciesId: $0.speciesId) }
        isReviewing = true

        reviewTask = Task {
            let result = await runDetached(priority: .userInitiated) { () -> BattleReviewer.Review? in
                guard let myTeam = ThreeVThreeBattle.makeTeam(mine.combatants, stats: mine.stats, movesById: movesById),
                      let opponentTeam = ThreeVThreeBattle.makeTeam(theirs.combatants, stats: theirs.stats, movesById: movesById)
                else { return nil }
                return BattleReviewer.review(
                    battle: battle, team: myTeam, opponents: opponentTeam,
                    teamNames: teamNames, opponentNames: opponentNames,
                    moveName: { moveNames[$0] ?? $0 })
            }
            if Task.isCancelled { return }
            isReviewing = false
            guard let result else { reviewMessage = "Couldn't simulate this game."; return }
            review = result
            history.setReview(id, simPredictsWin: result.simPredictsWin, diagnosis: result.diagnosis)
        }
    }

    /// Logs the current state. Runs on every refresh, so it sees every change
    /// to the inputs, the team and the revealed opponents.
    private func recordProgress(team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        lastOpponentCount = opponents.count
        // After "New battle" the old opponents linger for a moment; don't log them as a new game.
        if awaitingOpponentClear {
            if opponents.isEmpty { awaitingOpponentClear = false }
            return
        }
        history.observe(inputs.observation, team: team, opponents: opponents, format: store.format)
    }

    // MARK: - Phone snapshots

    /// Applies a battle snapshot from the phone to the inputs.
    /// Energy read for our Pokémon, each known by its charged moves (`EnergyTracker.energies`): matched
    /// to team members by those moves' names, so a benched Pokémon's banked energy counts in a switch.
    func setMyEnergy(_ readings: [(moves: [String], energy: Double)], team: [TeamMember], store: RankingsStore) {
        var energy: [Int: Int] = [:]
        for (index, member) in team.enumerated() {
            let names = member.chargedMoveIds.compactMap { store.movesById[$0]?.name }
            let best = readings.max { a, b in
                a.moves.filter { m in names.contains { EnergyTracker.sameMove($0, m) } }.count
                    < b.moves.filter { m in names.contains { EnergyTracker.sameMove($0, m) } }.count
            }
            guard let best, best.moves.contains(where: { m in names.contains { EnergyTracker.sameMove($0, m) } }) else { continue }
            // Steps of 5: every fast move shouldn't re-run the coach.
            energy[index] = Int(best.energy / 5) * 5
        }
        if inputs.myEnergy != energy { inputs.myEnergy = energy }
    }

    /// The battle bot's action and reason, into this game's log (`ScreenCoachSource.onBotAction`).
    func logBotAction(_ note: String, team: [TeamMember], opponents: [TeamMember]) {
        history.observeBot(note, inputs.observation, team: team, opponents: opponents)
    }

    /// What the screen trackers see (Battle HUD → Read Screen): HP bars for both actives and our bench, and
    /// which of ours is out by the charged moves on its buttons (nicknames can't fool that). HP in steps of
    /// 0.05 so each fast move doesn't re-run the coach.
    func setTracked(_ t: ShadowBattler.Tracked, team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        var updated = inputs
        func stepped(_ hp: Double) -> Double { max(0.05, (hp * 20).rounded() / 20) }
        func moves(of member: TeamMember) -> [String] { member.chargedMoveIds.compactMap { store.movesById[$0]?.name } }
        func named(_ member: TeamMember, _ name: String) -> Bool {
            let species = store.name(forSpeciesId: member.speciesId)
            return PokemonNameMatching.samePokemon(String(species.prefix { $0 != "(" }), name)
        }
        // Ours: the member whose charged moves are on the buttons.
        let overlap = team.map { m in moves(of: m).filter { name in t.myMoves.contains { EnergyTracker.sameMove($0, name) } }.count }
        if let best = overlap.indices.max(by: { overlap[$0] < overlap[$1] }), overlap[best] > 0,
           !updated.fainted.contains(best) {
            updated.myActive = best
            myActiveEstablished = true
        }
        if let hp = t.myHP, team.indices.contains(updated.myActive) { updated.myHP[updated.myActive] = stepped(hp) }
        for (name, hp) in t.myBenchHP {
            if let i = team.indices.first(where: { $0 != updated.myActive && named(team[$0], name) }) { updated.myHP[i] = stepped(hp) }
        }
        // Theirs: the slot whose species is the one the screen names.
        if let name = t.opponentName, let hp = t.opponentHP,
           let i = opponents.indices.first(where: { named(opponents[$0], name) }), i == updated.opponentActive {
            updated.opponentHP[i] = stepped(hp)
        }
        if updated != inputs { inputs = updated }
    }

    /// The opponent model's energy estimates (`OpponentTracker`), matched to the revealed opponents by
    /// species name. Its expected energy, in steps of 5 like ours.
    func setOpponentEnergy(_ estimates: [OpponentTracker.Estimate], opponents: [TeamMember], store: RankingsStore) {
        var energy: [Int: Int] = [:]
        for (index, member) in opponents.enumerated() {
            guard let name = store.pokemonById[member.speciesId]?.speciesName,
                  let estimate = estimates.first(where: { PokemonNameMatching.matches(OpponentCatalog.key($0.name), OpponentCatalog.key(name)) })
            else { continue }
            energy[index] = Int(estimate.energy / 5) * 5
        }
        if inputs.opponentEnergy != energy { inputs.opponentEnergy = energy }
    }

    func apply(_ snapshot: BattleSnapshot, team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        hasPhoneData = true
        var updated = inputs

        // A fresh battle: everyone's back at full strength.
        if snapshot.myAlive == 3, snapshot.opponentAlive == 3 {
            // The battle start is the cue for the next game, even if the old opponents are
            // still on screen: with no game in progress, or a finished one, add a game; and a
            // game waiting for the old opponents to clear stops waiting.
            if history.current == nil || history.currentIsFinished { history.addGame(format: store.format) }
            awaitingOpponentClear = false
            updated.fainted = []
            updated.opponentFainted = []
            updated.myHP = [:]
            updated.opponentHP = [:]
            updated.myEnergy = [:]
            updated.opponentEnergy = [:]
            observedFastMoves = [:]
            // This block runs on every snapshot while both sides are still at three, so
            // the timers and the shield call are only cleared as the battle starts.
            if !atFullTeams {
                tempo = TempoTracker()
                incomingThrow = nil
            }
            atFullTeams = true
        } else if snapshot.myAlive != nil, snapshot.opponentAlive != nil {
            atFullTeams = false
        }

        // Who fainted comes from the "<name> fainted" message. (The Pokémon-left
        // icons only say how many, not which.)
        lastFaintMessages = snapshot.fainted
        staleFaints.formIntersection(snapshot.fainted)
        for name in snapshot.fainted where !staleFaints.contains(name) {
            applyFaint(named: name, to: &updated, snapshot: snapshot, team: team, opponents: opponents, store: store)
        }

        // Header snapshots only go out when the header changes, so the last reading is kept
        // and re-checked on every snapshot: a throw seen a moment later can confirm it.
        if let value = snapshot.myShields { shieldReading[true] = value }
        if let value = snapshot.opponentShields { shieldReading[false] = value }
        if let value = shieldReading[true] {
            updated.myShields = vetted(shields: value, current: updated.myShields, mine: true)
        }
        if let value = shieldReading[false] {
            updated.opponentShields = vetted(shields: value, current: updated.opponentShields, mine: false)
        }
        if let value = snapshot.opponentAlive { updated.opponentAlive = value }

        // Which of your Pokémon is out: by name, then type icons.
        let species = team.compactMap { Self.regularSpecies(of: $0, store: store) }
        if species.count == team.count,
           let index = BattleActiveMatcher.activeIndex(
            name: snapshot.myName ?? "", icons: snapshot.myIcons, team: species),
           !updated.fainted.contains(index) {
            // The faint banner is easy to miss. If the Pokémon-left count is lower
            // than the faints seen and a different Pokémon is now out, the one that
            // was out fainted (a swap by choice doesn't change the count).
            if myActiveEstablished, index != updated.myActive, team.indices.contains(updated.myActive),
               let alive = snapshot.myAlive, alive < team.count - updated.fainted.count {
                updated.fainted.insert(updated.myActive)
                updated.myHP[updated.myActive] = nil
            }
            updated.myActive = index
            myActiveEstablished = true
        }

        if updated != inputs { inputs = updated }

        // The result screen is the word on who won; it beats a guess from the faint count.
        if let result = snapshot.result, let id = history.observeResult(result) {
            reviewBattle(id, store: store)
        }

        if let lines = snapshot.screenText, !lines.isEmpty {
            observeMoves(lines, team: team, opponents: opponents, store: store)
            history.observeScreenText(lines)
        }

        if let flash = snapshot.flash {
            let targetMine = flashTargetIsMine(flash, flashY: snapshot.flashY, team: team, opponents: opponents, store: store)
            history.observeFlash(superEffective: flash == .superEffective, targetMine: targetMine, inputs.observation,
                                 team: team, opponents: opponents)
            // What an opposing fast move did to yours says what it is; a hit on theirs says nothing about their moves.
            if targetMine { observe(flash, team: team, opponents: opponents, store: store) }
        }

        // A move seen thrown changes the opponent we simulate; refresh picks it up.
        updateSeenMoves()
        trackTempo(team: team, opponents: opponents, store: store)
    }

    // MARK: - Shield readings

    /// When each side (true = yours) last threw a charged move, as seen on screen.
    private var lastThrowAt: [Bool: TimeInterval] = [:]
    /// A shield only breaks when the other side throws a charged move at it.
    private static let throwWindow: TimeInterval = 10
    /// With no throw seen, a lower reading has to last this long to be believed.
    private static let uncorroboratedHold: TimeInterval = 6
    /// A lower shield reading waiting to be believed, by side (true = yours).
    private var pendingShield: [Bool: (value: Int, since: TimeInterval)] = [:]
    /// The latest shield count read off the header, by side (true = yours).
    private var shieldReading: [Bool: Int] = [:]

    /// The colour reading is easily fooled by the header dimming or animating, so a
    /// drop is only believed when the other side has just thrown a charged move (a
    /// shield can't break otherwise), or after it has held for a good while. It falls
    /// one shield at a time, and rises only at the start of a battle.
    private func vetted(shields value: Int, current: Int, mine: Bool) -> Int {
        if value > current { return atFullTeams ? value : current }
        guard value < current else { pendingShield[mine] = nil; return current }

        let now = clock
        if pendingShield[mine]?.value != value { pendingShield[mine] = (value, now) }
        let since = pendingShield[mine]?.since ?? now
        let thrown = lastThrowAt[!mine].map { now - $0 < Self.throwWindow } ?? false
        guard thrown || now - since >= Self.uncorroboratedHold else { return current }
        pendingShield[mine] = nil
        return current - 1
    }

    // MARK: - Switch timers

    private var clock: TimeInterval { Date.timeIntervalSinceReferenceDate }

    /// A battle-ready copy of one Pokémon, at its usual stats.
    private func battler(_ member: TeamMember, shields: Int, store: RankingsStore) -> BattlePokemon? {
        guard let built = TeamBuilderModel.buildTeam([member], store: store),
              let combatant = built.combatants.first, let stats = built.stats.first
        else { return nil }
        return MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: store.movesById, shields: shields)
    }

    /// They threw `moveId`: work out whether to shield it.
    private func alertIncoming(moveId: String, team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        guard team.indices.contains(inputs.myActive), opponents.indices.contains(inputs.opponentActive) else { return }
        // Their set is a guess until seen; the move that just went off is certainly theirs.
        var theirs = Self.applying(seen: seenOpponentMoves, to: [opponents[inputs.opponentActive]])[0]
        if !theirs.chargedMoveIds.contains(moveId) { theirs.chargedMoveIds.append(moveId) }
        guard let attacker = battler(theirs, shields: inputs.opponentShields, store: store),
              let defender = battler(team[inputs.myActive], shields: inputs.myShields, store: store),
              let alert = ThrowAlert.incoming(
                moveId: moveId, attacker: attacker, defender: defender,
                defenderShields: inputs.myShields, attackerShields: inputs.opponentShields,
                defenderHP: inputs.myHP[inputs.myActive], attackerHP: inputs.opponentHP[inputs.opponentActive])
        else { return }
        incomingThrow = alert
        incomingThrowAt = clock
    }

    /// Brings the tempo tracker in line with who's on the field. Safe to call
    /// whenever the inputs may have changed: it only acts on differences.
    private func trackTempo(team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        let now = clock
        for index in inputs.fainted { tempo.fainted(.mine, index: index, at: now) }
        for index in inputs.opponentFainted { tempo.fainted(.theirs, index: index, at: now) }

        if team.indices.contains(inputs.myActive), !inputs.fainted.contains(inputs.myActive) {
            tempo.setActive(.mine, index: inputs.myActive, at: now)
        }
        if opponents.indices.contains(inputs.opponentActive), !inputs.opponentFainted.contains(inputs.opponentActive) {
            tempo.setActive(.theirs, index: inputs.opponentActive, at: now)
        }
    }

    /// Whether an effectiveness label was a hit on your Pokémon (true) or theirs.
    ///
    /// Where the label sits isn't reliable on its own: it floats and drifts, and a
    /// charged move's shows in the middle whoever it hit. So the types decide
    /// first. For each side, would its attack — its fast move, plus a charged move
    /// it just threw — give this label against the other side's types? If only one
    /// side's would, that's the attacker. Otherwise a charged throw just logged
    /// means a hit on the thrower's opponent, and failing that the label's position
    /// (lower half of the screen is yours, upper half theirs).
    private func flashTargetIsMine(_ flash: EffectivenessFlash, flashY: Double?, team: [TeamMember],
                                   opponents: [TeamMember], store: RankingsStore) -> Bool {
        let recent = history.recentCharged()

        func fits(_ moveId: String?, against types: [String]) -> Bool {
            guard let moveId, let move = store.move(id: moveId) else { return false }
            let multiplier = TypeChart.effectiveness(moveType: move.type, targetTypes: types)
            return flash == .superEffective ? multiplier > 1.01 : multiplier < 0.99
        }

        if team.indices.contains(inputs.myActive), opponents.indices.contains(inputs.opponentActive),
           let myTypes = Self.regularSpecies(of: team[inputs.myActive], store: store)?.displayTypes,
           let theirTypes = store.pokemonById[opponents[inputs.opponentActive].speciesId]?.displayTypes,
           // A throw that was seen but not named could be anything, so types can't say.
           recent?.moveId != nil || recent == nil {
            let mine = team[inputs.myActive], theirs = opponents[inputs.opponentActive]
            let theirFast = observedFastMoves[theirs.speciesId] ?? theirs.fastMoveId

            var mineMoves: [String?] = [mine.fastMoveId], theirMoves: [String?] = [theirFast]
            if let recent {
                if recent.mine { mineMoves.append(recent.moveId) } else { theirMoves.append(recent.moveId) }
            }
            let mineFit = mineMoves.contains { fits($0, against: theirTypes) }      // yours hit them
            let theirsFit = theirMoves.contains { fits($0, against: myTypes) }      // theirs hit you
            if mineFit != theirsFit { return theirsFit }
        }

        if let thrower = recent?.mine { return !thrower }
        return (flashY ?? 1) >= 0.5
    }

    /// Reads "<Pokémon> used <Move>!" banners out of the screen text and logs the
    /// charged moves they name. Your own move buttons show the same move names
    /// all the time, so only banners count. The rating after your charge-up
    /// swipe (NICE! / GREAT! / EXCELLENT!) marks a throw of yours even when the
    /// banner wasn't read.
    private func observeMoves(_ lines: [ScreenLine], team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        guard team.indices.contains(inputs.myActive), opponents.indices.contains(inputs.opponentActive) else { return }
        let text = lines.map(\.text)

        func mover(_ member: TeamMember, learnset: [String]) -> ChargedMoveMatcher.Mover {
            // "Ampharos (Shadow)" is "Ampharos" on screen.
            let full = store.name(forSpeciesId: member.speciesId)
            let name = full.split(separator: "(", maxSplits: 1, omittingEmptySubsequences: false).first
                .map { $0.trimmingCharacters(in: .whitespaces) } ?? full
            let moves = Set(learnset).union(member.chargedMoveIds).compactMap { id in
                store.move(id: id).map { (id: id, name: $0.name) }
            }
            return .init(name: name, moves: moves)
        }
        // Yours are the moves you have; theirs are anything they learn, since their set is a guess.
        let mine = mover(team[inputs.myActive], learnset: [])
        let theirMember = opponents[inputs.opponentActive]
        let theirs = mover(theirMember, learnset: store.pokemonById[theirMember.speciesId]?.chargedMoves ?? [])

        for match in ChargedMoveMatcher.matchBanners(text, mine: mine, theirs: theirs) {
            guard let owner = match.mine else { continue }
            lastThrowAt[owner] = clock
            history.observeCharged(moveId: match.moveId, mine: owner, inputs.observation, team: team, opponents: opponents)
            if !owner { alertIncoming(moveId: match.moveId, team: team, opponents: opponents, store: store) }
        }
        if text.contains(where: ChargedMoveMatcher.isThrowRating) {
            lastThrowAt[true] = clock
            history.observeCharged(moveId: nil, mine: true, inputs.observation, team: team, opponents: opponents)
        }
    }

    /// Marks the Pokémon a faint message names. A name can fit both sides (a
    /// mirror match); then the side whose Pokémon-left count dropped, or whose
    /// active Pokémon it is, gets it.
    private func applyFaint(named message: String, to inputs: inout Inputs, snapshot: BattleSnapshot,
                            team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        func base(_ pokemon: Pokemon) -> String {
            (pokemon.speciesName.split(separator: "(", maxSplits: 1, omittingEmptySubsequences: false).first
                .map(String.init) ?? pokemon.speciesName)
                .trimmingCharacters(in: .whitespaces)
                .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        }
        let text = message.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)

        let mine = team.indices.filter { index in
            !inputs.fainted.contains(index)
                && Self.regularSpecies(of: team[index], store: store).map { text.contains(base($0)) } == true
        }
        let theirs = opponents.indices.filter { index in
            !inputs.opponentFainted.contains(index)
                && store.pokemonById[opponents[index].speciesId].map { text.contains(base($0)) } == true
        }

        var side: Bool?          // true = yours, false = theirs
        switch (mine.isEmpty, theirs.isEmpty) {
        case (false, true): side = true
        case (true, false): side = false
        case (false, false):
            let myDrop = snapshot.myAlive.map { $0 < 3 - inputs.fainted.count } ?? false
            let theirDrop = snapshot.opponentAlive.map { $0 < 3 - inputs.opponentFainted.count } ?? false
            if myDrop != theirDrop {
                side = myDrop
            } else {
                let mineActive = mine.contains(inputs.myActive), theirsActive = theirs.contains(inputs.opponentActive)
                if mineActive != theirsActive { side = mineActive }
            }
        case (true, true): break
        }
        guard let side else { return }
        if side {
            inputs.fainted.insert(mine.contains(inputs.myActive) ? inputs.myActive : mine[0])
        } else {
            inputs.opponentFainted.insert(theirs.contains(inputs.opponentActive) ? inputs.opponentActive : theirs[0])
        }
    }

    /// The species with any `_shadow` suffix removed, so a shadow matches its
    /// regular name on screen.
    private static func regularSpecies(of member: TeamMember, store: RankingsStore) -> Pokemon? {
        var id = member.speciesId
        if id.hasSuffix("_shadow") { id = String(id.dropLast("_shadow".count)) }
        return store.pokemonById[id] ?? store.pokemonById[member.speciesId]
    }

    /// An effectiveness label means the opponent's fast move hit your active
    /// Pokémon. Of the fast moves they could have, only some are super effective
    /// (or resisted) against your types — if their current move isn't one of
    /// them, switch to one that is.
    private func observe(_ flash: EffectivenessFlash, team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        guard team.indices.contains(inputs.myActive), opponents.indices.contains(inputs.opponentActive),
              let mine = Self.regularSpecies(of: team[inputs.myActive], store: store),
              let theirs = store.pokemonById[opponents[inputs.opponentActive].speciesId]
        else { return }
        let opponent = opponents[inputs.opponentActive]

        let matching = theirs.fastMoves.filter { id in
            guard let move = store.move(id: id) else { return false }
            let multiplier = TypeChart.effectiveness(moveType: move.type, targetTypes: mine.displayTypes)
            return flash == .superEffective ? multiplier > 1.01 : multiplier < 0.99
        }
        guard !matching.isEmpty else { return }

        let label = flash == .superEffective ? "super effective" : "not very effective"
        let theirName = store.name(forSpeciesId: opponent.speciesId)
        if matching.contains(opponent.fastMoveId) {
            note = "\(theirName)'s fast move hit \(mine.speciesName) \(label) — matches \(store.move(id: opponent.fastMoveId)?.name ?? "its move")."
            return
        }
        // Prefer the ranked move among the ones that fit.
        let ranked = store.entry(id: opponent.speciesId)?.moveset.first
        guard let moveId = matching.first(where: { $0 == ranked }) ?? matching.first else { return }
        observedFastMoves[opponent.speciesId] = moveId
        note = "\(theirName)'s fast move hit \(mine.speciesName) \(label) — probably \(store.move(id: moveId)?.name ?? moveId)."
    }

    // MARK: - Coaching

    /// Re-runs the coach for `team` against the revealed `opponents`.
    func refresh(team: [TeamMember], opponents: [TeamMember], store: RankingsStore) {
        runTask?.cancel()
        recordProgress(team: team, opponents: opponents, store: store)
        trackTempo(team: team, opponents: opponents, store: store)
        narration = (team, opponents, store)

        guard !team.isEmpty else { phase = .needsTeam; advice = nil; return }
        guard !opponents.isEmpty else { phase = .needsOpponent; advice = nil; return }

        // Keep the selections inside the lists as they change.
        let active = min(max(inputs.myActive, 0), team.count - 1)
        let opponentActive = min(max(inputs.opponentActive, 0), opponents.count - 1)
        guard !inputs.fainted.contains(active) else { phase = .needsActive; advice = nil; return }
        // Their active Pokémon fainted and the next one hasn't shown yet.
        guard !inputs.opponentFainted.contains(opponentActive) else { phase = .needsOpponent; advice = nil; return }

        let alive = team.indices.filter { !inputs.fainted.contains($0) }
        let myTeamMembers = alive.map { team[$0] }
        let opponentAlive = opponents.indices.filter { !inputs.opponentFainted.contains($0) }
        let opponentMembers = Self.applying(seen: seenOpponentMoves, to: opponentAlive.map { opponents[$0] })
        guard let mine = TeamBuilderModel.buildTeam(myTeamMembers, store: store),
              mine.combatants.count == myTeamMembers.count,
              let theirs = TeamBuilderModel.buildTeam(opponentMembers, store: store),
              theirs.combatants.count == opponentMembers.count
        else { phase = .failed("Couldn't build one of the Pokémon for simulation."); advice = nil; return }

        let movesById = store.movesById
        let pokemonById = store.pokemonById
        let format = store.format
        let inputs = inputs
        phase = .thinking

        // HP is tracked by team / revealed index; the sim's teams drop the fainted.
        // Bucketed to tenths: the bars are read a few times a second and a 1–2%
        // wobble shouldn't count as a new situation (it reshuffles close calls).
        func bucketed(_ hp: Double?) -> Double? {
            guard let hp else { return nil }
            return hp > 0 ? max(0.1, (hp * 10).rounded() / 10) : hp
        }
        var myHP: [Int: Double] = [:]
        for (position, original) in alive.enumerated() { myHP[position] = bucketed(inputs.myHP[original]) }
        var opponentHP: [Int: Double] = [:]
        for (position, original) in opponentAlive.enumerated() { opponentHP[position] = bucketed(inputs.opponentHP[original]) }

        let myPosition = alive.firstIndex(of: active), theirPosition = opponentAlive.firstIndex(of: opponentActive)
        let theirCount = max(inputs.opponentAlive, opponentMembers.count)
        let situation = MidGameCoach.Situation(
            myShields: inputs.myShields, theirShields: inputs.opponentShields,
            myAlive: myTeamMembers.count, theirAlive: theirCount,
            myActiveName: store.name(forSpeciesId: team[active].speciesId),
            theirActiveName: store.name(forSpeciesId: opponents[opponentActive].speciesId),
            myActiveHP: myPosition.flatMap { myHP[$0] }, theirActiveHP: theirPosition.flatMap { opponentHP[$0] },
            myNames: myTeamMembers.map { store.name(forSpeciesId: $0.speciesId) },
            myActive: myPosition ?? 0)

        refreshInsights(
            mine: mine, theirs: theirs,
            teamIds: myTeamMembers.map(\.speciesId), opponentIds: opponentMembers.map(\.speciesId),
            myActive: myPosition, theirActive: theirPosition,
            // Could still be the lead matchup: nothing has fainted and only their first Pokémon has shown.
            leadPhase: inputs.fainted.isEmpty && inputs.opponentFainted.isEmpty && opponents.count == 1,
            opponentAlive: theirCount,
            situation: situation, myHP: myHP, opponentHP: opponentHP,
            seenMoves: seenOpponentMoves,
            format: format, movesById: movesById, pokemonById: pokemonById)

        runTask = Task {
            // The screen changes several times a second; wait for it to settle so
            // a burst of updates costs one simulation, not one each.
            try? await Task.sleep(for: .milliseconds(350))
            if Task.isCancelled { return }
            guard let myTeam = ThreeVThreeBattle.makeTeam(mine.combatants, stats: mine.stats, movesById: movesById),
                  let opponentTeam = ThreeVThreeBattle.makeTeam(theirs.combatants, stats: theirs.stats, movesById: movesById),
                  let myActive = alive.firstIndex(of: active),
                  let theirActive = opponentAlive.firstIndex(of: opponentActive)
            else { phase = .failed("Couldn't build one of the Pokémon for simulation."); return }

            let pool = await pool(for: format, pokemonById: pokemonById)
            if Task.isCancelled { return }

            var state = BattleCoach.State(
                myTeam: myTeam, myActive: myActive, myShields: inputs.myShields,
                opponentRevealed: opponentTeam, opponentActive: theirActive,
                opponentShields: inputs.opponentShields,
                opponentTeamSize: max(inputs.opponentAlive, opponentTeam.count))
            state.myHP = myHP
            state.opponentHP = opponentHP
            for (position, original) in alive.enumerated() { state.myEnergy[position] = inputs.myEnergy[original] }
            for (position, original) in opponentAlive.enumerated() { state.opponentEnergy[position] = inputs.opponentEnergy[original] }
            // The last tip for this same pairing carries over, so a close call
            // doesn't flip back and forth (see `BattleCoach.advice`).
            var standing: BattleCoach.Option.Action?
            if let last = incumbent, last.active == active, last.opponentActive == opponentActive {
                if let target = last.target {
                    standing = alive.firstIndex(of: target).map { .switchTo($0) }
                } else {
                    standing = .stay
                }
            }
            let result = await BattleCoach.advise(state, pool: pool, movesById: movesById, incumbent: standing)
            if Task.isCancelled { return }

            if let recommended = result?.recommended {
                var target: Int?
                if case .switchTo(let position) = recommended.action { target = alive[position] }
                incumbent = (active, opponentActive, target)
            }
            advice = result
            phase = result == nil ? .failed("Couldn't evaluate this situation.") : .ready
            adviceMatchup = "\(team[active].speciesId)|\(opponents[opponentActive].speciesId)"
            narrate()
        }
    }

    // MARK: - Lead plan and back line

    private struct LeadKey: Equatable {
        var team: [String]
        var myActive: Int
        var opponents: [String]
        var opponentAlive: Int
        var format: String
    }

    private struct MidKey: Equatable {
        var team: [String]
        var myActive: Int
        var opponents: [String]
        var theirActive: Int
        var myShields: Int
        var theirShields: Int
        var opponentAlive: Int
        var myHP: [Int: Double]
        var opponentHP: [Int: Double]
        /// New sightings of their moves change the call, so they're part of the key.
        var seen: [String: [String]]
        var format: String
    }

    /// Starts (or leaves running) the lead plan and the back-line guess. Unlike the
    /// advice, neither restarts on every refresh: they're keyed on who's in the
    /// matchup, so HP and shield changes mid-fight don't redo them or let the plan
    /// shift under you.
    private func refreshInsights(
        mine: (combatants: [MatchupSimulator.Combatant], stats: [BattlePokemon.Stats]),
        theirs: (combatants: [MatchupSimulator.Combatant], stats: [BattlePokemon.Stats]),
        teamIds: [String], opponentIds: [String],
        myActive: Int?, theirActive: Int?,
        leadPhase: Bool, opponentAlive: Int,
        situation: MidGameCoach.Situation, myHP: [Int: Double], opponentHP: [Int: Double],
        seenMoves: [String: [String]],
        format: RankingFormat, movesById: [String: Move], pokemonById: [String: Pokemon]
    ) {
        // The lead matchup ends the moment either side swaps out of it (or anyone
        // faints or a second Pokémon shows) and doesn't come back this game.
        if !leadEnded {
            if leadPhase, let myActive {
                if let pair = leadPair {
                    if pair.myActive != myActive || pair.opponentId != opponentIds[0] { leadEnded = true }
                } else {
                    leadPair = (myActive, opponentIds[0])
                }
            } else if leadPair != nil {
                leadEnded = true
            }
        }
        inLead = !leadEnded && leadPhase && myActive != nil

        // Lead plan: only while it's still the lead matchup.
        if inLead, let myActive, let theirActive {
            let key = LeadKey(team: teamIds, myActive: myActive, opponents: opponentIds,
                              opponentAlive: opponentAlive, format: format.id)
            if key != leadKey {
                leadKey = key
                leadTask?.cancel()
                leadPlan = nil
                leadTask = Task {
                    guard let myTeam = ThreeVThreeBattle.makeTeam(mine.combatants, stats: mine.stats, movesById: movesById),
                          let opponentTeam = ThreeVThreeBattle.makeTeam(theirs.combatants, stats: theirs.stats, movesById: movesById)
                    else { return }
                    let pool = await pool(for: format, pokemonById: pokemonById)
                    if Task.isCancelled { return }
                    let plan = await LeadCoach.plan(
                        myTeam: myTeam, lead: myActive,
                        opponentRevealed: opponentTeam, opponentLead: theirActive,
                        opponentTeamSize: opponentAlive, pool: pool, movesById: movesById)
                    if Task.isCancelled { return }
                    leadPlan = plan
                    narrate()
                }
            }
        } else if leadKey != nil {
            leadKey = nil
            leadTask?.cancel()
            leadPlan = nil
        }

        // Mid-game: once the lead is over. The sims (shield swing, endgame ranking)
        // are keyed on who's in play and the shields; the tips are rebuilt from the
        // latest screen state every time, so HP changes show up without a re-sim.
        if inLead {
            midTask?.cancel()
            midKey = nil
            midInsight = nil
            midGame = nil
        } else if let myActive, let theirActive {
            let key = MidKey(team: teamIds, myActive: myActive, opponents: opponentIds, theirActive: theirActive,
                             myShields: situation.myShields, theirShields: situation.theirShields,
                             opponentAlive: opponentAlive, myHP: myHP, opponentHP: opponentHP,
                             seen: seenMoves, format: format.id)
            if key != midKey {
                // A different team (someone fainted) makes the old ranking's indices meaningless.
                if midKey?.team != teamIds || midKey?.opponents != opponentIds { midInsight = nil }
                midKey = key
                midTask?.cancel()
                midTask = Task {
                    guard let myTeam = ThreeVThreeBattle.makeTeam(mine.combatants, stats: mine.stats, movesById: movesById),
                          let opponentTeam = ThreeVThreeBattle.makeTeam(theirs.combatants, stats: theirs.stats, movesById: movesById)
                    else { return }
                    let pool = await pool(for: format, pokemonById: pokemonById)
                    if Task.isCancelled { return }
                    let theirSeen = Set(seenMoves[opponentIds[theirActive]] ?? [])
                    let insight = await runDetached(priority: .userInitiated) {
                        MidGameCoach.analyze(
                            myTeam: myTeam, myActive: myActive, myHP: myHP,
                            opponentRevealed: opponentTeam, opponentActive: theirActive, opponentHP: opponentHP,
                            myShields: situation.myShields, theirShields: situation.theirShields,
                            opponentTeamSize: opponentAlive, pool: pool, movesById: movesById,
                            theirSeenMoves: theirSeen)
                    }
                    if Task.isCancelled { return }
                    midInsight = insight
                    midInsightMatchup = "\(teamIds[myActive])|\(opponentIds[theirActive])"
                    midGame = MidGameCoach.plan(latestSituation ?? situation, insight: insight)
                    narrate()
                }
            }
            latestSituation = situation
            // Until the sims land (or after, on a plain HP change) show the rules of thumb.
            midGame = MidGameCoach.plan(situation, insight: midInsight)
        }
    }

    // MARK: - The coach in the log

    /// The matchup on the field, as a key: your active and their active species.
    private func matchupKey(team: [TeamMember], opponents: [TeamMember]) -> String? {
        guard team.indices.contains(inputs.myActive), opponents.indices.contains(inputs.opponentActive) else { return nil }
        return "\(team[inputs.myActive].speciesId)|\(opponents[inputs.opponentActive].speciesId)"
    }

    /// Writes what to do from here into the battle log, in plain words — once per
    /// matchup, and again if the call for it changes. It waits until every sim behind
    /// the entry has landed for this exact matchup (the call, and the lead script or
    /// the bait call), so one matchup doesn't produce a half-finished entry and then
    /// a second.
    private func narrate() {
        guard let narration, phase == .ready, let advice,
              !inputs.fainted.contains(inputs.myActive), !inputs.opponentFainted.contains(inputs.opponentActive),
              let matchup = matchupKey(team: narration.team, opponents: narration.opponents),
              adviceMatchup == matchup
        else { return }
        if inLead {
            guard leadPlan != nil else { return }
        } else {
            guard midInsightMatchup == matchup else { return }
        }

        let call = advice.recommended
        // With the bot watching, a switch needs its agreement (names: species, as both sides use).
        let vetoed = call.action != .stay && botSwitchTarget.map { $0 != call.pokemonName } == true
        let key = "\(matchup)|\(call.action == .stay || vetoed ? "stay" : call.pokemonName)"
        guard key != lastNarrated else { return }

        let (team, opponents, store) = (narration.team, narration.opponents, narration.store)
        let me = team[inputs.myActive], them = opponents[inputs.opponentActive]
        let myName = store.name(forSpeciesId: me.speciesId), theirName = store.name(forSpeciesId: them.speciesId)

        var context = CoachNarrator.Context(
            myName: myName, theirName: theirName,
            myShields: inputs.myShields, theirShields: inputs.opponentShields)
        context.lead = inLead ? leadPlan : nil
        context.action = vetoed ? .stay : call.action
        if call.action != .stay && !vetoed { context.switchName = call.pokemonName }
        if vetoed { context.overruled = call.pokemonName }
        context.backup = advice.options.first { $0.action != .stay && $0.action != call.action }?.pokemonName
        if !inLead {
            context.bait = midInsight?.bait
            context.closer = midGame?.endgame.first { $0.role == .closer && $0.name != myName }?.name
        }
        context.timing = timing(me: me, them: them, store: store)

        let lines = CoachNarrator.lines(context)
        guard !lines.isEmpty else { return }
        lastNarrated = key
        history.observeCoach(lines, inputs.observation, team: team, opponents: opponents)
    }

    /// When to throw your first charged move, from the two fast moves' rhythm and
    /// who wins a tie. Nil when either fast move can't be read.
    private func timing(me: TeamMember, them: TeamMember, store: RankingsStore) -> CoachNarrator.Timing? {
        let theirFastId = observedFastMoves[them.speciesId] ?? them.fastMoveId
        guard let myFast = store.move(id: me.fastMoveId), let theirFast = store.move(id: theirFastId),
              let mine = battler(me, shields: inputs.myShields, store: store),
              let theirs = battler(them, shields: inputs.opponentShields, store: store)
        else { return nil }
        let charged = me.chargedMoveIds.compactMap { store.move(id: $0) }
        return CoachNarrator.timing(
            myFast: myFast, myCharged: charged, theirFast: theirFast,
            myAttack: mine.stats.atk, theirAttack: theirs.stats.atk)
    }

    private func pool(for format: RankingFormat, pokemonById: [String: Pokemon]) async -> [TeamFinder.Candidate] {
        if let cached = poolCache[format.id] { return cached }
        guard let entries = try? await DataService.shared.rankings(for: format) else { return [] }
        let built = TeamFinderModel.buildPool(
            entries: entries, poolSize: 40, cpCap: format.cp, pokemonById: pokemonById)
        poolCache[format.id] = built
        return built
    }
}
