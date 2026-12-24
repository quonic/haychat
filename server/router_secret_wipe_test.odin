package server

import "../common"
import "core:fmt"
import "core:mem"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

// The router wipes what it decrypts and decodes before it frees it (#189): the payload
// openPacketForSession returns, and the invite code and reason of a ClientRegister. The tests
// run the router over an allocator that looks at every block given back to it.

// A pass-through allocator over the test's context allocator (so ownership and the leak check
// stay as they are) that looks at every block given back before passing it on: it counts the
// blocks that still hold one of the secrets, and the sized frees of zeroLength bytes that are
// all zero. A resize may move the block and free the old one, so it is looked at too.
@(private = "file")
SecretFreeRecorder :: struct {
	backing:           mem.Allocator,
	secrets:           []string,
	zeroLength:        int,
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
	if size == recorder.zeroLength {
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

@(private = "file")
secretFreeRecorderAllocator :: proc(recorder: ^SecretFreeRecorder) -> mem.Allocator {
	return mem.Allocator{procedure = secretFreeRecorderProc, data = recorder}
}

// A session on peerID with an active transport, registering or authenticated, and the
// client's side of it (the caller deinits it).
@(private = "file")
routerSecretWipeTestSession :: proc(
	h: ^RouterTestHarness,
	peerID: u32,
	registering: bool,
) -> common.TransportState {
	sessionID: common.SessionID
	sessionID[0] = u8(peerID)
	sharedSecret: common.SharedSecretBytes
	for i in 0 ..< len(sharedSecret) {
		sharedSecret[i] = u8(0x40 + i)
	}
	transcriptHash: common.FingerprintBytes
	clientKeys := common.deriveDirectionalTransportKeys(
		.Client,
		sessionID,
		{},
		sharedSecret,
		transcriptHash,
	)
	serverKeys := common.deriveDirectionalTransportKeys(
		.Server,
		sessionID,
		{},
		sharedSecret,
		transcriptHash,
	)
	defer common.DirectionalTransportKeys_wipe(&clientKeys)
	defer common.DirectionalTransportKeys_wipe(&serverKeys)
	client := common.TransportState_init(.Client)
	common.TransportState_activate(&client, sessionID, clientKeys, .Trusted)

	session := RouterPeerSession_init()
	common.TransportState_activate(&session.transport, sessionID, serverKeys, .Trusted)
	session.clientNickname = strings.clone("applicant")
	if registering {
		session.isRegistering = true
		session.registeringSince = time.tick_now()
	} else {
		session.isAuthenticated = true
		session.authenticatedUserID = 41
	}
	h.state.connectedPeers[peerID] = true
	MainRouterState_setPeerSession(&h.state, peerID, session)
	return client
}

// Seals payload as messageType for the session on peerID and hands it to the router as the
// network thread would.
@(private = "file")
routerSecretWipeTestReceive :: proc(
	h: ^RouterTestHarness,
	client: ^common.TransportState,
	peerID: u32,
	messageType: common.MessageType,
	payload: any,
	recorder: ^SecretFreeRecorder,
) {
	sealed, sealOK := common.sealPacketForSession(client, messageType, payload)
	assert(sealOK, fmt.tprintf("expected %v to seal", messageType))
	defer delete(sealed.payload)
	sealedBytes := routerEncodePacketBytes(sealed)
	defer delete(sealedBytes)
	recorder.backing = context.allocator
	context.allocator = secretFreeRecorderAllocator(recorder)
	MainRouterState_handleNetworkDataReceived(
		&h.pm,
		&h.state,
		NetworkDataReceived{peerId = peerID, channel = .Chat, data = sealedBytes},
	)
	// The deferred frees above pass through the recorder to the test's allocator.
}

// #189 acceptance: when MainRouterState_handleClientRegister returns, the invite code's decoded
// bytes are zero (and the reason's), and nothing it gave back held either; the database still
// gets the code's hash.
@(test)
testClientRegisterWipesTheDecodedInviteCode :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	client := routerSecretWipeTestSession(&h, 1, registering = true)
	defer common.TransportState_deinit(&client)
	code, ok := common.generateInviteCode()
	assert(ok, "expected a random code")
	text := common.formatInviteCode(code)
	defer common.wipeAndDeleteString(&text)
	reason := "a reason only the approvers should read"
	packet, buildOK := common.buildPacket(
		.ClientRegister,
		common.ClientRegisterRequest{inviteCode = text, reason = reason},
	)
	assert(buildOK, "expected ClientRegister to encode")
	defer delete(packet.payload)

	secrets := []string{text, reason}
	recorder := SecretFreeRecorder {
		backing    = context.allocator,
		secrets    = secrets,
		zeroLength = len(text),
	}
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		MainRouterState_handleClientRegister(&h.pm, &h.state, 1, packet.payload)
	}
	assert(
		recorder.freedZeroOfLength >= 1,
		fmt.tprintf(
			"expected the decoded %d-byte invite code freed as zeros, got %d such frees of %d",
			len(text),
			recorder.freedZeroOfLength,
			recorder.frees,
		),
	)
	assert(
		recorder.givenBackSecret == 0,
		fmt.tprintf(
			"expected no block given back holding the code or reason, got %d",
			recorder.givenBackSecret,
		),
	)

	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	register, registerOK := query.request.(common.DatabaseRegisterRequest)
	assert(
		registerOK &&
		register.hasCode &&
		register.codeHash == common.inviteCodeHash(code) &&
		register.reason == reason,
		fmt.tprintf("expected the sign-up with the code's hash, got %v", query.request),
	)
}

