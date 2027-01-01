package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:time"

// Deletes everything that HayChat keeps on this computer (#86 MD6, docs/plan/
// 2026-12-24-multi-device.md, 12.2): what the user asks for on a computer that was removed from
// the account (delete_everything.odin). Here are only the files.
//
// A deletion that is cut off, by a crash or a power cut, must not leave a profile that a later
// start takes for a new one, with a new account beside the old messages. So first of all a mark is
// written to the disk (PROFILE_DELETE_MARK_NAME), and it goes last. loadConfig, which every start
// goes through, finishes what a mark says and loads nothing. The mark names the account. A HayChat
// from before the mark takes what is left for no profile and makes a new account there, and that
// one is not deleted (profileDeleteFinish).
//
// Nothing outside the profile is ever touched, and nothing in a directory without the mark. Each
// step goes from a directory that is open to a name in it (delete_files_linux.odin,
// delete_files_windows.odin) and follows no link: a link is deleted itself, and what it leads to is
// left and named. Only the names that HayChat gives are deleted, in keys and cache as well, where a
// user may have put a key backup. What somebody else made is left and named too. Windows finds a
// file whatever the case of the letters in its name, so a CONFIG.JSON is HayChat's config there and
// goes (NAMES_IGNORE_CASE).
//
// The keys go first. Without storage.key nobody can read the messages that are still there, and
// without config.json and account.dat nobody has the account's key. The key stores are not
// encrypted: until they are gone, whoever has the disk sees in them whom the user knows.
// Nothing is written over before it is deleted: an SSD, and many file systems, put the new bytes
// somewhere else, so that HayChat could not promise what it seems to do.

// How Windows compares the names of files.
@(private = "file")
NAMES_IGNORE_CASE :: ODIN_OS == .Windows

PROFILE_DELETE_MARK_NAME :: "delete-everything"
// What it begins with, so that no other file with this name has a profile deleted.
PROFILE_DELETE_MARK_TEXT ::
	"HayChat was asked to delete everything that it has in this folder. It goes on with that " +
	"when it is started.\n"
// Then comes the account that is deleted: this, the fingerprint of its key in hex, a line break.
@(private = "file")
PROFILE_DELETE_MARK_ACCOUNT :: "Account: "
// Nothing that HayChat wrote is longer.
@(private = "file")
PROFILE_DELETE_MARK_SIZE_MAX :: 1024

// The order in which they go.
@(private = "file")
ProfileFileKind :: enum u8 {
	StorageKey,
	Account,
	Temporary,
	KeyStores,
	Messages,
	Last, // the lock, and then the mark
	NotOurs,
}

ProfileRestKind :: enum u8 {
	NotDeleted, // cause says why. HayChat goes on with it at the next start
	NotOurs, // HayChat did not make it
	Linked, // path was a link, which is gone, to target, which is not
	EmptyDirectory, // Somebody has it open, say
}

// The cause for a file that came into a folder after its files were deleted.
@(private = "file")
PROFILE_DELETE_CAME_LATE :: os.General_Error.Exist

// Something that a deletion left behind.
ProfileRest :: struct {
	kind:   ProfileRestKind,
	path:   string, // Owned
	target: string, // Owned
	cause:  os.Error,
}

ProfileDeletion :: struct {
	// Those that are .NotDeleted come first, and the others make room for them.
	rest:        [dynamic]ProfileRest,
	// Those that rest has no room for (PROFILE_REST_MAX): .NotDeleted, and of the other kinds.
	moreFailed:  int,
	moreOthers:  int,
	failed:      bool, // Something is .NotDeleted
	waited:      time.Duration,
	ignoresCase: bool, // of the names in the profile
}

PROFILE_REST_MAX :: 20
// Windows does not delete a file that somebody has open, and a virus scanner often has one for a
// moment. How long one deletion waits for that in all.
@(private = "file")
PROFILE_DELETE_WAIT_MAX :: 3 * time.Second
@(private = "file")
PROFILE_DELETE_WAIT_STEP :: 50 * time.Millisecond

