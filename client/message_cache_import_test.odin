package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// "Only add the messages this computer lacks" (message_cache_import.odin): what a backup's
// messages have to pass before they are in this computer's cache, and what they never change.
// The states are those of the message cache's tests, whose worker runs where it is asked to: here
// on the job's thread, as nobody else pumps it meanwhile.

// Writes a backup with the messages state's cache has.
importTestExport :: proc(state: ^State, path: string) {
	contents := testKeyBackupContents()
	defer KeyBackupContents_deinit(&contents)
	export := KeyBackupMessageExport {
		worker = State_messageCacheWorker(state),
	}
	err := keyBackupTestWriteFile(
		&contents,
		KEY_BACKUP_TEST_PASSPHRASE,
		KEY_BACKUP_TEST_PARAMETERS,
		path,
		&export,
	)
	assert(err == .None && export.conversations > 0 && export.skipped == 0, "expected a backup")
}

// Damage in the backup is said, whether it is in the backup's own stream or came with the cache
// file that was exported, and costs only what it hit.
@(test)
testMessageCacheImportSaysWhatIsDamaged :: proc(t: ^testing.T) {
	for inStream in ([]bool{true, false}) {
		test: CacheTestDirect
		cacheTestDirectInit(t, &test, "hc85_import_damaged")
		defer testReleaseLock(t, &directMessageSendBridgeTestMutex)
		defer cacheTestDirectDeinit(&test)
		bob := &test.bob
		path := keyBackupTestJoin(test.root, "bob.hckeys")
		for text in ([]string{"one", "two", "three"}) {
			cacheTestDirectSend(&test, text)
		}
		cacheTestDirectPage(&test, test.rows[:])
		cacheTestPump(bob)
		if inStream {
			importTestExport(bob, path)
			backup := keyBackupTestReadFile(path)
			backup[len(backup) - 1] ~= 1 // Its only chunk
			assert(os.write_entire_file(path, backup) == nil, "expected the backup damaged")
		} else {
			conversation := State_messageCacheDirect(
				bob,
				DM_E2EE_TEST_SERVER,
				DM_E2EE_TEST_ALICE,
				true,
			)
			file := keyBackupTestReadFile(conversation.path)
			middle := (MESSAGE_CACHE_HEADER_SIZE + len(file)) / 2 // In the second record
			file[middle] ~= 1
			assert(os.write_entire_file(conversation.path, file) == nil, "expected it damaged")
			importTestExport(bob, path)
		}
		importTestForget(bob, test.root)
		expected := MessageCacheImportResult {
			messages  = inStream ? 0 : 2,
			isDamaged = true,
		}
		importTestAdd(t, bob, path, expected)
		text := messageCacheImportText(bob.keyBackup.added.result)
		says := strings.contains(text, "A part of the backup is damaged")
		testing.expectf(t, says, "got %q", text)
	}
}

// Makes state another computer of the same account: its cache and its storage key are gone.
importTestForget :: proc(state: ^State, root: string) {
	State_messageCacheStop(state)
	os.remove_all(keyBackupTestJoin(root, "cache"))
	os.remove(keyBackupTestJoin(root, STORAGE_KEY_FILE_NAME))
	clear(&state.e2ee[0].store.cacheFiles)
	State_e2eeSaveStore(state, &state.e2ee[0])
	cacheTestStart(state, root)
}

importTestStart :: proc(state: ^State, path: string) -> KeyBackupError {
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	err := keyBackupReadFile(path, KEY_BACKUP_TEST_PASSPHRASE, &contents)
	assert(err == .None && contents.messages.present, "expected the backup to open")
	return State_keyBackupStartAdd(state, &contents)
}

importTestFinish :: proc(state: ^State) -> KeyBackupAdded {
	start := time.tick_now()
	for state.keyBackup.job != nil {
		State_pollKeyBackup(state)
		assert(time.tick_since(start) < 60 * time.Second, "expected the job to finish")
		time.sleep(time.Millisecond)
	}
	cacheTestPump(state)
	return state.keyBackup.added
}

// Adds the backup's messages and expects result, with nothing left behind.
@(private = "file")
importTestAdd :: proc(
	t: ^testing.T,
	state: ^State,
	path: string,
	result: MessageCacheImportResult,
	loc := #caller_location,
) {
	testing.expect_value(t, importTestStart(state, path), KeyBackupError.None, loc = loc)
	testing.expect_value(t, state.keyBackup.phase, KeyBackupPhase.Adding, loc = loc)
	added := importTestFinish(state)
	testing.expect_value(t, added.err, KeyBackupError.None, loc = loc)
	testing.expect_value(t, added.result, result, loc = loc)
	for name in keyBackupTestNames(State_profileDir(state)) {
		testing.expectf(t, !strings.contains(name, "import"), "%s is left", name, loc = loc)
	}
}

