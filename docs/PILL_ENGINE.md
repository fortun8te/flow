# The pill: how to change it

The dictation pill is one shape that changes into every state. It grows, shrinks and rounds, and its content cross-fades inside it. Notices and cards are states of the same shape, never separate windows.

Read this before touching anything in `Sources/Voice/Views/Pill/`. `scripts/pill` prints every command.

## Where a change goes

| You want to change | Change | Build needed |
|---|---|---|
| A size, gap, speed, opacity or glass value | a row in `PillTokens.swift` (`PillToken`) | no, `scripts/pill set` |
| A sentence on the pill | a row in `PillTokens.swift` (`PillWord`) | no, `scripts/pill set say.NAME "..."` |
| What stands on a state: sign, bars, words, buttons, width | its entry in `PillStates.swift` | yes |
| When a state shows | `PillLookBuilder.face` in `PillLook.swift`, phases in `PillStateMachine.swift` | yes |
| Colours, renderer, edge and shadow of a whole look | `PillSkin.swift` | yes |
| The big cards | `PillCardStyle` (`PillNotices.swift`), `PillChangesStyle` (`PillChanges.swift`) | yes |

If a number is worth changing twice, give it a row in the table instead of writing it in a view. Keep one row per line: `scripts/pill` edits them by shape.

## The loop

1. `scripts/pill tokens live` finds the values (any word filters names and help).
2. `scripts/pill set liveMinWidth 170` tries one. The running Flow follows at once through `~/Library/Application Support/VOICE/pill/trial.json`. Out of range values and unknown names are refused.
3. `scripts/pill compare 47 48` puts the saved pill beside the tried one. `scripts/pill render` draws every state in one picture. Look at the picture. Add `--backdrop light`, `--dock left` or `--dock top` when the change touches size or colour.
4. `scripts/pill film 24-live-words` shows a change frame by frame. Use it for anything that moves.
5. `scripts/pill save` writes the tried values into the table; `scripts/pill reset` drops them.
6. `scripts/pill check` runs the pill's tests.

A trial value stays on the running pill until it is saved or reset. `scripts/pill status` shows what is on.

`scripts/pill studio` is the same thing with sliders, in a window with every state. `scripts/pill studio --picture FILE.png` draws that window unseen (the glass itself is missing there; judge glass in `render`).

All of this runs in `Pill Preview.app` under `~/Library/Caches/flow-pill`. It never listens, records or pastes.

## How it should feel

- Judge every render in the `jet` look: pure black, thin bright rim.
- Never an empty black pill: the bars come in while the shape still opens, the writing wave takes over while the voice lets go (`barQuietInk`, `barWorkInk`), and a frame without the shader shows nothing (`PillMotorTests.neverEmpty`).
- Nothing blinks. How white a live word is depends only on where it stands, never on when it came: no word switches between white and grey. `LiveSteady` holds back what the recogniser doubts about: a change to words that are on the pill waits until two looks agree, older words keep their commas, new words show at once. `PillLiveLine` lets only words that are really new fade in. While the pill grows, the words stand still behind the bars. The microphone level is read by the bars alone; reading it in `PillRootView` builds the whole pill again many times a second. Film it with `scripts/pill film 25-live-doubt`.
- Bars in the middle, and one width from the first moment to the last.
- Motion settles without bouncing, in about 0.2 s.

## Files (Sources/Voice/Views/Pill/)

