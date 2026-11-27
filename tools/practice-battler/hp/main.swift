import BattleObservation
import BattleTracking
import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
// usage: hp <session folder> [from to]
// Re-reads the HP bars on every battle frame (no OCR), runs HPTracker, and per opponent stint (opponent names
// from readings.jsonl) lists the drops on each side and how well the gaps between drops on our bar (their fast
// moves) fit a single fast-move duration: the share of gaps within 0.15 s of a multiple of the best 0.5 s step.
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let range = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[2])!...Double(CommandLine.arguments[3])! : nil
struct FrameEntry: Decodable { var i: Int; var t: Double; var file: String }
struct Saved: Decodable { var i: Int; var t: Double; var kind: String; var header: Bool?; var name: String?; var snapshot: BattleSnapshot? }
let decoder = JSONDecoder()
let entries = try! String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8).split(separator: "\n")
    .compactMap { try? decoder.decode(FrameEntry.self, from: Data($0.utf8)) }
let saved = try! String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8).split(separator: "\n")
    .compactMap { try? decoder.decode(Saved.self, from: Data($0.utf8)) }
let source = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json"))) as? [String: Any])?["source"] as? String
let cropper = ScreenCropper(style: source == "Device Hub" ? .deviceFrame : .uniformBezel)
func load(_ file: String) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(folder.appending(path: file) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
var rect: CGRect?
for e in stride(from: 0, to: entries.count, by: max(1, entries.count / 25)) { if let img = load(entries[e].file) { rect = cropper.screenRect(in: img) ?? rect } }
let files = Dictionary(entries.map { ($0.i, $0.file) }, uniquingKeysWith: { a, _ in a })

struct Stint { var name: String; var start: Double; var end: Double; var myDrops: [HPTracker.Drop] = []; var theirDrops: [HPTracker.Drop] = [] }
var stints: [Stint] = []
var tracker = HPTracker()
var lastMine = 0, lastTheirs = 0
var myName: String?
var battleFrames = 0, seenMine = 0, seenTheirs = 0, buttonsShowing = false
for line in saved {
    if line.kind == "opponent", let name = line.name, stints.last?.name != name {
        if var last = stints.popLast() { last.end = line.t; stints.append(last) }
        stints.append(Stint(name: name, start: line.t, end: line.t))
        tracker.reset(.theirs); lastTheirs = 0
    }
    if let moves = line.snapshot?.chargedMoves { buttonsShowing = !moves.isEmpty }
    if let name = line.snapshot?.myName, name != myName {
        if myName != nil { tracker.reset(.mine); lastMine = 0 }
        myName = name
    }
    guard line.kind == "frame", line.header == true, let file = files[line.i], let img = load(file),
          let pb = BattleFrameReader.pixelBuffer(from: rect.flatMap { img.cropping(to: $0) } ?? img) else { continue }
    let bars = HPBarReader.read(pb)
    if buttonsShowing {
        battleFrames += 1
        if bars.contains(where: { HPTracker.myBarX.contains($0.x) }) { seenMine += 1 }
        else if ProcessInfo.processInfo.environment["MISSES"] != nil { print("miss ours frame \(line.i) t \(line.t)") }
        if bars.contains(where: { HPTracker.theirBarX.contains($0.x) }) { seenTheirs += 1 }
        else if ProcessInfo.processInfo.environment["MISSES"] != nil { print("miss theirs frame \(line.i) t \(line.t)") }
    }
    tracker.apply(bars, at: line.t)
    if let range, range.contains(line.t) {
        print(String(format: "%7.2f ", line.t) + bars.map { String(format: "(%.2f,%.2f:%.3f)", $0.x, $0.y, $0.fill) }.joined(separator: " ")
              + String(format: "  levels me %.3f them %.3f", tracker.mine.level ?? -1, tracker.theirs.level ?? -1))
    }
    if var last = stints.popLast() {
        last.end = line.t
        last.myDrops += tracker.mine.drops.dropFirst(lastMine); lastMine = tracker.mine.drops.count
        last.theirDrops += tracker.theirs.drops.dropFirst(lastTheirs); lastTheirs = tracker.theirs.drops.count
        stints.append(last)
    }
}
func fit(_ drops: [HPTracker.Drop]) -> String {
    // Gaps between drops seen with the bar visible throughout (no gap over 3 s: a charged move or switch in between).
    let gaps = zip(drops, drops.dropFirst()).map { $1.t - $0.t }.filter { $0 > 0.25 && $0 < 3.2 }
    guard gaps.count >= 3 else { return "\(gaps.count) gaps" }
    var best = (step: 0.0, share: 0.0)
    for step in [0.5, 1.0, 1.5, 2.0, 2.5] {
        let ok = gaps.filter { g in let k = (g / step).rounded(); return k >= 1 && abs(g - k * step) <= 0.15 }.count
        let share = Double(ok) / Double(gaps.count)
        // Prefer the longest step that fits as well (every gap fits 0.5).
        if share >= best.share - 0.05 { best = (step, share) }
    }
    let amounts = drops.map(\.amount).sorted()
    return String(format: "%d gaps fit %.1fs: %.0f%%; drop median %.3f; gaps %@", gaps.count, best.step, best.share * 100,
                  amounts[amounts.count / 2], gaps.prefix(12).map { String(format: "%.2f", $0) }.joined(separator: " "))
}
for s in stints where s.end - s.start > 3 {
    print(String(format: "%7.1f–%5.1fs vs %@", s.start, s.end, s.name))
    print("   on us (their fast moves): " + fit(s.myDrops))
    print("   on them (ours):           " + fit(s.theirDrops))
}
print(String(format: "bars found on %d frames with the move buttons up (normal view): ours %.0f%%, theirs %.0f%%", battleFrames,
             Double(seenMine) / Double(max(battleFrames, 1)) * 100, Double(seenTheirs) / Double(max(battleFrames, 1)) * 100))
