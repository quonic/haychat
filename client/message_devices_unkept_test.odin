package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// Removed devices in conversations of which the message cache keeps nothing: unencrypted rooms and
// direct conversations that were never encrypted (#86 MD3, design 5.5). After a restart nothing
// here remembers what was read before the removal, so there the server's date decides between the
// mark on the row and a quiet line in the menu. In other conversations it does not. More cases: in
// message_devices_test.odin and message_devices_room_test.odin.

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
BEFORE :: "2023-11-13 00:00:00+00"
@(private = "file")
AFTER :: "2023-11-15 00:00:00+00"

@(private = "file")
MARKED :: MessageDeviceView{.Removed, REMOVED_AT}
@(private = "file")
QUIET :: MessageDeviceView{.RemovedLater, REMOVED_AT}

// How something that the removed device signed reaches the reader.
@(private = "file")
Arrival :: struct {
	what:      string,
	isLive:    bool,
	timestamp: string,
	device:    MessageDeviceView,
}
@(private = "file")
ARRIVALS := [4]Arrival {
	{"in a page, from before", false, BEFORE, QUIET},
	{"in a page, from afterwards", false, AFTER, MARKED},
	{"in a page, without a time", false, "t", MARKED},
	{"live, from before as the server says", true, BEFORE, MARKED},
}
@(private = "file")
KINDS := [2]common.ReadMarkerKind{.Room, .Direct}

// Alice's desktop has the account key, her laptop a key of its own. reader is bob's computer,
// which knows both, or her desktop.
@(private = "file")
Net :: struct {
	serverKey:         common.IdentityPublicKeyBytes,
	account:           TestDeviceAccount,
	laptop:            TestDevice,
	desktopKey:        common.MessageSigningKey,
	laptopKey:         common.MessageSigningKey,
	lists:             [dynamic][]u8,
	reader:            State,
	readerID, otherID: int,
}

@(private = "file")
netBegin :: proc(t: ^testing.T, net: ^Net) {
	dmTestBegin(t)
	_, net.serverKey, _ = common.generateIdentityKeyPair()
	net.account = testDeviceAccount(ALICE)
	net.laptop = TestDeviceAccount_add(&net.account, 1_500)
	both := TestDeviceAccount_list(net.account, 1_500)
	net.lists = make([dynamic][]u8, context.temp_allocator)
	append(&net.lists, both)
	accountKey := TestDeviceAccount_key(net.account)
	names := testListNames(both)
	net.desktopKey = {net.account.first.privateKey, accountKey, names}
	net.laptopKey = {net.laptop.privateKey, accountKey, names}
	netReader(net, BOB)
}

