//
//  EnergyTracker.swift
//  PokeParty
//
//  The practice battler's own energy (docs/PLAN_practice_battler.md), read off
//  the charged-move buttons. Each button fills from the bottom as energy builds,
//  in proportion to its move's cost (measured: plateaus of 9 energy read
//  .24/.46/.68 on a 40-cost button and .18/.34/.50 on a 55-cost one), so with the
//  costs known every unfilled button is a reading of the same energy, and a full
//  one is a lower bound.
//
//  Single frames are noisy — the tap indicator's white rings, fast-move swipe
//  trails and the buttons' entry animation all land on the buttons — so the
//  estimate is a median over recent frames, and it never falls while the
//  buttons stay up: energy only drops when a charged move goes off, and every
//  charged move (ours or theirs) hides the buttons. Energy is kept per Pokémon,
//  since it carries over while benched.
//
//  Foundation only; times are seconds on any steady clock, supplied by the caller.
//

import BattleObservation
import BattleCore
import Foundation

public struct EnergyTracker: Sendable {
    /// One charged move on the buttons.
    public struct Move: Equatable, Sendable {
        public var slot: Int
        /// The button's centre across the screen (`MoveLabel.buttonX`).
        public var x: Double
        /// Its key in `costs` when it matched one ("PSYSHOCK"), else the letters read under the button.
        public var name: String
        /// Its energy cost, when the name matched one in `costs`.
        public var cost: Int?
        /// The button's centre down the screen (`MoveLabel.buttonY`): a Mega's third is raised.
        public var y: Double = MoveLabel.rowY

        public init(slot: Int, x: Double, name: String, cost: Int?, y: Double = MoveLabel.rowY) {
            self.slot = slot
            self.x = x
            self.name = name
            self.cost = cost
            self.y = y
        }
    }

    /// A button at least this full counts as full (fills are read in fiftieths, and a ready
    /// button's ring can make a full one read a little short).
    public static let fullFill = 0.95
    /// Frames the median runs over.
    public static let window = 5
    /// The buttons slide in for this long after they appear; their first readings are junk.
    public static let settleTime: TimeInterval = 0.25
    /// The game's energy cap.
    public static let maxEnergy = Double(BattlePokemon.maxEnergy)

    /// Charged-move costs by name (letters only, upper case: "PSYSHOCK"). Names are matched
    /// fuzzily, since OCR mangles a letter now and then ("PSYSHOEK").
    public var costs: [String: Int] = [:]

    /// The header's name for our Pokémon, for notes (it can lag a switch; the moves don't).
    public private(set) var myName: String?
    /// The moves on the buttons, by slot; empty while the buttons are hidden.
    public private(set) var moves: [Move] = []
    /// The energy estimate, when the buttons have been read for long enough and at least one
    /// cost is known. While the buttons are hidden it's the last estimate.
    public private(set) var energy: Double?
    /// Each button's smoothed fill (0…1), by slot, while the buttons show.
    public private(set) var fill: [Int: Double] = [:]
    /// Every button has been full in this showing, so the buttons only say energy is at least the dearest move's
    /// cost: past that it doesn't show (it's banked up to 100). `energy` then counts fast moves (`fastMoves`).
    public private(set) var energyIsLowerBound = false
    /// Our team's fast moves (energy per move, seconds per move), each known by its Pokémon's charged moves (names
    /// as on the buttons). With all the buttons full, energy goes on rising one fast move per cooldown — fast moves
    /// run nonstop while the buttons show — where the buttons alone would leave it stuck at the dearest cost (live
    /// 2026-11-24 Crustle held at a believed 50 while Fury Cutter took it to the cap).
    public var fastMoves: [(charged: [String], gain: Double, seconds: Double)] = []
    /// When this showing of the buttons first gave an estimate (nil until it has, and while hidden).
    public private(set) var estimatedAt: TimeInterval?
    public private(set) var notes: [String] = []

