//
//  PokemonDetailView.swift
//  PokeParty
//
//  Detail for a single ranked Pokémon: stats, moveset, matchups and counters.
//  Styled after PvPoke (type-gradient header, colored stat/rating bars).
//

import BattleCore
import SwiftUI

struct PokemonDetailView: View {
    let entry: RankingEntry
    let store: RankingsStore
    var bench: BenchStore
    var hiddenCups: HiddenCupsStore
    /// Called after a bench entry is created so the caller can navigate to it.
    var onAddToBench: ((BenchEntry.ID) -> Void)? = nil

    @State private var yourShields = 1
    @State private var opponentShields = 1
    @State private var simulated: [RankingEntry.Matchup]?
    @State private var isSimulating = false

    // Editable moveset for the simulated side (seeded from the recommended set).
    @State private var fastMoveId: String
    @State private var charged1Id: String
    @State private var charged2Id: String   // "" == none
    @State private var charged3Id: String   // a Mega's exclusive move; "" == none

    /// How deep into the meta (by rank) to consider simulated matchups.
    private enum MetaScope: Int, CaseIterable, Identifiable {
        case top50 = 50, top100 = 100, top250 = 250, all = 1_000_000
        var id: Int { rawValue }
        var label: String { self == .all ? "All" : "Top \(rawValue)" }
    }
    @State private var metaScope: MetaScope = .top100
    @State private var resultCount = 20

    /// The opponent whose battle timeline is being viewed (drives the sheet).
    @State private var timelineOpponent: RankingEntry.Matchup?

    init(entry: RankingEntry, store: RankingsStore, bench: BenchStore, hiddenCups: HiddenCupsStore,
         onAddToBench: ((BenchEntry.ID) -> Void)? = nil) {
        self.entry = entry
        self.store = store
        self.bench = bench
        self.hiddenCups = hiddenCups
        self.onAddToBench = onAddToBench
        _fastMoveId = State(initialValue: entry.moveset.first ?? "")
        _charged1Id = State(initialValue: entry.moveset.count > 1 ? entry.moveset[1] : "")
        _charged2Id = State(initialValue: entry.moveset.count > 2 ? entry.moveset[2] : "")
        _charged3Id = State(initialValue: entry.moveset.count > 3 ? entry.moveset[3] : "")
    }

    private var chargedMoveIds: [String] {
        [charged1Id] + [charged2Id, charged3Id].filter { !$0.isEmpty }
    }

    private var pokemon: Pokemon? { store.pokemon(for: entry) }

    private func withinScope(_ m: RankingEntry.Matchup) -> Bool {
        (store.rankBySpeciesId[m.opponent] ?? .max) <= metaScope.rawValue
    }

    /// Favorable matchups: simulated (scoped & limited) or the stored top-5.
    private var wins: [RankingEntry.Matchup] {
        guard let simulated else { return Array(entry.matchups.filter(\.isFavorable).prefix(10)) }
        return Array(simulated.filter { $0.isFavorable && withinScope($0) }.prefix(resultCount))
    }

    private var counters: [RankingEntry.Matchup] {
        guard let simulated else { return Array(entry.counters.prefix(10)) }
        return Array(simulated.filter { !$0.isFavorable && withinScope($0) }
            .sorted { $0.rating < $1.rating }
            .prefix(resultCount))
    }