// Why a file cannot be read that says what may be deleted: the mark, or config.json.
DeleteReadProblem :: enum u8 {
	None,
	InUse, // another program has it open
	NotAllowed, // HayChat may not read it
	Other,
}

// In tests: why path cannot be read now, or .None. On Linux no program keeps others from reading a
// file, and whoever runs the tests may be allowed to read everything. Only test builds ask it
// (profileDeleteReadAgain).
@(thread_local)
deleteReadTestHook: proc(path: string) -> (problem: DeleteReadProblem, again: bool)

// In tests: why nobody can see whether the mark is at path, or, when path is the profile, what is
// in it; nil when the system is to say it. Only Windows hides a single file. Only test builds ask
// it (profileDeleteMark, profileListsMark).
@(thread_local)
deleteLookTestHook: proc(path: string) -> os.Error

ProfileDeletion_deinit :: proc(deletion: ^ProfileDeletion) {
	for rest in deletion.rest {
		ProfileRest_deinit(rest)
	}
	delete(deletion.rest)
	deletion^ = {}
}

@(private = "file")
ProfileRest_deinit :: proc(rest: ProfileRest) {
	delete(rest.path)
	delete(rest.target)
}

// name as it is compared with those that HayChat gives, which are all in small letters. Only their
// kind of letters is changed: what else is the same to a file system is not known here, and a name
// that HayChat would not find is not its own. Temporary, or name itself.
@(private = "file")
profileNameToCompare :: proc(name: string, ignoresCase: bool) -> string {
	if !ignoresCase {
		return name
	}
	small := make([]u8, len(name), context.temp_allocator)
	for character, index in transmute([]u8)name {
		small[index] = character
		if character >= 'A' && character <= 'Z' {
			small[index] += 'a' - 'A'
		}
	}
	return string(small)
}

// Of a name in the profile's own directory.
@(private = "file")
profileFileKind :: proc(givenName: string, ignoresCase: bool) -> ProfileFileKind {
	name := profileNameToCompare(givenName, ignoresCase)
	switch name {
	case STORAGE_KEY_FILE_NAME:
		return .StorageKey
	case "config.json", ACCOUNT_FILE_NAME:
		return .Account
	case LINK_HANDOFF_FILE, LINK_INSTANCE_FILE:
		return .Temporary
	case PROFILE_DELETE_MARK_NAME, PROFILE_LOCK_FILE_NAME:
		return .Last
	}
	isOurs :: proc(name, prefix: string) -> bool {
		return len(keyBackupImportID(name, prefix)) > 0
	}
	switch {
	case isOurs(name, STORAGE_KEY_FILE_NAME + STORAGE_KEY_DAMAGED_SUFFIX):
		return .StorageKey
	case isOurs(name, ACCOUNT_FILE_KEPT_PREFIX), isOurs(name, STAGED_ACCOUNT_PREFIX):
		return .Account
	case leftoverNameIsOurs(name), windowRaiseNameIsOurs(name):
		return .Temporary
	}
	for names, part in KEY_BACKUP_PARTS {
		if name == names.directory ||
		   isOurs(name, names.stagingPrefix) ||
		   isOurs(name, names.retiredPrefix) {
			return part == .KeyStores ? .KeyStores : .Messages
		}
	}
	return .NotOurs
}

// Whether HayChat gives this name to something in one of its directories: at depth 1 right in it,
// and at depth 2 in a directory in that. Nothing goes deeper.
@(private = "file")
profileInsideIsOurs :: proc(
	kind: ProfileFileKind,
	givenName: string,
	depth: int,
	ignoresCase: bool,
) -> bool {
	name := profileNameToCompare(givenName, ignoresCase)
	switch {
	case kind == .KeyStores && depth == 1:
		fingerprint := strings.trim_suffix(name, ".json")
		isStore := len(fingerprint) < len(name) && keyStoreFingerprintIsValid(fingerprint)
		return isStore || name == OWN_MESSAGES_FILE_NAME || leftoverNameIsOurs(name)
	case kind == .Messages && depth == 1:
		return keyStoreFingerprintIsValid(name)
	case kind == .Messages && depth == 2:
		_, _, _, isCache := messageCacheParseFileName(name)
		return isCache || leftoverNameIsOurs(name)
	}
	return false
}

