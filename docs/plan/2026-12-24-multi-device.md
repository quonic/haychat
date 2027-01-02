# HayChat: several devices per account (2026-12-24)

> **Status (2026-12-31).** Design for #86, revised after three reviews. **Built: MD1 to MD6. An
> account can be used on up to five computers, and a stolen one can be locked out.** MD1 is the formats and rules in `common/`, MD2 the
> server and the sign-in (sections 5.3, 5.5, 5.6, 6 and 10.1, protocol 50), MD3 the messages
> (sections 5.4, 5.5, 7.2 and 18.4, protocol 54), MD4 rooms and voice (sections 7.1, 8 and 18.2,
> protocol 55), and MD5 copies, backups, the removal of unused computers and everything the user
> sees of it (sections 5.6, 10, 11 and 12.1, protocol 57). **MD6 is built as well** (section 12.2):
> messages between the user's own computers (section 11.4, protocol 59), the passphrase for the
> account key on every one of them (section 4.2), and the removal of a lost or stolen computer: it is
> locked out, what it said is taken back, and what it did in rooms is asked about and undone (sections
> 8.1 and 12, protocol 60). **So every package of this plan is there.** Section 19 says what that is,
> what its limits are, and what comes next.
>
> **No question is open:** the maintainer has answered the last seven, and section 15.3 records the
> answers. Two things were decided earlier: several devices come before the weekly key change
> (section 13.1), and adding a computer with a typed code and a separate transfer of old messages
> are left for later (section 17). Protocol and migration numbers are left open: each package takes
> the next free number when it merges.

An account *is* one identity key, and that key lives in one profile directory. Someone with a
desktop and a laptop can only copy the directory. That works today because the server keeps every
message and the keys never change. It stops working with the weekly key rotation of the forward
secrecy design (PR #279): from then on only one of the two copies can read new encrypted messages.

This document gives every device its own keys. The account's identity key signs a list of them, and
everybody who writes to the account encrypts for every device on the list.

Read this file, `AGENTS.md`, `client/AGENTS.md`, `server/AGENTS.md`, `docs/plan/e2ee-design.md`
(sections 2 to 6) and `docs/plan/2026-12-24-forward-secrecy.md` (PR #279) before starting a package.
Decisions of PR #279 are written "FS D19" here, its packages F0 to F6. This plan's decisions are D1
to D42, its packages MD1 to MD6. Section 18 has the exact formats and rules for MD1. The rules that
matter most can be tried out in `dev/tools/device-model`.

**The short version**

- **The identity key stays the account.** It becomes the *account key*: contacts compare it, the
  server knows the account by it, and it signs the list of devices. It is also the first device's
  own key, so nothing changes for somebody with one device.
- **With a second computer, the account key gets locked with a passphrase.** Every device holds the
  locked copy. Any device can add or remove another one, but only with the passphrase. A stolen
  laptop cannot add a device of the thief's.
- **A computer is added with a key backup:** write the file on the old one, restore it on the new
  one, type the passphrase. A copied profile directory works as well. Either way the new computer
  gets keys of its own.
- **A removed device is out at once:** the server ends its session, and everybody who hears of the
  removal stops encrypting for it and changes the keys it had. The user's other devices renew their
  own keys. What it already has, it keeps. What the thief can still do together with a dishonest
  server is in section 3.
- **Existing copies of a profile become devices by themselves.** Nobody loses the account by
  updating one computer first.
- **Order:** F0 to F3 of PR #279, then MD1 to MD6 here, then F4 (the weekly key rotation). Two
  computers that are both in use then never stop working. A computer that is not started between MD5
  and F4 gets a gap in its history (section 13.1).

## Goals

1. One account on up to five computers. Each reads and writes everything, at the same time.
2. Every device has its own private keys for everything new. Losing one means removing one.
3. A hostile server cannot add a device to an account. It cannot hide a removal from anybody who has
   heard from the account since.
4. Contacts verify an account once. New devices do not make them compare numbers again.
5. No message is lost by the upgrade. What a new or rarely used computer cannot read, another of the
   user's computers has, and the app says so.
6. Nothing here has to be undone for the double ratchet (F6) or for MLS.

## Non-goals

- **Moving an account to a new identity key.** Whoever has the account key in the clear is the
  account, today and after this plan (section 4.4).
- **Phones.** HayChat has no phone client.
- **Protecting the history on a stolen device.** That is a follow-up of PR #279.
- **Hiding how many devices somebody has** from the server or from contacts (section 9.2).
- **The encryption itself.** Hybrid key wraps, signed messages, sender chains and the signed member
  log stay as they are; they are done per device.

## 1. What exists today

### 1.1 In the code

Every line number is from 01748d6 (protocol 43, migration 24).

- **An account is a public key.** `users.public_key` is unique
  (`server/database_migrations.odin:85-91`). Sign-in looks it up (`by_key`,
  `server/database.odin:83`), and the key in `ClientHello` must sign the handshake
  (`server/main.odin:1019`, `:1172`). `docs/rooms-and-accounts.md:41-42` says that there is no way
  to move an account to another device.
- **One encryption key per account.** Publishing replaces it (`ON CONFLICT (user_id)`,
  `server/database_encryption_keys.odin:25`), and the bundle must be signed by the session's
  identity key (`server/router_encryption_keys.odin:55`).
- **Several sessions per account work.** Direct messages go to every session of both users
  (`server/router_direct_messages.odin:522`), read markers are shared, and a kick or ban ends every
  session (`MainRouterState_endUserSessions`, `server/router_admin.odin:374`). They all have the
  same keys, so everything opens everywhere.
- **An envelope has one wrapped key per account.** Two wraps for the same user are refused
  (`common/e2ee.odin:1723`), a direct message must have exactly two wraps
  (`server/router_direct_messages.odin:305`), and there are at most 100, one per room member
  (`common/e2ee.odin:297`, `:303`).
- **The member log of an encrypted room names identity keys**, and its entries are signed with them
  (`RoomLogEntry`, `common/e2ee.odin:4064`). An entry that names one user with two keys is refused
  (`:4531`).
- **A sender chain belongs to one running client.** It is never stored for sending, so two copies of
  a profile already use different chains (`State_roomChainsDistribute`,
  `client/room_chains.odin:2277`).
- **One voice session per account** (`server/voice.odin:14`). A voice key has no wrap for the
  sender's own account (`:25`). To tell a client's own stale session from another computer's, a
  re-join compares `device_id` (`:558`), a random value in `config.json`. It is copied with the
  profile, as its comment says (`client/config.odin:67-69`).
- **Two members can be shown different member logs.** A client notices when a log it has already
  checked is rewritten (`.Fork`, `common/e2ee.odin:4444`). But what a sender signs names only the
  log's *version* (`"haychat-room-key-v1"`, `:916`), not its content, so two members with different
  logs of the same length do not find out.
- **You cannot write to yourself** (`server/router_direct_messages.odin:183`, `:297`).
- **Each sign-in renames the account** to that client's display name unless an admin locked it
  (`server/database.odin:106`; the client sends `Server_displayName`, `client/config.odin:701`). Two
  computers with different names rename the account back and forth.
- **Contacts pin** the identity key and the encryption key. A new encryption key clears "verified"
  (`client/e2ee_state.odin:517-520`). The safety number covers identity keys only
  (`computeSafetyNumber`, `common/e2ee.odin:3979`).
- **One protocol version.** A server accepts only clients of its own version
  (`server/main.odin:1048`). An old and a new client are never on the same server at the same time.

### 1.2 How others do it

All of this is from their published documents (listed at the end).

| | Signal | WhatsApp | Matrix | Keybase |
| --- | --- | --- | --- | --- |
| What contacts verify | One identity key per account | The primary phone's identity key | The account's master key | A chain of signed statements |
| Where the account's secret lives | On **every** device: the private identity key is sent to a new device (`ProvisionMessage`) | On the **phone only** | Offline or in the server's secret storage, encrypted with a passphrase or a recovery key | Nowhere: **every device** may sign for the account |
| Who may add a device | The phone | The phone | Any device that can get the self-signing key | Any device |
| How devices are announced | By the server, unsigned; every device has the identity key | A list signed by the primary | Each device is signed by the self-signing key | An entry in the signed chain |
| Keeping the list fresh | The server refuses a message for an outdated set of devices (Sesame) | The list expires after at most 35 days, after 48 hours once a client learns of a newer one | Clients watch for changes | Everybody replays the chain |
| Adding | The new device shows a QR code, the phone scans it | The same, or an 8-character code typed on the phone | Compare emoji, or scan | A secret of 8 or 9 words, typed or scanned |
| Losing a device | Remove it on the phone | Remove it on the phone. Phone lost: a new identity key | Remove it with the master key | Any other device removes it |

What this design takes from them:

- **From WhatsApp and Matrix: a list signed by one key**, so contacts verify once. **Not from
  Signal:** a stolen linked device there holds the account's identity key.
- **From Matrix: the account key is protected by a passphrase** and available wherever the user is.
  **Not from Matrix:** the locked key is not stored on the server, which could try passphrases for
  as long as it likes.
- **Not from WhatsApp: a primary device.** HayChat's devices are equal desktops. The account must
  not be lost with the one computer it was made on.
- **Not from Keybase: any device may change the account.** Then a thief with one device can remove
  all the others first.
- **Beware of linking by code.** Google reported in February 2025 that attackers got Signal users to
  scan QR codes that linked the *attacker's* device. Malwarebytes described the same with WhatsApp's
  typed code in December 2025. In both the victim approves a code that comes *from* the attacker.
  This plan has no such step. If pairing comes later, the code goes the other way (section 17).

### 1.3 Measured and tried for this design

The two models are in `dev/tools/device-model` and can be repeated. The rest were throwaway programs
outside the repository. The machine is the one of `docs/e2ee-measurements.md` (Threadripper 7960X,
Fedora 45). It was busy with other work, so the times are upper values. To compare, today's envelope
with 100 wraps took 8.0 ms in the same run, against 7.6 to 7.8 ms in that document. Windows was not
measured.

**An envelope with one wrap per device.** Section 7 explains the "tree". "Directory" is the list of
hashes that today's envelope has instead.

| Wraps | For example | Whole envelope (upload) | One device downloads, directory | One device downloads, tree | Everybody together, directory | Everybody together, tree | Sealing |
| --- | --- | --- | --- | --- | --- | --- | --- |
| 2 | A direct message, 1 device each | 2.7 KB | 1.6 KB | 1.6 KB | 3.3 KB | 3.2 KB | 0.2 ms |
| 6 | The same, 3 devices each | 7.3 KB | 1.8 KB | 1.7 KB | 10.8 KB | 10.1 KB | 0.5 ms |
| 10 | 10 members × 1 | 12.0 KB | 2.0 KB | 1.7 KB | 19.5 KB | 17.1 KB | 0.8 ms |
| 30 | 10 members × 3, or 30 × 1 | 35.0 KB | 2.8 KB | 1.7 KB | 82.6 KB | 52.4 KB | 2.4 ms |
| 50 | 10 members × 5 | 58.0 KB | 3.6 KB | 1.8 KB | 178 KB | 88.9 KB | 4.0 ms |
| 90 | 30 members × 3 | 104 KB | 5.2 KB | 1.8 KB | 464 KB | 163 KB | 7.0 ms |
| 100 | 100 members × 1 | 116 KB | 5.6 KB | 1.8 KB | 555 KB | 181 KB | 7.9 ms |
| 150 | 30 members × 5 | 173 KB | 7.6 KB | 1.8 KB | 1.13 MB | 276 KB | 11.9 ms |
| 300 | 100 members × 3 | 346 KB | 13.6 KB | 1.9 KB | 4.07 MB | 562 KB | 25.6 to 31.8 ms |
| 500 | 100 members × 5 | 576 KB | 21.6 KB | 1.9 KB | 10.8 MB | 937 KB | 39 to 53 ms |

Sizes are exact for the layouts in section 7. The rows for 2 and 6 wraps are calculated, with the
sealing time estimated from the neighbouring rows; the other rows were built, sealed, checked and
opened. Times are medians of 60 rounds (for 300 and 500 wraps: the fastest round and the median),
taken with a wrap 8 bytes larger. Opening takes 0.14 to 0.15 ms with the tree, whatever the number
of wraps. The server's check takes 53 µs for 1 wrap and 434 µs for 500. An envelope with one changed
byte in the proof was refused.

**The device list against a hostile server** (`lists.py`). One account adds and removes devices on
computers that do not always know of each other. Two contacts encrypt for it. The server shows any
signed list to anybody, drops, delays, repeats and reorders messages, and holds the keys of every
removed device. With these it also names lists that do not exist. 60,000 runs of 150 steps each.
With the rules of section 5 no contact encrypted for a device after having proof of its removal,
none showed a message by the thief after such proof, and none waited for a list that only removed
devices had named. Then each rule was removed on purpose, to see that the model notices:

| Left out | Encrypted for a device known to be removed | Thief's message shown after proof | Other |
| --- | --- | --- | --- |
| Nothing | 0 | 0 | |
| Messages name no lists | 297,019 | 39,534 | |
| They name one list, not all the newest | 1,052 | 38 | |
| They carry a version number instead of a hash | 24,865 | 2,462 | |
| The newest list replaces the older ones | 6,138 | 231 | 89,654 contacts still trusted a removed device at the end |
| A missing list holds back only what is *sent* | 0 | 39,534 | |
| What a removed device names counts for nothing | 0 | 0 | **84,252 contacts wait for ever**, also with an honest server |

The fifth row is the usual design, a list with a version number. The first draft had it. Two devices
can each make "version 5" without knowing of the other's, and then a removal can look old.

**What no rule can prevent:** a contact who has received nothing from the account since the removal,
and to whom the server does not show it. This happened 9,623 times. Section 3 says what follows from
it.

**An encrypted room against the same server** (`rooms.py`). Alice's laptop is stolen. The thief
signs with it: Mallory in, Mallory as a manager, Alice's role away, Alice's own `Leave`. Mallory
lets in others and removes Alice. The server takes part and also shows members different branches of
the log. Bob, Carol, Alice's third device and two people who read the whole log later hear of the
removal at different times or never. Bob and Carol also act in good faith: they take out somebody
whom the laptop let in, let them in again, or make them a manager. So "its reader" is somebody who
would not be there without the thief's entries. 60,000 runs of 120 steps; the rules are those of
section 8.1.

| Left out | Encrypted for the stolen laptop by somebody who knew | Encrypted for its reader by somebody who knew, while the laptop could still sign | Encrypted for its reader after Alice wrote in the room | After the server became honest |
| --- | --- | --- | --- | --- |
| Nothing | 0 | 0 | 0 | 0 |
| New chains at once | 29,436 | 0 | 0 | 0 |
| Waiting for the log | 0 | 30,053 | 0 | 0 |
| Waiting also after entries by the laptop itself | 0 | 8,641 | 0 | 0 |
| The wait also ends when Alice is out of the room | 0 | 0 | 0 | **18,338 members wait for ever** |
| Alice's devices write only after the undo | 0 | 0 | 7,156 | 0 |
| Alice is asked about *everybody* the laptop let in | 0 | 0 | 366 | 0 |
| ... and about those whom these people let in | 0 | 0 | 25 | in 5,831 runs a reader stays |
| ... and about a role that one of them got in good faith | 0 | 0 | 1 | in 210 runs a reader stays |
| ... also when that one had left before, or the laptop or the server had taken them out | 0 | 0 | 1 | in 16 runs a reader stays |
| ... and about what a manager by the laptop's word did, whoever let them in | 0 | 0 | 0 | in 67 runs a reader stays |
| Signatures name the log's hash | 0 | 0 | 217 | 0 |

The fifth row is a mistake of the previous version of this plan, which the second review found. The
ninth is one of the first version of the code, which its review found, and the tenth one of the
second version, which the next review found. With all rules nobody was
left waiting once the server had become honest, no reader was left, and all members with the same
log encrypted for the same devices, the late readers included. At every version of every branch
Alice was asked about everybody who was there, or a manager, only because of the thief.

*Not taking out the wrong people* needs rules, too. Without "the last entry about somebody decides"
Alice's devices took out 598 people whom Bob or Carol had let in again. The server's help for
somebody who is no manager goes by the newest `Add` (else 550 such people were taken out), never
against a manager (744), by the server's own clock and not by the date in the entry (else it refused
6,048 times what it should have done), from the day that Alice names (1,751) and at most 90 days
before the removal (798).

**What no rule prevented:** members encrypted for the laptop's reader 36,876 times before they had
heard of the removal, 28,213 times after it but before Alice's undo had reached them, and 8,454
times while Alice herself was out of the room.

**Finding copies of a profile** by sign-in numbers (section 10.1), 20,000 runs each: a single
profile was never flagged, not even when every second sign-in crashed before the client saved its
number. Two copies were always noticed, after 3 to 5 sign-ins in the middle and 9 to 12 in 99 % of
the runs. With a crash at every second sign-in *and* the server's database restored at every
twentieth, 0.7 % of the single profiles were flagged.

**The database.** The real server made its schema (migrations 1 to 24) on a throwaway PostgreSQL
with 10,000 accounts, 100,000 direct messages and 50,000 wraps:

- The migration of section 6.3, with a few columns less, took 0.9 s. Every account had its first
  device afterwards.
- Storing a list took 0.5 to 3 ms. A list made without knowing of a removal did not bring the device
  back. A list with six active devices was stored, removal included, and only the sixth device was
  refused at sign-in.
- Checking that all wraps of a full room (497, five devices per member) name a current key took 1.1
  to 1.4 ms. A removed device, an unknown key and an account outside the room were each refused.
- FS D22's retention rule, counted per device, for direct messages: 18 to 22 ms per 1000. A pair of
  accounts with one device that was behind kept its messages for the 30-day hold time, and lost them
  as usual once that device was removed. The rule for rooms was not tried per device.
- PostgreSQL ran without fsync, so real times are higher.

**Guessing the passphrase.** One try with PR #278's settings (argon2id, 64 MiB, 3 passes) takes 115
ms. Five random words from a list of 7776 have 2.8 × 10¹⁹ combinations: 10,000 processor cores would
need about five million years on average, for four words about 670 years. "Summer2026!!" falls on
the first day.

## 2. Where a decision causes a problem

The maintainer's decisions are followed. In four places one of them has a consequence that needs a
word.

| Decision | Problem | What this design does |
| --- | --- | --- |
| A primary identity key signs the list | It has to be somewhere. If every device can use it freely, a stolen laptop can add the thief's computer and remove the user's. | Keeps it on every device, but locked with a passphrase (D2) |
| Senders wrap for every device | In a room of 100 members with 5 devices each, everybody would download 20 KB of other people's hashes for every new chain, 10.8 MB together | A hash tree in the envelope: 1.9 KB each (D15) |
| A contact stays verified when the *identity key* signed the new encryption key | With a second device, the identity key is locked and cannot sign weekly keys | The device signs them, and the identity key has signed the device. "Verified" keeps its meaning. |
| No pairing and no history transfer for now | The way to a second computer is a file that contains the account | The file is encrypted with the account passphrase, and it brings the old messages along. Section 11 says what it does not bring. |

## 3. Threat model in plain words

"Has heard" means: the person's client has received the new list, or any message from one of the
account's other devices since the removal. "Locked" means that the account has a passphrase (section
4.2).

| Who | What they can do | What stops them, and what does not |
| --- | --- | --- |
| **Thief with a lost or stolen device**, account locked | Read everything on it. Read new messages and write as the user until it is removed. | Removing it on another device (section 12). The thief cannot add a device, remove one, or change the passphrase. They can guess it on their own computers for as long as they like, also after the removal. That is why HayChat suggests five random words (section 1.3). |
| **The same, account not locked** | Everything the user can, for ever, including adding devices and removing the user's | Nothing technical, as today. The user makes a new account, an admin bans the old one, and the user tells their contacts. The client says this when it asks for the passphrase. |
| **A removed device** | Keep its history, contacts and old keys. Open old ciphertext that was sealed to it, if somebody gives it to them. If it shares an encryption key with another of the user's devices, that includes *new* messages to that device from people who have not heard of the removal. | The server refuses it and gives it nothing. Every other device renews its key as soon as it learns of the removal, and whoever has heard of the removal encrypts for none of them before that, whatever the server shows (section 10.5). |
| **A hostile server alone** | Refuse service. Hold back messages and lists. Count devices. | It cannot make a list: it has no account key. Holding back a list only delays: the next message from the account names it, and the contact then stops sending until the list arrives. |
| **A hostile server and the thief of a removed device, in direct messages** | Towards people who have **not** heard: go on as if the device had not been removed. The thief reads what they send and can write to them as the user. This includes new contacts, to whom the server shows an old list. | Any single message from one of the user's devices ends it. Towards people who have heard: nothing. So after removing a stolen device the client offers to send a short message to the most recent contacts (section 12). |
| **The same two, in an encrypted room** | Let the thief add a reader of theirs to the room, if the user may add members. In a Member invite room every member may. Members accept it, because the entry has a genuine signature. | See below the table. **There is no fixed time limit.** It ends at the latest with the first thing that one of the user's devices writes in that room and that the server lets through, if they are still in the room. |
| **A thief with a running, unlocked device** | Everything on it, and the passphrase if the user types it there while the thief's program is watching. | Remove it *from another device*. The dialog says so when somebody removes "this device". |
| **Somebody with an old copy** (disk, file backup) from before the account was locked | The account key in the clear | The same as "not locked". Locking cannot reach old copies. The client says so once, when it locks, and lists the backup files it knows of. |
| **Somebody who talks the user into something** | Get the account: with a backup file *and* its passphrase. Or get the user to work in the thief's account: with a backup file made by the thief. | Both dialogs say it: "Never give this file and its passphrase to anybody. Nobody from HayChat will ask for them", and "Restore only a backup you made yourself". |
| **A member of an encrypted room** | Refuse to encrypt for some device of another member | As today for whole members: the device asks for the key and other members can answer in Full history rooms. The row says that the key never arrived. |

**The encrypted room in detail.** Alice's laptop is stolen on Monday, and she removes it on Tuesday.
The server works with the thief.

1. *Before others hear of it,* the laptop adds Mallory, and the members encrypt for Mallory. The
   server can hold this state for as long as it keeps everything that Alice's devices send away from
   the members.
2. *A member who hears of the removal* at once stops using keys that the laptop has, and starts new
   ones. That member writes at no later version of the room while the laptop could still sign
   something there.
3. *Mallory stays until Alice undoes the addition.* Her desktop shows her whom the laptop let in,
   whom those people let in, and so on, and offers the undo. If the server refuses the undo, Mallory
   stays, and the members cannot tell.
4. *Alice's own devices write nothing in the room before the undo is in the log,* and everything a
   member writes names the exact log it belongs to. So as soon as a single message from her desktop
   reaches a member in that room, that member has the undo as well, and Mallory is out.

To keep Mallory in, the server must therefore silence Alice in that room completely. It has two
ways:

- **It holds back everything she writes there.** Alice sees a warning for as long as that lasts. The
  others see only that she is silent.
- **She is taken out of the room:** by the laptop, with a `Leave` in her name, by Mallory as a
  manager, or by the server itself, which may remove members today as well. Then she cannot write
  there. The others see that she left or was removed, and the line "Mallory was added by a device
  that Alice has removed since" (section 8.1). A manager has to take Mallory out and Alice back in.

