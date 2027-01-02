# Rooms and Accounts

The rules the server enforces for accounts, sign-up, roles, rooms, admins, direct messages and
read state. The
server is authoritative for all of them; clients only show what it reports. How these look in
the client is in the [user guide](user-guide.md).

## Accounts and Identity

An account is its client identity key; the nickname is only its current name. There are no
passwords. How a new key gets an account depends on the server's
[registration mode](#registration): on an **Open** server (the default) the first time a key
connects, the server creates an account under the client's display name, or, for a keyless
fixture account such as `haypeer`, binds the key to it. On an **Invite only** or **Invite +
approval** server a new key has to sign up with an invite code first. A key that already has an
account always signs in, whatever the mode. Keyless accounts that hold a server role, such as
the fixture's `admin`, can be claimed only by `HAYCHAT_ADMIN_PUBLIC_KEY` (see
[server-configuration.md](server-configuration.md#runtime)), which may also always sign up.

The server lists every account with an online flag (online while at least one of its sessions is
authenticated) and tells connected sessions when an account comes online or goes offline. Every
account sees which accounts are admins and which are banned, and (protocol 23) which roles each
account holds; banned accounts stay listed because history names them. A
[restricted account](#restricted-accounts) sees, and is seen by, fewer accounts.

### Display Names

When the same key connects with a different display name and asks for it, the server renames that
account in place: same user ID, same rooms, same direct messages. The rename succeeds only while no
other account holds the new name or one that looks the same; otherwise the login is refused and the
client says the name is already in use. The old name is then free for anyone. Since protocol 50 a
sign-in says whether it asks (`renameAccount`,
[protocol.md](protocol.md#several-devices-per-account-protocol-50)), so that several devices
of one account do not rename it back and forth; without it the account keeps its name and the client
learns which one that is. The client asks only when you have changed the name in its settings since
its last sign-in on that server, and it keeps asking until a sign-in went through. So a name that an
admin gave without locking it stays until you change yours. A client that has not signed in on a
server with its account before, such as one from before protocol 50 or a new profile with a restored
key, does not ask either. When the server has you under another name, **Server settings → Profile**
says so, and the button there asks for yours: the client signs in again. If somebody else has that
name, **Retry now** gets you in under the old one.

A display name has at least 2 characters and at most 32 bytes. Characters are counted as Unicode
has them, so a letter with an accent that is a character of its own is two. A name also reads as it
is written (#304):

- **No characters that do not show**, such as a zero-width space, and none that turn the text around
  them, such as a right-to-left override. The same goes for spaces at an end or two in a row, and
  for more than four accents on one letter, which would draw over the lines above and below. Some
  characters show nothing themselves and change how the ones beside them are drawn. They stay where
  they do that, and are refused everywhere else, as in `Al` and `ice` with a joiner between them:
  the joiners between emoji and between letters of Arabic, Persian, Hindi and other scripts that are
  written with them; the selectors of the text or emoji style after a character that has both, and
  of a form after a Chinese, Japanese or Mongolian character; what puts one letter under another in
  Khmer or Burmese; and the key around a digit, `#` or `*` and the skin color of an emoji that has
  some. A Persian half-space (a zero-width non-joiner) after a letter that does not join the next
  one, as in برادر‌زاده, draws nothing and is refused: leave it out when you type the name. The
  client refuses such a name where it is typed, and the server refuses it in an admin's rename. At
  sign-in and sign-up the server takes those characters out instead, so nobody is locked out by a
  name they had yesterday.
- **Names that look the same** count as the same: the server compares names without what does not
  show, without regard to case, and with characters that Unicode writes in several ways written in
  one (its NFKC form, for example wide Latin letters). Nobody can sign up as `Alice` on a server
  that has an `alice`. Accounts that already had such names keep them and sign in as before.
  Letters of two scripts that only look alike are different ones to the server: a Cyrillic `а` in
  place of a Latin `a` makes another name. Compare the account's
  [safety number](user-guide.md#encryption-keys) when it matters who somebody is.
  Two words from two directions are another such case: `abc אבג` and `אבג abc` are two names, and
  can stand on the screen in the same way.
- **Names from before this rule** are not changed in the database. Clients show them without the
  characters in question. An account's name becomes the cleaned one when its client asks for a name,
  so once you change yours or ask for it, unless another account has that. A name from before in
  the client's own settings stays there until you change it.

Room names and role names follow the same rule about characters and spaces, and are refused when
they break it; they are compared exactly. So two of them may still differ in case, in letters that
only look alike, or in a character that could change the ones beside it and does not in the font
at hand (a joiner between two emoji that make no picture together, or the emoji style of a
character that has it anyway). Reasons, notes and descriptions (of a kick, ban, sign-up,
decision, report or removed file, of an invite code, and of a room) are never refused for it. The
server takes out what does not show, overrides and other changes of direction, and keeps line
breaks, right-to-left text and its direction marks. Messages are kept and shown as they were sent.

- Connected users learn the new name at once, through the same notice used for presence.
- Messages a client has already loaded keep the name they were sent with until it fetches that
  history again: the server reads each sender's current name when history is requested.
- A renamed account does not join any rooms it was not already in.
- The server logs `[Main] User N renamed from "old-name" on peer P` for each rename.
- While an admin has locked the account's name (see below), sign-in keeps the locked name
  whatever the client asks for.

A display name can only change through the client's own key or an admin's rename. The key is the
account: a [key backup](user-guide.md#backing-up-your-keys) (#84) brings it to another computer,
where it is the same account with the same name. An account cannot be given another key. It can have
up to five devices at the same time and 64 in its whole life
([Your Computers](user-guide.md#your-computers), #86), each with keys of its own. To the server they
are one account: its rooms, roles, bans, read state and its one voice session belong to all of them,
and a ban or a kick ends the sessions of all. The user adds and removes devices, with lists that the
account's key signs; an admin cannot, and has nothing to do for it.

These devices tell each other what they know of the user's contacts, which only they can read
([protocol.md](protocol.md#messages-between-an-accounts-own-computers-protocol-59)). The server keeps
such a message in `own_device_messages` until every device it is for has fetched it, for at most 30
days, and at most 4 MB for one device, so 20 MB for an account with five. There is no setting for
it. An account with one device has none.

## Rooms

Membership is stored per account in `room_members`, which the server checks for every send,
history request, member list and voice join. Who may join a room is its **access mode**
(`rooms.access`, protocol 15, schema migration 4), chosen by the admin who creates it:

| Mode | Who is a member | Who can add members | Who can remove members |
| --- | --- | --- | --- |
| **Public** | Every account: new accounts join it, and a new Public room includes everyone | Nobody needs to (adds are refused: "Public rooms include every account") | Room member managers |
| **Member invite** | Whoever has been added | Any member, and room member managers | Room member managers |
| **Admin invite** | Whoever has been added | Room member managers only | Room member managers |
| **Roles** (protocol 24) | Exactly the accounts holding one of the room's access roles | Nobody: giving someone an access role adds them | Nobody: taking the role away removes them |

"Room member managers" are admins, accounts holding a role with **Manage room members**, and
(protocol 24) members the room grants **Manage members**; "room managers" are admins and
accounts holding a role with **Manage rooms** (see [Roles and Permissions](#roles-and-permissions)
and [Room Permissions](#room-permissions)).

- In every mode, any member can leave a non-public room (`ClientLeaveRoom`); a Public room
  cannot be left ("You cannot leave a public room"). Room managers can create, rename, edit and
  delete every room, also one they are not in; anyone else is refused ("Room management
  permission required").
- Members cannot remove each other, also in a Member invite room: the server would have to
  remember who invited whom.
- A non-public room is listed only for its members; anyone else is refused its history and its
  member list ("Not a room member"), whether or not it exists. Members and admins can fetch a
  room's members (`ClientFetchRoomMembers`).
- **Creating a room without joining it.** An admin who clears **Join this room** creates an
  invite room they are not a member of: they do not see its messages, but they still add and
  remove its members, edit and delete it, through the Admin section's list of every room
  (`ClientAdminListRooms`). A Public room always includes its creator. Since protocol 31 that
  list (for every room manager) follows other managers' changes at once: the server tells room
  managers of every room created, edited, deleted, joined or left and of every change of grants
  (`ServerAdminRoomChanged`), and the client fetches the list again; an open Permissions page
  takes the new grants, and says so when that dropped unsaved changes.
- **Changing the mode.** An admin may switch a room between any two modes. Switching to Public
  adds every account in the same statement (each is told it joined); switching away from Public
  keeps every member.
- **Role rooms** (protocol 24, schema migration 12). A room in the **Roles** mode names one or
  more access roles (never the built-in admin role), and its members are exactly their holders.
  Creating one, switching a room to it or changing its access roles makes the members exactly
  the holders in the same statement; giving an account an access role, taking it away or
  deleting the role adds or removes the account in the same statement too. Everyone who joins
  or leaves is told at once, and joining and leaving follow the usual history and unread rules
  (a removal drops the read marker). Nobody adds, removes or leaves by hand ("This room's members
  come from its access roles"). Switching a Role room to another mode keeps its members and
  forgets its access roles. Encrypted rooms cannot be Role rooms ("Encrypted rooms cannot take
  their members from roles"), because their adds must be signed in the member list.
- Every rule is checked in the database, in the same statement as the change, so a role or
  membership change between a check and the write cannot slip through.
- Existing rooms became Public with full history when the server migrated to schema 4, so
  nothing changed for them. An account removed from a Public room stays removed across
  reconnects; only accounts created later join it automatically.

**History for new members** (`rooms.history_visibility`) is chosen at creation and fixed
afterwards:

- **From join** (the form's default for invite rooms): a member reads only messages sent after
  they were added (`room_members.joined_at`); the server serves no older history to them, and
  their unread count starts at the same point. Someone who is removed and later added again
  counts as new from the second addition: a removal or leave also drops their read marker for
  the room.
- **Full history:** a new member reads everything the room has.
- **Public rooms always have full history**, whatever was chosen. A room created Public stores
  Full; a From join room that is made Public shows everyone everything while it stays Public.

### Encrypted Rooms

An admin may make a Member invite or Admin invite room **encrypted** when creating it (protocol
18, schema migration 7; the form checks **Encrypt this room** by default for invite rooms). A
Public room cannot be encrypted, and the choice never changes afterwards. Since protocol 19
(schema migration 8) its messages are end-to-end encrypted with each sender's chain key, which
only the members its signed member list names receive (see
[protocol.md](protocol.md#sender-chains-in-encrypted-rooms-protocol-19)); the server refuses
plaintext there and never stores anything readable in one. Its voice and video are end-to-end
encrypted too (protocols 21 and 36). Since protocol 40 the keys are sealed with ML-KEM-768 and
X25519 together, only to members whose client has published a post-quantum key: a member who
has not signed in with an updated client since protocol 39 gets no keys for new messages, and
asks for them once it has (see [protocol.md](protocol.md#sealed-envelope-version-2-protocol-40)).
Since protocol 49 the server also refuses a room key made for an encryption key that a member no
longer uses; the sender's client fetches the new one and sends the key again by itself.

What an encrypted room adds is a **signed member list**. The server's `room_members` still
decides who may send and read history, but the clients decide who the room's keys will go to,
from a log of membership changes that each change's author signs (see
[protocol.md](protocol.md#encrypted-rooms-and-the-member-log-protocol-18)). Three roles meet in
an encrypted room:

| Role | Who | What they can do |
| --- | --- | --- |
| **Member** | Whoever the log added and has not removed (at most 100) | Read and write messages (each sealed to the members of the current epoch); leave; in a Member invite room, add people |
| **Manager** | Named by the log: the admins the creator kept checked when creating the room (the creator always), and anyone a manager made a manager later | Add and remove members and managers, switch the room between Member invite and Admin invite (also needs the admin role). A manager who is not a member reads nothing |
| **Admin** | Holds the server's admin role | Remove members (the server writes the removal into the log itself), rename, edit and delete the room. An admin who is not a manager cannot add anyone: "Only this room's managers can add members; ask <names>" |

- **An add needs both** the server's permission (an admin, or a member of a Member invite room)
  and a valid signature by someone the log allows. A manager who loses the admin role stays a
  manager until another manager removes them, but the server no longer accepts their adds.
- The last manager cannot be removed while the room has members, except by a ban (protocol 33,
  [Admin Actions](#admin-actions)): a room whose only manager is banned is left with no manager.
  Its members still talk and admins still remove members, but nobody can add members (in a
  Member invite room members still can), change the managers or switch the access, and the
  Members page says "This room has no manager left, so nobody can add members." (in a Member
  invite room "This room has no manager left; only members can add people."). The server never
  makes anyone a manager; an admin can delete the room, and members move to a new one.
- `ClientAddRoomMember` and `ClientLeaveRoom` are refused for encrypted rooms ("This room is
  encrypted: its members change through its member list"); the client signs log entries
  instead. An admin's removal (`ClientRemoveRoomMember`) still works: the server writes an
  unsigned Remove into the log. A ban (protocol 32) does the same in every encrypted room the
  account is in, and (protocol 33) also writes the server's removal of the account as a manager
  ([Admin Actions](#admin-actions)).
- **A member's lost computer** (protocol 60, #86). If a member has removed a computer of their account
  and said that it was lost or stolen, their client can ask the server to take out whom that computer
  had let in, although the member is no manager. The server writes an unsigned Remove for that, by its
  own clock: only for somebody whom that computer added itself, on the day that the member named or
  later, and at most 90 days before the removal. For everybody else a manager has to do it. The app
  asks for this by itself once the member has said in Settings → Devices since when somebody else might
  have had the computer, and has chosen **Take out** for the person
  ([What the lost computer did](user-guide.md#what-the-lost-computer-did)). Nothing about it goes into
  the moderation log: the room's own log shows it as "the server removed dave"
  ([protocol.md](protocol.md#a-computer-that-was-lost-protocol-60)).
- Every verified change shows in the room as an event line ("alice added carol", "the server
  removed dave", "erin (manager) added themselves"), so every addition is visible to every
  member.
- A client that finds the log changed behind its back (an entry without a valid signature, a
  rewritten entry it verified before, a shorter log than it saw, or a key that does not match
  its pin) shows "This room's member list was changed on the server" on the room and its
  Members page and signs nothing more for that room.
- Creating an encrypted room without joining it works as for any invite room: the admin
  manages it from the Admin section and its Members page.
- **Epochs.** Every log entry starts a new epoch, and the server accepts a message only in the
  current one ("Room key is out of date" otherwise; the client then sends it again with a new
  chain). So a removed member gets no key for anything sent after the removal, and an added
  member gets the chains of its first epoch on and none before (From join).
- **Full history in encrypted rooms** (protocol 20): the member who adds someone hands them
  every older room key it holds, and any member online answers the newcomer's requests for the
  rest, so the newcomer reads the room's earlier messages as members' clients come online. A
  message whose key no online member holds waits until one connects. The keys go out newest first,
  some in each frame (#79), so with thousands of them the client that added somebody should stay
  online for some seconds: what it had not sent when it is closed, the newcomer asks others for.
  The server stores these
  forwarded keys only for Full history rooms, and the clients check every one against the
  member list; forwarded keys give access, but every message is still verified against its
  real sender. From join encrypted rooms never forward anything.
- **Keys from a database row.** A row added to `room_members` behind the log lets the server
  serve that account the room's history and its envelopes, but the log does not name it, so no
  envelope has a wrap for it and no member's client re-seals a chain to it: it opens nothing.

**The default room.** On startup, a server whose `rooms` table is empty creates `#general`
("General discussion", room ID `1` on a new database), makes every existing account a member, and
logs `Created default room #general`. Once any room exists it creates nothing, so an admin who
renames or deletes `#general` keeps that change across restarts, as long as another room
remains. A room the server creates has no creator (`rooms.created_by_user_id` is `NULL`).

**Room types.** A room takes text, voice, or both; existing rooms and new rooms default to both.
A voice-only room refuses chat messages, a text-only room refuses voice joins ("voice is disabled
in this room"), and making a room text-only removes everyone from its voice.

**History** is paged by message ID: the newest page is fetched with cursor `0`, older pages with
the oldest loaded message ID. Room management (create, rename, delete) is admin-only; deleting a
room removes its history.

## Admin Actions

An admin is an account holding the `admin` server role. The server checks the role and the rules
below in the database for every request, in the same statement as the change. Since protocol 47
(#113) roles can hold **Kick people**, **Ban people**, **Rename people** and **Manage roles**: what
their holders may do, and to whom, is in [Rank](#rank).

- **Role:** an admin can grant and revoke the admin role. The account's connected sessions learn
  it at once and show or hide the admin controls without reconnecting. Nobody can revoke their
  own role, and the server always keeps at least one admin.
- **Rename:** an admin, or a holder of **Rename people**, can rename an account and lock its name.
  While it is locked, the account signs in under that name whatever display name its client asks
  for, so the next connection does not undo the rename. The name can be unlocked again. The account
  then keeps it until its user changes their display name or asks for it again (above).
- **Kick:** ends every session of an account. Its client tells the user, with the reason, and does
  not reconnect by itself until the user presses **Retry now**. Admins cannot kick themselves or
  another admin (revoke the role first).
- **Stop video** (protocol 58, #230): ends an account's camera and screen share and keeps it from
  sharing either for ten minutes, in every room and from every device; voice and chat go on. The
  rules are those of a kick, and whoever may kick someone may do it. The person is told that a
  moderator did it, the reason if there is one, and when they can share again. It also works on
  someone who shares nothing at that moment. Another stop starts the ten minutes again, and nobody
  can end them early. The server keeps them in memory: a restart forgets them.
- **Ban and unban:** a ban ends every session of the account and refuses its sign-in ("This
  account is banned from this server", with the reason); its client does not retry. The same
  rules as for a kick apply. An admin may leave the reason out; a holder of **Ban people** must
  give one (blank or invisible characters do not count). A ban of a banned account replaces the
  reason. An unban lets the account sign in again; its reason is optional for everyone and goes
  to the [moderation log](#moderation-log) only. The person is told the reason of a kick or a
  ban, never who did it. Bans are per account,
  so on an Open server a banned person can connect again with a new identity key as a new
  account. Closing sign-up ([Invite only or Invite + approval](#registration), protocol 25)
  stops that: a new key then needs a code.
- **Bans and encrypted rooms** (protocol 32): a ban also removes the account from every
  [encrypted room](#encrypted-rooms) it is a member of, in the same transaction: the server
  writes its removal into each room's member list ("the server removed dave"), and the other
  members' messages from then on carry no key for it. If a room's member list is damaged, or
  the room is busy with another change to the database, that room keeps the account but the
  ban still goes through; the Admin section then names those rooms under the account's row
  ("These encrypted rooms still list them: …"). Banning the account again retries them. An
  unban does not add the account back to any room: someone has to invite it again, and in a
  Full history room it then reads the room's history like any new member.
- **Bans and encrypted rooms' managers** (protocol 33): a ban also takes the account out of the
  managers of every encrypted room that names it as one, also rooms it manages without being a
  member ("the server removed dave as a manager"). It removes the last manager too, leaving the
  room with no manager ([Encrypted Rooms](#encrypted-rooms)); the ban's result says how many
  rooms changed ("no longer a manager of 2 encrypted rooms (1 now with no manager)"). Members'
  clients accept this removal only from the server, only for someone who is no longer a member,
  and nothing proves it came from a ban: a server that is not honest can take any manager away
  this way, in the open, which freezes who joins a room but lets it read nothing and add no
  one.
- **New account for an old one** (protocol 62, #467): puts the account that somebody made after
  losing their old one in the place of that one; [below](#a-new-account-for-an-old-one).
- **Damaged member lists** (protocol 35, #196): an encrypted room whose stored member list
  does not replay (an entry that no longer verifies, a gap, or a head that does not match, for
  example after a bad restore) refuses every change to its members. **Member logs**, under
  Removed files in Server settings, shows such rooms after **Check member logs**: which version
  fails and why, and the last version that still replays. **Truncate log to version N…**, behind
  a confirmation, deletes everything after that version: the later changes to the member list,
  the room's keys and encrypted messages of those versions, and its voice; the room's members,
  managers and access go back to what they were at version N. Members whose app had seen a
  later version see "This room's member list was changed on the server" for the room; the
  others carry on after restarting their app. Operators without an admin can run
  `deploy/sql/truncate-room-log.sql` (see [deploy/README.md](../deploy/README.md)).
- **Video settings** (protocol 36, schema migration 20): admins switch camera video and screen
  sharing on and off for the whole server and set how many streams a room and the server may
  have (0 allows none), the total video bandwidth the server sends (0 for no limit), and each
  kind's bitrate, width, height and frame rate caps (defaults: both on, 10 per room, 32 per
  server, 100 Mbit/s in all, camera 1500 kbit/s at 1280×720 and 30 fps, screen 3000 kbit/s at
  1920×1080 and 30 fps). Turning a kind off ends its running streams at once; lower caps reach
  running senders within a second; lower stream limits refuse only new starts. The settings are
  stored in the database; a change made there with SQL applies at the next server start. The
  operator's `HAYCHAT_VIDEO_*` variables ([server-configuration.md](server-configuration.md))
  cap what the admin settings can allow. Admins see the server's current video load (streams,
  viewers, the bandwidth in use against the total, and whether the total lowers streams) under
  the Video settings (protocol 37, #237); nobody else can ask for it.

### A New Account for an Old One

Whoever lost their only computer makes a new account and tells an admin, best in a call where the
admin hears or sees that it is them. The admin then puts the new account in the place of the old one
(protocol 62, schema migration 40, #467). Only admins can, and no role gives the right. Everything
happens in one transaction: when a part is refused, nothing has changed.

- **The old account is banned**, with everything a ban does (above), with the reason "You have a new
  account on this server". It is called "bob (old)" from then on and is no admin any more. It keeps
  its other roles, its rooms that are not encrypted, and its messages, which stay under its name.
- **The new account gets**, besides what it has: the old one's name, with the lock if either had one;
  its roles, and its being an admin; and its place in every room that is not encrypted, so also what
  its roles and those rooms allow. If the old one was [restricted](#restricted-accounts), so is the
  new one, and if not, not; an admin never is. It is online meanwhile and has all of it at once.
  In a room with From join history it joins now, and sees what is written from now on.
- **Encrypted rooms** are left to do: the server cannot let anybody in. The result names each and who
  can add the person there: the managers, or every member of a Member invite room. Where the admin
  is one of them, the result has the button. The new account manages none of these rooms until
  somebody makes it a manager there. An account that was banned before left its encrypted rooms then,
  and the server cannot say which they were: the preview and the result say so, and the person has to
  tell.
- **Invite codes** that the old account made still work, with the roles they give, as after any ban.
  The preview and the result say how many, and an admin can revoke them under **Invites**.
- **Once.** While it is banned, an account that has a new one cannot get another. The refusal names the
  one it has, whose row is the right one then. After an unban it works again.
- **What stays as it is:** the server tells nobody that the two are one person. Contacts compare the
  new account's safety number like anybody's, and the conversations with the old one stay with it.
- **An admin's account** can be replaced too; the admin sees before that the new account will be an
  admin. Nobody can do it to the account they are using, so one admin is always left. The new account
  may be one's own. When the only admin lost their account, the operator helps first: see
  [deploy/README.md](../deploy/README.md#the-only-admin-lost-their-account).
- **Before the click** the admin sees what would change. If something changed meanwhile, the change
  goes by what is true then, and the result says what was done.
- **Undoing it** takes the usual steps: unban the old account, and take the roles from the new one by
  hand. The old one still has its roles, but not its admin role, its old name or its encrypted rooms.

## Roles and Permissions

Since protocol 23 (schema migration 11, #95) a server has **roles**: named sets of permissions
that admins give to accounts. An account's permissions are the union of its roles' permissions.
The permissions are fixed in code; there are no custom ones.

| Permission | What it allows | Who can hold it |
| --- | --- | --- |
| **Manage rooms** | Create, edit and delete rooms (also encrypted ones: create and change their access) | Any role |
| **Manage room members** | Add and remove members of invite rooms, see every room in the Admin section | Any role |
| **Create invites** | Create invite codes (see [Registration](#registration)) | Any role |
| **Approve sign-ups** | Accept or decline sign-up requests, and see every account | Any role |
| **Manage roles** | Create, edit, order and delete the roles below one's own, and give them to people who rank below (protocol 47, see [Rank](#rank)) | Any role |
| **Kick people** | End the sessions of people who rank below (protocol 47), and stop their video for ten minutes (protocol 58) | Any role |
| **Ban people** | Ban and unban people who rank below, always with a reason for a ban, and see why accounts are banned (protocol 47). A ban also takes the person out of every encrypted room, and an unban does not bring them back | Any role |
| **Rename people** | Rename people who rank below, and lock the name (protocol 47) | Any role |
| **Manage messages** | Delete the messages of people who rank below, in every room the account is in (protocol 45, see [Deleting other people's messages](#deleting-other-peoples-messages)), and handle reports on those (protocol 48, see [Reported messages](#reported-messages)) | Any role |
| Manage sign-up | Set the registration mode | The admin role only |

- `admin` is the **built-in role**. It holds every permission and cannot be renamed, deleted or
  given fewer permissions. Every admin guard stays keyed to it (nobody revokes their own admin
  role, the server keeps an admin, admins cannot be kicked or banned). It is given and taken
  with **Make admin** and **Remove admin** as before.
- Making and removing admins, restricting accounts, the registration mode, removing single files,
  storage, the video settings, member logs and the moderation log stay with admins; no permission
  gives them.
- A server keeps at most 32 roles. Role names are 3 to 32 characters, without hidden ones
  (see [Display Names](#display-names)), and unique (`admin` included).
- The server checks every permission in the same statement as the change, so a role changed in
  between cannot slip through. Clients only use the permissions to decide which controls to
  show.
- Every account lists the roles. A created, edited or deleted role reaches every connected
  session at once, an account given or denied roles shows its new roles to everyone, and an
  account whose permissions changed learns its new set without reconnecting.

### Rank

Since protocol 47 (schema migration 25, #113) the order of the roles is a **rank**. The role at the
top of the list ranks highest; `admin` is always first, alone, and cannot be moved. No two roles
share a place. An account ranks by its **highest** role, and an account without roles ranks below
every role.

**Acting on people.** Kick, stop video, ban, unban, rename, giving and taking roles, and deleting someone's
messages need the permission **and** a rank above the other account's:

- Someone of the same rank is out of reach, and so is an admin. So are you yourself.
- Admins are not bound by this. They keep the rules above: no kick, video stop or ban of another
  admin, and the server always has an admin.
- A holder of Ban people may also lift a ban that an admin or somebody above them made, as long as
  the banned person ranks below them, and may ban such a person again with another reason. A ban
  carries no rank of its own; the moderation log keeps both.
- A person whom the account may not see (it is [restricted](#restricted-accounts)) is refused as
  if they did not exist.
- A ban also stops what the account had asked for just before, if the server has not done it yet:
  such a request counts as one from somebody without permissions, without a rank and in no room.
- One session can kick, ban, unban and stop video 30 times a minute in all; the rest is refused
  ("Too many kicks, bans and video stops at once; wait a minute"), so that nobody floods the
  moderation log.

**Managing roles** without being an admin (**Manage roles**):

- Only roles strictly below one's own rank can be edited, moved, deleted or given, and a role can
  only be moved to a place below one's own rank. A new role starts at the bottom.
- Only permissions one holds can be put into a role, or taken out of it. So taking a permission out
  of a role needs holding it, because the person could not put it back, while taking a whole role
  away from somebody needs only the rank.
- An edit or a delete that would change what somebody of the same or a higher rank may do is
  refused ("This would change what someone who does not rank below you may do"). That happens when
  they hold the low role as well. An admin does it, or the role is taken from them first.
- A role can only be given by someone who has everything it gives: its server permissions, what it
  is granted in each room, and, for a [Role room](#room-permissions) it opens, membership there or
  Manage members.
- Nobody changes their own roles, neither up nor down.
- Room permissions keep their own rule (nobody grants a room permission they do not hold there) and
  are not limited by rank.

A server upgraded to migration 25 keeps the order its roles were shown in, and roles that shared a
place are put one after the other. Nobody gains anything: the order does nothing until an admin
gives a role one of the new permissions, and copies of them that were written into a role with SQL
earlier, when they had no effect, are cleared.

### Moderation Log

Every action on an account or a role is kept: who did it, to whom, when, the reason, and what
changed. That covers making and removing admins, renames, kicks, video stops, bans, unbans,
restrictions, new accounts for old ones, and creating, editing, moving, deleting and giving roles, by
admins and by everyone else.

- An entry is written in the same statement as the change, or in the same transaction (a new account
  for an old one, which is one entry about both), so nothing happens without its entry and
  nothing is logged that did not happen. A refused request leaves none, and neither does one that
  changes nothing, except a kick, a video stop or a ban.
- Names are kept as they were at the time, also when the account is renamed or the role is deleted
  later. The entries hold no message text, invite codes or keys.
- Admins read it in Server settings → **Moderation log**, newest first, all of it or one person's
  part: what was done to them, or what they did. Nobody else can. Holders of
  Ban people see each ban's reason, when it was made and by whom in the list of accounts.
- A ban's entry names the encrypted rooms that could not be changed and still list the account, so
  an admin sees them also when somebody else made the ban. It stays as it was: banning the account
  again retries those rooms and writes a new entry, which names what is left.
- Becoming an admin with `HAYCHAT_ADMIN_PUBLIC_KEY` is logged once, when the key claims an account
  without a key that holds the admin role, with "an operator" as who did it.
- The roles that an invite code gives a new account are logged when the account is made, as given
  by whoever made the code ("an operator" for one made in SQL). A code without roles leaves no
  entry, and the entry does not say which code it was; the list of invite codes does. Sign-ups
  before protocol 51 are not in it.
- It is kept for good: nothing deletes entries, like the log of [removed files](#moderation).
- What an operator changes with SQL is not in it, unless a helper from `deploy/sql` made the change
  (`make-admin.sql` and `set-restricted.sql` write their entry, with "an operator" as who did it);
  see [deploy/README.md](../deploy/README.md#changing-accounts-and-roles-with-sql). Decisions on
  sign-up requests are in the list of requests, removed files and deleted messages in the removal
  log and the server's log, not here.

## Registration

Since protocol 25 (schema migration 13, #43) a server has a **registration mode**, which only
admins change (from the client, or `deploy/sql/set-registration-mode.sql`):

| Mode | A new key |
| --- | --- |
| **Open** (the default; upgraded servers start here) | Gets an account at once. A client may still ask for the sign-up screen (**I have an invite code**, **Use an invite code**, or an invite link) to use a code that gives roles or a room. |
| **Invite only** | Needs a valid invite code. |
| **Invite + approval** | Needs a valid invite code and a written reason (1 to 500 characters); that makes a **sign-up request**, which an account with Approve sign-ups accepts or declines. A code created with **Skip approval** signs up at once and needs no reason. |

- **Signing up** happens inside the encrypted session: a key without an account is told to
  sign up instead of being signed in, and only then sends its code, so neither the server's
  answer nor the code can be read on the network. A session gets 5 attempts and 10 minutes
  (`HAYCHAT_SIGN_UP_SECONDS`); the client keeps the form when the time is over.
  Every invalid code (unknown, revoked, expired or used up) gets the same "This invite code is
  not valid". The account takes the name the client signs in with; a name already in use is
  refused as at sign-in.
- **Per-address limits** (#105): one network address may have only 8 sessions signing up at
  once, starts and code attempts come from a bucket of 30 that refills at 10 a minute, and in
  Invite + approval mode it may make 10 requests an hour. Past a limit the client is told so,
  for example "Too many sign-up attempts from your network; try again later". Everyone behind
  one NAT or proxy shares an address; operators change the limits with the
  `HAYCHAT_REGISTRATION_IP_*` variables
  ([server-configuration.md](server-configuration.md#sign-up-limits)). A separate limit covers
  every connection, signed up or not
  ([server-configuration.md](server-configuration.md#handshake-limit)).
- **Invite codes** are 32 symbols (20 random bytes, shown as `XXXX-XXXX-…`; dashes, spaces and
  case do not matter). The server shows a code once, when it is made, and stores only its hash.
  A code has a note, an optional expiry, an optional use limit, and can be revoked. A use counts
  when a sign-up or a request is accepted; a declined request does not give it back. A code for
  a room is revoked by itself when the room is deleted, made Public or turned into a Role room
  (#164): it could no longer sign anyone up. Making the room invite-only again does not bring
  the code back; make a new one.
- **Who makes codes:** holders of Create invites. Codes from accounts other than admins are
  plain (no roles, room or Skip approval), expire within 7 days, and at most 25 can be usable at
  once; those accounts list and revoke only their own. Admins list and revoke every code, and
  only admins attach roles (never `admin` itself), a room, or Skip approval. An operator without
  an admin yet prints a code with `deploy/sql/create-invite.sql`.
- **Invite links** carry the server's address, the code and the server's identity key:
  `haychat://HOST:PORT/invite/CODE?key=SERVER_KEY`. The client pins that key, so the code only
  ever goes to that server, and it refuses a link whose key differs from the one it already
  pinned for the address. Opening a link never signs up by itself; the client asks first.
- **Requests:** one per key. Approvers see a count of waiting requests as a badge (no pop-up)
  and approve or decline them, with an optional reason that the applicant is shown. Approval
  creates the account at the applicant's next sign-in, or at once while they are still waiting
  in the client, with the code's roles and room. A declined applicant sees the decision and its
  reason, and is not retried until they ask. A room code's request cannot be approved once its
  room is deleted, made Public or turned into a Role room ("The room this invite was for is no
  longer available"). If that happens after the approval, the applicant's sign-in makes no
  account: the server declines the request with the reason "The room this invite was for is no
  longer available; ask for a new invite".
- `HAYCHAT_ADMIN_PUBLIC_KEY` may always sign up, in every mode, unrestricted and without
  approval, so a fresh server can start closed.

## Restricted Accounts

An account that signs up with a **room code** (an admin's code for one unencrypted Member invite
or Admin invite room) is **restricted** to that room:

- It joins only that room (and the Role rooms of the code's roles), never Public rooms: not at
  sign-up, not when a room is created Public or made Public, and not as the default room.
- Only holders of Manage members in a room (admins included) can add it there ("Only a member
  manager can add this restricted account"), and the encrypted member log follows the same rule.
- It sees, and exchanges direct messages with, only accounts it shares a room with and admins;
  only those accounts, admins and approvers see it. The user list, presence, account changes and
  key changes are filtered that way for each recipient, and when a membership change alters who
  shares a room with it (including a room it is in made Public), the affected sessions get a
  fresh user list. A new account appears in other clients' lists with its Restricted badge at
  once. A direct message without a
  shared room is refused ("You no longer share a room with this person"); history from before
  stays readable.
- It cannot tell an account it may not see from one that does not exist (#103): asking for that
  account's encryption key, sending it a direct message or a file, or marking a conversation
  with it read gets the same answer as for an account ID that was never used. Only a peer it
  already has a conversation with gets "You no longer share a room with this person". Keys stay
  available for accounts the server already shows it, including the authors of room messages it
  can read, so it can check their signatures, and, in an encrypted room it is in, everyone the
  room's member list history names (who added or removed whom, the managers) and whoever sent
  or passed on a room key meant for it, so the room keeps working on a new device even after
  those people have left. Every account that may ask for a key this way also hears at once
  when that key changes (#190), by the same rule, so a restricted account learns of a new key
  of, for example, an old conversation peer it no longer shares a room with. Presence and
  account changes still reach it only for the accounts it shares a room with and admins.
- Voice participants: a room's participant list goes only to the room's members, and only
  members can be in its voice. Removing an account from a room (by a member manager, by
  leaving, through a role change or a room edit) takes it out of the room's voice first, so a
  restricted account sees only room mates in voice, and the list it gets after a removal no
  longer names the removed account. Nothing more is hidden there; the server's tests pin this.
- An admin can lift the restriction (**Lift restriction** in the Admin section), which joins the
  account to every Public room. A room code cannot target an encrypted room yet, because the
  server cannot sign the room's member list.
- An operator can restrict an account or lift its restriction with SQL:
  `deploy/sql/set-restricted.sql` (`psql -v account=NAME -v restricted=true|false`), which also
  joins a lifted account to every Public room, or a plain `UPDATE users SET restricted = ...`.
  No restart is needed (#116): a trigger (migration 18) notifies the running server, which
  applies the change exactly as it applies an admin's, so the account's sessions and everyone's
  user lists follow at once and a lifted account joins the Public rooms. The server reads the
  restricted accounts again whenever its listener reconnects to the database, so a change made
  while that connection was down is not lost. A plain `UPDATE` made while the server is stopped
  joins no Public rooms; the helper does.

## Changes Made in the Database

An operator can change accounts and roles with SQL, for example `deploy/sql/make-admin.sql`
([deploy/README.md](../deploy/README.md#changing-accounts-and-roles-with-sql)). A running server
applies such a change at once (#75, schema migration 23): a trigger notifies it, it reads the
changed rows again, and it sends the connected clients exactly what the same change by an admin
sends. Nobody has to reconnect.

- **Roles:** a role given, taken, made, edited, moved (`server_roles.position`) or deleted reaches
  the account and everyone's user lists, the account joins or leaves the Role rooms its roles
  open, and its room list shows what it may do now.
- **Bans:** the account's sessions end with the ban's reason, and it leaves every encrypted
  room as after an admin's ban (see [Admin Actions](#admin-actions)). A room whose member list
  cannot be changed is named in the server's log; banning the account again from a client
  retries it.
- **Names:** a rename and a name lock reach everyone. A name set without the lock stays until its
  user changes their display name or asks for it again (see [Display Names](#display-names)).
- **Restrictions** have worked this way since migration 18
  ([Restricted Accounts](#restricted-accounts)).

The server compares every notified row with what it last told clients, so its own changes, which
fire the same triggers, are not announced twice. When its connection to the database's
notifications was down, it reads all accounts and roles again and announces only what differs.

## Room Permissions

Since protocol 24 (schema migration 12, #96) each room says what its members may do. The
permissions are allow-only: nothing denies one, and a member may do what the room's **Everyone**
grant or the grant of any of their roles allows. Membership still decides who sees a room at all.

| Room permission | What it allows | Everyone, by default |
| --- | --- | --- |
| **Send messages** | Post chat messages, plaintext or sealed | Yes |
| **Speak in voice** | Be heard in the room's voice; without it you join and listen, and the server drops your audio | Yes |
| **Manage members** | Add and remove members (not in Public or Role rooms) | No |
| **Edit room** | Change the name, description and type, and the room's permissions | No |
| **Attach files** | Upload files to the room and send them with messages, together with Send messages (protocol 27) | Yes |
| **Share camera** | Send a camera stream in the room's voice (protocol 36; the server relays video since V-B, the app's video comes later) | Yes |
| **Share screen** | Share a screen in the room's voice (protocol 36; the server relays video since V-B, the app's video comes later) | Yes |
| **Manage messages** | Delete the messages of people who [rank](#rank) below, in the room (protocol 45), and handle reports on them (protocol 48) | No, and Everyone cannot have it |

- Server permissions count in every room, member or not: **Manage room members** gives Manage
  members, **Manage rooms** gives Edit room, **Manage messages** gives Manage messages (which
  still needs membership to be used), and admins hold every room permission.
- **Edit room** does not cover the access mode, the access roles or encryption, and not deleting
  the room: those stay with **Manage rooms**.
- A room's permissions are changed by holders of Manage rooms or the room's Edit room, and no one
  can add or take away a bit they do not hold themselves (Manage rooms counts as holding Send
  messages, Speak in voice, Edit room, Attach files, Share camera and Share screen, but not
  Manage members or Manage messages). Only roles other than admin get grants.
- **Manage messages** is given to roles only. The server refuses it in the Everyone grant, also
  from an admin: a room whose every member may delete everyone's messages is never meant. Written
  into `rooms.everyone_permissions` with SQL it gives nobody anything, and the next save of the
  room's Permissions page removes it.
- A grant counts only while its holder is a member: a member who leaves keeps the role but loses
  what the room granted it.
- The server checks every permission in the same statement as the change (a post, a voice join,
  an add or a removal, an edit), sealed messages in encrypted rooms included. In an encrypted
  room, adding someone needs Manage members there (or membership of a Member invite room) as
  well as a valid signature in the member list.
- Every room list carries your own permissions in each room, and a change to a grant, a role or
  the admin role sends a fresh list to everyone it concerns at once, so composers and voice
  follow without a reconnect. A room that existed before the migration grants everyone Send
  messages and Speak in voice, so nothing changed for it. Schema migration 15 (protocol 27) gave
  every existing room's Everyone grant Attach files too, so files work everywhere until a
  manager takes it away, and schema migration 19 (protocol 36) Share camera and Share screen.

## Attachments

Since protocol 27 a message, in a room or a direct conversation, can carry up to four files, with
or without text (`docs/plan/2026-11-19-file-attachments.md`; the wire format is in
[protocol.md](protocol.md#attachments), and how to attach and save files in the
[user guide](user-guide.md#files)). The client never runs a file and never hands one to another
program. It decodes a file only to show it as a picture, and only in a process of its own that can
do nothing else ([Pictures](user-guide.md#pictures)).

- **Sending.** A file is uploaded to the conversation first and then named in the message, and
  the server binds it to that message in the statement that stores it. In a room this needs
  **Send messages** and **Attach files**, checked when the upload begins and again when the
  message is stored, so taking Attach files away also stops a file that was uploaded before; in
  a direct conversation, the same recipient rules as a message (a restricted account only to
  people it shares a room with). A file uploaded to one conversation cannot go to another, and
  a file goes with one message only. An encrypted room takes only encrypted files, and a
  plaintext room only plaintext ones.
- **Encryption.** In encrypted rooms and encrypted direct conversations the client encrypts the
  file before it uploads it, and the file's key, name and type travel inside the encrypted
  message: the server stores only ciphertext padded to a coarse size, and learns the sizes, how
  many files a message has, and who uploads and downloads them. In plaintext conversations the
  sender signs each file's hash, size, name and type with the message, so neither another
  account nor the server can swap a file. The direct message **Send without encryption** switch
  covers the files too.
- **Who may download.** Whoever may read the message may download its files: room members (in a
  From join room, only files of messages sent after they joined) and the two sides of a direct
  conversation (a restricted account keeps them after its shared rooms are gone, as it keeps
  the history). Admins have no way around that, as for history. A removed member cannot fetch
  more files; files already saved stay where they were saved. The uploader may download a file
  that is not on a message yet. The client checks every file against the message (hash, and
  for encrypted files every piece and the padding) before it keeps it, and otherwise deletes
  it: "This attachment was changed on the server".
- **Limits.** Per file (25 MiB by default), per account stored (1 GiB) and uploaded per hour
  (512 MiB), optionally for the whole server, and a free-disk reserve; see
  [server-configuration.md](server-configuration.md#attachments). The server announces the
  per-file limit and the account quota at sign-in, and the client refuses a file that cannot
  fit before it uploads; the server checks every limit again. An upload reserves its size
  when it begins, so two at once cannot overshoot the quota.
- **What is kept.** A file stays as long as its message, or somewhat longer when the message was
  [reported](#reported-messages) before its sender deleted it. A file uploaded but never sent is
  deleted after `HAYCHAT_ATTACHMENT_PENDING_HOURS` (24 by default), a stalled upload after an
  hour without data, a cancelled one after an hour, and the files of a deleted room within an
  hour of the deletion (never before their upload is an hour old). An upload whose client quit or crashed is not resumed: the
  client uploads the file again. Accounts are never deleted, so their files are not either.

### Moderation

Since protocol 28 admins look after the server's storage and can remove any file
([protocol.md](protocol.md#attachment-moderation-protocol-28)). This is for admins only, like
kick and ban: no role permission grants it, and the server checks the admin role in the
statement that reads or changes. In the client: **Remove attachment…** in a file card's
right-click menu, and **Storage** and **Removed files** in Server settings after the Admin
section (see the [user guide](user-guide.md#removing-files-and-storage)).

- **Storage use.** An admin sees the bytes stored on the server, the configured capacity, the
  free space on the server's disk, and the 100 accounts that store the most, with their file
  counts. Removed files count toward nothing; uploads in progress count with the size they
  reserved. Files kept for a [report](#reported-messages) are in the total and in what the capacity
  allows, but not in the figure of the account that sent them, nor in its quota.
- **Removing a file.** An admin may remove any finished file, including their own: the file is
  deleted from the server's disk, its message stays and shows "Attachment removed by an admin"
  where the file was, nobody can download it again, and it stops counting toward its owner's
  quota. A download in progress is cut off with the same sentence. (Files that went another way
  say so: "This file is no longer on the server", "The message with this file was deleted", or
  "Attachment removed" after an operator's removal.) The message's signature still verifies,
  because the server keeps everything the sender signed. An optional reason (at most 500 bytes)
  is written to the server's log with the file, the admin and the owner.
- **The removal log** (protocol 29). Every removal is also kept in a log on the server, with its
  reason: when, whose file, who removed it (an admin, since protocol 45 also a holder of Manage
  messages who deleted its message, or "an operator" for a removal made with SQL), where (the
  room, or a direct message), and the file's name unless it was encrypted (the server never sees
  an encrypted file's name). Admins, and only admins, see it as **Removed files** in Server
  settings, newest first, with **Load more** for older removals. Entries are kept for ever,
  also those of a room that was deleted, unless the operator lets them go after a number of days
  (`HAYCHAT_ATTACHMENT_REMOVAL_LOG_DAYS`,
  [server-configuration.md](server-configuration.md#attachments)). A removal before protocol 29 is listed without a reason,
  which was only in the server's log then.
- **Who is told.** Everyone who may read the message hears of the removal at once: the room's
  members who may read it, or the two sides of a direct conversation, or for a file that was
  never sent, its owner.
- **Without a client.** An operator can list usage and remove a file with SQL
  (`deploy/sql/attachment-usage.sql`, `deploy/sql/remove-attachment.sql`, see
  [deploy/README.md](../deploy/README.md#attachment-storage-and-removing-files)). The file is
  then deleted by the server's hourly pass, and clients see the removal on their next history
  fetch. The removal log lists it as removed by an operator, with the reason the operator gave.

## Direct Messages

Any two accounts on a server can message each other directly. Direct messages belong to that one
server: they are stored in its `direct_messages` table, survive restarts, and are paged like room
history. Since protocol 17 they are end-to-end encrypted whenever both sides can: the server
stores an envelope it cannot open, and verifies its signature against both accounts' identity
keys before it does. A message to someone who cannot receive encrypted messages goes out only
through **Send without encryption**; it is signed, and the server can read it, like every message
from before protocol 17 (see [protocol.md](protocol.md#encrypted-direct-messages-protocol-17)
and the [user guide](user-guide.md#encrypted-direct-messages)). A sent message is delivered to
every connected session of both the sender and the recipient; a client shows its own message
only when the server echoes it back with the stored ID and timestamp.

## Editing and Deleting Messages

Since protocol 30 (#76) the author of a room or direct message can edit and delete it, and an
admin can delete any room message; since protocol 45 (#154) so can, with the limits
[below](#deleting-other-peoples-messages), an account with **Manage messages**. The server checks
every request in the statement that makes the change
([protocol.md](protocol.md#editing-and-deleting-messages-protocol-30)):

- Only the author edits or deletes a message, and only one they can still read: a member of the
  room (in a From join room, a message from after they joined) or one side of the direct
  conversation. The recipient of a direct message cannot delete it, and neither admins nor
  holders of Manage messages can touch direct messages.
- An edit needs what a new message there needs at the time: membership, **Send messages** and a
  room with chat (and in a direct conversation, a room shared with a restricted account). It
  changes the text only; the message keeps its files. A message takes at most 100 edits, with no
  time limit, and every version is kept for the history.
- A delete leaves a tombstone with the message's ID, so history and read markers stay as they
  were. The text, its edits and its files go (the files' downloads stop and the files are
  deleted); a delete by anyone but the author also lists the files in the removal log, with who
  deleted the message. A deleted message never counts as unread. The server keeps the bare IDs
  the message and its edits used, without any of their text, so that none of them can be sent
  again as something new (#155).
- Every author's edit and delete is signed, so the server cannot make one up. A client shows a
  deleted message as "Message deleted" when the author signed it, and as "Removed by the server"
  otherwise, which is what a delete by an admin or a holder of Manage messages looks like. The
  same shows where an operator deleted old encrypted history with
  `deploy/sql/delete-v1-history.sql`
  ([deploy/README.md](../deploy/README.md#deleting-encrypted-history-from-before-protocol-40)).

### Deleting Other People's Messages

| Who | May delete |
| --- | --- |
| The author | Their own messages, in rooms and direct conversations |
| An admin | Any room message, also in a room they are not in |
| **Manage messages** as a server permission | Other people's messages in every room they are in |
| **Manage messages** granted to a role in a room | Other people's messages in that room, as a member |

- A holder of Manage messages who is not an admin can delete only what they can read: they are a
  member of the room, and in a From join room the message is from after they joined. An older one
  is refused exactly like one that does not exist, so the refusal says nothing about it.
- They can delete only the messages of people who [rank](#rank) below them, and their own; not
  those of an admin or of someone of the same rank (protocol 47; before it, only admins' messages
  were out of reach). The rank that counts is the one at the time of the delete. For **Manage
  messages** granted in a room it is still the rank on the server, so holders of the same role can
  no longer delete each other's messages through such a grant.
- The permission covers nothing else but the [reports](#reported-messages) on such messages: no
  editing, no direct messages, and no removing a single file from a message that stays (**Remove
  attachment…** is for admins only).
- Everyone who could read the message sees "Removed by the server". Nobody is told who removed
  it, or that it was not an admin; the server's log names the account (`[Admin] Message N of user
  N in room N deleted by user N`), and admins see it in the removal log when the message had
  files.
- Encrypted rooms work the same: the delete is not signed, and the server cannot read what it
  deletes.
- The permission is checked in the statement that deletes, so one taken away a moment earlier
  does not count any more. Clients offer the delete only while they hold it, and follow a change
  at once.

## Reported Messages

Since protocol 48 (#267) anyone can report a message they can read to the people who moderate, in
rooms and direct conversations, encrypted or not
([protocol.md](protocol.md#message-reports-protocol-48); how it looks is in the
[user guide](user-guide.md#reporting-a-message)). A report is one version of one message (the text
or one edit) with its sender's signature, the key that opens it when it was encrypted, and an
optional reason.

| Who | Reports they get |
| --- | --- |
| An admin | Every report, except about their own messages |
| A holder of Manage messages in the room, as a server permission or a role's grant there | Reports on that room's messages they could delete: sent after they joined in a From join room, by somebody who [ranks](#rank) below them |
| The reported person | None, also as an admin or a moderator, and nothing tells them of one |
| A banned account | None, and it cannot file one, also when its request was already on its way |
| The reporter | None as the reporter. A reporter who is an admin or moderator sees and may close their own report |

- **Filing.** The message must be somebody else's, and the reporter must be able to read it. One
  account has at most one open report per version of a message, files 10 in an hour and has 50
  open.
- **Admins and equals.** A report about an admin goes to the other admins. Two moderators of the
  same rank do not handle each other's: whoever ranks above them does.
- **The server's only admin.** Nobody can read a report about them. It is stored for an admin made
  later, and the reporter's client says so.
- **Losing access.** The rule is applied each time, to the roles, their order and the memberships
  of that moment. Whoever loses the role or leaves the room loses the reports at once, and an
  account made an admin or moved up gets those that were open before. Reports on direct messages,
  and on a room deleted since, are for admins only.
- **Acting on one.** Deleting the message, a kick and a ban are the same actions as elsewhere,
  with the same permissions and ranks, and end up in the
  [moderation log](#moderation-log) like any other.
- **Closing.** Everyone who handles a report sees who closed it, when, and the note. A closed one
  stays closed.
- **What it holds stays.** The report has its own copy, so deleting the message (by its author, by
  a moderator, or with its room) does not change it. Files are not copied: a handler can download
  them while the server has them.
- **Files of a deleted message.** When the sender deletes a message while a report that lists its
  files is open, the server keeps the files for that report. Only a report of the original lists
  them; the report of an edit has no files, so it keeps none. For everybody else they are gone at
  once, the sender and the reporter included: the message is deleted, nobody can download them, and
  they no longer count toward the sender's quota. Whoever handles the report can still download
  them, by the rule above. They are deleted when the last open report that lists them is closed,
  when another admin [removes one](#moderation), with the room, and at the latest 30 days after the
  message was deleted, also when a report is open still.
- **An admin's own file.** The same holds when the sender is an admin and
  [removes the file](#moderation) from their own message instead of deleting it: it stays for the
  other admins who handle the report, as long as above. When another admin removes it, it is
  deleted at once.
- **When the files go with the message.** A moderator who deletes somebody else's message, from the
  report or elsewhere, deletes its files too (one that its sender had removed before stays until
  the report is closed). So does a delete that comes before the first report of the original: a
  report about a message that is already deleted brings no file back. If a report and the delete
  arrive together, the one the server stores first decides.
- **The sender is not told** that files are kept, and nothing they can ask for shows it, unless
  they are an admin. An admin who sent the message does not see their own kept files in **Storage**
  or, when another admin removes one, in **Removed files**, but two traces are left. The entries of
  **Removed files** are numbered, and the one that is left out leaves a gap: the client shows no
  numbers, but the server sends them. And on a quiet server **Used** in **Storage** goes down by
  the size of the file while **Free space** does not go up. People should know that files can be
  kept, so the user guide says in general terms that those of a reported message may be kept for a
  while.
- **How long.** A report is kept until it is closed and for 90 days after that. Then the server
  deletes the whole of it, the key included. Deleting the reported account deletes the reports
  about it at once; those it filed or closed stay, without a name.
- **What the server can read.** The key of an encrypted message that was reported lies in the
  database beside the message, so the operator can read that message from then on, also in backups
  made while the report existed. The reporter is told before they send. No other message can be
  read with it. The server's log names reports by their number, the accounts and the message,
  never the text, the reason, the note or the key.
- **Proof.** What a report proves and what it does not is in
  [the encryption design](plan/e2ee-design.md#68-reported-messages-protocol-48).

## Unread Counts

The server keeps one read marker per account and room and per account and direct conversation,
holding the newest message ID that account has read. Unread counts therefore survive a client
restart and follow the account to every device. The server stops counting at 100.

- In a room, unread means messages from other people after your marker. Before you have read a
  room at all, it means the messages from others that arrived after you joined it, so a new
  account or a new room starts with nothing unread.
- In a direct conversation, unread means the other person's messages after your marker; before
  you have read it, every message from them.
- Your own messages never count.
- The client marks the conversation you are looking at (selected, with the window focused) read
  up to its newest loaded message, when you open it and as new messages arrive, at most once per
  second. The server then tells every connected session of your account. While you look at a
  picture in its larger view, the conversation behind it is not marked: what arrives meanwhile is
  unread until you close the view.

A server upgraded to read state (schema migration 2) starts with nothing unread: the migration
gives every existing room member and both sides of every existing conversation a marker at the
newest message.

## Known Limitations

- An app's own settings (volumes, mutes, labels, voice and video settings) are not synced between
  your computers. A [settings file](user-guide.md#exporting-and-importing-settings) carries them
  over by hand.
- Only encrypted rooms are end-to-end encrypted. For every other room, access modes decide whom
  the server lets read it, not who can technically read it (the server and its operator can
  read every unencrypted room). In a Full history encrypted
  room a new member reads older messages only once a member who holds their keys is online.
- A ban that removes an encrypted room's only manager leaves it with no manager for good
  ([Bans and encrypted rooms' managers](#admin-actions)): nobody can add members to it any more
  or make anyone a manager, so its members move to a new room to invite someone. A room whose
  member list is damaged, or that another database connection holds locked during the ban,
  keeps the account (as member and manager) until it is banned again (the Admin section lists
  those rooms). A holder of Ban people who may not manage room members is told only that an
  admin has to look. Other account changes (a role, a restriction) change no encrypted room's
  member list.
- Rank limits who acts on whom, not who is let into a room: someone with Manage members lets
  anybody in, and a person let into a Role room by one of its access roles also gets what the
  room grants the roles they already hold. A room's grants are changed by its managers without
  regard to rank.
- Changes made with SQL while the server is stopped hold from its next start, but nothing
  completes them: an account banned that way stays in the encrypted rooms' member lists, and
  Role rooms keep their members, until an admin bans the account again or changes its roles.
  SQL changes to rooms, their permissions or their members, and accounts deleted with SQL, are
  not announced to connected clients at all.
- The IDs of edits deleted with their message before schema migration 23 were not kept, so the
  server cannot refuse those if someone sends them again (#155). Clients that saw the edit
  still refuse its copy.
- Repairing a damaged member list ([Damaged member lists](#admin-actions)) only truncates it:
  there is no way to keep a change after the first one that no longer verifies, and the
  messages and keys of the later versions are deleted. Members whose app had verified a later
  version cannot use the room again (it shows "This room's member list was changed on the
  server" after every restart); they need to be invited to a new room. Every member's app that
  saw the damaged list keeps the room failed until it restarts. A room whose very first entry
  does not verify cannot be repaired, only deleted. Checking every encrypted room replays every
  member list on the database worker, which other requests wait for.
- A report on a message of a restricted account that has left the room since may read "Cannot be
  checked" for a moderator who is no admin: the server gives them no key of an account they share
  no room with. An admin can check it.
- The member counts in the Admin section's list of rooms leave out accounts that signed up since
  it was last fetched, until another change to the room or reopening Server settings.
- The Admin section's search and pages work on the list of accounts, which the server still
  sends whole at sign-in; the Voice section of Server settings shows all of it at once.
- The server replaces a room's permissions as a whole and does not check what they were: of two
  managers who save at the same moment the later one wins, and its client says so.
- An approved sign-up request is deleted when the account is made, so **All** under Sign-up
  requests lists such approvals only in an app that was running when they were made.
- Bans are per account. On an Open server a banned person can come back with a new key; set the
  server to Invite only or Invite + approval to stop that.
- A few requests still tell a restricted account that another account exists by its ID (the key
  bundle fetch, a direct conversation's mark-read refusal, voice participant names in a shared
  room).
- Codes for a room that was deleted, or made Public or a Role room, before the server revoked
  them by itself (#164) still show as usable in the invite list. Nobody can sign up with them
  while the room is gone or not an invite room, but they work again if the room is made one
  before any other edit. Revoke them by hand.
- The per-address sign-up and handshake limits are kept in memory only, so a restart starts
  them over, and they see the address ENet reports: clients behind one NAT or a UDP proxy share
  them.
- Roles do not rank accounts, so kick, ban and rename cannot be delegated. Room permissions
  only allow, never deny: a room cannot take something from a role another grant gives.
- Only pictures are shown. There is no download cache on the disk: each **Save…** downloads again
  unless the picture is still in memory. A direct message with files is not queued while the other
  person's key is being fetched; it stays in the draft. The server is not a backup of its files: a
  file whose row the server keeps but whose file is gone from its disk (a database restored
  without its blob directory) shows as unavailable to the first reader who tries it, and the
  server then marks it removed, so its card reads "This file is no longer on the server" (the
  removal log says "File missing from storage", removed by "an operator"). A file removed before
  protocol 42 whose cause the database could not prove reads only "Attachment removed". While the
  blob directory looks absent or incomplete, or after 10 such marks in an hour, it marks nothing
  and the file only shows as unavailable ([protocol.md](protocol.md), Missing files).
- Room messages are end-to-end encrypted only in encrypted rooms, and direct messages only when
  both sides can (see [protocol.md](protocol.md)). The server sees who writes to whom and when.
