package client

import "../common"
import "core:crypto"
import "core:crypto/chacha20poly1305"
import "core:encoding/endian"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

// The key backup file (#84, #85): everything a profile needs to be the same person again on
// another computer, encrypted under a passphrase, and the encrypted messages kept on this one.
// This file is the format of the keys, pure procedures on buffers; key_backup_messages.odin has
// the messages', key_backup_profile.odin takes a backup from a profile and puts one into a
// profile, key_backup_state.odin runs both for the window and the harness.
//
// File, version 4. Integers are little-endian, offsets in bytes:
//
//    0   8  magic "HCKEYBAK"
//    8   4  version (4)
//   12   4  argon2id memory in KiB
//   16   4  argon2id passes
//   20   4  argon2id parallelism
//   24  16  argon2id salt, random
//   40  24  XChaCha20-Poly1305 nonce, random
//   64   4  n, the length of the block
//   68   n  the block: the ciphertext, as long as the plaintext, and the 16-byte tag
//   68+n    the messages, to the end of the file, when the block says that there are any
//
// The key is argon2id(passphrase, salt) with the parameters above, version 0x13, 32 bytes, no
// secret and no associated data. The passphrase is hashed as the UTF-8 bytes that were typed;
// it is not trimmed or normalised. The associated data of the AEAD is the whole 68-byte header,
// so a header with any changed byte does not open, not even one whose parameters give a valid
// key. New files use RFC 9106's second recommended option (KEY_BACKUP_ARGON2ID); a later build
// may raise it without a new version, since a file says what it was made with.
//
// The header is untrusted until the AEAD has opened the block, and argon2id's cost comes from
// it. So keyBackupReadHeader refuses parameters outside KEY_BACKUP_*_MAX before anything is
// allocated or hashed, and a block longer than KEY_BACKUP_BLOCK_MAX_BYTES is not even read.
//
// Older versions are still read. Version 3 has the account key itself. Version 2 has no computers.
// Version 1, which was made before messages were kept, has none either: its header ends at 64, its
// block at the end of the file, and its plaintext has no last byte.
//
// Plaintext, version 4. string16 is a u16 length and that many bytes of UTF-8:
//
//   32  the account's public key (Ed25519)
//  176  the account key, locked with the account's passphrase (account_lock.odin). In files from
//       before version 4 these two are the account key's seed, 32 bytes.
//   32  encryption private key (X25519)
//   64  ML-KEM-768 seed, d || z
//    8  the encryption key bundle's createdAt (u64, Unix seconds)
//    8  when the backup was made (i64, Unix seconds)
//    -  string16 display name
//    4  number of servers (u32), then for each:
//         string16 name, string16 short name, string16 host, 4 port (i32),
//         string16 this server's display name (empty: the profile's),
//         1 whether the server key is pinned (0 or 1), 32 the pinned key when it is
//    4  number of key stores (u32), then for each:
//         32 the server's identity key, 4 length (u32), that many bytes of a key store file
//   32  the device key (Ed25519 public) of the computer that wrote the file
//    4  number of its older encryption keys (u32), then for each, oldest first:
//         32 X25519 private key, 64 ML-KEM-768 seed, 8 createdAt (u64)
//    1  number of the account's newest device lists (u8), then for each:
//         2 length (u16), that many bytes of a list (common/device_list.odin)
//    2  number of computers the user knows of (u16), then for each:
//         32 device key, string16 what the user calls it, and from version 4 on 8 since when it
//         has the account key only locked (u64: lockedAt of the newest locked key that it is known
//         to have, or 0)
//    1  whether the messages follow the block (0 or 1)
//
// An account and its files have one passphrase: a file is written with the one that opens the
// locked key in it (keyBackupWriteFile), and an account without a passphrase gets one with its
// first file (State_keyBackupExportTo). So whoever opens the file has the account key, as before,
// but no file made from now on holds it under anything else, also when the file's own key leaks.
// Reading does not count on that: a locked key that the file's passphrase does not open needs the
// other one (keyBackupOpenAccountKey).
//
// The file never has the key that a computer signs with (#86, docs/plan/2026-12-24-multi-device.md
// section 10.4). Whoever restores it gets a new one and a new encryption key, and the encryption
// keys in the file only open what was sealed for the computer that wrote it. In files from before
// version 3 that computer is the account's first one, whose device key is the account key.
//
// A key store travels as its own file format (keystore.odin, KEY_STORE_FORMAT), written by
// keyStoreEncode and read by keyStoreParse, so a new key store format needs no new backup
// version. It has no room_chains: the server keeps every envelope they came from and the client
// fetches them again (ClientFetchRoomKeys). A key store belongs to the server whose identity key
// it names, and a server entry finds its store by the same key (pinned_server_public_key), so
// the entries carry the pins: without them the first connection after a restore would trust
// whatever server answered.
//
// Public keys are left out because they are derived, and the bundle's signature because an
// import signs a new bundle (key_backup_profile.odin says why). Nothing may follow the last
// byte. Names, hosts and ports must be ones the settings would take (keyBackupCheckNames).
//
// The profile's storage.key (message_cache_format.odin) is not in here, and is no secret of the
// account: it opens this computer's own cache files and nothing else, a profile without one makes
// one, and what the messages in a backup need is with them.

