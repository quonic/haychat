package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Taking a key backup from a profile and putting one into it, on disk (#84). The format is
// key_backup.odin's; key_backup_state.odin connects this to the running client.
//
// An import replaces config.json and the whole key store directory, and a crash or a full disk
// between the two must never leave new keys with old stores, or the other way round: the old
// account's pins would be taken for the restored one's, or a restored account would trust its
// contacts on first use. So the order is:
//
//   1. Write every restored key store into keys.import-<random> next to keys, all on the disk
//      before the next step (syncDirectory).
//   2. Write the new config.json, flushed, over the old one (writeFileAtomically). Its
//      restored_key_stores names the directory of step 1. This rename is the commit: before it
//      the profile is the old one, after it the restored one.
//   3. Once the commit is on the disk, rename keys to keys.old-<random> (the same random part)
//      and keys.import-<random> to keys. Once those are on the disk, delete keys.old-<random>.
//      The next save of config.json leaves restored_key_stores out.
//
// keyBackupFinishInstall does step 3, now and at every start (loadConfig). Only
// restored_key_stores decides what is finished: nothing but step 2 writes it, so nothing the
// user may do to the rest of config.json turns a committed import into an abandoned one. When the
// renames fail (a virus scanner holds a file open), the client uses the staging directory as its
// key store directory until a later start succeeds (keyStoreDirForProfile), so a restored account
// never runs with the old stores.
//
// Apart from an import that fails and takes back what it staged, only keyBackupDropLeftovers
// deletes key stores, and only with the profile lock held: a staging directory config.json does
// not name belongs to an import that never committed, or, without the lock, to one another client
// is making right now. It goes by names nobody but an import gives (keyBackupImportID). keys.old,
// or a keys.import-from-laptop, is somebody's own copy of their keys and is never touched.
//
// The message cache (#85) goes with the account it belongs to: when the backup is of another
// account, step 1 also makes cache.import-<random> (the same random part), with the backup's
// messages (keyBackupStageMessages, before the rest) or empty. Step 3 moves it to cache, and the
// old account's messages to cache.old-<random>, by the same rules. The same account keeps its
// cache; the backup's messages may be added to it afterwards (message_cache_import.odin).
//
// A new account on this computer (new_account.odin) is a restore of an empty one, and takes the
// same steps.

KEY_BACKUP_STAGING_PREFIX :: "keys.import-"
KEY_BACKUP_RETIRED_PREFIX :: "keys.old-"
// A restore waits that long for a file that another program has open. It is the window's thread.
KEY_BACKUP_FILE_WAIT :: 500 * time.Millisecond

// The directories of a profile that an import replaces as a whole.
KeyBackupPart :: enum u8 {
	KeyStores,
	MessageCache,
}

KeyBackupPartNames :: struct {
	directory:     string,
	stagingPrefix: string,
	retiredPrefix: string,
}

@(rodata)
KEY_BACKUP_PARTS := [KeyBackupPart]KeyBackupPartNames {
	.KeyStores    = {KEY_STORE_DIR_NAME, KEY_BACKUP_STAGING_PREFIX, KEY_BACKUP_RETIRED_PREFIX},
	.MessageCache = {MESSAGE_CACHE_DIR_NAME, "cache.import-", "cache.old-"},
}

joinPath :: proc(dir, name: string) -> string {
	when ODIN_OS == .Windows {
		return strings.concatenate({dir, "\\", name})
	} else {
		return strings.concatenate({dir, "/", name})
	}
}

// The account's locked key (account_file.odin) goes with the account too: step 1 writes it as
// account.import-<random>, and step 3 renames that to account.dat, over the old account's. Without
// one in the backup step 3 only deletes the old account's. Until then the profile uses it under the
// name it has (accountFilePath).
STAGED_ACCOUNT_PREFIX :: "account.import-"

// Where the locked account key of the import that config names is staged, or "" without an import.
// In the temporary allocator.
keyBackupStagedAccountPath :: proc(profileDir: string, config: Config) -> string {
	path := keyBackupImportPath(profileDir, config, STAGED_ACCOUNT_PREFIX)
	defer delete(path)
	return strings.clone(path, context.temp_allocator)
}

// Where the messages of the import importID (newRandomName) are staged. The caller frees it.
keyBackupStagedCachePath :: proc(profileDir, importID: string) -> string {
	name := strings.concatenate({KEY_BACKUP_PARTS[.MessageCache].stagingPrefix, importID})
	defer delete(name)
	return joinPath(profileDir, name)
}

// The random part (borrowed) of the name an import gave a directory: exactly prefix and what
// newRandomName makes. "" for any other name.
keyBackupImportID :: proc(name, prefix: string) -> string {
	id := strings.trim_prefix(name, prefix)
	return id if len(id) < len(name) && randomNameIsValid(id) else ""
}

// profileDir/<prefix><random part> of the import config names. "" without one. A name that is not
// a staging directory's was not written by an import and is not followed out of the profile. The
// caller frees it.
@(private = "file")
keyBackupImportPath :: proc(profileDir: string, config: Config, prefix: string) -> string {
	id := keyBackupImportID(config.restored_key_stores, KEY_BACKUP_STAGING_PREFIX)
	if len(id) == 0 {
		return ""
	}
	name := strings.concatenate({prefix, id})
	defer delete(name)
	return joinPath(profileDir, name)
}

// The staging directory config.json names: an import that is committed, and whose stores (or
// cache) may not be in their place yet. "" without one. The caller frees it.
@(private = "file")
committedStagingPath :: proc(
	profileDir: string,
	config: Config,
	part := KeyBackupPart.KeyStores,
) -> string {
	return keyBackupImportPath(profileDir, config, KEY_BACKUP_PARTS[part].stagingPrefix)
}

// Where the import config names moves the old account's key stores (or cache) before they are
// deleted. "" without an import. The caller frees it.
keyBackupRetiredPath :: proc(
	profileDir: string,
	config: Config,
	part := KeyBackupPart.KeyStores,
) -> string {
	return keyBackupImportPath(profileDir, config, KEY_BACKUP_PARTS[part].retiredPrefix)
}

@(private = "file")
partDirForProfile :: proc(profileDir: string, config: Config, part: KeyBackupPart) -> string {
	if len(profileDir) == 0 {
		return ""
	}
	if staging := committedStagingPath(profileDir, config, part); len(staging) > 0 {
		if os.exists(staging) {
			return staging
		}
		delete(staging)
	}
	return joinPath(profileDir, KEY_BACKUP_PARTS[part].directory)
}

// The key store directory of the profile in profileDir with config: keys, unless an import's
// stores could not be moved there yet. The caller frees it.
keyStoreDirForProfile :: proc(profileDir: string, config: Config) -> string {
	return partDirForProfile(profileDir, config, .KeyStores)
}

// The same for the message cache.
messageCacheDirForProfile :: proc(profileDir: string, config: Config) -> string {
	return partDirForProfile(profileDir, config, .MessageCache)
}

// ── Export ───────────────────────────────────────────────────────

// Fills contents with config's keys, names and servers, and with the key stores: loaded, the
// ones the client holds in memory (borrowed, and copied), and every other one in keyStoreDir,
// also of servers that are no longer in the list, so adding one again still finds its pins.
// Fails rather than leave out a store it cannot read, because the backup would then restore a
// server whose contacts are trusted on first use; failed (temp-allocated) names it, or says which
// name or address of which server is the reason for BadNames.
// contents must be empty, and is empty again on an error.
keyBackupCollect :: proc(
	contents: ^KeyBackupContents,
	config: Config,
	loaded: []^KeyStore,
	keyStoreDir: string,
) -> (
	err: KeyBackupError,
	failed: string,
) {
	err, failed = keyBackupCollectInto(contents, config, loaded, keyStoreDir)
	if err != .None {
		KeyBackupContents_deinit(contents)
		return
	}
	// Every store in the file has the words about lost computers, also one that they were not used
	// on yet, of a server that is no longer in the list. The file has them nowhere else.
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	lostDevices := Config_lostDevices(config)
	defer delete(lostDevices)
	for &store in contents.stores {
		KeyStore_takeBack(&store, &known, lostDevices[:], contents.createdAt)
	}
	return
}

@(private = "file")
keyBackupCollectInto :: proc(
	contents: ^KeyBackupContents,
	config: Config,
	loaded: []^KeyStore,
	keyStoreDir: string,
) -> (
	KeyBackupError,
	string,
) {
	keyPair, _, keysOK := Config_encryptionKey(config)
	defer common.EncryptionKeyPair_wipe(&keyPair)
	if !keysOK ||
	   !common.decodeHexIntoBuffer(config.public_key, contents.accountKey[:]) ||
	   !common.decodeHexIntoBuffer(config.encryption_kem_seed, contents.kemSeed[:]) {
		return .NoIdentity, ""
	}
	contents.lockedKey = config.lockedKey
	contents.encryptionPrivateKey = keyPair.privateKey
	contents.encryptionKeyCreatedAt = config.encryption_key_created_at
	contents.createdAt = time.time_to_unix(time.now())
	if !keyBackupCollectDevices(contents, config) {
		return .NoIdentity, ""
	}
	contents.displayName = strings.clone(strings.trim_space(config.display_name))
	if !keyBackupCollectServers(contents, config) {
		return .BadServerPin, ""
	}
	if problem, namesOK := keyBackupCheckNames(contents); !namesOK {
		return .BadNames, problem
	}

	for store, index in loaded {
		if !store.loaded || keyBackupStoreIsShared(loaded, index) {
			continue
		}
		if !store.writable {
			return .StoreUnreadable, fmt.tprint(store.path)
		}
		append(&contents.stores, KeyStore_cloneForBackup(store^))
	}
	if len(keyStoreDir) == 0 || !os.exists(keyStoreDir) {
		return .None, ""
	}
	entries, readErr := os.read_all_directory_by_path(keyStoreDir, context.allocator)
	if readErr != nil {
		return .StoreUnreadable, fmt.tprint(keyStoreDir)
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		fingerprint := strings.trim_suffix(entry.name, ".json")
		if len(fingerprint) == len(entry.name) || !keyStoreFingerprintIsValid(fingerprint) {
			continue // a leftover temporary file, or none of ours
		}
		path := keyStorePath(keyStoreDir, fingerprint)
		defer delete(path)
		if keyBackupHasStoreOf(contents, fingerprint) {
			continue // the copy in memory is at least as new
		}
		store, _ := keyStoreLoadForBackup(path, fingerprint)
		if !store.writable {
			KeyStore_deinit(&store)
			return .StoreUnreadable, fmt.tprint(path)
		}
		KeyStore_dropRoomChains(&store)
		append(&contents.stores, store)
	}
	return .None, ""
}

// config's servers, each with the key it is pinned to. False for one that is not a key.
keyBackupCollectServers :: proc(contents: ^KeyBackupContents, config: Config) -> bool {
	for server in config.servers {
		entry := KeyBackupServer {
			port = server.port,
		}
		if len(server.pinned_server_public_key) > 0 {
			entry.pinnedKey = common.identityPublicKeyFromHex(
				server.pinned_server_public_key,
			) or_return
			entry.pinned = true
		}
		entry.name = strings.clone(server.name)
		entry.shortName = strings.clone(server.short_name)
		entry.host = strings.clone(server.host)
		entry.displayName = strings.clone(server.display_name)
		append(&contents.servers, entry)
	}
	return true
}

@(private = "file")
keyBackupCollectDevices :: proc(contents: ^KeyBackupContents, config: Config) -> bool {
	contents.device = Config_deviceKey(config) or_return
	contents.namesDevice = true
	contents.olderKeys = make([dynamic]KeyBackupOlderKey, 0, len(config.older_encryption_keys))
	for key in config.older_encryption_keys {
		append(&contents.olderKeys, KeyBackupOlderKey{createdAt = key.created_at})
		older := &contents.olderKeys[len(contents.olderKeys) - 1]
		if !common.decodeHexIntoBuffer(key.private_key, older.privateKey[:]) ||
		   !common.decodeHexIntoBuffer(key.kem_seed, older.kemSeed[:]) {
			return false
		}
	}
	for list in Config_deviceListBytes(config) {
		append(&contents.deviceLists, slice.clone(list))
	}
	for device in config.own_devices {
		append(&contents.devices, KeyBackupDevice{})
		known := &contents.devices[len(contents.devices) - 1]
		if !common.decodeHexIntoBuffer(device.device_key, known.deviceKey[:]) {
			return false
		}
		// Given here or on another of the account's computers.
		known.name = strings.clone(Config_deviceName(config, known.deviceKey))
		known.lockedAt = Config_deviceLockedAt(config, known.deviceKey)
	}
	return true
}

// Whether another loaded store has the same server key, because the list has the same server
// under two addresses. Each writes the one file when it changes, so what the next start would
// load, and a backup and a restore take, is the file.
keyBackupStoreIsShared :: proc(loaded: []^KeyStore, index: int) -> bool {
	for other, otherIndex in loaded {
		if otherIndex != index &&
		   other.loaded &&
		   other.serverPublicKey == loaded[index].serverPublicKey {
			return true
		}
	}
	return false
}

@(private = "file")
keyBackupHasStoreOf :: proc(contents: ^KeyBackupContents, fingerprint: string) -> bool {
	for store in contents.stores {
		if serverFingerprintMatches(store.serverPublicKey, fingerprint) {
			return true
		}
	}
	return false
}

serverFingerprintMatches :: proc(key: common.IdentityPublicKeyBytes, fingerprint: string) -> bool {
	actual := common.fingerprintToHex(common.fingerprintIdentityPublicKey(key))
	defer delete(actual)
	return actual == fingerprint
}

// Loads a key store file by its name alone: the server's key is the one inside, which must have
// the fingerprint the file is named after. Without an error but with an empty store there is none
// that can be used. An error is for one that cannot be read, also after what startWaitBegin left
// to wait.
@(private = "file")
keyStoreLoadForBackup :: proc(
	path, fingerprint: string,
) -> (
	store: KeyStore,
	err: KeyBackupError,
) {
	data, state, _ := startFileRead(path)
	if state != .Read {
		return {}, keyBackupUnreadError(state)
	}
	defer common.wipeAndDeleteBytes(&data)
	key, keyOK := keyStoreFileServerKey(data)
	if !keyOK || !serverFingerprintMatches(key, fingerprint) {
		return {}, .None
	}
	return keyStoreParse(data, key), .None
}

@(private = "file")
keyBackupUnreadError :: proc(state: StartFileState) -> KeyBackupError {
	#partial switch state {
	case .InUse:
		return .ProfileFileInUse
	case .Failed:
		return .ProfileFileUnread
	}
	return .None
}

