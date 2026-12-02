#if os(macOS)
import CoreGraphics
import Foundation
import Testing
@testable import DeviceControl

struct DeviceControlTests {
    private actor Captures {
        var serials: [String] = []

        func image(for serial: String) throws -> CGImage {
            serials.append(serial)
            let size = serial == "pixel" ? CGSize(width: 100, height: 200) : CGSize(width: 300, height: 400)
            let context = try #require(CGContext(
                data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            return try #require(context.makeImage())
        }
    }

    @Test func `Each phone retains its serial and screen dimensions`() async throws {
        let captures = Captures()
        let pixel = ADBScreenshotDevice(serial: "pixel") { try await captures.image(for: $0) }
        let samsung = ADBScreenshotDevice(serial: "samsung") { try await captures.image(for: $0) }
        _ = try await pixel.captureImage()
        _ = try await samsung.captureImage()
        let pixelPoint = try await pixel.pixel(fromScreen: CGPoint(x: 1, y: 1))
        let samsungPoint = try await samsung.pixel(fromScreen: CGPoint(x: 1, y: 1))
        #expect(pixelPoint.x == 99 && pixelPoint.y == 199)
        #expect(samsungPoint.x == 299 && samsungPoint.y == 399)
        #expect(await captures.serials == ["pixel", "samsung"])
    }

    @Test func `Coordinates stay inside the selected screen`() {
        let size = CGSize(width: 1080, height: 2400)
        let outside = ADBScreenshotDevice.pixel(fromScreen: CGPoint(x: -1, y: 2), size: size)
        #expect(outside.x == 0 && outside.y == 2399)
        let invalid = ADBScreenshotDevice.pixel(fromScreen: CGPoint(x: CGFloat.nan, y: CGFloat.infinity), size: size)
        #expect(invalid.x == 0 && invalid.y == 0)
    }

    @Test func `Stopping one phone leaves the other capture usable`() async throws {
        let captures = Captures()
        let pixel = ADBScreenshotDevice(serial: "pixel") { try await captures.image(for: $0) }
        let samsung = ADBScreenshotDevice(serial: "samsung") { try await captures.image(for: $0) }
        let stream = await pixel.frames(framesPerSecond: 30)
        var iterator = stream.makeAsyncIterator()
        let first = try await iterator.next()
        #expect(first?.width == 100)
        await pixel.stopFrames()
        // A newest frame may already be buffered; the stream then terminates.
        _ = try await iterator.next()
        let end = try await iterator.next()
        #expect(end == nil)
        let other = try await samsung.captureImage()
        #expect(other.width == 300)
    }

    @Test func `Capture failure terminates the frame stream`() async throws {
        enum Disconnected: Error { case phone }
        let device = ADBScreenshotDevice(serial: "pixel") { _ in throw Disconnected.phone }
        let stream = await device.frames(framesPerSecond: 30)
        await #expect(throws: Disconnected.self) {
            for try await _ in stream {}
        }
        await device.stopFrames()
    }

    @Test(arguments: [12, 16]) func `Raw screenshots decode both Android headers`(headerSize: Int) throws {
        var bytes = Data()
        for value: UInt32 in [2, 1, 1] {
            var word = value.littleEndian
            withUnsafeBytes(of: &word) { bytes.append(contentsOf: $0) }
        }
        if headerSize == 16 {
            var colorSpace: UInt32 = 1
            withUnsafeBytes(of: &colorSpace) { bytes.append(contentsOf: $0) }
        }
        bytes.append(contentsOf: [255, 0, 0, 255, 0, 255, 0, 255])
        let image = try ADB.image(fromRawScreencap: bytes)
        #expect(image.width == 2 && image.height == 1)
        #expect(image.dataProvider?.data as Data? == Data([255, 0, 0, 255, 0, 255, 0, 255]))
    }
}
#endif