KEY_BACKUP_MAGIC :: "HCKEYBAK"
// A new secret in config.json that makes the account raises this and CONFIG_VERSION
// (config_unknown.odin): a backup does not carry entries its client does not know.
KEY_BACKUP_VERSION :: 4
KEY_BACKUP_SALT_SIZE :: PASSPHRASE_SALT_SIZE
KEY_BACKUP_NONCE_SIZE :: chacha20poly1305.XIV_SIZE
KEY_BACKUP_TAG_SIZE :: chacha20poly1305.TAG_SIZE
KEY_BACKUP_KEY_SIZE :: PASSPHRASE_KEY_SIZE
KEY_BACKUP_HEADER_SIZE :: KEY_BACKUP_HEADER_SIZE_V1 + 4
KEY_BACKUP_HEADER_SIZE_V1 :: 24 + KEY_BACKUP_SALT_SIZE + KEY_BACKUP_NONCE_SIZE

// A larger block, and a larger version 1 file, is neither written nor read. A key store with
// 1000 pins is about 0.5 MB.
KEY_BACKUP_BLOCK_MAX_BYTES :: 32 * 1024 * 1024
KEY_BACKUP_SERVERS_MAX :: 4096
KEY_BACKUP_STORES_MAX :: 4096
KEY_BACKUP_STRING_MAX_BYTES :: 4096
// A computer has one from every removal of another one, and there are at most DEVICES_EVER_MAX.
// With the weekly key change (#85 F4) this is enough for 78 years.
KEY_BACKUP_OLDER_KEYS_MAX :: 4096

// The passphrase rule: at least this many characters, nothing else. The upper bound only keeps
// a pasted document out of the hash.
KEY_BACKUP_PASSPHRASE_MIN_CHARACTERS :: 12
KEY_BACKUP_PASSPHRASE_MAX_BYTES :: 1024

// What an import accepts from a header. argon2id's time grows with memory x passes and its
// memory is taken in one block, so both are bounded, and their product: at most 1 GiB hashed,
// about five times KEY_BACKUP_ARGON2ID, however the two are combined.
KEY_BACKUP_MEMORY_MAX_KIB :: 256 * 1024
KEY_BACKUP_PASSES_MAX :: 16
KEY_BACKUP_PARALLELISM_MAX :: 4
KEY_BACKUP_MEMORY_PASSES_MAX_KIB :: 1024 * 1024

// RFC 9106 section 4's second recommended option's memory and passes, with one lane: core's
// argon2id fills lanes one after the other, so more lanes would give no speed.
KEY_BACKUP_ARGON2ID :: KeyBackupParameters {
	memoryKiB   = 64 * 1024,
	passes      = 3,
	parallelism = 1,
}

KeyBackupError :: enum u8 {
	None,
	// Reading a file
	NotABackup,
	NewerVersion,
	BadParameters,
	Truncated,
	TooLarge,
	WrongPassphrase, // or a damaged file: the AEAD cannot tell which
	BadContents,
	NewerKeyStore,
	ReadFailed,
	Cancelled,
	// The passphrase
	PassphraseTooShort,
	PassphraseTooLong,
	// Making one
	NoIdentity,
	BadServerPin,
	BadNames,
	StoreUnreadable,
	RefusedPath,
	WriteFailed,
	DiskFull, // Also when putting one into a profile
	FileBlocked, // An older file there is open, or may not be replaced
	// Putting one into a profile
	ProfileWriteFailed,
	ProfileFileInUse, // Another program has a file open that this profile is to go on from
	ProfileFileUnread, // Such a file cannot be read for another reason
	ProfileFileUnsaved, // A key store lacks what is in memory, and cannot be written
	StorageKeyUnusable,
	BackupChanged,
	OutOfMemory,
	NoRandomness,
	NoThread,
	Busy,
	AlreadyActive, // This computer is one of the account's
	TooManyActive, // Computers of the account
	TooManyEver,
	// "Only add" (message_cache_import.odin)
	OtherAccount,
	NoMessages,
}

