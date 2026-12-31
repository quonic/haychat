package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// Messages in unencrypted rooms, reports and the pure parts of message_devices.odin (#86 MD3): one
// whole client reads what an account with several devices wrote, and the test signs for the
// devices. Direct messages are in message_devices_test.odin.

@(private = "file")
SERVER :: DM_E2EE_TEST_SERVER
@(private = "file")
ALICE :: DM_E2EE_TEST_ALICE
@(private = "file")
BOB :: DM_E2EE_TEST_BOB
@(private = "file")
ROOM :: common.GENERAL_ROOM_ID
@(private = "file")
REMOVED_AT :: 1_700_000_000 // 2023-11-14
@(private = "file")
BEFORE_REMOVAL :: "2023-11-13 00:00:00+00"
@(private = "file")
AFTER_REMOVAL :: "2023-11-15 00:00:00+00"

// Alice's desktop has the account key, her laptop a key of its own. Bob reads, and knows both.
@(private = "file")
RoomNet :: struct {
	serverKey: common.IdentityPublicKeyBytes,
	account:   TestDeviceAccount,
	laptop:    TestDevice,
	both:      []u8,
	bob:       State,
}

@(private = "file")
roomNetBegin :: proc(t: ^testing.T, net: ^RoomNet) {
	dmTestBegin(t)
	serverPrivate, serverKey, _ := common.generateIdentityKeyPair()
	_ = serverPrivate
	net.serverKey = serverKey
	net.bob = dmTestState(serverKey, BOB)
	net.account = testDeviceAccount(ALICE)
	net.laptop = TestDeviceAccount_add(&net.account, 1_500)
	net.both = TestDeviceAccount_list(net.account, 1_500)
	keys := testBundleOf(net.account, net.account.first, serverKey, 1_600, net.both)
	roomNetKeys(net, {keys}, net.both)
}

@(private = "file")
roomNetEnd :: proc(net: ^RoomNet) {
	State_deinit(&net.bob)
	free_all(context.temp_allocator)
}

// The server's answer to bob about Alice's account.
@(private = "file")
roomNetKeys :: proc(net: ^RoomNet, bundles: []common.UserKeyBundle, lists: ..[]u8) {
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = SERVER,
	}
	append(&event.userKeys, ..bundles)
	for list in lists {
		copied := make([]u8, len(list))
		copy(copied, list)
		append(&event.userDeviceLists, common.UserDeviceList{ALICE, copied})
	}
	State_applyRuntimeEvent(&net.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	roomChainTestEndFrame(&net.bob)
}

// What one of Alice's devices signs with, naming lists.
@(private = "file")
signingKey :: proc(
	net: ^RoomNet,
	device: TestDevice,
	lists: common.DeviceListNames,
) -> common.MessageSigningKey {
	return {
		privateKey = device.privateKey,
		accountKey = TestDeviceAccount_key(net.account),
		lists = lists,
	}
}

@(private = "file")
Said :: struct {
	id:        int,
	text:      string,
	message:   common.ClientMessageID,
	signature: common.SignatureBytes,
	signer:    common.MessageSigner,
}

// text as key signs it for #general: a device's key, or the account key as before protocol 54.
@(private = "file")
said :: proc(net: ^RoomNet, id: int, text: string, key: common.SigningKey) -> Said {
	message := Said {
		id      = id,
		text    = text,
		message = testMessageClientID(id, 2),
	}
	ok: bool
	message.signature, ok = common.signPlaintextRoomMessage(
		{net.serverKey, ROOM, ALICE, message.message},
		text,
		key,
	)
	assert(ok, "expected the message signed")
	if device, isDevice := key.(common.MessageSigningKey); isDevice {
		message.signer = common.MessageSigningKey_signer(device)
	}
	return message
}

