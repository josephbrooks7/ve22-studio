# v0.4 device model

VE-22 Studio models the whole pedal in software: every menu, every documented parameter, all 149 memories, and every physical control. The app works fully against this model today. Hardware control plugs into one place later.

## Files

| File | Contents |
|---|---|
| `Catalog.swift` | Every documented parameter: block, range or choices, initial value, memory/system/PREF scope, the manual page it comes from, and the conditions under which it appears (for example, chorus settings only for CHORUS and DIST+CHO). Also the menu order, ASSIGN target lists and the play-screen knob mapping. |
| `Factory.swift` | Factory memories P01–P50 and U01–U50, with a record of where each memory's settings come from. |
| `Engine.swift` | `VE22Device`: memories, system settings, edit buffer, screens, pedal mode, bypass, lock, loop, BPM tap, CTL/EXP and ASSIGN behavior. `VE22Input` lists every physical action. `VE22HardwareBridge` is the only path to the pedal. |
| `Studio.swift` | The macOS app UI, MIDI discovery and updates. |
| `Tests/main.swift` | Engine tests, run in CI before every build. |

## How controls flow

```
click on the pedal / control surface / future rendered pedal
        │  VE22Input (turn, push, press, hold, footswitch down/up, CTL, EXP …)
        ▼
Studio.press(input)
        ├─► VE22Device.handle(input)   updates the model and the LCD
        └─► bridge.send(input)         VE22LocalBridge: never sends
```

Parameter edits go through `Studio.setParameter`, which calls `bridge.send(parameter:value:)` in the same way.

The future rendered pedal only needs to produce `VE22Input` values and draw `VE22Device` state, as the current photo hotspots and the `LCD` view do.

## Enabling hardware control later

1. Verify a command on the pedal with the read-only-first process in [HARDWARE-DISCOVERY.md](HARDWARE-DISCOVERY.md).
2. Add a bridge that implements `VE22HardwareBridge`. It returns `.sent` only for inputs or parameter ids with a verified command and `.notVerified` for everything else.
3. Swap it in for `VE22LocalBridge` in `Studio.bridge`.

No UI or model changes are needed. Until step 1 is done for a control, that control stays local.

## What is documented and what is not

Documented in the BOSS Parameter Guide and Reference Manual, and modeled:
- All parameters of MIC, DYNAMICS, HARMONY (all 10 types, including the MANUAL voice settings), EFFECT (all 14 types), ECHO (all 9 types), MEMORY SETTING, MEMORY PEDAL, MANUAL PEDAL, CTL 1,2/EXP, ASSIGN 1–8, EXP HOLD, OUTPUT, LOOP, MEMORY EXTENT, DISPLAY and USB.
- MEMORY WRITE, ORDER, INITIALIZE and FACTORY RESET. P01–P50 are protected.
- Panel behavior: knob push / push+turn / double push, EXIT hold lock, MENU double press for DYNAMICS, EXIT + MENU write, three-column editing.
- Footswitches: memory ▼/▲, HARMONY + EFFECT bypass, EFFECT + ECHO memory/manual mode, EFFECT hold for the looper, ECHO press / press twice / hold for REC-PLAY / STOP / CLEAR, the 37-second loop limit, BPM TAP, momentary and toggle modes, and PREF = MEMORY/SYSTEM.

Not published, so marked or approximated:
- **Factory memory contents.** Only names and categories are published. P01–P04 also carry the types and levels shown in photos of the pedal's play screen. Other factory memories carry only the block type implied by their name. The Memories page shows the source for each one.
- **Note values** for RATE and DLY TIME (BPM sync). The manuals mention them but do not list them, so they are not modeled yet.
- **Exact steps of the LOW CUT and HIGH CUT filters.** The manuals give only the end points. The steps follow the standard BOSS filter list, and the app labels them "Steps not listed in the manuals".
- **Default values.** The manuals don't list them, so initial values are reasonable choices, not factory defaults.
- **Name length** is set to 16 characters, and the **ASSIGN MIN/MAX** ranges use the target's range.
- **Play-screen knob mapping** (which parameter HARMONY, EFFECT and ECHO adjust from the play screen) is inferred from the P01–P04 photos.
- **Timing** of holds and double presses is set to 1 s and 0.4 s.

Each of these can be checked against the pedal by hand and corrected in `Catalog.swift` or `Factory.swift`.