keyBackupErrorText :: proc(err: KeyBackupError) -> string {
	switch err {
	case .None:
		return ""
	case .NotABackup:
		return "This file is not a HayChat key backup."
	case .NewerVersion:
		return "This backup was made by a newer version of HayChat. Update HayChat to import it."
	case .BadParameters:
		return "This backup's settings are outside what HayChat accepts. The file is damaged."
	case .Truncated:
		return "This backup is incomplete: the file ends too early."
	case .TooLarge:
		return "This file is too large to be a key backup."
	case .WrongPassphrase:
		return "The passphrase is wrong, or the backup file is damaged."
	case .BadContents:
		return "The backup opened, but its contents are not valid."
	case .NewerKeyStore:
		return(
			"The contacts in this backup were saved by a newer version of HayChat. " +
			"Update HayChat to import it." \
		)
	case .ReadFailed:
		return "The file could not be read."
	case .Cancelled:
		return "Stopped."
	case .PassphraseTooShort:
		return "The passphrase needs at least 12 characters."
	case .PassphraseTooLong:
		return "The passphrase is too long."
	case .NoIdentity:
		return "This profile has no valid keys to export."
	case .BadServerPin:
		return "A server's saved key in config.json is not valid, so nothing was exported."
	case .BadNames:
		return(
			"A name or a server address in this profile is not one HayChat accepts, so nothing " +
			"was exported. Correct it in Settings first." \
		)
	case .StoreUnreadable:
		return "A saved contact list could not be read, so nothing was exported."
	case .RefusedPath:
		return "Choose another folder: this one is HayChat's own profile folder."
	case .WriteFailed:
		return "The file could not be written."
	case .DiskFull:
		return "The disk is full."
	case .FileBlocked:
		return(
			"The file could not be replaced. Another program may have it open, or you may not " +
			"change it. Close it there, or choose another name." \
		)
	case .ProfileWriteFailed:
		return "The restored keys could not be saved. This profile was not changed."
	case .ProfileFileInUse:
		return(
			"Another program has a file of this profile open, and HayChat has to read it first. " +
			"This profile was not changed. Try again in a moment." \
		)
	case .ProfileFileUnread:
		return(
			"HayChat has to read a file of this profile first, and cannot. Check that the disk is " +
			"there and that you may read HayChat's files. This profile was not changed." \
		)
	case .ProfileFileUnsaved:
		return(
			"HayChat has to save what it knows of your contacts first, and cannot. Another program " +
			"may have the file open, or the disk may be full. This profile was not changed. Try " +
			"again in a moment." \
		)
	case .StorageKeyUnusable:
		return(
			"This profile's storage.key cannot be used, so the backup's messages cannot be kept " +
			"here. This profile was not changed." \
		)
	case .BackupChanged:
		return(
			"The backup file has changed since it was checked, and less of it can be read now. " +
			"Nothing was restored. Choose the file again." \
		)
	case .OutOfMemory:
		return "There is not enough memory to open this backup."
	case .NoRandomness:
		return "The system gave no random numbers."
	case .NoThread:
		return "The system started no thread for it. Try again."
	case .Busy:
		return "HayChat is still busy with another backup."
	case .AlreadyActive:
		return "This computer uses this account already, so there is nothing to restore."
	case .TooManyActive:
		return deviceChangeText(.TooManyActive)
	case .TooManyEver:
		return deviceChangeText(.TooManyEver)
	case .OtherAccount:
		return "This backup is of another account."
	case .NoMessages:
		return "There are no messages in this backup."
	}
	return ""
}

KeyBackupParameters :: struct {
	memoryKiB:   u32,
	passes:      u32,
	parallelism: u32,
}

KeyBackupHeader :: struct {
	parameters:  KeyBackupParameters,
	salt:        [KEY_BACKUP_SALT_SIZE]u8,
	nonce:       [KEY_BACKUP_NONCE_SIZE]u8,
	// What keyBackupReadHeader found: where the block begins, and its length; 0 for one that
	// reaches to the end of the file (version 1). keyBackupSeal sets both itself.
	version:     u32,
	blockOffset: int,
	blockLength: int,
}

KeyBackupHeaderBytes :: distinct [KEY_BACKUP_HEADER_SIZE]u8

// One server of the profile. The rest of a config.json entry is this computer's settings
// (volumes, the screen sharing token) and stays out.
KeyBackupServer :: struct {
	name:        string,
	shortName:   string,
	host:        string,
	port:        i32,
	// The account's own name on this server. It belongs to the account: signing in with another
	// one renames it.
	displayName: string,
	pinned:      bool,
	pinnedKey:   common.IdentityPublicKeyBytes,
}

// An encryption key that the computer had before, for opening only.
KeyBackupOlderKey :: struct {
	privateKey: common.EncryptionPrivateKeyBytes,
	kemSeed:    common.KEMSeedBytes,
	createdAt:  u64,
}

// A computer of the account that the user knows of.
KeyBackupDevice :: struct {
	deviceKey: common.DevicePublicKeyBytes,
	name:      string,
	lockedAt:  u64, // As ConfigLockedKeyDevice.confirmed_at; 0 in files from before version 4
}

// An opened backup, or one about to be sealed. It owns everything; KeyBackupContents_deinit
// wipes the keys.
KeyBackupContents :: struct {
	accountKey:             common.IdentityPublicKeyBytes,
	// The account key: its locked form, empty in files from before version 4, and the key itself,
	// empty as long as only another passphrase than the file's opens that.
	lockedKey:              LockedAccountKey,
	identityPrivateKey:     common.IdentityPrivateKeyBytes,
	encryptionPrivateKey:   common.EncryptionPrivateKeyBytes,
	kemSeed:                common.KEMSeedBytes,
	encryptionKeyCreatedAt: u64,
	createdAt:              i64, // Unix seconds
	displayName:            string,
	servers:                [dynamic]KeyBackupServer,
	// Without room chains, and without cacheFiles and names when there are no messages.
	stores:                 [dynamic]KeyStore,
	// The computer that wrote the file, and what it knew of the account's computers. A file from
	// before protocol 50 does not name it (namesDevice), and device is the account key.
	device:                 common.DevicePublicKeyBytes,
	namesDevice:            bool,
	olderKeys:              [dynamic]KeyBackupOlderKey,
	deviceLists:            [dynamic][]u8,
	devices:                [dynamic]KeyBackupDevice,
	// Of an opened backup (key_backup_messages.odin).
	messages:               KeyBackupMessages,
	// Of no backup: an account that nobody has used yet, for this computer (newAccountContents).
	isNew:                  bool,
}

