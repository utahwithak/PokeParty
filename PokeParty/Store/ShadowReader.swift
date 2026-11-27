//
//  ShadowReader.swift
//  PokeParty
//
//  Live reading for the practice battler's shadow mode: crops each captured
//  Mirroring / Device Hub frame to the phone's screen and runs it through
//  `BattleFrameReader` (HUD included) on a queue of its own, dropping frames
//  while it's busy. Snapshots come back on the main actor, timed on the
//  system uptime clock (the text pass stamps its own events with it).
//
//  Non-App Store builds only, like the recorder.
//

#if os(macOS) && BETA_SCAN

import BattleObservation
import CoreGraphics
import Foundation

nonisolated final class ShadowReader: @unchecked Sendable {
    /// Each snapshot as it's read, with its uptime.
    var onSnapshot: @MainActor (BattleSnapshot, TimeInterval) -> Void = { _, _ in }
    /// Each opponent the panel reader confirms (name, CP, type-icon colours), with its uptime.
    var onOpponent: @MainActor (OpponentReading, [IconColor], TimeInterval) -> Void = { _, _, _ in }
    /// Feature prints of the opponent's sprite on clean views (`OpponentSprite`), with their uptime.
    var onSprite: @MainActor ([Float], TimeInterval) -> Void = { _, _ in }

    private let queue = DispatchQueue(label: "ShadowReader", qos: .userInitiated)
    private let textQueue = DispatchQueue(label: "ShadowReader.text", qos: .userInitiated)
    private let reader: BattleFrameReader
    private let cropper: ScreenCropper
    private let lock = NSLock()
    /// Guarded by `lock`.
    private var busy = false
    private var screen: (rect: CGRect, size: CGSize)?

    init(deviceHub: Bool) {
        cropper = ScreenCropper(style: deviceHub ? .deviceFrame : .uniformBezel)
        reader = BattleFrameReader(textMode: .background(queue: textQueue, callbackQueue: queue))
        reader.requiresBattleHeaderForOpponent = true
        reader.noHeaderTextInterval = 0.2
        reader.readsHUD = true
        reader.onSnapshot = { [weak self] snapshot in
            let t = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in self?.onSnapshot(snapshot, t) }
        }
        reader.spriteInterval = 0.3
        reader.onSprite = { [weak self] print, t in
            Task { @MainActor [weak self] in self?.onSprite(print, t) }
        }
        reader.onReading = { [weak self] reading, icons, _ in
            guard let reading else { return }
            let t = ProcessInfo.processInfo.systemUptime
            Task { @MainActor [weak self] in self?.onOpponent(reading, icons, t) }
        }
    }

    /// Reads `image` (a capture of the whole window) unless the last one is still being read.
    func submit(_ image: CGImage) {
        lock.lock()
        guard !busy else { lock.unlock(); return }
        busy = true
        lock.unlock()
        let now = ProcessInfo.processInfo.systemUptime
        let sink = lock.withLock { bubbleSink }, readySink = lock.withLock { getReadySink }
        // The readers want ~10 fps; faster frames (the stream runs at 30 for the minigame) only feed the bubbles
        // and the "Get Ready!" watch.
        let full = now - lock.withLock({ lastFull }) >= Self.fullInterval
        guard full || sink != nil || readySink != nil else { lock.withLock { busy = false }; return }
        if full { lock.withLock { lastFull = now } }
        queue.async { [self, frame = image] in
            defer { lock.withLock { busy = false } }
            let rect = cropper.screenRect(in: frame)
            if let rect { lock.withLock { screen = (rect, CGSize(width: frame.width, height: frame.height)) } }
            let cropped = rect.flatMap { frame.cropping(to: $0) } ?? frame
            guard let buffer = BattleFrameReader.pixelBuffer(from: cropped) else { return }
            if full { reader.process(buffer, now: now) }
            // During the charge-up minigame: the bubbles, on every frame, for the driver's stroke to steer at.
            if let sink { sink(BubbleReader.read(buffer), now) }
            // While a throw waits for its minigame: the banner, on every frame (~9 ms).
            if let readySink, getReady.read(buffer) { readySink(now) }
        }
    }

    /// Between full reads (header, buttons, text): the readers' 10 fps.
    static let fullInterval: TimeInterval = 0.095
    /// Guarded by `lock`.
    private var lastFull: TimeInterval = -100

    /// Called on the reader's queue with each frame's bubbles (screen fractions) while set; nil: not read.
    private var bubbleSink: (@Sendable ([Bubble], TimeInterval) -> Void)?

    func readBubbles(_ sink: (@Sendable ([Bubble], TimeInterval) -> Void)?) {
        lock.withLock { bubbleSink = sink }
    }

    /// Called on the reader's queue with the uptime of each frame showing "Get Ready!" while set (`GetReadyReader`:
    /// the background OCR reads it up to 2 s late); nil: not watched.
    private var getReadySink: (@Sendable (TimeInterval) -> Void)?
    /// Used on `queue` only.
    private let getReady = GetReadyReader()

    func watchGetReady(_ sink: (@Sendable (TimeInterval) -> Void)?) {
        lock.withLock { getReadySink = sink }
    }

    /// A point on the phone's screen (fractions), as fractions of the window — where to tap (nil until a frame
    /// has shown where the screen is). The inverse of `screenPoint(windowX:y:)`.
    func windowPoint(screenX x: Double, y: Double) -> (x: Double, y: Double)? {
        guard let screen = lock.withLock({ screen }), screen.size.width > 0, screen.size.height > 0 else { return nil }
        return ((screen.rect.minX + x * screen.rect.width) / screen.size.width,
                (screen.rect.minY + y * screen.rect.height) / screen.size.height)
    }

    /// A point given as fractions of the window, moved onto the phone's screen (nil until a frame
    /// has shown where the screen is).
    func screenPoint(windowX x: Double, y: Double) -> (x: Double, y: Double)? {
        guard let screen = lock.withLock({ screen }) else { return nil }
        return ((x * screen.size.width - screen.rect.minX) / screen.rect.width,
                (y * screen.size.height - screen.rect.minY) / screen.rect.height)
    }
}

#endif