// To bob as it is sent, or in a page when timestamp is set.
@(private = "file")
hear :: proc(net: ^RoomNet, message: Said, timestamp := "") {
	event := ClientTransportRuntimeEvent {
		serverID = SERVER,
		roomID   = ROOM,
	}
	if len(timestamp) == 0 {
		event.kind = .RoomChatReceived
		event.senderID = ALICE
		event.senderNickname = strings.clone("alice")
		event.messageID = message.id
		event.timestamp = strings.clone("t")
		event.message = strings.clone(message.text)
		event.clientMessageID = message.message
		event.signature = message.signature
		event.signer = message.signer
	} else {
		event.kind = .RoomHistoryReceived
		append(
			&event.messages,
			common.StoredChatMessage {
				id = message.id,
				roomId = ROOM,
				senderId = ALICE,
				senderNickname = strings.clone("alice"),
				timestamp = strings.clone(timestamp),
				content = strings.clone(message.text),
				clientMessageId = message.message,
				signature = message.signature,
				signer = message.signer,
			},
		)
	}
	State_applyRuntimeEvent(&net.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
heard :: proc(net: ^RoomNet, id: int) -> ^RoomMessageEntry {
	entry := State_roomMessageEntry(&net.bob, SERVER, ROOM, id)
	assert(entry != nil, fmt.tprintf("expected message %d", id))
	return entry
}

@(private = "file")
expectShown :: proc(
	what: string,
	net: ^RoomNet,
	message: Said,
	device := MessageDeviceView{},
	loc := #caller_location,
) {
	entry := heard(net, message.id)
	assert(
		entry.security.protection == .Plain &&
		entry.security.device == device &&
		entry.content == message.text,
		fmt.tprintf("%s: expected %q with %v, got %v", what, message.text, device, entry.security),
		loc,
	)
}

@(private = "file")
expectHidden :: proc(
	what: string,
	net: ^RoomNet,
	id: int,
	security: RoomMessageSecurity,
	loc := #caller_location,
) {
	entry := heard(net, id)
	text, placeholder, _ := roomMessageDisplay(&net.bob, SERVER, entry^)
	assert(
		entry.security == security && (len(text) == 0 || placeholder),
		fmt.tprintf("%s: expected %v, got %q, %v", what, security, text, entry.security),
		loc,
	)
	if security.protection == .Hidden {
		assert(entry.content == "", fmt.tprintf("%s: expected its text gone", what), loc)
	}
}

// The transcript's line of message id, or nil.
@(private = "file")
rowOf :: proc(net: ^RoomNet, id: int) -> ^TranscriptLine {
	net.bob.selected_server_id = SERVER
	net.bob.selected_channel_id = ROOM
	view := buildRoomView(&net.bob)
	for &line in view.lines {
		if line.messageID == id {
			return &line
		}
	}
	return nil
}

@(private = "file")
UNKNOWN_DEVICE :: RoomMessageSecurity {
	protection = .Pending,
	wait = .Device,
	device = {state = .Waiting},
}
@(private = "file")
NO_SUCH_DEVICE :: RoomMessageSecurity {
	protection = .Hidden,
	failure = .Device,
}

@(test)
testRoomMessagesByEveryKindOfDevice :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	both := testListNames(net.both)
	desktop, laptop := net.account.first, net.laptop

	byLaptop := said(&net, 10, "by the laptop", signingKey(&net, laptop, both))
	hear(&net, byLaptop)
	expectShown("an active device", &net, byLaptop)
	byDesktop := said(&net, 11, "by the desktop", signingKey(&net, desktop, both))
	hear(&net, byDesktop)
	expectShown("the account key as a device", &net, byDesktop)
	older := said(&net, 12, "from before", desktop.privateKey)
	hear(&net, older, BEFORE_REMOVAL)
	expectShown("the account key as before protocol 54", &net, older)
	assert(len(dmTestFetches) == 0, "expected nothing asked for")

	// What nobody can explain is refused at once: no list named, a tag that is another device's.
	noList := said(&net, 13, "no list", signingKey(&net, laptop, both))
	noList.signer = signerOf(laptop, {})
	hear(&net, noList)
	expectHidden("a device without a list", &net, 13, NO_SUCH_DEVICE)
	forged := said(&net, 14, "another's name", signingKey(&net, testDevice(), both))
	forged.signer = byLaptop.signer
	hear(&net, forged)
	expectHidden(
		"another device's name",
		&net,
		14,
		{protection = .Hidden, failure = .BadSignature},
	)
	swapped := byLaptop
	swapped.id, swapped.message = 15, testMessageClientID(15, 2)
	hear(&net, swapped)
	expectHidden(
		"another message's signature",
		&net,
		15,
		{protection = .Hidden, failure = .BadSignature},
	)
	assert(len(dmTestFetches) == 0, "expected no question about any of them")

	// A list that bob lacks: the signature fits, so the message waits, and is there with the list.
	phone := TestDeviceAccount_add(&net.account, 1_700)
	three := TestDeviceAccount_list(net.account, 1_700)
	waiting := said(&net, 20, "names the new list", signingKey(&net, laptop, testListNames(three)))
	hear(&net, waiting)
	expectHidden("a list that is not here", &net, 20, UNKNOWN_DEVICE)
	line := rowOf(&net, 20)
	assert(line != nil && line.placeholder && line.deviceNote == "", "expected a row that waits")

	// And a device that only that list has: asked for, hidden when the server cannot explain it.
	byPhone := said(&net, 21, "by the phone", signingKey(&net, phone, testListNames(three)))
	hear(&net, byPhone)
	expectHidden("an unknown device", &net, 21, UNKNOWN_DEVICE)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == ALICE,
		fmt.tprintf("expected Alice's keys asked for once, got %v", dmTestFetches),
	)
	roomNetKeys(
		&net,
		{testBundleOf(net.account, desktop, net.serverKey, 1_600, net.both)},
		net.both,
	)
	expectHidden("a device that the server cannot explain", &net, 21, NO_SUCH_DEVICE)
	assert(rowOf(&net, 21) == nil, "expected no row for it")
	expectHidden("a list that the server does not send", &net, 20, UNKNOWN_DEVICE)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, three)
	roomChainTestEndFrame(&net.bob)
	expectShown("with the list", &net, waiting)

	// Hidden, its text is gone here. It comes back with the next page.
	expectHidden("without its text", &net, 21, NO_SUCH_DEVICE)
}

// Removed devices: read before the removal stays as it is, and what cannot be from before is
// marked, on the row, in the edit history, in the harness's output. The rest is in
// message_devices_unkept_test.odin.
@(test)
testRoomMessagesByRemovedDevices :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	laptopKey := signingKey(&net, net.laptop, testListNames(net.both))
	before := said(&net, 30, "before the removal", laptopKey)
	hear(&net, before)
	TestDeviceAccount_remove(&net.account, net.laptop, REMOVED_AT)
	removal := TestDeviceAccount_list(net.account, REMOVED_AT)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, removal)
	expectShown("read before the removal", &net, before)
	hear(&net, before, BEFORE_REMOVAL)
	expectShown("the same in a page", &net, before)

	marked := MessageDeviceView{.Removed, .Afterwards, REMOVED_AT}
	live := said(&net, 31, "live, after it", laptopKey)
	hear(&net, live)
	expectShown("live", &net, live, marked)
	late := said(&net, 32, "from afterwards, as the server says", laptopKey)
	hear(&net, late, AFTER_REMOVAL)
	expectShown("in a page", &net, late, marked)
	note := fmt.tprintf(
		"⚠ From a device that %s removed on 2023-11-14. It arrived afterwards.",
		"alice",
	)
	assert(
		rowOf(&net, 32).deviceNote == note && rowOf(&net, 30).deviceNote == "",
		fmt.tprintf("expected %q under one row, got %q", note, rowOf(&net, 32).deviceNote),
	)
	fields := headlessRoomMessageFields(&net.bob, SERVER, heard(&net, 32).message)
	assert(
		fields.device == "removed" && fields.content == late.text,
		fmt.tprintf("expected the device in the harness's line, got %q", fields.device),
	)
	fields = headlessRoomMessageFields(&net.bob, SERVER, heard(&net, 30).message)
	assert(fields.device == "", "expected nothing about the unmarked one")
}

