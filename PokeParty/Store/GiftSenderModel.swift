//
//  GiftSenderModel.swift
//  PokeParty
//
//  Gift Sender: drives Pokémon GO through iPhone Mirroring to send a gift to
//  every friend who can receive one. It works the way a person would —
//  screenshot the mirroring window, OCR it, tap or swipe, wait, look again —
//  so every tap target is anchored on text Vision read off the screen
//  wherever possible, and on a fixed fraction of the window only for
//  icon-only buttons (the sort button and the round X).
//
//  The run, in order:
//   1. On the Friends list, open the sort menu and make sure "Can receive a
//      gift" is selected with the arrow pointing down. (The list's own sort
//      button is icon-only, so the menu — where the option names are text
//      and the direction arrow sits beside the selected one — is where the
//      state is read; it costs one extra tap.)
//   2. Fling the list to the top and open the first friend under ADD FRIEND.
//   3. For each friend: if they sent us a gift, dismiss that screen with X
//      (first draft — gifts aren't opened yet); tap SEND GIFT, pick the
//      top-left gift, tap SEND, wait for the profile to come back, then
//      swipe right-to-left to the next friend.
//   4. Stop when a friend has already received a gift today, when we're out
//      of gifts, or when the user presses Stop.
//
//  Synthesized input into another app isn't allowed in App Store builds, so
//  like Beta Scan this is compiled only when BETA_SCAN is defined.
//

#if os(macOS) && BETA_SCAN

import AppKit
import CoreGraphics
import Foundation
@preconcurrency import Vision

// MARK: - Screen reading

