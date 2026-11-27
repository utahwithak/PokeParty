//
//  TeamMemberCard.swift
//  PokeParty
//
//  Team Builder slot card and its Mega level picker.
//

import BattleCore
import SwiftUI

/// Also used by Battle HUD to show the team being coached.
struct TeamMemberCard: View {
    let index: Int
    let store: RankingsStore
    @Bindable var model: TeamBuilderModel
    /// When set, the card shows a swap button that opens the Pokémon picker.
    var onReplace: (() -> Void)? = nil
    /// Reorder arrows and the remove button. Battle HUD hides them and shows
    /// a fainted pill instead.
    var showsEditControls = true
    /// Battle HUD: whether this Pokémon has fainted, and the toggle for it.
    var isFainted = false
    var onToggleFainted: (() -> Void)? = nil

    private var member: TeamMember? {
        model.members.indices.contains(index) ? model.members[index] : nil
    }
    private var species: Pokemon? {
        member.flatMap { store.pokemonById[$0.speciesId] }
    }
    private var recommended: [String] {
        member.flatMap { store.entry(id: $0.speciesId)?.moveset } ?? []
    }

    var body: some View {
        if let member, let species {
            VStack(alignment: .leading, spacing: 8) {
                header(member: member, species: species)
                // Dimmed when fainted, but only to ~60%: it still has to read at a glance.
                Group {
                    TypeBadgeRow(types: species.displayTypes)
                    Divider()
                    movesetEditor(member: member, species: species)
                    if species.isShadow || species.isShadowEligible || member.shadow {
                        shadowToggle(member: member)
                    }
                }
                .opacity(isFainted ? 0.6 : 1)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isFainted ? Color.red.opacity(0.1) : Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(isFainted ? Color.red.opacity(0.5) : .clear, lineWidth: 1.5))
        }
    }

    private func header(member: TeamMember, species: Pokemon) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                // Reorder arrows sit beside the slot number.
                HStack(spacing: 2) {
                    Text(slotLabel)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                    if showsEditControls { reorderControls }
                }
                HStack(spacing: 4) {
                    Text(species.speciesName)
                        .font(.headline)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    if member.shadow { ShadowBadge() }
                }
            }
            .opacity(isFainted ? 0.6 : 1)
            Spacer()
            if let onReplace {
                Button(action: onReplace) {
                    Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                        .foregroundStyle(.secondary)
                        .touchTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Replace Pokémon")
                .help("Replace with another Pokémon")
            }
            if showsEditControls {
                Button {
                    model.remove(at: index)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .touchTarget()
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove from team")
                .help("Remove from team")
            } else if let onToggleFainted {
                FaintedPill(isFainted: isFainted, action: onToggleFainted)
            }
        }
    }

    private var slotLabel: String {
        switch index {
        case 0: return "LEAD"
        default: return "#\(index + 1)"
        }
    }

    @ViewBuilder
    private var reorderControls: some View {
        if model.members.count > 1 {
            HStack(spacing: 0) {
                Button { model.move(from: index, to: index - 1) } label: {
                    Image(systemName: "chevron.left")
                        .fontWeight(.semibold)
                        // Explicit hit area on every platform: touchTarget is a
                        // no-op on macOS, leaving only the tiny glyph clickable.
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Move earlier")
                .disabled(index == 0)
                Button { model.move(from: index, to: index + 1) } label: {
                    Image(systemName: "chevron.right")
                        .fontWeight(.semibold)
                        // Explicit hit area on every platform: touchTarget is a
                        // no-op on macOS, leaving only the tiny glyph clickable.
                        .frame(width: 28, height: 24)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Move later")
                .disabled(index >= model.members.count - 1)
            }
            .buttonStyle(.borderless)
            .font(.caption)
            .help("Reorder")
        }
    }

    private func movesetEditor(member: TeamMember, species: Pokemon) -> some View {
        let fastGain = store.move(id: member.fastMoveId)?.energyGain
        return VStack(alignment: .leading, spacing: 6) {
            TeamMovePicker(
                label: "Fast",
                currentId: member.fastMoveId,
                optionIds: species.fastMoves,
                recommendedId: recommended.first,
                includesNone: false,
                species: species,
                store: store,
                onSelect: { if let id = $0 { model.setFastMove(id, at: index) } },
                showsDetail: true)
            TeamMovePicker(
                label: "Charged 1",
                currentId: member.chargedMoveIds.first ?? "",
                optionIds: species.chargedMoves,
                recommendedId: recommended.count > 1 ? recommended[1] : nil,
                includesNone: false,
                species: species,
                store: store,
                onSelect: { if let id = $0 { model.setChargedMove(id, slot: 0, at: index) } },
                showsDetail: true, fastEnergyGain: fastGain)
            TeamMovePicker(
                label: "Charged 2",
                currentId: member.chargedMoveIds.count > 1 ? member.chargedMoveIds[1] : "",
                optionIds: species.chargedMoves,
                recommendedId: recommended.count > 2 ? recommended[2] : nil,
                includesNone: true,
                species: species,
                store: store,
                onSelect: { model.setChargedMove($0, slot: 1, at: index) },
                showsDetail: true, fastEnergyGain: fastGain)
            if species.hasThirdChargedMove {
                TeamMovePicker(
                    label: "Charged 3",
                    currentId: member.chargedMoveIds.count > 2 ? member.chargedMoveIds[2] : "",
                    optionIds: species.extraChargedMoves ?? [],
                    recommendedId: recommended.count > 3 ? recommended[3] : nil,
                    includesNone: true,
                    species: species,
                    store: store,
                    onSelect: { model.setChargedMove($0, slot: 2, at: index) },
                    showsDetail: true, fastEnergyGain: fastGain)
                MegaLevelPicker(level: member.megaLevel ?? species.megaLevel,
                                onSelect: { model.setMegaLevel($0, at: index) })
            }
        }
    }

    private func shadowToggle(member: TeamMember) -> some View {
        Toggle("Shadow", isOn: Binding(
            get: { member.shadow },
            set: { model.setShadow($0, at: index, store: store) }))
        .toggleStyle(.switch)
        .controlSize(.mini)
        .font(.caption)
    }
}

// MARK: - Mega level picker

/// Mega level (1–4) for a Mega with a third charged move. The mega move's
/// damage scales with it, and level 4 raises the level cap in Master League.
struct MegaLevelPicker: View {
    /// The level in effect (the member's own, else the species default).
    let level: Int
    let onSelect: (Int) -> Void

    var body: some View {
        HStack(spacing: 6) {
            Text("Mega Lv")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(width: 58, alignment: .leading)
            Picker("Mega level", selection: Binding(get: { level }, set: { onSelect($0) })) {
                ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
        }
    }
}

// MARK: - Move picker
