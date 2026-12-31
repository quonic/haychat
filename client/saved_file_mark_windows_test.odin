#+build windows
package client

import "../common"
import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// #352 and #380 on a real Windows (docs/windows-vm.md): the worker marks a part file before it
// writes it, so the mark has to outlive the writes and the rename. The file it replaces has a
// longer mark of its own, and so has a part file that a client left which was killed: nothing of
// either stays. A name that Windows opens only in its long form is saved and marked too, on the
// disk and on a share, for which HAYCHAT_TEST_SHARE names a folder \\HOST\NAME that this test may
// write to (without one: only the disk).
@(test)
testSavedFileKeepsItsMark :: proc(t: ^testing.T) {
	network := new(ClientNetworkWorker) // only its lock
	defer free(network)
	worker := ClientTransferWorker_start(network, nil)
	defer ClientTransferWorker_stop(worker)

	folder := configTestCreateTempDir("haychat_saved_file_mark")
	defer configTestRemovePathIfExists(folder)
	local := strings.concatenate({folder, `\`}, context.temp_allocator)
	testExpectSavedWithMark(t, worker, local, local, "program.exe")
	testExpectSavedWithMark(t, worker, local, local, testLongName(230))
	share := os.get_env("HAYCHAT_TEST_SHARE", context.temp_allocator)
	if share == "" {
		fmt.println("[Info] HAYCHAT_TEST_SHARE is not set: no share tested")
		return
	}
	host := share[len(`\\`):]
	plain := strings.concatenate({share, `\`}, context.temp_allocator)
	long := strings.concatenate({`\\?\UNC\`, host, `\`}, context.temp_allocator)
	slashes, _ := strings.replace_all(plain, `\`, "/", context.temp_allocator)
	testExpectSavedWithMark(t, worker, plain, long, "program.exe")
	// How long the file's own name is when its whole name has 260 characters.
	limit := 260 - len(plain)
	for given in ([]string{plain, slashes}) {
		// Around the limits of the part file's mark, the part file and the file: the first of each
		// that is too long has 260.
		for length in ([]int{230, 238, 239, 244, 245, 254, 255, 256, 259, 260, 265}) {
			name := testLongName(limit - 260 + length)
			testExpectSavedWithMark(t, worker, given, long, name)
		}
	}

	// In a folder, with what Windows takes out of a name only while it is not in its long form.
	deep := testLongName(200)
	deepLong := strings.concatenate({long, deep, `\`}, context.temp_allocator)
	deepFolder := strings.concatenate({plain, deep}, context.temp_allocator)
	assert(os.make_directory(deepFolder) == nil, "expected a folder on the share")
	defer os.remove(deepFolder)
	doubled, _ := strings.replace_all(host, `\`, `\\`, context.temp_allocator)
	for given in ([]string {
			strings.concatenate({`\\`, doubled, `\`, deep, `\`}, context.temp_allocator),
			strings.concatenate({deepFolder, `\`}, context.temp_allocator),
			strings.concatenate({plain, `.\\`, deep, `\/.\`}, context.temp_allocator),
		}) {
		testExpectSavedWithMark(t, worker, given, deepLong, testLongName(200))
	}
	// Characters of two UTF-16 units and four bytes.
	wide := strings.repeat("😀", 100, context.temp_allocator)
	testExpectSavedWithMark(t, worker, plain, long, wide)

	// A folder in the file's place: the save fails and its part file goes.
	blocked := strings.concatenate({long, testLongName(limit)}, context.temp_allocator)
	assert(os.make_directory(blocked) == nil, "expected a folder in the file's place")
	defer os.remove(blocked)
	path := strings.concatenate({plain, testLongName(limit)}, context.temp_allocator)
	message := testSave(worker, path, {1, 2, 3})
	testing.expect_value(t, message, "cannot save the file: a folder has this name")
	part := strings.concatenate({blocked, ".part"}, context.temp_allocator)
	testing.expect(t, !os.exists(part), "expected no part file left")
}

@(private = "file")
testLongName :: proc(length: int) -> string {
	return strings.repeat("n", length, context.temp_allocator)
}

// Has the worker save content at path. Returns why it did not (temp), or "".
@(private = "file")
testSave :: proc(
	worker: ^ClientTransferWorker,
	path: string,
	content: []u8,
	loc := #caller_location,
) -> string {
	expect := ClientTransferExpect {
		storedSize = u64(len(content)),
	}
	digest: sha2.Context_256
	sha2.init_256(&digest)
	sha2.update(&digest, content)
	sha2.final(&digest, expect.sha256[:])
	blobId := common.AttachmentBlobID {
		0 = 1,
	}
	id := ClientTransferWorker_write(worker, 1, blobId, path, expect, content)
	start := time.tick_now()
	for {
		event, ok := ClientTransferWorker_popEvent(worker)
		if ok {
			defer ClientTransferEvent_deinit(&event)
			if event.id == id && event.kind != .Progress {
				if event.kind == .Done {
					return ""
				}
				return strings.clone(event.message, context.temp_allocator)
			}
		}
		assert(time.tick_since(start) < 30 * time.Second, "expected an end of the save", loc)
		time.sleep(time.Millisecond)
	}
}

// Saves name in the folder that is given to the worker as given, and looks at it in the same folder
// as known: a name that core:os opens at any length. Both end with a separator.
@(private = "file")
testExpectSavedWithMark :: proc(
	t: ^testing.T,
	worker: ^ClientTransferWorker,
	given, known, name: string,
	loc := #caller_location,
) {
	MARK_STREAM :: ":Zone.Identifier"
	asked := strings.concatenate({given, name}, context.temp_allocator)
	path := strings.concatenate({known, name}, context.temp_allocator)
	part := strings.concatenate({path, ".part"}, context.temp_allocator)
	defer os.remove(path)
	olderBytes := strings.repeat("older ", 100, context.temp_allocator)
	for older in ([]string{path, part}) {
		stream := strings.concatenate({older, MARK_STREAM}, context.temp_allocator)
		fileErr := os.write_entire_file(older, olderBytes)
		markErr := os.write_entire_file(stream, olderBytes)
		testing.expect(t, fileErr == nil && markErr == nil, "expected a marked file", loc = loc)
	}

	content := make([]u8, 200_000, context.temp_allocator)
	for &value, index in content {
		value = u8(index % 251)
	}
	if message := testSave(worker, asked, content, loc); message != "" {
		testing.expectf(t, false, "a name of %d bytes: %s", len(asked), message, loc = loc)
		os.remove(part)
		return
	}
	saved, savedErr := os.read_entire_file(path, context.temp_allocator)
	same := savedErr == nil && string(saved) == string(content)
	testing.expect(t, same, "expected its bytes", loc = loc)
	mark, markErr := os.read_entire_file(
		strings.concatenate({path, MARK_STREAM}, context.temp_allocator),
		context.temp_allocator,
	)
	testing.expectf(
		t,
		markErr == nil && string(mark) == SAVED_FILE_MARK,
		"expected only our mark on a name of %d bytes, got %q, %v",
		len(asked),
		string(mark),
		markErr,
		loc = loc,
	)
	testing.expect(t, !os.exists(part), "expected no part file left", loc = loc)
}
