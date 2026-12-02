import BattleObservation
import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
// usage: buttons <session folder> [from to]
// Re-reads the charged-move buttons on every frame where readings.jsonl says the move names were showing
// (centres from the names), without the OCR pass. Prints per-frame fills, then a jitter score: within one
// showing of the buttons energy only steps up, so a frame far (> 0.06) from the median of the five around it is noise.
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let range = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[2])!...Double(CommandLine.arguments[3])! : nil
struct FrameEntry: Decodable { var i: Int; var t: Double; var file: String }
struct Saved: Decodable { var t: Double; var kind: String; var snapshot: BattleSnapshot?; var header: Bool? }
let decoder = JSONDecoder()
let entries = try! String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8).split(separator: "\n")
    .compactMap { try? decoder.decode(FrameEntry.self, from: Data($0.utf8)) }
let saved = try! String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8).split(separator: "\n")
    .compactMap { try? decoder.decode(Saved.self, from: Data($0.utf8)) }
// Move labels showing at each time (as the frame reader held them), and which frames had the header.
var labelsAt: [(t: Double, labels: [MoveLabel])] = []
var headerAt: Set<Double> = []
for line in saved {
    if let labels = line.snapshot?.chargedMoves { labelsAt.append((line.t, labels)) }
    if line.kind == "frame", line.header == true { headerAt.insert(line.t) }
}
let source = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json"))) as? [String: Any])?["source"] as? String
let cropper = ScreenCropper(style: source == "Device Hub" ? .deviceFrame : .uniformBezel)
func load(_ file: String) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(folder.appending(path: file) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
for e in stride(from: 0, to: entries.count, by: max(1, entries.count / 25)) { if let img = load(entries[e].file) { _ = cropper.screenRect(in: img) } }
var li = 0, labels: [MoveLabel] = [], shownAt = -1.0
var series: [Int: [Double]] = [:]
var outliers = 0, readings = 0, frames = 0
@MainActor
func score() {
    for values in series.values where values.count >= 5 {
        for i in 2..<(values.count - 2) {
            let around = values[(i - 2)...(i + 2)].sorted()[2]
            readings += 1
            if abs(values[i] - around) > 0.06 { outliers += 1 }
        }
    }
    series = [:]
}
for entry in entries {
    while li < labelsAt.count, labelsAt[li].t <= entry.t {
        labels = labelsAt[li].labels; li += 1
        if labels.isEmpty { score(); shownAt = -1 } else if shownAt < 0 { shownAt = entry.t }
    }
    guard !labels.isEmpty, headerAt.contains(entry.t), entry.t - shownAt >= 0.25 else { continue }
    if let range, !range.contains(entry.t) { continue }
    guard let img = load(entry.file), let pb = BattleFrameReader.pixelBuffer(from: cropper.crop(img)) else { continue }
    let buttons = ChargedButtonReader.read(pb, centres: labels.map { ($0.slot, $0.buttonX, $0.buttonY) })
    frames += 1
    for b in buttons { series[b.slot, default: []].append(b.ready ? 1 : b.fill) }
    if range != nil {
        print(String(format: "%7.2f ", entry.t) + buttons.map { String(format: "%d:%.2f%@", $0.slot, $0.fill, $0.ready ? "R" : " ") }.joined(separator: " "))
    }
}
score()
print(String(format: "%@: %d frames, %d of %d readings off their neighbours' median (%.1f%%)", folder.lastPathComponent, frames,
             outliers, readings, Double(outliers) / Double(max(readings, 1)) * 100))
