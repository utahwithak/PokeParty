#if os(macOS)
import CoreGraphics
import Foundation

/// The existing ADB screenshot transport, isolated from Pokémon recognition.
/// Use one instance per serial so two connected phones have independent sizes
/// and frame tasks. This is a polling fallback, not a low-latency video transport;
/// a scrcpy implementation can implement DeviceCapture without changing readers.
public actor ADBScreenshotDevice: DeviceCapture {
    public nonisolated let serial: String
    private let screenshot: @Sendable (String) async throws -> CGImage
    private var screenSize: CGSize?
    private var poll: Task<Void, Never>?
    private var continuation: AsyncThrowingStream<CGImage, Error>.Continuation?

    public init(serial: String) {
        self.serial = serial
        self.screenshot = { try await ADB.screenshot(of: $0) }
    }

    init(serial: String, screenshot: @escaping @Sendable (String) async throws -> CGImage) {
        self.serial = serial
        self.screenshot = screenshot
    }

    public func captureImage() async throws -> CGImage {
        let image = try await screenshot(serial)
        screenSize = CGSize(width: image.width, height: image.height)
        return image
    }

    public func frames(framesPerSecond: Int32 = 3) -> AsyncThrowingStream<CGImage, Error> {
        stopFrames()
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: CGImage.self, throwing: Error.self, bufferingPolicy: .bufferingNewest(1))
        self.continuation = continuation
        let interval = Duration.seconds(1) / Int(max(framesPerSecond, 1))
        let poll = Task {
            do {
                while !Task.isCancelled {
                    let start = ContinuousClock.now
                    let image = try await captureImage()
                    try Task.checkCancellation()
                    continuation.yield(image)
                    try await Task.sleep(until: start + interval)
                }
                continuation.finish()
            } catch is CancellationError {
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in poll.cancel() }
        self.poll = poll
        return stream
    }

    public func stopFrames() {
        poll?.cancel()
        poll = nil
        continuation?.finish()
        continuation = nil
    }

    /// Resolves coordinates from this phone's image, never another device's size.
    public func pixel(fromScreen point: CGPoint) async throws -> (x: Int, y: Int) {
        if screenSize == nil { _ = try await captureImage() }
        guard let screenSize else { throw ADBError.protocolError("missing screen dimensions") }
        return Self.pixel(fromScreen: point, size: screenSize)
    }

    // Kept pure so coordinate mapping can be tested without touching a real phone.
    static func pixel(fromScreen point: CGPoint, size: CGSize) -> (x: Int, y: Int) {
        func place(_ fraction: CGFloat, _ length: CGFloat) -> Int {
            guard fraction.isFinite, length.isFinite, length > 0 else { return 0 }
            return Int((min(max(fraction, 0), 1) * (length - 1)).rounded())
        }
        return (place(point.x, size.width), place(point.y, size.height))
    }

    public func tap(at point: CGPoint) async throws {
        let pixel = try await pixel(fromScreen: point)
        try await ADB.tap(x: pixel.x, y: pixel.y, on: serial)
    }

    public func swipe(from start: CGPoint, to end: CGPoint, duration: Duration) async throws {
        let parts = duration.components
        let milliseconds = Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
        try await ADB.swipe(from: try await pixel(fromScreen: start), to: try await pixel(fromScreen: end),
                            milliseconds: milliseconds, on: serial)
    }
}
#endif
