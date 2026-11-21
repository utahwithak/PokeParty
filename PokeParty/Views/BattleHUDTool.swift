//
//  BattleHUDTool.swift
//  PokeParty
//
//  Battle HUD as a top-level tool. A collapsible panel picks the team being
//  checked (edited in Team Builder); the detail hosts `OpponentCheckView`.
//

import SwiftUI

/// Collapsible panel at the top of the Battle HUD: every saved team across all
/// leagues, active cups first, with a search box and a league filter. Picking one switches the league
/// and loads the team, so the coach is ready for that league's battle.
struct BattleHUDTeamPanel: View {
    let store: RankingsStore
    let model: TeamBuilderModel
    let savedTeams: SavedTeamsStore

    @State private var searchText = ""
    /// `RankingFormat.id` to show, or nil for every league.
    @State private var leagueFilter: String?
    /// Collapsed once a team is picked, to give the battle controls the room.
    @AppStorage("battleHUDTeamPanelExpanded") private var isExpanded = true
    /// The team and league last picked here, restored on the next launch.
    @AppStorage("battleHUDLastTeamId") private var lastTeamId = ""
    @AppStorage("battleHUDLastFormatId") private var lastFormatId = ""
    /// Restore only once per launch, so later visits keep what Team Builder has open.
    private static var didRestoreLastTeam = false

    /// A league's saved teams. `format` is nil for a cup that's no longer
    /// running — its rankings aren't loaded, so its teams can't be coached.
    private struct LeagueGroup: Identifiable {
        let id: String
        let title: String
        let format: RankingFormat?
        let teams: [Team]
    }

    /// Active cups first, then the core leagues, then past cups.
    private var groups: [LeagueGroup] {
        let known = store.cupFormats + RankingFormat.coreLeagues
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let visible = savedTeams.teams.filter { team in
            query.isEmpty || matches(team, query: query)
        }

        var result: [LeagueGroup] = []
        for format in known {
            let teams = visible.filter { $0.matches(format) }
            if !teams.isEmpty {
                result.append(LeagueGroup(id: format.id, title: format.title, format: format, teams: teams))
            }
        }
        let pastCups = visible.filter { team in !known.contains { team.matches($0) } }
        for cup in Dictionary(grouping: pastCups, by: { "\($0.cup)-\($0.cp)" }).sorted(by: { $0.key < $1.key }) {
            let sample = cup.value[0]
            result.append(LeagueGroup(
                id: cup.key, title: "\(sample.cup) · \(sample.cp) CP (ended)",
                format: nil, teams: cup.value))
        }
        return result.filter { leagueFilter == nil || $0.id == leagueFilter }
    }

    /// Leagues that have any saved team, for the filter menu.
    private var filterOptions: [(id: String, title: String)] {
        let known = store.cupFormats + RankingFormat.coreLeagues
        var options = known.filter { format in savedTeams.teams.contains { $0.matches(format) } }
            .map { (id: $0.id, title: $0.title) }
        if savedTeams.teams.contains(where: { team in !known.contains { team.matches($0) } }) {
            options += Dictionary(grouping: savedTeams.teams.filter { team in !known.contains { team.matches($0) } },
                                  by: { "\($0.cup)-\($0.cp)" })
                .sorted { $0.key < $1.key }
                .map { (id: $0.key, title: "\($0.value[0].cup) · \($0.value[0].cp) CP (ended)") }
        }
        return options
    }

    /// The loaded team's name and members, shown on the collapsed header.
    private var loadedTeam: Team? {
        savedTeams.teams.first { $0.matches(store.format) && $0.members == model.members }
    }

