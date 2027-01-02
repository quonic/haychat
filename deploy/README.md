# Deploying HayChat

<!-- This file also ships as DEPLOY.md in the server release archive, so links are absolute. -->

This guide is for the person who runs a HayChat server for testers. It covers the production
server image, running it with PostgreSQL under podman, first-time setup, backups, upgrades,
and the release builds that produce the image and the client downloads. Testers need only
[docs/tester-guide.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/tester-guide.md).

> [!NOTE]
> HayChat is unreleased. A new server version migrates the database in place on startup and
> never drops data, but it cannot be downgraded without the backup taken before the upgrade.
> Take a backup before every upgrade (see [Upgrades](#upgrades)).

## What Is Here

| File                             | Purpose                                                                                                                                |
| -------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------- |
| `deploy/Containerfile`           | Multi-stage build of the server image: Fedora 44 with the pinned Odin toolchain builds the server; a `fedora-minimal:44` stage runs it |
| `deploy/quadlet/`                | systemd units (podman quadlet): `haychat.pod`, `haychat-db.container`, `haychat-server.container`                                      |
| `deploy/sql/make-admin.sql`      | Gives one existing account the admin role; a running server tells its client at once                                                   |
| `deploy/sql/create-invite.sql`   | Prints a new invite code, for a server that is not Open and has no admin yet                                                           |
| `deploy/sql/set-registration-mode.sql` | Sets the registration mode (`open`, `invite`, `approval`) without a client                                                       |
| `deploy/sql/set-restricted.sql` | Restricts one account or lifts its restriction without a client; a running server applies it at once                             |
| `deploy/sql/attachment-usage.sql` | Shows attachment storage use: totals, the accounts that store the most, and one account's files                                 |
| `deploy/sql/remove-attachment.sql` | Removes one attachment by its blob ID; the server deletes the file within the hour                                             |
| `deploy/sql/truncate-room-log.sql` | Truncates an encrypted room's damaged member log to the version the server reported; restart the server after             |
| `deploy/sql/delete-v1-history.sql` | Deletes the encrypted history sealed before protocol 40 (without `-v confirm=1` it only counts it)                             |
| `deploy/sql/new-history-id.sql` | Names the message history anew after a backup was restored, so that clients fetch it again ([Restoring](#restoring))              |
| `deploy/release-artifacts.sh`    | Builds the server binary and client archives for a release                                                                             |
| `deploy/client-README-*.txt`     | The `README.txt` shipped in each client archive                                                                                        |
| `THIRD_PARTY_NOTICES.md`         | Third-party components, licences and credits of each artifact; shipped as `THIRD_PARTY_NOTICES.txt`                                    |
| `.forgejo/workflows/release.yml` | Release builds on Forgejo (see [Release Builds](#release-builds))                                                                      |
| `.containerignore`               | Limits the image's build context to the files it needs                                                                                 |

## The Server Image

Releases push the image to the repository's container registry:

```sh
podman pull git.spyingwind.com/quonic/haychat/server:v0.1.0   # or :latest
```

To build it yourself from a checkout (the build context must be the repository root):

```sh
podman build -f deploy/Containerfile -t haychat-server .
./dev.sh release-image            # the same, tagged localhost/haychat-server:dev
./dev.sh release-image --smoke    # also run it against a throwaway database and connect a client
```

The first build installs the packages and downloads the pinned Odin release, which takes a few
minutes; later builds reuse those layers until `dev/install-packages.sh`, `dev/toolchain.env`
or `dev/bootstrap-odin.sh` changes. The build stage uses those files, so the image is built
with exactly the packages and Odin release the dev image and CI use.

| Property          | Value                                                                                                                                                                                                                                                                          |
| ----------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| Base              | `registry.fedoraproject.org/fedora-minimal:44`, about 150 MB in total                                                                                                                                                                                                          |
| Runtime packages  | `libpq` and `enet` (the binary links `libpq.so.5`, `libenet.so.7`, and glibc)                                                                                                                                                                                                  |
| Entrypoint        | `/usr/local/bin/haychat-server`                                                                                                                                                                                                                                                |
| User              | `haychat`, UID/GID `10001`, not root                                                                                                                                                                                                                                           |
| Working directory | `/var/lib/haychat`                                                                                                                                                                                                                                                             |
| Volumes           | `/var/lib/haychat/logs` (`HAYCHAT_LOG_DIR`), `/var/lib/haychat/storage` (`HAYCHAT_FILE_STORAGE_PATH`: server identity key) and `/var/lib/haychat/attachments` (`HAYCHAT_ATTACHMENT_DIR`: attachment files, protocol 26)                                                       |
| Port              | `12345/udp` (clients)                                                                                                                                                                                                                                                          |
| Stop signal       | `SIGINT`, the server's graceful shutdown; it stops its worker threads and exits 0                                                                                                                                                                                              |
| Also included     | `/usr/share/haychat/sql/` (`make-admin.sql`, `create-invite.sql`, `set-registration-mode.sql`, `set-restricted.sql`, `attachment-usage.sql`, `remove-attachment.sql`, `truncate-room-log.sql`, `delete-v1-history.sql`, `new-history-id.sql`, `auth_bootstrap.sql`); `/usr/share/licenses/haychat-server/` (`LICENSE`, `THIRD_PARTY_NOTICES.txt`, and `licenses/` with the Odin, compiler-rt and pg licences); the Fedora packages' licences in `/usr/share/licenses/<package>` |

The image sets `HAYCHAT_LISTEN_ADDR=0.0.0.0`, `HAYCHAT_LISTEN_PORT=12345`, and the four
path variables (`HAYCHAT_LOG_DIR`, `HAYCHAT_FILE_STORAGE_PATH`,
`HAYCHAT_SERVER_IDENTITY_FILE`, `HAYCHAT_ATTACHMENT_DIR`) to match the volumes.

The server writes its log to stdout (read it with `journalctl` or `podman logs`).
`HAYCHAT_LOG_DIR` is created at startup and reserved for log files. The server needs no
special container settings: it runs under podman's default seccomp profile and, on SELinux
hosts, the default `container_t` label.

## Running With Quadlet (Recommended)

The units in `deploy/quadlet/` run PostgreSQL 17 and the server as systemd services in one
pod. The two containers share the pod's network and reach each other on `127.0.0.1`; the pod
publishes only UDP `12345`, so PostgreSQL is not reachable from outside.

Quadlet rather than a `podman kube play` YAML: systemd restarts the services on failure and
starts them at boot, logs go to the journal, and the settings the server needs (`Secret=`,
`RunInit=`) are plain quadlet keys instead of Kubernetes annotations. The `.pod` unit needs **podman 5.0 or newer** (Fedora 40+,
RHEL 10, Debian 13, Ubuntu 25.04). On an older podman, use the commands in
[Running With Plain Podman](#running-with-plain-podman).

The steps below install a system service as root. For a rootless user service, use
`~/.config/containers/systemd/` instead of `/etc/containers/systemd/`,
`~/.config/haychat-server/` instead of `/etc/haychat-server/`, `systemctl --user`, and run
`loginctl enable-linger $USER` once so the services run while you are logged out. The units
find their config through `%E`, which systemd expands to `/etc` for system services and to
`~/.config` for user services.

1. Create the database password as a podman secret (both containers read it):

   ```sh
   openssl rand -base64 32 | tr -d '\n' | sudo podman secret create haychat-db-password -
   ```

2. Create the config directory and the server's environment file (it must exist, even if
   empty):

   ```sh
   sudo mkdir -p /etc/haychat-server
   sudo install -m 0600 /dev/null /etc/haychat-server/server.env
   ```

   Put optional settings from [Environment Variables](#environment-variables) in
   `server.env`, one `KEY=VALUE` per line.

3. Install the units, choose the image tag, and start the pod:

   ```sh
   sudo cp deploy/quadlet/* /etc/containers/systemd/
   sudoedit /etc/containers/systemd/haychat-server.container   # Image=...:v0.1.0
   sudo systemctl daemon-reload
   sudo systemctl start haychat-pod.service
   ```

   `haychat-pod.service` starts both containers, and the `[Install]` sections start them at
   boot. Quadlet units are generated, so `systemctl enable` is neither needed nor possible.

4. Check it:

   ```sh
   sudo systemctl status haychat-server.service
   sudo journalctl -u haychat-server.service -f      # wait for "=== Server Running ==="
   ```

   After that the server logs a `[Status]` line every five minutes (see
   [Server Status](#server-status)).

5. Open the firewall (see [Network](#network)) and continue with
   [First-Time Setup](#first-time-setup).

## Running With Plain Podman

The same setup by hand, useful for a first try or on podman 4:

```sh
openssl rand -base64 32 | tr -d '\n' | podman secret create haychat-db-password -

podman pod create --name haychat -p 12345:12345/udp

podman run -d --pod haychat --name haychat-db \
	-e POSTGRES_USER=haychat -e POSTGRES_DB=haychat \
	--secret haychat-db-password,type=env,target=POSTGRES_PASSWORD \
	-v haychat-pgdata:/var/lib/postgresql/data \
	docker.io/library/postgres:17

podman run -d --pod haychat --name haychat-server --init \
	-e HAYCHAT_DATABASE_URL=127.0.0.1 \
	--secret haychat-db-password,type=env,target=HAYCHAT_DATABASE_PASS \
	--env-file "$HOME/.config/haychat-server/server.env" \
	-v haychat-logs:/var/lib/haychat/logs \
	-v haychat-storage:/var/lib/haychat/storage \
	-v haychat-attachments:/var/lib/haychat/attachments \
	git.spyingwind.com/quonic/haychat/server:v0.1.0

podman logs -f haychat-server       # "=== Server Running ===" means it is ready
```

Start PostgreSQL first: the server exits when it cannot reach the database at startup. Every
failed start prints a line starting with `[Startup]` and exits with status 1, so
`--restart on-failure` brings it back; a clean shutdown exits 0. The quadlet units start the
server only after PostgreSQL reports healthy and restart it on any exit. Once it runs, the server
outlives a PostgreSQL restart ([Database Outages](#database-outages-and-the-single-server-rule)). `podman stop haychat-server` sends SIGINT
and waits for the graceful shutdown. Leave out `--env-file` when you have no overrides.

## Environment Variables

Every server setting is a `HAYCHAT_*` environment variable; [docs/server-configuration.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/server-configuration.md)
lists them all with defaults, and [`.env.example`](https://git.spyingwind.com/quonic/haychat/src/branch/main/.env.example) documents the optional ones. In this
deployment:

| Set by                                  | Variables                                                                                                                                                                                                                                                                                                                                                                                                                    |
| --------------------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| The image                               | `HAYCHAT_LISTEN_ADDR`, `HAYCHAT_LISTEN_PORT`, `HAYCHAT_LOG_DIR`, `HAYCHAT_FILE_STORAGE_PATH`, `HAYCHAT_SERVER_IDENTITY_FILE`, `HAYCHAT_ATTACHMENT_DIR`                                                                                                                                                                                                                                                                      |
| The quadlet unit (or your `podman run`) | `HAYCHAT_DATABASE_URL=127.0.0.1`, `HAYCHAT_DATABASE_PORT`, `HAYCHAT_DATABASE_USER`, `HAYCHAT_DATABASE_NAME`, and `HAYCHAT_DATABASE_PASS` from the `haychat-db-password` secret                                                                                                                                                                                                                                               |
| You, in `server.env` (all optional)     | `HAYCHAT_LOG_LEVEL`, `HAYCHAT_MAX_RESTARTS`, `HAYCHAT_RESTART_BACKOFF_MIN`, `HAYCHAT_RESTART_BACKOFF_MAX`, `HAYCHAT_MAX_NETWORK_THREADS`, `HAYCHAT_ADMIN_PUBLIC_KEY`, `HAYCHAT_SERVER_PRIVATE_KEY`, `HAYCHAT_SERVER_PUBLIC_KEY`, `HAYCHAT_VOICE_ENABLED`, `HAYCHAT_VOICE_MAX_PARTICIPANTS`, `HAYCHAT_VOICE_MAX_PACKETS_PER_SECOND`, `HAYCHAT_VOICE_MAX_FRAME_BYTES`, the `HAYCHAT_ATTACHMENT*` limits (see [Attachment Storage](#attachment-storage-and-removing-files))                            |

`server.env` holds a secret when you set a fixed server key, so keep it
at mode `0600`. To keep the server listening on another port inside the pod, set
`HAYCHAT_LISTEN_PORT` and change the pod's `PublishPort=` to match; changing only the left
side of `PublishPort=` is simpler.

Voice is on by default in every room. `HAYCHAT_VOICE_ENABLED=false` turns it off;
`HAYCHAT_VOICE_MAX_PARTICIPANTS` (default 25) caps each room, and
`HAYCHAT_VOICE_MAX_PACKETS_PER_SECOND` (60) and `HAYCHAT_VOICE_MAX_FRAME_BYTES` (512) bound
what one connection may send. [docs/server-configuration.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/server-configuration.md#voice)
describes each one.

## Network

Clients connect over **UDP port 12345** (or the host port you published). Open it on the
host firewall and on any cloud security group or router in front of the host:

```sh
sudo firewall-cmd --permanent --add-port=12345/udp && sudo firewall-cmd --reload   # firewalld
sudo ufw allow 12345/udp                                                           # ufw
```

Voice uses the same port (it is another ENet channel on the same connection), so there is no
second port to open. Nothing else needs to be reachable. Give testers the host name (or public IP address) and the
port. The transport is encrypted (X25519 key exchange, XChaCha20-Poly1305) and every client
pins the server's identity key on its first connection, so no TLS certificate is involved.

## First-Time Setup

A fresh server is ready to chat: on its first start (whenever the `rooms` table is empty) it
creates `#general` as room 1, a Public room that every account joins. The log shows
`Created default room #general`. Testers only need the host and port.

Optionally, give your own account the admin role, which lets it create, rename, and delete
rooms from the client (**+ New room** next to the room list, **Edit room** in a room's
header), and grant the role to others, rename, kick, ban and unban accounts, and choose a
room's type (see [docs/rooms-and-accounts.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/rooms-and-accounts.md#admin-actions)):

1. Connect once with the client, using the display name that should own the server (for
   example `quonic`). The server creates the account and binds the name to your client's key.
2. Run `deploy/sql/make-admin.sql` against the database:

   ```sh
   podman exec -i haychat-db psql -U haychat -d haychat -v owner=quonic <deploy/sql/make-admin.sql
   ```

   Without a checkout, use the copy in the image:

   ```sh
   podman exec haychat-server cat /usr/share/haychat/sql/make-admin.sql \
   	| podman exec -i haychat-db psql -U haychat -d haychat -v owner=quonic
   ```

   It prints `quonic is an admin`. It fails without changing anything when no account has that
   name, and it is safe to run again. The equivalent statements, for typing into
   `podman exec -it haychat-db psql -U haychat -d haychat`:

   ```sql
   INSERT INTO server_roles (name) VALUES ('admin') ON CONFLICT DO NOTHING;
   INSERT INTO user_server_roles (user_id, role_id)
   	SELECT u.id, r.id FROM users u, server_roles r WHERE u.nickname = 'quonic' AND r.name = 'admin'
   	ON CONFLICT DO NOTHING;
   ```

3. The room controls and Server settings → **Admin** appear in the client at once: a running
   server hears of a role set in the database and tells the account's sessions, as when an
   admin appoints another from the client. A client that is not connected learns it when it
   signs in. See [Changing Accounts and Roles With SQL](#changing-accounts-and-roles-with-sql).

A banned account cannot sign in. While sign-up is open, a banned person can connect again with
a new identity key as a new account; close sign-up to stop that (below).

### The Only Admin Lost Their Account

If you are the only admin and lost the computer with your account, and have no backup of it:

1. Connect with the client as a new account, under another name for now (say `quonic2`). If sign-up
   is closed, print an invite code for yourself
   [as below](#registration-mode-and-invite-codes).
2. Run `make-admin.sql` for that name, as in step 2 above: `-v owner=quonic2`.
3. In the client, Server settings → **Admin**, find your old account, press **Has a new account…**
   and choose the new one. It gets the old one's name, roles and rooms, and the old one is locked out.

`HAYCHAT_ADMIN_PUBLIC_KEY` does not do this: it lets a key sign up in every mode, but gives the admin
role only with an account that has no key yet.

### Registration Mode and Invite Codes

A new or upgraded server is **Open**: anyone who connects gets an account. An admin changes the
mode from the client (Server settings, Admin), or you set it with SQL:

```sh
podman exec -i haychat-db psql -U haychat -d haychat -v mode=invite <deploy/sql/set-registration-mode.sql
```

`mode` is `open`, `invite` (a valid invite code is needed) or `approval` (a valid code makes a
sign-up request with a written reason, which an account with Approve registrations accepts or
declines). New sign-ins follow it at once.

To close sign-up before anyone has an account, either set `HAYCHAT_ADMIN_PUBLIC_KEY` to your
client's key (that key may always sign up, in every mode, and you then run `make-admin.sql`
for it as above), or print an invite code and sign up with it:

```sh
podman exec -i haychat-db psql -U haychat -d haychat -v uses=1 -v days=7 \
	-v note='first admin' <deploy/sql/create-invite.sql
```

It prints the code once (only its sha256 is stored). `uses` (default 1, 0 for no limit),
`days` (default 7, 0 for never) and `note` are optional, and `-v skip_approval=true` lets the
code sign up without approval in `approval` mode. Then run `make-admin.sql` for the name you
signed up with. Admins and accounts with Create invites make further codes from the client
(Server settings → Admin → **Invites**), each with a `haychat://` invite link that carries the
server's key; accounts with Approve sign-ups decide requests under **Sign-up requests**. See
[the user guide](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/user-guide.md#signing-up)
and [the server's rules](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/rooms-and-accounts.md#registration).

`server/sql/auth_bootstrap.sql` (also in the image) is the **test fixture** the dev
environment uses. It creates the accounts `admin` (ID 1) and `haypeer` (ID 2) and resets `#general`,
and it **deletes any account that holds ID 1 or 2 under another name**, with its messages.
Load it only into an empty database, and only if you want those accounts.

### Restricted Accounts

A restricted account sees and is seen by only the accounts it shares a room with, and admins
([the rules](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/rooms-and-accounts.md#restricted-accounts)).
Room codes make them; an admin restricts or lifts from the client, or you do it with SQL:

```sh
podman exec -i haychat-db psql -U haychat -d haychat -v account=erin -v restricted=true \
	<deploy/sql/set-restricted.sql
```

`restricted` is `true` or `false`; lifting also adds the account to every Public room. No
restart is needed: the server listens for changes to `users.restricted` (migration 18,
`LISTEN haychat_restricted` on a connection of its own), so the account's sessions and
everyone's user lists follow at once, as after an admin's change from a client. A plain
`UPDATE users SET restricted = ...` reaches a running server the same way, but joins no Public
rooms while the server is stopped; the helper does. If the server's listener connection drops,
it reconnects and reads the restricted accounts again, so nothing is missed.

### Changing Accounts and Roles With SQL

An admin's client does all of this ([the rules](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/rooms-and-accounts.md#admin-actions)),
with checks that SQL skips, so prefer it. When you do change these rows by hand, a running
server applies the change at once and tells the connected clients what an admin's change would
have told them (migration 23, `LISTEN haychat_roles` and `haychat_accounts`); no restart is
needed:

| Change | What the running server does |
| ------ | --------------------------- |
| `user_server_roles` (a role given or taken, `make-admin.sql`) | Tells the account's sessions and everyone's user lists, and adds the account to or takes it out of the [Role rooms](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/rooms-and-accounts.md#rooms) |
| `server_roles` (a role made, renamed, its permissions or its `position` changed, deleted) | Tells everyone about the role and its holders what they may do now |
| `users.banned_at` set, with `ban_reason` | Ends the account's sessions with that reason, and takes the account out of every encrypted room, as an admin's ban does |
| `users.banned_at` set to NULL | Lifts the ban |
| `users.nickname`, `users.nickname_locked` | Renames the account everywhere, or changes its lock. Set `nickname_locked = true` with a new name: without the lock the account keeps it only until its user changes their display name or asks for their own again |

```sql
UPDATE users SET banned_at = now(), ban_reason = 'spam' WHERE nickname = 'mallory';
UPDATE users SET banned_at = NULL, ban_reason = '' WHERE nickname = 'mallory';
UPDATE users SET nickname = 'bob', nickname_locked = true WHERE nickname = 'b0b';
```

What to know:

- **Make such changes while the server runs.** A change made while it is stopped holds from the
  next start, but nothing completes it: a banned account stays in the encrypted rooms' member
  lists, and Role rooms keep the members they had until one of those accounts' roles changes
  again. For a ban, ban the account again from a client.
- An encrypted room that a ban cannot change (its member log is damaged, or another connection
  holds the room locked) keeps the account. The server's log names it: `[Main] Account 7 was
  banned in the database, but encrypted room(s) [12] could not be changed and still list it`.
  Ban the account again from a client to retry. When the ban has an entry in the moderation log,
  the entry names the rooms too.
- SQL has none of the client's guards: it can ban an admin or take the last admin's role.
- **The moderation log does not see it.** Admins read in Server settings → Moderation log what was
  done to accounts and roles (`moderation_log`, migration 25). `make-admin.sql` and
  `set-restricted.sql` write their entry, with "an operator" as who did it, and so do the sign-ups
  with a code from `create-invite.sql` that gives roles; statements of your own do not. To add
  one, insert it in the same transaction, for example for a ban (action 5; the numbers are in
  `common/moderation.odin`):

  ```sql
  BEGIN;
  UPDATE users SET banned_at = now(), ban_reason = 'spam' WHERE nickname = 'mallory';
  INSERT INTO moderation_log (action, target_user_id, target_name, reason)
  	SELECT 5, id, nickname, ban_reason FROM users WHERE nickname = 'mallory';
  COMMIT;
  ```

  The server never deletes entries. They hold names and reasons, no message text; an operator who
  must erase some deletes them with SQL.
- `server_roles.position` is the role's rank (migration 25): smaller is higher, `admin` keeps 0, and
  no two roles may have the same, not even for a moment, so swapping two takes a free number in
  between. A role inserted without a position ranks lowest.
- Changes to rooms, their permissions and members, or the deletion of an account made in SQL
  are not announced. Clients see them when they connect or fetch the list again.
- Deleting an account with SQL also deletes every report about it, open or closed, with the copy
  of the reported message. The reports it filed or closed stay, without its name.
- If the server's listener connection drops, it reconnects and reads every account and role
  again, so nothing is missed. A change it could not read (`[Main] Could not read accounts and
  roles changed in the database (retrying)`) is read again after 1 to 30 seconds until that
  works.

**Messages** are another matter: a running server does not notice when SQL changes them. Use the
helpers in `deploy/sql`, or delete from a client. If you do write a statement of your own that
deletes or edits messages, put it into a file like this one, as the helpers do, and run that with
`psql -f`:

```sql
\set ON_ERROR_STOP on
BEGIN;
SET LOCAL idle_in_transaction_session_timeout = '60s';
LOCK TABLE chat_messages, chat_message_edits, direct_messages, direct_message_edits
  IN SHARE ROW EXCLUSIVE MODE;
-- your statement
COMMIT;
```

- **Commit at once.** From the first message that your transaction changes until it ends, with or
  without the `LOCK TABLE`, nobody on the server can send, edit or delete a message, fetch what
  changed, or add a member to an encrypted room whose history begins at joining. The server does one
  thing after the other in its database, so everything else waits behind the first who tries. After
  `HAYCHAT_DATABASE_STATEMENT_SECONDS` (60) it gives that request up and counts its connection as
  lost, and so on with the next one for as long as your transaction is open. So never type `BEGIN` and an `UPDATE` into an open `psql` to look at the
  result first. Count with a `SELECT` before you begin. The timeout makes PostgreSQL end a
  transaction that was left open after all.
- **Do not leave out the `LOCK TABLE`.** Without it a client that is connected at that moment can
  step over your change for good: fetching what changed never names it again, and the client shows
  the old text until it loads that part of the history once more. (The numbers behind this are in
  [the protocol notes](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/protocol.md#message-sync-protocol-53).)

### Server Identity Key and HAYCHAT_ADMIN_PUBLIC_KEY

On first start the server generates its Ed25519 identity key in
`/var/lib/haychat/storage/server_identity.json` (the `haychat-storage` volume). Every client
pins it on its first connection. If the key changes (the volume is deleted, or the server is
reinstalled without a backup), every tester sees "The server's identity key does not match"
and must choose **Trust the new key**. Keep the key across upgrades, back it up with the
database, and tell testers when you did reset it on purpose. To manage the key outside the
volume, set `HAYCHAT_SERVER_PRIVATE_KEY` and `HAYCHAT_SERVER_PUBLIC_KEY` (hex) in
`server.env`.

`HAYCHAT_ADMIN_PUBLIC_KEY` is a client's hex Ed25519 public key (the `public_key` in its
`config.json`). The server lets only that key claim an account that holds a server role but
no key yet, such as the fixture's `admin`. With `make-admin.sql` your account is
already bound to your key, so you do not need it.

## Server Status

The server has no admin port. Every five minutes, and once when it shuts down, it logs one
`[Status]` line of `key=value` pairs: uptime, connected peers, whether the network and
database services are running or waiting to restart, and the voice counters (rooms,
participants, frames in and out, drops by reason; see [docs/server-configuration.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/server-configuration.md#status-log)).
Read it with:

```sh
sudo journalctl -u haychat-server.service | grep -F '[Status]' | tail -n 1
podman logs haychat-server 2>&1 | grep -F '[Status]' | tail -n 1     # plain podman
```

The quadlet unit has no `HealthCmd`; systemd restarts the server whenever it exits.
`database_connected=false` means the server is up but has lost its database connection.

## Database Outages and the Single Server Rule

**One server per database.** The server holds a PostgreSQL advisory lock for as long as it runs
(#74). A second server started on the same database waits 10 seconds, so a restart that overlaps
the old server's shutdown works, and then exits with status 1 and:

```text
[Startup] another HayChat server is running on the database haychat@127.0.0.1:5432/haychat, or
PostgreSQL has not ended the session of one that stopped (PostgreSQL session 109 from 127.0.0.1
since 2026-12-24 08:37:27+00); a database serves one server at a time, so stop the other one
first, or restart PostgreSQL if there is none
```

Under systemd it then starts again and again until you stop the other server (or this one).
Find that one by its address, or in PostgreSQL:

```sh
podman exec haychat-db psql -U haychat -d haychat -c "SELECT pid, client_addr, backend_start \
	FROM pg_stat_activity WHERE application_name = 'haychat-server'"
```

A server that crashed or was killed leaves no lock behind, unless PostgreSQL cannot end its session
(a process that hangs in the disk): then no other server is running, and restarting PostgreSQL
helps. If its whole host vanished, PostgreSQL gives the lock back after about 30 seconds. `psql`, `pg_dump` and the helpers in `deploy/sql`
take no lock and work beside the running server. Two servers on two databases of one PostgreSQL
are fine. Do not put a transaction-mode pooler (PgBouncer) between the server and PostgreSQL: it
breaks the lock and the change notifications.

**When PostgreSQL goes away** (a crash, a minor version upgrade, a network that drops), the server
stays up (#276). Clients stay connected, and voice goes on; whatever needs the database is
refused with "The server cannot reach its database right now; try again in a moment", and nobody
new gets in until it is back (clients try again by themselves). The server connects again on its
own and logs one line for each end of the outage:

```sh
sudo journalctl -u haychat-server.service | grep -E 'Lost the database|to the database again'
```

You need to do nothing afterwards. A role, a ban or a restriction you changed with SQL in between
reaches connected clients too. At most one request can have been under way when the connection
went; its sender is told to check whether it worked, because the server never runs it twice.

A database host that goes silent without closing the connection is noticed after about 30 seconds;
until then requests wait without an answer. A PostgreSQL that is frozen on a host that still
answers (a paused container, a disk that hangs) is given up after
`HAYCHAT_DATABASE_STATEMENT_SECONDS` (60, #291), with a line that names the kind of request it did
not finish; the server connects again when PostgreSQL goes on. When the line names a
`DatabaseDeleteRoomRequest`, PostgreSQL was probably only busy: raise the setting.

The server gives up, with `[Main] Shutting down: ...` and exit status 1, only when it must not go
on: another server took the lock over and kept it for 60 seconds, or the database at the address
is another one or has another schema version. systemd then starts it again, and the start says
what is wrong or migrates. It does not give up while PostgreSQL cannot end the server's own old
session (a disk that hangs): it logs `[Database] The session this server lost still holds the
server lock (...)` every minute. Restart PostgreSQL then, not the server, which could not start. The details are in [docs/server-configuration.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/server-configuration.md#when-the-database-goes-away).

With the quadlet units, `systemctl restart haychat-db.service` restarts the server as well,
because its unit has `Requires=haychat-db.service`: stopping or restarting the database unit
yourself does the same to the server. A PostgreSQL that crashes and is restarted by its own unit
does not; the server waits for it as above.

## Backups

Back up three things together: the database, the server's storage volume (`haychat-storage`,
the identity key) and its attachments volume (`haychat-attachments`, `HAYCHAT_ATTACHMENT_DIR`,
the uploaded files). The files' names, owners, hashes and messages are rows in the database,
so neither half is complete without the other. Take the database dump first and the
attachments volume right after it:

```sh
podman exec haychat-db pg_dump -U haychat -d haychat -Fc >"haychat-$(date +%F).dump"
podman volume export haychat-storage >"haychat-storage-$(date +%F).tar"
podman volume export haychat-attachments >"haychat-attachments-$(date +%F).tar"
```

In that order the worst case is a file finished between the two commands: it has no row in the
dump, so after a restore the startup scan deletes it, and its message is not in the dump either.
For an exact pair, stop the server (`systemctl stop haychat-server.service` or `podman stop
haychat-server`) for the two commands and start it again after. Finished files are renamed into
`blobs/` only once they are complete, so the archive never holds half a finished file; uploads
in progress (`incoming/*.part`) are dropped on restore.

The storage archive holds the server's private key: store it as privately as the database
dump. The attachments archive holds every file of unencrypted rooms and conversations in the
clear (files of encrypted ones are ciphertext).

The dump also holds every reported message with the key that opens it, so an encrypted message
somebody reported can be read from the dump, and its files with the attachments archive. The
server deletes a report 90 days after it was closed, but not from dumps made before: keep them no
longer than you need them
([Reported Messages](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/rooms-and-accounts.md#reported-messages)).

Leave PostgreSQL's statement logging off, as it is by default (`log_statement`,
`log_min_duration_statement`, `log_min_duration_sample`, `log_transaction_sample_rate`,
`auto_explain`): it writes each statement's parameters into PostgreSQL's own log, and with them
message texts and the keys of reported messages. If you need it for a while, set
`log_parameter_max_length = 0` and `auto_explain.log_parameter_max_length = 0`.
`log_error_verbosity = terse` keeps out the one thing PostgreSQL logs by default, the row that an
error refused.

### Restoring

The order matters: **the database first, then the blob directory**, and the server must not run
with the restored files before their rows are back. At every start the server deletes each file
in the blob directory that is older than an hour and has no row (the startup scan). Two guards
stop it from deleting a backup's files when the order went wrong; each keeps every such file,
deletes nothing and logs a warning with the counts:

- **An empty table:** the `attachments` table has no row at all but the blob directory holds
  files (a fresh database beside the restored attachments volume). The log says
  `[Attachments] Warning: the attachments table is empty but the blob directory holds N files
  older than an hour; kept them all. ...`.
- **Too many orphans:** more than 10% of the files the scan found have no row, and more than 10
  of them (an older dump beside a newer volume). Files whose row says that they were removed do not
  count, and are deleted in any case. The log says `[Attachments] Warning: N of the M
  files older than an hour in the blob directory have no row (more than 10%); kept them all.
  ...`. Up to 10 orphans are always deleted, so a stray file in a small directory still goes.

After either warning, stop the server and restore the pair as below. When the files really
should go (the dump is right and the files are leftovers), start the server **once** with
`HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE=1` (in `/etc/haychat-server/server.env`, or `-e` on `podman
run`): that start deletes them past both guards and logs `[Attachments]
HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE is set: deleting N orphan files of M past the guards`.
Remove the variable right after, because the server reads it at every start and the guards stay
off while it is set. The hourly sweeper is not guarded: it deletes files only with their rows.

1. Import the storage volume before the first start: `podman volume create haychat-storage &&
   podman volume import haychat-storage FILE.tar`. Leave the attachments volume empty for now.
2. Start the pod (`systemctl start haychat-pod.service`, or the `podman run` commands). The
   server creates an empty schema and an empty blob directory, which is harmless.
3. Stop the server, empty the database and load the dump:

   ```sh
   sudo systemctl stop haychat-server.service        # or: podman stop haychat-server
   podman exec haychat-db psql -U haychat -d haychat -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public'
   podman exec -i haychat-db pg_restore -U haychat -d haychat <FILE.dump
   ```

4. With the server still stopped, import the attachments volume: `podman volume import
   haychat-attachments FILE.tar`.
5. Give the message history a new name:

   ```sh
   podman exec -i haychat-db psql -U haychat -d haychat <deploy/sql/new-history-id.sql
   ```

   Clients remember by number what they have fetched, and the restored server gives the numbers
   after the backup a second time. Without this step a client that was away for a while can miss
   new encrypted messages. With it every client fetches its encrypted conversations once more. A
   dump from before protocol 53 does not need it: the helper refuses it, and the server names the
   history when it migrates the dump.

   A failover to a standby is the same case when the standby was behind, by however little: what
   the old primary had stored and the standby had not is gone, and its numbers are given a second
   time. Run the helper after promoting the standby, before the server uses it. Only a standby that
   had everything does not need it: with synchronous replication, or when the old primary was shut
   down cleanly while the standby was connected.
6. Start the server again (`systemctl start haychat-server.service` or `podman start
   haychat-server`).

Stop the server in step 3 and leave it stopped until step 6. The server lock does not keep
`psql` or `pg_restore` out, and a running server would write to the half-restored tables.

Emptying the schema first matters: the server's own `schema_migrations` table must come from
the dump, not from the server that ran before it. A dump from an older server version is
migrated on that start, exactly like an upgrade (see below).

What a mismatched pair does:

- **A row without its file** (the blob directory is older than the dump, or was lost): the
  message still lists the file, but a download fails with "Attachment not found" (clients show
  "Attachment unavailable"). The server is not a backup, so it then marks that file removed: the
  card reads "This file is no longer on the server", and Server settings →
  **Removed files** lists it with the reason "File missing from storage" and no admin. It marks
  nothing while `blobs/` is missing, unreadable or empty, or the file's shard directory
  `blobs/<2 hex>` is missing (a volume that did not mount), and at most 10 files an hour; it
  logs `[Attachments] WARNING: ...` in both cases. A file it did not mark stays listed and is
  tried again on its next download. Restore the blob directory before readers try its files.
- **A file without a row** (the blob directory is newer than the dump): the startup scan deletes
  it once the file is an hour old and logs `[Attachments] Deleted N orphan attachment files`,
  unless a guard above keeps it (an empty table, or more than 10% and more than 10 such files).

The server refuses an attachment directory that is the storage directory or holds the identity
file, so the two volumes cannot be mixed up.

### Attachment Storage and Removing Files

Uploaded files live in the `haychat-attachments` volume (`/var/lib/haychat/attachments`):
`incoming/<blob>.part` while an upload runs and `blobs/<2 hex>/<blob>` once it is finished, mode
0600 in 0700 directories, named only by the server's random blob IDs. The server keeps a free-disk
reserve on that volume (`HAYCHAT_ATTACHMENT_MIN_FREE_BYTES`, 1 GiB) and refuses uploads that
would go below it with "Server storage is full"; giving the volume its own file system keeps a
full disk away from the database and the logs. The limits (25 MiB per file, 1 GiB per account,
512 MiB uploaded per account per hour, no global cap) and every other `HAYCHAT_ATTACHMENT*`
variable are in [docs/server-configuration.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/server-configuration.md#attachments).

The server cleans the volume by itself. Hourly and at every start it deletes the rows and then
the files of uploads that stalled (no data for an hour) or were never sent with a message
(`HAYCHAT_ATTACHMENT_PENDING_HOURS`, 24), of cancelled uploads, and of files whose message is
gone (a deleted room's files, for example), each at least an hour after the upload began. At
every start it also deletes files that have no row, unless the guards in
[Restoring](#restoring) keep them. The `[Status]` line counts both (`attachment_blobs_swept`,
`attachment_orphans`) and the orphans the guards kept (`attachment_orphans_kept`).

Admins see storage use and remove files from the client (Server settings → **Storage**, after
the Admin section, and **Remove attachment…** in a file card's right-click menu; protocol 28),
and since protocol 29 every past removal with its reason (Server settings → **Removed files**).
Without a client, use the SQL helpers:

```sh
podman exec -i haychat-db psql -U haychat -d haychat <deploy/sql/attachment-usage.sql
podman exec -i haychat-db psql -U haychat -d haychat -v owner=alice <deploy/sql/attachment-usage.sql
podman exec -i haychat-db psql -U haychat -d haychat \
	-v blob=0123456789abcdef0123456789abcdef <deploy/sql/remove-attachment.sql
podman exec -i haychat-db psql -U haychat -d haychat \
	-v blob=0123456789abcdef0123456789abcdef -v reason='Reported as spam' \
	<deploy/sql/remove-attachment.sql
```

The image carries them in `/usr/share/haychat/sql/` too. `attachment-usage.sql` prints the
stored bytes (removed files count toward nothing), the top accounts (`-v limit=N`, default 100)
and, with `-v owner=NAME`, that account's files with their blob IDs. **held** counts the files of
deleted messages that a report is open about (below). `remove-attachment.sql`
makes the file a removed tombstone, as an admin's removal does: its message stays and lists it
as removed, nobody can download it, and it frees its owner's quota. It refuses an unknown,
uploading or already removed blob. SQL cannot reach the running server, so the file itself is
deleted by the server's hourly pass (and at its next start), which then sets
`attachments.file_deleted_at`, and connected clients see the
removal on their next history fetch, as with other changes made in the database. The file's card
then reads "Attachment removed", without naming an admin. An admin who
removes a file from the client deletes it at once and tells everyone who may read its message.

Both ways add a row to the removal log, the `attachment_removals` table (migration 16): the
blob, its owner, the admin (empty for `remove-attachment.sql`), the time, the reason, the room
or direct conversation, the message and a plaintext file's name (an encrypted file's name never
reaches the server). `remove-attachment.sql` takes the reason as `-v reason=...`: optional, at
most 500 bytes with no control characters. Admins list the log in the client, where a removal
made in SQL reads "removed by an operator". Rows are kept for ever, or for the days in
`HAYCHAT_ATTACHMENT_REMOVAL_LOG_DAYS`. Only their age ends them: they are not tied to the
`attachments` row, so a row stays after the server deletes a removed file's row, and also after its
room is deleted. An admin's reason also still goes to the server's log
(`[Admin] Attachment ... removed by user ...: REASON`).

**Files kept for a report.** When somebody deletes their own message, or an admin removes a file
from their own, while a
[report](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/rooms-and-accounts.md#reported-messages)
that lists its files is open, they stay in the blob directory for those who handle the report. (A
report of the original lists them, one of an edit does not.) The log says so (`[Reports] Keeping 2
files of deleted message 31 for an open report, for at most 30 days`, or `[Reports] Keeping
attachment BLOB for an open report, …`), and `attachments.held_until` is the latest date. The files
go within the hour when the last open report that lists them is closed in SQL, at once when it is
closed in a client, and in any case 30 days after the delete. The sender is not told: the files
count toward `HAYCHAT_ATTACHMENT_CAPACITY_BYTES`, but not toward the sender's quota. So on a server
at its capacity, or at the free space it keeps (`HAYCHAT_ATTACHMENT_MIN_FREE_BYTES`), deleting a
message may not make room at once. An admin sees **Used** in Server settings → Storage without such
files of their own, but beside it the disk's real free space, so on a quiet server they could
compare the two. `remove-attachment.sql` removes such a file before its time, like any other, and
`attachment-usage.sql -v owner=NAME` shows it as `held until DATE`. A backup made meanwhile has the
file, as it has the report.

Because kept files do not count toward the quota, somebody with a second account can use reports to
store more than it allows: that account reports the messages, and the first deletes them. With the
default size limit each reporting account can keep about 5 GiB that way (50 open reports, 4 files
of 25 MiB each), and each file for at most 30 days. `HAYCHAT_ATTACHMENT_UPLOAD_BYTES_PER_HOUR`
limits how fast, `HAYCHAT_ATTACHMENT_CAPACITY_BYTES` how much there can be altogether (the default
is no limit, only the free space that is kept), and closing the reports deletes the files.

### Damaged Encrypted Room Member Logs

An encrypted room's member list is a signed log (`room_log_entries`). When the stored log no
longer replays (a restore that mixed rows from two backups, or a change made in SQL), the
server refuses every change to that room's members and a ban reports the room as one it could
not change. The server's log then says which version to keep:

```text
[RoomLog] Room 12's member log is damaged: version 5 does not replay (BadSignature); it replays
to version 4 of 6 stored entries, and the room's head is version 6. Truncate it to version 4
(...)
```

The way to repair it is from an admin's client: Server settings → **Member logs** → **Check
member logs** lists every damaged room with the same facts, and **Truncate log to version N…**
deletes everything after version N on the running server and tells the room's members
([protocol 35](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/protocol.md#repairing-a-damaged-member-log-protocol-35)).
Without an admin, use the SQL helper with the version from the log line:

```sh
podman exec -i haychat-db psql -U haychat -d haychat \
	-v room_id=12 -v to_version=4 <deploy/sql/truncate-room-log.sql
sudo systemctl restart haychat-server.service        # or: podman restart haychat-server
```

SQL cannot check the entries' signatures, so give it exactly the version the server reported:
a lower one undoes real member changes, and a higher one leaves the log damaged. It refuses a
room that does not exist or is not encrypted, a version below 1 (a room whose first entry does
not replay can only be deleted), a version whose earlier entries are missing, and a log that
already ends there. In one transaction it deletes the entries after that version, the room's
key envelopes, sealed messages and sealed edits of the later versions (their files are deleted
by the server's hourly sweeper), sets the room's members, log managers and access to what they
were at that version, and sets its head. **Restart the server afterwards**: SQL cannot reach
it, so until then connected clients keep what they had and the room's voice keeps the old
version. Members whose app had verified a later version see "This room's member list was
changed on the server" for the room; the others carry on after restarting their app.

### Deleting Encrypted History From Before Protocol 40

Since protocol 40 (schema migration 22) every key of an encrypted message is locked with a
quantum-resistant key as well as the older kind
([sealed envelope version 2](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/protocol.md#sealed-envelope-version-2-protocol-40)).
Encrypted direct messages and room keys stored before that keep only the older protection, and
nothing can seal them again: someone who copies the database today might open them with a
future quantum computer. If you do not want to keep that history, delete it:

```sh
podman exec -i haychat-db psql -U haychat -d haychat <deploy/sql/delete-v1-history.sql
podman exec -i haychat-db psql -U haychat -d haychat -v confirm=1 <deploy/sql/delete-v1-history.sql
```

The first command changes nothing: it prints what the database holds and what would go. The
second deletes it in one transaction and prints the counts before and after. **It cannot be
undone, and it deletes other people's messages**: tell your users first, and take a
[backup](#backups) if anyone may still want them. It needs a database this release has migrated
(schema version 24).

**Run the second command at a quiet time.** The server may keep running, but it stalls until
the helper is done: it has one database connection, so as soon as one message, edit or upload
waits for the tables the helper has locked, everything after it waits too, including sign-ins
and reading history. Nothing is lost; the server carries on when the helper finishes. The first
command locks nothing.

- **Direct messages** in an old envelope become tombstones, and every edit of them goes.
- **Old room keys** go, and so do the encrypted room messages that no key left on the server
  can open: they become tombstones, without their edits.
- An old encrypted edit of a message that stays goes too, and the message shows its version
  from before that edit.
- **Files** of the deleted messages are removed like those of any deleted message, with a row
  in the removal log (Server settings → **Removed files**, reason "Message deleted", removed by
  an operator). The server's hourly pass deletes the files themselves; it covers the 1000
  removed most recently, so when the helper removed more, restart the server.
- **What people see:** "Removed by the server" where each message was, with its sender and
  time, from the next time their client loads that history. It never says "Message deleted",
  because no author signed the deletion. A client that already shows an edit deleted here keeps
  showing it until it restarts.
- **What stays:** every message sealed since protocol 40 with the edits sealed since then,
  unencrypted messages, and older room messages whose key a member has handed on since in a new
  envelope. The exception is a new edit of an old message: it goes with its message, although it
  was sealed the new way. An envelope handed on may begin in the middle of a member's messages,
  which the server cannot see, so a few older messages may be left that nobody can decrypt.
- **Reported messages** keep their copy: a report of a message deleted here stays, with its text,
  until 90 days after it is closed.
- **What the helper cannot reach:** copies. Backups and dumps made before still hold the
  messages; so do WAL archives, replicas and the disk blocks PostgreSQL has not reused yet
  (`VACUUM FULL direct_messages, direct_message_edits, chat_messages, chat_message_edits,
  room_key_envelopes;` rewrites the tables, and locks them while it runs). Clients keep in
  their own key stores the room keys they already have, which open nothing without the
  messages.

Running it again finds nothing more to delete.

## Upgrades

The server migrates its database at startup. It records every applied migration in the
`schema_migrations` table, applies the missing ones in order inside one transaction, and logs
when each begins and when it is done, for example `[Database] Applied database migration 2 (read
markers) in 41ms`, and at the end the version the schema is at.
A database from v0.1.0-rc1, which has no `schema_migrations` yet, is adopted as version 1
(`[Database] Adopted the existing database schema as migration 1 (baseline)`) with every
account, room, and message kept. A start that changes nothing logs nothing extra. The new server
takes the server lock first ([above](#database-outages-and-the-single-server-rule)), so it never
migrates a database that the old one still serves: it waits up to 10 seconds for it to stop.

The server never drops tables on its own. It refuses to start, prints a `[Startup]` line, and
exits with status 1, leaving the database exactly as it was, when:

- the database records a newer schema version than the server knows ("database schema version
  N is newer than this server supports (M)"), which means a downgrade;
- the HayChat tables have no recorded version and do not match the v0.1.0-rc1 schema;
- a migration fails, or the migrated schema fails the server's checks.

Migration 31 (protocol 53, change numbers for messages) writes every stored message once. Expect
about half a minute for each million messages on an SSD, and plan for a few minutes; nobody can
sign in meanwhile. The message tables take up to twice their space afterwards until PostgreSQL's
own cleaning (autovacuum) has made the old copies free for new messages, so have that much disk
space free: `SELECT pg_size_pretty(pg_total_relation_size('chat_messages') +
pg_total_relation_size('direct_messages'))` says how much they take now.

1. Read the release notes: they say whether the schema or the protocol version changed. A
   protocol change means every tester must update the client too; older clients show "This
   client and the server speak different protocol versions".
2. Take a backup (above). Migrations only add to the schema, but the backup is the only way
   back to the older server version.
3. Change the image tag and restart:

   ```sh
   sudoedit /etc/containers/systemd/haychat-server.container   # Image=...:v0.2.0
   sudo systemctl daemon-reload
   sudo systemctl restart haychat-server.service
   ```

   With plain podman: `podman pull` the new tag, `podman rm -f haychat-server`, and run it
   again with the same volumes.

4. Watch the log for the migration lines and `=== Server Running ===`. Keep the
   `haychat-storage` volume: it holds the identity key that every client has pinned.

   A migration of a large database can take minutes. Nothing ends it: the server has no limit for
   it, and `TimeoutStartSec=` in `haychat-server.container` does not count it, because systemd
   takes the service as started once its container runs. So `systemctl status` says "active" while
   the server still migrates, and only the log tells. Clients cannot connect until it is done. If
   you stop the server meanwhile, PostgreSQL undoes the migrations and the next start begins again
   ([How Long an Update
   Takes](../docs/server-configuration.md#how-long-an-update-takes)). Should you add a health
   check of your own, give it no action that restarts the container.

### Upgrading From a Server With the Web Admin

Servers before this change ran an HTTP web admin on `127.0.0.1:8080`, which needed io_uring
and therefore a custom seccomp profile and SELinux turned off. It is gone; the `[Status]` log
line replaces `/status`. When you upgrade from such a server:

- Install the new `haychat-server.container`, or remove `SeccompProfile=`,
  `SecurityLabelDisable=`, and the `HealthCmd=`/`HealthInterval=`/`HealthStartPeriod=` lines
  from your copy, then `systemctl daemon-reload`. With plain podman, drop
  `--security-opt label=disable` and `--security-opt seccomp=...`.
- Delete `seccomp-io-uring.json` from the config directory.
- `HAYCHAT_WEB_ADMIN_PORT` and `HAYCHAT_WEB_ADMIN_TOKEN` are ignored; remove them from
  `server.env`. The old `storage/web_admin_token` file is no longer read and can be deleted.

### Downgrading

An older server refuses a database that a newer one migrated. To go back, stop the server,
restore the backup taken before the upgrade as in [Backups](#backups) (empty the schema, then
`pg_restore`), set the older image tag, and start it. Messages sent since the upgrade are lost
with that restore, so downgrade only to recover from a broken release.

### Resetting a Throwaway Database

A test server whose data does not matter can start over instead. This deletes every account,
room, and message; the server recreates the schema and `#general` on its next start. Stop the
server first, then either empty the schema:

```sh
podman exec haychat-db psql -U haychat -d haychat -c 'DROP SCHEMA public CASCADE; CREATE SCHEMA public'
```

or remove the database volume (`podman rm -f haychat-db && podman volume rm haychat-pgdata`,
then start the pod again). Keep `haychat-storage` so clients still recognise the server's
identity key; repeat [First-Time Setup](#first-time-setup) for the admin role. In the dev
environment, `./dev.sh reset` does this.

## Running the Server Binary Without Containers

Each release also attaches `haychat-server-VERSION-linux-x86_64.tar.gz`: the server binary,
`env.example`, this guide as `DEPLOY.md`, the SQL helpers, `LICENSE`,
`THIRD_PARTY_NOTICES.txt`, and `licenses/`. It is built on Fedora 44 and needs glibc 2.34 or
newer, `libpq.so.5`, and `libenet.so.7` (Fedora `libpq enet`, Debian and
Ubuntu `libpq5 libenet7`), plus a PostgreSQL it can reach through `HAYCHAT_DATABASE_*`. Run it
from a directory it can write to (relative paths resolve against the working directory) and
stop it with SIGINT.

## Release Builds

`.forgejo/workflows/release.yml` runs on a pushed tag `v*` and on demand (Actions, "Release",
Run workflow). To cut a release:

```sh
git tag -a v0.1.0 -m "HayChat v0.1.0"
git push origin v0.1.0
```

| Job        | What it does                                                                                                                                                                               |
| ---------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `archives` | In the dev image CI uses (`./dev.sh shell`), runs `deploy/release-artifacts.sh VERSION dist --windows` and keeps `dist/` as a workflow artifact          |
| `image`    | On a tag (or a manual run with `push_image`): builds `deploy/Containerfile` with podman and pushes `git.spyingwind.com/quonic/haychat/server:TAG` and `:latest` (`:edge` for manual runs) |
| `release`  | On a tag: creates a pre-release named after the tag (or reuses it on a re-run) and uploads the archives and `SHA256SUMS` through the Forgejo API                                           |

Release assets:

| Asset                                    | Contents                                                                                                                                                                                                                |
| ---------------------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `haychat-server-TAG-linux-x86_64.tar.gz` | Server binary, SQL helpers, `DEPLOY.md`, `env.example`, `LICENSE`, `THIRD_PARTY_NOTICES.txt`, `licenses/` (Odin, compiler-rt, pg)                                                                                       |
| `haychat-client-TAG-linux-x86_64.tar.gz` | `haychat-client`, `haychat-picture-decoder` (#142), `libhaychat-webrtc-apm.so` (#171), `libhaychat-video.so` (#206), `README.txt`, `LICENSE.txt`, `THIRD_PARTY_NOTICES.txt`, `licenses/` (Odin, compiler-rt, ENet, Inter, Twemoji, WebRTC, libvpx, libyuv) |
| `haychat-client-TAG-windows-x86_64.zip`  | `haychat-client.exe`, `haychat-picture-decoder.exe` (#142), `haychat-link-opener.exe` (#311), `SDL3.dll`, `SDL3_ttf.dll`, `libopus-0.dll`, `rnnoise.dll`, `haychat-webrtc-apm.dll`, `haychat-video.dll`, `README.txt`, `LICENSE.txt`, `THIRD_PARTY_NOTICES.txt`, `licenses/` (the Linux set plus SDL3, SDL3_ttf, FreeType, HarfBuzz, PlutoSVG, PlutoVG, Opus, RNNoise, WebRTC's third-party code, Abseil, x86inc, MinGW-w64, libwebp) |
| `SHA256SUMS`                             | Checksums of the three archives                                                                                                                                                                                         |

**Licences.** [THIRD_PARTY_NOTICES.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/THIRD_PARTY_NOTICES.md)
says what each artifact contains and what each licence requires; the Windows `README.txt`
carries the FreeType credit, and both client READMEs those of Twemoji and the word list. The per-artifact
file lists are the `*_LICENCES` tables in `deploy/release-artifacts.sh`; the image build
stages the server list with `deploy/release-artifacts.sh --stage-licences server`. Every
build first runs `--check-licences`, which `./check.sh` also runs: it fails when a licence
file is missing, empty or a Git LFS pointer in the pinned toolchain, or when
`SDL3_ttf.dll` changes, because the FreeType credit year depends on the FreeType inside it
(2.13.2, 2023). After an Odin pin bump, re-check the notices as `THIRD_PARTY_NOTICES.md`
describes.

**Token.** The jobs authenticate with the repository secret `RELEASE_TOKEN` when it exists,
otherwise with the automatic job token. Create `RELEASE_TOKEN` (Settings, Actions, Secrets)
from a personal access token of the repository owner with the scopes `write:package` and
`write:repository`: depending on the Forgejo version, the automatic token may not be allowed
to push to the container registry.

**Building images on the runner.** The `image` job runs rootless podman on an ephemeral OrcJo
virtual machine (see [docs/development.md](https://git.spyingwind.com/quonic/haychat/src/branch/main/docs/development.md#continuous-integration)).
The push works with `RELEASE_TOKEN` but fails with the automatic job token
("authentication required" on the first blob upload). If the image job fails, the release is
still published with the archives (including the server binary) and its notes say the image
was not pushed. Fix the cause (usually the missing secret), re-run the failed job from the
run's page, and the release job re-runs after it: it reuses the release, replaces the
archives, and rewrites the notes. Without a working image job, build the image on the
server host with `podman build -f deploy/Containerfile .` instead.

**The Linux client** is linked against the system SDL3, SDL3_ttf, and ENet rather than
bundling them: the Fedora 44 builds of SDL3_ttf pull in FreeType, HarfBuzz, PlutoSVG, and
GLib, and copying that chain onto other distributions is fragile. It loads the system
libopus (`libopus.so.0`) at runtime for voice and starts without it. Its `README.txt` tells
testers which packages to install (Fedora `SDL3 SDL3_ttf enet opus`, Ubuntu 25.04+ and
Debian 13+ `libsdl3-0 libsdl3-ttf0 libenet7 libopus0`). The binary needs glibc 2.34 or newer.
Echo cancellation (#171) ships as HayChat's small wrapper `libhaychat-webrtc-apm.so` next to the
binary, built by `deploy/build-linux-webrtc-apm.sh` against the build host's
`webrtc-audio-processing-devel` (2.x); at runtime it needs the distribution's
`libwebrtc-audio-processing-2.so.1` (Fedora and Arch `webrtc-audio-processing`; Debian 13 and
Ubuntu have only 1.3), and without it the client runs without echo cancellation.
Video (#206) ships the same way as `libhaychat-video.so`, built by `deploy/build-linux-video.sh`
against the build host's `libvpx-devel` and `libyuv-devel`; at runtime it needs the
distribution's `libvpx.so.9` and `libyuv.so.0` (Fedora and Arch `libvpx libyuv`, Debian 13 and
Ubuntu 25.04+ `libvpx9 libyuv0`), and without them the client runs without video.
`haychat-picture-decoder` (#142) is a second program that the client starts for each picture,
built from `picture-decoder/`; at runtime it needs the distribution's `libwebp.so.7` for WebP
only.

**The Windows client is cross-compiled on Linux.** The pinned Odin refuses a Windows target
without `-windows-sdk-root:PATH` and links it with `lld-link`, which needs the MSVC CRT and
Windows SDK import libraries. `deploy/release-artifacts.sh` downloads them with
[xwin](https://github.com/Jake-Shadle/xwin) (pinned version and checksum, about 1 GB of
downloads, splatted into `winsysroot` layout) and builds with
`odin build client -target:windows_amd64 -linker:lld -windows-sdk-root:...`. The workflow sets
`HAYCHAT_ACCEPT_MSVC_LICENSE=1`, which accepts Microsoft's licence terms for those libraries on
the maintainer's behalf; remove `--windows` from the `archives` job if you do not want that.
The xwin download is `deploy/windows-sdk-root.sh`, which `./build.sh windows` uses too.
`SDL3.dll`, `SDL3.lib`, the SDL3_ttf files, `vendor/sdl3/mixer/libopus-0.dll` and
`vendor/ENet/lib/enet64.lib` come from the Odin release's Windows archive, which
`dev/bootstrap-odin.sh --windows` adds to the Odin root (the job does). The zip ships `SDL3.dll` and
`SDL3_ttf.dll` with their licences (zlib; SDL3.dll also contains HIDAPI, yuv2rgb, and fdlibm
code, and SDL3_ttf.dll FreeType, HarfBuzz, PlutoSVG, and PlutoVG, whose licences and notices
are included, and its `README.txt` carries the FreeType credit), and `libopus-0.dll` (the copy Odin ships for SDL3_mixer, which the client loads at
runtime for voice) with its BSD licence as `licenses/opus-LICENSE.txt`. It also builds
`rnnoise.dll` (`deploy/build-windows-rnnoise.sh`) and `haychat-webrtc-apm.dll`
(`deploy/build-windows-webrtc-apm.sh`: webrtc-audio-processing 2.1 and abseil 20240722.0 from
their pinned, checksummed source releases with Meson, clang-cl and lld-link against the same
sysroot, linked statically with HayChat's wrapper, static CRT, `/Brepro`; about 1 MB, importing
only `KERNEL32.dll` and `WINMM.dll`, and about 3.5 CPU-minutes to build), and
`haychat-video.dll` (`deploy/build-windows-video.sh`: libvpx 1.17.0 with its nasm assembly and
the libyuv commit Fedora 44 packages, pinned by SHA-256, built and linked statically with
HayChat's wrapper by the dev image's MinGW-w64 UCRT toolchain rather than clang-cl, because
libvpx's own configure supports that target and it needs no Windows SDK; reproducible
(`--no-insert-timestamp`, `--disable-auto-image-base`, `-ffile-prefix-map`), about 2 MB,
importing only `KERNEL32.dll` and the Universal CRT's `api-ms-win-crt-*` sets, and about 15
seconds to build). `haychat-picture-decoder.exe` (`deploy/build-windows-picture-decoder.sh`)
contains the decoding half of libwebp 1.6.0 from its pinned, checksummed source release
(`deploy/build-windows-webp.sh`: clang-cl, static CRT, `/Brepro`, a few seconds). The script fails
when the program imports anything but `KERNEL32.dll` and `ntdll.dll`, because in its lock-down
Windows would not start it (`bcrypt.dll`, which Odin's library brings, is loaded on demand, which
never happens). CI does not run it: before a release run `dev/windows-picture-check.sh`
([docs/windows-vm.md](../docs/windows-vm.md#pictures)) and, for the client itself,
`dev/windows-client-check.sh` ([docs/windows-vm.md](../docs/windows-vm.md#the-clients-tests)). The cross-built
client was tested on Windows Server 2025 in a virtual machine
([docs/windows-vm.md](../docs/windows-vm.md)), window, voice and screen sharing included; the
results are with the checklists in [docs/voice-manual-test.md](../docs/voice-manual-test.md) and
[docs/video-manual-test.md](../docs/video-manual-test.md). Never run it under Wine on a machine with
sound: Wine reaches the real devices.

To reproduce a release build locally (the archives land in `dist/`, which `.gitignore`
excludes):

```sh
./dev.sh shell
HAYCHAT_ACCEPT_MSVC_LICENSE=1 HAYCHAT_XWIN_CACHE=/src/.cache/xwin \
	deploy/release-artifacts.sh v0.0.0-local dist --windows
```

Leave out `--windows` (and the variables) for the server and Linux client only.

### Building the Windows Client on Windows

`build.ps1` builds the client on Windows with the pinned Odin release, the Visual Studio C++
build tools and the Windows SDK; see [docs/building.md](../docs/building.md#windows). Its
`rnnoise.dll`, `haychat-webrtc-apm.dll` and `haychat-video.dll` come from the HayChat release
pinned in `dev/toolchain.env`, not from source, so changes to the wrappers since that release are
missing in them. Its picture decoder has no libwebp, and `build\windows\` holds no licences. To
ship such a build, add everything the release zip carries besides the binaries: `LICENSE`,
`THIRD_PARTY_NOTICES.md`, `deploy/client-README-windows.txt` (it holds the FreeType credit), and
the licence files that `WINDOWS_CLIENT_LICENCES` in `deploy/release-artifacts.sh` lists, from
the repository and `odin\`.
