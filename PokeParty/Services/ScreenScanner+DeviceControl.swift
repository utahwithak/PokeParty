#if os(macOS)
import CoreGraphics
import DeviceControl
import Foundation

// The scanner remains the app's capture facade. OCR and battle readers only need
// frames; the underlying Android transport is owned by DeviceControl.
extension ScreenScanner: DeviceCapture {
    func captureImage() async throws -> CGImage {
        try await captureMirroringImage()
    }

    func frames(framesPerSecond: Int32) async throws -> AsyncThrowingStream<CGImage, Error> {
        try await startFrameStream(framesPerSecond: framesPerSecond)
    }

    func stopFrames() async {
        await stopFrameStream()
    }
}

#if BETA_SCAN
// Window input stays inside the app's existing non-App Store compilation gate.
// Android input uses the same scrcpy session as capture, including held touch
// events. The battle driver only sees the platform-independent input interface.
extension ScreenScanner: DeviceInput {
    func beginSession() async throws {
        if source == .android {
            try await androidDevice().beginSession()
        } else {
            try await beginInputSession()
        }
    }

    func focusInputTarget() async throws {
        try await focusMirroringWindow()
    }

    func endSession() async {
        if source == .android {
            try? await androidDevice().endSession()
        } else {
            endInputSession()
        }
    }

    func tap(x: Double, y: Double) async throws {
        if source == .android {
            try await androidDevice().tap(x: x, y: y)
        } else {
            _ = try await tapInSession(x: x, y: y)
        }
    }

    func steer(
        maxDuration: Duration,
        maxStep: Double,
        base: @escaping @Sendable (Double) -> CGPoint,
        target: @escaping @Sendable (CGPoint) -> CGPoint?,
        shouldStop: @escaping @Sendable () -> Bool
    ) async throws {
        if source == .android {
            try await androidDevice().steer(maxDuration: maxDuration, maxStep: maxStep,
                                           base: base, target: target, shouldStop: shouldStop)
        } else {
            try await steerInSession(maxDuration: maxDuration, maxStep: maxStep,
                                     base: base, target: target, shouldStop: shouldStop)
        }
    }
}
#endif
#endif