| File | Owns |
|---|---|
| `PillTokens.swift` | The table of numbers and sentences, the trial file and its watcher (`PillTuningWatch`). |
| `PillStates.swift` | Every state: sign, bars, words, buttons, width. |
| `PillLook.swift` | `PillLookBuilder`: phase, hover, notice and dock in, one `PillLook` out. Pure and tested. |
| `PillStateMachine.swift` | `PillPhase`, `PillPhaseResolver` (engine flags to phase), `PillTransitions` (which spring). |
| `PillMotor.swift` | Turns looks into frames while something moves. |
| `PillMorph.swift` | Draws the body, buds and content of a look. |
| `PillSkin.swift` | The skins: colours, renderer, corners, edge, shadow. |
| `PillGeometry.swift` | Docks, the animatable shape and where the body and buds sit. |
| `PillShaders.metal`, `PillBackdrop.swift`, `PillBackdropList.swift` | The glass and the screen behind it. |
| `PillSign.swift`, `PillPrimitives.swift` | Signs, waveform, round buttons, clickable areas. |
| `PillProgress.swift`, `PillWarmth.swift`, `PillHaptics.swift` | The progress glow, warm-up, haptics. |
| `PillRootView.swift` | Gathers the state, anchors the pill to its dock, runs hover and tips. |
| `PillNotices.swift`, `PillChanges.swift`, `PillMenus.swift` | Cards and notices, the changes card, native menus. |
| `PillInspection.swift`, `PillFilm.swift`, `PillStudio.swift` | Renders, films and the Studio. |

`OverlayPanel.swift` places the window, which keeps one size. It takes clicks only where the pill reports something drawn (`updateMeasuredHitArea`), the rest of the window lets clicks through.

## Adding a state

1. A case in `PillFace` and its entry in `PillStates.swift`.
2. When it shows: `PillLookBuilder.face`. For a new phase also `PillPhase` and `PillPhaseResolver`; `PillTransitions` gives it a spring.
3. A scene in `PillInspectionScene.all`, so it is in every render and in the Studio.
4. A test in `PillSystemTests`, then `scripts/pill render NAME` and look.

Only a state that needs its own drawing (a card) touches `PillFaceView`.

## Adding a skin

1. In `PillSkin.swift`, add `static let mySkin = PillSkin(id: "mine", name: "Mine", ...)`, starting from the nearest one, and add it to `PillSkin.all`. Settings and the Studio list skins from there.
2. `scripts/pill render --skin mine` on every backdrop.

Sizes come from the table, so all skins share them; `PillSystemTests` checks that, because hit testing depends on it.

## Rendering

The whole pill is one signed distance field (`PillShaders.metal`): the body, a tip and two buds, blended with a smooth minimum (`metrics.blend`) so pieces bud off with a neck and melt back in. `PillGeometry` holds every piece's frame as one animatable vector, so shape and content spring together. Skins choose a renderer:

- `.plate` (Default): fill, thin edge, soft shadow.
- `.glass`. Clear and Liquid refract a capture of the screen behind the panel (`PillBackdrop`, ScreenCaptureKit, the panel excluded). Without Screen Recording permission they fall back to a system blur and the same rim; Flow never asks for the permission. Jet, the default, is the same glass over one still dark tone (`Glass.tone`, shader `pillSolidGlass`): nothing is captured, so a white window cannot make it milky and nothing can flash. `skin.readsScreen` tells the two apart.

Words only appear once the shape can hold them, and the old words fade out before the new ones fade in.

## Docks

Eight places: bottom, top, left, right and the four corners (`PillDockEdge`, PillGeometry.swift). The panel is pinned at the dock inside the usable screen, and the pill is pinned at the same point inside the panel, so everything grows toward the open side.

## Meeting audio health

While a meeting runs, Stop stays reachable. An input warning takes the space of the Notes label and the clock keeps running. The first warning of each kind also uses the nonactivating corner panel. A new capture session ignores late notifications from the previous one. Live input recovery clears its warning. A gap already written to the file stays flagged for that call.

The capture watchdog distinguishes missing callbacks from silence. An audible remote track with a muted mic needs no silence retry. Continuous quiet on both tracks gets bounded checks after 30, 90 and 270 seconds. The recording path retains the selected microphone and waits for confirmed stream shutdown before replacing it.

Automatic re-transcription yields to live audio and checks the saved row again before committing. For an unchanged failed recording, a subsequent startup can retry after 30 minutes and then six hours, with at most three automatic attempts. Manual transcription stays available.

The `30-meeting-warning` inspection scene and `PillSystemTests` check the warning display. `MeetingAudioTimelineMixerTests` and `RebuildQAMeetingRecoveryTests` cover signal and replay recovery.
