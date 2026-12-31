package server

import "../common"
import "core:crypto/sha2"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"

// The storage worker's state machine on a temporary blob directory (storage.odin).

@(private = "file")
storageTestDir :: proc(prefix: string) -> string {
	// The helper allocates its path pieces; they live as long as the test.
	allocator := context.allocator
	context.allocator = context.temp_allocator
	dir := routerTestCreateTempDir(prefix)
	context.allocator = allocator
	for name in ([]string{ATTACHMENT_INCOMING_DIR_NAME, ATTACHMENT_BLOBS_DIR_NAME}) {
		path := fmt.tprintf("%s/%s", dir, name)
		assert(os.make_directory(path, os.perm(0o700)) == nil, "expected a blob subdirectory")
	}
	return dir
}

@(private = "file")
storageTestPlenty :: proc(dir: string) -> (i64, bool) {
	_ = dir
	return 1 << 40, true
}

@(private = "file")
storageTestNearlyFull :: proc(dir: string) -> (i64, bool) {
	_ = dir
	return 1000, true
}

@(private = "file")
storageTestLater :: proc "contextless" () -> time.Time {
	return time.time_add(time.now(), 2 * time.Hour)
}

@(private = "file")
storageTestBlob :: proc(seed: u8) -> common.AttachmentBlobID {
	blobId: common.AttachmentBlobID
	for index in 0 ..< len(blobId) {
		blobId[index] = seed + u8(index)
	}
	return blobId
}

@(private = "file")
storageTestData :: proc(size: int, seed: u8) -> []u8 {
	data := make([]u8, size)
	for index in 0 ..< size {
		data[index] = u8(index * 7) ~ seed
	}
	return data
}

@(private = "file")
storageTestHash :: proc(data: []u8) -> common.AttachmentSHA256 {
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	digest: common.AttachmentSHA256
	sha2.final(&ctx, digest[:])
	return digest
}

@(private = "file")
storageTestOpen :: proc(
	worker: ^StorageWorker,
	blobId: common.AttachmentBlobID,
	size: u64,
	resume := false,
	minFree := i64(0),
) -> StorageUploadOpened {
	result, answered := StorageWorker_handle(
		worker,
		StorageUploadOpen{blobId = blobId, size = size, minFreeBytes = minFree, resume = resume},
	)
	assert(answered, "expected an open to be answered")
	opened, ok := result.(StorageUploadOpened)
	assert(ok, fmt.tprintf("expected StorageUploadOpened, got %v", result))
	return opened
}

// Writes data in chunks from offset, each through the worker, and checks every answer.
@(private = "file")
storageTestWrite :: proc(
	worker: ^StorageWorker,
	blobId: common.AttachmentBlobID,
	data: []u8,
	offset: u64,
) {
	position := offset
	for position < u64(len(data)) {
		end := min(position + common.ATTACHMENT_CHUNK_BYTES, u64(len(data)))
		chunk := make([]u8, end - position)
		copy(chunk, data[position:end])
		request := StorageUploadWrite {
			blobId = blobId,
			offset = position,
			data   = chunk,
		}
		result, answered := StorageWorker_handle(worker, request)
		StorageRequest_deinit(request)
		written, ok := result.(StorageUploadWritten)
		assert(
			answered && ok && written.ok && written.offset == position,
			fmt.tprintf("expected the chunk at %d written, got %v", position, result),
		)
		position = end
	}
}

@(private = "file")
storageTestFinish :: proc(
	worker: ^StorageWorker,
	blobId: common.AttachmentBlobID,
	size: u64,
	sha: common.AttachmentSHA256,
) -> StorageUploadFinished {
	result, answered := StorageWorker_handle(
		worker,
		StorageUploadFinish{blobId = blobId, size = size, sha256 = sha},
	)
	finished, ok := result.(StorageUploadFinished)
	assert(answered && ok, fmt.tprintf("expected StorageUploadFinished, got %v", result))
	return finished
}

@(private = "file")
storageTestMode :: proc(path: string) -> int {
	info, err := os.stat(path, context.temp_allocator)
	assert(err == nil, fmt.tprintf("expected %q to exist", path))
	return int(transmute(u32)info.mode) & 0o777
}

