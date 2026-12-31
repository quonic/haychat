package client

import "../common"
import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// One conversation's cache file (message_cache_file.odin): what a restart reads back, and what
// crashes, damage and deletions leave. The worker thread is not involved.

MESSAGE_CACHE_TEST_ROOM :: 5
MESSAGE_CACHE_TEST_SENDER :: 7
MESSAGE_CACHE_TEST_ACCOUNT :: 3
MESSAGE_CACHE_TEST_NOW :: 1_800_000_000_000_000

// A room, its one sender, and the profile that caches it.
MessageCacheTest :: struct {
	root:         string,
	// The cache directory of a profile, whose servers have their fingerprints for names; "" for
	// one of root's own.
	cacheDir:     string,
	roomID:       int,
	senderID:     int, // 0 for MESSAGE_CACHE_TEST_SENDER
	serverKey:    common.IdentityPublicKeyBytes,
	storageKey:   StorageKey,
	privateKey:   common.IdentityPrivateKeyBytes,
	publicKey:    common.IdentityPublicKeyBytes,
	chainID:      common.ChainID,
	conversation: MessageCacheConversation,
}

messageCacheTestInit :: proc(test: ^MessageCacheTest, name: string) {
	test.root = configTestCreateTempDir(name)
	test.roomID = MESSAGE_CACHE_TEST_ROOM
	test.serverKey = 0x51
	test.storageKey = 0x52
	test.chainID = 0x53
	ok: bool
	test.privateKey, test.publicKey, ok = common.generateIdentityKeyPair()
	assert(ok, "expected an identity key")
	messageCacheTestOpen(test)
}

// Closes the file, and opens the one of room roomID in the cache directory cacheDir.
messageCacheTestUse :: proc(test: ^MessageCacheTest, cacheDir: string, roomID: int) {
	messageCacheTestClose(test)
	test.cacheDir = cacheDir
	test.roomID = roomID
	test.conversation.expected = {}
	messageCacheTestOpen(test)
}

messageCacheTestDeinit :: proc(test: ^MessageCacheTest) {
	messageCacheTestClose(test)
	configTestRemovePathIfExists(test.root)
}

messageCacheTestPath :: proc(test: ^MessageCacheTest) -> string {
	name := messageCacheFileName(.Room, test.roomID, context.temp_allocator)
	if len(test.cacheDir) == 0 {
		return keyBackupTestJoin(test.root, "cache", "server", name)
	}
	fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(test.serverKey))
	defer delete(fingerprint)
	return keyBackupTestJoin(test.cacheDir, fingerprint, name)
}

messageCacheTestOpen :: proc(test: ^MessageCacheTest, now: i64 = MESSAGE_CACHE_TEST_NOW) {
	test.conversation = {
		key = {test.serverKey, .Room, test.roomID},
		accountUserID = MESSAGE_CACHE_TEST_ACCOUNT,
		path = strings.clone(messageCacheTestPath(test)),
		expected = test.conversation.expected,
	}
	MessageCacheConversation_load(&test.conversation, test.storageKey, now)
}

messageCacheTestClose :: proc(test: ^MessageCacheTest) {
	MessageCacheConversation_reset(&test.conversation)
	delete(test.conversation.path)
	test.conversation.path = ""
}

// A new start, which knows what the key store was told last.
messageCacheTestRestart :: proc(test: ^MessageCacheTest, now: i64 = MESSAGE_CACHE_TEST_NOW) {
	test.conversation.expected = {
		known        = true,
		fileID       = test.conversation.header.fileID,
		lastSequence = max(test.conversation.nextSequence, 1) - 1,
	}
	messageCacheTestClose(test)
	messageCacheTestOpen(test, now)
}

messageCacheTestID :: proc(number: int) -> (id: common.ClientMessageID) {
	endian.unchecked_put_u64le(id[:], u64(number))
	id[15] = 1
	return
}

messageCacheTestRef :: proc(number: int) -> MessageCacheMessageRef {
	return {MESSAGE_CACHE_TEST_SENDER, messageCacheTestID(number)}
}

// Its place in the sender's chains, which the bench fills with a thousand messages each.
messageCacheTestHeader :: proc(
	test: ^MessageCacheTest,
	number: int,
) -> (
	header: common.RoomMessageHeader,
) {
	header = {4, test.chainID, u32(number % 1000)}
	endian.unchecked_put_u32le(header.chainID[:4], u32(number / 1000))
	return
}

messageCacheTestText :: proc(number: int) -> string {
	return fmt.tprintf("cached message number %d", number)
}

// Message number, at the same place in the sender's chain; an edit of original when that is set.
// The evidence is temp-allocated.
messageCacheTestMessage :: proc(
	test: ^MessageCacheTest,
	number: int,
	original := 0,
) -> (
	message: MessageCacheMessage,
) {
	message = {
		isEdit          = original != 0,
		messageID       = 1000 + number,
		senderUserID    = test.senderID if test.senderID > 0 else MESSAGE_CACHE_TEST_SENDER,
		timeUS          = MESSAGE_CACHE_TEST_NOW + i64(number),
		clientMessageID = messageCacheTestID(number),
		identityKey     = test.publicKey,
		evidenceKind    = .RoomMessage,
	}
	if original != 0 {
		message.originalMessageID = 1000 + original
		message.originalClientMessageID = messageCacheTestID(original)
	}
	assert(common.generateRandomBytes(message.messageKey[:]), "expected a key")
	plaintext: [512]u8
	length, encoded := common.encodeSealedMessagePlaintext(
		messageCacheTestText(number),
		nil,
		plaintext[:],
		original != 0 ? messageCacheTestID(original) : nil,
	)
	assert(encoded, "expected the plaintext encoded")
	sealed := make([]u8, common.sealedRoomMessageSize(length), context.temp_allocator)
	count, err := common.sealRoomMessage(
		{test.serverKey, test.roomID, message.senderUserID, message.clientMessageID},
		messageCacheTestHeader(test, number),
		message.messageKey,
		plaintext[:length],
		test.privateKey,
		sealed,
	)
	assert(err == .None, "expected the message sealed")
	message.evidence = sealed[:count]
	return
}

// Caches messages first to last, each batch of them in one append.
messageCacheTestPut :: proc(test: ^MessageCacheTest, first, last: int, batch := 1) {
	for number in first ..= last {
		message := messageCacheTestMessage(test, number)
		err := MessageCacheConversation_put(&test.conversation, message, test.storageKey)
		assert(err == nil, "expected the message queued")
		if (number - first) % batch == batch - 1 || number == last {
			flushErr := MessageCacheConversation_flush(&test.conversation)
			assert(flushErr == nil, "expected the message written")
		}
	}
}

messageCacheTestPutEdit :: proc(test: ^MessageCacheTest, number, original: int) {
	message := messageCacheTestMessage(test, number, original)
	err := MessageCacheConversation_put(&test.conversation, message, test.storageKey)
	assert(err == nil, "expected the edit queued")
	assert(MessageCacheConversation_flush(&test.conversation) == nil, "expected it written")
}

// Looks message number up as its history row would, and opens it.
messageCacheTestLookup :: proc(
	test: ^MessageCacheTest,
	number: int,
	isEdit := false,
) -> (
	result: MessageCacheLookup,
	text: string,
	hidden: bool,
) {
	header := messageCacheTestHeader(test, number)
	found: MessageCacheFound
	result, found = MessageCacheConversation_lookup(
		&test.conversation,
		messageCacheTestRef(number),
		1000 + number,
		isEdit,
		header,
	)
	defer MessageCacheFound_deinit(&found)
	if result != .Found {
		return
	}
	plaintext, err := common.openRoomMessageEvidence(
		found.message.evidence,
		{
			test.serverKey,
			test.roomID,
			found.message.senderUserID,
			found.message.clientMessageID,
		},
		found.message.identityKey,
		found.message.messageKey,
		context.temp_allocator,
	)
	assert(err == .None, "expected the evidence opened")
	sealed, _ := common.decodeSealedRoomMessage(found.message.evidence)
	assert(sealed.header == header, "expected the message's own chain position")
	assert(found.message.timeUS == MESSAGE_CACHE_TEST_NOW + i64(number), "expected its time")
	assert(found.message.identityKey == test.publicKey, "expected its identity key")
	return result, plaintext.content, found.hidden
}

messageCacheTestExpect :: proc(
	t: ^testing.T,
	test: ^MessageCacheTest,
	first, last: int,
	expected := MessageCacheLookup.Found,
	loc := #caller_location,
) {
	for number in first ..= last {
		result, text, _ := messageCacheTestLookup(test, number)
		testing.expectf(t, result == expected, "%d: %v", number, result, loc = loc)
		if result == .Found {
			testing.expect_value(t, text, messageCacheTestText(number), loc = loc)
		}
	}
}

messageCacheTestRead :: proc(test: ^MessageCacheTest) -> []u8 {
	return keyBackupTestReadFile(messageCacheTestPath(test))
}

