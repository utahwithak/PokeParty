import BattleCore
import Foundation
import Testing
@testable import PokeParty

@Suite struct WinningMatchupSwitchTests {
    private struct GameMaster: Decodable {
        var pokemon: [Pokemon]
        var moves: [Move]
    }

    private func advisor() throws -> BattleAdvisor {
        try advisor([("ursaluna", "SCRATCH", ["ICE_PUNCH", "HIGH_HORSEPOWER"]),
                     ("melmetal", "THUNDER_SHOCK", ["DOUBLE_IRON_BASH", "DYNAMIC_PUNCH"])])
    }

    private func advisor(_ members: [(id: String, fast: String, charged: [String])], cpCap: Int = 10000) throws -> BattleAdvisor {
        let resources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("PokeParty/Resources")
        let data = try Data(contentsOf: resources.appendingPathComponent("seed_gamemaster.json"))
        let master = try JSONDecoder().decode(GameMaster.self, from: data)
        let rankings = try JSONDecoder().decode([RankingEntry].self, from:
            Data(contentsOf: resources.appendingPathComponent("seed_rankings_\(cpCap).json")))
        let moves = Dictionary(master.moves.map { ($0.moveId, $0) }, uniquingKeysWith: { first, _ in first })
        func member(_ id: String, fast: String, charged: [String]) throws -> (battler: BattlePokemon, speciesName: String) {
            let species = try #require(master.pokemon.first { $0.speciesId == id })
            let combatant = MatchupSimulator.Combatant(species: species, shadow: false,
                                                      fastMoveId: fast, chargedMoveIds: charged)
            let stats = try #require(MatchupSimulator.optimalStats(for: combatant, cpCap: cpCap))
            let battler = try #require(MatchupSimulator.makeBattlePokemon(combatant, stats: stats, movesById: moves, shields: 2))
            return (battler, species.speciesName)
        }
        return BattleAdvisor(team: try members.map { try member($0.id, fast: $0.fast, charged: $0.charged) },
                             pokemon: master.pokemon, rankings: rankings, moves: master.moves, cpCap: cpCap, nets: (nil, nil, nil))
    }

    private func situation() -> BattleSituation {
        var situation = BattleSituation(
            opponent: "Metagross", opponentEnergy: 0, myEnergy: 0,
            opponentFastMove: "Shadow Claw", opponentSeenMoves: ["Meteor Mash", "Earthquake"],
            myName: "Ursaluna", myMoves: ["Ice Punch", "High Horsepower"],
            myShields: 2, opponentShields: 2, myHP: 1, opponentHP: 1)
        situation.myRoster = ["Ursaluna", "Melmetal", nil]
        situation.myFainted = [2]
        situation.myAlive = 2
        situation.opponentAlive = 3
        return situation
    }

    private func sableyeIntoCharjabug() throws -> (BattleAdvisor, BattleSituation) {
        let advisor = try advisor([("sableye_mega", "SHADOW_CLAW", ["FOUL_PLAY", "DAZZLING_GLEAM"]),
                                   ("ninetales_alolan", "POWDER_SNOW", ["WEATHER_BALL_ICE", "DAZZLING_GLEAM"]),
                                   ("marowak", "MUD_SLAP", ["BONE_CLUB", "ROCK_SLIDE"])], cpCap: 1500)
        var situation = BattleSituation(
            opponent: "Charjabug", opponentEnergy: 15, myEnergy: 0,
            opponentFastMove: "Volt Switch", opponentSeenMoves: [],
            myName: "Mega Sableye", myMoves: ["Foul Play", "Dazzling Gleam"],
            myShields: 2, opponentShields: 2, myHP: 0.92, opponentHP: 1)
        situation.myRoster = ["Mega Sableye", nil, nil]
        situation.myAlive = 3
        situation.opponentAlive = 3
        situation.opponentActive = 1
        situation.opponentSwitchIn = 43
        situation.opponentFastMoveSeen = true
        situation.opponents = [
            BattleOpponentState(name: "Starmie", energy: 8, fastMove: "Psywave", seenMoves: [], hp: 1),
            BattleOpponentState(name: "Charjabug", energy: 15, fastMove: "Volt Switch", seenMoves: [], hp: 1)
        ]
        situation.knownOpponents = [
            BattleKnownOpponent(speciesId: "starmie", speciesName: "Starmie", fastMoveId: "PSYWAVE",
                                fastConfirmed: false, chargedMoveIds: ["AQUA_JET", "POWER_GEM"], shadow: false),
            BattleKnownOpponent(speciesId: "charjabug", speciesName: "Charjabug", fastMoveId: "VOLT_SWITCH",
                                fastConfirmed: false, chargedMoveIds: ["X_SCISSOR", "DISCHARGE"], shadow: false)
        ]
        return (advisor, situation)
    }

