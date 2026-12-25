package client

import "../common"
import "core:encoding/endian"
import "core:fmt"
import "core:slice"
import "core:testing"

// The message cache's layouts against known answers (dev/tools/e2ee-vectors.py,
// message_cache_vectors, which makes them without this code), and what a reader makes of a file
// that is not one it can read.

@(private = "file")
KAT_STORAGE_KEY_FILE ::
	"484353544f524b59010000000000000073a201004369df4ba510d4c8754c26f91bca98335977b1be" +
	"d9763d3f78c7e07b"

@(private = "file")
KAT_MESSAGE_CACHE_WRAP_KEY :: "8f0c822ee01828ff50486dd8125c47fb9bc5da4fc278d291d2614198ad216e8b"

@(private = "file")
KAT_MESSAGE_CACHE_FILE ::
	"48434d53474c4f47010101000000000009000000000000002a00000000000000bbf324b19315c060" +
	"c0eeda3cfd001a3c80d529e2dfb89fadc5156a993b996cc64f2f62791551608e149e32cc0210dd35" +
	"e132c12f34504b173e1db3bee5b582ea2b030000000000002d77d885dda1deaac170bea75402a3de" +
	"ab821274ae02dc2152afdaef5c16d79a77da699d36875adb6398e3b1c5fd9fcb80b09a92bd84fb69" +
	"c8a0eb253e04b97a7296ebe4879f7922484352310602000001000000000000000000000077924ba6" +
	"73df1007d291b0cddedd1cefcbfebca4c91e9692d542d7f9467c036c84fb7b65fa034c6f14d6f08a" +
	"1e881aeb661bd98f5fcfb7433ded4df76800260343291020283ea1ba019c8f63e9834371624f7ae1" +
	"5e403e945b63794b5efb073ec57d8fd69f2e0c5ee76088b8363c36f68ce28e17226d458f138d30f4" +
	"66487a0a46d8f5125793bd36eab96ef8a389931b0614e8e7b6a2905a17098de9d049e67bc1556ada" +
	"ac6c0511a75ef6172de74d63317fba46f3c4aa762e0bf2fc3397b209f5a3db416b7b373fe4ad7c52" +
	"b2cef7a4b68c96bf23059d5023d79148ab80fc192088f9e2257a34ab72e6de0ee65779914090c59f" +
	"353f4b018e0dc1f77cf708f73ad0288db96af4c86d1ddb833e8f985bff11dc38d7e3ff498d6e3ffa" +
	"71d25325930a597f79e9f8f901b9af4d9ab6b20e5cc67532fc82eda3a88bf1e2f7bd8717a227ff9b" +
	"5bdcd6061bd6244b61a2224ae79cfc7d60e01f896c00182b529271f32dac34fbf80deacdf0620b5a" +
	"76e9fde806c42b16a6980193f957c55e4bf9e7201f538374bd0d36d4392a9441f3717300552efd96" +
	"f1564b7928058fa9cb00b3f9b6ffffa47670ffe7a927527769bc4c298ef38e807595e6285aca8f65" +
	"50c3810a2cc6ea1dcd47cc5ca88c9cb43faea984a4b8011ddfb7d7bc80524ea05fef6afa6543dffb" +
	"da3d6fe7fa1fbbc5bc76e4b377b9c1cc9f1dbb25c6da61599121bd706e6f3ba344f60ff07240ac99" +
	"ba471ebd27005de0a3bce9a6a3b95b579307484352311e020000020000000100000000000000c2da" +
	"7ba4346d81d7635d8615b178989bd600333bc5a31f59ac24a67fe5c89a447eecd0263206cd2b8d13" +
	"cbf10c573580443580b10cc5c811408914b18ca556382554b6333a14eff83cd1d6f9fd24ee110889" +
	"dc28672ba333912ed98235a9dc1f33d1a11375e0e2f366b599df28370db97267d7e3a7af665292c1" +
	"c27d4fbe22103b55c05d184f66e2798d652442bea962e37a7c589fed037d4f2b4fcfbe1641df18eb" +
	"807fbd5dfa8d28ffe99cac958ddc304d908aee82a84ed285bdc411c24c77dff1dd5b0277ece998a8" +
	"007024c2c853c8463a8a7a4c1f69a2efb155143015110d85a766d2929265ad6a8d2ea555b61998d2" +
	"ceaf454d8d208ff3f45a24f72f3a96fe803585f49d8092e9a465610711b5654a7513297b3b59de5f" +
	"2b0a4199c4dd25e8439cf142e71c1f933ad13ac138168c2394ed9d0cd9889725b5584eb3f54e95a8" +
	"0f0db1d64b79a2c12dd4083507022bd90a76f7dff1c3c6f6f062423858e2e9265558501f9860fd4f" +
	"9d887c11b25edb3a4d8268575e0ee830a759f7b0e333a741e5d127b49583663b987466141aef48e2" +
	"e76078d7d85a1948f92ab7bf8d9dca36aa5302352c2c73534c691d161c25ca131d8bc5483fb08b6d" +
	"de061994eb06ee7e736eb35d394c19a2fe8f854a7479b0b705ecee39b812bee43434fb288028dbba" +
	"4f8c52031d30676e1c7e1fba63cdd6e5e74b7cf9721c965e95a4ee99632931ba2879359f0be9d9f8" +
	"cd9a768c8e58f5c87b0a05fa6c05ef5bb099b861c62764f904e18df9a2b5ab3c1cc9e980ae8254ef" +
	"9eb1ea0b48435231ac000000010000000200000000000000ce0f2ba9f69c828a8dff3fbfaafc1d6f" +
	"1c45f15c91699dfda2718f62c8026b1c38fb8ff98fce693f580aa50bb323313b17f54dd5ebd56252" +
	"2ed31683c877dc0fa2d8790fca9fbc6d0277f40ab6339520879e7e9d68250455d6bdc2f81e148db2" +
	"e81f4cb12c9f07ac307a412cacefefeb209e4f4078b1f3b37a68450e18489313518d00b4f432afc6" +
	"3d74047ad99639816f886a224c88c1b9611c251209b8bc513bb9175907788687ff3e8e22933fae30" +
	"309ca02dc73564991e57108dbc7d7e891e44463a484352319d000000030000000300000000000000" +
	"5e5195e203305e22bcae5405c8657406b0193033640d5d13571a0e320f8d8263e587837dd3432930" +
	"6b37066e6e85427c8ae65dae6efa12a4b61a9304602973b8f3c68d114b6053d5d07075f0469c49ea" +
	"29705937e7dddd3ccc08139f35baceb1b6873565fece871235340b2ebe5db87f69894fac4493509c" +
	"c92840f8c740f4eae247dc07744ca992a4e7eb1b76799ca46f7227dec6ef81ac70147958430866f9" +
	"082c15fa3a1a32f215a6a838ee604352248458d75e"

