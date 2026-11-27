import BattleObservation
import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
// usage:
//   formprints --export <out.jsonl> [--label <session>:<Name>[@<CP>]=<speciesId>]... <session folder>...
//       feature prints of the opponent's sprite (`OpponentSprite`) on every clean frame (only their HP bar up) in
//       readings.jsonl, ≥0.3 s apart, with the screen name and the label from opponents.json (by screen name)
//   formprints --eval <export.jsonl>...
//       distances within/between species across sessions, and leave-one-session-out nearest-form votes
//       (`FormPrintGallery.vote`) for names several forms share
//   formprints --write <gallery.json> --names <name,…> <export.jsonl>...
//       the gallery seed: prints of the labelled forms of the names given (labels checked by hand)
let args = Array(CommandLine.arguments.dropFirst())

struct Row: Codable {
    var session: String
    var t: Double
    var name: String
    var cp: Int?
    var label: String?
    var print: String
}

func screenKey(_ name: String) -> String {
    String(name.prefix { $0 != "(" }).lowercased().filter { $0.isLetter && $0.isASCII }
}

func load(_ url: URL) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}

/// `--box l,r,b`: a different box under the bar than `OpponentSprite`'s, to try.
var boxOverride: (left: Double, right: Double, below: Double)?

@MainActor
func box(under bar: HPBar) -> CGRect {
    guard let o = boxOverride else { return OpponentSprite.box(under: bar) }
    let x0 = max(0, bar.x - o.left), x1 = min(1, bar.x + o.right)
    return CGRect(x: x0, y: bar.y + 0.005, width: x1 - x0, height: min(1, bar.y + o.below) - bar.y - 0.005)
}

@MainActor
func export(to out: String, sessions: [String], labels: [String: String]) throws {
    var lines: [String] = []
    for path in sessions {
        let folder = URL(fileURLWithPath: path)
        let session = folder.lastPathComponent
        let info = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json")))) as? [String: Any]
        let style: ScreenCropper.Style = (info?["source"] as? String) == "Device Hub" ? .deviceFrame : .uniformBezel
        var truth: [String: String] = [:]
        if let opponents = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "opponents.json")))) as? [[String: Any]] {
            for o in opponents { if let id = o["speciesId"] as? String, let n = o["speciesName"] as? String { truth[screenKey(n)] = id } }
        }
        // "<session>:<Name>=<id>", or "<session>:<Name>@<CP>=<id>" when two share a name (a trainer battle can
        // bring the same species twice: Palkia CP 3402 base, then Palkia CP 4557 Origin).
        var truthByCP: [String: String] = [:]
        for (k, v) in labels where k.hasPrefix(session + ":") {
            let spec = String(k.dropFirst(session.count + 1))
            if let at = spec.firstIndex(of: "@") {
                truthByCP[screenKey(String(spec[..<at])) + "@" + spec[spec.index(after: at)...]] = v
            } else { truth[screenKey(spec)] = v }
        }
        guard let text = try? String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8) else {
            FileHandle.standardError.write("\(session): no readings.jsonl\n".data(using: .utf8)!); continue
        }
        let cropper = ScreenCropper(style: style)
        var name: String?, cp: Int?, last = -10.0, count = 0
        var files: [Int: String] = [:]
        for line in (try? String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8))?.split(separator: "\n") ?? [] {
            if let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let i = o["i"] as? Int, let f = o["file"] as? String { files[i] = f }
        }
        for line in text.split(separator: "\n") {
            guard let o = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let kind = o["kind"] as? String, let t = o["t"] as? Double else { continue }
            if kind == "opponent" { name = o["name"] as? String; cp = o["cp"] as? Int; continue }
            guard kind == "snapshot", let name, t - last >= 0.3, let i = o["i"] as? Int,
                  let snap = o["snapshot"] as? [String: Any], let raw = snap["hpBars"] as? [[String: Double]] else { continue }
            let bars = raw.compactMap { b in b["x"].flatMap { x in b["y"].map { HPBar(x: x, y: $0, fill: b["fill"] ?? 0) } } }
            guard let bar = OpponentSprite.cleanBar(bars), let file = files[i],
                  let image = load(folder.appending(path: file)) else { continue }
            _ = cropper.screenRect(in: image)
            guard let pb = BattleFrameReader.pixelBuffer(from: cropper.crop(image)),
                  let print = OpponentSprite.featurePrint(pb, box: box(under: bar)) else { continue }
            last = t
            count += 1
            let row = Row(session: session, t: t, name: name, cp: cp, label: cp.flatMap { truthByCP[screenKey(name) + "@\($0)"] } ?? truth[screenKey(name)], print: FormPrintGallery.encode(print))
            lines.append(String(data: try JSONEncoder().encode(row), encoding: .utf8)!)
        }
        print("\(session): \(count) prints")
    }
    try lines.joined(separator: "\n").write(toFile: out, atomically: true, encoding: .utf8)
}

