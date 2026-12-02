//
//  BattleHUDReader.swift
//  PokeParty
//
//  Pixel readers for the parts of the battle screen the header doesn't cover, both
//  needed to decide what to do on a turn (positions measured on iPhone Mirroring
//  frames, cropped to the phone's screen, as fractions of that screen):
//   - the HP bars floating over each Pokémon — thin white-outlined bars, filled
//     from the left in a colour that shifts from green toward red as HP drops,
//     with a dark track for what's gone. They move with the camera, so they're
//     found by their shape rather than read at a fixed spot;
//   - your two charged-move buttons at the bottom — circles that fill from the
//     bottom with the move's colour as energy builds, and light up with a solid
//     white ring when the move can be thrown.
//  No OCR; like `BattleHeaderReader` these sample BGRA pixels.
//

import BattleObservation
import CoreVideo
import Foundation

// MARK: - HP bars

nonisolated enum HPBarReader {
    /// The bar's white outline: a run of near-white pixels at least this wide (fraction of the screen width).
    private static let minOutline = 0.15
    private static let maxOutline = 0.45
    /// Rows between a bar's top and bottom outline (fraction of the screen height).
    private static let interior = 0.003...0.018
    /// A guard against pathological frames (a white-out has runs on nearly every row); court
    /// lines alone give hundreds, so this is generous.
    private static let maxRuns = 4000

    private struct Run { var y: Int, x0: Int, x1: Int }
    private struct Outline { var top: Int, bottom: Int, x0: Int, x1: Int }

    /// Every HP bar found, top to bottom. Empty when none is on screen (charged-move
    /// animations hide them) or the frame isn't BGRA.
    static func read(_ pixelBuffer: CVPixelBuffer) -> [HPBar] {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return [] }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)

        func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let o = y * rowBytes + x * 4
            return (Int(bytes[o + 2]), Int(bytes[o + 1]), Int(bytes[o]))
        }
        func isWhite(_ x: Int, _ y: Int) -> Bool {
            let o = y * rowBytes + x * 4
            let b = Int(bytes[o]), g = Int(bytes[o + 1]), r = Int(bytes[o + 2])
            // The outline is white over a semi-transparent panel: light grey-blue, not pure white.
            return min(r, g, b) >= 150 && max(r, g, b) - min(r, g, b) <= 45
        }

        // 1. Long runs of white, row by row.
        let minRun = Int(minOutline * Double(w)), maxRun = Int(maxOutline * Double(w))
        var runs: [Run] = []
        for y in Int(0.08 * Double(h))..<Int(0.97 * Double(h)) {
            var x = 0
            while x < w {
                guard isWhite(x, y) else { x += 1; continue }
                let start = x
                while x < w, isWhite(x, y) { x += 1 }
                if x - start >= minRun, x - start <= maxRun { runs.append(Run(y: y, x0: start, x1: x - 1)) }
            }
            if runs.count > maxRuns { return [] }
        }

        // 2. Stack runs of the same extent on consecutive rows into outlines.
        var outlines: [Outline] = []
        for run in runs {
            if let index = outlines.lastIndex(where: {
                $0.bottom == run.y - 1 && abs($0.x0 - run.x0) <= 3 && abs($0.x1 - run.x1) <= 3
            }) {
                outlines[index].bottom = run.y
            } else {
                outlines.append(Outline(top: run.y, bottom: run.y, x0: run.x0, x1: run.x1))
            }
        }
        // A bar's outline is a thin line; a thick white block isn't.
        outlines = outlines.filter { $0.bottom - $0.top <= 6 }

        // 3. A bar is two outlines a few rows apart with a fill-then-track interior.
        let minGap = max(3, Int(interior.lowerBound * Double(h))), maxGap = Int(interior.upperBound * Double(h))
        var bars: [HPBar] = []
        for top in outlines {
            guard let bottom = outlines.first(where: {
                $0.top - top.bottom - 1 >= minGap && $0.top - top.bottom - 1 <= maxGap
                    && abs($0.x0 - top.x0) <= 5 && abs($0.x1 - top.x1) <= 5
            }) else { continue }
            // A real bar has a dark rim just inside each outline (the track's edge); haze, sky and
            // bright court lines don't.
            func meanLuminance(_ y: Int, from x0: Int, to x1: Int) -> Double {
                var total = 0, count = 0
                for x in stride(from: x0, through: x1, by: 6) {
                    let c = rgb(x, min(max(y, 0), h - 1))
                    total += (c.r * 3 + c.g * 6 + c.b) / 10
                    count += 1
                }
                return Double(total) / Double(max(count, 1))
            }
            let topEdge = meanLuminance(top.bottom, from: top.x0 + 4, to: top.x1 - 4)
            let bottomEdge = meanLuminance(bottom.top, from: bottom.x0 + 4, to: bottom.x1 - 4)
            guard topEdge - meanLuminance(top.bottom + 2, from: top.x0 + 4, to: top.x1 - 4) >= 40,
                  bottomEdge - meanLuminance(bottom.top - 2, from: bottom.x0 + 4, to: bottom.x1 - 4) >= 40 else { continue }

            let y = (top.bottom + bottom.top) / 2
            let left = top.x0 + 3, right = top.x1 - 3
            guard right - left >= 30 else { continue }
            // A bar is a rectangle. Require agreeing interior rows so a court line or
            // an effect crossing just the centre cannot become an HP measurement.
            let rows = [y - 1, y, y + 1].compactMap { fillFraction(y: $0, left: left, right: right, rgb: rgb) }.sorted()
            guard rows.count == 3, let low = rows.first, let high = rows.last, high - low <= 0.025 else { continue }
            let fill = rows[1]
            bars.append(HPBar(x: Double(top.x0) / Double(w), y: Double(y) / Double(h), fill: fill))
        }

        // Fallback for a bar whose outline is lost against a white Pokémon: its green fill is
        // still there, and the bar's full width is a fixed share of the screen, so a run of it is
        // enough to read the level. Only the green state (a low bar's yellow or red isn't looked for).
        func isMint(_ x: Int, _ y: Int) -> Bool {
            let c = rgb(x, y)
            return c.g >= 170 && c.g - c.r >= 40 && c.g - c.b >= 40
        }
        let minMint = Int(0.025 * Double(w)), fullInner = 0.2747 * Double(w)
        var mint: [Outline] = []        // reused as (top, bottom, x0, x1) of stacked fill runs
        for y in Int(0.08 * Double(h))..<Int(0.97 * Double(h)) {
            var x = 0
            while x < Int(0.84 * Double(w)) {     // the bench cards' bars are further right
                guard isMint(x, y) else { x += 1; continue }
                let start = x
                while x < w, isMint(x, y) { x += 1 }
                guard x - start >= minMint, x - start <= Int(fullInner) + 10 else { continue }
                if let i = mint.lastIndex(where: { $0.bottom == y - 1 && abs($0.x0 - start) <= 2 && abs($0.x1 - (x - 1)) <= 3 }) {
                    mint[i].bottom = y
                } else {
                    mint.append(Outline(top: y, bottom: y, x0: start, x1: x - 1))
                }
            }
        }
        // A bar's fill is a clean rectangle about 0.7% of the screen height tall; effect blobs are ragged.
        for group in mint where (Int(0.0055 * Double(h))...Int(0.0095 * Double(h)) + 1).contains(group.bottom - group.top + 1) {
            let y = Double(group.top + group.bottom) / 2 / Double(h)
            let x = Double(group.x0) / Double(w)
            // Already found by its outline?
            guard !bars.contains(where: { abs($0.y - y) < 0.02 && abs($0.x - x) < 0.03 }) else { continue }
            let fillWidth = group.x1 - group.x0 + 1
            // Green leaves and effects look like fill. A real bar that isn't full has its track beside the
            // fill: the rest of its width is clearly darker and dull.
            if Double(fillWidth) < fullInner * 0.95 {
                let row = (group.top + group.bottom) / 2
                let trackStart = group.x1 + 3, trackEnd = min(w - 1, group.x0 + Int(fullInner) - 2)
                guard trackEnd - trackStart >= 12 else { continue }
                func lum(_ c: (r: Int, g: Int, b: Int)) -> Int { (c.r * 3 + c.g * 6 + c.b) / 10 }
                let fillLum = lum(rgb(group.x0 + 2, row))
                let track = (trackStart...trackEnd).filter {
                    let c = rgb($0, row)
                    return lum(c) + 40 < fillLum && max(c.r, c.g, c.b) - min(c.r, c.g, c.b) < 60
                }.count
                guard Double(track) / Double(trackEnd - trackStart + 1) >= 0.7 else { continue }
            } else {
                // With no exposed track, colour and width alone also match leaves and
                // attack effects. Require some of the white frame above or below the fill.
                let columns = Array(stride(from: group.x0 + 3, through: group.x1 - 3, by: 3))
                let framed = columns.filter { x in
                    (-4 ... -1).contains { dy in isWhite(x, max(0, group.top + dy)) }
                        || (1...4).contains { dy in isWhite(x, min(h - 1, group.bottom + dy)) }
                }.count
                guard !columns.isEmpty, Double(framed) / Double(columns.count) >= 0.5 else { continue }
            }
            bars.append(HPBar(x: x, y: y, fill: min(1, Double(fillWidth) / fullInner)))
        }
        return bars.sorted { $0.y < $1.y }
    }

    /// How much of the interior row is fill, or nil when it isn't a bar (fill from the
    /// left, then a darker track, nothing else).
    private static func fillFraction(y: Int, left: Int, right: Int,
                                     rgb: (Int, Int) -> (r: Int, g: Int, b: Int)) -> Double? {
        func luminance(_ c: (r: Int, g: Int, b: Int)) -> Int { (c.r * 3 + c.g * 6 + c.b) / 10 }
        func saturation(_ c: (r: Int, g: Int, b: Int)) -> Int { max(c.r, c.g, c.b) - min(c.r, c.g, c.b) }
        func distance(_ a: (r: Int, g: Int, b: Int), _ b: (r: Int, g: Int, b: Int)) -> Int {
            max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b))
        }

        let width = right - left + 1
        // The first few pixels inside the outline are the track's dark rim, not the fill.
        let rim = 5
        let start = rgb(left + rim, y)
        // The fill is saturated (green … red); the track is a dull dark grey.
        guard saturation(start) >= 40 else {
            // No fill at the left end: an empty bar is dark all the way across.
            let dark = (left...right).filter { luminance(rgb($0, y)) < 150 && saturation(rgb($0, y)) < 40 }.count
            return Double(dark) / Double(width) >= 0.9 ? 0 : nil
        }
        var end = left + rim
        while end <= right, distance(rgb(end, y), start) <= 55 { end += 1 }
        let fillWidth = end - left
        if fillWidth >= width - 2 { return 1 }
        // Just after a hit, the HP it took shows as a bright segment (orange / yellow) that drains away
        // over a moment; the fill alone is the HP left. Skip that segment before the track.
        // Under the shield bubble's pink the track takes its tint (live 175757: (120, 70, 158)), still dark.
        func isTrack(_ c: (r: Int, g: Int, b: Int)) -> Bool {
            luminance(c) + 40 < luminance(start) && (saturation(c) < 60 || (luminance(c) < 110 && saturation(c) < 110))
        }
        var trackStart = end
        while trackStart <= right, !isTrack(rgb(trackStart, y)), luminance(rgb(trackStart, y)) >= 110 {
            let c = rgb(trackStart, y)
            // Damage drains as a warm yellow/orange segment. A different shade of
            // green is still fill, or an obscured bar: never treat its remaining
            // width as drained HP. Camera transitions exposed this as a false 9.7%.
            guard c.r >= c.g - 15, c.r - c.b >= 30 else { return nil }
            trackStart += 1
        }
        // Everything after should be track: clearly darker than the fill. (A ghost reaching the bar's
        // end leaves a few dim, still-tinted pixels of its fade, too few to judge.)
        if right - trackStart >= 6 {
            let track = (trackStart...right).filter { isTrack(rgb($0, y)) }.count
            guard Double(track) / Double(right - trackStart + 1) >= 0.85 else { return nil }
        } else if trackStart == end {
            return nil
        }
        return Double(fillWidth) / Double(width)
    }
}

