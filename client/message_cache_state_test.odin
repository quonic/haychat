package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// The message cache as the client uses it (message_cache_state.odin): what a second start shows
// from the profile's files when the server's sealed bytes are gone, other than it sent them the
// first time, or listed differently. The test plays the server, and runs the worker itself
// (cacheTestPump), so that "the file is not read yet" is a moment it can stand in.

// A message as the server lists it.
CacheTestRow :: struct {
	id:              int,
	senderID:        int,
	clientMessageID: common.ClientMessageID,
	sealed:          []u8, // Temp-allocated
	timestamp:       string,
	deleted:         bool,
	deletion:        common.SignatureBytes,
	edit:            common.MessageEdit, // Borrowed strings; id 0 for none
	files:           []common.AttachmentRef, // What the server lists
}

CACHE_TEST_TIME :: "2026-12-01 10:00:00+00"
CACHE_TEST_NOW_US :: 1_796_119_200_000_000

// Gives state a profile on the disk, or starts it again with the one it has: the config and the
// files stay, everything in memory goes. Every pin is in the key store.
cacheTestStart :: proc(state: ^State, root: string, nowUS: i64 = CACHE_TEST_NOW_US) {
	serverID, userID := state.config.servers[0].id, 0
	if len(state.e2ee) > 0 {
		userID = State_selfUserID(state, serverID)
	}
	wasOnDisk := len(state.keyStoreDir) > 0
	pins: [dynamic]KeyPin
	defer delete(pins)
	if !wasOnDisk {
		// Taken over, with their ML-KEM keys in memory.
		pins, state.e2ee[0].store.pins = state.e2ee[0].store.pins, nil
	}
	config := Config_clone(state.config)
	defer Config_deinit(&config)
	State_deinit(state)
	state^ = State_initFromConfig(config)
	state.selected_server_id = serverID
	state.keyStoreDir = keyBackupTestJoinOwned(root, "keys")
	state.messageCacheDir = keyBackupTestJoinOwned(root, "cache")
	state.messageCache.unthreaded = true
	State_messageCacheWorker(state).clockUS = nowUS
	testApplyConnectedAs(state, serverID, userID, false)
	state.serverTransports[0].authenticatedUserID = userID
	if !wasOnDisk {
		for pin in pins {
			KeyStore_setPin(&state.e2ee[0].store, pin)
		}
		State_e2eeSaveStore(state, &state.e2ee[0])
		State_waitForKeyStores(state)
	}
}

@(private = "file")
keyBackupTestJoinOwned :: proc(parts: ..string) -> string {
	return strings.clone(keyBackupTestJoin(..parts))
}

// Lets the worker do everything it was asked for, and applies its events.
cacheTestPump :: proc(state: ^State) {
	for _ in 0 ..< 3 {
		MessageCacheWorker_pump(state.messageCache.worker, true)
		State_pollMessageCache(state)
		roomChainTestEndFrame(state)
	}
}

CacheTestDirect :: struct {
	root:      string,
	alice:     State,
	bob:       State, // Its profile is on the disk
	serverKey: common.IdentityPublicKeyBytes,
	rows:      [dynamic]CacheTestRow,
}

cacheTestDirectInit :: proc(t: ^testing.T, test: ^CacheTestDirect, name: string) {
	dmTestBegin(t)
	test.root = configTestCreateTempDir(name)
	test.alice, test.bob, test.serverKey = dmTestPair()
	dmTestApplyKeys(&test.alice, {dmTestBundle(&test.bob, DM_E2EE_TEST_BOB)})
	dmTestApplyKeys(&test.bob, {dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)})
	cacheTestStart(&test.bob, test.root)
}

cacheTestDirectDeinit :: proc(test: ^CacheTestDirect) {
	State_deinit(&test.alice)
	State_deinit(&test.bob)
	delete(test.rows)
	configTestRemovePathIfExists(test.root)
	free_all(context.temp_allocator)
}

// alice sends text, or bob does, and it gets the next message ID.
cacheTestDirectSend :: proc(
	test: ^CacheTestDirect,
	text: string,
	fromBob := false,
) -> ^CacheTestRow {
	sender, peerID := &test.alice, DM_E2EE_TEST_BOB
	if fromBob {
		sender, peerID = &test.bob, DM_E2EE_TEST_ALICE
		// A client that was just started knows her ML-KEM key by its digest only.
		dmTestApplyKeys(sender, {dmTestBundle(&test.alice, peerID)})
	}
	send, envelope, _ := dmTestSend(sender, peerID, text)
	assert(len(envelope) > 0, "expected the message sealed")
	row := CacheTestRow {
		id              = 100 + len(test.rows),
		senderID        = fromBob ? DM_E2EE_TEST_BOB : DM_E2EE_TEST_ALICE,
		clientMessageID = send.clientMessageID,
		sealed          = envelope,
		timestamp       = CACHE_TEST_TIME,
	}
	append(&test.rows, row)
	return &test.rows[len(test.rows) - 1]
}

cacheTestStored :: proc(row: CacheTestRow, stripped: bool) -> common.StoredDirectMessage {
	isBobs := row.senderID == DM_E2EE_TEST_BOB
	message := common.StoredDirectMessage {
		id                = row.id,
		senderId          = row.senderID,
		senderNickname    = strings.clone(isBobs ? "bob" : "alice"),
		recipientId       = isBobs ? DM_E2EE_TEST_ALICE : DM_E2EE_TEST_BOB,
		recipientNickname = strings.clone(isBobs ? "alice" : "bob"),
		timestamp         = strings.clone(row.timestamp),
		content           = strings.clone(""),
		clientMessageId   = row.clientMessageID,
		deleted           = row.deleted,
		attachments       = common.AttachmentRefs_clone(row.files),
	}
	if row.deleted {
		message.deletion = {
			deletedAt = strings.clone(CACHE_TEST_TIME),
			signature = row.deletion,
		}
		return message
	}
	if !stripped {
		message.envelope = slice.clone(row.sealed)
	}
	if row.edit.id != 0 {
		message.editCount = 1
		message.lastEdit = cacheTestEditClone(row.edit, stripped)
	}
	return message
}

