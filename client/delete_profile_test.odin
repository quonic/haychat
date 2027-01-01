package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Deleting everything in a profile (#86 MD6, delete_profile.odin): what goes, what stays, and what
// a crash in the middle leaves.

@(private = "file")
RANDOM :: "0123456789abcdef0123456789abcdef"
@(private = "file")
OTHER_RANDOM :: "fedcba9876543210fedcba9876543210"
// A server's fingerprint.
@(private = "file")
SERVER :: RANDOM + RANDOM

// Every kind of file that HayChat makes in a profile.
@(private = "file", rodata)
OURS := [?]string {
	"storage.key",
	"storage.key.damaged-" + RANDOM,
	"config.json",
	"account.dat",
	"account.dat.kept-" + RANDOM,
	"account.import-" + RANDOM,
	"haychat-" + RANDOM + ".tmp",
	"config.json.tmp",
	"link-handoff",
	"instance",
	"raise-0123456789abcdef",
	"raise-0123456789abcdef.4711",
	"haychat.lock",
	"keys/" + SERVER + ".json",
	"keys/" + SERVER + ".json.tmp",
	"keys/haychat-" + RANDOM + ".tmp",
	"keys/own-messages.dat",
	"keys.import-" + RANDOM + "/" + SERVER + ".json",
	"keys.old-" + RANDOM + "/" + SERVER + ".json",
	"cache/" + SERVER + "/d2.hcmsgs",
	"cache/" + SERVER + "/r1.hcmsgs",
	"cache/" + SERVER + "/r1.hcmsgs.01234567.damaged",
	"cache/" + SERVER + "/r1.hcmsgs.unreadable-1",
	"cache/" + SERVER + "/haychat-" + RANDOM + ".tmp",
	"cache.import-" + RANDOM + "/" + SERVER + "/d2.hcmsgs",
	"cache.old-" + RANDOM + "/" + SERVER + "/d2.hcmsgs",
}

// Names that look alike but were given by somebody, also in HayChat's own directories.
@(private = "file", rodata)
FOREIGN := [?]string {
	"account.dat.kept-old",
	"cache.old-" + RANDOM + "/" + SERVER + "/deeper/r1.hcmsgs",
	"cache/" + SERVER + "/r1.hcmsgs.copy",
	"cache/letters/d2.hcmsgs",
	"config.json.bak",
	"haychat-notes.tmp",
	"keys.bak/" + SERVER + ".json",
	"keys/" + SERVER,
	"keys/haychat-keys-2026-12-24.hckeys",
	"notes.txt",
	"raise-me",
	"storage.key.damaged-",
}

@(private = "file")
write :: proc(parts: ..string) {
	path := keyBackupTestJoin(..parts)
	slash := strings.last_index_any(path, "/\\") // Windows joins with the other one
	err := os.make_directory_all(path[:slash])
	assert(err == nil || err == .Exist, "expected the directory made")
	assert(os.write_entire_file(path, "secret") == nil, "expected the file written")
}

// The config.json of an account that name stands for, and its public key. Temporary.
@(private = "file")
configOf :: proc(name: string) -> (text, publicKey: string) {
	context.allocator = context.temp_allocator
	privateKey := cast(common.IdentityPrivateKeyBytes)common.hashBytes(transmute([]u8)name)
	key, ok := common.identityPublicKeyFromPrivateKey(privateKey)
	assert(ok, "expected a key")
	publicKey = common.identityPublicKeyToHex(key)
	text = fmt.tprintf(
		`{{"private_key":%q,"public_key":%q}}`,
		common.identityPrivateKeyToHex(privateKey),
		publicKey,
	)
	return
}

// Puts name's config.json into dir.
@(private = "file")
writeConfig :: proc(dir, name: string) {
	text, _ := configOf(name)
	path := keyBackupTestJoin(dir, "config.json")
	assert(os.write_entire_file(path, text) == nil, "expected the config written")
}

@(private = "file")
OWNER :: "alice"

// path in one form on every system. Temporary.
@(private = "file")
withSlashes :: proc(path: string) -> string {
	replaced, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return replaced
}

@(private = "file")
makeProfile :: proc(root: string, others := false) -> (dir: string) {
	dir = keyBackupTestJoin(root, "profile")
	for name in OURS {
		write(dir, name)
	}
	writeConfig(dir, OWNER)
	if others {
		for name in FOREIGN {
			write(dir, name)
		}
	}
	return dir
}

@(private = "file")
begin :: proc(t: ^testing.T, dir: string, loc := #caller_location) {
	_, publicKey := configOf(OWNER)
	testing.expect_value(t, profileDeleteBegin(dir, publicKey), nil, loc)
	testing.expect(t, profileDeleteIsBegun(dir), "expected the mark", loc = loc)
}

// HayChat's own files go, with the directory. Another profile beside it is not touched.
@(test)
testDeletingAProfileLeavesNothing :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete")
	defer configTestRemovePathIfExists(root)
	dir := makeProfile(root)
	write(root, "profile2", "config.json")
	begin(t, dir)
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	testing.expectf(t, len(deletion.rest) == 0 && !deletion.failed, "got %v", deletion)
	testing.expect(t, slice.equal(keyBackupTestNames(root), []string{"profile2"}))
	testing.expect_value(t, len(keyBackupTestNames(keyBackupTestJoin(root, "profile2"))), 1)

	// Once more there is nothing to do.
	again := profileDelete(dir)
	defer ProfileDeletion_deinit(&again)
	testing.expect(t, len(again.rest) == 0 && !again.failed)
}

