# Practice Battler Plan

**Branch:** `feature/practice-battler` (to create)
**Goal:** Let the Mac play Pokémon GO battles on an alt account through iPhone Mirroring, against a friend on a separate device, using the existing battle engine and policy nets for decisions.

macOS only, behind `BETA_SCAN` like Gift Sender. The mirrored phone runs the alt account; the friend plays on their own device.

---

## Guiding idea: data first, drive last

Perception is the real cost. The coach HUD can afford to drop frames because a human covers the gaps; a bot can't. So we build in this order:

1. **Record** real battles (played by hand through Mirroring) to disk.
2. **Replay** recordings offline through the readers and score them — iterate without the phone.
3. **Label + train** small Create ML classifiers where pixel reads are fragile.
4. **Shadow** live: the bot reads and decides while a human plays, showing "would do X".
5. **Measure latency**, then **drive**.

Phases 1–2 are worth having even if the bot never ships — they make the coach HUD's readers testable too.

---

## What already exists (and the gaps)

| Piece | Where | Status for the bot |
|---|---|---|
| Mirroring frame stream (Mac) | `ScreenScanner.startFrameStream()` → `CGImage` | Reuse; readers want `CVPixelBuffer` (BGRA), so add a conversion (see `bgraBuffer` in `OpponentScreenStream`) |
| Header: shields, Pokémon left, header y-shift | `BattleHeaderReader` (cross-platform) | Reuse; crops were measured on iPhone full-screen captures — verify against Mirroring frames (window content is the same screen, scaled) |
| Active names, type icons | `OpponentStripReader`, `OpponentTypeReader` | Reuse |
| Flashes, faints, banners, result text | `BattleTextReader`, `ChargedMoveMatcher`, `FaintedMessage`, `BattleResultText` | Reuse |
| Frame → `BattleSnapshot` pipeline | `OpponentScreenStream.StreamRelay` (**iOS-only**) | Extract the per-frame logic (header shift, shield filter, name-on-change, text queue) into a shared `BattleFrameReader` used by both iOS stream and Mac |
| World model (shields, faints, HP, seen moves) | `BattleCoachModel.apply` / `Inputs` | Reuse as the bot's state |
| Decisions | `ActionLogic`, `ShieldPolicyNet`, `SwitchPolicyNet`, `FarmPolicyNet`, `ChargeTiming`, `TempoTracker` | Reuse; need an adapter from `Inputs` + perceived energy to the engine's state |
| Input | `ScreenScanner.tapMirroring` / `swipeMirroring` (BetaScanView.swift) | Reuse, but each call re-raises the window and re-reads its frame — too slow per turn. Add a "session" mode: raise once, cache the frame, invalidate on window move |
| Screen state machine pattern | `GiftSenderModel` (`readScreen` → `kind`, wait-with-timeout) | Copy the pattern |

**Not read anywhere today:**
- **My energy** — `BattleSnapshot` has none. Needed for every throw decision.
- **Precise HP bars** for both actives (HP is tracked, but needs a reliable per-frame bar-width read).
- **Battle phase** (neutral / minigame / shield prompt / opponent throwing / switch menu / swap timer / result).
- **Pre-battle screens** (team select, lead pick, rematch).

---

## Perception: what gets a neural net, what doesn't

| Signal | Method | Notes |
|---|---|---|
| Battle phase | **Create ML image classifier** on a downscaled full frame | Drives the state machine. Classes: `neutral`, `minigame`, `shieldPrompt`, `opponentCharging`, `switchMenu`, `swapTimer`, `faintPick`, `result`, `teamSelect`, `other` |
| Charged button ready (×2) | **Classifier** on each button crop: `notReady` / `ready` | Glow/fill varies by move type; plus an optional fill-fraction pixel read as a cross-check |
| My energy | **Dead reckoning** (fast moves landed × energy gain, minus charged costs) checked against button-ready | The engine knows the move data; the classifier corrects drift |
| Opponent energy | Estimate from `TempoTracker` (turns since switch-in, fast-move cadence) | Can't be seen; errors mostly cost shield calls |
| HP bars | Pixel read (bar width at fixed crop) | Solid colour, fixed position — exact without ML |
| Shields, Pokémon left, names, banners, faints, result | Existing readers | Keep |
| Minigame bubbles | Fixed swipe pattern first; object detector only if needed | Accept "Great" for practice |

Classifiers run via Vision (`VNCoreMLRequest`) on the Neural Engine, ~2–5 ms/frame, so we can read every frame at ~10–20 fps. Mirroring stream lag, not compute, is the latency floor.

---

## Phase 1 — Battle recorder

**New:** `Services/BattleRecorder.swift`, a Record toggle in the Beta Scan panel.

