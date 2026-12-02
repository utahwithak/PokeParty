// Shared screen-observation values. Coordinates are normalized to the phone screen.
// This wire format is used by the phone link and recorded-session replay.

import Foundation

/// A line of text OCR'd off the battle screen, and how far down the screen it
/// was (0 top … 1 bottom).
public nonisolated struct ScreenLine: Codable, Equatable, Sendable {
    public var text: String
    public var y: Double
    /// How far across the screen it was (0 left … 1 right); nil from older senders.
    public var x: Double? = nil

    public init(
        text: String,
        y: Double,
        x: Double? = nil
    ) {
        self.text = text
        self.y = y
        self.x = x
    }
}

/// What the phone reads off the battle header on a frame: your active
/// Pokémon's raw name and type icons, shields and Pokémon left on each side,
/// and the effectiveness label if one was showing. HP and energy aren't read.
public nonisolated struct BattleSnapshot: Codable, Equatable, Sendable {
    public var myName: String?
    public var myIcons: [IconColor]
    /// Header readings; nil when the header wasn't readable on this frame.
    public var myShields: Int?
    public var opponentShields: Int?
    public var myAlive: Int?
    public var opponentAlive: Int?
    public var flash: EffectivenessFlash?
    /// Names from "<name> fainted" messages showing on this frame.
    public var fainted: [String] = []
    /// Every line of text read off the middle of the screen, each sent once per
    /// showing. The Mac pulls charged-move banners out of it (it knows which
    /// Pokémon are out) and keeps the rest with the game for tuning.
    public var screenText: [ScreenLine]? = nil
    /// How far down the screen the effectiveness label was (0 top … 1 bottom);
    /// it sits over whoever was hit, so the upper half is the opponent.
    public var flashY: Double? = nil
    /// "YOU WIN!" / "Good Effort" when the result screen was showing.
    public var result: BattleOutcome? = nil
    /// The countdown's closing "GO" was showing (sent once per battle start).
    public var battleStarted: Bool? = nil
    /// The effectiveness labels under your charged-move buttons, sent when they change
    /// (an empty list means they went away).
    public var moveEffects: [MoveEffect]? = nil
    /// HP bars on screen, charged-move buttons and bench switch cards — read only when
    /// `BattleFrameReader.readsHUD` is on (the Mac bot). An empty list means none showing.
    public var hpBars: [HPBar]? = nil
    public var chargedButtons: [ChargedButton]? = nil
    /// The move names' band still looks as it did while the names were read — a pixel check on every frame, where
    /// the names themselves (`chargedMoves`) come from OCR and clear only after a few passes without them. False as
    /// soon as the buttons hide or one is pressed (a throw's tap took); nil when it can't tell (no names read).
    public var buttonsShowing: Bool? = nil
    /// The charged moves' names under the buttons, sent when they change (empty: the buttons went away).
    public var chargedMoves: [MoveLabel]? = nil
    public var switchCards: [SwitchCard]? = nil
    /// The forced-switch prompt, sent when it appears and as its options or countdown change.
    public var switchPrompt: SwitchPrompt? = nil
    /// False once the prompt has gone away.
    public var switchPromptShowing: Bool? = nil
    /// The party-select screen, sent with every text pass that reads it (so OCR slips can be outvoted).
    public var partyScreen: PartyScreen? = nil
    /// The shield prompt, sent when it appears or changes stage (incoming → offer).
    public var shieldPrompt: ShieldPrompt? = nil
    /// False once the shield prompt has gone away.
    public var shieldPromptShowing: Bool? = nil

    public init(
        myName: String? = nil,
        myIcons: [IconColor],
        myShields: Int? = nil,
        opponentShields: Int? = nil,
        myAlive: Int? = nil,
        opponentAlive: Int? = nil,
        flash: EffectivenessFlash? = nil,
        fainted: [String] = [],
        screenText: [ScreenLine]? = nil,
        flashY: Double? = nil,
        result: BattleOutcome? = nil,
        battleStarted: Bool? = nil,
        moveEffects: [MoveEffect]? = nil,
        hpBars: [HPBar]? = nil,
        chargedButtons: [ChargedButton]? = nil,
        chargedMoves: [MoveLabel]? = nil,
        switchCards: [SwitchCard]? = nil,
        switchPrompt: SwitchPrompt? = nil,
        switchPromptShowing: Bool? = nil,
        partyScreen: PartyScreen? = nil,
        shieldPrompt: ShieldPrompt? = nil,
        shieldPromptShowing: Bool? = nil
    ) {
        self.myName = myName
        self.myIcons = myIcons
        self.myShields = myShields
        self.opponentShields = opponentShields
        self.myAlive = myAlive
        self.opponentAlive = opponentAlive
        self.flash = flash
        self.fainted = fainted
        self.screenText = screenText
        self.flashY = flashY
        self.result = result
        self.battleStarted = battleStarted
        self.moveEffects = moveEffects
        self.hpBars = hpBars
        self.chargedButtons = chargedButtons
        self.chargedMoves = chargedMoves
        self.switchCards = switchCards
        self.switchPrompt = switchPrompt
        self.switchPromptShowing = switchPromptShowing
        self.partyScreen = partyScreen
        self.shieldPrompt = shieldPrompt
        self.shieldPromptShowing = shieldPromptShowing
    }
}

