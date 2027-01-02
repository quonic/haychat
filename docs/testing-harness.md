# Headless Client Harness

`client --headless` runs the HayChat client without a window, so an AI agent or a shell
script can act as a user. It is the normal client binary: it uses the same `State`, actions,
encrypted transport, and network worker as the GUI, and only skips SDL. Commands go in on
stdin, one per line; results and events come out on stdout, one JSON object per line.
Diagnostics (config notes, connection errors) go to stderr, so stdout is always a clean
stream of JSON lines.

The code lives in `client/headless.odin`; its unit tests are in `client/headless_test.odin`.
To drive the real window instead (clicks, typing, screenshots), see
[GUI Automation](#gui-automation).

## Running It

```sh
odin build client -out:haychat-client
./haychat-client --headless --name alice-1 --server 127.0.0.1:12345 --config-dir ./profiles/alice
```

| Option | Meaning |
| --- | --- |
| `--name NAME` | Display name: at least 2 characters, at most 32 bytes (UTF-8), none of them hidden. Saved to the profile. Required for a new profile. |
| `--server HOST:PORT` | The profile's only server. Saved to the profile. Required for a new profile: there is no built-in default server. |
| `--config-dir DIR` | Config root for this profile, like `XDG_CONFIG_HOME` (`APPDATA` on Windows): the profile is `DIR/haychat/config.json`. Without it the harness uses your real client config. |
| `--connect-timeout MS` | How long startup waits for the first connection, 1 to 600000 ms (default 15000). |
| `--register` | Protocol 25: connect with `ClientSignInClaims.registering` set (Server settings → **Use an invite code**), for this run only. A key that already has an account signs in as usual. See [Registration](#registration). |
| `--invite-code CODE` | Sends `CODE` (`-` for none, which only an Open server accepts) as soon as `registration_required` arrives. Implies `--register`. |
| `--reason TEXT` | The reason that goes with `--invite-code` (Invite + approval mode). |
| `--offline` | Starts without connecting (#84): commands are read at once, and a profile without a name or a server is accepted. For a new profile that `key-import` is about to fill, which then connects. See [Key Backups](#key-backups). |

Options also accept the `--name=NAME` form.

A profile directory is a stable identity. Its Ed25519 identity key is created on first use, and
the server's account belongs to that key. Reuse the directory to come back as the same user; use
a new directory and a new name for a new user. Reusing a directory with a different `--name`
renames that user's account (same user ID) if the profile has signed in there before, and other
connected clients get a `presence` event with the new name. Two clients with the same name and
different directories cannot both log in (`user identity is unavailable`), and neither can a rename
to a name another account holds. Give every scripted run unique names, for example by appending a
timestamp.

`--server` makes the profile hold exactly that one server. An existing entry for the same
address keeps its pinned server key; a different address replaces the entry and its pin.

A profile with neither a saved server nor `--server` prints `connect_failed` with
`"message":"no server is configured"` and exits with code 2.

At startup the harness starts the network worker, which connects in the background exactly as
the GUI does, and waits for the selected server to sign in. Every attempt prints a
`connecting` event. An attempt that fails for a reason that can go away (the server is down or
unreachable) prints `connect_failed` with `"retryable":true` and is retried after 1, 2, 4, …
seconds, capped at 30 s. A protocol version mismatch (`failure` `ProtocolMismatch`) is retried
too, after 24 to 30 s each time, so with the default `--connect-timeout` (15 s) it is the only
attempt, and startup then ends as `Timeout` with exit code 2. Startup ends with:

- `connected`: commands are read from then on.
- `registration_required` (protocol 25): the key has no account and the server asks it to sign
  up; commands are read from then on (`register`). With `--invite-code`, startup ends after
  the server answered the code instead: `registration_result` (`pending`, `refused`), or
  `registration_result` `created` followed by `connected`.
- `connect_failed` with `"retryable":false`: a failure retrying cannot fix (the name is taken,
  the server key changed, an invalid name or identity key). `message` explains it in the GUI's
  words; exit code 2.
- `connect_failed` with `"failure":"Timeout"` when `--connect-timeout` passes first; exit
  code 2.

After that the worker keeps the session alive while the harness waits for commands. If the
session drops (for example the server restarts) the harness prints `disconnected`, and the
worker reconnects by itself, printing `connecting` and then `connected` (or `connect_failed`)
again, so an agent can `wait connected` to see it come back.

### Exit Codes

| Code | When |
| --- | --- |
| 0 | `quit`, EOF on stdin, or SIGTERM or SIGINT |
| 1 | Bad arguments, a `config.json` that cannot be read or has keys that are not valid (`{"event":"startup_failed","message":"…","failure":"ConfigUnreadable"}` is the only line, and nothing in the profile was written; #298, see [A config that cannot be read](client-configuration.md#a-config-that-cannot-be-read)), one that a newer HayChat has saved (the same with `"failure":"ConfigNewer"`; #307), a `config.json`, `account.dat`, key store or `haychat.lock` that another program has open for longer than a start waits (`"failure":"FileInUse"`; #449), an `account.dat`, key store or (on Windows) `haychat.lock` that cannot be read for another reason (`"failure":"FileUnreadable"`; #449), new keys that cannot be saved (`"failure":"ConfigNotSaved"`), no identity key could be made, or the profile has no display name (pass `--name`). Also after a start that went on with a [deletion](client-configuration.md#deleting-everything) of everything in the profile: `"failure":"ProfileDeleted"` when it is done and the next start makes a new account, and `"ProfileNotDeleted"` when something of HayChat's is left, when the `config.json` there is not known to be the deleted account's, or when that file or the mark cannot be read. `message` says what |
| 2 | No server is configured, connecting failed for a reason retrying cannot fix, or `--connect-timeout` passed (a `connect_failed` event says why) |
| 3 | Another client runs on this profile directory: `{"event":"startup_failed","message":"HayChat is already running with this profile","failure":"ProfileLocked"}` is the only line, and nothing in the profile was read or written (#81, see [One Client per Profile](client-configuration.md#one-client-per-profile)) |

Closing stdin counts as `quit`. A script that wants a client to stay online between commands
must keep its stdin open (a named pipe held open on a file descriptor, or a coprocess).

SIGTERM and SIGINT stop the harness like `quit` (#36), also with voice joined and SDL audio
open: it leaves voice, closes the session, frees everything and exits with code 0, printing
`[Info] SIGTERM received; exiting` (or `SIGINT`) on stderr. A `wait` that is running ends with
`{"ok":false,"cmd":"wait","error":"stopped by SIGTERM while waiting for KIND"}` first, and a
`sleep` ends early with its usual result. `dev/harness-lib.sh` has `terminate_client CLIENT`,
which sends SIGTERM with stdin still open and fails unless the client exits with code 0 in
time; `dev/voice-proof.sh` uses it on a client whose SDL capture device is open.

One client process per profile directory: a second one exits with code 3 (above). Two
sessions of one account need two directories holding the same identity key; copy the profile
while no client runs on it (`copy_profile FROM TO` in `dev/harness-lib.sh`). They become two devices
of the account ([Devices](#devices)).

## Commands

Blank lines and lines starting with `#` are ignored. Commands run one at a time in the order
received; every command prints exactly one result line, `{"ok":true,"cmd":"NAME",...}` or
`{"ok":false,"cmd":"NAME","error":"..."}`. Events that arrive while a command runs (for
example during `wait` or `sleep`) are printed as they arrive, before the result.

An argument that is one word may be in double quotes, which lets it hold spaces:
`voice-sink "device:Speakers (High Definition Audio Device)"`. The quotes surround the whole word
and there are no escapes. Text that takes the rest of the line (messages, reasons, names of files
to upload, passphrases) is taken as it is, quotes included.

| Command | Result |
| --- | --- |
| `status` | `connection` (`connecting`, `connected`, `retrying`, `failed`, or `none` without a server), `connected` (true when signed in), `retryInMS` (time until the next attempt while `retrying`), `serverID`, `server` (`host:port`), `userID`, `nickname`, `isAdmin` (the server's admin flag for this session, see `connected`; `account_updated` changes it), `nicknameLocked` (an admin set and locked the name), `selectedRoomID`, `lastError` (the last raw failure or disconnect reason) |
| `reconnect` | Connects the selected server again now: drops any session in progress, skips the remaining retry delay, and also restarts after a failure that stopped retrying. The outcome arrives as `connecting` and then `connected` or `connect_failed` events. |
| `rooms` | The joined rooms from the cache: `loaded`, `loading`, `rooms` (`[{"id","name","description","lastReadMessageId","unreadCount","roomType","access","historyVisibility","encrypted","logVersion","myPermissions"}]`, see [Read State](#read-state); `roomType` is 1 text, 2 voice, 3 both; `access` 1 Public, 2 Member invite, 3 Admin invite, 4 Roles; `myPermissions` (protocol 24) this account's permissions in the room, a list of `send`, `speak`, `manage-members`, `edit-room`; `historyVisibility` 1 From join, 2 Full, always 2 for a Public room). When the list is not loaded yet it is requested and arrives as a `room_list` event. |
| `history ROOM_ID [BEFORE_MESSAGE_ID]` | Requests one page of history (newest first page with no cursor, older pages with the oldest loaded message ID). The page arrives as a `room_history` event. |
| `send ROOM_ID [--attach BLOB]... TEXT...` | Sends the rest of the line to the room (protocol 27: with the finished uploads each `--attach` names; the text may then be empty, see [Attachments](#attachments)), through the same action as the GUI composer. `ok` means the transport accepted it; the message itself comes back as a `room_chat` event, and a rejection as a `protocol_error` event (protocol 24: in a room without `send` the GUI hides the composer, but the harness sends anyway so the server's `You cannot send messages in this room` shows). In an encrypted room (protocol 19) the text is sealed with this session's sender chain: the result says `"encrypted":true`, and `"queued":true` while the chain is being set up (the message goes out once the server stored its distribution; `room_queue` says so). `clientMessageID` (32 hex characters, empty while queued) is the ID the message went out with, which a `protocol_error` that refuses it repeats (protocol 42). |
| `draft ROOM_ID\|@USER_ID` | What is in the message box of a room or of a direct conversation: `serverID`, `roomID`, `peerUserID`, `text` (what refused messages gave back, one line for each), `files` (the names of the chips) and `inFlight` (how many messages to it wait for the server's answer, #329). Every send of the harness to that room or person empties it first, so ask before the next one. |
| `users` | The server's accounts from the cache, yourself included: `loaded`, `loading`, `users` (`[{"id","nickname","isOnline","lastReadMessageId","unreadCount","identityPublicKey","hasEncryptionKey","keyState","isAdmin","isBanned"}]`, ordered by nickname; `hasEncryptionKey` is whether the server holds a version 2 bundle (`encryptionKey` Current, protocol 43); `lastReadMessageId` and `unreadCount` are the read state of your conversation with that account, 0 without one; the key fields are explained under [Encryption Keys](#encryption-keys)). The list is fetched when the client connects and kept current by `presence` and `user_updated` events; when it is not loaded yet it is requested and arrives as a `user_list` event. |
| `conversations` | Your direct conversations from the cache, most recent first: `loaded`, `loading`, `conversations` (same shape as the `conversations` event). Fetched at connect; a live `direct_message` moves its conversation to the top. Requested when not loaded yet. |
| `dm USER_ID [--attach BLOB]... TEXT...` | Sends the rest of the line (and the files `--attach` names, sealed with the message) as an end-to-end encrypted direct message to that account, through the same action as the GUI's direct-message composer (protocol 17). The result carries `encrypted` (it went out encrypted) and `queued` (the account's key is not loaded yet, which also fetches it: the message waits with its files and a `direct_queue` event says when it went out, or that it went back into the draft). It is refused, with the reason, when encryption to the account is not possible (no key, a changed key, or a key the server no longer provides); use `dm-plain` then. `clientMessageID` is the ID it went out with, as for `send` (empty while queued). The stored message comes back as a `direct_message` event to every session of both users (the sender's included), and a rejection as a `protocol_error` event (`Unknown direct message recipient`, `Cannot send a direct message to yourself`, `Invalid encrypted direct message`, `Duplicate direct message`). |
| `dm-plain USER_ID [--attach BLOB]... TEXT...` | The plaintext fallback (its files are signed with it): turns on the conversation's **Send without encryption** switch through the GUI's action (accepting the first-time confirmation), sends a signed plaintext message, and turns the switch off again. Refused while encryption to the account is possible, or while its key is still being checked, which also fetches it: try again after its `user_keys` event. See [Encrypted Direct Messages](#encrypted-direct-messages). |
| `dm-history USER_ID [BEFORE_MESSAGE_ID]` | Requests one page (up to 50 messages, both directions) of the conversation with that account: the newest page with no cursor, older pages with the oldest loaded message ID. It arrives as a `direct_history` event. |
| `room-create TYPE[,OPTION...] NAME [DESCRIPTION...]` | Admins: (protocol 18 options `encrypted`, for an invite room, and `managers=ID+ID` or `managers=none`: the other managers to name; without `managers=` every admin this client sees is named, as in the form, after their keys are fetched; the room's Create entry is signed and sent when `room_created` arrives, and `room_log` reports it) asks the server for a new room of type TYPE (`text` takes chat only, `voice` voice only, `both` both; `chat` is a synonym of `text`) named NAME (one word here; a leading `#` is dropped) with the rest of the line as its description. Comma-separated options after the type (protocol 15): the access mode `public` (the default), `member-invite`, `admin-invite` or (protocol 24) `roles=ID+ID`, a Roles room whose members are the holders of those roles (`creatorJoins` is ignored; never with `encrypted`); the history `from-join` (the default) or `full` (ignored for a Public room, which always has full history); and `no-join` to create an invite room you are not a member of. For example `room-create both,admin-invite,full,no-join ops`. The result echoes `serverID`, `roomID` (0), `name`, `description`, `roomType` (1 text, 2 voice, 3 both), `access`, `historyVisibility` and `creatorJoins` once the request is out. The new room arrives as a `room_created` event (to you only; it also becomes the selected room unless you did not join it), and its members (every connected client for a Public room, only you for an invite room you joined) get `room_membership` with `joined` true and then a fresh `room_list`. The same checks as the GUI form run first: an empty or over-long name, an over-long description, or the name of a listed room is an `ok:false` result. A non-admin gets `protocol_error "Admin permission required"`. |
| `room-edit ROOM_ID TYPE[,ACCESS] NAME [DESCRIPTION...]` | Admins: sets the room's type and, with `public`, `member-invite`, `admin-invite` or `roles=ID+ID` after it, its access mode (an edit of a Roles room without `roles=` repeats the roles of its last `room_permissions`, so run `room-permissions ROOM_ID` first; a member holding only `edit-room` may change only the name, description and type) (without one it keeps the mode the client knows; the history cannot change), renames it, and replaces its description (an empty one without DESCRIPTION). Making a room Public adds every account, and each gets `room_membership` with `joined` true. Every member, you included, gets `room_edited`. Making a room `text` first removes everyone from its voice (`voice_left` "voice is disabled in this room"). A voice-only room refuses `send` (`protocol_error "Chat is disabled in this room"`), a text-only room refuses `voice-join` (`voice_join_rejected` "voice is disabled in this room"). |
| `room-delete ROOM_ID` | Admins: deletes the room and its history. Every member, you included, gets `room_deleted`; a client whose selected room it was falls back to `#general` (room 1) while it exists, otherwise to the first room. Room 1 can be deleted too; the server recreates `#general` on its next start only when no rooms are left. |
| `admin-role USER_ID on\|off` | Admins: grants or revokes the server's admin role (protocol 14). `ok` (`serverID`, `userID`) means the request went out. The answer is `admin_result`; every connected client gets `user_updated`, and the target's sessions get `account_updated` with the new `isAdmin`, without reconnecting. Refusals are `protocol_error`: `Admin permission required`, `Unknown user`, `You cannot remove your own admin role`, `The server must keep at least one admin`, `Unban the account before making it an admin`. |
| `admin-rename USER_ID lock\|unlock [NAME...]` | Admins, and (protocol 47, #113) holders of `rename-members` for accounts that rank below them: renames the account to NAME (at least 2 characters, at most 32 bytes; without NAME only the lock changes) and locks or unlocks its name. While locked, the account signs in under that name whatever its client asks for, so the target's next `connected` carries it with `"nicknameLocked":true`. The answer is `admin_result`, then `user_updated` everywhere, `account_updated` on the target's sessions, and `presence` with the new name while it is online. A name another account holds, or one that looks the same, is `protocol_error "That name is already in use on this server"`. Admins may rename themselves. Others are refused with `You do not have permission to rename people`, `You can only rename people who rank below you` and `You cannot rename yourself here`. |
| `admin-kick USER_ID [REASON...]` | Admins, and (protocol 47) holders of `kick-members` for accounts that rank below them: ends every session of the account. The target's sessions print `session_ended` (`kind` `kicked`) and do not reconnect by themselves; `reconnect` signs in again. Refused for yourself (`You cannot kick yourself`) and for another admin (`Remove the admin role before kicking an admin`; for anyone who is not an admin, `You can only kick people who rank below you`). Without the permission: `You do not have permission to kick people`. More than 30 kicks, bans, unbans and video stops in a minute: `Too many kicks, bans and video stops at once; wait a minute`. Reasons are at most 256 bytes without control characters; another one is an `ok:false` result. |
| `admin-stop-video USER_ID [REASON...]` | Whoever may `admin-kick` that account (protocol 58, #230): ends its camera and screen share and keeps it from sharing for ten minutes. A session of it that was sharing prints `video_ended` per stream with the reason, and `video-start` is answered by `video_rejected` with the minutes left and the reason. The answer (`admin_result`, `action` `stop-video`) is the same when it shares nothing. Refused like a kick: `You cannot stop your own video this way`, `Remove the admin role before stopping an admin's video`, `You can only stop the video of people who rank below you`, `You do not have permission to stop people's video`. The limit and the reasons are those of a kick. |
| `admin-ban USER_ID [REASON...]` | Admins, and (protocol 47) holders of `ban-members` for accounts that rank below them, who must give a reason (`A ban needs a reason`; the harness sends a ban without one so that the refusal shows): bans the account and ends its sessions (`session_ended` `kind` `banned`); its next sign-in is refused with `connect_failed` `failure` `Banned` (`detail` "This account is banned from this server", plus ": REASON" when there is one). Everyone gets `user_updated` with `"isBanned":true`. Refused for yourself (`You cannot ban yourself`) and for another admin (`Remove the admin role before banning an admin`; for others `You can only ban or unban people who rank below you`), like a kick. Sign-up is open, so a banned person can still connect with a new identity key as a new account. Protocol 32: the ban also removes the account from every encrypted room it is in (members get `room_log` "the server removed …"); `admin_result` names the rooms it could not change in `failedRoomIDs`. Protocol 33: and from every encrypted room's managers ("the server removed … as a manager", in the same `room_log` as the removal); `admin_result`'s message counts them ("no longer a manager of 1 encrypted room (1 now with no manager)"). |
| `admin-unban USER_ID [REASON...]` | Who may ban: lifts a ban; everyone gets `user_updated` with `"isBanned":false`, and the account can sign in again. The reason (protocol 47, optional) goes to the moderation log only. |
| `admin-bans` | Protocol 47, admins and holders of `ban-members`: asks for the bans: `ok` (`serverID`), answered by one `admin_bans` for every 500 of them (protocol 51: the client asks for the next page by itself until `hasMore` is false, at most 20 pages) (or `protocol_error "You do not have permission to ban or unban people"`). |
| `admin-new-accounts` | Protocol 62, admins: asks when the newest accounts were made: `ok` (`serverID`), answered by `admin_new_accounts` (or `protocol_error "Admin permission required"`). |
| `admin-replace-account OLD_USER_ID NEW_USER_ID [confirm]` | Protocol 62, admins (#467): asks what would change if the new account took the old one's place, and with `confirm` does it: `ok` (`serverID`), answered by `admin_replaced_account`, never by `admin_result`. The old account's sessions then print `session_ended` `banned`, the new one's `account_updated`, `room_membership` and `room_list`. Refusals are `protocol_error`, among them `This is the account you are using right now. Sign in with your new account and do it there, or ask another admin.` Both forms count as one of the kicks and bans of a minute. |
| `moderation-log [BEFORE_ID] [about=USER_ID] [by=USER_ID]` | Protocol 47, admins: asks for a page of the moderation log, newest first: `ok` (`serverID`), answered by `moderation_log` (or `protocol_error "Admin permission required"`; `Invalid admin request` for a bad cursor). Without BEFORE_ID it asks for the newest page; with the `id` of the oldest entry held, the page before it (BEFORE_ID must be 0 or more). `about=` (protocol 51) asks only for what was done to that account, `by=` only for what it did, and both together for what one did to the other; every command says it anew. |
| `roles-list` | The server's roles from the cache (protocol 23): `loaded`, `roles` (`[{"id","name","permissions","builtin","position"}]`, `permissions` a list of `manage-rooms`, `manage-room-members`, `create-invites`, `approve-registrations`, `manage-roles`, `manage-registration`, `kick-members`, `ban-members`, `rename-members`, `manage-messages`; the built-in `admin` lists them all), the highest rank first: `position` is the rank, 0 for `admin`, smaller is higher. Fetched at connect by every account; asks again when it has not arrived (the answer is `role_list`). |
| `roles-save ROLE_ID PERMISSIONS\|none NAME...` | Admins, and (protocol 47) holders of `manage-roles` for roles below their own: creates (ROLE_ID 0) or edits a role, with a comma list of permissions (`manage-rooms`, `manage-room-members`, `create-invites`, `approve-registrations`, since protocol 45 `manage-messages` and since protocol 47 `manage-roles`, `kick-members`, `ban-members`, `rename-members`; `manage-registration` is for admin only). A new role ranks lowest and an edit keeps the role's place. `ok` (`serverID`, `roleID`) means it went out; the answer is `admin_result` (`action` `role-save`, `roleID` the role, a new one's ID included) and every session gets `role_updated`. The server refuses accounts without `manage-roles` (`protocol_error "You do not have permission to manage roles"`), a taken name, renaming or reducing `admin`, admin-only permissions, and for holders of `manage-roles` a role that does not rank below them, a permission they do not hold themselves and a change to what someone of their rank or above may do (the sentences are in [protocol.md](protocol.md#role-hierarchy-and-moderation-log-protocol-47)). |
| `roles-move ROLE_ID BELOW_ROLE_ID\|top` | Protocol 47, admins, and holders of `manage-roles` below their own rank: puts a role just below another one, or with `top` just below `admin`. The answer is `admin_result` (`role-move`), and every session gets `role_list` in the new order. |
| `roles-delete ROLE_ID` | Who may edit it: deletes a role (not `admin`); `admin_result` (`role-delete`), `role_deleted` to every session, and `account_updated` to the sessions of every holder whose permissions changed. |
| `roles-assign USER_ID ROLE_ID,ROLE_ID\|none` | Admins, and (protocol 47) holders of `manage-roles` for accounts and roles below their rank: makes the list every role of the account other than `admin` (`ok` has `userID`). The answer is `admin_result` (`role-assign`); everyone gets `user_updated` with the account's `roleIds`, and the account's sessions `account_updated` with its new `permissions` when they changed. |
| `room-members ROOM_ID` | Members of the room, and admins (members or not), get its members as a `room_members` event (protocol 15); anyone else gets `protocol_error "Not a room member"`, whether or not the room exists. `ok` (`serverID`, `roomID`) means the request went out. |
| `room-add ROOM_ID USER_ID` | Adds the account to the room as its mode allows: admins in Member invite and Admin invite rooms, members in Member invite rooms. The answer is `room_member_result` (`changed` false when the account already was a member); the account, the room's members and you get `room_membership` with that `userID`. Refusals are `protocol_error`: `Public rooms include every account`, `Admin permission required` (an Admin invite room), `Not a room member`, `Room not found` (admins only; others get `Not a room member`), `Unknown user`. The harness checks none of this itself, so the server's refusal shows. |
| `room-remove ROOM_ID USER_ID` | Admins: removes the account from the room, in every mode. The answer is `room_member_result` with `added` false; the account (whose client drops the room), the remaining members and you get `room_membership` with `joined` false. Removing someone who is not a member changes nothing. Anyone else gets `protocol_error "Admin permission required"`. |
| `room-leave ROOM_ID` | Leaves a non-public room you are a member of; the answer is `room_membership` with `joined` false and your `userID` (also to the room's other members), and the room leaves your `rooms`. Refusals: `You cannot leave a public room`, `Not a room member`, and (protocol 24) `This room's members come from its access roles` for a Roles room, whose `room-add` and `room-remove` are refused the same way. |
| `room-permissions ROOM_ID` | Holders of `manage-rooms` or the room's `edit-room` (protocol 24): asks for the room's grants and access roles; the answer is a `room_permissions` event, a refusal `protocol_error "Room management permission required"`. `ok` (`serverID`, `roomID`) means the request went out. |
| `room-permissions-set ROOM_ID EVERYONE\|none [ROLE_ID=PERMISSIONS\|none ...]` | The same accounts: replaces the room's grants, the everyone grant and each role's (comma lists of `send`, `speak`, `manage-members`, `edit-room`, `attach-files` (protocol 27), `share-camera`, `share-screen` (protocol 36), `manage-messages` (protocol 45, for roles only); a role left out or given `none` loses its grant). The answer is `room_permissions`, and every member's sessions get a fresh `room_list`. Refusals: `You cannot grant a room permission you do not hold`, `Only roles can be given Manage messages` (`manage-messages` for EVERYONE), `Invalid role request` (an unknown or the `admin` role). Like the other admin commands it checks nothing the server checks. |
| `admin-rooms` | Admins: every room on the server, joined or not, as an `admin_rooms` event; others get `protocol_error "Admin permission required"`. Once listed, every `admin_room_changed` (protocol 31) fetches the list again and prints a fresh `admin_rooms`. |
| `room-log ROOM_ID` | An encrypted room's member log as this client verified it (protocol 18): prints a `room_log` event at once, then its result (`serverID`, `roomID`), and fetches what the client lacks (the whole log the first time, else what follows its verified version), which prints another `room_log` once applied. A client whose log failed fetches nothing more. Non-members who are neither managers nor admins get `protocol_error "Not a room member"`. See [Encrypted Rooms](#encrypted-rooms). |
| `room-keys ROOM_ID [fetch \| forge-forwards on\|off]` | Protocol 19: the sender chains of an encrypted room this profile holds (`chains`: epoch, sender, chain ID, start index and (#78) `unchecked` while no message of the chain has opened with it, never a key), the log's `epoch`, and how sending stands (`sending`, `sendingEpoch`, `sendingChain`, `nextIndex`, `distribution` none/sealing/sent/stored, `queued`, `inFlight`, `keysFetched`, `forgeForwards`). With `fetch` it first asks the server for the room's envelopes again (`room_key` events follow; a non-member gets `protocol_error` "Not a room member"). **Test only:** `forge-forwards on` makes this client's forwards and key answers (its own chain's re-seals too) carry a random chain key in a validly signed envelope, so a proof has a forged forward to reject (#78); `off` stops it. It changes nothing a real hostile client could not do. |
| `room-manager ROOM_ID USER_ID on\|off` | Signs an AddManager or RemoveManager entry for an encrypted room. The account's key must be pinned (the change waits for a fetch otherwise). |
| `room-access ROOM_ID member-invite\|admin-invite` | Signs a SetAccess entry (a manager who is also an admin). |
| `room-log-entry ROOM_ID add\|remove\|add-manager\|remove-manager\|leave USER_ID [unsigned]` | Builds the next entry on this client's verified head, signed by this account or (`unsigned`) with no actor and no signature, and prints it as hex (`entry`, `version`) without sending it or checking the log's rules, so a proof can insert it behind the server's back. The target's key must be pinned or named by the log. |
| `room-log-status [ROOM_ID]` | Admins (protocol 35, #196): replays the stored member log of encrypted room ROOM_ID, or of every encrypted room (no ROOM_ID), on the server. `ok` (`serverID`, `roomID`) means it went out; the answer is `room_log_status` with `roomID` (0 for every room), `checkedRooms`, `damagedRooms` and `rooms`: for one room its status, for every room the damaged ones only, each `{roomID, storedVersion, entryCount, goodVersion, failingVersion, error, damaged}` (`error` the `RoomLogError` name, `""` for none). Refusals are `protocol_error`: `Admin permission required`, `Room not found`, `This room is not encrypted`. |
| `room-log-truncate ROOM_ID VERSION` | Admins (protocol 35): truncates a damaged member log to VERSION, which must be its `goodVersion`. `ok` (`serverID`, `roomID`, `toVersion`) means it went out; the answer is `admin_result` with `action` `room-log-truncate` and `roomID`, and every member, manager and former member's client gets `room_log` (a client that had verified a later version reports `"status":"failed","logError":"Rollback"`). Refusals: `This room's member list is not damaged`, `The member list can only be truncated to the last version that replays; check it again`, `No version of this room's member list replays; delete the room instead`, and those of `room-log-status`. |
| `user-keys USER_ID` | Asks the server for the account's encryption key bundle (protocol 16). The result is `serverID`, `userID` and `requested` (false when a fetch for it was already on its way, or waits for the pause after a refused one, #285); the answer, checked and pinned, arrives as a `user_keys` event. Not for yourself. See [Encryption Keys](#encryption-keys). |
| `verify USER_ID` | Mark as verified, after comparing `safetyNumber` with the other side's: the result has the `user_keys` fields with `keyState` `verified`. In `key_changed` it trusts the key the server now offers and marks it verified, like the GUI dialog. `ok:false` ("refused in key state ...") without a pin, or while the key is missing or invalid. |
| `key-export PATH PASSPHRASE` | Writes a key backup of this profile to PATH, with the cached messages, sealed with the rest of the line: the account's passphrase, or the first one that the account gets. See [Key Backups](#key-backups). |
| `key-export-keys PATH PASSPHRASE` | The same without the messages. |
| `key-import PATH PASSPHRASE` | Replaces this profile's account with the backup's, without asking, and connects to its servers. See [Key Backups](#key-backups). |
| `key-import-gone PATH PASSPHRASE` | The same, and the computer that wrote the backup is not used any more: it is removed from the account once this one has what was sent to it. See [Devices](#devices). |
| `key-import-lost PATH PASSPHRASE` | The same, and that computer was lost or stolen after the backup was made: it is removed at once, and called lost since then. |
| `new-account NAME` | Gives this profile a new account with that name, on the same servers. A `new_account` event follows. See [New Account](#new-account). |
| `key-add-messages PATH PASSPHRASE` | Adds the messages of this account's backup that the profile lacks, and changes nothing else. A `key_messages` event follows. See [Key Backups](#key-backups). |
| `cache-stats room\|dm ID` | What the message cache's file of encrypted room ID, or of the direct conversation with account ID, holds (#85). `ok` means it was asked; the answer is a `message_cache` event with `action` `stats`, once everything cached before is on the disk. See [Message Cache](#message-cache). |
| `sync-status` | How far this client has fetched the encrypted messages of the selected server (#85). See [Message Sync](#message-sync). |
| `settings-export PATH` | Writes this profile's preferences as a settings file. See [Settings Files](#settings-files). |
| `settings-import PATH [add-servers] [take-names]` | Takes a settings file's preferences, without asking, and prints what changed. See [Settings Files](#settings-files). |
| `trust-key USER_ID` | Trust the new key: in `key_changed`, pins the key the server now offers, unverified (`ok:false` in any other state, or before the new bundle arrived). |
| `dm-lines USER_ID` | What the window shows of a direct conversation, as far as its messages are loaded (`dm-history` first): `{"ok":true,"cmd":"dm-lines","userID":7,"lines":["hello","* Bob added a device."],"devices":"2 devices: since 2026-05-12, since 2026-11-30"}`. `lines` are the rows, with `* ` before those that nobody wrote, and `devices` what the dialog that compares keys says of the other one's devices. |
| `read room\|dm ID [MESSAGE_ID]` | Marks room ID, or the direct conversation with user ID, read up to MESSAGE_ID; without it, up to the newest message loaded for that conversation (an `ok:false` result when nothing is loaded: fetch it with `history` or `dm-history` first). `ok` means the request went out (`serverID`, `kind`, `conversationID`, `messageID`). When the marker moved, every session of your account, this one included, gets a `read_marker` event; a read that moves nothing (the marker is already there) gets no answer. Not a member, or no such user, is a `protocol_error` (`Not a room member`, `Unknown user`). |
| `voice-join ROOM_ID` | Joins the room's voice on the selected server (leaving any other first). `ok` (`serverID`, `roomID`, `status` `joining`) means the request went out; the join completes with `voice_participants` carrying `"recipientJoined":true`, then `voice_status` `joined` once the engine runs. A refusal arrives as `voice_join_rejected`. See [Voice](#voice). |
| `voice-leave` | Leaves voice and stops the engine (`serverID` and `roomID` it left, 0 when it was not in voice, and the `status` after it). A file sink is closed, complete, at this point. |
| `voice-source SPEC` | What the next join sends: `tone:HZ[:AMP]` (a sine, amplitude 0 to 1, default 0.5), `file:PATH` (raw F32LE mono 48 kHz, silent after its end), `silence` (the default), `none` (listen only, #320: no microphone, nothing is sent whatever the gate, and the others see the client as muted), or `device[:NAME]` (an SDL recording device; the only way SDL audio is initialised). A name with spaces needs quotes around the whole word: `voice-source "device:Microphone (High Definition Audio Device)"`. |
| `voice-sink SPEC` | Where the next join plays: `file:PATH` (every speaker mixed into raw F32LE mono 48 kHz, silence written while nobody speaks), `null` (the default: decode and discard), or `device[:NAME]` (an SDL playback device; quoted as for `voice-source`). |
| `voice-gate vad [THRESHOLD_DB]\|ptt\|open` | Voice activity (threshold in dBFS, -100 to below 0, default -45), push-to-talk, or `open`: push-to-talk with the key held, so every frame is sent. Applies at once and to the next join. |
| `voice-mute on\|off`, `voice-deafen on\|off` | Mute closes the gate at once and deafen stops playback at once; both are then sent to the server (which shows them in `voice_participants`) and carried by the next join. In voice without a microphone `voice-mute off` is refused with the reason (#320). |
| `voice-ptt down\|up` | Presses or releases push-to-talk (local only). |
| `voice-volume USER_ID PERCENT` | How loud this client plays that user on the selected server, 0 to 200 (percent), through the same action as the Server settings slider: stored in the server's config entry for this run (the harness does not write `config.json` back) and applied at once to a running engine, otherwise from the next join. Local only: the server and the user are not told. The result is the user's setting: `serverID`, `userID`, `volumePercent`, `muted`, and what the engine applies (`engineRunning`, `engineVolumePercent`, `engineMuted`; 100 and false without an engine on that server). 100 with mute off removes the entry. |
| `voice-mute-user USER_ID on\|off` | Mute for me: this client stops playing that user's voice (frames are dropped before decoding and counted in `engine.inboundLocallyMuted`) and keeps its volume. Same result as `voice-volume`. |
| `voice-noise on\|off\|rnnoise` | Noise suppression on the microphone (#170, #171): `on` is the client's rule (RNNoise, or WebRTC's suppressor while `voice-echo on` runs or without RNNoise), `rnnoise` keeps RNNoise even behind the echo canceller. Off in the harness until a script turns it on (the GUI follows `voice_noise_suppression`, on by default). Applies at once and to the next join; `voice-stats` says what runs. See [Noise Suppression](#noise-suppression). |
| `voice-echo on\|off` | AEC3 echo cancellation of what this client plays (#171). Off in the harness until a script turns it on (the GUI follows `voice_echo_cancellation`, on by default). Applies at once and to the next join; `voice-stats` says whether it runs. See [Echo Cancellation](#echo-cancellation). |
| `voice-echo-sim DELAY_MS GAIN\|off` | From the next join, a file or null sink's playback returns into this client's capture `DELAY_MS` (20 to 400) later, times `GAIN` (above 0, at most 2), added before the input gain, like a loudspeaker next to the microphone. For echo cancellation proofs without audio devices; a device sink ignores it. The reply's `pendingRejoin` is set while an engine runs. |
| `voice-stats` | The engine's counters and the transport's voice counters; see [Voice](#voice). |
| `voice-flush` | With a file sink: replies once every frame played so far is in the file (`path`, `bytes`, `seconds`, `running`), so a script can analyse it without leaving. Without a running engine it reports the file as the engine closed it. |
| `voice-key-rotate SECONDS` | Encrypted voice (protocol 21): this process makes a new voice key every `SECONDS` (1 to 1800) instead of every 30 minutes, so a proof can see a timed rotation (`voice_key` `sent` with `"rotation":"timer"`). The GUI has no way to change it. See [Encrypted Voice](#encrypted-voice). |
| `wait EVENT_KIND [TIMEOUT_MS]` | Waits for an event of that kind (default 5000 ms, at most 600000). `ok:false` on timeout. |
| `sleep MS` | Keeps servicing the connection for `MS` milliseconds, printing events. |
| `help` | Lists the commands and event kinds. |
| `quit` | Prints its result, disconnects, and exits with code 0. |

`wait` counts events, so it never misses one that arrived before it was sent: every printed
event adds one to its kind's count, and each successful `wait` takes one away. `wait room_list`
right after connecting therefore returns at once if the room list already arrived. To wait for
a specific message, follow `wait room_chat` with a check of the printed event.

The commands are a table in `client/headless.odin` (`HEADLESS_COMMANDS`): name, argument
counts, usage, and handler. A new command is one row and one handler procedure.

## Events

Every runtime event the client applies is printed first. Keys always come in the order shown.
A key of its own has a name as it is (`nickname`). A sentence for people (`message`) has U+2068
and U+2069 around a name with a letter from right to left, as in the window.

| Event | Example |
| --- | --- |
| `connecting` | `{"event":"connecting","serverID":1,"attempt":1}` (`attempt` counts from 1 since the last `connected` or `disconnected`) |
| `connected` | `{"event":"connected","serverID":1,"userID":3,"nickname":"alice-1","isAdmin":false,"nicknameLocked":false,"permissions":[],"registrationMode":"open","isRestricted":false,"registered":false}` (`isAdmin`: the account holds the server's `admin` role; `nickname` is the account's name on the server, which an admin may have set and locked, `nicknameLocked`; `permissions` (protocol 23) its effective server permissions, every one for an admin, words as in `roles-list`; protocol 25: the server's `registrationMode`, whether the account `isRestricted`, and `registered` for the connection a sign-up made, see [Registration](#registration)) |
| `connect_failed` | `{"event":"connect_failed","serverID":1,"message":"timed out connecting to the server","detail":"timed out connecting to the server","failure":"Unreachable","retryable":true,"retryInMS":2000}` |
| `room_list` | `{"event":"room_list","serverID":1,"rooms":[{"id":1,"name":"general","description":"...","lastReadMessageId":12,"unreadCount":0,"roomType":3,...,"myPermissions":["send","speak"]}]}` (`roomType`: 1 text, 2 voice, 3 both; `myPermissions` (protocol 24) this account's permissions in each room; the server sends a fresh list when they change) |
| `room_chat` | `{"event":"room_chat","serverID":1,"roomID":1,"messageID":12,"senderID":3,"senderNickname":"alice","timestamp":"...","encrypted":false,"decryptError":"","epoch":0,"protection":"plain","content":"hi"}` (printed after the client opened it: `protection` `plain` once the sender's signature verified against its pin (protocol 22); in an encrypted room `encrypted` true, `epoch` the chain's, `protection` `encrypted` with the opened `content`, or `failed` with `decryptError` such as `not_member`, `replayed` when the signature verified; `hidden` with empty `content` for a message the window does not show (no valid signature: `decryptError` `unsigned`, `bad_signature`, `no_sender_key`, `not_sealed`, `BadSignature`, …); a live message that waits for its sender's key, its chain key or the log is printed once it opens) |
| `room_history` | `{"event":"room_history","serverID":1,"roomID":1,"hasOlder":false,"messages":[{"id":12,"senderID":3,"senderNickname":"alice","timestamp":"...","encrypted":false,"decryptError":"","epoch":0,"protection":"plain","content":"hi"}]}` (messages as for `room_chat`; one that waits shows `protection` `pending`, empty `content`, and `decryptError` `sender_key` (its sender's key is being fetched), `no_key` or `log`, and is printed again as `room_opened`; `before_device` is a message of a From join room from before this device was on its account, which nobody will send it the key of) |
| `room_opened` | Same shape as `room_chat`: a message from a history page that waited for its sender's key, its chain key or the member log and is now opened or settled |
| `room_key` | `{"event":"room_key","serverID":1,"roomID":5,"epoch":2,"senderID":3,"chainID":"<hex>","requesterID":0,"outcome":"stored","error":""}` (a key envelope this client handled: `stored`, `duplicate`, `not_for_me` (no wrap for this account), `pending` (waits for the log), `not_member` (the sender was not a member of that epoch), `failed` with `error`; protocol 34 (#78): `unchecked` for another member's chain kept until a message of it opens, then `stored` when one did, or `rejected` when its key did not open the message and the copy was rejected; protocol 49: `unknown_key` for a wrap that names an encryption key this profile does not have, which is asked for again and not rejected) |
| `room_key_request` | Same shape as `room_key`: another member asked for this account's chain (`requesterID`); `outcome` `stored` when it was re-sealed for them, `refused` when they were not a member of that epoch in the verified log |
| `room_queue` | `{"event":"room_queue","serverID":1,"roomID":5,"state":"sent","count":1,"reason":""}` (messages `send` queued for the sender chain went out; `state` `refused` with `reason` when they went back into the draft) |
| `room_membership` | `{"event":"room_membership","serverID":1,"roomID":2,"joined":true,"userID":4}` (`userID` joined or left the room: your own account, or another member of a room you are in, or the target of your own add or removal) |
| `room_edited` | `{"event":"room_edited","serverID":1,"roomID":2,"name":"...","description":"...","roomType":3,"access":1,"historyVisibility":2,"isMember":false}` (`isMember` is only set on `room_created`) |
| `room_members` | `{"event":"room_members","serverID":1,"roomID":2,"userIDs":[3,4]}` (the answer to `room-members`) |
| `room_member_result` | `{"event":"room_member_result","serverID":1,"roomID":2,"userID":4,"added":true,"changed":true}` (the answer to your own `room-add`, or with `added` false to `room-remove`) |
| `admin_rooms` | `{"event":"admin_rooms","serverID":1,"rooms":[{"room":{"id":2,"name":"ops",...,"access":3,"historyVisibility":1},"isMember":false,"memberCount":2}]}` (the answer to `admin-rooms`, by name) |
| `admin_room_changed` | `{"event":"admin_room_changed","serverID":1,"roomID":2,"change":"created"}` (protocol 31, #73: to room managers, whether or not they are in the room; `change` is `created`, `edited`, `deleted`, `members` or `permissions`, and a change of grants reaches the room's members too) |
| `room_deleted` | `{"event":"room_deleted","serverID":1,"roomID":2}` |
| `room_created` | `{"event":"room_created","serverID":1,"roomID":2,"name":"random","description":"...","roomType":3,"access":1,"historyVisibility":2,"isMember":true,"encrypted":false,"logVersion":0}` (the answer to your own `room-create`; `isMember` false for an invite room created with `no-join`, for a Roles room whose roles you do not hold, and for every encrypted room, which starts empty at `logVersion` 0; `myPermissions` (protocol 24) your permissions in the new room; `room_edited` carries `encrypted` and `logVersion` too, and so does every room in `room_list` and `rooms`) |
| `room_log` | `{"event":"room_log","serverID":1,"roomID":5,"status":"verified","logVersion":2,"serverLogVersion":2,"headHash":"<hex>","access":3,"historyVisibility":1,"members":[3,4],"managers":[3],"logError":"","warning":"","events":["alice created this encrypted room (admins invite, 1 manager)","alice added bob"]}` (protocol 18: an encrypted room's member log after this client applied a `ServerRoomLog`, and for `room-log`; `status` `unknown`, `loading`, `verified` or `failed`, with `logError` naming the rule that failed and `warning` "This room's member list was changed on the server") |
| `protocol_error` | `{"event":"protocol_error","serverID":1,"message":"...","clientMessageID":""}` (the server refused a request; `clientMessageID` (protocol 42, #137) names the refused message when it was a `send`, `dm` or `dm-plain`, as that command's result gave it, and is empty for every other request) |
| `seal_refused` | `{"event":"seal_refused","serverID":1,"clientMessageID":"0a81…","roomID":0,"epoch":0,"chainID":"","userIDs":[4]}` (protocol 49: the server stored nothing, because what this client sealed names an outdated encryption key of these accounts; a direct message, or the edit of one, by `clientMessageID`, or a room's key by `roomID`, `epoch` and `chainID` with an empty `clientMessageID`. The client fetches the keys and seals again by itself; see [Encrypted Direct Messages](#encrypted-direct-messages)) |
| `disconnected` | `{"event":"disconnected","serverID":1,"message":"connection lost","retryInMS":900}` |
| `direct_message` | `{"event":"direct_message","serverID":1,"id":7,"senderID":3,"senderNickname":"alice","recipientID":4,"recipientNickname":"bob","timestamp":"...","encrypted":true,"signed":true,"decryptError":"","protection":"encrypted","content":"hi"}` (printed after the client opened it; see [Encrypted Direct Messages](#encrypted-direct-messages)) |
| `direct_history` | `{"event":"direct_history","serverID":1,"peerUserID":4,"hasOlder":false,"messages":[{"id":7,"senderID":3,"senderNickname":"alice","recipientID":4,"recipientNickname":"bob","timestamp":"...","encrypted":true,"signed":true,"decryptError":"","protection":"encrypted","content":"hi"}]}` |
| `direct_opened` | Same shape as `direct_message`: a message from a history page that waited for its sender's key (`protection` `pending` in `direct_history`) and is now opened or settled |
| `direct_queue` | `{"event":"direct_queue","serverID":1,"peerUserID":4,"state":"sent","count":1,"files":0,"reason":""}` (messages `dm` queued for a key went out encrypted; `state` `refused` when they went back into the draft, with the reason; `files` (#136) is how many files the messages carry together) |
| `user_list` | `{"event":"user_list","serverID":1,"users":[{"id":3,"nickname":"alice","isOnline":true,"identityPublicKey":"3bac...","hasEncryptionKey":true,"keyState":"unverified","isAdmin":false,"isBanned":false,"roleIds":[4],"isRestricted":false}]}` (`roleIds`: every role the account holds, `admin` included; `keyState` as before the list was applied; see [Encryption Keys](#encryption-keys)) |
| `user_updated` | `{"event":"user_updated","serverID":1,"user":{"id":4,"nickname":"bob","isOnline":true,"identityPublicKey":"d14b...","hasEncryptionKey":true,"keyState":"verified","isAdmin":true,"isBanned":false,"roleIds":[1],"isRestricted":false}}` (an admin changed an account's role, roles, ban, or name; the full directory entry) |
| `user_keys` | `{"event":"user_keys","serverID":1,"userID":4,"nickname":"bob","keyState":"unverified","canEncrypt":true,"verified":false,"hasPin":true,"identityPublicKey":"d14b...","encryptionPublicKey":"8a6d...","createdAt":1731600000,"kemAlgorithm":"ml-kem-768","kemKeyLoaded":true,"safetyNumber":"68114 90353 ...","message":""}` (what the client concluded about an account's key after a `ServerUserKeys` or `ServerUserKeyChanged`; see [Encryption Keys](#encryption-keys)) |
| `user_key_digests` | `{"event":"user_key_digests","serverID":1,"matched":[4,7],"fetching":[9],"missing":[],"outdated":[12]}` (protocol 43: one answer to the digest requests a sign-in sends for its pinned accounts, 64 per request, after it was applied: the accounts whose digest matched the pin, those whose bundle is being fetched because it did not, and those with no bundle or only a version 1 bundle, which are in `fetching` too when the account keeps `key_changed` or `invalid_key`; no event without pins; see [Encryption Keys](#encryption-keys)) |
| `account_updated` | `{"event":"account_updated","serverID":1,"isAdmin":true,"nickname":"bob","nicknameLocked":false,"permissions":["manage-rooms"],"isRestricted":false}` (an admin changed this account's role, name or, protocol 23, its permissions through its roles, while it is connected) |
| `admin_result` | `{"event":"admin_result","serverID":1,"action":"role","userID":4,"message":"bob is an admin","roleID":0,"inviteID":0,"requestID":0}` (your admin request succeeded; `action` is `role`, `rename`, `kick`, (protocol 58) `stop-video` or `ban`, an unban included, or `role-save`, `role-delete`, `role-assign` or (protocol 47) `role-move`, whose `roleID` names the role, or (protocol 25) `invite-revoke` (`inviteID`), `registration-mode`, `registration-decide` (`requestID`) or `restricted`; protocol 32: a `ban` that could not change some encrypted rooms ends with `"failedRoomIDs":[ROOM_ID,…]`, left out when there are none; protocol 35: `room-log-truncate` ends with `"roomID":ROOM_ID`, which every other action leaves out) |
| `room_log_status` | `{"event":"room_log_status","serverID":1,"roomID":0,"checkedRooms":3,"damagedRooms":1,"rooms":[{"roomID":8,"storedVersion":3,"entryCount":3,"goodVersion":2,"failingVersion":3,"error":"Unsigned","damaged":true}]}` (protocol 35, the answer to `room-log-status`: `roomID` 0 lists only the damaged rooms, at most 50; one room's answer holds its status, damaged or not) |
| `role_list` | `{"event":"role_list","serverID":1,"roles":[{"id":1,"name":"admin","permissions":["manage-rooms",...],"builtin":true,"position":0}]}` (the answer to the role list request made at connect or by `roles-list`; since protocol 47 also sent to every session when a role was moved) |
| `admin_bans` | `{"event":"admin_bans","serverID":1,"beforeID":0,"hasMore":false,"bans":[{"userID":6,"reason":"spam","bannedAt":"2026-12-24 10:04:19.381569+00","bannedByID":4,"bannedByName":"mira"}]}` (protocol 47, the answer to `admin-bans`: at most 500 bans of accounts you may see, the highest `userID` first; since protocol 51 `beforeID` is the page's cursor, 0 for the first page, and with `hasMore` the next page follows by itself, up to the 20th; `bannedByID` 0 and `bannedByName` empty for a ban made in SQL or before the log) |
| `admin_new_accounts` | `{"event":"admin_new_accounts","serverID":1,"accounts":[{"userID":9,"createdAt":"2027-01-02 10:00:00+00"}]}` (protocol 62: newest first, at most 200; accounts from before migration 40 are not in it) |
| `admin_replaced_account` | `{"event":"admin_replaced_account","serverID":1,"oldID":4,"newID":9,"confirmed":true,"name":"bob","oldName":"bob (old)","roleIDs":[2],"becomesAdmin":false,"restricted":false,"restrictedChanged":false,"roomsAdded":2,"wasBanned":false,"inviteCodes":0,"encryptedRooms":[{"roomID":7,"name":"vault","managerIDs":[3],"membersCanAdd":false,"youCanAdd":true}],"failedRoomIDs":[]}` (protocol 62: what `admin-replace-account` did, or with `confirmed` false would do; `encryptedRooms` are those somebody has to add the new account to with `room-add`, and who can, without those that an account with `wasBanned` left when it was banned before; `inviteCodes` how many codes of the old one still work; `failedRoomIDs` the encrypted rooms that still list the old one) |
| `moderation_log` | `{"event":"moderation_log","serverID":1,"beforeID":0,"aboutID":0,"byID":0,"hasMore":true,"entries":[{"id":39,"action":"edit-role","createdAt":"2026-12-24 10:00:00+00","actorID":3,"actorName":"mira","targetID":0,"targetName":"","roleID":2,"roleName":"mods","newName":"","nameLocked":false,"reason":"","permissionsBefore":[],"permissionsAfter":["ban-members"],"rolesAdded":"","rolesRemoved":"","placeBefore":0,"placeAfter":0,"roomsFailed":"","newID":0,"newUserName":"","roomsAdded":0}]}` (protocol 47: at most 50 entries, newest first; `beforeID` the cursor it answers, `aboutID` and `byID` (protocol 51) the accounts asked for or 0, `hasMore` whether older entries of them follow; `actorID` 0 for a helper in `deploy/sql`, for a code made in SQL and for the admin role claimed with `HAYCHAT_ADMIN_PUBLIC_KEY`; `roomsFailed` the encrypted rooms a ban could not change; `action` is `grant-admin`, `revoke-admin`, `rename`, `kick`, `ban`, `unban`, `restrict`, `unrestrict`, `create-role`, `edit-role`, `delete-role`, `move-role`, `set-roles`, `invite-roles`, `stop-video`, `replace-account` (protocol 62: `newID`, `newUserName` and `roomsAdded` are of the account that took the target's place) or, from a newer server, `unknown`; what an action does not have is 0, empty or false) |
| `role_updated` | `{"event":"role_updated","serverID":1,"role":{"id":5,"name":"hosts","permissions":["manage-rooms"],"builtin":false,"position":1}}` (an admin created or edited a role; to every session) |
| `room_permissions` | `{"event":"room_permissions","serverID":1,"roomID":4,"everyone":["speak"],"roles":[{"roleID":5,"permissions":["send"]}],"accessRoleIDs":[],"myPermissions":["send","speak","manage-members","edit-room"]}` (protocol 24: the answer to `room-permissions` and `room-permissions-set`; `accessRoleIDs` are a Roles room's access roles) |
| `role_deleted` | `{"event":"role_deleted","serverID":1,"roleID":5}` (an admin deleted a role; its holders no longer hold it, and the client drops it from their `roleIds`) |
| `session_ended` | `{"event":"session_ended","serverID":1,"kind":"kicked","message":"You were removed from this server (reason: calm down). Press Retry to connect again.","reason":"calm down","retryable":false}` (this account was kicked or banned, or (protocol 50) `device_refused`: the server ended the session because this device may no longer use the account; the connection stays stopped until `reconnect`) |
| `conversations` | `{"event":"conversations","serverID":1,"conversations":[{"peerUserID":4,"peerNickname":"bob","lastMessageID":7,"lastSenderID":3,"lastTimestamp":"...","encrypted":true,"signed":true,"decryptError":"","protection":"encrypted","conversationEncrypted":true,"lastContent":"hi","lastReadMessageId":0,"unreadCount":0}]}` (`lastContent` is the opened preview, the next four fields describe the newest message as in `direct_message`, and `conversationEncrypted` is the key store's no-downgrade flag) |
| `presence` | `{"event":"presence","serverID":1,"userID":4,"nickname":"bob","isOnline":true}` |
| `read_marker` | `{"event":"read_marker","serverID":1,"kind":"room","conversationID":1,"lastReadMessageId":12,"unreadCount":0}` (`kind` is `room` or `dm`; for `dm`, `conversationID` is the peer's user ID) |
| `voice_participants` | `{"event":"voice_participants","serverID":1,"roomID":1,"recipientJoined":true,"participants":[{"userID":3,"nickname":"alice","muted":false,"deafened":false}]}` (a room's full voice participant set; `"participants":[]` when the last one left) |
| `voice_join_rejected` | `{"event":"voice_join_rejected","serverID":1,"roomID":1,"reason":"voice room is full"}` |
| `voice_left` | `{"event":"voice_left","serverID":1,"roomID":1,"reason":"the room was deleted"}` (the server removed this session from that room's voice) |
| `voice_status` | `{"event":"voice_status","serverID":1,"roomID":1,"status":"joined","wantRoomID":1,"error":"","encrypted":false,"sendGeneration":-1,"microphone":"","microphoneError":"","microphoneFound":false,"muted":false}` (the client's voice state changed: `idle`, `joining`, `joined`, or `unavailable`, or its microphone did; `encrypted` is set for an encrypted room's voice and `sendGeneration` is the generation of this client's voice key there, -1 while it has none; the microphone's fields are in [Voice](#voice); printed by the harness, not the server) |
| `voice_key` | `{"event":"voice_key","serverID":1,"roomID":2,"kind":"accepted","userID":4,"epoch":3,"generation":0,"rotation":"","reason":"","error":""}` (encrypted voice, protocol 21: `kind` is `sent` (this client's new key; `rotation` is `join`, `engine`, `epoch`, `timer`, `request`, `keys` or (protocol 49) `participant_key`, when another participant's encryption key changed or can be used for the first time, or (protocol 55) `removal`, when a member removed a device), `accepted` or `refused` (another participant's key; `reason` is `log_failed`, `not_member`, `no_pin`, `old_epoch`, `too_old`, `too_new`, `not_newer`, `no_wrap`, `unknown_key` (protocol 49), `removed_device` (protocol 55: signed by a device that its account removed), `failed` with the `E2EEError` in `error`, or `duplicate`), `requested` (this client asked `userID` for a key) or `request_received` (`userID` asked this client); printed by the harness) |
| `voice_speaking` | `{"event":"voice_speaking","serverID":1,"roomID":1,"userID":3,"speaking":true,"self":false}` (a speaker started or stopped being heard; `self` is this client's own sending; printed by the harness) |

In `connect_failed`, `message` is the explanation the GUI shows, `detail` the raw reason from
the transport or server, and `failure` its kind: `Unreachable` or `Other` (both retried),
`NameUnavailable`, `ServerKeyChanged`, `ProtocolMismatch` (retried at the longest back-off since
protocol 46), `InvalidName`, `InvalidIdentity`, `Kicked`, `Banned` (protocol 14: a banned
account's sign-in; since protocol 46 every kind but `ProtocolMismatch` that comes from the
server's words needs a sealed refusal, and an unencrypted one is `Other`, with the client's own
text), `RegistrationRequired` (a sign-up session the server ended, "Sign-up ended: …"),
`RegistrationPending` (a session that ended while its request waits; `reconnect` is Check again),
`RegistrationDeclined`, `DeviceRefused` (protocol 50, #86: the server does not take this device
for the account; not retried), `RegistrationBusy` ("Too many sign-ups are in progress", retried),
`AccountCheckFailed` (the server's database refused the statement that looks the account up; the
error is in the server's log), or the harness's own `NoServer` and `Timeout`. `retryable` is true
when the worker will try again in `retryInMS`; when it is false nothing retries until `reconnect`
(or, at startup, the harness exits with code 2).

After `disconnected` the worker reconnects with the same backoff; `retryInMS` is the delay
before its first attempt.

Every `connected` is followed by `room_list`, `user_list`, `conversations` and (protocol 23)
`role_list` events, because the client fetches all four for a new session. A `direct_message` belongs to the conversation
with `recipientID` when `senderID` is your own `userID` (from `connected`), and with `senderID`
otherwise. `presence` arrives when another account's first session signs in (`isOnline` true)
or its last one ends (false); other sessions of an account that is already online send none.
A login that renames an account also sends `presence` with the new `nickname`, even when that
account was already online; the client updates the name in `users` and `conversations`.
Direct messages belong to one server: user IDs from different servers are unrelated.

`isAdmin` in `connected` and `status` is what the server said when this session signed in
(protocol 8). A role an admin changes from a client (`admin-role`) reaches the account's
sessions at once as `account_updated` (protocol 14), and so does one changed directly in the
database (for example with `deploy/sql/make-admin.sql`, #75): wait for the event before using
the role. The server checks the role again for every admin request, so a stale `true` only
earns a `protocol_error "Admin permission required"`.

`session_ended` means the server is about to drop this session because an admin kicked or
banned the account, or because this device may no longer use it (`kind` `device_refused`,
protocol 50). The client does not reconnect by itself afterwards (`status` reports `failed`);
`reconnect` tries again, which a kick allows and a ban refuses with `connect_failed` `failure`
`Banned`.

## Voice

A harness client can join a room's voice, send a tone or a file, record what it hears into a
file, and report the engine's counters, so two scripted clients can prove voice end to end
without an audio device. `dev/voice-proof.sh` (below) is a complete example.

### Sources, Sinks and Files

`voice-source`, `voice-sink` and `voice-gate` change the engine template, the config every
**new** engine starts from: they take effect at the next `voice-join`. A running engine keeps
the source and sink it opened with (the result says `"pendingRejoin":true`), so set them
before joining, or `voice-leave` and `voice-join` again. The gate mode, mute, deafen and
push-to-talk also reach a running engine at once.

A harness client starts with `silence`, `null`, voice activity, and noise suppression and echo
cancellation off, so
tones reach the encoder exactly as written and voice never opens an
audio device, and SDL audio is never initialised, unless a script asks for `device`. Under
`SDL_AUDIO_DRIVER=disk`, `device` reads `SDL_AUDIO_DISK_INPUT_FILE` and writes
`SDL_AUDIO_DISK_OUTPUT_FILE` instead of real hardware.

Every file is **raw F32LE samples at 48 kHz, mono**, with no header: the file source, the
file sink, and `dev/tools/voice-check`. The one exception is SDL's disk driver output for a
`device` sink, which has the playback device's format, F32LE **stereo** 48 kHz
(`voice-check --channels 2`). A file sink starts when the engine starts (at the join) and
writes 20 ms of silence for every frame nobody speaks, so the file's time base is the join.

### Voice Events

- `voice_participants` arrives for every room of the account whenever its voice participant set
  or a participant's mute or deafen changes, and after every `room_list` for each room with
  anyone in voice. It doubles as the join acknowledgement: a join is complete when a list for
  that room arrives with `"recipientJoined":true`, which the server sets per session (protocol
  12). Naming your `userID` is not enough, because a list also names you while your account is
  in voice on another device. A list names each user at most once (protocol 13).
- `voice_status` is the harness's view of the client's voice state, printed whenever it
  changes: `joining` after `voice-join` (or a re-join after a reconnect), `joined` once the
  server acknowledged this session and the engine runs, `idle` after a leave, a rejection, a
  removal or a lost connection (`wantRoomID` is the room a reconnect joins again, 0 when none),
  and `unavailable` when the engine could not start. `error` is why voice last stopped or
  failed: the server's reason after a rejection or a removal, or for `unavailable` no libopus
  or a device or file that cannot be opened. With a `device` source `microphone` is the name of
  the recording device in use, and the line is printed again when that changes, since the harness
  follows devices that come and go as the window does (#310): without one `microphone` is empty
  and `microphoneError` says why, and `"microphoneFound":true` with `"muted":true` is another
  microphone than the one before, taken muted until `voice-mute off`; when the one before comes
  back first, only `microphoneFound` goes back to false. Another one is taken muted when there was
  none, after a reconnect, in place of a named one, and when none of those in the list before is
  left; the system default moves on unmuted while one of them stays. A join goes on without a
  microphone too (#320), with any source of kind `device` that has none and with `none`; whichever
  comes next is then taken muted. `muted` is what the others see: true without a microphone.
- `voice_speaking` is printed on each edge of a speaker being heard. For another participant
  (`"self":false`, `userID` is the sender) it follows the engine's talk spurt for that speaker:
  it starts with the first frame and ends on the sender's end-of-spurt flag, or 200 ms after
  its frames stop (a leave or a mute). For this client (`"self":true`) it is whether the gate
  is sending. Both already have their own hysteresis (the jitter buffer's spurt, the gate's
  attack and hangover), so the edges are stable enough to `wait` for; when the engine stops,
  every speaker still speaking gets a `false` edge.
- `voice_join_rejected` answers a join the server refused: `not a room member`, `voice room is
  full`, `voice is disabled` (voice is off on the server), `voice is disabled in this room` (a
  text-only room, protocol 14), `invalid room`, `voice is unavailable, try again`, or `voice is
  active on another device` (an automatic re-join while another device of the account is in
  voice).
- `voice_left` means the server took this session out of a room's voice: `removed from the
  room`, `the room was deleted` (it comes before `room_deleted`), `voice is disabled in this
  room` (an admin made the room text-only), `joined another voice room`, or `joined voice on
  another device` (another session of the account joined voice).
- An account has one voice session (protocol 13). `voice-join` is a join the user asked for, so
  it takes voice over from the account's other session. Two harness clients count as two
  devices when each signs in with a key of its own (`device-add`, [Devices](#devices)).
- Voice does not survive a reconnect. The client joins the same room again after `connected`
  (until it leaves, or a rejection or `voice_left` ends voice). That re-join is automatic: it
  replaces only a stale session of the same device and is refused while another device is in
  voice.
- Voice frames are never events: they go from the network thread straight to the voice engine.

### Encrypted Voice

Voice in an encrypted room (protocol 21, [plan/e2ee-voice-design.md](plan/e2ee-voice-design.md))
is end-to-end encrypted: each participant's client makes its own voice key, seals it to the
members of the room's verified member log and sends it before any frame under it.

- `voice-join` of an encrypted room fails with `ok:false` until the client verified the room's
  member log ("Setting up encryption…": wait for its `room_log` and try again), and without a
  valid encryption key in the profile.
- `voice_status` says `"encrypted":true` there, and `sendGeneration` the generation of the key
  this client sends with (it moves on every rotation; the status line is printed only when the
  voice status changes, so follow `voice_key` events for rotations).
- `voice_key` reports each key this client sent (with why), each key of another participant it
  accepted or refused, and each key request sent or received. A join prints a `sent` with
  `"rotation":"join"` and, for every other participant, an `accepted` right after the
  acknowledgement. A member added or removed moves the epoch: every participant prints a
  `sent` with `"rotation":"epoch"` and accepts the others' keys at the new epoch.
- Keys are refused for their age (`too_old`, `too_new`) when the clocks differ by more than an
  hour back or 5 minutes ahead; a participant waiting for a key is asked once after 2 s
  (`requested`), and answers with a new key (`request_received`, then `sent` with
  `"rotation":"request"`), at most once every 10 s.
- `voice-stats` gains an `e2ee` object (below) with the engine's sealing and opening counters
  and the client's key counters; `engine.e2ee` is the engine's raw `VoiceEngineE2EEStats`.

### Voice Stats

`voice-stats` reports the flat fields scripts need first, then every counter:

```json
{"ok":true,"cmd":"voice-stats","status":"joined","serverID":1,"roomID":1,"running":true,
 "joinedMS":4104,"sent":0,"received":211,"lost":0,"fec":0,"plc":0,"held":0,"givenBack":0,"late":0,
 "jitterMS":1.18,"depth":3,"maxGapRun":0,"playoutDelayMS":60.4,"playoutDelayMaxMS":66.1,
 "injectedLoss":0,"inputLevelDB":-100.0,"transmitting":false,"frameSequence":233,
 "engine":{"framesCaptured":233,"framesSent":0,...},"jitter":{"received":211,...},
 "speakers":[{"userID":3,"volumePercent":100,"speaking":true,"levelDB":-9.0,"bufferedFrames":3,
 "targetDepth":3,"jitterMS":1.18}],
 "network":{"datagramsReceived":211,"framesDelivered":211,"receiveDropped":{"Malformed":0,...},
 "framesSent":0,"enetDropped":0,"sendDropped":{"NotJoined":0,...}},"userVoice":[],
 "e2ee":{"encrypted":false,"sendGeneration":-1,"framesSealed":0,"framesOpened":0,...}}
```

(Wrapped here; the harness prints one line.)

| Field | Meaning |
| --- | --- |
| `status`, `serverID`, `roomID` | As in `voice_status` |
| `running` | Whether an engine runs (only while joined) |
| `joinedMS` | Time since the join completed (`voice_status` `joined`); 0 when not joined. At 20 ms a frame, an open gate sends `joinedMS / 20` frames |
| `firstDecodeMS` | Time from this process's `voice-join` request to the first frame it decoded (#244); 0 until one was decoded |
| `sent` | Frames this client encoded and handed to the network |
| `received` | Frames accepted into the jitter buffers (every speaker, expired ones included) |
| `lost`, `fec`, `plc` | Frames missing at playout (`fec + plc + silent - held`), those rebuilt from the next frame's redundancy, and those concealed |
| `held` | Of `plc`, the concealments that only waited for a late frame, which then still played. Each adds 20 ms of delay until the talk spurt ends or it is given back, at most five frames and one more every 50 s |
| `givenBack` | Frames of background between two words that were left out to give 20 ms of delay back each (#345): in a long talk spurt at most one every 50 s, and only while the delay is not needed. They are not in `lost` |
| `late` | Frames that arrived after their playout time |
| `jitterMS`, `depth` | The largest interarrival jitter estimate and jitter-buffer target depth (frames) over the current speakers |
| `maxGapRun` | The longest run of frames inside a talk spurt that were heard as neither decoded nor rebuilt by FEC (concealed, or silent after the PLC limit; pre-roll does not count). A maximum over every speaker, not a sum |
| `playoutDelayMS`, `playoutDelayMaxMS` | The mean and largest time a received frame waited between arriving and being decoded for playout: the jitter buffer's share of the latency. With a device sink the rest of a spurt's pre-roll (60 ms at depth 3) is in SDL's stream queue, so this is smaller than with a file sink |
| `injectedLoss` | Frames the test-only fault hook dropped ([Loss and Jitter Injection](#loss-and-jitter-injection)); always 0 in a normal build |
| `inputLevelDB`, `transmitting`, `frameSequence` | The last captured frame's level (after noise suppression), whether the gate sent it, and the capture sequence |
| `noiseSuppression`, `noiseError` | `"off"`, `"active"` (a suppressor processes every captured frame) or `"unavailable"` (asked for, but neither library loaded: `noiseError` says why RNNoise did not). From the running engine, or else from the template and the libraries |
| `speechProbability`, `denoisedFrames`, `denoiseMeanUS`, `denoiseMaxUS` | RNNoise's speech probability for the last captured frame (0 when off, also behind WebRTC's suppressor, where RNNoise only listens), the frames noise suppression processed, and the capture stage's mean and largest time per 20 ms frame on them in microseconds (`engine.framesDenoised`, `engine.denoiseTotalUS`, `engine.denoiseMaxUS`; with echo cancellation on too, AEC3's time is included) |
| `noiseBackend` | Which suppressor runs: `"none"`, `"rnnoise"` or `"webrtc"` (#171) |
| `echoCancellation`, `echoError` | `"off"`, `"active"` (AEC3 processes every captured frame against what the engine plays) or `"unavailable"` (asked for, but WebRTC audio processing did not load: `echoError` says why) |
| `echoFrames`, `echoMeanUS`, `echoMaxUS` | Captured frames AEC3 processed and the capture stage's mean and largest time per 20 ms frame on them (`engine.framesEchoCancelled`, `engine.echoTotalUS`, `engine.echoMaxUS`) |
| `renderFrames`, `renderMeanUS` | 10 ms frames of what the engine played fed to AEC3 as its reference, and their mean time |
| `hasEchoStats`, `erleDB`, `erlDB`, `echoDelayMS` | AEC3's own statistics, read once a second while it runs: its echo return loss enhancement and echo return loss in dB, and its estimate of the echo's delay in ms (`hasEchoStats` false until it has some) |
| `engine` | `VoiceEngineStats` (`client/voice_engine.odin`): capture, gate, encode, inbound, decode and sink counters |
| `jitter` | `JitterStats` (`client/voice_jitter.odin`) summed over every speaker |
| `speakers` | Each current remote speaker: `userID`, `volumePercent` (the per-user volume the engine applies), `speaking`, `levelDB`, `bufferedFrames`, `targetDepth`, `jitterMS` |
| `network` | The transport's `ClientVoiceNetworkStats` for the voice server, read under the network worker's lock: datagrams received and delivered, frames sent, `enetDropped` (of the frames sent, those ENet threw away instead: 0 unless the connection ended or the server limits its bandwidth, #335), and every drop by reason |
| `userVoice` | Every per-user volume and mute stored for that server (`voice-volume`, `voice-mute-user`, Server settings), each as in the `voice-volume` result: `userID`, `volumePercent`, `muted`, `engineRunning`, `engineVolumePercent`, `engineMuted` |
| `e2ee` | Encrypted voice (protocol 21): `encrypted`, `sendGeneration` (-1 for none), `framesSealed` and `framesOpened`, `sendNoKey` (encoded frames held back because no key had gone out yet), `sequenceRefused`, the inbound drops `dropNoKey`, `dropUnknownKeyID` (a key ID neither held key matches, typically a few frames right after a rotation), `dropBadTag`, `dropNotSealed` and `dropBadDuration`, then `keysSent`, `keysAccepted`, `keysRefused` (by reason, only the reasons that happened), `requestsSent` and `requestsReceived` |

### Noise Suppression

`voice-noise on` runs every captured frame through RNNoise (`client/voice_capture.odin`)
between the input gain and the level meter, and in `voice-gate vad` the gate then needs both
the level and RNNoise's speech probability (at least 0.5). A steady tone counts as speech and
passes almost unchanged (about −0.3 dB); white noise between tone bursts is removed. To test
it, send `voice-check --write-noisy-tone` (below) as a file source. Without RNNoise
(`librnnoise.so.0`, or `rnnoise.dll` next to the executable) the command still succeeds, frames
pass through, and `voice-stats` reports `"noiseSuppression":"unavailable"` with the reason.

While echo cancellation runs (`voice-echo on`, below), `voice-noise on` uses WebRTC's
suppressor behind AEC3 instead (also without RNNoise); RNNoise then still gives the gate its
speech probability from a copy of the processed frame, without changing it, so there is one
suppressor. Turning `voice-echo` off or on mid-call switches the suppressor from the next
frame. `voice-noise rnnoise` keeps RNNoise suppressing even behind AEC3, for comparisons.

### Echo Cancellation

`voice-echo on` runs every captured frame through AEC3 (WebRTC audio processing, through
HayChat's wrapper `client/webrtcapm`) with what the engine plays as its reference: a file or
null sink's mixed frame, or for a device sink the decoded frames summed with their gains where
SDL will play them. AEC3 estimates the echo's delay itself. With `voice-echo-sim DELAY_MS GAIN`
a file or null sink's playback comes back into the capture, so two harness clients can prove
it: X sends a tone, Y (with the simulation, `voice-sink null` and `voice-gate open`) plays it
back into its microphone and sends what it captures to X, and `voice-check --tone-level`
measures the tone in X's recording with Y's `voice-echo off` and `on`. The client loads the
wrapper from `HAYCHAT_WEBRTC_APM_LIBRARY` (a path; `check.sh` sets it), then next to the
executable (`libhaychat-webrtc-apm.so`, which `deploy/build-linux-webrtc-apm.sh OUT_DIR` builds
against the system's `webrtc-audio-processing-devel`; `haychat-webrtc-apm.dll` on Windows),
then by name. Without it the command still succeeds, frames pass through, and `voice-stats`
reports `"echoCancellation":"unavailable"` with the reason. The unit tests
(`client/voice_echo_test.odin`) skip without it unless `HAYCHAT_REQUIRE_WEBRTC_APM=1`, which
`check.sh` sets.

A speaker's frames stop without an end-of-spurt flag when it leaves, so the listener conceals
a few (`plc`, then `silent`) before its spurt times out. Take stats while the speaker still
talks when counting losses.

### Voice Check and the Live Proof

`dev/tools/voice-check` is a small Odin program that checks a recording for a tone with the
same Goertzel analysis as the client's voice tests (the `client/toneanalysis` package):

```sh
odin run dev/tools/voice-check -- b.f32 --freq 440 --tolerance 5 --min-seconds 3
odin run dev/tools/voice-check -- --write-tone mic.f32 --freq 440 --seconds 10   # a test input
```

It finds the longest stretch of 20 ms blocks within 20 dB of the expected level (from
`--amplitude`, default 0.5), trims 100 ms from each end, and checks it in half-second windows:
every window's dominant frequency within `--tolerance` Hz (default 5) of `--freq` and its SNR
(the target bin over the median bin) at least `--min-snr` dB (default 20); the stretch's RMS
level within `--level-tolerance` dB (default 6) of the expected level; and the stretch at least
`--min-seconds` long (default 1). It prints the measured frequency (median and worst window),
level and SNR either way, and exits 0 on a pass, 1 on a failure and 2 on a usage or file error.
`--channels N` reads interleaved files (`--channel N` says which one is checked, the first without
it) and `--rate HZ` another sample rate. `--pause S` (#226) also fails when the longest silence
between two stretches of tone is not `S` seconds long, give or take 30 ms. `--freq` must lie inside the analyser's scan range, 50 to 4050 Hz; anything else
is a usage error (exit 2), since the check could only fail. `--write-tone` takes any frequency
below half the rate.

For noise suppression (#170), `--write-noisy-tone FILE --freq HZ --seconds S` writes tone
bursts over white noise (mono): `--burst` seconds of tone (default 1.5), then `--gap` seconds of
noise alone (default 1), the noise at `--noise-db` dBFS RMS (default −34, above the default gate
threshold) from a fixed seed. `--max-floor DB` and `--min-floor DB` then check a recording's
noise floor, the 25th percentile of its 20 ms block levels between the first and the last block
within 20 dB of the expected tone level (silence before the join and after the leave does not
count), which lies in the gaps: the check fails when it is above `--max-floor` or below
`--min-floor`, and prints the floor. `--bursts N --burst S` (#345) fails when there are fewer than
`N` bursts before the last one, or one of them is more than 10 ms shorter than `S`, so one frame
missing in a burst shows.

For echo cancellation (#171), `FILE --freq HZ --tone-level S` measures instead of checking: the
RMS level of `--freq` alone (the mean Goertzel power of half-second Hann-windowed blocks, so
another tone or noise next to it does not count) over the last `S` seconds of the file, in
dBFS. `--max-level DB` and `--min-level DB` make it fail above or below a level.

`./dev.sh live --voice` runs `dev/voice-proof.sh` against a throwaway server (`--all`, and so
`./dev.sh ci` and Forgejo CI, run it too):

1. File path: B sets `voice-sink file:...` and joins room 1; A sets `voice-source
   tone:440:0.5` and `voice-gate open` and joins. Each waits for its `voice_participants` with
   `recipientJoined` and its `voice_status` `joined`; B must list A and print A's
   `voice_speaking` `true`. After `HAYCHAT_VOICE_PROOF_SECONDS` (default 4) both report
   `voice-stats` and A leaves; B must print A's `voice_speaking` `false` and a list with only
   itself, then `voice-flush`. `voice-check` must pass on B's file with at least 3 s of tone,
   A must have sent at least 95 % of `joinedMS / 20` frames, B must have received at least
   95 % of what A sent, and FEC plus PLC must stay under 2 % of what B received. B's source is
   `none` with an open gate (#320): A must see it muted, it must send nothing, and its
   `voice-mute off` must be refused.
   Then noise suppression (#170): N sends a `voice-check --write-noisy-tone` file (440 Hz at
   0.5, 1.5 s on and 1 s off, over −34 dBFS of noise) with `voice-gate open` to M for
   `HAYCHAT_VOICE_PROOF_NOISE_SECONDS` (default 6), once with `voice-noise off` and once with
   `voice-noise on`. `voice-check` must find at least 1 s of tone in both recordings, with a
   noise floor of at least −50 dBFS without RNNoise (`--min-floor`; Opus leaves about −42 dBFS
   of the −34 dBFS noise) and at most −60 dBFS with it (`--max-floor`); N's `voice-stats` must say `off` and then `active`, and the script prints
   RNNoise's time per frame (`noiseBackend` `rnnoise`: echo cancellation is off). A third run
   adds `voice-echo on`, which with the wrapper next to the client makes it WebRTC's
   suppressor behind AEC3 (`noiseBackend` `webrtc`, floor at most −48 dBFS; its noise
   estimator starts on the first burst and takes about 9 dB off it, so that run allows 12 dB
   on the level and checks with `--tone-level 4 --min-level -15` that the later bursts keep
   theirs). The counters are checked as in the file path.
   `HAYCHAT_VOICE_PROOF_NOISE=0` skips it.
   Then echo cancellation (#171): X sends `tone:440:0.5` and records Y; Y plays it into a null
   sink with `voice-echo-sim 120 0.5` and `voice-gate open`. `voice-check --tone-level` over the
   last half of `HAYCHAT_VOICE_PROOF_ECHO_SECONDS` (default 8) must read the echo at −21 dBFS
   or louder with `voice-echo off` and at least 20 dB lower with `voice-echo on` (the printed
   ERLE). With double talk (Y also sends `tone:1000:0.1`), Y's tone must reach X within 6 dB and
   the echo stay 15 dB below its uncancelled level. The script prints AEC3's time per frame and
   its own ERLE and delay estimate from Y's `voice-stats`. `HAYCHAT_VOICE_PROOF_ECHO=0` skips it.
2. SDL devices: the same with C on `voice-source device` and D on `voice-sink device`, both
   under `SDL_AUDIO_DRIVER=disk`. C's input file is a tone from `voice-check --write-tone`;
   D's disk output (stereo) must pass `voice-check --channels 2`, and D must receive 95 % of
   what C sent with FEC plus PLC under 2 %. The disk driver paces capture by its own clock, so
   C's frame count is not checked against time. Then C joins voice again, with its SDL capture
   device open, and gets SIGTERM with its stdin still open (#36): it must exit with code 0
   within 10 s, saying `SIGTERM received; exiting`, and D must see the room's voice empty.
3. Faults: the file path again, E speaking for `HAYCHAT_VOICE_PROOF_FAULT_SECONDS` (default 8)
   to F, a client built with `-define:HAYCHAT_TEST_FAULTS=true` and started with
   `HAYCHAT_TEST_VOICE_LOSS=0.05`, `HAYCHAT_TEST_VOICE_JITTER_MS=20` and
   `HAYCHAT_TEST_VOICE_SEED=1`. The pass criteria are those of design 6.5: `voice-check` passes
   on F's file with at least 7 s of tone; FEC plus PLC equals the frames lost (`injectedLoss`
   plus `late`) within 3 frames plus 10 % of `injectedLoss` (the stats are read while E still
   talks, so the last drop may not have been played yet, and a dropped first frame of the
   spurt is pre-roll rather than a repair); `maxGapRun` is at most 2; and F received at least
   95 % of what E sent and the hook did not drop. The script also checks that the normal
   client binary does not contain the hook. `HAYCHAT_VOICE_PROOF_FAULTS=0` skips the stage.
   Then delay given back (#345), with the same build: I (`voice-sink device` on the disk driver)
   and K (a file sink) hear J's open microphone, a noisy tone with bursts of 0.8 s for words and
   0.8 s of noise at −50 dBFS between them: the stall falls into a pause, and the periods of 2 s
   end in words too, so a frame that goes too early is taken from one.
   `HAYCHAT_TEST_VOICE_STALL_MS` (100 for I, 140 for K) makes their jitter buffers wait for late
   frames once, and `HAYCHAT_TEST_VOICE_PERIOD=100` makes the period 2 s instead of 50 s. Both
   must count at least one `givenBack`, one of them three (fewer may all fall into pauses by
   chance), and nothing `lost` or `late`, J must have dropped no frame as `NotJoined`, and
   `voice-check` must find at least five whole bursts and a noise floor between −60 and −50 dBFS in
   both recordings. It names every burst that is too short: one that is short in both was short
   when J sent it (#456), and a pause inside one means that the device ran dry. K's mean playout
   delay is measured before the stall, after it and at the end (66, 146 and 66 ms with 4 frames). It
   must move by 20 ms for each frame waited for and given back (within 10 ms) and by nothing
   that is not counted: a busy machine also makes K's sink skip time (`playoutSkippedMS`) or J
   send later (`captureDropped`, 20 ms each). At the end it must still be what the buffer's
   `depth` asks for (20 ms a frame, 10 ms less allowed): a client that gives back what it needs
   is 20 to 45 ms below. Only the file sink can show the delay. SDL's disk driver sleeps 20 ms
   for each buffer and never makes up for a longer sleep, so it plays 1 to 3 % too slowly, and
   I's delay grows by itself by 200 to 700 ms in these 24 s. I therefore gives back more than K
   (usually 8 frames), and may need to wait for no frame of the stall. The stage holds with 16
   busy loops beside it on 4 cores, but not on a machine that freezes for most of a second (40
   of them).
4. One voice session per user (protocol 13): H's profile is a copy of G's, so both sign in as
   the same user. A copy becomes a device of its own (#86) when one of the two signs in again,
   which neither does here. G joins room 1, then H joins room 1: G must print `voice_left`
   "joined voice on another device" and `voice_status` `idle` with `wantRoomID` 0 (no
   re-join), H a `voice_participants` with `recipientJoined` true and G one with
   `recipientJoined` false, both naming the user exactly once.
5. Encrypted (protocol 21): admin EA creates an encrypted Admin invite room for text and voice
   and adds EB and EC (each verifies the log at version 3); all three join its voice, print
   `voice_status` with `"encrypted":true`, and accept a `voice_key` from both others. EA sends
   the tone with an open gate; after `HAYCHAT_VOICE_PROOF_SECONDS` EB and EC must each have
   opened at least 80 % of the frames that time calls for, none with a bad tag. EA removes EC:
   EC gets `voice_left` "removed from the room", `voice-check` passes on EC's file, EA and EB
   each accept the other's key at epoch 4, and EB keeps opening 80 % of the frames. Then
   `voice-key-rotate 5` on EA: EA prints a `sent` with `"rotation":"timer"`, EB accepts that
   generation, and keeps opening 80 % of the frames across the rotations; `voice-check` passes
   on EB's file. It needs `psql` (through the `HAYCHAT_DATABASE_*` variables) to make EA an
   admin; `HAYCHAT_VOICE_PROOF_ENCRYPTED=0` skips the stage.

It needs libopus (in the dev image and CI) and nothing else: no audio server, no device, no
display. Each stage prints its counters, including the jitter buffer's playout delay.

### Loss and Jitter Injection

Rootless CI has no `tc netem`, so a test build of the client can impair its own voice receive
path (design 6.5). Build it with `-define:HAYCHAT_TEST_FAULTS=true`; then, as frames leave the
engine's inbound queue on the voice thread:

| Variable | Effect |
| --- | --- |
| `HAYCHAT_TEST_VOICE_LOSS` | Fraction of received frames dropped, 0 to 1 (e.g. `0.05`) |
| `HAYCHAT_TEST_VOICE_JITTER_MS` | Each kept frame is held for a uniformly random 0 to N ms (at most 500), so frames also arrive out of order |
| `HAYCHAT_TEST_VOICE_STALL_MS` | One stall (#345): frames that arrive within N ms (at most 500) from 3 s after the first one all come at its end, in order |
| `HAYCHAT_TEST_VOICE_PERIOD` | Frames in the period of the jitter buffer after which it may give delay back (#345), 25 to 2500; 2500 (50 s) in a normal build, where nothing can change it |
| `HAYCHAT_TEST_VOICE_SEED` | Seed of the splitmix64 generator (default 1). One sender gives the same loss pattern on every run |

The network counters still count every frame as delivered; the drops and delays are counted
in `voice-stats` (`injectedLoss`, and `engine.faultDropped` and `engine.faultDelayed`). A
normal build compiles none of it and ignores the variables. Across five runs of the faults
stage at seed 1 the counts were identical (23 dropped, FEC 22, PLC 1, longest gap 1 frame),
and seeds 2 to 5 passed with 19 to 22 drops and gaps of at most 1.

### Latency

The in-process live voice test (`testClientVoiceLiveToneReachesSecondClientThroughServer`,
run by `dev/live-proof.sh --all`) measures latency without a protocol change: both clients run
in one process, and `VoiceEngineConfig.onFrameTiming` reports each frame A encodes and each
frame B decodes on the shared monotonic clock, matched by `frameSequence`. The span runs from
A having a whole 20 ms frame to B writing it to its file sink: encoding, sealing, the server
relay, ENet on loopback, the inbound queue and the jitter buffer. Mouth-to-ear adds 20 ms of
framing and the audio devices' buffers. The test logs p50, p95 and the maximum and fails if
p95 reaches 300 ms; on loopback it measures about 65 ms at p50 and 69 ms at p95 (target 150 ms).

## Video

Protocol 36 (#89, #207): camera video and screen sharing in the joined voice room
(`client/headless_video.odin`). Join voice first; `video-source` and `video-sink` may come
before. Every stream belongs to the voice room this client is in: leaving voice ends this
client's streams and its subscriptions, and a reconnect's automatic re-join starts the streams
it shared again with new `streamSessionId`s. Streams need the video wrapper
(`libhaychat-video.so` next to the client, or `HAYCHAT_VIDEO_LIBRARY`); without it
`video-start` refuses with the reason.

### Commands

| Command | Result |
| --- | --- |
| `video-source camera\|screen SPEC` | What the next start of that kind opens: `pattern[:WxH[@FPS]]` (the test pattern, frame number readable after compression), `synthetic:camera\|screen[:WxH[@FPS]]` (measurement content: a webcam-like YUY2 picture with grain and a moving figure, default 1280x720, or a desktop-like BGRx picture with text, a scrolling terminal and a pointer, default 1920x1080; both carry the frame number and the capture time, see [Video Measurements](#video-measurements)), `file:WxH[@FPS]:PATH` (raw I420, looped), `camera[:NAME]` (SDL's camera; never in scripts that run on a host with a real one), `screen:portal[@FPS]`, `screen:x11[:INDEX][@FPS]`, `screen:dxgi[:INDEX][@FPS]` (Windows; INDEX as in `--screen-check --list`, default the primary display). Any spec works for either kind (a pattern screen is how the proof shares a screen). Without one the GUI's settings decide (camera: `video_camera_*`; screen: the desktop's backend at `video_screen_fps`); with one, the screen settings' resolution and rate caps do not apply either, so the spec's size and rate are sent as given (within the server's caps). The result echoes `kind` and `value`. |
| `video-start camera\|screen` | Starts sharing in the voice room: the source opens, the stream is offered with `ClientVideoStart`, and it sends nothing until `video_bitrate` arrives (paused or not). `status` is `starting` (or `opening` while the portal's picker is open); a refusal arrives as `video_rejected`. Refused at once (`ok:false`) when not in voice, the server turned the kind off, the room's `share-camera`/`share-screen` grant is missing, the wrapper is not there, or the source does not open. |
| `video-stop camera\|screen` | Stops sharing that kind (`ClientVideoStop`); the room's other voice sessions get `video_streams` without it. |
| `video-watch USER_ID camera\|screen [low\|full]` | Watch: subscribes to that stream at once, `full` by default (cameras already arrive at `low` without asking, unless `video_receive_cameras` is off). The sender gets a keyframe request and the first frame this client receives is a keyframe. |
| `video-unwatch USER_ID camera\|screen` | Stops receiving that stream (`off`). A stream nobody watches makes its sender pause (`video_bitrate` with `"paused":true`). |
| `video-sink USER_ID camera\|screen pattern\|synthetic\|count\|file:PATH` | What that stream's decoded pictures are used for besides the frame store: `count` (the default), `pattern` (read the test pattern's frame number from each picture: `patternFirst`, `patternLast`, `patternCount`, `patternGaps`, `patternMissing`, `patternOutOfOrder`, `patternUnreadable` in `video-stats`), `synthetic` (a synthetic source's frame number into the same counters, and its capture time into the latency figures; setting it again starts the latency over), or `file:PATH` (append every picture as raw I420; the size is in `video-stats`). Kept for later voice sessions. |
| `video-viewing ROOM_ID` | The room the main pane would show (0: none, such as a direct conversation). While it is not the voice room every subscription is sent as `paused` (V11), 500 ms after the change; the GUI's call area (V-E) calls the same action. |
| `video-stats` | See [Video Stats](#video-stats). |
| `video-settings [KEY=VALUE...]` | The server's video settings as this client last heard them (`settings`: `cameraEnabled`, `screenEnabled`, `maxStreamsPerRoom`, `maxStreamsPerServer`, `maxTotalKbps`, per kind `maxKbps`, `maxWidth`, `maxHeight`, `maxFps`, and `screenSoundEnabled`, `screenSoundMaxKbps`). With changes it sends the whole settings as an admin (`ClientAdminSetVideoSettings`): keys `camera`, `screen`, `sound` (`on`/`off`), `room-streams`, `server-streams`, `total-kbps`, `sound-kbps`, `camera-kbps`, `camera-width`, `camera-height`, `camera-fps`, `screen-kbps`, `screen-width`, `screen-height`, `screen-fps`. Values outside the server's bounds are an `ok:false` result; the answer is `admin_result` `video-settings`, and every session gets `video_settings`. A non-admin gets `protocol_error "Admin permission required"`. |
| `video-load` | Asks for the server's video load as an admin (`ClientAdminVideoLoad`, protocol 37): `ok` at once, then `video_load`. A non-admin gets `protocol_error "Admin permission required"`. |
| `video-forge camera\|screen COUNT` | **Test only:** the next COUNT frames of this client's stream go out with a clear header field (the timestamp) changed after sealing, as a hostile server could; in an encrypted room every receiver must fail to open them (`openFailures`), and frames depending on them wait for a keyframe. In a plaintext room they claim to be sealed instead, so the server's relay drops them and tells this client (`video_drops`, reason `UnexpectedSeal`). |
| `video-delay MS` | Hands on the video datagrams this client receives MS (0 to 2000) later, as if the round trip were that much longer; see [Video Loss Injection](#video-loss-injection). |
| `video-loss FRACTION [even]` | Drops that share (0 to 1) of the video datagrams this client receives, after they opened: each by chance, or with `even` exactly that share of the original fragments; see [Video Loss Injection](#video-loss-injection). |
| `sound-source tone:HZ[:HZ][:AMP]\|file:PATH\|gaps:PATH\|system\|none` | What the next `sound-start` shares (protocol 61, #226): a tone for each side (or the same one for both) at amplitude AMP (0.5 by default), or a file of raw F32LE stereo samples at 48 kHz, played once and silent after it. `gaps` plays such a file too, but delivers nothing at all where it is silent, as PipeWire does while nothing plays. `system` is what the computer plays: **never in a script that runs on a host**, as with `camera`; no system can do it yet, so the start fails with the reason. `none` sends nothing. |
| `sound-start`, `sound-stop` | Shares that source beside this client's screen, and stops it. The start waits for the screen: without one it is refused ("Share your screen first"), and it ends with it. The answer is `video_bitrate` or `video_rejected` with the kind `sound`. |
| `sound-sink file:PATH\|null` | Writes the sound of every screen that this client watches, as `voice-sink` does for voices: into `PATH.USER_ID` for each sharer (raw F32LE, stereo, 48 kHz, with silence between), or with `null` nowhere. Without it the client listens as well, as the window does. A file or null `voice-sink` hears it too. |
| `sound-volume USER_ID PERCENT`, `sound-mute USER_ID on\|off` | How loud this client plays that user's shared sound (0 to 200), and whether at all. Muted, the server sends none of it. Needs a voice room. |
| `sound-loss FRACTION` | **`HAYCHAT_TEST_FAULTS` builds only:** loses that share of the sound this client sends, originals and copies each by chance, and the same ones after each such command (`framesLost` and `copiesLost` in `video-stats`). |
| `sound-announce on\|off` | **Test only:** starts and stops a stream of sound at the server without a source (`client/headless_sound.odin`). `ok` says that the request went out; the answer is as for `sound-start`. |
| `sound-send COUNT` | **Test only:** sends COUNT (1 to 50) made-up frames of 320 bytes on a stream of `sound-announce` at once, each a second time after the next one. They are no Opus. Only in a room without encryption. |
| `sound-ask USER_ID on\|off` | **Test only:** asks the server for that user's sound (Full or Off), whatever this client listens to. What it does not listen to it drops: `video-stats` counts it under `network.dropped.SoundNotPlayed`. |

### Video Events

| Event | Example |
| --- | --- |
| `video_streams` | `{"event":"video_streams","serverID":1,"roomID":2,"streams":[{"userID":3,"kind":"camera","streamSessionID":"0e2d…","codec":1,"width":640,"height":360,"fps":15,"startedAt":1796004947689,"temporalLayers":3}]}`: the voice room's complete list (this client's own streams included), on every start and end. |
| `video_rejected` | `{"event":"video_rejected","serverID":1,"roomID":2,"kind":"screen","reason":"This room has as many video streams as it allows","local":false}` |
| `video_ended` | `{"event":"video_ended","serverID":1,"roomID":2,"kind":"camera","reason":"Camera video is turned off on this server","local":false}`: the server ended this client's stream; with `"local":true` this client ended it itself (its source stopped: "The video source stopped" or the source's error). |
| `video_bitrate` | `{"event":"video_bitrate","serverID":1,"roomID":2,"kind":"camera","targetKbps":1500,"maxWidth":1280,"maxHeight":720,"maxFps":30,"paused":false}`: the server's target and caps for this client's stream; the first one lets it send. |
| `video_keyframe_request` | `{"event":"video_keyframe_request","serverID":1,"roomID":2,"kind":"screen"}`: a viewer needs a keyframe (coalesced by the server to one per stream every 500 ms); the encoder makes the next frame one. |
| `video_settings` | `{"event":"video_settings","serverID":1,"settings":{…}}`: the server's settings changed (the same shape as `video-settings`). |
| `video_load` | `{"event":"video_load","serverID":1,"load":{"rooms":1,"cameraStreams":1,"screenStreams":1,"pausedStreams":0,"viewers":2,"maxTotalKbps":600,"demandKbps":4500,"allocatedKbps":600,"scaledStreams":2,"floorStreams":0,"measuredKbps":540}}`: the answer to `video-load` (`common.VideoLoad`): streams of each kind and the rooms they are in, paused streams (no viewer at Low or Full), forwarded viewers, the budget, the targets' egress before and after the budget, the streams it lowered (and those at their floor), and what the relay sent in the last second. |

| `video_drops` | `{"event":"video_drops","serverID":1,"roomID":2,"kind":"camera","streamSessionID":"0e2d…","streamDrops":{"StreamRateLimited":12},"sessionDrops":{"ByteLimited":4}}`: what the server's relay dropped of this client's stream since the run began, by reason, and of the session's datagrams before it knew their stream (protocol 44); at most once a second, when a count rose. |

### Video Stats

`video-stats` prints `serverID`, `roomID`, `encrypted` (the voice room is encrypted: every frame
sealed and opened), `error` (why the last stream failed or ended, or that a running one's frames are
all too large), and:

- `local`: per kind, `status` (`off`, `opening`, `starting`, `live`), `wanted`,
  `streamSessionID`, the server's `targetKbps`, `maxWidth`, `maxHeight`, `maxFps`, `paused`; the
  encoder's `width`, `height`, `encoderKbps` (the target it uses), `framesCaptured`,
  `framesEncoded`, `keyframes`, `encodeErrors`, `encodesRepeated` (encodes on top of one for
  each frame, because a frame was too large to send, #351), `convertTotalUS` (the capture
  thread's conversions to I420), `encodeTotalUS` and `encodeMaxUS` (wall-clock time of the encoder,
  libvpx's own threads working inside it, without the sending and its pacing, which run on the same
  thread: `paceWaitTotalMS`), `framesReplaced` (captured pictures a
  newer one replaced before the encoder took them); the network half's `framesSent`,
  `keyframesSent`, `fragmentsSent`, `bytesSent`, `sentKbps` (payload over the last second),
  `framesNoKey` (an encrypted room without a send key), `framesTooLarge` (larger than a frame
  may be), `framesUndecodable` (held back after one of those, until a keyframe goes out; #351),
  `framesSealFailed`,
  `framesNotJoined`, `fragmentsFailed`, `paceWaits` and `paceWaitTotalMS` (the pacer held the
  encode thread back); and what the server's relay dropped of this run, as far as it told
  (`video_drops`): `relayDropped` of the stream's own fragments and `relaySessionDropped` of the
  whole session's datagrams before their stream was known. `relayDrops` has the reasons.
  The sound of the screen (`kind` `sound`) is listed while it is shared. Its frames are 20 ms:
  `framesCaptured`, `framesSent` and `copiesSent` (each goes `twice` unless the session's caps are
  low), `framesSilent` (left out after a second of silence), `framesPaused` (nobody listens),
  `framesTooFast`, `framesLost` and `copiesLost` (by `sound-loss`), and in a `HAYCHAT_TEST_FAULTS`
  build `lastPacket`, how the last packet began before it was sealed, in hex.
- `remote`: per received stream, `userID`, `kind`, `streamSessionID`, `wanted` and `sent` (the
  subscription), `fragments`, `bytes`, `kbps`, `layer` (the highest temporal layer received in
  the last second, -1 for none), the reassembly counters `duplicates`, `late`, `mismatched`,
  `framesComplete`, `framesIncomplete`, `framesLost` (frames of the layers received that never
  came or stayed incomplete: the base layer always, a higher one while its frames keep coming;
  never what was not sent to this client while the stream was `off` or `paused`),
  the repairs (protocol 44): `fragmentsLost` (by the network, before any repair, as the receiver
  report counts them), `fragmentsAsked` (each try counts), `nacksSent`, `fragmentsRepaired`,
  `repairsUnused` (came too late, or the original did after all), `framesRepaired` (complete only
  thanks to a repair) and `repairRTTMS` (the measured time from a NACK to its repair, 0 before
  the first),
  `keyframes`, `framesDecoded`, `framesSkipped` (complete but not decodable: waiting for a
  keyframe, or after a lost layer 1 frame), `decodeErrors`, `tooLarge`, `openFailures`,
  `notSealed`, `noKey`, `keyframeRequests`, `width`, `height`, `waitingForKeyframe`,
  `waitingForKey` (the sender's voice key is not held yet), `decoderUnavailable`, the pattern
  sink's numbers and `sinkErrors`, `decodeTotalUS` and `decodeMaxUS` (wall-clock time of the
  decode calls), and with a `synthetic` sink `latencyCount`, `latencyMeanUS`, `latencyP50US`,
  `latencyP95US` and `latencyMaxUS` (capture to decoded picture, in buckets of 250 µs; only on
  one host, whose monotonic clock both clients read).
  A sound (`kind` `sound`) is listed while this client listens to it, not for every stream there is:
  `playing`, `framesPlayed`, `framesConcealed` (lost, and filled by Opus), `framesHeld` (the same
  while nothing came at all, as at the beginning of each `pauses`), `duplicates`, `late`,
  `fragmentsAsked`, `fragmentsRepaired`, `nacksSent` and `repairRTTMS` as above, `depthMS` and
  `wantedDepthMS` (how much is buffered and should be), `latenessMS` (how late frames come),
  `frequencyRatio` (the speed at which it plays, 0.995 to 1.005) and `offsetMS` (how far it is ahead
  of the picture, negative behind; only with `hasOffset`, which needs a decoded picture). What did
  not get as far as the buffer is in `soundDrops`.
- `network`: channel 3's `datagramsReceived`, `fragmentsDelivered`, `dropped` (by reason:
  `Malformed`, `Replayed`, `TooOld`, `BadTag`, `Inactive`, `FragmentMalformed`, `NotJoined`,
  `WrongRoom`, `SoundNotPlayed`, `FaultDropped`, `BeforeSession`), `datagramsSent`, `enetDropped` (of the datagrams
  sent, those ENet threw away, as in `voice-stats`), `sendFailed`, `nacksSent` (of the datagrams
  sent), `inboundOverflow` (the receive thread fell behind), `unknownStream` (fragments of no
  listed stream) and `reportsSent` (receiver reports).
- `relayDrops`: the relay's drops by reason, one entry `{"kind":"camera","session":false,
  "reasons":{"StreamRateLimited":12}}` per local stream that lost something, `session` true for
  the drops counted for the whole session; empty when the server reported none. The reasons are
  `common.VideoDropReason`'s names, as in the server's `video_drops_<reason>` status pairs.
- `soundDrops`: the same of what this client dropped of a sound that it listens to, before it was
  buffered: `{"userID":7,"reasons":{"NoKey":3}}`.

### Video Loss Injection

A client built with `-define:HAYCHAT_TEST_FAULTS=true` drops a share of the video datagrams its
network worker opened, before they reach the receive thread, as a lossy network would:
`HAYCHAT_TEST_VIDEO_LOSS` sets the share at start (0 to 1) and `HAYCHAT_TEST_VIDEO_SEED` the
splitmix64 seed (default 1); `video-loss FRACTION` changes it while the client runs (a normal
build refuses it). The drops are counted in `video-stats` as `network.dropped.FaultDropped`. The
same share of the `VideoNack`s the client sends is lost too, and of the repairs like of
everything else.

Each datagram is lost by chance, so in some seconds much more is lost than the share says: at 5 %
two receiver reports in a row can hold over 10 %, and the server then lowers the layer, as it
should. A proof of what the server does at a given loss uses `video-loss FRACTION even`: of the
original fragments exactly that share is lost, at 0.05 one of every 20 at a random place among
them, while NACKs and repairs are still lost by chance.

The round trip on one host is near zero, which makes repairs look better than they are.
`HAYCHAT_TEST_VIDEO_DELAY_MS` (0 to 2000), or `video-delay MS` while the client runs, hands each
received datagram on that much later. All of the added round trip is on the way to the viewer,
which is the same to the repair: a fragment is asked for after it should have arrived, so the
relay hears of it one round trip after it sent it, whichever way is the slow one.

A normal build compiles none of this.

### Video Proof

`dev/video-proof.sh` (`./dev.sh live --video`, and `--all`) drives headless clients through a real
server with a 640x360@15 pattern camera and screen: B receives A's camera at Low without asking
(base layer only, increasing pattern numbers, no decode error) and every layer at Full; A's screen
reaches B only after `video-watch`, from a keyframe; under 5 % injected loss B gets the lost
fragments again from the relay, decodes at least three of four frames and keeps the top layer, also
with 80 ms more round trip; at 30 % its layer falls to the base, the server coalesces its keyframe
requests, and its layer is back at the top about 15 s after the loss stops; frames of A that claim
a seal in the plaintext room are dropped by the relay, which A hears of (`video_drops`,
`relayDrops`); when that happens to the keyframe with which A's screen starts for B, B asks for
another one by itself after 2 s and sees the screen (#358); while B looks at another room for 10 s
(`video-viewing 0`) and a third client D goes on watching A's camera, what B is not sent does not
count as lost, so B keeps the top layer when it comes back (#376); as an admin A refuses a second
stream at one per room, ends the camera by turning camera video off, lowers the camera bitrate
(the target reaches A and its sent rate follows within seconds: from a few hundred kbps to under
100), scales both targets into a 600 kbps budget (and `video-load` shows A both streams lowered,
the budget in use and measured egress, while B, no admin, is refused) and pauses the screen nobody
watches; taking `share-screen` from the room ends B's share and refuses a new one; A leaving voice
empties B's list; and in an encrypted room A's camera opens for B and C, at B also under 5 % loss
with repairs, frames with a forged header fail to open at both, and after A removes C only B keeps
decoding. Last (protocol 58, #230) B shares camera and screen and A stops them with
`admin-stop-video`: B, who may not kick, is refused the same on A, and A on itself; B gets
`video_ended` for both with the reason, A's list empties, B stays in voice, and B's next start is
refused once, with the minutes left and the reason, at once, after a new voice join and after a reconnect; A's
moderation log has the entry. At the end (protocol 61, #226) A speaks for the sound of its screen
with `sound-announce` and `sound-send`: a start without a screen and one with sound turned off are
refused, B gets nothing of it until `sound-ask` and then each of 50 frames once although A sent them
twice, B's client, which does not watch the screen, never lists it, and it ends with its setting (the screen stays) and with the
screen. The proof restores the server's video settings, also after a failure,
and takes under three minutes.
`HAYCHAT_VIDEO_PROOF_ENCRYPTED=0` skips the encrypted stage and `HAYCHAT_VIDEO_PROOF_LOSS` sets
the injected loss that is repaired.

### Sound Proof

`dev/sound-proof.sh` (`./dev.sh live --sound`, and `--all`) plays the sound of a shared screen (#226)
between three headless clients, in a plain and then in an encrypted room. S shares a pattern and two
tones, 440 Hz left and 660 Hz right; A, an admin, watches; N is in the room and watches nothing at
first. All of them reach the server through `dev/tools/udp-tap`. No sound device is opened: every
client has its source and sink set, and SDL gets its `dummy` driver. The rows are those of the
[plan](plan/2027-01-02-shared-sound.md#8-harness-and-proofs), here in the order in which they run:

- **1, 2 and 8, for 11 s:** A's recording has each tone on its own side, the other one at least 40 dB
  lower, in one piece of ten seconds and with no frame made up (tried up to three times, because a
  busy machine makes gaps of its own). Nothing at all comes to N on the video channel, and the server
  sends no more than one sound takes. A plays it into its own microphone (`voice-echo-sim 120 0.5`),
  and with `voice-echo on` S's recording of A's voice has at least 20 dB less of the tone.
- **3:** with N listening too, so that S goes on, `voice-deafen`, `sound-mute` and `video-unwatch`
  each end what A gets within a second. When the last listener leaves voice, S hears that nobody
  listens (`paused`). Looking at another room (`video-viewing`) ends nothing.
- **5, for 12 s:** A loses 5 % at a round trip of 40 ms, buffers at least 75 ms and gets at least
  80 % of the lost frames again. At the same time S loses 5 % on the way to the server (`sound-loss`):
  the copies leave at most 10 % of those to N, and nothing comes twice. A request and its answer may
  be lost too, so when the first 12 s are not enough, two more windows are added to them.
- **6:** a file with three seconds of silence between two tones: in it S sends nothing after the
  first second, and in A's recording the pause is three seconds long (`voice-check --pause 3`). In the
  plain room the capture delivers the silence (`file:`), in the encrypted one nothing at all
  (`gaps:`). It is tried up to three times, because a machine that stands still right before the
  pause moves its beginning.
- **4:** the admin's switch, taking `share-screen` from the room, the end of the screen and
  `admin-stop-video` each end the sound, for S and in A's list.
- **7:** the beginnings of three packets, as they were before sealing (`lastPacket`), stand nowhere in
  what went through the tap, and the server told S of nothing that it refused as not sealed
  (`video_drops`).

It takes about three minutes with both builds of the client. `HAYCHAT_SOUND_PROOF_ROOMS` names the
kinds of room (`plain encrypted`). It puts the admin's switch for sound back, also after a failure.

### Video Measurements

`dev/video-measure.sh` (`./dev.sh live --measure`, #212; manual, never in CI) measures video
between headless clients on one host with the synthetic sources: CPU per stream (per thread
name from `/proc`: `hc-vcapture`, `hc-vencode` and libvpx's `vpx_enc_worker` at the sender,
`hc-vreceive` and `vpx_tile_worker` at a viewer, `hc-network` in both and in the server, where
it carries the relay), capture-to-decode latency from the marks, loss at 1, 5 and 10 % (also
with a longer round trip), the sent bitrate across a cap change, the server at the default
100 Mbps budget with viewers that have no video library (they reassemble and report but decode
nothing), a 1440p screen at 20 Mbit/s at 1 and 5 % loss and 50 ms more round trip, and a 4K screen
at 50 Mbit/s in a plaintext and an encrypted room (#351: the time to its first picture and what the
encoder does about frames that are too large). For the last two the script's server runs with
higher per-connection video limits. The client threads are named by `common.setThreadName`.
`HAYCHAT_VIDEO_MEASURE_SECONDS` sets the windows (20 s),
`HAYCHAT_VIDEO_MEASURE_DELAYS` the milliseconds added to the round trip in the second and later
loss runs ("50 100"), `HAYCHAT_VIDEO_MEASURE_RELAY_VIEWERS` the relay's viewers (12) and
`HAYCHAT_VIDEO_MEASURE_STAGES` which parts run ("1 2 3 4 5 6 7": idle, streams, loss,
bitrate, relay, large, detail); `dev/tools/video-measure-report.py` works out the numbers.

The repair schedule alone, without a server, codec or clock, runs in a unit test over simulated
round trips of 10 to 200 ms; `HAYCHAT_VIDEO_REPAIR_TABLE=1 odin test client
-define:ODIN_TEST_NAMES=client.testVideoRepairOverARoundTrip` prints its table, and
`client.testVideoRepairAtHighBitrates` one for streams of 3 to 50 Mbit/s. How large real keyframes
are at those bitrates is measured by `HAYCHAT_VIDEO_KEYFRAMES=1 odin test client -o:speed
-define:ODIN_TEST_NAMES=client.testVideoKeyframeSizes` (it needs the video library). What it costs
that no frame is larger than one may be is measured by `HAYCHAT_VIDEO_FRAME_LIMIT=1 odin test
client/vpx -o:speed -define:ODIN_TEST_NAMES=vpx.testMeasureFrameLimit`: text and noise that change
in every picture, up to 4K at 60 fps (#351).

The results and what they say about the defaults are in
[video-manual-test.md](video-manual-test.md#measurements).

## Encryption Keys

Protocol 16 gives every profile an encryption key and lets clients pin each other's keys
(e2ee-design.md section 3); protocol 17 encrypts direct messages with them (below).

- **The profile's key.** `config.json` in `--config-dir` holds the encryption key next to the
  identity key ([client configuration](client-configuration.md#keys)). The harness creates both
  on the first run of a profile and saves them at once, so a profile run twice keeps the same
  keys; every session publishes the bundle after signing in.
- **The key store.** Pins are written to `DIR/haychat/keys/<server fingerprint>.json` like the
  GUI writes them ([key store](client-configuration.md#key-store)), so a profile run twice keeps
  its pins and its verified marks.
- **`keyState`.** `unknown` (no pin, nothing heard yet), `not_set_up` (no pin and the server has
  no key: the account has not set up encryption yet), `unverified` (pinned on first use),
  `verified`, `key_changed` (the server names another identity key than the pin; `canEncrypt`
  false until `verify` or `trust-key`), `not_provided` (pinned, but the server has no key for
  it now), `invalid_key` (the server sent a key whose signature does not verify, or one older
  than the pin; the pin stays; neither this nor `key_changed` is replaced by the server saying it
  has no key), `awaiting_device_list` (protocol 50: a device of the account named a device list
  that the server has not sent; `canEncrypt` false until it is here), `awaiting_new_key` (the
  account removed a device, and none of its others has published a key since), `outdated` (protocol 43,
  #260: the server has only a version 1 bundle, for an account without a pin or with a version 1
  pin; one whose pin has an ML-KEM key reads `not_provided`).
- **`user_keys` fields.** `identityPublicKey` and `encryptionPublicKey` are the **pinned** keys
  in hex (empty without a pin), never the server's. `safetyNumber` is the number to compare (12
  groups of 5 digits, the same on both sides; in `key_changed` it is the new key's). A newer
  encryption key under the same identity key only changes `encryptionPublicKey` and `createdAt`: the
  account stays `verified` (protocol 50; before, a field `notice` said `set_up_again`). `message` is
  the sentence the GUI shows, empty when all is well.
  `kemAlgorithm` (protocol 39) is `ml-kem-768` for a pin made from a version 2 bundle, empty for
  a version 1 pin or none; `kemKeyLoaded` says whether that ML-KEM key is in memory (the key
  store keeps only its SHA-256, so it is false after a restart until the account is fetched).
  Since protocol 40 `canEncrypt` needs it too: envelopes wrap to the pinned ML-KEM key, so a version
  1 pin, or one whose key is not loaded, reads `canEncrypt` false (a version 1 account gets no wrap,
  PQ1).
- **When they arrive.** A `user_keys` event follows every key in a `ServerUserKeys`, so one for each
  device of an account with several, and every
  `ServerUserKeyChanged` (an account published a key it did not have before). Since protocol 43
  (#259) a new session does not fetch the pinned accounts' bundles, only their digests: it
  prints `user_key_digests`, then `user_keys` for each account in `fetching`. After a restart the
  others keep their `keyState` with `kemKeyLoaded` and `canEncrypt` false until the client needs
  the key and fetches it: on `user-keys`, on opening a conversation, and when it seals for a room
  or for voice. `dm` (with files too, #136), `send` and voice need nothing special: what waits for
  a key goes out when it arrives. `dm-plain` does not wait: it is refused with "the user's key is
  still being checked; try again" and fetches the key, so the same command works after the
  account's `user_keys` event. This account itself is never pinned or reported.

### Encrypted Direct Messages

Protocol 17 (e2ee-design.md 4.5, 4.6). Direct message events are printed **after** the client
opened them, from what it concluded, never from the raw envelope:

- **`encrypted`** the message is an envelope; **`signed`** its signature verified against the
  sender's pinned key (every opened envelope, and a valid plaintext fallback);
  **`decryptError`** why a message failed or is hidden: `no_key` (the server has no key for the
  sender and none was ever pinned), `own_key` (this profile has no valid encryption key),
  `replayed` (another message from the same sender carries the same client message ID),
  `unsigned`, `bad_signature`, or the `E2EEError` from `common/e2ee.odin` (`BadSignature`,
  `NoWrapForRecipient`, since protocol 49 `UnknownWrapKey` for a message sealed to a key this
  profile no longer has, …), else `""`.
- **`protection`** `encrypted`; `signed` (plaintext sent through the fallback, the GUI's
  "Unencrypted"); `failed` (`content` empty: "This message could not be decrypted", only when
  the sender's signature verified); `pending` (waiting for the sender's key; `content` empty);
  `hidden` (`content` empty: a message the window does not show, because its sender's
  signature was not verified (#82): no signature, a bad one, no key to check it with, or an
  envelope that failed at or before its signature check).
- **Waiting for a key.** A live message from someone this profile has not pinned yet waits while
  the client fetches the key, and its `direct_message` is printed once it opened. A message in a
  history page that waits is listed as `pending` and printed again as `direct_opened`.
- **Sending.** `dm` encrypts like the GUI and is refused when encryption is not possible;
  `dm-plain` is the fallback switch. The key store's `direct_conversations` remembers which
  conversations were encrypted ([key store](client-configuration.md#key-store)).
- **A refused seal** (protocol 49). When the peer's key changed and the client did not know yet,
  the server answers with `seal_refused`. The message goes back into the queue, the peer's bundle
  is fetched (`user_keys`), and the same message goes out again (`direct_queue` with `state`
  `sent`). After three refusals it returns to the draft. Edits (`dm-edit`) and room keys go out
  again in the same way.

`./dev.sh live --e2ee` runs `dev/e2ee-proof.sh` (also part of `--all`): alice and bob pin each
other and see the same safety number, alice verifies bob, bob restarts with the same key and is
still verified, then SQL hands out a third account's key as bob's, which alice sees as
`key_changed` until `trust-key`. Then carol and dan exchange encrypted direct messages both ways
(carol's first one is queued until dan's key arrives), eve's first message to dan is queued with
a file (#136: `direct_queue` with `"files":1`, and dan's saved copy must match), and carol's
history opens after a restart;
SQL finds no message text in `direct_messages` (envelopes only, empty content); dan's key store is
deleted and his old messages open again; and dave, whose key bundle SQL removed while he stays
signed in, cannot get carol's `dm`, while her `dm-plain` reaches him unencrypted and signed and
SQL finds its text. No client may print its encryption private key or log a message's text.

### Settings Files

`settings-export PATH` and `settings-import PATH [add-servers] [take-names]` (#68,
`client/headless_settings_file.odin`) do what the buttons in Settings → General do
([user guide](user-guide.md#exporting-and-importing-settings)). PATH has no spaces.

```json
{"ok":true,"cmd":"settings-export","path":"alice.json","servers":1}
{"ok":true,"cmd":"settings-import","path":"alice.json","changes":["Voice bitrate: 32000 bit/s (now 24000 bit/s)"],"names":[],"namesTaken":false,"newServers":["new.example, no key: HayChat trusts the first one it sees"],"serversAdded":false,"skipped":[]}
{"ok":false,"cmd":"settings-import","error":"This settings file was made by a newer version of HayChat. Update HayChat to import it."}
```

The lists are the lines the window's confirmation shows. `newServers` and `names` are listed
always, but servers are added (and connected to) only with `add-servers`, and names taken (which
reconnects) only with `take-names`. Like the harness's other settings, an import holds for this run:
the harness writes `config.json` only when it changes the account's devices or their keys
([Devices](#devices)).

### Key Backups

`key-export PATH PASSPHRASE` and `key-import PATH PASSPHRASE` (#84, `client/headless_key_backup.odin`)
do what Settings → Keys does ([user guide](user-guide.md#backing-up-your-keys)). PATH has no
spaces; the passphrase is the rest of the line, at least 12 characters, and appears in no result,
event or diagnostic. (A script that logs its commands must leave it out itself.)

It is the account's passphrase (#86). `key-export` gives it to an account that has none, which does
what `device-lock` does ([Devices](#devices)): this computer gets a key of its own and signs in
again. In an account that has one, another passphrase is refused ("This is not your account's
passphrase."). When the account's key in a file is locked with another passphrase than the file,
`key-import` needs that one from `device-passphrase` before.

```json
{"ok":true,"cmd":"key-export","path":"alice.hckeys","identityPublicKey":"<hex>","servers":1,"stores":1,"messages":{"conversations":2,"bytes":5120,"unreadable":0}}
{"ok":true,"cmd":"key-import","path":"alice.hckeys","identityPublicKey":"<hex>","servers":1,"stores":1,"messages":null}
{"ok":false,"cmd":"key-import","error":"The passphrase is wrong, or the backup file is damaged."}
```

`identityPublicKey` is the backup's account and `stores` the servers whose pinned contacts it holds.
Both commands derive the key on the harness's own thread, 0.1 to 1.2 seconds depending on the build,
before they answer. A refused import changes nothing: the profile stays as it was and stays
connected. An import makes this computer a device of its own in the backup's account
([Devices](#devices)), so a computer that is one of them already is refused ("This computer uses
this account already."): it can only add the messages.

`messages` (#85) is `null` when the backup has none. `unreadable` counts, for an export, the
conversations whose files did not open and are not in the backup, and for the other commands the
damaged parts of the backup.

`key-add-messages` answers once the backup is open and is refused for another account's
("This backup is of another account.") or one without messages ("There are no messages in this
backup."). The messages are then checked and added on a thread of their own, which waits up to 30
seconds for servers that have not told it about a sender or a room. A `key_messages` event says what
became of it, also after a `key-import` over the same account:

```json
{"event":"key_messages","error":"","messages":3,"edits":1,"present":8,"removed":0,"refused":0,"skipped":0,"damaged":false,"text":"3 messages were added."}
```

`messages` and `edits` were added, `present` were there, `removed` were deleted here, `refused` did
not pass the checks, `skipped` conversations were left out, and `text` is what Settings → Keys says.

An import asks nothing here: the window's confirmation (which servers, which accounts are lost)
is for a person. So is its **Restore without the messages**: a `storage.key` that cannot be used
fails a `key-import` with messages. The old account's sessions end without a
`disconnected` event, and events that no `wait` had taken yet are forgotten, so follow it with
`wait connected`. Server IDs start above the ones the profile had, so read them from the next
events.

To restore into a new profile, start it with `--offline`:

```sh
haychat-client --headless --offline --config-dir ./restored
key-import alice.hckeys correct horse battery staple
wait connected 10000
```

`./dev.sh live --message-cache` proves the messages in a backup (its last steps), and
`./dev.sh live --key-backup` runs `dev/key-backup-proof.sh` (also part of `--all`). alice (an
admin), whose account gets its passphrase first, and bob verify each other and exchange encrypted
messages, in a conversation and in an encrypted room; alice exports (a short passphrase, one that is
not her account's and a path inside the profile are refused), adds
carol to the room so its log moves on, and quits for good. A new profile refuses the backup
under a wrong passphrase, unchanged, then restores it: it is the same account with the server's key
already pinned, and a device of its own with new keys. bob is verified, the room's log verifies at
the newer version, and the old messages open with the key from the file. bob's client, running all
the time, reports alice verified, with one device more, and messages open both ways. Then the
account makes a new encryption key there, which bob's client takes. The same backup is refused on
that computer and makes a third one out of another profile, which removes the second, with the
passphrase and not without. The second
takes the backup too and is back as a new device: the file does not undo the removal, and what this
profile learned since stays, such as carol, whom it verified and the backup does not know (#367).
bob and carol end with the same three devices of alice's. No client may print a passphrase or a
private key, and alice's account key may be in none of her three profiles.

A backup holds only the digests of the contacts' ML-KEM keys, so the proof also follows the key
digests (protocol 43). After the restore bob's digest matches (`user_key_digests`) and bob's bundle
is not fetched until the restored client's first message, in the encrypted room, needs it. carol,
who was away, fetches alice's keys once, because the account's digest covers all of its devices.
Carol's first direct message goes out, and carol's next sign-in finds the digest to match. The
restored profile's first direct message after a restart does too.

### Message Cache

The harness caches encrypted messages in its profile like the window does (#85,
[client-configuration.md](client-configuration.md#message-cache)), under `--config-dir`.
`message_cache` events follow it:

```json
{"event":"message_cache","action":"loaded","serverID":1,"kind":"room","conversationID":5,"damage":"","reason":"","stats":null}
{"ok":true,"cmd":"cache-stats","serverID":1,"kind":"room","conversationID":5}
{"event":"message_cache","action":"stats","serverID":1,"kind":"room","conversationID":5,"damage":"","reason":"","stats":{"usable":true,"messages":6,"edits":1,"hidden":1,"erased":1,"records":10,"bytes":5211,"fileID":"<hex>"}}
```

- `loaded`: the conversation's file was read, which happens when its first message, a page of its
  history or the [message sync](#message-sync) needs it. `damage` says what was wrong with it, joined with commas, or is empty: `short`
  (it ends before what the key store says was on the disk), `other-file` (not the file the key
  store names), `records` (parts of it do not read), `unreadable` (the whole file did not open and
  was moved aside), `missing` (the key store names a file and there is none).
- `stats` answers `cache-stats`: `messages` and `edits` are the ones that are shown, `hidden` those
  only the server says are gone (erased a week later), `erased` those of which only the IDs are
  left, also when the file never had the message. `records` counts every record ever added to this file, `bytes` is its size. `usable` is
  false for a newer client's file or `storage.key`.
- `write-failed`: a file could not be written; `reason` says why. It is printed once until a write
  works again.

`./dev.sh live --message-cache` runs `dev/message-cache-proof.sh` (also part of `--all`) with alice
(an admin), bob and a direct conversation and an encrypted room between them:

1. Both write. bob's profile then has `storage.key` and one file per conversation, mode 600, and
   none of the texts is in them in the clear.
2. An edit adds to bob's files, a delete signed by its author erases, and one that only the
   server vouches for (alice deletes bob's message as an admin) hides.
3. While bob is away alice edits, deletes and writes, and SQL replaces the sealed bytes of the older
   messages on the server. bob's next start shows them all the same, with the edits, and without
   what was deleted: they come from the files.
4. bob's room file is replaced by the copy from step 2. The next start reports `short`, and the
   later messages come back from the server; the one deleted since stays deleted.
5. One byte is changed in two records. Every other message opens; the one the server still has
   comes back, the other one cannot be decrypted, and a `.damaged` file is beside the file.
6. The file is deleted (`missing`). What the server still has comes back into a new one, what only
   the file had does not.
7. bob adds only the messages his profile lacks (`key-add-messages`) from the backup he made in
   step 3: what step 6 lost is back, and nothing alice deleted. A backup without messages and
   somebody else's are refused, and one that was cut says that it is damaged.
8. A new profile restores the backup and shows messages whose bytes the server lost. It has a
   `storage.key` of its own, and no import leaves a directory behind.
9. alice removes bob from the room. The file stays for now, and still no text is in the clear.

### Message Sync

After every sign-in the harness fetches the encrypted messages it lacks, like the window does (#85,
[protocol.md](protocol.md#message-sync-protocol-53)), without a command. `sync-status` says how far it
is:

```json
{"ok":true,"cmd":"sync-status","serverID":1,"on":true,"complete":true,"historyID":"<hex>","signedInSeconds":41,"directCursor":88,"pages":2,"items":14,"fullPages":0,"refused":0,"restarts":0,"marksSent":3,"conversations":[{"kind":"room","id":5,"latest":87,"cursor":87,"mark":87,"toldMark":87,"waiting":0,"leftBehind":0}]}
```

- `on` is false while the client is not signed in, or cannot keep messages. `complete` means that
  every conversation's cursor is at what the server last said and is on the disk, and nothing is
  being asked. Wait for it instead of a time.
- `pages` and `items` count what this session fetched. `fullPages` counts history pages that had to
  be asked for a second time with their sealed bytes: anything but 0 means that the client thought
  it had messages that it does not have. `refused` counts cursors that were not written because
  a message before them was not, `restarts` how often everything was read from the beginning, and
  `marksSent` the messages with marks.
- In each conversation, `latest` is the number of the newest change it was told of, `cursor` and
  `mark` are what is on the disk, and `toldMark` is what the server was told in this session (-1 for
  nothing yet; a conversation's marks are at least 10 seconds apart). `waiting` counts items that
  wait for a key, a member log, a sender or a device, and `leftBehind` those the client gave up on.

`./dev.sh live --message-sync` runs `dev/message-sync-proof.sh` (also part of `--all`) with alice (an
admin), bob, an encrypted room and a direct conversation. Nobody opens a conversation in it before
it was fetched:

1. While both are there, bob's cursors follow without a question, and the server has bob's marks.
2. While bob is away alice writes, edits a message twice and deletes some, and SQL gives bob 120 more
   direct conversations, each with a deleted message. bob's next start fetches everything. SQL then
   replaces the sealed bytes on the server, and the history shows the messages from bob's disk.
3. The next start asks what changed, and fetches nothing.
4. alice writes on a new chain, SQL deletes bob's copy of its key, and alice goes away. The messages
   wait, and bob's mark stays before them, until alice is there again.
5. The end of bob's room file is cut off. The cursor goes back, and what is missing comes again.
6. A copy of bob's profile without key store and messages fetches what the server still has. One of
   the two becomes a device of its own (#86), and each has its own marks on the server.
7. A key backup from before two messages is refused by bob's own profile, which has nothing to fetch
   afterwards, and restored into a new profile, which fetches the two.
8. `deploy/sql/new-history-id.sql` runs. bob's next start reads everything once more and has it
   already.

### Devices

Messages, encrypted rooms and voice between accounts with several devices (protocols 54 and 55,
#86). An event about a message or an edit has the field `device` only when there is something to say
about the device that signed it:

| `device` | Meaning |
| --- | --- |
| `removed` | The account had removed this device when the client first saw the message, or the client does not remember seeing it earlier; the window marks the row |
| `account_key_removed` | Signed by the account key itself, which a known list has removed; the window says so in the message's menu |

`room_chat`, `room_history`, `room_opened`, `direct_message`, `direct_history`, `message_edited`,
`message_edits`, `message_reports` and `message_report_checked` have it. A message by a device, or
with a device list, that the client does not know waits (`protection` `pending`, `decryptError`
`unknown_device`), until the server has answered. One that has no wrap for this device has
`decryptError` `NoWrapForRecipient`. In an encrypted room a message by a device that the member log
did not have at that epoch is `hidden` (protocol 55).

These commands (`client/headless_device.odin`) do what the window does about the account's devices,
with the same procedures:

| Command | Meaning |
| --- | --- |
| `device-list [USER_ID]` | The devices of this account, or of another one, that this profile knows: `{"ok":true,"cmd":"device-list","serverID":1,"userID":4,"devices":[{"key":"5b37…","name":"Work laptop","addedAt":1766534400,"removedAt":0,"self":true,"online":true,"lastSeenDay":20454}]}` (`name` is there only for this account's devices that have one, `removedAt` 0 while it is active, `self` this one; `online` and `lastSeenDay`, in days since 1970, are what the servers say, and only of this account's devices when it has several). A contact's come with its keys, so run `user-keys` for it first |
| `device-status` | This computer: `{"ok":true,"cmd":"device-status","key":"5b37…","isAccountKey":true,"standing":"active","copyQuestion":false,"choosing":false,"olderKeys":0,"encryptionKey":"<hex>","hasPassphrase":false,"isLocked":false,"lockedAt":0,"offered":"","offeredAt":0,"notice":"None"}`. `standing` is `active`, `removed` or `no_room` (five others were there first), by the account's own lists; `copyQuestion` that it asks whether a copy of its profile is in use; `choosing` that it asks which of five computers is not used any more; `olderKeys` counts the encryption keys that only open what was sent to them; `hasPassphrase` that the account has one, as far as this computer knows, and `lockedAt` since when (Unix seconds); `isLocked` that the account's key is here only behind it; `offered` is `open` while this computer asks whether it was the user who set a passphrase on another one, `refused` after a no, and else empty, and `offeredAt` since when that passphrase is there; `notice` names what the window would say now (`OwnDeviceNoticeKind`) |
| `device-add DIRECTORY` | The harness's own: writes the profile that a copy of this one becomes on another computer into a new directory, with keys of its own and this one's for opening, and puts it on the account's list, which goes to the server at once. The answer has its `key` |
| `device-add-dated SECONDS DIRECTORY` | The harness's own: `device-add` with another day on the list (Unix seconds). That is what somebody can write who has the account's key (#442) |
| `device-remove KEY` | Takes a device off the list, by its key or the beginning of it. This one and every other get a new encryption key |
| `device-lost KEY [SINCE]` | The device was lost or stolen, since then (Unix seconds; without it, nobody knows since when). Takes it off the list as `device-remove` does, if it is still there, and takes back what it said of contacts and names. A later `device-lost` for the same device replaces the time |
| `device-lost-list` | What there is to say about lost devices on the selected server, without asking it: `{"ok":true,"cmd":"device-lost-list","serverID":1,"lost":[{"key":"5b37…","since":0}],"questions":[{"roomID":12,"userID":7,"device":"5b37…","deeds":["LetIn","MadeManager"],"status":"Open","by":4,"way":"Sign","refusal":"","text":"…"}],"rooms":[{"roomID":12,"note":"…","tell":[9]}],"takenBack":[{"userID":7,"device":"5b37…","mark":true,"key":false}]}`. A question's `userID` is 0 for who may invite people, `deeds` has `LetIn`, `MadeManager`, `TookOut`, `TookManager` and `SetAccess`, `status` is `Open`, `Stays` or `Undo`, and `by` signed the last of it. `way` is how it can be undone: `Sign` (as a manager), `Server` (with the permission to manage members), `Help` (the server does it for a member) or `Manager` (somebody else has to). `refusal` is why the server does not help. `rooms` has those in which this client writes nothing before that, with the members to tell. `takenBack` has the contacts to compare again |
| `device-undo ROOM_ID USER_ID stay\|undo` | Answers one question of `device-lost-list`, with user 0 for who may invite people. The client undoes it as soon as it can and says nothing more here: ask `device-lost-list` again, or wait for `room_log`. `device-undo stay-all` answers every open question on all servers with `stay` |
| `device-tell ROOM_ID [TEXT]` | Sends a direct message to every member in `tell`, with the client's own words if there is no text: `{"ok":true,"cmd":"device-tell","roomID":12,"sent":1,"members":1}` |
| `kept-messages [NUMBER]` | Only on a computer that was removed: what it still has, without a server. Without a number the conversations: `{"ok":true,"cmd":"kept-messages","conversations":[{"number":0,"kind":"Room","id":12,"title":"#garden"}]}` (`kind` `Room` or `Direct`, whose `id` is the user's). With one all its messages, the oldest first: `{"ok":true,"cmd":"kept-messages","number":0,"title":"#garden","messages":[{"messageID":31,"userID":7,"sender":"bob","text":"hello","isEdited":false,"isBroken":false}]}` (`isBroken`: it does not open) |
| `delete-everything` | Only on a computer that was removed, when its account has another one: deletes everything that HayChat has in the profile, without asking, and exits: `{"ok":true,"cmd":"delete-everything","path":"/home/…/haychat","left":[],"manual":[]}`. `left` says what is left there and why, and `ok` is false when that includes something of HayChat's. `manual` has the key backups and the very old config that the user has to delete |
| `device-become [KEY]` | Makes this computer a device of its own, in the place of the device with that key if there is one. Its sessions end and sign in again |
| `device-copy yes\|no` | Answers the question whether a copy of this profile is in use on another computer |
| `device-offered yes\|no` | Answers the question whether it was the user who set the passphrase that came from another computer (#463). `yes` also takes back a `no`. Without a question it is refused |
| `device-name KEY [NAME]` | Gives one of the account's devices a name, by its key or the beginning of it, or takes away the one that was given here. The account's other devices hear of it |
| `device-told USER_ID` | What the account's other devices said of a contact on the selected server, without asking the server: `{"ok":true,"cmd":"device-told","userID":4,"pinned":true,"verified":true,"verifiedHere":false,"told":[{"device":"5b37…","vouchedAt":1766534400,"verifiedAt":1766534400,"via":[]}]}`. `verifiedHere` is the mark that was made on this computer. In `told`, `vouchedAt` is when that device's word came that this is the contact's account key (0 when this one knew it already), `verifiedAt` when it said that the numbers were compared (or 0), and `via` whom it had that from |
| `own-messages` | Whether the account's devices have told each other everything, on all servers: `{"ok":true,"cmd":"own-messages","awaited":false,"unsent":0,"unread":0,"whole":["5b37…"]}`. `awaited`: a restored profile still waits for them on the selected server and encrypts nothing there. `unsent`: for how many devices the servers do not have everything yet (at least 1 until the client has looked, and not counting the heads of rooms' logs, which it looks through every half a minute). `unread`: messages that are not confirmed yet. `whole`: the devices that have said everything they know in this run |
| `device-lock PASSPHRASE` | Gives the account its passphrase, or another one after `device-passphrase` with the one of now. The rest of the line, at least 12 characters. The answer comes when `account.dat` is written. Then this computer gets a key of its own if it has none, and signs in again; the account's key leaves `config.json` after that, when `device-status` has `isLocked` |
| `device-passphrase PASSPHRASE` | The account's passphrase for the next command, and for no other. `device-add`, `device-remove`, `device-become` and `device-copy yes` need it in an account that has one, and are refused with "This needs your account's passphrase." without it. It is not checked before that command, and always answers `ok` |

A client that is refused as a removed device when it starts ends with exit code 2, as after every
other failure that is not retried. The device's key, the lists and the older encryption keys are in
`config.json` ([client-configuration.md](client-configuration.md)), which the harness writes for a
change of them and for nothing else.

**A script that copies a profile directory** gets a second device of the account: when both have
signed in, the one that comes second notices it and gets keys of its own. A copy without its key
store cannot notice anything, so there it is the original, at its next sign-in.

`./dev.sh live --devices` runs `dev/device-proof.sh` (also part of `--all`). It runs
its own server on a fresh database that it creates and drops (UDP port `HAYCHAT_DEVICE_PROOF_PORT`,
default 12354). `dev/live-proof.sh` passes its server binary in `HAYCHAT_SERVER_BIN`; run alone, the
proof builds one. alice gets three devices, bob two and later a third:

1. Every device signs in as its account, and everybody knows all five.
2. Direct messages from devices whose keys are not the account's: all five read each one. The
   server has the text nowhere, the core once and one wrap for each device.
3. The same in `#general`, where messages are signed and not encrypted.
4. Another device of the author edits and deletes, in both places. Every edit is `verified` and
   every delete the author's.
5. An encrypted room that one device of alice's makes and another lets bob into. The member log has
   every device, everybody reads everybody, and a chain has one wrap for each device.
6. A call in that room between a device of alice's and one of bob's. alice adds a fourth device: the
   server writes it into the log, both make new voice keys and still hear each other. The new device
   has no older encryption key. It reads alice's messages from before, because her other devices give
   it the key. It never reads bob's from before (`before_device`), and its sync is done with them. It
   takes the call over.
7. That fourth device lets carol in, and carol reads along. alice removes it: its session and its
   call end, bob's client makes a new voice key at once, everybody sees that carol was added by a
   device that alice has removed since, and alice removes carol. Neither has a wrap for what
   comes next, and alice's other devices all have new encryption keys.
8. bob adds a third device, which reads what was sent to the one it was copied from. The server
   shows it a member log that differs in one byte from everybody else's. With the first key that it
   gets, it says "This room's member list was changed on the server".
9. That device's key is missing on the server while alice signs in, and is put back without a word.
   Her next message is refused (`seal_refused`) and goes out again by itself, for all of them.
10. bob removes the third device. Its session ends and it cannot come back, new messages have no
   wrap for it, and what it sent before is `removed` for a device of alice's that sees it only now,
   and for no other. In `#general`, of which no client keeps anything, it is `removed` for everybody
   who starts again.
11. The server is started again on rows from before the removal. alice's client gives it the list
   again, and the removed device still cannot sign in. bob's keys are from before the removal, so
   her message waits (`keyState` `awaiting_new_key`) until a device of bob's has signed in.
12. A copy of erin's profile starts beside the first. It becomes a device with keys of its own
   without a question, and both read everything.
13. A backup of the first (`key-import`) becomes a third device. One of the second, which has quit
   for good, becomes a fourth (`key-import-gone`): it reads what was sent to the second meanwhile,
   the second is removed after that, and the others have new encryption keys.
14. A copy of the first from before all that starts. It becomes a device, reads what was sent to the
   first until its key changed, and everything from now on. A copy of that one asks
   (`copyQuestion`), gets a key with `device-copy yes`, and a copy of that one finds five devices and
   takes the place of one (`device-become`).
15. gina compares hugo's numbers on her first computer. The second has the pin and the mark without
   asking the server, says whose word it is, and names given on either appear on the other. A third
   was added and never started: it gets everything when it starts. A name that is given while two of
   them are off, and told by a client that was started again in between, waits in the server's
   database, where it cannot be read. After a restart of the server too, each of the two gets it when
   it comes, and then nothing is left there.
16. hugo removes a computer. gina's second one hears of it, and her first has a key backup from
   before. The server goes back to rows from before the removal. The restored profile waits for the
   second one (`own-messages`), knows of the removal from it (`device-list` has it as removed), and
   its message has no wrap for the removed computer.
17. ida, who has two computers, gives her account a passphrase on the first (`device-lock`). That one
   gets a key of its own in the place of the account's, which is nowhere in its profile any more.
   Nobody gets a new encryption key because of it, and june and she read each other as before. She
   removes the second computer: not without the passphrase, not with a wrong one. An old copy of the
   first, from before the passphrase, becomes a device by itself. All of it holds after a restart and
   with another passphrase.
18. kate has three computers, and the third is off while she sets a passphrase on the first and changes
   it on the second. Each of the two gets the other one's locked key by itself, asks about it
   (`device-offered`), and has what it had until the answer. The third has the clear key on its disk
   until it is started and has its answer. Then it has the last locked key and nothing else, and it
   removes the second computer with the last passphrase and not with the first. The removed one does
   not get a passphrase that is set after that, and nothing waits for it on the server. At the end no
   profile has the clear key, and only the removed one an older locked key. What the first computer
   had compared and named is its word on the others by the key that it has since. The server has no
   locked key that it could read.
19. mona's second computer is stolen. In an encrypted room it lets nora in, makes nora a manager and
   lets members invite people. It says that nora's numbers were compared, names mona's third computer
   and joins a call. The first computer removes it with `device-lost`, while the server hides the
   removal from the room's member log. Both others lose the mark and the name, both ask about nora and
   about the access (`device-lost-list`), and neither writes in the room. With the answers
   (`device-undo`) the first one undoes all of it. The messages that waited go out when the log shows
   the removal as well. nora and the stolen computer have a key for none of them, and the stolen one
   cannot sign in any more.
20. omar is a member of a room where members may invite people. His second computer lets piet and
   quinn in and is lost. Without a day, only a manager can undo that. With a day after piet came the
   server refuses (`AddedBefore`), with an earlier one it takes piet out. It does not take out quinn,
   who was let in more than 90 days ago (`AddedTooLongAgo`). omar's computer holds its messages for
   the room and writes to mona, the manager (`device-tell`). mona takes quinn out, and omar's message
   goes out once.
21. rosa's only computer is stolen. She restores her key backup on a new one with `key-import-lost`:
   the old one's session ends at once, and it cannot sign in any more. When it turns up again,
   `kept-messages` has everything from before that, with the names, and nothing from after it.
   `delete-everything` leaves only a file and a link that rosa made in the folder, and names both and
   the key backup. That one and what the link leads to are unchanged.
22. Somebody adds a computer to tina's account with `device-add-dated`, a hundred days back. uwe's
   `dm-lines` have the line below the messages that were there, with that date, and after his next
   message and a restart it stands at the same place. A computer that tina adds while uwe's is off
   has its line before the next message, without a date. The key store of uwe's client has the time at
   which that client ended as the last one at which the server was heard (#442).
23. Somebody has a copy of the profile of vera's only computer and gives it a passphrase without
   signing in (`--offline`, `device-lock`), while hers is off. will's `dm-lines` say once that a device
   with a new key took the place of her first one, also after a restart and on his second computer,
   which was off, and `devices` has both days. When vera's computer comes, its `notice` is `Offered`,
   and will reads that she added a device (#453).
24. vera does not answer. Her computer keeps the account's key, sends and reads, and asks again after a
   restart. Somebody removes it from the account with the passphrase that they set: it comes back with
   its key (`device-become`) and still asks. She says no (`device-offered no`) and removes the other
   computer, which loses its session and cannot sign in again. After one more restart she is not
   asked about the same passphrase (#463).

No client may print a passphrase or a private key.

## Encrypted Rooms

Protocol 18 ([protocol.md](protocol.md#encrypted-rooms-and-the-member-log-protocol-18)).
`room-create text,admin-invite,encrypted NAME` creates an encrypted room: the server answers
`room_created` with `"encrypted":true,"logVersion":0`, the client signs the log's Create entry,
and the server's echo arrives as `room_log` with `logVersion` 1. In encrypted rooms
`room-add`, `room-remove` and `room-leave` sign log entries (a removal by an admin who is not a
manager goes to the server, which writes an unsigned Remove), `room-manager` and `room-access`
sign manager changes and access switches, and every change reaches the room's members and
managers as `room_log`. Like the other room commands, the harness does not check the log's
rules before sending, so the server's refusal shows (`protocol_error` "You may not make this
change to the member list", "The member list changed on the server; try again", "This
encrypted room is full", …); the GUI checks them first and says who to ask.

Since protocol 19 `send` to an encrypted room seals the message with this session's sender
chain ([protocol.md](protocol.md#sender-chains-in-encrypted-rooms-protocol-19)): the first one
in a session (and in each epoch) answers `"queued":true` and goes out once the server stored the
chain's distribution (`room_queue` with `state` `sent`). Room messages are printed after the
client opened them, with `encrypted`, `decryptError`, `epoch` and `protection`; one that waits
for its key is printed when it opens (`room_chat` for a live one, `room_opened` for history).
The same holds for plaintext rooms since protocol 22: `send` signs every message, and a
message from a sender this profile has not pinned yet waits for the sender's key (fetch it
first with `user-keys` to read a history page at once).
`room_key` and `room_key_request` show what happened to key envelopes and key requests, and
(protocol 20, Full history rooms) carry `forwarderID`: on `room_key` the account that forwarded
a `RoomKeyForward` envelope, on `room_key_request` this account when it forwarded one, 0 for a
`SenderKey` envelope. `room_key_request` lines also print each chain an inviter forwards after
its `room-add`, and `outcome` `not_held` when this profile does not hold the chain asked for;
`room_key` has `not_allowed` for a forward the client refused (a From join room, or a
forwarder who was never a member at the same time). Since protocol 34 (#78) a chain someone
else sent is `unchecked` until a message of it opens with it (then `room_key` `stored`); one
whose message does not open is `rejected`: the client sends `ClientRejectRoomKeyEnvelope`, logs
`[E2EE] Rejected key envelope …` to stderr, and fetches the room's envelopes and asks for the
chain again after a back-off. A forward the client refused (`not_allowed`) or that did not open
(`failed`) is rejected the same way. And
`room-keys ROOM_ID [fetch | forge-forwards on|off]` lists the chains a profile holds (never a
key) and switches the test-only forged forwards. `voice-join` is
refused ("voice is not available in encrypted rooms yet").

`dev/e2ee-proof.sh` (`./dev.sh live --e2ee`) creates encrypted rooms, adds and removes members,
inserts an unsigned and a non-manager's entry by SQL with `room-log-entry`, and checks that the
clients refuse those logs. For sender chains it exchanges sealed messages, checks that a
non-member gets neither keys nor history, that a restart of the sender starts a new chain (every
stored message at its own chain position), that no message text is in `chat_messages`, that a
deleted key store is rebuilt from the server, that an account invited to a From join room reads
only what follows, that a removed member gets no key for what follows, and that an account
inserted into `room_members` by SQL opens nothing. For Full history (protocol 20) ra and rb
send in a Full history room, rb sends again from a new run while ra is offline (a chain ra
never holds), ra invites rc and forwards the two chains she holds, rc reads all three messages
(rb's newest chain re-sealed by rb on request, ra answering `not_held`), then with rb offline ra
invites re and rc forwards rb's chain to re on request; SQL finds forward envelopes only in the
Full history room. For bans (protocol 32, #72) ra adds a new account rd to an encrypted room and
to a second one whose log SQL damages, then bans rd: `admin_result` reports one removal and the
damaged room in `failedRoomIDs`, ra's log shows "the server removed" rd in a new epoch, and
after ra sends and unbans rd, rd signs in but is refused the room's history and keys, never
sees the message sent during the ban, and no envelope of the new epoch has a wrap for it.
Then (protocol 34, #78) rc invites rf with `forge-forwards on`, so rc's three
forwards to rf carry wrong keys and are stored first; rf rejects all three when their messages
do not open, the server deletes those copies, and rf reads every message once the other
members' copies arrive, holding the three chains checked.
Then (protocol 33, #195) a new account rf is made the only manager of an Admin invite room with
ra and rc, and ra bans it: both remaining clients verify the server's Remove and RemoveManager
("the server removed rf as a manager", no manager left), `admin_result` says the room has no
manager left, ra and rc keep exchanging sealed messages, and the server refuses an add rc signs.
For member log repair (protocol 35, #196) rd is refused `room-log-status`, ra's lists the room
the ban step damaged (version 3 `Unsigned`, `goodVersion` 2), `room-log-truncate` to version 1
is refused and to version 2 applies (the forged entry gone, ra and rd the members); a second
room damaged the same way, with rc put in `room_members` by SQL, is repaired by
`deploy/sql/truncate-room-log.sql` through psql, after which `room-log-status` finds it
intact; and ra and rd, restarted because both refused the damaged log in their run, verify the
room at version 2, ra adds rc with a signed entry and sends, and rd opens the message.
For old history (#257) ra and ph, in a room and a direct conversation, each send a message; SQL
turns the envelopes of ra's into version 1, and `deploy/sql/delete-v1-history.sql` through psql
first counts them and changes nothing, then with `-v confirm=1` deletes them: both clients,
still connected, fetch the histories again and show ra's messages with `removedByServer` and no
content, and ph's as before.
For key digests (protocol 43, #259, #260) an admin ka pins kb, kc and ke and signs in again:
`user_key_digests` lists all three as matched and no bundle arrives, and ka's next message in an
encrypted room fetches kb's bundle first, so kb opens it. Then SQL gives kc another identity key
and turns ke's and kf's bundles into version 1 rows: at the next sign-in ka reports kc as
`key_changed` unasked, ke, whose pin proves it had updated, as `not_provided`, and kf, never
pinned, as `outdated`. `dm` to each of them is refused, and once kf signs in again ka can
encrypt to it.
For refused requests (#285) SQL renames a table for a moment, so the server refuses what needs it
(`protocol_error`): the fetch of qb's key for qa's first `dm`, of qc's for a `room-add`, and the
distribution of qa's first chain in an encrypted room. With the table back and no further command,
qa's client asks again after its pause (2 to 3 seconds after the first refusal, 5 to 7.5 after the
second) and the message (`direct_queue`, `room_queue` with `state` `sent`) and the add (`room_log`)
go out, each once.
For renewed keys (protocol 49, #85) nb makes a new encryption key (its `encryption_*` keys are
taken out of `config.json` while it is stopped), and SQL puts the old bundle back until na, nc and
nx have pinned it. na's message sealed to it is stored, and nb shows `UnknownWrapKey`. Then SQL
gives the server the new bundle, behind its back: na's `dm-edit`, nc's `dm` and nx's first room
key each get one `seal_refused`, and go out again without a command. nb opens the message and the
room message, and SQL finds every envelope in version 3 with the new key's name. Last, na has a
message queued while the server cannot hand out bundles, an admin kicks it, and nb makes another
key. After na's `reconnect` the message arrives and opens.

## Read State

The server keeps a read marker (the newest message ID read) per account and room and per
account and direct conversation (protocol 11). `rooms`, `room_list`, `conversations`, and
`users` carry each conversation's `lastReadMessageId` (0 when never marked) and
`unreadCount`: in a room, messages from others after the marker, or without a marker, those
that arrived after you joined; in a conversation, the peer's messages after the marker, or all
of them without one. Counts stop at 100. Between lists, the harness counts live messages the
way the GUI does: a `room_chat` or `direct_message` from someone else, newer than the marker,
adds one; your own never do. A `read_marker` event replaces the marker and the count.

**The harness never marks anything read by itself.** The GUI marks the conversation that is
selected while its window has input focus; the harness has no window, so nothing is ever
"viewed" and every message from someone else counts until an agent sends `read`. That keeps
counts deterministic for scripts: `send` selects its room, but nothing clears a badge behind
the agent's back.

### New Account

`new-account NAME` (#468, `client/headless_new_account.odin`) does what **Make a new account…** in
Settings → Devices does ([client configuration](client-configuration.md#a-new-account)): the profile
gets a new account with that name, on the same servers. It asks nothing and makes no backup, so send
`key-export` first if the old account is still needed. The answer is only that it has begun. It can
take 3 seconds, and a `new_account` event says what came of it:

```json
{"event":"new_account","error":"","identityPublicKey":"<hex>","isStillListed":false}
```

`identityPublicKey` is the account that the profile has now, which after an `error` is the old one.
`isStillListed` is true when the old account has other computers and no server has confirmed that this
one is off their list: always when the account has a passphrase, because the command does not take one.
The old account's sessions end as after a `key-import`: without a `disconnected` event, and the next
`connected` has another server ID. `--name` sets the name at every start, so start the client with the
new one afterwards.

`./dev.sh live --new-account` runs `dev/new-account-proof.sh` (also part of `--all`), with a server and
a database of its own (UDP port `HAYCHAT_NEW_ACCOUNT_PROOF_PORT`, default 12355):

1. alice is an admin with two computers, and one gets a new account. The server has it under another
   account ID, as no admin, and that computer is off alice's list. None of the old account's keys is
   in a file of the profile. What bob writes to alice comes to her other computer alone, and what he
   writes to the new account only to that one.
2. A copy of the old profile is refused, and after a restart the new account is the same.
3. carol backs up her account before the new one. On another computer the file brings her back, with
   what bob wrote to her before, and her two accounts write to each other.
4. The server becomes Invite only. erin's new account gets `registration_required`, is not in, and
   the server has no such account. With a code it signs up.

## Registration

Protocol 25 (#43 G2, plan D12-D19). A key without an account on a server that is not Open, or
any key sent with `registering` (`--register`, **Use an invite code**, or an invite link), gets
`ServerRegistrationRequired` (sealed); the transport is then active but registering, and the only
thing it sends is a sealed `ClientRegister`. `status` reports `"connection": "registering"`
meanwhile.

Start a client that signs up with a code:

```sh
./haychat-client --headless --name carol-1 --server 127.0.0.1:12345 \
	--config-dir "$tmp/carol" --invite-code "$code" [--reason "Bob's sister"]
```

or start it with `--register` (or on a closed server, with nothing) and send `register CODE
[REASON...]` after `registration_required`. Existing accounts are never affected.

### Commands

| Command | Meaning |
| --- | --- |
| `register CODE\|-\|form [REASON...]` | While registering, or after the session ended (`signUp` `ended`; it connects again first): one `ClientRegister` with the code (dashes, spaces and case do not matter; `-` for none, Open servers only; `form` for the code an invite link put in the sign-up form after `link-confirm`) and the rest of the line as the reason (sent only in Invite + approval mode). The client checks the code's shape and the reason's length first (`ok:false` without sending). One at a time: a second before the answer is refused. `ok` means it went out; the answer is `registration_result`, or `registration_result` `created` and then `connected`. |
| `invite-create OPTIONS [NOTE...]` | Create invites: makes a code. `OPTIONS` is `-` (one day, one use) or a comma list of `expires=SECONDS` (0 never, admins only; non-admins at most 604800), `uses=N` (0 no limit, at most 1000), `roles=ID+ID`, `room=ID` (an unencrypted invite room; its accounts are restricted to it) and `skip-approval`; the last three are for admins. The answer is `invite_created`, the only time the code is shown, or a `protocol_error`. |
| `invite-list` | Create invites: the codes from the cache (`loaded`, `invites`), and asks for them again; the answer is `invite_list` (admins see every code, others their own). |
| `invite-revoke INVITE_ID` | Revokes a code (admins any, others their own). Answered by `admin_result` `invite-revoke` with `inviteID`. |
| `registration-list [all]` | Approve registrations: the requests from the cache with `pendingCount` (the badge), and asks again; `all` also asks for the decided ones (the newest 100). The answer is `registration_requests`, exactly what the server sent; the cache also keeps decided requests from earlier answers and events. |
| `registration-decide REQUEST_ID approve\|decline [REASON...]` | Approve registrations: decides a pending request; the reason is shown to a declined applicant. Answered by `admin_result` `registration-decide` (`requestID`) and `registration_request` to every approver; a still-connected applicant gets `registration_result` (`declined`) or `created` and `connected` at once. |
| `registration-mode open\|invite\|approval` | Admins: sets the server's mode. Answered by `admin_result` `registration-mode`; every session gets `registration_mode`. |
| `restrict USER_ID on\|off` | Admins: restricts an account or lifts it (lifting joins it to every Public room). Answered by `admin_result` `restricted`; the account gets `account_updated` with `isRestricted`. |
| `link-open URL` | Reads a `haychat://HOST:PORT/join[?key=HEX]` or `haychat://HOST:PORT/invite/CODE?key=HEX` link as the GUI does: `{"ok":true,"cmd":"link-open","serverID":…}`, then `link_pending` (also for a link the client refuses, with `error`). Nothing connects yet. |
| `link-confirm` | Follows the open link (the GUI's Join or Continue): adds or matches the server, pins the link's key, selects it and connects; an invite connects with `registering` set and the code in the sign-up form, so `register form` follows (the GUI waits for Sign up). A link whose key differs from the pin is refused. |
| `link-cancel` | Drops the open link and its code. |

### Events

| Event | Example |
| --- | --- |
| `registration_required` | `{"event":"registration_required","serverID":1,"mode":"approval","status":"none","message":"This server needs an invite code and approval to sign up"}` (`mode` `open`, `invite` or `approval`; `status` the key's request: `none`, `pending` (the GUI shows the waiting screen) or `declined` with the reason in `message`) |
| `registration_result` | `{"event":"registration_result","serverID":1,"status":"pending","message":"Your sign-up request is waiting for approval","userID":0}` (`status` `created` (`userID` the new account, followed by `connected` with `"registered":true`), `pending`, `refused` (`message` such as "This invite code is not valid"; fix the code and `register` again in the same session) or `declined` (the session ends; not retried, like a ban)) |
| `registration_mode` | `{"event":"registration_mode","serverID":1,"mode":"invite"}` (an admin changed the mode) |
| `invite_created` | `{"event":"invite_created","serverID":1,"invite":{"id":9,"note":"for carol","createdBy":3,"createdByNickname":"alice","createdAt":"...","expiresAt":"...","maxUses":1,"uses":0,"revoked":false,"roleIds":[],"roomId":0,"restricted":false,"skipApproval":false},"code":"0123-4567-…","link":"haychat://127.0.0.1:12345/invite/0123-4567-…?key=<server key hex>"}` (the answer to `invite-create`; `link` carries the server key this profile pinned) |
| `invite_list` | `{"event":"invite_list","serverID":1,"invites":[…]}` (as in `invite_created`, without codes; the answer to `invite-list`, and unasked when a room was deleted or made Public or Role and that revoked a code this account may list) |
| `registration_requests` | `{"event":"registration_requests","serverID":1,"pendingCount":1,"requests":[{"id":4,"nickname":"dave","reason":"Bob's sister","status":"pending","identityPublicKey":"<hex>","inviteId":9,"inviteNote":"for carol","inviteCreatedBy":3,"createdAt":"...","decidedBy":0,"decidedAt":"","decisionReason":""}]}` (an approver's client asks for it after every `connected`, for the badge) |
| `registration_request` | `{"event":"registration_request","serverID":1,"pendingCount":0,"request":{…}}` (a request was made, approved or declined; to every approver session; `pendingCount` is the badge) |
| `link_pending` | `{"event":"link_pending","open":true,"kind":"invite","server":"127.0.0.1:12345","host":"127.0.0.1","port":12345,"hasKey":true,"hasCode":true,"match":"new_server","serverID":0,"error":""}` (`match` `new_server`, `pinned`, `unpinned` (the link's key will be pinned) or `key_differs` (refused, `error` says why); the code is never printed) |

`connected`, `status`, `account_updated`, `user_list`, `user_updated` and `users` carry
`isRestricted`; `connected` and `status` carry `registrationMode`, and `status` also `signUp`
(`none`, `required`, `submitting`, `pending`, `refused`, `declined`, `ended`), `signUpMessage`
and `pendingRegistrations`, the approver badge. A restricted account's `user_list` names only
the accounts it shares a room with and admins; a `user_updated` for an account the directory
does not have yet adds it, and a direct message to someone it no longer shares a room with is a
`protocol_error` "You no longer share a room with this person".

## Attachments

Protocol 26 (attachments F1, `docs/plan/2026-11-19-file-attachments.md`): files go to and from
the server on ENet channel 5 through the client's transfer worker
(`client/attachment_transfer.odin`), which reads and writes the files and keeps each
transfer's SHA-256 and window off the network worker. `BLOB` is a blob ID as 32 hex characters.

Protocol 27 (F2) puts files on messages: `attach-upload` uploads a file to a conversation (sealed
in an encrypted room or an encrypted direct conversation, with a fresh key per file), `send`,
`dm` and `dm-plain` name finished uploads with `--attach BLOB` (up to four), and every room and
direct message event lists the files the client checked in `attachments`. A message's file is
saved with `attach-download ROOM_ID|@USER_ID MESSAGE_ID INDEX OUT`, which checks the stored size
and hash against the message and decrypts an encrypted file. Whoever may read a message may
download its files; a blob not bound to a message only by its owner.

Protocol 28 (F3) adds admin moderation: `attach-usage` reports the server's storage use and
`attach-remove` removes a file. Every account that may read the file's message hears
`attachment_removed`, its files then list `"removed":true`, and saving one is refused with
`Attachment removed by an admin`.

Protocol 42 (#153, #167) says why a file was removed: `kind` in `attachment_removed` and
`removalKind` beside `removed` in a message's `attachments` are `unknown`, `admin`, `operator`,
`missing` or `message_deleted` (`removalKind` is empty for a file that was not removed), and a
refused save says so: `Attachment removed by an admin`, `This file is no longer on the server`,
`The message with this file was deleted`, or `Attachment removed` for the other two.

Protocol 29 (#138) names the message in `attachment_removed` (`chatMessageID` or
`directMessageID`) and adds `attach-removals [BEFORE_ID]`, a page of the server's removal log
(admins only), answered by `attachment_removals`.

Photos (#287) go without their location and camera details, as in the window: `attach-upload`
does what the profile's `remove_photo_details` says (on by default), and `detailsRemoved` in
`attachment_done` lists what was left out. A photo whose details cannot be found ends in
`attachment_error` `the photo's details could not be removed`; `--as-is` is the window's **Attach
as is**. A photo that changes while it is sent, or before `attach-resume`, ends in `the photo
changed during the upload`. `client/picture/testdata` has photos with details that say SECRET,
and what must be left of them (`NAME.clean.EXT`).

### Commands

| Command | Meaning |
| --- | --- |
| `attach-upload ROOM_ID\|@USER_ID [--unchecked] [--as-is] FILE...` | Uploads FILE (the rest of the line, spaces allowed) to a room or, with `@`, to the direct conversation with that account: `{"ok":true,"cmd":"attach-upload","id":1,"serverID":1,"roomID":1,"recipientUserID":0,"blobID":"","path":"…","encrypted":false,"messageID":0,"index":0}`. Protocol 27: `encrypted` says the file is sealed (the conversation is encrypted, or a direct conversation will be); a file that is too large or over the quota announced at sign-in is refused before it starts (`Attachment is too large`, `Attachment storage quota exceeded`, `Attachments are disabled on this server`), unless `--unchecked` leaves those two checks to the server (so a proof sees the server refuse with the same sentences). A photo counts with its size without details, so its refusal comes as `attachment_error` (#287); `--as-is` sends it with them. The file is named after its path's last element and labelled from its extension. `id` names the transfer in its events. The server's answer comes as `attachment_progress` (the blob ID, from 0 bytes), more progress, and `attachment_done` (or `attachment_error` with the server's refusal, for example `Not a room member`, `Attachment is too large`, `Attachment storage quota exceeded`, `Too many uploads at once`). |
| `attach-resume BLOB` | Continues an upload this process started that stopped (a lost connection, a reconnect, a refused chunk) at the offset the server holds: its first `attachment_progress` reports that offset in `bytes`. A cancelled upload cannot be resumed, and neither can one from an earlier run of the client (`attachment_error` `unknown upload: only an upload this process started can be resumed`): the client keeps no transfer state on disk, so a client that quit or was killed uploads the file again as a new blob, and the sweeper deletes the old one (D9). |
| `attach-download BLOB OUT...` | Downloads a blob into OUT (written as `OUT.part` and renamed once complete) as stored, unchecked; `attachment_done` carries the SHA-256 of what arrived. A blob this account may not read is refused with `Attachment not found`. While a picture's download of the same blob runs (#142), an unencrypted one is saved from that; an encrypted one is refused with `this blob is already downloading`, because the picture has only the opened bytes: try again when it is loaded, or save it by its message. |
| `attach-download ROOM_ID\|@USER_ID MESSAGE_ID INDEX OUT...` | Protocol 27: saves file INDEX (from 0) of a cached, shown message into OUT through `OUT.part`. The worker checks the stored size and the whole blob's SHA-256 against the signed or sealed message, and for an encrypted file opens it chunk by chunk and checks the padding; a failed check deletes the part file and ends in `attachment_error` `This attachment was changed on the server`. Refused at once for an unknown or hidden message (`Unknown message`), a list the server changed, or a removed file. |
| `attach-picture-size BLOB WIDTHxHEIGHT` | Replaces the size that a message with this uploaded, unsent file will state for its picture (protocol 52), which is the sender's word: `{"ok":true,"cmd":"attach-picture-size","serverID":1,"blobID":"<hex>","width":4000,"height":1}`. `0x0` states none, as an older client does. A proof uses it to lie. |
| `attach-cancel BLOB` | Stops this client's upload or download of the blob: `attachment_error` `cancelled`. The server deletes a cancelled upload's file and keeps its row as a tombstone, so it cannot be resumed. A picture that is loading from the blob ends too (`picture_failed` `cancelled`), with the saves that wait for it. |
| `attach-usage` | Protocol 28, admins: asks for the server's storage use: `{"ok":true,"cmd":"attach-usage","id":0,"serverID":1,…}`, answered by `attachment_usage` (or a `protocol_error` `Admin permission required`). |
| `attach-remove BLOB [REASON...]` | Protocol 28, admins: removes the file (Ready or bound to a message). The reason (optional, the rest of the line, at most 500 bytes) goes to the server's log and (protocol 29) its removal log, which `attach-removals` lists. Answered by `admin_result` with `"action":"attachment-remove"`, the owner in `userID` and the blob in `blobID` (a field only this action has), or a `protocol_error` (`Admin permission required`, `Attachment not found` for an unknown, uploading or already removed file). Every reader of the message hears `attachment_removed`, and a download of the file in progress ends in `attachment_error` `Attachment removed by an admin`. |
| `attach-removals [BEFORE_ID]` | Protocol 29, admins: asks for a page of the removal log, newest first: `{"ok":true,"cmd":"attach-removals","id":0,"serverID":1,…}`, answered by `attachment_removals` (or a `protocol_error` `Admin permission required`; `Invalid admin request` for a negative cursor). Without BEFORE_ID it asks for the newest page; with the `id` of the oldest entry held, the page before it (BEFORE_ID must be 0 or more). |
| `chat-latency ROOM_ID\|@USER_ID COUNT [INTERVAL_MS]` | Sends COUNT signed messages (`latency-probe NONCE N`) to the room, or as direct messages to USER_ID (`@USER_ID`, #244; encrypted whenever the conversation is, `roomID` 0 and `peerUserID` set), INTERVAL_MS apart (default 50), waits up to 10 s for the last ones, and reports how long each took to come back as this client's own `room_chat` or `direct_message` (an encrypted one once it opened): `{"ok":true,"cmd":"chat-latency","roomID":1,"count":40,"received":40,"p50MS":10.7,"p95MS":10.9,"maxMS":11.0,"meanMS":9.0}`. Events keep printing while it runs, so it can measure a transfer the same process runs. The harness looks for events every 5 ms, which is part of each time. |

### Events

| Event | Example |
| --- | --- |
| `attachment_progress` | `{"event":"attachment_progress","serverID":1,"id":1,"direction":"upload","blobID":"<hex>","bytes":3670016,"total":26214400}` (once the server answered, then at most every 500 ms; `bytes` is what the server acknowledged (upload) or what was written (download)) |
| `attachment_done` | `{"event":"attachment_done","serverID":1,"id":1,"direction":"upload","blobID":"<hex>","size":26214400,"sha256":"<hex>","path":"…","elapsedMS":6009,"encrypted":false,"fileSize":26214400,"detailsRemoved":[]}` (an upload's `sha256` is the one the server checked and stored; `size` and `sha256` are the stored bytes', `fileSize` the file's own: the plaintext written by a decrypted download; `detailsRemoved` (#287) what a photo's upload left out: `exif`, `xmp`, `iptc`, `comment`, `text`, `time`, `thumbnail`, `profile` (#302, what a colour profile says besides colours), `trailer` (bytes after the picture's end) and `other`) |
| `attachment_removed` | `{"event":"attachment_removed","serverID":1,"blobID":"<hex>","roomID":1,"senderID":4,"recipientID":0,"chatMessageID":31,"directMessageID":0,"kind":"admin"}` (protocol 28: to every account that may read the message; a direct message names its two sides in `senderID` and `recipientID` with `roomID` 0; protocol 29: `chatMessageID` or `directMessageID` is the message the file was on, both 0 for a file never sent; printed before the client marks the files removed in its caches and ends its downloads of the blob) |
| `attachment_removals` | `{"event":"attachment_removals","serverID":1,"beforeID":0,"hasMore":false,"entries":[{"id":2,"blobID":"<hex>","ownerID":4,"removedByID":1,"removedAt":"2026-11-19 12:00:00.123456+00","reason":"spam","roomID":1,"direct":false,"encrypted":false,"chatMessageID":31,"directMessageID":0,"name":"notes.txt"}]}` (protocol 29: at most 50 entries, newest first; `beforeID` the cursor it answers, `hasMore` whether older entries follow; `removedByID` 0 for a removal made with `deploy/sql/remove-attachment.sql`; `roomID` 0 for a direct message or a deleted room; `name` empty for an encrypted file, whose name the server never has, or one never sent) |
| `attachment_usage` | `{"event":"attachment_usage","serverID":1,"usedBytes":26214400,"capacityBytes":0,"freeBytes":53687091200,"freeBytesKnown":true,"accounts":[{"userID":4,"bytes":26214400,"count":1}]}` (protocol 28: stored bytes without removed files, `HAYCHAT_ATTACHMENT_CAPACITY_BYTES` (0 = none), the free space on the server's blob volume, and the top 100 accounts by bytes) |
| `attachment_error` | `{"event":"attachment_error","serverID":1,"id":1,"direction":"download","blobID":"<hex>","bytes":0,"total":0,"path":"…","error":"Attachment not found"}` (`blobID` is empty for a begin the server refused; `connection lost` when the session ended, whatever the transfer was doing then, `Not connected to the server` when there was none to start it in, `cancelled` after `attach-cancel`) |

Room and direct message events (`room_chat`, `room_history`, `room_opened`, `direct_message`,
`direct_history`, `direct_opened`) carry, right after `timestamp`, `"attachments":[…]` and
`"attachmentsChanged":false`. Each entry is a file the client checked, empty until the message
verified or opened: `{"blobID":"<hex>","size":1234,"fileSize":1234,"sha256":"<hex>","name":"notes.txt","mediaType":"text/plain","encrypted":false,"removed":false,"removalKind":"","width":0,"height":0}`
(`size` stored bytes, `fileSize` the file's; `removed`: the server no longer has it, and
`removalKind` says why; `width` and `height`, protocol 52: a picture's size as shown, as its sender
stated it, or 0 and 0).
`attachmentsChanged` is true for a sealed message whose outer list is not the one inside the
seal; its files are then not listed.

`./dev.sh live --attachments` runs `dev/attachment-proof.sh` (also part of `--all`). Against
the live proof's server, two client processes measure their chat echo latency with no
transfer, then during a 25 MiB upload and its download, and check the stored blob, the
owner-only download of an unbound blob, a refused upload, a file deleted from the blob
directory (refused "Attachment not found" once, then `kind` `missing` live and in history, and
"This file is no longer on the server" for both ways to save it), a resume after `reconnect` and
a cancel; then (protocol 27) a file on a `#general` message saved by the other client by message
and by blob, a sealed file on an encrypted direct message and one in an encrypted room, each
saved and compared with the original; then (protocol 28) admin A removes B's 25 MiB file while B
saves it (B's download ends, both hear `attachment_removed`, the file leaves the blob directory,
history lists it removed, saving it again is refused and `attach-usage` shows the 25 MiB freed),
B is refused `attach-remove`, and the `deploy/sql/attachment-usage.sql` and
`remove-attachment.sql` helpers are checked, the second seen by B on its next `history`; then
(protocol 29) `attachment_removed` names the message, and A's `attach-removals` lists the
helper's removal (no admin, its `-v reason`) and then A's with A's reason, a page before the
first starts at A's, and B is refused the list. A save that fails on the client only (a directory
that does not exist) must not keep the blob busy on the server: the next save in the same session
works. Nor must a save cancelled before the server answered it, whether the next save is sent at
once or after the answer.

Last on that server, the passes its hourly timer runs (#144, "Hourly Passes on Request" below):
an upload that stopped mid-file and one that was never sent, both backdated with `psql`, lose
their rows and files, and the file removed with `remove-attachment.sql`, on disk until then, is
deleted while its row stays; a file on a live message and an unsent upload within the pending
window, backdated too, stay. So do two files of reported messages, one deleted with its message and
one removed by its sender (#316), until their 30 days are made to be over: the next pass deletes
them. After each pass `attachments.file_deleted_at` is set for every removed file on a message
except the held ones (#134).

Then it starts a second server from a plain build, on a fresh database it creates and drops,
with its own blob directory, 2 MiB per file, a 3 MiB quota, a 512 KiB/s pace and 30 days of
removal log (`HAYCHAT_ATTACHMENT_PROOF_PORT`, default 12347), so the first server's limits stay as they
are and the proof may restart it. There: the client and then (with `--unchecked`) the server
refuse a file over the size and one over the quota; a non-member is refused an upload to a
Member invite, From join room and its file; once added, the newcomer is still refused the file
sent before it joined and saves one sent after; with Attach files taken from the room's Everyone
grant, the newcomer's upload is refused at begin and its message naming an upload it finished
before is refused at binding, while its text still posts; an uploader's process is killed
mid-file, and a new process with the same profile cannot resume it but uploads the file again
as a new blob; finally the room is deleted, the server stopped, the rows backdated with `psql`
and a two-hour-old orphan file put in its blob directory, and after the restart the startup sweep
deletes exactly the deleted room's files, the stalled upload and the room's unsent upload past
the pending window, the startup scan the orphan, and two controls stay. The removal log loses an
entry of 31 days and keeps one of 29 (#148). Last, the startup
scan's guards against a wrong restore order (#131): with every file made two hours old, 12
planted files without a row are kept with the over-the-share warning, after `DELETE FROM
attachments` every file is kept with the empty-table warning, and one start with
`HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE=1` deletes them all.

It prints one `[attachments] latency` line per client and phase and fails when a p95 during a
transfer exceeds `ATTACHMENT_PROOF_P95_LIMIT_MS` (default 250 ms; the measured p95s have been
11 to 16 ms).

### Hourly Passes on Request

The server's attachment sweeper, its tombstone file pass, the pass that deletes old entries of the
removal log (#148, only with `HAYCHAT_ATTACHMENT_REMOVAL_LOG_DAYS`) and the one that deletes reports
closed more than 90 days ago (#267) run at startup and then every hour, which no proof can wait for.
A server built with `-define:HAYCHAT_TEST_SWEEP=true` (`server/attachment_sweep_trigger.odin`) runs
all of them when it gets SIGUSR1:

```sh
odin build server -define:HAYCHAT_TEST_SWEEP=true -out:/tmp/haychat-server-sweep
kill -USR1 "$server_pid"
```

The signal only makes the timers due, so the passes start in the code that starts them every
hour, and the hour counts from there. The rules about age still hold: a row under an hour old is
never swept, so a proof backdates its rows first. The server logs `[Attachments] Running the
hourly passes on request`, and then what they deleted.

A normal build compiles none of it, and SIGUSR1 ends such a server as it ends any process without
a handler. `check.sh` builds the server without the define and fails when the binary contains a
`HAYCHAT_TEST_` name or a release build file sets one, and runs the trigger's unit test in a
build with it. For the attachment proof (also under `--all`) `dev/live-proof.sh` builds the main
server with the define and passes the proof its process ID in
`HAYCHAT_ATTACHMENT_PROOF_SERVER_PID`; the proof checks the running binary for the trigger before
it sends the signal, and that the plain server it uses for its second server has none.

## Pictures

Pictures that load by themselves (#142, `client/pictures.odin`,
`docs/plan/2026-12-24-image-previews.md` section 5). The client downloads a picture in view into
memory, checked against its message and decrypted, and nothing of it reaches the disk. What it
decides is what the window does. A headless client has no view, so `picture-view` says what is in
it; until then nothing loads. After `picture-decode on` it also decodes what is in view, as the
window does (`client/picture_show.odin`), and prints a hash of the pixels instead of drawing them.
Nothing loads where pictures cannot be shown: `haychat-picture-decoder` must be next to the client
or named by `HAYCHAT_PICTURE_DECODER`. [Picture Check](#picture-check) decodes files without a
server, and [Pictures in the Window](#pictures-in-the-window) is the window's part.

### Commands

| Command | Meaning |
| --- | --- |
| `picture-view ROOM_ID\|@USER_ID\|off [MESSAGES]` | The newest MESSAGES (default 20) of that conversation, as far as they are cached, are in view from now on, also those that arrive later: `{"ok":true,"cmd":"picture-view","serverID":1,"roomID":1,"peerUserID":0,"on":true}`. A picture has to be in view for 150 ms. One view at a time; `off` ends it, and what is loaded stays. |
| `picture-show ROOM_ID\|@USER_ID MESSAGE_ID INDEX` | Loads file INDEX (from 0) of a cached message because the user asked for it: whatever the conversation's rule says, up to 32 MB, also out of view, and again after a failure. Refused with `This file is not a picture HayChat can show` or `This picture is too large to show`. |
| `picture-auto on\|off`, `picture-auto ROOM_ID\|@USER_ID on\|off` | The setting for everything (`picture_auto_load`), or the choice for one room or person (`servers[].picture_rooms[]`, `servers[].picture_people[]`). `on` for a person without a pinned identity key is refused with `Failed to store the choice`. Like every change the harness makes it holds until the client ends: only the window saves `config.json`. |
| `picture-decode on\|off` | Whether loaded pictures in view are decoded, into the space their message reserves at one pixel a point, at most 460 × 320: `picture_shown`, or `picture_failed`. Off at the start. |
| `pictures` | `{"ok":true,"cmd":"pictures","serverID":1,"decoder":"Ready","autoLoad":true,"pictures":[…]}`: every file in view, then the pictures out of view that are still there. `decoder` is `Checking` for a moment after the first question. Each entry: `{"roomID":1,"peerUserID":0,"messageID":31,"index":0,"blobID":"<hex>","inView":true,"rule":"auto","status":"loaded","asked":false,"bytes":1234,"total":1234,"sha256":"<hex>","error":""}`. `rule` is `auto`, `ask` (it waits for `picture-show`), `too_large` or `none` (no picture, or its file is gone); `status` is `none`, `queued`, `loading`, `loaded` or `failed`; `bytes` of `total` are as stored on the server; `sha256` is taken from the bytes in memory. |

### Events

| Event | Example |
| --- | --- |
| `picture_loaded` | `{"event":"picture_loaded","serverID":1,"roomID":1,"peerUserID":0,"messageID":31,"index":0,"blobID":"<hex>","size":1234,"sha256":"<hex>"}` (size and hash of the file in memory) |
| `picture_failed` | The same with `"error":"…"`, for a failure that does not pass by itself. A lost connection, or a picture that gave its slot to a save, is no failure: it loads again |
| `picture_shown` | After `picture-decode on`: `{"event":"picture_shown","serverID":1,"roomID":1,"peerUserID":0,"messageID":31,"index":0,"blobID":"<hex>","width":460,"height":320,"realWidth":920,"realHeight":640,"animated":false,"sha256":"<hex>"}`: `width` and `height` of the decoded pixels, the picture's own size as the decoder read it, and the SHA-256 of the pixels (red, green, blue, alpha, row by row). `dev/tools/picture-quarters.py sha256 WxH` prints the hash its own test picture must have |
| `picture_dropped` | The same with `"was":"loaded"` (or `loading`, `queued`, `failed`): it is not in memory any more, because its file or message is gone, the room, server or account is, another picture needed the room (64 MB, and 512 pictures), or it was loading and may not load by itself any more. A download that the server refuses because the file was removed ends like this too |

`./dev.sh live --pictures` runs `dev/picture-proof.sh` (also part of `--all`) with two clients, A
and B: a photo from A, whom B never wrote to, waits in view until B answers, and loads again after
a restart, because the history has B's answer; once B switches A off the next one waits, whatever
B writes; a photo in `#general` waits while registration is Open, but not for A, who sent it,
loads when A closes it, and the next one after a switch back to Open waits until B turns the room
on; in an encrypted room four pictures of 6 MB are in view while B saves three files of 10 MB, one
transfer more than a session may have: the third save starts before another transfer has ended, at
most two pictures load at once, all seven files arrive whole, and the chat's echo (`chat-latency`)
keeps the limit of the attachment proof (`ATTACHMENT_PROOF_P95_LIMIT_MS`; measured p95s were 17
and 20 ms, and 13 and 17 ms without transfers); a loaded picture is saved from memory; and
pictures go when an admin removes the file while it loads and after, when the message is deleted,
when B is taken out of the room and when B is banned. A third client then decodes what it sees:
PNG, JPEG, GIF and WebP pictures come out with the pixels they should have, a picture larger than
its space is fitted into it, messages that state a false size (`attach-picture-size`) get that
space and no more, a file whose own header lies and one that is cut off fail, and the next one
still shows. With a decoder built to crash on request
(`-define:HAYCHAT_TEST_PICTURE_ATTEMPTS=true`) three such files from A leave A's next picture
waiting (`rule` `ask`) while D's loads by itself. It restores the registration mode, also after a
failure.

## Message Edits

Protocol 30 (#76): authors edit and delete their own room and direct messages, and admins and
(protocol 45, #154) holders of `manage-messages` delete other people's room messages. What goes
out is signed by this profile; what arrives is shown only once the client checked it against the
author's pinned key. Room and direct message events (`room_chat`, `room_history`,
`direct_message`, `direct_history`) carry, after `timestamp`, `editCount` (the server's count),
`edited`, `editStatus` (`none`, `verified`, `pending` while the author's key, or for a sealed
edit its chain key or the room's log, is on its way, `failed` for an edit that did not verify:
the last good version stays), `deleted` and `removedByServer` (a tombstone without the author's valid
signature: a moderation delete, D6); their `content` is the latest verified version, and empty
for a tombstone.

### Commands

| Command | Meaning |
| --- | --- |
| `msg-edit ROOM_ID MESSAGE_ID [--forge] [--unchecked] TEXT...` | Edits your cached room message to the rest of the line (empty only for a message with files), signed. The result is `{"ok":true,"cmd":"msg-edit","serverID":1,"kind":"room","conversationID":ROOM_ID,"messageID":MESSAGE_ID}`; the stored edit arrives as `message_edited` to every reader, a refusal as a `protocol_error` naming the message (`You can only edit or delete your own messages (message N)`, `This message was deleted (message N)`, `This message cannot be edited again (message N)`, …). In an encrypted room (M2) the edit is sealed on your sender chain and may wait for the chain's distribution, like `send`. Refused locally: a message not loaded, someone else's (unless `--unchecked`, so the server refuses it), and a sealed message that did not open (`That message could not be opened, so it cannot be edited`). `--forge` flips a bit of the signature (of the seal, sealed), so the server refuses it with `Invalid message edit signature (message N)` (sealed: `Invalid encrypted room message (message N)`). |
| `msg-delete ROOM_ID MESSAGE_ID [admin\|unchecked]` | Deletes your room message with your signature (encrypted rooms too), or with `admin` someone else's as an admin or (protocol 45) a holder of `manage-messages` in the room: no signature, and nothing checked locally, so the server's refusal shows: `Manage messages permission required (message N)` for a member without it, `Not a room member (message N)`, `You can only delete messages of people who rank below you (message N)`, or `Message not found (message N)`, also for a message from before the account's From join cut. `unchecked` signs a delete of someone else's message, which the server refuses. Answered by `message_deleted`. |
| `dm-edit USER_ID MESSAGE_ID [--forge] [--unchecked] TEXT...` | Edits your direct message to USER_ID: signed plaintext for a plaintext message, an envelope to both pinned keys for an encrypted one (M2; refused locally while the peer's key cannot be encrypted to, and `--forge` gets `Invalid encrypted direct message (message N)`). Answered by `message_edited` to both sides. |
| `dm-delete USER_ID MESSAGE_ID [unchecked]` | Deletes your direct message (always signed; only the sender may). Answered by `message_deleted` to both sides. |
| `msg-edits room\|dm ID MESSAGE_ID` | Fetches a message's edit history (ID the room, or the peer for `dm`), oldest first: answered by `message_edits`, or a `protocol_error` (`Message not found (message N)` for a message you may not read, `Not a room member (message N)`). |

### Events

| Event | Example |
| --- | --- |
| `message_edited` | `{"event":"message_edited","serverID":1,"kind":"room","conversationID":1,"messageID":31,"senderID":4,"found":true,"editCount":1,"editID":7,"editStatus":"verified","editFailure":"none","content":"the new text"}` (`conversationID` the room, or the DM's other side from this account's view; `found` false for a message this client has not loaded, which its next history page brings; `content` the version shown, which stays the last good one when `editStatus` is `failed` or `pending`; `editFailure` (M2) why it failed: `signature`, `no_key`, `kind`, `sealed`, `not_edit`, `moved`, `attachments`, `empty`, `replayed`, `not_member`, `bad_index`, `log_failed`. An edit printed `pending`, whether as `message_edited` or in a history, is waiting for the author's pin, its chain key or the room's log; when it settles, `message_edited` is printed for it once, `verified` or `failed` (#156), also when several settle at once, so `wait message_edited` sees it. A `message_edited` that already prints the settled state is not repeated, an edit that a later one replaced while it waited is not printed by itself, and neither is one whose message was deleted) |
| `message_deleted` | `{"event":"message_deleted","serverID":1,"kind":"dm","conversationID":4,"messageID":40,"senderID":4,"found":true,"deleted":true,"removedByServer":false}` (`removedByServer` true unless the author's signature verified against the pin) |
| `message_edits` | `{"event":"message_edits","serverID":1,"kind":"room","conversationID":1,"messageID":31,"found":true,"edits":[{"id":7,"timestamp":"2026-11-19 12:00:00.123456+00","status":"verified","content":"the new text"}]}` (only verified edits print their content) |

`dev/message-edit-proof.sh` (`./dev.sh live --edits`, part of `--all`) drives all of it with
three clients: a room edit seen by the other client with its history, refusals of someone else's
message and of a forged edit, the author's and an admin's delete, a plaintext direct message
edited and deleted (the recipient's encryption key is removed in the database so the fallback is
used), an encrypted direct message edited (opened by both sides and in the fetched history, a
forged one refused) and deleted, a From join newcomer that hears nothing of edits of older
messages, a deleted message's file refused ("The message with this file was deleted"), and (M2)
an encrypted Full history room: a sealed edit opened by the other member with its history, no
text in the stored edit, a forged seal refused, a member added later reading the latest version
through the forwarded chain (sealed on another chain than the message, after its author's
restart; an edit first printed `pending` must be printed verified exactly once), the author's
delete, and an admin's delete read as removed by the server; and (protocol 45, #154) moderation:
`manage-messages` refused for everyone in `#general` and granted to a role there, whose holder B
finds it in its `room_list` and deletes C's message ("removed by the server" for both), is refused
the admin's message, a message in the encrypted room, and another of C's once the role is taken
away; then C, with `manage-messages` from a server role, deletes B's sealed message in the
encrypted room and is refused one from before its From join (`Message not found`) and one in a
room it is not in.

## Message Reports

Protocol 48 (#267): a reader reports one version of a message; admins, and holders of
`manage-messages` for the rooms they moderate and the people they outrank, read the reports and
check them. What an event prints is what this client found out itself: `content` and `files` stay
empty until the report's `check` is `verified`.

### Commands

| Command | Meaning |
| --- | --- |
| `msg-report room\|dm ID MESSAGE_ID [--original\|--edit N] [--forge-key] [REASON...]` | Reports somebody else's message (ID the room, or the peer for `dm`): the version shown, or with `--original` the original and with `--edit N` its Nth edit. The result has `edit` (0 for the original) and `encrypted` (a key went with it); the server's answer is `message_report_result`. Refused locally: your own message, one that is not verified, a version this client does not hold. `--forge-key` sends a key that does not open the message, which the server cannot notice and a handler's client must. |
| `reports [open\|closed] [BEFORE_ID]` | Asks for a page of the reports this account handles, newest first; answered by `message_reports`. Refused locally for an account that handles none. |
| `report-close REPORT_ID [NOTE...]` | Closes an open report. Answered by `message_report_changed`, or by a `protocol_error` (`Report not found`, also for one this account does not handle, `This report is already closed`). |
| `report-delete REPORT_ID` | Deletes the reported room message, as `msg-delete … admin` does. The report must have been listed. |
| `report-download REPORT_ID INDEX OUT...` | Saves a listed, verified report's file (INDEX from 0), also after its sender deleted the message, as long as `reports` lists it without `removed`. Answered by `attachment_done` or `attachment_failed` with the result's `id`. |

`status` has `openReports`, the count the GUI's gear shows.

### Events

| Event | Example |
| --- | --- |
| `message_report_result` | `{"event":"message_report_result","serverID":1,"kind":"room","conversationID":2,"messageID":31,"status":"filed","noHandler":false}` (`status`: `filed`, `invalid`, `not_found`, `own_message`, `already_reported`, `too_many`, `too_many_open`, `no_evidence`; `noHandler` true when it was filed but nobody can read it as things are) |
| `message_report_count` | `{"event":"message_report_count","serverID":1,"openCount":2}`: how many open reports this account handles, asked for at sign-in and whenever what it handles changes, its rank and other people's included (as `message_reports` when a list is held). The client sends these requests at most once a second, so a burst of changes brings one or two answers, not one each |
| `message_reports` | `{"event":"message_reports","serverID":1,"closed":false,"beforeID":0,"hasMore":false,"openCount":1,"reports":[{"id":3,"kind":"room","roomID":2,"roomName":"secret","senderID":4,"recipientID":0,"messageID":31,"edited":false,"encrypted":true,"messageDeleted":false,"check":"verified","verdict":"verified","content":"the text","files":[{"index":0,"name":"a.png","mediaType":"image/png","size":512,"removed":false}],"filesChanged":false,"reporterID":5,"reason":"spam","reportedAt":"…","closedByID":0,"closedAt":"","note":""}]}`: every report of that list this client holds. `check` is `pending` (the sender's key is on its way), `verified`, `not_verified` or `cannot_check` (there is no key); `verdict` says why not: `not_signed`, `wrong_key`, `wrong_version`. `filesChanged` is true when the server's file list is not the signed one |
| `message_report_checked` | `{"event":"message_report_checked","serverID":1,"report":{…}}`: a `pending` report that is settled |
| `message_report_changed` | `{"event":"message_report_changed","serverID":1,"reportID":3,"closed":true,"closedByID":1,"openCount":0}`: one this account handles was filed or closed |

`dev/message-report-proof.sh` (`./dev.sh live --reports`, part of `--all`) drives it with six
clients: C reports B's message in an encrypted room, and admin D, who is not in that room, reads it
verified; B deletes it and D still reads it; a report with a file, in an encrypted room and in
`#general`, which D saves also after B deleted the message, until D closes the report, while B, C
and E are refused and B and C are told what they are told of a message nobody reported (#316; the
file is looked for on the server's disk); the same with a file that admin A removes from their own
reported message, which admin D saves in both rooms, only one of which D is in; an encrypted direct message, reported before and after an edit, where D reads both
versions; E, with `manage-messages` in `#general` only, who hears of the report there and of no
other, closes it with a note, gets neither a report about itself nor one about admin A, while A
does not get the one about A; C with the same role as E, whose client asks again by itself and has
no report about C until C loses the role; E kicking and banning F after a report about F, both in
A's `moderation-log`; no report for E once its role is gone; the same version reported
twice and one's own message refused; and forged reports: a wrong key for an encrypted room
message and for an encrypted direct message, and a text and a sender changed in the database,
which D reads as `not_verified` without a text. B must print nothing about reports, and the
server's log must hold no reported text, reason or note.

## Measurements

Commands for timing and counting what the client does (#244, the post-quantum baseline). They
print one result line like every command; events keep printing while they run.

| Command | Result |
| --- | --- |
| `net-stats` | Bytes and packets this session sent and received per ENet channel since it connected: `channels` (one entry per channel 0..5, `{"channel","name","sentPackets","sentBytes","receivedPackets","receivedBytes"}`, names `control`, `voice`, `video`, `file` and `unused`), `total` (the sum, `channel` -1) and `wire` (ENet's own host totals, with its headers, acknowledgements and resends). The per-channel sizes are the payloads handed to ENet and taken from it, counted where the network worker sends and receives; they start again at every connection attempt, so a reconnect clears them. |
| `line-times on\|off` | `on` adds `"atMS"` (Unix time in milliseconds, three decimals) to every line printed after it, events and results alike, so a script can line up events from several processes on one host. |
| `reconnect-latency COUNT [PAUSE_MS]` | Reconnects COUNT times (at most 1000) and times each from the request to its `connected` event (ENet's connect, the transport handshake and the sign-in), waiting PAUSE_MS (default 200) after each for the sign-in's follow-up traffic: `{"ok":true,"cmd":"reconnect-latency","serverID":1,"count":50,"connected":50,"summary":{"p50MS","p95MS","maxMS","meanMS"}}`. The `connected` events it causes are printed but taken off `wait`'s count. A reconnect that takes more than 20 s ends the run. |
| `dm-history-time USER_ID [MAX_PAGES]` | Loads the direct conversation with USER_ID page by page from the newest, until the server has no older page (or MAX_PAGES, default 1000), and times each page from its request until the client applied it, envelopes opened: `pages`, `messages`, `opened` (encrypted messages that opened), `totalMS`, `firstPageMS` and `page` (`p50MS`, `p95MS`, `maxMS`, `meanMS`). Each page also prints as its `direct_history` event. |
| `room-chains-seed ROOM_ID COUNT` | Test only (#79): sends COUNT messages to an encrypted room, each on a sender chain of its own, as COUNT runs of the client would, and waits until the server stored each. |
| `room-join-time ROOM_ID MESSAGES [TIMEOUT_MS]` | Opens an encrypted room as soon as its member log is verified, also when this account is not in it yet, and waits (default 60 s) until all of its MESSAGES messages are opened: Unix times in ms `joinedAtMS` (the log), `pageAtMS` (the newest page came), `newestAtMS` (all of it was readable) and `allAtMS`, and `page`, `items`, `chains` (held) and `requested` (chains it asked the members for). `ok` is false when the time ran out. |
| `ui-work [reset]` | How long the thread that is the window's UI thread was busy without a pause: `steps`, `totalMS`, `maxMS`, `over16MS` and `over100MS`, since the start or the last `reset`. One step is what the window does in a frame besides drawing. The lines that the harness prints are in it. |

`chat-latency` (see [Attachments](#attachments)) times a message from send to its echo, and
`voice-stats` reports `firstDecodeMS` (see [Voice Stats](#voice-stats)).

### E2EE Measurements

`dev/e2ee-measure.sh` (`./dev.sh live --e2ee-measure`, #244; manual, never in CI) measures the
end-to-end encryption's costs between headless clients on one host, against a server and
clients built `-o:speed`: 50 reconnects (`reconnect-latency`, and the sign-in's bytes from
`net-stats`), 500 encrypted direct messages (`chat-latency @USER_ID`, then `dm-history-time` in a
fresh process), an encrypted Full history room with 30 members (the time from adding a member
until every member read a new message from the member who added it, through `line-times`, and
the bytes each member received), encrypted voice with 5 participants (join to first decoded
frame, and the bytes of key rotations) beside an unencrypted room, and the sizes of
`room_key_envelopes`, `room_key_envelope_wraps` (the wraps, since protocol 40) and
`direct_messages`. `HAYCHAT_E2EE_MEASURE_RECONNECTS`, `_DMS`,
`_MEMBERS` and `_VOICE` change the counts, and `HAYCHAT_E2EE_MEASURE_KEEP=DIR` keeps the clients'
logs.

`dev/e2ee-signin-measure.sh` (#259) runs after it: the control bytes of one sign-in on a server
with 100 and 1000 other accounts, by a client that has pinned none of them and by the same client
once it has pinned them all. `dev/tools/key-seed COUNT PREFIX` prints the SQL that adds those
accounts with real signed bundles, for a throwaway database only. `HAYCHAT_E2EE_MEASURE_PINS`
("100 1000") changes the counts, and `HAYCHAT_E2EE_MEASURE_ONLY=sign-in` runs this part alone, in
about two minutes with the builds. The results are in [e2ee-measurements.md](e2ee-measurements.md).

`dev/message-cache-measure.sh` (#85) runs between the two: starts of the client with a room
selected whose message cache has no messages, 60 and 100,000 (`client.testMessageCacheFill` fills
it), timed from the start of the process to `connected`, to the room's first page and to the end of
reading the file, with the process's memory. `HAYCHAT_CACHE_MEASURE_ROUNDS` (15) and
`HAYCHAT_CACHE_MEASURE_MESSAGES` (100000) change the counts, and
`HAYCHAT_E2EE_MEASURE_ONLY=message-cache` runs this part alone.

`dev/message-sync-measure.sh` (#85) runs after that one: the first sync of a client that was away
for 10,000 room messages and 2000 direct ones (`HAYCHAT_SYNC_MEASURE_ROOM`,
`HAYCHAT_SYNC_MEASURE_DIRECT`), its next sign-in with nothing new, with 100 more direct
conversations (`HAYCHAT_SYNC_MEASURE_PEERS`), and a page of a direct conversation, beside a profile
that does not sync. `HAYCHAT_E2EE_MEASURE_ONLY=message-sync` runs this part alone.

`dev/key-forwards-measure.sh` (#79) runs only with `HAYCHAT_E2EE_MEASURE_ONLY=key-forwards`, on a
server that takes device lists: somebody joins an encrypted Full history room with 50 members and
200 and then 1000 sender chains, signed in or not, and a second device of an account does.
`HAYCHAT_FORWARDS_MEASURE_CHAINS` ("200 1000"), `_MEMBERS` (50), `_WRITERS` (4), `_ROUNDS` (3),
`_SCENARIOS` ("others online offline device") and `_TIMEOUT` (60) change what it does.

## Example: Two Agents Chatting

Each agent runs its own client with its own profile. Alice's side (`>` is stdin, `<` stdout):

```text
< {"event":"connecting","serverID":1,"attempt":1}
< {"event":"connected","serverID":1,"userID":3,"nickname":"alice-1","isAdmin":false,"nicknameLocked":false}
< {"event":"room_list","serverID":1,"rooms":[{"id":1,"name":"general","description":"...","lastReadMessageId":0,"unreadCount":0,"roomType":3}]}
> wait room_list
< {"ok":true,"cmd":"wait","event":"room_list","waitedMS":0}
> send 1 hello bob
< {"ok":true,"cmd":"send","serverID":1,"roomID":1,"clientMessageID":"<hex>","encrypted":false,"queued":false}
< {"event":"room_chat","serverID":1,"roomID":1,"messageID":12,"senderID":3,"senderNickname":"alice-1","timestamp":"...","content":"hello bob"}
> wait room_chat
< {"ok":true,"cmd":"wait","event":"room_chat","waitedMS":0}
> wait room_chat 30000
< {"event":"room_chat","serverID":1,"roomID":1,"messageID":13,"senderID":4,"senderNickname":"bob-1","timestamp":"...","content":"hi alice"}
< {"ok":true,"cmd":"wait","event":"room_chat","waitedMS":2140}
> quit
< {"ok":true,"cmd":"quit"}
```

Alice's own message comes back as a `room_chat` event too, and `wait` counts every event that
has been printed, so her first `wait room_chat` is satisfied at once by that echo. The second
`wait` is the one that blocks until Bob answers; check `senderID` against the `userID` from
`connected` (or `senderNickname`) to tell the two apart. Bob runs the same with
`--name bob-1 --config-dir ./profiles/bob`, waits for `room_chat`, and replies with
`send 1 hi alice`.

## Example: Two Agents Exchanging a Direct Message

Alice is online first, so she hears Bob come online. She finds his user ID with `users` and
messages him:

```text
< {"event":"presence","serverID":1,"userID":4,"nickname":"bob-1","isOnline":true}
> users
< {"ok":true,"cmd":"users","serverID":1,"loaded":true,"loading":false,"users":[{"id":3,"nickname":"alice-1","isOnline":true,"lastReadMessageId":0,"unreadCount":0,"isAdmin":false,"isBanned":false},{"id":4,"nickname":"bob-1","isOnline":true,"lastReadMessageId":0,"unreadCount":0,"isAdmin":false,"isBanned":false}]}
> dm 4 hello bob
< {"ok":true,"cmd":"dm","serverID":1,"peerUserID":4,"clientMessageID":"<hex>","encrypted":true,"queued":false}
< {"event":"direct_message","serverID":1,"id":7,"senderID":3,"senderNickname":"alice-1","recipientID":4,"recipientNickname":"bob-1","timestamp":"...","content":"hello bob"}
```

The `direct_message` Alice sees is the server's echo of her own message. Bob's side:

```text
> wait direct_message 30000
< {"event":"direct_message","serverID":1,"id":7,"senderID":3,"senderNickname":"alice-1","recipientID":4,"recipientNickname":"bob-1","timestamp":"...","content":"hello bob"}
< {"ok":true,"cmd":"wait","event":"direct_message","waitedMS":1730}
> dm-history 3
< {"ok":true,"cmd":"dm-history","serverID":1,"peerUserID":3,"beforeMessageID":0}
< {"event":"direct_history","serverID":1,"peerUserID":3,"hasOlder":false,"messages":[{"id":7,"senderID":3,"senderNickname":"alice-1","recipientID":4,"recipientNickname":"bob-1","timestamp":"...","content":"hello bob"}]}
> dm 3 hi alice
< {"ok":true,"cmd":"dm","serverID":1,"peerUserID":3,"clientMessageID":"<hex>","encrypted":true,"queued":false}
```

As with rooms, Alice's own echo already counts for `wait direct_message`, so she takes it with
one `wait direct_message` before a second one waits for Bob's reply.

From a shell script, give each client a named pipe for stdin and a file for stdout:

```sh
mkfifo alice.in
./haychat-client --headless --name alice-1 --server 127.0.0.1:12345 \
	--config-dir ./profiles/alice <alice.in >alice.out 2>alice.err &
exec {alice}>alice.in          # hold the pipe open so the client keeps running
echo "send 1 hello bob" >&$alice
grep -F '"cmd":"send"' alice.out
```

`dev/harness-smoke.sh` is a complete example.

## Smoke Test

`./dev.sh live --harness` builds and starts a server against a throwaway PostgreSQL (see
`dev/live-proof.sh`) and runs `dev/harness-smoke.sh`, which builds the client and checks:

1. One client connects, reports `status`, receives its room list, and lists `rooms`. It then
   sends `reconnect` and waits for the worker to sign in again.
2. A second client connects; the first sends a unique message to room 1 and the second must
   print a `room_chat` event with that text.
3. The first client prints a `presence` event for the second, finds its user ID with `users`,
   and sends it a unique direct message with `dm`; the second must print a `direct_message`
   event with that text, and its `dm-history` with the first must contain it.
4. The second client quits and comes back from the same profile under a new name; the first
   must print a `presence` event for the same user ID with the new nickname, and list it under
   that name in `users`.
5. The first client is made an admin with `deploy/sql/make-admin.sql` (`make_admin` in
   `dev/harness-lib.sh` runs it with `psql` against the `HAYCHAT_DATABASE_*` database), sends
   `reconnect`, and must report `"isAdmin":true` in `status`. It creates a room; the second
   client must print `room_membership`, list the room in `rooms`, and send to it. The first
   renames the room and the second must print `room_edited`; the first deletes it and the
   second must print `room_deleted` and report `#general` (room 1) as its selected room.
6. Read state: a new client D signs up and quits; a new client C sends two messages to room 1
   and a direct message to D. D comes back from its profile and must list 2 unread in room 1
   (`rooms`) and 1 from C (`conversations`). While it runs, another client on D's profile
   must exit with code 3 and print only the `startup_failed` `ProfileLocked` line (#81), and one
   on a copy of it whose `config.json` lacks a quote must exit with code 1, print only the
   `startup_failed` `ConfigUnreadable` line and no part of a key, and change no file (#298). One
   on a copy with two entries it does not know must still have them after it saved another name,
   and with a higher `config_version` must print only the `ConfigNewer` line (#307). A
   second session of D, from a copy of its profile (the same identity key), is connected when
   D loads both conversations and sends `read room 1` and `read dm C`; the second session must
   print both `read_marker` events with `unreadCount` 0 and then list 0, and a third session
   started afterwards (from another copy) must list 0 straight from the server.
7. Pictures (#142, no server needed): `--picture-check` ([Picture Check](#picture-check)) must exit
   with 3 without a decoder next to the client; with it one picture of each format must be `Shown`
   and a text file `NotAPicture`; and a test decoder that never answers must be gone after its
   client was killed.

`./dev.sh live --admin` runs `dev/admin-proof.sh` (also part of `--all`) with two headless
clients: `make-admin.sql` makes A an admin while it is connected, and A must print
`account_updated` `"isAdmin":true` and report it in `status` on that same session (#75); A makes
B an admin, and B must print and report the same without reconnecting; A renames B
with a lock and B's `reconnect` must sign in under the new name; A kicks B (`session_ended`
`kicked`, no reconnect by itself, then `reconnect` works); A bans B (`session_ended` `banned`,
B's `reconnect` gets `connect_failed` `Banned`) and unbans it, and an `UPDATE users` through psql
does the same to B's session with its own reason and lifts it again (#75); A creates a room for
text and
voice, B joins its voice, A makes it text-only, and B must print `voice_left` and have its next
`voice-join` refused, both with "voice is disabled in this room"; and (protocol 23) B is refused
a room and a role, A creates a role with `manage-rooms` and assigns it to B, B must see
`role_updated`, `user_updated` with the role and `account_updated` with the permission and then
create a room, and after A deletes the role B sees `role_deleted`, loses the permission and is
refused a room again; and (protocol 24) A makes a Public room read-only (`room-permissions-set
ROOM speak`), B's `room_list` shows `"myPermissions":["speak"]` and the server refuses B's
`send`, A grants a role `send` there and assigns it, B's list shows `send` again and its message
reaches A, then A creates a Roles room for that role (`room-create text,roles=ID`) and B must
print `room_membership` joined, be refused `room-leave`, and print `room_membership` left once
A takes the role away; and (protocol 31, #73) with B an admin again and its `admin-rooms` listed,
A creates an Admin invite room without joining it, renames it, changes its grants and deletes it,
and B, never a member, must print `admin_room_changed` `created`, `edited`, `permissions` and
`deleted` and a fresh `admin_rooms` with the new room, its new name, and finally without it,
without asking again; and (protocol 47, #113) with two more clients, C and D, A gives B and C a
role with `kick-members`, `ban-members`, `rename-members` and `manage-roles`: B kicks D, is refused
a ban of D without a reason, bans D with one (D prints the reason and nothing about B), and finds
it in `admin-bans`; B is refused against C (the same rank), A (an admin) and itself, lifts the ban,
makes two roles below its own, is refused a permission it does not hold, an edit of its own role, a
move to the top and giving its own role away, moves one role above the other (A prints the new
`role_list`) and gives it to D; B is refused the `moderation-log`, and A's must hold exactly these
actions as its ten newest entries, and (protocol 51, #303) exactly the right ones of them with
`about=` D, `by=` B and both; when A deletes the role, B's next kick is refused. Then SQL adds
1003 banned accounts, A's `admin-bans` must bring each of them once on three pages, and SQL
deletes them again.

Last (protocol 62, #467), O with a role, two rooms and an encrypted one gets a new account N. B, N
and O are refused `admin-new-accounts` and `admin-replace-account`, and A on its own account. A's
question must change nothing and say the same as the change after it. Then O is out and stays out, and
N has O's name, role and rooms on the connection it had, writes in one and reads O's old message,
which is still O's. A adds N to the encrypted room, and the moderation log must have one entry about
both. At the end the only admin has lost their account: `make-admin.sql` makes a new one an admin,
which then takes the old one's place.

`./dev.sh live --access` runs `dev/room-access-proof.sh` (also part of `--all`, after the GUI
proof) with three headless clients: admin A creates an Admin invite room and adds B, and C (not
a member) does not list it and is refused its history and its members, while B's add of C is
refused; in a Member invite room with From join history B invites C, who reads B's later message
but not A's earlier one, and B cannot remove C; in a Full history room C reads A's earlier
message; B leaves the Admin invite room and C cannot leave `#general`; A removes C, who is then
refused the history; and A creates an Admin invite room with `no-join`, finds it only in
`admin-rooms`, adds B, lists its members, is refused its history, makes it Public (C is added
and reads the whole history) and deletes it.

`./dev.sh live --registration` runs `dev/registration-proof.sh` (also part of `--all`, after
the encryption proof) with headless clients, through the [Registration](#registration) commands:

1. Admin alice gives bob a role with `create-invites` and switches the server to Invite only;
   bob sees `registration_mode`.
2. carol, a new key with no code, gets `registration_required` (`invite`): `status` reports
   `registering` and not connected, and `send` is refused.
3. bob's code signs carol up in the same session (`registration_result` `created`, `connected`
   with `"registered":true`), and her message in `#general` reaches alice.
4. frank is refused an expired code (its `expires_at` moved into the past with SQL), a revoked
   code and carol's used-up one, each with "This invite code is not valid".
5. henry opens bob's invite link: a copy naming another server key gets `link_pending`
   `key_differs`, the real one `pinned` (the code is never printed); `link-confirm` reconnects
   registering and `register form` signs him up.
6. In Invite + approval mode dave's code makes a pending request: alice gets
   `registration_request` with `pendingCount`, `registration-list` and `status`
   (`pendingRegistrations`) agree, she approves it, the count drops, and dave, still connected,
   is created at once and joins `#general`. george's request is declined with a reason, which
   he sees in `registration_result` `declined` and again in `registration_required` on his next
   attempt.
7. alice's room code (with `skip-approval`) for an Admin invite room signs erin up restricted:
   erin's `rooms` hold only that room, her `users` show alice but not carol or bob, bob does not
   see her, and SQL finds her restricted. Her direct message to carol is refused ("You no longer
   share a room with this person") until alice adds carol to the room; erin's `user_list` then
   gains carol and carol receives the next message. Making the room Public revokes its code:
   alice gets `invite_list` with it `"revoked":true`, and bob, who did not make it, gets none
   (#164).
   7a. While erin is connected, `deploy/sql/set-restricted.sql` lifts her restriction with psql:
   erin gets `account_updated` with `isRestricted` false and `room_membership` for `#general`,
   and alice `user_updated`, without a restart (#116); restricting her again the same way
   reaches both too.
   7b. Two requests through a code for another room: ivy's is approved while she is away, then
   alice deletes the room. alice's `invite_list` shows the code revoked (#164), approving jack's
   request is refused, declining it works, and ivy's next sign-in is declined by the server with
   no account made (#115).
8. A second server (`HAYCHAT_REGISTRATION_PROOF_PORT`, default 12346) on a database the proof
   creates and drops, in Invite only mode from the start (`set-registration-mode.sql`) and with
   `HAYCHAT_ADMIN_PUBLIC_KEY` set to boss's key: zed is told to register, boss signs in
   unrestricted, an operator code from `create-invite.sql` signs zed up, and `make-admin.sql`
   makes boss an admin.
9. The second server again with `HAYCHAT_HANDSHAKE_IP_BURST=1` and
   `HAYCHAT_HANDSHAKE_IP_PER_MINUTE=6` (#258): boss connects, his `reconnect` gets
   `connect_failed` "Too many connections from your network; try again later" with
   `"retryable":true`, and `connected` follows without another command.
10. The second server again with `HAYCHAT_SIGN_IN_SECONDS=5` (#419).
    `dev/tools/many-peers silent 127.0.0.2 64 SERVER_IP:PORT` asks for all 64 places from one address
    and says nothing. It gets 32, zed connects from another address, and the server's log says that
    it left connections unanswered and that others took too long to sign in.
11. Three more addresses join in, 64 connections each: silent, `hello` (a `ClientHello` and nothing
    after it) and `half-open` (connections never finished). The log says that too many in all are
    not signed in, and zed, who signed in before, `reconnect`s with his first attempt.
12. With the default limits, `many-peers member 127.0.0.6 64` signs 64 accounts in from one address,
    a full server. The server restarts, and all of them are back by themselves.
13. With `HAYCHAT_SIGN_UP_SECONDS=10`, amy's code is refused and her session ends: `status` says
    `"signUp":"ended"`. SQL gives the code another use, and `register form` alone connects again,
    sends what the form still holds and signs her up.

The proof restores the running server's registration mode when it ends, also after a failure,
so the proofs after it find the server as it was. Steps 8 to 13 need a database role that may
create databases, as the throwaway PostgreSQL of `./dev.sh` and CI provide. `dev/live-proof.sh`
passes its server binary in `HAYCHAT_SERVER_BIN`; run alone, the proof builds one.

`./dev.sh live --sign-in` runs `dev/sign-in-proof.sh` (also part of `--all`, after the
registration proof): what somebody on the network can read of a sign-in (protocols 46 and 56, #290).
Headless clients connect through `dev/tools/udp-tap SERVER_IP:PORT CAPTURE`, a UDP forwarder on
a free port of 127.0.0.1 that writes every datagram to `CAPTURE.to-server` and
`CAPTURE.to-client`, and the proof searches those files:

1. bob signs in for the first time, to a server that his client has never seen. The field names of
   `ClientHello`, `ServerHello` and `ClientAuthRequest` and the server's key are readable. In neither
   direction is his name, his account's key or his device's, nor a field name of
   `ClientIdentityPayload`, nor to him one of `ServerAuthSuccess`.
2. bob signs in again (`reconnect`), now with the server's key pinned: the same.
3. A second device of dana's account, whose key is not the account's, signs in: neither key is in
   the recording. Then dana's first device removes it. Its session ends, its `reconnect` is refused,
   and neither the keys nor the reason are in the recording.
4. A ban with a reason, made in SQL, ends bob's session and refuses his `reconnect`. The harness
   prints the reason (`session_ended`, `connect_failed` `Banned`); the recording has neither it
   nor the sentence.
5. The server is Invite only and carol gets `registration_required`: neither the text nor the
   mode is in the recording, nor who she is. She registers with a code from `create-invite.sql`,
   which is not in it either.

A name or a key is searched as its bytes, in hex, and in base64 in both alphabets as it comes out at
each of the three places in a group; of a key each half is searched too, because ENet may split a
packet in the middle of one. The search first has to find a random key in every one of these forms in
a file made for it, and the server's key in the recording. Every other search too first has to find
something that is readable, so an empty recording fails. The proof restores the server's registration
mode.

`./dev.sh live --all` runs the harness smoke test (`dev/harness-smoke.sh`, above) after the live
client tests. Its step 2 relies on Public rooms: a new account joins every Public room, and the
server creates `#general` (room 1) on an empty database before it reports readiness, which
`dev/live-proof.sh` checks before any client connects. If the sender is not a member of room 1
the server answers with `protocol_error "Not a room member"` and step 2 fails with a
`[two-client]` message.

### Database Connection Proof

`./dev.sh live --database` runs `dev/database-proof.sh` (also part of `--all`): the server lock
(#74), a lost database connection (#276), a frozen PostgreSQL (#291) and what becomes of a message
whose answer was lost (#329), with servers and headless clients of its own.

1. A server started while another one runs on the same database logs that it waits, and starts
   once the first is stopped. That one is killed, and the next starts at once.
2. ann, ben and dot, who only listens, are connected. A second server on their database, on
   another UDP port, exits with status 1 and a `[Startup]` line that names the database. While it
   waits, `deploy/sql/make-admin.sql` makes ann an admin and messages go through.
3. While the insert of a message of ann's is under way (a trigger holds it), PostgreSQL ends the
   server's sessions (`pg_terminate_backend`) and takes no new ones. That message gets a
   `protocol_error` with "The server does not know yet whether this message was stored; you will
   hear as soon as it does" and its `clientMessageID`, stays in flight and out of ann's draft
   (`draft`), and its insert ran once and never again. ann's next sends get "The server cannot reach its database right now; try again in a
   moment" the same way, and are never stored. ben is made an admin in the
   database meanwhile. When PostgreSQL takes connections again, the same server process holds the
   lock again, a second `protocol_error` ("This message was not stored; you can send it again")
   returns the first message to ann's draft, messages go through, and ben gets `account_updated`.
4. PostgreSQL is stopped for a few seconds. A room message, an encrypted direct message and an
   upload (`attachment_error`) are refused, and cat, a new client, gets `connect_failed` with
   `"retryable":true`. ann's first message to dot needs dot's encryption key, which is refused as
   well (a `protocol_error` with an empty `clientMessageID`), so the message waits
   (`"queued":true`). PostgreSQL starts: ann's client asks for the key again by itself (#285) and
   the message goes out encrypted (`direct_queue` with `"state":"sent"`), cat gets in by herself,
   all three work, and the server's log has exactly one line for each loss and each return.
5. PostgreSQL is frozen (`SIGSTOP` to all its processes), so its host still answers and it does not,
   under a server with `HAYCHAT_DATABASE_STATEMENT_SECONDS=8`. A message eve sends into a freeze of
   2 seconds reaches fay after it. In a longer one, eve's message is given up after 8 seconds
   ("... does not know yet ..."), fay's behind it is refused as never sent, and
   eve's next at once; the log names the kind of request that was given up. PostgreSQL goes on, and
   the same server process sends messages. Then only the server's own session is stopped: PostgreSQL
   answers, but the server's new session waits for the server lock and requests are refused, until
   the old session goes on and ends. Whether PostgreSQL stored the messages that were given up
   (the proof prints it: as a rule in the freeze, but not in the hung session) is settled when the
   server is back, does not change afterwards, and is what fay's `history` shows. Before anybody
   asks for the history, each one that was stored has reached fay as a `room_chat`, once, and eve's
   draft does not have its text; each one that was not is back in eve's draft, and fay never hears
   of it. The same is then checked, in freezes of their own, for an encrypted direct message, for a
   message to an encrypted room whose sender runs `reconnect` before the answer comes (eve's client
   finds the answer in the history), and for an edit. The server gives up the request it is at when
   PostgreSQL freezes, which may be another one from just before (a client's `ClientSyncMarks`). The
   proof reads in the log which one it was. When it was another, eve's must be refused as never
   sent, and the proof thaws PostgreSQL and tries again with another text, three times at most.
6. On a database of its own, a `psql` session waits for the lock when the server's sessions are
   ended, and gets it, as a second server would. The server gives up after 60 seconds, says why and
   exits with status 1. This runs beside the other steps, so the proof takes about a minute and a
   half.
7. On another database of its own, the server's session is stopped (`SIGSTOP`), so PostgreSQL cannot
   end it, for longer than those 60 seconds (beside the other steps too). There is no second server,
   so this one stays, with ivy connected: ivy's messages are refused, the log says every minute
   that the server's own session still holds the lock, and once that session goes on and ends, the
   same server process sends messages again.
8. On a database of its own, one migration takes 20 seconds more, which is longer than the 16
   everything else at a start may take: an event trigger the proof puts there waits in it. The log
   says when the migration begins, that it still runs and when it is done, and the server starts
   (beside the other steps). On another database it takes 10 minutes: SIGINT ends the server at once
   with status 1 and a line that names the migration, SIGTERM ends the next one with 143, nothing of
   the migrations is left, and the server after them starts.

It never stops the PostgreSQL that `HAYCHAT_DATABASE_*` names. It makes a second cluster in a
temporary directory on the database host, on port 5433 (`HAYCHAT_DATABASE_PROOF_PG_PORT`), through
`COPY ... TO PROGRAM`, and deletes it again; the role must therefore be a superuser, as in the
throwaway pod. Its servers use UDP ports 12348 to 12353 (`HAYCHAT_DATABASE_PROOF_PORT`). The device
proof's server uses 12354 ([Devices](#devices)), and that of the new account proof 12355
([New Account](#new-account)).

### Step Timeouts

`dev/live-proof.sh` runs every step under `timeout`, so a hung client, proof script or test
binary fails the run within minutes instead of using up CI's two-hour job limit. The limits
are a safety net: a failing test names itself and exits on its own. A step that runs out prints
`[live] STEP timed out after N s` and the run fails with its status. The limits are several
times a normal run, the compile included:

| Step | Limit |
| --- | --- |
| Live client tests (startup auth, room chat, direct message, in-process voice) | 20 min |
| `dev/harness-smoke.sh`, `dev/admin-proof.sh`, `dev/room-access-proof.sh`, `dev/registration-proof.sh`, `dev/sign-in-proof.sh`, `dev/database-proof.sh` | 10 min each |
| `dev/voice-proof.sh`, `dev/ui-smoke.sh` | 15 min each |
| `dev/ui-pictures-smoke.sh` | 10 min |
| `dev/e2ee-proof.sh` | 20 min |
| Server SQL proof (`HAYCHAT_DATABASE_SQL_TEST=1 odin test server`) | 20 min |
| The same SQL test binary with one test failing on purpose (below) | 2 min |
| Failed startup exit check | 1 min |

`HAYCHAT_LIVE_STEP_TIMEOUT_SECS` replaces every limit, for a slow machine or a short limit while
debugging (`./dev.sh live` and `ci` pass it into the container). `timeout` signals the step's
whole process group (the clients a proof started included) and kills what is left 30 seconds
later.

After the SQL proof passes, `dev/live-proof.sh` runs the same test binary again with
`HAYCHAT_DATABASE_SQL_TEST_FAIL=1`. That makes the first SQL test,
`testAbandonedSQLTestReleasesItsConnectionAgainstPostgreSQL`, fail an assertion while its
connection holds the migration lock, and the run must exit non-zero, report `1 test failed.`
with that test's name, and pass every other SQL test, each of which takes the same lock. Before
#80 such a failure left the connection open (a failed assertion skips the test's `defer`s), so
the next test waited for the lock forever; SQL tests now close their connections with
`testing.cleanup` (`routerTestLock`).

## GUI Automation

The headless harness acts as a user without the window. Its sibling, `client --ui-script FILE`,
drives the real window from a script: it clicks widgets, types, presses keys, waits until text
appears, and captures screenshots. Nothing is injected through the operating system (KDE
Wayland offers no input injection): the script runs on the UI thread between frames and pushes
synthetic SDL events, which travel the same path as real input (`handleAppEvent` →
`ui.handleEvent` → widgets). The interpreter lives in `client/ui_script.odin`; the drawn-text
registry it reads is `client/ui/automation.odin`, which records the strings drawn by
`ui.label`, `ui.wrappedLabel`, `ui.button`, transcript units and empty text inputs'
placeholders, plus every widget's hit-test rect, only while a script runs.

```sh
odin build client -out:haychat-client
SDL_VIDEO_DRIVER=offscreen ./haychat-client --ui-script smoke.uis \
	--name alice-1 --server 127.0.0.1:12345 --config-dir ./profiles/alice --window 1280x800
```

| Option | Meaning |
| --- | --- |
| `--ui-script FILE` | The script to run. Every line is parsed before the window opens, so a bad line runs nothing. |
| `--name`, `--server`, `--config-dir` | Exactly as in headless mode (the same parser). Without a name or server the window opens the first-run screen, which a script can fill in. `--headless` and `--connect-timeout` are refused. |
| `--window WxH` | Window size in window coordinates, at least `800x480` (default `1280x800`), so screenshots have a known size. |

### Running Without a Display

SDL3's `offscreen` video driver renders into memory with no display server; the Fedora SDL3
package (the dev image and CI) includes it and renders through EGL (`opengl` renderer, Mesa
in the dev image). Set `SDL_VIDEO_DRIVER=offscreen` for headless machines and containers; the
client prints what it got on stderr (`[Info] UI script: video driver offscreen renderer
opengl`). `SDL_VIDEO_DRIVER=dummy` works too, with SDL's `software` renderer. On a desktop,
leave the variable unset (or set `wayland`/`x11`) to watch the window being driven.
Use `--config-dir` (or an isolated `XDG_CONFIG_HOME`) so a scripted run never touches your own
identity in `~/.config/haychat`.

A scripted window counts as focused whatever the driver reports (`offscreen` never reports
focus), so, unlike the headless harness, it marks the room or conversation it shows read, as a
user sitting at it would (see [Read State](#read-state)).

### Script Language

One command per line. A word starting with `#` outside quotes begins a comment, so
`click "# general"  # the channel` works. TEXT is a bare word or a `"quoted string"` with the
escapes `\"`, `\\`, `\n` and `\t`. Text matches are exact and case sensitive against whole
drawn strings (a sidebar row whose text is cut off on screen still matches its full text).
Timeouts default to 5000 ms and may be at most 600000.

| Command | Effect |
| --- | --- |
| `wait MS` | Lets the UI run and draw for MS milliseconds. |
| `wait-text "TEXT" [TIMEOUT_MS]` | Waits until TEXT is drawn in the current frame. |
| `wait-count N "TEXT" [TIMEOUT_MS]` | Waits until TEXT is drawn at least N times, N from 1 to 1000 (e.g. a user under both Direct Messages and Members). |
| `wait-gone "TEXT" [TIMEOUT_MS]` | Waits until TEXT is no longer drawn (e.g. `wait-gone "Join voice"` after a room became text-only). |
| `assert-text "TEXT"` | Fails unless TEXT is drawn in the current frame. |
| `click "TEXT"` | Clicks the centre of the most recently drawn TEXT that lies on a widget (button, sidebar row, rail button, input placeholder), or else the most recent TEXT anywhere. A sidebar row therefore wins over a header repeating its label. A button that is held back because it appeared by itself (#311, see [Buttons That Are Held Back](#buttons-that-are-held-back)) is clicked once it is ready, or the command fails after 5000 ms. |
| `click-now "TEXT"` | As `click`, but also clicks a button that is held back, which then ignores it. |
| `click-id NAME [INT...]` | Clicks the widget whose ID is `ui.idOf(NAME, INT...)`, the same name and values the view passes (up to 4 integers), e.g. `click-id dm-input 1 7` for the DM composer with user 7 on server 1, or `click-id room-input 1 1`. It waits for a button that is held back, as `click` does. |
| `clock hold`, `clock advance MS`, `clock run` | Stops the clock that the interface goes by, moves it on while it is stopped, and lets it run on. See [Buttons That Are Held Back](#buttons-that-are-held-back). |
| `click X Y` | Clicks at window coordinates. |
| `right-click "TEXT"`, `right-click-id NAME [INT...]`, `right-click X Y` | The same lookups as `click`, `click-id` and `click X Y`, with the right mouse button: this opens a context menu (see [Context Menus](#context-menus)). |
| `hover "TEXT"`, `hover-id NAME [INT...]`, `hover X Y` | The same lookups as `click`, `click-id` and `click X Y`, but only moves the pointer there, pressing nothing: what opens on hover (a tooltip, a message's edit history on "(edited)", see [Message Edits](#message-edits-1)) opens after its delay, so follow it with `wait-text`. Hover somewhere else (e.g. `hover 640 80`) to move the pointer away. |
| `scroll X Y N` | Moves the pointer to window coordinates X Y and turns the wheel N notches (-100 to 100; positive scrolls the content down), for widgets below the fold of a scrolling screen. |
| `scroll-until "TEXT" X Y N [TIMEOUT_MS]` | Turns the wheel N notches at a time at X Y (as `scroll`) until TEXT is drawn, then on until TEXT is in the middle of the scroll area there (within a notch, or as far as the page goes), so what stands around TEXT, such as a button under it, is in view as well. At the page's end it turns back and looks the other way: a list that arrives late may put TEXT above the view by then. Of several TEXTs it takes the first that comes into view; one outside the scroll area counts where it is. Fails at the timeout, which is also how it ends with X Y over something inside the page that takes the wheel for itself (a text field of several lines, an open edit history). Use it for controls whose place on a long screen depends on what the server lists above them (Server settings → Admin with many accounts), then `click-id` the control. Keep N small enough that one turn moves less than the visible area. The result gives the point of the last turn as `x` and `y`. |
| `scroll-until "TEXT" "OVER" N [TIMEOUT_MS]` | The same with the wheel over the drawn text OVER (in quotes), looked up again for each turn and required to be drawn, for a scroll area whose own place is not known, such as an edit history (`"Edit history"`, its title). It stops as soon as TEXT is drawn, which may be its first pixel at the edge, and never turns back. |
| `type "TEXT"` | Delivers TEXT as one `SDL_EVENT_TEXT_INPUT` to the focused text field (click the field first). In a passphrase field the result line says `"text":"(hidden)"` instead of TEXT. |
| `key NAME` | Presses and releases a key. Names (any case): `Return`, `Enter`, `Escape`, `Tab`, `Backspace`, `Delete`, `Space`, `Up`, `Down`, `Left`, `Right`, `Home`, `End`, `PageUp`, `PageDown`, `A`, `C`, `V`, `X`, with optional `Shift+`, `Ctrl+`, `Alt+`, `Gui+`/`Cmd+` prefixes, e.g. `Shift+Return`, `Ctrl+A`. |
| `screenshot FILE.bmp` | Writes the next frame to FILE as a BMP (SDL has no PNG writer). Convert with `magick FILE.bmp FILE.png`. |
| `attach-file PATH` | Adds PATH to the composer on screen as if it was picked in the paperclip's open dialog (automation cannot drive a native dialog): its chip appears and its upload starts, or it is a failed chip saying why. See [File Attachments](#file-attachments). While Settings → Keys (or the first-run restore) is shown, PATH is the backup file to restore instead, and so is a `drop-file`. |
| `save-path PATH` | Answers the next **Save…** (a file card's button or its menu entry) with PATH instead of opening the save dialog. The file is written as `PATH.part` and renamed once checked. It also answers the next **Export…** in Settings → Keys and **Export settings…** in Settings → General. |
| `drop-file PATH` | Pushes an `SDL_EVENT_DROP_FILE` for PATH, as when a file is dragged onto the window: it goes to the composer on screen. |
| `hold-keys on\|off` | Keeps the server's answers to encryption key fetches back while on, and applies them in order when turned off, so a direct conversation with someone new stays at "Setting up encryption…" and its messages stay queued (#136). Test only: it changes what the window does with an answer, never what is sent. |
| `video-source camera\|screen SPEC` | The source the window's next camera or screen start opens, as the harness's `video-source` (for example `pattern:640x360@15`): the voice bar's **Camera** then sends a test pattern and no real camera is opened, and **Screen** skips the monitor picker. Settings → Video's preview uses the camera spec too. See [Video](#video-1). |
| `sound-source SPEC` | The source of the sound that the window shares with its next start (#226), as the harness's `sound-source` but never `system`: a tone, a file or `none`. Without it the source is `none`: a script never opens the computer's own sound. |
| `wait-id TIMEOUT_MS NAME [INT...]` | Waits until the widget `ui.idOf(NAME, INT...)` is drawn in view (the timeout comes first, since the IDs are integers), e.g. `wait-id 30000 video-tile 1 1 7 0` for user 7's camera tile. |
| `quit` | Ends the script and closes the window. Reaching the end of the file does the same. |

After every click, right-click and hover command (by text, ID or coordinates), `scroll`, `type`,
`key`, `attach-file`, `save-path`, `drop-file` and `hold-keys` the next command waits until two
more frames are drawn, so the input has been handled and its effects are on screen.
Waits re-check every frame and at least every 10 ms.

### Buttons That Are Held Back

The buttons of something that appeared by itself (a link's question, a banner about a changed key,
the confirmation before a key backup is restored) take no click for half a second and look disabled (#311, `client/ui/guard.odin`). `click` and
`click-id` wait for them, so a script needs nothing special. To check that a button is held back,
stop the interface's clock, so that the test does not depend on how fast the machine is:

```
clock hold
wait-text "Join"            # a haychat:// link was handed over
click-now "Join"            # ignored
wait 300
assert-text "Join"
clock advance 500           # half a second after the ignored click
click "Join"
wait-gone "Join"
clock run
```

An ignored click starts the half second again. The clock also drives tooltips and the caret. The
script's own waits and timeouts, the network and everything else go on.

### Context Menus

A right-click on a channel, a Direct Messages or Members row, a voice participant, a message, a
sender name or a file card in a transcript, a server's rail button, or any text field opens its context menu
at the pointer (`client/context_menu.odin` lists the entries). The menu's labels are drawn
through the automation hook, so `click "Copy message"` picks an entry, and every entry also has
a stable widget ID, `ui.idOf("menu-item", ACTION)`, with ACTION the entry's
`ContextMenuAction` value. A transcript reports the right-clicked unit only when the press is
on a unit's text line, so `right-click "TEXT"` with a message's full text (or a sender name)
is the reliable way to reach it. While a menu is open, the pointer and the wheel do not reach
what is under it, keys go to the menu (`key Down`, `key Up`, `key Return`, `key Escape`), and a
left click outside it only closes it. Text field entries (Cut, Copy, Paste, Select all) apply
on the field's next frame, and the clipboard is SDL's, which works on the `offscreen` driver
within the process.

A voice participant's menu (not your own) holds **Mute for me** / **Unmute for me** and a
volume slider labelled "Volume: N %" (0 to 200 %), whose widget ID is
`ui.idOf("menu-slider", ACTION)` with the `Volume` action's value; moving it keeps the menu
open. For an admin, the Direct Messages, Members, voice participant and sender name menus end
with **Rename…**, **Make admin** / **Remove admin**, **Kick…** and **Ban…** / **Unban**,
disabled where the server would refuse them (yourself, another admin, a banned account).
**Rename…**, **Kick…** and **Ban…** open Server settings → Admin with that account's
confirmation already open and scrolled into view (see [Admin Screens](#admin-screens)); the
others send at once. A server's rail button menu starts with **Server settings**.

```text
right-click "hello from bob"
wait-text "Copy message"
click "Copy message"
right-click "Message #general (Enter to send, Shift+Enter for newline)"
click "Paste"
key Return
```

### Admin Screens

Server settings (`click-id server-settings SERVER` or the rail menu's **Server settings**;
`click-id server-settings-close SERVER` closes it) has a Voice section that lists every other
account on the server with its volume slider, `server-voice-volume SERVER USER`, and its
**Mute for me** / **Muted for me** button, `server-voice-mute SERVER USER`: the same local
setting as the harness's `voice-volume` and `voice-mute-user`. It shows an Admin section to
admins, below Voice. Its widget IDs take the server ID and then the user or room ID:

| Widget | Meaning |
| --- | --- |
| `admin-members-search`, `admin-members-clear` | The accounts' search box, and **Clear filter** while a search or filter is set (server ID only). |
| `admin-members-role`, `admin-members-state` | The filters: a role (server, role ID; 0 "Any role", 1 "Admins") and a state (server, then 0 "Any state", 1 "Only banned", 2 "Not banned"). |
| `admin-members-previous`, `admin-members-next` | The pager, drawn when there are more than 20 matches (server, then 0 above the list, 1 below). |
| `admin-member-rename`, `admin-member-role`, `admin-member-kick`, `admin-member-ban` | A member's Rename…, Make admin / Remove admin, Kick… and Ban… / Unban. A disabled one draws no widget (its tooltip says why), so `click-id` on it fails. |
| `admin-confirm-text`, `admin-confirm-lock`, `admin-confirm`, `admin-confirm-cancel` | The open confirmation under that member: its field (the new name, or the reason), Lock name (rename only, on by default), and the Rename / Kick / Ban and Cancel buttons. |
| `admin-room-members`, `admin-room-permissions`, `admin-room-edit`, `admin-room-delete` | A room's Members… (its Members page), Permissions… (its Permissions page; only for ManageRooms, or EditRoom in the room), Edit… (the room form) and Delete… (the room form with **Confirm delete** armed). The list holds every room on the server (`ClientAdminListRooms`, protocol 15), also those the admin is not in. |
| `admin-room-create` | Create room… (server ID only). |
| `admin-reports-open`, `admin-reports-closed`, `admin-reports-refresh`, `admin-reports-more` | Reports (#267): the two lists, Refresh and Load more (server ID only). |
| `admin-report-close`, `admin-report-delete`, `admin-report-kick`, `admin-report-ban` | A report's Close report…, Delete message… (a second click deletes), Kick… and Ban… / Unban (server and report ID). |
| `admin-report-note`, `admin-report-close-confirm`, `admin-report-close-cancel` | The open Close form's field and buttons (server and report ID); Return in the field closes the report. |
| `admin-report-file-save`, `admin-report-file-cancel`, `admin-report-file-remove` | A reported file's Save…, Cancel and Remove… (server, report ID, the file's index). |

Only one page of the accounts is drawn, 20 of them, so on a server with more an account is
reached by searching for it, not by scrolling: `click-id admin-members-search 1`, `type "bob"`,
`wait-text "1 of 40 accounts"`. A confirmation opened from a menu shows its account whatever
page and filter are set.

The server's answer to the last request ("Waiting for the server…", its sentence, or its
refusal) is drawn under the row of the account it concerns (for example "Banned bob"), or
under the section's note when that account is not listed. The room form's type selector is
`click-id room-type N`, N the protocol's type number (1 text, 2 voice, 3 text and voice); its
access selector `click-id room-access N` (1 Public, 2 Member invite, 3 Admin invite), its
history selector `click-id room-history N` (1 From join, 2 Full; Create only), **Join this
room** `click-id room-editor-join`, and in an edit **Members…** `click-id room-editor-members`.
A room's Members page (from **Members…**) has `room-members-add` and `room-members-remove`
(server, room and user ID), `room-members-leave`, `room-members-edit` and `room-members-close`
(server and room ID). A
voice-only room shows "This room is voice only" where the composer would be, and a text-only
room has no **Join voice**. When your name was locked, Server settings shows it under "Name on
this server" with "Set by this server. It stays this way whatever name you choose in Settings."
instead of the field.

The role list (protocol 47, #113) has `admin-role-select SERVER ROLE` (a click on a role picks it
and gives the list the keyboard: `key Up` and `key Down` pick, `key Alt+Up` and `key Alt+Down`
move, `key Return` opens the form), `admin-role-up`, `admin-role-down` and `admin-role-edit`
(server, role ID), `admin-role-new SERVER`, and in the form `admin-role-name SERVER ROLE`,
`admin-role-permission SERVER ROLE BIT` and `admin-role-save SERVER ROLE` (ROLE 0 for a new one).
The answer ("Moved the role mods", or the refusal) is drawn under the role. A ban's **Ban** draws
no widget while a required reason is missing. **Moderation log**, after Removed files, has
`admin-moderation-refresh SERVER` and, while older entries exist, `admin-moderation-more SERVER`;
the search `admin-moderation-search SERVER` lists the accounts it finds as
`admin-moderation-person SERVER USER`, and with one picked there are `admin-moderation-side SERVER
SIDE` (0 what was done to them, 1 what they did) and `admin-moderation-everybody SERVER` (#303).

```text
right-click-id dm-member 1 7
click "Ban…"
wait-text "Ban bob"
click-id admin-confirm-text 1 7
type "spam"
click-id admin-confirm 1 7
wait-text "Banned bob"
click-id admin-member-ban 1 7
wait-text "Unbanned bob"
```

Registration (protocol 25; IDs listed at the top of `client/view_registration.odin`, all with
the server ID first). In the Admin section: `admin-registration-mode SERVER MODE` (1 Open,
2 Invite only, 3 Invite + approval); under **Invites**, `admin-invite-new` ("New invite…"), the
form's `admin-invite-note`, `admin-invite-expiry SERVER INDEX` (0 1 hour … 4 Never),
`admin-invite-uses SERVER INDEX` (0 one … 4 no limit), `admin-invite-role SERVER ROLE`,
`admin-invite-room SERVER ROOM`, `admin-invite-skip`, `admin-invite-create` ("Create code") and
`admin-invite-cancel`, then the code shown once with `admin-invite-copy` ("Copy"),
`admin-invite-copy-link` ("Copy link") and `admin-invite-done`, and `admin-invite-revoke SERVER
INVITE` per code; under **Sign-up requests** (badge text "N pending", also on the Admin heading;
the sidebar gear reads "⚙ N"), `admin-requests-show SERVER N` (0 **Pending**, 1 **All**, which
adds the decided requests, #107), `admin-request-approve SERVER REQUEST`, `admin-request-decline
SERVER REQUEST`, then `admin-request-reason`, `admin-request-decline-confirm` and
`admin-request-decline-cancel` (server, request); on an account row "Restricted" and
`admin-member-unrestrict SERVER USER` ("Lift restriction"). Server settings has
`server-settings-invite-code` (Use an invite code). The sign-up screen replaces the room while
a server asks to sign up: `signup-code`, `signup-paste`, `signup-reason` (approval mode),
`signup-submit` ("Sign up"), `signup-check-again` ("Check again") and `signup-start-again`
("Start again"). An invite link's confirmation has `link-confirm` ("Join" or "Continue") and
`link-cancel`, with no integers.

```text
click-id server-settings 1
click-id admin-invite-new 1
click-id admin-invite-create 1
wait-text "Copy link"
click-id admin-invite-done 1
wait-text "1 pending"
click-id admin-request-approve 1 4
```

### File Attachments

Attachments (plan F4, `client/view_attachments.odin`). A room or direct conversation whose
server announces attachments (and, in a room, grants Send messages and Attach files) has a
paperclip at the left of the composer, `room-attach SERVER ROOM` / `dm-attach SERVER USER`;
without them it is drawn disabled with the reason as its tooltip, and with attachments off it
is not drawn. Files added by `attach-file`, `drop-file` or the dialog become chips above the
composer with their name and "N% of SIZE" while uploading, the size when done, or the reason
they failed in red ("Attachment is too large" and "Attachment storage quota exceeded" are
refused before any upload). Each chip has a remove button, `room-file-chip-remove SERVER ROOM
INDEX` (`dm-file-chip-remove` in a direct conversation; INDEX counts from 0 in the order the
files were added, and the chip itself is `room-file-chip`). At most four files go on a message.
While the draft has files, **Send** (`room-send SERVER ROOM` / `dm-send SERVER USER`) sits at the
right of the chips; while a file uploads or failed (or was uploaded with other encryption than
the conversation now has) it is disabled with no widget, and the reason is drawn under the
chips ("Waiting for 1 upload to finish…", "Remove the file that could not be uploaded to
send"). Enter sends a message with only files too. A failed chip that can be tried again has
**Retry** (`room-file-chip-retry SERVER ROOM INDEX` / `dm-file-chip-retry SERVER USER INDEX`),
and the reason then begins "Retry or remove". While a note replaces the composer (a read-only or
voice-only room, a direct conversation without encryption) the chips stay under it with "1
attached file waits here until you can send again". While a direct conversation is at "Setting
up encryption…", each queued message is drawn above the composer as "Waiting to send: 📎 NAME ·
TEXT" (the first three, then "and N more waiting"); `hold-keys on` keeps it there.

Each file of a message is a card under its text: name, "SIZE · media/type", and **Save…**
(`room-file-save SERVER ROOM MESSAGE INDEX` / `dm-file-save SERVER USER MESSAGE INDEX`; the card
itself is `room-file` / `dm-file`). While it saves the card shows "Saving… N%", a progress bar
and **Cancel** (`room-file-cancel` / `dm-file-cancel`), then "Saved as NAME" or why it failed
("This attachment was changed on the server", "Attachment unavailable", …). A removed file's
card says why ("Attachment removed by an admin", "This file is no longer on the server", "The
message with this file was deleted" or "Attachment removed") and has no **Save…**; a message
whose list was changed on the server shows "This message's attachments were changed on the
server" instead of cards. Right-click a card (its name is drawn text, so `right-click "NAME"`
works) for **Save…**, **Copy file name** and, for admins, **Remove attachment…**, which opens a
confirmation with an optional reason: `attachment-remove-reason SERVER` (the field),
`attachment-remove-confirm SERVER` and `attachment-remove-cancel SERVER`; it closes once the
server confirmed. Admins find **Storage** in Server settings right after the Admin section:
Used, Capacity, Free space ("unknown" when the server cannot tell) and the accounts by usage,
with `admin-storage-refresh SERVER` and, for more than 20 accounts, `admin-storage-previous
SERVER` and `admin-storage-next SERVER` with "Page N of M" between them. Since protocol 29
**Removed files** follows it: one entry per removal, newest first (the file's name in bold with
the time on its right, then "PLACE · owner NAME · removed by NAME", then "Reason: …" when there
is one), with `admin-removals-refresh SERVER` and, while older entries exist, **Load more**
(`admin-removals-more SERVER`). Reach it with `scroll-until "Reason: …"` or `scroll-until "Removed files"`.

```text
click "# general"
attach-file /tmp/report.pdf
wait-gone "Waiting for 1 upload to finish…" 30000
click-id room-send 1 1
wait-text "Save…" 10000
save-path /tmp/copy-of-report.pdf
click "Save…"
wait-text "Saved as copy-of-report.pdf" 30000
right-click "report.pdf"
click "Remove attachment…"
click-id attachment-remove-confirm 1
wait-text "Attachment removed by an admin" 10000
```

### Message Edits

Editing and deleting messages (#76 M3, `client/view_message_edits.odin`). A message's
right-click menu has **Edit message** and **Delete message…** for your own messages (Edit
greyed out where you may not send, or for a sealed message that did not open), and admins get
**Delete message…** on other people's room messages; the entries are `menu-item` with the
`ContextMenuAction` value (`EditMessage`, `DeleteMessage`, `AdminDeleteMessage`). **Edit
message**, or Up in the empty composer (your newest editable message there), replaces the
composer with an "Editing message" bar over a field holding the message's text,
`room-edit-input SERVER ROOM` / `dm-edit-input SERVER USER`, with its × `room-edit-cancel` /
`dm-edit-cancel`; Return saves, Escape cancels, and the composer's draft is back afterwards.
Select the text with `key Ctrl+A` before typing a replacement. An edited message is drawn with
its latest text and "(edited)" after it, its own drawn text and widget (`room-edited SERVER ROOM
MESSAGE` / `dm-edited SERVER USER MESSAGE`); `hover "(edited)"` (or a click on it, which pins
it) opens "Edit history" with "Original" and "Edit N", each with its local time, and every
version's text, so `wait-count 2 "LATEST TEXT"` sees the latest both in the transcript and in
the history. A failed edit has "This edit could not be verified" and its reason under it. A
history that does not fit scrolls (`scroll-until "Edit N" "Edit history" NOTCHES`: it is drawn
under its message or, where there is more room, over it, so no fixed point is always on it).
`key Ctrl+Up` opens the
newest edited message's history (first that of the message being edited) and then the next older
one's, `key Ctrl+Down` goes back; an open one, which then says "Esc to close", takes Escape, and
Up, Down, PageUp and PageDown when it scrolls, and leaves every other key to the field that has
the keyboard. **Delete message…** opens "Delete message" with `message-delete-confirm SERVER` and
`message-delete-cancel SERVER`; the message then reads "Message deleted" (the author's signed
delete) or "Removed by the server" in grey italics. The newest message of a direct conversation
is also drawn under the name in its **Direct Messages** row: its latest version is there a
second time (`wait-count 2`; a text the row cuts with "…" is still found whole), and so is a
tombstone's sentence.

```text
right-click "my message"
click "Edit message"
wait-text "Editing message" 5000
key Ctrl+A
type "my message, fixed"
key Return
wait-text "(edited)" 10000
hover "(edited)"
wait-text "Edit history" 5000
wait-text "my message" 5000
hover 640 80
right-click "my message, fixed"
click "Delete message…"
click-id message-delete-confirm 1
wait-text "Message deleted" 10000
```

### Message Reports

Reporting a message (#267, `client/view_message_reports.odin`). Other people's messages have
**Report message…** in their menu (`menu-item` with `ReportMessage`; greyed out as "Report message
(not verified)" when the client could not verify the sender). It opens the dialog "Report message":
`message-report-older SERVER` and `message-report-newer SERVER` choose the version of an edited
message, `message-report-reason SERVER` is the reason and has the focus,
`message-report-send SERVER` sends (Return does not), and `message-report-cancel SERVER` cancels,
or closes the dialog once it says "Thank you. The report was filed. You are not told what becomes
of it.". The **Reports** list of the Admin section is under [Admin Screens](#admin-screens).

```text
right-click "buy my coins"
click "Report message…"
wait-text "Reason (optional)" 5000
type "third time today"
click-id message-report-send 1
wait-text "Thank you. The report was filed. You are not told what becomes of it." 10000
click-id message-report-cancel 1
```

### Video

The video UI (#208, `client/view_video.odin`). While the window shows a room whose voice it is
in and the room has a stream (or the window shares one), the top of the room is the call area:
a tile per stream, `video-tile SERVER ROOM USER KIND` (KIND 0 a camera, 1 a screen; your own
streams under your user ID), whose picture is drawn from the frame store or "Waiting for video"
/ "Waiting for key" until one arrives. A screen nobody watched yet (and a camera while Show
cameras automatically is off) shows `video-watch SERVER ROOM USER KIND` ("Watch", "Show video")
instead. A click on a tile focuses it: the stage reads "Click or press Esc for the grid" until
a click on it, Escape or **Back to grid** in its menu returns to the grid; Watch focuses the
screen it watches. A tile's right-click menu is `menu-item` with the `ContextMenuAction` value
(`VideoFocus`, `VideoUnfocus`, `VideoWatch`, `VideoStopWatching`, then `MuteForMe` and the
volume slider). The voice bar's toggles are `voice-camera` and `voice-screen` ("Camera", "Camera
on", "Screen", "Sharing"); on X11 and Windows **Screen** opens a monitor picker
(`video-monitor INDEX`, `video-monitor-cancel`), which a `video-source screen` spec skips.
The sound of a shared screen (#226, `client/sound_ui.odin`): `voice-screen-sound` is the voice bar's
toggle while the window shares a screen ("Sound", "Sound…", "Sound on"); `voice-sound-share` and
`voice-sound-cancel` answer the question before the first time, and `voice-sound-off` is **Turn off**
in the note that the sound came along. `right-click-id voice-screen` opens the menu with the box
**Share sound**, which the monitor picker has as `video-monitor-sound`. `video-sound SERVER ROOM
USER` is the sign on a screen's tile and in the picture-in-picture; a click turns the sound off
("🔇 sound off" where there is room) and on. The tile's and the user's menus have
`Mute screen sound for me` and the slider `Screen volume: N %`.
Settings → Video is `settings-tab 2`, and Server settings → Admin → Video's controls are
`admin-video-camera`, `admin-video-screen`, `admin-video-field SERVER FIELD` (the
`VideoAdminField` value, 0 Streams per room … 10 Screen frames per second), `admin-video-save`
and `admin-video-revert`; "Saved." follows the server's answer. **Current load** below them
(protocol 37, #237) is plain text ("Streams", "Viewers", "Budget in use", "Sent" and a sentence
on scaling), asked for when Server settings opens and every 2 s while it stays open. Give the window
`SDL_CAMERA_DRIVER=dummy` so Settings → Video lists no real camera.

While the window shows something else than the call's room, `video-pip` is the picture-in-picture
(#225, `client/view_video_pip.odin`), `video-pip-close` its button, and `video-pip-stream SERVER
ROOM USER KIND` is drawn with it and says which stream it shows. It appears by itself, so `click-id`
waits half a second for it as for every such button. Settings → Video's switch is
`video-pip-switch`.

```text
video-source camera pattern:640x360@15
click-id room-voice 1 1
wait-text "Voice connected: #general on 127.0.0.1:12345" 15000
click-id voice-camera
wait-text "Camera on" 30000
wait-id 30000 video-tile 1 1 7 0
wait-gone "Waiting for video" 30000
click-id video-tile 1 1 7 0
wait-text "Click or press Esc for the grid" 5000
key Escape
```

### Settings Files in the Window

The end of Settings → General (#68, `client/view_settings_file.odin`) has `settings-export`
(**Export settings…**, answered by `save-path`) and `settings-import` (**Import settings…**; use
`attach-file` or `drop-file` instead while General is shown). The page is longer than the window
when there are several servers: `scroll 700 400 40` moves to its end. The confirmation takes the
page's place and starts at its top: the boxes `settings-import-names` and
`settings-import-servers`, drawn only when the file has such lines, `settings-import-confirm`, which
does nothing while there is nothing to import, and `settings-import-cancel`.

### Key Backups in the Window

Settings → Files (#287) is `settings-tab 4`; its checkbox is `settings-photo-details`.

Settings → Keys (#84, `client/view_key_backup.odin`) is `settings-tab 3`. Its widgets:
`keys-export-passphrase`, `keys-export-repeat` (only while the account has no passphrase), the box `keys-export-messages` (only when messages
are kept, and once their size is known), `keys-export` (**Export…**, answered by `save-path`),
`keys-choose` (**Choose file…**; use `attach-file` instead), `keys-import-passphrase`,
`keys-restore` (**Restore…**), `keys-stop` (while a job with messages runs), `keys-done`; and in
the confirmation, which every restore goes through, `keys-add-messages` (**Only add the messages
this computer lacks**, only for this account's own backup), `keys-confirm-export` (not on an empty
profile), the box `keys-accept`, `keys-confirm`, which does nothing until the box is ticked, and
`keys-confirm-cancel`. The first-run screen shows the restore half behind `settings-restore-keys`,
where `keys-done` is **Back**. For another computer's backup the confirmation asks (#86) whether that
computer is still in use: `keys-writer-in-use`, or `keys-writer-gone`, which asks whether it was lost
or stolen (`remove-lost` and the others of [the removal dialog](#devices-in-the-window)). With five
active devices there is also `keys-replace N` for the one that goes. `keys-confirm` does nothing before that is answered either.
A computer that is one of the account's gets only `keys-add-messages`. A file whose account key has a
passphrase of its own shows "One more passphrase" before the confirmation, with
`keys-import-passphrase`, `keys-restore` and `keys-confirm-cancel`. The page is longer than an 800 pixel window: `scroll 700 400 40`
moves to its end. The confirmation opens at its top and is as long as its list of accounts and
servers, so scroll before you click the box. Exporting and opening a backup run on their own
thread, so wait for what follows (the text `Saved to PATH`, the confirmation's title, such as
"Restore this backup?", or `wait-gone` of that title once a restore is over) rather than for a
time. Passphrase inputs draw dots, so `wait-text` never finds what was typed.

### Devices in the Window

Settings → Devices (#86, `client/view_devices.odin`) is `settings-tab 6`. Its widgets:
`devices-rename N` and `devices-remove N` for the row, counted from 0 in the order of the list,
`devices-add` (**Add a computer…**), `devices-name` and `devices-name-save` on the page for the name,
`devices-remove-confirm` on the one that asks (both with a `-cancel`), and `devices-choose N` with
`devices-choose-confirm` when one of five has to go.

The page that asks (`client/view_removal.odin`) has `remove-lost` and `remove-unused`, and does nothing
before one of them is clicked. After `remove-lost` come `remove-no-day`, `remove-day` and the field
`remove-day-text`. It holds today already, so select it all (`key Ctrl+A`) before you type. In an
account with a passphrase the page also has `passphrase-current`. After a lost computer comes the page
about it, with `contacts-text`, `contacts-send` and `contacts-later`. Its heading is "… is removed from
your account." until every server has said that it knows, and then "… is locked out." if the account has
a passphrase. After a restore it also lists the account's other computers, with `others-remove N`.
`devices-past` (**Removed computers…**) opens the list of those, with `removed-lost N`, `removed-back`,
and beside a lost one `removed-tell N`, which opens the page about it again.

**Add a computer…** has the widgets of the backup (`keys-export-messages`, `keys-export`), and
`keys-other-words`, `keys-own-passphrase` (then `keys-export-passphrase` and `keys-export-repeat`) and
`keys-add-computer-done`. In an account with a passphrase there is only `keys-export-passphrase`. The
suggested words are drawn as they are, so a screenshot has them.

The account's passphrase (`client/view_account_passphrase.odin`) is below the list:
`passphrase-protect` (**Protect this account…**, **Change it…** or **Choose a key backup…**),
`passphrase-try` and `passphrase-files` (**Old files…**, with `passphrase-files-deleted` and
`passphrase-files-back` on its page). The page for a new one has `passphrase-new`, `passphrase-repeat`,
`passphrase-other-words` and `passphrase-own`, and like the page that asks for the one of now
`passphrase-current`, `passphrase-forgotten`, `passphrase-confirm` and `passphrase-cancel`. Whoever forgot
it gets `passphrase-choose` for a key backup; use `attach-file` instead. The key is made on a thread of
its own, so wait for the text that follows.

A new account (`client/view_new_account.odin`) begins with `devices-new-account` at the bottom of the
list, or `not-mine-new-account` on the page after "No, it was not me". Its page has `new-account-name`,
`new-account-backup`, `new-account-accept` (the box), `new-account-confirm`, which does nothing before
the box is ticked, and `new-account-cancel`. The backup has the widgets of **Add a computer…** and then
`new-account-go-on`, and the page afterwards `new-account-done`.

The notice above the panes, and the same one in the tab, has `device-notice N`, by its answer: 1 yes,
a copy is in use; 2 no; 3 add this computer again; 4 choose which one goes; 5 see your devices; 6 the
other one no longer exists; 7 it was me; 8 remove it; 9 enter the passphrase; 10 protect this account,
or choose a key backup when the account's key is missing; 11 not now, or OK when another computer has
set another passphrase; 12 show the files; 13 try the passphrase; 14 show what a lost computer did; 15
delete everything on this computer; 16 read the messages that are on it.

The last two are there on a computer that was removed. Its reader (`client/view_kept_messages.odin`)
has `kept-open N`, `kept-back`, `kept-older` (**Load older messages**) and `kept-list`. The question before
the deletion (`client/view_delete_everything.odin`) has `delete-everything` and `delete-cancel`, and
what follows, which takes the whole window, `delete-again` and `delete-close`.

The page behind 14 (`client/view_lost.odin`), also behind `devices-lost`, has `lost-stay N`, `lost-undo N` and
`lost-tell N` for the question, counted from 0: first those without an answer, each by server and room.
`lost-all` is **All of these may stay**, `lost-compare N` and `lost-read N` are for the contacts to
compare again, `lost-read-all` for all of them, and `lost-back`. The message to a room's members has
`tell-text`, `tell-send` and `tell-cancel`. The strip above a room that waits has `room-lost N`: 1 may
stay, 2 undo, 3 show the page, 4 write to the members.

### Output and Exit Codes

stdout carries one JSON line per command and a final summary; diagnostics go to stderr.

```json
{"ok":true,"cmd":"wait-text","line":2,"text":"# general","waitedMS":42,"frame":57}
{"ok":true,"cmd":"click","line":3,"text":"# general","x":184.0,"y":107.0,"frame":57}
{"ok":true,"cmd":"screenshot","line":4,"file":"shots/01.bmp","frame":61}
{"ok":false,"cmd":"assert-text","line":5,"text":"bye","error":"the text is not drawn in the current frame","frame":61}
{"event":"ui_script_done","failed":1,"skipped":1}
```

`frame` counts the frames the window has drawn. The window draws only when something changes, so the
difference over a `wait` tells whether something keeps it busy.

The script stops at the first failed command; the commands after it count as `skipped`. A
bad line prints `{"ok":false,"cmd":"parse","line":N,"error":"..."}` before anything runs.

| Code | Meaning |
| --- | --- |
| 0 | Every command succeeded. |
| 1 | Usage error: bad options, an unreadable script, a parse error, a profile that another client uses or whose config cannot be read (a `start` result with the `error`; see [A config that cannot be read](client-configuration.md#a-config-that-cannot-be-read)), or SDL could not start. |
| 3 | A wait timed out, an assertion failed, a lookup found nothing, or the window was closed before the script finished. |

### Screenshot of a Given State

Write a script that reaches the state, waits for text that proves it is drawn, and captures:

```text
wait-text "# general" 15000
click "# general"
wait-text "No messages yet"
screenshot /tmp/general-empty.bmp
quit
```

Combine it with headless clients to set the scene: `dev/ui-smoke.sh` starts a headless bob,
writes a script for the GUI alice with bob's user ID filled in, and lets bob answer while the
window waits.

### GUI Smoke Test

`./dev.sh live --ui` (also part of `--all` and so of `./dev.sh ci`) runs `dev/ui-smoke.sh`
against the throwaway server. alice, in the window on the offscreen driver, clicks `# general`
and the composer, sends a message that headless bob must receive, waits for bob's direct
message under Direct Messages, opens it, asserts its text, and replies from the DM composer;
bob must receive the reply as a `direct_message`. alice is an admin (her profile connects
once headlessly before the window opens, so `make_admin` has an account to grant the role to):
she opens the server's settings from the sidebar header (`click-id server-settings 1`), mutes
bob for herself in the Voice section and unmutes him again, and closes them; she clicks
**+ New room**, types a name, clicks **Create**, and waits until the room is drawn;
bob must receive `room_membership` and list the room. Then, on SDL's dummy audio driver, she
clicks **Join voice**, waits for "Voice connected", mutes and unmutes, and chooses **No microphone
(listen only)** in Settings → Voice (#320): the voice bar says so, and **Unmute** does nothing and
says why. She chooses the system default again, which comes muted, unmutes, and leaves, while bob
must see her join, each change of her mute, and leave in `voice_participants`. Last come the
context menus: she right-clicks her `#general` message, clicks **Copy message**, right-clicks
the empty composer, clicks **Paste** and sends it again (bob must receive it a second time);
then bob posts in her new room, which she is not viewing, and once its unread badge is drawn
she right-clicks the channel and clicks **Mark as read**: a second headless session of her
account (a copy of her profile, so the two never write one key store) must get the room's `read_marker` with `unreadCount` 0. Then the admin
steps (plan P4): alice right-clicks bob in Members and clicks **Make admin**, and bob's harness
must print `account_updated` with `"isAdmin":true` without reconnecting; she removes the role
again (another admin cannot be banned), clicks **Ban…** in his menu, types a reason into the
confirmation that opens in Server settings → Admin and confirms, and bob must get
`session_ended` `banned` with that reason. She unbans him with the section's **Unban**, bob's
`reconnect` signs in again, and he joins `#general`'s voice; alice right-clicks his voice row,
which holds the volume slider, and mutes him for herself. Last, she edits her room to voice
only in the room form ("This room is voice only" replaces the composer) and then to text only:
**Join voice** disappears from its header and its menu, and bob's `rooms` must list it with
`"roomType":1`. She opens Server settings from the rail button's menu, scrolls to the
Admin section's rooms list and opens the first room's Permissions page with its
**Permissions…** button (#112). Then the access modes (protocol 15): she creates an Admin invite
room from the form (`room-access 3`), invites bob from his member menu (**Invite to room…** →
**Invite to #room**, "Added bob to #room." under the composer), and opens the room's Members
page from its channel menu, which offers **Leave room**; bob must get `room_membership` for it
and list it with `"access":3`. Last, the encryption keys (protocol 16): she opens bob's **Verify
encryption…** dialog from his member menu, waits for "Not verified yet." (his key arrived and
the safety number is drawn), clicks **Mark as verified** (`verify-mark 1 BOB`) and closes it
(`verify-close 1 BOB`); her key store file must then hold bob verified. Bob's direct message
and her reply are end-to-end encrypted (protocol 17), so her pane shows the 🔒 badge; last she
opens the conversation with headless dave, whose key bundle SQL removed, sees the banner saying
he has not set up encryption, turns on **Send without encryption** (`dm-fallback-switch 1
DAVE`), accepts the confirmation (**Turn on**), sees "Unencrypted: the server can read this",
and sends with **Send unencrypted**: her message shows **Unencrypted**, and dave must receive it
with `"encrypted":false,"signed":true`. Last, the encrypted rooms (protocol 18): she opens the
room form, picks Admin invite, sees **Encrypt this room: on** with herself checked as a
manager, and creates the room; its Members page opens with her as member and manager and the
Managers section, and SQL must find the room encrypted at log version 1. Then (protocol 19) she
sends a message in it: the header shows "🔒 # room", the message carries the 🔒 badge, and SQL
must find one sealed row without its text. Then the roles and registration steps (protocols
23 and 25): before the window opens, headless erin asks to sign up with an operator code from
`create-invite.sql` while SQL holds the server in Invite + approval mode for a moment, so her
request waits and its ID goes into the script. alice's sidebar gear must show the approver badge
("⚙ N"); in Server settings → Admin she searches the accounts for bob's name in upper case
(#70: "1 of N accounts", then "No account matches." with **Admins** on top, then **Clear
filter**), makes a role with **New role…**, a name, **Create
invites** and **Manage messages** (SQL must find it with those bits only), moves the role above it
below it with Alt+Down and back with **Up** (protocol 47, #113: bob must print a `role_list` in
each order, and SQL must find the old one), switches
**Registration** to another mode and back (bob must print both `registration_mode` events, and
the server must end in its old mode), makes a code with **New invite…** and **Create code**
("Copy link" is shown, then **Done**; SQL
must find one code under her account), and, with "N pending" on **Sign-up requests**, clicks
**Approve** on erin's request: the badge drops, the row reads "Approved", and erin, still
connected, must print `connected` with `"registered":true` (her request is used up). She closes
and opens Server settings again, where only pending requests are listed, and clicks **All**
(#107): an older request that SQL made her decline must read "Declined by you · … · Reason: not
today", and erin's must still read "Approved". From `#general`'s menu she opens **Edit room…**
and its **Permissions…** and gives a role SQL made beforehand **Manage messages** there (#154):
Everyone's toggle for it does nothing (`room-permission 0 7`), the role's does
(`room-permission ROLE 7`), and SQL must find exactly that grant. Then
the attachments (plan F4, [File Attachments](#file-attachments)): in `#general` she adds an
8 MiB file with `attach-file` and drops a 2 GiB sparse one on the window with `drop-file`,
which is refused before its upload and
stays as a failed chip ("Attachment is too large") while Send waits; she removes it, waits for
the upload, types a line and clicks **Send**. bob must list the file signed with its hash and
save it with `attach-download 1 MESSAGE 0` to a matching copy. She attaches a file that does not
exist yet ("Cannot read the file"); the script creates it and has bob say so, and **Retry** on
the chip uploads it (#140), which bob must list with the right hash. bob uploads a 6 MiB file to
their direct conversation (sealed) and sends it with `dm --attach`; alice opens the
conversation, answers the save dialog with `save-path`, clicks **Save…** (the card shows its
progress and **Cancel**) and waits for "Saved as …"; the saved file must match bob's. The
script then deletes that blob from the server's directory and has bob save it, so the server
finds it gone: her card must change to "This file is no longer on the server". Then, with
`hold-keys on`, she opens gail's conversation, whom she never wrote to, attaches a file, sends it
and a second message: both are drawn as "Waiting to send: …" until `hold-keys off`, and gail must
print them encrypted and in that order and save the file to a matching copy (#136). Then
she right-clicks her own file's card, clicks **Remove attachment…**, types a reason and
confirms: her card shows "Attachment removed by an admin", bob must print
`attachment_removed` for the blob, and his next `history` lists it removed, both with the kind
`admin`. Last she opens
Server settings and scrolls to **Storage** and then (protocol 29) to **Removed files**, which
must list her removal with its reason. Under `--all` the Admin section is several screens
long, so these steps reach every control with `scroll-until` rather than a fixed scroll.
Step 15 (#76 M3) edits and deletes messages: in `#general` alice sends a message, edits it
from its menu and again with Up in the empty composer (bob must print both edits verified),
hovers "(edited)" and the history shows the original and both edits, deletes it from its menu
("Message deleted"; bob prints `removedByServer` false), and as an admin deletes a message bob
just posted ("Removed by the server"; bob prints `removedByServer` true). In her encrypted
conversation with bob she opens an edit with Up and cancels it with Escape, then sends, edits
(sealed) and deletes a message; bob prints the edit verified and the signed tombstone, and the
preview under bob's name follows both. In between (#157) bob edits a message 20 times: with a
draft in the composer alice opens its history with Ctrl+Up, scrolls to the last edit, goes back
with Page Up and on to her own message's history with Ctrl+Up, closes it with Escape and sends
the draft, which bob must receive; and with an inline edit open, Escape closes the history
first and the edit only when pressed again.
Step 16 (#208) is video, on pattern sources only (`video-source`; the window's camera driver is
SDL's dummy one): alice joins `#general`'s voice, where bob still is; bob starts a 640x360
pattern camera and her grid shows his tile with pictures; she turns on her own camera from the
voice bar (her self view joins the grid), focuses bob's tile and goes back with Escape; bob
shares a 1280x720 pattern screen, whose tile offers Watch, which she clicks (the screen is
focused and drawn); Settings → Video shows her camera's self view; in Server settings → Admin →
Video she saves a streams-per-room limit one lower (bob must print `video_settings` with it) and
then the server's own again (bob prints it too); last she looks at her other room and comes back,
and bob's newest camera `video_bitrate` must say `"paused":true` and then `"paused":false` (V11).
The screen she watches is in the picture-in-picture meanwhile (#225): it must not pause before she
closes that, and must then. In Settings the picture is back, and a click on it goes to the call.
After her window has closed, one of 800x480 shows bob's camera over their direct conversation.
In between comes the sound of a shared screen (#226), from test sources (`sound-source`): bob's
screen gets a tone, which alice turns off with the sign on its tile (bob must print a `video_bitrate`
of his sound with `"paused":true`) and on again. She shares a pattern screen: the first click on
**Sound** asks, and bob's list must have her sound after **Share sound**. With her next screen it
comes along with a note, and **Turn off** ends it. A file that does not exist stands for a capture
that ends by itself. Then another session of hers turns sound off for the server: the button is grey,
and the next screen says that it has no sound. The smallest window shows the button with the note,
and the sign on the stage and in the picture-in-picture.
Step 17 starts with a settings file (#68,
[Settings Files in the Window](#settings-files-in-the-window)): alice exports hers, which must hold
no key, and imports another through its confirmation. The change must be in her `config.json` and
the file's unknown server must not, since its box stays empty. Then comes the key backup (#84,
[Key Backups in the Window](#key-backups-in-the-window)): in
Settings → Keys alice is refused a short passphrase, exports a backup with her messages, and finds
with **Only add the messages this computer lacks** that nothing is lacking; there is nothing to
restore, since her computer is one of the account's. Before that, in Settings → Devices (#86,
[Devices in the Window](#devices-in-the-window)), she names her computer, gives her account a
passphrase, says that the other session of hers was her, tries a wrong passphrase, looks at the page
for who has forgotten it, and writes the file of **Add a computer…**. Then a second window with an empty profile restores that file from its first-run
screen, whose confirmation has a dead button until she has said whether the old computer is still in
use and ticked the box, signs in as alice and opens bob's old encrypted message. Settings → Storage of that window (#85) then lists the server with the size of
what was just read; **Delete messages from this device…** is cancelled once and confirmed once, the
page says that nothing is kept, and the message is still on screen. **Only add…** then brings the
messages back from the backup, and the profile has cache files again, like alice's own. Settings →
Devices there lists her computers. Neither
window may print the passphrase, and no import may leave a directory behind. Now bob adds a device,
and a window of alice's first computer says that one was added to her account, shows "bob added a
device." in their conversation and bob's computers in the dialog that compares keys, and removes the
restored one with her passphrase, as one that she does not use any more. SQL must find that one and
the account's own key removed and two left. (The other one of the two is the copy of her profile that
the read marker needed.) Under **Removed computers…** she then says that it was stolen after all. Its
own window must say at its next start that it was removed. It reads the messages there, with bob's
name, and deletes everything: only a file that is not HayChat's may be left. A last window starts on a copy from before the
passphrase: it must ask whether it was her who set one (#463). She says no, sees what there is to do,
and says on that page that it was her after all. Then it must say that it is a device of its own now,
and have the locked key from her other computers. Then none of her four profiles may have the account
key without the passphrase.
Last, hana's laptop is stolen. It lets gail into two encrypted rooms, makes her a manager of one, and
says that her numbers were compared. hana removes it in her window as stolen, names
a day and then says that she does not know it, and sends the message to her contacts, which bob must
get. Her window says that it changed who can read two rooms, also after a restart. On the page behind the notice she has gail
taken out of the room where she is a manager, in the strip above the other one she says the same,
and because she cannot do it there she writes to alice, who can. She opens the dialog that compares
gail's numbers again. SQL must find gail gone from the first room and still in the second, and alice
must have hana's message, encrypted.
The windows (step 21's opens before step 19's) take screenshots on the way (`01-…` to `99-…`,
with some in between such as `06b-server-settings.bmp`, `49b-dm-queued.bmp` and
`58b-history-long.bmp`). The script reads their names from the `screenshot` lines of the GUI scripts
it generates, deletes any files with those names before the window opens, and at the end prints
every path and fails naming each one that was not written, so a new shot needs no count to update
and leftovers from an earlier run never count. They stay in `HAYCHAT_UI_SCREENSHOT_DIR` when set and
otherwise in a new temporary directory, which disappears with the container under `./dev.sh`; set
`HAYCHAT_DEV_UI_SCREENSHOTS=DIR` to have `./dev.sh live` or `./dev.sh ci` mount a host directory for
them.
Step 18 (#168) needs no server: a plain window (no script, offscreen, with a configuration and
runtime directory of its own) runs, and a second start on its profile must exit with code 0
after the window printed that it was asked for; then, with a headless client on the profile, a
second start must exit with code 1 and "HayChat is already running with this profile" within ten
seconds, leaving no request behind.
Step 19 (#154) opens a window of carol's, who is no admin: the menu of a message bob posted in
`#general` has no **Delete message…**; while it is open a headless session of alice's gives carol
the role with **Manage messages** there, and the entry must appear in that open menu. carol
deletes the message (its text goes, and bob prints `message_deleted` with `removedByServer` true),
finds no entry on an admin's message, opens the menu of another message of bob's, and the entry
must go from it when alice's session takes the role away. Then (protocol 47, #113) the role gets
**Ban people**: **Ban…** appears in dave's open menu, its confirmation asks for a "Reason
(required)" and sends nothing without one, and with one dave must print `session_ended` `banned`
with that reason and SQL must find the log's entry with carol's name; **Ban…** on alice, an admin,
does nothing. The role then has **Kick people** too (protocol 58, #230): carol joins `#general`'s
voice, where bob shares his camera and screen, and stops his video from his tile's menu, and bob must
print `video_ended` for both with her reason. On her own tile **Stop video** is greyed. Then alice's
session stops carol's camera (a test pattern) with a long reason, which must stand whole in carol's
voice bar, and a click on **Camera** must be refused there with the same text.
Step 20 (#267) is reports. Before the windows open, carol posts a message in `#general` and bob
reports it with a reason, so alice's gear counts it. After step 15 alice scrolls to **Reports** in
Server settings → Admin and reads it verified, with bob's reason; **Delete message…** and
**Delete for everyone** delete the message while the report keeps its text; **Close report…**
scrolls its form into view, and Return closes the report, which she finds under **Closed** with
her note (SQL must find it closed by her and the message deleted); **Kick…** on it opens the
Members table's confirmation, and the kick must be in the moderation log. There alice searches for
carol (#303), whose part of the log has the kick on one side and nothing on the other. At the end
carol,
without the role again, reports bob's remaining message from its menu: the dialog shows the text
and who gets it, answers that the report was filed, and alice's headless session must list it
verified.
Step 21 (#86) opens a window of heidi's, whose account SQL renamed without the lock: Server
settings → Profile must say "This server has you as …", and **Use "…"** below it signs in again
with the name set in the client, which SQL must then find.
Step 22 (#468) is heidi's new account in the same window: **Make the new account** does nothing before
the box is ticked, the backup is written first, and after it SQL must have both of her accounts.
Step 23 (#467) opens a window of judy's, an admin. In the row of ivan's old account she presses **Has
a new account…**, searches for the new one and clicks it, goes back, clicks it again, reads what would
change and presses **Replace account**. The result names ivan's encrypted room, **Add** there lets the
new account in, and the moderation log shows the entry. ivan's two headless clients must then say
that the old account is out, and that the new one has his name, his role and the room.
`dev/ui-smoke.sh 127.0.0.1:12345` also runs on the host against any server.

### Pictures in the Window

`./dev.sh live --ui` then runs `dev/ui-pictures-smoke.sh` (#142), which builds a client with the
picture decoder beside it. Headless bob sends pictures that `dev/tools/picture-quarters.py` makes:
four quarters in red, green and blue, and one transparent. The script reads those four colours back
from alice's screenshots, so it also knows that the picture is the right way up and stands on gray.

- In `#general`, where anyone can post while registration is Open, the picture waits. alice goes to
  it with Alt+Up, opens its menu with Shift+F10 and shows it with Return. The message above it must
  be in the same place before and after.
- With **Settings → General → Load pictures automatically** off, pictures in bob's own room wait as
  well, and she shows one with its button. With it on again the others come by themselves, and a
  file that is cut off says "This picture could not be shown".
- A GIF of three colours plays: screenshots 0.4 s apart have more than one of them. While a menu is
  open and after a click on the GIF it keeps one colour, and the window draws at most 3 frames in
  1.2 s (`frame`; the text box's caret needs those). Its menu lets it go on. With **Settings →
  General → Play GIFs** off, one that bob sends stands until the setting is on again.
- A click shows the picture larger. Its colours are read back at twice the size, sharp where they
  meet, so it was decoded once more; the bar above it is the same whatever the picture is; and what
  she saves from there is the file. With Alt+Up, Return and Left she gets to the GIF, which plays
  there and stands still, without a frame drawn, once she presses Space.
- She removes a picture from its menu as an admin, and bob deletes the message of the one that she
  is looking at larger: both go from the window, and the larger view closes.

Its screenshots are `pictures-01-…` to `pictures-21-…`, kept like those of the smoke test. A
script waits for what is drawn in a picture's place by widget (server, room or peer, message,
file index from 0; `dm-…` in direct conversations):

| Widget | Drawn when |
| --- | --- |
| `room-file-picture` | the picture is on screen |
| `room-file-picture-loading` | it loads, or waits for the connection |
| `room-file-picture-failed` | there is a reason instead of a picture |
| `room-file-picture-waiting`, with the button `room-file-picture-show` | it waits for **Show picture** |
| `room-file-picture-larger` | beside `room-file-picture`: a picture that does not move, and a click on it opens the larger view |
| `room-file-picture-pause` | beside `room-file-picture`: a GIF that plays, and a click on it stops it |
| `room-file-picture-play` | beside `room-file-picture`: a GIF that stands, and a click lets it play |

The larger view has the same IDs in a room and in a direct conversation. `picture-large` (server,
room or peer, message, file index) is the picture, first the chat's, and `picture-large-decoded` is
there as well once nothing better comes. Its bar has `picture-large-older`, `picture-large-newer`
(both only while there is one to go to), `picture-large-play`, `picture-large-save` or
`picture-large-cancel`, and `picture-large-close`, without further numbers. The text "Close"
is on the bar and nowhere in the chat, so `wait-gone "Close"` waits until the view is closed.

In the chat, **Play GIF** is drawn whenever a GIF stands, **Pause GIF** only while the pointer or
the keyboard is on it. A script's window counts as the active one, and does not ask the desktop
about less motion. `settings-pictures-load` and `settings-pictures-play` are the switches in
Settings → General. The menu entries are **Show picture**, **Pause GIF** or **Play GIF**, **Show
larger**, **Always load pictures here** and **Stop loading pictures here**. The headless client
shows a GIF's first picture and plays none.

## Voice Engine Loopback

`client --voice-loopback` is a hidden debug mode for the voice engine (`client/voice_engine.odin`).
It opens no window and no server connection: audio goes from a source through the gate, the
Opus encoder, the per-speaker jitter buffer and the decoder to a sink, with the encoder's
output fed straight back in as a fake remote speaker. Use it to check a microphone, the
speakers, and the codec settings by ear, or to produce files for analysis. To run voice
through a server instead, use the harness's voice commands (see [Voice](#voice)).

```sh
odin build client -out:haychat-client
./haychat-client --voice-loopback --seconds 10              # microphone → speakers (use headphones)
./haychat-client --voice-loopback --source tone:440 --sink file:/tmp/out.f32 --seconds 3
./haychat-client --voice-loopback --loss 15 --always-on     # hear FEC and concealment
```

| Option | Meaning |
| --- | --- |
| `--seconds N` | How long to run, 1 to 600 (default 10) |
| `--source SPEC` | `device[:NAME]` (default: the system default microphone), `tone:HZ[:AMP]`, `file:PATH` (raw F32LE mono 48 kHz), `silence`, or `none` (no microphone: nothing is sent) |
| `--sink SPEC` | `device[:NAME]` (default: the system default output), `file:PATH` (every speaker mixed, raw F32LE mono 48 kHz, silence included), or `null` |
| `--loss PCT` | Drop this share of loopback frames (0 to 90) |
| `--threshold DB` | Voice activity threshold in dBFS (default -45) |
| `--always-on` | Send every frame (push-to-talk held) instead of gating on voice activity |
| `--noise-suppression` | Suppress noise on the microphone first (#170), as the GUI does by default: RNNoise, or WebRTC's suppressor with `--echo-cancellation` (or without RNNoise); without either it warns and runs without |
| `--rnnoise` | With `--noise-suppression`, keep RNNoise even behind the echo canceller |
| `--echo-cancellation` | Cancel what is played from the microphone with AEC3 (#171), as the GUI does by default; without WebRTC audio processing it warns and runs without |
| `--echo-sim MS:GAIN` | A file or null sink's playback returns into the capture `MS` (20 to 400) later, times `GAIN` (0 to 2), like `voice-echo-sim` |

Device names are SDL's, which on PipeWire are the device descriptions (`pactl list sinks`
shows them as `Description`); an unknown name falls back to the default device with a
warning. The input level and whether the gate is sending print every second on stderr, and
the engine counters print as one JSON line on stdout when it ends:

```json
{"result":"voice-loopback","captured":200,"sent":199,"gated":1,"captureDropped":0,"loopbackDropped":0,"decoded":198,"fec":0,"plc":0,"late":0,"decodeErrors":0,"noiseSuppression":"off","noiseBackend":"none","denoised":0,"denoiseMeanUS":0.0,"denoiseMaxUS":0.0,"echoCancellation":"off","echoFrames":0,"echoMeanUS":0.0,"echoMaxUS":0.0,"renderFrames":0,"renderMeanUS":0.0,"erleDB":0.0,"echoDelayMS":0}
```

Raw files are what SDL's `disk` driver reads and writes, so the device path also runs with no
audio server, for example in `./dev.sh shell`:

```sh
SDL_AUDIO_DRIVER=disk SDL_AUDIO_DISK_INPUT_FILE=/tmp/out.f32 \
	SDL_AUDIO_DISK_OUTPUT_FILE=/tmp/disk.f32 ./haychat-client --voice-loopback --seconds 2
```

The disk driver's output file has the playback device's format: F32LE **stereo** 48 kHz.
To listen to a raw file on the host: `pw-cat --playback --format f32 --rate 48000
--channels 1 /tmp/out.f32` (or `sox -t f32 -r 48000 -c 1 /tmp/out.f32 -d`). To try it against
virtual devices without touching your real ones, create a PipeWire null sink
(`pactl load-module module-null-sink sink_name=hc_test sink_properties=device.description=HC-Test`),
pass `--sink device:HC-Test`, record it with `pw-record --target hc_test -P
stream.capture.sink=true out.wav`, and unload the module afterwards.

## Picture Check

`client --picture-check [--box WxH] [FILE...]` (`client/picture_check.odin`, #142) shows what the
picture decoder makes of files, with no window, no server and no profile: for a picture that does
not show, and for a system where none do. On Linux and Windows, x86-64 only.

```sh
./haychat-client --picture-check photo.jpg meme.gif
```

It prints one JSON line about the decoder and one for each file:

```json
{"event":"decoder","status":"Ready","message":"Pictures are shown","libwebp":"1.6.0"}
{"event":"picture","file":"photo.jpg","bytes":4260324,"format":"JPEG","result":"Shown","width":4032,"height":6048,"shown_width":200,"shown_height":300,"animated":false,"milliseconds":178.7,"processor_milliseconds":177.3,"memory_mb":109.6}
```

- `status` is `Ready`, or why there are no pictures: `DecoderMissing` (no
  `haychat-picture-decoder` next to the client; `HAYCHAT_PICTURE_DECODER` names another),
  `OtherVersion`, `NotLockedDown`, `SystemTooOld` (a Windows without the updates that the
  lock-down needs), `CheckFailed` or `NotOnThisSystem`; `message` says it in a sentence. `libwebp`
  is its version or `missing`. On Windows a line on standard error names the step of the start that
  failed, if one did.
- `result` is `Shown`; `Failed`, `TooLarge`, `NotAPicture` or `MissingLibrary` (WebP without
  libwebp) when the decoder refused the file; `Crashed` or `TimedOut` (5 seconds) when the file
  did harm; `NotAFile` or `NotReadable`.
- `width` and `height` are the picture's own, upright; `shown_width` and `shown_height` what it was
  shrunk to for the box (`--box`, 400x300 by default). `animated` means that it can play.
- `memory_mb` is the most memory the decoder had in use.

Exit status: 0 when every file showed, 1 when one did not, 2 usage, 3 when there are no pictures
here.

## Video Source Checks

Two diagnostics open a video source with no window, no server connection and no network, and
never read or write `config.json`. `client --screen-check` is the screen sources' own check
(`screen:portal`, `screen:x11`, `screen:dxgi`): the portal's options, pixel probes and exit
statuses that `dev/screencast-pipewire-check.sh` relies on. `client --video-capture-check`
takes any source spec and measures it: one line per frame with its timing, the cost of the
conversion to I420, and DXGI's own counters. Both print the same `--list` and write the same
32-bit BMP (from BGRA, BGRx, RGBA, RGBx, I420 or NV12 frames). The checklists that use them
on real desktops are in `docs/video-manual-test.md`; the camera has its own probe
(`client --camera-probe`, there too).

### Listing the backends and monitors

`--screen-check --list` and `--video-capture-check --list` print JSON lines
(`videoScreenPrintList`, `client/video_screen_check.odin`):

| Line | Fields |
| --- | --- |
| backends | `backend` (`Portal`, `X11`, `DXGI` or `None`: what sharing uses by default), `portal`, `x11`, `dxgi` (whether each can work here) and `portalReason`, `x11Reason`, `dxgiReason` |
| `sdlVideoDriver` | SDL's video driver (`wayland`, `x11`, `windows`, …) |
| displays | `index`, `name`, `x`, `y`, `width`, `height`, `primary`, `output`: SDL's displays in SDL's order; on X11 with RandR 1.3 its outputs as they are now, in the same order, `output` being RandR's number (else 0). `index` is the INDEX of `screen:x11:INDEX` and `screen:dxgi:INDEX`, and what the monitor picker shows |
| `windowsMonitor` (Windows) | Windows' monitors in SDL's order (primary first), with their GDI `device` and HMONITOR `handle` |
| `dxgiAdapter`, `dxgiOutput` (Windows) | Every DXGI output attached to the desktop, with its `device` and `handle` |

### `client --screen-check`

`client/video_screen_check.odin` (#210, #211). It opens a screen spec (the session's backend at
15 fps without one), grabs frames at the spec's rate and prints a line per size change on
stderr and a JSON summary on stdout.

```sh
./haychat-client --screen-check --list
./haychat-client --screen-check screen:portal --frames 60 --persist --bmp /tmp/share.bmp
./haychat-client --screen-check screen:x11:0@30 --frames 90 --probe 10,10 --bmp /tmp/monitor.bmp
haychat-client.exe --screen-check screen:dxgi@30 --frames 90 --bmp primary.bmp
```

| Option | Meaning |
| --- | --- |
| `SPEC` | `screen:portal[@FPS]`, `screen:x11[:INDEX][@FPS]` or `screen:dxgi[:INDEX][@FPS]` |
| `--frames N` | Stop after N frames (default 30) |
| `--seconds S` | Give up after S seconds without them (default 30; the portal's picker is not counted) |
| `--bmp PATH` | Write the last frame as a BMP |
| `--probe X,Y` | Print the last frame's pixel at X,Y as `RRGGBB` (NV12: its luma as grey); up to 8 |
| `--bus ADDRESS` | The portal's D-Bus address (default: the session bus) |
| `--restore-token TOKEN`, `--persist` | Pass the portal an earlier token; ask it to remember the choice and print the new one |
| `--monitors-only` | Offer only monitors in the portal's picker |
| `--no-cursor` | X11: leave the cursor out (the portal and DXGI always draw it in) |
| `--list` | Print the backends and monitors (above), then exit |

The summary has `frames`, `repeated` and `captured` (pictures handed out, repeats of an
unchanged screen, new pictures), `width`, `height`, `format`, `fps`, `sourceType`, `cursor`,
PipeWire's `formatChanges`, `buffers` and `skipped`, `usesShm` (X11), the portal's new
`restoreToken`, every size seen (`sizes`), the probes, and `ended` (why the share ended
early). Exit status 0 means the frames came, 2 that the picker was cancelled, 3 that the share
ended early, 1 anything else.

### `client --video-capture-check`

`client/video_capture_check.odin` (#211). It opens any source spec of
`client/video_source.odin` (`pattern`, `file:`, `camera`, `screen:*`), grabs frames from it on
its own thread, converts each one to I420 with `libhaychat-video` when that loads (the
conversion the capture thread does), prints one line per frame and a JSON summary, and can
write the last frame as a BMP.

```sh
./haychat-client --video-capture-check --list
./haychat-client --video-capture-check --source pattern:640x360@30 --frames 30 --bmp pattern.bmp
haychat-client.exe --video-capture-check --source screen:dxgi:1@15 --frames 60 --bmp screen.bmp
```

| Option | Meaning |
| --- | --- |
| `--list` | Print the backends and monitors (above) |
| `--source SPEC` | The source to open, paced as the capture thread would |
| `--frames N` | Frames to grab (default 60) |
| `--seconds N` | Give up after this long (default 30) |
| `--bmp PATH` | Write the last frame as a BMP |
| `--sdl` | Keep SDL's video subsystem running, as the window does; without it, opening `screen:x11` or `screen:dxgi` starts it only to list the monitors |

The summary has the frame count, size and format, the frame rate between the first and last
frame, the gaps between frames, the longest `nextFrame` wait, the conversion times and the
source's error, and for `screen:dxgi` a `dxgi` object: the adapter and output, whether
`DuplicateOutput1` and system memory were used, the rotation, acquired frames, desktop and
pointer updates, timeouts, delivered and repeated frames, `accessLost` and `recreated`, and the
desktop copy's mean and longest time. It exits 1 when the source fails or gives no frame.