// An error while a file cannot be read that a restore of contents has to go on from: what this
// computer learned since the backup is in there (keyBackupKeepLearned), and its account's locked
// key can be newer. Waits only for a moment.
keyBackupCheckOwnFiles :: proc(
	contents: ^KeyBackupContents,
	config: Config,
	profileDir: string,
) -> KeyBackupError {
	if !keyBackupIsSameAccount(contents, config) {
		return .None
	}
	startWaitBegin(START_WAIT_MAX - KEY_BACKUP_FILE_WAIT)
	unread: ConfigError
	defer ConfigError_deinit(&unread)
	if config.lockedKey == {} {
		path := accountFilePath(profileDir, config)
		unread = startFileError(path, startFileLook(path))
	}
	if unread.kind == .None {
		unread = Config_unreadKeyStore(config, profileDir)
	}
	if unread.kind != .None {
		fmt.println("[Warning] Nothing was restored: this cannot be read now:", unread.path)
	}
	#partial switch unread.kind {
	case .FileInUse:
		return .ProfileFileInUse
	case .FileUnread:
		return .ProfileFileUnread
	}
	return .None
}

// Whether a backup may be written to path: anywhere but inside the profile directory, where a
// file dialog would happily let it replace config.json or a key store (and where it would be
// lost together with the profile).
keyBackupExportPathIsAllowed :: proc(path, profileDir: string) -> bool {
	if len(profileDir) == 0 {
		return true
	}
	// The directory, because on Linux only something that exists has an absolute path.
	separators := "/\\" when ODIN_OS == .Windows else "/"
	separator := strings.last_index_any(path, separators)
	directory := "." if separator < 0 else path[:separator + 1]
	target, targetErr := os.get_absolute_path(directory, context.temp_allocator)
	profile, profileErr := os.get_absolute_path(profileDir, context.temp_allocator)
	if targetErr != nil || profileErr != nil {
		return true // no such directory: writing there fails by itself
	}
	when ODIN_OS == .Windows {
		// NTFS and FAT ignore case.
		target = strings.to_lower(target, context.temp_allocator)
		profile = strings.to_lower(profile, context.temp_allocator)
	}
	if !strings.has_prefix(target, profile) {
		return true
	}
	rest := target[len(profile):]
	return len(rest) > 0 && rest[0] != '/' && rest[0] != '\\'
}

