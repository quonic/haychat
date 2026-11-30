# Video: Manual Test Kit

For maintainers. What CI cannot cover of video (#89): real cameras and screens, SDL's camera
drivers, and (later, V-I) CPU per stream and glass-to-glass latency. CI covers the codec, the
engine and the camera source's logic without devices (`client/video_test.odin`,
`client/video_camera_test.odin`, `client/vpx/vpx_test.odin`). The design is
`docs/plan/2026-11-29-video-and-screen-sharing.md`, sections 7, 8 and 11.3.

This page starts with the camera (V-F, #209). The screen sources (V-G, V-H) and the
measurements (V-I) add their sections.

## Camera

### The probe: `client --camera-probe`

A diagnostic in the client itself, so the same binary testers run can be checked on any
machine. No window, no network, and no profile: it never reads or writes `config.json`. It
prints JSON lines on stdout.

```sh
client --camera-probe                                  # list cameras and their modes
client --camera-probe --open                           # the default camera, 30 frames
client --camera-probe --open "camera:HD Pro Webcam C920" --frames 90 --bmp frame.bmp
client --camera-probe --open --resolution 480p --fps 15
SDL_CAMERA_DRIVER=pipewire client --camera-probe       # pick SDL's driver
```

| Line | Fields |
| --- | --- |
| `driver` | `driver`: SDL's camera driver (`v4l2`, `pipewire`, `mediafoundation`) |
| `camera` | `id`, `name` (what `video_camera_device` and `camera:NAME` match), `position` (`front`, `back`, `unknown`) |
| `format` | `camera`, `format` (`NV12`, `YUY2`, `I420`, `MJPG`, …), `width`, `height`, `fps` (`numerator/denominator`), `usable` (false for MJPG and what SDL cannot convert), `chosen` (the mode the source would open for `--resolution` and `--fps`) |
| `opened` | `width`, `height`, `fps`: what the source says it delivers |
| `status` | `status` (`WaitingForPermission`, `Starting`, `Running`, `Denied`, `Disconnected`, `Stalled`, `Failed`) and `reason`, on every change |
| `frame` | `index`, `timestamp` (90 kHz from the first frame), `format`, `width`, `height`, `stride` (of the first plane) |
| `summary` | `frames`, `firstFrameMS` (open to the first frame), `measuredFPS` (from the timestamps) |
| `bmp` | `path`, `width`, `height`: the last frame, converted to I420 by `libhaychat-video` as the capture thread does, written as a 24-bit BMP |
| `error` | `message`; the exit status is then 1 |

`--timeout-ms` (default 15000) bounds the whole grab. `--bmp` needs `libhaychat-video`
(`HAYCHAT_VIDEO_LIBRARY`, or the library next to the executable).

### Virtual cameras in a container: `dev/video-camera-check.sh`

Runs SDL's real PipeWire camera driver against virtual cameras, never a real one: a throwaway
container (the dev image) with its own D-Bus, PipeWire and WirePlumber, and GStreamer's
`videotestsrc` (SMPTE colour bars) behind `pipewiresink mode=provide` as `Video/Source` nodes.
Only the repository is mounted, read-only; the container gets no host devices and no host
PipeWire or D-Bus socket. It installs its packages with `dnf`, so it needs the network.

```sh
dev/video-camera-check.sh
HAYCHAT_CAMERA_CHECK_KEEP=/tmp/camera-check dev/video-camera-check.sh   # keep logs and BMPs
```

It checks: the PipeWire driver lists both cameras by their node descriptions, the source picks
YUY2 640×480 on one and NV12 1280×720 on the other; 60 frames from each at about 30 fps with
increasing timestamps and a BMP whose red and blue bars have their colours (no swapped
channels or chroma planes); 360p on a camera that offers only 720p opens 720p (the engine
scales it); the default camera opens; an unknown name is refused; an
MJPG-only camera is listed as unusable and refused ("The camera offers only picture formats
HayChat cannot read (such as MJPG)"); a camera removed while it streams ends the source within
a few seconds; with no camera, "No camera was found"; and the V4L2 driver starts and lists
nothing in a container without `/dev/video*`.

### Real cameras (manual)

Run these on your own machine with your own camera; nothing in the repository opens a real
camera by itself.

**Linux, V4L2** (`SDL_CAMERA_DRIVER=v4l2`, SDL's first choice):

1. `client --camera-probe`: every camera is listed once by its V4L2 card name, with its modes.
   A USB 2 webcam typically offers YUY2 at full rate only up to 640×480 and MJPG above; check
   that `chosen` is the YUY2 640×480@30 mode at `720p`, not MJPG and not a 5 or 10 fps mode.
2. `--open --frames 300 --bmp frame.bmp`: `measuredFPS` near the mode's rate (low light can
   lower it on cameras with automatic exposure), and the BMP looks right: colours not swapped
   (red is red: R and B, or U and V, swapped would show blue faces), not green or pink (a wrong
   NV12/NV21 or I420/YV12 reading), not sheared (a wrong stride).
3. Unplug the camera while `--open --frames 100000` runs: the probe ends with "The camera was
   disconnected" (SDL's V4L2 driver reports the failed read; the probe pumps SDL's events like
   the window's loop) within a second or so, never a hang or a crash. Plug it back in and list
   again.
4. Open the camera in another program first: the probe reports SDL's error ("The camera did
   not open: …") or "The camera stopped sending pictures" after 10 s without a first frame.

**Linux, PipeWire** (`SDL_CAMERA_DRIVER=pipewire`): cameras come from WirePlumber's V4L2 or
libcamera monitor, named by their node description. As above, with two differences in SDL 3.4:
its PipeWire driver never reports a removed node, so an unplugged camera ends the source with
"The camera stopped sending pictures" 3 s after its last frame, and a removed camera stays
listed until the client restarts the camera subsystem. Check the chosen mode against what
`pw-cli enum-params <node> EnumFormat` lists.

**Windows, Media Foundation** (`mediafoundation`, the only Windows driver): on a desktop with a
camera (the runepad VM has none).

1. `client.exe --camera-probe` lists the camera with its Media Foundation friendly name; MJPG
   modes are `usable: false`; NV12 or YUY2 is chosen.
2. `--open --frames 300 --bmp frame.bmp` as on Linux.
3. Settings → Privacy & security → Camera → "Let desktop apps access your camera" off: the
   open or the first frames fail with a reason (SDL's Media Foundation driver approves at once,
   so this shows as "The camera did not open: …" or a stall, not as "Permission … denied").
4. Unplug the camera while it streams: the source ends with a reason within a few seconds.

What to record: the driver, each camera's chosen mode, `measuredFPS`, `firstFrameMS`, what an
unplug printed and how long it took, and the BMP.

### Hooks for the UI (V-E) and the harness (V-D)

- Start the subsystem on the main thread before listing or opening: `videoCameraInit()`
  (idempotent; `videoCameraShutdown()` at exit, already deferred in `runApp`).
- Device list: `videoCameraListDevices` (names, positions) and `videoCameraListFormats`; refresh
  when `videoCameraDeviceListVersion()` moves (the window's loop already passes SDL's camera
  events to `videoCameraHandleEvent`). Programs without an SDL event loop call
  `videoCameraPumpEvents()` on the main thread.
- Opening: `videoCameraSettingsSourceSpec(Config_videoCameraSettings(config))` →
  `videoOpenSource(spec, true)` → `VideoSender_open`. Preview: the sender's `previewStore`
  (self view) as for any source.
- Reasons to show: `videoCameraSourceStatus(&source)` (any thread) with
  `videoCameraStatusText` (waiting for permission, denied, disconnected, stopped), and
  `VideoSender_lastError` once the capture thread has ended; `VIDEO_CAMERA_NONE_MESSAGE` and the
  open's `errorText` before that.
