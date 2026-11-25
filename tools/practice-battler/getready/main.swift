// usage: getready <session folder> [from to]
// Runs GetReadyReader (the banner-only fast OCR the driver uses while a throw waits) on every frame and prints
// the frames it fires on, against the full OCR's "Get Ready!" lines in readings.jsonl, with the time per frame.
import Foundation
import ImageIO
import CoreGraphics
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
let range = CommandLine.arguments.count > 3 ? Double(CommandLine.arguments[2])!...Double(CommandLine.arguments[3])! : nil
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
var full: [Double] = []
for line in ((try? String(contentsOf: folder.appending(path: "readings.jsonl"), encoding: .utf8)) ?? "").split(separator: "\n")
where line.contains("Get Ready") || line.contains("GET READY") {
    if let j = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any], let t = j["t"] as? Double { full.append(t) }
}
let reader = GetReadyReader()
var fired: [Double] = [], spent = 0.0, n = 0
for e in entries {
    if let range { guard range.contains(e.t) else { continue } }
    guard let img = load(e.file) else { continue }
    let cropped = cropper.screenRect(in: img).flatMap { img.cropping(to: $0) } ?? img
    guard let pb = BattleFrameReader.pixelBuffer(from: cropped) else { continue }
    let start = Date()
    let hit = reader.read(pb)
    spent += Date().timeIntervalSince(start); n += 1
    if hit { fired.append(e.t) }
}
func groups(_ ts: [Double]) -> [Double] { ts.reduce(into: [Double]()) { g, t in if g.last.map({ t - $0 > 3 }) ?? true { g.append(t) } } }
print("fast reader fires (first of each showing):", groups(fired).map { String(format: "%.2f", $0) }.joined(separator: " "))
print("full OCR read      (first of each showing):", groups(full).map { String(format: "%.2f", $0) }.joined(separator: " "))
print("frames fired \(fired.count) of \(n); \(String(format: "%.1f", spent / Double(max(n, 1)) * 1000)) ms/frame")
