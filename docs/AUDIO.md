# v0.5 audio: monitor and measure through USB

The VE-22 is a USB audio interface. With **USB MODE = VENDOR** and **USB INPUT** above 0, audio sent from the Mac goes through the pedal's effects (Reference Manual p. 27). The processed sound comes back to the Mac over USB.

## Monitor

The Audio page connects three devices:

```
Input (Mac mic, any interface) ──► VE-22 USB in ──► effects ──► VE-22 USB out ──► Listen on (speakers, headphones, interface)
```

- **Input:** any Mac input and channel. It is sent to both VE-22 channels.
- **VE-22 / Return:** the pedal and the channel pair it returns.
- **Listen on:** any Mac output and channel pair.
- **Hear the input directly:** skips the pedal, to compare.

Each device runs on its own clock. `AudioRing` resamples between devices and drops audio if it falls more than 120 ms behind, keeping the delay near 20 ms plus device buffers.

Pedal settings: MENU → USB: MODE VENDOR, INPUT 100, OUTPUT 100, **MIX IN 0** (otherwise dry Mac audio is mixed into the return), LPBCK SW OFF. Turn MIC SENS down when no mic is plugged in. Use headphones with the built-in mic to avoid feedback.

## Measure

Tests play a signal into the VE-22 and record its return at the pedal's own sample rate.

| Test | Signal | Result |
|---|---|---|
| Reference (effects off) | click + 30 one-third-octave tones, 20 Hz–16 kHz | Baseline response and round-trip latency |
| Frequency response | same | Response relative to the latest reference. Low-cut / high-cut −3 dB frequency and slope in dB/octave |
| Delay and echo | click, 4.5 s | Repeat times and levels, level change per repeat. Spectrum of the first repeat against the direct sound, which shows DLY LOW CUT / HIGH CUT |
| Reverb decay | click, 8 s | RT60 by backward (Schroeder) integration, −5 to −25 dB |

Each result can be tagged with the parameter and value set on the pedal. Results are saved to `~/Documents/VE22 Studio/measurements.json` and appear under that parameter on its editor page, so documented ranges and the BOSS-standard filter steps can be checked against the pedal.

The analysis (`AudioAnalysis.swift`) is tested in CI with synthetic signals that have known answers: a 200 Hz 12 dB/oct low cut, a 5 kHz 6 dB/oct high cut, repeats at 350 ms and 700 ms, and a 1.2 s reverb tail.

Limits:
- For an effect's own LOW CUT/HIGH CUT, set that effect's D.LEVEL to 0. Otherwise the direct sound fills in the response.
- Latency is approximate. It comes from two separate audio units' start times.
- Hold and double-press timing are footswitch behavior and can't be measured from audio.
