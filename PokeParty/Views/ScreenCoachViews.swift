//
//  ScreenCoachViews.swift
//  PokeParty
//
//  The Battle HUD's controls for reading the battle off this Mac's iPhone
//  Mirroring / Device Hub window (`ScreenCoachSource`), and the shadow
//  battler's card in the coaching column. Non-App Store builds only.
//

#if os(macOS) && BETA_SCAN

import BattleTracking
import BattleCore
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
                CaptureTargetPicker(selection: $source.target)
                    .disabled(source.isRunning)
                Toggle("Record", isOn: $source.records)
                    .disabled(source.isRunning)
                    .help("Also save the frames and your clicks as a Battle Recorder session, to replay and score offline.")
                if source.records {
                    RecordingsFolderMenu()
                        .disabled(source.isRunning)
                }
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
                if source.recordingSaved {
                    Label("Battle over · recording saved (\(source.recordedFrames) frames)", systemImage: "checkmark.circle")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    Label("Recording · \(source.recordedFrames) frames", systemImage: "record.circle")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.red)
                }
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
                    instruction(reason, icon: "lightbulb.fill", color: tint == .secondary ? .yellow : tint)
                }
                if let net = source.netIntent {
                    instruction(String(localized: "Learned net: \(net)",
                                       comment: "Battle HUD: the outcome-trained battle net's call beside the coach's"),
                                icon: "brain", color: .secondary)
                }
            } else {
                Text("Start Read Screen (below) to get calls for throws, shields and switches as you play.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if source.isRunning, let call = source.endgameCall {
                endgame(call)
            }
            if let line = source.opponentLine {
                instruction(line, icon: "eye.fill", color: .secondary)
            }
            if !source.shadowCalls.isEmpty {
                Text("Recent calls")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .padding(.top, 4)
                ForEach(Array(source.shadowCalls.prefix(5).enumerated()), id: \.offset) { _, call in
                    callRow(call)
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(source.shadowIntent == nil ? 0.06 : 0.16), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(tint.opacity(0.35), lineWidth: source.shadowIntent == nil ? 0 : 1.5))
        .animation(.easeInOut(duration: 0.15), value: source.shadowIntent)
    }

    /// The win con against their last Pokémon: the line (green), none (red), or unclear; what it assumed under it.
    private func endgame(_ call: EndgameSolver.Call) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            instruction(call.text,
                        icon: call.winnable == true ? "flag.checkered" : call.winnable == false ? "flag.slash" : "questionmark.circle",
                        color: call.winnable == true ? .green : call.winnable == false ? .red : .secondary)
            Text(([call.assumes] + (call.energyNote.map { [$0] } ?? [])).joined(separator: " · "))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.leading, 26)
        }
    }

    /// One line of advice with its icon, as the matchup coach's lines.
    private func instruction(_ text: String, icon: String, color: Color) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 18)
            Text(text)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    /// A past call: what the coach said and what you did (marked when they differ), then why, smaller.
    private func callRow(_ call: ShadowBattler.Call) -> some View {
        let (icon, color) = Self.style(call.kind)
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: icon).foregroundStyle(color).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                let said = Text(Self.said(call)).fontWeight(.semibold)
                let did = Text("· you \(Self.did(call))").foregroundStyle(call.agrees == false ? .orange : .secondary)
                Text("\(said) \(did)")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                if let reason = call.reason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Image(systemName: call.agrees.map { $0 ? "checkmark.circle.fill" : "xmark.circle.fill" } ?? "ellipsis.circle")
                .foregroundStyle(call.agrees.map { $0 ? Color.green : Color.orange } ?? .secondary)
                .help(call.agrees.map { $0 ? "You did what the coach said" : "You did something else" } ?? "Waiting to see what you do")
        }
    }

    private static func style(_ kind: ShadowBattler.Call.Kind) -> (String, Color) {
        switch kind {
        case .charge: ("bolt.fill", .orange)
        case .shield: ("shield.lefthalf.filled", .purple)
        case .switch: ("arrow.triangle.swap", .teal)
        case .forcedSwitch: ("arrow.right.circle", .teal)
        }
    }

    /// "switch to Lapras" → "Switch to Lapras"; a hold that became a throw says both.
    private static func said(_ call: ShadowBattler.Call) -> String {
        var text = call.intended
        if call.botAt != nil, let move = call.move { text += ", then throw \(move)" }
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    /// What you did, with the move's proper name for a throw ("threw BODYSLAM" → "threw Body Slam").
    private static func did(_ call: ShadowBattler.Call) -> String {
        guard let human = call.human else { return "…" }
        if human.hasPrefix("threw "), let move = call.move, EnergyTracker.sameMove(String(human.dropFirst(6)), move) {
            return "threw \(move)"
        }
        return human
    }
}

#endif
