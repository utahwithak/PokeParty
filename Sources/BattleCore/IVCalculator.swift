//
//  IVCalculator.swift
//  PokeParty
//
//  Pure stat / IV ranking math, ported from PvPoke's Pokemon.js.
//  Given a base stat line and a CP cap, ranks all IV combinations by stat
//  product — the same computation behind PvPoke's "Rank Checker".
//

import Foundation

/// A set of individual values (0–15 each).
public nonisolated struct IVs: Hashable, Codable, Sendable {
    public var atk: Int
    public var def: Int
    public var hp: Int

    public init(atk: Int, def: Int, hp: Int) {
        self.atk = atk
        self.def = def
        self.hp = hp
    }
}

/// A league/format for IV ranking, identified by its CP cap.
public nonisolated enum CheckLeague: Int, CaseIterable, Identifiable, Sendable {
    case little = 500
    case great = 1500
    case ultra = 2500
    case master = 10000

    public var id: Int { rawValue }
    public var cap: Int { rawValue }

    /// Short label used in the results grid header.
    public var short: String {
        switch self {
        case .little: "LL"
        case .great: "GL"
        case .ultra: "UL"
        case .master: "ML"
        }
    }

    public var title: String {
        switch self {
        case .little: "Little"
        case .great: "Great"
        case .ultra: "Ultra"
        case .master: "Master"
        }
    }
}

