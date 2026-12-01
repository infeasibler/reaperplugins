# Scenery

Scene-based looping for REAPER. A "scene" is any project region — name it whatever you like (create/rename regions directly on the timeline or in the Region Manager). Creating a scene via Scenery appends a new region after the last one, named `Scene N` where `N` is simply the current region count + 1; it sets the loop points to it and applies the auto-repeat setting (enabled by default), so you can build an arrangement one loop at a time without touching the timeline by hand.

## Install

1. In REAPER: **Options > Show REAPER resource path in explorer/finder**, then open the `Scripts` folder.
2. Copy the whole `scenery` folder into it. `scenery_lib.lua` must stay alongside the action scripts.
3. **Actions > Show action list > New action > Load ReaScript…**, and load each `Scenery - *.lua` file (not the `_lib` file).
4. Assign keyboard shortcuts or toolbar buttons to the actions you use.

## Actions

| Action | What it does |
| --- | --- |
| `Scenery - Launcher` | Compact scene launcher panel with a settings cog. Left-click or double-click switches to a scene immediately. Right-click renames/resizes, links or merges scenes, clones/copies, learns or clears MIDI inputs, and deletes scenes (with or without their items, or closes the gap by shifting later content left). Also has new/clone/copy and transport controls. With JS_ReaScriptAPI installed, the title bar includes REAPER's keep-on-top pin. |
| `Scenery - New scene` | Appends a scene of the default length (8 bars) and loops it. |
| `Scenery - New scene (custom bars)` | Same, but prompts for the bar count. |
| `Scenery - Clone current scene` | Creates a scene of the configured length with fully independent item copies, appending it or inserting it after the current scene according to the setting. |
| `Scenery - Copy current scene` | Creates a scene of the configured length with linked item copies, appending it or inserting it after the current scene according to the setting. Editing pooled MIDI/audio content in either scene affects the other. |
| `Scenery - Delete current scene and close gap` | Deletes the scene under the edit cursor and its items, then shifts later media items and project markers left by the scene's duration. |
| `Scenery - Go to next scene` / `Scenery - Go to previous scene` | Moves the loop to the neighbouring scene. |
| `Scenery - Toggle link with next scene` | Links or unlinks the active scene with its immediate successor, so the engine can loop the linked scenes as one range. |
| `Scenery - Toggle auto repeat` | Enables or disables forcing REAPER's transport repeat on when a scene starts or switches. |
| `Scenery - Toggle record lead-in` / `Scenery - Toggle record lead-out` | Preserve material before or after the phrase-aligned loop source when auto-looping new recordings. |
| `Scenery - Toggle insert after current scene` | Enables or disables inserting Clone/Copy results immediately after the source scene instead of appending them at the end. |
| `Scenery - Settings` / `Scenery - Settings UI` | Opens the Scenery Settings window. Configure scene defaults and colour, cursor following, recording options, launch timing, copy behavior and track exclusions, destructive-action confirmation, Smooth seek, and launcher scale. The launcher cog opens the same window. |
| `Scenery - Toggle record (quantized)` | Starts/stops recording immediately, same as REAPER's native Record command. It does not start the engine; run the engine separately for recording post-processing and quantized stops. Handy as a bindable equivalent to the launcher's `Rec` button. |
| `Scenery - Engine (toggle)` | Background service that keeps the loop on the scene, or its linked chain, under the cursor and handles recording post-processing. Run it separately when those features are needed; recording actions never start it automatically. |

## Behaviour notes

