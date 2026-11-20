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
    let model: GiftSenderModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            controls
            Divider()
            logList
        }
        .padding(20)
        .navigationTitle("Gift Sender")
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
                Label(model.isRunning ? "Stop" : "Send Gifts",
                      systemImage: model.isRunning ? "stop.circle.fill" : "gift.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(model.isRunning ? .red : .accentColor)
            .controlSize(.large)

            Text("Open iPhone Mirroring with Pokémon GO's Friends list showing, then press Send Gifts. "
                 + "It sets the sort to \"Can receive a gift\", scrolls to the top, and sends a gift to each friend in turn. "
                 + "Gifts friends sent you are skipped (not opened) in this version.")
                .font(.caption)
                .foregroundStyle(.secondary)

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

    private var logList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(model.log) { entry in
                        HStack(alignment: .top, spacing: 8) {
                            Text(entry.date, format: .dateTime.hour().minute().second())
                                .foregroundStyle(.secondary)
                            Text(entry.message)
                                .textSelection(.enabled)
                        }
                        .font(.caption.monospaced())
                        .id(entry.id)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .onChange(of: model.log.last?.id) { _, newest in
                if let newest { proxy.scrollTo(newest, anchor: .bottom) }
            }
        }
    }

    /// Deep-links straight to Privacy & Security → Accessibility.
    private func openAccessibilitySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else { return }
        NSWorkspace.shared.open(url)
    }
}

#endif
