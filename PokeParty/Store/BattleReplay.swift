//
//  BattleReplay.swift
//  PokeParty
//
//  Phase 2 of the practice battler (docs/PLAN_practice_battler.md): runs a
//  Battle Recorder session back through `BattleFrameReader`, timed at each
//  frame's recorded `t`, and writes what it read next to the frames:
//    readings.jsonl       one line per frame ("frame": header found, shift,
//                         panel text) plus every snapshot / opponent it sent
//    replay-summary.txt   counts and the distinct values read, for a quick look
//  Deterministic (the text pass runs inline), so a change to a reader can be
//  checked by replaying the same session and diffing the output.
//
//  Non-App Store builds only, like the recorder.
//

#if os(macOS) && BETA_SCAN

import CoreGraphics
import Foundation
import ImageIO

nonisolated enum BattleReplay {
    /// One line of readings.jsonl.
    private struct Line: Encodable {
        var i: Int
        var t: Double
        var kind: String
        // kind == "frame"
        var header: Bool?
        var shift: Double?
        var panel: Bool?
        // kind == "snapshot"
        var snapshot: BattleSnapshot?
        // kind == "opponent"
        var name: String?
        var cp: Int?
        var icons: [IconColor]?
    }

    private struct FrameEntry: Decodable {
        var i: Int
        var t: Double
        var file: String
    }

    private struct ClickEntry: Decodable {
        var t: Double
        var kind: String
        /// Fractions of the recorded window, top-left origin.
        var x: Double
        var y: Double
    }

    /// What the readers make of the battle up to the current frame, for
    /// watching a replay as it runs.
    struct LiveFrame: @unchecked Sendable {
        var image: CGImage
        var index: Int
        var t: Double
        var progress: Double
        var header: Bool
        var shift: Double
        var panel: Bool
        var myName: String?
        var opponent: String?
        var myShields: Int?
        var opponentShields: Int?
        var myAlive: Int?
        var opponentAlive: Int?
        /// Newest first.
        var events: [String]
    }

    struct Summary: Sendable {
        var text: String
        var frames: Int
    }

    enum ReplayError: LocalizedError {
        case noFrames
        var errorDescription: String? { "The session has no readable frames." }
    }

    /// Replays `folder`, reporting progress (0…1) as it goes. Throws on
    /// cancellation, leaving whatever was written so far.
    static func run(_ folder: URL, onFrame: @Sendable (LiveFrame) -> Void) throws -> Summary {
        let decoder = JSONDecoder()
        let entries = try String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? decoder.decode(FrameEntry.self, from: Data($0.utf8)) }
        guard !entries.isEmpty else { throw ReplayError.noFrames }

        let outURL = folder.appending(path: "readings.jsonl")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        let out = try FileHandle(forWritingTo: outURL)
        defer { try? out.close() }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func write(_ line: Line) {
            guard var data = try? encoder.encode(line) else { return }
            data.append(0x0A)
            try? out.write(contentsOf: data)
        }

        var tally = Tally()
        var switches = SwitchCheck()
        var shields = ShieldCheck()
        let clicks = ((try? String(contentsOf: folder.appending(path: "clicks.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n")
            .compactMap { try? decoder.decode(ClickEntry.self, from: Data($0.utf8)) }
            .filter { $0.kind == "down" }
        var nextClick = 0
        let reader = BattleFrameReader(textMode: .inline)
        reader.requiresBattleHeaderForOpponent = true
        reader.noHeaderTextInterval = 0.2
        reader.readsHUD = true
        var current = (i: 0, t: 0.0)
        var live = LiveState()
        reader.onSnapshot = { snapshot in
            write(Line(i: current.i, t: current.t, kind: "snapshot", snapshot: snapshot))
            tally.add(snapshot, at: current.t)
            live.add(snapshot, at: current.t)
            switches.apply(snapshot, at: current.t)
            for note in switches.tracker.takeNotes() { live.event("switch: \(note)", at: current.t) }
            shields.tracker.apply(snapshot, at: current.t)
            for note in shields.tracker.takeNotes() { live.event("shield: \(note)", at: current.t) }
        }
        reader.onReading = { reading, icons, _ in
            guard let reading else { return }
            write(Line(i: current.i, t: current.t, kind: "opponent", name: reading.name, cp: reading.cp, icons: icons))
            let text = "\(reading.name)\(reading.cp.map { " CP \($0)" } ?? "")"
            tally.opponents.append("\(format(current.t)) \(text)")
            live.opponent = text
            live.event("opponent \(text)", at: current.t)
        }

        // Mirroring frames carry the window's bezel; the readers want the phone's screen only.
        // Which window was recorded decides how its frame is found ("Device Hub" is ScreenScanner.CaptureSource.deviceHub).
        let source = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json"))) as? [String: Any])?["source"] as? String
        let cropper = ScreenCropper(style: source == "Device Hub" ? .deviceFrame : .uniformBezel)
        let started = ProcessInfo.processInfo.systemUptime
        var processed = 0
        for (index, entry) in entries.enumerated() {
            if Task.isCancelled { throw CancellationError() }
            guard let frame = loadImage(folder.appending(path: entry.file)) else { tally.unreadable += 1; continue }
            let rect = cropper.screenRect(in: frame)
            let image = rect.flatMap { frame.cropping(to: $0) } ?? frame
            guard let buffer = BattleFrameReader.pixelBuffer(from: image)
            else { tally.unreadable += 1; continue }
            current = (entry.i, entry.t)
            // Clicks up to this frame, moved from window fractions onto the phone's screen.
            while nextClick < clicks.count, clicks[nextClick].t <= entry.t {
                let click = clicks[nextClick]
                nextClick += 1
                let screen = rect ?? CGRect(x: 0, y: 0, width: frame.width, height: frame.height)
                let x = (click.x * Double(frame.width) - screen.minX) / screen.width
                let y = (click.y * Double(frame.height) - screen.minY) / screen.height
                switches.click(x: x, y: y, at: click.t)
                shields.click(x: x, y: y, at: click.t)
            }
            let panel = reader.process(buffer, now: entry.t)
            let header = reader.lastBattleSeen == entry.t
            if header { tally.headerFrames += 1 }
            if panel { tally.panelFrames += 1 }
            tally.shifts.insert((reader.headerShift * 1000).rounded() / 1000)
            write(Line(i: entry.i, t: entry.t, kind: "frame", header: header, shift: reader.headerShift, panel: panel))
            processed += 1
            onFrame(LiveFrame(
                image: image, index: entry.i, t: entry.t, progress: Double(index + 1) / Double(entries.count),
                header: header, shift: reader.headerShift, panel: panel,
                myName: live.myName, opponent: live.opponent,
                myShields: live.myShields, opponentShields: live.opponentShields,
                myAlive: live.myAlive, opponentAlive: live.opponentAlive,
                events: live.events))
        }

        let elapsed = ProcessInfo.processInfo.systemUptime - started
        switches.finish()
        let text = tally.report(frames: processed, of: entries.count, elapsed: elapsed) + switches.report() + shields.report()
            + "\nScreen crop (bezel in pixels):\n" + (cropper.summary.isEmpty ? "  none found" : cropper.summary) + "\n"
        try? text.write(to: folder.appending(path: "replay-summary.txt"), atomically: true, encoding: .utf8)
        return Summary(text: text, frames: processed)
    }

    private static func loadImage(_ url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func format(_ t: Double) -> String { String(format: "%6.2fs", t) }

    /// The latest value of each reading, merged across snapshots (event-only
    /// snapshots leave the header fields nil).
    private struct LiveState {
        var myName: String?
        var opponent: String?
        var myShields: Int?
        var opponentShields: Int?
        var myAlive: Int?
        var opponentAlive: Int?
        var events: [String] = []

        mutating func add(_ s: BattleSnapshot, at t: Double) {
            if let name = s.myName, name != myName {
                myName = name
                event("you: \(name)", at: t)
            }
            if let v = s.myShields { myShields = v }
            if let v = s.opponentShields { opponentShields = v }
            // There's no faint message for trainer battles, so a Pokémon-left drop is the faint.
            if let v = s.myAlive {
                if let old = myAlive, v < old, v > 0 || opponentAlive == nil { event("your Pokémon fainted (\(v) left)", at: t) }
                myAlive = v
            }
            if let v = s.opponentAlive {
                if let old = opponentAlive, v < old, v > 0 || s.myAlive == nil { event("their Pokémon fainted (\(v) left)", at: t) }
                opponentAlive = v
            }
            if s.battleStarted == true { event("GO — battle start", at: t) }
            if let effects = s.moveEffects { event("move buttons: " + (effects.isEmpty ? "none" : effects.map { "\($0.slot == 0 ? "left" : "right") \($0.effect.rawValue)" }.joined(separator: ", ")), at: t) }
            if let flash = s.flash { event(flash.rawValue + (s.flashY.map { String(format: " (y %.2f)", $0) } ?? ""), at: t) }
            for name in s.fainted { event("\(name) fainted", at: t) }
            for line in s.screenText ?? [] { event("text: \(line.text)", at: t) }
            if let result = s.result { event("result: \(result.rawValue)", at: t) }
        }

        mutating func event(_ text: String, at t: Double) {
            events.insert("\(BattleReplay.format(t))  \(text)", at: 0)
            if events.count > 40 { events.removeLast() }
        }
    }

    /// Runs `SwitchTracker` beside the readers and checks it against the recorded clicks: for each tap
    /// on a switch card or a forced-prompt option, the name it predicted must be the next active name.
    private struct SwitchCheck {
        var tracker = SwitchTracker()
        private var open: [Check] = []
        private var done: [Check] = []
        private var rosters: [String] = []
        private var promptOrders: [String] = []
        private var afterForced: [String] = []
        private var forcedProbe: TimeInterval?
        private var lastActive: String?
        private var lastActiveIndex: Int?

        struct Check {
            var t: Double
            var what: String
            var predicted: String?
            var readyIn: TimeInterval
            var lit: Double?
            var outcome: String?
        }

        /// Switch-card rectangles (`SwitchCardReader`), as screen fractions.
        private static let cardX = 0.840...0.972
        private static let cardY = [0.577...0.638, 0.668...0.728]

        mutating func click(x: Double, y: Double, at t: Double) {
            guard tracker.inBattle else { return }
            if let prompt = tracker.prompt, y > 0.76, y < 0.96,
               let option = prompt.options.min(by: { abs($0.x - x) < abs($1.x - x) }) {
                guard !isRepeat("prompt pick", at: t) else { return }
                // A card tapped before the faint didn't switch; the prompt's pick is what comes in.
                closeOpen { $0.what.hasPrefix("card") }
                open.append(Check(t: t, what: "prompt pick", predicted: option.name, readyIn: 0, lit: nil))
                return
            }
            // With one Pokémon left only the upper card shows, so a tap where the lower one was hits nothing.
            guard Self.cardX.contains(x), let card = Self.cardY.firstIndex(where: { $0.contains(y) }),
                  card < tracker.bench.count, !isRepeat("card \(card)", at: t) else { return }
            let slot = tracker.bench.first { $0.card == card }
            open.append(Check(t: t, what: "card \(card)", predicted: slot?.name,
                              readyIn: tracker.switchReadyIn(at: t), lit: tracker.cardLit[card]))
            tracker.noteCardTap(card, at: t)
        }

        /// A second click on the same thing right after the first (a double tap) isn't a new try.
        private func isRepeat(_ what: String, at t: Double) -> Bool {
            open.contains { $0.what == what && t - $0.t < 1.5 }
        }

        private mutating func closeOpen(where condition: (Check) -> Bool) {
            done += open.filter(condition)
            open.removeAll(where: condition)
        }

        mutating func apply(_ s: BattleSnapshot, at t: Double) {
            let wasInBattle = tracker.inBattle, faints = tracker.fainted.count
            tracker.apply(s, at: t)
            if tracker.fainted.count > faints { closeOpen { $0.what.hasPrefix("card") } }
            if !wasInBattle, tracker.inBattle {
                rosters.append("\(BattleReplay.format(t)) " + tracker.roster.map { $0 ?? "?" }.joined(separator: ", "))
            }
            // As the panel slides away after a pick, it shows only the option left: compare full ones.
            if let prompt = s.switchPrompt, !prompt.options.isEmpty, prompt.options.count == tracker.bench.count {
                let bench = tracker.bench
                let shown = prompt.options.map(\.name).joined(separator: ", ")
                let predicted = bench.map { $0.name ?? "?" }.joined(separator: ", ")
                let agree = zip(prompt.options, bench).allSatisfy { option, slot in slot.name.map { SwitchTracker.matches(option.name, $0) } ?? false }
                let line = "\(agree ? "ok  " : "DIFF") shown [\(shown)] · bench [\(predicted)]"
                if promptOrders.last.map({ !$0.hasSuffix(line) }) ?? true { promptOrders.append("\(BattleReplay.format(t)) \(line)") }
            }
            // A new active Pokémon (not just a new spelling of the same one) settles the oldest open tap.
            if let name = tracker.activeName, tracker.active.map({ $0 != lastActiveIndex }) ?? (name != lastActive) {
                lastActive = name
                lastActiveIndex = tracker.active
                if let index = open.firstIndex(where: { t - $0.t <= SwitchTracker.tapWindow }) {
                    var check = open.remove(at: index)
                    check.outcome = name
                    done.append(check)
                }
                if tracker.lastForcedSwitch == t { forcedProbe = t }
            }
            // Does a forced switch start the cooldown? Look at the cards a couple of seconds later.
            if let start = forcedProbe, t - start >= 2.5, !tracker.cardLit.isEmpty {
                forcedProbe = nil
                afterForced.append("\(BattleReplay.format(t)) lit " + tracker.cardLit.sorted { $0.key < $1.key }
                    .map { String(format: "card %d %.2f", $0.key, $0.value) }.joined(separator: ", "))
            }
            let now = t
            let expired = open.filter { now - $0.t > SwitchTracker.tapWindow }
            open.removeAll { now - $0.t > SwitchTracker.tapWindow }
            done += expired
        }

        mutating func finish() {
            done += open
            open = []
        }

        func report() -> String {
            var right = 0, wrong = 0, unknown = 0, nothing = 0
            let lines = done.sorted { $0.t < $1.t }.map { check -> String in
                let verdict: String
                switch (check.predicted, check.outcome) {
                case (_, nil):
                    nothing += 1
                    verdict = "no switch"
                case (nil, let outcome?):
                    unknown += 1
                    verdict = "unknown → \(outcome) (learned)"
                case (let predicted?, let outcome?):
                    if SwitchTracker.matches(predicted, outcome) { right += 1; verdict = "ok \(predicted)" } else {
                        wrong += 1
                        verdict = "WRONG predicted \(predicted), got \(outcome)"
                    }
                }
                let timer = check.what.hasPrefix("card") ? String(format: " · ready in %.0fs", check.readyIn) : ""
                let lit = check.lit.map { String(format: " · lit %.2f", $0) } ?? ""
                return "\(BattleReplay.format(check.t)) \(check.what): \(verdict)\(timer)\(lit)"
            }
            func section(_ title: String, _ items: [String]) -> String {
                "\n\(title) (\(items.count)):\n" + (items.isEmpty ? "  —" : items.map { "  " + $0 }.joined(separator: "\n"))
            }
            return section("Party roster at battle start", rosters)
                + section("Switch taps: \(right) right, \(wrong) wrong, \(unknown) unknown, \(nothing) without a switch", lines)
                + section("Forced prompt vs predicted bench", promptOrders)
                + section("Cards after a forced switch", afterForced)
                + "\n"
        }
    }

    /// Runs `ShieldTracker` beside the readers and checks it against the recorded clicks: a tap on the
    /// shield icon during an offer must be followed by our shield count dropping, and no tap by no drop.
    private struct ShieldCheck {
        var tracker = ShieldTracker()
        /// Recorded taps in each button's area while a prompt was up, for the report.
        private var shieldTaps: [(x: Double, y: Double)] = []

        mutating func click(x: Double, y: Double, at t: Double) {
            guard tracker.prompt != nil else { return }
            let icon = ShieldPromptText.shieldButton, notNow = ShieldPromptText.notNowButton
            if abs(x - icon.x) < 0.12, abs(y - icon.y) < 0.055 {
                shieldTaps.append((x, y))
                tracker.noteShieldTap(at: t)
            } else if abs(x - notNow.x) < 0.15, abs(y - notNow.y) < 0.025 {
                tracker.noteNotNow(at: t)
            }
        }

        func report() -> String {
            var agree = 0, disagree = 0, noneLeft = 0
            var offerDelays: [Double] = []
            let lines = tracker.throwsAtUs.map { item -> String in
                var parts = [BattleReplay.format(item.start)]
                if let offer = item.offerAt {
                    parts.append(item.noneLeft ? "no shields left" : String(format: "offer +%.1fs", offer - item.start))
                    if !item.noneLeft, offer > item.start { offerDelays.append(offer - item.start) }
                } else {
                    parts.append("banner only")
                }
                parts.append("shields \(item.shieldsBefore.map(String.init) ?? "?")")
                if let tap = item.shieldTapAt {
                    parts.append(String(format: "tapped shield at +%.1fs", tap - item.start))
                }
                if let tap = item.notNowAt { parts.append(String(format: "NOT NOW at +%.1fs", tap - item.start)) }
                let tapped = item.shieldTapAt != nil
                if item.noneLeft {
                    noneLeft += 1
                    parts.append(item.shielded ? "MISMATCH: shield used after \"none left\"" : "hit")
                    if item.shielded { disagree += 1 }
                } else if tapped == item.shielded {
                    agree += 1
                    parts.append(item.shielded ? String(format: "shielded (+%.1fs after tap)", item.shieldedAt! - item.shieldTapAt!) : "hit")
                } else {
                    disagree += 1
                    parts.append(tapped ? "MISMATCH: tapped but no shield used" : "MISMATCH: shield used without a tap")
                }
                return parts.joined(separator: " · ")
            }
            func section(_ title: String, _ items: [String]) -> String {
                "\n\(title) (\(items.count)):\n" + (items.isEmpty ? "  —" : items.map { "  " + $0 }.joined(separator: "\n"))
            }
            let delays = offerDelays.isEmpty ? "—" : String(format: "%.1f–%.1fs", offerDelays.min()!, offerDelays.max()!)
            let taps = shieldTaps.isEmpty ? "" : String(format: ", taps centred (%.2f, %.2f)",
                shieldTaps.map(\.x).reduce(0, +) / Double(shieldTaps.count), shieldTaps.map(\.y).reduce(0, +) / Double(shieldTaps.count))
            return section("Shield prompts: \(agree) consistent, \(disagree) mismatched, \(noneLeft) with none left, "
                           + "banner→offer \(delays)\(taps)", lines)
                + section("Our shield drops with no prompt", tracker.unexplainedDrops.map { BattleReplay.format($0) })
                + section("Opponent shields used", tracker.opponentShieldsUsed.map { BattleReplay.format($0) })
                + "\n"
        }
    }

    /// What the summary reports: counts, plus each value the first time it was read.
    private struct Tally {
        var headerFrames = 0
        var panelFrames = 0
        var unreadable = 0
        var shifts: Set<Double> = []
        var myNames: [String] = []
        var shields: [String] = []
        var alive: [String] = []
        var flashes: [String] = []
        var fainted: [String] = []
        var results: [String] = []
        var starts: [String] = []
        var moveLabels: [String] = []
        var opponents: [String] = []
        var textLines = 0
        private var lastName: String?
        private var lastShields: String?
        private var lastAlive: String?

        mutating func add(_ s: BattleSnapshot, at t: Double) {
            let time = BattleReplay.format(t)
            if let name = s.myName, name != lastName {
                lastName = name
                myNames.append("\(time) \(name)")
            }
            if s.myShields != nil || s.opponentShields != nil {
                let value = "me \(s.myShields.map(String.init) ?? "?") · them \(s.opponentShields.map(String.init) ?? "?")"
                if value != lastShields { lastShields = value; shields.append("\(time) \(value)") }
            }
            if s.myAlive != nil || s.opponentAlive != nil {
                let value = "me \(s.myAlive.map(String.init) ?? "?") · them \(s.opponentAlive.map(String.init) ?? "?")"
                if value != lastAlive { lastAlive = value; alive.append("\(time) \(value)") }
            }
            if let flash = s.flash {
                flashes.append("\(time) \(flash.rawValue)\(s.flashY.map { String(format: " y=%.2f", $0) } ?? "")")
            }
            fainted += s.fainted.map { "\(time) \($0)" }
            if let result = s.result { results.append("\(time) \(result.rawValue)") }
            if s.battleStarted == true { starts.append(time) }
            if let effects = s.moveEffects {
                moveLabels.append("\(time) " + (effects.isEmpty ? "none" : effects.map { "\($0.slot == 0 ? "left" : "right") \($0.effect.rawValue)" }.joined(separator: ", ")))
            }
            textLines += s.screenText?.count ?? 0
        }

        func report(frames: Int, of total: Int, elapsed: TimeInterval) -> String {
            func pct(_ n: Int) -> String { String(format: "%d (%.0f%%)", n, Double(n) / Double(max(frames, 1)) * 100) }
            func section(_ title: String, _ items: [String]) -> String {
                "\n\(title) (\(items.count)):\n" + (items.isEmpty ? "  —" : items.map { "  " + $0 }.joined(separator: "\n"))
            }
            return """
            Frames: \(frames) of \(total) replayed\(unreadable > 0 ? ", \(unreadable) unreadable" : "") \
            in \(String(format: "%.1f", elapsed))s (\(String(format: "%.0f", elapsed / Double(max(frames, 1)) * 1000)) ms/frame)
            Battle header found: \(pct(headerFrames))
            Opponent panel read: \(pct(panelFrames))
            Header shifts used: \(shifts.sorted().map { String(format: "%.3f", $0) }.joined(separator: ", "))
            Screen text lines: \(textLines)
            """
                + section("Your active Pokémon", myNames)
                + section("Opponents", opponents)
                + section("Shields", shields)
                + section("Pokémon left", alive)
                + section("Effectiveness flashes", flashes)
                + section("Fainted", fainted)
                + section("Battle start (GO)", starts)
                + section("Charged-move button labels", moveLabels)
                + section("Result", results)
                + "\n"
        }
    }
}

#endif
