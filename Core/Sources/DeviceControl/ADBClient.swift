//
//  ADBClient.swift
//  PokeParty
//
//  Reads and taps an Android phone through the ADB server (`adb start-server`,
//  listening on localhost:5037) — the same game, laid out the same, so the
//  readers and taps that work in fractions of the phone's screen carry over.
//  Talks the server's socket protocol directly instead of running the `adb`
//  binary: each request is a 4-hex-digit length and a command, answered with
//  OKAY or FAIL and a message.
//

#if os(macOS)

import CoreGraphics
import Foundation
import Network

public nonisolated enum ADBError: LocalizedError {
    /// Nothing answered on localhost:5037.
    case serverUnavailable
    case noDevice
    /// The server answered FAIL.
    case failed(String)
    case protocolError(String)
    case unsupportedScreenFormat(Int)

    public var errorDescription: String? {
        switch self {
        case .serverUnavailable:
            "The ADB server isn't running. Run `adb start-server` (or any adb command) in Terminal, then try again."
        case .noDevice:
            "No Android phone is connected. Check `adb devices` lists it as \"device\" (not \"unauthorized\": accept the USB debugging prompt on the phone)."
        case .failed(let message):
            "ADB: \(message)"
        case .protocolError(let detail):
            "ADB sent something unexpected (\(detail))."
        case .unsupportedScreenFormat(let format):
            "The phone's screenshots use pixel format \(format), which isn't supported."
        }
    }
}

/// One phone the ADB server sees.
public nonisolated struct ADBDevice: Hashable, Sendable {
    public var serial: String
    /// "device" when usable; "unauthorized", "offline" and so on otherwise.
    public var state: String
    /// The model ("Pixel 6"), when the server reports it.
    public var model: String?

    public var isReady: Bool { state == "device" }
}

public nonisolated enum ADB {
    static let port: NWEndpoint.Port = 5037

    /// The phones the server sees, ready or not.
    public static func devices() async throws -> [ADBDevice] {
        let connection = try await ADBConnection.open()
        defer { connection.close() }
        try await connection.request("host:devices-l")
        let length = try await connection.readLength()
        let text = String(decoding: try await connection.read(length), as: UTF8.self)
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            // "<serial> <state> usb:… product:… model:Pixel_6 device:… transport_id:1"
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2 else { return nil }
            let model = fields.dropFirst(2).first { $0.hasPrefix("model:") }
                .map { $0.dropFirst("model:".count).replacingOccurrences(of: "_", with: " ") }
            return ADBDevice(serial: String(fields[0]), state: String(fields[1]), model: model)
        }
    }

    /// Runs `command` on the phone and returns what it printed, once it exits.
    @discardableResult
    public static func exec(_ command: String, on serial: String) async throws -> Data {
        let connection = try await ADBConnection.open(serial: serial)
        defer { connection.close() }
        try await connection.request("exec:\(command)")
        return try await connection.readToEnd()
    }

    /// A screenshot at the phone's full resolution. Raw `screencap` rather than
    /// `screencap -p`: compressing the PNG on the phone doubles the time
    /// (measured on a Pixel 6: about 0.5 s raw, 1.15 s as PNG).
    public static func screenshot(of serial: String) async throws -> CGImage {
        try image(fromRawScreencap: try await exec("screencap", on: serial))
    }

    /// A tap at a point in the phone's pixels. Returns once the phone has injected it.
    public static func tap(x: Int, y: Int, on serial: String) async throws {
        try await exec("input tap \(x) \(y)", on: serial)
    }

    /// A drag between two points in the phone's pixels, over `milliseconds`.
    public static func swipe(from start: (x: Int, y: Int), to end: (x: Int, y: Int), milliseconds: Int, on serial: String) async throws {
        try await exec("input swipe \(start.x) \(start.y) \(end.x) \(end.y) \(max(milliseconds, 1))", on: serial)
    }

    /// Decodes raw `screencap` output: width, height and pixel format as
    /// little-endian UInt32s (plus a color space on Android 8 and up, so the
    /// header is 12 or 16 bytes), then the pixels row by row.
    public static func image(fromRawScreencap data: Data) throws -> CGImage {
        guard data.count >= 12 else { throw ADBError.protocolError("a \(data.count)-byte screenshot") }
        func word(_ index: Int) -> UInt32 {
            data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self).littleEndian }
        }
        let width = Int(word(0)), height = Int(word(1)), format = Int(word(2))
        let bitmapInfo: CGBitmapInfo
        switch format {
        case 1, 2: // RGBA_8888, RGBX_8888 — the screen is opaque, so alpha is ignored.
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue)
        case 5: // BGRA_8888
            bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        default:
            throw ADBError.unsupportedScreenFormat(format)
        }
        let bytesPerRow = width * 4
        let header = data.count - bytesPerRow * height
        guard width > 0, height > 0, header == 12 || header == 16 else {
            throw ADBError.protocolError("a \(width)×\(height) screenshot in \(data.count) bytes")
        }
        // Android 8+ names the color space after the format: 2 is Display P3.
        let colorSpace = header == 16 && word(3) == 2
            ? CGColorSpace(name: CGColorSpace.displayP3)
            : CGColorSpace(name: CGColorSpace.sRGB)
        guard let colorSpace,
              let provider = CGDataProvider(data: data.subdata(in: header..<data.count) as CFData),
              let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: bytesPerRow, space: colorSpace, bitmapInfo: bitmapInfo,
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { throw ADBError.protocolError("a screenshot that couldn't be decoded") }
        return image
    }
}

