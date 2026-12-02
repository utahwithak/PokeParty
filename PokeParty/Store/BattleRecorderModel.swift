//
//  BattleRecorderModel.swift
//  PokeParty
//
//  Battle Recorder: phase 1 of the practice battler (docs/PLAN_practice_battler.md).
//  Saves the iPhone Mirroring window to disk while a battle is played by hand,
//  so the readers can be scored and the classifiers trained offline.
//
//  A session is a folder in Application Support/PokeParty/Recordings:
//    frames/000001.jpg …   one JPEG per captured frame
//    frames.jsonl          {"i","t","file","w","h"} per frame
//    clicks.jsonl          {"t","kind","x","y"} per mouse event inside the window,
//                          x/y as fractions of the window (top-left origin), the
//                          same space `ScreenScanner.tapMirroring` takes
//    session.json          name, start/end, counts, window size
//  `t` is seconds since the session started, shared by both files.
//
//  Non-App Store builds only, like Beta Scan.
//

#if os(macOS) && BETA_SCAN

import BattleTracking
import BattleCore
import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Writes one recording session's files off the main actor.
actor RecordingWriter {
    struct Summary: Codable, Sendable {
        var name: String
        var started: Date
        var ended: Date?
        var frames: Int
        var clicks: Int
        var windowWidth: Double
        var windowHeight: Double
        /// Which window was captured ("iPhone Mirroring" / "Device Hub"); nil on older sessions.
        var source: String? = nil
        /// Optional for compatibility with recordings made before decision traces.
        var decisionFrames: Int? = nil
        var decisionWriteFailures: Int? = nil
        var appBuild: String? = nil
    }

    let folder: URL
    private let framesFolder: URL
    private let frameLog: FileHandle
    private let clickLog: FileHandle
    private let decisionLog: FileHandle
    private var summary: Summary

    init(folder: URL, name: String, started: Date, source: String) throws {
        self.folder = folder
        framesFolder = folder.appending(path: "frames", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: framesFolder, withIntermediateDirectories: true)
        let frameURL = folder.appending(path: "frames.jsonl")
        let clickURL = folder.appending(path: "clicks.jsonl")
        FileManager.default.createFile(atPath: frameURL.path, contents: nil)
        FileManager.default.createFile(atPath: clickURL.path, contents: nil)
        frameLog = try FileHandle(forWritingTo: frameURL)
        clickLog = try FileHandle(forWritingTo: clickURL)
        let decisionURL = folder.appending(path: "decisions.jsonl")
        FileManager.default.createFile(atPath: decisionURL.path, contents: nil)
        decisionLog = try FileHandle(forWritingTo: decisionURL)
        summary = Summary(name: name, started: started, frames: 0, clicks: 0, windowWidth: 0, windowHeight: 0, source: source)
    }

    /// Encodes `image` as JPEG and logs it. Returns false if encoding failed.
    func write(_ image: CGImage, at t: TimeInterval) -> Bool {
        let index = summary.frames + 1
        let file = String(format: "%06d.jpg", index)
        let url = framesFolder.appending(path: file)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return false }
        summary.frames = index
        append(["i": index, "t": Self.rounded(t), "file": "frames/\(file)", "w": image.width, "h": image.height], to: frameLog)
        return true
    }

    func logClick(kind: String, x: Double, y: Double, at t: TimeInterval) {
        summary.clicks += 1
        append(["t": Self.rounded(t), "kind": kind, "x": Self.rounded(x), "y": Self.rounded(y)], to: clickLog)
    }

    func setWindowSize(_ size: CGSize) {
        summary.windowWidth = size.width
        summary.windowHeight = size.height
    }

    /// Called with a completed trace off the main actor, before closing the recording.
    func writeDecisions(_ frames: [BattleDecisionFrame], appBuild: String) {
        summary.appBuild = appBuild
        summary.decisionFrames = 0
        summary.decisionWriteFailures = 0
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        for frame in frames {
            do {
                var data = try encoder.encode(frame)
                data.append(0x0A)
                try decisionLog.write(contentsOf: data)
                summary.decisionFrames = (summary.decisionFrames ?? 0) + 1
            } catch {
                summary.decisionWriteFailures = (summary.decisionWriteFailures ?? 0) + 1
            }
        }
    }

    /// Flushes and closes the logs and writes session.json.
    func finish(at ended: Date) -> Summary {
        summary.ended = ended
        try? frameLog.close()
        try? clickLog.close()
        try? decisionLog.close()
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(summary) {
            try? data.write(to: folder.appending(path: "session.json"))
        }
        return summary
    }

    private func append(_ object: [String: Any], to handle: FileHandle) {
        guard var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return }
        data.append(0x0A)
        try? handle.write(contentsOf: data)
    }

    /// Millisecond precision keeps the logs readable.
    private static func rounded(_ value: Double) -> Double { (value * 1000).rounded() / 1000 }
}