// What HayChat did not make stays where it is, and is named.
@(test)
testDeletingAProfileKeepsWhatIsNotHayChats :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_foreign")
	defer configTestRemovePathIfExists(root)
	dir := makeProfile(root, others = true)
	begin(t, dir)
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	testing.expect(t, !deletion.failed)
	theirs := FOREIGN
	left := profileFiles(dir)
	testing.expectf(t, slice.equal(left, theirs[:]), "got %v", left)
	for rest in deletion.rest {
		testing.expect_value(t, rest.kind, ProfileRestKind.NotOurs)
		// The file, or the directory that it is in.
		path := withSlashes(rest.path)
		isNamed := false
		for name in FOREIGN {
			isNamed ||= strings.has_prefix(withSlashes(keyBackupTestJoin(dir, name)), path)
		}
		testing.expectf(t, isNamed && len(path) > len(dir), "got %s", path)
	}
	testing.expect_value(t, len(deletion.rest), len(FOREIGN))
}

// Without the mark nothing is deleted, and it is not said that everything is gone. A file with the
// mark's name that HayChat did not write is no mark.
@(test)
testNothingIsDeletedThatWasNotBegun :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_unasked")
	defer configTestRemovePathIfExists(root)
	dir := makeProfile(root, others = true)
	before := len(profileFiles(dir))
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	testing.expect(t, deletion.failed)
	for rest in deletion.rest {
		testing.expect_value(t, rest.kind, ProfileRestKind.NotDeleted)
	}
	write(dir, PROFILE_DELETE_MARK_NAME)
	testing.expect(t, !profileDeleteIsBegun(dir))
	err := profileDeleteFinish(dir)
	testing.expect_value(t, err.kind, ConfigErrorKind.None)
	testing.expect_value(t, len(profileFiles(dir)), before + 1)
}

// The profile's path may be a link, as somebody has it who keeps the profile on another disk. What
// HayChat has there goes. The rest of that directory, the directory and the link stay. A link that
// leads somewhere else when the deletion goes on has nothing deleted there.
@(test)
testDeletingAProfileThatIsALink :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_linked")
	defer configTestRemovePathIfExists(root)
	link := keyBackupTestJoin(root, "haychat")
	place := makeProfile(root)
	write(place, "holiday.jpg")
	write(root, "beside.txt")
	assert(keyBackupTestLinkDirectory(place, link), "expected a link")
	begin(t, link)

	// The link is changed to another profile.
	other := keyBackupTestJoin(root, "other")
	write(other, "config.json")
	write(other, "keys", "own-messages.dat")
	os.remove(link)
	assert(keyBackupTestLinkDirectory(other, link), "expected a link")
	err := profileDeleteFinish(link)
	testing.expect_value(t, err.kind, ConfigErrorKind.None)
	wrong := profileDelete(link)
	defer ProfileDeletion_deinit(&wrong)
	testing.expect(t, wrong.failed)
	testing.expect_value(t, len(profileFiles(other)), 2)

	os.remove(link)
	assert(keyBackupTestLinkDirectory(place, link), "expected a link")
	deletion := profileDelete(link)
	defer ProfileDeletion_deinit(&deletion)
	testing.expect(t, !deletion.failed)
	testing.expect_value(t, len(deletion.rest), 1)
	left := profileFiles(place)
	testing.expectf(t, slice.equal(left, []string{"holiday.jpg"}), "got %v", left)
	names := keyBackupTestNames(root)
	expected := []string{"beside.txt", "haychat", "other", "profile"}
	testing.expectf(t, slice.equal(names, expected), "got %v", names)
	testing.expect_value(t, len(profileFiles(other)), 2)
}

