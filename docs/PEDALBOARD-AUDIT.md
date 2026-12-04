# Live pedalboard brief: audit of VE-22 Studio (Dec 4, 2026, v0.21.27)

This file compares the "Live Audio Processing & Virtual Effects Pedalboard" brief against
the code on `claude/audio`. Each item is marked:

- **Have**: in the app and covered by an automated test or a self-test mode.
- **Partial**: in the app but narrower than the brief asks.
- **Missing**: not built yet.
- **Needs hardware**: written, but has to be checked with real gear before anyone relies on it.

Nothing here counts as verified on stage. CI compiles the universal app and runs the
Foundation-only unit tests. Live audio has only been exercised on the Intel MacBook (built-in mic,
headphones) through the self-test, chain test and checklist modes in CLAUDE.md.

## What already exists (reused, not rebuilt)

The app already has most of Phase 1 and a good part of Phases 2 and 4:

| Brief section | Status | Where |
|---|---|---|
| 2–4 Any Core Audio input: built-in mic, USB, interfaces, aggregate, virtual | Have | `AudioDevices.all()`, `AudioCapture` (HAL unit per device) |
| 3 Built-in mic on the same engine as everything else | Have | One `AudioRouter`. There's no separate test engine. |
| 3 Headphone recommendation; feedback with speakers | Have | `MonitorWarning`, `FeedbackGuard` (mute or notch), speaker mode |
| 3 Meters, clipping detection, CPU, dropouts | Have | `PeakMeter`, `InputWatch`, `LoadMeter`, `AudioRing.Stats` |
| 3 Spectrum, gain-reduction meters per plug-in | Partial | Spectrum only in measurements (`AudioAnalysis`). Plug-in GR isn't readable from AUs in general. |
| 3 Record and play back test takes | Partial | `MicRecorder` for mic tests. There's no user-facing "record performance". |
| 4 Different input and output devices, clock drift | Have | `AudioRing` resamples and corrects drift between devices |
| 6 Sample-rate choice, device sync | Have | `setSampleRate`, one rate everywhere when possible, conversion otherwise |
| 7 Output device and channel pair, mono sum, L/R meters | Have | `monitorPair`, `OutputFinish` (mono check, width) |
| 8 Pedal UI, bypass per slot, drag reorder, open plug-in window, undo | Have | Play page, Chain rack, `PluginChain` (10 ms bypass crossfade) |
| 9 AU hosting, scanning, licensing (iLok/UAD/eLicenser) | Have | `PluginHost`, `PluginScan`, `PluginLicenses` |
| 9 VST3 | Partial | A VST3 runs only through its Audio Unit twin. There's no native VST3 host (see below). |
| 9 Plug-in latency reporting and measuring | Have | Reported and click-measured. The larger one is used. Tiles warn over 10 ms. |
| 9 Plug-in crash detection | Partial | `CrashWatch` (next-launch reports, freeze sampling), `license-problems.json`. There's no in-process isolation. |
| 11 Delay compensation in a serial chain | Have | The dry signal is held back per slot. Chain test part 8. |
| 12 Buffer sizes, real-time-safe audio thread, dropout detection | Have | `setBuffer`, preallocated buffers, adaptive ring |
| 12 Latency broken into parts | Have | `AudioHealth` (hardware, buffering, plug-ins, measured from the voice) |
| 13 Rack edits while monitoring don't stop audio | Have | `swapChains` / `ChainBox` (chain test part 6) |
| 14 Presets with their own chain | Have | `preset-chains.json` (`VE22ChainFile`, includes noise settings) |
| 19 CPU overload handling | Have | Raises the buffer, then bypasses the heaviest plug-in |
| 20 Diagnostics | Partial | Self-test, checklist, chain tests, discovery log, and `export()` (now with a device and routing summary) |
| 22 macOS 12 Intel + Apple Silicon | Have | Universal build, macOS 12 target, Swift 5.7 view check in CI |

## Added in v0.21.27 (this change)

