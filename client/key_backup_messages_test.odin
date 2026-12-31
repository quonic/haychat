package client

import "../common"
import "core:crypto/sha2"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// The messages in a key backup (#85, key_backup_messages.odin): the stream's bytes, what damage
// costs, and what reaches the cache directory of another profile. The KAT_* values come from an
// independent implementation, dev/tools/e2ee-vectors.py.

@(private = "file")
KAT_KEY_BACKUP_2_MESSAGES ::
	"48434b455942414b020000002000000001000000010000009deeb12fb35202f723ff13d0a7d34b7d" +
	"2c62928209dccef33b09d6674f8c79a066b355485b7bda55270100009486c0860b8d57d05de8d09b" +
	"ef00971f77dadbd2783f6531c779ec17ed1a30c37d4fab4b3cc6420e0c11f1d52ac7ab62459fa8ed" +
	"4d216ba7c1524a0a2e566994147dfb0cb343eba7f9dbcc7c2b84149937ec27e7be3f16d0981da53a" +
	"63cac46fce8f2f1a231c5833cb306fab0190943a650caf4f9d42cc53a253c33929ed1ad786528427" +
	"5267d005f5bb69c3d3332696a31f3847dd6ac30e112c92811657a7f525f02d457bf0d5cabd298bb8" +
	"aa7178f81c52b53e1b03cf4ddc53ee4d6414f131f8dcccba2a8a17bc9395eccc5c642ae1d648af66" +
	"ea384282b07c65ec9ba179664c4847486b2a00561da20c56aca8aac5ca13ac80b7c3c530f795f8cc" +
	"ac3b79d10f8899e859787b1ba91a54f63f7eefca4c4a40b46f5fd77dcbe1a71a63a1f66b034ff4e6" +
	"eb4d1d96079ffcc8eb0ab370b6350b7493da6bacdb70c7cb0bd7bd746bbb6b9e179d7155eafe90f9" +
	"744caf6ae8ca8ed328950c297b4151d26c39e4adb559d21ea3cd28f6af4372ad2d550a60f161b928" +
	"d445ebf1e72e7371e356272dbe06627b1c2e26c77859a886ebf668916f7c30298648e460287592bb" +
	"8bd98b55df3f37b2cd4a2b635260d5452be57d589d4d5e3d4bb861c7f37e0fad8fa48be3e13ea3be" +
	"c991f9a87207503048f030eaf780605378389ea99cbe7b1a51c855b91dc2dcb538c0355939e9d9ab" +
	"2077a2a31746cbf3fdf99c4b48707c7b92cdd7b66e95d9f4f2abd68ff2889181de81474543969802" +
	"6426779887520cb13a0d093de1e6aef4240d3aab6d7a876d9c759f17e97fd75a4da6c2b9435b4fa3" +
	"ad13c8bce51c4b294d0fa7202ff8694547b8997eb0dbec8d35bd93cda2d821bd8dd30626a88dd52d" +
	"deafd7dc2189898f15a08e70199831c2ffdae9"
@(private = "file")
KAT_KEY_BACKUP_4_MESSAGES_SHA256 ::
	"4d2a8f58abae1ead8fdb5cc39807131d8c0bb45263eef7d2fdfa733fbc8defee"
@(private = "file")
KAT_KEY_BACKUP_4_LARGE_SHA256 ::
	"90f5365b076d7c1bf355fc1f30fd15ea72632c55f8c775b4c4c963c1db753436"
@(private = "file")
KAT_PASSPHRASE :: "correct horse bättery staple"

@(private = "file")
testLabelBytes :: proc(label: string) -> [32]u8 {
	return cast([32]u8)common.hashBytes(transmute([]u8)label)
}

// The pieces that were read, copied into temporary memory.
@(private = "file")
PieceList :: [dynamic]KeyBackupPiece

@(private = "file")
testReadPieces :: proc(
	messages: ^KeyBackupMessages,
	pieces: ^PieceList,
) -> KeyBackupMessagesSummary {
	pieces^ = make(PieceList, context.temp_allocator)
	summary, err := keyBackupReadMessages(
		messages,
		nil,
		pieces,
		proc(data: rawptr, piece: KeyBackupPiece) -> KeyBackupError {
			piece := piece
			piece.data = slice.clone(piece.data, context.temp_allocator)
			append((^PieceList)(data), piece)
			return .None
		},
	)
	assert(err == .None, fmt.tprintf("expected the stream read, got %v", err))
	return summary
}

