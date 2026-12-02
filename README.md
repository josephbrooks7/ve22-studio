# VE-22 Studio

Experimental native macOS companion editor and USB/MIDI hardware discovery app for the **BOSS VE-22 Vocal Performer**.

## Current state

The local v0.3 prototype supports a visual pedal preview, a local preset workspace, documentation-based menu and memory-slot inventory, and a hardware identity check using CoreMIDI. Its effect controls are **local previews only**. It does **not** yet read hardware presets, read arbitrary effect parameters, or write changes to the pedal.

## Project goals

- Faithful virtual pedal interface and settings pages
- Automated, *read-only-first* device learning and durable discovery data
- Preset library, import/export, and eventual device sync once the protocol is verified
- Versioned macOS releases, a reliable in-app update checker, safe installation and rollback

## Safety and privacy

Device discovery must distinguish documented information from hardware-verified findings. Do not send experimental parameter writes or factory-reset commands. Keep personal presets, diagnostics and credentials out of version control.

## Releases and updates

See [software update design](docs/UPDATES.md). **No downloadable release or automatic update feed has been published yet.**

Not affiliated with or endorsed by BOSS or Roland.