// Another computer has three messages, one of them edited. This one has one of the three, and a
// newer one: it gets the rest, also where they are on screen already as "could not be decrypted".
@(test)
testMessageCacheImportAddsWhatIsLacking :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_import")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	for text in ([]string{"one", "two", "three"}) {
		cacheTestDirectSend(&test, text)
	}
	test.rows[2].edit = cacheTestDirectEdit(&test, test.rows[2], 1, "three, edited")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	importTestExport(bob, path)

	importTestForget(bob, test.root)
	cacheTestDirectSend(&test, "four")
	cacheTestDirectPage(&test, {test.rows[1], test.rows[3]})
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 2)
	// The server has lost what it had of the others.
	cacheTestDirectPage(&test, test.rows[:], stripped = true)
	cacheTestPump(bob)
	testing.expect(
		t,
		dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100).security.protection != .Encrypted,
		"expected a message that does not open",
	)

	importTestAdd(t, bob, path, {messages = 2, edits = 1, present = 1})
	for text, index in ([]string{"one", "two", "three", "four"}) {
		cacheTestExpectText(t, bob, 100 + index, text)
	}
	edited := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 102)
	testing.expectf(
		t,
		edited.edit.status == .Verified && edited.edit.shownContent == "three, edited",
		"expected the edit shown, got %v",
		edited.edit.status,
	)
	// Shown on Settings → Keys the next time, and then forgotten.
	testing.expect(t, !bob.keyBackup.added.isSeen, "expected nobody to have seen it")
	testing.expect_value(t, bob.keyBackup.scrollTo, KeyBackupResult.Confirmed)
	State_openSettings(bob, .Keys)
	State_pollKeyBackup(bob)
	text := keyBackupAddedText(bob.keyBackup.added)
	testing.expect_value(t, text, "2 messages were added.")
	bob.keyBackup.added.isSeen = true // as when the page draws it in view
	State_closeSettings(bob)
	State_pollKeyBackup(bob)
	testing.expect(t, !bob.keyBackup.added.isDone, "expected it forgotten")

	// A second time changes nothing, and the files hold after a restart.
	importTestAdd(t, bob, path, {present = 4})
	text = keyBackupAddedText(bob.keyBackup.added)
	testing.expect_value(t, text, "No messages were added. This computer has them already.")
	cacheTestStart(bob, test.root)
	cacheTestDirectPage(&test, test.rows[:], stripped = true)
	cacheTestPump(bob)
	cacheTestExpectText(t, bob, 100, "one")
	conversation := State_messageCacheDirect(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
	testing.expect_value(t, conversation.damage, MessageCacheDamage{})
}

// What was deleted here does not come back: by its author, by the server's word alone, or with
// a tombstone for something that this computer's file never had. The server's word alone is not
// noted for such a one: it is added, and the tombstone on screen hides it again.
@(test)
testMessageCacheImportKeepsDeletes :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_import_deleted")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	texts := []string{"by its author", "by the server", "stays", "never here", "nor this one"}
	for text in texts {
		cacheTestDirectSend(&test, text)
	}
	test.rows[0].edit = cacheTestDirectEdit(&test, test.rows[0], 1, "an edit of it")
	test.rows[1].edit = cacheTestDirectEdit(&test, test.rows[1], 2, "another edit")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	importTestExport(bob, path)

	importTestForget(bob, test.root)
	dmTestApplyKeys(bob, nil, {DM_E2EE_TEST_ALICE})
	cacheTestDirectPage(&test, test.rows[:3])
	cacheTestPump(bob)
	cacheTestDirectDelete(&test, test.rows[0], cacheTestDirectDeleteSignature(&test, test.rows[0]))
	cacheTestDirectDelete(&test, test.rows[1], {})
	cacheTestPump(bob)
	// Only the tombstones of these ever came here.
	byAuthor, byServer := test.rows[3], test.rows[4]
	byAuthor.deleted, byServer.deleted = true, true
	byAuthor.deletion = cacheTestDirectDeleteSignature(&test, byAuthor)
	cacheTestDirectPage(&test, {byAuthor, byServer}, before = 105)
	cacheTestPump(bob)
	before := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, before.messages, 1)

	importTestAdd(t, bob, path, {messages = 1, present = 1, removed = 5})
	after := cacheTestStats(bob, DM_E2EE_TEST_ALICE)
	testing.expect_value(t, after.messages, 1)
	testing.expect_value(t, after.hidden, before.hidden + 1)
	testing.expect_value(t, after.erased, before.erased)
	conversation := State_messageCacheDirect(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
	for row, index in test.rows {
		result, found := MessageCacheConversation_lookup(
			conversation,
			{row.senderID, row.clientMessageID},
			row.id,
			false,
		)
		MessageCacheFound_deinit(&found)
		expected := [?]MessageCacheLookup {
			.DeletedByAuthor,
			.Found,
			.Found,
			.DeletedByAuthor,
			.Found,
		}
		testing.expectf(t, result == expected[index], "message %d: %v", index, result)
	}
	// Again: the file knows of the hidden one now.
	importTestAdd(t, bob, path, {present = 1, removed = 6})
}