    /// When the buttons last appeared; nil while they're hidden.
    private var shownAt: TimeInterval?
    /// Recent frames' fills and ready flags, newest last.
    private var recent: [[ChargedButton]] = []
    /// The lowest the energy can be in this showing of the buttons.
    private var floor: Double?
    private var recentTime: TimeInterval = 0
    /// Slots seen ringed (ready) in this showing of the buttons.
    private var ringed: Set<Int> = []
    /// The energy coming into this showing (the last estimate, after any throw of ours): all-full buttons can't
    /// tell it from the dearest cost, but nothing but our own throw lowers it.
    private var carried: Double?
    /// When the buttons were first all full in this showing, and the energy then: the start of the fast-move count.
    private var fullSince: (time: TimeInterval, energy: Double)?
    /// The moves of the last showing (kept while the buttons are hidden), to tell a new Pokémon
    /// when they come back.
    public private(set) var lastMoves: [Move] = []
    /// Energy of each Pokémon that has been out (by its moves), for when it comes back.
    private var saved: [String: Double] = [:]
    /// A throw of ours has been spent since the buttons hid (one throw per hiding).
    private var spentWhileHidden = false

    public init(costs: [String: Int] = [:]) {
        self.costs = costs
    }

    // MARK: - Reading

    /// Every Pokémon's energy as last known, each by its charged moves (names as in `costs`): the one
    /// out now and the ones benched since. Energy stays on a benched Pokémon, so this is what a switch
    /// would bring in.
    public var energies: [(moves: [String], energy: Double)] {
        var all = saved.map { (moves: $0.key.split(separator: "|").map(String.init), energy: $0.value) }
        let current = moves.isEmpty ? lastMoves : moves
        if let energy, !current.isEmpty {
            all.removeAll { entry in entry.moves.contains { name in current.contains { Self.sameMove($0.name, name) } } }
            all.append((current.map(\.name), energy))
        }
        return all
    }

    /// Whether the move in `slot` can be thrown: the game swells the button and rings it in white.
    /// A full button isn't enough — it can sit full for up to a second before it turns ready
    /// (measured; taps in that gap only fast-move) — so this is the ring. The ring flickers once the
    /// button swells, but a ready move stays ready until something is thrown, which hides the buttons:
    /// one ringed frame holds for the rest of the showing.
    public func isReady(_ slot: Int) -> Bool {
        moves.contains { $0.slot == slot } && ringed.contains(slot)
    }

    /// Whether the energy estimate agrees the move in `slot` is affordable: true when it covers the cost,
    /// or when there's no estimate (or cost) to go on. Guards against a misread ring latching a move "ready".
    public func energyAllows(_ slot: Int) -> Bool {
        guard let move = moves.first(where: { $0.slot == slot }), let cost = move.cost, let energy else { return true }
        return energy >= Double(cost) - 0.5 || energyIsLowerBound
    }

    /// A throw of `slot` didn't go: its ready ring was a misread (or it wasn't ready yet). It has to be seen again.
    public mutating func forgetReady(_ slot: Int) {
        ringed.remove(slot)
    }

    /// Whether there's enough energy for the move in `slot` (it's ready, or will be within about a
    /// second). From the energy estimate when the cost is known, else a full button.
    public func isCharged(_ slot: Int) -> Bool {
        guard let move = moves.first(where: { $0.slot == slot }) else { return false }
        if isReady(slot) { return true }
        if let cost = move.cost, let energy { return energy >= Double(cost) - 0.5 }
        return (fill[slot] ?? 0) >= Self.fullFill
    }

    /// The buttons are on screen (and have been for long enough to read).
    public func showing(at time: TimeInterval) -> Bool {
        shownAt.map { time - $0 >= Self.settleTime } ?? false
    }

    /// How long the buttons have been up in this showing (0 while hidden). A new Pokémon's buttons start afresh.
    public func shownFor(at time: TimeInterval) -> TimeInterval {
        shownAt.map { max(0, time - $0) } ?? 0
    }

    public mutating func takeNotes() -> [String] {
        defer { notes = [] }
        return notes
    }

    // MARK: - Updating

    /// We threw the move in `slot` (the caller knows; the buttons only say they've gone): the
    /// energy drops by its cost, until the buttons are back to read it.
    public mutating func noteThrow(slot: Int) {
        guard let move = (moves.isEmpty ? lastMoves : moves).first(where: { $0.slot == slot }),
              let cost = move.cost, let energy else { return }
        self.energy = max(0, energy - Double(cost))
        spentWhileHidden = true
        notes.append("threw \(move.name), energy \(Self.format(self.energy))")
    }

