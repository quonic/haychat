#+build windows
package client

import "../common"
import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// #352 on a real Windows (docs/windows-vm.md): the worker marks a part file before it writes it, so
// the mark has to outlive the writes and the rename. The file it replaces has a longer mark of its
// own, and so has a part file that a client left which was killed: nothing of either stays. A name
// that Windows opens only in its long form is marked too, on the disk and on a share, for which
// HAYCHAT_TEST_SHARE names a folder that this test may write to (without one: only the disk).
@(test)
testSavedFileKeepsItsMark :: proc(t: ^testing.T) {
	network := new(ClientNetworkWorker) // only its lock
	defer free(network)
	worker := ClientTransferWorker_start(network, nil)
	defer ClientTransferWorker_stop(worker)

	folder := configTestCreateTempDir("haychat_saved_file_mark")
	defer configTestRemovePathIfExists(folder)
	testExpectSavedWithMark(t, worker, folder, "program.exe")
	testExpectSavedWithMark(t, worker, folder, strings.repeat("n", 230, context.temp_allocator))
	share := os.get_env("HAYCHAT_TEST_SHARE", context.temp_allocator)
	if share == "" {
		fmt.println("[Info] HAYCHAT_TEST_SHARE is not set: no share tested")
		return
	}
	testExpectSavedWithMark(t, worker, share, "program.exe")
	// The part file's name has 259 characters, the longest that opens as it is.
	length := 259 - len(share) - len(`\`) - len(".part")
	testExpectSavedWithMark(t, worker, share, strings.repeat("n", length, context.temp_allocator))
}

@(private = "file")
testExpectSavedWithMark :: proc(
	t: ^testing.T,
	worker: ^ClientTransferWorker,
	folder, name: string,
	loc := #caller_location,
) {
	path := strings.concatenate({folder, `\`, name}, context.temp_allocator)
	part := strings.concatenate({path, ".part"}, context.temp_allocator)
	defer os.remove(path)
	olderBytes := strings.repeat("older ", 100, context.temp_allocator)
	for older in ([]string{path, part}) {
		stream := savedFileMarkStream(older)
		fileErr := os.write_entire_file(older, olderBytes)
		markErr := os.write_entire_file(stream, olderBytes)
		testing.expect(t, fileErr == nil && markErr == nil, "expected a marked file", loc = loc)
	}

	content := make([]u8, 200_000, context.temp_allocator)
	for &value, index in content {
		value = u8(index % 251)
	}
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
				testing.expectf(
					t,
					event.kind == .Done,
					"expected it saved: %s",
					event.message,
					loc = loc,
				)
				break
			}
		}
		assert(time.tick_since(start) < 30 * time.Second, "expected the file saved", loc)
		time.sleep(time.Millisecond)
	}
	saved, savedErr := os.read_entire_file(path, context.temp_allocator)
	same := savedErr == nil && string(saved) == string(content)
	testing.expect(t, same, "expected its bytes", loc = loc)
	mark, markErr := os.read_entire_file(savedFileMarkStream(path), context.temp_allocator)
	testing.expectf(
		t,
		markErr == nil && string(mark) == SAVED_FILE_MARK,
		"expected only our mark on a name of %d characters, got %q, %v",
		len(path),
		string(mark),
		markErr,
		loc = loc,
	)
	testing.expect(t, !os.exists(part), "expected no part file left", loc = loc)
}
