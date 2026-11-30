import Foundation

/// Shared matching for OCR text, independent of frame readers and trackers.
public nonisolated enum ObservationTextMatching {
    public static func moveKey(_ name: String) -> String {
        name.uppercased().filter { $0.isLetter && $0.isASCII }
    }

    public static func sameMove(_ a: String, _ b: String) -> Bool {
        let a = moveKey(a), b = moveKey(b)
        return a == b || editDistance(a, b) <= max(a.count, b.count) / 4
    }

    public static func editDistance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        guard !a.isEmpty else { return b.count }
        guard !b.isEmpty else { return a.count }
        var previous = Array(0...b.count)
        for i in 1...a.count {
            var current = [i] + Array(repeating: 0, count: b.count)
            for j in 1...b.count {
                current[j] = min(previous[j] + 1, current[j - 1] + 1, previous[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            previous = current
        }
        return previous[b.count]
    }
}
