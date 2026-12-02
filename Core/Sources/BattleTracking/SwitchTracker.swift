//
//  SwitchTracker.swift
//  PokeParty
//
//  The practice battler's switch state (docs/PLAN_practice_battler.md): which
//  bench Pokémon each switch card is, its HP, whether a switch is ready, and
//  which forced-prompt option is which Pokémon.
//
//  The cards carry no names, but they always list the bench in *party order*
//  (the party-select screen, left to right; the leftmost leads), skipping the
//  active Pokémon and any fainted one. So the party roster plus the active
//  name and the faints decide every card. The roster comes from the
//  party-select screen, voted over its frames since OCR slips now and then;
//  sessions that start without one learn it from the lead, the forced prompt
//  (same order) and which Pokémon came in after a card tap.
//
//  Fed with `BattleSnapshot`s; time is passed in, so replays are deterministic.
//

import BattleCore
import BattleObservation
import Foundation

public struct SwitchTracker: Sendable {
    /// A switch card's Pokémon.
    public struct BenchSlot: Equatable, Sendable {
        /// The card: 0 upper, 1 lower.
        public var card: Int
        /// Where it sits in the party (0 = lead).
        public var partyIndex: Int
        /// Nil until the roster has it.
        public var name: String?
        /// From the card's HP bar, the last time the card was seen (nil: not seen yet, assume full).
        public var hp: Double?
    }

    public static let cooldown = TimeInterval(BattleRules.switchCooldownMilliseconds) / 1000
    /// How long after a tap (ours, or a recorded click) a new active name is taken as its result.
    public static let tapWindow: TimeInterval = 4

    /// The party, by party index; nil where it isn't known yet.
    public private(set) var roster: [String?] = [nil, nil, nil]
    /// Where each roster name came from ("party", "lead", "prompt", "tap", "only one left").
    public private(set) var rosterSource: [String?] = [nil, nil, nil]
    /// The active Pokémon's party index, when its name is on the roster.
    public private(set) var active: Int?
    /// The header's name for the active Pokémon, as last read.
    public private(set) var activeName: String?
    public private(set) var fainted: Set<Int> = []
    /// Our team's species (from the host, when it knows the team). The party screen shows nicknames and the battle
    /// can show the species ("Shellos41" on the party screen, "Gastrodon" in battle): a battle name that's one of
    /// these belongs to the one roster slot whose name is none of them.
    public var teamNames: [String] = []
    public private(set) var inBattle = false
    /// Changes on every battle start, including a rematch inferred from the header.
    public private(set) var battleNumber = 0
    /// When the last voluntary switch went through (nil: none yet this battle).
    public private(set) var lastVoluntarySwitch: TimeInterval?
    /// When the last forced switch (after a faint) went through.
    public private(set) var lastForcedSwitch: TimeInterval?
    /// The forced-switch prompt, while it's up.
    public private(set) var prompt: SwitchPrompt?
    /// Each card's lit share, smoothed over the frames it was visible (reset when the bench changes).
    public private(set) var cardLit: [Int: Double] = [:]
    /// What the tracker learned or decided, oldest first, for the replay log. Drain with `takeNotes()`.
    public private(set) var notes: [String] = []

    private var hp: [Int: Double] = [:]
    /// Our Pokémon left, as the header last showed it.
    public private(set) var myAlive: Int?
    private var pendingTap: (card: Int, bench: [Int], t: TimeInterval)?
    /// The last change of active Pokémon with no card tap and no faint seen before it: the game sending in the
    /// last one after a faint whose "Pokémon left" drop is read only after the new name. If the drop follows
    /// within `untappedSwapWindow`, the one that left is the one that fainted.
    private var untappedSwap: (previous: Int, t: TimeInterval, voluntaryBefore: TimeInterval?)?
    public static let untappedSwapWindow: TimeInterval = 10
    /// An unmatched header name, and how many reads in a row (see `placeIfSteady`).
    private var unplaced: (name: String, count: Int)?
    public static let steadyReads = 5
    /// Party-select votes per slot: clusters of matching reads, each with its raw spellings' counts.
    private var votes: [[Cluster]] = [[], [], []]
    private var votesTitle: String?

    private struct Cluster: Sendable {
        var key: String
        var count = 0
        var spellings: [String: Int] = [:]
        var display: String { spellings.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key ?? key }
    }

    public init() {}

    // MARK: - Reading

