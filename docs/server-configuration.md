# Server Configuration

The server reads its configuration from `HAYCHAT_*` environment variables. Where to set them
depends on how it runs:

- **Dev pod** (`./dev.sh up`): `./dev.sh` sets the database, listen, and path settings itself.
  Every other key can be set in `.env` (`cp .env.example .env`), which `./dev.sh up` and
  `./dev.sh restart` pass to the server. See [development.md](development.md).
- **Production** (the server image under quadlet or podman): the image and units set some keys,
  and the rest go in `server.env`. See [deploy/README.md "Environment
  Variables"](../deploy/README.md#environment-variables).
- **Directly** (`odin run server`, or the release binary): the same keys from the process
  environment.

## Variables

### Database

| Variable | Default |
| --- | --- |
| `HAYCHAT_DATABASE_URL` | `localhost` |
| `HAYCHAT_DATABASE_PORT` | `5432` |
| `HAYCHAT_DATABASE_USER` | `haychat` |
| `HAYCHAT_DATABASE_PASS` | `haychat` |
| `HAYCHAT_DATABASE_NAME` | `haychat` |
| `HAYCHAT_DATABASE_STATEMENT_SECONDS` | `60` (5 to 3600; see [When PostgreSQL Does Not Answer](#when-postgresql-does-not-answer)) |

The role must be able to create and alter objects in its schema (`public`), because the server
migrates the schema itself (see [Schema Migrations](#schema-migrations)). The
server needs PostgreSQL 17 or newer and a database whose encoding is `UTF8`, as PostgreSQL's own
image makes it: it compares display names with functions that work in no other (#304), and refuses
to start with a sentence that says what is wrong. The database's locale does not matter for that.

The server opens two connections with these settings: one for its queries and one that only
`LISTEN`s for changes made in the database (#116, #75, for example
`deploy/sql/set-restricted.sql` and `deploy/sql/make-admin.sql`).
Both `LISTEN` and the server lock below need a session of their own, so connect the server to
PostgreSQL directly or through a pooler in session mode. A transaction-mode or statement-mode
pooler (such as PgBouncer's `pool_mode = transaction`) hands the session to other clients between
statements: notifications are lost, and the lock protects nothing. Both connections name
themselves `haychat-server` in `pg_stat_activity`.

#### One Server per Database

A database serves one server at a time (#74): the server keeps in memory who is connected, voice,
and which accounts are restricted, and a second one would hear of none of it. Before it reads or
changes anything, the migrations included, the server takes a PostgreSQL advisory lock (session
level, key `5215583173892731906`, `DATABASE_SERVER_LOCK_KEY`) and holds it until its session ends.

- While another server holds the lock, a start waits up to 10 seconds, so a restart that overlaps
  the old server's shutdown works. Then it refuses: a `[Startup]` line with the database and the
  PostgreSQL session that holds the lock, and exit status 1. That session belongs to a server that
  runs, which you must stop first, or to one that has stopped and whose session PostgreSQL could
  not end (a disk that hangs): restart PostgreSQL then. The line names both, because PostgreSQL
  shows the same for either.
- PostgreSQL gives the lock back when the session ends, also after a crash or `kill -9`. When the
  server's host or network vanished, PostgreSQL notices after about 30 seconds (the server sets
  TCP keepalives on its session).
- The lock belongs to one database. Servers on different databases of one PostgreSQL do not meet.
- Only the server takes it. `psql`, `pg_dump` and the helpers in `deploy/sql` go on working beside
  a running server. A `pg_restore` over a running server's tables does too, which is why you must
  stop the server first ([deploy/README.md](../deploy/README.md#restoring)).

#### When the Database Goes Away

The server outlives a lost database connection (#276): PostgreSQL restarting, an ended session, a
network that drops. It logs one line when the connection is lost and one when it is back:

```text
[Database] Lost the database connection; refusing requests until it is back: ...
[Database] Connected to the database again after 3.591s
```

In between:

- Clients stay connected, and voice, video and file transfers in progress go on. Everything that
  needs the database is refused at once with "The server cannot reach its database right now; try
  again in a moment". A refused message goes back to its draft. A client that signs in is refused
  the same way and tries again by itself.
- One request can be under way when the connection goes. PostgreSQL may or may not have carried it
  out, and the server never runs it a second time. A message's sender is told that the server does
  not know yet, and the text stays out of the draft; for everything else it is "The server lost its
  database connection before it knew whether this worked; check before you try again". As soon as
  the server has its database back, it looks up what became of a message, an edit, a delete, a file
  an admin removed or a new registration mode (#329). If it was stored, everybody hears of it as if
  nothing had happened, and if not, its sender does.
- The server connects again after a pause that grows from 0.5 to 10 seconds, for as long as it
  takes. The listener does the same on its own.

That holds once the connection is closed. A database host that only **goes silent** (it lost power,
or a firewall drops its packets) does not close it, and the server does not know yet: the request
under way waits, and so does everything that needs the database after it, without an answer. TCP
gives the connection up about 30 seconds after the last sign of life; then the request under way
is reported as above, the waiting ones are refused, and the server connects again. A host that
still answers on the network while PostgreSQL does not is the [next
section](#when-postgresql-does-not-answer).

A statement that PostgreSQL itself refuses (a missing right, a damaged table) is not an outage.
The client that asked is told "The server could not do this because of an error in its database;
its log says which", and the server logs PostgreSQL's reason, without the row it was about, in a
`[Database] A statement failed: ...` line. A client that signs in is told "The server could not
check your account because of an error in its database; its operator has to look into it" and does
not try again by itself, and a `[Main] Could not check the account of peer ...` line follows.
A `[Database] A statement got no answer: ...` line is the other case: the connection went while a
statement was running, and the line about the lost connection follows.

Some of these errors pass by themselves, and a sign-in that meets one gets the outage's answer, "The
server cannot reach its database right now; try again in a moment", which clients follow without
anybody's help, after a pause that grows. By PostgreSQL's error codes they are the classes 40 (the
statement was rolled back in favour of another one, as in a deadlock), 53 (PostgreSQL is short of
disk space, memory or connections) and 57 (somebody, or a limit set in PostgreSQL, ended the
statement). Look at the log when sign-ins keep failing: a full disk passes only once somebody makes
room, and a `statement_timeout` that the sign-in always exceeds never does. So that the clients that
come back do not fill the log, these errors, those of other requests too, are logged at once and then
at most once a minute for each error code, and the line says how many were left out:

```text
[Database] A statement failed: canceling statement due to statement timeout (SQLSTATE 57014) (241 more like it since the last such line)
```

The `[Main]` line follows the same rule.

With the new session it takes the server lock before anything else, and checks that this is the
same database at the same schema version. Then it reads again what it keeps in memory (restricted
accounts, roles, bans, video settings) and sends every client fresh lists, so a change made in
between reaches them. A line `[Database] The session this server lost still holds the server lock
(...)` means that PostgreSQL has not ended the server's own old session yet. The server asks it to
again and again, and waits for as long as that takes, with such a line every minute: clients stay
connected and voice goes on meanwhile. It **stops with exit status 1** and a
`[Main] Shutting down: ...` line when it must not go on:

- another server took the lock and kept it for 60 seconds;
- another database answers at the address (a restored or recreated one), or its schema version
  differs. A new start handles both: it migrates, or says what is wrong.

A standby (a PostgreSQL in recovery) is not used; the server keeps trying until it is promoted or
the address points to the primary.

#### When PostgreSQL Does Not Answer

PostgreSQL can be frozen while its host still answers on the network (a stopped process or
container, a disk that hangs), and a statement can wait for a lock that someone holds in `psql`.
The server runs one request at a time, so everything that needs the database waits behind it.
`HAYCHAT_DATABASE_STATEMENT_SECONDS` (#291) is how long it waits for one statement. If PostgreSQL
goes on before that, the waiting requests are carried out in order. If not, the server gives the
connection up and says so:

```text
[Database] Lost the database connection; refusing requests until it is back: PostgreSQL did not finish a DatabasePostRoomChatMessageRequest within 1m0s, so the server gave it up (HAYCHAT_DATABASE_STATEMENT_SECONDS)
```

From there it goes as in [the section above](#when-the-database-goes-away): the request under way
is reported as unknown, the waiting ones are refused, and the server connects again.

- PostgreSQL may still carry out the statement that was given up, when it goes on. It does that
  before its session ends, and the server uses a new session only once the old one has ended (it
  asks PostgreSQL to end it, and the server lock tells it when). So the outcome is settled by the
  time clients are served again: the server looks it up then, and whoever checks sees it.
- If PostgreSQL cannot end the old session (a process that hangs in the disk), the server waits for
  it and says so in the log every minute. Restart PostgreSQL if that does not end by itself. Do not
  restart the server for it: it could not start until that session is gone.
- A request with several statements (a ban with many encrypted rooms) may take ten times the
  setting in all. So may one statement of those that work through a whole room or all files:
  deleting a room, repairing a member log, and the sweeps of attachments and closed reports.
  Deleting a room takes about 20 seconds per million messages. If the log line names a
  `DatabaseDeleteRoomRequest`, the room is still there: raise the setting and delete it again.
- Migrations and the checks at the start have no such limit
  ([How Long an Update Takes](#how-long-an-update-takes)).

### Network and Paths

| Variable | Default |
| --- | --- |
| `HAYCHAT_LISTEN_ADDR` | `0.0.0.0` |
| `HAYCHAT_LISTEN_PORT` | `12345` (UDP; chat and voice share it) |
| `HAYCHAT_LOG_DIR` | `./logs` |
| `HAYCHAT_FILE_STORAGE_PATH` | `./storage` |
| `HAYCHAT_SERVER_IDENTITY_FILE` | `$HAYCHAT_FILE_STORAGE_PATH/server_identity.json` |

Paths are resolved relative to the server's working directory. `HAYCHAT_FILE_STORAGE_PATH` is
the server's state directory: the server must be able to write to it at startup, and it holds
the default identity file. Nothing else is written there; attachment files go to
`HAYCHAT_ATTACHMENT_DIR` (see [Attachments](#attachments)).

### Runtime

| Variable | Default | Purpose |
| --- | --- | --- |
| `HAYCHAT_LOG_LEVEL` | `info` | Log level |
| `HAYCHAT_MAX_RESTARTS` | `5` | How many times the supervisor restarts a failed service thread before giving up |
| `HAYCHAT_RESTART_BACKOFF_MIN` | `0.1` | Shortest wait before a restart, in seconds |
| `HAYCHAT_RESTART_BACKOFF_MAX` | `10.0` | Longest wait before a restart, in seconds |
| `HAYCHAT_MAX_NETWORK_THREADS` | `4` | ENet peer capacity, 16 connections per unit (64 by default). It no longer starts threads; the name is historical |
| `HAYCHAT_SERVER_PRIVATE_KEY`, `HAYCHAT_SERVER_PUBLIC_KEY` | unset | A fixed server identity (hex). When both are unset, the server loads or generates `HAYCHAT_SERVER_IDENTITY_FILE` |
| `HAYCHAT_ADMIN_PUBLIC_KEY` | unset | Hex Ed25519 client public key allowed to claim keyless accounts that hold server roles, such as the seeded `admin`. Without it, those accounts cannot be claimed over the network. Ordinary keyless accounts are still bound to the first key that connects with their nickname (on an Open server). Since protocol 25 this key may also always sign up, in every registration mode, unrestricted and without approval. Claiming an account that holds the admin role writes one entry to the moderation log. `./dev.sh key [PROFILE]` prints a dev client profile's key |

### Voice

Voice rides the same UDP port as chat (`HAYCHAT_LISTEN_PORT`, ENet channel 2), so it needs no
extra port or firewall rule. The server relays each voice frame to the room's other participants
on its network thread and never stores or logs audio. Out-of-range values are clamped to the
range; a value that does not parse uses the default.

| Variable | Default | Purpose |
| --- | --- | --- |
| `HAYCHAT_VOICE_ENABLED` | `true` | `false` (or `0`, `no`, `off`) turns voice off server-wide; every join is refused with "voice is disabled" |
| `HAYCHAT_VOICE_MAX_PARTICIPANTS` | `25` (1 to 200) | Voice sessions per room. An account has one voice session, so a user joining from a second device takes the first device's place. A join into a full room is refused with "voice room is full" |
| `HAYCHAT_VOICE_MAX_PACKETS_PER_SECOND` | `60` (1 to 1000) | Per-connection rate limit for voice datagrams, as a token bucket with a burst of a third of the rate. A client sends 50 per second while talking, so values below 50 cut speech up |
| `HAYCHAT_VOICE_MAX_FRAME_BYTES` | `512` (64 to 512) | The largest Opus payload the server forwards; 512 is the wire format's limit. A 24 kbit/s voice frame is about 60 bytes. In an encrypted room it counts the Opus bytes inside the sealed payload, without its 18 bytes of overhead |

### Video

Camera video and screen sharing (protocol 36) ride the same UDP port (ENet channel 3). The server
forwards encoded fragments to the room's other voice participants on its network thread and never
decodes, stores or logs video. These variables are operator-only safety caps that protect the
network thread whatever the admin's video settings say; the admin settings themselves (camera and
screen sharing on or off, streams per room and per server, the total video bandwidth and each
kind's bitrate, size and frame rate caps) are in the database (`server_settings`, migration 20)
and changed from Server settings → Admin, and an SQL change to them applies at the next server
start. So are the two for the sound of a shared screen (protocol 61, migration 39): **Allow sound
with a shared screen** (`video_screen_sound_enabled`, on) and **Sound bitrate** (`video_screen_sound_max_kbps`, 128
kbit/s, 64 to 256). Sound is no stream in the limits on streams, and the **Total video** limit never
lowers it: each listener takes the bitrate and 27 kbit/s of headers from it. What people see of it
is in the [user guide](user-guide.md#the-sound-of-a-shared-screen). Out-of-range values are clamped to the range; a value that does not parse uses the default.

| Variable | Default | Purpose |
| --- | --- | --- |
| `HAYCHAT_VIDEO_ENABLED` | `true` | `false` (or `0`, `no`, `off`) refuses every camera and screen share start with "Video is disabled on this server", whatever the admin settings say |
| `HAYCHAT_VIDEO_MAX_PACKETS_PER_SECOND` | `3000` (100 to 100000) | Per-connection rate limit for video datagrams, a token bucket with a burst of one second's worth so a keyframe fits. A 30 fps 3000 kbit/s screen share is about 330 datagrams a second |
| `HAYCHAT_VIDEO_MAX_KBPS_PER_SESSION` | `20000` (500 to 1000000) | Per-connection video bandwidth in kbit/s, counted over whole datagrams before decryption, with a burst of one second's worth. Clients are told both of these caps at sign-in and send at up to 95% of them (protocol 41), so a cap below what the video settings let one session send lowers its picture quality rather than losing frames |

The `[Status]` line reports `video_streams`, `video_viewers`, the router's start, end, keyframe
request and bitrate counters and the relay's datagram counters with one `video_drops_<reason>`
pair per drop reason. Since protocol 44 also the repairs of lost fragments: `video_nacks` (requests
from viewers), `video_fragments_resent` and `video_bytes_resent` (part of `video_datagrams_out` and
`video_bytes_out`), one `video_nack_drops_<reason>` pair per reason a request was dropped
(`rate_limited`, `malformed`, `not_watching`), one `video_repair_skips_<reason>` pair per reason a
fragment was not sent again (`not_forwarded`, `above_layer`, `not_cached`, `repeated`,
`viewer_budget`, `server_budget`), and `video_drop_reports`, how often a sender was told of its
drops. `video_sound_copies` (protocol 61) counts frames of a shared screen's sound that had arrived
before: the sender sends each twice, so about half of them is normal. Repairs need no setting: they stay within the **Total video** limit the admin set and the
per-connection limits above.

For repairs the server keeps the last 300 ms of every watched stream in memory. A stream with a
bitrate of up to 6 Mbit/s (the default video settings allow 3) takes about 540 KiB, one at
20 Mbit/s up to four times and one at 50 Mbit/s up to eight times that, when what it sends in
300 ms needs it (a part is also full at 1024 fragments, however small). All streams together never
take more than 68 MiB, which is 128 such parts, whatever the settings are and however many streams
there are. Not counted in that is a list of what was sent again: 264 bytes for each viewer that
asked and each part its answer came from. A stream keeps the parts it took, also while it sends
little, until it ends, loses its last viewer or gets a lower bitrate. Once all are in use, a stream
that would take more goes on with what it has, and a new one gets its first part from the stream
that has the most, but never another's only one.
With more than 128 watched streams (sound that somebody listens to is one) the rest have none: their video still flows, but a lost
fragment is not sent again (`video_repair_skips_not_cached`), and the viewer waits for a keyframe.

### Attachments

Attachment files (protocols 26-28) are uploaded and downloaded over the same UDP port (ENet
channel 5). Their metadata is in PostgreSQL (the `attachments` table, migration 14); the files
are in `HAYCHAT_ATTACHMENT_DIR`, written by the server's storage worker thread as
`incoming/<hex>.part` while an upload runs and `blobs/<2 hex>/<hex>` once it is complete, with
mode 0600 for files and 0700 for directories. Back the directory up together with the database
([deploy/README.md "Backups"](../deploy/README.md#backups)). Out-of-range values are clamped to
the range; a value that does not parse uses the default. Byte values are plain numbers of bytes.

| Variable | Default | Purpose |
| --- | --- | --- |
| `HAYCHAT_ATTACHMENTS_ENABLED` | `true` | `false` refuses every new upload with "Attachments are disabled on this server". Stored files stay downloadable |
| `HAYCHAT_ATTACHMENT_DIR` | `./attachments` | The blob directory. Startup creates it (and `incoming/`, `blobs/`) and fails with `[Startup]` when it is `HAYCHAT_FILE_STORAGE_PATH`, contains the server identity file, or is not writable. The server image uses `/var/lib/haychat/attachments`, the `haychat-attachments` volume |
| `HAYCHAT_ATTACHMENT_MAX_BYTES` | `26214400` (25 MiB; 1 KiB to 4 GiB) | The largest file a client may upload, in stored bytes (in encrypted conversations the ciphertext with its padding and tags); larger ones are refused with "Attachment is too large". Clients learn it at sign-in and refuse such a file before uploading |
| `HAYCHAT_ATTACHMENT_ACCOUNT_QUOTA_BYTES` | `1073741824` (1 GiB; 0 = none, at most 1 TiB) | Bytes one account may have stored (removed files do not count; uploads in progress count with their declared size, which they reserve when they begin, so concurrent uploads cannot overshoot it); beyond it "Attachment storage quota exceeded". Clients learn it at sign-in |
| `HAYCHAT_ATTACHMENT_UPLOAD_BYTES_PER_HOUR` | `536870912` (512 MiB; 0 = none, at most 1 TiB) | Bytes one account may begin uploading in any hour, cancelled, failed and removed uploads included; beyond it "Attachment upload limit reached; try again later" |
| `HAYCHAT_ATTACHMENT_CAPACITY_BYTES` | `0` (none; at most 1 PiB) | Bytes the server stores for every account together; beyond it "Server storage is full". Files kept for a message report after the sender deleted the message or removed them (at most 30 days, [Reported Messages](rooms-and-accounts.md#reported-messages)) count here, but not toward that account's quota. Admins see it in Server settings → Storage |
| `HAYCHAT_ATTACHMENT_MIN_FREE_BYTES` | `1073741824` (1 GiB; 0 to 1 TiB) | Free space the blob directory's volume must keep after an upload; an upload that would go below it is refused with "Server storage is full" |
| `HAYCHAT_ATTACHMENT_PENDING_HOURS` | `24` (1 to 720) | An upload that was never sent with a message is deleted this many hours after it began |
| `HAYCHAT_ATTACHMENT_REMOVAL_LOG_DAYS` | `0` (keep for ever; at most 36500) | An entry of the removal log (Server settings → Removed files) is deleted this many days after the removal. Only its age ends an entry (below) |
| `HAYCHAT_ATTACHMENT_SESSION_BYTES_PER_SECOND` | `4194304` (4 MiB/s; 64 KiB/s to 1 GiB/s) | Each connection's transfer pace, uploads and downloads together, so file chunks never crowd out chat |
| `HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE` | `false` | One start's leave for the startup scan to delete files without a row past its guards (below). It is read only at startup, so set it for the one start that should delete them and remove it again; left set, it disables the guards on every later start |

The sweeper runs at startup and then hourly. It deletes uploads that received no chunk for an
hour, uploads and unbound files older than `HAYCHAT_ATTACHMENT_PENDING_HOURS`, files whose
message is gone (a deleted room, for example), and cancelled uploads, but never a row younger
than an hour or a file being transferred. It deletes the rows first and then the files, and
logs `[Attachments] Swept N attachment rows`. At startup the server also deletes every file in
the blob directory that is older than an hour and has no row (or whose row is a removed file),
logging each one and `[Attachments] Deleted N orphan attachment files` (for the removed ones
`[Attachments] Deleted N files of removed attachments`); this is why a restore
must load the database before the blob directory ([deploy/README.md
"Restoring"](../deploy/README.md#restoring)). Two guards keep a wrong restore order from
deleting a backup's files (#131); either keeps **every** such file, deletes nothing, and logs a
`[Attachments] Warning: ...` line with the counts that names `deploy/README.md (Restoring)` and
the override:

- The `attachments` table has no row at all while the scan found files (in `blobs/`, or
  `incoming/*.part`): even a single file stays.
- More than 10% of the files the scan found have no row, and more than 10 of them (the share
  and the floor are `ATTACHMENT_ORPHAN_PURGE_MAX_SHARE_PERCENT` and
  `ATTACHMENT_ORPHAN_PURGE_FLOOR` in `server/router_attachments.odin`). Up to 10 orphans are
  always deleted, so a stray file in a small directory still goes.

The scan counts only files older than an hour, and neither the files of rows the startup sweep
deletes meanwhile nor those whose row says the file was removed: these go whatever the guards
say. `HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE=1` lifts both guards for that start, logging `[Attachments] HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE is set: deleting N
orphan files of M past the guards` when a guard would have kept them. The `[Status]` line
counts kept orphans as `attachment_orphans_kept`.

Hourly and at startup the server also goes through the removed files that are still on a message,
deletes each from the disk and notes in its row that it is gone (`attachments.file_deleted_at`,
migration 36), so that no later pass looks at it again. This is how a removal made with
`deploy/sql/remove-attachment.sql` leaves the disk. The first passes after the upgrade to
migration 36 look at every earlier removal, 1000 at a time. A file that is not there is noted as
gone only while the blob directory looks intact: `blobs/` can be read and is not empty, and the
file's own `blobs/<2 hex>` exists. Otherwise the file may be on a volume that did not mount, and
the pass looks at the row again every hour. An upload whose client process ended is never resumed
(the client uploads the file again as a new blob), so its part file goes with the stalled uploads. The sweeper and this pass delete only by rows, so the guards do not apply to
them.

The removal log keeps who removed which file, when and why. With
`HAYCHAT_ATTACHMENT_REMOVAL_LOG_DAYS` the server deletes the older entries hourly and at startup,
1000 at a time, and logs `[Attachments] Deleted N removal log entries older than D days`. Deleting
a room or a conversation does not delete its entries, because who removed a file is asked after
the room is gone too: they lose the room and the message, and go when they are that old. The entry
is not the only place with the name of a file that was not encrypted: it stays with the message
the file was on, until that message goes.

A download that finds a file missing from the blob directory marks its row removed, with the
reason "File missing from storage" in the removal log (#132; the server is not a backup of its
files), and clients then show "This file is no longer on the server". No variable controls it.
The server marks nothing while `blobs/` is missing, unreadable or empty, or the file's shard
directory is missing, and at most 10 files an hour; each case logs an `[Attachments] WARNING:
...` line naming `HAYCHAT_ATTACHMENT_DIR` ([protocol.md](protocol.md), Missing files).

### Sign-up Limits

Sign-ups (protocol 25) are limited per session (5 attempts, and a time:
[`HAYCHAT_SIGN_UP_SECONDS`](#connections-that-are-not-signed-in)) and to 64 sessions signing up at
once. These variables (#105) add limits per network address, so one host cannot
hold every one of those 64 places or flood approvers with requests. They live in the server's
memory only and start over when it restarts. `0` turns a limit off; out-of-range values are
clamped to the range, and a value that does not parse uses the default.

| Variable | Default | Purpose |
| --- | --- | --- |
| `HAYCHAT_REGISTRATION_IP_SESSIONS` | `8` (0 to 64) | Sessions from one address that may be signing up at once. One more is refused with "Too many sign-ups from your network; try again later" and disconnected; clients try again later. A session waiting for approval keeps its place until its time is over |
| `HAYCHAT_REGISTRATION_IP_ATTEMPTS_BURST` | `30` (0 to 10000) | Size of each address's attempt bucket. Starting to sign up and every invite code sent take one token; with none left, a new session is refused (as above) and a code is answered "Too many sign-up attempts from your network; try again later". A refusal takes no token |
| `HAYCHAT_REGISTRATION_IP_ATTEMPTS_PER_MINUTE` | `10` (1 to 10000) | Tokens the attempt bucket gets back per minute, up to its size |
| `HAYCHAT_REGISTRATION_IP_REQUESTS_PER_HOUR` | `10` (0 to 10000) | Sign-up requests (Invite + approval mode) one address may make in an hour, as a bucket of that size refilled at that rate. Past it a code is answered "Too many sign-up requests from your network; try again later" before the server reads it, so a code with **Skip approval** is refused too until a token comes back. Only requests this server process made count, not those from before a restart |

A sign-up uses two tokens (starting, then the code), and a mistyped code one more, so the
defaults let about ten people behind one address sign up together, and a household or a small
office never notices them.

- **The address is the one ENet reports**, the address the server receives UDP from. Everyone
  behind one NAT (a home or office router, carrier-grade NAT on mobile networks, a VPN exit)
  shares one address and therefore one set of limits. ENet carries no forwarded address, so a
  UDP proxy or load balancer in front of the server makes every client look like the proxy:
  then raise the limits or turn them off (`0`), and limit sign-ups at the proxy instead. A
  community whose members share one address (a school, an event's Wi-Fi) may want higher
  values while people sign up.
- **IPv6:** an IPv4-mapped IPv6 address (`::ffff:a.b.c.d`) counts as its IPv4 address. Any
  other IPv6 address is grouped by its /64 prefix, because one host or household is usually
  given a whole /64 and could otherwise pick a new address for every attempt. ENet as HayChat
  uses it today listens on IPv4 only, so this applies once the transport carries IPv6.
- **Memory:** the server tracks at most 4096 addresses (`REGISTRATION_ADDRESS_TABLE_MAX` in
  `server/router_registration_limits.odin`, a few hundred kilobytes), one entry each for these
  limits and the [handshake limit](#handshake-limit). An address whose buckets are full again is
  forgotten within a second; when the table is still full, the address used longest ago is
  forgotten to make room, and its limits start over.
- Refusals are logged only with `HAYCHAT_LOG_LEVEL=debug` (`[Main] Sign-up refused for
  ADDRESS: ...`), so a flood of them does not flood the log.

### Handshake Limit

Every connection starts with a `ClientHello`, which the server answers with key exchange work
(ML-KEM-768 and X25519, about a quarter of a millisecond) before it knows who is asking. These
variables (#258) limit how often one network address may start a handshake, with an account or
without. The address, the memory and the clamping are those of the
[sign-up limits](#sign-up-limits).

| Variable | Default | Purpose |
| --- | --- | --- |
| `HAYCHAT_HANDSHAKE_IP_BURST` | `120` (0 to 10000) | Size of each address's handshake bucket. Every `ClientHello` takes one token; with none left the server refuses it with "Too many connections from your network; try again later", before it reads the hello or does any key work, and disconnects. A refusal takes no token. `0` turns the limit off |
| `HAYCHAT_HANDSHAKE_IP_PER_MINUTE` | `120` (0 to 10000) | Tokens the bucket gets back per minute, up to its size. `0` turns the limit off too |

A refused client needs no help: it shows the sentence, tries again by itself after 1, 2, 4 and
up to 30 seconds, and connects once a token is back. The defaults leave room for a whole server
behind one address: with the default `HAYCHAT_MAX_NETWORK_THREADS` a server takes 64
connections, so everyone can come back after a restart nearly twice over before anyone waits.
With a UDP proxy in front of a larger server, set the burst to at least twice the connections it
takes (16 per unit of `HAYCHAT_MAX_NETWORK_THREADS`), or to `0` and limit connections at the
proxy. Refusals are logged with `HAYCHAT_LOG_LEVEL=debug` (`[Main] Handshake refused for
ADDRESS: ...`).

Every other refusal from before a connection is encrypted is logged at every level, once per
connection: `[Main] Refused a sign-in on peer N before it had keys: REASON`, for example
`Unsupported protocol version` for a client that has to be updated. Clients cannot show most of
these reasons ([protocol.md](protocol.md#what-a-sign-in-shows-protocol-56)).

### Connections That Are Not Signed In

A server takes 16 connections per unit of `HAYCHAT_MAX_NETWORK_THREADS`, 64 by default. A
connection has one of these places from its first datagram on, before the server knows who it is.
These variables (#419) keep connections that do not sign in from taking the places that members
need, whether they say nothing, stop halfway, or never finish connecting. The clamping is that of
the [sign-up limits](#sign-up-limits), and an address is one as there.

| Variable | Default | Purpose |
| --- | --- | --- |
| `HAYCHAT_SIGN_IN_SECONDS` | `15` (5 to 600) | How long a connection may take to sign in. After that it is told "Sign-in took too long" and disconnected. HayChat's client gives up a sign-in after 10 seconds itself and tries again. `0` does not turn it off, it is raised to 5 |
| `HAYCHAT_SIGN_UP_SECONDS` | `600` (10 to 3600) | How long a sign-up may take, from the form to the account, and so how long one that waits for approval stays connected. After that it gets "Sign-up took too long". The form stays filled in, and **Sign up** connects again by itself; a request that waits is kept too, and **Check again** asks for it |
| `HAYCHAT_SIGN_IN_IP_PERCENT` | `50` (0 to 100) | The share of the places without a member that one address may hold with connections that are not signed in: 32 of 64 on an empty server. `0` or `100` turns it off |
| `HAYCHAT_SIGN_IN_PERCENT` | `75` (0 to 100) | The share that all such connections may hold together, 48 of 64. The rest is for the addresses that somebody signed in from since the service started, so members get back in during a flood. Such an address may have this share for itself. `0` or `100` turns it off |

A connection past a share is left unanswered, as on a full server: an answer would need a place.
The client asks again within the same attempt, so when 64 members behind one address come back
after a restart, half of them connect at once and the others as those sign in, a few seconds later.
While a sign-in takes less than about half a second that needs no second attempt. With a slower
database a few clients need one, which they make by themselves: of the 64, 2 at 0.8 seconds for each
sign-in, with all of them in after 7 seconds, and 8 at 2 seconds, with all in after 12.

The server logs one line a minute for each share, at every level, with how many it left out before
it: `[Network] Left a connection from ADDRESS unanswered: too many connections from this address are
not signed in`, or `too many connections in all`. A connection that ran out of time has one of these
lines, also at every level:

- `[Main] Refused a sign-in on peer N before it had keys: Sign-in took too long`: it said nothing, or
  stopped halfway.
- `[Main] Refused a sign-in on peer N that still waited for the database: Sign-in took too long`: the
  client did its part. Look at the database.

What a peer does with its place makes no difference: a sign-up form, a connection that is still
being made and one that was told to leave count too. The last two lose their place after 5 seconds,
however slow they claim to be.

With a UDP proxy in front everybody has the proxy's address. Once somebody signed in the proxy's
address has `HAYCHAT_SIGN_IN_PERCENT`, so members and strangers share it: limit connections at the
proxy too.

The shares keep one computer without an account from filling a server. They do not do more:

- **Two addresses are enough to fill the strangers' share** of an empty server: 32 places from one
  and 16 from the other are the 75 percent. While they hold it, only addresses that somebody signed
  in from get in. After a restart there are none yet, so nobody gets in until places of the share
  come free.
- **An address stays a member's until the server restarts.** One account that signed in from four
  addresses can hold all 64 places with connections that say nothing.
- **Somebody with accounts can take places as a member.** On a server where anybody may sign up
  (Open) that is anybody.

### Retired Variables

The server no longer reads these. When one is set, startup prints `[Startup] NAME is no longer
used and is ignored (#31)` and carries on.

| Variable | Removed |
| --- | --- |
| `HAYCHAT_MAX_FILE_SIZE`, `HAYCHAT_MAX_STORAGE_CAPACITY` | #31: they limited the `ClientStoreFile` upload endpoint, which no client used and nothing could read back. It was removed. Attachments (protocol 26, #118) are limited by `HAYCHAT_ATTACHMENT_MAX_BYTES` and `HAYCHAT_ATTACHMENT_CAPACITY_BYTES` instead (see [Attachments](#attachments)); the old names are not reused |

## Registration Mode

Who may sign up is not an environment variable: it is stored in the database
(`server_settings.registration_mode`, protocol 25) so admins can change it live from the
client. A new or upgraded server is **Open**. Two SQL helpers change things without a client
(see [deploy/README.md](../deploy/README.md#first-time-setup)):

- `deploy/sql/set-registration-mode.sql` (`psql -v mode=open|invite|approval -f ...`) sets the
  mode; new sign-ins follow it at once.
- `deploy/sql/create-invite.sql` (`psql -v uses=1 -v days=7 -v note=... -f ...`) prints a new
  invite code, for an operator who has no admin account yet. Only its sha256 is stored.
- `deploy/sql/set-restricted.sql` (`psql -v account=NAME -v restricted=true|false -f ...`)
  restricts an account or lifts its restriction. A running server applies it at once (database
  change notifications, #116); no restart and no setting is needed. Roles
  (`deploy/sql/make-admin.sql`), bans and names changed with SQL are applied the same way
  ([deploy/README.md](../deploy/README.md#changing-accounts-and-roles-with-sql)).

`HAYCHAT_ADMIN_PUBLIC_KEY` can always sign up, whatever the mode. What each mode, invite codes
and restricted accounts mean is in
[rooms-and-accounts.md](rooms-and-accounts.md#registration); how sign-up looks in the client is
in the [user guide](user-guide.md#signing-up).

## Startup and Exit Status

When startup fails (invalid configuration, an unreachable or incompatible database, or a service
thread that cannot start), the server prints a line starting with `[Startup]` and exits with
status 1. A clean shutdown (SIGINT) exits 0. A service manager's `Restart=on-failure` and scripts
can therefore tell the two apart. The server logs `=== Server Running ===` once it is ready.

A start that is interrupted (Ctrl+C) before the server is ready exits with status 1 too. Connecting
to the database, with the wait for another server's lock, may take 16 seconds, and so may what
follows the migrations; the migrations themselves have [no limit](#how-long-an-update-takes).

A running server also exits with status 1 when it lost its database connection and must not go on
with what it found after it ([When the Database Goes Away](#when-the-database-goes-away)). The
line then starts with `[Main] Shutting down:`.

## Schema Migrations

The server owns its schema and migrates it at startup, before it reports readiness. The
migrations (`DATABASE_MIGRATIONS` in `server/database_migrations.odin`) are numbered, applied in
order inside one transaction under an advisory lock of their own, and recorded in the
`schema_migrations` table. A second server never gets that far
([One Server per Database](#one-server-per-database)).

| Migration | Contents |
| --- | --- |
| 1 | The v0.1.0-rc1 schema (baseline) |
| 2 | Read markers behind unread counts (protocol 11) |
| 3 | The name lock and ban columns of `users` and the room type of `rooms` (protocol 14); existing accounts stay unlocked and unbanned, existing rooms become text and voice |
| 13 | Registration (protocol 25): `server_settings` (the registration mode, migrated as Open), `invites`, `invite_roles`, `registration_requests`, and `users.restricted`/`invite_id`; existing accounts stay unrestricted |
| 14 | Attachments (protocol 26): the `attachments` table (one row per uploaded file: its owner, room or direct conversation, state, size, hash and, once attachments go on messages, its message); it starts empty |

- An empty database gets every migration.
- A database created before migrations existed (v0.1.0-rc1 and earlier dev databases) is adopted
  as version 1 with every row kept.
- An older version gets the missing migrations.
- The server never drops data. A database whose recorded version is newer than the server knows
  (a downgrade), or whose tables it does not recognise, stops startup with a `[Startup]` error and
  exit status 1 and is left exactly as it was. [deploy/README.md
  "Upgrades"](../deploy/README.md#upgrades) covers restoring a backup and resetting a throwaway
  database.

### How Long an Update Takes

Most migrations take milliseconds. One that has to work through every message or build an index
over them takes longer the more there are, and the server waits for it however long it takes
(#327). Until `=== Server Running ===` it does not answer, and clients keep trying to connect by
themselves. The log says what it is doing:

```text
[Database] Applying database migration 26 (message reports)
[Database] Still applying database migration 26 (message reports) after 10s
[Database] Still applying database migration 26 (message reports) after 20s
[Database] Applied database migration 26 (message reports) in 31.24s
[Database] The database schema is at version 26
```

The pauses between the "Still applying" lines double up to 5 minutes. They tell you that the
server waits, not how far PostgreSQL is.

- **A migration that does not end** may be waiting for a lock: a `pg_dump` or an open transaction
  in `psql` keeps a table from being changed. This names the sessions in the way:

  ```sql
  SELECT pid, pg_blocking_pids(pid) FROM pg_stat_activity
      WHERE application_name = 'haychat-server';
  ```

- **You can stop the server in the middle.** Ctrl+C (`podman stop` and `systemctl stop` send the
  same signal to the image) ends it at once with status 1, and SIGTERM ends it too. All missing
  migrations are one transaction, so PostgreSQL undoes every one of them, also those the log calls
  applied: only the line with the schema's version says that they are there to stay. The next start
  begins with the first of them again, so stopping a slow update never makes the next one shorter.
- A server that was killed leaves its session behind until PostgreSQL notices, which takes about 2
  seconds during a migration (a PostgreSQL on Windows notices only when the statement is done).
  The next start waits up to 10 seconds for it.
- A `statement_timeout` or `transaction_timeout` set for the database role or the database does not
  apply to migrations.

After migrating, a server whose `rooms` table is empty creates `#general` (see
[rooms-and-accounts.md](rooms-and-accounts.md#rooms)). `server/sql/auth_bootstrap.sql` is a
test-data fixture only and is not used by normal startup.

## Status Log

The server has no admin port or HTTP endpoint. Every five minutes
(`SERVER_STATUS_LOG_INTERVAL` in `server/status.odin`), and once when it shuts down, the main
thread logs one line of space-separated `key=value` pairs, for example:

```text
[Status] uptime=300 connected_peers=2 network_running=true database_running=true database_connected=true network_restart_pending=false database_restart_pending=false shutdown_requested=false voice_rooms=1 voice_participants=2 voice_frames_in=15000 voice_frames_relayed=14990 voice_frames_out=14990 voice_send_failures=0 voice_drops_unknown_peer=0 ...
```

- `uptime` is in seconds.
- The `*_running` and `*_restart_pending` pairs are the supervisor's view of the network,
  database and (protocol 26) storage service threads.
- `database_connected` is `false` while the server has lost its database connection and refuses
  requests ([When the Database Goes Away](#when-the-database-goes-away)).
- `voice_rooms` and `voice_participants` count rooms with an active voice session and the
  sessions in them.
- `voice_frames_in` counts datagrams received on the voice channel, `voice_frames_relayed` frames
  that passed every check, `voice_frames_out` datagrams handed to ENet for recipients,
  `voice_send_failures` failed sends, and `voice_enet_drops` those of `voice_frames_out` that ENet
  never sent (#335; `video_enet_drops` for video). That stays near 0: it counts what was queued
  when a connection ended, and the datagrams of a client that announces a limit for its own
  bandwidth, which HayChat's never does.
- One `voice_drops_<reason>` pair per drop reason: `unknown_peer`, `not_in_room`,
  `rate_limited`, `malformed`, `replayed`, `too_old`, `bad_tag`, `inactive`, `malformed_frame`,
  `wrong_room`, `muted`, `oversize`, `bad_duration`, `not_sealed` (protocol 21: an encrypted
  room's frame that is not a sealed payload), `no_speak_permission` (protocol 24: the sender may
  not speak in the room). A dropped datagram never disconnects anyone.
- Attachments (protocol 26): `attachment_uploads` and `attachment_downloads` count transfers in
  progress; `attachment_bytes_in` and `attachment_bytes_out` the file bytes received and sent
  since startup; `attachment_crypto_ms` the main thread's time sealing and opening channel 5
  packets; `attachment_blobs_swept` and `attachment_orphans` what the sweeper and the startup
  scan removed (the scan's files of removed attachments not among them), and
  `attachment_orphans_kept` the files without a row the startup scan's guards kept
  ([Attachments](#attachments)).

The frame counters start over when the network service restarts. In the dev pod, read the latest
line with `./dev.sh logs | grep -F '[Status]' | tail -n 1`; in production, see [deploy/README.md
"Server Status"](../deploy/README.md#server-status).
