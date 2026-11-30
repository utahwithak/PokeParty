//
//  FormPrintGallery.swift
//  PokeParty
//
//  Labelled feature prints of opponents' sprites (`OpponentSprite`), by species
//  id, for telling apart forms nothing else on screen separates. Prints are
//  added whenever the form was settled another way (CP, type icons, a move only
//  it knows, a pick in Opponent Check), so the gallery grows with play; a seed
//  built from the recordings ships in the bundle (form_prints.json, by
//  tools/practice-battler `formprints --write`).
//
//  Prints are Vision's revision-2 feature prints, compared by Euclidean
//  distance (what `VNFeaturePrintObservation.computeDistance` uses).
//

import Foundation

nonisolated struct FormPrintGallery: Sendable {
    /// On disk: base64 little-endian Float32 prints by species id.
    struct File: Codable, Sendable {
        var revision = 2
        var forms: [String: [String]] = [:]
    }

    /// A sprite's vote among forms: the nearest form and how clear it is.
    struct Vote: Equatable, Sendable {
        var form: String
        /// Distance to the nearest print of that form, and to the nearest of the next candidate's.
        var distance: Float
        var runnerUp: Float
    }

    /// Prints kept per form; past it a new print replaces the one nearest to it (keeps the views varied).
    static let maxPerForm = 40
    /// A print this close to one already kept adds nothing (the same frame, near enough).
    static let duplicateDistance: Float = 0.05
    /// The nearest form's prints must be nearer than this.
    /// Swept with `formprints --eval` (0.55–0.65 × margin 0.8–0.9); looser calls more and gets more wrong.
    static let acceptDistance: Float = 0.6
    /// With prints of rivals too: the nearest must beat the runner-up by this factor.
    static let margin: Float = 0.85

    /// The thresholds `vote` uses (the statics, unless a tool is trying others).
    let acceptDistance: Float
    let margin: Float

    private var prints: [String: [[Float]]]
    /// Prints learned in play (loaded as `learned`, plus those added since): what's saved beside the seed.
    private var added: [String: [[Float]]] = [:]

    init(prints: [String: [[Float]]] = [:], acceptDistance: Float = Self.acceptDistance, margin: Float = Self.margin) {
        self.prints = prints
        self.acceptDistance = acceptDistance
        self.margin = margin
    }

    /// The `seed` files (shipped) and the prints `learned` in play so far (what `file(all: false)` saves).
    init(seed: [File], learned: File? = nil) {
        func prints(_ files: [File]) -> [String: [[Float]]] {
            var prints: [String: [[Float]]] = [:]
            for file in files where file.revision == 2 {
                for (form, encoded) in file.forms { prints[form, default: []] += encoded.compactMap(Self.decode) }
            }
            return prints
        }
        let learned = prints(learned.map { [$0] } ?? [])
        self.init(prints: prints(seed).merging(learned) { $0 + $1 })
        added = learned
    }

    /// Each tracker owns its learned prints; the store merges only new learning.
    func sessionSnapshot() -> Self {
        var copy = self
        copy.added = [:]
        return copy
    }

    mutating func mergeLearning(from session: Self) {
        for (form, prints) in session.added {
            for print in prints { add(print, form: form) }
        }
    }

    func count(_ form: String) -> Int { prints[form]?.count ?? 0 }

    /// Adds a labelled print; false when it was a near-duplicate.
    @discardableResult
    mutating func add(_ print: [Float], form: String) -> Bool {
        let kept = prints[form] ?? []
        let nearest = kept.enumerated().map { ($0.offset, Self.distance($0.element, print)) }.min { $0.1 < $1.1 }
        if let nearest, nearest.1 < Self.duplicateDistance { return false }
        if kept.count >= Self.maxPerForm, let nearest {
            prints[form]![nearest.0] = print
        } else {
            prints[form, default: []].append(print)
        }
        added[form, default: []].append(print)
        if added[form]!.count > Self.maxPerForm { added[form]!.removeFirst() }
        return true
    }

    /// The form among `forms` whose prints `print` is nearest, if it's clear: near enough, and nearer than the
    /// next form's by `margin`. Nil when fewer than two candidates have prints or it's too close to call.
    func vote(_ print: [Float], among forms: [String]) -> Vote? {
        let nearest: [(form: String, distance: Float)] = forms.compactMap { form in
            prints[form].flatMap { $0.map { Self.distance($0, print) }.min() }.map { (form, $0) }
        }.sorted { $0.distance < $1.distance }
        // Prints of one form alone can't decide: on the recordings 10–25% of another species' prints came
        // within `acceptDistance` of it, so a Black Kyurem would vote White until a Black one was labelled.
        guard let best = nearest.first, best.distance < acceptDistance,
              let runnerUp = nearest.dropFirst().first?.distance, best.distance <= runnerUp * margin else { return nil }
        return Vote(form: best.form, distance: best.distance, runnerUp: runnerUp)
    }

    /// The prints as a file: everything (`all`), or only those learned in play.
    func file(all: Bool) -> File {
        File(forms: (all ? prints : added).mapValues { $0.map(Self.encode) })
    }

    static func distance(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return .infinity }
        var sum: Float = 0
        for i in a.indices { let d = a[i] - b[i]; sum += d * d }
        return sum.squareRoot()
    }

    static func encode(_ print: [Float]) -> String {
        print.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
    }

    static func decode(_ string: String) -> [Float]? {
        guard let data = Data(base64Encoded: string), data.count % 4 == 0 else { return nil }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }
}

/// One opponent's sprite votes (`FormPrintGallery.vote`), by form.
nonisolated struct FormVotes: Codable, Sendable, Equatable {
    /// Votes the leader needs, with twice the runner-up's. On the recordings (species pairs standing in for
    /// forms, leave one session out) this called 953 sessions right and 3 wrong; 55% got no call (too few
    /// clean frames, or too close) and fall back to the rankings.
    static let minVotes = 3

    private(set) var counts: [String: Int] = [:]

    mutating func add(_ form: String) { counts[form, default: 0] += 1 }

    /// The form the votes settle on, if they do.
    var decided: String? {
        let sorted = counts.sorted { $0.value > $1.value }
        guard let best = sorted.first, best.value >= Self.minVotes else { return nil }
        return best.value >= 2 * (sorted.dropFirst().first?.value ?? 0) ? best.key : nil
    }
}