    /// The bench in party order: what the switch cards show, upper card first.
    public var bench: [BenchSlot] {
        guard let active else { return [] }
        return (0..<3).filter { $0 != active && !fainted.contains($0) }.enumerated().map { card, index in
            BenchSlot(card: card, partyIndex: index, name: roster[index], hp: hp[index])
        }
    }

    /// The card showing `name`, if it's on the bench.
    public func card(for name: String) -> BenchSlot? {
        guard let index = PokemonNameMatching.bestMatch(name, in: roster) else { return nil }
        return bench.first { $0.partyIndex == index }
    }

    /// Seconds until a voluntary switch is allowed (0: now). From our own timer; the cards' lit share
    /// (`cardLit`) is there to confirm it.
    /// A bench card was tapped this recently and the swap hasn't been read yet (a new name, a prompt).
    public func cardTapPending(at t: TimeInterval) -> Bool {
        pendingTap.map { t - $0.t <= Self.tapWindow } ?? false
    }

    /// When the card tap still waiting to be read was made (nil: none).
    public var cardTapAt: TimeInterval? { pendingTap?.t }

    /// The card being tapped, until the active Pokémon changes or the attempt is cleared.
    public var pendingCard: Int? { pendingTap?.card }

    /// The host saw the card tap go nowhere (the battle view went on, or came back after their charged move, with
    /// the same Pokémon out): forget it, so a switch can be tapped again before `tapWindow` runs out.
    public mutating func cardTapLost() {
        guard pendingTap != nil else { return }
        pendingTap = nil
        note("card tap didn't take")
    }

    public func switchReadyIn(at t: TimeInterval) -> TimeInterval {
        guard let last = lastVoluntarySwitch else { return 0 }
        return max(0, last + Self.cooldown - t)
    }

    /// The prompt option to tap to bring in `partyIndex`.
    public func promptOption(for partyIndex: Int) -> SwitchOption? {
        guard let prompt, let name = roster[partyIndex] else { return nil }
        return prompt.options.min { PokemonNameMatching.distance($0.name, name) < PokemonNameMatching.distance($1.name, name) }
            .flatMap { PokemonNameMatching.matches($0.name, name) ? $0 : nil }
    }

    public mutating func takeNotes() -> [String] {
        defer { notes = [] }
        return notes
    }

    // MARK: - Input

    /// A switch card was tapped (by us, or a recorded click): the next new active name is that card's
    /// Pokémon, which fills in the roster when it wasn't known.
    public mutating func noteCardTap(_ card: Int, at t: TimeInterval) {
        // With one Pokémon left on the bench only the upper card shows; a tap below it hits nothing.
        guard active != nil, card < bench.count else { return }
        pendingTap = (card, bench.map(\.partyIndex), t)
    }

    public mutating func apply(_ s: BattleSnapshot, at t: TimeInterval) {
        if let screen = s.partyScreen { vote(screen) }
        if s.result != nil, inBattle {
            inBattle = false
            note("battle over")
        }
        if s.battleStarted == true, !inBattle { startBattle(at: t) }

        if let alive = s.myAlive {
            // A full header after Pokémon were lost is a new battle whose result screen was missed.
            if !inBattle || (alive == 3 && s.opponentAlive == 3 && (myAlive ?? 3) < 3) { startBattle(at: t) }
            if let old = myAlive, alive < old {
                if let swap = untappedSwap, t - swap.t <= Self.untappedSwapWindow, swap.previous != active {
                    // Not a switch: the faint was read late. The one that left fainted.
                    fainted.insert(swap.previous)
                    lastVoluntarySwitch = swap.voluntaryBefore
                    lastForcedSwitch = swap.t
                    cardLit = [:]
                    note("\(roster[swap.previous] ?? "previous") fainted (read after the send-in)")
                } else if let active {
                    fainted.insert(active)
                    cardLit = [:]
                }
                untappedSwap = nil
                pendingTap = nil
                note("\(activeName ?? "active") fainted (\(alive) left)")
            }
            myAlive = alive
        }
        if inBattle, let name = s.myName, name != activeName { activeChanged(to: name, at: t) }
        if inBattle, let name = s.myName { placeIfSteady(name, at: t) }

        if let cards = s.switchCards, !cards.isEmpty {
            let bench = bench
            for card in cards where card.slot < bench.count {
                hp[bench[card.slot].partyIndex] = card.hp
                cardLit[card.slot] = cardLit[card.slot].map { $0 * 0.7 + card.lit * 0.3 } ?? card.lit
            }
        }

        if let shown = s.switchPrompt {
            prompt = shown
            learn(fromPrompt: shown)
        }
        if s.switchPromptShowing == false { prompt = nil }
    }