// MARK: - Charged-move buttons

nonisolated enum ChargedButtonReader {
    /// Button centres and radii as fractions of the screen's width / height. A button
    /// swells when its move is ready (and gets the white ring), so the radii differ; a
    /// larger faint halo ring around both is not the button. A Pokémon with one charged
    /// move has a single button in the middle (x 0.5).
    /// A Mega with three charged moves has its own layout (`MoveLabel`): left and right further out, the third
    /// raised in the middle; the callers pass each button's centre from its name.
    static let centresX = [0.31, 0.69]
    static let centreY = MoveLabel.rowY

    /// The centre down the screen of the button in `slot` (2: a Mega's raised third).
    static func centreY(slot: Int) -> Double { slot == 2 ? MoveLabel.raisedY : centreY }
    private static let idleRadius = 0.0725
    private static let readyRadius = 0.0975
    /// The move's name under each button (rows, and half its width around the button's x), and how
    /// many white pixels in it (on a 648-pixel-wide screen) mean it's lit.
    private static let labelBand = 0.94...0.985
    private static let labelHalfWidth = 0.13
    private static let labelLitPixels = 40.0

    /// The box around each move name `nameBandMask` looks at, either side of where OCR read it (fractions of the
    /// screen): the name's letters and little else — wider, it took in the court's white lines and the scene.
    static let nameHalfWidth = 0.11
    static let nameHalfHeight = 0.018
    /// A letter's darkest channel: a dim name (move not ready) reads 120–140 on a 20–60 background, a lit one 240+.
    static let nameLetterLow = 110

    /// The move names (at `spots`, as OCR read them) as a mask of light grey pixels, every other pixel each way:
    /// their letters, dim or lit. What's there while the buttons hide (the minigame, a charged move's animation)
    /// or a pressed button's glow makes a different mask (`sameNames`).
    static func nameBandMask(_ pixelBuffer: CVPixelBuffer, spots: [SIMD2<Double>]) -> [Bool] {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return [] }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        var mask: [Bool] = []
        for spot in spots {
            let rows = stride(from: max(0, Int((spot.y - nameHalfHeight) * Double(h))),
                              to: min(h, Int((spot.y + nameHalfHeight) * Double(h))), by: 2)
            let columns = stride(from: max(0, Int((spot.x - nameHalfWidth) * Double(w))),
                                 to: min(w, Int((spot.x + nameHalfWidth) * Double(w))), by: 2)
            for y in rows {
                for x in columns {
                    let o = y * rowBytes + x * 4
                    let b = Int(bytes[o]), g = Int(bytes[o + 1]), r = Int(bytes[o + 2])
                    let low = min(r, g, b), high = max(r, g, b)
                    mask.append(low >= nameLetterLow && high - low <= 40)
                }
            }
        }
        return mask
    }

    /// A template mask with fewer lit samples than this can't vouch for the names being there (live: ~285 with two
    /// names on a 500-pixel-wide screen).
    static let nameBandMinLit = 30
    /// The share of lit pixels two masks have in common (Jaccard) for the same names on screen. Live 2026-12-02
    /// 114237: 0.97–1.0 while the buttons showed, 0.3–0.6 with one pressed, 0 once they hid.
    static let nameBandSame = 0.75

    static func sameNames(_ a: [Bool], _ b: [Bool]) -> Double {
        guard a.count == b.count else { return 0 }
        var both = 0, either = 0
        for (x, y) in zip(a, b) where x || y {
            either += 1
            if x && y { both += 1 }
        }
        return either == 0 ? 0 : Double(both) / Double(either)
    }

    /// The buttons' fill and ready state, for each button given (slot and centre x; both
    /// standard ones by default). This can't tell whether the buttons are showing at all (they
    /// hide while a charged move animates), so the caller gates on the move names the text pass
    /// reads under them, and takes the centres from there. `yShift` moves the row, as
    /// `BattleHeaderReader` does for the header.
    static func read(_ pixelBuffer: CVPixelBuffer,
                     centres: [(slot: Int, x: Double, y: Double)] = centresX.enumerated().map { ($0.offset, $0.element, centreY) },
                     yShift: Double = 0) -> [ChargedButton] {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return [] }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let idle = idleRadius * Double(w), swollen = readyRadius * Double(w)

        func pixel(_ x: Double, _ y: Double) -> (r: Int, g: Int, b: Int)? {
            let px = Int(x.rounded()), py = Int(y.rounded())
            guard px >= 0, py >= 0, px < w, py < h else { return nil }
            let o = py * rowBytes + px * 4
            return (Int(bytes[o + 2]), Int(bytes[o + 1]), Int(bytes[o]))
        }
        func luminance(_ c: (r: Int, g: Int, b: Int)) -> Int { (c.r * 3 + c.g * 6 + c.b) / 10 }

        var buttons: [ChargedButton] = []
        for (slot, fraction, centre) in centres {
            let cx = fraction * Double(w), cy = (centre + yShift) * Double(h)
            // The name sits the same way under every button: the band moves with a raised one.
            let nameShift = centre - centreY + yShift

            /// The brightest pixel across the swollen ring's width at an angle — the white ring.
            func whiteRing(at angle: Double) -> (r: Int, g: Int, b: Int)? {
                var best: (r: Int, g: Int, b: Int)?
                for offset in stride(from: -10.0, through: 4.0, by: 2.0) {
                    guard let c = pixel(cx + (swollen + offset) * cos(angle), cy + (swollen + offset) * sin(angle)) else { continue }
                    if best == nil || luminance(c) > luminance(best!) { best = c }
                }
                return best
            }

            // Ready: a solid white ring all the way round.
            let around = (0..<24).compactMap { whiteRing(at: Double($0) / 24 * 2 * .pi) }
            let white = around.filter { min($0.r, $0.g, $0.b) >= 225 }.count
            let ringed = around.count >= 20 && Double(white) / Double(around.count) >= 0.7
            // Or: the move's name under the button turns from dim grey to white (and the swollen button's
            // rim reaches down into its band). The ring is often broken by the throw prompt's glow and
            // swipe trails; the name rarely is.
            var lit = 0
            for y in Int((labelBand.lowerBound + nameShift) * Double(h))..<min(h, Int((labelBand.upperBound + nameShift) * Double(h))) {
                for x in max(0, Int((fraction - labelHalfWidth) * Double(w)))..<min(w, Int((fraction + labelHalfWidth) * Double(w))) {
                    guard let c = pixel(Double(x), Double(y)) else { continue }
                    if min(c.r, c.g, c.b) >= 235 { lit += 1 }
                }
            }
            let ready = ringed || Double(lit) >= labelLitPixels * Double(w) / 648

            buttons.append(ChargedButton(slot: slot, fill: ready ? 1 : fillLevel(cx: cx, cy: cy, r: idle, pixel: pixel), ready: ready))
        }
        return buttons
    }

    /// How full the circle is. The fill's top is a straight horizontal edge right across the
    /// button, brighter below than above; the button's face is translucent, so what's behind it
    /// (a Pokémon, swipe trails, the tap indicator's rings) makes edges too, but not ones that line
    /// up across the whole circle. So each row is scored by how many columns step up in brightness
    /// across it, and the best-supported row is the fill's top. No such row: empty, or full —
    /// a full button is a solid disc of the move's colour, clearly brighter than the scene around it.
    private static func fillLevel(cx: Double, cy: Double, r: Double,
                                  pixel: (Double, Double) -> (r: Int, g: Int, b: Int)?) -> Double {
        func luminance(_ x: Double, _ y: Double) -> Int? { pixel(x, y).map { ($0.r * 3 + $0.g * 6 + $0.b) / 10 } }
        let columns = stride(from: -0.8, through: 0.8, by: 0.2).map { $0 * r }
        let gap = max(2.0, r * 0.05)
        var best = (support: 0.0, y: cy + r)
        for y in stride(from: cy - r * 0.92, through: cy + r * 0.92, by: 1.0) {
            // Only the columns inside the circle at this height (and clear of its rim).
            let halfWidth = (r * r - (y - cy) * (y - cy)).squareRoot() * 0.85
            let inside = columns.filter { abs($0) <= halfWidth }
            guard inside.count >= 3 else { continue }
            var steps = 0
            for dx in inside {
                guard let above = luminance(cx + dx, y - gap), let below = luminance(cx + dx, y + gap) else { continue }
                if below - above >= 20 { steps += 1 }
            }
            let support = Double(steps) / Double(inside.count)
            if support > best.support { best = (support, y) }
        }
        guard best.support >= 0.6 else {
            // Inside: a ring of points between the icon and the rim. Outside: just beyond the rim.
            let angles = stride(from: 0.0, to: 2 * .pi, by: .pi / 6)
            let inside = angles.compactMap { luminance(cx + 0.6 * r * cos($0), cy + 0.6 * r * sin($0)) }
            let outside = angles.compactMap { luminance(cx + 1.25 * r * cos($0), cy + 1.25 * r * sin($0)) }
            guard inside.count >= 8, outside.count >= 8 else { return 0 }
            // The tap indicator's rings and the button's halo light up parts of the outside, and the icon
            // or a swipe parts of the inside: compare the inside's median with the outside's darker quarter.
            let inner = inside.sorted(), outer = outside.sorted()
            return inner[inner.count / 2] - outer[outer.count / 4] >= 30 ? 1 : 0
        }
        return min(1, max(0, (cy + r - best.y) / (2 * r)))
    }
}