KeyBackupContents_deinit :: proc(contents: ^KeyBackupContents) {
	delete(contents.displayName)
	for server in contents.servers {
		delete(server.name)
		delete(server.shortName)
		delete(server.host)
		delete(server.displayName)
	}
	delete(contents.servers)
	for &store in contents.stores {
		KeyStore_deinit(&store)
	}
	delete(contents.stores)
	for &key in contents.olderKeys {
		crypto.zero_explicit(&key, size_of(key))
	}
	delete(contents.olderKeys)
	for list in contents.deviceLists {
		delete(list)
	}
	delete(contents.deviceLists)
	for device in contents.devices {
		delete(device.name)
	}
	delete(contents.devices)
	delete(contents.messages.path)
	crypto.zero_explicit(contents, size_of(KeyBackupContents))
}

// The passphrase rule for a new backup.
keyBackupCheckPassphrase :: proc(passphrase: string) -> KeyBackupError {
	if len(passphrase) > KEY_BACKUP_PASSPHRASE_MAX_BYTES {
		return .PassphraseTooLong
	}
	if utf8.rune_count_in_string(passphrase) < KEY_BACKUP_PASSPHRASE_MIN_CHARACTERS {
		return .PassphraseTooShort
	}
	return .None
}

// Whether an import may spend these parameters' memory and time. Checked before either is
// spent; argon2id.derive panics on values below its own minimums.
keyBackupParametersAreValid :: proc(parameters: KeyBackupParameters) -> bool {
	if parameters.parallelism < 1 ||
	   parameters.parallelism > KEY_BACKUP_PARALLELISM_MAX ||
	   parameters.passes < 1 ||
	   parameters.passes > KEY_BACKUP_PASSES_MAX ||
	   parameters.memoryKiB < 8 * parameters.parallelism ||
	   parameters.memoryKiB > KEY_BACKUP_MEMORY_MAX_KIB {
		return false
	}
	return parameters.memoryKiB * parameters.passes <= KEY_BACKUP_MEMORY_PASSES_MAX_KIB
}

// A header of KEY_BACKUP_VERSION; the length of the block is header's.
keyBackupWriteHeader :: proc(header: KeyBackupHeader) -> (data: KeyBackupHeaderBytes) {
	header := header
	copy(data[:8], KEY_BACKUP_MAGIC)
	endian.unchecked_put_u32le(data[8:], KEY_BACKUP_VERSION)
	endian.unchecked_put_u32le(data[12:], header.parameters.memoryKiB)
	endian.unchecked_put_u32le(data[16:], header.parameters.passes)
	endian.unchecked_put_u32le(data[20:], header.parameters.parallelism)
	copy(data[24:], header.salt[:])
	copy(data[40:], header.nonce[:])
	endian.unchecked_put_u32le(data[KEY_BACKUP_HEADER_SIZE_V1:], u32(header.blockLength))
	return
}

// Reads and checks a file's header: its magic, its version, its lengths and its parameters.
// file may be the beginning only, at least KEY_BACKUP_HEADER_SIZE of it, and fileSize is then the
// size of all of it. Allocates and hashes nothing.
keyBackupReadHeader :: proc(
	file: []u8,
	fileSize: i64 = -1,
) -> (
	header: KeyBackupHeader,
	err: KeyBackupError,
) {
	fileSize := fileSize < 0 ? i64(len(file)) : fileSize
	magic := KEY_BACKUP_MAGIC
	magicLength := min(len(file), len(magic))
	if magicLength == 0 || string(file[:magicLength]) != magic[:magicLength] {
		return {}, .NotABackup
	}
	if len(file) < 12 {
		return {}, .Truncated
	}
	// Before the lengths: another version may have another header, and may be larger.
	header.version = endian.unchecked_get_u32le(file[8:])
	if header.version > KEY_BACKUP_VERSION {
		return {}, .NewerVersion
	}
	switch header.version {
	case 1:
		header.blockOffset = KEY_BACKUP_HEADER_SIZE_V1
	case 2, 3, 4:
		header.blockOffset = KEY_BACKUP_HEADER_SIZE
	case:
		return {}, .NotABackup
	}
	if len(file) < header.blockOffset ||
	   fileSize < i64(header.blockOffset + KEY_BACKUP_TAG_SIZE) {
		return {}, .Truncated
	}
	header.parameters = KeyBackupParameters {
		memoryKiB   = endian.unchecked_get_u32le(file[12:]),
		passes      = endian.unchecked_get_u32le(file[16:]),
		parallelism = endian.unchecked_get_u32le(file[20:]),
	}
	copy(header.salt[:], file[24:40])
	copy(header.nonce[:], file[40:64])
	if !keyBackupParametersAreValid(header.parameters) {
		return {}, .BadParameters
	}
	if header.version == 1 {
		return header, .TooLarge if fileSize > KEY_BACKUP_BLOCK_MAX_BYTES else .None
	}
	header.blockLength = int(endian.unchecked_get_u32le(file[KEY_BACKUP_HEADER_SIZE_V1:]))
	if header.blockLength < KEY_BACKUP_TAG_SIZE ||
	   header.blockLength > KEY_BACKUP_BLOCK_MAX_BYTES {
		return {}, .BadParameters
	}
	if fileSize - i64(header.blockOffset) < i64(header.blockLength) {
		return {}, .Truncated
	}
	return header, .None
}

