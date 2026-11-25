//
//  BattleHeaderReader.swift
//  PokeParty
//
//  Reads the state shown in a Pokémon GO battle's two header panels without
//  OCR, by sampling colours at fixed positions (measured on iPhone screenshots
//  of a PvP battle):
//   - the three Poké Ball icons per side — red while the Pokémon is alive,
//     dark once it has fainted;
//   - the lavender shield hexagons per side.
//  Your own type icons are read with `OpponentTypeReader` (mirrored slots).
//
//  A frame only counts as a battle screen if both sides show three balls, which
//  is what keeps menus and other apps from producing readings.
//

import CoreVideo
import Foundation
import Vision

nonisolated struct BattleHeaderReading: Equatable, Sendable {
    var myShields: Int
    var opponentShields: Int
    var myAlive: Int
    var opponentAlive: Int
}

nonisolated enum BattleHeaderReader {

    /// Icon centres as fractions of the frame's width and height.
    private static let nominalY = 0.1310
    private static let myBalls: [Double] = [0.0543, 0.1076, 0.1620]
    private static let myShieldSlots: [Double] = [0.2359, 0.2826]
    private static let opponentShieldSlots: [Double] = [0.7174, 0.7641]
    private static let opponentBalls: [Double] = [0.8370, 0.8913, 0.9457]

    /// The shield hexagon's fill, sampled from a real battle.
    private static let shieldColor = IconColor(r: 209, g: 165, b: 235)
    private static let shieldTolerance = 45.0

    private enum Ball { case alive, fainted, empty }

    /// Colours sampled at each header slot.
    private struct Samples {
        var myBalls: [IconColor]
        var opponentBalls: [IconColor]
        var myShields: [IconColor]
        var opponentShields: [IconColor]
    }

    /// nil unless the frame is BGRA and every slot is inside it.
    private static func sample(_ pixelBuffer: CVPixelBuffer, yShift: Double = 0) -> Samples? {
        guard CVPixelBufferGetPixelFormatType(pixelBuffer) == kCVPixelFormatType_32BGRA else { return nil }
        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        let stride = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)

        /// Median colour of a small plus-shaped patch, so one stray pixel doesn't decide.
        func color(atX fraction: Double) -> IconColor? {
            let cx = Int((fraction * Double(width)).rounded())
            let cy = Int(((nominalY + yShift) * Double(height)).rounded())
            let reach = max(2, Int(0.004 * Double(width)))
            let offsets = [(0, 0), (reach, 0), (-reach, 0), (0, reach), (0, -reach)]
            var rs: [Double] = [], gs: [Double] = [], bs: [Double] = []
            for (dx, dy) in offsets {
                let px = cx + dx, py = cy + dy
                guard px >= 0, py >= 0, px < width, py < height else { return nil }
                let offset = py * stride + px * 4
                rs.append(Double(bytes[offset + 2]))
                gs.append(Double(bytes[offset + 1]))
                bs.append(Double(bytes[offset]))
            }
            func median(_ values: [Double]) -> Double { values.sorted()[values.count / 2] }
            return IconColor(r: median(rs), g: median(gs), b: median(bs))
        }
        func colors(_ xs: [Double]) -> [IconColor]? {
            let found = xs.compactMap(color(atX:))
            return found.count == xs.count ? found : nil
        }

        guard let mb = colors(myBalls), let ob = colors(opponentBalls),
              let ms = colors(myShieldSlots), let os = colors(opponentShieldSlots)
        else { return nil }
        return Samples(myBalls: mb, opponentBalls: ob, myShields: ms, opponentShields: os)
    }

    /// nil unless the frame is BGRA and both sides show three balls.
    static func read(_ pixelBuffer: CVPixelBuffer, yShift: Double = 0) -> BattleHeaderReading? {
        guard let samples = sample(pixelBuffer, yShift: yShift) else { return nil }
        let mine = samples.myBalls.map(classifyBall)
        let theirs = samples.opponentBalls.map(classifyBall)
        guard mine.filter({ $0 != .empty }).count == 3,
              theirs.filter({ $0 != .empty }).count == 3
        else { return nil }

        func shields(_ colors: [IconColor]) -> Int {
            colors.filter { $0.distance(to: shieldColor) <= shieldTolerance }.count
        }
        let myAlive = mine.filter { $0 == .alive }.count, opponentAlive = theirs.filter { $0 == .alive }.count
        // A battle ends the moment one side runs out, so both sides fully fainted isn't a
        // battle: it's a dark menu or the dimmed result screen.
        guard myAlive > 0 || opponentAlive > 0 else { return nil }
        return BattleHeaderReading(
            myShields: shields(samples.myShields),
            opponentShields: shields(samples.opponentShields),
            myAlive: myAlive,
            opponentAlive: opponentAlive)
    }

    /// How far (as a fraction of the frame's height) the header sits from where
    /// the slot positions above were measured. The panels hang off the top safe
    /// area, so a phone with a different notch or status bar has them higher or
    /// lower; every header-relative reader takes this shift. Found by sliding
    /// the ball row until all six balls line up, trying the smallest shifts first.
    static func findShift(_ pixelBuffer: CVPixelBuffer) -> Double? {
        let steps = Array(-40...25).map { Double($0) * 0.0015 }.sorted { abs($0) < abs($1) }
        return steps.first { read(pixelBuffer, yShift: $0) != nil }
    }

    /// A pixel format's four-character code ("BGRA", "420v"…).
    static func fourCC(_ format: OSType) -> String {
        String(bytes: (0..<4).map { UInt8((format >> UInt32(24 - 8 * $0)) & 0xFF) }, encoding: .ascii) ?? "?"
    }

    /// One line describing what the reader sees, for the on-screen debug readout:
    /// the frame's format and size, and the colour at each header slot. This is
    /// how to tell a wrong pixel format or a mis-sized frame from a wrong position.
    static func diagnose(_ pixelBuffer: CVPixelBuffer, yShift: Double = 0) -> String {
        let code = fourCC(CVPixelBufferGetPixelFormatType(pixelBuffer))
        let size = "\(CVPixelBufferGetWidth(pixelBuffer))x\(CVPixelBufferGetHeight(pixelBuffer))"
        guard let samples = sample(pixelBuffer, yShift: yShift) else { return "fmt \(code) \(size) — not BGRA, header unreadable" }
        func list(_ colors: [IconColor]) -> String {
            colors.map { "\(Int($0.r)),\(Int($0.g)),\(Int($0.b))" }.joined(separator: " ")
        }
        let result = read(pixelBuffer, yShift: yShift).map { "\($0)" } ?? "no battle header"
        return "fmt \(code) \(size) — \(result)\nballs L[\(list(samples.myBalls))] R[\(list(samples.opponentBalls))]\nshields L[\(list(samples.myShields))] R[\(list(samples.opponentShields))]"
    }

    private static func classifyBall(_ c: IconColor) -> Ball {
        // The panel behind an empty slot is white.
        if c.r > 235, c.g > 235, c.b > 235 { return .empty }
        // Alive: the ball's red half.
        if c.r > 170, c.g < 110, c.b < 100 { return .alive }
        // Fainted: the same ball dimmed to a dark brown-grey.
        if c.r < 150, c.g < 110, c.b < 110, c.r >= c.g { return .fainted }
        return .empty
    }
}