    var body: some View {
        List {
            headerSection
            statsSection
            movesetSection
            simulateSection
            matchupSection(
                title: simulated == nil ? "Key Wins" : "Key Wins (Simulated)",
                systemImage: "checkmark.seal.fill",
                tint: Theme.win,
                matchups: wins,
                showFooter: true
            )
            matchupSection(
                title: "Counters",
                systemImage: "exclamationmark.triangle.fill",
                tint: Theme.loss,
                matchups: counters,
                showFooter: false
            )
        }
        .themedBackground()
        .navigationTitle(entry.speciesName)
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem {
                Menu {
                    ForEach(League.allCases) { league in
                        let added = bench.contains(speciesId: entry.speciesId, league: league)
                        Button {
                            let added = bench.addFromRankings(
                                speciesId: entry.speciesId, store: store, league: league)
                            Task { @MainActor in onAddToBench?(added.id) }
                        } label: {
                            if added {
                                Label(league.title + " League", systemImage: "checkmark")
                            } else {
                                Text(league.title + " League")
                            }
                        }
                        .disabled(added)
                    }
                } label: {
                    Label("Add to Bench", systemImage: "tray.and.arrow.down")
                }
                .help("Add \(entry.speciesName) to your bench for a specific league")
            }
        }
        // Shields and moveset change the outcome, so cached results become stale.
        .onChange(of: yourShields) { simulated = nil }
        .onChange(of: opponentShields) { simulated = nil }
        .onChange(of: fastMoveId) { simulated = nil }
        .onChange(of: charged1Id) { simulated = nil }
        .onChange(of: charged2Id) { simulated = nil }
        .onChange(of: charged3Id) { simulated = nil }
        .sheet(item: $timelineOpponent) { matchup in
            timelineSheet(for: matchup)
        }
    }

    /// All 9 shield scenarios for one matchup.
    @ViewBuilder
    private func timelineSheet(for matchup: RankingEntry.Matchup) -> some View {
        MatchupDetailSheetView(
            entry: entry,
            fastMoveId: fastMoveId,
            chargedMoveIds: chargedMoveIds,
            matchup: matchup,
            store: store,
            hiddenCups: hiddenCups
        ) { timelineOpponent = nil }
    }

    // MARK: - Live simulation controls

    @ViewBuilder
    private var simulateSection: some View {
        Section {
            // Menu style, not segmented: segmented pickers inside a macOS List
            // emit "AttributeGraph: cycle detected" whenever the list re-lays-out.
            Picker("Your Shields", selection: $yourShields) {
                ForEach(0...2, id: \.self) { Text("\($0)").tag($0) }
            }
            Picker("Opponent Shields", selection: $opponentShields) {
                ForEach(0...2, id: \.self) { Text("\($0)").tag($0) }
            }

            // Keep the button's label constant while it's clicked: swapping in a
            // ProgressView (or disabling it) mid-press triggers AttributeGraph cycles.
            HStack {
                Button("Simulate vs Entire Meta") {
                    guard !isSimulating else { return }
                    runSimulation()
                }
                if isSimulating {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if simulated != nil {
                Picker("Meta", selection: $metaScope) {
                    ForEach(MetaScope.allCases) { Text($0.label).tag($0) }
                }

                // A menu picker instead of a Stepper: Steppers in macOS Lists
                // are a known AttributeGraph-cycle source.
                Picker("Show", selection: $resultCount) {
                    ForEach([10, 20, 30, 50], id: \.self) { Text("\($0) each").tag($0) }
                }

                Button("Show PvPoke's Stored Matchups", role: .cancel) { simulated = nil }
            }
        } header: {
            Label("Battle Simulator", systemImage: "bolt.fill")
        } footer: {
            Group {
                if simulated == nil {
                    Text("Runs this Pokémon against every Pokémon in \(store.format.title) at the chosen shield counts, using PokeParty's own battle engine.")
                } else {
                    Text("Showing matchups within the \(metaScope.label.lowercased()) of the meta. Adjust shields and re-simulate to compare scenarios.")
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .themedRow()
    }

    private func runSimulation() {
        isSimulating = true
        let your = yourShields
        let opp = opponentShields
        let fast = fastMoveId
        let charged = chargedMoveIds
        Task {
            let results = await store.simulateMatchups(
                for: entry, fastMoveId: fast, chargedMoveIds: charged,
                yourShields: your, opponentShields: opp)
            simulated = results
            isSimulating = false
        }
    }

    // MARK: - Sections

    private var headerSection: some View {
        Section {
            ZStack(alignment: .bottomLeading) {
                PokemonType.gradient(for: pokemon?.displayTypes.first ?? "normal")

                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        if let dex = pokemon?.dex {
                            Text("#\(dex)")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.85))
                        }
                        Text(entry.speciesName)
                            .font(.title.weight(.bold))
                            .foregroundStyle(.white)
                            .shadow(color: .black.opacity(0.3), radius: 1, y: 1)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                        if let types = pokemon?.displayTypes, !types.isEmpty {
                            TypeBadgeRow(types: types)
                        }
                    }
                    Spacer()
                    VStack(spacing: 2) {
                        ScoreBadge(score: entry.displayScore)
                        Text("Score")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.85))
                    }
                }
                .padding()
            }
            .frame(height: 130)
            .listRowInsets(EdgeInsets())
        }
        .themedRow()
    }

    @ViewBuilder
    private var statsSection: some View {
        Section("Stats (\(store.format.title))") {
            if let stats = entry.stats {
                StatBar(label: "Attack", value: stats.atk, color: Theme.attack)
                StatBar(label: "Defense", value: stats.def, color: Theme.defense)
                StatBar(label: "HP", value: stats.hp, color: Theme.hp)
                if let product = stats.product {
                    LabeledContent("Stat Product") {
                        Text(product, format: .number.precision(.fractionLength(0)))
                            .monospacedDigit()
                    }
                }
            } else {
                Text("No stat data available.")
                    .foregroundStyle(.secondary)
            }
        }
        .themedRow()
    }

    @ViewBuilder
    private var movesetSection: some View {
        // Counts use the selected fast move, so they stay in sync with the moveset.
        let fastEnergyGain = store.move(id: fastMoveId)?.energyGain
        Section {
            if let pokemon {
                MoveSelectorRow(
                    slot: "Fast",
                    selection: $fastMoveId,
                    optionIds: pokemon.fastMoves,
                    recommendedId: entry.moveset.first,
                    includesNone: false,
                    fastEnergyGain: nil,
                    species: pokemon,
                    store: store
                )
                MoveSelectorRow(
                    slot: "Charged",
                    selection: $charged1Id,
                    optionIds: pokemon.chargedMoves,
                    recommendedId: entry.moveset.count > 1 ? entry.moveset[1] : nil,
                    includesNone: false,
                    fastEnergyGain: fastEnergyGain,
                    species: pokemon,
                    store: store
                )
                MoveSelectorRow(
                    slot: "Charged",
                    selection: $charged2Id,
                    optionIds: pokemon.chargedMoves,
                    recommendedId: entry.moveset.count > 2 ? entry.moveset[2] : nil,
                    includesNone: true,
                    fastEnergyGain: fastEnergyGain,
                    species: pokemon,
                    store: store
                )
                if pokemon.hasThirdChargedMove {
                    MoveSelectorRow(
                        slot: "Charged",
                        selection: $charged3Id,
                        optionIds: pokemon.extraChargedMoves ?? [],
                        recommendedId: entry.moveset.count > 3 ? entry.moveset[3] : nil,
                        includesNone: true,
                        fastEnergyGain: fastEnergyGain,
                        species: pokemon,
                        store: store
                    )
                }
            } else {
                Text("No moveset data available.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("Moveset")
        } footer: {
            Text("Tap a move to change it — the meta simulation below uses this moveset.")
        }
        .themedRow()
    }

    @ViewBuilder
    private func matchupSection(
        title: String,
        systemImage: String,
        tint: Color,
        matchups: [RankingEntry.Matchup],
        showFooter: Bool
    ) -> some View {
        if !matchups.isEmpty {
            Section {
                ForEach(matchups) { matchup in
                    Button {
                        timelineOpponent = matchup
                    } label: {
                        HStack(spacing: 12) {
                            if let rank = store.rankBySpeciesId[matchup.opponent] {
                                Text("#\(rank)")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(minWidth: 34, alignment: .trailing)
                            }
                            Text(store.name(forSpeciesId: matchup.opponent))
                                .font(.subheadline)
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            RatingBar(rating: matchup.rating)
                                .frame(width: 90)
                            Text("\(matchup.rating)")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .outcomeForeground(favorable: matchup.isFavorable)
                                .frame(width: 44, alignment: .trailing)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Label(title, systemImage: systemImage)
                    .foregroundStyle(tint)
            } footer: {
                if showFooter {
                    Text("Battle rating vs. each opponent — tap a row to watch the battle timeline. 500 is an even fight.")
                }
            }
            .themedRow()
        }
    }
}

/// An editable moveset slot: a menu to pick the move (with the recommended
/// choice flagged and DPS/EPS shown per option) plus PvPoke-colored stat chips
/// for the current selection.
private struct MoveSelectorRow: View {
    let slot: String
    @Binding var selection: String
    let optionIds: [String]
    /// The PvPoke-recommended move for this slot, flagged in the menu.
    let recommendedId: String?
    /// Whether this slot offers a "None" choice (second charged move).
    let includesNone: Bool
    /// Energy gained per use of the selected fast move, used for charged-move counts.
    let fastEnergyGain: Int?
    /// Species providing the move pool, for Elite TM / Legacy designations.
    let species: Pokemon
    let store: RankingsStore

    private var move: Move? { store.move(id: selection) }
    private var designation: Pokemon.MoveDesignation? {
        species.moveDesignation(for: selection)
    }

    /// Selected label: PvPoke's `*` convention flags Elite TM / Legacy moves.
    private var selectedName: String {
        guard let move else { return "None" }
        return designation == nil ? move.name : move.name + "*"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu {
                    if includesNone {
                        selectionButton(id: "", label: "None")
                    }
                    ForEach(optionIds, id: \.self) { id in
                        selectionButton(id: id, label: optionLabel(id))
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(selectedName)
                            .font(.body.weight(.medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                            .help(designation?.help ?? "")
                        if let move { TypeBadge(type: move.type) }
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                // Caps the menu so a long move name can't force the whole row
                // (and the "Fast"/"Charged" label after the spacer) off-screen —
                // without this, Menu reports its label's unconstrained ideal
                // width instead of negotiating for available space.
                .frame(maxWidth: 200, alignment: .leading)
                Spacer()
                Text(slot)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            if let move {
                HStack(spacing: 8) {
                    MoveStat(label: "PWR", value: "\(move.power)", color: Theme.movePower,
                             help: "Power — base damage this move deals before type effectiveness and stats.")
                    if move.isFast {
                        MoveStat(label: "NRG", value: "+\(move.energyGain)", color: Theme.moveEnergy,
                                 help: "Energy gained — energy this fast move adds to your meter each use.")
                        if let turns = move.turns {
                            MoveStat(label: "TURNS", value: "\(turns)", color: Theme.moveDuration,
                                     help: String(format: "Turns — duration in 0.5s battle turns (%d turns = %.1fs).", turns, Double(turns) * 0.5))
                        }
                    } else {
                        MoveStat(label: "NRG", value: "\(move.energy)", color: Theme.moveEnergy,
                                 help: "Energy cost — energy required to fire this charged move.")
                        if let countText = move.chargeCounts(fastEnergyGain: fastEnergyGain) {
                            MoveStat(label: "COUNT", value: countText, color: Theme.moveDuration,
                                     help: "Count — fast moves needed to reach this move on each of the next 5 throws, carrying leftover energy between them.")
                        }
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func selectionButton(id: String, label: String) -> some View {
        Button {
            selection = id
        } label: {
            if id == selection {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }

    /// Menu label: move name, Elite TM / Legacy designation, "(Recommended)"
    /// flag, and DPS/EPS (fast) or DPE (charged).
    private func optionLabel(_ id: String) -> String {
        guard let m = store.move(id: id) else { return id }
        var name = m.name
        if let designation = species.moveDesignation(for: id) {
            name += " (\(designation.label))"
        }
        if id == recommendedId { name += " (Recommended)" }
        if m.isFast {
            let turns = m.turns ?? max(m.cooldown / 500, 1)
            let seconds = Double(turns) * 0.5
            guard seconds > 0 else { return name }
            let dps = Double(m.power) / seconds
            let eps = Double(m.energyGain) / seconds
            return String(format: "%@  ·  %d turns · %.1f DPS · %.1f EPS", name, turns, dps, eps)
        } else if m.energy > 0 {
            let dpe = Double(m.power) / Double(m.energy)
            return String(format: "%@  ·  %d PWR · %.2f DPE", name, m.power, dpe)
        }
        return name
    }

}

/// A small colored chip showing one move statistic.
struct MoveStat: View {
    let label: String
    let value: String
    let color: Color
    /// Tooltip shown on hover (macOS) and surfaced to VoiceOver.
    var help: String = ""

    var body: some View {
        HStack(spacing: 4) {
            Text(label)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.white.opacity(0.85))
            Text(value)
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(.white)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(color, in: Capsule())
        .help(help)
    }
}

// MARK: - Full 9-scenario matchup sheet

/// Reuses `MatchupDetailView` (grid + stacked timelines + scrubber) for the
/// counter/win-row sheet, pre-populating both sides from the tapped matchup.
private struct MatchupDetailSheetView: View {
    let entry: RankingEntry
    let fastMoveId: String
    let chargedMoveIds: [String]
    let matchup: RankingEntry.Matchup
    let store: RankingsStore
    let hiddenCups: HiddenCupsStore
    let onDismiss: () -> Void

    @State private var model = MatchupModel()

    var body: some View {
        NavigationStack {
            MatchupDetailView(store: store, model: model, hiddenCups: hiddenCups)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: onDismiss)
                    }
                }
        }
        #if os(macOS)
        .frame(minWidth: 580, minHeight: 640)
        #endif
        .onAppear {
            guard !model.hasBothSides else { return }
            let shadow = store.pokemonById[entry.speciesId]?.isShadow ?? false
            let memberA = TeamMember(
                speciesId: entry.speciesId,
                fastMoveId: fastMoveId,
                chargedMoveIds: chargedMoveIds,
                shadow: shadow)
            model.set(memberA, side: .a)
            if let memberB = model.makeMember(speciesId: matchup.opponent, store: store) {
                model.set(memberB, side: .b)
            }
        }
    }
}
