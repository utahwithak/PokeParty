//
//  AutoTraderModel.swift
//  PokeParty
//
//  Auto Trader: trades Pokémon back and forth between two phones, one shown in
//  iPhone Mirroring and one in Device Hub's View Screen, by driving both the
//  way a person would — screenshot, OCR, tap, wait, look again. The two phones
//  are stepped together so each side reaches every screen at about the same
//  time (a local trade connects when both open it together).
//
//  Each trade, on both phones:
//   1. On the friend's profile, tap TRADE (or LOCAL TRADE when that's offered).
//   2. Wait for the Pokémon list, search it with that phone's own text (e.g.
//      a tag), and tap the first result.
//   3. Tap NEXT, then CONFIRM, wait out the trade animation, and close the
//      traded Pokémon's details with the X — which lands back on the profile.
//  The run stops when either phone's search comes back empty, after a set
//  number of trades, when any screen isn't the one expected (including the
//  phone leaving the friend's profile), or when the user presses Stop.
//
//  Synthesized input into another app isn't allowed in App Store builds, so
//  like the Gift Sender this is compiled only when BETA_SCAN is defined.
//

#if os(macOS) && BETA_SCAN

import AppKit
import CoreGraphics
import Foundation
import ImageIO

// MARK: - Screen reading

/// One frame of a phone's screen plus everything OCR read off it, classified
/// into the screens a trade passes through. Positions are fractions of the
/// phone's screen (not the window around it), so fixed targets like the X
/// hold in both Mirroring and Device Hub.
nonisolated struct TradeScreen: Sendable {
    enum Kind: String, Sendable {
        case profile = "friend's profile"
        case waiting = "waiting-for-friend screen"
        case pokemonList = "Pokémon list"
        case next = "NEXT screen"
        case confirm = "CONFIRM screen"
        case details = "traded Pokémon's details"
        case dialog = "message"
    }

    /// The phone's screen, cropped out of the window.
    let image: CGImage
    let lines: [OCRLine]
    /// Where the phone's screen sits in the window, as fractions of the window.
    let screenRect: CGRect

    var texts: [String] { lines.map(\.text) }

    var summary: String {
        let shown = texts.prefix(8).joined(separator: " | ")
        return texts.count > 8 ? shown + " | …" : shown
    }

    func contains(_ phrase: String) -> Bool { line(containing: phrase) != nil }

    func line(containing phrase: String) -> OCRLine? {
        lines.first { $0.normalized.contains(phrase) }
    }

    func line(exactly phrase: String) -> OCRLine? {
        lines.first { $0.normalized == phrase }
    }

    /// A point on the phone's screen converted to fractions of the window,
    /// the space `tapMirroring` takes.
    func windowPoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: screenRect.minX + point.x * screenRect.width,
                y: screenRect.minY + point.y * screenRect.height)
    }

    /// The profile's trade button. Prefers LOCAL TRADE where the game offers
    /// a choice of local and remote trading.
    var tradeButton: OCRLine? {
        line(containing: "LOCAL TRADE") ?? line(exactly: "TRADE")
    }

    /// The CP labels at the top of each Pokémon cell in the list, in reading
    /// order (row by row, left to right).
    var pokemonCells: [OCRLine] {
        let cp = /^CP\s*\d{2,5}$/
        return lines
            .filter { $0.normalized.wholeMatch(of: cp) != nil }
            .sorted {
                // Same row when the labels' tops are within a sliver of each other.
                abs($0.box.minY - $1.box.minY) < 0.02 ? $0.box.minX < $1.box.minX : $0.box.minY < $1.box.minY
            }
    }

    /// Whether the search text shows on screen (the field once typed in).
    /// Compares letters and digits only, since OCR is loose with punctuation.
    func showsSearch(_ text: String) -> Bool {
        let wanted = Self.alphanumerics(text)
        guard !wanted.isEmpty else { return false }
        return lines.contains { $0.box.minY < 0.35 && Self.alphanumerics($0.text).contains(wanted) }
    }

    private static func alphanumerics(_ text: String) -> String {
        String(text.uppercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Best-guess classification. The trade screens' buttons come first, since
    /// their text is distinctive and the screens underneath carry other words.
    var kind: Kind? {
        if line(exactly: "CONFIRM") != nil { return .confirm }
        if line(exactly: "NEXT") != nil { return .next }
        if line(exactly: "OK") != nil || line(exactly: "OKAY") != nil { return .dialog }
        if contains("WEIGHT") && contains("HEIGHT") { return .details }
        if tradeButton != nil && (contains("SEND GIFT") || contains("BATTLE")) { return .profile }
        if contains("WAITING") { return .waiting }
        if contains("SEARCH") || !pokemonCells.isEmpty { return .pokemonList }
        return nil
    }
}

// MARK: - Errors

enum AutoTraderError: LocalizedError {
    case screenRecordingDenied
    case missingSearch(device: String)
    case windowNotFound(device: String)
    case screenNotFound(device: String)
    case notOnProfile(device: String, saw: String)
    case unexpectedScreen(device: String, expected: String, saw: String)
    case gameMessage(device: String, text: String)
    case buttonNotFound(device: String, label: String)
    case searchNotTyped(device: String, search: String, saw: String)

    var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            "Screen Recording permission is required to read the phones' screens. Grant access in System Settings, then try again."
        case .missingSearch(let device):
            "Enter what to search for on \(device)."
        case .windowNotFound(let device):
            device == ScreenScanner.CaptureSource.deviceHub.rawValue
                ? "Device Hub's View Screen window wasn't found. Open it for the wired phone, then try again."
                : "iPhone Mirroring window not found. Open iPhone Mirroring, then try again."
        case .screenNotFound(let device):
            "Couldn't find the phone's screen inside the \(device) window."
        case .notOnProfile(let device, let saw):
            "\(device) isn't on a friend's profile. Open the friend's profile on both phones and start again. On screen: \(saw)"
        case .unexpectedScreen(let device, let expected, let saw):
            "\(device): expected the \(expected) but didn't see it. On screen: \(saw)"
        case .gameMessage(let device, let text):
            "\(device) showed a message: \(text)"
        case .buttonNotFound(let device, let label):
            "\(device): couldn't find the \(label) on screen."
        case .searchNotTyped(let device, let search, let saw):
            "\(device): typed \"\(search)\" but it doesn't show in the search field, so nothing was picked. On screen: \(saw)"
        }
    }
}

