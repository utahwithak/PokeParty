//
//  ScreenCoachSource.swift
//  PokeParty
//
//  Feeds the Battle HUD from the Mac's own view of the phone — iPhone
//  Mirroring, or Device Hub's View Screen (which also lets you play on the
//  phone itself) — instead of the iPhone app's screen stream. Frames go
//  through the same `BattleFrameReader` the practice battler uses (via
//  `ShadowReader`); its snapshots and opponent readings are handed to the
//  HUD's `PhoneLinkServer` as if a phone had sent them, so the coach and
//  Opponent Check need no changes. A `ShadowBattler` runs beside them for the
//  "would do" card. Nothing is tapped and no clicks are needed: what you did
//  is read from what the game shows next.
//
//  With `records` on, the frames and your clicks in the window are also saved
//  as a Battle Recorder session (same folder and format, so it shows in the
//  recorder's list and replays like any other), plus the shadow calls, the
//  team (team.json) and Opponent Check's opponents (opponents.json).
//
//  Non-App Store builds only, like the practice battler.
//

#if os(macOS) && BETA_SCAN

import BattleTracking
import BattleObservation
import BattleCore
import Foundation

@MainActor
@Observable
final class ScreenCoachSource {
    /// Which window to read.
    var target = ScreenScanner.CaptureTarget.iPhoneMirroring
    var source: ScreenScanner.CaptureSource { target.source }
    /// Also save the session as a Battle Recorder recording.
    var records = false
    /// The bot taps: the shadow battler's decisions are carried out on the phone (`BattleDriver`).
    var drives = false
    /// What the driver did last, or why it stopped.
    private(set) var driverStatus: String?
    private(set) var isRunning = false
    /// Frames saved this session (when recording).
    private(set) var recordedFrames = 0
    /// The recording was closed when the battle ended (reading goes on).
    private(set) var recordingSaved = false
    private(set) var errorMessage: String?
    /// The shadow battler's call right now ("Throw PSYSHOCK"); nil: fast moves.
    private(set) var shadowIntent: String?
    /// The learned battle net's call beside it ("Shield · 98%"); shown only, never acted on.
    private(set) var netIntent: String?
    /// Its calls this session, newest first.
    private(set) var shadowCalls: [ShadowBattler.Call] = []
    /// The opponent model's line for the opponent on the field (fast move, energy).
    private(set) var opponentLine: String?
    /// Who the bot would switch to in the matchup on screen (`ShadowBattler.adviceSwitchTarget`); nil: stay.
    private(set) var botSwitchTarget: String?
    /// The win con once their remaining team is known (`ShadowBattler.endgameCall`).
    private(set) var endgameCall: EndgameSolver.Call?
    /// The form the opponent model settled on for each opponent seen (sprite votes, moves, CP, type icons),
    /// as its species name with the form ("Palkia (Origin)"), by `OpponentCatalog.key` of the name on screen.
    private(set) var opponentForms: [String: String] = [:]
    /// Our Pokémon's energy as read off the buttons, each by its charged moves (see `EnergyTracker.energies`).
    @ObservationIgnored var onEnergy: (([(moves: [String], energy: Double)]) -> Void)?
    /// HP and who's out, as the trackers see them, for the HUD coach's inputs.
    @ObservationIgnored var onTracked: ((ShadowBattler.Tracked) -> Void)?
    /// Each action the bot taps (not fast moves) with its reason, for the battle log.
    @ObservationIgnored var onBotAction: ((String) -> Void)?
    /// Every revealed opponent's estimated energy (`OpponentTracker`), by the name read off the screen.
    @ObservationIgnored var onOpponentEnergy: (([OpponentTracker.Estimate]) -> Void)?

    private let scanner = ScreenScanner()
    private var task: Task<Void, Never>?
    private let adviceTasks = CoachingTasks()
    private var reader: ShadowReader?
    private var shadow: ShadowBattler?
    private var startUptime: TimeInterval = 0
    private var writer: RecordingWriter?
    private var decisionFrames: [BattleDecisionFrame] = []
    private var lastDecisionAt: TimeInterval = -100
    private var lastDecisionAction: BattleDecisionFrame.Action?
    private var lastDecisionOutcome: String?
    /// When the result screen was first read this session (the recording closes `recordingTail` after).
    private var battleEndedAt: TimeInterval?
    /// The recording runs on this long past the result screen, so it has the result.
    static let recordingTail: TimeInterval = 3
    private var advisor: BattleAdvisor?
    @ObservationIgnored private lazy var driver: BattleDriver = {
        let driver = BattleDriver(scanner: scanner)
        driver.onChange = { [weak self, unowned driver] in
            self?.driverStatus = driver.isDriving ? (driver.lastAction.map { "Driving · \($0)" } ?? "Driving") : driver.stopReason.map { "Stopped: \($0)" }
        }
        return driver
    }()
    private let clicks = WindowClickMonitor()

