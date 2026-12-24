package server

import "../common"
import "core:fmt"
import "core:os"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"

// #337: an order to delete files reaches the storage worker whenever the database answers, also
// before the storage thread runs for the first time and while it is being restarted. The storage
// thread is the real one (storageServerLoop) on a temporary directory; the database is answered by
// hand.

@(private = "file")
ORDERS_TEST_TIMEOUT :: 20 * time.Second

@(private = "file")
OrdersTest :: struct {
	h:      RouterTestHarness,
	dir:    string,
	worker: StorageWorker, // Only for the paths
	thread: ^thread.Thread, // nil while the storage thread is down
}

@(private = "file")
ordersTestInit :: proc(test: ^OrdersTest) {
	// The helper allocates its path's pieces; they live on the temp allocator.
	allocator := context.allocator
	context.allocator = context.temp_allocator
	test.dir = routerTestCreateTempDir("haychat_storage_orders")
	context.allocator = allocator
	for name in ([]string{ATTACHMENT_INCOMING_DIR_NAME, ATTACHMENT_BLOBS_DIR_NAME}) {
		made := os.make_directory(fmt.tprintf("%s/%s", test.dir, name))
		assert(made == nil, "expected the blob directory layout")
	}
	test.worker = StorageWorker_init(test.dir)
	test.h = routerTestHarness_init()
	config := test.h.pm.config
	config.attachmentsEnabled = true
	config.attachmentPendingHours = DEFAULT_ATTACHMENT_PENDING_HOURS
	config.attachmentDir = test.dir
	// As in a server that just started: the storage thread has not registered its endpoint.
	config.storageFd = 0
}

@(private = "file")
ordersTestDeinit :: proc(test: ^OrdersTest) {
	if test.thread != nil {
		ordersTestStopStorage(test)
	}
	routerTestHarness_deinit(&test.h)
	StorageWorker_deinit(&test.worker)
	os.remove_all(test.dir)
}

@(private = "file")
ordersTestStartStorage :: proc(test: ^OrdersTest) {
	test.thread = thread.create_and_start_with_poly_data(&test.h.pm, storageServerLoop, context)
	assert(test.thread != nil, "expected the storage thread to start")
}

// Stops the storage thread as a restart does. It has done everything that was queued before.
@(private = "file")
ordersTestStopStorage :: proc(test: ^OrdersTest) {
	start := time.tick_now()
	for sync.atomic_load(&test.h.pm.config.storageFd) == 0 {
		assert(time.tick_since(start) < ORDERS_TEST_TIMEOUT, "expected the thread to register")
		time.sleep(time.Millisecond)
	}
	ProcessManager_signalProcess(&test.h.pm, .Storage, ProcessRestart{})
	thread.join(test.thread)
	thread.destroy(test.thread)
	test.thread = nil
}

// A finished blob's file, two hours old: old enough for the startup scan. The path is
// temp-allocated.
@(private = "file")
ordersTestFile :: proc(test: ^OrdersTest, blobId: common.AttachmentBlobID) -> string {
	owned := storageBlobPath(&test.worker, blobId)
	defer delete(owned)
	path := fmt.tprint(owned)
	_ = os.make_directory(
		fmt.tprintf("%s/%s/%02x", test.dir, ATTACHMENT_BLOBS_DIR_NAME, blobId[0]),
	)
	written := os.write_entire_file_from_bytes(path, transmute([]u8)string("a blob"))
	assert(written == nil, "expected a blob file written")
	old := time.time_add(time.now(), -2 * time.Hour)
	assert(os.change_times(path, old, old) == nil, "expected the file made older")
	return path
}

// The router's next database request, which is action. Returns its request ID.
@(private = "file")
ordersTestQuery :: proc(
	test: ^OrdersTest,
	action: common.DatabaseAttachmentAction,
	loc := #caller_location,
) -> u64 {
	query := routerPollDatabaseQuery(&test.h)
	defer IPC__database_query_request_deinit(query.request)
	request, ok := query.request.(common.DatabaseAttachmentRequest)
	assert(ok && request.action == action, fmt.tprintf("expected %v, got %v", action, request), loc)
	return query.request_id
}

@(private = "file")
ordersTestAnswer :: proc(
	test: ^OrdersTest,
	requestID: u64,
	action: common.DatabaseAttachmentAction,
	blobIDs: ..common.AttachmentBlobID,
) {
	blobs := make([dynamic]common.DatabaseAttachmentBlob, 0, len(blobIDs))
	for blobId in blobIDs {
		append(&blobs, common.DatabaseAttachmentBlob{blobId = blobId, state = .Bound})
	}
	MainRouterState_handleDatabaseResult(
		&test.h.pm,
		&test.h.state,
		requestID,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseAttachmentResult {
				action = action,
				outcome = .Applied,
				blobs = blobs,
			},
		},
	)
}

