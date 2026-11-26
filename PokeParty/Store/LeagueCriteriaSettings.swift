//
//  LeagueCriteriaSettings.swift
//  PokeParty
//
//  The per-league "rank N or better, CP ≥ X" rule for a scanned Pokémon,
//  shared by Beta Scan's auto-advance (pauses on a Pokémon that meets it) and
//  the Auto Trader's check & transfer (keeps a Pokémon that meets it). One
//  stored setting, so both tools always agree on what counts as a keeper.
//

#if os(macOS) && BETA_SCAN

import BattleCore
import Foundation
import SwiftUI

@MainActor
@Observable
final class LeagueCriteriaSettings {
    static let shared = LeagueCriteriaSettings()

    /// A Pokémon meets a league's criteria when it (or a family member) ranks
    /// `maxRank` or better there and that rank's build reaches at least
    /// `minCP`. A `maxRank` of 0 switches the league off.
    struct Criteria: Codable, Equatable, Sendable {
        var maxRank: Int
        var minCP: Int

        var isOn: Bool { maxRank > 0 }

        func matches(_ result: IVCalculator.RankResult) -> Bool {
            isOn && result.rank <= maxRank && result.combo.cp >= minCP
        }
    }

    static let leagues: [CheckLeague] = [.great, .ultra, .master]

    /// The rank a league is switched back on at.
    static let defaultRank = 100

    private static let defaultCriteria: [CheckLeague: Criteria] = [
        .great: Criteria(maxRank: defaultRank, minCP: 1400),
        .ultra: Criteria(maxRank: defaultRank, minCP: 2300),
        .master: Criteria(maxRank: defaultRank, minCP: 3000),
    ]
    /// Beta Scan's key from before the setting was shared, so its values carry over.
    private static let defaultsKey = "betaScan.autoAdvanceCriteria"

    /// Persisted to UserDefaults (keyed by league cap) on every change.
    var criteria: [CheckLeague: Criteria] {
        didSet {
            let encodable = Dictionary(uniqueKeysWithValues: criteria.map { (String($0.key.rawValue), $0.value) })
            if let data = JSONFileStore.encode(encodable) {
                UserDefaults.standard.set(data, forKey: Self.defaultsKey)
            }
        }
    }

    private init() {
        var loaded = Self.defaultCriteria
        if let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
           let stored = JSONFileStore.decode([String: Criteria].self, from: data) {
            for (key, value) in stored {
                if let raw = Int(key), let league = CheckLeague(rawValue: raw) { loaded[league] = value }
            }
        }
        criteria = loaded
    }

    func criteria(for league: CheckLeague) -> Criteria {
        criteria[league] ?? Criteria(maxRank: 0, minCP: 0)
    }

    func maxRankBinding(_ league: CheckLeague) -> Binding<Int> {
        Binding(
            get: { self.criteria(for: league).maxRank },
            set: { self.criteria[league, default: self.criteria(for: league)].maxRank = min(max($0, 0), 4096) })
    }

    func minCPBinding(_ league: CheckLeague) -> Binding<Int> {
        Binding(
            get: { self.criteria(for: league).minCP },
            set: { self.criteria[league, default: self.criteria(for: league)].minCP = max($0, 0) })
    }

    /// Whether the league counts at all; switching it on restores the default rank.
    func isOnBinding(_ league: CheckLeague) -> Binding<Bool> {
        Binding(
            get: { self.criteria(for: league).isOn },
            set: { self.maxRankBinding(league).wrappedValue = $0 ? Self.defaultRank : 0 })
    }
}

#endif