// MARK: - Effectiveness flash

/// "SUPER EFFECTIVE!" / "NOT VERY EFFECTIVE…" — the floating label that appears
/// above the HP bar of whichever Pokémon a hit landed on. Neutral hits show nothing.
/// (The same words sit permanently under a charged-move button, saying how that
/// move does against the opponent — that's a `MoveEffect`, not a hit.)
nonisolated enum EffectivenessFlash: String, Codable, Equatable, Sendable {
    case superEffective
    case notVeryEffective

    /// Reads OCR lines, tolerating the usual slips ("SUPER EFFECTIV E!").
    static func parse(_ lines: [String]) -> EffectivenessFlash? {
        for line in lines {
            let letters = line.uppercased().filter(\.isLetter)
            // Check "not very" first: it also contains "effective".
            if letters.contains("NOTVERY") { return .notVeryEffective }
            if letters.contains("SUPEREFF") || letters.contains("SUPEREFFECTIVE") { return .superEffective }
        }
        return nil
    }
}

/// The effectiveness label under one of your charged-move buttons ("FLAMETHROWER" /
/// "SUPER EFFECTIVE"): how that move fares against the opponent's active Pokémon.
/// It stays up for as long as it applies, so it says nothing about a hit.
nonisolated struct MoveEffect: Codable, Equatable, Sendable {
    var effect: EffectivenessFlash
    /// How far across the screen the label was (0 left … 1 right); it sits under its button.
    var x: Double

    /// Which button: 0 for the left one, 1 for the right.
    var slot: Int { x < 0.5 ? 0 : 1 }
}