In both cases her client offers to write to the members directly. Today it is the same with a stolen
`config.json`, but without steps 2 to 4, and for ever. `docs/plan/e2ee-design.md` 1.1 ("Added
readers") has to say this when MD4 merges.

## Decisions

**M**: decided by the maintainer (the last seven are listed in section 15.3).

| # | Question | Decision |
| --- | --- | --- |
| **The account key** | | |
| D1 | What is the account? | Today's identity key, renamed the account key (**M**). Pins, safety numbers and `users.public_key` stay. |
| D2 | Where does it live? | On every device: locked as soon as the account has a passphrase, in the clear before that, as today. With a second computer the client asks for one, once a month, and does not force it (**M**). |
| D3 | Who may add and remove devices? | Any device, with the passphrase |
| D4 | Passphrase forgotten | Every device goes on working, and the list can no longer change |
| **The device list** | | |
| D5 | Form | A snapshot of all devices ever, signed by the account key (**M**). No version number and no hash chain. |
| D6 | Two different lists | They are merged. A removal in any of them is final. |
| D7 | Rollback and split views | Everything a device signs names the newest lists it knows, by hash. An unknown name stops everything to and from that account until the list is there. |
| D8 | Limits | 5 active devices, 64 ever (**M**) |
| D9 | One list for all servers? | Yes |
| D10 | Names of devices | Not in the list. Only the user's own devices see them. |
| D31 | Who publishes a list? | Every account, at its first sign-in after MD5, also with one device. With the first protocol change that is released at least 90 days after MD5, accounts without one count as "needs to update" (**M**). The days count from the first release that has protocol 57. |
| **Contacts** | | |
| D11 | Safety number, "verified" | Unchanged: they are about the account key |
| D12 | What a contact is told | One quiet grey line in the conversation, no warning (**M**) |
| D13 | What the user is told | A clear notice on all their other devices: "It was me" or "Remove it" |
| **Signing and sealing** | | |
| D14 | Who signs messages, log entries, edits, key bundles | The device, in one common wrapper around today's bytes. The account key signs only lists. |
| D41 | A message by a device that was removed since | Shown, with a warning on its row in every kind of conversation, unless this computer remembers it from before the removal (**M**) |
| D42 | A room message and its chain | Have to be signed by the same device. The envelopes of a chain name it, also those that somebody else signs. |
| D15 | Envelopes | One wrap per device (**M**). F0's envelope version 3 with its hash tree (FS D36). No further version. |
| D16 | Direct messages | Sealed for every device of both sides, also the sender's own. Each device downloads only its part. |
| D17 | Rooms | Each device has its own sender chain. The member log has a new entry, `SetDevices`, which starts a new epoch. |
| D32 | A log entry by a device that was removed | Counts if the log showed the device as active at that version. The same for everybody, no questions to members. |
| D33 | Who undoes what a stolen device did in a room? | The account's remaining devices. They write nothing there before that is done. |
| D40 | Can they do so without being a manager? | The server helps, only against people whom the stolen device itself added after a day that the user names, and at most 90 days before the removal. Everything else needs a manager (**M**). |
| D34 | A member who hears of a removal | Starts a new chain and a new voice key at once, and writes at no later version while the removed device could still sign there |
| D35 | Members who are shown different logs | Key envelopes and voice keys name the hash of the log at their version |
| D18 | Voice | Still one voice session per account. Voice keys are sealed for every device of the other members. |
| **Server** | | |
| D19 | Sign-in | With the device key, naming the account key |
| D20 | What the server stores | The signed lists, and a table of devices derived from them |
| D21 | Account rules (kick, ban, roles, invites, quota, `HAYCHAT_ADMIN_PUBLIC_KEY`) | Stay with the account key. An admin cannot block a single device (**M**). |
| D36 | Lists before MD5 | Refused. The server takes no list until the protocol version of MD5. |
| **Existing profiles** | | |
| D22 | Copies of a profile | Noticed with a sign-in number. The first time, a copy that still uses the account key becomes a device by itself. After that the client asks. |
| D23 | A restored key backup | Is a new device. The client asks whether the old computer is gone. |
| D37 | The encryption key that copies share today | Each copy deletes it by F4's rules, once it has everything that was sealed to it |
| D39 | Encryption keys after a removal | Every remaining device publishes a new one at once, from MD5 on. Whoever knows of the removal encrypts for no key from before it. |
| **Adding and removing** | | |
| D24 | How a computer is added | With a key backup (or a copied profile) and the passphrase. A typed code comes later, if users ask for it (**M**). |
| D25 | What a new computer gets | Account, contacts and old messages from the file; changes since then from the user's other devices. No separate history transfer (**M**). |
| D38 | Which old messages a new computer can open | It tells the server the names of the old keys it holds, and gets the wraps for them |
| D26 | A removed device | Refused for good, by a clear message. Its data is not deleted from afar. |
| **Order** | | |
| D27 | Before or after F4 (key rotation) | Before: MD1 to MD6, then F4 (**M**) |
| D28 | Before or after F5 (retention) | Before, since F5 comes after F4 |
| D29 | Before or after F6 (ratchet) | Before (**M**) |
| D30 | Before or after MLS | Before |

## 4. The account key

### 4.1 One device: nothing changes

The profile's identity key is the account key and also the key of its only device. The server, the
contacts and old signatures need no special case for it. From MD5 on this account, too, has a signed
list, with one entry.

### 4.2 The passphrase: one rule

**The account key is in the clear on every device until the account has a passphrase, and locked on
every device afterwards.** Nothing else decides it, neither the number of devices nor how they were
added. HayChat asks for a passphrase from MD6 on

- when a second device exists: as a notice that can be put off, repeated once a month until there is
  one. This also covers the copies that MD5 has turned into devices;
- when the user writes a key backup, which needs a passphrase anyway. There is only one from then
  on, not two. The suggestion of five words comes with MD5 already, because until MD6 the file has
  the account key in the clear inside;
- when the user removes a device as lost or stolen. The page can be cancelled, and then the account has
  none. But the notice about it stays until there is one, without **Not now**;
- in Settings → Devices, **Protect this account…**, at any time.

**Choosing it.** A thief can guess for years on their own computers, and the account key can never
be replaced. So the client suggests five random words from a list of 7776 and shows them until the
user has typed them once: "**copper lantern orbit velvet mango**. **Other words** · **Choose my
own**". A passphrase of the user's own needs at least 12 characters, and the dialog says: "Whoever
steals one of your computers can try passphrases for years. Five random words hold, a name with a
year does not." The list is English. The EFF's long word list has 7776 words and is made for this.
Its licence has to be checked before it is shipped.

**Changing it** sends a new locked copy to every device (section 11.4). A device that was stolen
earlier keeps the old one, and the old passphrase still opens that. The dialog says so. The new copy
is signed with the account key, which is open at that moment. A device that receives it checks the
signature and asks its user whether it was them (since #463; 12.2, "Asking first"). With a yes it
replaces its old copy and deletes that. So a stolen device cannot hand out a copy of its own. It also
cannot bring back an older one, because only a copy with a later time counts.

**Locking** does this, in an order in which a crash loses nothing (section 12.2 has the order that was
built, with step 2 first, and why):

1. Make a new device key for this computer, if it still uses the account key as its own, and write
   it to disk. Its *encryption* key stays. A copy of the profile that has not been started yet can
   then still read everything that is written until that key changes (section 10.5).
2. Make the locked copy, write it, read it back and open it once.
3. If step 1 was needed, sign a list with this computer's new device key added and the account key's
   own entry marked as removed. Upload it, and publish the bundle again, signed by the new key.
4. Delete the clear account key from `config.json`, once a server has the list.
5. Send the locked copy to the other devices. Each checks it, asks its user whether it was them
   (#463), and with a yes writes it. If it still uses the account key as its own, it does steps 1 and 3
   for itself. Then it deletes its clear copy. Until the answer it keeps what it has.
6. Show the user which key backups still hold the account key under an *older* passphrase: "These
   files can still open your account with the passphrase you gave them then:
   `E:\haychat-keys-2027-01-03.hckeys` (3 January). Delete them, and make a new one." The client
   remembers path and time of every backup it writes, from MD5 on. For older ones it says that there
   may be some.

After step 3 the account key is no longer *a device*. It cannot sign in or write any more. It only
signs lists, and is in memory only while it does. Contacts read in one line that a device
with a new key took the first one's place (#453, 12.1). Settings → Devices shows which devices have not
yet confirmed step 5 ("As far as this computer knows, your passphrase does not protect that one yet. Start
HayChat there, and say that it was you who set it.").

The locked copy and the signed lists are in a file of their own next to `config.json`,
`account.dat`, for the reason PR #279 gives for `storage.key`: an older build would drop unknown
fields of `config.json` when it saves.

```
Locked account key, 176 bytes
  0    1   version = 1
  1    1   kdf = 1 (argon2id, version 0x13)
  2    2   zero
  4    12  memory in KiB (65536), passes (3), parallelism (1), 4 bytes each, as in PR #278's header
  16   8   lockedAt, Unix seconds; at least one more than in the copy it replaces, or the same at
           the last date; never 0 and never the greatest number (12.2, "The last date")
  24   16  salt
  40   24  nonce
  64   48  XChaCha20-Poly1305(argon2id(passphrase, salt), nonce, account key seed (32),
                              AAD = "haychat-account-lock-v1" || account public key || bytes 0..63)
  112  64  Ed25519(account key, "haychat-account-lock-sig-v1" || account public key || bytes 0..111)
```

The passphrase is used as the UTF-8 bytes that were typed, as in PR #278, and the same limits apply
to parameters read from a file (`keyBackupParametersAreValid`): at most 256 MiB, 16 passes, 4 lanes,
and 1 GiB for memory times passes.

### 4.3 Where it could live instead

| | A stolen second device can add devices | Losing one device can lose the account | What the user has to do |
| --- | --- | --- | --- |
| **On every device, locked** (chosen) | Only with the passphrase | No | Remember a passphrase, type it when devices change |
| On every device, in the clear (Signal) | **Yes** | No | Nothing |
| On the first device only (WhatsApp) | No | **Yes**, unless there is a backup | Have the first computer at hand for every change |
| Only in the backup file | No | Only with the file | Find a file on a USB stick for every change, also in a hurry after a theft |
| Any device may sign changes (Keybase) | **Yes**, and it can remove the others first | No | Nothing |
| On the server, locked (Matrix) | Only with the passphrase | No | The same as chosen, but the server can guess offline for ever |

*Also rejected:* **a waiting time in which other devices can object** to a change. The server
decides who hears of it, and a removal must work at once. **Changing the account key itself** after
a theft: the thief has it as well, so contacts could not tell which of the two is the user.

### 4.4 When something goes wrong

| What happened | What the user can do |
| --- | --- |
| A device is lost, others are left | Remove it (section 12) |
| The only device is lost, there is a key backup | Restore it. That makes a new device, and the same dialog removes the old one (section 10.4). |
| The only device is lost, there is no backup | The account is gone, as today |
| Two devices have removed each other, before either heard of the other's removal | Merged, the lists leave no active device: none can sign in, and nobody encrypts for the account. Only the account key can add one. Each of the two computers offers it (section 12), with the passphrase. If that is forgotten and there is no backup with a known one, the account is lost. |
| The passphrase is forgotten, devices are left | Go on using them. No device can be added or removed. A backup made earlier with *another* passphrase still contains the account key and opens with that one. With it a new passphrase can be set. The client offers a yearly check: "Do you still know your account passphrase? **Try it**". |
| The passphrase is known to somebody | Change it. The new locked copy goes to every device, and each deletes its old one once the user has said there that it was them (#463). It does not help against somebody who already has an old locked copy. |
| The account key was in the clear on a stolen device | New account, an admin bans the old one, tell the contacts |

## 5. The device list

### 5.1 Layout

Integers are little-endian, as everywhere.

```
Device list, 107 + 48 × n bytes
  0    1    format = 1
  1    32   account public key
  33   8    createdAt, Unix seconds (shown to people, never used for a decision)
  41   2    n, the number of entries, 1..64
  43   48n  entries in ascending order of their device key:
              0   32  device public key (Ed25519)
              32  8   addedAt, Unix seconds, not 0
              40  8   removedAt, Unix seconds; 0 = active
  43+48n 64 signature: Ed25519(account key, "haychat-device-list-v1" || all bytes before it)

listHash  = the first 16 bytes of SHA-256("haychat-device-list-hash-v1" || the whole list);
            the member log of a room uses all 32 bytes (section 18.2)
deviceTag = the first 8 bytes of SHA-256(device public key)
```

Three devices make 251 bytes, 64 entries 3179 bytes. That fits into `PRE_AUTH_PACKET_MAX_BYTES`
(4096, `common/protocol.odin:29`).

**A list is valid** when the signature fits, there is an entry for the account key, no key appears
twice, no two tags are equal, at least one entry is active, and no `removedAt` is before its
`addedAt`. Entries are never dropped, also not after years: a dropped removal would be a forgotten
one.

**There are no encryption keys in it.** They change every week (F4), and the account key is locked
then. Each device signs its own (section 5.4).

### 5.2 No version number: lists are merged (D5, D6)

The obvious design is a version number, and a hash of the previous list. It fails here for a simple
reason. HayChat has many servers that do not know each other, and two devices that may be offline.
The desktop removes the phone on server A while the laptop adds a tablet on server B. Both sign
"version 5", and one of the two changes looks old to whoever sees the other first. If that is the
removal, contacts go on encrypting for a stolen device. The model of section 1.3 showed exactly
this.

So a client works with the merged result of **every valid list it has seen**:

- a device exists if any list has it;
- it is removed if any list says so, for good. To come back, it gets a new key;
- `addedAt` and `removedAt` are the earliest values any list has for it.

A list that lacks something another one has is never wrong, only older. The order in which lists
arrive does not matter. When a device signs a new list, it starts from its merged state, so branches
come together by themselves.

**Newest lists.** List A *contains* list B if A has every entry of B, with an `addedAt` that is not
later, and, where B's entry is removed, a `removedAt` that is not later either. A known list is
**newest** if no other known list contains it. If two lists contain each other, they say the same,
and the one with the smaller hash is the newest. Normally there is one newest list. After
independent changes there are two until the next change. The newest lists together say everything
that all known lists say, so a client has to keep only them, and the hashes of the others (the model
checks this at the end of every run).

**Two devices with the same tag** cannot be on one valid list, but two merged lists could contain
such a pair. Only the holder of the account key could make one, with much computing. Then the one
that is first by `addedAt` and device key counts. The other is treated as removed.

*Rejected:* **a hash chain of single changes** (Keybase). It proves the order, which nobody here
needs, and it breaks on the same two-server case. **Lists that expire** (WhatsApp, at most 35 days).
The account key would have to sign regularly, so it could not be locked, and someone on a long
holiday would become unreachable. Naming lists in messages does more, and at once.

### 5.3 Who limits the number (D8)

Five active devices keep a full room at 500 wraps. The device that signs a list refuses to add a
sixth. If more than five are active all the same, because two computers each added one, **the first
five by `addedAt`, then by device key,** count. Contacts encrypt for these. The server lets only
these sign in: "This account already has five devices. Remove one first."

**What the server stores,** in this order:

1. A valid list that marks a device as removed which is active on this server is **always** stored.
   No limit applies to it. If it also names so many new devices that the account would have more
   than 64, the server makes no rows for the last of them, and they cannot sign in.
2. Any other list is stored if it is newest afterwards (section 5.2), the account then has at most
   64 devices, and at most 256 lists are stored for it.
3. Everything else is refused, and the answer contains the lists that the sender lacks. For a client
   whose change another list already contains, this answer means "done" (section 8.1).

A list with an *earlier* time for a known device is therefore something new: it is stored, and can
change which five come first. Only the account's owner can make one. An account that has used up 64
devices can remove devices, but not add any.

**The five in a room can be others.** A member log takes no list that only changes times (section
8.1). So if an account has more than five active devices, and a list later gives one of them an
earlier `addedAt`, the server's five and the five that count in the log can differ. The device that
moved up can then sign in, but in that room it gets no wraps and what it writes is not accepted,
until one of the others is removed: that is a removal, so the log hears of it. The way out is what
the user was told to do in the first place, "Remove one first".

**Who may bring a list.** Any signed-in client, for any account it can see. The list is signed, so
it does not matter who carries it. A contact who learned of a removal on one server thereby tells
the next one. Limit: 10 a minute per session. A ban changes nothing about that: contacts can still
write to a banned account, so they must hear of a device that it removed. After such a removal they
can no longer write to it until the ban ends, because the bundles of its other devices do not name
the removal and are deleted, and a banned account publishes no new ones. What a banned account could
do beyond that (publish a bundle, confirm a sign-in number) changes nothing.

### 5.4 What a device signs (D14)

One new wrapper goes around whatever is signed today, with today's label inside:

```
signature = Ed25519(device key,
    "haychat-device-sig-v1"
    || account public key (32)
    || count (1 byte, 0..4) || count × listHash (16), ascending: the sender's newest lists
    || exactly the bytes that are signed today, their own label first)
```

The payloads of messages get one field `signer` beside the signature, the device's tag and the lists
(8 bytes without a list, normally 24, at most 72; `common/message_signer.odin`), key bundles have
`deviceTag` and `deviceLists`. The wrapper applies to room messages (plaintext and sealed), direct
messages, edits, deletes, envelope cores, member log entries and key bundles. An empty `signer`
means a signature from before MD3, by the account key and without the wrapper. Four newest lists are
more than two forks can make in practice. Above that the client asks for the passphrase and joins
them before it sends.

**Who has no list?** (D31) Only an account that has not signed in since MD5. A signature with count
0 is valid only from the account key itself, and only if no list that the reader knows removes the
account key's entry. If one does, the message is from before the account was locked, or pretends to
be: that is a result of its own (section 18.4). The server takes nothing new with count 0 from an
account whose list it has.

- **At its first sign-in after MD5, every client publishes a list,** also with a single device. A
  new account publishes it when it is created. This costs 155 bytes per account.
- **A waiting time later** HayChat treats an account without a list like one with an outdated key
  today (`outdatedUserIds`): "Bob needs to update HayChat". Nothing is encrypted for it until Bob
  signs in. The same goes for an account whose bundle is still version 2. This is a constant that
  changes with a protocol version: with the first one that is released at least 90 days after MD5
  (D31).

*Why this step is needed:* without it, a server and the thief of a removed copy could show every new
contact "no list" and the bundle from before MD5, for ever, and the contact would encrypt for a key
that the thief has.

**Old signatures stay valid**, but only under the account key itself. So every stored message still
verifies.

**The key bundle** becomes version 3 and takes in what FS D33 wants:

```
"haychat-e2ee-encryption-key-v3" || server identity key (32) || X25519 public key (32)
   || kemAlgorithm (1) || SHA-256(ML-KEM-768 public key) (32) || createdAt (8)
```

signed in the wrapper above, so account, device and lists are covered. MD2 introduces it, and F4
uses it unchanged. The name of the replaced key (FS D19) is a field of the publish request and not
part of the bundle.

*Rejected:* **the account key also certifies each device separately** (Signal's Sesame, WhatsApp's
Account Signature). The list does this for all at once. **A signature by the new device inside the
list,** to prove that it has the key. It proves that in every handshake and every bundle. **The
number of the list instead of its hash**: see the table in section 1.3.

### 5.5 What a client does with a name it does not know (D7, D41)

A signed message names a list the client does not have. Then, for that account:

1. It asks the server (`ClientFetchUserKeys`; the answer now contains the bundles of all active
   devices, the lists that these name and the account's newest ones). `ClientFetchDeviceLists` asks
   for lists by name.
2. Until the list is there, it **encrypts nothing** for the account. Messages wait in the queue as
   they do for a pending key today.
3. It shows **nothing new from** that account either, except the row with "Waiting for this person's
   device list". Log entries by that account wait too.

An honest server always has the list, because it refuses a message that names an unknown one
(`Unknown device list`). The client then gives the text back to the draft at once, says why, and
exchanges lists with the server. It does not send again by itself: a client uploads the lists that
the server lacks at every sign-in, so this is rare, and a second try would be one more message that
waits for an answer. A hostile server that holds the list back stops the conversation, which it can
do anyway. It cannot make it go on *without* the removal.

If the client knows the signing device, it checks the signature first, and the waiting survives a
restart. If the device is unknown too, the signature cannot be checked yet, and the client waits
only until the server has answered or the session ends. So a made-up message cannot block an account
for good.

**What a removed device names counts for nothing.** A removal is final, so no list that is still
missing could change the answer. Otherwise the thief, together with the server, could sign one
message with the laptop's key, name a list that does not exist, and Bob would wait for it for ever:
after every restart, and on every server. Therefore:

- The removal is checked before the names (section 18.4). Bob's client does not ask for the lists
  that a removed device names, and does not wait for them.
- The client keeps, with every name it waits for, the devices that gave it, and the key store saves
  both. The wait survives a restart, so without the devices nobody could end it afterwards. The wait
  for a name ends when the list is there, **or when all of these devices are known to be removed.** The thief may
  have sent such a message before Bob heard of the removal.
- *What this gives up:* the laptop may have named a real list before it was stolen, and Bob then no
  longer waits for that one. If it contains another removal, he hears of that from the next device
  that knows it, as somebody who never got the laptop's message does. The two cases cannot be told
  apart.
- As long as the stolen device has not been removed, it can stop the conversation this way. That
  ends with its removal.

**Messages from a removed device:** the server takes no new ones, in the statement that would store
them. It takes none as evidence either: a report of a deleted message counts only with the signature
of the device that had signed the message, whose tag the server keeps on the tombstone
(`signer_tag`). Deletes from before migration 34 have no tag; there the account key had signed, so
only its own signature without a `signer` counts. What a reader makes of a message that it is shown:

- Every message and every edit is shown **with a mark on its row**, in every kind of conversation
  (D41, the user's decision of 2026-12-24). Only the server says when it was written, and a server
  can lie about it. The one exception is what this computer had verified before it heard of the
  removal and still remembers: that stays as it was.
- In an encrypted room, from MD4 on, the member log is asked first. A message or edit whose device
  was **not active in the verified log at the epoch that it names is not shown** (section 8.2). For
  all others the rule above holds.

The mark names the device and the day: "⚠ From a device that Alice removed on 3 March." One of two
sentences follows, the same in every kind of conversation:

- **"It arrived afterwards."** is said only when that is known: the message arrives live, or the
  server itself dates it after the removal. A list has whole seconds, so a message from the same
  second counts as later.
- **"This computer cannot tell whether Alice wrote it."** is said of everything else. An old message
  may be new to this reader for many honest reasons, and this sentence is true for all of them.

*What this computer remembers:* of encrypted rooms and encrypted direct messages the message cache
keeps what was shown before, over a restart too. Of other conversations nothing is kept, so there it
lasts until the client is closed.

*"Before it heard of the removal"* does not mean the moments after a sign-in in which the answer is
still on its way. The pages of messages, the server's answers about the accounts and this account's
mailbox come in any order, and the order decides nothing (#444): what is read while an answer about
its sender is due, and is not in the message cache from an earlier run, gets the warning when that
answer names the removal, on the screen and in the cache. An answer is due from every connected
server that knows the account, and from the mailbox as long as this account has other devices. Once
everything has been answered without a removal, what was read counts as verified before one that is
heard of later. So it does 60 seconds after it was read, by a clock of the computer that never
jumps. Otherwise a server that never answers would keep everything early for as long as the client
runs, and a computer that the contact replaces honestly a month later would put the warning on all
of it. A message that came live keeps that: the warning is the same as if the removal had been
known, "It arrived afterwards."

Four things are not covered. A client that is closed between a message and the answer remembers
the message without a warning. So does one whose other server is not connected yet. A server that
answers after more than 60 seconds, because it is slow or because it wants to, has its answer count
only for what was read in the last 60: the messages before that stay without a warning, as with a
removal that was made later. A hostile server gains nothing by it, since it can keep the removal
back altogether. And on Linux that clock stands still while the computer sleeps, so the 60 seconds
go on when it wakes up.

A **delete** waits in the same way and for as long. What a removed device deleted is the server's
word, which hides a message and erases nothing. While the answer is due, a delete by another device
counts as that: the message is hidden, and nothing is erased. The row says "Message deleted" all the
same, since an answer is due for every contact after every sign-in and nearly always names no
removal. When it does name one, the row says "Removed by the server". Otherwise, or after the 60
seconds, the delete is the author's and the message is erased. And a message that is still early does not end "not
yet confirmed" of a contact from a key backup. It does once it counts as verified.

*What this costs:* people replace computers all the time, and after that the old messages have the
warning, although nothing is wrong with them:

- in **unencrypted rooms** and direct conversations that were never encrypted, every message that
  the old computer signed, for every reader, at the latest after their next start. That includes
  #general.
- in **encrypted conversations,** for everybody whose computer did not have the message before: who
  joined a Full history room later, a new computer of an account that was there, and somebody who
  used **Delete messages from this device…** or lost a cache file.

*Why all the same:* the first version of MD3 had only a line in the message's menu where the server
dated the message before the removal and nothing remembered it, so that people would not get used to
warnings. But then the server chooses who is warned. With the stolen device's key it can write a
message today and give it an earlier date, and nobody who reads it there would see a warning.
*In an encrypted room* the epoch looks like a better witness than the date, because the log and not
the server says who was there at that time. A rule was tried on paper: the mark only for those whose
computer was in the log at the message's epoch, the menu's line for those who joined later. It fails
for the same reason: the server also chooses where a message stands. It can put a new one with an
old epoch and today's date at the bottom of the room, and everybody who joined since then would see
it without a warning. The epoch only narrows what the thief can still sign: never something in an
epoch after the log has shown the removal.

What else follows for such messages:

- **The account key of a locked account** (section 4.2) is the exception: until MD3 it signed
  everything, and a mark on every old message would teach people to ignore marks. Such a message is
  shown without one, and a quiet line in its menu says "Signed with the account key that Alice used
  before 3 March". It gets the mark if it arrives live, or if the server itself does not date it
  before the removal. This holds in every kind of conversation. In an encrypted room it needs an
  epoch at which the log had the account key's own entry as active, like every other device's
  message.
- **What the message cache has is not judged by the log again.** After a damaged log was truncated
  (#196), the same version numbers belong to other entries.
- **A report** (#267) of such a message always names the device. Whoever handles it may not be in
  the room and then has no log to ask, so there it stays with the device lists.
- **For a device of the user's own** the mark says "a device that you removed" and "whether you
  wrote it".
- **An edit** in an encrypted room names an epoch of its own, and goes by that one. **A delete**
  names none, so the log says nothing about it.
- **A delete signed by a removed device** counts as the server's word (F1's rule: hidden, and erased
  a week later), since it takes something away and nobody can say when it was signed. **In
  conversations that the cache does not keep** the server's date decides: a delete from before the
  removal stays "Message deleted". One that arrives live, or that the server does not date before
  the removal, is the server's word.
  - *Why:* otherwise every old delete of a replaced computer would read "Removed by the server"
    after the next start. The cache has nothing there that such a delete could erase.
  - *What this gives up:* a hostile server that also has the stolen device's key can pass off its
    own removal there as the author's.
  - A deleted direct message no longer says whether it was encrypted. So the conversation decides:
    once this client has sent or opened anything encrypted in it, a removed device's delete there is
    the server's word.

### 5.6 What contacts keep and see (D11, D12)

The key store gets a new format. A pin holds the account key, "verified", the merged devices, the
newest lists and those that a current bundle names (section 10.5), the names of the others, the
names it waits for with the devices that gave them (section 5.5), and per device the hash of its
ML-KEM key, as today. What a client learns on one server it uses on all:
lists belong to the account key, which is the same everywhere.

- **A renewed encryption key** of a device on the list replaces the old one in the pin, without a
  notice, and "verified" stays (FS D18). Until MD2 it cleared "verified". MD2 changed that, because
  MD5 already renews keys (section 10.5). As before, a bundle with another key and a `createdAt`
  that is not later than the pin's is refused, now for each device: otherwise a server could bring
  back a key from before a change.
- **The merged devices are stored themselves,** not made again from the newest lists after a start.
  Above 64 devices the result of merging depends on the order in which the lists came, and of more
  than 256 newest lists only 256 are kept. A removal could be forgotten that way. Only the owner of
  the account key can get an account there. The server's `user_devices` rows are not made again
  either.
- **The safety number does not change**, and neither does "verified". It says "this account key is
  Bob's", and only that key can add a device. That is the reason behind the maintainer's decision
  for FS D18, too.
- **A line in the direct conversation**, grey and small like a join message: "Bob added a device.",
  "Bob removed a device." The key dialog lists the devices with their dates: "3 devices: since May
  2026, since 3 January 2027, …". There is no warning colour and nothing to confirm. Contacts can do
  nothing useful with a warning, and people learn to click warnings away. An account's first list
  and the account key's own entry are not announced. A device that takes the account key's place has
  other words (#453, 12.1). A device whose date is from before this client
  knew the account without it stands where the client heard of it, with the date: "Bob added a
  device, dated 2026-03-03." (#442, 12.1).
- **The client does not show which device a message came from.** The information is there for
  anybody who looks for it (section 9.2), but showing it would tell people when a friend is at work.

**The user's own devices** say it loudly. Any device that sees a new one it did not add itself shows
a notice until it is answered: "**A device was added to your account** on 3 January at 14:12: Laptop
(Linux). **It was me** · **Remove it**". Names travel between the user's own devices from MD6 on
(section 11.4). An own device whose name is not known is called "A device without a name".

**Digests at sign-in** (protocol 43). Today's digest covers one bundle (`encryptionKeyBundleDigest`,
`common/e2ee.odin:669`). The new one covers the whole account:

```
SHA-256("haychat-e2ee-key-digest-v2" || account key
        || n (2 bytes) || the n merged entries (48 bytes each), ascending by device key
        || m (1 byte)  || today's digest (32) of each active device with a bundle, by device key)
```

It covers the merged entries and not the lists' hashes. Two sides that know the same devices through
different lists therefore agree. A sign-in costs as much as now, and one comparison finds a new
device, a removal or a renewed key. As today, the digest only decides whether to fetch, and proves
nothing. It covers `createdAt`, which the answer no longer names, since there is one for each
device. So a bundle with the same keys that was signed again, for instance after a restored backup,
costs each contact one fetch. The contact then keeps the new `createdAt` and says nothing.

## 6. Sign-in and the server

### 6.1 The handshake (D19)

| Step | Today | New |
| --- | --- | --- |
| `ClientHello` | Identity key | The **device key**. On a one-device account it is the same key. |
| `ClientAuthRequest` | Signature, `registering` | Also the account key and `renameAccount` (below), all under the device's signature, `registering` too |
| Server | Looks up `users.public_key` | Looks up the account by the account key, then the device |

`ClientAuthRequest` is readable on the network (#290), so nothing more is in it. The first draft had
the names of the client's newest lists and the sign-in number there as well. Both would tell an
observer something: that an account has several devices, when one was added or removed, and how
often this one signs in. They are exchanged after the sign-in instead, sealed.

> **Since protocol 56** (#290, `docs/plan/2026-12-30-private-sign-in.md`) the device key and all of
> `ClientAuthRequest` are sealed. Nothing else of this section changed.

What the server answers:

- **Known, active device:** `ServerAuthSuccess`, with the names of the account's newest lists on
  the server and the sign-in number (section 10.1). Client and server then send each other the lists
  they lack.
- **A device key it does not know for this account:** `ServerDeviceListRequired`, sealed like every
  answer to a sign-in since protocol 46 (#290). **The answer is the same whether the account exists
  or not.** The session may send only its lists. If they are
  valid and the device is active in them, it goes on: a known account is signed in, an unknown one
  goes to registration. Otherwise there is one refusal for every case. The only exception: if a
  valid list of a known account would make a sixth active device, the refusal contains the account's
  lists (section 11.1). Only the holder of the account key can get that far. This is how a restored
  backup, a copy that became a device and a server that was offline during a change all get in, with
  no special path.
- **Removed device:** `ServerDeviceRefused` with the reason and the lists that say so, sealed, and
  the server closes. The client checks them, shows "This
  device was removed from the account" and does not try again, as after a ban. Only the holder of
  that device's private key gets this answer.
- **Unknown account, and the device key is the account key:** registration as today. An invite code
  or a sign-up request creates the account with its list and this device.

So nobody can find out with a public key alone whether an account exists on a server. Today that
needs the private key, and it stays that way.

**Lists that a session brings are stored before the server decides about its device,** also if the
device is then not let in. This is on purpose, and harmless. Only the account key can have signed
them, so whoever carries them says nothing of their own (section 5.3), and a removal among them has
to count at once. A device that stays unknown gets the same answer as without them. For an account
that does not exist, there is nothing to store them with: they are stored with the new account, in
the same transaction, and the *stored* lists decide whether this device belongs to it. If it does
not, because the lists together name more than 64 devices, the account is not made.

**The length of the answer shows something** (#290). It is sealed, but `ServerAuthSuccess` is longer
than `ServerDeviceListRequired` or `ServerDeviceRefused`. So whoever watches the network can tell
"this server knows this device" from "it does not, or it refuses it". They can already tell a
sign-in that succeeded from one that failed, by its length and by what follows. New is only that
they notice when a computer is new to its account. They do not learn how many devices there are.
Protocol 56 pads every answer, so that only `ServerDeviceRefused` with long lists still stands out
by its length. What follows the answer still tells whether the sign-in worked.

`HAYCHAT_ADMIN_PUBLIC_KEY` stays an account key. The operator changes nothing.

A network observer sees the account key and the device key in the handshake. Today they see the
identity key. The lists are only sent encrypted.

**The name.** The client asks for a new name only when the user has changed it on that device since
the last sign-in there. That ends the renaming back and forth of section 1.1.

### 6.2 Limits

Everything that counts per session or per account today stays that way. Five devices of one account
share the account's quota and its limits per account.

A session that got `ServerDeviceListRequired` has no account yet, so it counts as a *registering*
session: at most 64 of them on the server (`REGISTERING_SESSIONS_MAX`,
`common/registration.odin:85`) and the same share of them per address (#105,
`HAYCHAT_REGISTRATION_IP_*`). The handshake limit (#258) applies before that. It may send at most 3
packets with lists and is closed after one minute.

That has a price. An unknown device that says nothing keeps one of the 64 places for 60 seconds, and
making one needs no more than a fresh key pair. Somebody with many addresses can fill all places,
and then nobody new can register, and no new device can sign in, until they stop. Devices that the
server knows are not affected. The same is possible today on a server that needs an invite code,
where a silent session keeps its place for 10 minutes. The limits per address are what stops it.

F0 limits how often an account may publish a *changed* key bundle: 10 at once, then one a minute
(PR #279, 7.1). **From MD2 on this counts per device,** in one place for both ways to publish. Per
account it would not be enough: after a removal every remaining device has to publish new keys at
once, and two removals in a row could use up the ten and leave a device without a bundle. For the
same reason a publish that a removal forces costs nothing, and neither does one that is not stored:
the account's other devices can send a device's old bundles too.

A sign-in number can be confirmed once in a session, since each confirmation is a write. Lists can
be fetched 60 times at once and then once a second.

### 6.3 The migration

Sketch, as tried (section 1.3). `key_id` is F0's column. What MD2 merged is the migration `devices`
in `server/database_migrations.odin`. It differs in a few points:
times are `NUMERIC(20, 0)` with 0 for "not removed", because a list's times are 64-bit numbers
without a sign and a `BIGINT` would refuse the upper half of them; the number that a device has
confirmed is `sign_in_confirmed`; a stored key that is not 32 bytes long gets no device, so that a
damaged row cannot stop the server's start; and a tag does not have to be unique, since merged
lists may contain a pair (section 5.2).

```sql
CREATE TABLE user_devices (
  id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  device_key BYTEA NOT NULL CHECK (octet_length(device_key) = 32),
  device_tag BYTEA NOT NULL CHECK (octet_length(device_tag) = 8),
  added_at BIGINT NOT NULL DEFAULT 0, removed_at BIGINT NULL, last_seen_on DATE NULL,
  sign_in_given BIGINT NOT NULL DEFAULT 0, sign_in_accepted BIGINT NOT NULL DEFAULT 0,
  UNIQUE (user_id, device_key), UNIQUE (user_id, device_tag));
CREATE TABLE user_device_lists (
  user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  list_hash BYTEA NOT NULL CHECK (octet_length(list_hash) = 32),
  list BYTEA NOT NULL CHECK (octet_length(list) BETWEEN 155 AND 3179),
  stored_at TIMESTAMPTZ NOT NULL DEFAULT now(), PRIMARY KEY (user_id, list_hash));
-- every account's key is its first device; a trigger does the same for new accounts
INSERT INTO user_devices (user_id, device_key, device_tag)
  SELECT id, public_key, substring(sha256(public_key) FROM 1 FOR 8) FROM users
  WHERE public_key IS NOT NULL;
-- one key bundle per device instead of per account
ALTER TABLE user_encryption_keys ADD COLUMN device_id BIGINT
  REFERENCES user_devices(id) ON DELETE CASCADE;
UPDATE user_encryption_keys k SET device_id = d.id FROM user_devices d WHERE d.user_id = k.user_id;
ALTER TABLE user_encryption_keys ALTER COLUMN device_id SET NOT NULL,
  DROP CONSTRAINT user_encryption_keys_pkey, ADD PRIMARY KEY (device_id);
CREATE UNIQUE INDEX user_encryption_keys_named ON user_encryption_keys (user_id, key_id);
```

- **`user_devices` is only a copy** of what the lists say, for the server's own statements. The
  lists are the truth, and only they are given to clients.
- **One key belongs to one device.** F0's name says which key pair a wrap is for, not which device,
  and that is right: when an account is locked, the computer gets a new device key and keeps its
  encryption key (section 4.2), and every wrap stays good, and so do the *keys* in every contact's
  pin. With the device key in the name, all of them would be outdated at that moment. In return two
  active devices of an account must not have the same key. No client does that: a copy makes new
  keys when it becomes a device, and so does a restored backup (sections 10.2 and 10.4). The server
  refuses a bundle whose key another **active** device of the account has now ("This encryption key
  belongs to another device"), and the client makes a new one. It also refuses other keys than the
  device has if they are not newer by `createdAt`, as contacts do (section 5.6). Otherwise another
  device of the account could bring back an old bundle, and nobody could write to the device.
  Whoever seals and finds two devices with one key makes one wrap for both: F0's envelope refuses a
  pair twice, and one member could otherwise stop everybody's envelopes in a room.
- **Locking needs the new bundle at once.** The bundle that contacts have at that moment is signed
  by the account key, which the locking list removes as a device. A contact who learns of the list
  can no longer use it, and encrypts nothing for the account until it has the bundle that the new
  device key signed for the same encryption key. So the client sends both in one packet
  (`ClientStoreDeviceLists` with `bundle`), and the server stores the list and then the bundle in one
  transaction. The other way round it would refuse the bundle, because the account key's device still
  had the key. The packet has to contain every list that the bundle names.
- **Storing a list** is one transaction: insert the list, add its devices, set `removed_at` where it
  was empty, and never clear it. For a removed device it deletes the key bundle. For every encrypted
  room it writes `SetDevices` (section 8.1), the way a ban removes an account from its rooms today
  (`databaseRoomLogRemoveBanned`, `server/database_room_log.odin:936`). Then the router ends the
  device's sessions and sends `ServerUserDevicesChanged` to everybody who can see the account.
- **Before MD5 there was nothing to store** (D36). MD2 to MD4 built all this, but the server refused
  every list until protocol 57. One constant decided it, which only the tests and the live proof
  switched on. So no message could go to a second device before every part knew devices, and MD1 to
  MD4 could be merged one by one. MD5 has removed the constant and the refusal.
- **Two rules that PR #279's restored backups depend on** (its section 9). Both are part of this
  plan, from MD2 on:
  1. *A device also gets the wraps that were made for older keys whose names it lists* ("Which wraps
     a device gets" below).
  2. *A removed device's wraps stay stored until retention deletes the messages, and are never
     handed to that device again* (the next point).
- **A removal deletes no wraps.** A computer restored from the removed one's backup may still need
  them (section 10.4), whichever of the two happens first. The removed device gets none of them from
  that moment on, because it cannot sign in. The server keeps them until F5's retention deletes the
  messages. Until then somebody who has the stolen device *and* the server's database can open them.
  That is no more than the device itself could open before it was removed.
- **Which wraps a device gets** (D38). Its own, if there is one. Otherwise a wrap of the same
  account for a key whose name the device has told the server after sign-in: `ClientHeldKeys`, at
  most 16 names. These are old keys it holds for opening only: the key that all copies of a profile
  shared before MD5 (section 10.5), or the keys from a backup. The names are already known to the
  server.
- **PR #279's marks** have a `device_id` that is 0 until now. Whichever comes later empties both
  tables and adds the foreign key, and the clients report their marks again (its section 6.2 has the
  reason). F1 was not merged when MD2 was built, so that is F1's: its table can refer to
  `user_devices` from the start.
- **`last_seen_on` is a date without a time.** The user's own device list shows it. More would be a
  log of when somebody uses which computer.
- The account's own rows and everything that refers to `users.id` stay as they are.

## 7. Envelopes and direct messages

### 7.1 One wrap per device

**The envelope is F0's version 3, and there is no further version.** PR #279 has taken over the two
things that several devices need (FS D36): every wrap begins with the account and the name of the
key it was made for, and the signed core names the wraps by the root of a hash tree. It also has a
commitment to the message key (FS D39), which came later and is why the sizes here are 32 bytes
larger than those measured in section 1.3. Both documents describe the same bytes. The layout, the
paths and how the server stores the leaf hashes are in section 7.1 there and not repeated here; in
short:

```
Envelope version 3
  core   193 bytes and the ciphertext (465 for a short text): version, kind, KEM algorithm,
         ephemeral key, number of wraps, root of the tree over all wraps, commitment to the
         message key (32), nonce, ciphertext, signature
  wrap   1152 bytes: user ID (8), key name (8), ML-KEM ciphertext (1088), sealed message key (48)
  order  ascending by user ID, then key name; no pair twice
  tree   RFC 9162, 2.1.1: SHA-256(0x00 || wrap) for a leaf, SHA-256(0x01 || left || right) above
```

**This is final for this plan. F0's wrap needs no device ID and nothing else.** The name tells
devices apart, because it belongs to one device's key, and the server's index allows a name only
once per account. The device's signature (section 5.4) and the log's hash (section 8.1) are outside
the envelope's bytes: they change what is signed, not the layout. A recipient gets the core, its own
wrap, the wrap's position and the hashes from there to the root: 32 bytes for each doubling, at most
288 with 500 wraps.

What this plan changes about it:

- **The signature** is made by the device, in the wrapper of section 5.4. Whether an envelope is
  signed that way is told by the payload's `signer` (section 5.4). The bytes under the signature are
  different in the two cases, so nobody can pass one off as the other.
- **One account may have several wraps.** F0's check "names a current key of that account" already
  allows it (FS D30).
- **From MD3 on for direct messages and MD4 on for room and voice keys,** the server accepts new
  envelopes only in version 3 with a device's signature. Older ones stay readable, as before.
- **The limits:**

| Constant | Today | New | Why |
| --- | --- | --- | --- |
| `SEALED_ENVELOPE_MAX_WRAPS` | 100 | 500 | 100 members with 5 devices |
| `SEALED_ENVELOPE_MAX_BYTES` | 128 KiB | 640 KiB | 500 wraps and the largest core are 584,145 bytes |
| `SEALED_ENVELOPE_CORE_MAX_BYTES` | 12 KiB | 12 KiB | The largest core is 8,145 bytes |
| `SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES` | 16 KiB | 20 KiB | 10 wraps and the largest core are 19,665 bytes, too much for today's limit |

- **Large envelopes are uploaded in parts.** 576 KB in one piece on the control channel would hold
  up everything behind it: 4.6 seconds at 1 Mbit/s, for chat and voice control too. So above 28
  wraps the first packet carries the core and all leaf hashes (at most 16 KB more), and the wraps
  follow in packets of at most 28 (32 KB). Other packets go in between. The server checks signature
  and root with the first packet and every wrap against its hash when it arrives, so the wraps may
  come in any order. One upload at a time per session; one that stands still for 30 seconds is
  dropped.
  - *Voice keys,* which the server never stores, are passed on wrap by wrap, devices in the call
    first. If the upload is cut off, the speaker sends a new key, and a listener who got no wrap
    asks for one (`ClientRequestVoiceKey`).
  - *Room keys* are stored and passed on only when every wrap is there and F0's check has accepted
    them all, in one step as today. A sender uses a chain only after that
    (`client/room_chains.odin:23-25`). So a chain whose upload was cut off is never used, and the
    client starts a new one.
- **Sealing** more than about 100 wraps moves to a worker thread, because the interface has 16 ms
  per frame.

*Rejected:* **one key per account, shared by its devices** (Keybase's per-user key). The envelopes
would stay small, but every device would hold the same private key. It would have to be renewed and
passed on at every removal, and the weekly rotation would again need one device to be in charge. **A
signature per wrap:** it would need more bytes and one signature per device.

### 7.2 Direct messages (D16)

- The sender seals for every active device of the contact and for **its own other devices and
  itself**. That is how the laptop shows what was written on the desktop.
- F0 still stores a direct message in one piece. MD3 splits it: the core and the leaf hashes with
  the message, each wrap in `direct_message_wraps(message_id, device_id, position, wrap)`, whose
  bytes begin with the account and the key's name. The edits' wraps have a table of their own.
  History pages, live messages, the conversation list, message sync (FS F2) and edit histories carry
  the core and one wrap with its path, which the server computes. One device downloads 1.65 KB per
  short message instead of 2.8 KB today, so a page of 50 shrinks from 138 to about 83 KB. The server
  stores about 1.2 KB more per extra device.
- **A device that is missing.** The server compares the wraps with the keys that it has of both
  accounts' active devices. If a wrap names another key, or a device with a key has none, it stores
  nothing and answers with F0's `ServerSealRefused`, and the client fetches, checks and seals again,
  three times at most (`SEAL_TRIES_MAX`). So a device that was added a minute ago gets the next
  message. In rooms the epoch does this. *An earlier version* let the message say which lists the
  sender knew. Comparing the keys says the same without telling the server more, and it also catches
  a renewed key.
- **A refusal never adds a key.** Who gets a wrap is the sender's decision alone, from lists that
  the sender's client checked itself. A refusal only makes it fetch and check again.
- **A key left out on purpose.** The sender may know more than the server, for instance a removal
  that a server lost with a restored database. The server would then miss the wrap of a device that
  must not get one. So the request names the keys that were left out (`leftOutKeys`, at most 10),
  and the server takes the message without them. It does not store the names and passes them on to
  nobody.
- **After a restored database** two things meet. The sender's client gives the server the forgotten
  list back at its sign-in, and from then on the honest server hands out no key from before the
  removal (section 10.5). So the message is not sent to anybody until a device of the contact has
  signed in with a new key. Until MD5 it goes back to the draft with "The server is not providing
  Bob's key"; MD5 has the better text of section 10.5, and lets it wait. It waits from the sign-in
  on, before the server has answered about Bob (#445).
- **A device without a usable key bundle** gets no wrap. It shows the row with "This message was
  written before this device could receive it".
- **Messages from before MD3** stay in one piece, with their two wraps. They open with the key that
  all copies of the profile had then (section 10.5).
- **Older keys.** A device names the older keys that it still has (`ClientHeldKeys`, good for the
  session), and the server gives it the wrap for such a key where it has none for the device itself
  (section 6.3). MD3 has the server's part; the first client that sends it is MD5's, with a restored
  backup.
- **Messages to yourself** stay refused. They would now make sense as notes, but that is a feature
  of its own.
- Edits are the same envelopes. Any device of the author may edit or delete, also a message that
  another of their devices wrote. The server checks the account, readers check the signature against
  the account's devices.

## 8. Rooms and voice

### 8.1 The member log (D17, D32 to D35, D40)

Members are accounts, as today. The log also has to say, provably and at the same version for
everybody, **which devices** count. A new kind of entry does that:

- **`SetDevices`** names an account, its account key and a list hash. The *server* writes it,
  unsigned, in the transaction that stores the list, in every encrypted room where the account is a
  member or manager. It needs no signature: the list it names is signed by the account key, and an
  entry for a list that does not exist is useless. It is the same idea as today's unsigned `Remove`.
  The exact bytes are in section 18.2.
- **It is a new log version, so a new epoch.** Everything that happens today when a member leaves
  then happens by itself: new sender chains, new voice keys, and the server refuses messages of the
  old epoch.
- **The devices of an account in a room** are the merged lists that the log has named so far. All
  members therefore agree on them at every version. If an account has two newest lists when it is
  added, the server names the second one in a `SetDevices` right after the `Add`, if it says
  something new.
- `ServerRoomLog` brings the lists that its entries name, so the log can be checked in one go.
- **How often?** Only a list that says something new: it has a device that the log lacks for this
  account, or a removal that the log lacks. **Any other `SetDevices` is invalid,** for everybody who
  reads the log (what that means for more than five active devices is in section 5.3). Without this rule the server could repeat one list for ever, and each time
  everybody would need new keys. It has to be there from the first entry on: added later, it would
  make stored logs invalid. Other *times* for known devices say nothing new. Nor does an account's
  first list if it has only the account key, which is the only device without a list as well, so
  MD5's first lists start no epochs. An account thus causes at most 128 new epochs per room in its
  whole life: 64 devices added and removed. That is the most that somebody with the account key can
  do to a room this way. An account in 50 encrypted rooms causes 50 entries per change.
- **A device that the log can never have.** The log keeps 64 devices of an account, too, and which
  ones depends on the order in which its entries named the lists. A device beyond them is
  `UnknownDevice` for every reader. The server has nothing to write then, because the list says
  nothing new to a full log. A client whose entry or message is refused as `UnknownDevice` fetches
  the log and signs again, but only as long as the log has grown in between. If the server wrote no
  `SetDevices`, the client gives up with an error: "This device cannot take part in this room.
  Alice's account has used up its 64 devices here." Without this it would sign again without end.
  MD4 builds and tests it.
- **Two devices make the same change at the same time.** Alice removes the laptop on her desktop and
  on her phone, before either has heard of the other. That makes two lists with two times. The
  server locks the room for each of them in turn. The first one makes the entry. For the second one
  there is nothing to write, so the server writes nothing. It asks before it writes
  (`RoomLogDeviceState_needsList`, the same check as the reader's), so nobody ever gets a refused
  entry. The list itself is stored or refused by the rules of section 5.3, as if there were no
  rooms. **All of this is success for both devices.** A client never waits for *its own* list or for
  an entry that names it. It looks at the state:
  - On a server the removal is done when the lists that the server has contain it. A refused list
    comes back with the one that contains it. The client learns that one, and what it signs from
    then on names it. If the server had refused its new bundle or a message for the name of the
    refused list, the client signs that again.
  - In a room it is done when the log no longer shows the laptop as active, whichever list brought
    that. The wait below ends the same way (`RoomLogDeviceState_awaitsRemoval`).
  - The undo that both offer ("Take out Mallory") goes the same way: the second `Remove` is refused
    for its version, the client reads the log, and Mallory is gone.

**An entry counts if the log showed its signing device as active at that version** (D32). This one
rule holds for everybody: members, the server, and somebody who reads the whole log years later. All
who have the same log agree on who is in the room. In particular, a member who already knows that
the device was removed accepts the entry too. (The first draft let each member decide: "Alice's
removed laptop added Mallory. Accept this change?" Nobody could have known the answer, and the
members would have ended up with different rooms.)

**What a member does who hears of a removal** that the log does not show yet (D34):

1. The client **stops using its own chain and voice key at once**, because the removed device has
   them. It starts new ones and does not encrypt them for that device. It does not wait for the log.
2. It hands the list to the server (section 5.3). An honest server then writes `SetDevices` at once,
   if it did not have the list already.
3. It goes on at the version it was at. **At any later version it writes nothing while the removed
   device could still sign something in this room.** That is over when the log shows the removal, or
   when Alice is neither member nor manager at that version: then none of her devices can sign
   there, and the server has no `SetDevices` to write. If somebody adds her again with an older
   list, the server writes `SetDevices` right after it, unless the log had shown the removal before
   she left. The wait also holds when the later entry was signed by the removed device: the entry
   counts, but nobody who knows better encrypts for the person it added before the matter is
   settled. A client that reads the log for the first time has no earlier version, so it waits.

**What the account's own devices do** (D33):

1. After "lost or stolen" the client asks her once about all rooms: about everybody the laptop ever
   let in who is still there, about everybody whom those people let in, and so on. "Laptop added
   **Mallory** to **#plans** on 3 January. **May stay** · **Take out**", and above the list "**All
   of these may stay**". The dates come from the entries, so the laptop wrote them itself, and the
   dialog says so. If the device was not lost, it asks nothing.
2. Her other computers get the answers as an own-device message (section 11.4), and the latest one
   counts. Such a message is accepted only if its signature names a list in which the laptop is
   removed. Otherwise the laptop could send the answers about itself in advance. Without one they
   ask her too.
3. Until Alice has answered, and every undo and the `SetDevices` are in the log, **her devices write
   nothing in that room** and give out no keys there.
4. If the undo is not in the log within a minute, the client says so: "The server does not remove
   Mallory from #plans. You are not writing there until it does. Tell the others another way:
   **Write to the 6 members**" (a direct message to each). If only a manager can do it: "Only a
   manager can remove Mallory from #plans. You are not writing there until one does."
5. **She can change an answer at any time.** Otherwise she could be silent in a room for good: "Take
   out" may wait for a manager who does not exist. So both messages in item 4 have the button "**Let
   Mallory stay**", and so has the grey line below on her own computers. With it she can write there
   again. The dialog says it above the answers: "Until everybody you take out is gone, this computer
   writes nothing in that room. You can change your answer later." (As built it says that "May
   stay" can be changed later, and that "Take out" happens at once where she may do it.)

| The laptop signed | Undo |
| --- | --- |
| Add | Remove. Alice signs it if she is a manager. If not, the server may help (below). |
| AddManager, SetAccess | Remove and RemoveManager, or SetAccess with the earlier value; only as a manager |
| Remove, RemoveManager | Add or AddManager again. In From join rooms the person has missed what was written in between. |
| Leave, or Alice's own RemoveManager | Another manager has to add her again. The dialog says so. |
| AddManager for Mallory, who then removed Alice | Only another manager can repair this, or an admin by a ban, which takes away both (`databaseRoomLogRemoveBanned`). Taking Mallory out as a member is not enough, because a manager can add themselves again. Alice's client offers "**Write to the 6 members**". |
| Add for Mallory, who then let in others | The same undo for each of them, but only by a manager. |

**When the server helps** (D40). Without being a manager, a member may not remove anybody. So the
server writes its unsigned `Remove` at Alice's request only for a person whose `Add` *the removed
device signed for Alice's account*, and only if the server received that entry after the day that
Alice named in the removal dialog ("Since when might somebody else have had it?", section 12) **and
at most 90 days before it stored the removal**. It goes by its own clock, not by the date in the
entry. If she does not know the day, for anybody who was added earlier, or for anybody else, a
manager has to do it. Nobody can check the day that she names. Without the 90 days a member could
call their own laptop stolen "since last year" and throw out everybody they ever invited from it.

**Everybody in the room sees** one grey line for each person the device let in: "Mallory was added
by a device that Alice has removed since." It appears as soon as the reader's own client knows of
the removal, whether the log shows it or not. It asks nothing.

**Different logs for different members** (D35). Today a server can show two members logs of the same
length with different entries, and nobody notices (section 1.1). Then a message from Alice's desktop
would prove nothing about the log that Bob sees. So the envelope of a sender chain, a forwarded
chain and a voice key carry `logHash` (32 bytes), the hash of the log entry at their version, and
the signature covers it. A reader who has another entry at that version, under a valid signature,
knows that the server has shown them different logs. The room then fails for this client as it does
today after a rewritten log: "This room's member list was changed on the server". Truncating a
damaged log (#196) already deletes the envelopes of the versions it takes away, so an honest repair
does not set this off.

**The real limit of all this** is the one in section 3: a reader whom the stolen device added stays
until something that Alice's devices write in that room reaches a member, or, if she was taken out
of the room, until a manager acts. The model of section 1.3 found no other way, and each of the
rules above is needed for that.

**What waiting costs.** A server that never writes `SetDevices` stops the room for every member who
has heard of the removal, as soon as the log grows. Their messages stay in the queue, and after 30
seconds the room says: "This server has not recorded that Alice removed a device. Your messages wait
until it does." A server that wants to stop a room can do that anyway, by refusing messages. What is
new is that a *mistake* in the server could do it. So the server repairs itself: before it appends
any entry, and once at every start, it asks for each list it has whether it says something new in
that log, and writes what is missing. **It also does so after a lost database connection** (#276),
because the answer to the request that stored a list may have been lost with it. It then reads the
device lists again, as at a start, ends the sessions of devices that they remove, and sends
`ServerUserDevicesChanged`. Members who wait for an entry of the log hear of it at the same moment:
every session gets fresh room lists then, and a client fetches a log whose version there is higher
than its own. *What stays:* a manager who is not a member gets no such list, and hears of the entry
only when the server refuses their next one for its version. That costs them a second try. A log
that was truncated gets its `SetDevices` entries again in the same transaction
(`ClientAdminTruncateRoomLog`; after `deploy/sql/truncate-room-log.sql` at the restart that the
script asks for). A room with a damaged log refuses everything already today. A `[RoomLog]` line
names the room.

- Format 1 entries stay valid before the log's first format 2 entry. They are signed by the account
  key, which was the only device.

*Rejected:* **the client writes a signed `SetDevices` into every room.** It would have to be online
for all of them, and somebody who has just lost a laptop should not wait for that. **Not putting
devices into the log:** members would then disagree on whom a message is for. **Refusing every entry
by a device that is removed later:** the thief's and Alice's own entries look the same, and a member
who was added years ago would fall out of the room. **Going on after entries by the removed device
and waiting only after others,** as the review suggested: in the model members who knew then
encrypted 9,015 times for the thief's reader while the laptop could still sign. Waiting for both
costs an honest server one round trip. **Waiting until the log shows the removal, whatever else
happens,** as this plan had it before: a thief alone could then stop a room for good on an honest
server, by signing Alice's `Leave` before she removes the laptop.

### 8.2 Chains, requests, forwards (D17, D42)

| Today | With devices |
| --- | --- |
| A sender has one chain per room and run of the program | The same. A device that writes has its own chain. The author's *other* devices get a wrap like everybody else. |
| A new chain starts with a new epoch, and by age and number of messages | Also at once when the client learns that any device of a member was removed (section 8.1). Several chains per epoch exist already. |
| Envelopes wrap for each member | For each device of each member that is active in the log *and* not removed in any list the sender knows, and whose bundle names every removal the sender knows (section 10.5), in one envelope |
| `ClientFetchRoomKeys` returns the account's wraps | The device's wraps (section 6.3, D38) |
| `ClientRequestRoomKey` goes to the sender's sessions | To the sending device. If it is gone or offline, to the author's other devices, which have the chain too. They seal it again under their own signature, and the envelope still names the device whose chain it is. |
| A request is answered for a member of that epoch | For a device in the log's set at that epoch, or, for the account's own devices and in Full history rooms, for any device active now. Never for one the client knows as removed. |
| Forwards in Full history rooms (protocol 20): one wrap for one member, the first copy wins | For all devices of the new member; the first copy wins per device. Also to another device of the forwarder's own account: the user's new computer gets everybody's older keys from the user's other one. |
| A bad copy is rejected (protocol 34) | Per device: one device's reject does not take the wrap from the others. If one wrap is for two devices because they have the same key (section 6.3), a reject is for both: the wrap opens for both or for neither. Whoever is asked then wraps again for that key. The server needs no note about it: the wrap that names the key goes, and a key without a wrap does not have the chain. |
| Unique `(sender, chain, index)` and `(sender, client message ID)` | Stay per account. Both are random per device, so two devices never collide, and a copy by another device is still caught. |

**A message belongs to its device's chain** (D42). Whoever can read a chain can also compute its
keys, so the key alone says nothing about who wrote: the signature does. Today a chain belongs to an
account, and that is all there is to compare. With devices, a removed laptop could write on the
desktop's chain, which nobody has a reason to drop. Therefore:

- **Every envelope names the sending device.** Its key (32 bytes) is added to the signed additional
  data of `"haychat-room-key-v2"` and `"haychat-room-key-forward-v2"` (section 18.2) and stands in
  the payload. The signature of the envelope is not enough: another device of the author, or in a
  Full history room any member, may have made it. Voice keys do not need this. Only the device that
  speaks makes them, and nobody passes them on.
- **The server checks it.** It keeps the sending device with each envelope. A chain that is new has
  to be signed by the device that it names. An envelope for a chain that is stored has to name the
  same one. And a message or edit is stored only if its device is the one of its chain: a sender
  uses a chain only once the server has it, so there is always one to compare with. With an honest
  server nobody ever sees a mismatch.
- **The reader checks it too.** Once a message has opened with a chain's key and the devices agreed,
  the chain belongs to that device for good. A later message on it by another device is refused like
  one with a bad signature.
- **An envelope that disagrees with the first message** is dropped and rejected, like one with a
  wrong key (protocol 34, #78), and the message stays. One of the two lies: whoever signed the
  envelope, or the device that signed the message. If the message were hidden instead, a dishonest
  member who forwards a chain with a wrong name could make genuine messages disappear for good.
  #78's bounds hold for both reasons together: for each chain and session at most 4 rejects, and 3
  more requests, after 2, 8 and 30 seconds.
- **What the reader sees meanwhile,** and after the last try: "Waiting for this message's key from
  Alice", as for every key that is not there. After the last try the chain is asked for once more
  whenever another member of a Full history room comes online, as today, and after the next start.
  From the fifth bad copy on the client only drops them. A dishonest member who keeps connecting
  anew can cause such single requests: each costs one small packet and gives the member nothing new.

**A message's device and the log.** The device has to be active in the log at the message's epoch,
which is the state after the entry of that version. The server checks it against the current version
when it stores the message, because it takes no other. A reader checks it for every epoch it reads,
so it needs to know for each device at which version the log named it and at which it named its
removal. The refusal works as for log entries (section 8.1): the client fetches the log and signs
again, as long as the log has grown in between.

*What the thief of a removed device can still do* together with a dishonest server: sign messages
for epochs at which the log had the device as active. Whoever has heard of the removal sees them
with the mark. Whoever has not sees them as Alice's, until anything signed by one of her devices
reaches them.

**The cost of a new chain** is the table in section 1.3. Most rooms are small. The extreme case is a
full room of 100 members with 3 devices each: a member who starts to write uploads 346 KB, and the
server sends out 562 KB. When a device is added or removed there, everybody who writes afterwards
starts a new chain: ten writers upload 3.5 MB together. That is acceptable for something so rare.
After a removal it can be twice as much, if a member hears of it before the log shows it.

### 8.3 Voice and video (D18)

- **One voice session per account stays.** Being in a call on two computers at once makes echo and
  no sense. Joining on the laptop takes the call over from the desktop, as today.
- **Voice keys** are sealed for every device of every *other* member, also those not in the call. A
  member who joins from any device can then listen at once. The alternative, sealing only for those
  in the call, was already rejected in `docs/plan/e2ee-voice-design.md` (every speaker would have to
  react to every join). Voice keys are never stored, so the size costs bandwidth only: 346 KB per
  speaker every 30 minutes in the extreme case above.
- **After a removal** each speaker who hears of it makes a new voice key at once, with the next
  generation number, also without a new epoch. As at a new epoch today, the old key is not used
  again, so the speaker is silent until the listeners have the new one (`State_voiceE2EELogChanged`,
  `client/voice_e2ee.odin:809`). With the upload in parts (section 7.1) those in the call get theirs
  first: about 50 KB for a full room with 30 devices in the call, 0.4 seconds at 1 Mbit/s. The 10
  seconds of grace (`VOICE_EPOCH_GRACE_SECONDS`) are for *hearing* others who are slower; they need
  not grow.
- **Memory on the server.** The router keeps the latest voice key envelope of each participant
  (`VoiceStoredKey`, `server/voice.odin:75`). With 100 speakers in one room and 5 devices each that
  is 57.6 MB, for one room. With 10 people and 3 devices each it is 0.3 MB. So the router keeps at
  most 64 MB for all rooms together. Above that it first drops the wraps of devices that are not
  signed in. Such a device asks when it joins (`ClientRequestVoiceKey`, which exists).
- **The re-join after a lost connection** compares the session's device and `device_id`. Until MD5 a
  copied profile has the same device key as its original, so `device_id` has to stay until then:
  without it, two copies would take the call from each other at every short interruption. MD5 has
  taken it away (protocol 57).
- **Whoever lacks a voice key gets one** (found by the live proof of MD4). After a removal the
  account's other devices sign their key bundles again, one after the other (section 10.5). A
  speaker who makes a new key before that has no wrap for them. So a speaker makes another one as
  soon as a participant's device has a key that the last one was not sealed for, at most every 10
  seconds, and a question that comes earlier waits until those are over. Before, the second question
  within 10 seconds was dropped, and since a listener asks once for each key, that listener heard
  nothing until the next change by time.
- **Video** uses the voice keys and belongs to the voice session. Nothing changes.

### 8.4 What building MD4 settled

Points that the sections above leave open or that turned out differently. The wire is in
`docs/protocol.md` (Rooms and voice with several devices).

**On the server**

- **It compares `logHash` too,** with its own log at that epoch, for room keys and for voice keys.
  Otherwise one dishonest member could send an envelope with a wrong hash, and the room would fail
  for everybody who opens it, as if the server had shown them different logs. A dishonest *server*
  can still let such an envelope through. It then only shows that something is wrong with it, which
  is true.
- **After a lost database connection** it does not know which answers were lost. It announces every
  account that stored a list during the outage or in the hour before. Until the next room list the
  router does not know the hash of the newest log entry either, and passes voice keys on without
  comparing it. The reader still does.
- **An append is finished without its sender.** If the client that sent an entry has gone when the
  database answers, everybody else hears of the entry all the same. A sender whose entry is refused
  hears of what the server wrote before it only as a member or manager.
- **Which lists a log has been compared with is remembered** (`room_log_lists`), also when a list
  said nothing new. A copy of the list is kept only if the log names it. A list of another account
  key than the log names is not remembered, because it is valid once the account is removed and added
  again. The server looks at such a room again at every start.
- **Log pages can end early.** An entry can bring a list of 3 KB, so a page ends with the entry that
  takes it over 128 KB. This also holds for what is sent to everybody after an append. The client
  fetches the rest.
- **Wraps from before protocol 49** name no key. Every device of the account gets them, because
  whoever holds the old key can open them, but only the account key's device can take one away.
- **Another device of the author may seal a chain again,** and any member may forward one. In both
  cases the envelope names the device whose chain it is, and the server compares that with the one
  it has.

**In the client**

- **A removed device's envelope is refused only for its log.** If the client knows that the signing
  device has been removed, a `logHash` that does not match rejects this envelope and asks again. It
  does not fail the room: the thief could otherwise end the room for everybody with one envelope.
- **A list in a log that the client does not have** is no failure. It fetches the log again after a
  pause. Every other error in a log stays final. If the server refuses a change because *it* lacks a
  list, the client uploads the list and sends the change once more.
- **A device that a log does not have, although the log is not full,** waits like one whose removal
  is missing. Only when the log has 64 devices of the account does the room say so, and to the user
  of that account it says "Your account has used up its 64 devices here."
- **A `SetDevices` shows no line** in the room. The grey line for a person whom a removed device let
  in is not shown if that device is the account key itself (section 5.4: locking marks it, and
  nothing has happened).
- **A member whose device list is missing gets no wrap** and asks for the key later, instead of
  stopping the sender.
- **A computer that starts waits as well,** if it knew of a removal before it read the log. The
  removal is in the key store, so a restart is no way around section 8.1.
- **Voice shows no warning, so it is strict:** a key by a device that this client knows as removed
  is not taken, and the ones it has are dropped at once. There is no row to put a warning on.
- **After a take-over the first frames may not open,** because they can arrive before the new
  device's key. They are dropped like frames that are too late.
- **Uploads:** at most two packets with wraps are on their way at a time, so chat goes in between. A
  voice key ends the upload of a chain, which starts again afterwards.
- **Sealing on a thread** starts above 100 wraps. When the result is there, the client compares what
  it was made from with the state, and throws it away if a member, a key or a device has changed.
- **Messages that are added from a backup** are held against the log's devices as well, like the
  ones that the server sends.

**With the message sync (#85 F2)**

The sync says of every message whether this computer is done with it, and later (F5) the server
deletes what every device is done with. So the question is always whether something that is still to
come could open it.

- **Done with it:** a message or an edit by a device that the verified log did not have at its
  epoch. The log does not change backwards, so no list and no key makes it right.
- **Waiting:** a device that the log had, or a list named by it, that is not known here yet, also if
  the server has nothing to say about the account; a log that stopped before an entry whose list is
  missing; an envelope without a wrap for this computer, or with a wrong key or device. After 24
  hours of being signed in the client leaves such a message behind. It then no longer holds up the
  others, but the server is not told that it is done with, and it is read again when the list or
  the key comes. What that means for F5 is in section 13.3, points 20 and 21.
- **A key store from before MD4 (format 8) keeps its cursors.** Until then only the account key
  wrote in encrypted rooms, so nothing that was judged before would be judged differently now.


## 9. Everything else that counts per account

### 9.1 Item by item

| What | With devices |
| --- | --- |
| Unencrypted rooms and messages | Work on every device as today, signed by the device |
| Attachments | Unchanged. The file's key is in the message. The quota, the upload limits and "remove my file" are per account. An interrupted upload can only be resumed by the device that started it, as today. |
| Read markers and unread counts | Per account, on the server. Reading on the desktop also clears the laptop. |
| Drafts, volumes, window and audio settings | Stay on each device |
| Presence | Online while any device is |
| Kick, ban, roles, restricted accounts, names | Per account. A kick or ban ends the sessions of all devices. |
| Verified marks and accepted key changes | Per device in the key store, sent to the user's own other devices (section 11.4) |
| Invite codes, sign-up requests | For the account key |
| Reports (#267) | The report carries the device key and the lists that the message names, so the admin's client can check it without trusting the server |
| Replay checks | Per account, as in section 8.2 |
| Message cache and sync marks of PR #279 | Per device (section 13.2) |
| The safety number | Unchanged |

### 9.2 Who learns what

- **The server** learns how many devices an account has, when each was added and removed, which one
  is online and which one sent a message. Today it could guess this from the sessions.
- **Contacts and members of shared rooms** learn the number of devices and the dates, and with some
  effort which device signed a message.
- **Nobody but the user's own devices** learns the names of the devices or their operating systems.

MLS has the same property (RFC 9750, 8.2.4). The user guide says it in these words. Whoever does not
want it uses one device. Two servers that compare their accounts can already see that somebody is on
both, because the identity key is the same everywhere. The common list adds nothing to that.

## 10. Existing profiles, copies and backups

### 10.1 Finding copies: the sign-in number (D22)

A copied profile has the same keys (and until protocol 57 even the same `device_id`). So the two have to be told apart by
what each has seen. At every sign-in the server gives the device a number, one higher than the last.
The client stores it in its key store for that server and then confirms it (`ClientConfirmSignIn`).
`ServerAuthSuccess` carries the new number and the last one that this device key has *confirmed*.

- If the confirmed number is higher than the one this client has stored, **somebody else has used
  this device's key in between.** The client sees that itself (`common.signInNumberToConfirm`). The
  sign-in still succeeds. The client stores and confirms nothing, so the other copy is not taken for
  one as well.
- A client that crashed before it stored a number has not confirmed it, so it is not taken for a
  copy. After the server's database was restored, the numbers are lower than the stored one. The
  client then goes on from its own, and the server takes any higher number.
- The first draft had it the other way round: the client showed its number in `ClientAuthRequest`,
  and the server compared. But that packet is readable on the network (section 6.1).
- The numbers came with MD2. Until MD5 the client only wrote a line to its log.
- A backup of the same account that is restored on the computer itself has an older number than the
  server has confirmed to that computer. The restored store keeps the higher one
  (`keyBackupKeepLearned`), and also the contacts' device lists that this computer has learned since,
  with everything else that a server could go back on (#367).
- *Rejected:* a random ticket instead of a number. After a restored database every single account
  would look copied.

This is a help for honest users, not a defence. A thief can copy the number as well. And the server
can claim it of anybody, so **the client must not do much on the strength of it** (10.2).

### 10.2 What a flagged copy does

**The first time, by itself.** If this profile still uses the account key as its device key, and the
account key is there in the clear, the client makes itself a device without asking: a new device
key, new encryption keys, a list with the account key's device and itself. It keeps the old
encryption key to open what was sealed to it before. It uploads the list, publishes its bundle,
signs in with the new key, and says once:

> **This computer is now a device of its own.** Your account is also in use on another computer.
> Both can go on using it. If you use HayChat on more computers, start it there once as well.
>
> **See your devices** · **The other one no longer exists**

After that the device key is no longer the account key, so **this can happen at most once per
profile**, whatever servers claim. A server that lies about it costs a user with a single computer
one entry on the list, which looks like a second device without a name. The second button removes
it.

**Every other time it asks,** and does nothing until there is an answer:

> **Is HayChat also running on another computer with a copy of this profile?**
>
> **Yes, make this one a device of its own** · **No, this is the only one**

- It goes on working meanwhile, since the sign-in has succeeded.
- **Yes** makes a new device, after the passphrase if the account is locked. **No** ends the
  question for this server for 30 days.
- From F4 on there is a second sign, which a server cannot make up: it refuses this device's new
  encryption key and shows a newer one, *signed by this very device key*, that this copy did not
  make (FS D19). Then there certainly is a copy. The client asks the same question and sends nothing
  encrypted until it is answered, because its keys are out of date.

**An old copy of the profile directory was put back**, for instance from a file system snapshot. It
looks the same and is treated the same.

**A device on the list that nobody has any more** can be removed from MD5 on, in Settings → Devices
or with the button above. In MD5 there is no passphrase yet, so a removal is tidying up and not a
defence: it frees one of the five places, and contacts stop encrypting for that device. The dialog
says "If somebody else has that computer, they can add it again. HayChat can only prevent that once
your account has a passphrase", from MD6 on with the button to set one.

### 10.3 The upgrade, step by step

Server and clients must have the same protocol version, so no old client is ever connected to a new
server.

| Situation | What happens |
| --- | --- |
| One computer | It updates and publishes a list with one device. Nothing visible changes. |
| Two copies, both in use | The first to sign in goes on as the first device. The other is noticed after a few sign-ins and becomes a device. Until then both use the same keys, as today, and both read everything. |
| Two copies, one updated | The old client cannot connect and says "This client and the server speak different protocol versions", as at every protocol change. When it is updated, it is the case above. |
| Two copies, one of them not started between MD5 and F4 | It becomes a device when it is started. It cannot read what was written between the first computer's first key change (section 10.5) and that moment (section 13.1). |
| The updated computer has already locked the account (MD6), then the old copy is updated | The old copy still has the clear account key, but the list says that this key is no longer a device. The server refuses it as a removed device. The client sees that it holds the clear account key itself, makes a new device key, signs a list with it, comes back in, and is then sent the locked copy, which it takes when the user says that they set it (#463). |

So nobody loses the account by updating in the wrong order. The account key in every old copy can
always sign that copy back in. It is the reason why upgrading is safe, and also why old copies on
lost disks are dangerous (section 3).

### 10.4 Key backups (#84, PR #278) (D23)

A backup contains the account key, or from MD6 on the locked copy of it. **Restoring makes a new
device.** It never takes the old device's keys back into use: with F4 two computers would then fight
over them.

The dialog asks one question after the passphrase: "**Is the computer this backup came from still in
use?** **No, it is gone** (it is removed from your account) · **Yes, keep both**". Neither is
preselected.

- The new device gets the settings, pins, verified marks and Full history room keys from the file.
- With PR #279's version 2 file it also gets the message cache.
- The old device's encryption keys in the file are kept for opening only, and deleted by the rule of
  section 10.5. With them the new device can read what was sent to the old one between the backup
  and the restore (section 11.2). Until F4 the file therefore also holds the older keys that a
  device keeps for opening. From F4 on it holds only the current one (PR #279, section 9).
- **"No, it is gone"** removes the old device only after the new one has fetched what was sent to
  it. Nothing depends on that order. If the user has removed the old device earlier, from another
  computer, the messages still come, because the server keeps the wraps (section 6.3).
- Version 1 files keep working. They have the clear account key inside the encrypted file.
- A backup made on *any* device can bring the account back.
- If the account key in the file is locked with another passphrase than the file, the dialog asks
  for that one as well.
- **Adding only the messages exists, and F1 brings it** (PR #279, section 9). If the file belongs to
  the account that is signed in, the dialog offers **Only add the messages this computer lacks**. It
  takes the messages and nothing else: no keys, no contacts, no settings. No device is made, and
  this computer stays the device it is. Each message's signature is checked against this computer's
  pins. One by a device that has been removed meanwhile is taken and marked, like the same message
  from the server (section 5.5); one that this computer already has unmarked stays unmarked. A
  message by a device, or with a list, that this computer does not know is left out, and the file
  never changes lists or pins. This is the way for a computer that slept through the first key
  change (section 13.1), and for one that was off for longer than the hold time.
- The other choice there, **Replace everything with the backup**, goes away from MD5 on for a
  computer that is an active device of that account. It would only make another device and use up
  one of the 64 places.
- **From MD6 on the file holds the account key only in its locked form,** and the device lists. It
  never holds a device's *signing* key. So whoever finds a file and its passphrase can add a device,
  which the user's other devices announce, but cannot act as an existing one.

**What a restored computer does not know.** The file is as old as it is. It may name devices of
contacts that were removed since, and a dishonest server could go on showing those old lists. So
after a restore:

- From MD6 on the client **encrypts nothing for up to a minute**, until the user's other devices
  have sent their contacts' newest lists, pins and verified marks (own-device messages, section
  11.4). It merges them; lists can only add to what it knows.
- If there is no other device, or none answers, it goes on with what the file and the server say,
  and each contact counts as **not yet confirmed** until a signed message made after the restore has
  arrived from them. The conversation says so in one line: "This computer was set up from a backup
  of 3 January. If Bob has removed a device since, it learns that with the next message from Bob."
  Writing is possible. Until then a removal that the server hides stays hidden, as for a contact who
  has not heard of it (section 3).

Built with the first part of MD6 (protocol 59). The wait ends sooner when every other computer that is
online has said all it knows, and the word of another of the user's computers confirms a contact as
well (section 12.2).

### 10.5 The key that all copies share today, and keys after a removal (D37, D39)

Until MD5 every copy of a profile has the same encryption key. The first device goes on using it.
The others keep it to open what was sealed to it before. It must not stay for ever, on any of them:

| | When it stops being used | When it is deleted |
| --- | --- | --- |
| **The first device** | With its first key change: after the first removal of a device (below), at the latest a week after F4 is installed (FS D15) | By F4's rule (FS R5): when the server has confirmed the new key and this device has fetched everything up to that point |
| **A former copy** | For new messages at once, when it becomes a device | By the same rule. Before F4 nothing is deleted anywhere, because without the message cache (F1) and sync (F2) the server's copy is the only one. |
| **A copy that is never started again** | – | Never. The key lies on that disk. It opens only what is still on the server from the time before, until F5 deletes that. |

After the first device's change no current bundle names the shared key, and the server refuses new
wraps for it (FS D30). What is left is a server that shows a *new* contact the account as it was
before MD5: no list, and the old bundle. That ends with the waiting time of section 5.4.

**After a removal every remaining device publishes a new encryption key at once** (D39). A former
copy holds the first device's current key, and a computer that was set up from a file holds the key
of the computer that wrote it. Without this step a stolen one of these could go on reading, with the
server's help, everything that contacts seal for the other device, until F4. MD5 does it, since that
is where devices can be removed first. It needs nothing of F4: bundles per device are MD2's, and
F0's server refuses a wrap for an outdated key.

- *Every* device does it, whoever may hold its key. The client cannot know that for sure, and a
  removal is rare.
- The device on which the user removes the other one sends its new bundle together with the list.
  The others do it as soon as they learn of the removal. Each keeps its old key for opening, as in
  the table above.

**Whoever knows of the removal uses no key from before it.** A new key alone helps only if the
server passes the new bundle on. A server that works with the thief goes on showing Bob the old one,
and Bob would encrypt for the key the thief has, although he has heard of the removal. The bundle's
signature names the lists its device knew (section 5.4), so Bob can tell:

- Once a client knows that a device was removed from an account, it encrypts for another device of
  that account only with a bundle whose signature names a list that contains this removal. With
  several removals the named lists together must contain all of them. Until such a bundle is there,
  the device counts as pending: it gets no wrap, and the client asks the server for its bundle.
- It holds for direct messages, room keys, forwards, answers to requests and voice keys, and also
  between the user's own devices.
- **The account key's own entry does not count.** It is marked as removed when the account is locked
  (section 4.2): the same computer goes on with a new device key, and nobody else has its encryption
  key because of it. If it is marked because the first computer was thrown away unlocked, a rule for
  keys would not help. Whoever has that computer has the account key itself.
- An honest server does the same. From the removal on it treats the older bundles as if they were
  not there: it gives them out to nobody and refuses no message because their devices have no wrap.
  Contacts who have not heard of the removal are protected by this too, as long as the server is
  honest.
- To check it, a client keeps in full not only an account's newest lists but also those that a
  current bundle names (at most 5 devices with 4 lists each, normally one list). If it lacks one of
  them, the device counts as pending.

**What it costs.** A device that is switched on renews its key within seconds, and nobody notices. A
device that is switched off gets nothing from the removal until it is started:

- *Direct messages* from that time stay closed on it: "This message was written before this device
  could receive it". They are on the user's other computers, and a backup from one of them brings
  them.
- *In encrypted rooms* it asks for the missing keys when it starts, as it does today after a missed
  envelope (section 8.2). The rows open as soon as a member who has the key is there.
- *If it is the only device left,* nobody can encrypt anything for the account until it is started.
  Direct messages wait with the sender: "Alice has to start HayChat once. Your message waits."
  Nothing is lost.

**What remains:** people who have not heard of the removal, if the server hides it from them. They
go on using the old keys, as they go on writing to the removed device itself (section 3). And a copy
that was never started holds the shared key, for what was sealed before the first device renewed it.

## 11. Adding a computer (D24, D25)

There is no typed code and no separate transfer of old messages in this plan (**M**). A computer is
added with a file: a key backup, or a copy of the profile directory. Section 17 keeps the protocol
for a code.

### 11.1 What the user does

**With a backup file. The app leads here.** Settings → Devices has the button **Add a computer…**,
from MD5 on:

> **Use your account on another computer**
>
> 1. HayChat writes a file with your account, your contacts and your messages (57 MB). It is locked
>    with your passphrase.
> 2. Take the file to the other computer, on a USB stick for instance.
> 3. Start HayChat there and choose **Restore from a key backup…**. You need the passphrase.
>
> Whoever has this file *and* the passphrase has your account. Never give both to anybody. Nobody
> from HayChat will ask for them.
>
> **Choose where to save it…** · **Cancel**

It is the ordinary backup dialog with other words around it, and it makes the same file.

- **From MD6 on** the passphrase is the account's (section 4.2). If there is none yet, this is where
  the user gets one. In MD5 the file has a passphrase of its own, as in PR #278, and the account key
  is in the clear inside. So the dialog suggests five random words from MD5 on.
- **From F4 on** the client renews its keys just before it writes the file, and the dialog adds
  PR #279's sentence: "Until your keys are next renewed, in up to 7 days, this file can also open
  new messages."

**On the new computer** the first-run screen has **Restore from a key backup…**, which PR #278
brings. After the passphrase it shows whose account it is and asks the question of section 10.4.
"Yes, keep both" is the answer here. The client makes its own keys, signs the list with the account
key from the file, signs in as described in section 6.1, and says:

> **This computer is now a device of your account.** It has your messages up to 3 January, 14:05,
> and everything from now on. The file has done its work. Keep it as your backup, or delete it.

If the file is older than a day, it says so *before* restoring: "This file is 5 weeks old. Messages
from these 5 weeks will be missing here. If your other computer still works, make a new file there
first."

**If five devices are active already,** the server refuses the sixth and sends the account's lists
with the refusal, since the new computer has proved with its own list that it belongs to the
account. The dialog then says: "Your account is already on five computers. Which one do you not use
any more?" The answer goes into the same new list.

**On the old computer** the notice of section 5.6 appears: "A device was added to your account …
**It was me** · **Remove it**".

**With a copy of the profile directory.** That works too, with HayChat closed on both computers
while copying. The copy is noticed and becomes a device (section 10.2). It is not what the app
suggests, for two reasons. The directory contains the first computer's private keys and the key of
the message cache without any lock, so whoever finds the USB stick has them. And until the copy is
noticed, two computers use the same keys.

**How the file may travel.** It is encrypted with a key made from the passphrase. A stranger who
finds it has to guess the passphrase, as with a stolen laptop (section 1.3). With five random words
any way is good enough: USB stick, network share, cloud storage. With a passphrase of the user's own
only the USB stick is. The passphrase never goes the same way as the file. The user guide says it
like this.

### 11.2 What the new computer can read

| | |
| --- | --- |
| **Unencrypted rooms and messages** | Everything, from the server, as today |
| **Full history rooms** | Everything. The keys are in the file or come from another member, as for a newcomer. |
| **Other encrypted messages, written before the file was made** | Everything the old computer had, if the file contains the messages. That is the default from F1 on. Without them: until F4 everything too, since the server still has it and the old key is in the file. From F4 on almost nothing. |
| **Written after the file was made and before the new computer's first sign-in** | What was written before the old computer's next key change, as long as the server has it. From F4 on that is up to 7 days. Before F4 it is everything, unless a computer was removed in between (section 10.5). |
| **Written after its first sign-in** | Everything |
| **What the old computer could not read** | Nothing of it either |

So nothing is missing if the file is made and used on the same day. Otherwise there is a gap between
the old computer's next key change and the first sign-in of the new one. A row in the gap says "This
message was written before this device could receive it." The old computer has these messages, and a
new file from there closes the gap: Settings → Keys → **Restore a backup** → **Only add the messages
this computer lacks** on the new computer. That changes nothing else (section 10.4).

**F5** makes this more important, not different. Once the server deletes old encrypted messages,
they reach a new computer *only* through a copied profile or a backup file that contains them. That
is said in the export dialog when somebody removes the tick at "Include my messages": "A computer
that you set up with this file will not have your encrypted messages."

*Rejected:* giving the new device copies of the old device's *current* private keys for good, so
that it could go on reading what is sealed to them. A backup contains such a key and cannot avoid
it, but the new device uses it only to open what was sent before it had its own.

### 11.3 Text for the user guide

MD5 replaces the paragraph "Then stop using the old copy" of PR #278 (`docs/user-guide.md` and the
text in `client/view_key_backup.odin`) with this chapter. The parts in brackets come with the
package named there.

> **Your computers**
>
> You can use your account on up to five computers at the same time. Each one has keys of its own.
>
> **Adding one.** On a computer that has your account: Settings → Devices → **Add a computer…**.
> HayChat writes a file. Take it to the new computer, start HayChat there, choose **Restore from a
> key backup…** and type the passphrase. When it asks whether the old computer is still in use,
> answer **Yes, keep both**.
>
> **What the new computer shows.** Everything in unencrypted rooms, everything in encrypted rooms
> with full history, and everything from now on. Other encrypted messages from before are there
> because the file contains them, so leave **Include my messages** ticked. [F4: Use the file soon.
> What is written more than a few days after you made it, and before the new computer signs in for
> the first time, stays unreadable there.]
>
> **A computer lacks messages that another one has?** Make a new file on the other one, and choose
> Settings → Keys → **Restore a backup** → **Only add the messages this computer lacks** on the one
> that lacks them. Nothing else changes there.
>
> **Keep the file and the passphrase apart.** Whoever has both has your account. Nobody from HayChat
> will ever ask you for them. And restore only files you made yourself: with somebody else's file
> you would be using *their* account, and they could read what you write.
>
> **Your other computers tell you** when one is added. If it was not you, somebody has your
> account's key. Click **Remove it** and ask an admin for help, because they can add their computer
> again. [MD6: Once your account has a passphrase, nobody can add a computer without it.]
>
> **If a computer is lost or stolen** [MD6]: Settings → Devices → **Remove…** on another one. It can
> then no longer sign in or read anything new. It keeps what it already had. If you have no other
> computer, restore your last backup and answer **No, it is gone**.
>
> **What others see.** Your contacts see a small grey line when you add or remove a computer. In the
> key dialog they can see how many computers you use and since when, but not what they are called.
> The server sees which of your computers is online.
>
> **After you remove a computer,** the messages that it wrote have a warning, for you and for
> others: "⚠ From a device that Alice removed on 3 March. This computer cannot tell whether Alice
> wrote it." Nothing is wrong with them. Whoever has the removed computer could write such a message
> together with a dishonest server, and HayChat cannot tell the two apart. Computers that had
> already shown an encrypted message leave it as it was, until you use **Delete messages from this
> device…** there.
>
> **Do you use HayChat on several computers already?** Start it once on each of them after the
> update. [F4: A computer that you start for the first time months later cannot show the encrypted
> messages of those months.]

### 11.4 Messages between the user's own devices (MD6)

A new envelope kind, `OwnDevice` (5), in version 3: sealed for some or all of the account's other
devices, signed by the sending one. The server stores it until each of them has confirmed it, for at
most 30 days and at most 4 MB per device. It carries

| What | What the receiving device does with it |
| --- | --- |
| Contacts' newest device lists | Merges them. They are signed by the contacts. |
| Pins | Takes only those of accounts it has no pin for. It never replaces one. |
| "Verified" | Takes it for the same account key, with the name of the device that made it and the day it arrived |
| Heads of room logs it has checked | Only a reason to fetch the log again and check it. A room fails only on what this device has checked itself. |
| Device names | Shows them |
| The locked account key after a new passphrase | Checks its signature by the account key and replaces its own copy (section 4.2) |
| Alice's answers about a stolen device (section 8.1) | Does not ask again, if the message's signature names a list in which that device is removed |

A device sends its contacts' part once when it sees a new device of its own account, and afterwards
only what has changed. So "verified" on one computer appears on the others. The last two kinds come
with the parts 6B and 6C; the others are built, and section 12.2 has what that settled: how the 4 MB
are divided, what is kept of who said what, and what a dishonest server or a stolen computer can do.

If the user accepts a contact's *changed account key*, that is not passed on. It is rare, and it is
the one step with which a stolen device could put somebody else in a contact's place. Each computer
asks for itself.

**What a stolen device could do with it** before its removal: tell the others that a false contact
is "verified". So when a device is removed as lost or stolen, **everything it told the others is
taken back**: its "verified" marks, and pins that came only from it count as "not yet confirmed"
(section 10.4). If the user has named a day (section 12), this concerns only what arrived from then
on. The dialog names the marks: "Laptop had marked **Bob** as verified. Compare the numbers again."

### 11.5 What relied on the code or on the transfer

Both were part of the first draft. This is what they would have done, and what does it now:

| Needed for | Was | Is now |
| --- | --- | --- |
| Getting the account to the new computer | Code | Backup file (MD5) |
| Old messages | Transfer | The same file, "Include my messages" (F1) |
| Closing a gap later | Transfer | **Only add the messages this computer lacks**, part of F1 (section 10.4) |
| Contacts' newest device lists after a restore (review, finding 12) | Code or own-device messages | Own-device messages (MD6). In MD5, and without another device: contacts are "not yet confirmed" until they write. |
| "Verified" marks in step | Transfer package | Own-device messages, moved to MD6. Accepted changes of an account key are not passed on. |
| The locked account key and names of devices | Code | The file, and own-device messages |
| F4 | Nothing | Nothing |
| F5: a way to old messages once the server deletes them | Transfer had to come first | The file. F5 needs MD6 (a lost computer must be removable) and F1's backup, but no transfer. |

What is lost by leaving them out is comfort: a file has to be carried, and it is a step where
somebody can lose the file. Nothing in MD1 to MD6, F4 or F5 has to wait for them.

## 12. Removing a device

**Built with MD5 (12.1) and MD6 (12.2, "Removing a lost or stolen computer").** The texts below are the
design's; 12.2 says what became different, and why.

Settings → Devices lists: name, system, "this device", added on, last seen on (a date), and
**Remove…**.

1. **The dialog** asks for the passphrase and "Was it lost or stolen? **Yes** · **No, I just don't
   use it any more**". It says: "**Laptop** can no longer sign in or read new messages. It keeps
   what it already has." After "Yes" it adds: "Your account's key is on it too, locked with your
   passphrase. Whoever has the laptop can try passphrases for as long as they like. If yours is
   short or used elsewhere, your account is only safe until they find it." And it asks: "Since when
   might somebody else have had it? **I don't know** · **Since** …". "I don't know" is preselected.
   A day limits which "verified" marks are taken back (section 11.4), and it lets the server help in
   rooms where the user is not a manager, for people added in the last 90 days (section 8.1).
2. **If that device still held the account key without a passphrase,** the dialog says instead:
   "This device can add itself again, because it holds your account's key without a passphrase. If
   it is in somebody else's hands, this account is no longer safe: make a new one and ask an admin
   to ban this one."
3. **The client signs the list** and uploads it to every server it is connected to, and to the
   others when it next connects. Any device of the account passes the list on, wherever it signs in,
   and so does every contact (section 5.3).
4. **Encrypted rooms** (after "Yes"): what did that device do there? Section 8.1. The client writes
   nothing in a room until the questions about it are answered and the undo is in the log.
5. **"Tell your contacts now?** They learn of it with your next message. Until then a dishonest
   server could keep it from them. **Send 'I removed a lost device' to your 12 recent contacts** ·
   **Not now**" (after "Yes").

**On each server,** in one transaction: the list is stored, the device's key bundle is deleted, and
`SetDevices` is written into its encrypted rooms. Then its sessions end with "This device was
removed from the account", and everybody who can see the account is told. Its wraps stay, but nobody
gets them who does not hold the key (section 6.3). The user's other devices publish new encryption
keys, and until each of them has, nobody encrypts for it (section 10.5). After that:

| | What changes |
| --- | --- |
| Sign-in | Refused for good |
| Direct messages | The server refuses a message with a wrap for it. Contacts seal for the devices that are left. |
| Encrypted rooms | New chains at once, from everybody who hears of it, and a new epoch with `SetDevices` |
| A running call | New voice keys at once, 10 seconds in which the old ones of others are still heard |
| Unencrypted rooms | Closed with the session |
| Files | It can still open a file it has downloaded or has the key of, but it can no longer download |

**What it can still read afterwards:** its cache, everything it had received, and room messages up
to the removal whose chains it has.

**When it is offline,** nothing is different. The removal does not need it. When it starts again, it
learns that it was removed and signs out. It offers "**Delete everything on this computer**" and
"**Keep my messages for reading**". It does **not** delete by itself: the server sends that message,
and a hostile server must not be able to erase someone's only history. Before it believes the server
it checks the signed list, which the refusal contains.

**In MD5** there is already a removal, without a passphrase and without steps 1, 4 and 5, but with
the new keys of section 10.5. It is for devices nobody has any more (section 10.2), and the dialog
says that it does not protect against somebody who has the computer.

**A sold or reinstalled computer** is removed the same way. A device that has not been seen for six
months gets a hint in the list, no more.

**The last device cannot be removed.** That would be deleting the account, which is a different
feature. Only devices that remove each other before either has heard of it can leave an account
without one (section 4.4). When a client learns that it was removed and that the merged lists have
no active device, it offers a third button: "**Add this computer again**". It asks for the
passphrase, makes a new device key and new encryption keys, and signs a list with them. In MD5,
before there are passphrases, it needs none.

### 12.1 What building MD5 settled

Points that sections 5.6 and 10 to 12 leave open or that turned out differently.

**What the profile keeps, and in which order it is written**

- **Everything about the account's devices is in `config.json`:** this computer's device key, its
  current encryption key and the older ones that only open, the account's newest lists, and
  `own_devices`. So a change of keys and lists is one write. The new file is flushed first and only
  then used, in this order: copy, change, write, take over, tell the servers which older keys there
  are, publish the list, and the bundle with it or as soon as the server has the list. A client that
  ends anywhere in between starts either without the change or with all of it
  (`testAClientThatEndsInAChangeGoesOn` stops it after every step of the write).
- **A list that a server sends is in the key store first,** with the account's own pin, and then in
  `config.json`. A client that ends between the two finds it in the pin at its next sign-in and takes
  it into the profile, with a new key after a removal, before it publishes anything
  (`testAClientThatEndsBetweenPinAndProfile`).
- **A server gets the new bundle once it has every list that the bundle names.** With several
  servers, the ones that did not tell of the change are asked what they have, get what they lack, and
  then the bundle. One that refuses the bundle for its lists is asked again after a pause.
- **The current encryption key is always newer than every removal in the profile's lists.** A list
  with a removal and the new key are in one write, wherever the list came from. If the profile
  cannot be written, nothing is published until it can, because a bundle that names the removal and
  has the old key would be a lie.
- **`own_devices` are the devices that the user knows of,** with the names given to them. An active
  device on the list that is not among them is what "A device was added to your account" is about,
  and **It was me** adds it. If this very computer is missing there, it became a device by itself
  and says so.
- **A server that is not connected** gets the list with its next session, as the exchange of lists
  has done since MD2.

**Copies (10.2)**

- **By itself or with a question:** a profile whose device key is still the account key becomes a
  device by itself. That can happen only once. Every other one asks.
- **No, this is the only one** takes the server's number as this computer's own and ends the
  question for this server for 30 days. After the second sign (an older encryption key) it signs its
  own key again as a newer one, and the answer holds for a day: until then it signs again without a
  question. A server that repeats the sign can so hold up messages once a day at most. It is not 30
  days, because after a wrong answer both copies would sign over each other without a word, and each
  time one of them could not open what is sealed for the other.
- **A server's word alone makes one new encryption key a day at most.** It can say that another
  device has this one's key (protocol 50), and nothing in that is signed. Each new key stays in the
  profile, and a key backup holds 4,096 of them. So this one's key must be a day old, by the
  `encryption_key_created_at` that the profile has anyway. Else the user reads the refusal. A list
  with a removal needs no such limit: the account signed it, and it can name only 64 devices.
- **While the question is open** the computer goes on working. Only after the second sign does it
  send nothing encrypted, because its keys are out of date.
- **With five active devices** a copy cannot become one. It asks which computer is not used any
  more, and that one is removed in the same list that adds this one.

**Key backups (10.4)**

- **The file (version 3) also has** the account's lists, the devices the user knows of, and the
  public key of the device that wrote it. So the question about that computer can be asked, and is
  not asked when the lists have it as removed.
- **"No, it is gone"** removes the old computer when this one's sync is done with everything, or
  after ten minutes of being signed in. With five active devices it goes at once, in the list that
  adds this one: the server keeps what was sent to it, and an older key opens it.
- **An active device of the account cannot restore a backup of it,** only add its messages. The way
  back is open for a computer that was removed.
- **"Not yet confirmed" ends** with the first message from the contact that is dated after the
  backup, since that message names the lists the contact knew then.

**What a new computer does with messages from before it (13.3, point 20)**

- **It reads everything the server has,** from the beginning, in every conversation and room. The
  older keys that came with the copy or the file open what was sent to the other computer.
- **What others wrote in a From join room before the log had this computer** nobody will ever give
  it the key of. Once the server has answered that it has no envelope either, the message counts as
  finished: nobody is asked, nothing waits for 24 hours, and the mark moves on. The row says "This
  message is from before this computer was on this account."
- **What the account's own devices wrote there** still waits, because the user's other computers
  give those keys away. In a Full history room everything waits, because every member may.

**Contacts after a removal (10.5)**

- **"Alice has to start HayChat once"** is a state of its own. It holds when a removal is known and
  no device of the account has a key from after it. The message waits in the queue, and nothing
  offers to send it without encryption. An older key that a server shows meanwhile does not change
  that, for instance after its database was restored. In a room such a member gets no wrap and asks
  for the key later.

**Settings → Devices and the notices (5.6, 10.2, 12)**

- **"Last seen on" and who is online come in `ServerAccountDevices`** (protocol 57): after each
  sign-in, and when one of the account's devices comes or goes. Only an account with at least two
  devices gets it. The packet decides nothing: which devices there are, only the signed lists say.
  A new computer that lacks older room keys of its own account asks a device that has just come, so
  it does not matter whether the other one was online when it signed in.
- **Names stay on the computer where they were given** until MD6 has messages between the user's own
  devices (since protocol 59 it does, 12.2). Only a key backup takes them along. The other computers show "A device without a name"
  with its dates.
- **There is one notice at a time,** above the sidebar and the conversation, because it is about the
  whole account, and again in Settings → Devices. The order is: this computer was removed, was it
  you who set a passphrase (#463), which of the five goes, is there a copy, this computer became a
  device, another one was added.
- **Nothing is removed with one click.** "The other one no longer exists" and **Remove it…** open the
  page that asks. It says that whoever has the computer can add it again, and promises nothing about
  a passphrase.
- **A removed computer** is told to restore a file from one of the others. **Add this computer
  again** is there only when no computer is left on the list, or while a copy of a passphrase waits for
  an answer on this one or was refused (#463, 12.2): else the user has one that can make a file, and a
  click on the removed one would undo what they did there. It cannot add or remove others.
- **With five active devices** the first computer of the account is one of the choices, as "The
  computer that this one is a copy of" if it is that.
- **"Delete everything on this computer"** (12) came with MD6 (12.2).

**Add a computer (11.1)**

- **The five words are from the EFF's long list** (7,776 words, so 64 bits, CC BY 4.0). The user sees
  them and types them once, so that they were read. **Other words** makes five new ones, and **Choose my own** goes
  to the two boxes of the ordinary backup. Settings → Keys suggests none until MD6 makes it one
  passphrase for the account.
- **The words are gone when the page is left,** also for the Keys tab, which has the same form. What
  the client drew them with is wiped with the next frame.
- **The files that a computer writes are remembered** in `config.json` (`key_backups[]`, path and
  time, at most 50) so that MD6 can say which ones still have the clear account key (4.2, item 6).
  Nothing is shown of it yet. Restoring another account forgets them.
- **The age of a file** is told before the restore as something that can be missing, not as something
  that will be: until F4 the server's copy and the older keys in the file usually close the gap.
- **After "Yes, keep both"** with five active devices the computer that wrote the file is not among
  the ones to choose from. After "No, it is gone" it makes the room itself.

**What contacts see (5.6)**

- **The grey lines are made from the pinned devices,** each time the conversation is drawn, with the
  times that the person's own computers signed, or the time at which this computer heard of the device
  if the signed one does not fit (below). The lines are not stored and cannot be lost or doubled.
  There is none in an empty conversation and none before its oldest loaded message.
- **The account key's own entry has no line.** That computer was there from the start, and locking
  the account (MD6) marks the entry as removed without a computer going. The device that takes its
  place then has one (#453, below).
- **The key dialog** has the number of computers and the day each one came.

**A device that takes the account key's place (#453)**

When the account gets its passphrase, the first computer goes on with a key of its own, and until #453
contacts saw nothing of it. But whoever has the account key in the clear can sign the same list with a
computer of theirs. As long as the user's own computer was off, no contact had any sign of that.

- **The line:** "A device with a new key took the place of Bob's first one. That happens when somebody
  sets a passphrase for their account." The first half is what the list says, and the second one is
  true whoever did it. It does not say that Bob set one, or that it is still his computer, because a
  contact's client cannot know either. A contact can ask Bob whether he has set one.
- **The dialog:** "1 device: since 2026-05-12 (with a new key since 2027-01-02)".
- **Where it stands** is decided once, when this computer first hears that the account key is removed,
  and kept (`KeyPin.replacedAt`, `account_key_replaced_at` in key store format 16). It is the device's
  date, or the time at which it was heard of if the date does not fit, by the rule of #442, and then
  with the date: "… took the place of Bob's first one, dated 2026-03-03. That happens …". A pin that
  hears of it from another server's pin, or from a key backup, takes the time at which that one heard
  of it. If the date fitted there, it is checked again with what this pin knows: its own server may have
  been heard on that day, and have said nothing.
- **An update brings no line.** A pin from before format 16 that knew of the device has no such time.
  Every contact with a passphrase would get a line at the first start, above messages that the user has
  read, or below the last one as if it had just happened. Nor could it be at the right place: these pins
  did not note when they heard of it. The dialog has it for them too. What that misses is a
  computer that took the place before the update.
- **Nothing else is different.** Messages from the new key look as before, the safety number is the
  account key's, and the contact stays verified.
- **What the user's own computers show** was tried with a server and the real client, with a copy of
  the profile from before the passphrase on which somebody sets one (#453):

| The user has | Before #453 | Since #453 | Could they take it back? |
| --- | --- | --- | --- |
| One computer, which goes by the account key (on, or started later) | It gets a new key by itself and said "This computer is now a device of its own. … Both can go on using it." Only after that came "Desktop got a key of its own, because your account has a passphrase now", with the name of the user's own computer for the stranger's. | "Another computer has taken this one's place in your account", and what it means if it was not the user. Then the rest. | No |
| A second computer | That one said "Desktop got a key of its own, …" and "If nobody set a passphrase, somebody else has your account's key." | The same, and what to do | No |
| A passphrase from before, and the copy is older | "Your account has a new passphrase. … Use that one from now on", and after **OK** "A device was added to your account". The contacts have the line "added a device". | The same, and what it means if it was not the user | No |

- **Why not:** the stranger's computer sends its locked key to the user's other computers, as after
  every passphrase. Until #463 they took it, and deleted the clear key or the locked one that they
  had. So from then on **Remove it…** asked for a passphrase that only the stranger knew.
- **Since #463 they ask first** (12.2, "Asking first"). In all three cases the notice is "Was it you who
  set a new passphrase for your account?", and mostly it is the only question about what was done once. The
  notices of the table come only where there is nothing to ask about: the locked key did not reach
  this computer or came after the list, or the user has set a passphrase of their own here since. A
  user who says no can remove the stranger's computer. The stranger has the account's key all the same,
  and can add one again. So the account is still lost, and the page says so: talk to the admin, and
  make a new one.

**A device whose date does not fit (#442)**

Whoever has the account's key can sign any date. Before #442 a device that was dated before the
oldest loaded message had no line at all, so the one sign that contacts get of somebody else's
computer could be left out by whoever added it.

- **The pin knows until when the server has said everything** (`KeyPin.heardAt`): with a whole answer,
  or with the digest at a sign-in. As long as that session lasts, the server tells of every change, so
  `heardAt` follows it to its end. A device that is dated before that and was not there came later than
  it says. The pin notes when it heard of it (`KeyPin.heardLate`), and its line stands there. Every
  other device has its line at its date, also for somebody who was away for two weeks.
- **A session ends with its last packet,** and not when this computer notices. After a laptop's sleep
  it notices at the wake-up, and what Bob added meanwhile would look late. ENet has an answer from the
  server twice a second. The network thread notes the time of the pass before the one that reads it,
  because a packet that came just before the sleep is read after it.
- **An honest device that came in a session's last moments** and is heard of in the next one has its
  line at the time at which it was heard of, and without a date if that was within 24 hours. If
  the contact's clock is behind this computer's, these moments are as long as the difference.
- **The line says "Bob added a device, dated 2026-03-03."** and the dialog "since 2026-03-03 (known
  here since 2026-12-31)". Nothing says what is behind it, because the client cannot know. The date is
  there only if it is 24 hours or more before the time at which this computer heard of the device. With
  less it is only "added a device": clocks differ, and the same allowance is used elsewhere. The place
  of the line needs no allowance.
- **The place does not move.** An entry in `heardLate` is never changed. If a later list gives a known
  device an earlier date, the line stays at the one it had: otherwise somebody could add a device with
  the right date and then take its line away with a second list. A removal never stands above the
  line of the addition.
- **How often the key store is written for it.** When a session begins, only for contacts of whom the
  file's time is an hour old or more (`KEY_PIN_HEARD_STEP_SECONDS`): once for all whose digests agree,
  and once for every answer with keys. While it lasts, once an hour for all contacts of the server
  together. And once when it ends, also with the client's exit or when the user removes the server.
  And when a server's pin gets a list from elsewhere: from another server, or from another computer of
  the user.
- **Who knew nothing before sees nothing new.** The first pin of an account, one that comes after the
  old one was removed, and a changed key that the user accepted begin without late devices. The
  account key never is one, and the device that went on in its place (`successor`) has its own time
  (#453, below).
- **Pins from before key store format 15** have `first_seen` as their `heardAt`. What they know stays
  as it was, and what comes with a date from before that is new.
- **Several servers.** A list that one server tells counts for the pins of the others. The place is
  the one that the first of them noted. If that one noted nothing, because nobody had looked there for
  two weeks, each of the others goes by its own server, up to the last packet from it: a device that is
  dated into a session with a server that said nothing of it is late there. It is not "up to now": after
  a sleep one server can be back before the end of the other one's session is noticed.
- **A restore** keeps this computer's entries and adds the backup's for devices that it did not know. In
  a new profile the pins are as in the backup, and so is `heardAt`: what came since is at its date.
- **The user's other computers** tell each other lists and not `heardLate`. Each one goes by what it
  knew itself, so a line can stand elsewhere on another computer, or be without the date. Their
  lists can come over any server, so they count up to the last packet from the contact's own one.
- **A wrong clock.** The contact's clock is late by more than it took this computer to hear of the
  device: the line stands where it was heard of, with the date if it is a day or more. This computer's
  clock is ahead: lines of devices that come meanwhile stand below the newer messages until that time
  has come, and after the clock is right again the next whole answer or digest sets `heardAt` back. This
  computer's clock is behind: the line stands too far up, or the date fits and has the last word, as it
  always had before.
- **What it does not do.** A conversation that begins after the client heard of the device has no line,
  as before. A date from a time when this computer was not connected is believed. So is one from a
  session's last hour if its end was not noted: after a crash or a power cut, or when the network
  thread was in the next session already before the client saw that this one had ended. A removal that is dated back
  is where its date says, but not above the addition. A server can hold a list back and bring it later:
  then the line has a date, and nothing is wrong with the device. And the line does not say who added it.

**The server and the harness**

- **`device_id` is gone** from the protocol and from `config.json`. A client that joins a call again
  is known by its device key.
- **"This encryption key belongs to another device"** is the server's answer when two computers use one
  encryption key, for instance after a profile was copied and one of them lost its list. The client
  then makes a new key, once a day at most (above, under copies), and publishes that.
- **An older encryption key at the server** has two texts now. If this computer signed the newer one
  itself, the clock is the reason, and the text says so. If the server goes on refusing while the
  account's computers get new keys, the sender is told to try again.

### 12.2 What building MD6 settled

MD6 is built in three parts: messages between the user's own computers (6A, section 11.4, protocol
59), the passphrase (6B, section 4.2), and removing a lost or stolen computer (6C, sections 8.1 and
12, protocol 60). All three are here.

#### Messages between the user's own computers (6A)

**The rule everything else follows from**

- **What a computer says can only add something, never take it away.** A contact's device lists are
  merged and signed by the contact. A pin comes where there is none. "Verified" is added beside a
  pin with the same account key. There is no message for "not verified any more", because the app has
  no such action either. So a message that comes twice, late or in another order does no harm, and
  nothing has to be numbered or remembered on the receiving side.
- **What came from whom is kept with the pin** (`told_by` in the key store, format 11): the computer
  that said it, whom that one had it from, when its word came that this is the contact's key, and when
  its word came that the numbers were compared. The mark made on this computer stays a field of its
  own. Part 6C needs this to take back what a stolen computer said.
- **A computer passes on what it heard,** with the names of those it had it from, because two of the
  account's computers may have no server in common. It does not tell those whom the other one reaches
  by itself. **After a removal** each of the others tells the rest everything once more: the server
  deletes what the removed computer had sent, and nobody else had said that.

**No list of messages, but numbers and cursors**

- 11.4 can be read as a queue of messages for each device. The client keeps another thing: one entry
  for each fact (a contact, a room's head, a name) with a hash and a number that goes up with each
  change, and for each other computer on each server the number up to which the server has stored
  everything. What is still to be sent follows from these. A contact that changes five times while
  there is no connection is told once, and a new computer is simply one without a cursor.
- **The file** is `own-messages.dat` beside the key stores. It names this computer's device key, so a
  copied or restored profile starts a new one. Without it everything is told again.
- **Everything goes through every server that both computers are on,** since one of them may hold it
  back. That costs a few kilobytes and saves the question of which server to trust.
- **`State_queueOwnItem` takes what cannot be made again from the profile.** It is on the disk,
  flushed, before it is sent. 6C's answers go in there. The locked key does not: it is made again
  from `account.dat`, as a contact is from a key store. `State_receiveOwnItem` is the one place that
  looks at the kind of what arrives. A kind that is not known is skipped and the message confirmed. A
  client that learns new kinds with an update asks the others for everything once (`SendEverything`),
  because it may have skipped some.
- **Urgent items have messages and cursors of their own:** the request for everything, the locked
  key, and later the answers. They go first. The client counts its messages as the server does and
  waits by itself: a new computer's set for a thousand contacts is about 37 messages, and the server
  takes 32 at once and then 4 a second. News always leave room for four urgent ones, and a refusal of
  news for lack of room, or because the server could not store them, does not stop those.
- **They wait for the keys of the computer they are for.** If the server does not answer the questions
  for keys, the client asks less and less often, up to a minute and a half apart. The server announces
  every key that is published, and that ends the wait after three seconds at most.

**When there is no room (4 MB)**

- The 4 MB for each computer are divided among the up to four that send to it, so none can use up the
  room of another. The last 256 KB of each quarter take urgent messages only. So news about contacts,
  however much, never keeps out a locked key or an answer. When there is no room the server says for
  whom, stores nothing, and the sender goes on with the others and tries again after ten minutes, or
  when that computer comes online.
- After 30 days the server drops what nobody came for, and tells the computer when it comes that it
  missed something. It then asks for everything. Each computer answers that at most once an hour, and
  only to one that counts. One that is on the list and does not count, because there are more than five
  (5.3), is told nothing, and what it asks is not noted. If it counts later, it gets everything then.

**What an account with one computer notices**

- No message, no file, no wait. A test and the live proof hold that. Two things differ: the note under
  the name in Settings → Devices ("Only you see this name, on all of your computers. No server can
  read it."), and the key store's format is 11, so an older client uses the file without writing to
  it, as after every such change.

**What a dishonest server can do with the messages**

It cannot read them, change them or make one up: they are sealed for the devices that the sender's own
lists name and signed by the sender, and the server's key, the account key and the sender's key are in
the authenticated data. What is left:

| It can | What comes of it |
| --- | --- |
| hold them back, or say that it stored one and throw it away | The other computers know what they would know without MD6: contacts are not verified there, and a removal that the server hides stays hidden until the contact writes. If both computers are on another server too, the message comes through that one. Nobody notices the difference, so nothing in the app promises that everything arrived. |
| say that no other computer is online, or hold back, after a restore | The restored computer goes on, at once or after a minute, and its contacts stay "not yet confirmed", as before MD6 (10.4) |
| send one twice, late, or in another order | Nothing changes. A restored pin counts as confirmed only by a message that was written after the backup, so an old one cannot do that. |
| give one to another device | A device that it was not sealed for cannot open it, unless it was restored or copied from the one that it was sealed for: such a device keeps the older keys of that one, to read old messages with. It is a computer of the same account and would be told the same. The one that it was sealed for can open it also after its removal: what was on its way then concerns contacts and names that it could learn before. |
| say "you missed something" again and again | The computers tell each other everything, once an hour at most |
| hide a new computer of the account from the others | They do not tell it anything. As soon as the list reaches them another way they do. |
| see who tells whom, when and how much | Yes. A full set after a computer was added shows roughly how many contacts and rooms the account knows, on all servers together. The sizes are padded to 256 bytes. |

A room's head that another computer names is only a reason to ask the server for the log. A room is
closed only for what this computer has checked itself. So neither the server nor a stolen computer can
close one with it. The other side of that: if two computers were shown two different logs and both
stand at the same version, this computer cannot tell which one is right, and says nothing.

**What a stolen computer can do with them**

*Before it is removed* it is one of the account's computers, and the others believe it:

- It can say that a contact is verified who is not. That counts only for the account key that the other
  computer has pinned itself. It can give a pin for somebody whom the other one has not met. Together
  with a dishonest server this puts a false key in a contact's place, marked as verified. This is what
  11.4 warns of, and until 6C nothing takes it back. The dialog **Verify encryption…** therefore names
  the computer that a mark comes from and the day it came, and offers to compare here too.
- It cannot replace a pin, take a mark away, close a room, or make a device list up.
- It can cause a false question about a changed key. If it gives a pin with another account key than the
  server has for somebody whom the other computer has not met, that one asks the user whether to accept
  the "changed" key. The question stays, because the client cannot tell the two cases apart: it is the
  right one when the server is the dishonest side. Nothing is sent to that contact until the user has
  answered, and comparing the numbers settles it.
- **It can call itself anything, and give names to computers that have none of their own.** A thief who
  could swap the names of two computers would make the user remove the wrong one. So a name given here
  goes first, then the one that a computer gave itself, and a stolen laptop cannot rename a desktop that
  has named itself. What stays possible: it calls itself "Desktop" on every computer where the user has
  not named it, and it names a computer that has not named itself. If the user named all of them on the
  desktop only, it can swap the laptop and the tablet on the phone. A new name from the desktop counts
  there only until the stolen laptop says its own once more: what a computer renames has to reach the
  others, so the newest name wins. What lasts is a name that was given on the computer that shows it,
  and one that was given to a computer on itself. The page says for each name on which computer it was
  given: by the name that this one has *here*, or else as "the computer added on 2026-01-03", and never
  by what it calls itself. It also says since when each computer is on the list, which is signed with
  the account's key.
- It can fill its own quarter of a mailbox, and add contacts until the other computer has 4,096 on that
  server.
- It hears what the others say, like every computer of the account. That includes contacts on servers
  that it was never signed in to.

*After its removal* the server refuses what it sends and deletes what it had sent and what waits for it.
A computer that knows of the removal drops a message by it, also one that was written before. Nobody
seals anything for it any more. A server that hides the removal can go on handing its messages to
those that have not heard of it, until the list reaches them, for example with a message from another
of the user's computers. What it had said before stays until 6C.

*A computer that is on the list but should not be,* because somebody has the account's key, is told
everything as soon as it is on the list, before the user has clicked **It was me**. Waiting for that
click would protect nothing that matters more: direct messages are sealed for it from the same moment.
It is the reason for 6B.

**What happens when the client or the server ends after any step**

| It ends after | Then |
| --- | --- |
| a contact, room or name was written, before `own-messages.dat` | The next start looks through everything, finds the hash changed, and tells it |
| an item was queued | It is in the file, flushed. If it could not be written, whoever queued it hears that and nothing is sent. An earlier item of the same subject stays. The client writes the file again after ten seconds, and then less and less often, down to every ten minutes. |
| a message was sent, before the server's answer | It is sent again. The other one takes it twice. |
| the server's answer, before the file (up to a second later) | The same |
| what a message said was written to the key store, before it was confirmed | The server sends it again, and it changes nothing. The same goes for a confirmation that the server dropped, because it takes only so many a second: the client looks again half a minute after its last one. |
| one of two key stores was written | The message is not confirmed, and comes again |
| the wait after a restore began | It begins again at the next start |
| the server stored a message | One statement stores the message and its wraps, one confirms, and one drops old ones, with the note that something was missed. A list that removes a computer and the deletion of its messages are one transaction. |

**After a restore (10.4)**

- `servers[].own_devices_awaited` is set by the restore and ends for each server by itself: when every
  other computer that is online there has said everything, at once when none is, and after a minute at
  the latest. Computers that are off are not waited for. What they know comes when they do.
- Meanwhile a message waits in the conversation, which says: "Set up from a backup: asking your other
  computers for news. Your messages go out within a minute."
- **"Not yet confirmed" ends in a second way.** Until now only a message from the contact ended it. Now
  the word of another of the user's computers does too, if that one is not waiting for the same thing
  itself and said it after the day of the backup.
- If a contact's removal is known this way and the server only has keys from before it, the message
  waits until the contact has made new ones (10.5). The rule is older. It is now reached more often,
  and it is what `./dev.sh live --devices` shows at the end.

**Names**

- A name that was given on a computer goes first there, then the name that the named computer gave
  itself, then the newest that others gave. The price: a computer that has named itself keeps that name
  on the others, even if the user renames it later on a third one. It is changed there or on itself.
- **No name is newer than the moment when it was heard.** A computer can say any time, and one from the
  year 3000 would beat every later rename. The said time only puts one computer's names in order, since
  a server can hand out an old message again.
- Each computer tells the names that were given on itself and not those it heard.
- **Names that came with a copy or a backup** count as said by the computer they came from, as long as
  that one is on the list, and as given here once it is not. Otherwise a computer that is renamed on
  the first one would keep its old name on all that were made from it.
- A name can be taken away only where it was given. A name that was given on a computer that has since
  been removed reaches a new computer only with a copy or a backup.

**Where the plan was wrong or said too little**

- **"If the user accepts a contact's changed account key, that is not passed on" (11.4)** needs a note
  at the pin that it came from a change (`key_changed`). Pins from before format 11 do not have it, so a
  change that was accepted before the update is told like any other pin, to computers that have none.
- **"The dialog names the marks" (11.4)** needs the names of all that a mark passed through. It keeps up
  to eight. A mark that came through more is not passed on, because nobody could take it back. The key
  and the newest lists of such a contact are told all the same, as "not yet confirmed" if they too came
  that way. Otherwise a stolen computer could silence a contact, and the news of its removed devices,
  by saying "verified" with eight names. What an unchanged client cannot have said is ignored: a name
  that is on none of the account's lists, one that is there twice, or the sender's own.
- **A mark in a backup or a copy is the word of the computer it came from.** It counts as before (#84),
  but it is not made here: `told_by` names that computer, with the day of the file, or for a copy the
  day on which it became a device of its own. The mark itself is as old as that or older, which is
  what the dialog says ("on 2026-12-31 or earlier"). Marks that already had another computer's name
  keep it. The key stores are written before the config with the new key. If that fails the copy does
  not become a device yet, and says so. If the client ends in between, the marks go back to being its
  own, because it still has the first computer's key. Which of two copies is the first one nobody can
  tell: the one that gets a new key is taken for the copy, even if the numbers were compared on it.
  Its own marks then name the other one, and 6C may take back more than it had to. **Two kinds stay as
  they are:** marks from a
  backup of version 1 or 2, which does not name its computer, and those that this computer had itself
  before it was restored over the same account.

**For 6C**

- For a computer that was lost on some day: drop its entries in `told_by`, and those whose `via`
  names it, that arrived from then on. A pin whose last entry with a `vouched_at` goes that way counts
  as "not yet confirmed" from now on. An entry without `vouched_at` says that the pin was here before.
  Drop the names in `told_device_names[]` with that `told_by`. Then see that what the *others* still
  say does not bring it back: their word comes with the lost computer in `via`, and has to be refused
  for that.
- **6C's dialog must not rely on the names alone.** Until the lost computer is removed it can call
  itself, and others, what it likes. Show for each computer the day on which it was added and when it
  was last seen, and let the user choose by those.
- A pin that reached a computer with eight names is passed on without any. The next computer has it from
  that one only, and cannot trace it back to the lost one. The mark is not passed on, so no mark stays
  that 6C should take back. The key and the lists do.
- Marks that came with a backup or a copy: they are such entries too, with `verified_at` and
  without `vouched_at`, so the same rule takes them back. A file that the lost computer wrote before
  that day holds only marks from before it, and they stay. One from a later day loses all of them, the
  good ones too, and the user compares again. The same goes for a copy that became a device after that
  day. The pin itself has no such note, only the mark does. A pin from a backup counts as "not yet
  confirmed" (`restored_from`) until somebody confirms it, and one from a copied folder is as good as
  the folder was when it was copied. Marks whose computer is not known look as if they were made here,
  so 6C cannot take them back.
- The first computer has another key since the account got its passphrase. `told_by`, `via` and
  `told_device_names[]` always name it by the key of now, so there is one key to look for, and it is
  the one that is removed.
- What a computer sent under the account key is deleted at the servers when it gets its own key. The
  dialog of 6C can make the user set the passphrase (4.2), so its answers have to be queued after
  that, or without `once`.

#### The passphrase (6B)

Points that sections 4.2, 4.4, 10.3 and 10.4 leave open or that turned out differently.

**The order of locking is another one than in 4.2**

- **The locked key comes first, then this computer's own key and the list in one write, then the
  clear key goes.** Section 4.2 has the device key before the locked key. Then a client that ends in
  between has a device key, and has forgotten that the user gave the account a passphrase. In the
  order that is built, `account.dat` is the mark: once it is there, the rest follows from the
  profile alone, without the passphrase, however often the client ends. There is no other flag.
- **"Once a server has the list" means that this computer is signed in with its own key.** A server
  lets only a listed device in, so it needs no answer of its own for that.
- **The locked key is opened twice:** on the worker thread right after it is made, and the file is
  read back and compared before it takes the old one's place. Before the clear key goes, the file is
  compared again and its directory flushed (`State_lockedKeyIsSafe`).
- **Another computer gets the locked key only from one that has no clear key any more.** So a copy that
  arrives, whether or not the user has said yes to it here, is also the confirmation of 4.2, step 5,
  and nothing else has to be sent for it.
- **`testLockingStopsAnywhere`** ends the client before every single write, starts it again, and does
  the same with a disk that is full from each write on.

| The client ends after | On the disk | The next start |
| --- | --- | --- |
| the new `account.dat` was written under a temporary name | The clear key in `config.json`, a locked one in `haychat-….tmp` | Nothing has happened. The temporary file is deleted. |
| `account.dat` has its name | The clear key and the locked one | This computer gets its own key and signs the list |
| `config.json` with the own key and the list was written under a temporary name | The same, and the clear key a second time in the temporary file | The same. The temporary file is deleted. |
| `config.json` has its name | The clear key and the locked one, the own key, the list | Signs in with its own key, gives the server the list |
| a server has let it in | The same | The clear key goes after the next sign-in |
| `config.json` without the key has its name | The locked key only | Done |

**Two passphrases at the same time**

- **The later copy counts,** and on every computer the same one. Section 4.2 has only that. With two
  copies of the same second each computer would keep its own, and the user would have two passphrases
  for good. So of two from the same second the one with the greater bytes counts
  (`lockedKeyCountsMore`). It is as good as any other rule: nobody can say which of the two the user
  meant, and it comes out the same whichever copy a computer had first.
- **What the others have goes by the time in the copy.** When a copy takes the place of one from the
  same second, the others count as computers with an older passphrase until they say that they have
  the one that counts. So does a computer that sends the copy that lost.
  `testPassphrasesOfTheSameSecondEndAsOne` has four computers and lets the copies arrive in 60 random
  orders.
- **The user hears of a passphrase that was set on another computer,** because this one asks before it
  takes it (#463, "Asking first" below). Otherwise whoever set one here at nearly the same time, or on
  a computer with a clock that is behind, would type the wrong one for ever. Until #463 the copy was
  taken, and the notice after that was "Your account has a new passphrase." Its mark,
  `passphrase_changed_at`, is still read, for a profile in which the user has not said **OK** to it.
- **A passphrase that was set here,** or that a key backup brought, is not asked about, because the user
  has just typed it. A copy with the same passphrase, made after a key backup brought back a lost
  `account.dat`, is asked about as a new one, because no computer can tell.
- **The question does not say which computer the copy came from.** It also comes from one that only
  passes it on, and it does not say where it was made. Naming the wrong one would send the user to look
  in the wrong place.

**Asking first (#463)**

Until #463 a computer took every locked key that the account key had signed and that counted for more,
and deleted the clear key or the locked one that it had. So whoever had a copy of the account key from
before the passphrase could set a passphrase of their own, and with that every other computer of the
account lost the one thing with which its user could have removed the stranger's (#453, 12.1). Now the
computer keeps what it has and asks: "Was it you who set a new passphrase for your account?"

It does not make the account safe again. The stranger has the key for good and can add a computer at any
time. The user gets to act: remove the stranger's computer, come back after being removed, and use the
account long enough to make another one and tell their contacts. No text promises more.

| | What happens | What is on the disk |
| --- | --- | --- |
| **Yes, it was me** | The computer takes the copy, as it did before without asking, and gets a key of its own if it went by the account key | The new locked key. The clear key or the older locked one is gone. |
| **No, it was not me** | The computer keeps its own. The page "Somebody else can use your account." opens, with what there is to do. | As before, and the copy that was refused |
| No answer | Everything goes on, and the notice stays, also after a restart | As before, and the copy that waits |

1. **Where the copy is kept.** In `config.json`, as `offered_locked_key` and `offered_key_refused_at`
   (0 while the question is open). It is one copy and never more. `account.dat` is what this computer
   *has*, and every step of the locking goes by that file, so a copy that nobody has agreed to is not
   put there. A file of its own would need an order of writing of its own. In `config.json` the copy and
   the answer change in one write. If that fails, because the disk is full, the message stays on the
   server and comes again. An answer that cannot be written is not given: the question stays.
   v0.1.0-rc9 reads the file as before and keeps both entries as ones that it does not know, so
   `config_version` stays 3. An rc9 that is started on such a profile takes the next copy that comes
   without asking, as it always did.
2. **What goes on without an answer: everything.** The steps of `State_accountLockTick` go by
   `lockedKey` alone, and that is not set, so none of them starts, and nothing else waits for them. The
   computer signs in, sends and reads, signs lists with the key that it has, and becomes a device if
   another one has the account key's place. It does not ask the others for the locked key either,
   because it has just got it (`State_lacksLockedKey`).
3. **What the others are told: nothing.** A computer says that it has a copy by sending that copy (4.2,
   step 5), and it does that only once it has taken it. So until then the others list it as one without
   the passphrase, or with an older one, and after a day there is a notice about it, which **Not now**
   puts off for 30 days. They send nothing again: the copy is here, and a yes after a year still works.
   The question costs no message at all (`testAComputerThatDidNotTakeThePassphraseIsNotCounted`).
4. **What a no means later.** The same copy is never asked about again. A later one is, because it can
   be the user's own. `offered_key_refused_at` has the time up to which nothing is asked: the time in
   the copy, but never one in the future, or a stranger who dates a copy years ahead would silence the
   question about the user's own. Somebody who goes on sending new copies gets one question for each
   answer of the user's, and never more than one at a time, and they take the same 176 bytes each time.
   **It was me after all** on the page takes the copy that was refused, as long as no other came.
5. **The other ways in which a locked key comes:**

   | | Asked? |
   | --- | --- |
   | A key backup is restored, or the key is taken from one | No. The user has just typed its passphrase. A copy that waits and counts for more than the file's still waits after it. |
   | Messages are added from a backup | It brings no key |
   | `account.dat` is lost | No. There is nothing to keep, and without the key this computer could do nothing. But while a copy waits or was refused, neither that one is taken nor one that counts for more: a later one is asked about, as with a key. One with an earlier time is taken, so that the user's own comes back; a stranger who knows of this can choose such a time (below). |
   | The user types a passphrase here while a copy waits | No. Theirs gets a later time than the one that waits, so it counts for more everywhere, and the question ends with it (`Config_nextLockedAt`). The notice about the other computer stays. |
   | Two copies of one second | Of two that wait the one that counts more is asked about. After a yes to one from the second of the passphrase that was here, the others are asked for everything, because what is noted of them goes by the time alone. |
   | The user has said "It was me" to the computer that took the account key's place, before the locked key came | Yes. What the user knows of a computer, or its name, says nothing of a passphrase, and the time in a copy is the word of whoever made it. Mostly both come within seconds, and then there is one question. |
   | This computer was removed while a copy waited or was refused | It offers **Add this computer again** (below) |

6. **One question for one event.** If another computer got a key of its own because of the passphrase,
   **Yes, it was me** answers for both. After a no the notice of that computer does not ask again but
   says what to do, with **Remove it…**.

   The texts are for somebody who does not know what a key is, and who proves who they are to the
   person who runs the server with their voice or face (the maintainer, 2027-01-02). So they say what
   a click does and not what becomes of a key. The page first says that the other one can come back at
   any time and that this account needs a new one in its place. Then it has the steps in the order in
   which they can be done: remove every computer that is not yours, because one click stops the other
   one for now; talk to the admin by voice or camera, because a new account may need their invite;
   make the new account; the admin bans the old one and gives the new one its roles and rooms; tell
   your friends in the same way.
7. **The danger of waiting.** Until the answer a computer that had the clear key goes on having it,
   also when the passphrase was the user's own. So the notice comes before every other one except that
   this computer was removed, it has no **Not now**, and it says that the new passphrase does not work
   here until then. Settings → Devices says the same under the passphrase, and has the steps after a
   no. On the computer on which the passphrase was set the row of the other one says: "Start HayChat
   there, and say that it was you who set it."

- **A computer that the stranger removed comes back with its key.** Removing the others is the first thing
  that a stranger would do. Until #463 a removed computer offered **Add this computer again** only when
  nobody was left on the list (12.1). Now it does so too when it has the account key and a copy waits
  or was refused. It says that somebody else can use the account if it was not the user who removed it
  (`State_canReturnWithKey`).
- **After a no the client stops asking for a passphrase.** "Protect this account…" stays on the page,
  but neither the reminder nor the notice after a loss comes: the user is to make another account.

What it does not help against:

- **The stranger can do the same.** They can remove the user's computers as often as the user removes
  theirs, and read along in between. Who stays is who does it last.
- **A removal without a passphrase** looks like one of the user's own. Somebody who only adds and removes
  computers leaves no copy, and the removed computer does not offer the way back then.
- **A computer that was off during the whole attack** and is removed before it has heard of the
  passphrase does not offer the way back, as in v0.1.0-rc9. Nothing on it tells a stranger's removal
  from the user's own, and there the button would be worse: whoever has a lost computer with the clear
  key could undo its removal with one click.
- **A lost computer that was online between the passphrase and its removal** has that button, if nobody
  said yes there. With a clear key on it, whoever has it could come back without the button too. With a
  passphrase from before, the button asks for that one.
- **Two passphrases at once.** The time in a copy is the word of whoever made it. A stranger can
  choose one that counts for more than the user's own, and then this computer asks once, about the
  stranger's. The time in the question tells a user that something is wrong only if it is one at which
  they set none. A yes takes the wrong one. A no also silences the user's own earlier copy on this
  computer, which goes on with the key that it has. When the user changes the passphrase on the other
  computer, this one asks again (`testANoAlsoSilencesAnEarlierPassphrase`). That is why Settings →
  Devices says of a computer only that it has a passphrase that does not work on this one.
- **A computer that has lost its `account.dat`** remembers one copy, and as long as it does, it takes
  every copy with an earlier time without asking, also one that the user never saw: it looks like the
  user's own, and the time is the word of whoever made it. Nobody has an earlier copy from a stranger by
  chance; one made for this has to come before the user's other computers answer. The user's own
  passphrase then does not come back by itself. A key backup or a changed passphrase brings it.
- **A folder that was put back from before the passphrase** has forgotten the answer and asks again. So
  does a copy that was dated years ahead and refused, if another one took its place in the meantime.
- **A computer on which the user never answers** keeps the clear key for as long as that is so.

**The way out of a stolen account** is a new one. Since #468 HayChat makes it on the computer that has
the old one, and takes that computer off the old account's list first if it can
([client-configuration.md](../client-configuration.md#a-new-account)).

Tests: `client/offered_key_test.odin`, and steps 13, 14, 16, 18, 23 and 24 of `./dev.sh live --devices`.

**What is in which file**

- **The lists stay in `config.json`,** because they change in one write with this computer's keys
  (12.1), and that is what counts. `account.dat` has a copy as of its last write. It is read at the
  start and joined like lists from a server: an old `config.json` that somebody puts back does not
  bring a removed computer back, and the removal it learns brings a new encryption key
  (`testALockedProfileStarts`).
- **`account.dat` is still a file of its own,** although a client from before `config_version` that
  drops unknown entries is refused by the server anyway. It is the only thing on the computer that can bring
  the account back, and it does not get lost with a `config.json` that somebody deletes or edits.
- **`config_version` is 3 for every profile,** with or without a passphrase. v0.1.0-rc8 and every
  other client that reads the entry says "this profile was used by a newer HayChat", ends, and
  changes nothing. Without that, rc8 would call a missing `private_key` a damaged profile, which is
  safe too but says the wrong thing. No client makes a new account from such a file.
- **`account_key_locked` says that the key is missing on purpose.** Without it a `config.json` without
  `private_key` is the error that it always was (`testALockedProfileThatIsNotWhole`).
- **A file in the way is never overwritten.** An `account.dat` of another account, or one that does
  not read, is renamed to `account.dat.kept-<random>`. One beside a missing `config.json` stays: a
  new account starts, and the first locking renames the old file.
- **When `account.dat` is lost,** everything goes on but the account key. The other computers have it
  as well: this one asks them for everything, once each time it is started, and has it back as soon
  as one of them answers, which each does at most once an hour (`testALostLockedKeyComesFromTheOthers`).
  A notice says so too, with the way to a key backup (`testALostLockedKeyComesBackFromABackup`).
  **Not now** puts the notice off for 30 days, and Settings → Devices goes on saying it. Whatever asks
  for the passphrase leads to the same page then, because there is nothing that the passphrase could
  open (`testAMissingKeyCanBePutOff`).
- **A folder that was put back from before the passphrase** has the clear key again, and the others
  have told that computer everything, as far as they know. If it was the first computer's, it is a copy
  that becomes a device (10.3) and is told everything. If not, the account's lists say that the account
  key was replaced. A computer that knows that and still has no locked key after a minute asks the
  others for everything, and its user about what comes (`testAnOldFolderIsLockedAgain`). It asks the
  others again after 30 days if nobody had one (`passphrase_seek_after`). That is how long the servers
  keep the question for a computer that is off, so asking earlier would add nothing. Until the answer
  the others take it for a protected one. One rare folder waits longer: one that is put back from the
  30 days after a question that nobody could answer, and from before the passphrase. It keeps the clear
  key until they are over, or until the passphrase is changed.

**What a thief finds**

| Where | What is in it after the locking |
| --- | --- |
| `config.json` | This computer's own key and its encryption keys, the older ones too. With them the thief is this computer until it is removed. Not the account key. The paths of the key backups. While a passphrase from another computer waits for the user's answer, or was refused, the account key locked with that one (`offered_locked_key`): the thief can try passphrases on it. Without a yes, a computer that had no passphrase has the clear key too. |
| `account.dat` | The locked account key, so the thief can try passphrases. The account's lists, which are no secret. |
| `storage.key` and `cache/` | The messages of this computer: the first opens the second. No key of the account. |
| `keys/` | Contacts' keys and room keys, as before |
| `keys/…/own-messages.dat` | What this computer has told the others, as hashes, and for a moment what is queued. Of the locked key 16 bytes of a hash, so there is no old copy to delete after a change. |
| `haychat-….tmp` | Only after a crash: the bytes that were being written, so perhaps the clear key. Deleted at the next start. |
| `account.import-…`, `account.dat.kept-…` | A locked key, never a clear one |
| **Places that the file system has not used again** | **The old `config.json` with the clear key, if there was one on this disk** |
| **Copies that something else made:** snapshots, backups of the disk, the folder that very old Linux clients used | **The same.** HayChat knows only the last of them and names it under **Old files…** |
| Key backups on this disk | Version 4: the locked key. Version 1 to 3: the clear key, behind the passphrase that the file was given. |
| Swap and hibernation files | What was in memory at that moment. The account key is there only while it signs, the passphrase while it is typed and used. |

- **The old bytes of `config.json` are not overwritten.** An SSD, a file system that copies on
  write and every snapshot put the new bytes somewhere else, so it would be a promise that HayChat
  cannot keep. The user guide says that they can be there, and that encrypting the disk is what
  helps. For a computer that had the account before the passphrase, this is the weakest point of the
  design. A user who has reason to fear that needs a new account.

**What a thief can do, alone and with a dishonest server**

| | Alone | With a dishonest server |
| --- | --- | --- |
| No passphrase yet | Has the account for good. Can add computers, and add itself again after every removal. The user sees "A device was added". | The same, and the server can keep that from the user and the contacts |
| Passphrase, not removed yet | Is this computer: reads and writes. Cannot add or remove a computer. | The same |
| Removed | Nothing new. Keeps what is on the computer. Cannot sign in, and cannot be added again without the passphrase. | What section 3 says: reads what those write who have not heard of the removal |
| Knows an old passphrase | Opens the locked key on a computer that was stolen before the change, and every key backup from before it. Nothing takes that back. | The same |

- **What the thief can guess.** Five words are one of 2.8 × 10^19 (64.6 bits). At 100,000 guesses a
  second, for which about 10,000 processor cores would be needed at 0.1 s each, half of them take
  four and a half million years.
- **What the server alone can do.** It never has the locked key in a form that it could guess at:
  between computers it goes encrypted for their devices. It can refuse the list, and then the clear
  key stays where it was and Settings → Devices says so. It can keep the locked key from another
  computer, which is then named as one without the passphrase, or keep back that computer's answer,
  with the same result. It can say that it took the list and
  forget it: every sign-in gives it again. It cannot make HayChat replace a copy by an older one, or
  take one of another account (`testALockedKeyFromAnotherComputer`), and it cannot make it ask for
  the passphrase, except by the question about copies (10.2), which the user has to answer first.
- **A computer without a copy asks about the first one that comes,** and has nothing to compare it
  with. When the passphrase was set and then changed while that computer was off or new, the server can
  give it the first message and keep back the second for as long as it likes. The computer then opens
  its key with the passphrase of before the change, and its user hears nothing of the new one. The
  other computers do not count it as one with the new passphrase. The server cannot make up such a
  copy or take one from elsewhere: it has to be in a message that a computer of the account wrote for
  this one. The newer copy takes its place as soon as it comes, on any server that both are on.

**Which computer is which**

- **A list cannot say that one device took the place of another.** It says that the account key was
  removed and that a new key was added. Section 4.2 wants contacts to see no new computer, so both get the
  same second, and nothing else that HayChat adds may get that second. When exactly one device was added in the
  second in which the account key was removed, it is the same computer
  (`common.deviceAfterAccountKey`): contacts do not read that one was added but that one took the first
  one's place (#453, 12.1), and the computer keeps its name and its date. With two it is not clear which one, and both are shown as added.
- **Which one it is has to be stored.** Lists join, and of two removals the earlier one counts. So
  somebody who has the clear key from before the passphrase can sign a list that dates the removal
  back and adds a device in that second, and in the joined lists that device then looks like the
  user's computer. The rule therefore counts once: the first list that says that the account key was
  removed decides (`common.KnownDeviceLists.successor`), and a device that was known before is never
  the answer. A device that comes later in that way is "A device was added to your account", without
  a name and with its own date, and contacts get the line. The answer is in `config.json` for the
  own account (`account_key_successor`) and in the pin for a contact (key store format 12; 11 is
  part 6A's). `none` is an answer too: the user removed the computer with the account key.
  `testADeviceThatIsDatedBackIsNotTheUsersOwn`, `testContactsSeeADeviceThatIsDatedBack`.
- **What that cannot help against.** A computer or a contact who hears of the passphrase and of the
  list that is dated back at the same time, in one joined list, cannot tell them apart and takes the
  earlier one. The user's other computers still say that the user's own computer was added. A key
  backup whose lists name a device that the user does not know restores without an answer
  (`none`), so nothing is taken for the user's computer that is not.
- **A list from before this rule** can look the same: rc8 and `main` before this part removed the one
  and added the other in one second when a copy or a restored computer took the first computer's place
  among five. Three things follow from that.
  - The line "added a device" is missing at the contacts.
  - The removed first computer, started with this version, takes itself for a copy from before a
    passphrase, as in the next but one point. While five computers are active it asks which of them
    goes. When a place has become free it gets a key of its own and is active again **without a
    question**. It says "This computer is now a device of its own.", and the others say "A device was
    added to your account" with **Remove it…**. It has the clear key, so no list could keep it out
    in any case. The tester guide says it.
  - The account's other computers look for a locked key that nobody has. Each of them asks the others
    for everything a minute after its start, and then not again for 30 days
    (`testAnAccountWithoutAPassphraseIsNotAskedForItAgain`). Once the account has a passphrase that
    ends.
- **The user's own computers are told all the same.** "Desktop got a key of its own, because your
  account has a passphrase now", with **It was me** and **Remove it…**. A copy of the profile whose
  place was taken reads "Another computer has taken this one's place in your account" first, and then
  that it is a device of its own now (#453). A thief who has the clear key
  can write the same into a list, so no computer takes a new key as known by itself.
- **A copy of the profile from before the passphrase** that is started for the first time finds
  itself removed from the list, by the account key's entry. It is not told that it was removed but
  becomes a device, as in 10.2, or asks for one of the five places (`testAnOldCopyComesBack`).
- **A computer that was removed does not lock itself.** It would sign a list that adds it again
  (`testAComputerThatWasRemovedDoesNotLock`).
- **Locking takes one of the 64 places** that an account ever has, on the computer that goes by the
  account key. When none is left, the key could never go from there. So HayChat refuses with the
  reason before it takes a passphrase: on the page, for the first key backup, which would set one,
  and in the harness, and it does not remind the user (`testAFullAccountIsRefusedAPassphrase`). Such
  an account can add no computer either. A computer of the same account that has a key of its own
  can still set the passphrase and is protected by it. The first one then keeps the locked key next
  to the clear one, and Settings → Devices says there that the key stays on it.

**The key and the passphrase in the running client**

- **Everything that signs a list goes through one place.** A change that needs the account key
  answers `DeviceChange.Locked` when it is not there, and only the window, which knows what the user
  wanted, asks. These are: adding this computer again, removing another, one of the five that goes,
  a copy that becomes a device, a free place for a copy that waited, and joining lists
  (`testEverythingThatSignsAsks`). Everything else is signed by the computer's own key: sign-in,
  messages, the member log, the encryption key's bundle.
- **Joining lists needs the user now.** When computers change the account in several places at the
  same time there can be more than the four newest lists that a signature can name (5.4). Until now
  the client joined them by itself. In a locked account it asks once. Until then this computer can
  send nothing, a message without encryption neither, because every signature names the lists. The
  notice and the composer say so (`testNothingIsSentUntilTheListsAreJoined`).
- **"No, it is gone" is signed at the restore.** The old computer is removed only when this one has
  its messages (12.1), and by then the key is locked again. So the list that removes it is signed
  while the passphrase is there, kept in `own_devices[].removal`, and used later. Lists join, so it
  still fits whatever was changed meanwhile.
- **"No, it is gone" stays until the computer is off the list.** The key can be locked between the
  restore and the removal, by this computer's own page or by a locked key that arrives, and then
  there may be no list that was signed for it. The mark in `own_devices[].gone` is kept and the
  notice "Desktop is still on your account" asks for the passphrase. It is dropped only when the
  lists show the computer as removed. While a server has not answered whether it took the newest
  list, this waits, for as long as the messages may take (`client/gone_device_test.odin`).
- **The computer that is gone can have another key by now.** A version 1 to 3 file of the first
  computer names the account key as its device, and after the passphrase was set that computer has
  a key of its own. The removal is signed for the device that is in its place now
  (`KnownDeviceLists_currentDevice`), and the question whether the computer is still in use is asked
  for it too. When the file's lists and the servers' lists do not say which device that is, nothing
  is removed by a guess: the user hears of the device as an added one.
- **Every other answer `Locked`** was gone through. Removing, choosing which of five goes, "Yes,
  there is a copy" and "Add this computer again" ask for the passphrase and do nothing before it. A
  copy that becomes a device by itself still has the clear key, so it cannot get this answer.
- **A key is made from the passphrase on a thread of its own,** one at a time. The thread has copies
  of what it needs and writes nothing. The interface's thread writes the files. The harness does it
  on its only thread.
- **One passphrase opens one action.** It is asked for each time and never kept.
- **The question which of the five computers goes comes before the passphrase,** so that nobody types
  it for a page that they leave (`testWhichOneGoesComesBeforeThePassphrase`).

**Key backups (10.4)**

- **File version 4** has the account's public key and the locked key in the place of the open one.
  For each computer it also says since when that one has the key only locked, or a computer that is
  set up from the file would call the one that wrote it unprotected
  (`testARestoreKnowsWhichComputersAreLocked`).
- **A first backup gives the account its passphrase.** There is no way to write a file with the clear
  key any more. In an account that has a passphrase the user types that one, once, and it is checked
  before anything is written.
- **Restoring a version 4 file** gives a locked profile at once: a key of its own, the locked key
  written, no clear key at any moment. **A version 1 to 3 file** in a new profile gives an account
  without a passphrase there, as before. The other computers then send their locked key (4.2, step 5),
  and the clear one goes. Over a profile of the same account that has a passphrase, the locked key
  stays, and of two locked keys the later one does (`testWhatARestoreDoesToTheAccountKey`).
- **"One more passphrase"** is asked for when the key in the file is locked with another one than the
  file. HayChat writes no such file, because it takes one passphrase for both. The format allows it,
  and a file of a later version might have it (`testABackupWithTwoPassphrases`).
- **Files with an older passphrase** are the ones in `key_backups[]` whose locked key is older than
  the one of now (`locked_at`). When the file was written does not say it: the passphrase can have
  been set on another computer before that, or in the same second. The list knows only what this
  computer wrote, and the page says so. **They are deleted** makes HayChat forget them; it deletes no
  file.

**When the user is asked**

- **The question about a new passphrase comes before everything that asks for one,** also before the
  question which of five computers goes. Only a computer that was removed does not ask it.
- **The order of the notices goes on after the ones of 12.1:** a place is free for this copy, lists
  have to be joined, a computer that is gone is still on the account, another computer has a new key,
  then the reminder to set a passphrase or that the key is missing here, computers without the
  passphrase, old key backups, and the yearly question. One is shown at a time.
- **The reminder** comes from the second computer on. **Not now** ends it for 30 days. It never stops
  anything else (`testAPassphraseIsAskedForButNeverForced`).
- **Computers without the passphrase** are in the list at once and in a notice after a day. On most
  of them the user has answered the question before that.
- **"Do you still know it?"** comes a year after the passphrase was last typed, for whatever reason.
- **An account with one computer notices nothing** until it writes its first key backup. The two
  boxes are the same as before, and the passphrase in them is the account's from then on. Later it is
  asked once a year whether the user knows it.
- **Removing a computer in an account without a passphrase** still works without one. That a lost or
  stolen one makes the user set it (4.2) came with the dialog of 6C, which knows the difference.

**How the passphrase gets to the other computers**

- **The locked key is told like a contact, and not queued.** Section 4.2 has a queue that keeps the
  copy for each computer. With the cursors of 6A `account.dat` is enough: `own-messages.dat` notes
  the number and a hash of the copy, and for each other computer up to which number the servers have
  everything. So there is no second copy of the locked key on the disk that a change would have to
  delete, a computer that was off gets the last one only from whoever tells it, and a computer that
  is added later, or whose `own-messages.dat` is lost, gets it without a rule of its own.
- **A computer tells it only once the clear key has left its `config.json`.** So the copy says two
  things, and the second is the confirmation of 4.2, step 5: its sender is protected by this copy.
  Every computer that takes one tells it in its turn. `locked_key_devices[]` has only what came
  back (`confirmed_at`).
- **What arrives together is looked at together.** A computer that was off while the passphrase was set
  and changed finds both copies in its mailbox. It asks about the last one alone, and never has the
  other one on the disk (`testAPassphraseReachesEveryComputer`, and step 18 of `./dev.sh live
  --devices`). If the disk is full the message stays on the server and comes again
  (`testALockedKeyThatIsNotStoredComesAgain`).
- **The steps begin a moment after a copy was taken,** and not while the messages are read. The first
  one gives a computer that goes by the account key another key, and that ends its sessions.
- **Computers that are on no common server** cannot say to each other that they have the passphrase.
  A third one that both can reach gives them the locked key, but its word that the other one has
  taken it would be only a word. So the notice leaves such a computer out, and in Settings → Devices
  its row says: "It is on none of this computer's servers. Look there whether it has the passphrase."
  A server is common when it has seen the other one, or its keys came from there.
- **A computer that was added later** has heard nothing from one that was off since, also when that
  has had the passphrase for long. Its row says what is known, and not more: "As far as this computer
  knows, your passphrase does not protect that one yet. Start HayChat there, and say that it was you who
  set it."
- **A removed computer gets nothing:** it is no recipient from the moment on that the sender knows of
  the removal, and the servers delete what still waits for it
  (`testARemovedComputerGetsNoLockedKey`).

**What the first computer had said, when it gets another key**

- **It stays the same computer's word.** `told_by`, `via` and `told_device_names[]` name the first
  computer by the account key until then. When a computer learns which key has taken the account
  key's place, it changes them to that one, and the name that the user gave goes with it. Otherwise
  a mark would look as if two computers had said it, and 6C could not find what a stolen first
  computer said by the key that is removed. What still comes under the old key later is noted under
  the new one too (`testWhatTheFirstComputerSaidFollowsItsKey`, `testNamesFollowTheFirstComputersKey`).
- **The first computer tells the others everything once more.** With the account key's entry the
  servers delete what it had sent and nobody had fetched, and which messages those were it does not
  know. This happens once to an account: one set for each other computer, which changes nothing
  there. What it had queued goes on, and the others do not repeat anything to each other, because
  for them no computer has gone (`testQueuedItemsFollowTheFirstComputersKey`).

**What a stolen computer can send as a locked key**

| It sends | What comes of it |
| --- | --- |
| anything that the account key has not signed | It is dropped. One signature is checked for it. |
| a copy that was changed, for example to a cost that no computer has the memory for | The same: the signature covers the cost. And no copy that arrives is opened, whatever it says: argon2id runs only when the user has typed the passphrase. |
| an older copy, or the one that everybody has | Nothing. It is told as a computer with an older passphrase, or with the one of now. |
| many, in one message or in 32 | Of all that arrive together one of each sender is looked at, the one that says it counts most (`testAStolenComputerSendsLockedKeys`). So a message costs at most one more signature than the one that every message costs, and the server takes 4 a second. |
| "I have the passphrase", though a clear key is on it | Only that: the notice about it goes away. A thief who can say it has the clear key, and then the account is lost anyway (the table above). |

With the clear key from before the passphrase a thief can sign a copy of their own, with a passphrase
that the user does not know and any date. Each of the user's computers asks about it and keeps its own
key until the answer (#463, "Asking first"), so the user can still remove the thief's. Whoever has had
the clear key has the account for good all the same.

**The last date.** The greatest number is refused as a date, so one more than a date never starts at
zero again. That alone would only move the end: a copy could be dated one second earlier, and the next
one would need the date that is refused. So the next one gets the same date then, and its bytes decide,
as for two that are set in one second. The user can go on changing the passphrase, though it may take
more than one try, unless the thief has made the copy with bytes that no other can exceed
(`testACopyOfTheLastSecondDoesNotEndTheChanges`). No rule could prevent that without comparing the date
with the computer's clock, and then a wrong clock would keep a user from their own passphrase.

#### Removing a lost or stolen computer (6C)

6C came in two parts: first the word that a computer was lost, what is taken back, the questions about
rooms, the answers and the server's help, then the dialog that asks "Was it lost or stolen?" and what
the removed computer offers. The harness can say the word too (`device-lost`).

**The dialog**

What can go wrong here is the person: in a hurry, on the last computer that is left, or removing the
wrong one. So every page says before the click what happens at once and what can still be changed.

- **The click that locks the computer out comes first.** **Remove…**, "Yes", the passphrase, **Remove
  it**: everything else can wait, and is asked after that. Nothing is selected at the start, and the
  button does nothing before the question is answered.
- **An account without a passphrase sets one after the removal,** not before it as 4.2 has it. Whoever
  stands before this page has no time to think of a passphrase, and the clear key on the lost computer
  is there already. The page says that it can come back in with it. The page for the passphrase follows
  by itself when the computer did nothing that the user is asked about. Otherwise that page comes first,
  because somebody may be reading along. **Cancel** leaves the account without a passphrase, and a notice
  without "Not now" stays until there is one.
- **"I do not know" since when is preselected** (12), and says what follows: HayChat asks about
  everything. A day can be named later, on a page of its own behind **Removed computers…**, and changes
  neither what was answered nor what was taken back.
- **"It was lost or stolen…"** stands beside every computer there that was removed as "not used any
  more". It needs the passphrase, because the account key signs the word.
- **Servers that the user is not signed in to** are named before the click and after it: there the
  computer can sign in until HayChat has been there once.
- **On the last computer that is left** without a key backup the page says so: before the click when
  the other one is not used any more, and after it when it was lost, because then the click comes first.
- **With five computers** the page that asks which one goes keeps "not used any more", and points to
  **Removed computers…** for one that was lost. It shows whole names, because no page asks again.
- **A restore asks as well** (10.4). If the computer that wrote the file is gone and was lost, it is
  removed at once and not first asked for what it still has. "I do not know" then counts from when the
  file was made: what is in it was good, because the user made it. The file can be from an earlier
  computer than the one that was lost, so the question names the computer, with its days. The file may
  not know the lost one at all. So when its own computer was called lost, the page after the restore
  lists the account's other computers, with **Remove…**, and more come with the first sign-in. After any
  other answer that page does not come, and a lost computer is removed under **Devices**.
- **The page after it says "locked out" only when that is so:** every server has answered that it has the
  new list, and the account key on the computer is behind a passphrase. Otherwise the computer "is
  removed from your account", with the servers that have not answered. The page changes by itself.
- **It says when it does not know how the key is kept there.** An account's first key backup sets the
  passphrase, and is written before the open key is gone from the computer: that waits for a server. So
  the file cannot say that the key is only locked there, and after a restore the page says when it is.
  A computer that was removed before the account had a passphrase has the open key for good, and the
  page goes on saying so. The lists tell that: the computer that goes by the account key gets one of its
  own as soon as there is a passphrase, so a locked key from just before then is the account's first one.
  After a change of the passphrase, or when the first computer was not running then, or is gone, nobody
  can tell, and the page says that it does not know. The first computer itself has the open key as long
  as no server of this profile knows another key of it, also when it was removed after the passphrase was
  set. Without a server the page does not know then, and a server that is not in this profile may know
  better.
- **"Tell your contacts now?"** says whom it goes to: everybody with whom there was a direct message
  in the last 90 days, at most 50 on each server. The text can be changed, because any
  message makes a contact's computer hear of the removal. The page opens again from **Removed
  computers…**, since at the removal there was perhaps no server to send it through.

**The computer that was removed**

- **It deletes nothing by itself,** as 12 has it. It offers to read its messages and to delete
  everything once its account's signed list says that it was removed, not because a server says so.
- **The deletion is not offered when no computer is left on the list.** Then this one may be all that
  the user has, and **Add this computer again** is there. The question also warns whoever did not
  remove the computer themselves: somebody else has their account's key then.
- **A mark goes to the disk first and leaves last** (`delete-everything`,
  [client-configuration.md](../client-configuration.md#deleting-everything)). Otherwise a crash in the
  middle could leave a profile that the next start takes for a new one, with a new account beside the
  old messages. With the mark every start goes on with the deletion, and loads nothing. It names the
  account, because a client from before the mark makes a new one in the same folder: a `config.json`
  that is not known to be the marked account's is never deleted at a start. One that cannot be read at
  the moment, or a mark that cannot, is waited for, and then the next start goes on.
- **The keys go before the messages,** so nobody can read what a crash left. Nothing is overwritten
  first, because an SSD would not do it, and the page says that the disk may still have parts.
- **Nothing outside the profile is touched.** Each step goes from an open directory to a name in it and
  follows no link: of one that has a name of HayChat's only the link goes. The profile's own path may be a link: then
  HayChat's files behind it go. Only names that HayChat gives are deleted. The page names what stays,
  says that key backups do, also the one this computer was added with, and names those that were made
  here.
- **Reading needs no server.** The reader takes the message cache, so it has the encrypted rooms and
  direct messages, without files. Rooms without encryption were never kept.
- **The names of rooms and people are in the key store since then** (`names`, format 14). Before, the
  client had them from the server alone, and this computer cannot ask one any more. They are written
  when a conversation is opened, when the server's lists arrive, and when messages come from a backup,
  and go with the messages: a room's name with the room's, and a person's when neither a conversation
  with them nor any room is left. They are not encrypted, like the pins beside them, and SECURITY.md
  says so.

**The user's word**

- **The account key signs that a computer was lost, since when, and when the user said so** (112
  bytes, [protocol.md](../protocol.md#a-computer-that-was-lost-protocol-60)). Section 8.1 wanted an
  answer to count only if its signature names a list in which the laptop is removed. The signed word is
  stronger: in an account with a passphrase a thief cannot say it at all, whichever of the computers
  they have, because the key is open for the removal only. So it counts whoever passes it on. The
  server needs it too, and gets the same 112 bytes.
- **It is in `config.json` in the same write as the list that removes the computer,** so neither is
  there without the other. It is never taken back. A later one can name another day, which does not
  bring back what is gone.
- **On another computer it has no effect until that one has the removal in its lists,** too. A server
  can hand out the word and keep the list back, and the word alone would take back what a computer in
  use had said. It is kept, and counts with the list. A word about the computer that hears it is
  dropped.
- A computer that was removed as "not used any more" can be called lost afterwards. Then everything
  below begins.

**What is taken back (11.4)**

- As "For 6C" above says: the lost computer's own words, what came through it (`via`), and names. With
  a day, only what arrived from then on. What others pass on later with the lost one in `via` is not
  taken in any more.
- **Every key store notes which words were used on it** (`lost_devices`, format 13). A store that was
  not at hand, one from a key backup, and one that the client did not get to before it ended have
  their turn when they are read.
- **The user reads whom to compare again** (`taken_back`) only where somebody was shown as verified and
  is not any more. If only the lost computer had said that this is the contact's key at all, the
  conversation says "not yet confirmed" and by whom, as after a restore. A contact that no server was
  ever seen to have is forgotten and met anew.
- A computer that was off when the lost one made a mark, and hears of the loss first, never showed that
  mark. So it asks nothing, although another computer of the user's does.
- **One case takes back too much:** a computer that was off for long hears a good mark only after the
  named day, through others. It arrived there from then on, so it goes. The user compares once more.
- The dialog **Verify encryption…** says "(named on that computer itself)" behind a title that the
  user did not give here.

**The questions about rooms (8.1, D33)**

- **They follow from the log alone** (`roomLostWalk`): everybody whom the lost computer let in and who
  is still there, whom it made a manager, whom it took out, and who may invite people. The same goes
  for what was done by somebody it had let in or made a manager, until the user says that this one may
  stay. The walk needs nothing from the time before, so a computer that was off, one that was restored
  and one that was added later ask the same.
- **Also asked about is the manager's role of somebody whom it had let in, whoever gave it.** Bob makes
  Mallory a manager in good faith, and Mallory lets Eve in as one. Without this rule nobody would ask
  about Eve. The role also outlives being taken out: a manager lets themselves in again, so it goes
  first when Mallory is taken out. And it can come after Mallory has left. So she stays the lost
  computer's guest until somebody honest takes her out or lets her in: her own leaving, an entry of
  the server's and one of the lost computer's do not end that.
- **One way back raises no question:** somebody who has the manager's role from an honest member, and
  whom the lost computer had only let in again. Once taken out they let themselves in by that role.
  That is the honest member's doing, and the log looks as if the lost computer had never been there.
- **The last entry about somebody decides,** also when the lost computer has only put back what it had
  changed. The user may have thrown Mallory out on the laptop, and the thief lets them in again there:
  the log shows the same computer both times. So the user is asked about everybody whose last entry is
  the lost computer's. That is more to read, and **All of these may stay** answers it with one click.
  Changing back who may invite people never opens the room: "every member can invite" is always asked
  about, and undone to "only admins".
- **They are about all of it, whatever day the user named.** The dates in the log are the lost
  computer's own word.
- **Entries that the server wrote** only ever take something away, so they answer a question and never
  raise one. Whoever left by themselves is not asked about, unless they are given a role after that.
- **Taking somebody out does not stop the room.** Only what lets people read holds the messages back:
  let in, made a manager, let every member invite. The user is asked about people who were taken out,
  and about a rule that the lost computer made tighter, too, and can write meanwhile.
- "May stay" is about what was asked. If the lost computer is found to have done something else to the
  same person, that is a new question. "Take out" also holds for what is found later.
- **Rooms without encryption are not asked about.** They have no signed list of members, so nobody can
  tell who was let in by which computer. The grey lines and the Members page are all there is. The same
  goes for an encrypted room that the user is no longer in, whose log the server does not give out.

**The answers**

- They are items of kind 7 in the urgent lane, as 6A had reserved it: the word, and the answers about
  one server's rooms. **A computer tells only the answers that were given on itself.** So an answer is
  always the word of whoever sent it, and is gone if that computer turns out to be lost too.
- Of two answers the later one counts. **None is later than when it arrived here,** as for names, so
  nobody can date one that outranks all others for good. Two that arrive at once go by their own dates,
  unless one is dated more than a day ahead. What the user says here counts whatever came before. If the clock of one computer is up to a day ahead, an answer that is changed on another one
  gets a time just after it, so that the first one takes it for later, too.
- **Every computer keeps the last answer of each of the others,** and asks which one counts when it
  needs it. So an old message that the server hands out again changes nothing, and what a stolen
  computer answered takes no honest answer with it when it goes. A store keeps 16,384 of them, and at
  most a quarter from one other computer, so that a stolen one that nobody has missed yet cannot take
  the place of all the others.
- **The computer that was answered on undoes it, and the others only after 30 seconds,** in case that
  one was switched off. Otherwise all of them would sign the same entry at once, and all but one would
  be refused.

**Undoing**

- The table of 8.1, one step at a time: first the manager's role, then who may invite, then the
  person. Each step waits until the log shows the last, and is tried again after a pause that grows.
  Refusals are not shown as errors.
- **Somebody who may manage the members and is no manager** has the server take the person out, as on
  the Members page. 8.1 knew only managers and everybody else. It is not offered while the person is a
  manager, who could come back.
- A member asks the server for help (D40) without another click, as soon as a day is named and the lost
  computer had let the person in itself. If the server refuses, the room says why: too early, or too
  long ago.
- **"Let Mallory stay" is in the strip above the room and on the page, and not in the grey line.** The
  strip is there as long as the room waits, and the page always. A button in the middle of old messages
  would move with them.
- "Write to the members" leaves out whom it is about. Return does not send it, because it goes to
  several people at once.

**What a thief can do**

| They try to | What comes of it |
| --- | --- |
| stay in rooms through somebody they let in | The person is asked about on every computer of the account, and so is everybody whom that person let in. Until the answer none of the user's computers writes there. The other members write on, and see the grey line: for them nothing is wrong until a manager acts, the server helps, or the user tells them. |
| answer for the user | The lost computer's answers are not taken in. On another computer that is in their hands and not yet reported they can answer. None of them outranks what the user says after it. They go when that one is called lost too, and what the user had said elsewhere counts again, or the question is back. |
| throw others out with the server's help | Only people whom this account's removed computer let in itself, within the 90 days. That needs the account key's signature, which a thief does not have if there was a passphrase. |
| use the word when they get hold of it | It names one computer that is off the list for good. Whoever sends it to the server has to be signed in as the account. Another stolen computer could do that, and could take out those whom the first one had let in. |
| hide what they did by dating it years back | The questions do not go by dates, and the server goes by its own clock |
| take the user out of a room, or take their role | The page says so, and who can bring them back. HayChat cannot do it. |

**What a dishonest server can do**

| It can | What comes of it |
| --- | --- |
| keep the removal out of the log | The messages wait, as D34 has it, although everything else is undone. The live proof holds that. |
| not write the undo, or refuse to help | A minute after the last step that the log shows the room says so and offers to write to the members. The computer keeps trying and writes nothing. |
| hold back the word or the answers | The other computers ask the user themselves when they hear of the word, on any server. Until then they know at most that the computer was removed, and go on as for one that was not lost. |
| write a `Remove` by itself | It always could, in every room |
| say "removed" though it did not do it | The log counts and not the answer |

**The honest user**

- *Clicks "Take out" for a friend:* "Let … stay" and "May stay" change it as long as the friend is
  there. After that they are added again as anybody is.
- *Calls the wrong computer lost:* the word stays. That computer is added again like any other and gets
  a new key, which the word does not name. The marks it made have to be compared again.
- *Has one computer:* there is no word, no message, no file and no question. `State_lostDevices` is
  empty, and every path here ends there.
- *Had one computer, and that was stolen:* the key backup on another one is the way (10.4). Without a
  backup nobody can lock the computer out, and the user guide says so first of all.
- *Removes the wrong computer:* it is off the list for good, and is added again like a new one. Its
  messages stay on it until its user deletes them, and the question there warns whoever did not
  remove it themselves.
- *Deletes everything on the wrong computer:* that is offered only where the signed list says that the
  computer was removed, and only after a second click on a page that says what goes.

**What happens when the client or the server ends after any step**

| It ends after | Then |
| --- | --- |
| the config was written with the list and the word | The next start takes back what is left in each key store, sends the list and the word, and asks |
| some key stores were written | Each says which words it has had. The others have their turn. |
| the answer was written to the key store | It is told and undone from there |
| an undo was sent | The log shows it, or the client sends it again. A second one is refused for its version and changes nothing. |
| the server wrote the `Remove`, before it answered | One transaction writes it. The client sees it in the log. |

**What stays open**

- The server cannot tell which computer signed with the account key before the first one got a key of
  its own (4.2). For whom that one let in before, a manager has to act.
- Between hearing that a computer was removed and hearing that it was lost, another computer can write
  in the room. They come by two ways: the list goes to the server, which hands it on, and the word goes
  from computer to computer in the urgent lane. By the list alone nobody knows why the computer was
  removed, and a server can hold the word back.
- **Whom others let in because the lost computer had opened the room is not asked about.** The laptop
  lets every member invite people, an old member in good faith (or an accomplice) adds Eve, and then the
  rule is closed again. The log shows only that Eve was added by somebody who may do so. While the room
  is open the user is asked about the rule, so it takes somebody in the room who acts in that time.
- **A message that is deleted is deleted in a room that waits, too.** That says nothing to anybody who
  should not read, so nothing holds it back. A change of a message waits like a new one.

## 13. How this fits forward secrecy (#85, PR #279)

### 13.1 Before or after the weekly key change? (D27)

**Decided by the maintainer: devices first.** F0 to F3, then MD1 to MD6, then F4. This section is
the record of why.

F4 replaces an encryption key every week and deletes the old one. With one key per *account*, only
one computer can have the current one.

| | **A. Devices first** (decided) | **B. Key change first** | **C. Key change first, only for accounts without a known second copy** |
| --- | --- | --- | --- |
| Two computers, both in use | Work the whole time | The second one can neither read nor write encrypted messages until the devices are there | Work the whole time |
| A laptop that is not started between MD5 and F4 | **A gap:** from the desktop's first key change until the laptop's first start. That change comes with F4, or earlier if the user removes some other device. | The same as above | **The same gap** as in A, but from C's F4 on, which comes earlier |
| Protection of old messages against a stolen key | Six packages later (25,000 to 29,700 added lines). Until then a stolen key opens everything, as today. | Now | Now for most people, later for those with two computers |
| Work done twice | None | F4's rules, tests and texts are written per account and then again per device. A guess: 2,000 to 3,000 lines. | The same, and one more state to explain |

- The first draft said that with A nobody ever has a computer that cannot read. That was wrong. **A
  and C have the same gap** for a computer the server has not seen yet. Nobody can encrypt for a
  computer they do not know of.
- HayChat is unreleased. So few people are exposed to a key thief in these months, and just as few
  have two computers today.
- What is left for A: nothing is written twice, and F4 becomes simpler, because "another copy
  renewed the key" is no longer an everyday state. Against A: a lot of changes to the encryption
  come before F4 and before the outside review (#83).
- If forward secrecy has to come sooner after all, C can be put in. It needs only the sign-in
  number, a small piece of MD2. F4 itself builds on MD1 to MD5, so MD6 and F4 could change places,
  too.

**The laptop that has not signed in since MD5** stays a stated limit. When it is started at last, it
becomes a device (section 10.2). It shows everything from before the desktop's first key change, as
long as the server has it, and everything from now on. Each row in between says "This message was
written before this device could receive it". Four things keep this rare (PR #279, section 9): the
release notes of MD5 and the notice of section 10.2 say "Start HayChat once on every computer you
use"; F4 does not come in the same release as MD5; the first key change is a week after the upgrade
to F4; and a backup file from the desktop closes the gap, with F1's **Only add the messages this
computer lacks** (section 10.4). Locking the account (MD6) opens no gap, because it keeps the
encryption key (section 4.2). *Removing* a device does: all others renew their keys then (section
10.5), so for a user who does that before F4 the gap begins on that day.

**F5 after MD6** (D28): a retention that counts devices needs a way to remove a lost one, or it
holds every message for 30 days.

### 13.2 What the two plans take from each other

PR #279 at 44e9790 already has this order, and it has taken over the points that the first version
of this section listed (its sections 9 and 11 refer to them). Its text counts for these; this plan
only builds on them:

| What | Where there | What is done here |
| --- | --- | --- |
| Envelope version 3, tree, order by account and key name | 7.1, D36 | Several wraps per account, larger limits, the device's signature (section 7.1) |
| A wrap with an unknown key name is not rejected | 7.1 | Needed as it is: the wrap may be for another device |
| Marks per device | 6.1, 6.2 | Built after MD2's server part, so they refer to `user_devices` from the start. A restored device has marks of its own. |
| Evidence kinds 4 to 6 with device key and named lists | 4.3 | MD3 and MD4 write them |
| "May this requester have the key?" in one procedure | 7.2 | MD4 asks it for a device (section 8.2) |
| Bundle version 3, "replaces", the answer with the signed bundle | 7.3 | MD2 brings the bundle. F4 brings the rest, per device. |
| A device's older keys open old wraps, and its names are told to the server | 9 | Section 6.3 (D38) |
| Removal deletes no wraps | 9 | Section 6.3. The removed device gets none from that moment on. |
| Backup version 2 with messages, import of only the messages | 9 | How a computer is added, and how a gap is closed (sections 10.4, 11) |
| Retention counts devices; a removed one does not count | 8.1, 8.3 | `user_devices` has what the statement needs |

One rule is added for a device that is off for a long time: contacts leave out a device whose newest
bundle is more than 60 days old, **if** the account has another device with a newer one. So nothing
is sealed to a forgotten laptop for years. It gets wraps again as soon as it has signed in. This can
only be used from F4 on, when bundles are renewed every week.

### 13.3 What has to change in PR #279's document

A list for its author. Nothing was changed there. It is about 44e9790.

1. **Status, section 9 ("F4 needs two rules from [MD]") and decision 11:** both rules are in section
   6.3 here. F4 no longer has to wait for them, and decision 11 can stay.
2. **Section 9, "From MD6 on, restoring makes a new device":** from MD5 on. A backup is MD5's way to
   a second computer.
3. **Section 9, "[MD] recommends MD8 before F5":** no longer. F5 needs MD6 and backups that contain
   the messages. The pairing code and the transfer are in [MD] 17 without a date.
4. **Section 9, what is in the backup:** between MD5 and F4 also the older encryption keys that a
   device keeps for opening. A former copy has its own key *and* the one all copies shared, and it
   is the second that opens the old messages on the server.
5. **Section 9, "Replace everything with the backup":** from MD5 on not on a computer that is an
   active device of that account (section 10.4 here).
6. **Section 9, export dialog:** the same dialog also opens from **Add a computer…**, and removing
   the tick at the messages needs the sentence of section 11.2 here.
7. **Section 7.1, "[MD] 6.3 hands the first device's wraps to the others too":** 6.3 now goes by the
   key names a device has told the server, as section 9 there asks.
8. **Section 7.3, "newer, and not one of its own":** the copy becomes a device only after the user
   has confirmed it (section 10.2 here). Until then it sends nothing encrypted. Only the very first
   conversion of a copy happens without a question.
9. **Sections 6.2 and 8.1:** when an account is locked (MD6), its first device gets a new device key
   and with it a new row in `user_devices`. The client reports its marks for that row from its
   cache.
10. **D18, "verified" after a renewed key:** MD2 already needs this, since MD5 renews keys after a
    removal (sections 5.6 and 10.5 here). F4 finds it done.
11. **Sections 9 and 12.1, the laptop that was not started since MD5:** the gap can begin before F4,
    with the first removal of a device (section 13.1 here).
12. **Section 11,** "these are the twelve points of [MD] 13.3" refers to the first version of this
    list. They are in the table of section 13.2 now.

Building MD3 added four (its document is in the repository by now, and MD3 did not change it):

13. **Section 4.3, evidence that a device signed:** the names of the lists have 16 bytes each, as
    there. The top bit of the byte with their number says that the row has the mark of section 5.5
    here. For a direct message the order is device key, number, names, the recipient's identity key,
    then the core.
14. **Section 4.3, the Removed record:** it has the delete's signature and not its `signer`. The
    signature is checked before the record is written and never again, so nothing is missing.
15. **Section 7.1, "From MD3 on the same answer also says that the sender does not know the newest
    device list":** it says that a wrap is missing or outdated (section 7.2 here). The client
    fetches keys and lists alike, because one answer has both.
16. **Section 6.3's table, "The sender's device list has not arrived":** also when the signing
    *device* is unknown. That wait ends with the server's answer: if nothing there explains the
    device, the message counts as finished and is not shown (section 5.5 here).

Building MD4 added five, all for F5:

17. **Sections 8.1 and 8.3, "`recipient_device_ids` from MD4 on":** MD4 did not add this column.
    `room_key_envelopes.recipient_user_ids` still names accounts, and each wrap names the *key* it
    was made for (`room_key_envelope_wraps.key_id`). F5 is the first to delete wraps that were
    fetched, so it is early enough if F5 adds the column and fills it from the wraps and the
    devices' keys. Until then it has to count all devices of an account, which only keeps a message
    longer.
18. **Section 8.2, "the sender's newest chain" stays:** it has to be the newest chain of every
    *device* of the sender (`room_key_envelopes.device_key`), and not only the account's. The server
    stores a message only on a chain whose envelope it has. A device whose chain is gone could not
    write until it makes a new one, and its client does not expect that.
19. **Section 8.2, the primary key of the wraps** is account and key name now, not the account
    alone. A statement that deletes "a device's wrap" has to go by the name.
20. **Sections 6.2 and 8.1, the mark of a new computer:** in a From join room it gets no key for
    what others wrote before the log had it. Its sync leaves those messages behind, so its mark
    stays before them, and the server would keep everything after them until the hold time. Before
    F5 deletes anything it has to be settled where the mark of a new computer begins. **It is**
    (section 12.1): such an item is finished once the server has said that it has no envelope.
21. **Sections 6.3 and 8.1, an item that is never finished:** a message or an edit by a device that
    the verified log had at its epoch waits until that device is known here, whatever the server
    answers (section 8.4). After 24 hours of being signed in the cursor passes it, but the mark
    stays before it for good. Only a dishonest server can make one, for a device of the log that
    this computer does not know. It needs no key for that, because the signature of an unknown
    device cannot be checked. The hold time still ends every single message after it, but as long as
    the mark stands there, the room keeps everything for 30 days instead of 7. F5 must not let one
    such item hold up a room's deletions for ever: the item has to go at the hold time too, and the
    mark of a device has to get past an item that is gone.

## 14. Before or after MLS (#268)? (D30)

MLS (RFC 9420) is the standard for encrypted groups. Its members are *clients*, so each device is a
leaf of the group's tree. RFC 9750 says about new devices that they get no history from the
protocol, and that the application must provide it (6.7).

**Before.** MLS needs an answer to every question of this document: which devices belong to an
account, who says so, how one is added and removed, and where its history comes from. MLS leaves all
of them to the application. Doing MLS first would mean answering them inside a far larger change.
Besides, that issue waits for the outside review and the first release.

| | |
| --- | --- |
| **Stays** (about three quarters of the work) | Device list and its rules, locked account key, sign-in, sign-in numbers, backups that make a device, own-device messages, removal, the whole user interface, device bundles (they become MLS key packages and credentials), sync marks per device |
| **Is thrown away for rooms** | Envelopes with one wrap per device for sender keys and voice keys, chain distribution, key requests and forwards per device, `SetDevices` as the start of an epoch: most of MD4. They already exist per member today, and MLS would replace them anyway. |
| **Depends on the design of #268** | Whether the signed member log stays next to MLS. If it does, format 2 stays. |

With MLS a change of devices costs less: about the logarithm of the number of devices instead of one
wrap for each. That is an argument for MLS in large rooms, not for waiting. At today's limit of 100
members the numbers of section 1.3 are bearable.

## 15. The order of work

**MD1 to MD6 are built** (section 19). Each package is one pull request that can be reviewed and
merged alone; MD5 needed two, and MD6 four. Sizes are added lines, estimated from merged packages of the same kind: account keys
(E1) had 4,735, encrypted direct messages (E2) 4,938, the member log (E4a) 6,605, room messages
(E4b) 6,078, registration (G1) 5,492.

| Package | Contents | Protocol | Migration | Size | What the user gets |
| --- | --- | --- | --- | --- | --- |
| **MD1** Basics | `common/`: list, merge rules, signature wrapper, bundle version 3, log format 2, `logHash` in the additional data of the key envelopes, digest version 2. Vectors. The model against this code. Nothing uses it yet. | no | no | 2,500 to 3,200 | Nothing |
| **MD2** Server and sign-in | Section 6 with the gate (D36); key bundles, pins and digests per device; the key store keeps the merged devices themselves and never makes them again from the newest lists (section 5.6); a renewed key keeps "verified"; the envelope's larger limits (section 7.1); sign-in numbers. Every account still has one device. | yes | yes | about 5,000 | Two computers with different display names no longer rename the account |
| **MD3** Direct messages | The wrapper for all message signatures (section 5.4); section 7.2 | yes | yes | 4,000 to 5,000 | Direct message pages load 40 % less |
| **MD4** Rooms and voice | Section 8, upload in parts (section 7.1). **The largest and riskiest one.** | yes | yes | 7,000 to 8,000 | A server can no longer show members different logs unnoticed |
| **MD5** Several computers | The gate opens. A first list for every account; copies become devices; a restored backup becomes a device; **Add a computer…**; Settings → Devices with names for this computer and the removal of unused devices; new encryption keys after a removal, and no use of older ones (section 10.5); five suggested words for the file; notices; user guide | yes | no | 3,000 to 4,000 | **Two computers, each with its own keys** |
| **MD6** Lock and remove | Sections 4.2 and 12, the questions and the undo of section 8.1, own-device messages | yes | yes | 3,500 to 4,500 | **A lost laptop can be locked out** |
| *F4* | *Key change every week, per device* | | | | *Forward secrecy* |

**Together about 25,000 to 29,700 lines.** The first round of end-to-end encryption (E0 to E6) had
about 35,000. The first draft of this plan had 30,500 to 37,500: pairing with its share of MD1
(4,500 to 6,000) and the history transfer (3,000 to 4,000) are gone, and the review's rules for
rooms and copies have added about 2,000.

F0 to F3 come before or beside MD1 to MD4. F0 is being built now. MD1 needs nothing of it and can
start beside it.

**The gate.** MD2 to MD4 were safe to merge one by one only because no account could have a second
device: the server refused every device list until MD5 (section 6.3). Without that a second device
could have signed in after MD2 and would have been missing in every direct message until MD3 and in
every room until MD4. The last commit of MD5 removed it, after everything else was there.

**What is worth doing if the rest never comes?** MD1 and MD2 alone: nothing. After MD3 there is a
small gain in bandwidth. **MD5** is the first real stopping point: two computers work, also with F4,
but a stolen one cannot be locked out. **MD6** is the second and the most valuable one. MD5 without
MD6 should not be the end. MD3 and MD4 could change places.

### 15.1 Tests and proofs

| Package | Unit tests | Live proof (`dev/device-proof.sh`, `./dev.sh live --devices`) |
| --- | --- | --- |
| MD1 | Vectors from `dev/tools/e2ee-vectors.py` for every layout of section 18. A changed byte at every position. Lists: order, duplicates, 64 and 65 entries, no active one, two equal tags, equal times. Merging in every order gives the same result. The random events of `dev/tools/device-model`, with their controls, against the real code. | – |
| MD2 | An upgraded database. Every answer of section 6.1, the refusals byte for byte equal. The gate. Two different lists from two servers. A list with a removal at every limit of section 5.3. Sign-in numbers: crash, copy, restored database. The admin key, invites, approval, ban and kick with devices. | One client, all of today's proofs unchanged |
| MD3 | A message signed by every kind of device: active, removed, unknown, on a list the reader lacks. Old signatures; count 0 with and without a list. `ServerSealRefused` for a missing device. Edits and deletes from another device. | A server built with the gate open: three devices of Alice and two of Bob, set up by the harness. Every one reads everything, and SQL checks the server's rows. |
| MD4 | A message and an envelope of every kind that name the wrong device, at the server and at the reader: a forward with a wrong name never hides a message, and the asking ends. A device before, at and after the epochs at which the log had it. A lost answer to a stored list. The log: every action in format 2, format 1 before it, `SetDevices` for a manager who is not a member, a damaged log and its repair, a missing `SetDevices` that the server adds at its start, a `Leave` or a lost manager role signed by the device that is then removed. Every rule of section 8.1, also with a server that holds things back. Requests, forwards and rejects per device. Voice: takeover by another device, removal during a call, 64 MB. An upload in parts, wraps in any order, cut off in the middle. | An encrypted room with two devices per member: device added, device removed, voice at the same time. A stolen device adds a reader, and Alice's other device undoes it. Two members with different logs. |
| MD5 | Section 10.3, line by line. A server that always claims a copy: one new device, then only questions. A single device publishes its list. Removal of an unused device: every other one has a new key, "verified" stays, and the removed one's copy of the old key opens nothing new. A server that goes on showing the old bundle: a contact who has heard of the removal encrypts nothing for it. Locking and the account key's own entry change nothing there. A backup restored next to its computer, after the old computer is gone, and only its messages added to a computer that is a device already. | A copied profile directory: both sign in in turns until one becomes a device, and both go on reading. A backup carried to a third profile. A copy that starts only after its original has changed keys: it shows the gap, and the messages from a backup close it. |
| MD6 | Locking with a crash after every step. A wrong passphrase. A changed one; a locked copy without the account key's signature, and an older one sent again. Removal while offline. A forged "you were removed" without a list. Own-device messages: never a replaced pin, marks taken back, a false log head, answers sent in advance. The server's help in rooms: before and after the named day, more than 90 days before the removal, for somebody else's entry. An answer changed to "May stay": the room is open again. | A device is removed while it writes, is offline, and is in a call. Its copied keys no longer open new messages, also when the server never writes `SetDevices`. |

The harness runs one client per process already. Since MD5 its `device-*` commands use the client's
own procedures, and `key-import-gone` restores a backup in the place of the computer that wrote it.
The GUI proof (`./dev.sh live --ui`) goes through Settings → Devices, **Add a computer…**, the
questions of a restore and the notices. MD6 needs `device-lock PASSPHRASE` and `device-undo`, and its
dialogs in the GUI proof.

**Measurements** for `docs/e2ee-measurements.md`: the first table of section 1.3 with the real code,
on Linux and Windows; bytes and time of a sign-in with 1000 contacts of 1 and 3 devices; storing a
list for an account in 50 encrypted rooms; a room of 30 with 3 devices each; the time from a removal
until nobody in a call uses an old voice key. Budgets: no sealing over 16 ms on the interface's
thread; a one-device account signs in as fast as today; storing a list takes under 100 ms on the
server.

**Documentation:** `docs/protocol.md` (all of it), `docs/user-guide.md` (section 11.3),
`docs/rooms-and-accounts.md` (accounts and keys, the sentence of section 1.1),
`docs/client-configuration.md` (`device_id` goes, the device key and `account.dat` come),
`docs/server-configuration.md`, `docs/testing-harness.md`, `docs/plan/e2ee-design.md` (limitations),
the `AGENTS.md` files.

### 15.2 What a user can lose, and what they are told

A loss that is not in this table is a bug.

| Package | What can be lost | When | What the user sees |
| --- | --- | --- | --- |
| MD1 to MD4 | Nothing. Going back to an older client is not possible after each protocol change, as always. | | |
| MD5 | Nothing by the update. The old encryption key stays for old messages. | | "This computer is now a device of its own." |
| Waiting time after MD5 (D31) | Nobody can write encrypted messages to an account that has not signed in since MD5. Nothing already written is lost. | The person has not started HayChat for at least 90 days | The sender: "Bob needs to update HayChat. Your message waits." In rooms this member gets no keys, and asks the senders for them later. |
| **MD5 to F4** | **On a computer that was not started since MD5: what was written between the first key change of the user's other computer and its own next start** | Always in that case. The key change comes with the first removal of a device, at the latest with F4. | "This message was written before this device could receive it." The messages come with a backup file from the other computer: **Only add the messages this computer lacks**. |
| MD5 | On a computer that is switched off when another one is removed: direct messages written until its next start | Always in that case. In encrypted rooms it gets the keys later. If it is the only computer left, nothing is lost: messages wait with the sender. | "This message was written before this device could receive it." The messages are on the user's other computers, and a backup file brings them. |
| F4 after MD6 | On an added computer: encrypted messages from before the file was made | It was made without messages | Before: the sentence at the tick (section 11.2). Afterwards the row as above. |
| F4 after MD6 | On an added computer: what was written from the old computer's next key change until its own first sign-in | The file was used more than a few days after it was made | Before: "This file is 5 weeks old …" (section 11.1). Afterwards the row as above. |
| MD6 | The ability to change the device list | The passphrase is forgotten, and no backup with a known one exists | Beforehand, when choosing it: "Nobody can reset it." Afterwards: "Without the passphrase this account can no longer add or remove devices." |
| MD6 | Everything on a removed device that is not on another one | The user removed the wrong device, or the only one with the full history | The dialog names the device, and says "This device has messages that this computer does not have" if the marks say so. The removed device can still read its cache. |
| MD6 | The account | The account key was in the clear on a stolen device, or the thief guessed the passphrase | Section 12, steps 1 and 2 |
| MD6 | The account | Its two devices removed each other at the same time, the passphrase is forgotten, and no backup with a known one exists | "This device was removed from the account", with "**Add this computer again**", which needs the passphrase |
| MD6 | "Verified" marks | They were made on a device that was then removed as lost or stolen | "Compare the numbers again" (section 11.4) |
| MD4 | Messages in one encrypted room cannot be sent for a while | A member's device was removed, and the server does not write it into the log | "This server has not recorded that Alice removed a device. Your messages wait until it does." |
| F5 | On a computer that was off for longer than the hold time (30 days): what came in between | Always | "This message is no longer on the server, and this device has no copy." A backup file from another computer that was on brings it. |

What F4 and F5 can lose otherwise is in PR #279, 12.1.

### 15.3 The maintainer's decisions of 2026-12-24

The review left seven questions. All were decided as recommended, the sixth with the limit of 90
days.

| | Question | Decision |
| --- | --- | --- |
| 1 | Should HayChat ask people for a passphrase once they use a second computer? Without one, whoever steals a laptop owns the account for good. With one, somebody who forgets it can never add or remove a computer again. | **Yes, but without forcing it:** a reminder once a month that can be put off. HayChat suggests five random words and uses the same passphrase for backups (D2, section 4.2). |
| 2 | What do contacts see when somebody adds or removes a computer? | **One small grey line** in the conversation, no warning, and "verified" stays (D11, D12). |
| 3 | Are five computers at the same time enough, and 64 in the whole life of an account? | **Yes to both** (D8). After 64 the only way is a new account. |
| 4 | Should an admin be able to block a single computer of a member who has forgotten the passphrase? | **Not now** (D21). Until somebody needs it, the way is a new account and a ban of the old one. |
| 5 | When may HayChat stop encrypting for people who have not started the new version? Until then a dishonest server and a thief with an old copy can show new contacts the old state of an account. Afterwards, writing to somebody who was away for months waits until they sign in once. | **With the first protocol change that is released at least 90 days after MD5** (D31, section 5.4). |
| 6 | May the server remove somebody from an encrypted room because a stolen laptop let them in, when the owner of the laptop is no manager there? | **Yes, but only people whom that laptop itself added** after a day that the owner names, and at most 90 days before the laptop was removed. In every other case a manager has to do it (D40, section 8.1). |
| 7 | How far back are "verified" marks taken back that a stolen laptop has passed on to the user's other computers? | **All marks from that laptop,** unless the user names a day since when somebody else might have had it (section 11.4). |

## 16. Risks

| Risk | Answer |
| --- | --- |
| **MD4 touches everything that is hard:** the log, epochs, chains, voice | It adds one log action, one hash and a second loop, and no new cryptography. The model runs against the real code in MD1, before it. |
| Four packages without a visible gain, and forward secrecy waits for six | They are the price of doing it once. Sections 13.1 and 15 say where one can stop or change the order. |
| **A mistake in the server stops a room** for everybody who knows of a removal | The server compares lists and logs before every entry and at every start (section 8.1); a live proof with a missing `SetDevices`; the message names the cause; the wait also ends when the account is out of the room |
| A mistake in the merge or wait rules opens the account to a removed device | The most dangerous kind of mistake here, so it has the models, vectors, a live proof, and a place in the outside review (#83) |
| People choose a weak passphrase | Five suggested words, 115 ms per guess. A thief needs a device or a backup file first. |
| People forget it | Nothing breaks, a backup can help, a yearly check. This is a real cost of D2. |
| People send the backup file *and* the passphrase to a "helper" | Both dialogs and the user guide say never to. The other devices announce the new one at once. It is the weak side of adding a computer by file, and the main reason to think about a code later. |
| An account ends after 64 devices, because removals are never forgotten | 64 is a new device every nine months for 48 years. Then: a new account. |
| Old copies with the clear account key | Said when locking, with the backup files that HayChat knows of, and in the user guide |
| Another device holds a computer's encryption key, because it was a copy or came from a backup | Every removal renews the keys of all others, and nobody who knows of the removal encrypts for the old ones (section 10.5). It costs a switched-off computer the direct messages until its next start. |

## 17. Later, not in this plan

### 17.1 Pairing with a typed code (**M**: only if users ask for it)

The new computer shows nothing that has to be approved. It shows a number, and the user types it
into the old one. That direction matters: the attacks of section 1.2 work because the victim
approves something the attacker sends.

**What the user does.** On the old computer: **Add a computer with a code…** shows a code of 20
characters, valid for 10 minutes. On the new one: **I already have an account**, server address,
code. The new one then shows six digits, and the old one asks: "**Type the six digits that the new
computer shows.**" After that the old one asks for the passphrase. It does not say "Do these
match?", because people click yes to that without looking. Whoever read the code off a shared screen
and was faster is stopped by this: their computer shows the digits, not the user's.

```
code       13 random bytes, written like invite codes (Crockford base32, groups of 4,
           normalised in the same way)
from it    HKDF-SHA256(code, no salt, "haychat-pair-v1") -> meetingPoint (16), macKey (32), psk (32)
M1 new->old   SHA-256(ephemeral keys of the new one || 32 random bytes)            a commitment
M2 old->new   ephemeral X25519 and ML-KEM-768 keys of the old one
M3 new->old   what M1 committed to, and the ML-KEM ciphertext
M4 old->new   the other ML-KEM ciphertext
              every message ends with HMAC-SHA256(macKey, SHA-256 over all messages so far,
              each as step (1 byte) || message without its HMAC)
keys       HKDF-SHA256(both ML-KEM secrets || X25519 secret || psk, salt = the hash after M4,
           "haychat-pair-keys-v1") -> one key for each direction
number     the first 8 bytes of SHA-256("haychat-pair-number-v1" || the hash after M4),
           little-endian, mod 10^6, shown with leading zeros
M5 new->old   device key (32) || its signature over the hash after M4 (64) || name, padded
              with zeros (64) || tag (16): 176 bytes, XChaCha20-Poly1305, nonce = counter
M6 old->new   account, lists with the new device, locked account key, servers, settings
```

- The server knows only the meeting point. It passes messages on between two connections, at most 6
  per side and 64 KiB each. Someone in the middle who does not know the code can do nothing. Someone
  who *does* know it has one guess in a million at the number, because M1 fixes the new computer's
  keys before it sees the old one's. Without M1 a matching number can be found in 0.3 to 2.3 seconds
  by trying keys (tried).
- The old computer asks for the passphrase only when the digits are right, so the account key is not
  in memory while the code waits.
- The new computer writes its key to disk before it sends M5. The old one uploads the list before it
  sends M6. If the connection ends in between, the new one is on the list and gets in with its own
  key.
- A throwaway program played this 183 times with a crash at every step, and with one changed byte at
  each of 2,736 positions. No changed message was accepted, and nobody was left locked out.
- It costs about 4,500 to 6,000 lines with its tests and dialogs. It needs own-device messages (MD6)
  and nothing else. No earlier decision has to be undone for it.

### 17.2 Sending old messages to the new computer (**M**: only if users ask for it)

The old computer reads its message cache and sends the records through the file channel, in sealed
64 KiB chunks (`common/attachment_e2ee.odin`), to a temporary place on the server that only the new
device may fetch. The new one checks every record's signature against its pins, as if it came from
the server, and writes it to its own cache under its own key. It can be continued after an
interruption. Its format can be that of the stream in PR #279's backup file. About 3,000 to 4,000
lines.

### 17.3 Other follow-ups

- An admin can block one device of an account whose owner has lost the passphrase (section 15.3: not
  now).
- A QR code next to the typed code, once there is a phone client.
- Messages to yourself.
- A public record of all lists that the server cannot rewrite (key transparency). It would close the
  gap of the contact who has not heard of a removal.
- Showing which device wrote a message, as a developer option.
- Unlocking with the operating system's keychain or a security key.

## 18. Details for MD1

The review asked eleven questions that somebody who starts MD1 would have to ask again. The answers:

### 18.1 The models

They are in `dev/tools/device-model`, with a README. They need Python 3 only and take a few seconds.
They are not part of `check.sh`, since they test the design and no code. MD1 repeats their random
events in Odin against `common/`, controls included, and *that* test runs in `check.sh`
(`common/device_model_test.odin`; what a client does with the results is written in the test until
MD3 and MD4 have the real thing). The
prototype for pairing is not in the repository, because pairing is not in this plan.

### 18.2 The member log, format 2

```
Room log entry, format 2, at most 7,537 bytes
  0       1    format = 2
  1       8    roomId
  9       8    version
  17      32   prevHash: the hash of the previous entry's bytes, whatever its format
  49      1    action: 1 to 7 as in format 1, 8 = SetDevices
  50      8    targetUserId
  58      32   the target's account key
  90      8    actorUserId; 0 for an entry of the server
  98      32   the actor's account key; zero for the server
  130     8    createdAt
  138     32   the actor's device key; zero for the server
  170     1    h, the number of the actor's newest lists, 0..4; 0 for the server
  171     16h  their hashes (16 bytes each), ascending
  +0      32   targetList: the full hash of a list of the target's, or zero
  +32     1    hasSettings, 0 or 1
  +33     5    only then: access, historyVisibility, creatorJoins, managerCount (2), as in format 1
  +38     72   per manager: userId (8), account key (32), full list hash (32)
  end     64   signature (section 5.4) over
               "haychat-room-log-v2" || server identity key (32) || all bytes before it;
               zero for the server
```

- **The server's key is under the signature,** as in format 1 (`signRoomLogEntry`,
  `common/e2ee.odin:4174`). Room and user numbers are small and the same on many servers, so without
  it an entry could be used on another server.
- **Full hashes.** The log names lists by all 32 bytes of the hash (section 5.1). With 16 bytes the
  owner of an account could find two lists with the same name in about 2⁶⁴ steps, one with a removal
  and one without, and members with the same log would disagree. In message signatures 16 bytes are
  enough: nobody has to agree there.
- **`SetDevices`** is written by the server only: actor 0, all actor fields and the signature zero,
  h = 0, no settings. The target is an account that is a member or manager at that version.
  `targetList` is not zero. The version, the previous hash and the time are as in every entry. For
  an account that is neither, none is written and none is valid, because nothing depends on its
  devices there (section 8.1). The list has to have a device or a removal that the merged lists of
  this account in the log lack. Otherwise the entry is refused (`NoDeviceChange`), and so is one
  whose only news is a device beyond the 64.
- **`targetList`** is set in `Create`, `Add`, `AddManager` and `SetDevices`: the target's newest
  list that the signer knows. If there are several, the one with the smallest hash, and the server
  names each of the others that says something new in a `SetDevices` right after the entry. The same
  rule holds for every manager in `Create`. It is zero in all other actions, and for an account
  without a list, whose only device is then its account key.
- **The creator** is the exception: among several newest lists they name one in which the signing
  device is active, of these the one with the smallest hash. Another one may not have that device,
  and nothing before `Create` could say that it is theirs. The creator's entry among the managers
  names the same list.
- **A reader who lacks a list that an entry names** as `targetList` or for a manager cannot check
  the entry. It fetches the list and tries again. The names of the *actor's* lists decide nothing
  about an entry: otherwise members with the same log could disagree. They only tell a reader that
  there is a list to fetch (section 5.5).
- **Which devices count at a version:** those of the merged lists that entries up to this version
  have named for the account.
- **A signature is valid** if the device key is active in that sense *before* the entry. In
  `Create`, before which there is nothing, the list that the entry names for its creator counts.
  With h = 0 it is valid only from the account key itself. If a
  client signs with a list that the log does not know yet, the server first writes `SetDevices` and
  then refuses the entry for its outdated version, and the client signs again.
- **Format 1 entries** count as signed by the account key as the device. After the first format 2
  entry none is accepted.
- **Since MD4** the database takes entries of up to 7,537 bytes (4,208 before), and `UnknownList`
  has an outcome of its own, because the client can do something about it: upload the list and send
  the entry again. Format 2's errors have numbers from 43 to 52, and they travel in
  `RoomLogStatus.error` (protocol 35). So a number is never changed, and new ones go to the end.
- `UnknownDevice` and `RemovedDevice` of an entry come before its signature is checked. Anybody can
  cause them, so nothing may follow from them but the refusal.
- **Key envelopes** name the log's content (D35) and, for a chain, the sending device (D42). At the
  end of today's additional data come `logHash` (32), the hash of the entry at their epoch, and
  then, in the first two, the sending device's key (32), under new labels: `"haychat-room-key-v2"`
  (91 → 155 bytes), `"haychat-room-key-forward-v2"` (115 → 179) and `"haychat-voice-key-v2"` (104 →
  136). MD1 built them without the device's key, and MD4, the first to use them, changed them and
  their vectors. The payload carries both too, next to the envelope. The reader checks the
  signature with the hash that was sent, and only then compares that hash with its own log.
  Otherwise it could not tell a different log from a damaged envelope.

### 18.3 The envelope

Version 3 as F0 defines it (PR #279, 7.1), with its label, its tree and its 1152-byte wrap. All of
it is final for this plan (section 7.1), so MD1 has nothing to do here. MD2 raises the constants,
because that is a protocol change. With them `wrapPosition` is at most 499 (u16) and `wrapPath` at
most 9 hashes, 288 bytes.

F0 is built (PR #314). Its format and its check take several wraps for one account; two things in
the server did not:

- **MD2:** the 16 KiB for a direct message hold ten wraps only beside a text of about 4,000
  bytes, and seven beside the largest core. With five computers on both sides, a long message with
  files or with many letters beyond ASCII does not fit. The limit is not only the constant (section
  7.1) but also in the checks of `direct_messages` and `direct_message_edits` (migration 22), so
  raising it needs a migration.
- **MD4:** `room_key_envelope_wraps` had the primary key `(envelope_id, user_id)`, so it could not
  store two wraps of one envelope for the same account. MD4's migration added the key's name
  (`key_id`, empty for wraps from before F0), and the statements that fetch, reject and count wraps
  go by it.

### 18.4 Lists

- "Contains" and "newest" are defined in section 5.2, with the smaller hash first if two lists say
  the same. The five that count are the first by (`addedAt`, device key), as unsigned numbers and
  bytes.
- A client keeps, for each contact, the newest lists in full (and those that a current bundle names,
  section 10.5) and the hashes of the last 256 others. A hash it has forgotten costs one more fetch.
  A merged state has at most 64 entries. A list with more new devices than that (only the owner of
  the account key could make one) still removes what it removes, and its last new devices are
  ignored, as on the server (section 5.3). In the same way at most 256 newest lists are kept in
  full. What a further one says still counts, but only its hash is kept.
- **A sixth active device** can still sign: its signature is `Valid`. Only encrypting for it and
  signing in stop at five.
- **Locking an account that has five active devices:** the account key is removed first, and then
  the new device is added, because no sixth can be. With one active device it is the other way
  round, because the last one cannot be removed. Both end up in the same new list.
- **A bundle is usable** if its device is one of the five that count, and if the lists it names
  together contain every removal of the merged state, except that of the account key's own entry
  (section 10.5). A named list that the client does not have in full contains nothing. When bundles
  and lists come in one answer, the client first says which lists the bundles name
  (`KnownDeviceLists_hold`, at most 20) and then takes the lists in. The other way round a list that
  is no longer newest is dropped at once and has to be fetched again.
- Checking a signature has exactly these results, in this order:

| Result | When | What follows |
| --- | --- | --- |
| `BadFormat` | Count over 4, hashes not ascending | Refused |
| `NoListAllowed` | Count 0, and the key is not the account key itself | Refused |
| `UnknownDevice` | The tag fits no device of the merged state | If a named list is missing, fetch it and check again. If not, or if it is still so after the server's answer: refused. |
| `BadSignature` | The device is known, and the signature does not fit | Refused |
| `AccountKeyRemoved` | The signature fits and is the account key's own, and the merged state removes the account key's entry, whatever lists the signature names | The server takes nothing new. A reader shows the message with a quiet line in its menu, and marks the row only if it arrives live or the server does not date it before the removal (section 5.5). A bundle is refused. |
| `RemovedDevice` | The signature fits, the device is removed in the merged state, whatever lists it names | The server takes nothing new. A reader shows the message with the mark (section 5.5). Nobody fetches the lists it names or waits for them (section 5.5). |
| `WaitingForLists` | The signature fits, a named list is missing | Section 5.5: hold back the account until it is there, or until every device that named it is known to be removed |
| `Valid` | Everything else | |

### 18.5 When is a count of 0 valid?

For the account key itself, as long as the reader knows no list that removes its entry (section
5.4). After that its signatures have the result `AccountKeyRemoved`, with a count of 0 or not: that
is every message from before MD3 of everybody who has set a passphrase, so it is not refused, and it
does not get the mark of a stolen device either. Another device with the same tag does not count as
the account key, not even if it comes before it (section 5.2). The server accepts new things with
count 0 only from an account that has no list there.

### 18.6 Bundle version 3

MD2 owns it, F4 uses it. The label is `"haychat-e2ee-encryption-key-v3"`, the bytes are in section
5.4. What it replaces (FS D19) is outside the signature. Version 2 stays valid with count 0 until
the step of section 5.4.

### 18.7 The locked account key

It came with MD6 (`client/account_lock.odin`), not with MD1. The bytes are in section 4.2. Passphrase bytes, argon2id, and the
limits for parameters from a file are those of PR #278 (`keyBackupParametersAreValid`), and the code
is shared. Parallelism is 4 bytes, as there.

### 18.8 Pairing

Section 17.1, not part of MD1.

### 18.9 The digest

Version 2 is in section 5.6: `n` has 2 bytes (at most 64 merged entries), `m` has 1 byte (at most
5). The entries are the merged ones, 48 bytes each as in the list. A device without a bundle does
not appear in the second part. "Today's digest" of a bundle is made with the device's key in the
place of the identity key.

### 18.10 Vectors

`dev/tools/e2ee-vectors.py` makes them, as for every layout so far: list, list hash and tag, wrapper
with 0, 1 and 4 lists, bundle, digest, every log action, both kinds of key envelope with `logHash`.
MD1 needs only SHA-256, HMAC and Ed25519, which the script has. The argon2id vectors of MD6 come
with the key backup: PR #278's version of the script takes them from the `cryptography` package.

### 18.11 The key store's format number

Whoever merges first takes the next one. Today's is 5. F1 takes 6 (PR #279, 4.1 and 11), other
packages follow in the order in which they merge, and MD2 takes the next one after them. Each reads
all earlier formats. No number is reserved here.

## 19. What is there, and what is missing

Everything below is in the normal program, for every account. With one computer nothing in the app
asks about devices; Settings → Devices then shows that one computer. This is the state after MD6, the
last package of this plan.

### 19.1 There

| | What | Sections |
| --- | --- | --- |
| Formats | Device lists and how they merge, the wrapper for device signatures, key bundles version 3, the account's digest, the member log's format 2, all with vectors. The model of random events with a dishonest server runs against this code in `check.sh`. | 5, 18 |
| Sign-in | With a device key; the server's tables, its answers and its limits; exchange of lists; sign-in numbers; a removed device is refused and its session ends | 6, 10.1 |
| Contacts' devices | The key store keeps the merged devices, waits for a list it lacks, seals for no device that is removed and with no bundle from before a removal | 5.5, 5.6, 10.5 |
| Direct messages and #general | One wrap for each device; messages, edits and deletes by any device of the author; the mark for what a removed device wrote | 5.4, 5.5, 7.2 |
| Encrypted rooms | Devices in the member log, written by the server and repaired after mistakes; chains, requests, forwards and rejects by device; the wait for a removal that the log does not show; the grey line for whom a removed device let in; different logs are noticed | 8.1, 8.2, 8.4 |
| Message sync (#85 F2) | What only a list, a log entry or a wrap for this computer can open waits for it, and is never counted as done with | 8.4 |
| Voice and video | Keys for every device, taking a call over, a new key after a removal, upload in parts, 64 MB on the server | 7.1, 8.3 |
| Several computers | A first list for every account; copies become devices or ask; a restored backup becomes a device, in the place of the one that wrote it if that is gone; new encryption keys after a removal and older ones kept for opening (`ClientHeldKeys`); no use of a contact's keys from before a removal; where a new computer's sync begins | 10, 12.1 |
| What the user sees | **Add a computer…** with five suggested words, Settings → Devices with names, dates and the removal of unused devices, the questions about copies and backups, the notices, the contacts' grey lines and the devices in the key dialog, the chapter in the user guide | 5.6, 11, 12, 12.1 |
| Messages between the user's own computers | "Verified" with the computer it was made on, pins, contacts' newest lists, heads of room logs and names on every computer; everything once for a new one; the wait after a restore; who said what, for 6C. The server keeps the messages for 30 days and 4 MB at most, and cannot read them. | 11.4, 12.2 |
| The passphrase | The account key locked in `account.dat` on every computer; the locked key and every change of the passphrase reach the others, which ask whether it was the user before they take it; everything that signs a list asks for it; setting, changing and trying it, and the way back from another computer or a key backup; the notices about it; key backups that hold only the locked key | 4.2, 4.4, 10.4, 12.2 |
| A lost computer | The user's signed word that one was lost; what it had said is taken back on every computer; the questions about whom it let into encrypted rooms, the answers on every computer, the undo and the server's help; the page, the notice and the strip above a room that waits | 8.1, 11.4, 12.2 |
| Removing a computer | "Was it lost or stolen?", with the day, also for a computer that was removed long ago and when a key backup is restored; the message to the contacts; the passphrase, whose notice stays after a loss | 12, 12.2 |
| A computer that was removed | Reads its messages without a server, with the names of rooms and people; deletes everything that HayChat has there, also after a crash in the middle, and names what stays | 12, 12.2 |
| Tests | `./dev.sh live --devices` for the protocol and for what the computers tell each other, `--key-backup` for restored computers, `--message-sync` for copies, `--sign-in` for a removed one, `--ui` for the dialogs | 15.1 |

### 19.2 Not before a date

The first protocol change that is released at least 90 days after MD5 may refuse to encrypt for
accounts without a device list (5.4, D31). The days count from the first release with protocol 57.

### 19.3 What comes next

Nothing of this plan is missing. After it come:

- **F4 of the forward secrecy plan** (#85, section 13): the encryption keys of every device change each
  week. Then a stolen computer, or a copy of a key, opens fewer old messages. F3 goes before it.
- **F5** needs MD6 (13.1): the server may delete old messages once every device has them, and a lost
  device must not hold that up. Now it can be removed.
- **Pairing with a typed code and sending old messages** (17) only if users ask for it.

### 19.4 Known limits of what is there

- A manager who is not a member hears late of a log entry that was written while the database
  connection was lost (8.1).
- A dishonest member who keeps connecting anew can make a reader ask for a key again (8.2).
- If the server never writes `SetDevices`, the room stops for those who know of the removal. This is
  on purpose (8.1).
- Storing a list for an account in 50 encrypted rooms of 30 members keeps the database busy for
  about 240 ms, not for the 100 ms that 15.1 wanted. It holds for about 20 rooms. The numbers and
  what would help are in `docs/e2ee-measurements.md`.
- A reader whom a stolen device added reads along until something by one of Alice's devices reaches
  a member (section 3).
- What is on the disk of a stolen computer can be read by whoever has it, and the passphrase does not
  change that: it locks the account's key and not the messages (4.2).
- A thief with a clear account key, or one who finds the passphrase, can add a computer again. Then
  only a new account helps (12, step 2). If they set a passphrase, the user's other computers ask
  before they take it, and can remove the thief's until then. That gives time and no more (12.2,
  "Asking first").
- **Delete everything on this computer** deletes files. What a disk keeps of them is not erased (12.2).
- On a removed computer somebody whose name HayChat never wrote down is "User 7" in the reader: that is
  so for messages from before the key store's format 14 in conversations that nobody opened after it
  (12.2).
- In rooms without encryption nobody is asked whom a lost computer let in, because no signed list says
  it (12.2).
- Nobody notices when a server says that it stored a message for the user's other computer and did not,
  or when its database is put back to an earlier day (12.2).
- A key store that was deleted by hand is not filled again by the other computers: they have told it
  everything already.
- Old messages of a computer that was simply replaced have the warning too, for everybody whose
  computer did not have them before (5.5).
- Whoever has an account's key can date a new device into a time when a contact's computer was off.
  Its line then stands there and not at the end. After a crash or a power cut the last hour before it
  counts as such a time (12.1).

### 19.5 For whoever goes on

- Read 8.4, 10.5, 12.1 and 12.2 first.
- After a change to a rule for lists or the log, run `common/device_model_test.odin` with
  `HAYCHAT_DEVICE_MODEL_RUNS=4000`, and `./dev.sh live --devices`.
- MD4 had about 13,500 added lines with its tests and documents, instead of the 7,000 to 8,000 of
  section 15, and MD5 about 10,000 (without its list of words) instead of 3,000 to 4,000. Half of
  them are tests. MD6 had about 35,000 with tests and documents instead of 3,500 to 4,500, and its
  tests are half of that too.
- What F2 (sync) and F4 (weekly keys) expect of devices is in 13.2.

## Sources

- **Signal:** `Provisioning.proto`
  <https://github.com/signalapp/Signal-Android/blob/main/lib/libsignal-service/src/main/protowire/Provisioning.proto>
  (`aciIdentityKeyPrivate`); *A Synchronized Start for Linked Devices*
  <https://signal.org/blog/a-synchronized-start-for-linked-devices/>; *Linked devices*
  <https://support.signal.org/hc/en-us/articles/360007320551> (at most 5); M. Marlinspike, T.
  Perrin, *The Sesame Algorithm*, revision 2 <https://signal.org/docs/specifications/sesame/>.
- **WhatsApp:** *Encryption Overview*, technical white paper
  <https://www.whatsapp.com/security/WhatsApp-Security-Whitepaper.pdf> (signed device lists, linking
  by QR and by code, expiry of lists).
- **Matrix:** client-server specification, cross-signing and secret storage
  <https://spec.matrix.org/latest/client-server-api/#cross-signing>.
- **Keybase:** *Key exchange* <https://book.keybase.io/docs/crypto/key-exchange>; *Per-user keys*
  <https://book.keybase.io/docs/teams/puk>.
- **Attacks on device linking:** Google Threat Intelligence, *Signals of Trouble*, February 2025
  <https://cloud.google.com/blog/topics/threat-intelligence/russia-targeting-signal-messenger/>;
  Malwarebytes, *GhostPairing*, December 2025
  <https://www.malwarebytes.com/blog/news/2025/12/the-ghosts-of-whatsapp-how-ghostpairing-hijacks-accounts>.
- **MLS:** RFC 9420 <https://www.rfc-editor.org/rfc/rfc9420>; RFC 9750, sections 6.7 and 8.2.4
  <https://www.rfc-editor.org/rfc/rfc9750>.
- **Hash tree:** RFC 9162, section 2.1.1 <https://www.rfc-editor.org/rfc/rfc9162>.