@(test)
testStorageWorkerStoresAndReadsABlob :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_store")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestPlenty

	blobId := storageTestBlob(1)
	data := storageTestData(3 * common.ATTACHMENT_CHUNK_BYTES + 100, 5)
	defer delete(data)
	opened := storageTestOpen(&worker, blobId, u64(len(data)))
	assert(opened.ok && opened.received == 0, fmt.tprintf("expected a new upload, got %v", opened))
	part := storagePartPath(&worker, blobId)
	defer delete(part)
	assert(storageTestMode(part) == 0o600, "expected the part file to be mode 0600")

	// A second begin of the same blob cannot create its file again.
	again := storageTestOpen(&worker, blobId, u64(len(data)))
	assert(!again.ok, "expected a begin of an open upload refused")

	storageTestWrite(&worker, blobId, data, 0)
	finished := storageTestFinish(&worker, blobId, u64(len(data)), storageTestHash(data))
	assert(
		finished.ok && !finished.mismatch,
		fmt.tprintf("expected a stored blob, got %v", finished),
	)
	assert(!os.exists(part), "expected the part file to be renamed away")
	stored := storageBlobPath(&worker, blobId)
	defer delete(stored)
	assert(os.exists(stored), "expected the blob under blobs/<2 hex>/<hex>")
	assert(storageTestMode(stored) == 0o600, "expected the blob to be mode 0600")
	shard := fmt.tprintf("%s/%s/%s", dir, ATTACHMENT_BLOBS_DIR_NAME, "01")
	assert(storageTestMode(shard) == 0o700, "expected the shard directory to be mode 0700")

	for offset := u64(0); offset < u64(len(data)); offset += common.ATTACHMENT_CHUNK_BYTES {
		length := int(min(u64(common.ATTACHMENT_CHUNK_BYTES), u64(len(data)) - offset))
		result, _ := StorageWorker_handle(
			&worker,
			StorageRead{blobId = blobId, offset = offset, length = length},
		)
		read, ok := result.(StorageReadData)
		assert(ok && read.ok && len(read.data) == length, "expected a full chunk read back")
		for value, index in read.data {
			assert(value == data[int(offset) + index], "expected the stored bytes back")
		}
		StorageResult_deinit(result)
	}
	tooLong, _ := StorageWorker_handle(
		&worker,
		StorageRead{blobId = blobId, offset = 0, length = common.ATTACHMENT_CHUNK_BYTES + 1},
	)
	assert(!tooLong.(StorageReadData).ok, "expected a read longer than a chunk refused")
	assert(!tooLong.(StorageReadData).missing, "expected a refused length not to read missing")
}

// A row whose file is gone reads as missing (ENOENT), apart from other read errors (#132).
@(test)
testStorageWorkerReportsAMissingBlobFile :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_missing")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestPlenty

	blobId := storageTestBlob(9)
	data := storageTestData(1000, 3)
	defer delete(data)
	opened := storageTestOpen(&worker, blobId, u64(len(data)))
	assert(opened.ok, fmt.tprintf("expected a new upload, got %v", opened))
	storageTestWrite(&worker, blobId, data, 0)
	finished := storageTestFinish(&worker, blobId, u64(len(data)), storageTestHash(data))
	assert(finished.ok, fmt.tprintf("expected a stored blob, got %v", finished))
	stored := storageBlobPath(&worker, blobId)
	defer delete(stored)

	// The file is deleted behind the worker's back, as after a restore without the directory.
	assert(os.remove(stored) == nil, "expected the stored blob deleted by the test")
	result, answered := StorageWorker_handle(
		&worker,
		StorageRead{blobId = blobId, offset = 0, length = len(data)},
	)
	read, ok := result.(StorageReadData)
	assert(
		answered && ok && !read.ok && read.missing && len(read.data) == 0,
		fmt.tprintf("expected the read of a deleted file to report missing, got %v", result),
	)
	StorageResult_deinit(result)

	// Never stored at all reads missing too (no shard directory).
	never, _ := StorageWorker_handle(
		&worker,
		StorageRead{blobId = storageTestBlob(200), offset = 0, length = 10},
	)
	assert(
		!never.(StorageReadData).ok && never.(StorageReadData).missing,
		fmt.tprintf("expected the read of a never stored blob to report missing, got %v", never),
	)

	// A file that exists but cannot be read (a directory in its place) is a storage error.
	assert(os.make_directory(stored, os.perm(0o700)) == nil, "expected a directory at the path")
	broken, _ := StorageWorker_handle(
		&worker,
		StorageRead{blobId = blobId, offset = 0, length = len(data)},
	)
	brokenRead := broken.(StorageReadData)
	assert(
		!brokenRead.ok && !brokenRead.missing,
		fmt.tprintf("expected an unreadable file to be a read error, not missing, got %v", broken),
	)
	StorageResult_deinit(broken)
}