// A link in the profile goes, wherever it is, and what it leads to stays and is named: also when it
// has the name of one of HayChat's own directories, as somebody has it who keeps the messages on
// another disk.
@(test)
testDeletingAProfileFollowsNoLink :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_links")
	defer configTestRemovePathIfExists(root)
	dir := makeProfile(root)
	outside := keyBackupTestJoin(root, "outside")
	write(outside, "cache", SERVER, "d2.hcmsgs")
	write(outside, "keys", "own-messages.dat")
	configTestRemovePathIfExists(keyBackupTestJoin(dir, "cache"))
	old := keyBackupTestJoin(dir, "cache.old-" + RANDOM)
	configTestRemovePathIfExists(keyBackupTestJoin(old, SERVER))
	links := [?][2]string {
		{keyBackupTestJoin(outside, "cache"), keyBackupTestJoin(dir, "cache")},
		{keyBackupTestJoin(outside, "keys"), keyBackupTestJoin(dir, "keys.old-" + OTHER_RANDOM)},
		{keyBackupTestJoin(outside, "cache", SERVER), keyBackupTestJoin(old, SERVER)},
	}
	for link in links {
		assert(keyBackupTestLinkDirectory(link[0], link[1]), "expected a link")
	}
	expected := len(links)
	when ODIN_OS != .Windows {
		// Windows lets only administrators make these.
		file := keyBackupTestJoin(outside, "keys", "own-messages.dat")
		configTestRemovePathIfExists(keyBackupTestJoin(dir, "config.json"))
		more := [?][2]string {
			{file, keyBackupTestJoin(dir, "config.json")},
			{"/nowhere", keyBackupTestJoin(dir, "keys", "haychat-" + OTHER_RANDOM + ".tmp")},
			// A directory that contains itself.
			{dir, keyBackupTestJoin(dir, "cache.import-" + RANDOM, OTHER_RANDOM + RANDOM)},
		}
		for link in more {
			assert(os.symlink(link[0], link[1]) == nil, "expected a link")
		}
		expected += 3
	}
	begin(t, dir)
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	testing.expect(t, !deletion.failed)
	testing.expect(t, !os.exists(dir), "expected the profile gone")
	testing.expect_value(t, len(deletion.rest), expected)
	for rest in deletion.rest {
		testing.expect_value(t, rest.kind, ProfileRestKind.Linked)
		testing.expectf(t, len(rest.target) > 0, "expected where %s led to", rest.path)
	}
	for name in ([]string{"cache/" + SERVER + "/d2.hcmsgs", "keys/own-messages.dat"}) {
		path := keyBackupTestJoin(outside, name)
		testing.expect_value(t, string(keyBackupTestReadFile(path)), "secret")
	}
}

// Windows finds HayChat's files whatever the case of the letters in their names, and HayChat uses a
// CONFIG.JSON there. So they go too. On other systems that is a file of somebody else's. A letter
// that only looks like one of HayChat's is somebody else's everywhere.
@(test)
testTheCaseOfNamesCountsAsTheSystemHasIt :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_case")
	defer configTestRemovePathIfExists(root)
	KELVIN :: "\u212a"
	theirs := []string{"keys/letter.txt", "storage." + KELVIN + "ey"}
	names := []string {
		"Account.dat",
		"CACHE.OLD-0123456789ABCDEF" + "0123456789abcdef/" + SERVER + "/D2.HCMSGS",
		"CONFIG.JSON",
		"HAYCHAT.lock",
		"Keys/" + RANDOM + "0123456789ABCDEF" + "0123456789abcdef.JSON",
		"Storage.Key",
		"cache/" + SERVER + "/R1.hcmsgs.Unreadable-1",
	}
	for ignoresCase in ([]bool{true, false}) {
		if ODIN_OS == .Windows && !ignoresCase {
			break // The test cannot make both keys and Keys.
		}
		dir := keyBackupTestJoin(root, "profile")
		for name in names {
			write(dir, name)
		}
		if ODIN_OS != .Windows {
			write(dir, theirs[0])
		}
		write(dir, theirs[1])
		begin(t, dir)
		deletion := profileDelete(dir, ignoresCase)
		defer ProfileDeletion_deinit(&deletion)
		testing.expectf(t, !deletion.failed, "got %v", deletion.rest)
		left := profileFiles(dir)
		if ignoresCase {
			expected := ODIN_OS == .Windows ? theirs[1:] : theirs
			testing.expectf(t, slice.equal(left, expected), "got %v", left)
		} else {
			testing.expectf(t, len(left) == len(names) + len(theirs), "got %v", left)
		}
		configTestRemovePathIfExists(dir)
	}
	testing.expect_value(t, ODIN_OS == .Windows, isIgnoredByDefault(root))
}

// Whether the deletion, as it is called, takes a CONFIG.JSON for HayChat's.
@(private = "file")
isIgnoredByDefault :: proc(root: string) -> bool {
	dir := keyBackupTestJoin(root, "default")
	write(dir, "CONFIG.JSON")
	assert(profileDeleteBegin(dir, "") == nil, "expected the mark")
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	return !os.exists(dir)
}

@(private = "file", thread_local)
foldersTried: int

// A folder with a file of somebody else's in it stays. HayChat does not try it: on Windows it would
// wait until the folder is empty, and a file that a virus scanner has open for a moment later on
// would get no wait any more.
@(test)
testAFolderThatStaysIsNotTried :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_stays")
	defer configTestRemovePathIfExists(root)
	defer fileWriteTestHook = nil
	dir := makeProfile(root)
	write(dir, "keys", "mine.hckeys")
	write(dir, "cache", SERVER, "mine.txt")
	begin(t, dir)
	foldersTried = 0
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		name := path[strings.last_index_any(path, "/\\") + 1:]
		foldersTried += int(step == .Delete && (name == "keys" || name == "cache" || name == SERVER))
		return false
	}
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	// The two of cache.import- and cache.old-, which are empty by then.
	testing.expect_value(t, foldersTried, 2)
	testing.expect_value(t, deletion.waited, 0)
	left := profileFiles(dir)
	expected := []string{"cache/" + SERVER + "/mine.txt", "keys/mine.hckeys"}
	testing.expectf(t, slice.equal(left, expected), "got %v", left)
	testing.expect_value(t, len(deletion.rest), 2)
}