// Seals contents under passphrase, which is the account's (WrongPassphrase), and writes the file,
// 0600 where the file system knows modes, through a temporary file and a rename: a failure leaves
// an old backup at path as it was. With messages the message cache's files are in it too, and
// messages says how many. Slow (passphraseDeriveKey).
keyBackupWriteFile :: proc(
	contents: ^KeyBackupContents,
	passphrase: string,
	parameters: KeyBackupParameters,
	path: string,
	messages: ^KeyBackupMessageExport = nil,
	progress: ^KeyBackupProgress = nil,
) -> KeyBackupError {
	// A file that asks for two passphrases would be found out when it is needed.
	keyBackupCheckPassphrase(passphrase) or_return
	keyBackupOpenAccountKey(contents, passphrase) or_return
	header := keyBackupNewHeader(parameters) or_return
	messagesKey: KeyBackupMessagesKey
	defer crypto.zero_explicit(&messagesKey, size_of(messagesKey))
	hasMessages := false
	if messages != nil {
		MessageCacheWorker_sync(messages.worker)
		hasMessages = keyBackupHasCacheFiles(messages.worker.directory)
	}
	begin := keyBackupSeal(
		contents,
		passphrase,
		header,
		&messagesKey if hasMessages else nil,
	) or_return
	defer delete(begin)
	if os.is_directory(path) {
		return .WriteFailed
	}
	target, beginErr := AtomicFile_begin(path)
	keyBackupWriteError(beginErr) or_return
	err := keyBackupWriteError(AtomicFile_write(&target, begin))
	if err == .None && hasMessages {
		headerBytes: KeyBackupHeaderBytes
		copy(headerBytes[:], begin)
		err = keyBackupWriteMessages(messages, &target, messagesKey, headerBytes, progress)
	}
	if err != .None {
		AtomicFile_abort(&target)
		return err
	}
	keyBackupWriteError(AtomicFile_commit(&target, {.Flush, .Patient})) or_return
	// So that a USB stick pulled right after "Saved" has the file. It is written either way.
	separator := strings.last_index_any(path, "/\\" when ODIN_OS == .Windows else "/")
	directory := "." if separator < 0 else path[:separator + 1]
	if syncErr := syncDirectory(directory); syncErr != nil {
		fmt.println("[Warning] The key backup may not be on the disk yet:", syncErr)
		return .None
	}
	// Now that there is a whole one: what an export that was killed left here.
	removeOldTemporaryFiles(directory)
	return .None
}

// ── Import ───────────────────────────────────────────────────────

