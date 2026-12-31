package client

import "../common"
import "core:slice"
import "core:strings"
import "core:testing"

// Messages that are read while the server has not answered yet whether their device was removed
// (early_messages.odin, #444). alice writes on her phone, which she removes; bob starts his client
// and hears of the messages and of the removal in different orders. Unencrypted rooms are in
// message_devices_room_test.odin, two servers in e2ee_devices_test.odin.

@(private = "file")
SERVER :: DM_E2EE_TEST_SERVER
@(private = "file")
ALICE :: DM_E2EE_TEST_ALICE
@(private = "file")
REMOVED_AT :: 1_700_000_000 // 2023-11-14
@(private = "file")
BEFORE_REMOVAL :: "2023-11-13 00:00:00+00"
@(private = "file")
MARKED :: MessageDeviceView{.Removed, .Before, REMOVED_AT}

@(private = "file")
Test :: struct {
	using direct: CacheTestDirect,
	account:      TestDeviceAccount,
	phone:        TestDevice,
	removal:      []u8, // The list without the phone; nobody has heard of it yet
}

// alice's phone wrote a message and edited it, and wrote another one.
@(private = "file")
begin :: proc(t: ^testing.T, test: ^Test, name: string) {
	cacheTestDirectInit(t, &test.direct, name)
	test.account, test.phone = cacheTestDirectPhone(&test.direct)
	write(test)
}

@(private = "file")
write :: proc(test: ^Test) {
	for text in ([]string{"edited", "as it was"}) {
		cacheTestDirectSend(&test.direct, text).timestamp = BEFORE_REMOVAL
	}
	test.rows[0].edit = cacheTestDirectEdit(&test.direct, test.rows[0], 1, "the edit")
	test.rows[0].edit.timestamp = BEFORE_REMOVAL
}

@(private = "file")
remove :: proc(test: ^Test) {
	TestDeviceAccount_remove(&test.account, test.phone, REMOVED_AT)
	test.removal = TestDeviceAccount_list(test.account, REMOVED_AT)
}

