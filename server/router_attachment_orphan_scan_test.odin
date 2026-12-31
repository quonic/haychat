package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

// The startup scan's guards against a wrong restore order (#131, router_attachments.odin
// attachmentOrphanGuard): the router runs the whole scan (StorageScan, Known, then
// StorageDeleteOrphans or nothing) against a real storage worker on a temporary directory, and
// the database is answered by hand.

@(private = "file")
orphanTestLater :: proc "contextless" () -> time.Time {
	return time.time_add(time.now(), 2 * time.Hour)
}

@(private = "file")
orphanTestPlenty :: proc(dir: string) -> (i64, bool) {
	_ = dir
	return 1 << 40, true
}

@(private = "file")
orphanTestBlob :: proc(index: int) -> common.AttachmentBlobID {
	blobId: common.AttachmentBlobID
	for &b in blobId {
		b = 0xAB
	}
	blobId[0] = u8(index >> 8)
	blobId[1] = u8(index)
	return blobId
}

@(private = "file")
orphanTestPollStorage :: proc(h: ^RouterTestHarness) -> (StorageCommand, bool) {
	msg, err := IPC_Client_poll(h.pm.config.storageEndpoint)
	if err != nil {
		return {}, false
	}
	command, ok := msg.(StorageCommand)
	assert(ok, fmt.tprintf("expected a StorageCommand, got %v", msg))
	return command, true
}

// Hands a router storage command to the worker and its answer back to the router.
@(private = "file")
orphanTestRunStorage :: proc(
	h: ^RouterTestHarness,
	worker: ^StorageWorker,
	command: StorageCommand,
) -> StorageResult {
	result, _ := StorageWorker_handle(worker, command.request)
	StorageRequest_deinit(command.request)
	return result
}

// The router's next storage command deletes the files of count blobs; the worker does it.
@(private = "file")
orphanTestDeleteBlobs :: proc(
	h: ^RouterTestHarness,
	worker: ^StorageWorker,
	count: int,
	loc := #caller_location,
) {
	command, sent := orphanTestPollStorage(h)
	request, isDelete := command.request.(StorageDeleteBlobs)
	assert(
		sent && isDelete && len(request.blobs) == count,
		fmt.tprintf("expected %d blobs' files deleted, got %v", count, command.request),
		loc,
	)
	StorageResult_deinit(orphanTestRunStorage(h, worker, command))
}

OrphanScanCase :: struct {
	files:      int, // blob files older than an hour
	rows:       int, // of them, the first ones with a Ready row
	tombstoned: int, // of them, the next ones, which the startup tombstone pass deletes meanwhile
	held:       int, // of them, the next ones, kept for a report (#316)
	removed:    int, // of them, the next ones, whose row is Removed and which no pass deletes
	swept:      int, // of them, the last ones whose rows the startup sweep deletes meanwhile
	tableEmpty: bool,
	allowPurge: bool,
}

OrphanScanOutcome :: struct {
	deleteSent: bool, // the router sent StorageDeleteOrphans
	deleted:    int, // orphans that request deleted
	removed:    int, // files of removed attachments that it deleted
	left:       int, // blob files left on disk
	kept:       u64, // AttachmentRouterStats.orphansKept
	found:      u64, // AttachmentRouterStats.orphansFound
}

// Answers the scan's next lookup as c says, and returns how many files it asked about.
@(private = "file")
orphanTestAnswerKnown :: proc(h: ^RouterTestHarness, c: OrphanScanCase) -> int {
	known := routerPollDatabaseQuery(h)
	defer IPC__database_query_request_deinit(known.request)
	request := known.request.(common.DatabaseAttachmentRequest)
	assert(request.action == .Known, fmt.tprintf("expected a lookup, got %v", request.action))
	rows := make([dynamic]common.DatabaseAttachmentBlob, 0, len(request.blobIds))
	firstHeld := c.rows + c.tombstoned
	for blobId in request.blobIds {
		index := int(blobId[0]) << 8 | int(blobId[1])
		if index < firstHeld + c.held + c.removed {
			row := common.DatabaseAttachmentBlob {
				blobId = blobId,
				state  = index < c.rows ? .Ready : .Removed,
				held   = index >= firstHeld && index < firstHeld + c.held,
			}
			append(&rows, row)
		}
	}
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		known.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseAttachmentResult {
				action = .Known,
				outcome = .Applied,
				blobs = rows,
				tableEmpty = c.tableEmpty,
			},
		},
	)
	return len(request.blobIds)
}