// Read before the server answered after a sign-in: the removal that it knew of marks the rows as if
// it had been heard of first (early_messages.odin).
@(test)
testRoomMessagesReadBeforeTheAnswer :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	laptopKey := signingKey(&net, net.laptop, testListNames(net.both))
	desktopKey := signingKey(&net, net.account.first, testListNames(net.both))
	testApplyConnectedAs(&net.bob, SERVER, BOB, false)
	early := said(&net, 35, "read too early", laptopKey)
	// Her pin is from a key backup, and is not confirmed by a device that was removed.
	pin, _ := KeyStore_pin(&net.bob.e2ee[0].store, ALICE)
	pin.restoredFrom = 1
	hear(&net, early, BEFORE_REMOVAL)
	testing.expect_value(t, pin.restoredFrom, 1)
	edited := said(&net, 36, "by the desktop", desktopKey)
	hear(&net, edited, BEFORE_REMOVAL)
	hearEdit(&net, 36, 1, "edited on the laptop", laptopKey)
	expectShown("before the answer", &net, early)
	TestDeviceAccount_remove(&net.account, net.laptop, REMOVED_AT)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, TestDeviceAccount_list(net.account, REMOVED_AT))
	expectShown("with the answer", &net, early, {.Removed, .Before, REMOVED_AT})
	expectShown("another device's", &net, edited)
	assert(
		rowOf(&net, 35).deviceNote != "" && rowOf(&net, 36).deviceNote != "",
		"expected the warning under the message and under the edit",
	)
	// The desktop's message was early too, and confirms it now.
	dmTestApplyKeys(&net.bob, nil, {ALICE})
	pin, _ = KeyStore_pin(&net.bob.e2ee[0].store, ALICE)
	testing.expect_value(t, pin.restoredFrom, 0)
}

// An edit that is shown and settled stays so when the list of edits brings it again while another
// answer is due: only what is new in the list is early. The same IDs with another text are new.
@(test)
testRoomEditsStaySettledInTheList :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	both := testListNames(net.both)
	laptopKey := signingKey(&net, net.laptop, both)
	EDITED :: "edited on the laptop"
	hearList :: proc(net: ^RoomNet, edits: ..common.MessageEdit) {
		event := ClientTransportRuntimeEvent {
			kind      = .MessageEditsReceived,
			serverID  = SERVER,
			editKind  = .Room,
			roomID    = ROOM,
			messageID = 34,
		}
		append(&event.messageEdits, ..edits)
		State_applyRuntimeEvent(&net.bob, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	testApplyConnectedAs(&net.bob, SERVER, BOB, false)
	desktopKey := signingKey(&net, net.account.first, both)
	hear(&net, said(&net, 34, "by the desktop", desktopKey), BEFORE_REMOVAL)
	hearEdit(&net, 34, 2, EDITED, laptopKey)
	dmTestApplyKeys(&net.bob, nil, {ALICE})

	testApplyConnectedAs(&net.bob, SERVER, BOB, false)
	first := signedEdit(&net, 34, 1, "the first edit", laptopKey)
	hearList(&net, first, signedEdit(&net, 34, 2, EDITED, laptopKey))
	TestDeviceAccount_remove(&net.account, net.laptop, REMOVED_AT)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, TestDeviceAccount_list(net.account, REMOVED_AT))
	view := heard(&net, 34).edit
	testing.expect_value(t, view.shownDevice, MessageDeviceView{})
	testing.expect_value(t, view.editDevices[0].state, MessageDeviceState.Removed)
	testing.expect_value(t, view.editDevices[1], MessageDeviceView{})
	testing.expect_value(t, rowOf(&net, 34).deviceNote, "")

	hearList(&net, signedEdit(&net, 34, 2, "another text", laptopKey))
	view = heard(&net, 34).edit
	testing.expect_value(t, view.editStatuses[0], MessageEditStatus.Verified)
	testing.expect_value(t, view.editDevices[0].state, MessageDeviceState.Removed)
	testing.expect_value(t, view.shownContent, EDITED)
}

// A delete before the answer reads as the author's, and as the server's word once the answer names
// the removal. The harness says the same.
@(test)
testRoomDeletesBeforeTheAnswer :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	both := testListNames(net.both)
	expectText :: proc(t: ^testing.T, net: ^RoomNet, id: int, expected: string) {
		text, _, _ := roomMessageDisplay(&net.bob, SERVER, heard(net, id)^)
		testing.expect_value(t, text, expected)
		fields := headlessRoomMessageFields(&net.bob, SERVER, heard(net, id).message)
		testing.expect_value(
			t,
			fields.removedByServer,
			expected == MESSAGE_REMOVED_BY_SERVER_TEXT,
		)
	}
	for isRemoved, index in ([]bool{false, true}) {
		id := 40 + index
		testApplyConnectedAs(&net.bob, SERVER, BOB, false)
		desktopKey := signingKey(&net, net.account.first, both)
		hear(&net, said(&net, id, "by the desktop", desktopKey))
		hearDelete(&net, id, signingKey(&net, net.laptop, both))
		expectText(t, &net, id, MESSAGE_DELETED_TEXT)
		testing.expect_value(t, heard(&net, id).edit.deleteStatus, MessageDeleteStatus.Server)
		if isRemoved {
			TestDeviceAccount_remove(&net.account, net.laptop, REMOVED_AT)
			removal := TestDeviceAccount_list(net.account, REMOVED_AT)
			testApplyDeviceLists(&net.bob, SERVER, ALICE, removal)
		}
		dmTestApplyKeys(&net.bob, nil, {ALICE})
		expectText(
			t,
			&net,
			id,
			isRemoved ? MESSAGE_REMOVED_BY_SERVER_TEXT : MESSAGE_DELETED_TEXT,
		)
	}
}