messageCacheTestWrite :: proc(test: ^MessageCacheTest, data: []u8) {
	path := messageCacheTestPath(test)
	assert(os.write_entire_file(path, data) == nil, "expected the file written")
}

// The records of a file: their offsets, and its end.
messageCacheTestOffsets :: proc(data: []u8) -> []int {
	offsets := make([dynamic]int, context.temp_allocator)
	offset := MESSAGE_CACHE_HEADER_SIZE
	for offset < len(data) {
		append(&offsets, offset)
		record, ok := messageCacheReadRecordHeader(data[offset:])
		assert(ok, "expected a record")
		offset += MESSAGE_CACHE_RECORD_HEADER_SIZE + record.bodyLength
	}
	append(&offsets, offset)
	return offsets[:]
}

// The file in data written anew as a build from before cursor records does it when it finds damage:
// under a new ID and key, with every record that still opens, and those of kinds that it does not
// know as they are.
messageCacheTestRewriteAsBefore :: proc(data: []u8, storageKey: StorageKey) -> []u8 {
	header, fileKey, problem := messageCacheDecodeHeader(data, storageKey)
	assert(problem == .None, "expected the header to open")
	offsets := messageCacheTestOffsets(data)
	next := header
	next.replacesFileID = header.fileID
	next.replacesSequence = u64(len(offsets) - 2)
	nextKey: MessageCacheFileKey
	nonce: MessageCacheNonce
	random := [][]u8{next.fileID[:], nextKey[:], nonce[:]}
	for bytes in random {
		assert(common.generateRandomBytes(bytes), "expected random bytes")
	}
	out := make([dynamic]u8, context.temp_allocator)
	encoded := messageCacheEncodeHeader(next, storageKey, nextKey, nonce)
	append(&out, ..encoded[:])
	opened := make([]u8, len(data), context.temp_allocator)
	sequence: u64
	for offset, index in offsets[:len(offsets) - 1] {
		record, _ := messageCacheReadRecordHeader(data[offset:])
		sealed := data[offset:offsets[index + 1]]
		body, ok := messageCacheOpenRecord(sealed, fileKey, header.fileID, opened)
		if !ok {
			continue
		}
		assert(common.generateRandomBytes(nonce[:]), "expected a nonce")
		messageCacheAppendRecord(
			&out,
			nextKey,
			next.fileID,
			sequence,
			record.kind,
			body,
			nonce,
		)
		sequence += 1
	}
	return out[:]
}

messageCacheTestNames :: proc(test: ^MessageCacheTest) -> []string {
	return keyBackupTestNames(keyBackupTestJoin(test.root, "cache", "server"))
}

// The copies beside the file, which messageCacheTestOpen made just now, have that time.
@(private = "file")
messageCacheTestExpectStamped :: proc(
	t: ^testing.T,
	test: ^MessageCacheTest,
	name: string,
	loc := #caller_location,
) {
	path := keyBackupTestJoin(test.root, "cache", "server", name)
	made, err := os.modification_time_by_path(path)
	testing.expect_value(t, err, nil, loc = loc)
	testing.expect_value(
		t,
		time.time_to_unix_nano(made) / 1000,
		i64(MESSAGE_CACHE_TEST_NOW),
		loc = loc,
	)
}

@(test)
testMessageCacheFileRestart :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_restart")
	defer messageCacheTestDeinit(&test)
	testing.expect_value(t, test.conversation.state, MessageCacheState.Ready)
	testing.expect(t, !os.exists(messageCacheTestPath(&test)), "expected no file yet")
	messageCacheTestExpect(t, &test, 1, 1, .Missing)
	messageCacheTestPut(&test, 1, 20, 7)
	messageCacheTestPutEdit(&test, 21, 4)
	// Again, as every history page does.
	size := len(messageCacheTestRead(&test))
	messageCacheTestPut(&test, 1, 20)
	testing.expect_value(t, len(messageCacheTestRead(&test)), size)

	for _ in 0 ..< 2 {
		messageCacheTestExpect(t, &test, 1, 20)
		result, text, _ := messageCacheTestLookup(&test, 21, true)
		testing.expect_value(t, result, MessageCacheLookup.Found)
		testing.expect_value(t, text, messageCacheTestText(21))
		counts := MessageCacheIndex_counts(test.conversation.index)
		testing.expect_value(t, counts, MessageCacheCounts{messages = 20, edits = 1})
		messageCacheTestRestart(&test)
		testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})
	}
	when ODIN_OS == .Linux {
		info, _ := os.stat(messageCacheTestPath(&test), context.temp_allocator)
		testing.expect_value(t, info.mode, os.perm(0o600))
		directory := keyBackupTestJoin(test.root, "cache", "server")
		directoryInfo, _ := os.stat(directory, context.temp_allocator)
		testing.expect_value(t, directoryInfo.mode, os.perm(0o700))
	}
	// Neither text nor names are in the file.
	testing.expect(t, !strings.contains(string(messageCacheTestRead(&test)), "cached message"))
}

// The replay check: another message ID, another message at the same chain position, an edit
// shown as a message. Also after a restart.
@(test)
testMessageCacheFileReplay :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_replay")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 3)
	messageCacheTestPutEdit(&test, 4, 2)
	lookup :: proc(
		test: ^MessageCacheTest,
		number, messageID: int,
		index: u32,
		isEdit := false,
	) -> MessageCacheLookup {
		result, found := MessageCacheConversation_lookup(
			&test.conversation,
			messageCacheTestRef(number),
			messageID,
			isEdit,
			messageCacheTestHeader(test, int(index)),
		)
		MessageCacheFound_deinit(&found)
		return result
	}
	for _ in 0 ..< 2 {
		testing.expect_value(t, lookup(&test, 1, 1001, 1), MessageCacheLookup.Found)
		testing.expect_value(t, lookup(&test, 1, 1050, 1), MessageCacheLookup.OtherMessage)
		testing.expect_value(t, lookup(&test, 9, 1009, 1), MessageCacheLookup.OtherMessage)
		testing.expect_value(t, lookup(&test, 4, 1004, 4), MessageCacheLookup.OtherMessage)
		testing.expect_value(t, lookup(&test, 9, 1009, 9), MessageCacheLookup.Missing)
		messageCacheTestRestart(&test)
	}
	// Nothing of it gets into the file either.
	size := len(messageCacheTestRead(&test))
	replay := messageCacheTestMessage(&test, 1)
	replay.messageID = 1050
	assert(
		MessageCacheConversation_put(&test.conversation, replay, test.storageKey) == nil,
		"expected the record written",
	)
	samePlace := messageCacheTestMessage(&test, 2)
	samePlace.clientMessageID = messageCacheTestID(77)
	assert(
		MessageCacheConversation_put(&test.conversation, samePlace, test.storageKey) == nil,
		"expected the record written",
	)
	assert(
		MessageCacheConversation_flush(&test.conversation) == nil,
		"expected the records on the disk",
	)
	testing.expect_value(t, len(messageCacheTestRead(&test)), size)
}

// Wherever an append was cut short, the records before it are read, nothing is set aside, and the
// next append goes where it was.
@(test)
testMessageCacheFileUnfinishedAppend :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_tail")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 3)
	whole := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	offsets := messageCacheTestOffsets(whole)
	testing.expect_value(t, len(offsets), 4)
	start := offsets[2]
	for length := start + 1; length < len(whole); length += 1 {
		messageCacheTestClose(&test)
		messageCacheTestWrite(&test, whole[:length])
		test.conversation.expected = {}
		messageCacheTestOpen(&test)
		damage := test.conversation.damage
		testing.expectf(t, damage == {}, "%d: %v", length, damage)
		testing.expect_value(t, test.conversation.end, i64(start))
		testing.expect_value(t, len(messageCacheTestRead(&test)), start)
		testing.expect_value(t, test.conversation.nextSequence, 2)
	}
	testing.expect_value(t, len(messageCacheTestNames(&test)), 1)
	messageCacheTestExpect(t, &test, 1, 2)
	messageCacheTestExpect(t, &test, 3, 3, .Missing)
	messageCacheTestPut(&test, 3, 5)
	messageCacheTestRestart(&test)
	messageCacheTestExpect(t, &test, 1, 5)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})

	// Space the file system set aside for an append that never came.
	messageCacheTestClose(&test)
	data := messageCacheTestRead(&test)
	zeros: [5000]u8
	padded := slice.concatenate([][]u8{data, zeros[:]}, context.temp_allocator)
	messageCacheTestWrite(&test, padded)
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})
	testing.expect_value(t, test.conversation.end, i64(len(data)))
	messageCacheTestExpect(t, &test, 1, 5)
}