@(private = "file")
orphanTestRun :: proc(c: OrphanScanCase) -> OrphanScanOutcome {
	assert(
		c.rows + c.tombstoned + c.held + c.removed + c.swept <= c.files,
		"expected the parts among the files",
	)
	// The helper allocates its path pieces; they live on the temp allocator.
	allocator := context.allocator
	context.allocator = context.temp_allocator
	dir := routerTestCreateTempDir("haychat_orphan_scan")
	context.allocator = allocator
	defer os.remove_all(dir)
	for name in ([]string{ATTACHMENT_INCOMING_DIR_NAME, ATTACHMENT_BLOBS_DIR_NAME}) {
		sub := fmt.tprintf("%s/%s", dir, name)
		assert(os.make_directory(sub) == nil, "expected the blob directory layout")
	}
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = orphanTestPlenty
	paths := make([dynamic]string, 0, c.files)
	defer {
		for path in paths {
			delete(path)
		}
		delete(paths)
	}
	for index in 0 ..< c.files {
		blobId := orphanTestBlob(index)
		path := storageBlobPath(&worker, blobId)
		_ = os.make_directory(fmt.tprintf("%s/%s/%02x", dir, ATTACHMENT_BLOBS_DIR_NAME, blobId[0]))
		assert(
			os.write_entire_file_from_bytes(path, transmute([]u8)string("a blob")) == nil,
			"expected a blob file written",
		)
		append(&paths, path)
	}
	worker.now = orphanTestLater

	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.attachmentsEnabled = true
	h.pm.config.attachmentPendingHours = DEFAULT_ATTACHMENT_PENDING_HOURS
	h.pm.config.attachmentAllowOrphanPurge = c.allowPurge

	// The first tick starts the scan, the sweeper and the tombstone pass.
	MainRouterState_attachmentsTick(&h.pm, &h.state, time.tick_now())
	scanCommand, scanSent := orphanTestPollStorage(&h)
	_, isScan := scanCommand.request.(StorageScan)
	assert(scanSent && isScan, "expected the startup scan first")
	sweep := routerPollDatabaseQuery(&h)
	assert(sweep.request.(common.DatabaseAttachmentRequest).action == .Sweep, "expected a sweep")
	IPC__database_query_request_deinit(sweep.request)
	tombstones := routerPollDatabaseQuery(&h)
	assert(
		tombstones.request.(common.DatabaseAttachmentRequest).action == .TombstoneFiles,
		"expected the tombstone pass",
	)
	IPC__database_query_request_deinit(tombstones.request)
	// The worker scans before it sees the sweep's deletions, as on a real start.
	scanResult := orphanTestRunStorage(&h, &worker, scanCommand)

	// The sweep's answer arrives before the scan's: its rows are gone, then its files.
	swept := make([dynamic]common.DatabaseAttachmentBlob, 0, c.swept)
	for index in c.files - c.swept ..< c.files {
		blobID := orphanTestBlob(index)
		append(&swept, common.DatabaseAttachmentBlob{blobId = blobID, state = .Bound})
	}
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		sweep.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseAttachmentResult {
				action = .Sweep,
				outcome = .Applied,
				blobs = swept,
			},
		},
	)
	if c.swept > 0 {
		orphanTestDeleteBlobs(&h, &worker, c.swept)
	}
	// So does the tombstone pass's: its rows stay, its files go.
	removed := make([dynamic]common.DatabaseAttachmentBlob, 0, c.tombstoned)
	for index in c.rows ..< c.rows + c.tombstoned {
		append(
			&removed,
			common.DatabaseAttachmentBlob{blobId = orphanTestBlob(index), state = .Removed},
		)
	}
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		tombstones.request_id,
		common.DatabaseQueryResponse {
			success = true,
			result = common.DatabaseAttachmentResult {
				action = .TombstoneFiles,
				outcome = .Applied,
				blobs = removed,
			},
		},
	)
	if c.tombstoned > 0 {
		orphanTestDeleteBlobs(&h, &worker, c.tombstoned)
	}

	// Step by step, each step's files in batches (#134).
	command, sent := scanCommand, true
	scanned := 0
	for {
		files := len(scanResult.(StorageScanResult).files)
		scanned += files
		MainRouterState_handleStorageResponse(
			&h.pm,
			&h.state,
			StorageResponse{requestId = command.requestId, result = scanResult},
		)
		for lookedUp := 0; lookedUp < files; {
			count := orphanTestAnswerKnown(&h, c)
			assert(
				count == min(files - lookedUp, ATTACHMENT_KNOWN_BATCH),
				fmt.tprintf("expected a batch of the step's %d files, got %d", files, count),
			)
			lookedUp += count
		}
		routerTestExpectNoDatabaseQuery(&h, "expected no lookup past the step's files")
		command, sent = orphanTestPollStorage(&h)
		if _, isStep := command.request.(StorageScan); !sent || !isStep {
			break
		}
		scanResult = orphanTestRunStorage(&h, &worker, command)
	}
	assert(scanned == c.files, fmt.tprintf("expected %d files scanned, got %d", c.files, scanned))

	outcome: OrphanScanOutcome
	if sent {
		_, isOrphans := command.request.(StorageDeleteOrphans)
		assert(isOrphans, fmt.tprintf("expected StorageDeleteOrphans, got %v", command.request))
		outcome.deleteSent = true
		result := orphanTestRunStorage(&h, &worker, command)
		outcome.deleted = result.(StorageOrphansDeleted).deleted
		outcome.removed = result.(StorageOrphansDeleted).removed
		MainRouterState_handleStorageResponse(
			&h.pm,
			&h.state,
			StorageResponse{requestId = command.requestId, result = result},
		)
	}
	_, more := orphanTestPollStorage(&h)
	assert(!more, "expected no further storage command")
	for path in paths {
		if os.exists(path) {
			outcome.left += 1
		}
	}
	outcome.kept = h.state.attachments.stats.orphansKept
	outcome.found = h.state.attachments.stats.orphansFound
	assert(!h.state.attachments.scanPending, "expected the scan over")
	assert(len(h.state.attachments.scanSwept) == 0, "expected the swept blobs forgotten")
	return outcome
}

