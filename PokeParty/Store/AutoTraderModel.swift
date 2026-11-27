//
//  AutoTraderModel.swift
//  PokeParty
//
//  Auto Trader: trades Pokémon back and forth between two phones, one shown in
//  iPhone Mirroring and one in Device Hub's View Screen, by driving both the
//  way a person would — screenshot, OCR, tap, wait, look again. Both phones
//  open the trade back to back (a local trade connects when both open it
//  together); from there each phone runs through the trade on its own, at the
//  same time as the other, and they only wait for each other before picking
//  (so an empty search on one doesn't leave the other with a Pokémon offered)
//  and at the end of each trade. Taps take turns: there's one cursor.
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

import BattleCore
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
        /// The appraisal's speech ("Overall, your …"), before the IV bars.
        case appraisalSpeech = "appraisal"
        /// The appraisal's Attack / Defense / HP bar card.
        case appraisalBars = "appraisal's IV bars"
        /// The details screen's menu (Favorite, Appraise, Transfer, …).
        case pokemonMenu = "Pokémon menu"
        /// "Are you sure you want to transfer …?" with YES and NO.
        case transferPrompt = "transfer confirmation"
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
    /// SHOW EVOLUTIONARY LINE toggle (the "(127)" count sits further up). Some
    /// lists show neither the toggle nor a trades-remaining counter, so the
    /// top row of CP labels stands in for it; failing both, the "Search"
    /// placeholder.
    ///
    /// OCR can split that row into pieces — the back chevron to the field's
    /// left reads as its own "<" line, the clear button as another — so the
    /// returned line's text joins every piece on the row, left to right, and
    /// its box is the piece with the most letters (the field itself: tapping
    /// the chevron would leave the list).
    var searchField: OCRLine? {
        // Some lists show "SPECIAL TRADES REMAINING: n" there instead of the toggle.
        // The top CP row sits about a quarter down; a lower first cell means
        // the top row went unread, and the line above it would be a name.
        let topCell = pokemonCells.first.flatMap { $0.box.minY < 0.35 ? $0 : nil }
        guard let anchor = line(containing: "EVOLUTIONARY") ?? line(containing: "TRADES REMAINING") ?? topCell else {
            return line(containing: "SEARCH")
        }
        guard let lowest = lines
            .filter({ $0.box.maxY <= anchor.box.minY + 0.01 && anchor.box.minY - $0.box.maxY < 0.1 })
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
        if line(exactly: "YES") != nil && contains("TRANSFER") { return .transferPrompt }
        if contains("ARE YOU SURE") && line(exactly: "YES") != nil { return .tradeWarning }
        if line(exactly: "CONFIRM") != nil { return .confirm }
        if line(exactly: "NEXT") != nil { return .next }
        if line(exactly: "OK") != nil || line(exactly: "OKAY") != nil { return .dialog }
        // These overlay the details screen, whose captions can still be read
        // through them, so they come before it.
        if line(exactly: "TRANSFER") != nil { return .pokemonMenu }
        // Whole lines, so a move like "New Attack" on the details doesn't count.
        if line(exactly: "ATTACK") != nil && line(exactly: "DEFENSE") != nil { return .appraisalBars }
        if contains("OVERALL") { return .appraisalSpeech }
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
    case sameWindow
    case screenNotFound(device: String)
    case notOnProfile(device: String, saw: String)
    case unexpectedScreen(device: String, expected: String, saw: String)
    case gameMessage(device: String, text: String)
    case specialTrade(device: String, text: String)
    case unknownTradeWarning(device: String, items: [String])
    case buttonNotFound(device: String, label: String)
    case searchNotTyped(device: String, search: String, saw: String)
    case transferFlagged(device: String, flag: String, text: String)
    case couldNotRecover(device: String, after: String, saw: String)

    /// Whether the run can get both phones back to the profile and try the
    /// trade again. Never after a rule the user set to stop on (a Special
    /// Trade, an unknown trade warning, a transfer prompt that flags something).
    var isRecoverable: Bool {
        switch self {
        case .unexpectedScreen, .buttonNotFound, .gameMessage, .searchNotTyped: true
        default: false
        }
    }

    var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            "Screen Recording permission is required to read the phones' screens. Grant access in System Settings, then try again."
        case .missingSearch(let device):
            "Enter what to search for on \(device)."
        case .windowNotFound(let device):
            device.hasPrefix(ScreenScanner.CaptureSource.deviceHub.rawValue)
                ? "\(device)'s window wasn't found. Open Device Hub's View Screen for the phone, then try again."
                : "iPhone Mirroring window not found. Open iPhone Mirroring, then try again."
        case .sameWindow:
            "Both phones are set to the same window. Pick a different window for each."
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
        case .transferFlagged(let device, let flag, let text):
            "\(device): the transfer prompt mentions \(flag), so it was cancelled. \(text)"
        case .couldNotRecover(let device, let after, let saw):
            "\(device) couldn't get back to the friend's profile after: \(after) On screen: \(saw)"
        }
    }
}