/// One line of text OCR'd off a mirroring-window frame.
nonisolated struct OCRLine: Sendable, Equatable {
    var text: String
    /// Bounding box as fractions of the frame, top-left origin — the same
    /// space `ScreenScanner.tapMirroring` takes its point in.
    var box: CGRect

    var center: CGPoint { CGPoint(x: box.midX, y: box.midY) }
    var normalized: String { text.uppercased().trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Which way the sort menu's direction arrow points.
nonisolated enum SortArrow: String, Sendable {
    case up, down
}

/// What `readArrow` measured: kept whole so the run log can show the raw
/// numbers when the direction comes out wrong on some display.
nonisolated struct ArrowReading: Sendable {
    var direction: SortArrow?
    var brightPixels: Int
    /// Vertical center of mass of the bright pixels relative to their
    /// extent: positive = heavier toward the bottom (arrowhead down).
    var bias: Double
}

extension ScreenScanner {
    /// OCRs the whole frame and returns each line with its box converted
    /// from Vision's bottom-left-origin space to top-left-origin fractions.
    func readScreenText(in image: CGImage) async throws -> [OCRLine] {
        let observations = try await recognizeText(in: image)
        return observations.compactMap { observation in
            guard let text = observation.topCandidates(1).first?.string else { return nil }
            let b = observation.boundingBox
            return OCRLine(text: text, box: CGRect(x: b.minX, y: 1 - b.maxY, width: b.width, height: b.height))
        }
    }

    /// Looks for a light-on-dark arrow glyph inside `region` (fractions of
    /// the frame, top-left origin). The arrowhead has more ink than the
    /// shaft, so the bright pixels' center of mass sits toward the head:
    /// below the middle for ↓, above for ↑. Returns no direction when there
    /// isn't enough ink to be an arrow or the mass is too balanced to call.
    func readArrow(in image: CGImage, region: CGRect) -> ArrowReading {
        let pixelRect = CGRect(
            x: region.minX * CGFloat(image.width), y: region.minY * CGFloat(image.height),
            width: region.width * CGFloat(image.width), height: region.height * CGFloat(image.height)
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !pixelRect.isEmpty, let crop = image.cropping(to: pixelRect),
              let sampler = PixelSampler(image: crop) else {
            return ArrowReading(direction: nil, brightPixels: 0, bias: 0)
        }
        var count = 0
        var sumY = 0
        var minY = Int.max
        var maxY = Int.min
        for y in 0..<sampler.height {
            for x in 0..<sampler.width {
                guard let c = sampler.color(x: x, y: y) else { continue }
                // The menu/button background is a mid teal (luma ≈ 110–130);
                // the glyphs are pale mint (luma ≈ 200+).
                let luma = 0.299 * c.r + 0.587 * c.g + 0.114 * c.b
                guard luma > 175 else { continue }
                count += 1
                sumY += y
                minY = min(minY, y)
                maxY = max(maxY, y)
            }
        }
        guard count >= 15, maxY > minY else { return ArrowReading(direction: nil, brightPixels: count, bias: 0) }
        let mean = Double(sumY) / Double(count)
        let mid = Double(minY + maxY) / 2
        let bias = (mean - mid) / Double(maxY - minY)
        let direction: SortArrow? = bias > 0.04 ? .down : (bias < -0.04 ? .up : nil)
        return ArrowReading(direction: direction, brightPixels: count, bias: bias)
    }
}

/// One captured frame plus everything OCR read off it, classified into the
/// Pokémon GO screens the gift flow passes through.
nonisolated struct ScreenRead: Sendable {
    enum Kind: String, Sendable {
        case friendsList = "Friends list"
        case sortMenu = "sort menu"
        case giftReceived = "received-gift screen"
        case profile = "friend profile"
        case giftPicker = "gift picker"
        case sendGift = "send-gift screen"
        case alreadySent = "already-sent message"
        case outOfGifts = "out-of-gifts message"
    }

    let image: CGImage
    let lines: [OCRLine]

    var texts: [String] { lines.map(\.text) }

    /// What was on screen, for log lines and error messages.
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

    /// Best-guess classification. Dialogs come first because they overlay
    /// whichever screen was underneath, whose text is still readable.
    var kind: Kind? {
        if contains("ALREADY") && contains("GIFT") { return .alreadySent }
        if isOutOfGiftsMessage { return .outOfGifts }
        if contains("CAN RECEIVE A GIFT") || contains("FRIENDSHIP LEVEL") { return .sortMenu }
        if contains("WHICH GIFT") { return .giftPicker }
        if line(exactly: "SEND") != nil || contains("ADD STICKER") { return .sendGift }
        if line(exactly: "OPEN") != nil && contains("GREETINGS FROM") { return .giftReceived }
        if contains("SEND GIFT") && (contains("TRADE") || contains("BATTLE")) { return .profile }
        if contains("ADD FRIEND") || (contains("SEARCH") && contains("INVITE")) { return .friendsList }
        return nil
    }

    /// The exact wording of the no-gifts message isn't pinned down, so this
    /// accepts the plausible phrasings; the gift picker's own "Which Gift…"
    /// prompt is excluded explicitly.
    private var isOutOfGiftsMessage: Bool {
        guard contains("GIFT"), !contains("WHICH GIFT") else { return false }
        return ["DON'T HAVE ANY", "DONT HAVE ANY", "DON’T HAVE ANY", "NO GIFTS", "NO MORE GIFTS",
                "OUT OF GIFTS", "HAVE NO GIFT", "NOT HAVE ANY GIFT", "GIFTS TO SEND"]
            .contains { contains($0) }
    }
}

// MARK: - Errors

enum GiftSenderError: LocalizedError {
    case screenRecordingDenied
    case notOnFriendsList(saw: String)
    case unexpectedScreen(expected: String, saw: String)
    case couldNotReachTop
    case sortDirectionStuck
    case noFriendFound
    case buttonNotFound(String)

    var errorDescription: String? {
        switch self {
        case .screenRecordingDenied:
            "Screen Recording permission is required to read iPhone Mirroring. Grant access in System Settings, then try again."
        case .notOnFriendsList(let saw):
            "Open the Friends list in Pokémon GO first. On screen now: \(saw)"
        case .unexpectedScreen(let expected, let saw):
            "Expected the \(expected) but didn't see it. On screen: \(saw)"
        case .couldNotReachTop:
            "Couldn't scroll the Friends list to the top."
        case .sortDirectionStuck:
            "Couldn't get the sort to \"Can receive a gift\" with the arrow pointing down. Set it by hand and start again."
        case .noFriendFound:
            "Couldn't find a friend's name under ADD FRIEND."
        case .buttonNotFound(let label):
            "Couldn't find the \(label) button on screen."
        }
    }
}

// MARK: - Model

@MainActor
@Observable
final class GiftSenderModel {
    enum Phase: Equatable {
        case idle
        case running
        case finished(String)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// The step in progress, shown above the log.
    private(set) var status = ""
    private(set) var giftsSent = 0
    private(set) var friendsVisited = 0
    private(set) var currentFriend: String?
    /// True when the last failure was the missing-Accessibility case, so the
    /// view can offer a shortcut into System Settings.
    private(set) var needsAccessibility = false

    struct LogEntry: Identifiable {
        let id = UUID()
        let date: Date
        let message: String
    }
    private(set) var log: [LogEntry] = []
    private static let maxLog = 400

    var isRunning: Bool { task != nil }

    private let scanner = ScreenScanner()
    private var task: Task<Void, Never>?

    // Icon-only targets, as fractions of the mirroring window. Measured on
    // an iPhone screenshot; the game lays these out relative to the screen
    // edges so they hold across sizes.
    /// The round sort button at the bottom right of the Friends list — and
    /// the X that closes the sort menu, which sits in the same spot.
    private static let sortButton = CGPoint(x: 0.86, y: 0.94)
    /// The round X at the bottom center of the received-gift and profile screens.
    private static let closeButton = CGPoint(x: 0.5, y: 0.94)
    /// Where the top-left gift card sits on the picker if its caption can't be read.
    private static let firstGiftFallback = CGPoint(x: 0.25, y: 0.32)
    /// The sort menu's direction arrow sits just right of the option icons.
    private static let arrowColumn = 0.915...0.975

    enum FriendOutcome {
        case sent
        case alreadySent
        case outOfGifts
    }

    // MARK: Control

    func start() {
        guard task == nil else { return }
        phase = .running
        status = "Starting"
        giftsSent = 0
        friendsVisited = 0
        currentFriend = nil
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
        var displacedPid: pid_t?
        do {
            displacedPid = try await scanner.raiseMirroringIfNeeded()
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
        } catch ScanError.windowNotFound {
            fail("iPhone Mirroring window not found. Open iPhone Mirroring with Pokémon GO's Friends list showing, then try again.")
        } catch let error as LocalizedError {
            fail(error.errorDescription ?? error.localizedDescription)
        } catch {
            fail(error.localizedDescription)
        }
        if let displacedPid {
            await scanner.bringToFront(pid: displacedPid)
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
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            throw GiftSenderError.screenRecordingDenied
        }
        guard await scanner.hasAccessibilityAccess(prompt: true) else {
            throw BetaScanError.accessibilityDenied
        }

        step("Looking for the Friends list")
        let first = try await readScreen()
        guard first.kind == .friendsList else {
            throw GiftSenderError.notOnFriendsList(saw: first.summary)
        }

        try await ensureSortMode()
        try await scrollToTop()
        try await openTopFriend()

        while true {
            try Task.checkCancellation()
            friendsVisited += 1
            switch try await processCurrentFriend() {
            case .sent:
                giftsSent += 1
                append("Sent a gift to \(currentFriend ?? "friend \(friendsVisited)") (\(giftsSent) so far)")
                try await swipeToNextFriend()
            case .alreadySent:
                return "\(currentFriend ?? "This friend") already got a gift today — everyone who could receive one has. Sent \(giftsSent)."
            case .outOfGifts:
                return "Out of gifts after sending \(giftsSent)."
            }
        }
    }

    /// Opens the sort menu, reads which option carries the direction arrow
    /// and which way it points, and taps "Can receive a gift" until that's
    /// the selected option with the arrow down. Tapping the already-selected
    /// option flips its direction, so a wrong arrow takes one more tap.
    private func ensureSortMode() async throws {
        step("Checking the sort mode")
        for attempt in 1...3 {
            try Task.checkCancellation()
            try await tap(Self.sortButton)
            let menu = try await waitFor([.sortMenu], within: .seconds(5))
            guard let target = menu.line(containing: "CAN RECEIVE A GIFT") else {
                throw GiftSenderError.buttonNotFound("CAN RECEIVE A GIFT")
            }
            let state = await readSortState(menu)
            let selectedText = state.selected?.text ?? "unknown"
            append("Sort menu: selected \(selectedText), arrow \(state.arrow.direction?.rawValue ?? "unreadable") "
                   + "(\(state.arrow.brightPixels) px, bias \(String(format: "%.2f", state.arrow.bias)))")

            if state.selected == target, state.arrow.direction == .down {
                try await tap(Self.sortButton) // the menu's X sits where the sort button was
                _ = try await waitFor([.friendsList], within: .seconds(5))
                return
            }
            append(attempt == 1 && state.selected != target
                   ? "Selecting \"Can receive a gift\""
                   : "Flipping the sort direction")
            try await tap(target.center)
            _ = try await waitFor([.friendsList], within: .seconds(5))
            try await settle(.milliseconds(500))
        }
        throw GiftSenderError.sortDirectionStuck
    }

    /// Which menu row has the direction arrow beside it, and the arrow itself.
    private func readSortState(_ menu: ScreenRead) async -> (selected: OCRLine?, arrow: ArrowReading) {
        var best: (line: OCRLine, arrow: ArrowReading)?
        for line in menu.lines where line.box.minX < Self.arrowColumn.lowerBound {
            let region = CGRect(
                x: Self.arrowColumn.lowerBound, y: line.box.midY - 0.02,
                width: Self.arrowColumn.upperBound - Self.arrowColumn.lowerBound, height: 0.04)
            let reading = await scanner.readArrow(in: menu.image, region: region)
            if reading.brightPixels >= 15, reading.brightPixels > (best?.arrow.brightPixels ?? 0) {
                best = (line, reading)
            }
        }
        return (best?.line, best?.arrow ?? ArrowReading(direction: nil, brightPixels: 0, bias: 0))
    }

    /// Flings the list downward until it stops changing with ADD FRIEND in
    /// view — i.e. it's at the top.
    private func scrollToTop() async throws {
        step("Scrolling to the top of the list")
        var previous: [String]?
        for _ in 0..<40 {
            try Task.checkCancellation()
            let screen = try await readScreen()
            guard screen.kind == .friendsList else {
                throw GiftSenderError.unexpectedScreen(expected: ScreenRead.Kind.friendsList.rawValue, saw: screen.summary)
            }
            if let previous, previous == screen.texts, screen.contains("ADD FRIEND") { return }
            previous = screen.texts
            try await scanner.swipeMirroring(
                from: CGPoint(x: 0.5, y: 0.35), to: CGPoint(x: 0.5, y: 0.85), duration: .milliseconds(120))
            try await settle(.seconds(1))
        }
        throw GiftSenderError.couldNotReachTop
    }

    /// Taps the first friend's name: the topmost text in the name column
    /// below the ADD FRIEND header.
    private func openTopFriend() async throws {
        let screen = try await readScreen()
        guard let header = screen.line(containing: "ADD FRIEND") ?? screen.line(containing: "SEARCH") else {
            throw GiftSenderError.buttonNotFound("ADD FRIEND")
        }
        let candidates = screen.lines.filter {
            $0.box.minY > header.box.maxY + 0.01 && $0.box.minX > 0.15 && $0.box.minX < 0.6
        }
        guard let name = candidates.min(by: { $0.box.minY < $1.box.minY }) else {
            throw GiftSenderError.noFriendFound
        }
        currentFriend = name.text
        step("Opening \(name.text)")
        // Tap toward the left of the line in case OCR fused the name with
        // the "Today"/"ONLINE" label at the right of the row.
        try await tap(CGPoint(x: name.box.minX + min(name.box.width, 0.25) / 2, y: name.center.y))
    }

    /// Handles one friend from whatever screen their tap/swipe landed on
    /// through to their profile showing again after a gift was sent.
    private func processCurrentFriend() async throws -> FriendOutcome {
        var screen = try await waitFor([.profile, .giftReceived], within: .seconds(10))
        if screen.kind == .giftReceived {
            append("\(senderName(on: screen) ?? "This friend") sent us a gift — leaving it unopened for now")
            try await tap(Self.closeButton)
            screen = try await waitFor([.profile], within: .seconds(10))
        }
        if let name = profileName(on: screen) { currentFriend = name }
        status = "Sending a gift to \(currentFriend ?? "friend \(friendsVisited)")"

        guard let sendGift = screen.line(containing: "SEND GIFT") else {
            throw GiftSenderError.buttonNotFound("SEND GIFT")
        }
        // The icon above the label is the roomier part of the button.
        try await tap(CGPoint(x: sendGift.center.x, y: sendGift.center.y - 0.04))

        var next = try await waitFor([.giftPicker, .sendGift, .alreadySent, .outOfGifts], within: .seconds(10))
        switch next.kind {
        case .alreadySent:
            append("Already sent a gift today: \(next.summary)")
            try await dismissDialog(next)
            return .alreadySent
        case .outOfGifts:
            append("No gifts left: \(next.summary)")
            try await dismissDialog(next)
            return .outOfGifts
        case .giftPicker:
            try await tap(firstGift(on: next))
            next = try await waitFor([.sendGift, .outOfGifts], within: .seconds(10))
            if next.kind == .outOfGifts {
                try await dismissDialog(next)
                return .outOfGifts
            }
        default:
            break
        }

        guard let send = next.line(exactly: "SEND") else {
            throw GiftSenderError.buttonNotFound("SEND")
        }
        try await tap(send.center)

        // The send animation can take a while; the profile reappears when it's done.
        let after = try await waitFor([.profile, .alreadySent, .outOfGifts], within: .seconds(25))
        switch after.kind {
        case .alreadySent:
            try await dismissDialog(after)
            return .alreadySent
        case .outOfGifts:
            try await dismissDialog(after)
            return .outOfGifts
        default:
            return .sent
        }
    }

    private func swipeToNextFriend() async throws {
        step("Next friend")
        try await scanner.swipeMirroring(
            from: CGPoint(x: 0.85, y: 0.3), to: CGPoint(x: 0.15, y: 0.3), duration: .milliseconds(200))
        try await settle(.milliseconds(600))
    }

    // MARK: Screen helpers

    /// The friend's name from the top-left label on their profile.
    private func profileName(on screen: ScreenRead) -> String? {
        screen.lines
            .filter { $0.box.minY < 0.2 && $0.box.minX < 0.3 && !$0.text.hasPrefix("&") }
            .min { $0.box.minY < $1.box.minY }?.text
    }

    /// The sender's name on a received-gift screen: the text at the
    /// postcard's lower right, below the "Greetings from" block.
    private func senderName(on screen: ScreenRead) -> String? {
        guard let greeting = screen.line(containing: "GREETINGS FROM") else { return nil }
        return screen.lines
            .filter { $0.box.minY > greeting.box.maxY && $0.box.minX > 0.5 && $0.box.minY < greeting.box.maxY + 0.2 }
            .max { $0.box.minY < $1.box.minY }?.text
    }

    /// Where to tap for the top-left gift on the picker: just above the
    /// first caption in the left column, falling back to a fixed spot.
    private func firstGift(on picker: ScreenRead) -> CGPoint {
        guard let prompt = picker.line(containing: "WHICH GIFT") else { return Self.firstGiftFallback }
        let caption = picker.lines
            .filter { $0.box.minY > prompt.box.maxY + 0.05 && $0.box.minX < 0.5 && $0.box.maxX < 0.55 }
            .min { $0.box.minY < $1.box.minY }
        guard let caption else { return Self.firstGiftFallback }
        return CGPoint(x: caption.box.midX, y: caption.box.minY - 0.08)
    }

    /// Taps the dialog's OK if it has one; otherwise leaves it for the user.
    private func dismissDialog(_ screen: ScreenRead) async throws {
        if let ok = screen.line(exactly: "OK") ?? screen.line(exactly: "OKAY") {
            try await tap(ok.center)
            try await settle(.milliseconds(500))
        }
    }

    private func readScreen() async throws -> ScreenRead {
        let image = try await scanner.captureMirroringImage()
        let lines = try await scanner.readScreenText(in: image)
        return ScreenRead(image: image, lines: lines)
    }

    /// Polls the screen until it reads as one of `kinds`.
    private func waitFor(_ kinds: Set<ScreenRead.Kind>, within timeout: Duration) async throws -> ScreenRead {
        let deadline = ContinuousClock.now + timeout
        var last: ScreenRead?
        repeat {
            try Task.checkCancellation()
            let screen = try await readScreen()
            if let kind = screen.kind, kinds.contains(kind) { return screen }
            last = screen
            try await Task.sleep(for: .milliseconds(300))
        } while ContinuousClock.now < deadline
        let expected = kinds.map(\.rawValue).sorted().joined(separator: " or ")
        throw GiftSenderError.unexpectedScreen(expected: expected, saw: last?.summary ?? "nothing readable")
    }

    private func tap(_ point: CGPoint) async throws {
        try await scanner.tapMirroring(x: point.x, y: point.y)
        try await settle(.milliseconds(350))
    }

    private func settle(_ duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

#endif
