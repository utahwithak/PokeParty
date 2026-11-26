//
//  RecordingsFolderMenu.swift
//  PokeParty
//
//  Where recordings are saved (`RecordingsLocation`), shown by the folder's name, with a menu to pick another
//  folder, go back to the default, or open it in Finder. Used by the Battle Recorder and the Battle HUD's
//  Record toggle. Non-App Store builds only.
//

#if os(macOS) && BETA_SCAN

import AppKit
import SwiftUI

struct RecordingsFolderMenu: View {
    /// Called after the folder changes (the recorder reloads its session list).
    var changed: () -> Void = {}
    /// Bumped on a change, so the label rereads the folder.
    @State private var version = 0

    var body: some View {
        let folder = RecordingsLocation.folder
        Menu {
            Button("Choose Folder…") {
                if RecordingsLocation.choose() { version += 1; changed() }
            }
            if RecordingsLocation.isCustom {
                Button("Use Default Folder") {
                    try? RecordingsLocation.use(nil)
                    version += 1
                    changed()
                }
            }
            Divider()
            Button("Show in Finder") {
                try? FileManager.default.createDirectory(at: RecordingsLocation.folder, withIntermediateDirectories: true)
                NSWorkspace.shared.open(RecordingsLocation.folder)
            }
        } label: {
            Label(folder.lastPathComponent, systemImage: "folder")
        }
        .fixedSize()
        .help("Recordings are saved in \(folder.path(percentEncoded: false))")
        .id(version)
    }
}

#endif