// bob reads the page and the list of edits.
@(private = "file")
read :: proc(test: ^Test, stripped := false) {
	cacheTestDirectPage(&test.direct, test.rows[:], stripped)
	if stripped {
		cacheTestPump(&test.bob) // Nobody opens the list of a message that is not shown
	}
	event := ClientTransportRuntimeEvent {
		kind       = .MessageEditsReceived,
		serverID   = SERVER,
		editKind   = .Direct,
		senderID   = ALICE,
		peerUserID = ALICE,
		messageID  = test.rows[0].id,
	}
	edit := test.rows[0].edit
	edit.timestamp = strings.clone(edit.timestamp)
	edit.content = strings.clone("")
	edit.sealed = stripped ? nil : slice.clone(edit.sealed)
	append(&event.messageEdits, edit)
	testServerHandsOut(&test.bob, &event)
	State_applyRuntimeEvent(&test.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Only the fetched lists, or the answer about alice's keys, which has them too.
@(private = "file")
hearRemoval :: proc(test: ^Test, inKeys := false) {
	if !inKeys {
		testApplyDeviceLists(&test.bob, SERVER, ALICE, test.removal)
		return
	}
	first := test.account.first
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = SERVER,
	}
	append(
		&event.userKeys,
		testBundleOf(test.account, first, test.serverKey, REMOVED_AT, test.removal),
	)
	append(&event.userDeviceLists, common.UserDeviceList{ALICE, slice.clone(test.removal)})
	State_applyRuntimeEvent(&test.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Another server, on which bob knows alice too, names the removal.
@(private = "file")
hearElsewhere :: proc(test: ^Test) {
	bob := &test.bob
	here, _ := KeyStore_pin(&State_e2eeServer(bob, SERVER).store, ALICE)
	pin := KeyPin_clone(here^)
	_, err := common.KnownDeviceLists_learn(&pin.known, test.removal)
	assert(err == .None, "expected the removal learned")
	append(&State_e2eeServer(bob, SERVER + 1).store.pins, pin)
	State_e2eeShareLists(bob, pin.known.accountKey)
}

@(private = "file")
expectRows :: proc(
	t: ^testing.T,
	test: ^Test,
	device: MessageDeviceView,
	loc := #caller_location,
) {
	cacheTestExpectText(t, &test.bob, 100, "edited", loc)
	cacheTestExpectText(t, &test.bob, 101, "as it was", loc)
	for id in 100 ..= 101 {
		entry := dmTestEntry(&test.bob, ALICE, id)
		testing.expect_value(t, entry.security.device, device, loc = loc)
	}
	edit := dmTestEntry(&test.bob, ALICE, 100).edit
	testing.expect_value(t, edit.shownContent, "the edit", loc = loc)
	testing.expect_value(t, edit.shownDevice, device, loc = loc)
	if testing.expect_value(t, len(edit.edits), 1, loc = loc) {
		testing.expect_value(t, edit.editStatuses[0], MessageEditStatus.Verified, loc = loc)
		testing.expect_value(t, edit.editDevices[0], device, loc = loc)
	}
}

// The rows now, and after a restart, from the file alone.
@(private = "file")
expect :: proc(
	t: ^testing.T,
	test: ^Test,
	device: MessageDeviceView,
	loc := #caller_location,
) {
	cacheTestPump(&test.bob)
	expectRows(t, test, device, loc)
	cacheTestStart(&test.bob, test.root)
	read(test, stripped = true)
	cacheTestPump(&test.bob)
	expectRows(t, test, device, loc)
}

@(private = "file")
Order :: enum u8 {
	RemovalFirst,
	MessagesFirst,
	MessagesFirstUncached, // And the removal before the worker wrote anything
	MessagesBeforeTheKeys,
}

@(private = "file")
expectMarkedInOrder :: proc(t: ^testing.T, name: string, order: Order) {
	test: Test
	begin(t, &test, name)
	defer cacheTestDirectDeinit(&test.direct)
	remove(&test)
	cacheTestStart(&test.bob, test.root)
	if order == .RemovalFirst {
		hearRemoval(&test)
	}
	read(&test)
	if order != .MessagesFirstUncached {
		cacheTestPump(&test.bob)
	}
	if order != .RemovalFirst {
		expectRows(t, &test, {})
		hearRemoval(&test, inKeys = order == .MessagesBeforeTheKeys)
		expectRows(t, &test, MARKED)
	}
	expect(t, &test, MARKED)
}

@(test)
testMessagesAfterARemovalAreMarked :: proc(t: ^testing.T) {
	expectMarkedInOrder(t, "hc444_removal_first", .RemovalFirst)
}

@(test)
testMessagesBeforeTheAnswerAreMarked :: proc(t: ^testing.T) {
	expectMarkedInOrder(t, "hc444_messages_first", .MessagesFirst)
}

@(test)
testMessagesNotYetInTheFileAreMarked :: proc(t: ^testing.T) {
	expectMarkedInOrder(t, "hc444_uncached", .MessagesFirstUncached)
}

@(test)
testMessagesBeforeTheKeysAreMarked :: proc(t: ^testing.T) {
	expectMarkedInOrder(t, "hc444_keys", .MessagesBeforeTheKeys)
}

// The server has answered, without a removal: what was read until then was verified before one that
// comes later (D41), and stays so.
@(test)
testMessagesBeforeALaterRemovalStayUnmarked :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc444_answered")
	defer cacheTestDirectDeinit(&test.direct)
	cacheTestStart(&test.bob, test.root)
	read(&test)
	cacheTestPump(&test.bob)
	dmTestApplyKeys(&test.bob, nil, {ALICE})
	remove(&test)
	hearRemoval(&test)
	expect(t, &test, {})
}

// Something stays unanswered: the question about alice, or bob's mailbox. Once EARLY_MESSAGE_MAX_MS
// have passed, what was read counts as read before a later removal, as if all was answered.
@(private = "file")
expectOver :: proc(t: ^testing.T, name: string, isMailbox: bool, passedMS: i64, isOver: bool) {
	test: Test
	begin(t, &test, name)
	defer cacheTestDirectDeinit(&test.direct)
	bob := &test.bob
	if isMailbox {
		addComputerOfBob(bob)
	}
	cacheTestStart(bob, test.root)
	bob.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	read(&test)
	cacheTestPump(bob)
	if isMailbox {
		dmTestApplyKeys(bob, nil, {ALICE})
	}
	user, _ := ServerE2EEState_findUser(&bob.e2ee[0], ALICE)
	testing.expect_value(t, len(user.early), 3)
	// Read again, which changes nothing.
	bob.e2eeNowOverrideMS += passedMS / 2
	read(&test)
	bob.e2eeNowOverrideMS += passedMS - passedMS / 2
	State_e2eeTick(bob)
	user, _ = ServerE2EEState_findUser(&bob.e2ee[0], ALICE)
	testing.expect_value(t, len(user.early), isOver ? 0 : 3)
	remove(&test)
	hearRemoval(&test)
	expect(t, &test, isOver ? {} : MARKED)
}

@(test)
testMessagesAreNotEarlyForEver :: proc(t: ^testing.T) {
	expectOver(t, "hc444_silent", false, EARLY_MESSAGE_MAX_MS, true)
}

@(test)
testMessagesAreNotEarlyForEverWithoutTheMailbox :: proc(t: ^testing.T) {
	expectOver(t, "hc444_silent_mailbox", true, EARLY_MESSAGE_MAX_MS, true)
}

@(test)
testMessagesAreEarlyUntilTheirTimeIsOver :: proc(t: ^testing.T) {
	expectOver(t, "hc444_slow", false, EARLY_MESSAGE_MAX_MS - 1, false)
}

// The removal can come in the first frame after a pause, before State_e2eeTick has dropped what is
// over.
@(test)
testMessagesAreOverWithoutATick :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc444_no_tick")
	defer cacheTestDirectDeinit(&test.direct)
	bob := &test.bob
	cacheTestStart(bob, test.root)
	bob.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	read(&test)
	cacheTestPump(bob)
	bob.e2eeNowOverrideMS += EARLY_MESSAGE_MAX_MS
	user, _ := ServerE2EEState_findUser(&bob.e2ee[0], ALICE)
	testing.expect_value(t, len(user.early), 3)
	remove(&test)
	hearRemoval(&test)
	expect(t, &test, {})
}

// The file of a conversation with early messages stays open for no longer than they are early.
@(test)
testFilesOfEarlyMessagesAreClosed :: proc(t: ^testing.T) {
	sync: SyncTest
	syncTestInit(t, &sync, "hc444_files")
	defer syncTestDeinit(&sync)
	syncTestMessage(&sync, "read before the mailbox")
	addComputerOfBob(&sync.bob)
	syncTestSignIn(&sync)
	syncTestRun(&sync.bob, sync.server)
	// So many others are open that this one is not kept.
	for index in 0 ..= MESSAGE_SYNC_FILES_KEPT {
		State_messageCacheConversation(&sync.bob, SERVER, .Room, 1000 + index)
	}
	cacheTestPump(&sync.bob)
	conversation := syncTestConversation(&sync.bob)
	for passedMS in ([]i64{EARLY_MESSAGE_MAX_MS - 1, 1}) {
		testing.expect(t, conversation.phase != .Closed, "expected its file open")
		syncTestAdvance(&sync, passedMS)
		State_e2eeTick(&sync.bob)
		State_messageSyncTick(&sync.bob)
		cacheTestPump(&sync.bob)
	}
	testing.expect_value(t, conversation.phase, MessageSyncPhase.Closed)
}

// What this computer remembers from an earlier run has no mark for good (D41): also when the page
// is read before the file, which is when nobody knows yet that it is remembered, and whether the
// removal comes before the file or after it.
@(private = "file")
expectRemembered :: proc(t: ^testing.T, name: string, fileFirst: bool) {
	test: Test
	begin(t, &test, name)
	defer cacheTestDirectDeinit(&test.direct)
	read(&test)
	cacheTestPump(&test.bob)
	remove(&test)
	cacheTestStart(&test.bob, test.root)
	read(&test)
	expectRows(t, &test, {})
	if fileFirst {
		cacheTestPump(&test.bob)
	}
	hearRemoval(&test)
	expect(t, &test, {})
}

@(test)
testRememberedMessagesStayUnmarked :: proc(t: ^testing.T) {
	expectRemembered(t, "hc444_file_first", true)
}

@(test)
testRememberedMessagesStayUnmarkedBeforeTheFile :: proc(t: ^testing.T) {
	expectRemembered(t, "hc444_removal_before_file", false)
}

@(private = "file")
addComputerOfBob :: proc(bob: ^State) {
	account := testDeviceAccountOf(bob, DM_E2EE_TEST_BOB)
	TestDeviceAccount_add(&account, 1_500)
	State_ownListsLearn(bob, SERVER, {TestDeviceAccount_list(account, 1_500)})
	assert(State_ownHasOtherDevices(bob, SERVER), "expected another computer of bob's")
	State_e2eeSaveStore(bob, &bob.e2ee[0])
	State_waitForKeyStores(bob)
}

// The server's answer about bob's mailbox: there is nothing in it.
@(private = "file")
readMailbox :: proc(bob: ^State) {
	event := ClientTransportRuntimeEvent {
		kind = .OwnMessagesReceived,
		serverID = SERVER,
		ownMessages = {isPage = true},
	}
	State_applyRuntimeEvent(bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	State_e2eeTick(bob)
}

// Messages that only the background sync has read have no row. The mark is in the file. It is
// bob's mailbox that was not read yet: the sync itself waits for the answer about alice's keys.
@(test)
testSyncedMessagesBeforeTheAnswerAreMarked :: proc(t: ^testing.T) {
	sync: SyncTest
	syncTestInit(t, &sync, "hc444_sync")
	defer syncTestDeinit(&sync)
	test: Test
	test.direct = sync.cache
	test.account, test.phone = cacheTestDirectPhone(&test.direct)
	write(&test)
	sync.cache = test.direct
	defer sync.cache = test.direct // Whoever moved them last owns them
	for row in test.rows {
		syncTestAddRow(&sync, row)
	}
	syncTestAdd(
		sync.server,
		{.Direct, ALICE},
		{
			kind = .Edit,
			messageId = test.rows[0].id,
			senderId = ALICE,
			clientMessageId = test.rows[0].clientMessageID,
			edit = test.rows[0].edit,
		},
	)
	remove(&test)
	addComputerOfBob(&sync.bob)
	syncTestSignIn(&sync)
	syncTestRun(&sync.bob, sync.server)
	testing.expect(t, dmTestEntry(&sync.bob, ALICE, 100) == nil, "expected no row")
	counts := cacheTestStats(&sync.bob, ALICE)
	testing.expect_value(t, counts.messages, 2)
	testing.expect_value(t, counts.edits, 1)
	test.direct = sync.cache
	hearRemoval(&test)
	cacheTestPump(&test.bob)
	cacheTestStart(&test.bob, test.root)
	read(&test, stripped = true)
	cacheTestPump(&test.bob)
	expectRows(t, &test, MARKED)
}

// Another computer of bob's may have left the removal in his mailbox, so the messages stay early
// until that was read.
@(private = "file")
expectMailbox :: proc(t: ^testing.T, name: string, isRead: bool) {
	test: Test
	begin(t, &test, name)
	defer cacheTestDirectDeinit(&test.direct)
	bob := &test.bob
	addComputerOfBob(bob)
	cacheTestStart(bob, test.root)
	read(&test)
	cacheTestPump(bob)
	dmTestApplyKeys(bob, nil, {ALICE})
	if isRead {
		readMailbox(bob)
	}
	remove(&test)
	hearRemoval(&test)
	expect(t, &test, isRead ? {} : MARKED)
}

@(test)
testMessagesBeforeTheMailboxAreMarked :: proc(t: ^testing.T) {
	expectMailbox(t, "hc444_mailbox", false)
}

@(test)
testMessagesAfterTheMailboxStayUnmarked :: proc(t: ^testing.T) {
	expectMailbox(t, "hc444_mailbox_read", true)
}

// How the wait of a delete ends.
@(private = "file")
Outcome :: enum u8 {
	Answered, // Nothing was removed
	Removed,
	Silence, // For as long as a message is early
}

// What alice's phone signs a delete of row with, or bob's computer.
@(private = "file")
signDelete :: proc(
	state: ^State,
	serverKey: common.IdentityPublicKeyBytes,
	row: CacheTestRow,
) -> common.MessageDeletion {
	key, failure := State_messageSigningKey(state, SERVER)
	assert(failure == "", failure)
	isBobs := row.senderID == DM_E2EE_TEST_BOB
	signature, ok := common.signDirectMessageDelete(
		{
			serverIdentityPublicKey = serverKey,
			conversationID = isBobs ? ALICE : DM_E2EE_TEST_BOB,
			senderUserID = row.senderID,
			original = row.clientMessageID,
		},
		key,
	)
	assert(ok, "expected the delete signed")
	return {signature = signature, signer = common.MessageSigningKey_signer(key)}
}

@(private = "file")
hearDelete :: proc(test: ^Test, row: CacheTestRow, deletion: common.MessageDeletion) {
	event := ClientTransportRuntimeEvent {
		kind            = .MessageDeleted,
		serverID        = SERVER,
		editKind        = .Direct,
		senderID        = row.senderID,
		peerUserID      = row.senderID == ALICE ? DM_E2EE_TEST_BOB : ALICE,
		messageID       = row.id,
		messageDeletion = deletion,
	}
	event.messageDeletion.deletedAt = strings.clone(CACHE_TEST_TIME)
	State_applyRuntimeEvent(&test.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
expectKept :: proc(
	t: ^testing.T,
	bob: ^State,
	hidden, erased: int,
	loc := #caller_location,
) {
	counts := cacheTestStats(bob, ALICE)
	testing.expect_value(t, counts.hidden, hidden, loc = loc)
	testing.expect_value(t, counts.erased, erased, loc = loc)
}

// What the row of message 101 and the harness say.
@(private = "file")
expectDeletedText :: proc(
	t: ^testing.T,
	bob: ^State,
	expected: string,
	loc := #caller_location,
) {
	entry := dmTestEntry(bob, ALICE, 101)
	testing.expect_value(t, messageDeletedText(entry.edit), expected, loc = loc)
	fields := headlessDirectMessageFields(bob, SERVER, entry.message)
	isServers := expected == MESSAGE_REMOVED_BY_SERVER_TEXT
	testing.expect_value(t, fields.removedByServer, isServers, loc = loc)
}

// The removal is named while bob's mailbox is still unread: the row says so at once, and not when
// the mailbox was read.
@(test)
testDeletesByARemovedDeviceSaySoBeforeTheMailbox :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc444_delete_mailbox")
	defer cacheTestDirectDeinit(&test.direct)
	bob := &test.bob
	addComputerOfBob(bob)
	cacheTestStart(bob, test.root)
	read(&test)
	cacheTestPump(bob)
	hearDelete(&test, test.rows[1], signDelete(&test.alice, test.serverKey, test.rows[1]))
	dmTestApplyKeys(bob, nil, {ALICE})
	expectDeletedText(t, bob, MESSAGE_DELETED_TEXT)
	remove(&test)
	hearRemoval(&test)
	expectDeletedText(t, bob, MESSAGE_REMOVED_BY_SERVER_TEXT)
	expectKept(t, bob, hidden = 1, erased = 0)
}

// alice's phone deleted a message that bob's computer has. Until it is known whether the phone was
// removed, that is the server's word, which erases nothing. elsewhere: another server names the
// removal, and this one has not answered yet.
@(private = "file")
expectDelete :: proc(
	t: ^testing.T,
	name: string,
	outcome: Outcome,
	inPage: bool,
	elsewhere := false,
) {
	test: Test
	begin(t, &test, name)
	defer cacheTestDirectDeinit(&test.direct)
	bob := &test.bob
	read(&test)
	cacheTestPump(bob)
	cacheTestStart(bob, test.root)
	bob.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	read(&test)
	cacheTestPump(bob)
	deletion := signDelete(&test.alice, test.serverKey, test.rows[1])
	if inPage {
		row := test.rows[1]
		row.deleted, row.deletion = true, deletion.signature
		testNoteSigner(row.clientMessageID, deletion.signer, isDelete = true)
		cacheTestDirectPage(&test.direct, {test.rows[0], row})
	} else {
		hearDelete(&test, test.rows[1], deletion)
	}
	status := &dmTestEntry(bob, ALICE, 101).edit.deleteStatus
	testing.expect_value(t, status^, MessageDeleteStatus.Server)
	expectDeletedText(t, bob, MESSAGE_DELETED_TEXT)
	expectKept(t, bob, hidden = 1, erased = 0)
	switch outcome {
	case .Answered:
		dmTestApplyKeys(bob, nil, {ALICE})
	case .Removed:
		remove(&test)
		if elsewhere {
			hearElsewhere(&test)
			State_e2eeTick(bob)
		} else {
			hearRemoval(&test)
			dmTestApplyKeys(bob, nil, {ALICE})
		}
	case .Silence:
		bob.e2eeNowOverrideMS += EARLY_MESSAGE_MAX_MS - 1
		State_e2eeTick(bob)
		testing.expect_value(t, status^, MessageDeleteStatus.Server)
		expectDeletedText(t, bob, MESSAGE_DELETED_TEXT)
		bob.e2eeNowOverrideMS += 1
		State_e2eeTick(bob)
	}
	isAuthors := outcome != .Removed
	testing.expect_value(t, status^, isAuthors ? MessageDeleteStatus.Author : .Server)
	expectDeletedText(t, bob, isAuthors ? MESSAGE_DELETED_TEXT : MESSAGE_REMOVED_BY_SERVER_TEXT)
	expectKept(t, bob, hidden = isAuthors ? 0 : 1, erased = isAuthors ? 1 : 0)
}

@(test)
testDeletesWaitForTheAnswer :: proc(t: ^testing.T) {
	expectDelete(t, "hc444_delete_answered", .Answered, false)
}

@(test)
testDeletesByARemovedDeviceEraseNothing :: proc(t: ^testing.T) {
	expectDelete(t, "hc444_delete_removed", .Removed, false)
}

@(test)
testDeletesByADeviceRemovedElsewhereEraseNothing :: proc(t: ^testing.T) {
	expectDelete(t, "hc444_delete_elsewhere", .Removed, false, elsewhere = true)
}

@(test)
testDeletesInAPageByARemovedDeviceEraseNothing :: proc(t: ^testing.T) {
	expectDelete(t, "hc444_delete_page", .Removed, true)
}

@(test)
testDeletesDoNotWaitForEver :: proc(t: ^testing.T) {
	expectDelete(t, "hc444_delete_silence", .Silence, false)
}

// The same when only the background sync hears of the delete.
@(private = "file")
expectSyncedDelete :: proc(t: ^testing.T, name: string, outcome: Outcome) {
	sync: SyncTest
	syncTestInit(t, &sync, name)
	defer syncTestDeinit(&sync)
	account, phone := cacheTestDirectPhone(&sync.cache)
	bob := &sync.bob
	syncTestMessage(&sync, "deleted")
	addComputerOfBob(bob)
	syncTestSignIn(&sync)
	syncTestRun(bob, sync.server)
	syncTestSignIn(&sync) // With an unread mailbox again
	deletion := signDelete(&sync.alice, sync.serverKey, sync.rows[0])
	syncTestDelete(&sync, sync.rows[0], deletion.signature, deletion.signer)
	syncTestRun(bob, sync.server)
	expectKept(t, bob, hidden = 1, erased = 0)
	switch outcome {
	case .Answered:
		readMailbox(bob)
	case .Removed:
		TestDeviceAccount_remove(&account, phone, REMOVED_AT)
		removal := TestDeviceAccount_list(account, REMOVED_AT)
		testApplyDeviceLists(bob, SERVER, ALICE, removal)
	case .Silence:
		syncTestAdvance(&sync, EARLY_MESSAGE_MAX_MS)
		State_e2eeTick(bob)
	}
	syncTestRun(bob, sync.server)
	isAuthors := outcome != .Removed
	expectKept(t, bob, hidden = isAuthors ? 0 : 1, erased = isAuthors ? 1 : 0)
	testing.expect_value(t, len(syncTestConversation(bob).open), 0)
}

@(test)
testSyncedDeletesByARemovedDeviceEraseNothing :: proc(t: ^testing.T) {
	expectSyncedDelete(t, "hc444_sync_delete_removed", .Removed)
}

@(test)
testSyncedDeletesWaitForTheAnswer :: proc(t: ^testing.T) {
	expectSyncedDelete(t, "hc444_sync_delete_answered", .Answered)
}

// A notice about a message that is not loaded is judged once. While the answer is due it only hides
// the message in the file, and afterwards it erases it.
@(test)
testDeletesOfMessagesThatAreNotLoaded :: proc(t: ^testing.T) {
	test: Test
	begin(t, &test, "hc444_delete_unloaded")
	defer cacheTestDirectDeinit(&test.direct)
	bob := &test.bob
	read(&test)
	cacheTestPump(bob)
	cacheTestStart(bob, test.root)
	hearDelete(&test, test.rows[1], signDelete(&test.alice, test.serverKey, test.rows[1]))
	testing.expect(t, dmTestEntry(bob, ALICE, 101) == nil, "expected no row")
	expectKept(t, bob, hidden = 1, erased = 0)
	dmTestApplyKeys(bob, nil, {ALICE})
	hearDelete(&test, test.rows[0], signDelete(&test.alice, test.serverKey, test.rows[0]))
	expectKept(t, bob, hidden = 1, erased = 1)
}

@(test)
testSyncedDeletesDoNotWaitForEver :: proc(t: ^testing.T) {
	expectSyncedDelete(t, "hc444_sync_delete_silence", .Silence)
}

// This computer is not removed: what it deletes itself is erased at once.
@(test)
testOwnDeletesDoNotWait :: proc(t: ^testing.T) {
	test: Test
	cacheTestDirectInit(t, &test.direct, "hc444_own_delete")
	defer cacheTestDirectDeinit(&test.direct)
	row := cacheTestDirectSend(&test.direct, "by bob", fromBob = true)^
	addComputerOfBob(&test.bob)
	cacheTestDirectPage(&test.direct, {row})
	cacheTestPump(&test.bob)
	hearDelete(&test, row, signDelete(&test.bob, test.serverKey, row))
	status := dmTestEntry(&test.bob, ALICE, row.id).edit.deleteStatus
	testing.expect_value(t, status, MessageDeleteStatus.Author)
	expectKept(t, &test.bob, hidden = 0, erased = 1)
}

// alice's pin is from a key backup. What her phone signed after that was made says that this
// computer knows as much of her devices as any, but not before it is known that the phone was not
// removed.
@(private = "file")
expectConfirmed :: proc(t: ^testing.T, name: string, outcome: Outcome) {
	test: Test
	begin(t, &test, name)
	defer cacheTestDirectDeinit(&test.direct)
	bob := &test.bob
	cacheTestStart(bob, test.root)
	bob.e2eeNowOverrideMS = E2EE_RETRY_TEST_START_MS
	pin, _ := KeyStore_pin(&bob.e2ee[0].store, ALICE)
	BACKUP_MADE_AT :: REMOVED_AT - 30 * 24 * 60 * 60
	pin.restoredFrom = BACKUP_MADE_AT
	read(&test)
	cacheTestPump(bob)
	testing.expect_value(t, pin.restoredFrom, BACKUP_MADE_AT)
	switch outcome {
	case .Answered:
		dmTestApplyKeys(bob, nil, {ALICE})
	case .Removed:
		remove(&test)
		hearRemoval(&test)
		dmTestApplyKeys(bob, nil, {ALICE})
	case .Silence:
		bob.e2eeNowOverrideMS += EARLY_MESSAGE_MAX_MS
		State_e2eeTick(bob)
	}
	pin, _ = KeyStore_pin(&bob.e2ee[0].store, ALICE)
	testing.expect_value(t, pin.restoredFrom, outcome == .Removed ? BACKUP_MADE_AT : 0)
	// Without anything due a message says it at once.
	if outcome == .Answered {
		pin.restoredFrom = BACKUP_MADE_AT
		cacheTestDirectSend(&test.direct, "one more").timestamp = BEFORE_REMOVAL
		cacheTestDirectPage(&test.direct, test.rows[:])
		testing.expect_value(t, pin.restoredFrom, 0)
	}
}

@(test)
testEarlyMessagesConfirmAContactWithTheAnswer :: proc(t: ^testing.T) {
	expectConfirmed(t, "hc444_confirm_answered", .Answered)
}

@(test)
testEarlyMessagesByARemovedDeviceConfirmNobody :: proc(t: ^testing.T) {
	expectConfirmed(t, "hc444_confirm_removed", .Removed)
}

@(test)
testEarlyMessagesConfirmAContactAfterAWhile :: proc(t: ^testing.T) {
	expectConfirmed(t, "hc444_confirm_silence", .Silence)
}

// An encrypted room, which carol reads: a message by alice's laptop, and its edit.
@(private = "file")
expectRoom :: proc(t: ^testing.T, name: string, removalFirst: bool) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	root := configTestCreateTempDir(name)
	defer configTestRemovePathIfExists(root)
	carol := &net.computers[.Carol]
	chain := roomNetChain(.Laptop)
	message := roomNetSeal(&net, chain, 0, "by the laptop")
	id := message.request.clientMessageID
	edit := roomNetSeal(&net, chain, 1, "edited there", replaces = id)
	envelope := roomNetEnvelope(&net, chain, {.Carol})
	start :: proc(net: ^RoomNet, root: string) {
		carol := &net.computers[.Carol]
		cacheTestStart(carol, root)
		roomChainTestListRoom(carol, len(net.log))
		roomChainTestDeliverLog(carol, 0, len(net.log), ..net.log[:])
	}
	expectDevice :: proc(t: ^testing.T, carol: ^State, device: MessageDeviceView) {
		entry := roomChainTestEntry(carol, 500)
		testing.expect_value(t, entry.content, "by the laptop")
		testing.expect_value(t, entry.security.device, device)
		testing.expect_value(t, entry.edit.shownContent, "edited there")
		testing.expect_value(t, entry.edit.shownDevice, device)
	}
	hear :: proc(carol: ^State, message, edit: RoomChainTestSent) {
		roomChainTestDeliverMessage(carol, message, 500)
		roomChainTestDeliverEdit(carol, edit, 1, messageID = 500)
		cacheTestPump(carol)
	}

	start(&net, root)
	start(&net, root) // Now her profile has the pins, whose keys are asked for at a sign-in
	roomNetRemoveLaptop(&net)
	if removalFirst {
		roomNetLearn(&net, .Carol)
	}
	roomNetPost(&net, envelope, .Carol)
	hear(carol, message, edit)
	if !removalFirst {
		expectDevice(t, carol, {})
		roomNetLearn(&net, .Carol)
	}
	marked := MessageDeviceView{.Removed, .Afterwards, ROOM_NET_REMOVED_AT}
	expectDevice(t, carol, marked)
	cacheTestPump(carol)
	start(&net, root)
	hear(carol, message, edit)
	expectDevice(t, carol, marked)
}

@(test)
testRoomMessagesAfterARemovalAreMarked :: proc(t: ^testing.T) {
	expectRoom(t, "hc444_room_removal_first", true)
}

@(test)
testRoomMessagesBeforeTheAnswerAreMarked :: proc(t: ^testing.T) {
	expectRoom(t, "hc444_room", false)
}