    /// Our "<name> used <move>!" banner: the move went off, whoever tapped it. Spends its cost unless a throw
    /// was already noted since the buttons hid (the bot's own, `noteThrow(slot:)`). Without it a throw by hand
    /// left the old energy standing until the buttons had been back for a few frames (live 175757: 63 believed
    /// for 10 s after High Horsepower, the buttons showing about 7).
    public mutating func noteThrow(named name: String) {
        guard moves.isEmpty, !spentWhileHidden, let energy,
              let move = lastMoves.first(where: { Self.sameMove($0.name, name) }), let cost = move.cost else { return }
        self.energy = max(0, energy - Double(cost))
        spentWhileHidden = true
        notes.append("used \(move.name), energy \(Self.format(self.energy))")
    }

    public mutating func apply(_ s: BattleSnapshot, at time: TimeInterval) {
        // A new battle: everyone starts with none.
        if s.battleStarted == true {
            saved = [:]
            energy = nil
            lastMoves = []
        }
        if let name = s.myName, !name.isEmpty { myName = name }
        if let labels = s.chargedMoves {
            if labels.isEmpty {
                if shownAt != nil { notes.append("buttons hidden at energy \(Self.format(energy))") }
                moves = []
                resetShowing(at: nil)
            } else {
                let incoming = labels.map { label -> Move in
                    let match = Self.match(label.name, in: costs)
                    return Move(slot: label.slot, x: label.buttonX, name: match?.key ?? Self.key(label.name), cost: match?.cost,
                                y: label.buttonY)
                }
                // Different moves are a different Pokémon (the header's name can lag a switch by seconds;
                // the buttons change at once). Its energy is what it had when it last went out. A name in a slot
                // the last read missed is the same Pokémon (live 175757: one name read, then both, swapped
                // Ursaluna's 8 energy for the 38 it had saved from before).
                let reference = moves.isEmpty ? lastMoves : moves
                let same = !reference.isEmpty
                    && incoming.contains { move in reference.contains { $0.slot == move.slot } }
                    && incoming.allSatisfy { move in
                        reference.first { $0.slot == move.slot }.map { Self.sameMove($0.name, move.name) } ?? true
                    }
                if !same {
                    if !reference.isEmpty, let energy { saved[Self.identity(reference)] = energy }
                    energy = savedEnergy(for: incoming)
                    moves = []
                    resetShowing(at: time)
                    notes.append("new moves \(incoming.map(\.name).joined(separator: " / ")), energy \(Self.format(energy))")
                } else if shownAt == nil {
                    resetShowing(at: time)
                }
                // OCR may miss one name on a pass; keep what the other slot already had.
                var updated = moves
                for move in incoming {
                    if let i = updated.firstIndex(where: { $0.slot == move.slot }) {
                        if updated[i].cost == nil || move.cost != nil { updated[i] = move }
                    } else {
                        updated.append(move)
                    }
                }
                moves = updated.sorted { $0.slot < $1.slot }
                lastMoves = moves
            }
        }
        if let buttons = s.chargedButtons, !buttons.isEmpty, let shownAt, time - shownAt >= Self.settleTime {
            recent.append(buttons)
            recentTime = time
            ringed.formUnion(buttons.filter(\.ready).map(\.slot))
            if recent.count > Self.window { recent.removeFirst() }
            for slot in Set(buttons.map(\.slot)) {
                let fills = recent.compactMap { $0.first { $0.slot == slot }.map { $0.ready ? 1 : $0.fill } }
                fill[slot] = Self.median(fills)
            }
            estimate()
        }
    }

    /// Starts a new showing of the buttons (`at` nil: they're hidden). Energy can fall between showings.
    private mutating func resetShowing(at time: TimeInterval?) {
        shownAt = time
        fill = [:]
        recent = []
        floor = nil
        estimatedAt = nil
        ringed = []
        energyIsLowerBound = false
        carried = time == nil ? nil : energy
        fullSince = nil
        if time != nil { spentWhileHidden = false }
    }

