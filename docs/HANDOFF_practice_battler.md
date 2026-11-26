# Practice battler — handoff (updated 2026-11-26)

Read `docs/PLAN_practice_battler.md` first (plan + measured findings: switching, shields, windows/phones). This is
where things stand and what to do next. Branch: `feature/practice-battler`, all committed (latest 7f09f96; the two
`.xcscheme` files are local Xcode changes, left out on purpose).

## 2026-11-25/26: opponent forms (CP, icons, moves, sprite) + fire minigame — START HERE

Why: live 150310 the HUD advised Melmetal into a full-energy "Kyurem" — the header only says "Kyurem", the advisor and
opponent model took the exact name (base Kyurem, no Fusion Flare) and even dropped the Fusion Flare banner as unknown.

- **Form resolution** (`OpponentCatalog.FormClues`, `fittingForms`): among forms sharing the screen name — those knowing
  every move seen, then those able to reach the header CP (`OpponentNameMatcher.narrow(byCP:)`, 15/15/15 at L51; base
  Kyurem ≤ 4090, base Palkia ≤ 4565), then type icons, then a hand pick, then the sprite vote, then rank. The tracker
  re-resolves on a late CP or a banner move only another form knows (past throws' per-candidate energies are remapped);
  `Situation.opponentForm` / `OpponentState.form` feed the advisor. Opponent Check also filters by CP. 150310 replay:
  forced pick now Xerneas 12 vs Melmetal 7–8 (was a 12–12 tie → Melmetal live).
- **Sprite prints** (`Services/OpponentSprite`, `Engine/FormPrintGallery` + `FormVotes`, `Store/FormGalleryStore`): crop
  under THEIR floating HP bar only when it's the only bar up (x 0.45–0.75, y 0.20–0.45, none at x < 0.2), box 0.06 left /
  0.30 right / 0.22 down; Vision revision-2 feature print every ≥ 0.3 s. A print is a **label** when the clues settle the
  form or it was tapped under "Which form?" in Opponent Check (labels wait `labelSettle` 2.5 s and are dropped if the
  opponent changes — the sprite changes before the name read); otherwise it **votes** (nearest < 0.6 and ≤ 0.85 × the
  runner-up; needs prints of ≥ 2 fitting forms — one-form galleries false-accept 10–25% of other species); a form is
  decided at ≥ 3 votes and 2× the rival. Seed `Resources/form_prints.json`; learned prints in Application Support
  `PokeParty/form_prints_learned.json`, saved when the source stops.
- **Measured**: species pairs standing in for forms, leave one session out (`formprints --eval`): 953 sessions right,
  3 wrong, 55% no call. Shiny White Kyurem (195650) vs non-shiny White (150310), with Black/base from the same battle as
  rivals: 8/9 White, 0 wrong — shiny is fine. Dialga within one battle: Origin 23/25, base 3 right 1 wrong of 7.
- **Labels**: opponents.json forms are sometimes guesses; never seed from them unchecked. Trust CP math over eyeballing
  (I misjudged three CP-4683 Palkias as base; base can't reach 4565). Friend battles can bring one species twice: the
  tracker merges same-name opponents (left as is — GBL forbids duplicates); label such sessions per CP.
- **Fire minigame**: the hold at (0.5, 0.62) sat above the bubbles (bubble centres y 0.71–0.73 on full-size frames; the
  pile at 0.75–0.95 is the popped effect) → (0.5, 0.72). strokes.jsonl `cursor` isn't the press point (said 0.574 while
  clicks.jsonl said 0.62).

Not verified live: sprite labels/votes, fire hold, the 150310 voluntary-switch calls (replay doesn't make them).
Seed so far: kyurem 19, kyurem_black 8, kyurem_white 22, palkia 11, palkia_origin 40, dialga 7, dialga_origin 25,
keldeo_resolute 2. Wanted: Giratina (UL), Mewtwo Armored, Keldeo Ordinary, Genesect drives, Zygarde, Landorus/Enamorus,
Oinkologne, Gourgeist sizes, Deoxys forms. To add one: `bin/replay <s>`, then
`bin/formprints --export f.jsonl --label "<s>:Name@CP=species_id" … <s>`, check crops, append to the seed.

## 2026-11-23: switch rules fixed, nets retrained — START HERE

Done (commits d5c9781, 191ee4c):
- **Engine switch rules = Niantic's 2026 battle system** (pokemongo.com/news/pvp-updates2026): quick swap costs 1 turn
  (`ThreeVThreeBattle.quickSwapTurns`, `Battle.startCooldown`), free after a charged move or a faint; a fast move under way
  carries across segment boundaries (`Battle.carriedFastMove` / `pendingFastMove`) and lands on whoever is in. The old
  "3 free fast moves" tempo is gone. Recordings agree: switch-ins act at the "Go, X!" banner (`/tmp`-style script:
  first button-fill rise minus the move's duration, n=38).
- **Nets retrained** (rl/, work dirs `rl/data_swap26` = datasets, `rl/data_new` = shipped set; old weights in
  `rl/data/*_pre_swap26.json`): switch net now takes the heuristic's choice as input (`SwitchContext.suggestion`) + an
  `overrideMargin` in its JSON → 52.8% vs heuristics; shield v3 54.3% vs v2; farm net ≈ never farm (farming is worthless
  under the real rules). Full stack 66.9% vs the heuristic engine (old nets under new rules: 53.0%).
- Advice no longer offers a fainted Pokémon (`BattleAdvisor.rosterMembers`: party names pair with team members by name,
  then elimination, then slot order — "Togetic335" vs a Togekiss on the team broke it).
- Minigame: fire holds still in the middle, fairy a counterclockwise ring, grass a wide sweep (user's descriptions;
  `minigame_strokes.json` `chase` / `direction` / `hand`). Untested with the bot driving.
- `rl/generate` leaves 2 cores free (`RL_WORKERS` overrides) — the user wants the machine usable during runs.

Also done 2026-11-23 (later):
- Throw nets: the shipped chain still beats rules 57.0% / engine 56.5% under the new rules; a full-scale retrain
  (124k+135k decisions, `rl/data_new/throw_policy_n1/n2.json`) only tied it (50.1%) → kept.
- Shield net v3 agrees with the human's live calls 95/147 (rules 95, v2 107) — not a quality metric for this user.
- HUD: the matchup coach only calls a switch the bot agrees with (commit 90e3c67).
- Farming off in finder presets + TeamOptimizer/MetaFieldTester defaults (722ab48); `TeamFinderModel.learnedFarming`
  default still true (file had other work in progress).
- Team rankings old vs new rules (`TEAMRANK_DUMP`): Spearman 0.73, top-10 overlap 4/10; the top teams mostly hold.
- Switch net + 12 fast-move matchup features (47743c2): full AI stack 68.8% (was 66.9%).

What's left (needs the user):
1. Bot-driven battles with fire / fairy / grass moves (strokes untested driven).
2. GBL games with switches and faints (the faint pairing is verified only with a forced faint in a replay);
   check the HUD team entry (Togekiss vs the Togetic shown in game).
3. `TeamFinderModel.learnedFarming` default → false once the Team Finder work in progress is committed.

## Status in one screen
- **Perception (done, validated on 17 recordings)**: party roster, switches (24/24 → 25/25), shields (36/36 → 40/40), energy and
  charge readiness (ready 65/65 → 79 at throws, ~0 false), HP bars (50–90% of frames), forced-switch prompt, move names /
  effectiveness labels. Touch rings → taps (~68%, timing hint only).
- **Shadow mode (run live by the user, 3 sessions)**: Battle Recorder toggle + Battle HUD "Read Screen" with a "Bot would" card.
  Live calls match an offline replay within 0.05 s. What the human did is read from outcomes, so no taps are needed
  (on-phone play through Device Hub / screen share works).
- **Decisions are still simple rules** (`ShadowBattler.decide…`): throw at once (hardest hitter by power × effectiveness label,
  or a called bait while they have shields), shield while shields last, first option after a faint, **no voluntary switches**.
  The user found these calls more useful than the HUD coach already.
- **HUD coach** now seeds its 3v3 rollouts with our banked energy per Pokémon (from the buttons). Opponent energy unknown.

## Opponent model (2026-11-20, night) — item 1 below, first version built
- **`Engine/OpponentTracker.swift`** (Foundation only) + **`Engine/OpponentCatalog.swift`** (game master + the league's
  rankings → each species' fast moves weighted by usage, charged costs, and one hit's share of our HP bar at rank-1 IVs;
  our nicknames match by species-name prefix, "Vigor" → Vigoroth). Owned by `ShadowBattler` (`opponent`, plus an `HPTracker`),
  so the recorder's shadow mode, the HUD's Read Screen and replays all run it. `RankingsStore.opponentCatalog` uses the
  store's current league.
- **Timing model** (measured on 54 opponent throws before building): fast moves run while our charged-move buttons show
  (hides < 1.5 s don't count); a stretch of D s gives floor(D/cooldown) moves, **+1 for the move in flight** (upper count =
  the estimate, lower = its floor). Upper count: 0 of 54 throws short with the most-used move or the believed one; floor
  model: 18 of 54 short. Energy is per opponent Pokémon (kept while benched), −cost at each throw (cheapest charged move
  until a "… used <move>!" banner names it), capped at 100, reset at "GO" (the lead read before GO is kept).
- **Which fast move**: prior = rankings usage; a throw the candidate couldn't afford ×0.05; each of our HP-bar drops while
  fast moves run (≥ 0.012 — smaller ones are pixel jitter and favoured weak moves; not in the first 1 s after a resume)
  vs the candidate's predicted share (spread 0.008 + 15%, 2-hit merges, 10% outliers), tempered ×0.5.
  Drops fit well where checkable: Empoleon → Keldeo 0.022 vs Metal Claw/Sound 0.021 (Waterfall 0.048 out); Sneasel →
  Rillaboom 0.12 vs Ice Shard 0.124. **No ground truth** for the opponents' moves — beliefs are unverified.
- **Results** (`replay --rescore --no-taps --hp`, all 17 sessions): 54 throws, believed move affords every one, median
  surplus 33 (quartiles 12 / 55) — the estimate runs high or players bank; not yet scored for how *early* a throw is predicted.
- `BattleFrameReader` now sends HP fill to 1/1000 (was 1/50 — too coarse for 2–6% hits). Old readings.jsonl have the coarse
  values: use `--hp` (re-reads the bars, ~7 s/session). Replay summary has an "Opponent model" section (per throw: each
  candidate's upper energy − cost; drops per matchup vs each candidate's share; final beliefs).
- **Live**: HUD "Bot would" card and recorder shadow panel show "Empoleon: Metal Sound 59% · energy ~35 (25–40)"; the HUD
  feeds the coach `Inputs.opponentEnergy` (expected energy, steps of 5, matched by species name). Built, **not run live**.
- Not used yet: the coach's effectiveness-label inference (`observedFastMoves`) as evidence; shadow / IVs / buffs; the
  opponent's own switch timer; a voluntary switch by us doesn't pause their fast moves (right) but our forced-switch prompt does.

## Shield calls + HUD recording (2026-11-20, late)
- **Battle HUD records**: Read Screen → "Record" saves a normal Battle Recorder session (frames, clicks, shadow.txt, and
  **team.json** = the HUD team) into the recordings folder (folder name ends "-HUD"). `WindowClickMonitor` is shared.
- **`Engine/ShieldAdvisor.swift`** (HUD only; the recorder keeps "shield while shields last"): the incoming move is inferred —
  their charged moves (seen this battle, else the rankings' moveset) that `OpponentTracker.energyBeforeLastThrow()` says they
  could afford — and each goes through `ThrowAlert.incoming` (lethal / `wouldShield`). All agree → that; mixed → shield only if
  a shield-worthy one is lethal, else let it through (likely bait). Calls carry a reason ("Rage Fist would faint you",
  "take it: Body Slam 26% / Shadow Ball 31%"), shown in the intent and shadow lines.
- Scored with `replay --rescore --no-taps --hp` (team from team.json, else party-screen / header names + button move names;
  `--no-advisor` for the old rule): **36/58 agree with the human vs 29/58 for always-shield** over 21 sessions; 11/18 vs 8/18
  on the 4 HUD sessions. 230858 136 s: bot said "Rage Fist would faint you", human took it and lost the Pokémon 7 s later.
- The user saw "shield" calls with no shields left: not in the shadow battler on these recordings (no calls at the 5
  "none left" prompts). Possibly the HUD coach's own shield card (`BattleCoachModel.alertIncoming`, iPhone-era shield count) — check.
- Perception gap seen (230858): the battle header wasn't found for ~10 s after the battle started (Device Hub), so no move
  labels / GO → the opponent's clock started late (first throw 27–37 energy short; clamps at the throw).
- Opponent names now fall back to a prefix ("Gourgeist" → "Gourgeist (Average)"), in the catalog and the advisor.

## Throws from the engine + boost-aware shields (2026-11-20, latest)
- `ShieldAdvisor` → **`Engine/BattleAdvisor.swift`** (`shield` + `charge`; `ShadowBattler.use(advisor)` sets both hooks).
  `ShadowBattler.Situation` is the shared state (opponent energy / fast move / phase / seen moves, our energy / ready moves,
  shields, HP shares).
- **Throws** (`charge`): every 0.25 s while a move is ready, the 1v1 is rebuilt and `ActionLogic.decideAction` says throw or
  hold; reasons "lethal", "you'd faint first", "bait before X", "N% of their HP", holds "build to X", "stack energy for X".
  A charge call that starts as a hold records when the bot would have thrown (`botAt`, "then +0.38s throw …"); inferred human
  throws now carry the buttons-hide time as `humanAt` (≈0.3–1.4 s after the actual tap). **Throw timing is off**
  (`optimizeMoveTiming = false`): it needs the opponent's fast-move phase, which is only assumed — measure it first.
  Scored on the 4 HUD sessions: engine 13/25 agree vs the old "hardest hitter at once" 16/25 — mostly the engine holding
  for the bigger move (Crustle builds to Rock Wrecker; the human fires X-Scissor). Agreement isn't correctness; needs outcomes.
- **Shields** (`shield`): each affordable candidate is played on both ways from their throw with `ShieldSearch` (both
  sides optimal after); sim decides if it's ≥ `shieldMargin` (50, a guess) either way; close → a boost (self atk+ / our def−,
  certain) is tanked ("tank Rage Fist 41%, save the shield for what follows"), else `wouldShield`; lethal always shields.
  Agreement: 11/18 on the HUD sessions (same as wouldShield-only, different calls), 31/58 overall (wouldShield-only 36/58,
  always 29/58) — the older sessions' teams are inferred. The 1v1 sim values shields only within this matchup.
- Replay CLI links the engine (incl. ShieldSearch); inferred teams take each Pokémon's two most-seen button moves while it
  was out (no more cross-Pokémon move mixing). Move names compare with `EnergyTracker.sameMove` ("ROCKWRECKER" = "Rock Wrecker").

## 3v3 shield rollouts (2026-11-20, latest)
- User's point: "lethal → shield" isn't a rule; letting a Pokémon faint so the next one farms down the opponent (who just
  spent its energy) can be the better line. **`BattleAdvisor.shieldByRollout`**: at each throw at us (the "Attack incoming!"
  banner, ~1.3 s before the offer) the HUD runs, off the main thread, for each move they could afford: the rest of the battle
  from *shielded* vs *taken* (a KO brings in the best of our others) through `ThreeVThreeBattle` with the learned shield /
  switch / farm policies, against `rolloutSamples` (32) opponent teams completed from the meta (`BattleCoach.completedOpponentTeam`,
  pool = top-40 ranked); same sampled teams for every option; blended score as `BattleCoach.Option`; shield if ≥ `rolloutMargin`
  (0.03, a guess) better. Reasons like "take the KO, Lapras comes in: Rage Fist 90 vs 92". Replaces the quick 1v1 call when it
  lands (`ShadowBattler.takeRolloutRequest` / `refineShield`); the replay runs it inline (~5 s per session).
  `ThreeVThreeBattle.startingStatBuffsA/B` added so a boost carries into the rollouts. Fainted benched opponents (bar last seen
  empty) are left out. `--no-rollouts` for the 1v1 version.
- Agreement with the human: HUD sessions 11/18 (same as the 1v1 hybrid), all 21 sessions 25/58 (1v1 hybrid 31/58, always 29/58;
  old sessions have inferred teams and are GL NPC battles). Sensitive to state errors (a fainted opponent left in at 1 HP
  flipped a call from 88-vs-8 to 9-vs-27). The CLI loads the policy nets from Resources (no app bundle).
- Next for shields: score by outcomes, not agreement (did the line the bot wanted win?); `rolloutMargin`/samples untuned.

## Opponent Check → shadow coaching (2026-11-20, latest)
- The HUD passes Opponent Check's opponents to the shadow battler (`ScreenCoachSource.setOpponents` →
  `ShadowBattler.setKnownOpponents`, `KnownOpponent`): exact species/form, moveset, shadow → the shield / throw / rollout sims
  build the opponent from it (`BattleAdvisor.opponentPokemon`); a fast move **picked by hand** (`OpponentCheckView`'s
  `userSetFastMoves`, new `onConfirmedFastMoves` callback) is certain in `OpponentTracker.knownFastMoves` (that candidate takes
  all the weight, so its energy count is the estimate). Unconfirmed HUD fast moves are only the rankings' default, so the
  opponent model's belief still wins there. HUD recordings save `opponents.json` (Opponent Check at the end); the replay
  applies it. Our side already came from the HUD team (with IVs).
- Not done: the HUD coach's own inputs from the trackers (item 5 below) — the reverse direction.

## Voluntary switches + forced picks (2026-11-20, latest — item 4)
- `BattleAdvisor.switchAdvice` (HUD, background, every `switchAdviceInterval` 5 s or when either side's Pokémon changes, while
  a switch is possible: buttons up, `switchReadyIn` 0, bench non-empty): stay vs each bench Pokémon through 3v3 rollouts
  (`score(Line)`, shared with the shield rollouts). **A switch pays tempo**: the switch-in takes
  `ThreeVThreeBattle.switchTempoFastMoves` (3) of their fast moves and they gain that energy — `BattleCoach.advise` (the HUD
  coach) leaves this out and called "switch" almost every time (1/14 agreement). Switch if ≥ `switchMargin` (0.06) better.
  Calls: "switch to X (X 70 vs stay 62)" open 10 s; a human voluntary switch (SwitchTracker `lastVoluntarySwitch`) closes
  it, or logs "would stay; you switched" against recent stay advice.
- `BattleAdvisor.forcedPick`: at the forced prompt, the best of the others by rollouts (no tempo cost); replaces "first option".
- Our benched HP for rollouts: the HP bar from when it was last out, else the median of its switch-card reads (cards are
  noisy: 0.28–1.0 for the same full-ish Pokémon).
- **Scores over the 11 HUD sessions (real teams)**: throws 32/64 (old rule 34/64); shields — 1v1 hybrid 30/44, 3v3 rollouts
  everywhere 20/44 (= always-shield 20/44), **rollouts only when a candidate would KO us 28/44 (shipped:
  `rolloutsOnlyForKOs`)**, of the 6 KO calls 2 agree; forced picks 4/10 (first option 5/10); voluntary switches 0/14 (the
  human switches far more often than the bot; mostly "would stay, you switched"). Agreement isn't correctness — next is
  scoring by outcome.
- Session 235136-HUD has no frames (replay: noFrames).

## HUD coach fed from the trackers (2026-11-21, overnight — item 5)
- `ShadowBattler.tracked` (our active by name + button moves, our HP bar, benched HP, their active + HP) →
  `ScreenCoachSource.onTracked` → `BattleCoachModel.setTracked`: our active by charged-move overlap (nickname-proof), HP for
  both actives and our bench in 0.05 steps (so each hit doesn't re-run the coach). Faints still come from the coach's own
  "alive drop + new active" fallback. Replay summary: "Tracked state for the HUD coach (every 10 s)".
- **Benched HP = the HP bar from when it was last out, else full.** The switch cards' HP read is biased low (a full
  Blastoise read 0.34–0.66), so cards aren't used for HP at all. With that, shields 30/44 on the 11 HUD sessions (KO-only
  rollouts, = the 1v1 call's best).
- HP-bar misreads still happen (Marowak 7% then 51% ten seconds later in 000844).

## Throw timing from the HP bar; KO race (2026-11-21, overnight)
- **Fast-move phase measured**: drop times mod the believed move's duration cluster for 1.0 s moves (139/244 in 0.1–0.4 of
  the cycle vs ~98 uniform), weakly for 1.5 s, not for 2.0 s; consecutive drops in a stretch fit a whole number of moves
  105/230 vs ~62 by chance. So `OpponentTracker.fastMoveRemaining` is now **only given when locked** (last two drops a whole
  number of moves apart, ±0.15 s): time until the next hit from the last drop; otherwise nil, and `BattleAdvisor.charge`
  turns the engine's throw timing on only then. Fires rarely (3 calls on the HUD sessions); throws still 32/64.
- **KO race** (user: "farming to a big move when they'd KO you first"): when the engine holds with a move ready,
  `koRace` compares our time to the dearer move ((moves needed + 1) × cooldown) with their time to KO us (fast moves alone,
  or with no shield a charged move they'll reach); if they win, throw the hardest ready move: "you'd faint before Rock
  Wrecker (~0s vs 2s)". Checked on a constructed case (Crustle 40 energy vs Lickilicky at 40 energy, no shields: throws at
  10%/25% HP, holds at 40%/100%); never triggered on the recordings. The HUD coach's no-shields tip got the same caveat.
- Replay summaries: "phase … drops" histograms and "drop gaps on a whole number of moves".

## Scores so far and a first outcome signal (2026-11-21, overnight)
- A throw call beaten by their throw within `reactionTime` (1 s) now counts as unknown, not "differ" (the human couldn't act).
- **11 HUD sessions (10 with a result: 7 wins, 3 losses)** — agreement with the human: throws 32/55 (16 unknown), shields 30/44,
  forced picks 4/10, voluntary switches 0/14.
- Agreement by result (before the reaction-time change): throws 33% in losses vs 57% in wins; shields 58% vs 72%. Suggestive
  that departing from the bot's throws goes with losing, but 10 games is far too few; keep recording with Read Screen → Record.
- The app container's Recordings folder isn't readable from tools (sandbox): sessions have to be copied into `recordings/`.
- Forced picks: the prompt's options (all seen while it's up — the last reads can miss one) are who's left; without a party
  screen the tracker pinned a faint on slot 0 (230858). The human's pick is the next header name that's one of the options
  (mid-animation text like "SPICETI" no longer counts). Stay advice within 1 s of a detected switch isn't scored (header lag).
  Now: forced 4/10, switches 0/7.

## Driving v1 (2026-11-21 — plan phase 6), built, NOT run live yet
- **`ShadowBattler.plannedAction(at:)`** (Foundation; replays log it under "Bot taps if driving"): shield answer while the offer
  is up → forced pick (waits ≤ 1.5 s for the rollouts' choice, taps the option's x at y 0.87) → a throw (the advisor's move
  if ready, else the plain choice) → a voluntary switch the advice wants (card 0.906 × 0.608 / 0.698, timer clear) → else
  fast moves (open field 0.45 × 0.5) while the buttons show; nil during animations / menus / out of battle.
- **`Store/BattleDriver.swift`**: Read Screen → **"Drive"** toggle. Session input (`beginInputSession` / `tapInSession`), one
  action at a time; fast-move taps every 0.2 s; the same action (by `Action.key`, not coordinates — a prompt option's x
  drifts) not repeated within 2.5 s; every tap is also `shadow.click`ed so the trackers know at once (the window-click
  monitor's copies are ignored while driving, still logged when recording). **Charge-up minigame**: after the button tap,
  0.6 s, then one continuous circling stroke (`ScreenScanner.strokeInSession`, centre 0.48 × 0.62, r 0.15 × 0.12, ~0.4 s/lap)
  until "EXCELLENT…" or "… used …" shows, or 7 s — measured from the human: one 5–6.5 s stroke in x 0.3–0.65, y 0.45–0.8,
  NICE → GREAT → EXCELLENT ~1.5–2 s apart. **Esc** stops (global key monitor); stops at the result screen; input errors stop it.
- Unknowns for the first live run: whether a synthetic stroke charges the meter like a human's; tap latency through
  Device Hub vs Mirroring (Mirroring measured 140 ms); whether fast-move taps on open field ever hit something (they
  avoid buttons, cards, header); the bot never re-queues the rematch / party select (stops at the result).

## First live driving + fixes (2026-11-21)
- User drove two battles (113608, 113833): "worked ok". Problems reported and fixed:
  - **CMP ties**: both throw, they win → their move first. Driver: a pending throw survives their move; the stroke stops
    when their shield prompt shows, the prompt is answered, and the stroke restarts 1.5 s after it's gone (until our
    "<our name> used …" banner / EXCELLENT). Shadow: their prompt within 1.5 s no longer closes the call — it waits for our
    banner or the energy drop: "threw X after theirs (lost CMP)", else "held".
  - **Doomed swap** (two left, no ready move, they KO ours before it reaches one): switch even into the lock — no farm for
    them, and its HP comes back as a sac (`BattleAdvisor.doomedSwap`). Switch advice is re-asked as our HP crosses tenths
    (HP in the matchup key). One bench card → tap it even when the roster names are unknown.
  - **Not worth waiting**: the engine held Hydro Cannon "to build to Skull Bash" (lower damage per energy); a hold is now
    overridden when a ready move's DPE (vs this opponent) ≥ the dearer move's.
- 15 HUD sessions: throws 51/76, shields 41/60, forced 5/13, switches 2/28 (more switch calls now; mostly "would switch, stayed").

## Minigame gestures, undercharge, fast-move and shield fixes (2026-11-21)
- **Charge-up gestures per type**: bubbles differ by type (water streams in from the upper right; fighting: small solid red
  discs with a white fist). `bubbles --strokes` extracts the human's gesture per throw from Mirroring recordings (button
  tap → our "used" banner, lifts included; 49 gestures, 12 types, nearly all EXCELLENT; human starts 0.4–2.9 s after the
  tap, ends 7–8 s after). The quickest-to-EXCELLENT per type is in `Resources/minigame_strokes.json`; the driver replays it
  (`ScreenScanner.gestureInSession`) by the move's type, then the circle; unknown types (electric, fire, poison, dark,
  ghost, fairy…) get the circle only. `BubbleReader` (white type icons) finds bubbles but also NICE! letters / glows; on
  human strokes no better than chance as a predictor — not used. Next: per-type gestures for the missing types (record a
  few throws of each through Mirroring), or a better bubble reader (static-blob and rating-text exclusion, motion).