// The fingerprint of an account's key in hex, as the mark has it; "" when publicKey is none.
// Temporary.
@(private = "file")
profileDeleteAccount :: proc(publicKey: string) -> string {
	key, ok := common.identityPublicKeyFromHex(publicKey)
	if !ok {
		return ""
	}
	context.allocator = context.temp_allocator
	return common.fingerprintToHex(common.fingerprintIdentityPublicKey(key))
}

// Writes the mark, for the account with publicKey (config.public_key). Only when it is on the disk
// may anything be deleted: after an error nothing is, and the profile is as it was.
profileDeleteBegin :: proc(profileDir, publicKey: string) -> os.Error {
	path := joinPath(profileDir, PROFILE_DELETE_MARK_NAME)
	defer delete(path)
	text := PROFILE_DELETE_MARK_TEXT
	if fingerprint := profileDeleteAccount(publicKey); len(fingerprint) > 0 {
		text = fmt.tprintf("%s%s%s\n", text, PROFILE_DELETE_MARK_ACCOUNT, fingerprint)
	}
	writeFileAtomically(path, transmute([]u8)text, {.Flush}) or_return
	if err := syncDirectory(profileDir); err != nil {
		os.remove(path)
		return err
	}
	return nil
}

// Whether a deletion of this profile was begun and has not come to its end. Also true when nobody
// can tell.
profileDeleteIsBegun :: proc(profileDir: string) -> bool {
	waited: time.Duration
	_, isBegun, refusal := profileDeleteMark(profileDir, &waited)
	defer ConfigError_deinit(&refusal)
	return isBegun || refusal.kind != .None
}

// The same, with the account that the mark names as profileDeleteAccount gives it. "" when it names
// none that can be read. Temporary.
//
// Only a mark that is not there says that there was no deletion. With a refusal nobody can tell,
// and the client must not start: there is a mark that cannot be read, or it cannot be seen whether
// there is one. When config.json cannot be read either, as in a folder that may not be entered, the
// refusal is the one that every start there comes to, at once.
@(private = "file")
profileDeleteMark :: proc(
	profileDir: string,
	waited: ^time.Duration,
) -> (
	account: string,
	isBegun: bool,
	refusal: ConfigError,
) {
	path := joinPath(profileDir, PROFILE_DELETE_MARK_NAME)
	defer delete(path)
	text: []u8
	for again := true; again; {
		info, err := os.lstat(path, context.temp_allocator)
		when ODIN_TEST {
			if deleteLookTestHook != nil {
				if hidden := deleteLookTestHook(path); hidden != nil {
					err = hidden
				}
			}
		}
		// What core:os says on Windows of a file whose attributes may not be read either.
		if err == nil && info.type == .Undetermined {
			err = .Permission_Denied
		}
		if err == nil {
			if info.type != .Regular || info.size > PROFILE_DELETE_MARK_SIZE_MAX {
				return
			}
			text, err = os.read_entire_file(path, context.temp_allocator)
		} else if err != .Not_Exist {
			if refusal = profileConfigReadError(profileDir); refusal.kind != .None {
				return
			}
			// Windows says nothing about a file that may not be read, but its folder names it.
			if isListed, listErr := profileListsMark(profileDir); listErr == nil && !isListed {
				return
			}
		}
		if err == .Not_Exist {
			return
		}
		again, refusal = profileDeleteReadAgain(path, err, waited)
	}
	if refusal.kind != .None || !strings.has_prefix(string(text), PROFILE_DELETE_MARK_TEXT) {
		return
	}
	line := string(text)[len(PROFILE_DELETE_MARK_TEXT):]
	if strings.has_prefix(line, PROFILE_DELETE_MARK_ACCOUNT) {
		account = strings.trim_suffix(line[len(PROFILE_DELETE_MARK_ACCOUNT):], "\n")
	}
	return account, true, {}
}