@(private = "file")
cacheTestEditClone :: proc(edit: common.MessageEdit, stripped: bool) -> common.MessageEdit {
	clone := edit
	clone.timestamp = strings.clone(len(edit.timestamp) > 0 ? edit.timestamp : CACHE_TEST_TIME)
	clone.content = strings.clone("")
	clone.sealed = stripped ? nil : slice.clone(edit.sealed)
	return clone
}

// bob fetches a page of his conversation with alice, and the server answers with rows; stripped
// leaves out every sealed byte.
cacheTestDirectPage :: proc(
	test: ^CacheTestDirect,
	rows: []CacheTestRow,
	stripped := false,
	before := 0,
) {
	State_messageCacheHistoryRequested(
		&test.bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
		before,
	)
	event := ClientTransportRuntimeEvent {
		kind       = .DirectHistoryReceived,
		serverID   = DM_E2EE_TEST_SERVER,
		peerUserID = DM_E2EE_TEST_ALICE,
	}
	for row in rows {
		append(&event.directMessages, cacheTestStored(row, stripped))
	}
	testServerHandsOut(&test.bob, &event)
	State_applyRuntimeEvent(&test.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

cacheTestStats :: proc(state: ^State, peerUserID: int) -> MessageCacheCounts {
	conversation := State_messageCacheConversation(
		state,
		DM_E2EE_TEST_SERVER,
		.Direct,
		peerUserID,
	)
	cacheTestPump(state)
	return MessageCacheIndex_counts(conversation.index)
}

cacheTestExpectText :: proc(
	t: ^testing.T,
	state: ^State,
	id: int,
	text: string,
	loc := #caller_location,
) -> bool {
	entry := dmTestEntry(state, DM_E2EE_TEST_ALICE, id)
	if entry == nil {
		testing.expectf(t, false, "message %d is not loaded", id, loc = loc)
		return false
	}
	return testing.expectf(
		t,
		entry.security.protection == .Encrypted && entry.content == text,
		"message %d: expected %q, got %v %q",
		id,
		text,
		entry.security,
		entry.content,
		loc = loc,
	)
}

@(test)
testMessageCacheShowsDirectMessagesAfterARestart :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_direct_restart")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	for text in ([]string{"one", "two", "three"}) {
		cacheTestDirectSend(&test, text)
	}
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 3)
	storageKeyPath := keyBackupTestJoin(test.root, "storage.key")
	testing.expect(t, os.exists(storageKeyPath), "expected a storage key in the profile")

	cacheTestStart(bob, test.root)
	// Another time than the first one, and no sealed byte.
	rows := slice.clone(test.rows[:], context.temp_allocator)
	rows[1].timestamp = "2026-12-01 23:00:00+00"
	cacheTestDirectPage(&test, rows, stripped = true)
	waiting := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100)
	testing.expect(
		t,
		waiting.security.protection == .Pending && waiting.security.waitsCache,
		"expected what does not open to wait for the file",
	)
	cacheTestPump(bob)
	for text, index in ([]string{"one", "two", "three"}) {
		cacheTestExpectText(t, bob, 100 + index, text)
	}
	kept, _ := parseServerTimestampUS(dmTestEntry(bob, DM_E2EE_TEST_ALICE, 101).timestamp)
	first, _ := parseServerTimestampUS(CACHE_TEST_TIME)
	testing.expect_value(t, kept, first)
	testing.expect(
		t,
		!dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100).earlierIdentity,
		"expected the sender's key to be the present one",
	)

	// The newest message in the conversation list, without its envelope too.
	cacheTestStart(bob, test.root)
	cacheTestDirectList(&test, test.rows[2], stripped = true)
	cacheTestPump(bob)
	preview := &State_serverDirectCache(bob, DM_E2EE_TEST_SERVER).conversations[0]
	testing.expectf(
		t,
		preview.security.protection == .Encrypted && preview.lastContent == "three",
		"expected the preview from the cache, got %v",
		preview,
	)
}

// A message of any version is kept as the bytes its sender signed: a version 1 envelope whole, of
// versions 2 and 3 the core.
@(test)
testMessageCacheKeepsEveryEnvelopeVersion :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_direct_versions")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	for text, index in ([]string{"version 1", "version 2", "version 3"}) {
		row := cacheTestDirectSend(&test, text)
		if version := u8(index + 1); version != row.sealed[0] {
			// From before protocol 54: the account key signed it, and no device is named.
			row.clientMessageID = testMessageClientID(row.id, version)
			row.sealed = testStoredDirectEnvelope(
				&test.alice,
				DM_E2EE_TEST_ALICE,
				bob,
				DM_E2EE_TEST_BOB,
				row.clientMessageID,
				text,
				version,
			)
		}
	}
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	cacheTestStart(bob, test.root)
	cacheTestDirectPage(&test, test.rows[:], stripped = true)
	cacheTestPump(bob)
	conversation := State_messageCacheConversation(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
	)
	kinds := [?]MessageCacheEvidenceKind{.DirectV1, .DirectCore, .DirectDevice}
	for row, index in test.rows {
		cacheTestExpectText(t, bob, row.id, fmt.tprintf("version %d", index + 1))
		result, found := MessageCacheConversation_lookup(
			conversation,
			{row.senderID, row.clientMessageID},
			row.id,
			false,
			nil,
		)
		defer MessageCacheFound_deinit(&found)
		signed, _ := common.directMessageEvidence(row.sealed)
		testing.expect_value(t, result, MessageCacheLookup.Found)
		testing.expect_value(
			t,
			found.message.evidenceKind,
			kinds[index],
		)
		testing.expectf(
			t,
			row.sealed[0] == u8(index + 1) && slice.equal(found.message.evidence, signed),
			"expected the signed bytes of version %d kept",
			index + 1,
		)
	}
}

