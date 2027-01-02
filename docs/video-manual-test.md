# Video: Manual Test Kit

For maintainers. What CI cannot cover of video (#89): real cameras, screens, desktops and
compositors, monitors and display modes, the Windows secure desktop, SDL's camera drivers, and
the measurements (CPU per stream, latency, loss, bitrate, the relay) behind the defaults. CI covers the codec, the engine and
the sources' logic without devices (`client/video_test.odin`, `client/video_camera_test.odin`,
`client/vpx/vpx_test.odin`, `client/screencast`, `client/video_screen_test.odin`,
`client/video_screen_dxgi_test.odin`), and `odin check client -target:windows_amd64` in
`./check.sh` builds the Windows sources. The design is
`docs/plan/2026-11-29-video-and-screen-sharing.md`, sections 7, 8 and 11.3.

This page has the camera (V-F, #209), the screen diagnostics, screen sharing on Linux
(V-G, #210) and on Windows (V-H, #211), and the [measurements](#measurements) (V-I, #212). Every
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
camera (the [test VM](windows-vm.md) has none: there the probe says so and exits).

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
here, with the reason when not, and the monitors with the `index` that `screen:x11:INDEX`
and `screen:dxgi:INDEX` take (on Windows also its monitors and DXGI outputs). Without an
index both screen specs share the primary display.

```sh
odin build client -out:haychat-client
deploy/build-linux-screencast.sh .        # libhaychat-screencast.so next to the client
./haychat-client --screen-check --list    # the backends, their availability, the monitors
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
  pixel by pixel, with the cursor drawn in through XFixes, and the monitor followed through mode
  changes, a move, and off and on again (`client/screencast/monitormock` changes Xvfb's one
  monitor with RandR), also while a capture never stops grabbing.
- `odin test client` (`video_screen_test.odin`, `video_screen_linux_test.odin`): the
  `screen:*` specs, the config keys and the per-server restore token, `screen:x11` as a paced
  source through conversion and the VP9 loopback, through mode changes too, and
  `screen:portal`'s open path (token,
  source type, a stream without pictures, cancel).
- `dev/screencast-pipewire-check.sh` (manual, not in CI: it installs PipeWire in a dev
  container): a private PipeWire and WirePlumber, a stand-in screen cast node
  (`dev/tools/screencast-producer.c`) and a fake portal (`dev/tools/screencast-fake-portal`)
  whose remote is that PipeWire. `client --screen-check` negotiates BGRx, RGBx, NV12 and the
  four formats with 10 bits per colour (`xRGB_210LE` and the like, #429) in shared memory and
  reads the right colours, takes 8 bits when both are offered, follows a size change, ends with
  a reason when the stream stops or the portal closes the session, and is refused a DMA-BUF-only
  stream. Run it after changing `client/screencast` or its native wrapper.

None of these touch the host's PipeWire, the host's portal or a real screen. What follows
needs a real desktop.

### Wayland: GNOME, KDE Plasma, wlroots (Sway, Hyprland)

Check on each, with the desktop's portal backend installed (`xdg-desktop-portal-gnome`,
`-kde`, `-wlr` or `-hyprland`):

1. **Monitor.** `--screen-check screen:portal --persist`: the desktop's picker opens; choose a
   monitor. The summary's `sourceType` is `Monitor`, the size is the monitor's (scaled
   monitors: the size the compositor sends, which may be the physical pixels), `format` is
   `BGRX` or `RGBX` (or `BGRA`), and the BMP shows the monitor. On Sway (`render_bit_depth 10`)
   and Hyprland (`bitdepth, 10`) do it also with the monitor at 10 bits per colour: `format` is
   still `BGRX` or `RGBX`, because HayChat brings the picture down to 8 bits. HayChat does not
   look for HDR: a stream in PQ or HLG would look flat. The cursor is in the picture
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
modifiers), and such a stream fails with a negotiation error (#234). GNOME, KDE, COSMIC, gamescope
and the wlroots and Hyprland portals all offer shared memory too, and niri since 26.12, by their
source code; nobody has tried COSMIC, gamescope or niri.

### X11 (any desktop, or Xorg with a window manager)

1. `--list` names `x11` as SDL's video driver and lists the monitors with their bounds of now,
   from RandR: SDL keeps the old bounds of a monitor that was only moved, or only got another mode.
   Do the same with the client's window open: move a monitor with `xrandr` while the **Share
   screen** picker shows, and the list follows within a second.
2. `screen:x11:N` for each monitor: the BMP shows that monitor only, at its size;
   `usesShm` is `true` on a local display (false over SSH forwarding, which is slower).
3. The cursor is drawn in (XFixes); `--no-cursor` leaves it out.
4. Change the monitor's resolution, rotation and place with `xrandr` during a long run
   (`--frames 100000 --seconds 600`): stderr prints a line per new size, `sizes` lists them, and
   the run goes on with that monitor's picture. Changes of another monitor change nothing but
   the place. Turn the monitor off (`xrandr --output NAME --off`): after 3 s the run ends with
   "the shared monitor was turned off or disconnected, or kept changing; share it again" (exit 3).
   A share opens the monitor that was picked, wherever it is by then. Only when that monitor is off
   by then, or the monitors keep changing at that moment, does it fail, with "the monitors changed;
   share it again".
5. With two monitors, which CI has not (Xvfb has one): rearrange them, swap them and turn the
   other one off; the run goes on with the monitor that was chosen and never shows the other one.
   Share one of two that mirror each other (`xrandr --output A --same-as B`; the list has both): a
   mode change of both
   goes on, and when they are separated or one is turned off, the run ends with "the mirrored
   monitors no longer show the same; share it again" (exit 3), because nobody can tell from the
   same picture which of them was chosen.
6. Without `libXrandr.so.2` the run ends with "the monitor's size changed; share it again"
   (exit 3) when the monitor no longer fits the root window, and the list is SDL's.

## Screen sharing on Windows (#211)

`screen:dxgi[:INDEX][@FPS]` (`client/video_screen_dxgi.odin`) duplicates a whole monitor with
DXGI Desktop Duplication. INDEX is the `index` of `--screen-check --list`, the order the
**Screen** picker lists: SDL puts the primary display first (index 0), then the others
in Windows' enumeration order. Without an index it shares the primary display, which is what
the client shares by default on Windows.

Never run these under Wine on a Linux host: Wine reaches the host's real devices. The
[Windows test VM](windows-vm.md) has a real desktop with one display on a basic adapter; the rows
about several monitors, GPUs, rotation, HDR and full-screen games need a physical machine.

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

**2026-12-24, Windows Server 2025 Standard Evaluation 24H2 (build 26100.32230) in the
[test VM](windows-vm.md)** (#220): one 1920x1080 display on Microsoft's basic adapter (standard VGA,
no GPU), 8 virtual CPUs of a Threadripper 7960X that other work kept busy; the release archive of
`main` of that day with the branch `test/windows-vm`.

| Check | Result |
| --- | --- |
| `haychat-video.dll` | Loads from the release archive. All six tests of `client/vpx` pass on Windows (encode, decode, reading the frame numbers back, conversion and scaling), and so do the client's 676 tests, its video tests among them |
| Monitor order | Passed with the one monitor |
| Each monitor, frame rate | 1920x1080 BGRX, 150 frames at 29.98 fps for `@30` with a moving pointer; the BMP shows the desktop |
| Pointer | Drawn where it is, with its shape. Custom colour pointers were not tried |
| Scaling | At 150 % the frames keep 1920x1080 |
| Mode change (access lost) | Three changes in one capture: it recovered from each by itself, the longest gap was 345 ms, and frames went on at the new size |
| Secure desktop | Ctrl+Alt+Del for 5 s: one `accessLost`, one `recreated`, the frames went on. `error` kept "access denied" after the return; fixed with this run |
| Lock | Locked for more than 30 s: the capture ended after 31 s with "screen capture could not get the display back: …", exit status 1 |
| CPU | Copy 14.6 ms (this adapter has no GPU to copy with), conversion 0.95 ms, together about half of a 30 fps interval |
| In the client | A screen shared from Windows through a server to a Linux client while the resolution changed: 299 of 299 frames decoded, none lost; of three later runs one lost 3 of 272, while the host was at three times its load. Pattern camera and screen both ways, in a public and in an encrypted room, without loss |
| `--camera-probe` | No camera in the VM: it says so and exits cleanly. **A real camera has not been tried on Windows** |
| Not possible there | Several monitors, mixed GPUs, rotation, HDR, unplugging a monitor, exclusive full screen on a GPU, Remote Desktop |

Until this run a sender on Windows spun on one CPU core while it paced a frame's packets, because
Windows rounds short sleeps to nothing; `videoPaceSleepDuration` (`client/video_send.odin`) fixed
that.

**How one frame's fragments leave** (same day and VM, a build that logged every frame;
`synthetic:screen:1280x720@15`, about 100 frames of 8 or more fragments per row, 18 to 27 at the median,
to be spread over 32 ms; the host's load average was 84 to 164 on its 48 threads). A group is what
goes out between two waits; fewer and larger groups are clumps.

| Wait | Condition | Spread (median) | Groups per frame (median) | Largest group (median, 95 %) | A wait lasts longer than asked (mean) |
| --- | --- | --- | --- | --- | --- |
| `Sleep` in whole milliseconds | headless | 32.5 ms | 15 | 2, 5 fragments | 1.3 ms |
| | window minimized | 33.0 ms | 17 | 2, 7 | 1.4 ms |
| | minimized, Windows told to ignore the 1 ms tick | 42.2 ms | 4 | 8, 28 | 10.8 ms |
| High resolution timer | headless | 32.0 ms | 19 | 1, 4 | 0.5 ms |
| | window minimized | 32.2 ms | 19 | 1, 4 | 0.5 ms |
| | minimized, Windows told to ignore the 1 ms tick | 32.5 ms | 18 | 2, 8 | 0.7 ms |

`Sleep` did well only because ENet and SDL both ask Windows for a timer tick of 1 ms. Windows 11
does not promise that tick to a program whose windows are minimized or covered. Minimizing alone
did not take it away in the VM, so the third row asks for it (`SetProcessInformation`,
`PROCESS_POWER_THROTTLING_IGNORE_TIMER_RESOLUTION`). The sender therefore waits on a high
resolution timer now (`client/video_pace_windows.odin`).

## Screen sharing hooks for the UI (V-E) and networking (V-D)

- `videoScreenDefaultBackend()`: `Portal` on Wayland (no monitor picker: the portal has its
  own), `X11` on X11 and `DXGI` on Windows (show `videoScreenMonitors()`' list, on the main
  thread; its `index` is the spec's INDEX), `None` elsewhere.
- `videoScreenPortalAvailable()`, `videoScreenX11Available()` and `videoScreenDXGIAvailable()`
  give the reason to show on a greyed **Screen** button; call them once, not every
  frame. The first one asks the session bus, up to 10 s for each question when it does not
  answer, and cannot be cancelled: only `client --screen-check` calls it, never the UI thread.
- `videoOpenScreenPortal(options, &result)` blocks while the picker is open: run it off the UI
  thread, with `options.cancel` for a Cancel button. On `Opened`, save
  `VideoScreenOpenResult_restoreToken` with `Server_setVideoScreenRestoreToken` (also when
  empty); on `Cancelled`, show nothing. `videoOpenScreenX11` and `videoOpenScreenDXGI` open on
  the main thread (they ask SDL for the monitor).
- `Config_videoScreenSettings`: `videoScreenResolutionLimits(resolution)` gives the
  sender's `maxWidth`/`maxHeight`, `fps` the source's rate; the server's caps win.
- A source that ends returns `EndOfStream` (the user stopped sharing; the reason is in
  `VideoSource_lastError`) or `Error`; V-D sends `ClientVideoStop` and shows the reason.

## Measurements

`./dev.sh live --measure` (`dev/video-measure.sh`, #212; manual, never in CI) measures video
between headless clients through a real server on one host, with the server and the clients
built `-o:speed` as released. It needs only podman and takes about ten minutes, most of it
building. Run it after changing the codec wrapper, the engine, the relay or a video default,
and add a row here.

What it sends: the synthetic sources (`client/video_synthetic.odin`), not the flat test
pattern, which VP9 codes in a few hundred bytes a frame.

- `synthetic:camera:1280x720@30` is YUY2 like a webcam: a detailed background, a textured
  figure drifting across it, and grain on every pixel of every frame.
- `synthetic:screen:1920x1080@15` and `@30` are BGRx like a desktop capture: windows of
  text-like glyphs, a terminal scrolling four lines a second, and a moving pointer.

Both carry their frame index and the capture time (the host's monotonic clock) in luma marks.
The viewer's `video-sink … synthetic` reads them back from each decoded picture.

How to read the numbers:

- **CPU** is in % of one core over a 20 s window, from `/proc/PID/task/*/stat` grouped by
  thread name. At the sender, *capture* is `hc-vcapture`. With the synthetic sources this is
  mostly drawing the picture, so *convert* (libyuv's conversion to I420, timed on that thread)
  is the part a real source shares. *Encode* is `hc-vencode` plus libvpx's `vpx_enc_worker`
  threads; sealing, fragmenting and pacing are on the encode thread too. At a viewer, *receive*
  is `hc-vreceive` (reassembly, decode) plus libvpx's `vpx_tile_worker` threads. *Network* is
  the network worker's increase over the idle window; it opens the datagrams.
- **Latency** runs from the moment the source drew the picture to the moment the viewer's
  decoder put it out: p50 / p95 / max over the window. It leaves out a real camera's exposure
  and transfer, the GUI's redraw (up to one frame at the stream's rate) and the display.
- **Encode** is the encoder's own wall-clock time per frame, libvpx's threads working inside it.
  **Pacing** is how long the encode thread then waited per frame while it spread the frame's
  fragments over half the frame interval. Sealing and sending the fragments and waiting for the
  network worker's lock, on the same thread, are in neither. Runs before #236 have no pacing
  column, and their encode times are of the whole encode call, with all of this in it.

### 2026-11-30, `video-measure` branch (main 7fa6c1a plus #212)

Machine: AMD Ryzen Threadripper 7960X (24 cores, 48 threads, up to 5.3 GHz, frequency scaling
on), 125 GiB, Fedora 45 host on Linux 7.3.6, clients and server in the Fedora 44 dev image
(libvpx 1.15.0, libyuv from 2026-02-13, Odin dev-2026-10:b76605b). Server and clients ran on
the host's loopback in one podman pod. Server settings were the V12 defaults.

**Streams** (one sender, one viewer; the camera also with three viewers):

| Stream | Sent | Encode | Convert | Sender CPU: capture / encode | Decode | Viewer CPU: receive | Latency p50 / p95 / max | Server network thread |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Camera 1280x720@30, 1 viewer | 29.9 fps, 1494 kbps (target 1500) | 15.6 ms | 0.12 ms | 4.4 / 20.4 % | 0.75 ms | 6.8 % | 20 / 24 / 27 ms | +0.2 % |
| Camera 1280x720@30, 3 viewers | 30.0 fps, 1504 kbps | 15.7 ms | 0.12 ms | 4.5 / 20.9 % | 0.76 · 0.82 · 0.84 ms | 7.0 · 7.2 · 7.3 % | 20 / 24 / 30 · 20 / 23 / 28 · 20 / 23 / 27 ms | +0.3 % |
| Screen 1920x1080@15, 1 viewer | 15.0 fps, 2651 kbps (target 3000) | 23.5 ms | 0.67 ms | 1.1 / 13.3 % | 1.65 ms | 6.6 % | 39 / 46 / 48 ms | +0.3 % |
| Screen 1920x1080@30, 1 viewer | 29.9 fps, 2952 kbps (target 3000) | 8.1 ms | 0.69 ms | 2.2 / 20.3 % | 1.25 ms | 10.6 % | 8 / 28 / 32 ms | +0.4 % |

- A 720p camera costs its sender about a fifth of a core to encode. Each viewer needs about 7 %
  to receive and decode it at Full, and three viewers cost the sender nothing more. The
  network workers stay under 0.2 % at both ends.
- The encode column, not the encoder's CPU, sets the latency. In a tight loop a 720p frame takes
  2 ms (the sweep below); here it takes 15.6 ms at 30 fps and 23.5 ms for a 1080p screen at
  15 fps. Most of that is pacing, which this column still included, and not libvpx's threads
  (#236, "encoder threads" below). The busier 30 fps screen has 8.1 ms and the lowest latency.
  Capture to decoded picture is about 20 ms for the camera and 40 ms for a 15 fps screen.
- A screen at 15 fps leaves part of its 3000 kbps unused on this content (2651 kbps).

**cpu-used** (`HAYCHAT_VIDEO_SWEEP=1 odin test client -o:speed
-define:ODIN_TEST_NAMES=client.testVideoSweepCpuUsed` with `HAYCHAT_VIDEO_LIBRARY` set,
`client/video_sweep_test.odin`): six seconds of each synthetic source encoded in a loop.
Encoder CPU per frame is the process's time minus what drawing the source takes; PSNR is
luma, decoded against the source, the marks left out.

| Content, target | cpu-used 5 | 6 | **7** | **8** | 9 |
| --- | --- | --- | --- | --- | --- |
| Camera 720p30, 1500 kbps | 12.6 ms, 41.42 dB | 8.1 ms, 41.33 dB | **6.4 ms, 41.31 dB**, keyframe 14.3 KB | 5.6 ms, 41.15 dB, keyframe 17.6 KB | 4.5 ms, 41.08 dB |
| Camera 720p30, 750 kbps | 9.2 ms, 39.63 dB | 6.9 ms, 39.52 dB | **4.9 ms, 39.41 dB**, keyframe 11.2 KB | 3.8 ms, 39.08 dB, keyframe 13.5 KB | 3.3 ms, 39.08 dB |
| Screen 1080p15, 3000 kbps | 18.8 ms, 33.89 dB | 13.5 ms, 33.13 dB | 10.8 ms, 32.16 dB | **9.9 ms, 32.23 dB** | 8.9 ms, 31.60 dB |
| Screen 1080p30, 3000 kbps | 18.7 ms, 34.21 dB | 11.4 ms, 33.57 dB | 8.6 ms, 33.08 dB | **8.1 ms, 32.88 dB** | 7.2 ms, 32.27 dB |

**Loss** (the camera and the 15 fps screen to viewer B, which drops that share of its video
datagrams, uniformly, for 20 s; then none):

| Stream | Loss | Decoded | Frames lost | Keyframes received | Keyframe requests sent / heard | Mean layer | Waiting for a keyframe | Longest freeze | Back at the top layer |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Camera 720p30 | 1 % | 8.3 fps | 25 | 10 | 11 / 11 | 0.4 | 20 % | 1 s | 10 s |
| Camera 720p30 | 5 % | 1.3 fps | 76 | 4 | 21 / 22 | 0.2 | 90 % | 5 s | 11 s |
| Camera 720p30 | 10 % | 0.3 fps | 98 | 0 | 22 / 23 | 0.1 | 100 % | 19 s | 13 s |
| Screen 1080p15 | 1 % | 1.5 fps | 25 | 4 | 16 / 18 | 0.1 | 60 % | 7 s | 12 s |
| Screen 1080p15 | 5 % | 0.1 fps | 71 | 0 | 21 / 23 | 0.2 | 100 % | 19 s | 12 s |
| Screen 1080p15 | 10 % | 0.2 fps | 85 | 0 | 21 / 23 | 0.2 | 100 % | 19 s | 11 s |

- Keyframe requests alone do not carry video over a lossy link. Losing one fragment of a base
  layer frame loses every frame until the next keyframe, and the keyframe must arrive whole:
  about 12 fragments for the camera and about 100 for a screen. At 1 % the camera falls from 30
  to 8 fps. At 5 % it is frozen 90 % of the time. A screen is mostly frozen already at 1 %. The server's
  coalescing works (one request a second per stream). After the loss stops, the picture
  returns at the next keyframe and the top layer about 10 to 13 s later (two 5 s steps of the
  router's layer choice). This is the case for NACK (the follow-up in design 13), which protocol
  44 added: see the next run.
- The loss is uniform. Real Wi-Fi loss comes in bursts, which may hurt less per lost packet
  and more per burst.

**Bitrate** (an admin sets the kind's cap to half for 15 s, then back; `sentKbps` once a second):

| Stream | Target | Within 15 % after | Sent afterwards: mean (min–max) |
| --- | --- | --- | --- |
| Camera 720p30 | 1500 kbps | 0 s | 1506 (1096–1958) kbps |
| Camera 720p30 | 750 kbps | 2 s | 763 (561–1029) kbps |
| Camera 720p30 | 1500 kbps again | 2 s | 1511 (1379–1691) kbps |
| Screen 1080p30 | 3000 kbps | 1 s | 2899 (1870–3789) kbps |
| Screen 1080p30 | 1500 kbps | 2 s | 1941 (1526–3127) kbps |
| Screen 1080p30 | 3000 kbps again | 2 s | 3000 (2156–4346) kbps |

- The camera follows its target within 2 s and holds it within 2 % on average. A screen at half
  its cap overshoots by about 30 %: scrolling text at 1080p30 needs more than 1500 kbps, and
  libvpx's screen mode lets frames run over. The relay's per-stream bucket (1.5 × the target)
  allowed it here (no drops).
- The first run found a bug. The allocator clamped the loss ceiling to the cap, so after the
  cap went back up the target climbed 5 % every five seconds: the camera was still at 789 kbps
  15 s after its 1500 kbps cap returned. Since #212 the cap limits the target, not the loss
  ceiling, and the target comes straight back (`server/video.odin`, the third row).

**Relay** (A and B each share a 720p30 camera and a 1080p30 screen. Twelve viewers without the
video library watch all four at Full: they reassemble and report but decode nothing, so one
host can run them. Requested egress is 108 Mbps against the 100 Mbps budget.)

- The viewers received 11,596 datagrams and 104.6 Mbps of payload a second, and every stream
  stayed at the top layer. The server's network thread (ENet, the voice and video relays) used
  6.1 % of a core, and the whole process 0.2 % more. V-B's relay benchmark (about 686,000
  datagrams a second at `-o:speed`) puts the forwarding itself under 2 % of a core; ENet's
  sends are the rest.
- The budget was exceeded by about 5 %. Scaling 108 Mbps into 100 lowers each target by 7.4 %.
  The allocator tells a sender only when its target moves by more than 10 % (design 4.3,
  step 5), so the senders kept 1500 and 3000 kbps. Since #238 every cut by the budget's scaling is
  sent, however small; this run is from before that and has not been repeated.

### 2026-12-24, repairs (protocol 44, #223)

`./dev.sh live --measure` before (main 79e3bcd) and after the relay's fragment cache and the
viewers' `VideoNack`s. The same machine as above on Linux 7.3.10, Odin dev-2026-12:709b1cf,
libvpx 1.15.0, everything `-o:speed`. Other work ran on it at the same time: the load average was
13 to 30 during the loss runs before, and 25 to 125 (median 52, of 48 threads) after. That shows
in the streams' encode and decode times (a camera frame 20.2 ms instead of 19.3, 3.5 instead of
2.7), so compare those with the first run, not with each other. It works against the repairs, not
for them.

**Loss** (a uniform share of the video datagrams viewer B receives, for 20 s, and since protocol
44 of the NACKs it sends; one host, so a round trip near zero):

| Stream | Loss | Decoded: before → after | Frames lost | Keyframe requests | Mean layer | Waiting for a keyframe | Longest freeze | Fragments lost / repaired (after) |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Camera 720p30 | 1 % | 5.8 → **30.0 fps** | 24 → 0 | 14 → 0 | 0.3 → 2.0 | 35 → 0 % | 3 → 0 s | 38 / 38 |
| Camera 720p30 | 5 % | 0.8 → **30.1 fps** | 71 → 0 | 21 → 0 | 0.2 → 2.0 | 90 → 0 % | 9 → 0 s | 189 / 189 |
| Camera 720p30 | 10 % | 0.0 → **11.1 fps** | 116 → 5 | 22 → 2 | 0.2 → 0.5 | 100 → 0 % | 20 → 0 s | 190 / 184 |
| Screen 1080p15 | 1 % | 0.6 → **14.9 fps** | 33 → 1 | 20 → 0 | 0.1 → 2.0 | 75 → 0 % | 7 → 0 s | 59 / 58 |
| Screen 1080p15 | 5 % | 0.3 → **14.8 fps** | 69 → 1 | 22 → 0 | 0.1 → 2.0 | 95 → 0 % | 11 → 0 s | 316 / 317 |
| Screen 1080p15 | 10 % | 0.0 → **5.9 fps** | 86 → 5 | 21 → 2 | 0.1 → 0.5 | 100 → 0 % | 20 → 0 s | 307 / 301 |

(A repair counts when it arrives and a loss when its frame is done, so a window's ends can differ
by one.)

**Loss with a longer round trip** (after; `video-delay` hands B's datagrams on that much later,
which is the same to a repair as a round trip that much longer):

| Stream | Added round trip | Loss | Decoded | Frames lost | Fragments lost / repaired | Keyframe requests | Mean layer | Longest freeze |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Camera 720p30 | 50 ms | 1 % | 29.8 fps | 1 | 34 / 33 | 0 | 2.0 | 0 s |
| Camera 720p30 | 50 ms | 5 % | 30.1 fps | 0 | 176 / 176 | 0 | 2.0 | 0 s |
| Camera 720p30 | 50 ms | 10 % | 13.4 fps | 3 | 209 / 206 | 0 | 0.7 | 0 s |
| Camera 720p30 | 100 ms | 1 % | 29.5 fps | 14 | 33 / 18 | 0 | 2.0 | 0 s |
| Camera 720p30 | 100 ms | 5 % | 23.8 fps | 82 | 195 / 107 | 3 | 2.0 | 1 s |
| Camera 720p30 | 100 ms | 10 % | 8.7 fps | 44 | 204 / 153 | 9 | 0.6 | 2 s |
| Screen 1080p15 | 50 ms | 1 % | 15.1 fps | 0 | 61 / 61 | 0 | 2.0 | 0 s |
| Screen 1080p15 | 50 ms | 5 % | 15.0 fps | 2 | 295 / 292 | 0 | 2.0 | 0 s |
| Screen 1080p15 | 50 ms | 10 % | 9.1 fps | 6 | 378 / 369 | 0 | 1.1 | 0 s |
| Screen 1080p15 | 100 ms | 1 % | 13.8 fps | 23 | 51 / 23 | 0 | 2.0 | 0 s |
| Screen 1080p15 | 100 ms | 5 % | 11.9 fps | 66 | 301 / 159 | 0 | 2.0 | 0 s |
| Screen 1080p15 | 100 ms | 10 % | 5.5 fps | 42 | 405 / 260 | 6 | 0.8 | 1 s |

**The repair schedule alone** (`client.testVideoRepairOverARoundTrip` with
`HAYCHAT_VIDEO_REPAIR_TABLE=1`: 60 s of a 720p30 camera on a virtual clock, uniform loss on the
fragments, the repairs and the NACKs, all three layers forwarded throughout):

| Round trip | 1 %: fps, longest gap | 5 % | 10 % |
| --- | --- | --- | --- |
| 10 ms | 30.0, 82 ms | 29.9, 128 ms | 29.6, 217 ms |
| 50 ms | 29.9, 121 ms | 29.5, 238 ms | 29.6, 400 ms |
| 100 ms | 29.4, 298 ms | 26.8, 302 ms | 20.9, 2.6 s |
| 200 ms | 28.9, 670 ms | 20.9, 1.8 s | 14.2, 4.8 s |

- Up to about 50 ms round trip, a camera and a screen keep their full rate at 5 % loss, with no
  keyframe request and no layer lost. Before, 1 % was enough to stop a screen.
- At 100 ms the top layer is not repaired: waiting for it would hold up frames that do not need
  it (`VIDEO_REPAIR_TOP_RTT_MAX_MS`). A lost top layer frame is simply missing, which is most of
  the difference to 30 fps there, and the picture goes on.
- At 10 % the frame rate falls on purpose. The repairs work (184 of 190), but loss before repair
  above 10 % means a link too small for the stream, so the server takes the viewer down to the
  base layer (7.5 of 30 fps, 40 % of the bits). 10 % is the rule's threshold, so these runs
  waver around it. The layers return about 12 s after the loss stops, as before.
- Repairs cost what was lost: about 5 % more datagrams to that viewer at 5 % loss. Over the whole
  run the relay sent 3353 fragments again for 2854 NACKs, and refused 42 parts of them (frames
  not forwarded, above the layer, no longer cached, or over the viewer's budget).
- The loss is uniform and the delay constant. Bursts and jitter on a real link are not measured.

**The same at raised bitrates** (`client.testVideoRepairAtHighBitrates` with the same variable:
60 s, keyframes of 9 times the average frame, which is the most the encoder may make a camera's,
or the largest frame there is). Each cell is frames a second and keyframes. The receiver keeps
what arrived of unfinished frames, at most 3520 fragments; the column before it is an earlier
version that held only three frames of more than 64 fragments. The first two columns have a relay
that keeps every fragment for 300 ms, the third one that keeps 512 KiB of them, as the real one
does.

| Stream | Round trip, loss | Three large frames | Now | Now, relay's 512 KiB | Most fragments held |
| --- | --- | --- | --- | --- | --- |
| 1080p30, 3 Mbit/s (default) | 50 ms, 5 % | 30.0, 1 | 30.0, 1 | 30.0, 1 | 119 |
| 1080p30, 3 Mbit/s (default) | 200 ms, 1 % | 28.6, 2 | 28.6, 2 | 28.6, 2 | 159 |
| 1440p30, 8 Mbit/s, large base frames | 50 ms, 5 % | 29.4, 4 | 29.4, 4 | 29.4, 4 | 316 |
| 1440p30, 8 Mbit/s, large base frames | 200 ms, 5 % | 11.6, 30 | 11.6, 30 | 8.0, 38 | 471 |
| 1440p30, 20 Mbit/s | 50 ms, 5 % | 26.8, 13 | 29.6, 2 | 0.0, 61 | 828 |
| 1440p30, 20 Mbit/s | 200 ms, 1 % | 0.0, 61 | 19.8, 16 | 0.0, 61 | 1163 |
| 1440p60, 40 Mbit/s | 50 ms, 5 % | 2.5, 61 | 59.2, 3 | 0.0, 61 | 1326 |
| 2160p60, 50 Mbit/s | 50 ms, 5 % | 0.8, 61 | 58.8, 4 | 0.0, 61 | 1437 |
| 2160p30, 50 Mbit/s | 50 ms, 5 % | 0.1, 61 | 29.1, 6 | 0.0, 61 | 1408 |
| 2160p30, 50 Mbit/s | 200 ms, 5 % | 0.0, 61 | 0.2, 61 | 0.0, 61 | 3237 |

- In all 36 cases with the 300 ms relay the result is the one without any limit on the receiver,
  since the limit is never reached: 3237 fragments are the most any stream held.
- **At raised bitrates the relay's cache is now the limit.** 512 KiB is 428 full fragments, less
  than one keyframe of the 20 Mbit/s stream (625 here), so a keyframe's first fragments are gone
  before anyone can ask for them. The 20 Mbit/s stream still works at 50 ms and 1 % loss (29.6
  frames a second) and stops at 5 % or from 100 ms on; the 40 and 50 Mbit/s streams stop in every
  case. At 8 Mbit/s only 200 ms with 5 % is worse, at the default 3 Mbit/s nothing is. (Real
  keyframes and a larger cache are in the next section.)

**Relay.** At the 100 Mbps budget (twelve viewers, four streams) the server's network thread took
7.1 % of a core for 98.1 Mbps, against 6.1 % for 99.7 before; the machine was busier. The
benchmark (`testVideoRelayThroughputBenchmark`, `-o:speed`, five runs of each build in turn) gives
604,000 to 615,000 resealed datagrams a second before and 598,000 to 614,000 after: the copy into
the cache costs nothing that shows. The first run after the change found a crash the tests had
missed, a fragment stored exactly at the end of the cache's ring, which only a stream that fills
512 KiB reaches; `testVideoRelayCacheWrapsAtEveryDistance` and
`testVideoRelaySurvivesArbitraryTraffic` now cover it.

### 2026-12-24, keyframes and the relay's cache at high bitrates (#284)

The same machine and versions, on main fe185bbf.

**Keyframe sizes** (`HAYCHAT_VIDEO_KEYFRAMES=1 odin test client -o:speed
-define:ODIN_TEST_NAMES=client.testVideoKeyframeSizes`): each synthetic source encoded for 6 s, with
a keyframe asked for every 1.5 s as viewers that lost frames do. The average frame is the target
divided by the frame rate. The last column is the most the relay must keep: everything of the last
300 ms, headers included, since the newest keyframe. Sizes do not depend on the machine's load.

| Source | Target, Mbit/s | Sent, kbit/s | First keyframe, KB | Later ones, mean KB | Largest, KB | × average frame | Its fragments | Cache needed, KiB |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Camera 720p30 | 3 | 2935 | 23 | 32 | 38 | 3.0 | 32 | 185 |
| Camera 1080p30 | 3 | 2976 | 27 | 49 | 53 | 4.2 | 44 | 209 |
| Camera 1080p30 | 8 | 7694 | 53 | 69 | 81 | 2.4 | 68 | 475 |
| Camera 1440p30 | 8 | 7886 | 59 | 110 | 129 | 3.9 | 108 | 510 |
| Camera 1440p30 | 20 | 18847 | 113 | 122 | 144 | 1.7 | 120 | 1226 |
| Camera 1440p60 | 20 | 19874 | 113 | 122 | 144 | 3.5 | 120 | 1027 |
| Camera 2160p30 | 20 | 19532 | 136 | 236 | 277 | 3.3 | 232 | 1213 |
| Camera 2160p30 | 50 | 46635 | 259 | 266 | 314 | 1.5 | 262 | 2982 |
| Camera 2160p60 | 50 | 49640 | 259 | 266 | 314 | 3.0 | 262 | 2692 |
| Screen 720p30 | 3 | 2647 | 118 | 68 | 118 | 9.4 | 99 | 179 |
| Screen 1080p30 | 3 | 3179 | 126 | 100 | 126 | 10.0 | 105 | 289 |
| Screen 1080p30 | 8 | 6431 | 281 | 213 | 281 | 8.4 | 235 | 480 |
| Screen 1440p30 | 8 | 7904 | 368 | 202 | 368 | 11.0 | 307 | 681 |
| Screen 1440p30 | 20 | 14506 | 679 | 476 | 679 | 8.2 | 567 | 1131 |
| Screen 1440p60 | 20 | 16440 | 679 | 525 | 984 | 23.6 | 821 | 1314 |
| Screen 2160p30 | 20 | 19495 | 944 | 479 | 944 | 11.3 | 787 | 1676 |
| Screen 2160p30 | 50 | 37426 | 1682 | 1193 | 1682 | 8.1 | 1402 | 2027 |
| Screen 2160p60 | 50 | 39885 | 1682 | 659 | 1682 | 16.1 | 1402 | 2677 |

- A camera's keyframes take 2 to 4 average frames, far from the 9 the encoder may use. A screen's,
  which have no such limit, take 8 to 24, up to 0.4 s of the target.
- From 20 Mbit/s on, the 512 KiB the relay kept until now is less than one keyframe of a screen.
  For a camera the keyframe would fit, but not the 300 ms of frames after it. So smaller keyframes
  alone would not have been enough.
- **A 4K screen at 50 Mbit/s starts with a keyframe of 1.68 MB, over the 1 MiB a frame may have**
  (`common.VIDEO_FRAME_MAX_BYTES`), so the sender drops it, and at 30 fps every later one too. The
  last two rows leave them out of the cache needed. That is a fault of its own, which a larger
  cache does not change (#351, below).

**Repairs with these keyframes** (`client.testVideoRepairAtHighBitrates` with
`HAYCHAT_VIDEO_REPAIR_TABLE=1`: 60 s, the largest keyframe of each row above, at 50 Mbit/s the
largest frame that is sent). Each cell is frames a second and keyframes, with 512 KiB → with the
cache by the stream's target (1 × 512 KiB at 3 Mbit/s, 2 at 8, 4 at 20, 8 at 50):

| Stream | 50 ms, 1 % | 50 ms, 5 % | 100 ms, 1 % | 200 ms, 1 % |
| --- | --- | --- | --- | --- |
| Screen 1080p30, 3 Mbit/s | 30.0, 1 → the same | 29.5, 1 → the same | 28.9, 1 → the same | 27.9, 4 → the same |
| Screen 1440p30, 8 Mbit/s, large base frames | 30.0, 1 → the same | 29.8, 2 → the same | 28.8, 1 → the same | 25.6, 11 → 25.8, 9 |
| Camera 1440p30, 20 Mbit/s | 30.0, 1 → the same | 29.2, 5 → 29.5, 3 | 21.9, 11 → 24.6, 1 | 1.4, 61 → 20.4, 13 |
| Screen 1440p30, 20 Mbit/s | 29.6, 2 → 30.0, 1 | **0.0, 61 → 29.3, 5** | 4.0, 52 → 24.1, 1 | 0.0, 61 → 17.4, 3 |
| Screen 1440p60, 20 Mbit/s | 0.0, 61 → 60.0, 1 | 0.0, 61 → 58.9, 4 | 0.0, 61 → 53.2, 1 | 0.0, 61 → 45.0, 3 |
| Screen 2160p30, 50 Mbit/s | 0.0, 61 → 30.0, 1 | 0.0, 61 → 29.1, 6 | 0.0, 61 → 19.6, 1 | 0.0, 61 → 14.0, 23 |
| Screen 2160p60, 50 Mbit/s | 0.0, 61 → 59.9, 1 | 0.0, 61 → 57.0, 10 | 0.0, 61 → 46.2, 1 | 0.0, 61 → 33.4, 11 |

In all 42 cases (also at 100 and 200 ms with 5 %) the result with the new cache is the one of a
relay that keeps every fragment for 300 ms, so a larger one would bring nothing. At 200 ms and 5 %
no stream from 20 Mbit/s on is usable with either.

**Live** (`HAYCHAT_VIDEO_MEASURE_STAGES=6 ./dev.sh live --measure`): a synthetic 1440p30 screen at
20 Mbit/s to a viewer with 50 ms more round trip that drops 1 or 5 % for 20 s. The server runs with
`HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION=60000` and `HAYCHAT_VIDEO_MAX_PACKETS_PER_SECOND=9000`, since the
defaults hold a sender below 17 Mbit/s. "Opened" means that the viewer starts watching with the loss
already there, so that the first keyframe, the largest, comes through it. Two runs of the first two
rows, one of the others, each with the old relay (main fe185bbf) and the new one; the load average was
60 to 180 of 48 threads.

| Case | Decoded, frames a second: 512 KiB | By target | Longest freeze: 512 KiB | By target | Keyframe requests: 512 KiB | By target |
| --- | --- | --- | --- | --- | --- | --- |
| Watching, 1 % | 29.1 and 28.6 | 27.8 and 28.7 | 0 and 0 s | 0 and 0 s | 1 and 0 | 0 and 0 |
| Watching, 5 % | 26.7 and **2.6** | 25.4 and 25.7 | 0 and **16 s** | 0 and 0 s | 2 and **19** | 0 and 0 |
| Opened, 1 % | 27.3 | 27.4 | 1 s | 0 s | 2 | 0 |
| Opened, 5 % | **17.5** | 28.7 | **7 s** | 0 s | 8 | 0 |

- With 512 KiB it is luck: a lost fragment that is not repaired costs a keyframe, and whether that
  one comes whole depends on its size (later ones are about 400 fragments, the first 567) and on
  which fragments are lost. The first run got through 5 % with two requests, the second stood still
  for 16 of 20 s. With the cache by the target no viewer asked for a keyframe in any of the six runs.
- The relay had 198 requests for something it no longer kept in the second run before, and 1 after.
- The simulation above is harder on 512 KiB than the real sender, whose screen sends about 12 Mbit/s
  here between keyframes.
- The frames missing at "by target" are top layer ones: they are not repaired above a round trip of
  60 ms, and the busy machine made it 54 to 79 ms.

**The relay's cost.** `testVideoRelayThroughputBenchmark` (`-o:speed`) takes 792.2 million
instructions instead of 791.8 (0.05 % more), and its median of 40 runs in turn with the old build is
523,000 resealed datagrams a second against 520,000, at a load average of 121. A stream at the
default bitrates has one cache as before, and a viewer 256 bytes less until it first asks for a
repair.

### 2026-12-24, frames that are too large (#351)

The same machine and versions, on main e88b136a. A frame may be 1 MiB (1.05 MB), and 18 bytes less
in an encrypted room. The rate control plans averages, not single frames, so a very detailed screen
starts with a larger one at any bitrate, and one that changes completely makes another.

**The first keyframe of a screen full of small text, before:** 1.39, 2.12 and 3.80 MB for 3840x2160
at 3, 16 and 50 Mbit/s; 0.62, 1.02 and 1.62 MB for 2560x1440 at 3, 8 and 20 Mbit/s. libvpx's limit for
keyframes (`rc_max_intra_bitrate_pct`) left it at 3.80 MB. What helps is a coarser quantizer:

| First keyframe, MB, at quantizer | 8 | 16 | 24 | 32 | 40 | 46 | 52 | 60 | 63 |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Text, 3840x2160 | 5.65 | 4.78 | 4.22 | 3.44 | 2.66 | 2.01 | 1.39 | 0.70 | 0.46 |
| Noise, 3840x2160 | 9.25 | 7.87 | 6.98 | 5.76 | 4.45 | 3.41 | 2.38 | 0.99 | 0.39 |
| Text, 2560x1440 | 2.47 | 2.09 | 1.85 | 1.50 | 1.16 | 0.87 | 0.60 | 0.30 | 0.19 |

An ordinary frame stops at 52, so for 3840x2160 that was not enough. The wrapper now encodes a
picture again, at 52, 60 or 63.

**Live** (`HAYCHAT_VIDEO_MEASURE_STAGES=7 HAYCHAT_VIDEO_MEASURE_SECONDS=12 ./dev.sh live --measure`):
the synthetic 3840x2160 screen at 50 Mbit/s to one viewer that watches from the start. Before, 11 s
of the same with main fe185bbf. The load average was 134 to 157 of 48 threads, which is what holds
the frame rates down; frames a second at 60 fps say nothing here.

| Screen | Room | Before | Now: first picture | Decoded | Keyframes | Encoded again |
| --- | --- | --- | --- | --- | --- | --- |
| 30 fps | Plaintext | No picture, up to 45 Mbit/s sent | 1.0 s | 17.6 fps | 1 of 212 | 1 |
| 60 fps | Plaintext | No picture, up to 34 Mbit/s sent | 1.2 s | 20.0 fps | 1 of 252 | 1 |
| 30 fps | Encrypted | No picture, 130 of 130 frames keyframes | 0.8 s | 15.7 fps | 1 of 187 | 1 |

**The new client with the wrapper from before**, which is what a source build on Windows has until the
next release's DLL (load average 78 to 109): the sender drops what is too large, asks for keyframes
and holds back what nobody could decode, until one fits.

| Screen | Room | First picture | Decoded | Keyframes | Too large | Held back |
| --- | --- | --- | --- | --- | --- | --- |
| 30 fps | Plaintext | 1.6 s | 16.5 fps | 3 of 203 | 2 | 13 |
| 60 fps | Plaintext | 2.6 s | 17.6 fps | 5 of 249 | 2 | 18 |
| 30 fps | Encrypted | 1.5 s | 19.5 fps | 3 of 242 | 2 | 15 |

**What it costs** (`HAYCHAT_VIDEO_FRAME_LIMIT=1 odin test client/vpx -o:speed
-define:ODIN_TEST_NAMES=vpx.testMeasureFrameLimit`, libvpx 1.17.0, the wrapper from before and the new
one side by side, load average 117 to 226 of 48 threads): the first picture, then two seconds in
which every picture is a new one, the worst there is. Target 50 Mbit/s.

| Screen | Picture | First frame: before | Now | Mean encode after it: before | Now | Too large: before | Now | Encoded again |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 3840x2160, 60 fps | Text | 3.81 MB, 215 ms | 0.71 MB, 2 encodes, 305 ms | 110 ms | 87 ms | 120 of 120 | 0 | 0 |
| 3840x2160, 60 fps | Noise | 6.67 MB, 225 ms | 0.66 MB, 3 encodes, 377 ms | 140 ms | 105 ms | 120 of 120 | 0 | 0 |
| 3840x2160, 30 fps | Text | 3.81 MB, 129 ms | 0.71 MB, 2 encodes, 271 ms | 106 ms | 85 ms | 60 of 60 | 0 | 0 |
| 3840x2160, 30 fps | Noise | 6.67 MB, 151 ms | 0.66 MB, 3 encodes, 341 ms | 129 ms | 104 ms | 60 of 60 | 0 | 0 |
| 2560x1440, 60 fps | Text | 2.21 MB, 48 ms | 0.62 MB, 2 encodes, 115 ms | 44 ms | 39 ms | 0 | 0 | 0 |
| 2560x1440, 60 fps | Noise | 3.81 MB, 85 ms | 0.60 MB, 2 encodes, 126 ms | 67 ms | 41 ms | 120 of 120 | 0 | 0 |
| 1920x1080, 60 fps | Text | 1.46 MB, 93 ms | 0.35 MB, 2 encodes, 95 ms | 39 ms | 21 ms | 0 | 0 | 0 |
| 1920x1080, 60 fps | Noise | 2.46 MB, 84 ms | 0.68 MB, 2 encodes, 92 ms | 45 ms | 27 ms | 1 of 120 | 0 | 0 |

- A screen that changes all the time costs less than before, since coarse frames are quicker to
  encode, and nothing of it was encoded again in these runs. At 20 fps, where the rate control has
  more room for each frame, it is one picture in 40 (`testChangingNoiseIsRarelyEncodedAgain`).
- In between are screens that stand still and then change completely: about one encode more for each
  change. A new page of text every 0.7 s made it 2 in four seconds at 30 fps and 5 in three seconds
  at 60 fps, never more than 2 in one second.
- Whatever the picture, it is at most three encodes more in half a second: a tenth more at 60 fps.
- A page that stays sharpens step by step. Letting it do so at once, as soon as the rate control has
  room, made the very next frame too large again, and the page blinked.
- While viewers ask for keyframes twice a second, a page of text at 3840x2160 stays coarse for
  everyone, since each keyframe starts over: a mean error of 18 to 27 instead of 5, and one more
  encode for every second keyframe. One viewer with a bad connection is enough for that.

**How fast a still picture sharpens** (3840x2160 at 50 Mbit/s; how far the decoded brightness is from
the picture's on average, of 255; the numbers do not depend on the machine's load). An unchanged
desktop is 30 frames a second on Linux and one every 500 ms on Windows (`VIDEO_DXGI_IDLE_REPEAT_MS`):

| Picture | Frames | At once | 1 s | 2 s | 3 s | 5 s | 10 s | 20 s |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Text | 30 a second | 27 | 18 | 8 | 5 | 2 | | |
| Text | 15 a second | 27 | 17 | 13 | 9 | 4 | | |
| Text | every 500 ms | 27 | 22 | 22 | 16 | 12 | 10 | 6 |
| Noise | every 500 ms | 40 | 33 | 33 | 29 | 26 | 21 | 15 |

- A frame may be at most six quantizers finer than the last one of the base layer, fewer when that
  one was expensive. By time alone, a frame 500 ms after the last one carried all the detail, was too
  large, and started over: the page stayed at an error of 31 and was encoded three times each second.
- Tried without another frame that was too large: text, noise and faint noise that stay, with 17 ms
  to 10 s between frames, also changing in between, at 8 to 100 Mbit/s.

### 2026-12-24, a page that stops scrolling (#377)

The same machine and libvpx, on main aa0bafdf with #384, load average 103 to 150 of 48 threads. Each
time a page stopped, libvpx encoded it from nothing instead of looking where it had moved to: it
compares a screen with the picture before, but refers to one that is up to four pictures old. The
wrapper now makes it look (`showStaleBlocks` in `client/vpx/native/haychat_video.c`).

A page that scrolls for 16 pictures and stands still for 16, three or four times, at 15 pictures a
second (the client's default for screens). The error is how far the decoded brightness is from the
picture's on average, of 255: the worst one and the mean while the page stood still for the last
time. The errors, sizes and keyframes do not depend on the machine's load.

| Page | Scrolled by | Target | Worst error: before | Now | Mean: before | Now | Keyframes: before | Now |
| --- | --- | --- | --- | --- | --- | --- | --- | --- |
| Text, 3840x2160 | 60 px a picture | 50 Mbit/s | 26.8 | 7.8 | 23.4 | 6.9 | 4 | 1 |
| Text, 3840x2160 | 30 px a picture | 50 Mbit/s | 26.8 | 7.5 | 23.4 | 6.6 | 4 | 1 |
| Text, 3840x2160 | 60 px a picture | 20 Mbit/s | 26.8 | 8.7 | 24.9 | 8.3 | 3 | 1 |
| Text, half the page scrolls | 60 px a picture | 50 Mbit/s | 15.3 | 8.0 | 11.7 | 6.9 | 2 | 1 |
| Text, 2560x1440 | 60 px a picture | 8 Mbit/s | 15.0 | 13.1 | 13.3 | 12.0 | 1 | 1 |
| Text, 1920x1080 | 60 px a picture | 8 Mbit/s | 14.7 | 11.2 | 12.7 | 9.9 | 1 | 1 |
| Text, 1920x1080 | 60 px a picture | 3 Mbit/s | 15.0 | 14.1 | 13.3 | 13.0 | 1 | 1 |
| Photo, 3840x2160 | 60 px a picture | 50 Mbit/s | 2.1 | 2.1 | 2.1 | 2.1 | 1 | 1 |
| Noise, 3840x2160 | 60 px a picture | 50 Mbit/s | 40.2 | 40.2 | 34.9 | 34.8 | 4 | 3 |
| Text, 3840x2160 | 200 px a picture | 50 Mbit/s | 23.5 | 23.2 | 20.5 | 20.3 | 3 | 3 |

- The last two rows are what it does not solve: noise is too large also when it is found again, and
  200 pixels are further than libvpx looks.
- **What else a screen does** is as before. CPU is the encoder's time for a picture, which the load
  makes uncertain by a few ms:

| Screen | Mean error: before | Now | Mbit/s: before | Now | CPU: before | Now |
| --- | --- | --- | --- | --- | --- | --- |
| Stands still, 3840x2160 | 13.44 | 13.44 | 30.6 | 30.6 | 70 ms | 74 ms |
| Stands still, 1920x1080 | 2.77 | 2.77 | 5.4 | 5.4 | 12 ms | 13 ms |
| Scrolls without a stop, 3840x2160 | 16.97 | 16.97 | 45.4 | 45.4 | 199 ms | 207 ms |
| A window moves by 60 px a picture, 3840x2160 | 22.46 | 22.47 | 42.0 | 42.0 | 107 ms | 109 ms |
| A window moves by 60 px a picture, 1920x1080 | 8.88 | 8.80 | 15.5 | 14.9 | 21 ms | 22 ms |
| Another page every 22 pictures, 3840x2160 | 22.38 | 18.67 | 29.1 | 21.1 | 97 ms | 80 ms |

- Comparing the blocks takes 1.05 ms for a 3840x2160 picture and 0.24 ms for 1920x1080, and 1.72 and
  0.35 ms when blocks are changed.
- A window that jumped by 640 pixels in every picture cost 16 % more instructions at 3840x2160.
- Measured again with the merged change (60 pictures of text, 15 and 30 pictures a second, load
  average 28 to 60), in instructions, since the CPU time of the same work differed by -19 to +25 % on
  the busy machine. That is also how large the 23 to 29 % more CPU time were that one other run saw
  for random scrolling at 1280x720:

| Screen | 1280x720 | 1920x1080 | 3840x2160 |
| --- | --- | --- | --- |
| Scrolls in every picture, by up to 640 px | +0.3 to +0.8 % | +0.3 to +1.0 % | +0.3 to +0.5 % |
| Scrolls with pauses | -9 to +0.6 % | -17 to -1 % | +9 %, one keyframe less |
| A window moves over a page that stands still | +0.6 to +1.9 % | +0.4 to +2.5 % | 0 to +4 % |

### 2026-12-24, a noisy camera at a low bitrate (#393)

The same machine and libvpx, on main 557dac8a, load average 60 to 80 of 48 threads (the numbers here
do not depend on it). The noise of a camera in poor light is new in every picture. An ordinary frame
stops at quantizer 52, and there the noise alone could take several times a low target. The sender
then holds pictures back, so the viewers see a few pictures a second. A camera that is behind its
bitrate now gets coarser frames until they fit (`ordinaryCoarsest` in
`client/vpx/native/haychat_video.c`).

The camera is a drawn talking head in front of shelves, 30 pictures a second, three layers, ten
seconds, the first two left out. Sigma is the standard deviation of its noise, of 255 levels; how much
real cameras have was not measured. "Seen" is the PSNR of what a viewer has on the screen at each
moment, late pictures included, against the scene without its noise. A bitrate of up to 1.5 times
the target holds few pictures back, since the sender may send that fast.

| Camera, target | Sigma | Bitrate: before | Now | Pictures a second: before | Now | Seen: before | Now |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 1280x720, 150 kbit/s | 0 | 0.94 x | the same bytes | 30 | 30 | 38.4 dB | 38.4 dB |
| | 3 | 1.04 x | 0.98 x | 30 | 30 | 37.8 dB | 37.8 dB |
| | 6 | 3.5 x | 0.99 x | 10.6 | 30 | 32.8 dB | 35.2 dB |
| | 9 | 7.5 x | 1.00 x | 5.4 | 30 | 30.6 dB | 32.5 dB |
| | 16 | 25.5 x | 2.6 x | 1.8 | 13.5 | 25.2 dB | 27.2 dB |
| 1280x720, 300 kbit/s | 6 | 1.8 x | 0.99 x | 25.1 | 30 | 34.5 dB | 35.4 dB |
| | 9 | 3.8 x | 0.99 x | 11.0 | 30 | 32.1 dB | 33.0 dB |
| | 16 | 12.8 x | 1.3 x | 3.4 | 29.2 | 26.1 dB | 28.2 dB |
| 1280x720, 1500 kbit/s (default) | 0 to 9 | 1.00 to 1.05 x | the same bytes | 30 | 30 | | |
| | 16 | 2.6 x | 1.01 x | 17.4 | 30 | 27.5 dB | 30.5 dB |
| 854x480, 150 kbit/s | 6 | 1.7 x | 0.99 x | 26.4 | 30 | 34.4 dB | 34.9 dB |
| | 9 | 3.7 x | 0.99 x | 11.0 | 30 | 31.9 dB | 32.5 dB |
| | 16 | 12.2 x | 1.3 x | 3.6 | 29.2 | 25.9 dB | 27.9 dB |
| 640x360, 150 kbit/s | 6 | 1.1 x | 1.00 x | 30 | 30 | 34.6 dB | 34.5 dB |
| | 9 | 2.4 x | 0.99 x | 18.6 | 30 | 32.1 dB | 32.5 dB |
| | 16 | 7.2 x | 1.00 x | 6.1 | 30 | 26.4 dB | 28.0 dB |

At 5000 kbit/s nothing changes at any size.

- **It is only the limit.** With each limit from 50 to 63 for the whole time, the best one was the
  lowest that held the target: 53 at sigma 3, 59 at 6 and 62 or 63 at 9 (1280x720 at 150 kbit/s).
- **A higher limit for every camera would cost the others.** With 63 the quiet cameras of the
  next point lost up to 1.6 dB at 150 kbit/s and up to 1.1 dB at 300: libvpx goes by the limit as
  soon as its buffer is a little below what it aims at. So the limit rises only while the camera is
  behind by more than what half a second pays for, by one quantizer for each tenth of a second more.
- **Cameras without noise are as before**: of 300 cases (five scenes, three sizes, 15 and 30 pictures
  a second, sigma 0 and 1, 150 to 5000 kbit/s) 298 were the same bytes. The other two, a plain room
  in 1280x720 at 150 kbit/s, were within 1 % of the size and 0.08 dB. A scene full of fine detail
  that stays where it is counts as noise: 1.19 x the target before, 0.92 x now. So do keyframes twice
  a second at 150 kbit/s: 1.5 to 1.7 x before, 1.1 x now, for 0.8 to 1.7 dB.
- **Screens are as before.** A page of small text in 1280x720 at 300 kbit/s cannot be read at 63
  (15.9 dB, 22.4 dB at 52). Fewer pictures of it are better.
- **Frames that are too large** (#351) are still encoded again at 52, 60 or 63, always coarser than
  the one before. A camera whose ordinary frames are at 60 already goes to 63 at once. There
  3840x2160 pictures of nothing but noise are 0.55 to 0.73 MB, which can be sent.
- After noise that is too much even for 63 the limit is back at 52 about five seconds after the
  noise ends.

**A smaller picture** would do more at such targets. Seen, against the same 1280x720 scene, eight
seconds, scaled down by the client's own scaler:

| Target | Sent as | Sigma 0 | 3 | 6 | 9 | 16 |
| --- | --- | --- | --- | --- | --- | --- |
| 150 kbit/s | 1280x720 | 38.5 dB | 37.9 dB | 35.2 dB | 32.5 dB | 27.2 dB |
| | 640x360 | 38.8 dB | 38.0 dB | 36.0 dB | 34.6 dB | 32.0 dB |
| 300 kbit/s | 1280x720 | 40.0 dB | | 35.4 dB | 32.9 dB | 28.1 dB |
| | 640x360 | 39.5 dB | | 36.3 dB | 34.9 dB | 32.7 dB |

At 1280x720 and 150 kbit/s sigma 6 looks fine, and sigma 9 can be used but is blocky around the eyes;
640x360 is clearly better there. From 500 kbit/s on 1280x720 is better without noise. The client does
not change the size by itself: who has a dark room and a slow line can choose 360p in Settings.

### 2026-12-30, encoder threads (#236)

Are libvpx's four threads the reason that an encode call takes 15 to 24 ms in a call and 2 ms in a
loop? No: the sender's callback runs inside the encode call and spreads the frame's fragments over
half the frame interval there, and the old encode column included that. `encodeTotalUS` no longer
does, and the report has a pacing column. `./dev.sh live --measure`, stages 1 and 2, the same
machine as above, two runs with 20 s windows:

| Stream | Encode: run 1, run 2 | Pacing: run 1, run 2 |
| --- | --- | --- |
| Camera 1280x720@30, 1 viewer | 8.2, 8.5 ms | 13.3, 13.4 ms |
| Camera 1280x720@30, 3 viewers | 9.0, 7.4 ms | 13.2, 13.2 ms |
| Screen 1920x1080@15, 1 viewer | 11.0, 4.2 ms | 21.2, 21.8 ms |
| Screen 1920x1080@30, 1 viewer | 9.9, 9.5 ms | 5.9, 6.1 ms |

The machine was busy with other work (load average 13 to 84 in the first run, 33 to 72 in the
second). That is why most of these encode times are 2 to 4 times those of the sweep below, which ran
in quiet moments; only the screen at 15 fps in the second run is the same as there. The pacing does
not depend on the load.

The encoder's own time by thread count (`testVideoSweepThreads` in `client/video_sweep_test.odin`,
run as the cpu-used sweep above): four seconds of each synthetic source at its own rate, the encode
thread asleep between frames as in a call. Four runs of each setting in a changing order, kept only
when the rest of the machine used less than 12 of its 48 CPUs; the median of the runs. CPU is the
process's, without drawing the source.

| Content, target | 1 thread: p50 / p95, CPU | 2 threads | **4 threads** |
| --- | --- | --- | --- |
| Camera 360p30, 500 kbps | 1.7 / 2.8 ms, 2.0 ms | 1.1 / 2.0 ms, 2.2 ms | 1.0 / 1.7 ms, 2.7 ms |
| Camera 720p30, 1500 kbps | 5.2 / 9.0 ms, 6.1 ms | 3.4 / 5.7 ms, 6.9 ms | 2.3 / 3.9 ms, 7.6 ms |
| Camera 1080p30, 3000 kbps | 11.7 / 20.3 ms, 13.7 ms | 6.7 / 10.6 ms, 13.7 ms | 4.5 / 7.2 ms, 15.4 ms |
| Screen 360p15, 800 kbps | 1.6 / 2.3 ms, 1.8 ms | 1.1 / 1.5 ms, 2.1 ms | 1.0 / 1.5 ms, 2.6 ms |
| Screen 720p15, 1500 kbps | 4.9 / 7.8 ms, 5.7 ms | 3.2 / 7.0 ms, 6.2 ms | 2.1 / 3.6 ms, 7.2 ms |
| Screen 1080p15, 3000 kbps | 9.5 / 16.4 ms, 11.5 ms | 5.9 / 9.7 ms, 11.7 ms | 4.2 / 6.5 ms, 13.1 ms |

The same on a slow machine's terms: the process held to two cores (four hardware threads), with an
endless loop on each of the four. Two runs of each setting, the others below 16 CPUs:

| Content | 1 thread: p50 / p95 | 2 threads | **4 threads** |
| --- | --- | --- | --- |
| Camera 360p30 | 3.5 / 7.7 ms | 5.1 / 11.1 ms | 5.4 / 11.3 ms |
| Camera 720p30 | 16.4 / 27.2 ms | 15.2 / 28.9 ms | 12.5 / 21.5 ms |
| Camera 1080p30 | 31.7 / 50.9 ms | 25.2 / 42.9 ms | 19.6 / 31.2 ms |
| Screen 360p15 | 2.4 / 5.3 ms | 4.4 / 9.2 ms | 4.9 / 8.9 ms |
| Screen 720p15 | 12.7 / 22.3 ms | 12.6 / 27.8 ms | 12.4 / 21.2 ms |
| Screen 1080p15 | 23.6 / 40.7 ms | 22.5 / 40.6 ms | 19.8 / 32.3 ms |

- **The thread count stays min(cores, 4) at every size.** Fewer threads make the calls longer, not
  shorter, from 720p on. Pacing takes half the frame interval, so the encoder has the other half:
  16.7 ms at 30 fps. One thread is past that at 1080p30 in the slowest frames even on this fast
  machine, and on the slow machine's terms its p95 is past the whole interval.
- One thread costs 11 to 30 % less CPU per frame. At 360p that is 0.7 ms a frame, 2 % of a core at
  30 fps, and there it is also quicker when the cores are busy. That is too little for a rule of
  its own.
- Not measured: a real laptop, a slower clock (the loops take time and cache from the encoder, but
  the cores stay fast), and Windows.

### What the numbers say about the defaults

No default changes; the measurements support all of them.

- **Camera 1280×720, 30 fps, 1500 kbps** (V12, and the client's 720p30): sent at the target with
  a fifth of a fast core to encode and 7 % per viewer to decode. A laptop core is two to three
  times slower, which still leaves room for a camera and a screen together.
- **Screen 1920×1080, 30 fps, 3000 kbps** (V12) with the client's `video_screen_fps` 15: at 15 fps
  the encoder needs two thirds of the 30 fps CPU (13 % against 20 %) and gives each frame twice
  the bits, which suits text. 30 fps stays available in Settings → Video and within the
  server's cap.
- **cpu-used 7 for cameras, 8 for screens**: for the camera, 7 is the knee. 6 costs 27 % more
  CPU for 0.02 dB, and 8 saves 13 % but makes keyframes 24 % larger, which hurts under loss
  (above). For screens, 7 and 8 are within 0.2 dB, with 8 slightly cheaper. 6 gains 0.7 to
  0.9 dB for 35 to 40 % more CPU, which is worth trying with real desktops before changing.
- **10 streams per room, 32 per server, 100 Mbps total**: 100 Mbps cost the relay 6 % of a core
  here. Ten 720p cameras at Full would cost a viewer about 70 % of a core to decode. The grid
  shows small tiles at Low (the base layer, a quarter of the frames), so ten cameras are
  realistic.

What the numbers leave open (follow-ups listed in #212's pull request):

- the budget's 10 % slack (fixed by #238);
- the same runs on a laptop and on a physical Windows machine.