- Subscribe to `startFrameStream()`; write each frame (JPEG, ~10 fps, full res) plus a JSONL line per frame:
  `{t, frame, snapshot (current readers' output), phase? (pre-label), clicks: [{t, x, y}]}`
- Record the user's own clicks in the Mirroring window (CGEvent tap, listen-only, Accessibility already granted) — free action labels and later a latency reference.
- Session folder: `~/Library/Application Support/PokeParty/Recordings/<date>-<id>/`.
- Budget: ~3 min battle × 10 fps ≈ 1,800 frames ≈ 150–250 MB. Add a "keep every Nth frame in neutral" option to keep it small.

**Done when:** 5–10 friend battles are recorded, covering shields, switches, faints, both win and loss.

## Phase 2 — Offline replay harness

**New:** `bench`-style CLI target (or a mode in `Core/bench/`) — `battle-replay <session>`.

- Feeds recorded frames through the shared `BattleFrameReader` and prints per-signal accuracy against labels (shields, alive, names, HP, phase, button-ready).
- Prerequisite refactor: pull `StreamRelay`'s per-frame logic out of `OpponentScreenStream` into `BattleFrameReader` (cross-platform, takes `CVPixelBuffer` + timestamp). iOS keeps calling it; behaviour unchanged.
- Golden sessions checked into `Core/bench/data/` (small, downsampled) for regression tests.

**Done when:** one command scores a session, and existing readers' numbers are known on Mirroring frames.

## Phase 3 — Labeling + training

- **Labeler view** (Beta Scan): a frame strip grouped into runs of the same pre-label; confirm/fix a whole run with one key. Pre-labels come from heuristics (header present ⇒ in battle; result text ⇒ result; a recorded click on a charged button ⇒ next frames are minigame).
- **Export** to Create ML folder layout (`<class>/<frame>.jpg`), with crops for button-ready.
- **Train** with a script (`rl/train_vision.sh` using `xcrun createml` or the CreateML framework from a Swift script) so models are reproducible; ship `.mlmodel`s in Resources.
- Target: ≥98% phase accuracy on held-out sessions; button-ready ≥99% (misreads there cost throws).

## Phase 4 — Shadow mode

**New:** `Store/PracticeBattlerModel.swift`, `Views/PracticeBattlerView.swift`.

- Live loop: frame → `BattleFrameReader` + classifiers → `BattleCoachModel` state + energy estimate → decision (`ActionLogic` / nets) → **display only** ("would throw Hydro Cannon", "would shield", "would switch to Talonflame").
- Log the decision next to what the human actually did (from the click recorder) — a disagreement log to review.
- No input sent.

**Done when:** shadow decisions match sensible play and perception doesn't drift across a whole battle.

## Phase 5 — Input + latency

- **Session input mode** on `ScreenScanner`: raise Mirroring once, cache the window frame, skip cursor save/restore (the bot owns the cursor while running; Esc / a hotkey aborts).
- **Action map** (fractions of the window, measured from recordings):
  - Fast move: tap open field (centre-low)
  - Charged: tap button 1/2, then minigame swipe pattern
  - Shield: tap shield button
  - Switch: tap swap → portrait
  - Pre-battle: team pick, lead order, rematch
- **Latency probe:** tap, then time until the frame shows the response (phase change / fast-move animation). Measure median and p90; feed into `ChargeTiming` as a lead time.

## Phase 6 — Driving

1. **Dumb bot:** spam fast moves, throw the cheapest ready move, always shield the first charged move. Proves the loop end to end.
2. **Smart bot:** `ActionLogic` per turn + shield/switch/farm nets + the existing lead/team logic.
3. **Recover from misreads:** if expected and observed state disagree (e.g. tapped a throw but no minigame within N ms), re-sync from the header and the phase classifier instead of carrying on.
4. Each battle logged through `BattleLogRecorder` so `BattleReviewer` can grade the bot.

---

## Switching (measured from recordings, 2026-11-19)

Two different UIs; both read without ML so far.

**In-battle switch cards** — two square cards against the right edge (screen fractions, measured on cropped
Mirroring frames: x 0.840–0.972; card 1 y 0.577–0.638, card 2 y 0.668–0.728; tap their centres). Each shows the bench
Pokémon's portrait, CP and an HP bar at its foot (y 0.631 / 0.7215, x 0.853–0.956 when full). Charged-move animations hide them.
- *Ready*: card is dark and opaque. *Cooldown*: a translucent light overlay washes the card out and sweeps away like a
  clock hand; fully gone after **about 46–50 s**: a voluntary switch 50.5 s after the previous one succeeded (so ≤ 50.5 s), and probes first see all-dark at ~46 s (they sample only part of the clock-wipe, so that is a lower bound). `SwitchCardReader.lit`
  is the share of the card's clear margins lighter than the scene beside it (≈0 ready, ≈1 just switched). One frame is
  noisy (court lines draw over the cards, hidden cards), so judge over several visible frames plus a timer from our own tap.