// A missing file is blobDirectoryIntact only while blobs/ has entries and the blob's shard
// directory exists (#132 follow-up): otherwise the volume, not the file, looks gone, and the
// router marks nothing.
@(test)
testStorageWorkerChecksTheBlobDirectoryOfAMissingFile :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_missing_dir")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestPlenty

	blobId := storageTestBlob(9)
	data := storageTestData(500, 4)
	defer delete(data)
	opened := storageTestOpen(&worker, blobId, u64(len(data)))
	assert(opened.ok, fmt.tprintf("expected a new upload, got %v", opened))
	storageTestWrite(&worker, blobId, data, 0)
	finished := storageTestFinish(&worker, blobId, u64(len(data)), storageTestHash(data))
	assert(finished.ok, fmt.tprintf("expected a stored blob, got %v", finished))
	stored := storageBlobPath(&worker, blobId)
	defer delete(stored)
	assert(os.remove(stored) == nil, "expected the stored blob deleted by the test")

	read := proc(worker: ^StorageWorker, blobId: common.AttachmentBlobID) -> StorageReadData {
		result, _ := StorageWorker_handle(
			worker,
			StorageRead{blobId = blobId, offset = 0, length = 10},
		)
		return result.(StorageReadData)
	}

	// The file alone is gone: its shard directory (09) is there, so is blobs/.
	gone := read(&worker, blobId)
	assert(
		gone.missing && gone.blobDirectoryIntact,
		fmt.tprintf("expected a lone missing file in an intact directory, got %v", gone),
	)
	// A blob whose shard directory (c8) was never made: not intact.
	never := read(&worker, storageTestBlob(200))
	assert(
		never.missing && !never.blobDirectoryIntact,
		fmt.tprintf("expected a missing shard directory to look suspect, got %v", never),
	)

	// blobs/ moved away (a volume that did not mount), then an empty blobs/: not intact.
	blobs := fmt.tprintf("%s/%s", dir, ATTACHMENT_BLOBS_DIR_NAME)
	aside := fmt.tprintf("%s.aside", blobs)
	assert(os.rename(blobs, aside) == nil, "expected blobs/ moved aside")
	unmounted := read(&worker, blobId)
	assert(
		unmounted.missing && !unmounted.blobDirectoryIntact,
		fmt.tprintf("expected no blobs/ to look suspect, got %v", unmounted),
	)
	assert(os.make_directory(blobs, os.perm(0o700)) == nil, "expected an empty blobs/")
	empty := read(&worker, blobId)
	assert(
		empty.missing && !empty.blobDirectoryIntact,
		fmt.tprintf("expected an empty blobs/ to look suspect, got %v", empty),
	)
}

@(test)
testStorageWorkerRefusesBadWritesAndAMismatch :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_mismatch")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestPlenty

	blobId := storageTestBlob(2)
	data := storageTestData(1000, 9)
	defer delete(data)
	assert(storageTestOpen(&worker, blobId, 1000).ok, "expected a new upload")

	for bad in ([]struct {
			offset: u64,
			length: int,
		}{{offset = 10, length = 10}, {offset = 0, length = 1001}}) {
		chunk := make([]u8, bad.length)
		request := StorageUploadWrite {
			blobId = blobId,
			offset = bad.offset,
			data   = chunk,
		}
		result, _ := StorageWorker_handle(&worker, request)
		StorageRequest_deinit(request)
		assert(!result.(StorageUploadWritten).ok, fmt.tprintf("expected %v refused", bad))
	}

	storageTestWrite(&worker, blobId, data, 0)
	wrong := storageTestHash(data)
	wrong[0] ~= 1
	finished := storageTestFinish(&worker, blobId, 1000, wrong)
	assert(finished.mismatch && !finished.ok, "expected a hash mismatch")
	part := storagePartPath(&worker, blobId)
	defer delete(part)
	stored := storageBlobPath(&worker, blobId)
	defer delete(stored)
	assert(!os.exists(part) && !os.exists(stored), "expected a mismatch to delete the upload")

	// A short upload is a mismatch too.
	short := storageTestBlob(3)
	assert(storageTestOpen(&worker, short, 1000).ok, "expected a new upload")
	storageTestWrite(&worker, short, data[:500], 0)
	shortFinished := storageTestFinish(&worker, short, 1000, storageTestHash(data))
	assert(shortFinished.mismatch, "expected an incomplete upload to mismatch")
}