/// "SUPER EFFECTIVE!" / "NOT VERY EFFECTIVE…" — the floating label that appears
/// above the HP bar of whichever Pokémon a hit landed on. Neutral hits show nothing.
/// (The same words sit permanently under a charged-move button, saying how that
/// move does against the opponent — that's a `MoveEffect`, not a hit.)
public nonisolated enum EffectivenessFlash: String, Codable, Equatable, Sendable {
    case superEffective
    case notVeryEffective
}

/// The effectiveness label under one of your charged-move buttons ("FLAMETHROWER" /
/// "SUPER EFFECTIVE"): how that move fares against the opponent's active Pokémon.
/// It stays up for as long as it applies, so it says nothing about a hit.
public nonisolated struct MoveEffect: Codable, Equatable, Sendable {
    public var effect: EffectivenessFlash
    /// How far across the screen the label was (0 left … 1 right); it sits under its button.
    public var x: Double

    /// Which button: 0 for the left one, 1 for the right.
    public var slot: Int { x < 0.5 ? 0 : 1 }

    public init(
        effect: EffectivenessFlash,
        x: Double
    ) {
        self.effect = effect
        self.x = x
    }
}

/// A charged move's name under its button ("ROCK SLIDE"). Seen whenever the buttons are showing,
/// ready or not, so it says which move is on which button.
///
/// Two layouts: one or two buttons on a row (x 0.31 / 0.69, or 0.5 alone), and a Mega's three — the left and right
/// further out (0.214 / 0.786) on the same row, the third raised between them (0.5, y 0.840) with its name above the
/// others' (y ~0.89 against ~0.95). Measured 2026-12-02 on a Device Hub recording (Mega Sableye).
public nonisolated struct MoveLabel: Codable, Equatable, Sendable {
    public var name: String
    /// How far across the screen the label was (0 left … 1 right).
    public var x: Double
    /// How far down the screen the label was (0 top … 1 bottom); nil from older recordings (read as on the row).
    public var y: Double? = nil

    /// The buttons' row, and the raised middle button of three.
    public static let rowY = 0.897
    public static let raisedY = 0.840
    /// A name above this belongs to the raised button.
    public static let raisedNameBelow = 0.92

    /// The raised middle button of a Mega's three.
    public var isRaised: Bool { (y ?? 1) < Self.raisedNameBelow }

    /// Which button: 0 for the left one (or the only one, centred, for a Pokémon with one
    /// charged move), 1 for the right, 2 for the raised middle one of three.
    public var slot: Int { isRaised ? 2 : (x > 0.6 ? 1 : 0) }

    /// Where its button's centre is across the screen: buttons sit at fixed spots, so the label's OCR jitter is
    /// snapped away. The names sit under their buttons, so one far out is the three-button layout's.
    public var buttonX: Double {
        if isRaised { return 0.5 }
        if x < 0.26 { return 0.214 }
        if x < 0.4 { return 0.31 }
        if x > 0.74 { return 0.786 }
        return x > 0.6 ? 0.69 : 0.5
    }

    /// Where its button's centre is down the screen.
    public var buttonY: Double { isRaised ? Self.raisedY : Self.rowY }

    public init(
        name: String,
        x: Double,
        y: Double? = nil
    ) {
        self.name = name
        self.x = x
        self.y = y
    }
}

/// One choice in the "Switch in a new Pokémon?" prompt.
public nonisolated struct SwitchOption: Codable, Equatable, Sendable {
    /// The name the game shows (a nickname, if it has one) — the same text as the header's.
    public var name: String
    public var cp: Int?
    /// How far across the screen the option was (0 left … 1 right): where to tap.
    public var x: Double

    public init(
        name: String,
        cp: Int? = nil,
        x: Double
    ) {
        self.name = name
        self.cp = cp
        self.x = x
    }
}

/// The prompt that comes up after a faint: pick the next Pokémon before the countdown ends.
public nonisolated struct SwitchPrompt: Codable, Equatable, Sendable {
    public var options: [SwitchOption]
    /// The countdown shown in the circle at the top, when it could be read.
    public var secondsLeft: Int?

    public init(
        options: [SwitchOption],
        secondsLeft: Int? = nil
    ) {
        self.options = options
        self.secondsLeft = secondsLeft
    }
}

