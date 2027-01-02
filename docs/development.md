# Development

Development runs in [podman](https://podman.io/) containers, so the host needs only podman
(`sudo dnf install podman` on Fedora, `sudo apt install podman` on Debian/Ubuntu). `./dev.sh` is
the single entry point; `./dev.sh help` lists every command. Code style, testing conventions and
the protocol rules are what `dev/lint.sh`, the tests and [CONTRIBUTING.md](../CONTRIBUTING.md) say.

## Quick Start

```sh
./dev.sh ci                  # build the dev image and run every check, as CI does
./dev.sh up                  # PostgreSQL + a server built from your working tree
./dev.sh client alice        # a client window; each profile is a separate user
./dev.sh client bob
./dev.sh down                # stop (data is kept), or ./dev.sh reset to start over
```

## The Dev Image

Every container uses the dev image built from `dev/Containerfile`: Fedora 44, the system
libraries HayChat links against, and the Odin release pinned in `dev/toolchain.env` (its Linux
and Windows archives, installed by `dev/bootstrap-odin.sh --windows`). The image tag is a hash
of those inputs. Changing a package
(`dev/install-packages.sh`) or a pin produces a new tag, and the next `./dev.sh` command rebuilds
the image; the first build takes a few minutes.

Containers never see the repository directly. Each gets a snapshot of the working tree: tracked
files, including uncommitted edits, plus untracked files that `.gitignore` does not exclude.
Local leftovers such as `logs/`, `storage/`, built binaries, and your `~/.config/haychat` never
reach a container, and no command touches them.

Containers that run the server or the tests use podman's default seccomp profile and SELinux
label. Only `./dev.sh client` (for the host display socket) and `./dev.sh shell` (for the
read-write repository mount) run without SELinux confinement. All of them are rootless.

## Checks

`dev/lint.sh` holds the project's rules that neither the compiler nor a test sees, on the host in
about a second. It names the file, the rule and what to do instead; the rules are tables in
`dev/tools/repo-lint/rules.odin`. After a protocol, key store or decoder version was raised,
`dev/lint.sh --update` writes `dev/shapes.lock` again.

`odin test client` may run on a Linux host: `client/testhost` takes the user's display, session
bus, sound, camera and configuration out of the tests' reach.

| Command | What it runs |
| --- | --- |
| `./dev.sh check` | `./check.sh`: `dev/lint.sh`, `odin check` for the server and for the client on Linux and Windows, the licence check, then every test suite with leak detection (a test fails on any leak or bad free) |
| `./dev.sh live` | `dev/live-proof.sh`: builds and starts the server against a throwaway PostgreSQL, checks that it created `#general`, loads the `server/sql/auth_bootstrap.sql` fixture, and runs the live startup auth proof |
| `./dev.sh live --all` | Also the two-client room chat, direct message and voice proofs, and every proof below |
| `./dev.sh live --harness` | `dev/harness-smoke.sh`: headless clients connect, list rooms, chat, exchange a direct message, rename, manage rooms as an admin, and check read state |
| `./dev.sh live --admin` | `dev/admin-proof.sh`: two headless clients prove the admin actions: `make-admin.sql` and a ban made in SQL reaching connected clients, a role change pushed live, a locked rename that survives a reconnect, a kick, a ban and its unban, a room made text-only that ends its voice, and a new account in the place of an old one |
| `./dev.sh live --key-backup` | `dev/key-backup-proof.sh`: a headless client exports its keys, an empty profile restores them and is the same account with the same verified contacts, room log and old encrypted messages, a contact sees no key change, first messages go out both ways although only key digests were restored (protocol 43), and a backup older than the account's encryption key still works |
| `./dev.sh live --registration` | `dev/registration-proof.sh`: headless clients sign up in Invite only and Invite + approval mode: no code, an inviter's code, expired, revoked and used-up codes, an invite link, a request approved live and one declined, a room code that makes a restricted account and is revoked with its room, the admin key on a second server with a fresh database, and a client the handshake limit refused getting in by itself |
| `./dev.sh live --sign-in` | `dev/sign-in-proof.sh`: headless clients sign in through `dev/tools/udp-tap`, which records every datagram; the name and the keys of who signs in (at the first contact, later, and with a second device), the answer, a ban with its reason, the request for an invite code and the code must not be readable in it |
| `./dev.sh live --pictures` | `dev/picture-proof.sh`: which pictures two headless clients load into memory by themselves (not from a stranger's direct message, nor in a Public room while anyone can sign up), next to three saves while the chat's echo is measured, that they go with their file, message, room and account, and that every format decodes to the right pixels, a false size changes nothing but the space, and files that crash the decoder stop only their sender's from loading |
| `./dev.sh live --database` | `dev/database-proof.sh`: a second server on the same database is refused, or waits for one that stops; requests are refused while the server's database sessions are ended and while PostgreSQL is stopped, and work again without a server restart, also a message that waited for its reader's key; a request to a frozen PostgreSQL is given up at the statement limit; a message, encrypted or not, and an edit whose outcome was not known reach their readers once, or their text returns to the sender's draft, never both; a server whose lock another session took over gives up, and one whose own old session hangs waits for it; a migration that takes longer than a start may finishes, and a server stopped in the middle of one leaves nothing of it. Its servers and the PostgreSQL it stops and freezes are its own |
| `./dev.sh live --voice` | `dev/voice-proof.sh`: two client processes send a 440 Hz tone through the server, checked by `dev/tools/voice-check`; then through SDL's disk audio driver, through injected loss (5 % dropped, up to 20 ms delay, repaired by FEC and PLC), and one voice session per user |
| `./dev.sh live --sound` | `dev/sound-proof.sh`: three headless clients play the sound of a shared screen, two tones, in a plain and an encrypted room: heard left and right without a gap, nothing for who does not watch or is deafened, what ends the sound, 5 % loss on both ways, a pause that keeps its length, nothing readable on the network, and the listener's echo canceller |
| `./dev.sh live --ui` | `dev/ui-smoke.sh`: the real client window on SDL's offscreen driver, driven by `--ui-script`, chats, exchanges a direct message, manages rooms, their permissions, accounts, roles, invite codes and sign-up requests as an admin, uses voice and context menus, and takes screenshots (set `HAYCHAT_DEV_UI_SCREENSHOTS=DIR` to keep them). Then `dev/ui-pictures-smoke.sh`: pictures in the window, their colours read back from the screenshots |
| `./dev.sh live --measure` | `dev/video-measure.sh` (manual, never in `--all` or CI): video CPU per stream, capture-to-decode latency, loss, bitrate and the relay at the default budget, from synthetic sources between headless clients with the server and clients built `-o:speed`; the numbers and how to read them are in [video-manual-test.md](video-manual-test.md#measurements) |
| `./dev.sh live --sql` | The server SQL proofs (database-backed tests gated on `HAYCHAT_DATABASE_SQL_TEST=1`) and the check that a failed startup exits with status 1 |
| `./dev.sh ci` | `check`, then `live --all`: the same steps Forgejo CI runs |

Each run gets fresh containers. `live` and `ci` also get a fresh PostgreSQL in a tmpfs, so live
test users never pile up. The throwaway pod publishes no ports, so it runs alongside the dev
environment or a host server without conflicts.

The harness and GUI automation are documented in [testing-harness.md](testing-harness.md). Voice
on real audio devices is a manual check outside CI: `dev/voice-manual-test.sh [HOST:PORT]` on a
Linux host with PipeWire, using virtual devices only; see
[voice-manual-test.md](voice-manual-test.md), which also has the Windows voice checklist.
`dev/pipewire-docs-check.sh` (manual too, needs only podman) loads every PipeWire configuration
block in [voice-linux-audio.md](voice-linux-audio.md) into a private PipeWire in a container and
checks the devices and links; run it after changing that page. `dev/screencast-pipewire-check.sh`
(manual, needs only podman) runs the Wayland screen share source against a private PipeWire
and a fake portal in a dev container; run it after changing `client/screencast`. Screen
sharing on real desktops is in [video-manual-test.md](video-manual-test.md).

While editing, component-scoped tests are faster. Inside `./dev.sh shell`, or on a host with
`odin`: `odin test common`, `odin test client`, or `odin test server
-define:ODIN_TEST_THREADS=1`.

## The Dev Pod

`./dev.sh up` starts the pod `haychat-dev`: PostgreSQL 17 and a server built from your working
tree. The containers share the pod's network and reach each other on `127.0.0.1`. Clients
connect on `localhost:12345/udp`, the only published port.

| Command | Purpose |
| --- | --- |
| `./dev.sh up` | Build the server and start the pod |
| `./dev.sh restart` | Rebuild the server from the working tree and restart it. A compile error leaves the running server up |
| `./dev.sh status` | Containers and ports |
| `./dev.sh logs [-f]` | Server output |
| `./dev.sh seed` | Load the `server/sql/auth_bootstrap.sql` fixture (see [Seeded Test Identities](#seeded-test-identities)) |
| `./dev.sh psql [ARGS...]` | psql on the dev database |
| `./dev.sh client [PROFILE]` | Build the client and open its window on your Wayland or X11 display. Each profile has its own config and identity key. A new profile's display name is the profile name and its server is the dev server, so two profiles are two users. Profiles created before the first-run screen existed have no server: enter `localhost` once on that screen |
| `./dev.sh key [PROFILE]` | Print a profile's public key, for `HAYCHAT_ADMIN_PUBLIC_KEY` |
| `./dev.sh down` | Remove the pod. The database, server state, and client profiles are kept in volumes |
| `./dev.sh reset` | `down`, then delete those volumes. The next `up` starts with an empty database and a new server identity key |
| `./dev.sh shell` | Interactive shell in the dev image with the repository mounted read-write at `/src`, for ad-hoc `odin` commands; `./dev.sh shell CMD [ARGS...]` runs one command there without a terminal |
| `./dev.sh image [--pull]` | Rebuild the dev image; `--pull` also refreshes the Fedora base image |
| `./dev.sh release-image [--smoke]` | Build the production server image as `localhost/haychat-server:dev`; `--smoke` also runs it against a throwaway PostgreSQL, connects a headless client, and runs `deploy/sql/make-admin.sql` (see [deploy/README.md](../deploy/README.md)) |

The server keeps its logs, storage, and identity key in the `haychat-dev-state` volume, and
PostgreSQL keeps its data in `haychat-dev-pgdata`. Client profiles live in
`haychat-dev-client-<profile>` volumes. A client running on the host (`odin run client`) also
reaches the dev server, at its default `localhost:12345`.

Server settings for the pod go in `.env` (`cp .env.example .env`); see
[server-configuration.md](server-configuration.md). `./dev.sh` itself reads these environment
variables:

| Variable | Purpose |
| --- | --- |
| `HAYCHAT_DEV_PORT` | Host UDP port published for client connections (default `12345`) |
| `HAYCHAT_DEV_ENV_FILE` | Server overrides file (default `.env`) |
| `HAYCHAT_DEV_POSTGRES_IMAGE` | PostgreSQL image (default `docker.io/library/postgres:17`) |
| `HAYCHAT_DEV_UI_SCREENSHOTS` | Host directory that keeps the GUI smoke test's screenshots (BMP) from `live --ui`, `live --all` and `ci` |
| `HAYCHAT_SERVER_READY_TIMEOUT_SECS` | How long to wait for the server to report readiness. `./dev.sh up` and `restart` default to `120`; `dev/live-proof.sh` defaults to `60`, and `./dev.sh live` and `ci` pass the variable through when it is set |

## Typical Workflow

1. `./dev.sh up` to start PostgreSQL and the server. It creates `#general` by itself.
2. Open clients with `./dev.sh client alice`, `./dev.sh client bob`, and so on. A profile's
   display name is its profile name, so each profile is a distinct user.
3. To manage rooms and accounts, make a profile an admin after it connected once:
   `./dev.sh psql -v owner=alice <deploy/sql/make-admin.sql`. The connected client's sidebar
   then shows **+ New room** at once, and Server settings an **Admin** section.
4. After code changes, `./dev.sh restart` for the server and reopen clients to rebuild them.
5. Before pushing, run `./dev.sh ci`.
6. `./dev.sh down` when done, or `./dev.sh reset` to start over.

### Seeded Test Identities

`./dev.sh seed` loads `server/sql/auth_bootstrap.sql`, which the live proofs use as well:

- `admin` resolves to user ID `1` and holds the `admin` server role.
- `haypeer` resolves to user ID `2` and is bound to the first client key that connects with that
  nickname.
- `#general` is room ID `1`. The server creates it; loading the fixture restores its name and
  description and makes every existing account a member of it.

To connect as the fixture's `admin` instead of using `make-admin.sql`: run `./dev.sh client admin`
once to create the profile (it cannot claim `admin` yet) and close it. Put the output of
`./dev.sh key admin` in `.env` as `HAYCHAT_ADMIN_PUBLIC_KEY=...`, run `./dev.sh restart`, then run
`./dev.sh client admin` again.

## Without Containers

To build and run HayChat on your machine without podman, see [building.md](building.md)
(`./build.sh` on Linux, `build.ps1` on Windows).

`./check.sh` and `dev/live-proof.sh` also run directly on a host that has `odin` on `PATH`. On
Fedora 44, `sudo dev/install-packages.sh` installs the system packages and
`dev/bootstrap-odin.sh --windows [odin_root]` installs the pinned Odin release (default
`odin/` in the repository; `./check.sh`'s licence check needs the Windows files).
`dev/live-proof.sh` expects a PostgreSQL it can reach through `HAYCHAT_DATABASE_*`, and that role
must be able to create and alter objects in `public` and to create and drop schemas (the SQL
proofs run in schemas of their own).

## Client Dependencies

The client draws its own immediate-mode UI (`client/ui`) with `vendor:sdl3` (windowing, input,
and the 2D renderer) and `vendor:sdl3/ttf` (text shaping and layout), both from Odin's vendor
collection. No other GUI library is needed.

- **Linux:** the dev image includes SDL3 and SDL3_ttf. On a host, install the development
  packages (`SDL3-devel SDL3_ttf-devel` on Fedora, `libsdl3-dev libsdl3-ttf-dev` on Ubuntu
  25.04+/Debian 13+).
- **Windows:** Odin's vendor collection ships the import libraries. To run the client, copy
  `SDL3.dll` from `%ODIN_ROOT%\vendor\sdl3\` and `SDL3_ttf.dll` from
  `%ODIN_ROOT%\vendor\sdl3\ttf\` next to `client.exe`. `./check.sh` type-checks the Windows client
  from Linux, but CI does not build or run it on Windows; [windows-vm.md](windows-vm.md) is a VM to
  run it in by hand. Building on Windows (`build.ps1`) is described in
  [building.md](building.md#windows).
- **Voice codec (libopus):** the client loads libopus at runtime with `core:dynlib`
  (`client/opus`) and never links it, so building needs no Opus headers or import library, and a
  client without libopus still starts and chats; voice then reports "libopus not found".
  - On Linux it opens `libopus.so.0` from the runtime package (`opus` on Fedora and Arch,
    `libopus0` on Debian/Ubuntu; not `opus-devel`), which the dev image and CI install.
  - On Windows it opens `libopus-0.dll` next to `client.exe` first, then the DLL search path:
    copy it from `%ODIN_ROOT%\vendor\sdl3\mixer\` (Odin's Windows release ships it for
    SDL3_mixer), with its licence `LICENSE.opus.txt` from the same folder. The release archive
    includes both.
  - `./check.sh` sets `HAYCHAT_REQUIRE_OPUS=1`, so the Opus and voice engine tests fail instead
    of skipping when libopus is missing; set `HAYCHAT_REQUIRE_OPUS=0` to let them skip on a host
    without it.
- **Noise suppression and echo cancellation** (`client/rnnoise`, `client/webrtcapm`) load RNNoise
  and HayChat's wrapper around webrtc-audio-processing 2.x at runtime the same way, so the
  client starts and voice works without them. `./check.sh` builds the wrapper
  (`deploy/build-linux-webrtc-apm.sh`, which needs `webrtc-audio-processing-devel` and a C++
  compiler, both in the dev image), points `HAYCHAT_WEBRTC_APM_LIBRARY` at it, and sets
  `HAYCHAT_REQUIRE_RNNOISE=1` and `HAYCHAT_REQUIRE_WEBRTC_APM=1`; set either to `0` to let its
  tests skip. To run a client you built with echo cancellation, put `libhaychat-webrtc-apm.so`
  next to it or set `HAYCHAT_WEBRTC_APM_LIBRARY`.
- **Video codec** (`client/vpx`, #206) loads HayChat's wrapper around libvpx (VP9) and libyuv
  (`libhaychat-video.so`, `haychat-video.dll`) at runtime the same way, so the client starts and
  chat and voice work without it. `./check.sh` builds it (`deploy/build-linux-video.sh`, which
  needs `libvpx-devel` and `libyuv-devel`, both in the dev image), points
  `HAYCHAT_VIDEO_LIBRARY` at it, and sets `HAYCHAT_REQUIRE_VIDEO_TESTS=1`; set it to `0` to let
  the codec tests skip. To run a client you built with video, put `libhaychat-video.so` next to
  it or set `HAYCHAT_VIDEO_LIBRARY`. `deploy/build-windows-video.sh` cross-builds
  `haychat-video.dll` in the dev image with no Windows SDK (see `deploy/README.md`).
- **Pictures** (`client/picture`, `client/picturehost`, `picture-decoder`, #142): the client never
  decodes a picture itself. It starts `haychat-picture-decoder`, a small program next to it, for
  each one. To run a client you built with pictures, build that too (`odin build picture-decoder
  -o:speed -out:haychat-picture-decoder`) and put it next to the client, or name it in
  `HAYCHAT_PICTURE_DECODER`. The decoder loads `libwebp.so.7` for WebP (another path:
  `HAYCHAT_WEBP_LIBRARY`); without it the other formats work. A client without the decoder shows
  file cards and says why in Settings → General; `client --picture-check FILE...` tries it without
  a window ([testing-harness.md](testing-harness.md#picture-check)). `./check.sh` builds the
  decoder and two test versions of it, points `HAYCHAT_PICTURE_TEST_DECODERS` at their folder and
  sets `HAYCHAT_REQUIRE_PICTURE_TESTS=1`; set it to `0` to let those tests skip. It also decodes
  five times 100,000 changed pictures with AddressSanitizer (`dev/tools/picture-fuzz`, which needs
  `compiler-rt`, in the dev image). **After changing the Odin pin or a decoder**, run
  `./dev.sh shell dev/picture-fuzz.sh 3600` as well, which looks for new ones. Nothing in
  `./check.sh` runs the Windows decoder. It checks that the decoder and its tests for Windows
  compile, but cannot link them, because the dev image does not have Microsoft's libraries. Run
  them with `dev/windows-picture-check.sh` in the [Windows test VM](windows-vm.md#pictures).
- **Flashing GIFs** (`client/flash`, #142) are stopped by WCAG's rule for flashes. Its tests hold the
  fast count against a slow and plain reading of the rule, on random patterns: 60 in `odin test
  client/flash`, and as many as `HAYCHAT_FLASH_RUNS` says (`./check.sh`: 300). After a change to the
  count run 1000 and more with `-o:speed`, and `dev/tools/gif-flashes`, which measures how many
  harmless GIFs it stops. The clips for that are not in the repository; the head of its `clips.py`
  says where they come from. The figures are in the
  [design](plan/2026-12-24-image-previews.md).
- **Push-to-talk hotkeys** (`client/hotkey`) load libX11 and libdbus-1 at runtime. Their tests
  need Xvfb, libXtst and dbus-daemon (in the dev image); `./check.sh` sets
  `HAYCHAT_REQUIRE_HOTKEY_TESTS=1` so they fail instead of skipping without them. The same goes
  for `client/dbusload`, the client of the session bus that they and screen sharing use: its tests
  run against buses that never answer (#368). And for `client/motion`, which asks the desktop
  whether to show less motion.

- **Text from right to left** (`client/bidi`, #333) follows Unicode's
  bidirectional algorithm (UAX #9). Its tests run Unicode's own test files, which Fedora's package
  `unicode-ucd` puts into `/usr/share/unicode/ucd` (in the dev image); `./check.sh` sets
  `HAYCHAT_REQUIRE_BIDI_TESTS=1` so they fail instead of skipping without them. The same folder is
  what `dev/tools/bidi-tables.py` makes `client/bidi/tables.odin` from. The table names its version
  of Unicode. When the package is of a newer one, the tests warn about characters that are not in
  the table, and a failure says that the versions differ: run the script (`./dev.sh shell
  dev/tools/bidi-tables.py`) before you look for a mistake in the algorithm.
  What such texts cost at worst (4,000 bytes that change direction at every letter) is held against
  the client's limits by `client/ui/text_costs_test.odin`. `HAYCHAT_TEXT_BENCH=1 odin test
  client/ui -o:speed -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=ui.testTextBench` prints a
  table of times and of a window of 3840 by 2160 full of them; run it before and after a change to
  how texts are laid out.
- **The system's fonts** (`client/systemfont`) are found through libfontconfig, loaded at runtime.
  Its tests make fonts of their own (`client/systemfont/testfont`), so none has to be installed;
  `./check.sh` sets `HAYCHAT_REQUIRE_SYSTEM_FONT_TESTS=1` so they fail instead of skipping without
  the library. The list of fonts for Windows is tested on Windows only
  (`testWindowsFonts`, see [windows-vm.md](windows-vm.md)).

### The Word List

`client/assets/words/eff-long-wordlist.txt` is the EFF's long word list without its dice numbers
(CC-BY 4.0; source and licence are in the file next to it). The client embeds it and suggests five
of its words as a passphrase. Its 7776 words are what the odds in
[plan/2026-12-24-multi-device.md](plan/2026-12-24-multi-device.md) 1.3 count on.

### Bundled Fonts

The UI fonts (Inter, under the SIL Open Font License, and Twemoji, under CC-BY 4.0) are embedded
into the client binary from `client/assets/fonts/`, where their license files live. The Inter
files are unchanged copies from the family's official release v4.1,
<https://github.com/rsms/inter/releases/download/v4.1/Inter-4.1.zip> (SHA-256
`9883fdd4a49d4fb66bd8177ba6625ef9a64aa45899767dde3d36aa425756b11e`):

| File | In the archive | SHA-256 |
| --- | --- | --- |
| `InterVariable.ttf` | `InterVariable.ttf` | `4989b125924991b90d05b2d16e0e388c48f7d5bb8b30539bbf9c755278d0ccaf` |
| `Inter-Bold.ttf` | `extras/ttf/Inter-Bold.ttf` | `288316099b1e0a47a4716d159098005eef7c0066921f34e3200393dbdb01947f` |
| `Inter-Italic.ttf` | `extras/ttf/Inter-Italic.ttf` | `bbc051dd204b5019a1aa0bc0ae2aa8a05ab13e7a3f979fa357631dc7feb6833a` |

## Continuous Integration

HayChat is developed on Forgejo, and `.forgejo/workflows/ci.yml` runs on every push to `main` and
on every pull request. Two jobs, `./dev.sh check` and `./dev.sh live --all`, run side by side and
are together the same as `./dev.sh ci`.

Each job gets a fresh virtual machine from [OrcJo](https://git.spyingwind.com/quonic/orcjo)
(label `orcjo-fedora-45`: 2 CPUs, 4 GB of memory, 20 GB of disk), which is deleted afterwards. The
job runs as a user without root rights, so anything it needs beyond git, curl, jq, Node.js and
rootless podman must come from a container image. Nothing is cached between runs, so each job
builds the dev image first.

When a step fails, the job ends with `./dev.sh crash-report`: it lists the programs that left a core
dump, and prints the compiler's stack traces when it was `odin` itself that crashed. The machine and
the dump are gone afterwards, so the job's log is the only place where they can be read.

Issue forms (bug report, feature request, documentation) live in `.github/ISSUE_TEMPLATE/`,
which both Forgejo and GitHub read; Forgejo lists every template directory it finds, so a copy
under `.forgejo/ISSUE_TEMPLATE/` would show each form twice, and only that directory's
`config.yml` (Forgejo's contact links) belongs there. The forms use only keys both forges accept.
Each forge has its own pull request template: `.forgejo/PULL_REQUEST_TEMPLATE.md` (Forgejo looks
there before `.github/`) and `.github/PULL_REQUEST_TEMPLATE.md`; keep the two in step.

Releases are built by `.forgejo/workflows/release.yml` on tags `v*`; see [deploy/README.md
"Release Builds"](../deploy/README.md#release-builds). `deploy/release-artifacts.sh VERSION
OUT_DIR [--windows]` builds the same archives inside `./dev.sh shell`.