/// Mouse events that land in the captured window (iPhone Mirroring / Device Hub), as fractions of
/// the window (top-left origin) — what a recording's clicks.jsonl holds. A global monitor only sees
/// events going to other apps, which is exactly what playing through the window produces; it needs
/// the Accessibility permission the Beta Scan tools already ask for.
@MainActor
final class WindowClickMonitor {
    /// kind is "down", "up" or "drag".
    var onClick: (_ kind: String, _ x: Double, _ y: Double) -> Void = { _, _, _ in }
    /// The window's frame in global display coordinates (top-left origin).
    private(set) var windowFrame: CGRect?
    private var monitor: Any?

    func start(_ scanner: ScreenScanner) async {
        await refresh(scanner)
        _ = await scanner.hasAccessibilityAccess(prompt: true)
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .leftMouseDragged]) { [weak self] event in
            // NSEvent.mouseLocation is bottom-left origin; the window frame is top-left.
            let location = NSEvent.mouseLocation
            let kind: String = switch event.type {
            case .leftMouseDown: "down"
            case .leftMouseUp: "up"
            default: "drag"
            }
            MainActor.assumeIsolated {
                self?.handle(kind: kind, at: location)
            }
        }
    }

    /// Looks the window up again, so clicks still map if it moved.
    func refresh(_ scanner: ScreenScanner) async {
        if let frame = try? await scanner.mirroringWindowFrame() { windowFrame = frame }
    }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
    }

    private func handle(kind: String, at location: NSPoint) {
        guard let frame = windowFrame, frame.width > 0, frame.height > 0 else { return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let point = CGPoint(x: location.x, y: primaryHeight - location.y)
        guard frame.contains(point) else { return }
        onClick(kind, (point.x - frame.minX) / frame.width, (point.y - frame.minY) / frame.height)
    }
}

@MainActor
@Observable
final class BattleRecorderModel {
    struct Session: Identifiable, Equatable {
        var id: URL { folder }
        var folder: URL
        var name: String
        var started: Date
        var frames: Int
        var clicks: Int
        var duration: TimeInterval?
    }

    /// Optional note saved with the next session (league, teams, …).
    var sessionName = ""
    /// Which window to record: iPhone Mirroring, or the wired view in Device Hub.
    var target = ScreenScanner.CaptureTarget.iPhoneMirroring
    var source: ScreenScanner.CaptureSource { target.source }
    /// Capture rate cap. The stream only delivers frames when the screen
    /// changed, so a static screen costs nothing.
    var framesPerSecond = 10

    /// Shadow mode (phase 4 of the practice battler): read the battle live while recording and show
    /// what the bot would do at each choice, beside what you did. Nothing is tapped.
    var shadowMode = false
    /// What the shadow battler would do right now ("Throw PSYSHOCK"); nil: fast moves.
    private(set) var shadowIntent: String?
    /// Its calls so far this session, newest first.
    private(set) var shadowCalls: [ShadowBattler.Call] = []

    private(set) var isRecording = false
    private(set) var frameCount = 0
    private(set) var clickCount = 0
    private(set) var droppedFrames = 0
    private(set) var elapsed: TimeInterval = 0
    private(set) var errorMessage: String?
    private(set) var sessions: [Session] = []
    /// The session being replayed through the readers, and how far along it is.
    private(set) var replaying: Session.ID?
    private(set) var replayProgress = 0.0
    /// The frame the replay is on and what's been read so far.
    private(set) var replayFrame: BattleReplay.LiveFrame?
    /// The last replay's summary (also saved as replay-summary.txt in the session).
    private(set) var replaySummary: (session: Session.ID, text: String)?
    /// Charged-move energy costs and base powers by name, for the energy check and the shadow
    /// battler (see `EnergyTracker.costs`).
    private var chargedMoveCosts: [String: Int] = [:]
    private var chargedMovePowers: [String: Int] = [:]
    /// The opponent model's species and damage for the current league.
    private var catalog: OpponentCatalog?
    /// The opponent model's line in shadow mode (fast move, energy).
    private(set) var opponentLine: String?