// MARK: - Shared input

/// The one cursor and keyboard both phones' windows share. Screenshots and OCR
/// run on both phones at once, but taps and typing take turns through here, and
/// the window last brought to the front is remembered so a phone tapped twice
/// in a row isn't raised again.
@MainActor
final class TradeInputLock {
    /// The phone whose window was last raised and made main.
    var focused: ScreenScanner.CaptureTarget?
    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    /// Runs `body` once nothing else holds the input, first come first served.
    func run(_ body: @MainActor () async throws -> Void) async throws {
        if busy {
            // `busy` stays set: the holder hands the input straight to the next waiter.
            await withCheckedContinuation { waiters.append($0) }
        } else {
            busy = true
        }
        defer {
            if waiters.isEmpty { busy = false } else { waiters.removeFirst().resume() }
        }
        try await body()
    }
}

// MARK: - One phone

/// One phone and the window that shows it: its own scanner (capture and input
/// target) and its own measurement of where the screen sits in the window.
@MainActor
final class TradeDevice {
    let target: ScreenScanner.CaptureTarget
    var source: ScreenScanner.CaptureSource { target.source }
    let search: String
    /// After each trade, appraise the Pokémon received and transfer it when
    /// it ranks worse than the keep ranks in every league.
    let checksAndTransfers: Bool
    private let scanner = ScreenScanner()
    private let cropper: ScreenCropper
    private let input: TradeInputLock
    /// Where the phone's screen sat in the window at the last capture, as
    /// fractions of the window — for fixed-position taps without a fresh read.
    private var screenRect: CGRect?

    var name: String { target.name }

    /// The app that owns this phone's window.
    private var bundleIdentifier: String {
        source == .deviceHub ? "com.apple.dt.Devices" : "com.apple.ScreenContinuity"
    }

    init(target: ScreenScanner.CaptureTarget, search: String, checksAndTransfers: Bool, input: TradeInputLock) async {
        self.target = target
        self.search = search
        self.checksAndTransfers = checksAndTransfers
        self.input = input
        cropper = ScreenCropper(style: target.source == .deviceHub ? .deviceFrame : .uniformBezel)
        await scanner.use(target)
    }

    /// Reads this phone's appraisals; kept for the whole run so its species
    /// name table is built once.
    let scan = ScanModel()

    /// Looks up the window once for the whole run, so each tap skips the
    /// window lookups `tapMirroring` repeats (see `beginInputSession`).
    func beginInput() async throws {
        try await windowCall { try await self.scanner.beginInputSession() }
    }