// MARK: - Switch cards

nonisolated enum SwitchCardReader {
    /// Measured on iPhone Mirroring frames, as fractions of the (cropped) screen. The two
    /// square cards sit against the right edge; each has an HP bar near its foot.
    private static let cardX = 0.840...0.972
    private static let cardTops = [0.577, 0.668]
    private static let cardHeight = 0.061
    private static let barY = [0.631, 0.7215]
    private static let barLeft = 0.853
    private static let barFull = 0.103

    /// The cards showing on this frame. Charged-move animations hide them, so an empty list is normal.
    static func read(_ pixelBuffer: CVPixelBuffer) -> [SwitchCard] {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return [] }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)

        func rgb(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
            let o = min(max(y, 0), h - 1) * rowBytes + min(max(x, 0), w - 1) * 4
            return (Int(bytes[o + 2]), Int(bytes[o + 1]), Int(bytes[o]))
        }
        func luminance(_ c: (r: Int, g: Int, b: Int)) -> Int { (c.r * 3 + c.g * 6 + c.b) / 10 }
        /// The bar's fill: bright and saturated (mint green, yellow or red as HP drops).
        func isFill(_ c: (r: Int, g: Int, b: Int)) -> Bool {
            max(c.r, c.g, c.b) - min(c.r, c.g, c.b) >= 38 && luminance(c) >= 110
        }

        var cards: [SwitchCard] = []
        for slot in 0..<2 {
            // The HP bar: the longest run of fill on the bar's rows, with none a few rows above or below (a thin bar).
            var best = (length: 0, start: 0)
            for dy in -1...1 {
                let y = Int((barY[slot] * Double(h)).rounded()) + dy
                var x = Int((cardX.lowerBound - 0.01) * Double(w))
                let end = Int((cardX.upperBound + 0.01) * Double(w))
                while x < end {
                    guard isFill(rgb(x, y)) else { x += 1; continue }
                    let start = x
                    while x < end, isFill(rgb(x, y)) { x += 1 }
                    if x - start > best.length { best = (x - start, start) }
                }
            }
            let fullWidth = barFull * Double(w)
            guard Double(best.length) >= 0.15 * fullWidth, abs(Double(best.start) - barLeft * Double(w)) <= 0.025 * Double(w) else { continue }
            let midX = best.start + best.length / 2
            let thin = [-6, 6].allSatisfy { !isFill(rgb(midX, Int(barY[slot] * Double(h)) + $0)) }
            guard thin else { continue }

            // Lit share over probes in the clear margins either side of the portrait, and a strip along the top.
            let x0 = cardX.lowerBound * Double(w), cw = (cardX.upperBound - cardX.lowerBound) * Double(w)
            let y0 = cardTops[slot] * Double(h), ch = cardHeight * Double(h)
            var lit = 0, total = 0
            func probe(_ fx: Double, _ fy: Double) {
                total += 1
                let x = Int(x0 + fx * cw), y = Int(y0 + fy * ch)
                // Judged against the scene just left of the card, since a translucent card's brightness
                // depends on what's behind it: a ready card is darker than that scene, a cooldown overlay lighter.
                let scene = [0.015, 0.03, 0.045].map { luminance(rgb(Int(x0 - $0 * Double(w)), y)) }.reduce(0, +) / 3
                if luminance(rgb(x, y)) > scene + 8 { lit += 1 }
            }
            for fy in stride(from: 0.30, through: 0.62, by: 0.04) {
                for fx in [0.06, 0.10, 0.14, 0.86, 0.90, 0.94] { probe(fx, fy) }
            }
            for fx in stride(from: 0.30, through: 0.70, by: 0.05) { probe(fx, 0.05) }

            cards.append(SwitchCard(slot: slot, hp: min(1, Double(best.length) / fullWidth), lit: Double(lit) / Double(total)))
        }
        return cards
    }
}