/// A charged move's name under its button ("ROCK SLIDE"). Seen whenever the buttons are showing,
/// ready or not, so it says which move is on which button.
nonisolated struct MoveLabel: Codable, Equatable, Sendable {
    var name: String
    /// How far across the screen the label was (0 left … 1 right).
    var x: Double

    /// Which button: 0 for the left one (or the only one, centred, for a Pokémon with one
    /// charged move), 1 for the right.
    var slot: Int { x > 0.6 ? 1 : 0 }

    /// Where its button's centre is across the screen: buttons sit at fixed spots
    /// (0.31 / 0.69, or 0.5 alone), so the label's OCR jitter is snapped away.
    var buttonX: Double { x < 0.4 ? 0.31 : (x > 0.6 ? 0.69 : 0.5) }

    /// Whether an OCR line in the button band looks like a move name: names are in capitals
    /// (the forced-switch prompt's Pokémon names and question aren't), and a garbled
    /// "SUPER EFFECTIVE" that the effect parser missed, "NOT NOW" or a menu's "CANCEL" isn't one.
    static func isMoveName(_ text: String) -> Bool {
        let letters = text.filter(\.isLetter)
        guard letters.count >= 4 else { return false }
        let upper = letters.filter(\.isUppercase).count
        let key = letters.uppercased()
        // Menu buttons in capitals share the band on the screens around a battle.
        return Double(upper) / Double(letters.count) >= 0.7 && !key.contains("EFFECTIVE")
            && !["NOTNOW", "CANCEL", "DONE"].contains(key)
    }
}

// MARK: - Battle start

/// The countdown that opens a battle: big "3", "2", "1" and then "GO".
nonisolated enum BattleStartText {
    /// Whether the closing "GO" is on screen — a large word in the middle of the
    /// screen. (The digits before it are single glyphs Vision doesn't return.)
    static func isGo(_ lines: [ScreenLine]) -> Bool {
        lines.contains { $0.text.uppercased().filter(\.isLetter) == "GO" && (0.35...0.65).contains($0.y) }
    }
}

// MARK: - Forced switch prompt

/// One choice in the "Switch in a new Pokémon?" prompt.
nonisolated struct SwitchOption: Codable, Equatable, Sendable {
    /// The name the game shows (a nickname, if it has one) — the same text as the header's.
    var name: String
    var cp: Int?
    /// How far across the screen the option was (0 left … 1 right): where to tap.
    var x: Double
}

/// The prompt that comes up after a faint: pick the next Pokémon before the countdown ends.
nonisolated struct SwitchPrompt: Codable, Equatable, Sendable {
    var options: [SwitchOption]
    /// The countdown shown in the circle at the top, when it could be read.
    var secondsLeft: Int?
}

nonisolated enum SwitchPromptText {
    /// Where the options sit: portraits, then CP, then the name, in the bottom quarter of the screen.
    static func parse(_ lines: [ScreenLine]) -> SwitchPrompt? {
        guard lines.contains(where: { $0.text.uppercased().filter(\.isLetter).contains("SWITCHINANEW") }) else { return nil }
        var cps: [(x: Double, cp: Int)] = []
        var names: [(x: Double, name: String)] = []
        // The panel slides up from the bottom edge, so early frames have its text at y ≈ 0.98.
        for line in lines where line.y > 0.70 && line.y <= 1.0 {
            let letters = line.text.filter(\.isLetter).uppercased(), digits = line.text.filter(\.isNumber)
            if letters.contains("SWITCH") || letters.contains("POK") { continue }
            if (3...4).contains(digits.count), letters.count <= 3 || letters.hasPrefix("CP"), let cp = Int(digits) {
                cps.append((line.x ?? 0.5, cp))
            } else if letters.count >= 3 {
                names.append((line.x ?? 0.5, line.text.trimmingCharacters(in: .whitespaces)))
            }
        }
        let options = names.sorted { $0.x < $1.x }.map { name in
            SwitchOption(name: name.name, cp: cps.min { abs($0.x - name.x) < abs($1.x - name.x) }?.cp, x: name.x)
        }
        // The countdown: a one- or two-digit number in the circle between the header panels.
        let seconds = lines.first {
            $0.y > 0.05 && $0.y < 0.18 && ($0.x ?? 0.5) > 0.35 && ($0.x ?? 0.5) < 0.65
                && $0.text.count <= 2 && Int($0.text) != nil
        }.flatMap { Int($0.text) }
        return SwitchPrompt(options: options, secondsLeft: seconds)
    }
}