- **Undercharge**: a lethal throw with half its damage still lethal (`underchargeShare` 0.5, a guess) stops at NICE! —
  only when they can't answer: with a charged move ready or one fast move away (a CMP tie, or theirs during our minigame)
  it's a full charge ("lethal — full charge, they can throw"). On 15 HUD sessions: 13 lethal throws full charge, 1 undercharged.
- **Fast moves not tapping** (user): a charge tap that didn't throw left `thrownSlot` set (all actions blocked, a 15 s
  stroke) — now buttons still up 1.5 s after the tap ⇒ `throwDidNotGo`; the driver makes the phone's window key at start
  (`focusMirroringWindow`; a click on a non-key Device Hub window can just activate it); fast moves also when only the HP
  bar is seen (buttons' names not read yet).
- **"Everything is a bait"** (user): mixed candidates now get odds (`BattleAdvisor.throwOdds`): same cost → the most
  damaging (super effective); else the nuke 40% +30% if the cheap one was already thrown this battle, +30% if they sat on
  the cheap one's energy ≥ 2 fast moves, +30% if they came in < 12 s ago (snipe), ≤ 90%; shield if the shield-worthy odds
  ≥ 50%. 3v3 rollouts with no clear difference no longer decide (tie ⇒ 1v1 call). Shields 43/60 on 15 HUD sessions.

## Minigame: steering at the bubbles (2026-11-21) — built, not run live
- User: water missed bubbles with the recorded gesture too (bubbles vary per throw), so the stroke now **steers**:
  `ShadowReader.readBubbles` runs `BubbleReader` on each frame during the stroke; `BubbleTracker` drops white patches
  that don't move (3 of the last 5 frames within 0.025) and our own finger (trail head / touch ring within 0.08 of the
  cursor), leads each bubble 0.25 s along its motion; `ScreenScanner.steerInSession` holds the mouse down and each 16 ms
  moves ≤ 0.025 of the window toward the nearest target, or toward the recorded gesture / circle when none.
  `strokeInSession` / `gestureInSession` removed. Rating text (y 0.26–0.34, x 0.3–0.7) is excluded in the reader.
