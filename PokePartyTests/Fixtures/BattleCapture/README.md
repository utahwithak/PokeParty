These seven unmodified JPEGs are distilled from local battle recordings. They are
local-only: the JPEGs and provenance.json (source sessions, frame indices, recording
times, SHA-256 hashes) are gitignored and must not be committed. Checkouts without
them skip BattleCaptureRegressionTests.

BattleCaptureRegressionTests feeds these full window captures through the actual
ScreenCropper and Vision OCR / pixel readers. Expected names, CPs, shield counts,
and screen bounds were checked against the visible images. Tests cover:

- Device Hub's dark appearance with its device sidebar open (phone off centre).
- Party selection, matchmaking, ordinary combat, incoming attack, and shield offer.
- The existing centred phone layout in light appearance.
- Observations reaching the trackers and producing shield hints and actions, both
  with the fallback rule and with an injected advisor checking its observed inputs.
- The production BattleAdvisor, using the recorded team and bundled game data,
  producing a shield hint about Mewtwo's Shadow Ball from those same pixels.
- Matchmaking producing no opponent, shield count, or coaching call.

The advisor in the integration test is deterministic; simulator decisions and
coach wording have their own BattleCoachTests, BotDecisionTests, and
CoachNarratorTests. These tests exercise real OCR on macOS under BETA_SCAN and do
not require the ignored recordings directory. Readings-only JSON fixtures cannot
catch crop or OCR failures, so keep local copies of these pixels when pruning recordings.

Fixture loading is asynchronous and eagerly decodes JPEGs on a utility queue.
The nonisolated test suite then receives decoded pixels, avoiding synchronous
ImageIO decoder waits during crop and OCR assertions. Runtime thread
checking remains enabled.
