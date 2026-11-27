//
//  ScanModel.swift
//  PokeParty
//
//  Observable model backing the Scan tool. Turns frames of a Pokémon GO
//  detail/appraisal screen into the best currently-known IVs for whatever
//  Pokémon is on screen. Staging a bench pick (via a tap on the IV grid)
//  snapshots those IVs so scanning can continue with the next Pokémon
//  without disturbing a pick still under review.
//
//  Frame reading (`processFrame`) is shared by both platforms. On macOS this
//  model also drives its own capture loop against the iPhone Mirroring
//  window; on iOS the Screen Scan tool feeds it frames from the on-device
//  screen capture instead.
//

import BattleCore
import Foundation
import SwiftUI
@preconcurrency import Vision

@MainActor
@Observable
final class ScanModel {

    // MARK: - Types

    enum LiveStatus {
        case idle
        case scanning
        case found(LiveScan)
        case error(String)
    }

    /// A snapshot from one iteration of the live scan loop.
    struct LiveScan {
        var rawName: String
        var cp: Int?
        var level: Double?
        var maxHP: Int?
        var barIVs: BarIVs?
        var speciesId: String?
        /// Best-guess spreads when the bars can't be read cleanly, ranked by
        /// stat product; `.first` seeds `currentIVs` as a fallback.
        var candidates: [IVCandidate]
    }

    struct IVCandidate: Identifiable {
        let id = UUID()
        let ivs: IVs
        let rank: Int
        let percent: Double
    }

    /// One distinct Pokémon the live loop landed on — recorded so a session
    /// of scanning through a box leaves a browsable trail behind.
    struct HistoryEntry: Identifiable {
        let id = UUID()
        var date: Date
        var speciesId: String?
        var speciesName: String
        var ivs: IVs
        var bestRank: RankHit?
    }

    /// A grid cell staged for the bench: species + chosen league + the IVs
    /// (and capture date) in effect at the moment it was tapped. Kept
    /// separate from the live loop so scanning the next Pokémon doesn't
    /// disturb a pick still under review; the IVs are editable afterward in
    /// case the scan misread them.
    struct StagedPick {
        var speciesId: String
        var speciesName: String
        var league: League
        var ivs: IVs
        var capturedDate: Date
        var shadow: Bool = false
    }

    // MARK: - State

    var liveStatus: LiveStatus = .idle
    var staged: StagedPick?
    /// Set when confirming `staged` would create a likely duplicate bench
    /// entry; cleared on any staging change or a forced add.
    var duplicateWarning: BenchEntry?

    /// A best rank at or better than this is highlighted in the Scan UI as
    /// a keeper across Great/Ultra/Master League.
    static let goodRankThreshold = 100

    /// Distinct Pokémon seen this session, most recent first.
    private(set) var history: [HistoryEntry] = []
    private static let maxHistory = 50

    func clearHistory() { history.removeAll() }

    /// Forgets the current and pending readings, so the next frames are read
    /// as a new Pokémon. Lets one model scan Pokémon after Pokémon without
    /// rebuilding its name table each time (the Auto Trader's appraisals).
    func resetReading() {
        liveStatus = .idle
        pendingReading = nil
        pendingStreak = 0
        missStreak = 0
    }

    #if os(macOS)
    var isScanning: Bool { liveTask != nil }
    #endif

    /// Called once for each new distinct Pokémon recorded to `history`
    /// (the iOS Screen Scan tool turns these into notifications).
    var onNewHistoryEntry: (@MainActor (HistoryEntry) -> Void)?

    /// The best currently-known IV spread: bar readings when complete,
    /// otherwise the top guessed candidate, otherwise a neutral default.
    /// Callers that show this to the user (rank/percent displays, history)
    /// should check `hasResolvedIVs` first — the neutral default exists so
    /// staging/editing always has *some* value to bind to, not because it's
    /// a safe guess to display as though it were real.
    var currentIVs: IVs {
        guard case .found(let live) = liveStatus else { return IVs(atk: 15, def: 15, hp: 15) }
        if let atk = live.barIVs?.atk, let def = live.barIVs?.def, let hp = live.barIVs?.hp {
            return IVs(atk: atk, def: def, hp: hp)
        }
        return live.candidates.first?.ivs ?? IVs(atk: 15, def: 15, hp: 15)
    }

