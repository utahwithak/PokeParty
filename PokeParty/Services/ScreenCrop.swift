//
//  ScreenCrop.swift
//  PokeParty
//
//  Finds the phone's screen inside a capture of the window that shows it, so the
//  readers — which take positions as fractions of the phone's screen — see only
//  the screen. Two window styles:
//   - iPhone Mirroring wraps the screen in a uniform light bezel (and a title
//     strip on top), all scaling with the window.
//   - Device Hub draws the phone's black frame on a flat canvas, usually beside
//     a device list and under a toolbar.
//
//  Nothing here is a fixed size: everything is measured from the pixels, per
//  window size, so resizing the window just starts a new measurement. A
//  measurement is a vote per frame; most frames measure right, and the most
//  common value wins, so a white or dark scene that fools one frame doesn't.
//  Device Hub's canvas may be light or dark; its sidebar can move the phone
//  away from the window's centre.
//

import CoreGraphics
import Foundation

/// Not thread-safe: keep each instance on one queue.
nonisolated final class ScreenCropper {
    enum Style: Sendable {
        /// iPhone Mirroring: a uniform bezel inside the window's edge.
        case uniformBezel
        /// Device Hub: the phone's black frame, somewhere inside the window.
        case deviceFrame
    }

    /// Bezel widths in pixels.
    struct Insets: Equatable, Sendable {
        var left: Int, right: Int, top: Int, bottom: Int
    }

    private struct Size: Hashable { var width: Int, height: Int }

    /// How often each value has been measured. A frame whose edge is white (or
    /// dark, for the phone's frame) measures wrong, but most frames don't, so
    /// the most common value is the real one.
    private struct Votes {
        var counts: [Int: Int] = [:]
        mutating func add(_ value: Int?) { if let value { counts[value, default: 0] += 1 } }
        /// Most common value; the smaller one on a tie.
        var winner: Int? { counts.max { ($0.value, -$0.key) < ($1.value, -$1.key) }?.key }
    }
    /// `.uniformBezel`: the four insets. `.deviceFrame`: the frame's outer edge on
    /// each side (pixel positions), plus the frame's thickness.
    private struct Tally {
        var left = Votes(), right = Votes(), top = Votes(), bottom = Votes(), thickness = Votes()
    }

    private let style: Style
    private var votes: [Size: Tally] = [:]
    /// Frames seen per window size, for `settledEvery`, and how many measurements in a row have matched the
    /// winning rectangle.
    private var seen: [Size: Int] = [:]
    private var agreeing: [Size: Int] = [:]

    /// Once this many measurements in a row match the winner, only one frame in `settledEvery` is measured (and
    /// one that doesn't match goes back to every frame): measuring draws the whole window into a bitmap, which
    /// was half the frame thread's time in the replay profile (2026-11-24, 3.5 of 6.7 s), and the live stream
    /// runs at 30 fps. A plain vote-count threshold settled on menus' wrong measurements and was slow to let go.
    static let settledRun = 10
    static let settledEvery = 15

    init(style: Style = .uniformBezel) {
        self.style = style
    }

    /// `image` cropped to the phone's screen, or `image` itself when none was found.
    func crop(_ image: CGImage) -> CGImage {
        guard let rect = screenRect(in: image), let cropped = image.cropping(to: rect) else { return image }
        return cropped
    }

    /// The screen's rectangle in `image`'s pixels.
    func screenRect(in image: CGImage) -> CGRect? {
        let size = Size(width: image.width, height: image.height)
        seen[size, default: 0] += 1
        let before = insets(for: size)
        if let i = before, agreeing[size, default: 0] >= Self.settledRun, seen[size, default: 0] % Self.settledEvery != 0 {
            return CGRect(x: i.left, y: i.top, width: size.width - i.left - i.right, height: size.height - i.top - i.bottom)
        }
        var measured = false
        switch style {
        case .uniformBezel:
            if let found = Self.measureUniform(image) {
                votes[size, default: Tally()].left.add(found.left)
                votes[size, default: Tally()].right.add(found.right)
                votes[size, default: Tally()].top.add(found.top)
                votes[size, default: Tally()].bottom.add(found.bottom)
                measured = insets(for: size) == Insets(left: found.left, right: found.right, top: found.top, bottom: found.bottom)
            }
        case .deviceFrame:
            if let found = Self.measureFramed(image) {
                votes[size, default: Tally()].left.add(found.left)
                votes[size, default: Tally()].right.add(found.right)
                votes[size, default: Tally()].top.add(found.top)
                votes[size, default: Tally()].bottom.add(found.bottom)
                votes[size, default: Tally()].thickness.add(found.thickness)
                let t = votes[size]
                measured = t.map { t in
                    t.left.winner == found.left && t.right.winner == found.right && t.top.winner == found.top
                        && t.bottom.winner == found.bottom && t.thickness.winner == found.thickness
                } ?? false
            }
        }
        agreeing[size] = measured ? agreeing[size, default: 0] + 1 : 0
        guard let i = insets(for: size) else { return nil }
        return CGRect(x: i.left, y: i.top, width: size.width - i.left - i.right, height: size.height - i.top - i.bottom)
    }

    private func insets(for size: Size) -> Insets? {
        guard let t = votes[size], let l = t.left.winner, let r = t.right.winner,
              let top = t.top.winner, let b = t.bottom.winner else { return nil }
        switch style {
        case .uniformBezel:
            return Insets(left: l, right: r, top: top, bottom: b)
        case .deviceFrame:
            // The frame's outer edge, plus its thickness, is where the screen starts.
            guard let thickness = t.thickness.winner else { return nil }
            return Insets(left: l + 1 + thickness, right: size.width - r + thickness,
                          top: top + 1 + thickness, bottom: size.height - b + thickness)
        }
    }

    /// One line per window size seen, for the replay summary.
    var summary: String {
        votes.keys.sorted { $0.width < $1.width }.compactMap { size in
            insets(for: size).map {
                "\(size.width)×\(size.height): left \($0.left) right \($0.right) top \($0.top) bottom \($0.bottom)"
            }
        }.joined(separator: "\n")
    }

    // MARK: - Measuring

    /// `image` as RGBA bytes, row by row.
    private static func pixels(_ image: CGImage) -> [UInt8]? {
        let w = image.width, h = image.height
        var data = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        return drawn ? data : nil
    }

    private static func median(_ values: [Int], atLeast count: Int) -> Int? {
        values.count >= count ? values.sorted()[values.count / 2] : nil
    }

    // MARK: iPhone Mirroring

    /// The bezel is never more than this fraction of the frame; anything bigger is content.
    private static let maxFraction = 0.12
    /// How far (max channel) a pixel must differ from the bezel to count as screen.
    private static let threshold = 20
    /// Where across the frame to take scan lines, avoiding the rounded corners and the title-strip icons.
    private static let lines = [0.35, 0.42, 0.5, 0.58, 0.65]

    /// This frame's bezel widths, or nil when the scan lines don't agree on one.
    static func measureUniform(_ image: CGImage) -> Insets? {
        let w = image.width, h = image.height
        guard w > 60, h > 60, let data = pixels(image) else { return nil }

        func differs(_ a: (Int, Int), _ b: (Int, Int)) -> Bool {
            let oa = (a.1 * w + a.0) * 4, ob = (b.1 * w + b.0) * 4
            return (0..<3).contains { abs(Int(data[oa + $0]) - Int(data[ob + $0])) > threshold }
        }
        /// Pixels from the edge to the first one unlike the bezel, along one scan line.
        /// `at` maps a distance from the edge to a pixel; the pixel one in is the bezel's
        /// colour (the very edge can be antialiased or transparent).
        func firstScreen(limit: Int, at: (Int) -> (Int, Int)) -> Int? {
            let reference = at(1)
            return (2..<limit).first { differs(at($0), reference) }
        }

        let maxX = Int(Double(w) * maxFraction), maxY = Int(Double(h) * maxFraction)
        let ys = lines.map { Int(Double(h) * $0) }, xs = lines.map { Int(Double(w) * $0) }
        guard let left = median(ys.compactMap { y in firstScreen(limit: maxX) { ($0, y) } }, atLeast: 3),
              let right = median(ys.compactMap { y in firstScreen(limit: maxX) { (w - 1 - $0, y) } }, atLeast: 3),
              let top = median(xs.compactMap { x in firstScreen(limit: maxY) { (x, $0) } }, atLeast: 3),
              let bottom = median(xs.compactMap { x in firstScreen(limit: maxY) { (x, h - 1 - $0) } }, atLeast: 3)
        else { return nil }
        return Insets(left: left, right: right, top: top, bottom: bottom)
    }

    // MARK: Device Hub

    /// Against a light canvas, luminance below this is the phone's frame (or dark content).
    private static let darkLimit = 70
    /// The canvas around the phone is flat to within this much.
    private static let canvasFlatness = 8
    /// The most pixels between the frame and the pure canvas: the frame's antialiased
    /// edge and the soft shadow the phone casts, which ramps up to white.
    private static let transition = 40

    struct Framed {
        /// The frame's outer edge on each side, as pixel positions in the image.
        var left: Int?, right: Int?, top: Int?, bottom: Int?
        /// The frame's thickness, from lines where it stood out cleanly.
        var thickness: Int?
    }

    /// This frame's phone-frame edges. From candidate points across the window,
    /// it walks outward along several lines to the first dark band that is
    /// followed by flat canvas. That outer edge shows up the same in every frame; the
    /// screen's own edge inside the frame doesn't (a dark scene merges into the frame),
    /// so the frame's thickness is only taken from lines where the band is clean.
    static func measureFramed(_ image: CGImage) -> Framed? {
        let w = image.width, h = image.height
        guard w > 200, h > 200, let data = pixels(image) else { return nil }
        let cy = h / 2, unit = min(w, h)
        // The frame band is up to ~4.4% of the window's width in Device Hub's compact layout (36 px of 820).
        let minBand = max(6, Int(0.006 * Double(unit))), maxBand = Int(0.06 * Double(unit))
        let minCanvas = max(12, Int(0.012 * Double(unit)))

        func luminance(_ p: (Int, Int)) -> Int {
            let o = (p.1 * w + p.0) * 4
            return (Int(data[o]) * 3 + Int(data[o + 1]) * 6 + Int(data[o + 2])) / 10
        }
        // The canvas around the phone, measured at the window's right edge (the device list, if shown, is on
        // the left): Device Hub can be in light or dark appearance. At the very edge, a few pixels in — in the
        // compact layout the phone's frame reaches ~96% of the width, so 95% would sample the phone.
        let canvasSamples = [0.35, 0.45, 0.55, 0.65].map { luminance((w - 4, Int($0 * Double(h)))) }.sorted()
        let canvas = canvasSamples[canvasSamples.count / 2]
        let darkMode = canvas < 128
        // The phone's frame is black. Against a white canvas anything under `darkLimit` will do; against a dark
        // grey one it has to be nearly black.
        let dark = darkMode ? 16 : darkLimit
        func isCanvas(_ l: Int) -> Bool { abs(l - canvas) <= 8 }
        func flatCanvas(from start: Int, at: (Int) -> (Int, Int)) -> Bool {
            var low = 255, high = 0
            for d in start..<(start + minCanvas) {
                let l = luminance(at(d))
                if !isCanvas(l) { return false }
                low = min(low, l); high = max(high, l)
            }
            return high - low <= canvasFlatness
        }
        /// Distance from the centre to the first light pixel past the frame, and the
        /// frame band's width, along one line.
        func edge(span: Int, at: (Int) -> (Int, Int)) -> (distance: Int, band: Int)? {
            var darkStart: Int?
            for d in 0..<span {
                if luminance(at(d)) < dark {
                    if darkStart == nil { darkStart = d }
                } else if let start = darkStart {
                    darkStart = nil
                    // Past the frame's edge — its antialiasing, shadow or lighter rim — the canvas proper starts a few
                    // pixels on: wherever the next stretch of pixels is all flat canvas.
                    guard d - start >= minBand else { continue }
                    var from = d
                    while from <= d + transition, from + minCanvas <= span, !flatCanvas(from: from, at: at) { from += 1 }
                    if from <= d + transition, from + minCanvas <= span {
                        return (d, d - start)
                    }
                }
            }
            return nil
        }

        // Rows below the phone's side buttons. A visible device sidebar puts the
        // window centre outside the phone, so try other origins until four frame
        // edges enclose a portrait screen. Do not vote partial measurements from
        // the sidebar into the cropper's persistent geometry.
        let ys = [0.52, 0.56, 0.6, 0.64, 0.68, 0.72].map { Int(Double(h) * $0) }
        for fraction in [0.5, 0.6, 0.7, 0.8, 0.4, 0.3, 0.2] {
            let cx = Int(Double(w) * fraction)
            let xs = [-0.06, -0.04, -0.02, 0, 0.02].map { cx + Int(Double(w) * $0) }
            let lefts = ys.compactMap { y in edge(span: cx) { (cx - $0, y) } }
            let rights = ys.compactMap { y in edge(span: w - 1 - cx) { (cx + $0, y) } }
            let tops = xs.compactMap { x in edge(span: cy) { (x, cy - $0) } }
            let bottoms = xs.compactMap { x in edge(span: h - 1 - cy) { (x, cy + $0) } }
            let bands = (lefts + rights + tops + bottoms).map(\.band).filter { $0 <= maxBand }
            guard let left = median(lefts.map { cx - $0.distance }, atLeast: 2),
                  let right = median(rights.map { cx + $0.distance }, atLeast: 2),
                  let top = median(tops.map { cy - $0.distance }, atLeast: 2),
                  let bottom = median(bottoms.map { cy + $0.distance }, atLeast: 2),
                  let thickness = median(bands, atLeast: 3),
                  left < cx, cx < right, top < cy, cy < bottom else { continue }
            let width = right - left - 2 * thickness
            let height = bottom - top - 2 * thickness
            guard width > 0, height > 0,
                  (0.35...0.75).contains(Double(width) / Double(height)) else { continue }
            return Framed(left: left, right: right, top: top, bottom: bottom, thickness: thickness)
        }
        return nil
    }
}