// A message that sender really sealed to recipient, as a record of the cache.
@(private = "file")
importTestSeal :: proc(
	test: ^CacheTestDirect,
	sender: ^State,
	senderID: int,
	recipient: ^State,
	recipientID: int,
	replacesItself: bool,
) -> MessageCacheMessage {
	senderKeys, senderBundle, _ := Config_encryptionKey(sender.config)
	recipientKeys, recipientBundle, _ := Config_encryptionKey(recipient.config)
	defer common.EncryptionKeyPair_wipe(&senderKeys)
	defer common.EncryptionKeyPair_wipe(&recipientKeys)
	senderKEM, _ := Config_kemEncapsulationKey(sender.config)
	recipientKEM, _ := Config_kemEncapsulationKey(recipient.config)
	ownKEM, _ := Config_kemDecapsulationKey(recipient.config)
	identity, _ := common.identityPrivateKeyFromHex(sender.config.private_key)
	fields := common.DirectMessageAADFields {
		serverIdentityPublicKey    = test.serverKey,
		senderUserID               = senderID,
		recipientUserID            = recipientID,
		senderIdentityPublicKey    = senderBundle.identityPublicKey,
		recipientIdentityPublicKey = recipientBundle.identityPublicKey,
	}
	assert(common.generateRandomBytes(fields.clientMessageID[:]), "expected an ID")
	message := MessageCacheMessage {
		messageID            = 100,
		senderUserID         = senderID,
		clientMessageID      = fields.clientMessageID,
		identityKey          = fields.senderIdentityPublicKey,
		recipientIdentityKey = fields.recipientIdentityPublicKey,
		evidenceKind         = .DirectCore,
	}
	replaces: Maybe(common.ClientMessageID)
	if replacesItself {
		replaces = fields.clientMessageID
		message.isEdit = true
		message.originalMessageID = 99
		message.originalClientMessageID = fields.clientMessageID
	}
	buffer: [common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES]u8
	count, err := common.sealDirectMessage(
		fields,
		"sealed",
		{
			{senderID, senderKeys.publicKey, senderKEM},
			{recipientID, recipientKeys.publicKey, recipientKEM},
		},
		identity,
		buffer[:],
		nil,
		replaces,
	)
	assert(err == .None, "expected it sealed")
	plaintext: common.SealedDirectMessagePlaintext
	plaintext, err = common.openDirectMessage(
		buffer[:count],
		fields,
		recipientID,
		recipientKeys,
		ownKEMKey = ownKEM,
		disclosedKey = &message.messageKey,
	)
	assert(err == .None, "expected it to open")
	messageCachePlaintextFree(&plaintext)
	evidence, _ := common.directMessageEvidence(buffer[:count])
	message.evidence = slice.clone(evidence, context.temp_allocator)
	return message
}

// A picture's size (protocol 52) is part of the sealed bytes, so a picture gets the same space
// whether its message came from the server, from this computer's files, or out of a backup.
@(test)
testMessageCacheImportKeepsAPicturesSize :: proc(t: ^testing.T) {
	PICTURE :: "beach.png"
	shownFile :: proc(files: [dynamic]MessageFile, changed: bool, what: string) -> MessageFile {
		assert(len(files) == 1 && !changed, fmt.tprintf("%s: expected the file", what))
		file := files[0]
		file.name = strings.clone(file.name, context.temp_allocator)
		file.mediaType = strings.clone(file.mediaType, context.temp_allocator)
		return file
	}
	expectSame :: proc(t: ^testing.T, file, fromServer: MessageFile, what: string) {
		testing.expectf(t, file == fromServer, "%s: got %v, not %v", what, file, fromServer)
	}
	expectSize :: proc(t: ^testing.T, file: MessageFile) {
		testing.expect_value(t, [2]u16{file.width, file.height}, [2]u16{3024, 4032})
		testing.expect_value(t, file.name, PICTURE)
	}
	upload :: proc(
		sender: ^State,
		serverID, roomID, peerUserID: int,
	) -> (
		blobID: common.AttachmentBlobID,
		listed: common.AttachmentRef,
	) {
		blobID = sentTestUpload(sender, serverID, roomID, peerUserID, 0x71, PICTURE, true)
		attachment := State_findUploadedAttachment(sender, serverID, blobID)
		attachment.width, attachment.height = 3024, 4032
		// The server never learns the size.
		return blobID, {blobId = blobID, size = attachment.storedSize}
	}

	{
		test: CacheTestDirect
		cacheTestDirectInit(t, &test, "hc85_import_picture")
		defer testReleaseLock(t, &directMessageSendBridgeTestMutex)
		defer cacheTestDirectDeinit(&test)
		bob := &test.bob
		path := keyBackupTestJoin(test.root, "bob.hckeys")
		blobID, listed := upload(&test.alice, DM_E2EE_TEST_SERVER, 0, DM_E2EE_TEST_BOB)
		send, envelope, _ := dmTestSend(&test.alice, DM_E2EE_TEST_BOB, "the beach", blobID)
		row := CacheTestRow {
			id              = 100,
			senderID        = DM_E2EE_TEST_ALICE,
			clientMessageID = send.clientMessageID,
			sealed          = envelope,
			timestamp       = CACHE_TEST_TIME,
			files           = {listed},
		}
		shown :: proc(bob: ^State, what: string) -> MessageFile {
			entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, 100)
			return shownFile(entry.files, entry.filesChanged, what)
		}
		cacheTestDirectPage(&test, {row})
		cacheTestPump(bob)
		fromServer := shown(bob, "direct, from the server")
		expectSize(t, fromServer)
		importTestExport(bob, path)

		cacheTestStart(bob, test.root)
		cacheTestDirectPage(&test, {row}, stripped = true)
		cacheTestPump(bob)
		expectSame(t, shown(bob, "direct, cached"), fromServer, "direct, cached")

		importTestForget(bob, test.root)
		importTestAdd(t, bob, path, {messages = 1})
		cacheTestDirectPage(&test, {row}, stripped = true)
		cacheTestPump(bob)
		expectSame(t, shown(bob, "direct, added"), fromServer, "direct, added")
	}

	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc85_import_room_picture")
	defer cacheTestRoomDeinit(&test)
	alice, bob := &test.pair.alice, &test.pair.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	blobID, listed := upload(alice, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM, 0)
	testSetDraft(State_selectedRoomDraft(alice), "the beach")
	blobIDs := [1]common.AttachmentBlobID{blobID}
	assert(State_sendChannelChat(alice, attachments = blobIDs[:]), "expected the picture sent")
	sent := roomChainTestLast(.SealedMessage)
	sealed := slice.clone(sent.request.bytes, context.temp_allocator)
	page :: proc(
		bob: ^State,
		clientMessageID: common.ClientMessageID,
		sealed: []u8,
		listed: common.AttachmentRef,
		what: string,
	) -> MessageFile {
		State_messageCacheHistoryRequested(
			bob,
			ROOM_CHAIN_TEST_SERVER,
			.Room,
			ROOM_CHAIN_TEST_ROOM,
			0,
		)
		event := ClientTransportRuntimeEvent {
			kind     = .RoomHistoryReceived,
			serverID = ROOM_CHAIN_TEST_SERVER,
			roomID   = ROOM_CHAIN_TEST_ROOM,
		}
		message := common.StoredChatMessage {
			id              = 102,
			senderId        = ROOM_CHAIN_TEST_ALICE,
			senderNickname  = strings.clone("alice"),
			roomId          = ROOM_CHAIN_TEST_ROOM,
			timestamp       = strings.clone(CACHE_TEST_TIME),
			content         = strings.clone(""),
			clientMessageId = clientMessageID,
			sealed          = slice.clone(sealed),
			attachments     = common.AttachmentRefs_clone({listed}),
		}
		append(&event.messages, message)
		roomChainTestApply(bob, &event)
		cacheTestPump(bob)
		entry := roomChainTestEntry(bob, 102)
		return shownFile(entry.files, entry.filesChanged, what)
	}
	clientMessageID := sent.request.clientMessageID
	fromServer := page(bob, clientMessageID, sealed, listed, "room, from the server")
	expectSize(t, fromServer)
	importTestExport(bob, path)

	cacheTestRoomRestart(&test)
	cacheTestRoomSignIn(&test)
	cached := page(bob, clientMessageID, nil, listed, "room, cached")
	expectSame(t, cached, fromServer, "room, cached")

	clear(&bob.e2ee[0].store.roomChains)
	importTestForget(bob, test.root)
	cacheTestRoomSignIn(&test)
	importTestAdd(t, bob, path, {messages = 3, edits = 1})
	added := page(bob, clientMessageID, nil, listed, "room, added")
	expectSame(t, added, fromServer, "room, added")
}

