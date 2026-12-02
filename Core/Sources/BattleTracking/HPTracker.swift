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

import BattleObservation
import Foundation

public struct HPTracker: Sendable {
    public enum Side: Sendable { case mine, theirs }

    public struct Drop: Equatable, Sendable {
        /// The first frame showing the lower level.
        public var t: TimeInterval
        /// Share of the bar lost.
        public var amount: Double
    }

    public struct Bar: Sendable {
        /// The current level (0…1), nil until read.
        public var level: Double?
        public var drops: [Drop] = []
        /// When the bar was last seen, and the readings since the level last changed.
        public var lastSeen: TimeInterval = -100
        /// What the bar should read before it has been: a Pokémon just in is full, or at the HP it left with.
        /// Only tells our bar from theirs during the camera swing of a switch-in.
        public var expected: Double?
        /// The level was worked out from a charged move's damage, not read (`estimate`): when, and the level
        /// before the hit.
        public var estimated: (at: TimeInterval, before: Double)?
        fileprivate var recent: [(t: TimeInterval, fill: Double)] = []
    }

    /// Where each side's bar starts in the normal view (fractions of the screen width).
    public static let myBarX = 0.0...0.2
    /// (From 0.40: during a charged move's camera swing our own bar was seen at x 0.35.)
    public static let theirBarX = 0.40...0.75
    /// Frames the level is the median of.
    public static let window = 3
    /// The smallest drop counted: about a pixel and a half of a 648-wide screen's bar.
    public static let minDrop = 0.006
    /// Legacy rise threshold. New Pokémon must be identified with `reset`, never inferred from HP alone.
    public static let newPokemonRise = 0.05
    /// How long after an estimate the bar may still show the HP from before the hit (the damage drains in).
    public static let estimateSettle: TimeInterval = 4

    public private(set) var mine = Bar()
    public private(set) var theirs = Bar()

    public init() {}

    public mutating func apply(_ bars: [HPBar], at t: TimeInterval) {
        // A bar in their range that reads as our level and nowhere near theirs is ours, moved by the camera.
        // Right after their switch-in their bar is unread: their expected level stands in, with a looser match
        // to ours (live 175757: Melmetal's 12% bar, swung over while Kyogre came in, became Kyogre's HP).
        func isOurs(_ bar: HPBar) -> Bool {
            guard let mine = mine.level, let level = theirs.level ?? theirs.expected else { return false }
            let near = theirs.level == nil ? 0.04 : 0.015
            return abs(bar.fill - mine) < near && abs(bar.fill - level) > 0.1
        }
        let theirBars = bars.filter { Self.theirBarX.contains($0.x) && !isOurs($0) }
        var myBars = bars.filter { Self.myBarX.contains($0.x) }
        if myBars.isEmpty { myBars = bars.filter { Self.theirBarX.contains($0.x) && isOurs($0) } }
        update(&mine, myBars, at: t)
        update(&theirs, theirBars, at: t)
    }

    /// A charged move's damage, worked out because the bars are hidden or too rarely read around it: the level
    /// stands until two agreeing frames read the bar again, either way. No drop is recorded.
    public mutating func estimate(_ side: Side, level: Double, at t: TimeInterval) {
        func set(_ bar: inout Bar) {
            guard let before = bar.level else { return }
            bar.level = min(max(level, 0), 1)
            bar.estimated = (t, before)
            bar.recent = []
        }
        if side == .mine { set(&mine) } else { set(&theirs) }
    }

    /// A new Pokémon on `side` (a switch the caller saw): its bar starts afresh, `expected` until read.
    public mutating func reset(_ side: Side, expected: Double? = nil) {
        if side == .mine { mine = Bar(expected: expected) } else { theirs = Bar(expected: expected) }
    }

    private func update(_ bar: inout Bar, _ readings: [HPBar], at t: TimeInterval) {
        // Ignore impossible measurements and apparent healing. Camera effects can look like a
        // full bar for several frames; only the caller's observed switch may start a new bar.
        let ceiling = bar.estimated == nil ? (bar.level ?? bar.expected) : nil
        let valid = readings.map(\.fill).filter { fill in
            fill.isFinite && (0...1).contains(fill)
                && (ceiling.map { fill <= $0 + Self.minDrop * 2 } ?? true)
        }
        guard let fill = valid.min() else { return }
        // Until the damage shows, the bar still reads as before the hit.
        if let e = bar.estimated, t - e.at < Self.estimateSettle, fill >= e.before - Self.minDrop { return }
        // After a gap (a charged move hid the bars) the old frames don't count toward the median.
        if t - bar.lastSeen > 1.5 { bar.recent = [] }
        bar.lastSeen = t
        bar.recent.append((t, fill))
        if bar.recent.count > Self.window { bar.recent.removeFirst() }
        // An unread bar takes two agreeing frames: charged moves and shields leave few clean ones, and a
        // Pokémon just in otherwise goes unread for a whole stretch (live 175757: Kyogre unread 157–172 s).
        // An estimated one is replaced the same way, up or down.
        if bar.level == nil || bar.estimated != nil, bar.recent.count >= 2 {
            let a = bar.recent[bar.recent.count - 2].fill, b = bar.recent[bar.recent.count - 1].fill
            if abs(a - b) <= Self.minDrop * 2 {
                bar.level = max(a, b)
                bar.estimated = nil
                return
            }
            if bar.estimated != nil { return }
        }
        guard bar.recent.count == Self.window else { return }
        let median = bar.recent.map(\.fill).sorted()[Self.window / 2]
        guard let level = bar.level else { return }
        if level - median >= Self.minDrop {
            // Timed at the first of the frames at the new level.
            let first = bar.recent.first { $0.fill <= median + Self.minDrop / 2 }?.t ?? t
            bar.drops.append(Drop(t: first, amount: level - median))
            bar.level = median
        }
    }
}
