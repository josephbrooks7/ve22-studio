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
