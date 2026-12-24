#+feature dynamic-literals
package client

import "../common"
import "ui"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:testing"

// The client transport wipes what it decrypts and decodes before it frees it (#189): the
// payload openPacketForSession returns, and ServerInviteCreated's code. The test runs the
// transport over an allocator that looks at every block given back to it.

// A pass-through allocator over the test's context allocator (so ownership and the leak check
// stay as they are) that looks at every block given back before passing it on: it counts the
// blocks that still hold one of the secrets, and the sized frees of the first secret's length
// that are all zero. A resize may move the block and free the old one, so it is looked at too.
// The other wipe tests of this package (#197) use it as well.
SecretFreeRecorder :: struct {
	backing:           mem.Allocator,
	secrets:           []string,
	frees:             int,
	givenBackSecret:   int,
	freedZeroOfLength: int,
}

@(private = "file")
secretFreeRecorderLook :: proc(recorder: ^SecretFreeRecorder, memory: rawptr, size: int) {
	if memory == nil || size <= 0 {
		return
	}
	block := ([^]u8)(memory)[:size]
	for secret in recorder.secrets {
		if strings.contains(string(block), secret) {
			recorder.givenBackSecret += 1
			break
		}
	}
	if size == len(recorder.secrets[0]) {
		for b in block {
			if b != 0 {
				return
			}
		}
		recorder.freedZeroOfLength += 1
	}
}

@(private = "file")
secretFreeRecorderProc :: proc(
	allocatorData: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	oldMemory: rawptr,
	oldSize: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	recorder := (^SecretFreeRecorder)(allocatorData)
	#partial switch mode {
	case .Free:
		recorder.frees += 1
		secretFreeRecorderLook(recorder, oldMemory, oldSize)
	case .Resize, .Resize_Non_Zeroed:
		secretFreeRecorderLook(recorder, oldMemory, oldSize)
	}
	backing := recorder.backing
	return backing.procedure(backing.data, mode, size, alignment, oldMemory, oldSize, loc)
}

secretFreeRecorderAllocator :: proc(recorder: ^SecretFreeRecorder) -> mem.Allocator {
	return mem.Allocator{procedure = secretFreeRecorderProc, data = recorder}
}

// #189: a sealed ServerInviteCreated through the runtime dispatch. While the event holds the
// code, nothing given back held it (the opened payload and the decode's copies are wiped), and
// freeing the event gives the decoded code back as zeros.
@(test)
testRuntimeDispatchWipesTheOpenedPayloadAndInviteCode :: proc(t: ^testing.T) {
	server := testRoomAdminServer(1890)
	config := testConfigWithServers({server})
	defer Config_deinit(&config)
	transport, serverTransport, ok := buildEstablishedTransportPair(server, config)
	assert(ok, "expected transport pair setup to succeed")
	defer ClientServerTransport_deinit(&transport)
	defer common.TransportState_deinit(&serverTransport)

	code, codeOK := common.generateInviteCode()
	assert(codeOK, "expected a random code")
	text := common.formatInviteCode(code)
	defer common.wipeAndDeleteString(&text)
	sealed, sealOK := common.sealPacketForSession(
		&serverTransport,
		.ServerInviteCreated,
		common.ServerInviteCreatedPayload {
			invite = {id = 5, note = "for carol", maxUses = 1},
			code = text,
		},
	)
	assert(sealOK, "expected ServerInviteCreated to seal")
	defer delete(sealed.payload)
	packetBytes, bytesOK := common.marshalPacket(sealed)
	assert(bytesOK, "expected the sealed packet to marshal")
	defer delete(packetBytes)

	recorder := SecretFreeRecorder {
		backing = context.allocator,
		secrets = []string{text},
	}
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		event, eventOK := ClientServerTransport_handleRuntimePacketBytes(&transport, packetBytes)
		assert(
			eventOK && event.kind == .InviteCreated && event.inviteCode == text,
			fmt.tprintf("expected the created invite with its code, got %v", event.kind),
		)
		testing.expect(t, recorder.frees > 0, "expected the dispatch to free through the recorder")
		testing.expect(
			t,
			recorder.givenBackSecret == 0,
			fmt.tprintf(
				"expected the opened payload wiped, %d blocks given back held the code",
				recorder.givenBackSecret,
			),
		)
		zeroBefore := recorder.freedZeroOfLength
		ClientTransportRuntimeEvent_deinit(&event)
		testing.expect(
			t,
			recorder.freedZeroOfLength > zeroBefore,
			"expected the event's decoded code freed as zeros",
		)
	}
	testing.expect(
		t,
		recorder.givenBackSecret == 0,
		fmt.tprintf(
			"expected no block given back holding the code, got %d",
			recorder.givenBackSecret,
		),
	)
}