    /// Whether `currentIVs` reflects an actual reading — full bars, or at
    /// least one CP/HP-narrowed candidate — rather than the neutral
    /// 15/15/15 placeholder. A detail screen with no appraisal bars and no
    /// candidates narrowed down would otherwise silently display as a
    /// hundo (#1, 100%) with nothing to back it up.
    var hasResolvedIVs: Bool {
        guard case .found(let live) = liveStatus else { return false }
        if live.barIVs?.atk != nil, live.barIVs?.def != nil, live.barIVs?.hp != nil { return true }
        return live.candidates.first != nil
    }

    var currentSpeciesId: String? {
        guard case .found(let live) = liveStatus else { return nil }
        return live.speciesId
    }

    // MARK: - Scanning

    private let scanner = ScreenScanner()
    #if BETA_SCAN
    /// Called after each newly stable reading is committed — the Beta Scan
    /// tool hooks auto-advance in here. Compiled out of App Store builds.
    var onReadingCommitted: (@MainActor () async -> Void)?
    #endif
    #if os(macOS)
    private var liveTask: Task<Void, Never>?
    /// Which window to read: iPhone Mirroring or one of Device Hub's.
    var target = ScreenScanner.CaptureTarget.iPhoneMirroring
    #endif

    /// One frame's OCR + bar reading, compared against the previous frame's
    /// to gate `liveStatus` updates on agreement rather than any single
    /// frame. A blurry or mid-swipe transitional frame reads *something*
    /// almost every time; requiring consecutive matching reads before
    /// treating a change as real means one bad frame can't flip the
    /// displayed Pokémon or spam history.
    private struct FrameReading: Equatable {
        var rawName: String
        var speciesId: String?
        var cp: Int?
        var level: Double?
        var maxHP: Int?
        var barIVs: BarIVs?
        var types: [String] = []
    }

    private var pendingReading: FrameReading?
    private var pendingStreak = 0
    private var missStreak = 0
    /// Consecutive matching (or failing) frames required before committing
    /// a change. At the ~3fps the frame stream runs, this adds well under
    /// a second of latency versus the old fixed-delay poll, while filtering
    /// out the transitional frame every swipe produces.
    private static let requiredStreak = 2