func rows(_ paths: [String]) -> [Row] {
    paths.flatMap { p in
        ((try? String(contentsOfFile: p, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONDecoder().decode(Row.self, from: Data($0.utf8)) }
    }
}

func percentile(_ v: [Float], _ p: Double) -> Float {
    guard !v.isEmpty else { return .nan }
    let s = v.sorted(); return s[min(s.count - 1, Int(Double(s.count - 1) * p))]
}

/// `--accept d --margin m`: other `FormPrintGallery.vote` thresholds to try.
var accept: Float?, margin: Float?

@MainActor
func evaluate(_ all: [Row]) {
    let labelled = all.filter { $0.label != nil }
    let prints = labelled.map { FormPrintGallery.decode($0.print)! }
    // Nearest print from another session: same species vs another species.
    var same: [Float] = [], other: [Float] = []
    for (a, ra) in labelled.enumerated() {
        var bestSame = Float.infinity, bestOther = Float.infinity
        for (b, rb) in labelled.enumerated() where rb.session != ra.session {
            let d = FormPrintGallery.distance(prints[a], prints[b])
            if rb.label == ra.label { bestSame = min(bestSame, d) } else { bestOther = min(bestOther, d) }
        }
        if bestSame.isFinite { same.append(bestSame) }
        if bestOther.isFinite { other.append(bestOther) }
    }
    func line(_ v: [Float]) -> String { [0.1, 0.25, 0.5, 0.75, 0.9].map { String(format: "%.2f", percentile(v, $0)) }.joined(separator: " ") }
    print("nearest print from another session (p10 p25 p50 p75 p90):")
    print("  same species  n=\(same.count): \(line(same))")
    print("  other species n=\(other.count): \(line(other))")
    // Stand-in for two forms: every pair of species seen in ≥2 sessions each. For each session of each, the
    // gallery holds the other sessions of both; per print `vote` among the two, and per session the majority.
    let sessionsBySpecies = Dictionary(grouping: labelled, by: { $0.label! }).mapValues { Set($0.map(\.session)) }
    let species = sessionsBySpecies.filter { $0.value.count >= 2 }.keys.sorted()
    var printRight = 0, printWrong = 0, printNone = 0, stintRight = 0, stintWrong = 0, stintNone = 0
    let indexed = Array(zip(labelled, prints))
    for (n, a) in species.enumerated() {
        for b in species[(n + 1)...] {
            for target in [a, b] {
                for session in sessionsBySpecies[target]!.sorted() {
                    var gallery = FormPrintGallery(acceptDistance: accept ?? FormPrintGallery.acceptDistance,
                                                   margin: margin ?? FormPrintGallery.margin)
                    for (r, p) in indexed where r.session != session && (r.label == a || r.label == b) { gallery.add(p, form: r.label!) }
                    var right = 0, wrong = 0
                    for (r, p) in indexed where r.session == session && r.label == target {
                        if let v = gallery.vote(p, among: [a, b]) { if v.form == target { right += 1 } else { wrong += 1 } } else { printNone += 1 }
                    }
                    printRight += right; printWrong += wrong
                    // The live rule (`FormVotes.decided`): a lead of ≥ minVotes votes and twice the rival's.
                    if right >= FormVotes.minVotes, right >= 2 * wrong { stintRight += 1 }
                    else if wrong >= FormVotes.minVotes, wrong >= 2 * right { stintWrong += 1 } else { stintNone += 1 }
                }
            }
        }
    }
    print("species pairs as stand-in forms (\(species.count) species with ≥2 sessions):")
    print("  per print: right \(printRight), wrong \(printWrong), no call \(printNone)")
    print("  per session (FormVotes rule): right \(stintRight), wrong \(stintWrong), tied/none \(stintNone)")
    // Leave one session out, among the forms sharing the screen name.
    let forms = Dictionary(grouping: labelled, by: { screenKey($0.name) }).mapValues { Set($0.compactMap(\.label)) }
    for (key, ids) in forms.sorted(by: { $0.key < $1.key }) where ids.count > 1 {
        print("\(key): forms \(ids.sorted().joined(separator: ", "))")
        for session in Set(labelled.filter { screenKey($0.name) == key }.map(\.session)).sorted() {
            var gallery = FormPrintGallery()
            for (r, p) in zip(labelled, prints) where r.session != session && screenKey(r.name) == key { gallery.add(p, form: r.label!) }
            var tally: [String: Int] = [:], none = 0
            let mine = zip(labelled, prints).filter { $0.0.session == session && screenKey($0.0.name) == key }
            for (_, p) in mine {
                if let v = gallery.vote(p, among: Array(ids)) { tally[v.form, default: 0] += 1 } else { none += 1 }
            }
            let votes = tally.sorted { $0.value > $1.value }.map { "\($0.key) \($0.value)" }.joined(separator: ", ")
            print("  \(session) [\(mine.first?.0.label ?? "?")] \(mine.count) prints: \(votes.isEmpty ? "-" : votes); no call \(none)")
        }
    }
}

/// Only the screen names given (`--names a,b`): opponents.json labels aren't trustworthy for forms (a base
/// Palkia was saved as Origin), so the seed takes names whose labels were checked.
func write(_ out: String, _ all: [Row], names: Set<String>) throws {
    let byKey = Dictionary(grouping: all.filter { $0.label != nil }, by: { screenKey($0.name) })
    var gallery = FormPrintGallery()
    for (key, rs) in byKey where names.contains(key) {
        for r in rs { gallery.add(FormPrintGallery.decode(r.print)!, form: r.label!) }
    }
    let file = gallery.file(all: true)
    try JSONEncoder().encode(file).write(to: URL(fileURLWithPath: out))
    print("wrote \(out): " + file.forms.map { "\($0.key) \($0.value.count)" }.sorted().joined(separator: ", "))
}

switch args.first {
case "--export":
    var labels: [String: String] = [:], sessions: [String] = []
    var i = 2
    while i < args.count {
        if args[i] == "--box", i + 1 < args.count {
            let v = args[i + 1].split(separator: ",").compactMap { Double($0) }
            if v.count == 3 { boxOverride = (v[0], v[1], v[2]) }
            i += 2
        } else if args[i] == "--label", i + 1 < args.count {
            let parts = args[i + 1].split(separator: "=", maxSplits: 1).map(String.init)
            if parts.count == 2 { labels[parts[0]] = parts[1] }
            i += 2
        } else { sessions.append(args[i]); i += 1 }
    }
    try export(to: args[1], sessions: sessions, labels: labels)
case "--eval":
    func value(_ flag: String) -> Float? { args.firstIndex(of: flag).flatMap { args.indices.contains($0 + 1) ? Float(args[$0 + 1]) : nil } }
    accept = value("--accept"); margin = value("--margin")
    evaluate(rows(args.dropFirst().enumerated().filter { i, a in !a.hasPrefix("--") && !(i > 0 && args[i].hasPrefix("--")) }.map(\.element)))
case "--write":
    let names = args.firstIndex(of: "--names").map { Set(args[$0 + 1].split(separator: ",").map { screenKey(String($0)) }) } ?? []
    try write(args[1], rows(args.dropFirst(2).filter { !$0.hasPrefix("--") && !$0.contains(",") && args.firstIndex(of: $0) != args.firstIndex(of: "--names").map { $0 + 1 } }), names: names)
default: print("usage: formprints --export <out.jsonl> [--label s:Name=id]... <session>... | --eval <export>... | --write <gallery.json> <export>...")
}