// Records that somebody with the passphrase wrote. The writer's own word counts for nothing.
@(test)
testMessageCacheImportChecksDirectMessages :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_import_checks")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	row := cacheTestDirectSend(&test, "genuine")
	row.edit = cacheTestDirectEdit(&test, row^, 1, "genuine, edited")
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	conversation := State_messageCacheDirect(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
	lookedUp, message := MessageCacheConversation_lookup(
		conversation,
		{row.senderID, row.clientMessageID},
		row.id,
		false,
	)
	defer MessageCacheFound_deinit(&message)
	alsoFound, edit := MessageCacheConversation_lookup(
		conversation,
		{row.senderID, row.edit.clientMessageId},
		row.edit.id,
		true,
	)
	defer MessageCacheFound_deinit(&edit)
	assert(lookedUp == .Found && alsoFound == .Found, "expected both in the file")

	otherKey: common.IdentityPublicKeyBytes = 3
	change :: proc(message: ^MessageCacheMessage, what: string) {
		switch what {
		case "another sender's key":
			message.identityKey = 3
		case "another recipient's key":
			message.recipientIdentityKey = 3
		case "another ID":
			message.clientMessageID[0] ~= 1
		case "another message key":
			message.messageKey[0] ~= 1
		case "another sender":
			message.senderUserID = 77
		case "from the recipient":
			message.senderUserID = DM_E2EE_TEST_BOB
			message.identityKey, message.recipientIdentityKey =
				message.recipientIdentityKey, message.identityKey
		case "an edit as a message":
			message.isEdit = false
		case "a message as an edit":
			message.isEdit = true
			message.originalMessageID = 100
			message.originalClientMessageID = 9
		case "an edit of another message":
			message.originalClientMessageID[0] ~= 1
		case "another signature":
			message.evidence[len(message.evidence) - 1] ~= 1
		case "another text":
			message.evidence[len(message.evidence) - size_of(common.SignatureBytes) - 1] ~= 1
		case "an unknown version":
			message.evidence[0] = 200
		case:
			panic("expected a known forgery")
		}
	}
	forgeries := []string {
		"another sender's key",
		"another recipient's key",
		"another ID",
		"another message key",
		"another sender",
		"from the recipient",
		"an edit as a message",
		"a message as an edit",
		"an edit of another message",
		"another signature",
		"another text",
		"an unknown version",
		// Genuine, and no part of this conversation, or of any message.
		"carol's to alice",
		"an edit of itself",
	}
	carol := dmTestState(test.serverKey, DM_E2EE_TEST_CAROL)
	defer State_deinit(&carol)
	dmTestApplyKeys(bob, {dmTestBundle(&carol, DM_E2EE_TEST_CAROL)})
	for what in forgeries {
		importTestForget(bob, test.root)
		forged := strings.has_prefix(what, "an edit") ? edit.message : message.message
		switch what {
		case "carol's to alice":
			forged = importTestSeal(
				&test,
				&carol,
				DM_E2EE_TEST_CAROL,
				&test.alice,
				DM_E2EE_TEST_ALICE,
				false,
			)
		case "an edit of itself":
			forged = importTestSeal(
				&test,
				&test.alice,
				DM_E2EE_TEST_ALICE,
				bob,
				DM_E2EE_TEST_BOB,
				true,
			)
		case:
			forged.evidence = slice.clone(forged.evidence, context.temp_allocator)
			change(&forged, what)
		}
		target := State_messageCacheDirect(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
		cacheTestPump(bob)
		assert(
			MessageCacheWorker_add(bob.messageCache.worker, target, {forged}) == nil,
			"expected the forgery written",
		)
		importTestExport(bob, path)
		importTestForget(bob, test.root)
		bob.keyBackup.addPatience = 20 * time.Millisecond // Nobody will tell bob who 77 is
		testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
		added := importTestFinish(bob)
		testing.expectf(
			t,
			added.err == .None && added.result == {refused = 1},
			"%s: %v",
			what,
			added,
		)
	}

	// Both as they are, and one that bob sent, but this computer goes by another key of alice's.
	importTestForget(bob, test.root)
	cacheTestDirectSend(&test, "from bob", fromBob = true)
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	importTestExport(bob, path)
	importTestForget(bob, test.root)
	pinned, _ := KeyStore_pin(&bob.e2ee[0].store, DM_E2EE_TEST_ALICE)
	pin, other := KeyPin_clone(pinned^), KeyPin_clone(pinned^)
	other.known.accountKey = otherKey
	KeyStore_setPin(&bob.e2ee[0].store, other)
	importTestAdd(t, bob, path, {refused = 3})
	testing.expect_value(
		t,
		keyBackupAddedText(bob.keyBackup.added),
		"No messages were added. 3 could not be checked against the contacts this computer " +
		"knows, and were left out.",
	)
	KeyStore_setPin(&bob.e2ee[0].store, pin)
	Server_clearPicturePeople(&bob.config.servers[0])
	importTestAdd(t, bob, path, {messages = 2, edits = 1})
	// That bob wrote to alice once is no yes to pictures on this computer (pictures.odin).
	cacheTestDirectPage(&test, test.rows[:], stripped = true)
	cacheTestPump(bob)
	cacheTestExpectText(t, bob, test.rows[1].id, "from bob")
	testing.expect(
		t,
		!State_picturesLoadHere(bob, DM_E2EE_TEST_SERVER, .Direct, DM_E2EE_TEST_ALICE),
		"expected an added message not to turn alice's pictures on",
	)
}

// A room's messages, checked against the member log this computer verified.
@(test)
testMessageCacheImportChecksRoomMessages :: proc(t: ^testing.T) {
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc85_import_room")
	defer cacheTestRoomDeinit(&test)
	bob := &test.pair.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	importTestExport(bob, path)
	restart :: proc(test: ^CacheTestRoom, signIn := true) {
		clear(&test.pair.bob.e2ee[0].store.roomChains)
		importTestForget(&test.pair.bob, test.root)
		if signIn {
			cacheTestRoomSignIn(test)
		}
	}

	restart(&test)
	cacheTestRoomPage(&test)
	cacheTestPump(bob)
	testing.expect(
		t,
		roomChainTestEntry(bob, 100).security.protection != .Encrypted,
		"expected a message that does not open",
	)
	importTestAdd(t, bob, path, {messages = 2, edits = 1})
	cacheTestRoomExpect(t, &test)

	// Whose they are and where goes into the key store also while nobody opens the room (#86).
	restart(&test)
	KeyStore_dropNames(&bob.e2ee[0].store)
	users := ClientTransportRuntimeEvent {
		kind     = .UserListReceived,
		serverID = ROOM_CHAIN_TEST_SERVER,
	}
	alice := common.UserSummary {
		id       = ROOM_CHAIN_TEST_ALICE,
		nickname = strings.clone("alice"),
	}
	append(&users.users, alice)
	State_applyRuntimeEvent(bob, &users)
	ClientTransportRuntimeEvent_deinit(&users)
	importTestAdd(t, bob, path, {messages = 2, edits = 1})
	names := bob.e2ee[0].store
	testing.expect_value(t, KeyStore_name(names, .Room, ROOM_CHAIN_TEST_ROOM), "secret")
	testing.expect_value(t, KeyStore_name(names, .Direct, ROOM_CHAIN_TEST_ALICE), "alice")

	// This computer's log ends before the messages' epoch, though alice is a member since the
	// first; and it is known to be older than the room's.
	leftOut :: proc(problem: MessageCacheImportProblem) -> (result: MessageCacheImportResult) {
		result.skipped[problem] = 1
		result.skippedSize = 3
		return
	}
	restart(&test)
	roomChainTestListRoom(bob, 1)
	State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM).state.version = 1
	importTestAdd(t, bob, path, {refused = 3})
	restart(&test)
	roomChainTestListRoom(bob, 3)
	bob.keyBackup.addPatience = 20 * time.Millisecond
	importTestAdd(t, bob, path, leftOut(.NotConnected))

	// The log says that alice was no member yet, or not any more, or nothing about alice.
	room := State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
	alices := 0
	for room.memberships[alices].userID != ROOM_CHAIN_TEST_ALICE {
		alices += 1
	}
	for changed in ([]RoomLogMembership {
			{ROOM_CHAIN_TEST_ALICE, 3, 0},
			{ROOM_CHAIN_TEST_ALICE, 1, 2},
			{ROOM_CHAIN_TEST_CAROL, 1, 0},
		}) {
		restart(&test)
		room = State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		room.memberships[alices] = changed
		importTestAdd(t, bob, path, {refused = 3})
	}

	// The log had alice's device, which is the account key, not yet, not any more, or it had only
	// another one (#86).
	accountKey := room.state.identities[ROOM_CHAIN_TEST_ALICE]
	device := common.DevicePublicKeyBytes(accountKey)
	for span, index in ([]common.RoomLogDeviceSpan {
			{device, 0, 0},
			{device, 3, 0},
			{device, 0, 2},
			{testDevice().key, 0, 0},
		}) {
		restart(&test)
		room = State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM)
		spans := make([dynamic]common.RoomLogDeviceSpan, 0, 1)
		append(&spans, span)
		room.state.spans[ROOM_CHAIN_TEST_ALICE] = spans
		result := MessageCacheImportResult{refused = 3}
		if index == 0 {
			result = {messages = 2, edits = 1}
		}
		importTestAdd(t, bob, path, result)
	}

	// Signed by somebody else, or opened with another key, under alice's name.
	restart(&test)
	importTestAdd(t, bob, path, {messages = 2, edits = 1})
	conversation := State_messageCacheConversation(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	lookup, found := MessageCacheConversation_lookup(
		conversation,
		{ROOM_CHAIN_TEST_ALICE, test.messages[0].request.clientMessageID},
		100,
		false,
	)
	defer MessageCacheFound_deinit(&found)
	assert(lookup == .Found, "expected the message in the file")
	for what in ([]string{"signature", "key", "ciphertext"}) {
		restart(&test)
		forged := found.message
		forged.evidence = slice.clone(found.message.evidence, context.temp_allocator)
		switch what {
		case "signature":
			forged.evidence[len(forged.evidence) - 1] ~= 1
		case "key":
			forged.messageKey[0] ~= 1
		case "ciphertext":
			forged.evidence[len(forged.evidence) - 70] ~= 1
		}
		target := State_messageCacheConversation(
			bob,
			ROOM_CHAIN_TEST_SERVER,
			.Room,
			ROOM_CHAIN_TEST_ROOM,
		)
		cacheTestPump(bob)
		assert(
			MessageCacheWorker_add(bob.messageCache.worker, target, {forged}) == nil,
			"expected the forgery written",
		)
		forgedPath := keyBackupTestJoin(test.root, fmt.tprintf("%s.hckeys", what))
		importTestExport(bob, forgedPath)
		restart(&test)
		importTestAdd(t, bob, forgedPath, {refused = 1})
	}

	// The room is not in the list, there is no list, and its log did not verify.
	restart(&test, signIn = false)
	bob.keyBackup.addPatience = 20 * time.Millisecond
	importTestAdd(t, bob, path, leftOut(.NotConnected))
	cacheTestRoomNoRooms(bob)
	importTestAdd(t, bob, path, leftOut(.NotInRoom))
	roomChainTestListRoom(bob, 2)
	importTestAdd(t, bob, path, leftOut(.NotConnected))
	State_findRoomLog(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ROOM).status = .Failed
	importTestAdd(t, bob, path, leftOut(.BadRoomLog))
}