// Whether the folder has something with the mark's name in it.
@(private = "file")
profileListsMark :: proc(profileDir: string) -> (isListed: bool, err: os.Error) {
	when ODIN_TEST {
		if deleteLookTestHook != nil {
			deleteLookTestHook(profileDir) or_return
		}
	}
	directory := deleteDirectoryOpen(profileDir) or_return
	defer deleteDirectoryClose(&directory)
	names, readErr := deleteDirectoryNames(&directory)
	defer profileDeleteNames(&names)
	for name in names {
		isListed ||= profileNameToCompare(name, NAMES_IGNORE_CASE) == PROFILE_DELETE_MARK_NAME
	}
	return isListed, isListed ? nil : readErr
}

// What a start says when it cannot read config.json, or .None when it can, or when there is none.
@(private = "file")
profileConfigReadError :: proc(profileDir: string) -> ConfigError {
	path := joinPath(profileDir, "config.json")
	defer delete(path)
	config, _, err := readConfigFile(path)
	Config_deinit(&config)
	if err.kind != .ReadFailed {
		ConfigError_deinit(&err)
	}
	return err
}

// After a read of path that came to err, nil when it went well. A virus scanner often has a file
// open for a moment, and Windows then gives it to nobody else: this waits for that and says to try
// again, as long as a deletion waits in all. A refusal says why the file cannot be read, and that
// is no reason to take it for something that it is not.
@(private = "file")
profileDeleteReadAgain :: proc(
	path: string,
	err: os.Error,
	waited: ^time.Duration,
) -> (
	again: bool,
	refusal: ConfigError,
) {
	problem: DeleteReadProblem
	passes: bool
	if err != nil {
		problem, passes = deleteReadProblem(path, err)
	}
	when ODIN_TEST {
		if deleteReadTestHook != nil {
			problem, passes = deleteReadTestHook(path)
		}
	}
	if problem == .None {
		return false, {}
	}
	if passes && waited^ < PROFILE_DELETE_WAIT_MAX {
		time.sleep(PROFILE_DELETE_WAIT_STEP)
		waited^ += PROFILE_DELETE_WAIT_STEP
		return true, {}
	}
	refusal = {
		kind  = problem == .InUse ? .DeletionInUse : .DeletionUnread,
		path  = strings.clone(path),
		cause = problem == .NotAllowed ? .Permission_Denied : err,
	}
	return false, refusal
}

// Deletes what HayChat has in profileDir, as far as it can, and says what is left. Nothing in it
// may be open. When everything is gone the lock, the mark and the directory go too, and this
// process's lock on the profile is released: HayChat can then be started here like for the first
// time. Without the mark it deletes nothing (profileDeleteBegin).
//
// May take seconds, so it is not for the window's thread. It can be called again. ignoresCase is
// for tests of what Windows does. waited is what of PROFILE_DELETE_WAIT_MAX is used up already.
profileDelete :: proc(
	profileDir: string,
	ignoresCase := NAMES_IGNORE_CASE,
	waited: time.Duration = 0,
) -> (
	deletion: ProfileDeletion,
) {
	deletion.ignoresCase = ignoresCase
	deletion.waited = waited
	directory, openErr := deleteDirectoryOpen(profileDir)
	if openErr != nil {
		if openErr != .Not_Exist {
			ProfileDeletion_add(&deletion, .NotDeleted, profileDir, cause = openErr)
		}
		return
	}
	defer deleteDirectoryClose(&directory)
	names, readErr := deleteDirectoryNames(&directory)
	defer profileDeleteNames(&names)
	if readErr != nil {
		ProfileDeletion_add(&deletion, .NotDeleted, profileDir, cause = readErr)
		return
	}
	slice.sort(names[:])
	// In the directory that is open now, whatever led to it when the mark was written.
	hasMark := false
	for name in names {
		hasMark ||= profileNameToCompare(name, ignoresCase) == PROFILE_DELETE_MARK_NAME
	}
	if !hasMark {
		for name in names {
			if kind := profileFileKind(name, ignoresCase); kind != .NotOurs && kind != .Last {
				path := joinPath(profileDir, name)
				defer delete(path)
				ProfileDeletion_add(&deletion, .NotDeleted, path)
			}
		}
		return
	}
	for kind in ProfileFileKind.StorageKey ..= ProfileFileKind.Messages {
		for name in names {
			if profileFileKind(name, ignoresCase) == kind {
				path := joinPath(profileDir, name)
				defer delete(path)
				_ = ProfileDeletion_tree(&deletion, &directory, name, path, kind, 0)
			}
		}
		// So that a power cut does not bring the keys back while the rest goes.
		if err := syncDirectory(profileDir); err != nil {
			fmt.println("[Warning] The profile's folder could not be written to the disk:", err)
		}
	}
	for name in names {
		if profileFileKind(name, ignoresCase) == .NotOurs {
			path := joinPath(profileDir, name)
			defer delete(path)
			ProfileDeletion_add(&deletion, .NotOurs, path)
		}
	}
	if deletion.failed {
		return
	}
	for last in ([]string{PROFILE_LOCK_FILE_NAME, PROFILE_DELETE_MARK_NAME}) {
		for name in names {
			if profileNameToCompare(name, ignoresCase) == last {
				path := joinPath(profileDir, name)
				defer delete(path)
				_ = ProfileDeletion_tree(&deletion, &directory, name, path, .Last, 0)
				if deletion.failed {
					return
				}
			}
		}
	}
	profileLockReleaseForProcess()
	// The directory, when nothing else is in it. It stays when it is a link of the user's.
	deleteDirectoryClose(&directory)
	_ = deleteEmptyDirectory(profileDir)
	return
}

