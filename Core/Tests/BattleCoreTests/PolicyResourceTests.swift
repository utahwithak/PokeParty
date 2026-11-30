import BattleCore
import Testing

struct PolicyResourceTests {
    // These tests run in the package test executable, with no app bundle.
    // Requiring valid weights also catches feature-schema drift at extraction.
    @Test func shieldWeightsLoadWithoutTheApp() throws {
        let net = try #require(ShieldPolicyNet.bundled)
        let features = [Double](repeating: 0, count: ShieldObservation.featureCount)
        #expect(net.logit(features).isFinite)
    }

    @Test func switchWeightsLoadWithoutTheApp() throws {
        let net = try #require(SwitchPolicyNet.bundled)
        let features = [Double](repeating: 0, count: SwitchObservation.featureNames.count)
        let logits = net.logits(features)
        #expect(logits.count == 3)
        #expect(logits.allSatisfy { $0.isFinite })
    }

    @Test func farmWeightsLoadWithoutTheApp() throws {
        let net = try #require(FarmPolicyNet.bundled)
        let features = [Double](repeating: 0, count: FarmObservation.featureNames.count)
        let logits = net.logits(features)
        #expect(logits.count == 2)
        #expect(logits.allSatisfy { $0.isFinite })
    }
}
