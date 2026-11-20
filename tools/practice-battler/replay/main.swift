import Foundation
let folder = URL(fileURLWithPath: CommandLine.arguments[1])
do {
    let summary = try BattleReplay.run(folder) { _ in }
    print(summary.text)
} catch { print("error: \(error)") }