@(test)
testStorageWorkerResumesAtTheStoredLength :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_resume")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestPlenty

	blobId := storageTestBlob(4)
	data := storageTestData(5 * common.ATTACHMENT_CHUNK_BYTES, 3)
	defer delete(data)
	assert(storageTestOpen(&worker, blobId, u64(len(data))).ok, "expected a new upload")
	storageTestWrite(&worker, blobId, data[:2 * common.ATTACHMENT_CHUNK_BYTES], 0)
	// The session ends: the file is closed and kept.
	_, answered := StorageWorker_handle(&worker, StorageUploadClose{blobId = blobId})
	assert(!answered, "expected a close to take no answer")

	resumed := storageTestOpen(&worker, blobId, u64(len(data)), resume = true)
	assert(
		resumed.ok && resumed.received == 2 * common.ATTACHMENT_CHUNK_BYTES,
		fmt.tprintf("expected the resume at the stored length, got %v", resumed),
	)
	storageTestWrite(&worker, blobId, data, resumed.received)
	finished := storageTestFinish(&worker, blobId, u64(len(data)), storageTestHash(data))
	assert(finished.ok, "expected the rebuilt hash to match the whole file")

	// A resume of a blob without a part file, or with a size its file exceeds, is refused.
	missing := storageTestOpen(&worker, storageTestBlob(5), 10, resume = true)
	assert(!missing.ok, "expected a resume without a part file refused")
	other := storageTestBlob(6)
	assert(storageTestOpen(&worker, other, 100).ok, "expected a new upload")
	storageTestWrite(&worker, other, data[:100], 0)
	StorageWorker_handle(&worker, StorageUploadClose{blobId = other})
	smaller := storageTestOpen(&worker, other, 50, resume = true)
	assert(!smaller.ok, "expected a part file larger than the size refused")

	// A cancel deletes the part file.
	StorageWorker_handle(&worker, StorageUploadClose{blobId = other, discard = true})
	part := storagePartPath(&worker, other)
	defer delete(part)
	assert(!os.exists(part), "expected a discarded upload's part file deleted")
}

@(test)
testStorageWorkerKeepsTheFreeDiskReserve :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_reserve")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestNearlyFull

	refused := storageTestOpen(&worker, storageTestBlob(7), 600, minFree = 500)
	assert(!refused.ok && refused.full, "expected the reserve to refuse the upload")
	part := storagePartPath(&worker, storageTestBlob(7))
	defer delete(part)
	assert(!os.exists(part), "expected no part file for a refused upload")
	fits := storageTestOpen(&worker, storageTestBlob(8), 400, minFree = 500)
	assert(fits.ok, "expected an upload that leaves the reserve free")

	// The real statfs works on the directory.
	free, freeOK := storageFreeBytes(dir)
	assert(freeOK && free > 0, "expected statfs to report free space")
}