@(private = "file")
KAT_MESSAGE_CACHE_CURSOR ::
	"4843523198000000040000000400000000000000fb9979941731bb3acdc323c8ad6ec3cb5bf82271" +
	"9e01735c8f10b4e8c562b66e259cf232073545229bca0d713852d2b821fea2181910a11dfacca9f2" +
	"d07f57e1c0296d64c6305f4d54e1ee9279374480718f642e8e552133bcb6676d8f8dbdac89f168d0" +
	"13d64ee443ee6d4c1e0459084dd28c52a9e92c75c38376afa5ca6acc088fbeba7274663d8ff75ca2" +
	"8843406339ff175bc0620351c89f14efdc33150990a4688a106a62d1ea405d27c29f7e42"

@(private = "file")
KAT_MESSAGE_CACHE_ROOM_DEVICE_BODY ::
	"ec03000000000000070000000000000004406557a7460600636f3e1c29539496c368bcc3c2f3b196" +
	"5b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f415271924504c1c2ce6fbdfac5" +
	"e30efa1d7ffc59c0059e236792fc0e5c0ed530e0bc506973ff430000007f121db6e189d07ba115bb" +
	"bd208ceae5d2cc9ccf9ac98eecde97b87efa42ca7c81057e279c0408ab3da18cf858aec182c47468" +
	"65207365616c6564206d657373616765"