| Item | Brief | Notes |
|---|---|---|
| Master output level | §7 | Smoothed over 10 ms, saved |
| Master mute | §13 | 10 ms fade. Processing keeps running, so unmuting is instant. Play page: ⌘⇧M |
| Safety limiter | §7, §19 | Instant attack, 120 ms release, **no look-ahead, so it adds no delay**. Ceiling −1 dBFS (adjustable). Counts overs. |
| Invalid-sample guard | §19 | NaN/∞ from a plug-in becomes silence, and a notice names the cause |
| Emergency bypass | §19 | 20 ms crossfade to the mic as it arrived, then plug-ins and the virtual VE-22 stop being called. Play page: ⌘⇧B. The real VE-22 stays in its path. |
| Device unplug/replug while monitoring | §6, §19 | Audio stops cleanly. The chain is kept, then restarts with the same devices when they return. |
| Outside sample-rate change | §19 | Audio restarts to match (ignored for 3 s after the app's own start) |
| Hardware controls | §5 | Lists only what the interface publishes: +48V, phase, high-pass, input source, level. +48V asks first and mutes the output while switching (2 s settle). With none published, says to use the hardware. |
| Transport type in diagnostics | §20 | USB / Thunderbolt / Bluetooth / Aggregate / Virtual… |

Unit tests (CI): the limiter holds the ceiling at +12 dB input, overs and gain reduction are
reported, NaN/∞ are replaced, mute is silent after 10 ms with no jump, master −6 dB halves
the level, the bypass fades over 20 ms, a full bypass stops calling the processing, and
un-bypassing fades back.

**Needs hardware:**
- Phantom-power switching: no interface on the dev Mac publishes a phantom control.
- Hot-plug recovery with a real USB mic and an interface.
- The limiter's sound on a loud live vocal.

## Still missing, in the brief's phase order

### Phase 2: plug-in hosting
- **Native VST3 hosting.** Today a VST3 only runs through its Audio Unit twin, and most Mac
  VST3s ship one. A native host means the Steinberg VST3 SDK in C++ (dual-licensed: GPLv3 or
  Steinberg's proprietary agreement). It's a licensing decision before it's an engineering one.
- **Legacy VST2.** Steinberg no longer licenses the VST2 SDK to new developers. Leave it out.
- **Plug-in crash isolation.** Out-of-process AU loading fails on macOS 12 Intel (v2 AUs). The
  practical path is a separate helper process per chain over shared memory. That adds one
  buffer of delay, so it should be optional (a "safe mode" for untrusted plug-ins).

### Phase 3: advanced pedalboard processing
- **Parallel paths, splits, sends/returns, shared reverb bus.** The engine is a fixed serial
  chain: before pedal → VE-22 → after pedal. That has to become a small graph: nodes are slots,
  splits and mixers, compiled to a flat run order on the main thread and swapped in through
  `ChainBox` like the current chains. Branches line up through the existing per-slot delay
  compensation, with each branch padded to the slowest one.
- Per-pedal dry/wet: the plug-in's own mix control works today, but there's no host-side wet/dry.
- Mapping a pedal knob to a plug-in parameter (custom pedal faces over any AU).

### Phase 4: live reliability
- **Live Mode.** Large controls, a performance lock that blocks scanning, restarts and device
  changes, and no animations.
- Preset switching with preloaded chains and tail-preserving crossfades. Presets with a
  different chain currently rebuild it.
- A hardware backup path is documented in the bypass help text. Software bypass can't survive
  a Mac crash.

### Phase 5: professional hardware
- **Separate monitor and front-of-house outputs** (dry/processed on separate channels, more
  reverb in ears). The router writes one stereo pair today. That needs multi-pair output from
  one device and per-destination sends (the graph above).
- **MIDI Learn and footswitches.** `MIDI.c` only talks to the VE-22 (identity and SysEx). That
  needs a general CoreMIDI input, a learn table and actions (bypass, preset, mute, emergency
  bypass, tap tempo).

### Phase 6: performance features
- Multiple channels with their own input, board and outputs. The router assumes one source
  today; the graph work above is the base for this.
- Setlists, songs, venues, mic profiles, tap tempo, a user-facing performance recorder.

## Suggested next steps
1. Live Mode with the performance lock, using the new mute and bypass. That's mostly UI.
2. MIDI Learn for mute, emergency bypass, slot bypass and preset changes. It's small and gives
   the most value on stage.
3. The processing graph (parallel, sends, monitor/FOH split, multichannel). This is the one
   large architectural change. It should land behind the current serial chain and be
   proved with chain tests before the UI uses it.
4. Make the native VST3 licensing decision before anyone starts on that work.