// The reader's computer starts, with nothing in memory and what it has of Alice's keys.
@(private = "file")
netReader :: proc(net: ^Net, userID: int) {
	net.reader = dmTestState(net.serverKey, userID)
	net.readerID, net.otherID = userID, userID == ALICE ? BOB : ALICE
	if userID == ALICE {
		common.wipeAndDeleteString(&net.reader.config.private_key)
		delete(net.reader.config.public_key)
		key := common.identityPrivateKeyToHex(net.account.first.privateKey)
		net.reader.config.private_key = key
		net.reader.config.public_key =
			common.identityPublicKeyToHex(TestDeviceAccount_key(net.account))
		State_ownListsLearn(&net.reader, SERVER, net.lists[:])
		return
	}
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = SERVER,
	}
	bundle := testBundleOf(net.account, net.account.first, net.serverKey, 1_600, ..net.lists[:])
	append(&event.userKeys, bundle)
	for list in net.lists {
		copied := make([]u8, len(list))
		copy(copied, list)
		append(&event.userDeviceLists, common.UserDeviceList{ALICE, copied})
	}
	State_applyRuntimeEvent(&net.reader, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
netRestart :: proc(net: ^Net, userID: int) {
	State_deinit(&net.reader)
	netReader(net, userID)
}

@(private = "file")
netEnd :: proc(net: ^Net) {
	State_deinit(&net.reader)
	free_all(context.temp_allocator)
}

// The laptop is removed, and the reader hears of it.
@(private = "file")
netRemoveLaptop :: proc(net: ^Net) {
	TestDeviceAccount_remove(&net.account, net.laptop, REMOVED_AT)
	append(&net.lists, TestDeviceAccount_list(net.account, REMOVED_AT))
	testApplyDeviceLists(&net.reader, SERVER, ALICE, net.lists[1])
}

@(private = "file")
conversationOf :: proc(net: ^Net, kind: common.ReadMarkerKind) -> int {
	return kind == .Room ? ROOM : net.otherID
}

@(private = "file")
changeFields :: proc(
	net: ^Net,
	kind: common.ReadMarkerKind,
	id: int,
) -> common.MessageChangeFields {
	return {
		serverIdentityPublicKey = net.serverKey,
		conversationID = kind == .Room ? ROOM : BOB,
		senderUserID = ALICE,
		original = testMessageClientID(id, 5),
		edit = testMessageClientID(id, 6),
	}
}

// What a page has of a message besides its text: at most one of the two.
@(private = "file")
Change :: struct {
	edit:     common.MessageEdit,
	deletion: common.MessageDeletion,
	deleted:  bool,
}

@(private = "file")
editBy :: proc(
	net: ^Net,
	kind: common.ReadMarkerKind,
	id: int,
	text: string,
	key: common.MessageSigningKey,
	timestamp: string,
) -> (
	change: Change,
) {
	fields := changeFields(net, kind, id)
	signature, ok := common.signRoomMessageEdit(fields, text, key)
	if kind == .Direct {
		signature, ok = common.signDirectMessageEdit(fields, text, key)
	}
	assert(ok, "expected the edit signed")
	change.edit = {
		id = id,
		clientMessageId = fields.edit,
		timestamp = strings.clone(timestamp),
		content = strings.clone(text),
		signature = signature,
		signer = common.MessageSigningKey_signer(key),
	}
	return
}

@(private = "file")
deleteBy :: proc(
	net: ^Net,
	kind: common.ReadMarkerKind,
	id: int,
	key: common.MessageSigningKey,
	timestamp: string,
) -> (
	change: Change,
) {
	fields := changeFields(net, kind, id)
	signature, ok := common.signRoomMessageDelete(fields, key)
	if kind == .Direct {
		signature, ok = common.signDirectMessageDelete(fields, key)
	}
	assert(ok, "expected the delete signed")
	change.deleted = true
	change.deletion = {
		deletedAt = strings.clone(timestamp),
		signature = signature,
		signer = common.MessageSigningKey_signer(key),
	}
	return
}

// Alice's message id, signed by key, as it is sent or in a page. Takes change.
@(private = "file")
deliver :: proc(
	net: ^Net,
	kind: common.ReadMarkerKind,
	id: int,
	text: string,
	key: common.MessageSigningKey,
	isLive: bool,
	timestamp: string,
	change := Change{},
) {
	fields := changeFields(net, kind, id)
	message := common.StoredDirectMessage {
		id                = id,
		senderId          = ALICE,
		senderNickname    = strings.clone("alice"),
		recipientId       = BOB,
		recipientNickname = strings.clone("bob"),
		timestamp         = strings.clone(timestamp),
		content           = strings.clone(change.deleted ? "" : text),
		clientMessageId   = fields.original,
		editCount         = change.edit.id > 0 ? 1 : 0,
		lastEdit          = change.edit,
		deleted           = change.deleted,
		deletion          = change.deletion,
	}
	if !change.deleted {
		ok: bool
		if kind == .Room {
			message.signature, ok = common.signPlaintextRoomMessage(
				{net.serverKey, ROOM, ALICE, fields.original},
				text,
				key,
			)
		} else {
			message.signature, ok = common.signPlaintextDirectMessage(
				{net.serverKey, ALICE, BOB, fields.original},
				text,
				key,
			)
		}
		assert(ok, "expected the message signed")
		message.signer = common.MessageSigningKey_signer(key)
	}
	event := ClientTransportRuntimeEvent {
		serverID = SERVER,
	}
	switch {
	case kind == .Direct && isLive:
		event.kind = .DirectMessageReceived
		event.directMessage = message
	case kind == .Direct:
		event.kind = .DirectHistoryReceived
		event.peerUserID = net.otherID
		append(&event.directMessages, message)
	case isLive:
		event.kind = .RoomChatReceived
		event.roomID = ROOM
		event.senderID = ALICE
		event.senderNickname = message.senderNickname
		event.messageID = id
		event.timestamp = message.timestamp
		event.message = message.content
		event.clientMessageID = message.clientMessageId
		event.signature = message.signature
		event.signer = message.signer
		delete(message.recipientNickname)
	case:
		event.kind = .RoomHistoryReceived
		event.roomID = ROOM
		append(
			&event.messages,
			common.StoredChatMessage {
				id = id,
				roomId = ROOM,
				senderId = ALICE,
				senderNickname = message.senderNickname,
				timestamp = message.timestamp,
				content = message.content,
				clientMessageId = message.clientMessageId,
				signature = message.signature,
				signer = message.signer,
				editCount = message.editCount,
				lastEdit = message.lastEdit,
				deleted = message.deleted,
				deletion = message.deletion,
			},
		)
		delete(message.recipientNickname)
	}
	State_applyRuntimeEvent(&net.reader, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The edit or delete of message id as it is made. Takes change.
@(private = "file")
deliverChange :: proc(net: ^Net, kind: common.ReadMarkerKind, id: int, change: Change) {
	event := ClientTransportRuntimeEvent {
		kind            = change.deleted ? .MessageDeleted : .MessageEdited,
		serverID        = SERVER,
		editKind        = messageEditsKindOf(kind),
		roomID          = kind == .Room ? ROOM : 0,
		peerUserID      = kind == .Room ? 0 : BOB,
		senderID        = ALICE,
		messageID       = id,
		editCount       = change.deleted ? 0 : 1,
		messageEdit     = change.edit,
		messageDeletion = change.deletion,
	}
	State_applyRuntimeEvent(&net.reader, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// Message id as the window has it: its row and the line of its menu about the device ("" without).
@(private = "file")
rowOf :: proc(
	net: ^Net,
	kind: common.ReadMarkerKind,
	id: int,
) -> (
	line: TranscriptLine,
	menu: string,
) {
	state := &net.reader
	state.selected_server_id = SERVER
	lines: []TranscriptLine
	if kind == .Room {
		state.selected_channel_id = ROOM
		lines = buildRoomView(state).lines
	} else {
		state.selected_dm_peer_id = net.otherID
		lines = buildDirectConversationView(state).lines
	}
	found := false
	for item in lines {
		if item.messageID == id {
			line, found = item, true
		}
	}
	assert(found, fmt.tprintf("expected a row for the %v message %d", kind, id))
	State_openContextMenu(
		state,
		MessageMenuTarget{SERVER, kind, conversationOf(net, kind), id},
		{10, 10},
	)
	for entry in buildContextMenu(state, {}).entries {
		if entry.action == .MessageSigner {
			assert(!entry.enabled && len(menu) == 0, "expected one line that does nothing")
			menu = entry.label
		}
	}
	return
}

@(private = "file")
expectRow :: proc(
	what: string,
	net: ^Net,
	kind: common.ReadMarkerKind,
	id: int,
	text: string,
	device: MessageDeviceView,
	loc := #caller_location,
) {
	line, menu := rowOf(net, kind, id)
	who := net.readerID == ALICE ? "you" : "alice"
	note, quiet: string
	#partial switch device.state {
	case .Removed:
		note = fmt.tprintf(
			"⚠ From a device that %s removed on 2023-11-14. It arrived afterwards.",
			who,
		)
	case .RemovedLater:
		quiet = fmt.tprintf("Signed by a device that %s removed on 2023-11-14.", who)
	}
	assert(
		line.content == text && line.deviceNote == note && menu == quiet,
		fmt.tprintf("%v, %s: expected %q, %q and %q, got %q, %q and %q", kind, what, text, note,
			quiet, line.content, line.deviceNote, menu),
		loc,
	)
}

// Read before the removal, a message is not marked, and not after a restart either: its menu says
// who signed it. Marked is what cannot be from before.
@(test)
testUnkeptMessagesByRemovedDevices :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	for kind in KINDS {
		deliver(&net, kind, 10, "read before", net.laptopKey, true, BEFORE)
	}
	netRemoveLaptop(&net)
	for kind in KINDS {
		deliver(&net, kind, 10, "read before", net.laptopKey, false, BEFORE)
		expectRow("read before the removal", &net, kind, 10, "read before", {})
	}
	// Bob's client starts again, and then one of alice's own computers reads the same.
	for userID in ([]int{BOB, ALICE}) {
		netRestart(&net, userID)
		for kind in KINDS {
			for arrival, index in ARRIVALS {
				id := 10 + index
				text := fmt.tprintf("message %d", id)
				deliver(&net, kind, id, text, net.laptopKey, arrival.isLive, arrival.timestamp)
				expectRow(arrival.what, &net, kind, id, text, arrival.device)
			}
			deliver(&net, kind, 20, "the desktop's", net.desktopKey, false, AFTER)
			expectRow("an active device", &net, kind, 20, "the desktop's", {})
		}
	}
	room := State_roomMessageEntry(&net.reader, SERVER, ROOM, 10)
	fields := headlessRoomMessageFields(&net.reader, SERVER, room.message)
	assert(fields.device == "removed_later", fields.device)
}

// An edit counts by its own date, however old the message is. A row whose text is an active
// device's says it of the message itself.
@(test)
testUnkeptEditsByRemovedDevices :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	netRemoveLaptop(&net)
	for kind in KINDS {
		for arrival, index in ARRIVALS {
			for key, writer in ([]common.MessageSigningKey{net.desktopKey, net.laptopKey}) {
				id := 30 + 2 * index + writer
				text := fmt.tprintf("edit %d", id)
				edit := editBy(&net, kind, id, text, net.laptopKey, arrival.timestamp)
				if arrival.isLive {
					deliver(&net, kind, id, "as written", key, false, BEFORE)
					deliverChange(&net, kind, id, edit)
				} else {
					deliver(&net, kind, id, "as written", key, false, BEFORE, edit)
				}
				expectRow(arrival.what, &net, kind, id, text, arrival.device)
			}
		}
		edit := editBy(&net, kind, 40, "by the desktop", net.desktopKey, AFTER)
		deliver(&net, kind, 40, "as written", net.laptopKey, false, BEFORE, edit)
		expectRow("edited by an active device", &net, kind, 40, "by the desktop", QUIET)
	}
}

// "Message deleted" stays that when the server dates it before the removal. What cannot be from
// before, and every one in a conversation that was ever encrypted, is the server's word.
@(test)
testUnkeptDeletesByRemovedDevices :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	netRemoveLaptop(&net)
	expectDeleted :: proc(
		what: string,
		net: ^Net,
		kind: common.ReadMarkerKind,
		id: int,
		isAuthors: bool,
		loc := #caller_location,
	) {
		line, menu := rowOf(net, kind, id)
		expected := isAuthors ? MESSAGE_DELETED_TEXT : MESSAGE_REMOVED_BY_SERVER_TEXT
		assert(
			line.tombstone && line.content == expected && line.deviceNote == "" && menu == "",
			fmt.tprintf("%v, %s: expected %q, got %v, %q", kind, what, expected, line, menu),
			loc,
		)
	}
	for wasEncrypted in ([]bool{false, true}) {
		if wasEncrypted {
			netRestart(&net, BOB)
			State_directMarkEncrypted(&net.reader, SERVER, ALICE)
		}
		for kind in KINDS {
			isKept := wasEncrypted && kind == .Direct
			for arrival, index in ARRIVALS {
				id := 50 + index
				change := deleteBy(&net, kind, id, net.laptopKey, arrival.timestamp)
				if arrival.isLive {
					deliver(&net, kind, id, "deleted", net.desktopKey, false, BEFORE)
					deliverChange(&net, kind, id, change)
				} else {
					deliver(&net, kind, id, "deleted", net.desktopKey, false, BEFORE, change)
				}
				isAuthors := arrival.device == QUIET && !isKept
				expectDeleted(arrival.what, &net, kind, id, isAuthors)
			}
			change := deleteBy(&net, kind, 60, net.desktopKey, AFTER)
			deliver(&net, kind, 60, "deleted", net.desktopKey, false, BEFORE, change)
			expectDeleted("an active device", &net, kind, 60, true)
		}
	}
}

// In a conversation that was ever encrypted the date counts for nothing, also for what is not:
// otherwise a server with the stolen key could put a message with an earlier date there, unmarked.
@(test)
testUnencryptedMessagesInEncryptedConversations :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	netRemoveLaptop(&net)
	State_directMarkEncrypted(&net.reader, SERVER, ALICE)
	for arrival, index in ARRIVALS {
		id := 80 + index
		text := fmt.tprintf("message %d", id)
		deliver(&net, .Direct, id, text, net.laptopKey, arrival.isLive, arrival.timestamp)
		expectRow(arrival.what, &net, .Direct, id, text, MARKED)
	}
	edit := editBy(&net, .Direct, 90, "edited", net.laptopKey, BEFORE)
	deliver(&net, .Direct, 90, "as written", net.desktopKey, false, BEFORE, edit)
	expectRow("the edit", &net, .Direct, 90, "edited", MARKED)
	deliver(&net, .Direct, 91, "the desktop's", net.desktopKey, false, BEFORE)
	expectRow("an active device", &net, .Direct, 91, "the desktop's", {})
	// Rooms never change.
	deliver(&net, .Room, 92, "in the room", net.laptopKey, false, BEFORE)
	expectRow("a room", &net, .Room, 92, "in the room", QUIET)
}