// What is in the file is opened by the same rules as what the server sends: signed by the sender,
// and with the key that the signed bytes commit to. A version this build does not know stays
// closed too.
@(test)
testMessageCacheOpensOnlyWhatItsKeyIsFor :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_direct_commitment")
	defer cacheTestDirectDeinit(&test)
	alice, bob := &test.alice, &test.bob
	alicePublic, _ := common.identityPublicKeyFromHex(alice.config.public_key)
	bobPublic, _ := common.identityPublicKeyFromHex(bob.config.public_key)
	bobKeys, _, keysOK := Config_encryptionKey(bob.config)
	defer common.EncryptionKeyPair_wipe(&bobKeys)
	bobKEM, kemOK := Config_kemDecapsulationKey(bob.config)
	assert(keysOK && kemOK, "expected bob's encryption keys")
	// One that came the usual way: the conversation is an encrypted one from then on.
	cacheTestDirectSend(&test, "a text")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	conversation := State_messageCacheDirect(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
	CHANGES :: [?]string{"", "commitment", "signature", "version", ""}
	for change in CHANGES {
		row := cacheTestDirectSend(&test, "a text")
		signedBy := testOwnVerifyingKey(
			alice,
			DM_E2EE_TEST_SERVER,
			testSignerOf(row.clientMessageID),
		)
		fields := common.DirectMessageAADFields {
			serverIdentityPublicKey    = test.serverKey,
			senderUserID               = DM_E2EE_TEST_ALICE,
			recipientUserID            = DM_E2EE_TEST_BOB,
			senderIdentityPublicKey    = alicePublic,
			recipientIdentityPublicKey = bobPublic,
			clientMessageID            = row.clientMessageID,
		}
		message := MessageCacheMessage {
			messageID            = row.id,
			senderUserID         = row.senderID,
			timeUS               = CACHE_TEST_NOW_US,
			clientMessageID      = row.clientMessageID,
			identityKey          = alicePublic,
			recipientIdentityKey = bobPublic,
			evidenceKind         = .DirectCore,
		}
		plaintext, err := common.openDirectMessage(
			row.sealed,
			fields,
			DM_E2EE_TEST_BOB,
			bobKeys,
			ownKEMKey = bobKEM,
			disclosedKey = &message.messageKey,
			signer = signedBy,
		)
		common.SealedDirectMessagePlaintext_deinit(&plaintext)
		assert(err == .None, "expected the message's key")
		message.evidence, _ = common.directMessageEvidence(row.sealed)
		MessageCacheMessage_setSigner(&message, signedBy, false)
		switch change {
		case "commitment":
			// alice's own signature, over the commitment to another key.
			aad := common.makeDirectMessageAAD(fields)
			testResignEnvelopeWithCommitment(alice, row.sealed, aad[:], byDevice = true)
			assert(
				common.verifyDirectMessageEvidence(message.evidence, fields, signedBy) == .None,
				"expected alice's signature",
			)
		case "signature":
			message.evidence[len(message.evidence) - 1] ~= 1
		case "version":
			message.evidence[0] = common.SEALED_ENVELOPE_V3_VERSION + 1
		}
		MessageCacheWorker_put(bob.messageCache.worker, conversation, message)
	}
	cacheTestPump(bob)
	for restart in ([]bool{false, true}) {
		if restart {
			cacheTestStart(bob, test.root)
		}
		cacheTestDirectPage(&test, test.rows[:], stripped = true)
		cacheTestPump(bob)
		for change, index in CHANGES {
			if change == "" {
				cacheTestExpectText(t, bob, test.rows[1 + index].id, "a text")
				continue
			}
			entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, test.rows[1 + index].id)
			testing.expectf(
				t,
				entry.security.protection != .Encrypted && entry.content == "",
				"another %s: expected no text, got %v",
				change,
				entry.security,
			)
		}
	}
	// They are not shown, and stay in the file all the same.
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, len(test.rows))
}

// The client ends right after a message came: the key store on the disk knows how far the file
// goes, which only the worker's last report says.
@(test)
testMessageCacheStopWritesTheKeyStores :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_stop")
	defer cacheTestDirectDeinit(&test)
	for text in ([]string{"one", "two", "three"}) {
		cacheTestDirectSend(&test, text)
	}
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestStart(&test.bob, test.root)
	e2ee, ok := State_e2eeEnsureStore(&test.bob, DM_E2EE_TEST_SERVER)
	assert(ok, "expected the key store")
	file, known := KeyStore_cacheFile(&e2ee.store, .Direct, DM_E2EE_TEST_ALICE)
	testing.expect(t, known && file.fileID != {}, "expected the key store to know the file")
	testing.expect_value(t, file.lastSequence, 2)
}

// The conversation list, whose newest message in alice's conversation is row.
@(private = "file")
cacheTestDirectList :: proc(test: ^CacheTestDirect, row: CacheTestRow, stripped := false) {
	list := ClientTransportRuntimeEvent {
		kind     = .DirectConversationsReceived,
		serverID = DM_E2EE_TEST_SERVER,
	}
	append(
		&list.conversations,
		common.DirectConversationSummary {
			peerUserId = DM_E2EE_TEST_ALICE,
			peerNickname = strings.clone("alice"),
			lastMessageID = row.id,
			lastSenderId = row.senderID,
			lastTimestamp = strings.clone(CACHE_TEST_TIME),
			lastContent = strings.clone(""),
			lastClientMessageId = row.clientMessageID,
			lastEnvelope = stripped ? nil : slice.clone(row.sealed),
		},
	)
	testServerHandsOut(&test.bob, &list)
	State_applyRuntimeEvent(&test.bob, &list)
	ClientTransportRuntimeEvent_deinit(&list)
}

// The list's preview of a message its author deleted, or of a copy, once the file is read: a
// sign-in alone reads none.
@(test)
testMessageCachePreviewsNothingDeleted :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_preview")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	deleted := cacheTestDirectSend(&test, "deleted")^
	copied := cacheTestDirectSend(&test, "copied")^
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestDirectDelete(&test, deleted, cacheTestDirectDeleteSignature(&test, deleted))
	cacheTestPump(bob)
	copied.id = 190
	for row in ([]CacheTestRow{deleted, copied}) {
		for fileIsRead in ([]bool{false, true}) {
			cacheTestStart(bob, test.root)
			if fileIsRead {
				cacheTestDirectPage(&test, {})
				cacheTestPump(bob)
			}
			cacheTestDirectList(&test, row)
			preview := &State_serverDirectCache(bob, DM_E2EE_TEST_SERVER).conversations[0]
			if !fileIsRead {
				testing.expect(t, len(preview.lastContent) > 0, "expected it opened as listed")
				testing.expect_value(t, len(bob.messageCache.conversations), 0)
				cacheTestDirectPage(&test, {})
				cacheTestPump(bob)
			}
			testing.expectf(
				t,
				preview.lastContent == "" &&
				(row.id == 190 ? preview.security.failure == .Replayed : preview.lastDeleted),
				"message %d: got %v",
				row.id,
				preview,
			)
		}
	}
}

