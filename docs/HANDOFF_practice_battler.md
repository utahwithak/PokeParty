# Practice battler — handoff (2026-11-20)

Read `docs/PLAN_practice_battler.md` first (plan + measured findings: switching, shields, windows/phones). This is
where things stand and what to do next. Branch: `feature/practice-battler` (nothing committed yet; the diff also carries the
older uncommitted Gift Sender / coach work that was on `main`).

## Built and working (validated offline on recordings, none run live yet)
- **Battle Recorder** (Beta Scan tool) — saves frames + clicks; source picker iPhone Mirroring / Device Hub. Sessions are
  copied by hand into repo `recordings/` (gitignored; the app container is sandboxed).
- **BattleFrameReader** — shared per-frame reader (the iPhone stream uses it too). New this round: charged-move names,
  GO / result detection, shield confirmation from "BLOCKED!", forced-switch prompt, `readsHUD` (off on iPhone).
- **ScreenCropper** — measures the phone's screen inside Mirroring and Device Hub windows (light and dark), per window size.
- **BattleHUDReader** — HP bars, charged-move buttons, bench switch cards. **BattleReplay** + `tools/practice-battler`.
- **Input**: `ScreenScanner.beginInputSession()/tapInSession()` (cached window, quick click). Measured latency on Mirroring:
  ~140 ms from press to visible response (Device Hub ≈ 18 ms slower); tap preamble 8 ms.
- 14 recorded sessions in `recordings/` (18 Pro Mirroring + Device Hub light, 13 Pro Device Hub dark, 4 losses).

- **Party roster** — `PartySelectText` (BattleHeaderReader.swift) parses "CHOOSE YOUR PARTY" (names y 0.76–0.84 by x,
  CP above, title "New Party"/"Lucky"); `BattleSnapshot.partyScreen` is sent on every text pass that reads it.
- **SwitchTracker** (Engine/SwitchTracker.swift, Foundation only) — votes the roster over party-screen frames (fuzzy
  clusters, per party title; committed at battle start; kept for a rematch without a party screen), active = slot 0 at
  start (the lead is always leftmost), faints from the Pokémon-left drop, `bench` in party order → card slot → name + HP,
  `switchReadyIn` (50 s from the last *voluntary* switch), smoothed `cardLit`, `promptOption(for:)` (name → tap x).
  Without a party screen it learns names from the lead, the forced prompt (same order) and the Pokémon that comes in
  after a card tap (`noteCardTap`). Names match letters-only with edit distance ≤ ¼ length (header drops nickname digits).
- **Replay validation** — `BattleReplay` feeds the recorded clicks (window fractions → screen via the cropper) to the
  tracker; replay-summary.txt has "Party roster at battle start", "Switch taps" (prediction vs the next active name),
  "Forced prompt vs predicted bench" and "Cards after a forced switch".

## Switch validation results (all 14 sessions, 2026-11-20)
- **24/24 card taps and prompt picks predicted right, 0 wrong**; 1 unknown (014116 has no party screen: learned from the tap).
- Every full forced prompt listed the bench exactly as predicted (only DIFF: OCR "tanras" on the panel sliding away).
- **A forced switch does not start the cooldown**: card switches went through 3 s (012920) and 18 s (013333) after one.
- Timer agrees with the game: taps 8 s / 6 s before ready did nothing (013333).
- With one bench Pokémon left only the **upper** card shows; the lower position is empty.
- Card `lit` at successful taps ranged 0.00–0.99 — useless for readiness as is (step 3 below).
- The header name can lag a switch by ~4 s (014116 107.5 → 111.5, a charged move in between), so the timer starts late
  and taps in that gap read "ready in 0s"; a lit jump on the card (seen at 107.8) could mark the moment instead.
- Remaining gaps: no party screen and no switch ⇒ roster stays "?" (fine); a garbled first header name with a known
  roster keeps active = 0 (by rule) and is ignored.