// A live message arrived afterwards in both orders, whatever date the server gives it. So did one
// by the account key of an account that is locked by now: in a page that one would have no mark.
@(private = "file")
expectLiveInEitherOrder :: proc(t: ^testing.T, isLocked: bool) {
	hearLive :: proc(net: ^RoomNet, message: Said) {
		event := ClientTransportRuntimeEvent {
			kind            = .RoomChatReceived,
			serverID        = SERVER,
			roomID          = ROOM,
			senderID        = ALICE,
			senderNickname  = strings.clone("alice"),
			messageID       = message.id,
			timestamp       = strings.clone(BEFORE_REMOVAL),
			message         = strings.clone(message.text),
			clientMessageID = message.message,
			signature       = message.signature,
			signer          = message.signer,
		}
		State_applyRuntimeEvent(&net.bob, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	testApplyConnectedAs(&net.bob, SERVER, BOB, false)
	device := isLocked ? net.account.first : net.laptop
	key := signingKey(&net, device, testListNames(net.both))
	early := said(&net, 37, "before the answer", key)
	hearLive(&net, early)
	hear(&net, said(&net, 38, "by the desktop", net.account.first.privateKey), BEFORE_REMOVAL)
	hearEdit(&net, 38, 1, "edited before the answer", key)
	TestDeviceAccount_remove(&net.account, device, REMOVED_AT)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, TestDeviceAccount_list(net.account, REMOVED_AT))
	late := said(&net, 39, "after the answer", key)
	hearLive(&net, late)
	marked := MessageDeviceView{.Removed, .Afterwards, REMOVED_AT}
	expectShown("the answer first", &net, late, marked)
	expectShown("the message first", &net, early, marked)
	testing.expect_value(t, heard(&net, 38).edit.shownDevice, marked)
	testing.expect_value(t, rowOf(&net, 37).deviceNote, rowOf(&net, 39).deviceNote)
}

@(test)
testRoomLiveMessagesInEitherOrder :: proc(t: ^testing.T) {
	expectLiveInEitherOrder(t, false)
}

@(test)
testRoomLiveMessagesByALockedAccountKeyInEitherOrder :: proc(t: ^testing.T) {
	expectLiveInEitherOrder(t, true)
}

// A locked account: what the account key signed is from before, said in the message's menu and
// nowhere else, unless the server's own date says otherwise.
@(test)
testRoomMessagesByALockedAccountKey :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	desktop := net.account.first
	TestDeviceAccount_remove(&net.account, desktop, REMOVED_AT)
	locked := TestDeviceAccount_list(net.account, REMOVED_AT)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, locked)
	quiet := MessageDeviceView{.AccountKeyRemoved, .Unknown, REMOVED_AT}
	marked := MessageDeviceView{.Removed, .Afterwards, REMOVED_AT}
	keys := [2]common.SigningKey {
		desktop.privateKey,
		signingKey(&net, desktop, testListNames(net.both)),
	}
	for key, index in keys {
		old := said(&net, 40 + index, "from before", key)
		hear(&net, old, BEFORE_REMOVAL)
		expectShown("dated before", &net, old, quiet)
		late := said(&net, 42 + index, "from afterwards", key)
		hear(&net, late, AFTER_REMOVAL)
		expectShown("dated afterwards", &net, late, marked)
		live := said(&net, 44 + index, "now", key)
		hear(&net, live)
		expectShown("live", &net, live, marked)
	}
	assert(rowOf(&net, 40).deviceNote == "", "expected no warning on a row from before")
	fields := headlessRoomMessageFields(&net.bob, SERVER, heard(&net, 40).message)
	assert(fields.device == "account_key_removed", fields.device)

	State_openContextMenu(&net.bob, MessageMenuTarget{SERVER, .Room, ROOM, 40}, {10, 10})
	menu := buildContextMenu(&net.bob, {})
	last := menu.entries[len(menu.entries) - 1]
	assert(
		last.action == .MessageSigner &&
		!last.enabled &&
		last.label == "Signed with the account key that alice used before 2023-11-14.",
		fmt.tprintf("expected the quiet line in the menu, got %v", last),
	)
	State_openContextMenu(&net.bob, MessageMenuTarget{SERVER, .Room, ROOM, 42}, {10, 10})
	for entry in buildContextMenu(&net.bob, {}).entries {
		assert(entry.action != .MessageSigner, "expected nothing twice for a marked row")
	}
}