// MARK: - Shield prompt

/// What the game shows while the opponent throws a charged move at you.
nonisolated enum ShieldPrompt: String, Codable, Equatable, Sendable {
    /// The "Attack incoming!" banner at the top, about 1.5 s before you're asked.
    case incoming
    /// "Attack incoming! Use a Protect Shield?" with the shield icon and "NOT NOW": decide now.
    case offer
    /// "No Protect Shields remaining!": the move will land.
    case noneLeft
}

nonisolated enum ShieldPromptText {
    /// Where to tap to shield: the lilac shield icon's centre (fractions of the screen).
    static let shieldButton = (x: 0.50, y: 0.82)
    /// "NOT NOW", under the icon.
    static let notNowButton = (x: 0.50, y: 0.949)

    static func parse(_ lines: [ScreenLine]) -> ShieldPrompt? {
        var found: ShieldPrompt?
        for line in lines {
            let letters = line.text.uppercased().filter(\.isLetter)
            if letters.contains("REMAINING"), letters.contains("SHIELD") { return .noneLeft }
            // OCR often clips the start ("incoming! Use a Protect Shield?"); "NOT NOW" is only on this panel.
            if (letters.contains("PROTECTSHIELD") && line.y > 0.6) || (letters == "NOTNOW" && line.y > 0.9) {
                found = .offer
            } else if found == nil, letters.contains("INCOMING") || letters.contains("TACKINC"), line.y < 0.4 {
                found = .incoming
            }
        }
        return found
    }
}

// MARK: - Party select

/// One Pokémon on the party-select card.
nonisolated struct PartyMember: Codable, Equatable, Sendable {
    /// The name the game shows (a nickname, if it has one; digits in it are real, "Reshiram16").
    var name: String
    var cp: Int?
    /// How far across the screen the name was (0 left … 1 right).
    var x: Double
}

/// The "CHOOSE YOUR PARTY" screen before a battle: the party shown, left to right. That order is
/// the party order the battle's switch cards and forced-switch prompt use; the leftmost leads.
nonisolated struct PartyScreen: Codable, Equatable, Sendable {
    /// The party's title ("New Party", "Lucky"); swiping the carousel shows another party.
    var title: String?
    /// The names read, left to right — sometimes fewer than three when OCR misses one.
    var members: [PartyMember]
    /// Where "USE THIS PARTY" was read (fractions of the screen), when it was — the button that starts the battle.
    var useButtonX: Double?
    var useButtonY: Double?
}

