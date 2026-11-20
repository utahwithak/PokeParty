import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
// usage: taps <session folder> [from to]
// Reads the touch rings on every frame (TouchRingReader), turns them into taps (TapDetector) and scores
// those against the recorded mouse clicks: a click is found when a tap starts within its time window
// and near its spot. With a time range, prints each frame's rings and the clicks in it.
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let range = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[2])!...Double(CommandLine.arguments[3])! : nil
struct FrameEntry: Decodable { var i: Int; var t: Double; var file: String }
struct Click: Decodable { var t: Double; var kind: String; var x: Double; var y: Double }
let decoder = JSONDecoder()
let entries = try! String(contentsOf: folder.appending(path: "frames.jsonl"), encoding: .utf8).split(separator: "\n")
    .compactMap { try? decoder.decode(FrameEntry.self, from: Data($0.utf8)) }
let clicks = ((try? String(contentsOf: folder.appending(path: "clicks.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
    .compactMap { try? decoder.decode(Click.self, from: Data($0.utf8)) }.filter { $0.kind == "down" }
let source = (try? JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "session.json"))) as? [String: Any])?["source"] as? String
let cropper = ScreenCropper(style: source == "Device Hub" ? .deviceFrame : .uniformBezel)
func load(_ file: String) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(folder.appending(path: file) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
var size = CGSize.zero, rect: CGRect?
for e in stride(from: 0, to: entries.count, by: max(1, entries.count / 25)) {
    if let img = load(entries[e].file) { size = CGSize(width: img.width, height: img.height); rect = cropper.screenRect(in: img) ?? rect }
}
let screen = rect ?? CGRect(origin: .zero, size: size)
// Clicks on the phone's screen.
let taps = clicks.map { c in (t: c.t, x: (c.x * size.width - screen.minX) / screen.width, y: (c.y * size.height - screen.minY) / screen.height) }
    .filter { (0...1).contains($0.x) && (0...1).contains($0.y) }

var detector = TapDetector()
var found: [TapDetector.Tap] = []
var frameTimes: [Double] = []
for entry in entries {
    if let range, !range.contains(entry.t) { continue }
    guard let img = load(entry.file), let pb = BattleFrameReader.pixelBuffer(from: img.cropping(to: screen) ?? img) else { continue }
    let rings = TouchRingReader.read(pb)
    frameTimes.append(entry.t)
    let new = detector.update(rings, at: entry.t)
    found += new
    if range != nil {
        let inFrame = taps.filter { $0.t > entry.t - 0.1 && $0.t <= entry.t }
        print(String(format: "%7.2f ", entry.t) + rings.map { String(format: "(%.2f,%.2f r%.3f)", $0.x, $0.y, $0.radius) }.joined(separator: " ")
              + (new.isEmpty ? "" : "  TAP " + new.map { String(format: "(%.2f,%.2f)", $0.x, $0.y) }.joined(separator: " "))
              + (inFrame.isEmpty ? "" : "   click " + inFrame.map { String(format: "%.2f (%.2f,%.2f)", $0.t, $0.x, $0.y) }.joined(separator: " ")))
    }
}
// Score: each click matched to the first unused tap within 0.15 s of it (taps are timed back by the ring's delay), near it.
guard let first = frameTimes.first, let last = frameTimes.last else { exit(0) }
let scored = taps.filter { $0.t >= first && $0.t <= last }
var used = Set<Int>()
var delays: [Double] = [], misses = 0
for click in scored {
    if let j = found.indices.first(where: { !used.contains($0) && found[$0].t >= click.t - 0.15 && found[$0].t <= click.t + 0.15
                                           && abs(found[$0].x - click.x) < 0.08 && abs(found[$0].y - click.y) < 0.06 }) {
        used.insert(j); delays.append(found[j].t - click.t)
    } else { misses += 1 }
}
delays.sort()
if ProcessInfo.processInfo.environment["FP"] != nil {
    for (j, tap) in found.enumerated() where !used.contains(j) { print(String(format: "FP %7.2f (%.2f,%.2f)", tap.t, tap.x, tap.y)) }
}
print(String(format: "%@: %d clicks, %d found (%.0f%%), %d taps detected, %d with no click (%.0f%%), median delay %.2fs",
             folder.lastPathComponent, scored.count, scored.count - misses, Double(scored.count - misses) / Double(max(scored.count, 1)) * 100,
             found.count, found.count - used.count, Double(found.count - used.count) / Double(max(found.count, 1)) * 100,
             delays.isEmpty ? 0 : delays[delays.count / 2]))