/// What the game shows while the opponent throws a charged move at you.
public nonisolated enum ShieldPrompt: String, Codable, Equatable, Sendable {
    /// The "Attack incoming!" banner at the top, about 1.5 s before you're asked.
    case incoming
    /// "Attack incoming! Use a Protect Shield?" with the shield icon and "NOT NOW": decide now.
    case offer
    /// "No Protect Shields remaining!": the move will land.
    case noneLeft
}

/// One Pokémon on the party-select card.
public nonisolated struct PartyMember: Codable, Equatable, Sendable {
    /// The name the game shows (a nickname, if it has one; digits in it are real, "Reshiram16").
    public var name: String
    public var cp: Int?
    /// How far across the screen the name was (0 left … 1 right).
    public var x: Double

    public init(
        name: String,
        cp: Int? = nil,
        x: Double
    ) {
        self.name = name
        self.cp = cp
        self.x = x
    }
}

/// The "CHOOSE YOUR PARTY" screen before a battle: the party shown, left to right. That order is
/// the party order the battle's switch cards and forced-switch prompt use; the leftmost leads.
public nonisolated struct PartyScreen: Codable, Equatable, Sendable {
    /// The party's title ("New Party", "Lucky"); swiping the carousel shows another party.
    public var title: String?
    /// The names read, left to right — sometimes fewer than three when OCR misses one.
    public var members: [PartyMember]
    /// Where "USE THIS PARTY" was read (fractions of the screen), when it was — the button that starts the battle.
    public var useButtonX: Double?
    public var useButtonY: Double?

    public init(
        title: String? = nil,
        members: [PartyMember],
        useButtonX: Double? = nil,
        useButtonY: Double? = nil
    ) {
        self.title = title
        self.members = members
        self.useButtonX = useButtonX
        self.useButtonY = useButtonY
    }
}

public nonisolated struct HPBar: Codable, Equatable, Sendable {
    /// Where the bar's left end and vertical middle are (0,0 top-left … 1,1 bottom-right).
    public var x: Double
    public var y: Double
    /// How much of the bar is filled (0…1).
    public var fill: Double

    public init(
        x: Double,
        y: Double,
        fill: Double
    ) {
        self.x = x
        self.y = y
        self.fill = fill
    }
}

public nonisolated struct ChargedButton: Codable, Equatable, Sendable {
    /// 0 for the left button, 1 for the right.
    public var slot: Int
    /// How much of the circle is filled with energy (0…1), from the bottom.
    public var fill: Double
    /// The move can be thrown: the swollen button's solid white ring, or its name lit white.
    public var ready: Bool

    public init(
        slot: Int,
        fill: Double,
        ready: Bool
    ) {
        self.slot = slot
        self.fill = fill
        self.ready = ready
    }
}

public nonisolated struct SwitchCard: Codable, Equatable, Sendable {
    /// 0 for the upper card, 1 for the lower.
    public var slot: Int
    /// The benched Pokémon's HP (0…1), from the bar at the card's foot.
    public var hp: Double
    /// Share (0…1) of the card's clear background lit by the switch-cooldown overlay. A card you
    /// can switch to is dark and opaque (near 0); after a switch an overlay washes it out and
    /// sweeps away like a clock hand. One frame is noisy (court lines draw over the cards), so
    /// judge readiness over several frames.
    public var lit: Double

    public init(
        slot: Int,
        hp: Double,
        lit: Double
    ) {
        self.slot = slot
        self.hp = hp
        self.lit = lit
    }
}

public nonisolated struct IconColor: Equatable, Sendable, Codable {
    public var r: Double
    public var g: Double
    public var b: Double

    public func distance(to other: IconColor) -> Double {
        let dr = r - other.r, dg = g - other.g, db = b - other.b
        return (dr * dr + dg * dg + db * db).squareRoot()
    }

    public init(
        r: Double,
        g: Double,
        b: Double
    ) {
        self.r = r
        self.g = g
        self.b = b
    }
}

public nonisolated enum BattleOutcome: String, Codable, Sendable {
    case win, loss
}

public extension PartyScreen {
    /// Party order when all names are present; otherwise the canonical screen positions identify slots.
    var slots: [(slot: Int, member: PartyMember)] {
        if members.count == 3 { return members.enumerated().map { ($0.offset, $0.element) } }
        let positions = [0.23, 0.50, 0.76]
        return members.compactMap { member in
            guard let slot = positions.indices.min(by: { abs(positions[$0] - member.x) < abs(positions[$1] - member.x) }),
                  abs(positions[slot] - member.x) < 0.07 else { return nil }
            return (slot, member)
        }
    }
}