// #189: the payload openPacketForSession returns is wiped once its handler is done, through the
// registering session's dispatch (a whole ClientRegister) and the authenticated one's (a Ping,
// which no handler decodes, so only the opened payload holds the marker).
@(test)
testRouterWipesTheOpenedPayload :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	registering := routerSecretWipeTestSession(&h, 1, registering = true)
	defer common.TransportState_deinit(&registering)
	code, ok := common.generateInviteCode()
	assert(ok, "expected a random code")
	text := common.formatInviteCode(code)
	defer common.wipeAndDeleteString(&text)
	reason := "a sign-up reason sealed for the server"
	signUp := SecretFreeRecorder {
		secrets = []string{text, reason},
	}
	routerSecretWipeTestReceive(
		&h,
		&registering,
		1,
		.ClientRegister,
		common.ClientRegisterRequest{inviteCode = text, reason = reason},
		&signUp,
	)
	assert(signUp.frees > 0, "expected the dispatch to free through the recorder")
	assert(
		signUp.givenBackSecret == 0,
		fmt.tprintf(
			"expected no block given back holding the code or reason, got %d",
			signUp.givenBackSecret,
		),
	)
	query := routerPollDatabaseQuery(&h)
	defer IPC__database_query_request_deinit(query.request)
	_, registerOK := query.request.(common.DatabaseRegisterRequest)
	assert(registerOK, fmt.tprintf("expected the sign-up queued, got %v", query.request))

	authenticated := routerSecretWipeTestSession(&h, 2, registering = false)
	defer common.TransportState_deinit(&authenticated)
	marker := "opened payload marker 7f3a"
	ping := SecretFreeRecorder {
		secrets = []string{marker},
	}
	routerSecretWipeTestReceive(
		&h,
		&authenticated,
		2,
		.Ping,
		common.ClientRegisterRequest{reason = marker},
		&ping,
	)
	assert(ping.frees > 0, "expected the dispatch to free through the recorder")
	assert(
		ping.givenBackSecret == 0,
		fmt.tprintf(
			"expected the opened Ping payload wiped, %d blocks held it",
			ping.givenBackSecret,
		),
	)
	routerTestExpectNoNetworkMessage(&h, "a Ping")
	routerTestExpectNoDatabaseQuery(&h, "a Ping")
}

