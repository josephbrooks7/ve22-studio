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

## v0.3.3 local control map and active-memory observation

The Harmony, Effect, Echo, Dynamics, Memory Setting and System editors use documented types and parameter ranges from the BOSS VE-22 Parameter Guide and Reference Manual. The local map does not yet cover every filter frequency, tempo subdivision, or hardware menu action.

The public BOSS manuals describe the controls and USB audio setup, but do not provide the MIDI message or address for reading active memory. Learn Device can capture incoming USB MIDI passively while the operator changes the memory on the pedal. Record the visible slot transitions in both directions. The resulting packets are observations, and only a repeatable message that maps to the visible slots can establish an active-memory read. A silent capture does not establish that active memory is unreadable.

Official Parameter Guide: https://static.roland.com/assets/media/pdf/VE-22_parameter_eng01_W.pdf

## v0.6 automatic learning (read-only)

With the owner's approval, the "no speculative probes" rule above is relaxed for **read requests only**. **Learn automatically** on the Learn Device page:

1. **Finds the Model ID.** It sends Roland Data Requests (RQ1, command 11h) for 1 byte, using Model ID candidates derived from the identity reply's family code (08 05). It tries the reported device ID, 10h, 00h and 7Fh, at addresses 00/10/20/60 00 00 00. It stops at the first valid Data Set (DT1) reply, with Roland checksum and Model ID verified. Requests that went unanswered, plus any `TX F0 41 …` request in `discovery-history.txt`, are kept in `probe-ledger.json` and never sent again.
2. **Finds the regions.** It requests 128 bytes at each `tt 00 00 00` from 00 to 7E.
3. **Reads the regions.** It reads each answering region in 16,384-byte blocks (`tt ss 00 00`) and stops a region after 16 empty blocks.
4. **Works out the layout.** It finds the factory memory names (sound list U01–U50) in the data, then takes the distance between memories and the U and P bank addresses from where those names appear. The ↑ and ↓ character codes come from factory names that contain them. Comparing factory memories whose type is known gives the byte offsets of HARMONY, EFFECT and ECHO TYPE.

Safety: only RQ1 is ever sent. `VE22SysEx.isReadRequest` checks every message in Swift, and `ve_send_read` in MIDI.c rejects anything that isn't a well-formed RQ1 with a valid checksum. There are no writes, no editor-mode commands, and no resets.

Results go to `~/Documents/VE22 Studio/`:
- `pedal-map.json`: the Model ID, regions, layout, names and mapped settings.
- `pedal-dump.json`: every byte read, by address.
- `probe-ledger.json`: every request tried.

"Apply names and settings to Memories" copies the names and mapped settings into the app.

The learner is tested in CI against a simulated pedal with a hidden Model ID and memory layout.

## Evidence from the official macOS driver (VE22_mac12drv m100, inspected offline)

- **USB IDs:** vendor `0582` (Roland), product `0301`. The MIDI plugin and the audio server plug-in load `0x0582` and `0x0301` just before building their USB matching dictionaries. The bundle IDs are `jp.co.roland.RDUSB0301Midi.plugin` and `jp.co.roland.RDUSB0301Audio.driver`, and the MIDI endpoint name is `VE-22`.
- **No SysEx inside:** the MIDI plugin is Roland's generic USB-MIDI transport (`Template_MIDI11`). It contains no Roland SysEx messages (`F0 41 …`) and no address map, so the Model ID and parameter addresses have to come from the pedal itself. **Learn automatically** does that.
- **Audio:** the audio plug-in does its own sample-rate conversion (`SmplRateConv`) and mixing (`processMix`, `writeMix`). This matches the USB MIX IN / LPBCK / DRY OUT settings in the Reference Manual.
- Nothing from the driver was run. The archive was unpacked with a small Python reader in an isolated folder.

## v0.7 learning by listening, and a wider search

**Learn controls** works like mapping a game controller. The app asks for one control at a time and records what the VE-22 sends, for 8 seconds per control: the HARMONY, EFFECT, ECHO, MEMORY and PHONES knobs, knob pushes, MENU/EXIT, each footswitch, bypass, memory/manual mode, CTL 1/2 and EXP. A short rest period first records background messages. A message counts as learned for a control only if that control alone sent it. Memory up and down may share a Program Change. Results go to `control-map.json`. **Live from the pedal** names each incoming message by the control learned for it. Nothing is sent to the pedal.

**Learn automatically** now goes further when the quick candidates get no answer. For each Model ID guess, on the reported device ID and 7Fh, it tries every top-level address `tt 00 00 00` (00–7E): about 2,000 read requests at 0.25 s each. Requests from earlier runs are skipped, so a second run continues where the first stopped. When every request has been tried, it reports that the pedal doesn't answer data requests rather than retrying.

## Findings on the owner's VE-22 (2026-12-02)

| Test | Result |
|---|---|
| Universal identity request | Answered: Roland, family 08 05 |
| Learn automatically (quick candidates, read-only RQ1) | No answer to any Model ID / device / address combination tried |
| Learn controls (v0.7) | All 17 controls silent and no background messages. Evidence: [`evidence/control-map-2026-12-02.json`](evidence/control-map-2026-12-02.json) |
| Official macOS driver | USB 0582:0301, generic transport, no SysEx |

**Conclusion:** the VE-22's USB MIDI port identifies the pedal but carries no control or parameter traffic in either direction. Learning presets from the pedal therefore relies on USB audio measurement. Operating the pedal from software needs a switch-closure device on the CTL 1,2 jack (TRS: tip = CTL 1, ring = CTL 2), which the pedal reads like a BOSS FS-6/FS-7 footswitch. Writing presets over USB isn't available, so the app gives step-by-step instructions for entering a preset on the pedal instead.

The wider read-only search (v0.7) hasn't been run on the pedal yet. If it gets an answer, this conclusion changes.
