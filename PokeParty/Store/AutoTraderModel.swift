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
//      With Check & transfer on for that phone, the Pokémon received is
//      appraised first (ribbon, tap for the bars, Scan's IV reader) and, when
//      it ranks worse than every keep rank, transferred (menu → TRANSFER → YES).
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
import SwiftUI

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
        /// "Are you sure you want to trade this Pokémon?" with a list of what
        /// the trade changes, over the NEXT screen.
        case tradeWarning = "trade warning"
        /// Any mention of a Special Trade, which the run never makes.
        case specialTrade = "Special Trade notice"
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

    /// The search field's line on the Pokémon list: the line just above the
    /// SHOW EVOLUTIONARY LINE toggle (the "(127)" count sits further up). Falls
    /// back to the "Search" placeholder when the toggle wasn't read.
    ///
    /// OCR can split that row into pieces — the back chevron to the field's
    /// left reads as its own "<" line, the clear button as another — so the
    /// returned line's text joins every piece on the row, left to right, and
    /// its box is the piece with the most letters (the field itself: tapping
    /// the chevron would leave the list).
    var searchField: OCRLine? {
        // Some lists show "SPECIAL TRADES REMAINING: n" there instead of the toggle.
        guard let toggle = line(containing: "EVOLUTIONARY") ?? line(containing: "TRADES REMAINING") else {
            return line(containing: "SEARCH")
        }
        guard let lowest = lines
            .filter({ $0.box.maxY <= toggle.box.minY + 0.01 && toggle.box.minY - $0.box.maxY < 0.1 })
            .max(by: { $0.box.maxY < $1.box.maxY }) else { return nil }
        let row = lines
            .filter { $0.box.midY > lowest.box.minY && $0.box.midY < lowest.box.maxY }
            .sorted { $0.box.minX < $1.box.minX }
        guard let main = row.max(by: { Self.alphanumerics($0.text).count < Self.alphanumerics($1.text).count })
        else { return nil }
        return OCRLine(text: row.map(\.text).joined(separator: " "), box: main.box)
    }

    /// A Pokémon's details page. OCR can miss any one of its small captions,
    /// so any two of these markers will do.
    private var isDetails: Bool {
        let markers = ["WEIGHT", "HEIGHT", "POWER UP", "STARDUST", "CANDY", "NEW ATTACK"]
        return markers.filter { contains($0) }.count >= 2
    }

    /// The trade warning's list of consequences (e.g. "Max Move levels will
    /// be reset"): the lines between the question and its YES button.
    var warningItems: [String] {
        guard let question = line(containing: "ARE YOU SURE"), let yes = line(exactly: "YES") else { return [] }
        return lines
            .filter { $0.box.minY > question.box.maxY && $0.box.maxY < yes.box.minY }
            .map(\.text)
            // The question's second line ("this Pokémon?") wraps below the first.
            .filter { !$0.uppercased().hasPrefix("THIS POK") }
    }

    /// Whether the search field holds `text`. Compares letters and digits
    /// only, since OCR is loose with punctuation, and allows one stray glyph
    /// at either end: the magnifier reads as a leading "Q", and the clear
    /// button can read as a trailing "X".
    func showsSearch(_ text: String) -> Bool {
        let wanted = Self.alphanumerics(text)
        guard !wanted.isEmpty, let field = searchField else { return false }
        let read = Self.alphanumerics(field.text)
        return [read, String(read.dropFirst()), String(read.dropLast()), String(read.dropFirst().dropLast())]
            .contains(wanted)
    }

    /// Whether the search field shows only its "Search" placeholder.
    var searchFieldIsEmpty: Bool {
        guard let field = searchField else { return false }
        let read = Self.alphanumerics(field.text)
        return read.isEmpty || read.hasSuffix("SEARCH") && read.count <= 7 || read.count <= 1
    }

    private static func alphanumerics(_ text: String) -> String {
        String(text.uppercased().filter { $0.isLetter || $0.isNumber })
    }

    /// Best-guess classification. The trade screens' buttons come first, since
    /// their text is distinctive and the screens underneath carry other words.
    var kind: Kind? {
        // Before everything else: these overlay the trade screens, whose
        // buttons (NEXT, CONFIRM) can still be read through the dimming.
        // The list's "SPECIAL TRADES REMAINING: 3" counter isn't one.
        if lines.contains(where: { $0.normalized.contains("SPECIAL TRADE") && !$0.normalized.contains("REMAINING") }) {
            return .specialTrade
        }
        if contains("ARE YOU SURE") && line(exactly: "YES") != nil { return .tradeWarning }
        if line(exactly: "CONFIRM") != nil { return .confirm }
        if line(exactly: "NEXT") != nil { return .next }
        if line(exactly: "OK") != nil || line(exactly: "OKAY") != nil { return .dialog }
        if isDetails { return .details }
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
    case specialTrade(device: String, text: String)
    case unknownTradeWarning(device: String, items: [String])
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
        case .specialTrade(let device, let text):
            "\(device) mentions a Special Trade, so the run stopped without tapping anything. On screen: \(text)"
        case .unknownTradeWarning(let device, let items):
            "\(device) asked to confirm a trade with a warning the Auto Trader doesn't accept on its own: \(items.joined(separator: "; ")). Decide by hand, then start again."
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
    /// After each trade, appraise the Pokémon received and transfer it when
    /// it ranks worse than the keep ranks in every league.
    let checksAndTransfers: Bool
    private let scanner = ScreenScanner()
    private let cropper: ScreenCropper

    var name: String { source.rawValue }

    init(source: ScreenScanner.CaptureSource, search: String, checksAndTransfers: Bool) async {
        self.source = source
        self.search = search
        self.checksAndTransfers = checksAndTransfers
        cropper = ScreenCropper(style: source == .deviceHub ? .deviceFrame : .uniformBezel)
        await scanner.use(source)
    }

    /// Reads this phone's appraisals; kept for the whole run so its species
    /// name table is built once.
    let scan = ScanModel()

    func read() async throws -> TradeScreen {
        let (screen, fraction) = try await capture()
        let lines = try await scanner.readScreenText(in: screen)
        return TradeScreen(image: screen, lines: lines, screenRect: fraction)
    }

    /// The phone's screen cropped out of the window, with no OCR — for readers
    /// that do their own (the appraisal's IV reader).
    func captureScreen() async throws -> CGImage {
        try await capture().screen
    }

    /// The cropped screen, and where it sits in the window as fractions of the window.
    private func capture() async throws -> (screen: CGImage, rect: CGRect) {
        let image = try await windowCall { try await self.scanner.captureMirroringImage() }
        guard let rect = cropper.screenRect(in: image), let screen = image.cropping(to: rect) else {
            throw AutoTraderError.screenNotFound(device: name)
        }
        let width = Double(image.width), height = Double(image.height)
        let fraction = CGRect(x: rect.minX / width, y: rect.minY / height,
                              width: rect.width / width, height: rect.height / height)
        return (screen, fraction)
    }

    /// Taps a point given as fractions of the phone's screen. The window is
    /// brought to the front first: the other phone's window was likely the
    /// last one touched.
    func tap(_ point: CGPoint, on screen: TradeScreen) async throws {
        let target = screen.windowPoint(point)
        try await windowCall {
            try await self.scanner.focusMirroringWindow()
            try await self.scanner.tapMirroring(x: target.x, y: target.y)
        }
    }

    func type(_ text: String) async throws {
        try await windowCall {
            try await self.scanner.focusMirroringWindow()
            try await self.scanner.typeInMirroring(text)
        }
    }

    func pressReturn() async throws {
        try await windowCall {
            try await self.scanner.focusMirroringWindow()
            try await self.scanner.pressReturnInMirroring()
        }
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
    private(set) var transfersDone = 0

    /// One appraisal check & transfer made, for the list beside the log.
    struct CheckRecord: Identifiable {
        enum Outcome {
            case kept(String)
            case transferring
            case transferred
            /// The transfer was attempted but the run stopped partway.
            case transferFailed
        }
        struct LeagueRank: Identifiable {
            var league: CheckLeague
            var rank: Int
            /// The family member the rank belongs to (an evolution, possibly).
            var speciesName: String
            /// Whether this rank is good enough to keep the Pokémon.
            var keeps: Bool
            var id: Int { league.rawValue }
        }
        let id = UUID()
        let date: Date
        let device: String
        var speciesId: String?
        var name: String
        var ivs: IVs?
        var cp: Int?
        var ranks: [LeagueRank] = []
        var outcome: Outcome
    }
    /// Newest first.
    private(set) var checks: [CheckRecord] = []
    /// True when the last failure was the missing-Accessibility case, so the
    /// view can offer a shortcut into System Settings.
    private(set) var needsAccessibility = false

    // MARK: Options

    private enum DefaultsKey {
        static let mirroringSearch = "autoTrader.mirroringSearch"
        static let deviceHubSearch = "autoTrader.deviceHubSearch"
        static let maxTrades = "autoTrader.maxTrades"
        static let mirroringChecks = "autoTrader.mirroringChecks"
        static let deviceHubChecks = "autoTrader.deviceHubChecks"
        static let keepRanks = "autoTrader.keepRanks"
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

    /// Check & transfer on the iPhone Mirroring phone (see `TradeDevice.checksAndTransfers`).
    var mirroringChecks: Bool {
        didSet { UserDefaults.standard.set(mirroringChecks, forKey: DefaultsKey.mirroringChecks) }
    }
    /// Check & transfer on the Device Hub phone.
    var deviceHubChecks: Bool {
        didSet { UserDefaults.standard.set(deviceHubChecks, forKey: DefaultsKey.deviceHubChecks) }
    }

    /// The leagues check & transfer ranks in.
    static let keepLeagues: [CheckLeague] = [.great, .ultra, .master]
    /// A received Pokémon is kept when it (or a later evolution) ranks this
    /// well or better in the league; 0 ignores the league.
    var keepRanks: [CheckLeague: Int] {
        didSet {
            let stored = Dictionary(uniqueKeysWithValues: keepRanks.map { (String($0.key.rawValue), $0.value) })
            UserDefaults.standard.set(stored, forKey: DefaultsKey.keepRanks)
        }
    }

    func keepRankBinding(_ league: CheckLeague) -> Binding<Int> {
        Binding(get: { self.keepRanks[league] ?? 0 }, set: { self.keepRanks[league] = $0 })
    }

    init() {
        mirroringSearch = UserDefaults.standard.string(forKey: DefaultsKey.mirroringSearch) ?? ""
        deviceHubSearch = UserDefaults.standard.string(forKey: DefaultsKey.deviceHubSearch) ?? ""
        maxTrades = UserDefaults.standard.integer(forKey: DefaultsKey.maxTrades)
        mirroringChecks = UserDefaults.standard.bool(forKey: DefaultsKey.mirroringChecks)
        deviceHubChecks = UserDefaults.standard.bool(forKey: DefaultsKey.deviceHubChecks)
        var ranks = Dictionary(uniqueKeysWithValues: Self.keepLeagues.map { ($0, 100) })
        if let stored = UserDefaults.standard.dictionary(forKey: DefaultsKey.keepRanks) as? [String: Int] {
            for (key, value) in stored {
                if let raw = Int(key), let league = CheckLeague(rawValue: raw) { ranks[league] = value }
            }
        }
        keepRanks = ranks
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
    /// Species and rankings data for check & transfer; set by `start`.
    private var store: RankingsStore?

    /// The round X at the bottom center of the Pokémon details screen, as a
    /// fraction of the phone's screen.
    private static let closeButton = CGPoint(x: 0.5, y: 0.94)
    /// How far below a cell's CP label to tap: the Pokémon's sprite.
    private static let cellTapOffset = 0.05
    /// How many more times to tap the first match when the list doesn't respond.
    private static let maxPickRetries = 3

    /// Where to tap a Pokémon cell: its sprite, just below the CP label.
    private static func pickPoint(for cell: OCRLine) -> CGPoint {
        CGPoint(x: cell.box.midX, y: cell.box.maxY + cellTapOffset)
    }
    /// The round clear (x) button at the right end of the search field.
    private static let clearSearchX = 0.93
    /// The round ribbon (appraise) button above the menu button on the
    /// details screen, and the round three-line menu button at its bottom right.
    private static let appraiseButton = CGPoint(x: 0.88, y: 0.84)
    private static let menuButton = CGPoint(x: 0.88, y: 0.935)
    /// Anywhere on the appraisal overlay; each tap advances it (speech, then
    /// the IV bars, then closed).
    private static let appraisalTap = CGPoint(x: 0.5, y: 0.6)

    // MARK: Control

    func start(store: RankingsStore) {
        guard task == nil else { return }
        self.store = store
        phase = .running
        status = "Starting"
        tradesDone = 0
        transfersDone = 0
        checks.removeAll()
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
            await TradeDevice(source: .iPhoneMirroring, search: mirroring, checksAndTransfers: mirroringChecks),
            await TradeDevice(source: .deviceHub, search: deviceHub, checksAndTransfers: deviceHubChecks),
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

        while maxTrades == 0 || tradesDone < maxTrades {
            try Task.checkCancellation()
            if let emptyDevice = try await tradeOnce() {
                return "No Pokémon left matching \"\(emptyDevice.search)\" on \(emptyDevice.name). Made \(tradesDone) trade\(tradesDone == 1 ? "" : "s")."
            }
            tradesDone += 1
            append("Trade \(tradesDone) done")
        }
        return "Made \(tradesDone) trade\(tradesDone == 1 ? "" : "s"), the set limit."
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
        var lastPickTap: [Int: ContinuousClock.Instant] = [:]
        var pickRetries: [Int: Int] = [:]
        for (index, (device, cell)) in zip(devices, firsts).enumerated() {
            let screen = try await device.read()
            try await device.tap(Self.pickPoint(for: cell), on: screen)
            lastPickTap[index] = .now
        }

        var lastWarningTap: [Int: ContinuousClock.Instant] = [:]
        let acceptWarning: (Int, TradeDevice, TradeScreen) async throws -> Void = { index, device, screen in
            guard screen.kind == .tradeWarning else { return }
            let now = ContinuousClock.now
            if let last = lastWarningTap[index], now - last < .seconds(2) { return }
            try await self.acceptTradeWarning(on: device, screen: screen)
            lastWarningTap[index] = now
        }
        // A tap on the list sometimes doesn't register; if a phone is still
        // on the list a while after its tap, tap its first match again.
        let retryPick: (Int, TradeDevice, TradeScreen) async throws -> Void = { index, device, screen in
            guard screen.kind == .pokemonList, let cell = screen.pokemonCells.first else { return }
            let now = ContinuousClock.now
            if let last = lastPickTap[index], now - last < .seconds(3) { return }
            let retries = pickRetries[index, default: 0]
            guard retries < Self.maxPickRetries else { return }
            pickRetries[index] = retries + 1
            self.append("\(device.name): still on the list — tapping the first match again (retry \(retries + 1))")
            try await device.tap(Self.pickPoint(for: cell), on: screen)
            lastPickTap[index] = .now
        }
        let nexts = try await waitAll(.next, within: .seconds(20)) { index, device, screen in
            try await acceptWarning(index, device, screen)
            try await retryPick(index, device, screen)
        }
        for (device, screen) in zip(devices, nexts) {
            guard let next = screen.line(exactly: "NEXT") else {
                throw AutoTraderError.buttonNotFound(device: device.name, label: "NEXT button")
            }
            try await device.tap(next.center, on: screen)
        }

        step("Trade \(number): confirming")
        let confirms = try await waitAll(.confirm, within: .seconds(30), nudge: acceptWarning)
        for (device, screen) in zip(devices, confirms) {
            guard let confirm = screen.line(exactly: "CONFIRM") else {
                throw AutoTraderError.buttonNotFound(device: device.name, label: "CONFIRM button")
            }
            try await device.tap(confirm.center, on: screen)
        }

        step("Trade \(number): waiting out the trade")
        // Only once CONFIRM is tapped does the game say whether this is a Special Trade.
        let details = try await waitAll(.details, within: .seconds(90), stopsOnSpecialTrade: true)
        let transferred = try await checkAndTransfer(details)
        for (index, device) in devices.enumerated() where !transferred.contains(index) {
            try await device.tap(Self.closeButton, on: try await device.read())
        }
        _ = try await waitAll(.profile, within: .seconds(15))
        return nil
    }

    /// Taps the list's search field and types the phone's search, unless the
    /// field already holds it (the game can keep the last search); other text
    /// left in the field is cleared first. `firstResult` then checks the text
    /// arrived — an unfiltered list would trade the wrong Pokémon.
    private func enterSearch(on device: TradeDevice) async throws {
        var screen = try await device.read()
        if screen.showsSearch(device.search) {
            append("\(device.name): search already set to \"\(device.search)\"")
            return
        }
        guard var field = screen.searchField else {
            saveDebugImage(screen.image, named: "autotrader-\(device.source)-search.png")
            throw AutoTraderError.buttonNotFound(device: device.name, label: "search field")
        }
        if !screen.searchFieldIsEmpty {
            append("\(device.name): clearing \"\(field.text)\" from the search")
            try await device.tap(CGPoint(x: Self.clearSearchX, y: field.center.y), on: screen)
            try await Task.sleep(for: .milliseconds(600))
            screen = try await device.read()
            field = screen.searchField ?? field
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
            let field = last.searchField.map { "search field reads \"\($0.text)\"" } ?? "search field not found"
            throw AutoTraderError.searchNotTyped(device: device.name, search: device.search, saw: "\(field); \(last.summary)")
        }
        return nil
    }

    /// Polls every phone until each reads as `kind`, returning the matching
    /// screens in device order. `nudge` is called on any other screen, to act
    /// on in-between screens. A game message on either phone stops the run, and
    /// so does a Special Trade notice when `stopsOnSpecialTrade` is set.
    private func waitAll(
        _ kind: TradeScreen.Kind, within timeout: Duration,
        stopsOnSpecialTrade: Bool = false,
        nudge: ((Int, TradeDevice, TradeScreen) async throws -> Void)? = nil
    ) async throws -> [TradeScreen] {
        let deadline = ContinuousClock.now + timeout
        var found: [Int: TradeScreen] = [:]
        var last: [Int: TradeScreen] = [:]
        // During a long wait, say now and then what a phone still shows, so a
        // screen that isn't being recognized shows up in the log.
        var nextReport = ContinuousClock.now + .seconds(15)
        repeat {
            try Task.checkCancellation()
            if ContinuousClock.now >= nextReport {
                nextReport = ContinuousClock.now + .seconds(15)
                for (index, device) in devices.enumerated() where found[index] == nil {
                    let shown = last[index].map { "\($0.kind?.rawValue ?? "unrecognized screen"): \($0.summary)" } ?? "nothing read yet"
                    append("\(device.name): still waiting for the \(kind.rawValue); on screen: \(shown)")
                }
            }
            for (index, device) in devices.enumerated() where found[index] == nil {
                let screen = try await device.read()
                if stopsOnSpecialTrade { try stopIfSpecialTrade(screen, on: device) }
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
            try await Task.sleep(for: .milliseconds(300))
        } while ContinuousClock.now < deadline
        let index = devices.indices.first { found[$0] == nil } ?? 0
        if let screen = last[index] {
            saveDebugImage(screen.image, named: "autotrader-\(devices[index].source)-unexpected.png")
        }
        throw AutoTraderError.unexpectedScreen(
            device: devices[index].name, expected: kind.rawValue, saw: last[index]?.summary ?? "nothing readable")
    }

    /// Warnings the run says YES to. Anything else on the warning stops the
    /// run, so a consequence nobody has looked at is never accepted blindly.
    private static let acceptedWarnings = ["MAX MOVE", "SPECIAL BACKGROUND"]

    /// Taps YES on "Are you sure you want to trade this Pokémon?" when every
    /// listed consequence is an accepted one.
    private func acceptTradeWarning(on device: TradeDevice, screen: TradeScreen) async throws {
        let items = screen.warningItems
        let unknown = items.filter { item in
            !Self.acceptedWarnings.contains { item.uppercased().contains($0) }
        }
        guard unknown.isEmpty, let yes = screen.line(exactly: "YES") else {
            saveDebugImage(screen.image, named: "autotrader-\(device.source)-warning.png")
            throw AutoTraderError.unknownTradeWarning(device: device.name, items: unknown.isEmpty ? items : unknown)
        }
        append("\(device.name): accepting trade warning (\(items.joined(separator: "; ")))")
        try await device.tap(yes.center, on: screen)
    }

    /// Stops the run the moment either phone mentions a Special Trade.
    private func stopIfSpecialTrade(_ screen: TradeScreen, on device: TradeDevice) throws {
        guard screen.kind == .specialTrade else { return }
        saveDebugImage(screen.image, named: "autotrader-\(device.source)-special.png")
        throw AutoTraderError.specialTrade(device: device.name, text: screen.summary)
    }

    // MARK: Check & transfer

    enum Verdict {
        case keep(String)
        case transfer(String)
    }

    /// Appraises the Pokémon just received and transfers it when it ranks
    /// worse than the keep rank in every league. Returns whether it was
    /// transferred (the details screen is gone then). Anything uncertain —
    /// the IVs not fully read, the species not matched, the IVs not
    /// reproducing the CP on screen — keeps it: a transfer can't be undone.
    private func checkAndTransfer(_ details: [TradeScreen]) async throws -> Set<Int> {
        // Open the appraisal on each phone in turn (taps can't overlap: they
        // share the one cursor), then read every phone's IVs at once.
        var appraising: [Int] = []
        for (index, (device, screen)) in zip(devices, details).enumerated() where device.checksAndTransfers {
            if try await openAppraisal(on: device, details: screen) { appraising.append(index) }
        }
        guard !appraising.isEmpty else { return [] }
        step("Reading IVs on \(appraising.map { devices[$0].name }.joined(separator: " and "))")
        let verdicts = try await withThrowingTaskGroup(of: (Int, Verdict, UUID).self) { group in
            for index in appraising {
                let device = devices[index]
                group.addTask {
                    let (verdict, id) = try await self.appraise(on: device)
                    return (index, verdict, id)
                }
            }
            var results: [Int: (Verdict, UUID)] = [:]
            for try await (index, verdict, id) in group { results[index] = (verdict, id) }
            return results
        }

        var transferred: Set<Int> = []
        for index in appraising {
            guard let (verdict, checkID) = verdicts[index] else { continue }
            if try await finishCheck(on: devices[index], verdict: verdict, checkID: checkID) {
                transferred.insert(index)
            }
        }
        return transferred
    }

    /// Opens the appraisal through to its IV bars. Returns false, having
    /// tapped nothing, when the Pokémon is kept unchecked (it's lucky).
    private func openAppraisal(on device: TradeDevice, details: TradeScreen) async throws -> Bool {
        if details.contains("LUCKY") {
            append("\(device.name): keeping it — it's lucky")
            return false
        }
        step("\(device.name): appraising the Pokémon received")
        try await device.tap(Self.appraiseButton, on: details)
        // Tap on as soon as the appraisal's speech ("Overall, your …") shows,
        // rather than after a fixed wait; if it never reads, tap on anyway.
        let speech: TradeScreen
        do {
            speech = try await waitUntil(on: device, within: .milliseconds(2500), expected: "appraisal", poll: .milliseconds(100)) {
                $0.contains("OVERALL")
            }
        } catch is AutoTraderError {
            append("\(device.name): didn't read the appraisal's speech; tapping on anyway")
            speech = try await device.read()
        }
        try await device.tap(Self.appraisalTap, on: speech)
        return true
    }

    /// Closes the appraisal, then keeps or transfers. Returns whether the
    /// Pokémon was transferred (the details screen is gone then).
    private func finishCheck(on device: TradeDevice, verdict: Verdict, checkID: UUID) async throws -> Bool {
        // One more tap closes the appraisal.
        try await device.tap(Self.appraisalTap, on: try await device.read())
        let back = try await waitFor(.details, on: device, within: .seconds(8))

        switch verdict {
        case .keep(let reason):
            append("\(device.name): keeping it — \(reason)")
            return false
        case .transfer(let summary):
            step("\(device.name): transferring \(summary)")
            setOutcome(.transferring, for: checkID)
            do {
                try await transfer(on: device, from: back)
            } catch {
                setOutcome(.transferFailed, for: checkID)
                throw error
            }
            setOutcome(.transferred, for: checkID)
            transfersDone += 1
            append("\(device.name): transferred \(summary)")
            return true
        }
    }

    /// Reads the appraisal's IVs through the Scan tool's reader (species, CP,
    /// HP, level and the bars), and decides.
    /// Returns the verdict and the id of its entry in `checks`.
    private func appraise(on device: TradeDevice) async throws -> (Verdict, UUID) {
        var record = CheckRecord(date: .now, device: device.name, name: "Unknown", outcome: .kept(""))
        let verdict = try await appraise(on: device, recording: &record)
        if case .keep(let reason) = verdict { record.outcome = .kept(reason) } else { record.outcome = .transferring }
        checks.insert(record, at: 0)
        if checks.count > Self.maxLog { checks.removeLast() }
        return (verdict, record.id)
    }

    private func setOutcome(_ outcome: CheckRecord.Outcome, for id: UUID?) {
        guard let index = checks.firstIndex(where: { $0.id == id }) else { return }
        checks[index].outcome = outcome
    }

    /// `appraise`, filling in `record` with what was read along the way.
    private func appraise(on device: TradeDevice, recording record: inout CheckRecord) async throws -> Verdict {
        guard let store else { return .keep("no rankings data") }
        let scan = device.scan
        scan.resetReading()
        // Read frames back to back (each OCR takes long enough to space them).
        // The scan model only reports a reading once two frames in a row
        // agree, so a frame caught while the bars are still filling (which
        // reads low) doesn't count; the CP check below backs that up.
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            try Task.checkCancellation()
            try await scan.processFrame(try await device.captureScreen(), store: store)
            if case .found(let live) = scan.liveStatus, live.speciesId != nil,
               live.barIVs?.atk != nil, live.barIVs?.def != nil, live.barIVs?.hp != nil { break }
        } while ContinuousClock.now < deadline
        guard case .found(let live) = scan.liveStatus, let speciesId = live.speciesId,
              let species = store.pokemonById[speciesId],
              let atk = live.barIVs?.atk, let def = live.barIVs?.def, let hp = live.barIVs?.hp else {
            if case .found(let live) = scan.liveStatus {
                record.name = live.speciesId.flatMap { store.pokemonById[$0]?.speciesName } ?? live.rawName
                record.cp = live.cp
            }
            return .keep("couldn't read its IVs")
        }
        let ivs = IVs(atk: atk, def: def, hp: hp)
        let name = "\(species.speciesName) \(atk)/\(def)/\(hp)"
        record.speciesId = speciesId
        record.name = species.speciesName
        record.ivs = ivs
        record.cp = live.cp
        let ranks = keepRanks
        // Best rank per league across the family, for the list.
        record.ranks = Self.keepLeagues.compactMap { league in
            scan.bestRankHit(store: store, qualifying: { candidate, _ in candidate == league }).map {
                let keep = ranks[league] ?? 0
                return CheckRecord.LeagueRank(league: league, rank: $0.rank, speciesName: $0.speciesName,
                                              keeps: keep > 0 && $0.rank <= keep)
            }
        }

        // The IVs must reproduce the CP on screen at the level the HP implies.
        guard let cp = live.cp else { return .keep("\(name): couldn't read its CP") }
        guard let level = scan.determinedLevel(store: store), let cpm = IVCalculator.cpm(forLevel: level),
              IVCalculator.cp(baseAtk: species.baseStats.atk, baseDef: species.baseStats.def,
                              baseHp: species.baseStats.hp, ivs: ivs, cpm: cpm) == cp else {
            return .keep("\(name) doesn't add up to CP \(cp), so the reading may be off")
        }

        if let hit = scan.bestRankHit(store: store, qualifying: { league, result in
            let keep = ranks[league] ?? 0
            return keep > 0 && result.rank <= keep
        }) {
            return .keep("\(name) CP \(cp): rank \(hit.rank) in \(hit.league.title) League as \(hit.speciesName)")
        }
        return .transfer("\(name) CP \(cp)")
    }

    /// Menu → TRANSFER → YES, from the details screen.
    private func transfer(on device: TradeDevice, from details: TradeScreen) async throws {
        try await device.tap(Self.menuButton, on: details)
        let menu = try await waitUntil(on: device, within: .seconds(5), expected: "menu with TRANSFER") {
            $0.line(exactly: "TRANSFER") != nil
        }
        guard let transfer = menu.line(exactly: "TRANSFER") else {
            throw AutoTraderError.buttonNotFound(device: device.name, label: "TRANSFER button")
        }
        try await device.tap(transfer.center, on: menu)
        var confirm = try await waitUntil(on: device, within: .seconds(5), expected: "transfer confirmation") {
            Self.isTransferPrompt($0)
        }
        // The game can ask more than once (e.g. "…transfer this Dynamax
        // Pokémon?" after the first YES); answer each prompt in turn.
        for prompt in 1...Self.maxTransferPrompts {
            // A transfer prompt that warns about something special is left for a person.
            if let flagged = ["LUCKY", "SHINY", "LEGENDARY", "MYTHICAL", "SPECIAL", "PURIFIED"].first(where: { confirm.contains($0) }) {
                if let no = confirm.line(exactly: "NO") { try await device.tap(no.center, on: confirm) }
                saveDebugImage(confirm.image, named: "autotrader-\(device.source)-transfer.png")
                throw AutoTraderError.gameMessage(
                    device: device.name, text: "the transfer prompt mentions \(flagged.lowercased()), so it was cancelled. \(confirm.summary)")
            }
            guard let yes = confirm.line(exactly: "YES") else {
                throw AutoTraderError.buttonNotFound(device: device.name, label: "YES button")
            }
            if prompt > 1 { append("\(device.name): confirming again (\(confirm.summary))") }
            try await device.tap(yes.center, on: confirm)
            try await Task.sleep(for: .milliseconds(1200))
            // Another prompt, or done?
            let next = try await device.read()
            guard Self.isTransferPrompt(next) else { return }
            confirm = next
        }
        throw AutoTraderError.unexpectedScreen(
            device: device.name, expected: "the transfer to finish", saw: confirm.summary)
    }

    /// Up to how many transfer confirmations in a row get a YES.
    private static let maxTransferPrompts = 3

    private static func isTransferPrompt(_ screen: TradeScreen) -> Bool {
        screen.line(exactly: "YES") != nil && screen.contains("TRANSFER")
    }

    /// Polls one phone until it reads as `kind`.
    private func waitFor(_ kind: TradeScreen.Kind, on device: TradeDevice, within timeout: Duration) async throws -> TradeScreen {
        try await waitUntil(on: device, within: timeout, expected: kind.rawValue) { $0.kind == kind }
    }

    /// Polls one phone until `matches` accepts its screen.
    private func waitUntil(
        on device: TradeDevice, within timeout: Duration, expected: String,
        poll: Duration = .milliseconds(300), _ matches: (TradeScreen) -> Bool
    ) async throws -> TradeScreen {
        let deadline = ContinuousClock.now + timeout
        var last: TradeScreen?
        repeat {
            try Task.checkCancellation()
            let screen = try await device.read()
            if matches(screen) { return screen }
            last = screen
            try await Task.sleep(for: poll)
        } while ContinuousClock.now < deadline
        if let last { saveDebugImage(last.image, named: "autotrader-\(device.source)-unexpected.png") }
        throw AutoTraderError.unexpectedScreen(device: device.name, expected: expected, saw: last?.summary ?? "nothing readable")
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