// #197: the text of a room message through the router: decoded from the sender's packet, handed
// to the database, and back from it to the members, with nothing given back that still held it.
@(test)
testRouterWipesTheTextOfMessages :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)

	senderKey: common.IdentityPrivateKeyBytes
	sender := routerCompleteHandshake(&h, 1, identityPrivateKeyOut = &senderKey)
	defer common.TransportState_deinit(&sender)
	session, sessionOK := MainRouterState_getPeerSession(&h.state, 1)
	assert(sessionOK, "expected the sender's session")
	marker := "said in this room only"
	// As long as a message may be (see the client's testRuntimeDispatchWipesTheTextOfMessages).
	line := "said in this room only. "
	text := strings.repeat(line, common.CHAT_MESSAGE_MAX_BYTES / len(line))
	defer delete(text)
	recorder := SecretFreeRecorder {
		secrets = []string{marker},
	}
	chat := routerTestSignedChat(&h, senderKey, 1, session.authenticatedUserID, text)
	routerSecretWipeTestReceive(&h, &sender, 1, .ClientChatMessage, chat, &recorder)
	assert(
		recorder.frees > 0 && recorder.givenBackSecret == 0,
		fmt.tprintf("expected the decoded text wiped, %d blocks held it", recorder.givenBackSecret),
	)

	query := routerPollDatabaseQuery(&h)
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		post, postOK := query.request.(common.DatabasePostRoomChatMessageRequest)
		assert(postOK && post.content == text, "expected the message handed to the database")
		stored := common.StoredChatMessage {
			id              = 17,
			senderId        = session.authenticatedUserID,
			senderNickname  = strings.clone("router-tester"),
			roomId          = 1,
			timestamp       = strings.clone("2026-07-14T00:00:00Z"),
			content         = strings.clone(post.content),
			clientMessageId = post.clientMessageId,
			signature       = post.signature,
		}
		IPC__database_query_request_deinit(query.request)
		readers := make([dynamic]int)
		append(&readers, session.authenticatedUserID)
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			query.request_id,
			{
				success = true,
				result = common.DatabasePostRoomChatMessageResult {
					isMember = true,
					storedMessage = stored,
					recipientUserIDs = readers,
				},
			},
		)
		send := routerPollNetworkSend(&h)
		delete(send.data)

		// The other requests and results that own a text, which the queues free by kind.
		direct := common.StoredDirectMessage {
			content = strings.clone(text),
			lastEdit = {content = strings.clone(text)},
		}
		directHistory := make([dynamic]common.StoredDirectMessage)
		append(&directHistory, direct)
		history := make([dynamic]common.StoredChatMessage)
		append(&history, common.StoredChatMessage{content = strings.clone(text)})
		conversations := make([dynamic]common.DirectConversationSummary)
		append(&conversations, common.DirectConversationSummary{lastContent = strings.clone(text)})
		IPC__database_query_request_deinit(
			common.DatabasePostDirectMessageRequest{content = strings.clone(text)},
		)
		IPC__database_query_request_deinit(
			common.DatabaseRegisterRequest{reason = strings.clone(text)},
		)
		results := []common.DatabaseQueryResult {
			common.DatabaseDirectHistoryResult{messages = directHistory},
			common.DatabaseRoomHistoryResult{messages = history},
			common.DatabaseDirectConversationListResult{conversations = conversations},
		}
		for result in results {
			IPC__database_query_response_deinit({success = true, result = result})
		}
	}
	assert(
		recorder.givenBackSecret == 0,
		fmt.tprintf(
			"expected no block given back with a message's text, got %d of %d",
			recorder.givenBackSecret,
			recorder.frees,
		),
	)
}

