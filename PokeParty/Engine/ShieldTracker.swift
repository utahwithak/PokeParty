//
//  ShieldTracker.swift
//  PokeParty
//
//  The practice battler's shield state (docs/PLAN_practice_battler.md): when
//  the game is asking whether to shield, how many shields each side has, and
//  what happened to each charged move the opponent threw at us.
//
//  An opponent's throw shows "Attack incoming!" at the top, then ~1.5 s later
//  the offer ("Use a Protect Shield?", the shield icon, "NOT NOW") for as long
//  as their minigame runs; with no shields left the game says "No Protect
//  Shields remaining!" instead. A shield used shows "BLOCKED!" ~1.2 s after the
//  tap and the header count drops — that drop, not the label (which also
//  shows for the opponent's shields), says it was ours.
//
//  Deciding is left to the caller (`ShieldPolicyNet` needs the battle state);
//  this says when to decide, where to tap, and checks it worked.
//

import BattleObservation
import Foundation

nonisolated struct ShieldTracker: Sendable {
    /// One charged move the opponent threw at us.
    struct Throw: Equatable, Sendable {
        /// The "Attack incoming!" banner, or the offer when the banner was missed.
        var start: TimeInterval
        /// When the offer (or "no shields") showed.
        var offerAt: TimeInterval?
        var noneLeft = false
        /// Our shields when it started.
        var shieldsBefore: Int?
        /// A tap on the shield icon / "NOT NOW" (ours or a recorded click).
        var shieldTapAt: TimeInterval?
        var notNowAt: TimeInterval?
        /// When our shield count dropped for it (nil: it wasn't shielded).
        var shieldedAt: TimeInterval?
        /// The prompt has gone and the count had its chance to drop.
        var settled = false

        var shielded: Bool { shieldedAt != nil }
    }

    /// Once the header is back after the prompt, how long a shield-count drop still counts for it. The
    /// header is hidden through the opponent's minigame and the move's animation (up to ~5 s), and
    /// "BLOCKED!" and the count drop only come after that: 1.5–9 s after the tap.
    static let settleTime: TimeInterval = 3
    /// Settle anyway when the header hasn't come back for this long after the prompt.
    static let headerTimeout: TimeInterval = 15
    /// An offer with no prompt read for this long is over, even if the "gone" pass was missed.
    static let staleAfter: TimeInterval = 12
    /// The offer follows the banner by ~1.3 s; one this soon after a banner with no offer yet is the same throw.
    static let bannerToOffer: TimeInterval = 4

    private(set) var prompt: ShieldPrompt?
    private(set) var myShields: Int?
    private(set) var opponentShields: Int?
    /// This battle's throws at us, oldest first.
    private(set) var throwsAtUs: [Throw] = []
    /// Shield-count drops that no prompt explains (a missed prompt, or a misread count).
    private(set) var unexplainedDrops: [TimeInterval] = []
    /// When the opponent's count dropped (they shielded one of ours).
    private(set) var opponentShieldsUsed: [TimeInterval] = []
    private(set) var notes: [String] = []

    private var promptGoneAt: TimeInterval?
    /// The first header reading after the prompt went.
    private var headerBackAt: TimeInterval?

    init() {}

    // MARK: - Reading

    /// The offer is up and nothing has been tapped for it yet: decide now.
    var awaitingDecision: Bool {
        guard prompt == .offer, let last = throwsAtUs.last else { return false }
        return last.shieldTapAt == nil && last.notNowAt == nil
    }

    /// Where to tap for `shield` (fractions of the screen).
    static func tapTarget(shield: Bool) -> (x: Double, y: Double) {
        shield ? ShieldPromptText.shieldButton : ShieldPromptText.notNowButton
    }

    mutating func takeNotes() -> [String] {
        defer { notes = [] }
        return notes
    }

    // MARK: - Input

    /// Only while the offer is up: taps during the banner are fast moves landing where the icon will be.
    mutating func noteShieldTap(at t: TimeInterval) {
        guard prompt == .offer, let index = throwsAtUs.indices.last, throwsAtUs[index].shieldTapAt == nil else { return }
        throwsAtUs[index].shieldTapAt = t
    }

    mutating func noteNotNow(at t: TimeInterval) {
        guard prompt == .offer, let index = throwsAtUs.indices.last, throwsAtUs[index].notNowAt == nil else { return }
        throwsAtUs[index].notNowAt = t
    }

    /// Clears the battle; call when a new one starts.
    mutating func reset() {
        self = ShieldTracker()
    }

    mutating func apply(_ s: BattleSnapshot, at t: TimeInterval) {
        if s.battleStarted == true { reset() }
        if let shown = s.shieldPrompt { show(shown, at: t) }
        if s.shieldPromptShowing == false, prompt != nil { promptGone(at: t) }
        // An offer whose "gone" pass never came.
        if prompt != nil, let last = throwsAtUs.last, t - (last.offerAt ?? last.start) > Self.staleAfter { promptGone(at: t) }
        if promptGoneAt != nil, headerBackAt == nil, s.myShields != nil { headerBackAt = t }

        if let mine = s.myShields {
            if let old = myShields, mine < old { ownShieldUsed(at: t) }
            myShields = mine
        }
        if let theirs = s.opponentShields {
            if let old = opponentShields, theirs < old {
                opponentShieldsUsed.append(t)
                note("opponent shielded (\(theirs) left)")
            }
            opponentShields = theirs
        }

        // Settle the last throw once the prompt has been gone long enough for the count to drop.
        if let gone = promptGoneAt,
           headerBackAt.map({ t - $0 >= Self.settleTime }) ?? (t - gone >= Self.headerTimeout),
           let index = throwsAtUs.indices.last, !throwsAtUs[index].settled {
            throwsAtUs[index].settled = true
            promptGoneAt = nil
            headerBackAt = nil
            note(throwsAtUs[index].shielded ? "shielded" : "took the hit")
        }
    }

    // MARK: - Private

    private mutating func promptGone(at t: TimeInterval) {
        prompt = nil
        promptGoneAt = t
        headerBackAt = nil
    }

    private mutating func show(_ shown: ShieldPrompt, at t: TimeInterval) {
        let previous = prompt
        prompt = shown
        promptGoneAt = nil
        headerBackAt = nil
        // The same throw moving on from the banner to the offer (the banner often goes a moment
        // before the offer shows), or the offer read again.
        if let index = throwsAtUs.indices.last, !throwsAtUs[index].settled,
           previous != nil || (throwsAtUs[index].offerAt == nil && t - throwsAtUs[index].start < Self.bannerToOffer) {
            if shown != .incoming, throwsAtUs[index].offerAt == nil {
                throwsAtUs[index].offerAt = t
                throwsAtUs[index].noneLeft = shown == .noneLeft
                note(shown == .noneLeft ? "no shields left" : String(format: "shield offer (%.1fs after the banner)", t - throwsAtUs[index].start))
            }
            return
        }
        // A new throw. Settle an older one that never got its "gone" pass.
        if let index = throwsAtUs.indices.last, !throwsAtUs[index].settled { throwsAtUs[index].settled = true }
        var new = Throw(start: t, shieldsBefore: myShields)
        if shown != .incoming {
            new.offerAt = t
            new.noneLeft = shown == .noneLeft
        }
        throwsAtUs.append(new)
        note(shown == .incoming ? "attack incoming" : shown == .noneLeft ? "attack incoming, no shields left" : "shield offer")
    }

    private mutating func ownShieldUsed(at t: TimeInterval) {
        if let index = throwsAtUs.indices.last, throwsAtUs[index].shieldedAt == nil, !throwsAtUs[index].settled {
            throwsAtUs[index].shieldedAt = t
        } else {
            unexplainedDrops.append(t)
            note("our shield count dropped with no prompt seen")
        }
    }

    private mutating func note(_ text: String) { notes.append(text) }
}