// The accounts whose bundles were asked for, in order. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
importTestFetched: [dynamic]int

@(private = "file")
importTestFetchBridge :: proc(transport: ^ClientServerTransport, userIDs: []int) -> bool {
	// Other tests run in parallel, and not every one that asks for keys holds the lock.
	if transport.serverID != ROOM_CHAIN_TEST_SERVER {
		return false
	}
	append(&importTestFetched, ..userIDs)
	return true
}

// #259: a job asks the server only for the keys of accounts it looked up and does not know. Alice
// is pinned, so nobody asks for her bundle, however long the room's list and its log take; carol
// and dave are not. And whom the server has no key for is not asked for again.
@(test)
testMessageCacheImportAsksOnlyForUnknownSenders :: proc(t: ^testing.T) {
	CAROL :: ROOM_CHAIN_TEST_CAROL
	DAVE :: ROOM_CHAIN_TEST_CAROL + 1
	test: CacheTestRoom
	cacheTestRoomInit(t, &test, "hc259_import_asks")
	defer cacheTestRoomDeinit(&test)
	e2eeFetchBridge = importTestFetchBridge // cacheTestRoomDeinit puts the client's back
	defer {
		delete(importTestFetched)
		importTestFetched = nil
	}
	bob := &test.pair.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	room := State_messageCacheConversation(
		bob,
		ROOM_CHAIN_TEST_SERVER,
		.Room,
		ROOM_CHAIN_TEST_ROOM,
	)
	lookup, found := MessageCacheConversation_lookup(
		room,
		{ROOM_CHAIN_TEST_ALICE, test.messages[0].request.clientMessageID},
		100,
		false,
	)
	defer MessageCacheFound_deinit(&found)
	assert(lookup == .Found, "expected the message in the file")
	for senderID in ([]int{CAROL, DAVE}) {
		message := found.message
		message.senderUserID = senderID
		message.messageID = 100 + senderID
		err := MessageCacheWorker_add(bob.messageCache.worker, room, {message})
		assert(err == nil, "expected it written")
	}
	importTestExport(bob, path)
	clear(&bob.e2ee[0].store.roomChains)
	importTestForget(bob, test.root)
	clear(&importTestFetched)

	// The server answers whatever it is asked, so that nothing is held back as on its way.
	poll :: proc(state: ^State, missing: ..int) {
		State_pollKeyBackup(state)
		event := ClientTransportRuntimeEvent {
			kind     = .UserKeysReceived,
			serverID = ROOM_CHAIN_TEST_SERVER,
		}
		append(&event.missingUserIDs, ..missing)
		roomChainTestApply(state, &event)
	}
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	importTestWaitAsking(bob)
	for isListed in ([]bool{false, true}) {
		if isListed {
			roomChainTestListRoom(bob, 2)
		}
		for _ in 0 ..< 3 {
			poll(bob, ..importTestFetched[:])
		}
		testing.expectf(
			t,
			len(importTestFetched) == 0,
			"expected nobody asked for without the log, listed %v, got %v",
			isListed,
			importTestFetched,
		)
	}

	clear(&importTestFetched)
	cacheTestRoomSignIn(&test)
	State_pollKeyBackup(bob)
	for _ in 0 ..< 3 {
		poll(bob, CAROL)
	}
	testing.expectf(
		t,
		slice.equal(importTestFetched[:], []int{CAROL, DAVE}),
		"expected carol and dave asked for once, got %v",
		importTestFetched,
	)
	testing.expect(t, bob.keyBackup.job != nil, "expected the job to wait for dave's key")
	poll(bob, DAVE)
	testing.expect_value(
		t,
		importTestFinish(bob).result,
		MessageCacheImportResult{messages = 2, edits = 1, refused = 2},
	)
	testing.expect_value(t, len(importTestFetched), 2)
}

