import Foundation
import Vision

// One process handles all frames. Paths arrive as JSON lines on stdin.
struct FrameInput: Decodable {
    let path: String
    let timestamp: Double
}

struct TextLine: Encodable {
    let text: String
    let confidence: Float
    let box: [Double]
}

struct FrameOutput: Encodable {
    let path: String
    let timestamp: Double
    let lines: [TextLine]
    let error: String?
}

let encoder = JSONEncoder()
encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
let language = CommandLine.arguments.dropFirst().first ?? "en-US"
while let line = readLine() {
    do {
        let input = try JSONDecoder().decode(FrameInput.self, from: Data(line.utf8))
        let output: FrameOutput = autoreleasepool {
            do {
                let request = VNRecognizeTextRequest()
                request.recognitionLevel = .accurate
                request.recognitionLanguages = [language]
                // Preserve species/move spellings rather than dictionary corrections.
                request.usesLanguageCorrection = false
                try VNImageRequestHandler(url: URL(fileURLWithPath: input.path)).perform([request])
                let lines = (request.results ?? []).compactMap { observation -> TextLine? in
                    guard let text = observation.topCandidates(1).first else { return nil }
                    let box = observation.boundingBox
                    return TextLine(text: text.string, confidence: text.confidence,
                        box: [box.minX, 1 - box.maxY, box.width, box.height])
                }.sorted {
                    abs($0.box[1] - $1.box[1]) > 0.01 ? $0.box[1] < $1.box[1] : $0.box[0] < $1.box[0]
                }
                return FrameOutput(path: input.path, timestamp: input.timestamp, lines: lines, error: nil)
            } catch {
                return FrameOutput(path: input.path, timestamp: input.timestamp, lines: [],
                    error: String(describing: error))
            }
        }
        let data = try encoder.encode(output)
        FileHandle.standardOutput.write(data)
        FileHandle.standardOutput.write(Data([10]))
    } catch {
        FileHandle.standardError.write(Data("OCR input failed: \(error)\n".utf8))
        exit(1)
    }
}
