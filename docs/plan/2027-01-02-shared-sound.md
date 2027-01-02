# HayChat: the sound of a shared screen (#226) (2027-01-02)

`main` is at protocol 60 and migration 38. Nothing here is built. This document is what the building
packages get. The maintainer took the decisions marked **M** on 2027-01-02, all as recommended here.
Numbers of the protocol and of migrations are the next free ones today: a package takes the next
free one when it merges. "V5", "V11" and "V16" are decisions of [the video
design](2026-11-29-video-and-screen-sharing.md).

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
- **Where it works:** Linux with PipeWire (Wayland and X11), Windows 11, and Windows 10 22H2. On
  older Windows, on Linux with the old PulseAudio server, and while a second HayChat runs on the
  same Windows computer, the screen is shared without sound and HayChat says why.
- **On the wire** it is a third kind of video stream beside camera and screen. Watching, stopping,
  encryption, repair after loss and the server's limits exist for those and are used as they are.
  It takes about 170 kbit/s for each listener and twice that at the sharer, next to up to 3000 for
  the picture.
- **In encrypted rooms** the sound is sealed like the picture. The server sees that sound is shared
  and when the computer is silent for longer than a second, not what is played.
- **For the listener** it has its own volume and mute, apart from the sharer's voice. Deafen
  silences it. It goes into the echo canceller's reference, so a listener with speakers does not
  send it back.
- **With speakers** the sharer's microphone hears the film too. HayChat's echo canceller gets the
  captured sound as a second reference and then removes it: in a simulated room the film came out 45
  dB quieter than the microphone heard it, and 7 dB today. Only a film louder than the person still
  costs them their voice.
- **For the sharer** there is a **Sound** button while a screen is shared. It is off the first time,
  and it shows at any moment whether sound is going out.

It needs protocol 61 and migration 39, and is built in seven packages (S-A to S-G). Clients and
servers must be updated together, as with every protocol.