// Reads and opens the backup at path into contents, which must be empty (keyBackupOpen), except
// for its messages: contents.messages says where they are (keyBackupReadMessages). Nothing but
// the header is read before the sizes in it are checked. Slow (passphraseDeriveKey).
keyBackupReadFile :: proc(
	path, passphrase: string,
	contents: ^KeyBackupContents,
) -> KeyBackupError {
	info, statErr := os.stat(path, context.allocator)
	defer os.file_info_delete(info, context.allocator)
	// A pipe or a device has no size to check and may never end.
	if statErr != nil || info.type != .Regular {
		return .ReadFailed
	}
	file, openErr := os.open(path)
	if openErr != nil {
		return .ReadFailed
	}
	defer os.close(file)
	headerBytes: KeyBackupHeaderBytes
	headerLength, readErr := os.read_full(file, headerBytes[:])
	if readErr != nil && headerLength == 0 && info.size > 0 {
		return .ReadFailed
	}
	header := keyBackupReadHeader(headerBytes[:headerLength], info.size) or_return
	size := header.blockOffset + header.blockLength
	if header.blockLength == 0 {
		size = int(info.size)
	}
	data := make([]u8, size)
	defer delete(data)
	if count, _ := os.read_full_at(file, data, 0); count != size {
		return .ReadFailed
	}
	keyBackupOpen(data, passphrase, contents, info.size) or_return
	if contents.messages.present {
		contents.messages.path = strings.clone(path)
	}
	return .None
}

// The profile's config with contents' keys, names and servers. Everything else (voice, video,
// the link handler) is this computer's and stays; so do current's per-user volumes and screen
// sharing token on a server that contents pins to the same key.
//
// What this version does not know in the config (config_unknown.odin) may be a part of the account.
// So it stays, on the same terms, only when contents is of the account the profile has already. One
// account's keys never end up next to another's.
//
// It also becomes a device of its own (keyBackupMakeDevice), whose encryption key is newer than all
// that the backup and the profile know: the server and the contacts refuse older ones (design 3.4,
// no rollback). The caller frees next with Config_deinit.
//
// When the file or the profile has the account key locked, the profile is locked from the start:
// the key is used here to sign, and only the later one of the locked copies goes into it. A file
// from before the account had its passphrase does not bring the clear key back.
//
// An account that nobody has used yet (KeyBackupContents.isNew) has no other computers: its key is
// this one's own, as after HayChat's first start.
//
// importID is the random part of the import's directories, "" for a new one. devices is what the
// user said about the account's computers.
keyBackupMakeConfig :: proc(
	contents: ^KeyBackupContents,
	current: Config,
	importID := "",
	devices := KeyBackupDevices{},
) -> (
	next: Config,
	err: KeyBackupError,
) {
	publicKey := contents.accountKey
	signer, signerOK := common.identityPublicKeyFromPrivateKey(contents.identityPrivateKey)
	encryptionKeys := common.encryptionKeyPairFromPrivateKey(contents.encryptionPrivateKey)
	defer common.EncryptionKeyPair_wipe(&encryptionKeys)
	if !signerOK || signer != publicKey {
		return {}, .BadContents
	}
	random, randomOK := newRandomName()
	defer delete(random)
	if !randomOK {
		return {}, .NoRandomness
	}

	next = Config_clone(current)
	delete(next.restored_key_stores)
	next.restored_key_stores = strings.concatenate(
		{KEY_BACKUP_STAGING_PREFIX, random if len(importID) == 0 else importID},
	)
	common.wipeAndDeleteString(&next.private_key)
	common.wipeAndDeleteString(&next.encryption_private_key)
	common.wipeAndDeleteString(&next.encryption_kem_seed)
	delete(next.public_key)
	delete(next.encryption_public_key)
	delete(next.encryption_key_signature)
	next.private_key = common.encodeBytesToHex(contents.identityPrivateKey[:])
	next.public_key = common.identityPublicKeyToHex(publicKey)
	next.account_key_locked = false
	next.encryption_private_key = common.encodeBytesToHex(contents.encryptionPrivateKey[:])
	next.encryption_public_key = common.encodeBytesToHex(encryptionKeys.publicKey[:])
	next.encryption_kem_seed = common.encodeBytesToHex(contents.kemSeed[:])
	// Without a signature ensureEncryptionKey keeps both keys and signs a bundle newer than
	// encryption_key_created_at: over the same account's profile, newer than both of them.
	next.encryption_key_signature = ""
	next.encryption_key_created_at = contents.encryptionKeyCreatedAt
	currentKey, currentOK := common.identityPublicKeyFromHex(current.public_key)
	sameAccount := currentOK && currentKey == publicKey
	if sameAccount {
		next.encryption_key_created_at = max(
			contents.encryptionKeyCreatedAt,
			current.encryption_key_created_at,
		)
	} else {
		common.wipeAndDeleteString(&next.unknown)
		Config_deinitDevices(&next)
		next.passphrase_changed_at = 0
		next.passphrase_ask_after = 0
		next.passphrase_files_after = 0
		next.passphrase_seek_after = 0
		next.passphrase_try_after = 0
	}
	if Config_isNewLockedKey(next, contents.lockedKey) {
		Config_setLockedKey(&next, contents.lockedKey)
	}
	// The passphrase of the file's key was typed just now, so nobody is asked about it.
	Config_tidyOfferedKey(&next)
	if contents.lockedKey != {} {
		// Its passphrase has just been typed.
		next.passphrase_try_after = e2eeNowUnix() + ACCOUNT_PASSPHRASE_TRY_SECONDS
	}
	if next.encryption_key_created_at == max(u64) || !ensureEncryptionKey(&next) {
		Config_deinit(&next)
		return {}, .BadContents
	}
	if contents.isNew {
		if !Config_ensureDeviceList(&next, deviceNow()) {
			Config_deinit(&next)
			return {}, .BadContents
		}
	} else if deviceErr := keyBackupMakeDevice(contents, current, &next, sameAccount, devices);
	   deviceErr != .None {
		Config_deinit(&next)
		return {}, deviceErr
	}
	if next.lockedKey != {} && !Config_dropAccountKey(&next, deviceNow()) {
		Config_deinit(&next)
		return {}, .BadContents
	}

	if len(contents.displayName) > 0 {
		delete(next.display_name)
		next.display_name = strings.clone(contents.displayName)
	}

	for &server in next.servers {
		Server_deinit(&server)
	}
	clear(&next.servers)
	// IDs only live in this profile. New ones start above the old, so nothing a running client
	// still keeps by server ID can be taken for one of the restored servers.
	serverID := 0
	for server in current.servers {
		serverID = max(serverID, server.id)
	}
	for entry in contents.servers {
		entry := entry
		serverID += 1
		server := Server {
			id           = serverID,
			name         = strings.clone(entry.name),
			short_name   = strings.clone(entry.shortName),
			host         = strings.clone(entry.host),
			port         = entry.port,
			display_name = strings.clone(entry.displayName),
			own_devices_awaited = !contents.isNew,
		}
		if entry.pinned {
			keyHex := common.identityPublicKeyToHex(entry.pinnedKey)
			defer delete(keyHex)
			fingerprint := common.fingerprintToHex(
				common.fingerprintIdentityPublicKey(entry.pinnedKey),
			)
			defer delete(fingerprint)
			Server_setPins(&server, keyHex, fingerprint)
			for old in current.servers {
				if old.pinned_server_public_key != keyHex {
					continue
				}
				clear(&server.user_voice)
				append(&server.user_voice, ..old.user_voice[:])
				delete(server.video_screen_restore_token)
				server.video_screen_restore_token = strings.clone(old.video_screen_restore_token)
				if sameAccount {
					Server_copyPictures(&server, old)
					common.wipeAndDeleteString(&server.unknown)
					server.unknown = strings.clone(old.unknown)
				}
			}
		}
		append(&next.servers, server)
	}
	Config_validateServers(&next)
	return next, .None
}

