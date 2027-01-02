# Client Configuration

The client keeps its settings, its identity key, and its list of servers in one `config.json`
per profile. The client writes it itself (Settings and Server settings); editing it by hand is
rarely needed. Close HayChat first: it reads the file only when it starts, and what you change in
it while a client runs is lost at that client's next save. How to use those screens is in the
[user guide](user-guide.md).

## Location

- **Linux:** `$XDG_CONFIG_HOME/haychat/config.json`, or `$HOME/.config/haychat/config.json` when
  `XDG_CONFIG_HOME` is unset.
- **Windows:** `%APPDATA%\haychat\config.json`.

The file holds the client's private identity and encryption keys and is written with mode `0600`,
atomically: to a new file `haychat-<random>.tmp` next to it, which is then renamed over the old
one. (A `.tmp` file that a crash left is deleted at the next start.) Never share it or attach it to
a bug report. Without a [key backup](#key-backups) it is the only copy of those keys: a profile
that loses it is a new account on every server, and its end-to-end encrypted messages cannot be
read again (see [Backing up your keys](user-guide.md#backing-up-your-keys)). In an account with a
passphrase the identity key is not in it but, locked, in [`account.dat`](#accountdat) beside it.

Older Linux clients wrote to a malformed path, `$HOME$XDG_CONFIG_HOME/haychat/config.json`
(`$HOME$HOME/.config/haychat/config.json` with the default). When there is no config in the right
place, startup copies one found there and leaves the old file as it is.

### A config that cannot be read

`config.json` is your account, so the client takes it whole or not at all (#298). When it is there
but cannot all be read, the client does not start, writes nothing in the profile, and says which
file, where in it, and which key is the problem, never its value:

- **Not readable:** the file cannot be opened (its permissions, a disk error, a link to a disk that
  is not mounted), or it is empty.
- **Not a config:** it is not valid JSON (comments and trailing commas are accepted) or not an
  object, a value has the wrong type or is a number that does not fit, a key is there twice in one
  object, or there is a zero byte in it, which damage leaves and no text has. Save the file as
  UTF-8 (with or without a byte order mark): one saved as UTF-16 ("Unicode" in some editors) is
  refused too.
- **Keys that are not right:** half of a key pair is missing, a key is not hex of the right length,
  the halves of a pair do not belong together, or `encryption_key_signature` does not verify for
  the identity and encryption keys next to it. A missing `private_key` is no error when
  `account_key_locked` says that the account has a passphrase; then `device_private_key` has to be
  there.

Nor does the client start while **another file that it needs is there and cannot be read** (#449):
[`account.dat`](#accountdat), the [key store](#key-store) of a server in `servers[]`, and on Windows
[`haychat.lock`](#one-client-per-profile). Without them the client would take the account's locked
key for lost, or contacts for new ones, or two clients could run at once. It writes nothing and
names the file:

- **Another program has it open** and lets nobody read it, or has locked a part of it (`FileInUse` in
  place of `ConfigUnreadable` below, for `config.json` too). On Windows virus scanners, backups and
  sync programs do that for a moment; on Linux no program can. Start HayChat again when the other
  program is done.
- **Anything else** (`FileUnreadable`): HayChat is not allowed to open it, the disk has an error, it
  is a link to a file that is not there, or a folder has its name. The message says which.

On Windows a start waits for a file that is in use, and for one that it is not allowed to open, since
some virus scanners look like that: 3 seconds for all files together. In every other case, and on
Linux always, it ends at once. Do not delete the file. If it is lost for good, move it away: HayChat
then starts as if it had never been there, which for a key store means that
[every contact is new](#key-store).

A file that can be read but is damaged does not keep the client from starting. The sections about
[`account.dat`](#accountdat) and the [key store](#key-store) say what happens then.

Nor does the client start when it made new keys, for a new profile or one without encryption keys,
and cannot save them, because the folder is read-only or the disk is full: an account made with keys
that are only in memory would be lost when the client ends (`ConfigNotSaved` in place of
`ConfigUnreadable` below, also when the folder itself cannot be made).

The window shows this in an error dialog (and on stderr) and exits with code 1. `--headless` prints
`{"event":"startup_failed","message":"…","failure":"ConfigUnreadable"}` and exits with code 1;
`--ui-script` prints `{"ok":false,"cmd":"start","error":"…"}` and exits with code 1.

Correct the file or put a copy of it back; the client writes it as one line, so the message has the
column too. With a [key backup](#key-backups) you can also move the file away, start the client,
which then makes a new profile, and restore the backup over that. When `encryption_key_signature`
does not verify because you changed one of the keys yourself, delete that entry: the client signs
the keys that are there at the next start.

The client makes new keys only for a profile that has none: an identity key when there is no
`config.json` or neither `private_key` nor `public_key` nor `account_key_locked` is in it, an
encryption key when none of the `encryption_*` values but the time is in it. These are no errors
either: entries this version does not know [are kept](#entries-this-version-does-not-know), settings
out of their range are corrected as the table below says, and a profile of an older version is
completed.

### Entries this version does not know

An entry with a name this version does not know has no effect: a newer HayChat wrote it, or the name
is mistyped (`"server"` for `"servers"` gives a client without servers). It is not lost, though
(#307). The client keeps such entries as they are, at the top level and in a server's block, and
writes them back into the same object at every save, after its own. At start a `[Warning]` line
names the first 20 of them, never their values, which may be secrets; a name with anything but
letters, digits, `_` and `-`, or longer than 40 characters, is not printed either. Correct a
mistyped name while no client runs. Entries in a `user_voice` entry are not kept, and neither is
`friends`, which only the first versions used. So v0.1.0-rc9 and before, when one of them uses the
profile again, keep `share_sound` but forget every `screen_volume` and `screen_muted` at their first
save: the newer client then plays those screens at 100 % again. Nothing else is lost.

Because kept entries are written back as they were, a file with single quotes, names without quotes
or comments inside a value stays the lenient JSON that HayChat reads, and tools such as `jq` may
refuse it. The spaces and comments between a name and its value are not kept.

Restoring a [key backup](#key-backups) keeps them only when the backup is of the account the profile
has already, those of a server only when both also pin the same key for it. For another account they
are dropped: they may be keys of the old one. A backup never holds them.

**A profile a newer HayChat has used.** For some changes keeping an entry is not enough, because an
older client that does not act on it would do harm. So `config_version` says which version of the
file the client that used the profile last writes, now 3 (since the account's passphrase, #86). A client that finds a lower one, or none,
writes its own when it starts. When it is higher than the client knows, the client does not start,
whatever else is in the file, and leaves the file as it is: "this profile was used by a newer
HayChat" (`ConfigNewer` in place of `ConfigUnreadable` above). Start the newer HayChat, or update
the older one; do not lower the number by hand.

For developers: `CONFIG_VERSION` in `client/config_unknown.odin` must be raised by a change that
adds or alters

- state that has to move on, or to be used, together with something an older client still does (a
  ratchet, a list of the account's computers)
- a secret of the account, which an older client would leave out of a key backup; it raises
  `KEY_BACKUP_VERSION` (`client/key_backup.odin`) too, because a backup carries no unknown entries;
  `storage.key` is no such secret, since it only opens this computer's [message cache](#message-cache)
- the meaning or the type of an entry that is there already, or takes one away (an older client
  makes a new key where it finds none)
- an entry in a server's block that belongs to the server's key, unless it carries the pin it
  belongs to: unknown entries stay when the address changes and the pin is cleared
- something in `servers[].user_voice[]` that must not be lost

It is not raised for a setting that an older client can leave alone. Once a client with a raised
version has started on a profile, no older one does, so raising it is a breaking change.

## Keys

| Key | Purpose |
| --- | --- |
| `config_version` | Which version of this file the client that used it last writes (now 3), not a setting. Missing in a file from before there was one; a lower or missing one is replaced at the next start, a negative one is [an error](#a-config-that-cannot-be-read). A client does not start on a higher one than it knows: see [Entries this version does not know](#entries-this-version-does-not-know) |
| `display_name` | The nickname sent to every server that has no `servers[].display_name` of its own. A server's account belongs to the identity key: a new key gets an account under this name, and a new name renames that key's account. A server takes characters that do not show out of it (see [Display names](rooms-and-accounts.md#display-names)) |
| `private_key`, `public_key` | The client's Ed25519 identity in hex (64 characters each), generated on first start. A new one is made only when both are missing; one that is not valid is [an error](#a-config-that-cannot-be-read). In an account with a passphrase `private_key` is not there: see `account_key_locked` |
| `account_key_locked` | `true`: the account has a [passphrase](user-guide.md#the-accounts-passphrase) (#86). `private_key` is not in this file any more but, locked with the passphrase, in [`account.dat`](#accountdat), and this computer signs in with `device_private_key`. Written by HayChat; do not add, change or delete it by hand |
| `locked_key_devices[]` | What the account's other computers have of the locked key: `device_key` and `confirmed_at`, the last copy that came from it, by the time in it (Unix seconds). A computer sends its copy only once it has the key in no other form, so HayChat says from this which computers have no passphrase yet |
| `offered_locked_key` | The locked key (176 bytes in hex) of a passphrase that was set on another of the account's computers, as long as you have not said here that it was you (#463). This computer keeps the key that it has until then. At most one; a later one takes its place, and it goes when this computer has it or a later one. Default: not there |
| `offered_key_refused_at` | 0: HayChat still asks about `offered_locked_key`. Otherwise you said that it was not you, and no locked key with this time in it or an earlier one is asked about again (Unix seconds). Default 0 |
| `passphrase_changed_at` | Only from v0.1.0-rc9 and before, which took such a key without asking: the time in it, while the user has not said **OK** to "Your account has a new passphrase." It counts only as long as that copy is the one in `account.dat`. Default 0 |
| `passphrase_ask_after`, `passphrase_files_after`, `passphrase_try_after` | Until these times (Unix seconds) HayChat does not say again that the account or one of its computers has no passphrase, that there are key backups with an older one, and does not ask whether you still know yours. **Not now** and **Later** set them 30 days ahead; the question comes a year after the passphrase was last typed. Default 0 |
| `passphrase_seek_after` | Until this time (Unix seconds) this computer does not ask the account's other computers again whether they have the locked key. It asks when the account's lists look as if there was a passphrase and it has none, and then waits 30 days. A computer that has lost its `account.dat` does not wait: it asks after every start. Default 0; back to 0 as soon as it has one |
| `servers[]` | Configured servers: `id`, `name`, `short_name` (rail label), `host`, `port` |
| `servers[].pinned_server_public_key`, `servers[].pinned_server_fingerprint` | The server identity pinned on first connect. Cleared when the server's address changes or by **Forget key** in Server settings; replaced by **Trust the new key** |
| `servers[].display_name` | The display name used on this server only, set in Server settings. Default unset: the global `display_name`. Surrounding spaces are dropped when the config is read; a name of the wrong length is refused by the client like a bad global name ("Choose another name") |
| `servers[].use_invite_code` | Server settings → Signing up → **Use an invite code** (protocol 25): connect with `registering` set, so a server that would let anyone sign up shows the sign-up screen instead, to enter a code that grants roles or a room. Default off (`false` or absent). It changes nothing for an identity key that already has an account there, and an invite link sets it for its own connection without saving it. The code itself is never saved: it lives in memory until the server answers or the sign-up screen goes away |
| `servers[].copy_question_after` | The user answered **No, this is the only one** when this server's sign-in numbers said that a copy of the profile is in use (#86): until this time (Unix seconds, 30 days later) nothing asks about it again for this server. Only when the server says that it has a newer encryption key of this computer does the client ask again after a day, because encrypted messages wait then. Default 0: ask |
| `servers[].own_devices_awaited` | This profile was just restored from a [key backup](#key-backups) and has not heard yet on this server what the account's other computers know. Until it has, or for a minute, it encrypts nothing there. The client sets it with a restore and takes it away by itself. Default `false` |
| `servers[].video_screen_restore_token` | The Wayland screen sharing portal's restore token from the last screen share on this server (#210): passed to the next share, so a desktop that supports it (ScreenCast portal version 4 or later) can share the same monitor or window again without asking. Every share replaces it with the new token the portal hands out (tokens are single use; a share that gets none clears it), and a cancelled share keeps it. Default unset: the portal's picker asks. A value longer than 256 characters or with anything but printable ASCII is ignored. Not used on X11 or Windows. Delete it to be asked again |
| `servers[].user_voice[]` | Voice playback per user of this server, set in Server settings → Voice: `user_id` (the server's account ID), `volume` (linear, 0 to 2, i.e. 0 to 200 %; unset is 1) and `muted` (Mute for me: this client does not play that user). `screen_volume` and `screen_muted` are the same for the sound of the screens that this user shares (#226), set with the speaker sign on the screen's tile and in the menus (**Screen volume**, **Mute screen for me**); muted, the server does not send it. Only entries that differ from the default are written, at most 256 per server. When the config is read, entries without a valid `user_id` or equal to the default are dropped, volumes are clamped, and of repeated users the last entry wins. Local only: the server never learns about them |
| `servers[].picture_rooms[]` | The IDs of this server's rooms where the user chose to always load pictures (#142). It matters only for a Public room while the server's registration is Open: anyone could post there, so its pictures wait for the user otherwise. At most 256; one more pushes out the oldest. Kept while the rule does not apply, and removed with the room. Local only |
| `servers[].picture_people[]` | Whose pictures load by themselves in the direct conversation with them (#142): `user_id`, `load` and, of a `true`, `identity_sha256`, the SHA-256 (hex) of that person's pinned identity key. The client adds a person with `true` when it shows a message of the user's own to them whose signature it verified, so pictures of someone the user never wrote to wait. A `true` counts only while that key is pinned: after the server's database was reset somebody else may have the ID, and after a change of key the user has to write to them again (encrypted) or choose. One without a valid `identity_sha256` is dropped when the config is read. A `false` holds whatever their key is, and the client never changes it by itself. At most 1024; one more pushes out the oldest `true`, never a `false`. Local only: it says whom the user has written to |
| `servers[].picture_server_key` | The server key (hex) that the two lists above belong to, written with them. While it is not the pinned key they have no effect, because IDs mean something only on the server that gave them, and the next change starts them anew |
| `encryption_private_key`, `encryption_public_key` | This profile's X25519 encryption key pair in hex (64 characters each), generated on first start. The private half is a secret like `private_key` and is never printed. One key for every server |
| `encryption_key_signature`, `encryption_key_created_at` | The identity key's Ed25519 signature (hex, 128 characters) over the encryption key bundle, and the bundle's creation time in Unix seconds. The client publishes the keys to every server it signs in to; since protocol 50 it signs them again for each server at each sign-in (that signature names the server and is not kept here), and this signature only shows that the keys in this file belong together. A key that is not valid, or a signature that does not verify against `public_key`, is [an error](#a-config-that-cannot-be-read), never replaced. To go on with the same encryption key after you replaced the identity key by hand, delete `encryption_key_signature`, `device_private_key`, `device_lists`, `own_devices` and `told_device_names`: the client signs again at the next start. To get a new encryption key, delete every `encryption_*` key; other users' clients take the new one without a word, and messages sealed to the old key do not open any more unless you put it into `older_encryption_keys[]`. When a server refuses the keys because it has newer ones of this computer, there is another copy of the profile. This one then becomes a computer of its own with new keys, or asks if it is one already. Only after **No, this is the only one** does the client sign the same keys again as of now and move `encryption_key_created_at`. For a day after that answer it does so without asking. When a server refuses the keys because another computer of the account has them, the client gets new ones, but not while these are less than a day old. Since protocol 39 the signature covers a version 2 bundle (both keys and the ML-KEM-768 key, see `encryption_kem_seed`): a profile with a version 1 signature keeps its X25519 key and is signed again with a newer `encryption_key_created_at` |
| `encryption_kem_seed` | This profile's ML-KEM-768 key (protocol 39, post-quantum plan Q2): the 64-byte FIPS 203 seed `d ‖ z` in hex (128 characters), generated once at start for a profile without one, from which the client derives the key pair at every start. A malformed one, or one that `encryption_key_signature` does not cover, is [an error](#a-config-that-cannot-be-read). A secret like `encryption_private_key`, never printed; the derived private key is kept in memory only and wiped on exit, and the public key goes in the bundle. One key for every server. A new seed under the same X25519 key is a new key for others, like a new X25519 key |
| `device_private_key` | The key this computer signs with, when that is not `private_key` (#86): the 32-byte Ed25519 seed in hex. The account's first computer has none and signs with `private_key` until the account gets a passphrase; a copy of a profile and a restored backup get one. A secret like `private_key`. It belongs to this computer alone: a [key backup](#key-backups) does not have it. One that is not a key is [an error](#a-config-that-cannot-be-read). Deleting it by hand makes this computer sign in as the account's first one again; in an account with a passphrase that is an error. |
| `device_lists[]` | The account's newest device lists as this computer knows them, in hex: which computers the account has, and which ones it had, signed by `private_key`. The client makes the first one at its first start and gives every server the lists it lacks. A list that is damaged or signed by another account is [an error](#a-config-that-cannot-be-read), because without it a removed computer would be forgotten here |
| `own_devices[]` | The account's computers that you know of, each with its `device_key` and the `name` you gave it here, or that a [key backup](#key-backups) brought from a computer that is not used any more. `named_at` is when you did (Unix milliseconds), left out when it is not known. For one that is on a list and not here you are asked whether it was you who added it. `gone` is true for a computer that you said is not used any more when you restored a backup; the client removes it from the account once it has your messages. In an account with a passphrase `removal` is the list that does so, signed when the backup was restored. The names go into this computer's key backups and, encrypted, to the account's other computers. No server or contact learns them |
| `told_device_names[]` | The names that you gave to the account's computers on another one of them: `device_key`, the computer that said so (`told_by`), `name`, `named_at` as that computer said it, and `told_at`, when this one heard it (both in Unix milliseconds). Names that came with a key backup or a copy of the profile are here too, as said by the computer they came from. A name that you gave here goes before these. Then comes the one that a computer gave itself, and of the others the newest counts, by the earlier one of the two times |
| `lost_devices[]` | The computers of the account that you called lost or stolen, one entry of 224 hex characters for each: the computer's key, since when somebody else may have had it, when you said so, and the account key's signature over that ([protocol.md](protocol.md#a-computer-that-was-lost-protocol-60)). An entry that the account did not sign counts for nothing. Nor does one whose computer `device_lists` does not have as removed, until it does. Do not delete one: this computer would ask again about the rooms, and take in again what the lost computer said, as far as others pass it on |
| `account_key_successor` | Which of the computers goes on in the place of the account key (#86): when the account got its [passphrase](user-guide.md#the-accounts-passphrase), the computer that used the account key as its own got another one, and it is still the same computer. Its device key in hex, or `none` when you removed that computer or nobody can tell which one it is; left out while a computer still uses the account key. HayChat notes it when it first hears of it, because somebody who has the account key from before can sign a later list that says something else. A device that such a list names is shown as a new one |
| `older_encryption_keys[]` | The encryption keys this computer had before, oldest first (`private_key`, `kem_seed` and `created_at`, as the `encryption_*` keys above). Secrets, for opening what was sealed to them: nobody seals anything to them any more. The client gets a new encryption key when a computer is removed from the account, when it becomes a computer of its own, and when another computer has the same key. Without this entry the encrypted messages from before cannot be read, unless they are in the [message cache](#message-cache) |
| `key_backups[]` | The [key backups](#key-backups) that this computer wrote, oldest first and at most 50: `path`, `made_at` (Unix seconds) and `locked_at`, the time in the locked key that is in the file. By that HayChat knows the files that open with an older passphrase; a file without it was written before there was one for the account. Whoever has one of the files and its passphrase has the account. HayChat only remembers them; it neither reads nor deletes them |
| `restored_key_stores` | Written only by restoring a [key backup](#key-backups), together with the restored keys: the name of the directory (`keys.import-<random>`) that holds the restored key stores until it has become `keys`. Not a setting. The next save after that leaves it out; do not add, change or delete it by hand |
| `voice_input_device` | Microphone, by SDL device name. Default `""`: the system default. A name that is not connected falls back to the system default, muted when the microphone goes during a voice session |
| `voice_listen_only` | `true`: Settings → Voice → **No microphone (listen only)** (#320). HayChat opens no microphone, whatever `voice_input_device` says, and voice is for listening. `false` (default, left unset): voice uses the microphone. Any other value is [an error](#a-config-that-cannot-be-read), so a mistyped `true` does not start the client with a microphone. `client --voice-loopback`, a diagnostic that is started by hand, reads no settings and opens a microphone all the same. An older HayChat on the same profile does not know the entry and uses the microphone |
| `voice_output_device` | Speakers or headphones, by SDL device name. Default `""`: the system default |
| `voice_mode` | `"voice_activity"` (default: send while louder than the threshold) or `"push_to_talk"` (send while the push-to-talk key is held) |
| `voice_ptt_key` | The push-to-talk key as an SDL key name, e.g. `"Space"`. Default `"Left Ctrl"`; an unknown name uses the default |
| `voice_ptt_global` | `true` (default: push-to-talk also works while another window has focus, see [Push-to-talk](user-guide.md#push-to-talk)) or `false` (only while the HayChat window has focus) |
| `voice_vad_threshold_db` | Voice activity threshold in dBFS, −80 to 0. Default −45 |
| `voice_input_gain` | Linear microphone gain, 0 to 4. Default 1 |
| `voice_output_volume` | Linear output volume, 0 to 2. Default 1 |
| `voice_bitrate` | Opus bitrate in bit/s, 12000 to 64000. Default 24000 |
| `voice_noise_suppression` | `true` (default: background noise is removed from the microphone, and in voice activity mode only speech opens it; see [Noise suppression](user-guide.md#noise-suppression)) or `false`. RNNoise does it, or WebRTC's suppressor while echo cancellation runs (see `voice_echo_cancellation`) or when RNNoise is missing (`librnnoise.so.0` on Linux, `rnnoise.dll` next to the executable on Windows); with neither, voice works without it |
| `voice_echo_cancellation` | `true` (default: WebRTC's AEC3 removes the voices HayChat plays from the microphone, so others do not hear themselves; see [Echo cancellation](user-guide.md#echo-cancellation)) or `false` (for headphones). It takes effect only when WebRTC audio processing loads (`libhaychat-webrtc-apm.so` next to the executable plus the system's `libwebrtc-audio-processing-2.so.1` on Linux, `haychat-webrtc-apm.dll` next to the executable on Windows); otherwise voice works without it. On Windows, while this or noise suppression is on, the audio devices open in raw mode (no Windows processing) |
| `video_screen_resolution` | The largest picture a screen share sends (#210): `"720p"` (at most 1280×720), `"1080p"` (default, at most 1920×1080) or `"native"` (the monitor's or window's own size). The aspect ratio is kept, and the server's limits always win. An unknown value is the default |
| `video_screen_fps` | The frame rate a screen share captures at: `5`, `15` (default) or `30`. Another number is the default; the server's limit always wins |
| `video_camera_device` | The camera for video in voice rooms (#89), by SDL camera name. Default `""`: the default camera (the first front-facing one, else the first SDL lists). A name that differs only in case matches; a name that is not connected refuses to start the camera with "No camera is named …" |
| `video_camera_resolution` | The largest camera picture to capture: `"360p"` (640×360), `"480p"` (854×480, so a 4:3 camera's 640×480 fits) or `"720p"` (default, 1280×720). The camera's own mode nearest to it that does not exceed it is used where the camera has one (see [Camera](#camera)); the server's video caps always win |
| `video_camera_fps` | The camera's frame rate: `15` or `30` (default). Another number reads as the nearer of the two |
| `video_receive_cameras` | Whether the cameras of the voice room you are in play at once (#207, V5): `true` (default, left unset) receives every camera at the small size; `false` asks the server for no camera until you watch one. Screen shares always wait for **Watch** |
| `video_picture_in_picture` | Whether one stream of the call you are in goes on in a small picture while the window shows something else (#225; Settings → Video): `true` (default, left unset) or `false`, which pauses all video then |
| `share_sound` | Whether the next shared screen comes with the sound of this computer (#226): the user's last choice, `true` or `false`. Unset until there was one: then nothing is shared, and the first click on **Sound** tells what the others will hear. Any other value is [an error](#a-config-that-cannot-be-read). Where this computer's sound cannot be shared, or the server does not allow it, it has no effect and stays. See [The sound of a shared screen](user-guide.md#the-sound-of-a-shared-screen) in the user guide |
| `remove_photo_details` | Whether PNG, JPEG, GIF and WebP pictures are uploaded without their location, time, camera and comments (#287; Settings → Files): `true` (default, left unset) or `false`. Read when a file is attached or tried again. Any other value is [an error](#a-config-that-cannot-be-read), so a mistyped `false` does not start the client. See [Files](user-guide.md#files) in the user guide for what is removed and what stays |
| `picture_auto_load` | Whether pictures in view are downloaded by themselves (#142): `true` (default, left unset) or `false`, which makes every picture wait for the user. The size limit (10 MB as stored) and the rules for Public rooms and direct conversations (`servers[].picture_rooms[]`, `servers[].picture_people[]`) hold as well. Any other value is [an error](#a-config-that-cannot-be-read), so a mistyped `false` does not start the client. In the window it is Settings → General → **Load pictures automatically**. See [Pictures](user-guide.md#pictures) in the user guide |
| `picture_play_animations` | Whether GIFs play while they are in view and the window is active (#142): `true` or `false`. Unset, the default, it follows the desktop: they play unless it asks for less motion, which the window reads once when it starts (until then, for at most 2 seconds or so, none plays by itself; Linux: the settings portal's `org.freedesktop.appearance` `reduced-motion`, else GNOME's `enable-animations`; Windows: "Animation effects"). In the window it is Settings → General → **Play GIFs**, which always writes the key; take it out to follow the desktop again. Any other value is [an error](#a-config-that-cannot-be-read). See [Pictures](user-guide.md#pictures) in the user guide |
| `register_url_handler` | `true` (default: the window registers this executable as the handler for `haychat://` links when it starts, unless it already is; see [`haychat://` links](#haychat-links)) or `false` (leave the handler as it is; `--register-url-handler` still registers) |

Settings → Voice writes the voice keys only when they differ from the default, so a later change
of a default reaches everyone who did not choose otherwise. When the config is read,
out-of-range numbers are clamped and invalid strings fall back to the default.

A `servers[].short_name` holds at most 3 characters (an emoji may count as several) and 8 bytes.
When the config is read, a longer one is cut between two characters; one that an older version
made from `name` is made again.

Video settings follow the same rule: defaults are left unset, an unknown `video_camera_resolution`
reads as `"720p"` and a rate other than 15 or 30 as the nearer of the two.

### Camera

The camera starts only when something uses it (SDL's camera subsystem is not started with the
window). Among the modes the camera offers, HayChat never takes MJPG (SDL does not decode it)
and prefers, in this order: a mode within `video_camera_resolution` that reaches two thirds of
`video_camera_fps` (the largest such size), then a larger one at that rate (scaled down), then
a slower one; at the same mode NV12, YUY2 and I420 before RGB, and those before a format SDL
has to convert. A camera with only MJPG modes cannot be used. `client --camera-probe` lists
what a camera offers and which mode HayChat picks ([video-manual-test.md](video-manual-test.md)).
`SDL_CAMERA_DRIVER` (`v4l2`, `pipewire`, `mediafoundation`) picks SDL's camera driver.

Server settings (`servers[].display_name`, labels, `servers[].user_voice[]`,
`servers[].use_invite_code`, `servers[].video_screen_restore_token`, `servers[].picture_rooms[]`,
`servers[].picture_people[]`) live in this one profile. Nothing syncs them between devices; a
[settings file](#settings-files) carries the first three.

## haychat:// Links

`haychat://` links (protocol 25, plan D19) are handed from the process the link starts to a
HayChat window that already runs, which comes to the front (at most every five seconds, since a web
page can open links by itself, #311), through a file only the user can
read: `link-handoff` in
`$XDG_RUNTIME_DIR/haychat/` (or, without a runtime directory, the config directory; on Windows
`%APPDATA%\haychat\`), created new with mode 0600 and deleted once read. The window records
its process ID in `instance` there so the second process knows it runs. Only one window owns
that file: a second window started while the first runs leaves it alone (and does not take
links), a window removes it at exit only while it still names its own process ID, and a file
naming a process that is gone is replaced by the next window. A second start without a link
leaves its request to the running window there too, as `raise-…` (below). None of these is
config. A link that HayChat cannot use goes the same way, so that the window says "This link cannot
be used" and why; one of more than 512 characters is replaced by `haychat://#`. The log has nothing
of its text, only the kind of error and its length.

A confirmed invite link's code stays in memory until the server has used it (you signed in,
the request is waiting for approval, or it was declined), another link replaces it, or the
server is removed or its pinned key changes (changing the address clears the pin). Until then a
settings change that reconnects the server, such as a new display name, still signs up with the
code. It is never written to `config.json` or a log.

The window registers this executable as the handler for `haychat://` links for the current
user when it starts, on its own thread, unless the handler already points at it (#169). On
Linux that is when `haychat.desktop` already holds exactly what HayChat would write and
`xdg-mime query default x-scheme-handler/haychat` prints `haychat.desktop`; on Windows when
`shell\open\command` is what HayChat would write and `URL Protocol` exists; if only
`ApplicationName` (below) is another, it writes that alone.
So the last HayChat started takes the handler, also after the client moved. `--headless`,
`--ui-script` and a start that only hands a link to a running window never register. A
failure (no `xdg-mime`, say) only logs a `[Warning]`; the window works as before.
`"register_url_handler": false` turns it off, for example to keep an installed HayChat as the
handler while running a development build.

`haychat-client --register-url-handler` registers the same way (also with
`register_url_handler` off) and exits:

- **Linux:** writes `haychat.desktop` (`MimeType=x-scheme-handler/haychat;`,
  `Exec="EXECUTABLE" %u`) to `$XDG_DATA_HOME/applications/` (by default
  `~/.local/share/applications/`), runs `xdg-mime default haychat.desktop
  x-scheme-handler/haychat`, and `update-desktop-database` on that directory where it is
  installed.
- **Windows:** writes `HKEY_CURRENT_USER\Software\Classes\haychat` (no administrator rights
  needed): the default value `URL:HayChat Protocol`, an empty `URL Protocol` value,
  `Application\ApplicationName` = `HayChat`, the name a browser asks with before it opens a link,
  and `shell\open\command` = `"EXECUTABLE" "%1"`. EXECUTABLE is `haychat-link-opener.exe` in the
  client's folder, a program without a console that starts `haychat-client.exe` with the link and
  without a terminal window. If a browser started the client itself, a console program, Windows
  would open a terminal window for each link, and put HayChat in front when it closes, before
  HayChat has read the link and however often a page opens one (#311). Without
  `haychat-link-opener.exe` in the folder the client is registered itself. The link opener passes
  on nothing but one `haychat://` link, and `haychat://#` for one that no HayChat link can look
  like, so that HayChat says it cannot be used. A HayChat that a link started has no window with
  its log.

## Settings Files

Settings → General exports and imports a settings file (#68); how to use it is in the
[user guide](user-guide.md#exporting-and-importing-settings). It is JSON with the keys of the
table above under the same names, and has nothing that is not a preference:

```json
{
  "format": "haychat-settings",
  "version": 1,
  "display_name": "alice",
  "voice_mode": "push_to_talk",
  "voice_ptt_key": "F5",
  "video_receive_cameras": true,
  "video_picture_in_picture": true,
  "servers": [
    {
      "host": "chat.example.com",
      "port": 12345,
      "pinned_server_public_key": "<64 hex characters>",
      "name": "Work",
      "user_voice": [
        { "user_id": 7, "volume": 0.5, "muted": false }
      ]
    }
  ]
}
```

- **In it:** `display_name`; `voice_mode`, `voice_ptt_key`, `voice_ptt_global`,
  `voice_vad_threshold_db`, `voice_input_gain`, `voice_output_volume`, `voice_bitrate`,
  `voice_noise_suppression`, `voice_echo_cancellation`; `video_screen_resolution`,
  `video_screen_fps`, `video_camera_resolution`, `video_camera_fps`, `video_receive_cameras`,
  `video_picture_in_picture`; and
  of each server `host`, `port`, `pinned_server_public_key`, `display_name`, `user_voice[]`, and
  `name` and `short_name` unless they are the automatic ones. An export writes a setting that has
  its default too.
- **Left out on purpose:** every key, signature and seed (the account belongs in a key backup),
  the account's computers (`device_lists[]`, `own_devices[]`, `told_device_names[]`,
  `key_backups[]`) and its passphrase (`account_key_locked`, `locked_key_devices[]`,
  `offered_locked_key`, `offered_key_refused_at`,
  `passphrase_changed_at`, `passphrase_ask_after`, `passphrase_files_after`,
  `passphrase_seek_after`, `passphrase_try_after`), `restored_key_stores`,
  `servers[].use_invite_code`, `servers[].video_screen_restore_token`, the server's `id` and fingerprint; and what belongs to
  one computer: `voice_input_device`, `voice_listen_only`, `voice_output_device`,
  `video_camera_device` and `register_url_handler`; and what protects you, so that no file can weaken
  it: `remove_photo_details`, `share_sound` (others would hear what this computer plays),
  `picture_auto_load`, `picture_play_animations` (someone may need GIFs to stand still) and `servers[].picture_rooms[]`; and
  `servers[].picture_people[]`, which says whom you have written to, with
  `servers[].picture_server_key`. A key that a later version adds stays out until it is put in one
  of the two lists (`client/settings_file.odin`).
- **Reading one:** at most 1 MiB, 64 servers and 256 people per server. A key that is missing
  leaves its setting as it is. A key HayChat does not know is ignored, and the confirmation counts
  them; a key left out on purpose is ignored too, and named there. Anything else that is not as the
  table above says refuses the whole file: a wrong type, a number out of its range (an import does
  not clamp), an address or a person twice, a name with a space at an end, two spaces in a row or
  characters that do not show, a `version` above 1. The same key under two addresses is fine: a
  profile may have a server by its address inside and outside.
- **Characters that do not show** are control characters, what turns the direction of writing,
  private use characters, and Unicode's `Default_Ignorable_Code_Point`. What emoji and some scripts
  need is fine where it changes what is drawn, and nowhere else: U+200D between two emoji, U+200C
  between two letters that Arabic script would join, both beside a virama, U+FE0E and U+FE0F after a
  character with a text and an emoji style, U+20E3 after a digit, `#` or `*`, a skin color after an
  emoji that takes one, the selectors of a Chinese, Japanese or Mongolian character's form, and the
  flags of England, Scotland and Wales (`common/name_text.odin`). A settings file from an older
  HayChat may have a name with one of these out of its place: it is refused too, and the message
  names the entry.
- **Servers** are matched by `pinned_server_public_key`; by address only when neither side has a
  key. An import never changes `host`, `port` or the pinned key of a server in the profile. A
  server it adds is pinned to the file's key, as an invite link does.
- **Writing:** the file gets mode `0600`, through a temporary file and a rename, and is refused
  inside the profile's own directory. An import is one write of `config.json`: it takes everything
  the confirmation shows, or nothing.

## account.dat

Beside `config.json`, in an account with a [passphrase](user-guide.md#the-accounts-passphrase)
(#86): the account's identity key, locked. It is the only place where this computer has that key,
and with a [key backup](#key-backups) and the account's other computers it is what brings it back.
Without the passphrase nobody can use it, HayChat included.

- **What is in it:** the account's public key, the locked key (176 bytes: the passphrase goes
  through argon2id as for a key backup, and the account key signs the whole), and a copy of
  `device_lists[]`. The layout is at the top of `client/account_file.odin`. The copy of the lists is
  for a `config.json` that was put back from an old backup: a computer that was removed since then
  stays removed.
- **How it is written:** mode `0600`, to a new file which is read back before it is renamed over the
  old one. So with a new passphrase the copy with the old one is gone at once. A disk may still
  hold the old bytes until it uses their place again; nothing in HayChat can change that.
- **The order.** The passphrase is set in steps, and a client that ends between two of them goes on
  with the next one when it starts, without asking: first `account.dat` is written, from a key that
  was locked and opened again once; then this computer gets a key of its own, if it signed in with
  the account's; then a server accepts that key; only then does `private_key` leave `config.json`.
  Until a server was there, the account's key therefore stays in `config.json`, and Settings →
  Devices says so.
- **A passphrase that was set on another computer** changes nothing in this file before you have said
  that it was you. Until then the locked key from there is in `config.json`, as `offered_locked_key`.
- **When it is gone or damaged,** HayChat works as before but can neither add nor remove a computer
  here. It asks the account's other computers for it at every start, and has it back as soon as one
  of them answers. Settings → Devices says that it is missing, and takes the key from a key backup
  too. When HayChat has to write a new one, and the one that is there is of another account or
  damaged, that one is kept: it becomes `account.dat.kept-` and 32 characters. Before that it looks
  once more: if the file is whole by then, its key counts like any other, and an older one does not
  replace it. Nothing takes the place of a file that is there and
  [cannot be read](#a-config-that-cannot-be-read).
- **A restored key backup replaces it.** The new one is `account.import-<random>` until `config.json`
  names it, like the [key stores](#key-backups), and then takes the place of `account.dat`, whatever
  account that was of. A backup of version 1 to 3 has none, so over another account `account.dat` is
  only deleted. The page asks before it that you accept that the old account is lost.

## Key Backups

Settings → Keys writes a key backup (#84) and restores one; what it is for and how to use it is
in the [user guide](user-guide.md#backing-up-your-keys). It has no setting: the file's path is
asked for each time, and the passphrase is never stored. It is the account's
passphrase: an account that has none yet gets the one its first backup is made with.

- **The file** (`*.hckeys`) holds the identity key, itself locked with the passphrase as in
  [`account.dat`](#accountdat), both encryption keys (X25519 and the ML-KEM
  seed), the global and per-server display names, the server list with each pinned server key, and
  every [key store](#key-store) without its `room_chains`, which the client fetches from the server
  again. That part is sealed with XChaCha20-Poly1305 under a key that argon2id derives from the
  passphrase (64 MiB, 3 passes, parallelism 1: RFC 9106's second recommended option; the header
  says what a file used). The layout is documented at the top of `client/key_backup.odin`. It is
  written with mode `0600` through a new temporary file and a rename, so a link planted at either
  name is replaced, never followed. The profile directory itself is refused: a backup there would
  be lost with the profile. An export that is killed half-way leaves its temporary file,
  `haychat-<32 hex characters>.tmp`, in the folder; the next export into that folder that succeeds
  deletes it once it is a day old (a younger one may be another client's).
- **The messages in it** (#85, the box **Include my messages**) are the [message
  cache](#message-cache)'s files, with the key of each file, in sealed pieces of 64 KiB after the
  keys (`client/key_backup_messages.odin`). A damaged piece costs only what is in it. `storage.key`
  is never in a backup. Neither are the `.damaged` and `.unreadable-N` copies, and files that do
  not open are left out; the page says how many. A cache file that cannot be read from the disk
  stops the export.
- **What it says of the account's computers** (#86, version 3): which one wrote it, the account's
  device lists, the names of the computers, and that computer's `older_encryption_keys[]`. A
  computer's own key for signing (`device_private_key`) is never in a backup.
- **Versions.** Version 2 brought the messages, version 3 the computers, version 4 the locked
  identity key in the place of the open one. This version writes version 4 and reads all of them. A
  file of version 1 to 3 has the open key: it brings an account without a passphrase, or, on a
  computer that has the account with one, leaves that as it is. When the locked key in a file opens
  with another passphrase than the file, HayChat asks for that one too. An older client refuses a newer one: "This backup was made by a
  newer version of HayChat. Update HayChat to import it."
- **What is checked.** Display names, hosts and ports must be ones Settings would accept, both when
  a backup is written and when it is opened. An export says which one it is and of which server; a
  file with any other is refused as damaged. The
  confirmation shows every server address in the backup before anything is applied or connected,
  and spells out any byte of a host that is not plain ASCII (`\xNN`).
- **What an import changes.** `private_key` and `public_key` (or `account.dat`), the
  `encryption_*` keys, `display_name` (when the backup has one), `servers[]` and the whole key store
  directory are replaced. Of two locked keys of the same account the later one stays. An `offered_locked_key` stays if it is later than that one, and HayChat goes on asking about it. The bundle in `encryption_key_signature` is signed again with a newer
  `encryption_key_created_at`, so no contact takes it for an old key served again. The voice, video, picture and link handler keys of this computer stay, and so do
  `servers[].user_voice[]` and `servers[].video_screen_restore_token` of a server that both
  profiles pin to the same key. Its `servers[].picture_*` keys, and entries this version does not
  know, stay only when the backup is of the same account
  ([above](#entries-this-version-does-not-know)).
- **What this profile keeps of the key stores.** Over another account and in a new profile they are
  the backup's. Over the same account a server must not be able to go back with the restore, so for
  each server in the backup these stay ([key store](#key-store)):
  - The higher `sign_in_number`. `signed_in_name` goes with the names and is the backup's.
  - `users[]`: every account pinned here, with its identity key, `first_seen` and `verified` as
    they are here, also when the backup has another identity key for it. From an entry of the
    backup with the same identity key it takes the device lists, for each device the keys with the
    later `created_at`, and `heard_at` if it is later, the entries of `heard_late` for devices that are not known here, `account_key_replaced_at` if this computer did not know of that and the backup's had heard of the device late (a date that only fitted there is checked again against the `heard_at` of here), and `verified` and `told_by`, but those only if `first_seen` here is before
    the backup was made: the contact may have had another key since then. A `verified` of the backup
    becomes an entry in `told_by`, as the word of the computer that made the backup. Accounts that only the backup has are as
    there.
  - `rooms[]`: the higher `log_version` of each room. If both have the same version with another
    `log_head_hash`, the server has shown this account two member lists. Neither is used:
    `log_head_hash` becomes all zeros, which no log has, and the room is refused from then on with
    "This room's member list was changed on the server".
  - `direct_conversations[]`: the ones of both.

  While one of these files is there and cannot be read, because another program has it open for
  example, nothing is restored and nothing is changed, and HayChat says so (#449). On Windows it
  waits half a second first. The same counts for an `account.dat` that this client could not use at
  its start. In the window the opened backup and your answers stay, so you only press the button
  again. If the file becomes unreadable only after that, just before the restore reads it, you choose
  the file and type the passphrase again. Over a damaged key store the backup's is restored.

  Nor is anything restored while a key store file lacks something that the client has in memory and
  cannot be written (#452). On Windows another program can have the file open so that others may read
  it and not replace it; a full disk does the same. The client saves it first, and tries that for half
  a second. If it fails, HayChat says so, and you press the button again or choose the file again as
  above. A file that is held and says the same as the client's memory stops no restore. When the list
  has a server twice, under two addresses, both entries have the one file, and the restore takes that
  as it is, after [what could not be written to it](#key-store). The same goes for the file of a
  server that you removed.
- **What a failure leaves.** Until `config.json` is renamed into place the profile is the old
  one, afterwards it is the restored one; there is nothing between. The restored key stores are
  written first, to `keys.import-<random>` next to `keys`, and the new `config.json` names that
  directory in `restored_key_stores`. With it in place, `keys` becomes `keys.old-<random>` (the
  same 32 characters), the staging directory becomes `keys`, and `keys.old-<random>` is deleted
  once that is on the disk. A client that starts and finds
  `restored_key_stores` finishes that. While the directories cannot be renamed (on Windows a
  virus scanner may hold a file open), the client uses the staging directory. On Linux the
  directory itself is synced between these steps, so a power cut keeps their order too.
- **What is cleaned up.** Only what an import made: directories named exactly `keys.import-` or
  `keys.old-` and 32 lowercase hex characters, and files named `account.import-` and the same. The first belong to an import that never took
  effect, unless `config.json` names them; the second hold the replaced account's key stores, and
  stay as long as there is no `keys`. The import itself or the next start deletes them, but only
  while it holds the [profile lock](#one-client-per-profile): without the lock they may be another
  client's import going on right now. On a file system without locks they therefore stay, and can
  be deleted by hand while no client runs. A copy of your own under any other name, such as
  `keys.old` or `keys.import-from-laptop`, is never touched.

## A New Account

**Settings → Devices → Make a new account…** (#468, `client/new_account.odin`;
[user guide](user-guide.md#making-a-new-account)) is a restore of an account that nobody has used yet.
It takes the steps of [a restored key backup](#key-backups) in the same order, with the same names,
so a crash, a full disk or a second client has the same outcome: the profile has the old account or
the new one, and nothing between. The new account has no key stores, no `account.dat` and no
messages, so none of the old account's are left. The backup that the page offers always has the
messages that this computer keeps, and the page says how many conversations could not be read.

| Of the old account's profile | In the new one |
| --- | --- |
| `voice_*`, `video_*`, `share_sound`, `register_url_handler`, `remove_photo_details`, `picture_auto_load`, `picture_play_animations` | Stay: they are about this computer |
| `servers[]`: `name`, `short_name`, `host`, `port` and the two `pinned_server_*` | Stay, so another server cannot pose as one of them |
| `servers[].user_voice[]`, `servers[].video_screen_restore_token` | Stay, as after a restore, for a server that is pinned: how loud somebody is here, and what the desktop lets HayChat share |
| `private_key`, `public_key`, the `encryption_*` keys, `device_lists[]`, `own_devices[]` | New ones. This is the only computer in the lists |
| `display_name`, `servers[].display_name` | Another name. The old account keeps its own on each server, which lets nobody else have it. The page suggests the old name and a number, which also goes behind a server's own name |
| `servers[].id` | A new number, as after a restore |
| `device_private_key`, `older_encryption_keys[]`, `account_key_successor`, `told_device_names[]`, `lost_devices[]`, `key_backups[]`, `account_key_locked`, `locked_key_devices[]`, `offered_locked_key`, `offered_key_refused_at`, every `passphrase_*` | Gone: they are about the old account and its computers |
| `servers[].use_invite_code`, `copy_question_after`, `own_devices_awaited`, `picture_rooms[]`, `picture_people[]`, `picture_server_key` | Gone: what the old account was asked, and the rooms and people that it chose |
| [Entries this version does not know](#entries-this-version-does-not-know) | Gone: they may be about the old account |
| `account.dat`, `keys/`, `cache/` | Gone, deleted once the new account is on the disk. An `account.dat.kept-` that HayChat [put aside](#accountdat) stays, as after a restore |
| `storage.key` | Stays. It opens only this computer's message cache |
| A call, messages that wait to be sent, text in the composer, files that are being sent or fetched | Gone. Every session ends before the new account is on the disk, and the new one starts as after a start of HayChat |

`testEveryEntryOfTheConfigIsDecided` fails for an entry of `config.json` that is in no row of this
table. HayChat 0.1.0-rc9 can read the profile: nothing in it is new.

- **The old account's list.** If the account has other computers, this one takes itself off their
  [list](#keys) first, so that it does not stay there as one that is in use. It signs the list with the
  account's key: the one in `config.json`, or the locked one if the passphrase was just typed for
  **Back up the old account first…**. That signed list is only in memory. `config.json` gets the list
  before a server does, so a full disk stops everything while nothing is different yet.
- **Nobody waits for that.** Every server that is connected has 3 seconds to take the list, which it
  answers by ending the session. Without an answer, or without the key, the new account is made all the
  same, and the last page says that this computer has to be removed on the other ones.
- **A client that ends in between** has the old account and may be off its list. It says at the next
  start that this computer was removed, and Settings → Devices has the new account there too. While
  HayChat runs, after a new account that could not be saved, it says that this computer has no new
  account yet. Nothing in `config.json` keeps that.
- **The only computer of an account** cannot be taken off its list. Its key is deleted here, so nobody
  signs in with it from this computer. Whoever else has the key can, until an admin bans the account.

## Deleting Everything

**Delete everything on this computer** (#86) is offered only on a computer that was removed from its
account while the account has another one
([user guide](user-guide.md#on-the-computer-that-was-removed)). It deletes what is in the profile
directory and has a name that HayChat gives.

- **`delete-everything`** is the mark that this is going on. It is written to the disk before anything
  is deleted, and is the last file to go. After a crash or a power cut the next start finds it, goes on
  with the deletion and loads nothing. A message box then says what is left and why. Only a file with
  HayChat's own text in it counts, so another file with this name deletes nothing.
- **The mark names the account** (`Account:` and the fingerprint of its public key). A HayChat from
  before this mark does not know it: started in the folder, it makes a new account beside what is left.
  So a start deletes nothing while there is a `config.json` that is another account's or damaged, or
  when the mark names no account. HayChat does not start then, and says what to do: delete
  `delete-everything` to keep the account in `config.json`, or `config.json` to have everything deleted.
- **A file that cannot be read now** says nothing about whose it is. On Windows a virus scanner often has
  `config.json` or the mark open for a moment. The start waits for that as it does for a file that it
  cannot delete, 3 seconds in all. If it still cannot read the file then, HayChat deletes nothing and does
  not start. It says that another program has the file open, or that it is not allowed to read it, and the
  next start goes on. The same when it cannot see whether the mark is there: only a mark that is
  not there means that there is no deletion. In a folder that may not be entered every start says that
  `config.json` cannot be read, with a mark or without.
- **The order.** First `storage.key`, `config.json` and `account.dat` with their older copies, then
  files that a crash left, `keys`, `cache`, `haychat.lock` and the mark. So from the first moment on
  nobody can read the messages that are still there.
- **What stays.** Every file with another name, also in `keys` and `cache`, and with it its folder.
  Of a link that has one of HayChat's names only the link goes, and not what it leads to. When the profile directory is itself a link, what
  HayChat has in the folder behind it is deleted. HayChat lists what stays, up to 20 of them.
- **What it does not look for:** key backups and other files outside the directory. It says that they
  stay, and names those that were made on this computer (`key_backups[]`), but not the one that this
  computer was added with, which is not noted anywhere. It also names, on Linux, the config of a very old
  client (above), which a client without a `config.json` would start with again.
- **Nothing is overwritten first.** SSDs and many file systems put new bytes somewhere else, so HayChat
  could not promise that the old ones are gone. Only erasing the whole disk does that.

## One Client per Profile

Every client that uses a profile directory (the window, `--ui-script` and `--headless`) first
takes an exclusive lock on `haychat.lock` in it (`$XDG_CONFIG_HOME/haychat/haychat.lock`,
`%APPDATA%\haychat\haychat.lock`): `flock` on Linux, `LockFileEx` on Windows. Two clients on
one profile would each save `config.json` and the key store from their own memory, and the
last save would win: pins, verifications, verified room heads and the "this conversation is
encrypted" flags could be lost (#81).

A second client on a locked profile does not start and reads or writes nothing in it:

- A second start of the window asks the one that runs to come to the front and exits with code
  0 (#168). It leaves `raise-…` (the profile path's hash) in the links' directory above, created
  new with mode 0600 and holding one fixed line; the window with that profile looks for it once a
  second, deletes it, which is the answer, and accepts nothing else in it. Without an answer
  within three seconds, because a `--headless` or `--ui-script` client holds the profile or the
  window hangs, the second start takes its request back, shows "HayChat is already running with
  this profile" in an error dialog (and on stderr) and exits with code 1. A second start that
  only passes a `haychat://` link to the running window (above) does so before it would take the
  lock, so links still work.
- How far the window comes is up to the desktop. X11 and Windows bring it to the front, out of
  the taskbar too. On Wayland an application may take the focus only with a token the launcher
  gave to the second start, which SDL cannot pass on to a window that is already open, so the
  compositor usually marks the window as asking for attention instead.
- `--headless` prints `{"event":"startup_failed","message":"HayChat is already running with
  this profile","failure":"ProfileLocked"}` and exits with code 3; `--ui-script` prints
  `{"ok":false,"cmd":"start","error":"HayChat is already running with this profile"}` and
  exits with code 1.

The operating system releases the lock when the process ends, a crash or `kill -9` included,
so there is no stale lock to clear and the file holds nothing (deleting it is harmless while
no client runs). On Windows HayChat may be unable to open the file, because another program, a virus
scanner for example, has it open, or because that is not allowed: who may not write this file cannot
save a profile either. A start [waits for that](#a-config-that-cannot-be-read) and then ends
(`FileInUse` or `FileUnreadable`, #449). Anything else that is wrong with the lock, such as a file
system without locks, and on Linux everything, only logs a warning, and the client starts as before.
To run two clients as the same user, copy the profile directory while no client runs on it. One of the two then becomes a device of
its own ([Your Computers](user-guide.md#your-computers)).

## Key Store

The other accounts' keys this profile has pinned live in one key store file per server, in a
`keys` directory next to `config.json`:

- **Linux:** `$XDG_CONFIG_HOME/haychat/keys/<server fingerprint>.json`
- **Windows:** `%APPDATA%\haychat\keys\<server fingerprint>.json`

The fingerprint is `servers[].pinned_server_fingerprint`, so a server whose key changed and was
trusted again gets a new, empty key store and its accounts are pinned again. The file is written
with mode `0600` (the directory `0700`), atomically like `config.json`, by the GUI and by the
headless harness (`--config-dir`), never by tests.

```json
{
  "format": 16,
  "server_public_key": "<the server's identity key, hex>",
  "sign_in_number": 12,
  "signed_in_name": "alice",
  "users": [
    {
      "user_id": 4,
      "identity_public_key": "<hex>",
      "verified": false,
      "first_seen": 1731600000,
      "bundles": [
        {
          "encryption_public_key": "<hex>",
          "created_at": 1731600000,
          "kem_algorithm": 1,
          "kem_public_key_sha256": "<hex SHA-256 of the ML-KEM public key>"
        },
        {
          "device_key": "<hex>",
          "encryption_public_key": "<hex>",
          "created_at": 1731700000,
          "kem_algorithm": 1,
          "kem_public_key_sha256": "<hex>",
          "device_lists": "<hex, 16 bytes for each name>"
        }
      ],
      "devices": "<hex, 48 bytes for each device>",
      "account_key_successor": "<hex>", "account_key_replaced_at": 1735600000,
      "device_lists": ["<hex, one signed list>"],
      "older_device_lists": "<hex, 16 bytes for each name>",
      "awaited_device_lists": [{"name": "<hex, 16 bytes>", "device_key": "<hex>"}],
      "heard_at": 1735600000,
      "heard_late": [{"device_key": "<hex>", "heard_at": 1735600000}]
    }
  ],
  "rooms": [
    {"room_id": 5, "log_version": 3, "log_head_hash": "<hex SHA-256 of entry 3>"}
  ],
  "room_chains": [
    {"room_id": 5, "epoch": 3, "sender_user_id": 4, "chain_id": "<hex, 16 bytes>",
     "start_index": 0, "chain_key": "<hex, 32 bytes>"}
  ],
  "direct_conversations": [
    {"peer_user_id": 4, "encrypted": true}
  ],
  "cache_files": [
    {"room_id": 5, "file_id": "<hex, 16 bytes>", "last_sequence": 812, "cursor": 40210,
     "mark": 40198},
    {"peer_user_id": 4, "file_id": "<hex, 16 bytes>", "last_sequence": 77, "erase_at": 1732204800}
  ],
  "sync": {
    "history_id": "<hex, 16 bytes>",
    "direct_cursor": 40180,
    "signed_in_seconds": 90210,
    "seen": [{"room_id": 5, "change_id": 40215, "seconds": 86400}]
  },
  "lost_devices": ["<hex, 112 bytes>"],
  "taken_back": [{"user_id": 4, "device_key": "<hex>", "at": 1735600000, "mark": true, "key": false}],
  "lost_answers": [
    {"device_key": "<hex>", "room_id": 5, "user_id": 9, "did": 1, "stays": false,
     "answered_at": 1735600000000, "heard_at": 1735600000000}
  ],
  "names": [{"room_id": 5, "name": "Garden"}, {"user_id": 4, "name": "Bob"}]
}
```

| Key | Purpose |
| --- | --- |
| `format` | The file format, 16 (protocol 17 added `direct_conversations`, protocol 18 `rooms` entries, protocol 19 `room_chains`, protocol 39 the pins' ML-KEM fields, #85 `cache_files`, protocol 50 `bundles`, the device fields, `sign_in_number` and `signed_in_name`, #85 `sync` and the cursors in `cache_files`, protocol 55 the `device_key` of `room_chains`, #86 `restored_from`, protocol 59 `told_by` and `key_changed`, #86 `account_key_successor`, protocol 60 `lost_devices`, `taken_back` and `lost_answers`, #86 `names`, #442 `heard_at` and `heard_late`, #453 `account_key_replaced_at`; an older file loads as is and is written back as 16). A client that finds a newer format uses the file read-only and never writes it, so a newer client's data survives |
| `server_public_key` | The server the file belongs to; a file for another key is not used for writing |
| `sign_in_number` | The number of this profile's last sign-in on the server (protocol 50), 0 before the first one. The client confirms it to the server once it is written here. If the server has seen a later one, a copy of this profile has signed in since, and the client writes a warning to its log ([protocol.md](protocol.md#several-devices-per-account-protocol-50)) |
| `signed_in_name` | The display name this profile last signed in with (protocol 50). The client asks the server to rename the account only when your name here is another one ([Display Names](rooms-and-accounts.md#display-names)) |
| `users[]` | One pin per account (see [Encryption keys](user-guide.md#encryption-keys)): its identity key as first seen (or as last trusted), whether you marked it verified, and when it was first seen. A new encryption key or a new device does not change `verified`, because the identity key signs for both |
| `users[].restored_from` | The date (Unix seconds) of the key backup that the pin came from, until the account has written a message after that. Until then the pin is as old as the backup, and the account may have removed a device since. Left out for every other pin |
| `users[].told_by[]` | What the account's other computers said of this contact ([protocol.md](protocol.md#messages-between-an-accounts-own-computers-protocol-59)): `device_key` is the one that said it, `vouched_at` when its word came that this is the contact's identity key (left out when this computer knew that already), `verified_at` when it said that the user compared the numbers there (left out when it did not), both in Unix seconds, and `via` the computers it had that from itself, their keys one after another in hex. `verified` stays the mark that was made on this computer. The contact counts as verified with either. A mark that came with a key backup, or with the copy of a profile that became a device of its own, is here too: `device_key` is the computer it came from, and `verified_at` the day of the backup, or the day on which the copy became a device. The numbers were compared then or earlier. A backup of version 1 or 2 does not name its computer, and its marks stay in `verified` |
| `users[].key_changed` | The user accepted this identity key on this computer in place of another one. The account's other computers are told so, and do not take the pin over: each one asks for itself |
| `users[].bundles[]` | The encryption keys of each of the account's devices, at most one entry for a device. `device_key` is left out for the device whose key is the identity key, which is the only one of an account without a device list. `created_at` is when the keys were signed: other keys of the same device that are not newer are refused. `kem_algorithm` (1, ML-KEM-768) and `kem_public_key_sha256`, the SHA-256 of the ML-KEM public key, are both there or neither: the 1184-byte key itself is not stored (2368 hex characters per pin would make the file about eight times larger) but taken from the server's next bundle whose key hashes to the pin, and kept in memory. An entry without them came from a version 1 bundle and is upgraded by a newer one with the same X25519 key. `device_lists` names the device lists that the entry's signature covers, and is left out when there are none. Up to format 5 the one bundle's fields stood in the user's entry itself |
| `users[].devices`, `device_lists`, `older_device_lists`, `awaited_device_lists` | What is known of the account's device lists (protocol 50, [plan](plan/2026-12-24-multi-device.md)), left out for an account without any, which is every account until servers take lists. `devices` are the devices of all lists together, with when each was added and removed; a removal is final and is never forgotten. `device_lists` are the newest lists, and those that an entry of `bundles` names, as they were signed, `older_device_lists` the names of the others, and `awaited_device_lists` those that a device (`device_key`) has named and that no server has sent yet: nothing is encrypted to the account until they are here |
| `users[].account_key_successor` | Which device goes on in the place of the identity key, once that is removed from the account's devices because the account got a passphrase: the same as `account_key_successor` in `config.json`, for a contact. In the dialog that compares keys it keeps the date of the one before, and has its own as well |
| `users[].account_key_replaced_at` | Where the line stands in the conversation which says that a device with a new key took the place of the first one (Unix seconds): that device's date, or when this computer heard of it, if the date is from before `heard_at`. Left out when there is no such line: in a file from before format 16 that had the device already. It is not changed any more |
| `users[].heard_at` | Until when the server has said everything that it knows of the account (Unix seconds): with a whole answer, or at a sign-in when its digest was the one that this file gives, and then until the last packet of that session. The file is written for it when a session begins, if the time is an hour old or more, then once an hour, and when it ends. Left out as long as that has not happened. In a file from before format 15 it is `first_seen` |
| `users[].heard_late[]` | The devices of the account (`device_key`) that this computer heard of although they are dated from before `heard_at`. `heard_at` of the entry is when it heard of them, in Unix seconds, and their line in the conversation stands there. Every other device has its line at its date. An entry is not changed any more |
| `direct_conversations[]` | The accounts (`peer_user_id`) with whom an encrypted direct message was sent or opened on this server (`encrypted` true). Such a conversation is never treated as an ordinary unencrypted one again (no silent downgrade); entries are only ever added |
| `rooms[]` | One entry per encrypted room whose member log this profile verified: the newest verified entry's version (`log_version`) and SHA-256 (`log_head_hash`). A log the server later serves without that exact entry (a fork) or ending before it (a rollback) is refused with "This room's member list was changed on the server". Heads only move forward and are never removed, even when the room is deleted |
| `room_chains[]` | The sender chains of encrypted rooms this profile holds (protocol 19): for a room, an epoch (member log version), a sender and a chain ID, the chain key at `start_index` and the sender's device whose chain it is (`device_key`, protocol 55, left out when that is the account's identity key), from which every later message key of that chain is derived. They come from verified key distributions (this profile's own chains included) and are secret like the private keys in `config.json`. This section is a cache: the server keeps every distribution sealed to its recipients, so a lost file is rebuilt by fetching them again, and old room messages open again. The sending side of a chain is never stored: every run of the client starts new chains, so a message index is never used twice |
| `cache_files[]` | What this profile last knew of each conversation's [message cache](#message-cache) file, for a room (`room_id`) or a direct conversation (`peer_user_id`): which file it is (`file_id`) and how far it was on the disk (`last_sequence`, the number of its last record). A file that ends earlier, or is another one, is noticed that way. It is brought up to date at most every 10 seconds, after the file itself, so the file may be ahead of it. `erase_at` is when the first message that only the server says is gone is due to be erased, `ended_at` when the profile learned that the account is no longer in the room; both in Unix seconds, and left out when there is nothing. `cursor` is the number of the server's change up to which the file is complete, and `mark` what of that the server may be told ([protocol.md](protocol.md#message-sync-protocol-53)); both are copies of what the file itself says last, belong to `sync.history_id`, and are left out when they are 0. `sync_again` (true) says that the server's numbers began again and the conversation is being read from the beginning. A key backup has this list only together with the messages and without the last three, and a restore makes it true of the files that are there |
| `sync` | How far the client has fetched the server's encrypted messages. `history_id` is the server's name for the history that the numbers belong to: with another one everything is fetched once more. `direct_cursor` is the number up to which every direct conversation is complete, and `signed_in_seconds` how long this profile was connected while it could write its files. `seen` notes that everything in a conversation up to `change_id` had arrived when that was `seconds`, while something in it waits for its key: after 24 hours of it the client gives up. A key backup has nothing of this, and a restore over the same account leaves this computer's own |
| `lost_devices[]` | The entries of `lost_devices` in `config.json` that were already used on this file: what those computers had said was taken out of `told_by`. A file that was not at hand when you removed a computer gets its turn when it is read |
| `taken_back[]` | The contacts of whom a lost computer (`device_key`) had said something that nobody else says: that you compared the numbers (`mark`), or that this is their identity key at all (`key`). `at` is when it was taken back, in Unix seconds. An entry is gone once the numbers are compared again |
| `lost_answers[]` | What you answered about the people whom a lost computer (`device_key`) had let into an encrypted room: `did` is the sum of 1 (it let them in), 2 (made them a manager), 4 (took them out), 8 (took the manager role from them) and 16 (changed who may invite people, without a `user_id`), `stays` whether that stays so, `answered_at` when you said it by the clock of the computer you said it on, and `heard_at` when this one took it in, both in Unix milliseconds. An answer from another computer has that one in `told_by`, and each computer has one answer to a question here. The newest counts, by the earlier one of the two times |
| `names[]` | The names of the encrypted rooms (`room_id`) and of the people (`user_id`) whose messages are kept in the [message cache](#message-cache), as the server gave them last. A computer that was removed from your account cannot ask a server any more, and shows them when you read its messages. They are not encrypted, although the messages are: whoever can read the file sees them. The name of a room goes with its messages. The name of a person goes when neither your conversation with them nor any room is kept any more, because nothing says who wrote in which room. A key backup has them only together with the messages |

A client keeps the key store in memory and saves it whole, so only one client may run on a
profile directory at a time; the [profile lock](#one-client-per-profile) makes sure of it.

**When the file cannot be written** (#460), because the disk is full, or because another program has
it open on Windows, the client says so under the composer and goes on with what it has in memory. It
writes the file again by itself, 5 seconds later, then after pauses that double up to a minute, and
takes the line away when it has worked. Until then what the file should say counts as if it stood
there: for a server whose name or address you change, for one that you remove and add again, and in a
key backup. Only when the list has a server twice, under two addresses, a key backup takes the file as
it is. As long as any key store is not saved, the client confirms none of the messages from your other
computers, on any server, so they stay there and are read again. When HayChat ends it tries once more,
half a second long. If the file is still held then, or HayChat crashes before, the file stays as the
last good save left it, and what was new is lost: a contact that you verified since is not verified at
the next start. Nothing is written any more once you have deleted everything on this computer or
restored another account.

Pins are security state: a file that does not parse, has an entry that does not validate, or
belongs to another server key is used read-only for the session and left exactly as it is, and
the client says so under the composer. Deleting the file (or the `keys` directory) only means the
next contact with each account is a first contact again, the encrypted conversations are
marked again as their messages open, and encrypted rooms' member logs are verified again from
the start and their chains fetched again; it does not lose messages, because they are sealed to
the encryption key in `config.json`.

Only a file that is not there is a new, empty key store. While it is there and
[cannot be read](#a-config-that-cannot-be-read), HayChat does not start. If that happens later, the
client does not sign in to that server: it says why, looks at the file again at every attempt to
connect, and signs in once it has read it. If the file is taken just after that look, the client
signs in, notices it, asks the server for nothing and ends the session; the next attempts wait
longer each time, as after other failures. Without the file a server could name another key for a
contact you have verified, and you would get no warning (#449).

**Going back to a client from before protocol 50** is not safe with a file of format 7 or newer.
Such a client does not write the file, but it also finds no pins in it, since the keys of an account
are in `bundles` now, where it does not look. So while it runs it takes every account's identity key
as if for the first time: it shows nobody as verified, and does not notice when the server gives it
another key for somebody you know. A server with protocol 50 or newer refuses such a client, but
one that means harm would not. Back in the newer client everything is as it was, because the file
was left alone.

**What was told to the account's other computers** is in `own-messages.dat` in the same directory:
hashes of what there is to say of the key stores, the names and the locked key in
[`account.dat`](#accountdat), requests that are not sent yet, and how far each other computer has
been told on each server. It is not there with only one computer. Deleting it, or damage to it, does
no harm: the client tells the others everything once more. It belongs to this computer's own key, so
a copied or restored profile starts a new one. A file that is there but cannot be read, because
another program has it open for example, is not replaced: the client tells the others nothing and
takes nothing from them until it can read it, which it tries every two seconds, and the servers keep
what is waiting. The computer that gets a key of its own with the
account's passphrase goes on with it.

## Message Cache

The client keeps every message of an encrypted room or an encrypted direct conversation that it
verified and opened (#85; what that means for a user is in the
[user guide](user-guide.md#messages-kept-on-this-device)). It fetches what it lacks after every
sign-in ([protocol.md](protocol.md#message-sync-protocol-53)). There is no setting and no size limit.
The files are next to `config.json`:

| Path | Contents |
| --- | --- |
| `storage.key` | 48 bytes: `HCSTORKY`, a version, and 32 random bytes, made once per profile, from which the key of every cache file is derived. As secret as `config.json` |
| `cache/<server fingerprint>/r<room ID>.hcmsgs` | One encrypted room's messages, edits and removals |
| `cache/<server fingerprint>/d<user ID>.hcmsgs` | The same for the direct conversation with that account |
| `….hcmsgs.<file ID>.damaged` | The parts of a file that did not read (below), for a week |
| `….hcmsgs.unreadable-1`, `-2`, … | A whole file that did not open, for a week |
| `storage.key.damaged-<random>` | A `storage.key` that did not read, for a week |

Files have mode `0600` and directories `0700`; a `storage.key` that others can read, for example
after a profile was copied, is closed to them when the client reads it. The layouts are documented
at the top of `client/message_cache_format.odin`.

- **What a record holds:** the sealed bytes exactly as they arrived, with the sender's signature,
  the key of that one message, and the identity key the signature was verified with. No chain key
  and no key of the account is in a cache file.
- **How it is written.** Records are only added at the end, collected for 50 ms and flushed to the
  disk together, on a thread of its own. Two things are ever cut off or overwritten: an
  append that a crash left unfinished, and a record that a deletion names. When more than a
  quarter of a file (and at least 1 MB) was erased, it is written anew under a new key, read back,
  and only then takes the old one's place. While that happens the directory needs room for both.
- **On a full disk** nothing is kept, and what the client overwrites for a deletion it overwrites
  all the same. The note that belongs to it is written once there is room again. If the client ends
  before that, the next start finds an overwritten record that nothing explains and says that the
  file was damaged; nothing but the deleted message is missing.
- **What a damaged file costs.** What is in the damaged part, and nothing around it. The rest goes
  on in a new file, the damaged part is saved as `….damaged`, and its messages are fetched from the
  server the next time they are shown. A file that does not belong to this profile, account or
  conversation, or whose header is damaged, is moved aside as `….unreadable-1`; so is every file
  when `storage.key` is lost, since they cannot be opened without it. Each logs a `[Warning]`. A
  `storage.key` that is there but cannot be read is never replaced by a new one: no messages are kept
  then until HayChat is started again.
- **How long these copies stay.** A week from when they were made, because a message that is
  deleted later may be in them; the client looks when it starts, for every server, and every hour.
  Copy them somewhere else if you want to keep them, under another name if that is in the same
  folder. They go earlier with the conversation or the server they belong to, and the `.damaged`
  ones when the author of any message in that conversation deletes it and the client can check
  their signature. For that it needs the message, in the file or on screen, or the history page
  that lists the deleted message: a notice about a message it does not have does not say enough.
  A `storage.key` from a backup of your disk therefore helps for a week.
- **Deletes are noted.** A message that its author deleted is remembered as deleted, about 170 bytes
  each, also when the client never had it. If the server lists the message later after all, it is
  not shown.
- **An older client** does not know these files and leaves them alone, but it uses a key store of
  a newer format only read-only (above): pins and verified marks it makes are not saved, and a
  client from before protocol 50 does not see those of format 7 or newer at all. A cache file or a
  `storage.key` that a newer client wrote is left as it is, and nothing is cached for it.
- **Copying a profile** copies the cache with it. Without `storage.key` the copy starts an empty
  one.
- **A restored key backup** (above) brings its messages. Over another account, and into a new
  profile, they are written to `cache.import-<random>` under this profile's own `storage.key`,
  which takes the place of `cache` in the same steps as the key stores; the old one becomes
  `cache.old-<random>` and is then deleted. Without messages in the backup the new one is empty.
  Over the same account the cache stays, and the backup's messages are added to it afterwards.
  The account changes only if at least as much of the messages could be written as was found when the
  file was opened. When `storage.key` cannot be used, Settings asks whether to restore the rest
  without them.
- **Adding messages from a backup** reads them into a `cache.import-<random>` that nothing else
  uses, checks each one, and appends what is lacking to this profile's files. The directory is
  deleted at the end, or at the next start. Nothing is taken from the backup about deleted
  messages.
