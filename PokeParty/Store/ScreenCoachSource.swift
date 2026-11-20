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
//  Non-App Store builds only, like the practice battler.
//

#if os(macOS) && BETA_SCAN

import Foundation

@MainActor
@Observable
final class ScreenCoachSource {
    /// Which window to read.
    var source = ScreenScanner.CaptureSource.iPhoneMirroring
    private(set) var isRunning = false
    private(set) var errorMessage: String?
    /// The shadow battler's call right now ("Throw PSYSHOCK"); nil: fast moves.
    private(set) var shadowIntent: String?
    /// Its calls this session, newest first.
    private(set) var shadowCalls: [ShadowBattler.Call] = []
    /// The opponent model's line for the opponent on the field (fast move, energy).
    private(set) var opponentLine: String?
    /// Our Pokémon's energy as read off the buttons, each by its charged moves (see `EnergyTracker.energies`).
    @ObservationIgnored var onEnergy: (([(moves: [String], energy: Double)]) -> Void)?
    /// Every revealed opponent's estimated energy (`OpponentTracker`), by the name read off the screen.
    @ObservationIgnored var onOpponentEnergy: (([OpponentTracker.Estimate]) -> Void)?

    private let scanner = ScreenScanner()
    private var task: Task<Void, Never>?
    private var reader: ShadowReader?
    private var shadow: ShadowBattler?
    private var startUptime: TimeInterval = 0

    /// Starts reading the window into `link`. `moves` gives the charged moves' costs and powers;
    /// `catalog` the opponent model's species and damage.
    func start(into link: PhoneLinkServer, moves: some Collection<Move>, catalog: OpponentCatalog?) {
        guard !isRunning else { return }
        errorMessage = nil
        shadowIntent = nil
        shadowCalls = []
        opponentLine = nil
        let charged = moves.filter { $0.energy > 0 }
        shadow = ShadowBattler(
            costs: Dictionary(charged.map { (EnergyTracker.key($0.name), $0.energy) }, uniquingKeysWith: { a, _ in a }),
            powers: Dictionary(charged.map { (EnergyTracker.key($0.name), $0.power) }, uniquingKeysWith: { a, _ in a }),
            catalog: catalog)
        let reader = ShadowReader(deviceHub: source == .deviceHub)
        startUptime = ProcessInfo.processInfo.systemUptime
        reader.onSnapshot = { [weak self, weak link] snapshot, t in
            link?.receiveLocally(.snapshot(snapshot))
            guard let self else { return }
            shadow?.apply(snapshot, at: t - startUptime)
            publish()
            if snapshot.chargedButtons != nil || snapshot.chargedMoves != nil, let energies = shadow?.energy.energies {
                onEnergy?(energies)
            }
            if let estimates = shadow?.opponent.estimates(at: t - startUptime) { onOpponentEnergy?(estimates) }
        }
        reader.onOpponent = { [weak self, weak link] reading, icons, t in
            link?.receiveLocally(.opponent(name: reading.name, cp: reading.cp, icons: icons))
            guard let self else { return }
            shadow?.opponentSeen(reading.name, at: t - startUptime)
        }
        self.reader = reader
        isRunning = true
        link.receiveLocally(.hello(deviceName: source.rawValue))

        let source = source
        task = Task { [weak self] in
            guard let self else { return }
            do {
                await scanner.use(source)
                // 10 fps: the HUD readers need turn-level frames, and the reader drops what it can't keep up with.
                for try await image in try await scanner.startFrameStream(framesPerSecond: 10) {
                    reader.submit(image)
                }
            } catch is CancellationError {
            } catch {
                errorMessage = error.localizedDescription
            }
            isRunning = false
            self.reader = nil
            link.endLocal()
        }
    }

    func stop() {
        task?.cancel()
        task = nil
    }

    private func publish() {
        guard let shadow else { return }
        if shadowIntent != shadow.intent { shadowIntent = shadow.intent }
        let calls = Array(shadow.calls.reversed())
        if shadowCalls != calls { shadowCalls = calls }
        let line = shadow.opponentLine(at: ProcessInfo.processInfo.systemUptime - startUptime)
        if opponentLine != line { opponentLine = line }
    }
}

#endif
