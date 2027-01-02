# HayChat: the sound of a shared screen (#226) (2027-01-02)

`main` is at protocol 60 and migration 38. Nothing here is built. This document is what the
building packages get; the decisions marked **M** are the maintainer's to take. Numbers of the
protocol and of migrations are the next free ones today: a package takes the next free one when it
merges. "V5", "V11" and "V16" are decisions of
[the video design](2026-11-29-video-and-screen-sharing.md).

## Summary

Whoever shares a screen can share the computer's sound with it. Everybody who watches that screen
hears it in stereo; nobody else gets it, and nobody hears their own voice come back.

- **What is shared** is everything the computer plays except HayChat. It works whichever speakers
  the programs use, and nothing changes in what the sharer hears. Sharing one program only is the
  next step, not the first one.
- **The others' voices stay out** because HayChat's own sound is never taken, not because it is
  subtracted afterwards. Both ways were tried with real programs: on PipeWire HayChat links itself
  to each other program, and on Windows the system leaves out a process and its children. HayChat's
  tone was 106 dB or more below the others in both, which is as low as the trial could measure.
- **Where it works:** Linux with PipeWire (Wayland and X11), and Windows 10 from version 2004. On
  older Windows, and on Linux with the old PulseAudio server, the screen is shared without sound and
  HayChat says why.
- **On the wire** it is a third kind of video stream beside camera and screen. Watching, stopping,
  encryption, repair after loss and the server's limits exist for those and are used as they are.
  It takes about 170 kbit/s for each listener, next to up to 3000 for the picture.
- **In encrypted rooms** the sound is sealed like the picture. The server sees that sound is shared
  and when the computer is silent for longer than a second, not what is played.
- **For the listener** it has its own volume and mute, apart from the sharer's voice. Deafen
  silences it. It goes into the echo canceller's reference, so a listener with speakers does not
  send it back.
- **For the sharer** there is a **Sound** button while a screen is shared. It is off the first time,
  and it shows at any moment whether sound is going out.

It needs protocol 61 and migration 39, and is built in six packages (S-A to S-F). Clients and
servers must be updated together, as with every protocol.

**For the maintainer:** S2, S4, S10, S12, S14 and S16 below.

## What exists today

- **Video channel.** `VideoStreamKind` is Camera 0 and Screen 1, `VideoCodec` VP9 1
  (`common/video_wire.odin:83`, `:90`). Starting, stopping, subscribing, the stream list, bitrate
  orders, receiver reports, repair requests (NACK) and drop reasons all carry the kind. A frame is
  cut into fragments of at most 1200 bytes; `timestamp` counts at 90 kHz.
- **Encryption.** `deriveVideoKey` (`common/video_e2ee.odin:102`) makes a key from the sender's
  voice key, the stream's session ID and the kind. The sealed frame authenticates kind, codec,
  frame number, time stamp and flags. A third kind gets its own key without a change.
- **Server.** `server/video.odin`: checks of a start (`:1335`), default quality (`:423`),
  bandwidth allocator (`:877`), end of a stream (`:1043`) and of all of a user's (`:1098`), and
  the administrator's stop (#230, `:1119`), which ends and blocks every kind.
  `server/video_relay.odin` forwards on the network thread: a viewer gets nothing before a keyframe
  (`:715`), a keyframe empties the repair caches (`:905`), and loss is counted from gaps in the
  frame numbers.
- **Voice relay.** One list of recipients for each room, no subscriptions and no repair
  (`server/voice_relay.odin`).
- **Playing.** `client/voice_engine.odin` gives each speaker a mono SDL stream (`:2020`, `:2327`);
  the device is opened in stereo at 48 kHz (`client/voice_devices.odin:112`). What is played is
  added to the echo canceller's reference, mono, at the place where it will be heard (`:2465`).
- **Capture.** The microphone's path is `client/voice_capture.odin`. Nothing records what the
  computer plays.
