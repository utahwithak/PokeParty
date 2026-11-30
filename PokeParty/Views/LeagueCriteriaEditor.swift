//
//  LeagueCriteriaEditor.swift
//  PokeParty
//
//  The rank + CP criteria control shared by Beta Scan's auto-advance and the
//  Auto Trader's check & transfer: one row per league with "Top [rank]",
//  "CP ≥ [cp]" and a switch to count the league at all.
//

#if os(macOS) && BETA_SCAN

import BattleCore
import SwiftUI

struct LeagueCriteriaEditor: View {
    var settings = LeagueCriteriaSettings.shared

    /// Each league's name and switch share a row, with its rank/CP fields
    /// below in grid columns so they line up across leagues. One fixed layout
    /// (no ViewThatFits/fixedSize) keeps the split-view column freely resizable.
    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 6, verticalSpacing: 4) {
            ForEach(LeagueCriteriaSettings.leagues) { league in
                let isOn = settings.isOnBinding(league)
                // Outside a GridRow, this spans the full width of the grid.
                HStack {
                    leagueLabel(league)
                    Spacer(minLength: 8)
                    leagueToggle(league, isOn: isOn)
                }
                if isOn.wrappedValue {
                    GridRow { fields(league) }
                        .padding(.bottom, 4)
                }
            }
        }
    }

    private func leagueLabel(_ league: CheckLeague) -> some View {
        Text("\(league.title) League")
            .lineLimit(1)
    }

    private func leagueToggle(_ league: CheckLeague, isOn: Binding<Bool>) -> some View {
        Toggle("Count \(league.title) League", isOn: isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }

    @ViewBuilder
    private func fields(_ league: CheckLeague) -> some View {
        Text("Top")
            .foregroundStyle(.secondary)
            .lineLimit(1)
        HStack(spacing: 2) {
            TextField("Rank", value: settings.maxRankBinding(league), format: .number)
                .labelsHidden()
                .multilineTextAlignment(.trailing)
                .frame(width: 56)
            Stepper("Rank", value: settings.maxRankBinding(league), in: 1...4096, step: 10)
                .labelsHidden()
        }
        Text("CP ≥")
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.leading, 6)
        TextField("CP", value: settings.minCPBinding(league), format: .number)
            .labelsHidden()
            .multilineTextAlignment(.trailing)
            .frame(width: 60)
    }
}

#endif
