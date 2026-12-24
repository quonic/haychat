# Security

This page says how to report a security bug in HayChat, what counts as one, and what HayChat
does and does not protect.

## Reporting a Security Bug

Do not open a public issue or pull request for a security bug. Report it in one of these ways:

- **Email** <security@spyingwind.com>. It goes straight to the maintainer.
- **GitHub:** [report a vulnerability](https://github.com/quonic/haychat/security/advisories/new)
  (needs a GitHub account). Only you and the maintainer can read the report.

The GitHub repository is a copy of <https://git.spyingwind.com/quonic/haychat>, where the work
happens. Security reports are the only thing to send through GitHub: ordinary issues and pull
requests belong on Forgejo.

Please include:

- the version you run: the release name you downloaded, or the commit you built from;
- whether it is the client (Windows or Linux) or the server, and how the server was installed;
- the steps that show the bug, and what someone could do with it;
- the log lines that matter, and a proof of concept if you have one.

Never send a private key, yours or anyone else's: no `config.json`, no `server_identity.json`
and no database dump. Test on your own server and with your own accounts, not on a server other
people use.

HayChat has one maintainer and no bug bounty. You get an answer as soon as the maintainer has
read your report. Please keep the bug to yourself until a fix is out.

If you are not sure whether something is a security bug, report it as one.

## What Happens After a Report

Fixes go to the `main` branch and into the next release. HayChat has no stable release yet, so
older release candidates get no fixes: update to the newest one.

When a release with the fix is out, the bug is published as a
[security advisory on GitHub](https://github.com/quonic/haychat/security/advisories), which says
which versions have it and what users and server operators should do. If you want it, the
advisory names you.

## What HayChat Protects

| | Who can read it |
| --- | --- |
| Encrypted rooms (🔒): messages, files, voice and video | The room's members. Not the server or its operator |
| Encrypted direct messages (🔒) and their files | The two people. Not the server or its operator |
| All other rooms, and direct messages marked **Unencrypted** | Whoever the server lets read them, and the server's operator |
| Everything between a client and the server | Nobody on the network in between |

Every message is signed by its sender, also where it is not encrypted, so the server cannot
write or change a message in someone's name.

The end-to-end encryption uses well-known algorithms, but HayChat puts them together itself, and
**nobody outside the project has reviewed it yet**
([#83](https://git.spyingwind.com/quonic/haychat/issues/83)). Reports about it are especially
welcome, about the design as well as the code. [docs/protocol.md](docs/protocol.md) describes
how it works, and [docs/plan/e2ee-design.md](docs/plan/e2ee-design.md) the reasons.

### Known Limits

These are known, so they are not new findings by themselves. A way to do more than what is
described here is one.

- **The server sees who talks to whom.** It also sees when, in which room, roughly how long the
  messages are, who is online, and all display names, room names and room descriptions.
- **The server can withhold.** It can drop, delay or delete messages and refuse service.
- **First contact.** The first time a client sees someone's key it trusts the server's word.
  Comparing the safety number (**Verify encryption…**) rules out a swapped key; a key that
  changes later is shown as a warning.
- **A stolen `config.json` opens everything.** Whoever has it can sign in as that person and
  read every encrypted message sent to them, old and new
  ([#85](https://git.spyingwind.com/quonic/haychat/issues/85)).
- **Members can let others in.** The people who may add members to an encrypted room can add
  whomever they like. Every addition shows in the room.
- **Signatures are not quantum-resistant.** The encryption is (since protocols 38 and 40), but
  identities and signatures are Ed25519 only.
- The rest is under
  [Known Limitations](docs/rooms-and-accounts.md#known-limitations) in the documentation.

## In Scope

Bugs in what this repository contains: the client, the server, the scripts and files in
`deploy/`, `dev/` and at the top level, the release archives and the server image made from
them, and the documentation. For example:

- **Encryption.** The server, its operator or someone on the network reading, changing or
  forging something the table above says they cannot. Someone getting the keys of a room without
  being in its signed member list, or keeping access to new messages after being removed. A
  client that sends without encryption, or accepts a changed key, without saying so.
- **The client.** Anything another user, a server or an invite link can send that crashes the
  client, runs code, writes or reads a file the user did not choose, turns on a microphone, camera
  or screen share, or shows a message under the wrong name. The server is not trusted here.
- **The server.** Doing something without the role or permission for it. Reading a room, its
  history or a file without being allowed to. Signing in as someone else. Getting an account
  without a valid invite code or approval where one is needed. Getting around a ban on the same
  account. SQL injection. A few packets that crash the server or use up its memory, also before
  sign-in.
- **Secrets.** A private key, invite code or database password that shows up in a log, an error
  message or a file others can read.
- **Installing and building.** A server set up as [deploy/README.md](deploy/README.md) says that
  is not safe. A download in a build that is not checked against its checksum.

## Out of Scope

- **What the operator and admins may do.** Whoever runs the server controls its database, its
  settings and its accounts. Admins can kick, ban, rename, and remove messages and files.
  Reading or forging encrypted content is not among those things and stays in scope.
- **A computer that is already taken over.** Malware, or another person using the same account on
  the computer. The same goes for root on the server's host, except for encrypted content.
- **What members do with what they can read:** screenshots, recordings, forwarded messages.
- **Floods.** Filling the server's connection with traffic. A small amount of traffic that stops
  the server is in scope.
- **Coming back with a new account** on a server whose registration is Open. Bans are per
  account; choose **Invite only** or **Invite + approval** to stop that.
- **Other projects' bugs,** such as those in the Odin compiler and its libraries, SDL, ENet,
  PostgreSQL, libopus, libvpx or podman. Report those to their projects. It is HayChat's bug when
  HayChat uses one of them in an unsafe way, or ships or pins a version with a known bug that
  can be used against HayChat.
- **Setups the documentation warns against,** and changes you made to the code.
- **Reports with nothing to show:** a scanner's output, or a library that could be newer, without
  a way to use it against HayChat. Those are welcome as ordinary
  [issues](https://git.spyingwind.com/quonic/haychat/issues).
