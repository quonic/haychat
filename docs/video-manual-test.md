# Video: Manual Test Kit

For maintainers. What CI cannot cover of video (#89): real cameras, screens, desktops and
compositors, monitors and display modes, the Windows secure desktop, SDL's camera drivers, and
(later, V-I) CPU per stream and glass-to-glass latency. CI covers the codec, the engine and
the sources' logic without devices (`client/video_test.odin`, `client/video_camera_test.odin`,
`client/vpx/vpx_test.odin`, `client/screencast`, `client/video_screen_test.odin`,
`client/video_screen_dxgi_test.odin`), and `odin check client -target:windows_amd64` in
`./check.sh` builds the Windows sources. The design is
`docs/plan/2026-11-29-video-and-screen-sharing.md`, sections 7, 8 and 11.3.

This page has the camera (V-F, #209), the screen diagnostics, and screen sharing on Linux
(V-G, #210) and on Windows (V-H, #211). The measurements (V-I, #212) add their section. Every
check here runs without a server; sharing through one is `dev/video-proof.sh` with a pattern
source (`./dev.sh live --video`).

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

## Screen capture diagnostics

Two diagnostics in the client open a screen source with no window and no server, so the same
binary testers run can be checked on any machine (options and output: "Video Source Checks"
in `docs/testing-harness.md`):

- `client --screen-check [SPEC]` is the screen sources' own check: it grabs frames at the
  spec's rate and prints a JSON summary, with the portal's options (`--persist`,
  `--restore-token`), pixel probes, and an exit status that says how the share ended: 0 the
  frames came, 2 the picker was cancelled, 3 the share ended early (the summary's `ended` says
  why), 1 anything else.
- `client --video-capture-check --source SPEC` takes any source and measures it: one line per
  frame with its timing, the cost of the conversion to I420, and for `screen:dxgi` DXGI's own
  counters (`dxgi` in the summary).

Both take `--bmp PATH` (the last frame) and `--list`: the backends and whether each can work
here, with the reason when not, and SDL's displays with the `index` that `screen:x11:INDEX`
and `screen:dxgi:INDEX` take (on Windows also its monitors and DXGI outputs). Without an
index both screen specs share the primary display.

```sh
odin build client -out:haychat-client
deploy/build-linux-screencast.sh .        # libhaychat-screencast.so next to the client
./haychat-client --screen-check --list    # the backends, their availability, SDL's displays
./haychat-client --screen-check screen:portal --frames 60 --persist --bmp /tmp/share.bmp
./haychat-client --screen-check screen:x11:0@30 --frames 90 --bmp /tmp/monitor.bmp
```

`--persist` prints the portal's new `restoreToken`; pass it back with `--restore-token TOKEN`
to check that the desktop does not ask again. The client itself keeps the token per server in
`config.json` (`servers[].video_screen_restore_token`, see `docs/client-configuration.md`).

## Screen sharing on Linux (#210)

### What CI and the container check already prove

- `odin test client/screencast` (in `./check.sh`): the ScreenCast portal client against a mock
  portal on a private dbus-daemon (`client/screencast/portalmock`): CreateSession,
  SelectSources (monitors and windows, one source, the cursor embedded, `persist_mode` 2 and
  the restore token, only what the portal's version supports), Start, OpenPipeWireRemote's
  file descriptor, a cancelled picker (by the user, and from HayChat while the picker is
  open), a refused Start or remote, the session closed from the desktop, and a missing
  portal or bus. XShm capture of a monitor's rectangle and the whole root of an Xvfb display,
  pixel by pixel, with the cursor drawn in through XFixes.
- `odin test client` (`video_screen_test.odin`, `video_screen_linux_test.odin`): the
  `screen:*` specs, the config keys and the per-server restore token, `screen:x11` as a paced
  source through conversion and the VP9 loopback, and `screen:portal`'s open path (token,
  source type, a stream without pictures, cancel).
- `dev/screencast-pipewire-check.sh` (manual, not in CI: it installs PipeWire in a dev
  container): a private PipeWire and WirePlumber, a stand-in screen cast node
  (`dev/tools/screencast-producer.c`) and a fake portal (`dev/tools/screencast-fake-portal`)
  whose remote is that PipeWire. `client --screen-check` negotiates BGRx, RGBx and NV12 in
  shared memory and reads the right colours, follows a size change, ends with a reason when
  the stream stops or the portal closes the session, and is refused a DMA-BUF-only stream.
  Run it after changing `client/screencast` or its native wrapper.

None of these touch the host's PipeWire, the host's portal or a real screen. What follows
needs a real desktop.

### Wayland: GNOME, KDE Plasma, wlroots (Sway, Hyprland)

Check on each, with the desktop's portal backend installed (`xdg-desktop-portal-gnome`,
`-kde`, `-wlr` or `-hyprland`):

1. **Monitor.** `--screen-check screen:portal --persist`: the desktop's picker opens; choose a
   monitor. The summary's `sourceType` is `Monitor`, the size is the monitor's (scaled
   monitors: the size the compositor sends, which may be the physical pixels), `format` is
   `BGRX` or `RGBX` (or `BGRA`), and the BMP shows the monitor. The cursor is in the picture
   (`cursor: true` where the portal offers an embedded cursor; wlroots may not).
2. **Window.** Run it again and choose a window (GNOME and KDE offer windows; xdg-desktop-
   portal-wlr offers outputs only). `sourceType` is `Window`; the BMP shows only that window.
3. **Restore token.** Run with `--persist --restore-token TOKEN` from the first run: GNOME
   (46 and later) and KDE (6 and later) share the same source again without the picker, or
   with a confirmation only. The summary has a new token (tokens are single use). An old
   token must not break anything: the picker opens as usual.
4. **Stop from the system's control.** While a long run is going (`--frames 100000
   --seconds 600`), stop sharing from the desktop: GNOME's screen sharing indicator in the top
   bar, KDE's notification or system tray entry, closing the shared window. The run ends with
   exit status 3 and `ended` saying the share was stopped from the desktop (or that the
   stream ended).
5. **Resolution change.** During a long run, resize the shared window, or change the shared
   monitor's resolution or scale in the display settings. stderr prints a line per new size,
   `sizes` lists them, and the run keeps going. Repeated frames (`repeated`) grow while the
   screen does not change: compositors send only changed frames, and the source repeats the
   last one at the requested rate.
6. **Cancel.** Close the picker with Cancel: exit status 2, nothing shared, and the
   desktop shows no sharing indicator afterwards.
7. **Without PipeWire's wrapper.** Move `libhaychat-screencast.so` away: `--list` says the
   screen capture library is missing; the client still starts.

Note which compositors hand out DMA-BUF only: HayChat offers shared memory only (no DMA-BUF
modifiers), and such a stream fails with a negotiation error. GNOME, KDE and
xdg-desktop-portal-wlr all fall back to shared memory today.

### X11 (any desktop, or Xorg with a window manager)

1. `--list` names `x11` as SDL's video driver and lists the monitors with their bounds.
2. `screen:x11:N` for each monitor: the BMP shows that monitor only, at its size;
   `usesShm` is `true` on a local display (false over SSH forwarding, which is slower).
3. The cursor is drawn in (XFixes); `--no-cursor` leaves it out.
4. Change a monitor's resolution with `xrandr` during a long run: when the monitor no longer
   fits where it was, the run ends with "the monitor's size changed; share it again" (exit 3).
   The client does not follow X11 mode changes by itself this round.

## Screen sharing on Windows (#211)

`screen:dxgi[:INDEX][@FPS]` (`client/video_screen_dxgi.odin`) duplicates a whole monitor with
DXGI Desktop Duplication. INDEX is the `index` of `--screen-check --list`, the order the
**Share screen** picker lists: SDL puts the primary display first (index 0), then the others
in Windows' enumeration order. Without an index it shares the primary display, which is what
the client shares by default on Windows.

Never run these under Wine on a Linux host: Wine reaches the host's real devices. They need a
real Windows desktop with the monitors and GPUs below.

### Build

Cross-build from Linux as `deploy/release-artifacts.sh --windows` does (or run that script),
and put `haychat-video.dll` (`deploy/build-windows-video.sh OUT_DIR`), `SDL3.dll` and
`SDL3_ttf.dll` next to the executable:

```sh
odin build client -target:windows_amd64 -o:speed -linker:lld \
	-windows-sdk-root:SYSROOT -out:haychat-client.exe
deploy/build-windows-video.sh OUT_DIR
```

### Run

Desktop Duplication needs the interactive desktop: run it from a console on the desktop, not
over SSH or as a service (a service or SSH session gets `E_ACCESSDENIED` or no outputs).

```bat
haychat-client.exe --screen-check --list
haychat-client.exe --screen-check screen:dxgi@30 --frames 90 --bmp primary.bmp
haychat-client.exe --video-capture-check --source screen:dxgi:0@30 --frames 150 --bmp d0.bmp
haychat-client.exe --video-capture-check --sdl --source screen:dxgi:1@15 --frames 60 --bmp d1.bmp
```

Move the mouse or play a video while it captures: an unchanged desktop is delivered again only
every 500 ms (`VIDEO_DXGI_IDLE_REPEAT_MS`), so a still screen reports about 2 fps by design.

### What to Check

The fields are `--video-capture-check`'s summary unless the row says otherwise.

| Check | How | Expect |
| --- | --- | --- |
| Monitor order | `--screen-check --list` | The display lines (`index`) and the `windowsMonitor` lines list the same monitors in the same order (primary first), and each has a `dxgiOutput` line with the same `handle`; `dxgi` is `true` |
| Each monitor | `--source screen:dxgi:N` for every N, with `--sdl` and without, and `screen:dxgi` without an index | The BMP shows that monitor (the primary one without an index); `width`×`height` is its resolution in pixels |
| Frame rate | Move the mouse in circles during `@30`, `@15` and `@5` | `fps` near the asked rate, `gapMaxMS` under about twice the interval, `dxgi.repeated` small |
| Pointer | Look at the BMP; hover a text field (I-beam, often monochrome), a link (hand) and a window edge (resize arrow); try a custom colour pointer | The pointer is drawn where it is, with its shape and transparency; none when it is on another monitor |
| Multiple monitors | Two or more monitors, one of them left of or above the primary (negative coordinates) | Each index captures its own monitor; the pointer appears only on the monitor it is on |
| Mixed GPUs | A laptop whose monitors hang off different GPUs, or a desktop with an iGPU and a dGPU | `dxgi.adapter` differs per monitor and each one captures (the device is made on the adapter that owns the output) |
| Scaling (DPI) | 125 %, 150 % and 200 % scaling, and monitors with different scaling | Full physical resolution, never the scaled size; the pointer stays at the right place |
| Rotation | Display settings → orientation Portrait (and flipped) during a capture | `dxgi.rotation` says it, the picture is upright and taller than wide, the pointer lines up |
| Mode change (access lost) | Change the resolution during a long capture (`--frames 100000 --seconds 30`) | `dxgi.accessLost` and `dxgi.recreated` count up, the frames go on at the new size, `error` stays empty |
| Secure desktop | Open a UAC prompt (with UAC on) or press Ctrl+Alt+Del during a capture, come back within 30 s | Frames repeat the last picture meanwhile (`dxgi.repeated`), then capture resumes (`dxgi.recreated`); after 30 s away the source ends with "screen capture could not get the display back: …" |
| Lock and sign-in | Lock the session (Win+L) for more than 30 s | The source ends with a reason; it does not hang |
| Full-screen application | Start a game or video in exclusive full screen on the captured monitor | Capture continues or recovers (`dxgi.recreated`); never a frozen picture after it ends |
| HDR | Turn HDR on for the monitor (Windows HD Color) | `dxgi.duplicateOutput1` true and a picture with plausible colours (DXGI tone-maps to 8-bit BGRA); with `DuplicateOutput` only, HDR may be refused ("the desktop mode cannot be duplicated") |
| Unplug a monitor | Disconnect the captured monitor during a capture | The source ends within about 3 s with "the shared display was disconnected" (`--screen-check`: exit status 1) |
| Remote desktop | Capture inside an RDP session, then disconnect it | Capture works in the session; a disconnect ends or pauses it with a reason, never a crash |
| CPU | Task Manager during a 1080p capture at 30 fps | Copy (`dxgi.copyMeanMS`) and conversion (`convertMeanMS`) together well under the frame interval |
| In the client | Join voice on a server and share the screen (or the harness: `video-source screen screen:dxgi:1`, `video-start screen`) | The share starts (no "Screen sharing is not available on this system"), on the primary display unless an index was given |

### Runs

Results go here, newest first: date, machine (Windows version, GPUs, monitors, scaling), the
checks done and what differed from the table.

## Screen sharing hooks for the UI (V-E) and networking (V-D)

- `videoScreenDefaultBackend()`: `Portal` on Wayland (no monitor picker: the portal has its
  own), `X11` on X11 and `DXGI` on Windows (show `videoScreenMonitors()`' list, on the main
  thread; its `index` is the spec's INDEX), `None` elsewhere.
- `videoScreenPortalAvailable()`, `videoScreenX11Available()` and `videoScreenDXGIAvailable()`
  give the reason to show on a greyed **Share screen** button; call them once, not every
  frame.
- `videoOpenScreenPortal(options, &result)` blocks while the picker is open: run it off the UI
  thread, with `options.cancel` for a Cancel button. On `Opened`, save
  `VideoScreenOpenResult_restoreToken` with `Server_setVideoScreenRestoreToken` (also when
  empty); on `Cancelled`, show nothing. `videoOpenScreenX11` and `videoOpenScreenDXGI` open on
  the main thread (they ask SDL for the monitor).
- `Config_videoScreenSettings`: `videoScreenResolutionLimits(resolution)` gives the
  sender's `maxWidth`/`maxHeight`, `fps` the source's rate; the server's caps win.
- A source that ends returns `EndOfStream` (the user stopped sharing; the reason is in
  `VideoSource_lastError`) or `Error`; V-D sends `ClientVideoStop` and shows the reason.
