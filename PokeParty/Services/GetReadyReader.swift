//
//  GetReadyReader.swift
//  PokeParty
//
//  Spots "Get Ready!", the banner that opens our charge-up minigame, on a single
//  frame. The full screen OCR (`BattleTextReader`) runs in the background live
//  and read it 0.2–2 s late (2026-11-24: strokes started 0.6–2.4 s after the
//  banner, so the first bubbles were gone), so while a throw waits for its
//  minigame the frame queue reads just the banner's strip with Vision's fast
//  path.
//
//  Vision + CoreVideo only.
//

import CoreVideo
import Foundation
import Vision

/// Not thread-safe: keep each instance on one queue.
nonisolated final class GetReadyReader {
    /// The banner's strip, as fractions of the screen from the top (it reads at y 0.217–0.235 across 374 sightings).
    static let strip = 0.17...0.29

    private let request: VNRecognizeTextRequest = {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        // Vision's origin is the bottom-left.
        request.regionOfInterest = CGRect(x: 0.1, y: 1 - GetReadyReader.strip.upperBound,
                                          width: 0.8, height: GetReadyReader.strip.upperBound - GetReadyReader.strip.lowerBound)
        return request
    }()

    /// Whether the frame shows "Get Ready!".
    func read(_ pixelBuffer: CVPixelBuffer) -> Bool {
        autoreleasepool {
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)
            guard (try? handler.perform([request])) != nil else { return false }
            return (request.results ?? []).contains { observation in
                observation.topCandidates(3).contains { Self.isGetReady($0.string) }
            }
        }
    }

    /// "Get Ready!" as read, allowing a slipped letter ("GET READV", "Get Ready").
    static func isGetReady(_ text: String) -> Bool {
        let key = text.uppercased().filter(\.isLetter)
        guard key.count >= 7 else { return false }
        return key.hasPrefix("GETREADY") || FaintedMessage.editDistance(String(key.prefix(8)), "GETREADY") <= 1
    }
}