- Offline (`bin/bubbles`, now scoring only detections away from the human's finger): water 40% of detections on the
  human's next-0.6 s path vs 15% random (real signal); fighting 37% vs 31%; Lapras/Blastoise 013333 17% vs 20% (noise).
  Looser white thresholds didn't help. **The first two driven battles (plain circle) got EXCELLENT on all 10 throws**
  (`tools/practice-battler/minigame_ratings.py <sessions>`: best rating per throw), water included — so the fallback
  when no bubble is seen is the circle again (`BattleDriver.followGestures` off). Next: judge on the user's new driving recordings (did the bot reach EXCELLENT?
  "NICE/GREAT/EXCELLENT" per throw is in readings), and a stronger detector (the discs' rims, colour per type).

## Minigame scores by build; per-type ellipse; HUD UI (2026-11-21)
- `minigame_ratings.py` over the 47 sessions (best rating per throw of ours): **you 92/99 EXCELLENT (93%)**; bot with the
  plain circle **30/35 (86%)**; bot replaying your gesture **8/13 (62%)** (worse — dropped); **steering: not driven yet**
  (the sessions after 13:14 UTC were played by hand). Bot misses were mostly Sparkling Aria (water): the bubbles stream in
  high on the right (y 0.3–0.45) while the circle sat at y 0.62 ± 0.12.
- The fallback circle is now an **ellipse per type** from the human's strokes (centre, 1.2 × spread; `ellipse` in
  `minigame_strokes.json`; water 0.55 × 0.59, r 0.20 × 0.16; ground low and flat 0.48 × 0.80, r 0.27 × 0.06); unknown
  types the old circle. Steering still overrides when bubbles are seen.
