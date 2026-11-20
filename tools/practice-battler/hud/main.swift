import Foundation
import ImageIO
import CoreGraphics
import CoreVideo
// usage: hud <frames dir> <mirror|hub> <frame numbers...>
let a = CommandLine.arguments
let dir = a[1], style: ScreenCropper.Style = a[2] == "hub" ? .deviceFrame : .uniformBezel
func load(_ i: Int) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(URL(fileURLWithPath: String(format: "%@/%06d.jpg", dir, i)) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
let cropper = ScreenCropper(style: style)
for i in stride(from: 5, through: 900, by: 45) { if let img = load(i) { _ = cropper.screenRect(in: img) } }
for n in a[3...].compactMap({ Int($0) }) {
    guard let img = load(n), let pb = BattleFrameReader.pixelBuffer(from: cropper.crop(img)) else { continue }
    let bars = HPBarReader.read(pb).map { String(format: "(%.2f,%.2f:%.2f)", $0.x, $0.y, $0.fill) }.joined(separator: " ")
    let btn = ChargedButtonReader.read(pb).map { String(format: "b%d:%.2f%@", $0.slot, $0.fill, $0.ready ? "R" : "") }.joined(separator: " ")
    let cards = SwitchCardReader.read(pb).map { String(format: "c%d:hp%.2f/lit%.2f", $0.slot, $0.hp, $0.lit) }.joined(separator: " ")
    print("frame \(n): bars [\(bars)]  buttons [\(btn)]  cards [\(cards)]")
}
