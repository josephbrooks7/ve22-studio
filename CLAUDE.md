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
- Headless checklist (audio check, click test, speaker test, mic test, plug-in scan,
  plug-in window with audio off), one JSON line per step:
  `open -n -W --stdout /tmp/cl.out ~/Applications/"VE22 Studio.app" --args --checklist`
  Add `--page Audio` to show that page; the audio-check step saves a snapshot of the app
  window (path in `countdownSnapshot`) — Terminal has no Screen Recording permission.
- Unit tests (Foundation-only files):
  `xcrun swiftc -O Catalog.swift Factory.swift Engine.swift AudioAnalysis.swift Probe.swift Controls.swift DSP.swift PluginScan.swift Names.swift Tests/main.swift -o /tmp/ve22-tests && /tmp/ve22-tests`
- Older-Swift check (must pass; CI runs it): `python3 scripts/check-viewbuilder.py Studio.swift Interface.swift PlayUI.swift`
  — no more than 10 views in one SwiftUI builder block; no Swift 5.8-only APIs; macOS 12 target.

## Where the app keeps its data

`~/Documents/VE22 Studio/`: `mic-report.json` (written when the mic goes silent),
`latency-checks.json`, `mic-tests.json` (speaker/mic tests), `discovery-history.txt` (log), `chain.json`, `plugins.json`,
`preset-chains.json`, `measurements.json`, device state.
Results are also uploaded to Supabase project `ihtmurlzfwlwzxrmwtqt`, table
`public.ve22_results` (kinds: learn, controls, measurement, summary, latency, mic, mictest).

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
  processing off and prefers 48 kHz. "Automatically adjust mic level" off = the app never
  changes levels (Input gain slider shows "Auto" while on).
- Mic samples above 0 dBFS are logged in discovery-history.txt as "Bug: mic samples above 0 dBFS".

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
