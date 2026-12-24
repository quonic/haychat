# HayChat: several devices per account (2026-12-24)

> **Status (2026-12-24).** Design for #86, no code yet. The open questions are in section 18.
> Protocol and migration numbers are left open: each package takes the next free number when it
> merges.

`main` is at protocol 43 and schema migration 24 (01748d6). An account *is* one identity key, and
that key lives in one profile directory. Someone with a desktop and a laptop can only copy the
directory. That works today because the server keeps every message and the keys never change. It
stops working with the weekly key rotation of the forward secrecy design (PR #279): from then on
only one of the two copies can read new encrypted messages.

This document gives every device its own keys. The account's identity key signs a list of them, and
everybody who writes to the account encrypts for every device on the list.

Read this file, `AGENTS.md`, `client/AGENTS.md`, `server/AGENTS.md`, `docs/plan/e2ee-design.md`
(sections 2 to 6) and `docs/plan/2026-12-24-forward-secrecy.md` (PR #279) before starting a package.
Decisions of PR #279 are written "FS D19" here, its packages F0 to F6. This plan's decisions are D1
to D30, its packages MD1 to MD8.

**The short version**

- **The identity key stays the account.** It becomes the *account key*: contacts compare it, the
  server knows the account by it, and it signs the list of devices. It is also the first device's
  own key, so nothing changes for somebody with one device.
- **From the second device on, the account key is locked with a passphrase.** Every device holds the
  locked copy. Any device can add or remove another one, but only with the passphrase. A stolen
  laptop cannot add a device of the thief's.
- **A device is added by typing a code** that an existing device shows, and by comparing a six-digit
  number on both screens.
- **A removed device is out at once:** the server ends its session, contacts stop encrypting for it,
  rooms and calls change their keys. What it already has, it keeps.
- **Existing copies of a profile become devices by themselves.** Nobody has to do anything, and
  nobody loses the account or its history by updating one computer first.
- **Order:** the first five packages here should come before F4 of PR #279 (weekly key rotation).
  Then nobody ever has a second computer that cannot read. The price is that forward secrecy comes
  five packages later (section 13). MLS (#268) comes after both (section 14).

## Goals

1. One account on up to five computers. Each reads and writes everything, at the same time.
2. Every device has its own private keys, and none of them is ever sent to another device. Losing
   one means removing one.
3. A hostile server cannot add a device to an account. It cannot hide a removal from anybody who has
   heard from the account since.
4. Contacts verify an account once. New devices do not make them compare numbers again.
5. No message is lost by the upgrade, and none is lost because a device was added.
6. Nothing here has to be undone for the double ratchet (F6) or for MLS.

## Non-goals

- **Moving an account to a new identity key.** Whoever has the account key in the clear is the
  account, today and after this plan (section 4.4).
- **Phones.** HayChat has no phone client. The pairing works without a camera, and a QR code can be
  added to the same protocol later (section 17).
- **Protecting the history on a stolen device.** That is a follow-up of PR #279.
- **Hiding how many devices somebody has** from the server or from contacts (section 9.2).
- **The encryption itself.** Hybrid key wraps, signed messages, sender chains and the signed member
  log stay as they are; they are done per device.

## 1. What exists today

### 1.1 In the code

Every line number is from 01748d6.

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
- **Not the direction of Signal's and WhatsApp's linking.** Google reported in February 2025 that
  attackers got Signal users to scan QR codes that linked the *attacker's* device. Malwarebytes
  described the same with WhatsApp's typed code in December 2025. In both the victim approves a code
  that comes *from* the attacker. In HayChat the code comes from the old device and is typed on the
  new one (section 11).

### 1.3 Measured and tried for this design

All of these are throwaway programs outside the repository. The machine is the one of
`docs/e2ee-measurements.md` (Threadripper 7960X, Fedora 45). It was busy with other work, so the
times are upper values. To compare, today's envelope with 100 wraps took 8.0 ms in the same run,
against 7.6 to 7.8 ms in that document. Windows was not measured.

**An envelope with one wrap per device.** Section 7 explains the "tree".

| Wraps | For example | Whole envelope (upload) | One device downloads, as in F0 | One device downloads, with the tree | Everybody together, as in F0 | Everybody together, with the tree | Sealing |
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
opened. Times are medians of 60 rounds (for 300 and 500 wraps: the fastest round
and the median), taken with a wrap 8 bytes larger. Opening takes 0.14 to
0.15 ms with the tree, whatever the number of wraps. The server's check takes 53 µs for 1 wrap and
434 µs for 500. An envelope with one changed byte in the proof was refused.

**The device list against a hostile server.** A Python model with symbolic signatures: one account
that adds and removes devices on two computers independently, two contacts, a room, and a server
that shows any signed list to anybody, drops, delays, repeats and reorders messages, writes log
entries, and holds the keys of every removed device.

- The first idea was the usual one: lists with a version number, and the newest replaces the older.
  In 20,000 runs a contact encrypted for a device **5,428 times** after having proof that it had
  been removed. Two devices can each make "version 5" without knowing of the other's, and then a
  removal can look old.
- The rules in section 5 (lists are merged, a removal is final, every signature names the lists its
  sender knows) gave **none** in 60,000 runs of 150 steps, and no forged log entry was accepted
  against such proof. At the end all clients agreed on the devices.
- An early version of these rules held back only what is *sent* to an account with a missing list.
  The model then let **18,771** forged log entries through. Now everything from that account waits
  too.
- Each rule was then removed on purpose, to see that the model notices:

| Left out | Encrypted for a device known to be removed | Forged log entry accepted | Other |
| --- | --- | --- | --- |
| Nothing | 0 | 0 | |
| Messages name no lists | 79,902 | 18,771 | |
| They name one list, not all the newest | 719 | 147 | |
| They carry a version number | 11,494 | 2,463 | |
| The newest list replaces the older ones | 6,010 | 380 | 85,610 removed devices still trusted at the end |
| Log entries carry a number instead of a hash | 0 | 0 | 16,800 rooms where two members saw different devices |
| The signer of a log entry is not checked | 0 | 51,996 | |

- **What no rule can prevent:** a contact who has received nothing from the account since the
  removal, and to whom the server does not show it. This happened 70,213 times in the model. Section
  3 says what follows from it.

**Pairing.** An Odin prototype with real cryptography. The five messages are 64, 96, 1280, 1120 and
176 bytes, and the whole exchange takes 0.5 ms of computing. Every byte of every message was changed
once: 2,736 tries, none accepted. A separate model stopped one side or the other at 13 points, up to
twice (183 plans): with the rules in section 11.4 all of them ended with a working device. Without
them, 80 left a device on the list that nobody has.

**The six-digit number needs a commitment.** Without one, somebody who has seen the code finds a key
with the same six digits in 0.3 to 2.3 seconds, in Python. With one, there is a single guess per
code: 3 hits in 3,000,000 tries.

**Finding copies of a profile** by sign-in numbers (section 10.1), 20,000 runs each: a single
profile was never flagged, not even when every second sign-in crashed before the client saved its
number. Two copies were always noticed, after 3 to 5 sign-ins in the middle and 9 to 12 in 99 % of
the runs. With a crash at every second sign-in *and* the server's database restored at every
twentieth, 0.7 % of the single profiles were flagged. All that does is ask a question.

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

**Guessing the passphrase.** One try with PR #278's settings (argon2id, 64 MiB, 3 passes) takes
115 ms. Four random words from a list of 7776 have 3.7 × 10¹⁵ combinations: 10,000 processor cores
would need about 670 years on average. "Summer2026!!" falls on the first day.

## 2. Where a decision causes a problem

The maintainer's decisions are followed. In five places one of them has a consequence that needs a
word.

| Decision | Problem | What this design does |
| --- | --- | --- |
| A primary identity key signs the list | It has to be somewhere. If every device can use it freely, a stolen laptop can add the thief's computer and remove the user's. | Keeps it on every device, but locked with a passphrase (D2) |
| A device is added by scanning a code or confirming a safety number | Many desktops have no camera. A safety number of 60 digits, compared by eye, would be the only protection against the server, and people skip it. | A typed code protects against the server, and a six-digit number against somebody who saw the code (D24) |
| Senders wrap for every device | In a room of 100 members with 5 devices each, everybody would download 20 KB of other people's hashes for every new chain, 10.8 MB together | A hash tree in the envelope: 1.9 KB each (D15) |
| A contact stays verified when the *identity key* signed the new encryption key | From the second device on, the identity key is locked and cannot sign weekly keys | The device signs them, and the identity key has signed the device. "Verified" keeps its meaning. |
| Key rotation may come first, and end the use of a second copy | It takes encrypted chat away from people with two computers until five packages later | Recommends the other order (D27, section 13.1) |

## 3. Threat model in plain words

"Told" means: the contact has received the new list, or any message from one of the account's other
devices since the removal.

| Who | What they can do | What stops them, and what does not |
| --- | --- | --- |
| **Thief with a lost or stolen device**, account locked | Read everything on it. Read new messages and write as the user until it is removed. | Removing it on another device (section 12). The thief cannot add a device, remove one, or change the passphrase. They can try to guess it, offline (section 1.3). |
| **The same, account key not locked** (one device only, or the user put off the passphrase) | Everything the user can, for ever, including adding devices and removing the user's. | Nothing technical, as today. The user makes a new account, an admin bans the old one, and the user tells their contacts. The client says this when it asks for the passphrase. |
| **A removed device** | Keep its history, contacts and old keys. Open old ciphertext that was sealed to it, if somebody gives it to them. | It receives nothing new, and the server refuses it. |
| **A hostile server alone** | Refuse service. Hold back messages and lists. Count devices. | It cannot make a list: it has no account key. Holding back a list only delays: the next message from the account names it, and the contact then stops sending until the list arrives. |
| **A hostile server that works with the thief of a removed device** | To contacts who have **not** been told: go on as if the device had not been removed. The thief reads what they send and can write to them as the user. | Any single message from one of the user's devices ends it. To contacts who have been told: nothing. So after removing a stolen device the client offers to send a short message to the most recent contacts (section 12). |
| **A thief with a running, unlocked device** | Everything on it, and the passphrase if the user types it there while the thief's program is watching. | Remove it *from another device*. The dialog says so when somebody removes "this device". |
| **Somebody with an old copy** (disk, file backup) from before the account key was locked | The account key in the clear | The same as "not locked". Locking cannot reach old copies. The client says so once, when it locks. |
| **Somebody who tricks the user** into adding their device | Get a device on the account | They would have to talk the user through opening Settings, typing the passphrase, reading the code to them and confirming a six-digit number and a device name. The dialog says "Never give this code to anybody. Nobody from HayChat will ask for it." |
| **A member of an encrypted room** | Refuse to encrypt for some device of another member | As today for whole members: the device asks for the key and other members can answer in Full history rooms. The row says that the key never arrived. |

A new member of a room who replays the whole log cannot tell when a removed manager's device signed
an entry. If a server and the thief of a manager's device forge an entry *before* the removal
appears in the log, a newcomer accepts it. Members who were there do not: they already have the log
up to that point.

## Decisions

| # | Question | Decision |
| --- | --- | --- |
| **The account key** | | |
| D1 | What is the account? | Today's identity key, renamed the account key. Pins, safety numbers and `users.public_key` stay. |
| D2 | Where does it live? | One device: in `config.json`, as today. More than one: on every device, locked with an account passphrase. |
| D3 | Who may add and remove devices? | Any device, with the passphrase |
| D4 | Passphrase forgotten | Every device goes on working, and the list can no longer change |
| **The device list** | | |
| D5 | Form | A snapshot of all devices ever, signed by the account key. No version number and no hash chain. |
| D6 | Two different lists | They are merged. A removal in any of them is final. |
| D7 | Rollback and split views | Everything a device signs names the newest lists it knows, by hash. An unknown name stops everything to and from that account until the list is there. |
| D8 | Limits | 5 active devices, 64 ever |
| D9 | One list for all servers? | Yes |
| D10 | Names of devices | Not in the list. Only the user's own devices see them. |
| **Contacts** | | |
| D11 | Safety number, "verified" | Unchanged: they are about the account key |
| D12 | What a contact is told | One quiet grey line in the conversation, no warning |
| D13 | What the user is told | A clear notice on all their other devices: "It was me" or "Remove it" |
| **Signing and sealing** | | |
| D14 | Who signs messages, log entries, edits, key bundles | The device, in one common wrapper around today's bytes. The account key signs only lists. |
| D15 | Envelopes | One wrap per device. A hash tree replaces the directory. |
| D16 | Direct messages | Sealed for every device of both sides, also the sender's own. Each device downloads only its part. |
| D17 | Rooms | Each device has its own sender chain. The member log has a new entry, `SetDevices`, which starts a new epoch. |
| D18 | Voice | Still one voice session per account. Voice keys are sealed for every device of the other members. |
| **Server** | | |
| D19 | Sign-in | With the device key, naming the account key |
| D20 | What the server stores | The signed lists, and a table of devices derived from them |
| D21 | Account rules (kick, ban, roles, invites, quota, `HAYCHAT_ADMIN_PUBLIC_KEY`) | Stay with the account key |
| **Existing profiles** | | |
| D22 | Copies of a profile | Noticed with a sign-in number, and turned into devices automatically |
| D23 | A restored key backup | Is a new device. The client asks whether the old computer is gone. |
| **Adding and removing** | | |
| D24 | Pairing | The old device shows a 20-character code, the user types it on the new one, both show a six-digit number |
| D25 | What a new device gets | Account data and contacts directly from the old device; message history as a separate step |
| D26 | A removed device | Refused for good, by a clear message. Its data is not deleted from afar. |
| **Order** | | |
| D27 | Before or after F4 (key rotation) | MD1 to MD5 before F4 |
| D28 | Before or after F5 (retention) | MD6 to MD8 before F5 |
| D29 | Before or after F6 (ratchet) | Before, as already decided |
| D30 | Before or after MLS | Before |

## 4. The account key

### 4.1 One device: nothing changes

The profile's identity key is the account key and also the key of its only device. An account
without a list counts as having exactly one device, whose key is the account key. The server, the
contacts and old signatures need no special case for it.

### 4.2 From the second device on: locked

When the second device is added, or when the user clicks **Protect this account…** in Settings →
Devices, the client asks for an **account passphrase**, twice, at least 12 characters, with PR
#278's advice next to it. The same passphrase then also works for key backups, so there is one to
remember, not two.

```
Locked account key, 99 bytes
  0   1   version = 1
  1   1   kdf = 1 (argon2id)
  2   4   memory in KiB (65536)
  6   4   passes (3)
  10  1   parallelism (1)
  11  16  salt
  27  24  nonce
  51  48  XChaCha20-Poly1305(argon2id(passphrase, salt), nonce, account key seed (32),
                             AAD = "haychat-account-lock-v1" || account public key || bytes 0..27)
```

Locking does this, in an order in which a crash loses nothing:

1. Make a new device key and new encryption keys for this computer. Write them to disk.
2. Make the locked copy, write it, read it back and open it once.
3. Sign a list with this computer's new device key added and the account key's own entry marked as
   removed. Upload it.
4. Delete the clear account key from `config.json`, once a server has the list.
5. Send the locked copy to the other devices. Each deletes its clear copy when it has written the
   locked one.

After step 3 the account key is no longer *a device*. It cannot sign in or write any more. It only
signs lists, and is in memory only while it does. Settings → Devices shows which devices have not
yet confirmed step 5 ("Laptop still holds this account's key without a passphrase. Start HayChat
there once.").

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
| The only device is lost, there is a key backup | Restore it. That makes a new device; remove the old one in the same dialog (section 10.4). |
| The only device is lost, there is no backup | The account is gone, as today |
| The passphrase is forgotten, devices are left | Go on using them. No device can be added or removed. A backup made earlier with *another* passphrase still contains the account key and opens with that one. The client offers a yearly check: "Do you still know your account passphrase? **Try it**". |
| The passphrase is known to somebody | Change it. The new locked copy goes to every device. It does not help against somebody who already has an old locked copy. |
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
              32  8   addedAt, Unix seconds
              40  8   removedAt, Unix seconds; 0 = active
  43+48n 64 signature: Ed25519(account key, "haychat-device-list-v1" || all bytes before it)

listHash  = the first 16 bytes of SHA-256("haychat-device-list-hash-v1" || the whole list)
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

So a client keeps **every valid list it has seen** and works with the merged result:

- a device exists if any list has it;
- it is removed if any list says so, for good. To come back, it gets a new key;
- `addedAt` and `removedAt` are the earliest values.

A list that lacks something another one has is never wrong, only older. The order in which lists
arrive does not matter. When a device signs a new list, it starts from its merged state, so branches
come together by themselves.

A list is **newest** if no other known list contains everything in it. Normally there is one. After
independent changes there are two until the next change.

*Rejected:* **a hash chain of single changes** (Keybase). It proves the order, which nobody here
needs, and it breaks on the same two-server case. **Lists that expire** (WhatsApp, at most 35 days).
The account key would have to sign regularly, so it could not be locked, and someone on a long
holiday would become unreachable. Naming lists in messages does more, and at once.

### 5.3 Who limits the number (D8)

Five active devices keep a full room at 500 wraps. The device that signs a list refuses to add a
sixth. The server stores every valid list whatever it says, because it could contain a removal. It
refuses the sign-in of a device that has five active, earlier ones before it: "This account already
has five devices. Remove one first." A client accepts up to 64 entries from a contact and encrypts
for the five that were added first.

The server refuses a list that adds nothing to those it has, unless it joins two newest ones, a list
that would bring the account above 64 devices, and more than 256 lists per account. An account that
has used up 64 devices can remove devices, but not add any. (64 additions, 64 removals and some
joins stay below 256.)

### 5.4 What a device signs (D14)

One new wrapper goes around whatever is signed today, with today's label inside:

```
signature = Ed25519(device key,
    "haychat-device-sig-v1"
    || account public key (32)
    || count (1 byte, 0..4) || count × listHash (16), ascending: the sender's newest lists
    || exactly the bytes that are signed today, their own label first)
```

The payloads get the fields `deviceTag` and `deviceLists` (9 to 73 bytes, normally 25). An account
without a list sends a count of 0. The wrapper applies to room messages (plaintext and sealed),
direct messages, edits, deletes, envelope cores, member log entries and key bundles. Four newest
lists are more than two forks can make in practice. Above that the client asks for the passphrase
and joins them before it sends.

**Old signatures stay valid**, but only under the account key itself. So every stored message still
verifies.

**The key bundle** becomes version 3 and takes in what FS D33 wants:

```
"haychat-e2ee-device-key-v3" || server identity key (32) || X25519 public key (32)
   || kemAlgorithm (1) || SHA-256(ML-KEM-768 public key) (32) || createdAt (8)
```

signed in the wrapper above, so account, device and lists are covered. Version 2 bundles signed by
the account key stay valid for the first device until it publishes a new one. Nobody becomes
unreachable at the upgrade.

*Rejected:* **the account key also certifies each device separately** (Signal's Sesame, WhatsApp's
Account Signature). The list does this for all at once. **A signature by the new device inside the
list,** to prove that it has the key. It proves that in every handshake and every bundle. **The
number of the list instead of its hash**: see the table in section 1.3.

### 5.5 What a client does with a name it does not know (D7)

A signed message names a list the client does not have. Then, for that account:

1. It asks the server (`ClientFetchUserKeys`; the answer now contains all lists the client has not
   named as known, and the bundles of all active devices).
2. Until the list is there, it **encrypts nothing** for the account. Messages wait in the queue as
   they do for a pending key today.
3. It shows **nothing new from** that account either, except the row with "Waiting for this
   person's device list". Log entries by that account wait too.

An honest server always has the list, because it refuses a message that names an unknown one
(`Unknown device list`; the client then uploads its lists and sends again). A hostile server that
holds the list back stops the conversation, which it can do anyway. It cannot make it go on
*without* the removal.

**Messages from a removed device** are refused when they are new. For older ones:

- Encrypted room messages: the epoch decides. The device must have been on the account's list in the
  member log at that epoch, and a server cannot change the log.
- Direct messages and unencrypted room messages: only the server's time says whether the message was
  sent before the removal. It is shown, and its details say "Sent from a device that was removed on
  3 March". With the cache and sync of PR #279, an old message that suddenly turns up where the
  client had already read everything is marked as well.

### 5.6 What contacts keep and see (D11, D12)

The key store gets a new format. A pin holds the account key, "verified", the merged devices, the
hashes of all known lists, and per device the hash of its ML-KEM key, as today.

- **The safety number does not change**, and neither does "verified". It says "this account key is
  Bob's", and only that key can add a device. That is the reason behind the maintainer's decision
  for FS D18, too.
- **A line in the direct conversation**, grey and small like a join message: "Bob added a device.",
  "Bob removed a device." The key dialog lists the devices with their dates: "3 devices: since May
  2026, since 3 January 2027, …". There is no warning colour and nothing to confirm. Contacts can do
  nothing useful with a warning, and people learn to click warnings away.
- **The client does not show which device a message came from.** The information is there for
  anybody who looks for it (section 9.2), but showing it would tell people when a friend is at work.

**The user's own devices** say it loudly. Any device that sees a new one it did not add itself shows
a notice until it is answered: "**A device was added to your account** on 3 January at 14:12:
Laptop (Linux). **It was me** · **Remove it**". An own device whose name is not known is called "A
device without a name".

**Digests at sign-in** (protocol 43). Today's digest covers one bundle
(`encryptionKeyBundleDigest`, `common/e2ee.odin:669`). The new one covers the whole account:

```
SHA-256("haychat-e2ee-key-digest-v2" || account key || count || all list hashes, ascending
        || count || for each active device with a bundle, by device key: today's digest (32))
```

A sign-in costs as much as now, and one comparison finds a new list, a removal or a renewed key. As
today, the digest only decides whether to fetch, and proves nothing.

## 6. Sign-in and the server

### 6.1 The handshake (D19)

| Step | Today | New |
| --- | --- | --- |
| `ClientHello` | Identity key | The **device key**. On a one-device account it is the same key. |
| `ClientAuthRequest` | Signature, `registering` | Also the account key, the client's newest list hashes and the sign-in number (section 10.1), all under the signature |
| Server | Looks up `users.public_key` | Looks up the account by the account key, then the device |

What the server answers:

- **Known, active device:** `ServerAuthSuccess`, with the hashes of the account's newest lists on
  the server. Client and server then send each other the lists they lack.
- **Known account, unknown device:** `ServerDeviceListRequired`, in the clear like
  `ServerRegistrationRequired` today. Both sides switch to the encrypted transport, and the session
  may send only its lists. If they contain the device, the sign-in completes. This is how a new
  device, a restored backup and a server that was offline during a change all get in, with no
  special path.
- **Removed device:** both sides switch to the encrypted transport, the server sends
  `ServerDeviceRemoved` with the lists that say so, and closes. The client checks them, shows "This
  device was removed from the account" and does not try again, as after a ban.
- **Unknown account:** registration as today, for the account key. An invite code or a sign-up
  request creates the account with its lists and this device.

`HAYCHAT_ADMIN_PUBLIC_KEY` stays an account key. The operator changes nothing.

A network observer sees the account key and the device key in the handshake. Today they see the
identity key. The lists are only sent encrypted.

**The name.** The client asks for a new name only when the user has changed it on that device since
the last sign-in there. That ends the renaming back and forth of section 1.1.

### 6.2 Limits

Everything that counts per session or per account today stays that way. Five devices of one account
share the account's quota and its limits per account. The limits per address (#105, #258) also cover
pairing sessions (section 11.3). Storing lists is limited to 10 a minute per account.

### 6.3 The migration

Sketch, as tried (section 1.3). `key_id` is F0's column.

```sql
CREATE TABLE user_devices (
  id BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  device_key BYTEA NOT NULL CHECK (octet_length(device_key) = 32),
  device_tag BYTEA NOT NULL CHECK (octet_length(device_tag) = 8),
  added_at BIGINT NOT NULL DEFAULT 0, removed_at TIMESTAMPTZ NULL, last_seen_on DATE NULL,
  sign_in_given BIGINT NOT NULL DEFAULT 0, sign_in_accepted BIGINT NOT NULL DEFAULT 0,
  UNIQUE (user_id, device_key), UNIQUE (user_id, device_tag));
CREATE TABLE user_device_lists (
  user_id BIGINT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  list_hash BYTEA NOT NULL CHECK (octet_length(list_hash) = 16),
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
- **Storing a list** is one transaction: insert the list, add its devices, set `removed_at` where it
  was empty, and never clear it. For a removed device it deletes the key bundle, the room key wraps
  and the direct message wraps (except the first device's, see below). For every encrypted room it
  writes `SetDevices` (section 8.1), the way a ban removes an account from its rooms today
  (`databaseRoomLogRemoveBanned`, `server/database_room_log.odin:936`). Then the router ends the
  device's sessions and sends `ServerUserDevicesChanged` to everybody who can see the account.
- **The first device's wraps are never deleted by a removal.** Everything written before MD5 is
  sealed to the key that all copies of the profile share. When the account key stops being a device
  (section 4.2), these rows are still the history of every such copy. So the server gives a device
  its own wrap of a message, or else the first device's. Whoever has the old encryption key can open
  it. It is no gift to a thief: whoever has the first device's keys in the clear has the account.
- **`last_seen_on` is a date without a time.** The user's own device list shows it. More would be a
  log of when somebody uses which computer.
- The account's own rows and everything that refers to `users.id` stay as they are.

## 7. Envelopes and direct messages

### 7.1 One wrap per device

F0 already gives every wrap the name of the key it was made for (FS D29). **That is enough to tell
devices apart:** the name belongs to one device's key. The wrap keeps F0's 1152 bytes. The server's
check "names the account's current key" (FS D30) becomes "names the current key of an active device
of that account", and one account may have several wraps.

What does have to change is the directory in the signed part. It lists the hash of every wrap, 40
bytes each, and every recipient downloads all of it to check their own. With 500 devices that is 20
KB each, and 10.8 MB for one new chain in a full room. A hash tree fixes this:

```
Envelope core, 161 bytes and the ciphertext (433 for a short text)
  0    1    version
  1    1    kind
  2    1    kemAlgorithm
  3    32   ephemeral X25519 public key
  35   2    number of wraps, 1..500
  37   32   root of the hash tree over all wraps (RFC 9162, 2.1.1: SHA-256(0x00 || wrap) for a
            leaf, SHA-256(0x01 || left || right) for a node)
  69   24   nonce
  93   4    ciphertext length
  97   m    ciphertext
  97+m 64   signature by the device (section 5.4)
```

A recipient gets the core, its own wrap, that wrap's position and the hashes on the way to the root:
32 bytes for each doubling, so at most 288. Wraps are in ascending order of user ID and key name,
and no pair appears twice.

**F0 could do this at once.** If F0 has not merged when this is decided, it should take the tree and
the order right away. Then there is one new envelope version instead of two, and rooms of 100 get
smaller downloads immediately (1.8 KB instead of 5.6 KB).

Other changes: `SEALED_ENVELOPE_MAX_WRAPS` goes from 100 to 500 and `SEALED_ENVELOPE_MAX_BYTES` from
128 KiB to 640 KiB. Above about 100 wraps, sealing moves to a worker thread, because the interface
has 16 ms per frame.

*Rejected:* **one key per account, shared by its devices** (Keybase's per-user key). The envelopes
would stay small, but every device would hold the same private key. It would have to be renewed and
passed on at every removal, and the weekly rotation would again need one device to be in charge.
**A signature per wrap:** it would need more bytes and one signature per device.

### 7.2 Direct messages (D16)

- The sender seals for every active device of the contact and for **its own other devices and
  itself**. That is how the laptop shows what was written on the desktop.
- The server stores the core with the message and each wrap in `direct_message_wraps(message_id,
  device_id, position, wrap, path)`. History pages and live messages carry the core and the
  requesting device's wrap. One device downloads 1.6 KB per short message instead of 2.8 KB today,
  so a page of 50 shrinks from 138 to about 81 KB. The server stores about 1.2 KB more per extra
  device.
- **A device that is missing.** The message also says which lists of both accounts the sender knew.
  If the server has newer ones, it refuses with F0's `ServerSealRefused`, and the client fetches,
  checks and seals again. So a device that was added a minute ago gets the next message. In rooms
  the epoch does this.
- **A device without a usable key bundle** gets no wrap. It shows the row with "This message was
  written before this device could receive it".
- **Messages from before the split** stay in one piece, with their two wraps. They open with the
  first device's encryption key, which every former copy keeps (sections 6.3 and 10.2).
- **Messages to yourself** stay refused. They would now make sense as notes, but that is a feature
  of its own.
- Edits are the same envelopes. Any device of the author may edit or delete, also a message that
  another of their devices wrote. The server checks the account, readers check the signature against
  the account's devices.

## 8. Rooms and voice

### 8.1 The member log (D17)

Members are accounts, as today. The log also has to say, provably and at the same version for
everybody, **which devices** count.

```
Room log entry, format 2: format 1 (common/e2ee.odin, "RoomLogEntry, format 1") with
  0    1    format = 2
  49   1    action: 1..7 as today, 8 SetDevices
  138  32   actorDeviceKey, zeros for an entry by the server
  170  1    h, 0..4: the actor's newest lists, then 16 × h bytes of hashes
  ..   16   targetList: the hash of the target account's list (Create, Add, AddManager, SetDevices;
            zeros = no list)
  ..        hasSettings and the settings as today; each manager also gets a list hash (16)
  s    64   signature by the actor's device in the wrapper of section 5.4; zeros for the server
```

- **`SetDevices`** names an account, its account key and a list hash. The *server* writes it,
  unsigned, in the transaction that stores the list, in every encrypted room where the account is a
  member or manager. It needs no signature: the list it names is signed by the account key, and an
  entry for a list that does not exist is useless. It is the same idea as today's unsigned `Remove`.
- **It is a new log version, so a new epoch.** Everything that happens today when a member leaves
  then happens by itself: new sender chains, new voice keys, and the server refuses messages of the
  old epoch.
- **The devices of an account in a room** are the merged lists that the log has named so far. All
  members therefore agree on them at every version. If an account has two newest lists when it is
  added, the server names the second one in a `SetDevices` right after the `Add`.
- **A client encrypts for** the devices that are active in the log's set *and* not removed in any
  list it knows. So a removal works before the server has written the entry.
- **An entry counts** if its signing device is active in the log's set at that version. Two more
  rules cover a removal that the client knows of and the log does not show yet:
  - *A client that follows the room* does not accept a new entry signed by a device it already knows
    as removed. That is either the thief, or an honest change that crossed with the removal (made on
    another server a moment earlier). No program can tell which. So the room stops for this client
    and a person decides: "Alice's removed laptop added Mallory on 3 January. Ask Alice. **Accept
    this change** · **Not now**". It is not treated as a broken log, which would be final.
  - *A client that reads the whole log* for the first time goes by the log's own order. But every
    removal it knows of must be in the log by its end. An honest server writes both in one
    transaction. Until then the room waits.
- `ServerRoomLog` brings the lists that its entries name, so the log can be checked in one go.
- Format 1 entries stay valid. They are signed by the account key, which was the only device.
- An account in 50 encrypted rooms causes 50 entries per change. Devices change a few times a year.

*Rejected:* the client writes a signed `SetDevices` into every room. It would have to be online for
all of them, and somebody who has just lost a laptop should not wait for that. Not putting devices
into the log: members would then disagree on whom a message is for, and the server could play them
off against each other (16,800 such rooms in the model).

### 8.2 Chains, requests, forwards (D17)

| Today | With devices |
| --- | --- |
| A sender has one chain per room and run of the program | The same. A device that writes has its own chain. The author's *other* devices get a wrap like everybody else. |
| Envelopes wrap for each member | For each device of each member, in one envelope |
| `ClientFetchRoomKeys` returns the account's wraps | The device's wraps |
| `ClientRequestRoomKey` goes to the sender's sessions | To the sending device. If it is gone or offline, to the author's other devices, which have the chain too. |
| A request is answered for a member of that epoch | For a device in the log's set at that epoch, or, for the account's own devices and in Full history rooms, for any device active now |
| Forwards in Full history rooms (protocol 20): one wrap for one member, the first copy wins | For all devices of the new member; the first copy wins per device |
| A bad copy is rejected (protocol 34) | Per device: one device's reject does not take the wrap from the others |
| Unique `(sender, chain, index)` and `(sender, client message ID)` | Stay per account. Both are random per device, so two devices never collide, and a copy by another device is still caught. |

**The cost of a new chain** is the table in section 1.3. Most rooms are small. The extreme case is a
full room of 100 members with 3 devices each: a member who starts to write uploads 346 KB, and the
server sends out 562 KB. When a device is added or removed there, everybody who writes afterwards
starts a new chain: ten writers upload 3.5 MB together. That is acceptable for something so rare.

### 8.3 Voice and video (D18)

- **One voice session per account stays.** Being in a call on two computers at once makes echo and
  no sense. Joining on the laptop takes the call over from the desktop, as today.
- **Voice keys** are sealed for every device of every *other* member, also those not in the call. A
  member who joins from any device can then listen at once. The alternative, sealing only for those
  in the call, was already rejected in `docs/plan/e2ee-voice-design.md` (every speaker would have to
  react to every join). Voice keys are never stored, so the size costs bandwidth only: 346 KB per
  speaker every 30 minutes in the extreme case above.
- **The re-join after a lost connection** compares the session's device instead of `device_id`. The
  configuration key goes away.
- **Video** uses the voice keys and belongs to the voice session. Nothing changes.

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
| Verified marks and accepted key changes | Per device in the key store, sent to the user's own other devices (section 11.5) |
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

MLS has the same property (RFC 9750, 8.2.4). This goes into the user guide in these words. Whoever
does not want it uses one device. Two servers
that compare their accounts can already see that somebody is on both, because the identity key is
the same everywhere. The common list adds nothing to that.

## 10. Existing profiles, copies and backups

### 10.1 Finding copies: the sign-in number (D22)

A copied profile has the same keys and even the same `device_id`. So the server has to notice it. At
every sign-in the server gives the device a number, one higher than the last. The client stores it
in its key store for that server and shows it the next time.

- The server accepts the number it gave last, the one it accepted last (the client may have crashed
  before it saved the new one), and any **higher** one (the server's database was restored).
- Any other number means: **somebody else has used this device's key in between.** The sign-in still
  succeeds. The answer says `copyOfProfile`, and the server changes nothing about the numbers, so
  the other copy is not flagged as well.
- *Rejected:* a random ticket instead of a number. After a restored database every single account
  would look copied.

This is a help for honest users, not a defence. A thief can copy the number as well.

### 10.2 What a flagged copy does

**The account key is there in the clear** (the normal case for an existing copy). The client makes
itself a device without asking: a new device key, new encryption keys, a list with the account key's
device and itself. It keeps the old encryption key to open what was sealed to it before. It uploads
the list, publishes its bundle, signs in with the new key, and says once:

> **This computer is now a device of its own.** Your account is also in use on another computer.
> Both can go on using it. **See your devices** · **The other one no longer exists**

The second button comes with MD6. It needs a passphrase and leads to section 4.2, since removing the
account key's own device means locking it.

**The account key is locked** (somebody copied the profile of a device that is already on the list).
The copy cannot sign a list. It asks for the passphrase, and until then it may read unencrypted
rooms only.

**An old copy of the profile directory was put back**, for instance from a file system snapshot. It
looks the same and is treated the same. The other device on the list then has no owner. The notice's
second button, or Settings → Devices later, removes it.

### 10.3 The upgrade, step by step

Server and clients must have the same protocol version, so no old client is ever connected to a new
server.

| Situation | What happens |
| --- | --- |
| One computer | It updates. Nothing visible changes. |
| Two copies, both computers updated | The first to sign in goes on as the first device. The other is noticed after a few sign-ins and becomes a device. Until then both use the same keys, as today, and both read everything. |
| Two copies, one updated | The old client cannot connect and says "This client and the server speak different protocol versions", as at every protocol change. When it is updated, it is the case above. Nothing was lost: the server still has all messages (F5 has not started). |
| The updated computer has already locked the account (MD6), then the old copy is updated | The old copy still has the clear account key, but the list says that this key is no longer a device. The server refuses it as a removed device. The client sees that it holds the clear account key itself, makes a new device key, signs a list with it, comes back in, and is then sent the locked copy. |
| A profile that has not been started for a year | The same as one of the above |

So the order of updating does not matter. The account key in every old copy can always sign that
copy back in. It is the reason why upgrading is safe, and also why old copies on lost disks are
dangerous (section 3).

### 10.4 Key backups (#84, PR #278) (D23)

A backup contains the account key, or the locked copy of it. **Restoring makes a new device.** It
never takes the old device's keys back into use: with F4 two computers would then fight over them.

The dialog asks one question after the passphrase: "**Is the computer this backup came from still in
use?** **No, it is gone** (it is removed from your account) · **Yes, keep both**". Neither
is preselected.

- The new device gets the settings, pins, verified marks and Full history room keys from the file.
- With PR #279's version 2 file it also gets the message cache.
- Old encryption keys in the file are kept for opening only.
- Version 1 files keep working. They have the clear account key inside the encrypted file.
- A backup made on *any* device can bring the account back.
- If the account key in the file is locked with another passphrase than the file, the dialog asks
  for that one as well.

## 11. Adding a device

### 11.1 What the user sees

Two computers, Linux or Windows, side by side or in different places. No camera is needed.

| Old computer | New computer |
| --- | --- |
| Settings → Devices → **Add a device…** | |
| "Type your account passphrase." The first time: "Choose an account passphrase", twice. | |
| "On the new computer, start HayChat, choose **Add this computer to my account** and type: **chat.example.org** and **7K3M-9QXT-2HBD-W5RA-E8NP**. The code works once and for 10 minutes. Never give it to anybody. Nobody from HayChat will ask for it." Buttons: **Copy**, **Cancel** | |
| | First start (or Settings → Servers): **Add this computer to my account**. Address and code. Or paste the link. |
| "**A computer wants to join your account:** "Laptop" (Linux). Does it show the number **418 205**? **Yes, add it** · **No**" | "Your other computer now shows a number. It must be **418 205**. Confirm it *there*." |
| "Laptop was added." | "This computer now belongs to your account. Loading your rooms…" |
| "Send your message history to it? 57 MB. **Send** · **Not now**" (from MD8) | "Your messages from before today are on their way: 12 of 57 MB." |

The link is `haychat://HOST:PORT/pair/CODE?key=SERVERKEY`, handled like an invite link. It can be
pasted when both computers share a clipboard. The code uses the alphabet and the grouping of invite
codes (`common/registration.odin`): 20 characters, 100 random bits.

**What goes wrong, and what is shown:**

| Case | Text |
| --- | --- |
| A typing mistake, or an expired code | "This code is not valid. Check it, or make a new one on your other computer." The server cannot tell the two apart. |
| The number differs, or the user clicks **No** | "Nothing was added. If the numbers were different, somebody may have interfered. Make a new code." |
| The old computer goes offline | The new one waits until the 10 minutes are over |
| The new one stops after the confirmation | The old one says "Laptop was added but has not signed in yet. **Try again** · **Remove it**". Trying again with a new code continues with the same device. |
| Five devices already | "Your account already has five devices. Remove one first.", before a code is made |

### 11.2 Why a long code *and* a number

- **The code** keeps the server and everybody else out. 100 bits cannot be guessed, not even
  offline. A code short enough to be pleasant (6 to 8 characters) would need a
  password-authenticated key exchange, which `core:crypto` does not have, and hand-made ones are the
  wrong place to save typing.
- **The number** protects the user when the code was *seen*: over a shoulder, in a shared screen, or
  because someone talked them out of it. The thief's computer would then show another number, and
  another name.
- *Rejected:* **only a number to compare.** People click "yes" without looking. It would be the only
  protection against the server. **A QR code as the only way:** many desktops have no camera.
  **The new computer shows the code**, as with Signal and WhatsApp: that is the direction phishing
  uses (section 1.2).

### 11.3 The protocol

O is the old device, N the new one. The server passes messages between O's signed-in session and N's
connection, which has no account yet. It is a *pairing session*, built like a registering session
today: only pairing messages and `Ping`, a few minutes, and the limits per address. O first
registers the meeting point, which lasts 10 minutes and is used once.

```
from the code:  meetingPoint (16) || macKey (32) || psk (32) = HKDF-SHA256(code, "haychat-pair-v1")

M1  N → O   64 B    commitment = SHA-256("haychat-pair-commit-v1" || N's X25519 || N's ML-KEM key
                                          || N's nonce)
M2  O → N   96 B    O's X25519 key (32), O's nonce (32)
M3  N → O   1280 B  N's X25519 key (32), ML-KEM-768 key (1184), nonce (32)
M4  O → N   1120 B  ML-KEM ciphertext (1088)
    M1 to M4 each end with HMAC-SHA256(macKey, hash of everything so far)

    keys N→O || O→N = HKDF-SHA256(salt = hash of M1..M4, ss_mlkem || ss_x25519 || psk,
                                  "haychat-pair-keys-v1")
    number = SHA-256("haychat-pair-number-v1" || N's keys and nonce || O's key and nonce) mod 10^6

M5  N → O   sealed: N's device key, its signature over the hash of M1..M4, name and system
    -- the user confirms the number and the name on O --
    O signs the new list, writes it to disk and uploads it
M6  O → N   sealed: account public key, all lists, the locked account key, the servers with their
            pinned keys and the user's name there, settings
```

- **Who proves what.** Both prove that they know the code (MAC and `psk`). N proves that it has its
  device key. O proves with M6 that it has a list signed by the account key which contains N. N
  checks that, and that the server's key in M6 is the one it is connected to. If not, it stops:
  "This is not the server your other computer knows."
- **A hostile server** does not know the code. It sees the meeting point, sizes and times. It can
  only break the pairing off.
- **Somebody who knows the code** and gets in first has one guess for the number, one in a million,
  and the device has the wrong name.
- **The commitment** comes first, so that nobody can try keys until the numbers match. The ML-KEM
  ciphertext is chosen last and is therefore not part of the number.
- **Recorded traffic** stays closed also to a later quantum computer (ML-KEM and the 100-bit code).

### 11.4 Crashes and retries

- N writes its device key to disk **before** it sends M5, and uses the same key when it tries again.
- O adds a device key that is already on the list without making a second entry.
- O writes the list to disk before it uploads it, and uploads again at the next start.
- N signs in with the lists from M6. If the server does not have them yet, N delivers them (section
  6.1). So O may even disappear after M6.

With these rules all 183 crash plans of the model ended well.

### 11.5 What the new device gets (D25)

| | How | If it does not come |
| --- | --- | --- |
| Account, lists, locked key, servers, settings | M6, at once | The pairing has failed |
| Contacts' pins, "verified", which conversations are encrypted, verified heads of the room logs | Own-device message, right after sign-in | The new device **sends no encrypted messages for up to a minute** while it waits. Then it asks: "Your other computer has not sent your contacts' keys yet. **Wait** · **Continue without**". Without them it would trust whatever keys the server shows it. |
| Room keys of Full history rooms | The same. Or from any member, as for a newcomer | Old messages there stay closed until somebody answers |
| Message history (PR #279's cache) | File transfer from the other device, on request, in the background (MD8) | See below |
| Read markers, rooms, names, roles | From the server, as always | |

**What it can read without the history:** all unencrypted rooms and messages. Encrypted ones from
the moment it was added. In Full history rooms everything, once a member or the user's other device
has answered. For older encrypted messages the row says: "Sent before this device was added. **Get
your history from another device**".

*Rejected:* giving the new device the old private encryption keys, so that it could open the old
rows on the server. It would be the quick way before the cache exists. But it copies a device's
keys, which goal 2 forbids, and F4 deletes them every week anyway.

**Own-device messages** are a new envelope kind, `OwnDevice` (5): sealed for one or more of the
account's own devices, signed by the sending one, stored by the server until the device has
confirmed it, at most 30 days and 4 MB per device. They carry pins, verified marks, device names,
the locked key when the passphrase changes, and later changes to any of these. "Verified" on one
computer therefore appears on the others.

**The history transfer** (MD8): the sending device reads its cache file and sends the records
through the file channel in sealed 64 KiB chunks (`common/attachment_e2ee.odin`), to a temporary
place on the server that only this device may fetch and that is deleted afterwards. It can be
continued after an interruption. The receiving device checks every record's signature against the
pins, as if it came from the server, and writes it to its own cache under its own key. So the
history comes with its proofs, and reporting a message (#267) works on both.

## 12. Removing a device

Settings → Devices lists: name, system, "this device", added on, last seen on (a date), and
**Remove…**.

1. The dialog asks for the passphrase and says: "**Laptop** can no longer sign in or read new
   messages. It keeps what it already has. If it was stolen, also change your passwords for other
   programs on it."
2. If that device still held the account key without a passphrase, the dialog says instead: "This
   device can add itself again, because it holds your account's key without a passphrase. If it is
   in somebody else's hands, this account is no longer safe: make a new one and ask an admin to ban
   this one."
3. The client signs the list and uploads it to every server it is connected to, the others when it
   next connects. Any device of the account passes the list on, wherever it signs in.
4. "**Tell your contacts now?** They learn of it with your next message. Until then a dishonest
   server could keep it from them. **Send "I removed a lost device" to your 12 recent contacts** ·
   **Not now**". The button appears only if the user ticked "It was lost or stolen".

What happens on each server, in this order and in one transaction where the database is concerned:
the list is stored, the device's key bundle and undelivered wraps are deleted, `SetDevices` is
written into its encrypted rooms, its sessions end with "This device was removed from the account",
and everybody who sees the account is told. After that:

| | What changes |
| --- | --- |
| Sign-in | Refused for good |
| Direct messages | The server refuses a message sealed for an older list. Contacts seal for the devices that are left. |
| Encrypted rooms | New epoch, new chains |
| A running call | New voice keys at once, 10 seconds of overlap (as for a removed member today) |
| Unencrypted rooms | Closed with the session |
| Files | It can still open a file it has downloaded or has the key of, but it can no longer download |

**What it can still read afterwards:** its cache, everything it had received, and room messages up
to the removal whose chains it has.

**When it is offline,** nothing is different. The removal does not need it. When it starts again, it
learns that it was removed and signs out. It offers "**Delete everything on this computer**" and
"**Keep my messages for reading**". It does **not** delete by itself: the server sends that message,
and a hostile server must not be able to erase someone's only history. Before it believes the server
it checks the signed list, which the refusal contains.

**A sold or reinstalled computer** is removed the same way. A device that has not been seen for six
months gets a hint in the list, no more.

**The last device cannot be removed.** That would be deleting the account, which is a different
feature.

## 13. How this fits forward secrecy (#85, PR #279)

### 13.1 The main question: before or after the weekly key rotation? (D27)

F4 replaces the account's encryption key every week, and the old one is deleted. With one key per
*account*, only one computer can have the current one. PR #279 is honest about it: the second copy
becomes read-only for encrypted conversations until this issue is done. The maintainer has accepted
that ("rotation may end the use of one account on two computers until #86 exists"). That answer
*allows* F4 to come first. It does not say that it should.

| | **A. Devices first** (recommended) | **B. Rotation first** (PR #279 as written) | **C. Rotation first, but only for accounts without a second copy** |
| --- | --- | --- | --- |
| Order | F0 to F3, **MD1 to MD5, F4**, MD6 to MD8, F5, F6 | F0 to **F4, MD1 to MD5**, … | F0 to F3, the sign-in number, F4, MD1 to MD5, … |
| Two computers | Work the whole time | **The second one can neither read nor write encrypted messages** for as long as five packages take | Work, except a rarely used laptop: the server does not know of it until it signs in, and it misses what was sent since the last rotation |
| Forward secrecy | Five packages later (20,500 to 24,500 added lines; the first encryption round, E0 to E6, had about 35,000). Until then a stolen key opens everything, as today. | Now | Now for most, later for people with two computers |
| Work done twice | None. F4 is written once, per device. | The "stale copy" state with its notice, button and rules is thrown away. Named keys, the publish check, the order of chains, sync marks and "caught up" are written per account and then again per device, with tests and model. A guess: 2,000 to 3,000 lines. | The same, and one more state to explain |
| What can go wrong | More changes to the encryption at once before users see anything of it | People lose messages on their laptop, and a clear notice does not give them back | An account changes from one state to the other without the user doing anything |

**Recommendation: A.** The harm in B is certain and hits honest users every day. The gain in B is
protection against somebody who steals keys within those months, and it comes a little later in A,
not never. HayChat is unreleased, so few people are exposed to that thief yet. A also makes F4
simpler: "another copy renewed the key" can no longer happen, and the hardest part of its rules
(section 9 there) goes away.

If forward secrecy must come sooner, **C is better than B.** The sign-in number is a small piece of
MD2 that can be merged ahead of the rest.

F0, F1, F2 and F3 do not depend on the question, and nothing has to wait. MD1 only adds code to
`common/`, so it can start today.

**MD6 to MD8 before F5** (D28): once the server deletes old messages, a new device can get its
history only from another device. That has to exist first. And a retention that counts devices needs
a way to remove a lost one, or it holds every message for 30 days.

### 13.2 PR #279's plan, row by row

| There | With devices |
| --- | --- |
| **F1, cache** | One cache per device. Its key must not come from the account key (D3 there), because that one is locked. |
| **"Verified" in the cache** | The record also needs the device key and the named lists. They go into new kinds of evidence. The layout has room for it. |
| **F2, sync marks** | Per device and conversation, not per account. A restored backup is a new device with its own marks, so a mark never has to go down for it. |
| **F3, chain keys** | No change: they belong to one device already. "The sender keeps the first key and answers every member" becomes every device. |
| **F4, rotation** | Each device rotates its own key on its own timer. The bundle names account, device and server. "Replaces" (D19), the confirmation and "caught up" are per device. The server accepts messages only on the newest chain **of the sending device** (D34), or two computers would lock each other out. |
| **F5, "fetched by every reader"** | By every active device of every reader that was given a key. A removed device no longer counts. |
| **A device that is off for months** | Counts like an absent member there: messages wait for it until the hold time (30 days), then they go. When it comes back, it has a gap and an outdated key. It publishes a new key and offers "Get your history from another device". Contacts leave out a device whose newest bundle is more than 60 days old, **if** the account has another device with a newer one, so nothing is sealed to a forgotten laptop for years. It gets wraps again as soon as it has signed in. |
| **What 30 days means** | With more devices, somebody is behind more often. In direct messages, too, 30 days will often be the usual case and not 7. The devices page can say "Laptop has not fetched messages for 3 weeks". |
| **F6, ratchet** | One session per pair of devices, also between a user's own. With 3 devices on each side a message has 5 recipients. Its 405 bytes are then needed 5 times, or a message key is wrapped 5 times. The sender's other computers finally get a proper copy ("The sender's own copy" there is only the local cache). |

### 13.3 What has to change in PR #279's document

This is a list for its author. Nothing was changed there. Line numbers are left out, because the
document is still being edited; the sections are those of f61fb8c.

1. **4.2 and D3, the cache key.** Do not derive it from the identity key. Use a separate random
   storage key in the profile, also in the backup. From MD6 on the identity key is not on the disk
   in the clear. If F1 merges first with today's text, MD6 has to write a new header for every file.
2. **4.3 and 5.** The field "identity key its signature was verified with" stays the account key.
   Add evidence kinds that begin with the device key and the named lists.
3. **6.1 and 6.2, marks.** Primary key with the device instead of the user. The paragraph that
   rejects "one mark per device" falls. If F2 merges before MD2, MD2's migration adds the column.
4. **6.3, the table.** One more line for a waiting item: "The sender's device list has not arrived".
5. **7.1, F0.** The order and the check for duplicates by user *and* key name, not by user. Better
   still, the hash tree of section 7.1 at once. `ServerSealRefused` also when the sender's device
   lists are out of date. D30: "a current key of the account", not "the account's current key".
6. **7.2, D14, R3, R4.** "Member" becomes "device" where keys are handed out.
7. **7.3.** The bundle is the one of section 5.4 here, signed by the device. D18's reason, "only
   that key can sign a new bundle", becomes "only a device on the list which that key signed". D19,
   the confirmation and D34 per device. The case "newer, and not one of its own" makes the copy a
   device.
8. **8.1 to 8.3.** A reader is a device. `recipient_user_ids` becomes a list of devices, and the
   direct messages' wraps are in their own table. The room statement has to be tested again.
9. **9.** The stale copy, "read-only" and **Use this copy instead** go away. The table "One account
   on two computers" says "Everything" in every row. A restored backup makes a new device and does
   not "take over".
10. **10.3.** Sessions per pair of devices, the user's own included.
11. **11, 12.1 and 14.** The order. The loss "a second copy of the account" disappears. Questions 2
    and 5 get a note.
12. **7.6, the model.** It needs accounts with several devices before F4 is written.

## 14. Before or after MLS (#268)? (D30)

MLS (RFC 9420) is the standard for encrypted groups. Its members are *clients*, so each device is a
leaf of the group's tree. RFC 9750 says about new devices that they get no history from the
protocol, and that the application must provide it (6.7).

**Before.** MLS needs an answer to every question of this document: which devices belong to an
account, who says so, how one is added and removed, and where its history comes from. MLS leaves all
of them to the application. Doing MLS first would mean answering them inside a far larger change.
And
#268 waits for the outside review and the first release, while F4 is close.

| | |
| --- | --- |
| **Stays** (about three quarters of the work) | Device list and its rules, locked account key, sign-in, sign-in numbers, pairing, own-device messages, history transfer, removal, the whole user interface, device bundles (they become MLS key packages and credentials), sync marks per device |
| **Is thrown away for rooms** | Envelopes with one wrap per device for sender keys and voice keys, chain distribution, key requests and forwards per device, `SetDevices` as the start of an epoch: most of MD4. They already exist per member today, and MLS would replace them anyway. |
| **Depends on #268's design** | Whether the signed member log stays next to MLS. If it does, format 2 stays. |

With MLS a change of devices costs less: about the logarithm of the number of devices instead of one
wrap for each. That is an argument for MLS in large rooms, not for waiting. At today's limit of 100
members the numbers of section 1.3 are bearable.

## 15. The order of work

Each package is one pull request that can be reviewed and merged alone. Sizes are added lines,
estimated from merged packages of the same kind: account keys (E1) had 4,735, encrypted direct
messages (E2) 4,938, the member log (E4a) 6,605, room messages (E4b) 6,078, invite codes and
registration (G1) 5,492, key backup (PR #278) about 7,700 so far.

| Package | Contents | Protocol | Migration | Size | What the user gets |
| --- | --- | --- | --- | --- | --- |
| **MD1** Basics | `common/`: list, merge rules, signature wrapper, bundle version 3, envelope with tree, log format 2, locked key, pairing. Test vectors. | no | no | 3,500 to 4,500 | Nothing |
| **MD2** Server and sign-in | Section 6; key bundles per device; pins and digests; sign-in numbers. Every account still has one device. | yes | yes | about 5,000 | Two computers with different display names no longer rename the account |
| **MD3** Direct messages | Section 5.4 for all message signatures; section 7 | yes | yes | 4,000 to 5,000 | Direct message pages load 40 % less |
| **MD4** Rooms and voice | Section 8. **The largest and riskiest one.** | yes | yes | 6,000 to 7,000 | Smaller downloads in rooms |
| **MD5** Copies become devices | Section 10.1 to 10.3, Settings → Devices (read only), notices | small | no | 2,000 to 3,000 | **Two computers, each with its own keys.** A second one is still set up by copying the profile or restoring a backup. |
| *F4* | *Key rotation, per device* | | | | *Forward secrecy* |
| **MD6** Lock and remove | Sections 4.2 and 12, own-device messages, restored backups | yes | yes | 3,000 to 4,000 | **A lost laptop can be locked out** |
| **MD7** Add by code | Section 11 without the history | yes | no | 4,000 to 5,000 | **Adding a computer without copying files** |
| **MD8** History | Transfer, verified marks and names kept in step | yes | yes | 3,000 to 4,000 | **The new computer has the old messages** |

*F0 to F3 come before or beside MD1 to MD4, F5 and F6 after MD8.*

**Together about 30,500 to 37,500 lines.** This is as much as the whole first round of end-to-end
encryption, and that should be said before it starts.

**What is worth doing if the rest never comes?**

- MD1 and MD2 alone are not worth it.
- After **MD3** there is a small gain in bandwidth, no more.
- **MD5** is the first real stopping point: two computers work, also with key rotation. A stolen one
  cannot be locked out yet, as today.
- **MD6** is the second and the most valuable one. MD5 without MD6 should not be the end.
- **MD7** is comfort: after MD6 a backup file does the same job in more steps.
- **MD8** becomes necessary only with F5.

MD3 and MD4 could swap places. MD6 could come before F4 if locking out a stolen laptop matters more
than rotation. That costs forward secrecy another 3,000 to 4,000 lines of waiting.

### 15.1 Tests and proofs

| Package | Unit tests | Live proof (`dev/device-proof.sh`, `./dev.sh live --devices`) |
| --- | --- | --- |
| MD1 | Vectors from `dev/tools/e2ee-vectors.py` for every layout. A changed byte at every position. Lists: order, duplicates, 64 and 65 entries, no active one. Merging in every order gives the same result. The tree for 1 to 500 wraps, against a second implementation in Python. The rules of the model, with random runs, against the real code. | – |
| MD2 | An upgraded database. Every answer of section 6.1. Two different lists from two servers. A removal is never refused. Sign-in numbers: crash, copy, restored database. The admin key, invites, approval, ban and kick with devices. | One client, all of today's proofs unchanged |
| MD3 | A message signed by every kind of device: active, removed, unknown, on a list the reader lacks. Old signatures. `ServerSealRefused` for a missing device. Edits and deletes from another device. | Three devices of Alice and two of Bob, set up by the harness: every one reads everything, the server's rows are checked with SQL |
| MD4 | The log: every action in format 2, format 1 before it, `SetDevices` for a manager who is not a member, a damaged log and its repair. Requests, forwards and rejects per device. Voice: takeover by another device, removal during a call. | An encrypted room with two devices per member: device added, device removed, voice at the same time |
| MD5 | Section 10.3, line by line. The notice appears once. | A copied profile directory: both sign in alternately until one becomes a device; both go on reading |
| MD6 | Locking with a crash after every step. Wrong passphrase. A changed passphrase. Removal while offline. A forged "you were removed" without a list. | A device is removed while it writes, is offline, and is in a call. Its copied keys no longer open new messages. |
| MD7 | The prototype's tests: every byte, every crash. A server that swaps, repeats or drops messages. The limits per address. | Two harness clients pair. A wrong code, a wrong number, an expired code. |
| MD8 | Interrupted transfers. A record with a wrong signature. A sender that lies about a contact's key. | A new device shows a message whose row was emptied on the server |

The harness runs one client per process already. It needs `device-list`, `device-add`, `device-pair
CODE`, `device-confirm`, `device-remove`, `device-lock PASSPHRASE` and `device-history`, and the
event `device_changed`. The GUI proof (`./dev.sh live --ui`) gets the pairing dialogs.

**Measurements** for `docs/e2ee-measurements.md`: the table of section 1.3 with the real code, on
Linux and Windows; bytes and time of a sign-in with 1000 contacts of 1 and 3 devices; storing a list
for an account in 50 encrypted rooms; a room of 30 with 3 devices each. Budgets: no sealing over 16
ms on the interface's thread; a one-device account signs in as fast as today; storing a list takes
under 100 ms on the server.

**Documentation:** `docs/protocol.md` (all of it), `docs/user-guide.md` (a chapter "Your devices":
adding, removing, losing one, the passphrase, what contacts see), `docs/rooms-and-accounts.md`
(accounts and keys, the sentence of section 1.1), `docs/client-configuration.md` (`device_id` goes,
device key and locked key come), `docs/server-configuration.md`, `docs/testing-harness.md`,
`docs/plan/e2ee-design.md` (limitations), the `AGENTS.md` files.

### 15.2 What a user can lose, and what they are told

A loss that is not in this table is a bug.

| Package | What can be lost | When | What the user sees |
| --- | --- | --- | --- |
| MD1 to MD4 | Nothing. Going back to an older client is not possible after each protocol change, as always. | | |
| MD5 | Nothing. The old encryption key stays for old messages. | | "This computer is now a device of its own." |
| F4 after MD5 | What F4's own table says, without the row about a second copy | | PR #279, 12.1 |
| MD6 | The ability to change the device list | The passphrase is forgotten, and no backup with a known one exists | Beforehand, when choosing it: "Nobody can reset it." Afterwards: "Without the passphrase this account can no longer add or remove devices." |
| MD6 | Everything on a removed device that is not on another one | The user removed the wrong device, or the only one with the full history | The dialog names the device, and from F1 on it says "This device has messages that this computer does not have" if the marks say so. The removed device can still read its cache. |
| MD6 | The account | The account key was in the clear on a stolen device | Section 12, step 2 |
| MD7 | Encrypted messages from before a device was added, on that device | Always, until MD8 (Full history rooms excepted) | "Sent before this device was added." |
| MD7 | "Verified" marks on the new device | The old one goes offline before it has sent them, and the user continues without | The question of section 11.5; afterwards contacts are "unverified" there |
| MD8 | History that no device has any more | Every device with it is gone | "This message is no longer on the server, and none of your devices has a copy." |
| F5 after MD8 | On a device that was off for longer than the hold time: what came in between | It can be fetched from another device, if one has it | "Get your history from another device" |

## 16. Risks

| Risk | Answer |
| --- | --- |
| **MD4 touches everything that is hard:** the log, epochs, chains, voice | It adds one log action and a second loop, and no new cryptography. MD1's model runs against the real code before it. |
| Four packages without a visible gain | They are the price of doing it once. Section 15 says where one can stop. |
| People choose a weak passphrase | At least 12 characters, advice for four random words, 115 ms per guess. A thief needs the device first. |
| People forget it | Nothing breaks, a backup can help, a yearly check. This is a real cost of D2. |
| The merge rule can never forget anything, so an account ends after 64 devices | 64 is one new device every nine months for 48 years. Then: a new account. |
| A mistake in the merge or hold rules opens the account to a removed device | The most dangerous kind of mistake here, so it has the model, vectors, a live proof, and a place in the outside review (#83) |
| Old copies with the clear account key | Said once when locking, and in the user guide |
| A user with one device sees "Add a device", chooses a passphrase and stops | Harmless: one device with a locked key |

## 17. Follow-ups, not in this plan

- An admin can block one device of an account whose owner has lost the passphrase (question 5).
- A QR code next to the typed code, once there is a phone client or a wish for it.
- Messages to yourself.
- A record of all lists that the server cannot rewrite (key transparency). It would close the gap of
  the contact who has not been told.
- Showing in a conversation which device wrote a message, as a developer option.
- Unlocking with the operating system's keychain or a security key.

## 18. Open questions for the maintainer

Each can be answered without reading the rest.

1. **May people have to choose a passphrase as soon as they use a second computer?** They need it
   only to add or remove a computer, never to sign in. Without it, whoever steals the laptop owns
   the account for good. The other way is that only the first computer can add or remove others: no
   passphrase, but if that computer breaks and there is no backup, nothing can be changed any more.
   *Recommended: the passphrase, the same one as for key backups.*
2. **Should several devices come before the weekly key change?** You decided that the key change
   *may* end the use of two computers for a while. If devices come first, that time never happens,
   but protection of old messages against a stolen key comes five packages later. *Recommended:
   devices first (MD1 to MD5, then F4). If the key change must come sooner: only for accounts where
   the server has seen no second copy.*
3. **What do contacts see when somebody adds or removes a computer?** *Recommended: one small grey
   line in the conversation, no warning, and "verified" stays.* Contacts can see how many computers
   somebody uses, but not their names.
4. **Are five computers at the same time and 64 in an account's lifetime enough?** Every further one
   makes encrypted rooms more expensive for everybody. *Recommended: yes.*
5. **Should an admin be able to block a single computer of a member** who has lost the passphrase
   and had a laptop stolen? It would only work on that server and gives admins a little more power.
   *Recommended: not now, but later if somebody needs it. Until then the way is a new account.*

## Sources

- **Signal:** `Provisioning.proto`
  <https://github.com/signalapp/Signal-Android/blob/main/lib/libsignal-service/src/main/protowire/Provisioning.proto>
  (`aciIdentityKeyPrivate`); *A Synchronized Start for Linked Devices*
  <https://signal.org/blog/a-synchronized-start-for-linked-devices/>; *Linked devices*
  <https://support.signal.org/hc/en-us/articles/360007320551> (at most 5); M. Marlinspike, T. Perrin,
  *The Sesame Algorithm*, revision 2 <https://signal.org/docs/specifications/sesame/>.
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