// The data of the pieces that belong to conversation id, in a row.
@(private = "file")
testPiecesOf :: proc(pieces: PieceList, id: int) -> []u8 {
	data := make([dynamic]u8, context.temp_allocator)
	for piece in pieces {
		if piece.file.conversationID == id {
			append(&data, ..piece.data)
		}
	}
	return data[:]
}

// Writes a whole backup file with contents and pieces.
@(private = "file")
testWritePieces :: proc(
	path: string,
	contents: ^KeyBackupContents,
	passphrase: string,
	header: KeyBackupHeader,
	pieces: []KeyBackupPiece,
) {
	key: KeyBackupMessagesKey
	begin, sealErr := keyBackupSeal(contents, passphrase, header, &key)
	defer delete(begin)
	assert(sealErr == .None, "expected the keys sealed")
	target, beginErr := AtomicFile_begin(path)
	assert(beginErr == nil, "expected the file begun")
	assert(AtomicFile_write(&target, begin) == nil, "expected the keys written")
	headerBytes: KeyBackupHeaderBytes
	copy(headerBytes[:], begin)
	writer := KeyBackupMessageWriter_make(&target, key, headerBytes)
	defer KeyBackupMessageWriter_free(writer)
	for piece in pieces {
		assert(KeyBackupMessageWriter_add(writer, piece) == nil, "expected a piece written")
	}
	assert(KeyBackupMessageWriter_finish(writer) == nil, "expected the stream ended")
	assert(AtomicFile_commit(&target) == nil, "expected the file written")
}

// A backup with testKeyBackupContents and pieces, opened.
@(private = "file")
testPiecesBackup :: proc(
	path: string,
	pieces: []KeyBackupPiece,
	opened: ^KeyBackupContents,
) {
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	header, headerErr := keyBackupNewHeader(KEY_BACKUP_TEST_PARAMETERS)
	assert(headerErr == .None, "expected a header")
	testWritePieces(path, &contents, KEY_BACKUP_TEST_PASSPHRASE, header, pieces)
	err := keyBackupReadFile(path, KEY_BACKUP_TEST_PASSPHRASE, opened)
	assert(err == .None, fmt.tprintf("expected the backup opened, got %v", err))
}

@(private = "file")
testPiece :: proc(id: int, data: []u8) -> KeyBackupPiece {
	return {
		file = {
			conversation = .Room,
			accountUserID = 9,
			conversationID = id,
			serverKey = cast(common.IdentityPublicKeyBytes)testLabelBytes("server"),
			fileID = {0 = u8(id)},
		},
		fileKey = {0 = u8(id), 31 = 1},
		offset = MESSAGE_CACHE_HEADER_SIZE,
		data = data,
	}
}

@(private = "file")
testStreamData :: proc(size: int, seed: u8) -> []u8 {
	data := make([]u8, size, context.temp_allocator)
	for &value, index in data {
		value = u8(index * 7 + index >> 8) ~ seed
	}
	return data
}

