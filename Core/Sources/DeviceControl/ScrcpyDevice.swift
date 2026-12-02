#if os(macOS)
import CoreGraphics
import Foundation

/// A native scrcpy 5.0.1 video/control session for exactly one Android serial.
/// H.264 is decoded by VideoToolbox; each frame channel retains only its newest
/// image. No scrcpy desktop process, TCP forward, or focused Mac window is needed.
public actor ScrcpyDevice: DeviceCapture, DeviceInput {
    public nonisolated let serial: String
    private let maxSize: Int
    private var transport: ScrcpyTransport?
    private var starting: Task<ScrcpyTransport, Error>?
    private var generation = UUID()
    private var videoTask: Task<Void, Never>?
    private var imageTask: Task<Void, Never>?
    private var imageContinuation: AsyncStream<CGImage>.Continuation?
    private var frameContinuation: AsyncThrowingStream<CGImage, Error>.Continuation?
    private var frameID: UUID?
    private var latest: CGImage?
    private var inputActive = false
    private var gesture: UUID?
    private var lastTouch: CGPoint?
    private var screenSize = CGSize.zero
    private var frameInterval: TimeInterval = 1.0 / 30
    private var lastYield: TimeInterval = -100
    public private(set) var decodedFrames = 0

    public init(serial: String, maxSize: Int = 1600) {
        self.serial = serial
        self.maxSize = max(0, maxSize)
    }

    public func captureImage() async throws -> CGImage {
        if let latest { return latest }
        return try await ADB.screenshot(of: serial)
    }

    public func frames(framesPerSecond: Int32 = 30) async throws -> AsyncThrowingStream<CGImage, Error> {
        try await ensureStarted()
        frameContinuation?.finish()
        let id = UUID()
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: CGImage.self, throwing: Error.self, bufferingPolicy: .bufferingNewest(1))
        frameID = id
        frameContinuation = continuation
        frameInterval = 1.0 / Double(max(framesPerSecond, 1))
        lastYield = -100
        if let latest { continuation.yield(latest) }
        continuation.onTermination = { [weak self] _ in
            Task { await self?.streamEnded(id) }
        }
        return stream
    }

    public func stopFrames() async {
        frameID = nil
        let continuation = frameContinuation
        frameContinuation = nil
        continuation?.finish()
        if !inputActive { await shutdown() }
    }

    public func beginSession() async throws {
        try await ensureStarted()
        inputActive = true
    }

    public func focusInputTarget() {}

    public func endSession() async {
        inputActive = false
        if let gesture { await release(gesture) }
        if frameContinuation == nil { await shutdown() }
    }

    public func tap(x: Double, y: Double) async throws {
        let id = try reserveGesture()
        let point = CGPoint(x: x, y: y)
        do {
            try await sendTouch(0, at: point, gesture: id)
            try await Task.sleep(for: .milliseconds(25))
            try await sendTouch(1, at: point, gesture: id)
            gesture = nil
            lastTouch = nil
        } catch {
            await release(id)
            throw error
        }
    }

    /// Convenience for the scanner's standalone taps, outside a battle session.
    public func tap(at point: CGPoint) async throws {
        let temporary = !inputActive
        if temporary { try await beginSession() }
        do {
            try await tap(x: point.x, y: point.y)
        } catch {
            if temporary { await endSession() }
            throw error
        }
        if temporary { await endSession() }
    }

    public func swipe(from start: CGPoint, to end: CGPoint, duration: Duration) async throws {
        let temporary = !inputActive
        if temporary { try await beginSession() }
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        do {
            try await steer(maxDuration: duration, maxStep: 1, base: { elapsed in
                let fraction = min(max(elapsed / max(seconds, 0.001), 0), 1)
                return CGPoint(x: start.x + (end.x - start.x) * fraction,
                               y: start.y + (end.y - start.y) * fraction)
            }, target: { _ in nil }, shouldStop: { false })
        } catch {
            if temporary { await endSession() }
            throw error
        }
        if temporary { await endSession() }
    }

    public func steer(
        maxDuration: Duration,
        maxStep: Double,
        base: @escaping @Sendable (Double) -> CGPoint,
        target: @escaping @Sendable (CGPoint) -> CGPoint?,
        shouldStop: @escaping @Sendable () -> Bool
    ) async throws {
        guard maxStep.isFinite, maxStep > 0 else { throw ADBError.protocolError("scrcpy gesture step") }
        let id = try reserveGesture()
        let clock = ContinuousClock(), start = clock.now
        var cursor = base(0)
        do {
            try await sendTouch(0, at: cursor, gesture: id)
            while clock.now < start + maxDuration, !shouldStop() {
                try Task.checkCancellation()
                let elapsed = start.duration(to: clock.now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let destination = target(cursor) ?? base(seconds)
                let dx = destination.x - cursor.x, dy = destination.y - cursor.y
                let distance = hypot(dx, dy)
                let scale = distance > maxStep ? maxStep / distance : 1
                cursor = CGPoint(x: cursor.x + dx * scale, y: cursor.y + dy * scale)
                try await sendTouch(2, at: cursor, gesture: id)
                try await Task.sleep(for: .milliseconds(16))
            }
            await release(id)
        } catch {
            await release(id)
            throw error
        }
    }

    private func reserveGesture() throws -> UUID {
        guard inputActive, transport != nil, gesture == nil else {
            throw ADBError.protocolError("scrcpy input session unavailable or busy")
        }
        let id = UUID()
        gesture = id
        return id
    }

    private func sendTouch(_ action: UInt8, at point: CGPoint, gesture id: UUID) async throws {
        guard gesture == id, let transport else { throw CancellationError() }
        let packet = try ScrcpyWire.touch(action: action, point: point, size: screenSize)
        lastTouch = point
        try await transport.control.send(packet)
        guard gesture == id else { throw CancellationError() }
    }

    private func release(_ id: UUID) async {
        guard gesture == id else { return }
        gesture = nil
        let point = lastTouch
        lastTouch = nil
        if let point, let transport, let packet = try? ScrcpyWire.touch(action: 1, point: point, size: screenSize) {
            try? await transport.control.send(packet)
        }
    }

    private func streamEnded(_ id: UUID) async {
        guard frameID == id else { return }
        await stopFrames()
    }

    private func ensureStarted() async throws {
        if transport != nil { return }
        let epoch = generation
        let task: Task<ScrcpyTransport, Error>
        if let starting { task = starting } else {
            let serial = serial, maxSize = maxSize
            task = Task { try await ScrcpyTransport.open(serial: serial, framesPerSecond: 30, maxSize: maxSize) }
            starting = task
        }
        do {
            let opened = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard generation == epoch, !Task.isCancelled else {
                await opened.close()
                throw CancellationError()
            }
            // Concurrent callers share the same startup task and video reader.
            if transport != nil { return }
            starting = nil
            transport = opened
            screenSize = opened.size
            decodedFrames = 0
            let (images, continuation) = AsyncStream<CGImage>.makeStream(bufferingPolicy: .bufferingNewest(1))
            imageContinuation = continuation
            imageTask = Task { [weak self] in
                for await image in images {
                    guard let self else { break }
                    await self.received(image, epoch: epoch)
                }
            }
            videoTask = Task { [weak self] in
                let decoder = ScrcpyDecoder { continuation.yield($0) }
                do {
                    while !Task.isCancelled {
                        switch try ScrcpyWire.header(try await opened.video.read(12)) {
                        case .session(let width, let height):
                            await self?.resized(CGSize(width: width, height: height), epoch: epoch)
                        case .frame(let size, let timestamp, let configuration):
                            let packet = try await opened.video.read(size)
                            if configuration { try decoder.configure(packet) }
                            else { try decoder.decode(packet, timestamp: timestamp) }
                        }
                    }
                } catch {
                    await self?.failed(error, epoch: epoch)
                }
                continuation.finish()
            }
        } catch {
            if generation == epoch { starting = nil }
            throw error
        }
    }

    private func received(_ image: CGImage, epoch: UUID) {
        guard generation == epoch else { return }
        latest = image
        decodedFrames += 1
        let now = ProcessInfo.processInfo.systemUptime
        // The encoder is already capped at 30 fps. Applying another 30 fps
        // wall-clock gate drops valid frames when USB delivery has minor jitter.
        if frameInterval <= 1.0 / 30 || now - lastYield >= frameInterval * 0.9 {
            lastYield = now
            frameContinuation?.yield(image)
        }
    }

    private func resized(_ size: CGSize, epoch: UUID) {
        if generation == epoch { screenSize = size }
    }

    private func failed(_ error: Error, epoch: UUID) async {
        guard generation == epoch else { return }
        frameID = nil
        frameContinuation?.finish(throwing: error)
        frameContinuation = nil
        inputActive = false
        await shutdown()
    }

    private func shutdown() async {
        generation = UUID()
        starting?.cancel()
        starting = nil
        videoTask?.cancel()
        videoTask = nil
        imageContinuation?.finish()
        imageContinuation = nil
        imageTask?.cancel()
        imageTask = nil
        latest = nil
        gesture = nil
        lastTouch = nil
        let old = transport
        transport = nil
        if let old { await old.close() }
    }
}
#endif
