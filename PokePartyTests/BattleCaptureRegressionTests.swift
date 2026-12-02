#if os(macOS) && BETA_SCAN

import BattleCore
import BattleObservation
import BattleTracking
import CoreGraphics
import Dispatch
import Foundation
import ImageIO
import Testing
@testable import PokeParty

/// The capture JPEGs are local-only (gitignored), so the suite skips on checkouts without them.
private enum CaptureFixtures {
    static let names = ["compact-light-battle", "sidebar-battle", "sidebar-battle-before-shield",
                        "sidebar-incoming", "sidebar-matchmaking", "sidebar-party", "sidebar-shield-offer"]

    static var present: Bool {
        names.allSatisfy { FileManager.default.fileExists(atPath: url($0).path) }
    }

    static func url(_ name: String) -> URL {
        URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "Fixtures/BattleCapture/\(name).jpg")
    }
}

@Suite(.enabled(if: CaptureFixtures.present, "Battle capture fixtures are local-only and not in this checkout"))
nonisolated struct BattleCaptureRegressionTests {
    @Test(arguments: ["sidebar-party", "sidebar-matchmaking", "sidebar-incoming", "sidebar-battle"])
    func locatesPhoneWithDeviceSidebarShowing(_ name: String) async throws {
        let image = try await capture(name)
        let rect = try #require(ScreenCropper(style: .deviceFrame).screenRect(in: image))
        // Independently measured screen edges, excluding the black frame and Device Hub controls.
        #expect(abs(rect.minX - 560) <= 8)
        #expect(abs(rect.minY - 490) <= 8)
        #expect(abs(rect.width - 471) <= 12)
        #expect(abs(rect.height - 1024) <= 12)
    }

    @Test func `Melmetal transition does not turn a nearly full bar into a lethal chip`() async throws {
        let folder = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "recordings/2026-12-02T153308-HUD/frames")
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let cropper = ScreenCropper(style: .deviceFrame)
        var tracker = HPTracker()
        for index in 830...945 {
            let url = folder.appending(path: String(format: "%06d.jpg", index))
            let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
            let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
            let pixels = try #require(BattleFrameReader.pixelBuffer(from: cropper.crop(image)))
            tracker.apply(HPBarReader.read(pixels), at: Double(index) * 0.12)
        }
        #expect(try #require(tracker.theirs.level) > 0.8)
        #expect(try #require(tracker.mine.level) > 0.6)
    }

    @Test func concurrentLiveFramesPreserveConfirmedReadings() async throws {
        let image = ScreenCropper(style: .deviceFrame).crop(try await capture("sidebar-battle"))
        let (snapshots, snapshotSink) = AsyncStream<BattleSnapshot>.makeStream()
        let (opponents, opponentSink) = AsyncStream<OpponentReading>.makeStream()
        let reader = LiveBattleFrameReader(configuration: .init(
            requiresBattleHeaderForOpponent: true, readsHUD: true), handlers: .init(
                onReading: { reading, _, _ in if let reading { opponentSink.yield(reading) } },
                onSnapshot: { snapshotSink.yield($0) }))
        let results = await withTaskGroup(of: LiveBattleFrameReader.Result?.self) { group in
            for _ in 0..<8 { group.addTask { await reader.process(image, now: 100) } }
            var results: [LiveBattleFrameReader.Result] = []
            for await result in group { if let result { results.append(result) } }
            return results
        }
        // Shield counts require elapsed stability time, not just repeated reads.
        _ = await reader.process(image, now: 101)
        snapshotSink.finish()
        opponentSink.finish()
        var headers: [BattleSnapshot] = []
        for await snapshot in snapshots where snapshot.myShields != nil { headers.append(snapshot) }
        var confirmed: [OpponentReading] = []
        for await reading in opponents { confirmed.append(reading) }
        #expect(results.count == 8)
        #expect(results.allSatisfy { $0.panel && $0.lastBattleSeen == 100 })
        let header = try #require(headers.first)
        #expect(header.myName == "Dialga")
        #expect(header.myShields == 2)
        #expect(header.opponentShields == 2)
        #expect(confirmed.last?.name == "Mewtwo")
        #expect(confirmed.last?.cp == 4724)
    }

    @Test func readsNamesAndShieldsFromCapturedPixels() async throws {
        let cropper = ScreenCropper(style: .deviceFrame)
        let buffer = try #require(BattleFrameReader.pixelBuffer(from: cropper.crop(try await capture("sidebar-battle"))))
        let reader = BattleFrameReader(textMode: .inline)
        reader.requiresBattleHeaderForOpponent = true
        reader.readsHUD = true
        var snapshots: [BattleSnapshot] = []
        var opponents: [OpponentReading] = []
        reader.onSnapshot = { snapshots.append($0) }
        reader.onReading = { reading, _, _ in if let reading { opponents.append(reading) } }
        reader.process(buffer, now: 100)
        reader.process(buffer, now: 101)
        let header = try #require(snapshots.first { $0.myShields != nil })
        #expect(header.myName == "Dialga")
        #expect(header.myShields == 2)
        #expect(header.opponentShields == 2)
        #expect(header.myAlive == 3)
        #expect(header.opponentAlive == 3)
        #expect(opponents.last?.name == "Mewtwo")
        #expect(opponents.last?.cp == 4724)
    }

    @Test(arguments: [false, true])
    func capturedShieldPromptProducesCoachingWithTheObservedShields(useAdvisor: Bool) async throws {
        let cropper = ScreenCropper(style: .deviceFrame)
        let reader = BattleFrameReader(textMode: .inline)
        reader.requiresBattleHeaderForOpponent = true
        reader.readsHUD = true
        var shadow = ShadowBattler()
        if useAdvisor {
            shadow.shieldAdvisor = { situation in
                #expect(situation.myName == "Dialga")
                #expect(situation.opponent == "Mewtwo")
                #expect(situation.myShields == 2)
                #expect(situation.opponentShields == 2)
                return BattleShieldAdvice(shield: false, reason: "Save the shield for the next matchup")
            }
        }
        var now = 100.0
        reader.onSnapshot = { shadow.apply($0, at: now) }
        reader.onReading = { reading, icons, _ in
            if let reading { shadow.opponentSeen(reading.name, cp: reading.cp, icons: icons, at: now) }
        }
        // Establish the header before the prompt hides it; repeated frames confirm the opponent.
        for name in ["sidebar-battle-before-shield", "sidebar-battle-before-shield", "sidebar-incoming", "sidebar-shield-offer"] {
            let buffer = try #require(BattleFrameReader.pixelBuffer(from: cropper.crop(try await capture(name))))
            reader.process(buffer, now: now)
            now += 1
        }
        #expect(shadow.tracked.myName == "Dialga")
        #expect(shadow.tracked.opponentName == "Mewtwo")
        #expect(shadow.shields.myShields == 2)
        let call = try #require(shadow.calls.last { $0.kind == .shield })
        #expect(call.intended == (useAdvisor ? "not shield" : "shield"))
        #expect(call.reason == (useAdvisor ? "Save the shield for the next matchup" : "shields left"))
        #expect(shadow.intent == (useAdvisor ? "Don't shield — Save the shield for the next matchup" : "Shield — shields left"))
        #expect(shadow.plannedAction(at: now) == .shield(!useAdvisor))
    }

    @Test func partyOCRRecoversAllThreeMembers() async throws {
        let image = try await capture("sidebar-party")
        let buffer = try #require(BattleFrameReader.pixelBuffer(from: ScreenCropper(style: .deviceFrame).crop(image)))
        let reader = BattleFrameReader(textMode: .inline)
        var snapshots: [BattleSnapshot] = []
        reader.onSnapshot = { snapshots.append($0) }
        reader.process(buffer, now: 100)
        let party = try #require(snapshots.compactMap(\.partyScreen).first)
        #expect(party.members.map(\.name) == ["Xerneas7", "Palkia2", "Dialga8"])
        #expect(party.members.map(\.cp) == [3877, 4557, 4375])
    }

    @Test func productionAdvisorProducesAShieldHintFromCapturedPixels() async throws {
        struct GameMaster: Decodable { let pokemon: [Pokemon]; let moves: [Move] }
        let resources = URL(filePath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().appending(path: "PokeParty/Resources")
        let master = try JSONDecoder().decode(GameMaster.self, from:
            Data(contentsOf: resources.appending(path: "seed_gamemaster.json")))
        let rankings = try JSONDecoder().decode([RankingEntry].self, from:
            Data(contentsOf: resources.appending(path: "seed_rankings_10000.json")))
        let moves = Dictionary(master.moves.map { ($0.moveId, $0) }, uniquingKeysWith: { a, _ in a })
        // The actual recorded team; full simulation data comes from the tracked seed resources.
        let members = [
            ("xerneas", "GEOMANCY", ["CLOSE_COMBAT", "MOONBLAST"]),
            ("palkia_origin", "DRAGON_BREATH", ["AQUA_TAIL", "SPACIAL_REND"]),
            ("dialga_origin", "DRAGON_BREATH", ["ROAR_OF_TIME", "IRON_HEAD"])
        ]
        let team = try members.map { id, fast, charged in
            let species = try #require(master.pokemon.first { $0.speciesId == id })
            let stats = try #require(rankings.first { $0.speciesId == id }?.stats)
            let combatant = MatchupSimulator.Combatant(species: species, shadow: false,
                fastMoveId: fast, chargedMoveIds: charged)
            let battler = try #require(MatchupSimulator.makeBattlePokemon(combatant,
                stats: .init(atk: stats.atk, def: stats.def, hp: Int(stats.hp)), movesById: moves, shields: 2))
            return (battler: battler, speciesName: species.speciesName)
        }
        let advisor = BattleAdvisor(team: team, pokemon: master.pokemon, rankings: rankings,
            moves: master.moves, cpCap: 10000, nets: (nil, nil, nil))
        let catalog = OpponentCatalog(pokemon: master.pokemon, moves: master.moves, rankings: rankings, cpCap: 10000)
        var shadow = ShadowBattler(catalog: catalog)
        shadow.use(advisor)
        let cropper = ScreenCropper(style: .deviceFrame)
        let reader = BattleFrameReader(textMode: .inline)
        reader.requiresBattleHeaderForOpponent = true
        reader.readsHUD = true
        var now = 100.0
        reader.onSnapshot = { shadow.apply($0, at: now) }
        reader.onReading = { reading, icons, _ in
            if let reading { shadow.opponentSeen(reading.name, cp: reading.cp, icons: icons, at: now) }
        }
        for name in ["sidebar-party", "sidebar-battle-before-shield", "sidebar-battle-before-shield",
                     "sidebar-incoming", "sidebar-shield-offer"] {
            let buffer = try #require(BattleFrameReader.pixelBuffer(from: cropper.crop(try await capture(name))))
            reader.process(buffer, now: now)
            now += 1
        }
        let call = try #require(shadow.calls.last { $0.kind == .shield })
        #expect(call.intended == "shield")
        #expect(call.reason?.contains("Shadow Ball") == true)
        #expect(shadow.intent?.hasPrefix("Shield — ") == true)
        #expect(shadow.plannedAction(at: now) == .shield(true))
    }

    @Test func matchmakingDoesNotInventBattleStateOrCoaching() async throws {
        let image = try await capture("sidebar-matchmaking")
        let buffer = try #require(BattleFrameReader.pixelBuffer(from: ScreenCropper(style: .deviceFrame).crop(image)))
        let reader = BattleFrameReader(textMode: .inline)
        reader.requiresBattleHeaderForOpponent = true
        var shadow = ShadowBattler()
        var opponents: [OpponentReading] = []
        reader.onSnapshot = { shadow.apply($0, at: 100) }
        reader.onReading = { reading, _, _ in if let reading { opponents.append(reading) } }
        reader.process(buffer, now: 100)
        reader.process(buffer, now: 101)
        #expect(opponents.isEmpty)
        #expect(shadow.shields.myShields == nil)
        #expect(shadow.tracked.myName == nil)
        #expect(shadow.calls.isEmpty)
        #expect(shadow.intent == nil)
    }

    @Test func compactLightWindowStillReadsTheBattle() async throws {
        let cropper = ScreenCropper(style: .deviceFrame)
        let image = try await capture("compact-light-battle")
        let rect = try #require(cropper.screenRect(in: image))
        #expect(abs(rect.minX - 264) <= 8)
        #expect(abs(rect.minY - 386) <= 8)
        let buffer = try #require(BattleFrameReader.pixelBuffer(from: cropper.crop(image)))
        let shift = try #require(BattleHeaderReader.findShift(buffer))
        let header = try #require(BattleHeaderReader.read(buffer, yShift: shift))
        #expect(header.myShields == 2)
        #expect(header.opponentShields == 2)
        #expect(OpponentStripReader().read(buffer, yShift: shift)?.name == "Gyarados")
    }

    private func capture(_ name: String) async throws -> CGImage {
        let url = CaptureFixtures.url(name)
        // Decode fixture JPEGs before passing them to the readers. Otherwise the first
        // CGContext draw synchronously starts ImageIO's decoder on the test executor.
        let image: CGImage? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
                    continuation.resume(returning: nil)
                    return
                }
                let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
                continuation.resume(returning: CGImageSourceCreateImageAtIndex(source, 0, options))
            }
        }
        return try #require(image, "Unable to decode fixture: \(url.path)")
    }
}

#endif
