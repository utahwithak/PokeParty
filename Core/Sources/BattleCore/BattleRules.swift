/// Identifies the simulator contract used to generate new training artifacts.
public nonisolated enum BattleRules: Sendable {
    public static let version = "gbl-2026-turns-v2"
    public static let turnMilliseconds = 500
    public static let switchCooldownMilliseconds = 45_000
}