@(private = "file")
KAT_MESSAGE_CACHE_DIRECT_DEVICE_BODY ::
	"ed03000000000000070000000000000005406557a7460600a727175572d3c16e67ad1a6aae673eba" +
	"5b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f41527192450520d089ba41e649" +
	"e702b93860773227edffede42c87d701bb6fde82219cd2c054ec03000000000000636f3e1c295394" +
	"96c368bcc3c2f3b19650000000d3be9547333ed2c9a39590d000166b65da46dcb3bb49f0105e19d2" +
	"bed4025096008239ea235e73ae3ce85bcdc1916819cfe43516e89d9d2d4f2afb64f4350fb5f37468" +
	"65207369676e656420636f7265"

@(private = "file")
KAT_SERVER_PUBLIC :: "bbf324b19315c060c0eeda3cfd001a3c80d529e2dfb89fadc5156a993b996cc6"
@(private = "file")
KAT_ALICE_PUBLIC :: "5b371a06b0c9f8eff82e469f49f4b411a66b81d55c3469ac3b305f4152719245"

@(private = "file")
katBytes :: proc(hexText: string, $T: typeid) -> (value: T) {
	assert(common.decodeHexIntoBuffer(hexText, value[:]), "expected a vector")
	return
}

@(private = "file")
katLabel :: proc(label: string, $T: typeid) -> (value: T) {
	hash := common.hashBytes(transmute([]u8)label)
	copy(value[:], hash[:])
	return
}

// The bytes the vectors were made from.
@(private = "file")
KatFile :: struct {
	storageKey: StorageKey,
	fileKey:    MessageCacheFileKey,
	header:     MessageCacheHeader,
	data:       []u8,
}

@(private = "file")
katFile :: proc() -> (kat: KatFile) {
	kat.storageKey = katLabel("haychat-cache-test-storage-key", StorageKey)
	kat.fileKey = katLabel("haychat-cache-test-file-key", MessageCacheFileKey)
	kat.header = {
		conversation     = .Room,
		accountUserID    = 9,
		conversationID   = 42,
		serverKey        = katBytes(KAT_SERVER_PUBLIC, common.IdentityPublicKeyBytes),
		fileID           = katLabel("haychat-cache-test-file-id", MessageCacheFileID),
		replacesFileID   = katLabel("haychat-cache-test-replaced", MessageCacheFileID),
		replacesSequence = 811,
	}
	kat.data = make([]u8, len(KAT_MESSAGE_CACHE_FILE) / 2, context.temp_allocator)
	assert(common.decodeHexIntoBuffer(KAT_MESSAGE_CACHE_FILE, kat.data), "expected the file")
	return
}

@(test)
testMessageCacheKeyVectors :: proc(t: ^testing.T) {
	kat := katFile()
	expected := katBytes(KAT_STORAGE_KEY_FILE, [STORAGE_KEY_FILE_SIZE]u8)
	testing.expect_value(t, storageKeyEncode(kat.storageKey), expected)
	key, problem := storageKeyDecode(expected[:])
	testing.expect_value(t, problem, StorageKeyProblem.None)
	testing.expect_value(t, key, kat.storageKey)
	testing.expect_value(
		t,
		messageCacheWrapKey(kat.storageKey, kat.header.serverKey),
		katBytes(KAT_MESSAGE_CACHE_WRAP_KEY, [32]u8),
	)
	// Cut off anywhere, changed, or emptied by a crash, it is damaged; only a version says newer.
	for length in 0 ..< len(expected) {
		_, problem = storageKeyDecode(expected[:length])
		testing.expect_value(t, problem, StorageKeyProblem.Damaged)
	}
	changed := expected
	changed[0] = 'h'
	_, problem = storageKeyDecode(changed[:])
	testing.expect_value(t, problem, StorageKeyProblem.Damaged)
	empty := storageKeyEncode({})
	_, problem = storageKeyDecode(empty[:])
	testing.expect_value(t, problem, StorageKeyProblem.Damaged)
	changed = expected
	changed[8] = 2
	_, problem = storageKeyDecode(changed[:])
	testing.expect_value(t, problem, StorageKeyProblem.Newer)
}