// A file that ends at a record's end but before what the key store names, and an older copy of a
// file, or one of another start: named as damage, and what they hold is still there.
@(test)
testMessageCacheFileShortAndOlder :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_short")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 6)
	whole := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	offsets := messageCacheTestOffsets(whole)
	expected := MessageCacheExpected{true, test.conversation.header.fileID, 5}
	messageCacheTestClose(&test)
	messageCacheTestWrite(&test, whole[:offsets[4]])
	test.conversation.expected = expected
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{.Short})
	messageCacheTestExpect(t, &test, 1, 4)
	messageCacheTestExpect(t, &test, 5, 6, .Missing)
	// The history page brings them back.
	messageCacheTestPut(&test, 1, 6)
	messageCacheTestExpect(t, &test, 1, 6)

	// Ahead of the key store: an ordinary crash.
	test.conversation.expected = {true, test.conversation.header.fileID, 2}
	messageCacheTestClose(&test)
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})

	// Rewritten, and the key store does not know it yet; then once more with an older copy.
	old := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	expected = {true, test.conversation.header.fileID, 5}
	testing.expect(t, MessageCacheConversation_rewrite(&test.conversation, test.storageKey))
	messageCacheTestClose(&test)
	test.conversation.expected = expected
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})
	messageCacheTestExpect(t, &test, 1, 6)
	expected = {true, test.conversation.header.fileID, 5}
	messageCacheTestClose(&test)
	messageCacheTestWrite(&test, old)
	test.conversation.expected = expected
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{.OtherFile})
	messageCacheTestExpect(t, &test, 1, 6)

	// Gone altogether.
	messageCacheTestClose(&test)
	assert(os.remove(messageCacheTestPath(&test)) == nil, "expected the file removed")
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{.Missing})
	testing.expect_value(t, test.conversation.state, MessageCacheState.Ready)
	messageCacheTestExpect(t, &test, 1, 6, .Missing)
}

// Damage in the middle costs the records it is in and no others, whatever it hit: the body, the
// length, the magic, or a whole block. What did not open is kept, and the file is whole again.
@(test)
testMessageCacheFileDamage :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_damage")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 9)
	whole := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	offsets := messageCacheTestOffsets(whole)

	Damage :: struct {
		offset, length: int, // From record 4's start
		first, last:    int, // The messages it costs
	}
	recordSize := offsets[4] - offsets[3]
	cases := []Damage {
		{100, 1, 4, 4}, // The body
		{30, 1, 4, 4}, // The nonce
		{12, 1, 4, 4}, // The sequence
		{8, 1, 4, 4}, // The kind
		{4, 1, 4, 4}, // The length, by a little
		{6, 1, 4, 4}, // The length, beyond the file
		{0, 1, 4, 4}, // The magic
		{0, recordSize, 4, 4},
		{100, recordSize, 4, 5}, // A block over two records
		{-(offsets[3] - offsets[0]), 3, 1, 1}, // The first record
		{offsets[8] - offsets[3] + 70, 4, 9, 9}, // The last, whole but changed
	}
	for damage, number in cases {
		messageCacheTestClose(&test)
		for name in messageCacheTestNames(&test) {
			assert(
				os.remove(keyBackupTestJoin(test.root, "cache", "server", name)) == nil,
				"expected the cache file removed",
			)
		}
		data := slice.clone(whole, context.temp_allocator)
		for &value in data[offsets[3] + damage.offset:][:damage.length] {
			value ~= 0x15
		}
		messageCacheTestWrite(&test, data)
		test.conversation.expected = {}
		messageCacheTestOpen(&test)
		testing.expectf(
			t,
			test.conversation.damage == {.Records},
			"case %d: %v",
			number,
			test.conversation.damage,
		)
		messageCacheTestExpect(t, &test, 1, damage.first - 1)
		messageCacheTestExpect(t, &test, damage.first, damage.last, .Missing)
		messageCacheTestExpect(t, &test, damage.last + 1, 9)
		names := messageCacheTestNames(&test)
		testing.expectf(t, len(names) == 2, "case %d: %v", number, names)
		testing.expect(t, strings.has_suffix(names[1], MESSAGE_CACHE_DAMAGED_SUFFIX))
		messageCacheTestExpectStamped(t, &test, names[1])
		kept := keyBackupTestReadFile(keyBackupTestJoin(test.root, "cache", "server", names[1]))
		lost := offsets[damage.last] - offsets[damage.first - 1]
		testing.expect_value(t, len(kept), MESSAGE_CACHE_HEADER_SIZE + lost)

		// Mended by the history page, and no damage any more.
		messageCacheTestPut(&test, 1, 9)
		messageCacheTestRestart(&test)
		testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})
		messageCacheTestExpect(t, &test, 1, 9)
	}
}

// Files that are not this conversation's, or that this profile's key does not open, are moved
// aside for a week (testMessageCacheWorkerDeletesOldCopies). A newer client's is left where it is.
@(test)
testMessageCacheFileForeign :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_foreign")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 3)
	whole := slice.clone(messageCacheTestRead(&test), context.temp_allocator)

	expectAside :: proc(
		t: ^testing.T,
		test: ^MessageCacheTest,
		count: int,
		loc := #caller_location,
	) {
		damage := test.conversation.damage
		testing.expect_value(t, damage, MessageCacheDamage{.Unreadable}, loc = loc)
		testing.expect_value(t, test.conversation.state, MessageCacheState.Ready, loc = loc)
		testing.expect_value(t, len(messageCacheTestNames(test)), count, loc = loc)
		messageCacheTestExpect(t, test, 1, 3, .Missing, loc = loc)
		testing.expect(t, !os.exists(messageCacheTestPath(test)), loc = loc)
	}
	// Another room's file, another account's, another server's, another profile's.
	open :: proc(test: ^MessageCacheTest, change: proc(test: ^MessageCacheTest)) {
		messageCacheTestClose(test)
		path := strings.clone(messageCacheTestPath(test))
		test.conversation = {
			key           = {test.serverKey, .Room, MESSAGE_CACHE_TEST_ROOM},
			accountUserID = MESSAGE_CACHE_TEST_ACCOUNT,
			path          = path,
		}
		storageKey := test.storageKey
		change(test)
		MessageCacheConversation_load(&test.conversation, test.storageKey, MESSAGE_CACHE_TEST_NOW)
		test.storageKey = storageKey
	}
	changes := []proc(test: ^MessageCacheTest) {
		proc(test: ^MessageCacheTest) {test.conversation.key.id = 6},
		proc(test: ^MessageCacheTest) {test.conversation.key.kind = .Direct},
		proc(test: ^MessageCacheTest) {test.conversation.accountUserID = 4},
		proc(test: ^MessageCacheTest) {test.conversation.key.serverKey = 0x99},
		proc(test: ^MessageCacheTest) {test.storageKey = 0x99},
	}
	for change, number in changes {
		messageCacheTestWrite(&test, whole)
		open(&test, change)
		expectAside(t, &test, number + 1)
		// Its week begins now, not when the last message was written into it.
		name := fmt.tprintf("r5.hcmsgs.unreadable-%d", number + 1)
		messageCacheTestExpectStamped(t, &test, name)
	}
	// No storage key at all, a changed header, and no header.
	messageCacheTestWrite(&test, whole)
	MessageCacheConversation_reset(&test.conversation)
	MessageCacheConversation_load(&test.conversation, nil, MESSAGE_CACHE_TEST_NOW)
	expectAside(t, &test, 6)
	changed := slice.clone(whole, context.temp_allocator)
	changed[70] ~= 1
	messageCacheTestWrite(&test, changed)
	open(&test, proc(test: ^MessageCacheTest) {})
	expectAside(t, &test, 7)
	messageCacheTestWrite(&test, whole[:100])
	open(&test, proc(test: ^MessageCacheTest) {})
	expectAside(t, &test, 8)

	for offset in ([]int{8, 9}) {
		newer := slice.clone(whole, context.temp_allocator)
		newer[offset] = 2
		messageCacheTestWrite(&test, newer)
		messageCacheTestClose(&test)
		messageCacheTestOpen(&test)
		testing.expect_value(t, test.conversation.state, MessageCacheState.Unavailable)
		messageCacheTestExpect(t, &test, 1, 3, .Missing)
		messageCacheTestPut(&test, 1, 3)
		testing.expect(t, slice.equal(messageCacheTestRead(&test), newer), "expected it left alone")
	}

	// A record moved from one place in the file to another.
	offsets := messageCacheTestOffsets(whole)
	swapped := slice.concatenate(
		[][]u8 {
			whole[:offsets[0]],
			whole[offsets[1]:offsets[2]],
			whole[offsets[0]:offsets[1]],
			whole[offsets[2]:],
		},
		context.temp_allocator,
	)
	messageCacheTestClose(&test)
	messageCacheTestWrite(&test, swapped)
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{.Records})
	messageCacheTestExpect(t, &test, 2, 3)
	messageCacheTestExpect(t, &test, 1, 1, .Missing)
}