// The independent implementation's messages open, and writing the same ones gives the same bytes,
// in one chunk and over several.
@(test)
testKeyBackupMessagesVector :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := configTestCreateTempDir("hc85_stream_vector")
	defer configTestRemovePathIfExists(root)
	path := keyBackupTestJoin(root, "vector.hckeys")
	file, _ := hex.decode(transmute([]u8)string(KAT_KEY_BACKUP_2_MESSAGES), context.temp_allocator)
	assert(os.write_entire_file(path, file) == nil, "expected the vector written")
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err := keyBackupReadFile(path, KAT_PASSPHRASE, &contents)
	if !testing.expect_value(t, err, KeyBackupError.None) {
		return
	}
	testKeyBackupExpectVector(t, &contents)
	pieces: PieceList
	summary := testReadPieces(&contents.messages, &pieces)
	size := i64(2 * MESSAGE_CACHE_HEADER_SIZE + len("the room's records") + len("direct"))
	testing.expect_value(t, summary, KeyBackupMessagesSummary{conversations = 2, bytes = size})
	if !testing.expect_value(t, len(pieces), 2) {
		return
	}
	room, direct := pieces[0], pieces[1]
	testing.expect_value(t, room.file.conversation, MessageCacheConversationKind.Room)
	testing.expect_value(t, room.file.accountUserID, 9)
	testing.expect_value(t, room.file.conversationID, 42)
	fileID := testLabelBytes("haychat-key-backup-test-room-file-id")
	testing.expect(t, slice.equal(room.file.fileID[:], fileID[:16]), "file ID")
	fileKey := testLabelBytes("haychat-key-backup-test-room-key")
	testing.expect(t, slice.equal(room.fileKey[:], fileKey[:]), "file key")
	testing.expect_value(t, string(room.data), "the room's records")
	testing.expect_value(t, direct.file.conversation, MessageCacheConversationKind.Direct)
	testing.expect_value(t, direct.file.conversationID, 7)
	testing.expect_value(t, string(direct.data), "direct")

	// Written again they are in a file of the newest version, with the account's computers.
	newest: KeyBackupContents
	defer KeyBackupContents_deinit(&newest)
	testKeyBackupOpenNewestVector(&newest)
	header, _ := keyBackupReadHeader(file)
	written := keyBackupTestJoin(root, "written.hckeys")
	expectDigest :: proc(
		t: ^testing.T,
		path: string,
		contents: ^KeyBackupContents,
		header: KeyBackupHeader,
		label: string,
		pieces: []KeyBackupPiece,
		expected: string,
	) {
		header := header
		salt := testLabelBytes(fmt.tprintf("%s-salt", label))
		nonce := testLabelBytes(fmt.tprintf("%s-nonce", label))
		copy(header.salt[:], salt[:])
		copy(header.nonce[:], nonce[:])
		testWritePieces(path, contents, KAT_PASSPHRASE, header, pieces)
		digest := common.hashBytes(keyBackupTestReadFile(path))
		digestHex := common.encodeBytesToHex(digest[:])
		defer delete(digestHex)
		testing.expect_value(t, digestHex, expected)
	}
	expectDigest(t, written, &newest, header, "haychat-key-backup-test-10", pieces[:],
		KAT_KEY_BACKUP_4_MESSAGES_SHA256)

	// Several chunks, the first of which has no room for another piece.
	data := make([dynamic]u8, context.temp_allocator)
	for index in 0 ..< 4688 {
		label := testLabelBytes(fmt.tprintf("haychat-key-backup-test-data-%d", index))
		append(&data, ..label[:])
	}
	resize(&data, 150000)
	room.data = data[:]
	direct.data = data[:KEY_BACKUP_CHUNK_SIZE - 200]
	expectDigest(t, written, &newest, header, "haychat-key-backup-test-11", {direct, room},
		KAT_KEY_BACKUP_4_LARGE_SHA256)
}

// Every size around a chunk's end comes back as it went in, also none at all.
@(test)
testKeyBackupMessagesSizes :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc85_stream_sizes")
	defer configTestRemovePathIfExists(root)
	path := keyBackupTestJoin(root, "a.hckeys")
	ROOM :: KEY_BACKUP_CHUNK_SIZE - KEY_BACKUP_PIECE_HEADER_SIZE
	for size in ([]int{0, 1, ROOM - 1, ROOM, ROOM + 1, 2 * ROOM, 3 * ROOM + 100}) {
		first := testStreamData(size, 1)
		second := testStreamData(300, 2)
		opened: KeyBackupContents
		defer KeyBackupContents_deinit(&opened)
		// Two adds for the first one, as a large cache file has.
		half := testPiece(5, first[:size / 2])
		rest := testPiece(5, first[size / 2:])
		rest.offset += i64(size / 2)
		testPiecesBackup(path, {half, rest, testPiece(6, second)}, &opened)
		pieces: PieceList
		summary := testReadPieces(&opened.messages, &pieces)
		testing.expectf(t, keyBackupMessagesAreWhole(summary), "%d: %v", size, summary)
		testing.expect_value(t, summary.conversations, size > 0 ? 2 : 1)
		testing.expectf(t, slice.equal(testPiecesOf(pieces, 5), first), "%d: first", size)
		testing.expectf(t, slice.equal(testPiecesOf(pieces, 6), second), "%d: second", size)
	}
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	testPiecesBackup(path, nil, &opened)
	pieces: PieceList
	summary := testReadPieces(&opened.messages, &pieces)
	testing.expect_value(t, summary, KeyBackupMessagesSummary{})
	free_all(context.temp_allocator)
}