// The beginning of the backup file for contents, header and block, sealed under passphrase with
// header's parameters, salt and nonce. Use a fresh random salt and nonce for every file
// (keyBackupNewHeader). With messagesKey the block says that messages follow, and messagesKey is
// the key they are sealed with; the caller wipes it. The caller frees file.
keyBackupSeal :: proc(
	contents: ^KeyBackupContents,
	passphrase: string,
	header: KeyBackupHeader,
	messagesKey: ^KeyBackupMessagesKey = nil,
) -> (
	file: []u8,
	err: KeyBackupError,
) {
	keyBackupCheckPassphrase(passphrase) or_return
	// The plaintext grows as it is written, so every copy it outgrows is wiped too.
	wiping := common.WipingAllocator {
		backing = context.allocator,
	}
	plaintext := make([dynamic]u8, 0, 4096, common.WipingAllocator_allocator(&wiping))
	defer delete(plaintext)
	keyBackupEncodeContents(&plaintext, contents, messagesKey != nil) or_return
	header := header
	header.blockLength = len(plaintext) + KEY_BACKUP_TAG_SIZE
	if header.blockLength > KEY_BACKUP_BLOCK_MAX_BYTES {
		return nil, .TooLarge
	}
	key: [KEY_BACKUP_KEY_SIZE]u8
	defer crypto.zero_explicit(&key, size_of(key))
	passphraseDeriveKey(passphrase, header.parameters, header.salt, &key) or_return
	if messagesKey != nil {
		messagesKey^ = keyBackupMessagesKey(key)
	}

	file = make([]u8, KEY_BACKUP_HEADER_SIZE + header.blockLength)
	headerBytes := keyBackupWriteHeader(header)
	copy(file, headerBytes[:])
	tag := len(file) - KEY_BACKUP_TAG_SIZE
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	defer chacha20poly1305.reset(&ctx)
	chacha20poly1305.seal(
		&ctx,
		file[KEY_BACKUP_HEADER_SIZE:tag],
		file[tag:],
		header.nonce[:],
		headerBytes[:],
		plaintext[:],
	)
	return file, .None
}

// A header for a new file: a random salt and nonce, and parameters.
keyBackupNewHeader :: proc(
	parameters: KeyBackupParameters,
) -> (
	header: KeyBackupHeader,
	err: KeyBackupError,
) {
	header.parameters = parameters
	if !common.generateRandomBytes(header.salt[:]) || !common.generateRandomBytes(header.nonce[:]) {
		return {}, .NoRandomness
	}
	return header, .None
}

// Opens a backup file, except for its messages: contents.messages says where they are, without
// the path. file may be the beginning only, up to the end of the block, and fileSize is then the
// size of all of it. A wrong passphrase and a damaged file give the same error, because the AEAD
// cannot tell them apart. contents must be empty; the caller frees what it gets with
// KeyBackupContents_deinit, and on an error contents is empty again. It is filled in place so
// that no copy of the keys stays on the stack.
keyBackupOpen :: proc(
	file: []u8,
	passphrase: string,
	contents: ^KeyBackupContents,
	fileSize: i64 = -1,
) -> KeyBackupError {
	fileSize := fileSize < 0 ? i64(len(file)) : fileSize
	header := keyBackupReadHeader(file, fileSize) or_return
	// No minimum here: a backup is opened with whatever passphrase it was made with.
	if len(passphrase) > KEY_BACKUP_PASSPHRASE_MAX_BYTES {
		return .WrongPassphrase
	}
	block := file[header.blockOffset:]
	if header.blockLength > 0 {
		block = block[:header.blockLength]
	}
	key: [KEY_BACKUP_KEY_SIZE]u8
	defer crypto.zero_explicit(&key, size_of(key))
	passphraseDeriveKey(passphrase, header.parameters, header.salt, &key) or_return

	sealed := block[:len(block) - KEY_BACKUP_TAG_SIZE]
	plaintext := make([]u8, len(sealed))
	defer common.wipeAndDeleteBytes(&plaintext)
	ctx: chacha20poly1305.Context
	chacha20poly1305.init_xchacha(&ctx, key[:])
	defer chacha20poly1305.reset(&ctx)
	if !chacha20poly1305.open(
		&ctx,
		plaintext,
		header.nonce[:],
		file[:header.blockOffset],
		sealed,
		block[len(sealed):],
	) {
		return .WrongPassphrase
	}
	keyBackupDecodeContents(plaintext, contents, header.version) or_return
	if err := keyBackupOpenAccountKey(contents, passphrase);
	   err != .None && err != .WrongPassphrase {
		KeyBackupContents_deinit(contents)
		return err
	}
	end := i64(header.blockOffset + len(block))
	if !contents.messages.present {
		if end != fileSize {
			KeyBackupContents_deinit(contents)
			return .BadContents // Nothing may follow
		}
		return .None
	}
	contents.messages.key = keyBackupMessagesKey(key)
	copy(contents.messages.header[:], file)
	contents.messages.offset = end
	contents.messages.end = fileSize
	return .None
}

// Opens the account key in contents, if it is not open yet. WrongPassphrase when it is locked with
// another one. Slow (passphraseDeriveKey).
keyBackupOpenAccountKey :: proc(
	contents: ^KeyBackupContents,
	passphrase: string,
) -> KeyBackupError {
	if contents.identityPrivateKey != {} {
		return .None
	}
	return openLockedAccountKey(
		contents.lockedKey,
		contents.accountKey,
		passphrase,
		&contents.identityPrivateKey,
	)
}