messageCacheTestRemove :: proc(
	test: ^MessageCacheTest,
	number: int,
	signed: bool,
	now: i64 = MESSAGE_CACHE_TEST_NOW,
) -> MessageCacheRemove {
	remove := MessageCacheRemove {
		senderUserID    = MESSAGE_CACHE_TEST_SENDER,
		messageID       = 1000 + number,
		clientMessageID = messageCacheTestID(number),
		signedBy        = common.VerifyingKey(test.publicKey),
	}
	if signed {
		ok: bool
		remove.signature, ok = common.signRoomMessageDelete(
			{
				serverIdentityPublicKey = test.serverKey,
				conversationID = MESSAGE_CACHE_TEST_ROOM,
				senderUserID = MESSAGE_CACHE_TEST_SENDER,
				original = messageCacheTestID(number),
			},
			test.privateKey,
		)
		assert(ok, "expected the delete signed")
	}
	return remove
}

// Whether any of data that was in the file at a record's place is still there.
messageCacheTestIsErased :: proc(before, after: []u8, offset, end: int) -> bool {
	return messageCacheRecordIsZeroed(after[offset:end]) && string(after[offset:][:4]) == "HCR1"
}

// The author's delete erases the message and its edits at once, and nothing else; the file then
// opens without damage, and the message stays known as deleted, also after a rewrite.
@(test)
testMessageCacheFileAuthorDelete :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_delete")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 4)
	messageCacheTestPutEdit(&test, 5, 2)
	messageCacheTestPutEdit(&test, 6, 3)
	messageCacheTestPutEdit(&test, 7, 2)
	before := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	offsets := messageCacheTestOffsets(before)
	remove := messageCacheTestRemove(&test, 2, true)
	err := MessageCacheConversation_remove(&test.conversation, remove, MESSAGE_CACHE_TEST_NOW)
	testing.expect_value(t, err, nil)
	after := messageCacheTestRead(&test)
	for number in 1 ..= 7 {
		erased := messageCacheTestIsErased(before, after, offsets[number - 1], offsets[number])
		testing.expectf(t, erased == (number == 2 || number == 5 || number == 7), "%d", number)
	}
	for round in 0 ..< 3 {
		messageCacheTestExpect(t, &test, 1, 1)
		messageCacheTestExpect(t, &test, 2, 2, .DeletedByAuthor)
		messageCacheTestExpect(t, &test, 3, 4)
		edit, _, _ := messageCacheTestLookup(&test, 5, true)
		testing.expect_value(t, edit, MessageCacheLookup.DeletedByAuthor)
		edit, _, _ = messageCacheTestLookup(&test, 6, true)
		testing.expect_value(t, edit, MessageCacheLookup.Found)
		if round == 1 {
			testing.expect(t, MessageCacheConversation_rewrite(&test.conversation, test.storageKey))
			testing.expect(t, len(messageCacheTestRead(&test)) < len(after), "expected it smaller")
		}
		messageCacheTestRestart(&test)
		testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})
	}
	// It never comes back, whatever the server lists, and neither does an edit of it.
	size := len(messageCacheTestRead(&test))
	messageCacheTestPut(&test, 2, 2)
	messageCacheTestPutEdit(&test, 8, 2)
	testing.expect_value(t, len(messageCacheTestRead(&test)), size)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 1)
}

// The author has another identity key by now, or none that this client knows: a delete signed with
// the one the message was verified with is no more than the server's word, which the server can
// take back.
@(test)
testMessageCacheFileEarlierIdentityDelete :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_earlier_delete")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 3)
	pins := []Maybe(common.VerifyingKey) {
		common.VerifyingKey(common.IdentityPublicKeyBytes(0x77)),
		nil,
		common.VerifyingKey(test.publicKey),
	}
	for pin, index in pins {
		remove := messageCacheTestRemove(&test, index + 1, true)
		remove.signedBy = pin
		err := MessageCacheConversation_remove(&test.conversation, remove, MESSAGE_CACHE_TEST_NOW)
		testing.expect_value(t, err, nil)
	}
	testing.expect_value(
		t,
		MessageCacheIndex_counts(test.conversation.index),
		MessageCacheCounts{hidden = 2, erased = 1},
	)
	messageCacheTestExpect(t, &test, 3, 3, .DeletedByAuthor)
	for number in 1 ..= 2 {
		ref := messageCacheTestRef(number)
		err := MessageCacheConversation_relist(&test.conversation, ref, MESSAGE_CACHE_TEST_NOW)
		testing.expect_value(t, err, nil)
	}
	messageCacheTestExpect(t, &test, 1, 2)
	messageCacheTestRestart(&test, MESSAGE_CACHE_TEST_NOW + MESSAGE_CACHE_HOLD_US)
	messageCacheTestExpect(t, &test, 1, 2)
	free_all(context.temp_allocator)
}

// A crash between the Removed record and the zeros: the next start erases, and shows nothing of
// it before.
@(test)
testMessageCacheFileUnfinishedErase :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_unerased")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 3)
	messageCacheTestPutEdit(&test, 4, 2)
	before := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	offsets := messageCacheTestOffsets(before)
	remove := messageCacheTestRemove(&test, 2, true)
	err := MessageCacheConversation_remove(&test.conversation, remove, MESSAGE_CACHE_TEST_NOW)
	testing.expect_value(t, err, nil)
	erased := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	// As if none, or half, of the zeros were written.
	for half in ([]int{0, 40}) {
		messageCacheTestClose(&test)
		data := slice.clone(erased, context.temp_allocator)
		copy(data[offsets[1] + half:offsets[2]], before[offsets[1] + half:])
		copy(data[offsets[3]:offsets[4]], before[offsets[3]:])
		messageCacheTestWrite(&test, data)
		messageCacheTestOpen(&test)
		testing.expect_value(t, test.conversation.damage, MessageCacheDamage{})
		testing.expect(t, slice.equal(messageCacheTestRead(&test), erased), "expected it erased")
		messageCacheTestExpect(t, &test, 2, 2, .DeletedByAuthor)
		messageCacheTestExpect(t, &test, 3, 3)
	}
}

// Without the author's signature the message is hidden for a week, comes back when the server
// lists it again, and is erased after that week. A signature that is not the author's counts for
// nothing.
@(test)
testMessageCacheFileServerRemoval :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_server_removal")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 4)
	day :: i64(24 * 60 * 60 * 1_000_000)
	now := i64(MESSAGE_CACHE_TEST_NOW)
	conversation := &test.conversation
	forged := messageCacheTestRemove(&test, 2, true)
	forged.signature[10] ~= 1
	otherMessage := messageCacheTestRemove(&test, 3, true)
	otherMessage.signature = messageCacheTestRemove(&test, 4, true).signature
	for remove in ([]MessageCacheRemove{forged, otherMessage}) {
		testing.expect_value(t, MessageCacheConversation_remove(conversation, remove, now), nil)
	}
	eraseAt := MessageCacheConversation_eraseAt(conversation).? or_else 0
	testing.expect_value(t, eraseAt, now + 7 * day)
	for number in 2 ..= 3 {
		result, text, hidden := messageCacheTestLookup(&test, number)
		testing.expect_value(t, result, MessageCacheLookup.Found)
		testing.expect_value(t, text, messageCacheTestText(number))
		testing.expect(t, hidden, "expected it hidden")
	}
	// Listed again.
	err := MessageCacheConversation_relist(conversation, messageCacheTestRef(3), now)
	testing.expect_value(t, err, nil)
	messageCacheTestRestart(&test, now + 6 * day)
	_, _, hidden := messageCacheTestLookup(&test, 3)
	testing.expect(t, !hidden, "expected it shown again")
	_, _, hidden = messageCacheTestLookup(&test, 2)
	testing.expect(t, hidden, "expected it still hidden")
	// A clock that was wrong: the week starts again.
	messageCacheTestRestart(&test, now - 3 * day)
	messageCacheTestRestart(&test, now + 3 * day)
	_, _, hidden = messageCacheTestLookup(&test, 2)
	testing.expect(t, hidden, "expected it still hidden")
	messageCacheTestRestart(&test, now + 4 * day)
	messageCacheTestExpect(t, &test, 2, 2, .Missing)
	messageCacheTestExpect(t, &test, 3, 4)
	messageCacheTestRestart(&test, now + 30 * day)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
	messageCacheTestExpect(t, &test, 3, 4)
	// The server has it after all: it is cached again, and its author can still delete it.
	messageCacheTestPut(&test, 2, 2)
	testing.expect(t, MessageCacheConversation_rewrite(conversation, test.storageKey))
	messageCacheTestRestart(&test)
	messageCacheTestExpect(t, &test, 1, 4)
	remove := messageCacheTestRemove(&test, 2, true)
	remove.clientMessageID = {} // Not loaded in the view: only its message ID is known
	testing.expect_value(t, MessageCacheConversation_remove(conversation, remove, now), nil)
	messageCacheTestExpect(t, &test, 2, 2, .DeletedByAuthor)
}

