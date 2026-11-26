//
//  TimelineAction.swift
//  PokeParty
//
//  An action a Pokémon performs on a turn. Ported from TimelineAction.js.
//

import Foundation

/// A value type — allocated (and copied) on every turn for every actor in
/// every simulated battle, so avoiding a class here removes per-turn ARC
/// retain/release traffic from the hottest loop in the engine.
public nonisolated struct TimelineAction: Sendable {
    public enum Kind: String, Sendable { case fast, charged, wait }

    public let type: Kind
    public let actor: Int
    public let turn: Int
    public let value: Int        // charged-move index (into chargedMoves)
    public var priority: Int
    public var valid: Bool = false
    public var processed: Bool = false

    public init(type: Kind, actor: Int, turn: Int, value: Int, priority: Int) {
        self.type = type
        self.actor = actor
        self.turn = turn
        self.value = value
        self.priority = priority
    }
}