// The stream cannot be cut, put in another order, or mixed with another backup's, even of the
// same passphrase and contents; what is hurt says so, and nothing else is lost with it.
@(test)
testKeyBackupMessagesDamage :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := configTestCreateTempDir("hc85_stream_damage")
	defer configTestRemovePathIfExists(root)
	path := keyBackupTestJoin(root, "a.hckeys")
	SEALED :: KEY_BACKUP_SEALED_CHUNK_SIZE
	ROOM :: KEY_BACKUP_CHUNK_SIZE - KEY_BACKUP_PIECE_HEADER_SIZE
	// Conversation 5 fills chunks 0 to 2, 6 begins in chunk 3, 7 is in the last one, chunk 4.
	five, six := testStreamData(3 * ROOM, 1), testStreamData(ROOM + 50, 2)
	seven := testStreamData(200, 3)
	sent := []KeyBackupPiece{testPiece(5, five), testPiece(6, six), testPiece(7, seven)}
	other: KeyBackupContents
	defer KeyBackupContents_deinit(&other)
	testPiecesBackup(path, sent, &other)
	otherFile := keyBackupTestReadFile(path)
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	testPiecesBackup(path, sent, &opened)
	whole := keyBackupTestReadFile(path)
	begin := int(opened.messages.offset)
	last := SEALED + begin + 3 * SEALED
	testing.expect_value(t, len(whole) - last, 2 * KEY_BACKUP_PIECE_HEADER_SIZE + 50 + 200 + 16)

	Expected :: struct {
		damaged: int,
		isCut:   bool,
		// Which of the five chunks' data is there.
		chunks:  bit_set[0 ..< 5],
	}
	check :: proc(
		t: ^testing.T,
		opened: ^KeyBackupContents,
		file: []u8,
		expected: Expected,
		what: string,
		loc := #caller_location,
	) {
		assert(os.write_entire_file(opened.messages.path, file) == nil, "expected it written")
		messages := opened.messages
		messages.end = i64(len(file))
		pieces: PieceList
		summary := testReadPieces(&messages, &pieces)
		testing.expectf(
			t,
			summary.damaged == expected.damaged && summary.isCut == expected.isCut,
			"%s: %v",
			what,
			summary,
			loc = loc,
		)
		found: bit_set[0 ..< 5]
		for piece in pieces {
			seed := u8(piece.file.conversationID - 4)
			size := 3 * ROOM
			chunk := int(piece.offset - MESSAGE_CACHE_HEADER_SIZE) / ROOM
			switch piece.file.conversationID {
			case 6:
				size, chunk = ROOM + 50, chunk + 3
			case 7:
				size, chunk = 200, 4
			}
			original := testStreamData(size, seed)
			at := int(piece.offset - MESSAGE_CACHE_HEADER_SIZE)
			right := slice.equal(piece.data, original[at:][:len(piece.data)])
			testing.expectf(t, right, "%s: wrong data in chunk %d", what, chunk, loc = loc)
			found += {chunk}
		}
		testing.expectf(t, found == expected.chunks, "%s: %v", what, found, loc = loc)
	}
	ALL :: bit_set[0 ..< 5]{0, 1, 2, 3, 4}
	check(t, &opened, whole, {0, false, ALL}, "whole")

	for chunk in 0 ..< 5 {
		for at in ([]int{0, 5000, SEALED - 1}) {
			at := min(begin + chunk * SEALED + at, len(whole) - 1)
			whole[at] ~= 0x10
			check(t, &opened, whole, {1, false, ALL - {chunk}}, fmt.tprintf("bit in %d", chunk))
			whole[at] ~= 0x10
		}
	}

	check(t, &opened, whole[:begin], {0, true, {}}, "nothing but the keys")
	check(t, &opened, whole[:begin + SEALED], {0, true, {0}}, "cut after chunk 0")
	check(t, &opened, whole[:last], {0, true, {0, 1, 2, 3}}, "cut before the last chunk")
	check(t, &opened, whole[:last - 1], {1, false, {0, 1, 2}}, "cut in chunk 3")
	check(t, &opened, whole[:last + 5], {1, false, {0, 1, 2, 3}}, "cut in the tag of the last")
	check(t, &opened, whole[:len(whole) - 1], {1, false, {0, 1, 2, 3}}, "one byte short")
	longer := slice.concatenate([][]u8{whole, {0}}, context.temp_allocator)
	check(t, &opened, longer, {1, false, {0, 1, 2, 3}}, "one byte more")

	swapped := slice.clone(whole, context.temp_allocator)
	copy(swapped[begin:], whole[begin + SEALED:][:SEALED])
	copy(swapped[begin + SEALED:], whole[begin:][:SEALED])
	check(t, &opened, swapped, {2, false, {2, 3, 4}}, "chunks 0 and 1 swapped")
	twice := slice.concatenate(
		[][]u8{whole[:begin + SEALED], whole[begin:][:SEALED], whole[begin + 2 * SEALED:]},
		context.temp_allocator,
	)
	check(t, &opened, twice, {1, false, {0, 2, 3, 4}}, "chunk 0 in place of 1")
	short := slice.concatenate(
		[][]u8{whole[:begin + SEALED], whole[begin + 2 * SEALED:]},
		context.temp_allocator,
	)
	check(t, &opened, short, {3, false, {0}}, "chunk 1 taken out")
	early := slice.concatenate([][]u8{whole[:begin], whole[last:]}, context.temp_allocator)
	check(t, &opened, early, {1, false, {}}, "only the last chunk")
	mixed := slice.clone(whole, context.temp_allocator)
	copy(mixed[begin + SEALED:], otherFile[begin + SEALED:][:SEALED])
	check(t, &opened, mixed, {1, false, {0, 2, 3, 4}}, "chunk 1 of another backup")
}