@(private = "file", thread_local)
stepsLeft: int

// Every step from the one that stepsLeft names on fails, as when the client is not there any more.
@(private = "file")
dies :: proc(step: FileWriteStep, _: string) -> bool {
	stepsLeft -= 1
	return stepsLeft < 0
}

// After a crash at any step the next start goes on: it takes the rest for no profile, new or old,
// and leaves nothing. What opens the messages is gone before them.
@(test)
testACutOffDeletionGoesOnAtTheNextStart :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_crash")
	defer configTestRemovePathIfExists(root)
	defer fileWriteTestHook = nil
	_, publicKey := configOf(OWNER)
	ended := false
	for steps := 0; !ended; steps += 1 {
		assert(steps < 200, "expected an end")
		dir := makeProfile(root)
		all := len(profileFiles(dir))
		stepsLeft = steps
		fileWriteTestHook = dies
		deletion: ProfileDeletion
		isBegun := profileDeleteBegin(dir, publicKey) == nil
		if isBegun {
			deletion = profileDelete(dir)
		}
		ended = stepsLeft >= 0
		fileWriteTestHook = nil
		ProfileDeletion_deinit(&deletion)

		left := profileFiles(dir)
		if !isBegun {
			testing.expect_value(t, len(left), all)
			testing.expectf(t, !profileDeleteIsBegun(dir), "%d: expected no mark", steps)
			continue
		}
		has :: proc(files: []string, prefix: string) -> bool {
			for file in files {
				if strings.has_prefix(file, prefix) {
					return true
				}
			}
			return false
		}
		if has(left, "storage.key") || has(left, "config.json") || has(left, "account") {
			testing.expectf(t, has(left, "keys/") && has(left, "cache/"), "%d: %v", steps, left)
		}
		// The mark is the last file.
		isGone := len(left) == 0
		testing.expectf(t, profileDeleteIsBegun(dir) != isGone, "%d: %v", steps, left)
		err := profileDeleteFinish(dir)
		defer ConfigError_deinit(&err)
		testing.expect_value(t, err.kind, ConfigErrorKind.None if isGone else .Deleted)
		testing.expectf(t, !os.exists(dir), "%d: %v", steps, profileFiles(dir))
		configTestRemovePathIfExists(dir)
	}
}

// The files in dir, with their paths in it, sorted. Temporary.
@(private = "file")
profileFiles :: proc(dir: string) -> []string {
	files := make([dynamic]string, context.temp_allocator)
	collect :: proc(files: ^[dynamic]string, dir, inside: string) {
		infos, err := os.read_all_directory_by_path(dir, context.temp_allocator)
		if err != nil {
			return
		}
		for info in infos {
			name := strings.concatenate({inside, info.name}, context.temp_allocator)
			if info.type == .Directory {
				deeper := strings.concatenate({name, "/"}, context.temp_allocator)
				collect(files, keyBackupTestJoin(dir, info.name), deeper)
			} else {
				append(files, name)
			}
		}
	}
	collect(&files, dir, "")
	slice.sort(files[:])
	return files[:]
}

// A deletion could not finish, and a HayChat from before the mark made a new account in the folder.
// The next start does not delete that one, nor what cannot be read, and says what to do. A mark
// that names no account deletes no config at all. Once the config is gone the deletion goes on.
@(test)
testAnOldMarkDeletesNoOtherAccount :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_old_mark")
	defer configTestRemovePathIfExists(root)
	dir := makeProfile(root)
	markPath := keyBackupTestJoin(dir, PROFILE_DELETE_MARK_NAME)
	configPath := keyBackupTestJoin(dir, "config.json")
	for unnamed in ([]string{"", "Account: \n", "Account: 0123\n", "Account", "\x00\xff"}) {
		text := strings.concatenate({PROFILE_DELETE_MARK_TEXT, unnamed}, context.temp_allocator)
		assert(os.write_entire_file(markPath, text) == nil, "expected the mark written")
		testing.expect(t, profileDeleteIsBegun(dir), "expected a mark")
		expectRefused(t, dir)
	}
	begin(t, dir)
	mark, _ := os.read_entire_file(markPath, context.temp_allocator)
	_, publicKey := configOf(OWNER)
	testing.expect(t, !strings.contains(string(mark), publicKey), "expected the fingerprint only")
	writeConfig(dir, "bob")
	expectRefused(t, dir)
	for text in ([]string{"", "{", "secret", `{"public_key":"01"}`}) {
		assert(os.write_entire_file(configPath, text) == nil, "expected the config written")
		expectRefused(t, dir)
	}

	os.remove(configPath)
	err := profileDeleteFinish(dir)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.Deleted)
	testing.expect(t, !os.exists(dir), "expected the rest gone")
}

