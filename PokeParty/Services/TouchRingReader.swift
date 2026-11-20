//
//  TouchRingReader.swift
//  PokeParty
//
//  Finds the phone's touch indicators in a frame: every tap through iPhone
//  Mirroring or Device Hub shows a thin white ring at the touch that grows for
//  a few tenths of a second, often with a second ring inside it. Reading them
//  turns a plain screen recording into a list of taps, so the trackers and the
//  shadow battler can follow play that didn't come through the Mac's mouse.
//
//  No OCR: white pixels vote for the centres of circles through them (a Hough
//  transform — the rings overlap each other and the buttons, so they can't be
//  picked out as separate blobs), and each candidate must be white most of the
//  way round and hollow.
//

import CoreVideo
import Foundation

nonisolated struct TouchRing: Codable, Equatable, Sendable {
    /// The centre (fractions of the screen, top-left origin) and radius (fraction of its width).
    var x: Double
    var y: Double
    var radius: Double
}

nonisolated enum TouchRingReader {
    /// The bright ring's radius from just pressed to fading out, as a fraction of the screen width.
    /// (Its fainter outer companion grows larger and dimmer; it isn't needed.)
    static let radii = 0.02...0.11
    /// Samples and centre votes are on a grid this many pixels apart, on a 648-wide screen.
    private static let step = 2.0
    /// Share of a candidate circle's points that must be white.
    private static let minSupport = 0.75

    static func read(_ pixelBuffer: CVPixelBuffer) -> [TouchRing] {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return [] }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let step = max(1.0, (Self.step * Double(w) / 648).rounded())
        let gw = Int(Double(w) / step), gh = Int(Double(h) / step)
        guard gw > 20, gh > 20 else { return [] }

        func isWhite(_ x: Int, _ y: Int) -> Bool {
            guard x >= 0, y >= 0, x < w, y < h else { return false }
            let o = y * rowBytes + x * 4
            let b = bytes[o], g = bytes[o + 1], r = bytes[o + 2]
            let lo = min(r, g, b), hi = max(r, g, b)
            return lo >= 205 && hi - lo <= 40
        }

        // 1. White samples on the grid, below the header (its white text and bars make ring-like
        //    shapes, and taps up there don't matter for battle play).
        var samples: [(x: Int, y: Int)] = []
        for gy in Int(Double(gh) * 0.2)..<Int(Double(gh) * 0.985) {
            for gx in 0..<gw where isWhite(Int(Double(gx) * step), Int(Double(gy) * step)) { samples.append((gx, gy)) }
        }
        guard !samples.isEmpty, samples.count < 20_000 else { return [] }

        // 2. Each sample votes for the centres of every circle through it, per radius (in grid units).
        let radii = Array(stride(from: radii.lowerBound * Double(gw), through: radii.upperBound * Double(gw), by: 1.0))
        var rings: [TouchRing] = []
        var votes = [UInt16](repeating: 0, count: gw * gh)
        for r in radii {
            for i in votes.indices { votes[i] = 0 }
            let n = max(12, Int(2 * .pi * r / 1.0))
            let offsets = (0..<n).map { k -> (Int, Int) in
                let a = Double(k) / Double(n) * 2 * .pi
                return (Int((r * cos(a)).rounded()), Int((r * sin(a)).rounded()))
            }
            var unique: [(Int, Int)] = []
            for o in offsets where unique.last.map({ $0 != o }) ?? true { unique.append(o) }
            for s in samples {
                for (dx, dy) in unique {
                    let cx = s.x + dx, cy = s.y + dy
                    guard cx >= 0, cy >= 0, cx < gw, cy < gh else { continue }
                    votes[cy * gw + cx] &+= 1
                }
            }
            // 3. Peaks with enough votes, confirmed by sampling the circle at full resolution.
            let need = UInt16(max(8, 0.45 * 2 * .pi * r))
            for cy in 1..<(gh - 1) {
                for cx in 1..<(gw - 1) {
                    let v = votes[cy * gw + cx]
                    guard v >= need else { continue }
                    // A local maximum among its neighbours.
                    var isPeak = true
                    for dy in -1...1 { for dx in -1...1 where (dx != 0 || dy != 0) && votes[(cy + dy) * gw + cx + dx] > v { isPeak = false } }
                    guard isPeak else { continue }
                    let px = Double(cx) * step, py = Double(cy) * step, pr = r * step
                    let points = 48
                    var hits = 0
                    for k in 0..<points {
                        let a = Double(k) / Double(points) * 2 * .pi
                        // Within a pixel or two of the radius (the stroke is 3–4 pixels).
                        if (-2...2).contains(where: { d in isWhite(Int((px + (pr + Double(d)) * cos(a)).rounded()), Int((py + (pr + Double(d)) * sin(a)).rounded())) }) { hits += 1 }
                    }
                    guard Double(hits) / Double(points) >= minSupport else { continue }
                    // Thin: a few pixels inside and outside the stroke aren't white (an edge of a white
                    // area or effect is white on one side all the way round).
                    let gap = 6.0 * Double(w) / 648
                    let clear = (0..<24).filter { k in
                        let a = Double(k) / 24 * 2 * .pi
                        return !isWhite(Int((px + (pr - gap) * cos(a)).rounded()), Int((py + (pr - gap) * sin(a)).rounded()))
                            && !isWhite(Int((px + (pr + gap) * cos(a)).rounded()), Int((py + (pr + gap) * sin(a)).rounded()))
                    }.count
                    guard clear >= 20 else { continue }
                    // Hollow: the middle isn't white all over (a white blob, a letter).
                    let inner = (0..<12).filter { k in
                        let a = Double(k) / 12 * 2 * .pi
                        return isWhite(Int((px + pr * 0.5 * cos(a)).rounded()), Int((py + pr * 0.5 * sin(a)).rounded()))
                    }.count
                    guard inner <= 6 else { continue }
                    let ring = TouchRing(x: px / Double(w), y: py / Double(h), radius: pr / Double(w))
                    // The same circle found again at the next radius: keep the better-supported first find.
                    if !rings.contains(where: { abs($0.x - ring.x) < 0.012 && abs($0.y - ring.y) < 0.006 && abs($0.radius - ring.radius) < 0.008 }) {
                        rings.append(ring)
                    }
                }
            }
        }
        return rings
    }
}

