//
//  AutoTraderView.swift
//  PokeParty
//
//  Per-phone search text, Start/Stop, progress, and the run log for the Auto
//  Trader (see AutoTraderModel). Non-App Store builds only, like Beta Scan.
//

#if os(macOS) && BETA_SCAN

import AppKit
import SwiftUI

struct AutoTraderView: View {
    @Bindable var model: AutoTraderModel
    let store: RankingsStore

    var body: some View {
        // One plain scroll view, newest log entry first (as in Gift Sender).
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                controls
                Divider()
                logList
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Auto Trader")
        .onDisappear { model.stop() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                if model.isRunning {
                    model.stop()
                } else {
                    model.start(store: store)
                }
            } label: {
                Label(model.isRunning ? "Stop" : "Start Trading",
                      systemImage: model.isRunning ? "stop.circle.fill" : "arrow.left.arrow.right.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isRunning ? .red : .accentColor)
            .controlSize(.large)

            Text("Open the same friend's profile on both phones — one in iPhone Mirroring, the other in Device Hub's View Screen — then press Start Trading. Settings are in the main view.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 16) {
                statusIndicator
                Spacer()
                counter("Trades", model.tradesDone)
                counter("Transferred", model.transfersDone)
            }

            if case .failed(let message) = model.phase {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.red)
                if model.needsAccessibility {
                    Button("Open Accessibility Settings") { openAccessibilitySettings() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            } else if case .finished(let reason) = model.phase {
                Label(reason, systemImage: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.green)
            }
        }
    }

    private var statusIndicator: some View {
        HStack(spacing: 6) {
            if model.isRunning {
                ProgressView().controlSize(.small)
            }
            Text(model.status.isEmpty ? "Idle" : model.status)
                .font(.callout)
                .lineLimit(2)
        }
    }

    private func counter(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text("\(value)")
                .font(.title3.monospacedDigit())
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    /// The run log, newest entry first.
    private var logList: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(model.log.reversed()) { entry in
                HStack(alignment: .top, spacing: 8) {
                    Text(entry.date, format: .dateTime.hour().minute().second())
                        .foregroundStyle(.secondary)
                    Text(entry.message)
                        .textSelection(.enabled)
                }
                .font(.caption.monospaced())
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Deep-links straight to Privacy & Security → Accessibility.
    private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
}

/// The Auto Trader's settings, and below them the Pokémon check & transfer
/// appraised this run, newest first: IVs, CP, the best rank in each league
/// (counting evolutions), and what was done. Lives in the wide main column;
/// the narrow middle one only has Start/Stop and the log.
struct AutoTraderChecksView: View {
    @Bindable var model: AutoTraderModel

    var body: some View {
        Form {
            settings
                .disabled(model.isRunning)

            Section("Checked Pokémon") {
                if model.checks.isEmpty {
                    Text("With Check & transfer on, each Pokémon received shows up here with its IVs and ranks.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.checks) { check in
                        CheckRow(check: check)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Auto Trader")
    }

    /// League name, then "Top [rank] ⇅" and a switch to count the league at all.
    private func keepRankRow(_ league: CheckLeague) -> some View {
        let rank = model.keepRankBinding(league)
        let isOn = Binding(
            get: { rank.wrappedValue > 0 },
            set: { rank.wrappedValue = $0 ? 100 : 0 })
        return LabeledContent("\(league.title) League") {
            HStack(spacing: 6) {
                if isOn.wrappedValue {
                    Text("Top")
                        .foregroundStyle(.secondary)
                    TextField("Rank", value: clamped(rank), format: .number)
                        .labelsHidden()
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                    Stepper("Rank", value: clamped(rank), in: 1...4096, step: 10)
                        .labelsHidden()
                }
                Toggle("Count \(league.title) League", isOn: isOn)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .padding(.leading, 6)
            }
        }
    }

    /// Keeps a typed rank within the 4096 IV spreads there are.
    private func clamped(_ rank: Binding<Int>) -> Binding<Int> {
        Binding(get: { rank.wrappedValue }, set: { rank.wrappedValue = min(max($0, 1), 4096) })
    }

    @ViewBuilder
    private var settings: some View {
        Section {
            TextField("Search", text: $model.mirroringSearch, prompt: Text("e.g. #trade"))
            Toggle("Check & transfer", isOn: $model.mirroringChecks)
        } header: {
            Text("iPhone Mirroring")
        }
        Section {
            TextField("Search", text: $model.deviceHubSearch, prompt: Text("e.g. #trade"))
            Toggle("Check & transfer", isOn: $model.deviceHubChecks)
        } header: {
            Text("Device Hub")
        } footer: {
            Text("Each phone types its own search into its Pokémon list and trades the first match.")
        }
        Section {
            ForEach(AutoTraderModel.keepLeagues) { league in
                keepRankRow(league)
            }
        } header: {
            Text("Check & transfer")
        } footer: {
            Text("After each trade, appraises the Pokémon received and keeps it if it (or an evolution) ranks in the top of any league switched on; otherwise it's transferred. Anything it can't read for sure is kept.")
        }
        Section {
            Stepper(value: $model.maxTrades, in: 0...100) {
                Text(model.maxTrades == 0 ? "Trade until a search is empty" : "Stop after \(model.maxTrades) trades")
            }
        }
    }
}

private struct CheckRow: View {
    let check: AutoTraderModel.CheckRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(check.name)
                    .font(.headline)
                if let ivs = check.ivs {
                    Text("\(ivs.atk)/\(ivs.def)/\(ivs.hp)")
                        .font(.callout.monospacedDigit())
                }
                if let cp = check.cp {
                    Text("CP \(cp)")
                        .font(.callout.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                outcomeLabel
            }
            if !check.ranks.isEmpty {
                HStack(spacing: 14) {
                    ForEach(check.ranks) { rank in
                        VStack(alignment: .leading, spacing: 1) {
                            Text("\(rank.league.short) #\(rank.rank)")
                                .font(.callout.monospacedDigit().weight(rank.keeps ? .semibold : .regular))
                                .foregroundStyle(rank.keeps ? .green : .primary)
                            if rank.speciesName != check.name {
                                Text(rank.speciesName)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            HStack(spacing: 6) {
                Text(check.device)
                Text(check.date, format: .dateTime.hour().minute().second())
                if case .kept(let reason) = check.outcome, !reason.isEmpty {
                    Text("· \(reason)")
                        .lineLimit(2)
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var outcomeLabel: some View {
        switch check.outcome {
        case .kept:
            Label("Kept", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.green)
        case .transferring:
            Label("Transferring", systemImage: "arrow.up.bin")
                .foregroundStyle(.orange)
        case .transferred:
            Label("Transferred", systemImage: "arrow.up.bin.fill")
                .foregroundStyle(.secondary)
        case .transferFailed:
            Label("Transfer stopped", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.red)
        }
    }
}

#endif