// A history page hides what it should list and does not: between its oldest and newest row, above
// them on the newest page, and only when it was asked for after the message was cached.
@(test)
testMessageCacheFilePages :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_pages")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 10)
	conversation := &test.conversation
	now := i64(MESSAGE_CACHE_TEST_NOW)
	hidden :: proc(test: ^MessageCacheTest) -> (numbers: [dynamic]int) {
		numbers = make([dynamic]int, context.temp_allocator)
		for number in 1 ..= 10 {
			if _, _, isHidden := messageCacheTestLookup(test, number); isHidden {
				append(&numbers, number)
			}
		}
		return
	}
	rows :: proc(numbers: ..int) -> []MessageCachePageRow {
		result := make([]MessageCachePageRow, len(numbers), context.temp_allocator)
		for number, index in numbers {
			result[index] = {1000 + number, messageCacheTestRef(number), false}
		}
		return result
	}
	page := MessageCachePage {
		low    = 1004,
		high   = 1007,
		serial = conversation.serial,
		rows   = rows(4, 5, 6, 7),
	}
	testing.expect_value(t, MessageCacheConversation_applyPage(conversation, page, now), nil)
	testing.expect_value(t, len(hidden(&test)), 0)

	// Asked for before message 6 was cached: it may simply not have been there yet.
	page.rows = rows(4, 5, 7)
	page.serial = 5
	testing.expect_value(t, MessageCacheConversation_applyPage(conversation, page, now), nil)
	testing.expect_value(t, len(hidden(&test)), 0)
	page.serial = conversation.serial
	testing.expect_value(t, MessageCacheConversation_applyPage(conversation, page, now), nil)
	testing.expect(t, slice.equal(hidden(&test)[:], []int{6}), "expected 6 hidden")

	// The newest page speaks for everything above its oldest row, and for nothing below it: the
	// history of somebody who was added again begins there.
	page = {
		low    = 1008,
		high   = max(int),
		serial = conversation.serial,
		rows   = rows(8, 9),
	}
	testing.expect_value(t, MessageCacheConversation_applyPage(conversation, page, now), nil)
	testing.expect(t, slice.equal(hidden(&test)[:], []int{6, 10}), "expected 10 hidden too")

	// A message ID the server gave out again is another message.
	page = {
		low    = 1002,
		high   = 1003,
		serial = conversation.serial,
		rows   = {{1002, messageCacheTestRef(50), false}, {1003, messageCacheTestRef(3), false}},
	}
	testing.expect_value(t, MessageCacheConversation_applyPage(conversation, page, now), nil)
	testing.expect(t, slice.equal(hidden(&test)[:], []int{2, 6, 10}), "expected 2 hidden too")

	// What a restart read from the file was cached before any page of this run.
	messageCacheTestRestart(&test)
	page = {
		low    = 1003,
		high   = 1004,
		serial = 0,
		rows   = rows(3),
	}
	testing.expect_value(t, MessageCacheConversation_applyPage(conversation, page, now), nil)
	testing.expect(t, slice.equal(hidden(&test)[:], []int{2, 4, 6, 10}), "expected 4 hidden too")
}

@(private = "file", thread_local)
failingFlushes: int
@(private = "file", thread_local)
failingFlushAt: int

@(private = "file")
failFlushAt :: proc(step: FileWriteStep, path: string) -> bool {
	if step != .Flush {
		return false
	}
	failingFlushes += 1
	return failingFlushes == failingFlushAt
}

// A full disk, or a failed fsync, leaves the file as it was, and the message is taken later. An
// author's delete erases all the same, and what it left out is written when there is room again.
@(test)
testMessageCacheFileFailedWrites :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_failed_writes")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 5)
	conversation := &test.conversation
	before := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	defer fileWriteTestHook = nil

	fileWriteTestHook = failFlushAt
	failingFlushes, failingFlushAt = 0, 1
	message := messageCacheTestMessage(&test, 6)
	assert(
		MessageCacheConversation_put(conversation, message, test.storageKey) == nil,
		"expected the record written",
	)
	testing.expect(t, MessageCacheConversation_flush(conversation) != nil, "expected an error")
	testing.expect(t, slice.equal(messageCacheTestRead(&test), before), "expected it unchanged")
	messageCacheTestExpect(t, &test, 6, 6, .Missing)
	failingFlushes = 0
	testing.expect(t, !MessageCacheConversation_rewrite(conversation, test.storageKey))
	testing.expect(t, slice.equal(messageCacheTestRead(&test), before), "expected it unchanged")
	testing.expect_value(t, len(messageCacheTestNames(&test)), 1)

	// The Removed record did not reach the disk: the message is erased without it.
	offsets := messageCacheTestOffsets(before)
	failingFlushes = 0
	remove := messageCacheTestRemove(&test, 2, true)
	err := MessageCacheConversation_remove(conversation, remove, MESSAGE_CACHE_TEST_NOW)
	testing.expect(t, err != nil, "expected an error")
	erased := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	testing.expect_value(t, len(erased), len(before))
	testing.expect(
		t,
		messageCacheTestIsErased(before, erased, offsets[1], offsets[2]) &&
		slice.equal(erased[:offsets[1]], before[:offsets[1]]) &&
		slice.equal(erased[offsets[2]:], before[offsets[2]:]),
		"expected message 2 erased and nothing else changed",
	)
	messageCacheTestExpect(t, &test, 2, 2, .DeletedByAuthor)
	testing.expect(t, MessageCacheConversation_owes(conversation), "expected its record owed")
	// So does the next one, whose first flush fails with the record that is owed.
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Flush
	}
	remove = messageCacheTestRemove(&test, 4, true)
	err = MessageCacheConversation_remove(conversation, remove, MESSAGE_CACHE_TEST_NOW)
	testing.expect(t, err != nil, "expected an error")
	erased = slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	testing.expect(
		t,
		messageCacheTestIsErased(before, erased, offsets[3], offsets[4]),
		"expected message 4 erased",
	)
	fileWriteTestHook = nil

	// Ended before there was room again: the zeros cost the two messages and nothing else.
	expected := conversation.expected
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{.Records})
	messageCacheTestExpect(t, &test, 1, 1)
	messageCacheTestExpect(t, &test, 2, 2, .Missing)
	messageCacheTestExpect(t, &test, 3, 3)
	messageCacheTestExpect(t, &test, 4, 4, .Missing)
	messageCacheTestExpect(t, &test, 5, 5)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 1)

	// Room again: the next append brings the records that are owed.
	messageCacheTestClose(&test)
	messageCacheTestWrite(&test, before)
	conversation.expected = expected
	messageCacheTestOpen(&test)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Flush
	}
	for number in ([]int{2, 4}) {
		remove = messageCacheTestRemove(&test, number, true)
		err = MessageCacheConversation_remove(conversation, remove, MESSAGE_CACHE_TEST_NOW)
		testing.expect(t, err != nil, "expected an error")
	}
	fileWriteTestHook = nil
	messageCacheTestPut(&test, 6, 6)
	testing.expect(t, !MessageCacheConversation_owes(conversation), "expected them written")
	for _ in 0 ..< 2 {
		messageCacheTestExpect(t, &test, 2, 2, .DeletedByAuthor)
		messageCacheTestExpect(t, &test, 4, 4, .DeletedByAuthor)
		messageCacheTestExpect(t, &test, 5, 6)
		messageCacheTestRestart(&test)
		testing.expect_value(t, conversation.damage, MessageCacheDamage{})
	}

	// One that the server had removed comes back when the server lists it again, also when its
	// erasure was not written down yet.
	remove = messageCacheTestRemove(&test, 5, false)
	err = MessageCacheConversation_remove(conversation, remove, MESSAGE_CACHE_TEST_NOW)
	testing.expect_value(t, err, nil)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Flush
	}
	MessageCacheConversation_expire(
		conversation,
		MESSAGE_CACHE_TEST_NOW + MESSAGE_CACHE_HOLD_US,
	)
	fileWriteTestHook = nil
	testing.expect(t, MessageCacheConversation_owes(conversation), "expected its record owed")
	messageCacheTestPut(&test, 5, 5)
	messageCacheTestExpect(t, &test, 5, 5)
	messageCacheTestRestart(&test)
	messageCacheTestExpect(t, &test, 5, 6)
}