// Expects that no block given back to recorder still held a secret, and that some were given back.
secretFreeRecorderExpectWiped :: proc(recorder: SecretFreeRecorder, what: string) {
	assert(recorder.frees > 0, fmt.tprintf("expected %s to free through the recorder", what))
	assert(
		recorder.givenBackSecret == 0,
		fmt.tprintf(
			"expected %s to give back no block with the secret, got %d of %d",
			what,
			recorder.givenBackSecret,
			recorder.frees,
		),
	)
}

// #197: a message's text from the packet to the end of its event, for every message that
// carries one, as long as a message may be. cbor.unmarshal writes a string of up to 4 KiB at
// once, into a block it has made large enough, so these payloads need no unmarshalSecretPayload;
// this test fails should that change.
@(test)
testRuntimeDispatchWipesTheTextOfMessages :: proc(t: ^testing.T) {
	_ = t
	server := testRoomAdminServer(1970)
	config := testConfigWithServers({server})
	defer Config_deinit(&config)
	transport, serverTransport, ok := buildEstablishedTransportPair(server, config)
	assert(ok, "expected transport pair setup to succeed")
	defer ClientServerTransport_deinit(&transport)
	defer common.TransportState_deinit(&serverTransport)

	marker := "a line only its readers should see. "
	text := strings.repeat(marker, common.CHAT_MESSAGE_MAX_BYTES / len(marker))
	defer delete(text)
	stored := [dynamic]common.StoredChatMessage{{id = 1, senderId = 2, content = text}}
	defer delete(stored)
	stored[0].lastEdit = {
		id      = 3,
		content = text,
	}
	direct := [dynamic]common.StoredDirectMessage{{id = 1, senderId = 2, content = text}}
	defer delete(direct)
	conversations := [dynamic]common.DirectConversationSummary{{peerUserId = 2, lastContent = text}}
	defer delete(conversations)
	edits := [dynamic]common.MessageEdit{{id = 3, content = text}}
	defer delete(edits)
	Case :: struct {
		messageType: common.MessageType,
		payload:     any,
		kind:        ClientTransportRuntimeEventKind,
	}
	chat := common.ServerChatMessagePayload {
		id       = 1,
		senderId = 2,
		roomId   = 1,
		content  = text,
	}
	history := common.ServerRoomHistoryPayload {
		roomId   = 1,
		messages = stored,
	}
	directMessage := common.ServerDirectMessagePayload {
		id          = 1,
		senderId    = 2,
		recipientId = 3,
		content     = text,
	}
	directHistory := common.ServerDirectHistoryPayload {
		peerUserId = 2,
		messages   = direct,
	}
	list := common.ServerDirectConversationsPayload {
		conversations = conversations,
	}
	roomEdit := common.ServerRoomMessageEditedPayload {
		roomId    = 1,
		messageId = 1,
		senderId  = 2,
		editCount = 1,
		edit      = {id = 3, content = text},
	}
	directEdit := common.ServerDirectMessageEditedPayload {
		messageId   = 1,
		senderId    = 2,
		recipientId = 3,
		editCount   = 1,
		edit        = {id = 3, content = text},
	}
	editList := common.ServerMessageEditsPayload {
		kind           = .Room,
		conversationId = 1,
		messageId      = 1,
		edits          = edits,
	}
	cases := []Case {
		{.ServerChatMessage, chat, .RoomChatReceived},
		{.ServerRoomHistory, history, .RoomHistoryReceived},
		{.ServerDirectMessage, directMessage, .DirectMessageReceived},
		{.ServerDirectHistory, directHistory, .DirectHistoryReceived},
		{.ServerDirectConversations, list, .DirectConversationsReceived},
		{.ServerRoomMessageEdited, roomEdit, .MessageEdited},
		{.ServerDirectMessageEdited, directEdit, .MessageEdited},
		{.ServerMessageEdits, editList, .MessageEditsReceived},
	}
	for testCase in cases {
		sealed, sealOK := common.sealPacketForSession(
			&serverTransport,
			testCase.messageType,
			testCase.payload,
		)
		assert(sealOK, fmt.tprintf("expected %v to seal", testCase.messageType))
		defer delete(sealed.payload)
		packetBytes, bytesOK := common.marshalPacket(sealed)
		assert(bytesOK, "expected the sealed packet to marshal")
		defer delete(packetBytes)
		recorder := SecretFreeRecorder {
			backing = context.allocator,
			secrets = []string{marker},
		}
		{
			context.allocator = secretFreeRecorderAllocator(&recorder)
			event, eventOK := ClientServerTransport_handleRuntimePacketBytes(
				&transport,
				packetBytes,
			)
			assert(
				eventOK && event.kind == testCase.kind,
				fmt.tprintf(
					"expected %v from %v, got %v (%s)",
					testCase.kind,
					testCase.messageType,
					event.kind,
					event.message,
				),
			)
			ClientTransportRuntimeEvent_deinit(&event)
		}
		secretFreeRecorderExpectWiped(recorder, fmt.tprintf("%v", testCase.messageType))
	}
}