// MARK: - One phone

/// One phone and the window that shows it: its own scanner (capture and input
/// target) and its own measurement of where the screen sits in the window.
@MainActor
final class TradeDevice {
    let source: ScreenScanner.CaptureSource
    let search: String
    private let scanner = ScreenScanner()
    private let cropper: ScreenCropper

    var name: String { source.rawValue }

    init(source: ScreenScanner.CaptureSource, search: String) async {
        self.source = source
        self.search = search
        cropper = ScreenCropper(style: source == .deviceHub ? .deviceFrame : .uniformBezel)
        await scanner.use(source)
    }

    func read() async throws -> TradeScreen {
        let image = try await windowCall { try await self.scanner.captureMirroringImage() }
        guard let rect = cropper.screenRect(in: image), let screen = image.cropping(to: rect) else {
            throw AutoTraderError.screenNotFound(device: name)
        }
        let lines = try await scanner.readScreenText(in: screen)
        let width = Double(image.width), height = Double(image.height)
        let fraction = CGRect(x: rect.minX / width, y: rect.minY / height,
                              width: rect.width / width, height: rect.height / height)
        return TradeScreen(image: screen, lines: lines, screenRect: fraction)
    }

    /// Taps a point given as fractions of the phone's screen.
    func tap(_ point: CGPoint, on screen: TradeScreen) async throws {
        let target = screen.windowPoint(point)
        try await windowCall { try await self.scanner.tapMirroring(x: target.x, y: target.y) }
    }

    func type(_ text: String) async throws {
        try await windowCall { try await self.scanner.typeInMirroring(text) }
    }

    func pressReturn() async throws {
        try await windowCall { try await self.scanner.pressReturnInMirroring() }
    }

    func hasAccessibilityAccess() async -> Bool {
        await scanner.hasAccessibilityAccess(prompt: true)
    }

