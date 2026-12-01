import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import PokeParty

nonisolated struct BubbleReaderTests {
    // Captured 2026-12-01; the screen edges are measured independently of ScreenCropper.
    // Fixtures follow the project's local-only capture convention.
    @Test(arguments: ["dark-bubbles", "ground-bubbles"])
    func readsLargeIconsFromCapture(_ name: String) throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/BattleCapture/\(name).jpg")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let screen = try #require(image.cropping(to: CGRect(x: 162, y: 154, width: 500, height: 1088)))
        let pixels = try #require(BattleFrameReader.pixelBuffer(from: screen))
        let bubbles = BubbleReader.read(pixels)
        let expected = name == "dark-bubbles" ? CGPoint(x: 0.484, y: 0.569) : CGPoint(x: 0.352, y: 0.777)
        #expect(bubbles.contains { hypot($0.x - expected.x, $0.y - expected.y) < 0.025 && $0.size > 0.09 })
        // The large white touch trail is not a glyph.
        #expect(!bubbles.contains { hypot($0.x - 0.596, $0.y - 0.699) < 0.025 && $0.size > 0.15 })
    }
}
