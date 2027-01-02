# HayChat: video and screen sharing in voice rooms (#89) (2026-11-29)

> **Status (2026-11-30).** This is the design as written before the round; it is a historical
> record and is not kept up to date. Every package has merged: V-A wire and transport #213
> (protocol 36), V-B server #218 (migration 20: the settings took the number after V-A's
> migration 19), V-C codec and engine #214, V-D client networking and harness #219, V-E UI
> #221, V-F camera #216, V-G Linux screen capture #217, V-H Windows screen capture #215, and
> V-I measurements and docs (#212, its pull request). The measurements and the defaults they
> support are in `docs/video-manual-test.md` (Measurements). Section 13's follow-ups, and those
> the packages found, are filed as issues from the list in V-I's pull request; the Windows
> runs still to do are #220. The behaviour as built is described in `docs/protocol.md`
> (Video), `client/AGENTS.md` (Video Engine, Video Networking and State, Video UI),
> `server/AGENTS.md` (Video) and `docs/user-guide.md`.

`main` is at protocol 35 and schema migration 18. Voice rooms carry Opus audio on ENet channel 2
through the server's network-thread relay, end-to-end encrypted in encrypted rooms (protocol
21). This document designs camera video and screen sharing on top of voice: wire format and
transport, the server's selective forwarding unit (SFU), bandwidth limits and adaptation,
encryption, capture, the codec, the client engine and UI, tests, and the work packages.

Read this whole file, `AGENTS.md`, `client/AGENTS.md`, `server/AGENTS.md`,
`docs/plan/voice-rooms-design.md` (sections 3 and 4) and `docs/plan/e2ee-voice-design.md`
before starting a package. Protocol and migration numbers are placeholders: each package takes
the next free number when it merges.

## Goals

1. **Camera and screen sharing in voice rooms.** Anyone in a room's voice can turn on their
   camera, share a screen (or a window, where the Wayland portal offers one) or both, and
   everyone else in that voice sees it.
2. **The server relays and never decodes.** It forwards encoded frames (an SFU, not an MCU). It
   picks what each viewer gets from layers the sender encodes, and tells senders what bitrate to
   use. This works the same in encrypted rooms, where the server cannot read frames.
3. **Admin control.** Admins switch camera video and screen sharing on and off for the server,
   cap streams per room and per server, cap total video bandwidth and each stream's bitrate,
   resolution and frame rate. Two room permission bits decide who may share in each room.
4. **End-to-end encryption in encrypted rooms.** Video frames are sealed with keys only the
   room's voice participants hold, derived from the E6 voice keys.
5. **A layout that can move.** Video is drawn through placements on a shared frame store, so a
   stream can later be popped out into its own window or shown picture-in-picture without
   changes to the engine, the transport or the server.
6. **Proved in CI.** Headless clients send a test pattern and count decoded frames through a
   real server, plaintext and encrypted, with loss, limits and permission changes.

Out of scope this round (follow-up issues at the end): pop-out windows, picture-in-picture,
audio from a shared screen or app, window capture on Windows and X11, spatial layers or
simulcast, retransmission (NACK), hardware encoders, AV1, and recording.

## What exists today

- **Channels.** Both sides allocate six ENet channels (`client/transport.odin:14-17`,
  `server/network.odin:26`). The server's `NetworkChannel` names `Video = 3` and
  `Screenshare = 4` (`server/ipc.odin:52-59`). No keys exist for them; the network thread passes
  them to the router, which drops them (`server/main.odin:1750`), and the client counts them as
  `WrongChannel` (`client/transport.odin:2528`).
- **Transport keys.** `"haychat transport v3"` derives six keys: control, voice and file, each
  direction (`common/auth.odin:31-35`, `deriveTransportKeySet` at 613). Voice datagrams are
  `kind ‖ seq u64 ‖ ciphertext ‖ tag` with a 64-entry replay window, and `openVoiceDatagram`
  accepts only kind `0x01`.
- **Voice wire.** `common/voice_wire.odin`: 9-byte client and 13-byte server frame headers,
  at most 512 bytes of Opus, 550-byte datagrams. Every voice limit in the relay is sized for
  this (`server/voice_relay.odin:93-109`), so video does not ride the voice path.
- **ENet.** MTU is ENet's default 1392. An unreliable packet larger than the MTU is fragmented as
  reliable unless sent with `UNRELIABLE_FRAGMENT`. Host bandwidth is unlimited on both sides.
- **E6 voice keys.** Each participant makes a random 32-byte voice key per voice session and
  generation, wrapped for the verified log's members. The router keeps the latest per
  participant in memory and hands joiners every current key. Frame nonces are
  `frameSequence u32 ‖ 20 zero bytes` with no stream byte, so a second stream sealed under the
  same key would reuse nonces.
- **Client.** One SDL window and renderer; the UI redraws only when something changes; there is
  no texture drawing besides emoji glyphs, no camera use, no YUV texture and no per-window UI
  context. Voice frames never reach the UI thread: the engine publishes snapshots it polls.
- **Settings.** `server_settings` is one row holding `registration_mode`; the router reads it per
  sign-in and sends it in `ServerAuthSuccess`. Room permission bits 0-4 are in use.

## Decisions

The maintainer decided V1-V12 on 2026-11-29. The rest are the lead's recommendations, written
as decisions so the packages can be briefed; the maintainer may change any of them in review.