    /// Runs a scanner call, naming this phone's window if it's gone.
    private func windowCall<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch ScanError.windowNotFound {
            throw AutoTraderError.windowNotFound(device: name)
        }
    }
}

// MARK: - Model

@MainActor
@Observable
final class AutoTraderModel {
    enum Phase: Equatable {
        case idle
        case running
        case finished(String)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// The step in progress, shown above the log.
    private(set) var status = ""
    private(set) var tradesDone = 0
    /// True when the last failure was the missing-Accessibility case, so the
    /// view can offer a shortcut into System Settings.
    private(set) var needsAccessibility = false

    // MARK: Options

    private enum DefaultsKey {
        static let mirroringSearch = "autoTrader.mirroringSearch"
        static let deviceHubSearch = "autoTrader.deviceHubSearch"
        static let maxTrades = "autoTrader.maxTrades"
    }

    /// What the iPhone Mirroring phone types into its Pokémon list's search.
    var mirroringSearch: String {
        didSet { UserDefaults.standard.set(mirroringSearch, forKey: DefaultsKey.mirroringSearch) }
    }
    /// What the Device Hub phone types into its Pokémon list's search.
    var deviceHubSearch: String {
        didSet { UserDefaults.standard.set(deviceHubSearch, forKey: DefaultsKey.deviceHubSearch) }
    }
    /// Stop after this many trades; 0 means until a search comes back empty.
    var maxTrades: Int {
        didSet { UserDefaults.standard.set(maxTrades, forKey: DefaultsKey.maxTrades) }
    }

    init() {
        mirroringSearch = UserDefaults.standard.string(forKey: DefaultsKey.mirroringSearch) ?? ""
        deviceHubSearch = UserDefaults.standard.string(forKey: DefaultsKey.deviceHubSearch) ?? ""
        maxTrades = UserDefaults.standard.integer(forKey: DefaultsKey.maxTrades)
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let date: Date
        let message: String
    }
    private(set) var log: [LogEntry] = []
    private static let maxLog = 400

    var isRunning: Bool { task != nil }

    private var task: Task<Void, Never>?
    private var devices: [TradeDevice] = []

    /// The round X at the bottom center of the Pokémon details screen, as a
    /// fraction of the phone's screen.
    private static let closeButton = CGPoint(x: 0.5, y: 0.94)
    /// How far below a cell's CP label to tap: the Pokémon's sprite.
    private static let cellTapOffset = 0.05

    // MARK: Control

    func start() {
        guard task == nil else { return }
        phase = .running
        status = "Starting"
        tradesDone = 0
        needsAccessibility = false
        log.removeAll()
        task = Task { [weak self] in
            guard let self else { return }
            await self.runToCompletion()
            self.task = nil
        }
    }

    func stop() {
        guard let task else { return }
        task.cancel()
        status = "Stopping"
    }

    private func runToCompletion() async {
        // Each tap raises the window it lands on; put back whatever the user had in front.
        let previousApp = NSWorkspace.shared.frontmostApplication
        do {
            let reason = try await run()
            phase = .finished(reason)
            status = reason
            append("Done: \(reason)")
        } catch is CancellationError {
            phase = .finished("Stopped")
            status = "Stopped"
            append("Stopped by user")
        } catch BetaScanError.accessibilityDenied {
            needsAccessibility = true
            fail(BetaScanError.accessibilityDenied.localizedDescription)
        } catch let error as LocalizedError {
            fail(error.errorDescription ?? error.localizedDescription)
        } catch {
            fail(error.localizedDescription)
        }
        devices = []
        if let previousApp, previousApp.processIdentifier != NSRunningApplication.current.processIdentifier {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            if let url = previousApp.bundleURL {
                _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
            }
        } else {
            NSApp.activate()
        }
    }

    private func fail(_ message: String) {
        phase = .failed(message)
        status = "Failed"
        append("Failed: \(message)")
    }

    private func append(_ message: String) {
        log.append(LogEntry(date: .now, message: message))
        if log.count > Self.maxLog { log.removeFirst(log.count - Self.maxLog) }
    }

    private func step(_ message: String) {
        status = message
        append(message)
    }

    // MARK: The run