// What is left out as a whole, and a job that ends early.
@(test)
testMessageCacheImportLeavesOut :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc85_import_left_out")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	for text in ([]string{"one", "two"}) {
		cacheTestDirectSend(&test, text)
	}
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	importTestExport(bob, path)
	leftOut :: proc(problem: MessageCacheImportProblem) -> (result: MessageCacheImportResult) {
		result.skipped[problem] = 1
		result.skippedSize = 2
		return
	}
	importTestForget(bob, test.root)
	connection := State_serverConnection(bob, DM_E2EE_TEST_SERVER)
	bob.keyBackup.addPatience = 20 * time.Millisecond
	connection.status = .Connecting
	importTestAdd(t, bob, path, leftOut(.NotConnected))
	connection.status = .Established
	connection.userID = 99
	importTestAdd(t, bob, path, leftOut(.OtherAccount))
	connection.userID = DM_E2EE_TEST_BOB
	serverKey := bob.config.servers[0].pinned_server_public_key
	bob.config.servers[0].pinned_server_public_key = ""
	importTestAdd(t, bob, path, leftOut(.NoServer))
	bob.config.servers[0].pinned_server_public_key = serverKey
	// Nobody knows alice, and her key does not come in time.
	testRemovePin(&bob.e2ee[0].store, DM_E2EE_TEST_ALICE)
	importTestAdd(t, bob, path, {refused = 2})
	// It does, a little later.
	bob.keyBackup.addPatience = 0
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	importTestWaitAsking(bob)
	State_pollKeyBackup(bob)
	dmTestApplyKeys(bob, {dmTestBundle(&test.alice, DM_E2EE_TEST_ALICE)})
	testing.expect_value(
		t,
		importTestFinish(bob).result,
		MessageCacheImportResult{messages = 2},
	)
	importTestForget(bob, test.root)
	connection = State_serverConnection(bob, DM_E2EE_TEST_SERVER)

	// One of them came while they were checked.
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	importTestWaitAsking(bob)
	{
		sync.guard(&bob.keyBackup.job.add.mutex)
		bob.keyBackup.job.add.beforeWrite = proc(task: ^MessageCacheImport) {
			staged: MessageCacheConversation
			defer MessageCacheConversation_reset(&staged)
			item := &task.conversations[0]
			assert(messageCacheImportOpen(task, item.path, &staged), "expected its file")
			entry := staged.index.entries[0]
			_, found := MessageCacheConversation_lookup(&staged, entry.ref, entry.messageID, false)
			defer MessageCacheFound_deinit(&found)
			sync.guard(&task.worker.filesMutex)
			err := MessageCacheWorker_add(task.worker, item.conversation, {found.message})
			assert(err == nil, "expected it written")
		}
	}
	testing.expect_value(
		t,
		importTestFinish(bob).result,
		MessageCacheImportResult{messages = 1, present = 1},
	)
	importTestForget(bob, test.root)
	connection = State_serverConnection(bob, DM_E2EE_TEST_SERVER)

	// Her messages were deleted on this computer after the job had asked.
	bob.keyBackup.addPatience = 0
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	conversation := State_messageCacheDirect(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, true)
	importTestDeleteMeanwhile(bob, conversation)
	added := importTestFinish(bob)
	testing.expect_value(t, added.result, leftOut(.Deleted))
	testing.expect_value(t, cacheTestStats(bob, DM_E2EE_TEST_ALICE).messages, 0)

	// Stopped by the user, by the end of the cache, and with the state.
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	State_keyBackupStop(bob)
	testing.expect_value(t, importTestFinish(bob).err, KeyBackupError.Cancelled)
	testing.expect_value(t, keyBackupAddedText(bob.keyBackup.added), "Stopped.")
	connection.status = .Connecting // so that it waits
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
	State_messageCacheStop(bob)
	testing.expect_value(t, bob.keyBackup.job.err, KeyBackupError.Cancelled)
	State_pollKeyBackup(bob)
	testing.expect_value(t, bob.keyBackup.added.err, KeyBackupError.Cancelled)
	testing.expect_value(t, importTestStart(bob, path), KeyBackupError.None)
}

