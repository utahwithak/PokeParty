//
//  BattleLog.swift
//  PokeParty
//
//  Opt-in recording of a battle as a key-frame timeline (plan Milestone 7). A
//  frame is captured at each key event with both Pokémon's residuals (HP, energy,
//  shields, buff stages), so the UI can scrub through the fight. Recording is off
//  by default and must never be enabled in the analyzer/finder hot loops.
//

import Foundation

public nonisolated enum BattleEventKind: String, Sendable, Hashable {
    case fast, charged, faint, switchIn, timeout
}

/// One thing that happened on the timeline (a move, a faint, a switch).
public nonisolated struct BattleEvent: Sendable, Hashable {
    public let actor: Int          // index 0/1 of the Pokémon that acted (or fainted)
    public let kind: BattleEventKind
    public let moveId: String?
    public let damage: Int?
    public let shielded: Bool

    public init(actor: Int, kind: BattleEventKind, moveId: String?, damage: Int?, shielded: Bool) {
        self.actor = actor
        self.kind = kind
        self.moveId = moveId
        self.damage = damage
        self.shielded = shielded
    }
}

/// A snapshot of the battle right after an event, indexed [side0, side1].
public nonisolated struct BattleFrame: Sendable, Hashable {
    public let turn: Int
    public let timeMs: Int
    public let hp: [Int]
    public let energy: [Int]
    public let shields: [Int]
    public let buffs: [[Int]]      // [ [atk,def], [atk,def] ]
    public let event: BattleEvent?

    public init(
        turn: Int,
        timeMs: Int,
        hp: [Int],
        energy: [Int],
        shields: [Int],
        buffs: [[Int]],
        event: BattleEvent?
    ) {
        self.turn = turn
        self.timeMs = timeMs
        self.hp = hp
        self.energy = energy
        self.shields = shields
        self.buffs = buffs
        self.event = event
    }
}

/// The recorded timeline of a single 1v1 battle plus its end-state residuals.
public nonisolated struct BattleLog: Sendable, Hashable {
    public let frames: [BattleFrame]
    public let ratingA: Int
    public let ratingB: Int
    public let hpA: Int
    public let hpB: Int
    public let energyA: Int
    public let energyB: Int
    public let shieldsA: Int
    public let shieldsB: Int

    public init(
        frames: [BattleFrame],
        ratingA: Int,
        ratingB: Int,
        hpA: Int,
        hpB: Int,
        energyA: Int,
        energyB: Int,
        shieldsA: Int,
        shieldsB: Int
    ) {
        self.frames = frames
        self.ratingA = ratingA
        self.ratingB = ratingB
        self.hpA = hpA
        self.hpB = hpB
        self.energyA = energyA
        self.energyB = energyB
        self.shieldsA = shieldsA
        self.shieldsB = shieldsB
    }
}