| #   | Decision |
| --- | --- |
| V1  | **Both camera and screen sharing**, on one transport, codec, relay and UI; only the source differs. A participant sends at most one camera stream and one screen stream at a time. |
| V2  | **VP9 through libvpx**, loaded at runtime. The codec ID is on the wire so AV1 or another codec can be added without a new frame layout. |
| V3  | **Clients adapt, the server picks.** The server never decodes or re-encodes. Senders encode temporal layers. The server splits the admin's bandwidth budget into a target bitrate per stream and sends it to the sender, and drops temporal layers per viewer from the viewers' loss reports. |
| V4  | **Admin controls live in `server_settings`**, changed from the admin UI like the registration mode, **plus two room permission bits**, `ShareCamera` and `ShareScreen`. |
| V5  | **Cameras play automatically; screen shares are opt-in.** A viewer in voice receives every camera stream at once. A screen share shows a **Watch** tile and flows only after the viewer clicks it. |
| V6  | **No audio from a shared screen this round.** A follow-up issue covers it. |
| V7  | **Grid and focus now.** The round ships a grid and a focused stage in the room's call area, built on placements (section 9.2) so pop-out and PiP are follow-ups that touch only the client UI. |
| V8  | **Whole monitors everywhere, single windows where the Wayland portal offers them.** Window capture on Windows (Windows Graphics Capture) and X11 is a follow-up. |
| V9  | **Only voice participants watch.** You must be in a room's voice to receive its video (you may join muted). Video reuses the voice route, its access check, one voice session per account, and in encrypted rooms the E6 voice keys. |
| V10 | **Both new room bits are in the default everyone set**, and migration 19 adds them to every existing room's `everyone_permissions`, as migration 15 did for AttachFiles. |
| V11 | **Video pauses when you look away.** While you are in a call but the main pane shows another room or a DM, your client pauses its subscriptions; voice keeps playing. Since #225 a picture-in-picture keeps one stream visible instead (section 13). Since #413 all of it pauses 2 s after nobody can see the window. |
| V12 | **Default limits:** camera 1280×720, 30 fps, 1500 kbps; screen 1920×1080, 30 fps, 3000 kbps; 10 streams per room; 32 per server; 100 Mbps total video egress; camera and screen sharing enabled. |
| V13 | **ENet channel 3 carries all video**, camera and screen alike; the stream kind is in each fragment. Channel 4 (`Screenshare`) stays reserved and unused. The key schedule becomes `"haychat transport v4"` with eight keys (video client to server and server to client added last). |
| V14 | **Frames travel as fragments the server forwards without reassembling.** Each encoded frame (sealed end to end first in encrypted rooms) is cut into fragments of at most `VIDEO_FRAGMENT_PAYLOAD_MAX` (1200) bytes. Each fragment is its own unsequenced datagram sealed with the video transport key. The receiver reassembles. |
| V15 | **Loss is handled with keyframe requests**, not retransmission, this round. A lost fragment loses its frame. Temporal layers make most losses harmless (only base-layer losses break the picture). The receiver asks for a keyframe through the server, which coalesces requests. NACK from a server-side cache is a follow-up if measurements call for it (section 13). |
| V16 | **In encrypted rooms, the video key is derived from the sender's current voice key**: `HKDF-SHA256(ikm = voice key, salt = streamSessionId, info = "haychat-video-key-v1" ‖ kind)`. The `streamSessionId` is 16 random bytes the sender picks per stream start, so a restarted stream never reuses a key and nonce. No new key envelope or distribution: whoever holds the voice key can open the video, and E6's rotation and epoch rules carry over. |
| V17 | **The server sees frame metadata.** The fragment header (stream kind, frame number, keyframe and layer flags, fragment index and count) is in clear so the relay can select layers and gate on keyframes. It is authenticated end to end inside the frame seal's AAD. Frame sizes and keyframe timing therefore leak to the server; padding them would cost too much bandwidth. This is documented, like the voice length leak was before padding. |
| V18 | **A native wrapper, not a direct binding.** `libhaychat-video` (C, `client/vpx/native`) wraps libvpx's VP9 encoder and decoder and libyuv's conversion and scaling behind a small fixed C ABI, like `client/webrtcapm`. libvpx's configuration structs change between versions and its control calls are variadic, so binding them from Odin directly would break on library updates. Linux builds it against the system libvpx and libyuv; Windows cross-builds it from pinned sources with both linked in statically. |
| V19 | **The router decides, the network thread forwards**, as for voice. The router handles start, stop, subscribe, keyframe requests, reports, limits and the bitrate allocator (`server/video.odin`). The network thread's `VideoRelay` (`server/video_relay.odin`) holds routes, subscriptions and per-peer buckets and forwards fragments. |
| V20 | **The router keeps the video settings in memory**, loaded at startup and updated when an admin changes them. A change made in SQL applies at the next server start; there is no `deploy/sql` helper this round. |
| V21 | **Existing streams survive a lower stream limit**; only new starts are refused. Turning a kind off, or losing the room bit, ends that kind's streams at once. A lower bitrate, resolution or frame rate cap reaches running senders as a new `ServerVideoBitrate`. |
| V22 | **Senders pace fragments** over one frame interval at up to 1.5× the target bitrate, so a keyframe does not burst hundreds of datagrams into ENet at once. |

## 1. Streams and their lifecycle

A **stream** is `(room, sender, kind)` with `kind` one of `Camera` (0) or `Screen` (1). It is
identified on the wire by `(roomId, senderUserId, kind)`; at most one of each kind per sender
is active. Each start also carries a sender-chosen random `streamSessionId` (16 bytes), which
names that run of the stream for encryption and for discarding stale fragments.

1. The sender is in the room's voice on this session (V9).
2. It sends `ClientVideoStart{roomId, kind, streamSessionId, codec, width, height, fps,
   temporalLayers}`. The router checks, in this order: the session is that room's voice session;
   the room type allows voice; the kind is enabled; the sender holds the kind's room bit (from
   the permission set the voice join returned, kept up to date as `speakDenied` is today);
   the per-room and per-server stream counts; the bandwidth floor (section 4.3); the requested
   size and rate are within the caps (the router clamps them and says so in the reply). A
   failure is `ServerVideoStartRejected{roomId, kind, reason}`.