@(test)
testStorageWorkerScanFindsOldFilesAndDeletesOrphans :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_scan")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestPlenty

	data := storageTestData(64, 1)
	defer delete(data)
	stored := storageTestBlob(0x10)
	assert(storageTestOpen(&worker, stored, 64).ok, "expected a new upload")
	storageTestWrite(&worker, stored, data, 0)
	assert(storageTestFinish(&worker, stored, 64, storageTestHash(data)).ok, "expected a blob")
	partial := storageTestBlob(0x20)
	assert(storageTestOpen(&worker, partial, 64).ok, "expected a new upload")
	StorageWorker_handle(&worker, StorageUploadClose{blobId = partial})
	open := storageTestBlob(0x30)
	assert(storageTestOpen(&worker, open, 64).ok, "expected an upload left open")
	stray := fmt.tprintf("%s/%s/notes.txt", dir, ATTACHMENT_INCOMING_DIR_NAME)
	assert(os.write_entire_file_from_bytes(stray, data) == nil, "expected a stray file")

	// Everything is younger than an hour: nothing is a candidate yet, nothing is deleted.
	young, _ := StorageWorker_handle(&worker, StorageScan{})
	assert(len(young.(StorageScanResult).files) == 0, "expected no young file listed")
	StorageResult_deinit(young)
	assert(os.exists(stray), "expected a young stray file kept")

	worker.now = storageTestLater
	result, _ := StorageWorker_handle(&worker, StorageScan{})
	defer StorageResult_deinit(result)
	files := result.(StorageScanResult).files
	assert(len(files) == 2, fmt.tprintf("expected the blob and the closed part, got %v", files))
	foundStored, foundPartial := false, false
	for file in files {
		foundStored |= file.blobId == stored && !file.isPart
		foundPartial |= file.blobId == partial && file.isPart
	}
	assert(foundStored && foundPartial, fmt.tprintf("expected both files listed, got %v", files))
	assert(!os.exists(stray), "expected an old stray file deleted by the scan")

	orphans := make([dynamic]StorageFile)
	append(&orphans, StorageFile{blobId = partial, isPart = true})
	append(&orphans, StorageFile{blobId = open, isPart = true})
	request := StorageDeleteOrphans {
		files = orphans,
	}
	deleted, _ := StorageWorker_handle(&worker, request)
	StorageRequest_deinit(request)
	assert(
		deleted.(StorageOrphansDeleted).deleted == 1,
		"expected the closed part deleted and the open upload kept",
	)
	partialPath := storagePartPath(&worker, partial)
	defer delete(partialPath)
	assert(!os.exists(partialPath), "expected the orphan part file gone")

	blobs := make([dynamic]common.DatabaseAttachmentBlob)
	append(&blobs, common.DatabaseAttachmentBlob{blobId = stored, state = .Ready})
	sweep := StorageDeleteBlobs {
		blobs = blobs,
	}
	swept, _ := StorageWorker_handle(&worker, sweep)
	StorageRequest_deinit(sweep)
	defer StorageResult_deinit(swept)
	sweptResult := swept.(StorageBlobsDeleted)
	assert(
		sweptResult.deleted == 1 && len(sweptResult.gone) == 1 && sweptResult.gone[0] == stored,
		fmt.tprintf("expected the swept blob's file deleted, got %v", sweptResult),
	)
	storedPath := storageBlobPath(&worker, stored)
	defer delete(storedPath)
	assert(!os.exists(storedPath), "expected the swept blob gone")
}

// #134: the scan comes in steps that end with a shard directory, and all of them together list
// every file once.
@(test)
testStorageWorkerScansInSteps :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_scan_steps")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = storageTestPlenty
	put :: proc(worker: ^StorageWorker, shard: u8, count: int) {
		for index in 0 ..< count {
			blobId := common.AttachmentBlobID {
				0 = shard,
				1 = u8(index >> 8),
				2 = u8(index),
			}
			path := storageBlobPath(worker, blobId)
			defer delete(path)
			if index == 0 {
				parent := path[:len(path) - 2 * common.ATTACHMENT_BLOB_ID_SIZE - 1]
				assert(os.make_directory(parent) == nil, "expected a shard directory")
			}
			assert(os.write_entire_file(path, "x") == nil, "expected a blob file")
		}
	}
	// The first step passes its limit in the second directory, and the next one ends with it.
	put(&worker, 0x01, STORAGE_SCAN_STEP_FILES - 1)
	put(&worker, 0x0a, 2)
	put(&worker, 0xa0, STORAGE_SCAN_STEP_FILES)
	put(&worker, 0xff, 1)
	part := storagePartPath(&worker, storageTestBlob(0x20))
	defer delete(part)
	assert(os.write_entire_file(part, "x") == nil, "expected a part file")

	worker.now = storageTestLater
	seen := make(map[StorageFile]bool)
	defer delete(seen)
	after: [2]u8
	counts := [3]int{STORAGE_SCAN_STEP_FILES, STORAGE_SCAN_STEP_FILES + 2, 1}
	ends := [3]string{"01", "a0", "ff"}
	for count, step in counts {
		result, _ := StorageWorker_handle(&worker, StorageScan{after = after})
		defer StorageResult_deinit(result)
		scan := result.(StorageScanResult)
		assert(
			len(scan.files) == count &&
			string(scan.after[:]) == ends[step] &&
			scan.more == (step < len(counts) - 1),
			fmt.tprintf(
				"expected step %d to list %d files to %s, got %d to %s, more %v",
				step,
				count,
				ends[step],
				len(scan.files),
				string(scan.after[:]),
				scan.more,
			),
		)
		for file in scan.files {
			assert(!seen[file], fmt.tprintf("expected %v listed once", file))
			seen[file] = true
		}
		after = scan.after
	}
}

