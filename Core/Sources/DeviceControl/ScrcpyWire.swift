#if os(macOS)
import CoreGraphics
import Foundation

/// Wire format pinned to scrcpy 5.0.1. See its app/tests/test_control_msg_serialize.c
/// and server/src/main/java/com/genymobile/scrcpy/device/Streamer.java.
enum ScrcpyWire {
    static let version = "5.0.1"
    static let maximumPacketSize = 8 * 1024 * 1024

    enum Header: Equatable {
        case session(width: Int, height: Int)
        case frame(size: Int, timestamp: UInt64, configuration: Bool)
    }

    static func header(_ bytes: Data) throws -> Header {
        guard bytes.count == 12 else { throw ADBError.protocolError("scrcpy frame header") }
        let flags = bytes.integer(at: 0, as: UInt64.self)
        if flags & (1 << 63) != 0 {
            let width = Int(bytes.integer(at: 4, as: UInt32.self))
            let height = Int(bytes.integer(at: 8, as: UInt32.self))
            guard width > 0, height > 0, width <= 65535, height <= 65535 else {
                throw ADBError.protocolError("scrcpy screen dimensions")
            }
            return .session(width: width, height: height)
        }
        let size = Int(bytes.integer(at: 8, as: UInt32.self))
        guard size > 0, size <= maximumPacketSize else { throw ADBError.protocolError("scrcpy packet size") }
        return .frame(size: size, timestamp: flags & ((1 << 61) - 1), configuration: flags & (1 << 62) != 0)
    }

    /// Android's touchscreen pointer, rather than a mouse pointer. A continuous
    /// stroke uses the same ID for DOWN, MOVE and UP. Screen size is the encoded
    /// surface size; scrcpy scales to the physical display on the phone.
    static func touch(action: UInt8, point: CGPoint, size: CGSize) throws -> Data {
        guard point.x.isFinite, point.y.isFinite, size.width > 0, size.height > 0,
              size.width <= 65535, size.height <= 65535 else {
            throw ADBError.protocolError("scrcpy touch coordinates")
        }
        let pixel = ADBScreenshotDevice.pixel(fromScreen: point, size: size)
        var bytes = Data([2, action])
        bytes.appendInteger(UInt64.max - 1) // POINTER_ID_GENERIC_FINGER (-2)
        bytes.appendInteger(UInt32(pixel.x))
        bytes.appendInteger(UInt32(pixel.y))
        bytes.appendInteger(UInt16(size.width))
        bytes.appendInteger(UInt16(size.height))
        bytes.appendInteger(action == 1 ? UInt16(0) : UInt16.max)
        bytes.appendInteger(UInt32(0)) // action button (touchscreen has no mouse buttons)
        bytes.appendInteger(UInt32(0))
        return bytes
    }

    /// MediaCodec supplies Annex B NAL units. VideoToolbox expects each unit to
    /// be prefixed with its four-byte size instead of a three/four-byte start code.
    static func nalUnits(_ packet: Data) -> [Data] {
        let bytes = [UInt8](packet)
        var starts: [(offset: Int, payload: Int)] = []
        var index = 0
        while index + 2 < bytes.count {
            if bytes[index] == 0, bytes[index + 1] == 0 {
                if bytes[index + 2] == 1 {
                    starts.append((index, index + 3)); index += 3; continue
                }
                if index + 3 < bytes.count, bytes[index + 2] == 0, bytes[index + 3] == 1 {
                    starts.append((index, index + 4)); index += 4; continue
                }
            }
            index += 1
        }
        return starts.enumerated().compactMap { index, start in
            let end = index + 1 < starts.count ? starts[index + 1].offset : bytes.count
            return end > start.payload ? Data(bytes[start.payload..<end]) : nil
        }
    }
}

extension Data {
    func integer<T: FixedWidthInteger>(at offset: Int, as: T.Type) -> T {
        withUnsafeBytes { T(bigEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }

    mutating func appendInteger<T: FixedWidthInteger>(_ value: T) {
        var word = value.bigEndian
        Swift.withUnsafeBytes(of: &word) { append(contentsOf: $0) }
    }

    mutating func appendSyncWord(_ value: UInt32) {
        var word = value.littleEndian
        Swift.withUnsafeBytes(of: &word) { append(contentsOf: $0) }
    }
}
#endif