// What is loaded when the first encrypted message comes is said like after a restart.
@(test)
testConversationsThatBecomeEncrypted :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	deliver(&net, .Direct, 100, "read before", net.laptopKey, true, BEFORE)
	netRemoveLaptop(&net)
	for kind in KINDS {
		deliver(&net, kind, 101, "the laptop's", net.laptopKey, false, BEFORE)
		edit := editBy(&net, kind, 102, "edited", net.laptopKey, BEFORE)
		deliver(&net, kind, 102, "as written", net.desktopKey, false, BEFORE, edit)
		deletion := deleteBy(&net, kind, 103, net.laptopKey, BEFORE)
		deliver(&net, kind, 103, "deleted", net.desktopKey, false, BEFORE, deletion)
		deletion = deleteBy(&net, kind, 104, net.desktopKey, BEFORE)
		deliver(&net, kind, 104, "deleted", net.desktopKey, false, BEFORE, deletion)
	}
	expect :: proc(
		what: string,
		net: ^Net,
		kind: common.ReadMarkerKind,
		device: MessageDeviceView,
		loc := #caller_location,
	) {
		expectRow(what, net, kind, 101, "the laptop's", device, loc)
		expectRow(what, net, kind, 102, "edited", device, loc)
		line, _ := rowOf(net, kind, 103)
		expected := device == QUIET ? MESSAGE_DELETED_TEXT : MESSAGE_REMOVED_BY_SERVER_TEXT
		assert(line.content == expected, fmt.tprintf("%s: got %q", what, line.content), loc)
		line, _ = rowOf(net, kind, 104)
		assert(
			line.content == MESSAGE_DELETED_TEXT,
			fmt.tprintf("%s: expected the desktop's delete, got %q", what, line.content),
			loc,
		)
	}
	State_directMarkEncrypted(&net.reader, SERVER, 99)
	for kind in KINDS {
		expect("another conversation", &net, kind, QUIET)
	}
	State_directMarkEncrypted(&net.reader, SERVER, ALICE)
	expect("the conversation", &net, .Direct, MARKED)
	expect("a room", &net, .Room, QUIET)
	expectRow("read before the removal", &net, .Direct, 100, "read before", {})
}