    /// The tap-to-screen latency test (see `LatencyProbe`); it uses the window chosen here.
    let probe = LatencyProbeModel()

    private let scanner = ScreenScanner()
    private var task: Task<Void, Never>?
    private var replayTask: Task<Void, Never>?
    private let clicks = WindowClickMonitor()
    private var shadowReader: ShadowReader?
    private var shadow: ShadowBattler?
    private var writer: RecordingWriter?
    private var startUptime: TimeInterval = 0
    /// Where sessions are saved (`RecordingsLocation`: the default, or a folder picked in the recorder or the HUD).
    static var recordingsFolder: URL { RecordingsLocation.folder }

    /// A new session's folder: the start time, then the note if there is one.
    static func sessionFolder(started: Date, name: String) -> URL {
        let stamp = started.formatted(.iso8601.year().month().day().dateSeparator(.dash)
            .time(includingFractionalSeconds: false).timeSeparator(.omitted))
        let slug = name.isEmpty ? "" : "-" + name.replacingOccurrences(of: "/", with: "-").prefix(40)
        return recordingsFolder.appending(path: "\(stamp)\(slug)", directoryHint: .isDirectory)
    }

    init() {
        reloadSessions()
    }

    func start() {
        guard !isRecording else { return }
        errorMessage = nil
        frameCount = 0
        clickCount = 0
        droppedFrames = 0
        elapsed = 0

        let started = Date()
        let name = sessionName.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = Self.sessionFolder(started: started, name: name)

        let writer: RecordingWriter
        do {
            writer = try RecordingWriter(folder: folder, name: name, started: started, source: source.rawValue)
        } catch {
            errorMessage = "Couldn't create the recording folder: \(error.localizedDescription)"
            return
        }
        self.writer = writer
        startUptime = ProcessInfo.processInfo.systemUptime
        isRecording = true
        startShadow()

        let fps = Int32(framesPerSecond), target = target
        task = Task { [weak self] in
            guard let self else { return }
            do {
                await scanner.use(target)
                await refreshWindowFrame()
                await startClickMonitor()
                let frames = try await scanner.startFrameStream(framesPerSecond: fps)
                for try await image in frames {
                    let t = ProcessInfo.processInfo.systemUptime - startUptime
                    shadowReader?.submit(image)
                    // The stream keeps only the newest frame, so a slow write
                    // drops frames instead of falling behind.
                    if await writer.write(image, at: t) {
                        frameCount += 1
                    } else {
                        droppedFrames += 1
                    }
                    elapsed = t
                    if frameCount % 20 == 0 { await refreshWindowFrame() }
                }
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
            await finish()
        }
    }

    func stop() {
        shadowReader?.stop()
        task?.cancel()
        shadow?.commitPendingLabels()
        FormGalleryStore.save(learningFrom: shadow?.formGallery)
    }

    func revealInFinder(_ session: Session? = nil) {
        let url = session?.folder ?? Self.recordingsFolder
        try? FileManager.default.createDirectory(at: Self.recordingsFolder, withIntermediateDirectories: true)
        if session == nil {
            NSWorkspace.shared.open(url)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    /// The opponent model's data (`RankingsStore.opponentCatalog`), for shadow mode and replays.
    func setCatalog(_ catalog: OpponentCatalog) {
        self.catalog = catalog
    }

    /// Takes the charged moves' costs from the game master, so replays can score energy.
    func setMoves(_ moves: some Collection<Move>) {
        let charged = moves.filter { $0.energy > 0 }
        chargedMoveCosts = Dictionary(charged.map { (EnergyTracker.key($0.name), $0.energy) }, uniquingKeysWith: { a, _ in a })
        chargedMovePowers = Dictionary(charged.map { (EnergyTracker.key($0.name), $0.power) }, uniquingKeysWith: { a, _ in a })
    }

    /// Runs `session` back through `BattleFrameReader` (see `BattleReplay`).
    func replay(_ session: Session) {
        guard replaying == nil else { return }
        replaying = session.id
        replayProgress = 0
        replayFrame = nil
        replaySummary = nil
        errorMessage = nil
        let folder = session.folder, costs = chargedMoveCosts, powers = chargedMovePowers, catalog = catalog
        replayTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result {
                    try BattleReplay.run(folder, chargedMoveCosts: costs, chargedMovePowers: powers, catalog: catalog) { frame in
                        Task { @MainActor in
                            self.replayFrame = frame
                            self.replayProgress = frame.progress
                        }
                    }
                }
            }.value
            switch result {
            case .success(let summary): replaySummary = (session.id, summary.text)
            case .failure(let error) where !(error is CancellationError): errorMessage = error.localizedDescription
            case .failure: break
            }
            replaying = nil
            replayTask = nil
        }
    }

    func cancelReplay() {
        replayTask?.cancel()
    }

    func delete(_ session: Session) {
        try? FileManager.default.removeItem(at: session.folder)
        reloadSessions()
    }

    // MARK: - Private

    private func finish() async {
        shadowReader?.stop()
        shadow?.commitPendingLabels()
        FormGalleryStore.save(learningFrom: shadow?.formGallery)
        stopClickMonitor()
        if let writer {
            _ = await writer.finish(at: Date())
            if let shadow {
                try? shadow.report().write(to: writer.folder.appending(path: "shadow.txt"), atomically: true, encoding: .utf8)
                try? shadow.traceJSON()?.write(to: writer.folder.appending(path: "shadow.json"))
            }
        }
        shadowReader = nil
        shadow = nil
        writer = nil
        task = nil
        isRecording = false
        reloadSessions()
    }

    private func refreshWindowFrame() async {
        await clicks.refresh(scanner)
        if let frame = clicks.windowFrame { await writer?.setWindowSize(frame.size) }
    }

    private func startClickMonitor() async {
        clicks.onClick = { [weak self] kind, x, y in self?.logClick(kind: kind, x: x, y: y) }
        await clicks.start(scanner)
    }

    private func stopClickMonitor() {
        clicks.stop()
    }

    private func logClick(kind: String, x: Double, y: Double) {
        guard let writer else { return }
        let t = ProcessInfo.processInfo.systemUptime - startUptime
        clickCount += 1
        Task { await writer.logClick(kind: kind, x: x, y: y, at: t) }
        if kind == "down", let point = shadowReader?.screenPoint(windowX: x, y: y) {
            shadow?.click(x: point.x, y: point.y, at: t)
            publishShadow()
        }
    }

    private func startShadow() {
        shadowIntent = nil
        shadowCalls = []
        opponentLine = nil
        guard shadowMode else { return }
        let reader = ShadowReader(source: source)
        reader.onSnapshot = { [weak self] snapshot, t in
            guard let self, shadow != nil else { return }
            // On the recording's clock, so shadow.txt lines up with its clicks and a replay.
            shadow?.apply(snapshot, at: t - startUptime)
            publishShadow()
        }
        reader.onOpponent = { [weak self] reading, icons, t in
            guard let self else { return }
            shadow?.opponentSeen(reading.name, cp: reading.cp, icons: icons, at: t - startUptime)
        }
        reader.onSprite = { [weak self] print, t in
            guard let self else { return }
            shadow?.opponentSprite(print, at: t - startUptime)
        }
        shadow = ShadowBattler(costs: chargedMoveCosts, powers: chargedMovePowers, catalog: catalog)
        shadow?.formGallery = FormGalleryStore.snapshot()
        shadowReader = reader
    }

    private func publishShadow() {
        guard let shadow else { return }
        if shadowIntent != shadow.intent { shadowIntent = shadow.intent }
        let calls = Array(shadow.calls.reversed())
        if shadowCalls != calls { shadowCalls = calls }
        let line = shadow.opponentLine(at: ProcessInfo.processInfo.systemUptime - startUptime)
        if opponentLine != line { opponentLine = line }
    }

    func reloadSessions() {
        let fm = FileManager.default
        let folders = (try? fm.contentsOfDirectory(at: Self.recordingsFolder, includingPropertiesForKeys: nil)) ?? []
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        sessions = folders.compactMap { folder in
            guard let data = try? Data(contentsOf: folder.appending(path: "session.json")),
                  let summary = try? decoder.decode(RecordingWriter.Summary.self, from: data)
            else { return nil }
            return Session(folder: folder, name: summary.name.isEmpty ? folder.lastPathComponent : summary.name,
                           started: summary.started, frames: summary.frames, clicks: summary.clicks,
                           duration: summary.ended.map { $0.timeIntervalSince(summary.started) })
        }
        .sorted { $0.started > $1.started }
    }
}

#endif
