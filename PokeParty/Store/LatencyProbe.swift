//
//  LatencyProbe.swift
//  PokeParty
//
//  How long does the phone take to answer a tap, seen through a capture window?
//  Taps a harmless toggle (Pokémon GO's main-menu button, which opens and closes
//  the menu) in iPhone Mirroring or Device Hub, and times the first captured
//  frame that visibly differs from the one before the tap. Run it once per
//  window to pick which to build the bot on.
//
//  Only the phone's screen is compared (found with `ScreenCropper`), so the Mac
//  window's own redraws don't count as a response. Non-App Store builds only.
//

#if os(macOS) && BETA_SCAN

import CoreGraphics
import Foundation

nonisolated struct LatencyReport: Sendable {
    var source: ScreenScanner.CaptureTarget
    var taps: Int
    var x: Double
    var y: Double
    var threshold: Double
    /// Milliseconds from the mouse-down / mouse-up event to the first changed frame.
    var fromDown: [Double] = []
    var fromUp: [Double] = []
    /// Milliseconds the tap call spent before posting the click (raising and finding the window).
    var preamble: [Double] = []
    /// Milliseconds between captured frames while the screen was animating.
    var gaps: [Double] = []
    /// Mean pixel change between frames of the idle screen.
    var noise: [Double] = []
    var noResponse = 0
    /// Taps used a cached window (`beginInputSession`) instead of looking it up each time.
    var session = false
    /// Session taps used the shorter click (`ScreenScanner.ClickSpeed.quick`).
    var quick = false

    var text: String {
        func stat(_ values: [Double]) -> String {
            guard !values.isEmpty else { return "—" }
            let sorted = values.sorted()
            func at(_ p: Double) -> Double { sorted[Int(Double(sorted.count - 1) * p)] }
            return String(format: "median %.0f ms · p90 %.0f · min %.0f · max %.0f  (n=%d)", at(0.5), at(0.9), sorted[0], sorted[sorted.count - 1], sorted.count)
        }
        let frameRate = gaps.sorted().isEmpty ? "—" : String(format: "median gap %.0f ms (≈%.0f fps)", gaps.sorted()[gaps.count / 2], 1000 / max(gaps.sorted()[gaps.count / 2], 1))
        return """
        Latency — \(source.name) — \(taps) taps at (\(String(format: "%.2f, %.2f", x, y))) — \(session ? "session input (window cached)" : "per-tap window lookup")\(session && quick ? ", quick click" : "")
        Click → changed frame, from mouse-down: \(stat(fromDown))
        Click → changed frame, from mouse-up:   \(stat(fromUp))
        No visible response: \(noResponse) of \(taps)
        Tap preamble before the click (window lookup): \(stat(preamble))
        Capture while animating: \(frameRate)
        Idle noise: \(noise.isEmpty ? "—" : String(format: "%.2f", noise.sorted()[noise.count / 2])) (change threshold \(String(format: "%.1f", threshold)))
        """
    }
}