// A removed device's delete never erases anything, also one that reads as the author's.
@(test)
testDeletesThatErase :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	key := common.VerifyingKey(TestDeviceAccount_key(testDeviceAccount(ALICE)))
	for state in MessageDeviceState {
		erases := state == .Current || state == .AccountKeyRemoved
		for verdict in MessageSignedByVerdict {
			found := messageDeleteKey({verdict, key, {state, REMOVED_AT}})
			expected: Maybe(common.VerifyingKey)
			if erases && verdict == .Check {
				expected = key
			}
			testing.expectf(
				t,
				found == expected,
				"%v, %v: expected %v, got %v",
				verdict,
				state,
				expected,
				found,
			)
		}
	}
}

// The conversation list says the same of a deleted message that is not loaded.
@(test)
testUnkeptDeletesInTheConversationList :: proc(t: ^testing.T) {
	net: Net
	netBegin(t, &net)
	defer netEnd(&net)
	netRemoveLaptop(&net)
	cases := [?]struct {
		what:         string,
		isLive:       bool,
		timestamp:    string,
		wasEncrypted: bool,
		expected:     string,
	} {
		{"from before", false, BEFORE, false, MESSAGE_DELETED_TEXT},
		{"from afterwards", false, AFTER, false, MESSAGE_REMOVED_BY_SERVER_TEXT},
		{"live, from before", true, BEFORE, false, MESSAGE_REMOVED_BY_SERVER_TEXT},
		{"once encrypted", false, BEFORE, true, MESSAGE_REMOVED_BY_SERVER_TEXT},
	}
	for test in cases {
		if test.wasEncrypted {
			State_directMarkEncrypted(&net.reader, SERVER, ALICE)
		}
		change := deleteBy(&net, .Direct, 70, net.laptopKey, test.timestamp)
		fields := changeFields(&net, .Direct, 70)
		summary := common.DirectConversationSummary {
			peerUserId          = ALICE,
			peerNickname        = strings.clone("alice"),
			lastMessageID       = 70,
			lastSenderId        = ALICE,
			lastTimestamp       = strings.clone(BEFORE),
			lastClientMessageId = fields.original,
		}
		if test.isLive {
			signature, ok := common.signPlaintextDirectMessage(
				{net.serverKey, ALICE, BOB, fields.original},
				"the newest",
				net.desktopKey,
			)
			assert(ok, "expected the message signed")
			summary.lastContent = strings.clone("the newest")
			summary.lastSignature = signature
			summary.lastSigner = common.MessageSigningKey_signer(net.desktopKey)
		} else {
			summary.lastDeleted, summary.lastDeletion = true, change.deletion
		}
		event := ClientTransportRuntimeEvent {
			kind     = .DirectConversationsReceived,
			serverID = SERVER,
		}
		append(&event.conversations, summary)
		State_applyRuntimeEvent(&net.reader, &event)
		ClientTransportRuntimeEvent_deinit(&event)
		if test.isLive {
			deliverChange(&net, .Direct, 70, change)
		}
		conversation := State_serverDirectCache(&net.reader, SERVER).conversations[0]
		text, _ := State_directPreviewText(&net.reader, SERVER, conversation)
		assert(
			text == test.expected,
			fmt.tprintf("%s: expected %q, got %q", test.what, test.expected, text),
		)
	}
}