// The cursor is a record behind what it covers. It is kept when the file is written anew, it is not
// written when something before it was not, and it does not count when something before it is gone,
// also when that left no trace but its number.
@(test)
testMessageCacheFileCursor :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_cursor")
	defer messageCacheTestDeinit(&test)
	conversation := &test.conversation
	defer fileWriteTestHook = nil
	move :: proc(test: ^MessageCacheTest, changeID: int, losses: u64) -> bool {
		change := MessageCacheCursorChange{{historyID = {0 = 7}, changeID = changeID}, losses}
		taken, err := MessageCacheConversation_moveCursor(
			&test.conversation,
			change,
			test.storageKey,
		)
		assert(err == nil, "expected the cursor queued or refused")
		return taken
	}
	messageCacheTestPut(&test, 1, 3)
	testing.expect(t, move(&test, 30, 0))
	testing.expect_value(t, MessageCacheConversation_flush(conversation), nil)
	testing.expect_value(t, conversation.cursor.changeID, 30)
	testing.expect(t, MessageCacheConversation_rewrite(conversation, test.storageKey))
	testing.expect_value(t, conversation.cursor.changeID, 30)
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.cursor.changeID, 30)

	// A message and its cursor in one append that fails.
	fileWriteTestHook = failFlushAt
	failingFlushes, failingFlushAt = 0, 1
	message := messageCacheTestMessage(&test, 4)
	assert(
		MessageCacheConversation_put(conversation, message, test.storageKey) == nil,
		"expected the record written",
	)
	losses := conversation.losses
	testing.expect(t, move(&test, 40, losses))
	testing.expect(t, MessageCacheConversation_flush(conversation) != nil, "expected an error")
	fileWriteTestHook = nil
	testing.expect(t, conversation.cursorRefused)
	testing.expect_value(t, conversation.losses, losses + 1)
	testing.expect_value(t, conversation.cursor.changeID, 30)
	testing.expect(t, !move(&test, 40, losses), "it does not know of the loss")

	messageCacheTestPut(&test, 4, 5)
	testing.expect(t, move(&test, 50, losses + 1))
	testing.expect_value(t, MessageCacheConversation_flush(conversation), nil)
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.cursor.changeID, 50)
	// Message 4 is cut out, to the byte: the numbers of the records jump.
	data := messageCacheTestRead(&test)
	offsets := messageCacheTestOffsets(data)
	testing.expect_value(t, len(offsets), 8)
	cut := slice.concatenate(
		[][]u8{data[:offsets[4]], data[offsets[5]:]},
		context.temp_allocator,
	)
	messageCacheTestClose(&test)
	messageCacheTestWrite(&test, cut)
	messageCacheTestOpen(&test)
	testing.expect_value(t, conversation.cursor.changeID, 30)
	messageCacheTestExpect(t, &test, 4, 4, .Missing)
	messageCacheTestExpect(t, &test, 5, 5)
}

// A build from before cursor records finds a damaged part and writes the file anew without it, with
// the cursor that stood behind it. Nothing in the new file is damaged, and the key store does not
// say otherwise, but that cursor is not the new file's.
@(test)
testMessageCacheFileCursorAfterAnOlderBuild :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_cursor_older")
	defer messageCacheTestDeinit(&test)
	conversation := &test.conversation
	move :: proc(test: ^MessageCacheTest, changeID: int) {
		change := MessageCacheCursorChange {
			{historyID = {0 = 7}, changeID = changeID},
			test.conversation.losses,
		}
		taken, err := MessageCacheConversation_moveCursor(
			&test.conversation,
			change,
			test.storageKey,
		)
		assert(taken && err == nil, "expected the cursor queued")
		assert(MessageCacheConversation_flush(&test.conversation) == nil, "expected it written")
	}
	messageCacheTestPut(&test, 1, 1)
	move(&test, 10)
	messageCacheTestPut(&test, 2, 3)
	move(&test, 30)
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.cursor.changeID, 30)
	conversation.expected = {
		known        = true,
		fileID       = conversation.header.fileID,
		lastSequence = conversation.nextSequence - 1,
	}

	data := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	messageCacheTestClose(&test)
	data[messageCacheTestOffsets(data)[2] + 100] ~= 1 // Message 2
	messageCacheTestWrite(&test, messageCacheTestRewriteAsBefore(data, test.storageKey))
	messageCacheTestOpen(&test)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
	messageCacheTestExpect(t, &test, 1, 1)
	messageCacheTestExpect(t, &test, 2, 2, .Missing)
	messageCacheTestExpect(t, &test, 3, 3)
	testing.expect_value(t, conversation.cursor.changeID, 0)
	testing.expect_value(t, conversation.cursorBytes, 0)

	// The file's own cursor counts, and writing it anew here takes that one with it and no other.
	messageCacheTestPut(&test, 2, 2)
	move(&test, 30)
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.cursor.changeID, 30)
	testing.expect(t, MessageCacheConversation_rewrite(conversation, test.storageKey))
	testing.expect_value(t, len(messageCacheTestOffsets(messageCacheTestRead(&test))) - 1, 4)
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.cursor.changeID, 30)
	messageCacheTestExpect(t, &test, 1, 3)
	free_all(context.temp_allocator)
}

// What did not read may be what somebody deletes: their delete takes the copies of the damaged
// parts, also when the file does not know the message. Nobody else's word does.
@(test)
testMessageCacheFileDeleteReachesDamagedParts :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_delete_damaged")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 5)
	conversation := &test.conversation
	offsets := messageCacheTestOffsets(messageCacheTestRead(&test))
	damage :: proc(test: ^MessageCacheTest, offset: int) {
		data := slice.clone(messageCacheTestRead(test), context.temp_allocator)
		messageCacheTestClose(test)
		data[offset] ~= 1
		messageCacheTestWrite(test, data)
		messageCacheTestOpen(test)
	}
	remove :: proc(t: ^testing.T, test: ^MessageCacheTest, remove: MessageCacheRemove) {
		err := MessageCacheConversation_remove(&test.conversation, remove, MESSAGE_CACHE_TEST_NOW)
		testing.expect_value(t, err, nil)
	}
	damage(&test, offsets[1] + 100)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 2)
	stray := keyBackupTestJoin(test.root, "cache", "server", "r5.hcmsgs.mine.damaged")
	other := keyBackupTestJoin(test.root, "cache", "server", "r55.hcmsgs.0a1b2c3d.damaged")
	for path in ([]string{stray, other}) {
		assert(os.write_entire_file(path, "theirs") == nil, "expected a file")
	}

	// The server's word, a delete under another key, and one of another message.
	remove(t, &test, messageCacheTestRemove(&test, 2, false))
	forged := messageCacheTestRemove(&test, 2, true)
	forged.signedBy = common.VerifyingKey(common.IdentityPublicKeyBytes(0x77))
	remove(t, &test, forged)
	forged = messageCacheTestRemove(&test, 2, true)
	forged.clientMessageID = messageCacheTestID(3)
	remove(t, &test, forged)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 4)
	// The lost message's own, after a restart too.
	messageCacheTestRestart(&test)
	remove(t, &test, messageCacheTestRemove(&test, 2, true))
	names := messageCacheTestNames(&test)
	testing.expect(
		t,
		slice.equal(
			names,
			[]string{"r5.hcmsgs", "r5.hcmsgs.mine.damaged", "r55.hcmsgs.0a1b2c3d.damaged"},
		),
		fmt.tprint("expected only this conversation's damaged part gone, got", names),
	)
	// And that of a message which is in the file again.
	offsets = messageCacheTestOffsets(messageCacheTestRead(&test))
	damage(&test, offsets[1] + 100)
	messageCacheTestPut(&test, 3, 3)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 4)
	remove(t, &test, messageCacheTestRemove(&test, 3, true))
	testing.expect_value(t, len(messageCacheTestNames(&test)), 3)
	messageCacheTestExpect(t, &test, 1, 1)
	messageCacheTestExpect(t, &test, 4, 5)
}

// A page lists a deleted message again and again. Once its delete was carried out here, a copy of
// damaged parts made after that stays for its week. One from before goes, should it still be there.
@(test)
testMessageCacheFileDeleteListedAgain :: proc(t: ^testing.T) {
	SECOND :: 1_000_000
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_delete_again")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 5)
	conversation := &test.conversation
	deleted := messageCacheTestRemove(&test, 2, true)
	for minute in 0 ..< i64(2) {
		err := MessageCacheConversation_remove(
			conversation,
			deleted,
			MESSAGE_CACHE_TEST_NOW + minute * 60 * SECOND,
		)
		testing.expect_value(t, err, nil)
	}
	data := messageCacheTestRead(&test)
	offsets := messageCacheTestOffsets(data)
	messageCacheTestClose(&test)
	data[offsets[3] + 100] ~= 1
	messageCacheTestWrite(&test, data)
	now: i64 = MESSAGE_CACHE_TEST_NOW + 3600 * SECOND
	messageCacheTestOpen(&test, now)
	names := messageCacheTestNames(&test)
	testing.expect_value(t, len(names), 2)
	for restart in ([]bool{false, true}) {
		if restart {
			messageCacheTestRestart(&test, now)
		}
		err := MessageCacheConversation_remove(conversation, deleted, now + SECOND)
		testing.expect_value(t, err, nil)
		testing.expect_value(t, len(messageCacheTestNames(&test)), 2)
		testing.expect(t, conversation.hasDamaged, "expected the copy still known")
	}
	// The same copy as it would be if it were older than the delete.
	damaged := keyBackupTestJoin(test.root, "cache", "server", names[1])
	assert(messageCacheStampCopy(damaged, MESSAGE_CACHE_TEST_NOW - SECOND) == nil, "stamped")
	err := MessageCacheConversation_remove(conversation, deleted, now + SECOND)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 1)
	testing.expect(t, !conversation.hasDamaged, "expected no copy left")
}