// Whether a message is marked is this computer's to say, by what it knows of the sender's devices.
// The backup's own computer had not heard of the removal. What this one has stays as it is, and
// what it does not know about a device it does not learn from a file.
@(test)
testMessageCacheImportMarksRemovedDevices :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc86_import_marks")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	cacheTestDirectSend(&test, "by the account key")
	account, phone := cacheTestDirectPhone(&test)
	for text in ([]string{"read here", "not read here", "nor this"}) {
		cacheTestDirectSend(&test, text)
	}
	// Marked all the same: the cache keeps these, and this computer's did not have it.
	test.rows[3].timestamp = "2023-11-13 00:00:00+00"
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	importTestExport(bob, path)

	importTestForget(bob, test.root)
	// The server has answered about alice, and nothing was removed yet.
	dmTestApplyKeys(bob, nil, {DM_E2EE_TEST_ALICE})
	cacheTestDirectPage(&test, test.rows[1:2])
	cacheTestPump(bob)
	REMOVED_AT :: 1_700_000_000
	TestDeviceAccount_remove(&account, phone, REMOVED_AT)
	removal := TestDeviceAccount_list(account, REMOVED_AT)
	testApplyDeviceLists(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, removal)
	pinned :: proc(state: ^State) -> string {
		pin, _ := KeyStore_pin(&state.e2ee[0].store, DM_E2EE_TEST_ALICE)
		return fmt.tprint(pin.known.devices, len(pin.known.lists), pin.awaited)
	}
	before := pinned(bob)
	importTestAdd(t, bob, path, {messages = 3, present = 1})
	testing.expect_value(t, pinned(bob), before)

	cacheTestDirectPage(&test, test.rows[:], stripped = true)
	cacheTestPump(bob)
	marked := MessageDeviceView{.Removed, .Afterwards, REMOVED_AT}
	beforeRemoval := MessageDeviceView{.Removed, .Before, REMOVED_AT}
	devices := [?]MessageDeviceView{{}, {}, marked, beforeRemoval}
	for row, index in test.rows {
		entry := dmTestEntry(bob, DM_E2EE_TEST_ALICE, row.id)
		testing.expect_value(t, entry.security.protection, DirectMessageProtection.Encrypted)
		testing.expect_value(t, entry.security.device, devices[index])
	}

	// A computer that knows alice's account but none of her lists takes only what the account key
	// signed, and does not get a list from the file.
	importTestForget(bob, test.root)
	testRemovePin(&bob.e2ee[0].store, DM_E2EE_TEST_ALICE)
	KeyStore_setPin(
		&bob.e2ee[0].store,
		KeyPin_init(DM_E2EE_TEST_ALICE, TestDeviceAccount_key(account)),
	)
	before = pinned(bob)
	importTestAdd(t, bob, path, {messages = 1, refused = 3})
	testing.expect_value(t, pinned(bob), before)
}