/// One socket to the ADB server. The server closes it after a host request
/// answers, or once a phone's command exits, so each request opens its own.
nonisolated final class ADBConnection: @unchecked Sendable {
    private let connection: NWConnection
    private static let queue = DispatchQueue(label: "PokeParty.ADB", qos: .userInitiated)

    private init(_ connection: NWConnection) {
        self.connection = connection
    }

    /// A connection to the server, switched to `serial`'s phone when given.
    static func open(serial: String? = nil) async throws -> ADBConnection {
        let connection = ADBConnection(NWConnection(host: "127.0.0.1", port: ADB.port, using: .tcp))
        try await connection.start()
        if let serial {
            do {
                try await connection.request("host:transport:\(serial)")
            } catch {
                connection.close()
                throw error
            }
        }
        return connection
    }

    private func start() async throws {
        // Resumed by the first state that settles it; later updates are ignored.
        let resumed = Resumed()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if resumed.claim() { continuation.resume() }
                // A refused connection waits for the network to change rather
                // than failing: nothing is listening, so give up at once.
                case .waiting, .failed:
                    if resumed.claim() { continuation.resume(throwing: ADBError.serverUnavailable) }
                case .cancelled:
                    if resumed.claim() { continuation.resume(throwing: CancellationError()) }
                default:
                    break
                }
            }
            connection.start(queue: Self.queue)
        }
    }

    func close() {
        connection.cancel()
    }

    /// Sends `command` and waits for OKAY, throwing FAIL's message.
    func request(_ command: String) async throws {
        let payload = Data(command.utf8)
        try await send(Data(String(format: "%04x", payload.count).utf8) + payload)
        let status = String(decoding: try await read(4), as: UTF8.self)
        switch status {
        case "OKAY":
            return
        case "FAIL":
            let message = String(decoding: try await read(try await readLength()), as: UTF8.self)
            throw message.contains("not found") || message.contains("no devices")
                ? ADBError.noDevice : ADBError.failed(message)
        default:
            throw ADBError.protocolError("status \"\(status)\"")
        }
    }

    /// A 4-hex-digit length, as the server prefixes its messages with.
    func readLength() async throws -> Int {
        let text = String(decoding: try await read(4), as: UTF8.self)
        guard let length = Int(text, radix: 16) else { throw ADBError.protocolError("length \"\(text)\"") }
        return length
    }

    func send(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
    }

    /// Exactly `count` bytes.
    func read(_ count: Int) async throws -> Data {
        guard count > 0 else { return Data() }
        let data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: data ?? Data()) }
                }
            }
        } onCancel: {
            self.close()
        }
        guard data.count == count else { throw ADBError.protocolError("\(data.count) of \(count) bytes") }
        return data
    }

    /// Startup handshakes need a deadline; steady-state video reads do not,
    /// since scrcpy may emit nothing while a phone's screen is unchanged.
    func read(_ count: Int, timeout: Duration) async throws -> Data {
        let deadline = Task {
            do {
                try await Task.sleep(for: timeout)
                self.close()
            } catch {}
        }
        defer { deadline.cancel() }
        return try await read(count)
    }

    /// Everything until the server closes the connection.
    func readToEnd() async throws -> Data {
        var result = Data()
        while true {
            let (chunk, done) = try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<(Data?, Bool), Error>) in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { data, _, isComplete, error in
                    if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: (data, isComplete)) }
                }
            }
            if let chunk { result.append(chunk) }
            if done { return result }
        }
    }
}

/// A once-only flag, for continuations that several callbacks race to resume.
private nonisolated final class Resumed: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func claim() -> Bool {
        lock.withLock {
            defer { done = true }
            return !done
        }
    }
}

#endif