// A history full of messages their authors deleted before this client ever saw them: each delete is
// noted once, however often a page lists it, and the message is not taken when it comes after all.
@(test)
testMessageCacheFileNotesDeletesOfUnknownMessages :: proc(t: ^testing.T) {
	HOUR :: 3600 * 1_000_000
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_unknown")
	defer messageCacheTestDeinit(&test)
	conversation := &test.conversation
	remove :: proc(
		test: ^MessageCacheTest,
		number: int,
		signed := true,
		now: i64 = MESSAGE_CACHE_TEST_NOW,
		hasKey := true,
	) -> int {
		err := MessageCacheConversation_remove(
			&test.conversation,
			messageCacheTestRemove(test, number, signed),
			now,
			hasKey ? test.storageKey : nil,
		)
		assert(err == nil, "expected the delete taken")
		return len(test.conversation.pendingRecords)
	}
	flush :: proc(test: ^MessageCacheTest) -> int {
		assert(MessageCacheConversation_flush(&test.conversation) == nil, "expected it written")
		return len(messageCacheTestRead(test))
	}

	// Without a file, and nothing to start one with; and only the server's word.
	testing.expect_value(t, remove(&test, 21, hasKey = false), 0)
	testing.expect_value(t, remove(&test, 21, signed = false), 0)
	testing.expect(t, conversation.handle == nil, "expected no file")
	// They are written together, and none of them twice.
	for number in 21 ..= 23 {
		testing.expect_value(t, remove(&test, number), number - 20)
	}
	testing.expect_value(t, remove(&test, 22), 0)
	size := flush(&test)
	testing.expect_value(t, len(messageCacheTestOffsets(messageCacheTestRead(&test))) - 1, 3)
	for restart in ([]bool{false, true}) {
		if restart {
			messageCacheTestRestart(&test)
		}
		for number in 21 ..= 23 {
			testing.expect_value(t, remove(&test, number), 0)
		}
		testing.expect_value(t, flush(&test), size)
	}
	// The same message under another message ID is the same delete.
	moved := messageCacheTestRemove(&test, 21, true)
	moved.messageID += 1
	err := MessageCacheConversation_remove(conversation, moved, MESSAGE_CACHE_TEST_NOW)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, flush(&test), size)

	// The messages come after their deletes, and so do edits; one delete is not written yet.
	testing.expect_value(t, remove(&test, 24), 1)
	messageCacheTestPutEdit(&test, 31, 24)
	messageCacheTestPut(&test, 24, 24)
	messageCacheTestPut(&test, 21, 21)
	messageCacheTestPutEdit(&test, 30, 22)
	messageCacheTestExpect(t, &test, 21, 24, .DeletedByAuthor)
	messageCacheTestPut(&test, 1, 5)
	size = flush(&test)
	testing.expect_value(t, len(messageCacheTestOffsets(messageCacheTestRead(&test))) - 1, 9)
	testing.expect_value(
		t,
		MessageCacheIndex_counts(conversation.index),
		MessageCacheCounts{messages = 5, erased = 4},
	)

	// What becomes damaged later stays, however often the old deletes are listed; the first
	// delete that is new takes it.
	data := messageCacheTestRead(&test)
	offsets := messageCacheTestOffsets(data)
	messageCacheTestClose(&test)
	data[offsets[len(offsets) - 2] + 100] ~= 1
	messageCacheTestWrite(&test, data)
	messageCacheTestOpen(&test, MESSAGE_CACHE_TEST_NOW + HOUR)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{.Records})
	messageCacheTestExpect(t, &test, 21, 24, .DeletedByAuthor)
	for number in 21 ..= 24 {
		remove(&test, number, now = MESSAGE_CACHE_TEST_NOW + 2 * HOUR)
		testing.expect_value(t, len(messageCacheTestNames(&test)), 2)
	}
	err = MessageCacheConversation_remove(conversation, moved, MESSAGE_CACHE_TEST_NOW + 2 * HOUR)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 2)
	remove(&test, 25, now = MESSAGE_CACHE_TEST_NOW + 2 * HOUR)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 1)
	messageCacheTestExpect(t, &test, 1, 4)
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
	messageCacheTestExpect(t, &test, 25, 25, .Missing) // It was not written: listed again later
	messageCacheTestExpect(t, &test, 21, 24, .DeletedByAuthor)

	// An edit of a message that is there, and that waits to be written, goes with the message.
	edit := messageCacheTestMessage(&test, 32, 1)
	err = MessageCacheConversation_put(conversation, edit, test.storageKey)
	testing.expect_value(t, err, nil)
	testing.expect_value(t, remove(&test, 1), 0)
	flush(&test)
	testing.expect_value(
		t,
		MessageCacheIndex_counts(conversation.index),
		MessageCacheCounts{messages = 3, erased = 5},
	)
}

// A record that did not read when it was wanted is still in the file when the message is taken
// again. The author's delete erases both, and those of its edits, also when the client ends before
// that and then has no room for a new file.
@(test)
testMessageCacheFileErasesEveryRecord :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_every_record")
	defer messageCacheTestDeinit(&test)
	conversation := &test.conversation
	messageCacheTestPut(&test, 1, 3)
	messageCacheTestPutEdit(&test, 4, 2)
	messageCacheTestPutEdit(&test, 5, 3)
	for number in 2 ..= 5 {
		ref := messageCacheTestRef(number)
		entry := MessageCacheIndex_find(&conversation.index, ref)
		MessageCacheConversation_forgetRecord(conversation, ref, entry.sequence)
	}
	messageCacheTestPut(&test, 2, 3)
	messageCacheTestPutEdit(&test, 6, 2)
	messageCacheTestPutEdit(&test, 4, 2)
	messageCacheTestPutEdit(&test, 5, 3)
	// Records 0 to 9: 1 2 3 4 5, then 2 3 6 4 5.
	before := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	offsets := messageCacheTestOffsets(before)
	assert(len(offsets) == 11, "expected ten records")
	remove := messageCacheTestRemove(&test, 2, true)
	err := MessageCacheConversation_remove(conversation, remove, MESSAGE_CACHE_TEST_NOW)
	testing.expect_value(t, err, nil)
	after := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	isTwos := [10]bool{1 = true, 3 = true, 5 = true, 7 = true, 8 = true}
	for expected, record in isTwos {
		erased := messageCacheTestIsErased(before, after, offsets[record], offsets[record + 1])
		testing.expectf(t, erased == expected, "record %d: %v", record, erased)
	}
	testing.expect_value(t, len(conversation.index.older), 2)

	// The client ended before the zeros, and nothing can be written anew.
	messageCacheTestClose(&test)
	crashed := slice.concatenate([][]u8{before, after[len(before):]}, context.temp_allocator)
	messageCacheTestWrite(&test, crashed)
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Create
	}
	messageCacheTestOpen(&test)
	fileWriteTestHook = nil
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
	after = messageCacheTestRead(&test)
	testing.expect_value(t, len(after), len(crashed))
	for expected, record in isTwos {
		erased := messageCacheTestIsErased(before, after, offsets[record], offsets[record + 1])
		testing.expectf(t, erased == expected, "record %d after a crash: %v", record, erased)
	}
	// With room again only the newest records are left.
	for number in 1 ..= 3 {
		expected := number == 2 ? MessageCacheLookup.DeletedByAuthor : .Found
		messageCacheTestExpect(t, &test, number, number, expected)
	}
	messageCacheTestRestart(&test)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
	testing.expect_value(t, len(conversation.index.older), 0)
	testing.expect_value(
		t,
		MessageCacheIndex_counts(conversation.index),
		MessageCacheCounts{messages = 2, edits = 1, erased = 1},
	)
	testing.expect_value(t, len(messageCacheTestOffsets(messageCacheTestRead(&test))) - 1, 4)
	testing.expect_value(t, len(messageCacheTestNames(&test)), 1)
}

// The key store hears of a file up to ten seconds after it was made. When the client ends before
// that, the file is still known as the successor of the one the key store names, also when it was
// written anew twice.
@(test)
testMessageCacheFileRewrittenTwice :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_rewritten")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 3)
	conversation := &test.conversation
	messageCacheTestRestart(&test)
	expected := conversation.expected
	for _ in 0 ..< 2 {
		testing.expect(t, MessageCacheConversation_rewrite(conversation, test.storageKey))
	}
	messageCacheTestClose(&test)
	conversation.expected = expected
	messageCacheTestOpen(&test)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
	// Told in between: only the file it was told of counts.
	conversation.isReported = true
	messageCacheTestRestart(&test)
	reported := conversation.expected
	testing.expect(t, MessageCacheConversation_rewrite(conversation, test.storageKey))
	for known, index in ([]MessageCacheExpected{reported, expected}) {
		messageCacheTestClose(&test)
		conversation.expected = known
		messageCacheTestOpen(&test)
		testing.expect_value(
			t,
			conversation.damage,
			index == 0 ? MessageCacheDamage{} : MessageCacheDamage{.OtherFile},
		)
	}
	messageCacheTestExpect(t, &test, 1, 3)
}