    @Test func savesSableyeForRevealedStarmie() async throws {
        let (advisor, situation) = try sableyeIntoCharjabug()
        let advice = try #require(await advisor.switchAdvice(situation))
        #expect(advice.switchTo == "Marowak", "\(advice.reason)")
        #expect(advice.reason.contains("Starmie"))
    }

    @Test func reserveCounterHonorsOurSwitchCooldown() async throws {
        let (advisor, original) = try sableyeIntoCharjabug()
        var situation = original
        situation.mySwitchIn = 20
        #expect(await advisor.switchAdvice(situation) == nil)
    }

    @Test func faintedStarmieDoesNotNeedACounterSaved() async throws {
        let (advisor, original) = try sableyeIntoCharjabug()
        var situation = original
        situation.opponents[0].fainted = true
        situation.opponentAlive = 2
        let advice = try #require(await advisor.switchAdvice(situation))
        #expect(!advice.reason.contains("Starmie"))
    }

    @Test func depletedBenchCannotTriggerReserveSwap() async throws {
        let (advisor, original) = try sableyeIntoCharjabug()
        var situation = original
        situation.myRoster = ["Mega Sableye", "Ninetales", "Marowak"]
        situation.myBenchHP = [1: 0.02, 2: 0.02]
        let advice = try #require(await advisor.switchAdvice(situation))
        #expect(!advice.reason.contains("Starmie"))
    }

    @Test func `Ursaluna keeps its winning alignment against Shadow Claw Metagross`() async throws {
        let advice = try #require(await advisor().switchAdvice(situation()))
        #expect(advice.switchTo == nil)
    }

    @Test func `A depleted Ursaluna can still escape a losing position`() async throws {
        var situation = situation()
        situation.myHP = 0.02
        situation.myShields = 0
        situation.opponentEnergy = 100
        let advice = try #require(await advisor().switchAdvice(situation))
        #expect(advice.switchTo == "Melmetal")
    }

    /// Live 2026-11-29: Xerneas led into Ho-Oh and swapped to Metagross before Ho-Oh's fast move was seen.
    private func xerneasIntoHoOh(hp: Double) throws -> (BattleAdvisor, BattleSituation) {
        let advisor = try advisor([("xerneas", "GEOMANCY", ["CLOSE_COMBAT", "MOONBLAST"]),
                                   ("palkia_origin", "DRAGON_BREATH", ["AQUA_TAIL", "SPACIAL_REND"]),
                                   ("metagross", "SHADOW_CLAW", ["METEOR_MASH", "EARTHQUAKE"])])
        var situation = BattleSituation(
            opponent: "Ho-Oh", opponentEnergy: 0, myEnergy: 0,
            opponentFastMove: "Steel Wing", opponentSeenMoves: [],
            myName: "Xerneas", myMoves: ["Close Combat", "Moonblast"],
            myShields: 2, opponentShields: 2, myHP: hp, opponentHP: 1)
        situation.myRoster = ["Xerneas", "Palkia", "Metagross"]
        situation.myAlive = 3
        situation.opponentAlive = 3
        situation.opponentFastMoveSeen = false
        situation.opponentFastCandidates = ["Steel Wing", "Incinerate", "Extrasensory"]
        return (advisor, situation)
    }

    @Test func `A guessed fast move doesn't start a switch`() async throws {
        let (advisor, situation) = try xerneasIntoHoOh(hp: 0.3)
        let advice = try #require(await advisor.switchAdvice(situation))
        #expect(advice.switchTo == nil)
        // Seen, the same Steel Wing shreds Xerneas and Metagross comes in.
        var seen = situation
        seen.opponentFastMoveSeen = true
        #expect(try #require(await advisor.switchAdvice(seen)).switchTo == "Metagross")
    }

    @Test func `A matchup lost to every fast move still switches before one is seen`() async throws {
        let (advisor, situation) = try xerneasIntoHoOh(hp: 0.1)
        let advice = try #require(await advisor.switchAdvice(situation))
        #expect(advice.switchTo != nil)
    }
}