    /// The energy the smoothed fills say. An unfilled button reads it directly (fill × cost); a full
    /// one only says it's at least that move's cost. A full button can't be beside an unfilled one
    /// that costs less, so such a full reading is noise and is dropped.
    private mutating func estimate() {
        let costBySlot = Dictionary(moves.compactMap { m in m.cost.map { (m.slot, Double($0)) } }, uniquingKeysWith: { a, _ in a })
        guard !costBySlot.isEmpty, recent.count >= min(3, Self.window) else { return }
        var exact: [(cost: Double, energy: Double)] = [], full: [Double] = []
        for (slot, cost) in costBySlot {
            guard let level = fill[slot] else { continue }
            if level >= Self.fullFill { full.append(cost) } else { exact.append((cost, level * cost)) }
        }
        full.removeAll { cost in exact.contains { $0.cost <= cost } }
        let atLeast = full.max() ?? 0
        let reading: Double
        if !exact.isEmpty {
            reading = max(atLeast, Self.median(exact.map(\.energy)))
        } else if atLeast > 0 {
            reading = atLeast
        } else {
            return
        }
        var value = reading
        // Energy doesn't fall while the buttons show, so once they're all full they stay full — and the energy
        // is what it was coming in, plus our fast moves since.
        if exact.isEmpty {
            energyIsLowerBound = true
            value = max(value, carried ?? 0)
            if let rate = fastMoveRate() {
                if fullSince == nil { fullSince = (recentTime, value) }
                if let since = fullSince {
                    value = max(value, since.energy + ((recentTime - since.time) / rate.seconds).rounded(.down) * rate.gain)
                }
            }
        }
        value = min(Self.maxEnergy, value)
        if let floor { value = max(value, floor) }
        floor = value
        energy = value
        if estimatedAt == nil { estimatedAt = recentTime }
    }

    // MARK: - Helpers

    /// The fast move of the Pokémon on the buttons (`fastMoves`), when it's known.
    private func fastMoveRate() -> (gain: Double, seconds: Double)? {
        fastMoves.first { entry in entry.charged.contains { c in moves.contains { Self.sameMove($0.name, c) } } }
            .flatMap { $0.gain > 0 && $0.seconds > 0 ? ($0.gain, $0.seconds) : nil }
    }

    static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        let mid = sorted.count / 2
        return sorted.count % 2 == 1 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2
    }

    /// The upper-case letters of a move's name, the key into `costs`.
    public static func key(_ name: String) -> String {
        ObservationTextMatching.moveKey(name)
    }

    /// The move in `costs` whose name is closest to `name` (its key and cost), allowing about one
    /// wrong letter in four.
    public static func match(_ name: String, in costs: [String: Int]) -> (key: String, cost: Int)? {
        let key = key(name)
        guard key.count >= 3 else { return nil }
        if let exact = costs[key] { return (key, exact) }
        var best: (distance: Int, key: String, cost: Int)?
        for (candidate, cost) in costs where abs(candidate.count - key.count) <= max(key.count, candidate.count) / 4 {
            let distance = ObservationTextMatching.editDistance(key, candidate)
            guard distance <= max(key.count, candidate.count) / 4 else { continue }
            if best == nil || distance < best!.distance { best = (distance, candidate, cost) }
        }
        return best.map { ($0.key, $0.cost) }
    }

    /// Two readings of a move's name are the same move (names are keys already, or OCR'd ones).
    public static func sameMove(_ a: String, _ b: String) -> Bool {
        ObservationTextMatching.sameMove(a, b)
    }

    /// The saved energy of the Pokémon with these moves: the entry sharing the most of them (OCR can
    /// miss one name, so a showing may have been saved under one move).
    private func savedEnergy(for moves: [Move]) -> Double? {
        let best = saved.max { a, b in overlap(a.key, moves) < overlap(b.key, moves) }
        return best.flatMap { overlap($0.key, moves) > 0 ? $0.value : nil }
    }

    private func overlap(_ identity: String, _ moves: [Move]) -> Int {
        identity.split(separator: "|").filter { name in moves.contains { Self.sameMove(String(name), $0.name) } }.count
    }

    /// What a Pokémon's energy is saved under: its charged moves.
    private static func identity(_ moves: [Move]) -> String {
        moves.map(\.name).sorted().joined(separator: "|")
    }

    private static func format(_ energy: Double?) -> String {
        energy.map { String(format: "%.0f", $0) } ?? "?"
    }
}