@(test)
testMessageCacheFileVector :: proc(t: ^testing.T) {
	kat := katFile()
	headerNonce := katLabel("haychat-cache-test-header-nonce", MessageCacheNonce)
	encoded := messageCacheEncodeHeader(kat.header, kat.storageKey, kat.fileKey, headerNonce)
	testing.expect(
		t,
		slice.equal(encoded[:], kat.data[:MESSAGE_CACHE_HEADER_SIZE]),
		"expected the vector's header",
	)
	header, fileKey, problem := messageCacheDecodeHeader(kat.data, kat.storageKey)
	testing.expect_value(t, problem, MessageCacheHeaderProblem.None)
	testing.expect_value(t, header, kat.header)
	testing.expect_value(t, fileKey, kat.fileKey)

	alice := katBytes(KAT_ALICE_PUBLIC, common.IdentityPublicKeyBytes)
	first := katLabel("haychat-cache-test-message-1", common.ClientMessageID)
	second := katLabel("haychat-cache-test-message-2", common.ClientMessageID)
	messages := [?]MessageCacheMessage {
		{
			messageID       = 1001,
			timeUS          = 1_766_534_400_000_001,
			clientMessageID = first,
			evidenceKind    = .RoomMessage,
			messageKey      = katLabel("haychat-cache-test-key-1", common.MessageKey),
		},
		{
			isEdit                  = true,
			messageID               = 1002,
			timeUS                  = 1_766_534_400_000_002,
			clientMessageID         = second,
			evidenceKind            = .RoomMessage,
			messageKey              = katLabel("haychat-cache-test-key-2", common.MessageKey),
			originalMessageID       = 1001,
			originalClientMessageID = first,
		},
		{
			messageID       = 1003,
			timeUS          = 1_766_534_400_000_003,
			clientMessageID = katLabel("haychat-cache-test-message-3", common.ClientMessageID),
			evidenceKind    = .DirectCore,
			messageKey      = katLabel("haychat-cache-test-key-3", common.MessageKey),
		},
	}
	nonces := [?]MessageCacheNonce {
		katLabel("haychat-cache-test-nonce-0", MessageCacheNonce),
		katLabel("haychat-cache-test-nonce-1", MessageCacheNonce),
		katLabel("haychat-cache-test-nonce-2", MessageCacheNonce),
		katLabel("haychat-cache-test-nonce-3", MessageCacheNonce),
	}
	rebuilt := make([dynamic]u8, context.temp_allocator)
	append(&rebuilt, ..encoded[:])
	for &expected, index in messages {
		record := katRecord(t, kat, len(rebuilt), u64(index), expected.isEdit ? 2 : 1)
		message, ok := messageCacheReadMessageBody(record, expected.isEdit)
		if !testing.expectf(t, ok, "expected message %d to read", index) {
			return
		}
		// The evidence is the vector's; everything else is known here.
		expected.senderUserID = 7
		expected.identityKey = alice
		expected.evidence = message.evidence
		if expected.evidenceKind == .DirectCore {
			expected.recipientIdentityKey = message.recipientIdentityKey
			testing.expect_value(t, string(message.evidence), "the signed core")
		}
		body := make([dynamic]u8, context.temp_allocator)
		messageCacheAppendMessageBody(&body, expected)
		messageCacheAppendRecord(
			&rebuilt,
			kat.fileKey,
			kat.header.fileID,
			u64(index),
			expected.isEdit ? 2 : 1,
			body[:],
			nonces[index],
		)
	}
	removal := MessageCacheRemoval {
		messageID       = 1001,
		senderUserID    = 7,
		clientMessageID = first,
		who             = .Author,
		learnedAtUS     = 1_766_534_400_999_999,
		signature       = 0x5a,
		editIDs         = {second},
		erasedSequences = {0, 1},
	}
	record := katRecord(t, kat, len(rebuilt), 3, 3)
	read, readOK := messageCacheReadRemovalBody(record)
	testing.expect(
		t,
		readOK &&
		read.who == .Author &&
		read.learnedAtUS == removal.learnedAtUS &&
		slice.equal(read.editIDs, removal.editIDs) &&
		slice.equal(read.erasedSequences, removal.erasedSequences),
		"expected the removal to read",
	)
	body := make([dynamic]u8, context.temp_allocator)
	messageCacheAppendRemovalBody(&body, removal)
	fileID := kat.header.fileID
	messageCacheAppendRecord(&rebuilt, kat.fileKey, fileID, 3, 3, body[:], nonces[3])
	testing.expect(t, slice.equal(rebuilt[:], kat.data), "expected the vector byte for byte")
	free_all(context.temp_allocator)
}

