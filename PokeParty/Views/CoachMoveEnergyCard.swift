//
//  CoachMoveEnergyCard.swift
//  PokeParty
//
//  Live energy compared with the active Pokémon's charged-move costs.
//

import BattleObservation
import BattleCore
import SwiftUI

struct CoachMoveEnergyCard: View {
    let coach: BattleCoachModel
    let team: [TeamMember]
    let opponents: [TeamMember]
    let store: RankingsStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Moves & energy", systemImage: "bolt.fill")
                .font(.headline)
            if team.indices.contains(coach.inputs.myActive),
               !coach.inputs.fainted.contains(coach.inputs.myActive) {
                let member = team[coach.inputs.myActive]
                CoachPokemonMoveEnergy(
                    title: "You",
                    name: store.name(forSpeciesId: member.speciesId),
                    moves: member.chargedMoveIds.compactMap { store.movesById[$0] },
                    energy: coach.inputs.myEnergy[coach.inputs.myActive],
                    seenMoves: nil
                )
            }
            if opponents.indices.contains(coach.inputs.opponentActive),
               !coach.inputs.opponentFainted.contains(coach.inputs.opponentActive) {
                let member = opponents[coach.inputs.opponentActive]
                let seen = coach.seenOpponentMoves[member.speciesId] ?? []
                let updated = BattleCoachModel.applying(seen: coach.seenOpponentMoves, to: [member])[0]
                Divider()
                CoachPokemonMoveEnergy(
                    title: "Them",
                    name: store.name(forSpeciesId: member.speciesId),
                    moves: updated.chargedMoveIds.compactMap { store.movesById[$0] },
                    energy: coach.inputs.opponentEnergy[coach.inputs.opponentActive],
                    seenMoves: Set(seen)
                )
                Text("Unseen opponent moves are guesses. Energy is estimated and shared across moves.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("Waiting for an active opponent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct CoachPokemonMoveEnergy: View {
    let title: LocalizedStringKey
    let name: String
    let moves: [Move]
    let energy: Int?
    /// Nil for our own known moveset; otherwise the opponent's moves seen thrown.
    let seenMoves: Set<String>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(name)
                .font(.subheadline.weight(.semibold))
            if let energy {
                Text("Estimated energy: \(energy) / 100")
                    .font(.caption.monospacedDigit())
            } else {
                Text("Energy unknown")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(moves.filter { $0.energy > 0 }) { move in
                CoachMoveEnergyRow(
                    move: move,
                    energy: energy,
                    seen: seenMoves.map { $0.contains(move.id) }
                )
            }
        }
    }
}

private struct CoachMoveEnergyRow: View {
    let move: Move
    let energy: Int?
    let seen: Bool?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(move.name)
                .font(.subheadline.weight(.medium))
            if let seen {
                Text(seen ? LocalizedStringKey("Seen thrown") : LocalizedStringKey("Potential move"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if let energy {
                let available = max(0, min(100, energy))
                ProgressView(value: Double(min(available, move.energy)), total: Double(move.energy))
                    .progressViewStyle(.linear)
                    .tint(available >= move.energy ? .green : .orange)
                    .accessibilityLabel(Text("\(move.name) energy"))
                    .accessibilityValue(Text("\(available) of \(move.energy) energy"))
                Text("\(available) / \(move.energy) energy")
                    .font(.caption.monospacedDigit())
                if available >= move.energy {
                    Label("Enough energy", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(.caption.weight(.medium))
                } else {
                    Text("\(move.energy - available) more energy needed")
                        .foregroundStyle(.secondary)
                        .font(.caption)
                }
            } else {
                Text("Costs \(move.energy) energy")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