    /// Returns the reason the run finished.
    private func run() async throws -> String {
        let mirroring = mirroringSearch.trimmingCharacters(in: .whitespaces)
        let deviceHub = deviceHubSearch.trimmingCharacters(in: .whitespaces)
        guard !mirroring.isEmpty else { throw AutoTraderError.missingSearch(device: ScreenScanner.CaptureSource.iPhoneMirroring.rawValue) }
        guard !deviceHub.isEmpty else { throw AutoTraderError.missingSearch(device: ScreenScanner.CaptureSource.deviceHub.rawValue) }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw AutoTraderError.screenRecordingDenied
        }
        devices = [
            await TradeDevice(source: .iPhoneMirroring, search: mirroring),
            await TradeDevice(source: .deviceHub, search: deviceHub),
        ]
        guard await devices[0].hasAccessibilityAccess() else {
            throw BetaScanError.accessibilityDenied
        }

        step("Checking both phones are on a friend's profile")
        for device in devices {
            let screen = try await device.read()
            guard screen.kind == .profile else {
                saveDebugImage(screen.image, named: "autotrader-\(device.source)-start.png")
                throw AutoTraderError.notOnProfile(device: device.name, saw: screen.summary)
            }
        }

        while true {
            try Task.checkCancellation()
            if maxTrades > 0 && tradesDone >= maxTrades {
                return "Made \(tradesDone) trade\(tradesDone == 1 ? "" : "s"), the set limit."
            }
            if let emptyDevice = try await tradeOnce() {
                return "No Pokémon left matching \"\(emptyDevice.search)\" on \(emptyDevice.name). Made \(tradesDone) trade\(tradesDone == 1 ? "" : "s")."
            }
            tradesDone += 1
            append("Trade \(tradesDone) done")
        }
    }

    /// Makes one trade. Returns the phone whose search came back empty, if
    /// one did (no trade is made then).
    private func tradeOnce() async throws -> TradeDevice? {
        let number = tradesDone + 1

        step("Trade \(number): opening the trade on both phones")
        for device in devices {
            let screen = try await device.read()
            guard screen.kind == .profile else {
                saveDebugImage(screen.image, named: "autotrader-\(device.source)-profile.png")
                throw AutoTraderError.notOnProfile(device: device.name, saw: screen.summary)
            }
            guard let button = screen.tradeButton else {
                throw AutoTraderError.buttonNotFound(device: device.name, label: "TRADE button")
            }
            try await device.tap(button.center, on: screen)
        }

        step("Trade \(number): waiting for the trade to connect")
        var lastLocalTradeTap: [Int: ContinuousClock.Instant] = [:]
        _ = try await waitAll(.pokemonList, within: .seconds(30)) { index, device, screen in
            // A local/remote choice may come up after TRADE; pick local (at most every 2 s).
            guard let local = screen.line(containing: "LOCAL TRADE") else { return }
            let now = ContinuousClock.now
            if let last = lastLocalTradeTap[index], now - last < .seconds(2) { return }
            lastLocalTradeTap[index] = now
            self.append("\(device.name): choosing Local Trade")
            try await device.tap(local.center, on: screen)
        }

        step("Trade \(number): searching")
        for device in devices {
            try await enterSearch(on: device)
        }
        var firsts: [OCRLine] = []
        for device in devices {
            guard let first = try await firstResult(on: device) else { return device }
            firsts.append(first)
        }

        step("Trade \(number): picking the first match on each phone")
        for (device, cell) in zip(devices, firsts) {
            let screen = try await device.read()
            try await device.tap(CGPoint(x: cell.box.midX, y: cell.box.maxY + Self.cellTapOffset), on: screen)
        }

        let nexts = try await waitAll(.next, within: .seconds(15))
        for (device, screen) in zip(devices, nexts) {
            guard let next = screen.line(exactly: "NEXT") else {
                throw AutoTraderError.buttonNotFound(device: device.name, label: "NEXT button")
            }
            try await device.tap(next.center, on: screen)
        }

        step("Trade \(number): confirming")
        let confirms = try await waitAll(.confirm, within: .seconds(30))
        for (device, screen) in zip(devices, confirms) {
            guard let confirm = screen.line(exactly: "CONFIRM") else {
                throw AutoTraderError.buttonNotFound(device: device.name, label: "CONFIRM button")
            }
            try await device.tap(confirm.center, on: screen)
        }

        step("Trade \(number): waiting out the trade")
        let details = try await waitAll(.details, within: .seconds(90))
        for (device, screen) in zip(devices, details) {
            try await device.tap(Self.closeButton, on: screen)
        }
        _ = try await waitAll(.profile, within: .seconds(15))
        return nil
    }