## Shield module (2026-11-20)
- **Reader**: `ShieldPromptText` (BattleHeaderReader.swift) → `BattleSnapshot.shieldPrompt` (`incoming` = top banner
  "Attack incoming!" y≈0.23; `offer` = "…Use a Protect Shield?" y 0.727 or "NOT NOW" y 0.949; `noneLeft` = "No Protect
  Shields remaining!" y≈0.50), sent per new stage, plus `shieldPromptShowing: false` after two passes without it.
  "NOT NOW" no longer leaks into `chargedMoves` (same y band as the move names).
- **ShieldTracker** (Engine/ShieldTracker.swift): one `Throw` per opponent charged move (banner, offer, shields before, our
  tap / NOT NOW, when our count dropped), opponent shield use, `awaitingDecision`, `tapTarget(shield:)`. Deciding is the
  caller's (shadow mode); the incoming move's name ("Raikou used Aura Sphere!") only shows *after* the decision, so it must be
  inferred from the opponent's moveset + energy.
- **Validated on all 14 sessions**: 36/36 offers consistent (shield tap ⇔ our count dropped), 10 "none left" all hits, 0
  count drops without a prompt. Banner → offer 0.7–1.8 s; human taps centre ≈ (0.51, 0.84), so (0.50, 0.82) is right.
- **Confirmation is slow**: the header is hidden through the opponent's minigame + animation; "BLOCKED!" and the count drop
  come 1.3–7.3 s after the tap (≈6–7 s on most 11-20 sessions). The tracker settles a throw 3 s after the header returns
  (15 s cap). A bot must not re-tap or assume a miss inside that window.
- Taps during the banner aren't counted (they're fast-move taps where the icon will be).

## Tools
`tools/practice-battler/build.sh` → `bin/replay <session>` (writes readings.jsonl / replay-summary.txt), `bin/hud`, `bin/view`.
Note zsh doesn't word-split unquoted variables: pass frame numbers directly or use `${=VAR}`.

## Key finding for the switch module (validated on every recorded card tap)
**Bench cards are always the bench in *party order*, skipping the active Pokémon and any fainted one.** Party order = the party
select screen left→right (names at y≈0.80, x≈0.23 / 0.50 / 0.76; title "CHOOSE YOUR PARTY"; lead = leftmost). After a faint only
one card is left. The forced-switch prompt lists options in the same order. So identity needs only the party roster —
no portrait matching. Card centres: x≈0.906, y≈0.608 (slot 0) / 0.698 (slot 1). Forced prompt option positions come from the
OCR'd name lines (x), tap near the name/portrait; the first frames have the panel sliding up from y≈1.0.

Switch cooldown: a voluntary switch 50.5 s after the previous one succeeded, so cooldown ≤ 50.5 s; card probes first look
all-dark at ~46 s (they sample only part of the clock-wipe, so that is a lower bound). Use ~50 s plus appearance. A forced switch does
not start the cooldown (measured, see below).

## Next steps (in order)
1. ~~Party roster reader~~ and 2. ~~SwitchTracker~~ — done, see above. Not yet wired into a live model (shadow mode will).
3. **Better cooldown/readiness**: measure the clock-wipe angle with a ring of probes per card instead of margins.
4. ~~Shield module~~ — perception + tracker done (above); the `ShieldPolicyNet` decision comes with shadow mode.
5. **Energy / charge readiness** from `chargedButtons` (fill, ready) gated by `chargedMoves`; opponent energy via `TempoTracker`.
6. Then the bot loop: shadow mode first (show intended action beside the human's), then drive.

## Known weaknesses
- HP-bar green-fill fallback (used when the outline is hidden by a white Pokémon) can be fooled by green effects; require a bar
  to persist a few frames in the state model.
- Card `lit` is unreliable on some arenas/frames (court lines drawn over cards; hidden cards) — never trust one frame.
- Digits in names come through ("Zamazenta1"), OCR sometimes mangles ("Jumpluft"); match names fuzzily to the roster.
- Dark Device Hub is handled; light and dark are chosen by measuring the canvas. Other phones are untested (13 Pro + 18 Pro done).
