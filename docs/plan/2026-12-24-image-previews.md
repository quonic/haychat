# HayChat: pictures in the chat (#142) (2026-12-24)

> **Status (2026-12-24).** Design for #142, no code yet. Revised after a review of the first
> version and the maintainer's answers: the decisions are in section 13, no question is open.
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
- Every picture is decoded in its own short-lived process that can do nothing but read the file
  from a pipe and write pixels to a pipe. On Linux a prototype does this in a few milliseconds.
  **Windows has not been tried**, and trying it is the first step of the work. Until the process
  is proven to be locked down there, HayChat on Windows shows file cards as today.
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
| `main` handles special switches (`--headless`, `--screen-check`) before it takes the profile lock or starts SDL. | `client/app.odin:44-84` |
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
- **WebP: libwebp and libwebpdemux**, bound directly from Odin and loaded at run time. On Linux
  the system's (almost every desktop has it). On Windows our own build: a decoder-only DLL of
  libwebp 1.6.0 cross-compiled in the test in one second, 323 KB, needing nothing but Windows'
  own libraries. The 1.3.2 in Odin's folder does contain the fix for
  [CVE-2023-4863](https://github.com/advisories/GHSA-j7hp-h8jx-5ppr), the libwebp hole that was
  exploited in 2023, but we could not update it without waiting for Odin.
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

**Which executable.** Either the client's own, started with a hidden switch, or a small separate
one next to it. The prototype on Linux uses the first and would work with either. Windows may only
work with the second, so **the Windows trial below decides, for both platforms, before package
I1 merges**.

### Linux

Two prototypes exist (not part of this pull request). The second, about 400 lines of Odin with
its GIF decoder, follows the review and does this:

1. The client starts the process with `posix_spawn`: two pipes, `/dev/null` as standard error,
   every other file closed, an almost empty environment.
2. The process asks to be killed with its parent, and makes itself the first choice of the
   kernel's out-of-memory killer (`oom_score_adj` 1000).
3. It loads libwebp. After this it never needs a file again.
4. It turns crash dumps off (`PR_SET_DUMPABLE`). Without this the system's crash handler ran for
   every crash: it took 80 ms and could have kept a copy of the picture.
5. It sets hard limits: memory (section 4), no new files, no children, no file writes.
6. It sets `no_new_privs` and a seccomp filter: a list of the 11 system calls it may still make.
   `read` works only on standard input and `write` only on standard output. `mmap` and `mprotect`
   work without executable memory. The rest are `munmap`, `mremap`, `madvise`, `brk`, `exit`,
   `exit_group` and `rt_sigreturn`. No lock call (`futex`) and no clock is needed.
7. Only then does it read the file.

**A call that is not on the list fails with `ENOSYS`** ("this kernel does not have it"), not with
`EPERM` ("not permitted"). When glibc tries a new call and gets `ENOSYS`, it falls back to the
old one. With `EPERM` it gives up. Tested with glibc 2.43 and 2.41 and a filter that refuses
`clone3` and `faccessat2`: with `EPERM`, starting a thread, `faccessat` and `posix_spawn` all
failed; with `ENOSYS` all three worked.

What happened when the locked-down process tried to misbehave:

| Attempt | Result |
| --- | --- |
| Open a file, open a socket, start a program, copy itself, signal a process, map executable memory, take a priority lock, write to standard error | `ENOSYS`; nothing happens |
| Write to a bad address; index out of bounds | It ends; the client knows after 0.9 ms |
| Allocate for ever | It ends at 252 MB |
| Loop for ever; answer one byte and then loop; never read the file | Killed at the deadline (set to 500 ms in the test) |
| Flood the output; claim 65,535 × 65,535 pixels and flood | Refused and killed after 1 ms |
| End while the client is still writing 2 MB to it | Reported as failed; the client goes on |

After every attempt the client had no process left over, went on, and only that one picture
failed. The first prototype hung for ever in three of these cases and let the process write to
the terminal, as the review found. I reproduced all four.

The lock-down worked the same with glibc 2.43 (Fedora 44), with glibc 2.41 and libwebp 1.5
(Debian 13), inside rootless podman, and inside Flatpak (Freedesktop runtime 26.08); the last two
were tried with the first prototype. It needs no user namespaces, which some distributions and
Flatpak forbid. `seccomp()` needs Linux 3.17
([man page](https://man7.org/linux/man-pages/man2/seccomp.2.html)), and the memory limit as used
here 4.7. I tried only kernel 7.3. Landlock is not needed: the filter already refuses every call
that opens a file.

**The filter is written for x86-64.** On another architecture there are no pictures until someone
writes and tests its list.

**A check at every client start.** Before the first picture, one process locks itself down, tries
to open a file and a socket, and decodes four tiny built-in pictures. If an attempt succeeds or a
picture fails, pictures are off and Settings says why.

### The client's side of the pipe

The process may be under someone else's control, so the client treats its answer as hostile too.

- **One deadline covers the whole exchange**: writing the file, the answer and every byte of the
  pixels. Both pipes are non-blocking in the client, so no write or read can hang.
- **Every ending is the same:** kill (`SIGKILL`), then collect the process (`wait4`). Never only
  collect, because a process that is blocked in a write never ends by itself. That also leaves no
  zombies.
- **One decode thread** serves all processes in one loop. It starts with the first picture and
  lives as long as the client. "Killed with its parent" follows the *thread* that started the
  process, so a thread that ended early would take its pictures with it.
- **`SIGPIPE` is blocked in that thread.** The process may refuse a file from its first bytes
  while the client is still writing. Without this the whole client ends: reproduced, exit code
  141. Ignoring the signal in the whole program would be inherited by the programs it starts.
- **`posix_spawn`, not Odin's `process_start`.** The latter uses `fork`, which copies the memory
  tables of the whole client. In a running client with 128 MB of extra memory in use, the call
  took 19 to 25 ms with `fork` and 0.4 to 0.8 ms with `posix_spawn` (medians of 60).

The answer is a fixed block of numbers, then pixels:

| Field | Allowed | Otherwise |
| --- | --- | --- |
| Magic number and version | Exactly ours | Failed |
| Result | Shown, failed, too large, not a picture, needs the large class (section 4) | Failed |
| Animated; brightness | 0 or 1; light or dark | Failed |
| Real width and height | 1 to 16,383 each | Failed |
| Width and height of the pixels | 1 to the box the client asked for | Failed |
| Time of one picture of an animation | 0 to 65,535 ms | Under 20 ms counts as 100 ms, as in browsers |
| Pixels | Exactly width × height × 4 bytes | The client never reads more |

The buffer for the pixels is allocated after these checks. A process that was taken over can then
only show a wrong picture. It cannot read a file, reach the network or see another message.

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

**Not tried.** The design follows the
[Chromium sandbox](https://chromium.googlesource.com/chromium/src/+/main/docs/design/sandbox.md),
which solves the same problem without administrator rights: the process starts suspended with a
token that has no privileges, at untrusted integrity, inside a job object that allows one process
and limits its memory, with mitigations that forbid child processes and code made at run time.

**The trial (package I0) is the first step of all the work.** It has a fixed, short time, runs on
a Windows virtual machine, and writes no product code. It answers:

| Question | What decides |
| --- | --- |
| The client's own executable, or a small separate one? | Whether each starts at all when locked down. The client imports SDL3 and so `user32`, which Windows' strongest lock-down forbids. I expect the separate one, with libwebp built in, so that it needs no DLL of ours. |
| A restricted token, or AppContainer without capabilities? | Which one refuses more of the attempts below, and works from a normal account. |
| Does it work from any folder? | HayChat is a zip that people extract anywhere: Downloads, the desktop, a second drive. AppContainer may need the folder's permissions changed; that would count against it. |
| What does a start cost with the virus scanner on? | The first start, the hundredth, and 20 at once. I expect 10 to 50 ms. |

If a start takes more than about 20 ms, the client keeps one or two processes started, locked down
and waiting. They have not seen a byte, so each still handles only one picture, and P3 holds. Only
if that is not enough is a process for several pictures looked at again.

**Proven means:** the locked-down process fails to open a file, the registry, a socket, the
clipboard, another process and a window, and fails to start a program. A test does this and fails
when the lock-down is taken out. There is no Windows machine in CI, so it runs on the virtual
machine before the package merges and before a release, and the client's own start-up check
repeats the file and the socket.

### When it cannot be locked down (P4)

Then there are no pictures: the file card stays as it is today and Settings says why. **This is
also the rule for Windows**, for as long as the lock-down is not proven there. A job object alone
does not count: it stops crashes, hangs and memory use, but not a process that was taken over.
HayChat never falls back to decoding without the isolation. Linux may have pictures first.

## 4. Limits (P5)

| Limit | Value | Why |
| --- | --- | --- |
| Automatic loading | 10 MB, can be set | Covers phone photos and most GIFs |
| Width and height | 16,383 each | The most WebP can have |
| Pixels, still picture | 50 million | A 48 MP phone photo |
| Pixels, playing animation | 4 million | 1920×1080 is 2 million; larger ones show their first picture |
| Time, still picture | 5 s for the whole exchange | Largest allowed: 1.2 s here; leaves room for a PC four times slower |
| Time, animation | 5 s to the first picture, 1 s for each further one | |
| Pictures in memory, as files | 64 MB, least recently used goes first | About 30 photos or 200 memes |
| Textures | 64 MB, least recently used goes first | At least 27 full cards at 2× density |

**Memory of the decoders (P23).** Every process has a hard limit on the memory it can write to
(`RLIMIT_DATA`; the address space is not limited, because libraries only reserve it). There are
three classes:

| Class | For | Limit | Measured peak | At once |
| --- | --- | --- | --- | --- |
| Normal | Up to 16 MP | 256 MB | 16 MP: PNG 190, JPEG 87, WebP 65 MB | 2 |
| Large | Up to 50 MP | 768 MB | 48 MP: PNG 553, JPEG 261, WebP 189 MB | 1, and no Normal beside it |
| Playing | Up to 4 MP | 96 MB | GIF: 4 to 32 MB (320×240 to 1920×1080) | 4 |

So all decoders together can never take more than 768 + 4 × 96 MB, about **1.15 GB**, and only if
someone posts pictures made for that. Memes stay in the tens of megabytes. The client picks the
class from the stated size; a Normal process that finds more pixels says so and a Large one takes
over. The total matters more than the hint to the out-of-memory killer, because some desktops
(systemd-oomd) end all processes of an application at once, not a single one.

The size is read from the file's header, by about 100 lines of our own, and checked **before** any
decoder is called and before anything is allocated. That is what stops decompression bombs. If a
decoder then reports another size, the picture is refused.

| Hostile file | Without our limits | In the second prototype |
| --- | --- | --- |
| PNG of 48 KB that claims 20,000×20,000 | SDL3_image opens it; stb takes 1.9 GB | Refused in 1 to 2 ms |
| WebP of 10 KB that claims 16,383×16,383 | libwebp takes 1.15 GB | Refused in 1 to 2 ms |
| JPEG of 536 KB with 3000 extra passes over 8000×8000 | 4.6 to 13 s of work, depending on the decoder | Refused, over 50 MP; a smaller one is killed at 5 s |
| 200 MB of zeros behind a 16×16 PNG | stb takes 201 MB | Refused |
| SVG, BMP, TIFF, XCF or text under a picture's name | SDL3_image opens three of the five | Refused |
| GIF with 100,000 pictures | – | First picture in 13 ms (first prototype); the rest one at a time |

Other cases:

- **JPEG kinds.** Only baseline, extended and progressive files, the ones cameras and programs
  make. Odin also reads lossless, arithmetic-coded and hierarchical ones, in the same unchecked
  code. Our header check refuses those, and a file with the hierarchical marker (`DHP`) at all,
  because only in such a file does Odin accept a second frame header (`jpeg.odin:169`), which our
  check would not see. All nine of my own JPEG files pass, including CMYK and gray.
- **Cut-off files.** They cannot happen on the way, because the hash is checked first. A sender's
  file can be cut off already: a JPEG then shows what there is, a PNG or WebP is refused, a GIF
  shows its first picture.
- **EXIF orientation** is applied, or phone photos lie on their side (P20).
- **Colour profiles** are ignored; every picture is treated as sRGB. Photos in a wider colour
  space (iPhone) look slightly paler than they should. A follow-up if someone minds.
- **Transparency** (P16). A black drawing on a transparent background disappears on a dark window.
  The process therefore reports how bright the visible part is, and the picture gets a light plate
  if it is dark and a dark plate otherwise. The plate belongs to the picture, not to the theme, so
  this also holds if HayChat gets a light theme.
- **A file that failed** is remembered until the client ends and not tried again. If three
  pictures of one conversation hit the time limit or crash, automatic loading stops there until
  the client restarts. **Show picture** still works.

## 5. Automatic loading

**What is loaded (P8).** A picture loads automatically when all of these hold: its media type is one
of the four, its stored size is at most the limit, its stated width and height are within the
limits, it is in view or within one window height of it for 150 ms, the window is not minimised
or hidden, and the rules below allow it. Everything else shows **Show picture (3.4 MB)**.
SDL cannot tell whether a connection is metered, so the switch has to do.

**Where a picture is decoded at all (P25):** in the transcript, on the upload chip and in the
larger view. Nowhere else: not for the conversation list, which knows the last message's files
(`lastAttachments`) and shows only text, and not for a later notification.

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
scrolling up would remove it again. The mark is set

- when the user sends that person a message;
- when the client sees a message of the user's own there, in the history or from another device.
  So existing conversations are right from the start.

**Show picture** loads that one picture and does not set the mark: being curious once is not the
same as having written to someone. Deleting a message does not take the mark away. The
conversation's menu has the same **Always load pictures here**, which shows the mark and can set
it. Turned off there, it stays off until the user turns it on again, also when they write.

Restricted accounts get no rule of their own. They can only write to people they share a room with
and to admins, and the rules above cover them.

**Switches (P10).** Settings → General: **Load pictures automatically** (on), **up to** (1, 5,
10 or 25 MB) and **Play GIFs** (on). Server settings: **Load pictures automatically on this
server** (as in Settings, or never). All of it stays on the device. New `config.json` keys:

| Key | Where | Value |
| --- | --- | --- |
| `picture_auto_load`, `picture_auto_load_max_bytes`, `picture_play_animations` | Top level | on, 10 MB, on |
| `picture_auto_load` | Per server | As in Settings, or never |
| `picture_rooms` | Per server | Room IDs with **Always load pictures here** |
| `picture_people` | Per server | Account ID and yes or no, like `user_voice` |

**What the server learns.** Each download tells it that this session fetched this file at this
time. It already knows nearly as much: a client fetches a room's history to show it, and reports
its read position (protocol 11). It does not tell the sender. What is new is the finer time, and
someone who watches the connection sees the size. The user guide should say it in one sentence.

**Downloads (P11).** The transfer worker learns to download into memory, up to a fixed length,
with the same checks as today; nothing is decoded before the whole file has passed them (P6).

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

**When a picture must go (P13).** One procedure forgets a blob: it stops its download and decoder,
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
`client/AGENTS.md` and two code comments. The package that shows the first picture changes them.

One thing happens in the client itself, and only to a file the user picks to send: our own code
reads its header for the size (section 7) and, with #287, its list of parts. It decodes nothing.

## 7. The interface

### The picture's size before it arrives (P14, P15)

Without it, the row must grow when the picture arrives. Rows above the view do not move the text,
but one in view does, and new memes arrive exactly there. So the reference to a file gets a width
and a height.

- **Which size:** the size as shown, after the EXIF orientation is applied. A phone photo stored
  lying down but shown upright states the upright size.
- **Valid:** both 0 (not known, not a picture) or both 1 to 65,535.
- **Unencrypted messages:** two fields in `AttachmentRef`, covered by the sender's signature
  under new labels, `"haychat-room-plain-v3"` and `"haychat-dm-plain-v3"`. As with v2, the new
  label is used only when a listed file has a size, so every stored signature stays valid. This
  raises the protocol version.
- **Encrypted messages:** two optional keys, `width` and `height`, in each entry of the sealed
  `"attachments"` list. The decoder already skips keys it does not know
  (`common/e2ee.odin`, `cborReadSealedAttachment`), so old messages stay valid. Raise
  `SEALED_ATTACHMENT_ENTRY_MAX_SIZE`. The server sees nothing new.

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
- **A tombstone keeps both columns**, as it keeps the name. Without them the signature of a
  message with a removed file would no longer verify. The statements that make tombstones, and
  `deploy/sql/remove-attachment.sql`, must not clear them, and a test says so.

**The sender's client reads the size itself**, from the header, when a file is attached. It uses
the same small reader as section 4, which is our own checked code, only reads a few fields, and
here only sees files the user picked. #287 reads the same parts in the same place. So clients on
Windows state sizes too, even while they show no pictures.

**The claim is only used to lay out the row**, to choose the memory class, and to skip a picture
that says it is too large. The decoder's own limits do not look at it.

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
  always has a visible frame, in every state, and its plate is never the colour of the chat
  behind it: the dark plate is lighter than that.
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
| Pictures are off or not possible here | The file card of today |

### GIFs and other animations (P17)

**They play while they are in view and HayChat is the active window.** Settings → General
**Play GIFs** turns this off; then the first picture stands still with a small **GIF** or **WebP**
label, and the animation plays only in the larger view. The setting is also the way to stop
movement that the web's accessibility rules ask for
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
  so a fast GIF keeps its speed. With the software renderer the beat is 100 ms.
- **Four play at once**, the lowest four of which at least half is in view. The others show their
  first picture.
- **At most 4 million pixels** (section 4). A larger GIF shows its first picture.
- **At most half a core each.** The client reads the process's processor time. One that needs more
  over 5 s stops where it is and gets a play button. This also holds on a slow PC.
- **Late pictures are not caught up.** The GIF then plays slower.
- **When the window is no longer active**, playing stops at once, and nothing is redrawn. The
  process waits on its full pipe and is ended after 10 s; the GIF then starts from the beginning.
  The same holds for a GIF that leaves the view. While the larger view is open, only its picture
  plays.

### The larger view (P18)

A click, or Enter on the focused row, opens the picture over the window, fitted into it, on a
dark cover. **A bar of HayChat's own stays at the top**, with the sender, the file name, **Save…**
and a close button. The picture is drawn only below it, at every zoom, so it cannot imitate a
HayChat window (P25). Transparent pictures get a checkerboard there. Plus, minus, 0 and the wheel
zoom, dragging moves, Left and Right go to the other loaded pictures of the conversation, and Esc
or a click beside it closes. It asks for at most 4096 × 4096 pixels and 16 million in all, which
is 64 MB. It is drawn in the same window, not a new one.

### The upload chip (P19)

The chip shows a small picture (40 × 40) in place of the file icon. It goes through the same
process, because a meme from the web is just as untrusted before it is sent. Where there is no
process, it keeps the icon.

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
section 7 are the same code, so whichever comes second uses the first one's.

## 9. Building and shipping (P22)

| Platform | WebP | The rest |
| --- | --- | --- |
| Linux, release archive and `./build.sh` | The system's `libwebp.so.7` and `libwebpdemux.so.2`: Fedora and Arch `libwebp`, Debian and Ubuntu `libwebp7` and `libwebpdemux2` | In the client |
| Windows, release archive | `haychat-webp.dll`, cross-built from the pinned libwebp 1.6.0 source by a new `deploy/build-windows-webp.sh`, like `build-windows-video.sh` | In the client |
| Windows, `build.ps1` | The same DLL from the pinned HayChat release, like the other wrapper DLLs | In the client |

- **If the Windows trial chooses a separate executable**, both archives carry one more file next to
  the client, and `./build.sh` and `build.ps1` build it. On Windows libwebp is then built into it
  and there is no `haychat-webp.dll`. A decoder left over from another version is noticed by the
  version in its answer: pictures are off, and Settings asks for a restart.
- **No C code of our own.** libwebp's interface is small and stable, so Odin binds it directly, as
  `client/opus` does. `HAYCHAT_WEBP_LIBRARY` points to another copy, for tests.
- **When it is missing**, only WebP is affected: "WebP pictures need libwebp", with **Save…**.
- **Licences:** libwebp is BSD with a patent grant. Its `COPYING` and `PATENTS` go to
  `deploy/licenses` and `THIRD_PARTY_NOTICES.md`. `core:image` is part of Odin, already listed.
- **CI:** `libwebp` in `dev/install-packages.sh`. `HAYCHAT_REQUIRE_PICTURE_TESTS=1` in `check.sh`
  makes a missing library or a missing sandbox a failure instead of a skip.
- **Upkeep:** the client gains a duty. A hole in libwebp means a new Windows release; on Linux the
  distribution fixes it.

## 10. Tests

- **Our own pictures**, made by a script and committed, under 200 KB together: each format small,
  with transparency, gray, CMYK, 16-bit, progressive, interlaced, all eight orientations, animated
  GIF and WebP with every disposal mode. Expected pixels come from Pillow.
- **Hostile files**, a few KB each: cut off, huge claims, wrong type, too much data, thousands of
  passes, a lossless and a hierarchical JPEG, endless animation, a frame outside the canvas. The
  test checks the answer, the time and the memory.
- **The isolation**: each attempt of the table in section 3 must fail, on both platforms, in a
  test that fails if the lock-down is taken out. On Linux also one with glibc's own fall-back:
  a thread must still start when the filter refuses `clone3`.
- **A misbehaving process**, one test per row of the table: one byte and then nothing, a flood, a
  false size and a flood, never reading, ending in the middle of a 2 MB write. Each must end by
  the deadline, leave no process behind, and let the next picture show.
- **Signatures**: a message with sizes still verifies after its file was removed by an admin, by
  the SQL helper and with a deleted message; sizes outside the range are refused by the router,
  and read as 0 and 0 in a sealed message.
- **Memory**: `ODIN_TEST_FAIL_ON_BAD_MEMORY` as everywhere; the texture cache with counted
  textures, as for video.
- **A diagnostic**, `client --picture-check FILE…`: JSON lines with format, size, time, memory and
  result, like `--screen-check`. For us and for testers with a picture that does not show.
- **Live proof**, `./dev.sh live --pictures`, two headless clients in an encrypted room: each
  format arrives and its pixels have the expected hash; a false size; a hostile file, after which
  the next picture still shows; four pictures loading while a **Save…** finds a slot and the chat
  latency stays as in the attachment proof; an admin removes a file while it loads, and it is gone
  from memory; nothing loads in a direct conversation without an answer; a Public room loads
  nothing while registration is Open, loads after the mode changes, and loads with the room's own
  choice.
- **UI smoke**: a picture in a row (colours checked), **Show picture**, the larger view with its bar
  and Esc, a GIF that plays and stops with the setting, a failed picture, a removed one.

**Fuzzing** (decoding files with random changes, to find crashes):

| Run | What | When it fails |
| --- | --- | --- |
| In `check.sh`, on every pull request | A fixed number of cases with a fixed seed, 100,000 for each of PNG, JPEG, GIF and the header reader, with AddressSanitizer: about a minute of one core. The same cases everywhere, so it only catches what we broke. | The pull request is blocked |
| Every night, a new workflow `picture-fuzz.yml` on `main` | 30 minutes with a random seed, which is printed first. The file that failed is kept with the run. libwebp too, built from the pinned source with the sanitizer; in my trial the system's copy ran without it. | Someone looks into it the same week, and the release is blocked |
| Before a release and after a change of the Odin pin | Nothing by hand: `release.yml` first asks for the last nightly run on `main` and stops unless it passed and is at most 3 days old. | The release is blocked for whoever makes it |

There is no scheduled workflow today. If the forge cannot run one on our machines, the nightly
part becomes a job started by hand, and the release checks for that one.

## 11. Decisions

| # | Decision |
| --- | --- |
| P1 | **Odin's `core:image` for PNG and JPEG, libwebp for WebP, our own GIF decoder.** Not SDL3_image: its authors exclude untrusted files (section 2). |
| P2 | **The first bytes choose the decoder**, one of four. Names and media types never do. |
| P3 | **One short-lived, locked-down process per picture.** The Windows trial decides, before I1 merges, whether it is the client's own executable or a small separate one, for both platforms (section 3). |
| P4 | **No isolation, no pictures.** On Windows only the file card until the lock-down works and is proven; a job object alone does not count. Never a fallback inside the client. |
| P5 | **Fixed limits, checked from the header before a decoder is called** (section 4). |
| P6 | **Decoding starts after the whole file passed its hash check.** No picture is shown while it still downloads. |
| P7 | **D19 is replaced** by the sentence in section 6. Files are still never run or handed to another program. |
| P8 | **Pictures in view load automatically up to 10 MB**, in rooms of every kind except P24. |
| P9 | **In a direct conversation only once the user has written to that person**, stored as a mark per person on the device. Otherwise a button. |
| P10 | **The switch is global, with an override per server.** Both stay on the device. |
| P11 | **Pictures use 2 of the 4 download slots and give way to Save….** |
| P12 | **Memory first; a disk cache later as part of #85's**, encrypted, 500 MB, not in the backup. |
| P13 | **A removed or deleted picture goes at once**, from the screen, memory and disk. |
| P14 | **Width and height, as shown, join the signed or sealed reference.** New protocol version and migration. The router checks the range; tombstones keep both. |
| P15 | **The stated size only lays out the row.** It is never trusted for decoding. |
| P16 | **Transparent pictures get a light or dark plate** by their own brightness. |
| P17 | **Animations play while in view in the active window**, with a setting to turn that off. Four at once, on one shared beat, up to 4 MP and half a core each (section 7). |
| P18 | **A larger view in the same window**, with zoom, keyboard and Save…. |
| P19 | **The upload chip shows the picture**, through the same process. |
| P20 | **EXIF orientation is applied, colour profiles are ignored.** |
| P21 | **Location and camera data is removed before sending, on by default:** #287, its own package. |
| P22 | **System libwebp on Linux, our own pinned build on Windows.** Missing libwebp turns off only WebP. |
| P23 | **All decoders together take at most about 1.15 GB**, in three classes with a hard limit each. |
| P24 | **In Public rooms of a server with open registration, a button.** Per room, **Always load pictures here** turns loading on; on the device, off at first. |
| P25 | **A picture never looks like HayChat:** always a frame and a plate of another colour, and a bar of our own in the larger view. Pictures are decoded only in the chat, on the upload chip and in the larger view. |
| P26 | **The client trusts nothing the process does:** one deadline for the whole exchange, always kill and then collect, `SIGPIPE` blocked, every field checked. |
| P27 | **A row never changes its size once laid out.** Every picture is fitted into the space reserved for it, with or without a stated size. |

## 12. The order of work

Each package can be reviewed and merged alone.

| Package | Content | Size | Risk |
| --- | --- | --- | --- |
| **I0** Windows trial | Section 3: which executable, which kind of lock-down, any folder, the start cost. A short, fixed time; the result goes into this document. No product code. | Small | None by itself; it settles the largest one |
| **I1** Decoder | `client/picture`: signatures, header reader, limits and classes, orientation, GIF, libwebp binding, shrinking, plate; the Linux process and the client's side of the pipe; the start-up check; `--picture-check`; test files, fuzzing. Nothing is visible yet. | Large | High: the untrusted bytes |
| **I2** Windows | The process as I0 found it, its proof, libwebp for Windows, licences, `build.ps1`. If it cannot be proven, Windows keeps file cards. | Medium | High: untried |
| **I3** Size in the message | Protocol, migration, v3 labels, sealed keys, vectors, the router's check, tombstones. The header reader comes from I1 or #287. | Medium | Low |
| **I4** Loading | Download into memory, queue, slots, the rules and marks of section 5, settings, forgetting; headless commands and the live proof. | Medium | Medium: changes the transfer worker |
| **I5** In the chat | The picture row with its frame, texture cache, states, **Show picture**, the chip, docs (D19), UI smoke. GIFs show their first picture. After #281. | Large | Medium |
| **I6** GIFs play | The playing class, the shared beat, the choice of four, the processor limit, focus, the setting. | Small to medium | Low: measured, and both ends exist as a prototype |
| **I7** Larger view | Section 7. | Medium | Low |
| **I8** Disk cache | Section 6. After #85's cache. | Small | Low |
| **#287** | Section 8, metadata. Can start now. | Medium | Medium: changes what users send |

I0 comes first. I1 may begin beside it, with everything that does not depend on the executable,
but does not merge before I0 has its answer. I2 and I3 can run beside I4. I5 needs I1, I3 and I4,
and I6 follows it directly, because GIFs that do not move will be the first thing people miss.
Testers on Linux see pictures after I5, on Windows when I2 is in as well.

I6 is smaller than I first thought. In the prototype the playing loop is about 20 lines in the
process and about 80 in the client. The rest is the rules around it and their tests.

**Risks**

- **Windows may not be locked down well enough.** Then people on Windows keep file cards. I0
  finds out before anything is built on it.
- **Odin's decoders are young.** The JPEG decoder was rewritten in 2025 and 2026. The process is
  what makes this acceptable; it is not optional.
- **A new system call** in a later glibc could break decoding. `ENOSYS` lets glibc fall back, and
  the start-up check turns the rest into a message in Settings.
- **Traffic** for operators with a slow line (section 5).
- **Swap.** Decoded pictures of encrypted rooms are in memory, as message texts are today, and can
  reach the swap file.

**Follow-ups, not part of this:** pasting a picture from the clipboard; a limit for automatic
loading announced by the server; a grid for several pictures; colour profiles; animated PNG;
stopping GIFs when nobody has touched the computer for some minutes; hiding a picture behind a
spoiler; AVIF and HEIC (iPhones save HEIC, so a photo sent as such stays a file card).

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
| What does Windows show while the process cannot be locked down? | **Only the file card.** A job object alone does not count. Pictures start there once the lock-down works and is proven (P4). |
| Public rooms on servers where anyone can sign up? | **Pictures do not load by themselves**; the card has **Show picture**. Per room, "always load pictures here", on the device, off at first (P24). The size limit and the rule for direct messages stay. |

## 14. What was measured, and what was not

**Measured** on one Linux PC (Fedora 45, kernel 7.3) in containers without a network: the decoder
comparison, the hostile files, the fuzzing, two versions of the Linux process with their attempts
to escape and to hang the client, `ENOSYS` against `EPERM` under two versions of glibc, Debian 13
and Flatpak, the memory of each class, the cross-build of libwebp. In the real client, built with
the prototype inside: the start of a process, and playing GIFs with and without a graphics card.

During the second round the PC was busy with other work (a load of 80 to 160 on 48 cores), so
read its times as upper values. The percentages are processor time, which suffers less from that.

**Not measured:** anything on Windows; Arch and older kernels; a slow PC (the limits assume four
times slower); a real screen, whose refresh rate only lowers the number of redraws; animated WebP
in the client. The GIFs were made by a script, with noise that is harder to decode than most
memes. The comparison with Pillow uses pictures I generated plus PngSuite, not a large collection
of real photos.

**Sources:** [SDL_image README](https://github.com/libsdl-org/SDL_image/blob/main/README.md) ·
[SDL_image advisories](https://github.com/libsdl-org/SDL_image/security/advisories) ·
[stb README](https://github.com/nothings/stb) ·
[libpng advisories](https://github.com/pnggroup/libpng/security/advisories) ·
[CVE-2023-4863](https://github.com/advisories/GHSA-j7hp-h8jx-5ppr) ·
[seccomp(2)](https://man7.org/linux/man-pages/man2/seccomp.2.html) ·
[Chromium sandbox design](https://chromium.googlesource.com/chromium/src/+/main/docs/design/sandbox.md) ·
[WCAG 2.2, Pause, Stop, Hide](https://www.w3.org/WAI/WCAG22/Understanding/pause-stop-hide.html) ·
[PngSuite](http://www.schaik.com/pngsuite/)