// ── Plaintext ────────────────────────────────────────────────────

@(private = "file")
putU16 :: proc(data: ^[dynamic]u8, value: u16) {
	bytes: [2]u8
	endian.unchecked_put_u16le(bytes[:], value)
	append(data, ..bytes[:])
}

@(private = "file")
putU32 :: proc(data: ^[dynamic]u8, value: u32) {
	bytes: [4]u8
	endian.unchecked_put_u32le(bytes[:], value)
	append(data, ..bytes[:])
}

@(private = "file")
putU64 :: proc(data: ^[dynamic]u8, value: u64) {
	bytes: [8]u8
	endian.unchecked_put_u64le(bytes[:], value)
	append(data, ..bytes[:])
}

@(private = "file")
putString16 :: proc(data: ^[dynamic]u8, value: string) -> KeyBackupError {
	if len(value) > KEY_BACKUP_STRING_MAX_BYTES || !utf8.valid_string(value) {
		return .BadContents
	}
	putU16(data, u16(len(value)))
	append(data, value)
	return .None
}

// Whether contents' names have a length that HayChat takes, its addresses are ones it takes in its
// own settings (validateServerAddress), and neither has control characters. problem
// (temp-allocated) says which is the first that is not, and of which server; what may be
// anything is quoted and escaped in it. Both sides ask: what an import shows and connects to may
// come from somebody else, and a backup no import would take must not be written in the first
// place.
keyBackupCheckNames :: proc(contents: ^KeyBackupContents) -> (problem: string, ok: bool) {
	if !keyBackupDisplayNameIsValid(contents.displayName) {
		return fmt.tprintf("your display name %s", common.quoteName(contents.displayName)), false
	}
	for server, index in contents.servers {
		called := fmt.tprintf("the server %s", common.quoteName(server.name))
		if len(server.name) == 0 {
			called = fmt.tprintf("server %d in the list", index + 1)
		}
		if !keyBackupTextIsPlain(server.name) {
			return fmt.tprintf("the name of %s", called), false
		}
		if !keyBackupTextIsPlain(server.shortName) {
			short := common.quoteName(server.shortName)
			return fmt.tprintf("the short name %s of %s", short, called), false
		}
		if !keyBackupDisplayNameIsValid(server.displayName) {
			name := common.quoteName(server.displayName)
			return fmt.tprintf("your display name %s on %s", name, called), false
		}
		host, _, hasServer, problem := validateServerAddress(server.host, "", true)
		if !hasServer || len(problem) > 0 || host != server.host || !keyBackupTextIsPlain(host) {
			return fmt.tprintf("the address %q of %s", server.host, called), false
		}
		if server.port < 1 || server.port > 65535 {
			return fmt.tprintf("the port %d of %s", server.port, called), false
		}
	}
	for device in contents.devices {
		if len(deviceNameProblem(device.name)) > 0 {
			return fmt.tprintf("the name %s of a computer", common.quoteName(device.name)), false
		}
	}
	return "", true
}

// A profile may have no name yet, and a server's own name is empty when it is the profile's.
@(private = "file")
keyBackupDisplayNameIsValid :: proc(name: string) -> bool {
	if len(name) == 0 {
		return true
	}
	// Not validateDisplayName: a profile may have a name from before #304, which its server
	// cleans at the next sign-in, and its backup must be written and read all the same.
	return(
		len(name) >= DISPLAY_NAME_MIN_BYTES &&
		len(name) <= DISPLAY_NAME_MAX_BYTES &&
		strings.trim_space(name) == name &&
		keyBackupTextIsPlain(name) \
	)
}

@(private = "file")
keyBackupTextIsPlain :: proc(text: string) -> bool {
	for character in transmute([]u8)text {
		if character < 0x20 || character == 0x7f {
			return false
		}
	}
	return true
}

