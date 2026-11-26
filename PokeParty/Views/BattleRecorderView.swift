//
//  BattleRecorderView.swift
//  PokeParty
//
//  Record/Stop control and the list of saved sessions for the Battle Recorder
//  (see BattleRecorderModel). Non-App Store builds only, like Beta Scan.
//

#if os(macOS) && BETA_SCAN

import BattleCore
import SwiftUI

struct BattleRecorderView: View {
    @Bindable var model: BattleRecorderModel

    var body: some View {
        // One plain scroll view, like the Gift Sender panel.
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                controls
                Divider()
                LatencyProbeView(probe: model.probe, source: model.source,
                                 disabled: model.isRecording || model.replaying != nil)
                Divider()
                sessionList
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Battle Recorder")
        // The Battle HUD records here too (Read Screen → Record).
        .onAppear { model.reloadSessions() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("Note (league, teams…)", text: $model.sessionName)
                .disabled(model.isRecording)

            Picker("Window", selection: $model.source) {
                ForEach(ScreenScanner.CaptureSource.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .disabled(model.isRecording)

            Picker("Frame rate", selection: $model.framesPerSecond) {
                Text("5 fps").tag(5)
                Text("10 fps").tag(10)
                Text("15 fps").tag(15)
            }
            .pickerStyle(.segmented)
            .disabled(model.isRecording)

            Toggle("Shadow mode: show what the bot would do", isOn: $model.shadowMode)
                .disabled(model.isRecording)
                .help("Reads the battle live while recording and logs the bot's call beside yours at each choice. Nothing is tapped.")
            BackgroundInputToggle()

            Button {
                if model.isRecording { model.stop() } else { model.start() }
            } label: {
                Label(model.isRecording ? "Stop" : "Record",
                      systemImage: model.isRecording ? "stop.circle.fill" : "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isRecording ? .red : .accentColor)
            .controlSize(.large)

            if model.isRecording {
                Text("\(Duration.seconds(model.elapsed).formatted(.time(pattern: .minuteSecond))) · \(model.frameCount) frames · \(model.clickCount) clicks"
                     + (model.droppedFrames > 0 ? " · \(model.droppedFrames) dropped" : ""))
                    .font(.callout.monospacedDigit())
            }

            if model.isRecording, model.shadowMode {
                shadowPanel
            }

            if let error = model.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Text("Open iPhone Mirroring (or Device Hub's View Screen for the wired phone) and play a battle by hand, then press Stop. Frames and your clicks in the Mirroring window are saved for training the practice battler. "
                 + "Record from the battle lobby through the result screen so team select, swaps and shields are all captured.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var shadowPanel: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(model.shadowIntent ?? "Fast moves")
                .font(.title2.bold())
                .foregroundStyle(model.shadowIntent == nil ? .secondary : .primary)
            if let line = model.opponentLine {
                Text(line)
                    .font(.callout.monospacedDigit())
            }
            ForEach(Array(model.shadowCalls.prefix(6).enumerated()), id: \.offset) { _, call in
                Text(call.line)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(call.agrees == false ? .orange : .secondary)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary, in: .rect(cornerRadius: 8))
    }

    private var sessionList: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Sessions").font(.headline)
                Spacer()
                RecordingsFolderMenu { model.reloadSessions() }
                    .controlSize(.small)
                    .disabled(model.isRecording || model.replaying != nil)
            }
            if model.sessions.isEmpty {
                Text("No recordings yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.sessions) { session in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.name).lineLimit(1)
                        Text("\(session.started.formatted(date: .abbreviated, time: .shortened)) · "
                             + (session.duration.map { Duration.seconds($0).formatted(.time(pattern: .minuteSecond)) + " · " } ?? "")
                             + "\(session.frames) frames · \(session.clicks) clicks")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if model.replaying == session.id {
                        ProgressView(value: model.replayProgress)
                            .frame(width: 80)
                        Button("Cancel", systemImage: "xmark.circle") { model.cancelReplay() }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    } else {
                        Button("Replay", systemImage: "play.circle") { model.replay(session) }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                            .disabled(model.isRecording || model.replaying != nil)
                            .help("Run the recording through the battle readers")
                    }
                    Button("Show", systemImage: "folder") { model.revealInFinder(session) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    Button("Delete", systemImage: "trash", role: .destructive) { model.delete(session) }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(model.isRecording || model.replaying != nil)
                }
            }
        }
    }
}

/// Runs the tap-to-screen latency test (see `LatencyProbe`) in the window chosen above.
struct LatencyProbeView: View {
    @Bindable var probe: LatencyProbeModel
    var source: ScreenScanner.CaptureSource
    var disabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Latency test").font(.headline)
            Text("Taps the main-menu button on Pokémon GO's map \(probe.taps) times (opening and closing the menu) in \(source.rawValue) and times how long the screen takes to respond. "
                 + "Put Pokémon GO on the map first: the taps land on whatever is showing.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Text("Tap at").font(.caption)
                TextField("x", value: $probe.tapX, format: .number.precision(.fractionLength(2)))
                    .frame(width: 56)
                TextField("y", value: $probe.tapY, format: .number.precision(.fractionLength(2)))
                    .frame(width: 56)
                Text("of the phone's screen").font(.caption).foregroundStyle(.secondary)
            }
            .disabled(probe.isRunning)

            Toggle("Session input (find the window once, as the bot will)", isOn: $probe.useSession)
                .disabled(probe.isRunning)
            Toggle("Quick click (shorter press; needs session input)", isOn: $probe.quickClick)
                .disabled(probe.isRunning || !probe.useSession)
            BackgroundInputToggle()
                .disabled(probe.isRunning)
            Picker("Taps", selection: $probe.taps) {
                Text("12").tag(12)
                Text("30").tag(30)
                Text("60").tag(60)
            }
            .pickerStyle(.segmented)
            .disabled(probe.isRunning)
            Toggle("Pokémon GO is on the map screen", isOn: $probe.confirmedOnMap)
                .disabled(probe.isRunning)

            Button {
                if probe.isRunning { probe.stop() } else { probe.start(source: source) }
            } label: {
                Label(probe.isRunning ? "Stop" : "Run Latency Test", systemImage: probe.isRunning ? "stop.circle" : "timer")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(probe.isRunning ? .red : .accentColor)
            .disabled(disabled || (!probe.isRunning && !probe.confirmedOnMap))

            if probe.isRunning || !probe.status.isEmpty {
                Text(probe.status).font(.caption).foregroundStyle(.secondary)
            }
            if let error = probe.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let report = probe.report {
                Text(report)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: .rect(cornerRadius: 6))
            }
        }
    }
}

/// The detail pane while a session replays: the frame the readers are on,
/// what they've read so far, and the summary once it's done.
struct BattleReplayView: View {
    var model: BattleRecorderModel

    var body: some View {
        if let frame = model.replayFrame {
            HStack(alignment: .top, spacing: 16) {
                Image(decorative: frame.image, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay(alignment: .top) {
                        // Green while the battle header reads, red when it doesn't.
                        Rectangle()
                            .fill(frame.header ? Color.green : Color.red)
                            .frame(height: 4)
                    }
                    .frame(maxHeight: .infinity, alignment: .top)
                readings(frame)
                    .frame(width: 320)
            }
            .padding(16)
        } else {
            ContentUnavailableView(
                "Battle Recorder",
                systemImage: "record.circle",
                description: Text("Records iPhone Mirroring while you battle by hand, for training the practice battler. Press ▶︎ on a session to replay it through the battle readers here."))
        }
    }

    private func readings(_ frame: BattleReplay.LiveFrame) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if model.replaying != nil {
                    ProgressView(value: frame.progress) {
                        Text("Replaying frame \(frame.index) · \(String(format: "%.1f", frame.t))s")
                    }
                }
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    row("Header", frame.header ? "found (shift \(String(format: "%.3f", frame.shift)))" : "not found")
                    row("Opponent panel", frame.panel ? "read" : "—")
                    row("You", frame.myName ?? "—")
                    row("Opponent", frame.opponent ?? "—")
                    row("Shields", "you \(text(frame.myShields)) · them \(text(frame.opponentShields))")
                    row("Pokémon left", "you \(text(frame.myAlive)) · them \(text(frame.opponentAlive))")
                }
                .font(.callout)

                Text("Events").font(.headline)
                if frame.events.isEmpty {
                    Text("None yet").font(.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(frame.events.enumerated()), id: \.offset) { _, event in
                    Text(event).font(.caption.monospaced())
                }

                if let summary = model.replaySummary {
                    Text("Summary").font(.headline)
                    Text(summary.text)
                        .font(.caption.monospaced())
                        .textSelection(.enabled)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value)
        }
    }

    private func text(_ value: Int?) -> String { value.map(String.init) ?? "?" }
}

#endif