    /// Open whenever no team is loaded, so there's always something to pick.
    private var showsList: Bool { isExpanded || model.members.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(showsList ? 90 : 0))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(loadedTeam?.name ?? "Team").font(.headline)
                        if !showsList {
                            Text(model.members.isEmpty
                                 ? "Choose a team"
                                 : model.members.map { store.name(forSpeciesId: $0.speciesId) }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    Spacer()
                    Text(showsList ? "Hide" : "Change")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showsList {
                HStack {
                    TextField("Search teams or Pokémon", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                    Picker("League", selection: $leagueFilter) {
                        Text("All leagues").tag(String?.none)
                        Divider()
                        ForEach(filterOptions, id: \.id) { Text($0.title).tag(String?.some($0.id)) }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()
                    .help("Show saved teams from one league")
                }
                teamList
            }
        }
        .padding(12)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
        .onAppear(perform: restoreLastTeam)
        // Cup formats load after launch; a remembered cup team waits for them.
        .onChange(of: store.cupFormats.map(\.id)) { restoreLastTeam() }
    }

    /// Saved teams grouped by league, scrolling inside a capped height so the
    /// panel never pushes the battle controls off a short window.
    private var teamList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 4) {
                if savedTeams.teams.isEmpty {
                    Text("Save a team from Team Builder and it will show up here.")
                        .foregroundStyle(.secondary)
                } else if groups.isEmpty {
                    Text("No teams match.").foregroundStyle(.secondary)
                }
                let allGroups = groups
                ForEach(allGroups.filter { $0.format != nil }) { group in
                    groupHeader(group)
                    ForEach(group.teams) { team in
                        teamRow(team, in: group)
                        Divider()
                    }
                }
                // Cups no longer in rotation can't be coached, so they sit apart.
                let past = allGroups.filter { $0.format == nil }
                if !past.isEmpty {
                    Text("Past leagues")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.top, 8)
                    ForEach(past) { group in
                        Text(group.title.replacingOccurrences(of: " (ended)", with: ""))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(group.teams) { team in
                            teamRow(team, in: group)
                            Divider()
                        }
                    }
                }
            }
        }
        .frame(maxHeight: 300)
    }

    private func groupHeader(_ group: LeagueGroup) -> some View {
        HStack(spacing: 6) {
            if let format = group.format {
                Image(systemName: format.isCoreLeague ? "shield.lefthalf.filled" : "trophy.fill")
                    .foregroundStyle(format.tint)
            }
            Text(group.title).font(.subheadline.weight(.semibold))
        }
        .padding(.top, 6)
    }

    /// Reopens the team last loaded here, in its league, the first time the HUD
    /// shows after launch. Later visits keep whatever Team Builder has open.
    private func restoreLastTeam() {
        guard !Self.didRestoreLastTeam, let teamId = UUID(uuidString: lastTeamId) else { return }
        guard let team = savedTeams.team(id: teamId) else {
            // The team was deleted; nothing to restore.
            Self.didRestoreLastTeam = true
            return
        }
        guard let format = (store.cupFormats + RankingFormat.coreLeagues).first(where: { $0.id == lastFormatId && team.matches($0) })
        else { return }
        Self.didRestoreLastTeam = true
        guard model.currentTeamId != teamId || store.format != format else { return }
        model.select(team, for: format)
        store.format = format
    }

    private func matches(_ team: Team, query: String) -> Bool {
        team.name.localizedCaseInsensitiveContains(query)
            || team.members.contains { store.name(forSpeciesId: $0.speciesId).localizedCaseInsensitiveContains(query) }
    }

    private func teamRow(_ team: Team, in group: LeagueGroup) -> some View {
        let isLoaded = group.format != nil && team.matches(store.format) && team.members == model.members
        return Button {
            guard let format = group.format else { return }
            model.select(team, for: format)
            store.format = format
            lastTeamId = team.id.uuidString
            lastFormatId = format.id
            Self.didRestoreLastTeam = true
        } label: {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(team.name).font(.headline)
                    Text(team.members.map { store.name(forSpeciesId: $0.speciesId) }.joined(separator: " · "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isLoaded {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.tint)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(group.format == nil)
        .help(group.format == nil ? "This cup has ended, so it can't be coached." : "Load this team into Battle HUD")
    }
}

/// Detail column: the coaching banner and its battle inputs, above the opponent check.
struct BattleHUDDetailView: View {
    let store: RankingsStore
    let model: TeamBuilderModel
    let savedTeams: SavedTeamsStore
    /// Jumps to the Team Builder, for the no-team guide.
    var openTeamBuilder: (() -> Void)?
    @State private var coach: BattleCoachModel
    @State private var opponents: [TeamMember] = []
    /// Opponent species whose fast move was picked by hand in Opponent Check (trusted over inference).
    @State private var confirmedFastMoves: Set<String> = []
    /// Listens for opponents sent from the iPhone while this screen is up.
    @State private var phoneLink = PhoneLinkServer()
    /// The opponent most recently detected or picked — the one on the field.
    @State private var activeOpponentId: String?
    /// Bumped to make the opponent slots clear along with the coach's state.
    @State private var resetToken = UUID()
    /// A past game picked from the set tracker; nil follows the game in progress.
    @State private var selectedBattleId: UUID?
    init(store: RankingsStore, model: TeamBuilderModel, savedTeams: SavedTeamsStore, history: BattleHistoryStore,
         openTeamBuilder: (() -> Void)? = nil) {
        self.store = store
        self.model = model
        self.savedTeams = savedTeams
        self.openTeamBuilder = openTeamBuilder
        _coach = State(initialValue: BattleCoachModel(history: history))
    }

    /// Whether the coaching bar on the right is showing.
    @AppStorage("battleHUDShowCoachBar") private var showCoachBar = true
    /// Width of the whole detail column, to pick side-by-side or stacked layout.
    @State private var availableWidth: CGFloat = 1000
    /// Width of the coaching bar, set by dragging its left edge.
    @AppStorage("battleHUDCoachBarWidth") private var storedCoachBarWidth = 340.0
    private static let coachBarWidthRange: ClosedRange<Double> = 260...640
    private var coachBarWidth: Binding<Double> {
        Binding(get: { min(max(storedCoachBarWidth, Self.coachBarWidthRange.lowerBound), Self.coachBarWidthRange.upperBound) },
                set: { storedCoachBarWidth = $0 })
    }
    /// Below this the coaching bar can't sit beside the main panel, so it stacks above it.
    /// Three Pokémon cards need about 860pt across, plus the bar. Stacking
    /// the bar instead keeps all three cards in a row on a 1440pt-wide window.
    private static let mainPanelMinWidth: CGFloat = 880
    private var isWide: Bool { availableWidth >= Self.mainPanelMinWidth + coachBarWidth.wrappedValue }
    #if os(iOS)
    /// iPad: this device's own Screen Scan also feeds the coach.
    @Environment(OpponentScanModel.self) private var scan
    #endif
    #if os(macOS) && BETA_SCAN
    /// Mac: this Mac's iPhone Mirroring / Device Hub window can feed the coach instead.
    @State private var screenSource = ScreenCoachSource()
    #endif

    /// Where the coach's live readings come from right now.
    private var detectionSource: String? {
        #if os(iOS)
        if scan.isScanning { return "this iPad" }
        #endif
        #if os(macOS) && BETA_SCAN
        if screenSource.isRunning { return screenSource.source.rawValue }
        #endif
        return phoneLink.phoneName != nil ? "your iPhone" : nil
    }

    var body: some View {
        // The main panel is always the first child of the same stack, so resizing
        // across the wide/narrow threshold keeps its identity — and with it the
        // opponent slots, edited movesets and lead held in its @State. Narrow
        // windows just drop the side bar (the coaching content moves inside the panel).
        HStack(spacing: 0) {
            mainPanel
                .frame(minWidth: 0, maxWidth: .infinity)
            if isWide && showCoachBar {
                // Dragging can't widen the bar past the point where the layout would stack.
                let maxWidth = max(Self.coachBarWidthRange.lowerBound,
                                   min(Self.coachBarWidthRange.upperBound, availableWidth - Self.mainPanelMinWidth))
                CoachBarDivider(width: coachBarWidth, range: Self.coachBarWidthRange.lowerBound...maxWidth)
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        coachContent
                        // Reference, not live coaching, so it sits last.
                        BattleInsightsSection(coach: coach, store: store, team: model.members)
                    }
                    .padding(16)
                }
                    .frame(width: coachBarWidth.wrappedValue)
                    .transition(.move(edge: .trailing))
            }
        }
        .clipped()
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .animation(.easeInOut(duration: 0.2), value: showCoachBar)
        .toolbar {
            ToolbarItem {
                Button {
                    showCoachBar.toggle()
                } label: {
                    Label(showCoachBar ? "Hide Coaching Bar" : "Show Coaching Bar",
                          systemImage: "sidebar.trailing")
                }
                .help(showCoachBar ? "Hide the coaching bar" : "Show the coaching bar")
            }
        }
        .navigationTitle("Battle HUD")
        .onAppear {
            phoneLink.start()
            // Every snapshot is applied, in order: watching `latestSnapshot` would drop
            // one that lands in the same UI turn as the next.
            phoneLink.onSnapshot = { snapshot in
                coach.apply(snapshot, team: model.members, opponents: opponents, store: store)
            }
            #if os(iOS)
            scan.onSnapshot = { snapshot in
                coach.apply(snapshot, team: model.members, opponents: opponents, store: store)
            }
            #endif
            refresh()
        }
        .onDisappear {
            #if os(macOS) && BETA_SCAN
            screenSource.stop()
            #endif
            phoneLink.stop()
            phoneLink.onSnapshot = nil
            #if os(iOS)
            scan.onSnapshot = nil
            #endif
        }
        .onChange(of: coach.inputs) { refresh() }
        .onChange(of: coach.seenOpponentMoves) { refresh() }
        .onChange(of: model.members) { refresh() }
        .onChange(of: opponents) {
            syncActiveOpponent()
            refresh()
        }
        .onChange(of: activeOpponentId) { syncActiveOpponent() }
        .onChange(of: store.format) { refresh() }
    }

    /// Right-hand column: the coach's call, the switch timers, the battle log (where the
    /// coach writes what to do for each matchup as the game goes), and the sim's review
    /// of the game once it's over.
    private var coachContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            #if os(macOS) && BETA_SCAN
            if screenSource.isRunning {
                ShadowCallCard(source: screenSource)
            }
            #endif
            CoachBanner(coach: coach)
            TempoCard(coach: coach)
            BattleLogSection(coach: coach, store: store, selectedId: selectedBattleId)
            BattleReviewSection(coach: coach, store: store, team: model.members, selectedId: selectedBattleId)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Left column: connection, battle inputs, and both teams. In a narrow
    /// window the coaching content sits on top, since there's no room beside it.
    #if os(macOS) && BETA_SCAN
    /// The Read Screen shadow battler's shield and throw calls for this team (see `BattleAdvisor`).
    private var advisor: BattleAdvisor? {
        guard let built = TeamBuilderModel.buildTeam(model.members, store: store) else { return nil }
        let team = zip(built.combatants, built.stats).compactMap { c, stats in
            MatchupSimulator.makeBattlePokemon(c, stats: stats, movesById: store.movesById, shields: 2)
                .map { (battler: $0, speciesName: c.species.speciesName) }
        }
        // The meta the shield rollouts fill unrevealed opponents from, as the coach's.
        let pool = TeamFinderModel.buildPool(entries: store.entries, poolSize: 40, cpCap: store.format.cp,
                                             pokemonById: store.pokemonById)
        return BattleAdvisor(team: team, pokemon: store.allPokemon, rankings: store.entries,
                             moves: Array(store.movesById.values), cpCap: store.format.cp, pool: pool)
    }
    #endif

    private var mainPanel: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                BattleHUDTeamPanel(store: store, model: model, savedTeams: savedTeams)
                if model.members.isEmpty {
                    noTeamGuide
                } else {
                    if !isWide && showCoachBar {
                        coachContent
                    }
                    CoachConnectionRow(phoneLink: phoneLink, store: store)
                    #if os(macOS) && BETA_SCAN
                    ScreenCoachRow(source: screenSource) {
                        // Banked energy goes to the coach, so a switch-in that's charged counts as such.
                        screenSource.onEnergy = { energies in coach.setMyEnergy(energies, team: model.members, store: store) }
                        screenSource.onOpponentEnergy = { estimates in coach.setOpponentEnergy(estimates, opponents: opponents, store: store) }
                        // HP bars and who's out from the trackers, so the coach needs no hand input for them.
                        screenSource.onTracked = { tracked in coach.setTracked(tracked, team: model.members, opponents: opponents, store: store) }
                        screenSource.start(into: phoneLink, moves: store.movesById.values, catalog: store.opponentCatalog,
                                           advisor: advisor, team: model.members)
                        screenSource.setOpponents(opponents, confirmedFast: confirmedFastMoves, store: store)
                    }
                    #endif
                    BattleHistorySection(coach: coach, store: store, team: model.members, selectedId: $selectedBattleId,
                                         onNewGame: { newBattle() }, onNewSet: { newBattle(newSet: true) })
                    CoachInputsPanel(coach: coach, team: model.members, store: store,
                                     detecting: detectionSource != nil && coach.hasPhoneData,
                                     source: detectionSource ?? "your iPhone")
                    teamCards
                    OpponentCheckView(
                        store: store, model: model,
                        onOpponentsChange: { opponents = $0 },
                        observedFastMoves: coach.observedFastMoves,
                        seenChargedMoves: coach.seenOpponentMoves,
                        onConfirmedFastMoves: { confirmedFastMoves = $0 },
                        onActiveOpponent: { activeOpponentId = $0 },
                        resetToken: resetToken,
                        faintedOpponents: coach.inputs.opponentFainted,
                        onToggleOpponentFainted: { index in
                            if coach.inputs.opponentFainted.contains(index) {
                                coach.inputs.opponentFainted.remove(index)
                            } else {
                                coach.inputs.opponentFainted.insert(index)
                            }
                        },
                        phoneLink: phoneLink)
                    // With the coach bar beside the panel the insights live there, under the coaching.
                    if !(isWide && showCoachBar) {
                        BattleInsightsSection(coach: coach, store: store, team: model.members)
                    }
                }
                AttributionFooter()
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        #if os(macOS) && BETA_SCAN
        // What Opponent Check knows (movesets, hand-picked fast moves, shadow) beats the screen's guesses.
        .onChange(of: opponents) { screenSource.setOpponents(opponents, confirmedFast: confirmedFastMoves, store: store) }
        .onChange(of: confirmedFastMoves) { screenSource.setOpponents(opponents, confirmedFast: confirmedFastMoves, store: store) }
        #endif
    }

    /// Shown instead of the battle controls until a team is loaded.
    private var noTeamGuide: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(savedTeams.teams.isEmpty ? "Build a team to start coaching" : "Pick a team to start coaching",
                  systemImage: "person.3.fill")
                .font(.headline)
            Text("The coach compares your three Pokémon against each opponent, so it needs a team first.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if savedTeams.teams.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    guideStep(1, "Open Team Builder and choose the league you're playing.")
                    guideStep(2, "Add three Pokémon and set their moves.")
                    guideStep(3, "Save the team, then come back here and pick it.")
                }
                if let openTeamBuilder {
                    Button(action: openTeamBuilder) {
                        Label("Open Team Builder", systemImage: "person.3")
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                Text("Choose one of your saved teams in the panel above, or build a new one.")
                    .font(.subheadline)
                if let openTeamBuilder {
                    Button("Open Team Builder", action: openTeamBuilder)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func guideStep(_ number: Int, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(number)")
                .font(.caption.weight(.bold))
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color.accentColor, in: Circle())
            Text(text).font(.subheadline)
        }
    }

    /// Starts over: opponents cleared, shields back to two each, nobody fainted.
    /// A new set is the same thing in a fresh set.
    private func newBattle(newSet: Bool = false) {
        selectedBattleId = nil
        activeOpponentId = nil
        coach.newBattle(format: store.format, newSet: newSet)
        resetToken = UUID()
    }

    /// Points the coach at the most recently seen opponent. Done on a new
    /// sighting only, so choosing a different one by hand sticks.
    private func syncActiveOpponent() {
        guard let id = activeOpponentId, let index = opponents.firstIndex(where: { $0.speciesId == id }),
              coach.inputs.opponentActive != index else { return }
        // A missed faint banner: their Pokémon-left count is lower than the faints
        // seen, and someone new is out, so the one that was out has fainted.
        let previous = coach.inputs.opponentActive
        if coach.opponentActiveEstablished, opponents.indices.contains(previous),
           !coach.inputs.opponentFainted.contains(previous),
           coach.inputs.opponentAlive < 3 - coach.inputs.opponentFainted.count {
            coach.inputs.opponentFainted.insert(previous)
            coach.inputs.opponentHP[previous] = nil
        }
        coach.inputs.opponentActive = index
        coach.opponentActiveEstablished = true
    }

    /// The team being coached, with the same editable moves and fast-move
    /// counts as the Team Builder.
    @ViewBuilder
    private var teamCards: some View {
        if !model.members.isEmpty {
            // Side by side when wide; stacked when three cards won't fit.
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) { teamCardItems(padEmpty: true) }
                VStack(spacing: 12) { teamCardItems(padEmpty: false) }
            }
        }
    }

    @ViewBuilder
    private func teamCardItems(padEmpty: Bool) -> some View {
        ForEach(0..<TeamBuilderModel.maxMembers, id: \.self) { index in
            if index < model.members.count {
                let fainted = coach.inputs.fainted.contains(index)
                let active = coach.inputs.myActive == index && !fainted
                TeamMemberCard(
                    index: index, store: store, model: model,
                    showsEditControls: false, isFainted: fainted,
                    onToggleFainted: {
                        if fainted { coach.inputs.fainted.remove(index) } else { coach.inputs.fainted.insert(index) }
                    })
                    .overlay(
                        RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(active ? AnyShapeStyle(.tint) : AnyShapeStyle(.clear), lineWidth: 2))
                    // Tapping the card makes it the Pokémon on the field.
                    .contentShape(Rectangle())
                    .onTapGesture { if !fainted { coach.inputs.myActive = index } }
            } else if padEmpty {
                Color.clear.frame(maxWidth: .infinity)
            }
        }
    }

    private func refresh() {
        coach.refresh(team: model.members, opponents: opponents, store: store)
    }
}
