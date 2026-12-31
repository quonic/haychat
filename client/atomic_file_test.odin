package client

import "core:fmt"
import "core:os"
import "core:slice"
import "core:testing"

// How files are written (atomic_file.odin). What an import does with it is tested in
// key_backup_profile_test.odin.

@(private = "file", thread_local)
failingStep: FileWriteStep

@(private = "file")
failAtStep :: proc(step: FileWriteStep, path: string) -> bool {
	return step == failingStep
}

// Whichever step fails, the old file is still there, whole, and nothing else is. That includes
// the mode: a file that might be readable by others is not written.
@(test)
testAtomicFileFailures :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc_atomic_failures")
	defer configTestRemovePathIfExists(root)
	path := keyBackupTestJoin(root, "config.json")
	assert(os.write_entire_file(path, "old") == nil, "expected the old file")
	defer fileWriteTestHook = nil
	for step in FileWriteStep {
		if step == .SyncDirectory || step == .Delete {
			continue // the caller's, and no part of a write
		}
		failingStep = step
		fileWriteTestHook = failAtStep
		err := writeFileAtomically(path, transmute([]u8)string("new"), {.Flush})
		testing.expectf(t, err != nil, "%v: expected an error", step)
		testing.expect_value(t, string(keyBackupTestReadFile(path)), "old")
		testing.expect_value(t, len(keyBackupTestNames(root)), 1)
	}
	fileWriteTestHook = nil
	err := writeFileAtomically(path, transmute([]u8)string("new"))
	testing.expect_value(t, err, nil)
	testing.expect_value(t, string(keyBackupTestReadFile(path)), "new")
	testing.expect_value(t, len(keyBackupTestNames(root)), 1)
	when ODIN_OS == .Linux {
		info, _ := os.stat(path, context.temp_allocator)
		testing.expect_value(t, info.mode, os.perm(0o600))
	}
	missing := keyBackupTestJoin(root, "missing", "config.json")
	testing.expect(t, writeFileAtomically(missing, nil) != nil, "expected no directory made")
	// As long as a name may be: the temporary file's must not be longer.
	long := keyBackupTestJoin(root, fmt.tprintf("%0*d", 255, 0))
	testing.expect_value(t, writeFileAtomically(long, nil), nil)
}

// Nothing that lies where a file is to be written is followed or reused: not under the name the
// temporary file used to have, not where a new file is created, and not at the target.
@(test)
testAtomicFilePlantedLinks :: proc(t: ^testing.T) {
	when ODIN_OS == .Linux {
		root := configTestCreateTempDir("hc_atomic_links")
		defer configTestRemovePathIfExists(root)
		victim := keyBackupTestJoin(root, "victim")
		assert(os.write_entire_file(victim, "precious") == nil, "expected the victim")
		path := keyBackupTestJoin(root, "k.hckeys")
		link := fmt.tprintf("%s.tmp", path)
		assert(os.symlink(victim, link) == nil, "expected a link")
		assert(os.symlink(victim, path) == nil, "expected a link")
		testing.expect_value(t, writeFileAtomically(path, transmute([]u8)string("new")), nil)
		testing.expect_value(t, string(keyBackupTestReadFile(victim)), "precious")
		testing.expect_value(t, string(keyBackupTestReadFile(path)), "new")

		for existing in ([]string{link, victim, keyBackupTestJoin(root, "dangling")}) {
			if existing != link && existing != victim {
				target := keyBackupTestJoin(root, "not made")
				assert(os.symlink(target, existing) == nil, "expected a link")
			}
			file, err := createNewFile(existing)
			testing.expect_value(t, err, os.Error(os.General_Error.Exist))
			testing.expect(t, file == nil, "expected no file")
		}
		testing.expect_value(t, string(keyBackupTestReadFile(victim)), "precious")
		testing.expect(t, !os.exists(keyBackupTestJoin(root, "not made")), "expected none made")
	}
}

// A directory that is there already is never taken for one that was made.
@(test)
testMakeNewDirectory :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc_new_directory")
	defer configTestRemovePathIfExists(root)
	path := keyBackupTestJoin(root, "new")
	testing.expect_value(t, makeNewDirectory(path), nil)
	testing.expect(t, os.is_dir(path), "expected a directory")
	when ODIN_OS == .Linux {
		info, _ := os.stat(path, context.temp_allocator)
		testing.expect_value(t, info.mode, os.perm(0o700))
		link := keyBackupTestJoin(root, "link")
		assert(os.symlink(path, link) == nil, "expected a link")
		testing.expect_value(t, makeNewDirectory(link), os.Error(os.General_Error.Exist))
	}
	testing.expect_value(t, makeNewDirectory(path), os.Error(os.General_Error.Exist))
	missing := keyBackupTestJoin(root, "missing", "new")
	testing.expect_value(t, makeNewDirectory(missing), os.Error(os.General_Error.Not_Exist))
}

// What a crash left does not keep the profile from being saved, and is gone after the next
// start that has the profile to itself. Nobody else's files are.
@(test)
testAtomicFileLeftovers :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc_atomic_leftovers")
	defer configTestRemovePathIfExists(root)
	dir := keyBackupTestJoin(root, "alice")
	config := keyBackupTestProfile(dir, "Alice", "home server")
	defer Config_deinit(&config)
	keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
	store := keyBackupTestNames(keys)[0]
	ours := []string {
		keyBackupTestJoin(dir, "config.json.tmp"), // from before the names were random
		keyBackupTestJoin(dir, "haychat-0123456789abcdef0123456789abcdef.tmp"),
		keyBackupTestJoin(keys, fmt.tprintf("%s.tmp", store)),
		keyBackupTestJoin(keys, "haychat-ffffffffffffffffffffffffffffffff.tmp"),
	}
	others := []string {
		keyBackupTestJoin(dir, "haychat-notes.tmp"),
		keyBackupTestJoin(dir, "0123456789abcdef0123456789abcdef.tmp"),
		keyBackupTestJoin(dir, "haychat-0123456789abcdef0123456789abcdef"),
		// Capitals are not ours. Not the name of one above in capitals: on Windows that is one
		// file.
		keyBackupTestJoin(dir, "haychat-A123456789ABCDEF0123456789abcdef.tmp"),
		keyBackupTestJoin(dir, "other.json.tmp"),
		keyBackupTestJoin(keys, "notes.tmp"),
	}
	for path in ours {
		assert(os.write_entire_file(path, "{\"private_key") == nil, "expected a leftover")
	}
	for path in others {
		assert(os.write_entire_file(path, "x") == nil, "expected a file")
	}
	// No write makes a directory, whatever it is called.
	directory := keyBackupTestJoin(dir, "haychat-00000000000000000000000000000000.tmp")
	assert(os.make_directory(directory) == nil, "expected a directory")
	path := keyBackupTestJoin(dir, "config.json")
	assert(writeConfigFile(path, config), "expected the config saved beside them")
	before := keyBackupTestReadFile(path)

	loaded := keyBackupTestLoadConfig(t, dir, locked = false)
	Config_deinit(&loaded)
	for leftover in ours {
		testing.expect(t, os.exists(leftover), "expected another client's file left alone")
	}
	loaded = keyBackupTestLoadConfig(t, dir)
	defer Config_deinit(&loaded)
	for leftover in ours {
		testing.expectf(t, !os.exists(leftover), "%s: expected it deleted", leftover)
	}
	for file in others {
		testing.expectf(t, os.exists(file), "%s: expected it left alone", file)
	}
	testing.expect(t, os.exists(directory), "expected the directory left alone")
	testing.expect_value(t, loaded.private_key, config.private_key)
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected no other change")
}
