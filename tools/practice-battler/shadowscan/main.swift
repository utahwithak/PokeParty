// usage: shadowscan <session folder> --sample <frame> <x0> <x1> <y0> <y1>
//        shadowscan <session folder> [--debug]
// Shadow Pokémon burn with dark violet flames. --sample prints a hue/value histogram of a region of one frame (screen
// fractions), for picking thresholds. Otherwise scores every frame for flame pixels around the opponent's HP bar
// (`ShadowFlameReader`) and prints the median score per opponent stint, by the names the opponent panel read.
import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
struct FrameEntry: Decodable { var i: Int; var t: Double; var file: String }
let decoder = JSONDecoder()
let entries = try! String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8).split(separator: "\n")
    .compactMap { try? decoder.decode(FrameEntry.self, from: Data($0.utf8)) }
let source = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json"))) as? [String: Any])?["source"] as? String
let cropper = ScreenCropper(style: source == "Device Hub" ? .deviceFrame : .uniformBezel)
func load(_ file: String) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(folder.appending(path: file) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
var rect: CGRect?
for e in stride(from: 0, to: entries.count, by: max(1, entries.count / 25)) {
    if let img = load(entries[e].file) { rect = cropper.screenRect(in: img) ?? rect }
}
guard let rect else { print("no screen found"); exit(1) }
func buffer(_ e: FrameEntry) -> CVPixelBuffer? {
    guard let img = load(e.file), let crop = img.cropping(to: rect) else { return nil }
    return BattleFrameReader.pixelBuffer(from: crop)
}
let args = CommandLine.arguments
if let i = args.firstIndex(of: "--sample"), let n = Int(args[i + 1]), let e = entries.first(where: { $0.i == n }), let pb = buffer(e) {
    let x0 = Double(args[i + 2])!, x1 = Double(args[i + 3])!, y0 = Double(args[i + 4])!, y1 = Double(args[i + 5])!
    var hist: [String: Int] = [:]
    ShadowFlameReader.forEachPixel(pb, x: x0...x1, y: y0...y1) { h, s, v in
        guard s > 0.25 else { return }
        hist["h\(Int(h / 20) * 20) v\(Int(v * 5) * 20)", default: 0] += 1
    }
    for (k, c) in hist.sorted(by: { $0.value > $1.value }).prefix(25) { print(k, c) }
    exit(0)
}
// Opponent stints and their bar from readings.jsonl.
struct Stint { var name: String; var from: Double; var to: Double; var scores: [Double] = [] }
var stints: [Stint] = [], bars: [Double: (x: Double, y: Double)] = [:]
for line in ((try? String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n") {
    guard let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let t = j["t"] as? Double else { continue }
    if j["kind"] as? String == "opponent", let name = j["name"] as? String {
        if stints.last?.name != name { stints.append(Stint(name: name, from: t, to: t)) }
    }
    if let s = j["snapshot"] as? [String: Any] {
        if let n = s["opponentName"] as? String, stints.last?.name != n { stints.append(Stint(name: n, from: t, to: t)) }
        stints.indices.last.map { stints[$0].to = t }
        // Theirs is the bar right of the middle (ours sits at the left).
        if let b = (s["hpBars"] as? [[String: Any]])?.first(where: { ($0["x"] as? Double ?? 0) > 0.35 }),
           let x = b["x"] as? Double, let y = b["y"] as? Double { bars[t] = (x, y) }
    }
}
let debug = args.contains("--debug")
for e in entries {
    guard let bar = bars.min(by: { abs($0.key - e.t) < abs($1.key - e.t) }), abs(bar.key - e.t) < 0.06,
          let k = stints.lastIndex(where: { $0.from <= e.t }), let pb = buffer(e) else { continue }
    let score = ShadowFlameReader.score(pb, barX: bar.value.x, barY: bar.value.y)
    stints[k].scores.append(score)
    if debug { print(String(format: "%7.2f %@ %.4f", e.t, stints[k].name, score)) }
}
for s in stints where !s.scores.isEmpty {
    let sorted = s.scores.sorted()
    print(String(format: "%-28@ %6.1f–%6.1f s  frames %3d  median %.4f  p80 %.4f", s.name as NSString, s.from, s.to, sorted.count,
                 sorted[sorted.count / 2], sorted[sorted.count * 4 / 5]))
}
