# The Windows Test VMs

For maintainers. `dev/windows-vm.sh` makes and drives virtual machines with Windows Server 2025,
Windows 10 and Windows 11 with libvirt, to run the Windows client on a real Windows desktop from a
Linux host. It is manual and never part of CI, which only cross-builds and type-checks Windows.
`dev/windows-vm.sh help` lists the commands. This guide says "the VM" for the Server, which is the
default, and [Windows 10 and 11](#windows-10-and-11) has what is different there.

What the VM can show: loading of the DLLs, the window, screen capture through DXGI, WASAPI devices,
push-to-talk, the profile's files, links, timings on this CPU. What it cannot:
[below](#what-needs-a-physical-machine).

## What You Need

- A host with KVM and libvirt's system instance (`qemu:///system`), your user in the groups
  `libvirt` and `qemu`, the storage pool and the network that libvirt names `default`, and
  `virsh`, `xorriso`, `ssh`, `python3` and ImageMagick or ffmpeg. The script never uses `sudo`.
- The Windows Server 2025 evaluation ISO, English (United States), 64-bit, from Microsoft's
  [evaluation centre](https://www.microsoft.com/en-us/evalcenter/download-windows-server-2025). It
  installs "Standard (Desktop Experience)", which runs 180 days. Compare its SHA-256 with
  Microsoft's before you use it, if the page shows one: on 2026-12-24 it did not. The ISO that the
  checks in these documents ran on (8,152,356,864 bytes, made on 15 January 2026) has
  `7b052573ba7894c9924e3e87ba732ccd354d18cb75a883efa9b900ea125bfd51`, which nobody at Microsoft
  confirmed; a newer ISO has another one.
- 10 GB of memory while the VM runs, and about 15 GB of disk in the pool for the installation with
  its snapshot (the disk may grow to 60 GB). The installation needs another 8 GB meanwhile, for its
  copy of the ISO.

## Making It

```sh
dev/windows-vm.sh create --iso ~/iso/Windows-Server-2025-Eval.iso
dev/windows-vm.sh start
```

`create` takes about ten minutes and needs nobody: an answer file on a second small ISO partitions
the disk, installs Windows and runs `dev/windows-vm/setup.ps1`. At the end it shuts the VM down and
takes the snapshot `clean`. `revert` goes back to it, `destroy` deletes the VM with its volumes and
secrets, after a question.

- **Hardware:** BIOS boot and standard VGA, because its display has many modes and can change them
  while a capture runs; a SATA disk and an e1000e network card, so Windows needs no driver from
  elsewhere. 8 virtual CPUs of the host's own model.
- **Two accounts:** `Administrator`, reached by SSH with a key made for this VM, and `tester`, a
  standard user who is signed in on the desktop. Tests run as `tester`, with the rights a person
  has.
- **Secrets:** the SSH key and the generated passwords are in `~/.local/share/haychat-vm/`
  (`HAYCHAT_VM_STATE`), readable only by you.
- **Quiet:** no updates, telemetry at its lowest setting, no error reports, no cloud checks by
  Defender. Windows activates its evaluation licence once during the installation, which is its
  only contact with Microsoft; after that the VM's firewall blocks the internet and the host's
  other networks.
- **What it still reaches:** all of libvirt's `default` network, 192.168.122.0/24, not only the
  host (192.168.122.1): also every other VM on it. Those reach this VM too, on its SSH port, which
  takes only the key, and on UDP port 40123, which `link` uses. The range is fixed in the firewall
  rule (`haychat-vm-no-internet` in `dev/windows-vm/setup.ps1`): where the network `default` has
  another one, change the rule before `create`.
- **Other VMs are safe:** the script works only on a domain that carries its own metadata mark and
  whose name starts with `haychat-win`, and only on volumes with that name. The original ISO is
  never attached.

`HAYCHAT_VM_NAME`, `HAYCHAT_VM_MEMORY_MB`, `HAYCHAT_VM_VCPUS` and `HAYCHAT_VM_DISK_GB` change the
defaults (the last three are whole numbers). A VM with another name than `haychat-win` keeps its
secrets in a directory of that name in `~/.local/share/haychat-vm/`. If it was made before that
rule, without `HAYCHAT_VM_STATE`, they are in `~/.local/share/haychat-vm/` itself: set
`HAYCHAT_VM_STATE` to it.

### Sound

The VM has two sound cards, and neither can reach the host's speakers or microphones:

| In Windows | QEMU backend |
| --- | --- |
| "Speakers (High Definition Audio Device)" and "Microphone (High Definition Audio Device)" | `none`: plays into nothing, records silence |
| "Speakers (2- High Definition Audio Device)" | `wav`: writes what is played to a file on the host, which `dev/windows-vm.sh wav FILE` copies |

Before every start the script reads the QEMU command line that libvirt will use and refuses to
start the VM when it names any other sound driver, or a SPICE or VNC connection. Never add one.
There is no viewer: look with `screenshot`, act with scripts. **Never run the Windows build under
Wine instead**: Wine reaches the host's real devices.

### A Display That Somebody Added

`start`, `revert` and `destroy` refuse a VM that has a viewer (VNC or SPICE). The script never makes
one, so somebody added it by hand, for example with virt-manager, to work in the VM. **Their files
may be on its disk, and going back to a snapshot deletes everything written since.** So do not go
back to `clean`, and do not delete the VM. First ask whose it is and what they still need. Then, with
the VM shut down, keep its state and take the display out:

```sh
virsh -c qemu:///system snapshot-create-as haychat-win by-hand
virsh -c qemu:///system edit haychat-win    # delete <graphics …> up to </graphics>
```

The snapshot `by-hand` holds the disk and the display. `start` works again now, with their files in
the VM. After `revert` their state is one command away, `dev/windows-vm.sh revert by-hand`, which
brings the display back too; to leave it again, take the display out once more. Delete that
snapshot only when its owner says so (`virsh -c qemu:///system snapshot-delete haychat-win
by-hand`, after `revert`).

### Windows 10 and 11

HayChat's users have these, and some things differ from the Server: what is installed and running,
SmartScreen, Smart App Control, Secure Boot, older kernels. Each is a VM of its own with its own
name, which every later command needs too:

```sh
export HAYCHAT_VM_NAME=haychat-win11
dev/windows-vm.sh create --iso ~/iso/Win11_24H2_English_x64.iso --windows 11
dev/windows-vm.sh update                        # everything from Windows Update
dev/windows-vm.sh start
```

`HAYCHAT_VM_NAME=haychat-win10` and `--windows 10` for the other one. Run one VM at a time if the
host has other work.

- **The ISO** is Microsoft's ordinary one, English (United States), 64-bit, with several editions.
  The script installs Pro, which it chooses by name.
- **No key and no activation.** Windows works without, with a note on the desktop and without
  its personal settings. Nothing here gets around the activation. Whether your use is covered by
  a licence is for you to know.
- **Two snapshots.** `clean` is the system as it comes from the ISO. `update` starts from there,
  installs what Windows Update has (without previews and drivers) with as many restarts as it
  takes, prints the build and takes the snapshot `updated`: about an hour. `revert updated` goes
  back to that one. After the installation the VM reaches the internet only during `update`, and
  because that begins with `clean`, nothing that you test is in it then. An update that fails gets
  a second try after the restart. When it fails again, or `update` ends early for another reason,
  also by Ctrl+C, the script turns the VM off and goes back to `clean`. Only when the script itself
  is killed or the host goes down it cannot: run `revert` then, before the next `start`.
- **`update` refuses the Server**, and a VM that does not say which Windows it has, because it was
  made before the script wrote that down. For Windows 10 or 11 you can add it (here for 10):

  ```sh
  virsh -c qemu:///system metadata haychat-win10 --config --key haychat \
      https://git.spyingwind.com/quonic/haychat/windows-vm \
      --set '<vm made-by="dev/windows-vm.sh" windows="10"/>'
  ```

- **During the installation** the script fetches the OpenSSH server from Windows Update, because it
  is not on these ISOs. The first-start screens fetch two or three updates of their own then, too
  (for Windows 10 KB5020683 and KB5026037). The build stays the ISO's.
- **SmartScreen** stays on, as people have it, but cannot ask Microsoft: for a program that is
  marked as downloaded it says that it cannot be reached.
- **Smart App Control** (Windows 11) evaluates the computer after the installation and lets
  everything run. To see what people get who have it on, switch it on, which only `revert` takes
  back:

  ```sh
  dev/windows-vm.sh ssh 'Set-ItemProperty HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy `
    VerifiedAndReputablePolicyState 1; citool.exe -r -json'
  dev/windows-vm.sh stop && dev/windows-vm.sh start
  dev/windows-vm.sh ssh '(Get-MpComputerStatus).SmartAppControlState'        # On
  ```

  It then refuses HayChat, whose programs are not signed: "Smart App Control blocked an app that
  may be unsafe", with no way to run it anyway. The VM cannot ask Microsoft; with a connection
  Windows does, and refuses unsigned programs that are not known there. Copy the files in **after**
  switching it on: programs that Windows ran while it evaluated may still start.
- **Telemetry** is at the lowest setting that Pro has ("required"), and the firewall lets none of
  it out except during `update`.
- **Windows 11** starts with UEFI, Secure Boot with Microsoft's keys and an emulated TPM 2.0
  (`swtpm`, `swtpm-tools` and `edk2-ovmf` on Fedora), as it demands. Its display has the one size
  1920x1080, for the basic adapter cannot change it under UEFI: use one of the others to test
  changes of the resolution. Its disk is not encrypted, because a snapshot does not bring the TPM
  back. Windows 10 has the Server's hardware: BIOS, no TPM.
- **Time and disk:** on a busy host the installation took 12 minutes (10) and 30 (11), and
  `update` 40 and 60, in three rounds. Each disk may grow to 80 GB; with both snapshots they take
  about 24 GB (10) and 30 GB (11).

## Running the Client

Test what people get: build the release archives
([deploy/README.md](../deploy/README.md#release-builds)), here with the version `0.0.0-test`, copy
the Windows one in and unpack it.

```sh
dev/windows-vm.sh copy dist/haychat-client-0.0.0-test-windows-x86_64.zip C:/haychat-test/
dev/windows-vm.sh ssh 'cd C:\haychat-test; Expand-Archive haychat-client-*.zip .'
```

An SSH session has no desktop: no window, no screen capture. `desktop` runs a program in the
session of `tester`, waits, prints its output and returns its exit status:

```sh
dir='C:\haychat-test\haychat-0.0.0-test-windows'
dev/windows-vm.sh desktop --cwd "$dir" -- "$dir\\haychat-client.exe" --screen-check --list
dev/windows-vm.sh desktop --cwd "$dir" --env 'APPDATA=C:\haychat-test\alice' --detach -- \
	"$dir\\haychat-client.exe"                  # its own profile; prints a job name
dev/windows-vm.sh screenshot alice.png
dev/windows-vm.sh collect JOB                   # waits for it and prints its output
```

- Give every client its own profile, with `--env APPDATA=…` or `--config-dir`.
- `--headless` clients run over `ssh` as well, where their standard input and output are a pipe to
  a script on the host.
- `--ui-script` drives the window without the mouse ([testing-harness.md](testing-harness.md)),
  but turns the global push-to-talk key and the raising of the window off. For those, start the
  window normally and use real input: `C:\haychat-vm\tools.ps1` has PowerShell functions for keys,
  the pointer, windows, the resolution, the display scale and the sound devices, listed at the top
  of `dev/windows-vm/tools.ps1`.
- PowerShell scripts with characters outside ASCII need a UTF-8 byte order mark.

### A Server on the Host

Host firewalls usually refuse connections from the VM. `link` therefore opens the way from the
host: it carries one UDP port over a flow that the host starts, until you end it.

```sh
./dev.sh up                         # or any server on this host's loopback
dev/windows-vm.sh link 12345        # 127.0.0.1:12345 in the VM is the host's 127.0.0.1:12345
```

Start it again after the VM restarts. All clients in the VM share the server's view of one address,
so the per-address limits ([server-configuration.md](server-configuration.md)) apply to them
together.

### The Client's Tests

CI checks the client's tests for Windows (`odin check`) but neither links nor runs them. **Before a
release, and after a change to how the client handles its files, run them all in the VM** (five
minutes together). It needs the Windows client with its libraries, an unpacked release archive or
what `./build.sh windows` makes:

```sh
dev/windows-vm.sh start
dev/windows-client-check.sh build/windows
dev/windows-vm.sh stop && dev/windows-vm.sh revert
```

It builds the test program, copies both into the VM and runs there as `tester`:

- **All the tests** of `client`. They must end with "All tests were successful." A test that is only
  about Linux is not built for Windows: it is behind `when ODIN_OS == .Linux` or in a file with a
  build tag. One that cannot test all it should says "skipped" and why, and the script lists those
  at the end: now only `testNamesInSentences`, which reads the source. One that needs Opus, RNNoise,
  the echo cancellation or the video library fails without it. Some tests measure time, so give the
  host no other work meanwhile.
- **The real client on made-up profiles** (`dev/windows-vm/profile-cases.ps1`): deleting everything
  with links, long names, held files and missing rights, and starts while a file cannot be read. The
  last line must be "0 failed".

`HAYCHAT_CLIENT_CHECK=tests` or `=profiles` runs one of the two. Where the host's `odin` is not the
pinned one, build the test program in the dev image (`podman images` lists its tag) and give it as
the second argument. The image needs the folder that `deploy/windows-sdk-root.sh` prints, here
mounted at `/sdk`:

```sh
mkdir -p build/out
podman run --rm --init --security-opt label=disable -v "$PWD:/src" -w /src \
	-v "$(deploy/windows-sdk-root.sh):/sdk:ro" localhost/haychat-dev:TAG \
	odin build client -build-mode:test -target:windows_amd64 -linker:lld -windows-sdk-root:/sdk \
	-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_FANCY=false \
	-out:build/out/client-tests.exe
dev/windows-client-check.sh build/windows build/out/client-tests.exe
```

### Test Programs and Benches

`odin test` on the host can only build for Windows. Build the test program with the Windows SDK
that `deploy/windows-sdk-root.sh` fetches, copy it in and run it there:

```sh
odin build client -build-mode:test -target:windows_amd64 -linker:lld \
	-windows-sdk-root:SYSROOT -out:client-tests.exe
```

The client's tests need `libopus-0.dll`, `rnnoise.dll`, `haychat-webrtc-apm.dll`,
`haychat-video.dll`, `SDL3.dll` and `SDL3_ttf.dll`: run them with the unpacked archive as the
working directory. Do not set `SDL_AUDIO_DRIVER` for them, it wins over the driver a test asks for.

`-define:ODIN_TEST_NAMES=client.testSavedFileKeepsItsMark` builds one test alone: that a saved file
keeps its mark as one from the internet. `desktop --env 'HAYCHAT_TEST_SHARE=\\localhost\NAME'` has
it also save to a share of the VM's own, under names around and above Windows' limit of 260
characters. Run it after a change to `client/share_name.odin` or the Odin pin. The share is one
that `tester` may write to:

```sh
dev/windows-vm.sh ssh 'New-Item -ItemType Directory C:\haychat-share | Out-Null
	icacls C:\haychat-share /grant "tester:(OI)(CI)F"
	New-SmbShare -Name haychat -Path C:\haychat-share -FullAccess tester,Administrator'
```

A line "A file was replaced after N ms" is normal there: Windows refuses to replace a file for a
moment after it was written, and the client tries again (`client/replace_file.odin`, #407).
`client.testReplaceFileThatIsOpen` holds the file open itself, on the disk and on that share. Run
it after a change to `replace_file.odin`.

The tests of how the network worker waits (`client/network_wait_test.odin`, #135) need only the two
SDL libraries: name all of that file in `-define:ODIN_TEST_NAMES=`, each as `client.NAME`, separated
by commas.

The fonts for other scripts (`testWindowsFonts` looks in the VM's own fonts for a character of each
script, and fails naming the ones without) need only the two SDL libraries of the Odin release:

```sh
sysroot=$(deploy/windows-sdk-root.sh)
mkdir -p build/font-tests
cp "$(odin root)"/vendor/sdl3/SDL3.dll "$(odin root)"/vendor/sdl3/ttf/SDL3_ttf.dll build/font-tests/
for package in systemfont ui; do
	odin build client/$package -build-mode:test -target:windows_amd64 -linker:lld \
		-windows-sdk-root:"$sysroot" -define:ODIN_TEST_THREADS=1 \
		-out:build/font-tests/${package}_test.exe
done
dev/windows-vm.sh ssh 'New-Item -ItemType Directory -Force C:\haychat-test | Out-Null'
dev/windows-vm.sh copy build/font-tests C:/haychat-test
for package in systemfont ui; do
	dev/windows-vm.sh desktop --cwd 'C:\haychat-test\font-tests' -- \
		"C:\\haychat-test\\font-tests\\${package}_test.exe"
done
```

Both must end with "All tests were successful."

### Pictures

`dev/windows-picture-check.sh [FILE...]` builds the picture decoder with libwebp, two test versions
of it and the tests of `picture-decoder` and `client/picturehost`, and runs them in the VM as
`tester` (about two minutes, most of it building). These tests are the proof that Windows locks the
decoder down (#142): 29 kinds of attempts to reach something outside it, each of which must work
without the lock-down and fail with it, and each part of the lock-down left out once, by the client
or by the decoder, which the check must notice. FILEs are shown with `client --picture-check` as
well. **Run it after a change to `picture-decoder/`, `client/picturehost`, the Odin pin or libwebp,
and before a release**, because CI cannot. The VM must be running and is left so.

`HAYCHAT_PICTURE_LONG_MINUTES=35 dev/windows-picture-check.sh` then also lets four decoders play a
GIF, or wait with one, for 35 minutes. Windows does work of its own in every process after a while:
on Windows 11 and Server 2025 that once ended every GIF 300 s after its start. Run it on Windows 10,
11 and the Server after a change to the lock-down.

The attempts reach for nothing outside the VM: files, a registry key and other objects that the
tests make for themselves and remove, one of Windows' own files and keys, and their own port on
127.0.0.1.

## What Needs a Physical Machine

- Hearing: how voice, noise suppression and echo cancellation sound with a real microphone and
  speakers, and real devices that come and go (a headset pulled out, Bluetooth and its hands-free
  profile).
- A camera.
- Several monitors, mixed GPUs, rotation, HDR, a game in exclusive full screen: the VM has one
  display on a basic adapter.
- Drivers of real hardware, what computer makers and other virus scanners add to Windows 10 and 11,
  and OneDrive, which needs an account.

The checklists say which steps ran in the VM:
[voice, links and the profile](voice-manual-test.md#windows-manual-checklist),
[camera and screen](video-manual-test.md#screen-sharing-on-windows-211).