// Settings → Storage while it is open: messages that arrive meanwhile show up in it.
@(test)
testStoragePageFollowsTheFiles :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_storage_follows")
	defer cacheTestDirectDeinit(&test)
	State_openSettings(&test.bob, .Storage)
	cacheTestPump(&test.bob)
	testing.expect(t, test.bob.messageCache.usageLoaded, "expected the sizes measured")
	testing.expect_value(t, len(test.bob.messageCache.usage), 0)
	cacheTestDirectSend(&test, "hello")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(&test.bob)
	testing.expect_value(t, len(test.bob.messageCache.usage), 1)
}

@(test)
testHeadlessCacheStats :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_headless")
	defer cacheTestDirectDeinit(&test)
	cacheTestDirectSend(&test, "one")
	cacheTestDirectSend(&test, "two")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(&test.bob)
	cacheTestStart(&test.bob, test.root)

	builder := strings.builder_make()
	defer strings.builder_destroy(&builder)
	harness := HeadlessHarness {
		out      = strings.to_writer(&builder),
		commands = HEADLESS_COMMANDS[:],
	}
	harness.state, test.bob = test.bob, {}
	defer {
		test.bob, harness.state = harness.state, {}
		HeadlessHarness_deinit(&harness)
	}
	harness.state.messageCache.recordNotes = true
	wrong := []string{"cache-stats", "cache-stats room", "cache-stats dm x", "cache-stats x 1"}
	for line in wrong {
		strings.builder_reset(&builder)
		headlessHandleLine(&harness, line)
		out := strings.to_string(builder)
		testing.expectf(t, strings.contains(out, `"ok":false`), "%s: got %s", line, out)
	}
	strings.builder_reset(&builder)
	headlessHandleLine(&harness, fmt.tprintf("cache-stats dm %d", DM_E2EE_TEST_ALICE))
	cacheTestPump(&harness.state)
	headlessWriteMessageCacheNotes(&harness)
	out := strings.to_string(builder)
	for part in ([]string {
			`"ok":true`,
			`"event":"message_cache"`,
			`"action":"loaded"`,
			`"action":"stats"`,
			`"kind":"dm"`,
			`"damage":""`,
			`"usable":true`,
			`"messages":2`,
			`"hidden":0`,
		}) {
		testing.expectf(t, strings.contains(out, part), "expected %s in %s", part, out)
	}
	testing.expect_value(t, len(harness.state.messageCache.notes), 0)
}

// The replay check goes on over a restart: the same envelope under another message ID.
@(test)
testMessageCacheFindsOldReplays :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_old_replay")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	first := cacheTestDirectSend(&test, "only once")^
	cacheTestDirectPage(&test, {first})
	cacheTestPump(bob)

	cacheTestStart(bob, test.root)
	copied := first
	copied.id = 180
	cacheTestDirectPage(&test, {copied}, before = 200)
	// It opens from the page before the file is there, and is compared with it afterwards.
	cacheTestPump(bob)
	entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 180)
	testing.expectf(
		t,
		entry.security.failure == .Replayed && entry.content == "",
		"expected a copy of an old message marked, got %v",
		entry.security,
	)
	// The original is still there.
	cacheTestDirectPage(&test, {first}, stripped = true, before = 150)
	cacheTestExpectText(t, bob, 100, "only once")
}

cacheTestDirectDeleteSignature :: proc(
	test: ^CacheTestDirect,
	row: CacheTestRow,
) -> common.SignatureBytes {
	privateKey, _ := common.identityPrivateKeyFromHex(test.alice.config.private_key)
	signature, ok := common.signDirectMessageDelete(
		{
			serverIdentityPublicKey = test.serverKey,
			conversationID = DM_E2EE_TEST_BOB,
			senderUserID = row.senderID,
			original = row.clientMessageID,
		},
		privateKey,
	)
	assert(ok, "expected the delete signed")
	return signature
}

cacheTestDirectDelete :: proc(
	test: ^CacheTestDirect,
	row: CacheTestRow,
	signature: common.SignatureBytes,
) {
	event := ClientTransportRuntimeEvent {
		kind = .MessageDeleted,
		serverID = DM_E2EE_TEST_SERVER,
		editKind = .Direct,
		senderID = row.senderID,
		peerUserID = DM_E2EE_TEST_BOB,
		messageID = row.id,
		messageDeletion = {
			deletedAt = strings.clone(CACHE_TEST_TIME),
			signature = signature,
		},
	}
	testServerHandsOut(&test.bob, &event)
	State_applyRuntimeEvent(&test.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The author's delete erases at once, also of a message that is not loaded; the server's word
// alone only hides, and a server that lists the message again shows it again.
@(test)
testMessageCacheFollowsDeletes :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_deletes")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	for text in ([]string{"loaded", "not loaded", "moderated", "stays"}) {
		cacheTestDirectSend(&test, text)
	}
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestDirectDelete(&test, test.rows[0], cacheTestDirectDeleteSignature(&test, test.rows[0]))
	counts := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.messages, 3)
	testing.expect_value(t, counts.erased, 1)

	cacheTestStart(bob, test.root)
	dmTestApplyKeys(bob, nil, {DM_E2EE_TEST_ALICE})
	cacheTestDirectDelete(&test, test.rows[1], cacheTestDirectDeleteSignature(&test, test.rows[1]))
	cacheTestDirectDelete(&test, test.rows[2], {})
	counts = cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.erased, 2)
	testing.expect_value(t, counts.hidden, 1)

	// The server lists all of them again as if nothing had happened, one without its bytes.
	cacheTestDirectPage(&test, test.rows[:2])
	// Which did not list the other two, as if they were gone; now they are there again.
	cacheTestDirectPage(&test, test.rows[2:], stripped = true)
	for id in 100 ..= 101 {
		entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, id)
		testing.expectf(
			t,
			entry.deleted && entry.edit.deleteStatus == .Author && entry.content == "",
			"expected message %d to stay deleted, got %v",
			id,
			entry.security,
		)
	}
	cacheTestExpectText(t, bob, 102, "moderated")
	cacheTestExpectText(t, bob, 103, "stays")
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).hidden, 0)
}