@(private = "file")
expectRefused :: proc(t: ^testing.T, dir: string, loc := #caller_location) {
	before := len(profileFiles(dir))
	err := profileDeleteFinish(dir)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.NotTheDeleted, loc)
	testing.expect_value(t, ConfigError_failure(err), "ProfileNotDeleted", loc)
	testing.expect_value(t, len(profileFiles(dir)), before, loc)
	testing.expect(t, profileDeleteIsBegun(dir), "expected the mark left", loc = loc)
	shown := ConfigError_dialogText(err)
	for part in ([]string{err.path, PROFILE_DELETE_MARK_NAME, "Then start HayChat again."}) {
		one, _ := strings.replace_all(shown, "\n", " ", context.temp_allocator)
		testing.expectf(t, strings.contains(one, part), "expected %q in %s", part, shown, loc = loc)
	}
}

// What the start is told about the files that it has to read first: name cannot be read for the
// next `reads` tries. asked counts all tries.
@(private = "file")
HeldFile :: struct {
	name:    string,
	problem: DeleteReadProblem,
	again:   bool,
	reads:   int,
}
@(private = "file", thread_local)
heldFiles: [2]HeldFile
@(private = "file", thread_local)
heldAsked: int

@(private = "file")
readHeldFile :: proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
	heldAsked += 1
	for &held in heldFiles {
		if held.reads > 0 && strings.has_suffix(path, held.name) {
			held.reads -= 1
			return held.problem, held.again
		}
	}
	return .None, false
}

// A virus scanner has a file open for a moment that the start has to read before it deletes
// anything. That says nothing about whose file it is.
@(test)
testAStartWaitsForAFileThatAnotherProgramHas :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_held")
	defer configTestRemovePathIfExists(root)
	defer deleteReadTestHook = nil
	for name in ([]string{"config.json", PROFILE_DELETE_MARK_NAME}) {
		dir := makeProfile(root)
		begin(t, dir)
		heldFiles = {{name, .InUse, true, 3}, {}}
		deleteReadTestHook = readHeldFile
		startWaitBegin()
		err := profileDeleteFinish(dir)
		deleteReadTestHook = nil
		defer ConfigError_deinit(&err)
		testing.expectf(t, err.kind == .Deleted, "%s: got %v", name, err)
		testing.expectf(t, heldFiles[0].reads == 0, "%s: expected three more tries", name)
		testing.expectf(t, !os.exists(dir), "%s: %v", name, profileFiles(dir))
		configTestRemovePathIfExists(dir)
	}
}

// One that stays open, or may not be read: nothing is deleted, the client does not start, and what
// it says is no reason to delete the mark or the settings. The next start goes on.
@(test)
testAStartDeletesNothingWhenItCannotRead :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	FOR_GOOD :: 1000
	Case :: struct {
		held:  [2]HeldFile,
		asked: int, // the tries for both files
		kind:  ConfigErrorKind,
		name:  string,
		says:  string,
	}
	// 3 s in all, in steps of 50 ms, however many files it waits for.
	mark, config := PROFILE_DELETE_MARK_NAME, "config.json"
	cases := []Case {
		{
			{{mark, .InUse, true, 20}, {config, .InUse, true, FOR_GOOD}},
			62,
			.DeletionInUse,
			config,
			"another program has the file",
		},
		{
			{{mark, .NotAllowed, false, FOR_GOOD}, {}},
			1,
			.DeletionUnread,
			mark,
			"is not allowed to read the file",
		},
		{
			{{config, .NotAllowed, false, FOR_GOOD}, {}},
			2,
			.DeletionUnread,
			config,
			"is not allowed to read the file",
		},
	}
	root := configTestCreateTempDir("hc86_delete_unread")
	defer configTestRemovePathIfExists(root)
	defer deleteReadTestHook = nil
	for test in cases {
		dir := makeProfile(root)
		begin(t, dir)
		before := len(profileFiles(dir))
		heldFiles, heldAsked = test.held, 0
		deleteReadTestHook = readHeldFile
		startWaitBegin()
		err := profileDeleteFinish(dir)
		deleteReadTestHook = nil
		testing.expect_value(t, heldAsked, test.asked)
		testing.expect_value(t, err.kind, test.kind)
		expectGoesOn(t, dir, before, err, test.name, test.says)
		ConfigError_deinit(&err)
		configTestRemovePathIfExists(dir)
	}

	when ODIN_OS != .Windows {
		// Something else than a permission, from the system itself.
		dir := makeProfile(root)
		begin(t, dir)
		path := keyBackupTestJoin(dir, config)
		os.remove(path)
		assert(os.make_directory(path) == nil, "expected the directory made")
		before := len(profileFiles(dir))
		startWaitBegin()
		err := profileDeleteFinish(dir)
		testing.expect_value(t, err.kind, ConfigErrorKind.DeletionUnread)
		os.remove(path)
		expectGoesOn(t, dir, before, err, config, os.error_string(err.cause))
		ConfigError_deinit(&err)
	}
}

