#if os(macOS)
import CoreGraphics
import Foundation
import Testing
@testable import DeviceControl

struct ScrcpyTests {
    @Test func `Touch packets use one finger and the encoded screen dimensions`() throws {
        let packet = try ScrcpyWire.touch(action: 0, point: CGPoint(x: 0.5, y: 1), size: CGSize(width: 720, height: 1600))
        #expect(packet == Data([
            2, 0, 255, 255, 255, 255, 255, 255, 255, 254,
            0, 0, 1, 104, 0, 0, 6, 63, 2, 208, 6, 64,
            255, 255, 0, 0, 0, 0, 0, 0, 0, 0
        ]))
        let up = try ScrcpyWire.touch(action: 1, point: .zero, size: CGSize(width: 720, height: 1600))
        #expect(up[1] == 1)
        #expect(up[22] == 0 && up[23] == 0)
    }

    @Test func `Session headers and configuration flags are not treated as video payload`() throws {
        var session = Data()
        session.appendInteger(UInt32(0x80000000))
        session.appendInteger(UInt32(720))
        session.appendInteger(UInt32(1600))
        #expect(try ScrcpyWire.header(session) == .session(width: 720, height: 1600))
        var frame = Data()
        frame.appendInteger(UInt64(1 << 62) | 123456)
        frame.appendInteger(UInt32(100))
        #expect(try ScrcpyWire.header(frame) == .frame(size: 100, timestamp: 123456, configuration: true))
    }

    @Test(arguments: [0, ScrcpyWire.maximumPacketSize + 1])
    func `Invalid packet sizes fail before allocating payload memory`(size: Int) {
        var frame = Data(repeating: 0, count: 8)
        frame.appendInteger(UInt32(size))
        #expect(throws: ADBError.self) { try ScrcpyWire.header(frame) }
    }

    @Test func `Malformed headers and coordinates are rejected`() {
        #expect(throws: ADBError.self) { try ScrcpyWire.header(Data(repeating: 0, count: 11)) }
        #expect(throws: ADBError.self) {
            try ScrcpyWire.touch(action: 0, point: CGPoint(x: CGFloat.nan, y: 0), size: CGSize(width: 720, height: 1600))
        }
    }

    @Test func `Annex B accepts both start code lengths`() {
        let packet = Data([0, 0, 0, 1, 0x67, 10, 0, 0, 1, 0x68, 20, 0, 0, 0, 1, 0x65, 30])
        #expect(ScrcpyWire.nalUnits(packet) == [Data([0x67, 10]), Data([0x68, 20]), Data([0x65, 30])])
    }

    @Test func `Synthetic H264 decodes to an immutable image`() async throws {
        let url = try #require(Bundle.module.url(forResource: "synthetic", withExtension: "h264", subdirectory: "Fixtures"))
        let packet = try Data(contentsOf: url)
        let (images, continuation) = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let decoder = ScrcpyDecoder { continuation.yield($0) }
        try decoder.configure(packet)
        var frame = Data()
        for unit in ScrcpyWire.nalUnits(packet) where unit.first.map({ $0 & 0x1f == 5 }) == true {
            frame.append(contentsOf: [0, 0, 0, 1])
            frame.append(unit)
        }
        try decoder.decode(frame, timestamp: 0)
        continuation.finish()
        var iterator = images.makeAsyncIterator()
        let image = try #require(await iterator.next())
        #expect(image.width == 64 && image.height == 64)
    }
}
#endif