// A delete that comes before its message: a server that lists the message afterwards is not
// believed.
@(test)
testMessageCacheRemembersDeletesOfUnknownMessages :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_deleted_before")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	cacheTestDirectSend(&test, "deleted before it was seen")
	gone := test.rows[0]
	gone.deleted = true
	gone.deletion = cacheTestDirectDeleteSignature(&test, gone)
	cacheTestDirectSend(&test, "stays")
	// A direct conversation is cached from its first encrypted message on.
	cacheTestDirectPage(&test, {test.rows[1]})
	cacheTestDirectPage(&test, {gone, test.rows[1]})
	for _ in 0 ..< 2 {
		counts := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
		testing.expect_value(t, counts.messages, 1)
		testing.expect_value(t, counts.erased, 1)
		cacheTestStart(bob, test.root)
		cacheTestDirectPage(&test, test.rows[:])
		cacheTestPump(bob)
	}
	entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100)
	testing.expect(
		t,
		entry.deleted && entry.edit.deleteStatus == .Author && entry.content == "",
		"expected the message to stay deleted",
	)
	cacheTestExpectText(t, bob, 101, "stays")
}

// The client starts the worker with its cache, so what has a time limit goes also for a server
// that never answers. A profile without a cache gets no worker for that.
@(test)
testMessageCacheStartDeletesOldCopies :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc85_start")
	defer configTestRemovePathIfExists(root)
	config: Config
	directory := keyBackupTestJoin(
		root,
		"cache",
		strings.repeat("e", 2 * common.FINGERPRINT_SIZE, context.temp_allocator),
	)
	for hasCache in ([]bool{false, true}) {
		state := State_initFromConfig(config)
		defer State_deinit(&state)
		state.messageCacheDir = keyBackupTestJoinOwned(root, "cache")
		if hasCache {
			assert(os.make_directory_all(directory) == nil, "expected a directory")
			for name, index in ([]string{"r5.hcmsgs.0a1b2c3d.damaged", "r5.hcmsgs.unreadable-1"}) {
				path := keyBackupTestJoin(directory, name)
				assert(os.write_entire_file(path, "old") == nil, "expected a file")
				madeUS := time.time_to_unix_nano(time.now()) / 1000 - MESSAGE_CACHE_HOLD_US
				madeUS += i64(index) * 3600 * 1_000_000 // The second has an hour left
				assert(messageCacheStampCopy(path, madeUS) == nil, "expected its time")
			}
		}
		State_messageCacheStart(&state)
		testing.expect_value(t, state.messageCache.worker != nil, hasCache)
		State_messageCacheStop(&state)
	}
	names := keyBackupTestNames(directory)
	testing.expectf(
		t,
		len(names) == 1 && names[0] == "r5.hcmsgs.unreadable-1",
		"expected only the newer copy left, got %v",
		names,
	)
}

// A page that covers a cached message's place without listing it hides it; one that was asked for
// before the message came, or that does not reach it, does not.
@(test)
testMessageCacheFollowsHistoryPages :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_pages")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	for text in ([]string{"a", "b", "c", "d"}) {
		cacheTestDirectSend(&test, text)
	}
	cacheTestDirectPage(&test, test.rows[:])
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 4)

	// Only c and d, as after the start of a re-added member's history: a and b are below it.
	cacheTestDirectPage(&test, test.rows[2:])
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).hidden, 0)
	// An empty page says nothing.
	cacheTestDirectPage(&test, {})
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).hidden, 0)
	// b is missing between a and c.
	without := []CacheTestRow{test.rows[0], test.rows[2], test.rows[3]}
	cacheTestDirectPage(&test, without)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).hidden, 1)

	// An answer that has newer rows than were asked for answers something else.
	cacheTestDirectPage(&test, {test.rows[0], test.rows[3]}, before = 102)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).hidden, 1)

	// e arrives while an answer without it is on its way.
	State_messageCacheHistoryRequested(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
		0,
	)
	last := cacheTestDirectSend(&test, "e")^
	dmTestApplyMessage(
		bob,
		last.id,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		last.clientMessageID,
		last.sealed,
	)
	cacheTestPump(bob)
	answer := ClientTransportRuntimeEvent {
		kind       = .DirectHistoryReceived,
		serverID   = DM_E2EE_TEST_SERVER,
		peerUserID = DM_E2EE_TEST_ALICE,
	}
	for row in without {
		append(&answer.directMessages, cacheTestStored(row, false))
	}
	State_applyRuntimeEvent(bob, &answer)
	ClientTransportRuntimeEvent_deinit(&answer)
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).hidden, 1)

	// A lost connection takes the open requests with it: the next page answers another one.
	State_messageCacheHistoryRequested(
		bob,
		DM_E2EE_TEST_SERVER,
		.Direct,
		DM_E2EE_TEST_ALICE,
		0,
	)
	State_messageCacheForgetRequests(bob, DM_E2EE_TEST_SERVER)
	testing.expect_value(t, len(bob.messageCache.historyRequests), 0)
}

