#if os(macOS)
import CoreGraphics
import DeviceControl
import Foundation
import ImageIO
import UniformTypeIdentifiers

actor Samples {
    var first: CGImage?
    var last: CGImage?
    var count = 0

    func add(_ image: CGImage) {
        if first == nil { first = image }
        last = image
        count += 1
    }

    func save(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for (name, image) in [("first", first), ("last", last)] {
            if let image, let destination = CGImageDestinationCreateWithURL(
                directory.appendingPathComponent("\(name).png") as CFURL, UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(destination, image, nil)
                guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }
}

@main struct DeviceProbe {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard args.count == 3 || args.count == 5, let seconds = Double(args[1]), seconds > 0, seconds <= 60 else {
            print("Usage: device-probe SERIAL SECONDS OUTPUT_DIRECTORY [TAP_X TAP_Y]")
            exit(1)
        }
        var point: CGPoint?
        if args.count == 5 {
            guard let x = Double(args[3]), let y = Double(args[4]), (0...1).contains(x), (0...1).contains(y) else {
                print("Tap coordinates must be fractions between 0 and 1."); exit(1)
            }
            point = CGPoint(x: x, y: y)
        }
        let device = ScrcpyDevice(serial: args[0])
        do {
            if point != nil { try await device.beginSession() }
            let frames = try await device.frames(framesPerSecond: 30)
            let samples = Samples()
            let started = ProcessInfo.processInfo.systemUptime
            let tapPoint = point
            let stop = Task {
                do {
                    if let tapPoint {
                        try await Task.sleep(for: .seconds(2))
                        let start = ProcessInfo.processInfo.systemUptime
                        try await device.tap(x: tapPoint.x, y: tapPoint.y)
                        print("Touch down/up sent in \(Int((ProcessInfo.processInfo.systemUptime - start) * 1000)) ms")
                        try await Task.sleep(for: .seconds(max(0, seconds - 2)))
                    } else {
                        try await Task.sleep(for: .seconds(seconds))
                    }
                } catch { print("Input error: \(error)") }
                await device.endSession()
                await device.stopFrames()
            }
            do {
                for try await image in frames { await samples.add(image) }
            } catch {
                stop.cancel()
                throw error
            }
            await stop.value
            let elapsed = ProcessInfo.processInfo.systemUptime - started
            let count = await samples.count
            let decoded = await device.decodedFrames
            let width = await samples.last?.width ?? 0, height = await samples.last?.height ?? 0
            try await samples.save(to: URL(fileURLWithPath: args[2]))
            print("\(args[0]): \(count) delivered, \(decoded) decoded, \(width)x\(height), \(String(format: "%.1f", Double(count) / elapsed)) fps over \(String(format: "%.2f", elapsed)) s")
        } catch {
            await device.endSession()
            await device.stopFrames()
            print("Capture failed: \(error)")
            exit(1)
        }
    }
}
#else
@main struct DeviceProbe {
    static func main() { print("device-probe requires macOS.") }
}
#endif