nonisolated enum PartySelectText {
    /// Where the three names sit, roughly (fractions of the screen's width); the carousel moves them a little.
    static let slotX = [0.23, 0.50, 0.76]

    static func parse(_ lines: [ScreenLine]) -> PartyScreen? {
        let keys = lines.map { $0.text.uppercased().filter(\.isLetter) }
        // "CHOOSE YOUR PARTY" sometimes reads as "CHOOSE 4497 PARTY"; the button is the other anchor.
        guard keys.contains(where: { $0.contains("USETHISPARTY") || ($0.hasPrefix("CHOOSE") && $0.hasSuffix("PARTY")) })
        else { return nil }
        var cps: [(x: Double, y: Double, cp: Int)] = []
        var members: [PartyMember] = []
        for line in lines {
            let letters = line.text.filter(\.isLetter).uppercased(), digits = line.text.filter(\.isNumber)
            let x = line.x ?? 0.5
            if letters.hasPrefix("CP"), (3...4).contains(digits.count), let cp = Int(digits) {
                cps.append((x, line.y, cp))
            } else if (0.76...0.84).contains(line.y), (0.1...0.9).contains(x), letters.count >= 2,
                      !letters.contains("PARTY") {
                members.append(PartyMember(name: line.text.trimmingCharacters(in: .whitespaces), x: x))
            }
        }
        // The CP sits above its portrait, about 0.11 above the name.
        for index in members.indices {
            let member = members[index]
            members[index].cp = cps.filter { member.x - 0.08 < $0.x && $0.x < member.x + 0.08 && $0.y < 0.79 }
                .min { abs($0.x - member.x) < abs($1.x - member.x) }?.cp
        }
        let title = lines.first { (0.57...0.62).contains($0.y) && !$0.text.uppercased().contains("TAP TO") }?.text
        let use = lines.first { $0.text.uppercased().filter(\.isLetter).contains("USETHISPARTY") }
        return PartyScreen(title: title, members: members.sorted { $0.x < $1.x }, useButtonX: use.map { $0.x ?? 0.5 }, useButtonY: use?.y)
    }

    /// Which party slot (0, 1, 2) each name is in: by order when all three were read, else by position.
    static func slots(_ screen: PartyScreen) -> [(slot: Int, member: PartyMember)] {
        if screen.members.count == 3 { return screen.members.enumerated().map { ($0.offset, $0.element) } }
        return screen.members.compactMap { member in
            guard let slot = slotX.indices.min(by: { abs(slotX[$0] - member.x) < abs(slotX[$1] - member.x) }),
                  abs(slotX[slot] - member.x) < 0.07 else { return nil }
            return (slot, member)
        }
    }
}

// MARK: - Faint messages

/// "<Pokémon> fainted!" — the message shown when a Pokémon is knocked out. The
/// name says *which* Pokémon, which the Pokémon-left icons can't.
nonisolated enum FaintedMessage {
    /// The text before "fainted" on each line that has it. The caller matches
    /// these against known Pokémon names; leading words like "Your" are left in
    /// and ignored by that match. Tolerates OCR slips in the word itself
    /// ("fainled", "falnted!") and a message split over two lines
    /// ("Greninja" / "fainted!").
    static func names(from lines: [String]) -> [String] {
        var names: [String] = []
        for (index, line) in lines.enumerated() {
            guard let marker = faintWord(in: line) else { continue }
            var prefix = clean(String(line[..<marker.lowerBound]))
            if prefix.filter(\.isLetter).count < 3, index > 0 {
                prefix = clean(lines[index - 1])      // the name on the line before
            }
            if prefix.filter(\.isLetter).count >= 3 { names.append(prefix) }
        }
        return names
    }

    private static func clean(_ text: String) -> String {
        text.trimmingCharacters(in: CharacterSet.letters.inverted.subtracting(CharacterSet(charactersIn: "'-")))
    }

    /// The range of the first word within two edits of "fainted".
    private static func faintWord(in line: String) -> Range<String.Index>? {
        var start = line.startIndex
        while start < line.endIndex {
            guard let wordStart = line[start...].firstIndex(where: \.isLetter) else { return nil }
            let wordEnd = line[wordStart...].firstIndex(where: { !$0.isLetter }) ?? line.endIndex
            if editDistance(line[wordStart..<wordEnd].lowercased(), "fainted") <= 2 { return wordStart..<wordEnd }
            start = wordEnd
        }
        return nil
    }

    static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}

// MARK: - Result screen

/// The big "YOU WIN!" / "Good Effort" shown over the trainer when a battle ends.
nonisolated enum BattleResultText {
    /// Reads OCR lines, top of the screen first. The win screen says "YOU WIN!",
    /// the loss screen "GOOD" over "EFFORT!" — two lines — so each line is also
    /// read joined to the one after it.
    static func parse(_ lines: [String]) -> BattleOutcome? {
        let letters = lines.map { $0.uppercased().filter(\.isLetter) }
        for index in letters.indices {
            let candidates = index + 1 < letters.count ? [letters[index], letters[index] + letters[index + 1]] : [letters[index]]
            for text in candidates {
                if text.contains("YOUWIN") { return .win }
                if text.contains("GOODEFFORT") { return .loss }
            }
        }
        return nil
    }
}

// MARK: - Text reader