// #142: the file of a kept message goes by what the server's page says of it now, and by its
// refusal when it was removed after the page came.
@(test)
testMessageCachePicturesGoWithTheirFile :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_direct_pictures")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	layout, _ := common.attachmentEncryptedLayout(2000)
	files := [1]common.AttachmentRef{{blobId = {0 = 7, 15 = 1}, size = layout.storedSize}}
	append(
		&test.alice.attachmentUploads,
		UploadedAttachment {
			serverID = DM_E2EE_TEST_SERVER,
			recipientUserID = DM_E2EE_TEST_BOB,
			blobId = files[0].blobId,
			encrypted = true,
			key = {0 = 9},
			storedSize = layout.storedSize,
			fileSize = 2000,
			name = strings.clone("meme.png"),
			mediaType = strings.clone("image/png"),
			width = 3024,
			height = 4032,
		},
	)
	send, envelope, _ := dmTestSend(
		&test.alice,
		DM_E2EE_TEST_BOB,
		"look at this",
		files[0].blobId,
	)
	rows := [1]CacheTestRow {
		{
			id = 100,
			senderID = DM_E2EE_TEST_ALICE,
			clientMessageID = send.clientMessageID,
			sealed = envelope,
			timestamp = CACHE_TEST_TIME,
			files = files[:],
		},
	}
	cacheTestDirectPage(&test, rows[:])
	cacheTestPump(bob)

	ref := AttachmentFileRef {
		serverID       = DM_E2EE_TEST_SERVER,
		kind           = .Direct,
		conversationID = DM_E2EE_TEST_ALICE,
		messageID      = 100,
	}
	// The page still lists the file, and the server refuses it.
	cacheTestStart(bob, test.root)
	bob.pictures.statusOverride = .Ready
	bob.transferWorker = new(ClientTransferWorker)
	bob.transferWorker.nextID = 1
	cacheTestDirectPage(&test, rows[:], stripped = true)
	cacheTestPump(bob)
	cacheTestExpectText(t, bob, 100, "look at this")
	// The size comes from the record's sealed bytes (protocol 52): the page has none.
	shown, shownOK := State_attachmentFile(bob, ref)
	testing.expect(t, shownOK && shown.width == 3024 && shown.height == 4032)
	testing.expect_value(t, State_showPicture(bob, ref), "")
	State_pollPictures(bob, time.tick_now())
	load := State_picture(bob, ref)
	if !testing.expect(t, load != nil && load.status == .Loading, "expected it asked for") {
		return
	}
	event := ClientTransferEvent {
		kind     = .Error,
		serverID = DM_E2EE_TEST_SERVER,
		id       = load.transferID,
		message  = strings.clone(common.ATTACHMENT_REMOVED_MESSAGE),
		toMemory = true,
		removed  = .Admin,
	}
	State_pictureTransferEvent(bob, &event)
	ClientTransferEvent_deinit(&event)
	State_pollPictures(bob, time.tick_now())
	testing.expect(t, State_picture(bob, ref) == nil, "expected the refused picture dropped")
	testing.expect_value(t, State_pictureRule(bob, ref), PictureRule.None)
	cacheTestExpectText(t, bob, 100, "look at this")

	// The page says so itself.
	files[0].removed = true
	files[0].removalKind = .Admin
	cacheTestStart(bob, test.root)
	cacheTestDirectPage(&test, rows[:], stripped = true)
	cacheTestPump(bob)
	cacheTestExpectText(t, bob, 100, "look at this")
	file, ok := State_attachmentFile(bob, ref)
	testing.expect(t, ok && file.removed && file.removalKind == .Admin && file.name == "meme.png")
	testing.expect_value(t, State_pictureRule(bob, ref), PictureRule.None)
}

// alice's sealed edit of row.
cacheTestDirectEdit :: proc(
	test: ^CacheTestDirect,
	row: CacheTestRow,
	editID: int,
	text: string,
) -> common.MessageEdit {
	alicePrivate, _ := common.identityPrivateKeyFromHex(test.alice.config.private_key)
	alicePublic, _ := common.identityPublicKeyFromHex(test.alice.config.public_key)
	bobPublic, _ := common.identityPublicKeyFromHex(test.bob.config.public_key)
	// From before protocol 54, unless she has a device list (cacheTestDirectPhone).
	signingKey := common.SigningKey(alicePrivate)
	aliceKeys, _, _ := Config_encryptionKey(test.alice.config)
	bobKeys, _, _ := Config_encryptionKey(test.bob.config)
	defer common.EncryptionKeyPair_wipe(&aliceKeys)
	defer common.EncryptionKeyPair_wipe(&bobKeys)
	aliceKEM, _ := Config_kemEncapsulationKey(test.alice.config)
	bobKEM, _ := Config_kemEncapsulationKey(test.bob.config)
	edit := common.MessageEdit {
		id = editID,
	}
	assert(common.generateRandomBytes(edit.clientMessageId[:]), "expected an ID")
	if State_ownPin(&test.alice, DM_E2EE_TEST_SERVER) != nil {
		deviceKey, failure := State_messageSigningKey(&test.alice, DM_E2EE_TEST_SERVER)
		assert(failure == "", failure)
		signingKey = deviceKey
		edit.signer = common.MessageSigningKey_signer(deviceKey)
		testNoteSigner(edit.clientMessageId, edit.signer)
	}
	buffer: [common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	count, err := common.sealDirectMessage(
		{
			serverIdentityPublicKey = test.serverKey,
			senderUserID = DM_E2EE_TEST_ALICE,
			recipientUserID = DM_E2EE_TEST_BOB,
			senderIdentityPublicKey = alicePublic,
			recipientIdentityPublicKey = bobPublic,
			clientMessageID = edit.clientMessageId,
		},
		text,
		{
			{DM_E2EE_TEST_ALICE, aliceKeys.publicKey, aliceKEM},
			{DM_E2EE_TEST_BOB, bobKeys.publicKey, bobKEM},
		},
		signingKey,
		buffer[:],
		nil,
		row.clientMessageID,
	)
	assert(err == .None, "expected the edit sealed")
	edit.sealed = slice.clone(buffer[:count], context.temp_allocator)
	return edit
}

@(test)
testMessageCacheKeepsEdits :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_edits")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	row := cacheTestDirectSend(&test, "first version")
	row.edit = cacheTestDirectEdit(&test, row^, 1, "second version")
	cacheTestDirectPage(&test, test.rows[:])
	counts := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.messages, 1)
	testing.expect_value(t, counts.edits, 1)

	cacheTestStart(bob, test.root)
	cacheTestDirectPage(&test, test.rows[:], stripped = true)
	cacheTestPump(bob)
	entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100)
	testing.expectf(
		t,
		entry.edit.status == .Verified && entry.edit.shownContent == "second version",
		"expected the edit from the cache, got %v %q",
		entry.edit.status,
		entry.edit.shownContent,
	)
	// The edit list, whose sealed bytes are gone too.
	list := ClientTransportRuntimeEvent {
		kind       = .MessageEditsReceived,
		serverID   = DM_E2EE_TEST_SERVER,
		editKind   = .Direct,
		senderID   = DM_E2EE_TEST_ALICE,
		peerUserID = DM_E2EE_TEST_ALICE,
		messageID  = 100,
	}
	append(&list.messageEdits, cacheTestEditClone(test.rows[0].edit, true))
	State_applyRuntimeEvent(bob, &list)
	ClientTransportRuntimeEvent_deinit(&list)
	entry = dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100)
	if testing.expect_value(t, len(entry.edit.edits), 1) {
		testing.expect_value(t, entry.edit.editStatuses[0], MessageEditStatus.Verified)
		testing.expect_value(t, entry.edit.edits[0].content, "second version")
	}

	// Its author's delete takes both.
	dmTestApplyKeys(bob, nil, {DM_E2EE_TEST_ALICE})
	signature := cacheTestDirectDeleteSignature(&test, test.rows[0])
	cacheTestDirectDelete(&test, test.rows[0], signature)
	counts = cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, counts.messages, 0)
	testing.expect_value(t, counts.edits, 0)
}

