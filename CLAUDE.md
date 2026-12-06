# VE-22 Studio — notes for Claude Code

A native macOS companion app for the BOSS VE-22 Vocal Performer: a drawn, clickable
pedal, every preset and parameter, a virtual (software) VE-22, AU/VST3 vocal chains,
low-latency input monitoring, and automatic result sharing.

## Build, run, test

- Build and install to `~/Applications` and launch: `bash "Build and Launch.command"`
- Self-test from the terminal (no clicking): build first, then
  `~/Applications/"VE22 Studio.app"/Contents/MacOS/VE22Studio --selftest 6`
  It turns on input monitoring for 6 s, prints a JSON report (mic callbacks, render
  errors, raw mic peak, input volume, mute, data source, sample rate, delay, dropouts,
  processing load) and quits. Talk or snap while it runs.
  Note: started from Terminal like this, macOS checks *Terminal's* mic permission. To test
  the app's own permission, run it through `open`:
  `open -n -W --stdout /tmp/st.out ~/Applications/"VE22 Studio.app" --args --selftest 6`
  Add `--voice` or `--performance` to pick the mic mode for that run only.
  A "Tink" chime means it's listening (talk now), "Glass" means it's done.
- Command-line test modes are silent (`Studio.silentTests`): no chimes, and everything sent to the
  output is silence (`outputPeakSentDB` in the self-test report proves it). The click test and the
  chain test's live part put the click into the input inside the callback and record it on its way
  to the output ("internal loop"); the device delay is what macOS reports. `--with-sound` plays sound
  again (the real speakers → mic click test); ask the user before using it.
- Headless checklist (audio check, click test, speaker test, mic test, plug-in scan,
  plug-in window with audio off), one JSON line per step:
  `open -n -W --stdout /tmp/cl.out ~/Applications/"VE22 Studio.app" --args --checklist`
  Add `--page Audio` to show that page; the audio-check step saves a snapshot of the app
  window (path in `countdownSnapshot`) — Terminal has no Screen Recording permission.
- Chain test (proves plug-in chains pass audio, through the same rack/PluginChain/AudioRouter.run
  code as live audio): `~/Applications/"VE22 Studio.app"/Contents/MacOS/VE22Studio --chaintest [--parts 1,2,4] [--plugins "Orion,L2"]`
  Parts: 1 Apple plug-ins with known results, 2 your plug-ins, 3 live click (needs `open` for mic
  permission, plays a beep), 4 Apple combinations (reverb, delay, pitch, tails, long run), 5 your
  plug-ins by type. JSON lines, then `chain-tests.json`, shared as kind "chain". The Chain page's
  "Test chain" button runs parts 1 and 2 on the plug-ins in the rack.