// What somebody who knows the passphrase may have written by hand: file names are made of it, and
// offsets.
@(test)
testKeyBackupMessagesNonsense :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	root := configTestCreateTempDir("hc85_stream_nonsense")
	defer configTestRemovePathIfExists(root)
	path := keyBackupTestJoin(root, "a.hckeys")
	good := testPiece(5, testStreamData(10, 1))
	bad :: proc(t: ^testing.T, path: string, good, piece: KeyBackupPiece, what: string) {
		opened: KeyBackupContents
		defer KeyBackupContents_deinit(&opened)
		testPiecesBackup(path, {good, piece, testPiece(8, good.data)}, &opened)
		pieces: PieceList
		summary := testReadPieces(&opened.messages, &pieces)
		testing.expectf(t, summary.damaged == 1 && len(pieces) == 1, "%s: %v", what, summary)
	}
	piece := testPiece(6, good.data)
	piece.file.conversationID = 0
	bad(t, path, good, piece, "no conversation")
	piece.file.conversationID = -1
	bad(t, path, good, piece, "a negative conversation")
	piece.file.conversationID = 1_000_000_000_000_000_000
	bad(t, path, good, piece, "a conversation no file name is read back for")
	piece = testPiece(6, good.data)
	piece.file.accountUserID = 0
	bad(t, path, good, piece, "no account")
	piece = testPiece(6, good.data)
	piece.offset = 0
	bad(t, path, good, piece, "over the header")
	piece.offset = -5
	bad(t, path, good, piece, "before the file")
	piece.offset = MESSAGE_CACHE_HEADER_SIZE + 1
	bad(t, path, good, piece, "a gap where nothing is damaged")
	piece.offset = max(i64)
	bad(t, path, good, piece, "a file without end")
	bad(t, path, good, good, "the same part twice")
	piece = good
	piece.offset += 11
	bad(t, path, good, piece, "a gap in a conversation")
	piece = good
	piece.file.fileID = {0 = 99}
	bad(t, path, good, piece, "the same conversation again")
	piece = testPiece(6, good.data)
	piece.file.conversation = MessageCacheConversationKind(3)
	bad(t, path, good, piece, "a kind of conversation there is not")

	// A piece longer than its chunk, and one of nothing: no writer makes them.
	for length in ([]u32{0, 11, 70000, max(u32)}) {
		contents := testKeyBackupContents()
		defer KeyBackupContents_deinit(&contents)
		header, _ := keyBackupNewHeader(KEY_BACKUP_TEST_PARAMETERS)
		key: KeyBackupMessagesKey
		begin, _ := keyBackupSeal(&contents, KEY_BACKUP_TEST_PASSPHRASE, header, &key)
		defer delete(begin)
		target, _ := AtomicFile_begin(path)
		assert(AtomicFile_write(&target, begin) == nil, "expected the keys written")
		headerBytes: KeyBackupHeaderBytes
		copy(headerBytes[:], begin)
		writer := KeyBackupMessageWriter_make(&target, key, headerBytes)
		defer KeyBackupMessageWriter_free(writer)
		assert(KeyBackupMessageWriter_add(writer, good) == nil, "expected the piece")
		endian.unchecked_put_u32le(writer.chunk[144:], length)
		assert(KeyBackupMessageWriter_finish(writer) == nil, "expected the stream ended")
		assert(AtomicFile_commit(&target) == nil, "expected the file written")
		opened: KeyBackupContents
		defer KeyBackupContents_deinit(&opened)
		err := keyBackupReadFile(path, KEY_BACKUP_TEST_PASSPHRASE, &opened)
		testing.expect_value(t, err, KeyBackupError.None)
		pieces: PieceList
		summary := testReadPieces(&opened.messages, &pieces)
		testing.expectf(t, summary.damaged == 1 && len(pieces) == 0, "%d: %v", length, summary)
	}
}

// ── From one cache directory to another ──────────────────────────

// A profile with two cached rooms, one of them larger than a chunk, and its worker.
@(private = "file")
CacheBackupTest :: struct {
	source:   MessageCacheTest,
	cacheDir: string, // Temp-allocated, like path
	path:     string,
	worker:   ^MessageCacheWorker,
}

