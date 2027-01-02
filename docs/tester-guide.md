# HayChat Tester Guide

Thank you for testing HayChat. This guide explains what HayChat is, how to install and start
it, what the messages on screen mean, what to try, and how to tell us about problems. You do
not need to be a developer. Every screen and button is described in detail in the
[user guide](user-guide.md).

## What HayChat Is

HayChat is a chat app, a bit like a small Discord, that its users host themselves. The person
who invited you (the _maintainer_) runs a HayChat server; you run the HayChat client on your
computer and connect to it. HayChat is in early development, so expect rough edges: finding
them is the point of this test.

What works today:

| Feature                              | State                                                                                                                                                                                                     |
| ------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Text rooms                           | Works. Every account is in every public room, such as `#general`; other rooms are for whoever was added or has a role. New rooms show up in your list by themselves. See [Room access](user-guide.md#room-access) |
| Room history                         | Works. Messages are stored on the server; **Load older messages** at the top of a room fetches earlier ones, also after a restart                                                                         |
| Direct messages                      | Works. Below the rooms, the sidebar lists **Direct Messages** (recent conversations) and **Members** (everyone on the server, online first, with a green dot when online). Click a person to message them |
| Several servers                      | Works. The client can connect to more than one server at once                                                                                                                                             |
| Several computers                    | Works, and is new. Your account can be on up to five computers, see [Your computers](user-guide.md#your-computers). A lost or stolen one can be locked out, see [My computer was lost or stolen](user-guide.md#my-computer-was-lost-or-stolen) |
| Voice rooms                          | Works. Rooms have voice unless an admin made them text-only: **Join voice** in the room's header. See [Voice](#voice) |
| Video                                | Works. Camera and screen sharing for whoever is in a room's voice. See [Video and Screen Sharing](#video-and-screen-sharing) |
| Server settings                      | Works. The gear in a server's sidebar header: a display name for that server only, its label, and a volume slider and **Mute for me** for each person                                                     |
| Right-click menus                    | Works. Rooms, people, messages, server buttons and text fields have a menu: mark as read, copy, quote, send a message, join voice, and more                                                               |
| Editing and deleting messages        | Works. Right-click your own message for **Edit message** and **Delete message…**, or press Up in the empty message box. Edited messages say **(edited)**; rest the pointer on it for the history. See [Editing and deleting messages](user-guide.md#editing-and-deleting-messages) |
| Creating rooms                       | Only for admins and people whose role allows it. If you do not see **+ New room**, ask the maintainer for a room |
| Reporting a message                  | Works. Right-click a message for **Report message…**. It goes to the people who moderate the room or the server. See [Reporting a message](user-guide.md#reporting-a-message) |
| Files                                | Works. The paperclip left of the message box (or dropping files on the window) attaches up to four files to a message; **Save…** on a file saves it. Pictures are shown in the message and GIFs play. See [Files](user-guide.md#files) and [Pictures](user-guide.md#pictures) |
| Changing your password               | There is no password for signing in (see [Your Identity](#your-identity)). Your account's passphrase is changed in Settings → **Devices** → **Change it…** |

> [!IMPORTANT]
> Messages are encrypted between your computer and the server. Direct messages are also
> **end-to-end encrypted** when both of you can receive encrypted messages (a 🔒 on each
> message), and so are encrypted rooms (a 🔒 before the room's name). Other rooms are **not**:
> the server stores their messages in plain text, and the maintainer can read them, like any
> direct message marked "Unencrypted". Do not send anything in such a room you would not want
> the maintainer to see. Every message is signed by its sender, so the server cannot make one
> up in your name. End-to-end encryption and the connection also resist future quantum
> computers; someone who has not updated their client yet cannot get encrypted messages until
> they do (see [Encryption keys](user-guide.md#encryption-keys)).

## Getting the Client

### Download (recommended)

Open the releases page, <https://git.spyingwind.com/quonic/haychat/releases>, and download the
newest release for your system:

- **Windows:** `haychat-client-VERSION-windows-x86_64.zip`. Extract the whole zip into a folder
  (the `.dll` files must stay next to `haychat-client.exe`) and double-click
  `haychat-client.exe`. Test builds are not signed, so Windows SmartScreen may say the app is
  from an unknown publisher: choose **More info**, then **Run anyway**. Windows 11 may refuse it
  altogether, with "Smart App Control blocked an app that may be unsafe": then Smart App Control is
  on (Windows Security → App & browser control), which runs no unsigned program that Microsoft does
  not know and makes no exceptions. Such a computer cannot run a test build. A console window with
  the client's log opens next to the HayChat window; leave it open, it helps with bug reports.
  There is none when an invite link started HayChat. Pictures in the chat need Windows 10 or 11 in
  version 22H2 or newer with its updates; on an older one they are files to save.
- **Linux:** `haychat-client-VERSION-linux-x86_64.tar.gz`. Install the libraries it needs
  first:

  | Distribution              | Command                                                     |
  | ------------------------- | ----------------------------------------------------------- |
  | Fedora 44                 | `sudo dnf install SDL3 SDL3_ttf enet opus`                  |
  | Ubuntu 25.04+, Debian 13+ | `sudo apt install libsdl3-0 libsdl3-ttf0 libenet7 libopus0` |
  | Arch Linux                | `sudo pacman -S sdl3 sdl3_ttf enet opus`                    |

  For camera video and screen sharing also install libvpx and libyuv (`sudo dnf install libvpx
  libyuv`, `sudo apt install libvpx9 libyuv0`, `sudo pacman -S libvpx libyuv`); without them
  chat and voice work and video says it is unavailable. For WebP pictures install libwebp (`libwebp7`
  on Debian and Ubuntu). If text in other scripts shows as boxes, install the Noto fonts; `README.txt`
  in the archive has the commands.

  Then extract the archive and start `./haychat-client` from the extracted folder. Older
  distributions such as Ubuntu 24.04 do not have SDL3 yet; build from source instead, or ask
  the maintainer.

- **macOS** is not supported yet.

`README.txt` inside each download repeats these steps. `THIRD_PARTY_NOTICES.txt`, `LICENSE.txt`
and the `licenses` folder hold the licences and credits of HayChat and the code and fonts it
includes; keep them with the app if you pass it on.

### Build From Source

If there is no download for your system, or the maintainer asks you to test a newer version,
you can build the client. This needs the Odin compiler at the exact version HayChat pins and
takes about ten minutes the first time. On Linux with podman installed, the simplest way is:

```sh
git clone https://git.spyingwind.com/quonic/haychat.git
cd haychat
./dev.sh shell                                # opens a shell in the build container
odin build client -o:speed -out:haychat-client
exit
./haychat-client                              # needs the libraries listed above
```

On Windows, follow "Building the Windows Client on Windows" in
[deploy/README.md](../deploy/README.md).

## First Run

The first time the client starts, it shows a setup screen:

1. **Display name.** The name other people see. It must have at least 2 characters and at most
   32 bytes: ordinary letters and digits count 1 each, accented letters 2, and emoji 2 to 4, so a
   name with emoji may be shorter than you expect.
2. **Server host** and **Port.** Enter exactly what the maintainer gave you, for example
   `chat.example.org` and `12345`. You can also type `chat.example.org:12345` into the host
   field.
3. Press **Connect**.

The server **reserves a name for the first account that uses it**. Once you have connected as
`alice`, nobody else can use `alice` on that server.

**You have a second computer?** Do not enter your name on its setup screen: that would make
another account, and the name is taken. Add the computer to your account instead. On the first
one open Settings → **Devices** → **Add a computer…**, and on the second one choose **Restore from
a key backup…** on the setup screen. When it asks whether the old computer is still in use, answer
**Yes, keep both** (see [Your computers](user-guide.md#your-computers)). The passphrase that **Add a
computer…** asks for or suggests is [your account's](user-guide.md#the-accounts-passphrase) from then
on: write it down, because nobody can reset it.

To add, edit, or remove a server later, open **Settings** with the gear button at the bottom
of the narrow server bar on the left.

**You can change your name later** in **Settings**. The client reconnects, and each server
renames your account: you keep the same rooms and direct messages, and other people see the
new name straight away. The new name must be free; if another account has it, you get "The
name … is already in use on this server" and should pick another one. Messages other people
already have on screen keep the name you sent them with until their client loads that
history again (for example after a restart).

### Your Identity

There is no password. On first start the client creates a private identity key and stores it
in its config file:

- Linux: `~/.config/haychat/config.json`
- Windows: `%APPDATA%\haychat\config.json`

That key is what proves to the server that you are you. Do not share the file. If you delete
it, the client makes a new key, and the server will no longer let you use your old name: pick
a new one, or ask the maintainer to free the old one. Settings → **Keys** saves the key in a
file sealed with a passphrase, and restores it here or on another computer (see
[Backing up your keys](user-guide.md#backing-up-your-keys)). Make one now: without a backup or a
second computer, a lost disk means a lost account. The passphrase of your first backup becomes
[your account's](user-guide.md#the-accounts-passphrase). Write it down, because nobody can reset it.
Once HayChat has signed in to a server after that, the key is no longer in `config.json` but,
locked, in `account.dat` beside it.

**"HayChat did not start", and the message names a file in that folder?** HayChat cannot read the
file, and does not guess what is in it. Most often a virus scanner, a backup or a sync program has it
open: wait a moment and start HayChat again. Do not delete the file. Tell us which program it was if
you find out, and see [A config that cannot be
read](client-configuration.md#a-config-that-cannot-be-read) if it does not go away.

### Invite Codes

A server may let people join only with an invite code. Then, instead of the rooms, the client
shows **Sign up on …** with a field for the code: paste the code the maintainer gave you and
press **Sign up**. If someone has to approve sign-ups, also say in a few words who you are; the
client then shows **Waiting for approval** until they do (keep it open, or press **Check again**
later). An invite link (`haychat://…/invite/…`) fills the code in for you after you confirm the
server; HayChat makes itself the handler for such links when it starts. If you were given a
code for a server where anyone may join, tick **I have an invite code** when you add the server, so the code's roles or room apply to your new account. See the
[user guide](user-guide.md#signing-up).

## What You See on Screen

The narrow bar on the left lists your servers. A **dot** on each server button shows its
connection:

| Dot   | Meaning                                                   |
| ----- | --------------------------------------------------------- |
| Green | Connected                                                 |
| Amber | Connecting, or waiting before the next attempt            |
| Red   | Stopped: something needs your attention (read the banner) |

At the bottom of the room list, a status line repeats the state of the selected server, for
example "Connected as alice", "Connecting…", or "Reconnecting in 4 s".

While the selected server is not connected, a **banner** above the room explains why:

| Banner                                                             | What it means                                                                                                                                                                                                    | What to do                                                                                                                                                |
| ------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------- |
| "Connecting to …"                                                  | The client is trying to reach the server                                                                                                                                                                         | Wait a few seconds                                                                                                                                        |
| "Could not connect to …" / "Disconnected from …", with a countdown | The server cannot be reached or the connection dropped. The client tries again after 1, 2, 4, … seconds, up to every 30 seconds                                                                                  | Nothing; it reconnects by itself when the server is back. **Retry now** skips the wait. If it never connects, check the host and port with the maintainer |
| "The name … is already in use on this server"                      | Someone else has that name or one that differs only in capitals, or one of your computers that has an account of its own                                                                                         | Open **Settings** and choose another name                                                                                                                 |
| "The server's identity key does not match the one pinned for it"   | The server presents a different identity than the first time you connected. That is expected after the maintainer reset or reinstalled the server, but it could also mean someone is pretending to be the server | Ask the maintainer whether the server was reset. Only then press **Trust the new key**                                                                    |
| "This client and the server speak different protocol versions"     | Your client is older or newer than the server. The client tries again every half minute                                                                                                                          | Download the client version that matches the server                                                                                                       |
| "Display names must have at least 2 characters …"                  | The name in Settings is too short or too long                                                                                                                                                                    | Change it in **Settings**                                                                                                                                 |
| "You were removed from this server"                                | You were kicked; the reason, if any, is shown. The client does not reconnect by itself                                                                                                                          | Press **Retry now** when you want to come back                                                                                                            |
| "This account is banned from this server"                          | Your account was banned; the reason, if any, is shown                                                                                                                                                            | Ask the maintainer; you can connect again once the ban is lifted                                                                                          |
| "Too many connections from your network; try again later"          | Many computers with your internet address connected in a short time                                                                                                                                              | Wait; the client tries again by itself. If it stays, tell the maintainer                                                                                  |
| "HayChat cannot read the file in which it keeps your contacts' keys. Another program may have it open" | A file in the folder `keys` cannot be read now. HayChat does not sign in to this server without it, and tries again by itself | Wait, or close the program that has the file open. Do not delete it; the client's log names it. If it stays, see [A config that cannot be read](client-configuration.md#a-config-that-cannot-be-read) |
| "The server cannot reach its database right now; …"                | The server runs, but its database does not answer                                                                                                                                                                | Nothing; try again in a moment. If it stays, tell the maintainer                                                                                          |

When the server restarts, every client reconnects on its own; you should not need to do
anything.

## Voice

Rooms have voice as well as text, unless an admin made a room text-only (it has no **Join
voice**) or voice-only (it has no message box). You can be in one room's voice at a time, on
one server, and keep chatting anywhere while you are.

- **Joining:** open a room and press **Join voice** at the top right. The **voice bar** at the
  bottom of the room list shows "Joining voice: …", then "Voice connected: #room on Server". Under
  the room in the list you see everyone in its voice; a green ring around the dot means that
  person is speaking. This list also shows rooms you are not in.
- **Mute and deafen:** **Mute** in the voice bar stops sending your microphone at once;
  **Deafen** stops playing the others at once (and mutes you). The others see "muted" or
  "deafened" next to your name. **Leave** (or **Leave voice** in the room's header) leaves.
- **Echo cancellation:** on by default (Settings → Voice). With speakers, your microphone
  picks up the others; HayChat's echo canceller removes what it plays, so they do not hear
  themselves. It needs a few seconds after you join to settle. Headphones are still best, and
  with them you can turn it off. On Linux it needs the `webrtc-audio-processing` package
  (version 2: Fedora, Arch; Debian 13 and Ubuntu have only version 1.3) and
  `libhaychat-webrtc-apm.so` next to the client; without them the setting says "unavailable":
  use headphones, or PipeWire's echo cancellation ([Voice on Linux](voice-linux-audio.md)),
  not both.
- **Noise suppression:** on by default (Settings → Voice). It removes fans, hum and other
  steady background noise from your microphone, and in voice activity mode only speech opens
  it. Loud typing can still get through. RNNoise does it, which on Linux needs the `rnnoise`
  package (Fedora, Arch; `librnnoise0` on Debian testing); while echo cancellation runs,
  WebRTC's noise suppressor does it instead. Without either the setting says "unavailable" and
  voice works as before.
- **Windows:** while echo cancellation or noise suppression is on, HayChat takes the
  microphone's raw signal, without Windows' own processing. A laptop's built-in microphones
  can then sound quieter: raise **Input gain**. Tell us if they do, and which laptop.
- **Settings → Voice:** choose the microphone and speakers (or "System default"), the mode,
  and the levels. **Test microphone** plays your microphone back to you through the same
  codec, so you can set the **voice activity threshold** against the live level meter (the
  line on the meter) without joining a room.
- **Voice activity or push-to-talk:** by default HayChat sends while you speak louder than the
  threshold. In **Push-to-talk** mode it sends only while you hold the push-to-talk key
  (Left Ctrl unless you change it). It also works while another window has focus (turn
  **In other windows too** off in Settings → Voice if you do not want that). On Windows and
  on Linux with X11 HayChat follows the key itself. On Linux with Wayland your desktop
  handles it: the first time you use push-to-talk in voice it asks you to confirm a shortcut
  (pick one if Left Ctrl is not offered), and Settings → Voice shows the one it set. A
  push-to-talk key that types (a letter, a digit or Space) does nothing while you are typing
  in a HayChat text field, but opens your microphone while you type in other windows, so a
  key such as Ctrl or an F-key works best.
- **Linux needs libopus:** the `opus` package on Fedora and Arch, `libopus0` on Debian and
  Ubuntu (it is in the install commands above). Without it the voice bar says "Voice
  unavailable: libopus not found" and chat still works.
- **Reconnects:** if the connection drops while you are in voice, the voice bar says
  "Rejoining voice: …" and you are back in the same room once the client reconnects.
- **Two devices:** joining voice on a second device moves you there; the first device leaves
  voice with "joined voice on another device".
- **One person too loud or too quiet:** right-click them in the room's voice list, or open the
  server's settings (the gear in its sidebar header) → **Voice**, and move their volume slider
  or choose **Mute for me**. Only you hear the change.

### When Voice Does Not Work

- **Nobody hears you, or you hear nobody:**
  - On Linux, check that libopus is installed (the voice bar says so if it is missing).
  - In **Settings → Voice**, check that the right microphone and speakers are chosen.
  - On Windows, "Microphone not available: Windows keeps it from programs" means what it says:
    turn on **Let desktop apps access your microphone** in Windows' Settings → **Privacy &
    security** → **Microphone**, and go back to HayChat.
  - Check that you are not muted or deafened. HayChat mutes you by itself when you joined without
    a microphone, or lost it, and another one comes ("Microphone found: …" in the voice bar):
    press **Unmute**.
  - **Unmute** does nothing: there is no microphone, or **No microphone (listen only)** is chosen
    in Settings → Voice. The voice bar says which. If another program has the microphone, close
    that and press **Unmute** again: it looks for a microphone each time.
  - Open **Test microphone** and speak: the meter should move, and its bar should cross the
    threshold line while you talk. If it stays under the line, move the **voice activity
    threshold** to the left (lower) or raise the **input gain**.
- **The start of your words is cut off:** your microphone is quiet. Raise the input gain or
  lower the threshold until normal speech is well past the line, or use push-to-talk.
- **Others hear your room (a fan, typing) all the time:** check that **Noise suppression** is
  on in Settings → Voice. If they still do, the threshold is too low: move it to the right
  until the meter stays under the line while you are silent.
- **Choppy or robotic sound:** usually the network. Tell us your connection (Wi-Fi or cable,
  how far from the server) and whether it happens to everyone in the room or one person.
- **Others hear an echo of themselves:** somebody is using speakers. That person should check
  that **Echo cancellation** is on in Settings → Voice (and not "unavailable"), give it a few
  seconds after joining, and otherwise use headphones or, on Linux,
  [PipeWire's echo cancellation](voice-linux-audio.md#echo-cancellation). Music or videos from
  other apps are not cancelled. If the echo stays, tell us the speakers, the microphone and how
  loud the speakers are.

When you report a voice problem, include a screenshot of **Settings → Voice** (devices, mode,
threshold and the meter while you talk), the text of the voice bar, and the client log. If you
run the headless client, the output of its `voice-stats` command helps too.

## Video and Screen Sharing

In a room's voice you can turn on your camera and share a screen. The
[user guide](user-guide.md#video-and-screen-sharing) describes every control; this is what to
try and what to tell us.

- **Camera:** join voice with another tester and press **Camera** in the voice bar (under Mute,
  Deafen and Leave). Both of you should see it in the call area at the top of the room within a
  second or two, and "You" for your own. Try **Settings → Video** first: pick your camera,
  **Show preview**, and try 360p, 480p and 720p at 15 and 30 fps.
- **Screen:** press **Screen**. On Wayland your desktop asks what to share (a monitor or
  a window); on X11 and Windows HayChat lists your monitors. The others see a **Watch** button
  and nothing is sent to them until they press it. Try a window with small text (a code editor,
  a document) and scroll it, then a video playing.
- **Grid and focus:** click a tile to show it large, click again or press Esc for the grid;
  right-click a tile for its menu. With three or more people sharing, check the grid stays
  readable as people start and stop.
- **Looking away:** while you are in voice, open another room, a direct message or settings: one
  stream goes on in a small picture at the top right, the others pause, and voice keeps playing.
  Coming back (also by a click on the picture) brings them back within a second or two. Tell us
  when it shows somebody else than you expect, or covers what you need; it can be dragged to
  another corner, and **×** hides it.
- **Minimizing:** during a call with video, minimize the window or change to another workspace for
  ten seconds and come back: the pictures go on within a second. Tell us if they stay frozen, or
  freeze while you can see the window, and which desktop you use.
- **Encrypted rooms (🔒):** the same in an encrypted room, and when someone is removed from it
  while video runs.
- **Stop video…:** if you may kick people, right-click somebody's tile → **Stop video…**. Their camera
  and screen should end and stay off for 10 minutes in every room, and they should stay in voice. Tell
  us what the stopped person saw.
- **A long call:** keep a camera and a screen share running for 20 minutes or more, on a laptop
  if you have one. Watch the CPU (Task Manager, `top`) and the fan.
- **A worse network:** share or watch over Wi-Fi far from the router, or a phone hotspot.

What to tell us:

- What you shared: the camera's name, or the desktop (Windows version, or GNOME, KDE, Sway,
  Hyprland, an X11 desktop) and your monitors' resolutions and scaling.
- The text under the voice bar's buttons when a share fails or ends, a greyed button's tooltip,
  and anything a tile says instead of a picture ("Waiting for video", "Waiting for key",
  "Choose what to share in your desktop's dialog").
- How the picture looks to the others: sharp or blurry, blocky, smooth or jerky, how long it
  takes to appear after **Camera** or **Watch**, whether it freezes and for how long, and
  whether lips match the voice.
- How busy your computer is while you share (the CPU in Task Manager or `top`), and your
  network (Wi-Fi or cable).

The window shows no video statistics. If you can run the client headless as well (see
[testing-harness.md](testing-harness.md#video)), its `video-stats` command prints the frame
rates, bitrates, lost frames and keyframe requests of every stream; attach its output.

Known limits of this test build:

- Automatic tests send only generated test pictures between clients on one machine. Real
  cameras, the Wayland portals of each desktop, X11 and Windows are checked by hand, so your
  reports are how we find what differs between them.
- On **Windows**, screen sharing was tried only in a virtual machine with one display (Windows
  Server 2025), where it works, and no real camera was tried at all. Windows testers: tell us how
  both work for you, above all with several monitors, HDR or a full-screen game.
- On the Wayland compositor **niri** before version 26.12 HayChat cannot share a screen. 26.12
  should work and was not tried: tell us.
- No sound from a shared screen or app; videos you share play only on your computer.
- Single windows can be shared only through the Wayland portal; on Windows and X11 you share a
  whole monitor.
- Screens are sent at 15 frames a second by default (Settings → Video, up to 30) and cameras at
  720p and 30 fps, within the limits the server's admin sets.
- Lost packets are sent again when there is time for it. On a slow or very lossy network a picture
  can still lose frames, or freeze for a moment; more on this in
  [video-manual-test.md](video-manual-test.md#measurements).
- No pop-out windows yet.

## What to Test

Use HayChat as you would use any chat app, and keep an eye on these:

- **Connecting:** first start, the setup screen, and connecting to the server. Try a wrong
  host or port on purpose, then correct it in Settings.
- **Chatting in `#general`:** send messages, long messages, emoji, accented letters, and text
  in other scripts, also from right to left (Hebrew, Arabic). Check that everyone sees them with
  the right name and time.
- **History:** close the client, reopen it, and check that old messages are there. In a busy
  room, press **Load older messages** at the top and check nothing is missing or doubled.
- **Reconnecting:** put your computer to sleep, switch networks, or ask the maintainer to
  restart the server. The client should reconnect without you doing anything, and no
  messages should be missing or doubled.
- **Names:** try a name somebody else already uses, also one that differs from it only in
  capitals; you should get a clear message. Change
  your own name in **Settings**; the others should see the new name under **Members** and
  **Direct Messages** without restarting, and your rooms and conversations should still be
  there.
- **Direct messages:** click another tester under **Members** and message them. Check that
  both of you see the conversation, that it moves to the top of **Direct Messages** with an
  unread count when you are looking at something else, and that it is still there after
  restarting the client.
- **Unread counts:** rooms and conversations show a bold name and a count of messages you
  have not read yet. Check that a count is still there after you restart the client, that it
  clears once you open the room or conversation (with the HayChat window focused), and, if
  you use several computers, that reading on one clears the count on the other. Your own messages
  should never count.
- **Several computers:** add a second computer to your account (Settings → **Devices** → **Add a
  computer…**, and answer **Yes, keep both** on the new one). Check that it shows your rooms, your
  conversations and the older messages, that people can write to both computers and you can write
  from both, and that a call you join on one leaves the other. If you had a copy of your HayChat
  folder on another computer, start HayChat once on each of them after the update, and tell us what
  it said. Remove a computer that you no longer need, and ask somebody what they saw of it. Verify a
  contact on one computer and give your computers names: both should appear on the other one, also if
  it was off meanwhile. Tell us about every message that one computer shows and another does not, and
  about every question whose answer was not clear to you.
- **A lost computer:** play that one of your computers was stolen, best with a test account. Make a key
  backup first. On the "stolen" one, add somebody to an encrypted room and verify a contact. Then follow
  [My computer was lost or stolen](user-guide.md#my-computer-was-lost-or-stolen) on another one, with a
  watch: how long did it take until the computer was out, and was there a page on which you did not know
  what to click? Look at the "stolen" one after that: it should offer to read the messages that are on
  it, and to delete everything. Tell us if a name or a message is missing there. If you try to delete, do
  it on a computer whose HayChat you can spare, and look whether anything of yours is gone that is not
  HayChat's.
- **A new account:** with a test account, follow [Making a new account](user-guide.md#making-a-new-account),
  with the backup first. Was it clear what you lose and what to do afterwards? Are your servers and your
  settings still there? Tell us about every trace of the old account that you find in the new one.
- **Key backup:** make one in Settings → **Keys**, try a wrong passphrase, and look whether you
  would find the file and the passphrase again in a month.
- **Your account's passphrase:** set one in Settings → **Devices** → **Protect this account…**, and
  tell us whether you understood what it is for and what happens when it is lost. Start HayChat on your
  other computers. Each asks once whether it was you who set it: was it clear what to click, and did it
  worry you? After **Yes, it was me**, check that each of them asks for the passphrase when you add or
  remove a computer, and that the list no longer says that the passphrase does not protect one of
  them yet. Then change it on another computer than before, and do the same again. The
  others should ask again, with the day and the time. Try **No, it was not me** on one of them too, and
  tell us whether somebody who knows nothing of keys would know what to do there; **It was me after all** on that page takes it back. Ask a
  contact what they read after you had set the first one: a grey line says that a device with a new key
  took the place of your first one. Did they understand it, or were they worried? If your account was
  on five computers and a new one took the place of your **first** one with an earlier version, do not
  start HayChat on that first one again: as soon as one of the five places is free it is back in your
  account without a question, and your other computers say "A device was added to your account", with
  **Remove it…**.
- **Messages kept on this computer:** restart HayChat and check that encrypted conversations show
  what they did before. If you like to try more, make a key backup first, because some messages may
  not come back: then Settings → **Storage** → **Delete messages from this device…**, and tell us
  what came back and what did not.
- **Encryption:** compare the numbers in **Verify encryption…** with another tester, in person or in
  a call.
- **Settings files:** export your settings in Settings → **General**, and import them on another
  computer.
- **Voice:** join a room's voice with another tester (with headphones or speakers), talk, mute,
  deafen, and leave. Check that the speaking ring follows whoever talks, that mute and deafen show
  for the others, and that voice comes back by itself after a reconnect. Try push-to-talk
  (also while another window, such as a game or browser, has focus),
  a different microphone in **Settings → Voice** while you are in a room, and **Test
  microphone**. Join without a microphone too, and plug one in during the call: it should start
  muted. Tell us about delay, choppy sound, echo, or a level meter that does not move.
- **Server settings:** open a server's settings with the gear in its sidebar header. Give
  yourself a different name on that server only, change its label, and set another person's
  voice volume or mute them for yourself while you are both in voice.
- **Files:** attach a file or a few (the paperclip, or drag them onto the window), with and
  without text, in a room and in a direct message, and save the other person's with **Save…**.
  Check that the saved file opens and is the same as the original, that a file over the
  server's limit is refused before it uploads, and that **Cancel** stops a save. Tell us which
  system's save and open dialogs you used and whether they worked. If you saved a file of more
  than 4 MiB from an encrypted room or an encrypted direct message with an older version, save it
  again: that copy may have extra zeros at its end. On Windows, tell us if the properties of a
  saved file do not say that it came from another computer.
- **Pictures:** send photos, screenshots and GIFs, in a room and in a direct message.
  Check that a photo from a phone is the right way up, that nothing jumps when a picture arrives,
  and that scrolling through many pictures is smooth. Click one to see it larger, and use Left,
  Right and Esc there. In a public room and in a message from
  someone you never wrote to, a picture should wait for **Show picture**. GIFs should play while
  you work in the window, stop when you go to another one, and stop and go on with a click;
  tell us if something stutters or the fan starts, and which graphics card you have. Tell us about a
  picture that "could not be shown" and opens elsewhere, best with the file, and if Settings →
  General says that pictures are off, what it says and which distribution or version of Windows you
  use.
- **Editing and deleting:** edit your own messages from their menu and with Up in the empty
  message box, in a room and in a direct message; check that the others see the new text with
  **(edited)**, that resting on **(edited)** (or Ctrl+Up) lists every version with the right
  local time, that Esc cancels and your half-typed message comes back, and that **Delete
  message…** leaves "Message deleted" for everyone, also in the grey line under the name in
  **Direct Messages**. Tell us if an edit or a delete ever shows on one computer and not on
  another.
- **Reporting:** report a message of another tester who agreed to it, in a room and in a direct
  message, and ask the maintainer whether it arrived and what they could read.
- **Video and screen sharing:** see [Video and Screen Sharing](#video-and-screen-sharing).
- **Right-click menus:** right-click rooms, people, messages, the server buttons and the message
  box. Try copy, quote, mark as read and send message, and moving through a menu with the arrow
  keys, Enter and Esc.
- **The window:** resizing, high-DPI screens, typing with an input method (for example
  Japanese or Chinese), copy and paste. Start HayChat again while it runs, with its window
  minimized or behind others: the window comes to the front (on Wayland desktops it may only be
  marked as asking for attention), and no second one opens.

Anything confusing counts as a problem worth reporting, not only crashes.

## Reporting Problems

Open an issue at <https://git.spyingwind.com/quonic/haychat/issues> (you need an account on that
site; if you do not have one, send the same details to the maintainer directly). Please
include:

1. **What you did**, step by step, so someone else can do the same.
2. **What you expected** and **what happened instead**. A screenshot helps.
3. **The client's log.** Start the client from a terminal so you can copy its output:
   - Linux: `./haychat-client 2>&1 | tee haychat.log`, then attach `haychat.log`.
   - Windows: copy the text from the console window that opens with the client, or start it
     from PowerShell in its folder with `.\haychat-client.exe *> haychat.log` and attach
     `haychat.log`.
4. **Your system:** Windows or Linux (and which distribution), and the HayChat version (the
   release name you downloaded).
5. **The time it happened**, with your time zone, so the maintainer can find it in the
   server's log.

Never attach anything from your HayChat folder (`config.json`, `account.dat`, `storage.key`, the
folders `keys` and `cache`) or a key backup (`.hckeys`): they hold your private keys and open your encrypted
messages. The log contains none of them. A settings file (`haychat-settings-….json`) holds no key, but
shows which servers you use and whom you muted there.

If you found a way to read, change or forge something you should not be able to, do not open a
public issue: report it as [SECURITY.md](../SECURITY.md) says, by email or privately on GitHub.
