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

import BattleTracking
import BattleObservation
import BattleCore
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
        // kind == "sprite": the opponent's sprite feature print (`OpponentSprite`), base64 Float32
        var print: String?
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
    struct LiveFrame: Sendable {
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
    ///
    /// `chargedMoveCosts` (energy by move name, see `EnergyTracker.costs`) lets the energy
    /// check turn button fills into energy; without it only fills and ready rings are scored.
    /// `chargedMovePowers` (base power, same keys) is for the shadow battler's choice of move.
    static func run(_ folder: URL, chargedMoveCosts: [String: Int] = [:], chargedMovePowers: [String: Int] = [:],
                    catalog: OpponentCatalog? = nil, formGallery: FormPrintGallery? = nil,
                    onFrame: @Sendable (LiveFrame) -> Void) throws -> Summary {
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
        var energy = EnergyCheck(costs: chargedMoveCosts)
        var shadow = ShadowBattler(costs: chargedMoveCosts, powers: chargedMovePowers, catalog: catalog)
        shadow.formGallery = formGallery
        let clicks = ((try? String(contentsOf: folder.appending(path: "clicks.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n")
            .compactMap { try? decoder.decode(ClickEntry.self, from: Data($0.utf8)) }
            .filter { $0.kind == "down" }
        var nextClick = 0
        let reader = BattleFrameReader(textMode: .inline)
        reader.requiresBattleHeaderForOpponent = true
        reader.noHeaderTextInterval = 0.2
        reader.readsHUD = true
        reader.spriteInterval = 0.3
        var current = (i: 0, t: 0.0)
        var live = LiveState()
        reader.onSprite = { print, _ in
            write(Line(i: current.i, t: current.t, kind: "sprite", print: FormPrintGallery.encode(print)))
            shadow.opponentSprite(print, at: current.t)
        }
        reader.onSnapshot = { snapshot in
            write(Line(i: current.i, t: current.t, kind: "snapshot", snapshot: snapshot))
            tally.add(snapshot, at: current.t)
            live.add(snapshot, at: current.t)
            switches.apply(snapshot, at: current.t)
            for note in switches.tracker.takeNotes() { live.event("switch: \(note)", at: current.t) }
            shields.tracker.apply(snapshot, at: current.t)
            for note in shields.tracker.takeNotes() { live.event("shield: \(note)", at: current.t) }
            energy.apply(snapshot, at: current.t)
            for note in energy.tracker.takeNotes() { live.event("energy: \(note)", at: current.t) }
            let calls = shadow.calls.count
            shadow.apply(snapshot, at: current.t)
            for call in shadow.calls[calls...] { live.event("shadow: would \(call.intended)", at: current.t) }
        }
        reader.onReading = { reading, icons, _ in
            guard let reading else { return }
            write(Line(i: current.i, t: current.t, kind: "opponent", name: reading.name, cp: reading.cp, icons: icons))
            let text = "\(reading.name)\(reading.cp.map { " CP \($0)" } ?? "")"
            tally.opponents.append("\(format(current.t)) \(text)")
            live.opponent = text
            shadow.opponentSeen(reading.name, cp: reading.cp, icons: icons, at: current.t)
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
                energy.click(x: x, y: y, at: click.t)
                shadow.click(x: x, y: y, at: click.t)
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
        energy.finish()
        shadow.commitPendingLabels()
        let text = tally.report(frames: processed, of: entries.count, elapsed: elapsed) + switches.report() + shields.report()
            + energy.report() + shadow.report() + opponentReport(shadow, catalog: catalog)
            + "\nScreen crop (bezel in pixels):\n" + (cropper.summary.isEmpty ? "  none found" : cropper.summary) + "\n"
        try? text.write(to: folder.appending(path: "replay-summary.txt"), atomically: true, encoding: .utf8)
        // Recomputed calls, kept apart from the live shadow.json (what the bot really did).
        try? shadow.traceJSON()?.write(to: folder.appending(path: "replay-shadow.json"))
        return Summary(text: text, frames: processed)
    }

    /// Re-runs only the trackers' checks (switches, shields, energy) over the snapshots a previous
    /// `run` saved in readings.jsonl — seconds instead of minutes, for tuning a tracker without
    /// re-reading the frames. Returns the checks' part of the summary. With `rereadButtons` the
    /// charged-move buttons are read again on every battle frame (no OCR, still quick), so a change
    /// to `ChargedButtonReader` can be scored the same way. With `videoTaps` the checks get the taps
    /// read off the frames' touch rings (`TouchRingReader`) instead of the recorded mouse clicks; with
    /// `noTaps`, none at all (what the human did then comes only from what the game shows).
    static func rescore(_ folder: URL, chargedMoveCosts: [String: Int] = [:], chargedMovePowers: [String: Int] = [:],
                        catalog: OpponentCatalog? = nil, advisor: BattleAdvisor? = nil, formGallery: FormPrintGallery? = nil,
                        rereadButtons: Bool = false, rereadHP: Bool = false,
                        videoTaps: Bool = false, noTaps: Bool = false,
                        decisionTrace: URL? = nil) async throws -> String {
        struct SavedLine: Decodable {
            var i: Int
            var t: Double
            var kind: String
            var header: Bool?
            var snapshot: BattleSnapshot?
            // kind == "opponent"
            var name: String?
            var cp: Int?
            var icons: [IconColor]?
            // kind == "sprite"
            var print: String?
        }
        let decoder = JSONDecoder()
        let entries = try String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? decoder.decode(FrameEntry.self, from: Data($0.utf8)) }
        guard !entries.isEmpty else { throw ReplayError.noFrames }
        let saved = try String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8)
            .split(separator: "\n")
            .compactMap { try? decoder.decode(SavedLine.self, from: Data($0.utf8)) }
        let clicks = ((try? String(contentsOf: folder.appending(path: "clicks.jsonl"), encoding: .utf8)) ?? "")
            .split(separator: "\n")
            .compactMap { try? decoder.decode(ClickEntry.self, from: Data($0.utf8)) }
            .filter { $0.kind == "down" }

        let trace: FileHandle?
        if let decisionTrace {
            // A replay export must never replace an original live trace or another policy's export.
            try Data().write(to: decisionTrace, options: .withoutOverwriting)
            trace = try FileHandle(forWritingTo: decisionTrace)
        } else {
            trace = nil
        }
        defer { try? trace?.close() }
        let traceEncoder = JSONEncoder()
        traceEncoder.outputFormatting = [.sortedKeys]
        var traceCount = 0

        // The phone's screen in the window: the cropper settles over a spread of frames.
        let source = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json"))) as? [String: Any])?["source"] as? String
        let cropper = ScreenCropper(style: source == "Device Hub" ? .deviceFrame : .uniformBezel)
        var size = (w: 0.0, h: 0.0), rect: CGRect?
        for entry in stride(from: 0, to: entries.count, by: max(1, entries.count / 25)).map({ entries[$0] }) {
            guard let frame = loadImage(folder.appending(path: entry.file)) else { continue }
            size = (Double(frame.width), Double(frame.height))
            rect = cropper.screenRect(in: frame) ?? rect
        }
        let screen = rect ?? CGRect(x: 0, y: 0, width: size.w, height: size.h)

        var switches = SwitchCheck(), shields = ShieldCheck(), energy = EnergyCheck(costs: chargedMoveCosts)
        var shadow = ShadowBattler(costs: chargedMoveCosts, powers: chargedMovePowers, catalog: catalog)
        if let advisor { shadow.use(advisor) }
        // ENDGAME_EVERY=<s>: ask for the win con this often (the live HUD: every 2 s); ENDGAME=off: never.
        if let every = ProcessInfo.processInfo.environment["ENDGAME_EVERY"].flatMap(Double.init) { shadow.endgameInterval = every }
        if ProcessInfo.processInfo.environment["ENDGAME"] == "off" { shadow.wantsEndgameAdvice = false }
        shadow.formGallery = formGallery
        switches.tracker.teamNames = shadow.switches.teamNames
        // What the HUD coach would be fed (`ShadowBattler.tracked`), every 10 s.
        var trackedLines: [String] = [], lastTracked = -100.0
        var tapLines: [String] = [], fastTaps = 0, lastTap: (action: ShadowBattler.Action, t: Double)?
        // Opponent Check's opponents, when the HUD saved them with the recording.
        // opponents.json is the HUD's knowledge at the END of the recording. A training
        // observation must not inherit unrevealed team members or moves from the future.
        if decisionTrace == nil, let data = try? Data(contentsOf: folder.appending(path: "opponents.json")),
           let known = try? JSONDecoder().decode([BattleKnownOpponent].self, from: data) {
            shadow.setKnownOpponents(known)
        }
        func writeTrace(_ snapshot: BattleSnapshot, at t: Double) throws {
            guard let trace else { return }
            let frame = shadow.decisionFrame(at: t, outcome: snapshot.result?.rawValue)
            var data = try traceEncoder.encode(frame)
            data.append(0x0A)
            try trace.write(contentsOf: data)
            traceCount += 1
        }
        /// The 3v3 shield rollouts and switch advice, run inline (the live HUD runs them in the background).
        func rollOut(at t: Double) async {
            guard let advisor else { return }
            if let request = shadow.takeRolloutRequest(), let advice = await advisor.shieldByRollout(request.situation) {
                shadow.refineShield(advice, throwIndex: request.throwIndex)
            }
            if let request = shadow.takePickRequest() {
                shadow.refinePick(await advisor.forcedPick(request.situation, fainted: request.fainted), callIndex: request.callIndex)
            }
            if let request = shadow.takeSwitchRequest() {
                let situation = request.situation
                let advice = await advisor.switchAdvice(situation)
                if ProcessInfo.processInfo.environment["SWITCH_ADVICE"] != nil {
                    print("\(BattleReplay.format(t)) switch advice vs \(situation.opponent): \(advice.map { "\($0.switchTo ?? "stay") — \($0.reason)" } ?? "none")")
                }
                shadow.refineSwitch(advice, id: request.id, at: t)
            }
            if let request = shadow.takeEndgameRequest() {
                let call = advisor.endgame(request.situation)
                // ENDGAME=1: each win con with the state it was worked out on; ENDGAME=2: and every choice, its
                // line, and the replies that beat it.
                if let level = ProcessInfo.processInfo.environment["ENDGAME"], level != "off" {
                    print("\(BattleReplay.format(t)) endgame: \(call.map { "\($0.text) [\($0.assumes)]" + ($0.energyNote.map { " — \($0)" } ?? "") } ?? "none")")
                    if let state = advisor.endgameState(request.situation) {
                        print("    state: \(EndgameSolver.summary(state))")
                        if level == "2" {
                            let analysis = EndgameSolver.analyze(state)
                            for o in analysis.options {
                                let beaten = o.refutations.map { r in
                                    (r.theyShield ? "shield, " : "") + (r.move.map { state.them.chargedMoves[$0].name } ?? "fast moves")
                                }
                                print("      \(EndgameSolver.describe(o.action, in: state)): \(o.outcome)"
                                      + (analysis.lines[o.action].map { " — " + $0.joined(separator: " → ") } ?? "")
                                      + (beaten.isEmpty ? "" : " — beaten by: " + beaten.joined(separator: "; ")))
                            }
                        }
                    }
                }
                shadow.refineEndgame(call, id: request.id, at: t)
            }
        }
        // The taps: the recorded mouse clicks moved onto the phone's screen, or (`videoTaps`) the
        // touch rings read off the frames, as a recording made on the phone itself would only have.
        var taps: [(t: Double, x: Double, y: Double)] = clicks.map {
            ($0.t, ($0.x * size.w - screen.minX) / screen.width, ($0.y * size.h - screen.minY) / screen.height)
        }
        if noTaps { taps = [] }
        if videoTaps {
            var detector = TapDetector()
            taps = entries.flatMap { entry -> [(t: Double, x: Double, y: Double)] in
                guard let frame = loadImage(folder.appending(path: entry.file)),
                      let buffer = BattleFrameReader.pixelBuffer(from: frame.cropping(to: screen) ?? frame) else { return [] }
                return detector.update(TouchRingReader.read(buffer), at: entry.t).map { ($0.t, $0.x, $0.y) }
            }.sorted { $0.t < $1.t }
        }
        var nextClick = 0
        let files = Dictionary(entries.map { ($0.i, $0.file) }, uniquingKeysWith: { a, _ in a })
        var labels: [MoveLabel] = []
        for line in saved {
            let t = line.t
            if line.kind == "opponent", let name = line.name { shadow.opponentSeen(name, cp: line.cp, icons: line.icons ?? [], at: t) }
            if line.kind == "sprite", let print = line.print.flatMap(FormPrintGallery.decode) { shadow.opponentSprite(print, at: t) }
            // A battle frame: read the buttons again where the names are (as `BattleFrameReader` does), and
            // the HP bars at full precision (the saved ones are rounded to fiftieths).
            if rereadButtons || rereadHP, line.kind == "frame" {
                guard line.header == true, rereadHP || !labels.isEmpty, let file = files[line.i],
                      let frame = loadImage(folder.appending(path: file)),
                      let buffer = BattleFrameReader.pixelBuffer(from: frame.cropping(to: screen) ?? frame) else { continue }
                var snapshot = BattleSnapshot(myIcons: [])
                if rereadButtons, !labels.isEmpty {
                    snapshot.chargedButtons = ChargedButtonReader.read(buffer, centres: labels.map { ($0.slot, $0.buttonX) })
                        .map { ChargedButton(slot: $0.slot, fill: ($0.fill * 50).rounded() / 50, ready: $0.ready) }
                    energy.apply(snapshot, at: t)
                }
                if rereadHP { snapshot.hpBars = HPBarReader.read(buffer) }
                shadow.apply(snapshot, at: t)
                await rollOut(at: t)
                try writeTrace(snapshot, at: t)
                continue
            }
            guard var snapshot = line.snapshot else { continue }
            // Readings saved before a change to the name filter may hold lines it now drops.
            if let moves = snapshot.chargedMoves {
                let kept = moves.filter { MoveLabel.isMoveName($0.name) }
                if kept.isEmpty, !moves.isEmpty { snapshot.chargedMoves = nil } else { snapshot.chargedMoves = kept; labels = kept }
            }
            while nextClick < taps.count, taps[nextClick].t <= t {
                let (tapT, x, y) = taps[nextClick]
                nextClick += 1
                switches.click(x: x, y: y, at: tapT)
                shields.click(x: x, y: y, at: tapT)
                energy.click(x: x, y: y, at: tapT)
                shadow.click(x: x, y: y, at: tapT)
            }
            switches.apply(snapshot, at: t)
            for note in switches.tracker.takeNotes() where ProcessInfo.processInfo.environment["SWITCH_NOTES"] != nil {
                print("\(BattleReplay.format(t)) switch: \(note)")
            }
            shields.tracker.apply(snapshot, at: t)
            _ = shields.tracker.takeNotes()
            if rereadButtons { snapshot.chargedButtons = nil }
            if rereadHP { snapshot.hpBars = nil }
            energy.apply(snapshot, at: t)
            _ = energy.tracker.takeNotes()
            shadow.apply(snapshot, at: t)
            await rollOut(at: t)
            try writeTrace(snapshot, at: t)
            // What a driving bot would tap (`BattleDriver`'s 2.5 s repeat guard; fast moves only counted).
            if let action = shadow.plannedAction(at: t) {
                if action == .fastMove {
                    fastTaps += 1
                } else if lastTap.map({ $0.action.key != action.key || t - $0.t >= 2.5 }) ?? true {
                    lastTap = (action, t)
                    tapLines.append(String(format: "%7.2fs ", t) + "\(action)")
                }
            }
            if t - lastTracked >= 10, shadow.switches.inBattle {
                lastTracked = t
                let k = shadow.tracked
                func pct(_ x: Double?) -> String { x.map { "\(Int(($0 * 100).rounded()))%" } ?? "?" }
                trackedLines.append(String(format: "%7.1fs ", t) + "you \(k.myName ?? "?") \(pct(k.myHP))"
                    + (k.myBenchHP.isEmpty ? "" : " (bench " + k.myBenchHP.sorted { $0.key < $1.key }.map { "\($0.key) \(pct($0.value))" }.joined(separator: ", ") + ")")
                    + " · them \(k.opponentName ?? "?") \(pct(k.opponentHP))")
            }
        }
        switches.finish()
        energy.finish()
        shadow.commitPendingLabels()
        if let decisionTrace {
            let metadata: [String: Any] = [
                "schemaVersion": 1, "status": "complete", "source": "reconstructedReplay",
                "recording": folder.lastPathComponent, "frames": traceCount,
                "hindsightOpponentsLoaded": false,
                "hasAdvisor": advisor != nil, "recordedClicksUsed": !noTaps && !videoTaps,
                "videoTapsUsed": videoTaps,
                "interpretation": "States and planned actions recomputed by replay; not historical bot decisions or training labels."
            ]
            try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
                .write(to: decisionTrace.appendingPathExtension("metadata.json"), options: .withoutOverwriting)
        }
        try? shadow.traceJSON()?.write(to: folder.appending(path: "replay-shadow.json"))
        return switches.report() + shields.report() + energy.report() + shadow.report() + opponentReport(shadow, catalog: catalog)
            + "\nTracked state for the HUD coach (every 10 s):\n" + trackedLines.map { "  " + $0 }.joined(separator: "\n") + "\n"
            + "\nBot taps if driving (\(fastTaps) snapshots with a fast-move tap due):\n" + tapLines.map { "  " + $0 }.joined(separator: "\n") + "\n"
    }

    /// The opponent model at each of their throws: every candidate fast move's energy (upper count)
    /// against what the throw cost, and what the model believes by the end of the battle.
    private static func opponentReport(_ shadow: ShadowBattler, catalog: OpponentCatalog?) -> String {
        let model = shadow.opponent
        var text = ""
        // Forms told apart by sprite: prints kept as labels, and votes among the forms still fitting.
        if !shadow.spriteLabels.isEmpty || !shadow.spriteVotes.isEmpty {
            text += "\nSprites (forms sharing a name):"
            for p in model.pokemon where shadow.spriteLabels[p.name] != nil || shadow.spriteVotes[p.name] != nil {
                let votes = (shadow.spriteVotes[p.name] ?? [:]).sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }
                text += "\n  \(p.name) → \(p.speciesName): labels \(shadow.spriteLabels[p.name] ?? 0)"
                    + (votes.isEmpty ? "" : ", votes " + votes.joined(separator: ", "))
            }
            text += "\n"
        }
        text += "\nOpponent model (energy at their throws, upper count − cost; * = believed fast move at the end):"
        guard catalog != nil else { return text + "\n  no catalog\n" }
        var covered = 0, priorCovered = 0, scored = 0, surpluses: [Double] = []
        for item in model.throwsAtUs {
            guard let p = model.pokemon.first(where: { PokemonNameMatching.matches($0.name, item.pokemon) }) else { continue }
            let best = p.ranked.first?.move.name
            let prior = p.candidates.max { $0.move.prior < $1.move.prior }?.move.name
            let cost = Double(item.cost ?? 0)
            let cells = zip(p.candidates, item.highs).map { c, high in
                "\(c.move.name == best ? "*" : "")\(c.move.name) \((high - cost).isFinite ? String(Int(high - cost)) : "?")"
            }
            if item.cost != nil {
                scored += 1
                if let i = p.candidates.firstIndex(where: { $0.move.name == best }), i < item.highs.count {
                    if item.highs[i] >= cost { covered += 1 }
                    if (item.highs[i] - cost).isFinite { surpluses.append(item.highs[i] - cost) }
                }
                if let i = p.candidates.firstIndex(where: { $0.move.name == prior }), i < item.highs.count, item.highs[i] >= cost { priorCovered += 1 }
            }
            text += "\n  " + format(item.t) + " \(item.pokemon): \(item.move ?? "unnamed") (\(item.cost.map(String.init) ?? "?")) · " + cells.joined(separator: ", ")
        }
        surpluses.sort()
        text += "\n  \(scored) throws with a cost: believed move could afford \(covered), most-used move \(priorCovered); "
            + "believed move's median surplus \(surpluses.isEmpty ? "—" : String(Int(surpluses[surpluses.count / 2])))"
        // Drops on our bar by matchup: what was read against each candidate's share.
        var matchups: [String: [(amount: Double, shares: [Double?])]] = [:], order: [String] = []
        for d in model.dropsUsed {
            let key = "\(d.pokemon) → \(d.mine ?? "?")\(d.mine.flatMap { catalog?.mySpecies($0) }.map { " (\($0))" } ?? "")"
            if matchups[key] == nil { order.append(key) }
            matchups[key, default: []].append((d.amount, d.shares))
        }
        for key in order {
            let drops = matchups[key]!
            let amounts = drops.map(\.amount).sorted()
            let name = String(key.prefix { $0 != " " })
            let names = model.pokemon.first { $0.name == name }?.candidates.map(\.move.name) ?? []
            let shares = zip(names, drops[0].shares).map { "\($0) \($1.map { String(format: "%.3f", $0) } ?? "?")" }
            text += "\n  drops \(key): \(drops.count), median \(String(format: "%.3f", amounts[amounts.count / 2])) ["
                + amounts.prefix(14).map { String(format: "%.3f", $0) }.joined(separator: " ") + "] vs " + shares.joined(separator: ", ")
        }
        // Effectiveness labels at the drops the candidates disagreed on: each candidate's expected label, and
        // what was read (— none, ? unknown).
        var labelGroups: [String: [String: Int]] = [:], labelOrder: [String] = []
        for check in model.labelChecks {
            let names = model.pokemon.first { $0.name == check.pokemon }?.candidates.map(\.move.name) ?? []
            let key = "\(check.pokemon) [" + zip(names, check.expected).map { "\($0) \($1)" }.joined(separator: ", ") + "]"
            if labelGroups[key] == nil { labelOrder.append(key) }
            labelGroups[key, default: [:]][check.seen, default: 0] += 1
        }
        for key in labelOrder {
            text += "\n  labels \(key): seen " + (labelGroups[key] ?? [:]).sorted { $0.key < $1.key }.map { "\($0.key)×\($0.value)" }.joined(separator: " ")
        }
        // The fast-move phase: each drop's (time since resume) mod the believed move's duration, in tenths.
        for duration in Set(model.dropPhases.map(\.duration)).sorted() where duration >= 1 {
            let phases = model.dropPhases.filter { $0.duration == duration }.map { $0.sinceResume.truncatingRemainder(dividingBy: duration) / duration }
            var bins = [Int](repeating: 0, count: 10)
            for p in phases where p.isFinite { bins[min(9, Int((p < 0 ? p + 1 : p) * 10))] += 1 }
            text += String(format: "\n  phase %.1fs moves (%d drops, since resume mod duration, tenths): ", duration, phases.count)
                + bins.map(String.init).joined(separator: " ")
        }
        // Consecutive drops in one stretch (time since resume increasing, same opponent): how many gaps are
        // within 0.15 s of a whole number of the believed move's duration (chance: 0.3 / duration).
        var fits = 0, gaps = 0, chance = 0.0
        for (a, b) in zip(model.dropPhases, model.dropPhases.dropFirst())
        where a.pokemon == b.pokemon && b.sinceResume > a.sinceResume && a.duration == b.duration && a.duration >= 1 {
            let gap = b.sinceResume - a.sinceResume, k = (gap / a.duration).rounded()
            gaps += 1
            chance += min(1, 0.3 / a.duration)
            if k >= 1, abs(gap - k * a.duration) <= 0.15 { fits += 1 }
        }
        text += "\n  drop gaps on a whole number of moves: \(fits) of \(gaps) (chance \(Int(chance.rounded())))"
        for p in model.pokemon {
            let ranked = p.ranked.prefix(3).map { "\($0.move.name) \($0.probability.isFinite ? String(Int(($0.probability * 100).rounded())) : "?")%" }
            text += "\n  \(p.name)\(p.species == nil ? " (species not found)" : ""): " + ranked.joined(separator: ", ")
                + (p.seenMoves.isEmpty ? "" : " · threw " + p.seenMoves.joined(separator: ", "))
        }
        return text + "\n"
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
                let agree = zip(prompt.options, bench).allSatisfy { option, slot in slot.name.map { PokemonNameMatching.matches(option.name, $0) } ?? false }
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
                    if PokemonNameMatching.matches(predicted, outcome) { right += 1; verdict = "ok \(predicted)" } else {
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

    /// Runs `EnergyTracker` beside the readers and checks it against the recorded clicks. Players spam
    /// taps on a charged button while charging (a tap anywhere is a fast move), so the move goes off at the
    /// first tap after it's ready: a tap the tracker calls ready must be followed by the buttons hiding
    /// for our throw, and one it calls not ready by nothing. Also compares the energy before and after
    /// each hide (our throw: down by the cost; theirs: unchanged).
    private struct EnergyCheck {
        var tracker: EnergyTracker
        private var open: [Tap] = []
        private var taps: [Tap] = []
        private var hides: [Hide] = []
        /// A hide waiting for the energy to be read again after the buttons are back.
        private var pendingHide: Int?
        /// A hide that looks like our throw, until it's clear it wasn't the opponent's.
        private var pendingThrow: Int?

        struct Tap {
            var t: Double
            var slot: Int
            var move: String
            var cost: Int?
            /// The tracker's calls at the tap: the ready ring, and enough energy.
            var ready: Bool
            var charged: Bool
            var energy: Double?
            var fill: Double?
            var outcome: Outcome?
        }

        enum Outcome { case threw, theirThrow, nothing, unclear }

        struct Hide {
            var t: Double
            /// The moves on the buttons, to check the same Pokémon is out when they're back.
            var moves: [String]
            var energyBefore: Double?
            /// Every button was full: the energy before was at least `energyBefore`.
            var beforeIsFloor = false
            /// The tap that threw, if it was ours.
            var tap: Tap?
            var theirs = false
            var energyAfter: Double?
        }

        /// The buttons go 0.3–1.4 s after the tap that throws (the button stays swollen ~0.5 s, then the
        /// text pass needs a few frames to see the names go), so the throw is a tap at least `minDelay`
        /// before the hide and no more than `maxDelay`.
        static let minDelay = 0.3
        static let maxDelay = 1.5
        /// Taps this soon before the throwing one, or after it, may have been it instead (taps come every
        /// ~0.17 s): they aren't scored.
        static let unclearBefore = 0.5
        /// A shield prompt this soon after the hide means it was the opponent's move.
        static let theirWindow = 3.0

        init(costs: [String: Int]) {
            tracker = EnergyTracker(costs: costs)
        }

        mutating func click(x: Double, y: Double, at t: Double) {
            guard tracker.showing(at: t) else { return }
            // Within a ready (swollen) button's radius of its centre: 0.0975 of the width, ~0.045 of the height.
            guard abs(y - ChargedButtonReader.centreY) < 0.045,
                  let move = tracker.moves.min(by: { abs($0.x - x) < abs($1.x - x) }),
                  abs(move.x - x) < 0.0975 else { return }
            open.append(Tap(t: t, slot: move.slot, move: move.name, cost: move.cost, ready: tracker.isReady(move.slot),
                            charged: tracker.isCharged(move.slot), energy: tracker.energy, fill: tracker.fill[move.slot]))
        }

        mutating func apply(_ s: BattleSnapshot, at t: Double) {
            // The energy before only counts if this showing of the buttons measured it (not one carried over).
            let wasShowing = !tracker.moves.isEmpty, floorOnly = tracker.energyIsLowerBound
            let before = tracker.estimatedAt == nil ? nil : tracker.energy
            let movesBefore = tracker.moves.map(\.name)
            tracker.apply(s, at: t)
            if wasShowing, tracker.moves.isEmpty {
                var hide = Hide(t: t, moves: movesBefore, energyBefore: before, beforeIsFloor: floorOnly)
                // Which tap threw can't be told exactly: the first in the window on a ringed button, else the last.
                let window = open.filter { t - $0.t >= Self.minDelay && t - $0.t <= Self.maxDelay }
                let thrower = window.first(where: \.ready) ?? window.last
                for var tap in open {
                    if let thrower, tap.t == thrower.t { tap.outcome = .threw; hide.tap = tap }
                    else if let thrower, tap.t > thrower.t || thrower.t - tap.t < Self.unclearBefore { tap.outcome = .unclear }
                    else { tap.outcome = .nothing }
                    taps.append(tap)
                }
                open = []
                hides.append(hide)
                pendingHide = hides.count - 1
                if hide.tap != nil { pendingThrow = hides.count - 1 }
            }
            // Our throw, as the bot would know it: once it's clear it wasn't theirs (no shield prompt
            // in time, or the buttons are back), take its cost off.
            if let i = pendingThrow, hides[i].theirs { pendingThrow = nil }
            if let i = pendingThrow, t - hides[i].t > Self.theirWindow || !tracker.moves.isEmpty, let tap = hides[i].tap {
                tracker.noteThrow(slot: tap.slot)
                pendingThrow = nil
            }
            if let prompt = s.shieldPrompt, prompt == .incoming || prompt == .offer || prompt == .noneLeft,
               let last = hides.indices.last, t - hides[last].t <= Self.theirWindow, !hides[last].theirs {
                hides[last].theirs = true
                if let tap = hides[last].tap, let i = taps.lastIndex(where: { $0.t == tap.t }) { taps[i].outcome = .theirThrow }
            }
            // The first estimate once the buttons are back, if the same Pokémon (same moves) is still out.
            if let i = pendingHide, tracker.estimatedAt != nil {
                let same = tracker.moves.allSatisfy { move in hides[i].moves.contains { EnergyTracker.sameMove($0, move.name) } }
                if same { hides[i].energyAfter = tracker.energy }
                pendingHide = nil
            }
            let stale = open.filter { t - $0.t > Self.maxDelay }
            open.removeAll { t - $0.t > Self.maxDelay }
            taps += stale.map { var tap = $0; tap.outcome = .nothing; return tap }
        }

        mutating func finish() {
            taps += open.map { var tap = $0; tap.outcome = .nothing; return tap }
            open = []
        }

        func report() -> String {
            func e(_ v: Double?) -> String { v.map { String(format: "%.0f", $0) } ?? "?" }
            let scored = taps.filter { $0.outcome == .threw || $0.outcome == .nothing }.sorted { $0.t < $1.t }
            func line(_ tap: Tap) -> String {
                "\(BattleReplay.format(tap.t)) \(tap.move) (\(tap.cost.map(String.init) ?? "?")): energy \(e(tap.energy))"
                    + (tap.fill.map { String(format: ", fill %.2f", $0) } ?? "")
            }
            func counts(_ call: (Tap) -> Bool, _ name: String) -> (String, [Tap], [Tap]) {
                let yesThrew = scored.filter { call($0) && $0.outcome == .threw }.count
                let yesNothing = scored.filter { call($0) && $0.outcome == .nothing }
                let noThrew = scored.filter { !call($0) && $0.outcome == .threw }
                let noNothing = scored.filter { !call($0) && $0.outcome == .nothing }.count
                return ("\(name): \(yesThrew) yes → threw, \(noNothing) no → nothing, \(yesNothing.count) yes but nothing, \(noThrew.count) no but threw",
                        yesNothing, noThrew)
            }
            let ready = counts(\.ready, "Ready (ring)"), charged = counts(\.charged, "Charged (energy)")
            // How long before each throw the energy said it was enough.
            var leads: [String] = []
            for hide in hides {
                guard let tap = hide.tap, !hide.theirs else { continue }
                let same = scored.filter { $0.slot == tap.slot && $0.t <= tap.t && tap.t - $0.t < 20 }.reversed()
                var first = tap.t
                for other in same { if other.charged { first = other.t } else { break } }
                leads.append(String(format: "%.1f", tap.t - first))
            }
            var offs: [Double] = []
            let hideLines = hides.map { hide -> String in
                var parts = [BattleReplay.format(hide.t)]
                if hide.theirs { parts.append("their throw") }
                else if let tap = hide.tap { parts.append("our \(tap.move)\(tap.ready ? "" : " (not ringed)")") }
                else { parts.append("no tap (switch / faint / missed)") }
                parts.append("energy \(hide.beforeIsFloor ? "≥" : "")\(e(hide.energyBefore)) → \(e(hide.energyAfter))")
                if let before = hide.energyBefore, let after = hide.energyAfter, !hide.beforeIsFloor {
                    let expected = hide.theirs ? before : (hide.tap?.cost).map { max(0, before - Double($0)) }
                    if let expected {
                        parts.append(String(format: "expected %.0f, off by %+.0f", expected, after - expected))
                        offs.append(after - expected)
                    }
                }
                return parts.joined(separator: " · ")
            }
            func section(_ title: String, _ items: [String]) -> String {
                "\n\(title) (\(items.count)):\n" + (items.isEmpty ? "  —" : items.map { "  " + $0 }.joined(separator: "\n"))
            }
            let unclear = taps.filter { $0.outcome == .unclear }.count, theirs = taps.filter { $0.outcome == .theirThrow }.count
            let meanOff = offs.isEmpty ? "—" : String(format: "%+.1f (|mean| %.1f)", offs.reduce(0, +) / Double(offs.count),
                                                      offs.map(abs).reduce(0, +) / Double(offs.count))
            return "\nCharged-button taps (\(scored.count) scored; \(unclear) next to a throw and \(theirs) beside theirs not scored):\n"
                + "  \(ready.0)\n  \(charged.0)\n"
                + "Charged before each throw by (s): \(leads.isEmpty ? "—" : leads.joined(separator: ", "))\n"
                + "Energy after a hide vs expected (not counting full buttons before): \(meanOff)"
                + section("Ringed but nothing", ready.1.map(line))
                + section("Threw without the ring", ready.2.map(line))
                + section("Charged but nothing", charged.1.map(line))
                + section("Threw while not charged", charged.2.map(line))
                + section("Buttons hidden", hideLines)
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