// In an encrypted room the message cache remembers what was read before, so the date of what it
// does not have counts for nothing, and a removed device's delete is the server's word.
@(test)
testRemovedDevicesInEncryptedRoomsStayMarked :: proc(t: ^testing.T) {
	roomChainTestBegin(t)
	defer free_all(context.temp_allocator)
	pair := roomChainTestPair()
	defer roomChainTestPairDeinit(&pair)
	alice, bob := &pair.alice, &pair.bob
	account := testDeviceAccountOf(alice, ROOM_CHAIN_TEST_ALICE)
	laptop := TestDeviceAccount_add(&account, 1_500)
	both := TestDeviceAccount_list(account, 1_500)
	alice.config.device = {true, laptop.privateKey, laptop.key}
	State_ownListsLearn(alice, ROOM_CHAIN_TEST_SERVER, {both})
	TestDeviceAccount_remove(&account, laptop, REMOVED_AT)
	removal := TestDeviceAccount_list(account, REMOVED_AT)
	testApplyDeviceLists(bob, ROOM_CHAIN_TEST_SERVER, ROOM_CHAIN_TEST_ALICE, both, removal)

	roomChainTestSend(alice, "in the vault")
	distribution := roomChainTestLast(.KeyEnvelope)
	roomChainTestDeliverEnvelope(alice, distribution, 1)
	roomChainTestDeliverEnvelope(bob, distribution, 1)
	message := roomChainTestLast(.SealedMessage)
	page :: proc(state: ^State, message: common.StoredChatMessage) {
		event := ClientTransportRuntimeEvent {
			kind     = .RoomHistoryReceived,
			serverID = ROOM_CHAIN_TEST_SERVER,
			roomID   = ROOM_CHAIN_TEST_ROOM,
		}
		append(&event.messages, message)
		roomChainTestApply(state, &event)
	}
	sealed := make([]u8, len(message.request.bytes))
	copy(sealed, message.request.bytes)
	page(
		bob,
		{
			id = 100,
			roomId = ROOM_CHAIN_TEST_ROOM,
			senderId = ROOM_CHAIN_TEST_ALICE,
			senderNickname = strings.clone("alice"),
			timestamp = strings.clone(BEFORE),
			content = strings.clone(""),
			clientMessageId = message.request.clientMessageID,
			sealed = sealed,
		},
	)
	entry := roomChainTestEntry(bob, 100)
	assert(
		entry.security.protection == .Encrypted &&
		entry.content == "in the vault" &&
		entry.security.device == MARKED,
		fmt.tprintf("expected it opened and marked, got %v", entry^),
	)

	key, failure := State_messageSigningKey(alice, ROOM_CHAIN_TEST_SERVER)
	defer MessageSigningKey_wipe(&key)
	assert(failure == "", failure)
	fields := common.MessageChangeFields {
		serverIdentityPublicKey = pair.serverKey,
		conversationID          = ROOM_CHAIN_TEST_ROOM,
		senderUserID            = ROOM_CHAIN_TEST_ALICE,
		original                = testMessageClientID(101, 5),
	}
	signature, ok := common.signRoomMessageDelete(fields, key)
	assert(ok, "expected the delete signed")
	page(
		bob,
		{
			id = 101,
			roomId = ROOM_CHAIN_TEST_ROOM,
			senderId = ROOM_CHAIN_TEST_ALICE,
			senderNickname = strings.clone("alice"),
			timestamp = strings.clone(BEFORE),
			content = strings.clone(""),
			clientMessageId = fields.original,
			deleted = true,
			deletion = {
				deletedAt = strings.clone(BEFORE),
				signature = signature,
				signer = common.MessageSigningKey_signer(key),
			},
		},
	)
	entry = roomChainTestEntry(bob, 101)
	assert(
		entry.deleted && entry.edit.deleteStatus == .Server,
		fmt.tprintf("expected the server's word, got %v", entry.edit),
	)
}
