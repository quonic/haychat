# Building From Source

`build.sh` (Linux) and `build.ps1` (Windows) build HayChat on your own machine, without
containers, with the Odin release the project pins. For development work with the checks, the
dev server pod and the live proofs, use [`./dev.sh`](development.md) instead; it needs only
podman.

| Script | Platform | Builds |
| --- | --- | --- |
| `./build.sh` | Linux x86-64 | The server, the Linux client and its wrapper libraries, and the Windows client (cross-built) |
| `build.ps1` | Windows x86-64 | The Windows client |

The server runs on Linux only.

## The Odin Toolchain

Both scripts download the Odin release named in [`dev/toolchain.env`](../dev/toolchain.env)
from [GitHub](https://github.com/odin-lang/Odin/releases) into `odin/` in the repository, check
each archive against its pinned SHA-256, and build with that copy only. They never use an
`odin` on your `PATH` or `ODIN_ROOT`. The dev image, CI and the release build install the same
release with `dev/bootstrap-odin.sh`, so every build uses the same compiler.

Odin publishes one archive per platform. They hold the same `base`, `core` and `vendor`
sources (the Windows one with CRLF line ends); the Windows one also has `odin.exe`, its linker
and the Windows libraries in `vendor` (`SDL3.dll`, `SDL3.lib`, `enet64.lib` and the others).
Both scripts install into the same `odin/` folder: the first archive provides every file, and
a later one adds only the files that are not there yet. `odin/.haychat-odin` records the
release and the archives installed, and the scripts replace the folder when `dev/toolchain.env`
names a different release. `odin/` is in `.gitignore`.

To move to a new Odin release, run `./build.sh odin-latest`, put the lines it prints in
`dev/toolchain.env`, run `./dev.sh ci`, and check the notices as
[THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md) describes.

## Linux

```sh
./build.sh deps       # check the libraries and tools, and print the packages to install
./build.sh            # the server and the Linux client
```

| Command | Result |
| --- | --- |
| `./build.sh` or `./build.sh linux` | The server and the Linux client in `build/linux/` |
| `./build.sh server` | `build/linux/haychat-server` |
| `./build.sh client` | `build/linux/haychat-client`, `haychat-picture-decoder` and the wrapper libraries |
| `./build.sh windows` | The Windows client in `build/windows/` (see [Windows client from Linux](#windows-client-from-linux)) |
| `./build.sh all` | Both |
| `./build.sh deps` | Only the dependency check |
| `./build.sh odin` | Only install Odin into `odin/` |
| `./build.sh odin-latest` | Print the newest Odin release's pins for `dev/toolchain.env` |
| `./build.sh clean` | Remove `build/linux/` and `build/windows/` |

Add `--debug` to build with `-debug` instead of `-o:speed`. `build/` is in `.gitignore`.

### Dependencies

`./build.sh deps` looks each library up in the dynamic linker's cache and prints the install
command for Fedora, Debian and Ubuntu, or Arch. A missing **required** item stops the build; a
missing **optional** one only turns that feature off in the client, which still starts.

| Needed for | Fedora 44 | Debian 13 / Ubuntu 25.04 | Arch |
| --- | --- | --- | --- |
| Linking (required) | `clang` | `clang` | `clang` |
| Server and client (required) | `enet-devel` | `libenet-dev` | `enet` |
| Server (required) | `libpq-devel` | `libpq-dev` | `postgresql-libs` |
| Client (required) | `SDL3-devel SDL3_ttf-devel` | `libsdl3-dev libsdl3-ttf-dev` | `sdl3 sdl3_ttf` |
| Voice | `opus` | `libopus0` | `opus` |
| Noise suppression | `rnnoise` | not packaged in Debian 13 | `rnnoise` |
| Echo cancellation | `webrtc-audio-processing-devel gcc-c++` | not packaged (Debian has only 1.3; 2.x is needed) | `webrtc-audio-processing` |
| Video | `libvpx-devel libyuv-devel` | `libvpx-dev libyuv-dev` | `libvpx libyuv` |
| WebP pictures | `libwebp` | `libwebp7` | `libwebp` |
| Text in Chinese, Arabic, Thai and other scripts | `fontconfig` | `libfontconfig1` | `fontconfig` |
| Screen sharing on Wayland | `pipewire-devel` | `libpipewire-0.3-dev` | `libpipewire` |
| Screen sharing and push-to-talk on X11 | `libX11 libXext libXfixes libXrandr` | `libx11-6 libxext6 libxfixes3 libxrandr2` | `libx11 libxext libxfixes libxrandr` |
| Push-to-talk and screen sharing on Wayland | `dbus-libs` | `libdbus-1-3` | `dbus` |
| Building the wrapper libraries | `pkgconf-pkg-config` | `pkg-config` | `pkgconf` |

The client links the system SDL3 (3.2 or newer), SDL3_ttf and ENet, and loads the rest at
runtime. Echo cancellation, video and Wayland screen sharing go through small wrapper libraries
that `./build.sh client` builds next to the client (`libhaychat-webrtc-apm.so`,
`libhaychat-video.so`, `libhaychat-screencast.so`, with `deploy/build-linux-*.sh`); a wrapper
whose libraries are missing is skipped with a warning. `haychat-picture-decoder` is a program of
its own, which the client starts for each picture; keep it next to the client too. The build was tried in fresh Fedora 44,
Debian 13 and Arch containers with the packages `./build.sh deps` suggested.

### Running

```sh
./build/linux/haychat-client
```

Run it from a terminal: desktop file managers may refuse to launch it. The client uses your
normal profile, `~/.config/haychat/config.json` (see
[client-configuration.md](client-configuration.md)), and takes its wrapper libraries and the
picture decoder from `build/linux/`.

The server needs PostgreSQL 17 or newer. Create a role and database for it (the role must be able
to create objects in its schema; the server migrates it at startup), then start it from the
directory where it should keep `logs/` and `storage/`:

```sh
HAYCHAT_DATABASE_URL=localhost HAYCHAT_DATABASE_USER=haychat HAYCHAT_DATABASE_PASS=... \
	HAYCHAT_DATABASE_NAME=haychat ./build/linux/haychat-server
```

Clients connect on UDP port 12345. Every setting is in
[server-configuration.md](server-configuration.md); giving yourself the admin role and running a
server for other people are in [deploy/README.md](../deploy/README.md). For a throwaway server
while developing, `./dev.sh up` starts PostgreSQL and a server in podman instead.

### Windows Client From Linux

`./build.sh windows` cross-compiles `build/windows/haychat-client.exe`, its picture decoder and
`haychat-link-opener.exe`. It needs `lld-link` (`lld`), `llvm-readobj` (`llvm`) and `unzip`, and:

- **The Odin release's Windows files.** The script adds the Windows archive to `odin/`.
- **Microsoft's MSVC C runtime and Windows SDK libraries**, which the client links against.
  `deploy/windows-sdk-root.sh` downloads them with [xwin](https://github.com/Jake-Shadle/xwin)
  (about 1 GB, cached in `~/.cache/haychat-xwin` or `HAYCHAT_XWIN_CACHE`). Doing so accepts
  Microsoft's licence terms for the Visual Studio build tools and the Windows SDK, so the
  script asks first. Set `HAYCHAT_ACCEPT_MSVC_LICENSE=1` to accept without the question, or
  `HAYCHAT_WINDOWS_SDK_ROOT` to a "winsysroot" you already have.
- **For WebP pictures, `clang-cl` and `llvm-lib`** (Fedora and Arch `clang llvm`, Debian
  `clang-tools llvm`). `deploy/build-windows-webp.sh` downloads libwebp's source release (4 MB) and
  links its decoder into `haychat-picture-decoder.exe`. When that fails the script warns, and WebP
  pictures do not show.

`build/windows/` then holds the client and its DLLs, as [on Windows](#windows).

## Windows

You need [Git for Windows](https://git-scm.com/download/win) to clone the repository and
Windows 10 or 11 (x86-64). In PowerShell, in the repository:

```powershell
powershell -ExecutionPolicy Bypass -File .\build.ps1
```

| Command | Result |
| --- | --- |
| `.\build.ps1` or `.\build.ps1 client` | The client in `build\windows\` |
| `.\build.ps1 deps` | Only check the build tools |
| `.\build.ps1 odin` | Only install Odin into `odin\` |
| `.\build.ps1 clean` | Remove `build\windows\` |

`-DebugBuild` builds with `-debug`. Odin links Windows programs with Microsoft's C++ build
tools and the Windows SDK. When the script cannot find them (through `vswhere`), it offers to
install the Visual Studio Build Tools with the "Desktop development with C++" workload through
`winget`, which takes several GB and accepts Microsoft's licence terms;
`-InstallBuildTools` installs them without asking. You can also install them yourself from
<https://visualstudio.microsoft.com/downloads/>.

`build\windows\` then holds:

| File | From |
| --- | --- |
| `haychat-client.exe`, `haychat-picture-decoder.exe` | The build |
| `haychat-link-opener.exe` | The build; Windows starts it for `haychat://` links (`link-opener/`) |
| `SDL3.dll`, `SDL3_ttf.dll`, `libopus-0.dll` | Odin's `vendor` collection |
| `rnnoise.dll`, `haychat-webrtc-apm.dll`, `haychat-video.dll` | The HayChat release named by `HAYCHAT_DLL_RELEASE` in `dev/toolchain.env` |

Start `build\windows\haychat-client.exe`. Its profile is `%APPDATA%\haychat\config.json`.

The last three DLLs are built from pinned C and C++ sources (`deploy/build-windows-*.sh`, with
Meson, clang-cl and MinGW-w64 on Linux), which a source build should not need. The scripts take
them from a published release's Windows zip instead, checked against
`HAYCHAT_DLL_ZIP_SHA256`. The client checks each wrapper's ABI version and turns only that
feature off when it does not match. When the pinned release lacks one of them, both scripts warn
and the client runs without it.

So a change to a wrapper's C code reaches a client built this way only when the pin moves to a
release that has it. Four changes are missing in `v0.1.0-rc6`, the release pinned now. Its
`haychat-video.dll` does not make the frames of a very detailed screen small enough to send
(#351). A screen full of text at 3840x2160 then takes up to about three seconds to show its first
picture, and may stop for as long when it changes completely. While no frame is small enough, the
client says "Your screen has too much detail to be shared at this size." Viewers may also see faint
leftovers in the picture after somebody starts to watch (#384), and a detailed page may stand still
or get coarse for a moment each time scrolling stops (#377). A camera in poor light may show only a
few pictures a second at a low bitrate (#393).

`haychat-picture-decoder.exe` is a program of its own, which the client starts for each picture;
keep it next to the client. Built by `build.ps1` it has no libwebp, so WebP pictures do not show;
`./build.sh windows` and the release archives have it. A DLL beside it would not help: the decoder
is locked down and may load only libraries that Microsoft signed.

## Release Archives

`build/` is for your own use: it carries no licence files or README. The release archives, with
the Windows DLLs built from source and every notice and licence, come from
`deploy/release-artifacts.sh`; see [deploy/README.md](../deploy/README.md#release-builds).