    /// Starts reading the window into `link`. `moves` gives the charged moves' costs and powers;
    /// `catalog` the opponent model's species and damage; `advisor` the shield and throw calls for the
    /// HUD's team. `team` is saved with a recording (team.json), for scoring it offline.
    func start(into link: PhoneLinkServer, moves: some Collection<Move>, catalog: OpponentCatalog?,
               advisor: BattleAdvisor? = nil, team: [TeamMember] = []) {
        guard !isRunning else { return }
        let sessionID = adviceTasks.startSession()
        errorMessage = nil
        shadowIntent = nil
        netIntent = nil
        shadowCalls = []
        opponentLine = nil
        endgameCall = nil
        opponentForms = [:]
        let charged = moves.filter { $0.energy > 0 }
        shadow = ShadowBattler(
            costs: Dictionary(charged.map { (EnergyTracker.key($0.name), $0.energy) }, uniquingKeysWith: { a, _ in a }),
            powers: Dictionary(charged.map { (EnergyTracker.key($0.name), $0.power) }, uniquingKeysWith: { a, _ in a }),
            catalog: catalog)
        if let advisor { shadow?.use(advisor) }
        shadow?.formGallery = FormGalleryStore.snapshot()
        self.advisor = advisor
        driver.moveTypes = Dictionary(charged.map { (EnergyTracker.key($0.name), $0.type) }, uniquingKeysWith: { a, _ in a })
        // The steering log goes in the recording (strokes.jsonl). Its times are uptime; each stroke's first line
        // gives the recording's start on that clock (subtract it for frames.jsonl's `t`).
        driver.onStrokeLog = { [weak self] lines in
            guard let self, let folder = writer?.folder, !lines.isEmpty else { return }
            let url = folder.appending(path: "strokes.jsonl")
            let text = (["{\"startUptime\":\(startUptime)}"] + lines).joined(separator: "\n") + "\n"
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
        }
        driver.onAction = { [weak self] note in
            guard let self, adviceTasks.sessionID == sessionID else { return }
            onBotAction?(note)
        }
        driver.onDecisionInput = { [weak self] frame in
            guard let self, adviceTasks.sessionID == sessionID, writer != nil else { return }
            decisionFrames.append(frame)
        }
        decisionFrames = []
        lastDecisionAt = -100
        lastDecisionAction = nil
        lastDecisionOutcome = nil
        let reader = ShadowReader(source: source)
        startUptime = ProcessInfo.processInfo.systemUptime
        recordedFrames = 0
        recordingSaved = false
        battleEndedAt = nil
        writer = nil
        if records {
            let started = Date()
            do {
                writer = try RecordingWriter(folder: BattleRecorderModel.sessionFolder(started: started, name: "HUD"),
                                             name: "HUD", started: started, source: source.rawValue)
            } catch {
                errorMessage = "Couldn't create the recording folder: \(error.localizedDescription)"
            }
            if let writer, let data = try? JSONEncoder().encode(team) {
                try? data.write(to: writer.folder.appending(path: "team.json"))
            }
        }
        reader.onSnapshot = { [weak self, weak link] snapshot, t in
            guard let self, adviceTasks.sessionID == sessionID else { return }
            link?.receiveLocally(.snapshot(snapshot))
            let battleNumber = shadow?.switches.battleNumber
            shadow?.apply(snapshot, at: t - startUptime)
            if shadow?.switches.battleNumber != battleNumber || shadow?.switches.inBattle != true {
                adviceTasks.cancelAll()
            }
            if shadow?.switches.inBattle == true {
                rollOutShield()
                adviseSwitch(at: t - startUptime)
                adviseEndgame()
            }
            if writer != nil, let shadow {
                let frame = shadow.decisionFrame(at: t - startUptime, outcome: snapshot.result?.rawValue)
                // Two observations a second plus every changed action/result. Input attempts are logged separately.
                if frame.t - lastDecisionAt >= 0.5 || frame.action != lastDecisionAction
                    || frame.outcome != lastDecisionOutcome {
                    decisionFrames.append(frame)
                    lastDecisionAt = frame.t
                    lastDecisionAction = frame.action
                    lastDecisionOutcome = frame.outcome
                }
            }
            if driver.isDriving, shadow != nil, let reader = self.reader {
                driver.step(&shadow!, snapshot: snapshot, reader: reader, at: t - startUptime)
            }
            publish()
            if snapshot.chargedButtons != nil || snapshot.chargedMoves != nil, let energies = shadow?.energy.energies {
                onEnergy?(energies)
            }
            if let estimates = shadow?.opponent.estimates(at: t - startUptime) { onOpponentEnergy?(estimates) }
            if let tracked = shadow?.tracked { onTracked?(tracked) }
            // The battle's over: close the recording once the result has had a moment on screen.
            if writer != nil {
                if snapshot.result != nil, battleEndedAt == nil { battleEndedAt = t }
                if let end = battleEndedAt, t - end >= Self.recordingTail {
                    recordingSaved = true
                    Task { await self.finishRecording() }
                }
            }
        }
        reader.onSprite = { [weak self] print, t in
            guard let self, adviceTasks.sessionID == sessionID else { return }
            shadow?.opponentSprite(print, at: t - startUptime)
        }
        reader.onOpponent = { [weak self, weak link] reading, icons, t in
            guard let self, adviceTasks.sessionID == sessionID else { return }
            link?.receiveLocally(.opponent(name: reading.name, cp: reading.cp, icons: icons))
            shadow?.opponentSeen(reading.name, cp: reading.cp, icons: icons, at: t - startUptime)
        }
        self.reader = reader
        isRunning = true
        link.receiveLocally(.hello(deviceName: target.name))

        let target = target
        task = Task { [weak self] in
            guard let self else { return }
            do {
                await scanner.use(target)
                try Task.checkCancellation()
                if drives {
                    do { try await driver.start() } catch { errorMessage = "Couldn't take the input: \(error.localizedDescription)" }
                }
                try Task.checkCancellation()
                if self.writer != nil { await startClicks() }
                // 30 fps for the minigame's bubbles (they move ~0.5 of the screen a second); the readers take every
                // third (`ShadowReader.fullInterval`) and the recording 10 fps, as before.
                var lastWritten = -100.0
                for try await image in try await scanner.startFrameStream(framesPerSecond: 30) {
                    reader.submit(image)
                    let now = ProcessInfo.processInfo.systemUptime
                    // `self.writer`: it's gone once the battle-end close has run.
                    if let writer = self.writer, now - lastWritten >= ShadowReader.fullInterval {
                        lastWritten = now
                        // The stream keeps only the newest frame, so a slow write drops frames instead of falling behind.
                        if await writer.write(image, at: ProcessInfo.processInfo.systemUptime - startUptime) { recordedFrames += 1 }
                        if recordedFrames % 20 == 1 { await refreshWindow() }
                    }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
            adviceTasks.stopSession()
            shadow?.commitPendingLabels()
            FormGalleryStore.save(learningFrom: shadow?.formGallery)
            await finishRecording()
            isRunning = false
            self.reader?.stop()
            self.reader = nil
            link.endLocal()
        }
    }

    func stop() {
        adviceTasks.stopSession()
        driver.stop()
        reader?.stop()
        task?.cancel()
        task = nil
        shadow?.commitPendingLabels()
        FormGalleryStore.save(learningFrom: shadow?.formGallery)
    }

    /// A throw at us: the 3v3 shield rollouts run in the background (well under the ~1.3 s before the
    /// offer shows) and replace the quick call when they land.
    private func rollOutShield() {
        guard let advisor, let request = shadow?.takeRolloutRequest() else { return }
        adviceTasks.submit(.shield, operation: { await advisor.shieldByRollout(request.situation) }) { [weak self] advice in
            guard let self, let advice else { return }
            shadow?.refineShield(advice, throwIndex: request.throwIndex)
            publish()
        }
    }

    /// The opponents as Opponent Check has them: their movesets and shadow status go to the shield and throw
    /// sims, and a fast move picked by hand (`confirmedFast`, species ids) replaces the opponent model's guess.
    func setOpponents(_ opponents: [TeamMember], confirmedFast: Set<String>, store: RankingsStore) {
        let known = opponents.compactMap { m -> BattleKnownOpponent? in
            guard let species = store.pokemonById[m.speciesId] else { return nil }
            return BattleKnownOpponent(
                speciesId: m.speciesId, speciesName: species.speciesName,
                fastMoveId: m.fastMoveId, fastMoveName: store.movesById[m.fastMoveId]?.name,
                fastConfirmed: confirmedFast.contains(m.speciesId),
                chargedMoveIds: m.chargedMoveIds, shadow: m.shadow)
        }
        shadow?.setKnownOpponents(known)
    }

    /// A form picked by hand in Opponent Check (species id): the opponent model takes it, and the sprites
    /// seen of it become labelled prints.
    func formPicked(_ speciesId: String, store: RankingsStore) {
        guard let name = store.pokemonById[speciesId]?.speciesName else { return }
        shadow?.formPicked(speciesId, screenName: OpponentCatalog.screenName(name))
    }

    /// "Next game": drops the bot's opponents and advice (in flight too) so nothing carries into the next battle.
    func newGame() {
        adviceTasks.cancelAll()
        shadow?.startNextGame()
        publish()
    }

    /// Stay-or-switch advice while a switch is possible (`BattleAdvisor.switchAdvice`), in the background.
    private func adviseSwitch(at t: TimeInterval) {
        guard let advisor else { return }
        if let request = shadow?.takePickRequest() {
            let situation = request.situation, fainted = request.fainted
            adviceTasks.submit(.pick, operation: { await advisor.forcedPick(situation, fainted: fainted) }) { [weak self] advice in
                self?.shadow?.refinePick(advice, callIndex: request.callIndex)
                self?.publish()
            }
        }
        guard let request = shadow?.takeSwitchRequest() else { return }
        let situation = request.situation
        adviceTasks.submit(.switchAdvice, operation: { await advisor.switchAdvice(situation) }) { [weak self] advice in
            guard let self else { return }
            shadow?.refineSwitch(advice, id: request.id, at: ProcessInfo.processInfo.systemUptime - startUptime)
            publish()
        }
    }

    /// Search the known remaining team (`BattleAdvisor.endgame`) in the background.
    private func adviseEndgame() {
        guard let advisor, let request = shadow?.takeEndgameRequest() else { return }
        let situation = request.situation
        adviceTasks.submit(.endgame, operation: { advisor.endgame(situation) }) { [weak self] call in
            guard let self else { return }
            shadow?.refineEndgame(call, id: request.id, at: ProcessInfo.processInfo.systemUptime - startUptime)
            publish()
        }
    }

    // MARK: - Recording

    private func startClicks() async {
        clicks.onClick = { [weak self] kind, x, y in
            guard let self, let writer else { return }
            let t = ProcessInfo.processInfo.systemUptime - startUptime
            Task { await writer.logClick(kind: kind, x: x, y: y, at: t) }
            // Taps through Mirroring tell the shadow battler what you did sooner than the screen does. (While the
            // bot drives, these are its own taps, which it has already told the shadow battler about.)
            if kind == "down", !driver.isDriving, let point = reader?.screenPoint(windowX: x, y: y) {
                shadow?.click(x: point.x, y: point.y, at: t)
                publish()
            }
        }
        await clicks.start(scanner)
        await refreshWindow()
    }

    private func refreshWindow() async {
        await clicks.refresh(scanner)
        if let frame = clicks.windowFrame { await writer?.setWindowSize(frame.size) }
    }

    private func finishRecording() async {
        clicks.stop()
        // Taken first, so a second call (the battle-end close, then the session's end) does nothing.
        guard let writer else { return }
        self.writer = nil
        let frames = decisionFrames
        decisionFrames = []
        let appBuild = "\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))"
        await writer.writeDecisions(frames, appBuild: appBuild)
        _ = await writer.finish(at: Date())
        if let shadow {
            try? shadow.report().write(to: writer.folder.appending(path: "shadow.txt"), atomically: true, encoding: .utf8)
            try? shadow.traceJSON()?.write(to: writer.folder.appending(path: "shadow.json"))
            // What Opponent Check had by the end, so a replay scores with the same knowledge.
            if let data = try? JSONEncoder().encode(shadow.knownOpponents) {
                try? data.write(to: writer.folder.appending(path: "opponents.json"))
            }
        }
    }

    private func publish() {
        guard let shadow else { return }
        if shadowIntent != shadow.intent { shadowIntent = shadow.intent }
        if netIntent != shadow.netIntent { netIntent = shadow.netIntent }
        let calls = Array(shadow.calls.reversed())
        if shadowCalls != calls { shadowCalls = calls }
        let line = shadow.opponentLine(at: ProcessInfo.processInfo.systemUptime - startUptime)
        if opponentLine != line { opponentLine = line }
        if botSwitchTarget != shadow.adviceSwitchTarget { botSwitchTarget = shadow.adviceSwitchTarget }
        if endgameCall != shadow.endgameCall?.call { endgameCall = shadow.endgameCall?.call }
        let forms = Dictionary(shadow.opponent.pokemon.compactMap { p in
            p.species.map { (OpponentCatalog.key(p.name), $0.name) }
        }, uniquingKeysWith: { _, newer in newer })
        if opponentForms != forms { opponentForms = forms }
    }
}

#endif
