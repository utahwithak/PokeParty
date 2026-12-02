//
//  BubbleReader.swift
//  PokeParty
//
//  Finds the charge-up minigame's bubbles: after a charged move is pressed,
//  translucent discs carrying the move type's icon fly across the screen (each
//  type its own way — water streams in from the upper right), and swiping
//  through them powers the move up. Every bubble's icon is solid white, so the
//  reader looks for compact white blobs of about an icon's size, which the
//  swipe trail (long and thin) and the touch ring (hollow) aren't.
//
//  No OCR. Foundation + CoreVideo only.
//

import CoreVideo
import Foundation

nonisolated struct Bubble: Codable, Equatable, Sendable {
    /// The icon's centre, fractions of the screen (top-left origin).
    var x: Double
    var y: Double
    /// The icon's size, fraction of the screen width.
    var size: Double
}

nonisolated enum BubbleReader {
    /// Icon width / height in screen widths. Dark crescents reach 0.12 and Ground glyphs 0.14
    /// in the compact Device Hub capture; the former 0.09 limit discarded both before tracking.
    static let iconSize = 0.025...0.15
    /// Share of the icon's bounding box that's white: a solid glyph, not a ring or a stroke.
    static let minFill = 0.3
    /// Longest side over shortest: a glyph is roughly square, the trail isn't.
    static let maxAspect = 2.6
    /// An icon pixel: every channel at least this bright, and channels within this of each other. (Looser
    /// thresholds catch more of the water drop's blue-grey shading but more glows too: no better on the recordings.)
    static let minWhite = 215
    static let maxTint = 40
    /// Where bubbles fly: below the header, above the buttons' row.
    static let band = 0.25...0.9

    static func read(_ pixelBuffer: CVPixelBuffer, moveType: String? = nil) -> [Bubble] {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return [] }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return [] }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        // A grid of about 3 px on a 648-wide screen.
        let step = max(1, Int((3.0 * Double(w) / 648).rounded()))
        let gw = w / step, gh = h / step
        guard gw > 20, gh > 20 else { return [] }
        let y0 = Int(Double(gh) * band.lowerBound), y1 = Int(Double(gh) * band.upperBound)

        var white = [Bool](repeating: false, count: gw * gh)
        for gy in y0..<y1 {
            for gx in 0..<gw {
                let o = gy * step * rowBytes + gx * step * 4
                let b = bytes[o], g = bytes[o + 1], r = bytes[o + 2]
                let lo = min(r, g, b), hi = max(r, g, b)
                white[gy * gw + gx] = Int(lo) >= BubbleReader.minWhite && Int(hi) - Int(lo) <= BubbleReader.maxTint
            }
        }

        // Connected white blobs (4-neighbour flood fill), kept when icon-sized, solid and compact.
        var seen = [Bool](repeating: false, count: gw * gh)
        var bubbles: [Bubble] = []
        var stack: [Int] = []
        for start in white.indices where white[start] && !seen[start] {
            var count = 0, minX = Int.max, maxX = 0, minY = Int.max, maxY = 0
            stack.append(start)
            seen[start] = true
            while let i = stack.popLast() {
                count += 1
                let x = i % gw, y = i / gw
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
                for n in [i - 1, i + 1, i - gw, i + gw] where n >= 0 && n < white.count && white[n] && !seen[n] {
                    if (n == i - 1 && x == 0) || (n == i + 1 && x == gw - 1) { continue }
                    seen[n] = true
                    stack.append(n)
                }
            }
            let bw = Double(maxX - minX + 1), bh = Double(maxY - minY + 1)
            let sizeW = bw / Double(gw), sizeH = bh * Double(h) / Double(w) / Double(gh)
            // Not the rating text (NICE! / GREAT! / EXCELLENT!, centred at y ≈ 0.30), whose letters are icon-sized.
            let cx = (Double(minX + maxX) / 2 + 0.5) / Double(gw), cy = (Double(minY + maxY) / 2 + 0.5) / Double(gh)
            guard !(cy > 0.26 && cy < 0.34 && cx > 0.3 && cx < 0.7) else { continue }
            guard iconSize.contains(sizeW), iconSize.contains(sizeH),
                  max(bw, bh) / min(bw, bh) <= maxAspect,
                  Double(count) / (bw * bh) >= minFill else { continue }
            if moveType == "ground" {
                // The Android Mud Bomb recording (2026-12-02, 14:03 UTC) also
                // contains icon-sized white clouds, arena lines and touch trails.
                // A Ground glyph must sit inside an orange/brown disc in the
                // lower half of the screen. Sample outside the white glyph,
                // allowing for the disc's translucency over the Pokémon.
                guard cy >= 0.5 else { continue }
                let radius = max(sizeW, sizeH) * Double(w) * 0.9
                var samples = 0, orange = 0
                for index in 0..<16 {
                    let angle = Double(index) * .pi / 8
                    let x = Int((cx * Double(w) + cos(angle) * radius).rounded())
                    let y = Int((cy * Double(h) + sin(angle) * radius).rounded())
                    guard x >= 0, x < w, y >= 0, y < h else { continue }
                    let offset = y * rowBytes + x * 4
                    let b = Int(bytes[offset]), g = Int(bytes[offset + 1]), r = Int(bytes[offset + 2])
                    samples += 1
                    if r > 155, r - g >= 10, g - b >= 8, r - b >= 30 { orange += 1 }
                }
                guard samples >= 6, orange * 2 >= samples else { continue }
            }
            bubbles.append(Bubble(x: (Double(minX + maxX) / 2 + 0.5) / Double(gw),
                                  y: (Double(minY + maxY) / 2 + 0.5) / Double(gh),
                                  size: max(sizeW, sizeH)))
        }
        return bubbles
    }
}
