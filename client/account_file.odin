package client

import "../common"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// account.dat, next to config.json: the account key, locked with the passphrase (#86 MD6,
// account_lock.odin), and the account's signed device lists as config.json had them at the last
// change. There is none before the account has a passphrase.
//
// It is a file of its own because the locked key is the only thing that can bring the account back
// once no computer has the key in the clear. A HayChat from before config.json had a version drops
// the entries it does not know when it saves. This file it does not even see. config.json is still
// what counts for the lists: they change together with this computer's keys (config_devices.odin).
// The copy here is for a config.json that is older than this file, because somebody put a backup of
// it back: a removal that it does not know is learned again (accountFileLoad).
//
// Integers are little-endian, offsets in bytes:
//
//     0   8  magic "HCACCDAT"
//     8   4  version (1)
//    12  32  the account's public key
//    44 176  the locked account key
//   220   1  number of device lists, then for each:
//              2 length (u16), that many bytes of a list (common/device_list.odin)
//
// Everything in it is signed by the account key, so a changed byte is seen. Nothing in it is secret
// except what the passphrase locks. It is written 0600 all the same: whoever has it can try
// passphrases.

ACCOUNT_FILE_NAME :: "account.dat"
@(private = "file")
ACCOUNT_FILE_MAGIC :: "HCACCDAT"
@(private = "file")
ACCOUNT_FILE_VERSION :: 1
@(private = "file")
ACCOUNT_FILE_LISTS_OFFSET :: 220
@(private = "file")
ACCOUNT_FILE_MAX_BYTES ::
	ACCOUNT_FILE_LISTS_OFFSET + 1 + 255 * (2 + common.DEVICE_LIST_MAX_BYTES)

// One of another account, or one that cannot be read, is moved out of the way and not replaced.
ACCOUNT_FILE_KEPT_PREFIX :: "account.dat.kept-"

// An opened account.dat. Everything borrowed from the bytes that were read.
@(private = "file")
AccountFile :: struct {
	accountKey: common.IdentityPublicKeyBytes,
	lockedKey:  LockedAccountKey,
	lists:      [dynamic][]u8, // temporary
}

AccountFileState :: enum u8 {
	None,
	Loaded,
	OtherAccount,
	Damaged, // It was read, and is cut off, changed or of a newer HayChat
	InUse, // It is there, and another program has it open. Nothing may take its place
	Unread, // It is there, and cannot be read for another reason. The same
}

@(private = "file")
accountFileParse :: proc(data: []u8) -> (file: AccountFile, ok: bool) {
	if len(data) <= ACCOUNT_FILE_LISTS_OFFSET ||
	   string(data[:8]) != ACCOUNT_FILE_MAGIC ||
	   endian.unchecked_get_u32le(data[8:]) != ACCOUNT_FILE_VERSION {
		return {}, false
	}
	copy(file.accountKey[:], data[12:44])
	copy(file.lockedKey[:], data[44:ACCOUNT_FILE_LISTS_OFFSET])
	file.lists = make([dynamic][]u8, context.temp_allocator)
	rest := data[ACCOUNT_FILE_LISTS_OFFSET + 1:]
	for _ in 0 ..< data[ACCOUNT_FILE_LISTS_OFFSET] {
		if len(rest) < 2 {
			return {}, false
		}
		length := int(endian.unchecked_get_u16le(rest))
		rest = rest[2:]
		if length > len(rest) {
			return {}, false
		}
		append(&file.lists, rest[:length])
		rest = rest[length:]
	}
	return file, len(rest) == 0 && lockedAccountKeyIsValid(file.lockedKey, file.accountKey)
}

// account.dat's bytes for config, in the temporary allocator. nil when there is no locked key.
accountFileEncode :: proc(config: Config) -> []u8 {
	accountKey, ok := common.identityPublicKeyFromHex(config.public_key)
	if !ok || config.lockedKey == {} {
		return nil
	}
	lockedKey := config.lockedKey
	data := make([dynamic]u8, ACCOUNT_FILE_LISTS_OFFSET, context.temp_allocator)
	copy(data[:], ACCOUNT_FILE_MAGIC)
	endian.unchecked_put_u32le(data[8:], ACCOUNT_FILE_VERSION)
	copy(data[12:], accountKey[:])
	copy(data[44:], lockedKey[:])
	lists := Config_deviceListBytes(config)
	count := min(len(lists), 255)
	append(&data, u8(count))
	for list in lists[:count] {
		length: [2]u8
		endian.unchecked_put_u16le(length[:], u16(len(list)))
		append(&data, ..length[:])
		append(&data, ..list)
	}
	return data[:]
}

// profileDir/account.dat. While a key import is not finished (key_backup_profile.odin) the file it
// brought is still under another name, and that one counts. In the temporary allocator.
accountFilePath :: proc(profileDir: string, config: Config) -> string {
	if staged := keyBackupStagedAccountPath(profileDir, config); len(staged) > 0 {
		if os.exists(staged) {
			return staged
		}
	}
	return accountFileJoin(profileDir, ACCOUNT_FILE_NAME)
}

accountFileJoin :: proc(profileDir, file: string) -> string {
	separator := "\\" when ODIN_OS == .Windows else "/"
	return strings.concatenate({profileDir, separator, file}, context.temp_allocator)
}