public nonisolated enum IVCalculator: Sendable {

    /// Combat Power Multipliers indexed by `(level - 1) * 2`, i.e. half-level
    /// steps from level 1 to 54.5. Verbatim from PvPoke's Pokemon.js.
    public static let cpms: [Double] = [
        0.0939999967813491, 0.135137430784308, 0.166397869586944, 0.192650914456886,
        0.215732470154762, 0.236572655026622, 0.255720049142837, 0.273530381100769,
        0.290249884128570, 0.306057381335773, 0.321087598800659, 0.335445032295077,
        0.349212676286697, 0.362457748778790, 0.375235587358474, 0.387592411085168,
        0.399567276239395, 0.411193549517250, 0.422500014305114, 0.432926413410414,
        0.443107545375824, 0.453059953871985, 0.462798386812210, 0.472336077786704,
        0.481684952974319, 0.490855810259008, 0.499858438968658, 0.508701756943992,
        0.517393946647644, 0.525942508771329, 0.534354329109191, 0.542635762230353,
        0.550792694091796, 0.558830599438087, 0.566754519939422, 0.574569148039264,
        0.582278907299041, 0.589887911977272, 0.597400009632110, 0.604823657502073,
        0.612157285213470, 0.619404110566050, 0.626567125320434, 0.633649181622743,
        0.640652954578399, 0.647580963301656, 0.654435634613037, 0.661219263506722,
        0.667934000492096, 0.674581899290818, 0.681164920330047, 0.687684905887771,
        0.694143652915954, 0.700542893277978, 0.706884205341339, 0.713169102333341,
        0.719399094581604, 0.725575616972598, 0.731700003147125, 0.734741011137376,
        0.737769484519958, 0.740785574597326, 0.743789434432983, 0.746781208702482,
        0.749761044979095, 0.752729105305821, 0.755685508251190, 0.758630366519684,
        0.761563837528228, 0.764486065255226, 0.767397165298461, 0.770297273971590,
        0.773186504840850, 0.776064945942412, 0.778932750225067, 0.781790064808426,
        0.784636974334716, 0.787473583646825, 0.790300011634826, 0.792803950958807,
        0.795300006866455, 0.797803921486970, 0.800300002098083, 0.802803892322847,
        0.805299997329711, 0.807803863460723, 0.810299992561340, 0.812803834895026,
        0.815299987792968, 0.817803806620319, 0.820299983024597, 0.822803778631297,
        0.825299978256225, 0.827803750922782, 0.830299973487854, 0.832803753381377,
        0.835300028324127, 0.837803755931569, 0.840300023555755, 0.842803729034748,
        0.845300018787384, 0.847803702398935, 0.850300014019012, 0.852803676019539,
        0.855300009250640, 0.857803649892077, 0.860300004482269, 0.862803624012168,
        0.865299999713897,
    ]

    /// The default maximum level (no Best Buddy boost).
    public static let defaultLevelCap: Double = 50

    /// A single IV combination realized at its optimal level under a CP cap.
    public struct Combo: Hashable, Sendable {
        public let ivs: IVs
        public let level: Double
        public let cp: Int
        public let statProduct: Double

        public init(ivs: IVs, level: Double, cp: Int, statProduct: Double) {
            self.ivs = ivs
            self.level = level
            self.cp = cp
            self.statProduct = statProduct
        }
    }

    /// The ranking of one IV combination within a league.
    public struct RankResult: Sendable {
        public let rank: Int            // 1-based
        public let total: Int           // number of valid combinations
        public let percent: Double      // stat product as % of the #1 combination
        public let combo: Combo         // the queried combination
        public let best: Combo          // the #1 (highest stat product) combination

        public init(rank: Int, total: Int, percent: Double, combo: Combo, best: Combo) {
            self.rank = rank
            self.total = total
            self.percent = percent
            self.combo = combo
            self.best = best
        }
    }

    // MARK: - CP / stat product

    public static func cpm(forLevel level: Double) -> Double? {
        let index = Int((level - 1) * 2)
        guard index >= 0, index < cpms.count else { return nil }
        return cpms[index]
    }

    /// PvPoke's CP formula. Minimum CP is 10.
    public static func cp(baseAtk: Int, baseDef: Int, baseHp: Int, ivs: IVs, cpm: Double) -> Int {
        let a = Double(baseAtk + ivs.atk)
        let d = Double(baseDef + ivs.def)
        let h = Double(baseHp + ivs.hp)
        let value = (a * d.squareRoot() * h.squareRoot() * cpm * cpm) / 10
        return max(Int(value.rounded(.down)), 10)
    }

    // MARK: - Optimal stats (fast path)

    /// The IV-optimal effective stats for a base line under a CP cap.
    public struct OptimalStats: Sendable {
        public let atk: Double
        public let def: Double
        public let hp: Int
        public let level: Double
        public let cp: Int

        public init(atk: Double, def: Double, hp: Int, level: Double, cp: Int) {
            self.atk = atk
            self.def = def
            self.hp = hp
            self.level = level
            self.cp = cp
        }
    }

    /// Finds the single highest-stat-product IV combination under `cpCap` without
    /// allocating or sorting (binary-searches the level for each of the 4096 IV
    /// spreads). Equivalent to `rankedCombos(...).first` but ~10× faster.
    public static func optimalStats(
        baseAtk: Int, baseDef: Int, baseHp: Int,
        cpCap: Int, levelCap: Double = defaultLevelCap
    ) -> OptimalStats? {
        let maxJ = Int((levelCap - 1) * 2)            // cpms index for `levelCap`
        guard maxJ >= 0, maxJ < cpms.count else { return nil }

        var bestProduct = -1.0
        var best: OptimalStats?

        for hpIV in 0...15 {
            for defIV in 0...15 {
                for atkIV in 0...15 {
                    let ivs = IVs(atk: atkIV, def: defIV, hp: hpIV)

                    // Largest level index whose CP stays within the cap (CP is
                    // monotonic in level), via binary search.
                    var lo = 0, hi = maxJ, bestJ = -1
                    while lo <= hi {
                        let mid = (lo + hi) / 2
                        if cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: cpms[mid]) <= cpCap {
                            bestJ = mid; lo = mid + 1
                        } else {
                            hi = mid - 1
                        }
                    }
                    guard bestJ >= 0 else { continue }

                    let m = cpms[bestJ]
                    let atk = m * Double(baseAtk + atkIV)
                    let def = m * Double(baseDef + defIV)
                    let hp = (m * Double(baseHp + hpIV)).rounded(.down)
                    let product = hp * atk * def
                    if product > bestProduct {
                        bestProduct = product
                        best = OptimalStats(
                            atk: atk, def: def, hp: max(Int(hp), 10),
                            level: 1 + Double(bestJ) * 0.5,
                            cp: cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: m)
                        )
                    }
                }
            }
        }
        return best
    }

    /// The highest CP achievable for a specific IV combination under `cpCap`.
    /// Returns nil if the Pokémon exceeds the cap at every level.
    public static func maxCP(
        baseAtk: Int, baseDef: Int, baseHp: Int,
        ivs: IVs, cpCap: Int, levelCap: Double = defaultLevelCap
    ) -> Int? {
        let maxJ = Int((levelCap - 1) * 2)
        guard maxJ >= 0, maxJ < cpms.count else { return nil }
        var lo = 0, hi = maxJ, bestJ = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: cpms[mid]) <= cpCap {
                bestJ = mid; lo = mid + 1
            } else { hi = mid - 1 }
        }
        guard bestJ >= 0 else { return nil }
        return cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: cpms[bestJ])
    }

    /// The level (in 0.5 steps) whose CP for `ivs` is closest to `targetCP`.
    /// CP increases monotonically with level for fixed IVs, so this is a
    /// straightforward closest-match scan. Used to let a user-entered CP
    /// imply a level for a chosen IV spread — a quick sanity check that the
    /// spread is plausible (e.g. does the implied level roughly match what
    /// was read off the Pokémon's actual level on screen).
    public static func level(
        baseAtk: Int, baseDef: Int, baseHp: Int,
        ivs: IVs, targetCP: Int, levelCap: Double = defaultLevelCap
    ) -> Double? {
        let maxJ = Int((levelCap - 1) * 2)
        guard maxJ >= 0, maxJ < cpms.count else { return nil }
        var bestJ = 0
        var bestDiff = Int.max
        for j in 0...maxJ {
            let diff = abs(cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: cpms[j]) - targetCP)
            if diff < bestDiff {
                bestDiff = diff
                bestJ = j
            }
        }
        return 1 + Double(bestJ) * 0.5
    }

    /// The effective battle stats for a specific IV combination at the highest
    /// legal level under `cpCap`. Returns nil if the Pokémon exceeds the cap at
    /// every level (e.g. a high-IV Mewtwo in Great League).
    public static func stats(
        baseAtk: Int, baseDef: Int, baseHp: Int,
        ivs: IVs, cpCap: Int, levelCap: Double = defaultLevelCap
    ) -> (atk: Double, def: Double, hp: Int, level: Double)? {
        let maxJ = Int((levelCap - 1) * 2)
        guard maxJ >= 0, maxJ < cpms.count else { return nil }

        var lo = 0, hi = maxJ, bestJ = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: cpms[mid]) <= cpCap {
                bestJ = mid; lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard bestJ >= 0 else { return nil }

        let m = cpms[bestJ]
        return (
            atk: m * Double(baseAtk + ivs.atk),
            def: m * Double(baseDef + ivs.def),
            hp: max(Int((m * Double(baseHp + ivs.hp)).rounded(.down)), 10),
            level: 1 + Double(bestJ) * 0.5
        )
    }

    /// Re-derives the stats the same level and IVs would have on a different
    /// base stat line, given the effective stats already computed for
    /// `from`. Used for in-battle form changes (Minior), which keep the
    /// Pokémon's level and IVs but swap base stats. Returns nil when no
    /// level/IV combination reproduces `stats` exactly or when the base HP
    /// differs (HP is carried over as-is, so it must not change).
    public static func stats(
        _ stats: (atk: Double, def: Double, hp: Int),
        from: (atk: Int, def: Int, hp: Int),
        to: (atk: Int, def: Int, hp: Int)
    ) -> (atk: Double, def: Double, hp: Int)? {
        guard from.hp == to.hp else { return nil }
        for m in cpms {
            let ivAtk = stats.atk / m - Double(from.atk)
            let ivDef = stats.def / m - Double(from.def)
            guard abs(ivAtk - ivAtk.rounded()) < 1e-6, abs(ivDef - ivDef.rounded()) < 1e-6,
                  (0...15).contains(Int(ivAtk.rounded())), (0...15).contains(Int(ivDef.rounded()))
            else { continue }
            let hpMatches = (0...15).contains {
                max(Int((m * Double(from.hp + $0)).rounded(.down)), 10) == stats.hp
            }
            guard hpMatches else { continue }
            return (m * Double(to.atk + Int(ivAtk.rounded())),
                    m * Double(to.def + Int(ivDef.rounded())),
                    stats.hp)
        }
        return nil
    }

    // MARK: - Ranking

    /// Every valid IV combination for a base stat line under `cpCap`, each
    /// raised to the highest level that stays within the cap, sorted by stat
    /// product (best first).
    public static func rankedCombos(
        baseAtk: Int,
        baseDef: Int,
        baseHp: Int,
        cpCap: Int,
        floor: Int = 0,
        levelCap: Double = defaultLevelCap
    ) -> [Combo] {
        var combos: [Combo] = []
        combos.reserveCapacity(16 * 16 * 16)

        var hpIV = 15
        while hpIV >= floor {
            var defIV = 15
            while defIV >= floor {
                var atkIV = 15
                while atkIV >= floor {
                    let ivs = IVs(atk: atkIV, def: defIV, hp: hpIV)

                    // Climb levels until adding more would exceed the cap.
                    var level: Double = cpCap > 500 ? 1.0 : 0.5
                    var calcCP = 0
                    while level < levelCap, calcCP < cpCap {
                        level += 0.5
                        if let m = cpm(forLevel: level) {
                            calcCP = cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: m)
                        }
                    }
                    if calcCP > cpCap {
                        level -= 0.5
                    }

                    if let m = cpm(forLevel: level) {
                        let finalCP = cp(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, ivs: ivs, cpm: m)
                        if finalCP <= cpCap {
                            let atk = m * Double(baseAtk + atkIV)
                            let def = m * Double(baseDef + defIV)
                            let hp = (m * Double(baseHp + hpIV)).rounded(.down)
                            combos.append(Combo(
                                ivs: ivs,
                                level: level,
                                cp: finalCP,
                                statProduct: hp * atk * def
                            ))
                        }
                    }

                    atkIV -= 1
                }
                defIV -= 1
            }
            hpIV -= 1
        }

        combos.sort { $0.statProduct > $1.statProduct }
        return combos
    }

    /// Rank a specific IV combination within a league. Returns `nil` if the
    /// combination can't legally exist under the cap (e.g. too strong for Little League).
    public static func rank(
        baseAtk: Int,
        baseDef: Int,
        baseHp: Int,
        cpCap: Int,
        ivs: IVs,
        levelCap: Double = defaultLevelCap
    ) -> RankResult? {
        let combos = rankedCombos(baseAtk: baseAtk, baseDef: baseDef, baseHp: baseHp, cpCap: cpCap, levelCap: levelCap)
        guard let best = combos.first,
              let index = combos.firstIndex(where: { $0.ivs == ivs }) else {
            return nil
        }
        let combo = combos[index]
        return RankResult(
            rank: index + 1,
            total: combos.count,
            percent: combo.statProduct / best.statProduct * 100,
            combo: combo,
            best: best
        )
    }
}
