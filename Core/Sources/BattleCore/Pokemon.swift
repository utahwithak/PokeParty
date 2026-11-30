//
//  Pokemon.swift
//  PokeParty
//
//  A Pokémon entry from PvPoke's gamemaster data.
//

import Foundation

/// A Pokémon's static data: dex number, base stats, types and available moves.
public nonisolated struct Pokemon: Decodable, Identifiable, Hashable, Sendable {
    public let dex: Int
    public let speciesName: String
    public let speciesId: String
    public let baseStats: BaseStats
    public let types: [String]
    public let fastMoves: [String]
    public let chargedMoves: [String]
    /// A Mega's exclusive third charged move(s) (the "+" moves), kept apart
    /// from `chargedMoves` because they occupy their own third slot.
    public var extraChargedMoves: [String]? = nil
    /// Moves only obtainable with an Elite TM.
    public let eliteMoves: [String]?
    /// Moves no longer obtainable at all (event/legacy exclusives).
    public let legacyMoves: [String]?
    public let tags: [String]?
    public let released: Bool?
    public let family: Family?
    public let formChange: FormChange?
    public var id: String { speciesId }

    /// Types with the placeholder "none" (used for single-type Pokémon) removed.
    public var displayTypes: [String] {
        types.filter { $0 != "none" }
    }

    /// Shadow Pokémon (1.2× attack, 0.833× defense in battle).
    public var isShadow: Bool {
        tags?.contains("shadow") ?? false
    }

    /// A regular species that can also be caught as a Shadow.
    public var isShadowEligible: Bool {
        tags?.contains("shadoweligible") ?? false
    }

    /// Whether this species carries a given gamemaster tag (e.g. "mega",
    /// "include1500", "duplicate1500") — used by cup eligibility filters.
    public func hasTag(_ tag: String) -> Bool {
        tags?.contains(tag) ?? false
    }

    /// PvPoke's `getEvolutionStage()` (`GameMaster.js`/`Pokemon.js`), used by
    /// cup `evolution` filters (e.g. Little Cup's "unevolved with an
    /// evolution ahead of it"): 0 = no family at all, 1 = base of a
    /// multi-stage line, 2 = a middle stage (has both a parent and further
    /// evolutions), 3 = a final stage (has a parent, no further evolutions).
    public var evolutionStage: Int {
        guard let family else { return 0 }
        let hasEvolutions = !(family.evolutions?.isEmpty ?? true)
        let hasParent = family.parent != nil
        if hasEvolutions, !hasParent { return 1 }
        if hasEvolutions, hasParent { return 2 }
        if !hasEvolutions, hasParent { return 3 }
        return 0
    }

    /// A Mega Evolution — banned from standard GO Battle League formats
    /// (Great/Ultra/Master), only legal in dedicated Mega cups.
    public var isMegaEvolution: Bool {
        tags?.contains("mega") ?? false
    }

    /// A Mega with the higher mega level (PvPoke's "supermega" tag).
    public var isSuperMega: Bool {
        tags?.contains("supermega") ?? false
    }

    /// PvPoke's default `megaLevel`: 3 for a Mega, 4 for a super Mega. The
    /// player's actual level (1–4) is per Pokémon — see `TeamMember.megaLevel`.
    /// Scales the damage of mega ("+") moves by up to 1.3×.
    public var megaLevel: Int {
        isSuperMega ? 4 : 3
    }

    /// Whether this species has a third charged-move slot (Megas only).
    public var hasThirdChargedMove: Bool {
        isMegaEvolution && !(extraChargedMoves?.isEmpty ?? true)
    }

    /// The default charged moveset for a species: the first two charged
    /// moves, plus its mega move in the third slot when it has one.
    public var defaultChargedMoveIds: [String] {
        var ids = Array(chargedMoves.prefix(2))
        if hasThirdChargedMove, let extra = extraChargedMoves?.first { ids.append(extra) }
        return ids
    }

    /// Level cap for a Pokémon of this species at `cpCap` — PvPoke raises
    /// super Megas to level 52 in Master League; otherwise 50 (51 with Best Buddy).
    /// `megaLevel` is the player's own mega level for this Pokémon (nil = the
    /// species' default); only level 4 gets the higher cap.
    public func levelCap(megaLevel: Int? = nil, isBestBuddy: Bool, cpCap: Int) -> Double {
        if isMegaEvolution, (megaLevel ?? self.megaLevel) >= 4, cpCap >= 10000 { return 52 }
        return isBestBuddy ? 51 : 50
    }

    /// The Mega Evolution(s) of this species (e.g. Charizard → Mega Charizard
    /// X/Y), or empty if it has none. Mega entries share their base form's
    /// dex number but don't link back to it via `family` the way regular
    /// evolutions do, so dex number is the reliable match.
    public static func megaEvolutions(ofDex dex: Int, pokemonById: [String: Pokemon]) -> [Pokemon] {
        pokemonById.values.filter { $0.dex == dex && $0.isMegaEvolution }
    }

    /// Mimikyu's Disguise: a one-time block of the first charged move.
    public var hasDisguise: Bool {
        formChange?.effect == "protect"
    }

    /// Cramorant's Gulp Missile: using Surf or Dive catches prey, and an
    /// unshielded charged hit while holding it fires a counterattack.
    public var hasGulpMissile: Bool {
        speciesId == "cramorant"
    }

    /// Special availability of a move outside the normal TM pool.
    public enum MoveDesignation: Sendable {
        case elite
        case legacy

        public var label: String {
            switch self {
            case .elite: return "Elite TM"
            case .legacy: return "Legacy"
            }
        }

        /// Tooltip text explaining the marker.
        public var help: String {
            switch self {
            case .elite: return "Requires an Elite TM"
            case .legacy: return "Legacy move — no longer obtainable"
            }
        }
    }

    /// How `moveId` is specially obtained, or nil for a normally available move.
    public func moveDesignation(for moveId: String) -> MoveDesignation? {
        if eliteMoves?.contains(moveId) == true { return .elite }
        if legacyMoves?.contains(moveId) == true { return .legacy }
        return nil
    }

    /// Identity of a species *and form*, so a picked Machoke with the shadow
    /// flag on matches the ranking/candidate entry "machoke_shadow" (shadows
    /// are separate gamemaster entries) but not regular Machoke.
    public static func formKey(speciesId: String, shadow: Bool) -> String {
        let isShadowId = speciesId.hasSuffix("_shadow")
        let base = isShadowId ? String(speciesId.dropLast("_shadow".count)) : speciesId
        return "\(base)|\(shadow || isShadowId)"
    }

    /// Resolves a ranking-entry species id to its species + shadow flag.
    /// Shadow Pokémon are their own gamemaster entries (tagged "shadow");
    /// falls back to stripping a "_shadow" suffix if the entry is ever missing.
    public static func resolve(
        speciesId: String, pokemonById: [String: Pokemon]
    ) -> (species: Pokemon, shadow: Bool)? {
        var species = pokemonById[speciesId]
        if species == nil, speciesId.hasSuffix("_shadow") {
            species = pokemonById[String(speciesId.dropLast("_shadow".count))]
        }
        guard let species else { return nil }
        return (species, species.isShadow || speciesId.hasSuffix("_shadow"))
    }

    public struct BaseStats: Decodable, Hashable, Sendable {
        public let atk: Int
        public let def: Int
        public let hp: Int

        public init(atk: Int, def: Int, hp: Int) {
            self.atk = atk
            self.def = def
            self.hp = hp
        }
    }

    public struct Family: Decodable, Hashable, Sendable {
        public let id: String?
        public let parent: String?
        public let evolutions: [String]?

        public init(id: String?, parent: String?, evolutions: [String]?) {
            self.id = id
            self.parent = parent
            self.evolutions = evolutions
        }
    }

    /// A form transformation. `effect` ("protect" for Disguise) and the
    /// trigger fields (`battle_start` / `hp` for Minior) are what the engine reads.
    public struct FormChange: Decodable, Hashable, Sendable {
        public let effect: String?
        public let trigger: String?
        /// For `hp` triggers: the HP fraction below which the form changes.
        public let amount: Double?
        public let alternativeFormId: String?
        /// Time (ms) the form-change animation adds to the battle clock.
        public let animationTime: Int?

        public init(
            effect: String?,
            trigger: String?,
            amount: Double?,
            alternativeFormId: String?,
            animationTime: Int?
        ) {
            self.effect = effect
            self.trigger = trigger
            self.amount = amount
            self.alternativeFormId = alternativeFormId
            self.animationTime = animationTime
        }
    }

    /// An HP-triggered form shift (Minior's Shields Down), resolved against
    /// the other form's entry when the gamemaster loads — a single entry
    /// only knows the other form's id.
    public struct HPFormShift: Decodable, Hashable, Sendable {
        /// Shifts when HP / max HP falls below this fraction.
        public let threshold: Double
        public let animationTime: Int
        /// Base stats the Pokémon starts the battle with (Meteor for Minior).
        public let initialBase: BaseStats
        /// Base stats after the shift (Core for Minior).
        public let shiftedBase: BaseStats

        public init(threshold: Double, animationTime: Int, initialBase: BaseStats, shiftedBase: BaseStats) {
            self.threshold = threshold
            self.animationTime = animationTime
            self.initialBase = initialBase
            self.shiftedBase = shiftedBase
        }
    }

    /// Set by `resolvingFormShift(pokemonById:)`; nil for species without one.
    public var hpFormShift: HPFormShift? = nil

    /// Resolves `hpFormShift` from `formChange`. A `battle_start` form (Minior
    /// Core) begins as its alternate form, whose own `hp` change shifts back;
    /// an `hp` form (Minior Meteor) begins as itself.
    public func resolvingFormShift(pokemonById: [String: Pokemon]) -> Pokemon {
        guard let change = formChange, let altId = change.alternativeFormId,
              let alt = pokemonById[altId] else { return self }
        var copy = self
        switch change.trigger {
        case "battle_start":
            guard let back = alt.formChange, back.trigger == "hp", let amount = back.amount,
                  back.alternativeFormId == speciesId, alt.baseStats.hp == baseStats.hp else { return self }
            copy.hpFormShift = HPFormShift(
                threshold: amount, animationTime: back.animationTime ?? 0,
                initialBase: alt.baseStats, shiftedBase: baseStats)
        case "hp":
            guard let amount = change.amount, alt.baseStats.hp == baseStats.hp else { return self }
            copy.hpFormShift = HPFormShift(
                threshold: amount, animationTime: change.animationTime ?? 0,
                initialBase: baseStats, shiftedBase: alt.baseStats)
        default:
            return self
        }
        return copy
    }

    public init(
        dex: Int,
        speciesName: String,
        speciesId: String,
        baseStats: BaseStats,
        types: [String],
        fastMoves: [String],
        chargedMoves: [String],
        extraChargedMoves: [String]? = nil,
        eliteMoves: [String]?,
        legacyMoves: [String]?,
        tags: [String]?,
        released: Bool?,
        family: Family?,
        formChange: FormChange?,
        hpFormShift: HPFormShift? = nil
    ) {
        self.dex = dex
        self.speciesName = speciesName
        self.speciesId = speciesId
        self.baseStats = baseStats
        self.types = types
        self.fastMoves = fastMoves
        self.chargedMoves = chargedMoves
        self.extraChargedMoves = extraChargedMoves
        self.eliteMoves = eliteMoves
        self.legacyMoves = legacyMoves
        self.tags = tags
        self.released = released
        self.family = family
        self.formChange = formChange
        self.hpFormShift = hpFormShift
    }
}
