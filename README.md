# VE-22 Studio

Experimental native macOS companion editor and USB/MIDI hardware discovery app for the **BOSS VE-22 Vocal Performer**.

## Current state

Version 0.4 models the whole pedal in software. It covers every documented menu and parameter, all 149 memories, and every knob, button, footswitch, CTL and EXP action, with a live screen. You can operate the pedal picture or a full control surface. Memories can be written, exchanged, initialized and factory reset, and patches can be imported and exported. It also includes a CoreMIDI hardware identity check. See the [device model](docs/DEVICE-MODEL.md).

Version 0.5 adds audio over USB. You can play your Mac mic or another audio interface through the VE-22 and hear the result on any Mac output. It can also measure filter slopes, delay times and reverb decay. See [audio](docs/AUDIO.md).

All of this runs **locally**. The app does **not** yet read presets or parameters from the pedal or send changes to it. Every control goes through one hardware bridge, which will send commands once they are verified on the pedal.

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

## Using the app (v0.9)

- **Sidebar:** grouped into Perform (Pedal, Presets, Audio), Edit sound, Pedals & controls, Pedal settings, and Tools.
- **Presets:** search and filter all 149 memories. The selected preset shows its signal flow and on/off and type cards for HARMONY, EFFECT, ECHO and DYNAMICS. You can save it to any U slot or the library, undo changes, or reset a memory.
- **Import and export:** single presets (`.ve22preset`) and all user memories (`.ve22bank`), from the header, the Presets page, or by dropping files on the window. Importing a bank first backs up the current U01–U99.
- **Put it on the pedal:** the VE-22 doesn't accept presets over USB (see docs/HARDWARE-DISCOVERY.md), so the app lists the exact steps to enter and write the preset on the pedal. You can also re-test the pedal from there.
- **Results:** learn runs, control tests and measurements are shared automatically (Learn the pedal → Share results).