// #197: the statement parameters made from a text are wiped, whatever PostgreSQL says. Without a
// connection libpq answers every statement at once with no result, so no database is needed. A C
// string is freed without its size, which a SecretFreeRecorder cannot look at, so the statements
// run over an arena, where every block stays as it was when it was freed.
@(test)
testStatementsWipeTheTextInTheirParameters :: proc(t: ^testing.T) {
	_ = t
	text := "said in this room only"
	statements := [?]proc(text: string) -> common.DatabaseQueryResponse {
		proc(text: string) -> common.DatabaseQueryResponse {
			return databaseExecutePostRoomChatMessage(nil, {roomId = 1, content = text})
		},
		proc(text: string) -> common.DatabaseQueryResponse {
			return databaseExecutePostDirectMessage(nil, {recipientId = 3, content = text})
		},
		proc(text: string) -> common.DatabaseQueryResponse {
			return databaseExecuteMessageChange(nil, {action = .EditRoom, content = text})
		},
		proc(text: string) -> common.DatabaseQueryResponse {
			return databaseExecuteMessageChange(nil, {action = .EditDirect, content = text})
		},
		proc(text: string) -> common.DatabaseQueryResponse {
			return databaseExecuteRegister(nil, {nickname = "new", reason = text})
		},
	}
	// #267: a report's reason, and the key of the reported message as hex.
	reportKey: common.MessageKey
	for &b in reportKey {
		b = 0xab
	}
	keyHex := common.encodeBytesToHex(reportKey[:])
	defer delete(keyHex)
	buffer := make([]u8, 64 * 1024)
	defer delete(buffer)
	{
		arena: mem.Arena
		mem.arena_init(&arena, buffer)
		context.allocator = mem.arena_allocator(&arena)
		response := databaseExecuteReportMessage(
			nil,
			{kind = .Room, reporterId = 3, messageKey = reportKey, reason = text},
		)
		assert(
			!response.success && arena.offset > len(keyHex),
			"expected the report to fail without a connection",
		)
		assert(
			!strings.contains(string(buffer), text) && !strings.contains(string(buffer), keyHex),
			"expected the report to leave no copy of its reason and its key",
		)
	}
	for statement, index in statements {
		arena: mem.Arena
		mem.arena_init(&arena, buffer)
		context.allocator = mem.arena_allocator(&arena)
		response := statement(text)
		assert(
			!response.success && arena.offset > len(text),
			fmt.tprintf("expected statement %d to fail without a connection", index),
		)
		assert(
			!strings.contains(string(buffer), text),
			fmt.tprintf("expected statement %d to leave no copy of the text", index),
		)
	}
}

// #267: a report on its way through the router: the reported text, the reason and the key that
// opens the message, from the reporter's packet to the end of the database request, and in a
// page of reports on its way back to a handler.
@(test)
testRouterWipesWhatAReportDiscloses :: proc(t: ^testing.T) {
	_ = t
	sync.mutex_lock(&routerTestMutex)
	defer sync.mutex_unlock(&routerTestMutex)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	client := routerSecretWipeTestSession(&h, 1, false)
	defer common.TransportState_deinit(&client)

	session := &h.state.peerSessions[1]
	session.sessionID = session.transport.sessionID

	text, reason := "said in this room only", "why somebody minds it"
	key: common.MessageKey
	copy(key[:], "the key that opens this message!")
	recorder := SecretFreeRecorder {
		secrets = []string{text, reason, string(key[:])},
	}
	sealed := transmute([]u8)string("sealed bytes")
	routerSecretWipeTestReceive(
		&h,
		&client,
		1,
		.ClientReportMessage,
		common.ClientReportMessagePayload {
			kind = .Room,
			conversationId = 1,
			messageId = 700,
			originalClientMessageId = {0 = 1},
			clientMessageId = {0 = 1},
			messageKey = key,
			reason = reason,
			content = text,
			sealed = sealed,
		},
		&recorder,
	)
	query := routerPollDatabaseQuery(&h)
	report, reportOK := query.request.(common.DatabaseReportMessageRequest)
	assert(
		reportOK && report.messageKey == key && report.reason == reason && report.content == text,
		"expected the report handed to the database",
	)
	routerSecretWipeTestReceive(
		&h,
		&client,
		1,
		.ClientListMessageReports,
		common.ClientListMessageReportsPayload{},
		&recorder,
	)
	listed := routerPollDatabaseQuery(&h)
	{
		context.allocator = secretFreeRecorderAllocator(&recorder)
		IPC__database_query_request_deinit(query.request)
		entries := make([dynamic]common.MessageReportEntry, 3)
		for &entry in entries {
			entry.content = strings.clone(text)
			entry.reason = strings.clone(reason)
			entry.note = strings.clone(reason)
			entry.messageKey = key
		}
		MainRouterState_handleDatabaseResult(
			&h.pm,
			&h.state,
			listed.request_id,
			{success = true, result = common.DatabaseListMessageReportsResult{entries = entries}},
		)
		send := routerPollNetworkSend(&h)
		delete(send.data)
	}
	assert(
		recorder.frees > 0 && recorder.givenBackSecret == 0,
		fmt.tprintf(
			"expected no block given back with what a report discloses, got %d of %d",
			recorder.givenBackSecret,
			recorder.frees,
		),
	)
}