    // MARK: - Battle lifecycle

    /// The battle's over (the host says so — "Next game"): the next "GO" or full header starts a new one.
    public mutating func endBattle() {
        guard inBattle else { return }
        inBattle = false
        note("battle over (next game)")
    }

    private mutating func startBattle(at t: TimeInterval) {
        battleNumber += 1
        inBattle = true
        // A rematch can skip the party screen: keep the last roster unless new votes came in.
        if votes.contains(where: { !$0.isEmpty }) {
            roster = votes.map { $0.max { $0.count < $1.count }?.display }
            rosterSource = roster.map { $0 == nil ? nil : "party" }
            note("roster from party screen: " + roster.map { $0 ?? "?" }.joined(separator: ", "))
        }
        votes = [[], [], []]
        votesTitle = nil
        // The lead is always the party's leftmost, whether or not its name can be read
        // (the header drops short nicknames like "ML 2").
        active = 0
        activeName = nil
        fainted = []
        hp = [:]
        cardLit = [:]
        myAlive = nil
        lastVoluntarySwitch = nil
        lastForcedSwitch = nil
        prompt = nil
        pendingTap = nil
        untappedSwap = nil
        unplaced = nil
        note("battle start")
    }

    private mutating func vote(_ screen: PartyScreen) {
        if inBattle {
            // The party screen means the last battle is over, even if its result wasn't read.
            inBattle = false
        }
        // Swiping the carousel shows another party: start counting again.
        if let title = screen.title, votesTitle.map({ !PokemonNameMatching.matches($0, title) }) ?? true {
            if votesTitle != nil { votes = [[], [], []] }
            votesTitle = title
        }
        for (slot, member) in screen.slots {
            let key = PokemonNameMatching.normalized(member.name)
            guard !key.isEmpty else { continue }
            if let index = votes[slot].indices.first(where: { PokemonNameMatching.matches(votes[slot][$0].key, key) }) {
                votes[slot][index].count += 1
                votes[slot][index].spellings[member.name, default: 0] += 1
            } else {
                votes[slot].append(Cluster(key: key, count: 1, spellings: [member.name: 1]))
            }
        }
    }

    private mutating func activeChanged(to name: String, at t: TimeInterval) {
        let previous = active, first = activeName == nil
        let tapped = pendingTap.map { t - $0.t <= Self.tapWindow } ?? false
        activeName = name
        var index = PokemonNameMatching.bestMatch(name, in: roster)
        if index == nil { index = placeBySpecies(name) }
        if index == nil { index = place(name, first: first, at: t) }
        pendingTap = nil
        guard let index, index != previous else {
            // Most often an OCR slip; a real switch to an unknown slot is placed by a tap or the prompt.
            if index == nil { note("active \(name) isn't on the roster") }
            return
        }
        active = index
        cardLit = [:]
        if first {
            note("lead \(name)")
        } else if let previous {
            if fainted.contains(previous) {
                lastForcedSwitch = t
                note("forced switch to \(name)")
            } else {
                untappedSwap = tapped ? nil : (previous, t, lastVoluntarySwitch)
                lastVoluntarySwitch = t
                note("switch to \(name)")
            }
        }
    }

    /// A header name that matches no one, read steadily, when only one slot can be out (not active, not fainted):
    /// it's that one, under a name the roster got wrong. Steady so an OCR slip isn't taken for a Pokémon.
    private mutating func placeIfSteady(_ name: String, at t: TimeInterval) {
        guard PokemonNameMatching.bestMatch(name, in: roster) == nil else { unplaced = nil; return }
        if let u = unplaced, PokemonNameMatching.matches(u.name, name) { unplaced?.count += 1 } else { unplaced = (name, 1) }
        let candidates = (0..<3).filter { $0 != active && !fainted.contains($0) }
        guard let u = unplaced, u.count >= Self.steadyReads, candidates.count == 1 else { return }
        let slot = candidates[0], old = roster[slot]
        roster[slot] = name
        rosterSource[slot] = "only one it can be"
        note("roster[\(slot)] = \(name) (only one it can be\(old.map { ", was \($0)" } ?? ""))")
        unplaced = nil
        activeChanged(to: name, at: t)
    }

