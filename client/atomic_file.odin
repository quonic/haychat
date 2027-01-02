package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

// How config.json, the key stores and key backups are written: to a temporary file next to the
// target, renamed over it. A reader sees the old file or the new one, never a part, and a write
// that fails leaves the old one.
//
// The temporary file holds what the target will, private keys included, so it must be a new
// file that only the user can read. It is created exclusively (O_EXCL, which does not follow a
// link either) under a random name: somebody who can write to the directory, a shared one or a
// USB stick, cannot plant a link under a name they know and have the file it points to
// overwritten, or hand over a file of theirs to be filled. Two clients that write the same
// target never share a temporary file, and one a crash left behind is in nobody's way.
// removeLeftoverTemporaryFiles deletes those from the profile at the next start, and
// removeOldTemporaryFiles those a killed export left in another folder.

TEMPORARY_FILE_PREFIX :: "haychat-"
TEMPORARY_FILE_SUFFIX :: ".tmp"

// The random part of the names HayChat gives to what it deletes again by itself: temporary
// files, and a key import's directories (key_backup_profile.odin). It is long and strict so that
// a name somebody chose, for a copy of theirs, is never taken for one of these.
@(private = "file")
RANDOM_NAME_BYTES :: 16

// 32 lowercase hex characters. The caller frees them.
newRandomName :: proc() -> (name: string, ok: bool) {
	random: [RANDOM_NAME_BYTES]u8
	if !common.generateRandomBytes(random[:]) {
		return "", false
	}
	return common.encodeBytesToHex(random[:]), true
}

randomNameIsValid :: proc(name: string) -> bool {
	if len(name) != 2 * RANDOM_NAME_BYTES {
		return false
	}
	for character in transmute([]u8)name {
		switch character {
		case '0' ..= '9', 'a' ..= 'f':
		case:
			return false
		}
	}
	return true
}

FileWriteOption :: enum {
	// Flush the file to the disk before it replaces the old one, so that not even a power cut
	// leaves a new name with old or no contents. The rename itself is on the disk only after
	// syncDirectory.
	Flush,
	// Wait longer for somebody who has the old file open (replace_file.odin): not on the window's
	// thread, but for a restore that the user has just started (State_keyBackupSaveStores). That
	// ends at the first file that it cannot write, so it waits in vain only once.
	Patient,
	// Nothing in the log when somebody has the old file open: the last try of the same write has
	// said it.
	Quiet,
}
FileWriteOptions :: bit_set[FileWriteOption]

// The steps of a write, for the tests' hook.
FileWriteStep :: enum u8 {
	Create,
	Write,
	Mode,
	Flush,
	Rename,
	SyncDirectory,
	Delete, // delete_profile.odin
}

// Called on this thread at each step with the target's path (for SyncDirectory the directory's).
// True makes the step fail, as a full disk or a crash would. Only test builds ask it
// (fileWriteStep).
@(thread_local)
fileWriteTestHook: proc(step: FileWriteStep, path: string) -> bool

// What a step came to: result, unless it is fine and a test makes the step fail. Create, Rename
// and SyncDirectory ask before they do anything, because failing leaves nothing done there. The
// others hand in the result itself, so that a test sees when it is not looked at.
fileWriteStep :: proc(step: FileWriteStep, path: string, result: os.Error = nil) -> os.Error {
	if result != nil {
		return result
	}
	when ODIN_TEST {
		if fileWriteTestHook != nil && fileWriteTestHook(step, path) {
			return .Unsupported
		}
	}
	return nil
}

// Writes data to path (see the top of this file), mode 0600. A failed write leaves path as it
// was and no temporary file.
writeFileAtomically :: proc(
	path: string,
	data: []u8,
	options := FileWriteOptions{},
) -> os.Error {
	target := AtomicFile_begin(path) or_return
	if err := AtomicFile_write(&target, data); err != nil {
		AtomicFile_abort(&target)
		return err
	}
	return AtomicFile_commit(&target, options)
}

// The same for a file that is too large to have in memory: begin, any number of writes, and then
// commit, or abort when something went wrong.
AtomicFile :: struct {
	path:     string, // Borrowed
	tempPath: string, // Owned
	file:     ^os.File,
}

AtomicFile_begin :: proc(path: string) -> (target: AtomicFile, err: os.Error) {
	fileWriteStep(.Create, path) or_return
	target.path = path
	target.file, target.tempPath = createTemporaryFile(path) or_return
	// Before the data: the file is created 0600, but this also says so when the file system
	// refuses. FAT and exFAT have no modes and accept any; a USB stick works.
	modeErr := os.fchange_mode(target.file, os.perm(0o600))
	if err = fileWriteStep(.Mode, path, modeErr); err != nil {
		AtomicFile_abort(&target)
	}
	return
}

AtomicFile_write :: proc(target: ^AtomicFile, data: []u8) -> os.Error {
	_, err := os.write(target.file, data)
	return fileWriteStep(.Write, target.path, err)
}

// Puts what was written in path's place, or leaves path as it was and deletes what was written.
AtomicFile_commit :: proc(target: ^AtomicFile, options := FileWriteOptions{}) -> (err: os.Error) {
	if .Flush in options {
		err = fileWriteStep(.Flush, target.path, os.sync(target.file))
	}
	// Closed before the rename: Windows does not move an open file.
	if closeErr := os.close(target.file); err == nil {
		err = closeErr
	}
	target.file = nil
	if err == nil {
		err = fileWriteStep(.Rename, target.path)
	}
	if err == nil {
		patience := ReplaceFilePatience.Long if .Patient in options else .Short
		err = replaceFile(target.tempPath, target.path, patience, isQuiet = .Quiet in options)
	}
	if err != nil {
		os.remove(target.tempPath)
	}
	delete(target.tempPath)
	target^ = {}
	return
}