**Decided by the maintainer** (2027-01-02): S2, S4, S10, S12, S14 and S16 below. The others are the
design's.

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
| S1 | HayChat's own sound is never taken. Where that cannot be had, there is no sound. One gap is left: on Windows an *older* HayChat that starts during a share is heard for a moment, and so is a new one while the sharing one hangs ([below](#windows-1)). It is not subtracted, and the speakers' monitor is never recorded. | Subtracting leaves a rest as soon as a clock drifts or a filter sits in between. The monitor contains the voices (measured: full level). |
| S2 **M** | First everything except HayChat; one program is the package after this round. | One program first needs a list of programs with names and icons, and the portal does not say which program a shared window belongs to, so the user would have to choose twice. It would be about one package more before anybody hears anything. The capture on both systems can do it already (tried). |
| S3 | A stream of a program whose process HayChat cannot tell is left out, and so is the output of an audio filter. | The filter's output contains HayChat's sound (measured). It costs the sound of a line-in that is played through a loopback. |
| S4 **M** | No sound on Windows before build 19045 (10 22H2), on a real PulseAudio server, and on Windows while another HayChat runs; the button says why. | 19045 and 26100 were tried. 19041 to 19044 may work, but a build that ignored "exclude" would leak without a sign. Windows leaves out one process tree only, so a second HayChat would be heard. On PulseAudio each program can be recorded by itself (tried), but HayChat would have to mix them: about one package for few computers. |
| S5 | A third kind `ScreenSound` in the video channel. | Compared [below](#why-the-video-channel). |
| S6 | Opus, stereo, 48 kHz, 20 ms, `OPUS_APPLICATION_AUDIO`, 128 kbit/s, constant bitrate, **no** in-band FEC, no voice processing, no gate. | With FEC on, libopus 1.6 leaves its music mode (measured). Constant bitrate: the size of a packet does not tell what is played. |
| S7 | Loss on the way to a listener is mended by the repair that exists (NACK), as far as the round trip allows, and then concealed by Opus. | A second copy for every listener would double the server's share. |
| S8 | Nothing is sent after 1 s of complete silence; the time stamp carries the gap. | PipeWire delivers nothing at all when nothing plays, so silence has to be told by time anyway. The second keeps short pauses from the server. |
| S9 | Sound belongs to a running screen stream of the same user and ends with it. | Sound alone ("play music to the room") is another feature with its own rules. |
| S10 **M** | Watching a screen includes its sound, and it goes on while the picture is `Paused` (another room, minimised window). | A film or a talk goes on when one looks up a message. The other choice, silence when looking away, is one line less but surprises. |
| S11 | Deafen, **Stop watching**, leaving voice and the listener's own mute unsubscribe, so nothing is sent. | Playing silence would cost the server's bandwidth. Turning it on again takes one round trip. |
| S12 **M** | The room permission ShareScreen covers the sound. | A bit of its own costs a migration of every role, a line in the role editor and a question to every admin; who may show a film may let it be heard. |
| S13 | The sound does not count as a stream in the limits for a room and the server. It does count in the bandwidth, and is never scaled down. | It always comes with a screen that was counted. Opus at half the rate saves 64 kbit/s, the picture beside it can give up ten times that. |
| S14 **M** | Admins get a switch (default: allowed) and a bitrate (default 128, 64 to 256 kbit/s). | Default off: nobody finds the feature. 96 kbit/s saves a fifth of a small number, 160 costs as much for a difference few hear. Below 64 the relay's byte bucket leaves no room for repairs ([server](#3-server)). |
| S15 | The sound is never sent with the voice, and always enters the listener's echo reference. At the sharer the captured sound enters the reference of their own echo canceller, held back 30 ms. | Tried: [echo at the sharer](#echo-at-the-sharer). A second canceller for the film alone was no better and costs twice the time. |
| S16 **M** | "Share sound" is off the first time; HayChat then remembers the last choice. A button shows the state as long as the screen is shared, and a notice appears when remembered sound starts without a dialog of ours. | Always on gives away a notification or another call to somebody who did not think of it. Always off is forgotten each time. |
| S17 | Picture and sound get one clock at the sharer. The listener delays the sound when it is early, never the picture. | Holding back the picture would make every screen share slower for the sake of films. |
| S18 | On Windows the capture stays in HayChat's ordinary audio session, and HayChat's own slider in the volume mixer is divided out. | The system applies the slider to what HayChat records (measured on 10 and 11). An audio session of its own does not help: on 10 the slider still counts, on 11 the capture gets a volume of its own, which a mixer changes too. A helper process would avoid it, at the price of a second program to ship, sign and supervise. |
| S19 | The sharer sends every sound frame twice: again 20 ms later, just before the next one. The relay forwards the first that arrives. | A frame lost on the sharer's uplink is lost for everybody, and NACK does not cover that way. The copy costs the sharer 170 kbit/s and nobody else anything, and it is left out when the server's limits for the session are small ([client engine](#4-client-engine)). Sent before the next frame, it fills the hole before a listener sees one. With 2 % random loss 0.04 % is left. 40 ms later would cover longer bursts, but each loss would then look like a gap and be asked for in vain. |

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

Windows 10 Pro 22H2 (build 19045.2006) and Windows 11 Pro 24H2 (build 26100.9711), each in a virtual
machine with two sound cards, as a user without administrator rights:

| Case | | Windows 10 | Windows 11 |
| --- | --- | --- | --- |
| Process loopback without the own process tree, HayChat playing as it does today (raw) | others, on either sound card | -14 dB | -14 dB |
| | HayChat's 1500 Hz | -120 dB | -120 dB |
| One program only | that one | -14 dB | -14 dB |
| | the others | -115 or less | -120 dB |
| HayChat's slider in the volume mixer at 0.1 | others | **-34 dB** | **-34 dB** |
| The same slider at 0 | others | **silence** | **silence** |
| Slider at 0.1, the capture in an audio session of its own | others | **-34 dB** | -14 dB, but -34 when a mixer lowers both sessions |
| The whole endpoint, as on older Windows | HayChat's 1500 Hz | not left out | not left out |

- On 11, in the second in which another program starts or stops, 1500 Hz shows -83 to -90 dB: the
  click of the other tone again. 8 to 21 ms were missing in such seconds.
- Microsoft gives build 20348 as the minimum for `PROCESS_LOOPBACK_MODE`. OBS Studio offers it from
  19041 (`win-wasapi/plugin-main.cpp`: "process filtering seems to work earlier"). It worked on
  19045 and 26100. **Not tried: 19041 to 19044, the builds between the two, and Windows Server.**
- 480 frames 100 times a second, by event, at most 12 ms old on 10 and 31 ms on 11. Unlike PipeWire
  it delivers zeros when nothing plays. A hidden or minimised program gets everything too.
- `GetMixFormat` is not implemented, and `GetBufferSize` returns nonsense on 10: ask for 48 kHz
  stereo float and believe neither.
- **Whoever reads too late loses packets without being told.** `DATA_DISCONTINUITY` is **not** set,
  but the packets' time stamps jump by the gap, so the time stamps decide.
- Including a process that does not exist succeeds and gives silence.
- The capture has no volume that it could ask for or set itself (`ISimpleAudioVolume` is refused).
  In a session of its own on 11 it is listed beside HayChat's voices, for any mixer. Another program
  that left HayChat out got the full level on both.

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

### Echo at the sharer

The canceller HayChat ships (AEC3 of webrtc-audio-processing 2.1, with its noise suppression at the
client's level) in the development container, through the client's wrapper and without any device. A
made-up room of 0.3 s, a synthetic voice at the microphone (-26 dBFS), another one played by
HayChat, and a film of chords, drums and a third voice, whose echo reaches the microphone at -27
dBFS. Two films, 40 s each; the numbers are means. "Left" is what remains of the film after 10 s
while nobody speaks. "Voice" is what the person's voice loses while the film plays, only where it is
at least 10 dB above the film, so what is lost without need.

| Case | Film left | Voice |
| --- | --- | --- |
| Today: the reference has only HayChat's voices | **-34 dBFS** | -0.7 dB, under the film |
| The captured film added to the reference | **-72** | -3.5 dB |
| The film in stereo from two speakers, the reference mono | -72 | -2.5 dB |
| *For comparison, today: another person talks instead of the film* | *-86* | *-2.6 dB* |
| Film's echo 10 dB quieter | -75 | -1.0 dB |
| Film's echo 10 dB louder, so 9 dB above the voice | -69 | **-18 dB** |
| Two different sounds, one hard left and one hard right | -71 | -3.3 dB |
| One sound that changes sides every 2 s | -65, after a change up to -52 | -2.6 dB |
| The same sound in opposite phase on both sides: nothing of it is in (L+R)/2 | **-30** | -1.1 dB |
| The two references offset by 10, 20, 50 and 100 ms, either way to 50 | -67 to -72 | -2.5 to -4.1 dB |
| Clock of the reference 100 ppm off | -60 to -70 | -2.8 dB |
| The reference jumps by 5 or 10 ms; by 20 or 50 ms | -48; -40 in the first second, then -65 | -3.2 to -4.2 dB |
| The speakers' volume goes from 0.1 to 2 at once | -36 in the first second, then -67 | -1.8 dB |
| A second canceller for the film alone, before today's | -62 to -71 | -2.8 to -3.5 dB |
| Headphones: film in the reference, none in the microphone | nothing to remove | -0.3 dB; -1.1 with a film 12 dB louder |
| *For comparison, today: headphones, another person talks* | | *-1.2 dB* |

The captured pieces come 5 to 21 ms late, one in a hundred up to 31, so the canceller has to get its
reference later than today. For an echo that comes 60 ms after it was due: 10 ms later 69 % of the
pieces were still missing and -51 dBFS was left, later -36. With 20 ms 7 % were missing and -72 was
left, with 30 to 60 ms none and -72. With 80 ms the reference came after the echo: -49, later -42.

- Holding back costs the voice no delay. It uses up the time between playing and hearing the echo.
  That works down to a reference that comes at the same moment as the echo, and not 20 ms after it.
- AEC3 finds this distance itself and reports it to within 4 ms.
- **Not measured:** the real distance on real speakers and microphones, real rooms, speakers that
  distort, and how the voice sounds to an ear.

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
   - its client has the same `pipewire.sec.pid` as our capture's client (read in the trial, but not
     tried as a rule);
   - it says it is HayChat (`application.id` `chat.haychat.client`, or the name; SDL has both
     properties, S-C checks that they arrive): a second profile on the same computer is often in the
     same call;
   - it has `node.link-group`, so it is one half of a filter or a loopback.
5. Forget nodes, ports, clients and links at `global_remove`.
6. On an error of the core connection forget **everything** at once, and connect anew. A daemon that
   starts again sends no `global_remove` and counts IDs from the start, so an old list would take
   HayChat's new node for a player.
7. Link nothing until the registry is complete (the answer to `pw_core_sync` after the listing).

On X11 this is the same: the portal is needed for the picture only. If there is no PipeWire, or a
sandbox does not allow links, `open` fails with a reason that the interface can show.

### Windows

`client/sound_capture_windows.odin`, COM as in `client/video_screen_dxgi.odin`:
`ActivateAudioInterfaceAsync` with the process loopback device, `EXCLUDE_TARGET_PROCESS_TREE` and
our own process ID. Asked for only from build 19045 on, and if it fails there, that is "not
possible", not an error.

- **A second HayChat** is not in our tree and would be heard, so there is no sound beside one. Each
  HayChat makes a named object at its start; an older one, which has none, is known by a process or
  an audio session of the same program outside our tree. Both are looked for before a share's sound
  starts.
- **When one starts during a share**, it asks first. While it captures, the sharing HayChat holds
  two named events, "stop" and "stopped"; where they are not there, nobody waits. The new one sets
  "stop" before it opens its speakers and waits for "stopped", for 2 s at most; then it opens them
  anyway, because the other one hangs. The sharing one waits for "stop" in the thread that reads the
  capture, together with the audio event, not in the window's loop, which a dialog can block. It
  closes the capture, sets "stopped", and the button says why.
- **An older HayChat** does not ask. It is noticed when its audio session appears
  (`IAudioSessionNotification`), and until then a moment of it gets out; S-D measures how long.
  Leaving out both would need one capture for each other program, mixed by HayChat: that comes with
  S2's next step.
- Each packet is placed by its time stamp, and a jump becomes silence.
- The capture is opened in HayChat's ordinary audio session (no session ID of its own), the one case
  that behaved the same on 10 and 11.
- HayChat's own slider (`ISimpleAudioVolume` of its session) is divided out, by ten at most. Below
  0.1, or when HayChat is muted there, the **Sound** button warns: "HayChat is turned down in
  Windows' volume mixer, so others hear little or nothing of the sound." Changes come as events
  (`IAudioSessionEvents`), not by asking now and then. The gain falls at once and rises over 200 ms,
  and a limiter at -1 dBFS follows: until the event is there, a slider that is pushed up is up to 20
  dB too loud. S-D measures how long that is, and which device's slider counts when the voice plays
  on another device than the default one.
- The thread that reads does nothing else than to fill the ring: what it misses is lost.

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
an older one is told to update.

**The price** is that the code knows two kinds. `.Screen` stands on 39 lines outside the tests, and
only two of them are a `case` that the compiler would check (`client/video_layout.odin:181`,
`server/video.odin:338`). The others say "screen, or else camera", and would take sound for a
camera. So S-A goes in this order:

1. Turn the five helpers into full `switch`es without a default: `videoDefaultQuality`
   (`server/video.odin:423`; sound would go to everybody in the room at `Low`), and in
   `common/video_protocol.odin` `videoStreamKindPermission` (:117, it would ask for ShareCamera),
   `videoSettingsLimitsFor` (:107), `videoSettingsKindEnabled` (:112) and `videoKindMinKbps` (:446).
2. Then add the value, and decide at each of the other lines, above all
   `client/video_layout.odin:447` and `client/context_menu.odin:1428`, which subscribe.
3. Go through the nine loops over `common.VideoStreamKind`: `client/video_state.odin` (:1141, :1152,
   :1165, :1184, :1215, :1270), `client/video_layout.odin:513` and `client/view_video.odin:727` (a
   third button in the voice bar), `client/headless_video.odin:878`.
4. `VIDEO_RECEIVE_STREAMS_MAX` is `2 * VOICE_MAX_SPEAKERS` (`client/video_receive.odin:76`). It
   stays, because sound does not go through that receiver.

### Fields

`VideoStreamKind.ScreenSound = 2`, `VideoCodec.Opus = 2`. Only these pairs are valid: a picture with
VP9, sound with Opus. No new message.

| Field | For sound |
| --- | --- |
| `frameNumber` | One more for each frame **sent**. Silence makes no gap, because gaps are counted as loss. |
| `timestamp` | 90 kHz, when the frame's first sample was played at the sharer, from the session's origin ([section 5](#5-sound-and-picture-together)). The sender counts samples, so it is 1800 more with each frame, and it sets the count anew only when the capture's clock is more than 10 ms away. A step of 3600 or more is silence, a smaller one a correction that the listener takes without a pause. |
| fragments | Always one: index 0 of 1. Two or more are `MalformedFragment`. |
| layer | 0 |
| flags | `SEALED` and `RESENT` only. Every other bit is refused, those without a name too. |
| copy (S19) | The same bytes again, without a mark. Under the seal the nonce is the frame's, so nothing is sealed twice. |
| payload | One Opus packet of 20 ms, at most 700 bytes, or the same sealed (18 bytes more). In a plain room the client checks the duration, as voice does. |

`ClientVideoStart` for sound has width, height and fps 0 and one layer; `videoStartPayloadIsValid`
(`common/video_protocol.odin:463`) accepts that for this kind only. The stream list shows the same
zeros, and nothing may divide by them. A viewer asks for `Off` or `Full`; `Paused` and `Low` are
refused as invalid for sound.

At 128 kbit/s a frame has 320 bytes, with all headers up to IP about 425, 50 times a second: about
170 kbit/s for each listener, 1.7 Mbit/s for ten, and 340 kbit/s on the sharer's uplink.

## 3. Server

**Router** (`server/video.odin`). A start of `ScreenSound` passes the checks of a screen start, and:

- the user's screen stream must run in this room ("Share your screen first");
- sound must be allowed ("Sharing sound is turned off on this server");
- it is left out of `maxStreamsPerRoom` and `maxStreamsPerServer`, and the other way round;
- its floor in `videoKindMinKbps` is its cap, so the allocator takes it off the budget before it
  divides the rest, and never scales it. For sound the allocator adds the headers, 27 kbit/s for
  each listener, which are a fifth of it and not a hundredth as for a picture.

It ends in `videoEndStreamAt` whenever a screen ends, with the same reason, also when a new screen
start replaces the old one: the client then starts the sound again. Loss of the permission, #230 and
leaving the room work through the same path. If an admin turns the sound off, only the sound ends.
Everybody starts at `Off`.

**Relay** (`server/video_relay.odin`). For this kind a viewer is never gated and no keyframe is
asked for; layers do not apply; the caches are not emptied. Five things differ from a picture:

- **Copies.** The relay remembers which of the last 64 frame numbers of a sound stream it has seen.
  A frame it has seen ends there: before the stream's byte bucket, which the copies would overdraw,
  and under no drop reason, or the sharer would get a `ServerVideoDrops` each second (#232). The
  peer's packet and byte buckets have charged both copies by then, before decryption
  (`:802`-`:819`).
- **Price of a frame.** The stream's byte bucket, 1.5 times the payload's rate, pays for the whole
  datagram that a listener gets: the payload and 49 bytes. If it paid for the payload alone, as for a
  picture, a flood of tiny frames would cost each listener many times what the budget planned. 50
  frames a second take 72 to 95 % of it, the most at 64 kbit/s in an encrypted room, and one second's
  worth may come at once.
- **Late frames.** What is late but new is forwarded to every viewer at `Full`, and cached. For
  pictures it is dropped for everybody (`:697`-`:705`, `:759`), which is right there and wrong here.
  So sound does not use the viewer's decision bits at all, neither here nor for a repair
  (`VideoRelay__repair`, `:1087`-`:1095`), which would refuse a late frame as `NotForwarded`: a
  sound repair needs a viewer at `Full` and a cached frame, nothing else.
- **Loss.** `VideoRelayStream__account` counts a frame as lost as soon as a newer one comes
  (`:689`-`:695`) and never takes it back. For sound a frame is lost when its number leaves the
  window of 64 unseen.
- **Room for repairs.** A viewer's bucket fills at 1.5 times the payload's rate
  (`server/video.odin:469`) and pays for whole datagrams, 49 bytes more each, 67 when sealed. At 128
  kbit/s that leaves 12 repairs a second, at 64 three, and below 54 in an encrypted room none. That
  is why 64 is the least.

Each stream has a slot, and there are 1024 (`:132`) for the 1000 streams an admin may allow. Sound
comes on top, so it becomes 2048, and the assertion below it counts both. A sound stream takes one
of the 128 repair caches although it needs 1 % of it; when that becomes short, give sound a small
one.

**Settings** (migration 39). `server_settings` gets `video_screen_sound_enabled BOOLEAN NOT NULL
DEFAULT true` and `video_screen_sound_max_kbps INTEGER NOT NULL DEFAULT 128 CHECK (… BETWEEN 64 AND
256)`, and the schema validation a row of its own for them, as `DATABASE_VIDEO_SETTINGS_CHECKS`
(`server/database_migrations.odin:1361`) is for migration 20. `VideoSettings` gets the two fields.

## 4. Client engine

**Sharer.** Every capture, and every test source, hands its pieces with their time stamps to one
procedure, `SoundCapture_push` in `client/sound_capture.odin`. It may run on PipeWire's realtime
thread, so it only copies: no lock, no allocation, no log. It fills two rings, each with this one
writer and one reader: one for the send thread, and one for the voice thread's echo reference (see
below).

The send thread (`client/sound_send.odin`) takes 960 frames, compares them with silence, encodes,
seals and hands them to the sender, each frame twice (S19). Encoding takes 0.12 ms of 20, but the
voice thread must not wait for the sound of a film, nor the picture's encoder for either. While
nobody listens the server says so (`paused` in `ServerVideoBitrate`, as for the picture): the
capture stays open, and the send thread throws away what it delivers.

PipeWire delivers nothing while nothing plays. So when the next piece is 40 ms overdue, the send
thread ends the sound by itself: what is left of the last frame goes out, filled up with silence, and
one frame of silence after it. Otherwise that rest would wait for the next sound and be heard right
before it, and the listener's Opus would go on with the last tone for 100 ms.

**The session's limits.** The server tells the client its caps for packets and bytes of a session
(3000 a second and 20 Mbit/s, which an operator may lower to 100 and 500 kbit/s). Sound comes first:

- It does not queue behind fragments of the picture in `client/video_send.odin`, but both session
  pacers count it, the copy too.
- `videoSessionFitTargets` (`client/video_send.odin:128`) scales all kinds by one factor. Take the
  sound out before, with headers and copy, and fit the pictures into the rest. The arrays by kind at
  `client/video_state.odin:146` and `:670` get a third place that stays out of this.
- The copy is sent only if the sound with its copy is at most a quarter of each cap: 100 packets a
  second, and at 128 kbit/s 306 kbit/s in an encrypted room and 292 in a plain one. So it needs caps
  of 400 packets and of 1226 or 1168 kbit/s. The caps count datagrams, without IP and UDP headers;
  with those it is the 340 of section 2. Below that each frame goes once, and loss on the uplink is
  concealed.

**Listener.** The thread that receives pictures also decodes them
(`client/video_receive.odin:1233`), so sound must not wait there. The network worker puts a sound
fragment straight into a ring of its own, `client/sound_playout.odin`. The **voice thread** takes it
from there, opens the seal, decodes and plays. So it alone writes the echo reference, which has no
lock, as today.

- **Repair.** A lost frame shows when the next one arrives, 20 ms later. It is asked for after
  another 10 ms (`VIDEO_REPAIR_REORDER_MS`) and up to 5 of waiting, so it is there 35 ms and a round
  trip after it was due.
- **The rate of requests.** The voice thread sends them, and `receiver.nackPacer` belongs to the
  receive thread (`client/video_receive.odin:1306`). So the rate is divided instead of shared, but
  only while this client listens to a sound: of the 300 a second that the server takes
  (`VIDEO_NACKS_PER_SECOND`) pictures then get 70 % instead of 90, and all sounds together 20 % with
  a pacer of the voice thread's own. Without one the pictures keep their 90 %, with which the loss
  rows of [video-manual-test.md](../video-manual-test.md) were measured. Both bursts together stay
  below what the server takes at once, also in the second in which the division changes, in either
  direction. One request names up to 16 missing frames of a stream, so 60 a second are three for each
  lost frame when four sounds lose 10 %.
- **Depth.** It starts at 60 ms and follows the jitter and that sum, 40 to 120 ms. So at 60 ms
  frames are repaired up to a round trip of 25 ms, at 120 up to 85.
- **Only concealed** by Opus: what is lost on the way to a listener with a longer round trip than
  that, what a repair loses again, and bursts on the sharer's uplink of more than one frame. S-F
  listens to 1, 2 and 5 % of it.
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
would get it a second time with the voice; the voice gate would stay open for it as well. So while
sound is shared and echo cancellation is on, the captured sound also goes into the reference, as
(L+R)/2:

- **Who writes.** The voice thread, as it alone may touch the reference. At each turn, before it
  gives the canceller its reference, it takes **every piece that is there** from the second ring. It
  must not wait for 960 frames: that would add up to 20 ms to the 5 to 31 ms the pieces are late,
  and 30 ms of holding back would be too short.
- **Place.** The first piece goes to the sample of the engine's clock that its time stamp names,
  with the conversion of section 5 but without the output's latency, which HayChat's voices do not
  have in the reference either. From then on the samples are **counted**: each piece follows the one
  before. Stamps jitter by a millisecond or two, and the reference adds what is put into it, so
  placing each piece by its stamp would double some samples and leave holes. If the mean of a second
  is off, one sample is dropped or repeated with each piece until it fits, which is far more than
  two clocks drift. Only a stamp more than 10 ms away (silence, lost pieces) sets the place anew. A
  constant error of some 10 ms does no harm.
- **Held back.** The canceller gets the samples up to 30 ms **before** now instead of up to now, for
  the voices and the film alike. The ring has 320 ms. A piece that comes later still is left out, as
  today. Only while sound is shared: nobody else gets a shorter distance to the echo. The change is
  a jump of 30 ms, so the first second is weaker. The delay hint (`deviceDelayMS + backlogMS`,
  `client/voice_engine.odin:1775`) goes down by the same 30 ms, not below 0.
- **When the echo comes too soon**, before its reference, the film stays and HayChat's own voices
  echo too, which would be worse than today. So: if for 3 s, while the reference is not silent, AEC3
  reports less than 10 ms or no estimate (`hasDelay`), the microphone is held back by 20 ms until
  the share ends, and the hint goes up by 20. The voice is then 20 ms later. Whether any computer
  needs it is not known: the sound card's buffers on both ways are in the distance.
- **What S-G still has to try** for that rule, in the trial's way: a share that starts while the
  echo's distance is long known, and then is 20 ms too short. Does the report follow, or stay at the
  old value? In the trial, where it was too short from the start, AEC3 reported 0 ms all the time.
  But it also reported 0 before it had found an echo, and with headphones from start to end, so
  there the rule fires for nothing. That costs 20 ms; if it is common, ask for the canceller's own
  ERLE as well.
- **One piece of code for all outputs.** Today only the device output has the ring and the holding
  back (`VoiceEngine_emitEchoReference`, called at `client/voice_engine.odin:2372`); the file and
  null outputs hand their mix to the canceller directly (`:2417`), and the simulated echo and the
  engine's test use those. S-G moves the ring into a type of its own, `client/echo_reference.odin`
  (add at a sample, add the film's next piece, give out up to a sample, hold back), which has no
  clock but is told the time, and **both** ways use it. Without a share it holds back 0 ms and gives
  out what it does today. In the file and null outputs the film goes into the reference and into the
  simulated echo, not into the file, which is what HayChat plays.
- **Volumes.** The film is captured after its program's volume and before the computer's, as
  HayChat's voices are. The canceller learns the computer's volume as part of the room, and a change
  costs a second. On Windows the slider is divided out first (S18). HayChat's output volume does not
  apply.
- **Headphones.** The reference then has a film that the microphone does not hear. That cost the
  voice no more than a person talking does today. Who turns echo cancellation off for headphones, as
  the guide says, has no reference at all.
- **Limit.** A film that is louder at the microphone than the person takes their voice with it. The
  guide says: turn the film down, or use headphones.

Nobody has to listen for this: the capture is open as long as sound is shared.

## 5. Sound and picture together

ITU-R BT.1359-1 gives the offsets that viewers notice: sound more than 45 ms **before** the picture
or 125 ms **after** it. It calls 90 and 185 ms acceptable.

**One origin.** The client's video session gets a start on the monotonic clock. Screen and sound
both write `timestamp` as the time since then. Four traps:

- Odin's `time.tick_now` on Linux reads `CLOCK_MONOTONIC_RAW`, PipeWire stamps with
  `CLOCK_MONOTONIC`. They drift apart while the system corrects its clock: read both at each piece
  and convert. On Windows both are the performance counter.
- The stamp is when the sound was captured, not when the thread got it. For the picture it stays
  when the source handed it out.
- Players delay their picture by what the output device reports as its latency. Sound that is taken
  before the device then leads the picture by that much, 150 ms or more with Bluetooth at the
  sharer, and no stamp of ours shows it. S-C and S-D add the output's reported latency to the stamp
  where the system tells it.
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
and 90 to 185 at a round trip of 100 ms with 2 % loss (where lost sound is concealed, not repaired).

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
  as the picture is. When remembered sound starts that way, a notice says so for 8 s: "The sound of
  this computer is shared too.", with **Turn off**. The context menu of **Screen** has the same box
  for before. A dialog of ours before the portal's would cost every user a click for each share.
- When it is not possible, the button is grey and its hint says why: "Sharing sound needs
  PipeWire.", "Sharing sound needs Windows 10 version 22H2 or Windows 11.", "Close the other HayChat
  to share sound.", "The server does not allow sharing sound."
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

**Server settings**, Video: **Allow sound with a shared screen** and **Sound bitrate**.

## 8. Harness and proofs

| Command | Meaning |
| --- | --- |
| `sound-source tone:HZ[:HZ][:AMP]\|file:PATH\|gaps:PATH\|system\|none` | What the next start sends: two tones are left and right; `gaps` is a file whose silence is not delivered, as with PipeWire; `system` is the real capture: never in a script that runs on a host, as with `camera` |
| `sound-start`, `sound-stop` | Beside `video-start screen` |
| `sound-sink file:PATH\|null` | Raw stereo float of each shared sound, with silence between. Also what makes the client listen at all, as long as nothing in the interface does |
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
5. 5 % loss between server and listener at a round trip of 40 ms, so at a depth of 75 ms or more: at
   least 80 % of the lost frames repaired. Then 5 % between sharer and server (S-B adds the switch
   for that): at least 90 % filled by the copies, and no frame played twice.
6. 3 s of silence: no fragments after the first second, and the sound afterwards at the right time.
7. `dev/tools/udp-tap` finds no Opus packet in the encrypted room.
8. The listener's echo canceller removes the tone (`dev/voice-proof.sh` has this for voices).
9. The sharer's canceller removes the film: `voice-echo-sim` also puts the shared sound back into
   the microphone, 120 ms later, and the listener's recording of the **voice** has 30 dB less of it
   than with `voice-echo off`, while a second tone as the voice stays within 6 dB.

**`dev/sound-pipewire-check.sh`**, after the pattern of `dev/screencast-pipewire-check.sh`: a
private PipeWire in a container, a real client that plays a voice of 1500 Hz on it and shares
`system`, and players at 440 and 880 Hz. The listener's file has both players and no 1500 Hz (60 dB
below). Then the same with a filter sink, with 30 short programs, with HayChat as a PulseAudio
client, and with PipeWire stopped and started in between. **This is the test that the others' voices
never come back**, so it must run in CI, unlike its pattern: S-C adds PipeWire and WirePlumber to
the development image. (The trial ran there without special rights, in under a minute.)

**Windows:** the same in the virtual machines ([windows-vm.md](../windows-vm.md)), by hand: 10 and
11, the volume mixer's slider, and two sound cards. The probe has done the system's part of this.

**Unit tests:** the pairs of kind and codec, sizes and flags; the router's rules above, one each;
the relay without a gate; the echo reference as a unit on the test's clock: stamps that jitter by 2
ms give no double samples and no holes, 100 ppm of drift, pieces that come too late, silence
between, and the jump at the start and end of a share; with the real canceller the cases above,
beside `client/voice_echo_test.odin`, where `testVoiceEngineCancelsTheEchoOfWhatItPlays` must give
what it gave before; the relay's copies, late frames, their repair, and loss counted once; the copy
left out at small caps; buffer, drift and offset on a clock of the test's own; the choice of nodes
from a list of properties, with IDs given out again, and after a lost connection.

## 9. Packages

| | Contents | Files | Needs |
| --- | --- | --- | --- |
| S-A | Wire format, the helpers and loops of [section 2](#why-the-video-channel), router, relay, settings and their admin page | `common/video_wire.odin`, `common/video_protocol.odin`, `server/video.odin`, `server/video_relay.odin`, `server/database_video.odin`, `server/database_migrations.odin`, the client's files named there (sound stays out of the arrays by kind that share the rate among pictures) and its admin page, `dev/shapes.lock`, `docs/protocol.md` | **protocol 61, migration 39** |
| S-B | Sending (twice) and playing on tones, echo reference, drift, origin of time and offset, harness, `dev/sound-proof.sh`. **The seam for S-C, S-D and S-E:** `SoundCapture_push` with its two rings, the capture's interface with a stub on each system, the list of reasons the button can show, `sound-source system` | new `client/sound_capture.odin`, `client/sound_send.odin`, `client/sound_playout.odin`; `client/opus/`, `client/voice_engine.odin`, `client/video_network.odin`, `client/video_send.odin`, `client/video_receive.odin` (the requests' rate), `client/video_state.odin`, the screen sources' time stamps, `client/headless_video.odin` | S-A |
| S-C | Capture on PipeWire, `dev/sound-pipewire-check.sh` in CI | new `client/screencast/native/haychat_sound.c`, `client/sound_capture_linux.odin`; `deploy/build-linux-screencast.sh`, the development image, `dev.sh` | S-B |
| S-D | Capture on Windows, the slider, the second HayChat and its two events, Windows 10 and 11 | new `client/sound_capture_windows.odin`; `client/voice_devices.odin` (the wait before the speakers open) | S-B |
| S-E | Interface, kept settings, user guide | `client/view_video.odin`, `client/video_ui.odin`, `client/context_menu.odin`, `client/config.odin`, `docs/user-guide.md`, `docs/client-configuration.md` | S-B |
| S-G | Echo at the sharer: the reference as a unit, the captured sound in it, held back, the microphone's 20 ms and the trial for it, tests and proof 9 | new `client/echo_reference.odin`; `client/voice_engine.odin`, `client/voice_capture.odin`, `client/voice_echo_test.odin`, `client/headless_voice.odin`, `dev/sound-proof.sh` | S-B |
| S-F | Offset measured, the real distance to the echo with speakers (`echoDelayMS`), music listened to at 96 and 128 kbit/s, texts, limits | `docs/video-manual-test.md`, `docs/user-guide.md` | S-C, S-D, S-E, S-G |

S-C, S-D, S-E and S-G do not touch each other's files and can be built at the same time. S-A can be
released alone if its client already ignores sound: no button, no subscription, no line in the
stream list. A test shows it such a stream. Then a client of S-A and one of S-E can be in one room
at the same protocol.

## 10. Risks

- **A voice leaks back.** The worst that can happen, and it would be noticed in a call, not in a
  test. Against it: unknown means left out, the check in a container, and filters left out. What
  remains is a program that plays HayChat's sound again under its own name without marking itself as
  a filter, such as a recorder that plays along. HayChat cannot know that one.
- **More is shared than meant:** notifications, or another call, whose people did not agree. Against
  it: off at first, the hint, and the button's state. One program only (S2) is the real answer.
- **Windows versions.** Microsoft's 20348 against what we and OBS see: 19045 and 26100 work. The
  code treats a refusal as "not possible".
- **Echo at the sharer.** The trial had a made-up room. On a real computer the echo may come sooner
  than the reference, or the speakers may distort. Then the film is heard twice, as it would be
  without S-G: no reason to hold back the rest.
- **Bluetooth at the listener.** Their headphones add 150 ms or more to the sound, SDL does not know
  it, and the picture is not held back (S17). Lips and sound are then visibly apart, as they are
  with voices and the camera today.
- **A large picture before the sound.** A keyframe of 150 KB takes 240 ms on an uplink of 5 Mbit/s.
  What the router at home has already taken, no sound can overtake, and the buffer has less. S-F
  looks at it with a changing screen.
- **A desktop may show its "recording" sign** while sound is shared. Not tried; it would be right.
- **Repair caches and packets:** 50 more packets a second for each listener. 30 listeners add 1500
  a second to a server that sends each of them hundreds for the picture.
- **Protected films** may play silence or refuse: theirs to decide, and the guide says so.

## 11. Later

- One program, chosen from a list (S2), and "everything except" a second one. On Windows also sound
  beside a second HayChat.
- The same reference without sharing, for somebody who talks while music plays on the speakers.
- PulseAudio without PipeWire, program by program (S4).
- Holding back the picture, as a choice of the listener: for films, and with Bluetooth headphones
  (S17).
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
