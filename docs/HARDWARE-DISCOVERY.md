# v0.3.1 — Hardware discovery

Status: planned; proprietary read protocol not verified.

## Work items
- Inspect official firmware and installed driver offline for protocol evidence; never flash firmware during discovery.
- Research related BOSS protocols without assuming compatibility.
- Maintain a persistent evidence ledger of candidate commands, responses, timeouts and previously rejected probes.
- Only enable evidence-supported read requests; no speculative writes, resets or preset changes.
- Automatically resume discovery on connection when enabled, with bounded retries and cancellation.
- Separate documented menu and memory inventory from hardware-verified values.
- Once a read protocol is verified, enumerate factory and user memories, retrieve names and contents, and persist results locally.
- Report blocked stages explicitly rather than treating identity replies as preset discovery.

## Acceptance tests
- Monterey Intel build and local hardware test.
- No physical pedal interaction required for supported reads.
- No repeated failed probes without new evidence.
- No hardware state changes during discovery.
- Validate response framing, addressing and checksums before interpreting data.
- Preserve local presets and knowledge across upgrades.
- Publish corrected Monterey-compatible release with fixed GitHub update feed.

## Current evidence
Universal MIDI identity request succeeds; 26 distinct speculative read requests were previously excluded. No proprietary parameter read or preset extraction has been verified.

## Primary interface reference
Use the user-supplied Roland VE-22 Reference Manual, English revision 02 (VE-22_eng02_W.pdf, 2024, 30 pages) as the primary interface specification. Do not redistribute the PDF in this public repository.
- pp. 2, 5, 7–9: reproduce play screen, three-column menu navigation, knob press/turn/double-press behavior, memory/manual pedal modes, EXIT lock and MENU double-press dynamics shortcut.
- pp. 5, 10: MIC gain LOW/HIGH, low cut OFF/ON, note sensitivity LOW/MID/HIGH; memory volume 0–100, output level 0–200, BPM 40–250, BPM HOLD OFF/ON.
- pp. 7, 11–12: U01–U99 writable and P01–P50 protected; memory naming, ordering and initialization must remain local previews until verified hardware commands exist.
- pp. 13–17: pedal assignments and memory/system preferences; reproduce conditional controls.
- pp. 18–30: assignment, output, loop, display, USB, information and signal routing sections require detailed extraction before implementation.
- Obtain the separate official Parameter Guide for complete effect-specific ranges. Do not infer undocumented USB commands from UI behavior or claim hardware verification from the manual.
