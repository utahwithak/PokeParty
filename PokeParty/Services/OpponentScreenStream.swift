//
//  OpponentScreenStream.swift
//  PokeParty
//
//  iOS 27 full-display capture via ScreenCaptureKit: the user picks "entire
//  screen" in the system picker, then the `screen-capture` background mode
//  keeps frames flowing while Pokémon GO is in front. Each frame's opponent
//  panel is OCR'd (see `OpponentStripReader`) and confirmed readings are
//  published as `latest` for Opponent Check to resolve to a species.
//

// ScreenCaptureKit isn't in the iOS simulator SDK, so the simulator gets the
// inert stub at the bottom of this file.
import BattleObservation

#if os(iOS) && !targetEnvironment(simulator)

import CoreImage
import CoreMedia
import Foundation
@preconcurrency import ScreenCaptureKit

@Observable
@MainActor
final class OpponentScreenStream: NSObject, SCContentSharingPickerObserver {
    private(set) var isStreaming = false
    /// Newest confirmed opponent. Each detection has a fresh `id`, so views
    /// can react to a repeat of the same species (a rematch).
    private(set) var latest: OpponentDetection?
    private(set) var errorMessage: String?
    /// Raw OCR lines from the latest pass, for tuning `OpponentStripReader.region`.
    private(set) var debugLines: [String] = []
    /// What the battle-header reader sees (frame format, size, slot colours).
    private(set) var debugHeader = ""

    /// Called on the main actor for each confirmed opponent.
    @ObservationIgnored var onDetection: (@MainActor (OpponentDetection) -> Void)?
    /// Called on the main actor with a full frame whenever the appraisal
    /// screen is showing (throttled), for IV reading.
    @ObservationIgnored var onAppraisalFrame: (@MainActor (CGImage) -> Void)?
    /// Called on the main actor whenever the battle header reads differently
    /// (shields, Pokémon left, your active Pokémon) or an effectiveness label shows.
    @ObservationIgnored var onSnapshot: (@MainActor (BattleSnapshot) -> Void)?

    @ObservationIgnored private var stream: SCStream?
    @ObservationIgnored private var relay: StreamRelay?
    /// Bumped on every stop, so a stopped stream's late callbacks can be told apart from the current one's.
    @ObservationIgnored private var generation = 0

    // MARK: - Control

    /// Shows the system picker; the stream starts once the user chooses a
    /// full-display capture.
    func present() {
        errorMessage = nil
        let picker = SCContentSharingPicker.shared
        picker.add(self)
        picker.isActive = true
        picker.present()
    }

    func stop() async {
        generation += 1
        let current = stream
        stream = nil
        relay = nil
        isStreaming = false
        try? await current?.stopCapture()
    }

    // MARK: - Picker callbacks

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        nonisolated(unsafe) let filter = filter
        Task { @MainActor in await self.start(with: filter) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {}

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: any Error) {
        let message = error.localizedDescription
        Task { @MainActor in self.errorMessage = message }
    }

    // MARK: - Streaming

    private func start(with filter: SCContentFilter) async {
        await stop()
        let generation = self.generation

        let relay = StreamRelay(
            onReading: { [weak self] reading, icons, lines in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.received(reading, icons: icons, rawLines: lines)
                }
            },
            onAppraisalFrame: { [weak self] image in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.onAppraisalFrame?(image)
                }
            },
            onSnapshot: { [weak self] snapshot in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.onSnapshot?(snapshot)
                }
            },
            onHeaderDebug: { [weak self] text in
                Task { @MainActor in
                    guard let self, self.generation == generation else { return }
                    self.debugHeader = text
                }
            },
            onStop: { [weak self] message in
                Task { @MainActor in
                    // A stream that was already replaced or stopped can report its failure late.
                    guard let self, self.generation == generation else { return }
                    self.isStreaming = false
                    if let message { self.errorMessage = message }
                }
            })

        do {
            let stream = SCStream(filter: filter, configuration: SCStreamConfiguration(), delegate: relay)
            try stream.addStreamOutput(relay, type: .screen, sampleHandlerQueue: relay.queue)
            try await stream.startCapture()
            self.stream = stream
            self.relay = relay
            isStreaming = true
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func received(_ reading: OpponentReading?, icons: [IconColor], rawLines: [String]) {
        debugLines = rawLines
        if let reading {
            let detection = OpponentDetection(name: reading.name, cp: reading.cp, icons: icons)
            latest = detection
            onDetection?(detection)
        }
    }
}

