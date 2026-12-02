//
//  BattleFrameReader.swift
//  PokeParty
//
//  The per-frame battle reading behind both the iPhone's screen stream
//  (`OpponentScreenStream`) and the Mac's Mirroring recordings: header shift,
//  shields / Pokémon left / your active Pokémon, the opponent panel (confirmed
//  over two reads), and the full-screen text pass (flashes, faints, banners,
//  the result screen). Results come out through the callbacks as the same
//  `BattleSnapshot`s and `OpponentReading`s the stream always sent.
//
//  Owned by one caller (or LiveBattleFrameReader actor). Time is passed
//  in rather than read from the clock, so replaying a recording through it
//  gives the same results every run.
//

import BattleObservation
import CoreImage
import CoreVideo
import Foundation

nonisolated final class BattleFrameReader {
    /// Where the full-screen text pass runs.
    enum TextMode {
        /// The owning live actor takes an immutable image for its OCR worker.
        case deferred
        /// Synchronously inside `process`, timed at the frame's own `now` —
        /// slower, but deterministic, for replaying recordings.
        case inline
    }

    var onReading: (OpponentReading?, [IconColor], [String]) -> Void = { _, _, _ in }
    var onSnapshot: (BattleSnapshot) -> Void = { _ in }
    var onHeaderDebug: (String) -> Void = { _ in }
    /// Only read the opponent panel while the battle header is on screen. Off for the
    /// iPhone, which reads other screens' panels too; the Mac bot turns it on so menus
    /// ("PARTY") aren't taken for an opponent.
    var requiresBattleHeaderForOpponent = false
    /// How often to OCR the screen while no battle header is showing, to catch the
    /// countdown's "GO" and the result banner. Both are up for about a second, so the
    /// iPhone's 0.75 s is only just enough; the Mac bot checks much more often.
    var noHeaderTextInterval: TimeInterval = 0.75
    /// Also read HP bars, charged-move buttons and switch cards (`BattleHUDReader`) with each
    /// battle frame. Off for the iPhone, which doesn't need them.
    var readsHUD = false
    /// With `readsHUD`: a feature print of the opponent's sprite (`OpponentSprite`) on a clean view — only
    /// their HP bar up — at most this often, to `onSprite`. Nil: off.
    var spriteInterval: TimeInterval?
    var onSprite: ([Float], TimeInterval) -> Void = { _, _ in }
    private var lastSprite: TimeInterval = -100

    /// How far this phone's battle header sits from where the readers' positions
    /// were measured (fraction of frame height); see `BattleHeaderReader.findShift`.
    private(set) var headerShift = 0.0
    /// When the battle header was last on screen.
    private(set) var lastBattleSeen: TimeInterval = -100

    private let textMode: TextMode
    private let reader = OpponentStripReader()
    private let myReader = OpponentStripReader(region: OpponentStripReader.myRegion)
    private let textReader = BattleTextReader()
    private let ciContext = CIContext()

    /// Panel changes smaller than this (mean pixel difference) skip OCR.
    private static let changeThreshold = 2.0
    /// With no readable panel for this long, the same opponent may be
    /// published again (a rematch).
    private static let forgetAfter: TimeInterval = 4
    /// A label that stays up across several frames is one hit's worth of news.
    private static let flashRepeatInterval: TimeInterval = 0.8
    /// The same faint message, still on screen, isn't a second faint.
    private static let faintRepeatInterval: TimeInterval = 4
    /// The result screen stays up for a while; report it once.
    private static let resultRepeatInterval: TimeInterval = 8
    /// The same line of text, still on screen, isn't news again.
    private static let textRepeatInterval: TimeInterval = 2.5
    /// "GO" stays up for under a second; the next battle is much further off.
    private static let startRepeatInterval: TimeInterval = 8
    /// How long after the header was last seen the opponent panel still counts.
    private static let headerGrace: TimeInterval = 1
    /// How long after the header was last seen the HP bars are still read without it (a charged move and
    /// its shield take up to ~8 s).
    private static let headerlessBarsGrace: TimeInterval = 12
    /// Text passes with no move-button label before the labels count as gone, so one
    /// pass that misses them doesn't flip them off and on.
    private static let clearMoveEffectsAfter = 3

    // Opponent panel.
    private var lastSignature: [UInt8]?
    /// Seen once, waiting for a second matching read before it's trusted.
    private var candidate: OpponentReading?
    private var published: OpponentReading?
    private var lastReadable: TimeInterval = 0
    /// Whether the last OCR pass of the opponent panel found a reading.
    private var panelHasText = false
    // Battle header.
    private var mySignature: [UInt8]?
    private var myName: String?
    private var lastSnapshot: BattleSnapshot?
    private var shieldFilter = ShieldReadingFilter()
    // Text pass.
    private var lastFlashSent: TimeInterval = 0
    private var lastHeaderDebug: TimeInterval = 0
    private var lastBandLines: [String] = []
    private var lastFaintedSent: [String: TimeInterval] = [:]
    private var lastTextSent: [String: TimeInterval] = [:]
    private var lastResultCheck: TimeInterval = 0
    private var lastResultSent: TimeInterval = -100
    private var lastStartSent: TimeInterval = -100
    /// The move-button labels last reported, as "slot+effect" keys (their x wobbles by pixels).
    private var lastMoveEffects: [String] = []
    private var passesWithoutMoveEffects = 0
    /// When a "BLOCKED!" label was last on screen (a shield was used).
    private var lastBlockedSeen: TimeInterval = -100
    private var lastMoveNames: [String] = []
    private var lastMoveLabels: [MoveLabel] = []
    /// Where OCR read `lastMoveLabels` (x, y), for the names' pixel check.
    private var lastMoveSpots: [SIMD2<Double>] = []
    private var passesWithoutMoveNames = 0
    /// The names' band as it looked with `lastMoveLabels` on screen (`ChargedButtonReader.nameBandMask`), and the
    /// names it's for; taken on the first frame after new names are read, kept up as the names light up.
    private var nameBand: (names: [String], mask: [Bool])?
    /// Since when the band hasn't matched its template.
    private var nameBandMissSince: TimeInterval?
    /// The last frame's mask while no template is set: a template needs two frames alike (the buttons slide in).
    private var nameBandCandidate: [Bool]?
    private var lastPrompt: SwitchPrompt?
    private var passesWithoutPrompt = 0
    private var lastShieldPrompt: ShieldPrompt?
    private var passesWithoutShieldPrompt = 0
    /// A background text pass is in flight.
    private var textBusy = false
    private var textRequested = false
    /// Whether the move names' band still matches its template (nil: no template yet that can tell).
    private func buttonsShowing(_ pixelBuffer: CVPixelBuffer, now: TimeInterval) -> Bool? {
        let mask = ChargedButtonReader.nameBandMask(pixelBuffer, spots: lastMoveSpots)
        func retake() -> Bool? {
            nameBandMissSince = nil
            nameBand = nil
            let settled = nameBandCandidate.map { ChargedButtonReader.sameNames(mask, $0) >= 0.9 } ?? false
            if settled, mask.count(where: { $0 }) >= ChargedButtonReader.nameBandMinLit {
                nameBand = (lastMoveNames, mask)
                nameBandCandidate = nil
            } else {
                nameBandCandidate = mask
            }
            return nil
        }
        // No letters where the names were read: the buttons are gone (template or not).
        if mask.count(where: { $0 }) < ChargedButtonReader.nameBandMinLit { nameBandCandidate = nil; return false }
        // New names: this frame is the template, once it has enough of their letters.
        guard let band = nameBand, band.names == lastMoveNames else { return retake() }
        let same = ChargedButtonReader.sameNames(mask, band.mask)
        guard same >= ChargedButtonReader.nameBandSame else {
            // Hidden buttons clear the names within a few OCR passes; the same names still read this long after
            // the band stopped matching mean the template was taken on a bad frame.
            if let since = nameBandMissSince, now - since >= Self.nameBandRetake { return retake() }
            if nameBandMissSince == nil { nameBandMissSince = now }
            return false
        }
        nameBandMissSince = nil
        // Follow slow changes (a name lighting up as its move gets ready); a hide or a press is a jump.
        if same >= 0.9 { nameBand = (band.names, mask) }
        return true
    }

    static let nameBandRetake: TimeInterval = 3

    /// The same move's name on two passes, OCR slips allowed: equal letters, or one inside the other ("PLAY" in
    /// "FOUL PLAY").
    private static func sameName(_ a: String, _ b: String) -> Bool {
        let x = a.uppercased().filter(\.isLetter), y = b.uppercased().filter(\.isLetter)
        return x == y || (min(x.count, y.count) >= 4 && (x.contains(y) || y.contains(x)))
    }

    /// Smoothed duration of the full-screen OCR pass, for the DEBUG log.
    private var textPassCost: TimeInterval = 0
    /// A reusable BGRA copy of the frame, when it doesn't arrive as BGRA.
    private var bgraTarget: CVPixelBuffer?
    #if DEBUG
    private var passCount = 0
    private var lastStatsLog: TimeInterval = 0
    private var framesIn = 0
    private var stageTotal: [String: TimeInterval] = [:]
    private var stageMax: [String: TimeInterval] = [:]
    private var framesHandled = 0
    private var handlerTotal: TimeInterval = 0
    private var handlerMax: TimeInterval = 0
    private var skippedForCost = 0
    #endif

    init(textMode: TextMode) {
        self.textMode = textMode
    }

    /// Counts a frame that arrived but was throttled before `process`, for the DEBUG log.
    func noteFrameDelivered() {
        #if DEBUG
        framesIn += 1
        #endif
    }

    /// Reads one frame. Returns whether the opponent panel had readable text
    /// (false means the frame might be some other screen, like appraisal).
    @discardableResult
    func process(_ pixelBuffer: CVPixelBuffer, now: TimeInterval) -> Bool {
        #if DEBUG
        let handlerStart = ProcessInfo.processInfo.systemUptime
        framesHandled += 1
        defer { logStats(since: handlerStart) }
        #endif

        // The header and icon readers sample BGRA pixels, and iOS doesn't let the
        // capture be configured for that, so convert when the frame arrives as YUV.
        let bgra = timed("convert") { bgraBuffer(for: pixelBuffer) }
        timed("shift") { updateHeaderShift(bgra ?? pixelBuffer) }
        timed("battle") { readBattleState(bgra ?? pixelBuffer, original: pixelBuffer, sourceFormat: CVPixelBufferGetPixelFormatType(pixelBuffer), now: now) }
        return readOpponentPanel(pixelBuffer, bgra: bgra, now: now)
    }

    /// A BGRA pixel buffer holding `image`, for frames that arrive as `CGImage`
    /// (the Mac's Mirroring capture and recordings).
    static func pixelBuffer(from image: CGImage) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferCreate(nil, image.width, image.height, kCVPixelFormatType_32BGRA,
                            [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferCGImageCompatibilityKey: true,
                             kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary, &buffer)
        guard let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
        else { return nil }
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return buffer
    }

    // MARK: - Opponent panel

    private func readOpponentPanel(_ pixelBuffer: CVPixelBuffer, bgra: CVPixelBuffer?, now: TimeInterval) -> Bool {
        if requiresBattleHeaderForOpponent, now - lastBattleSeen > Self.headerGrace {
            candidate = nil
            panelHasText = false
            return false
        }
        // Skip OCR on an unchanged panel — unless a first read is still
        // waiting on its confirmation, which needs another look at the same pixels.
        let signature = OpponentStripReader.signature(of: pixelBuffer, region: OpponentStripReader.shifted(OpponentStripReader.region, by: headerShift))
        if let signature, let last = lastSignature, candidate == nil,
           OpponentStripReader.difference(signature, last) < Self.changeThreshold {
            return panelHasText
        }
        lastSignature = signature

        let reading = timed("oppOCR") { reader.read(pixelBuffer, yShift: headerShift) }
        panelHasText = reading != nil
        guard let reading else {
            candidate = nil
            if now - lastReadable > Self.forgetAfter { published = nil }
            onReading(nil, [], reader.lastRawLines)
            return false
        }
        lastReadable = now

        // Icons are only sampled once there's a name to attach them to.
        let icons = timed("oppIcons") { OpponentTypeReader.read(bgra ?? pixelBuffer, yShift: headerShift) }
        if reading == published {
            candidate = nil
            onReading(nil, icons, reader.lastRawLines)
        } else if reading == candidate {
            published = reading
            candidate = nil
            onReading(reading, icons, reader.lastRawLines)
        } else {
            candidate = reading
            onReading(nil, icons, reader.lastRawLines)
        }
        return true
    }

    // MARK: - Battle header

    /// Re-finds the header's position when it no longer lines up (a new phone, or a
    /// frame that isn't a battle leaves the last shift in place).
    private func updateHeaderShift(_ pixelBuffer: CVPixelBuffer) {
        if BattleHeaderReader.read(pixelBuffer, yShift: headerShift) != nil { return }
        if let found = BattleHeaderReader.findShift(pixelBuffer) { headerShift = found }
    }

    private func bgraBuffer(for source: CVPixelBuffer) -> CVPixelBuffer? {
        guard CVPixelBufferGetPixelFormatType(source) != kCVPixelFormatType_32BGRA else { return nil }
        let width = CVPixelBufferGetWidth(source), height = CVPixelBufferGetHeight(source)
        if bgraTarget.map({ CVPixelBufferGetWidth($0) != width || CVPixelBufferGetHeight($0) != height }) ?? true {
            var target: CVPixelBuffer?
            CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &target)
            bgraTarget = target
        }
        guard let target = bgraTarget else { return nil }
        ciContext.render(CIImage(cvPixelBuffer: source), to: target)
        return target
    }

    /// Reads the battle header (shields, Pokémon left, your active Pokémon) and
    /// reports a snapshot when something changed; the effectiveness label, faint
    /// messages and banners follow from their own OCR pass. Frames without the
    /// header aren't a battle and produce nothing.
    private func readBattleState(_ pixelBuffer: CVPixelBuffer, original: CVPixelBuffer, sourceFormat: OSType, now: TimeInterval) {
        let header = timed("header") { BattleHeaderReader.read(pixelBuffer, yShift: headerShift) }

        #if DEBUG
        if now - lastHeaderDebug >= 1 {
            lastHeaderDebug = now
            onHeaderDebug("source \(BattleHeaderReader.fourCC(sourceFormat)) · " + BattleHeaderReader.diagnose(pixelBuffer, yShift: headerShift)
                          + "\nband: " + (lastBandLines.isEmpty ? "—" : lastBandLines.joined(separator: " | ")))
        }
        #endif
        guard header != nil else {
            // No battle on screen — but the result screen ("YOU WIN!") has no header either.
            checkForResult(original, now: now)
            // A charged move's animation and the shield bubble hide the header while both HP bars stay up
            // (live 175757: 186–193 s and 197–204 s had readable bars and no header). Their bars alone.
            if readsHUD, now - lastBattleSeen <= Self.headerlessBarsGrace {
                let snapshot = BattleSnapshot(myIcons: [], hpBars: timed("hpBars") { Self.readBars(pixelBuffer) })
                if snapshot != lastSnapshot {
                    lastSnapshot = snapshot
                    onSnapshot(snapshot)
                }
            }
            return
        }
        lastBattleSeen = now
        // Colour-read shield counts blip while the header animates; only trust ones that hold.
        let shields = shieldFilter.update(header, now: now, blockedRecently: now - lastBlockedSeen < 6)

        // The name needs OCR, so only re-read it when the panel changed.
        let signature = OpponentStripReader.signature(of: pixelBuffer, region: OpponentStripReader.shifted(OpponentStripReader.myRegion, by: headerShift))
        if myName == nil || signature == nil || mySignature == nil
            || OpponentStripReader.difference(signature!, mySignature!) >= Self.changeThreshold {
            mySignature = signature
            myName = timed("myOCR") { myReader.read(pixelBuffer, yShift: headerShift)?.name } ?? myName
        }
        let icons = timed("myIcons") { OpponentTypeReader.read(pixelBuffer, slots: OpponentTypeReader.mySlots, yShift: headerShift) }

        // Events (flashes, faints, banners) come back from their own pass; the state
        // below doesn't wait for them.
        requestText(original, now: now)

        var snapshot = BattleSnapshot(
            myName: myName, myIcons: icons,
            myShields: header == nil ? nil : shields.mine, opponentShields: header == nil ? nil : shields.theirs,
            myAlive: header?.myAlive, opponentAlive: header?.opponentAlive,
            flash: nil)
        if readsHUD {
            // Rounded so a flicker of a pixel doesn't make a new snapshot every frame.
            func fiftieths(_ v: Double) -> Double { (v * 50).rounded() / 50 }
            snapshot.hpBars = timed("hpBars") { Self.readBars(pixelBuffer) }
            // The buttons only count where the text pass has seen a move name under them, and sit
            // where those names are (one charged move has a single centred button).
            let showing = lastMoveLabels.map { (slot: $0.slot, x: $0.buttonX, y: $0.buttonY) }
            snapshot.chargedButtons = showing.isEmpty ? [] : timed("buttons") {
                ChargedButtonReader.read(pixelBuffer, centres: showing)
                    .map { ChargedButton(slot: $0.slot, fill: fiftieths($0.fill), ready: $0.ready) }
            }
            snapshot.buttonsShowing = showing.isEmpty ? false : timed("nameBand") { buttonsShowing(pixelBuffer, now: now) }
            snapshot.switchCards = timed("cards") {
                SwitchCardReader.read(pixelBuffer).map { SwitchCard(slot: $0.slot, hp: fiftieths($0.hp), lit: (($0.lit * 10).rounded() / 10)) }
            }
            if let interval = spriteInterval, now - lastSprite >= interval,
               let bar = snapshot.hpBars.flatMap(OpponentSprite.cleanBar),
               let print = timed("sprite", { OpponentSprite.featurePrint(pixelBuffer, box: OpponentSprite.box(under: bar)) }) {
                lastSprite = now
                onSprite(print, now)
            }
        }
        if snapshot != lastSnapshot {
            lastSnapshot = snapshot
            onSnapshot(snapshot)
        }
    }

    /// The HP bars, rounded so a flicker of a pixel doesn't make a new snapshot every frame — to a thousandth:
    /// the opponent model compares each drop with a fast move's damage (2–6% of the bar).
    private static func readBars(_ pixelBuffer: CVPixelBuffer) -> [HPBar] {
        func hundredths(_ v: Double) -> Double { (v * 100).rounded() / 100 }
        func thousandths(_ v: Double) -> Double { (v * 1000).rounded() / 1000 }
        return HPBarReader.read(pixelBuffer).map { HPBar(x: hundredths($0.x), y: hundredths($0.y), fill: thousandths($0.fill)) }
    }

    // MARK: - Text pass

    /// Starts a full-screen OCR pass. It's the slowest reader by a wide margin, so
    /// in `.deferred` mode it runs beside the header / HP / name readers instead of
    /// in front of them, starting again the moment it finishes; its events (flashes,
    /// faints, banners, the result screen) go out as soon as it lands, in `handleText`.
    ///
    /// The live owner supplies its immutable source image to the text actor;
    /// the reusable pixel buffers stay with their reader.
    private func requestText(_ pixelBuffer: CVPixelBuffer, now: TimeInterval) {
        switch textMode {
        case .inline:
            let text = timed("textOCR") { textReader.read(pixelBuffer) }
            handleText(text, now: now)
        case .deferred:
            guard !textBusy else {
                #if DEBUG
                skippedForCost += 1
                #endif
                return
            }
            textBusy = true
            textRequested = true
        }
    }

    fileprivate func takeTextRequest() -> Bool {
        defer { textRequested = false }
        return textRequested
    }

    fileprivate func completeText(_ text: BattleText, cost: TimeInterval, now: TimeInterval) {
        textBusy = false
        textPassCost = textPassCost == 0 ? cost : textPassCost * 0.6 + cost * 0.4
        #if DEBUG
        passCount += 1
        stageTotal["textOCR (own actor)", default: 0] += cost
        stageMax["textOCR (own actor)"] = max(stageMax["textOCR (own actor)"] ?? 0, cost)
        #endif
        handleText(text, now: now)
    }

    /// Turns a finished text pass into news: each flash, faint, banner and result is
    /// reported once per showing, as a snapshot of its own. It carries no battle state
    /// (the header reader sends that), so a late arrival can't undo a newer reading.
    private func handleText(_ text: BattleText, now: TimeInterval) {
        if !text.screenLines.isEmpty { lastBandLines = text.lines }
        if text.lines.contains(where: { $0.uppercased().filter(\.isLetter).contains("BLOCKED") }) { lastBlockedSeen = now }

        var result = text.result
        if result != nil {
            if now - lastResultSent < Self.resultRepeatInterval { result = nil } else { lastResultSent = now }
        }
        var flash = text.flash
        if flash != nil {
            if now - lastFlashSent < Self.flashRepeatInterval { flash = nil } else { lastFlashSent = now }
        }
        // A faint message stays up for a moment; report each name once per battle moment.
        var fainted: [String] = []
        for name in text.fainted where now - (lastFaintedSent[name] ?? -100) >= Self.faintRepeatInterval {
            lastFaintedSent[name] = now
            fainted.append(name)
        }
        // Banners and messages stay up for a couple of seconds; send each line once per showing.
        var screenText: [ScreenLine] = []
        for line in text.screenLines {
            let key = line.text.lowercased().filter(\.isLetter)
            guard key.count >= 3, now - (lastTextSent[key] ?? -100) >= Self.textRepeatInterval else { continue }
            lastTextSent[key] = now
            screenText.append(line)
        }

        var battleStarted: Bool?
        if text.go, now - lastStartSent >= Self.startRepeatInterval {
            lastStartSent = now
            battleStarted = true
        }

        // The button labels stay up while they apply: report a change, and a clear only once it's held.
        var moveEffects: [MoveEffect]?
        let keys = text.moveEffects.map { "\($0.slot)\($0.effect.rawValue)" }
        if keys.isEmpty {
            passesWithoutMoveEffects += 1
            if passesWithoutMoveEffects == Self.clearMoveEffectsAfter, !lastMoveEffects.isEmpty {
                lastMoveEffects = []
                moveEffects = []
            }
        } else {
            passesWithoutMoveEffects = 0
            if keys != lastMoveEffects {
                lastMoveEffects = keys
                moveEffects = text.moveEffects
            }
        }

        // The charged moves' names, like the button labels: report a change, and a clear only once it's held.
        var chargedMoves: [MoveLabel]?
        let names = text.moveNames.map { "\($0.slot)\($0.name.lowercased().filter(\.isLetter))" }
        if names.isEmpty {
            passesWithoutMoveNames += 1
            if passesWithoutMoveNames == Self.clearMoveEffectsAfter, !lastMoveNames.isEmpty {
                lastMoveNames = []
                lastMoveLabels = []
                lastMoveSpots = []
                chargedMoves = []
            }
        } else {
            passesWithoutMoveNames = 0
            // A pass that misses a name (a Mega's raised third flickers in and out) is the same buttons: keep the
            // missed one, so the buttons' centres and the names' band don't change with every pass. A different
            // name in a slot is a different Pokémon: take the pass as it is.
            var labels = Array(zip(text.moveNames, text.moveNameSpots))
            let sameSlots = labels.allSatisfy { new in
                lastMoveLabels.first { $0.slot == new.0.slot }.map { Self.sameName($0.name, new.0.name) } ?? true
            }
            if sameSlots, !lastMoveLabels.isEmpty {
                for (old, spot) in zip(lastMoveLabels, lastMoveSpots) {
                    if let i = labels.firstIndex(where: { $0.0.slot == old.slot }) {
                        // The fuller reading of the same name ("FOUL PLAY", not a pressed button's "PLAY").
                        if old.name.count > labels[i].0.name.count { labels[i].0 = old }
                    } else {
                        labels.append((old, spot))
                    }
                }
                labels.sort { $0.0.x < $1.0.x }
            }
            let merged = labels.map(\.0)
            let mergedNames = merged.map { "\($0.slot)\($0.name.lowercased().filter(\.isLetter))" }
            if mergedNames != lastMoveNames {
                lastMoveNames = mergedNames
                lastMoveLabels = merged
                lastMoveSpots = labels.map(\.1)
                chargedMoves = merged
            } else if zip(lastMoveSpots, labels.map(\.1)).contains(where: { abs($0.y - $1.y) > 0.006 }) {
                // The same names, moved: the labels sit ~0.013 lower once the buttons swell (a move ready). The
                // names' band is looked for where they are now.
                lastMoveSpots = labels.map(\.1)
                nameBand = nil
            }
        }

        // The forced-switch prompt: report it as it appears and changes, and once it's gone.
        var prompt: SwitchPrompt?
        var promptShowing: Bool?
        if let showing = text.switchPrompt {
            passesWithoutPrompt = 0
            if showing != lastPrompt { lastPrompt = showing; prompt = showing; promptShowing = true }
        } else if lastPrompt != nil {
            passesWithoutPrompt += 1
            if passesWithoutPrompt >= 2 { lastPrompt = nil; promptShowing = false }
        }

        // The shield prompt, the same way: each new stage as it shows, and once it's gone.
        var shieldPrompt: ShieldPrompt?
        var shieldShowing: Bool?
        if let showing = text.shieldPrompt {
            passesWithoutShieldPrompt = 0
            // The opponent's banner can stay up beside the offer; never step back from offer to incoming.
            if showing != lastShieldPrompt, !(showing == .incoming && lastShieldPrompt != nil) {
                lastShieldPrompt = showing
                shieldPrompt = showing
                shieldShowing = true
            }
        } else if lastShieldPrompt != nil {
            passesWithoutShieldPrompt += 1
            if passesWithoutShieldPrompt >= 2 { lastShieldPrompt = nil; shieldShowing = false }
        }

        guard flash != nil || !fainted.isEmpty || !screenText.isEmpty || result != nil || battleStarted != nil
                || moveEffects != nil || chargedMoves != nil || promptShowing != nil || text.partyScreen != nil
                || shieldShowing != nil else { return }

        onSnapshot(BattleSnapshot(
            myName: nil, myIcons: [], myShields: nil, opponentShields: nil, myAlive: nil, opponentAlive: nil,
            flash: flash, fainted: fainted,
            screenText: screenText.isEmpty ? nil : screenText,
            flashY: flash == nil ? nil : text.flashY, result: result,
            battleStarted: battleStarted, moveEffects: moveEffects,
            chargedMoves: chargedMoves, switchPrompt: prompt, switchPromptShowing: promptShowing,
            partyScreen: text.partyScreen, shieldPrompt: shieldPrompt, shieldPromptShowing: shieldShowing))
    }

    /// While no battle header is showing, looks for the "YOU WIN!" / "Good Effort"
    /// screen. Throttled, since it OCRs the frame.
    private func checkForResult(_ pixelBuffer: CVPixelBuffer, now: TimeInterval) {
        guard now - lastResultCheck >= noHeaderTextInterval else { return }
        lastResultCheck = now
        requestText(pixelBuffer, now: now)
    }

    // MARK: - DEBUG timing

    /// Runs `body`, adding its duration to the DEBUG log's per-stage breakdown.
    @inline(__always)
    func timed<T>(_ stage: String, _ body: () -> T) -> T {
        #if DEBUG
        let start = ProcessInfo.processInfo.systemUptime
        defer {
            let cost = ProcessInfo.processInfo.systemUptime - start
            stageTotal[stage, default: 0] += cost
            stageMax[stage] = max(stageMax[stage] ?? 0, cost)
        }
        #endif
        return body()
    }

    #if DEBUG
    private func logStats(since handlerStart: TimeInterval) {
        let clock = ProcessInfo.processInfo.systemUptime
        let cost = clock - handlerStart
        handlerTotal += cost
        handlerMax = max(handlerMax, cost)
        guard clock - lastStatsLog >= 5 else { return }
        lastStatsLog = clock
        print(String(format: "frames: %d delivered, %d handled · handler %.0f ms avg, %.0f ms max · text OCR %.0f ms avg, %d passes, %d frames found it busy",
                     framesIn, framesHandled, handlerTotal / Double(max(framesHandled, 1)) * 1000, handlerMax * 1000,
                     textPassCost * 1000, passCount, skippedForCost))
        let stages = stageTotal.keys.sorted().map {
            String(format: "%@ %.0f/%.0f", $0, stageTotal[$0]! / Double(max(framesHandled, 1)) * 1000, stageMax[$0]! * 1000)
        }.joined(separator: " · ")
        print("  stages (avg per frame/max ms): " + stages)
        stageTotal = [:]; stageMax = [:]
        framesIn = 0; framesHandled = 0; handlerTotal = 0; handlerMax = 0
    }
    #endif
}