// Windows can say nothing at all about a file that may not be read, not even that it is there. Only
// a mark that is not there says that there was no deletion: otherwise the client would load what is
// left of the profile, or make a new account beside it.
@(test)
testAMarkThatCannotBeSeenIsNotNone :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	@(thread_local)
	hidesFolder: bool
	Case :: struct {
		hasMark, hasConfig, hidesFolder: bool,
		isRefused:                       bool,
	}
	cases := []Case {
		{true, true, false, true},
		{true, false, false, true},
		{true, true, true, true},
		{true, false, true, true},
		// The folder does not name it, so there is none.
		{false, true, false, false},
		{false, false, false, false},
		// Nobody can tell.
		{false, true, true, true},
	}
	root := configTestCreateTempDir("hc86_delete_hidden")
	defer configTestRemovePathIfExists(root)
	defer deleteLookTestHook, deleteReadTestHook = nil, nil
	for test in cases {
		dir := makeProfile(root)
		if test.hasMark {
			begin(t, dir)
		}
		if !test.hasConfig {
			os.remove(keyBackupTestJoin(dir, "config.json"))
		}
		before := len(profileFiles(dir))
		hidesFolder = test.hidesFolder
		deleteLookTestHook = proc(path: string) -> os.Error {
			isMark := strings.has_suffix(path, PROFILE_DELETE_MARK_NAME)
			return isMark || hidesFolder ? .Permission_Denied : nil
		}
		deleteReadTestHook = proc(path: string) -> (problem: DeleteReadProblem, again: bool) {
			isMark := strings.has_suffix(path, PROFILE_DELETE_MARK_NAME)
			return isMark ? .NotAllowed : .None, false
		}
		startWaitBegin()
		err := profileDeleteFinish(dir)
		isBegun := profileDeleteIsBegun(dir)
		deleteLookTestHook, deleteReadTestHook = nil, nil
		defer ConfigError_deinit(&err)
		expected := test.isRefused ? ConfigErrorKind.DeletionUnread : .None
		testing.expectf(t, err.kind == expected, "%v: got %v", test, err)
		testing.expectf(t, isBegun == test.isRefused, "%v: got %v", test, isBegun)
		if test.hasMark {
			says :: "it may have to finish deleting everything"
			expectGoesOn(t, dir, before, err, PROFILE_DELETE_MARK_NAME, says)
		}
		testing.expect_value(t, len(profileFiles(dir)), test.hasMark ? 0 : before)
		configTestRemovePathIfExists(dir)
	}
}

// Something else with the mark's name is no mark, and a start there is one like any other.
@(test)
testAStartWithoutAMarkGoesOn :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_no_mark")
	defer configTestRemovePathIfExists(root)
	expectNone :: proc(t: ^testing.T, dir, title: string) {
		startWaitBegin()
		err := profileDeleteFinish(dir)
		defer ConfigError_deinit(&err)
		testing.expectf(t, err.kind == .None, "%s: got %v", title, err)
		testing.expectf(t, !profileDeleteIsBegun(dir), "%s: expected no deletion", title)
	}
	expectNone(t, keyBackupTestJoin(root, "missing"), "no folder")
	dir := makeProfile(root)
	path := keyBackupTestJoin(dir, PROFILE_DELETE_MARK_NAME)
	expectNone(t, dir, "nothing")
	assert(os.make_directory(path) == nil, "expected the directory made")
	expectNone(t, dir, "a folder")
	os.remove(path)
	big := make([]u8, 100_000, context.temp_allocator)
	copy(big, PROFILE_DELETE_MARK_TEXT)
	assert(os.write_entire_file(path, big) == nil, "expected the file written")
	expectNone(t, dir, "a big file")
	os.remove(path)
	when ODIN_OS != .Windows {
		assert(os.symlink(keyBackupTestJoin(root, "missing"), path) == nil, "expected the link")
		expectNone(t, dir, "a link to nothing")
	}
}

// After a start that could not read the file `name` in dir and came to err.
@(private = "file")
expectGoesOn :: proc(
	t: ^testing.T,
	dir: string,
	before: int,
	err: ConfigError,
	name, says: string,
	loc := #caller_location,
) {
	testing.expect_value(t, len(profileFiles(dir)), before, loc)
	testing.expect(t, strings.has_suffix(err.path, name), err.path, loc = loc)
	testing.expect_value(t, ConfigError_failure(err), "ProfileNotDeleted", loc)
	testing.expect(t, ConfigError_isDeletion(err), "expected no fault of the file", loc = loc)
	text, advice := ConfigError_text(err), ConfigError_advice(err)
	for part in ([]string{says, err.path, "Nothing more was deleted"}) {
		testing.expectf(t, strings.contains(text, part), "expected %q in %s", part, text, loc = loc)
	}
	testing.expect(t, strings.contains(advice, "HayChat goes on with it"), advice, loc = loc)
	testing.expect(t, !strings.contains(advice, "elete"), advice, loc = loc)

	next := profileDeleteFinish(dir)
	defer ConfigError_deinit(&next)
	testing.expect_value(t, next.kind, ConfigErrorKind.Deleted, loc)
	testing.expect(t, !os.exists(dir), "expected everything gone", loc = loc)
}