// What the user said about the account's computers when they confirmed a restore.
KeyBackupDevices :: struct {
	// The computer that wrote the backup is not used any more. It is removed from the account once
	// what was sent to it is here (State_ownDevicesTick).
	writerIsGone: bool,
	// It was lost or stolen, so it is removed at once, in the list that adds this computer. since:
	// from when on somebody else may have had it (Unix seconds), 0 if nobody knows.
	writerIsLost: bool,
	since:        u64,
	// The account is on five computers, and this one takes the place of this one.
	removed:      Maybe(common.DevicePublicKeyBytes),
}

// The part of keyBackupMakeConfig that is about the account's computers (#86, docs/plan/
// 2026-12-24-multi-device.md 10.4). A restored profile is a new one: it gets a key of its own to
// sign with and a new encryption key, both of which no file has, and signs the account's list with
// itself on it. The encryption keys in the backup stay for opening what was sealed to the computer
// that wrote it, and those that this profile had stay when it is the same account.
@(private = "file")
keyBackupMakeDevice :: proc(
	contents: ^KeyBackupContents,
	current: Config,
	next: ^Config,
	sameAccount: bool,
	devices: KeyBackupDevices,
) -> KeyBackupError {
	for &key in contents.olderKeys {
		older := ConfigOlderKey {
			private_key = common.encodeBytesToHex(key.privateKey[:]),
			kem_seed    = common.encodeBytesToHex(key.kemSeed[:]),
			created_at  = key.createdAt,
		}
		defer ConfigOlderKey_deinit(&older)
		if !Config_keepOlderKey(next, older) {
			return .BadContents
		}
	}
	if sameAccount && len(current.encryption_private_key) > 0 {
		older := ConfigOlderKey {
			private_key = current.encryption_private_key,
			kem_seed    = current.encryption_kem_seed,
			created_at  = current.encryption_key_created_at,
		}
		if !Config_keepOlderKey(next, older) {
			return .BadContents
		}
	}
	now := deviceNow()
	knewSuccessor := len(next.account_key_successor) > 0
	if _, ok := Config_learnDeviceLists(next, contents.deviceLists[:], now, replacesKey = true);
	   !ok {
		return .BadContents
	}
	if !knewSuccessor && !keyBackupKnowsSuccessor(contents, next^) {
		// The file's newest lists may be from after somebody dated the account key's removal back.
		Config_forgetAccountKeySuccessor(next)
	}
	for device in contents.devices {
		index := Config_ownDeviceIndex(next^, device.deviceKey)
		// The file does not say when it was named. While the computer that wrote the backup is in
		// use, the name is its word (Config_namesCameFrom).
		if index >= 0 && len(next.own_devices[index].name) > 0 {
			continue
		}
		Config_knowDevice(next, device.deviceKey)
		if devices.writerIsGone || devices.writerIsLost {
			Config_nameDevice(next, device.deviceKey, device.name)
		} else {
			Config_learnDeviceName(next, device.deviceKey, contents.device, device.name, 0, 0)
		}
		if device.lockedAt > Config_deviceLockedAt(next^, device.deviceKey) {
			Config_lockedKeyDevice(next, device.deviceKey).confirmed_at = device.lockedAt
		}
	}
	// Which computers were lost, as every key store in the file says that has heard of it. Then the
	// names from the file that such a one had given go too.
	for store in contents.stores {
		for lost in store.lostDevices {
			Config_learnLostDevice(next, lost)
		}
	}
	Config_takeBackAllNames(next)
	// The computer that wrote the backup goes at once if it was lost, or if there is no room
	// without that. A server hands out what was sent to it after the removal as well.
	removed: [dynamic; 2]common.DevicePublicKeyBytes
	writer := Config_currentDevice(next^, contents.device)
	if deviceKey, ok := devices.removed.?; ok {
		append(&removed, deviceKey)
	} else if devices.writerIsLost || (devices.writerIsGone && Config_isFull(next^)) {
		append(&removed, writer)
	}
	#partial switch Config_becomeDevice(next, now, removed[:]) {
	case .None:
	case .TooManyActive:
		return .TooManyActive
	case .TooManyDevices:
		return .TooManyEver
	case:
		return .BadContents
	}
	Config_knowDevice(next, next.device.publicKey)
	if devices.writerIsLost &&
	   Config_callDeviceLost(next, writer, devices.since, ownNowMS()) != .None {
		return .BadContents
	}
	if devices.writerIsGone && !slice.contains(removed[:], writer) {
		Config_setDeviceGone(next, writer)
	}
	return .None
}

// Whether the user knows the device that goes on in the account key's place by the backup's lists.
// The computer that wrote it noted one that it had heard of in time as the user's own
// (Config_leaveAccountKey), or the user said that it is theirs.
@(private = "file")
keyBackupKnowsSuccessor :: proc(contents: ^KeyBackupContents, config: Config) -> bool {
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	for device in contents.devices {
		if device.deviceKey == known.successor {
			return true
		}
	}
	return false
}

// What an import does with the profile's message cache.
KeyBackupCacheChange :: enum u8 {
	Keep, // The same account's
	Empty, // Another account's: it goes, if there is one, and a new one begins
	// Another account's too, but the new one has the backup's messages (keyBackupStageMessages)
	Staged,
}