// Appends contents' plaintext to data, whose allocator should wipe what it frees. A key store
// is written without its room chains, whatever contents holds, and without messages also without
// what it says of the cache files: that is true only next to them.
keyBackupEncodeContents :: proc(
	data: ^[dynamic]u8,
	contents: ^KeyBackupContents,
	hasMessages := false,
) -> KeyBackupError {
	if len(contents.servers) > KEY_BACKUP_SERVERS_MAX ||
	   len(contents.stores) > KEY_BACKUP_STORES_MAX ||
	   len(contents.olderKeys) > KEY_BACKUP_OLDER_KEYS_MAX ||
	   len(contents.deviceLists) > common.DEVICE_LISTS_NAMED_MAX ||
	   len(contents.devices) > common.DEVICES_EVER_MAX {
		return .TooLarge
	}
	if _, namesOK := keyBackupCheckNames(contents); !namesOK {
		return .BadNames
	}
	if !lockedAccountKeyIsValid(contents.lockedKey, contents.accountKey) {
		return .NoIdentity
	}
	append(data, ..contents.accountKey[:])
	append(data, ..contents.lockedKey[:])
	append(data, ..contents.encryptionPrivateKey[:])
	append(data, ..contents.kemSeed[:])
	putU64(data, contents.encryptionKeyCreatedAt)
	putU64(data, u64(contents.createdAt))
	putString16(data, contents.displayName) or_return
	putU32(data, u32(len(contents.servers)))
	for &server in contents.servers {
		putString16(data, server.name) or_return
		putString16(data, server.shortName) or_return
		putString16(data, server.host) or_return
		putU32(data, transmute(u32)server.port)
		putString16(data, server.displayName) or_return
		append(data, 1 if server.pinned else 0)
		if server.pinned {
			append(data, ..server.pinnedKey[:])
		}
	}
	putU32(data, u32(len(contents.stores)))
	for store in contents.stores {
		written := store
		written.roomChains = nil
		if !hasMessages {
			written.cacheFiles = nil
			written.names = nil
		}
		storeBytes, encoded := keyStoreEncode(written)
		if !encoded {
			return .OutOfMemory
		}
		defer common.wipeAndDeleteBytes(&storeBytes)
		append(data, ..written.serverPublicKey[:])
		putU32(data, u32(len(storeBytes)))
		append(data, ..storeBytes)
	}
	append(data, ..contents.device[:])
	putU32(data, u32(len(contents.olderKeys)))
	for &key in contents.olderKeys {
		append(data, ..key.privateKey[:])
		append(data, ..key.kemSeed[:])
		putU64(data, key.createdAt)
	}
	append(data, u8(len(contents.deviceLists)))
	for list in contents.deviceLists {
		putU16(data, u16(len(list)))
		append(data, ..list)
	}
	putU16(data, u16(len(contents.devices)))
	for &device in contents.devices {
		append(data, ..device.deviceKey[:])
		putString16(data, device.name) or_return
		putU64(data, device.lockedAt)
	}
	append(data, 1 if hasMessages else 0)
	return .None
}

// Reads the plaintext front to back; ok turns false at the first field that does not fit, and
// every later read then returns nothing.
@(private = "file")
KeyBackupReader :: struct {
	data: []u8,
	ok:   bool,
}

@(private = "file")
readBytes :: proc(reader: ^KeyBackupReader, count: int) -> []u8 {
	if !reader.ok || count < 0 || count > len(reader.data) {
		reader.ok = false
		return nil
	}
	taken := reader.data[:count]
	reader.data = reader.data[count:]
	return taken
}

@(private = "file")
readU16 :: proc(reader: ^KeyBackupReader) -> u16 {
	bytes := readBytes(reader, 2)
	return endian.unchecked_get_u16le(bytes) if reader.ok else 0
}

@(private = "file")
readU32 :: proc(reader: ^KeyBackupReader) -> u32 {
	bytes := readBytes(reader, 4)
	return endian.unchecked_get_u32le(bytes) if reader.ok else 0
}

@(private = "file")
readU64 :: proc(reader: ^KeyBackupReader) -> u64 {
	bytes := readBytes(reader, 8)
	return endian.unchecked_get_u64le(bytes) if reader.ok else 0
}

// An owned copy, "" when it does not fit, is too long, or is not UTF-8.
@(private = "file")
readString16 :: proc(reader: ^KeyBackupReader) -> string {
	length := int(readU16(reader))
	if length > KEY_BACKUP_STRING_MAX_BYTES {
		reader.ok = false
		return ""
	}
	value := string(readBytes(reader, length))
	if !reader.ok || !utf8.valid_string(value) {
		reader.ok = false
		return ""
	}
	return strings.clone(value)
}

// Parses an opened plaintext. Everything in it is checked again: the AEAD only says that
// somebody who knew the passphrase wrote it. Fills contents, or leaves it empty on an error.
keyBackupDecodeContents :: proc(
	plaintext: []u8,
	contents: ^KeyBackupContents,
	version: u32 = KEY_BACKUP_VERSION,
) -> KeyBackupError {
	err := keyBackupReadContents(plaintext, contents, version)
	if err != .None {
		KeyBackupContents_deinit(contents)
	}
	return err
}

