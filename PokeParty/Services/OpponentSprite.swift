//
//  OpponentSprite.swift
//  PokeParty
//
//  The opponent's Pokémon as a picture, for telling apart forms that share a
//  name, CP range and types (Kyurem White/Black, Origin Palkia, Therians…):
//  a crop under the opponent's floating HP bar (which follows the camera), and
//  its Vision feature print, compared against labelled prints in a
//  `FormPrintGallery`.
//
//  Only frames where the opponent's bar is the only one up are used: with our
//  bar on screen our Pokémon is usually standing in front of theirs. The
//  forced-switch prompt and their charged-move cut-in are the clean views.
//

import BattleObservation
import CoreGraphics
import CoreVideo
import Foundation
import Vision

nonisolated enum OpponentSprite {
    /// Where the opponent's bar sits in the views worth sampling (fractions of the screen). Bars lower down
    /// or further left are ours during a camera swing (seen at y 0.63–0.65, and x 0.40 over our Melmetal).
    static let barX = 0.45...0.75
    static let barY = 0.20...0.45
    /// Any bar starting here is ours, and our Pokémon is likely in front of theirs.
    static let myBarX = 0.0...0.2
    /// The box under the bar's left end: this far left and right of it, and this far down (screen widths
    /// across, screen heights down). Tighter than the whole sprite on purpose: on the recordings a wider box
    /// (0.12/0.45/0.30, with more of the trainer and arena) made 11× the wrong calls (`formprints --eval`).
    static let left = 0.06, right = 0.30, below = 0.22

    /// The opponent's bar when it's the only one up, else nil.
    static func cleanBar(_ bars: [HPBar]) -> HPBar? {
        guard !bars.contains(where: { myBarX.contains($0.x) }) else { return nil }
        let theirs = bars.filter { barX.contains($0.x) && barY.contains($0.y) }
        return theirs.count == 1 ? theirs[0] : nil
    }

    /// The sprite's box under `bar`, as fractions of the screen (top-left origin), clipped to the screen.
    static func box(under bar: HPBar) -> CGRect {
        let x0 = max(0, bar.x - left), x1 = min(1, bar.x + right)
        let y0 = min(1, bar.y + 0.005), y1 = min(1, bar.y + below)
        return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0)
    }

    /// The feature print of `box` (top-left-origin fractions) in a frame cropped to the phone's screen.
    /// Synchronous (a few ms on the Neural Engine), like the other readers, so replays are deterministic.
    static func featurePrint(_ pixelBuffer: CVPixelBuffer, box: CGRect) -> [Float]? {
        guard box.width > 0.05, box.height > 0.05 else { return nil }
        let request = VNGenerateImageFeaturePrintRequest()
        request.imageCropAndScaleOption = .scaleFit
        // Vision's region is bottom-left origin.
        request.regionOfInterest = CGRect(x: box.minX, y: 1 - box.maxY, width: box.width, height: box.height)
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, options: [:])
        guard (try? handler.perform([request])) != nil,
              let print = request.results?.first, print.elementType == .float else { return nil }
        return print.data.withUnsafeBytes { Array($0.bindMemory(to: Float.self).prefix(print.elementCount)) }
    }
}
