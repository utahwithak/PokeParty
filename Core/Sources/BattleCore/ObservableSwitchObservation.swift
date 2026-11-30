import Foundation

/// Experimental inputs from own team state and visible opponent types/HP bar.
/// Excludes opponent moves, energy, IVs and heuristic suggestions.
public nonisolated enum ObservableSwitchObservation {
    public static let featureNames: [String] = (0..<3).flatMap { slot in
        ["alive", "hp", "energy", "fast_effectiveness", "charged_effectiveness",
         "charge_cost", "charge_ready", "fast_gain", "fast_turns", "attack", "defense", "max_hp",
         "fast_power", "charged_power"].map { "own_\(slot)_\($0)" }
    } + ["own_shields", "opponent_shields", "opponent_hp_bar", "opponent_locked", "mandatory", "clock"]

    public static func capture(_ context: SwitchContext) -> [Double] {
        let backups = SwitchObservation.backups(context)
        let slots: [Int?] = [context.fainted.contains(context.active) ? nil : context.active,
                             backups.first, backups.count > 1 ? backups[1] : nil]
        var result: [Double] = []
        for slot in slots {
            guard let slot else {
                result += Array(repeating: 0, count: 14)
                continue
            }
            let member = context.team[slot]
            let hp = member.startHp > 0 ? member.startHp : member.stats.hp
            let cost = member.chargedMoves.map(\.energy).min() ?? 101
            let chargedEffectiveness = member.chargedMoves.map {
                TypeChart.effectiveness(moveType: $0.type, targetTypes: context.opponent.types)
            }.max() ?? 0
            result += [1, min(Double(hp) / Double(max(member.stats.hp, 1)), 1),
                       Double(member.startEnergy) / 100,
                       TypeChart.effectiveness(moveType: member.fastMove.type, targetTypes: context.opponent.types) / 2.56,
                       chargedEffectiveness / 2.56, Double(cost) / 100,
                       member.startEnergy >= cost ? 1 : 0,
                       Double(member.fastMove.energyGain) / 20, Double(member.fastMove.cooldown) / 2500,
                       member.stats.atk / 250, member.stats.def / 250, Double(member.stats.hp) / 300,
                       Double(member.fastMove.power) / 50, Double(member.chargedMoves.map(\.power).max() ?? 0) / 200]
        }
        let opponent = context.opponent
        let hp = opponent.startHp > 0 ? opponent.startHp : opponent.stats.hp
        // Quantize the visible bar; exact max HP is never an output feature.
        let hpBar = (10 * Double(hp) / Double(max(opponent.stats.hp, 1))).rounded() / 10
        result += [Double(context.teamShields) / 2, Double(context.opponentShields) / 2,
                   min(max(hpBar, 0), 1), context.opponentLocked ? 1 : 0,
                   context.mandatory ? 1 : 0, min(Double(context.time) / 240_000, 1)]
        return result
    }
}
