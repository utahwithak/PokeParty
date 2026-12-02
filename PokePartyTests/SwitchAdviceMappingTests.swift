import BattleObservation
import BattleTracking
import Testing
@testable import PokeParty

@Suite struct SwitchAdviceMappingTests {
    /// A battle-view frame: our header name, the move names, the buttons (pixel read) and our HP bar.
    private func frame(_ name: String, hp: Double? = nil, text: [String] = []) -> BattleSnapshot {
        var snapshot = BattleSnapshot(myIcons: [])
        snapshot.myName = name
        snapshot.chargedMoves = [.init(name: "Aqua Tail", x: 0.7)]
        snapshot.chargedButtons = [.init(slot: 0, fill: 0.3, ready: false)]
        if let hp { snapshot.hpBars = [.init(x: 0.06, y: 0.34, fill: hp)] }
        if !text.isEmpty { snapshot.screenText = text.map { .init(text: $0, y: 0.3) } }
        return snapshot
    }

    private func shadow(lead: String) -> ShadowBattler {
        var shadow = ShadowBattler()
        shadow.switches.teamNames = [lead, "Kyurem (White)", "Metagross"]
        shadow.wantsSwitchAdvice = true
        return shadow
    }

    @Test(arguments: [
        ("Palkia", "Palkia (Origin)", "Kyurem (White)"),
        ("Kyurem", "Kyurem (White)", "Palkia (Origin)")
    ])
    func `Switch advice reaches the bench card when the header omits the lead form`(
        header: String, lead: String, backup: String
    ) throws {
        var shadow = ShadowBattler()
        shadow.switches.teamNames = [lead, backup, "Metagross"]
        shadow.wantsSwitchAdvice = true
        var snapshot = frame(header)
        snapshot.battleStarted = true
        shadow.apply(snapshot, at: 30)

        let pendingRequest = shadow.takeSwitchRequest()
        let request = try #require(pendingRequest)
        shadow.refineSwitch(.init(switchTo: "Metagross", reason: "Better matchup"), id: request.id, at: 30.1)

        #expect(shadow.switches.roster == [header, nil, nil])
        #expect(shadow.plannedAction(at: 30.2) == .switchTo(card: 1, name: "Metagross"))
    }

    /// Live 2026-11-30 003207: a fast move took our HP down a tenth while the rollouts ran, the advice's key no
    /// longer matched, and the switch was dropped — six times in one game.
    @Test func `Switch advice survives our HP dropping while the rollouts run`() throws {
        var shadow = shadow(lead: "Palkia (Origin)")
        var start = frame("Palkia", hp: 0.95)
        start.battleStarted = true
        for i in 0..<4 { shadow.apply(i == 0 ? start : frame("Palkia", hp: 0.95), at: 30 + Double(i) * 0.1) }
        let pendingRequest = shadow.takeSwitchRequest()
        let request = try #require(pendingRequest)
        // A fast move lands: the bar reads lower before the advice comes back.
        for i in 0..<4 { shadow.apply(frame("Palkia", hp: 0.78), at: 31 + Double(i) * 0.1) }
        #expect((shadow.hp.mine.level ?? 1) < 0.8)
        shadow.refineSwitch(.init(switchTo: "Metagross", reason: "Metagross 88 vs stay 41"), id: request.id, at: 31.35)
        #expect(shadow.plannedAction(at: 31.4) == .switchTo(card: 1, name: "Metagross"))
    }

    @Test func `A switch tap repeats through a four-turn fast move without queuing attacks`() throws {
        var shadow = shadow(lead: "Palkia (Origin)")
        var start = frame("Palkia")
        start.battleStarted = true
        shadow.apply(start, at: 30)
        let pending = shadow.takeSwitchRequest()
        let request = try #require(pending)
        shadow.refineSwitch(.init(switchTo: "Metagross", reason: "Better matchup"), id: request.id, at: 30.1)
        #expect(shadow.plannedAction(at: 30.2) == .switchTo(card: 1, name: "Metagross"))
        shadow.click(x: ShadowBattler.cardX, y: ShadowBattler.cardY.lower, at: 30.2)
        #expect(shadow.switches.cardTapPending(at: 30.3))
        for t in [30.3, 30.8, 31.8, 32.3] {
            shadow.apply(frame("Palkia"), at: t)
            #expect(shadow.plannedAction(at: t) == .switchTo(card: 1, name: "Metagross"))
            shadow.click(x: ShadowBattler.cardX, y: ShadowBattler.cardY.lower, at: t)
            #expect(shadow.switches.cardTapAt == 30.2)
        }
        var interrupted = shadow
        interrupted.apply(frame("Palkia", text: ["Attack incoming!"]), at: 32.4)
        #expect(interrupted.plannedAction(at: 32.4) == nil)
        var confirmed = shadow
        confirmed.apply(frame("Metagross"), at: 32.4)
        #expect(!confirmed.switches.cardTapPending(at: 32.4))
        #expect(confirmed.plannedAction(at: 32.4) != .switchTo(card: 1, name: "Metagross"))
        // An actually missed switch can be retried; it does not leave the driver stuck.
        shadow.apply(frame("Palkia"), at: 33.3)
        #expect(shadow.plannedAction(at: 33.3) == .switchTo(card: 1, name: "Metagross"))
    }

    @Test func `Switch advice expires`() throws {
        var shadow = shadow(lead: "Palkia (Origin)")
        var start = frame("Palkia")
        start.battleStarted = true
        shadow.apply(start, at: 30)
        let pendingRequest = shadow.takeSwitchRequest()
        let request = try #require(pendingRequest)
        shadow.refineSwitch(.init(switchTo: "Metagross", reason: "old"), id: request.id, at: 30.1)
        let late = 30.1 + ShadowBattler.switchAdviceMaxAge + 0.5
        shadow.apply(frame("Palkia"), at: late)
        #expect(shadow.plannedAction(at: late) != .switchTo(card: 1, name: "Metagross"))
    }

    /// Live 2026-11-30 015911 7.4 s / 012516 143.4 s: the card was tapped into "Attack incoming!" and the game
    /// ignored it; the pending tap then held the next one for seconds.
    @Test func `No switch tap into an incoming charged move`() throws {
        var shadow = shadow(lead: "Palkia (Origin)")
        var start = frame("Palkia")
        start.battleStarted = true
        shadow.apply(start, at: 30)
        let pendingRequest = shadow.takeSwitchRequest()
        let request = try #require(pendingRequest)
        shadow.refineSwitch(.init(switchTo: "Metagross", reason: "Better matchup"), id: request.id, at: 30.1)
        shadow.apply(frame("Palkia", text: ["tack incoming"]), at: 30.2)
        #expect(shadow.plannedAction(at: 30.2) == .fastMove)
        // Buttons not on the latest frames (the animation hides them) — no tap either.
        var hidden = BattleSnapshot(myIcons: [])
        hidden.myName = "Palkia"
        shadow.apply(hidden, at: 32.5)
        #expect(shadow.plannedAction(at: 32.9) != .switchTo(card: 1, name: "Metagross"))
        // Back in the battle view: the advice still stands.
        shadow.apply(frame("Palkia"), at: 33)
        #expect(shadow.plannedAction(at: 33) == .switchTo(card: 1, name: "Metagross"))
    }
}