@(test)
testRouterOrphanScanKeepsEverythingWhenTheTableIsEmpty :: proc(t: ^testing.T) {
	routerTestLock(t)
	// Even a single file stays: an empty table beside files is a restore in the wrong order.
	for files in ([]int{1, 3, 40}) {
		outcome := orphanTestRun({files = files, tableEmpty = true})
		assert(
			!outcome.deleteSent && outcome.left == files && outcome.kept == u64(files),
			fmt.tprintf("expected all %d files kept with an empty table, got %v", files, outcome),
		)
		assert(outcome.found == 0, "expected no orphan counted as removed")
	}
}

@(test)
testRouterOrphanScanDeletesOrphansWithinTheFloor :: proc(t: ^testing.T) {
	routerTestLock(t)
	// 10 of 12 have no row, far over the share but within the floor: they go.
	outcome := orphanTestRun({files = 12, rows = 2})
	assert(
		outcome.deleteSent &&
		outcome.deleted == ATTACHMENT_ORPHAN_PURGE_FLOOR &&
		outcome.left == 2 &&
		outcome.kept == 0 &&
		outcome.found == u64(ATTACHMENT_ORPHAN_PURGE_FLOOR),
		fmt.tprintf("expected the 10 orphans deleted and 2 files left, got %v", outcome),
	)
	// One stray file beside one known file goes too.
	single := orphanTestRun({files = 2, rows = 1})
	assert(
		single.deleted == 1 && single.left == 1,
		fmt.tprintf("expected the one orphan deleted, got %v", single),
	)
}