    /// The one roster slot under a nickname that's no team species, when `name` is a team species none of the
    /// roster's names match.
    private func orphanSlot(forSpecies name: String) -> Int? {
        func isSpecies(_ n: String) -> Bool {
            teamNames.contains { PokemonNameMatching.matches($0, n) || PokemonNameMatching.normalized(n).hasPrefix(PokemonNameMatching.normalized($0)) }
        }
        guard isSpecies(name), PokemonNameMatching.bestMatch(name, in: roster) == nil, roster.allSatisfy({ $0 != nil }) else { return nil }
        let orphans = roster.indices.filter { roster[$0].map { !isSpecies($0) } ?? false }
        return orphans.count == 1 ? orphans[0] : nil
    }

    /// The bench card for a species the advice names (`BattleAdvisor` speaks species) whose party name is a
    /// nickname: "switch to Gastrodon" with "Shellos41" on the roster — or whose name isn't known at all yet.
    public func benchSlot(forSpecies name: String) -> BenchSlot? {
        guard let slot = orphanSlot(forSpecies: name) ?? teamOrderSlot(forSpecies: name) else { return nil }
        return bench.first { $0.partyIndex == slot }
    }

    /// With no party screen read (a rematch, or a recording started after it) the bench's names stay unknown
    /// until a prompt or a switch shows them, but the party is in the team's order: the unnamed slot where the
    /// team has `name`, as long as every name the roster does have sits where the team has it.
    /// Headers omit forms ("Palkia" for "Palkia (Origin)"), so use the bot's species-name matcher.
    private func teamOrderSlot(forSpecies name: String) -> Int? {
        guard teamNames.count == roster.count, let index = teamNames.firstIndex(where: { PokemonNameMatching.samePokemon($0, name) }),
              roster[index] == nil,
              roster.indices.allSatisfy({ i in roster[i].map { PokemonNameMatching.samePokemon(teamNames[i], $0) } ?? true })
        else { return nil }
        return index
    }

    /// A species name from the team for the one roster slot under a nickname that's no team species.
    private mutating func placeBySpecies(_ name: String) -> Int? {
        guard let slot = orphanSlot(forSpecies: name) else { return nil }
        let old = roster[slot] ?? "?"
        roster[slot] = name
        rosterSource[slot] = "species"
        note("roster[\(slot)] = \(name) (species, was \(old))")
        return slot
    }

    /// Finds a roster slot for a name that isn't on it yet.
    private mutating func place(_ name: String, first: Bool, at t: TimeInterval) -> Int? {
        var slot: Int?, source = ""
        if first, roster[0] == nil, fainted.isEmpty {
            // The first name of a battle is the lead, which is always the party's leftmost.
            (slot, source) = (0, "lead")
        } else if let tap = pendingTap, t - tap.t <= Self.tapWindow, tap.card < tap.bench.count,
                  roster[tap.bench[tap.card]] == nil {
            (slot, source) = (tap.bench[tap.card], "tap")
        } else if active.map(fainted.contains) ?? false, roster.filter({ $0 == nil }).count == 1,
                  let empty = roster.firstIndex(where: { $0 == nil }) {
            // A forced switch to the one Pokémon not yet named.
            (slot, source) = (empty, "only one left")
        }
        guard let slot else { return nil }
        roster[slot] = name
        rosterSource[slot] = source
        note("roster[\(slot)] = \(name) (\(source))")
        return slot
    }

    /// The prompt lists the bench in party order, like the cards: fill in names that aren't known, and replace
    /// ones that don't match (the party screen can be misread, or read off another party in the carousel:
    /// "Shellos41" for a Gastrodon, whose send-in then matched no one).
    private mutating func learn(fromPrompt shown: SwitchPrompt) {
        let bench = bench
        guard shown.options.count == bench.count else { return }
        for (option, slot) in zip(shown.options, bench) {
            if let name = slot.name, PokemonNameMatching.matches(option.name, name) { continue }
            guard PokemonNameMatching.bestMatch(option.name, in: roster) == nil else { continue }
            let old = roster[slot.partyIndex]
            roster[slot.partyIndex] = option.name
            rosterSource[slot.partyIndex] = "prompt"
            note("roster[\(slot.partyIndex)] = \(option.name) (prompt\(old.map { ", was \($0)" } ?? ""))")
        }
    }

    private mutating func note(_ text: String) { notes.append(text) }

}