@(private = "file")
profileDeleteNames :: proc(names: ^[dynamic]string) {
	for name in names {
		delete(name)
	}
	delete(names^)
}

@(private = "file")
ProfileDeletion_add :: proc(
	deletion: ^ProfileDeletion,
	kind: ProfileRestKind,
	path: string,
	target := "",
	cause: os.Error = nil,
) {
	isFailed := kind == .NotDeleted
	deletion.failed ||= isFailed
	at := len(deletion.rest)
	for isFailed && at > 0 && deletion.rest[at - 1].kind != .NotDeleted {
		at -= 1
	}
	if len(deletion.rest) >= PROFILE_REST_MAX {
		if at == len(deletion.rest) {
			deletion.moreFailed += int(isFailed)
			deletion.moreOthers += int(!isFailed)
			return
		}
		ProfileRest_deinit(pop(&deletion.rest))
		deletion.moreOthers += 1
	}
	inject_at(
		&deletion.rest,
		at,
		ProfileRest {
			kind = kind,
			path = strings.clone(path),
			target = strings.clone(target),
			cause = cause,
		},
	)
}

// Deletes name in parent, and if it is a directory what HayChat has in it. path is for what is said
// about it, and kind and depth say where it is (profileInsideIsOurs). Returns whether it is gone.
// If not, it was named, or what is in it.
@(private = "file")
ProfileDeletion_tree :: proc(
	deletion: ^ProfileDeletion,
	parent: ^DeleteDirectory,
	name, path: string,
	kind: ProfileFileKind,
	depth: int,
) -> (
	isGone: bool,
) {
	directory, isDirectory, openErr := deleteDirectoryInside(parent, name)
	if openErr != nil {
		if openErr == .Not_Exist {
			return true
		}
		ProfileDeletion_add(deletion, .NotDeleted, path, cause = openErr)
		return false
	}
	if !isDirectory {
		target, _ := os.read_link(path, context.allocator)
		defer delete(target)
		if err := ProfileDeletion_entry(deletion, parent, name, path, false); err != nil {
			ProfileDeletion_add(deletion, .NotDeleted, path, cause = err)
			return false
		}
		if len(target) > 0 {
			ProfileDeletion_add(deletion, .Linked, path, target)
		}
		return true
	}
	defer deleteDirectoryClose(&directory)
	names, readErr := deleteDirectoryNames(&directory)
	defer profileDeleteNames(&names)
	if readErr != nil {
		ProfileDeletion_add(deletion, .NotDeleted, path, cause = readErr)
		return false
	}
	isEmpty := true
	for inside in names {
		insidePath := joinPath(path, inside)
		defer delete(insidePath)
		if profileInsideIsOurs(kind, inside, depth + 1, deletion.ignoresCase) {
			isInsideGone := ProfileDeletion_tree(
				deletion,
				&directory,
				inside,
				insidePath,
				kind,
				depth + 1,
			)
			isEmpty &&= isInsideGone
		} else {
			ProfileDeletion_add(deletion, .NotOurs, insidePath)
			isEmpty = false
		}
	}
	deleteDirectoryClose(&directory)
	if !isEmpty {
		// It cannot go. On Windows a try would wait for that, and take the time from a file that
		// somebody has open for a moment.
		return false
	}
	if err := ProfileDeletion_entry(deletion, parent, name, path, true); err != nil {
		return ProfileDeletion_folderLeft(deletion, parent, name, path, kind, depth, err)
	}
	return true
}