// Any device of the author edits and deletes the author's messages. The row says it of the version
// it shows, and of the message itself.
@(test)
testRoomEditsAndDeletesByDevices :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	both := testListNames(net.both)
	desktopKey := signingKey(&net, net.account.first, both)
	laptopKey := signingKey(&net, net.laptop, both)
	for id in 50 ..= 53 {
		hear(&net, said(&net, id, fmt.tprintf("message %d", id), desktopKey))
	}
	hearEdit(&net, 50, 1, "edited on the laptop", laptopKey)
	view := heard(&net, 50).edit
	assert(
		view.status == .Verified && view.shownContent == "edited on the laptop",
		fmt.tprintf("expected the laptop's edit, got %v", view),
	)
	hearDelete(&net, 51, laptopKey)
	assert(
		heard(&net, 51).edit.deleteStatus == .Author,
		"expected the laptop's delete to count as the author's",
	)

	// An edit that names a list which is not here waits, a delete does not: it hides the message at
	// once and counts as the author's as soon as the list is here.
	TestDeviceAccount_add(&net.account, 1_700)
	three := TestDeviceAccount_list(net.account, 1_700)
	ahead := signingKey(&net, net.laptop, testListNames(three))
	hearEdit(&net, 50, 2, "with the new list", ahead)
	hearDelete(&net, 52, ahead)
	view = heard(&net, 50).edit
	text, _, _ := roomMessageDisplay(&net.bob, SERVER, heard(&net, 52)^)
	assert(
		view.status == .Pending &&
		view.shownContent == "edited on the laptop" &&
		text == MESSAGE_REMOVED_BY_SERVER_TEXT,
		fmt.tprintf("expected the edit to wait and the message gone, got %v, %q", view, text),
	)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, three)
	dmTestApplyKeys(&net.bob, nil, {ALICE})
	text, _, _ = roomMessageDisplay(&net.bob, SERVER, heard(&net, 52)^)
	assert(
		heard(&net, 50).edit.shownContent == "with the new list" && text == MESSAGE_DELETED_TEXT,
		fmt.tprintf("expected both the author's, got %v, %q", heard(&net, 50).edit, text),
	)

	// Nobody's device: the edit fails and the last good version stays.
	stranger := signedEdit(&net, 50, 3, "by nobody", laptopKey)
	stranger.signer = signerOf(testDevice(), {})
	hearSignedEdit(&net, 50, stranger)
	view = heard(&net, 50).edit
	assert(
		view.status == .Failed &&
		view.failure == .Device &&
		view.shownContent == "with the new list",
		fmt.tprintf("expected the edit refused, got %v", view),
	)

	// The laptop is removed. Its edit is shown with the warning, its delete is the server's word.
	TestDeviceAccount_remove(&net.account, net.laptop, REMOVED_AT)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, TestDeviceAccount_list(net.account, REMOVED_AT))
	assert(rowOf(&net, 50).deviceNote == "", "expected the edit read before it unmarked")
	hearEdit(&net, 50, 4, "after the removal", ahead)
	hearDelete(&net, 53, ahead)
	row := rowOf(&net, 50)
	assert(
		row.content == "after the removal" && strings.contains(row.deviceNote, "2023-11-14"),
		fmt.tprintf("expected the edit marked, got %v", row),
	)
	text, _, _ = roomMessageDisplay(&net.bob, SERVER, heard(&net, 53)^)
	assert(text == MESSAGE_REMOVED_BY_SERVER_TEXT, text)

	// The history says it of the versions that it is true of.
	State_openEditHistory(&net.bob, SERVER, .Room, ROOM, 50, {}, pinned = true)
	event := ClientTransportRuntimeEvent {
		kind      = .MessageEditsReceived,
		serverID  = SERVER,
		editKind  = .Room,
		roomID    = ROOM,
		messageID = 50,
	}
	append(&event.messageEdits, signedEdit(&net, 50, 1, "edited on the desktop", desktopKey))
	append(&event.messageEdits, signedEdit(&net, 50, 3, "by nobody", laptopKey))
	event.messageEdits[1].signer = signerOf(testDevice(), {})
	append(&event.messageEdits, signedEdit(&net, 50, 4, "after the removal", ahead))
	State_applyRuntimeEvent(&net.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	history := buildEditHistoryView(&net.bob, net.bob.editHistory)
	details: [4]string
	for item, index in history.rows {
		details[index] = item.detail
	}
	assert(
		len(history.rows) == 4 &&
		details[0] == "" &&
		details[1] == "" &&
		details[2] == messageEditFailureText(.Device) &&
		strings.has_prefix(details[3], "⚠ From a device that "),
		fmt.tprintf("expected the devices in the history, got %v", details),
	)
}

// What a device sends goes out in its own name. One that is on no list which this computer knows
// sends nothing: nobody could check it.
@(test)
testRoomMessagesGoOutInTheDevicesName :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	laptop := dmTestState(net.serverKey, ALICE)
	defer State_deinit(&laptop)
	common.wipeAndDeleteString(&laptop.config.private_key)
	delete(laptop.config.public_key)
	laptop.config.private_key = common.identityPrivateKeyToHex(net.account.first.privateKey)
	laptop.config.public_key = common.identityPublicKeyToHex(TestDeviceAccount_key(net.account))
	laptop.config.device = {true, net.laptop.privateKey, net.laptop.key}

	_, failure := State_signRoomChat(&laptop, SERVER, ROOM, "too early")
	assert(failure == MESSAGE_NO_DEVICE_LIST_TEXT, failure)
	State_ownListsLearn(&laptop, SERVER, {net.both})
	send: RoomChatSend
	send, failure = State_signRoomChat(&laptop, SERVER, ROOM, "from my laptop")
	assert(failure == "", failure)
	tag, lists, isDevice, _ := common.MessageSigner_read(send.signer)
	assert(
		isDevice &&
		tag == common.deviceTag(net.laptop.key) &&
		lists == testListNames(net.both),
		"expected the laptop and its account's list named",
	)
	message := Said{60, send.content, send.clientMessageID, send.signature, send.signer}
	hear(&net, message)
	expectShown("sent by the laptop", &net, message)
}