- Scene lengths follow the project tempo and time-signature map, so 8 bars stays 8 bars across meter changes.
- Auto-repeat is enabled by default: starting or switching to a scene forces REAPER's transport repeat on. Disable it in Settings or with `Scenery - Toggle auto repeat` when scene changes should not force looping.
- Switching scenes from the launcher moves the loop points and seeks immediately by default; enable "Wait for scene end when launching" to defer single-click launches until the current linked scene chain ends. Double-clicking always switches immediately. When scene-end waiting is off, "Phrase length" is measured in bars and uses human 1-based counting: 0 and 1 switch immediately, while values 2 and above wait for the end of the current phrase of that length. For example, 4-bar phrases are bars 1-4, 5-8, 9-12, and so on. "Smooth seek" in Settings can additionally quantize the audible transition to the next bar/measure.
- When "Loop follows cursor" is off, moving the edit cursor into another scene does not change the active scene; launching a scene from the Launcher still changes it explicitly.
- Creating a scene never moves the play cursor. If the transport is rolling, playback continues and wraps into the new loop when it reaches it — the engine holds off auto-follow until then.
- Scene regions can be renamed to anything via the launcher's Rename... or directly in the Region Manager; Scenery never rewrites an existing scene's name. Its position number (used for next/previous navigation) is always computed from timeline order, not stored in the name.
- New/Clone/Copy name the region they create `Scene N`, where `N` is the region count at the time of creation — so numbering stays sensible even if earlier regions have been freely renamed.
- When "Insert copies after current scene" is enabled, Clone and Copy make room immediately after the source scene by shifting later project markers, regions, and media items to the right. The setting is shared by the Launcher and standalone Clone/Copy actions.
- Clone and Copy include items that overlap the source scene, even when they start before its region. By default they replace destination items inside the new scene while preserving portions that extend beyond it; audio lead-out overlaps are retained and crossfaded at scene and tile boundaries. "Skip occupied tracks when copying" is off by default and can be enabled to leave destination tracks containing items untouched. Use Settings' "Choose tracks..." selector to independently choose specific tracks to preserve and skip during copying.
- Clone and Copy also copy track-envelope points and automation items by default. Automation in the destination is replaced only on matching envelope lanes, preserving automation for other parameters and material outside the destination scene. Copy keeps automation-item pools linked; Clone creates independent pools. Disable "Copy automation during Clone/Copy" in Settings to copy media items only.
- New scenes are always appended after the last one; Clone/Copy can optionally insert after the current scene. The launcher's standard delete choices leave the gap in place; "Delete scene and close gap" removes the scene's items and shifts later media items and project markers left.
- Linking a scene to its immediate successor makes the engine loop the whole consecutive chain as one range. The launcher's Merge linked scenes command collapses that chain into one region without moving its items.
- While the engine is running, it keeps a snapshot of existing item GUIDs before recording starts, refreshing it when the project changes. With record auto-loop enabled, new recordings are then aligned and linked copies fill the scene. The engine must be running before recording starts so the snapshot is available.
- If recording auto-loop processes zero items, Scenery writes timing and item-detection diagnostics to REAPER's ReaScript console.
- Record lead-in and lead-out are off by default and only affect recordings when auto-loop is enabled. Lead-out duration is configurable in bars (default 0.5) in Settings. These options preserve recorded material before or after the captured loop unit; each repeated item is positioned so its phrase anchor remains aligned. Overlapping MIDI items play together, while audio overlap follows REAPER's configured Item mix behavior (mix, replace, or crossfade).
- With record auto-loop enabled and the engine running, the launcher's `Rec` button, the `Toggle record (quantized)` action, and REAPER's native Record button/shortcut all start and stop recording immediately. With lead-in/out disabled, the recorded item is bar-aligned and linked pooled copies fill the rest of the scene. When either lead option is enabled, a pre-scene pickup anchors at the scene start; otherwise the source anchors at the next configured phrase boundary. The configured phrase length controls quantized anchoring and record-to-end-of-phrase stopping; with that stop option off, auto-loop repeats the captured bar-aligned span. Recording actions do not start the engine; it must already be running for this processing.
- Recording auto-loop and back-fill use the individual scene containing the recording, not the active scene or the whole linked transport range. With record lead-in enabled, the original pickup stays in place and backward copies preserve their pickups, even before the scene start; their phrase anchors stay inside the scene. Copies that would start before project time zero are trimmed there, since REAPER cannot place items earlier. With lead-in disabled, backward copies are trimmed at the scene start. A small stop overshoot or preserved lead-out past the scene end does not move the original recording to the scene start. Linked transport bounds are still used to repair recordings that actually wrap around the loop.
- If a recording begins as a pickup at the end of one scene and captures a complete phrase in the scene reached while recording, Scenery repeats it in that later scene. With lead-in enabled, the original pickup remains in the previous scene.
- When back-filling audio, a recording that starts up to 0.2 seconds after a phrase boundary retains that timing in its copies instead of being assigned to the next phrase. A short audio fragment created just after a loop wrap is kept with the completed phrase when stopping there.
- "Record to end of phrase" (on by default) is independent of auto-loop: when stopping a recording, it delays the actual stop until just past the next project-aligned phrase boundary, using the configured phrase length (treated as at least one bar), so nothing is lost even if auto-loop is off. This deferred stop requires the engine to already be running; with the engine off, stopping is immediate.
- Every scene action is a single undo step.
- Drag a scene's three-line handle to reorder it on the timeline. Linked scenes move as a whole chain, and the insertion line snaps to chain boundaries. Media items, project markers/regions, track envelope points and automation items move with the affected time ranges; intervening content shifts to make room. Boundary-crossing items are split while preserving their outside portions. Release outside the list or press Escape to cancel.
- Right-click a scene and choose "Learn MIDI input..." to bind that scene to one MIDI note, CC, or program-change control. Press the control once while the "MIDI Learn" banner is visible; press Escape to cancel. MIDI bindings are stored globally by scene ordinal, so they always recall the same position in the scene list. Bindings switch the bound scene on note-on or positive CC/program input and can be cleared from the scene menu.

## Current limitations

- Clone and Copy do not copy tempo markers. Automation copying can be disabled in Settings.
- Copy preserves each source item's `IGUID` and MIDI `POOLEDEVTS` pooled/comping identities while giving the new item its own `GUID`; Clone gives all three identities fresh values, so its content is independent.
- Only the last scene can have its length changed.
- Scene reordering requires stopped transport and unlocked items in the affected time range. Regions crossing a move boundary must be separated first. The tempo map is not reordered. Track automation is preserved with boundary guard points at sample resolution; automation items retain their pools and playback settings.

## Tests

Run the logic and launcher interaction tests with Lua 5.4 from the repository root:

```sh
lua tests/scenery_lib_test.lua
```

These tests use fake REAPER/gfx APIs. Verify timeline moves, automation playback, drag feedback and Undo in REAPER on a saved project copy before using reordering on a working arrangement.

## Planned

- **Bar-quantized record start** — optionally start recording on the next bar line. Stopping at the configured phrase boundary is already supported by "Record to end of phrase".
