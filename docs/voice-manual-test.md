# Voice: Manual Test Kit

For maintainers. `dev/voice-manual-test.sh` measures voice on real audio devices on a Linux
host with PipeWire. It covers what CI cannot: SDL's PipeWire driver, device buffers, the voice
activity gate on speech, and the delay from one person's microphone to another person's
speakers. It creates virtual devices for the test and removes them afterwards. Nothing plays on
your speakers, and nothing is read from your microphone.

CI covers the rest without audio hardware: `dev/voice-proof.sh` (file sinks and SDL's disk
driver), and the unit tests of the gate, the jitter buffer and the engine. The design is
`docs/plan/voice-rooms-design.md`, sections 6.3 and 6.4.

## Running It

```sh
./dev.sh up                          # or any running server
dev/voice-manual-test.sh             # default server 127.0.0.1:12345
dev/voice-manual-test.sh host:port   # another server
```

It needs `pactl`, `pw-cat`, `pw-record` and `pw-link` (PipeWire's tools, with pipewire-pulse),
plus `sox`, and stops unless `pactl info` reports a PipeWire server. Without `espeak-ng` it
skips the speech phase. Without `python3` and numpy it skips the analysis of the tone's
dropouts, the speech, the bursts and the clicks, but still runs voice-check on the tone. It
builds the client and `dev/tools/voice-check` with the host's `odin`; if that fails, it builds
them in the dev image (`./dev.sh shell`). The client is the same one users run: SDL's PipeWire
driver, and the default voice settings of a fresh profile.

A run takes about two and a half minutes. Each run makes two throwaway accounts on the server
(`voice-mt-a-…` and `voice-mt-b-…`), which join room 1's voice. Use the dev pod, not the
tester server. If either client leaves voice or loses its connection during the run (a server
restart, for example), the run stops, because a re-join starts fresh counters.

Settings, all optional, as environment variables:

| Variable | Default | Meaning |
| --- | --- | --- |
| `HAYCHAT_VOICE_MANUAL_ROOM` | `1` | Room to join (ignored in encrypted mode) |
| `HAYCHAT_VOICE_MANUAL_ENCRYPTED` | `0` | `1` measures voice in an encrypted room instead (below) |
| `HAYCHAT_VOICE_MANUAL_PSQL` | `dev.sh psql` | psql command that encrypted mode uses to make A an admin |
| `HAYCHAT_VOICE_MANUAL_PHASES` | `tone speech taps bursts clicks` | Phases to run |
| `HAYCHAT_VOICE_MANUAL_LEVELS` | `-6 -18 -30` | Peak levels of the speech, in dBFS |
| `HAYCHAT_VOICE_MANUAL_NOISE_DB` | `-60` | Pink noise under the speech, RMS in dBFS |
| `HAYCHAT_VOICE_MANUAL_THRESHOLD_DB` | the client's default | A's voice activity threshold |
| `HAYCHAT_VOICE_MANUAL_NOISE_SUPPRESSION` | `0` | `1` turns noise suppression on for A's microphone (`voice-noise on`, #170): the client's rule, so RNNoise, as the measurements below had it, or with `HAYCHAT_VOICE_MANUAL_ECHO_CANCELLATION=1` WebRTC's suppressor behind AEC3 (#171). Off by default, as in the harness, so runs compare with older ones; the GUI's default is on |
| `HAYCHAT_VOICE_MANUAL_ECHO_CANCELLATION` | `0` | `1` turns AEC3 on for A's microphone (`voice-echo on`, #171), and with noise suppression on it switches the suppressor to WebRTC's. A plays into a null sink, so there is no echo to cancel: it measures what the canceller costs speech, the gate and the delay on real devices. The kit builds the wrapper with `deploy/build-linux-webrtc-apm.sh` (on the host, else in the dev image) unless `HAYCHAT_WEBRTC_APM_LIBRARY` names one |
| `HAYCHAT_VOICE_MANUAL_CLICKS` | `20` | Clicks in the latency train, and taps in the `taps` phase |
| `HAYCHAT_VOICE_MANUAL_CLIENT` | build one | Use this client binary, for example one built with a changed constant, to compare |
| `HAYCHAT_VOICE_MANUAL_KEEP` | `0` | `1` keeps the work directory with every recording and log |

### Encrypted Rooms

Voice in an encrypted room (protocol 21, `docs/plan/e2ee-voice-design.md`) seals every frame
and pads every Opus packet to one size per bitrate, so its quality is measured separately.
The first version used constant bitrate, which this comparison caught dropping a steady tone
(design section 8). Run the kit twice and compare the summaries:

```sh
dev/voice-manual-test.sh                                  # unencrypted baseline, room 1
HAYCHAT_VOICE_MANUAL_ENCRYPTED=1 dev/voice-manual-test.sh # encrypted room, padded packets
```

In encrypted mode A signs in once without audio, is made an admin with
`deploy/sql/make-admin.sql` through `HAYCHAT_VOICE_MANUAL_PSQL` (by default `./dev.sh psql`,
because the dev pod does not publish its database; another server needs its own psql
command), and signs in again. It then creates an encrypted Admin invite room named
`voice-mt-e2ee-…` and adds B. Once both have verified the room's member log, the phases run
as usual in that room. The kit checks that both joins report `encrypted` and that each client
accepted the other's voice key. The summary gets an `encrypted:` line with the frames B opened
and its drops: bad tag, no key, unknown key ID. All three should be 0. The room stays on the
server afterwards, like the accounts.

### What It Sets Up

| Node | What it is | Used by |
| --- | --- | --- |
| `HC-MT-Feed` (`hc_mt_feed`) | A null sink | The kit plays test material into it with `pw-cat` |
| `HC-MT-Mic` (`hc_mt_mic`) | `module-remap-source` on HC-MT-Feed's monitor: a virtual microphone | Client A: `voice-source device:HC-MT-Mic` |
| `HC-MT-B-Out` (`hc_mt_b_out`) | A null sink | Client B: `voice-sink device:HC-MT-B-Out` |
| `HC-MT-Probe` (`hc_mt_probe`) | A stereo null sink. HC-MT-Mic is linked to its left channel and HC-MT-B-Out's monitor to its right (`pw-link`) | One `pw-record` per phase |

The probe matters for timing. Two separate `pw-record` processes start at different moments,
so their files cannot be compared sample by sample. With one recorder, what A heard and what B
played are on the same clock, and the difference between the channels is the delay through
HayChat. It does not include the sound card's own output buffer, which adds the same few
milliseconds to any application.

A null sink with `media.class=Audio/Source/Virtual` (the recipe in design 6.3) does not work
as a microphone here: WirePlumber does not link a playback stream to a source, and `pw-cat`
then falls back to the default sink. That is why the kit uses a null sink plus a remap
source.

### Safety

- Every stream the kit starts names its virtual target and sets `node.dont-fallback = true`.
  A missing target is then an error instead of the default device. Without that property,
  `pw-cat --target` with a missing or unsuitable target plays on your default sink.
- The clients run with `SDL_AUDIO_DRIVER=pipewire`, `PIPEWIRE_NODE` set to their virtual node,
  and `PIPEWIRE_PROPS='{ node.dont-fallback = true }'`. If SDL resolved the device name to the
  default device, PipeWire would still connect the stream to the virtual node or refuse it.
- Before any sound plays, the kit checks with `pactl` that B's playback stream is on
  HC-MT-B-Out and A's capture stream is on HC-MT-Mic, and stops if either is not.
- It records the default sink and source first, and puts them back at once if loading a module
  changed them. It never sets them otherwise.
- The exit trap runs on success, failure and Ctrl-C. It closes the clients' input (EOF stops a
  client, with SIGKILL after 5 s; an older `HAYCHAT_VOICE_MANUAL_CLIENT` build with SDL audio
  open ignores SIGTERM, #36), stops
  `pw-cat` and `pw-record`, unloads every module the kit loaded, and compares the module list
  with the one from the start. The last line says whether they match:
  `cleanup: unloaded 4 modules; module list and default devices are as before`. When another
  program loaded or unloaded modules meanwhile, it says so and lists them instead; that is not
  the kit's to undo. A module of the kit's still loaded, or an `hc_mt_*` node still present,
  prints a `WARNING: still loaded:` line and makes the run fail.
- If a run is killed with SIGKILL, nothing can clean up. The next run refuses to start while a
  `hc_mt_*` node exists. Remove leftovers with
  `pactl list short modules | awk '/hc_mt_/ {print $1}' | xargs -r -n1 pactl unload-module`.

## Reading the Output

Every phase prints both clients' counter changes (`voice-stats` before and after), and then
its analysis. A summary at the end has one line per phase:

```text
==> [voice-manual] summary
    tone: voice-check pass: 7.51 s recorded, 6.00 s of tone from 0.70 s (1 run(s), 11
      window(s)); 440.00 Hz (worst +0.00 Hz, target 440.00 ± 5.00); level -9.03 dBFS
      (expected -9.03 ± 6.00); SNR 73.4 dB (worst 68.3, min 20.0); dropouts 0; A sent 315,
      B received 315, FEC 0, PLC 0, late 0
    speech peak -6 dBFS (speech -24.2 dBFS): heard 99.6 % of speech frames, starts clipped
      0/9 (mean 4 ms), ends clipped 0, background sent 0 ms; A sent 698 gated 700, B spurts
      6, FEC 0 PLC 0
    speech peak -18 dBFS (speech -36.1 dBFS): heard 98.3 % of speech frames, starts clipped
      4/9 (mean 21 ms), ends clipped 0, background sent 0 ms; A sent 673 gated 720, B spurts
      6, FEC 0 PLC 0
    speech peak -30 dBFS (speech -47.0 dBFS): heard 80.7 % of speech frames, starts clipped
      8/10 (mean 111 ms), ends clipped 0, background sent 0 ms; A sent 541 gated 856, B
      spurts 15, FEC 0 PLC 0
    taps: 5 of 20 taps opened the gate; A sent 80 frames
    bursts: spurt-start delay p50 150.4 ms, p95 158.2 ms (10/10 heard), B spurts 10
    clicks: mouth-to-ear p50 135.8 ms, p95 135.8 ms (20/20 heard), B late 0, FEC 0 PLC 0,
      depth 3
==> [voice-manual] done
==> [voice-manual] cleanup: unloaded 4 modules; module list and default devices are as before
```

(Long lines are wrapped here.)

| Phase | What it plays into A's microphone | What it reports |
| --- | --- | --- |
| `tone` | 440 Hz at amplitude 0.5 for 6 s | voice-check on B's output: frequency, level, SNR. Also *dropouts*: runs of digital silence of 1 ms or more inside the tone, meaning B's playout queue ran dry |
| `speech` | Six espeak-ng sentences, 1.5 s apart, at each peak level, over a pink noise floor, with A on voice activity | Speech level at A's microphone; share of speech frames that reached B; words whose start or end was clipped by more than 20 ms; background noise sent more than a hangover after any speech |
| `taps` | 5 ms clicks 1.007 s apart (so they fall at every position within a 20 ms frame), as many as `HAYCHAT_VOICE_MANUAL_CLICKS`, on voice activity | How many taps opened the gate (B's talk spurts). An open gate sends at least one hangover of background |
| `bursts` | Ten 300 ms 1 kHz bursts, 1.507 s apart (every frame position again), on voice activity | Delay from a burst's start at A to its start at B. This is the delay of a talk spurt's first syllable: the gate waits for a second loud frame, and the jitter buffer adds its pre-roll |
| `clicks` | The click train, with A's gate held open | Steady-state mouth-to-ear delay per click, p50 and p95 |

Counters: `A sent` and `gated` are frames A encoded and frames the gate held back (20 ms each).
`capture dropped` counts frames A threw away because its capture queue backed up. `B received`
counts frames that reached B's jitter buffer. `FEC` and `PLC` count frames B rebuilt or
concealed. `late` counts frames that arrived after their playout time, and `spurts` counts
talk spurts B heard. `jitter` is B's interarrival jitter estimate in milliseconds, and `depth`
its jitter buffer target in frames of 20 ms.

How the speech analysis decides: a 10 ms frame is *speech* when the clean (noise-free)
material is within 40 dB of its loudest frame and not under the noise floor. It is *heard*
when B's output in that frame, shifted by the measured delay, is not digital silence. B plays
nothing at all while A's gate is closed, so heard and not heard are easy to tell apart. Words
are speech runs merged across gaps under 150 ms.

## What Good Numbers Look Like

On a loopback server (the dev pod on the same machine):

| Measure | Good | Investigate |
| --- | --- | --- |
| Tone | voice-check PASS: 440 Hz ±1, level within 1 dB of −9 dBFS, SNR above 60 dB, 0 dropouts | Any dropout, or a level more than 3 dB off |
| FEC, PLC, late on loopback | 0 | Any: packets were lost or late with no network in the way |
| `capture dropped` | 0 | Any: the voice thread fell behind the microphone |
| Speech at −24 dBFS (a normal microphone) | ≥ 99 % heard, no clipped starts or ends | Under 98 % |
| Speech at −36 dBFS (a quiet microphone) | ≥ 95 % heard, a few starts clipped by one frame | Under 90 %: the threshold is too high for quiet microphones |
| Speech at −47 dBFS (below the default threshold) | Partly heard; the user has to raise gain or lower the threshold | — |
| Background sent beyond the hangover | 0 ms at a −60 dBFS floor | Anything: the gate lets silence through |
| Click delay (`clicks`) | p50 under 150 ms, p95 within 10 ms of p50 | p50 over 150 ms (design 6.4's loopback target), or a wide p95: jitter |
| Spurt start (`bursts`) | Within about 25 ms of the click delay | More: the attack or the pre-roll is too long |

Over a LAN, add the network's round trip to the delays; the design's target is under 200 ms.

## Measurements and Tuning (H8)

Measured on 2026-11-05 on the maintainer's Fedora 44 host: PipeWire 1.6.11 with a quantum of
2048 (min-quantum 1024), SDL 3.4's PipeWire driver, and a server from `main` at `c484ed7` in a
local pod (loopback); runs 7 and 8 use `main` after H8a and V1 (protocol 13), client and
server. Each line is one run of the kit. A variant is a client built with one
constant changed (`HAYCHAT_VOICE_MANUAL_CLIENT`), or the default client at another threshold
(`HAYCHAT_VOICE_MANUAL_THRESHOLD_DB`).

Delay and losses, with the defaults:

| Run | Tone | Clicks p50 / p95 | Spurt start p50 / p95 | B jitter, depth | FEC, PLC, late |
| --- | --- | --- | --- | --- | --- |
| 1 | PASS, 440.00 Hz, −9.04 dBFS, SNR 73.9 dB, 0 dropouts | 128.0 / 128.0 ms | 157.7 / 167.1 ms | 2.3 ms, 3 | 0, 0, 0 |
| 2 | PASS, 440.00 Hz, −9.04 dBFS, SNR 72.6 dB, 0 dropouts | 133.1 / 133.1 ms | 147.1 / 155.1 ms | 2.2 ms, 3 | 0, 0, 0 |
| 3 | PASS, 440.00 Hz, −9.04 dBFS, SNR 74.2 dB, 0 dropouts | 143.8 / 143.8 ms | 150.4 / 162.0 ms | 2.0 ms, 3 | 0, 0, 0 |
| 4 | PASS, 440.00 Hz, −9.03 dBFS, SNR 73.4 dB, 0 dropouts | 135.8 / 135.8 ms | 150.4 / 158.2 ms | 2.4 ms, 3 | 0, 0, 0 |
| 5 | PASS, 440.00 Hz, −9.03 dBFS, SNR 74.1 dB, 0 dropouts | 131.8 / 131.8 ms | 148.2 / 160.3 ms | 2.1 ms, 3 | 0, 0, 0 |
| 6 | PASS, 440.00 Hz, −9.05 dBFS, SNR 73.6 dB, 0 dropouts | 141.1 / 141.1 ms | 150.5 / 162.5 ms | 2.9 ms, 3 | 0, 0, 0 |
| 7 | PASS, 440.00 Hz, −9.04 dBFS, SNR 73.4 dB, 0 dropouts | 145.1 / 145.1 ms | 150.5 / 162.0 ms | 2.4 ms, 3 | 0, 0, 0 |
| 8 | PASS, 440.00 Hz, −9.03 dBFS, SNR 75.1 dB, 0 dropouts | 146.5 / 146.5 ms | 150.4 / 162.0 ms | 2.5 ms, 3 | 0, 0, 0 |

Runs 1 and 2 spaced the bursts exactly 1.5 s apart, so every burst of a run started at the
same position in a frame; later runs use 1.507 s, and their p95 covers every position. The
click delay does not vary within a run (p50 = p95), but it moves between runs by up to 19 ms.
That depends on where A's capture and B's playback quanta happen to fall relative to the 20 ms
frames, which is fixed when the devices open. A spurt starts 4 to 30 ms later than the steady
state of the same run: the gate drops the first loud frame (its attack), and where the onset
falls inside a frame adds up to one frame more.

Voice activity: speech over a −60 dBFS pink noise floor unless a row says otherwise. Each
cell gives three numbers:

- the share of speech frames heard at B;
- how many words had their start clipped (of about 9 words, but 27 at the quietest level over
  −50 dBFS noise, where the noise splits words), with the mean clip in brackets;
- how much background was sent beyond the hangover.

All rows come from one session (run 3 and its variants). Across runs 3 to 8 the defaults heard
99.6–99.9 % of the −24 dBFS speech, 97.7–98.3 % at −36 dBFS and 66–81 % at −47 dBFS, with
the same clipping, and 4 or 5 of 20 taps opened the gate.

| Gate | Speech −24 dBFS | Speech −36 dBFS | Speech −47 dBFS (−43 over −50 noise) | Taps opening the gate |
| --- | --- | --- | --- | --- |
| **Default:** −45 dBFS, attack 2, hangover 300 ms | 99.7 %, 0, 0 ms | 98.0 %, 4 (24 ms), 0 ms | 70.7 %, 8, 0 ms | 5 of 20 |
| Default over −50 dBFS noise | 99.7 %, 0, 0 ms | 97.9 %, 3, 0 ms | 89.8 %, 7, 0 ms | 5 of 20 |
| Threshold −50 dBFS | 99.7 %, 0, 0 ms | 98.5 %, 2, 0 ms | 94.4 %, 6, 0 ms | 4 of 20 |
| Threshold −50 dBFS over −50 dBFS noise | 100 %, 0, **11.7 s** | 100 %, 0, **11.7 s** | 100 %, 0, **12.6 s** (the gate never closed: 1 spurt) | 4 of 20 |
| Attack 1 frame | 100 %, 0, 0 ms | 98.7 %, 3 (16 ms), 0 ms | 87.3 %, 8, 0 ms | **20 of 20** |
| Attack 1 frame over −50 dBFS noise | 100 %, 0, **330 ms** | 98.9 %, 1, **330 ms** | 96.0 %, 1, **660 ms** | **20 of 20** |
| Hangover 200 ms | 99.9 %, 0, 0 ms | 96.6 %, 5 (30 ms), 0 ms | 62.2 %, 10, 0 ms (26 spurts, not 14) | — |

No configuration had word ends clipped. The hangover covers every word's tail even at
200 ms. Its real job is to hold a sentence together: at 200 ms the quiet sentences broke into
almost twice as many spurts, and each new spurt loses its first frame to the attack.

Other variants:

- **Playout queue of 1 frame** (`VOICE_PLAYBACK_TARGET_FRAMES`): the tone failed voice-check
  with 290 dropouts in 6 s (SNR 15.5 dB, 459.5 Hz), and the click delay rose to 397 / 657 ms
  with 2 of 20 clicks lost. One frame (960 samples) is less than PipeWire's smallest quantum
  (1024), so every device pull empties the queue.
- **The attack** with one frame starts a spurt 10 ms sooner (139.8 / 147.9 ms against
  150.4 / 162.0 ms in the same session).

Decisions. No default changed, so `client/config.odin` and `config_test.odin` stay as they are.

- **Voice activity threshold stays at −45 dBFS** (`voice_vad_threshold_db`). It passes 98 % of
  speech from a quiet microphone (−36 dBFS) and sends no background over a −50 dBFS floor.
  −50 dBFS would hear more of a very quiet voice (94 % against 71 % at −47 dBFS), but with a
  −50 dBFS floor (a fan, a laptop microphone) the gate never closed. Sending a room's noise
  all the time is worse than asking a quiet user to raise the gain: they can see the problem
  on the meter, and the tester guide tells them what to do.
- **Attack stays at 2 frames** (`VOICE_VAD_ATTACK_FRAMES`). One frame gains 1–2 % of quiet
  speech and 10 ms at a spurt's start, but every tap opened the gate (20 of 20 against 5 of 20),
  and with a −50 dBFS floor it sent 0.3–0.7 s of background where two frames sent none.
- **Hangover stays at 300 ms** (`VOICE_VAD_HANGOVER_FRAMES`): no clipped word ends in any run,
  and fewer, longer spurts than 200 ms.
- **Jitter buffer default depth stays at 3** (`JITTER_DEFAULT_DEPTH`): on loopback the
  measured jitter was 1.9 to 3.4 ms, which the buffer's own adaptation (`jitterDepthForJitter`)
  also maps to 3, with no late, FEC or PLC frames in any run. A smaller default would only
  apply to a speaker's first 16 frames before the buffer adapts.
- **Playout queue stays at 2 frames** (`VOICE_PLAYBACK_TARGET_FRAMES`): see above.

In these runs a word's first 20 ms was lost when the gate opened, because the first frame of the
attack was dropped. Since #35 it is sent (next section). The spurt-start delay sits at the design's 150 ms loopback target, and the steady state
is under it.

## The First Frame of a Talk Spurt (#35)

The gate still needs two loud frames in a row to open. The first of them is now kept, as it comes
out of echo cancellation and noise suppression, and sent just before the second one. It is never a
frame from before a mute ended or before the push-to-talk key went down, because those start the
attack over, also when they come and go between two frames. After a stall of the microphone it is
left out when it is more than 100 ms old.

Measured on 2026-12-30 on the same host (PipeWire 1.6.12, quantum 2048, min-quantum 1024), a
private server on loopback, the defaults of the kit, both clients of the same build, runs of both
builds in turn:

| Measure | Before (4 runs) | Now (3 runs) |
| --- | --- | --- |
| Speech −24 dBFS heard, mean clip of word starts | 99.6–99.7 %, 3–4 ms | 100 %, 0 ms |
| Speech −36 dBFS heard, mean clip of word starts | 97.8–98.4 %, 18–26 ms | 98.7–99.1 %, 11–16 ms |
| Speech −47 dBFS heard | 72.1–82.5 % | 75.5–77.5 % |
| Background sent beyond the hangover | 0 ms | 0 ms |
| Taps that opened the gate, of 20 | 4–5 | 5 |
| Spurt start p50 / p95 (`bursts`) | 148.2–150.5 / 158.2–162.5 ms | 137.8–143.1 / 147.2–153.5 ms |
| Clicks p50 | 130.4–141.1 ms | 130.4–145.1 ms |
| B's depth, late, FEC, PLC | 3, 0, 0, 0 | 3, 0, 0, 0 (one PLC in one run) |

- **The first word:** at a normal level (−24 dBFS) nothing is missing any more. A quiet voice
  (−36 dBFS) still loses what is under the threshold before the first loud frame.
- **Taps** open the gate as often as before, and a tap that does sends one frame more.
- **A spurt's start** is heard about 10 ms sooner, because the sound begins somewhere in the frame
  that was dropped. The clicks, in the middle of a spurt, take as long as before.

The two frames leave together, so the first one comes 20 ms later than its place in the stream. The
listener's jitter buffer sees that by the second one's arrival. It counts its pre-roll from that one
and leaves the first one out of its jitter estimate. Without that, two more runs had the spurts
start at 159.8 / 167.2 ms, 20 ms later. A listener with an older client hears it like that, and
their jitter estimate rises by 1.1 to 1.4 ms, which can add a frame of depth on a path that is
already unsteady.

## Late Frames

The runs above had a quiet path and lost nothing. In December 2026 the live proof failed on busy
machines although every frame had arrived: some came too late to play. The cause was in the
client, not in the proof or in SDL's disk driver.

The playout queue took a talk spurt's 60 ms of pre-roll out of the jitter buffer as soon as the
spurt started. How much was left for late frames depended on where the device's buffer happened
to start: between almost nothing and 20 ms with a buffer of 1024 samples, which is SDL's usual
size. A frame later than that was given up while SDL still had 20 to 40 ms to play. When a path
then stayed a few milliseconds slower, frames were lost until the spurt ended.

Now a frame that is not there yet is given up only when the device's next pull would run out,
and a missing frame that no newer one has overtaken is concealed once and still waited for.

A simulation with the client's jitter buffer and the rule of the playout loop, 40 runs of one
long talk spurt each, every run with another position of the device's buffer. "Lost" is what the
listener heard as neither the frame nor its FEC copy, and the worst run is the share of frames
that did not play as sent:

| Device buffer and path | Lost, before → now | Worst run, before → now | Mean delay, before → now |
| --- | --- | --- | --- |
| 1024 samples, frames up to 3 ms late | 0 → 0 % | 0.3 → 0.1 % | 66 → 66 ms |
| 1024, up to 20 ms late | 1.7 → 0 % | 16 → 0.1 % | 74 → 74 ms |
| 1024, up to 40 ms late | 11.6 → 0 % | 48 → 0.1 % | 82 → 87 ms |
| 480 (Windows), up to 40 ms late | 4.2 → 0 % | 33 → 0.1 % | 85 → 85 ms |
| 1024, path 15 ms slower from the 2nd second on | 10 → 0 % | 45 → 0.1 % | 70 → 67 ms |
| 1024, nothing arrives for 80 ms, every 5 s | 1.2 → 0.1 % | 1.8 → 0.2 % | 66 → 120 ms |
| 1024, 5 % of the frames lost | 1.6 → 0.3 % | 5.9 → 6.0 % | 66 → 84 ms |
| 1024, clocks 50 ppm apart, 30 minutes | 6.1 → 0 % | 7.4 → 0 % | 68 → 53 ms |

The delay is from sending a frame to when SDL plays it, with 10 ms for the network and without
the device's own buffer. It grows only where frames came late or got lost, by at most 100 ms at
once and 20 ms more every 50 s. The next talk spurt starts at the usual depth again; within a long
one it comes down slowly (Delay Given Back, below). With a buffer of 2048 samples the old queue was
too small and ran empty for 3.7 s of every minute; it now follows the buffer's size and does not.

When the last frame of a talk is lost and the next talk starts a few frames later, the buffer
waits for frames that were never sent. That takes at most five frames of the budget and ends at the
next real pause.

With two real clients on SDL's disk driver, as in the live proof, on a machine with 48 threads at
a load average of 110 to 180, 44 talks of 4 s with each client side by side:

| Client | Talks that failed the proof's check | Talks with late frames | Late frames, of about 9000 |
| --- | --- | --- | --- |
| Before | 6 of 44 | 13 | 263 |
| Now | 0 of 44 | 0 | 0, and 6 concealments that waited for a frame |

What stays open: a device that takes two buffers of 1024 samples at once empties a queue of two
frames each time, before and now. No device measured here does that. In the simulation a device
with a buffer of 8192 samples (171 ms) loses frames for minutes even on a steady path, because one
buffer is more than the frames that may be waited for at once; nobody has seen such a device, and
4096 samples are fine. The delays under Measurements and Tuning are from before this change. They
should not have changed, because the pre-roll is the same, but nobody has measured that on real
devices yet.

## Delay Given Back (#345)

With push-to-talk and voice activity the next pause takes the delay back that late frames added. An
open microphone is one long spurt, so there it used to stay. It also grew without a late frame: a
sender's clock that runs 100 ppm faster than the listener's playback adds 6 ms a minute.

Now a listener gives one frame, 20 ms, back at the end of a period of 50 s in which every frame had
at least 20 ms more than it needed between its arrival and its playing. What a frame needs is the
target depth, or a device's buffer when that is more. The frame left out is one of background
between two words, and it fades into the next one over 5 ms. Without background, as in music without
a pause, the delay stays.

**When.** The client's jitter buffer in a model of the sink and the path, 30 minutes in one spurt, a
device buffer of 1024 samples, half a second of background every 3 s, the delay from sending to
playing without the device's own buffer. More concealed frames is what giving back costs: a path
that stalls again needs the delay again.

| Path | Delay before | Delay now | More concealed frames |
| --- | --- | --- | --- |
| Steady, or up to 15 ms of jitter | 48 ms | 48 ms | 0 |
| Up to 40 ms of jitter | 69 ms | 69 ms | 0 |
| One stall of 100 ms | 128 ms to the end | 68 ms after 3.5 minutes | 0 |
| 20 ms slower every minute for 15 minutes, then as at the start | 328 ms to the end | 68 ms after 12 more minutes | 0 |
| The sender's clock 100 ppm faster | 225 ms after 30 minutes | at most 85 ms | 0 |

What a path that stalls again and again costs depends on where the stalls fall in the periods of
50 s, so these are means of 24 runs that start at different places, the delay from the tenth minute
on:

| A stall of 100 ms every | Delay before | Delay now | More concealed frames (most) |
| --- | --- | --- | --- |
| 40 s | 116 ms | 116 ms | 0 |
| 60 s | 110 ms | 110 ms | 0 |
| 90 s | 128 ms | 120 ms | 9 (10) |
| 120 s | 113 ms | 110 ms | 14 (14) |
| 180 s | 128 ms | 106 ms | 17.5 (18) |
| 300 s | 110 ms | 85 ms | 10 (12) |

So the worst case found is one more concealed frame every 100 s, 18 in 30 minutes. It is not more
with a file sink or with device buffers of 480, 2048 and 4096 samples, and on none of these paths
does giving back lose a frame.

One frame every 10 s after the first 50 s was tried too. With a stall every 90 s it cost 52 more
concealed frames where one a period cost 18 (both measured by the buffer's fill level, an earlier
form of the rule), so it stays at one.

**Which frame.** Speech from espeak-ng (four voices, 90 s) over noise, through Opus with HayChat's
settings. A frame is background when it is at most 3 dB louder than the quietest frame of the last
10 to 20 s and at least 10 dB quieter than the loudest:

| Pink noise | Frames that are background | Longest wait for one | Loudest speech in one |
| --- | --- | --- | --- |
| −70 dBFS | 18 % | 4.3 s | −71.5 dBFS |
| −60 dBFS | 18 % | 3.6 s | −63.7 dBFS |
| −50 dBFS | 21 % | 3.4 s | −50.6 dBFS |
| −45 dBFS | 23 % | 2.3 s | −46.8 dBFS |
| −40 dBFS | 29 % | 1.3 s | −41.4 dBFS |
| −35 dBFS | 30 % | 1.3 s | −37.3 dBFS |

So the speech that can go missing is below the noise it is in. With 4 dB instead of 3 it was as loud
as the noise at −40 and −35 dBFS. A fixed level would miss the case that matters: the gate stays
open just where the noise is above its threshold (−45 dBFS).

**What it sounds like.** 100 such frames of each recording were left out, and the 20 ms at the
splice compared with the 80 ms before and after it, in four bands up to 12 kHz: by how many dB the
loudest 5 ms in it stand out. The same was measured without a splice at the same places. Each cell
is the 95th percentile and the largest:

| Background | Without a splice | With one |
| --- | --- | --- |
| Pink noise, −70 dBFS | 1.4, 2.8 | 0.9, 2.1 |
| −60 dBFS | 2.3, 4.9 | 2.0, 4.9 |
| −50 dBFS | 1.9, 4.2 | 1.2, 3.2 |
| −45 dBFS | 1.8, 2.6 | 1.2, 2.6 |
| −40 dBFS | 2.0, 3.3 | 1.3, 7.0 |
| −35 dBFS | 1.6, 3.5 | 1.4, 2.6 |
| 60 Hz hum, −40 dBFS | 1.7, 3.6 | 1.0, 3.5 |
| A fan (117 and 233 Hz over noise), −40 dBFS | 1.8, 3.1 | 1.5, 3.1 |
| Typing over noise | 15.4, 20.8 | 7.9, 20.8 |

A splice does not stand out more than the background does by itself, but for one of the 100 at
−40 dBFS. Without the fade, 60 Hz hum at −40 dBFS stood out by 12 dB (95th percentile); fades of 10
and 20 ms were no better than 5 ms.

These are measurements of a simulation and of recordings. Nobody has listened on a real device yet.

**Echo cancellation** hears the frame left out and the fade exactly as they are played. With the
simulated echo (120 ms, −6 dB) and words of noise at −18 dBFS, what was left of the echo was at
most −73 dBFS in the 2.5 s after a splice, as before it. When a test let the canceller hear the
frame that was left out as well, it was −33 dBFS.

Between two clients (`voice-echo-sim 120 0.5`, such words from the other one, a stall of 140 ms and
the period shortened to 2 s) five calls gave one to four frames back, and six ran without. The
loudest 250 ms of what the other client got back, from 5 s on, was −90 to −92 dBFS with and
without. One of the five was at −70 dBFS, but from its first second on, before a frame was given
back, and no different after it. The cause of that was not looked for.

`testJitterBufferGivesDelayBackInALongTalk` and `client/voice_give_back_test.odin` keep these
properties, and `dev/voice-proof.sh` (delay given back) shows them between two clients.

## Opus DTX (#88)

DTX lets the encoder stop during silence: one or two bytes per frame that need not be sent, and a
real packet every 400 ms. It stays off. The voice activity gate already sends nothing in silence, so
DTX could only help while the gate is held open: push-to-talk held without speaking, or noise above
the threshold.

Measured on 2026-12-30 on the same host (PipeWire 1.6.12, quantum 2048), a private server on
loopback, `main` against a build with `dtx = true` that does not send packets of two bytes or less.
The gate was held open for 12 s per row. The numbers are all UDP datagrams of both directions with
their IP headers, with whatever else the two clients send, from the server's network counters:

| Microphone | Runs each | DTX off | DTX on |
| --- | --- | --- | --- |
| Silence (dither at −96 dBFS) | 3 | 76 kbit/s | 74–75 kbit/s |
| Steady pink noise, −51 dBFS | 3 | 105–106 kbit/s | 103–105 kbit/s |
| The same noise after one loud sound of 0.1 s | 3 | 104–106 kbit/s | 13 kbit/s |
| Steady noise, RNNoise on | 1 | 71 kbit/s | 12 kbit/s |
| Steady noise, encrypted room | 1 | 158 kbit/s | 153 kbit/s |
| Noise after a loud sound, encrypted room | 1 | 154 kbit/s | 16 kbit/s |

The client's engine alone, 30 s of input per row, one direction, counted as Opus plus 78 bytes per
datagram (voice header and tag 38, ENet 12, IP and UDP 28). That is the listener's direction; the
speaker's header is 4 bytes shorter. An encrypted room has 18 bytes more for the sealed payload,
which are in its row:

| Input, gate held open | DTX off | Every packet sent | Small packets not sent |
| --- | --- | --- | --- |
| Pink noise at −60, −50, −40 or −30 dBFS, or a hum | 50–52 kbit/s | the same | the same |
| Speech with pauses of 2.2 s over noise at −50 dBFS | 53 kbit/s | 44 kbit/s | 30 kbit/s |
| The same, encrypted room | 77 kbit/s | 77 kbit/s | 42 kbit/s |
| Speech with pauses over noise at −40 dBFS | 52 kbit/s | the same | the same |

- **An open gate over steady noise:** DTX saves nothing by itself. libopus took noise for silence only
  when it was far below something louder that came before, as at −50 dBFS after speech with peaks at
  −12 dBFS. At −40 dBFS, loud enough to hold the gate open, it did not.
- **Push-to-talk held in silence:** DTX saves 84 to 89 % after a loud sound such as speech, or with
  noise suppression on. For the speaker and for each listener that is about 46 kbit/s, 30 kbit/s with
  RNNoise and 69 kbit/s in an encrypted room (the last two from one run each). It lasts only as long
  as somebody holds the key and says nothing. A microphone that was silent from the start saved
  next to nothing (first row): its dither is steady noise too, with nothing louder before it. Only
  samples of exactly zero counted as silence at once (engine alone, 34 to 2 kbit/s).
- **What the listener's jitter buffer does:** it cannot tell a pause from loss. Each one is
  concealed for five frames and then silent, and every packet in between starts a new talk spurt:
  29 to 31 spurts and 150 to 160 concealed frames in 12 s without one lost frame. In the engine
  alone, with 5 % of the frames lost in 30 s of speech with pauses, it concealed 177 frames instead
  of 3, so the counters no longer show the loss. The noise is chopped: two thirds of the time
  silent, on and off 2.4 times a second. With RNNoise on there is nothing to chop.
- **In-band FEC** ran a few times although nothing was lost: 0 to 2 times per row in the table of the
  two clients, 6 times in the 30 s of speech with pauses, and never without DTX. A frame that is not
  sent still counts in the sequence. When the packet right after it is already there at its turn,
  the jitter buffer rebuilds it from that packet as if it were lost. What it played there was not
  looked for.
- **Speech after a pause** is whole (its first 60 ms within 0.5 dB), but its delay moves. In the
  engine alone it is 66 ms in every sentence without DTX and 46 to 166 ms with it. Clicks once a
  second reached the listener with a p95 delay of 158 and 173 ms with DTX, against 141 and 142 ms
  without (2 runs each).
- **Encrypted rooms:** every packet is padded to one size. Sent, the small packets save nothing. Not
  sent, they show anybody on the path when the speaker pauses while holding the key.

To turn it on, listeners would first need to be told of a pause and fill it with noise of their own,
which older clients do not. That is a lot for a key held in silence. Sending the small packets as
they are avoids all of it, but saves only the Opus bytes: 17 % for speech with pauses over noise
at −50 dBFS (53 to 44 kbit/s), and nothing in an encrypted room.

## Noise Suppression (RNNoise, #170)

Measured on 2026-11-25 on the same host (PipeWire 1.6.11, quantum 2048), `main` with #170, the
dev pod on loopback, the default threshold (−45 dBFS). Each pair is one run with
`HAYCHAT_VOICE_MANUAL_NOISE_SUPPRESSION=0` and one with `=1`. While RNNoise runs, voice
activity needs both the level threshold and a speech probability of at least 0.5
(`VOICE_VAD_SPEECH_PROBABILITY`). Each cell: speech heard at B, word starts clipped (mean
clip), background sent beyond the hangover.

| Speech level (noise floor) | RNNoise off | RNNoise on |
| --- | --- | --- |
| −24 dBFS (−60 dBFS pink) | 99.8 %, 0/9 (2 ms), 0 ms | 99.4 %, 1/9 (8 ms), 0 ms |
| −36 dBFS (−60 dBFS pink) | 98.3 %, 4/9 (21 ms), 0 ms | 97.5 %, 6/9 (30 ms), 0 ms |
| −47 dBFS (−60 dBFS pink) | 69.9 %, 8/10 (142 ms), 0 ms | 62.3 %, 9/10 (188 ms), 0 ms |
| −24 dBFS (−40 dBFS pink) | 100 %, 0/10, **11.7 s** (gate never closed) | 99.3 %, 0/10 (7 ms), 0 ms |
| −33 dBFS (−40 dBFS pink) | 100 %, 0/20, **12.3 s** (gate never closed) | 99.7 %, 0/20 (1 ms), 0 ms |
| −38 dBFS (−40 dBFS pink) | 100 %, 0/38, **13.3 s** (gate never closed) | 68.3 %, 9/36 (17 ms), 0 ms |

- **Noisy rooms:** with a −40 dBFS floor the level gate alone stays open and sends the noise
  all the time; with RNNoise it sends none, and speech 7 dB or more above the noise comes
  through whole. Speech barely above the noise (−38 over −40 dBFS) loses about a third.
- **Quiet rooms:** RNNoise costs a little: word starts lose about 6 to 10 ms more, and quiet
  speech under the threshold is cut more. 0.5 stays the threshold.
- **Not speech:** with RNNoise no tap opened the gate (0 of 20, against 5), and only 1 of the
  10 bursts did, so the `bursts` phase measures nothing then: run it with RNNoise off. The tone
  phase is unchanged (SNR 76.0 dB, level −9.83 dBFS, 0 dropouts).
- **Delay:** clicks (gate held open) took 166.5 ms against 142.5 ms. RNNoise adds 10 ms; the
  rest is within the run-to-run spread of the quantum alignment (up to 19 ms, above).

## Echo Cancellation (AEC3, #171)

Measured on 2026-11-25 on the same host and setup as above, `main` with #171. A plays into a
null sink, so there is no echo: these runs show what AEC3 and WebRTC's noise suppressor cost
speech, the gate and the delay. Each cell as above: speech heard, word starts clipped (mean
clip), background sent beyond the hangover (0 ms in every run).

| Settings on A | Tone (−9 dBFS sent) | Speech −24 dBFS | Speech −36 dBFS | Speech −47 dBFS | Taps | Clicks p50 |
| --- | --- | --- | --- | --- | --- | --- |
| Noise suppression on, echo off (RNNoise) | −9.95 dBFS | 99.3 %, 1/9 (9 ms) | 97.8 %, 4/9 (27 ms) | 64.5 %, 9/10 | 0 of 20 | 163.9 ms |
| Both on (WebRTC behind AEC3, the GUI default) | **−28.15 dBFS** (voice-check FAIL) | 99.4 %, 0/9 (8 ms) | 97.1 %, 6/9 (36 ms) | 70.0 %, 8/10 | 0 of 20 | 147.6 ms |
| Echo cancellation alone | −9.42 dBFS | 99.8 %, 0/9 (2 ms) | 97.7 %, 4/9 (28 ms) | 66.8 %, 9/10 | 7 of 20 | 147.6 ms |

- **Speech** is unharmed by AEC3 and by WebRTC's suppressor: every speech cell is within the
  run-to-run spread of the RNNoise and plain runs.
- **The tone phase fails with both on, by design of the suppressor:** WebRTC's noise
  suppression treats a steady tone from the first frame as noise and takes 19 dB off it for
  the whole 6 s (the unit and live proofs saw 9 dB for the first 1.5 s). Speech is not steady,
  so the speech phases pass. Run the tone phase with noise suppression off, or RNNoise. A user's
  first words after joining are below.
- **AEC3 alone** costs nothing measurable: the gate behaves as without processing (7 of 20 taps,
  as the level gate does), and the delay is the plain client's.
- `bursts` heard only 2 of 10 with noise suppression on (either backend), as before; it needs
  noise suppression off.

### The First Words After Joining (#180)

WebRTC's suppressor learns the background from the first frames after a join. Measured on 2026-12-30
on the same host, both on, `HAYCHAT_VOICE_MANUAL_PHASES=speech` and
`HAYCHAT_VOICE_MANUAL_LEVELS="-6 -6"`, so that speech is the first thing A hears and the same six
sentences come again when the suppressor knows the background. The speech phase now prints what
happened to the level of each sentence and of its first half second. Three runs each:

| First half second of the first sentence, B against A's microphone | Right after joining | The same sentence again |
| --- | --- | --- |
| 0.5 s of −60 dBFS background before it (the kit's material) | −0.8, −0.5, −0.6 dB | −0.7, −0.6, −0.7 dB |
| Nothing before it but digital silence (that half second cut off) | −2.2, −2.2, −2.3 dB | −0.8, −0.9, −0.8 dB |

The same sentence through the capture stage alone, right after a reset and after 13 s of background
and other speech: how much quieter its first half second is, the mean and the worst of 16 (eight
espeak-ng sentences, eight recorded voices from alsa-utils):

| Background before the first word | Over −60 dBFS noise | Over −40 dBFS noise |
| --- | --- | --- |
| None | 5.2, 14.8 dB | 3.1, 6.8 dB |
| 0.1 s | 1.3, 3.0 dB | 2.3, 5.0 dB |
| 0.3 s | 0.3, 0.4 dB | 1.7, 2.6 dB |
| 0.5 s | 0.1, 0.2 dB | 0.8, 1.4 dB |
| 2 s | 0.0, 0.0 dB | 0.1, 0.3 dB |

"None" is not the second row of the live runs: there the suppressor had heard digital silence since
the join, here it has heard nothing at all.

So a user who joins and then speaks is not quieter (under 1.5 dB even over −40 dBFS noise). The
microphone is open from the join on, also while muted or with push-to-talk, so the suppressor knows
the background long before most first words. Two cases are quieter, for about half a second:

- somebody who is already talking in the first tenths of a second, while voice comes back after a
  reconnect, on another device, or when echo cancellation is turned on;
- by 1.4 dB, somebody whose microphone gives digital silence until they speak, such as one with a
  mute switch of its own.

Tried against that, and left out:

- **The Moderate level** instead of High: 4.3 dB instead of 5.2 with nothing before the first word.
- **RNNoise for the first second:** part of the loss moves to the words after it, and all of it stays
  when that second was digital silence. RNNoise behind AEC3 also takes speech away in double talk.
- **Half a second of −60 dBFS white noise through the suppressor after each reset:** no loss at all
  (0.0 dB at −60 dBFS), and double talk 1 dB better in its first two seconds. But an echo that is
  there from the first frame is then no longer learned as background. With speech as the echo and no
  noise at the microphone, −65 dBFS of it was left in the second second instead of −75, with −60 dBFS
  of noise −67 instead of −69. In
  `testVoiceCaptureStageCancelsADelayedEcho`, where the echo is noise, 27 dB of it were removed
  instead of 45, no more than by AEC3 alone. What is left is hard to hear, but the gain is half a
  second in a rare case, and the echo must not get worse for that.

Not tried: keeping what the suppressor learned when echo cancellation is turned off and on again.
It does not run in between, so it would start from the background of before the pause.

## Listening Yourself

The kit never plays anything you can hear. To listen to what B receives, connect HC-MT-B-Out to
your headphones yourself, only while you want to, and turn the volume down first:

Start the kit in one terminal. Once it prints `creating the virtual devices`, run this in
another terminal. It fails, rather than falling back to another device, while HC-MT-B-Out
does not exist:

```sh
pw-loopback \
	--capture-props='target.object=hc_mt_b_out stream.capture.sink=true node.dont-fallback=true' \
	--playback-props='target.object=YOUR_HEADPHONES_SINK node.dont-fallback=true'
```

`pactl list short sinks` lists sink names. Stop `pw-loopback` with Ctrl-C; it removes its
streams when it exits. To hear the kept recordings later, play a probe file's right channel:
`sox WORK_DIR/probe-speech-18.wav -d remix 2`. You can also test by hand with two GUI clients:
run `pactl load-module module-null-sink sink_name=hc_listen` and choose it as one client's
output, then loop that to your headphones the same way. Unload the module afterwards.

## Windows Manual Checklist

CI only type-checks the Windows client (`./check.sh`), so a person runs this list on Windows
before a release that changes voice (design section 9). Links, and the profile with its key
backups, have lists of their own below. Use the release zip, or a build with
the DLLs copied as the README says. [Windows Runs](#windows-runs) says when each step last ran and
what it showed; the [Windows test VM](windows-vm.md) can run most of them without a person, except
for hearing, real devices and games.

1. **libopus:** `libopus-0.dll` sits next to `haychat-client.exe`, and its licence is in
   `licenses\opus-LICENSE.txt`.
   Start the client and join voice: the voice bar says "Voice connected", not "Voice
   unavailable: libopus not found". Rename the DLL and restart: chat still works, and voice
   says libopus is missing. Put the DLL back.
2. **Device lists (WASAPI):** in **Settings → Voice**, the input and output lists show
   "System default" first and then every enabled Windows recording and playback device, with
   the names from the Sound control panel.
3. **Test microphone:** the meter moves when you speak, and you hear yourself through the codec
   with a short delay. The threshold line sits on the meter.
4. **Join with a second person:** you hear each other, and the speaking ring follows whoever
   talks. Check both voice activity and push-to-talk.
5. **Per-user volume and Mute for me:** still joined with a second person (a third helps), open
   the server's settings (the gear in its sidebar header) → **Voice**. Move their slider to
   0 %, 50 %, 100 % and 200 %: their loudness follows at once without a gap. Note any clipping
   on loud speech at 200 %. Choose **Mute for me**: they go silent for you only, still see you
   as unmuted, and the third person still hears them. Do both again from their row's
   right-click menu in the channel list. Leave and rejoin voice, then restart the client: the
   settings are kept.
6. **Mute and deafen:** mute stops sending at once, and the other side sees "muted". Deafen
   stops playback at once and also mutes. Undo both.
7. **Push-to-talk while focused:** hold the key with the HayChat window focused, and you are
   heard. With **In other windows too** off, click another window while holding the key,
   and sending stops.
8. **Push-to-talk in another window:** with **In other windows too** on (the default),
   Settings → Voice says push-to-talk also works in other windows. Join voice, focus another
   application (a browser, a game in windowed and in fullscreen mode, and an elevated
   window such as Task Manager), and hold the key: you are heard, and the speaking ring
   shows. Release it, and sending stops. Choose a letter key: typing it in a HayChat text
   field does not open the microphone, typing it in another window does. Note any game or
   elevated window where the key is not seen.
9. **Switching devices while joined:** choose another microphone and then another output. The
   session stays joined, and audio continues on the new device after a short gap.
10. **Unplugging a headset while joined:** voice moves to the system default, and the chosen
    device stays listed in Settings → Voice as "(not connected)". Plug it back in: voice returns
    to it. Then with the headset chosen as the output and one microphone (#310): unplug the
    headset, then the microphone, and plug the headset in again. You hear the others in it, and
    the voice bar says, from the moment the microphone is gone, that none is available and that
    the others do not hear you. Holding the push-to-talk key does not light your speaking dot.
    Plug the microphone in: they hear you again. Unplug it once more and plug in another one: the
    voice bar says "Microphone found: …" with its name and that you are muted, and nobody hears
    you until you press **Unmute**. Do the last part with Settings → Voice open, too, and once
    with it open while you unplug and closed before you plug in: the open page keeps SDL's audio
    running, which then connects the next microphone by itself (#319). Once more, but instead of
    pressing **Unmute** plug the first microphone in again and make it the system's default: the
    note goes, and you are still muted. Then choose a microphone by name, with another one
    plugged in, and unplug the chosen one: the other one is taken muted, with the same note. With
    **System default** the same change does not mute you. On Windows, with **System default** and
    one microphone (#357): hold the window by its title bar, unplug the microphone and plug in
    another one, and speak. Nobody hears you while you hold it; let go, and the voice bar says
    "Microphone found: …" and that you are muted. Once more with both plugged in: unplug the
    system's default while you hold the window, and the others hear you with the other one. On
    Linux with PipeWire (#362): put two microphones on one USB hub, make one of them the system's
    default, and pull out the hub several times while you are in voice with **System default**.
    HayChat goes on each time, and hears you with the microphone that is left, or says that there
    is none.
11. **Bluetooth headset (if you have one):** opening the microphone can switch the headset to
    its hands-free profile, which changes the sound quality. Note what Windows does, and
    whether HayChat keeps playing.
12. **Reconnect:** disconnect the network for a few seconds. The voice bar says "Rejoining
    voice…", and voice comes back without a click.
13. **A refused microphone (#310):** in Windows' Settings → Privacy & security → Microphone turn
    **Let desktop apps access your microphone** off and join voice. You hear the others, they see
    you as "muted", the voice bar names that place in the settings, and **Unmute** does nothing
    and says why when you point at it (#320). Turn it on again and click HayChat's window: the bar
    says "Microphone found: …", and you are heard only after **Unmute**.
14. **No microphone (#320):** unplug or disable every microphone and join voice: the same as in 13,
    with "No default audio device available". Plug one in: it is taken muted. Then choose **No
    microphone (listen only)** in Settings → Voice while you are in voice: Windows' microphone
    sign in the task bar goes, and stays away while you plug microphones in and out and join
    again. On Linux the same, with your desktop's sign or `pw-top`.

### Windows Voice Processing (Spike)

Whether Windows' own echo cancellation and noise suppression (the communications category,
Voice Clarity) can replace or must stay out of the way of HayChat's is measured with
`dev/tools/wasapi-probe`, not with the client: SDL 3.4.22 does not pass the category on
(#172). The steps are the Desktop Checklist in
[plan/2026-11-25-wasapi-communications-capture.md](plan/2026-11-25-wasapi-communications-capture.md#desktop-checklist);
run them on desktop Windows 10 or 11 with a real microphone and speakers, and report on #172.

### Links and the URL Scheme on Windows

The `haychat://` registration and the link hand-off between processes (#110, #109, #169, #168) ran
on Windows Server 2025 in a VM ([Windows Runs](#windows-runs)). Run them on a desktop Windows (10
or 11) before a release that changes them, with links clicked in a browser and a server that has an
invite code to give:

1. **Registration:** in PowerShell in the client's folder, run
   `.\haychat-client.exe --register-url-handler`. It prints that HayChat now opens
   `haychat://` links. `reg query HKCU\Software\Classes\haychat /s` shows the default value
   `URL:HayChat Protocol`, an empty `URL Protocol` value, `Application` with `ApplicationName` =
   `HayChat`, and `shell\open\command` = `"C:\…\haychat-link-opener.exe" "%1"` with the real path.
   Nothing is written under `HKEY_CLASSES_ROOT` directly, and no administrator prompt appears.
2. **A link with no window open:** paste an invite link into the Run dialog (Win+R) or a
   browser's address bar. HayChat starts and asks **Sign up on SERVER with an invite?**;
   **Continue** opens the sign-up screen with the code filled in. A browser that asks before it
   opens the link names HayChat (#348). No terminal window appears, not even for a moment, in this
   step and the next.
3. **A link with a window open:** with HayChat running, open another invite link. No second
   window opens; the running one comes to the front with the confirmation within about a second, and
   `%APPDATA%\haychat\link-handoff` is gone afterwards. Double-click the link so that the second
   click lands where **Continue** appears: the question stays, its button grey for half a second
   (#311). Leave a question open for a few seconds, go back to the browser and double-click another
   link where **Continue** is: neither the old question nor the new one is answered. Bring HayChat
   to the front with a click on **Continue** itself: that click does not count, the next one half
   a second later does. Open links again and again within five seconds: every link's question
   appears, but the window comes to the front only for the first and then flashes in the taskbar.
   Open `haychat://a:1/x%5C` and a link of 600 characters, with HayChat running and without: each
   time the window says **This link cannot be used**, and no other message appears (#348).
4. **Two windows:** start HayChat, then a second window on another profile (from a PowerShell
   with `$env:APPDATA` set to an empty folder; the same profile only raises the first, step 7).
   A link opened from the desktop goes to the first window. Close the second window and open
   another link: the first still takes it. Close the first, start a new one, open a link: the
   new window takes it.
5. **A path with spaces:** move the folder to one whose name has a space, run the
   registration again, and repeat step 2.
6. **Registration at startup (#169):** delete the key (`reg delete HKCU\Software\Classes\haychat
   /f`) and start HayChat by double-clicking it. The console prints that HayChat now opens
   `haychat://` links, and `reg query` shows the values of step 1. Close it and start it again:
   nothing is printed about links. Move the folder and start it from there: it prints the line
   again, with the new path. With `"register_url_handler": false` in `config.json`, delete the
   key and start it: the key stays gone.
7. **A second start (#168):** with HayChat running
   behind another window, double-click it again. The running window comes to the front with the
   keyboard within about a second, no second window and no error box appear, and no `raise-…`
   file stays in `%APPDATA%\haychat`. Do it again with the window minimized: it is restored.
   If the window only flashes in the taskbar, Windows did not let it take the foreground: report
   that. Then close it, run `.\haychat-client.exe --headless` in PowerShell and double-click
   HayChat: after about three seconds the box says "HayChat is already running with this
   profile".

### The Profile and Key Backups on Windows

How HayChat writes `config.json`, the key stores and key backups (#84). Run this on Windows before
a release that changes `client/atomic_file.odin` or `client/key_backup*.odin`, with a server where
somebody else is. Use a profile of its own, so that
no step touches your account: in PowerShell in the client's folder,
`mkdir C:\hctest; $env:APPDATA = 'C:\hctest'; .\haychat-client.exe`, and start HayChat from that
PowerShell window every time. The profile is then `C:\hctest\haychat`.

1. **A fresh profile:** choose a name, join the server, and right-click somebody → **Verify
   encryption…** → **Mark as verified**. The profile holds `config.json` and `keys\` with one
   `.json` file, and no `.tmp` file.
2. **Saving over a file:** change a setting, close HayChat and start it again. The setting is kept,
   it is the same account, and the person is still verified.
3. **Export:** Settings → **Keys** → **Export…** into a folder, once more over the same file, and
   to a USB stick if you have one. Each place holds the `.hckeys` file and no `.tmp` file. In the
   smallest window at 150 % display scale "Saved to …" is in view (#310).
4. **Import over the account:** restore the backup through its confirmation. HayChat connects again
   as the same account, the person is still verified, and the profile holds no `keys.import-…` or
   `keys.old-…` directory.
5. **Import into an empty profile:** close HayChat, rename `C:\hctest\haychat`, start HayChat and
   use **Restore from a key backup…**. It is the same account with the same person verified, also
   after another restart.
6. **Own copies:** close HayChat, copy `keys` to `keys.old` in the profile, start HayChat and close
   it. The copy is still there.
7. **Long paths (#310):** start HayChat with `$env:APPDATA` at folders whose path has 230, 250, 262
   and 300 characters, and once at a relative path. It starts without "Could not lock the profile",
   keeps a changed setting over a restart, and a second `--headless` client on the same folder
   exits with code 3.

Report anything that differs, with the Windows version and the device names.

### Windows Runs

**2026-12-24, Windows Server 2025 Standard Evaluation 24H2 (build 26100.32230) in the
[test VM](windows-vm.md)**, on an AMD Ryzen Threadripper 7960X host: the release archive of `main`
of that day (protocols 42 to 45) and of the branch `test/windows-vm`, 1920x1080. No physical
machine, no real microphone, speakers, headset or camera. A Linux client on the host was the second
person.

| Step | Result |
| --- | --- |
| Voice 1, libopus | Passed. Without the DLL: "Voice unavailable: libopus not found (libopus-0.dll: MOD_NOT_FOUND)", chat works. Settings → Voice also names a missing `rnnoise.dll` and `haychat-webrtc-apm.dll` |
| Voice 2, device lists | Passed with the VM's two outputs and one input |
| Voice 3, test microphone | Runs, on a microphone that records silence. **Hearing it needs a person** |
| Voice 4, a second person | A 620 Hz tone from the other client came out of the Windows sound card without a gap (`voice-check`: 620.00 Hz in one run of 7.9 s, −9.8 dBFS, 76.5 dB over the rest); the microphone's silence was sent and arrived. **Speech, and voice activity with it, need a person** |
| Voice 5, volume and mute per user | Measured in the recorded sound: 50 % is −6 dB, 200 % +6 dB, 0 % and **Mute for me** silent at once |
| Voice 6, deafen | Silent at once, and back |
| Voice 7 and 8, push-to-talk | Passed with real key events: with **In other windows too** on, holding Left Ctrl over Notepad opened the microphone about 25 ms later; off, only HayChat's window did, and moving the focus away while holding stopped it. The letter F typed into HayChat's composer did not open it, typed into Notepad it did. **Games and elevated windows were not tried** |
| Voice 9, switching devices | Passed for outputs, joined all the time. There was only one microphone |
| Voice 10, a device goes and comes back | Passed with the output disabled and enabled in Windows while joined: "(not connected)", the sound moves to the system default and returns. **Pulling out a real headset was not tried.** With the only microphone gone as well, voice ends when the chosen output comes back first: "Microphone not available: No default audio device available" |
| Voice 11, Bluetooth | Not possible in a VM |
| Voice 12, reconnect | Passed with the server stopped and started: "Reconnecting…", then voice rejoined by itself within a second |
| Links 1 to 6 | Passed, an invite link clicked in Edge included |
| Links 3, the window's place | Until this run the question stayed behind the browser; now the window comes to the front |
| Links 7, a second start | Passed: behind Notepad and minimized, started directly and by a double click in Explorer, in front within 2 s each time. With a headless client on the profile the box came after 3.5 s |
| Profile 1, 2, 4 to 6 | Passed. In 150 imports killed at a random moment the next start always had either the old account with its key stores or the restored one with its own, and nothing of the import was left. While another program held `config.json` or a key store open, the old file stayed whole and the next start finished |
| Profile 3, export | Passed on the disk; no USB stick. At 150 % scale in the smallest window the line "Saved to …" is below the visible part of the page |

What Windows did that is worth knowing:

- Windows Server denies programs the microphone until it is allowed in the privacy settings.
  HayChat then says "Microphone not available: WASAPI can't initialize audio client: Access is
  denied." and voice does not start.
- Windows Server has no font for Chinese, Japanese or Korean that HayChat finds; such text shows
  boxes. Emoji show.

## Global Push-To-Talk On Linux

`odin test client/hotkey` covers the X11 poller on Xvfb (with XTest pressing the key) and
the portal client against a mock GlobalShortcuts portal. Real desktops differ in what they
accept, so check by hand on each you can reach. Run the client from a terminal: the portal
works for an unsandboxed app only once it has registered its app ID (`chat.haychat.client`).

1. **X11 session** (`echo $XDG_SESSION_TYPE` says `x11`): choose push-to-talk, join voice,
   focus another window and hold the key. You are heard while it is held. Settings → Voice
   says push-to-talk also works in other windows.
2. **Wayland, KDE Plasma:** choose push-to-talk with F13 (or any non-modifier key) and join
   voice. A Plasma dialog asks to confirm the shortcut. Accept it: Settings → Voice names the
   shortcut, and holding it in another window sends. **Change shortcut** opens Plasma's
   dialog; a new key works at once. Leave and join again: no second dialog. Restart HayChat
   and join: Plasma remembers the shortcut.
3. **Wayland, KDE, Left Ctrl:** with the default Left Ctrl, nothing is proposed. Pick a key
   in the dialog, or cancel it: Settings → Voice then says the desktop cancelled the
   binding, and push-to-talk still works inside the window.
4. **Wayland, GNOME 48 or later:** the same as 2. On GNOME 47 or older, or Sway, Settings →
   Voice says the desktop has no GlobalShortcuts portal, and push-to-talk works inside the
   window.
5. **Release while switching windows:** hold the key in another window, alt-tab to HayChat
   and back while still holding it, then release. Sending stops on release, not before.

Report the desktop, its version, and what the dialog offered.

## Jitter Buffer Edges To Check By Hand

Two edges from the review of PR #17 (`docs/plan/2026-11-05-after-first-testers.md`) are hard
to reach on loopback. Check them by hand with two clients:

- **Fast push-to-talk re-press.** In push-to-talk mode, release the key and press it again
  within about 200 ms while speaking a long vowel. The listener should hear no gap or clipped
  syllable at the re-press.
- **Sender restart.** While both are joined, quit the speaker's client, start it again, join
  the same room's voice, and talk. The listener's `voice-stats` `depth`
  should come back to the loopback value (3) within a few spurts rather than staying high.