/// Synchronous ScreenCaptureKit adapter. Its only mutable channel is an
/// AsyncStream continuation; all reader and throttle state belongs to actors.
nonisolated private final class StreamRelay: NSObject, SCStreamOutput, SCStreamDelegate, Sendable {
    let queue = DispatchQueue(label: "PokeParty.OpponentScreenStream", qos: .userInitiated)
    private let context = CIContext()
    private let frames: AsyncStream<StreamFrame>.Continuation
    private let consumer: Task<Void, Never>
    private let onStop: @Sendable (String?) -> Void

    init(onReading: @escaping @Sendable (OpponentReading?, [IconColor], [String]) -> Void,
         onAppraisalFrame: @escaping @Sendable (CGImage) -> Void,
         onSnapshot: @escaping @Sendable (BattleSnapshot) -> Void,
         onHeaderDebug: @escaping @Sendable (String) -> Void,
         onStop: @escaping @Sendable (String?) -> Void) {
        self.onStop = onStop
        let (stream, continuation) = AsyncStream<StreamFrame>.makeStream(bufferingPolicy: .bufferingNewest(1))
        frames = continuation
        let worker = StreamFrameWorker(handlers: .init(onReading: onReading, onSnapshot: onSnapshot,
                                                      onHeaderDebug: onHeaderDebug),
                                       onAppraisalFrame: onAppraisalFrame)
        consumer = Task.detached(priority: .userInitiated) {
            for await frame in stream {
                guard !Task.isCancelled else { break }
                await worker.process(frame)
            }
        }
        super.init()
    }

    deinit {
        frames.finish()
        consumer.cancel()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: status) == .complete,
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }
        // Capture buffers never cross the concurrency boundary. CGImage owns
        // immutable pixels, and the newest-only channel bounds retained frames.
        let source = CIImage(cvPixelBuffer: buffer)
        guard let image = context.createCGImage(source, from: source.extent) else { return }
        frames.yield(StreamFrame(image: image, now: ProcessInfo.processInfo.systemUptime))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        frames.finish()
        consumer.cancel()
        onStop(error.localizedDescription)
    }
}

private struct StreamFrame: Sendable {
    let image: CGImage
    let now: TimeInterval
}

private actor StreamFrameWorker {
    private let reader: LiveBattleFrameReader
    private let appraisalDetector = AppraisalScreenDetector()
    private let onAppraisalFrame: @Sendable (CGImage) -> Void
    private var lastHandled: TimeInterval = 0
    private var lastAppraisalCheck: TimeInterval = 0

    init(handlers: LiveBattleFrameReader.Handlers, onAppraisalFrame: @escaping @Sendable (CGImage) -> Void) {
        reader = LiveBattleFrameReader(handlers: handlers)
        self.onAppraisalFrame = onAppraisalFrame
    }

    func process(_ frame: StreamFrame) async {
        guard frame.now - lastHandled >= 0.12 else { return }
        lastHandled = frame.now
        guard let result = await reader.process(frame.image, now: frame.now), !Task.isCancelled, !result.panel,
              frame.now - lastAppraisalCheck >= 0.5, frame.now - result.lastBattleSeen >= 3 else { return }
        lastAppraisalCheck = frame.now
        guard let buffer = BattleFrameReader.pixelBuffer(from: frame.image),
              appraisalDetector.isAppraisalScreen(buffer) else { return }
        onAppraisalFrame(frame.image)
    }
}

#elseif os(iOS)

import CoreGraphics
import Foundation

/// Simulator stand-in with the same surface as the real stream; it never captures.
@Observable
@MainActor
final class OpponentScreenStream {
    private(set) var isStreaming = false
    private(set) var latest: OpponentDetection?
    private(set) var errorMessage: String?
    private(set) var debugLines: [String] = []
    private(set) var debugHeader = ""

    @ObservationIgnored var onDetection: (@MainActor (OpponentDetection) -> Void)?
    @ObservationIgnored var onAppraisalFrame: (@MainActor (CGImage) -> Void)?
    @ObservationIgnored var onSnapshot: (@MainActor (BattleSnapshot) -> Void)?

    func present() {
        errorMessage = "Screen capture isn't available in the simulator."
    }

    func stop() async {}
}

#endif
