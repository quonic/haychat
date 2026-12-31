package client

import "core:os"
import "core:testing"
import "core:time"

// #407. With files that are really open: replace_file_windows_test.odin.

@(private = "file", thread_local)
triesMade: int
@(private = "file", thread_local)
triesToFail: int

@(private = "file")
blockedTry :: proc(from, to: string) -> (err: os.Error, again: bool) {
	triesMade += 1
	if triesMade <= triesToFail {
		return .Permission_Denied, true
	}
	return nil, false
}

@(private = "file")
finalTry :: proc(from, to: string) -> (err: os.Error, again: bool) {
	triesMade += 1
	return .Permission_Denied, false
}

@(test)
testReplaceFileTriesAgain :: proc(t: ^testing.T) {
	expectTries :: proc(
		t: ^testing.T,
		patience: ReplaceFilePatience,
		failures: int,
		saved: bool,
		tries: int,
		try: ReplaceFileProc = blockedTry,
		to := "to",
		loc := #caller_location,
	) {
		triesMade, triesToFail = 0, failures
		err := replaceFile("from", to, patience, try)
		testing.expect_value(t, err == nil, saved, loc)
		testing.expect_value(t, triesMade, tries, loc)
	}
	// The next test on this thread must be able to wait.
	replaceFileForgetWait()
	defer replaceFileForgetWait()
	// An error that stays so is not waited for, and does not use up the short wait.
	expectTries(t, .Long, 1, false, 1, finalTry)
	expectTries(t, .Short, 1, false, 1, finalTry)
	expectTries(t, .Short, 0, true, 1)
	expectTries(t, .Short, 4, true, 5)
	expectTries(t, .Long, 7, true, 8)
	expectTries(t, .Long, 100, false, 8)
	// In vain once: the short waits for this file pause, not the long ones nor those for others.
	expectTries(t, .Short, 100, false, 5)
	expectTries(t, .Short, 1, false, 1)
	for other in ([]string{"key store", "storage key", "conversation"}) {
		expectTries(t, .Short, 4, true, 5, to = other)
		expectTries(t, .Short, 100, false, 5, to = other)
	}
	for blocked in ([]string{"to", "key store", "storage key", "conversation"}) {
		expectTries(t, .Short, 1, false, 1, to = blocked)
	}
	// Once it was replaced, by either wait, the pause is over.
	expectTries(t, .Short, 0, true, 1)
	expectTries(t, .Short, 4, true, 5)
	expectTries(t, .Short, 1, false, 1, to = "key store")
	expectTries(t, .Long, 1, true, 2, to = "key store")
	expectTries(t, .Short, 4, true, 5, to = "key store")

	short, long: time.Duration
	for wait, index in REPLACE_FILE_WAITS {
		long += wait
		short += wait if index < REPLACE_FILE_SHORT_WAITS else 0
	}
	testing.expect(t, short < 100 * time.Millisecond, "too long for the window's thread")
	testing.expect(t, long < 500 * time.Millisecond, "too long for one save")
}

@(test)
testReplaceFile :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc_replace_file")
	defer configTestRemovePathIfExists(root)
	from := keyBackupTestJoin(root, "from")
	to := keyBackupTestJoin(root, "to")
	for _ in 0 ..< 2 {
		assert(os.write_entire_file(from, "new") == nil, "expected a file")
		testing.expect_value(t, replaceFile(from, to), nil)
		testing.expect_value(t, string(keyBackupTestReadFile(to)), "new")
		testing.expect(t, !os.exists(from), "expected it renamed")
	}
	folder := keyBackupTestJoin(root, "folder")
	assert(os.make_directory(folder) == nil, "expected a folder")
	start := time.tick_now()
	err := replaceFile(to, folder, .Long)
	testing.expect(t, err != nil, "expected an error")
	testing.expect(t, time.tick_since(start) < 100 * time.Millisecond, "expected no wait")
	testExpectString(t, replaceFileErrorText(folder, err), "a folder has this name", "the reason")
	testing.expect_value(t, string(keyBackupTestReadFile(to)), "new")
}
