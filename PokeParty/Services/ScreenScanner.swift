//
//  ScreenScanner.swift
//  PokeParty
//
//  Uses Vision OCR and pixel analysis to extract a Pokémon's species, level,
//  HP and IVs from a Pokémon GO detail/appraisal screen image. That reading
//  is shared by macOS (frames captured from the iPhone Mirroring window) and
//  iOS (frames from the on-device screen capture).
//
//  Only the capture half — iPhone Mirroring window lookup and its
//  ScreenCaptureKit stream — is macOS-only, and fenced off below.
//

import BattleCore
import CoreImage
import Foundation
import os
@preconcurrency import Vision
#if os(macOS)
import AppKit
import CoreMedia
@preconcurrency import ScreenCaptureKit
#endif

/// Diagnostic output for the scanner. Silent by default — the scan loop runs
/// several times a second and floods the unified log (the system quarantines
/// noisy processes). Flip to `true` when debugging bar detection.
private nonisolated let scanLoggingEnabled = false

private nonisolated func scanLog(_ message: @autoclosure () -> String) {
    if scanLoggingEnabled { print(message()) }
}

enum ScanError: LocalizedError {
    case windowNotFound
    case parseFailure
    case ocrUnavailable

    var errorDescription: String? {
        switch self {
        case .windowNotFound:
            "The phone's window wasn't found. Open iPhone Mirroring (or Device Hub's View Screen, if that's the window picked), navigate to a Pokémon's detail screen, then try again."
        case .parseFailure:
            "Could not read a Pokémon name. Make sure a Pokémon's detail screen is fully visible in the phone's window."
        case .ocrUnavailable:
            "Text recognition isn't working on this Mac — macOS's on-device text-recognition model looks broken or missing. Test this by selecting text in a photo in Preview or Photos; if that also fails, it's a system issue, not PokeParty. Restarting your Mac or installing the latest macOS update usually fixes it."
        }
    }
}

/// Values extracted from OCR of the Pokémon GO detail screen.
nonisolated struct PokemonScanInfo {
    /// Species name — from "This {name} was caught…" if available; otherwise first plausible text.
    var name: String
    /// Level shown as "Lvl XX" or "Lvl XX.X" on the detail screen.
    var level: Double?
    /// Max HP shown as "XXX / XXX HP".
    var maxHP: Int?
    /// CP value if successfully read (the gold badge is often OCR-unreliable).
    var cp: Int?
    /// Lowercased type labels read from the detail screen (e.g. ["ice"]), used
    /// to tell regional forms apart ("Vulpix" vs Alolan Vulpix share a name).
    var types: [String] = []
}

/// IVs read directly off the Attack/Defense/HP fill bars on the detail
/// screen (each bar's fill fraction is the stat's IV / 15). nil per-stat
/// when that bar's label wasn't found or its fill couldn't be measured.
nonisolated struct BarIVs: Equatable {
    var atk: Int?
    var def: Int?
    var hp: Int?
}

