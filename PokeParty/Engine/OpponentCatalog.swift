//
//  OpponentCatalog.swift
//  PokeParty
//
//  What `OpponentTracker` needs from the game master and a league's rankings:
//  each species' fast moves weighted by usage, its charged moves' costs, and
//  how much of our Pokémon's HP one of their fast moves takes — all looked up
//  by the names the screen shows (species names for opponents; ours may be
//  nicknames, "Vigor 66", so a prefix of the species name counts too).
//
//  Stats are the league's rank-1 IVs (the rankings' `stats`), so a share is
//  good to about the spread the tracker allows for (IVs, shadow, buffs).
//

import BattleTracking
import BattleObservation
import BattleCore
import Foundation

nonisolated struct OpponentCatalog: Sendable {
    private struct Entry: Sendable {
        var pokemon: Pokemon
        var atk: Double
        var def: Double
        var hp: Double
        /// Fast-move usage in the rankings (nil: not ranked).
        var usage: [String: Double]?
        /// The rankings' recommended fast move (their moveset's first).
        var recommended: String?
    }

    private let entries: [String: Entry]
    private let ranked: Set<String>
    /// Evolution family by species id. The game master leaves some evolved forms without one (Gastrodon): those
    /// take the family of the species that lists them as an evolution (Shellos').
    private let families: [String: String]
    private let moves: [String: Move]
    /// The entries sharing a name on screen, by that name's key: forms show without theirs ("Kyurem" is
    /// Kyurem, Kyurem (White) and Kyurem (Black); "Stunfisk" is also Stunfisk (Galarian)). Megas aren't included.
    private let forms: [String: [String]]
    /// Place in the rankings by species id (lower is better).
    private let rankIndex: [String: Int]

    init(pokemon: [Pokemon], moves: [Move], rankings: [RankingEntry], cpCap: Int) {
        let ranks = Dictionary(rankings.map { ($0.speciesId, $0) }, uniquingKeysWith: { a, _ in a })
        var entries: [String: Entry] = [:]
        for p in pokemon where !p.isShadow && p.released != false {
            let key = Self.key(p.speciesName)
            // The first species by a name wins unless a later one is ranked and it isn't.
            if let existing = entries[key], existing.usage != nil || ranks[p.speciesId] == nil { continue }
            let rank = ranks[p.speciesId]
            let stats: (atk: Double, def: Double, hp: Double)
            if let s = rank?.stats {
                stats = (s.atk, s.def, s.hp)
            } else if let s = Self.cappedStats(p.baseStats, cpCap: cpCap) {
                stats = s
            } else { continue }
            let usage = rank?.moves.map { Dictionary($0.fastMoves.map { ($0.moveId, $0.uses ?? 0) }, uniquingKeysWith: { a, _ in a }) }
            entries[key] = Entry(pokemon: p, atk: stats.atk, def: stats.def, hp: stats.hp, usage: usage,
                                 recommended: rank?.moveset.first)
        }
        self.entries = entries
        forms = Dictionary(grouping: entries.filter { !$0.value.pokemon.isMegaEvolution }.keys) {
            Self.key(Self.screenName(entries[$0]!.pokemon.speciesName))
        }
        rankIndex = Dictionary(rankings.enumerated().map { ($1.speciesId, $0) }, uniquingKeysWith: { a, _ in a })
        var families: [String: String] = [:]
        for p in pokemon { if let id = p.family?.id { families[p.speciesId] = id } }
        for p in pokemon {
            guard let id = p.family?.id else { continue }
            for evolution in p.family?.evolutions ?? [] where families[evolution] == nil { families[evolution] = id }
        }
        self.families = families
        ranked = Set(entries.filter { $0.value.usage != nil }.map(\.key))
        self.moves = Dictionary(moves.map { ($0.moveId, $0) }, uniquingKeysWith: { a, _ in a })
    }

    /// Stats for an unranked species: 15/15/15 at the highest level under the cap (the full IV search
    /// is too slow to run for every species here, and it's within the tracker's spread anyway).
    private static func cappedStats(_ base: Pokemon.BaseStats, cpCap: Int) -> (atk: Double, def: Double, hp: Double)? {
        let ivs = IVs(atk: 15, def: 15, hp: 15)
        guard let m = IVCalculator.cpms.prefix(Int((IVCalculator.defaultLevelCap - 1) * 2) + 1).last(where: {
            IVCalculator.cp(baseAtk: base.atk, baseDef: base.def, baseHp: base.hp, ivs: ivs, cpm: $0) <= cpCap
        }) ?? IVCalculator.cpms.first else { return nil }
        return (m * Double(base.atk + 15), m * Double(base.def + 15), (m * Double(base.hp + 15)).rounded(.down))
    }

    static func key(_ name: String) -> String {
        SwitchTracker.latinLookalikes(name).lowercased().filter { $0.isLetter && $0.isASCII }
    }

    /// The species an opponent's name (as read) is: exact, else the closest within the tracker's tolerance,
    /// else one whose name starts with it — forms show without theirs ("Gourgeist" is "Gourgeist (Average)").
    private func entry(opponent name: String) -> Entry? {
        let k = Self.key(name)
        if let e = entries[k] { return e }
        let close = entries.keys.filter { SwitchTracker.matches($0, k) }
        if let best = close.min(by: { (ranked.contains($0) ? 0 : 1, FaintedMessage.editDistance($0, k)) < (ranked.contains($1) ? 0 : 1, FaintedMessage.editDistance($1, k)) }) {
            return entries[best]
        }
        return entry(prefix: k)
    }

    /// The name the screen shows for a species: without its form in brackets ("Kyurem (White)" → Kyurem).
    static func screenName(_ speciesName: String) -> String {
        String(speciesName.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces)
    }

    /// What the screen shows besides the name that tells forms apart.
    struct FormClues: Sendable, Equatable {
        /// The CP in the header (nil: not read).
        var cp: Int?
        /// The type icons' fill colours (`OpponentTypeReader`).
        var icons: [IconColor] = []
        /// Charged moves seen thrown, by name.
        var seenMoves: [String] = []
        /// The form (species id) the sprite votes settled on (`FormVotes.decided`).
        var sprite: String?
        /// The form picked by hand in Opponent Check: over the sprite, if it still fits.
        var picked: String?
    }

    /// The forms sharing an opponent's name (as read) that fit `clues` — knowing every move seen, able to
    /// reach the CP, typed like the icons — and the one the name matched. Nil when the name isn't shared
    /// by several forms (or carries its form: "Kyurem (White)", as resolved earlier, is that form).
    private func formCandidates(_ name: String, clues: FormClues) -> (named: Entry, fitting: [Entry])? {
        guard let named = entry(opponent: name), !name.contains("("),
              let keys = forms[Self.key(Self.screenName(named.pokemon.speciesName))], keys.count > 1 else { return nil }
        var candidates = keys.compactMap { entries[$0] }
        let knowing = candidates.filter { e in
            let charged = (e.pokemon.chargedMoves + (e.pokemon.extraChargedMoves ?? [])).compactMap { moves[$0]?.name }
            return clues.seenMoves.allSatisfy { seen in charged.contains { EnergyTracker.sameMove($0, seen) } }
        }
        if !knowing.isEmpty { candidates = knowing }
        let ids = Set(OpponentNameMatcher.narrow(
            OpponentNameMatcher.narrow(candidates.map(\.pokemon), byCP: clues.cp), byIcons: clues.icons).map(\.speciesId))
        return (named, candidates.filter { ids.contains($0.pokemon.speciesId) })
    }

    /// The species ids of the forms sharing `name` that still fit `clues` (see `formCandidates`): one means the
    /// clues settled it (its sprite can be a labelled print); several, the sprite may choose. Empty: not shared.
    func fittingForms(_ name: String, clues: FormClues) -> [String] {
        formCandidates(name, clues: clues)?.fitting.map(\.pokemon.speciesId).sorted() ?? []
    }

    /// The form an opponent's name is when several share it: those knowing every move seen, then those that
    /// can reach the CP, then those whose types fit the icons, then the one the sprite votes chose, then the
    /// best ranked. The exact-name match alone took "Kyurem" at CP 5193, with Fusion Flare thrown, for the
    /// base form (live 2026-11-25).
    private func entry(opponent name: String, clues: FormClues) -> Entry? {
        guard let (named, fitting) = formCandidates(name, clues: clues) else { return entry(opponent: name) }
        for chosen in [clues.picked, clues.sprite].compactMap({ $0 }) {
            if let e = fitting.first(where: { $0.pokemon.speciesId == chosen }) { return e }
        }
        return fitting.min { a, b in
            (rankIndex[a.pokemon.speciesId] ?? .max, a.pokemon.speciesId == named.pokemon.speciesId ? 0 : 1)
                < (rankIndex[b.pokemon.speciesId] ?? .max, b.pokemon.speciesId == named.pokemon.speciesId ? 0 : 1)
        } ?? named
    }

    /// Our Pokémon by the name shown (a nickname is often the species' first letters).
    private func entry(mine name: String) -> Entry? {
        entry(opponent: name)
    }

    /// The species whose name starts with `key`, ranked ones first, then the shortest name.
    private func entry(prefix key: String) -> Entry? {
        guard key.count >= 4 else { return nil }
        return entries.keys.filter { $0.hasPrefix(key) }
            .min { (ranked.contains($0) ? 0 : 1, $0.count) < (ranked.contains($1) ? 0 : 1, $1.count) }
            .flatMap { entries[$0] }
    }

    /// The prior share of the rankings' recommended fast move (see `species`).
    static let recommendedPrior = 0.8

    /// The species an opponent's name (as read) is; with `clues`, the form among those sharing the name.
    func species(_ name: String, clues: FormClues = FormClues()) -> OpponentTracker.Species? {
        guard let e = entry(opponent: name, clues: clues) else { return nil }
        let fast = e.pokemon.fastMoves.compactMap { moves[$0] }
        let uses = fast.map { e.usage?[$0.moveId] ?? 0 }
        let total = uses.reduce(0, +)
        // Unranked, or a move the rankings never use: a small share, so evidence can still pick it.
        let floor = 0.02
        var priors = uses.map { total > 0 ? max($0 / total, floor) : 1 / Double(max(fast.count, 1)) }
        // The recommended move takes `recommendedPrior`; the rest share what's left by usage. Usage splits
        // close moves near even (Quagsire's Mud Shot 58% / Water Gun 42%) though most players run the
        // recommended one, and timing evidence is weak, so an even prior let noise pick the wrong move.
        if let recommended = e.recommended, let i = fast.firstIndex(where: { $0.moveId == recommended }), fast.count > 1 {
            let others = priors.indices.filter { $0 != i }.map { priors[$0] }.reduce(0, +)
            priors = priors.indices.map { $0 == i ? Self.recommendedPrior
                                         : (others > 0 ? priors[$0] / others : 0) * (1 - Self.recommendedPrior) }
        }
        let sum = priors.reduce(0, +)
        let charged = (e.pokemon.chargedMoves + (e.pokemon.extraChargedMoves ?? [])).compactMap { moves[$0] }
        return OpponentTracker.Species(
            name: e.pokemon.speciesName,
            fastMoves: zip(fast, priors).map { move, prior in
                OpponentTracker.FastMove(name: move.name, duration: Double(move.cooldown) / 1000,
                                         energyGain: move.energyGain, prior: prior / sum)
            },
            chargedCosts: Dictionary(charged.map { (EnergyTracker.key($0.name), $0.energy) }, uniquingKeysWith: { a, _ in a }))
    }

    /// The type effectiveness of `attacker`'s fast move `fastMove` (by name) on `defender` — names as the screen
    /// shows them, either side.
    func effectiveness(attacker: String, fastMove: String, defender: String) -> Double? {
        guard let a = entry(opponent: attacker), let d = entry(mine: defender),
              let move = a.pokemon.fastMoves.compactMap({ moves[$0] }).first(where: { $0.name == fastMove }) else { return nil }
        return TypeChart.effectiveness(moveType: move.type, targetTypes: d.pokemon.types)
    }

    /// The evolution family of the species a name (as read) is — "Togetic335" is Togepi's, as Togekiss is; nil
    /// when the name is no species ("Lappy", "ML 2").
    func family(_ name: String) -> String? {
        entry(opponent: name).map { families[$0.pokemon.speciesId] ?? $0.pokemon.speciesId }
    }

    /// The share of our Pokémon's HP one hit of `fastMove` by `opponent` takes. Same formula as
    /// `DamageCalculator.damage` (no buffs).
    func hitShare(opponent: String, fastMove: String, mine: String) -> Double? {
        guard let them = entry(opponent: opponent), let us = entry(mine: mine),
              let move = them.pokemon.fastMoves.compactMap({ moves[$0] }).first(where: { $0.name == fastMove }),
              us.hp > 0 else { return nil }
        let stab = them.pokemon.types.contains(move.type) ? DamageMultiplier.stab : 1
        let effectiveness = TypeChart.effectiveness(moveType: move.type, targetTypes: us.pokemon.types)
        let damage = (Double(move.power) * stab * (them.atk / us.def) * effectiveness * 0.5 * DamageMultiplier.bonus)
            .rounded(.down) + 1
        return damage / us.hp
    }

    /// The share of `defender`'s HP that `attacker`'s charged move (by the banner's name, OCR slips allowed)
    /// takes, unshielded and unbuffed — names as the screen shows them, either side.
    func chargedShare(attacker: String, move name: String, defender: String) -> Double? {
        guard let a = entry(opponent: attacker), let d = entry(mine: defender), d.hp > 0,
              let move = (a.pokemon.chargedMoves + (a.pokemon.extraChargedMoves ?? [])).compactMap({ moves[$0] })
                  .first(where: { EnergyTracker.sameMove($0.name, name) }) else { return nil }
        let stab = a.pokemon.types.contains(move.type) ? DamageMultiplier.stab : 1
        let effectiveness = TypeChart.effectiveness(moveType: move.type, targetTypes: d.pokemon.types)
        let damage = (Double(move.power) * stab * (a.atk / d.def) * effectiveness * 0.5 * DamageMultiplier.bonus)
            .rounded(.down) + 1
        return damage / d.hp
    }

    /// The species our Pokémon's shown name resolves to, for reports.
    func mySpecies(_ name: String) -> String? { entry(mine: name)?.pokemon.speciesName }
}

nonisolated extension BattleKnownOpponent {
    /// The name the screen shows for it: the species without a form in brackets ("Gourgeist (Small)" → Gourgeist).
    var screenKey: String { OpponentCatalog.key(String(speciesName.prefix { $0 != "(" })) }
}