nonisolated enum LatencyProbe {
    enum ProbeError: LocalizedError {
        case noScreen, noFrames
        var errorDescription: String? {
            switch self {
            case .noScreen: "Couldn't find the phone's screen in the window. Make sure the window is visible and the phone is showing."
            case .noFrames: "The window isn't delivering frames."
            }
        }
    }

    /// Mean absolute pixel change (0–255) that counts as the screen responding.
    static let threshold = 3.0

    /// Frames as they arrive: when, and a small grayscale copy of the phone's screen.
    private final class FrameBox: @unchecked Sendable {
        struct Sample {
            var time: TimeInterval
            var gray: [UInt8]
        }
        private let lock = NSLock()
        private var samples: [Sample] = []

        func add(_ sample: Sample) {
            lock.lock(); defer { lock.unlock() }
            samples.append(sample)
            if samples.count > 400 { samples.removeFirst(100) }
        }
        func latest() -> Sample? {
            lock.lock(); defer { lock.unlock() }
            return samples.last
        }
        func samples(after time: TimeInterval) -> [Sample] {
            lock.lock(); defer { lock.unlock() }
            return samples.filter { $0.time > time }
        }
    }

    private static let grayWidth = 40, grayHeight = 88

    private static func gray(_ image: CGImage) -> [UInt8]? {
        var data = [UInt8](repeating: 0, count: grayWidth * grayHeight)
        let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: grayWidth, height: grayHeight, bitsPerComponent: 8, bytesPerRow: grayWidth,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: grayWidth, height: grayHeight))
            return true
        }
        return drawn ? data : nil
    }

    private static func difference(_ a: [UInt8], _ b: [UInt8]) -> Double {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var total = 0
        for i in a.indices { total += abs(Int(a[i]) - Int(b[i])) }
        return Double(total) / Double(a.count)
    }

    private static func now() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Taps (`x`, `y`) — fractions of the phone's screen, 0,0 top-left — `taps` times, a
    /// second apart, and times each response. `@concurrent` keeps the polling off the main actor.
    @concurrent
    static func run(source: ScreenScanner.CaptureTarget, x: Double, y: Double, taps: Int, session: Bool, quick: Bool,
                    status: @escaping @Sendable (String) -> Void) async throws -> LatencyReport {
        let scanner = ScreenScanner()
        await scanner.use(source)

        // Find the phone's screen once, from a few screenshots, so the timed part is just cropping.
        status("Finding the phone's screen…")
        let cropper = ScreenCropper(style: source.source == .deviceHub ? .deviceFrame : .uniformBezel)
        var rect: CGRect?
        var size = (width: 0, height: 0)
        for _ in 0..<6 {
            try Task.checkCancellation()
            let image = try await scanner.captureMirroringImage()
            rect = cropper.screenRect(in: image)
            size = (image.width, image.height)
        }
        guard let rect else { throw ProbeError.noScreen }
        // `tapMirroring` takes fractions of the whole window; the screen is only part of it.
        let windowX = (rect.minX + x * rect.width) / Double(size.width)
        let windowY = (rect.minY + y * rect.height) / Double(size.height)

        if session { try await scanner.beginInputSession() }
        defer { if session { Task { await scanner.endInputSession() } } }

        let box = FrameBox()
        let frames = try await scanner.startFrameStream(framesPerSecond: 60)
        let pump = Task.detached(priority: .userInitiated) {
            do {
                for try await image in frames {
                    let time = ProcessInfo.processInfo.systemUptime
                    // A resized window would put the rectangle in the wrong place.
                    guard image.width == size.width, image.height == size.height,
                          let screen = image.cropping(to: rect), let small = gray(screen) else { continue }
                    box.add(.init(time: time, gray: small))
                }
            } catch {}
        }
        defer { pump.cancel() }

        // A static screen delivers no frames after the first, so wait for that one.
        let firstDeadline = now() + 4
        while box.latest() == nil {
            try Task.checkCancellation()
            guard now() < firstDeadline else { throw ProbeError.noFrames }
            try await Task.sleep(for: .milliseconds(20))
        }

        var report = LatencyReport(source: source, taps: taps, x: x, y: y, threshold: threshold)
        report.session = session
        report.quick = session && quick
        for tap in 1...taps {
            try Task.checkCancellation()

            // Let the last animation finish: no frame has changed for a while.
            status("Tap \(tap) of \(taps): waiting for the screen to settle…")
            let settleDeadline = now() + 4
            while now() < settleDeadline {
                let recent = box.samples(after: now() - 0.8)
                let changes = zip(recent, recent.dropFirst()).map { difference($0.gray, $1.gray) }
                if (changes.max() ?? 0) <= threshold {
                    if let typical = changes.sorted().dropFirst(changes.count / 2).first { report.noise.append(typical) }
                    break
                }
                try await Task.sleep(for: .milliseconds(50))
            }
            guard let baseline = box.latest()?.gray else { throw ProbeError.noFrames }

            status("Tap \(tap) of \(taps)…")
            let timing = session
                ? try await scanner.tapInSession(x: windowX, y: windowY, speed: quick ? .quick : .standard)
                : try await scanner.tapMirroringTimed(x: windowX, y: windowY)
            report.preamble.append((timing.down - timing.start) * 1000)

            var response: FrameBox.Sample?
            let deadline = now() + 2.5
            while now() < deadline, response == nil {
                response = box.samples(after: timing.down).first { difference($0.gray, baseline) > threshold }
                if response == nil { try await Task.sleep(for: .milliseconds(2)) }
            }
            if let response {
                report.fromDown.append((response.time - timing.down) * 1000)
                report.fromUp.append(max(0, (response.time - timing.up) * 1000))
                // How quickly frames come while it animates.
                try await Task.sleep(for: .milliseconds(400))
                let animating = box.samples(after: response.time)
                report.gaps += zip(animating, animating.dropFirst()).map { ($1.time - $0.time) * 1000 }.filter { $0 < 200 }
            } else {
                report.noResponse += 1
            }
            try await Task.sleep(for: .milliseconds(800))
        }
        return report
    }
}

@MainActor
@Observable
final class LatencyProbeModel {
    /// Where to tap, as fractions of the phone's screen (0,0 top-left): by default the
    /// main-menu Pokéball at the bottom centre of the map.
    var tapX = 0.5
    var tapY = 0.92
    var taps = 12
    /// Cache the window for the run (what the bot will do) instead of looking it up per tap.
    var useSession = true
    /// Shorter press (5 ms move, 15 ms hold instead of 20 / 40); session input only.
    var quickClick = true
    /// Required before starting: the taps land on whatever Pokémon GO is showing.
    var confirmedOnMap = false

    private(set) var isRunning = false
    private(set) var status = ""
    private(set) var report: String?
    private(set) var errorMessage: String?

    private var task: Task<Void, Never>?

    func start(source: ScreenScanner.CaptureTarget) {
        guard !isRunning, confirmedOnMap else { return }
        isRunning = true
        report = nil
        errorMessage = nil
        let (x, y, taps, session, quick) = (tapX, tapY, taps, useSession, quickClick)
        task = Task { [weak self] in
            do {
                let result = try await LatencyProbe.run(source: source, x: x, y: y, taps: taps, session: session, quick: quick) { text in
                    Task { @MainActor in self?.status = text }
                }
                self?.report = result.text
                self?.status = "Done"
            } catch is CancellationError {
                self?.status = "Stopped"
            } catch {
                self?.errorMessage = error.localizedDescription
            }
            self?.isRunning = false
            self?.task = nil
        }
    }

    func stop() {
        task?.cancel()
    }
}

#endif
