//
//  HPTracker.swift
//  PokeParty
//
//  Both Pokémon's HP from the bars over them (`HPBarReader`), and every drop:
//  each fast move that lands takes a small, steady bite out of the target's
//  bar, so the drops on our bar time the opponent's fast moves — their
//  cadence, phase and count, which the battle AI's timing and energy reasoning
//  need and the screen never shows directly.
//
//  In the normal battle view our bar starts at the left edge (x ≈ 0.06) and theirs
//  right of it, x ≈ 0.50–0.65 depending on the camera and the Pokémon's size.
//  A bar's reading jitters by a pixel and the reader sometimes reports a bar
//  twice, so a level is the median of the last few frames and a drop must hold.
//
//  Foundation only; times are seconds on any steady clock.
//

import Foundation

nonisolated struct HPTracker: Sendable {
    enum Side: Sendable { case mine, theirs }

    struct Drop: Equatable, Sendable {
        /// The first frame showing the lower level.
        var t: TimeInterval
        /// Share of the bar lost.
        var amount: Double
    }

    struct Bar: Sendable {
        /// The current level (0…1), nil until read.
        var level: Double?
        var drops: [Drop] = []
        /// When the bar was last seen, and the readings since the level last changed.
        var lastSeen: TimeInterval = -100
        fileprivate var recent: [(t: TimeInterval, fill: Double)] = []
    }

    /// Where each side's bar starts in the normal view (fractions of the screen width).
    static let myBarX = 0.0...0.2
    /// (From 0.40: during a charged move's camera swing our own bar was seen at x 0.35.)
    static let theirBarX = 0.40...0.75
    /// Frames the level is the median of.
    static let window = 3
    /// The smallest drop counted: about a pixel and a half of a 648-wide screen's bar.
    static let minDrop = 0.006
    /// A rise this big that holds is a new Pokémon (HP never goes up otherwise).
    static let newPokemonRise = 0.05

    private(set) var mine = Bar()
    private(set) var theirs = Bar()

    init() {}

    mutating func apply(_ bars: [HPBar], at t: TimeInterval) {
        // A bar in their range that reads as our level and nowhere near theirs is ours, moved by the camera.
        func isOurs(_ bar: HPBar) -> Bool {
            guard let mine = mine.level, let theirs = theirs.level else { return false }
            return abs(bar.fill - mine) < 0.015 && abs(bar.fill - theirs) > 0.1
        }
        let theirBars = bars.filter { Self.theirBarX.contains($0.x) && !isOurs($0) }
        var myBars = bars.filter { Self.myBarX.contains($0.x) }
        if myBars.isEmpty { myBars = bars.filter { Self.theirBarX.contains($0.x) && isOurs($0) } }
        update(&mine, myBars, at: t)
        update(&theirs, theirBars, at: t)
    }

    /// A new Pokémon on `side` (a switch the caller saw): its bar starts afresh.
    mutating func reset(_ side: Side) {
        if side == .mine { mine = Bar() } else { theirs = Bar() }
    }

    private func update(_ bar: inout Bar, _ readings: [HPBar], at t: TimeInterval) {
        guard !readings.isEmpty else { return }
        // A doubled bar (outline and fill fallback both found) reads as the lower of the two.
        let fill = readings.map(\.fill).min()!
        // After a gap (a charged move hid the bars) the old frames don't count toward the median.
        if t - bar.lastSeen > 1.5 { bar.recent = [] }
        bar.lastSeen = t
        bar.recent.append((t, fill))
        if bar.recent.count > Self.window { bar.recent.removeFirst() }
        guard bar.recent.count == Self.window else { return }
        let median = bar.recent.map(\.fill).sorted()[Self.window / 2]
        guard let level = bar.level else { bar.level = median; return }
        if level - median >= Self.minDrop {
            // Timed at the first of the frames at the new level.
            let first = bar.recent.first { $0.fill <= median + Self.minDrop / 2 }?.t ?? t
            bar.drops.append(Drop(t: first, amount: level - median))
            bar.level = median
        } else if median - level >= Self.newPokemonRise, bar.recent.allSatisfy({ $0.fill - level >= Self.newPokemonRise }) {
            bar = Bar(level: median, lastSeen: t, recent: bar.recent)
        }
    }
}
