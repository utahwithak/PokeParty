import Foundation

/// Observable own-team context appended by experimental throw learners.
/// Uses only known teammates and the same opponent belief seen by the active player.
public nonisolated enum BlindTeamContext {
    public static let featureNames: [String] = ["own_bench_known"] + (0..<2).flatMap { slot in
        ["present", "hp", "energy", "fast_ko", "charged_ko", "opp_fast_ko", "charge_ready"].map {
            "own_bench_\(slot)_\($0)"
        }
    }

    public static func capture(_ view: BlindView) -> [Double] {
        guard let bench = view.ownBench else { return Array(repeating: 0, count: featureNames.count) }
        var result: [Double] = [1]
        func ko(_ damage: Int, _ hp: Int) -> Double {
            min(Double(damage) / Double(max(hp, 1)), 2) / 2
        }
        for slot in 0..<2 {
            guard slot < bench.count, bench[slot].hp > 0 else {
                result += Array(repeating: 0, count: 7)
                continue
            }
            let member = bench[slot], opponent = view.opponent
            let chargedDamage = member.chargedMoves.map { DamageCalculator.damage(member, opponent, $0) }.max() ?? 0
            result += [1, Double(member.hp) / Double(max(member.stats.hp, 1)), Double(member.energy) / 100,
                       ko(DamageCalculator.damage(member, opponent, member.fastMove), opponent.hp),
                       ko(chargedDamage, opponent.hp),
                       ko(DamageCalculator.damage(opponent, member, opponent.fastMove), member.hp),
                       member.chargedMoves.contains { $0.energy <= member.energy } ? 1 : 0]
        }
        return result
    }
}
