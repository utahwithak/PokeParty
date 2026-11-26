import Foundation
import ImageIO
import CoreGraphics
import UniformTypeIdentifiers
// usage: view <frames dir> <mirror|hub> <out.jpg> <x0> <x1> <y0> <y1> <cols> <scaleWidth> <frame numbers...>
let a = CommandLine.arguments
let dir = a[1], style: ScreenCropper.Style = a[2] == "hub" ? .deviceFrame : .uniformBezel
let out = a[3]
let x0 = Double(a[4])!, x1 = Double(a[5])!, y0 = Double(a[6])!, y1 = Double(a[7])!
let cols = Int(a[8])!, tw = Int(a[9])!
let frames = a[10...].compactMap { Int($0) }
func load(_ i: Int) -> CGImage? {
    let url = URL(fileURLWithPath: String(format: "%@/%06d.jpg", dir, i))
    guard let s = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
let cropper = ScreenCropper(style: style)
// settle the cropper's votes on a spread of frames
for i in stride(from: 5, through: 900, by: 45) { if let img = load(i) { _ = cropper.screenRect(in: img) } }
let th = Int(Double(tw) * (y1 - y0) / (x1 - x0) * 0.46 / 0.46 * 1.0 * (2070.0/950.0) ) // placeholder, recomputed below
var tiles: [CGImage] = []
for i in frames {
    guard let img = load(i), let screen = cropper.crop(img) as CGImage? else { continue }
    let r = CGRect(x: Double(screen.width) * x0, y: Double(screen.height) * y0, width: Double(screen.width) * (x1 - x0), height: Double(screen.height) * (y1 - y0))
    if let c = screen.cropping(to: r) { tiles.append(c) }
}
guard let first = tiles.first else { print("no frames"); exit(1) }
let h = Int(Double(tw) * Double(first.height) / Double(first.width))
let rows = (tiles.count + cols - 1) / cols
let ctx = CGContext(data: nil, width: tw * cols, height: h * rows, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.setFillColor(CGColor(gray: 0.5, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: tw * cols, height: h * rows))
ctx.interpolationQuality = .high
for (n, t) in tiles.enumerated() {
    ctx.draw(t, in: CGRect(x: (n % cols) * tw, y: (rows - 1 - n / cols) * h, width: tw - 2, height: h - 2))
}
let dest = CGImageDestinationCreateWithURL(URL(fileURLWithPath: out) as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); CGImageDestinationFinalize(dest)
print("tiles \(tiles.count) of \(frames.count), each \(first.width)x\(first.height)")