// A message in the backup names a device list that is not here. It could be one that removes the
// device, so the message stays out until this computer has the list, from the server.
@(test)
testMessageCacheImportNeedsTheNamedLists :: proc(t: ^testing.T) {
	test: CacheTestDirect
	cacheTestDirectInit(t, &test, "hc86_import_lists")
	defer cacheTestDirectDeinit(&test)
	bob := &test.bob
	path := keyBackupTestJoin(test.root, "bob.hckeys")
	account, _ := cacheTestDirectPhone(&test)
	first := TestDeviceAccount_list(account, 1_500)
	cacheTestDirectSend(&test, "names the first list")
	TestDeviceAccount_add(&account, 1_600)
	second := TestDeviceAccount_list(account, 1_600)
	learned := State_ownListsLearn(&test.alice, DM_E2EE_TEST_SERVER, {second})
	assert(learned, "expected the second list to be new")
	testApplyDeviceLists(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, second)
	row := cacheTestDirectSend(&test, "names the second list")
	_, lists, _, _ := common.MessageSigner_read(testSignerOf(row.clientMessageID))
	assert(lists == testListNames(second), fmt.tprintf("expected the second list, got %v", lists))
	cacheTestDirectPage(&test, test.rows[:])
	cacheTestPump(bob)
	importTestExport(bob, path)

	importTestForget(bob, test.root)
	testRemovePin(&bob.e2ee[0].store, DM_E2EE_TEST_ALICE)
	pin := KeyPin_init(DM_E2EE_TEST_ALICE, TestDeviceAccount_key(account))
	KeyPin_takeKeys(&pin, test.serverKey, nil, {first}, false)
	KeyStore_setPin(&bob.e2ee[0].store, pin)
	importTestAdd(t, bob, path, {messages = 1, refused = 1})
	testApplyDeviceLists(bob, DM_E2EE_TEST_SERVER, DM_E2EE_TEST_ALICE, second)
	importTestAdd(t, bob, path, {messages = 1, present = 1})
}

@(private = "file")
importTestWaitAsking :: proc(state: ^State) {
	job := state.keyBackup.job
	start := time.tick_now()
	for isAsking := false; !isAsking; {
		assert(time.tick_since(start) < 60 * time.Second, "expected the job to ask")
		time.sleep(time.Millisecond)
		sync.guard(&job.add.mutex)
		isAsking = job.add.step == .Asking
	}
}

// Answers the job's question, and deletes the conversation's file before the job goes on.
@(private = "file")
importTestDeleteMeanwhile :: proc(state: ^State, conversation: ^MessageCacheConversation) {
	worker := state.messageCache.worker
	importTestWaitAsking(state)
	// Whoever does the worker's work waits until this returns.
	sync.guard(&worker.filesMutex)
	State_pollKeyBackup(state)
	MessageCacheWorker_deleteConversation(worker, conversation)
}
