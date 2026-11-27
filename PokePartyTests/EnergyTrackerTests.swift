//
//  EnergyTrackerTests.swift
//  PokePartyTests
//

import BattleObservation
import Testing
@testable import PokeParty

@Suite struct EnergyTrackerTests {
    private static let costs = ["PSYSHOCK": 40, "FLAMETHROWER": 55, "SECRETSWORD": 35]

    private static func labels(_ names: [(String, Double)]) -> BattleSnapshot {
        var s = BattleSnapshot(myIcons: [])
        s.chargedMoves = names.map { MoveLabel(name: $0.0, x: $0.1) }
        return s
    }

    private static func buttons(_ fills: [(slot: Int, fill: Double, ready: Bool)]) -> BattleSnapshot {
        var s = BattleSnapshot(myIcons: [])
        s.chargedButtons = fills.map { ChargedButton(slot: $0.slot, fill: $0.fill, ready: $0.ready) }
        return s
    }

    /// Togekiss's buttons, shown at t = 0, then `frames` readings 0.1 s apart from t = 0.3.
    private static func tracker(frames: [[(slot: Int, fill: Double, ready: Bool)]]) -> EnergyTracker {
        var tracker = EnergyTracker(costs: costs)
        tracker.apply(labels([("PSYSHOCK", 0.31), ("FLAMETHROWER", 0.69)]), at: 0)
        for (i, frame) in frames.enumerated() { tracker.apply(buttons(frame), at: 0.3 + Double(i) * 0.1) }
        return tracker
    }

    @Test() func unfilledButtonsReadTheEnergyThroughTheirCosts() {
        // 18 energy: 0.45 of a 40-cost button, 0.33 of a 55-cost one.
        let tracker = Self.tracker(frames: Array(repeating: [(0, 0.45, false), (1, 0.33, false)], count: 5))
        #expect(abs((tracker.energy ?? 0) - 18) < 1)
        #expect(!tracker.isCharged(0))
        #expect(!tracker.isReady(0))
    }

    @Test() func aSingleNoisyFrameDoesNotMoveTheEstimate() {
        let steady: [(slot: Int, fill: Double, ready: Bool)] = [(0, 0.45, false), (1, 0.33, false)]
        let tracker = Self.tracker(frames: [steady, steady, [(0, 1.0, false), (1, 1.0, false)], steady, steady])
        #expect(abs((tracker.energy ?? 0) - 18) < 1)
    }

    @Test() func energyDoesNotFallWhileTheButtonsShow() {
        let tracker = Self.tracker(frames: Array(repeating: [(0, 0.68, false), (1, 0.50, false)], count: 4)
                                   + Array(repeating: [(0, 0.0, false), (1, 0.0, false)], count: 5))
        #expect(abs((tracker.energy ?? 0) - 27) < 1)
    }

    @Test() func aFullDearButtonBesideAnUnfilledCheapOneIsNoise() {
        let tracker = Self.tracker(frames: Array(repeating: [(0, 0.5, false), (1, 1.0, false)], count: 5))
        #expect(abs((tracker.energy ?? 0) - 20) < 1)
        #expect(!tracker.energyIsLowerBound)
    }

    @Test() func readyIsTheRingAndHoldsUntilTheButtonsHide() {
        var tracker = Self.tracker(frames: [[(0, 0.95, false), (1, 0.7, false)], [(0, 1, true), (1, 0.72, false)],
                                            [(0, 0.9, false), (1, 0.72, false)]])
        #expect(tracker.isReady(0))
        #expect(!tracker.isReady(1))
        tracker.apply(Self.labels([]), at: 2)
        #expect(!tracker.isReady(0))
    }

    @Test() func aFullButtonIsChargedButNotYetReady() {
        let tracker = Self.tracker(frames: Array(repeating: [(0, 1.0, false), (1, 0.8, false)], count: 5))
        #expect(tracker.isCharged(0))
        #expect(!tracker.isReady(0))
    }

    @Test() func aThrowTakesTheCostOffAndEachPokemonKeepsItsEnergy() {
        var tracker = Self.tracker(frames: Array(repeating: [(0, 0.9, false), (1, 0.82, false)], count: 5))
        let before = tracker.energy ?? 0
        tracker.apply(Self.labels([]), at: 2)
        tracker.noteThrow(slot: 0)
        #expect(abs((tracker.energy ?? 0) - (before - 40)) < 0.5)
        // A switch: Keldeo's single centred button.
        tracker.apply(Self.labels([("SECRET SWORD", 0.5)]), at: 3)
        #expect(tracker.moves.map(\.slot) == [0])
        #expect(tracker.moves.first?.x == 0.5)
        #expect(tracker.energy == nil)
        for i in 0..<5 { tracker.apply(Self.buttons([(0, 0.6, false)]), at: 3.3 + Double(i) * 0.1) }
        #expect(abs((tracker.energy ?? 0) - 21) < 1)
        // Togekiss back (OCR'd one name slightly wrong): its energy as it left.
        tracker.apply(Self.labels([("PSYSHOEK", 0.31), ("FLAMETHROWER", 0.69)]), at: 5)
        #expect(abs((tracker.energy ?? 0) - (before - 40)) < 0.5)
    }

    @Test() func energiesListTheBenchedAndTheActivePokemon() {
        var tracker = Self.tracker(frames: Array(repeating: [(0, 0.9, false), (1, 0.82, false)], count: 5))
        tracker.apply(Self.labels([("SECRET SWORD", 0.5)]), at: 3)
        for i in 0..<5 { tracker.apply(Self.buttons([(0, 0.6, false)]), at: 3.3 + Double(i) * 0.1) }
        let energies = tracker.energies
        #expect(energies.count == 2)
        let togekiss = energies.first { $0.moves.contains("PSYSHOCK") }
        #expect(abs((togekiss?.energy ?? 0) - 40.5) < 1)
        let keldeo = energies.first { $0.moves == ["SECRETSWORD"] }
        #expect(abs((keldeo?.energy ?? 0) - 21) < 1)
    }

    @Test() func aNewBattleClearsTheBankedEnergy() {
        var tracker = Self.tracker(frames: Array(repeating: [(0, 0.9, false), (1, 0.82, false)], count: 5))
        var go = BattleSnapshot(myIcons: [])
        go.battleStarted = true
        tracker.apply(go, at: 5)
        #expect(tracker.energies.isEmpty)
        #expect(tracker.energy == nil)
    }

    @Test() func moveNamesAreCapitalsAndNotLabels() {
        #expect(MoveLabel.isMoveName("PSYSHOCK"))
        #expect(MoveLabel.isMoveName("PSYSHOEK"))
        #expect(!MoveLabel.isMoveName("SURER EFFECTIVE"))
        #expect(!MoveLabel.isMoveName("Kyurem"))
        #expect(!MoveLabel.isMoveName("Switch in a new Pokémon?"))
        #expect(!MoveLabel.isMoveName("NOT NOW"))
        #expect(MoveLabel(name: "SECRET SWORD", x: 0.49).buttonX == 0.5)
        #expect(MoveLabel(name: "FLAMETHROWER", x: 0.68).slot == 1)
    }
}
