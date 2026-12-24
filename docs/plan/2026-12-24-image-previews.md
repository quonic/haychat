# HayChat: pictures in the chat (#142) (2026-12-24)

> **Status (2026-12-24).** Design for #142, no code yet. The open questions are in section 13.
> Protocol and migration numbers are placeholders: each package takes the next free number when
> it merges (#272, #277 and #280 already claim protocols 43 to 45).

`main` is at protocol 42 and schema migration 24. A picture in a message is a file card today:
an icon, a name, **Save…**. This document designs showing the picture itself. It is a separate
document because it is the first time the client decodes bytes that other people chose.

The maintainer decided the frame: the client decodes PNG, JPEG, GIF and WebP from the downloaded
file, loads pictures automatically up to a size limit, makes no thumbnail that the server could
see, and does the same in encrypted rooms and direct messages. HayChat is for "uploading memes
and sharing fun moments with friends", not for large files. The maintainer also named SDL3_image
as the decoder. **This document recommends against SDL3_image**; section 2 says why.

Read this whole file, `docs/plan/2026-11-19-file-attachments.md` (its decisions are written
D1 to D23 here) and the Attachments sections of `client/AGENTS.md` and `docs/protocol.md` before
starting a package.

**The short version**

- Odin's own decoders read PNG and JPEG, the libwebp library reads WebP, and a small decoder of
  our own reads GIF. The first bytes of a file decide its format, never its name.
- Every picture is decoded in its own short-lived process that can do nothing but read the file
  from a pipe and write pixels to a pipe. On Linux a prototype does this for about 2 to 10 ms a
  picture. **Windows is designed here but not tried.** Where the process cannot be locked down,
  HayChat shows file cards as today.
- Pictures up to 10 MB load automatically when they are in view. In a direct conversation with
  someone the user never wrote to, a button loads them.
- The sender states the picture's width and height in the message, so the chat reserves the
  right space at once. This is a protocol change.
- Removing the location and camera data from photos before upload is recommended as its own issue.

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
| A message's reference to a file has no width or height. | `common/attachment_protocol.odin` (`AttachmentRef`) |
| The transcript works out every row's height before drawing and keeps its scroll position by row, so a row that grows above the view does not move the text being read. It has text rows and card rows, and no picture row. | `client/ui/transcript.odin:155`, `:192`, `:266-281` |
| A card is at most 460 points wide. | `client/ui/transcript.odin:20` |
| Video already has a texture cache, which frees a texture 3 s after it was last drawn. | `client/video_surface.odin:18`, `:45` |
| There is one theme, a dark one. | `client/ui/theme.odin:46`, `client/ui/context.odin:85` |
| The client knows whether its window has the focus, but not whether it is minimised. | `client/app.odin:387-399` |
| `main` handles special switches (`--headless`, `--screen-check`) before it takes the profile lock or starts SDL. | `client/app.odin:44-84` |

Two open branches matter. PR #281 changes the cards and chips this work draws on, so the
interface packages start after it. PR #279 designs an encrypted message cache on disk; section 6
fits into it.

## 2. The decoder

### SDL3_image

SDL3_image's own README rules this use out:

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
  five test files and takes 0.2 to 0.7 ms for a 480×360 picture. I expect about 300 lines.

*Rejected:* **SDL3_image** (above). **stb_image for GIF**: C code with known holes in exactly
this part. **A WebP decoder in Odin**: thousands of lines. **libjpeg-turbo and libpng**: up to
twice as fast, but two more libraries, and libpng's list of advisories, for nothing a user sees.

**Only the first bytes decide.** The client looks for one of four signatures and calls that
decoder. A name and a media type never choose a decoder. They only decide whether HayChat treats
the file as a picture before it has the bytes: the media type must be one of the four.

## 3. Isolation

**Decision (P3): one short-lived process per picture.** The client starts its own executable
with a hidden switch, `--decode-picture`. The process gets the file on its standard input, writes
the size and the pixels to its standard output, and ends. A decoder needs nothing else, so before
it reads the first byte it gives up everything else.

*Rejected:* **Decoding in the client.** A hole in libwebp or in Odin's unchecked loops would run
inside the program that holds the identity key. A failed bounds check would end the client, and
again at every start, because the picture is still in the history. And a thread that hangs or
takes too much memory cannot be stopped safely. **One process for many pictures**: it saves up to
a third of the time on large pictures, because its memory is warm, but a process that was taken
over could keep or change the pictures that follow, and it needs a longer protocol and cleaning.

### Linux

The prototype (about 350 lines of Odin, not part of this pull request) does this:

1. The client starts `/proc/self/exe --decode-picture` with two pipes and an almost empty
   environment.
2. The process closes every other file it inherited, asks to be killed with its parent, and turns
   crash dumps off (`PR_SET_DUMPABLE`). Without the last step the system's crash handler ran for
   every crash: it took 80 ms and could have kept a copy of the picture.
3. It loads libwebp and reserves its memory. After this it never needs a file again.
4. It sets hard limits: address space, no files, no children, no file writes.
5. It sets `no_new_privs` and a seccomp filter: a list of the 13 system calls it may still make
   (`read`, `write`, `mmap` and `mprotect` without executable memory, `munmap`, `mremap`,
   `madvise`, `brk`, `futex`, `clock_gettime`, `exit`, `exit_group`, `rt_sigreturn`).
6. Only then does it read the file.

What happened when the locked-down process tried to misbehave:

| Attempt | Result |
| --- | --- |
| Open a file, open a socket, start a program, signal a process, map executable memory | Ended by the kernel in 0.1 to 0.3 ms |
| Write to a bad address; index out of bounds | Ended in 0.1 to 0.3 ms |
| Loop for ever | Killed by the client at the time limit |
| Allocate 4 GB | Stopped at the memory limit |

In every case the client saw a closed pipe, reported that one picture as failed and went on.

It worked the same with glibc 2.43 (Fedora 44), with glibc 2.41 and libwebp 1.5 (Debian 13),
inside rootless podman, and inside Flatpak (Freedesktop runtime 26.08). It needs no user
namespaces, which some distributions and Flatpak forbid. `seccomp()` needs Linux 3.17
([man page](https://man7.org/linux/man-pages/man2/seccomp.2.html)). I tried only kernel 7.3.
Landlock is not needed: the filter already refuses every call that opens a file.

Two changes for the real one. A call that is not on the list gets the error "not permitted"
instead of a kill, so that a newer glibc that tries something new still works. And once per client
start the process decodes four tiny built-in pictures behind the filter; if that fails, pictures
are off and Settings says why.

**What it costs**

| File | One process per picture (start, decode, shrink, send, end) | The same process, warm |
| --- | --- | --- |
| GIF, 400×300, first picture | 2.5 ms | 1.1 ms |
| Meme, 1080×1350, JPEG 147 KB | 21 ms | – |
| Meme, 1080×1350, WebP 62 KB | 24 ms | – |
| Meme, 900×700, PNG 763 KB | 22 ms | – |
| Screenshot, 2560×1440, PNG | 39 ms | 15 to 22 ms |
| Photo, 12 MP, JPEG 2.1 MB | 97 ms | 72 ms |
| PNG, 12 MP, 21.8 MB | 240 ms | 144 ms |
| Largest allowed, 48 MP: JPEG, progressive JPEG, PNG | 0.33 s, 0.59 s, 1.2 s; 265, 403, 641 MB | – |

Starting and locking down is about 1 ms of this. The real client binary, with SDL and its other
libraries, starts and ends in 2.8 ms, so expect about 2 ms more per picture than the table says.
A decode thread waits for the process; the window never does.

### Windows

**Not tried.** The design follows the
[Chromium sandbox](https://chromium.googlesource.com/chromium/src/+/main/docs/design/sandbox.md),
which solves the same problem without administrator rights:

- the process starts suspended with a **restricted token** (no privileges, every group denied)
  at untrusted integrity. It borrows a normal token until its DLLs are loaded, and gives it back
  before it reads the file;
- a **job object** allows one process, limits its memory and ends it with the client;
- process mitigations forbid child processes and code made at run time.

Open points for the first step of that package: whether the client's executable, which imports
SDL3 and therefore `user32`, can start under such a token at all, or whether a small separate
`haychat-decode.exe` is needed; whether the token also blocks sockets, as it does for Chromium;
and what a process start costs with a virus scanner (I expect 10 to 50 ms).

### When it cannot be locked down (P4)

Then there are no pictures. The file card stays as it is today and Settings says why. HayChat
never falls back to decoding without the isolation. A platform gets pictures when its isolation
has merged, so Linux may have them before Windows.

### What the client still has to trust

The answer: a fixed header and pixels. The client accepts it only if the size fits the box it
asked for and the length is exactly width × height × 4. A process that was taken over can then
only show a wrong picture. It cannot read a file, reach the network or see another message.

## 4. Limits (P5)

| Limit | Value | Why |
| --- | --- | --- |
| Automatic loading | 10 MB, can be set | Covers phone photos and most GIFs |
| Width and height | 16,383 each | The most WebP can have |
| Pixels | 50 million | A 48 MP phone photo |
| Memory of the process | 1 GB | The largest allowed PNG needed 641 MB |
| Time | 5 s for a picture; 1 s for each further picture of an animation | Largest allowed: 1.2 s here; leaves room for a PC four times slower |
| Decoding at once | 2 | One slow file does not hold up the rest |
| Playing at once | 4 | Section 7 |
| Pictures in memory, as files | 64 MB, least recently used goes first | About 30 photos or 200 memes |
| Textures | 64 MB, least recently used goes first | At least 27 full cards at 2× density |

The size is read from the file's header and checked **before** anything is allocated. That is
what stops decompression bombs:

| Hostile file | Without our limits | In the prototype |
| --- | --- | --- |
| PNG of 48 KB that claims 20,000×20,000 | SDL3_image opens it; stb takes 1.9 GB | Refused in 3 ms |
| WebP of 10 KB that claims 16,383×16,383 | libwebp takes 1.15 GB | Refused at once |
| JPEG of 536 KB with 3000 extra passes over 8000×8000 | 4.6 to 13 s of work, depending on the decoder | Killed at 5 s |
| 200 MB of zeros behind a 16×16 PNG | stb takes 201 MB | Refused |
| SVG, BMP, TIFF, XCF or text under a picture's name | SDL3_image opens three of the five | Refused |
| GIF with 100,000 pictures | – | First picture in 13 ms |

Other cases:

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
or hidden, and the switches below allow it. Everything else shows **Show picture (3.4 MB)**.
SDL cannot tell whether a connection is metered, so the switch has to do.

**Rooms, encrypted or not: on.** Who may attach files in a room is already decided by its
managers (Attach files, protocol 27). An encrypted room is no different: the decoding is local.

**Direct messages (P9): on, once the user has written to that person.** Pictures from someone
the user has never answered are the classic way to push something unwanted, and to test a hole.
The rule needs no new stored state: pictures load if the loaded part of the conversation has a
message of the user's own. Otherwise there is the button, and answering is enough to change it.
Restricted accounts get no rule of their own. They can only write to people they share a room
with and to admins, and the rule above covers them.

**Switches (P10).** Settings → General: **Load pictures automatically** (on) and **up to** (1, 5,
10 or 25 MB). Server settings: **Load pictures automatically on this server** (as in Settings, or
never). Both stay on the device. A switch per room is a follow-up. New `config.json` keys:
`picture_auto_load`, `picture_auto_load_max_bytes`, `picture_animation`, and `picture_auto_load`
per server.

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

**Then: on disk, in the cache that #85 designs** (PR #279, being revised), when that has merged.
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

## 7. The interface

### The picture's size before it arrives (P14, P15)

Without it, the row must grow when the picture arrives. Rows above the view do not move the text,
but one in view does, and new memes arrive exactly there.

**Recommendation: add width and height to the reference.** The sender's client reads them from
the file when it is attached.

- **Encrypted messages:** two optional keys, `width` and `height`, in each entry of the sealed
  `"attachments"` list. The decoder already skips keys it does not know
  (`common/e2ee.odin`, `cborReadSealedAttachment`), so old messages stay valid. Raise
  `SEALED_ATTACHMENT_ENTRY_MAX_SIZE`. The server sees nothing new.
- **Unencrypted messages:** two fields in `AttachmentRef`, covered by the sender's signature
  under new labels, `"haychat-room-plain-v3"` and `"haychat-dm-plain-v3"`. As with v2, the new
  label is used only when a listed file has a size, so every stored signature stays valid. Two
  columns on `attachments`, 0 by default. This raises the protocol version.
- **Valid:** both 0 (not known, not a picture) or both 1 to 65,535.

**The claim is only used to lay out the row** and to skip a picture that says it is too large. The
decoder's own limits do not look at it. If the real size differs, the picture is fitted into the
reserved space. A false claim makes an ugly box and nothing else.

*Rejected:* **the same fixed box for every picture**: no protocol change, but wide and tall
pictures would be tiny. **Letting the row jump**: the cheapest, and what users of other chat
programs notice first. **A small blurred copy in the message** (as some programs send): more
untrusted bytes in every message for half a second of display.

### In the chat

- **The row** takes the place of the file card, in the same slot
  (`client/view_attachments.odin`, slots 2 to 5). The picture is at most 460 × 320 points, never
  enlarged, and at least 120 × 60 with its plate. Below it stands one muted line: name, size and
  **Save…**. The context menu stays.
- **Several files** on a message stand below each other, in the order of the message, as cards do
  today. A grid is a follow-up.
- **High density displays.** The process shrinks the picture to the exact number of pixels the
  row covers, so it is sharp at any scale. It is decoded again when the scale changes.
- **Messages without a stated size** (older ones, other clients) reserve 460 × 240, then take the
  real size, once.
- **A small window:** the width follows the transcript, as cards do.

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

### Animations (P17)

The first picture is shown with a small **GIF** or **WebP** label. **It plays while the pointer is
on it, or after Space or Enter when it has the keyboard focus.** The setting offers *when I point
at it*, *always* and *never*. "Always" plays only what is in view of a focused window and stops
after 30 s.

The reason for the default is not the cost but people. Several moving pictures next to text are
hard to read past. The web's accessibility rules want a way to stop anything that moves by itself
for more than [five seconds](https://www.w3.org/WAI/WCAG22/Understanding/pause-stop-hide.html),
and I know of no SDL call that tells whether the user asked the system for less motion.

**How it plays.** The process decodes picture after picture into the pipe. When the pipe is full
it waits. So a playing animation costs one waiting process and a few pictures of memory, however
long it is, and an endless GIF does no harm. Stopping ends the process. Decoding cost 0.2 to
0.7 ms per picture for a 480×360 GIF, 0.5 ms for a WebP of that size and 2.3 ms for one of
1280×720. The redraws come on top and are not measured yet. A picture time under 20 ms is played
as 100 ms, as browsers do.

### The larger view (P18)

A click, or Enter on the focused row, opens the picture over the window, fitted into it, on a
dark cover. Transparent pictures get a checkerboard there. Plus, minus, 0 and the wheel zoom,
dragging moves, Left and Right go to the other loaded pictures of the conversation, **Save…**
saves, and Esc or a click beside it closes. It asks for at most 4096 × 4096 pixels and 16 million
in all, which is 64 MB. It is drawn in the same window, not a new one.

### The upload chip (P19)

The chip shows a small picture (40 × 40) in place of the file icon. It goes through the same
process, because a meme from the web is just as untrusted before it is sent. The same run gives
the width and height for the message.

### Automation

The row records a widget for what is **drawn**: `room-file-picture` once the texture is on screen,
`room-file-picture-loading`, `room-file-picture-failed` and the button
`room-file-picture-show` (and `dm-…`). So a script waits for the picture itself. A small check
reads four coloured quarters back from the screenshot, which also proves the orientation.

## 8. Location and camera data in photos (P21)

A phone photo carries where and when it was taken and with which phone. Today HayChat sends that
unchanged to everyone who may read the message, and previews make sending photos more common.

**Recommendation: its own issue, on by default, and first in line.** The attach step removes
EXIF, XMP and comments from the four formats without touching the picture data: it rewrites the
file's list of parts and keeps the orientation and the colour profile. That is a few hundred lines
in Odin and depends on nothing else here. A setting, **Remove location and camera details from
pictures I send**, turns it off. The chip says "Details removed".

It is separate because it changes what the user *sends*, while everything here changes what they
*see*. It needs its own tests (the picture must stay the same, bit for bit) and its own words in
the user guide.

## 9. Building and shipping (P22)

| Platform | WebP | The rest |
| --- | --- | --- |
| Linux, release archive and `./build.sh` | The system's `libwebp.so.7` and `libwebpdemux.so.2`: Fedora and Arch `libwebp`, Debian and Ubuntu `libwebp7` and `libwebpdemux2` | In the client |
| Windows, release archive | `haychat-webp.dll`, cross-built from the pinned libwebp 1.6.0 source by a new `deploy/build-windows-webp.sh`, like `build-windows-video.sh` | In the client |
| Windows, `build.ps1` | The same DLL from the pinned HayChat release, like the other wrapper DLLs | In the client |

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
  passes, endless animation, a frame outside the canvas. The test checks the answer, the time and
  the memory.
- **The isolation**: each attempt of the table in section 3 must fail, on both platforms, in a
  test that fails if the lock-down is taken out.
- **Fuzzing in CI**: 30 s of changed files with a fixed seed, through our own code, built with
  AddressSanitizer (about 3 million cases on 10 cores in the trial). By hand: the same for an
  hour, `dev/picture-fuzz.sh`, before a release and after a change of the Odin pin.
- **Memory**: `ODIN_TEST_FAIL_ON_BAD_MEMORY` as everywhere; the texture cache with counted
  textures, as for video.
- **A diagnostic**, `client --picture-check FILE…`: JSON lines with format, size, time, memory and
  result, like `--screen-check`. For us and for testers with a picture that does not show.
- **Live proof**, `./dev.sh live --pictures`, two headless clients in an encrypted room: each
  format arrives and its pixels have the expected hash; a false size; a hostile file, after which
  the next picture still shows; four pictures loading while a **Save…** finds a slot and the chat
  latency stays as in the attachment proof; an admin removes a file while it loads, and it is gone
  from memory; nothing loads in a direct conversation without an answer.
- **UI smoke**: a picture in a row (colours checked), **Show picture**, the larger view and Esc, an
  animation under the pointer, a failed picture, a removed one.

## 11. Decisions

| # | Decision |
| --- | --- |
| P1 | **Odin's `core:image` for PNG and JPEG, libwebp for WebP, our own GIF decoder.** Not SDL3_image: its authors exclude untrusted files (section 2). |
| P2 | **The first bytes choose the decoder**, one of four. Names and media types never do. |
| P3 | **One short-lived, locked-down process per picture**, the client's own executable (section 3). |
| P4 | **No isolation, no pictures.** Never a fallback inside the client. |
| P5 | **Fixed limits, checked before allocating** (section 4). |
| P6 | **Decoding starts after the whole file passed its hash check.** No picture is shown while it still downloads. |
| P7 | **D19 is replaced** by the sentence in section 6. Files are still never run or handed to another program. |
| P8 | **Pictures in view load automatically up to 10 MB**, in rooms of every kind. |
| P9 | **In a direct conversation only once the user has written there.** Otherwise a button. |
| P10 | **The switch is global, with an override per server.** Both stay on the device. |
| P11 | **Pictures use 2 of the 4 download slots and give way to Save….** |
| P12 | **Memory first; a disk cache later as part of #85's**, encrypted, 500 MB, not in the backup. |
| P13 | **A removed or deleted picture goes at once**, from the screen, memory and disk. |
| P14 | **Width and height join the signed or sealed reference.** New protocol version and migration. |
| P15 | **The stated size only lays out the row.** It is never trusted for decoding. |
| P16 | **Transparent pictures get a light or dark plate** by their own brightness. |
| P17 | **Animations show their first picture and play when pointed at.** Can be set to always or never. |
| P18 | **A larger view in the same window**, with zoom, keyboard and Save…. |
| P19 | **The upload chip shows the picture**, through the same process. |
| P20 | **EXIF orientation is applied, colour profiles are ignored.** |
| P21 | **Removing location and camera data on upload: its own issue, on by default.** |
| P22 | **System libwebp on Linux, our own pinned build on Windows.** Missing libwebp turns off only WebP. |

## 12. The order of work

Each package can be reviewed and merged alone.

| Package | Content | Size | Risk |
| --- | --- | --- | --- |
| **I1** Decoder | `client/picture`: signatures, sizes, limits, orientation, GIF, libwebp binding, shrinking, plate; the Linux process; `--picture-check`; test files, fuzzing. Nothing is visible yet. | Large | High: the untrusted bytes |
| **I2** Windows | First step: try the token and the job object on a real Windows and measure. Then the process, `haychat-webp.dll`, licences, `build.ps1`. | Medium | High: untried |
| **I3** Size in the message | Protocol, migration, v3 labels, sealed keys, vectors. The size of a file being sent comes from I1. | Medium | Low |
| **I4** Loading | Download into memory, queue, slots, rules, settings, forgetting; headless commands and the live proof. | Medium | Medium: changes the transfer worker |
| **I5** In the chat | The picture row, texture cache, states, **Show picture**, the chip, docs (D19), UI smoke. After #281. | Large | Medium |
| **I6** Larger view and animations | Section 7; measure the redraws. | Medium | Low |
| **I7** Disk cache | Section 6. After #85's cache. | Small | Low |
| **Own issue** | Section 8, metadata. Can start now. | Medium | Medium: changes what users send |

I1 comes first; I2 and I3 can run beside I4. I5 needs I1, I3 and I4. Testers on Linux see pictures
after I5, on Windows when I2 is in as well.

**Risks**

- **Windows isolation may need more than planned**, such as a second executable. That is why it
  is a package of its own and begins with a trial.
- **Odin's decoders are young.** The JPEG decoder was rewritten in 2025 and 2026. The process is
  what makes this acceptable; it is not optional.
- **A new system call** in a later glibc could break decoding. The error instead of a kill and the
  check at client start turn that into a message in Settings.
- **Traffic** for operators with a slow line (section 5).
- **Swap.** Decoded pictures of encrypted rooms are in memory, as message texts are today, and can
  reach the swap file.

**Follow-ups, not part of this:** pasting a picture from the clipboard; a switch per room; a limit
for automatic loading announced by the server; a grid for several pictures; colour profiles;
animated PNG; hiding a picture behind a spoiler; AVIF and HEIC (iPhones save HEIC, so a photo sent
as such stays a file card).

## 13. Open questions for the maintainer

1. **May we use something other than SDL3_image?** Its authors write that it is meant for trusted
   pictures only and that crashes on bad files are not security problems. *Recommended: yes. Use
   the picture code that comes with Odin, the WebP library, and a small GIF reader of our own.*
2. **May a message state the width and height of its pictures?** The chat can then keep the right
   space free and text does not jump. It needs a new protocol version, so everyone updates once.
   *Recommended: yes.*
3. **Should pictures load automatically, up to 10 MB?** In rooms always; in direct messages only
   after you have written to that person, otherwise there is a button. *Recommended: yes.*
4. **Should GIFs move all the time?** *Recommended: only while you point at them. "Always" is a
   setting.*
5. **Should HayChat remove the location and camera details from photos before it sends them?**
   *Recommended: yes, on by default, as a separate piece of work that can start now.*
6. **Is it fine if Linux shows pictures before Windows does?** Pictures are opened in a locked-down
   helper process. That works on Linux; on Windows it still has to be tried. *Recommended: yes,
   rather than opening them unprotected on Windows.*
7. **Is it fine if pictures are downloaded again after each restart at first?** Keeping them on
   disk, encrypted, would come with the message cache of #85. *Recommended: yes.*

## 14. What was measured, and what was not

**Measured** on one Linux PC (Fedora 45, kernel 7.3) in containers without a network: the decoder
comparison, the hostile files, the fuzzing, the Linux process with its attempts to escape, Debian
13 and Flatpak, the start of the real client binary, the cross-build of libwebp.

**Not measured:** anything on Windows; Arch and older kernels; a slow PC (the limits assume four
times slower); the cost of redrawing a playing animation; the play-through-the-pipe design of
section 7, which is not prototyped. The comparison with Pillow uses pictures I generated plus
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
