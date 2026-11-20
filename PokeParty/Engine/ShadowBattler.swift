//
//  ShadowBattler.swift
//  PokeParty
//
//  Phase 4 of the practice battler (docs/PLAN_practice_battler.md): reads the
//  battle through the switch, shield and energy trackers, decides what it would
//  do at each choice the game offers, and logs that beside what the human did
//  (from their clicks). No input is sent; the same code runs live and over a
//  recording, so a policy change can be scored offline first.
//
//  Decisions are the plan's "dumb bot" for now, which needs no team or matchup
//  knowledge: throw the cheapest ready move the moment it's ready, shield while
//  shields last, and take the first option after a faint. Smarter calls
//  (`ShieldPolicyNet`, `BattleCoach`) plug into `decide…` later.
//
//  Foundation only; times are seconds on any steady clock, clicks are fractions
//  of the phone's screen (top-left origin).
//

import Foundation

nonisolated struct ShadowBattler: Sendable {
    /// One choice the game offered, what we'd have done, and what the human did.
    struct Call: Equatable, Sendable {
        enum Kind: String, Sendable { case charge, shield, forcedSwitch }
        var kind: Kind
        /// When the choice came up (a move turned ready, the shield offer, the prompt).
        var t: TimeInterval
        var intended: String
        /// What the human did, once it's known; nil while open.
        var human: String?
        /// When the human acted (a tap); nil for "did nothing".
        var humanAt: TimeInterval?
        var agrees: Bool?

        var line: String {
            let delay = humanAt.map { String(format: " +%.2fs", $0 - t) } ?? ""
            let verdict = agrees.map { $0 ? "agree" : "DIFFER" } ?? "open"
            return String(format: "%7.2fs ", t) + "\(kind.rawValue): would \(intended); you \(human ?? "…")\(delay) · \(verdict)"
        }
    }

    var switches = SwitchTracker()
    var shields = ShieldTracker()
    var energy: EnergyTracker
    /// What we'd do right now, for display ("Throw PSYSHOCK", "Shield", …); nil: just fast moves.
    private(set) var intent: String?
    /// Every call so far, oldest first.
    private(set) var calls: [Call] = []

    /// The open charge call's slot, so the human's tap can be matched to it.
    private var chargeCall: (index: Int, slot: Int)?
    /// A move thrown in this showing of the buttons: no new charge call until they hide, and its
    /// cost comes off the energy then (the buttons still read full until they go).
    private var thrownSlot: Int?
    private var shieldCall: Int?
    private var switchCall: Int?

    init(costs: [String: Int] = [:]) {
        energy = EnergyTracker(costs: costs)
    }

    // MARK: - Decisions

    /// The move we'd throw now: the cheapest of the ready ones (the cost decides; the left one when unknown).
    func decideThrow() -> EnergyTracker.Move? {
        energy.moves.filter { energy.isReady($0.slot) }.min { ($0.cost ?? 0, $0.slot) < ($1.cost ?? 0, $1.slot) }
    }

    func decideShield() -> Bool {
        (shields.myShields ?? 0) > 0
    }

    func decidePick(_ prompt: SwitchPrompt) -> SwitchOption? {
        prompt.options.first
    }

    // MARK: - Input

    mutating func apply(_ s: BattleSnapshot, at t: TimeInterval) {
        switches.apply(s, at: t)
        shields.apply(s, at: t)
        energy.apply(s, at: t)
        _ = switches.takeNotes()
        _ = shields.takeNotes()
        _ = energy.takeNotes()
        update(at: t)
    }

    /// A human tap on the phone's screen.
    mutating func click(x: Double, y: Double, at t: TimeInterval) {
        // A forced-switch pick: the option nearest the tap, in the panel at the bottom.
        if let i = switchCall, let prompt = switches.prompt, y > 0.76, y < 0.96,
           let option = prompt.options.min(by: { abs($0.x - x) < abs($1.x - x) }) {
            close(i, human: "picked \(option.name)", at: t, agrees: calls[i].intended == "pick \(option.name)")
            switchCall = nil
            return
        }
        // Shield prompt: the icon or "NOT NOW".
        if shields.prompt == .offer {
            let icon = ShieldPromptText.shieldButton, notNow = ShieldPromptText.notNowButton
            if abs(x - icon.x) < 0.12, abs(y - icon.y) < 0.055 {
                shields.noteShieldTap(at: t)
                if let i = shieldCall { close(i, human: "shielded", at: t, agrees: calls[i].intended == "shield"); shieldCall = nil }
            } else if abs(x - notNow.x) < 0.15, abs(y - notNow.y) < 0.025 {
                shields.noteNotNow(at: t)
                if let i = shieldCall { close(i, human: "didn't shield", at: t, agrees: calls[i].intended == "not shield"); shieldCall = nil }
            }
            return
        }
        // A tap on a ready charged button throws it.
        guard energy.showing(at: t), abs(y - ChargedButtonReader.centreY) < 0.045,
              let move = energy.moves.min(by: { abs($0.x - x) < abs($1.x - x) }),
              abs(move.x - x) < 0.0975, energy.isReady(move.slot) else { return }
        guard thrownSlot == nil else { return }
        if let call = chargeCall {
            close(call.index, human: "threw \(move.name)", at: t, agrees: call.slot == move.slot)
            chargeCall = nil
        }
        thrownSlot = move.slot
    }

    // MARK: - Calls

    private mutating func update(at t: TimeInterval) {
        if let slot = thrownSlot, energy.moves.isEmpty {
            energy.noteThrow(slot: slot)
            thrownSlot = nil
        }
        // Charge: a move turned ready.
        if chargeCall == nil, thrownSlot == nil, let move = decideThrow() {
            calls.append(Call(kind: .charge, t: t, intended: "throw \(move.name)"))
            chargeCall = (calls.count - 1, move.slot)
        } else if let call = chargeCall, energy.moves.isEmpty {
            // The buttons went with no tap on a ready one: a throw (theirs), a switch or a faint came first.
            close(call.index, human: "didn't throw", at: nil, agrees: false)
            chargeCall = nil
        }
        // Shield: the offer is up.
        if shieldCall == nil, shields.awaitingDecision, shields.throwsAtUs.last.map({ $0.offerAt != nil }) ?? false,
           !calls.contains(where: { $0.kind == .shield && $0.t == shields.throwsAtUs.last?.offerAt }) {
            let offer = shields.throwsAtUs.last?.offerAt ?? t
            calls.append(Call(kind: .shield, t: offer, intended: decideShield() ? "shield" : "not shield"))
            shieldCall = calls.count - 1
        } else if let i = shieldCall, shields.prompt == nil {
            // The offer went without a tap: the move landed.
            close(i, human: "didn't shield", at: nil, agrees: calls[i].intended == "not shield")
            shieldCall = nil
        }
        // Forced switch: the prompt is up.
        if switchCall == nil, let prompt = switches.prompt, !prompt.options.isEmpty,
           !calls.contains(where: { $0.kind == .forcedSwitch && t - $0.t < 15 }),
           let pick = decidePick(prompt) {
            calls.append(Call(kind: .forcedSwitch, t: t, intended: "pick \(pick.name)"))
            switchCall = calls.count - 1
        } else if let i = switchCall, switches.prompt == nil {
            // Gone with no pick read: the countdown ran out (the game picks), or the tap was missed.
            close(i, human: "no pick seen", at: nil, agrees: nil)
            switchCall = nil
        }

        if thrownSlot == nil, let move = decideThrow() {
            intent = "Throw \(move.name)"
        } else if shields.awaitingDecision {
            intent = decideShield() ? "Shield" : "Don't shield"
        } else if let prompt = switches.prompt, let pick = decidePick(prompt) {
            intent = "Pick \(pick.name)"
        } else {
            intent = nil
        }
    }

    private mutating func close(_ index: Int, human: String, at t: TimeInterval?, agrees: Bool?) {
        calls[index].human = human
        calls[index].humanAt = t
        calls[index].agrees = agrees
    }

    // MARK: - Report

    func report() -> String {
        var text = "\nShadow calls (\(calls.count)):"
        for kind in [Call.Kind.charge, .shield, .forcedSwitch] {
            let these = calls.filter { $0.kind == kind }
            let agree = these.filter { $0.agrees == true }.count, differ = these.filter { $0.agrees == false }.count
            let delays = these.compactMap { call in call.agrees == true ? call.humanAt.map { $0 - call.t } : nil }.sorted()
            let median = delays.isEmpty ? "—" : String(format: "%.2fs", delays[delays.count / 2])
            text += "\n  \(kind.rawValue): \(agree) agree, \(differ) differ, \(these.count - agree - differ) unknown; human's median delay \(median)"
        }
        return text + "\n" + calls.map { "  " + $0.line }.joined(separator: "\n") + "\n"
    }
}
