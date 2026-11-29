/// Screen-compatible events for an external opponent tracker. These values
/// deliberately exclude energy, stats, fast-move identity and unrevealed moves.
public enum PublicBattleObservation: Equatable, Sendable {
    /// Both visible combatants at the beginning of a simulation segment.
    case field(clock: Int, species: [String])
    /// Fast-move play resumes or continues at this clock time.
    case running(clock: Int)
    /// A charge animation starts. The incoming move is still unknown.
    case chargeStarted(clock: Int, actor: Int)
    /// A resolved charge's banner, emitted after the shield decision and effects.
    case chargeResolved(clock: Int, actor: Int, move: String)
}