// Gives the router the storage worker's answers until none is owed.
@(private = "file")
ordersTestSettle :: proc(test: ^OrdersTest, loc := #caller_location) {
	start := time.tick_now()
	mainFd := test.h.pm.config.mainFd
	for len(test.h.state.attachments.pending) > 0 {
		assert(
			time.tick_since(start) < ORDERS_TEST_TIMEOUT,
			fmt.tprintf("expected an answer to %v", test.h.state.attachments.pending),
			loc,
		)
		message, err := IPC_Client_poll(mainFd)
		if err != nil {
			IPC_Client_wait(mainFd, 10 * time.Millisecond)
			continue
		}
		response, ok := message.(StorageResponse)
		assert(ok, fmt.tprintf("expected a StorageResponse, got %v", message), loc)
		MainRouterState_handleStorageResponse(&test.h.pm, &test.h.state, response)
	}
}

// The database answers the startup sweep and the tombstone pass before the storage thread is
// there. Both orders are done and answered once it is, and the startup scan does not take the files
// of the swept rows for orphans, which would look like a wrong restore order (#131).
@(test)
testRouterStorageOrdersBeforeTheThreadIsUp :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	test: OrdersTest
	ordersTestInit(&test)
	defer ordersTestDeinit(&test)
	kept := common.AttachmentBlobID{0 = 0x01}
	removed := common.AttachmentBlobID{0 = 0x02}
	keptPath := ordersTestFile(&test, kept)
	removedPath := ordersTestFile(&test, removed)
	swept: [ATTACHMENT_ORPHAN_PURGE_FLOOR + 1]common.AttachmentBlobID
	sweptPaths: [len(swept)]string
	for &blobId, index in swept {
		blobId = common.AttachmentBlobID{0 = 0x03, 1 = u8(index)}
		sweptPaths[index] = ordersTestFile(&test, blobId)
	}

	MainRouterState_attachmentsTick(&test.h.pm, &test.h.state, time.tick_now())
	sweep := ordersTestQuery(&test, .Sweep)
	tombstones := ordersTestQuery(&test, .TombstoneFiles)
	ordersTestAnswer(&test, sweep, .Sweep, ..swept[:])
	ordersTestAnswer(&test, tombstones, .TombstoneFiles, removed)
	// Another tick of the main loop before the thread registers.
	MainRouterState_attachmentsTick(&test.h.pm, &test.h.state, time.tick_now())
	assert(os.exists(sweptPaths[0]), "expected the storage thread not to run yet")

	ordersTestStartStorage(&test)
	ordersTestSettle(&test)
	for path in sweptPaths {
		assert(!os.exists(path), "expected the files of the swept rows deleted")
	}
	assert(!os.exists(removedPath), "expected the removed attachment's file deleted")
	ordersTestAnswer(&test, ordersTestQuery(&test, .Known), .Known, kept)
	ordersTestSettle(&test)
	stats := test.h.state.attachments.stats
	// The one is the removed attachment's, which the scan listed before it was deleted.
	assert(
		stats.orphansFound == 1 && stats.orphansKept == 0,
		fmt.tprintf("expected no swept file among the orphans, got %v", stats),
	)
	assert(os.exists(keptPath), "expected the file with a row to stay")
}

// The storage thread stops between the rows and the files: one order was sent just before the
// router noticed, the other while the thread was down. The next thread does both.
@(test)
testRouterStorageOrdersSurviveARestart :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	test: OrdersTest
	ordersTestInit(&test)
	defer ordersTestDeinit(&test)
	swept := common.AttachmentBlobID{0 = 0x01}
	removed := common.AttachmentBlobID{0 = 0x02}
	kept := common.AttachmentBlobID{0 = 0x03}
	sweptPath := ordersTestFile(&test, swept)
	removedPath := ordersTestFile(&test, removed)
	keptPath := ordersTestFile(&test, kept)

	ordersTestStartStorage(&test)
	MainRouterState_attachmentsTick(&test.h.pm, &test.h.state, time.tick_now())
	sweep := ordersTestQuery(&test, .Sweep)
	tombstones := ordersTestQuery(&test, .TombstoneFiles)
	ordersTestStopStorage(&test)
	ordersTestAnswer(&test, tombstones, .TombstoneFiles, removed)
	MainRouterState_prepareForProcessStop(
		&test.h.pm,
		&test.h.state,
		.Storage,
		"storage service restarted",
	)
	assert(len(test.h.state.attachments.pending) == 0, "expected no answer waited for")
	ordersTestAnswer(&test, sweep, .Sweep, swept)
	assert(os.exists(sweptPath) && os.exists(removedPath), "expected no storage thread")

	ordersTestStartStorage(&test)
	// The sweep's order was sent last, so its answer comes after the other's, which nobody waits
	// for any more.
	ordersTestSettle(&test)
	assert(!os.exists(removedPath), "expected the order from before the restart done")
	assert(!os.exists(sweptPath), "expected the order from during the restart done")
	assert(os.exists(keptPath), "expected the other file to stay")
}
