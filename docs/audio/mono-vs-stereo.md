# Audio Reference: Mono, Dual Mono, and Stereo

Reference notes for Claude when working on Red Velvet Studios audio projects
(VE-22 Studio, DMX Studio, live sound, studio setup). Summarized from:

- Sweetwater InSync — "What is Dual Mono versus Stereo?"
  https://www.sweetwater.com/insync/what-is-dual-mono-versus-stereo/
- Sonos blog — "Mono vs. Stereo Sound: What's the Difference?"
  https://www.sonos.com/en-us/blog/mono-vs-stereo-sound

---

## Core definitions

| Term | Channels | Relationship between channels |
|---|---|---|
| **Mono** (monophonic, "one sound") | 1 | Everything is summed into a single channel |
| **Stereo** | 2 (Left + Right) | Linked: the two channels are one signal and belong together |
| **Dual mono** | 2 | See below. Two meanings depending on context |
| **Surround** | 4+ (usually 5 or more) | Adds side/rear speakers for a 3D field |

### "Dual mono" has two meanings. Know which one is in play

1. **Gear/routing sense (Sweetwater):** two fully independent, unrelated channels.
   Each has its own settings and its own destination.
   Example: a two-channel preamp with a vocal on channel 1 and a bass on channel 2,
   each with different EQ/gain, going to different places.
2. **Playback sense (Sonos):** a mono source played on a stereo system, so Left and
   Right carry the *identical* signal.

Stereo is the opposite of meaning #1: both sides are related material (for example a
stereo keyboard string patch) and must be **processed and routed together** with
matched settings, or the image falls apart.

---

## How each format behaves

### Mono
- One playback channel. Vocals, drums, guitars, and bass all come from the same point.
- Narrow soundstage. Can feel flatter and less detailed for music (music is usually
  mixed in stereo), and bass can feel less dynamic.
- Strengths: clear, natural voice; even coverage across many speakers.

### Stereo
- Elements are placed (panned) across Left and Right. Example: bass slightly right,
  strings left, lead vocal centered.
- Separation gives each part room, so the mix sounds clearer, wider and deeper.
- Standard format for music, film, TV, and games.
- Limitation: only a horizontal left-right plane (no height or behind). The effect
  depends on the listener being in a decent position between the speakers.

### Surround / spatial
- Adds rear/side speakers (and in some systems height drivers) for a 3D field.
  Mainly for movies and home theater.

---

## When to choose which

**Use mono for:**
- Podcasts, radio-style voice, calls, voice-focused content
- Spotlighting a single voice or instrument
- Background music over many distributed speakers (ceiling speakers, venues, lobbies)
  so volume stays even as people walk around
- Listeners who have trouble with hearing, since one source is easier to follow

**Use stereo for:**
- Music playback and mixing, film, games, immersive listening

Stereo is **not automatically better** than mono. Pick by purpose.

---

## How playback systems handle mismatches

- **Stereo source → one mono speaker:** L and R are summed into one channel.
  Everything sounds centered and separation is lost.
- **Mono source → stereo system:** the same signal goes to both sides (dual mono,
  playback sense). It sounds centered ("phantom center").
- **Two matching speakers can form a stereo pair:** one becomes Left, one Right.
  They should be the same model or have the same sound so the image is balanced.
  Mono material is duplicated to both and fills the room more evenly.

---

## Practical rules for our projects

General audio practice (not from the two articles), added for context:

- **Check the mix in mono.** Any stereo mix should still sound right when L+R are
  summed, because many PA systems, phones, and venue speakers play mono. Wide stereo
  effects and out-of-phase content can thin out or cancel when summed.
- **Lead vocal stays centered/mono.** Put width in effects (reverb, delay, doubling,
  harmonies), not in the dry vocal.
- **Linked stereo processing:** when an effect is stereo, Left and Right controls
  (gain, EQ, compression, mute) should move together unless deliberately unlinked.
- **Dual-mono processing:** when two inputs are unrelated, keep their settings and
  routing fully independent. Never link them by accident.

### VE-22 Studio (BOSS VE-22 Vocal Performer)
- When the app routes audio through the pedal or captures USB audio, label each
  path clearly as **Mono**, **Stereo (linked)**, or **Dual mono (independent)**.
- In the UI, stereo output meters/controls should be shown as a linked pair. If the
  pedal is used with a mono input and stereo output, show that the dry voice is
  centered while effects such as reverb or delay may spread across L/R.
- In measurement/test features, offer a **mono-sum check** (L+R) so users can hear
  whether stereo effects collapse badly on a mono PA.
- If the user picks a single output (mono PA), sum or select channels on purpose.
  Do not just drop the Right channel.

### DMX Studio (song-synced light shows)
- For song analysis (beats, sections, energy), analyze a **mono sum** of the track,
  so results don't change with stereo panning.
- Stereo/channel differences can optionally drive left/right lighting effects
  (for example a pan-based sweep across the two LED bars), but core timing should
  come from the mono sum.
- Venue playback is often mono. Don't make show cues depend on content that only
  exists on one side of the stereo mix.

### Live events and studio
- Distributed background speakers in a room or venue: run them mono for even
  coverage.
- A stereo pair for a performance only works for listeners between the speakers.
  For a large crowd or an uneven room, a mono PA mix is often safer.
- Stereo speaker pairs should match (same model).