    /// Taps the list's search field and types the phone's search, unless the
    /// field already holds it (the game can keep the last search). Checks that
    /// the text arrived — an unfiltered list would trade the wrong Pokémon.
    private func enterSearch(on device: TradeDevice) async throws {
        let screen = try await device.read()
        if screen.showsSearch(device.search) {
            append("\(device.name): search already set to \"\(device.search)\"")
            return
        }
        guard let field = screen.line(containing: "SEARCH") else {
            saveDebugImage(screen.image, named: "autotrader-\(device.source)-search.png")
            throw AutoTraderError.buttonNotFound(device: device.name, label: "search field")
        }
        try await device.tap(field.center, on: screen)
        try await Task.sleep(for: .milliseconds(600))
        try await device.type(device.search)
        try await device.pressReturn()
        append("\(device.name): searched \"\(device.search)\"")
    }

    /// The first Pokémon cell once the search shows, or nil when nothing matches.
    private func firstResult(on device: TradeDevice) async throws -> OCRLine? {
        // Give the field and the filtered list a moment to show.
        let deadline = ContinuousClock.now + .seconds(3)
        var last: TradeScreen?
        repeat {
            try Task.checkCancellation()
            let screen = try await device.read()
            if screen.kind == .dialog {
                throw AutoTraderError.gameMessage(device: device.name, text: screen.summary)
            }
            if screen.showsSearch(device.search), let first = screen.pokemonCells.first {
                return first
            }
            last = screen
            try await Task.sleep(for: .milliseconds(300))
        } while ContinuousClock.now < deadline
        guard let last else { return nil }
        guard last.showsSearch(device.search) else {
            saveDebugImage(last.image, named: "autotrader-\(device.source)-search.png")
            throw AutoTraderError.searchNotTyped(device: device.name, search: device.search, saw: last.summary)
        }
        return nil
    }

    /// Polls every phone until each reads as `kind`, returning the matching
    /// screens in device order. `nudge` is called on any other screen, to act
    /// on in-between screens. A game message on either phone stops the run.
    private func waitAll(
        _ kind: TradeScreen.Kind, within timeout: Duration,
        nudge: ((Int, TradeDevice, TradeScreen) async throws -> Void)? = nil
    ) async throws -> [TradeScreen] {
        let deadline = ContinuousClock.now + timeout
        var found: [Int: TradeScreen] = [:]
        var last: [Int: TradeScreen] = [:]
        while true {
            try Task.checkCancellation()
            for (index, device) in devices.enumerated() where found[index] == nil {
                let screen = try await device.read()
                if screen.kind == kind {
                    found[index] = screen
                    continue
                }
                if screen.kind == .dialog {
                    saveDebugImage(screen.image, named: "autotrader-\(device.source)-message.png")
                    throw AutoTraderError.gameMessage(device: device.name, text: screen.summary)
                }
                last[index] = screen
                try await nudge?(index, device, screen)
            }
            let screens = devices.indices.compactMap { found[$0] }
            if screens.count == devices.count { return screens }
            guard ContinuousClock.now < deadline else {
                let index = devices.indices.first { found[$0] == nil } ?? 0
                if let screen = last[index] {
                    saveDebugImage(screen.image, named: "autotrader-\(devices[index].source)-unexpected.png")
                }
                throw AutoTraderError.unexpectedScreen(
                    device: devices[index].name, expected: kind.rawValue, saw: last[index]?.summary ?? "nothing readable")
            }
            try await Task.sleep(for: .milliseconds(300))
        }
    }

    /// Writes a frame to the temp folder so a misread can be inspected.
    private func saveDebugImage(_ image: CGImage, named name: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { append("Saved a screenshot to \(url.path)") }
    }
}

#endif