@(private = "file")
CACHE_BACKUP_TEST_MESSAGES :: 400

@(private = "file")
cacheBackupTestInit :: proc(test: ^CacheBackupTest, name: string) {
	messageCacheTestInit(&test.source, name)
	profile := keyBackupTestJoin(test.source.root, "profile")
	assert(os.make_directory(profile) == nil, "expected the profile")
	test.cacheDir = keyBackupTestJoin(profile, MESSAGE_CACHE_DIR_NAME)
	test.path = keyBackupTestJoin(test.source.root, "a.hckeys")
	key := storageKeyEncode(test.source.storageKey)
	keyPath := keyBackupTestJoin(profile, STORAGE_KEY_FILE_NAME)
	assert(os.write_entire_file(keyPath, key[:], os.perm(0o600)) == nil, "expected storage.key")
	messageCacheTestUse(&test.source, test.cacheDir, 5)
	messageCacheTestPut(&test.source, 1, CACHE_BACKUP_TEST_MESSAGES, 100)
	messageCacheTestUse(&test.source, test.cacheDir, 6)
	messageCacheTestPut(&test.source, 1, 3)
	messageCacheTestClose(&test.source)
	test.worker = MessageCacheWorker_start(test.cacheDir, threaded = false)
}

@(private = "file")
cacheBackupTestDeinit :: proc(test: ^CacheBackupTest) {
	MessageCacheWorker_finish(test.worker)
	MessageCacheWorker_free(test.worker)
	messageCacheTestDeinit(&test.source)
	free_all(context.temp_allocator)
}

@(private = "file")
cacheBackupTestExport :: proc(
	test: ^CacheBackupTest,
	progress: ^KeyBackupProgress = nil,
	beforeRead: proc(path: string) = nil,
) -> (
	export: KeyBackupMessageExport,
	err: KeyBackupError,
) {
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	export.worker = test.worker
	export.beforeRead = beforeRead
	err = keyBackupTestWriteFile(
		&contents,
		KEY_BACKUP_TEST_PASSPHRASE,
		KEY_BACKUP_TEST_PARAMETERS,
		test.path,
		&export,
		progress,
	)
	return
}

// What a restore puts into the new profile's cache directory: the same files, under the new
// profile's storage key, and no secret of theirs in the clear on the way.
@(test)
testKeyBackupMessagesRoundTrip :: proc(t: ^testing.T) {
	test: CacheBackupTest
	cacheBackupTestInit(&test, "hc85_backup_messages")
	defer cacheBackupTestDeinit(&test)
	export, exportErr := cacheBackupTestExport(&test)
	testing.expect_value(t, exportErr, KeyBackupError.None)
	testing.expect_value(t, export.conversations, 2)
	testing.expect_value(t, export.skipped, 0)
	testing.expect(t, export.bytes > 2 * KEY_BACKUP_CHUNK_SIZE, "expected several chunks")
	backup := keyBackupTestReadFile(test.path)
	for hidden in ([]string{"HCMSGLOG", "HCR1", "cached message"}) {
		testing.expectf(t, !strings.contains(string(backup), hidden), "%s in the clear", hidden)
	}

	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	err := keyBackupReadFile(test.path, KEY_BACKUP_TEST_PASSPHRASE, &opened)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect_value(t, keyBackupCheckMessages(&opened.messages, nil), KeyBackupError.None)
	summary := KeyBackupMessagesSummary {
		conversations = 2,
		bytes         = export.bytes,
	}
	testing.expect_value(t, opened.messages.summary, summary)

	staged := keyBackupTestJoin(test.source.root, "staged")
	other := StorageKey(0x77)
	read, stageErr := keyBackupStageMessages(&opened.messages, staged, other, nil)
	testing.expect_value(t, stageErr, KeyBackupError.None)
	testing.expect_value(t, read, summary)
	test.source.storageKey = other
	for roomID in 5 ..= 6 {
		messageCacheTestUse(&test.source, staged, roomID)
		testing.expect_value(t, test.source.conversation.state, MessageCacheState.Ready)
		testing.expect_value(t, test.source.conversation.damage, MessageCacheDamage{})
		last := roomID == 5 ? CACHE_BACKUP_TEST_MESSAGES : 3
		messageCacheTestExpect(t, &test.source, 1, last)
		// The restored file goes on where the old one was.
		messageCacheTestPut(&test.source, last + 1, last + 1)
		messageCacheTestExpect(t, &test.source, last + 1, last + 1)
	}
	when ODIN_OS == .Linux {
		info, _ := os.stat(messageCacheTestPath(&test.source), context.temp_allocator)
		testing.expect_value(t, info.mode & os.perm(0o777), os.perm(0o600))
		info, _ = os.stat(staged, context.temp_allocator)
		testing.expect_value(t, info.mode & os.perm(0o777), os.perm(0o700))
	}
}