// alice starts over with a new identity key. What she sent before stays readable, marked, also
// after bob accepts the new key; the message bob refused under the old pin opens then.
@(test)
testMessageCacheKeepsMessagesOfAnEarlierIdentity :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_identity")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	cacheTestDirectSend(&test, "from the old key")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)

	other := dmTestState(test.serverKey, DM_E2EE_TEST_ALICE)
	test.alice, other = other, test.alice
	defer State_deinit(&other)
	dmTestApplyKeys(&test.alice, {dmTestBundle(bob, DM_E2EE_TEST_BOB)})
	cacheTestStart(bob, test.root)
	dmTestApplyKeys(bob, {dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)})
	cacheTestDirectSend(&test, "from the new key")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	refused := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 101)
	testing.expectf(
		t,
		refused.security.protection == .Hidden,
		"expected the new key's message refused, got %v",
		refused.security,
	)
	cacheTestExpectText(t, bob, 100, "from the old key")
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 1)

	testing.expect(
		t,
		State_e2eeTrustNewKey(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE),
		"expected the new key accepted",
	)
	cacheTestExpectText(t, bob, 101, "from the new key")
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 2)

	// Now also when both come from the file.
	for restarted in ([]bool{false, true}) {
		if restarted {
			cacheTestStart(bob, test.root)
			cacheTestDirectPage(&test, test.rows[:])
			cacheTestPump(bob)
		}
		cacheTestExpectText(t, bob, 100, "from the old key")
		cacheTestExpectText(t, bob, 101, "from the new key")
		testing.expect(
			t,
			dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100).earlierIdentity &&
			!dmTestEntry(bob, DM_E2EE_TEST_ALICE, 101).earlierIdentity,
			"expected only the old key's message marked",
		)
	}
	State_openDirectConversation(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE)
	view := buildDirectConversationView(bob)
	testing.expectf(
		t,
		len(view.lines) == 2 &&
		strings.contains(view.lines[0].badge, MESSAGE_EARLIER_IDENTITY_TEXT) &&
		view.lines[1].badge == DIRECT_BADGE_ENCRYPTED,
		"expected the mark in the transcript, got %v",
		view.lines,
	)
}

// Signed plaintext messages and the servers' own ways to say nothing leave no file, and a state
// without a cache directory never makes one.
@(test)
testMessageCacheKeepsOnlyEncryptedConversations :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_plain")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	aliceIdentity, _ := common.identityPrivateKeyFromHex(test.alice.config.private_key)
	clientMessageID := messageCacheTestID(9)
	signature, _ := common.signPlaintextDirectMessage(
		{
			serverIdentityPublicKey = test.serverKey,
			senderUserID = DM_E2EE_TEST_ALICE,
			recipientUserID = DM_E2EE_TEST_BOB,
			clientMessageID = clientMessageID,
		},
		"in the clear",
		aliceIdentity,
	)
	dmTestApplyMessage(
		bob,
		100,
		DM_E2EE_TEST_ALICE,
		DM_E2EE_TEST_BOB,
		clientMessageID,
		content = "in the clear",
		signature = signature,
	)
	testing.expect_value(
		t,
		dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100).security.protection,
		DirectMessageProtection.Signed,
	)
	cacheTestPump(bob)
	cacheDir := keyBackupTestJoin(test.root, "cache")
	storageKeyPath := keyBackupTestJoin(test.root, "storage.key")
	testing.expect(t, !os.exists(cacheDir), "expected no cache")
	testing.expect(t, !os.exists(storageKeyPath), "expected no storage key")
	testing.expect_value(t, len(bob.messageCache.conversations), 0)
	// Nobody waits for the history pages of what is not encrypted.
	State_messageCacheHistoryRequested(bob, DM_E2EE_TEST_SERVER, .Room, 5, 0)
	cacheTestDirectPage(&test, {})
	testing.expect_value(t, len(bob.messageCache.historyRequests), 0)
	testing.expect(
		t,
		test.alice.messageCache.worker == nil,
		"expected a state without a cache directory to start no worker",
	)
}

