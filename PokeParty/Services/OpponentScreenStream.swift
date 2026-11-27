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
                Task { @MainActor in self?.received(reading, icons: icons, rawLines: lines) }
            },
            onAppraisalFrame: { [weak self] image in
                Task { @MainActor in self?.onAppraisalFrame?(image) }
            },
            onSnapshot: { [weak self] snapshot in
                Task { @MainActor in self?.onSnapshot?(snapshot) }
            },
            onHeaderDebug: { [weak self] text in
                Task { @MainActor in self?.debugHeader = text }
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

/// Receives frames on its own queue and hands them to `BattleFrameReader`, so
/// none of the OCR touches the main actor. Plain non-isolated class because
/// `SCStreamOutput` needs `NSObjectProtocol` (same reason `ScreenScanner` has
/// `FrameStreamRelay`).
nonisolated private final class StreamRelay: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "PokeParty.OpponentScreenStream", qos: .userInitiated)

    private let onAppraisalFrame: @Sendable (CGImage) -> Void
    private let onStop: @Sendable (String?) -> Void
    private let battleReader: BattleFrameReader
    private let appraisalDetector = AppraisalScreenDetector()
    private let ciContext = CIContext()

    /// iOS has no `minimumFrameInterval`, so frames arriving faster than this are dropped here.
    private static let minimumInterval: TimeInterval = 0.12
    /// How often to look for the appraisal screen while no battle panel is
    /// showing. The IV reading needs two matching frames, so this sets how
    /// quickly a result appears.
    private static let appraisalInterval: TimeInterval = 0.5
    /// The appraisal check waits this long after a battle was last seen.
    private static let battleQuietPeriod: TimeInterval = 3

    // Only touched on `queue`.
    private var lastHandled: TimeInterval = 0
    private var lastAppraisalCheck: TimeInterval = 0

    init(onReading: @escaping @Sendable (OpponentReading?, [IconColor], [String]) -> Void,
         onAppraisalFrame: @escaping @Sendable (CGImage) -> Void,
         onSnapshot: @escaping @Sendable (BattleSnapshot) -> Void,
         onHeaderDebug: @escaping @Sendable (String) -> Void,
         onStop: @escaping @Sendable (String?) -> Void) {
        self.onAppraisalFrame = onAppraisalFrame
        self.onStop = onStop
        // The full-screen OCR runs on its own queue, beside `queue`, so it never holds up the quick readers.
        battleReader = BattleFrameReader(textMode: .background(
            queue: DispatchQueue(label: "PokeParty.OpponentScreenStream.text", qos: .userInitiated),
            callbackQueue: queue))
        super.init()
        battleReader.onReading = onReading
        battleReader.onSnapshot = onSnapshot
        battleReader.onHeaderDebug = onHeaderDebug
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRawValue = attachmentsArray.first?[.status] as? Int,
              // Only `.complete` is a genuinely new frame.
              SCFrameStatus(rawValue: statusRawValue) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let now = ProcessInfo.processInfo.systemUptime
        battleReader.noteFrameDelivered()
        guard now - lastHandled >= Self.minimumInterval else { return }
        lastHandled = now

        // Without a readable opponent panel, the frame might be an appraisal screen instead.
        if !battleReader.process(pixelBuffer, now: now) {
            checkForAppraisal(pixelBuffer, now: now)
        }
    }

    /// Cheaply checks for the appraisal screen and, only if it's showing,
    /// hands the whole frame on for the full OCR + bar reading.
    private func checkForAppraisal(_ pixelBuffer: CVPixelBuffer, now: TimeInterval) {
        guard now - lastAppraisalCheck >= Self.appraisalInterval else { return }
        // A battle on screen isn't an appraisal screen, and this check is a full-frame OCR.
        guard now - battleReader.lastBattleSeen >= Self.battleQuietPeriod else { return }
        lastAppraisalCheck = now
        guard battleReader.timed("appraisal", { appraisalDetector.isAppraisalScreen(pixelBuffer) }) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let image = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        onAppraisalFrame(image)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop(error.localizedDescription)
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
