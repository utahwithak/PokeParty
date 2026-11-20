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
                    model.start()
                }
            } label: {
                Label(model.isRunning ? "Stop" : "Start Trading",
                      systemImage: model.isRunning ? "stop.circle.fill" : "arrow.left.arrow.right.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isRunning ? .red : .accentColor)
            .controlSize(.large)

            Text("Open the same friend's profile on both phones — one in iPhone Mirroring, the other in Device Hub's View Screen — then press Start Trading. "
                 + "Each trade opens Trade on both, searches each phone's list with its own text, and trades the first match. "
                 + "It stops when either search comes up empty or a phone leaves the profile.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Form {
                TextField("iPhone Mirroring search", text: $model.mirroringSearch, prompt: Text("e.g. #trade"))
                TextField("Device Hub search", text: $model.deviceHubSearch, prompt: Text("e.g. #trade"))
                Stepper(value: $model.maxTrades, in: 0...100) {
                    Text(model.maxTrades == 0 ? "Trades: until a search is empty" : "Trades: \(model.maxTrades)")
                }
            }
            .disabled(model.isRunning)

            HStack(spacing: 16) {
                statusIndicator
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text("\(model.tradesDone)")
                        .font(.title3.monospacedDigit())
                    Text("Trades")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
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

#endif