- Hover cards: `VE22Studio --hovertest` draws the plug-in hover card for a tested plug-in, a stereo
  version and a UAD-2 one to `$TMPDIR/ve22-hover-N.png` (no window; Terminal can't move the mouse).
- Live chain: started from Terminal (or with `--chainlog`), the app prints once a second while monitoring
  runs: path (voice/duplex/ring/pedal), mode, before/after chains and each slot's bypass, render count
  and input level. Chain test part 6 adds AUDelay while monitoring runs and checks the 250 ms echo.
- Safe test runs (after kernel panics on Dec 4, 2026): run app tests one at a time through
  `python3 scripts/safe-test.py --app <binary> -- --chaintest --parts 1,4` — lock file (no parallel runs),
  `nice -n 10`, stops at 2.5 GB, low free memory or memory pressure, or 60 s without output. Keep Waves
  plug-ins out of automatic tests until the panics are explained, and don't run the full sweep unless asked.
  Headless runs don't spawn /usr/bin/sample for freezes (466 freeze files piled up during sweeps).
- `--outputtest`: mono-sum check, centered mono voice, width reading, out-of-phase cancel (offline).
- Chain test part 10 (stop/start at other buffer sizes, `VE22_RESTART_PLUGINS="A,B"` to use real plug-ins).
- Chain test part 7: a plug-in pretending to hold the voice 25 ms (`Slot.testDelayMs`) while monitoring —
  it keeps processing, its delay is compensated and shown, the status warns, Low Latency stays as it was.
- Plug-in sweep, one app launch per plug-in (macOS can't unload plug-in code; ~150 in one process
  crashed it): `python3 scripts/plugin-sweep.py` (results in `plugin-audio-tests.json`; run it from a
  copy of the app with `--app` if you'll rebuild meanwhile — Build and Launch replaces the app).
- Crash and freeze reporting (CrashWatch.swift): `running.json` says what the app is doing; a 5 s
  main-thread stall is sampled; the next launch reads macOS crash reports. Saved in
  `crash-reports.json`, shared as kind "crash", shown at the top of the window.
  `--freezetest` blocks the window 7 s to check it. Don't send the app signals to test crashes:
  macOS shows the user a "quit unexpectedly" window.
- Unit tests (Foundation-only files):
  `xcrun swiftc -O Catalog.swift Factory.swift Engine.swift AudioAnalysis.swift Probe.swift Controls.swift DSP.swift PluginScan.swift Names.swift LiveSafety.swift Tests/main.swift -o /tmp/ve22-tests && /tmp/ve22-tests`
- Older-Swift check (must pass; CI runs it): `python3 scripts/check-viewbuilder.py Studio.swift Interface.swift PlayUI.swift`
  — no more than 10 views in one SwiftUI builder block; no Swift 5.8-only APIs; macOS 12 target.

For mono, stereo and dual-mono audio questions, read docs/audio/mono-vs-stereo.md.

## The drawn pedal (PlayUI.swift, `PedalChassis`)

- Drawn in Pedal.jpg's pixel coordinates (1236 × 791) and scaled by `Faceplate`; the Play page and the Pedal page
  (`RenderedPedal`) show the same drawing. Endless encoders have no pointer; PHONES/LINE has its dot.
  Rings glow cyan while a block is on. The printed BYPASS, MEMORY/MANUAL, WRITE and DYNAMICS are clickable
  as their two-control combinations (a mouse can't press two). The BOSS logo is not reproduced.
- PHONES/LINE lives only on the pedal; the Output panel's fader is the app's software master.
- `--hovertest` also renders `ve22-pedal-off.png` / `ve22-pedal-on.png` (all blocks on, in memory only).
- The Play top bar measures its width: below 1360 pt the logo hides and Noise / Low delay go into a ⋯ menu.

## Where the app keeps its data

`~/Documents/VE22 Studio/`: `mic-report.json` (written when the mic goes silent),
`latency-checks.json`, `mic-tests.json` (speaker/mic tests), `discovery-history.txt` (log), `chain.json`, `plugins.json`,
`preset-chains.json`, `measurements.json`, device state.
Results are also uploaded to Supabase project `ihtmurlzfwlwzxrmwtqt`, table
`public.ve22_results` (kinds: learn, controls, measurement, summary, latency, mic, mictest, chain, crash).

## Releases

- Work on branch `claude/audio`; every push builds a preview DMG at
  `https://github.com/josephbrooks7/ve22-studio/releases/download/preview-claude-audio/VE22-Studio-<version>.dmg`.
- Only push to `main` when the user says "release it" — that publishes the update
  the in-app update button installs.
- Bump the version in two places: `installedVersion` fallback in `Studio.swift` and
  `CFBundleShortVersionString` / `CFBundleVersion` in `Build and Launch.command`.
- Releases are ad-hoc signed with a fixed requirement
  (`designated => identifier "local.ve22studio"`) so the microphone permission
  survives updates.

## Microphone notes (Dec 2026, Intel MacBook built-in mic)

- The capture path is right (Float32 non-interleaved, 4 channels, matching the HAL format);
  the input level at 50% is 0 dB. This mic array can still deliver floats above 1.0.
- "Silent mic" was a run that opened the mic before macOS allowed it: CoreAudio gives that
  process zeros until it restarts. The app now restarts itself once (at most every 10 min).
- Performance mode + built-in speakers = feedback (floats grow past 0 dBFS without clipping).
  The feedback guard mutes sustained output above full scale. Use headphones or Voice mode.
- Mic modes: Performance (untouched; optional Echo cancellation = voice processing without
  automatic level) and Voice (Apple voice processing). Low Latency Mode turns voice
  processing off and prefers 48 kHz (it doesn't bypass plug-ins). "Automatically adjust mic level" off = the app never
  changes levels (Input gain slider shows "Auto" while on).
- Speaker mode (default on): built-in mic + built-in speakers → echo cancellation (voice processing,
  no automatic level; needs them to be the Mac's defaults) and the feedback guard notches ringing pitches
  (up to 8) instead of muting; a ringing output only counts while the mic hears it (tails don't).
  Headphones/another output switch back to Performance within a second. `--feedbacktest` checks the guard.
- Noise removal (NoiseSuppression.swift): right after the mic and input gain, before the chain.
  384-sample frames, 75% overlap (8.7 ms at 44.1 kHz), Wiener gain with over-subtraction, smoothed
  over frequency and time; Off/Low (≈9 dB)/Medium (≈15)/High (≈25 + gate between phrases)/Auto (from
  the noise floor); low cut 40–150 Hz. "Learn noise" keeps a 2 s profile per input device in
  `noise.json`; settings are saved per input device and with presets (VE22ChainFile.noise).
  `--noisetest` (also at the start of `--selftest`) runs fan noise + a voice through each level;
  `--selftest 6 --noise Medium` turns it on live for that run.
- Clipping with the built-in mic: Mac input level down (floor 35%), then the app's Input gain (to −12 dB);
  never "turn down the gain knob" (that's only for interfaces).
- Mic samples above 0 dBFS are logged in discovery-history.txt as "Bug: mic samples above 0 dBFS".

## Plug-in licenses and hardware

- Automatic tests, the sweep and the chain's picker only load plug-ins whose license or hardware
  is here (`PluginLicenses.skipReason`): "Needs UAD hardware" (UAD-2 "UAD …" and Console Recall
  without an Apollo/UAD-2), "Needs iLok" (PACE service not running), "Needs eLicenser key",
  "Needs Steinberg Activation Manager", "License problem" (`license-problems.json`: it showed a
  license/"Corrupted Binary" dialog or took the app down). The library shows them greyed out.
- Protection is detected once per plug-in and saved in `plugins.json` (`protection`): a
  `__Pace_Eden.bundle` or PACE strings → iLok; Syncrosoft/Synsoft → eLicenser (not just
  "eLicenser": Plugin Alliance's own licenser class contains that word). Protected plug-ins are
  tested last. Loading out-of-process doesn't work on this Mac (macOS 12 Intel: v2 AUs fail).
- This Mac: iLok service running (no USB key), no eLicenser, no UAD hardware.
- Channel versions ("(m)", "(s)", "(m->s)", "(5->5)"…): with a mono input (the built-in mic, or one
  channel of an interface) only mono-input versions are offered, tested or kept in the chain
  (`PluginLicenses.channelReason` / `fittingVersion`; a "(s)" in the chain switches to "(m->s)" or "(m)").
  Mono in, stereo out ("(m->s)") is fine; a plug-in that only comes as "(s)" (S1 Imager, IR-L…) stays
  usable and gets the mic on both sides. Surround versions are never used. Stereo versions come back
  with Stereo input on an interface. Each channel layout is tried through allocateRenderResources
  (Waves Doubler accepts stereo in, then fails to start with -10868).
- The sweep feeds a mono input the same signal on both sides and fails a plug-in that still makes
  sound 1.5 s after the input stopped (a beep, tone or noise), per side.
- Plug-in delay: each slot's delay is measured with a click when it loads (`measureDelay`; not for
  delays/reverbs, whose echo isn't delay) and the larger of measured and reported is used. Compensation is
  automatic: the dry signal is held back by the plug-in's delay, so bypass/crossfades never jump in time.
  Tiles show "+N ms" ("0 ms" too; remembered in `VE22KnownDelays`). The app is used at live shows: the
  audience must hear every effect, so nothing is ever bypassed for its delay (not by Low Latency Mode
  either, and it never turns on by itself). Over 10 ms the tile turns orange and the status says "Late: …"
  with a tip to use the plug-in's own low-latency setting. GW MixCentric (m) 81.6 ms, Auto-Tune Pro 60.5 ms.
- "Low delay" (next to the "I", on by default, `PluginChain.applyLowDelay`): before a plug-in starts, its own
  low-latency parameter is switched on ("Latency Removal", "Low Latency"…). Auto-Tune Pro: 60.8 → 2.8 ms
  measured, though it keeps reporting 60.5 — so the measured delay wins over the reported one. The switch
  shows mic-to-ears delay (`totalDelayMs`). Compensation can't make a plug-in's output earlier: for live
  monitoring only the plug-in's own low-latency mode removes the echo.
- Chains: each slot is handled on its own (Low delay, measured delay, compensation). Over 10 ms a tile says
  whether the delay is built in (no low-latency setting, e.g. GW MixCentric's look-ahead) and lists up to 3
  faster plug-ins of the same kind you have (`fasterAlternatives`, from plugin-audio-tests.json); the status
  names the slowest plug-in. Chain test part 8: a 3-plug-in chain's delay is the sum, and bypassing any or
  all of them never moves the sound in time.
- Live rack changes (add, remove, move, while monitoring) never restart the audio: `buildChains(live: true)`
  reuses the running slots, loads only new plug-ins, and `AudioRouter.swapChains` puts the new chains in at
  the next block (callbacks read them through `ChainBox`; old chains are kept 2 s, removed plug-ins stop
  after 0.5 s). Chain test part 6 checks it (`router.starts` doesn't change). Restarting while a plug-in's
  window was open garbled the output (L/R differing at +8 dB).
- Channel versions follow the signal in chain order (`fittedChain`, run on every rack change): mono versions
  until a plug-in makes the voice stereo (`PluginLicenses.makesStereo`: "(m->s)", reverbs, delays, doublers,
  chorus, wideners), stereo "(s)" versions after it; after the VE-22 it's stereo. Chain test part 9.
- The "feedback"/one-ear buzz after restarts, buffer or rate changes was the hand-off buffer (`AudioRing.write`):
  following the clocks, its read position could start between −2 and −1 and read `inLeft[-1]` (memory before
  the buffer) — different garbage per side, up to +11 dB and worse. Fixed by clamping to −1; `--outputtest`
  checks the ring with wandering clocks (fails without the fix), chain test part 10 stops and starts at
  64/128/256 samples. A stopped path's units and buffers are now freed 2 s later, not at once.
  Never run live chain tests while the user's app is open: they change the shared device's buffer size.
- Impossible audio (NaN or above +24 dBFS) is silenced per block right after the plug-ins and at the output
  (`BadAudioCheck`, ring path) and logged as "IMPOSSIBLE AUDIO" — Auto-Tune → GW VoiceCentric (m) live gave
  L/R differing by 263 dB at the output (Dec 4) while each slot's output was clean; not reproduced headless.
- Test runs never save the rack (`persistChain`/`persistLayout` skip when `Studio.silentTests`): a measurement
  run emptied the user's chain.json while their app was open (Dec 4).
- With the built-in mic as input (headphones leak into it too), the feedback guard always notches ringing
  pitches (from −18 dB, level wobble up to 35 %, pitch within 5 %) instead of muting; a sung note with
  vibrato is left alone (`--feedbacktest`). `--chainlog` prints the ringing check each second.
- Feedback guard: ignores the first 1.5 s after audio starts (a sample-rate switch clicked loudly and muted
  the output by mistake); a restart clears a leftover "Feedback detected" message. `--chainlog` shows
  "MUTED by the feedback guard" and "mic to ears N ms".
- Mono/stereo: the output ends in `OutputFinish` (mono-sum check, L/R meters, width); a pair whose right
  channel doesn't exist gets L+R; inputs are labelled Mono / Stereo (linked) / Dual mono (independent,
  own right-side gain).
- Hosting notes: Audio Units load with their input bus disabled (enable both buses); some read
  ahead (Apple's time/pitch takes 512 samples per 256), so each slot has an input queue; Waves
  "(m)"/"(m->s)" need mono input (tried after stereo); bypass crossfades over 10 ms.

## Pedalboard (Pedalboard.swift)

- The Chain page's "Pedalboard" button and BOARD in the Play top bar open one window with every chain plug-in on a
  board: Row (side by side) or Rack (stacked), one common height/width found by halving so all fit, centred, VE-22
  shown as a red strip where it sits. Routing strip on top (on/off, drag or right-click to move/remove), artwork
  browser on the right (click adds at the end, drag drops where it lands).
- Each plug-in is `PluginWindows.openWindow(board: true)`: a borderless `PluginEditorWindow` (`boardSlot`) whose
  `PluginFrameView` has `pad = 0`, `onBoard` (flat board colour), added as a child window over `BoardArea` (separate
  windows because FabFilter stayed blank sharing one). Same reload/teardown as normal windows; `resize`/`limits`/`place`
  hand board slots to `Pedalboard.relayout()`. Own-size plug-ins shrink via `boardOverride = .magnify`; Waves keep the
  size from their own menu. Bypassed plug-ins are dimmed (alpha 0.38).
- Artwork (`PluginArt`): a picture of the plug-in's view when its window, the board or the ahead-of-time check shows
  it (once per launch), in `~/Documents/VE22 Studio/Plugin Art/`. Never-opened plug-ins show a coloured card.
- The old tiled "Show all" is `tileAllPluginWindows()` (`PluginWindows.showAll`).

## Live button and recording (LiveMode.swift, LiveSafety.swift)

- Live: one press → saves state (`LiveStore`, UserDefaults "VE22LiveSaved", also read at launch for crash recovery),
  gate closes (50 ms), then the chosen output/pair, master 0 dB, trim 0 (±6 while Live), mono sum, limiter −1 dBFS,
  buffer 128 (256 on dropouts), Mac volume locked at 0.80 (jack) / 1.0 (interface with a volume; a listener puts it
  back) or a one-time "monitor knob" tip, then a 200 ms ramp from silence. Press again (or quit) → everything back.
  Outputs come from driver channel names (`LiveOutput.describe`); virtual and aggregate devices aren't offered.
  Test tone: 1 kHz −18 dBFS, 20 ms fades, stops after 30 s. Live never touches the pedal or other apps' routing.
- Record: dry mic (after input gain, before noise removal/plug-ins/pedal) and processed vocal (after the chain,
  before the fader/Live level) as two 32-bit float WAVs in `~/Documents/VE22 Studio/Recordings/`; lock-free buffer,
  written on a background queue. `--recordtest` checks it offline and lists the outputs Live would offer.
- `--livetest` (app closed, through `open`): monitoring + Record + Live on the jack on the real path, silent; checks
  settings, the volume lock (moves it to 0.30, expects 0.80 back; the Mac reads 0.80 as 0.806), the recording, and
  that Live off restores everything. It changes the Mac volume briefly and puts it back.

## Testing checklist (before asking the user to try things)

- Input monitoring (the orange "I"): mic meter moves, you hear yourself, the "I" turns orange.
- Audio check: finishes by itself within 6 s, stops monitoring, sets the mic level.
- Click test (speakers → mic): finds the beep and shows it in the little waveform.
- Plug-in chain: Scan fills the library; empty slot click picks a plug-in; tile click
  opens its window without audio running; x removes; drag reorders.
- Presets: Blank preset / Clear all start on the next free U number; Save asks before
  replacing one of the user's presets; the pedal screen shows the "u" badge and name.
- Protections: clipping lowers the Mac input level (never below 35%); feedback mutes
  with an Unmute button; CPU overload raises the buffer then bypasses the heaviest plug-in.

## Plug-in windows (PluginWindows.swift, Dec 5)

- One window per chain item; close = full teardown (view out, frame and window freed, registry cleared).
- The chain re-initialising a plug-in (audio start/restart/stop) reloads its open window's view
  (`PluginWindows.pluginReinitialised`); that was a cause of black Waves windows.
- Never ask a running plug-in for a second view: the ahead-of-time check uses a throwaway copy, and Waves is
  never checked (GPU-drawn, sizes itself with its own GUI Size menu; the frame follows it).
- Sizes: "Standard size" brings every plug-in up to `PluginSizing.standardSize` (about Auto-Tune Pro, 1100 × 700)
  or the pedal-based box if bigger; never smaller than its own size. Modes: sharp / magnify / native, decided once
  per plug-in from pictures (or, for GPU-drawn ones, whether it keeps a size it's given). Plug-ins that offer their
  own size steps (AU view configurations) get the largest step that fits.
- Log: Console category "PluginWindow" and `~/Documents/VE22 Studio/plugin-windows.log`.
- `--plugwintest`: open/close ×10, self-resize, re-init, removal, standard size; FabFilter + Klanghelm only.
- Profiles (PluginProfiles.swift): one record per plug-in in `~/Documents/VE22 Studio/plugin-profiles.json` (window mode,
  own size, size steps, shape, version learnt with, open times, problems); a plug-in update (component version) makes
  them be learnt again. Moved once from the old UserDefaults keys (VE22PluginMode2…). Test runs use their own file
  (`overrideURL`, which also drops anything loaded) and never save yours; "Remember sizes" changes in memory only in tests.
- Size check (0.21.39): `python3 scripts/size-check.py [--all] [--only NAME] [--skip-waves] [--list]` — one launch per
  plug-in (`--sizecheck-one ID`, list with `--sizecheck-list`), app must be closed. Loads a separate copy, shows it
  top left (click-through, floating) so GPU-drawn ones can be pictured from the window, and saves how it resizes:
  own size steps / sharp / magnify / GPU magnify (`fixed`, checked by `tryMagnify`, else "unconfirmed"). Silent test run, but `PluginSizeCheck.saves` lets
  profiles and artwork be written. Results also in `plugin-size-check.json`.
- `PluginWindows.tryMagnify`: checks GPU magnify on a real plug-in — pictured from the window at 100 % and 1.3×, it
  works when the bigger picture shrunk back matches (mean difference < 18). `decide` now sets `fixed` (GPU magnify)
  for GPU-drawn plug-ins that keep their own size.
- Settings ▸ "Graphics & plug-in windows": graphics mode (meter rate; Live performance / Automatic while Live skips
  artwork and window checks), remember sizes, artwork cache (trimmed past 60 MB, dropped from memory under pressure),
  forget all window settings, a report.
- Waves (Dec 5): always GPU magnify (`fixed`), never asked to redraw: NS1 and Abbey Road Chambers accepted a bigger
  frame without drawing bigger, CLA-76 refused one. A Waves profile saved as "sharp" is corrected on open.
- Default size: enlarged plug-ins (magnify / native) use `PluginSizing.magnifiedFit` (a shape rule fitted to the
  user's picks: CLA-76 125 %, Auto-Tune Pro 90 %, Abbey Road Chambers 113 %, NS1 145 %, which are also exact
  `chosenDefaults`); "Make this size the default" in the size menu saves one per plug-in (profile "default"). Every
  default is capped to `defaultSpace` (left of the Output panel, `OutputAnchor`) and placed centred on the pedal,
  moved left only as needed. Resizing afterwards is free.
