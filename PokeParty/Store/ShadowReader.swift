//
//  ShadowReader.swift
//  PokeParty
//
//  Live reading for the practice battler's shadow mode: crops each captured
//  Mirroring / Device Hub frame to the phone's screen and runs it through
//  `BattleFrameReader` (HUD included) on actors of their own, dropping frames
//  while it's busy. Snapshots come back on the main actor, timed on the
//  system uptime clock (the text pass stamps its own events with it).
//
//  Non-App Store builds only, like the recorder.
//

#if os(macOS) && BETA_SCAN

import BattleObservation
import CoreGraphics
import Foundation

@MainActor
final class ShadowReader {
    var onSnapshot: @MainActor (BattleSnapshot, TimeInterval) -> Void = { _, _ in }
    var onOpponent: @MainActor (OpponentReading, [IconColor], TimeInterval) -> Void = { _, _, _ in }
    var onSprite: @MainActor ([Float], TimeInterval) -> Void = { _, _ in }

    private let source: ScreenScanner.CaptureSource
    private var busy = false
    private var isStopped = false
    private var frameTask: Task<Void, Never>?
    private var screen: (rect: CGRect, size: CGSize)?
    private var lastFull: TimeInterval = -100
    private var bubbleSink: (@MainActor ([Bubble], TimeInterval) -> Void)?
    private var bubbleType: String?
    private var getReadySink: (@MainActor (TimeInterval) -> Void)?

    private lazy var worker = ShadowFrameWorker(source: source, onScreen: { [weak self] rect, size in
        guard let self, !isStopped else { return }
        screen = (rect, size)
    }, handlers: .init(
        onReading: { [weak self] reading, icons, _ in
            guard let reading else { return }
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self, !isStopped else { return }
                onOpponent(reading, icons, now)
            }
        },
        onSnapshot: { [weak self] snapshot in
            let now = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in
                guard let self, !isStopped else { return }
                onSnapshot(snapshot, now)
            }
        },
        onSprite: { [weak self] print, now in
            Task { @MainActor [weak self] in
                guard let self, !isStopped else { return }
                onSprite(print, now)
            }
        }))

    init(source: ScreenScanner.CaptureSource) { self.source = source }

    /// Admission is main-actor isolated: at most one frame is in flight, with
    /// no queue of stale frames building up while OCR or cropping is busy.
    func submit(_ image: CGImage) {
        guard !isStopped, !busy else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let full = now - lastFull >= Self.fullInterval
        guard full || bubbleSink != nil || getReadySink != nil else { return }
        busy = true
        if full { lastFull = now }
        let worker = worker, bubbles = bubbleSink, ready = getReadySink, moveType = bubbleType
        frameTask = Task { [weak self] in
            let result = await worker.process(image, now: now, full: full,
                                              readsBubbles: bubbles != nil, watchesGetReady: ready != nil, moveType: moveType)
            guard let self, !isStopped, !Task.isCancelled else { return }
            busy = false
            if let hits = result.bubbles { bubbles?(hits, now) }
            if result.getReady { ready?(now) }
        }
    }

    func stop() {
        isStopped = true
        frameTask?.cancel()
        frameTask = nil
        bubbleSink = nil
        getReadySink = nil
    }

    nonisolated static let fullInterval: TimeInterval = 0.095

    func readBubbles(moveType: String? = nil, _ sink: (@MainActor ([Bubble], TimeInterval) -> Void)?) {
        bubbleType = moveType
        bubbleSink = sink
    }
    func watchGetReady(_ sink: (@MainActor (TimeInterval) -> Void)?) { getReadySink = sink }

    func windowPoint(screenX x: Double, y: Double) -> (x: Double, y: Double)? {
        guard let screen, screen.size.width > 0, screen.size.height > 0 else { return nil }
        return ((screen.rect.minX + x * screen.rect.width) / screen.size.width,
                (screen.rect.minY + y * screen.rect.height) / screen.size.height)
    }

    func screenPoint(windowX x: Double, y: Double) -> (x: Double, y: Double)? {
        guard let screen else { return nil }
        return ((x * screen.size.width - screen.rect.minX) / screen.rect.width,
                (y * screen.size.height - screen.rect.minY) / screen.rect.height)
    }
}

private actor ShadowFrameWorker {
    struct Result: Sendable {
        var bubbles: [Bubble]?
        var getReady = false
    }

    /// Nil for Android: its screenshot is the phone's screen, with no window around it.
    private let cropper: ScreenCropper?
    private let onScreen: @MainActor @Sendable (CGRect, CGSize) -> Void
    private let getReady = GetReadyReader()
    private let reader: LiveBattleFrameReader

    init(source: ScreenScanner.CaptureSource, onScreen: @escaping @MainActor @Sendable (CGRect, CGSize) -> Void,
         handlers: LiveBattleFrameReader.Handlers) {
        self.onScreen = onScreen
        switch source {
        case .iPhoneMirroring: cropper = ScreenCropper(style: .uniformBezel)
        case .deviceHub: cropper = ScreenCropper(style: .deviceFrame)
        case .android: cropper = nil
        }
        reader = LiveBattleFrameReader(configuration: .init(
            requiresBattleHeaderForOpponent: true, noHeaderTextInterval: 0.2,
            readsHUD: true, spriteInterval: 0.3), handlers: handlers)
    }

    func process(_ image: CGImage, now: TimeInterval, full: Bool,
                 readsBubbles: Bool, watchesGetReady: Bool, moveType: String?) async -> Result {
        let rect = cropper.map { $0.screenRect(in: image) }
            ?? CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let cropped = rect.flatMap { image.cropping(to: $0) } ?? image
        // Publish coordinates before any reader callback can ask the driver to tap.
        if let rect { await onScreen(rect, CGSize(width: image.width, height: image.height)) }
        var result = Result()
        if readsBubbles || watchesGetReady, let buffer = BattleFrameReader.pixelBuffer(from: cropped) {
            if readsBubbles { result.bubbles = BubbleReader.read(buffer, moveType: moveType) }
            if watchesGetReady { result.getReady = getReady.read(buffer) }
        }
        if full, !Task.isCancelled { _ = await reader.process(cropped, now: now) }
        return result
    }
}

#endif