// Step 1: the restored key stores, in config's staging directory and on the disk, and the new
// message cache next to them when there is to be one. A failure leaves neither behind.
keyBackupStageStores :: proc(
	contents: ^KeyBackupContents,
	profileDir: string,
	config: Config,
	cacheChange := KeyBackupCacheChange.Keep,
) -> KeyBackupError {
	staging := committedStagingPath(profileDir, config)
	defer delete(staging)
	cache := committedStagingPath(profileDir, config, .MessageCache)
	defer delete(cache)
	if err := makeNewDirectory(staging); err != nil {
		fmt.println("[Error] Failed to create the restored key stores' directory:", err)
		if cacheChange == .Staged {
			os.remove_all(cache)
		}
		return .ProfileWriteFailed
	}
	replaces := cacheChange == .Empty && profileHasMessageCache(profileDir)
	if (replaces && makeNewDirectory(cache) != nil) ||
	   !stageStoresInto(contents, staging) ||
	   !keyBackupStageAccount(profileDir, config) ||
	   syncDirectory(profileDir) != nil {
		fmt.println("[Error] Failed to write the restored key stores")
		keyBackupTakeBackStaged(profileDir, config, cacheChange)
		return .ProfileWriteFailed
	}
	return .None
}

// Deletes what step 1 of an import that failed made, and only that: the names are new and random.
@(private = "file")
keyBackupTakeBackStaged :: proc(
	profileDir: string,
	config: Config,
	cacheChange: KeyBackupCacheChange,
) {
	staging := committedStagingPath(profileDir, config)
	defer delete(staging)
	os.remove_all(staging)
	os.remove(keyBackupStagedAccountPath(profileDir, config))
	if cacheChange != .Keep {
		cache := committedStagingPath(profileDir, config, .MessageCache)
		defer delete(cache)
		os.remove_all(cache)
	}
}

// What the restored key stores say of cache files, made true of the ones the profile will have:
// the backup's, those of them that arrived, or this computer's own, which stay. In the last case
// the account is the same, and this computer's own stores also know what happened since the backup
// (keyBackupKeepLearned). If another program has one of those open nobody knows what would be
// lost. It ends then before it has changed anything, contents included: the user may try again.
@(private = "file")
keyBackupSettleCacheFiles :: proc(
	contents: ^KeyBackupContents,
	profileDir: string,
	current, next: Config,
	cacheChange: KeyBackupCacheChange,
) -> KeyBackupError {
	staged := committedStagingPath(profileDir, next, .MessageCache)
	defer delete(staged)
	keys := keyStoreDirForProfile(profileDir, current)
	defer delete(keys)
	accountKey, _ := common.identityPublicKeyFromHex(next.public_key)
	olds := make([]KeyStore, len(contents.stores))
	defer {
		for &old in olds {
			KeyStore_deinit(&old)
		}
		delete(olds)
	}
	if cacheChange == .Keep {
		startWaitBegin(START_WAIT_MAX - KEY_BACKUP_FILE_WAIT)
		for store, index in contents.stores {
			fingerprint := common.fingerprintToHex(
				common.fingerprintIdentityPublicKey(store.serverPublicKey),
			)
			defer delete(fingerprint)
			path := keyStorePath(keys, fingerprint)
			defer delete(path)
			err: KeyBackupError
			olds[index], err = keyStoreLoadForBackup(path, fingerprint)
			if err != .None {
				fmt.println("[Warning] Nothing was restored: this cannot be read now:", path)
				return err
			}
		}
	}
	for &store, index in contents.stores {
		keyBackupDatePins(&store, accountKey, contents.createdAt)
		// The config has these words by now (keyBackupMakeDevice), and they are used on the store
		// again when it is read: another file may have brought back what they took away.
		clear(&store.lostDevices)
		if contents.namesDevice {
			KeyStore_marksCameFrom(&store, contents.device, contents.createdAt)
		}
		fingerprint := common.fingerprintToHex(
			common.fingerprintIdentityPublicKey(store.serverPublicKey),
		)
		defer delete(fingerprint)
		// How far the messages are fetched is never the backup's to say: a cursor that is ahead of
		// the messages here would leave a hole. A file that comes with the backup has its own
		// cursor in it, behind what it covers.
		KeyStore_forgetSync(&store)
		switch cacheChange {
		case .Empty:
			clear(&store.cacheFiles)
			KeyStore_dropNames(&store)
		case .Staged:
			directory := joinPath(staged, fingerprint)
			defer delete(directory)
			for index := len(store.cacheFiles) - 1; index >= 0; index -= 1 {
				name := messageCacheFileName(
					store.cacheFiles[index].kind,
					store.cacheFiles[index].id,
				)
				defer delete(name)
				path := joinPath(directory, name)
				defer delete(path)
				if !os.exists(path) {
					ordered_remove(&store.cacheFiles, index)
				}
			}
			KeyStore_dropUnusedNames(&store)
		case .Keep:
			clear(&store.cacheFiles)
			old := &olds[index]
			append(&store.cacheFiles, ..old.cacheFiles[:])
			for entry in old.names {
				KeyStore_setName(&store, entry.kind, entry.id, entry.name)
			}
			keyBackupKeepLearned(&store, old, contents.createdAt)
		}
	}
	return .None
}

// A contact may have removed a device since the backup was made, at madeAt, and a dishonest server
// can hide that from this computer. So the pins say how old they are, until something that the
// contact signed later comes (State_contactHeard). A pin that was as old when the backup was made
// stays that old. This account's own pin says nothing: its lists go to the servers from here.
@(private = "file")
keyBackupDatePins :: proc(
	store: ^KeyStore,
	accountKey: common.IdentityPublicKeyBytes,
	madeAt: i64,
) {
	for &pin in store.pins {
		if pin.known.accountKey != accountKey && pin.restoredFrom == 0 {
			pin.restoredFrom = madeAt
		}
	}
}

// Keeps in a restored store of the same account what this computer's own store, which it replaces,
// has learned since the backup, made at madeAt, and must not forget (#86, #367). Otherwise the
// server could go back with the restore, and nobody would notice: serve an old member list of a
// room, a contact's encryption key from before a change, or a message without encryption in an
// encrypted conversation. A backup can also come from another computer with the account and know
// more than this one, so of both the later counts:
//
// - The sign-in number. The server confirmed the later one to this very computer. With the backup's
//   this profile would take itself for a copy at every sign-in from now on.
// - The contacts (keyBackupKeepPins).
// - The heads of the rooms' member logs (keyBackupLaterHead).
// - The direct conversations that are encrypted: the ones of both.
// - What a lost computer had said and this one took back, and the answers about what it did in
//   rooms (KeyStore_takeLost).
// - How far this computer has fetched its messages, which stay where they are. This is not the
//   higher of two: the backup's says nothing about the files here (KeyStore_forgetSync).
//
// signedInName goes with the backup's display names, so that a restore is no change of the name by
// the user.
@(private = "file")
keyBackupKeepLearned :: proc(restored, own: ^KeyStore, madeAt: i64) {
	restored.signInNumber = max(restored.signInNumber, own.signInNumber)
	keyBackupKeepPins(restored, own, madeAt)
	ownRooms: for room in own.rooms {
		for &known in restored.rooms {
			if known.roomID == room.roomID {
				known.head = keyBackupLaterHead(known.head, room.head)
				continue ownRooms
			}
		}
		append(&restored.rooms, room)
	}
	for conversation in own.directConversations {
		if conversation.encrypted {
			KeyStore_markConversationEncrypted(restored, conversation.peer_user_id)
		}
	}
	KeyStore_takeLost(restored, own^)
	restored.sync, own.sync = own.sync, restored.sync
}