// One file that cannot be deleted is named, and the rest goes all the same. The mark stays until it
// is gone too, so HayChat does not start on it.
@(test)
testAFileThatCannotBeDeletedIsNamed :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_blocked")
	defer configTestRemovePathIfExists(root)
	defer fileWriteTestHook = nil
	dir := makeProfile(root)
	begin(t, dir)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Delete && strings.has_suffix(path, "d2.hcmsgs") &&
			strings.contains(path, "cache.old-")
	}
	err := profileDeleteFinish(dir)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.NotDeleted)
	testing.expectf(t, strings.contains(err.path, "cache.old-"), "got %s", err.path)
	testing.expect(t, strings.contains(ConfigError_text(err), err.path))
	expected := []string {
		"cache.old-" + RANDOM + "/" + SERVER + "/d2.hcmsgs",
		"delete-everything",
		"haychat.lock",
	}
	left := profileFiles(dir)
	testing.expectf(t, slice.equal(left, expected), "got %v", left)

	fileWriteTestHook = nil
	last := profileDeleteFinish(dir)
	defer ConfigError_deinit(&last)
	testing.expect_value(t, last.kind, ConfigErrorKind.Deleted)
	testing.expect(t, !os.exists(dir))
}

// However much is left on purpose, a file that could not be deleted is named before it, and the
// deletion does not count as done.
@(test)
testManyOtherFilesDoNotHideOneThatIsLeft :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_many")
	defer configTestRemovePathIfExists(root)
	defer fileWriteTestHook = nil
	dir := makeProfile(root)
	OTHERS :: PROFILE_REST_MAX + 5
	for number in 0 ..< OTHERS {
		write(dir, "keys", fmt.tprintf("page %02d.txt", number)) // They go before the messages.
	}
	begin(t, dir)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Delete && strings.has_suffix(path, "r1.hcmsgs")
	}
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	testing.expect(t, deletion.failed)
	testing.expect_value(t, len(deletion.rest), PROFILE_REST_MAX)
	testing.expect_value(t, deletion.rest[0].kind, ProfileRestKind.NotDeleted)
	testing.expect_value(t, deletion.rest[1].kind, ProfileRestKind.NotOurs)
	testing.expect_value(t, deletion.moreFailed, 0)
	testing.expect_value(t, deletion.moreOthers, OTHERS + 1 - PROFILE_REST_MAX)
	err := profileDeleteFinish(dir)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.NotDeleted)
	testing.expectf(t, strings.has_suffix(err.path, "r1.hcmsgs"), "got %s", err.path)
	shown := ConfigError_dialogText(err)
	more := fmt.tprintf("\n- and %d more\n\n", OTHERS - PROFILE_LEFT_SHOWN_MAX)
	testing.expect(t, strings.contains(shown, more), shown)
	testing.expect(t, profileDeleteIsBegun(dir), "expected the mark")
	fileWriteTestHook = nil

	// More of them than are named.
	for number in 0 ..< PROFILE_REST_MAX {
		write(dir, "cache", SERVER, fmt.tprintf("d%d.hcmsgs", number + 1))
	}
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Delete && strings.has_suffix(path, ".hcmsgs")
	}
	all := profileDelete(dir)
	defer ProfileDeletion_deinit(&all)
	for rest in all.rest {
		testing.expect_value(t, rest.kind, ProfileRestKind.NotDeleted)
	}
	testing.expect_value(t, all.moreFailed, 1)
	testing.expect_value(t, all.moreOthers, OTHERS)
}

@(private = "file", thread_local)
lateFile: string

// What comes into a folder after its files are gone, from a client on a file system without locks,
// say. A key store is HayChat's, so the deletion is not done, and goes on at the next start. A file
// of somebody else's is named as such, and nobody is told of an empty folder.
@(test)
testAFileThatComesLateIsNotCalledAnEmptyFolder :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_late")
	defer configTestRemovePathIfExists(root)
	defer fileWriteTestHook = nil
	dir := makeProfile(root)
	for name in ([]string{OTHER_RANDOM + OTHER_RANDOM + ".json", "letter.txt", ""}) {
		begin(t, dir)
		lateFile = len(name) > 0 ? keyBackupTestJoin(dir, "keys", name) : ""
		fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
			if step != .Delete || !strings.has_suffix(path, "keys") {
				return false
			}
			if len(lateFile) > 0 {
				write(lateFile)
			}
			return len(lateFile) == 0 // The folder is empty, and cannot be deleted.
		}
		deletion := profileDelete(dir)
		defer ProfileDeletion_deinit(&deletion)
		fileWriteTestHook = nil
		isOurs := strings.has_suffix(name, ".json")
		testing.expect_value(t, deletion.failed, isOurs)
		testing.expect_value(t, profileDeleteIsBegun(dir), isOurs)
		testing.expect_value(t, len(deletion.rest), 1)
		if len(deletion.rest) == 1 {
			rest := deletion.rest[0]
			kind: ProfileRestKind = .EmptyDirectory if len(name) == 0 else .NotOurs
			testing.expect_value(t, rest.kind, isOurs ? .NotDeleted : kind)
			path := len(name) > 0 ? lateFile : keyBackupTestJoin(dir, "keys")
			testing.expect_value(t, rest.path, path)
			text := ProfileRest_text(rest)
			testing.expect_value(t, strings.contains(text, "empty folder"), len(name) == 0)
			testing.expect_value(t, strings.contains(text, "came while HayChat"), isOurs)
		}
		if len(name) > 0 {
			os.remove(lateFile)
		}
	}
}

