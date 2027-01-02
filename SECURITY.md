# Security

This page says how to report a security bug in HayChat, what counts as one, and what HayChat
does and does not protect.

## Reporting a Security Bug

Do not open a public issue or pull request for a security bug. Report it in one of these ways:

- **Email** <security@spyingwind.com>. It goes straight to the maintainer. Email is not
  encrypted: if the details are sensitive, say only what kind of bug it is, or use GitHub.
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

Never send a private key or other people's messages: no `config.json`, no `account.dat`, no
`server_identity.json`, no backup and no database dump. Take passwords and invite codes out of
logs first. Test on your own server and with your own accounts, not on a server other people
use.

HayChat has one maintainer and no bug bounty. You get an answer as soon as the maintainer has
read your report; if you hear nothing within a week, write again. Please keep the bug to
yourself until a fix is out.

If you are not sure whether something is a security bug, report it as one.

## What Happens After a Report

Fixes go to the `main` branch and into the next release. HayChat has no stable release yet, so
older release candidates get no fixes: update to the newest one.

When a release with the fix is out, the bug is published as a
[security advisory on GitHub](https://github.com/quonic/haychat/security/advisories) and named
in the release notes on Forgejo. The advisory says which versions have the bug and what users
and server operators should do, and it credits you if you want.

## What HayChat Protects

| | Who can read it |
| --- | --- |
| Encrypted rooms (🔒): messages, files, voice and video | The room's members. Not the server or its operator |
| Encrypted direct messages (🔒) and their files | The two people. Not the server or its operator |
| All other rooms, and direct messages marked **Unencrypted** | Whoever the server lets read them, and the server's operator |
| Who signs in, and what a client and the server send each other from then on | Nobody on the network in between |

Every text message, every edit and every delete by its author is signed with the sender's key,
also where it is not encrypted. So the server cannot write or change a message as another
account.

The end-to-end encryption uses well-known algorithms, but HayChat puts them together itself, and
**nobody outside the project has reviewed it yet**
([#83](https://git.spyingwind.com/quonic/haychat/issues/83)). Reports about it are especially
welcome, about the design as well as the code. [docs/protocol.md](docs/protocol.md) describes
how it works, and [docs/plan/e2ee-design.md](docs/plan/e2ee-design.md) the reasons.

### Known Limits

These are known, so they are not new findings by themselves. A way to do more than what is
described here is one.

- **The server sees who talks to whom.** It also sees when, in which room, roughly how long the
  messages are, how many files and how big, who is online, who is in voice and when they speak,
  network addresses, and all display names, room names and room descriptions.
- **The server can withhold and remove.** It can drop, delay or delete messages, remove members
  from a room, delete a room and refuse service. By itself it cannot add a reader to an
  encrypted room: every addition needs the signature of someone the room lets add members.
- **Names, times and order come from the server.** It can rename an account, give an account a
  name someone else had, and change when and in what order messages appear.
- **Voice and video are not signed.** In a room that is not encrypted the server can change
  them. In an encrypted room, a member who works together with the server can speak or show video
  as another member, and the server can play back a recording that is less than an hour old.
- **First contact with a person.** The first time a client sees someone's key it trusts the
  server's word. Comparing the safety number (**Verify encryption…**) rules out a swapped key; a
  key that changes later is shown as a warning.
- **First connection to a server.** The client trusts the key the server shows the first time, and
  tells whoever answers who it is. Someone on the network at that moment can pose as the server and
  so learns the display name and the public key, which is the same on every server. An invite link
  carries the server's key and rules this out. The client keeps the key with the server's first
  answer to a sign-in, also when that is a refusal. If the key changes later, the client refuses to
  connect and says nothing about itself.
- **That somebody signs in is visible on the network.** Someone in between sees a client connect to
  this server, from which address and when, the server's public key and the protocol version, and
  from the packets that follow whether it got in. They do not see who it is, what the server answers
  or why it refuses. After the sign-in, the sizes and times of the packets can show when somebody
  writes, sends a file or speaks. Versions before protocol 56 also show the display name and the
  public key of whoever signs in.
- **Removal reaches each client separately.** A removed member can still read what someone's
  client sends before that client has heard of the removal, and the server can delay that.
- **Files carry what is stored in them.** The client removes the location and camera details
  from PNG, JPEG, GIF and WebP pictures before it sends them, unless the user turned that off or
  chose to send a picture as it is. Of a colour profile the numbers stay, without names or dates.
  Those of a screen or camera that somebody measured are like no other's, so its pictures can be
  recognized as coming from one device. Those of a standard profile, and the order and lengths of
  its entries, tell which kind of program or device wrote it. All other files, such as HEIC
  photos, videos and documents, go out with everything in them, and so do file names.
- **A stolen `config.json` opens everything.** Whoever has it can sign in as that person and
  read every encrypted message that person can read, old and new
  ([#85](https://git.spyingwind.com/quonic/haychat/issues/85)). In an account with a
  passphrase, removing that computer on another one ends the signing in and the new messages, and
  whoever has the file cannot add a computer of their own. They can try passphrases on the
  `account.dat` beside it. That holds only when HayChat has signed in on that computer since the
  passphrase was set: until then the file still has the account's key, and so have older copies of
  it, such as a backup of the disk. With the key, as without a passphrase, the account is theirs for
  good. If they set a passphrase, your other computers ask you before they take it. Until you say
  that it was you, you can still remove the other computer there, but it can be added again. So that
  only gives you time to [make a new account](docs/user-guide.md#making-a-new-account).
- **Not everything on your computer is encrypted.** The messages that HayChat keeps there are, but
  the key to them, `storage.key`, is in the same folder. The names of the encrypted rooms and of the
  people you wrote with there are not, and neither is whom you verified. Whoever can read HayChat's
  folder can read all of it.
- **Members can let others in.** The people who may add members to an encrypted room can add
  whomever they like. Every addition shows in the room. If they remove one of their own computers and
  say that it was lost, they can have the server take out whom that computer had let in within 90 days
  before. Nobody can check whether it was lost.
- **A stolen computer can have let somebody in.** Until its owner removes it, it can do in a room what
  its owner can. After that a grey line below the addition says so to every member, but the person
  reads along until somebody takes them out. An owner who says that the computer was lost is asked about
  everybody whom it let in, and their other computers write nothing in the room until that is settled.
- **What was on a stolen computer stays readable.** Nothing can be deleted there from another computer.
  **Delete everything on this computer**, which HayChat offers on a computer that was removed, deletes
  files. It does not erase the disk, on which parts of them can remain.
- **Reporting a message hands it over.** When a reader reports an encrypted message, the server
  and the people who handle reports can read that message and its files from then on. No other
  message is opened by it, and the client says so first.
- **Only the encryption is made to resist quantum computers.** Identities and signatures are
  not ([#255](https://git.spyingwind.com/quonic/haychat/issues/255)), and neither are encrypted
  messages stored before that was added.

More detail is in [docs/protocol.md](docs/protocol.md), in section 1.2 of
[the encryption design](docs/plan/e2ee-design.md), and under
[Known Limitations](docs/rooms-and-accounts.md#known-limitations).

## In Scope

Bugs in what this repository contains: the client, the server, the scripts and files in
`deploy/`, `dev/` and at the top level, the release archives and the server image made from
them, and the documentation. For example:

- **Encryption.** The server, its operator or someone on the network reading, changing or
  forging something that this page says they cannot. Someone getting the keys of a room without
  being in its signed member list, or still getting them from a client that has seen their
  removal. A client that sends without encryption, or accepts a changed key, without saying so.
- **The client.** Anything another user, a server or an invite link can send that crashes the
  client, runs code, writes or reads a file the user did not choose, turns on a microphone, camera
  or screen share, or shows a message as coming from another account. The server is not trusted
  here.
- **The server.** Doing something without the role or permission for it. Reading a room, its
  history or a file without being allowed to. Signing in as someone else. Getting an account
  without a valid invite code or approval where one is needed. Getting around a ban on the same
  account. SQL injection. A few packets that crash the server or use up its memory, also before
  sign-in.
- **Secrets.** A private key, invite code or database password that shows up in a log, an error
  message or a file others can read.
- **Installing and building.** A server set up as [deploy/README.md](deploy/README.md) says that
  is not safe. A file that a build script downloads without comparing it with a pinned
  checksum. (Container images are taken by their tag, and distribution packages by the
  distribution's signatures; that is known.)

## Out of Scope

- **What the operator and admins may do.** Whoever runs the server controls its database, its
  settings and its accounts. Admins can kick, ban, rename, stop someone's video, and remove messages
  and files.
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
