//
//  CaptureTargetPicker.swift
//  PokeParty
//
//  The drop-down for which window a scan reads: iPhone Mirroring, or one of
//  Device Hub's windows — it can show several phones, each in its own window,
//  so they're listed as found on screen.
//

#if os(macOS)

import SwiftUI

struct CaptureTargetPicker: View {
    var title: LocalizedStringKey = "Read from"
    @Binding var selection: ScreenScanner.CaptureTarget
    /// A window taken elsewhere (the Auto Trader's other phone), left out of the list.
    var excluding: ScreenScanner.CaptureTarget?

    @State private var windows: [ScreenScanner.CaptureWindow] = []

    var body: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.target) { window in
                Text(label(for: window)).tag(window.target)
            }
        }
        .fixedSize()
        .help("Device Hub shows each phone in its own window; open its View Screen for a phone to list it here. Android phones are listed while `adb devices` shows them.")
        // Windows open and close while the view is up; listing them is cheap.
        .task {
            while !Task.isCancelled {
                await refresh()
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// The open windows, plus the selection when its window isn't open (so the picker still shows it).
    private var options: [ScreenScanner.CaptureWindow] {
        var options = windows.filter { $0.target == selection || $0.target != excluding }
        if !options.contains(where: { $0.target == selection }) {
            options.append(ScreenScanner.CaptureWindow(target: selection, size: nil))
        }
        return options
    }

    private func label(for window: ScreenScanner.CaptureWindow) -> String {
        let name = window.target.name
        guard let size = window.size else { return "\(name) (not open)" }
        // Untitled or same-titled Device Hub windows are told apart by size, Android phones by serial.
        let twins = windows.filter { $0.target.name == name }.count
        guard twins > 1 else { return name }
        if window.target.source == .android, let serial = window.target.serial { return "\(name) (\(serial))" }
        return "\(name) (\(Int(size.width))×\(Int(size.height)))"
    }

    private func refresh() async {
        let found = await ScreenScanner.captureWindows()
        windows = found
        guard !found.contains(where: { $0.target == selection }) else { return }
        if selection == .deviceHub || selection == .android {
            // "Any Device Hub window" or "any Android phone": settle on the first one free.
            if let window = found.first(where: { $0.target.source == selection.source && $0.target != excluding }) {
                selection = window.target
            }
        } else if let reopened = found.first(where: { $0.target.matches(selection) }) {
            // A phone's window reopened gets a new ID: follow it by title.
            selection = reopened.target
        }
    }
}

#endif
