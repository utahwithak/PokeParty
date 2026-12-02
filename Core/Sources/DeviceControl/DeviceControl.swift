import CoreGraphics
import Foundation

/// Capture transports deliver their native surface: a phone display or a mirroring window.
/// Consumers must use the corresponding surface coordinates for input. Implementations
/// must bound buffering so that a slow reader cannot build up a queue of stale frames.
public protocol DeviceCapture: Sendable {
    func captureImage() async throws -> CGImage
    func frames(framesPerSecond: Int32) async throws -> AsyncThrowingStream<CGImage, Error>
    func stopFrames() async
}

/// The input operations required by the battler, independent of ADB, windows and OCR.
/// Coordinates are fractions of the capture surface, with (0, 0) at the top left.
/// Each instance owns one selected device; it must never switch to another device
/// when that device disconnects. A session must release held input when it ends.
public protocol DeviceInput: Sendable {
    func beginSession() async throws
    func focusInputTarget() async throws
    func endSession() async
    func tap(x: Double, y: Double) async throws
    func steer(
        maxDuration: Duration,
        maxStep: Double,
        base: @escaping @Sendable (Double) -> CGPoint,
        target: @escaping @Sendable (CGPoint) -> CGPoint?,
        shouldStop: @escaping @Sendable () -> Bool
    ) async throws
}

extension DeviceInput {
    public func steer(
        maxDuration: Duration,
        base: @escaping @Sendable (Double) -> CGPoint,
        target: @escaping @Sendable (CGPoint) -> CGPoint?,
        shouldStop: @escaping @Sendable () -> Bool
    ) async throws {
        try await steer(maxDuration: maxDuration, maxStep: 0.025, base: base,
                        target: target, shouldStop: shouldStop)
    }
}