// A part full of frames that claim half a megabyte each: the search for the next record gives up
// on frames of that size, and still finds the record behind them. (Trying each of them would take
// minutes.)
@(test)
testMessageCacheFileManyFalseFrames :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_false_frames")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 3)
	whole := slice.clone(messageCacheTestRead(&test), context.temp_allocator)
	offsets := messageCacheTestOffsets(whole)
	FRAME :: 48
	junk := make([]u8, 1024 * 1024 / FRAME * FRAME, context.temp_allocator)
	for offset := 0; offset < len(junk); offset += FRAME {
		copy(junk[offset:], MESSAGE_CACHE_RECORD_MAGIC)
		endian.unchecked_put_u32le(junk[offset + 4:], 512 * 1024 + 1)
		junk[offset + 8] = u8(MessageCacheRecordKind.Message)
	}
	messageCacheTestClose(&test)
	parts := [][]u8{whole[:offsets[1]], junk, whole[offsets[1]:]}
	messageCacheTestWrite(&test, slice.concatenate(parts, context.temp_allocator))
	test.conversation.expected = {}
	messageCacheTestOpen(&test)
	testing.expect_value(t, test.conversation.damage, MessageCacheDamage{.Records})
	messageCacheTestExpect(t, &test, 1, 3)
	searched := test.conversation.searchedBytes
	size := i64(len(whole) + len(junk))
	testing.expectf(t, searched > 0 && searched <= 2 * messageCacheSearchLimit(size), "%d", searched)
}

// Record kinds and evidence of a later build are skipped, are no damage, and survive a rewrite.
@(test)
testMessageCacheFileNewerRecords :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_newer")
	defer messageCacheTestDeinit(&test)
	messageCacheTestPut(&test, 1, 2)
	conversation := &test.conversation
	data := slice.clone_to_dynamic(messageCacheTestRead(&test), context.temp_allocator)
	bodies: [2][dynamic]u8
	bodies[0].allocator = context.temp_allocator
	bodies[1].allocator = context.temp_allocator
	append(&bodies[0], "a cursor of a later build")
	message := messageCacheTestMessage(&test, 3)
	messageCacheAppendMessageBody(&bodies[1], message)
	bodies[1][72] = 6
	for body, index in bodies {
		nonce: MessageCacheNonce = u8(index + 1)
		messageCacheAppendRecord(
			&data,
			conversation.fileKey,
			conversation.header.fileID,
			u64(2 + index),
			index == 0 ? 200 : u8(MessageCacheRecordKind.Message),
			body[:],
			nonce,
		)
	}
	messageCacheTestClose(&test)
	messageCacheTestWrite(&test, data[:])
	messageCacheTestOpen(&test)
	for _ in 0 ..< 2 {
		testing.expect_value(t, conversation.damage, MessageCacheDamage{})
		testing.expect_value(t, conversation.nextSequence, 4)
		messageCacheTestExpect(t, &test, 1, 2)
		// Shown from the server's row, and not cached twice.
		messageCacheTestExpect(t, &test, 3, 3, .Missing)
		messageCacheTestPut(&test, 3, 3)
		testing.expect_value(t, len(messageCacheTestRead(&test)), len(data))
		testing.expect(t, MessageCacheConversation_rewrite(conversation, test.storageKey))
		testing.expect_value(t, len(messageCacheTestRead(&test)), len(data))
		messageCacheTestRestart(&test)
	}
}

@(test)
testMessageCacheFileNames :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		kind:   MessageCacheConversationKind,
		id:     int,
		isCopy: bool,
		ok:     bool,
	}
	cases := []Case {
		{"r5.hcmsgs", .Room, 5, false, true},
		{"d120.hcmsgs", .Direct, 120, false, true},
		{"r5.hcmsgs.0a1b2c3d.damaged", .Room, 5, true, true},
		{"d5.hcmsgs.unreadable-2", .Direct, 5, true, true},
		{"r5.hcmsgs.bak", {}, 0, false, false},
		{"r5.hcmsgs.mine.damaged", {}, 0, false, false},
		{"r5.hcmsgs.0a1b2c3d.damaged.old", {}, 0, false, false},
		{"r5.hcmsgs.0A1B2C3D.damaged", {}, 0, false, false},
		{"r5.hcmsgs.damaged", {}, 0, false, false},
		{"r5.hcmsgs.unreadable-", {}, 0, false, false},
		{"r5.hcmsgs.unreadable-2 copy", {}, 0, false, false},
		{"r05.hcmsgs", {}, 0, false, false},
		{"r.hcmsgs", {}, 0, false, false},
		{"x5.hcmsgs", {}, 0, false, false},
		{"r5x.hcmsgs", {}, 0, false, false},
		{"r99999999999999999999.hcmsgs", {}, 0, false, false},
		{"notes.txt", {}, 0, false, false},
	}
	for testCase in cases {
		kind, id, isCopy, ok := messageCacheParseFileName(testCase.name)
		testing.expectf(t, ok == testCase.ok, "%s: %v", testCase.name, ok)
		if ok {
			testing.expect_value(t, kind, testCase.kind)
			testing.expect_value(t, id, testCase.id)
			testing.expect_value(t, isCopy, testCase.isCopy)
		}
	}
	name := messageCacheFileName(.Direct, 12, context.temp_allocator)
	testing.expect_value(t, name, "d12.hcmsgs")
}

// The mark of a removed device goes only to what this run put into the file (#444). A message that
// the server had stopped listing stays hidden, a delete still erases both of its records, and the
// file says the same after a start and after it was written again.
@(test)
testMessageCacheFileMark :: proc(t: ^testing.T) {
	test: MessageCacheTest
	messageCacheTestInit(&test, "hc_cache_mark")
	defer messageCacheTestDeinit(&test)
	conversation := &test.conversation
	put :: proc(test: ^MessageCacheTest, number: int) {
		message := messageCacheTestMessage(test, number)
		signer := common.MessageSignerKey {
			accountKey = test.publicKey,
			deviceKey  = {0 = 7},
		}
		MessageCacheMessage_setSigner(&message, signer, false)
		err := MessageCacheConversation_put(&test.conversation, message, test.storageKey)
		assert(err == nil, "expected the message queued")
		assert(MessageCacheConversation_flush(&test.conversation) == nil, "expected it written")
	}
	expect :: proc(
		t: ^testing.T,
		test: ^MessageCacheTest,
		number: int,
		isMarked: bool,
		isHidden := false,
		loc := #caller_location,
	) {
		result, found := MessageCacheConversation_lookup(
			&test.conversation,
			messageCacheTestRef(number),
			1000 + number,
			false,
			messageCacheTestHeader(test, number),
		)
		defer MessageCacheFound_deinit(&found)
		testing.expect_value(t, result, MessageCacheLookup.Found, loc = loc)
		testing.expect_value(t, found.message.isMarked, isMarked, loc = loc)
		testing.expect_value(t, found.hidden, isHidden, loc = loc)
	}
	put(&test, 1)
	messageCacheTestRestart(&test)
	for number in 2 ..= 5 {
		put(&test, number)
	}
	now := i64(MESSAGE_CACHE_TEST_NOW)
	hide := messageCacheTestRemove(&test, 3, false)
	testing.expect_value(t, MessageCacheConversation_remove(conversation, hide, now), nil)
	refs := [?]MessageCacheMessageRef {
		messageCacheTestRef(1),
		messageCacheTestRef(2),
		messageCacheTestRef(3),
		messageCacheTestRef(5),
		messageCacheTestRef(9), // Not there
	}
	// In one write, also the hidden one: a crash cannot leave it shown. The second time there is
	// nothing to do.
	serial := conversation.serial
	for _ in 0 ..< 2 {
		testing.expect_value(t, MessageCacheConversation_mark(conversation, refs[:]), nil)
		testing.expect_value(t, conversation.serial, serial + 1)
	}
	remove := messageCacheTestRemove(&test, 5, true)
	testing.expect_value(t, MessageCacheConversation_remove(conversation, remove, now), nil)
	for step in 0 ..< 3 {
		switch step {
		case 1:
			messageCacheTestRestart(&test)
		case 2:
			testing.expect(t, MessageCacheConversation_rewrite(conversation, test.storageKey))
			messageCacheTestRestart(&test)
		}
		testing.expect_value(t, conversation.damage, MessageCacheDamage{})
		expect(t, &test, 1, false)
		expect(t, &test, 2, true)
		expect(t, &test, 3, true, isHidden = true)
		expect(t, &test, 4, false)
		messageCacheTestExpect(t, &test, 5, 5, .DeletedByAuthor)
	}
}