@(test)
testRouterOrphanScanKeepsOrphansOverTheShareUnlessAllowed :: proc(t: ^testing.T) {
	routerTestLock(t)
	// 11 of 30 have no row: over the floor and over 10%.
	over := orphanTestRun({files = 30, rows = 19})
	assert(
		!over.deleteSent && over.left == 30 && over.kept == 11 && over.found == 0,
		fmt.tprintf("expected the 11 orphans kept, got %v", over),
	)
	allowed := orphanTestRun({files = 30, rows = 19, allowPurge = true})
	assert(
		allowed.deleteSent &&
		allowed.deleted == 11 &&
		allowed.left == 19 &&
		allowed.kept == 0 &&
		allowed.found == 11,
		fmt.tprintf("expected the override to delete the 11 orphans, got %v", allowed),
	)
	// The override lifts the empty-table guard too.
	empty := orphanTestRun({files = 5, tableEmpty = true, allowPurge = true})
	assert(
		empty.deleteSent && empty.deleted == 5 && empty.left == 0,
		fmt.tprintf("expected the override to empty the directory, got %v", empty),
	)
}

@(test)
testRouterOrphanScanDeletesAFewOrphansAmongManyFiles :: proc(t: ^testing.T) {
	routerTestLock(t)
	// 15 of 200: over the floor, within 10%.
	outcome := orphanTestRun({files = 200, rows = 185})
	assert(
		outcome.deleteSent && outcome.deleted == 15 && outcome.left == 185 && outcome.kept == 0,
		fmt.tprintf("expected the 15 orphans deleted, got %v", outcome),
	)
}

@(test)
testRouterOrphanScanDoesNotCountTheStartupSweepsFiles :: proc(t: ^testing.T) {
	routerTestLock(t)
	// The sweep deletes 12 of 30 rows while the scan runs: their files are the sweep's, not
	// orphans, so no guard trips and the scan deletes nothing itself.
	outcome := orphanTestRun({files = 30, rows = 18, swept = 12})
	assert(
		!outcome.deleteSent && outcome.left == 18 && outcome.kept == 0 && outcome.found == 0,
		fmt.tprintf("expected only the sweep's files gone and no warning, got %v", outcome),
	)
	// A real orphan beside the sweep's files still goes.
	mixed := orphanTestRun({files = 30, rows = 17, swept = 12})
	assert(
		mixed.deleteSent && mixed.deleted == 1 && mixed.left == 17 && mixed.kept == 0,
		fmt.tprintf("expected the one orphan deleted, got %v", mixed),
	)
}

@(test)
testRouterOrphanScanDoesNotCountTheTombstonePassesFiles :: proc(t: ^testing.T) {
	routerTestLock(t)
	// An operator removed 11 files in SQL while the server was down. They are the tombstone
	// pass's, so the one real orphan beside them goes and nothing looks like a bad restore.
	tombstoned := ATTACHMENT_ORPHAN_PURGE_FLOOR + 1
	outcome := orphanTestRun({files = tombstoned + 2, rows = 1, tombstoned = tombstoned})
	assert(
		outcome.deleteSent &&
		outcome.deleted == 1 &&
		outcome.left == 1 &&
		outcome.kept == 0 &&
		outcome.found == 1,
		fmt.tprintf("expected the one orphan deleted and no warning, got %v", outcome),
	)
	// Without one the scan deletes nothing itself, beside a sweep too.
	both := orphanTestRun({files = 30, rows = 7, tombstoned = 11, swept = 12})
	assert(
		!both.deleteSent && both.left == 7 && both.kept == 0 && both.found == 0,
		fmt.tprintf("expected only the two passes' files gone, got %v", both),
	)
	// They do not hide a wrong restore order: 11 other files without a row still stay.
	restore := orphanTestRun({files = 30, rows = 8, tombstoned = 11})
	assert(
		!restore.deleteSent && restore.left == 19 && restore.kept == 11 && restore.found == 0,
		fmt.tprintf("expected the 11 files without a row kept, got %v", restore),
	)
}