// A cursor record, with a chain that was left behind and the entry that stands for all others.
@(test)
testMessageCacheCursorVector :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	kat := katFile()
	kat.data = make([]u8, len(KAT_MESSAGE_CACHE_CURSOR) / 2, context.temp_allocator)
	assert(common.decodeHexIntoBuffer(KAT_MESSAGE_CACHE_CURSOR, kat.data), "expected the record")
	cursor := MessageCacheCursor {
		historyID  = katLabel("haychat-cache-test-history", common.HistoryID),
		changeID   = 40210,
		leftBehind = {
			{
				senderUserID = 7,
				epoch = 3,
				chainID = katLabel("haychat-cache-test-chain", common.ChainID),
				firstChangeID = 40199,
				count = 5,
			},
			{firstChangeID = 40205, count = 2},
		},
	}
	body := make([dynamic]u8, context.temp_allocator)
	fileID := kat.header.fileID
	messageCacheAppendCursorBody(&body, cursor, fileID)
	record := make([dynamic]u8, context.temp_allocator)
	nonce := katLabel("haychat-cache-test-nonce-4", MessageCacheNonce)
	messageCacheAppendRecord(&record, kat.fileKey, kat.header.fileID, 4, 4, body[:], nonce)
	testing.expect(t, slice.equal(record[:], kat.data), "expected the vector byte for byte")

	read, ok := messageCacheReadCursorBody(katRecord(t, kat, 0, 4, 4), fileID)
	expectCursor :: proc(t: ^testing.T, read, cursor: MessageCacheCursor, ok: bool) {
		testing.expect(
			t,
			ok &&
			read.historyID == cursor.historyID &&
			read.changeID == cursor.changeID &&
			slice.equal(read.leftBehind, cursor.leftBehind),
			"expected the cursor read",
		)
	}
	expectCursor(t, read, cursor, ok)
	testing.expect_value(t, messageCacheCursorMark(read), 40198)
	testing.expect_value(t, messageCacheCursorMark({changeID = 7}), 7)

	// A later build says how far chains moved. It is passed over.
	later := slice.clone_to_dynamic(body[:], context.temp_allocator)
	later[44] = 1
	append(&later, ..make([]u8, 36, context.temp_allocator))
	read, ok = messageCacheReadCursorBody(later[:], fileID)
	expectCursor(t, read, cursor, ok)
	// In another file it says nothing.
	for index in 0 ..< len(fileID) {
		other := fileID
		other[index] ~= 1
		_, ok = messageCacheReadCursorBody(body[:], other)
		testing.expectf(t, !ok, "expected another file's cursor refused, byte %d", index)
	}
	// Too short, too long, or with a number that cannot be.
	for length in 0 ..< len(body) {
		_, ok = messageCacheReadCursorBody(body[:length], fileID)
		testing.expectf(t, !ok, "expected %d bytes refused", length)
	}
	_, ok = messageCacheReadCursorBody(later[:len(later) - 1], fileID)
	testing.expect(t, !ok, "expected a list that is cut off refused")
	refuses :: proc(t: ^testing.T, body: []u8, offset: int, bytes: []u8, what: string) {
		changed := slice.clone(body, context.temp_allocator)
		copy(changed[offset:], bytes)
		_, ok := messageCacheReadCursorBody(changed, katFile().header.fileID)
		testing.expectf(t, !ok, "expected %s refused", what)
	}
	refuses(t, body[:], 39, {0x80}, "a cursor below zero")
	refuses(t, body[:], 40, {0xff, 0xff, 0xff, 0xff}, "more entries than there are")
	refuses(t, body[:], 48 + 32, {0, 0}, "an entry at zero")
	refuses(t, body[:], 48 + 39, {0x80}, "an entry below zero")
	refuses(t, body[:], 48 + 34, {1}, "an entry above the cursor")
	refuses(t, body[:], 48 + 40, {0}, "an entry of nothing")
}