// A damaged chunk in the middle of a file costs the messages in it, and the cache reads the rest.
@(test)
testKeyBackupMessagesStageDamaged :: proc(t: ^testing.T) {
	test: CacheBackupTest
	cacheBackupTestInit(&test, "hc85_backup_damaged")
	defer cacheBackupTestDeinit(&test)
	_, exportErr := cacheBackupTestExport(&test)
	testing.expect_value(t, exportErr, KeyBackupError.None)
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	err := keyBackupReadFile(test.path, KEY_BACKUP_TEST_PASSPHRASE, &opened)
	testing.expect_value(t, err, KeyBackupError.None)
	file := keyBackupTestReadFile(test.path)
	file[int(opened.messages.offset) + KEY_BACKUP_SEALED_CHUNK_SIZE + 9] ~= 1
	assert(os.write_entire_file(test.path, file) == nil, "expected the backup damaged")
	testing.expect_value(t, keyBackupCheckMessages(&opened.messages, nil), KeyBackupError.None)
	testing.expect_value(t, opened.messages.summary.damaged, 1)

	staged := keyBackupTestJoin(test.source.root, "staged")
	_, stageErr := keyBackupStageMessages(&opened.messages, staged, test.source.storageKey, nil)
	testing.expect_value(t, stageErr, KeyBackupError.None)
	messageCacheTestUse(&test.source, staged, 5)
	testing.expect_value(t, test.source.conversation.damage, MessageCacheDamage{.Records})
	missing := 0
	for number in 1 ..= CACHE_BACKUP_TEST_MESSAGES {
		result, _, _ := messageCacheTestLookup(&test.source, number)
		missing += 1 if result != .Found else 0
	}
	// A chunk is less than half of the file.
	testing.expectf(
		t,
		missing > 10 && missing < CACHE_BACKUP_TEST_MESSAGES / 2,
		"%d are missing",
		missing,
	)
	messageCacheTestExpect(t, &test.source, 1, 5)
	last := CACHE_BACKUP_TEST_MESSAGES
	messageCacheTestExpect(t, &test.source, last - 5, last)
	messageCacheTestUse(&test.source, staged, 6)
	testing.expect_value(t, test.source.conversation.damage, MessageCacheDamage{})
	messageCacheTestExpect(t, &test.source, 1, 3)
}

// Files that do not open are left out and counted, copies of damaged ones are not looked at, and
// a profile whose storage.key does not read says how many it could not take.
@(test)
testKeyBackupMessagesSkipped :: proc(t: ^testing.T) {
	test: CacheBackupTest
	cacheBackupTestInit(&test, "hc85_backup_skipped")
	defer cacheBackupTestDeinit(&test)
	directory := keyBackupTestJoin(test.cacheDir, keyBackupTestNames(test.cacheDir)[0])
	good := keyBackupTestReadFile(keyBackupTestJoin(directory, "r6.hcmsgs"))
	write :: proc(directory, name: string, data: []u8) {
		path := keyBackupTestJoin(directory, name)
		assert(os.write_entire_file(path, data) == nil, "expected a file written")
	}
	newer := slice.clone(good, context.temp_allocator)
	newer[8] = MESSAGE_CACHE_VERSION + 1
	write(directory, "r7.hcmsgs", newer)
	write(directory, "r8.hcmsgs", good) // Another room's, under this name
	write(directory, "d6.hcmsgs", good)
	write(directory, "r9.hcmsgs", nil)
	write(directory, "r6.hcmsgs.0a1b2c3d.damaged", good)
	write(directory, "r6.hcmsgs.unreadable-1", good)
	write(directory, "notes.txt", good)
	export, err := cacheBackupTestExport(&test)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect_value(t, export.conversations, 2)
	testing.expect_value(t, export.skipped, 4)

	MessageCacheWorker_finish(test.worker)
	MessageCacheWorker_free(test.worker)
	keyPath := keyBackupTestJoin(test.source.root, "profile", STORAGE_KEY_FILE_NAME)
	key := keyBackupTestReadFile(keyPath)
	key[8] = STORAGE_KEY_VERSION + 1
	assert(os.write_entire_file(keyPath, key) == nil, "expected storage.key changed")
	test.worker = MessageCacheWorker_start(test.cacheDir, threaded = false)
	export, err = cacheBackupTestExport(&test)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect_value(t, export.conversations, 0)
	testing.expect_value(t, export.skipped, 6)
	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	err = keyBackupReadFile(test.path, KEY_BACKUP_TEST_PASSPHRASE, &opened)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect_value(t, keyBackupCheckMessages(&opened.messages, nil), KeyBackupError.None)
	testing.expect_value(t, opened.messages.summary, KeyBackupMessagesSummary{})
}