// A report shows a text only when a device of the sender signed it, waits for a list that is not
// here, and says so when the device was removed.
@(test)
testReportsOfMessagesByDevices :: proc(t: ^testing.T) {
	net: RoomNet
	roomNetBegin(t, &net)
	defer roomNetEnd(&net)
	messageReportTestBegin(t, SERVER)
	testApplyConnectedAs(&net.bob, SERVER, BOB, true)
	both := testListNames(net.both)
	phone := TestDeviceAccount_add(&net.account, 1_700)
	three := TestDeviceAccount_list(net.account, 1_700)
	reports := [?]Said {
		said(&net, 70, "by the laptop", signingKey(&net, net.laptop, both)),
		said(&net, 71, "by the phone", signingKey(&net, phone, testListNames(three))),
		said(&net, 72, "names a new list", signingKey(&net, net.laptop, testListNames(three))),
		said(&net, 73, "no list", signingKey(&net, net.laptop, both)),
	}
	reports[3].signer = signerOf(net.laptop, {})
	entries := make([dynamic]common.MessageReportEntry, context.temp_allocator)
	for message in reports {
		report := common.ClientReportMessagePayload {
			kind                    = .Room,
			conversationId          = ROOM,
			messageId               = message.id,
			originalClientMessageId = message.message,
			clientMessageId         = message.message,
			content                 = message.text,
			signature               = message.signature,
			signer                  = message.signer,
		}
		inject_at(&entries, 0, messageReportTestEntry(report, message.id, ALICE, BOB))
		// From before the removal below. A report says that all the same.
		delete(entries[0].versionAt)
		entries[0].versionAt = strings.clone(BEFORE_REMOVAL)
	}
	clear(&dmTestFetches)
	messageReportTestPage(&net.bob, SERVER, ..entries[:], openCount = len(entries))
	expectReport("an active device", &net, reports[0], .Verified)
	expectReport("an unknown device", &net, reports[1], .Pending)
	expectReport("a list that is not here", &net, reports[2], .Pending)
	expectReport("a device without a list", &net, reports[3], .NotVerified)
	assert(
		len(dmTestFetches) == 1 && dmTestFetches[0] == ALICE,
		fmt.tprintf("expected Alice's keys asked for, got %v", dmTestFetches),
	)

	// The server knows no such device: nobody's signature. Checked again when a list has it.
	bundle := testBundleOf(net.account, net.account.first, net.serverKey, 1_600, net.both)
	roomNetKeys(&net, {bundle}, net.both)
	expectReport("the server cannot explain it", &net, reports[1], .NotVerified)
	TestDeviceAccount_remove(&net.account, phone, REMOVED_AT)
	removal := TestDeviceAccount_list(net.account, REMOVED_AT)
	testApplyDeviceLists(&net.bob, SERVER, ALICE, three, removal)
	row := expectReport("a removed device", &net, reports[1], .Verified)
	text, tone := messageReportVerdictText(row^, "alice", true)
	assert(
		row.device == MessageDeviceView{.Removed, .Before, REMOVED_AT} &&
		tone == .Warning &&
		text ==
			"Signed by a device that alice has removed on 2023-11-14. " +
			"Somebody else may have used it.",
		fmt.tprintf("expected the removal said, got %q", text),
	)
	assert(headlessDeviceName(row.device) == "removed", "expected it in the harness's line")
	expectReport("the list has come", &net, reports[2], .Verified)
	expectReport("still no list", &net, reports[3], .NotVerified)
}

// ── The pure parts ───────────────────────────────────────────────

// Whose key a message has to be checked with, for what is known of the account.
@(test)
testMessageSignedBy :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	account := testDeviceAccount(ALICE)
	phone := TestDeviceAccount_add(&account, 1_500)
	gone := TestDeviceAccount_add(&account, 1_600)
	TestDeviceAccount_remove(&account, gone, 1_700)
	list := TestDeviceAccount_list(account, 1_700)
	accountKey := TestDeviceAccount_key(account)
	known := common.KnownDeviceLists{accountKey = accountKey}
	defer common.KnownDeviceLists_deinit(&known)
	_, err := common.KnownDeviceLists_learn(&known, list)
	assert(err == .None, fmt.tprintf("expected the list taken, got %v", err))
	named := testListNames(list)
	other := named
	other.names[0][0] ~= 1

	cases := [?]struct {
		what:    string,
		signer:  common.MessageSigner,
		verdict: MessageSignedByVerdict,
		by:      Maybe(common.DevicePublicKeyBytes), // nil: the account key without a wrapper
		device:  MessageDeviceView,
	} {
		{"before protocol 54", {}, .Check, nil, {}},
		{"the account key", signerOf(account.first, named), .Check, account.first.key, {}},
		{"the account key without lists", signerOf(account.first, {}), .Check, account.first.key,
			{}},
		{"a device", signerOf(phone, named), .Check, phone.key, {}},
		{"a device without lists", signerOf(phone, {}), .Refused, nil, {}},
		{"a device with an unknown list", signerOf(phone, other), .Check, phone.key,
			{state = .Waiting}},
		{"a removed device", signerOf(gone, named), .Check, gone.key,
			{.Removed, .Unknown, 1_700}},
		{"a removed device with an unknown list", signerOf(gone, other), .Check, gone.key,
			{.Removed, .Unknown, 1_700}},
		{"nobody's device", signerOf(testDevice(), named), .Unknown, nil, {state = .Waiting}},
		{"nobody's device without lists", signerOf(testDevice(), {}), .Refused, nil, {}},
	}
	for test in cases {
		signedBy := messageSignedBy(known, test.signer)
		assert(
			signedBy.verdict == test.verdict && signedBy.device == test.device,
			fmt.tprintf("%s: expected %v, got %v", test.what, test, signedBy),
		)
		if test.verdict != .Check {
			assert(signedBy.key == {}, fmt.tprintf("%s: expected no key", test.what))
			continue
		}
		if device, isDevice := test.by.?; isDevice {
			key, ok := signedBy.key.(common.MessageSignerKey)
			assert(
				ok && key.deviceKey == device && key.accountKey == accountKey,
				fmt.tprintf("%s: expected the device's key, got %v", test.what, signedBy.key),
			)
		} else {
			assert(
				signedBy.key == common.VerifyingKey(accountKey),
				fmt.tprintf("%s: expected the account key, got %v", test.what, signedBy.key),
			)
		}
	}
}

