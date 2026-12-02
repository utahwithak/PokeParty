import Foundation

/// Shared species, nickname, and roster matching; independent of tracker state.
public enum PokemonNameMatching {
    /// Species key used by catalogs and prefix matching (forms are retained).
    public static func speciesKey(_ name: String) -> String {
        latinLookalikes(name).lowercased().filter { $0.isLetter && $0.isASCII }
    }

    /// Species names may match nicknames and headers that omit a form suffix.
    public static func samePokemon(_ a: String, _ b: String) -> Bool {
        let ka = speciesKey(a), kb = speciesKey(b)
        return matches(a, b) || (min(ka.count, kb.count) >= 4 && (ka.hasPrefix(kb) || kb.hasPrefix(ka)))
    }

    /// Letters only, lowercased, accents folded: the header drops a nickname's digits
    /// ("Reshiram16" → "Reshiram") and OCR sometimes adds or splits them.
    public static func normalized(_ name: String) -> String {
        latinLookalikes(name).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased().filter(\.isLetter)
    }

    /// Vision sometimes reads a name in Cyrillic or Greek letters that look Latin ("Тохареx" for Toxapex):
    /// each such letter as its Latin twin, so the name matches.
    public static func latinLookalikes(_ text: String) -> String {
        guard text.unicodeScalars.contains(where: { $0.value >= 0x370 && $0.value < 0x530 }) else { return text }
        return String(text.map { lookalikes[$0] ?? $0 })
    }

    private static let lookalikes: [Character: Character] = {
        var map: [Character: Character] = [:]
        // Cyrillic, then Greek; capitals and small letters.
        for (from, to) in zip("АВЕКМНОРСТУХаеорсухіјѕԁԛԝ", "ABEKMHOPCTYXaeopcyxijsdqw") { map[from] = to }
        for (from, to) in zip("ΑΒΕΖΗΙΚΜΝΟΡΤΥΧοικνρυ", "ABEZHIKMNOPTYXoikvpu") { map[from] = to }
        return map
    }()

    public static func distance(_ a: String, _ b: String) -> Int {
        ObservationTextMatching.editDistance(normalized(a), normalized(b))
    }

    /// The same name allowing for OCR slips ("Golisapad", "Kelieo", "Togekis"): a quarter of the letters.
    public static func matches(_ a: String, _ b: String) -> Bool {
        keysMatch(normalized(a), normalized(b))
    }

    private static func keysMatch(_ a: String, _ b: String) -> Bool {
        guard !a.isEmpty, !b.isEmpty else { return false }
        return ObservationTextMatching.editDistance(a, b) <= max(a.count, b.count) / 4
    }

    /// The roster slot whose name is closest to `name`, when it's close enough.
    public static func bestMatch(_ name: String, in roster: [String?]) -> Int? {
        let candidates = roster.indices.filter { roster[$0].map { matches($0, name) } ?? false }
        return candidates.min { a, b in
            let first = roster[a].map { distance($0, name) } ?? Int.max
            let second = roster[b].map { distance($0, name) } ?? Int.max
            return first < second
        }
    }

    /// How a party on the party-select screen compares with our team.
    public enum PartyMatch: Equatable, Sendable {
        /// Our team, in our order (the lead first).
        case matches
        /// Our team, but in another order: the lead and the switch cards would differ from what the bot expects.
        case wrongOrder
        case noMatch
    }

    /// The party's names (left to right, as read) against our team's species (in order). A name matches a species
    /// by `samePokemon` (a nickname that starts like it, OCR slips) or `nicknameContains` (the species' name anywhere
    /// in the nickname, form dropped: "M Sableye59" for Sableye (Mega)), else by its first four letters
    /// ("Lantum14" is Lanturn). One name that matches none is taken as the one species left over — never two — as
    /// long as it isn't another species: no species at all ("Lappy", "ML 2") or one of the same family ("Togetic335"
    /// for Togekiss, "Shellos41" for Gastrodon), by `family` (nil: any name goes).
    public static func partyMatch(_ names: [String], team: [String], family: ((String) -> String?)? = nil) -> PartyMatch {
        guard names.count == 3, team.count == 3 else { return .noMatch }
        var assigned = [Int?](repeating: nil, count: 3)
        for (i, name) in names.enumerated() {
            var candidates = team.indices.filter { samePokemon(name, team[$0]) || nicknameContains(name, species: team[$0]) }
            if candidates.isEmpty {
                let key = normalized(name)
                candidates = team.indices.filter { key.count >= 4 && normalized(team[$0]).hasPrefix(String(key.prefix(4))) }
            }
            if candidates.count == 1 { assigned[i] = candidates[0] }
            else if candidates.count > 1 { assigned[i] = candidates.contains(i) ? i : candidates[0] }
        }
        let unmatched = assigned.indices.filter { assigned[$0] == nil }
        if unmatched.count == 1 {
            let left = Set(team.indices).subtracting(assigned.compactMap { $0 })
            guard left.count == 1, let only = left.first else { return .noMatch }
            // The species without its form: a Mega has no family of its own ("Sableye (Mega)" is Sableye's).
            if let family, let theirs = family(names[unmatched[0]]), theirs != family(baseName(team[only])) { return .noMatch }
            assigned[unmatched[0]] = only
        } else if !unmatched.isEmpty {
            return .noMatch
        }
        let mapping = assigned.compactMap { $0 }
        guard Set(mapping).count == 3 else { return .noMatch }
        return mapping == [0, 1, 2] ? .matches : .wrongOrder
    }

    /// A species name without its form ("Sableye (Mega)" → "Sableye").
    static func baseName(_ species: String) -> String {
        String(species.prefix { $0 != "(" }).trimmingCharacters(in: .whitespaces)
    }

    /// A nickname with the species' name somewhere in it, OCR slips allowed (a quarter of the letters):
    /// "M Sableye59" is Sableye (Mega), "15 Mandibuzz21" (a CP digit run into it) is Mandibuzz. Only species
    /// names of four letters or more, so short ones don't turn up inside unrelated nicknames.
    public static func nicknameContains(_ name: String, species: String) -> Bool {
        let key = Array(normalized(name)), base = Array(normalized(baseName(species)))
        guard base.count >= 4, key.count >= base.count - 1 else { return false }
        let allowed = base.count / 4, target = String(base)
        for length in max(1, base.count - 1)...(base.count + 1) where length <= key.count {
            for start in 0...(key.count - length)
            where ObservationTextMatching.editDistance(String(key[start..<(start + length)]), target) <= allowed {
                return true
            }
        }
        return false
    }
}
