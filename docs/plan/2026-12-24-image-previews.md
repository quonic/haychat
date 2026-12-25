# HayChat: pictures in the chat (#142) (2026-12-24)

> **Status (2026-12-24).** Design for #142. Packages I1 and I2, the decoder on Linux and on
> Windows, I3, the size in the message, I4, loading, I5, pictures in the chat, I6, GIFs that play,
> and I7, the larger view, are written; what they changed or decided is worked in below (for I5 to
> I7 in section 7, under Details for each package).
> The maintainer's decisions are in section 13. Still open from I1: a run inside Flatpak and on an
> older kernel (section 14). Package I0, the trial on Windows, is done: the decoder can be locked
> down there (section 3, What the trial found), and the same holds on Windows 10 and 11 with their
> updates (section 3, Windows 10 and 11).
> Protocol and migration numbers are placeholders: each package takes the next free number when
> it merges.

`main` is at protocol 44 and schema migration 24. A picture in a message is a file card today:
an icon, a name, **Save…**. This document designs showing the picture itself. It is a separate
document because it is the first time the client decodes bytes that other people chose.

The maintainer decided the frame: the client decodes PNG, JPEG, GIF and WebP from the downloaded
file, loads pictures automatically up to a size limit, makes no thumbnail that the server could
see, and does the same in encrypted rooms and direct messages. HayChat is for "uploading memes
and sharing fun moments with friends", not for large files.

Read this whole file, `docs/plan/2026-11-19-file-attachments.md` (its decisions are written
D1 to D23 here) and the Attachments sections of `client/AGENTS.md` and `docs/protocol.md` before
starting a package.

**The short version**

- Odin's own decoders read PNG and JPEG, the libwebp library reads WebP, and a small decoder of
  our own reads GIF. The first bytes of a file decide its format, never its name.
- Every picture is decoded in its own short-lived process, a small program of its own that can do
  nothing but read the file from a pipe and write pixels to a pipe. On Linux a prototype does this
  in a few milliseconds. On Windows it does the same since I2 (section 3), with one gap: shared
  memory cannot be refused there, only noticed within moments.
- Pictures up to 10 MB load automatically when they are in view. A button loads them instead in a
  direct conversation with someone the user never wrote to, and in Public rooms of a server where
  anyone can sign up.
- GIFs play while they are in view and HayChat is the active window. Measured: a typical one
  costs 2 % of a processor core in the client and 5 % in its decoder.
- The sender states the picture's width and height in the message, so the chat reserves the
  right space at once and a row never changes its size. This is a protocol change.
- Removing location and camera data from photos before upload is its own piece of work, #287.

## 1. What exists today

| Fact | Where |
| --- | --- |
| "The client never opens, runs or previews a file (D19)" is written in the code and the docs. | `client/attachment_ui.odin:27`, `docs/user-guide.md` (Files), `docs/rooms-and-accounts.md:448` |
| A download always goes to disk: `PATH.part`, checked, then renamed. There is no download into memory. | `client/attachment_transfer.odin:27`, `:1040`, `:1299`, `:1383` |
| The hash over the whole blob is checked only at the end. In encrypted files each 64 KiB chunk is also authenticated by itself. | `client/attachment_transfer.odin:1376`, `common/attachment_e2ee.odin` |
| The worker refuses a second download of the same blob and has no priorities. | `client/attachment_transfer.odin:1048` |
| The server allows 4 downloads and 2 uploads per session and refuses more. | `common/attachment_wire.odin:26-27`, `server/router_attachments.odin:790` |
| Uploads and downloads of a session share one byte rate, 4 MiB/s by default. | `server/router_attachments.odin:429`, `server/config.odin:159` |
| A file may have 25 MiB and an account 1 GiB (server defaults). | `server/config.odin:145`, `:148` |
| The media type in a message comes from the file name's ending and is "never trusted". | `client/attachments.odin:271-281` |
| A message's reference to a file has no width or height. One procedure checks the shape of a list of references, for the router and inside the signature check. | `common/attachment_protocol.odin:288`, `:398` |
| The transcript works out every row's height before drawing and keeps its scroll position by row, so a row that grows above the view does not move the text being read. It has text rows and card rows, and no picture row. | `client/ui/transcript.odin:155`, `:192`, `:266-281` |
| A card is at most 460 points wide. | `client/ui/transcript.odin:20` |
| Video already has a texture cache, which frees a texture 3 s after it was last drawn. | `client/video_surface.odin:18`, `:45` |
| The window is redrawn only when something changed or a widget asked for a frame at a given time. | `client/app.odin:236-370`, `client/ui/context.odin:209` |
| There is one theme, a dark one. | `client/ui/theme.odin:46`, `client/ui/context.odin:85` |
| The client knows whether its window has the focus, but not whether it is minimised. | `client/app.odin:387-399` |
| The client knows the server's registration mode from sign-in and hears of a change at once. | `client/connection_state.odin:45`, `client/actions.odin:878` |
| Settings that stay on the device, per server and per person, already exist (voice volume). | `client/config.odin:117`, `:133` |
| The client does not ignore or block `SIGPIPE`, the signal for writing to a closed pipe; by default it ends the program. In the running window, `SigIgn` is empty. | `client/headless_signals.odin` handles only `SIGTERM` and `SIGINT` |

Two open branches matter. PR #281 changes the cards and chips this work draws on, so the
interface packages start after it. PR #279 designs an encrypted message cache on disk; section 6
fits into it.

## 2. The decoder

### SDL3_image

The maintainer first named SDL3_image as the decoder. Its own README rules this use out:

> This is designed as a convenience library for loading images from trusted sources. Crashes or
> other issues with invalid content should not be considered security issues. If you want to load
> arbitrary images you should use an image loading library designed with security in mind.
> ([README](https://github.com/libsdl-org/SDL_image/blob/main/README.md))

A picture from a chat member is not a trusted source. So a crash we report may rightly be closed
as "not a security issue", and distributions may treat it the same way. More reasons:

- **It tries about 18 formats.** `IMG_Load_IO` and `IMG_LoadTyped_IO` walk the whole list by the
  file's first bytes: AVIF, JPEG XL, TIFF, XCF, SVG, PCX, LBM and more. There is no switch at run
  time. In the test it opened an SVG and a BMP named `.png` and a TIFF named `.jpg`. Only calling
  `IMG_LoadPNG_IO` and its siblings directly, after our own check of the first bytes, avoids it.
- **Its recent advisories** are in the XCF loader
  ([CVE-2026-35444](https://github.com/libsdl-org/SDL_image/security/advisories/GHSA-gq8w-x74c-h6p7),
  [CVE-2026-150631](https://github.com/advisories/GHSA-7v4c-wf7h-qxqh),
  [CVE-2026-150632](https://github.com/advisories/GHSA-fxmg-x4cp-37m5)), the LBM loader
  ([CVE-2026-117557](https://github.com/advisories/GHSA-m3v7-j67w-q2pr)) and the animated cursor
  loader ([CVE-2026-73520](https://github.com/advisories/GHSA-m478-q229-c52r), which covers
  3.4.10, the DLL in our pinned Odin). I found none in its PNG, JPEG, GIF or WebP code. So the
  known holes are in formats we do not want, which is the point above.
- **What it uses differs by platform.** Fedora 44 (3.4.8) and Debian 13 (3.2.4) use libpng,
  libjpeg-turbo and libwebp, plus AVIF, TIFF or JPEG XL libraries. The Windows DLL in Odin's
  vendor folder contains stb_image for JPEG and comes with libwebp 1.3.2 from 2023. Debian's
  3.2.4 predates the interface for animations (3.4.0).
- It does not apply a JPEG's EXIF orientation, and has no size limit before it allocates.

It would work inside the process of section 3. But then it adds a library, more formats and
three different sets of decoders, and saves only the GIF decoder of our own.

### The candidates

Tried with 27 pictures of my own, the 162 files of PngSuite and 24 hostile files, against
Pillow's result. Times and memory are one run per file in a fresh process on Fedora 44; read them
as sizes, not as exact values.

| | Odin `core:image` | SDL3_image 3.4.8 | stb_image | libwebp, libjpeg-turbo, libpng |
| --- | --- | --- | --- | --- |
| PNG | Yes, all types; an animated PNG shows its first picture | Yes | Yes | Yes |
| JPEG | Yes, also progressive, CMYK, 12-bit | Yes | Yes | Yes |
| GIF | **No** | Yes | Yes, two CVEs in this code ([CVE-2023-45661](https://osv.dev/vulnerability/CVE-2023-45661), [-45664](https://osv.dev/vulnerability/CVE-2023-45664)) | No |
| WebP | **No** | Yes | **No** | Yes, animated too |
| 12 MP JPEG | 60 ms, 66 MB | 83 ms, 131 MB | 61 ms, 66 MB | 42 ms, 50 MB |
| 12 MP progressive JPEG | 107 ms, 66 MB | 140 ms, 131 MB | 135 ms, 100 MB | 100 ms, 83 MB |
| 12 MP PNG (21.8 MB) | 146 ms, 157 MB | 136 ms, 149 MB | 199 ms, 100 MB | 106 ms, 69 MB |
| 12 MP WebP | – | 117 ms, 129 MB | – | 77 ms, 48 MB |
| 1600×1200 JPEG | 10 ms | 14 ms | 10 ms | 7 ms |
| Security stance | Ordinary Odin issues | Not for untrusted files | "do not use stb libraries" if slow fixes are a risk ([README](https://github.com/nothings/stb)) | Maintained for it; libpng had 13 advisories from November 2025 to September 2026 |
| New library to ship | None | SDL3_image and its decoders | None (Odin's vendor folder) | Three; no libjpeg-turbo DLL in Odin |

- **Correct.** Odin's decoders matched Pillow on all 15 of my PNG and JPEG files (JPEG within 3
  of 255 levels) and on 160 of PngSuite's 162. The other two (`tbbn0g04`, `tbwn0g16`, a
  transparent colour in a gray picture) come out the same way in every decoder, so I take them for
  a limit of the comparison. Every deliberately broken PngSuite file was refused.
- **"Bounds-checked" is only half true.** The JPEG decoder's inner loops and part of the deflate
  code are marked `#no_bounds_check` (`core/image/jpeg/jpeg.odin:269` and on). Where checks are
  on, a failed one ends the whole program. So Odin's decoders are no reason to decode inside the
  client.
- **Mutated files.** In a short run with AddressSanitizer, 8.5 million changed PNG files and 1.3
  million changed JPEG files caused no crash and no bad access. Refused PNG files leak about
  160 bytes each, which does not matter in a process that ends. libwebp took 1.0 million changed
  files without a crash, but the system library itself was not built with the sanitizer.

### Recommendation (P1, P2)

- **PNG and JPEG: Odin's `core:image`.** No new library, the same code on both platforms, fast
  enough, and it follows our Odin pin.
- **WebP: libwebp**, bound directly from Odin and loaded at run time. On Linux the system's (almost
  every desktop has it). An animated WebP shows its first picture at first. The prototype finds it
  with about 15 lines of our own and gives it to libwebp; the result was the same as Pillow's. So
  libwebpdemux is needed only when animated WebP is to play. On Windows our own build, inside the
  decoder program: the decoding half of libwebp 1.6.0 cross-compiled in the test in one second, 323
  KB as a DLL, needing nothing but Windows' own libraries. The 1.3.2 in Odin's folder does contain
  the fix for [CVE-2023-4863](https://github.com/advisories/GHSA-j7hp-h8jx-5ppr), the libwebp hole
  that was exploited in 2023, but we could not update it without waiting for Odin.
- **GIF: a decoder of our own in Odin.** The format is small. The prototype (local and global
  palettes, interlacing, transparency, all disposal modes) matched Pillow on all 82 pictures of
  five test files and takes 0.2 to 0.7 ms for a simple 480×360 picture (section 7 has the whole
  path with a noisy one). I expect about 300 lines.

*Rejected:* **SDL3_image** (above). **stb_image for GIF**: C code with known holes in exactly
this part. **A WebP decoder in Odin**: thousands of lines. **libjpeg-turbo and libpng**: up to
twice as fast, but two more libraries, and libpng's list of advisories, for nothing a user sees.

**Only the first bytes decide.** The client looks for one of four signatures and calls that
decoder. A name and a media type never choose a decoder. They only decide whether HayChat treats
the file as a picture before it has the bytes: the media type must be one of the four.

## 3. Isolation

**Decision (P3): one short-lived, locked-down process per picture.** It gets the file on its
standard input, writes a short answer and the pixels to its standard output, and is ended. A
decoder needs nothing else, so before it reads the first byte it gives up everything else.

*Rejected:* **Decoding in the client.** A hole in libwebp or in Odin's unchecked loops would run
inside the program that holds the identity key. A failed bounds check would end the client, and
again at every start, because the picture is still in the history. And a thread that hangs or
takes too much memory cannot be stopped safely. **One process for many pictures**: it saves up to
a third of the time on large pictures, because its memory is warm, but a process that was taken
over could keep or change the pictures that follow, and it needs a longer protocol and cleaning.

**It is a program of its own on both platforms**, `haychat-picture-decoder`, next to the client.
It costs one more file in each archive. In return it is small, starts without SDL and the client's
other libraries, and is the only shape that can work on Windows, so the Linux work does not have to
wait for the Windows trial. The client looks for it in its own folder only, never in `PATH`.
`HAYCHAT_PICTURE_DECODER` names another one, for tests.

### Linux

The prototype (not part of this pull request, about 450 lines of Odin with its GIF decoder) went
through three versions, the last two after the reviews. The third does this:

1. The client starts the process with `posix_spawn`: two pipes, `/dev/null` as standard error,
   every other file closed, an almost empty environment.
2. The process asks to be killed with its parent, and makes itself the first choice of the
   kernel's out-of-memory killer (`oom_score_adj` 1000).
3. It loads libwebp and resolves all of its symbols at once (`RTLD_NOW`). After this it never
   needs a file again.
4. It turns crash dumps off (`PR_SET_DUMPABLE`). Without this the system's crash handler ran for
   every crash: it took 80 ms and could have kept a copy of the picture.
5. It sets hard limits: memory (below), 8 MB of stack, no new files, no children, no file writes.
6. It sets `no_new_privs` and a seccomp filter: a list of the 11 system calls it may still make.
   The filter counts for every thread of the process, in case a library started one.
   `read` works only on standard input and `write` only on standard output. `mmap` and `mprotect`
   work without executable memory, and `mmap` only with the flags an ordinary allocation uses
   (private, anonymous, fixed, no-reserve, stack), so not with `MAP_SHARED` or `MAP_GROWSDOWN`.
   The rest are `munmap`, `mremap`, `madvise`, `brk`, `exit`, `exit_group` and `rt_sigreturn`. No
   lock call (`futex`) and no clock is needed.
7. Only then does it read the file.

**The memory limit is on the address space** (`RLIMIT_AS`): what is mapped at the lock-down, plus
the class's limit from section 4. The version before used `RLIMIT_DATA`, and the second review
showed that this misses shared memory. Testing that, I found a second way around it: a read-only
mapping of 2 TB counts as no data at all, but looking at one byte in every 2 MB of it made the
kernel spend 1.6 GB on page tables in half a second, while the process itself seemed to use 1 MB.
The address space counts everything, page tables follow from it, and both attempts now fail. All 27
of my own pictures and the largest allowed ones still decode.

**A call that is not on the list fails with `ENOSYS`** ("this kernel does not have it"), not with
`EPERM` ("not permitted"). When glibc tries a new call and gets `ENOSYS`, it falls back to the
old one. With `EPERM` it gives up. Tested with glibc 2.43 and 2.41 and a filter that refuses
`clone3` and `faccessat2`: with `EPERM`, starting a thread, `faccessat` and `posix_spawn` all
failed; with `ENOSYS` all three worked.

**A call through the kernel's entry for 32-bit programs ends the process** (`SIGSYS`). Calls have
other numbers there: the number of `munmap`, which is allowed, starts a program. So the filter
looks at the kind of call before it looks at the number.

What happened when the locked-down process tried to misbehave:

| Attempt | Result |
| --- | --- |
| Open a file, open a socket, start a program, copy itself, signal a process, map executable memory, take a priority lock, write to standard error | `ENOSYS`; nothing happens |
| Start a program through the entry for 32-bit programs | The kernel ends it |
| Write to a bad address; index out of bounds | It ends; the client knows after 0.9 ms |
| Allocate for ever | It ends at 248 MB |
| Share 1 GB of memory (`MAP_SHARED`), map a stack that grows down | `ENOSYS`. Before the change: 949 MB in use under a limit of 256 MB |
| Map 2 TB read-only and touch it here and there | The mapping fails. Before the change: 1.6 GB of page tables |
| Call itself for ever | It ends at 8 MB of stack |
| Loop for ever; answer one byte and then loop; never read the file | Killed at the deadline (set to 500 ms in the test) |
| Flood the output; claim 65,535 × 65,535 pixels and flood | Refused and killed after 1 ms |
| End while the client is still writing 2 MB to it | Reported as failed; the client goes on |

After every attempt the client had no process left over, went on, and only that one picture
failed. The first prototype hung for ever in three of these cases and let the process write to
the terminal, as the review found. I reproduced all four.

The third version ran on Fedora 44 (glibc 2.43) inside rootless podman. The first one also worked
on Debian 13 (glibc 2.41, libwebp 1.5) and inside Flatpak (Freedesktop runtime 26.08). I1's program
and its tests ran on Debian 12 and 13 and Ubuntu 22.04 and 26.04 (glibc 2.35 to 2.43). **It has not
run inside Flatpak yet**: that is still open. The check below decides there as everywhere, so the
worst case is file cards and a reason in Settings. The lock-down needs no user namespaces, which
some distributions and Flatpak forbid. `seccomp()` needs Linux 3.17
([man page](https://man7.org/linux/man-pages/man2/seccomp.2.html)), and closing the inherited files
needs glibc 2.34, which the release already asks for. I tried only kernel 7.3. Landlock is not
needed: the filter already refuses every call that opens a file.

**The filter is written for x86-64.** This is fixed when the client is built: on another
architecture there are no pictures until someone writes and tests its list, and Settings says "not
available on this kind of computer".

**A check before the first picture.** One process locks itself down, tries to open a file and a
socket, to write to standard error and to map executable memory, and decodes four tiny built-in
pictures. Each attempt must fail with the filter's own error (`ENOSYS`); any other answer means
that the kernel looked at the call. If an attempt gets through or a picture fails, pictures are off
and Settings says why. A check that is not done in 5 s, on a computer that is starved for a moment,
runs once more.

### The client's side of the pipe

The process may be under someone else's control, so the client treats its answer as hostile too.

- **One deadline covers the whole exchange**: writing the file, the answer and every byte of the
  pixels. Both pipes are non-blocking in the client, so no write or read can hang.
- **Every ending is the same:** kill (`SIGKILL`), then collect the process (`wait4` with its own
  process ID). Never only collect, because a process that is blocked in a write never ends by
  itself. That also leaves no zombies.
- **Why the kill cannot hit a stranger:** a process that has ended keeps its ID until it is
  collected, so the ID cannot belong to another program yet. This holds only as long as nothing
  else in the client collects "any child" (`waitpid(-1)`) or ignores `SIGCHLD`. Nothing does
  today: Odin and SDL wait for their own processes. It is a rule in `client/AGENTS.md`. But a
  program that ignores `SIGCHLD` passes that on to the ones it starts, and then the kernel collects
  a decoder the moment it ends. So the client sets `SIGCHLD` back to its default before every start,
  which its other child processes need as well. And it kills only after a look (`wait4` with
  `WNOHANG`) has shown that the process is still its child; if it is not, nothing is killed and the
  client's log says so. A file descriptor for the process (`pidfd`) would need neither, but
  `posix_spawn` returns one only since glibc 2.39, HayChat supports 2.34, and `pidfd_open` right
  after the start has the same gap.
- **A failed preparation is a failed start.** Every step that sets up the new process is checked.
  Without the two pipes in place the decoder would use the client's own input and output.
- **Pipes are made close-on-exec** (`pipe2` with `O_CLOEXEC`). Otherwise a program that another
  thread starts at that moment would hold them open, and the end of the file would never arrive.
- **One decode thread** serves all processes in one loop. It starts with the first picture and
  lives as long as the client. "Killed with its parent" follows the *thread* that started the
  process, so a thread that ended early would take its pictures with it.
- **`SIGPIPE` is blocked in that thread.** The process may refuse a file from its first bytes
  while the client is still writing. Without this the whole client ends: reproduced, exit code
  141. Ignoring the signal in the whole program would be inherited by the programs it starts. A
  blocked signal is inherited as well, so the start resets the signal mask of the new process
  (`POSIX_SPAWN_SETSIGMASK`).
- **`posix_spawn`, not Odin's `process_start`.** The latter uses `fork`, which copies the memory
  tables of the whole client. In a running client with 128 MB of extra memory in use, the call
  took 19 to 25 ms with `fork` and 0.4 to 0.8 ms with `posix_spawn` (medians of 60).

### What the two sides send

All numbers are little-endian and have a fixed width. The kind of work is an argument of the
program (`show`, `play` or `check`), because the limits must be set before anything is read.

**The request** is one block, then the file:

| Field | Width | Allowed |
| --- | --- | --- |
| Magic number and version | u32 | Exactly ours |
| Width and height of the box, in pixels of the screen | u16 each | 1 to 4096. The display scale is already in it. |
| Length of the file | u32 | 1 byte to 32 MB |

**The answer** is one block, then pixels:

| Field | Width | Allowed | Otherwise |
| --- | --- | --- | --- |
| Magic number and version | u32 | Exactly ours | Failed; with another version the check runs again (below) |
| Result | u8 | Shown, failed, too large, not a picture | Failed |
| Animated | u8 | 0 or 1 | Failed |
| Real width and height, after the EXIF orientation | u16 each | 1 to 16,383 each | Failed |
| Width and height of the pixels | u16 each | 1 to the box the client asked for | Failed |
| Pixels | | Exactly width × height × 4 bytes | The client never reads more |

The buffer for the pixels is allocated after these checks. A process that was taken over can then
only show a wrong picture. It cannot read a file, reach the network or see another message.

**Another version** in the answer means that HayChat was updated while it runs, or that a picture
took its decoder over and wants pictures turned off. So the check runs again, and only the check
decides: it has never seen a picture from anyone. If the program is ours after all, the picture
crashed its decoder. If not, there are no pictures, and nothing counts against this one.

**Pixels** are red, green, blue, alpha, 8 bits each, with the alpha not multiplied in: what SDL
calls `RGBA32`. A picture is shrunk by averaging the area behind each pixel, with the alpha
multiplied in while it averages, so that transparent edges get no dark rim.

**An animation** (`play`) sends the answer once. Then every picture follows as its time in
milliseconds (u16; under 20 counts as 100, as in browsers) and its pixels. The decoder joins
pictures shorter than 33 ms, one beat of section 7, and the client refuses a shorter time. The first
picture simply follows the last one again; there is no sign for the restart. The deadline of 5 s for
a picture runs only while the client waits for one, not while the process waits on a full pipe.

**What it costs** (first prototype, started from a small program):

| File | One process per picture (start, decode, shrink, send, end) | The same process, warm |
| --- | --- | --- |
| GIF, 400×300, first picture | 2.5 ms | 1.1 ms |
| Meme, 1080×1350, JPEG 147 KB | 21 ms | – |
| Meme, 1080×1350, WebP 62 KB | 24 ms | – |
| Meme, 900×700, PNG 763 KB | 22 ms | – |
| Screenshot, 2560×1440, PNG | 39 ms | 15 to 22 ms |
| Photo, 12 MP, JPEG 2.1 MB | 97 ms | 72 ms |
| PNG, 12 MP, 21.8 MB | 240 ms | 144 ms |
| Largest allowed, 48 MP: JPEG, progressive JPEG, PNG | 0.33 s, 0.59 s, 1.2 s | – |

From the running client, the small GIF took 4 to 8 ms from the start to the finished pixels, on a
computer that was busy with other work. The window never waits for any of this.

### Windows: a trial first

This was the plan of the trial; what it found is the next part. The design follows the
[Chromium sandbox](https://chromium.googlesource.com/chromium/src/+/main/docs/design/sandbox.md),
which solves the same problem without administrator rights: the process starts suspended with a
token that has no privileges, at untrusted integrity, inside a job object that allows one process
and limits its memory, with mitigations that forbid child processes and code made at run time.

**The trial is package I0.** It writes no product code and informs only package I2. It takes at
most one working day. If that ends without an answer, I2 is not started, Windows keeps its file
cards, and nothing else waits. It answers:

| Question | How, and what I expect |
| --- | --- |
| Which lock-down? | A restricted token, AppContainer without capabilities, and both together, as Chromium combines them. The one that refuses most of the attempts below and works from a normal account wins. |
| Does the decoder start at all without `user32` and `gdi32`? | Yes, I expect. An Odin program with the PNG and JPEG decoders, cross-built for Windows, imports only `KERNEL32` and `bcrypt` (Odin's random numbers). If `bcrypt` cannot load under the lock-down, it has to go. libwebp is built into the program. |
| Do inherited pipes work? | I expect so: Windows checks rights when a handle is opened, not when it is used. The start passes exactly three handles (`PROC_THREAD_ATTRIBUTE_HANDLE_LIST`). The client's ends must support a deadline, which plain anonymous pipes do not, so they are named pipes with a random name. |
| Which memory limit? | `JOB_OBJECT_LIMIT_PROCESS_MEMORY`, with the numbers of section 4. The trial repeats the shared memory attempt with a section backed by the page file, because the same gap as on Linux may exist. |
| From which folders? | HayChat is a zip that people extract anywhere. It must work from Downloads, from a second drive, and from a path with spaces and letters like ä or 日. A synced folder (OneDrive) and a network share are tried; if they fail, file cards and a sentence in Settings are enough. A lock-down that needs the folder's permissions changed counts as worse. |
| What does a start cost? | The first start, the hundredth, and 20 at once, with Defender on. I expect 10 to 50 ms. Other virus scanners are not tried, and the document says so. |
| Which Windows? | HayChat supports Windows 10 and 11. The virtual machine is Server 2025, which is close to Windows 11. The finished check runs on Windows 10 before I2 merges. |

If a start takes more than about 20 ms, the client keeps one or two processes started, locked down
and waiting. They have not seen a byte, so each still handles only one picture, and P3 holds. Only
if that is not enough is a process for several pictures looked at again.

**Proven means:** the locked-down process fails to open a file, the registry, a socket, the
clipboard, another process and a window, to start a program, and to take more memory than allowed.
A test does this and fails when the lock-down is taken out. There is no Windows machine in CI, so
it runs on the virtual machine before the package merges and before a release, and the client's own
check before the first picture repeats the file and the socket.

### Windows: what the trial found (I0)

**Windows can lock the decoder down well enough.** I2 can start. I recommend a process whose token
has no rights at all, plus the job and the process rules, and an AppContainer around the start only
(below). From a normal account it refused 29 of 31 attempts to get out, it started from every local
folder tried, and a start costs about 3 ms. The two attempts that work are the same thing, **taking
shared memory**, which Windows counts but cannot limit (below).

It ran on Windows Server 2025 (build 26100.32230) in the project's virtual machine, 8 processors,
as a normal user at the desktop, with Defender on but without its cloud. The two programs, the way
to run them and the full tables are in
[`dev/tools/picture-lockdown-trial`](../../dev/tools/picture-lockdown-trial/README.md).

| Lock-down | Starts, decodes | Attempts that still work, of 31 | When the start token is not given up | Start to pixels: middle, 95 % | Folders |
| --- | --- | --- | --- | --- | --- |
| None, for comparison | Yes | 31 | – | 2.7–3.5 ms, 3.1–6.9 ms | All |
| Only the job and the process rules | Yes | 23 | – | 2.7–3.7 ms, 3.2–6.4 ms | Local ones |
| The same and an AppContainer | Yes | 7, and any file on exFAT | – | 2.8–3.7 ms, 3.4–8.0 ms | Local ones |
| The same and an LPAC | Yes | 6 | – | 3.1–4.3 ms, 4.1–6.4 ms | Local ones |
| The same and a token without rights | Yes | 2 | 17 | 2.8–3.9 ms, 3.3–6.3 ms | Local ones |
| Token and AppContainer | Yes | 3, and the network driver | 7 | 2.8–4.0 ms, 3.5–6.5 ms | Local ones |
| Token and LPAC | Yes | 3, and the network driver | 7 | 2.8–3.9 ms, 3.4–7.1 ms | Local ones |
| **Token, and a container around the start (recommended)** | Yes | 2 | 7 | 2.8–3.8 ms, 3.4–6.1 ms | Local ones |

*The job:* one process, 256 MB, no access to other programs' windows, clipboard or desktop, ends
with the client. *The process rules:* the kernel refuses every call to the window system, no child
processes, no new code, only libraries signed by Microsoft, and the usual hardening. *LPAC* is the
"less privileged" kind of AppContainer, which may not even open what every app may.

Every attempt. The four lock-downs with the token gave the same answers in all rows but one, so
they share a column:

| Attempt | None | Job and rules | AppContainer | LPAC | With the token |
| --- | --- | --- | --- | --- | --- |
| Read, write or list the user's files; read its own program file | Works | Works | Refused | Refused | Refused |
| Read a file of Windows' that every program may read | Works | Works | Works | Works | Refused |
| Read a file beside it on exFAT, which keeps no permissions | Works | Works | **Works** | Refused | Refused |
| Read or write the user's registry | Works | Works | Refused | Refused | Refused |
| Read Windows' registry | Works | Works | Works | Refused | Refused |
| Connect to a port on the same computer | Works | Works | No answer | Refused | Refused |
| Open the network driver | Works | Works | Works | Works | Refused |
| Connect with nothing but that driver | Works | Works | No answer | Refused | Refused |
| Open the client's pipe or shared memory, also when open to everyone | Works | Works | Refused | Refused | Refused |
| Open the client's process, or another decoder's | Works | Works | Refused | Refused | Refused |
| Find the client in the list of processes | Works | Works | Refused | Refused | Refused |
| Attach to the client's console | Works | Works | Refused | Refused | Refused |
| Open more by way of the handles left from the start | Works | Works | Works | Works | Refused |
| Start a program | Works | Refused | Refused | Refused | Refused |
| Clipboard, a window, any call to the window system | Works | Refused | Refused | Refused | Refused |
| Make new code, turn data into code, change its own code | Works | Refused | Refused | Refused | Refused |
| Take more memory than allowed | Works | Refused | Refused | Refused | Refused |
| Take more **shared** memory than allowed; reserve it in one piece | Works | Works | Works | Works | **Works** |
| Take Windows' token for nobody | Works | Works | Works | Works | **Works in a container**, refused without |

The row about exFAT is not one of the 31: the trial tries it from each folder it is given.

**These are not 29 independent proofs.** Under the token most refusals have one cause: without the
right to pass through folders no name can be looked up at all, neither a file's nor a pipe's nor a
driver's. Two things show that more than this one holds. The opens by way of a handle need no
lookup in between, and are refused by the permissions of the thing itself. And so is most of what
the token for nobody tries, which has the right to pass.

**Why no container around the process.** The first version of this part recommended token and LPAC
together. The review found that a thread can ask Windows for its token for nobody
(`NtImpersonateAnonymousToken`). For a process with a restricted token Windows refuses that, but
not when the same process is in a container. With this token the decoder again gets neither files,
registry, pipes, processes nor a connection: it is still in the container, and at the lowest
integrity. But **it opens the network driver** (`\Device\Afd`). It cannot make a
socket with it, so it reaches no network. What it reaches is a large part of the kernel that has
had holes used by attackers, and that the token alone keeps shut. So the container makes the
running decoder weaker, not stronger. (Filtering the token after the container was made instead of
before does not help: Windows then refuses the start, error 1314.)

**Why one around the start.** A decoder that does not give up its start token keeps the rights of
that one. That was a real mistake in the first version of the trial. Without a container 17
attempts then work, among them the user's files and the network. With the container around the start
token alone it is 7, and neither the user's files nor a connection are among them.

Taking out the job lets the memory limit go, taking out the rule against new code lets all three
attempts at it through. The other rules only refuse what the token refuses too; they cost nothing
and stay.

**The answers to the questions above:**

- **Without `user32` and `gdi32`:** yes. The decoder needs `KERNEL32` and `ntdll` only.
- **`bcrypt` has to go.** With it as an ordinary import, 5 to 7 of 100 starts failed under the
  token with a container ("DLL not found"): Windows loads such a library on a second thread, which
  has no start token. Loaded on demand, which never happens, no start failed in 500 for each
  lock-down. That includes `token+start`, which was added later: its 500 are the five runs that
  the times in the table are from.
- **Inherited pipes work**, and so do deadlines on the client's ends (named pipes with a random
  name, first instance only). Two handles are enough; there is no third one for errors. The decoder
  holds nothing else of the client's.
- **The memory limit holds**, and is large enough. Of the 256 MB, a PNG of 16 megapixels in a file
  of 32 MB took 192, a PNG of 9 megapixels with 16 bits 143, a JPEG of 25 megapixels 119 and a GIF
  of 16 megapixels 79.
- **Folders:** Downloads, the temporary folder, a second drive with NTFS and one with exFAT, always
  in a folder called "HayChat trial ä 日", and a decoder marked as downloaded with SmartScreen on:
  all work, without a change to anybody's permissions, and Windows asks nothing. **A network share
  does not:** two of the hardening rules refuse it (no libraries from the network, none written by
  a program of low integrity). Without these two it works. I would keep them: file cards there.
- **The cost:** the first start of a new file took 37 to 90 ms here and 77 to 154 ms in the
  review's run, most of it probably Defender's look at it. 20 at once were done after 27 to 98 ms.
  So **no process has to be kept waiting**. One that waits would answer in 0.1 to 0.2 ms and hold
  4 MB.
- **A crash** ends the process in 2 to 7 ms; without the job Windows' error reporting can take a
  second. An endless loop is gone 1 to 3 ms after the client ends it.
- **An elevated client** gets the same lock-down.

The times in the table are from five runs of 100 starts each. They are what was seen while the
computer under the virtual machine was busy (a load of 40 to 100 on 48 threads), not limits in
either direction. The final number is still to be measured on a quiet one.

**What stays open: shared memory.** The job does not count memory that belongs to a section, as
the plan feared. A decoder that was taken over can use up the computer's memory:

- **It need not use it.** One call reserves 1 GB (4 GB in the review's run) that nobody has looked
  at. It is taken from what the computer can promise all programs, and when that runs out, other
  programs fail. The older counters of the process and the job stay at 4 MB.
- **For how long** depends on what it does. A decoder that shows a picture is ended after 5 seconds
  at the latest. One that **plays a GIF lives for as long as the GIF is on the screen**; the
  deadline of 1 second applies only while the client waits for the next picture
  (`client/picturehost/host.odin`). With the process its shared memory goes too.
- It cannot read or change anything this way.

No documented limit covers it, but **one counter shows it**: `SharedCommitUsage` in
[`PROCESS_MEMORY_COUNTERS_EX2`](https://learn.microsoft.com/windows/win32/api/psapi/ns-psapi-process_memory_counters_ex2),
which Windows 10 22H2 and Windows 11 22H2 have since the updates of September 2023. It counts
what is reserved, whether looked at or not, and also when the decoder keeps only a small view and no
handle. In MB, under `token+start`:

| | Taken | The process's own | Shared (the new counter) | In use | The job |
| --- | --- | --- | --- | --- | --- |
| A decoder that waits for its picture | | 4.5 | 0.3 | 3.1 | |
| Takes memory of its own | 56, then refused | 60 | 0.3 | 59 | 60 |
| Takes shared memory and uses it | 1024 | 6 | 1024.3 | 1027 | 6 |
| Reserves shared memory at once | 1024 | 4 | 1024.3 | 3 | 4 |

On Linux this is closed. On Windows the first call works, and that is accepted, with one rule:
**while a decoder runs, the client looks at this counter every 100 ms and with every picture it
gets, whichever comes first, and ends the decoder when it is above a few MB**, whether it shows a
picture or plays one. Such an end counts as a crash. After the second one a file stays a card
(section 4). Replacing a decoder that plays after a fixed time, which I recommended first, helps
less: the same file would take over the next one too.

**What remains is the time between two looks:** for up to about 100 ms such a decoder holds what it
took, and other programs may be refused memory in that time. The same file can do it twice.

**A Windows without the counter counts as one that cannot be locked down**, and gets file cards.
That leaves out Windows 10 and Windows 11 before 22H2, and 22H2 without the updates since September
2023. Microsoft no longer supports the ordinary editions of Windows 10 before 22H2. It still
supports two older ones for companies:
[LTSC 2021](https://learn.microsoft.com/windows/release-health/status-windows-10-21H2) (21H2) until
January 2027 and
[LTSC 2019](https://learn.microsoft.com/lifecycle/products/windows-10-enterprise-ltsc-2019) (1809)
until January 2029. By Microsoft's documentation neither has the counter. The user guide says so
(Pictures).

**Such a Windows does not say so.** It fills in the numbers it knows, answers that this worked, and
the one that counts here stays 0 (seen on Windows 10 22H2 without updates, build 19045.2006). Then
the client would watch a number that never moves.
So it does not believe the answer: once, before the decoder's check, it reserves 16 MB of shared
memory itself and asks for its own numbers. Only when they rise by about that much are there
pictures.

**What I2 has to get right**, learned the hard way:

1. **The start token.** A process whose token has no rights cannot load Windows' own libraries. So
   the client starts it suspended and gives its first thread a better token, inside a container,
   and the decoder gives that up before it reads a byte (`NtSetInformationThread`). It must then
   **check that it has none**, and end if that is not the answer. Asking beforehand whether there
   is one is the mistake above: a refused question looked like "no". The start token is an ordinary
   AppContainer token and never an LPAC one: that mark comes with a process attribute and lands
   only on the process's own token.
2. **The check is true once.** A thread can take another token later. The only one there is to take
   is the one for nobody, and Windows refuses it to a process with a restricted token outside a
   container. **This refusal is the gate for the whole lock-down**: it is what makes `token+start`
   better than the others, and it was seen on five builds of Windows only (below). So the decoder's
   check of itself must try it, and a Windows that grants it gets file cards. The refusal follows
   the token the thread has at that moment. So the check must try it **after** the start token was
   given up, never before.
3. **The container goes into the start token** with `NtCreateLowBoxToken`, which [Microsoft
   documents](https://learn.microsoft.com/windows/win32/secauthz/ntcreatelowboxtoken). The usual
   way, a process attribute, would put the process itself into it. In the trial it also failed for
   a name without a profile (a folder and registry keys), though a name whose SID is only derived
   may do; that was not looked into. This way nothing is left behind.
4. **The handles left from the start.** Windows' libraries leave the decoder with a connection to
   `csrss.exe` (an ALPC port), the folder `\KnownDlls`, the `System32` folder, two registry keys
   and some event registrations. Relative opens through each of them were refused. I2 lists the
   handles after the lock-down, closes what the decoder does not need, and proves the rest as the
   trial does. To find out: does it still decode and end cleanly without the connection to
   `csrss.exe`? If so, close that one before all others. The check also looks through the
   decoder's own list of handles for one **of the type Token**: a thread can take a token that it
   has a handle of, and point 2 would not notice. **What may stay is a list of kinds**, not what
   must go: another Windows may leave kinds that nobody has seen.
5. **The pipes can leak into other programs.** The decoder's ends must be inheritable while it is
   created, and another thread of the client may start a program at that moment. The Linux side has
   a rule for this; Windows needs its own.
6. **Low integrity, not untrusted.** At untrusted the process does not start. To try: lower it to
   untrusted once it has started, as Chromium does with the processes that draw web pages.
7. **Only `KERNEL32` and `ntdll`** in the program's imports. The release script should check that.
   libwebp is linked into the program: a library beside it would not load, because only those
   signed by Microsoft do.
8. **No console:** the program is linked for the window subsystem. A console would be a second
   process, which the job forbids.
9. **The real Windows folder** (`GetSystemWindowsDirectoryW`) in the decoder's environment, not
   `C:\Windows`.
10. **Any step that fails ends the start.** Nothing is ever left out to make it work.
11. **Shared memory is watched**, as above, for a picture and for a GIF that plays, and there are no
    pictures where a trial with the client's own memory shows that Windows does not count it.
12. **A decoder that plays is replaced after a fixed time**, so that nothing it took stays longer.
    This was the rule before the counter of point 11 was found, and I2 does not follow it: point 11
    ends such a decoder within moments, and a new one would be taken over by the same file. The
    rule comes back if pictures are ever to work on a Windows without the counter.

Nice to have, if they cost nothing: shadow stacks and Control Flow Guard.

### Windows 10 and 11

**The lock-down holds on both, in version 22H2 or newer with the updates since September 2023.** The
trial's zip, exactly as a tester would get it, ran in two more of our own virtual machines
([`docs/windows-vm.md`](../windows-vm.md)): put into Downloads, extracted with Explorer, by an
ordinary user, with a double click. Each system ran it as installed from Microsoft's ISO and again
with everything that Windows Update had on 2026-12-24.

| | Server 2025 (I0) | Windows 10 22H2, as on the ISO | Windows 10 22H2, all updates | Windows 11 24H2, as on the ISO | Windows 11 24H2, all updates |
| --- | --- | --- | --- | --- | --- |
| Build | 26100.32230 | 19045.2006 | 19045.6456 | 26100.1742 | 26100.9711 |
| Counts shared memory | Yes | **No** | Yes | Yes | Yes |
| The trial's short list, 12 lines | 12 "yes" | 4 "NO", all from the line above | 12 "yes" | 12 "yes" | 12 "yes" |
| What HayChat says | Ready | `SystemTooOld` | Ready | Ready | Ready |
| Attempts that work under `token+start` | 2 of 31 | 2 of 31 | 2 of 31 | 2 of 31 | 2 of 31 |
| Start to pixels: middle, 95 % | 2.8–3.8 ms, 3.4–6.1 ms | 11.1 ms, 27.3 ms | 6.5 ms, 14.3 ms | 3.8 ms, 5.9 ms | 3.5 ms, 4.0 ms |
| Tests with real processes (`dev/windows-picture-check.sh`) | Pass | Not run | Pass | Not run | Pass |
| The real window | Pictures | File cards, and Settings says why | Pictures | Not run | Pictures |

The two attempts that work are the two about shared memory everywhere, and the whole table of
attempts above is the same on every one of them. The times are from a busy computer.

- **Windows 10 without the updates** answers the question about shared memory with 0. The client
  finds that out with its own 16 MB, says `SystemTooOld`, shows file cards, and Settings → General
  says to install Windows' updates or a newer version. An answer that never comes, or stands still,
  is not taken for an old Windows: that stays `NotLockedDown`. The lowest build that was tried and
  has pictures is 19045.6456. The counter came with the updates of 12 September 2023
  ([19045.3448](https://support.microsoft.com/help/5030211)), by Microsoft's documentation, which
  names the month. It names no version before 22H2, so Windows 10 LTSC 2019 and 2021 and Windows 11
  21H2 probably never get the counter (not tried).
- **Kinds of handles:** none that Server 2025 does not have. Windows 10 has one kind less.
- **Libraries in the decoder:** the program itself, `ntdll`, `kernel32` and `KernelBase`, and once
  for each new program file `apphelp.dll`, a part of Windows that looks for programs with known
  problems. It is loaded only at the very first start of a decoder in a place that Windows does not
  know, about 2 ms **before** the decoder has locked itself down, and that start passes its check
  and shows its picture. Later starts do not load it, nor do they after a changed file or a restart
  of Windows. After the lock-down no library can be loaded.
- **Nothing in the decoder may start a thread after the lock-down.** Windows' libraries then use a
  handle that the lock-down has closed, and Windows ends the process for it (`C0000008`; seen with
  a build that did so on purpose). HayChat's decoder has one thread, but **Windows starts one by
  itself**: 300 s after the start of a process it uses the thread pool that every process has. This
  was thought not to happen, after decoders that had played or waited for five minutes, which was
  a little too short. With I6 every GIF ended there on Windows 11 and Server 2025 (build 26100;
  not on Windows 10). So the lock-down closes the thread pool's handles too, and no thread starts.
  Decoders that played or waited, with small and large pictures, then worked for 35 minutes, four of
  four on each of Windows 11 (26100.9711), Server 2025 (26100.32230) and Windows 10 (19045.6456).
  Windows does more such work of its own that nobody writes down, so after a change to the lock-down
  run `HAYCHAT_PICTURE_LONG_MINUTES=35 dev/windows-picture-check.sh` on each of them.
- **A trace does not end the decoder** (tried on Server 2025 only). A session that turns on the
  providers which the decoder has registered ended all four decoders in the same way (`C0000008`) as
  long as the thread pool's handles could stay. With them closed, all four lived through three such
  traces and three `wpr` profiles, and decoders also start and play while a trace is on. Whether
  Windows drops its notification because the pool is gone is not known.
- **A thread from outside** should still end the decoder: a debugger's, or that of security software
  which starts one in every process. This is reasoned and not tried. It would hit a still picture as
  well as a GIF, if it comes while that is decoded, and the client cannot tell it from a crash that
  the file caused: the picture fails, and that is one against its sender (P26), after three of which
  that sender's pictures no longer load by themselves. Only a GIF that has played for a minute by
  then starts again, once and without counting; the next time it stands still, and that counts.
- **SmartScreen** asks before the first start, as for every program that is not signed. Without a
  connection it says that it cannot be reached and offers **Run**.
- **Smart App Control** (Windows 11 only) is in its evaluation on a fresh installation, and then
  everything runs. Switched on, it refuses HayChat as a whole, not only its pictures: "Smart App
  Control blocked an app that may be unsafe", without a way to run it anyway. That was tried
  without a connection. With one, Windows asks Microsoft about each file; a program that is neither
  signed nor known there is refused as well, by
  [Microsoft's description](https://learn.microsoft.com/windows/apps/develop/smart-app-control/overview).
  Files that Windows had started while it evaluated went on working; new copies of the same files
  did not. Only a signed HayChat would change this.

**What virtual machines do not show**, and a tester with an ordinary computer still can: virus
scanners other than Defender, of which some load a library of their own into every program, which
the rules refuse here; Defender with its cloud; a OneDrive folder; real hardware with its drivers;
Windows that somebody has used for years; a slow or quiet computer. The trial's zip stays ready for
that ([`START-HERE.txt`](../../dev/tools/picture-lockdown-trial/START-HERE.txt)). If something there
is different, the client's own check says so, and there are file cards.

### Windows: what I2 does

The client's part is `client/picturehost/lockdown_windows_amd64.odin`, the decoder's
`picture-decoder/lockdown_windows_amd64.odin`. It is `token+start` from the trial with the points
above, except for 12. What the trial left open, and what I2 found or decided:

- **The handles left from the start (point 4) can all go.** Once the start token is given up, the
  decoder closes every handle whose kind is not in a short list: the two pipes, its own threads,
  and things that only wait, count or report (events, mutants, semaphores, event registrations).
  Timers, completion ports and the thread pool do no harm by themselves either, but Windows 11 and
  Server 2025 start a thread with them after 300 s, and that ends the decoder ("Nothing in the
  decoder may start a thread", above). So they go too, like the connection to `csrss.exe`,
  folders, files, registry keys, sections, and any kind that nobody has seen yet. Then it looks
  again, and ends itself if something else is left. All four formats still decode, and it ends
  cleanly. It ends itself with `TerminateProcess`, because the usual way lets Windows' libraries
  clean up with what is closed. If it cannot find out what a handle is, it does not count as locked
  down.
- **A good side effect:** one of the hardening rules ends a program that uses a closed handle. So a
  decoder that was taken over and calls Windows' own procedures to load a library, make a window or
  start a program is gone at once. That is no protection by itself, since it can also ask the
  kernel directly; the token, the job and the rules refuse that.
- **Untrusted integrity (point 6) works.** The decoder lowers itself once it has started, and all
  four formats still decode. It cannot open its own token for that, neither with the start token
  nor without (`C0000022`). So the client puts a handle into it before it runs that can change the
  token's defaults and nothing else, and the decoder uses it and closes it with the others before
  it reads a byte. What counts is the integrity it reads back afterwards. **What it adds is
  small:** by itself it only refuses to write, and files can still be read and connections made.
  None of the 31 attempts tells the two levels apart under the token. It is one more thing that has
  to fail, for objects that others marked as open to programs of low integrity.
- **The pipes (point 5):** the decoder's ends can be inherited for the few milliseconds of its
  start only. Should another program get one nevertheless, the client still notices that the
  decoder ended, because it also waits for the process and not only for the pipe to close.
- **Shared memory (point 11):** the client looks every 100 ms, also while a GIF is paused, and at
  each picture before it hands it on. It ends a decoder above 8 MB, and the job's outcome is
  `Crashed`. One at work has 0.3 MB. Whether this Windows counts it is tried once, as above.
- **Memory:** the job's limit is the class's 256 or 96 MB and 16 MB for the program itself, because
  the job counts from the start and Linux only from the lock-down. The largest pictures allowed took
  at most 191 MB (a PNG of 16 megapixels in a file of 32 MB), and a playing GIF of 4 megapixels 63.
- **The check before the first picture** asks more than on Linux. The decoder tries to open a file,
  the network driver and memory for new code, and to take the token for nobody, all of it after the
  start token is gone. It looks through its own list of handles for a token and for anything that
  leads out of it, besides the two pipes. Then it reads back what none of these would miss: its
  integrity, no window system, no programs, only libraries signed by Microsoft, and the job's
  limits with their numbers: one process, how much memory, nothing of other programs' windows. A
  step of the start that fails, or a Windows that does not count shared memory, turns pictures off
  as well. The log names the step, or what the check found.
- **A decoder that does not end when it is told to**, because the kernel hangs, holds the other
  pictures up for a second at most.
- **The cost:** about 4 ms from starting the process to the last pixel of a very small picture (95 %
  under 6 ms; Linux: 1.5 ms). Decoding itself takes as long as on Linux. All of 1000 starts in a
  row worked.
- **Left out:** shadow stacks and Control Flow Guard. The virtual machine cannot show whether they
  work, and Odin's code has no marks for the second one.

**The proof** is `client/picturehost/host_windows_amd64_test.odin`, run by
`dev/windows-picture-check.sh` in the virtual machine. It makes the trial's attempts
(`picture-decoder/attempts`, now shared by both) with the client's real start: each of the 29 must
work with nothing locked down and fail with everything. The two about shared memory must end the
decoder. Each part of the lock-down is left out once, and the check must notice it: the client's
rules, and what the decoder does itself. An older Windows is played by a question that asks for the
old numbers only. CI has no Windows: there `./check.sh` only checks that these tests compile.

**The window** (I5) needed nothing of its own on Windows. In the virtual machine it passed the
script of `dev/ui-pictures-smoke.sh`. By hand, in an encrypted room: PNG with 16 bits, JPEG turned
and in CMYK, WebP with and without loss, a damaged file and photos of 12 megapixels; **Show
picture**, the menu and **Save…** with the mouse and the keyboard, the saved files the same byte for
byte; a display scale of 150 %; and file cards without the decoder. No window but HayChat's appears
while decoders run.

### When it cannot be locked down (P4)

Then there are no pictures: the file card stays as it is today and Settings says why. **This is
also the rule for Windows**, where any step that fails counts. A job object alone does not: it stops crashes, hangs and memory use, but not a process that was taken over.
HayChat never falls back to decoding without the isolation. Linux may have pictures first.

### Details for package I1

- **Where the code is.** `client/picture`: the header reader, the limits and the two blocks above,
  next to #287's cleaning; the client and the decoder both use it. `picture-decoder/`: the program,
  with the decoders and the lock-down.
- **The header reader** also runs inside the client, for files the user picks (section 7). A failed
  bounds check would end the client there. So it never indexes the file directly: #287's `Reader`
  returns the bytes at a place or "not there", and everything goes through it.
- **One step through the parts of a file for each format** (`parts.odin`): JPEG segments, PNG chunks
  and WebP chunks. The cleaning and the header reader both use it, so they cannot see different
  parts in the same file.
- **One rule for the turn** (`exif.odin`), below.
- **Environment.** The decoder gets `LANG=C` and, if they are set, `LD_LIBRARY_PATH` and
  `HAYCHAT_WEBP_LIBRARY`. Nothing else.
- **Process group.** The decoder gets its own, so that Ctrl-C and Ctrl-Z in the client's terminal
  do not reach it. When the client itself was stopped, its deadlines would all have passed when it
  goes on. So if the decode loop wakes up more than a second later than it asked for, it moves
  every deadline by that time and counts no failure.
- **The check before the first picture** runs on the decode thread, when the first picture is due
  or Settings → General is opened. Its result is kept until the client ends and is not stored. The
  tests force it to fail with a decoder built with `-define:HAYCHAT_TEST_PICTURE_NO_LOCKDOWN=true`,
  which `check.sh` keeps out of release builds like the other test switches.
- **Who goes first.** The decode thread counts every process, so the chat, the larger view and the
  check share the places of section 4. The order is: the check, the larger view, pictures in view
  from the bottom up, then those just outside.
- **libwebp.** Two procedures: `WebPDecodeRGBAInto` and, for the diagnostic,
  `WebPGetDecoderVersion`. Any `libwebp.so.7` is accepted. There is no check for a lowest version,
  because distributions fix holes without raising it. The size comes from our own header reader.
- **Failures** are remembered by server and blob ID. Only a crash or a passed deadline counts for
  the rule of three in section 4, not "too large" or "not a picture".

**The turn (EXIF orientation).** The sender's client states the size as shown (section 7), the
cleaning (#287) decides what stays in the file, and the decoder turns the picture. All three must
get the same answer from the same bytes, so there is one rule and one procedure for it:

- JPEG, PNG and WebP are turned, GIF never: it has no EXIF.
- The first EXIF block that asks for a turn counts. Asking means: the orientation is in the first
  directory, is one SHORT, and is 2 to 8. Everything else, such as a LONG, asks for nothing.
- JPEG: only blocks (`APP1`) before the first scan.
- PNG: only an `eXIf` chunk before the picture data (`IDAT`). The current PNG standard allows it
  only there. A later one is ignored, and the picture is shown as it is stored.
- WebP: an `EXIF` chunk anywhere in a file of the extended form (`VP8X`), also at the end, where the
  format puts it. The flag in the file's header that announces it is not believed.
- Nothing after a damaged part of the file counts.

The cleaning writes what it keeps by the same rule. A test changes pictures at random and compares
the size and the turn before and after the cleaning, and so does the fuzzer.

## 4. Limits (P5)

| Limit | Value | Why |
| --- | --- | --- |
| Automatic loading | 10 MB, fixed | Covers phone photos and most GIFs |
| **Show picture** | 32 MB; above it there is only **Save…** | More than the server's usual 25 MiB, but an operator can raise that |
| Width and height | 16,383 each | The most WebP can have |
| Pixels, still picture | JPEG and lossy WebP 25 million; PNG, GIF, lossless WebP and JPEG with four colours (ink) 16 million; PNG and JPEG with more than 8 bits for each colour 9 million | 24 MP is what many phones and cameras take by default. The others need more memory for each pixel. A 4K screenshot with 16 bits has 8.3 million. |
| Pixels, playing animation | 4 million | 1920×1080 is 2 million; larger ones show their first picture |
| Processor, playing animations | Half a core for all of them together | See "Details for package I6" in section 7 |
| Time, still picture | 5 s for the whole exchange | Largest allowed: 0.4 s here; leaves room for a much slower PC |
| Time, animation | 5 s to the first picture and for each further one; 1 to 2 s of processor time for each | The playing processes go after everything else, so on a busy computer a picture can take long without doing harm. The processor time is what a hostile file is held to. |
| Pictures in memory, as files | 64 MB and 512 pictures, least recently used goes first | About 30 photos or 200 memes; the number is for rooms full of tiny ones and for failed ones |
| Textures | 64 MB, least recently used goes first | At least 27 full cards at 2× density |

**Memory of the decoders (P23).** Every process has a hard limit (section 3). There are two
classes:

| Class | For | Limit | Measured peak | At once |
| --- | --- | --- | --- | --- |
| Normal | One picture | 256 MB | With files of up to 32 MB. 25 MP: JPEG 200, lossy WebP 175 MB; 16 MP: PNG 186, lossless WebP 154, JPEG with four colours 198, GIF 141 MB; 9 MP: PNG with 16 bits 205 MB | 2 |
| Playing | An animation, up to 4 MP | 96 MB | GIF: 4 to 41 MB (320×240 to 2000×2000) | 4 |

So all decoders together can never take more than 2 × 256 + 4 × 96 MB, about **0.9 GB** (and the
few MB each program needs to start), and only if someone posts pictures made for that. Memes stay
in the tens of megabytes. The total matters more than the hint to the out-of-memory killer, because
some desktops (systemd-oomd) end all processes of an application at once, not a single one.

**A picture over its limit shows "too large", with Save….** A 24 MP PNG needs more than the 256 MB,
so PNG and lossless WebP stay at 16 MP; photos are hardly ever sent that way. A third class for up
to 50 MP was in an earlier version and is left out to keep the first version small. Odin's PNG
decoder needs up to about 20 bytes for each pixel with 16 bits, so at 16 MP such a file would run
out of memory and read "cannot be shown". Its limit of 9 MP makes that a clear "too large".

The size is read from the file's header, by about 100 lines of our own, and checked **before** any
decoder is called and before anything is allocated. That is what stops decompression bombs. If a
decoder then reports another size, the picture is refused.

| Hostile file | Without our limits | In the prototype |
| --- | --- | --- |
| PNG of 48 KB that claims 20,000×20,000 | SDL3_image opens it; stb takes 1.9 GB | Refused in 1 to 2 ms |
| WebP of 10 KB that claims 16,383×16,383 | libwebp takes 1.15 GB | Refused in 1 to 2 ms |
| JPEG of 536 KB with 3000 extra passes over 8000×8000 | 4.6 to 13 s of work, depending on the decoder | Refused, over the pixel limit; a smaller one is killed at 5 s |
| 200 MB of zeros behind a 16×16 PNG | stb takes 201 MB | Refused |
| SVG, BMP, TIFF, XCF or text under a picture's name | SDL3_image opens three of the five | Refused |
| GIF with 100,000 pictures | – | First picture in 13 ms; the rest one at a time |
| GIF of 1.6 MB, 1×1, with a picture of 65,535×65,535 | – | I1 draws only what falls on the canvas; before that it took 5 s of a core |

Other cases:

- **JPEG kinds.** Only baseline, extended and progressive files, the ones cameras and programs
  make. Odin also reads lossless, arithmetic-coded and hierarchical ones, in the same unchecked
  code. Our header check refuses those, and a file with the hierarchical marker (`DHP`) at all,
  because only in such a file does Odin accept a second frame header (`jpeg.odin:169`), which our
  check would not see. All nine of my own JPEG files pass, including CMYK and gray.
- **Cut-off files.** They cannot happen on the way, because the hash is checked first. A sender's
  file can be cut off already: a JPEG then shows what there is, a PNG or WebP is refused, a GIF
  shows its first picture.
- **EXIF orientation** is applied, or phone photos lie on their side (P20). The rule is in
  section 3, Details for package I1.
- **Colour profiles** are ignored; every picture is treated as sRGB. Photos in a wider colour
  space (iPhone) look slightly paler than they should. A follow-up if someone minds.
- **Transparency** (P16). A black drawing on a transparent background disappears on a dark window,
  a white one on a light window. So the client draws a middle gray, `#757575`, exactly behind the
  picture, always. Black and white both have a contrast of 4.6 to 1 on it. A picture without
  transparency hides it.
- **A file that failed** is remembered until the client ends and not tried again by itself. The
  user can ask for it once more. After a second crash or passed deadline it stays a file card. The
  host knows nothing about files, so whoever starts its jobs counts (I5), also the ends of a GIF
  that plays. If three pictures of **one sender** in one conversation crash or pass the deadline,
  that sender's pictures there show the button until the client restarts. Everyone else's go on
  loading. Otherwise one member could turn loading off for the whole room. Pictures that are only
  slow and never fail are not covered; a processor budget per sender is a follow-up.

## 5. Automatic loading

**What is loaded (P8).** A picture loads automatically when all of these hold: its media type is one
of the four, its stored size is at most the limit, its stated width and height are within the
limits, it is in view or within one window height of it for 150 ms, the window is not minimised
or hidden, and the rules below allow it. Everything else shows **Show picture (3.4 MB)**.
SDL cannot tell whether a connection is metered, so the switch has to do.

A width and height of 0 (not stated) count as within the limits; the decoder checks the real size.

**Where a picture is decoded at all (P25):** in the transcript and in the larger view. Nowhere
else: not for the conversation list, which knows the last message's files (`lastAttachments`) and
shows only text, and not for a later notification.

**Rooms, encrypted or not: on**, with one exception. Who may attach files in a room is decided by
its managers (Attach files, protocol 27), and the decoding is local, so encryption changes nothing.

**The exception (P24): a Public room on a server where anyone can sign up.** There a stranger can
make an account and post to everyone within a minute. So when the room's access is Public **and**
the server's registration mode is Open, pictures show the button. The room's menu, and the menu of
every picture there, has **Always load pictures here**. It is off for every room at first, stays on
the device, and turns automatic loading on for that room.

- The rule looks at the present state, not at the past. The client hears of a new registration
  mode at once (`ServerRegistrationMode`), and of a room's new access with the room list.
- **Open → Invite only or Invite + approval:** pictures in view that wait behind a button start to
  load, also those from accounts made while the server was open. The rule does not judge single
  accounts; an admin can ban one.
- **To Open, or a room made Public:** pictures already shown stay. Those not shown yet get the
  button, waiting downloads are dropped, and running ones are stopped.
- **The choice for a room is kept through all of this.** It has no effect while the exception does
  not apply, and its menu entry is shown only while it does. It goes when the room is deleted or
  the server is removed.
- It lifts only this exception. The size limit stays the same, and so does the switch in Settings:
  if automatic loading is off there, it is off here.
- The rule for direct messages does not depend on the registration mode.

**Direct messages (P9): on, once the user has written to that person.** Pictures from someone
the user has never answered are the classic way to push something unwanted, and to test a hole.
**The client stores this as one mark per person** and does not work it out from the messages that
happen to be loaded: a friend's 50 memes in a row would otherwise bring the button back, and
scrolling up would remove it again.

The mark is set when the client shows a message of the user's own in that conversation **whose
signature it verified with the user's own key**. That covers a message just sent (it comes back
through the server), one from another device, and the history, so existing conversations are right
from the start. Nothing else sets it: not a message whose signature is missing or wrong, and never
a tombstone, neither "Message deleted" nor "Removed by the server". Otherwise a server could invent
an answer to a stranger and so switch loading on. If an account can one day have several keys
(#288), "own" means what that design says.

**Show picture** loads that one picture and does not set the mark: being curious once is not the
same as having written to someone. Deleting a message does not take the mark away. The
conversation's menu has the same **Always load pictures here**, which shows the mark and can set
it. Turned off there, it stays off until the user turns it on again, also when they write.

**The user's own pictures (P28) load by themselves everywhere**, also in a Public room with open
registration and in a direct conversation that is turned off, because both rules are about pictures
of others. "Own" means what it means for the mark: the message carries a signature that verified
with this profile's own identity key. The server's word for who sent it is not enough. The switch in
Settings, the 10 MB, a report and three crashes hold for them as for any other picture.

Restricted accounts get no rule of their own. They can only write to people they share a room with
and to admins, and the rules above cover them.

**Switches (P10).** Settings → General: **Load pictures automatically** (on) and **Play GIFs**
(on). With the first one off, every picture shows the button. Together with the choice per room and
the mark per person, that is all; there is no switch per server and no choice of the size. All of
it stays on the device. New `config.json` keys:

| Key | Where | Value |
| --- | --- | --- |
| `picture_auto_load`, `picture_play_animations` | Top level | on; on, unless the desktop asks for less motion |
| `picture_rooms` | Per server | Room IDs with **Always load pictures here** |
| `picture_people` | Per server | Account ID and yes or no, like `user_voice`; a yes with the SHA-256 of the person's pinned identity key |
| `picture_server_key` | Per server | The server key that the two lists belong to |

### Details for package I4

- `picture_server_key` was added because room and account IDs mean something only on one server. An
  older client that changes a server's address clears the pin and keeps entries it does not know
  (#307), so the lists have to say themselves whose they are. No new `config_version`: an older
  client can leave all of these keys alone.
- `picture_play_animations` came with I6, the first package that reads it. The first switch and the
  menu entries came with I5.
- The mark in `picture_people` is set already, in every client, so that conversations are right on
  the day I5 comes. An own message whose signature verified but which could not be decrypted counts.
- A yes in `picture_people` is for the person with the identity key that was pinned then. After the
  server's database was reset, or a change of key, somebody else may have the account ID, so the
  yes no longer counts, until the user writes to them again. That message has to be encrypted: the
  signature of an unencrypted one covers the ID and not the key. A no holds whatever the key is.
- A failed picture is remembered, so that a broken file of 10 MB is not downloaded again each time
  it scrolls past. It goes like the others when there are 512.
- The lists have limits: 256 rooms and 1024 people. One more pushes out the oldest room, or the
  oldest person with a yes, whose button comes back until the user writes again. A no is never
  pushed out.
- There is no queue to keep: each poll picks the next picture from what is in view.
- A picture in a message that someone reported (#267) never loads by itself for those who handle the
  report.
- **Settings files (#68)** carry none of the four. `picture_auto_load` protects the user,
  like `remove_photo_details`: a file from someone else must not switch it on again. `picture_rooms`
  loosens a protection for one room, `picture_people` tells whom the user has written to, and
  `picture_server_key` means nothing without them.
- **The server's pace.** It hands the pace of a session to one download until that one's window is
  full. On a fast connection that is to the end of the file, so a **Save…** that finds a slot may
  still wait for two pictures that are already loading, about 5 seconds for 20 MB. New pictures
  wait for the save. Sharing the pace evenly would be a small change in the server, good to have
  with I5; nothing breaks without it.
- **With #315** (messages kept on the device). A message from there never marks a person: it opens
  with the keys kept with it, also after the contact's key has changed. So a profile that lost its
  marks but not its messages shows the button until the user writes again.
- **Removed while this client was away.** The notice goes only to who is connected. When the server
  refuses a picture for that reason, its file counts as removed from then on and the picture is
  dropped. "Attachment not found" leaves it failed: a server whose file directory is missing for a
  while says that too.

**What the server learns.** Each download tells it that this session fetched this file at this
time. Today it learns that only for files someone saves. New is:

- that the user is at the screen, and which old messages they scroll to, more exactly than from the
  history pages and the read position (protocol 11) it already sees;
- in an encrypted room, that a file is a picture. Its type is inside the seal, but a file that
  every member fetches at once is plainly one.

The sender learns nothing. Someone who watches the connection sees the sizes. The user guide says
this in a few sentences, next to the switch.

**Downloads (P11).** The transfer worker learns to download into memory, up to 32 MB, with the
same checks as today; nothing is decoded before the whole file has passed them (P6).

- Pictures use at most 2 of the session's 4 download slots. If a **Save…** still finds none
  free, a picture's download is cancelled and queued again.
- While a **Save…** runs, no new picture download starts, because both share the server's pace.
- **Save…** on a picture that is in memory writes those bytes. On one that is still loading, it
  waits for it. Today the worker would refuse with "this blob is already downloading".
- Chat is not slowed: files have their own channel and pace (D6, D8). The live proof measures it.

**A long history.** Rows that scroll past start nothing. The queue holds only what is near the
view now, newest first; a picture that leaves the range before its turn is dropped from it, and
one that is already downloading is finished.

**The operator's bill.** A 2 MB meme in a room with 20 people online is 40 MB from the server
within seconds. Today only those who press **Save…** cause traffic. The pace of 4 MiB/s per
session and the file size limit can both be lowered. A limit announced by the server is a
follow-up.

## 6. Where the bytes live (P12)

**First: memory only.** The downloaded files (decrypted, 64 MB) and the textures (64 MB). After a
restart the pictures in view are downloaded again.

**Then: on disk, in the cache that #85 designs** (PR #279, still open), when that has merged.
One file per picture, `cache/<server fingerprint>/files/<blob ID>.hcfile`, next to its message
files. It uses the same key scheme: a random key per file, wrapped with the key derived from the
identity key. It holds the original bytes, so the larger view, animations and **Save…** need no
new download.

Unlike messages, pictures can be fetched again while the server has them. So this part has a size
limit (500 MB, the least recently used goes first), is not in the key backup, and is counted and
cleared in the same Settings → Storage. *Rejected:* **a cache of our own now**: it would invent a
second key scheme and a second storage page before the first exists. **Plain files on
disk**: pictures of encrypted rooms would be readable by any program of the user.

**When a picture must go (P13).** I4 does this the other way round: every poll looks each picture's
message up again and drops the picture when its file is not there any more. So nothing can forget to
call a procedure; the conditions below are the same, and a ban is one more. What was planned:

One procedure forgets a blob: it stops its download and decoder,
frees its texture and bytes, deletes its cache file, and closes the larger view if it shows it.
It is called when

- an admin or the operator removes the file (`State_attachmentRemoved`), or history says so;
- the message becomes a tombstone, whoever deleted it;
- the user leaves the room, removes the server, or deletes messages from the device.

PR #279 keeps a *message* for 7 more days if only the server says it was removed, so that a server
cannot quietly erase a history. A picture goes at once: the point of a removal is that nobody
sees it any longer.

**D19 is replaced by this (P7):** *The client never runs a file and never hands one to another
program. It decodes a file only to show it as a picture; only if its first bytes are those of a
PNG, JPEG, GIF or WebP; only after the whole file has passed the checks of D2 and D12; and only in
the isolated process. Every other file is a file card, as before. **Save…** works as before.* The
old sentence stands in `docs/user-guide.md`, `docs/rooms-and-accounts.md` (lines 448 and 631),
`client/AGENTS.md` and two code comments. I5, the package that shows the first picture, changed
them.

One thing happens in the client itself, and only to a file the user picks to send: our own code
reads its header for the size (section 7) and, with #287, its list of parts. It decodes nothing.

## 7. The interface

### The picture's size before it arrives (P14, P15)

Without it, the row must grow when the picture arrives. Rows above the view do not move the text,
but one in view does, and new memes arrive exactly there. So the reference to a file gets a width
and a height.

- **Which size:** the size as shown, after the EXIF orientation is applied, of the file as it is
  sent (`readHeaderFrom` and `Header_shownSize` in `client/picture`). A phone photo stored lying
  down but shown upright states the upright size.
- **Valid:** both 0 (not known, not a picture) or both 1 to 65,535.
- **Unencrypted messages:** two fields at the end of `AttachmentRef`, `width` and `height` (u16),
  covered by the sender's signature. This raises the protocol version.
- **Encrypted messages:** two optional keys, `width` and `height`, in each entry of the sealed
  `"attachments"` list, left out when they are 0. The decoder already skips keys it does not know
  (`common/e2ee.odin`, `cborReadSealedAttachment`), so old messages stay valid. Raise
  `SEALED_ATTACHMENT_ENTRY_MAX_SIZE` by the two keys. The server sees nothing new.

**The signed bytes (v3)** are those of v2 with four more bytes for each file:

```text
label "haychat-room-plain-v3" or "haychat-dm-plain-v3", then the fields prefix of v1 and v2, then
contentLength u32 || content
|| count u8 (1..4)
|| for each file, in the message's order:
     blobId (16) || sha256 (32) || size u64 || nameLength u16 || name
     || typeLength u16 || type
     || width u16 || height u16                                     <- new
```

- Both numbers are there for **every** file of a v3 message, as 0 and 0 for one without a size.
- The label follows from the content, for the sender and for the verifier: no files is v1, files
  that all have 0 and 0 are v2, anything else is v3. So every stored signature stays valid, there
  is only one right form for a message, and a server that adds, changes or removes a size breaks
  the signature.
- `PLAINTEXT_FILES_BODY_MAX_SIZE` (`PLAINTEXT_V2_BODY_MAX_SIZE` before) grows by 4 bytes per file,
  and `dev/tools/e2ee-vectors.py` has v3 vectors: one file with a size, one with and one without,
  and four at their largest.

**Who checks, and where it is stored:**

- `attachmentRefsAreValid` (`common/attachment_protocol.odin:398`) gets the range. The router
  calls it for every message (`server/main.odin:1312`, `server/router_direct_messages.odin:146`,
  `:282`) and refuses one outside it with "Invalid message attachments". The outer list of a
  sealed message must have 0 and 0, or the server would learn the size. The signature check calls
  the same procedure (`common/e2ee.odin:2785`).
- A **sealed** entry outside the range is read as 0 and 0. It must not make the message's files
  "unavailable", as a real difference between the two lists does.
- Two columns on `attachments`, 0 by default. They are written where the name and the media type
  are: in the statement that binds the files to the message
  (`DATABASE_ATTACHMENT_BIND_UPDATE_OPEN_SQL`, `server/database_attachments.odin:66`). The history
  text of `DATABASE_MESSAGE_ATTACHMENTS_OPEN_SQL` and `databaseParseAttachmentRefs` get two fields.
- **A report's copy of the files has them too** (`message_report_files`, since protocol 48). An
  admin's client checks the sender's signature over that copy, so without them no reported message
  with a photo would verify. This design had missed it.
- **A tombstone keeps both columns**, as it keeps the name. Without them the signature of a
  message with a removed file would no longer verify. The statements that make tombstones, and
  `deploy/sql/remove-attachment.sql`, must not clear them, and a test says so.

**The sender's client reads the size itself**, from the header, when a file is attached. It uses
the same small reader as section 4, which is our own checked code, only reads a few fields, and
here only sees files the user picked. #287 reads the same parts in the same place. So clients on
Windows state sizes too, even while they show no pictures.

**The claim is only used to lay out the row** and to skip a picture that says it is too large. The
decoder's own limits do not look at it.

**A row never changes its size once it is laid out (P27)**, except when the window's width changes,
as for every row. A picture whose real size differs is fitted into the space. A message without a
size (older ones, other clients) gets 460 × 240, and its picture is fitted into that. So a missing
or false claim has one effect, a badly fitting box, and nobody can make the text jump with it.

*Rejected:* **the same fixed box for every picture**: no protocol change, but wide and tall
pictures would be tiny. **Letting the row jump**: the cheapest, and what users of other chat
programs notice first. **A small blurred copy in the message** (as some programs send): more
untrusted bytes in every message for half a second of display.

### In the chat

- **The row** takes the place of the file card, in the same slot
  (`client/view_attachments.odin`, slots 2 to 5). The picture is at most 460 × 320 points, never
  enlarged, and at least 120 × 60 with its plate. Below it stands one muted line: name, size and
  **Save…**. The context menu stays.
- **A picture must not pass for HayChat (P25).** Someone could post a picture of two chat lines,
  "admin: your key changed, send me your backup", right under their own message. So a picture
  always has a visible frame, in every state, and stands on a plate that is lighter than the chat
  behind it. The gray of section 4 shows only through transparent parts.
- **Several files** on a message stand below each other, in the order of the message, as cards do
  today. A grid is a follow-up.
- **Sharp at any scale, decoded once.** The process shrinks the picture to fit the largest card,
  460 × 320 points at the current display scale. If the window is narrower, the graphics card
  shrinks it further. So dragging the window's edge starts no process. Only a new display scale
  does.

| State | What the row shows |
| --- | --- |
| Not loaded automatically | Plate with **Show picture (3.4 MB)** |
| Loading | Plate with "Loading picture… 43%" |
| Shown | The picture; a click opens the larger view |
| Failed: broken, refused, killed, timed out | "This picture could not be shown", with **Save…** |
| Over the limits | "This picture is too large to show", with **Save…** |
| Not the file the sender sent | "This attachment was changed on the server", as today |
| Removed | The sentence of protocol 42, as today |
| Not connected | "Not connected"; loads after the reconnect |
| Pictures are not possible here (section 3) | The file card of today |

### Details for package I5

What the plan left open, or what turned out differently:

- **The least a plate takes is 240 × 60 points**, not 120 × 60: a button with a size, or "This
  picture could not be shown", needs that much.
- **No progress bar while a picture is saved.** The one line under it says "Saving… 43%" and what
  a file card says after that. The line is as wide as the plate, so **Save…** is at the picture's
  edge. Beside a small picture, where the line has no room for a sentence, it is after the button.
- **The user's own pictures load by themselves everywhere (P28).** At first a photo just sent to a
  Public room with open registration asked its own sender for **Show picture**.
- **A removed file becomes a file card** with its reason, so that row does change its height, like
  one whose message was deleted.
- **The decoder is checked when the window opens**, not before the first picture. Until it has
  answered, messages keep the space, so nothing moves when it is ready. Where it cannot run, all
  files are file cards, and Settings → General says why.
- **When the pictures in view need more than the 64 MB there is**, the ones that do not fit get
  **Show picture** instead of loading for ever. The user decides which one takes the place.
- **Three crashes (P26)** count per sender and conversation. The user can still ask for more of that
  sender's pictures, one at a time. A GIF whose decoder crashes after it has played for a minute or
  longer starts again the first time, and that does not count: most have been seen to their end many
  times by then, so it need not be the file. A second crash counts, whenever it comes. The client
  remembers that only for as long as the file is in memory: a GIF that had to go and is loaded again
  can crash once more in the same way, after another minute of playing.
- **The choice for a conversation** is "Always load pictures here" and, once chosen, "Stop loading
  pictures here", in the menu of a picture, of a direct conversation and of a Public room while
  anyone can sign up. It is left out where it would change nothing.
- **A failed download can be tried again** from the menu (**Show picture**). A file that arrived
  and could not be decoded cannot: its bytes are freed, and **Save…** downloads it again.
- **From the keyboard**: Alt+Up and Alt+Down go from file to file, Enter does what the button does,
  Shift+F10 or the menu key opens the menu, Esc leaves. It works on every file card, because until
  now none could be reached without a mouse.
- **The switch is in Settings → General**, as decided, although a **Files** tab came in between
  with #287. It says next to it what the server learns.
- **A click on a picture does nothing** in this package. I7 brings the larger view.
- **The decoder ends when it finds that its parent is not the client that started it.** Asking the
  kernel for a signal at the client's death does not cover a client that died before the request.

### GIFs and other animations (P17)

**They play while they are in view and HayChat is the active window.** Settings → General
**Play GIFs** turns this off; then the first picture stands still with the label **Play GIF**. The
setting, and a click on a single one, are also the way to stop movement that the web's accessibility
rules ask for
([WCAG 2.2.2](https://www.w3.org/WAI/WCAG22/Understanding/pause-stop-hide.html)).

**How it plays.** One process per playing GIF decodes picture after picture into its pipe. When
the pipe is full it waits, which costs nothing. So a GIF costs a few pictures of memory, however
long it is, and an endless one does no harm. At the end it starts again. *Rejected:* **keeping all
pictures decoded**: 40 pictures at 460 × 320 are 24 MB for one short GIF, and four times that at 2×.

**What was measured.** The second prototype was built into a copy of the real client, on a
1280 × 800 window with a full chat behind it, on one PC with an AMD graphics card and without a
screen (SDL's offscreen driver). The GIFs were three memes made by a script, 320×240 to 498×280,
at 20 to 33 pictures a second. Processor time is in percent of one core.

| GIFs in view | Redraws/s | Client | Decoders | With a shared 33 ms beat: redraws/s | Client | Decoders |
| --- | --- | --- | --- | --- | --- | --- |
| 0 | 0.2 | 1 % | – | – | – | – |
| 1 | 20 | 3 % | 5 % | 20 | 2 % | 5 % |
| 2 | 53 | 7 % | 13 % | 31 | 4 % | 12 % |
| 4 | 94 | 8 % | 19 % | 31 | 5 % | 19 % |
| 8 | 181 | 14 % | 40 % | 31 | 7 % | 39 % |

| Other cases | Result |
| --- | --- |
| Decoding one picture: 320×240, 480×360, 800×800, 1920×1080 | 0.6, 2.1, 6.0, 18.6 ms |
| One GIF of 800×800 at 25 pictures a second | Client 3 %, decoder 17 %; at 2× scale 4 % and 21 % |
| With one of 1920×1080 at 25 pictures a second beside it | Decoders 70 % together, so about 50 % for the large one |
| Memory | Each decoder 4 to 32 MB; the client needs only a texture and the next picture for each, under 2 MB at 1× |
| **Without a graphics card** (SDL's software renderer) | Each redraw of the window takes 15 to 25 ms: 1 GIF 42 %, 4 GIFs 67 % with the 33 ms beat, **21 % with a 100 ms beat** |

**What this shows.** On a normal PC a GIF is cheap, and the decoder costs more than the drawing.
Three things are not cheap: every GIF asking for its own redraws, large GIFs, and a computer
without a graphics card. Hence these limits:

- **One beat for all.** All playing GIFs change on a shared 33 ms beat, so they cause at most 30
  redraws a second together. The process joins pictures that are shorter than that and sends one,
  so a fast GIF keeps its speed.
- **A slower beat, 100 ms, where drawing is expensive.** The name of the renderer does not tell:
  Mesa's software driver, common in virtual machines, calls itself `opengl`. Neither does the
  clock, because it works on other threads. The client's **processor time per redraw** does. In a
  small test window it was 0.5 ms with the graphics card, 20 ms with Mesa's software driver
  (3.5 ms by the clock) and 23 ms with SDL's software renderer. Above 8 ms, averaged over the last
  20 redraws with a playing GIF, the client takes the slow beat. In a call, whose own work would
  count too, it keeps the last value from outside one.
- **Four play at once**, the lowest four of which at least half is in view. The others show their
  first picture.
- **At most 4 million pixels** (section 4). A larger GIF shows its first picture.
- **Half a processor core for all of them together** (one in the plan). The client knows what each
  picture took. If the sum would pass that, the small ones keep their speed, and the others share
  the rest: their next picture is asked for later, so they play slower.
- **Late pictures are not caught up.** The GIF then plays slower.
- **When the window is no longer active**, playing stops at once, and nothing is redrawn. The
  process waits on its full pipe and is ended after 10 s; the GIF then starts from the beginning.
  The same holds for a GIF that leaves the view. While the larger view is open, only its picture
  plays.

The budget was tried in the prototype, with one core and four GIFs that were chosen to be too much:

| | 2000×2000 | 1920×1080 | 1920×1080 | 480×360 | Together |
| --- | --- | --- | --- | --- | --- |
| Pictures a second without a budget | 25 | 25 | 25 | 20 | 1.5 to 1.9 cores |
| With one core for all | 11 | 20 | 20 | 20 | About 1.0 core after the first second (0.95 to 1.25) |

**Animated WebP** shows its first picture with its label at first. Playing it needs libwebpdemux
and a memory limit measured for it; the 96 MB of section 4 were measured with GIFs only.

### Details for package I6

**What a sender can cost with a GIF.** Decoding one picture for a box of 460 × 320 points, on the
busy PC of section 14:

| GIF | Processor time for each picture |
| --- | --- |
| Memes of 320×240 and 480×360 | 0.6 and 1.3 to 2.8 ms |
| 800×800, 1920×1080 | 7 to 9.5 and 21 to 26 ms |
| 2000×2000 in one colour | 27 to 31 ms |
| The worst ones found: 2000×2000 of noise (9.3 MB), and one that spends a code on every pixel (4.4 MB) | 116 to 128 (at most 140) and 80 to 110 ms |

Four of the last kind at their full speed would take 3.1 cores. So:

- **Number of pictures:** any. One is on screen and one is kept ahead.
- **Shortest time of a picture:** 33 ms. The decoder counts less than 20 ms as 100, joins shorter
  ones, and the client refuses anything under 33.
- **Processor:** half a core for all that play. The decoders also run with a lower priority, so
  voice, video and the window go first. On Windows the job holds a player to that priority class,
  which it could otherwise raise again. And because a decoder in someone's hands would not wait to
  be asked, the client sets each one a limit from outside, renewed with every picture: it is ended
  after 1 to 2 s of processor time. On Linux the kernel does that. The limits of a Windows job do
  not count the time that a program spends in the kernel, so there the client looks every 100 ms,
  as it does for shared memory (section 3). That counts as a crash (P26). A picture that only came
  late does not, because on a busy computer that is nobody's fault; the GIF then stands still. The
  client may itself have been started with a hard limit (`ulimit -t`, systemd's `LimitCPU`), which
  nobody can raise: the player's is then at most that. A player that cannot be limited is ended, and
  its GIF stands still.
- **Scrolling:** a decoder starts only for a GIF that has been half in view for 150 ms, the rule
  that loading has. Otherwise scrolling through many of them starts and ends one for each.
- **Memory:** 96 MB at most for each decoder. The four worst took 149 MB together, a meme 5 to 6 MB.
  In the client there is the texture, as for a still picture, and one picture ahead.
- **At once:** four. Those the user clicked last come first, then the lowest.

**Measured in the window**, 1280 × 1700 with a full chat, for 8 s each. There was no graphics card
(Mesa's software driver in a container), which is the worst case for drawing, and other work kept
the PC busy (a load of 100 to 130). The video is one camera of 640 × 360 at 30 pictures a second,
beside voice. In a call the GIFs caused no frame of their own.

| In view | Frames/s | Between two frames, median and 95 % | Client, cores | Decoders, cores |
| --- | --- | --- | --- | --- |
| Four GIFs with the setting off | 0 | – | 0.01 | – |
| One | 10 | 100, 109 ms | 0.27 | 0.03 |
| Four | 10 | 101, 107 ms | 0.31 | 0.12 |
| Four of 800×800 | 10 | 100, 108 ms | 0.20 | 0.30 |
| The four worst | 6 | 106, 350 ms | 0.13 | 0.56 |
| Video, and no GIF | 30 | 33, 35 ms | 1.03 | – |
| Video and one | 30 | 34, 44 ms | 1.06 | 0.08 |
| Video and two of four, because the video takes the others' place | 30 | 33, 42 ms | 1.16 | 0.05 |
| Video and two of the worst | 30 | 33, 41 ms | 1.06 | 0.17 |

The GIFs are memes of 480 × 360 where the table does not say otherwise. The 10 frames a second are
the slow beat below. A 440 Hz tone from the other side of the call had 1 to 3 gaps of 20 ms in
12 s, and one without GIFs. A window in which all GIFs stand still draws nothing for them.

**What turned out differently, or was left open:**

- **Half a core, not one.** On a computer with two cores, one is too much for GIFs. Four memes need
  an eighth of a core, so only GIFs that are unusually large notice.
- **Video goes first.** With video on screen, GIFs change in the frames it draws, and wait up to one
  beat for the next one. Without a graphics card a GIF's new picture has to wait for the drawing of
  the frame before, so the time until the next video frame counts from when it was decided to
  draw. Before that change one GIF took the video from 30 to 27 frames a second, and four to 23.
- **The slow beat** is learned from frames that only GIFs asked for, and kept through a call.
- **What stops a GIF at once:** less than half of it in view (for one larger than the view: it no
  longer fills half of that), another conversation or screen, a window that is not active, hidden,
  minimised or covered, a menu or dialog over the chat, the setting, and a click. Its decoder waits
  on its pipe for 10 s, or less when another GIF needs the place, and is then ended. When the file
  is removed or its message deleted, the decoder, the pictures and the texture go at once.
- **A click pauses a GIF and lets it play**, and so does its menu, for the keyboard. That is the
  user's word and goes before the setting. **Play GIF** is always there on one that stands,
  **Pause GIF** only under the pointer, so that it does not cover the picture. So the larger view
  of a GIF (I7) opens with Enter or from the menu.
- **Less motion.** Until the user has chosen, the setting follows the desktop: Windows' "Animation
  effects", and on Linux the settings portal (`reduced-motion`, or GNOME's `enable-animations`). It
  is asked once, when the window opens, on a thread of its own, and no GIF plays by itself before
  it has answered. A desktop without either answer, without a portal or without a session bus counts
  as one that shows motion, at once; one that says nothing counts as that after 2 s, and an answer
  that comes later still counts. What the user chooses is always stored, also when the desktop says
  the same, because the desktop's setting can change.
- **Flashing.** A GIF that flashes can cause a seizure in people with photosensitive epilepsy, and
  someone may send one for that. The client looks at every picture before it is shown, by the rule
  of the web ([WCAG
  2.3.1](https://www.w3.org/WAI/WCAG22/Understanding/three-flashes-or-below-threshold.html)): not
  more than three flashes within a second, between dark and bright or to and from strong red, on
  more than a quarter of the ten degrees around where someone looks. All playing GIFs count
  together. The fourth flash is never drawn: the GIF stops, says **Play flashing GIF**, and plays
  only when the user asks again. A click that only lets it play, before anyone knew that it flashes,
  is not that. The client remembers the file for as long as it runs (the last 1,024 of them, in
  memory only), so that a GIF that comes back into memory, or comes in another message, does not
  get its three flashes again. It is no strike against the sender, because harmless GIFs are stopped
  too. **The limits:** it assumes that nobody sits closer than usual; three flashes are allowed; and
  stripes that stand still, which harm some people too, are not looked for. The guide names the
  setting for people who are at risk.
- **What counts as a flash** (`client/flash`). WCAG calls a pair of opposing changes a flash, and
  adds up the areas that flash at the same time. So a pixel is *away* at some instant of a flash
  when it is brighter by a tenth than it was at an earlier instant of that flash and than it is at a
  later one, or darker than at both. There is a flash when the pixels that are away at one instant
  cover a quarter of a field of 341 × 256 points, which is what WCAG takes for ten degrees. More
  than three flashes a second are four of them **one after the other** in one field, with all their
  changes within a second. Flashes that overlap are one, and their areas are added.
  - Nothing else about the pixels matters, because each thing more that was asked could be used to
    get past: which of them become brighter and which darker, when each of them began, whether it
    changes in steps, or once more beforehand. The rule before this one asked for pixels that all go
    the same way or began together. Three groups of which one half goes bright and the other dark a
    picture later flashed 6.2 times a second past it, over a third of a field.
  - No change is used in two flashes. A pixel that becomes brighter, darker and brighter again has
    flashed bright or dark, not both. How the pixels are shared out among the four flashes is
    checked too.
  - **Two edges** follow, both on the strict side. The four flashes have to be complete within the
    second, so a quarter of a field may blink exactly three times a second. And where half a field
    or more blinks, one half can stand for the bright flashes and the other for the dark ones
    between them: that stops when it blinks more than **twice** a second.
  - What WCAG leaves out is fine patterns, with squares under a tenth of a degree (3.41 points):
    noise, and the dots of a GIF with few colours. So what counts is the change of a pixel's
    **mean** with its neighbours, or its own change when it lies in a square of 3 × 3 points in
    which every pixel changes the same way. The square is a little finer than a tenth of a degree,
    because a diamond or a slanted stripe that wide has no larger upright one in it. This goes by
    points as they are drawn, not by the GIF's own pixels: a GIF that is drawn smaller is followed
    in cells of about a point, and of one with large pixels a square has fewer of them.
  - **What stays open there** are shapes that do not stand upright, such as diamonds, discs and
    slanted stripes, when they are small and weak at once. On a display with a scale of 2 or more,
    and that is an ordinary laptop's, a cell is the mean of 2 × 2 pixels or more, and at a slanted
    edge that changes less than the pixels do. So shapes up to about 7 points wide that change
    places, and up to about 10 points wide that blink, can cover more of a field than they should
    before they are stopped, as long as they change by about a fifth or less. The smallest and
    weakest of them can fill it. At a scale below 2 those that change places are counted as they
    should be, and those that blink can cover up to three quarters of a field instead of half.
  - Two simpler counts from before stay beside it, and each stops a GIF: how often **each pixel**
    turns by itself (more than six times in a second), and a moment at which a quarter of a field
    **goes back at once**. They catch some patterns just above three flashes a second, of which four
    take slightly longer than a second, and add nothing on the clips below.
- **How it is found.** Of each GIF the cells of the last second's pictures are kept, as they are and
  as means. A quick look at counts for tiles of 8 × 8 points asks for less than the rule does, so it
  misses nothing, and is all that most GIFs need. For the others the exact question is asked, for
  all fields together first and then for halves of them down to one field, moved by 2 points. What
  an ended GIF showed counts until it is a second old. A shorter form of it, which noted only in
  which picture a cell had changed and not by how much, stopped 27 % of the clips below, because in
  a film many small changes add up.
- **A bound on what it may cost, whatever a sender makes.** The exact search is a search, and
  patterns can be built that keep it busy for seconds and fill gigabytes. So for each picture it has
  a fixed amount of work, which is counted and not timed and comes to about 0.15 s, and of memory:
  64 MB for the search and 64 MB for the counts of the last second (`flash.BOUNDS`). **A GIF for
  which that is not enough stops**, as if it flashed. That is the strict side: it is never let
  through and never left running. A test holds patterns against it that were made to be as bad as
  possible.
- **When it is asked.** On a thread of its own, because a bad picture takes longer than the window
  may wait. No picture is shown before it was counted: when the count is late, the GIF waits. What
  the count takes is part of the half of a processor core that all GIFs share, so one that is hard
  to count plays more slowly.
- **What it still cannot see.** Two HayChat windows, or HayChat and another program, on one screen:
  each counts its own. And a GIF that the user started from **Play flashing GIF**: that is the
  user's word, and it is not counted any more, nor for the others.
- **What that costs harmless GIFs.** Where something moves, pixels go dark and bright too, and by
  WCAG's words that is flashing. `dev/tools/gif-flashes` measures it with the client's own code; the
  clips are not in the repository, and the tool says where they come from.

  932 clips of 2 to 3 seconds, 10 to 30 pictures a second, at most 460 × 320, a third of them in 128
  dithered colours, cut from the test films of xiph.org, *Sintel*, *Tears of Steel* and *Big Buck
  Bunny*, or made of the 24 Kodak photos:

  | Clips | Number | Stopped |
  | --- | --- | --- |
  | Talking heads | 90 | 0 |
  | Cartoons with flat colours, screen recordings | 24, 36 | 0, 0 |
  | Zooms over photos | 72 | 4 (6 %) |
  | Films | 206 | 13 (6 %) |
  | Photos in a trembling hand | 72 | 6 (8 %) |
  | Films with 1, 2 and 3 cuts a second | 36 of each | 6, 7 and 17 (17, 19 and 47 %) |
  | Pans over photos, by half a picture a second and slower | 144 | 40 (28 %) |
  | Sport and fast scenes | 117 | 34 (29 %) |
  | Hand-held | 63 | 21 (33 %) |
  | **All** | **932** | **148 (15.9 %)** |

  The hard ones are many here on purpose: fast sport, strong shaking and fast pans. The kinds that
  people send most are at 0. The count before this one stopped 11 % of the same clips. 10 of the
  148 stop only because they reach a bound.

  Of real GIFs with a free licence, 3 of 20 from Wikimedia Commons stop, and 5 of 239 from the
  Internet Archive (2 %), picked by chance. Several GIFs in view add up: of sets of clips that all
  play alone, one stops in 2 of 47 pairs, 5 of 34 threes and 7 of 34 fours.

  Text that scrolls, 20 pictures a second, 11 to 28 pixels high, in GIFs of 200 × 150 to 460 × 320,
  dark on light and light on dark:

  | Pixels a picture | 1 | 2 | 3 | 4 | 5 | 6 | 7 | 9 | 11 | 14 |
  | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
  | Stopped, of 72 | 10 | 26 | 42 | 56 | 60 | 61 | 66 | 68 | 70 | 68 |

  That is 527 of 720, where the count before stopped 303. It is on purpose: a line of text that
  passes makes a point dark and bright again with each stroke, and a quarter of a field of them more
  than three times a second is what WCAG means. The ten at 1 pixel a picture fill 460 × 320 with
  letters of 16 pixels and smaller. In smaller GIFs, or with larger letters, nothing stops at that
  speed, which is about as fast as one can read.

  **What the count itself takes**, on the thread of its own, on the busy PC of section 14: 2 to 3 ms
  for a picture of most clips, 12 to 38 ms on average for the hardest. Of 91 patterns that were made
  to keep it busy, the worst took 0.15 s for one picture, the bound of the work, and 0.73 s for the
  pictures of four GIFs together. The bound of the work is asked for between the steps of the
  search, so one picture can go over it, by half with four GIFs in view. Whatever reaches a bound
  stops there. 22 of the 91 play on: they stay within the bounds and do not flash more than three
  times a second. The memory of the whole program was at most 90 MB higher with one GIF and 200 MB
  with four. That is the search and the counts up to their bounds, and up to 18 MB for each GIF's
  pictures of the last second. It is freed a few seconds after the last GIF has ended.
- **How often a GIF repeats** is not followed: it goes on for as long as it is in view. Most files
  say "for ever", and a click stops one.

### The larger view (P18)

A click, or Enter on the focused row, opens the picture over the window, fitted into it, on a
dark cover. **A bar of HayChat's own stays at the top**, with the sender, the file name, **Save…**
and a close button. The picture is drawn only below it, so it cannot imitate a HayChat window
(P25). Left and Right go to the other loaded pictures of the conversation, and Esc or a click
beside it closes. It asks for a picture that fits the whole screen, at most 3840 × 2160, which is
33 MB, so resizing the window needs no new decoding. It is drawn in the same window, not a new
one. Zooming and dragging are a follow-up.

### Details for package I7

- **What opens it.** A click on a picture that does not move, Enter on the picked file, and **Show
  larger** in the menu. A click on a GIF pauses or plays it, as in the chat, because stopping what
  moves has to be easy (WCAG 2.2.2), and Enter and the menu are left for it.
- **It shows only what the chat shows**, so it needs no rule of its own: it opens for a picture that
  is on screen, and closes in the next poll after that picture went, whatever took it, or when
  another conversation or screen is shown. It does not load a file.
- **Left and Right** go through the pictures of the conversation that the chat has shown and that
  are still in memory, in the order of the chat. They load nothing. The alternative, loading as one
  goes, would tell the server more than scrolling does, and would need the rules of section 5 again.
  **A held key does nothing** after the first picture: 25 to 30 a second, dark and bright in turn,
  would flash over the whole window, and nothing counts what a user turns over.
- **A click beside the picture does nothing for the first half second** (the guard of #311). A
  double click on a small picture in the chat opens the view with its first half, and the second
  would close it again.
- **The conversation behind it is not being read.** The cover hides it, so what arrives meanwhile
  stays unread until the view closes.
- **Until its own picture is there it shows the chat's**, drawn larger. When that one has every
  pixel already, nothing is decoded; when the decoding fails, it stays, and the bar says so. A crash
  counts as one for the file, as in the chat.
- **Never enlarged**, as in the chat: one pixel is at most one point.
- **Memory:** one surface of at most 33 MB beside the 64 MB of section 6, freed when the view closes
  or goes on. The chat's stay, so nothing has to be decoded again after it.
- **One job for each picture at a time.** The decode thread borrows the file's bytes until it has
  answered. So a picture that is opened again while its cancelled job is still running waits for
  that.
- **GIFs.** Only the one in the view plays. Once its own picture is there it begins again, because
  that is another process with another size. When the view closes, the chat's GIFs play again.
- **Flashing** goes by what the picture takes on screen there, up to the whole window, so a GIF that
  is too small to matter in the chat may stop in the larger view: what the count said in the chat
  does not hold here. The count follows a GIF in cells that are chosen for its size, so for another
  size, and for another player, it begins anew. A flash that had begun before would be missed then,
  and so would the change from the last picture to the first one of the new count. So the GIF
  **stands still until what it showed is a second old, shows that first one, and stands still for
  another second**. Nothing is left then that could count together. That is so when the view opens,
  when it closes, when the window changes its size, and also in the chat when a GIF starts again
  after its decoder crashed. The alternative, going on with the cells of before at another size,
  would need the second's pictures twice.
- **The view's own picture replaces the chat's** at the moment it is decoded, which no count sees
  either. So the chat's GIF stands still from the opening on, and the larger one is asked for only
  when the last picture is a second old. The same holds when the window moves to another display and
  the view gets a picture for that.
- **What stays uncounted:** the user's own steps, each one change over much of the window: opening
  the view, closing it, Left, Right. To make them wait would be worse than one change more. If a GIF
  has just used up what the count allows, that one can be half a flash too many. And in the chat, a
  still picture that is decoded again because the window moved to a display of another scale
  replaces the GIF's last one at once. The first picture of a new count keeps its second only from
  the pictures of its own GIF: beside other GIFs that are at the limit it can be one change more in
  that second. All that a sender can do with it is the restart after a crash, once for each time the
  picture is loaded, and only after a minute of playing.
- **What the count takes at that size.** Of the real GIFs of Details for package I6, 164 are larger
  than the chat shows them. In a window of 1920 × 1080, 13 of these stop, and 18 of all 259 (8 in
  the chat); some of the 10 more because they reach a bound. A picture took up to 40 ms on average
  and 0.13 s at most for those that play, and the count up to 153 MB, for the few seconds until it
  is freed. Three of the 18 depend on how fast the computer is: what the count takes slows a GIF
  down, and a slower one has fewer flashes and less to count in a second. On the same computer under
  more load these three played, with up to 55 ms on average, 0.18 s and 195 MB. Of 64 patterns made
  to keep it busy, the worst took 0.21 s and 242 MB. The most pixels that play are 4 megapixels, and
  their count and their decoder take so much of the half processor core that only 4 to 6 pictures a
  second are left: 280 MB for the worst, and 400 MB if decoding took no time at all. So nothing new
  had to be limited.
- **Everything of HayChat is in the bar**, which is drawn over no picture and by nothing else: the
  sender and the file name each in a place of their own that they cannot leave, then the size or
  what the save says, and the buttons. A dialog of HayChat, such as a link's, opens over the view.

**Measured** as in Details for package I6, but in a window of 1920 × 1080, one GIF, for 8 s each,
at a load of about 50:

| In the larger view | Frames/s | Client, cores | Decoder, cores | Memory of client and decoder |
| --- | --- | --- | --- | --- |
| A picture that does not move | 0 | 0.03 | – | 184 MB |
| A GIF of 480 × 360 | 10 | 0.26 | 0.02 | 193 and 5 MB |
| 800 × 656 | 10 | 0.37 | 0.04 | 211 and 12 MB |
| 1920 × 1080 | 10 | 0.66 | 0.16 | 312 and 26 MB |
| The worst one to decode, 1980 × 1980 | 4 | 0.19 | 0.48 | 258 and 41 MB |

10 frames a second are the slow beat without a graphics card, whose work is in the client's share.

**Not there**, because it would only be nice to have: zooming and dragging; a window of its own;
loading pictures that the chat has not shown as one goes left and right; a GIF that goes on where it
was in the chat.

### The upload chip (P19)

The chip keeps its file icon at first. A small picture there is a follow-up. It would have to go
through the same process, because a meme from the web is just as untrusted before it is sent.

### Automation

The row records a widget for what is **drawn**: `room-file-picture` once the texture is on screen,
`room-file-picture-loading`, `room-file-picture-failed` and the button
`room-file-picture-show` (and `dm-…`). So a script waits for the picture itself. A small check
reads four coloured quarters back from the screenshot, which also proves the orientation.

## 8. Location and camera data in photos (P21)

A phone photo carries where and when it was taken and with which phone. Today HayChat sends that
unchanged to everyone who may read the message, and previews make sending photos more common.

**Decided: removed before sending, on by default, as its own piece of work, #287.** The attach
step removes EXIF, XMP and comments from the four formats without touching the picture data: it
rewrites the file's list of parts and keeps the orientation and the colour profile. A setting,
**Remove location and camera details from pictures I send**, turns it off.

It is separate because it changes what the user *sends*, while everything here changes what they
*see*. It needs nothing from this plan. Its reader of a file's parts and the size reader of
section 7 are the same code (`client/picture`, section 3).

## 9. Building and shipping (P22)

| Platform | libwebp for the decoder program |
| --- | --- |
| Linux, release archive and `./build.sh` | The system's `libwebp.so.7`, loaded at run time: Fedora and Arch `libwebp`, Debian and Ubuntu `libwebp7` |
| Windows, release archive and `./build.sh windows` | Built into the program, as a static library from the pinned libwebp 1.6.0 source by `deploy/build-windows-webp.sh` |
| Windows, `build.ps1` | None for now: WebP pictures do not show in a client built that way. The plan was the static library from the pinned HayChat release, but no release has one, and one would have to be added to the release's files |

- **The decoder program** is one more file next to the client in both archives. `./build.sh`,
  `build.ps1`, `deploy/release-artifacts.sh`, `dev.sh` and `check.sh` build it. One left over from
  another version is noticed by the version in its answer: the check runs again, pictures are off,
  and Settings asks for a restart.
- **Development image:** `libwebp` is in it already, as part of another package; it gets its own
  line in `dev/install-packages.sh`. New is `compiler-rt` (41 MB), which AddressSanitizer needs.
- **No C code of our own.** libwebp's interface is small and stable, so Odin binds it directly, as
  `client/opus` does. `HAYCHAT_WEBP_LIBRARY` points to another copy, for tests.
- **When it is missing**, only WebP is affected: "WebP pictures need libwebp", with **Save…**.
- **Licences:** libwebp is BSD with a patent grant. Its `COPYING` and `PATENTS` go to
  `deploy/licenses` and `THIRD_PARTY_NOTICES.md`. `core:image` is part of Odin, already listed.
- **CI:** `HAYCHAT_REQUIRE_PICTURE_TESTS=1` in `check.sh` makes a missing library or a missing
  sandbox a failure instead of a skip.
- **Upkeep:** the client gains a duty. A hole in libwebp means a new Windows release; on Linux the
  distribution fixes it.

## 10. Tests

- **Our own pictures**, made by a script and committed, under 200 KB together: each format small,
  with transparency, gray, CMYK, 16-bit, progressive, interlaced, all eight orientations, animated
  GIF and WebP with every disposal mode. The expected pixels are committed as well, shrunk to a
  few KB each. The script that made them uses Pillow; CI does not need it.
- **Hostile files**, a few KB each: cut off, huge claims, wrong type, too much data, thousands of
  passes, a lossless and a hierarchical JPEG, endless animation, a frame outside the canvas. The
  test checks the answer, the time and the memory.
- **The isolation**: each attempt of the table in section 3 must fail, on both platforms, in a
  test that fails if the lock-down is taken out. That includes shared memory, a stack that grows
  down, and the large read-only mapping: the test looks at the memory in use *and* at the page
  tables (`VmPTE`). On Linux also one with glibc's own fall-back: a thread must still start when
  the filter refuses `clone3`.
- **A misbehaving process**, one test per row of the table: one byte and then nothing, a flood, a
  false size and a flood, never reading, ending in the middle of a 2 MB write. Each must end by
  the deadline, leave no process behind, and let the next picture show. One more: the decoder
  starts with `SIGPIPE` not blocked, and with no file open but its three, also when the client has
  one that programs would inherit. And: the client was started with `SIGCHLD` ignored; the
  decoder's process ID belongs to another program by now.
- **Every protection by itself**: the limits, the process group, the closed `/proc` entry and the
  rest are read back from the kernel for a decoder that has locked itself down, because most of them
  stop what the filter stops as well. For I1 each one was taken out once, and a test failed each
  time.
- **Signatures**: a message with sizes still verifies after its file was removed by an admin, by
  the SQL helper and with a deleted message; sizes outside the range are refused by the router,
  and read as 0 and 0 in a sealed message.
- **The mark for direct messages**: an own message with a verified signature sets it; one without a
  signature, one signed with another key, and both kinds of tombstone do not.
- **Memory**: `ODIN_TEST_FAIL_ON_BAD_MEMORY` as everywhere; the texture cache with counted
  textures, as for video.
- **A diagnostic**, `client --picture-check FILE…`: JSON lines with format, size, time, memory and
  result, like `--screen-check`. For us and for testers with a picture that does not show.
- **Live proof**, `./dev.sh live --pictures`, two headless clients in an encrypted room, in two
  steps because the packages come in two steps:
  - With I4, which moves bytes only: a file arrives in memory with the right hash; four downloads
    while a **Save…** finds a slot, and the chat latency stays as in the attachment proof; an
    admin removes a file while it loads, and it is gone from memory; nothing loads in a direct
    conversation without an answer; a Public room loads nothing while registration is Open, loads
    after the mode changes, and loads with the room's own choice.
  - With I5, which needs I1 and I3 as well: each format arrives and its pixels have the expected
    hash; a false size; a hostile file, after which the next picture still shows; three broken
    files from one member, after which another member's pictures still load by themselves.
- **UI smoke**: a picture in a row (colours checked), **Show picture**, the larger view with its bar
  and Esc, a GIF that plays and stops with the setting, a failed picture, a removed one.

**Fuzzing** (decoding files with random changes, to find crashes) starts small: a fixed number of
cases with a fixed seed in `check.sh`, on every pull request, with AddressSanitizer: 100,000 each
for PNG (with the checksums put right again), JPEG, GIF and the header reader, which must find the
same size and turn again after #287's cleaning. In the prototype JPEG took 23 s, GIF 9 s and PNG
about 3 s of one core on a busy computer, so well under a minute in all. The cases are the same
everywhere, so this catches what we broke and not much else.

**Later, as a follow-up:** a nightly run on `main` with a random seed that is printed first, also
over libwebp built with the sanitizer, and a release that waits for it. Until then the long run is
by hand, `dev/picture-fuzz.sh`, by whoever changes the Odin pin or a decoder.

## 11. Decisions

| # | Decision |
| --- | --- |
| P1 | **Odin's `core:image` for PNG and JPEG, libwebp for WebP, our own GIF decoder.** Not SDL3_image: its authors exclude untrusted files (section 2). |
| P2 | **The first bytes choose the decoder**, one of four. Names and media types never do. |
| P3 | **One short-lived, locked-down process per picture**, a small program of its own on both platforms (section 3). |
| P4 | **No isolation, no pictures.** On Windows only the file card until the lock-down works and is proven; a job object alone does not count. Never a fallback inside the client. |
| P5 | **Fixed limits, checked from the header before a decoder is called** (section 4). |
| P6 | **Decoding starts after the whole file passed its hash check.** No picture is shown while it still downloads. |
| P7 | **D19 is replaced** by the sentence in section 6. Files are still never run or handed to another program. |
| P8 | **Pictures in view load automatically up to 10 MB**, in rooms of every kind except P24. **Show picture** goes up to 32 MB. |
| P9 | **In a direct conversation only once the user has written to that person**, stored as a mark per person on the device. Only an own message with a verified signature sets it. Otherwise a button. |
| P10 | **One switch**, beside the choice per room (P24) and the mark per person (P9). All on the device. |
| P11 | **Pictures use 2 of the 4 download slots and give way to Save….** |
| P12 | **Memory first; a disk cache later as part of #85's**, encrypted, 500 MB, not in the backup. |
| P13 | **A removed or deleted picture goes at once**, from the screen, memory and disk. |
| P14 | **Width and height, as shown, join the signed or sealed reference.** New protocol version and migration. The router checks the range; tombstones keep both. |
| P15 | **The stated size only lays out the row.** It is never trusted for decoding. |
| P16 | **One fixed gray behind every picture**, on which black and white can both be seen. |
| P17 | **Animations play while in view in the active window**, with a setting to turn that off, which follows the desktop's wish for less motion. Four at once, on one shared beat, up to 4 MP, with half a processor core for all of them; over that they slow down. A click stops one, and one that flashes stops by itself (section 7). Animated WebP shows its first picture at first. |
| P18 | **A larger view in the same window**, with Left, Right, Esc and Save…. No zoom at first. |
| P19 | **The upload chip keeps its icon.** A picture there is a follow-up. |
| P20 | **EXIF orientation is applied, colour profiles are ignored.** |
| P21 | **Location and camera data is removed before sending, on by default:** #287, its own package. |
| P22 | **System libwebp on Linux; on Windows our own pinned build, inside the decoder program.** Missing libwebp turns off only WebP. |
| P23 | **All decoders together take at most about 0.9 GB**, in two classes with a hard limit each, on the address space. Still pictures: JPEG and lossy WebP up to 25 MP, the rest up to 16 MP, with more than 8 bits for each colour up to 9 MP. |
| P24 | **In Public rooms of a server with open registration, a button.** Per room, **Always load pictures here** turns loading on; on the device, off at first. |
| P25 | **A picture never looks like HayChat:** always a frame and a plate of another colour, and a bar of our own in the larger view. Pictures are decoded only in the chat and in the larger view. |
| P26 | **The client trusts nothing the process does:** one deadline for the whole exchange, always kill and then collect, `SIGPIPE` blocked, every field checked. Failures count per sender, not per room. |
| P27 | **A row never changes its size once laid out.** Every picture is fitted into the space reserved for it, with or without a stated size. |
| P28 | **The user's own pictures are not held back** by P9 and P24: they load by themselves in every conversation. Own is what verifies with this profile's own identity key. |

## 12. The order of work

Each package can be reviewed and merged alone.

| Package | Content | Size | Risk |
| --- | --- | --- | --- |
| **I0** Windows trial | **Done:** a token without rights, started inside a container, see section 3. It gives the same result on Windows 10 and 11 with their updates. No product code. | Small | None by itself |
| **I1** Decoder | `client/picture` and `picture-decoder/`: signatures, header reader, limits, orientation, GIF, libwebp, shrinking; the Linux lock-down and the client's side of the pipe; the check before the first picture; `--picture-check`; test files, fuzzing; the program in the Linux builds. Nothing is visible yet. | Large | High: the untrusted bytes |
| **I2** Windows | **Written:** the lock-down as I0 found it, its proof, libwebp for Windows, licences, `build.ps1` (without WebP). | Medium | Medium: works on Windows 10, 11 and Server 2025, all of them virtual machines |
| **I3** Size in the message | Protocol (52), migration (30), v3 signatures, sealed keys, vectors, the router's check, tombstones and reports. The header reader comes from I1. | Medium | Low |
| **I4** Loading | Download into memory, queue, slots, the rules and marks of section 5, settings, forgetting; headless commands and the first half of the live proof. | Medium | Medium: changes the transfer worker |
| **I5** In the chat | The picture row with its frame, texture cache, states, **Show picture**, a file card after the second crash, docs (D19; which Windows shows no pictures), UI smoke, the second half of the live proof. GIFs show their first picture. After #281. | Large | Medium |
| **I6** GIFs play | The shared beat, the choice of four, the processor budget, focus, the setting, less motion, flashing. | Medium | Low: measured, and much of it existed as a prototype |
| **I7** Larger view | Section 7: the cover with HayChat's bar, one more decoding for the display, Left, Right, Esc, **Save…**, the GIF in it. | Small | Low |
| **I8** Disk cache | Section 6. After #85's cache. | Small | Low |
| **#287** | Section 8, metadata. Can start now. | Medium | Medium: changes what users send |

I0 and I1 can both start now and do not wait for each other. I2 needs both. I4 can run beside I1.
I3 needs the header reader, from I1. I5 needs I1, I3 and I4, and I6
follows it directly, because GIFs that do not move will be the first thing people miss. Testers on
Linux see pictures after I5, on Windows when I2 is in as well.

In the prototype the playing loop of I6 is about 20 lines in the process and about 100 in the
client, with the budget. The rest is the rules around it and their tests.

**Made smaller after the second review.** Left out of the first version: a class for pictures up to
50 MP, the plate chosen by the picture's brightness, zoom in the larger view, the picture on the
upload chip, playing animated WebP, the switch per server and the choice of the size limit, and the
nightly fuzz run. The separate program is the one change that adds a file, and it is worth it: I1
no longer waits for the Windows trial.

**Risks**

- **Windows may not be locked down well enough.** Then people on Windows keep file cards, and the
  Linux work stands as it is.
- **Odin's decoders are young.** The JPEG decoder was rewritten in 2025 and 2026. The process is
  what makes this acceptable; it is not optional.
- **A new system call** in a later glibc could break decoding. `ENOSYS` lets glibc fall back, and
  the check before the first picture turns the rest into a message in Settings.
- **Traffic** for operators with a slow line (section 5).
- **Swap.** Decoded pictures of encrypted rooms are in memory, as message texts are today, and can
  reach the swap file.

**Follow-ups, not part of this:** pictures over the limits of section 4; playing animated WebP;
zoom in the larger view; a small picture on the upload chip; the nightly fuzz run; a processor
budget per sender; pasting a picture from the clipboard; a limit for automatic loading announced by
the server; a grid for several pictures; colour profiles; animated PNG; how often a GIF wants to
repeat; stopping GIFs when nobody has touched the computer for some minutes; hiding a picture behind
a spoiler; AVIF and HEIC (iPhones save HEIC, so a photo sent as such stays a file card).

## 13. What the maintainer decided (2026-12-24)

| Question | Decision |
| --- | --- |
| Something other than SDL3_image? | Yes, the decoders of section 2 (P1). |
| Width and height in the message? | Yes, with a new protocol version and migration (P14). |
| Load automatically up to 10 MB, in direct messages only once the user has written to that person? | Yes (P8, P9). |
| Should GIFs move? | **Yes, while they are in view and HayChat is the active window**, with a setting to turn it off (P17). My first version proposed only while pointed at. |
| Remove location and camera details before sending? | Yes, on by default, as #287 (P21). |
| May Linux show pictures before Windows? | Yes. |
| No disk cache at first? | Yes (P12). |
| How large may a photo be? | JPEG and lossy WebP up to 25 MP from the start, because many phones take 24 MP by default; PNG, GIF and lossless WebP up to 16 MP (P23). |
| What does Windows show while the process cannot be locked down? | **Only the file card.** A job object alone does not count. Pictures start there once the lock-down works and is proven (P4). |
| Public rooms on servers where anyone can sign up? | **Pictures do not load by themselves**; the card has **Show picture**. Per room, "always load pictures here", on the device, off at first (P24). The size limit and the rule for direct messages stay. |

## 14. What was measured, and what was not

**Measured** on one Linux PC (Fedora 45, kernel 7.3) in containers without a network: the decoder
comparison, the hostile files, the fuzzing, three versions of the Linux process with their attempts
to escape, to hang the client and to take more memory than allowed, `ENOSYS` against `EPERM` under
two versions of glibc, Debian 13 and Flatpak, the memory of each class, the cross-builds of
libwebp and of a small Odin decoder for Windows (not run there). In the real client, built with the
prototype inside: the start of a process, and playing GIFs with and without a graphics card. In
small test programs: the processor budget for GIFs, and telling a slow renderer by its processor
time.

After the first round the PC was busy with other work (a load of 80 to 160 on 48 cores), so
read its times as upper values. The percentages are processor time, which suffers less from that.

**Measured for I1:** the memory of each kind of picture at its limit, with files close to 32 MB (at
least 52 MB were left), and its tests on Debian 12 and 13 and Ubuntu 22.04 and 26.04.

**Measured for I6:** the tables in "Details for package I6" (section 7), and about 10 million
changed GIFs played with AddressSanitizer, without a crash.

**Measured for I0:** what section 3 lists, on Windows Server 2025 in a virtual machine, and again on
Windows 10 and 11 in two more (section 3, Windows 10 and 11).

**Measured for I2:** what section 3 lists under What I2 does, on the same virtual machine.

**Not measured:** Windows on real hardware; I1's program inside Flatpak (only the first prototype ran
there); Arch, and older kernels, because a container uses the computer's own, 7.3; a slow PC (the
limits assume four times slower); a real screen, whose refresh rate only lowers the number of
redraws; playing animated WebP in the client. The GIFs were made by a script, with noise that is
harder to decode than most memes. The comparison with Pillow uses pictures I generated plus
PngSuite, not a large collection of real photos.

**Sources:** [SDL_image README](https://github.com/libsdl-org/SDL_image/blob/main/README.md) ·
[SDL_image advisories](https://github.com/libsdl-org/SDL_image/security/advisories) ·
[stb README](https://github.com/nothings/stb) ·
[libpng advisories](https://github.com/pnggroup/libpng/security/advisories) ·
[CVE-2023-4863](https://github.com/advisories/GHSA-j7hp-h8jx-5ppr) ·
[seccomp(2)](https://man7.org/linux/man-pages/man2/seccomp.2.html) ·
[Chromium sandbox design](https://chromium.googlesource.com/chromium/src/+/main/docs/design/sandbox.md) ·
[WCAG 2.2, Pause, Stop, Hide](https://www.w3.org/WAI/WCAG22/Understanding/pause-stop-hide.html) ·
[PngSuite](http://www.schaik.com/pngsuite/)