// #134: a blob is gone when it has no file and the blob directory looks intact. One whose file
// cannot be deleted is not, nor one whose file may only be on a volume that is not mounted.
@(test)
testStorageWorkerSaysWhichFilesAreGone :: proc(t: ^testing.T) {
	_ = t
	dir := storageTestDir("haychat_storage_gone")
	defer os.remove_all(dir)
	worker := StorageWorker_init(dir)
	defer StorageWorker_deinit(&worker)

	there, missing, stuck, elsewhere :=
		storageTestBlob(0x10), storageTestBlob(0x10), storageTestBlob(0x30), storageTestBlob(0x40)
	missing[15] = 0
	paths: [3]string
	defer for path in paths {
		delete(path)
	}
	for blobId, index in ([3]common.AttachmentBlobID{there, stuck, elsewhere}) {
		paths[index] = storageBlobPath(&worker, blobId)
		parent := paths[index][:len(paths[index]) - 2 * common.ATTACHMENT_BLOB_ID_SIZE - 1]
		if blobId != elsewhere {
			assert(os.make_directory(parent) == nil, "expected a shard directory")
		}
	}
	assert(os.write_entire_file(paths[0], "x") == nil, "expected a blob file")
	// A directory with something in it stands for a file that cannot be deleted.
	assert(
		os.make_directory(paths[1]) == nil &&
		os.write_entire_file(fmt.tprintf("%s/x", paths[1]), "x") == nil,
		"expected what cannot be deleted",
	)

	request := StorageDeleteBlobs {
		blobs = make([dynamic]common.DatabaseAttachmentBlob),
	}
	defer StorageRequest_deinit(request)
	for blobId in ([]common.AttachmentBlobID{there, missing, stuck, elsewhere}) {
		append(&request.blobs, common.DatabaseAttachmentBlob{blobId = blobId, state = .Removed})
	}
	for deleted in ([]int{1, 0}) {
		result, _ := StorageWorker_handle(&worker, request)
		defer StorageResult_deinit(result)
		done := result.(StorageBlobsDeleted)
		assert(
			done.deleted == deleted &&
			len(done.gone) == 2 &&
			done.gone[0] == there &&
			done.gone[1] == missing,
			fmt.tprintf("expected %d deleted, and the first two gone, got %v", deleted, done),
		)
	}
}

// Protocol 28: the free space an admin's ServerAdminAttachmentUsage reports comes from the
// worker's freeBytes on the blob directory, and an unreadable volume says so.
@(test)
testStorageReportsFreeSpace :: proc(t: ^testing.T) {
	_ = t
	worker := StorageWorker_init("/nonexistent-haychat-blob-dir")
	defer StorageWorker_deinit(&worker)
	worker.freeBytes = proc(dir: string) -> (i64, bool) {
		assert(dir == "/nonexistent-haychat-blob-dir", "expected the blob directory asked")
		return 5 << 30, true
	}
	result, answered := StorageWorker_handle(&worker, StorageFreeSpace{})
	free, ok := result.(StorageFreeSpaceResult)
	assert(
		answered && ok && free.ok && free.freeBytes == 5 << 30,
		fmt.tprintf("expected 5 GiB free, got %v", result),
	)
	worker.freeBytes = storageFreeBytes
	result, answered = StorageWorker_handle(&worker, StorageFreeSpace{})
	free = result.(StorageFreeSpaceResult)
	assert(
		answered && !free.ok && free.freeBytes == 0,
		fmt.tprintf("expected an unreadable volume reported, got %v", result),
	)
}