actor ScreenScanner {

    #if os(macOS)
    // MARK: - Capture

    /// Which app's window capture and input target: iPhone Mirroring, or the live
    /// wired view of the phone in Xcode's Device Hub — or no window at all: an
    /// Android phone read and tapped through ADB (`ADB`).
    enum CaptureSource: String, CaseIterable, Sendable {
        case iPhoneMirroring = "iPhone Mirroring"
        case deviceHub = "Device Hub"
        case android = "Android"
    }

    /// One window to capture: iPhone Mirroring (there's only ever one), or one of
    /// Device Hub's windows — it can show several phones, each in its own.
    struct CaptureTarget: Hashable, Sendable {
        var source: CaptureSource
        /// Device Hub: the chosen window, matched by ID while it stays open and by
        /// title (which names the phone) once it's reopened. Both nil: the biggest.
        var windowID: CGWindowID?
        /// Android: the phone's model.
        var title: String?
        /// Android: the phone's ADB serial. Nil: the first phone ready.
        var serial: String?

        init(_ source: CaptureSource, windowID: CGWindowID? = nil, title: String? = nil, serial: String? = nil) {
            self.source = source
            self.windowID = windowID
            self.title = title
            self.serial = serial
        }

        static let iPhoneMirroring = CaptureTarget(.iPhoneMirroring)
        static let deviceHub = CaptureTarget(.deviceHub)
        static let android = CaptureTarget(.android)

        /// For pickers, logs and messages.
        var name: String {
            guard source != .iPhoneMirroring, let label = title ?? serial, !label.isEmpty else { return source.rawValue }
            return "\(source.rawValue): \(label)"
        }

        /// The same window, or the same phone's window reopened (or phone reconnected).
        func matches(_ other: CaptureTarget) -> Bool {
            if source == .android { return other.source == .android && serial != nil && serial == other.serial }
            return self == other || (source == other.source && title != nil && title == other.title)
        }
    }

    /// A window that can be captured right now, for pickers.
    struct CaptureWindow: Hashable, Sendable {
        var target: CaptureTarget
        /// On-screen size in points; nil when it isn't open (iPhone Mirroring is always listed).
        var size: CGSize?
    }

    private(set) var target = CaptureTarget.iPhoneMirroring
    var source: CaptureSource { target.source }

    func use(_ source: CaptureSource) {
        use(CaptureTarget(source))
    }

    func use(_ target: CaptureTarget) {
        #if BETA_SCAN
        backgroundTarget = nil
        #endif
        // The screen's measurement carries over while the window stays the same.
        guard target != self.target else { return }
        self.target = target
        screenCropper = nil
        screenRectInWindow = nil
        androidScreenSize = nil
    }

    #if BETA_SCAN
    /// The window's identity and position, cached for a run of taps (see `beginInputSession`).
    struct InputSessionTarget {
        var windowID: CGWindowID
        var frame: CGRect
        var pid: pid_t
    }
    var inputTarget: InputSessionTarget?
    /// The window background input goes to (see `BackgroundInput`), set when it's looked up.
    var backgroundTarget: BackgroundInput.Target?
    /// Between `beginInputSession` and `endInputSession`, which never use background input.
    var inInputSession = false
    #endif

    /// Device Hub's on-screen windows big enough to show a phone.
    private static func deviceHubWindows(in content: SCShareableContent) -> [SCWindow] {
        content.windows.filter {
            $0.owningApplication?.bundleIdentifier == "com.apple.dt.Devices" && $0.isOnScreen
                && $0.frame.width > 200 && $0.frame.height > 200
        }
    }

    /// The Device Hub window showing the phone ("View Screen"): the one chosen
    /// (`target`), or with none chosen the biggest on-screen one. A chosen window
    /// that's gone isn't swapped for another phone's.
    private func findDeviceHubWindow(in content: SCShareableContent) -> SCWindow? {
        let windows = Self.deviceHubWindows(in: content)
        if let id = target.windowID, let window = windows.first(where: { $0.windowID == id }) { return window }
        if let title = target.title { return windows.first { $0.title == title } }
        if target.windowID != nil { return nil }
        return windows.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
    }

    /// The windows a scan can read from right now: iPhone Mirroring, then each
    /// Device Hub window (one per phone it shows), left to right.
    static func captureWindows() async -> [CaptureWindow] {
        let content = try? await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        let mirroring = content.flatMap { content in
            content.windows.first {
                $0.owningApplication?.bundleIdentifier == "com.apple.ScreenContinuity"
                    && $0.frame.width > 100 && $0.frame.height > 100
            }
        }
        let hub = content.map(deviceHubWindows) ?? []
        // No ADB server running just means no Android phones.
        let android = ((try? await ADB.devices()) ?? []).filter(\.isReady)
        return [CaptureWindow(target: .iPhoneMirroring, size: mirroring?.frame.size)]
            + hub.sorted { ($0.frame.minX, $0.frame.minY) < ($1.frame.minX, $1.frame.minY) }.map {
                CaptureWindow(target: CaptureTarget(.deviceHub, windowID: $0.windowID, title: $0.title), size: $0.frame.size)
            }
            + android.map {
                CaptureWindow(target: CaptureTarget(.android, title: $0.model, serial: $0.serial), size: .zero)
            }
    }

    // MARK: - Android

    /// The Android phone's size in pixels, from its last screenshot — what taps
    /// given as fractions of its screen are scaled by.
    private var androidScreenSize: CGSize?

    /// The chosen Android phone's serial, or with none chosen the first one ready.
    func androidSerial() async throws -> String {
        if let serial = target.serial { return serial }
        guard let device = try await ADB.devices().first(where: \.isReady) else { throw ADBError.noDevice }
        return device.serial
    }

    private func androidScreenshot() async throws -> CGImage {
        let image = try await ADB.screenshot(of: try await androidSerial())
        androidScreenSize = CGSize(width: image.width, height: image.height)
        return image
    }

    /// A point given as fractions of the Android phone's screen, in its pixels.
    func androidPixel(fromScreen point: CGPoint) async throws -> (x: Int, y: Int) {
        if androidScreenSize == nil { _ = try await androidScreenshot() }
        let size = androidScreenSize ?? .zero
        func place(_ f: Double, _ length: CGFloat) -> Int { Int((min(max(f, 0), 1) * (length - 1)).rounded()) }
        return (place(point.x, size.width), place(point.y, size.height))
    }

    /// Screenshots of the Android phone back to back, at most `framesPerSecond`
    /// — the stand-in for `SCStream`, which only sends a frame when the screen
    /// changed; these come whether it did or not (a screenshot takes about 0.5 s).
    private func androidFrameStream(framesPerSecond: Int32) -> AsyncThrowingStream<CGImage, Error> {
        let (stream, continuation) = AsyncThrowingStream.makeStream(
            of: CGImage.self, throwing: Error.self, bufferingPolicy: .bufferingNewest(1))
        let interval = Duration.seconds(1) / Int(max(framesPerSecond, 1))
        let poll = Task {
            do {
                while !Task.isCancelled {
                    let start = ContinuousClock.now
                    continuation.yield(try await androidScreenshot())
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
        activePoll = poll
        return stream
    }

    /// Finds the iPhone Mirroring window among `content`'s windows.
    ///
    /// Priority 1: ScreenContinuity window titled exactly "iPhone Mirroring".
    /// Priority 2: Any ScreenContinuity window large enough to be the mirroring viewport
    ///             (excludes the tiny menu-bar status icon at ~54×54).
    /// Priority 3: Any window with "iPhone Mirroring" in the title as a last resort.
    func findMirroringWindow(in content: SCShareableContent) -> SCWindow? {
        if source == .deviceHub { return findDeviceHubWindow(in: content) }
        if source == .android { return nil }
        return content.windows.first {
            $0.owningApplication?.bundleIdentifier == "com.apple.ScreenContinuity"
                && $0.title == "iPhone Mirroring"
        } ?? content.windows.first {
            $0.owningApplication?.bundleIdentifier == "com.apple.ScreenContinuity"
                && $0.frame.width > 100 && $0.frame.height > 100
        } ?? content.windows.first {
            ($0.title ?? "").localizedCaseInsensitiveContains("iPhone Mirroring")
                && $0.frame.width > 100 && $0.frame.height > 100
        }
    }

    /// Kept alive on the actor for as long as a frame stream is running —
    /// both would otherwise be deallocated the moment `startFrameStream`
    /// returns, since nothing else holds a strong reference to them.
    private var activeStream: SCStream?
    private var activeRelay: FrameStreamRelay?
    /// The Android stand-in's screenshot loop.
    private var activePoll: Task<Void, Never>?

    /// Starts (or restarts) a continuous, throttled stream of frames from
    /// the iPhone Mirroring window — replacing the single-shot screenshot
    /// this used to take on every poll. `SCStream` only emits a frame when
    /// the display actually redrew (`FrameStreamRelay` filters out the
    /// rest via each frame's `.status`), so the scan loop above reacts the
    /// moment a swipe's animation settles instead of waiting out a blind
    /// delay, and does no OCR work at all while the screen is static.
    ///
    /// `framesPerSecond` caps the rate (default 3, plenty for OCR); the Battle
    /// Recorder asks for more so turn-level events land in the recording.
    func startFrameStream(framesPerSecond: Int32 = 3) async throws -> AsyncThrowingStream<CGImage, Error> {
        await stopFrameStream()
        if source == .android { return androidFrameStream(framesPerSecond: framesPerSecond) }

        let content = try await SCShareableContent.current
        guard let window = findMirroringWindow(in: content) else {
            #if DEBUG
            // The list is only worth dumping when nothing matched — it's every
            // window on the system, and this runs on a loop.
            scanLog("[ScreenScanner] No mirroring window among \(content.windows.count):")
            for w in content.windows {
                scanLog("  bundleID=\(w.owningApplication?.bundleIdentifier ?? "nil")  title=\(w.title ?? "nil")  frame=\(w.frame)")
            }
            #endif
            throw ScanError.windowNotFound
        }

        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let displayScale = nativeDisplayScale(for: window, in: content)
        config.width  = max(Int(window.frame.width  * displayScale), 100)
        config.height = max(Int(window.frame.height * displayScale), 100)
        config.minimumFrameInterval = CMTime(value: 1, timescale: max(framesPerSecond, 1))
        // Without this, moving the real cursor over the mirroring window
        // composites into the capture and counts as the display
        // "changing," producing a burst of otherwise-identical frames that
        // don't actually reflect new content.
        config.showsCursor = false
        #if DEBUG
        scanLog("[ScreenScanner] Starting frame stream at \(config.width)×\(config.height)px, display scale \(displayScale)×")
        #endif

        let relay = FrameStreamRelay()
        let stream = SCStream(filter: filter, configuration: config, delegate: relay)
        try stream.addStreamOutput(relay, type: .screen, sampleHandlerQueue: .global(qos: .userInitiated))

        let (asyncStream, continuation) = AsyncThrowingStream.makeStream(
            of: CGImage.self, throwing: Error.self, bufferingPolicy: .bufferingNewest(1))
        relay.continuation = continuation
        // Task cancellation of the loop consuming this stream (ScanModel
        // stopping the scan) drives this the same way `finish()` would —
        // AsyncThrowingStream calls `onTermination` on either path — so
        // this is the single place the underlying SCStream gets torn down.
        continuation.onTermination = { _ in
            stream.stopCapture()
        }

        activeStream = stream
        activeRelay = relay
        do {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                stream.startCapture { error in
                    if let error { cont.resume(throwing: error) } else { cont.resume() }
                }
            }
        } catch {
            activeStream = nil
            activeRelay = nil
            throw error
        }
        return asyncStream
    }

    /// One screenshot of the iPhone Mirroring window at native pixel
    /// density. Independent of the frame stream, so step-driven automation
    /// (tap, wait, look) can grab a frame on demand without owning a stream.
    func captureMirroringImage() async throws -> CGImage {
        if source == .android { return try await androidScreenshot() }
        let content = try await SCShareableContent.current
        guard let window = findMirroringWindow(in: content) else {
            throw ScanError.windowNotFound
        }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let displayScale = nativeDisplayScale(for: window, in: content)
        config.width  = max(Int(window.frame.width  * displayScale), 100)
        config.height = max(Int(window.frame.height * displayScale), 100)
        config.showsCursor = false
        return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
    }

    // MARK: - The phone's screen

    /// Finds the phone's screen inside the window, styled for the window's app, so
    /// readers and taps can work in fractions of the phone's screen whichever
    /// window shows it (as the Auto Trader does). Kept per target: `use` resets it.
    private var screenCropper: ScreenCropper?
    /// Where the phone's screen sat in the window at the last crop, as fractions of
    /// the window; nil when it wasn't found (the whole window stands in for it).
    private var screenRectInWindow: CGRect?

    /// `image`, a capture of the window, cropped to the phone's screen — or
    /// `image` itself while the screen can't be found.
    func phoneScreen(in image: CGImage) -> CGImage {
        // An Android screenshot is the screen itself, with no window around it.
        if source == .android {
            screenRectInWindow = CGRect(x: 0, y: 0, width: 1, height: 1)
            return image
        }
        let cropper = screenCropper ?? ScreenCropper(style: source == .deviceHub ? .deviceFrame : .uniformBezel)
        screenCropper = cropper
        guard let rect = cropper.screenRect(in: image), let screen = image.cropping(to: rect) else {
            screenRectInWindow = nil
            return image
        }
        let width = Double(image.width), height = Double(image.height)
        screenRectInWindow = CGRect(x: rect.minX / width, y: rect.minY / height,
                                    width: rect.width / width, height: rect.height / height)
        return screen
    }

    /// One screenshot of the phone's screen (`phoneScreen(in:)`).
    func capturePhoneScreen() async throws -> CGImage {
        phoneScreen(in: try await captureMirroringImage())
    }

    /// A point given as fractions of the phone's screen, as fractions of the
    /// window — placed by the last crop, or a fresh one if there's been none.
    func windowPoint(fromScreen point: CGPoint) async throws -> CGPoint {
        if screenCropper == nil { _ = try await capturePhoneScreen() }
        guard let rect = screenRectInWindow else { return point }
        return CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height)
    }

    /// Stops the running frame stream, if any. Safe to call when nothing's
    /// running — used both to tear down a previous stream before starting a
    /// new one, and (via `onTermination` above) when the consumer stops.
    private func stopFrameStream() async {
        activePoll?.cancel()
        activePoll = nil
        guard let stream = activeStream else { return }
        activeStream = nil
        activeRelay = nil
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            stream.stopCapture { _ in cont.resume() }
        }
    }

    /// The native pixel density (physical pixels ÷ logical points) of
    /// whichever display the mirroring window mostly overlaps. Hardcoding
    /// × 2 upscales content on a 1× (non-Retina) display, blurring bar
    /// fill/track edges so the saturation classifier in classify() reads
    /// wrong IV fractions. On a 2× Retina display this computes the same
    /// value as before; on a 1× display it captures at actual pixel
    /// resolution.
    ///
    /// SCDisplay.width/.height are documented as points — the same unit as
    /// .frame.width/.height — so dividing one by the other (an earlier
    /// version of this code) always yields ~1.0 and never detects Retina at
    /// all. The actual backing scale has to come from the matching
    /// NSScreen instead.
    private func nativeDisplayScale(for window: SCWindow, in content: SCShareableContent) -> CGFloat {
        var bestScale: CGFloat = 2.0
        var bestOverlap: CGFloat = 0
        for display in content.displays {
            let overlap = window.frame.intersection(display.frame).width
            guard overlap > bestOverlap else { continue }
            guard let screen = NSScreen.screens.first(where: {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display.displayID
            }) else { continue }
            bestOverlap = overlap
            bestScale = screen.backingScaleFactor
        }
        return max(bestScale, 1.0)
    }
    #endif

    // MARK: - OCR

    /// A Vision text-recognition configuration to try.
    private struct TextRecognitionConfig: Equatable {
        var revision: Int
        var level: VNRequestTextRecognitionLevel
    }

    /// Configs to try, in order of decreasing capability.
    ///
    /// The "accurate" recognition level routes through an on-device neural
    /// model (the "E5" model, run via the ANE "E5RT" runtime). On some Macs
    /// that whole pipeline is broken — either the composite model bundle for
    /// this revision is missing the sub-bundle for this Mac's chip
    /// ("Unable to find a valid E5... @ GetE5PathFromCompositeBundle"), or
    /// the bundle resolves fine but inference itself times out / fails
    /// ("Submit Async failed... Async task... has timed out",
    /// "e5rt_stream_completion_handler call failed", "CRImageReaderError").
    /// Which revision is broken varies by machine, so instead of pinning one
    /// revision we probe and fall back. `.fast` is the escape hatch: it's a
    /// classic (non-neural) OCR path that doesn't touch E5RT at all, so it
    /// should keep working even where every "accurate" revision is broken.
    ///
    /// Revisions 1 and 2 are deprecated in macOS 15, but they're deliberate
    /// fallbacks for Macs where the newer model is broken, so they're passed
    /// as their raw values (`VNRecognizeTextRequestRevision1` / `...2`)
    /// rather than the deprecated constants.
    private static let textConfigFallbacks: [TextRecognitionConfig] = [
        TextRecognitionConfig(revision: VNRecognizeTextRequestRevision3, level: .accurate),
        TextRecognitionConfig(revision: 2, level: .accurate),
        TextRecognitionConfig(revision: 1, level: .accurate),
        TextRecognitionConfig(revision: 1, level: .fast),
    ]

    /// The config that last succeeded on this machine, tried first on
    /// subsequent calls so a live scan session doesn't re-probe every frame.
    private var workingTextConfig: TextRecognitionConfig?

    /// Set once every fallback config has failed or timed out, meaning
    /// Vision's on-device text-recognition models are broken on this Mac
    /// system-wide (not just one revision). Short-circuits later calls so a
    /// live scan doesn't keep hanging on — and leaking a blocked thread
    /// per — every subsequent frame once that's already been established.
    private var ocrConfirmedUnavailable = false

    /// A blocked/hung attempt (see below) is abandoned after this long.
    private static let ocrAttemptTimeout: Duration = .seconds(4)

    private struct OCRAttemptTimedOut: Error {}

    /// Runs Vision text recognition on `image` and returns all text observations.
    ///
    /// Tries `textConfigFallbacks` in order (cached winner first), falling
    /// through to the next on failure, so a broken on-device model on this
    /// Mac degrades scan quality instead of breaking scanning outright. If
    /// every fallback fails, gives up for the rest of this scanner's
    /// lifetime rather than retrying (and potentially re-hanging on) a
    /// confirmed-broken pipeline on every single frame.
    func recognizeText(in image: CGImage) async throws -> [VNRecognizedTextObservation] {
        guard !ocrConfirmedUnavailable else { throw ScanError.ocrUnavailable }

        var configs = Self.textConfigFallbacks
        if let cached = workingTextConfig, let index = configs.firstIndex(of: cached) {
            configs.remove(at: index)
            configs.insert(cached, at: 0)
        }

        for config in configs {
            do {
                let results = try await recognizeTextWithTimeout(in: image, using: config)
                workingTextConfig = config
                return results
            } catch {
                continue
            }
        }
        ocrConfirmedUnavailable = true
        throw ScanError.ocrUnavailable
    }

    /// OCRs `image` and extracts both the detail-screen text and the IV bars
    /// in one actor-isolated step. Vision's observations are not `Sendable`,
    /// so keeping them inside the actor means only the `Sendable` results
    /// cross to the caller. Returns nil when no Pokémon name could be read.
    func scanFrame(_ image: CGImage) async throws -> (info: PokemonScanInfo, barIVs: BarIVs?)? {
        let observations = try await recognizeText(in: image)
        guard let info = extractPokemonInfo(from: observations) else { return nil }
        return (info, extractBarIVs(from: observations, image: image))
    }

    /// Like `scanFrame`, but reads only the IV bars — without requiring a
    /// Pokémon name to be found first.
    func readBarIVs(in image: CGImage) async throws -> BarIVs? {
        let observations = try await recognizeText(in: image)
        return extractBarIVs(from: observations, image: image)
    }

    /// Races a single Vision attempt against a timeout. `VNImageRequestHandler.perform`
    /// is a synchronous, blocking call — on a Mac with broken on-device
    /// models it can hang (rather than throw) for a long time ("Async task
    /// ... has timed out" from Vision's own internal, much longer timeout).
    /// Running it in a `nonisolated` task keeps that hang off this actor's
    /// executor, so losing the race doesn't wedge the actor — it just
    /// abandons that attempt and moves on to the next fallback.
    private func recognizeTextWithTimeout(
        in image: CGImage, using config: TextRecognitionConfig
    ) async throws -> [VNRecognizedTextObservation] {
        try await withThrowingTaskGroup(of: [VNRecognizedTextObservation].self) { group in
            group.addTask { try await Self.performVisionRequest(in: image, using: config) }
            group.addTask {
                try await Task.sleep(for: Self.ocrAttemptTimeout)
                throw OCRAttemptTimedOut()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Where the blocking Vision `perform` call runs (see `performVisionRequest`).
    private nonisolated static let visionQueue = DispatchQueue(
        label: "com.freebits.PokeParty.vision-ocr", qos: .utility, attributes: .concurrent)

    private nonisolated static func performVisionRequest(
        in image: CGImage, using config: TextRecognitionConfig
    ) async throws -> [VNRecognizedTextObservation] {
        try await withCheckedThrowingContinuation { cont in
            // Vision can report a failure through both the completion handler
            // and `perform`'s throw (e.g. an E5RT/ANE error), so guard the
            // continuation to resume exactly once.
            let resumed = OSAllocatedUnfairLock(initialState: false)
            let claim: @Sendable () -> Bool = {
                resumed.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
            }
            let request = VNRecognizeTextRequest { req, err in
                guard claim() else { return }
                if let err { cont.resume(throwing: err); return }
                cont.resume(returning: (req.results as? [VNRecognizedTextObservation]) ?? [])
            }
            request.recognitionLevel = config.level
            // Pokémon names aren't English dictionary words — skip language correction.
            request.usesLanguageCorrection = false
            request.recognitionLanguages = ["en-US"]
            request.revision = config.revision
            // `perform` blocks until Vision's own (QoS-less) worker threads
            // finish. Running it on a Swift-concurrency pool thread made that
            // a User-initiated thread waiting on an unspecified-QoS one — a
            // priority inversion — and tied up a pool thread whenever Vision
            // hung. A dedicated queue keeps the blocking wait off the pool.
            Self.visionQueue.async {
                do {
                    try VNImageRequestHandler(cgImage: image).perform([request])
                } catch {
                    if claim() { cont.resume(throwing: error) }
                }
            }
        }
    }

    // MARK: - Extraction

    /// Extracts the Pokémon's species name, level, max HP, and (best-effort) CP
    /// from Vision observations of the detail screen.
    ///
    /// The gold CP badge OCRs unreliably, so CP is treated as a bonus signal.
    /// Two much more reliable signals are used instead:
    ///  - The catch message "This {species} was caught on…" gives the true
    ///    species name even if the player renamed the Pokémon.
    ///  - "{cur} / {max} HP" plus "Lvl {level}" pin down the HP IV exactly via
    ///    the CPM table, since HP = floor(cpm * (baseHp + hpIV)).
    func extractPokemonInfo(
        from observations: [VNRecognizedTextObservation]
    ) -> PokemonScanInfo? {
        let sorted  = observations.sorted { $0.boundingBox.minY > $1.boundingBox.minY }
        let strings = sorted.compactMap {
            $0.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces)
        }

        // Strings that are definitely not Pokémon names.
        let skipWords: Set<String> = [
            "hp", "atk", "def", "sta", "cp", "buddy", "stardust", "candy",
            "candies", "power up", "evolve", "transfer", "favorite",
            "appraise", "purify", "shadow", "traded", "lucky", "search",
            "water", "fire", "grass", "normal", "flying", "poison", "ground",
            "rock", "bug", "ghost", "steel", "fighting", "psychic", "ice",
            "dragon", "dark", "fairy", "electric"
        ]

        var caughtName: String?
        var fallbackName: String?
        var cp: Int?
        var level: Double?
        var maxHP: Int?
        var types: [String] = []
        let typeNames: Set<String> = [
            "normal", "fire", "water", "grass", "electric", "ice", "fighting", "poison",
            "ground", "flying", "psychic", "bug", "rock", "ghost", "dragon", "dark",
            "steel", "fairy"
        ]

        for (i, text) in strings.enumerated() {
            let upper = text.uppercased()

            // Type labels sit under the type icons ("ICE"); a dual-type Pokémon
            // shows two. Exact match only, so prose like "Ice Beam" is ignored.
            let lowered = text.lowercased()
            if typeNames.contains(lowered), !types.contains(lowered) { types.append(lowered) }

            // Catch message: "This {name} was caught on …" — the reliable
            // species name, even for a nicknamed Pokémon.
            if caughtName == nil, let match = firstMatch(in: text, pattern: #"^This\s+(.+?)\s+was\s+caught\b"#) {
                caughtName = match
            }

            // HP: "218 / 218 HP" — take the second (max) number.
            // Primary: full "cur / max HP" in one observation.
            if maxHP == nil, let match = firstMatch(in: text, pattern: #"(\d+)\s*/\s*(\d+)\s*HP"#, group: 2) {
                maxHP = Int(match)
            }
            // Fallback A: Vision split "67 / 97" + "HP" across observations;
            // this observation starts with "/" so only the max-HP number is here.
            if maxHP == nil, let match = firstMatch(in: text, pattern: #"^/\s*(\d+)\s*HP"#, group: 1),
               let n = Int(match), n >= 10 { maxHP = n }
            // Fallback B: "97HP" or "97 HP" as a standalone observation
            // (slash and current-HP are on a prior observation).
            if maxHP == nil, upper.hasSuffix("HP") {
                let numStr = String(text.dropLast(2)).trimmingCharacters(in: .whitespaces)
                if let n = Int(numStr), n >= 10 { maxHP = n }
            }

            // Level: "Lvl 50" or "Lvl 32.5".
            if level == nil, let match = firstMatch(in: text, pattern: #"Lvl\.?\s*(\d+(?:\.\d+)?)"#) {
                level = Double(match)
            }

            // CP detection: "CP 1234", "CP1234", or a bare number on the line after "CP".
            if cp == nil {
                if upper.hasPrefix("CP") {
                    let numStr = String(upper.dropFirst(2))
                        .trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: ",", with: "")
                    if let n = Int(numStr), n >= 10 { cp = n }
                } else if i > 0, strings[i - 1].uppercased() == "CP" {
                    let numStr = text.trimmingCharacters(in: .whitespaces)
                        .replacingOccurrences(of: ",", with: "")
                    if let n = Int(numStr), n >= 10 { cp = n }
                }
            }

            // Fallback name: first text that isn't a stat label, number, or CP prefix.
            // Species names are always letters (plus ♀/♂/apostrophes/hyphens for names
            // like "Farfetch'd"), so require a letter too — without it, a status-bar
            // clock reading like "9:41" passes every other check (it's not an `Int`,
            // doesn't start with "CP"/"#") and gets mistaken for the species name. A
            // clock with an AM/PM suffix ("9:41 AM") does contain letters, so it's
            // excluded separately by shape (digits, colon, optional AM/PM).
            if fallbackName == nil {
                let lower = text.lowercased().trimmingCharacters(in: .whitespaces)
                if !skipWords.contains(lower)
                    && Int(text) == nil
                    && !upper.hasPrefix("CP")
                    && !upper.hasPrefix("#")
                    && text.count >= 3
                    && text.contains(where: { $0.isLetter })
                    && text.range(of: #"^\d{1,2}:\d{2}(\s*[AP]M)?$"#, options: [.regularExpression, .caseInsensitive]) == nil {
                    fallbackName = text
                }
            }
        }

        guard let name = caughtName ?? fallbackName else { return nil }
        return PokemonScanInfo(name: name, level: level, maxHP: maxHP, cp: cp, types: types)
    }

    /// Returns the first capture group (default group 1) of the first regex match in `text`.
    private func firstMatch(in text: String, pattern: String, group: Int = 1) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > group,
              let matchRange = Range(match.range(at: group), in: text) else { return nil }
        return String(text[matchRange])
    }

    // MARK: - IV bar pixel analysis

    /// Reads all three IVs off the appraisal screen's Attack/Defense/HP bars,
    /// anchored on the OCR'd row labels. This is the only signal that pins
    /// down attack and defense — the CP badge OCRs unreliably and the level
    /// isn't shown as text on this screen at all.
    ///
    /// A bar is three rounded segments of 5 IVs each, separated by narrow gaps
    /// of card background, so there's no single fill→track edge to find. Each
    /// bar is measured by counting instead: `IV = 15 * fill / (fill + track)`,
    /// with the gaps landing in neither bucket. That ratio needs no knowledge
    /// of the bar's pixel width, which changes with the mirroring window's
    /// size, and no calibration against a separately known IV.
    func extractBarIVs(
        from observations: [VNRecognizedTextObservation],
        image: CGImage
    ) -> BarIVs? {
        guard let sampler = PixelSampler(image: image) else {
            #if DEBUG
            scanLog("[ScreenScanner] PixelSampler init failed")
            #endif
            return nil
        }
        let width = Double(image.width)
        let height = Double(image.height)

        let labels = ["Attack", "Defense", "HP"]
        // Build rows in order, using Attack/Defense positions to disambiguate "HP":
        // the appraisal screen's "cur/max HP" text can produce a standalone "HP"
        // observation near the top of the screen. If that's found first, the bar
        // search anchors in the wrong place and reads the wrong IV. Instead, once
        // Attack and Defense are located we require the HP bar label to be within
        // 1.5× their spacing of the expected position (one step below Defense).
        var rows: [(label: String, obs: VNRecognizedTextObservation)] = []
        for label in labels {
            if label == "HP", rows.count == 2 {
                let atkY = rows[0].obs.boundingBox.midY   // Vision Y: 0=bottom, 1=top
                let defY = rows[1].obs.boundingBox.midY
                let spacing = abs(atkY - defY)
                let expectedY = min(atkY, defY) - spacing  // one step below Defense
                let tolerance = max(spacing * 1.5, 0.05)
                if let obs = observations.first(where: {
                    guard firstWordMatches($0, label: "HP") else { return false }
                    return abs($0.boundingBox.midY - expectedY) < tolerance
                }) {
                    rows.append((label, obs))
                }
            } else if let obs = labelObservation(label, in: observations) {
                rows.append((label, obs))
            }
        }
        // A single missed label (in practice, almost always "Defense" —
        // Vision occasionally fails to recognize just that word even when
        // "Attack" and "HP" on the same screen OCR fine) shouldn't void an
        // otherwise-good reading: the three rows sit at even vertical
        // spacing, so the missing one's position can be recovered from the
        // other two instead of requiring OCR to find it.
        guard rows.count >= 2 else {
            #if DEBUG
            let allText = observations.compactMap { $0.topCandidates(1).first?.string }
            scanLog("[ScreenScanner] Bars skipped: only found labels \(rows.map { $0.label }) — all recognized text: \(allText)")
            #endif
            return nil
        }

        var labelRowYs: [(label: String, rowY: Int)] = rows.map { label, obs in
            let box = obs.boundingBox
            let topPx = (1 - box.maxY) * height
            let bottomPx = (1 - box.minY) * height
            return (label, Int(((topPx + bottomPx) / 2).rounded()))
        }
        if labelRowYs.count == 2, let inferred = inferredRow(for: labels, from: labelRowYs) {
            #if DEBUG
            scanLog("[ScreenScanner] Bar label '\(inferred.label)' wasn't OCR'd — inferring its row from the other two.")
            #endif
            labelRowYs.append(inferred)
        }
        guard labelRowYs.count == labels.count else {
            #if DEBUG
            let allText = observations.compactMap { $0.topCandidates(1).first?.string }
            scanLog("[ScreenScanner] Bars skipped: only found labels \(rows.map { $0.label }) — all recognized text: \(allText)")
            #endif
            return nil
        }

        let sortedYs = labelRowYs.map { $0.rowY }.sorted()
        let rowSpacing = Double(sortedYs.last! - sortedYs.first!) / Double(sortedYs.count - 1)
        guard rowSpacing > 4 else { return nil }

        // Every tolerance below is a fraction of the label row spacing, so the
        // reader works at whatever scale the mirroring window is captured at.
        let gapTolerance = max(Int(rowSpacing * 0.15), 3)
        // Bars are left-aligned with their labels; start slightly left of the
        // label box so a pixel or two of OCR imprecision can't clip the bar.
        let scanStartX = max(Int((rows.map { $0.obs.boundingBox.minX * width }.min()!).rounded()) - Int(rowSpacing * 0.1), 0)
        let scanEndX = min(scanStartX + Int(width * 0.6), image.width - 1)
        guard scanStartX < scanEndX else { return nil }

        // The bar's exact offset below its label isn't fixed, so find it:
        // within the band between this label and the next, the bar's own row
        // has overwhelmingly more bar-colored pixels than anything else (the
        // label text itself scores an order of magnitude lower).
        var measurements: [String: BarMeasurement] = [:]
        for (label, labelY) in labelRowYs {
            let searchStart = labelY + Int(rowSpacing * 0.15)
            let searchEnd = labelY + Int(rowSpacing * 0.9)
            var best: BarMeasurement?
            for y in stride(from: searchStart, through: searchEnd, by: 1) {
                let m = measureBarRow(sampler: sampler, rowY: y, startX: scanStartX, endX: scanEndX, gapTolerance: gapTolerance)
                if m.total > (best?.total ?? 0) { best = m }
            }
            guard let best, best.total > Int(rowSpacing) else {
                #if DEBUG
                scanLog("[ScreenScanner] Bar '\(label)': no bar row found below label y=\(labelY)")
                #endif
                continue
            }
            measurements[label] = best
            #if DEBUG
            scanLog("[ScreenScanner] Bar '\(label)': row=\(best.rowY) fill=\(best.fill) track=\(best.track) end=\(best.endX)")
            #endif
        }
        guard measurements.count == labels.count else { return nil }

        #if DEBUG
        saveBarDebugImage(image: image, measurements: measurements, startX: scanStartX)
        #endif

        // All three bars are the same width, so a row that stopped short (or
        // ran long into the artwork behind the card) disagrees with the other
        // two. Re-measure everything against the middle extent.
        let sharedEndX = measurements.values.map { $0.endX }.sorted()[1]
        var ivs: [String: Int] = [:]
        for (label, m) in measurements {
            // Re-measure the best row against the calibrated sharedEndX — the
            // search above used a wide upper bound; this locks all three bars
            // to the same pixel range so fill fractions are comparable.
            //
            // Averaging rows at ±2px (an earlier approach) was meant to smooth
            // antialiasing at the bars' rounded caps, but those nearby rows can
            // fall near a segment boundary and have a completely different
            // fill:track ratio, corrupting the result (e.g. HP IV=9 when the
            // single best row clearly shows IV=13). The best row is found by
            // maximising total pixel count, so it is the vertical centre of the
            // bar — not a cap — and is already the most reliable measurement.
            let row = measureBarRow(
                sampler: sampler, rowY: m.rowY, startX: scanStartX,
                endX: sharedEndX, gapTolerance: gapTolerance)
            guard row.total > 0 else { continue }
            ivs[label] = min(max(Int((15 * Double(row.fill) / Double(row.total)).rounded()), 0), 15)
        }
        #if DEBUG
        scanLog("[ScreenScanner] Bar IVs: \(ivs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))")
        #endif

        return BarIVs(atk: ivs["Attack"], def: ivs["Defense"], hp: ivs["HP"])
    }

    /// When exactly two of the three row labels were found, recovers the
    /// third's row position from the other two — Attack/Defense/HP sit at
    /// even vertical spacing top-to-bottom, so the missing row is either
    /// the midpoint between the other two (if it's Defense, the middle
    /// one) or one spacing-step beyond the nearer of them (if it's Attack
    /// or HP, the ends). Returns nil if `known` isn't exactly two rows, or
    /// (defensively) if the missing label can't be identified.
    private func inferredRow(
        for labels: [String], from known: [(label: String, rowY: Int)]
    ) -> (label: String, rowY: Int)? {
        guard known.count == 2,
              let missingLabel = labels.first(where: { label in !known.contains { $0.label == label } }),
              let missingIndex = labels.firstIndex(of: missingLabel)
        else { return nil }
        func rowY(_ label: String) -> Int? { known.first { $0.label == label }?.rowY }
        switch missingIndex {
        case 1: // Defense — the middle row is the average of the two ends.
            guard let top = rowY(labels[0]), let bottom = rowY(labels[2]) else { return nil }
            return (missingLabel, (top + bottom) / 2)
        case 0: // Attack — one spacing-step above Defense.
            guard let mid = rowY(labels[1]), let bottom = rowY(labels[2]) else { return nil }
            return (missingLabel, mid - (bottom - mid))
        default: // HP — one spacing-step below Defense.
            guard let top = rowY(labels[0]), let mid = rowY(labels[1]) else { return nil }
            return (missingLabel, mid + (mid - top))
        }
    }

    /// One horizontal pass across a candidate bar row.
    private struct BarMeasurement {
        var rowY: Int
        var fill: Int
        var track: Int
        var endX: Int
        var total: Int { fill + track }
    }

    /// Counts filled and unfilled bar pixels along `rowY`, stopping at the end
    /// of the bar — that is, at the first stretch of card background wider
    /// than `gapTolerance`, which is what separates the gaps between the
    /// bar's segments from the empty card beyond its right edge.
    private func measureBarRow(
        sampler: PixelSampler, rowY: Int, startX: Int, endX: Int, gapTolerance: Int
    ) -> BarMeasurement {
        var fill = 0, track = 0
        var started = false
        var cardRun = 0
        var lastBarX = startX
        for x in startX...endX {
            guard let color = sampler.color(x: x, y: rowY) else { break }
            switch classify(color) {
            case .fill:
                fill += 1
                started = true
                cardRun = 0
                lastBarX = x
            case .track:
                track += 1
                started = true
                cardRun = 0
                lastBarX = x
            case .card:
                guard started else { continue }
                cardRun += 1
                if cardRun > gapTolerance {
                    return BarMeasurement(rowY: rowY, fill: fill, track: track, endX: lastBarX)
                }
            }
        }
        return BarMeasurement(rowY: rowY, fill: fill, track: track, endX: lastBarX)
    }

    private enum BarPixel { case fill, track, card }

    /// A filled segment is saturated; an unfilled one is a pale gray that's
    /// still distinctly darker than the white card behind the bars. Going by
    /// chroma and lightness rather than specific colors keeps this working
    /// across the different hues the game gives each stat.
    private func classify(_ c: PixelColor) -> BarPixel {
        if max(c.r, c.g, c.b) - min(c.r, c.g, c.b) > 25 { return .fill }
        return (c.r + c.g + c.b) / 3 < 248 ? .track : .card
    }

    private func labelObservation(
        _ label: String, in observations: [VNRecognizedTextObservation]
    ) -> VNRecognizedTextObservation? {
        observations.first { firstWordMatches($0, label: label) }
    }

    /// Matches on the observation's first word rather than requiring the
    /// whole observation to be exactly the label — Vision sometimes fuses a
    /// row's label with adjacent text (trailing punctuation, a qualifier
    /// word) into one observation, which an exact match silently rejects.
    private func firstWordMatches(_ observation: VNRecognizedTextObservation, label: String) -> Bool {
        let text = observation.topCandidates(1).first?.string.trimmingCharacters(in: .whitespaces) ?? ""
        let firstWord = text.split(separator: " ", maxSplits: 1).first.map(String.init) ?? text
        let stripped = firstWord.trimmingCharacters(in: CharacterSet.punctuationCharacters)
        return stripped.caseInsensitiveCompare(label) == .orderedSame
    }


    #if DEBUG
    /// Saves a wide crop spanning the whole bar block, with a green line at
    /// each detected bar row and red lines at the scan's start and each bar's
    /// detected right edge. Lets the located geometry be checked by eye
    /// against the real pixels — the readings are otherwise invisible.
    private func saveBarDebugImage(
        image: CGImage, measurements: [String: BarMeasurement], startX: Int
    ) {
        let rowYs = measurements.values.map { $0.rowY }
        guard let minRowY = rowYs.min(), let maxRowY = rowYs.max() else { return }

        let y = max(minRowY - 120, 0)
        let cropHeight = min(maxRowY + 120, image.height) - y
        guard cropHeight > 0,
              let cropped = image.cropping(to: CGRect(x: 0, y: y, width: image.width, height: cropHeight)) else { return }

        let edges = [startX] + measurements.values.map { $0.endX }
        let toSave = annotated(cropped, verticalXs: edges, horizontalYs: rowYs.map { $0 - y }) ?? cropped

        #if os(macOS)
        let rep = NSBitmapImageRep(cgImage: toSave)
        guard let data = rep.representation(using: .png, properties: [:]) else { return }
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("pokeparty_bar_debug.png")
        try? data.write(to: url)
        scanLog("[ScreenScanner] Saved bar debug image (crop origin y=\(y), green rows at rel y=\(rowYs.map { $0 - y }), red edges at x=\(edges.sorted())) to \(url.path)")
        #else
        _ = toSave
        #endif
    }

    /// Draws vertical (red) and horizontal (green) marker lines. Uses a
    /// fresh, throwaway `CGContext` — `context.draw`/`context.makeImage` are
    /// high-level APIs that handle image orientation correctly on their own
    /// (unlike `PixelSampler`'s raw buffer reads, which needed the explicit
    /// flip fix), so the base image comes out right-side-up unconditionally.
    /// `CGContext`'s own drawing coordinate space is bottom-up, though, so a
    /// horizontal line's Y (computed top-down, same convention as the rest
    /// of this file) needs converting before `context.fill` — vertical
    /// lines don't, since X isn't affected by the flip.
    private func annotated(_ image: CGImage, verticalXs: [Int], horizontalYs: [Int]) -> CGImage? {
        let w = image.width, h = image.height
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        for x in verticalXs where x >= 0 && x < w {
            context.fill(CGRect(x: CGFloat(x), y: 0, width: 2, height: CGFloat(h)))
        }
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        for topDownY in horizontalYs where topDownY >= 0 && topDownY < h {
            let contextY = h - topDownY - 1
            context.fill(CGRect(x: 0, y: CGFloat(contextY), width: CGFloat(w), height: 2))
        }
        return context.makeImage()
    }

    #endif
}

#if os(macOS)
/// Forwards `SCStream` output into an `AsyncThrowingStream`. This exists
/// only because `SCStreamOutput`/`SCStreamDelegate` require
/// `NSObjectProtocol` conformance, which the `ScreenScanner` actor itself
/// can't provide — the relay is a plain, non-isolated class instead.
nonisolated private final class FrameStreamRelay: NSObject, SCStreamOutput, SCStreamDelegate {
    var continuation: AsyncThrowingStream<CGImage, Error>.Continuation?
    private let ciContext = CIContext()

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first,
              let statusRawValue = attachments[.status] as? Int,
              // `.complete` is a genuinely new frame; every other status
              // (idle, blank, suspended, ...) means the display didn't
              // actually change, so skip OCR entirely for it — this is what
              // lets the scan loop above stay silent while the screen is static.
              SCFrameStatus(rawValue: statusRawValue) == .complete,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer)
        else { return }

        let ciImage = CIImage(cvImageBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        continuation?.yield(cgImage)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        continuation?.finish(throwing: error)
    }
}
#endif

