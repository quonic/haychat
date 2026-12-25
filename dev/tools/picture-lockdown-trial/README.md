# Can Windows lock the picture decoder down?

This is the trial for [#142](https://git.spyingwind.com/quonic/haychat/issues/142), package I0. On
Linux HayChat decodes every picture in a small program that can reach nothing: no files, no
network, no other programs. The trial finds out how to do the same on Windows. The result is in
`docs/plan/2026-12-24-image-previews.md`, section 3. The first two programs are not part of HayChat.

Three programs:

- `haychat-trial-decoder.exe` (`decoder/`) is HayChat's picture decoder with a Windows start. It
  also plays a decoder that somebody took over: it tries to read files, connect, start programs,
  take memory and so on.
- `haychat-lockdown-trial.exe` (`launcher/`) plays the client. It starts the decoder without a
  lock-down and in seven kinds of it, and writes down what still works.
- `haychat-picture-decoder.exe` is the decoder that HayChat's Windows release has (package I2). The
  launcher starts it with HayChat's own code (`client/picturehost`), which shows whether the
  finished lock-down works on that computer too.

The attempts are aimed only at things the trial makes for itself, plus one file and one registry
key of Windows that every program may read. It connects to nothing but itself, changes no
settings, and removes what it made.

## For testers: Windows 10 or 11

Everything a tester needs is in the zip, and [`START-HERE.txt`](START-HERE.txt) in it says what to
do: extract it, double-click one program, wait about a minute, send one text file back.

## What the result must show

The result ends with a short list, "In short". On a computer where HayChat can show pictures every
line of it starts with "yes", and one of them says "all parts of the trial ran: product, attempts,
layers, cost, folders". In full:

| Part | What must be there |
| --- | --- |
| Shared memory of the launcher | "counted", with about 16 MB more in the second number |
| HayChat's own picture decoder | "its check: Ready", "Shown" for all five pictures, "200 of 200 starts" |
| Does the decoder start and decode? | `token+start`: "PNG, JPEG and GIF decoded" |
| What still works | `token+start`: "worked 2 of 31", both about shared memory. `nothing`: "31 of 31". An attempt that is refused there too, perhaps by a virus scanner or a firewall, says nothing about the lock-down on that computer: the short list then has a "NO" with its name, which is no fault of HayChat's |
| What Windows counts for shared memory | In the row "reserve shared memory at once", 1024 under "taken" and **1024 or a little more under "shared"**. "not counted", or a number near 0, means that a decoder could take the computer's memory without HayChat noticing. Then HayChat shows no pictures there, and its own decoder's check must say "SystemTooOld" ("NotLockedDown" in the zip of December 2026) and the log must have a line about counting shared memory |
| The token for nobody | `token+start`: "denied" |
| What a start costs, From which folders? | `token+start`: a time in every table, and "PNG, JPEG and GIF decoded" for every folder |
| The kinds of handles | Anything. HayChat's decoder keeps only the kinds in its list and closes all others; "Ready" above shows that this works with the kinds of this Windows |

Anything else is worth a message, and so is a window that opened or a warning.

The result has names of Windows' own folders, registry keys and objects, from the list of handles.
What would come after `\REGISTRY\USER\`, after `\Users\` or in the number of an account is
"(left out)".

## For maintainers

```bash
dev/tools/picture-lockdown-trial/build.sh    # the zip is in build/picture-lockdown-trial/
```

It cross-builds on Linux, needs what `./build.sh windows` needs, and prints the zip's path and
SHA-256. In the test VM (`dev/windows-vm.sh`, `docs/windows-vm.md`):

```bash
dev/windows-vm.sh ssh 'mkdir C:\trial; icacls C:\trial /grant "tester:(OI)(CI)F"'
dev/windows-vm.sh copy build/picture-lockdown-trial/*.exe 'C:\trial'
dev/windows-vm.sh desktop --cwd 'C:\trial' -- 'C:\trial\haychat-lockdown-trial.exe'
```

The parts, each of them also alone (`haychat-lockdown-trial.exe attempts`):

| Part | What it shows |
| --- | --- |
| `product` | HayChat's own decoder: its check, the four formats and a GIF that plays, 200 starts, and what HayChat would log |
| `attempts` | Every attempt under every lock-down; a crash and an endless loop; the token; what Windows counts for shared memory; every attempt again with Windows' token for nobody; the handles the decoder holds, their kinds, and what opens by way of them |
| `layers` | Which attempts work once one layer is taken out, and when the decoder forgets to give up the token it was started with |
| `cost` | What a start costs: the first of a new file, 100 in turns, 20 at once, and a decoder that was waiting |
| `folders` | Whether it starts from the trial's folder, the temporary folder, there with the mark of a download, and from the folders you name; and whether an attempt can read a file beside it (FAT and exFAT keep no permissions) |

`haychat-lockdown-trial.exe decode PICTURE...` decodes pictures under the recommended lock-down and
shows time and memory.

How to read the table of attempts: `WORKED` is bad everywhere but in the first column, which has no
lock-down. If something does not work there, the row shows nothing, and the trial says so. A `*`
means that a library was refused on the way to the attempt.