// The folder name was emptied and is there all the same. Somebody has it open, or something came
// into it meanwhile, from a client on a file system without locks, say: then it is not done.
// Returns whether it is gone.
@(private = "file")
ProfileDeletion_folderLeft :: proc(
	deletion: ^ProfileDeletion,
	parent: ^DeleteDirectory,
	name, path: string,
	kind: ProfileFileKind,
	depth: int,
	err: os.Error,
) -> (
	isGone: bool,
) {
	directory, isDirectory, openErr := deleteDirectoryInside(parent, name)
	if openErr == .Not_Exist {
		return true
	}
	if openErr != nil || !isDirectory {
		ProfileDeletion_add(deletion, .NotDeleted, path, cause = openErr != nil ? openErr : err)
		return false
	}
	defer deleteDirectoryClose(&directory)
	names, readErr := deleteDirectoryNames(&directory)
	defer profileDeleteNames(&names)
	if readErr != nil {
		ProfileDeletion_add(deletion, .NotDeleted, path, cause = readErr)
		return false
	}
	for inside in names {
		insidePath := joinPath(path, inside)
		defer delete(insidePath)
		if profileInsideIsOurs(kind, inside, depth + 1, deletion.ignoresCase) {
			ProfileDeletion_add(deletion, .NotDeleted, insidePath, cause = PROFILE_DELETE_CAME_LATE)
		} else {
			ProfileDeletion_add(deletion, .NotOurs, insidePath)
		}
	}
	if len(names) == 0 {
		ProfileDeletion_add(deletion, .EmptyDirectory, path, cause = err)
	}
	return false
}

// Deletes one entry, and on Windows waits for whoever has it open.
@(private = "file")
ProfileDeletion_entry :: proc(
	deletion: ^ProfileDeletion,
	parent: ^DeleteDirectory,
	name, path: string,
	isDirectory: bool,
) -> os.Error {
	for {
		fileWriteStep(.Delete, path) or_return
		err, again := deleteDirectoryEntry(parent, name, isDirectory)
		if err == nil || err == .Not_Exist {
			return nil
		}
		if !again || deletion.waited >= PROFILE_DELETE_WAIT_MAX {
			return err
		}
		time.sleep(PROFILE_DELETE_WAIT_STEP)
		deletion.waited += PROFILE_DELETE_WAIT_STEP
	}
}

// ── At a start ───────────────────────────────────────────────────