/// Turns each frame's touch rings into taps. A ring grows from the touch, so a ring is a new tap when
/// the frame before had none at that spot at least as small; a tap repeated on the same spot shows as a
/// fresh small ring inside the previous one's grown ring. Concentric rings of one touch count once.
nonisolated struct TapDetector: Sendable {
    struct Tap: Equatable, Sendable {
        /// When the finger went down (the frame's time less the ring's delay), on the frames' clock.
        var t: TimeInterval
        /// Where (fractions of the screen, top-left origin).
        var x: Double
        var y: Double
    }

    /// Rings this close (fraction of the screen width / height) are the same spot.
    static let sameSpot = 0.05
    /// A ring may read this much smaller than it did a frame earlier and still be the same one.
    static let shrinkSlack = 0.006
    /// A ring first shows about 0.2 s after the tap (measured on isolated clicks through Mirroring and
    /// Device Hub) at a radius of ~0.045 of the screen width, then grows ~0.02 per 0.1 s and is gone by
    /// +0.4 s. So a new tap's ring is small, and the tap was this long before the frame.
    static let newRadius = 0.06
    static let ringDelay = 0.2

    /// The last frame's rings: one per spot, the smallest there.
    private var previous: [TouchRing] = []
    /// Ring-shaped things that stayed put across frames (a real ring grows every frame).
    private var fixtures: [TouchRing] = []

    /// The new taps on this frame.
    mutating func update(_ rings: [TouchRing], at t: TimeInterval) -> [Tap] {
        var spots: [TouchRing] = []
        for ring in rings.sorted(by: { $0.radius < $1.radius }) where !spots.contains(where: { Self.near($0, ring) }) {
            spots.append(ring)
        }
        // Something ring-shaped that doesn't change from frame to frame is part of the scene.
        let still = spots.filter { spot in previous.contains { Self.same($0, spot) } }
        fixtures = fixtures.filter { fixture in spots.contains { Self.same($0, fixture) } } + still
        let taps = spots.filter { spot in
            spot.radius <= Self.newRadius && !fixtures.contains { Self.same($0, spot) }
                && !previous.contains { Self.near($0, spot) && $0.radius <= spot.radius + Self.shrinkSlack }
        }.map { Tap(t: t - Self.ringDelay, x: $0.x, y: $0.y) }
        previous = spots
        return taps
    }

    private static func same(_ a: TouchRing, _ b: TouchRing) -> Bool {
        abs(a.x - b.x) < 0.006 && abs(a.y - b.y) < 0.004 && abs(a.radius - b.radius) < 0.004
    }

    private static func near(_ a: TouchRing, _ b: TouchRing) -> Bool {
        abs(a.x - b.x) < sameSpot && abs(a.y - b.y) < sameSpot * 0.5
    }
}