/// Owns all mutable live reader state. Replay uses its own synchronous reader;
/// capture clients send immutable images and receive only Sendable observations.
actor LiveBattleFrameReader {
    struct Configuration: Sendable {
        var requiresBattleHeaderForOpponent = false
        var noHeaderTextInterval: TimeInterval = 0.75
        var readsHUD = false
        var spriteInterval: TimeInterval?
    }

    struct Handlers: Sendable {
        var onReading: @Sendable (OpponentReading?, [IconColor], [String]) -> Void = { _, _, _ in }
        var onSnapshot: @Sendable (BattleSnapshot) -> Void = { _ in }
        var onHeaderDebug: @Sendable (String) -> Void = { _ in }
        var onSprite: @Sendable ([Float], TimeInterval) -> Void = { _, _ in }
    }

    struct Result: Sendable {
        var panel: Bool
        var lastBattleSeen: TimeInterval
    }

    private let reader: BattleFrameReader
    private let textWorker = BattleTextWorker()

    init(configuration: Configuration = .init(), handlers: Handlers = .init()) {
        let reader = BattleFrameReader(textMode: .deferred)
        reader.requiresBattleHeaderForOpponent = configuration.requiresBattleHeaderForOpponent
        reader.noHeaderTextInterval = configuration.noHeaderTextInterval
        reader.readsHUD = configuration.readsHUD
        reader.spriteInterval = configuration.spriteInterval
        reader.onReading = handlers.onReading
        reader.onSnapshot = handlers.onSnapshot
        reader.onHeaderDebug = handlers.onHeaderDebug
        reader.onSprite = handlers.onSprite
        self.reader = reader
    }

    func process(_ image: CGImage, now: TimeInterval) -> Result? {
        guard !Task.isCancelled, let buffer = BattleFrameReader.pixelBuffer(from: image) else { return nil }
        reader.noteFrameDelivered()
        let panel = reader.process(buffer, now: now)
        if reader.takeTextRequest() {
            Task {
                let start = ProcessInfo.processInfo.systemUptime
                let text = await textWorker.read(image)
                let finished = ProcessInfo.processInfo.systemUptime
                reader.completeText(text, cost: finished - start, now: finished)
            }
        }
        return Result(panel: panel, lastBattleSeen: reader.lastBattleSeen)
    }
}

/// Vision requests are mutable and stay on this actor, separate from quick HUD reads.
private actor BattleTextWorker {
    private let reader = BattleTextReader()

    func read(_ image: CGImage) -> BattleText {
        guard let buffer = BattleFrameReader.pixelBuffer(from: image) else {
            return BattleText(moveEffects: [], moveNames: [], go: false, fainted: [], screenLines: [])
        }
        return reader.read(buffer)
    }
}