@(test)
testAttachmentOrphanGuardBoundsAndWarnings :: proc(t: ^testing.T) {
	_ = t
	assert(
		ATTACHMENT_ORPHAN_PURGE_MAX_SHARE_PERCENT == 10 && ATTACHMENT_ORPHAN_PURGE_FLOOR == 10,
		"expected the documented share (10%) and floor (10 files)",
	)
	cases := []struct {
		scanned, orphans: int,
		tableEmpty:       bool,
		allowPurge:       bool,
		expected:         AttachmentOrphanGuard,
	} {
		{0, 0, true, false, .Delete}, // nothing scanned: nothing to keep
		{5, 0, false, false, .Delete},
		{1, 1, true, false, .KeepEmptyTable},
		{1, 1, true, true, .Delete},
		{11, 11, false, false, .KeepOverShare},
		{11, 10, false, false, .Delete}, // the floor
		{110, 11, false, false, .Delete}, // exactly 10%
		{109, 11, false, false, .KeepOverShare}, // just over 10%
		{109, 11, false, true, .Delete},
	}
	for c in cases {
		guard := attachmentOrphanGuard(c.scanned, c.orphans, c.tableEmpty, c.allowPurge)
		assert(guard == c.expected, fmt.tprintf("expected %v for %v, got %v", c.expected, c, guard))
	}

	empty := attachmentOrphanGuardWarning(.KeepEmptyTable, 7, 7)
	defer delete(empty)
	share := attachmentOrphanGuardWarning(.KeepOverShare, 30, 11)
	defer delete(share)
	for warning in ([]string{empty, share}) {
		assert(
			strings.contains(warning, "deploy/README.md (Restoring)") &&
			strings.contains(warning, "HAYCHAT_ATTACHMENT_ALLOW_ORPHAN_PURGE=1"),
			fmt.tprintf("expected the warning to name the procedure and the override: %q", warning),
		)
	}
	assert(strings.contains(empty, "holds 7 files"), fmt.tprintf("expected the count: %q", empty))
	assert(
		strings.contains(share, "11 of the 30 files") && strings.contains(share, "10%"),
		fmt.tprintf("expected the counts and the share: %q", share),
	)
	assert(attachmentOrphanGuardWarning(.Delete, 1, 1) == "", "expected no warning to delete")
}

// The files kept for a report (#316) have a Removed row like any deleted message's, and stay.
@(test)
testRouterOrphanScanKeepsWhatIsHeldForAReport :: proc(t: ^testing.T) {
	routerTestLock(t)
	outcome := orphanTestRun({files = 12, rows = 6, tombstoned = 2, held = 3})
	assert(
		outcome.deleted == 1 && outcome.left == 9 && outcome.kept == 0,
		fmt.tprintf("expected only the file without a row deleted, got %v", outcome),
	)
	nothing := orphanTestRun({files = 9, rows = 6, held = 3})
	assert(
		!nothing.deleteSent && nothing.left == 9 && nothing.kept == 0,
		fmt.tprintf("expected no orphans among held files, got %v", nothing),
	)
}

// #134: more files than one step lists and one lookup asks about. The guards see the whole scan:
// here every orphan is in its last step.
@(test)
testRouterOrphanScanComesInSteps :: proc(t: ^testing.T) {
	routerTestLock(t)
	FILES :: STORAGE_SCAN_STEP_FILES + 200
	within := orphanTestRun({files = FILES, rows = FILES - 100})
	assert(
		within.deleted == 100 && within.left == FILES - 100 && within.kept == 0,
		fmt.tprintf("expected the 100 orphans deleted, got %v", within),
	)
	over := orphanTestRun({files = FILES, rows = FILES - 150})
	assert(
		!over.deleteSent && over.left == FILES && over.kept == 150,
		fmt.tprintf("expected the 150 orphans kept, got %v", over),
	)
}

// A file whose row says that it was removed goes, whatever else the scan finds: a restore of the
// blob directory can bring many back that the hourly pass has done with (#134).
@(test)
testRouterOrphanScanDeletesRemovedFilesDespiteTheGuards :: proc(t: ^testing.T) {
	routerTestLock(t)
	alone := orphanTestRun({files = 30, rows = 10, removed = 20})
	assert(
		alone.removed == 20 && alone.deleted == 0 && alone.left == 10 && alone.kept == 0 &&
		alone.found == 0,
		fmt.tprintf("expected the 20 removed files deleted, got %v", alone),
	)
	// Beside a wrong restore only they go.
	restore := orphanTestRun({files = 40, rows = 10, removed = 15})
	assert(
		restore.removed == 15 && restore.deleted == 0 && restore.left == 25 &&
		restore.kept == 15 && restore.found == 0,
		fmt.tprintf("expected only the removed files deleted, got %v", restore),
	)
	// Beside orphans that go too, each counts as what it is.
	both := orphanTestRun({files = 40, rows = 30, removed = 7})
	assert(
		both.removed == 7 && both.deleted == 3 && both.left == 30 && both.found == 3,
		fmt.tprintf("expected 7 removed files and 3 orphans deleted, got %v", both),
	)
}

