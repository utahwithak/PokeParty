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

    var body: some View {
        ForEach(LeagueCriteriaSettings.leagues) { league in
            row(league)
        }
    }

    private func row(_ league: CheckLeague) -> some View {
        let isOn = settings.isOnBinding(league)
        return LabeledContent("\(league.title) League") {
            HStack(spacing: 6) {
                if isOn.wrappedValue {
                    Text("Top")
                        .foregroundStyle(.secondary)
                    TextField("Rank", value: settings.maxRankBinding(league), format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                    Stepper("Rank", value: settings.maxRankBinding(league), in: 1...4096, step: 10)
                        .labelsHidden()
                    Text("CP ≥")
                        .foregroundStyle(.secondary)
                        .padding(.leading, 6)
                    TextField("CP", value: settings.minCPBinding(league), format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 60)
                }
                Toggle("Count \(league.title) League", isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .padding(.leading, 6)
            }
        }
    }
}

#endif
