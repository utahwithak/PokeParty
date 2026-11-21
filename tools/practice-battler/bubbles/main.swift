import Foundation
import ImageIO
import CoreGraphics
// usage: bubbles <session folder> [from to]
// Runs BubbleReader on the frames (all, or in the time range) and prints what it finds. With recorded mouse
// drags (a session played through Mirroring), scores the detections against the human's charge-up strokes:
// the share of bubbles found during a stroke that the stroke passes within 0.08 of the screen width in the
// next 0.6 s, against the same for random points (chance).
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let range = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[2])!...Double(CommandLine.arguments[3])! : nil
struct FrameEntry: Decodable { var i: Int; var t: Double; var file: String }
struct Click: Decodable { var t: Double; var kind: String; var x: Double; var y: Double }
let decoder = JSONDecoder()
let entries = try! String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8).split(separator: "\n")
    .compactMap { try? decoder.decode(FrameEntry.self, from: Data($0.utf8)) }
let clicks = ((try? String(contentsOf: folder.appending(path: "clicks.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
    .compactMap { try? decoder.decode(Click.self, from: Data($0.utf8)) }
let source = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json"))) as? [String: Any])?["source"] as? String
let cropper = ScreenCropper(style: source == "Device Hub" ? .deviceFrame : .uniformBezel)
func load(_ file: String) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(folder.appending(path: file) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
var rect: CGRect?, size = CGSize.zero
for e in stride(from: 0, to: entries.count, by: max(1, entries.count / 25)) {
    if let img = load(entries[e].file) { rect = cropper.screenRect(in: img) ?? rect; size = CGSize(width: img.width, height: img.height) }
}
guard let rect else { print("no screen found"); exit(1) }
// Strokes: down … up with at least 20 drag samples, moved onto the screen.
var strokes: [[(t: Double, x: Double, y: Double)]] = [], current: [(t: Double, x: Double, y: Double)]?
for c in clicks {
    let p = (t: c.t, x: (c.x * size.width - rect.minX) / rect.width, y: (c.y * size.height - rect.minY) / rect.height)
    if c.kind == "down" { current = [p] } else if current != nil {
        current!.append(p)
        if c.kind == "up" { if current!.count > 20 { strokes.append(current!) }; current = nil }
    }
}
var hits = 0, total = 0, chanceHits = 0
var history: [[Bubble]] = []
var rng = SystemRandomNumberGenerator()
func passes(_ stroke: [(t: Double, x: Double, y: Double)], _ x: Double, _ y: Double, from t: Double) -> Bool {
    stroke.contains { $0.t >= t && $0.t <= t + 0.6 && hypot($0.x - x, ($0.y - y) * rect.height / rect.width) <= 0.08 }
}
for e in entries {
    let inStroke = strokes.first { $0.first!.t <= e.t && $0.last!.t >= e.t }
    if let range { guard range.contains(e.t) else { continue } } else if inStroke == nil && !strokes.isEmpty { continue }
    guard let img = load(e.file), let crop = img.cropping(to: rect), let pb = BattleFrameReader.pixelBuffer(from: crop) else { continue }
    var found = BubbleReader.read(pb)
    // Blobs that don't move between frames (as `BubbleTracker` drops them).
    // Static: a blob within 0.025 of it in 3 of the last 5 frames (white patches on the Pokémon, arena lines).
    let raw = found
    if ProcessInfo.processInfo.environment["NO_STATIC"] == nil {
        found = found.filter { b in history.filter { frame in frame.contains { hypot($0.x - b.x, $0.y - b.y) < 0.025 } }.count < 3 }
    }
    history.append(raw)
    if history.count > 5 { history.removeFirst() }
    if range != nil || strokes.isEmpty {
        if !found.isEmpty { print(String(format: "%7.2f ", e.t) + found.map { String(format: "(%.2f,%.2f %.3f)", $0.x, $0.y, $0.size) }.joined(separator: " ")) }
    }
    if let stroke = inStroke {
        // Not the trail head / touch ring at the finger: where the stroke is now.
        let finger = stroke.min { abs($0.t - e.t) < abs($1.t - e.t) }!
        for b in found where hypot(b.x - finger.x, (b.y - finger.y) * rect.height / rect.width) > 0.12 {
            total += 1
            if passes(stroke, b.x, b.y, from: e.t) { hits += 1 }
            if passes(stroke, Double.random(in: 0.1...0.9, using: &rng), Double.random(in: 0.3...0.85, using: &rng), from: e.t) { chanceHits += 1 }
        }
    }
}
if !strokes.isEmpty {
    print("\(strokes.count) strokes; bubbles found during them: \(total); the stroke passes through \(hits) (\(total > 0 ? hits * 100 / total : 0)%), random points \(chanceHits) (\(total > 0 ? chanceHits * 100 / total : 0)%)")
}

// --strokes <out.jsonl>: each human charge-up stroke with the move it was for (our "… used <move>!" banner within
// 4 s of its end, matched to the game master's moves), whether EXCELLENT showed during it, and its path (seconds
// since the stroke began, screen fractions), appended as JSON lines.
if let flag = CommandLine.arguments.firstIndex(of: "--strokes"), flag + 1 < CommandLine.arguments.count {
    struct Saved: Decodable { var t: Double; var snapshot: BattleSnapshot? }
    let saved = ((try? String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
        .compactMap { try? decoder.decode(Saved.self, from: Data($0.utf8)) }
    let gm = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        .appending(path: "../../../PokeParty/Resources/seed_gamemaster.json")
    var typeOf: [String: (name: String, type: String)] = [:]
    if let json = try? JSONSerialization.jsonObject(with: Data(contentsOf: gm)) as? [String: Any], let moves = json["moves"] as? [[String: Any]] {
        for m in moves { if let n = m["name"] as? String, let ty = m["type"] as? String, (m["energy"] as? Int ?? 0) > 0 { typeOf[n.uppercased().filter { $0.isLetter }] = (n, ty) } }
    }
    let out = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
    if !FileManager.default.fileExists(atPath: out.path) { FileManager.default.createFile(atPath: out.path, contents: nil) }
    let handle = try! FileHandle(forWritingTo: out)
    handle.seekToEndOfFile()
    // Our "… used <move>!" banners (the first read of each), and the human's gesture before each: every click
    // event from the tap on a charged button (y ≥ 0.85 on the screen) that started it up to the banner.
    var banners: [(t: Double, move: (name: String, type: String))] = []
    for line in saved {
        for text in line.snapshot?.screenText ?? [] {
            guard let r = text.text.range(of: " used ", options: .caseInsensitive) else { continue }
            let key = String(text.text[r.upperBound...]).uppercased().filter { $0.isLetter }
            guard let move = typeOf[key] ?? typeOf.first(where: { FaintedMessage.editDistance($0.key, key) <= max(2, key.count / 5) })?.value,
                  banners.last.map({ line.t - $0.t > 5 }) ?? true else { continue }
            banners.append((line.t, move))
        }
    }
    let events = clicks.map { c in (t: c.t, kind: c.kind, x: (c.x * size.width - rect.minX) / rect.width, y: (c.y * size.height - rect.minY) / rect.height) }
    for banner in banners {
        // The gesture: strokes ending within 4 s before the banner and starting after the previous banner.
        let mine = strokes.filter { $0.last!.t <= banner.t + 0.3 && $0.last!.t >= banner.t - 4 }
        guard let first = mine.first?.first?.t else { continue }
        let begin = mine.map { $0.first!.t }.min() ?? first
        // The button tap that started it: the last down on the buttons' row before the gesture.
        guard let tap = events.last(where: { $0.kind == "down" && $0.t < begin && $0.t > begin - 3 && $0.y >= 0.85 }) else { continue }
        let gestureEnd = mine.map { $0.last!.t }.max()!
        var excellent = false
        for line in saved where line.t >= begin && line.t <= gestureEnd + 0.5 {
            if (line.snapshot?.screenText ?? []).contains(where: { $0.text.uppercased().hasPrefix("EXCELLENT") }) { excellent = true }
        }
        // [seconds since the tap, x, y, pen down (1) / up (0)]
        let points = events.filter { $0.t >= begin && $0.t <= gestureEnd }.map { e -> [Double] in
            [((e.t - tap.t) * 1000).rounded() / 1000, (e.x * 1000).rounded() / 1000, (e.y * 1000).rounded() / 1000, e.kind == "up" ? 0 : 1]
        }
        let record: [String: Any] = ["session": folder.lastPathComponent, "move": banner.move.name, "type": banner.move.type,
                                     "excellent": excellent, "start": begin - tap.t, "duration": gestureEnd - tap.t,
                                     "strokes": mine.count, "points": points]
        if let data = try? JSONSerialization.data(withJSONObject: record) { handle.write(data); handle.write(Data([0x0A])) }
    }
    try? handle.close()
}