@(private = "file")
keyBackupReadContents :: proc(
	plaintext: []u8,
	contents: ^KeyBackupContents,
	version: u32,
) -> KeyBackupError {
	reader := KeyBackupReader {
		data = plaintext,
		ok   = true,
	}
	if version >= 4 {
		copy(contents.accountKey[:], readBytes(&reader, size_of(contents.accountKey)))
		copy(contents.lockedKey[:], readBytes(&reader, size_of(contents.lockedKey)))
	} else {
		seed := readBytes(&reader, size_of(contents.identityPrivateKey))
		copy(contents.identityPrivateKey[:], seed)
	}
	copy(
		contents.encryptionPrivateKey[:],
		readBytes(&reader, size_of(contents.encryptionPrivateKey)),
	)
	copy(contents.kemSeed[:], readBytes(&reader, size_of(contents.kemSeed)))
	contents.encryptionKeyCreatedAt = readU64(&reader)
	contents.createdAt = i64(readU64(&reader))
	contents.displayName = readString16(&reader)

	serverCount := readU32(&reader)
	if !reader.ok || serverCount > KEY_BACKUP_SERVERS_MAX {
		return .BadContents
	}
	for _ in 0 ..< serverCount {
		// Appended before it is checked, so keyBackupDecodeContents frees what was read of it.
		append(&contents.servers, KeyBackupServer{})
		server := &contents.servers[len(contents.servers) - 1]
		server.name = readString16(&reader)
		server.shortName = readString16(&reader)
		server.host = readString16(&reader)
		server.port = transmute(i32)readU32(&reader)
		server.displayName = readString16(&reader)
		pinned := readBytes(&reader, 1)
		if !reader.ok || pinned[0] > 1 {
			return .BadContents
		}
		server.pinned = pinned[0] == 1
		if server.pinned {
			copy(server.pinnedKey[:], readBytes(&reader, size_of(server.pinnedKey)))
		}
	}

	storeCount := readU32(&reader)
	if !reader.ok || storeCount > KEY_BACKUP_STORES_MAX {
		return .BadContents
	}
	for _ in 0 ..< storeCount {
		serverKey: common.IdentityPublicKeyBytes
		copy(serverKey[:], readBytes(&reader, size_of(serverKey)))
		length := readU32(&reader)
		if length > KEY_BACKUP_BLOCK_MAX_BYTES {
			return .BadContents
		}
		storeBytes := readBytes(&reader, int(length))
		if !reader.ok {
			return .BadContents
		}
		for existing in contents.stores {
			if existing.serverPublicKey == serverKey {
				return .BadContents
			}
		}
		store := keyStoreParse(storeBytes, serverKey)
		KeyStore_dropRoomChains(&store)
		append(&contents.stores, store)
		if !store.writable {
			return .NewerKeyStore if store.newerFormat else .BadContents
		}
	}
	if version >= 3 {
		keyBackupReadDevices(&reader, contents, version) or_return
	}
	if version >= 2 {
		messages := readBytes(&reader, 1)
		if !reader.ok || messages[0] > 1 {
			return .BadContents
		}
		contents.messages.present = messages[0] == 1
	}
	if !contents.messages.present {
		// They are about files that stayed where they were (an early build let them through).
		for &store in contents.stores {
			clear(&store.cacheFiles)
		}
	}
	if !reader.ok || len(reader.data) > 0 {
		return .BadContents
	}
	_, namesOK := keyBackupCheckNames(contents)
	if !namesOK || !keyBackupKeysAreValid(contents, version) {
		return .BadContents
	}
	contents.namesDevice = version >= 3
	if !contents.namesDevice {
		contents.device = common.DevicePublicKeyBytes(contents.accountKey)
	}
	entries: [common.DEVICES_EVER_MAX]common.DeviceEntry
	for list in contents.deviceLists {
		if _, err := common.verifyDeviceList(list, contents.accountKey, entries[:]);
		   err != .None {
			return .BadContents
		}
	}
	return .None
}

@(private = "file")
keyBackupReadDevices :: proc(
	reader: ^KeyBackupReader,
	contents: ^KeyBackupContents,
	version: u32,
) -> KeyBackupError {
	copy(contents.device[:], readBytes(reader, size_of(contents.device)))
	keyCount := readU32(reader)
	if !reader.ok || keyCount > KEY_BACKUP_OLDER_KEYS_MAX || contents.device == {} {
		return .BadContents
	}
	// It never grows, so no copy of a key is left behind.
	contents.olderKeys = make([dynamic]KeyBackupOlderKey, 0, keyCount)
	for _ in 0 ..< keyCount {
		append(&contents.olderKeys, KeyBackupOlderKey{})
		key := &contents.olderKeys[len(contents.olderKeys) - 1]
		copy(key.privateKey[:], readBytes(reader, size_of(key.privateKey)))
		copy(key.kemSeed[:], readBytes(reader, size_of(key.kemSeed)))
		key.createdAt = readU64(reader)
		if !reader.ok ||
		   mem.check_zero(key.privateKey[:]) ||
		   mem.check_zero(key.kemSeed[:]) {
			return .BadContents
		}
	}
	listCount := readBytes(reader, 1)
	if !reader.ok || int(listCount[0]) > common.DEVICE_LISTS_NAMED_MAX {
		return .BadContents
	}
	for _ in 0 ..< listCount[0] {
		length := int(readU16(reader))
		append(&contents.deviceLists, slice.clone(readBytes(reader, length)))
	}
	deviceCount := readU16(reader)
	if !reader.ok || deviceCount > common.DEVICES_EVER_MAX {
		return .BadContents
	}
	for _ in 0 ..< deviceCount {
		append(&contents.devices, KeyBackupDevice{})
		device := &contents.devices[len(contents.devices) - 1]
		copy(device.deviceKey[:], readBytes(reader, size_of(device.deviceKey)))
		device.name = readString16(reader)
		if version >= 4 {
			device.lockedAt = readU64(reader)
		}
	}
	return reader.ok ? .None : .BadContents
}

// Whether the keys can be used: a public key derives from each, and the locked account key is one
// of this account. All-zero keys are what an encoder bug would write, so they are refused too.
// Fills in the account's public key in a file from before version 4.
@(private = "file")
keyBackupKeysAreValid :: proc(contents: ^KeyBackupContents, version: u32) -> bool {
	if mem.check_zero(contents.encryptionPrivateKey[:]) || mem.check_zero(contents.kemSeed[:]) {
		return false
	}
	if version >= 4 {
		return lockedAccountKeyIsValid(contents.lockedKey, contents.accountKey)
	}
	if mem.check_zero(contents.identityPrivateKey[:]) {
		return false
	}
	identityOK: bool
	contents.accountKey, identityOK = common.identityPublicKeyFromPrivateKey(
		contents.identityPrivateKey,
	)
	return identityOK
}
