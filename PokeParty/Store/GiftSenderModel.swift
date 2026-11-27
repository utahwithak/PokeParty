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
//   1. On the Friends list, pick a different sort (Recent) and then "Can
//      receive a gift", and confirm its arrow points down. Re-sorting puts
//      the list at the top, so no scrolling is needed. (The sort button is
//      icon-only, so the menu — where the option names are text and the
//      direction arrow sits beside the selected one — is where the state is
//      read.)
//   2. Open the first friend under ADD FRIEND.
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
import ImageIO
@preconcurrency import Vision

// MARK: - Screen reading

/// One line of text OCR'd off a frame of the phone's screen.
nonisolated struct OCRLine: Sendable, Equatable {
    var text: String
    /// Bounding box as fractions of the frame, top-left origin — the same
    /// space `ScreenScanner.tapPhoneScreen` takes its point in.
    var box: CGRect

    var center: CGPoint { CGPoint(x: box.midX, y: box.midY) }
    var normalized: String { text.uppercased().trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The Gift Sender reads and taps the phone's screen cropped out of its window
/// (`ScreenScanner.capturePhoneScreen`), but its fixed positions were measured as
/// fractions of the iPhone Mirroring window. These convert them, using Mirroring's
/// bezel: 8 pt at the sides and bottom and 38 pt on top, so the screen spans
/// x 0.022–0.978 and y 0.048–0.990 of the window (measured on Battle Recorder
/// sessions, 2026-11-20). Offsets and tolerances are left as measured.
nonisolated enum MirroringWindowFraction {
    static func screenX(_ x: Double) -> Double { (x - 0.022) / 0.956 }
    static func screenY(_ y: Double) -> Double { (y - 0.048) / 0.942 }
    static func screen(_ point: CGPoint) -> CGPoint { CGPoint(x: screenX(point.x), y: screenY(point.y)) }
}

/// Which way the sort menu's direction arrow points.
nonisolated enum SortArrow: String, Sendable {
    case up, down
}

/// One row of the sort menu as OCR found it.
nonisolated struct SortMenuOption: Sendable {
    /// The canonical label (one of `SortMenuReader.optionLabels`).
    var label: String
    /// Vertical center as a fraction of the frame height, top-left origin.
    var midY: Double
}

/// Which option the sort menu has selected, and which way its arrow points.
nonisolated struct SortMenuReading: Sendable {
    var selectedLabel: String?
    var direction: SortArrow?
    /// Measurements behind the reading, for the run log.
    var detail: String

    var isResolved: Bool { selectedLabel != nil && direction != nil }
}

/// Reads the sort menu's state from pixels. Every row has an icon in the same
/// column; only the selected row also has a direction arrow to the icon's
/// right. So the selected row is the one whose rightmost glyph sits clearly
/// further right than the others', which needs no assumption about where the
/// menu is laid out. The arrow's direction comes from its shape: the head
/// (a V) is much wider than the shaft, and sits at the bottom for ↓ and at
/// the top for ↑.
nonisolated enum SortMenuReader {
    static let optionLabels = [
        "RECENT", "AT A RAID", "ONLINE", "NAME", "NICKNAME",
        "FRIENDSHIP LEVEL", "GIFT", "CAN RECEIVE A GIFT",
    ]

    private struct Glyph {
        var x0: Int
        var x1: Int
        var y0: Int
        var y1: Int
        var ink: Int
        var threshold: Double
        var centerX: Double { Double(x0 + x1) / 2 }
    }

    static func read(image: CGImage, options: [SortMenuOption]) -> SortMenuReading {
        guard options.count >= 3, let sampler = PixelSampler(image: image) else {
            return SortMenuReading(selectedLabel: nil, direction: nil, detail: "found \(options.count) menu rows")
        }
        let glyphs: [(option: SortMenuOption, glyph: Glyph)] = options.compactMap { option in
            rightmostGlyph(sampler, midY: option.midY).map { (option, $0) }
        }
        guard glyphs.count >= 3,
              let arrowIndex = glyphs.indices.max(by: { glyphs[$0].glyph.centerX < glyphs[$1].glyph.centerX })
        else {
            return SortMenuReading(selectedLabel: nil, direction: nil, detail: "found icons on \(glyphs.count) rows")
        }
        let others = glyphs.indices.filter { $0 != arrowIndex }.map { glyphs[$0].glyph.centerX }.sorted()
        let offset = glyphs[arrowIndex].glyph.centerX - others[others.count / 2]
        guard offset > 0.03 * Double(sampler.width) else {
            return SortMenuReading(selectedLabel: nil, direction: nil, detail: "no arrow right of the icon column")
        }
        let chosen = glyphs[arrowIndex]
        let (direction, topSpan, bottomSpan) = direction(of: chosen.glyph, in: sampler)
        return SortMenuReading(
            selectedLabel: chosen.option.label, direction: direction,
            detail: "arrow beside \(chosen.option.label): head widths top \(topSpan) px, bottom \(bottomSpan) px")
    }

    /// The rightmost cluster of light pixels on a menu row, to the right of the labels.
    private static func rightmostGlyph(_ sampler: PixelSampler, midY: Double) -> Glyph? {
        let width = sampler.width
        let yLo = max(Int((midY - 0.022) * Double(sampler.height)), 0)
        let yHi = min(Int((midY + 0.022) * Double(sampler.height)), sampler.height)
        let xLo = Int(MirroringWindowFraction.screenX(0.70) * Double(width))
        guard yHi > yLo, xLo < width else { return nil }
        let bandW = width - xLo
        let bandH = yHi - yLo

        var luma = [Double](repeating: 0, count: bandW * bandH)
        for y in 0..<bandH {
            for x in 0..<bandW {
                if let c = sampler.color(x: xLo + x, y: yLo + y) {
                    luma[y * bandW + x] = 0.299 * c.r + 0.587 * c.g + 0.114 * c.b
                }
            }
        }
        // Glyphs are pale mint on a dark teal gradient whose brightness drifts
        // across the screen, so measure "light" relative to this band's median.
        let threshold = luma.sorted()[luma.count / 2] + 55

        // Merge columns of ink into runs; a gap wider than this starts a new glyph.
        let gap = max(Int(0.012 * Double(width)), 1)
        var runs: [Glyph] = []
        var lastInkColumn = Int.min / 2
        for x in 0..<bandW {
            var ink = 0
            var yMin = Int.max
            var yMax = Int.min
            for y in 0..<bandH where luma[y * bandW + x] > threshold {
                ink += 1
                yMin = min(yMin, y)
                yMax = max(yMax, y)
            }
            guard ink > 0 else { continue }
            if runs.isEmpty || x - lastInkColumn > gap {
                runs.append(Glyph(x0: xLo + x, x1: xLo + x, y0: yLo + yMin, y1: yLo + yMax, ink: ink, threshold: threshold))
            } else {
                runs[runs.count - 1].x1 = xLo + x
                runs[runs.count - 1].y0 = min(runs[runs.count - 1].y0, yLo + yMin)
                runs[runs.count - 1].y1 = max(runs[runs.count - 1].y1, yLo + yMax)
                runs[runs.count - 1].ink += ink
            }
            lastInkColumn = x
        }
        // Tiny runs are noise, not glyphs.
        return runs.last { $0.ink >= 15 }
    }

    /// The arrow's direction, plus the widest span of ink in the glyph's top and bottom thirds.
    private static func direction(of glyph: Glyph, in sampler: PixelSampler) -> (SortArrow?, Int, Int) {
        let height = glyph.y1 - glyph.y0 + 1
        guard height >= 8 else { return (nil, 0, 0) }
        func widestSpan(_ yRange: Range<Int>) -> Int {
            var widest = 0
            for y in yRange {
                var minX = Int.max
                var maxX = Int.min
                for x in glyph.x0...glyph.x1 {
                    guard let c = sampler.color(x: x, y: y),
                          0.299 * c.r + 0.587 * c.g + 0.114 * c.b > glyph.threshold else { continue }
                    minX = min(minX, x)
                    maxX = max(maxX, x)
                }
                if maxX >= minX { widest = max(widest, maxX - minX + 1) }
            }
            return widest
        }
        let third = max(Int(Double(height) * 0.35), 1)
        let top = widestSpan(glyph.y0..<(glyph.y0 + third))
        let bottom = widestSpan((glyph.y1 + 1 - third)..<(glyph.y1 + 1))
        guard top > 0, bottom > 0 else { return (nil, top, bottom) }
        if Double(bottom) >= Double(top) * 1.3 { return (.down, top, bottom) }
        if Double(top) >= Double(bottom) * 1.3 { return (.up, top, bottom) }
        return (nil, top, bottom)
    }
}

/// Whether a gift is pinned to the postcard book.
nonisolated enum PinState: String, Sendable {
    case pinned, unpinned
}

/// What the pin button's pixels showed, kept whole so the run log can print the
/// numbers when the state comes out wrong.
nonisolated struct PinReading: Sendable {
    var state: PinState?
    var yellowPercent: Double
    var greenPercent: Double

    var detail: String {
        "yellow \(Int(yellowPercent.rounded()))%, green \(Int(greenPercent.rounded()))%"
    }
}

/// Reads the round pin button beside OPEN / SEND by color. It's green when
/// the gift isn't pinned. Pinned turns something in it yellow, and the yellow
/// may be only the pin glyph rather than the whole circle, so even a small
/// amount of yellow means pinned. (The unpinned button's pixels measured
/// exactly zero yellow on real screenshots.) The unpinned glyph is white,
/// which has low saturation and counts toward neither color.
nonisolated enum PinButtonReader {
    static func read(image: CGImage, centerX: Double, centerY: Double) -> PinReading {
        guard let sampler = PixelSampler(image: image) else {
            return PinReading(state: nil, yellowPercent: 0, greenPercent: 0)
        }
        let width = Double(sampler.width)
        let height = Double(sampler.height)
        // A patch that sits fully inside the circle (radius ≈ 5% of the width, 2% of the height).
        let xRange = Int((centerX - 0.03) * width)...Int((centerX + 0.03) * width)
        let yRange = Int((centerY - 0.012) * height)...Int((centerY + 0.012) * height)
        var yellow = 0
        var green = 0
        var total = 0
        for y in yRange {
            for x in xRange {
                guard let c = sampler.color(x: x, y: y) else { continue }
                total += 1
                let (hue, saturation, value) = hsv(c)
                if value > 0.55, saturation > 0.35, (25...75).contains(hue) {
                    yellow += 1
                } else if saturation > 0.2, (95...185).contains(hue) {
                    green += 1
                }
            }
        }
        guard total > 0 else { return PinReading(state: nil, yellowPercent: 0, greenPercent: 0) }
        let yellowShare = Double(yellow) / Double(total)
        let greenShare = Double(green) / Double(total)
        let state: PinState?
        if yellowShare >= 0.01 {
            state = .pinned
        } else if greenShare > 0.25 {
            // Green and no yellow. (Anything else means the button isn't where expected.)
            state = .unpinned
        } else {
            state = nil
        }
        return PinReading(state: state, yellowPercent: yellowShare * 100, greenPercent: greenShare * 100)
    }

    /// Hue in degrees, saturation and value in 0...1, from 0...255 channels.
    static func hsv(_ c: PixelColor) -> (Double, Double, Double) {
        let r = c.r / 255, g = c.g / 255, b = c.b / 255
        let maxC = max(r, g, b), minC = min(r, g, b)
        let delta = maxC - minC
        guard maxC > 0, delta > 0 else { return (0, 0, maxC) }
        var hue: Double
        if maxC == r {
            hue = 60 * ((g - b) / delta).truncatingRemainder(dividingBy: 6)
        } else if maxC == g {
            hue = 60 * ((b - r) / delta + 2)
        } else {
            hue = 60 * ((r - g) / delta + 4)
        }
        if hue < 0 { hue += 360 }
        return (hue, delta / maxC, maxC)
    }
}

/// Finds the pink "Your friend still has an unopened Gift from you." banner on a
/// friend's profile by color. It's a transient pill that OCR can miss, and it's
/// a wide band of solid pink about 60% of the screen across, which nothing else
/// on a profile is, not an avatar, a team background, or the pink bow on gift
/// screens. Counting full-width rows of pink separates it cleanly: about 2% of
/// the frame's rows on a real banner screenshot, and none on every other screen tried.
nonisolated enum UnopenedBannerReader {
    static func isVisible(image: CGImage) -> Bool {
        guard let sampler = PixelSampler(image: image) else { return false }
        let width = Double(sampler.width)
        let height = Double(sampler.height)
        var bannerRows = 0
        let rows = MirroringWindowFraction.screenY(0.40)..<MirroringWindowFraction.screenY(0.58)
        let columns = MirroringWindowFraction.screenX(0.25)..<MirroringWindowFraction.screenX(0.75)
        for y in Int(rows.lowerBound * height)..<Int(rows.upperBound * height) {
            var pink = 0
            var total = 0
            for x in Int(columns.lowerBound * width)..<Int(columns.upperBound * width) {
                guard let c = sampler.color(x: x, y: y) else { continue }
                total += 1
                let (hue, saturation, value) = PinButtonReader.hsv(c)
                if (300...350).contains(hue), saturation > 0.28, value > 0.7 { pink += 1 }
            }
            // The banner's own text covers some of each row, so a row needn't be solid.
            if total > 0, Double(pink) / Double(total) >= 0.55 { bannerRows += 1 }
        }
        return Double(bannerRows) >= 0.01 * height
    }
}

/// Tells whether the green pill button (OPEN / SEND) is still on screen, by
/// color alone, which is much faster than OCR. A patch just left of the
/// button's label is solid green while the button shows (saturation about
/// 0.26); the mint backgrounds behind it on other screens measure 0.13 or less.
nonisolated enum PillButtonReader {
    /// `centerX`/`centerY` is the button label's center. When the frame can't
    /// be read this returns true, so the caller never acts on a guess.
    static func isVisible(image: CGImage, centerX: Double, centerY: Double) -> Bool {
        guard let sampler = PixelSampler(image: image) else { return true }
        let width = Double(sampler.width)
        let height = Double(sampler.height)
        var green = 0
        var total = 0
        for y in Int((centerY - 0.008) * height)...Int((centerY + 0.008) * height) {
            for x in Int((centerX - 0.25) * width)...Int((centerX - 0.10) * width) {
                guard let c = sampler.color(x: x, y: y) else { continue }
                total += 1
                let (hue, saturation, _) = PinButtonReader.hsv(c)
                if saturation > 0.2, (95...185).contains(hue) { green += 1 }
            }
        }
        guard total > 0 else { return true }
        return Double(green) / Double(total) > 0.6
    }
}

extension ScreenScanner {
    /// Whether the pink "unopened Gift" banner is showing on this frame.
    func isUnopenedBannerVisible(in image: CGImage) -> Bool {
        UnopenedBannerReader.isVisible(image: image)
    }

    /// Whether the pill button whose label is centered here is still showing.
    func isPillButtonVisible(in image: CGImage, centerX: Double, centerY: Double) -> Bool {
        PillButtonReader.isVisible(image: image, centerX: centerX, centerY: centerY)
    }

    /// Whether the pin button at the given spot reads as pinned or unpinned.
    func readPinState(in image: CGImage, centerX: Double, centerY: Double) -> PinReading {
        PinButtonReader.read(image: image, centerX: centerX, centerY: centerY)
    }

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

    /// Reads which sort option is selected and its arrow direction. Runs on
    /// this actor so the pixel scan stays off the main thread.
    func readSortMenu(in image: CGImage, options: [SortMenuOption]) -> SortMenuReading {
        SortMenuReader.read(image: image, options: options)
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
        case openLimit = "daily open-limit message"
        case unopenedGift = "unopened-gift message"
    }

    let image: CGImage
    let lines: [OCRLine]
    /// Set when the pink "unopened Gift" banner was found by color. OCR can
    /// miss that banner, so this is the more reliable signal.
    var unopenedBannerSeen = false

    var texts: [String] { lines.map(\.text) }

    /// What was on screen, for log lines and error messages.
    var summary: String {
        let shown = texts.prefix(8).joined(separator: " | ")
        return texts.count > 8 ? shown + " | …" : shown
    }

    /// The sort menu's option rows, matched to their canonical labels.
    var sortOptions: [SortMenuOption] {
        SortMenuReader.optionLabels.compactMap { label in
            lines.first {
                $0.box.minX > MirroringWindowFraction.screenX(0.1) && $0.box.maxX < MirroringWindowFraction.screenX(0.8)
                    && $0.normalized.hasPrefix(label)
            }
                .map { SortMenuOption(label: label, midY: $0.box.midY) }
        }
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
        // Before "already sent": an opening-limit message can say "already".
        if isOpenLimitMessage { return .openLimit }
        // A pink banner over a friend's profile ("Your friend still has an
        // unopened Gift from you.") with SEND GIFT greyed out. It sits on top of
        // an otherwise normal profile, so it has to be checked before .profile.
        if unopenedBannerSeen || contains("UNOPENED") { return .unopenedGift }
        if contains("ALREADY") && contains("GIFT") { return .alreadySent }
        if isOutOfGiftsMessage { return .outOfGifts }
        // "FRIENDSHIP LEVEL" is also a heading on every friend profile, so it
        // can't identify the menu; "CAN RECEIVE A GIFT" and "NICKNAME" only
        // appear there.
        if contains("CAN RECEIVE A GIFT") || contains("NICKNAME") { return .sortMenu }
        if contains("WHICH GIFT") { return .giftPicker }
        if line(exactly: "SEND") != nil || contains("ADD STICKER") { return .sendGift }
        if line(exactly: "OPEN") != nil && contains("GREETINGS FROM") { return .giftReceived }
        if contains("SEND GIFT") && (contains("TRADE") || contains("BATTLE")) { return .profile }
        if contains("ADD FRIEND") || (contains("SEARCH") && contains("INVITE")) { return .friendsList }
        return nil
    }

    /// The message shown when the daily cap on opening gifts is hit. Its exact
    /// wording isn't known, so this looks for a mention of gifts plus either
    /// "limit"/"maximum", or a line about *opening* (not the OPEN button
    /// itself) together with a per-day phrase. The run log prints the screen
    /// text when this fires, so the wording can be tightened later.
    private var isOpenLimitMessage: Bool {
        guard contains("GIFT"), !contains("WHICH GIFT") else { return false }
        // "Your Item Bag is full! … before opening the Gift." Opening is
        // blocked until the bag has room, which acts like a limit.
        if contains("ITEM BAG") && contains("FULL") { return true }
        if contains("LIMIT") || contains("MAXIMUM") { return true }
        let mentionsOpening = lines.contains { $0.normalized.contains("OPEN") && $0.normalized != "OPEN" }
        return mentionsOpening && ["PER DAY", "EACH DAY", "A DAY", "TODAY"].contains { contains($0) }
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
    case sortDirectionStuck
    case sortMenuUnreadable(detail: String)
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
        case .sortDirectionStuck:
            "Couldn't get the sort to \"Can receive a gift\" with the arrow pointing down. Set it by hand and start again."
        case .sortMenuUnreadable(let detail):
            "Couldn't read which way the sort arrow points (\(detail)). A screenshot of the menu was saved for diagnosis."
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

    // MARK: Options

    private enum DefaultsKey {
        static let opensGifts = "giftSender.opensGifts"
        static let pinsGifts = "giftSender.pinsGifts"
        static let openLimitDay = "giftSender.openLimitDay"
        static let skipsAnimations = "giftSender.skipsAnimations"
    }

    /// After tapping OPEN or SEND, tap the X the moment the button disappears.
    /// The action still goes through, but the animation and reward screens are skipped.
    var skipsAnimations: Bool {
        didSet { UserDefaults.standard.set(skipsAnimations, forKey: DefaultsKey.skipsAnimations) }
    }

    /// Open gifts friends sent us (when we're about to send them one) instead of just closing the screen.
    var opensGifts: Bool {
        didSet { UserDefaults.standard.set(opensGifts, forKey: DefaultsKey.opensGifts) }
    }
    /// Pin and then unpin the gift on gift screens, checking the pin's color after each tap.
    var pinsGifts: Bool {
        didSet { UserDefaults.standard.set(pinsGifts, forKey: DefaultsKey.pinsGifts) }
    }
    /// The day the game said we'd hit the daily cap on opening gifts. Saved so
    /// a restart later the same day doesn't try to open gifts again.
    private(set) var openLimitDay: Date? {
        didSet { UserDefaults.standard.set(openLimitDay, forKey: DefaultsKey.openLimitDay) }
    }
    var openLimitReached: Bool {
        openLimitDay.map(Calendar.current.isDateInToday) ?? false
    }

    init() {
        opensGifts = UserDefaults.standard.bool(forKey: DefaultsKey.opensGifts)
        pinsGifts = UserDefaults.standard.bool(forKey: DefaultsKey.pinsGifts)
        openLimitDay = UserDefaults.standard.object(forKey: DefaultsKey.openLimitDay) as? Date
        skipsAnimations = UserDefaults.standard.bool(forKey: DefaultsKey.skipsAnimations)
    }

    /// Forgets the daily limit, e.g. if it was detected by mistake.
    func clearOpenLimit() {
        openLimitDay = nil
    }

    struct LogEntry: Identifiable {
        let id = UUID()
        let date: Date
        let message: String
    }
    private(set) var log: [LogEntry] = []
    private static let maxLog = 400

    var isRunning: Bool { task != nil }

    /// Which window shows the phone: iPhone Mirroring or one of Device Hub's.
    var target = ScreenScanner.CaptureTarget.iPhoneMirroring

    private let scanner = ScreenScanner()
    private var task: Task<Void, Never>?

    // Icon-only targets, as fractions of the phone's screen (measured on an
    // iPhone screenshot as fractions of the mirroring window, see
    // `MirroringWindowFraction`); the game lays these out relative to the
    // screen edges so they hold across sizes.
    /// The round sort button at the bottom right of the Friends list — and
    /// the X that closes the sort menu, which sits in the same spot.
    private static let sortButton = MirroringWindowFraction.screen(CGPoint(x: 0.86, y: 0.94))
    /// The round X at the bottom center of the received-gift and profile screens.
    private static let closeButton = MirroringWindowFraction.screen(CGPoint(x: 0.5, y: 0.94))
    /// The pin icon's x on the received-gift and send-gift screens, just right
    /// of the OPEN / SEND button (its y is taken from that button's row).
    private static let pinButtonX = MirroringWindowFraction.screenX(0.87)
    /// Where the top-left gift card sits on the picker if its caption can't be read.
    private static let firstGiftFallback = MirroringWindowFraction.screen(CGPoint(x: 0.25, y: 0.32))

    enum FriendOutcome {
        case sent
        case alreadySent
        case outOfGifts
        /// The friend hasn't opened our last gift, so they can't receive another.
        case unopenedGift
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
            await scanner.use(target)
            displacedPid = try await scanner.raiseMirroringIfNeeded()
            // Device Hub can have several windows: the taps must land on this phone's.
            if target.source == .deviceHub { try await scanner.focusMirroringWindow() }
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
            fail(target.source == .deviceHub
                 ? "\(target.name)'s window wasn't found. Open Device Hub's View Screen for the phone with Pokémon GO's Friends list showing, then try again."
                 : "iPhone Mirroring window not found. Open iPhone Mirroring with Pokémon GO's Friends list showing, then try again.")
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
        // An Android phone is read and tapped through ADB: neither permission is needed.
        if target.source != .android {
            guard CGPreflightScreenCaptureAccess() else {
                CGRequestScreenCaptureAccess()
                throw GiftSenderError.screenRecordingDenied
            }
            guard await scanner.hasAccessibilityAccess(prompt: true) else {
                throw BetaScanError.accessibilityDenied
            }
        }

        step("Looking for the Friends list")
        let first = try await readScreen()
        guard first.kind == .friendsList else {
            throw GiftSenderError.notOnFriendsList(saw: first.summary)
        }

        try await ensureSortMode()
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
            case .unopenedGift:
                return "\(currentFriend ?? "This friend") still has an unopened gift from you — that's everyone who can receive one. Sent \(giftsSent)."
            }
        }
    }

    /// Puts the list in "Can receive a gift" order, arrow down, and at the top.
    /// Picking a different sort first and then "Can receive a gift" re-sorts
    /// the list, which scrolls it back to the top, so no scrolling is needed.
    /// The menu is then re-read to confirm the arrow points down; tapping the
    /// already-selected option flips its direction, which re-sorts again.
    private func ensureSortMode() async throws {
        step("Re-sorting the list so it starts at the top")
        let list = try await readScreen()
        let first = try await tapAndWait(from: list, for: [.sortMenu]) { _ in
            try await self.tap(Self.sortButton)
        }
        guard let other = first.line(containing: "RECENT") else {
            throw GiftSenderError.buttonNotFound("RECENT")
        }
        append("Selecting a different sort (Recent) first")
        _ = try await tapAndWait(from: first, for: [.friendsList]) { screen in
            try await self.tap((screen.line(containing: "RECENT") ?? other).center)
        }
        try await settle(.milliseconds(500))

        // `resorted` guards against the Recent tap having missed: a menu that
        // already looks right isn't proof the list was re-sorted.
        var resorted = false
        for _ in 0..<4 {
            try Task.checkCancellation()
            let list = try await readScreen()
            let menu = try await tapAndWait(from: list, for: [.sortMenu]) { _ in
                try await self.tap(Self.sortButton)
            }
            guard let target = menu.line(containing: "CAN RECEIVE A GIFT") else {
                throw GiftSenderError.buttonNotFound("CAN RECEIVE A GIFT")
            }
            let state = try await readStableSortMenu(menu)
            append("Sort menu: selected \(state.selectedLabel ?? "unknown"), "
                   + "arrow \(state.direction?.rawValue ?? "unreadable") (\(state.detail))")

            let isTarget = state.selectedLabel == "CAN RECEIVE A GIFT"
            if isTarget, state.direction == .down, resorted {
                _ = try await tapAndWait(from: menu, for: [.friendsList]) { _ in
                    try await self.tap(Self.sortButton) // the menu's X sits here too
                }
                try await settle(.milliseconds(500))
                return
            }
            append(isTarget ? "Flipping the sort direction" : "Selecting \"Can receive a gift\"")
            _ = try await tapAndWait(from: menu, for: [.friendsList]) { screen in
                try await self.tap((screen.line(containing: "CAN RECEIVE A GIFT") ?? target).center)
            }
            resorted = true
            try await settle(.milliseconds(500))
        }
        throw GiftSenderError.sortDirectionStuck
    }

    /// Reads the sort menu until two consecutive frames agree on the selected
    /// option and arrow direction. The menu animates in, so a single early
    /// frame can show half-faded icons; acting on one is how a correct sort
    /// got "fixed" into a wrong one. If the arrow never resolves, this throws
    /// rather than guessing, and saves the last frame for diagnosis.
    private func readStableSortMenu(_ first: ScreenRead) async throws -> SortMenuReading {
        var screen = first
        var previous: SortMenuReading?
        var latest = SortMenuReading(selectedLabel: nil, direction: nil, detail: "nothing read")
        for _ in 0..<8 {
            try Task.checkCancellation()
            latest = await scanner.readSortMenu(in: screen.image, options: screen.sortOptions)
            if latest.isResolved, let previous,
               previous.selectedLabel == latest.selectedLabel, previous.direction == latest.direction {
                return latest
            }
            previous = latest.isResolved ? latest : nil
            try await settle(.milliseconds(300))
            screen = try await waitFor([.sortMenu], within: .seconds(5))
        }
        saveDebugImage(screen.image, named: "pokeparty_gift_sort_menu.png")
        throw GiftSenderError.sortMenuUnreadable(detail: latest.detail)
    }

    /// Writes a frame to the temp folder so a misread can be inspected.
    private func saveDebugImage(_ image: CGImage, named name: String) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent(name)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) { append("Saved a screenshot to \(url.path)") }
    }

    /// Taps the first friend's name: the topmost text in the name column
    /// below the ADD FRIEND header.
    private func openTopFriend() async throws {
        let screen = try await readScreen()
        guard let header = screen.line(containing: "ADD FRIEND") ?? screen.line(containing: "SEARCH") else {
            throw GiftSenderError.buttonNotFound("ADD FRIEND")
        }
        let candidates = screen.lines.filter {
            $0.box.minY > header.box.maxY + 0.01
                && $0.box.minX > MirroringWindowFraction.screenX(0.15) && $0.box.minX < MirroringWindowFraction.screenX(0.6)
        }
        guard let name = candidates.min(by: { $0.box.minY < $1.box.minY }) else {
            throw GiftSenderError.noFriendFound
        }
        currentFriend = name.text
        step("Opening \(name.text)")
        // Tap toward the left of the line in case OCR fused the name with
        // the "Today"/"ONLINE" label at the right of the row.
        _ = try await tapAndWait(from: screen, for: [.profile, .giftReceived, .unopenedGift]) { _ in
            try await self.tap(CGPoint(x: name.box.minX + min(name.box.width, 0.25) / 2, y: name.center.y))
        }
    }

    /// Handles one friend from whatever screen their tap/swipe landed on
    /// through to their profile showing again after a gift was sent.
    private func processCurrentFriend() async throws -> FriendOutcome {
        var screen = try await waitFor([.profile, .giftReceived, .unopenedGift], within: .seconds(10))
        if screen.kind == .unopenedGift {
            if let name = profileName(on: screen) { currentFriend = name }
            append("\(currentFriend ?? "This friend") still has an unopened gift from you — reached the end")
            return .unopenedGift
        }
        if screen.kind == .giftReceived {
            screen = try await handleReceivedGift(on: screen)
        }
        if let name = profileName(on: screen) { currentFriend = name }
        status = "Sending a gift to \(currentFriend ?? "friend \(friendsVisited)")"

        var next = try await tapSendGiftAndWait(from: screen)
        switch next.kind {
        case .unopenedGift:
            // SEND GIFT was greyed out; tapping it only raised the banner.
            append("\(currentFriend ?? "This friend") still has an unopened gift from you — reached the end")
            return .unopenedGift
        case .alreadySent:
            append("Already sent a gift today: \(next.summary)")
            try await dismissDialog(next)
            return .alreadySent
        case .outOfGifts:
            append("No gifts left: \(next.summary)")
            try await dismissDialog(next)
            return .outOfGifts
        case .giftPicker:
            next = try await tapAndWait(from: next, for: [.sendGift, .outOfGifts]) { screen in
                try await self.tap(self.firstGift(on: screen))
            }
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
        if pinsGifts {
            try await pinGift(besideButtonAt: send.center.y)
        }
        // The send animation can take a while; retry only while the gift's SEND
        // screen is still visible, never once the animation has started.
        let after = try await tapAndWait(
            from: next, for: [.profile, .alreadySent, .outOfGifts], within: .seconds(25)
        ) { screen in
            guard let button = screen.line(exactly: "SEND") else {
                throw GiftSenderError.buttonNotFound("SEND")
            }
            try await self.tapButtonSkippingAnimationIfEnabled(button)
        }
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

    /// Re-locates SEND GIFT on each retry, since the profile may still be sliding in.
    private func tapSendGiftAndWait(from profile: ScreenRead) async throws -> ScreenRead {
        try await tapAndWait(
            from: profile, for: [.giftPicker, .sendGift, .alreadySent, .outOfGifts, .unopenedGift]
        ) { screen in
            guard let sendGift = screen.line(containing: "SEND GIFT") else {
                throw GiftSenderError.buttonNotFound("SEND GIFT")
            }
            try await self.tap(CGPoint(x: sendGift.center.x, y: sendGift.center.y - 0.04))
        }
    }

    /// A friend's gift is showing. Optionally pins it, then opens it (unless
    /// the daily cap was hit) or closes the screen, and returns the profile
    /// that follows so the send can resume.
    private func handleReceivedGift(on received: ScreenRead) async throws -> ScreenRead {
        let sender = senderName(on: received) ?? "This friend"
        if pinsGifts, let open = received.line(exactly: "OPEN") {
            try await pinGift(besideButtonAt: open.center.y)
        }

        guard opensGifts else {
            append("\(sender) sent us a gift — leaving it unopened")
            return try await closeReceivedGift()
        }
        guard !openLimitReached else {
            append("\(sender) sent us a gift — skipping it, the daily open limit was reached")
            return try await closeReceivedGift()
        }
        guard received.line(exactly: "OPEN") != nil else {
            throw GiftSenderError.buttonNotFound("OPEN")
        }

        append("\(sender) sent us a gift — opening it")
        let after = try await tapAndWait(
            from: received, for: [.profile, .openLimit], within: .seconds(30)
        ) { screen in
            guard let button = screen.line(exactly: "OPEN") else {
                throw GiftSenderError.buttonNotFound("OPEN")
            }
            try await self.tapButtonSkippingAnimationIfEnabled(button)
        }
        guard after.kind == .openLimit else { return after }

        rememberOpenLimit(from: after)
        try await dismissDialog(after)
        let back = try await waitFor([.giftReceived, .profile], within: .seconds(10))
        return back.kind == .giftReceived ? try await closeReceivedGift() : back
    }

    /// Taps the OPEN or SEND button. With "Skip animations" on, it then
    /// watches for the button to disappear (the game has taken the tap) and
    /// taps the X where it sits at that moment, which skips the animation and
    /// reward screens. Waiting for the button to go, instead of tapping the X
    /// on a timer, means the X is tapped exactly once and can't back out too far.
    /// The caller retries on a fresh screen if the button never responds.
    private func tapButtonSkippingAnimationIfEnabled(_ button: OCRLine) async throws {
        guard skipsAnimations else {
            try await tap(button.center)
            return
        }
        try await scanner.tapPhoneScreen(x: button.center.x, y: button.center.y)
        let deadline = ContinuousClock.now + .seconds(2.5)
        repeat {
            try await settle(.milliseconds(40))
            let image = try await scanner.capturePhoneScreen()
            let visible = await scanner.isPillButtonVisible(
                in: image, centerX: button.center.x, centerY: button.center.y)
            if !visible {
                try await scanner.tapPhoneScreen(x: Self.closeButton.x, y: Self.closeButton.y)
                try await settle(.milliseconds(350))
                return
            }
        } while ContinuousClock.now < deadline
    }

    /// Taps the X on the received-gift screen and waits for the profile.
    private func closeReceivedGift() async throws -> ScreenRead {
        let screen = try await waitFor([.giftReceived, .profile], within: .seconds(10))
        if screen.kind == .profile { return screen }
        return try await tapAndWait(from: screen, for: [.profile]) { _ in
            try await self.tap(Self.closeButton)
        }
    }

    private func rememberOpenLimit(from screen: ScreenRead) {
        openLimitDay = Calendar.current.startOfDay(for: .now)
        append("Gift-open limit reached (daily limit or full Item Bag) — remaining received gifts will be skipped today. Screen said: \(screen.summary)")
    }

    /// Pins the gift and then unpins it, checking the pin button after each tap
    /// (no yellow = unpinned, yellow = pinned). A tap can be lost, and when the
    /// first one was, the old blind pair of taps left the gift pinned.
    /// The pin sits right of the OPEN / SEND button, on the same row.
    private func pinGift(besideButtonAt y: Double) async throws {
        append("Pinning the gift")
        let first = try await readPinState(besideButtonAt: y)
        append("Pin button before tapping: \(first.detail)")
        guard let start = first.state else {
            // The button couldn't be read, so verification is impossible.
            append("Couldn't read the pin button — tapping it twice without checking")
            try await scanner.tapPhoneScreen(x: Self.pinButtonX, y: y)
            try await settle(.milliseconds(250))
            try await scanner.tapPhoneScreen(x: Self.pinButtonX, y: y)
            try await settle(.milliseconds(350))
            return
        }
        if start == .pinned {
            append("The gift was already pinned — unpinning it first")
            _ = try await setPin(to: .unpinned, y: y)
        }
        guard try await setPin(to: .pinned, y: y) else {
            append("Couldn't pin the gift — moving on")
            return
        }
        try await settle(.milliseconds(250))
        if try await setPin(to: .unpinned, y: y) {
            append("Pinned and unpinned")
        } else {
            append("Warning: couldn't unpin the gift, it may be left pinned")
        }
        try await settle(.milliseconds(350))
    }

    /// Taps the pin until it reads as `target`, up to 2 taps. After each tap it
    /// keeps checking for 2.5 s, so a slow response isn't mistaken for a lost
    /// tap, which would toggle it back. Two taps at most, because a retap
    /// that wasn't needed flips the pin the wrong way. Returns false if it
    /// never got there.
    private func setPin(to target: PinState, y: Double) async throws -> Bool {
        let clock = ContinuousClock()
        var lastImage: CGImage?
        for attempt in 1...2 {
            let tapped = clock.now
            try await scanner.tapPhoneScreen(x: Self.pinButtonX, y: y)
            // Measured from the tap. A tap that registers late must not be mistaken
            // for a lost one: tapping again would toggle the pin right back.
            let deadline = tapped + .milliseconds(2500)
            var last = PinReading(state: nil, yellowPercent: 0, greenPercent: 0)
            repeat {
                try await settle(.milliseconds(120))
                let image = try await scanner.capturePhoneScreen()
                lastImage = image
                last = await scanner.readPinState(in: image, centerX: Self.pinButtonX, centerY: y)
                // If the button becomes unreadable there's nothing to verify against; assume it worked.
                guard let state = last.state else {
                    append("Pin button unreadable after tap \(attempt) (\(last.detail)) — assuming it worked")
                    return true
                }
                if state == target {
                    append("Pin reads \(target.rawValue) \(Self.milliseconds(clock.now - tapped)) ms after tap \(attempt) (\(last.detail))")
                    return true
                }
            } while clock.now < deadline
            append("Pin still reads \(last.state?.rawValue ?? "unknown") 2.5 s after tap \(attempt), wanted \(target.rawValue) (\(last.detail))")
        }
        if let lastImage { saveDebugImage(lastImage, named: "pokeparty_gift_pin.png") }
        return false
    }

    private static func milliseconds(_ duration: Duration) -> Int {
        let parts = duration.components
        return Int(parts.seconds) * 1000 + Int(parts.attoseconds / 1_000_000_000_000_000)
    }

    /// Whether the pin beside the button on this row currently reads as pinned.
    private func readPinState(besideButtonAt y: Double) async throws -> PinReading {
        let image = try await scanner.capturePhoneScreen()
        return await scanner.readPinState(in: image, centerX: Self.pinButtonX, centerY: y)
    }

    private func swipeToNextFriend() async throws {
        step("Next friend")
        let previous = try await waitFor([.profile, .unopenedGift], within: .seconds(10))
        guard let previousName = profileName(on: previous) else {
            throw GiftSenderError.buttonNotFound("friend's name before swiping")
        }
        let rowY = previous.line(containing: "SEND GIFT").map { $0.center.y - 0.015 } ?? MirroringWindowFraction.screenY(0.70)
        var last = previous
        for attempt in 0..<3 {
            try Task.checkCancellation()
            // Move below the avatar on retries, without reaching the bottom X.
            let y = min(rowY + Double(attempt) * 0.06, MirroringWindowFraction.screenY(0.86))
            try await scanner.swipePhoneScreen(
                from: CGPoint(x: MirroringWindowFraction.screenX(0.85), y: y),
                to: CGPoint(x: MirroringWindowFraction.screenX(0.08), y: y),
                duration: .milliseconds(250))
            try await settle(.milliseconds(600))
            let deadline = ContinuousClock.now + .seconds(4)
            var candidate: String?
            repeat {
                last = try await readScreen()
                let name: String?
                switch last.kind {
                case .profile, .unopenedGift:
                    name = profileName(on: last)
                case .giftReceived:
                    name = senderName(on: last)
                default:
                    name = nil
                }
                // Two frames must agree, so a partially animated name isn't
                // enough to count a new friend or send another gift.
                let identity = name.map { $0.uppercased().trimmingCharacters(in: .whitespacesAndNewlines) }
                let oldIdentity = previousName.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
                if let identity, identity != oldIdentity, identity == candidate {
                    currentFriend = name
                    return
                }
                candidate = identity
                try await settle(.milliseconds(300))
            } while ContinuousClock.now < deadline
            if attempt < 2 {
                if candidate == previousName.uppercased().trimmingCharacters(in: .whitespacesAndNewlines) {
                    step(String(localized: "Still on the same friend — swiping again lower",
                                comment: "Gift sender recovery status when a swipe leaves the same friend visible."))
                } else {
                    step(String(localized: "Couldn't confirm a new friend — swiping again lower",
                                comment: "Gift sender recovery status when the friend's name can't be read after swiping."))
                }
            }
        }
        throw GiftSenderError.unexpectedScreen(
            expected: String(localized: "a different friend after swiping",
                             comment: "Expected screen in a gift sender error."),
            saw: last.summary)
    }

    // MARK: Screen helpers

    /// The friend's name from the top-left label on their profile.
    private func profileName(on screen: ScreenRead) -> String? {
        // Skip the status bar (the clock reads "8:19") and the "& Buddy" line.
        screen.lines
            .filter {
                $0.box.minY > MirroringWindowFraction.screenY(0.07) && $0.box.minY < MirroringWindowFraction.screenY(0.2)
                    && $0.box.minX < MirroringWindowFraction.screenX(0.3)
                    && !$0.text.hasPrefix("&") && $0.text.filter(\.isLetter).count >= 3
            }
            .min { $0.box.minY < $1.box.minY }?.text
    }

    /// The sender's name on a received-gift screen: the text at the
    /// postcard's lower right, below the "Greetings from" block.
    private func senderName(on screen: ScreenRead) -> String? {
        guard let greeting = screen.line(containing: "GREETINGS FROM") else { return nil }
        return screen.lines
            .filter { $0.box.minY > greeting.box.maxY && $0.box.minX > MirroringWindowFraction.screenX(0.5) && $0.box.minY < greeting.box.maxY + 0.2 }
            .max { $0.box.minY < $1.box.minY }?.text
    }

    /// Where to tap for the top-left gift on the picker: just above the
    /// first caption in the left column, falling back to a fixed spot.
    private func firstGift(on picker: ScreenRead) -> CGPoint {
        guard let prompt = picker.line(containing: "WHICH GIFT") else { return Self.firstGiftFallback }
        let caption = picker.lines
            .filter { $0.box.minY > prompt.box.maxY + 0.05
                && $0.box.minX < MirroringWindowFraction.screenX(0.5) && $0.box.maxX < MirroringWindowFraction.screenX(0.55)
            }
            .min { $0.box.minY < $1.box.minY }
        guard let caption else { return Self.firstGiftFallback }
        return CGPoint(x: caption.box.midX, y: caption.box.minY - 0.08)
    }

    /// Taps the dialog's OK if it has one; otherwise leaves it for the user.
    private func dismissDialog(_ screen: ScreenRead) async throws {
        if let ok = screen.line(exactly: "OK") ?? screen.line(exactly: "OKAY") {
            try await tap(ok.center)
            try await settle(.milliseconds(500))
        } else if screen.contains("ITEM BAG") && screen.contains("FULL") {
            // The bag-full dialog has no OK; the X at the bottom closes it.
            try await tap(Self.closeButton)
            try await settle(.milliseconds(500))
        }
    }

    private func readScreen() async throws -> ScreenRead {
        let image = try await scanner.capturePhoneScreen()
        let lines = try await scanner.readScreenText(in: image)
        var screen = ScreenRead(image: image, lines: lines)
        // The banner only ever shows over a friend's profile, so only look there.
        if screen.kind == .profile, await scanner.isUnopenedBannerVisible(in: image) {
            screen.unopenedBannerSeen = true
        }
        return screen
    }

    /// Retries a lost tap only while two fresh readings still identify the
    /// source screen. Unknown screens and animations are allowed to finish.
    /// All retries share the original deadline and are capped at three taps.
    private func tapAndWait(
        from source: ScreenRead,
        for kinds: Set<ScreenRead.Kind>,
        within timeout: Duration = .seconds(10),
        action: (ScreenRead) async throws -> Void
    ) async throws -> ScreenRead {
        let deadline = ContinuousClock.now + timeout
        try Task.checkCancellation()
        try await action(source)
        var attempts = 1
        var retryAfter = ContinuousClock.now + .seconds(3)
        var sourceFrames = 0
        var last = source
        repeat {
            try Task.checkCancellation()
            last = try await readScreen()
            if let kind = last.kind, kinds.contains(kind) { return last }
            sourceFrames = source.kind != nil && last.kind == source.kind ? sourceFrames + 1 : 0
            if sourceFrames >= 2, attempts < 3, ContinuousClock.now >= retryAfter {
                append(String(localized: "The tap didn't register — still on the previous screen, tapping again",
                              comment: "Gift sender log when retrying a missed tap."))
                try await action(last)
                attempts += 1
                sourceFrames = 0
                retryAfter = ContinuousClock.now + .seconds(3)
            }
            try await settle(.milliseconds(300))
        } while ContinuousClock.now < deadline
        throw GiftSenderError.unexpectedScreen(
            expected: kinds.map(\.rawValue).sorted().joined(separator: " or "), saw: last.summary)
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
        try await scanner.tapPhoneScreen(x: point.x, y: point.y)
        try await settle(.milliseconds(350))
    }

    private func settle(_ duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

#endif