// The answer to a lookup: no file has a row, or the only one asked about has.
@(private = "file")
orphanTestKnown :: proc(tableEmpty := false, row := -1) -> common.DatabaseQueryResponse {
	blobs: [dynamic]common.DatabaseAttachmentBlob
	if row >= 0 {
		append(&blobs, common.DatabaseAttachmentBlob{blobId = orphanTestBlob(row), state = .Ready})
	}
	return {
		success = true,
		result = common.DatabaseAttachmentResult {
			action = .Known,
			outcome = .Applied,
			blobs = blobs,
			tableEmpty = tableEmpty,
		},
	}
}

// The router's next storage command is the step of a scan after this directory.
@(private = "file")
orphanTestExpectScan :: proc(
	h: ^RouterTestHarness,
	after: string,
	loc := #caller_location,
) -> StorageCommand {
	command, sent := orphanTestPollStorage(h)
	step, isScan := command.request.(StorageScan)
	assert(
		sent && isScan && string(step.after[:]) == after,
		fmt.tprintf("expected a scan after %q, got %v", after, command.request),
		loc,
	)
	return command
}

@(private = "file")
ORPHAN_TEST_FIRST :: "\x00\x00"

// A step of the scan with one file, which the router then looks up. Answers the lookup.
@(private = "file")
orphanTestStep :: proc(
	h: ^RouterTestHarness,
	command: StorageCommand,
	index: int,
	more: bool,
	response: common.DatabaseQueryResponse,
) {
	files := make([dynamic]StorageFile, 0, 1)
	append(&files, StorageFile{blobId = orphanTestBlob(index)})
	MainRouterState_handleStorageResponse(
		&h.pm,
		&h.state,
		StorageResponse {
			requestId = command.requestId,
			result = StorageScanResult{files = files, after = {'0', '0'}, more = more},
		},
	)
	known := routerPollDatabaseQuery(h)
	request := known.request.(common.DatabaseAttachmentRequest)
	assert(
		request.action == .Known &&
		len(request.blobIds) == 1 &&
		request.blobIds[0] == orphanTestBlob(index),
		fmt.tprintf("expected the step's file looked up, got %v", request),
	)
	IPC__database_query_request_deinit(known.request)
	MainRouterState_handleDatabaseResult(&h.pm, &h.state, known.request_id, response)
}

