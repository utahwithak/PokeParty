//
//  ShadowFlameReader.swift
//  PokeParty
//
//  Tells a shadow Pokémon on the opponent's side by its flames: shadows burn
//  with dark violet wisps around the model (2026-11-24 a shadow Ho-Oh), which
//  Opponent Check's guess missed, so the sims took it for a regular one. The
//  model stands below its HP bar, so the share of flame-coloured pixels in a
//  box under the bar is the score; a stint's scores are pooled (the camera
//  isn't always on them, and charge effects tint the scene now and then).
//
//  EXPERIMENT (not in the app): on 2026-11-24 colour alone did not separate shadows — purple Pokémon (Dusknoir,
//  Swalot), night/dusk skies and poison fog scored as high as a shadow Ho-Oh. Kept with `shadowscan` for later.
//
//  No OCR. Foundation + CoreVideo only.
//

import CoreVideo
import Foundation

nonisolated enum ShadowFlameReader {
    /// The flames' colour (hue in degrees, saturation and value 0…1): a deep violet, darker than the lavender sky
    /// and the shield's hexes.
    static let hue = 255.0...300.0
    static let saturation = 0.35...1.0
    static let value = 0.12...0.55
    /// The box searched, relative to the opponent's HP bar centre (screen fractions): the model and its flames stand
    /// below the bar, the sky (violet at dusk, blue-violet at night) mostly above it.
    static let boxX = -0.2...0.2
    static let boxY = 0.04...0.25
    /// The same rows at the screen's left edge (beside our Pokémon, away from theirs): a tint over the whole scene
    /// (a poison move's fog, a dusk sky) shows there too and is taken off.
    static let referenceX = 0.0...0.2

    /// The share of flame-coloured pixels below the opponent's bar (centre `barX`, `barY`, screen fractions), less
    /// the share in the reference strip at the same height.
    static func score(_ pixelBuffer: CVPixelBuffer, barX: Double, barY: Double) -> Double {
        let rows = (barY + boxY.lowerBound)...(barY + boxY.upperBound)
        let near = share(pixelBuffer, x: (barX + boxX.lowerBound)...(barX + boxX.upperBound), y: rows)
        return max(0, near - share(pixelBuffer, x: referenceX, y: rows))
    }

    private static func share(_ pixelBuffer: CVPixelBuffer, x: ClosedRange<Double>, y: ClosedRange<Double>) -> Double {
        var flame = 0, total = 0
        forEachPixel(pixelBuffer, x: x, y: y) { h, s, v in
            total += 1
            if hue.contains(h), saturation.contains(s), value.contains(v) { flame += 1 }
        }
        return total > 0 ? Double(flame) / Double(total) : 0
    }

    /// Calls `body` with hue (degrees), saturation and value for a grid of pixels (about 3 px on a 648-wide screen)
    /// in a region given as screen fractions (clamped to the screen).
    static func forEachPixel(_ pixelBuffer: CVPixelBuffer, x: ClosedRange<Double>, y: ClosedRange<Double>,
                             _ body: (Double, Double, Double) -> Void) {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return }
        let w = CVPixelBufferGetWidth(pixelBuffer), h = CVPixelBufferGetHeight(pixelBuffer)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        let step = max(1, Int((3.0 * Double(w) / 648).rounded()))
        let px0 = max(0, Int(x.lowerBound * Double(w))), px1 = min(w - 1, Int(x.upperBound * Double(w)))
        let py0 = max(0, Int(y.lowerBound * Double(h))), py1 = min(h - 1, Int(y.upperBound * Double(h)))
        guard px0 < px1, py0 < py1 else { return }
        for py in stride(from: py0, through: py1, by: step) {
            for px in stride(from: px0, through: px1, by: step) {
                let o = py * rowBytes + px * 4
                let b = Double(bytes[o]) / 255, g = Double(bytes[o + 1]) / 255, r = Double(bytes[o + 2]) / 255
                let hi = max(r, g, b), lo = min(r, g, b), d = hi - lo
                var hue = 0.0
                if d > 0 {
                    if hi == r { hue = 60 * ((g - b) / d).truncatingRemainder(dividingBy: 6) }
                    else if hi == g { hue = 60 * ((b - r) / d + 2) }
                    else { hue = 60 * ((r - g) / d + 4) }
                    if hue < 0 { hue += 360 }
                }
                body(hue, hi > 0 ? d / hi : 0, hi)
            }
        }
    }
}