// `nonisolated` on both: they're pure pixel math used from `ScreenScanner`'s
// actor context, and would otherwise pick up the project's default main-actor
// isolation.
nonisolated struct PixelColor {
    var r: Double
    var g: Double
    var b: Double
}

/// Reads raw RGB pixel values from a `CGImage` by drawing it into an sRGB
/// bitmap context once, up front, then indexing into the resulting buffer.
nonisolated struct PixelSampler {
    let width: Int
    let height: Int
    private let bytesPerRow: Int
    private let bytesPerPixel = 4
    private let data: [UInt8]

    init?(image: CGImage) {
        // Computed as locals, not `self.` properties: capturing `self` inside
        // the closure below (even indirectly, via a stored property) isn't
        // allowed until every stored property has been assigned.
        let w = image.width
        let h = image.height
        let bpp = 4
        let rowBytes = w * bpp
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }

        var buffer = [UInt8](repeating: 0, count: rowBytes * h)
        let ok = buffer.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let context = CGContext(
                    data: base,
                    width: w, height: h,
                    bitsPerComponent: 8, bytesPerRow: rowBytes,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                  ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return nil }

        width = w
        height = h
        bytesPerRow = rowBytes
        data = buffer
    }

    /// `(x, y)` in top-left-origin pixel coordinates, matching Vision's
    /// converted bounding boxes and the rest of this file.
    ///
    /// No vertical flip: a bitmap context's drawing space is y-up, but its
    /// backing buffer is stored top-down — row 0 is the image's top row — so
    /// the row index is the top-down y directly. An earlier version flipped
    /// here and read every bar from its mirror image elsewhere on the screen.
    func color(x: Int, y: Int) -> PixelColor? {
        guard x >= 0, x < width, y >= 0, y < height else { return nil }
        let offset = y * bytesPerRow + x * bytesPerPixel
        return PixelColor(r: Double(data[offset]), g: Double(data[offset + 1]), b: Double(data[offset + 2]))
    }
}