// #134: what one step found counts to the end of the scan, and a scan that a failed lookup ended
// leaves nothing to the next one, which begins at the first directory.
@(test)
testRouterOrphanScanRemembersAcrossSteps :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.attachmentsEnabled = true
	attachments := &h.state.attachments
	start := time.tick_now()
	attachments.nextSweep = time.tick_add(start, time.Hour)
	attachments.nextTombstonePass = attachments.nextSweep

	// The first step finds an empty table. Somebody uploads before the second one, whose single
	// file without a row would go: the files are still a restore's.
	MainRouterState_attachmentsTick(&h.pm, &h.state, start)
	first := orphanTestExpectScan(&h, ORPHAN_TEST_FIRST)
	orphanTestStep(&h, first, 1, true, orphanTestKnown(tableEmpty = true))
	orphanTestStep(&h, orphanTestExpectScan(&h, "00"), 2, false, orphanTestKnown())
	_, sent := orphanTestPollStorage(&h)
	assert(
		!sent && attachments.stats.orphansKept == 2 && !attachments.scanPending,
		fmt.tprintf("expected both files kept, got %v", attachments.stats),
	)

	// The second lookup fails. The scan starts again once the database is back.
	attachments.scanStarted = false
	MainRouterState_attachmentsTick(&h.pm, &h.state, start)
	first = orphanTestExpectScan(&h, ORPHAN_TEST_FIRST)
	orphanTestStep(&h, first, 1, true, orphanTestKnown(tableEmpty = true))
	failed := databaseErrorResponse(strings.clone(DATABASE_UNAVAILABLE_MESSAGE))
	orphanTestStep(&h, orphanTestExpectScan(&h, "00"), 2, false, failed)
	assert(!attachments.scanPending && attachments.cleanupFailed, "expected the scan given up")
	MainRouterState_attachmentsDatabaseBack(&h.state, start)
	attachments.nextSweep = time.tick_add(start, time.Hour)
	attachments.nextTombstonePass = attachments.nextSweep
	MainRouterState_attachmentsTick(&h.pm, &h.state, start)
	first = orphanTestExpectScan(&h, ORPHAN_TEST_FIRST)
	orphanTestStep(&h, first, 3, false, orphanTestKnown())
	command, orphansSent := orphanTestPollStorage(&h)
	defer StorageRequest_deinit(command.request)
	request, isDelete := command.request.(StorageDeleteOrphans)
	assert(
		orphansSent && isDelete && len(request.files) == 1 &&
		request.files[0].blobId == orphanTestBlob(3),
		fmt.tprintf("expected only the new scan's orphan deleted, got %v", command.request),
	)
}

// #276, #134: a sweep's rows went, F's among them, but its answer was lost with the connection. The
// connection is back while a scan is under way that has already found F's row, so that scan keeps F
// and another one follows it. Not beside it: the two would share their files.
@(test)
testRouterOrphanScanRunsAgainAfterAPendingOne :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.pm.config.attachmentsEnabled = true
	attachments := &h.state.attachments
	start := time.tick_now()
	attachments.nextTombstonePass = time.tick_add(start, time.Hour)
	F, OTHER :: 1, 2

	MainRouterState_attachmentsTick(&h.pm, &h.state, start)
	first := orphanTestExpectScan(&h, ORPHAN_TEST_FIRST)
	sweep := routerPollDatabaseQuery(&h)
	assert(
		sweep.request.(common.DatabaseAttachmentRequest).action == .Sweep,
		fmt.tprintf("expected the sweep, got %v", sweep.request),
	)
	IPC__database_query_request_deinit(sweep.request)
	orphanTestStep(&h, first, F, true, orphanTestKnown(row = F))
	second := orphanTestExpectScan(&h, "00")
	MainRouterState_handleDatabaseResult(
		&h.pm,
		&h.state,
		sweep.request_id,
		databaseErrorResponse(strings.clone(DATABASE_UNAVAILABLE_MESSAGE)),
	)
	assert(attachments.scanPending && attachments.cleanupFailed, "expected only the sweep failed")

	MainRouterState_attachmentsDatabaseBack(&h.state, start)
	attachments.nextSweep = time.tick_add(start, time.Hour)
	attachments.nextTombstonePass = attachments.nextSweep
	MainRouterState_attachmentsTick(&h.pm, &h.state, start)
	command, sent := orphanTestPollStorage(&h)
	assert(!sent, fmt.tprintf("expected no scan beside the pending one, got %v", command.request))

	orphanTestStep(&h, second, OTHER, false, orphanTestKnown(row = OTHER))
	assert(!attachments.scanPending, "expected the pending scan over")
	MainRouterState_attachmentsTick(&h.pm, &h.state, start)
	again := orphanTestExpectScan(&h, ORPHAN_TEST_FIRST)
	orphanTestStep(&h, again, F, false, orphanTestKnown())
	command, sent = orphanTestPollStorage(&h)
	defer StorageRequest_deinit(command.request)
	request, isDelete := command.request.(StorageDeleteOrphans)
	assert(
		sent && isDelete && len(request.files) == 1 && request.files[0].blobId == orphanTestBlob(F),
		fmt.tprintf("expected F's file deleted, got %v", command.request),
	)

	MainRouterState_attachmentsTick(&h.pm, &h.state, start)
	_, sent = orphanTestPollStorage(&h)
	assert(!sent && !attachments.scanPending, "expected no third scan")
}