// #197: typing, pasting and deleting in a text field grows and shrinks the buffer; what its
// owner wipes at the end is then the only copy left.
@(test)
testTypedTextLeavesNoCopyBehind :: proc(t: ^testing.T) {
	_ = t
	recorder := SecretFreeRecorder {
		backing = context.allocator,
		secrets = []string{"HAYCODE7"},
	}
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		form: SignUpForm
		edit: ui.TextEditState
		for _ in 0 ..< 60 {
			ui.TextEdit_insert(&edit, &form.code, "HAYCODE7-", 0)
		}
		// Select all but the first group and delete: the bytes behind the new end are gone too.
		edit.anchor = 9
		edit.caret = len(form.code)
		assert(ui.TextEdit_deleteSelection(&edit, &form.code), "expected the selection deleted")
		whole := raw_data(form.code)[:cap(form.code)]
		assert(
			strings.count(string(whole), "HAYCODE7") == 1,
			"expected the deleted text wiped from the buffer",
		)
		// A word deleted backwards, and one forwards.
		ui.TextEdit_insert(&edit, &form.code, " HAYCODE7", 0)
		assert(ui.TextEdit_deleteBackward(&edit, &form.code, true), "expected a word deleted")
		edit.caret = 0
		edit.anchor = 0
		assert(ui.TextEdit_deleteForward(&edit, &form.code, true), "expected a word deleted")
		whole = raw_data(form.code)[:cap(form.code)]
		assert(
			!strings.contains(string(whole), "HAYCODE7"),
			"expected no deleted word left in the buffer",
		)
		ui.TextEdit_insert(&edit, &form.reason, "HAYCODE7", 0)
		SignUpForm_deinit(&form)
	}
	secretFreeRecorderExpectWiped(recorder, "the sign-up form")
}

// #197: arrays that hold chain keys in place, and the encoded files that hold keys, leave no
// copy when they grow, shrink or are freed.
@(test)
testChainAndProfileKeysLeaveNoCopyBehind :: proc(t: ^testing.T) {
	_ = t
	key: common.ChainKey
	for &b, index in key {
		b = u8(0x81 + index)
	}
	keyText := common.encodeBytesToHex(key[:])
	defer delete(keyText)
	recorder := SecretFreeRecorder {
		backing = context.allocator,
		secrets = []string{string(key[:]), keyText},
	}
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		store := KeyStore {
			loaded   = true,
			writable = true,
		}
		for index in 1 ..= 40 {
			added := KeyStore_addRoomChain(
				&store,
				{roomID = index, epoch = 1, senderUserID = 2, chainKey = key},
			)
			assert(added, "expected the chain kept")
		}
		assert(KeyStore_removeRoomChain(&store, 3, 1, 2, {}), "expected the chain dropped")
		tail := ([^]u8)(raw_data(store.roomChains)[len(store.roomChains):])
		assert(
			!strings.contains(string(tail[:size_of(KeyStoreRoomChain)]), string(key[:])),
			"expected the copy behind the array's new end wiped",
		)
		data, encodeOK := keyStoreEncode(store)
		assert(
			encodeOK && strings.contains(string(data), keyText),
			"expected the store's file with the chain keys",
		)
		common.wipeAndDeleteBytes(&data)
		KeyStore_deinit(&store)

		state: State
		for roomID in 1 ..= 20 {
			room := State_roomChainRoom(&state, 1, roomID)
			room.sending.startKey = key
			room.sending.currentKey = key
			room.hasSending = true
		}
		State_roomChainsDeinit(&state)
		testUploadsLeaveNoKeyBehind(common.AttachmentFileKey(key))

		config := Config {
			private_key            = strings.clone(keyText),
			encryption_private_key = strings.clone(keyText),
			encryption_kem_seed    = strings.clone(keyText),
		}
		configData, configErr := marshalSecretJSON(config)
		assert(
			configErr == nil && strings.contains(string(configData), keyText),
			"expected the config's JSON with its keys",
		)
		common.wipeAndDeleteBytes(&configData)
		Config_deinit(&config)
	}
	secretFreeRecorderExpectWiped(recorder, "the key store, the chains, uploads and the config")
}

