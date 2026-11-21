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

/// The shadow battler's call right now — the HUD's coaching — and its last few calls beside what you did.
/// The call is large and tinted by what it says to do; its reason sits under it.
struct ShadowCallCard: View {
    let source: ScreenCoachSource

    /// "Throw Hydro Cannon — 58% of their HP" → the action, and why.
    private var parts: (action: String, reason: String?) {
        guard let intent = source.shadowIntent else { return ("Fast moves", nil) }
        guard let range = intent.range(of: " — ") else { return (intent, nil) }
        return (String(intent[..<range.lowerBound]), String(intent[range.upperBound...]))
    }

    private var tint: Color {
        let action = parts.action
        if action.hasPrefix("Throw") || action.hasPrefix("Bait") { return .orange }
        if action.hasPrefix("Shield") { return .blue }
        if action.hasPrefix("Don't shield") { return .teal }
        if action.hasPrefix("Switch") || action.hasPrefix("Pick") { return .purple }
        return .secondary
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(source.isRunning ? "Coach" : "Coach · not reading the screen", systemImage: "cpu")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            if source.isRunning {
                Text(parts.action)
                    .font(.largeTitle.bold())
                    .foregroundStyle(source.shadowIntent == nil ? .secondary : .primary)
                    .lineLimit(2)
                    .minimumScaleFactor(0.6)
                if let reason = parts.reason {
                    Text(reason)
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Start Read Screen (below) to get calls for throws, shields and switches as you play.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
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
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(source.shadowIntent == nil ? 0.06 : 0.16), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(tint.opacity(0.35), lineWidth: source.shadowIntent == nil ? 0 : 1.5))
        .animation(.easeInOut(duration: 0.15), value: source.shadowIntent)
    }
}

#endif