- **Time.** Each picture source counts from its own start (`client/video_source.odin:219`,
  `client/video_screen_linux.odin:139`), so there is no common origin for sound and picture.
  A picture is shown as soon as it is decoded.
- **Watching.** `State_videoWatch` (`client/video_state.odin:1011`), and `Paused` while the user
  looks at another room (`State_videoEffectiveQuality`, `:926`).
- **Interface.** The voice bar's buttons (`client/view_video.odin:711`), a monitor picker on X11 and
  Windows, the portal's own dialog on Wayland, and a volume for each user
  (`ServerUserVoice`, `client/config.odin:211`).

## Decisions

| | Decision | Why, and what else was possible |
| --- | --- | --- |
| S1 | HayChat's own sound is never taken. It is not subtracted, and the speakers' monitor is never recorded. | Subtracting leaves a rest as soon as a clock drifts or a filter sits in between. The monitor contains the voices (measured: full level). |
| S2 **M** | First everything except HayChat; one program is the package after this round. **Recommended.** | One program first needs a list of programs with names and icons, and the portal does not say which program a shared window belongs to, so the user would have to choose twice. It would be about one package more before anybody hears anything. The capture on both systems can do it already (tried). |
| S3 | A stream of a program whose process HayChat cannot tell is left out, and so is the output of an audio filter. | The filter's output contains HayChat's sound (measured). It costs the sound of a line-in that is played through a loopback. |
| S4 **M** | No sound on Windows before 10.0.19041 and on a real PulseAudio server; the button says why. **Recommended.** | Old Windows has only the whole endpoint, with the voices. On PulseAudio each program can be recorded by itself (tried), but HayChat would have to mix them and hold their clocks together: about one package for few computers. |
| S5 | A third kind `ScreenSound` in the video channel. | Compared [below](#why-the-video-channel). |
| S6 | Opus, stereo, 48 kHz, 20 ms, `OPUS_APPLICATION_AUDIO`, 128 kbit/s, constant bitrate, **no** in-band FEC, no voice processing, no gate. | With FEC on, libopus 1.6 leaves its music mode (measured). Constant bitrate: the size of a packet does not tell what is played. |
| S7 | Loss is mended by the repair that exists (NACK) and then concealed by Opus. | A second copy of each frame would double the rate for everybody. |
| S8 | Nothing is sent after 1 s of complete silence; the time stamp carries the gap. | PipeWire delivers nothing at all when nothing plays, so silence has to be told by time anyway. The second keeps short pauses from the server. |
| S9 | Sound belongs to a running screen stream of the same user and ends with it. | Sound alone ("play music to the room") is another feature with its own rules. |
| S10 **M** | Watching a screen includes its sound, and it goes on while the picture is `Paused` (another room, minimised window). **Recommended.** | A film or a talk goes on when one looks up a message. The other choice, silence when looking away, is one line less but surprises. |
| S11 | Deafen, **Stop watching**, leaving voice and the listener's own mute unsubscribe, so nothing is sent. | Playing silence would cost the server's bandwidth. Turning it on again takes one round trip. |
| S12 **M** | The room permission ShareScreen covers the sound. **Recommended.** | A bit of its own costs a migration of every role, a line in the role editor and a question to every admin; who may show a film may let it be heard. |
| S13 | The sound does not count as a stream in the limits for a room and the server. It does count in the bandwidth, and is never scaled down. | It always comes with a screen that was counted. Opus at half the rate saves 64 kbit/s, the picture beside it can give up ten times that. |
| S14 **M** | Admins get a switch (default: allowed) and a bitrate (default 128, 32 to 256 kbit/s). **Recommended.** | Default off: nobody finds the feature. 96 kbit/s saves a fifth of a small number, 160 costs as much for a difference few hear. |
| S15 | The sound never enters the microphone's path, and always enters the listener's echo reference. | |
| S16 **M** | "Share sound" is off the first time; HayChat then remembers the last choice. A button shows the state as long as the screen is shared. **Recommended.** | Always on gives away a notification or another call to somebody who did not think of it. Always off is forgotten each time. |
| S17 | Picture and sound get one clock at the sharer. The listener delays the sound when it is early, never the picture. | Holding back the picture would make every screen share slower for the sake of films. |
| S18 | On Windows HayChat's own slider in the volume mixer is compensated. | The system applies it to what HayChat records (measured). A helper process would avoid it, at the price of a second program to ship, sign and supervise. |

## What was tried

Two small programs did what the capture would have to do. They are kept, because other versions of
the systems still have to be checked: `dev/tools/shared-sound-probe-linux.c` and
`dev/tools/shared-sound-probe-windows.c`. All programs played steady tones at -14 dB; "HayChat" was
a player of 1500 Hz. The probes print nothing below -120 dB.

### PipeWire

In a container of the development image with a PipeWire of its own (1.6.12, WirePlumber 0.5.19,
pipewire-pulse) and two virtual sound cards:

| Case | Others | HayChat's 1500 Hz |
| --- | --- | --- |
| A native program, and a PulseAudio program on the other card that starts and stops | -14 dB while they play | -120 dB, except in the seconds a program starts or stops: -79 to -82 |
| HayChat itself as a PulseAudio program | -14 dB | -120 dB |
| Only one program | -14 dB | -120 dB |
| 30 programs that start and stop in 6 s | all 30 taken | -87 to -98 dB, **and -87 to -95 without HayChat playing** |
| HayChat and a program play into a filter, by process only | -13 dB (taken twice) | **-14 dB: leaked** |
| The same, without the outputs of filters | -14 dB | -120 dB |
| The speakers' monitor | -14 dB | -14 dB |

- The values near -80 and -90 dB are the click of a tone that is cut off, which has every frequency:
  the control run without HayChat has them too.
- The pieces had 512 frames, 93 to 94 a second, with waits of up to 25 ms. The probe used less than
  1 % of a core. The programs' links to their speakers were not touched.
- When nothing plays, the stream is not driven and no piece arrives.
- **The process is not where one looks first.** A PulseAudio program has `application.process.id` on
  its node; a native one only on its *client* object, which comes separately.
- **IDs are given out again within seconds.** A list that is not cleared at `global_remove` takes a
  new program for an old one, in the worst case HayChat for a player.
- A 5.1 stream on a stereo card has two ports only: PipeWire has mixed it down already.
- PulseAudio 17.0 without PipeWire: `parec --monitor-stream` records one program alone (the other
  one at -172 dB or less).

### Windows

Windows 10 Pro 22H2, build 19045.2006, in a virtual machine, as a user without administrator rights:

| Case | Others | HayChat's 1500 Hz |
| --- | --- | --- |
| Process loopback without the own process tree, HayChat playing as it does today (raw) | -14 dB, also from the second sound card | -120 dB |
| One program only | that one -14 dB, the others -115 or less | |
| HayChat's slider in the volume mixer at 0.1 | **-34 dB** | -120 dB |
| The same slider at 0 | **silence** | -120 dB |
| The whole endpoint, as on older Windows | -14 dB | not left out |

- Microsoft gives build 20348 as the minimum for `PROCESS_LOOPBACK_MODE`. OBS Studio offers it from
  19041 (`win-wasapi/plugin-main.cpp`: "process filtering seems to work earlier"). It worked on
  19045. **Not tried: 19041 to 19044, Windows 11, and Windows Server.**
- 480 frames 100 times a second, by event, at most 12 ms old, longest wait 23 ms. Unlike PipeWire it
  delivers zeros when nothing plays.
- `GetMixFormat` is not implemented and `GetBufferSize` returns nonsense: ask for 48 kHz stereo
  float and believe neither.
- After a stall packets are missing and `DATA_DISCONTINUITY` is **not** set. The packets' time
  stamps jump by the gap, so the time stamps decide.
- Including a process that does not exist succeeds and gives silence.
- The slider's effect does not depend on the audio session of the capture, and the capture has no
  volume of its own to set. Another program that left HayChat out got the full level.

### Opus

libopus 1.6, 6 s of changing stereo chords with a beat of noise, 20 ms frames, 10 % expected loss:

| Setting | Mode of every frame | Frame at 128 kbit/s | Time to encode |
| --- | --- | --- | --- |
| AUDIO, no FEC | CELT (music), full band | 320 bytes, always | 0.12 ms |
| AUDIO, FEC on (1) | **hybrid** (speech coder below 8 kHz) | 320 bytes, always | 0.48 ms |
| AUDIO, FEC on (2, keeps music) | CELT; no frame carried FEC | 320 bytes, always | 0.12 ms |
| AUDIO, no FEC, variable bitrate | CELT | 264 to 493 bytes | 0.12 ms |

The encoder's delay is 6.5 ms. Nobody listened: 128 kbit/s rests on what Opus' authors and users
report for stereo music, and S-F listens.

## 1. What is taken

### Linux

A new file in the library that already talks to PipeWire (`client/screencast/native/`), with its own
thread loop and connection.

1. Open a capture stream, stereo float at 48 kHz, `node.autoconnect=false`, asked latency
   `960/48000`.
2. Watch the registry for nodes of the class `Stream/Output/Audio`, their ports, and clients.
3. Link a node's ports to ours with the `link-factory`, passive, once it is known whose it is. FL
   goes to left and FR to right, mono to both. Centre and the rear channels of a surround card go to
   both sides at -3 dB, without the bass channel: links have no volume, so these get ports of their
   own in the capture stream and HayChat mixes them. (Not tried: no surround card was there.)
4. Never take a node when one of these holds:
   - its process, on the node or else on its client, is ours or not known;
   - its client has the same `pipewire.sec.pid` as our capture's client;
   - it says it is HayChat (`application.id` `chat.haychat.client`, or the name; SDL has both
     properties, S-C checks that they arrive): a second profile on the same computer is often in the
     same call;
   - it has `node.link-group`, so it is one half of a filter or a loopback.
5. Forget nodes, ports, clients and links at `global_remove`.

On X11 this is the same: the portal is needed for the picture only. If there is no PipeWire, or a
sandbox does not allow links, `open` fails with a reason that the interface can show.

### Windows

`client/sound_capture_windows.odin`, COM as in `client/video_screen_dxgi.odin`:
`ActivateAudioInterfaceAsync` with the process loopback device, `EXCLUDE_TARGET_PROCESS_TREE` and
our own process ID. Asked for only from build 19041 on, and if it fails there, that is "not
possible", not an error.

- A second HayChat in another process is **not** left out: Windows takes one process tree. If
  another one runs, the interface says so.
- Each packet is placed by its time stamp, and a jump becomes silence.
- HayChat's own slider (`ISimpleAudioVolume` of its session) is read twice a second and divided out.
  Below 0.02, or when HayChat is muted there, nothing useful is left, and the **Sound** button
  warns: "HayChat is muted in Windows' volume mixer, so no sound can be shared." S-D has to check
  which device's slider counts when the voice plays on another device than the default one.

### What a shared window means

The portal's ScreenCast interface gives a stream a type, a position, a size and an ID, but neither
sound nor a program. So with a shared window the sound is still the whole computer's, and the
button's text says so: "Others hear everything this computer plays, except HayChat."

## 2. Wire format

### Why the video channel

| | Second stream in the voice channel (2) | **Third kind in the video channel (3)** | Channel 4, reserved today |
| --- | --- | --- | --- |
| Only watchers get it | Missing: one list for each room | There | To build |
| Loss | FEC only, which music mode has not | Repair is there | To build |
| Keys | The voice nonce has no place for a second stream: a new derivation | There, the kind is part of it | New transport keys (two more) and a new derivation |
| Limits, #230, end of a stream | To build | There | To build |
| Changed | Voice relay, wire format, voice engine | One enum value, exceptions for keyframes and sizes | A relay of its own |
| With the picture | Another session and clock | Same session, same field | Another session and clock |

An older client is no argument for any of them: server and client must speak the same protocol, and
an older one is told to update. The price of the chosen way is that every place that lists the kinds
must decide what sound means there: `.Screen` stands on 39 lines outside the tests, 19 of them a
`case`. Where a `switch` has no default, the compiler finds them; S-A and S-B go through the others.

### Fields

`VideoStreamKind.ScreenSound = 2`, `VideoCodec.Opus = 2`. Only these pairs are valid: a picture with
VP9, sound with Opus. No new message.

| Field | For sound |
| --- | --- |
| `frameNumber` | One more for each frame **sent**. Silence makes no gap, because gaps are counted as loss. |
| `timestamp` | 90 kHz, when the frame's first sample was played at the sharer, from the session's origin ([section 5](#5-sound-and-picture-together)) |
| fragments | Always one: index 0 of 1. Two or more are `MalformedFragment`. |
| layer | 0 |
| flags | `SEALED` and `RESENT` only. `KEYFRAME`, `LAYER_SYNC` and `DISCARDABLE` are refused. |
| payload | One Opus packet of 20 ms, at most 700 bytes, or the same sealed (18 bytes more). In a plain room the client checks the duration, as voice does. |

`ClientVideoStart` for sound has width, height and fps 0 and one layer; `videoStartPayloadIsValid`
(`common/video_protocol.odin:463`) accepts that for this kind only. The stream list shows the same
zeros, and nothing may divide by them. A viewer asks for `Off` or `Full`; `Paused` and `Low` are
refused as invalid for sound.

At 128 kbit/s a frame has 320 bytes, with all headers up to IP about 425, 50 times a second: about
170 kbit/s for each listener, 1.7 Mbit/s for ten.

## 3. Server

**Router** (`server/video.odin`). A start of `ScreenSound` passes the checks of a screen start, and:

- the user's screen stream must run in this room ("Share your screen first");
- sound must be allowed ("Sharing sound is turned off on this server");
- it is left out of `maxStreamsPerRoom` and `maxStreamsPerServer`, and the other way round;
- its floor in `videoKindMinKbps` is its cap, so the allocator takes it off the budget before it
  divides the rest, and never scales it.

It ends in `videoEndStreamAt` whenever a screen ends, with the same reason, also when a new screen
start replaces the old one: the client then starts the sound again. Loss of the permission, #230 and
leaving the room work through the same path. If an admin turns the sound off, only the sound ends.
Everybody starts at `Off`.

**Relay** (`server/video_relay.odin`). For this kind a viewer is never gated and no keyframe is
asked for; layers do not apply; the caches are not emptied. Sequence, buckets, sealing and repair
stay as they are. A sound stream takes one of the 128 repair caches although it needs 1 % of it;
when that becomes short, give sound a small one.

**Settings** (migration 39). `server_settings` gets `video_screen_sound_enabled BOOLEAN NOT NULL
DEFAULT true` and `video_screen_sound_max_kbps INTEGER NOT NULL DEFAULT 128 CHECK (… BETWEEN 32 AND
256)`. The list of setting names in the admin log's check (`server/database_migrations.odin:1365`)
is extended in the same migration. `VideoSettings` gets the two fields.

## 4. Client engine

**Sharer.** The capture writes into a ring; its callback does nothing else. A thread of its own
(`client/sound_send.odin`) takes 960 frames, compares them with silence, encodes, seals and hands
them to the sender. Encoding takes 0.12 ms of 20, but the voice thread must not wait for the sound
of a film, nor the picture's encoder for either. In `client/video_send.odin` sound does not queue
behind fragments of the picture, and is taken off the session's budget first. While nobody listens
the server says so (`paused` in `ServerVideoBitrate`, as for the picture): the capture stays open,
and what it delivers is thrown away.

**Listener.** The video receive thread opens the fragment (it has the keys), and passes the Opus
packet with its number and time stamp to a new buffer, `client/sound_playout.odin`. It does not go
through the picture's reassembler.

- **Repair.** A gap is asked for after 10 ms (`VIDEO_REPAIR_REORDER_MS`), if the measured round trip
  still fits into what is buffered. Otherwise Opus conceals it. Requests count in the session's
  existing rate.
- **Depth.** It starts at 60 ms and follows the jitter and the round trip, 40 to 120 ms. Above that
  a repair comes too late to be worth the delay.
- **Clock.** Music has no pause in which the buffer could be corrected, as the voice's jitter buffer
  does. Two sound cards that differ by 100 ppm drift 360 ms in an hour. So the decoded sound passes
  a convert-only SDL audio stream with a frequency ratio of at most ±0.5 %, steered by the buffer's
  mean. What comes out goes to the device **and** to the echo reference.
- **Playing.** A table of its own in `client/voice_engine.odin` (4 at once; more are refused with a
  sentence on the tile), each with a stereo SDL stream on the same device. The output volume and
  deafen apply, as for voices. The echo reference gets (L+R)/2 with the same gain and position.
- **File and null output.** The mono file stays as it is and gets the sound mixed in; the harness
  gets a stereo file for it ([section 8](#8-harness-and-proofs)).

**Echo at the sharer.** With speakers, the sharer's microphone hears the film too, and the listeners
get it a second time with the voice. HayChat's echo canceller knows only what HayChat plays. The
captured sound is exactly the missing reference, but it would have to be aligned with each program's
way to the speakers, so that is a later package. Until then the user guide recommends headphones.

## 5. Sound and picture together

ITU-R BT.1359-1 gives the offsets that viewers notice: sound more than 45 ms **before** the picture
or 125 ms **after** it. It calls 90 and 185 ms acceptable.

**One origin.** The client's video session gets a start on the monotonic clock. Screen and sound
both write `timestamp` as the time since then. Three traps:

- Odin's `time.tick_now` on Linux reads `CLOCK_MONOTONIC_RAW`, PipeWire stamps with
  `CLOCK_MONOTONIC`. They drift apart while the system corrects its clock: read both at each piece
  and convert. On Windows both are the performance counter.
- The stamp is when the sound was captured, not when the thread got it. For the picture it stays
  when the source handed it out.
- At 90 kHz 32 bits are full after 13 hours, and no longer start at 0: only differences count.

**What to expect.** The picture needs 39 to 48 ms from capture to decoding for 1080p15 on a local
network ([measured](../video-manual-test.md)). The sound needs, by calculation: 11 to 21 ms to
capture, 20 ms for a frame, 6.5 ms in the encoder, 60 ms of buffer, and 20 to 40 ms in SDL and the
device, so 120 to 150 ms. It is then 70 to 110 ms late: inside 125, without doing anything.

**What is done.** The listener compares, twice a second, the age of the picture on show with the age
of the sound in the speaker, both by the sharer's stamps. If the sound is more than 40 ms early (the
picture was repaired after loss), its buffer grows, to 300 ms at most, and shrinks again later. If
it is late, its depth goes down to what the jitter needs. The picture is never held back. When no
picture comes (`Paused`), nothing is compared.

S-F measures the offset; the aim is 45 early to 125 ms late for 95 % of the time on a local network,
and 90 to 185 at a round trip of 100 ms with 2 % loss.

## 6. Encryption

As in V16: `deriveVideoKey` with the kind 2, a frame sealed by `sealVideoFrame`, the nonce from the
frame number. The session ID is new at each start, so numbers never repeat under one key. A change
of the voice key changes this one, as for the picture. A frame without the seal is dropped by the
relay (`NotSealed`) and by the client.

**What the server sees:** who shares sound, since when, who listens, and pauses longer than a
second. Not the loudness or the kind of sound, because every frame has the same size.

## 7. Interface

**Sharer.**

- While the own screen is shared, the voice bar shows **Sound** beside **Screen**
  (`viewVoiceBarVideoButtons`, ID `voice-screen-sound`): lit when sound goes out. It works during
  the share. Its hint is "Others hear everything this computer plays, except HayChat."
- The monitor picker (X11, Windows) gets the box **Share sound**. On Wayland the portal's dialog
  comes first and cannot carry it, so the remembered choice applies, and the button is there as soon
  as the picture is. The context menu of **Screen** has the same box for before. A dialog of ours
  before the portal's would cost every user a click for each share.
- When it is not possible, the button is grey and its hint says why: "Sharing sound needs
  PipeWire.", "Sharing sound needs Windows 10 version 2004 or newer.", "The server does not allow
  sharing sound."
- The own tile shows a speaker sign next to the sharing sign, so the state is visible in
  picture-in-picture too.

**Listener.**

- A tile with sound has a speaker sign. A click mutes it, and it says so.
- The context menu of the tile and of the user has **Screen volume** (0 to 200 %) below the voice's.
  Muting a user's voice does not mute their screen.
- Who shares sound has the sign in the user list, also for those who do not watch.

**Kept:** `share_sound` (client), and `screen_volume` and `screen_muted` in
`servers[].user_voice[]`. An older client forgets the last two, which is no reason to raise
`config_version`; [client-configuration.md](../client-configuration.md) says when it is.

**Server settings**, Video: **Allow sharing sound** and **Sound bitrate**.

## 8. Harness and proofs

| Command | Meaning |
| --- | --- |
| `sound-source tone:HZ[:HZ][:AMP]\|file:PATH\|system\|none` | What the next start sends: two tones are left and right; `system` is the real capture: never in a script that runs on a host, as with `camera` |
| `sound-start`, `sound-stop` | Beside `video-start screen` |
| `sound-sink file:PATH\|null` | Raw stereo float of each shared sound, with silence between |
| `sound-volume USER PERCENT`, `sound-mute USER on\|off` | The listener's own |
| `video-stats` | The kind in the existing lists, and depth, concealed, repaired, frequency ratio and offset to the picture |

**`dev/sound-proof.sh`**, a part of `dev/live-proof.sh --all`, on tones, without any device. Each
row in a plain and an encrypted room:

1. A watcher hears 440 Hz left and 660 Hz right, each 40 dB above the other side, for 10 s, with no
   gap.
2. Somebody in the room who does not watch gets no fragment (the server's counters, not the ear).
3. Deafen, mute, **Stop watching** and leaving stop the forwarding within a second; looking away
   does not.
4. The end of the screen, #230, a lost permission and the admin's switch end the sound.
5. 5 % loss at a round trip of 40 ms: at least 80 % of the lost frames repaired, the rest concealed.
6. 3 s of silence: no fragments after the first second, and the sound afterwards at the right time.
7. `dev/tools/udp-tap` finds no Opus packet in the encrypted room.
8. The listener's echo canceller removes the tone (`dev/voice-proof.sh` has this for voices).

**`dev/sound-pipewire-check.sh`**, after the pattern of `dev/screencast-pipewire-check.sh`: a
private PipeWire in a container, a real client that plays a voice of 1500 Hz on it and shares
`system`, and players at 440 and 880 Hz. The listener's file has both players and no 1500 Hz (60 dB
below). Then the same with a filter sink, with 30 short programs, with HayChat as a PulseAudio
client, and with PipeWire stopped in between. **This is the test that the others' voices never come
back.**

**Windows:** the same in the virtual machines ([windows-vm.md](../windows-vm.md)), by hand: 10 and
11, the volume mixer's slider, and two sound cards. The probe answers the system's part without
HayChat.

**Unit tests:** the pairs of kind and codec, sizes and flags; the router's rules above, one each;
the relay without a gate; buffer, drift and offset on a clock of the test's own; the choice of nodes
from a list of properties, with IDs given out again.

## 9. Packages

| | Contents | Files | Needs |
| --- | --- | --- | --- |
| S-A | Wire format, router, relay, settings and their admin page | `common/video_wire.odin`, `common/video_protocol.odin`, `server/video.odin`, `server/video_relay.odin`, `server/database_video.odin`, `server/database_migrations.odin`, the client's admin page, `dev/shapes.lock`, `docs/protocol.md` | **protocol 61, migration 39** |
| S-B | Sending and playing on tones, echo reference, drift, origin of time and offset, harness, `dev/sound-proof.sh` | new `client/sound_send.odin`, `client/sound_playout.odin`; `client/opus/`, `client/voice_engine.odin`, `client/video_send.odin`, `client/video_receive.odin`, `client/video_state.odin`, the screen sources' time stamps, `client/headless_video.odin` | S-A |
| S-C | Capture on PipeWire, `dev/sound-pipewire-check.sh` | new `client/screencast/native/haychat_sound.c`, `client/sound_capture_linux.odin`; `deploy/build-linux-screencast.sh` | S-B |
| S-D | Capture on Windows, the slider, Windows 10 and 11 | new `client/sound_capture_windows.odin` | S-B |
| S-E | Interface, kept settings, user guide | `client/view_video.odin`, `client/video_ui.odin`, `client/context_menu.odin`, `client/config.odin`, `docs/user-guide.md`, `docs/client-configuration.md` | S-B |
| S-F | Offset measured, music listened to at 96 and 128 kbit/s, texts, limits | `docs/video-manual-test.md`, `docs/user-guide.md` | S-C, S-D, S-E |

S-C, S-D and S-E do not touch each other's files and can be built at the same time. S-A can be
released alone: nothing offers sound until S-E.

## 10. Risks

- **A voice leaks back.** The worst that can happen, and it would be noticed in a call, not in a
  test. Against it: unknown means left out, the check in a container, and filters left out. What
  remains is a program that plays HayChat's sound again under its own name without marking itself as
  a filter, such as a recorder that plays along. HayChat cannot know that one.
- **More is shared than meant:** notifications, or another call, whose people did not agree. Against
  it: off at first, the hint, and the button's state. One program only (S2) is the real answer.
- **Windows versions.** Microsoft's 20348 against what we and OBS see. S-D tries 11, and the code
  treats a refusal as "not possible".
- **A desktop may show its "recording" sign** while sound is shared. Not tried; it would be right.
- **Repair caches and packets:** 50 more packets a second for each listener. 30 listeners add 1500
  a second to a server that sends each of them hundreds for the picture.
- **Protected films** may play silence or refuse: theirs to decide, and the guide says so.

## 11. Later

- One program, chosen from a list (S2), and "everything except" a second one.
- The captured sound as a reference for the sharer's own echo canceller (section 4).
- PulseAudio without PipeWire, program by program (S4).
- Holding back the picture for films, as a choice of the listener (S17).
- Sound without a screen (S9).

## Sources

- PipeWire: `pipewire/keys.h`, the registry and `link-factory` of 1.6;
  [obs-pipewire-audio-capture](https://github.com/dimtpap/obs-pipewire-audio-capture), which links
  programs in the same way.
- Windows:
  [PROCESS_LOOPBACK_MODE](https://learn.microsoft.com/en-us/windows/win32/api/audioclientactivationparams/ne-audioclientactivationparams-process_loopback_mode),
  and OBS Studio's `plugins/win-wasapi`.
- Portal:
  [ScreenCast](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html).
- Opus: RFC 6716 and `opus_defines.h` of 1.6 (`OPUS_SET_INBAND_FEC`);
  [recommended settings](https://wiki.xiph.org/Opus_Recommended_Settings).
- ITU-R BT.1359-1, relative timing of sound and vision.
