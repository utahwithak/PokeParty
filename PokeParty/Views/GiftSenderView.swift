//
//  GiftSenderView.swift
//  PokeParty
//
//  Start/Stop control, progress, and the run log for the Gift Sender (see
//  GiftSenderModel). Non-App Store builds only, like Beta Scan.
//

#if os(macOS) && BETA_SCAN

import AppKit
import SwiftUI

struct GiftSenderView: View {
    @Bindable var model: GiftSenderModel

    var body: some View {
        // One plain scroll view: controls on top, log below with the newest
        // entry first. Nesting a second scroll view for the log made the
        // column squeeze its controls, and newest-first needs no auto-scroll.
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                controls
                Divider()
                logList
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle("Gift Sender")
        .onDisappear { model.stop() }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 10) {
            CaptureTargetPicker(selection: $model.target)
                .disabled(model.isRunning)

            Button {
                if model.isRunning {
                    model.stop()
                } else {
                    model.start()
                }
            } label: {
                Label(model.isRunning ? "Stop" : "Send Gifts",
                      systemImage: model.isRunning ? "stop.circle.fill" : "gift.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isRunning ? .red : .accentColor)
            .controlSize(.large)

            Text("Open Pokémon GO's Friends list in the window picked above, then press Send Gifts. "
                 + "It re-sorts the list by \"Can receive a gift\" (which puts it at the top) and sends a gift to each friend in turn. "
                 + "Gifts friends sent you are closed unopened unless Open received gifts is on.")
                .font(.caption)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                optionToggle(
                    "Open gifts", isOn: $model.opensGifts,
                    detail: "Opens gifts friends sent you before sending theirs. Stops opening once the daily limit is reached.")
                optionToggle(
                    "Pin/Unpin gifts", isOn: $model.pinsGifts,
                    detail: "Pins and unpins new gifts. Checks the pin's color so a missed tap can't leave it pinned.")
                optionToggle(
                    "Skip animations", isOn: $model.skipsAnimations,
                    detail: "After Open or Send, taps the X as soon as the button disappears, skipping the animation and rewards.")
                BackgroundInputToggle()
            }

            if model.openLimitReached {
                HStack(spacing: 8) {
                    Label("Gift opening stopped (daily limit or full Item Bag). Received gifts are skipped until tomorrow, or press Try Again after making room.",
                          systemImage: "exclamationmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                    Spacer()
                    Button("Try Again") { model.clearOpenLimit() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }

            HStack(spacing: 16) {
                statusIndicator
                Spacer()
                counter("Gifts sent", model.giftsSent)
                counter("Friends", model.friendsVisited)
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

    /// A switch with a short title and a one-line explanation underneath.
    private func optionToggle(_ title: String, isOn: Binding<Bool>, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Toggle(title, isOn: isOn)
                .toggleStyle(.switch)
            Text(detail)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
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

#endif
