# Video: Manual Test Kit

For maintainers. Video capture talks to real hardware and desktops that CI does not have:
monitors, display modes, the Windows secure desktop, cameras and compositors. This document
lists the manual checks for each source and records their runs. CI covers the rest: the codec
and engine tests (`client/vpx/vpx_test.odin`, `client/video_test.odin`), the platform-neutral
parts of each source (`client/video_screen_dxgi_test.odin`), and `odin check client
-target:windows_amd64` in `./check.sh`. The design is
`docs/plan/2026-11-29-video-and-screen-sharing.md` (sections 7, 8.2 and 11.3).

Every check below runs without a server: `client --video-capture-check` (see "Video Capture
Check" in `docs/testing-harness.md`) opens one source, grabs frames, prints their size,
format, frame rate and timings, and writes the last frame as a BMP. Sharing through a server
and the call area come with the client networking (V-D) and the UI (V-E).

## Screen Capture on Windows (DXGI)

`screen:dxgi[:DISPLAY_INDEX][@FPS]` (`client/video_screen_dxgi.odin`, #211) duplicates a whole
monitor with DXGI Desktop Duplication. `DISPLAY_INDEX` is SDL's display order, the order the
**Share screen** picker lists: the primary display is 0, then the others in Windows'
enumeration order.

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
haychat-client.exe --video-capture-check --list --sdl
haychat-client.exe --video-capture-check --source screen:dxgi:0@30 --frames 150 --bmp d0.bmp
haychat-client.exe --video-capture-check --sdl --source screen:dxgi:1@15 --frames 60 --bmp d1.bmp
```

Move the mouse or play a video while it captures: an unchanged desktop is delivered again only
every 500 ms (`VIDEO_DXGI_IDLE_REPEAT_MS`), so a still screen reports about 2 fps by design.

### What to Check

| Check | How | Expect |
| --- | --- | --- |
| Monitor order | `--list --sdl` | `sdl-display N` and `windows-monitor N` list the same monitors in the same order (primary first), and each has a `dxgi-output` with the same HMONITOR |
| Each monitor | `--source screen:dxgi:N` for every N, with `--sdl` and without | The BMP shows that monitor; `width`×`height` is its resolution in pixels |
| Frame rate | Move the mouse in circles during `@30`, `@15` and `@5` | `fps` near the asked rate, `gapMaxMS` under about twice the interval, `repeated` small |
| Pointer | Look at the BMP; hover a text field (I-beam, often monochrome), a link (hand) and a window edge (resize arrow); try a custom colour pointer | The pointer is drawn where it is, with its shape and transparency; none when it is on another monitor |
| Multiple monitors | Two or more monitors, one of them left of or above the primary (negative coordinates) | Each index captures its own monitor; the pointer appears only on the monitor it is on |
| Mixed GPUs | A laptop whose monitors hang off different GPUs, or a desktop with an iGPU and a dGPU | `dxgi.adapter` differs per monitor and each one captures (the device is made on the adapter that owns the output) |
| Scaling (DPI) | 125 %, 150 % and 200 % scaling, and monitors with different scaling | Full physical resolution, never the scaled size; the pointer stays at the right place |
| Rotation | Display settings → orientation Portrait (and flipped) during a capture | `dxgi.rotation` says it, the picture is upright and taller than wide, the pointer lines up |
| Mode change (access lost) | Change the resolution during a long capture (`--frames 100000 --seconds 30`) | `accessLost` and `recreated` count up, the frames go on at the new size, `error` stays empty |
| Secure desktop | Open a UAC prompt (with UAC on) or press Ctrl+Alt+Del during a capture, come back within 30 s | Frames repeat the last picture meanwhile (`repeated`), then capture resumes (`recreated`); after 30 s away the source ends with "screen capture could not get the display back: …" |
| Lock and sign-in | Lock the session (Win+L) for more than 30 s | The source ends with a reason; it does not hang |
| Full-screen application | Start a game or video in exclusive full screen on the captured monitor | Capture continues or recovers (`recreated`); never a frozen picture after it ends |
| HDR | Turn HDR on for the monitor (Windows HD Color) | `dxgi.duplicateOutput1` true and a picture with plausible colours (DXGI tone-maps to 8-bit BGRA); with `DuplicateOutput` only, HDR may be refused ("the desktop mode cannot be duplicated") |
| Unplug a monitor | Disconnect the captured monitor during a capture | The source ends within about 3 s with "the shared display was disconnected" |
| Remote desktop | Capture inside an RDP session, then disconnect it | Capture works in the session; a disconnect ends or pauses it with a reason, never a crash |
| CPU | Task Manager during a 1080p capture at 30 fps | Copy (`copyMeanMS`) and conversion (`convertMeanMS`) together well under the frame interval |

### Runs

Results go here, newest first: date, machine (Windows version, GPUs, monitors, scaling), the
checks done and what differed from the table.
