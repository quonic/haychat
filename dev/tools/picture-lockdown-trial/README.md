# Can Windows lock the picture decoder down?

This is the trial for [#142](https://git.spyingwind.com/quonic/haychat/issues/142), package I0. On
Linux HayChat decodes every picture in a small program that can reach nothing: no files, no
network, no other programs. The trial finds out how to do the same on Windows. The result is in
`docs/plan/2026-12-24-image-previews.md`, section 3. None of this is part of HayChat.

Two programs:

- `haychat-trial-decoder.exe` (`decoder/`) is HayChat's picture decoder with a Windows start. It
  also plays a decoder that somebody took over: it tries to read files, connect, start programs,
  take memory and so on.
- `haychat-lockdown-trial.exe` (`launcher/`) plays the client. It starts the decoder without a
  lock-down and in seven kinds of it, and writes down what still works.

The attempts are aimed only at things the trial makes for itself, plus one file and one registry
key of Windows that every program may read. It connects to nothing but itself, changes no
settings, and removes what it made.

## For testers: Windows 10 or 11

You need nothing but the zip, which a maintainer sends you or builds (below). It takes about a
minute. No administrator rights: use the account you normally use.

1. Extract `haychat-lockdown-trial.zip` into your **Downloads** folder.
2. Open the extracted folder, click into its address bar, type `powershell` and press Enter.
3. Run this and leave the computer alone until it is done:

   ```powershell
   .\haychat-lockdown-trial.exe
   ```

   If Windows says it protected your PC: **More info**, then **Run anyway**. The programs are not
   signed, like HayChat itself.

   If Windows or a virus scanner refuses the program outright, there is no result file. Please send
   the exact words of the message instead, or a picture of it, and which program it came from:
   Smart App Control (Windows 11: Windows Security, **App & browser control**), SmartScreen, or the
   scanner by name. That is a result too. Please do not turn any of them off for this.
4. Send back `haychat-trial-result.txt`, which is now in that folder. It holds your Windows
   version, the results, and no names of accounts, files or folders. Please add which virus scanner
   you use, and whether it said anything.

If you have a OneDrive folder, a second drive, a USB stick or a network share, please try them too.
The trial makes a folder of its own there for some seconds, with a copy of the decoder and a small
text file in it (in OneDrive they may be uploaded), and removes it. Name only those you have:

```powershell
.\haychat-lockdown-trial.exe folders "$env:OneDrive" D:\ \\SERVER\SHARE
```

This writes a new result file, so rename the first one before.

**What we want to see** is under `token+start`: "PNG, JPEG and GIF decoded" in the first table,
"worked 2 of 31" in the second (both are shared memory), "denied" for the token for nobody, and a
number, not "unknown", under "shared" in the table of what Windows counts. Anything else there is
worth a message, and so is a window that opens or a warning.

## For maintainers

```bash
dev/tools/picture-lockdown-trial/build.sh    # the zip is in build/picture-lockdown-trial/
```

It cross-builds on Linux and needs what `./build.sh windows` needs. In the test VM
(`dev/windows-vm.sh`, `docs/windows-vm.md`):

```bash
dev/windows-vm.sh ssh 'mkdir C:\trial; icacls C:\trial /grant "tester:(OI)(CI)F"'
dev/windows-vm.sh copy build/picture-lockdown-trial/*.exe 'C:\trial'
dev/windows-vm.sh desktop --cwd 'C:\trial' -- 'C:\trial\haychat-lockdown-trial.exe'
```

The parts, each of them also alone (`haychat-lockdown-trial.exe attempts`):

| Part | What it shows |
| --- | --- |
| `attempts` | Every attempt under every lock-down; a crash and an endless loop; the token; what Windows counts for shared memory; every attempt again with Windows' token for nobody; the handles the decoder holds, and what opens by way of them |
| `layers` | Which attempts work once one layer is taken out, and when the decoder forgets to give up the token it was started with |
| `cost` | What a start costs: the first of a new file, 100 in turns, 20 at once, and a decoder that was waiting |
| `folders` | Whether it starts from the trial's folder, the temporary folder, there with the mark of a download, and from the folders you name; and whether an attempt can read a file beside it (FAT and exFAT keep no permissions) |

`haychat-lockdown-trial.exe decode PICTURE...` decodes pictures under the recommended lock-down and
shows time and memory.

How to read the table of attempts: `WORKED` is bad everywhere but in the first column, which has no
lock-down. If something does not work there, the row shows nothing, and the trial says so. A `*`
means that a library was refused on the way to the attempt.