/// What one OCR pass over the battle screen found.
nonisolated struct BattleText: Equatable, Sendable {
    /// A hit's effectiveness label. Labels in the move-button band don't count.
    var flash: EffectivenessFlash?
    /// How far down the screen the hit label was (0 top … 1 bottom).
    /// It floats over the Pokémon that was hit: upper half is the opponent.
    var flashY: Double?
    /// Labels under your charged-move buttons, left to right.
    var moveEffects: [MoveEffect]
    /// The charged moves' names under the buttons, left to right.
    var moveNames: [MoveLabel]
    /// The countdown's "GO" is showing.
    var go: Bool
    /// The "Switch in a new Pokémon?" prompt, when it's up.
    var switchPrompt: SwitchPrompt?
    /// The party-select screen, when it's up.
    var partyScreen: PartyScreen?
    /// The shield prompt, while the opponent's charged move is coming.
    var shieldPrompt: ShieldPrompt?
    /// Names from any "<name> fainted" messages.
    var fainted: [String]
    /// "YOU WIN!" / "Good Effort" on the result screen.
    var result: BattleOutcome?
    /// Every line read, with where it was, top of the screen first.
    var screenLines: [ScreenLine]

    var lines: [String] { screenLines.map(\.text) }
}

/// OCRs the whole battle screen in one pass: the effectiveness label, faint
/// messages, move banners, the result screen. Not thread-safe: keep each
/// instance on one queue, like `OpponentStripReader`.
nonisolated final class BattleTextReader {
    /// Lines Vision is less sure of than this are dropped: the 3D scene produces
    /// plenty of confident-looking nonsense at low confidence.
    static let minimumConfidence: Float = 0.5
    /// Text shorter than this fraction of the frame's height isn't a label or
    /// banner. Scenery texture reads as tiny "text".
    static let minimumTextHeight: Float = 0.012
    /// Text this far down the screen (fraction of its height) is on a charged-move
    /// button; the move names sit at about 0.95 and their effectiveness labels at 0.97.
    static let moveButtonTop = 0.88

    private let request: VNRecognizeTextRequest = {
        let request = VNRecognizeTextRequest()
        // White text can sit over white smoke effects; the fast path misses it.
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.minimumTextHeight = BattleTextReader.minimumTextHeight
        return request
    }()

    func read(_ pixelBuffer: CVPixelBuffer) -> BattleText {
        var lines: [ScreenLine] = []
        autoreleasepool {
            let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)
            guard (try? handler.perform([request])) != nil else { return }
            for observation in request.results ?? [] {
                guard let candidate = observation.topCandidates(1).first,
                      candidate.confidence >= Self.minimumConfidence else { continue }
                // Vision's origin is the bottom-left; the screen reads from the top.
                let y = 1 - observation.boundingBox.midY, x = observation.boundingBox.midX
                // The same text twice is one line, unless it's in two places (both buttons can say "SUPER EFFECTIVE").
                guard !lines.contains(where: {
                    $0.text == candidate.string && abs($0.y - y) < 0.03 && abs(($0.x ?? 0) - x) < 0.05
                }) else { continue }
                lines.append(ScreenLine(text: candidate.string, y: y, x: x))
            }
        }
        lines.sort { $0.y < $1.y }
        let text = lines.map(\.text)
        let aboveButtons = lines.filter { $0.y < Self.moveButtonTop }
        let moveEffects = lines.filter { $0.y >= Self.moveButtonTop }.compactMap { line in
            EffectivenessFlash.parse([line.text]).map { MoveEffect(effect: $0, x: line.x ?? 0.5) }
        }.sorted { $0.x < $1.x }
        return BattleText(
            flash: EffectivenessFlash.parse(aboveButtons.map(\.text)),
            flashY: aboveButtons.first { EffectivenessFlash.parse([$0.text]) != nil }?.y,
            moveEffects: moveEffects,
            moveNames: lines.filter {
                // Other text shares the band ("NOT NOW", the forced prompt's names): see `isMoveName`.
                $0.y >= 0.92 && $0.y <= 0.985 && EffectivenessFlash.parse([$0.text]) == nil && MoveLabel.isMoveName($0.text)
            }.map { MoveLabel(name: $0.text, x: $0.x ?? 0.5) }.sorted { $0.x < $1.x },
            go: BattleStartText.isGo(lines),
            switchPrompt: SwitchPromptText.parse(lines),
            partyScreen: PartySelectText.parse(lines),
            shieldPrompt: ShieldPromptText.parse(lines),
            fainted: FaintedMessage.names(from: text),
            result: BattleResultText.parse(text),
            screenLines: lines)
    }
}