    func endInput() async {
        await scanner.endInputSession()
    }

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
        screenRect = fraction
        return (screen, fraction)
    }

    /// Taps a point given as fractions of the phone's screen.
    func tap(_ point: CGPoint, on screen: TradeScreen) async throws {
        try await tap(windowPoint: screen.windowPoint(point))
    }

    /// Taps a fixed point (fractions of the phone's screen), placed by the
    /// last capture — no fresh read needed.
    func tap(_ point: CGPoint) async throws {
        guard let rect = screenRect else { throw AutoTraderError.screenNotFound(device: name) }
        try await tap(windowPoint: CGPoint(x: rect.minX + point.x * rect.width, y: rect.minY + point.y * rect.height))
    }

    private func tap(windowPoint target: CGPoint) async throws {
        // Quick clicks are measured on Mirroring only; Device Hub keeps the standard ones.
        let speed: ScreenScanner.ClickSpeed = source == .iPhoneMirroring ? .quick : .standard
        try await withInput {
            _ = try await self.scanner.tapInSession(x: target.x, y: target.y, speed: speed)
        }
    }

    func type(_ text: String) async throws {
        try await withInput { try await self.scanner.typeInMirroring(text) }
    }

    func pressReturn() async throws {
        try await withInput { try await self.scanner.pressReturnInMirroring() }
    }

    /// Runs one tap or keystroke burst with the input to itself. The window is
    /// brought to the front first unless it was the last one raised and its
    /// app is still frontmost — usually the other phone's window was.
    private func withInput(_ body: @escaping @MainActor () async throws -> Void) async throws {
        try await windowCall {
            try await self.input.run {
                if self.input.focused != self.target
                    || NSWorkspace.shared.frontmostApplication?.bundleIdentifier != self.bundleIdentifier {
                    self.input.focused = nil
                    try await self.scanner.focusMirroringWindow()
                    self.input.focused = self.target
                }
                try await body()
            }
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
    }

    /// The two phones' windows. The settings below named for iPhone Mirroring go
    /// with the first, those for Device Hub with the second (as they were saved
    /// before either could be any window).
    var firstWindow = ScreenScanner.CaptureTarget.iPhoneMirroring
    var secondWindow = ScreenScanner.CaptureTarget.deviceHub

    /// What the first phone types into its Pokémon list's search.
    var mirroringSearch: String {
        didSet { UserDefaults.standard.set(mirroringSearch, forKey: DefaultsKey.mirroringSearch) }
    }
    /// What the second phone types into its Pokémon list's search.
    var deviceHubSearch: String {
        didSet { UserDefaults.standard.set(deviceHubSearch, forKey: DefaultsKey.deviceHubSearch) }
    }
    /// Stop after this many trades; 0 means until a search comes back empty.
    var maxTrades: Int {
        didSet { UserDefaults.standard.set(maxTrades, forKey: DefaultsKey.maxTrades) }
    }

    /// Check & transfer on the first phone (see `TradeDevice.checksAndTransfers`).
    var mirroringChecks: Bool {
        didSet { UserDefaults.standard.set(mirroringChecks, forKey: DefaultsKey.mirroringChecks) }
    }
    /// Check & transfer on the second phone.
    var deviceHubChecks: Bool {
        didSet { UserDefaults.standard.set(deviceHubChecks, forKey: DefaultsKey.deviceHubChecks) }
    }

    /// A received Pokémon is kept when it (or a later evolution) meets these
    /// in some league — the same rank + CP criteria Beta Scan's auto-advance
    /// pauses on.
    let keepCriteria = LeagueCriteriaSettings.shared

    init() {
        mirroringSearch = UserDefaults.standard.string(forKey: DefaultsKey.mirroringSearch) ?? ""
        deviceHubSearch = UserDefaults.standard.string(forKey: DefaultsKey.deviceHubSearch) ?? ""
        maxTrades = UserDefaults.standard.integer(forKey: DefaultsKey.maxTrades)
        mirroringChecks = UserDefaults.standard.bool(forKey: DefaultsKey.mirroringChecks)
        deviceHubChecks = UserDefaults.standard.bool(forKey: DefaultsKey.deviceHubChecks)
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
        guard firstWindow != secondWindow else { throw AutoTraderError.sameWindow }
        guard !mirroring.isEmpty else { throw AutoTraderError.missingSearch(device: firstWindow.name) }
        guard !deviceHub.isEmpty else { throw AutoTraderError.missingSearch(device: secondWindow.name) }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw AutoTraderError.screenRecordingDenied
        }
        let input = TradeInputLock()
        devices = [
            await TradeDevice(target: firstWindow, search: mirroring, checksAndTransfers: mirroringChecks, input: input),
            await TradeDevice(target: secondWindow, search: deviceHub, checksAndTransfers: deviceHubChecks, input: input),
        ]
        guard await devices[0].hasAccessibilityAccess() else {
            throw BetaScanError.accessibilityDenied
        }
        for device in devices { try await device.beginInput() }
        defer {
            let devices = devices
            Task { for device in devices { await device.endInput() } }
        }

        step("Checking both phones are on a friend's profile")
        let starts = PerDeviceResults<TradeScreen>()
        try await onEachDevice { index, device in
            let screen = try await device.read()
            guard screen.kind == .profile else {
                self.saveDebugImage(screen.image, named: "autotrader-\(device.source)-start.png")
                throw AutoTraderError.notOnProfile(device: device.name, saw: screen.summary)
            }
            starts.values[index] = screen
        }
        var profiles = starts.ordered(devices.count)

        var failuresInARow = 0
        while maxTrades == 0 || tradesDone < maxTrades {
            try Task.checkCancellation()
            do {
                switch try await tradeOnce(from: profiles) {
                case .searchEmpty(let emptyDevice):
                    return "No Pokémon left matching \"\(emptyDevice.search)\" on \(emptyDevice.name). Made \(tradesDone) trade\(tradesDone == 1 ? "" : "s")."
                case .traded(let next):
                    profiles = next
                }
            } catch let error as AutoTraderError where error.isRecoverable && failuresInARow < Self.maxFailuresInARow {
                // Something unexpected came up: get both phones back to the
                // profile and go again, rather than stopping the run.
                failuresInARow += 1
                let reason = error.errorDescription ?? "\(error)"
                append("Trade \(tradesDone + 1) went wrong (\(failuresInARow) of \(Self.maxFailuresInARow) in a row): \(reason)")
                profiles = try await recover(after: reason)
                continue
            }
            failuresInARow = 0
            tradesDone += 1
            append("Trade \(tradesDone) done")
        }
        return "Made \(tradesDone) trade\(tradesDone == 1 ? "" : "s"), the set limit."
    }

    /// How many trades in a row may go wrong (and be recovered from) before
    /// the run stops: the same thing failing again needs a person.
    private static let maxFailuresInARow = 3

    /// Brings both phones back to the friend's profile after a trade went
    /// wrong, tapping back through the Pokémon's details, an appraisal or menu
    /// left open, a transfer prompt (NO) or a game message (OK). A phone still
    /// inside the trade (list, NEXT, CONFIRM) is waited on: the game ends a
    /// trade the other phone left, and its message is then answered.
    private func recover(after reason: String) async throws -> [TradeScreen] {
        step("Getting both phones back to the friend's profile")
        let profiles = PerDeviceResults<TradeScreen>()
        try await onEachDevice { index, device in
            do {
                profiles.values[index] = try await self.returnToProfile(on: device, within: .seconds(45))
            } catch AutoTraderError.unexpectedScreen(_, _, let saw) {
                throw AutoTraderError.couldNotRecover(device: device.name, after: reason, saw: saw)
            }
        }
        return profiles.ordered(devices.count)
    }

    private enum TradeOutcome {
        /// Both phones are back on the friend's profile, shown here in device order.
        case traded([TradeScreen])
        /// This phone's search came back empty; no trade was made.
        case searchEmpty(TradeDevice)
    }

    /// Runs `body` on every phone at once. The phones' screenshots and OCR
    /// overlap, and while one waits for its screen to change the other can be
    /// tapped; the taps themselves take turns (`TradeInputLock`). The first
    /// error stops every phone. Results go into a `PerDeviceResults` (a generic
    /// `body` here trips the compiler's region-based isolation checker).
    private func onEachDevice(
        _ body: @escaping @Sendable @MainActor (Int, TradeDevice) async throws -> Void
    ) async throws {
        let devices = devices
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in devices.indices {
                let device = devices[index]
                group.addTask { try await body(index, device) }
            }
            // Throws the first error; leaving the group then cancels the other phone.
            try await group.waitForAll()
        }
    }

    /// Where `onEachDevice`'s phones leave their results.
    @MainActor
    private final class PerDeviceResults<T> {
        var values: [Int: T] = [:]

        /// The results in device order, for `count` devices.
        func ordered(_ count: Int) -> [T] {
            (0..<count).compactMap { values[$0] }
        }
    }

    /// Makes one trade, starting with both phones on the friend's profile
    /// (`profiles`, in device order).
    private func tradeOnce(from profiles: [TradeScreen]) async throws -> TradeOutcome {
        let number = tradesDone + 1

        step("Trade \(number): opening the trade on both phones")
        // Back to back: a local trade connects only when both phones open it together.
        for (device, screen) in zip(devices, profiles) {
            guard let button = screen.tradeButton else {
                throw AutoTraderError.buttonNotFound(device: device.name, label: "TRADE button")
            }
            try await device.tap(button.center, on: screen)
        }

        step("Trade \(number): connecting and searching")
        let firsts = PerDeviceResults<OCRLine?>()
        try await onEachDevice { index, device in
            firsts.values[index] = try await self.connectAndSearch(on: device)
        }
        // Nothing is picked until both searches found something, so an empty
        // search on one phone doesn't leave the other with a Pokémon offered.
        var picks: [OCRLine] = []
        for (device, first) in zip(devices, firsts.ordered(devices.count)) {
            guard let first else { return .searchEmpty(device) }
            picks.append(first)
        }

        step("Trade \(number): picking, confirming and waiting out the trade")
        let next = PerDeviceResults<TradeScreen>()
        try await onEachDevice { index, device in
            next.values[index] = try await self.finishTrade(on: device, picking: picks[index])
        }
        return .traded(next.ordered(devices.count))
    }

    /// From the TRADE tap to the searched list: waits for the trade to connect,
    /// types the search and returns the first match (nil when nothing matches).
    private func connectAndSearch(on device: TradeDevice) async throws -> OCRLine? {
        var lastTradeTap = ContinuousClock.now
        _ = try await waitFor(.pokemonList, on: device, within: .seconds(30)) { screen in
            let now = ContinuousClock.now
            // A local/remote choice may come up after TRADE; pick local (at most
            // every 2 s). A TRADE tap that didn't register leaves the phone on
            // the profile, so that's tapped again after 3 s.
            if let local = screen.line(containing: "LOCAL TRADE"), now - lastTradeTap >= .seconds(2) {
                self.append("\(device.name): choosing Local Trade")
                try await device.tap(local.center, on: screen)
                lastTradeTap = now
            } else if screen.kind == .profile, let button = screen.tradeButton, now - lastTradeTap >= .seconds(3) {
                self.append("\(device.name): still on the profile — tapping TRADE again")
                try await device.tap(button.center, on: screen)
                lastTradeTap = now
            }
        }
        try await enterSearch(on: device)
        do {
            return try await firstResult(on: device)
        } catch AutoTraderError.searchNotTyped {
            // Usually a keystroke typed before the keyboard was up; type it again.
            append("\(device.name): the search didn't take — typing it again")
            try await enterSearch(on: device)
            return try await firstResult(on: device)
        }
    }

    /// From the searched list back to the profile: picks `first`, taps NEXT and
    /// CONFIRM, waits out the trade, checks (and maybe transfers) the Pokémon
    /// received and closes it. Returns the profile screen it ends on.
    private func finishTrade(on device: TradeDevice, picking first: OCRLine) async throws -> TradeScreen {
        try await device.tap(Self.pickPoint(for: first))

        var lastWarningTap: ContinuousClock.Instant?
        let acceptWarning: (TradeScreen) async throws -> Void = { screen in
            guard screen.kind == .tradeWarning else { return }
            let now = ContinuousClock.now
            if let last = lastWarningTap, now - last < .seconds(2) { return }
            try await self.acceptTradeWarning(on: device, screen: screen)
            lastWarningTap = now
        }
        // A tap on the list sometimes doesn't register; if the phone is still
        // on the list a while after its tap, tap its first match again.
        var lastPickTap = ContinuousClock.now
        var pickRetries = 0
        let next = try await waitFor(.next, on: device, within: .seconds(20)) { screen in
            try await acceptWarning(screen)
            guard screen.kind == .pokemonList, let cell = screen.pokemonCells.first,
                  ContinuousClock.now - lastPickTap >= .seconds(2), pickRetries < Self.maxPickRetries else { return }
            pickRetries += 1
            self.append("\(device.name): still on the list — tapping the first match again (retry \(pickRetries))")
            try await device.tap(Self.pickPoint(for: cell), on: screen)
            lastPickTap = .now
        }
        guard let nextButton = next.line(exactly: "NEXT") else {
            throw AutoTraderError.buttonNotFound(device: device.name, label: "NEXT button")
        }
        try await device.tap(nextButton.center, on: next)

        step("\(device.name): confirming")
        var lastNextTap = ContinuousClock.now
        let confirm = try await waitFor(.confirm, on: device, within: .seconds(30)) { screen in
            try await acceptWarning(screen)
            // NEXT only moves this phone on to its CONFIRM screen, so a missed tap is safe to repeat.
            guard screen.kind == .next, let button = screen.line(exactly: "NEXT"),
                  ContinuousClock.now - lastNextTap >= .seconds(2) else { return }
            self.append("\(device.name): still on NEXT — tapping it again")
            try await device.tap(button.center, on: screen)
            lastNextTap = .now
        }
        guard let confirmButton = confirm.line(exactly: "CONFIRM") else {
            throw AutoTraderError.buttonNotFound(device: device.name, label: "CONFIRM button")
        }
        try await device.tap(confirmButton.center, on: confirm)

        step("\(device.name): waiting out the trade")
        // Only once CONFIRM is tapped does the game say whether this is a Special Trade.
        let confirmPacer = TapPacer(justTapped: true)
        let details = try await waitFor(.details, on: device, within: .seconds(90), stopsOnSpecialTrade: true) { screen in
            // A CONFIRM tap the phone missed leaves the button up; tap it again.
            guard screen.kind == .confirm, let button = screen.line(exactly: "CONFIRM"),
                  confirmPacer.allows(every: .seconds(4)) else { return }
            self.append("\(device.name): still on CONFIRM — tapping it again")
            try await device.tap(button.center, on: screen)
        }
        if device.checksAndTransfers, try await checkAndTransfer(on: device, details: details) {
            return try await waitFor(.profile, on: device, within: .seconds(15))
        }
        return try await returnToProfile(on: device, within: .seconds(15))
    }

    /// Taps back through whatever covers the friend's profile after a trade
    /// (the Pokémon's details, an appraisal or menu left open, a transfer
    /// prompt, a game message) until the profile shows.
    private func returnToProfile(on device: TradeDevice, within timeout: Duration) async throws -> TradeScreen {
        let pacer = TapPacer()
        return try await waitFor(.profile, on: device, within: timeout, stopsOnDialog: false) { screen in
            guard pacer.allows(every: .milliseconds(1500)) else { return }
            try await self.stepBack(on: device, from: screen)
        }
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
            // On as soon as the field reads empty; if it never does, carry on with the last read.
            let deadline = ContinuousClock.now + .milliseconds(1500)
            repeat {
                try await Task.sleep(for: Self.pollInterval)
                screen = try await device.read()
            } while !screen.searchFieldIsEmpty && ContinuousClock.now < deadline
            field = screen.searchField ?? field
        }
        try await device.tap(field.center, on: screen)
        // Let the keyboard come up so the first keystroke isn't lost. The other
        // phone can be tapped meanwhile: the input isn't held while waiting.
        try await Task.sleep(for: .milliseconds(450))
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
            try await Task.sleep(for: Self.pollInterval)
        } while ContinuousClock.now < deadline
        guard let last else { return nil }
        guard last.showsSearch(device.search) else {
            saveDebugImage(last.image, named: "autotrader-\(device.source)-search.png")
            let field = last.searchField.map { "search field reads \"\($0.text)\"" } ?? "search field not found"
            throw AutoTraderError.searchNotTyped(device: device.name, search: device.search, saw: "\(field); \(last.summary)")
        }
        return nil
    }

    /// The pause between reads while polling a phone. Each read (screenshot
    /// plus OCR) already takes a few hundred ms, which spaces them out.
    private static let pollInterval: Duration = .milliseconds(100)

    /// Polls one phone until it reads as `kind`. `nudge` is called on any other
    /// screen, to act on in-between screens. A game message stops the run
    /// (unless `stopsOnDialog` is off, for `nudge` to answer it), and so does a
    /// Special Trade notice when `stopsOnSpecialTrade` is set.
    private func waitFor(
        _ kind: TradeScreen.Kind, on device: TradeDevice, within timeout: Duration,
        stopsOnSpecialTrade: Bool = false,
        stopsOnDialog: Bool = true,
        nudge: ((TradeScreen) async throws -> Void)? = nil
    ) async throws -> TradeScreen {
        let deadline = ContinuousClock.now + timeout
        var last: TradeScreen?
        // During a long wait, say now and then what the phone still shows, so a
        // screen that isn't being recognized shows up in the log.
        var nextReport = ContinuousClock.now + .seconds(15)
        repeat {
            try Task.checkCancellation()
            if ContinuousClock.now >= nextReport {
                nextReport = ContinuousClock.now + .seconds(15)
                let shown = last.map { "\($0.kind?.rawValue ?? "unrecognized screen"): \($0.summary)" } ?? "nothing read yet"
                append("\(device.name): still waiting for the \(kind.rawValue); on screen: \(shown)")
            }
            let screen = try await device.read()
            if stopsOnSpecialTrade { try stopIfSpecialTrade(screen, on: device) }
            if screen.kind == kind { return screen }
            if stopsOnDialog, screen.kind == .dialog {
                saveDebugImage(screen.image, named: "autotrader-\(device.source)-message.png")
                throw AutoTraderError.gameMessage(device: device.name, text: screen.summary)
            }
            last = screen
            try await nudge?(screen)
            try await Task.sleep(for: Self.pollInterval)
        } while ContinuousClock.now < deadline
        if let last { saveDebugImage(last.image, named: "autotrader-\(device.source)-unexpected.png") }
        throw AutoTraderError.unexpectedScreen(
            device: device.name, expected: kind.rawValue, saw: last?.summary ?? "nothing readable")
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

    /// Appraises the Pokémon just received and transfers it when it meets
    /// the keep criteria in no league. Returns whether it was transferred
    /// (the details screen is gone then). Anything uncertain — the appraisal
    /// or menu not opening, the IVs not fully read, the species not matched,
    /// the IVs not reproducing the CP on screen — keeps it: a transfer can't
    /// be undone.
    ///
    /// Each step looks at what the phone shows and taps whatever moves it on
    /// (a tap the phone missed is simply made again), rather than expecting
    /// one exact screen after each tap.
    private func checkAndTransfer(on device: TradeDevice, details: TradeScreen) async throws -> Bool {
        if details.contains("LUCKY") {
            append("\(device.name): keeping it — it's lucky")
            return false
        }
        step("\(device.name): appraising the Pokémon received")
        guard try await openAppraisal(on: device) else {
            append("\(device.name): keeping it — the appraisal didn't open")
            try await returnToDetails(on: device)
            return false
        }
        let (verdict, checkID) = try await appraise(on: device)
        try await returnToDetails(on: device)

        switch verdict {
        case .keep(let reason):
            append("\(device.name): keeping it — \(reason)")
            return false
        case .transfer(let summary):
            step("\(device.name): transferring \(summary)")
            setOutcome(.transferring, for: checkID)
            let transferred: Bool
            do {
                transferred = try await transfer(on: device)
            } catch {
                setOutcome(.transferFailed, for: checkID)
                throw error
            }
            guard transferred else {
                setOutcome(.kept("the menu didn't open, so it wasn't transferred"), for: checkID)
                append("\(device.name): keeping \(summary) — the menu didn't open")
                try await returnToDetails(on: device)
                return false
            }
            setOutcome(.transferred, for: checkID)
            transfersDone += 1
            append("\(device.name): transferred \(summary)")
            return true
        }
    }

    /// Spaces out repeat taps, so a phone still animating toward the next
    /// screen isn't tapped again before it has had time to get there.
    @MainActor
    private final class TapPacer {
        private var last: ContinuousClock.Instant?

        /// `justTapped` starts the first wait now, for a tap made just before.
        init(justTapped: Bool = false) {
            if justTapped { last = .now }
        }

        /// True (and starts a new wait) when `interval` has passed since the last tap.
        func allows(every interval: Duration) -> Bool {
            let now = ContinuousClock.now
            if let last, now - last < interval { return false }
            last = now
            return true
        }
    }

    /// Gets the appraisal's IV bars on screen from the details screen.
    /// Returns false when they never show.
    private func openAppraisal(on device: TradeDevice) async throws -> Bool {
        let pacer = TapPacer()
        let deadline = ContinuousClock.now + .seconds(12)
        repeat {
            try Task.checkCancellation()
            let screen = try await device.read()
            switch screen.kind {
            case .appraisalBars:
                return true
            case .appraisalSpeech:
                if pacer.allows(every: .milliseconds(1200)) { try await device.tap(Self.appraisalTap, on: screen) }
            case .details:
                if pacer.allows(every: .seconds(2)) { try await device.tap(Self.appraiseButton, on: screen) }
            case .pokemonMenu:
                // The menu has an APPRAISE item; otherwise close it.
                if pacer.allows(every: .milliseconds(1500)) {
                    if let appraise = screen.line(exactly: "APPRAISE") {
                        try await device.tap(appraise.center, on: screen)
                    } else {
                        try await device.tap(Self.menuButton, on: screen)
                    }
                }
            case .transferPrompt:
                if pacer.allows(every: .milliseconds(1500)), let no = screen.line(exactly: "NO") {
                    try await device.tap(no.center, on: screen)
                }
            case .dialog:
                throw AutoTraderError.gameMessage(device: device.name, text: screen.summary)
            default:
                // Most likely the speech, not read: tap on, as a person would.
                if pacer.allows(every: .milliseconds(2500)) { try await device.tap(Self.appraisalTap, on: screen) }
            }
            try await Task.sleep(for: Self.pollInterval)
        } while ContinuousClock.now < deadline
        return false
    }

    /// Closes whatever is over the details screen (the appraisal, the menu, a
    /// transfer prompt) and returns once the details screen shows.
    @discardableResult
    private func returnToDetails(on device: TradeDevice) async throws -> TradeScreen {
        let pacer = TapPacer()
        return try await waitFor(.details, on: device, within: .seconds(12)) { screen in
            guard screen.kind != .profile, pacer.allows(every: .milliseconds(1500)) else { return }
            try await self.stepBack(on: device, from: screen)
        }
    }

    /// One tap back toward the details screen and from there the profile,
    /// from whichever overlay the phone shows after a trade. Taps nothing on
    /// any other screen.
    private func stepBack(on device: TradeDevice, from screen: TradeScreen) async throws {
        switch screen.kind {
        case .details:
            try await device.tap(Self.closeButton, on: screen)
        case .appraisalBars, .appraisalSpeech:
            try await device.tap(Self.appraisalTap, on: screen)
        case .pokemonMenu:
            // The menu button turns into the menu's close button.
            try await device.tap(Self.menuButton, on: screen)
        case .transferPrompt:
            if let no = screen.line(exactly: "NO") { try await device.tap(no.center, on: screen) }
        case .dialog:
            if let ok = screen.line(exactly: "OK") ?? screen.line(exactly: "OKAY") {
                try await device.tap(ok.center, on: screen)
            }
        default:
            break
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
        let criteria = keepCriteria.criteria
        // Best rank per league across the family, for the list; `keeps` when
        // any family member meets the league's criteria.
        record.ranks = LeagueCriteriaSettings.leagues.compactMap { league in
            scan.bestRankHit(store: store, qualifying: { candidate, _ in candidate == league }).map {
                let keeps = scan.bestRankHit(store: store, qualifying: { candidate, result in
                    candidate == league && criteria[league]?.matches(result) == true
                }) != nil
                return CheckRecord.LeagueRank(league: league, rank: $0.rank, speciesName: $0.speciesName, keeps: keeps)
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
            criteria[league]?.matches(result) ?? false
        }) {
            return .keep("\(name) CP \(cp): rank \(hit.rank) in \(hit.league.title) League as \(hit.speciesName)")
        }
        return .transfer("\(name) CP \(cp)")
    }

    /// Menu → TRANSFER → YES, from the details screen. Returns false, with
    /// nothing transferred, when the menu never opens.
    private func transfer(on device: TradeDevice) async throws -> Bool {
        let pacer = TapPacer()
        var menuTaps = 0
        var yesTaps = 0
        var lastPrompt: TradeScreen?
        let deadline = ContinuousClock.now + .seconds(20)
        repeat {
            try Task.checkCancellation()
            let screen = try await device.read()
            switch screen.kind {
            case .profile where yesTaps > 0:
                return true
            case .details where yesTaps == 0:
                guard menuTaps < Self.maxMenuTaps else { return false }
                if pacer.allows(every: .seconds(2)) {
                    menuTaps += 1
                    if menuTaps > 1 { append("\(device.name): menu didn't open — tapping it again") }
                    try await device.tap(Self.menuButton, on: screen)
                }
            case .pokemonMenu where yesTaps == 0:
                if pacer.allows(every: .milliseconds(1500)), let transfer = screen.line(exactly: "TRANSFER") {
                    try await device.tap(transfer.center, on: screen)
                }
            case .transferPrompt:
                // A transfer prompt that warns about something special is left for a person.
                if let flagged = ["LUCKY", "SHINY", "LEGENDARY", "MYTHICAL", "SPECIAL", "PURIFIED"].first(where: { screen.contains($0) }) {
                    if let no = screen.line(exactly: "NO") { try await device.tap(no.center, on: screen) }
                    saveDebugImage(screen.image, named: "autotrader-\(device.source)-transfer.png")
                    throw AutoTraderError.transferFlagged(device: device.name, flag: flagged.lowercased(), text: screen.summary)
                }
                // The game can ask more than once (e.g. "…transfer this Dynamax
                // Pokémon?" after the first YES); each prompt gets a YES, and a
                // YES the phone missed is tapped again.
                guard pacer.allows(every: .milliseconds(1500)), let yes = screen.line(exactly: "YES") else { break }
                guard yesTaps < Self.maxTransferYes else {
                    throw AutoTraderError.unexpectedScreen(
                        device: device.name, expected: "the transfer to finish", saw: screen.summary)
                }
                if let lastPrompt, lastPrompt.texts != screen.texts {
                    append("\(device.name): confirming again (\(screen.summary))")
                }
                yesTaps += 1
                lastPrompt = screen
                try await device.tap(yes.center, on: screen)
            case .appraisalBars, .appraisalSpeech:
                if pacer.allows(every: .milliseconds(1500)) { try await device.tap(Self.appraisalTap, on: screen) }
            case .dialog:
                throw AutoTraderError.gameMessage(device: device.name, text: screen.summary)
            default:
                // Animating between screens; look again.
                break
            }
            try await Task.sleep(for: Self.pollInterval)
        } while ContinuousClock.now < deadline
        guard yesTaps > 0 else { return false }
        throw AutoTraderError.unexpectedScreen(
            device: device.name, expected: "the transfer to finish", saw: lastPrompt?.summary ?? "nothing readable")
    }

    /// How many times the menu button is tapped before giving up on a transfer.
    private static let maxMenuTaps = 4
    /// Up to how many YES taps a transfer gets (chained prompts plus missed taps).
    private static let maxTransferYes = 5

    /// Writes a frame to the temp folder so a misread can be inspected.
    private func saveDebugImage(_ image: CGImage, named name: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { append("Saved a screenshot to \(url.path)") }
    }
}

#endif