// Whom this computer has pinned stays pinned as here, and of the others the backup's pins count.
//
// So a contact's account key is the one that the user met or accepted here last, and a restore
// answers no question about a changed one. A question that is open here is about a key that the pin
// does not have, and one that was answered only where the backup comes from is asked here as well.
//
// With the same account key the pin also learns what the backup knows of the contact's devices, and
// keeps the mark "verified" that the backup has, as the word of the computer that wrote it. But a
// pin from after the backup may come from a
// change: the contact had another key meanwhile and is back at this one. That takes the mark away,
// like any change (State_e2eeTrustNewKey), so the backup does not bring it back.
@(private = "file")
keyBackupKeepPins :: proc(restored, own: ^KeyStore, madeAt: i64) {
	kept := make([dynamic]KeyPin, 0, len(own.pins) + len(restored.pins))
	for pin in own.pins {
		pin := KeyPin_clone(pin)
		if other := KeyStore_pinOfAccount(restored, pin.known.accountKey); other != nil {
			KeyPin_catchUp(&pin, other^)
			if other.userID == pin.userID && pin.firstSeen < madeAt {
				pin.verified ||= other.verified
				KeyPin_takeSources(&pin, other^)
			}
		}
		append(&kept, pin)
	}
	for &pin in restored.pins {
		if KeyStore_pinIndex(own^, pin.userID) >= 0 {
			KeyPin_deinit(&pin)
			continue
		}
		// The same account under another ID: the server's database was made anew in between.
		if other := KeyStore_pinOfAccount(own, pin.known.accountKey); other != nil {
			KeyPin_catchUp(&pin, other^)
			KeyPin_takeSources(&pin, other^)
		}
		append(&kept, pin)
	}
	delete(restored.pins)
	restored.pins = kept
}

// What is known of a room's member log when two stores of this account have verified it: the head
// of the later version.
//
// Two heads of one version with different hashes are of two logs, so the server has shown this
// account two member lists: a fork. Neither is the right one, and with either the server could go
// on with it. So the room gets a head that no log has, one without a hash, and is refused from then
// on (State_roomLogReplayCollected), also after the next restore. Of two versions nobody can tell
// here whether the later log goes on from the earlier head: only the log itself says that.
@(private = "file")
keyBackupLaterHead :: proc(a, b: common.RoomLogHead) -> common.RoomLogHead {
	later := b.version > a.version ? b : a
	forked := a.version == b.version && a.hash != b.hash
	if forked || a.hash == {} || b.hash == {} {
		later.hash = {}
	}
	return later
}

@(private = "file")
stageStoresInto :: proc(contents: ^KeyBackupContents, staging: string) -> bool {
	for store in contents.stores {
		fingerprint := common.fingerprintToHex(
			common.fingerprintIdentityPublicKey(store.serverPublicKey),
		)
		defer delete(fingerprint)
		path := keyStorePath(staging, fingerprint)
		defer delete(path)
		data, encoded := keyStoreEncode(store)
		defer common.wipeAndDeleteBytes(&data)
		if !encoded || writeFileAtomically(path, data, {.Flush}) != nil {
			return false
		}
	}
	return syncDirectory(staging) == nil
}

@(private = "file")
keyBackupStageAccount :: proc(profileDir: string, config: Config) -> bool {
	data := accountFileEncode(config)
	if data == nil {
		return true
	}
	staged := keyBackupStagedAccountPath(profileDir, config)
	return writeFileAtomically(staged, data, {.Flush}) == nil
}

// Step 3 for account.dat.
@(private = "file")
keyBackupFinishAccount :: proc(profileDir: string, config: Config) -> bool {
	staged := keyBackupStagedAccountPath(profileDir, config)
	if len(staged) == 0 {
		return true
	}
	target := accountFileJoin(profileDir, ACCOUNT_FILE_NAME)
	hasStaged := os.exists(staged)
	if !hasStaged && accountFileCheck(profileDir, config) != .OtherAccount {
		return true
	}
	// The old account's may go only once the config that replaces it is on the disk.
	err := syncDirectory(profileDir)
	if err == nil {
		err = fileWriteStep(.Rename, target)
	}
	if err == nil {
		err = replaceFile(staged, target, .Short) if hasStaged else os.remove(target)
	}
	if err != nil {
		fmt.println("[Warning] The restored account.dat could not be moved in yet:", err)
	}
	return err == nil
}

// Puts contents into the profile in profileDir, whose config is current (steps 1 to 3 above).
// locked is whether this process holds the profile's lock; without it the old key stores are
// moved away but not deleted. importID, unless it is "", names a message cache that is staged
// already (keyBackupStagedCachePath), which takes the place of the profile's. devices is what the
// user said about the account's computers. On success next is
// the profile's new config, which the caller frees; on an error the profile on disk is the old
// one, next is empty, and a staged cache is gone.
keyBackupInstall :: proc(
	contents: ^KeyBackupContents,
	current: Config,
	profileDir: string,
	locked: bool,
	importID := "",
	devices := KeyBackupDevices{},
) -> (
	next: Config,
	err: KeyBackupError,
) {
	made: Config
	defer if err != .None {
		Config_deinit(&made)
		if len(importID) > 0 {
			cache := keyBackupStagedCachePath(profileDir, importID)
			defer delete(cache)
			os.remove_all(cache)
		}
	}
	// Messages an earlier import left in its staging directory must not go with that name.
	if !keyBackupFinishPart(profileDir, current, .MessageCache) {
		return {}, .ProfileWriteFailed
	}
	made = keyBackupMakeConfig(contents, current, importID, devices) or_return
	cacheChange := KeyBackupCacheChange.Empty
	if len(importID) > 0 {
		cacheChange = .Staged
	} else if keyBackupIsSameAccount(contents, current) {
		cacheChange = .Keep
	}
	keyBackupSettleCacheFiles(contents, profileDir, current, made, cacheChange) or_return
	keyBackupStageStores(contents, profileDir, made, cacheChange) or_return
	configPath := joinPath(profileDir, "config.json")
	defer delete(configPath)
	if !writeConfigFile(configPath, made, {.Flush}) {
		keyBackupTakeBackStaged(profileDir, made, cacheChange)
		return {}, .ProfileWriteFailed
	}
	// config.json keeps a restored_key_stores without a directory until its next save, which
	// says the same as none.
	keyBackupFinishInstall(profileDir, &made)
	if locked {
		keyBackupDropLeftovers(profileDir, made)
	}
	return made, .None
}