// The name of a file on Linux can have a line break in it. It is listed in one line, so that it
// does not look like two files.
@(test)
testAPathWithALineBreakIsShownInOneLine :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	testing.expect_value(t, pathInOneLine("/home/zoë/李明.txt"), "/home/zoë/李明.txt")
	testing.expect_value(t, pathInOneLine("a\nb\r\x1bc\u0085\u2028"), "a\ufffdb\ufffd\ufffdc\ufffd\ufffd")
	when ODIN_OS != .Windows {
		root := configTestCreateTempDir("hc86_delete_lines")
		defer configTestRemovePathIfExists(root)
		dir := makeProfile(root)
		write(dir, "letter\nconfig.json")
		begin(t, dir)
		err := profileDeleteFinish(dir)
		defer ConfigError_deinit(&err)
		testing.expectf(t, strings.count(err.left, "\n") == 0, "got %q", err.left)
		testing.expectf(t, strings.contains(err.left, "letter\ufffdconfig.json"), "got %q", err.left)
	}
}

// The message box at the next start names what is left like the window does: first what could not
// be deleted, and of many only some.
@(test)
testTheNextStartNamesWhatIsLeft :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("hc86_delete_left")
	defer configTestRemovePathIfExists(root)
	defer fileWriteTestHook = nil
	dir := makeProfile(root)
	write(dir, "keys", "mine.hckeys")
	write(dir, "notes.txt")
	begin(t, dir)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Delete && strings.has_suffix(path, "d2.hcmsgs")
	}
	err := profileDeleteFinish(dir)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.NotDeleted)
	shown := ConfigError_dialogText(err)
	testing.expect(t, strings.contains(shown, "\n\nThese are still there too:\n- "), shown)
	testing.expect_value(t, strings.count(shown, err.path), 1)
	failed := strings.count(shown, "d2.hcmsgs")
	testing.expect_value(t, failed, 3)
	firstOfOthers := strings.index(shown, "mine.hckeys")
	testing.expect(t, firstOfOthers > strings.last_index(shown, "d2.hcmsgs"), shown)
	testing.expect_value(t, strings.count(shown, "\n- "), 4)

	fileWriteTestHook = nil
	for number in 0 ..< PROFILE_REST_MAX {
		write(dir, fmt.tprintf("page %02d.txt", number))
	}
	last := profileDeleteFinish(dir)
	defer ConfigError_deinit(&last)
	testing.expect_value(t, last.kind, ConfigErrorKind.Deleted)
	shown = ConfigError_dialogText(last)
	testing.expect(t, strings.contains(shown, "\n\nHayChat left these where they are:\n- "), shown)
	testing.expect_value(t, strings.count(shown, "\n- "), PROFILE_LEFT_SHOWN_MAX + 1)
	more := fmt.tprintf("\n- and %d more\n\n", PROFILE_REST_MAX + 2 - PROFILE_LEFT_SHOWN_MAX)
	testing.expect(t, strings.contains(shown, more), shown)
}

// A start on a profile that is being deleted makes no account, and the next one a new one.
@(test)
testAStartFinishesADeletionAndLoadsNothing :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_delete_start")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	alice := accountTestProfile(dir)
	defer Config_deinit(&alice)
	keyBackupTestAddCache(dir, alice, "mark")
	// As after a crash that left the messages: a profile without a config.
	testing.expect_value(t, profileDeleteBegin(dir, alice.public_key), nil)
	configTestRemovePathIfExists(keyBackupTestJoin(dir, "config.json"))

	config, err := keyBackupTestTryLoadConfig(t, dir)
	defer ConfigError_deinit(&err)
	testing.expect_value(t, err.kind, ConfigErrorKind.Deleted)
	testing.expect_value(t, ConfigError_failure(err), "ProfileDeleted")
	testing.expect(t, len(config.public_key) == 0 && len(config.servers) == 0)
	Config_deinit(&config)
	left := os.exists(dir) ? profileFiles(dir) : nil
	testing.expect(t, len(left) == 0, fmt.tprintf("expected nothing left, got %v", left))
	for line in strings.split_lines(ConfigError_dialogText(err), context.temp_allocator) {
		testing.expectf(t, len(line) <= CONFIG_ERROR_DIALOG_COLUMNS, "too long: %s", line)
	}

	fresh := keyBackupTestLoadConfig(t, dir)
	defer Config_deinit(&fresh)
	testing.expect(t, len(fresh.public_key) > 0 && fresh.public_key != alice.public_key)
}
