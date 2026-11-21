//
//  ScreenCoachViews.swift
//  PokeParty
//
//  The Battle HUD's controls for reading the battle off this Mac's iPhone
//  Mirroring / Device Hub window (`ScreenCoachSource`), and the shadow
//  battler's card in the coaching column. Non-App Store builds only.
//

#if os(macOS) && BETA_SCAN

import SwiftUI

/// Start/stop reading a window on this Mac, and which one.
struct ScreenCoachRow: View {
    @Bindable var source: ScreenCoachSource
    let start: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "rectangle.on.rectangle")
                    .foregroundStyle(source.isRunning ? .green : .secondary)
                Picker("Read from", selection: $source.source) {
                    ForEach(ScreenScanner.CaptureSource.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .disabled(source.isRunning)
                Toggle("Record", isOn: $source.records)
                    .disabled(source.isRunning)
                    .help("Also save the frames and your clicks as a Battle Recorder session, to replay and score offline.")
                Toggle("Drive", isOn: $source.drives)
                    .disabled(source.isRunning)
                    .help("The bot plays: it taps fast moves, throws, shields and switches on the phone. It takes over the mouse; press Esc to stop.")
                Spacer()
                Button {
                    if source.isRunning { source.stop() } else { start() }
                } label: {
                    Label(source.isRunning ? "Stop" : "Read Screen",
                          systemImage: source.isRunning ? "stop.circle.fill" : "play.circle")
                }
                .help("Reads the battle from this window instead of the iPhone app: shields, Pokémon left, opponents, energy and prompts.")
            }
            if let status = source.driverStatus {
                Label(status, systemImage: "hand.tap")
                    .font(.caption)
                    .foregroundStyle(status.hasPrefix("Stopped") ? .orange : .green)
            } else if source.drives, !source.isRunning {
                Text("Drive takes over the mouse and taps on the phone. Press Esc to stop. Use a practice account.")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if source.isRunning, source.records {
                Label("Recording · \(source.recordedFrames) frames", systemImage: "record.circle")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.red)
            }
            if let error = source.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if !source.isRunning {
                Text("Open iPhone Mirroring, or Device Hub's View Screen to play on the phone itself, then Read Screen.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 10))
    }
}

/// The shadow battler's call right now, and its last few calls beside what you did.
struct ShadowCallCard: View {
    let source: ScreenCoachSource

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Bot would", systemImage: "cpu")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(source.shadowIntent ?? "Fast moves")
                .font(.title2.bold())
                .foregroundStyle(source.shadowIntent == nil ? .secondary : .primary)
            if let line = source.opponentLine {
                Text(line)
                    .font(.callout.monospacedDigit())
            }
            ForEach(Array(source.shadowCalls.prefix(5).enumerated()), id: \.offset) { _, call in
                Text(call.line)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(call.agrees == false ? .orange : .secondary)
                    .lineLimit(2)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
    }
}

#endif