profileHasMessageCache :: proc(profileDir: string) -> bool {
	if len(profileDir) == 0 {
		return false
	}
	path := joinPath(profileDir, MESSAGE_CACHE_DIR_NAME)
	defer delete(path)
	return os.exists(path)
}

// Step 3 (see the top of this file) without the deleting: brings in the stores of the import
// config names, and then takes the name out of config. Returns whether it did, so config.json
// has to be saved.
keyBackupFinishInstall :: proc(profileDir: string, config: ^Config) -> (changed: bool) {
	if len(profileDir) == 0 || len(config.restored_key_stores) == 0 {
		return false
	}
	for part in KeyBackupPart {
		if !keyBackupFinishPart(profileDir, config^, part) {
			return false
		}
	}
	if !keyBackupFinishAccount(profileDir, config^) {
		return false
	}
	delete(config.restored_key_stores)
	config.restored_key_stores = ""
	return true
}

// Moves the part's staging directory of the import config names into its place, when it is still
// there. False when that did not work.
@(private = "file")
keyBackupFinishPart :: proc(profileDir: string, config: Config, part: KeyBackupPart) -> bool {
	staging := committedStagingPath(profileDir, config, part)
	defer delete(staging)
	if len(staging) == 0 || !os.exists(staging) {
		return true
	}
	target := joinPath(profileDir, KEY_BACKUP_PARTS[part].directory)
	defer delete(target)
	retired := keyBackupRetiredPath(profileDir, config, part)
	defer delete(retired)
	if !keyBackupSwapDirectories(profileDir, staging, target, retired) {
		return false
	}
	if part == .KeyStores {
		fmt.println("[Info] Moved the restored key stores into the profile")
	}
	return true
}

// Renames target (keys or cache) to retired and staging to target. After a failure staging, when
// it is still there, goes on being the profile's directory (partDirForProfile).
@(private = "file")
keyBackupSwapDirectories :: proc(profileDir, staging, target, retired: string) -> bool {
	// The old stores may go only once the config that replaces their account is on the disk.
	if err := syncDirectory(profileDir); err != nil {
		fmt.println("[Warning] The restored key stores were not moved in yet:", err)
		return false
	}
	if os.exists(target) {
		// Fails when retired already holds stores, which this must not delete.
		if err := os.rename(target, retired); err != nil {
			fmt.println("[Warning] The old account's files could not be moved away yet:", err)
			return false
		}
	}
	err := fileWriteStep(.Rename, target)
	if err == nil {
		err = os.rename(staging, target)
	}
	if err != nil {
		fmt.println("[Warning] The restored key stores could not be moved in yet:", err)
		// Where the file system has no locks, another client may have finished this import in
		// between; what was moved away just now are the restored stores then.
		if !os.exists(target) {
			os.rename(retired, target)
		}
		return false
	}
	return true
}

// Deletes what imports left in the profile: the old stores they moved away, and the staging
// directories config does not name, whose import never wrote its config.json. Only while the
// profile lock is held, and only directories an import named (see the top of this file).
keyBackupDropLeftovers :: proc(profileDir: string, config: Config) {
	entries, readErr := os.read_all_directory_by_path(profileDir, context.allocator)
	if readErr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	importID := keyBackupImportID(config.restored_key_stores, KEY_BACKUP_STAGING_PREFIX)
	synced := false
	for entry in entries {
		isLeftover := false
		for names in KEY_BACKUP_PARTS {
			staged := keyBackupImportID(entry.name, names.stagingPrefix)
			retired := keyBackupImportID(entry.name, names.retiredPrefix)
			// Old stores only go when there are others in keys, which are the config's own by
			// now. Without any, these are the last ones the profile has, whosever they are.
			target := joinPath(profileDir, names.directory)
			defer delete(target)
			isLeftover ||= len(staged) > 0 && staged != importID
			isLeftover ||= len(retired) > 0 && os.exists(target)
		}
		account := keyBackupImportID(entry.name, STAGED_ACCOUNT_PREFIX)
		isAccount := entry.type == .Regular && len(account) > 0 && account != importID
		if !isAccount && (entry.type != .Directory || !isLeftover) {
			continue
		}
		err: os.Error
		if !synced {
			// What made them superfluous, the commit or the move, is on the disk first.
			err = syncDirectory(profileDir)
			synced = err == nil
		}
		if err == nil {
			path := joinPath(profileDir, entry.name)
			defer delete(path)
			err = os.remove_all(path)
		}
		if err != nil {
			fmt.println("[Warning] An import's leftovers could not be deleted yet:", err)
		}
	}
}

// Whether the profile has been someone: a server knows its identity, or it holds key stores.
// Importing then loses that account, so it takes a second confirmation. A profile that only
// went through the first start has fresh keys nobody has seen.
keyBackupProfileIsUsed :: proc(config: Config, keyStoreDir: string) -> bool {
	for server in config.servers {
		if len(server.pinned_server_public_key) > 0 {
			return true
		}
	}
	if len(keyStoreDir) == 0 {
		return false
	}
	entries, readErr := os.read_all_directory_by_path(keyStoreDir, context.allocator)
	if readErr != nil {
		return false
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		if strings.has_suffix(entry.name, ".json") {
			return true
		}
	}
	return false
}

// How many key stores in keyStoreDir belong to none of the servers in listed (fingerprints):
// servers that were removed from the list. The account on them still exists.
keyBackupUnlistedStores :: proc(keyStoreDir: string, listed: []string) -> (count: int) {
	if len(keyStoreDir) == 0 {
		return 0
	}
	entries, readErr := os.read_all_directory_by_path(keyStoreDir, context.allocator)
	if readErr != nil {
		return 0
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		fingerprint := strings.trim_suffix(entry.name, ".json")
		if len(fingerprint) != len(entry.name) &&
		   keyStoreFingerprintIsValid(fingerprint) &&
		   !slice.contains(listed, fingerprint) {
			count += 1
		}
	}
	return
}

// Whether contents is of the account that the profile with config has already.
keyBackupIsSameAccount :: proc(contents: ^KeyBackupContents, config: Config) -> bool {
	identity, ok := common.identityPublicKeyFromHex(config.public_key)
	return ok && identity == keyBackupIdentity(contents)
}

// The backup's identity public key.
keyBackupIdentity :: proc(contents: ^KeyBackupContents) -> common.IdentityPublicKeyBytes {
	return contents.accountKey
}