    #if os(macOS)
    /// Starts the continuous frame-stream → OCR loop. Safe to call
    /// repeatedly; no-ops if already running.
    func startScanning(store: RankingsStore) {
        guard liveTask == nil else { return }
        // Gate on the CoreGraphics screen-recording permission check. On macOS 15+
        // SCK can still fail even when this returns true (a process restart is
        // sometimes needed after first grant); runFrameLoop handles that by
        // stopping the loop so the OS dialog can't re-trigger automatically.
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            liveStatus = .error("Screen Recording permission is required. Grant access in System Settings, then tap Retry.")
            return
        }
        liveStatus = .scanning
        pendingReading = nil
        pendingStreak = 0
        missStreak = 0
        liveTask = Task { [weak self] in
            guard let self else { return }
            await self.runFrameLoop(store: store)
            self.liveTask = nil
        }
    }

    func stopScanning() {
        liveTask?.cancel()
        liveTask = nil
        // Keep a found reading on screen, but drop the "scanning" spinner state.
        if case .scanning = liveStatus { liveStatus = .idle }
    }

    /// Consumes frames from `ScreenScanner`'s stream until cancelled or a
    /// fatal error. The mirroring window not existing yet is treated as
    /// recoverable — rather than making the user tap Retry once they open
    /// it, this waits a couple of seconds and tries again.
    private func runFrameLoop(store: RankingsStore) async {
        while !Task.isCancelled {
            do {
                await scanner.use(target)
                let frames = try await scanner.startFrameStream()
                liveStatus = .scanning
                for try await image in frames {
                    // The phone's screen only, so Device Hub's sidebar and toolbar text stay out of the OCR.
                    try await processFrame(await scanner.phoneScreen(in: image), store: store)
                }
                return // Stream ended normally (deliberate stop).
            } catch ScanError.windowNotFound {
                liveStatus = .error(ScanError.windowNotFound.localizedDescription)
                try? await Task.sleep(for: .seconds(2))
            } catch is CancellationError {
                return
            } catch let error as ScanError {
                liveStatus = .error(error.localizedDescription)
                return
            } catch {
                // Unexpected system error — most likely SCK access denied (on macOS 15+
                // the process sometimes needs a restart after first permission grant).
                // Stop outright so the OS dialog can't re-trigger automatically.
                liveStatus = .error("Screen Recording access failed. If you just granted permission, restart PokeParty — then tap Retry.")
                return
            }
        }
    }
    #endif

    /// Runs OCR + bar reading on one streamed frame and, once the reading
    /// has agreed with itself for `requiredStreak` consecutive frames,
    /// commits it: updates `liveStatus` and records history.
    func processFrame(_ image: CGImage, store: RankingsStore) async throws {
        do {
            guard let (info, barIVs) = try await scanner.scanFrame(image) else {
                registerMiss()
                return
            }

            let speciesId = fuzzyMatch(info.name, types: info.types, in: store.pokemonById)
            let reading = FrameReading(
                rawName: info.name, speciesId: speciesId, cp: info.cp,
                level: info.level, maxHP: info.maxHP, barIVs: barIVs, types: info.types)

            missStreak = 0
            if reading == pendingReading {
                pendingStreak += 1
            } else {
                pendingReading = reading
                pendingStreak = 1
            }
            // `==`, not `>=`: this block fires exactly once when a reading
            // first becomes stable, rather than re-committing (and
            // re-recording history) on every later frame that still matches.
            guard pendingStreak == Self.requiredStreak else { return }

            let candidates = speciesId.map {
                computeCandidates(speciesId: $0, cp: info.cp, level: info.level, maxHP: info.maxHP, barIVs: barIVs, store: store)
            } ?? []

            liveStatus = .found(LiveScan(
                rawName: info.name, cp: info.cp, level: info.level, maxHP: info.maxHP, barIVs: barIVs,
                speciesId: speciesId, candidates: candidates
            ))
            recordHistory(store: store)
            #if BETA_SCAN
            await onReadingCommitted?()
            #endif
        } catch ScanError.ocrUnavailable {
            // Vision's on-device OCR models are confirmed broken on this Mac
            // (every fallback revision/level failed or hung) — retrying on
            // more frames won't help, so stop the stream and tell the user
            // instead of silently sitting on "Scanning..." forever.
            throw ScanError.ocrUnavailable
        } catch {
            // Vision choked on this particular frame — rare, and no reason
            // to tear down the whole stream over it; treat like any other miss.
            registerMiss()
        }
    }

    /// After `requiredStreak` consecutive frames fail to read a Pokémon at
    /// all, surfaces the parse-failure error — but not on the first miss,
    /// since that's exactly what every swipe transition looks like for a
    /// frame or two.
    private func registerMiss() {
        pendingReading = nil
        pendingStreak = 0
        missStreak += 1
        guard missStreak >= Self.requiredStreak else { return }
        liveStatus = .error(ScanError.parseFailure.localizedDescription)
    }

    /// Appends a history entry when the live loop lands on a Pokémon
    /// different from the last one recorded — repeated idle re-scans of an
    /// unchanged screen (while waiting or paused) shouldn't spam the list.
    /// Requires a resolved species: OCR sometimes picks up incidental screen
    /// text (e.g. "Show off this Pokémon with a Catch") that fails to match
    /// any real Pokémon, and that shouldn't get logged as a scan at all.
    private func recordHistory(store: RankingsStore) {
        guard case .found(let live) = liveStatus, let speciesId = live.speciesId, hasResolvedIVs else { return }
        let ivs = currentIVs
        if let last = history.first, last.speciesId == speciesId, last.ivs == ivs { return }
        let name = store.pokemonById[speciesId]?.speciesName ?? live.rawName
        let entry = HistoryEntry(
            date: .now, speciesId: speciesId, speciesName: name,
            ivs: ivs, bestRank: bestRankHit(store: store))
        history.insert(entry, at: 0)
        if history.count > Self.maxHistory { history.removeLast() }
        onNewHistoryEntry?(entry)
    }

    struct RankHit {
        let rank: Int
        let league: CheckLeague
        /// Which evolution family member this rank belongs to — since IVs
        /// carry through evolution, the best rank often belongs to a
        /// different stage than whatever's currently on screen.
        let speciesName: String
    }

    /// The best (lowest-numbered) IV rank across the current scan's species
    /// and every later evolution (never an earlier stage — you can't
    /// devolve) across Great/Ultra/Master League, with the currently-known
    /// IVs. This mirrors every cell the Scan grid shows, so a great roll
    /// that only shows up once a Pokémon evolves (or only in Ultra/Master)
    /// is caught the same as a great roll on the current form/league.
    /// Exposed so ScanView can show it continuously.
    ///
    /// `qualifying`, when given, filters which (league, result) cells may
    /// count — e.g. to require a minimum CP so a high-IV Pokémon that only
    /// reaches a tiny CP in Master League isn't treated as a keeper.
    /// `result.combo.cp` is the CP of the build at its optimal level.
    func bestRankHit(
        store: RankingsStore,
        qualifying: ((CheckLeague, IVCalculator.RankResult) -> Bool)? = nil
    ) -> RankHit? {
        guard case .found(let live) = liveStatus, let sid = live.speciesId else { return nil }
        let ivs = currentIVs
        let level = determinedLevel(store: store)
        let cpm = level.flatMap { IVCalculator.cpm(forLevel: $0) }
        var best: RankHit?
        // Megas keep the owned Pokémon's IVs, so a rank-29 Mega Sableye in
        // Great League counts as a Great League hit for the Sableye scanned.
        for pokemon in store.familyIncludingMegas(for: sid, excludingPreEvolutions: true) {
            // The optimal-build rank below assumes the Pokémon could be
            // leveled down to whatever fits a league's cap — but a scan
            // reports an actual, fixed CP. Skip leagues the Pokémon is
            // really over cap for right now, mirroring the eligibility
            // check IVLeagueGridView uses for its red-X cells. Megas are
            // exempt: they're scaled down to fit the league's cap.
            let nowCP = pokemon.isMegaEvolution ? nil : cpm.map {
                IVCalculator.cp(
                    baseAtk: pokemon.baseStats.atk, baseDef: pokemon.baseStats.def, baseHp: pokemon.baseStats.hp,
                    ivs: ivs, cpm: $0)
            }
            for league in [CheckLeague.great, .ultra, .master] {
                if let nowCP, nowCP > league.cap { continue }
                guard let result = IVRankCache.rank(
                    baseAtk: pokemon.baseStats.atk, baseDef: pokemon.baseStats.def, baseHp: pokemon.baseStats.hp,
                    cpCap: league.cap, ivs: ivs
                ) else { continue }
                if let qualifying, !qualifying(league, result) { continue }
                if result.rank < (best?.rank ?? .max) {
                    best = RankHit(rank: result.rank, league: league, speciesName: pokemon.speciesName)
                }
            }
        }
        return best
    }

    /// Infers the actual current level from the scanned max HP / CP and the
    /// known IVs. HP = floor(cpm × (baseHp + hpIV)) and the CP formula are
    /// both exact, so iterating the CPM table gives the level(s) each reading
    /// allows. HP is the more reliable OCR read, so it's the primary signal
    /// and CP (when read) narrows it; either one alone still works, so a
    /// missed CP doesn't leave the level — and the over-cap check — unknown.
    /// Falls back to the OCR'd level.
    func determinedLevel(store: RankingsStore) -> Double? {
        guard case .found(let live) = liveStatus, let sid = live.speciesId,
              let species = store.pokemonById[sid] else { return nil }

        // Only reverse-solve when the IVs are an actual reading —
        // `currentIVs` falls back to a neutral 15/15/15 when nothing's
        // resolved, and solving against that fake value produces a level
        // that looks exact but isn't backed by anything.
        guard hasResolvedIVs else { return live.level }
        let ivs = currentIVs
        let levels = IVCalculator.cpms.indices.map { 1.0 + Double($0) * 0.5 }

        let hpLevels: [Double] = live.maxHP.map { maxHP in
            let baseHpPlusIV = Double(species.baseStats.hp + ivs.hp)
            return levels.filter { level in
                guard let cpm = IVCalculator.cpm(forLevel: level) else { return false }
                return Int((cpm * baseHpPlusIV).rounded(.down)) == maxHP
            }
        } ?? []
        let cpLevels: [Double] = live.cp.map { cp in
            levels.filter { level in
                guard let cpm = IVCalculator.cpm(forLevel: level) else { return false }
                return IVCalculator.cp(
                    baseAtk: species.baseStats.atk, baseDef: species.baseStats.def, baseHp: species.baseStats.hp,
                    ivs: ivs, cpm: cpm) == cp
            }
        } ?? []

        // HP often fits two neighbouring levels; a CP read that agrees
        // picks between them. A CP that matches none of them is a misread
        // and is ignored in favour of HP.
        let both = hpLevels.filter(cpLevels.contains)
        let matches = !both.isEmpty ? both : (!hpLevels.isEmpty ? hpLevels : cpLevels)
        guard !matches.isEmpty else { return live.level }
        if let sl = live.level {
            return matches.min(by: { abs($0 - sl) < abs($1 - sl) })
        }
        // Still ambiguous: take the lowest level (lowest CP), so a Pokémon
        // right at a league's cap gets the benefit of the doubt rather
        // than being swiped past.
        return matches.first
    }

    // MARK: - Staging

    /// Snapshots the current live scan's species + IVs into a staged bench
    /// pick for the tapped league.
    func stage(pokemon: Pokemon, league checkLeague: CheckLeague) {
        guard let league = League(rawValue: checkLeague.cap) else { return }
        staged = StagedPick(
            speciesId: pokemon.speciesId, speciesName: pokemon.speciesName,
            league: league, ivs: currentIVs, capturedDate: .now,
            shadow: pokemon.isShadow)
        duplicateWarning = nil
    }

    func clearStaged() {
        staged = nil
        duplicateWarning = nil
    }

    /// Confirms the staged pick, adding it to the bench. If a likely
    /// duplicate exists (same evolution family + IVs + captured day) and
    /// `force` is false, sets `duplicateWarning` instead of adding — call
    /// again with `force: true` to add anyway.
    @discardableResult
    func confirmStaged(bench: BenchStore, store: RankingsStore, force: Bool = false) -> BenchEntry.ID? {
        guard let staged else { return nil }
        if !force, let dup = bench.duplicate(
            speciesId: staged.speciesId, ivs: staged.ivs, capturedDate: staged.capturedDate, store: store
        ) {
            duplicateWarning = dup
            return nil
        }
        let entry = bench.addFromScan(
            speciesId: staged.speciesId, ivs: staged.ivs, capturedDate: staged.capturedDate,
            shadow: staged.shadow, league: staged.league, store: store)
        self.staged = nil
        duplicateWarning = nil
        return entry.id
    }

    // MARK: - Private

    private func computeCandidates(
        speciesId: String, cp: Int?, level: Double?, maxHP: Int?, barIVs: BarIVs?, store: RankingsStore
    ) -> [IVCandidate] {
        guard let species = store.pokemonById[speciesId] else { return [] }
        // Master League's cap barely constrains the level climb for any real
        // Pokémon, so this is a league-agnostic best guess — the IV grid
        // separately ranks the resolved IVs per league once known.
        let combos = IVRankCache.rankedCombos(
            baseAtk: species.baseStats.atk,
            baseDef: species.baseStats.def,
            baseHp:  species.baseStats.hp,
            cpCap:   League.master.cp)
        let bestProduct = combos.first?.statProduct ?? 1.0

        // HP is a reliable OCR'd signal: given the actual level, it pins down
        // the HP IV exactly (or to a small set) via the CPM table, since
        // HP = floor(cpm * (baseHp + hpIV)).
        let hpIVs: Set<Int>? = {
            guard let maxHP, let level else { return nil }
            return possibleHpIVs(baseHp: species.baseStats.hp, maxHP: maxHP, level: level)
        }()

        // `combo.cp` (from `rankedCombos`) is each combo's CP at ITS OWN
        // best level under the Master cap — in practice close to level 51
        // — not at the Pokémon's actual current level. A freshly-caught
        // level-8 Wooper's CP143 has nothing to do with what that same IV
        // spread would be at level 51, so comparing against `combo.cp`
        // directly rejects nearly everything regardless of the true IVs.
        // Recomputing CP at the observed level fixes that; without a known
        // level there's no comparable CP to compute at all, so this signal
        // just doesn't apply rather than comparing the wrong thing.
        let observedCpm: Double? = level.flatMap { IVCalculator.cpm(forLevel: $0) }

        // Only report candidates when at least one narrowing signal was
        // actually applied — with no bars, no HP+level match, and no
        // CP+level match, every one of the 4096 combos would trivially
        // pass every `if let` check below, silently returning the global
        // top-20 by stat product with zero evidence behind them.
        guard hpIVs != nil || (cp != nil && observedCpm != nil)
            || barIVs?.atk != nil || barIVs?.def != nil || barIVs?.hp != nil
        else { return [] }

        // The Attack/Defense/HP fill bars give all three IVs directly (each
        // bar's fill fraction is that stat's IV / 15) — by far the strongest
        // signal, since CP alone can't distinguish atk/def IVs at all.
        // ±1 tolerance absorbs pixel-measurement/rounding noise.
        var candidates: [IVCandidate] = []
        for (index, combo) in combos.enumerated() {
            if let hpIVs, !hpIVs.contains(combo.ivs.hp) { continue }
            if let cp, let observedCpm {
                let atLevelCP = IVCalculator.cp(
                    baseAtk: species.baseStats.atk, baseDef: species.baseStats.def, baseHp: species.baseStats.hp,
                    ivs: combo.ivs, cpm: observedCpm)
                if abs(atLevelCP - cp) > 3 { continue }
            }
            if let barAtk = barIVs?.atk, abs(combo.ivs.atk - barAtk) > 1 { continue }
            if let barDef = barIVs?.def, abs(combo.ivs.def - barDef) > 1 { continue }
            if let barHp  = barIVs?.hp,  abs(combo.ivs.hp  - barHp)  > 1 { continue }
            candidates.append(IVCandidate(
                ivs: combo.ivs, rank: index + 1, percent: combo.statProduct / bestProduct * 100
            ))
            if candidates.count >= 20 { break }
        }
        return candidates
    }

    /// The HP IV value(s) consistent with a scanned max HP at a known level.
    /// Usually resolves to a single value since `cpm` steps are large enough
    /// that consecutive HP IVs land in different floor buckets.
    private func possibleHpIVs(baseHp: Int, maxHP: Int, level: Double) -> Set<Int>? {
        guard let cpm = IVCalculator.cpm(forLevel: level) else { return nil }
        var result: Set<Int> = []
        for hpIV in 0...15 {
            let computed = Int((cpm * Double(baseHp + hpIV)).rounded(.down))
            if computed == maxHP { result.insert(hpIV) }
        }
        return result.isEmpty ? nil : result
    }

    /// `normalized(pokemon.speciesName)` per species id, rebuilt only when the
    /// game master's Pokémon set changes size — `fuzzyMatch` runs on every
    /// ~1-2s scan tick, so refolding/diacritic-stripping every species name
    /// from scratch each time was needless repeated work against a set that
    /// only ever loads once per launch.
    private var normalizedNameCache: [String: String] = [:]

    private func normalizedNames(for pokemonById: [String: Pokemon]) -> [String: String] {
        if normalizedNameCache.count != pokemonById.count {
            normalizedNameCache = pokemonById.mapValues { normalized($0.speciesName) }
        }
        return normalizedNameCache
    }

    /// Fuzzy-matches a raw OCR string against every species name in the game master.
    /// Score 3 = exact, 2 = prefix, 1 = substring; returns the highest-scoring species id.
    /// Regional forms share the base species' on-screen name ("Vulpix" for Alolan
    /// Vulpix), so when types were read, a prefix-or-better match whose types agree
    /// outranks a higher-scoring name match with different types.
    private func fuzzyMatch(_ raw: String, types: [String], in pokemonById: [String: Pokemon]) -> String? {
        let needle = normalized(canonicalNidoran(raw))
        guard !needle.isEmpty else { return nil }
        let scanned = Set(types)
        var best: (id: String, score: Int, typeMatch: Bool, nameLength: Int)? = nil
        for (id, hay) in normalizedNames(for: pokemonById) {
            let score: Int
            if      hay == needle                                      { score = 3 }
            else if hay.hasPrefix(needle) || needle.hasPrefix(hay)     { score = 2 }
            else if hay.contains(needle)  || needle.contains(hay)      { score = 1 }
            else { continue }
            let typeMatch = score >= 2 && !scanned.isEmpty
                && Set(pokemonById[id]?.displayTypes ?? []) == scanned
            if let b = best {
                // Ties go to the shortest name, so "Vulpix (Alolan)" beats its Shadow variant.
                if (typeMatch ? 1 : 0, score, -hay.count) <= (b.typeMatch ? 1 : 0, b.score, -b.nameLength) { continue }
            }
            best = (id, score, typeMatch, hay.count)
        }
        return best?.id ?? closestName(to: needle, in: pokemonById)
    }

    /// Folds diacritics before comparing — the game master stores some
    /// species names in plain ASCII ("Flabebe") while Pokémon GO's on-screen
    /// text uses the accented form ("Flabébé"). "é" (U+00E9) and "e" aren't
    /// the same Unicode scalar, so without folding, an otherwise-exact match
    /// silently fails every scoring tier and the species goes unmatched.
    ///
    /// The gender symbols get a *leading* space, not a bare letter — the
    /// game master spells Nidoran's forms out as "Nidoran Male"/"Nidoran
    /// Female", and mapping "♂" straight to "m" fuses it onto the previous
    /// word ("Nidoranm") with no token boundary, so it can never prefix-
    /// match "nidoran male" no matter how cleanly OCR reads the symbol.
    ///
    /// `i`, `l` and `1` collapse to one letter: sans-serif OCR can't tell
    /// capital I from lowercase l ("Illumise" reads as "Ilumise", "llumise",
    /// "IIlumise"…), and no two species differ only by those.
    private func normalized(_ s: String) -> String {
        s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
            .replacingOccurrences(of: "♀", with: " f")
            .replacingOccurrences(of: "♂", with: " m")
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .map { "il1".contains($0) ? Character("l") : $0 }
            .reduce(into: "") { $0.append($1) }
    }

    /// OCR often mangles the ♀/♂ in "Nidoran♀"/"Nidoran♂" into a lookalike
    /// letter or digit (Q, 9, d, 3, &…) or drops it. Rewrites those to the
    /// game master's spelled-out form so the usual matching can resolve them.
    /// A dropped symbol stays ambiguous and is left alone.
    private func canonicalNidoran(_ raw: String) -> String {
        let lower = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
        guard lower.hasPrefix("nidoran") else { return raw }
        let rest = lower.dropFirst(7).drop { $0 == " " || $0 == "-" }
        guard let mark = rest.first, !rest.hasPrefix("male"), !rest.hasPrefix("female") else { return raw }
        if "♀q92f".contains(mark) { return "Nidoran Female" }
        if "♂d3&8m".contains(mark) { return "Nidoran Male" }
        return raw
    }

    /// Closest species name within a small edit distance — the last resort
    /// when no substring tier matches ("Illuminase" → "Illumise"). Skips
    /// Shadow/Mega variants so they can't win ties on a cleaner base name.
    private func closestName(to needle: String, in pokemonById: [String: Pokemon]) -> String? {
        var best: (id: String, distance: Int)?
        for (id, hay) in normalizedNames(for: pokemonById) {
            guard let pokemon = pokemonById[id], !pokemon.isShadow, !pokemon.isMegaEvolution else { continue }
            let limit = hay.count >= 7 ? 2 : 1
            guard abs(hay.count - needle.count) <= limit else { continue }
            let distance = Self.editDistance(Array(needle), Array(hay))
            guard distance <= limit else { continue }
            if let b = best, (b.distance, b.id.count) <= (distance, id.count) { continue }
            best = (id, distance)
        }
        return best?.id
    }

    private static func editDistance(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + cost)
            }
            previous = current
        }
        return previous[b.count]
    }
}