// A removed device's is always marked, and says that it arrived afterwards only when that is known.
// For the account key's messages the date decides, and one that cannot be read never makes a
// message look better.
@(test)
testMessageDeviceSettle :: proc(t: ^testing.T) {
	LATEST :: ~u64(0)
	cases := [?]struct {
		what:      string,
		removedAt: u64,
		sentUS:    i64,
		isLive:    bool,
		timing:    MessageDeviceTiming,
	} {
		{"before", 1_700, 1_699_999_999, false, .Before},
		{"in the same second", 1_700, 1_700_000_000, false, .Afterwards},
		{"after", 1_700, 1_800_000_000, false, .Afterwards},
		{"without a time", 1_700, -1, false, .Unknown},
		{"live, dated before", 1_700, 5, true, .Afterwards},
		{"live, without a time", 1_700, -1, true, .Afterwards},
		{"removed at the end of time", LATEST, max(i64), false, .Before},
		{"live, removed at the end of time", LATEST, 5, true, .Afterwards},
		{"removed at no time", 0, 0, false, .Unknown},
		{"live, removed at no time", 0, 0, true, .Afterwards},
	}
	for test in cases {
		for state in MessageDeviceState {
			device := MessageDeviceView{state, .Unknown, test.removedAt}
			expected := device
			#partial switch state {
			case .Removed:
				expected.timing = test.timing
			case .AccountKeyRemoved:
				if test.timing != .Before {
					expected = {.Removed, test.timing, test.removedAt}
				}
			}
			messageDeviceSettleAt(&device, test.sentUS, test.isLive)
			testing.expectf(
				t,
				device == expected,
				"%s, %v: expected %v, got %v",
				test.what,
				state,
				expected,
				device,
			)
		}
	}
}

// Of a cached message the file's mark decides, and the server's date between the two sentences.
// Without a mark a removal that this computer learned later is not said, except the quiet word
// about the account key.
@(test)
testMessageDeviceCached :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	account := testDeviceAccount(ALICE)
	phone := TestDeviceAccount_add(&account, 1_500)
	TestDeviceAccount_remove(&account, phone, 1_600)
	TestDeviceAccount_add(&account, 1_600)
	TestDeviceAccount_remove(&account, account.first, 1_700)
	known := common.KnownDeviceLists {
		accountKey = TestDeviceAccount_key(account),
		devices    = account.devices,
	}
	stranger := known
	stranger.accountKey = {}
	byAccount := MessageCacheMessage {
		identityKey  = known.accountKey,
		evidenceKind = .DirectCore,
	}
	byPhone := byAccount
	byPhone.evidenceKind = .DirectDevice
	byPhone.deviceKey = phone.key
	markedPhone, markedAccount := byPhone, byAccount
	markedPhone.isMarked, markedAccount.isMarked = true, true
	markedPhone.timeUS, markedAccount.timeUS = 1_599_999_999, 1_700_000_000
	undated, late := markedPhone, markedPhone
	undated.timeUS, late.timeUS = 0, 1_600_000_000
	cases := [?]struct {
		what:     string,
		known:    Maybe(common.KnownDeviceLists),
		message:  MessageCacheMessage,
		expected: MessageDeviceView,
	} {
		{"a removed device, unmarked", known, byPhone, {}},
		{"a removed device, marked", known, markedPhone, {.Removed, .Before, 1_600}},
		{"marked, from afterwards", known, late, {.Removed, .Afterwards, 1_600}},
		{"marked, without a time", known, undated, {.Removed, .Unknown, 1_600}},
		{"marked, and the pin is gone", nil, markedPhone, {.Removed, .Unknown, 0}},
		{"marked, and the pin is another account's", stranger, markedPhone,
			{.Removed, .Unknown, 0}},
		{"the account key", known, byAccount, {.AccountKeyRemoved, .Unknown, 1_700}},
		{"the account key, marked", known, markedAccount, {.Removed, .Afterwards, 1_700}},
		{"the account key without a pin", nil, byAccount, {}},
	}
	for test in cases {
		got := messageDeviceCached(test.known, test.message)
		testing.expectf(
			t,
			got == test.expected,
			"%s: expected %v, got %v",
			test.what,
			test.expected,
			got,
		)
	}
}

// The row is about what it shows: the edit's device, and the message's own when that is worse.
@(test)
testMessageRowDevice :: proc(t: ^testing.T) {
	current := MessageDeviceView{}
	quiet := MessageDeviceView{.AccountKeyRemoved, .Unknown, 10}
	first := MessageDeviceView{.Removed, .Before, 20}
	second := MessageDeviceView{.Removed, .Afterwards, 30}
	cases := [?]struct {
		original: MessageDeviceView,
		edit:     Maybe(MessageDeviceView),
		expected: MessageDeviceView,
	} {
		{current, nil, current},
		{first, nil, first},
		{quiet, nil, quiet},
		{current, current, current},
		{current, first, first},
		{first, current, first},
		{first, second, second},
		{quiet, first, first},
		{first, quiet, first},
		{quiet, current, quiet},
		{current, quiet, quiet},
		{second, first, first},
	}
	for test in cases {
		view: MessageEditView
		if edit, edited := test.edit.?; edited {
			view.shownEditID = 1
			view.shownDevice = edit
		}
		got := messageRowDevice(test.original, view)
		testing.expectf(t, got == test.expected, "%v: got %v", test, got)
	}
	// What the edit says counts only while the edit is shown.
	hidden := MessageEditView {
		shownDevice = first,
	}
	testing.expect_value(t, messageRowDevice(current, hidden), current)
}