- **HUD UI**: the "Bot would" card is the coaching (first in the bar, action large and tinted by kind, reason under it,
  a pointer to Read Screen when off); the matchup coach's `CoachBanner` only where there's no Read Screen (iOS / App
  Store). The team list is back in the list column (always open; the split view's sidebar toggle hides it).

## Device Hub compact layout broke the crop (2026-11-21, fixed)
- Session 164203: Device Hub in a new compact layout (window 410×879 pt, pure white canvas, phone frame reaching ~96% of
  the width, frame band ~36 px of 820). `measureFramed` sampled the canvas at 0.95 w (on the phone) and capped the band at
  4% of the short side — no screen found, so nothing was read and the bot never drove. Now: canvas sampled 4 px from the
  right edge, band ≤ 6%. Replay: header found on 58% of frames, crop 73/71/146/145 px; older sessions unchanged.

## Bubbles at 30 fps; steering log (2026-11-21) — built, not run live
- User: bubbles still missed a lot ("they're moving"). The steering had in fact never run (164203's crop failed), but
  the lag was real: 10 fps + ~50–90 ms read + ~140 ms input ≈ 0.3 s behind bubbles moving ~0.5 screen/s.
- Read Screen's stream now runs at **30 fps**: `ShadowReader` does the full read (header, buttons, text) only every
  `fullInterval` (0.095 s, the old 10 fps) and the bubbles on every frame while a stroke wants them; the recording still
  writes 10 fps. `BubbleTracker` measures motion against the frame ~0.1 s back (several frames, less noise), static =
  near a detection in most frames of the last 0.3 s, lead 0.25 s.
- **`strokes.jsonl`** in HUD recordings: every ~50 ms of each stroke, uptime, move, cursor, chosen target (window
  fractions) and live targets; each stroke starts with `{"startUptime": …}`. Next: drive with Record on, then measure
  per throw whether targets existed, how close the cursor got, and the rating (`minigame_ratings.py`).

## Tap reliability (2026-11-21)
- Shield taps sometimes didn't register: the driver tapped once and told the shield tracker, so it never retried; and the
  offer's text is read before the icon takes taps. Now the answer waits `offerSettle` 0.35 s after the offer, isn't fed
  to the tracker as a click (it settles from the prompt going / the count), and is retried every 0.7 s while the offer
  is still up, ≤ 3 taps per offer.
- Snipe throws right after a switch didn't go (buttons show before the game takes a throw): a throw waits until the
  buttons have been up `buttonsSettle` 0.4 s (`EnergyTracker.shownFor`).
- No fast-move taps while a throw's minigame is pending (only the stroke touches the screen); stroke limit 8.5 s.

## Get Ready start, Cramorant, sticky steering (2026-11-21)
- **Stroke starts on "Get Ready!"** (read ~200× in the recordings), 0.4 s after it; 2.5 s fallback after the tap / their
  prompt with buttons gone and no prompt. No taps while waiting (except a shield answer or forced pick). Fixes spinning in
  the middle when they won the tie or the tap didn't take (the old 0.6 s timer).
- **Cramorant** (user: should have farmed it down; it threw into the catch and fainted): `ShadowBattler.preyHeld` from their
  "used Surf/Dive" banner (cleared after our unshielded hit, ~8 s later by the shield count); the advisor builds the opponent
  with `startGulpMissileForm`, and holds "Cramorant's catch would faint you: farm it down" when 15% max HP + 1 ≥ our HP,
  they have no shield, and they wouldn't KO us first. 170606 at 154.6 s now holds (the bot threw and fainted).
- **First steering logs** (170129, 170606): chasing a target 60–85% of a stroke on water/ice, but the cursor stayed
  0.11–0.15 away — it re-picked the nearest every step and skipped anything within 0.08 of the cursor, turning away just
  short. Now **sticky**: one bubble until within 0.05 (a hit; ignored 0.5 s), our trail excluded by the cursor's path over
  the last 0.5 s (not a fixed radius). Ratings in those two sessions: 5/9 EXCELLENT (GREAT otherwise).

## Session 180233 fixes (2026-11-21)
- **Stuck on a "ready" move that wasn't**: a misread ring latched for the whole showing, and each retry failed. Now
  `throwDidNotGo` forgets that slot's ring (`EnergyTracker.forgetReady`) and a throw also needs `energyAllows` (the
  energy estimate covers the cost, when known).
- **Seed Bomb not shielded** (22.4 s): with both shields, a likely hit ≥ 40% of current HP (`bigHit`) is shielded
  ("two shields: Shadow Ball 46% is too much to take") — the 1v1 sim, which doesn't value this Pokémon's HP for later, took it.
- **Crustle's last shield** (137.3 s, "super red", nothing to do vs Exploud): `doomedEvenShielded` — shielded, they'd still
  KO it before its cheapest move, and its fast moves would do < 15% of their HP — with others still alive: save the shield.
  It hadn't fired because Exploud read at 7 HP: **our own bar was seen at x 0.35 during the camera swing and taken as
  theirs** (74% → 4.5%). `HPTracker.theirBarX` now starts at 0.40, and a bar there that matches our level (±0.015) and is
  far from theirs (> 0.1) is ours.

## Learned shield net vs the rules (2026-11-21) — rules kept
- `replay --shield-net` (`BattleAdvisor(shieldsByNet:)`): the bundled `ShieldPolicyNet` (trained in rl/ on the sim's
  ShieldSearch oracle) decides per affordable move on the state after their throw (`ShieldObservation.capture`, battle clock
  set from "GO", opportunity = throws at us so far), combined with `throwOdds` (shield if the shield-worthy odds ≥ 50%).
- On the 20 hand-played HUD sessions: **rules 61/90 (68%), net 54/90 (60%)**; rules + 3v3 rollouts 60/90, net with
  rollouts 54/90. Where they disagree the rules matched the human 12×, the net 5×; the net also shields the doomed Crustle
  (180233, 137.3 s). The net never saw these situations' misreads or the "save the shield" judgement. Not used live.

## Shield net v2: 3v3 rollout labels + back-line context — shipped (2026-11-21)
- Why: the old net copied ShieldSearch (1v1, full info, no value for later Pokémon) — so it shielded doomed Pokémon,
  and Party Finder's "AI play" sims assumed opponents shield like a 1v1 oracle (a likely part of "team suggestions don't
  work live").
- `rl/generate --shield3-gen N [--seed s] [--shield-weights base] [--min-gap 10]`: every shield decision in a 3v3
  (`ThreeVThreeBattle.shieldDecisionHook`) is replayed forced shield / no shield; label = the better final rating for that
  side; gaps < 10 dropped (~29% of decisions kept, ~50/50 balance vs the old oracle's 76/24). 300 teams: 241k decisions,
  70k labels in ~50 s. `train_shield.py <dataset> [out]` reads `<name>_meta.json`.
- Features: the 24 1v1 ones + `ShieldObservation.contextNames` (others alive each side, our others' HP), passed by
  `ThreeVThreeBattle` and the live advisor; zeros in a 1v1. `ShieldPolicyNet` loads either layout (`usesContext`).
- Expert iteration, 3 rounds (base = previous net). `--shield3-eval` (80 held-out teams, 6320 games, each side both ways)
  vs the old net: round 1 (no context) 51.0%; with context 53.4% / 54.9% / **56.0% (mean rating 559.7)**; round 3 vs 2: 51.1%.
- Human agreement (20 hand-played HUD sessions, 90 shield calls): old net 54, rules 61, round 1 52, round 2 57,
  **round 3 63 (70%)**; + the doomed rule 63; + the two-shields big-hit rule 58 (that rule is off with the net).
- Shipped: round 3 → `Resources/shield_policy.json` (also used by Party Finder's learned shields, the HUD coach and 3v3
  sims; old one kept as `rl/data/shield_policy_v1.json`). The live HUD shields by the net after the doomed rule
  (`BattleAdvisor(shieldsByNet: true)`; no 3v3 shield rollouts then). Seed Bomb at 180233 22.4 s: the net takes it.
- rl/build.sh leaves out the practice battler's Engine files (they need the app's screen readers).

## What's left (2026-11-20 list, superseded by the 2026-11-23 section at the top)
1. **Opponent model** — first version done (above). Left: score how early throws are predicted, feed `observedFastMoves`
   in, run live. Original notes:
   - Fast move candidates: the species' fast moves (game master), ranked by usage (rankings), narrowed by the coach's
     effectiveness-label inference (`BattleCoachModel.observedFastMoves`) and by damage: our HP lost per hit (HPTracker
     drop amounts) vs `DamageCalculator` for each candidate; also by count/timing consistency (below). Their move's
     animation identifies it too, but reading that is hard — not planned.
   - Phase: after every charged move both sides' fast moves restart when the buttons come back, so their hits land at
     k × cooldown from that moment (bar drops can't time it alone at 10 fps — measured).
   - Energy: fast moves landed (HP lost to fast moves ÷ the candidate's damage, or elapsed time ÷ cooldown since they came
     in / last threw) × energy gain, minus their throws (shield prompts). Validate on recordings: predicted energy ≥ their
     move's cost at each of their throws, and how early.
   - Feed it to the coach: `BattleCoachModel.Inputs.opponentEnergy` (the State/rollout plumbing exists).
2. **Sim-driven throws**: build a `Battle` from tracked state (both Pokémon from team + opponent reading, HP, energy, shields,
   cooldown phase) and call `ActionLogic.decideAction` — hold for timing, throw when about to faint / lethal / outpaced,
   bait via `wouldShield`, DP sequencing. Calls should say why ("hold: timing", "throw: you'd faint first", "bait with X").
   Needs the HUD (team known); the recorder keeps the simple rules. Score against the recordings (`replay --rescore`).
3. **Shields**: `ShieldPolicyNet` (or `ActionLogic.wouldShield`) with the incoming move inferred from opponent energy + moveset.
4. **Voluntary switches**: from `BattleCoach` advice (now energy-aware), respecting `SwitchTracker.switchReadyIn`.
5. **Coach inputs from the trackers**: HP from HPTracker, faints from the Pokémon-left drop (trainer battles have no faint
   message), active Pokémon from SwitchTracker — the HUD coach still relies on the iPhone-era inputs.
6. Then **driving** (plan phase 5): input session + tap targets are measured; latency ~140 ms on Mirroring.
- Smaller: STAB for the throw choice (species types), switch-card readiness (clock-wipe angle), phone taps in Device Hub —
  untested whether physical touches show rings.

## Built and working (validated offline on recordings)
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

## Energy module (2026-11-20)
- **Buttons**: one charged move ⇒ a single button **centred at x 0.5** (the reader sampled 0.31, so single-move Pokémon read
  garbage before). Centres now come from the move-name labels (`MoveLabel.buttonX` snaps to 0.31 / 0.5 / 0.69;
  `slot` is 0 unless x > 0.6). Move names must be in capitals (`MoveLabel.isMoveName`): drops the forced prompt's names,
  garbled "SUPER EFFECTIVE", "NOT NOW", "CANCEL", "DONE".
- **Fill** (`ChargedButtonReader.fillLevel`): the fill's top is a straight horizontal edge, so each row is scored by how many of
  9 columns step up in brightness across it; the best-supported row wins. No such row ⇒ empty, or full when the disc's inside is
  ≥ 30 brighter than the darker quarter of the scene around it. Outliers vs the 5-frame median fell from ~14% to ~4% of readings
  (`bin/buttons`). Fill is linear in energy: 9-energy plateaus read .24/.46/.68 on a 40-cost button, .18/.34/.50 on a 55.
- **Ready** = the white ring **or the move name turning white** (≥ 40 white px in its band, y 0.94–0.985, on a 648-px-wide
  screen). The ring alone missed 12 of 65 throws (glow / swipe trails break it).
- **A full button isn't ready yet**: it sits full for up to ~1 s before the name lights and the button swells; taps in that
  gap only fast-move (seen on Keldeo, 20.0–20.7 s of 012920).
- **EnergyTracker** (Engine/EnergyTracker.swift): per-slot median of the last 5 frames, energy = fill × cost (costs by name,
  fuzzy), a full button only a floor (dropped when an unfilled cheaper one is beside it), never falls while the buttons show,
  `isReady` (latched ring/name, until the buttons hide), `isCharged` (energy ≥ cost — up to ~1 s ahead of ready),
  `energyIsLowerBound` (all buttons full: energy above the dearest cost doesn't show), `noteThrow(slot:)` (caller knows it threw).
  Energy is kept **per Pokémon by its move set** — the buttons change at a switch at once; the header name lags up to 4 s.
- **Validated on all 14 sessions** (taps on a charged button; players spam them while charging so the throw is the first
  tap after ready): **ready 65/65 at the throw, 0 false in 320 taps that did nothing**. Energy after a hide vs expected
  (our throw: −cost; theirs: unchanged) +7 on average ≈ one fast move landing before the first re-read; bigger gaps are fast
  moves landing on frames with no header. Which tap threw is ambiguous within ~0.5 s (the buttons go 0.3–1.4 s after it).
- Opponent energy is not done (needs their fast move; `TempoTracker` is only the switch timer).

## Shadow mode v0 (2026-11-20)
- **ShadowBattler** (Engine/ShadowBattler.swift): owns the three trackers, decides at each choice and logs a `Call` with what
  the human did (charge: tap on a ready button; shield: icon / NOT NOW / nothing; forced switch: the option tapped).
  Policy is the plan's dumb bot (cheapest ready move at once, shield while shields last, first option after a faint) —
  `decideThrow` / `decideShield` / `decidePick` are where `ShieldPolicyNet` / `BattleCoach` go next.
- Runs in replays (summary section "Shadow calls") and **live**: Battle Recorder → "Shadow mode" toggle. `ShadowReader`
  (Store/ShadowReader.swift) reads each captured frame on its own queue (drops frames while busy); the panel shows the
  current intent and the latest calls; `shadow.txt` is saved in the session folder. **Built, never run live.**
- Over the 14 recordings (dumb policy vs the human): charge 87 calls — the human threw 68 (42 the same move, 26 the other one,
  usually the dearer, e.g. Rock Slide over Body Slam) and held 19 until the buttons went; shield 17 of 36 agree (always-shield
  vs the human's choices); forced switch 4 of 8. The human threw a median ~0.3–1 s after ready when spamming, 1–4 s on the
  11-19 sessions. Disagreements are policy, not perception: every call lines up with a recorded tap or a hide.
- Full replays after these changes: switches still 24/24, shields 36/36, ready 65/65 (0 false in 321).

## Throw choice, outcomes without taps, touch rings, HUD from the Mac's screen (2026-11-20, later)
- **Throw choice**: the hardest hitter of the ready moves — base power × the game's label under the button (SUPER EFFECTIVE
  ×1.6, NOT VERY ×0.625), the cheaper within 10%. Fixed the user's Discharge (SE) vs X-Scissor case. Remaining charge
  disagreements are mostly STAB / preference (Rock Slide over Body Slam): species types aren't used yet.
  **Baits**: while the opponent has a shield (unread counts as yes), a ready move cheaper than that pick goes first and the
  call says so ("Bait with BODY SLAM"); at 0 shields no bait. On the recordings this fires 6 times (3 agree).
- **What the human did, without any taps** (`ShadowBattler.resolveOutcomes`): a shield from the shield count / BLOCKED settle;
  a throw from the buttons hiding with no shield prompt for us within 1.5 s, then the "… used <move>!" banner, the only ready
  move, or the energy drop (≈ cost) once the buttons are back; a forced pick from the next Pokémon in. `replay --rescore
  --buttons --no-taps`: shields 21/19 and forced picks 6/4 identical to the click run; charges 92 of 104 resolved (4 are
  charged-move priority ties — read as "their move came first" — and 6 have both moves ready with no banner; the 11-19
  sessions never show "used" banners).
- **Touch rings** (`Services/TouchRingReader.swift`, `TapDetector`, `bin/taps <session>`): every tap through Mirroring /
  Device Hub shows a white ring ~0.2 s after the click (r ≈ 0.045 W, growing ~0.02 W per 0.1 s, gone by +0.4 s). Hough
  vote + support / thin-stroke / hollow checks: ~68% of clicks found, ~75–80% of detections real. Not good enough to drive the
  trackers (`--video-taps`: switch-panel taps 0 found — white ring on the white panel; shield taps on the lilac icon missed),
  so outcomes are the source of truth and rings are only a timing hint. **Untested**: whether physical taps on the phone show
  rings in Device Hub at all.
- **Battle HUD from this Mac's window** (`Store/ScreenCoachSource.swift`, `Views/ScreenCoachViews.swift`, BETA_SCAN): "Read
  Screen" in the HUD reads iPhone Mirroring or Device Hub with `ShadowReader` and hands snapshots + opponent readings to the
  HUD's `PhoneLinkServer` (`receiveLocally`) as if the iPhone app had sent them; a "Bot would" card (shadow calls) sits at the
  top of the coaching column. Built, **not run live**. The live replay vs live `shadow.txt` check on two user sessions: same
  calls within 0.05 s.

## HP bars and banked energy (2026-11-20, latest)
- **HP bars** (`Engine/HPTracker.swift`, `bin/hp <session>`): our bar starts at the left edge, theirs right of it at x ≈ 0.50–0.65
  (camera / Pokémon size; the camera swings on throws, so position is only a guide). Fixed the reader dropping a bar right
  after a hit: the HP just lost shows as a bright orange segment that drains away (now skipped; the fill alone is HP).
  Found on 50–90% of normal-view frames. **Fast-move cadence from bar drops doesn't work at 10 fps**: 68% of gaps fit a
  0.5 s grid vs ~60% by chance. Instead: phase from the charged-move resume (both sides' fast moves restart when the buttons
  come back), and their fast-move count from HP lost ÷ the sim's fast-move damage. Not built yet.
- **Banked energy in the coach**: `BattleCoach.State` / `BattleCoachModel.Inputs` have per-Pokémon energy, seeded into the 3v3
  rollouts (`ThreeVThreeBattle.startingEnergyA/B`, which used to reset everyone to 0). The HUD's Read Screen feeds ours from
  `EnergyTracker.energies` (matched to team members by charged-move names), so a benched Pokémon with a full move counts in a
  switch call (the user's case). Opponent energy is still unknown (left empty). EnergyTracker clears on "GO".

## Tools
`tools/practice-battler/build.sh` → `bin/replay <session>` (writes readings.jsonl / replay-summary.txt), `bin/hud`, `bin/view`,
`bin/buttons <session> [from to]` (re-reads only the charged buttons, prints fills + an outlier score),
`bin/taps <session> [from to]` (touch rings → taps, scored against the recorded clicks),
`bin/hp <session> [from to]` (HP bars re-read at full precision, drops per side, cadence fit per opponent stint).
`bin/replay --rescore [--buttons] [--video-taps | --no-taps] <session>` re-runs only the trackers / checks / shadow over the saved readings.jsonl
(and with `--buttons` re-reads the buttons from the frames) — ~1 s instead of ~6 min; use it to tune trackers.
**Run full replays one at a time**: with two replay processes at once Vision returns no text at all (no error), and the
readings.jsonl it writes then have no move names / prompts — that silently broke rescoring once.
Note zsh doesn't word-split unquoted variables: pass frame numbers directly or use `${=VAR}`.
`bin/formprints --export <out> [--box l,r,b] [--label "<s>:Name[@CP]=id"]… <sessions>` (sprite prints per clean frame),
`--eval [--accept d --margin m] <exports>` (species-pair / same-name form votes), `--write <gallery> --names a,b <exports>`.
`bin/replay [--gallery f | --no-gallery]` votes with the seed by default; full replays write `"sprite"` lines that
`--rescore` reuses. In zsh quote labels: `$S:Palkia` is a history modifier (`:P`) and mangles the argument.

## Key finding for the switch module (validated on every recorded card tap)
**Bench cards are always the bench in *party order*, skipping the active Pokémon and any fainted one.** Party order = the party
select screen left→right (names at y≈0.80, x≈0.23 / 0.50 / 0.76; title "CHOOSE YOUR PARTY"; lead = leftmost). After a faint only
one card is left. The forced-switch prompt lists options in the same order. So identity needs only the party roster —
no portrait matching. Card centres: x≈0.906, y≈0.608 (slot 0) / 0.698 (slot 1). Forced prompt option positions come from the
OCR'd name lines (x), tap near the name/portrait; the first frames have the panel sliding up from y≈1.0.

Switch cooldown: a voluntary switch 50.5 s after the previous one succeeded, so cooldown ≤ 50.5 s; card probes first look
all-dark at ~46 s (they sample only part of the clock-wipe, so that is a lower bound). Use ~50 s plus appearance. A forced switch does
not start the cooldown (measured, see below).

## Known weaknesses
- Full replays must run one at a time (Vision returns no text with two processes; it silently wiped readings once).
- HP-bar green-fill fallback (used when the outline is hidden by a white Pokémon) can be fooled by green effects; require a bar
  to persist a few frames in the state model.
- Card `lit` is unreliable on some arenas/frames (court lines drawn over cards; hidden cards) — never trust one frame.
- Digits in names come through ("Zamazenta1"), OCR sometimes mangles ("Jumpluft"); match names fuzzily to the roster.
- Dark Device Hub is handled; light and dark are chosen by measuring the canvas. Other phones are untested (13 Pro + 18 Pro done).
