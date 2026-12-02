import CoreGraphics
import CoreVideo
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

    @Test func groundGlyphsRejectSceneryAndTouchTrail() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Fixtures/BattleCapture/android-ground-bubbles.jpg")
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let pixels = try #require(BattleFrameReader.pixelBuffer(from: image))
        let bubbles = BubbleReader.read(pixels, moveType: "ground")
        // Mud Bomb at 73.386 s in 2026-12-02T140350-HUD. These are the two
        // visible orange discs. The previous reader also selected the cloud
        // at (0.169, 0.338) and the arena line at (0.773, 0.702).
        for expected in [CGPoint(x: 0.419, y: 0.743), CGPoint(x: 0.217, y: 0.796)] {
            #expect(bubbles.contains { hypot($0.x - expected.x, $0.y - expected.y) < 0.025 })
        }
        #expect(bubbles.allSatisfy { $0.y >= 0.5 })
        #expect(!bubbles.contains { hypot($0.x - 0.773, $0.y - 0.702) < 0.025 })
    }


    @Test func groundRequiresAColoredDiscBehindTheGlyph() throws {
        // A portable counterpart to the recorded-frame regression: three
        // white glyph-sized blobs, with only one inside a Ground-colored disc.
        let width = 240, height = 480
        var created: CVPixelBuffer?
        try #require(CVPixelBufferCreate(kCFAllocatorDefault, width, height,
                                        kCVPixelFormatType_32BGRA, nil, &created) == kCVReturnSuccess)
        let pixels = try #require(created)
        CVPixelBufferLockBaseAddress(pixels, [])
        let base = try #require(CVPixelBufferGetBaseAddress(pixels)).assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(pixels)
        for y in 0..<height {
            for x in 0..<width {
                let disc = (x - 120) * (x - 120) + (y - 340) * (y - 340) <= 25 * 25
                let glyph = [(120, 340), (55, 150), (200, 340)].contains { cx, cy in
                    abs(x - cx) <= 6 && abs(y - cy) <= 8
                }
                let offset = y * rowBytes + x * 4
                base[offset] = glyph ? 245 : (disc ? 95 : 235)
                base[offset + 1] = glyph ? 245 : (disc ? 150 : 160)
                base[offset + 2] = glyph ? 245 : (disc ? 215 : 70)
                base[offset + 3] = 255
            }
        }
        CVPixelBufferUnlockBaseAddress(pixels, [])
        #expect(BubbleReader.read(pixels).count == 3)
        let ground = BubbleReader.read(pixels, moveType: "ground")
        try #require(ground.count == 1)
        #expect(abs(ground[0].x - 0.5) < 0.01)
        #expect(abs(ground[0].y - 340.0 / 480) < 0.01)
    }

}
