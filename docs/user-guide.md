# Using the Client

A reference for every screen and control of the HayChat client. Testers who want a gentler
introduction should start with the [tester guide](tester-guide.md). The settings the client keeps
are listed in [client-configuration.md](client-configuration.md), and the server-side rules
behind rooms, admins, names and unread counts in [rooms-and-accounts.md](rooms-and-accounts.md).

The window opens at once; connecting happens in the background.

## First Run and Settings

- **First run.** When the config has no display name or no server, the client shows a setup
  screen asking for a display name (at least 2 characters and at most 32 bytes; accented letters
  and emoji take 2 to 4 bytes; see [Display names](rooms-and-accounts.md#display-names)),
  a server host, and a port (default `12345`; `host:port` in the host field works too).
  **Connect** saves the config and connects. Tick **I have an invite code** when you were given
  a code: the server then shows its sign-up screen even if anyone may sign up there (see
  [Signing up](#signing-up)). If you already have an account, on another computer or in a backup
  of its keys, click **Restore from a key backup…** instead (see
  [Your computers](#your-computers)). If you lost the computer and have neither, read
  [I lost my computer](#i-lost-my-computer): it is quick.
- **Settings.** The gear button at the bottom of the server rail opens the same screen later, to
  change the global display name, add servers (with the same **I have an invite code**
  choice), and open a server's own settings from the server list. Changing the global name
  reconnects every server that has no name of its own, and each server renames your account (see [Display names](rooms-and-accounts.md#display-names)).
- **One window.** Starting HayChat again while it runs brings the window you have to the front
  instead of opening another. On Wayland desktops, where a program may not take the focus by
  itself, the window may only be marked as asking for attention. "HayChat is already running
  with this profile" appears when no window answers, for example because HayChat runs without
  one (see [One client per profile](client-configuration.md#one-client-per-profile)).

### Server Settings

The gear in the selected server's sidebar header (or **Server settings** in the server button's
right-click menu) opens that server's own settings in the main pane; switching rooms, servers or
conversations closes them again. They apply to that server only and are kept in this profile's
`config.json`. Nothing syncs them to your other computers; a
[settings file](#exporting-and-importing-settings) carries them there.

- **Profile:** a display name for this server only; empty uses the global one. Saving a new one
  renames your account on this server and reconnects only this server. When somebody who may
  rename people did so and locked the name, the section shows that name with "Set by this server"
  instead of the field. When the server has you under another name without a lock, for example
  because an admin changed it, the section shows that name with a button that asks the server for
  yours. It reconnects only this server.
- **Server:** the label (headers and the rail tooltip) and short label (the rail button, up to 3
  characters; empty fields are filled in from the address), the host and port (a new address
  reconnects only this server and pins its key afresh), the pinned key's fingerprint with
  **Forget key** (two clicks: clears the pin and reconnects, and the next connection pins
  whatever key the server presents; use it only when you know the server was reinstalled), and
  **Remove server** (two clicks). Removing it also deletes the
  [messages kept on this device](#messages-kept-on-this-device) for it, and says how much that is.
- **Voice:** every other user of the server, those in voice first, with a volume slider (0 to
  200 %) and **Mute for me**. Only you hear the change, at once, also while in voice; the user
  and the server are not told. A muted user's voice is dropped before it is decoded.
- **Signing up:** **Use an invite code** asks this server for its sign-up screen on the next
  connection even if anyone may sign up there. It changes nothing once you have an account.
- **Admin** (admins, and accounts whose roles allow managing rooms, invites, sign-ups, people or
  roles): see [Administration](#administration).

### Exporting and Importing Settings

At the end of Settings → **General**, **Export settings…** writes your preferences to one file
(`haychat-settings-DATE.json`), and **Import settings…** takes them from one: to set up HayChat
on another computer, or to go back to how it was.

- **What is in it.** The voice and video settings, your display names, and your servers, each with
  its address, its key, your labels, and the volumes and mutes you gave people there. It is plain
  text that you can read. **Anybody who has the file sees which servers you use and whom you muted
  there**, and it has no passphrase, so do not post it.
- **What is not in it.** Your account and everything secret: no keys, no contacts you verified, no
  messages. Your microphone, speakers and camera are left out too: their names belong to this
  computer, and another one has its own. So is Settings → **Files**: whether photos lose their
  details stays your choice on each computer, and no file can switch it off.
- **It is not the key backup.** The [key backup](#backing-up-your-keys) is your account; the
  settings file is how you like HayChat. For a second computer you want both: restore the key
  backup first, which also brings your servers, then import the settings file.
- **Importing.** Choose the file, or drop it on the General page. HayChat lists every change with
  the value you have now, and changes nothing before you click **Import**; **Cancel** leaves
  everything as it is. It names the people the file mutes, unmutes or makes louder or quieter (the
  first twenty, when they are many); on a server that is not connected it can only say their
  number there ("user 7"). The changes apply
  at once, also while you are in voice. What the file does not mention stays: people you muted on
  this computer stay muted.
- **Servers you do not have** are listed with their address and key, and are added only if you
  tick **Add these servers and connect to them**. HayChat then trusts the key in the file for that
  address, or, when the file has none, the first key it sees there. So tick it only for a file you
  made yourself, and look at the addresses first. What stands in quotation marks at the end of the
  line is only what the file calls the server.
- **Names** are taken only if you tick **Take these names**. A new name renames your account. If
  this computer has an account of its own (no key backup restored), leave the box alone: the
  server gave your name to the other account and would not let this one in under it.
- **Servers you have on both sides** are recognised by their key, not by their address, so nobody
  else is muted because a server moved or was replaced. HayChat never changes the address or the
  key of a server you already have. When it cannot tell whether two servers are the same, it
  leaves the server out and says why; "Connect to it once, then import again" means that this
  computer has not seen the server's key yet.
- **A file that is damaged**, was edited to a value HayChat does not take, or comes from a newer
  version is refused as a whole, with the reason, and nothing changes. That includes a name with a
  space at an end, two spaces in a row, or characters that do not show. An export refuses such a
  name too and says which one to change.

### Text in Other Scripts

HayChat brings its own font for Latin, Greek and Cyrillic letters, and one for emoji. For
everything else (Chinese, Japanese, Korean, Arabic, Hebrew, Thai, Hindi and so on) it uses the
fonts your system has. The first time a character turns up it can be a box for a moment, until
HayChat has found a font for it. If it stays a box, the system has none:

- **Linux:** every large desktop installs such fonts. If yours did not, install Noto and start
  HayChat again: `google-noto-sans-cjk-vf-fonts` on Fedora, `fonts-noto-cjk` and
  `fonts-noto-core` on Debian and Ubuntu, `noto-fonts-cjk` and `noto-fonts` on Arch. HayChat finds
  fonts with fontconfig, so the ones you prefer there are the ones it takes.
- **Windows** has fonts for nearly every script. Windows Server may lack them; the optional
  features named "Supplemental Fonts" in the system's settings add more.

**Hebrew, Arabic and other text from right to left** can be mixed with Latin words and numbers in
one line, and each part reads its own way. The first letter of a paragraph says which way the whole
paragraph goes. One from right to left begins at the right: in the field you type in at the field's
right edge, in a message where the message's longest line ends, so that a short one stays beside its
sender's name. There, the Left key goes forward in the text and Right goes back, also through a
Latin word, where the caret then moves the other way. Between a paragraph from right to left and one
from left to right, a key you hold down goes back and forth, as in other programs' text fields: go
on with Up, Down or the other key. Where the two directions meet, there is one caret: it stands
beside the letter that follows it.

HayChat orders such text by Unicode's rules, as other programs do, but for two things that keep a
message from reading as something else than was sent:

- No character turns letters or digits around. The two that are made for it (U+202D and U+202E, the
  overrides) only put their text into the other direction, so `gpj.exe` never reads `exe.jpg`.
- In a paragraph without a Hebrew, Arabic or similar letter, the characters that change the
  direction do nothing.

In a paragraph that has such a letter, those characters can still move whole words. Copying a
message gives you its text in the order in which it was written, and with those characters.

What does not work yet:

- **Vowel signs in a message with both Hebrew and Arabic** can be missing from the last letter of a
  word, where the system has a font of its own for each of the two.
- **Latin letters and digits beside Thai, Hindi and the like** come from the font of that script
  where it has them, so they look different from HayChat's own. So do a few symbols, such as ◼:
  one that is also an emoji is then not in color.
- **Chinese characters** that several languages write in their own way have the forms of the
  language whose font was needed first (Japanese after a message with kana, for example). They keep
  them until HayChat starts again or the display's scale changes.
- A text that uses 16 or more of the system's fonts gets no others, and HayChat keeps at most 64
  open. A message made to show every script there is keeps some of its boxes.
- **Emoji newer than HayChat's font** (it has those of Unicode 14) come from the system's fonts,
  without their colors. One that is made of several, such as a person walking to the right, shows
  as its parts: a person and an arrow.
- **Many very long Chinese or Japanese messages** (more than a thousand characters each) can make
  the window stop for a moment when a conversation full of them first shows.

## Connection Status and Reconnecting

- **Status.** The sidebar footer shows the selected server's status ("Connected as alice",
  "Connecting…", "Reconnecting in 4 s"), and a dot on each rail button shows every server's
  status: green connected, amber connecting or waiting, red stopped. While the selected server is
  not connected, a banner above the room explains why, with a **Retry now** button.
- **Reconnecting.** After a lost connection or a failed attempt the client retries after 1 s,
  2 s, 4 s, and so on, capped at 30 s, each shortened by up to 20 % of random jitter so clients
  do not all return at once. Restarting the server therefore reconnects every client without
  user action.
  The same goes for "Too many connections from your network; try again later": many people
  behind one address (a school, a VPN) connected at the same moment, and the client gets in as
  soon as the server lets that address through again.
- **"This client and the server speak different protocol versions".** Update the client, or wait
  until the server is updated: the client tries again every half minute and connects as soon as
  the versions match (see [protocol.md](protocol.md)).
- **"The sign-in was refused before the connection was encrypted".** Nobody can tell who sent
  such a refusal, the server or someone on the network, so the client does not repeat what it said
  and just tries again. If it keeps happening, ask the server's operator to look for
  `Refused a sign-in` in the server's log: the line gives the reason. Without such a line the
  refusal did not come from the server, or it was the limit on connections from one network,
  which the server logs only at the debug level. A ban or a name in use is always reported
  encrypted, with its own text.

- **What others on the network see.** That you connect to this server, when, and how much you send;
  not your name, not your key and not what the server answers. The first time you connect to a
  server the client does not know its key yet, so it tells whoever answers who you are. Someone who
  controls the network at that moment can pose as the server and learn your name and your public
  key. An [invite link](#invite-links) carries the server's key and rules that out. Once the
  server has answered, also when it refused you, the client keeps its key and says who you are only
  to a server with that key.

**Failures that stop retrying.** Some causes cannot fix themselves, so the client stops and says
what to do:

- The name belongs to another account on that server (another person, or one of your computers that
  has an account of its own instead of [yours](#your-computers)):
  choose another name in Settings, or one for that server only in its Server settings (**Open
  settings** in the banner goes to the one the server uses).
- The server's identity key does not match the pinned one (expected after a server reset or
  reinstall): **Trust the new key** replaces the pin, saves the config, and reconnects. Until you
  press it, the client has not told that server who you are.
- The display name is too short or too long, or the identity key in the config is corrupt.
- The account was kicked or banned: the banner says **Kicked** or **Banned** with the reason,
  and **Retry now** connects again (after a kick, or once the ban is lifted).
  Voice is not rejoined by itself afterwards.
- A sign-up was declined, or is waiting for approval (see [Signing up](#signing-up)).

## Signing Up

A server that is not open to everyone (or one you asked for its sign-up screen, with **I have an
invite code**, **Use an invite code** or an invite link) shows **Sign up on SERVER** in place of
the room, instead of signing you in. The rules behind it are in
[rooms-and-accounts.md](rooms-and-accounts.md#registration).

- **Invite code:** type or **Paste** the code you were given; dashes, spaces and case do not
  matter. The code goes only to this server, encrypted, and the client never saves it. On a
  server where anyone may sign up the code is optional.
- **Why you are signing up:** on a server where a person approves sign-ups, a few words about
  who you are (up to 500 characters), shown to the people who approve. A code made to skip
  approval needs none; the server says so when one is needed.
- **Sign up** sends it. The screen says the name your account will get; change it in Server
  settings first if you want another. A code that is not valid ("This invite code is not valid",
  also for an expired, revoked or used-up one) stays in the field so you can fix it.
- **Take your time.** The server stops waiting for the form after a while (10 minutes on most
  servers) or a few codes that were not valid. The screen says so, what you typed stays, and **Sign
  up** connects again and sends it. Opening another server clears the form.
- **Waiting for approval:** the request waits until someone approves it. If that is within those 10
  minutes and the client is open, you are signed in at once; otherwise **Check again** later.
- **Sign-up declined:** shown with the reason, if one was given, like a ban: the client does not
  try again until you press **Start again**.
- An account made with a room code is **restricted** to that room: you see only the people you
  share a room with (and the server's admins), and can message only them.

### Invite Links

An invite link (`haychat://HOST:PORT/invite/CODE?key=…`) holds the server's address, the code
and the server's identity key. Opening one (HayChat registers itself as the handler for
`haychat://` links when it starts; see
[client configuration](client-configuration.md#haychat-links)) hands it to the running window,
which comes to the front (at most every five seconds; after that it only asks for attention), or
starts HayChat, which asks first: **Sign up on SERVER with an
invite?** with the server key's fingerprint, **Continue** and **Cancel**. Continue adds the
server if it is new, pins the link's key, switches to it and opens the sign-up screen with the
code filled in; you still press **Sign up**. A link that names another key than the one already
pinned for that address is refused, because it may not lead to the real server. A link for a
server where you already have an account only says so. The buttons are grey for half a second when
the question appears, so that a double click in the browser does not answer it, and again when
the HayChat window gets the keyboard. The same goes for other questions that appear by themselves,
such as the one about a server's changed key, and what the page asks before it restores a key
backup.

### I Lost My Computer

Your only computer is gone or broken, and you have no other one with HayChat and no backup?

1. **Make a new account.** Install HayChat, and connect to the same server as the first time. Your old
   name may be taken; take another one for now. If the server wants an invite code, ask an admin.
2. **Call an admin,** the person who runs the server, so that they hear or see that it is you. The
   phone is fine, and so is a voice call in HayChat. Tell them the name of your new account.

That is all. The admin puts your new account in the place of the old one: you get your name, your
roles and your rooms back, and nobody can use the old account there any more. If you were on several
servers, do the same on each. To some rooms somebody has to add you again. Mostly the admin sees
which, but not if they had banned the old account before, so remember which rooms you were in. The
messages on the server stay, but encrypted ones from before, also your direct messages, cannot be
read with the new account.

Is the old account still on the computer that you use now, and you need a new one because somebody else can
use the old one? Then step 1 is Settings → Devices → **Make a new account…**, at the bottom of the page. The
rest is the same.

### When Somebody Else Has a New Account

You may see two accounts of a friend, "bob" and "bob (old)". Write to "bob". If you want to be sure
that it is them, call them, as the admin did.

## Rooms, Direct Messages and Unread Counts

The selected server's sidebar lists its **Channels**, then **Direct Messages** (recent
conversations, newest first) and **Members** (every other account, online first, then
alphabetical). A green dot marks an account that is online.

- **Rooms.** The channel list shows the rooms you are in: every **Public** room, and the invite
  rooms someone added you to. Clicking a channel opens it, with **Load older messages** at the
  top while older history exists. A voice-only room shows "This room is voice only" where the
  composer would be. In a room whose history is **From join** you see only what was sent after
  you were added. See [Room access](#room-access).

### Room Access

Each room has an access mode, chosen when it is created:

| Mode | Who is in it | Who adds people | Who removes people |
| --- | --- | --- | --- |
| **Public** | Every account, new ones too | Nobody needs to | Admins |
| **Member invite** | Whoever was added | Its members and admins | Admins |
| **Admin invite** | Whoever was added | Admins | Admins |
| **Roles** | Whoever holds one of the room's chosen roles | Nobody: an admin gives the role | Nobody: an admin takes the role away |

- **Members…** in a channel's right-click menu (invite rooms, and every room for admins) opens
  the room's **Members** page: who is in it, **Add** next to everyone else when you may add
  people, **Remove** for admins, and **Leave room**.
- **Invite to room…** in an account's right-click menu lists the rooms you may add people to;
  pick one and the answer ("Added bob to #team.") shows under the composer.
- **Leave room…** in a channel's menu leaves an invite room (it takes a second click, "Click again
  to leave"; for an encrypted room "Click again to leave and delete its messages here", because the
  [messages kept on this device](#messages-kept-on-this-device) go with it). Public rooms cannot be
  left. In an Admin invite room only an admin can add you back.
- **Roles** rooms take their members from roles: an admin picks one or more roles when creating
  or editing the room, and everyone holding one of them is a member at once. Being given such a
  role adds you to the room, and losing it (or the role being deleted) takes you out; you cannot
  leave a Roles room yourself. Encrypted rooms cannot be Roles rooms.
- **Room permissions.** A room may let members do less than usual: a room whose members may not
  send shows **You cannot send messages in this room** where the composer would be, and in voice
  you join and listen but nobody hears you (the voice bar says **You cannot speak in this
  room**). A room can also let some roles manage its members or edit it. The controls follow at
  once when a permission or a role changes. See [Permissions](#room-permissions).
- **History for new members** is set when the room is created and never changes: **From join**
  (new members read only what is sent after they were added; someone removed and added again
  starts over) or **Full history** (they read everything). Public rooms always show the whole
  history.
- Unencrypted rooms are readable by the server: access modes decide who the server lets read
  a room, and the server and its operator can still read every unencrypted room.
- **Encrypted rooms** (invite rooms an admin created with **Encrypt this room**, shown with a
  🔒 before the room's name in its header) are end-to-end encrypted: every message is sealed by
  its sender's client for the members the room's signed member list names, the server stores
  only sealed bytes, and each opened message carries a 🔒. Your first message in a session
  (and the first after the member list changed) waits a moment under "Setting up
  encryption…" while your client hands its new room key to the members. A message whose key
  has not reached you yet shows **Waiting for this message's key from <name>**: your client
  asks the sender, whose client answers when it is online and you were a member when the
  message was sent; it opens by itself once the key arrives. A message that fails its checks
  shows **This message could not be decrypted** and stays that way. Someone removed from the
  room keeps what they could already read but gets no key for anything sent after the
  removal; someone added to a From join room reads what is sent from then on. In a **Full
  history** encrypted room a newcomer reads the older messages too: the member who added them
  hands over the keys they hold, and other members' clients answer for the rest, so an older
  message opens once a member who has its key is online (until then it shows **Waiting for
  this message's key**). Losing your key store file does not lose the room's
  messages: your client fetches the keys again from the server. Voice in an encrypted room is
  end-to-end encrypted too ([Encrypted voice](#encrypted-voice)). Their **Members** page lists
  the
  members, the **managers** (who sign who joins, add and remove people and other managers)
  and the server's **admins** separately, each with their key state ("Verified", "Not
  verified", "Key changed", "No key"). A manager can **Make manager** / **Remove manager**, and
  a manager who is also an admin can switch the room between letting members invite and
  letting only admins invite. An admin who is not a manager can still remove people (the
  server records it) but is told "Only this room's managers can add members; ask <names>".
  Every change shows in the room as a line from **Member list** ("alice added carol", "the
  server removed dave"). If the server ever presents a member list that does not match what
  your client verified, the room says **This room's member list was changed on the server**
  and your client changes nothing more in it; tell an admin.
- **Direct messages.** Clicking a conversation or a member opens the conversation in the main
  pane, with the person's name and online state in the header, the transcript (your own messages
  are labelled "You"), **Load older messages**, and a composer like the room one. A message that
  arrives for a conversation moves it to the top of **Direct Messages**. Conversations belong to
  one server; the rail has no separate direct-message button.
- **Previews.** Under each name in **Direct Messages** a grey line shows the conversation's
  newest message, cut to the width of the list (rest the pointer on the row for more of it). It
  reads as the message itself does: an edited message shows its latest version, a deleted one
  "Message deleted" or "Removed by the server", one with only files "Attachment: NAME" or
  "3 attachments", and one that could not be opened says so. Nothing shows there that your
  client could not check.
- **Unread counts.** A channel or conversation with unread messages is drawn bold with a count
  badge ("99+" from 100 on). The client marks the conversation you are looking at (selected, with
  the window focused) read up to its newest loaded message, and reading on one device clears the
  badge on your other devices. The exact rules are in
  [rooms-and-accounts.md](rooms-and-accounts.md#unread-counts).

## Context Menus

Right-click opens a menu at the pointer, kept inside the window. Up and Down move through it,
Enter picks, and Esc or a click outside closes it (that click does nothing else).

| Where | Entries |
| --- | --- |
| Channel | Mark as read (when it has unread messages, including ones not loaded yet), Join voice or Leave voice (not in a text-only room), Copy room name, Members… (invite rooms; every room for admins), Leave room… (invite rooms; "Click again to leave", for an encrypted room "Click again to leave and delete its messages here", then you leave); admins and holders of **Manage rooms** also get Edit room… and Delete room… (the room form opens with **Confirm delete** armed, so one more click deletes) |
| Direct Messages and Members rows, sender names above messages | Send message, Mark as read (for an existing conversation with unread messages), Copy name, Verify encryption… (for someone else, see [Encryption keys](#encryption-keys)), Invite to room… (for someone else, when you may add people to a room: it lists those rooms) |
| Voice participant in the channel list | Send message and Copy name, Invite to room… (as above), and for anyone but you **Mute for me** / **Unmute for me** and a volume slider (0 to 200 %, kept like the Voice section of Server settings) |
| Message | Copy message, Copy selected text (with a selection in the transcript), Copy name, Quote (adds the message as `> ` lines to your draft and focuses the composer; both use the latest version of an edited message), and in rooms Send message to sender for other people's messages; for your own messages **Edit message** and **Delete message…**, and with the [Manage messages](#deleting-messages) permission **Delete message…** on other people's room messages (see [Editing and deleting messages](#editing-and-deleting-messages)). For other people's messages **Report message…** (see [Reporting a message](#reporting-a-message)); a message whose sender your client could not verify shows it greyed out as "Report message (not verified)". A deleted message offers only Copy name |
| File or picture in a message | **Save…**, Copy file name, for admins **Remove attachment…**, and for pictures **Show picture** when one waits for you, **Show larger** when it is there, and for a GIF **Pause GIF** or **Play GIF** |
| Server button in the rail | Server settings, Retry now (while not connected), Copy address, Remove server… (the entry turns into "Click again to remove", with the size of the messages kept on this device; the second click removes it and them) |
| Text fields (the composer and the Settings fields) | Cut, Copy, Paste, Select all |

Pictures, direct conversations and, while anyone can sign up on the server, public rooms also get
**Always load pictures here** or **Stop loading pictures here** (see [Pictures](#pictures)).

Account rows, voice participants and sender names also show the account's roles ("Roles: …",
greyed) to everyone. Admins also get **Rename…**, **Make admin** or **Remove admin**, **Kick…**,
**Ban…** or **Unban**, and, once the server has a role to give, **Roles…** (Server settings →
Admin with that account's role checkboxes open), greyed out where the server refuses them.
Accounts whose [roles](#roles) allow one of these (**Rename people**, **Kick people**, **Ban
people**, **Manage roles**) get that entry only, greyed out for everyone who does not rank below
them. **Rename…**, **Kick…** and **Ban…** open Server settings → Admin with that account's
confirmation open, since they need a name or a reason.

## Editing and Deleting Messages

You can edit and delete your own messages, in rooms and in direct conversations, encrypted or
not. Admins, and accounts with the **Manage messages** permission, can also delete other people's
room messages.

- **Editing.** Right-click your message and pick **Edit message**, or press Up in the empty
  message box to edit your newest message there. The message's text moves into the box under
  an **Editing message** bar: change it and press Enter to save, or press Esc (or the bar's ×)
  to cancel. Whatever you had typed in the box before waits and is back after you save or
  cancel. An edit changes the text only: a message's files stay as they are, and the paperclip
  is hidden while you edit. A message without files cannot be edited to nothing. You can edit
  a message as often as you like, up to 100 times. Editing needs what sending needs: in a room
  where you may not send any more, **Edit message** is greyed out.
- **Encrypted conversations.** An edit of an encrypted message is encrypted too, the same way
  as a new message, and it reaches the people who can read the conversation now. In a
  direct conversation whose encryption is still being set up the bar stays open with "Setting
  up encryption…" and the edit goes out by itself once it can. An encrypted message that could
  not be opened cannot be edited.
- **"(edited)".** An edited message shows its latest version with **(edited)** after it. Rest
  the pointer on it (or click it, which keeps it open) for its **Edit history**: the original
  and each edit, oldest first, with the time of each on your computer's clock. A long history
  scrolls. An edit is shown only once your client has checked that its author signed it; one
  still waiting for a key reads "Waiting for key…", and one that does not check out reads "This
  edit could not be verified" with the reason, and is never shown: the message keeps its last
  good version and reads **(edited) · An edit could not be verified**. Editing never makes a
  message unread again.
- **Edit history from the keyboard.** Ctrl+Up opens the history of the newest edited message in
  the conversation, and pressed again that of the one before it; Ctrl+Down goes back to a newer
  one. While you are editing a message, Ctrl+Up opens that message's history first. Up, Down,
  Page Up and Page Down scroll a history that is longer than its box, and Esc closes it. You can
  keep typing meanwhile: what is in the message box, and an edit you have started, stay as they
  are. This finds the messages that are loaded; **Load older messages** brings more.
- **Deleting.** **Delete message…** asks first: deleting erases the message's text, its files
  and its edit history from the server for everyone. The message's place stays, as one grey
  line with its sender: **Message deleted**. Deleting does not recall anything: whoever already
  read the message, saved its files or copied it keeps what they have. A message can be
  [reported](#reporting-a-message) to those who moderate. A report has a copy of the text, and the
  files of a reported message may be kept for a while, at most 30 days after they were deleted.
  In HayChat only those who handle the report can open either.
- **Deleted by someone else.** Admins can delete any room message, and accounts with **Manage
  messages** other people's messages in their rooms (see [Deleting messages](#deleting-messages));
  nobody but the author can delete a direct message. The confirmation of **Delete message…** says
  that members will see **Removed by the server**. That is also what you see for any deletion
  your client cannot confirm the author made: HayChat cannot tell who removed a message, and a
  server could remove one by itself, so it never names anyone. Only a deletion signed by the
  author reads "Message deleted".
- **Old encrypted messages.** Messages encrypted before HayChat added quantum-resistant keys
  (see [Encryption keys](#encryption-keys)) can be deleted all at once by the server's operator,
  in rooms and in direct conversations, with their files. They then read **Removed by the
  server** too. Your client cannot bring them back.

## Reporting a Message

If someone sends you something the people who run the server should know about, right-click it
and pick **Report message…**. This works in every room and every direct conversation, encrypted or
not.

- **What you send.** That one message with its files, your name, and a **Reason** if you give one
  (up to 500 bytes). Nothing around the message is sent, so say in the reason what the message
  alone does not show.
- **Who gets it.** The server's admins. For a message in a room also that room's moderators:
  members whose role has **Manage messages** there and ranks above the person you report. That
  person is not told, and never sees the report, also when they are an admin or a moderator.
- **Encrypted messages.** A report hands over the key to this one message. From then on the server
  and everyone who handles reports can read it, and open its files. All other messages stay
  encrypted. The dialog says so before you send.
- **Edited messages.** A report is about one version. It starts with the one you see; **‹ Older**
  and **Newer ›** choose another. The files belong to the original, so choose that to report them.
- **It proves who wrote it.** The sender signed the message, and whoever reads the report checks
  that signature with their own copy of HayChat. Nobody can make up a message in someone else's
  name this way. That is also why a message your client could not verify cannot be reported.
- **Deleting does not undo it.** The report keeps its own copy of the text, so it stays readable
  when the sender deletes the message afterwards. Its files may be kept for a while too, if you
  reported the original and not only an edit, for those who handle the report and for nobody else.
  You cannot report a message that is already deleted; if it is deleted while the dialog is open,
  you still can, but its files are gone.
- **Afterwards** you see "Thank you. The report was filed. You are not told what becomes of it."
  You can report the same version again once your first report of it is closed. There is a limit
  of 10 reports in an hour and 50 open ones.

## Files

A message in a room or a direct conversation can carry up to four files, with or without text.
HayChat never runs a file someone sent and never hands one to another program: it saves it where
you choose, and you open it yourself. The one kind of file it shows is a picture, see
[Pictures](#pictures).

- **Attaching.** Click the paperclip at the left of the composer ("Attach files (or drop them
  on the window)") and pick one or more files, or drop files on the window. Each becomes a chip
  above the composer with its name, "N% of SIZE" and a progress bar while it uploads, and a
  remove button ("Remove from the message"). Removing a chip stops its upload; a finished file
  you remove is never sent and the server deletes it later.
- **Photos without their details.** PNG, JPEG, GIF and WebP pictures, whatever they are called,
  are sent without what is stored next to the picture: where and when it was taken, the camera
  and its serial number, comments, captions, edit history and embedded small previews. The chip
  then says "SIZE · details removed". The picture itself is not changed or compressed again, it
  stays the right way up, and your file on the disk stays as it is.
  - What stays: animation, transparency, the pixel density and the numbers of a colour profile,
    so colours look exactly as before. What such a profile says besides (the name of a screen,
    camera or program, serial numbers, dates, a copyright line) goes.
  - What the numbers can still tell: a screen or camera that somebody measured has a profile of
    its own, and some programs store the screen's in every screenshot. Pictures with the same
    numbers can then be recognized as coming from one device, though not from which. A standard
    profile, such as sRGB or Display P3, tells which kind of program or device wrote it, not
    which one. It can also be seen how many entries the profile had, in which order, and how
    long each was: the length of a screen's name, but not the name.
  - What also goes: a second picture or a short video that some phones store in the same file,
    and the brightness map that makes a photo shine on an HDR screen.
  - What this does not cover: other files are sent with everything in them, also HEIC, AVIF,
    TIFF and RAW photos, videos and PDFs. File names are sent as they are too, and nobody
    removes what can be seen in the picture.
  - A photo that is damaged or built in an unusual way is not sent until you decide. Its chip
    says "Not cleaned": **Attach as is** sends it with everything in it, × removes it.
  - To send photos with their details, turn off **Settings → Files → Remove location and camera
    details from photos**. It applies to the files you attach from then on, and to **Retry**.
- **When the paperclip is greyed out.** Its tooltip says why: you may not send messages or
  attach files in this room ("You cannot attach files in this room", the room's **Attach
  files** permission), the room is voice only, or the message already has four files ("A
  message can carry at most 4 files"). It is hidden while the server has attachments turned off
  or you are not connected.
- **Refused before uploading.** The server tells the client its limits when you sign in. A file
  larger than the server allows ("Attachment is too large"), one that does not fit your storage
  quota ("Attachment storage quota exceeded"), or one HayChat cannot read becomes a red chip with
  the reason, and nothing is uploaded. The server checks every limit again anyway.
- **Retry.** A red chip has a **Retry** button when another try can help: after a lost
  connection ("The connection was lost; try again"), a file that could not be read, or a server
  that was busy or out of space. It goes on where the upload stopped while HayChat still has it,
  and otherwise uploads the file again from the start, also when the file changed in the meantime
  ("The photo changed during the upload" on a photo that did so while it was being sent). There
  is no **Retry** for a file that is too large or over your quota, while you may not attach files
  in the room, or while you are not connected.
- **When your rights change.** If you lose the permission to attach files, or the room is made
  voice only, an upload that is still running stops ("The upload was stopped") and your files
  stay in the draft; the line under them says why they keep the message back ("You cannot attach
  files in this room; remove the files to send"). While you cannot write in the room at all, its
  files stay in view under the note that replaces the message box ("1 attached file waits here
  until you can send again"), and you can remove them there. Leaving a room or removing a server
  drops the files of its drafts.
- **Sending.** Enter (or the **Send** button at the right of the chips) sends the text and the
  files together; with files the text may be empty. Until every file is uploaded, Send is shut
  and says why under the chips: "Waiting for 1 upload to finish…" (or "Waiting for N uploads to
  finish…"), "Remove the file that could not be uploaded to send" ("Retry or remove the file…"
  when it can be tried again), "Details could not be removed from a photo: attach it as it is,
  or remove it", or, in a
  direct conversation whose **Send without encryption** switch changed after the upload, "A file
  was uploaded unencrypted; remove it and attach it again" (or "encrypted"). The chips go once
  the message is sent.
- **A message the server refuses.** If the server refuses a message you sent (say you lost the
  permission to attach files a moment before), only that message comes back: its text returns to
  the message box, in front of anything you typed since, its files return as chips, and the
  reason is shown. Other messages you sent are not affected. This also holds for messages
  without files. A chip that says "This file can no longer be sent; attach it again" has to be
  removed first. One that says "Could not be sent with the message" has **Retry**: the server
  deletes a file that waited too long for its message (a day, unless the server sets another
  time), and **Retry** uploads it again. The server does not say which file it was, so every file
  of that message comes back this way.
- **A message nobody knows about yet.** "The server does not know yet whether this message was
  stored" means that the server lost its database while it stored your message. Wait: the message
  then either appears in the conversation, or its text and files return to the message box with
  "This message was not stored; you can send it again". The same happens to a message you sent just
  before your connection ended: once the client is connected again it looks for the message in the
  conversation, and gives it back only if it is not there. If you close HayChat before that, the
  text is gone when it was not stored.
- **Encryption.** In encrypted rooms and encrypted direct conversations your client encrypts
  each file before it uploads it, and the file's key, name and type travel inside the encrypted
  message: the server stores only ciphertext, padded to a coarse size, and sees how many files a
  message has and who downloads them. **Send without encryption** in a direct conversation
  covers the files as well as the text. In other rooms the server can read the files, as it can
  read the text, but the sender's signature covers each file's contents, name and type, so
  nobody can swap one.
- **Encrypted direct messages being set up.** While HayChat fetches the other person's key
  ("Setting up encryption…") a message with files waits like one without: "Waiting to send:
  📎 NAME · TEXT" is shown above the message box, and it goes out, encrypted, as soon as the key
  is there. If it cannot, the text and the files are back in the draft and nothing was sent.
- **File cards.** A file in a message is a card with 📄, its name, "SIZE · type" and **Save…**. A
  message with only files shows only its cards. Right-click a card for **Save…**, **Copy file
  name** and, for admins, **Remove attachment…**. Pictures are shown instead
  ([Pictures](#pictures)), with the same menu.
- **Files from the keyboard.** Alt+Up goes to the newest file or picture of the conversation, and
  pressed again to the one before it; Alt+Down goes back to a newer one. A frame shows where you
  are, and the conversation scrolls there. Enter opens the [larger view](#pictures) of a picture,
  and for anything else does what the file's button does (**Save…**, **Cancel** or **Show
  picture**). Shift+F10 or the menu key opens its menu, and Esc leaves it. Any other key leaves it
  too and does what it always does, so you can go on typing.
- **Saving.** **Save…** opens your system's save dialog in your Downloads folder with the file's
  name, cleaned up so it is safe on every system: separators, control characters and
  `: * ? " < > |` become `_`, leading dots and trailing dots or spaces go, Windows device names
  (such as `CON` or `COM1`) get a `_` in front, and a name with nothing left is "attachment".
  While it downloads the card says "Saving… N%" with a bar and **Cancel**, then "Saved as NAME".
  That line (or the reason a save failed) goes once you have seen it and moved on to another
  conversation; a failure stays until it was in view for ten seconds.
  HayChat writes to `NAME.part` next to the file and renames it only after checking every byte
  against what the sender signed or sealed. A file of more than 4 MiB that you saved from an
  encrypted room or an encrypted direct message with an older version of HayChat may have extra
  zeros at its end: save it again.
- **Opening a saved file.** HayChat never opens it for you. On Windows it is marked as a file from
  the internet, as a browser marks a download. So Windows warns before it starts a program that it
  does not know, and Office opens a document in Protected View. The mark does not say which server
  or person the file came from. A drive that cannot keep it, such as a USB stick with FAT or exFAT
  and some network drives, gets the file without it. On Linux a saved file cannot be started as a
  program until you allow that yourself.
- **When saving fails.** "This attachment was changed on the server" means the bytes the server
  sent are not the ones the sender sent; nothing is kept. "Attachment unavailable" means the
  server has no such file for you (it answered "Attachment not found"), also when the file is
  gone from the server's disk, for example after a restore that brought back the database
  without the blob directory; the server then usually marks the file removed, and its card
  changes to "This file is no longer on the server". "Server storage error" means the server has
  the file but could not read it from its disk. "This message's
  attachments were changed on the server" replaces all of a message's cards when the server's
  list of an encrypted message's files is not the one inside it. Other failures (a lost
  connection, a folder you cannot write to) are shown on the card; click **Save…** again. On
  Windows "another program may have the file open, or you may not change it" means that the file you
  are saving over could not be replaced: close it there, or save under another name.
- **Removed files.** A file that was removed from the server keeps its card, which says why in
  place of **Save…**: "Attachment removed by an admin", "This file is no longer on the server"
  (the server lost it), "The message with this file was deleted", or only "Attachment removed"
  when the server's operator removed it or the reason is not known.
- **Who can download.** Whoever can read the message: the room's members (in a From join room,
  only files sent after they joined) and the two sides of a direct conversation. Admins get no
  way around that.

### Pictures

PNG, JPEG, GIF and WebP pictures are shown in the message, at most 460 × 320 points large and never
enlarged, with the name, the size and **Save…** below.

- **What loads by itself.** Pictures of up to 10 MB load as you scroll to them, two at a time.
  Your own do so in every conversation. Everything else waits with a button, **Show picture
  (SIZE)**:
  - larger pictures;
  - in a direct conversation, pictures from someone you have never written to. Write to them once
    and their pictures load from then on;
  - in a public room, as long as anyone can sign up on the server;
  - pictures of someone who sent three in the same conversation that made the program that reads
    pictures crash or hang, until you start HayChat again.
- **For one conversation.** Right-click a picture, the public room in the channel list or the
  direct conversation for **Always load pictures here** or **Stop loading pictures here**. The
  entry is there only where the choice makes a difference. It is about the pictures of others.
- **For all of them.** Turn off **Settings → General → Load pictures automatically**, and every
  picture waits for its button.
- **What the server learns.** Loading a picture is a download like **Save…**. So when pictures
  load by themselves, the server can tell that you are at the screen and which messages you look
  at, also older ones you scroll back to. In an encrypted room or conversation it cannot see the
  picture or its type, but it can guess that a file everyone fetches at once is one. The sender
  learns nothing. Nothing loads while the window is minimised or hidden.
- **Space for pictures.** A message says how large its pictures are, so the space is there before
  the picture is and nothing moves when it arrives or fails. For messages from older versions of
  HayChat it is 460 × 240 points, whatever the picture's shape.
- **The frame.** Every picture stands in a frame on a plate, so that a picture of a chat message
  cannot pass for one. Transparent parts are gray.
- **Larger.** Click a picture to see it over the whole window, as large as it is and the window
  allows. A click on a GIF pauses or plays it instead, so the larger view of a GIF opens with Enter
  (Alt+Up goes to it) or with **Show larger** in its menu; both work for every picture.
  - The bar at the top is HayChat's own. It says who sent the picture and what it is called, and
    has **Save…**. No picture reaches into it.
  - Left and Right, or **‹** and **›**, go to the other pictures of the conversation, as far as you
    have scrolled past them and they are still in memory. Each press goes one further; holding the
    key does nothing.
  - Of all GIFs only the one you look at plays. Space, a click on it or the button in the bar stops
    it and lets it go on. It stands still for up to about two seconds when you open or close the
    view or change the window's size, because its flashes are counted anew. As it is larger here,
    one that plays in the chat can stop here as a flashing one. Then it stands still in the chat
    too, until you play it.
  - Esc, **Close** or a click beside the picture closes the view. In the first half second a click
    beside it does nothing, so that a double click does not close it again. It closes by itself when
    the picture is removed or its message deleted.
  - Messages that arrive while the view is open stay unread until you close it.
  - Until the picture is there with all its detail, you see the chat's, which is less sharp. "This
    picture could not be shown sharper" means that it stays at that; **Save…** still works.
- **GIFs play** while at least half of them is in view and you work in HayChat's window: not in the
  background, and not while a menu or a dialog is open. At most four play at once, the lowest ones.
  - **Click a GIF** to stop it, and click again to let it go on. **Pause GIF** and **Play GIF** are
    in its menu too, so the keyboard has them (Shift+F10). A GIF that stands still says **Play GIF**
    in a corner. HayChat keeps your choice until you start it again, or until the GIF has been out
    of view for long.
  - A GIF that has stood still for more than ten seconds, because it was out of view, you worked in
    another window or you stopped it, begins again from its first picture. It holds that one for a
    second, because its flashes are counted anew.
  - **To let none play by itself,** turn off **Settings → General → Play GIFs**. If your desktop is
    set to reduce motion, it is off until you turn it on: on Linux that is "Reduce motion" or
    "Animations" in the desktop's accessibility settings, on Windows "Animation effects". HayChat
    looks when it starts, and no GIF plays by itself until it knows. What you choose here stays,
    whatever the desktop is set to later.
  - **Flashing pictures** can cause seizures. A GIF that would flash more than three times within a
    second, on a part of the screen large enough to matter, stops before the fourth flash. **Play
    flashing GIF** then means that HayChat stopped this one because it flashes, and that a click
    plays it anyway, flashes and all. Until you start HayChat again, the same GIF does not start by
    itself any more, in no message. Flashes of several GIFs count together. Something large that
    blinks may stop from two flashes a second on. Fast movement with strong edges counts as flashing
    too: text that scrolls, hard shaking, fast sport, or a film with many cuts in a second. So does
    the rare GIF that is too hard to check.
    This is no medical guarantee, and small, weak patterns can be missed, above all on a display
    with a scale of 200 % or more. If flashing can harm you, turn **Play GIFs** off.
  - GIFs that take much work play slower, so that HayChat and your computer do not. One over 4
    megapixels shows its first picture, and so does every WebP that would move.
- **When there is no picture.** Its place says why, and **Save…** still works:
  - "This picture is too large to show": files over 32 MB, JPEG and most WebP pictures over
    25 megapixels, and others over 16 (over 9 with more than 8 bits for each colour);
  - "This picture could not be shown": it is damaged, or no picture at all;
  - "WebP pictures need libwebp": on Linux, install your distribution's `libwebp` package and start
    HayChat again. On Windows it is part of HayChat, but not of a client built with `build.ps1`;
  - "This attachment was changed on the server" and the other reasons a file cannot be saved, see
    above. When another try can help, the menu has **Show picture**.
- **How pictures are read.** A picture is a file someone else made, and reading such files is where
  programs have often been broken into. So HayChat reads each one in a program of its own,
  `haychat-picture-decoder`, that can do nothing but take the file and give back the pixels: it can
  open no files, reach no network and start nothing. If it cannot be locked down like that on your
  computer, or is missing, HayChat shows file cards, and Settings → General says why. On Windows,
  pictures need version 22H2 or newer of Windows 10 or 11, with the updates since September 2023
  (build 19045.3448 of Windows 10; `winver` shows yours). Without them there are file cards, and
  the settings tell you to install Windows' updates or a newer version. For older versions, such as
  Windows 10 LTSC 2019 and 2021, the updates are not known to help: they need the newer version.
- **What is kept.** Pictures are only in memory, up to 64 MB of files and as much of what is on
  screen, up to 33 MB more while you look at one larger, and never on your disk. After a restart
  they load again.

## Voice

Every room carries voice unless an admin made it text-only, and the client is in at most one
room's voice at a time. It sends the microphone encoded with Opus and plays every other
participant. **Mute** stops sending at once, **Deafen** stops playback at once, and after a
reconnect the client joins the same room's voice again by itself.

An account has one voice session: joining voice on a second device moves you there, and the
first device leaves voice with "joined voice on another device". The automatic re-join after a
reconnect never moves voice away from another device: while another device of yours is in voice
it is refused with "voice is active on another device", and that device stays in voice.

Voice needs libopus (see [Client Dependencies](development.md#client-dependencies)); without it,
or without a working audio device, voice reports why and chat keeps working. HayChat cancels
the echo of what it plays when WebRTC audio processing is available (see
[Echo cancellation](#echo-cancellation)), and removes background noise (see
[Noise suppression](#noise-suppression)); headphones still sound best.

- **Room header:** **Join voice**, or **Leave voice** while in (or joining, or re-joining) that
  room's voice. A text-only room has no **Join voice**.
- **Channel list:** a room with anyone in its voice shows a speaker and a count, and lists the
  participants under it, also for rooms you are not in. Each user is listed once; a dot ringed
  green means they are speaking (known for the room you are in), and "muted" or "deafened"
  follows the name.
- **Voice bar** (bottom of the sidebar): "Voice connected: #room on Server" with your own speaking
  dot, an input level meter, and **Mute**, **Deafen** and **Leave**; "Joining voice…" and "Rejoining
  voice…" while on the way; the error ("Voice unavailable: libopus not found", "Speakers not
  available: …", or the server's refusal) with **Dismiss** when voice failed. You can join without a
  microphone, to listen: the bar says why there is none, and on Windows where to allow it when
  Windows keeps it from programs. The others see you as "muted", and you cannot unmute until there
  is one. **Unmute** looks for one again, for example after you closed another program that was
  using it. The first microphone that comes then, also the one you always use or chose in Settings →
  Voice, is taken muted, and the bar names it until you press **Unmute**. When your only microphone
  goes away while you are in voice, you stay in the room and hear the others; the bar says that they
  do not hear you. When it is back, it is used as before, muted or not, and so is the one you chose
  in Settings → Voice. Any other microphone that you plug in then is taken muted: the bar says
  "Microphone found: Webcam C920. You are muted." until you press **Unmute**. If your own microphone
  comes back first, that note goes, but you stay muted until you press **Unmute**. The same goes for
  another microphone after a reconnect, and for one that you plug in in place of the only one,
  however quickly. **System default** follows your system to another microphone without muting you
  when that one was connected already, for example the laptop's own when you unplug a headset, or
  when you plug it in beside the one you have. On Linux with PipeWire HayChat takes about half a
  second for any such change, and up to three seconds while devices keep coming and going. If you
  want to be heard with one microphone only, choose it by name in Settings → Voice: when it goes,
  any other is taken muted. On Windows HayChat does nothing else while you move or resize its
  window: a microphone that you plug in meanwhile is not heard until you let go. HayChat tells
  microphones apart by their names, so two with the same name count as the same one. While you have
  no microphone the others see you as "muted".
- **Per-user volume and mute:** Server settings → Voice, or a voice participant's right-click
  menu. Only you hear the change.
- **Echo and noise on Linux:** PipeWire can cancel echo and suppress background noise before
  HayChat hears your microphone instead; see [Voice on Linux](voice-linux-audio.md). Use one
  echo canceller, HayChat's or PipeWire's, not both.

### Encrypted voice

Voice in an encrypted room (🔒 before its name) is end-to-end encrypted: the server relays it
but cannot listen. The voice bar shows "🔒 Voice is end-to-end encrypted" there. Voice in an
unencrypted room is not: the server can hear it as it relays it.

- **Joining** needs the room's verified member list and a valid encryption key on this profile.
  Until then **Join voice** reports why: "Setting up encryption…" (the member list is still
  loading; try again in a moment), "This profile has no valid encryption key", or "This room's
  member list was changed on the server".
- **Who can listen.** Your client hands its voice key only to the members the room's verified
  member list names, and makes a new one whenever someone is added or removed, every 30
  minutes, and when you change audio device. Someone removed from the room is taken out of its
  voice and gets no key for anything said after the change.
- **Waiting for a key.** A participant whose key has not reached you yet shows "no key" after
  their name and **Waiting for <name>'s voice key** when you hover it; your client asks for it
  after two seconds. You hear them as soon as it arrives.
- **Keep your clock synchronised.** A voice key carries the time it was made, and clients
  refuse keys made more than an hour ago or more than five minutes in the future, so a
  recording cannot be played back later as live audio. If your computer's clock is off by more
  than about half an hour, others cannot hear you in encrypted rooms (and you may not hear
  them); a participant whose key was refused for its time shows "clock" and **Clock out of
  sync**. Turn on automatic time synchronisation in your operating system.
- **What stays visible.** The server still sees who is in voice, who talks and when, and for
  how long. Encrypted rooms pad every voice packet to the same size, so the size of the
  voice packets does not give away what is said. This uses somewhat more bandwidth while you
  talk.

### Settings → Voice

- Input and output device lists ("System default" first; a chosen device that is unplugged stays
  listed as "(not connected)", and the default takes its place meanwhile, a microphone muted).
  When the voice bar, which this screen covers, says something about your microphone ("Microphone
  found: …", "Microphone not available: …"), the same note is under **Input device**.
- **No microphone (listen only)**, the last input device: HayChat opens no microphone at all, also
  none that you plug in, and does not watch the push-to-talk key. In voice you hear the others,
  they see you as "muted", and you cannot unmute. When you choose a microphone again while you are
  in voice, it is taken muted until you press **Unmute**.
- Voice activity or push-to-talk, and the push-to-talk key (click it, press a key; Esc cancels).
- **Noise suppression** and **Echo cancellation** on or off (see below). While echo
  cancellation is unavailable or off, a note at the top of the section says to use headphones.
- The voice activity threshold over a live input level meter, input gain, output volume, and the
  Opus bitrate.
- **Test microphone** runs a loopback (microphone → Opus → your own speakers) while the section
  is open and you are not in voice.

Every change applies at once: levels, mode and bitrate to the running voice session in place, a
new device by reopening the audio devices while the session stays joined (listeners do not drop
what follows). Devices are listed only while the section is open, and refreshed on hotplug; a
session on a named device that is unplugged reopens on the system default, a microphone muted
until you press **Unmute**, and returns to the named device when it is plugged back in.

### Noise suppression

**Noise suppression** (Settings → Voice, `voice_noise_suppression`, on by default) removes
steady background noise such as fans, hum and traffic from your microphone before it is
encoded, mostly between words. RNNoise 0.2 does it, except while
[Echo cancellation](#echo-cancellation) runs: then WebRTC's noise suppressor does it, right
after the echo canceller, because RNNoise behind an echo canceller takes speech away when you
and the others talk at once. Never both: two suppressors in a row take speech away. Turning
echo cancellation on or off (for example for a headset) switches between them at once.
Without RNNoise installed, WebRTC's suppressor does it in every case.
In voice activity mode RNNoise also says whether a frame is speech (with WebRTC's suppressor it
only listens), and only speech that is louder than the threshold opens the microphone, so loud
noise that is not speech does not. The level meter and **Test microphone** show the signal
after noise suppression. RNNoise adds 10 ms of delay and costs about 0.6 % of one CPU core;
WebRTC's suppressor adds none, and removes less noise than RNNoise (about 18 dB of steady
noise, against RNNoise's 60 dB or more), which the speech gate makes up for between words. Both
are made for speech: WebRTC's suppressor takes a steady sound such as a held note for noise and
makes it much quieter, so turn noise suppression off to play music to the others. Noise
suppression changes nothing in what is sent over the network: it works the same in encrypted
and unencrypted rooms, and listeners need nothing.

- RNNoise 0.2 removes loud typing less well than older versions did; key clicks can still get
  through.
- RNNoise is loaded when it is needed: `librnnoise.so.0` from the distribution on Linux (the
  `rnnoise` package on Fedora and Arch, `librnnoise0` on Debian testing), `rnnoise.dll` next to
  `haychat-client.exe` on Windows (the release zip has it). Without it voice works, the toggle
  reads **Noise suppression: unavailable**, and the note under it says why; the threshold alone
  then decides when you are speaking.

### Echo cancellation

**Echo cancellation** (Settings → Voice, `voice_echo_cancellation`, on by default) removes the
voices HayChat plays from your microphone, so with speakers the others do not hear themselves.
It is WebRTC's echo canceller (AEC3, from webrtc-audio-processing 2), the one web browsers use
for calls. It compares your microphone with what HayChat plays and finds the delay between them
itself, so it works with any speakers and microphone and keeps up when the delay changes; it
needs a few seconds after you join to settle. While it runs, WebRTC's noise suppressor does the
noise suppression too (see above). It adds no delay and costs about 0.5 % of one CPU core
(about 100 µs per 20 ms; 200 µs with noise suppression). Nothing on the network changes.

- It only removes what HayChat itself plays. Music or a video from another app still reaches
  your microphone; headphones avoid all of it.
- With headphones you do not need it: turn it off to save the CPU.
- Use one echo canceller. If you set up PipeWire's echo cancellation on Linux
  ([Voice on Linux](voice-linux-audio.md)), turn HayChat's off.
- On Windows, while echo cancellation or noise suppression is on, HayChat asks Windows for the
  microphone's raw signal, so Windows' own processing (noise suppression, a laptop's
  microphone array) does not run underneath HayChat's. That also applies to the speakers, and
  a laptop's built-in microphones can sound quieter: raise **Input gain** if they do. Turning
  both off gives Windows its processing back (the audio devices reopen; you stay in voice).
- It is loaded when it is needed: on Linux `libhaychat-webrtc-apm.so` next to `haychat-client`
  (the release archive has it) with the distribution's webrtc-audio-processing 2.x (the
  `webrtc-audio-processing` package on Fedora and Arch; Debian 13 and Ubuntu ship only
  version 1.3, which HayChat cannot use), and `haychat-webrtc-apm.dll` next to
  `haychat-client.exe` on Windows (the release zip has it). Without it voice works, the toggle
  reads **Echo cancellation: unavailable**, and the note under it says why.

### Push-to-talk

Push-to-talk reads the key from the HayChat window while it has focus, and, with **In other
windows too** on (the default, `voice_ptt_global`), while another window has focus as well. A key
that types (a letter, digit, punctuation, Space, Enter, Tab, Backspace, Delete or Esc) is ignored
while a HayChat text field has keyboard focus, so it types there instead of opening the
microphone. In other windows it does open the microphone while you type, so modifiers such as
the default Left Ctrl, and F-keys, suit push-to-talk best.

In other windows, push-to-talk works per platform (`client/hotkey`). The key is followed only
while you are in voice (or joining it) or testing the microphone; nothing is read or set up
before that.

- **Windows:** `GetAsyncKeyState` reads the one configured key; no keyboard hook is installed.
- **Linux on X11:** `XQueryKeymap` reads the one configured key (libX11 is loaded at runtime).
- **Linux on Wayland:** the desktop's GlobalShortcuts portal (KDE Plasma, GNOME 48 and later,
  Hyprland), over libdbus-1 loaded at runtime. The desktop owns the shortcut: the first time you
  use push-to-talk in voice it asks you to confirm the key HayChat proposes (a modifier alone,
  such as Left Ctrl, is not proposed, so you choose one), and Settings → Voice shows the shortcut
  it assigned, with **Change shortcut** where the portal supports it. Inside the window the
  configured key works as well.
- Where none of these is available (a Wayland desktop without the portal, or an unmapped key),
  Settings → Voice says why, and push-to-talk works while the window has focus. It also says when
  a desktop has not answered yet, and push-to-talk works in other windows as soon as it does.

## Video and Screen Sharing

Anyone in a room's voice can turn on their camera, share a screen (or, on Wayland, a window),
or both, and everyone else in that voice sees it. Video needs you to be in the room's voice (you
may join muted), and it ends when you leave voice. The server relays video without decoding it;
in an encrypted room (🔒) video is end-to-end encrypted like the room's voice.

- **Voice bar:** **Camera** and **Screen** under Mute, Deafen and Leave. They read
  **Camera on** and **Sharing** while your stream runs, and **Camera…** or **Screen…** while
  it starts; click again to stop. A greyed button says why when you hover it: you are not in
  voice, the server turned that kind off, the room does not let you share it (the **Share
  camera** and **Share screen** room permissions), or the video library is missing. Why a stream
  failed or ended ("Camera video is turned off on this server", "The camera was disconnected",
  …) is shown under the buttons until your next start. While you share a screen there is also
  **Sound**, see [The sound of a shared screen](#the-sound-of-a-shared-screen).
- **"Your screen has too much detail to be shared at this size":** nobody can see your screen at
  the moment, because its pictures stay too large to send. HayChat first makes a very detailed
  screen, such as small text at 4K, coarser until it fits, so this should be rare. Choose a lower
  resolution in Settings → Video; the message goes away as soon as a picture gets through.
- **A blurred start** of a large, detailed screen is normal, also when all of it changes at once:
  it sharpens within a few seconds. A Windows screen on which nothing moves takes longer, about ten
  seconds, because HayChat sends it only twice a second.
- **Choosing a screen:** on Wayland, **Screen** opens your desktop's own dialog, where you
  pick a monitor or a window; cancelling it shares nothing. On X11 and Windows HayChat lists your
  monitors and shares the one you click. The desktop may remember your choice for the next share on
  this server.
- **The call area:** while you are in a room's voice and anyone shares video there (you
  included), the top of that room becomes the call area: all of it in a voice-only room, a
  little over half of it above the messages otherwise. Without video the room looks as it
  always does. Each stream is a tile with the person's name, "muted" or "deafened", and a green
  ring while they speak; your own camera and screen appear last ("You", "Your screen").
- **Cameras play at once; screens wait for you.** A screen share shows a **Watch** button
  instead of the picture, and nothing of it is sent to you before you click it; watching focuses
  it. With **Show cameras automatically** off (Settings → Video), a camera tile shows **Show
  video** the same way.
- **Grid and focus:** tiles share the call area as a grid. Click a tile (or **Focus** in its
  menu) to show it large with the others in a row under it; click it again, press Esc, or
  choose **Back to grid** to return.
- **Tile menu** (right-click): **Focus** or **Back to grid**, **Watch** or **Stop watching** for a
  screen, and for others **Mute for me** and their volume, as on their voice row, with the same for
  the sound of their screen where it has any. Whoever may kick
  people also gets **Stop video…** (see [Stopping someone's video](#stopping-someones-video)).
- **Looking away:** while the window shows another room, a direct conversation or a settings
  screen, one stream of the call goes on in a small picture over it, and your client asks the
  server to stop sending you the others. They come back when you return; voice keeps playing.
  - It shows the stream you had focused; without one, the newest screen you watch; without one, the
    camera of whoever speaks, which changes at most every four seconds. It never shows your own
    camera or screen, or a screen you did not click **Watch** on.
  - Click it to go back to the call. Drag it to another corner if it covers something.
  - **×** hides it until you have been back in the call's room or join a call again. **Settings →
    Video → Show a small picture of the call** turns it off for good; then all video pauses while
    you look away.
- **Minimized window:** after two seconds in which nobody can see the window, all video pauses,
  also in the call's room, and it is back when the window is. Voice, your camera and your screen go
  on. A window that is only covered by others counts where the desktop says so, as some do on
  Wayland; on X11 and Windows it does not.
- **Less for small pictures:** a small tile is sent fewer frames than a large one.
- **What the server sees:** who shares, when, the size and frame rate of each stream and the
  size of every frame, also in encrypted rooms; not the pictures there.

### The sound of a shared screen

A film, a game or a song is better with its sound. You can share the sound of your computer with
your screen.

**When you share your screen**

- Click **Sound** in the voice bar. It is there as long as you share your screen. **Sound on**, in
  green, means that your sound goes out now. Click it again to turn it off. Your screen stays shared.
- **Know what the others hear.** Everybody who watches your screen hears everything that your
  computer plays: the film, but also a notification, or a call in another program. Only the voices
  from HayChat are left out. HayChat tells you this before the first time, and sends nothing until
  you click **Share sound**.
- HayChat remembers what you chose. If you shared sound the last time, your next screen has sound
  again. Where HayChat asks which screen to share, the box **Share sound** is there too. Where your
  desktop asks instead (Wayland), a note says "The sound of this computer is shared too." for a few
  seconds, with **Turn off**.
- You can also choose before you share: right-click **Screen** and use the box **Share sound**.
- The speaker sign 🔊 on your own tile says that the others can hear your sound.
- Others can hear four screens at once. When more people than that share sound, a line above
  **Sound** says that some may not hear yours.

**When you watch someone's screen**

- Sound starts when you click **Watch**, if the screen has any. You need to do nothing else.
- 🔊 on the tile means that the screen has sound. Click it to turn the sound off for you (🔇), and
  again to turn it on. You can do that before you click **Watch**, too. HayChat remembers it for this
  person.
- **Too loud, or too quiet?** Right-click the tile, or the person's name below the room, and move
  **Screen volume**. It changes only the sound of their screen. Their voice has a volume of its own
  above it, and **Mute for me** turns off the voice only.
- In the list of people in the call, 🔊 marks who shares a screen with sound.
- You hear at most four screens at once. On a fifth, 🔇 tells you so: stop watching one of the others.
- **Deafen** turns off all sound, also that of screens.

**If somebody hears an echo**

If the others hear the film twice, it comes out of somebody's speakers into their microphone, most
often yours. Turn the speakers down or use headphones. That always helps. Keep **Echo cancellation**
on in Settings → Voice.

**If "Sound" is grey**

Rest the pointer on it. It says why:

- **The computer is too old for it.** On Linux, HayChat needs PipeWire, which newer versions of
  Linux have. On Windows it needs Windows 11, or Windows 10 with the update 22H2. Your screen can
  still be shared, only without sound.
- **HayChat is open twice** on your computer (on Windows). Close the other one, because the others
  would hear its voices.
- **It is turned off on this server.** Ask the admin; see [Video limits](#video-limits).
- **"HayChat cannot share the sound of this computer yet":** this version cannot do it on your
  computer. You still hear the screens of others.

If you chose to share sound before, a note says "Your screen is shared without sound." each time you
share your screen there. To end that, right-click **Screen** before you share, and clear the box
**Share sound**.

If the sound stops by itself, HayChat says so under the buttons and your screen stays shared. Click
**Sound** to try again. When your connection breaks for a moment, the sound comes back with your
screen.

In an encrypted room (🔒) the sound is encrypted like the voices. The server sees that you share
sound, and when.

### Stopping someone's video

Admins, and accounts with **Kick people** for those who rank below them, can end somebody's camera
and screen share without removing them: right-click a tile of theirs and choose **Stop video…**. The
entry is greyed out, and says why, on your own tile, on an admin's and on that of somebody who does
not rank below you.

- A confirmation opens in Server settings, where you can write a reason. The person reads it.
- Both their camera and their screen end, and they can share neither for **10 minutes**, in any room
  and from any of their computers. They stay in voice and can write. You cannot take this back early;
  stopping them again starts the 10 minutes again.
- Under their voice buttons the person reads "A moderator stopped your video. You can share again in
  10 minutes." with your reason, not who it was. When they try earlier, they read it again, with the
  minutes that are left.
- Admins find it in the [Moderation Log](#moderation-log).
- A restart of the server ends the 10 minutes.

### Settings → Video

- **Camera:** the camera to use ("System default" first) and **Show preview**, a live picture of
  it that runs only while the section is open (while your camera is on in voice, the section
  shows what others see instead). **Camera resolution** (360p, 480p, 720p) and **Camera frame
  rate** (15 or 30 fps).
- **Screen sharing resolution** (720p, 1080p or Native) and **frame rate** (5, 15 or 30 fps).
- **Show cameras automatically** (on by default).
- **Show a small picture of the call** while you look at something else (on by default).
- Changes apply the next time you turn your camera on or share your screen. The server's limits
  always win.

## Encryption Keys

Direct messages are end-to-end encrypted whenever both people can receive encrypted messages
(see [Encrypted direct messages](#encrypted-direct-messages)), and so is everything in an
encrypted room (🔒); other rooms are not, and the server can read them (see
[protocol.md](protocol.md)). This section is about the keys that make that work: each profile's
encryption key and the way you check other people's keys, so encrypted messages reach only the
people you mean.

- **Protection against future quantum computers.** Since this version, HayChat locks each
  message's key twice, with two different kinds of key, and both would have to be broken to
  read it. One of them is designed to resist the quantum computers that may exist in the
  future, so someone who records your encrypted messages today, or copies the server's
  database, cannot read them later with one. The connection to the server is protected the
  same way. What is not covered: messages encrypted before the update keep only the older
  protection (the server's operator may decide to delete them for that reason, and you then
  see **Removed by the server** where they were), and the signatures that prove who sent a message (and the safety numbers) are
  not quantum-resistant yet. You do nothing for any of this.

- **Your key.** The client makes an encryption key on first start, keeps it in `config.json`
  next to your identity key, and gives it to every server you sign in to. You do nothing.
- **Other people's keys.** The first time the client sees someone's key on a server (for
  example when you open a conversation or their **Verify encryption…**), it remembers it
  ("pins" it) in that server's [key store](client-configuration.md#key-store). The Members and
  Direct Messages rows show what the client knows: **unverified** (pinned, not compared yet),
  **verified**, **key changed**, or **key problem** (the server sent no key or a bad one for
  someone it had one for). Hover a row for the full sentence.
- **Verify encryption….** Right-click someone in Members or Direct Messages and pick **Verify
  encryption…**. The dialog shows a safety number of 60 digits. Compare it with the number the
  other person sees for you, in person or over a call you trust: it is the same on both sides,
  and on every server where you both have an account. If it matches, click **Mark as verified**.
  If it does not, do not mark it: someone in between is showing you a different key. If you have
  [several computers](#your-computers), the mark appears on the others too, and the dialog there
  says on which one you compared the numbers.
- **"<name>'s key changed".** Accounts never change keys, so a different key means the server
  (or whoever controls it) may be trying to read your messages, or its database was replaced.
  The conversation shows a warning with **Verify** and **Trust the new key**, and encrypted
  messages to that person will be blocked until you choose. Verify first: ask them, and compare
  the new safety number. **Trust the new key** pins it without comparing.
- **A new encryption key is nothing you have to act on.** Each of somebody's computers has one of
  its own, and makes a new one when they remove another computer, or when its `config.json` lost it.
  The account's identity key signs the list of the computers, and that is the key whose safety
  number you compared. So the client takes the new encryption key without a word, and the person
  stays marked as verified.
- **"<name> added a device." and "<name> removed a device."** These grey lines stand in the
  conversation at the time when it happened. You have nothing to do. The dialog **Verify
  encryption…** says how many devices the person has and since when. The server cannot make one up:
  their account's key signs the list. If you want to be sure, ask them whether it was them.
- **"<name> added a device, dated 2026-03-03."** The device has an older date, but your computer knew
  this person after that day, and did not know of the device. So the line stands where your computer
  heard of it, and **Verify encryption…** has both days: "since 2026-03-03 (known here since
  2026-12-31)". A clock that was wrong, theirs or yours, is enough for that, and so is a server that
  told your computer late. It can also be somebody who has the key of their account and does not want
  the new device to be noticed. If you did not expect it, ask them, but not in a message: call them, or
  ask when you meet.
- **"A device with a new key took the place of <name>'s first one. That happens when somebody sets a
  passphrase for their account."** Mostly that is all: with [a passphrase](#the-accounts-passphrase) the
  first computer gets a key of its own, and it is still the same computer. You have nothing to do, and the
  numbers that you compared are the same. But somebody who has the key of their account can put a
  computer of their own there, and your HayChat cannot tell the two apart. If you want to be sure, ask
  them whether they have set a passphrase, with a call or when you meet. **Verify encryption…** has the
  day: "since 2026-05-12 (with a new key since 2027-01-02)". For contacts whose HayChat did that before
  you updated to a version with this line, only the dialog says it.
- **"This computer was set up from a backup of …"** in a conversation: a computer that starts from a
  [key backup](#backing-up-your-keys) knows your contacts' computers as of the day of the file. The
  line goes with the next message from that person, or when one of your other computers knows more.
- **"Waiting for <name>'s device list. Your messages wait until it is here."** Everybody's account
  has a list of its computers, which the account's key signs. If a server mentions a newer list but
  has not sent it, the client does not encrypt to that person until it has the list, because it
  could say that a computer was removed. Your messages stay in the conversation and go out by
  themselves. If the note stays, the server is keeping the list back: ask its admin.
- **Losing `config.json`.** Your keys exist only in your `config.json` and in the backups you
  make. Without either you get a new identity, which every server treats as a new account, and
  you will not be able to read your encrypted messages again: not the ones you received, and not
  the ones you sent. So [make a backup](#backing-up-your-keys). Losing only a key store file
  means each person is pinned again on first contact; your encrypted messages open again from
  the server's copies, because they are sealed to the key in `config.json`.
- **A damaged `config.json`.** HayChat never replaces one it cannot read. It does not start, says
  what is wrong and where, and leaves the file as it is, so that your keys are still in it. Correct
  the file, put a copy of it back, or move it away and restore a key backup (see
  [A config that cannot be read](client-configuration.md#a-config-that-cannot-be-read)).
- **"This profile was used by a newer HayChat."** An older HayChat does not start on a
  `config.json` that a newer one has changed in a way the older one would damage. Nothing is lost:
  start the newer HayChat, or update the older one.

### Backing Up Your Keys

Your account *is* the keys on your computers. If the only computer you
have fails and there is no backup, nobody can give the account back, not even the server's admins.
Settings → **Keys** writes them to a file you can keep elsewhere, and puts such a file back. With
such a file you also [add another computer](#your-computers).

- **Make a backup.** Settings → Keys → **Back up your keys**: type the
  [passphrase of your account](#the-accounts-passphrase), click **Export…** and choose where the
  file goes (`haychat-keys-DATE.hckeys`). An account that has no passphrase yet gets one with its
  first backup: type it twice. It opens this file and every later one. Nobody can reset
  it: a backup whose passphrase is lost is useless. Keep the
  file away from this computer (a USB stick, another machine), and the passphrase somewhere
  else. Whoever has both has your account. If HayChat or the computer stops in the middle of an
  export, a file called `haychat-….tmp` can stay in that folder. It is an unfinished backup, sealed
  with the same passphrase, and you can delete it.
- **What is in it.** Your identity and encryption keys, your display names, your list of
  servers with each server's key, and for every server the people whose keys you pinned, whom
  you verified, which conversations are encrypted, and the state of your encrypted rooms' member
  lists. Also the [messages kept on this device](#messages-kept-on-this-device), unless you untick
  **Include my messages**, which shows how large they are. They make the file larger, and on a new
  computer you have them without asking the servers. Not in it: files that were sent with messages,
  which stay on the servers, and voice, video or volume settings, which go in a
  [settings file](#exporting-and-importing-settings).
- **Messages in a backup stay as they were that day.** If somebody deletes a message later, it is
  still in the backup file. Whoever has the file and its passphrase can read it.
- **When to make a new one.** Your account's key does not change, so an old backup still gives you
  your account and your old messages back. Make a new one after you joined a server or verified
  someone, so a restore knows them too, and now and then for the messages.
- **Restore only a backup you made yourself.** Whoever made the file holds the same keys. If
  someone gives you "their" backup, or one they made for you, they can sign in as that account,
  read what is sent to it and write in its name, and the file decides which servers HayChat
  connects to.
- **Restore on a new computer.** On the first-run screen click **Restore from a key backup…**,
  choose the file, type its passphrase and click **Restore…**. HayChat shows whose account the
  backup holds and the address of every server it will connect to; nothing has changed yet. It says
  how old the file is when that is more than a day, because messages from the days since can be
  missing. Then it names the computer that the file was made on, and asks **Is the computer this backup
  came from still in use?**
  - **Yes, keep both:** you have one computer more.
  - **No, it is gone:** the old one is removed from your account, as soon as everything that was
    sent to it is here. If that needs [your account's passphrase](#the-accounts-passphrase) by then,
    HayChat says that the old computer is still on your account, until you have typed it. The page
    asks whether it was [lost or stolen](#my-computer-was-lost-or-stolen). If it was, it is removed at
    once, without waiting for what was sent to it.

  If the servers and the account are yours, tick **I made this backup myself** and click **Restore
  the backup**. This computer becomes a [device of your account](#your-computers) with keys of its
  own. You are signed in to the same servers, the people you verified are still verified, and your
  contacts see a grey line. If you have other computers, this one first asks them for news of your
  contacts, and your encrypted messages go out within a minute. The backup's messages are there too. Pictures in direct
  messages wait for a click until you have written to that person from this computer. While HayChat
  writes the messages, stay on the page: the account changes only when they are written. If you
  leave the page or close Settings before, nothing is restored and nothing has changed.
- **Restore over an account.** Settings → Keys → **Restore a backup** replaces the account this
  copy of HayChat has now. The same page then first shows which accounts are lost that way, with
  their servers, and offers **Export the current keys first**. **Replace the account** works only
  once you ticked **I accept that these accounts are lost**. If the backup is of the same account,
  and this computer is one of the account's, there is nothing to restore, and only the messages can
  be added. If it was removed from the account, no account is lost, and the page asks about the other
  computer as above. Your names and your servers are the backup's again, and servers you added since
  are forgotten (tick **I accept that newer names and servers are forgotten**, then **Restore the
  backup**). What this computer has learned about other people and about rooms since
  the backup stays, so that no server can use the restore to go back to an earlier state: your
  contacts with the keys they have now, those you verified here as verified, which conversations
  are encrypted, and how far the member list of each encrypted room goes. If you accepted a
  contact's new key after the backup, the new one stays, and a mark "verified" that the backup has
  for the old one does not come back: compare safety numbers again. A question about a changed key
  that you have not answered yet is asked again. If this computer and the backup know two
  different member lists for one encrypted room, neither can be trusted: the room then says "This
  room's member list was changed on the server" and stays closed on this computer.
  The [messages kept on this device](#messages-kept-on-this-device) belong to the account: when the
  backup is of the same one they stay, and the backup's are added to them. With a replaced account
  they are deleted, which the page says.
- **Only add the messages.** If the backup is of the account you are signed in with, the page also
  offers **Only add the messages this computer lacks**. Your keys, your servers and the contacts you
  have stay as they are here. People this computer has not met yet are looked up on the server, as
  when you meet them in a conversation: they become contacts that you have not verified. Use it to
  bring messages from another computer with the same account, or to get back what you deleted under
  Settings → Storage. HayChat checks each message as if a server had sent it: against the contacts
  and the member lists of rooms this computer knows. It leaves out what it cannot check, what was
  deleted here, and rooms you are not in any more, and says how much that was, at the top of the
  page. If you were not looking, it is there the next time you open Settings → Keys. So be
  connected to the servers first. **Stop** keeps what was added until then, and doing it again goes
  on from there. As always, you see a message in its conversation when the server lists it.
- **An old backup is safe to use.** On another computer, or in place of another account, encrypted
  rooms catch up with the server from the point the backup knows, and people you met since are
  pinned on first contact again. Over the same account HayChat goes on from what this computer
  knows. The computer always gets new keys of its own; the ones in the file only open what was sent
  before. If you removed a computer after the file was made, the others got new keys then, and
  messages from in between do not open with the file.
- **"The passphrase is wrong, or the backup file is damaged."** The two cannot be told apart.
  Check the keyboard layout and Caps Lock, then try another copy of the file. Nothing changed:
  your current account and settings are as they were.
- **"One more passphrase."** The file is open, but your account's key in it is locked with another
  one: the one that your account had then. Files that HayChat makes now have one for both.
- **An older backup keeps its own passphrase.** When you change the passphrase of your account, the
  files that you made before still open with the old one, and with them your account. Settings →
  Devices → **Old files…** lists the ones this computer wrote. Make a new one, and delete them.
- **"A part of these messages is damaged."** The keys in the backup are fine, and every message that
  can be read is used.
- **"The backup file has changed since it was checked, and less of it can be read now."** HayChat
  reads the messages twice: once before it asks you, and once when it restores them. Something cut,
  damaged or replaced the file in between, for example a USB stick that is failing. Nothing was
  restored. Copy the file somewhere else and choose the copy.
- **"This profile's storage.key cannot be used."** The backup's messages are kept under this
  computer's own [`storage.key`](client-configuration.md#message-cache), and a newer HayChat wrote
  the one that is here, or it cannot be read. You can click **Restore without the messages**: you
  get the account back, and HayChat keeps no encrypted messages on this computer for now. To add
  them later, update HayChat if a newer one wrote the file, or make the file readable again. If you
  cannot, move it away: HayChat makes a new one, and only messages it kept here under the old one are
  lost. Then start HayChat again, open the same backup and choose **Only add the messages this
  computer lacks**.
- **"This backup was made by a newer version of HayChat."** Backups with messages have a new format,
  also when the box was unticked. Update HayChat on the computer where you restore. Backups you made
  earlier can still be restored.

### Encrypted Direct Messages

- **When it happens.** A direct message is encrypted whenever the client has a key for the
  other person that it trusts (pinned, not changed). You do nothing. The conversation's header
  says "🔒 End-to-end encrypted", and each encrypted message carries a 🔒. The server stores
  and forwards it without being able to read it; it still sees who wrote to whom and when.
- **"Setting up encryption…".** The first time you write to someone after starting HayChat, the
  client fetches their key; after a reconnect it checks that the key it has is still theirs. A
  message you send meanwhile, with or without files, waits ("Waiting to send: …") and goes out, in
  order, as soon as the key is there. If the server cannot answer (its database is away for a
  moment, say), HayChat asks again by itself, after 2 seconds and then less and less often, up to
  about once a minute. After a few tries the note says "Still waiting for <name>'s encryption key
  from the server. Your message goes out by itself.": you need not send it again. The same goes for
  encrypted rooms ("Still waiting for encryption keys from the server…") and for adding someone to
  one. Messages that are still waiting when you close HayChat are not sent.
- **"Not sent: the server keeps refusing your encryption keys."** You see this in an encrypted room
  when the server does not take what HayChat seals for your own computers, for example while one of
  them is getting new keys. HayChat tries for about two minutes, then puts your message back into
  the input. Wait a minute and send again.
- **When encryption is not possible.** If the other person has not set up encryption yet (they
  have not signed in since their server was updated), their key changed, or the server stops
  providing a key it gave before, the composer is replaced by a banner saying why. Once a
  conversation was encrypted, it is never quietly sent without encryption again.
- **Contacts who have not updated.** After a server update that changes encryption (like the
  one that added quantum-resistant keys), you cannot send encrypted messages to someone until
  they sign in with the new version of HayChat: their key is the old kind, and HayChat never
  falls back to it. The conversation says "<name> needs to update HayChat before you can send
  encrypted messages", whether or not you wrote to them before; it is not a warning, and nothing
  is wrong with their key. Ask them to update (with **Send without encryption** if you have no
  other way to reach them); once they sign in, encryption works again by itself and their
  verified state is kept. In an encrypted room, such a member shows **Needs to update** in the
  members list and cannot read new messages until they do.
- **When it is a warning.** "The server is not providing <name>'s key", with **key problem** on
  their row, is different: this person already used the new kind of key with you, and the server
  has stopped handing it out. That should not happen by itself, so ask the server's operator.
  Which of the two applies to someone whose new key you have never seen is the server's word, so
  a dishonest server could ask you to have them update when they already did. It cannot read
  anything that way: encrypted messages to them stay blocked. If they say they have updated,
  treat it like the warning. **Verify encryption…** in their menu still shows their safety number
  and whether you verified it.
- **Send without encryption.** The banner has a **Send without encryption** switch, off by
  default, for when you must reach the person anyway (for example to ask them to update their
  client). The first time you turn it on in a conversation, HayChat asks you to confirm that the
  server and its operator can read these messages. While it is on, the composer says
  "Unencrypted: the server can read this" in red and the button reads **Send unencrypted**. It
  turns itself off when you close the conversation, when you restart HayChat, and as soon as
  encryption works again. Messages sent this way are still signed, so nobody can change them
  or send them in your name.
- **Badges.** Each message shows how it was sent: 🔒 (encrypted); **Unencrypted** (sent with the
  switch: the server could read it). A conversation whose newest message is unencrypted shows
  **unencrypted** in the Direct Messages list.
- **Only messages their sender signed.** Every message, in a room or a conversation, is signed
  by the person who sent it, and HayChat shows it only once it checked that signature against
  the key it trusts for that person. A message that fails the check (one the server made up,
  changed, or put under someone else's name) is not shown at all. "Checking who sent this
  message…" means HayChat is still fetching the sender's key. Messages from before this was
  added (direct messages from before encryption, and every room message from before the
  update) were removed from the server.
- **"This message could not be decrypted".** The message could not be opened with the keys your
  client trusts: it was changed, sealed for someone else, sent under another key, or repeated by
  the server. The client never tries it again with other keys. "Opening encrypted message…"
  means the client is still fetching the sender's key.
- **"This message was sealed to a key this device no longer has."** Nothing is wrong with the
  message. It was written for another encryption key of yours, and only that key opens it: an
  earlier one that `config.json` lost, or one of another [computer of yours](#your-computers).
- **"This message is from before this computer was on this account."** Your other computers can show
  it, and a file from one of them brings it here ([Your computers](#your-computers)).

### Messages Kept on This Device

HayChat keeps your encrypted messages, from encrypted rooms and encrypted direct conversations, in
files on your computer. You do nothing for it, and there is no size limit: 100,000 short messages
take about 55 MB. Each time it connects it fetches what it missed, with edits and deletes, also
from conversations you do not open. The first time after an update, or on a new computer, that is
everything, which can take a while in the background.

- **What it is good for.** What HayChat has kept stays as it is. The server cannot give a
  message another time afterwards, hand you an old message as a new one, or take a message's
  content away while it still lists it. The messages of a contact who starts over with a new
  identity stay readable too; they say **🔒 Sent with an earlier identity key**.
- **What it is not.** You cannot read offline: the server still says which messages a
  conversation has. Files are not kept, only their cards, and messages in rooms that are not
  encrypted are not kept at all.
- **Messages whose key is missing.** HayChat goes on asking for the key of a message that it cannot
  read yet. After about a day of being connected without it, an encrypted room says **You can't read
  this message. Its key never reached this device.** If the key comes later after all, the message
  appears.
- **Someone with your disk can read them.** The files are encrypted, but their key is on the same
  disk, in `storage.key`. Whoever gets the disk, or a copy of your HayChat folder, can read the
  messages in it without asking the server; before HayChat kept them, they needed the server for
  that. If that worries you, encrypt the disk (LUKS, BitLocker), which protects your account's
  keys as well.
- **What deleting does here.** When the author of a message deletes it, your client overwrites its
  text and its edits in your files as soon as it hears of it. A message that somebody else removed,
  or that the server simply does not list any more, disappears at once and is overwritten a week
  later: if that was a mistake on the server, it can come back until then. This has two limits:
  - *Your client has to hear of it.* A message that was deleted while HayChat was not running stays
    in the file until HayChat connects the next time.
  - *The disk may keep old copies.* SSDs, file systems that never write in the same place (btrfs, or
    any with snapshots) and backups can still have the text that HayChat overwrote. HayChat cannot
    reach those. Encrypting the disk protects them from somebody who takes it. A
    [key backup](#backing-up-your-keys) that you made before has the message too, sealed with your
    passphrase.
- **Leaving.** Leaving an encrypted room deletes its messages from this device at once; the
  second click says so. If someone removes you from a room, or the room is deleted, they are
  erased a week later. Removing a server from HayChat deletes everything kept for it.
- **Settings → Storage** shows how much is kept for each server, also for servers no longer in
  your list, with **Delete messages from this device…**. The messages stay on the server, and
  HayChat fetches them again the next time it connects.
- **To another computer** they go with a [key backup](#backing-up-your-keys), also when both are on
  your account already ([Your computers](#your-computers)).
- **If a file is damaged,** the messages in the damaged part are fetched from the server again, and
  the others are not touched. HayChat keeps the damaged part beside the file for a week, in case
  somebody can still make sense of it, and then deletes it
  ([client-configuration.md](client-configuration.md#message-cache)). A message that its author
  deletes meanwhile may be in the damaged part, and HayChat cannot look for it there. The whole
  part therefore goes with it: often at once, otherwise when you look at that place in the
  conversation again, and at the latest after the week.
- **"Messages are not being kept on this device: …"** means the files cannot be written, for
  example because the disk is full. You can go on chatting; what arrives meanwhile is fetched
  again and kept once the files can be written.

## Your Computers

You can use your account on up to five computers at the same time. Each one has keys of its own.
**Settings → Devices** lists them, says when each one was added and which one is online, and lets
you give them names. The names are only for you: they appear on all of your computers, and no server
and none of your contacts can read them. If you name the same computer differently on two of them,
each one shows its own name. A name that came from another computer has its origin in the grey line
below it: "named on Work laptop", if you gave that one its name here, or "named on the computer added on
2026-01-03". Before you remove a computer, look at that line and at the days when it was added and last
seen: somebody who has one of your computers can call that one what they like, and also give names to
others. A name that you give on this computer stays as it is here.

- **Adding one.** On a computer that has your account: Settings → Devices → **Add a computer…**.
  HayChat writes a file. Take it to the new computer, start HayChat there, choose **Restore from a
  key backup…** and type the passphrase. When it asks whether the old computer is still in use,
  answer **Yes, keep both**. The passphrase is the one of
  [your account](#the-accounts-passphrase). If it has none yet, HayChat suggests five random words:
  write them down, and type them once. The file is an ordinary [key backup](#backing-up-your-keys), so an older one
  works too.
- **What the new computer shows.** Everything in unencrypted rooms, everything in encrypted rooms
  with full history, and everything from now on. Other encrypted messages from before are there
  because the file contains them, so leave **Include my messages** ticked, and use the file soon:
  what is written before you do can be missing there.
- **A computer lacks messages that another one has?** Make a new file on the other one, and choose
  Settings → Keys → **Restore a backup** → **Only add the messages this computer lacks** on the one
  that lacks them. Nothing else changes there.
- **Keep the file and the passphrase apart.** Whoever has both has your account. With the five
  words that HayChat suggests, the file may travel any way you like: a USB stick, a network share,
  cloud storage. With a passphrase that you made up, use a USB stick. The passphrase never goes the
  same way as the file. Nobody from HayChat will ever ask you for them. And restore only files you
  made yourself: with somebody else's file you would be using *their* account, and they could read
  what you write.
- **Your other computers tell you** when one is added: "A device was added to your account." Click
  **It was me**. If it was not you, somebody has your account's key. Click **Remove it…**, and ask an
  admin for help, because they can add their computer again.
- **Removing one that you do not use any more.** Settings → Devices → **Remove…** → **No, I do not
  use it any more**, with your account's passphrase if it has one. It can then no longer sign in or
  read new messages. That cannot be undone: to use it again, you add it like a new one. It keeps what
  it already has. Before you sell it or give it away, start HayChat on it once more: it then offers to
  [delete everything](#on-the-computer-that-was-removed). If you have no other computer, restore your
  last backup on a new one and answer **No, it is gone**. Your contacts' computers hear of the removal
  from the server. A dishonest server could keep it from them until your next message to them.
- **A computer was lost or stolen?** Read [the next chapter](#my-computer-was-lost-or-stolen) now.
  Encrypting the disk (LUKS, BitLocker) before that happens is what protects your messages from
  somebody who takes a computer.
- **More than five.** The sixth computer cannot sign in. HayChat asks which one you do not use any
  more, and this one takes its place. If that one was lost or stolen, say so afterwards under **Removed
  computers…**.
- **What others see.** Your contacts see a small grey line when you add or remove a computer, and when
  your first one gets another key because you set a passphrase. In the
  dialog **Verify encryption…** they can see how many computers you use and since when, but not what
  they are called. The server sees which of your computers is online.
- **After you remove a computer,** the messages that it wrote have a warning, for you and for
  others: "⚠ From a device that Alice removed on 2027-03-03. This computer cannot tell whether Alice
  wrote it." Nothing is wrong with them. Whoever has the removed computer could write such a message
  together with a dishonest server, and HayChat cannot tell the two apart. Computers that had
  already shown an encrypted message leave it as it was, until you use **Delete messages from this
  device…** there.
- **Your computers tell each other what they know.** A contact that you verify on one is verified on
  the others too, and so are the names of your computers and your contacts' newest device lists.
  These messages are encrypted, and your servers only store them until your other computers have
  fetched them, for up to 30 days. A computer that was off for longer asks the others for everything
  again. In **Verify encryption…** the others say where it comes from: "You compared the numbers on
  Work laptop, on 2026-12-31 or earlier." The same is said of contacts that you had verified before
  you restored a key backup or copied the HayChat folder: they name the computer that the backup or
  the copy came from. If the name of that computer was not given here, the dialog says where it was:
  "Desk (named on that computer itself)". You can still compare the numbers there yourself.
- **What does not go to the other computers.** If you accept a contact's *changed* key on one, each of
  the others asks you as well. Settings stay where they are
  ([settings file](#exporting-and-importing-settings)). What you have read is the same everywhere,
  because the server keeps it.
- **"Set up from a backup: asking your other computers for news. Your messages go out within a
  minute."** A computer that you just restored knows your contacts as of the day of the file. Before it
  encrypts anything, it waits up to a minute for your other computers, in case somebody has removed a
  computer since. If none of them is on, it goes on without them. With only one computer you never
  see this.
- **Do you use HayChat on several computers already,** with a copy of its folder or with a restored
  backup? Start it once on each of them after the update. The copies notice each other and get keys
  of their own: "This computer is now a device of its own." From then on you see them all under
  Settings → Devices. Until you have started it on a computer, that computer shares its keys with
  the one it was copied from, and what is written meanwhile can be missing on it.
- **"Was it you who set a new passphrase for your account?"** See
  [Was it you who set a new passphrase?](#was-it-you-who-set-a-new-passphrase).
- **"Another computer has taken this one's place in your account."** You read that when two computers
  have copies of the same HayChat folder, and you have set a [passphrase](#the-accounts-passphrase) on
  the other one. It does not matter which of them had the folder first. Then click **It was me**. If it
  was not you, somebody else can use your account: do
  [these steps](#was-it-you-who-set-a-new-passphrase). "Desktop got a key of its own, because your account has a passphrase
  now" on your other computers means the same.
- **"Is HayChat also running on another computer with a copy of this profile?"** Somebody has signed
  in with the keys of this computer, and it was not this one. If you copied the folder to another
  computer, click **Yes, make this one a device of its own**. If you only put an older copy of
  `config.json` back on this computer, click **No, this is the only one**. If neither is so, somebody
  has a copy of your HayChat folder: answer **Yes**, and read
  [My computer was lost or stolen](#my-computer-was-lost-or-stolen).
- **"This computer was removed from your account."** See
  [On the computer that was removed](#on-the-computer-that-was-removed). When nobody else is left on
  the account's list, HayChat also offers **Add this computer again**.

### My Computer Was Lost or Stolen

**Do this now, in this order.** The first step takes a minute, and nothing is more urgent.

1. **Lock it out.** On another computer of yours: Settings → Devices → **Remove…** beside the one that
   is gone → **Yes, or I do not know it** → your account's passphrase, if it has one → **Remove it**.
   Leave **I do not know** for the day: you can name one later.
   - It can then no longer sign in or read new messages. Your other computers get new keys, and your
     contacts' computers encrypt only for those from then on. That cannot be undone, and that it was lost
     cannot be taken back. But if you find the computer again, you add it like a new one.
   - *Which one is it?* The dates say when each one was added and last seen. Do not go by the names
     alone: whoever has one of your computers can give the others names, and the grey line then says
     "named on …" with that computer.
   - *The next page names a server?* The lost computer can still sign in there until that server has
     heard of it from this one. So connect to it if HayChat is not signed in there. The page changes by
     itself when the server has answered.
   - *You do not know the passphrase any more?* **I do not know it any more** on the same page says what
     is left to do. Without the passphrase nobody can remove a computer.
2. **You have no other computer?** Restore your last [key backup](#backing-up-your-keys) on any
   computer. HayChat names the computer that the file was made on, and asks about that one only. It is not
   always the one that you lost.
   - *It is the lost one?* **No, it is gone**, and then **Yes** to "Was it lost or stolen?". It is off your
     account at once.
   - *It is an earlier one?* Answer for that one what is true. **Yes** to "Was it lost or stolen?" would
     lock out the wrong computer, and cannot be taken back. After the restore, sign in and take the lost
     one off as in step 1.
   - *Two went at once?* The page after the restore lists the computers that are still on your account, with
     **Remove…** beside each. The file may not know all of them. The others come when HayChat has signed in,
     so wait for that.
   - Without a backup nobody can lock it out for you. Do what
     [I lost my computer](#i-lost-my-computer) says: the admin then locks the old account out. Tell your
     contacts another way.
3. **Read the orange text on the next page.** It says how your account's key was kept on that computer.
   - *Without a passphrase:* whoever has the computer has your account, and can add the computer again.
     If it is in somebody else's hands, [make a new account](#making-a-new-account) and call your admin, who
     puts it in the place of the old one ([what you get back](#i-lost-my-computer)). Tell your contacts, too.
     The same goes for a passphrase that was short or that you use elsewhere.
   - *Locked with your passphrase:* whoever has it can try passphrases for as long as they like. Five
     random words hold. Another passphrase now does not help, because the key on that computer still
     opens with the old one.
   - *"This computer does not know"?* That can be so after a restore. If HayChat was signed in on the lost
     computer after you set your passphrase, the key is locked there. If not, it is there without one.
4. **Tell your contacts.** The same page has a message for the people whom you have written with in the
   last 90 days, up to 50 on each server. Change it as you like and click **Send it**. Until they have
   it, a dishonest server could keep from them that the computer was removed. You can do it later too, or
   again when HayChat was not signed in: Settings → Devices → **Removed computers…** → **Tell your
   contacts…**.
5. **Say what may stay.** If the computer changed something in encrypted rooms, or said something about
   your contacts, HayChat shows it to you next. The next part explains it.
6. **Set a passphrase** if your account has none, so that the next computer that you lose is not worth as
   much. HayChat asks for it. You can cancel that, but a notice stays until your account has one.

You took a computer off your account earlier and find out only now that it was stolen? Settings →
Devices → **Removed computers…** → **It was lost or stolen…**. Everything from step 3 on is then the
same.

#### What the lost computer did

Whoever had the computer could do in your name what you can do. Some of it HayChat takes back by
itself, and the rest it asks you about under Settings → Devices → **What a lost computer did…**. A notice
leads there. Your other computers hear what you answered, and do not ask again.

- **People whom it let into encrypted rooms.** For each one the page says who it is, in which room and
  when. **May stay** if that was you. **Take out** if not. While a question is open, this computer writes
  nothing in that room and gives nobody a key: somebody else might read along. What you send there waits.
  In the room's voice nobody hears or sees you until then, and the voice bar says so.
  - You can change **May stay** later. **Take out** happens at once in a room where you may do that, and
    if you change your mind, somebody has to add the person again. So look at the name before you
    click: it may be a friend whom you added yourself on that computer.
  - If you may not remove people there, a manager or an admin has to. HayChat offers to write to the
    other members. It also asks the server to help, as soon as you have named a day since when
    somebody else might have had the computer. The server only helps with people whom the lost computer
    itself added on that day or later, and at most 90 days before you removed it.
  - The page also asks about managers whom it made, about people whom it took out, and about a room that
    it opened so that every member can invite.
  - The days are what the lost computer wrote down, so they can be wrong.
- **Contacts to compare again.** What that computer said about your contacts does not count any more: a
  mark **verified**, a name of a computer, a new key. Somebody could have marked a false key, to make you
  trust it. Click **Compare…** and compare the numbers in person or over a call that you trust. **OK** only
  puts the line away.
- **Since when?** If you name a day, what the computer said about your contacts before that day stays.
  You can name one later, or another one: Settings → Devices → **Removed computers…** → **Another
  day…**. What was taken back until then stays taken back.

#### What this does not protect

- **What is on the computer.** Your messages, the files that you saved and everything that was sent to
  you until you removed it. HayChat keeps the messages encrypted, but their key is on the same disk.
  Nobody can delete anything on it from here. Only an encrypted disk protects from that.
- **A short passphrase,** or one that you use elsewhere. Nothing slows down whoever tries them.
- **The key from before the passphrase.** If the computer had HayChat before you set the passphrase, old
  bytes of the key can still be on the disk, and also in a backup of the disk or a snapshot. The
  same goes for a computer on which HayChat was not started since. The list said so: "As far as this
  computer knows, your passphrase does not protect that one yet."
- **Rooms that are not encrypted.** HayChat cannot tell there who was let in by which computer. Look at
  the **Members** page of rooms that matter to you.
- **What others wrote before they heard of it.** A contact who is offline still encrypts for the lost
  computer until their HayChat has connected again. A dishonest server can delay that. That is what
  the message to your contacts is for.
- **People who read along until they are taken out.** Whoever was let into a room could read there from
  then on.

#### If you find it again, or removed the wrong one

Nobody can take a removal back, and that a computer was lost cannot be taken back either. But nothing on
the computer is gone. Make a file with **Add a computer…** on one of your others, and restore it on the
one that was removed: it gets new keys and is an ordinary computer of yours again, with the messages that
it had. If you called it lost, compare the numbers with the contacts that HayChat names. If somebody else
had the computer in their hands, install it anew before you add it.

#### On the computer that was removed

HayChat says there **"This computer was removed from your account."** It cannot sign in any more. Nothing on
it was deleted: a server says that the computer was removed, and no server shall be able to delete
your messages.

- **Keep my messages and read them…** shows the encrypted rooms and direct messages that are on this
  computer, without a server. Messages of rooms that are not encrypted, and files that were sent to you,
  were only on the server. If a name was never heard there since the last update, the list has a number
  in its place.
- **Delete everything on this computer…** deletes what HayChat has there: your messages, the keys and the
  settings. That cannot be undone. **If you did not remove this computer yourself, delete nothing:** then
  somebody else has your account's key, and what is on it may be all that you have left.
  - Files that you saved from messages stay, and so do files in HayChat's folder that HayChat did not
    make.
  - Key backup files stay too, also the one that this computer was added with. HayChat names only those
    that were made on it. A key backup still opens your account, so look for them and delete them
    yourself.
  - If a file cannot be deleted, HayChat says which one and why, and **Try again** goes on. It also goes on
    by itself at the next start.
  - The disk can still have parts of what was deleted. Before the computer goes to somebody else, erase
    the whole disk.
- **Add this computer again** is for when somebody else removed it. Click it, and then remove every
  computer that is not yours. It is there when no other computer is left on your account, and when this
  one had asked [whether it was you who set a new passphrase](#was-it-you-who-set-a-new-passphrase) and you
  had not clicked **Yes, it was me**.
- To use it again, make a file with **Add a computer…** on one of the others and restore it here.

#### When a contact lost a computer

You see a grey line that they removed a device, and perhaps a message from them. If they ask you to take
somebody out of an encrypted room where you are a manager, look below the line about the addition: "Carol
was added by a device that Alice has removed since." If it is not there, ask Alice first, for example
with a call. Somebody who still has the computer could write such a message as well.

### The Account's Passphrase

Your account is a key that is on each of your computers. Without a passphrase, whoever steals one of
them has your account for good. With one, that key is only there locked, and a stolen computer that
you [remove](#my-computer-was-lost-or-stolen) stays out. That holds for a computer on which HayChat was started and
connected since you set the passphrase.

- **Setting it.** Settings → Devices → **Protect this account…**. HayChat suggests five random
  words: write them down, and type them once. **Other words** suggests five others. **Choose my own**
  takes one that you make up, with at least 12 characters, typed twice. Whoever steals one of your
  computers can try passphrases for years. Five random words hold, a name with a year does not. Your
  first [key backup](#backing-up-your-keys) and the first **Add a computer…** set it too.
- **When HayChat asks for it.** When you add or remove a computer and when you write a key backup.
  Not when it starts, and not for messages. A wrong one costs you nothing but the time to type it
  again.
- **Nobody can reset it.** Not the server's admins, not the people who make HayChat. Without it you
  can go on using your account on the computers that it is on, but not add or remove any. So write it
  down, and keep the paper where you keep other important ones. Once a year HayChat asks whether you
  still know it. Settings → Devices → **Try it…** does so at any time.
- **You do not have to have one.** HayChat reminds you once a month as soon as your account is on two
  computers. **Not now** ends that for a month.
- **Your other computers.** Start HayChat there. Each asks once whether it was you who set the
  passphrase: click **Yes, it was me**. Until then the passphrase does not protect that computer, and the
  list here says: "As far as this computer knows, your passphrase does not protect that one yet." If it
  has been off for more than a month, start HayChat here as well. If you do not use one any more, remove it. A
  computer that is on none of this one's servers cannot say whether it has the passphrase, and the list
  says that too.
- **Changing it.** Settings → Devices → **Change it…** asks for the one you have, and then for the new
  one. Your other computers ask again whether it was you. Until you answer, the one from before counts
  there. What was made before stays as it was: a computer that was stolen before, and older key backups, still open with the old one. Settings → Devices →
  **Old files…** lists the backups that this computer wrote. Delete them, and make a new one.
- **You do not know it any more?** Settings → Devices → **Change it…** → **I do not know it any
  more**. A key backup that you made with another passphrase still opens your account with that one,
  and then you can set a new passphrase. Without such a file nobody can help. To add computers again
  you then need [a new account](#making-a-new-account), so use the old one as long as you can to tell people.
- **"The key that is still on this computer without one is deleted as soon as HayChat has signed in to
  a server."** The computer has just got a key of its own, and a server has to know that before
  the account's key can go. Connect to one of your servers.
- **"Was it you who set a new passphrase for your account?"** See
  [below](#was-it-you-who-set-a-new-passphrase).
- **"Your account has a new passphrase."** An earlier version of HayChat took one from another computer
  without asking. If it was not you, do [these steps](#was-it-you-who-set-a-new-passphrase).
- **"No passphrase can be set on this computer."** Your account has had 64 computers, counting the
  ones that you removed, and that is as many as it can have. Setting the passphrase would need one
  place more. [Make a new account](#making-a-new-account) and tell your contacts.
- **"Your account needs its passphrase once."** Computers were added or removed on several of your
  computers before those had heard of each other. HayChat brings that together with the passphrase.
  Until you have typed it, this computer receives messages but cannot send any.
- **"Your account's key is missing on this computer."** The file `account.dat` in HayChat's folder is
  gone or damaged. Everything works without it, but this computer can add and remove no others. If
  you have another computer, start HayChat there: this one gets the key back from it. You can also
  take it from a key backup: Settings → Devices → **Choose a key backup…**.
- **What a thief finds** on a computer of an account with a passphrase: your messages, and keys that
  read what is sent to this computer until you remove it. Not the account's key, but its locked form,
  so that they can try passphrases. If the computer had HayChat before you set the passphrase, old
  bytes of `config.json` with the key can still be on the disk, where special tools find them, and
  so can a backup of the disk or a snapshot from that time.
  Encrypting the disk protects from all that.

### Was It You Who Set a New Passphrase?

HayChat asks that when a passphrase was set on another computer that uses your account.

- **It was you:** click **Yes, it was me**. That is all.
- **It was not you:** click **No, it was not me**. Somebody else can use your account. Remove their
  computer, and then **talk to your admin**, the person who runs your server, by voice or camera.

Look at the day and the time if you are not sure. You can go on chatting before you answer, but until then
the new passphrase does not work on this computer.

After a **No**, HayChat shows you these steps:

1. **Remove every computer that is not yours.** That stops them for now. They can come back at any time,
   and nobody can change that for this account.
2. **Talk to your admin,** by voice or camera, so that they hear or see that it is you. Somebody else can
   write in your name. If you are on several servers, talk to the admin of each.
3. **Make a new account,** and use only that one from now on. The button **Make a new account…** is there,
   and [below](#making-a-new-account) is what it does.
4. **Tell the admin the name of the new account.** With **Has a new account…** they ban the old one and give
   the new one its name, roles and rooms.
5. **Tell your friends,** by voice or camera too.

You find the steps again in Settings → Devices → **What you have to do…**. If you clicked **No** by mistake,
**It was me after all** is there too.

### Making a New Account

You need one if somebody else can use yours, or if nobody knows its passphrase any more. Settings →
Devices → **Make a new account…**, at the bottom of the page. Then you are somebody new on this computer.

| What stays | What goes |
| --- | --- |
| Your servers. HayChat connects to them with the new account at once | Your old account, with its passphrase and the check marks of your contacts |
| Your settings | The encrypted messages of the old account: the new one cannot read them |
| | Your roles and rooms, until an admin gives them to the new account |
| | A call that is running, and everything that is not sent yet |

1. **Are you an admin?** The page says on which servers. The new account is none there. If nobody else
   is one, make somebody an admin first who can give it back to you.
2. **Pick a name.** Your old account keeps its name on the servers, so the new one needs another. HayChat
   suggests yours with a number behind it. You get the old name back when the admin puts your
   new account in the place of the old one.
3. **Back up the old account first…** saves the old account with its messages in a file, which is an
   ordinary [key backup](#backing-up-your-keys). Without it nobody can give you them back. If some
   messages could not be read, the page says so before you go on.
4. Tick **I accept that the old account is gone from this computer**, and click **Make the new account**.
5. **Call the person who runs your server** (an admin), so that they hear or see that it is you. Tell them
   the name of the new account: the last page shows it. They put it in the place of the old one, and nobody
   can use that on their server any more. If you are on several servers, call the admin of each.
   [I lost my computer](#i-lost-my-computer) says what you get back. If somebody else could use the old
   account, tell the admin that as well, and your friends, by voice or camera.

A server that needs an invite code asks for one again. Its admin can give you one.

- **Your other computers** keep the old account, and this one is taken off their list. If HayChat cannot
  do that, the last page says so: remove this computer there, under Settings → Devices. To use the new
  account on one of them too, choose [**Add a computer…**](#your-computers) here and restore that file
  there. It takes the place of the old account on that computer.
- **If it could not be saved,** the page says so, and you can try again. This computer may have left the old
  account already. Then it cannot sign in until it has the new one.
- **Reading the old messages later:** restore the backup on a computer that does not have the new account.
  Over the new one it would take its place.

## Administration

Admins are accounts holding the server's `admin` role; how to get the first one is in
[deploy/README.md "First-Time Setup"](../deploy/README.md#first-time-setup). Admins can also
give other accounts **roles** that let them manage rooms or room members, create invite codes,
approve sign-ups, kick, ban or rename people, manage lower roles, or delete other people's messages
(see [Roles](#roles)); such an account gets the matching controls below and a smaller
Admin section.
Every other account sees none of these controls, and the server checks the permission for every
request. The rules the server enforces are in
[rooms-and-accounts.md](rooms-and-accounts.md#admin-actions).

### Rooms

Room management needs the admin role or a role with **Manage rooms**; adding and removing
members of invite rooms a role with **Manage room members**. In the selected server's sidebar,
the **Channels** header shows **+ New room**, which opens a
form in the main pane: a name of 1 to 64 bytes (a leading `#` is dropped), an optional
description of up to 256 bytes, a **Type** selector (**Text**, **Voice**, **Text and voice**),
**Who can join** (**Public**, **Member invite**, **Admin invite**, **Roles** with a checkbox
per role; see
[Room access](#room-access)), **History for new members** (**From join** or **Full history**;
fixed for Public rooms, which show everything), and **Join this room** (on by default; Public
rooms always include you), **Encrypt this room** for invite rooms (checked by default; it can
never be turned off later) with its **Managers** (every admin your client sees, checked, you
always; an admin whose key your client could not pin yet cannot be checked), with **Create** or
**Cancel**. An encrypted room opens its **Members** page after it is created and adds you from
its signed member list when **Join this room** is on. The room's members refresh their room
list (every account for a Public room, only you for an invite room), and the admin's client
selects the new room. With **Join this room** off, you are not a member: the room is not in your
channel list and you do not see its messages, but its **Members** page opens at once so you can
add people, and it stays manageable from Server settings → Admin.

A room's header shows **Edit room**, which opens the same form filled in, with **Save**,
**Cancel**, **Members…**, and **Delete room**; delete asks for a second click (**Confirm
delete**) and removes the room with its history. **Who can join** can change between any two
modes: making a room Public adds every account (the form says so), and making a Public room
invite-only keeps everyone in it. Making a room a **Roles** room, or changing its roles, makes
its members exactly the roles' holders (the others leave); switching a Roles room to another mode
keeps its members. Making a room Public or a **Roles** room, or deleting it, revokes its
[invite codes](#sign-up-and-invites). An encrypted room's access changes only from its Members page
(a manager who is an admin signs it). Its history setting is shown but cannot change. The form warns before a save that would remove people from a room's
voice, and before deleting `#general` (the server recreates it only on a start with no rooms
left). It closes when another admin renames or deletes its room, and shows the server's answer
when it refuses (for example a duplicate name, or "Admin permission required" when the role was
revoked). Clients whose selected room was deleted move to `#general`, or to the first room when
`#general` is gone.

### Room Permissions

The Edit room form's **Permissions…** opens the room's **Permissions** page: a row for
**Everyone** and one per role, each with **Send messages**, **Speak in voice**, **Manage
members**, **Edit room**, **Attach files**, **Share camera**, **Share screen** and **Manage
messages**. A member may do what the Everyone row or any of their roles allows; nothing takes a
permission away. **Save** stores the page and everyone in the room gets the change at once;
**Back** returns to the form. **Permissions…** beside a room in [Server Settings →
Admin](#server-settings--admin) opens the page too.

- Admins hold every room permission. A role with **Manage rooms** counts as **Edit room** in every
  room, one with **Manage room members** as **Manage members**, and one with **Manage messages**
  as the room permission of that name.
- **Edit room** lets a member open Edit room and change the name, description and type, and the
  room's permissions, but not who can join or the room's encryption, and not delete it.
- A toggle you could not change yourself is greyed out: you can only give or take away a
  permission you hold (holders of Manage rooms may give Send messages, Speak in voice and Edit
  room).
- **Manage members** in a room lets a member add and remove people there, as an admin would.
- **Manage messages** lets the role's holders delete other people's messages in the room (see
  [Deleting messages](#deleting-messages)). It is for roles only: the Everyone row's toggle is
  always greyed out.
- When another manager changes the room's permissions while the page is open, it shows theirs.
  Changes you had not saved are dropped then, and the page says "Changed by another manager.
  Reloaded.", so a save never replaces a change you have not seen. If you both save at the same
  moment the later save wins; when that is yours, the page says that it replaced theirs.

### Server Settings → Admin

Open it from the sidebar header's gear or the server button's menu. It lists every account of
the server, you included, with an online dot, **Admin** and **Banned** badges, and **Rename…**,
**Make admin** / **Remove admin**, **Kick…** and **Ban…** / **Unban**.

- The box above the list searches by name: any part of it, letters A to Z in either case and
  every other character exactly. The buttons below it list only the holders of one role
  (**Admins** or a role's name) and only the banned accounts or the others. "3 of 40 accounts"
  says how many match, and **Clear filter** lists everyone again. Closing Server settings clears
  it too.
- Accounts are listed 20 to a page, with **Previous** and **Next** above and below the list.
- The account you are acting on stays in the list, also when your change means that it no longer
  matches (removing the role of an admin under **Admins**), until you use the filter or change
  the page.
- What the server would refuse is greyed out, and its tooltip says why: kicking, banning or
  removing the role of yourself, kicking or banning another admin (remove their role first), and
  making a banned account an admin.
- **Rename…**, **Kick…** and **Ban…** open a short confirmation under the account: a new name
  with **Lock name** (on by default; an empty name with the lock off unlocks the name the account
  has), or a reason the person is shown. The reason is optional, except for a ban by someone who
  is not an admin: **Ban** stays grey until it is written.
- A ban also takes the person out of every encrypted room, also rooms you are not in. **Unban**
  does not bring them back: somebody has to add them to each room again.
- **Make admin**, **Remove admin** and **Unban** act at once.
- **Has a new account…** is for somebody who [lost their account](#a-friend-lost-their-account).
- Under a banned account stands when it was banned, by whom, and why. HayChat loads at most
  10,000 bans, those of the newest accounts. A line above the list says when the server has more;
  an admin finds the others in the [Moderation Log](#moderation-log) by searching for the person.
- The server's answer, or its refusal, is shown under the account it concerns.

Below the accounts, every room on the server is listed, also those you are not in (greyed, "not
joined"), with its type, access mode and member count, **Members…**, **Permissions…** (rooms
whose [permissions](#room-permissions) you may change), **Edit…**, **Delete…** and
**Create room…**.

An account that is not an admin sees only the parts its roles are for: the room list with **Manage
rooms** or **Manage room members**, with the buttons these allow; the parts in
[Sign-up and Invites](#sign-up-and-invites) with **Create invites** or **Approve sign-ups**; the
accounts with **Kick people**, **Ban people**, **Rename people** or **Manage roles**, with the
buttons for these (others are not shown at all); and the [roles](#roles) with **Manage roles**;
and the [reports](#reports) of its rooms with **Manage messages**. A line at the top names its
highest role: a button is greyed out for everyone, and every role, that does not rank below it.

### A Friend Lost Their Account

Somebody lost their computer, made a new account and calls you. Only do this if you have seen or
heard that it is them: whoever has the new account gets everything the old one had on the server.

1. Server settings → **Admin**. Find their **old** account and press **Has a new account…**.
2. Click their **new** account. The newest come first, with the day they were made and who is online;
   the box searches by name.
3. Read what will change, and press **Replace account**.

The new account now has the old one's name, roles and rooms, and the old one is banned and called
"bob (old)". If the old account was an admin, the new one is an admin now; HayChat says so before.

Encrypted rooms are left to do. The list names each with the people who can add your friend there;
where you can, press **Add**. Ask the others, or tell your friend to ask them. If your friend managed
such a room, they do not any more until somebody makes the new account a manager there.

- **You had banned the old account already?** Then HayChat does not know its encrypted rooms any more.
  Ask your friend which they were in.
- **The old account made invite codes?** They still work, and HayChat says how many there are. If
  somebody else had the account, revoke them under **Invites**.
- **"This account has a new one already"?** Then press **Has a new account…** in the row of that one.

Was it the wrong account? **Unban** the old one, and take the roles and rooms from the new one by
hand. The old one keeps its roles meanwhile, but you have to give it its name, **Make admin** and its
encrypted rooms again.

You cannot do this to the account you are using. If you lost your own, sign in with the new one and
ask another admin. If there is none, whoever runs the server makes your new account an admin first
([how](../deploy/README.md#the-only-admin-lost-their-account)).

### Moderation Log

Admins (only admins) find **Moderation log** in Server settings after **Removed files**. It lists
everything done to accounts and roles, newest first, by admins and by holders of roles: who made
or removed an admin, renamed, kicked, banned, unbanned or restricted somebody or stopped their
video, gave or took roles, put somebody's new account in the place of the old one, and who made,
changed, moved or deleted a role, with the time, the reason, and what was different before. Names are those of that time, with today's behind them when
it changed. Under a ban stand the encrypted rooms that could not be changed and still listed the
person, also when a moderator made the ban: ban them again to retry. Roles that somebody got from an
invite code are there too, as given by whoever made the code. **Load more** goes back further;
nothing is ever deleted from it.

To see one person's part of it, type some of their name into **Search for a person** and click
them. **What was done to them** and **What they did** switch between the two sides, and **Show
everybody** goes back to the whole log. What it covers is in
[rooms-and-accounts.md](rooms-and-accounts.md#moderation-log).

The number beside the gear counts what waits for you: open reports and, if you approve sign-ups,
pending requests.

### Deleting Messages

Admins can delete any room message from its right-click menu (**Delete message…**), with its
files and edit history; everyone in the room sees "Removed by the server" in its place, and its
files are logged under **Removed files** with the reason "Message deleted". Direct messages can
be deleted only by their author. See [Editing and deleting
messages](#editing-and-deleting-messages).

To let others help, give a role **Manage messages**: in [Roles](#roles) for every room its
holders are in, or on one room's [Permissions](#room-permissions) page for that room only. The
holders get **Delete message…** in the same menu, at once and without reconnecting, for other
people's messages they can read. They can delete the messages of people who [rank](#roles) below
them, so never an admin's or those of someone of their own rank, and the permission lets them do
nothing else but handle the [reports](#reports) on such messages: not edit a message, not
remove a single file.

### Reports

**Reports** in Server settings → Admin, after the sign-up requests, lists the messages people
[reported](#reporting-a-message), newest first: **Open** ones and **Closed** ones, with **Load
more** for older ones. New ones appear by themselves. Admins get all of them, except those about
themselves; an account with **Manage messages** gets those on messages it could delete: in its
rooms, by people who [rank](#roles) below it, and no direct messages.

- **What you see.** The room or "Direct message", who wrote the message, who reported it and when,
  the message with its files, when that version was sent, whether it was deleted since, and the
  reason.
- **What is checked.** Your own HayChat checks the sender's signature and says what came of it:
  - **Verified**: the person named wrote exactly this. "You have not compared keys with them"
    means that, as for any message, their key came from the server and you have not checked it
    with them (see [Encryption keys](#encryption-keys)).
  - **Not verified**: the signature is missing or does not match, the key does not open the
    message, or it is another version than the report says. The text is not shown. Do not act on
    it.
  - **Cannot be checked**: your client has no key of this person. The text is not shown.
- **What a verified report does not tell you:** when the message was sent (the time is the
  server's word), who else got it, and what was said before and after. It may be a quotation, or
  half of a story.
- **Its files.** When the sender deletes a message while a report of the original is open, its
  files stay for you: "The sender deleted this message. Its files stay here while a report about it
  is open, for at most 30 days." Nobody else can open them any more. Closing the last open report
  of the original deletes them, also when one of an edit is open still, so save what you need
  first. A file that is gone reads "This file is no longer on the server". If you delete the
  message yourself, its files go with it at once. A file that an admin removed from their own
  message is kept in the same way: "The sender removed a file of this message. It stays here while
  a report about it is open, for at most 30 days."
- **What you can do.** **Save…** a file while it is still there; **Delete message…** (a second
  click deletes it for everyone in the room; the report keeps its copy); **Kick…** and **Ban…**
  the writer, if your role has those permissions (as in the Members list, a ban by anyone but an
  admin needs a reason, and both are written to the moderation log); and as an admin **Remove…**
  a file. Direct messages cannot be deleted by others. On a report that is not verified, the
  confirmation to delete, kick or ban also says: "This report could not be checked: the message
  may not say what the report claims."
- **Close report…** when it is dealt with, with an optional note for the others who handle reports.
  They see who closed it, when, and the note. A closed report cannot be opened again; if needed
  the message can be reported again. It is deleted 90 days after it was closed, with its copy of
  the message.

### Removing Files and Storage

Admins (only admins: no role grants this) can remove any file and see how much the server
stores.

- **Remove attachment…** on a file card's right-click menu asks for confirmation ("Remove NAME
  from the server? The message stays, and everyone who can read it sees "Attachment removed by
  an admin" instead of the file.") with an optional **Reason**. The server keeps the reason in
  its removal log, which admins can see under **Removed files**; nobody else sees it. The file
  is deleted from the server at once, a download in
  progress stops, and the file no longer counts toward its owner's quota. The message stays,
  and its card says "Attachment removed by an admin" for everyone who can read it. An admin's own
  file may be kept for a while when their message was reported, as after
  [deleting the message](#editing-and-deleting-messages).
- **A file of a [report](#reports)** whose message was deleted, or that its sender removed, is only
  there for those who handle the report. Removing it deletes it at once, and nobody else hears of
  that.
- **Server settings → Storage**, after the Admin section, shows **Used**, **Capacity** ("No
  limit" when the server has none), **Free space** on the server's disk ("unknown" when the
  server cannot read it) and the 100 accounts that store the most bytes, 20 to a page with
  **Previous** and **Next**, with **Refresh**. It is asked for again each time Server settings
  opens. Removed files count toward nothing. Files kept for a report are part of **Used** and of
  no account's bytes.
- **Server settings → Removed files**, after Storage, lists the files removed from the server,
  newest first: when, the file's name ("Encrypted file" for an encrypted one, whose name the
  server never sees, and "File never sent" for one that was not on a message yet), whose it
  was, who removed it ("an operator" when it was removed with SQL on the server), the room or
  "Direct message", and the reason when one was given. **Load more** shows older removals and
  **Refresh** asks again; the list is asked for each time Server settings opens and after you
  remove a file. The server keeps these entries for ever, unless its operator lets them go after a
  number of days.
- Operators without a client can do the same with SQL; see
  [deploy/README.md](../deploy/README.md#attachment-storage-and-removing-files).

### Video Limits

Admins find **Video** at the end of Server settings → Admin (after Member logs): **Allow camera
video** and **Allow screen sharing**, and the limits: streams per room and on the server (0 lets
nobody start one), the server's total video bandwidth (0 for no limit), and for cameras and
screens the largest bitrate, width, height and frame rate. **Save** checks every value against
the server's bounds first (streams 0 to 1000, total 0 to 10,000,000 kbit/s, each stream 100 to
50,000 kbit/s, width 160 to 3840, height 120 to 2160, 1 to 60 fps) and says which is out of
range; **Revert** goes back to the server's values. Every client hears the change at once.
Running streams keep going under a lower stream limit; turning a kind off ends its streams, and
a lower bitrate, size or frame rate reaches running senders at once. Who may share in a room is
the room's **Share camera** and **Share screen** permissions.

**Allow sound with a shared screen** (on) lets people share the [sound of their
computer](#the-sound-of-a-shared-screen) with their screen. Turning it off ends the sound that is
shared now; the screens go on. **Sound bitrate** is how much data that sound may use, 64 to 256
kbit/s. 128 sounds good; it costs about that much for each person who listens.

Under the limits, **Current load** shows what the server is doing now, refreshed every 2 seconds
while Server settings is open: the streams running (cameras and screens, and in how many
rooms), how many viewers they reach and how many streams nobody watches (those are paused and
cost nothing), how much of the total bandwidth the streams' targets use, what the server
actually sent in the last second, and whether the budget is lowering streams to fit, with what
they would send without it. When it lowers streams often, raise the total bandwidth (if the
server's connection allows) or lower the per-stream bitrates.

### Roles

Under the accounts, admins and holders of **Manage roles** see **Roles**: every role with what it
allows and how many accounts hold it, **New role…**, and **Up**, **Down** and **Edit…** on each.

- The order is a **rank**: the highest role comes first, and people rank by their highest role.
  Someone who is not an admin can kick, ban or rename people, stop their video or give them roles
  only when they rank below them. `admin` always comes first.
- Move a role with **Up** and **Down**, or click it and use the keyboard: the arrow keys pick
  another role, Alt with the arrow keys moves the picked one, and Enter opens its form. A new role
  starts at the bottom.
- With **Manage roles** alone you manage the roles below your own (**Your highest role** marks it).
  Those above are grey, and so is a permission you do not have yourself: you can neither add nor
  remove it. You cannot change your own roles. The server refuses a change that would touch what
  someone of your rank or above may do, and says so.
- The role form has a **Name** (3 to 32 characters) and a checkbox per permission a role can
  hold, with what it lets the role do under it: **Manage rooms**, **Manage room members**,
  **Create invites** and **Approve sign-ups** (see [Sign-up and
  Invites](#sign-up-and-invites)), **Manage roles**, **Kick people**, **Ban people** and **Rename
  people**, and **Manage messages** (see [Deleting Messages](#deleting-messages)). **Create** or
  **Save** sends it, **Delete…** asks for a second click, and **Cancel** closes it.
- `admin` is built in: its form shows every permission ticked and greyed, and it has no Save or
  Delete. Admins are made with **Make admin**.
- Each account's row lists its roles ("Roles: …") and has **Roles…**, which opens a checkbox per
  role under it; a click gives or takes that role at once. The account's sessions get their new
  controls without reconnecting.
- What each permission allows in detail, and what stays with admins, is in
  [rooms-and-accounts.md](rooms-and-accounts.md#roles-and-permissions).

### Sign-up and Invites

Between **Roles** and the room list, the Admin section has three more parts:

- **Registration** (admins): **Open**, **Invite only** or **Invite + approval**, with a sentence
  saying what the mode means. A change applies at once to new sign-ups, never to existing
  accounts.
- **Invites** (accounts with **Create invites**): **New invite…** opens a form with a note, an
  expiry (1 hour to never), a number of uses (one to no limit) and, for admins, roles the new
  account gets, one room to restrict it to (unencrypted invite rooms only), and **Skip
  approval**. Others can only make plain codes that expire within 7 days. **Create code** shows
  the code once, with **Copy**, **Copy link** (an [invite link](#invite-links)) and **Done**: it
  cannot be shown again. Each code is listed with its note, who made it, its uses and expiry,
  and **Revoke** (admins revoke any code, others their own). Deleting a room, making it Public
  or making it a **Roles** room revokes the codes made for it, for good; the list shows them as
  revoked at once.
- **Sign-up requests** (accounts with **Approve sign-ups**): each waiting request with the name,
  the reason and the code it used, **Approve** and **Decline…** (an optional reason the person is
  shown). The number of waiting requests shows as a badge, "N pending", on this part and on the
  Admin heading, and as "⚙ N" on the sidebar gear; there is no pop-up. **All** beside
  **Pending** adds the requests that were decided, newest first, each with who approved or
  declined it, when, and the reason given for a decline ("the server" declines an approved
  request by itself when the room of its code is gone). The server sends the newest 100 of them,
  and the list says so when it was cut. The server drops an approved request once the account
  exists, so of those the list keeps the ones approved while your app was running.

An account made with a room code shows a **Restricted** badge in the account list, and admins
get **Lift restriction**, which joins it to every Public room and lets it see everyone.

A kicked or banned client says so in its banner, with the admin's reason, and neither reconnects
nor rejoins voice by itself.
