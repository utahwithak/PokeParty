//
//  RecordingsLocation.swift
//  PokeParty
//
//  Where Battle Recorder and Battle HUD sessions are saved: Application Support
//  by default, or a folder picked in an open panel (the repo's recordings/, so
//  the offline tools read new sessions without copying them over). The pick is
//  kept as a security-scoped bookmark, since the sandboxed builds only reach a
//  user-selected folder through one, and access is held for the app's life.
//
//  Non-App Store builds only, like the recorder.
//

#if os(macOS) && BETA_SCAN

import BattleCore
import AppKit
import Foundation

nonisolated enum RecordingsLocation {
    static let defaultFolder = URL.applicationSupportDirectory.appending(path: "PokeParty/Recordings", directoryHint: .isDirectory)
    private static let bookmarkKey = "recordingsFolderBookmark"

    private static let lock = NSLock()
    /// The resolved folder and whether it's under security-scoped access (guarded by `lock`).
    nonisolated(unsafe) private static var resolved: (url: URL, scoped: Bool)?

    /// The folder sessions go in: the picked one when its bookmark still resolves, else the default.
    static var folder: URL {
        lock.withLock {
            if let resolved { return resolved.url }
            let found = resolveBookmark()
            resolved = found ?? (defaultFolder, false)
            return resolved!.url
        }
    }

    /// A folder was picked (and not reset).
    static var isCustom: Bool { UserDefaults.standard.data(forKey: bookmarkKey) != nil }

    /// Saves to `url` from now on; nil: back to the default.
    static func use(_ url: URL?) throws {
        let data = try url?.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        lock.withLock {
            if let resolved, resolved.scoped { resolved.url.stopAccessingSecurityScopedResource() }
            resolved = nil
            UserDefaults.standard.set(data, forKey: bookmarkKey)
        }
    }

    /// Asks for a folder with an open panel. True: a new one was picked.
    @MainActor static func choose() -> Bool {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Save Recordings Here"
        panel.message = "New Battle Recorder and Battle HUD sessions are saved in this folder."
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let url = panel.url else { return false }
        do {
            try use(url)
            return true
        } catch {
            NSAlert(error: error).runModal()
            return false
        }
    }

    /// The bookmarked folder under access, refreshing a stale bookmark; nil: none, or it no longer resolves.
    private static func resolveBookmark() -> (url: URL, scoped: Bool)? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale)
        else { return nil }
        let scoped = url.startAccessingSecurityScopedResource()
        if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) {
            UserDefaults.standard.set(fresh, forKey: bookmarkKey)
        }
        return (url, scoped)
    }
}

#endif