- *Order*: the cards always list the bench **in party order** (party-select order, lead first), skipping the active and any
  fainted Pokémon — validated on every recorded card tap (earlier "shuffle" observations were just party order). After a faint
  one card remains. Identity therefore needs only the party roster (party-select screen: names at y≈0.80, x≈0.23/0.50/0.76).
  `SwitchTracker` does this and was checked on all 14 recordings: 24/24 taps right. With one left, only the upper card
  shows. A forced switch doesn't start the cooldown (voluntary switches 3 s and 18 s after one went through).
- *Which card is which Pokémon*: cards show no name. At battle start they're the party minus the lead, in party order.
  The party-select screen and the forced prompt show the same portrait art with names and CP, so learn portrait signatures
  there and match; CP alone ties (1494/1494). The header's name text equals the party-select name exactly (nickname
  "Vigor 66"), so our own side never needs species matching.

**Forced switch after a faint** — "Switch in a new Pokémon?" panel at the bottom: two options, each with portrait, CP and
**name text** (x ≈ 0.325 and 0.674, y ≈ 0.855; tap there), and a countdown number (12, 11 … 7) in a circle at the top
centre. `SwitchPromptText` reads names, CPs, x positions and the countdown (readable on most frames); appears ~1 s after the
faint. The header's Pokémon-left drop is the faint signal (no faint message in trainer battles).

Other HUD readers added (`BattleHUDReader`): HP bars (found by outline + dark rim, with a green-fill fallback when the
outline is lost against a white Pokémon), charged-move buttons (idle radius 0.0725·W, swollen/ready 0.0975·W with a solid white
ring; fill measured on two chords; presence comes from the move names read under them).

## Shields (measured 2026-11-20, Master League recording)

- **The cue**: when the opponent throws a charged move, a panel comes up at the bottom: "Attack incoming! Use a Protect
  Shield?" (OCR line at y ≈ 0.73, x ≈ 0.5), a lilac hexagon shield icon with the count ("x2" / "x1") and "NOT NOW" below.
  With no shields left the game shows "No Protect Shields remaining!" (y ≈ 0.50) instead.
- **Which to tap**: the shield icon, centre ≈ (0.50, 0.82) of the phone's screen (centroid of its lilac pixels, stable across
  frames; a player's tap landed at (0.47, 0.82)). Not tapping (or "NOT NOW") lets the move land.
- **Result**: a "BLOCKED!" label shows about 1.4 s after the tap (the charged-move animation). `BattleFrameReader` now treats a
  BLOCKED label as confirmation, so `ShieldReadingFilter` accepts a shield-count drop after 0.3 s instead of 1.5 s; counts now
  update within ~0.3 s of the label (was 1.2–1.5 s late).
- Opponent shields: the same BLOCKED label appears when *their* shield absorbs your move, so only the header count says whose.
- `ShieldTracker` checked on all 14 recordings: 36/36 offers consistent with the count, 10 "none left". Banner → offer
  0.7–1.8 s. The header hides during the opponent's minigame, so BLOCKED / the count drop come 1.3–7.3 s after the tap.

## Windows and phones

- iPhone Mirroring bezel is constant in points (measured 16/16/75/16 px at both 822 and 732 px wide frames) — measured, never hardcoded.
- Device Hub in **dark appearance**: canvas ≈ 34 grey, phone frame ≈ black behind a lighter rim. `ScreenCropper` measures the canvas
  colour and looks for a near-black band followed by a flat stretch of that colour (light mode unchanged).
- iPhone 13 Pro (notch) via dark Device Hub: crop 648×1398 (aspect 0.4635), header shift −0.035 handled by `findShift`, and the
  card/button/bar fractions carry over unchanged (the game scales its HUD with the screen).
- HP-bar green-fill fallback can be fooled by green effects (Jumpluff's Energy Ball); the model should require continuity.

## Known constraints

- **Turn timing:** 0.5 s turns versus ~150–400 ms of round-trip lag. Close Charged Move Priority ties, last-turn throws and fast-move-count baits will be imprecise; fine for practice.
- **Window must stay frontmost and unmoved** while the bot runs; detect frame changes and pause.
- **Multi-monitor scale:** capture at native pixel density (see the screen-scan multi-monitor fix) or crops drift.
- **Alt account only** — automated input is against Niantic's ToS.

## Open questions

- Do the iPhone-measured crops line up with Mirroring frames as is, or do they need a separate calibration? (Answer this in Phase 2.)
- Is a fixed minigame swipe good enough, or does it hit "Nice" too often?
- Can the switch-timer and faint-pick screens be told apart reliably, or are they one class?