3. On success the router assigns the stream to the relay route and sends every voice member's
   session the room's full `ServerVideoStreams{roomId, streams}` (each entry: `userId, kind,
   streamSessionId, codec, width, height, fps, startedAt`), and the sender
   `ServerVideoBitrate` with its first target.
4. Viewers subscribe (section 3). Cameras auto-subscribe (V5); screens wait for **Watch**.
5. `ClientVideoStop{roomId, kind}`, leaving voice, disconnecting, a kick or ban, losing the room
   bit, a room edit to text-only, or an admin turning the kind off end the stream:
   `ServerVideoStreams` again, plus `ServerVideoStreamEnded{roomId, kind, reason}` to the sender
   when the sender did not ask for it.

A voice re-join after a reconnect does **not** restart streams: the client starts them again
itself after `ServerVoiceParticipants.recipientJoined`, with new `streamSessionId`s.

## 2. Wire format and transport

### 2.1 Transport: channel 3, key schedule v4

- `common.TransportChannel` gains `Video = 3`. `TRANSPORT_HKDF_INFO` becomes
  `"haychat transport v4"` and `TRANSPORT_KEY_COUNT` 8: the existing six in their order, then
  video client to server, video server to client.
- Video datagrams reuse the voice datagram layout and nonce scheme (`kind ‖ seq u64 LE ‖
  ciphertext ‖ tag`, nonce from the channel byte and sequence, AAD from `makeVoiceAAD` with the
  channel byte) with the new kind `VIDEO_DATAGRAM_KIND_FRAGMENT = 0x02`, under their own keys,
  send counter and replay window. `openVideoDatagram` accepts only that kind; `openVoiceDatagram`
  still accepts only `0x01`.
- The video replay window is 1024 entries (a 16-word bitmap), since a keyframe is hundreds of
  datagrams and the server interleaves several streams to one viewer. A packet older than the
  window is dropped and counted, never an error.
- Both sides send with `{.UNSEQUENCED}`. Every datagram is at most one ENet MTU, so ENet never
  fragments video (and never turns it reliable).
- The relay receives the key halves in a `NetworkVideoSessionOpen` beside
  `NetworkVoiceSessionOpen`, and the router wipes its copies, as for voice.

### 2.2 Fragments (`common/video_wire.odin`)

Binary, little-endian, decoded without allocating (the payload slice borrows the input buffer),
like `voice_wire.odin`.

| Field | Client (`ClientVideoFragment`) | Server (`ServerVideoFragment`) |
| --- | --- | --- |
| `roomId` u32 | @0 | @0 |
| `senderUserId` u32 | – | @4 |
| `kind` u8 (Camera 0, Screen 1) | @4 | @8 |
| `flags` u8 | @5 | @9 |
| `layer` u8 (temporal ID low 3 bits, spatial ID next 3, 0 this round) | @6 | @10 |
| `codec` u8 (VP9 = 1) | @7 | @11 |
| `frameNumber` u32 | @8 | @12 |
| `fragmentIndex` u16 | @12 | @16 |
| `fragmentCount` u16 | @14 | @18 |
| `timestamp` u32 (90 kHz capture clock) | @16 | @20 |
| payload | @20.. | @24.. |

- Headers are 20 and 24 bytes. `VIDEO_FRAGMENT_PAYLOAD_MAX` is 1200, so a server datagram is at
  most 25 + 24 + 1200 = 1249 bytes, under the MTU with room for ENet's headers.
- Flags: bit 0 `KEYFRAME` (on every fragment of a keyframe), bit 1 `LAYER_SYNC` (a frame that
  depends only on the base layer, where a viewer may move up a temporal layer), bit 2
  `DISCARDABLE` (no later frame references it), bit 3 `SEALED` (end-to-end sealed, set on every
  fragment in encrypted rooms and never in others). Unknown bits are ignored.
- `frameNumber` counts frames per stream run from 0 and never wraps (the sender ends the stream
  before it would). `fragmentCount` is 1..`VIDEO_FRAME_FRAGMENTS_MAX` (874, so a frame is at
  most 1 MiB = `VIDEO_FRAME_MAX_BYTES`), `fragmentIndex < fragmentCount`, and every fragment of a
  frame carries the same header except `fragmentIndex`.
- Decode results: `Truncated`, `EmptyPayload`, `PayloadTooLarge`, `BadFragmentIndex`,
  `UnknownKind`, `UnknownCodec`.

### 2.3 Control messages (CBOR, channel 1)

New `MessageType` members at the end of the enum, pinned in `common/protocol_test.odin` (the
next free values are 233 onward):

| Message | Fields | Notes |
| --- | --- | --- |
| `ClientVideoStart` | `roomId, kind, streamSessionId, codec, width, height, fps, temporalLayers` | 1.2 |
| `ClientVideoStop` | `roomId, kind` | |
| `ServerVideoStartRejected` | `roomId, kind, reason` | |
| `ServerVideoStreams` | `roomId, streams: []VideoStreamInfo` | full list, to every voice member session |
| `ServerVideoStreamEnded` | `roomId, kind, reason` | to the sender only |
| `ClientVideoSubscribe` | `roomId, userId, kind, quality` | `quality`: Off, Paused, Low, Full |
| `ClientVideoKeyframeRequest` | `roomId, userId, kind` | |
| `ServerVideoKeyframeRequest` | `roomId, kind` | to the sender, coalesced |
| `ServerVideoBitrate` | `roomId, kind, targetKbps, maxWidth, maxHeight, maxFps, paused` | to the sender |
| `ClientVideoReceiverReport` | `roomId, entries: []{userId, kind, framesComplete, framesLost, bytes, intervalMs}` | at most once a second |
| `ClientAdminSetVideoSettings` | `settings: VideoSettings` | admins; `ServerAdminActionResult{SetVideoSettings}` |
| `ServerVideoSettings` | `settings: VideoSettings` | to every session on change |

`VideoSettings` is `{cameraEnabled, screenEnabled, maxStreamsPerRoom, maxStreamsPerServer,
maxTotalKbps, camera: VideoKindLimits, screen: VideoKindLimits}` with `VideoKindLimits{maxKbps,
maxWidth, maxHeight, maxFps}`. `ServerAuthSuccess` gains `video: VideoSettings`. `AdminAction`
gains `SetVideoSettings = 13`. `RoomPermission` gains `ShareCamera = 5` and `ShareScreen = 6`.
All of this is one protocol bump (36 if it merges next).

## 3. Subscriptions and what each viewer receives

- A viewer's subscription to a stream has a `quality`: **Off** (never asked, or stopped
  watching), **Paused** (asked, but not drawn right now: V11), **Low** (only the base temporal
  layer, used for small grid tiles) or **Full** (every layer the viewer's loss allows).
- Cameras start at **Low** for every voice member the moment the stream starts (V5); the
  client raises a stream to Full when a placement draws it large (section 9.2). Screens start at
  **Off**; **Watch** makes them Full.
- The router keeps subscriptions per `(viewer session, stream)` and passes them to the relay as
  part of the room's video route. Paused and Off forward nothing.
- **Keyframe gating.** When a viewer's forwarding starts or moves up a layer, the relay forwards
  nothing to it for that stream until a fragment of a frame with `KEYFRAME` (to start) or
  `LAYER_SYNC` (to move up) begins, so the viewer's decoder never gets a frame it cannot
  decode. The router asks the sender for a keyframe when a viewer starts.
- **Keyframe requests.** A viewer sends `ClientVideoKeyframeRequest` when a base-layer frame is
  lost or its decoder fails. The router forwards at most one `ServerVideoKeyframeRequest` per
  stream per `VIDEO_KEYFRAME_REQUEST_MIN_INTERVAL_MS` (500) and drops the rest, and limits each
  viewer session to 4 a second. A sender also sends a keyframe every
  `VIDEO_KEYFRAME_INTERVAL_SECONDS` (camera 10, screen 30) in case a request is lost.

## 4. Limits and bandwidth

### 4.1 Admin settings (migration 19)

`server_settings` gains columns with the V12 defaults: `video_camera_enabled` (true),
`video_screen_enabled` (true), `video_max_streams_per_room` (10), `video_max_streams_per_server`
(32), `video_max_total_kbps` (100000), and per kind `video_<kind>_max_kbps`,
`video_<kind>_max_width`, `video_<kind>_max_height`, `video_<kind>_max_fps` (camera 1500, 1280,
720, 30; screen 3000, 1920, 1080, 30). `CHECK` constraints bound them: streams 0..1000 (0 means
none allowed), total 0..10000000 kbps (0 means no limit), per-stream 100..50000 kbps, width
160..3840, height 120..2160, fps 1..60. The admin statement (`DATABASE_ACTOR_IS_ADMIN_SQL` in the
statement, like the registration mode) writes the whole row and returns it. Migration 19 also
adds `ShareCamera` and `ShareScreen` to every room's `everyone_permissions` and to the column's
default (V10).

### 4.2 Relay safety caps (`HAYCHAT_VIDEO_*`)

Operator-only hard limits that protect the network thread whatever the admin settings say, in
`server/config.odin`, `.env.example` and `docs/server-configuration.md`:
`HAYCHAT_VIDEO_ENABLED` (true; false refuses every start regardless of settings),
`HAYCHAT_VIDEO_MAX_PACKETS_PER_SECOND` per session (3000), `HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION`
(20000). The relay's per-peer token buckets enforce them in packets and bytes before decryption,
with a burst of one second's worth, so a keyframe fits.

### 4.3 The allocator

Once a second, and on every stream or subscription change, the router computes a target for
each active stream:

1. Start from the kind's `maxKbps` (and the sender's own request, if lower).
2. **Server ingress loss.** The relay counts each stream's lost fragments at the server (gaps in
   `frameNumber`/`fragmentIndex`). Above 5% loss over two seconds the stream's ceiling falls by
   15%; below 1% for five seconds it rises by 5%, up to `maxKbps`.
3. **Budget.** Egress is `Σ target_s × forwarded viewers_s`. While it exceeds
   `maxTotalKbps`, every stream with viewers is scaled down by the same factor, never below its
   kind's floor (`VIDEO_CAMERA_MIN_KBPS` 150, `VIDEO_SCREEN_MIN_KBPS` 300).
4. A stream with no viewer at Low or Full gets `paused = true`: the sender stops encoding
   (it keeps the camera or capture open) until a viewer arrives.
5. A new target goes to the sender as `ServerVideoBitrate` only when it moves by more than 10%
   or `paused` changes, and at most twice a second per stream.

A start is refused with "Server video bandwidth is full" when the new stream at its floor, times
the room's other voice members, would push egress past `maxTotalKbps` with every stream already
at its floor.

Senders obey: the encoder's target bitrate follows `targetKbps`, the capture is scaled down to
fit `maxWidth × maxHeight` (keeping the aspect ratio) and frames are dropped to `maxFps`. The
relay's per-stream byte bucket (1.5 × target, refilled each second, burst of one second) drops
what a sender sends beyond that and counts it.

### 4.4 Per-viewer layer selection

Every second each viewer's client sends `ClientVideoReceiverReport` for the streams it receives.
For each (viewer, stream) the router keeps the highest temporal layer to forward: above 10%
frames lost it drops one layer (down to the base), below 2% for five seconds it adds one back,
and Low always means the base layer only. With three temporal layers (L1T3: base at a quarter of
the frame rate, middle at half, top at all), a struggling viewer gets 15 or 7.5 fps of a 30 fps
stream without affecting anyone else. The router sends the relay a route change only when a
layer choice changes.

## 5. Server

### 5.1 Router (`server/video.odin`)

- State per room's voice: active streams (`sender session, kind, streamSessionId, codec, caps,
  target, startedAt`), subscriptions per viewer session, keyframe request timers, loss state.
  Server-wide counts for the stream limit and egress.
- Hooks into existing voice code: a participant's permission set (already returned by the join
  check and updated by `MainRouterState_voiceUpdateSpeakPermissions`) also decides
  `ShareCamera`/`ShareScreen`; voice leave, eviction, disconnect, kick, ban and the text-only room
  edit end the participant's streams; one voice session per account means one sender per
  account.
- `MainRouterState_videoSendRoute` sends the network thread the room's complete video route
  (streams, each with its sender peer, sealed flag and byte cap; each viewer peer with its
  quality and maximum layer), like `MainRouterState_voiceSendRoute`.
- The relay publishes per-stream ingress counters (bytes, fragments, lost fragments) and
  per-route egress bytes with relaxed atomics, as voice publishes its stats; the router reads
  them each second for the allocator and the status line.
- Admin settings: loaded into the router at startup (`MainRouterState.videoSettings`), sent in
  `ServerAuthSuccess`, changed by `ClientAdminSetVideoSettings` (the database statement checks
  the admin; the router then applies V21 and sends `ServerVideoSettings` to every session).

### 5.2 Relay (`server/video_relay.odin`, network thread)

Per datagram on channel 3, in this order, each failure counted by reason:

1. Unknown peer, peer not in a voice room, packet and byte buckets.
2. Open with the peer's video receive key (replay window).
3. Decode the fragment; the room must be the peer's voice room; the stream `(peer, kind)` must
   be active in the route; the codec must match the stream's.
4. Sealed rule: in an encrypted room `SEALED` must be set and the first fragment's payload must
   start with the sealed version byte; in a plaintext room `SEALED` must be clear.
5. Stream byte bucket.
6. Ingress loss accounting.
7. For each viewer with forwarding on for this stream: the layer filter and keyframe gate
   (section 3), then rewrite as a `ServerVideoFragment` and seal with that viewer's video send
   key. Never back to the sender.

Fixed scratch buffers sized to the largest datagram; nothing allocates per packet.
`removePeer` on disconnect drops the peer from every video route before the router hears of it.

## 6. Encryption in encrypted rooms

- **Key.** V16: the sender derives `videoKey = HKDF-SHA256(ikm = its current voice key,
  salt = streamSessionId, info = "haychat-video-key-v1" ‖ kind u8)`. The voice key is the one
  E6 already sends to the room's voice participants (generation, epoch and voice session ID
  included). When the sender's voice key changes (a new generation, a rotation, an epoch
  change), the video stream switches to the key derived from the new voice key at the next frame
  and says so in `keyId`. Receivers derive the same key from the voice key they hold; a viewer
  without the voice key asks for it with E6's `ClientRequestVoiceKey` and shows the tile as
  "Waiting for key".
- **Frame seal** (`common/video_e2ee.odin`, SFrame-like): the whole encoded frame is sealed once,
  then fragmented. Layout `version (1) ‖ keyId (1, the voice generation's low byte) ‖
  ciphertext ‖ tag (16)`, XChaCha20-Poly1305, nonce `frameNumber u32 LE ‖ 20 zero bytes` under
  the derived key. `frameNumber` never repeats within a stream run and the derived key is unique
  per run and voice key, so `(key, nonce)` never repeats.
- **AAD:** `"haychat-video-frame-v1" ‖ server identity key (32) ‖ roomId i64 ‖ senderUserId i64 ‖
  epoch i64 ‖ voiceSessionId (16) ‖ generation u32 ‖ streamSessionId (16) ‖ kind u8 ‖ codec u8 ‖
  frameNumber u32 ‖ timestamp u32 ‖ flags u8 (without `SEALED`) ‖ layer u8 ‖ version ‖ keyId`.
  Tampering with any clear header field the relay reads makes the frame fail to open.
- **Rules** carried over from E6: open only with keys from the sender's pinned identity; a frame
  that fails to open is dropped and never retried (the client may ask for a keyframe once the
  key is current); an engine in an encrypted room never sends or shows plaintext; keys never
  reach disk. The video engine gets the derived key from `State` when it starts and whenever the
  voice key changes, under the same lock that hands the voice engine its keys.
- **Leak** (V17): frame sizes, keyframes, layers and timing are visible to the server.
- `dev/tools/e2ee-vectors.py` gains vectors for the key derivation and the frame seal.

## 7. Codec and native wrapper

### 7.1 `libhaychat-video` (V18)

A C library in `client/vpx/native` with a fixed ABI the Odin side binds in `client/vpx`:

- `hcv_encoder_create(kind, width, height, fps, target_kbps, temporal_layers)`, `hcv_encoder_reconfigure(...)`,
  `hcv_encoder_encode(enc, i420 planes and strides, pts, force_keyframe, out callback or buffer)`
  returning each frame's bytes with its keyframe flag, temporal ID, layer sync and discardable
  flags, `hcv_encoder_destroy`.
- `hcv_decoder_create`, `hcv_decoder_decode(dec, bytes) -> I420 planes`, `hcv_decoder_destroy`.
- `hcv_convert_to_i420(src format: BGRA, RGBA, NV12, YUY2, I420; src w, h, stride; dst w, h)`
  scaling with libyuv's box filter.
- VP9 realtime settings: `VPX_DL_REALTIME`, CBR with `rc_end_usage = VPX_CBR`, error resilient,
  `VP9E_SET_TEMPORAL_LAYERING_MODE` 3 layers (L1T3), row-mt and tiles by width, cpu-used 7 for
  camera and 8 for screen, and `VP9E_SET_TUNE_CONTENT = VP9E_CONTENT_SCREEN` for screens. Thread
  count from the core count, at most 4.
- Linux: `libhaychat-video.so`, built by `deploy/build-linux-video.sh` against the system
  libvpx and libyuv and shipped next to the client (runtime needs the distribution's libvpx
  and libyuv); `check.sh` builds it and sets `HAYCHAT_VIDEO_LIBRARY`, as for
  `libhaychat-webrtc-apm.so`. `dev/install-packages.sh` gains `libvpx-devel` and `libyuv-devel`.
- Windows: `haychat-video.dll`, cross-built from pinned libvpx and libyuv source releases by
  `deploy/build-windows-video.sh` (static libvpx with its assembly, `/Brepro` or the equivalent
  for reproducible output), in `deploy/release-artifacts.sh --windows`.
- Licences in `THIRD_PARTY_NOTICES.md`: libvpx (BSD-3-Clause and the WebM additional IP rights
  grant) and libyuv (BSD-3-Clause).
- Without the library, voice works and the camera and screen buttons say why, as Settings →
  Voice does for RNNoise.

### 7.2 Capture formats

The engine works in I420. Camera frames from SDL3 come as `SDL_Surface` in the camera's format;
the camera source prefers NV12, YUY2 or I420 specs and never picks MJPG (SDL does not decode
it). Screen frames come as BGRA (DXGI, X11) or as whatever PipeWire negotiates (BGRx, RGBx,
BGRA, RGBA or NV12; only when the desktop has none of these a format with 10 bits per colour, which
the PipeWire wrapper brings down to 8 while it copies the picture, #429).
`hcv_convert_to_i420` converts and scales in one pass.

## 8. Client engine

### 8.1 Threads and pipeline (`client/video_engine.odin`)

- **One send pipeline per local stream:** a capture thread (the source's own thread: SDL camera
  callback polling, PipeWire stream, DXGI duplication) hands the newest frame to the encode thread
  through a single-slot mailbox (an older frame is replaced, never queued). The encode thread
  scales, drops to `maxFps`, encodes, seals end to end in encrypted rooms, fragments and paces
  (V22), and sends each datagram through the network worker under the worker lock, as the voice
  thread does.
- **One receive thread:** the network worker opens channel 3 datagrams and pushes fragments into
  the video engine's inbound ring (copying, as `VoiceEngine_pushInbound` does). The receive thread
  reassembles frames (per stream, by `frameNumber`, a frame incomplete after 500 ms or older than
  the newest complete one is dropped and counted), opens the seal, decodes, and publishes the
  picture to the frame store. A lost base-layer frame, a decoder error or a stream start sends a
  keyframe request; the thread writes `ClientVideoReceiverReport` once a second.
- **Frame store** (`client/video_frames.odin`): per stream, the latest decoded I420 picture in a
  triple buffer with a version counter. Writers never block readers. After publishing, the receive
  thread wakes the UI loop with a coalesced SDL user event (at most one outstanding). Local
  sources publish their own preview (self view) into the store under the local user's key, so the
  UI draws self view and remote streams the same way.

### 8.2 Sources

| Source | Package | Notes |
| --- | --- | --- |
| `pattern[:W×H[@FPS]]` | V3 | Test pattern: moving bars plus the frame number in large luma blocks, so a sink can read it back after compression. For tests and the harness. |
| `file:PATH` | V3 | Raw I420 frames of a given size, looped. |
| `camera[:NAME]` | V6 | SDL3 camera API (`SDL.Init` with `.CAMERA` on demand). Device list and permission state for the UI. |
| `screen:portal` | V7 | Wayland: xdg-desktop-portal ScreenCast over D-Bus (the `client/hotkey` D-Bus loader is reused), then the PipeWire stream (a C part in the native wrapper or its own Linux-only wrapper, since PipeWire's SPA pod API is macro-heavy). The portal's own picker offers monitors and windows; the cursor is embedded. The restore token is kept per server in the profile. |
| `screen:x11[:DISPLAY_INDEX]` | V7 | X11: XShm on the root window, the monitor's rectangle from RandR (without RandR 1.3 from SDL's display bounds, #236), followed through mode changes with RandR (#235). libXext and libXrandr loaded at runtime. |
| `screen:dxgi[:DISPLAY_INDEX]` | V8 | Windows: DXGI Desktop Duplication (`vendor:directx/dxgi`, `d3d11`), the staging texture read back as BGRA, the cursor drawn in from the pointer shape. |

### 8.3 State and actions

`State.video` (`client/video_state.odin`): server settings, streams per room (from
`ServerVideoStreams`), local streams and their targets, subscriptions and their wanted quality,
the engine, per-stream receive stats, and errors to show. Actions: `State_videoStartCamera`,
`State_videoStartScreen`, `State_videoStop`, `State_videoWatch`, `State_videoStopWatching`,
`State_videoSetWanted(streamKey, quality)` (called by the placement layer, debounced 500 ms
before it reaches the server). Gates: `State_videoCanStart(kind)` combines the server setting,
the room bit and the library; the UI greys the buttons with the reason.

Client config keys (`client/config.odin`, `docs/client-configuration.md`): `video_camera_device`
(name, empty for the default), `video_camera_resolution` (`360p`, `480p`, `720p`, default
`720p`), `video_camera_fps` (15 or 30, default 30), `video_screen_resolution` (`720p`, `1080p`,
`native`, default `1080p`), `video_screen_fps` (5, 15, 30, default 15) and
`video_receive_cameras` (default on; off subscribes to nothing until you click a tile). The
server's caps always win.

## 9. Client UI

### 9.1 Where video appears

- **Call area.** When the main pane shows a room whose voice you are in and the room has any
  stream or you are sharing, the top of the main pane becomes the call area: in a voice-only
  room it fills the pane, in a chat and voice room it takes 55% above the transcript. With no
  video it does not appear and the room looks as it does today.
- **Grid** (default): a tile per stream (cameras, screens, your own self view) laid out to keep
  tiles near 16:9, each with the name, mute and speaking state and, for a screen nobody has
  watched yet, a **Watch** button instead of the picture. Participants without a camera are not
  tiles this round; they stay in the sidebar's voice list.
- **Focus:** clicking a tile (or **Focus** on its context menu) shows that stream large on the
  stage with the rest as a strip of small tiles below it; Esc or clicking it again returns to
  the grid. Watching a screen share focuses it.
- **Voice bar:** **Camera** and **Share screen** buttons beside Mute and Deafen (IDs
  `voice-camera`, `voice-screen`), toggles showing the local stream's state, greyed with a
  tooltip when the server, the room bit or the library rules them out. On X11 and Windows,
  **Share screen** opens a small picker listing the monitors (SDL's displays, on X11 RandR's outputs); on Wayland it
  goes straight to the portal's picker.
- **Tile context menu:** Focus, Stop watching (screens), the existing per-user volume and mute,
  and (later) Pop out.
- **Settings → Video:** camera device with a live preview, resolution and frame rate for camera
  and screen, and receive cameras automatically.
- **Admin:** Server settings → Admin → **Video**: the two switches and every limit of 4.1, saved
  with `ClientAdminSetVideoSettings`. The room permission editor lists Share camera and Share
  screen with the other bits.

### 9.2 Placements: the layer that makes pop-out and PiP possible (V7)

The video UI is three layers with narrow interfaces:

1. **Frame store** (8.1): decoded pictures by `VideoStreamKey{serverId, roomId, userId, kind}`,
   knowing nothing about drawing.
2. **Surfaces:** `VideoTextureCache` is per SDL renderer (an `SDL_PIXELFORMAT_IYUV` streaming
   texture per stream, updated with `SDL_UpdateYUVTexture` only when the store's version moved,
   freed when a stream has not been drawn for a few seconds). `viewVideoSurface(ctx, cache, rect,
   key, fit)` draws one stream into a rectangle (aspect fit or fill, a placeholder while waiting
   for a keyframe or key) and records that the stream was drawn at that size this frame. Nothing in
   it assumes the main window.
3. **Layout:** `VideoLayoutState{mode: Grid or Focus, focused: VideoStreamKey, placements}`, where
   each placement says where a stream is shown: `Grid`, `Stage`, `Strip`, `PiP`, and later `PopOut
   (window slot)`. `viewCallArea` reads the layout and calls `viewVideoSurface` for each
   placement it owns.

Each frame, the drawn sizes decide what the client asks the server for. The largest size any
surface drew a stream at gives Full (above 320 px wide) or Low. A stream that no surface drew for
two seconds while you are in voice gives Paused (V11), or Off if you stopped watching a screen.
`State_videoSetWanted` sends the change. A pop-out window or PiP overlay is then just another
surface that draws streams and records their sizes; the engine, the wire and the server do not
change.

What pop-out still needs, left for its follow-up: a `ui.Context` and renderer per window, events
routed by `windowID`, and `WINDOW_CLOSE_REQUESTED` closing only that window (today any window's
close quits the app, `client/app.odin:372`). This round must not add new code that assumes one
window: video widgets take their context and texture cache as parameters, never globals.

### 9.3 Redraws

While the call area is visible the loop redraws on the frame store's wake event, at most once
per display frame (vsync), and never faster than the fastest visible stream's frame rate. Hidden
video never causes redraws.

## 10. Headless harness and GUI automation

New commands in `client/headless_video.odin` (and `docs/testing-harness.md`):

- `video-source camera|screen SPEC`: sets the source spec for that kind (8.2), like
  `voice-source`.
- `video-start camera|screen`, `video-stop camera|screen`.
- `video-watch USER camera|screen [low|full]`, `video-unwatch USER camera|screen`.
- `video-sink USER camera|screen pattern|count|file:PATH`: what to do with decoded frames:
  read the test pattern's frame numbers back, only count, or write raw I420.
- `video-stats`: per stream sent and received frames, keyframes, lost frames, the pattern
  numbers seen (first, last, gaps, out of order), decode errors, the current target, layer and
  bitrate, and the relay-side drop counters the server reports in rejections.
- Events: `video_streams`, `video_rejected`, `video_ended`, `video_bitrate`,
  `video_keyframe_request`.
- Loss injection for tests: `HAYCHAT_TEST_VIDEO_LOSS` drops a share of received datagrams, like
  `HAYCHAT_TEST_VOICE_LOSS`.

GUI automation: `video-source` works in `--ui-script` too, so `dev/ui-smoke.sh` can start a
pattern camera in the GUI client and screenshot its tile; screenshots already capture
textures.

## 11. Test plan

### 11.1 Unit

- `odin test common`: fragment encode and decode (bounds, every decode error), transport v4 keys
  and the video datagram (wrong kind, replay window of 1024, a packet older than the window), the
  video key derivation and frame seal against the vectors (a changed header field, flag, layer or
  `streamSessionId` fails to open), wire values pinned.
- `odin test server -define:ODIN_TEST_THREADS=1`: router start checks (not in voice, kind off,
  no room bit, stream limits, bandwidth floor, caps clamped), ends on leave, permission loss, kind
  off and text-only edit; the allocator (budget scaling, floors, loss ceiling, pause without
  viewers, hysteresis); relay (sealed rule, layer filter, keyframe gate, buckets, no echo, removed
  peer); settings statement (admin check in the statement, constraints); migration 19.
- `odin test client`: the native wrapper's encode and decode round trip of the pattern (frame
  numbers read back, temporal IDs as configured, a forced keyframe), conversion and scaling,
  reassembly (out of order, duplicates, timeouts, dropping incomplete frames), pacing, the frame
  store, subscription wanted-quality from drawn sizes, config keys.

### 11.2 Live proof (`dev/video-proof.sh`, `./dev.sh live --video`, in `--all`)

1. Plaintext room: A and B join voice; A starts a pattern camera; B receives it without asking,
   with increasing frame numbers and no decode errors; B's tile at Low gets only base-layer frames.
2. A shares a pattern screen; B receives nothing until `video-watch`, then frames start at a
   keyframe.
3. Loss: B under `HAYCHAT_TEST_VIDEO_LOSS=0.05` keeps decoding, its layer drops, keyframe
   requests are coalesced, and it recovers when loss stops.
4. Encrypted room (three clients): frames open for the voice members; a member removed from the
   room stops decoding after the epoch change; a forged header field fails to open.
5. Limits: an admin sets one stream per room, so a second start is refused; turning camera video
   off ends the camera stream; a lower camera bitrate reaches A as `video_bitrate` and A's sent
   bitrate follows within a few seconds; a small total budget scales targets and pauses streams
   without viewers.
6. Permissions: removing ShareScreen from the room refuses a start and ends a running share.
7. Leaving voice ends A's streams for B.

### 11.3 Manual (not in CI)

- `docs/video-manual-test.md`: camera on Linux (PipeWire and V4L2 drivers) and Windows; screen
  share through the portal on GNOME and KDE (monitor and window), X11, and Windows (on the
  runepad VM and a desktop); CPU per stream, glass-to-glass latency with the pattern's timestamp
  between two clients on one host.
- Wayland portal tests in CI use a mock portal on a private D-Bus, as the GlobalShortcuts tests
  do. A real PipeWire stream runs only in a container with a private PipeWire (like
  `dev/pipewire-docs-check.sh`), never the host's session.

## 12. Work packages

Effort: M is one to two days, L three to five days of agent work including tests. Each package
updates the documents its behaviour touches (`docs/protocol.md`, `client/AGENTS.md`,
`server/AGENTS.md`, `docs/testing-harness.md`, `docs/user-guide.md`, the configuration docs).

| Step | Scope | Effort | Depends on |
| --- | --- | --- | --- |
| **V-A** #204 Wire and transport | 2.1-2.3 and 6's primitives: transport v4 and channel 3 keys on both sides (keys exist and are handed to the relay, nothing sends yet), `common/video_wire.odin`, `common/video_e2ee.odin` with vectors, every control payload and enum member, `RoomPermission` bits 5 and 6 in `ROOM_PERMISSIONS_DEFAULT`, `VideoSettings` in `ServerAuthSuccess` (filled with V12 defaults for now), protocol bump. | M | – |
| **V-B** #205 Server video | Section 5 and 4: migration 19 (settings columns and the two bits on existing rooms), the settings statement and `ClientAdminSetVideoSettings`, `server/video.odin`, `server/video_relay.odin`, the allocator, `HAYCHAT_VIDEO_*`, status counters, router and relay tests. A scripted test client in the server tests stands in for real senders. | L | V-A |
| **V-C** #206 Codec and engine core | Section 7 and 8.1-8.2's `pattern` and `file` sources: `libhaychat-video` (Linux build script, Windows cross-build script and DLL, notices, install-packages), `client/vpx` loader, encode and decode with L1T3, conversion, the frame store, a local loopback (encode to decode without the network) with tests. | L | – (parallel with V-A and V-B) |
| **V-D** #207 Client networking and harness | 8.1's network halves and 8.3: channel 3 receive and send, fragmenting and pacing, reassembly, receiver reports, keyframe requests, obeying `ServerVideoBitrate`, encryption (key derivation from the voice keys), `State.video` and actions, section 10's commands and events, `dev/video-proof.sh` in `dev/live-proof.sh --video` and `--all`. | L | V-B, V-C |
| **V-E** #208 Client UI | Section 9: texture cache and `viewVideoSurface`, layout and placements, the call area with grid and focus, self view, voice bar buttons, the monitor picker, tile menus, Settings → Video, Admin → Video, room bits in the permission editor, wanted quality from drawn sizes, redraw pacing, `ui-smoke` steps. | L | V-D |
| **V-F** #209 Camera capture | `camera` source on SDL3 (device list, format choice, permission state, hot-unplug ends the stream with a reason), config keys, harness spec, manual notes. Settings → Video's device list and preview if V-E has merged, otherwise the hook for it. | M | V-C |
| **V-G** #210 Screen capture on Linux | `screen:portal` (D-Bus portal with a mock-portal test, PipeWire stream, restore token, cursor) and `screen:x11` (XShm), harness specs, the container check for the PipeWire part, manual notes. | L | V-C |
| **V-H** #211 Screen capture on Windows | `screen:dxgi` (duplication, cursor, display changes, access lost on a mode change or the secure desktop), harness spec, tested on the runepad VM. | M | V-C |
| **V-I** #212 Measurements and docs | `docs/video-manual-test.md` and its runs (CPU, latency, loss), tuning the defaults from them, the user guide and tester guide sections, the follow-up issues. | M | V-E to V-H |

Order: V-A and V-C start together. V-B follows V-A. V-F, V-G and V-H start once V-C has merged
and run in parallel with V-B, V-D and V-E. V-D needs V-B and V-C; V-E needs V-D. V-I is last.
Protocol 36 and migration 19 go to V-A and V-B as they merge; if anything else merges first, the
numbers move.

## 13. Follow-ups (filed after the round)

- **Pop-out window** (9.2's prerequisites: per-window UI context and event routing).
- **Picture-in-picture** while browsing other rooms. Done in #225 (`client/video_pip.odin`): the
  focused stream, else the newest screen, else the camera of whoever speaks, changing at most every
  4 s; never one's own. V5 holds there too: only a screen that was clicked **Watch** on, and with
  `video_receive_cameras` off only such a camera. `State_videoSetViewing` takes that one stream as
  the exception to V11's pause; the wire and the server did not change. The close button hides it
  until the call's room was shown or a call joined, `video_picture_in_picture` for good.
- **Screen share audio** (PipeWire application or monitor capture, WASAPI loopback, kept out of the
  echo canceller's capture path).
- **Window capture on Windows and X11** (Windows Graphics Capture, XComposite).
- **Spatial layers or simulcast**, so a small grid tile gets a smaller picture, not only fewer
  frames.
- **NACK** with a short server-side fragment cache, if 11.3's loss measurements show keyframe
  requests alone are not enough. (They did; done in protocol 44, #223: `docs/protocol.md`, Lost
  fragments.)
- **Hardware encoding** (VA-API, Media Foundation) and **AV1** (dav1d to decode).
- Per-participant video controls for admins (stop someone's stream), if testers ask for it. Done in
  #230 (protocol 58, `docs/protocol.md`, Stopping someone's video): whoever may kick someone ends
  their camera and screen from the tile's menu, and they can start none for ten minutes.

## 14. Risks

- **CPU.** A 1080p screen share at cpu-used 8 and a 720p camera together may take one to two
  cores on a laptop; 11.3 measures it and V-I tunes the defaults. Screen content is mostly static,
  which VP9's screen mode makes cheap.
- **Keyframe-only recovery** costs a large keyframe per loss of a base-layer frame on lossy links.
  The 500 ms coalescing bounds it, and NACK is the planned fix.
- **libvpx on Windows** needs its assembly and a cross toolchain; `deploy/build-windows-video.sh`
  may take a while to make reproducible.
- **The Wayland portal and PipeWire** differ between GNOME, KDE and wlroots; the mock portal
  covers the protocol, not the compositors. Manual runs on each are part of V-G.
- **The server's network thread** now forwards video too. At the default 100 Mbps total that is
  about 10,000 datagrams a second; the relay must stay allocation-free and its seal per recipient
  is the main cost, so V-B measures it in a benchmark test.
