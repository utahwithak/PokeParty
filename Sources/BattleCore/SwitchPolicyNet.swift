//
//  SwitchPolicyNet.swift
//  PokeParty
//
//  RL milestone 2: inference for the learned 3v3 switch policy. A tiny MLP
//  (features → 64 → 64 → 3 action logits) trained by rl/train_switch.py against
//  rollout-search labels, exported as raw weights JSON (same hand-rolled
//  forward-pass approach as ShieldPolicyNet).
//
//  Actions are canonical: 0 = stay, 1 = first alive backup, 2 = second.
//  Illegal actions (per SwitchObservation.legalActions) are masked out.
//
//  Attach via `ThreeVThreeBattle.switchDecisionHook`:
//
//      battle.switchDecisionHook = { ctx in net.decide(ctx) }
//

import Foundation

public nonisolated struct SwitchPolicyNet: Sendable {
    private let mlp: PolicyMLP
    /// How much higher (in logits) another action must score than the heuristic's suggestion to overrule it
    /// (`SwitchContext.suggestion`); 0 = plain argmax. Tuned on held-out battles and stored in the weights file
    /// ("overrideMargin").
    public let overrideMargin: Double

    public typealias LoadError = PolicyMLP.LoadError

    public init(contentsOf url: URL) throws {
        mlp = try PolicyMLP(contentsOf: url, expectedFeatures: SwitchObservation.featureNames)
        let json = (try? JSONSerialization.jsonObject(with: Data(contentsOf: url))) as? [String: Any]
        overrideMargin = json?["overrideMargin"] as? Double ?? 0
    }

    /// Raw action logits for one observation.
    public func logits(_ x: [Double]) -> [Double] { mlp.forward(x) }

    /// The policy's decision: highest-logit legal action for this context.
    public func decide(_ ctx: SwitchContext) -> SwitchDecision {
        let legal = SwitchObservation.legalActions(ctx)
        guard legal.count > 1 else {
            return legal.first.map { SwitchObservation.decision(for: $0, ctx) } ?? .heuristic
        }
        let z = logits(SwitchObservation.capture(ctx))
        // The net only scores stay + two backups; a larger team (e.g. a tracker that saw 4 opposing
        // species) would otherwise index past the logits. Unscorable backups are left out.
        let scorable = legal.filter { $0 < z.count }
        guard var best = scorable.first else { return .heuristic }
        for a in scorable where z[a] > z[best] { best = a }
        // Keep the heuristic's choice unless the net clearly prefers another.
        if overrideMargin > 0, let choice = ctx.suggestion {
            let suggested = choice.map { t in SwitchObservation.backups(ctx).firstIndex(of: t).map { $0 + 1 } } ?? 0
            if let suggested, scorable.contains(suggested), z[best] - z[suggested] < overrideMargin { best = suggested }
        }
        return SwitchObservation.decision(for: best, ctx)
    }
}

nonisolated extension SwitchPolicyNet {
    /// The policy weights owned by BattleCore, available to app and CLI clients.
    /// Nil if the resource is missing or fails feature/schema validation.
    public static let bundled: SwitchPolicyNet? = {
        guard let url = Bundle.module.url(forResource: "switch_policy", withExtension: "json")
        else { return nil }
        return try? SwitchPolicyNet(contentsOf: url)
    }()
}
