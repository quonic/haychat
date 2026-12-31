package client

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Deleting everything in a profile (#86 MD6, delete_profile.odin): what goes, what stays, and what
// a crash in the middle leaves.

@(private = "file")
RANDOM :: "0123456789abcdef0123456789abcdef"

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
	"keys/abc.json",
	"keys/own-messages.dat",
	"keys.import-" + RANDOM + "/abc.json",
	"keys.old-" + RANDOM + "/abc.json",
	"cache/server/d2.hcmsgs",
	"cache/server/deeper/r1.hcmsgs",
	"cache.import-" + RANDOM + "/server/d2.hcmsgs",
	"cache.old-" + RANDOM + "/server/d2.hcmsgs",
}

// Names that look alike but were given by somebody.
@(private = "file", rodata)
FOREIGN := [?]string {
	"account.dat.kept-old",
	"config.json.bak",
	"haychat-notes.tmp",
	"keys.bak/abc.json",
	"notes.txt",
	"raise-me",
	"storage.key.damaged-",
}

@(private = "file")
write :: proc(parts: ..string) {
	path := keyBackupTestJoin(..parts)
	slash := strings.last_index_byte(path, '/')
	err := os.make_directory_all(path[:slash])
	assert(err == nil || err == .Exist, "expected the directory made")
	assert(os.write_entire_file(path, "secret") == nil, "expected the file written")
}

@(private = "file")
makeProfile :: proc(root: string, others := false) -> (dir: string) {
	dir = keyBackupTestJoin(root, "profile")
	for name in OURS {
		write(dir, name)
	}
	if others {
		for name in FOREIGN {
			write(dir, name)
		}
	}
	return dir
}

@(private = "file")
begin :: proc(t: ^testing.T, dir: string, loc := #caller_location) {
	testing.expect_value(t, profileDeleteBegin(dir), nil, loc)
	testing.expect(t, profileDeleteIsBegun(dir), "expected the mark", loc = loc)
}

// HayChat's own files go, with the directory. Another profile beside it is not touched.
@(test)
testDeletingAProfileLeavesNothing :: proc(t: ^testing.T) {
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
	root := configTestCreateTempDir("hc86_delete_foreign")
	defer configTestRemovePathIfExists(root)
	dir := makeProfile(root, others = true)
	begin(t, dir)
	deletion := profileDelete(dir)
	defer ProfileDeletion_deinit(&deletion)
	testing.expect(t, !deletion.failed)
	expected := make([dynamic]string, context.temp_allocator)
	for name in FOREIGN {
		append(&expected, strings.split(name, "/", context.temp_allocator)[0])
	}
	left := keyBackupTestNames(dir)
	testing.expectf(t, slice.equal(left, expected[:]), "got %v", left)
	for rest, index in deletion.rest {
		testing.expect_value(t, rest.kind, ProfileRestKind.NotOurs)
		testing.expect_value(t, rest.path, joinPathTemp(dir, expected[index]))
	}
	testing.expect_value(t, len(deletion.rest), len(expected))
}

@(private = "file")
joinPathTemp :: proc(dir, name: string) -> string {
	path := joinPath(dir, name)
	defer delete(path)
	return strings.clone(path, context.temp_allocator)
}

// A link in the profile goes, wherever it is, and what it leads to stays and is named: also when it
// has the name of one of HayChat's own directories, as somebody has it who keeps the messages on
// another disk.
@(test)
testDeletingAProfileFollowsNoLink :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_delete_links")
	defer configTestRemovePathIfExists(root)
	dir := makeProfile(root)
	outside := keyBackupTestJoin(root, "outside")
	write(outside, "cache", "letter.txt")
	write(outside, "keys", "abc.json")
	configTestRemovePathIfExists(keyBackupTestJoin(dir, "cache"))
	links := [?][2]string {
		{keyBackupTestJoin(outside, "cache"), keyBackupTestJoin(dir, "cache")},
		{keyBackupTestJoin(outside, "keys"), keyBackupTestJoin(dir, "keys", "more")},
		{keyBackupTestJoin(outside, "keys"), keyBackupTestJoin(dir, "keys.old-" + RANDOM, "x")},
	}
	for link in links {
		assert(keyBackupTestLinkDirectory(link[0], link[1]), "expected a link")
	}
	expected := len(links)
	when ODIN_OS != .Windows {
		// Windows lets only administrators make these.
		letter := keyBackupTestJoin(outside, "cache", "letter.txt")
		configTestRemovePathIfExists(keyBackupTestJoin(dir, "config.json"))
		more := [?][2]string {
			{letter, keyBackupTestJoin(dir, "config.json")},
			{"/nowhere", keyBackupTestJoin(dir, "keys", "nowhere")},
			// A directory that contains itself.
			{dir, keyBackupTestJoin(dir, "keys", "round")},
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
	for name in ([]string{"cache/letter.txt", "keys/abc.json"}) {
		path := keyBackupTestJoin(outside, name)
		testing.expect_value(t, string(keyBackupTestReadFile(path)), "secret")
	}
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
	root := configTestCreateTempDir("hc86_delete_crash")
	defer configTestRemovePathIfExists(root)
	defer fileWriteTestHook = nil
	ended := false
	for steps := 0; !ended; steps += 1 {
		assert(steps < 200, "expected an end")
		dir := makeProfile(root)
		all := len(profileFiles(dir))
		stepsLeft = steps
		fileWriteTestHook = dies
		deletion: ProfileDeletion
		isBegun := profileDeleteBegin(dir) == nil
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
		// Only the lock can be left without the mark, and the lock is no profile.
		isGone := len(left) == 0 || slice.equal(left, []string{"haychat.lock"})
		testing.expectf(t, profileDeleteIsBegun(dir) != isGone, "%d: %v", steps, left)
		err := profileDeleteFinish(dir)
		defer ConfigError_deinit(&err)
		testing.expect_value(t, err.kind, ConfigErrorKind.None if isGone else .Deleted)
		testing.expectf(t, isGone || !os.exists(dir), "%d: %v", steps, profileFiles(dir))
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

// One file that cannot be deleted is named, and the rest goes all the same. The mark stays until it
// is gone too, so HayChat does not start on it.
@(test)
testAFileThatCannotBeDeletedIsNamed :: proc(t: ^testing.T) {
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
	expected := []string{"cache.old-" + RANDOM + "/server/d2.hcmsgs", "delete-everything", "haychat.lock"}
	left := profileFiles(dir)
	testing.expectf(t, slice.equal(left, expected), "got %v", left)

	fileWriteTestHook = nil
	last := profileDeleteFinish(dir)
	defer ConfigError_deinit(&last)
	testing.expect_value(t, last.kind, ConfigErrorKind.Deleted)
	testing.expect(t, !os.exists(dir))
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
	begin(t, dir)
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
