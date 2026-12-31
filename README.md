# HayChat

![HayChat Logo](assets/icon.png)

HayChat is a self-hosted alternative to Discord: text rooms, direct messages and voice rooms on
a server you run yourself, with a lightweight native client for Windows and Linux.

> [!IMPORTANT]
> HayChat is in early development and not yet ready for production use. The project is
> open-source and welcomes contributions from the community.

## Features

- **Text rooms** with persistent, paged history, shared by every account on the server.
- **Direct messages** between any two accounts on a server, with online presence.
- **Voice rooms** with Opus audio, voice activity or push-to-talk (also while another window has
  focus), per-user volume and mute, and automatic re-join after a reconnect.
- **Unread counts** kept by the server, so they follow you to every device.
- **Several servers** in one client, each with its own display name and settings, which a
  [settings file](docs/user-guide.md#exporting-and-importing-settings) carries to another computer.
- **Administration from the client:** create, edit and delete rooms (text, voice, or both),
  grant the admin role, rename, kick, ban and unban accounts, stop someone's video, and give roles
  with delegated permissions (room management, invite codes, approving sign-ups) and per-room
  permissions.
- **Open or invite-only sign-up:** anyone may join, or only with an invite code (optionally
  approved by a person), with invite links, codes that give roles or a single room, and
  accounts restricted to that room.
- **Encrypted transport:** Ed25519 identities, a hybrid X25519 + ML-KEM-768 (post-quantum) key
  exchange and XChaCha20-Poly1305, with the server's key pinned on first connect. No passwords:
  your identity key is your account, and Settings → Keys
  [backs it up](docs/user-guide.md#backing-up-your-keys) in a file sealed with a passphrase.
- **End-to-end encryption:** direct messages (once both people have signed in with a client that
  supports it), and rooms created as encrypted: their messages, files, voice and video. The
  server cannot read them, but it sees who writes to whom and when. It can read every other
  room (see [docs/protocol.md](docs/protocol.md)).
- **Small footprint:** written in [Odin](https://odin-lang.org/), with its own immediate-mode UI
  on SDL3, a single-process server, and PostgreSQL for storage.

Windows and Linux are supported; macOS is planned.

### Why HayChat

- **Your server, your data:** open-source and self-hosted, with no data collection.
- **Lightweight:** a native client and server instead of a browser engine.
- **Open development:** extensible, and built in the open with community contributions.

## Getting Started

- **Testing HayChat?** Read the [tester guide](docs/tester-guide.md): download the client,
  connect, and report problems.
- **Building from source?** Run `./build.sh` on Linux or `build.ps1` on Windows: they download
  the Odin release the project uses and build into `build/`. See
  [docs/building.md](docs/building.md).
- **Running a server?** Follow [deploy/README.md](deploy/README.md) to run the server image with
  PostgreSQL under podman, then [give yourself the admin
  role](deploy/README.md#first-time-setup).
- **Developing?** Install [podman](https://podman.io/) and run:

  ```sh
  ./dev.sh ci              # build the toolchain image and run every check
  ./dev.sh up              # start PostgreSQL and a dev server
  ./dev.sh client alice    # open a client window as "alice"
  ```

  [docs/development.md](docs/development.md) explains the dev environment, and
  [CONTRIBUTING.md](CONTRIBUTING.md) how to contribute.

## Documentation

| Document | Contents |
| --- | --- |
| [User guide](docs/user-guide.md) | Every screen and control of the client |
| [Client configuration](docs/client-configuration.md) | `config.json` location and keys |
| [Deployment](deploy/README.md) | Server image, quadlet units, setup, backups, upgrades, releases |
| [Server configuration](docs/server-configuration.md) | Environment variables, migrations, status log |
| [Rooms and accounts](docs/rooms-and-accounts.md) | Server rules for accounts, sign-up, roles, rooms, admins, direct messages, unread counts |
| [Voice on Linux](docs/voice-linux-audio.md) | Echo cancellation and noise suppression through PipeWire |
| [Building from source](docs/building.md) | `./build.sh` and `build.ps1`: the pinned Odin, dependencies, running what you built |
| [Development](docs/development.md) | `./dev.sh`, checks, the dev pod, dependencies, CI |
| [Protocol](docs/protocol.md) | Transport encryption and protocol versions |

The full index, including the testing harness, voice tests, and design plans, is in
[docs/README.md](docs/README.md).

## License

HayChat is licensed under the AGPLv3 License. See the [LICENSE](LICENSE) file for more
information.

If you distribute modified versions of the software, you must also distribute the source code
under the same license. Using HayChat in a commercial product requires complying with the AGPLv3,
which may require releasing your own source code under the same license. Always make sure you
have the right to use and distribute any code you contribute under the AGPLv3.

**Modding.** If you sell a mod publicly, it must be dynamically linked: your mod can interact
with HayChat, but it cannot include the HayChat codebase. It should be a separate module that
communicates with HayChat through defined interfaces or APIs, so the core HayChat code remains
open while still allowing creative modifications and extensions.

**Third-party credits.** Release builds contain third-party code, libraries and fonts (the Odin
core library, `pg`, ENet, SDL3, SDL3_ttf, libopus, Inter and Twemoji).
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) lists what each release artifact contains, with
each licence, copyright line, and required credit; every archive ships it as
`THIRD_PARTY_NOTICES.txt` beside a `licenses/` folder.

## Contributing

Contributions are welcome! Read [CONTRIBUTING.md](CONTRIBUTING.md) before opening a pull request.
Report security bugs privately, as [SECURITY.md](SECURITY.md) says, not in a public issue.
