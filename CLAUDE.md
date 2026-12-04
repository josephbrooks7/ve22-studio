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
  Note: started from Terminal, macOS asks for the mic on behalf of Terminal.
- Unit tests (Foundation-only files):
  `xcrun swiftc -O Catalog.swift Factory.swift Engine.swift AudioAnalysis.swift Probe.swift Controls.swift DSP.swift PluginScan.swift Names.swift Tests/main.swift -o /tmp/ve22-tests && /tmp/ve22-tests`
- Older-Swift check (must pass; CI runs it): `python3 scripts/check-viewbuilder.py Studio.swift Interface.swift PlayUI.swift`
  — no more than 10 views in one SwiftUI builder block; no Swift 5.8-only APIs; macOS 12 target.

## Where the app keeps its data

`~/Documents/VE22 Studio/`: `mic-report.json` (written when the mic goes silent),
`latency-checks.json`, `discovery-history.txt` (log), `chain.json`, `plugins.json`,
`preset-chains.json`, `measurements.json`, device state.
Results are also uploaded to Supabase project `ihtmurlzfwlwzxrmwtqt`, table
`public.ve22_results` (kinds: learn, controls, measurement, summary, latency, mic).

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

## Open issue to test first (Dec 2026)

Built-in Microphone on the user's Intel MacBook gives silence in the app even though
Privacy & Security › Microphone shows VE22 Studio allowed (macOS Big Sur-style UI).
The mic worked in 0.21.3; it went silent after earlier versions turned the Mac's input
level down to 4% (since restored to 50%) and after many differently-signed updates
(`tccutil reset Microphone local.ve22studio` was run). To diagnose:
1. Run the self-test above and read `captureCallbacks`, `captureRenderErrors`,
   `rawPeak`, `inputVolume`, `inputMuted`, `dataSource`.
2. Check whether other apps (QuickTime, Audacity) hear the mic.
3. If callbacks arrive with zeros: permission/TCC or input mute/source. If no
   callbacks or render errors: the HAL input unit setup (`AudioCapture` in Audio.swift).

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
