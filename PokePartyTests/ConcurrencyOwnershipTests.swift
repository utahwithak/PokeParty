import Testing
@testable import PokeParty

struct ConcurrencyOwnershipTests {
    @Test func `Gallery sessions keep their own learning and merge idempotently`() async {
        let seed = FormPrintGallery(prints: ["seed": [[0, 0]]])
        let sessions = await withTaskGroup(of: FormPrintGallery.self) { group in
            for index in 1...8 {
                group.addTask {
                    var session = seed.sessionSnapshot()
                    session.add([Float(index), 0], form: "learned")
                    return session
                }
            }
            var results: [FormPrintGallery] = []
            for await session in group { results.append(session) }
            return results
        }
        #expect(seed.count("learned") == 0)
        #expect(sessions.allSatisfy { $0.count("learned") == 1 })
        var merged = seed
        for session in sessions { merged.mergeLearning(from: session) }
        for session in sessions { merged.mergeLearning(from: session) }
        #expect(merged.count("learned") == 8)
        #expect(merged.count("seed") == 1)
        #expect(merged.file(all: false).forms["seed"] == nil)
        #expect(merged.sessionSnapshot().file(all: false).forms.isEmpty)
        #expect(merged.sessionSnapshot().count("learned") == 8)
    }

    @Test func `Gallery thresholds are per session`() {
        let prints: [String: [[Float]]] = ["near": [[0, 0]], "far": [[1, 0]]]
        let permissive = FormPrintGallery(prints: prints, acceptDistance: 0.6, margin: 0.85)
        let strict = FormPrintGallery(prints: prints, acceptDistance: 0.1, margin: 0.85)
        #expect(permissive.vote([0.2, 0], among: ["near", "far"])?.form == "near")
        #expect(strict.vote([0.2, 0], among: ["near", "far"]) == nil)
    }
}