// Deletes what was written; path stays as it was.
AtomicFile_abort :: proc(target: ^AtomicFile) {
	if target.file != nil {
		os.close(target.file)
		os.remove(target.tempPath)
	}
	delete(target.tempPath)
	target^ = {}
}

// Whether a write failed because the disk is full, which only the user can do something about.
fileErrorIsDiskFull :: proc(err: os.Error) -> bool {
	DISK_FULL :: os.Platform_Error(112 when ODIN_OS == .Windows else 28)
	return err == DISK_FULL
}

// Creates a file that is new for certain: an existing one, a link included, is .Exist.
createNewFile :: proc(path: string) -> (file: ^os.File, err: os.Error) {
	return os.open(path, {.Write, .Create, .Excl}, os.perm(0o600))
}

// Creates and opens a new file in path's directory. The caller frees tempPath.
createTemporaryFile :: proc(path: string) -> (file: ^os.File, tempPath: string, err: os.Error) {
	// Not path with a suffix: that could be longer than a name may be.
	directory := path[:strings.last_index_any(path, PATH_SEPARATORS) + 1]
	for _ in 0 ..< 4 {
		random, randomOK := newRandomName()
		if !randomOK {
			return nil, "", .Unsupported
		}
		defer delete(random)
		tempPath = strings.concatenate(
			{directory, TEMPORARY_FILE_PREFIX, random, TEMPORARY_FILE_SUFFIX},
		)
		file, err = createNewFile(tempPath)
		if err == nil {
			return
		}
		delete(tempPath)
		tempPath = ""
		if err != .Exist {
			return
		}
	}
	return
}

@(private = "file")
PATH_SEPARATORS :: "/\\" when ODIN_OS == .Windows else "/"

// Whether name is one createTemporaryFile makes.
@(private = "file")
temporaryFileNameIsOurs :: proc(name: string) -> bool {
	stem := strings.trim_suffix(name, TEMPORARY_FILE_SUFFIX)
	random := strings.trim_prefix(stem, TEMPORARY_FILE_PREFIX)
	return len(random) < len(stem) && len(stem) < len(name) && randomNameIsValid(random)
}

// Whether name is what the clients before createTemporaryFile left in a profile: the target's
// name with .tmp.
@(private = "file")
oldTemporaryFileNameIsOurs :: proc(name: string) -> bool {
	store := strings.trim_suffix(name, ".json" + TEMPORARY_FILE_SUFFIX)
	return len(store) < len(name) && (store == "config" || keyStoreFingerprintIsValid(store))
}

// Deletes the temporary files that writes in directory left when the client was killed in the
// middle: they may hold private keys. Only for a directory this process alone writes to, with
// the profile lock held, since another client's file may be about to be renamed.
removeLeftoverTemporaryFiles :: proc(directory: string) {
	removeTemporaryFiles(directory, proc(entry: os.File_Info) -> bool {
		return leftoverNameIsOurs(entry.name)
	})
}

// Whether name is one that a write in the profile can have left.
leftoverNameIsOurs :: proc(name: string) -> bool {
	return temporaryFileNameIsOurs(name) || oldTemporaryFileNameIsOurs(name)
}

// How old a temporary file must be before it counts as abandoned where others may be writing.
// More than a write takes, and than a FAT file system's local time can be off.
TEMPORARY_FILE_ABANDONED_AGE :: 24 * time.Hour

// Deletes the temporary files a killed write left in a folder that is not HayChat's own, by the
// strict name and only once they are old: another HayChat may be writing one there now.
removeOldTemporaryFiles :: proc(directory: string) {
	removeTemporaryFiles(directory, proc(entry: os.File_Info) -> bool {
		age := time.since(entry.modification_time)
		return temporaryFileNameIsOurs(entry.name) && age > TEMPORARY_FILE_ABANDONED_AGE
	})
}

@(private = "file")
removeTemporaryFiles :: proc(directory: string, isLeftover: proc(entry: os.File_Info) -> bool) {
	entries, readErr := os.read_all_directory_by_path(directory, context.allocator)
	if readErr != nil {
		return
	}
	defer os.file_info_slice_delete(entries, context.allocator)
	for entry in entries {
		if entry.type == .Directory || !isLeftover(entry) {
			continue
		}
		path := strings.concatenate({directory, PATH_SEPARATORS[:1], entry.name})
		defer delete(path)
		if err := os.remove(path); err != nil {
			fmt.println("[Warning] A leftover temporary file could not be deleted:", err)
		}
	}
}

// Flushes a directory to the disk: what was renamed, created and deleted in it is then there
// after a power cut, and before anything done later. Windows has no such call. NTFS logs these
// changes in the order they are made, so a later one is never on the disk without an earlier,
// which is what the callers need. A file system that cannot do it (some network and FUSE ones
// say so) is left to its own order as well.
syncDirectory :: proc(path: string) -> os.Error {
	fileWriteStep(.SyncDirectory, path) or_return
	when ODIN_OS == .Windows {
		return nil
	} else {
		EINVAL :: os.Platform_Error(22)
		EOPNOTSUPP :: os.Platform_Error(95)
		directory := os.open(path) or_return
		defer os.close(directory)
		err := os.sync(directory)
		return nil if err == EINVAL || err == EOPNOTSUPP else err
	}
}