// The file at path, if its state is .Loaded or .OtherAccount. cause is for .InUse and .Unread.
// Everything in the file is in the temporary allocator.
@(private = "file")
accountFileOpen :: proc(
	path: string,
	config: Config,
	isStart := false,
) -> (
	file: AccountFile,
	data: []u8,
	state: AccountFileState,
	cause: os.Error,
) {
	info, statErr := os.stat(path, context.temp_allocator)
	// .Undetermined is what Windows says of one that may not be read.
	if statErr == nil && info.type != .Regular && info.type != .Undetermined {
		return {}, nil, .Unread, info.type == .Directory ? .Is_Dir : .Invalid_File
	}
	if statErr == nil && info.size > ACCOUNT_FILE_MAX_BYTES {
		return {}, nil, .Damaged, nil
	}
	read: StartFileState
	data, read, cause = startFileRead(path, context.temp_allocator, waits = isStart)
	switch read {
	case .Read:
	case .Missing:
		return {}, nil, .None, nil
	case .InUse:
		return {}, nil, .InUse, cause
	case .Failed:
		return {}, nil, .Unread, cause
	}
	ok: bool
	if file, ok = accountFileParse(data); !ok {
		return {}, data, .Damaged, nil
	}
	accountKey, _ := common.identityPublicKeyFromHex(config.public_key)
	return file, data, file.accountKey == accountKey ? .Loaded : .OtherAccount, nil
}

// Whose account.dat is in the profile. For the messages of a profile that cannot use it.
accountFileCheck :: proc(profileDir: string, config: Config) -> AccountFileState {
	_, _, state, _ := accountFileOpen(accountFilePath(profileDir, config), config)
	return state
}

// Whether account.dat has just what the config has, read from the disk.
accountFileIsCurrent :: proc(profileDir: string, config: Config) -> bool {
	expected := accountFileEncode(config)
	_, data, _, _ := accountFileOpen(accountFilePath(profileDir, config), config)
	return expected != nil && slice.equal(expected, data)
}

// Fills config.lockedKey from account.dat, and takes in lists that config.json does not have, as
// from anywhere else: a removal among them brings a new encryption key. changed is whether
// config.json has to be saved for that. A file that cannot be used stays as it is. isStart: waits
// for one that cannot be read now (start_files.odin). With .InUse or .Unread the client must not
// start, and cause says why.
accountFileLoad :: proc(
	profileDir: string,
	config: ^Config,
	now: u64,
	isStart := false,
) -> (
	state: AccountFileState,
	changed: bool,
	cause: os.Error,
) {
	path := accountFilePath(profileDir, config^)
	file: AccountFile
	file, _, state, cause = accountFileOpen(path, config^, isStart)
	#partial switch state {
	case .InUse, .Unread:
		return
	case .Loaded:
		config.lockedKey = file.lockedKey
		if !Config_hasDeviceLists(config^, file.lists[:]) {
			next := Config_clone(config^)
			defer Config_deinit(&next)
			if learned, ok := Config_learnDeviceLists(&next, file.lists[:], now);
			   ok && learned.changed {
				Config_takeBackAllNames(&next)
				Config_swapDevices(config, &next)
				changed = true
			}
		}
	case .Damaged:
		fmt.println("[Warning] This file cannot be used, and is kept as it is:", path)
	case .OtherAccount:
		fmt.println("[Warning] This file has the locked key of another account:", path)
	}
	if state != .Loaded && Config_isLocked(config^) {
		fmt.println(
			"[Warning] The account's locked key is not on this computer. Computers can be added and",
			"removed only on another one, or after restoring a key backup here",
		)
	}
	return
}

// Writes account.dat with what config has: to a new file, which is read back before it takes the
// old one's place. So an old copy of the locked key is gone as soon as there is a new one, and
// never before. One of another account, or one that is damaged, gets another name instead. One that
// cannot be read may be fine, so it stays, and nothing is written.
accountFileSave :: proc(profileDir: string, config: Config) -> bool {
	data := accountFileEncode(config)
	if data == nil || len(profileDir) == 0 {
		return false
	}
	path := accountFilePath(profileDir, config)
	#partial switch accountFileCheck(profileDir, config) {
	case .InUse, .Unread:
		fmt.println("[Error] The account's locked key was not written: cannot read", path)
		return false
	case .OtherAccount, .Damaged:
		if !accountFileKeep(profileDir, path) {
			return false
		}
	}
	target, beginErr := AtomicFile_begin(path)
	if beginErr != nil {
		fmt.println("[Error] The account's locked key could not be written:", beginErr)
		return false
	}
	err := AtomicFile_write(&target, data)
	if err == nil {
		written: []u8
		written, err = os.read_entire_file_from_path(target.tempPath, context.temp_allocator)
		if err == nil && !slice.equal(written, data) {
			err = .Unsupported
		}
	}
	if err != nil {
		AtomicFile_abort(&target)
	} else {
		err = AtomicFile_commit(&target, {.Flush})
	}
	if err != nil {
		fmt.println("[Error] The account's locked key could not be written:", err)
		return false
	}
	return true
}

@(private = "file")
accountFileKeep :: proc(profileDir, path: string) -> bool {
	random, ok := newRandomName()
	defer delete(random)
	if !ok {
		return false
	}
	keptName := strings.concatenate({ACCOUNT_FILE_KEPT_PREFIX, random}, context.temp_allocator)
	kept := accountFileJoin(profileDir, keptName)
	if err := os.rename(path, kept); err != nil {
		fmt.println("[Error] A file that is not this account's is in the way:", err)
		return false
	}
	fmt.println("[Warning] account.dat was not of this account, and is now", kept)
	return true
}