@(private = "file", thread_local)
failingWrite: int

// An export that is stopped, or that the disk ends, leaves the old backup as it was and nothing
// else; an import's staging says why it stopped.
@(test)
testKeyBackupMessagesInterrupted :: proc(t: ^testing.T) {
	test: CacheBackupTest
	cacheBackupTestInit(&test, "hc85_backup_stopped")
	defer cacheBackupTestDeinit(&test)
	_, firstErr := cacheBackupTestExport(&test)
	testing.expect_value(t, firstErr, KeyBackupError.None)
	first := keyBackupTestReadFile(test.path)
	names := keyBackupTestNames(test.source.root)

	expectUnchanged :: proc(
		t: ^testing.T,
		test: ^CacheBackupTest,
		first: []u8,
		names: []string,
		loc := #caller_location,
	) {
		same := slice.equal(keyBackupTestReadFile(test.path), first)
		testing.expect(t, same, "expected the old backup", loc = loc)
		now := keyBackupTestNames(test.source.root)
		testing.expectf(t, slice.equal(now, names), "%v", now, loc = loc)
	}
	cancelled := KeyBackupProgress{cancelled = true}
	_, err := cacheBackupTestExport(&test, &cancelled)
	testing.expect_value(t, err, KeyBackupError.Cancelled)
	expectUnchanged(t, &test, first, names)

	// The keys are the first write, each chunk is another.
	defer fileWriteTestHook = nil
	for failing in 1 ..= 3 {
		failingWrite = failing
		fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
			failingWrite -= 1 if step == .Write else 0
			return step == .Write && failingWrite == 0
		}
		_, err = cacheBackupTestExport(&test)
		fileWriteTestHook = nil
		testing.expect_value(t, err, KeyBackupError.WriteFailed)
		expectUnchanged(t, &test, first, names)
	}
	// A cache file that cannot be read to the end is not passed over: the backup would lack it.
	server := keyBackupTestNames(test.cacheDir)[0]
	room := keyBackupTestJoin(test.cacheDir, server, "r5.hcmsgs")
	records := keyBackupTestReadFile(room)
	_, err = cacheBackupTestExport(&test, beforeRead = proc(path: string) {
		if strings.has_suffix(path, "r5.hcmsgs") {
			assert(os.write_entire_file(path, nil) == nil, "expected it emptied")
		}
	})
	testing.expect_value(t, err, KeyBackupError.ReadFailed)
	assert(os.write_entire_file(room, records) == nil, "expected the file put right")
	expectUnchanged(t, &test, first, names)
	when ODIN_OS == .Linux {
		full, openErr := os.open("/dev/full", {.Write})
		assert(openErr == nil, "expected a full device")
		defer os.close(full)
		_, writeErr := os.write(full, first[:10])
		testing.expect_value(t, keyBackupWriteError(writeErr), KeyBackupError.DiskFull)
	}

	opened: KeyBackupContents
	defer KeyBackupContents_deinit(&opened)
	err = keyBackupReadFile(test.path, KEY_BACKUP_TEST_PASSPHRASE, &opened)
	testing.expect_value(t, err, KeyBackupError.None)
	testing.expect_value(
		t,
		keyBackupCheckMessages(&opened.messages, &cancelled),
		KeyBackupError.Cancelled,
	)
	staged := keyBackupTestJoin(test.source.root, "staged")
	_, err = keyBackupStageMessages(&opened.messages, staged, test.source.storageKey, &cancelled)
	testing.expect_value(t, err, KeyBackupError.Cancelled)
	_, err = keyBackupStageMessages(&opened.messages, staged, test.source.storageKey, nil)
	testing.expect_value(t, err, KeyBackupError.ProfileWriteFailed) // It is there already
	assert(os.remove(test.path) == nil, "expected the backup removed")
	_, err = keyBackupStageMessages(
		&opened.messages,
		keyBackupTestJoin(test.source.root, "again"),
		test.source.storageKey,
		nil,
	)
	testing.expect_value(t, err, KeyBackupError.ReadFailed)
}
