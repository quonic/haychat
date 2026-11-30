# Video: Manual Tests

For maintainers. What CI cannot check about camera video and screen sharing (#89): real
desktops, compositors and devices. The design is
`docs/plan/2026-11-29-video-and-screen-sharing.md` (sections 8.2 and 11.3). V-I (#212) adds
the measurement runs (CPU, latency, loss) here.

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

### The diagnostic

`client --screen-check` opens a screen source with no window and no server, grabs frames and
prints a JSON summary (`--help` lists the options):

```sh
odin build client -out:haychat-client
deploy/build-linux-screencast.sh .        # libhaychat-screencast.so next to the client
./haychat-client --screen-check --list    # the backend, its availability, SDL's displays
./haychat-client --screen-check screen:portal --frames 60 --persist --bmp /tmp/share.bmp
./haychat-client --screen-check screen:x11:0@30 --frames 90 --bmp /tmp/monitor.bmp
```

Exit status 0 means the frames came, 2 that the picker was cancelled, 3 that the share ended
early (the summary's `ended` says why), 1 anything else. `--persist` prints the portal's new
`restoreToken`; pass it back with `--restore-token TOKEN` to check that the desktop does not
ask again. The client itself keeps the token per server in `config.json`
(`servers[].video_screen_restore_token`, see `docs/client-configuration.md`).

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

### Hooks for the UI (V-E) and networking (V-D)

- `videoScreenDefaultBackend()`: `Portal` on Wayland (no monitor picker: the portal has its
  own), `X11` on X11 (show `videoScreenMonitors()`' list, on the main thread), `None`.
- `videoScreenPortalAvailable()` and `videoScreenX11Available()` give the reason to show on a
  greyed **Share screen** button; call them once, not every frame.
- `videoOpenScreenPortal(options, &result)` blocks while the picker is open: run it off the UI
  thread, with `options.cancel` for a Cancel button. On `Opened`, save
  `VideoScreenOpenResult_restoreToken` with `Server_setVideoScreenRestoreToken` (also when
  empty); on `Cancelled`, show nothing.
- `Config_videoScreenSettings`: `videoScreenResolutionLimits(resolution)` gives the
  sender's `maxWidth`/`maxHeight`, `fps` the source's rate; the server's caps win.
- A source that ends returns `EndOfStream` (the user stopped sharing; the reason is in
  `VideoSource_lastError`) or `Error`; V-D sends `ClientVideoStop` and shows the reason.