// storage.key gone, damaged and newer: what was cached is moved aside or left alone, never
// deleted, and the messages come from the server again.
@(test)
testMessageCacheStorageKeyLost :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_storage_key")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	cacheTestDirectSend(&test, "comes back")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	storageKeyPath := keyBackupTestJoin(test.root, "storage.key")
	fingerprint := bob.config.servers[0].pinned_server_fingerprint
	serverDir := keyBackupTestJoin(test.root, "cache", fingerprint)
	fileName := fmt.tprintf("d%d.hcmsgs", DM_E2EE_TEST_ALICE)
	path := keyBackupTestJoin(serverDir, fileName)
	original := keyBackupTestReadFile(path)

	// Newer: nothing is touched, and nothing is cached.
	data := keyBackupTestReadFile(storageKeyPath)
	newer := slice.clone(data, context.temp_allocator)
	newer[len(STORAGE_KEY_MAGIC)] = STORAGE_KEY_VERSION + 1
	State_deinitKeepingConfig(bob, test.root, proc(path: string, data: []u8) {
		assert(os.write_entire_file(path, data) == nil, "expected storage.key written")
	}, storageKeyPath, newer)
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	cacheTestExpectText(t, bob, 100, "comes back")
	testing.expect(
		t,
		slice.equal(keyBackupTestReadFile(path), original) &&
		slice.equal(keyBackupTestReadFile(storageKeyPath), newer),
		"expected a newer client's files left alone",
	)

	// Damaged, then gone.
	for round in 0 ..< 2 {
		State_deinitKeepingConfig(bob, test.root, proc(path: string, data: []u8) {
			if data == nil {
				assert(os.remove(path) == nil, "expected storage.key removed")
				return
			}
			assert(os.write_entire_file(path, data) == nil, "expected storage.key written")
		}, storageKeyPath, round == 0 ? data[:20] : nil)
		cacheTestDirectPage(&test, test.rows[:])
		cacheTestPump(bob)
		cacheTestExpectText(t, bob, 100, "comes back")
		// It is cached again, under a new storage key.
		testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 1)
		testing.expect_value(t, len(keyBackupTestReadFile(storageKeyPath)), STORAGE_KEY_FILE_SIZE)
	}
	asides := 0
	for name in keyBackupTestNames(serverDir) {
		if strings.contains(name, ".unreadable-") {
			asides += 1
		}
	}
	testing.expect_value(t, asides, 2)
	testing.expect(
		t,
		len(keyBackupTestNames(test.root)) >= 4,
		"expected the damaged storage key kept",
	)
}

// Stops the client, changes a file of its profile, and starts it again.
@(private = "file")
State_deinitKeepingConfig :: proc(
	state: ^State,
	root: string,
	change: proc(path: string, data: []u8),
	path: string,
	data: []u8,
) {
	State_messageCacheStop(state)
	change(path, data)
	cacheTestStart(state, root)
}

// Alice writes on a phone from now on, a device with a key of its own. bob gets its list, unless
// bobKnows is false.
cacheTestDirectPhone :: proc(
	test: ^CacheTestDirect,
	bobKnows := true,
) -> (
	TestDeviceAccount,
	TestDevice,
) {
	account := testDeviceAccountOf(&test.alice, DM_E2EE_TEST_ALICE)
	phone := TestDeviceAccount_add(&account, 1_500)
	list := TestDeviceAccount_list(account, 1_500)
	test.alice.config.device = {true, phone.privateKey, phone.key}
	keys, ok := Config_deviceKeyBundle(test.alice.config, test.serverKey, testListNames(list))
	assert(ok, "expected the phone's keys")
	states := [2]^State{&test.alice, &test.bob}
	for state in states[:bobKnows ? 2 : 1] {
		event := ClientTransportRuntimeEvent {
			kind     = .UserKeysReceived,
			serverID = DM_E2EE_TEST_SERVER,
		}
		append(
			&event.userKeys,
			common.UserKeyBundle_fromDeviceKeyBundle(
				keys,
				TestDeviceAccount_key(account),
				DM_E2EE_TEST_ALICE,
			),
		)
		append(
			&event.userDeviceLists,
			common.UserDeviceList{DM_E2EE_TEST_ALICE, slice.clone(list)},
		)
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	return account, phone
}

// The mark of a removed device is part of the record: what bob had read before he heard of the
// removal stays unmarked after a restart, and what came afterwards stays marked. An edit has a
// mark of its own.
@(test)
testMessageCacheKeepsTheMarksOfRemovedDevices :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc86_marks")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	account, phone := cacheTestDirectPhone(&test)
	cacheTestDirectSend(&test, "before")
	cacheTestDirectSend(&test, "edited afterwards")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)

	REMOVED_AT :: 1_700_000_000
	TestDeviceAccount_remove(&account, phone, REMOVED_AT)
	removal := TestDeviceAccount_list(account, REMOVED_AT)
	testApplyDeviceLists(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, removal)
	// Whatever the server says of their time: the cache would have them.
	BEFORE_REMOVAL :: "2023-11-13 00:00:00+00"
	cacheTestDirectSend(&test, "after").timestamp = BEFORE_REMOVAL
	test.rows[1].edit = cacheTestDirectEdit(&test, test.rows[1], 1, "the edit")
	test.rows[1].edit.timestamp = BEFORE_REMOVAL
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)

	marked := MessageDeviceView{.Removed, .Before, REMOVED_AT}
	for restart in ([]bool{false, true}) {
		if restart {
			cacheTestStart(bob, test.root)
			cacheTestDirectPage(&test, test.rows[:], stripped = true)
			cacheTestPump(bob)
		}
		for text, index in ([]string{"before", "edited afterwards", "after"}) {
			cacheTestExpectText(t, bob, 100 + index, text)
			entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100 + index)
			testing.expect_value(
				t,
				entry.security.device,
				index == 2 ? marked : MessageDeviceView{},
			)
			testing.expect_value(
				t,
				messageRowDevice(entry.security.device, entry.edit),
				index == 0 ? MessageDeviceView{} : marked,
			)
		}
		edited := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 101).edit
		testing.expect_value(t, edited.shownContent, "the edit")
	}
}

// #142: "own" is this profile's identity key, not the account's ID alone.
@(test)
testMessagesOfAnEarlierIdentityAreNotOwn :: proc(t: ^testing.T) {
	own, earlier := common.IdentityPublicKeyBytes{0 = 1}, common.IdentityPublicKeyBytes{0 = 2}
	testing.expect(t, messageIsOwn(7, own, 7, own))
	// Not from the cache: it was just checked with own.
	testing.expect(t, messageIsOwn(7, own, 7, {}))
	testing.expect(t, !messageIsOwn(7, own, 7, earlier))
	testing.expect(t, !messageIsOwn(7, own, 8, own))
	testing.expect(t, !messageIsOwn(7, own, 8, {}))
	testing.expect(t, !messageIsOwn(0, own, 0, {}), "expected nothing own while signed out")
}