// Times are the account's own word: one that is no date is not printed, and nothing overflows.
@(test)
testMessageDeviceTexts :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	cases := [?]struct {
		device:   MessageDeviceView,
		isOwn:    bool,
		expected: string,
	} {
		{{.Removed, .Afterwards, REMOVED_AT}, false,
			"⚠ From a device that Zoë removed on 2023-11-14. It arrived afterwards."},
		{{.Removed, .Afterwards, 0}, false,
			"⚠ From a device that Zoë removed. It arrived afterwards."},
		{{.Removed, .Afterwards, ~u64(0)}, true,
			"⚠ From a device that you removed. It arrived afterwards."},
		{{.Removed, .Before, REMOVED_AT}, false,
			"⚠ From a device that Zoë removed on 2023-11-14. " +
			"This computer cannot tell whether Zoë wrote it."},
		{{.Removed, .Before, REMOVED_AT}, true,
			"⚠ From a device that you removed on 2023-11-14. " +
			"This computer cannot tell whether you wrote it."},
		{{.Removed, .Unknown, 0}, false,
			"⚠ From a device that Zoë removed. This computer cannot tell whether Zoë wrote it."},
		{{.AccountKeyRemoved, .Unknown, REMOVED_AT}, true,
			"Signed with the account key that you used before 2023-11-14."},
		{{.AccountKeyRemoved, .Unknown, ~u64(0)}, false,
			"Signed with the account key that Zoë used before."},
		{{.Waiting, .Unknown, 0}, false, ""},
		{{}, false, ""},
	}
	for test in cases {
		got := messageDeviceText(test.device, test.isOwn, "Zoë")
		testing.expectf(t, got == test.expected, "%v: got %q", test, got)
	}
	// A name from right to left leaves the date where it is (#333).
	name := "דנה"
	got := messageDeviceText({.Removed, .Before, REMOVED_AT}, false, name)
	testing.expectf(t, strings.count(got, common.nameInText(name)) == 2, "got %q", got)
	testing.expect(t, common.nameInText(name) != name, "expected a name that needs an isolate")
	testing.expect_value(t, messageDeviceDate(253_402_300_799), "9999-12-31")
	testing.expect_value(t, messageDeviceDate(253_402_300_800), "")
}

// ── What the devices do ──────────────────────────────────────────

@(private = "file")
signerOf :: proc(
	device: TestDevice,
	lists: common.DeviceListNames,
) -> common.MessageSigner {
	return common.makeMessageSigner(common.deviceTag(device.key), lists)
}

@(private = "file")
changeFields :: proc(net: ^RoomNet, messageID: int) -> common.MessageChangeFields {
	return {
		serverIdentityPublicKey = net.serverKey,
		conversationID = ROOM,
		senderUserID = ALICE,
		original = testMessageClientID(messageID, 2),
	}
}

@(private = "file")
signedEdit :: proc(
	net: ^RoomNet,
	messageID, editID: int,
	text: string,
	key: common.MessageSigningKey,
) -> common.MessageEdit {
	fields := changeFields(net, messageID)
	fields.edit = testMessageClientID(messageID * 100 + editID, 9)
	signature, ok := common.signRoomMessageEdit(fields, text, key)
	assert(ok, "expected the edit signed")
	return {
		id = editID,
		clientMessageId = fields.edit,
		timestamp = strings.clone("t2"),
		content = strings.clone(text),
		signature = signature,
		signer = common.MessageSigningKey_signer(key),
	}
}

@(private = "file")
hearEdit :: proc(
	net: ^RoomNet,
	messageID, editID: int,
	text: string,
	key: common.MessageSigningKey,
) {
	hearSignedEdit(net, messageID, signedEdit(net, messageID, editID, text, key))
}

// Takes edit.
@(private = "file")
hearSignedEdit :: proc(net: ^RoomNet, messageID: int, edit: common.MessageEdit) {
	event := ClientTransportRuntimeEvent {
		kind        = .MessageEdited,
		serverID    = SERVER,
		editKind    = .Room,
		roomID      = ROOM,
		senderID    = ALICE,
		messageID   = messageID,
		editCount   = edit.id,
		messageEdit = edit,
	}
	State_applyRuntimeEvent(&net.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
hearDelete :: proc(net: ^RoomNet, messageID: int, key: common.MessageSigningKey) {
	signature, ok := common.signRoomMessageDelete(changeFields(net, messageID), key)
	assert(ok, "expected the delete signed")
	event := ClientTransportRuntimeEvent {
		kind = .MessageDeleted,
		serverID = SERVER,
		editKind = .Room,
		roomID = ROOM,
		senderID = ALICE,
		messageID = messageID,
		messageDeletion = {
			deletedAt = strings.clone("t3"),
			signature = signature,
			signer = common.MessageSigningKey_signer(key),
		},
	}
	State_applyRuntimeEvent(&net.bob, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The report of message, which has the message's ID, and what bob's client found out about it.
@(private = "file")
expectReport :: proc(
	what: string,
	net: ^RoomNet,
	message: Said,
	check: MessageReportCheck,
	loc := #caller_location,
) -> ^MessageReportRow {
	row, _ := State_messageReportRow(&net.bob, SERVER, message.id)
	assert(row != nil, fmt.tprintf("%s: expected the report", what), loc)
	assert(
		row.check == check && row.text == (check == .Verified ? message.text : ""),
		fmt.tprintf("%s: expected %v, got %v, %v, %q", what, check, row.check, row.verdict,
			row.text),
		loc,
	)
	return row
}