// Goes on with a deletion that did not come to its end. kind is .None when there is none, and
// otherwise the client must not start on what is left of the profile. Nothing is deleted when there
// is a config.json that is not known to be the marked account's: it can have the only copy of
// another one's key. One that cannot be read now says nothing about that, and the next start goes
// on.
profileDeleteFinish :: proc(profileDir: string) -> (err: ConfigError) {
	waited := startWaitUsed()
	account, isBegun, refusal := profileDeleteMark(profileDir, &waited)
	startWaitBegin(waited) // The start goes on with what is left of it.
	if refusal.kind != .None || !isBegun {
		return refusal
	}
	configPath := joinPath(profileDir, "config.json")
	defer delete(configPath)
	config: Config
	found: bool
	configErr: ConfigError
	defer Config_deinit(&config)
	defer ConfigError_deinit(&configErr)
	for again := true; again; {
		Config_deinit(&config)
		ConfigError_deinit(&configErr)
		config, found, configErr = readConfigFile(configPath)
		readErr := configErr.kind == .ReadFailed ? configErr.cause : nil
		again, refusal = profileDeleteReadAgain(configPath, readErr, &waited)
	}
	if refusal.kind != .None {
		return refusal
	}
	if found && (len(account) == 0 || profileDeleteAccount(config.public_key) != account) {
		return {kind = .NotTheDeleted, path = strings.clone(configPath)}
	}
	fmt.println("[Info] Going on with deleting everything in", profileDir)
	deletion := profileDelete(profileDir, waited = waited)
	defer ProfileDeletion_deinit(&deletion)
	for rest in deletion.rest {
		fmt.println("[Warning]", ProfileRest_text(rest))
	}
	if more := deletion.moreFailed + deletion.moreOthers; more > 0 {
		fmt.println("[Warning] and", more, "more")
	}
	if deletion.failed {
		// The first one is one that could not be deleted (ProfileDeletion_add).
		first := deletion.rest[0]
		err = {
			kind  = .NotDeleted,
			path  = strings.clone(first.path),
			cause = first.cause,
		}
	} else {
		err = {
			kind = .Deleted,
			path = strings.clone(profileDir),
		}
	}
	err.left = ProfileDeletion_leftText(deletion, deletion.failed ? 1 : 0)
	return
}

// How many of them a message box names.
PROFILE_LEFT_SHOWN_MAX :: 6

// A line for each of what is left from the one at index first on, and for many of them how many
// more there are. "" for none. The caller frees it.
@(private = "file")
ProfileDeletion_leftText :: proc(deletion: ProfileDeletion, first: int) -> string {
	builder := strings.builder_make()
	rest := deletion.rest[first:]
	shown := rest[:min(len(rest), PROFILE_LEFT_SHOWN_MAX)]
	for one, index in shown {
		if index > 0 {
			strings.write_byte(&builder, '\n')
		}
		strings.write_string(&builder, ProfileRest_text(one))
	}
	more := len(rest) - len(shown) + deletion.moreFailed + deletion.moreOthers
	if more > 0 {
		fmt.sbprintf(&builder, "\nand %d more", more)
	}
	return strings.to_string(builder)
}

// path as it is shown. A name on Linux can have a line break in it, or another character that does
// something instead of being seen, and would look like two files: there is a mark in its place. In
// the temporary allocator.
pathInOneLine :: proc(path: string) -> string {
	builder := strings.builder_make(0, len(path), context.temp_allocator)
	for character in path {
		isShown := character >= ' ' && (character < 0x7f || character > 0x9f)
		isShown &&= character != 0x2028 && character != 0x2029 // Unicode's own line breaks
		strings.write_rune(&builder, isShown ? character : '\ufffd')
	}
	return strings.to_string(builder)
}

// What is left and why, for the user: one line without a full stop. In the temporary allocator.
ProfileRest_text :: proc(rest: ProfileRest) -> string {
	path := common.nameInText(pathInOneLine(rest.path))
	target := common.nameInText(pathInOneLine(rest.target))
	switch rest.kind {
	case .NotDeleted:
		return fmt.tprintf("%s (%s)", path, profileDeleteErrorText(rest.cause))
	case .NotOurs:
		return fmt.tprintf("%s (HayChat did not make it)", path)
	case .Linked:
		return fmt.tprintf("%s (HayChat's files are in it, and %s was only a link to it)", target, path)
	case .EmptyDirectory:
		return fmt.tprintf("%s (an empty folder that HayChat could not delete)", path)
	}
	return ""
}

profileDeleteErrorText :: proc(cause: os.Error) -> string {
	PERMISSION :: "HayChat may not delete it"
	#partial switch code in cause {
	case nil:
		return "nothing says any more that it is to be deleted"
	case os.General_Error:
		if code == PROFILE_DELETE_CAME_LATE {
			return "it came while HayChat was deleting the others"
		}
	case os.Platform_Error:
		when ODIN_OS == .Windows {
			if fileErrorIsBlocked(cause) {
				return "another program has it open, or HayChat may not delete it"
			}
		} else {
			EPERM, EACCES :: 1, 13
			if i32(code) == EPERM || i32(code) == EACCES {
				return PERMISSION
			}
		}
	}
	return os.error_string(cause)
}