// Opens the vector's record at offset, whose sequence and kind are known. Temp-allocated.
@(private = "file")
katRecord :: proc(t: ^testing.T, kat: KatFile, offset: int, sequence: u64, kind: u8) -> []u8 {
	header, ok := messageCacheReadRecordHeader(kat.data[offset:])
	testing.expect(
		t,
		ok && header.sequence == sequence && header.kind == kind,
		"expected the record's clear part",
	)
	data := kat.data[offset:][:MESSAGE_CACHE_RECORD_HEADER_SIZE + header.bodyLength]
	dst := make([]u8, header.bodyLength, context.temp_allocator)
	body, opened := messageCacheOpenRecord(data, kat.fileKey, kat.header.fileID, dst)
	testing.expect(t, opened, "expected the record to open")
	return body
}

// Every byte of a header and of a record counts, and so does the file a record is in.
@(test)
testMessageCacheFileTampering :: proc(t: ^testing.T) {
	kat := katFile()
	for index in 0 ..< MESSAGE_CACHE_HEADER_SIZE {
		kat.data[index] ~= 1
		_, _, problem := messageCacheDecodeHeader(kat.data, kat.storageKey)
		kat.data[index] ~= 1
		expected := MessageCacheHeaderProblem.WrongKey
		switch index {
		case 0 ..< 8, 8, 9:
			expected = .Damaged // Not the magic, or version and key source 0
		}
		testing.expectf(t, problem == expected, "header byte %d: got %v", index, problem)
	}
	_, _, problem := messageCacheDecodeHeader(kat.data, StorageKey(1))
	testing.expect_value(t, problem, MessageCacheHeaderProblem.WrongKey)
	for offset in ([]int{8, 9}) {
		kat.data[offset] = 2
		_, _, problem = messageCacheDecodeHeader(kat.data, kat.storageKey)
		testing.expect_value(t, problem, MessageCacheHeaderProblem.Newer)
		kat.data[offset] = 1
	}

	start := MESSAGE_CACHE_HEADER_SIZE
	header, _ := messageCacheReadRecordHeader(kat.data[start:])
	record := kat.data[start:][:MESSAGE_CACHE_RECORD_HEADER_SIZE + header.bodyLength]
	dst := make([]u8, header.bodyLength + 256, context.temp_allocator)
	for index in 0 ..< len(record) {
		if index >= 9 && index < 12 {
			continue // Zeros nobody reads
		}
		record[index] ~= 1
		_, opened := messageCacheOpenRecord(record, kat.fileKey, kat.header.fileID, dst)
		record[index] ~= 1
		testing.expectf(t, !opened, "record byte %d: opened", index)
	}
	_, opened := messageCacheOpenRecord(record, kat.fileKey, kat.header.replacesFileID, dst)
	testing.expect(t, !opened, "expected a record of another file refused")
	free_all(context.temp_allocator)
}

// The bodies of a room message and of a direct message's edit that a device signed, against known
// answers (message_cache_device_vectors).
@(test)
testMessageCacheDeviceVectors :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	alice := katBytes(KAT_ALICE_PUBLIC, common.IdentityPublicKeyBytes)
	fourth := katLabel("haychat-cache-test-message-4", common.ClientMessageID)
	device :: proc(name: string) -> common.DevicePublicKeyBytes {
		label := fmt.tprintf("haychat-e2ee-test-%s-identity", name)
		private := katLabel(label, common.IdentityPrivateKeyBytes)
		public, ok := common.identityPublicKeyFromPrivateKey(private)
		assert(ok, "expected a test key")
		return common.DevicePublicKeyBytes(public)
	}
	cases := [?]struct {
		body:     string,
		evidence: string,
		message:  MessageCacheMessage,
	} {
		{
			KAT_MESSAGE_CACHE_ROOM_DEVICE_BODY,
			"the sealed message",
			{
				messageID = 1004,
				timeUS = 1_766_534_400_000_004,
				clientMessageID = fourth,
				evidenceKind = .RoomDevice,
				messageKey = katLabel("haychat-cache-test-key-4", common.MessageKey),
				deviceKey = device("alice-laptop"),
				lists = {count = 1},
				isMarked = true,
			},
		},
		{
			KAT_MESSAGE_CACHE_DIRECT_DEVICE_BODY,
			"the signed core",
			{
				isEdit = true,
				messageID = 1005,
				timeUS = 1_766_534_400_000_005,
				clientMessageID = katLabel("haychat-cache-test-message-5", common.ClientMessageID),
				evidenceKind = .DirectDevice,
				messageKey = katLabel("haychat-cache-test-key-5", common.MessageKey),
				originalMessageID = 1004,
				originalClientMessageID = fourth,
				recipientIdentityKey = common.IdentityPublicKeyBytes(device("bob")),
				deviceKey = device("alice-phone"),
			},
		},
	}
	for test in cases {
		data := make([]u8, len(test.body) / 2, context.temp_allocator)
		assert(common.decodeHexIntoBuffer(test.body, data), "expected a vector")
		expected := test.message
		expected.senderUserID = 7
		expected.identityKey = alice
		expected.evidence = transmute([]u8)test.evidence
		message, ok := messageCacheReadMessageBody(data, expected.isEdit)
		if !testing.expect(t, ok, "expected the vector to read") {
			continue
		}
		// The name of alice's list is the vector's.
		expected.lists = message.lists
		testing.expect_value(t, message.lists.count, test.message.lists.count)
		testing.expectf(
			t,
			messageCacheRecordsAreSame(message, expected),
			"expected %v, got %v",
			expected,
			message,
		)
		body := make([dynamic]u8, context.temp_allocator)
		messageCacheAppendMessageBody(&body, expected)
		testing.expect(t, slice.equal(body[:], data), "expected the vector byte for byte")
	}
}

