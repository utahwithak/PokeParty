//
//  FormGalleryStore.swift
//  PokeParty
//
//  The app's one `FormPrintGallery`: the seed shipped in the bundle
//  (form_prints.json, built from recordings by tools/practice-battler
//  `formprints --write`) plus the prints learned in play, kept in Application
//  Support and saved when a battle source stops.
//

import Foundation

nonisolated enum FormGalleryStore {
    static let shared: FormPrintGallery = {
        let seed = Bundle.main.url(forResource: "form_prints", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { JSONFileStore.decode(FormPrintGallery.File.self, from: $0) }
        let learned = (try? Data(contentsOf: learnedURL)).flatMap { JSONFileStore.decode(FormPrintGallery.File.self, from: $0) }
        return FormPrintGallery(seed: seed.map { [$0] } ?? [], learned: learned)
    }()

    static let learnedURL = JSONFileStore.defaultFileURL(filename: "form_prints_learned.json")

    /// Writes the prints learned in play.
    static func save() {
        guard let data = JSONFileStore.encode(shared.file(all: false)) else { return }
        try? data.write(to: learnedURL, options: .atomic)
    }
}