// #142: a picture's bytes are a decrypted file. Those in memory are wiped when they go, and so are
// those that come for a picture nobody waits for any more.
@(test)
testPicturesLeaveNoCopyBehind :: proc(t: ^testing.T) {
	_ = t
	secret := "HAYCHAT-PICTURE-BYTES"
	recorder := SecretFreeRecorder {
		backing = context.allocator,
		secrets = []string{secret},
	}
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		state := testStateWithServers({testRoomAdminServer(1972)})
		for id in 1 ..= 9 {
			append(
				&state.pictures.loads,
				PictureLoad{ref = {serverID = 1972}, status = .Loading, transferID = id},
			)
		}
		for id in 1 ..= 10 {
			event := ClientTransferEvent {
				kind     = .Done,
				serverID = 1972,
				id       = id,
				toMemory = true,
				data     = transmute([]u8)strings.clone(secret),
			}
			State_pictureTransferEvent(&state, &event)
			ClientTransferEvent_deinit(&event)
		}
		loaded := state.pictures.loads[0]
		assert(string(loaded.data) == secret, "expected the picture's bytes in memory")
		State_pollPictures(&state, {}) // no message has these files
		assert(len(state.pictures.loads) == 0, "expected the pictures dropped")
		append(
			&state.pictures.loads,
			PictureLoad{data = transmute([]u8)strings.clone(secret), status = .Loaded},
		)
		State_deinit(&state)
	}
	secretFreeRecorderExpectWiped(recorder, "the pictures")
	assert(recorder.freedZeroOfLength >= 11, "expected every picture's bytes given back as zeros")
}

// Finished uploads grow and go, by each of the four ways an upload goes, and the last one's key
// is not left behind the array's new end.
@(private = "file")
testUploadsLeaveNoKeyBehind :: proc(key: common.AttachmentFileKey) {
	SERVER_ID :: 1971
	removals := [?]proc(state: ^State, blobId: common.AttachmentBlobID) {
		proc(state: ^State, blobId: common.AttachmentBlobID) {
			State_attachmentsNoteBound(state, SERVER_ID, {{blobId = blobId}})
		},
		proc(state: ^State, blobId: common.AttachmentBlobID) {
			State_forgetUploadedAttachment(state, SERVER_ID, blobId)
		},
		proc(state: ^State, blobId: common.AttachmentBlobID) {
			State_attachmentsForgetServer(state, SERVER_ID)
		},
		proc(state: ^State, blobId: common.AttachmentBlobID) {
			State_attachmentRemoved(state, SERVER_ID, {blobId = blobId})
		},
	}
	state := testStateWithServers({testRoomAdminServer(SERVER_ID)})
	defer State_deinit(&state)
	for remove, way in removals {
		for id in 1 ..= 12 {
			common.appendWiping(
				&state.attachmentUploads,
				UploadedAttachment {
					serverID = id == 1 ? SERVER_ID : SERVER_ID + 1,
					blobId = {0 = u8(id)},
					key = key,
				},
			)
		}
		remove(&state, {0 = 1})
		uploads := state.attachmentUploads
		assert(
			len(uploads) == 11 && uploads[10].blobId[0] == 12 && uploads[10].key == key,
			fmt.tprintf("expected only the first upload gone by way %d", way),
		)
		assert(
			raw_data(uploads)[11].key == {},
			fmt.tprintf("expected no key behind the uploads' new end, way %d", way),
		)
		State_attachmentsDeinit(&state)
	}
}