// Records with a device's signature (kinds 4 and 5, protocol 54): the device, the lists it named
// and the mark come back, whatever their number, and half of one is no record.
@(test)
testMessageCacheDeviceRecords :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	DEVICE_AT :: 109 // After what every message has
	kinds := [2]MessageCacheEvidenceKind{.RoomDevice, .DirectDevice}
	for kind in kinds {
		for count in 0 ..= common.DEVICE_LISTS_NAMED_MAX {
			for isMarked in ([]bool{false, true}) {
				message := MessageCacheMessage {
					messageID       = 1,
					senderUserID    = 2,
					timeUS          = 3,
					clientMessageID = 4,
					identityKey     = 5,
					evidenceKind    = kind,
					deviceKey       = 6,
					isMarked        = isMarked,
					messageKey      = 7,
					evidence        = transmute([]u8)string("the signed core"),
				}
				message.lists.count = count
				for &name, index in message.lists.names[:count] {
					name = u8(10 + index)
				}
				if kind == .DirectDevice {
					message.recipientIdentityKey = 8
				}
				body := make([dynamic]u8, context.temp_allocator)
				messageCacheAppendMessageBody(&body, message)
				testing.expect_value(
					t,
					body[DEVICE_AT + size_of(message.deviceKey)],
					u8(count) | (isMarked ? 0x80 : 0),
				)
				read, ok := messageCacheReadMessageBody(body[:], false)
				testing.expect(
					t,
					ok && string(read.evidence) == string(message.evidence),
					"expected the record to read",
				)
				read.evidence = message.evidence
				testing.expectf(
					t,
					messageCacheRecordsAreSame(read, message),
					"expected %v, got %v",
					message,
					read,
				)
				// Cut off anywhere in the part before the evidence.
				before := len(body) - len(message.evidence)
				for length in 0 ..< before {
					shorter := make([]u8, length, context.temp_allocator)
					copy(shorter, body[:])
					if length >= DEVICE_AT {
						endian.unchecked_put_u32le(shorter[DEVICE_AT - 4:], u32(length - DEVICE_AT))
					}
					_, ok = messageCacheReadMessageBody(shorter, false)
					testing.expectf(t, !ok, "%v with %d lists cut at %d: read", kind, count, length)
				}
			}
		}
		// More names than a signature can have.
		body := make([dynamic]u8, context.temp_allocator)
		messageCacheAppendMessageBody(
			&body,
			{evidenceKind = kind, evidence = make([]u8, 512, context.temp_allocator)},
		)
		body[DEVICE_AT + size_of(common.DevicePublicKeyBytes)] = common.DEVICE_LISTS_NAMED_MAX + 1
		_, ok := messageCacheReadMessageBody(body[:], false)
		testing.expect(t, !ok, "expected too many names refused")
	}
}

@(private = "file")
messageCacheRecordsAreSame :: proc(a, b: MessageCacheMessage) -> bool {
	a, b := a, b
	same := string(a.evidence) == string(b.evidence)
	a.evidence, b.evidence = nil, nil
	return same && fmt.tprint(a) == fmt.tprint(b)
}
