package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// Message reports (protocol 48, #267) against a migrated schema of their own
// (HAYCHAT_DATABASE_SQL_TEST=1): who may report which version, what the report keeps, who lists,
// closes and downloads, and what the retention pass and deleted accounts take with them.

// An account with real keys that the database knows, so its messages verify and open.
ReportTestAccount :: struct {
	id:         int,
	privateKey: common.IdentityPrivateKeyBytes,
	publicKey:  common.IdentityPublicKeyBytes,
	keys:       ServerTestKeys,
}

ReportTestWorld :: struct {
	conn:      pg.Conn,
	serverKey: common.IdentityPublicKeyBytes,
}

reportTestWorld :: proc(t: ^testing.T, label: string) -> ReportTestWorld {
	_, serverKey, ok := common.generateIdentityKeyPair()
	assert(ok, "expected a server key")
	return ReportTestWorld{conn = databaseAdminTestOpen(t, label), serverKey = serverKey}
}

reportTestAccount :: proc(
	world: ReportTestWorld,
	nickname: string,
	rooms: []int = nil,
	admin := false,
) -> ReportTestAccount {
	account := ReportTestAccount {
		id = databaseAdminTestUser(world.conn, nickname),
	}
	ok: bool
	account.privateKey, account.publicKey, ok = common.generateIdentityKeyPair()
	assert(ok, "expected an identity key")
	account.keys = serverTestKeys()
	reportTestExec(
		world,
		"UPDATE users SET public_key = decode('%s', 'hex') WHERE id = %d",
		reportTestHex(account.publicKey[:]),
		account.id,
	)
	databaseTestPublishKeys(world.conn, account.id, account.keys)
	for room in rooms {
		reportTestJoin(world, room, account.id)
	}
	if admin {
		databaseAdminTestGrant(world.conn, account.id)
	}
	return account
}

reportTestHex :: proc(bytes: []u8) -> string {
	hex := common.encodeBytesToHex(bytes)
	defer delete(hex)
	return strings.clone(hex, context.temp_allocator)
}

reportTestExec :: proc(world: ReportTestWorld, query: string, args: ..any) {
	text := fmt.tprintf(query, ..args)
	databaseDefaultRoomTestExec(world.conn, text, text)
}

reportTestInt :: proc(world: ReportTestWorld, query: string, args: ..any) -> int {
	text := fmt.tprintf(query, ..args)
	value := databaseAdminTestValue(world.conn, text)
	number, ok := databaseParseTestInt(value)
	assert(ok || value == "0", fmt.tprintf("expected a number from %s, got %q", text, value))
	return number
}

reportTestRoom :: proc(
	world: ReportTestWorld,
	name: string,
	history := 2,
	encrypted := false,
) -> int {
	return reportTestInt(
		world,
		"INSERT INTO rooms (name, access, history_visibility, encrypted, log_version) " +
		"VALUES ('%s', 2, %d, %v, %d) RETURNING id::text",
		name,
		history,
		encrypted,
		encrypted ? 1 : 0,
	)
}

@(private = "file")
reportTestJoin :: proc(world: ReportTestWorld, room, user: int) {
	reportTestExec(
		world,
		"INSERT INTO room_members (room_id, user_id, joined_at) " +
		"VALUES (%d, %d, now() - interval '1 hour')",
		room,
		user,
	)
}

@(private = "file")
reportTestLeave :: proc(world: ReportTestWorld, room, user: int) {
	reportTestExec(
		world,
		"DELETE FROM room_members WHERE room_id = %d AND user_id = %d",
		room,
		user,
	)
}

// A role with Manage messages in room, given to user. Returns the role.
reportTestModerates :: proc(world: ReportTestWorld, room, user: int) -> int {
	role := reportTestInt(
		world,
		"INSERT INTO server_roles (name) VALUES ('mods-%d-%d') RETURNING id::text",
		room,
		user,
	)
	reportTestExec(
		world,
		"INSERT INTO room_role_permissions (room_id, role_id, permissions) VALUES (%d, %d, %d); " +
		"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d)",
		room,
		role,
		common.roomPermissionsMask({.ManageMessages}),
		user,
		role,
	)
	return role
}

// One signed version of a message as its reader has it, and how to report it.
ReportTestMessage :: struct {
	kind:           common.MessageEditsKind,
	conversationID: int, // as the reporter names it
	messageID:      int,
	original:       common.ClientMessageID,
	version:        common.ClientMessageID,
	content:        string,
	signature:      common.SignatureBytes,
	sealed:         []u8,
	signer:         common.MessageSigner,
	key:            common.MessageKey,
}

reportTestPostRoom :: proc(
	world: ReportTestWorld,
	room: int,
	sender: ReportTestAccount,
	content: string,
) -> ReportTestMessage {
	request := databaseTestPlainRoomPost(room, sender.id, content)
	signature, ok := common.signPlaintextRoomMessage(
		common.PlaintextRoomMessageFields {
			serverIdentityPublicKey = world.serverKey,
			roomID = room,
			senderUserID = sender.id,
			clientMessageID = request.clientMessageId,
		},
		content,
		serverTestSigningKey(sender.privateKey),
	)
	assert(ok, "expected the message signed")
	request.signature = signature
	request = serverTestSignedBy(request, sender.privateKey)
	return ReportTestMessage {
		signer = request.signer,
		kind = .Room,
		conversationID = room,
		messageID = reportTestStoreRoom(world, request),
		original = request.clientMessageId,
		version = request.clientMessageId,
		content = content,
		signature = signature,
	}
}

@(private = "file")
reportTestStoreRoom :: proc(
	world: ReportTestWorld,
	request: common.DatabasePostRoomChatMessageRequest,
) -> int {
	request := request
	if len(request.sealed) > 0 {
		request = databaseTestOnChain(world.conn, request)
	}
	response := databaseExecuteRequest(world.conn, request)
	defer IPC__database_query_response_deinit(response)
	posted, ok := response.result.(common.DatabasePostRoomChatMessageResult)
	assert(
		response.success && ok && posted.storedMessage.id > 0,
		fmt.tprintf("expected the message stored: %s %v", response.message, posted),
	)
	return posted.storedMessage.id
}

@(private = "file")
reportTestSealRoom :: proc(
	world: ReportTestWorld,
	room: int,
	sender: ReportTestAccount,
	content: string,
	id: common.ClientMessageID,
	index: int,
	original: Maybe(common.ClientMessageID) = nil,
) -> (
	sealed: []u8,
	key: common.MessageKey,
	chainID: common.ChainID,
) {
	assert(common.generateRandomBytes(key[:]), "expected a message key")
	chainID[0] = 7
	chainID[1] = u8(sender.id)
	plaintext: [common.DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	length, ok := common.encodeSealedMessagePlaintext(content, nil, plaintext[:], original)
	assert(ok, "expected the plaintext to encode")
	buffer := make([]u8, common.SEALED_ROOM_MESSAGE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealRoomMessage(
		common.RoomMessageContext {
			serverIdentityPublicKey = world.serverKey,
			roomID = room,
			senderUserID = sender.id,
			clientMessageID = id,
		},
		common.RoomMessageHeader{epoch = 1, chainID = chainID, index = u32(index)},
		key,
		plaintext[:length],
		serverTestSigningKey(sender.privateKey),
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	return buffer[:n], key, chainID
}

@(private = "file")
reportTestPostSealedRoom :: proc(
	world: ReportTestWorld,
	room: int,
	sender: ReportTestAccount,
	content: string,
	index: int,
) -> ReportTestMessage {
	id := databaseTestClientMessageID()
	sealed, key, chainID := reportTestSealRoom(world, room, sender, content, id, index)
	messageID := reportTestStoreRoom(
		world,
		serverTestSignedBy(
			common.DatabasePostRoomChatMessageRequest {
				roomId = room,
				senderId = sender.id,
				clientMessageId = id,
				sealed = sealed,
				epoch = 1,
				chainId = chainID,
				chainIndex = index,
			},
			sender.privateKey,
		),
	)
	return ReportTestMessage {
		signer = serverTestSigner(sender.privateKey),
		kind = .Room,
		conversationID = room,
		messageID = messageID,
		original = id,
		version = id,
		sealed = sealed,
		key = key,
	}
}

@(private = "file")
reportTestDirectFields :: proc(
	world: ReportTestWorld,
	sender, recipient: ReportTestAccount,
	id: common.ClientMessageID,
) -> common.DirectMessageAADFields {
	return common.DirectMessageAADFields {
		serverIdentityPublicKey = world.serverKey,
		senderUserID = sender.id,
		recipientUserID = recipient.id,
		senderIdentityPublicKey = sender.publicKey,
		recipientIdentityPublicKey = recipient.publicKey,
		clientMessageID = id,
	}
}

// The key that opens envelope, as the recipient's client discloses it.
@(private = "file")
reportTestDirectKey :: proc(
	world: ReportTestWorld,
	sender, recipient: ReportTestAccount,
	id: common.ClientMessageID,
	envelope: []u8,
	signedByDevice := true, // false for a message from before protocol 54
) -> (
	key: common.MessageKey,
) {
	signer: Maybe(common.VerifyingKey)
	if signedByDevice {
		device, deviceOK := common.messageSignerKeyOfDevice(
			serverTestSigner(sender.privateKey),
			sender.publicKey,
			common.DevicePublicKeyBytes(sender.publicKey),
		)
		assert(deviceOK, "expected the sender's device to have the signer's tag")
		signer = device
	}
	opened, err := common.openDirectMessage(
		envelope,
		reportTestDirectFields(world, sender, recipient, id),
		recipient.id,
		recipient.keys.encryption,
		context.temp_allocator,
		recipient.keys.kemDecapsulation,
		&key,
		signer = signer,
	)
	assert(err == .None, fmt.tprintf("expected the recipient to open the message, got %v", err))
	common.SealedDirectMessagePlaintext_deinit(&opened, context.temp_allocator)
	return
}

@(private = "file")
reportTestSealDirect :: proc(
	world: ReportTestWorld,
	sender, recipient: ReportTestAccount,
	content: string,
	id: common.ClientMessageID,
	original: Maybe(common.ClientMessageID) = nil,
) -> []u8 {
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealDirectMessage(
		reportTestDirectFields(world, sender, recipient, id),
		content,
		{
			{sender.id, sender.keys.encryption.publicKey, sender.keys.kemEncapsulation},
			{recipient.id, recipient.keys.encryption.publicKey, recipient.keys.kemEncapsulation},
		},
		serverTestSigningKey(sender.privateKey),
		buffer,
		replaces = original,
	)
	assert(err == .None, fmt.tprintf("expected the envelope to seal, got %v", err))
	return buffer[:n]
}

// A direct message from sender, plaintext or sealed, as recipient has it.
reportTestPostDirect :: proc(
	world: ReportTestWorld,
	sender, recipient: ReportTestAccount,
	content: string,
	sealed := false,
) -> ReportTestMessage {
	id := databaseTestClientMessageID()
	message := ReportTestMessage {
		signer         = serverTestSigner(sender.privateKey),
		kind           = .Direct,
		conversationID = sender.id,
		original       = id,
		version        = id,
	}
	request := common.DatabasePostDirectMessageRequest {
		senderId                = sender.id,
		recipientId             = recipient.id,
		clientMessageId         = id,
		serverIdentityPublicKey = world.serverKey,
		senderIdentityPublicKey = sender.publicKey,
	}
	request = serverTestSignedBy(request, sender.privateKey)
	if sealed {
		request.envelope = reportTestSealDirect(world, sender, recipient, content, id)
		evidence, evidenceOK := common.directMessageEvidence(request.envelope)
		assert(evidenceOK, "expected evidence")
		message.sealed = evidence
		message.key = reportTestDirectKey(world, sender, recipient, id, request.envelope)
	} else {
		signature, ok := common.signPlaintextDirectMessage(
			common.PlaintextDirectMessageFields {
				serverIdentityPublicKey = world.serverKey,
				senderUserID = sender.id,
				recipientUserID = recipient.id,
				clientMessageID = id,
			},
			content,
			serverTestSigningKey(sender.privateKey),
		)
		assert(ok, "expected the message signed")
		request.content = content
		request.signature = signature
		message.content = content
		message.signature = signature
	}
	response := databaseExecuteRequest(world.conn, request)
	defer IPC__database_query_response_deinit(response)
	posted, ok := response.result.(common.DatabasePostDirectMessageResult)
	assert(
		response.success && ok && posted.outcome == .Stored,
		fmt.tprintf("expected the direct message stored: %s %v", response.message, posted.outcome),
	)
	message.messageID = posted.storedMessage.id
	return message
}

@(private = "file")
reportTestChange :: proc(
	world: ReportTestWorld,
	request: common.DatabaseMessageChangeRequest,
) {
	request := request
	request.serverIdentityPublicKey = world.serverKey
	response := databaseExecuteRequest(world.conn, request)
	defer IPC__database_query_response_deinit(response)
	changed, ok := response.result.(common.DatabaseMessageChangeResult)
	assert(
		response.success && ok && changed.outcome == .Applied,
		fmt.tprintf("expected %v applied: %s %v", request.action, response.message, changed.outcome),
	)
}

// The sender's edit of message to content. For a sealed one index is its chain index.
reportTestEdit :: proc(
	world: ReportTestWorld,
	message: ReportTestMessage,
	sender: ReportTestAccount,
	recipient: ReportTestAccount,
	content: string,
	index := 0,
) -> ReportTestMessage {
	edited := message
	edited.version = databaseTestClientMessageID()
	edited.content = ""
	edited.signature = {}
	edited.sealed = nil
	request := common.DatabaseMessageChangeRequest {
		action                  = message.kind == .Room ? .EditRoom : .EditDirect,
		actorUserId             = sender.id,
		roomId                  = message.kind == .Room ? message.conversationID : 0,
		peerUserId              = message.kind == .Room ? 0 : recipient.id,
		messageId               = message.messageID,
		originalClientMessageId = message.original,
		clientMessageId         = edited.version,
		senderIdentityPublicKey = sender.publicKey,
	}
	request = serverTestSignedBy(request, sender.privateKey)
	signingKey := serverTestSigningKey(sender.privateKey)
	switch {
	case message.sealed == nil:
		fields := common.MessageChangeFields {
			serverIdentityPublicKey = world.serverKey,
			conversationID          = message.kind == .Room ? message.conversationID : recipient.id,
			senderUserID            = sender.id,
			original                = message.original,
			edit                    = edited.version,
		}
		ok: bool
		if message.kind == .Room {
			edited.signature, ok = common.signRoomMessageEdit(fields, content, signingKey)
		} else {
			edited.signature, ok = common.signDirectMessageEdit(fields, content, signingKey)
		}
		assert(ok, "expected the edit signed")
		edited.content = content
		request.content = content
		request.signature = edited.signature
	case message.kind == .Room:
		sealed, key, chainID := reportTestSealRoom(
			world,
			message.conversationID,
			sender,
			content,
			edited.version,
			index,
			message.original,
		)
		edited.sealed = sealed
		edited.key = key
		request.sealed = sealed
		request.epoch = 1
		request.chainId = chainID
		request.chainIndex = index
	case:
		envelope := reportTestSealDirect(
			world,
			sender,
			recipient,
			content,
			edited.version,
			message.original,
		)
		evidence, _ := common.directMessageEvidence(envelope)
		edited.sealed = evidence
		edited.key = reportTestDirectKey(world, sender, recipient, edited.version, envelope)
		request.sealed = envelope
	}
	reportTestChange(world, request)
	return edited
}

reportTestDelete :: proc(
	world: ReportTestWorld,
	message: ReportTestMessage,
	sender: ReportTestAccount,
	recipient := 0,
) {
	reportTestChange(
		world,
		common.DatabaseMessageChangeRequest {
			action = message.kind == .Room ? .DeleteRoom : .DeleteDirect,
			actorUserId = sender.id,
			roomId = message.kind == .Room ? message.conversationID : 0,
			peerUserId = recipient,
			messageId = message.messageID,
			originalClientMessageId = message.original,
			signature = DATABASE_TEST_SIGNATURE,
		},
	)
}

// What filing answered, the handlers as "id,id" in the temp allocator.
ReportTestFiled :: struct {
	status:   common.MessageReportStatus,
	id:       int,
	handlers: string,
}

@(private = "file")
reportTestFile :: proc(
	world: ReportTestWorld,
	message: ReportTestMessage,
	reporter: int,
	reason := "",
) -> ReportTestFiled {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseReportMessageRequest {
			reporterId = reporter,
			kind = message.kind,
			conversationId = message.conversationID,
			messageId = message.messageID,
			originalClientMessageId = message.original,
			clientMessageId = message.version,
			messageKey = message.key,
			reason = reason,
			content = message.content,
			signature = message.signature,
			sealed = message.sealed,
			signer = message.signer,
			serverIdentityPublicKey = world.serverKey,
		},
	)
	defer IPC__database_query_response_deinit(response)
	filed, ok := response.result.(common.DatabaseReportMessageResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the report statement to run: %s", response.message),
	)
	return {filed.status, filed.reportId, reportTestIDs(filed.handlerUserIds[:])}
}

@(private = "file")
reportTestIDs :: proc(ids: []int) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for id, index in ids {
		if index > 0 {
			strings.write_byte(&builder, ',')
		}
		strings.write_int(&builder, id)
	}
	return strings.to_string(builder)
}

reportTestExpect :: proc(
	world: ReportTestWorld,
	message: ReportTestMessage,
	reporter: int,
	status: common.MessageReportStatus,
	what: string,
	loc := #caller_location,
) -> ReportTestFiled {
	filed := reportTestFile(world, message, reporter)
	assert(
		filed.status == status,
		fmt.tprintf("%s: expected %v, got %v", what, status, filed.status),
		loc,
	)
	assert(
		(filed.id > 0) == (status == .Filed),
		fmt.tprintf("%s: got report ID %d", what, filed.id),
		loc,
	)
	return filed
}

// Runs a list; the caller frees the response.
reportTestList :: proc(
	world: ReportTestWorld,
	actor: int,
	closed := false,
	beforeID := 0,
	countOnly := false,
) -> (
	common.DatabaseQueryResponse,
	common.DatabaseListMessageReportsResult,
) {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseListMessageReportsRequest {
			actorUserId = actor,
			closed = closed,
			beforeId = beforeID,
			countOnly = countOnly,
		},
	)
	listed, ok := response.result.(common.DatabaseListMessageReportsResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the list statement to run: %s", response.message),
	)
	return response, listed
}

// The IDs actor lists, "open count:id,id".
@(private = "file")
reportTestListed :: proc(world: ReportTestWorld, actor: int, closed := false) -> string {
	response, listed := reportTestList(world, actor, closed)
	defer IPC__database_query_response_deinit(response)
	ids := make([dynamic]int, context.temp_allocator)
	for entry in listed.entries {
		append(&ids, entry.id)
	}
	return fmt.tprintf("%d:%s", listed.openCount, reportTestIDs(ids[:]))
}

@(private = "file")
reportTestExpectListed :: proc(
	world: ReportTestWorld,
	actor: int,
	expected: string,
	what: string,
	closed := false,
	loc := #caller_location,
) {
	got := reportTestListed(world, actor, closed)
	assert(got == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, got), loc)
}

@(private = "file")
reportTestClose :: proc(
	world: ReportTestWorld,
	actor, reportID: int,
	note := "",
) -> (
	outcome: common.MessageReportCloseOutcome,
	handlers: string,
) {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseCloseMessageReportRequest {
			actorUserId = actor,
			reportId = reportID,
			note = note,
		},
	)
	defer IPC__database_query_response_deinit(response)
	closed, ok := response.result.(common.DatabaseCloseMessageReportResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the close statement to run: %s", response.message),
	)
	assert(
		closed.outcome != .Applied || len(closed.closedAt) > 0 && closed.note == note,
		"expected a closed report's time and note",
	)
	return closed.outcome, reportTestIDs(closed.handlerUserIds[:])
}

// The only report actor lists, checked with the sender's real key: its verdict must be expected.
@(private = "file")
reportTestExpectEvidence :: proc(
	world: ReportTestWorld,
	actor: int,
	sender: ReportTestAccount,
	message: ReportTestMessage,
	expected: common.MessageReportVerdict,
	what: string,
	deleted := false,
	loc := #caller_location,
) {
	response, listed := reportTestList(world, actor)
	defer IPC__database_query_response_deinit(response)
	assert(
		len(listed.entries) > 0,
		fmt.tprintf("%s: expected a report", what),
		loc,
	)
	entry := listed.entries[0]
	assert(common.messageReportEntryIsValid(entry), fmt.tprintf("%s: %v", what, entry), loc)
	assert(
		string(entry.sealed) == string(message.sealed) &&
		entry.content == message.content &&
		entry.signature == message.signature &&
		entry.signer == message.signer &&
		entry.messageKey == message.key &&
		entry.clientMessageId == message.version &&
		entry.originalClientMessageId == message.original &&
		entry.messageId == message.messageID,
		fmt.tprintf("%s: expected the reported version's own bytes, got %v", what, entry),
		loc,
	)
	assert(
		entry.messageDeleted == deleted,
		fmt.tprintf("%s: expected messageDeleted %v", what, deleted),
		loc,
	)
	known := common.KnownDeviceLists {
		accountKey = sender.publicKey,
	}
	finding := common.checkMessageReport(entry, world.serverKey, &known)
	defer common.MessageReportFinding_deinit(&finding)
	assert(
		finding.verdict == expected,
		fmt.tprintf("%s: expected %v, got %v", what, expected, finding.verdict),
		loc,
	)
}

// The numbers in the statements are the constants clients and documents are told.
@(test)
testMessageReportStatementsUseTheConstants :: proc(t: ^testing.T) {
	_ = t
	for statement in ([2]string {
			DATABASE_REPORT_ROOM_MESSAGE_SQL,
			DATABASE_REPORT_DIRECT_MESSAGE_SQL,
		}) {
		assert(
			strings.contains(
				statement,
				fmt.tprintf(
					"interval '1 hour') >= %d THEN 'too_many'",
					common.MESSAGE_REPORTS_PER_HOUR,
				),
			) &&
			strings.contains(
				statement,
				fmt.tprintf(
					"o.closed_at IS NULL) >= %d THEN 'too_many_open'",
					common.MESSAGE_REPORTS_OPEN_MAX,
				),
			),
			"expected the report limits in the statement",
		)
	}
	assert(
		strings.contains(
			DATABASE_MESSAGE_REPORTS_SWEEP_SQL,
			fmt.tprintf("interval '%d days'", common.MESSAGE_REPORTS_RETENTION_DAYS),
		),
		"expected the retention in the sweep statement",
	)
	assert(
		DATABASE_DIRECT_ENVELOPE_V2_WRAPS_SIZE_SQL ==
		fmt.tprintf("%d", 2 * common.ENVELOPE_V2_WRAP_SIZE) &&
		DATABASE_DIRECT_ENVELOPE_V3_WRAP_SIZE_SQL ==
		fmt.tprintf("%d", common.ENVELOPE_V3_WRAP_SIZE),
		"expected the size of a direct message's wraps in both versions",
	)
	for limit in ([3]string {
			fmt.tprintf("octet_length(content) <= %d", common.CHAT_MESSAGE_MAX_BYTES),
			fmt.tprintf("BETWEEN 1 AND %d", common.SEALED_ENVELOPE_CORE_MAX_BYTES),
			fmt.tprintf("octet_length(reason) <= %d", common.MESSAGE_REPORT_TEXT_MAX_BYTES),
		}) {
		assert(
			strings.contains(DATABASE_MIGRATION_26_MESSAGE_REPORTS_SQL, limit),
			fmt.tprintf("expected %q in the migration's checks", limit),
		)
	}
}

// Who may report which message, and how often.
@(test)
testMessageReportFilingRulesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "report_filing")
	room := reportTestRoom(world, "full")
	fromJoin := reportTestRoom(world, "from join", history = 1)
	rooms := []int{room, fromJoin}
	alice := reportTestAccount(world, "rf-alice", rooms)
	bob := reportTestAccount(world, "rf-bob", rooms)
	carol := reportTestAccount(world, "rf-carol")
	admin := reportTestAccount(world, "rf-admin", admin = true)

	message := reportTestPostRoom(world, room, alice, "spam")
	reportTestExpect(world, message, carol.id, .NotFound, "a non-member")
	reportTestExpect(world, message, admin.id, .NotFound, "an admin who is no member")
	reportTestExpect(world, message, alice.id, .OwnMessage, "the sender")
	wrong := message
	wrong.messageID += 1000
	reportTestExpect(world, wrong, bob.id, .NotFound, "an unknown message")
	wrong = message
	wrong.conversationID = fromJoin
	reportTestExpect(world, wrong, bob.id, .NotFound, "a message named in another room")
	wrong = message
	wrong.original[3] ~= 1
	wrong.version = wrong.original
	reportTestExpect(world, wrong, bob.id, .NotFound, "a wrong client message ID")
	wrong = message
	wrong.version[3] ~= 1
	reportTestExpect(world, wrong, bob.id, .NotFound, "an edit that does not exist")
	wrong = message
	wrong.key[0] = 1
	reportTestExpect(world, wrong, bob.id, .Invalid, "a key for a plaintext message")

	filed := reportTestExpect(world, message, bob.id, .Filed, "a member")
	assert(
		filed.handlers == fmt.tprintf("%d", admin.id),
		fmt.tprintf("expected only the admin told, got %q", filed.handlers),
	)
	reportTestExpect(world, message, bob.id, .AlreadyReported, "the same version again")
	edited := reportTestEdit(world, message, alice, bob, "spam, edited")
	reportTestExpect(world, edited, bob.id, .Filed, "another version of it")
	outcome, _ := reportTestClose(world, admin.id, filed.id)
	assert(outcome == .Applied, "expected the first report closed")
	reportTestExpect(world, message, bob.id, .Filed, "the same version after it was closed")
	// Two reporters are two reports.
	reportTestJoin(world, room, carol.id)
	reportTestExpect(world, message, carol.id, .Filed, "a second reporter")
	// Whoever left cannot report any more.
	reportTestLeave(world, room, carol.id)
	reportTestExpect(world, edited, carol.id, .NotFound, "a former member")

	// A request that waited while its account was banned (#113): in a room and directly.
	reportTestJoin(world, room, carol.id)
	banned := reportTestPostRoom(world, room, alice, "before the ban")
	toCarol := reportTestPostDirect(world, alice, carol, "before the ban")
	reportTestExec(world, "UPDATE users SET banned_at = now() WHERE id = %d", carol.id)
	reportTestExpect(world, banned, carol.id, .NotFound, "a banned member")
	reportTestExpect(world, toCarol, carol.id, .NotFound, "a banned recipient")
	reportTestExec(world, "UPDATE users SET banned_at = NULL WHERE id = %d", carol.id)
	reportTestExpect(world, banned, carol.id, .Filed, "the member once unbanned")
	reportTestExpect(world, toCarol, carol.id, .Filed, "the recipient once unbanned")
	reportTestLeave(world, room, carol.id)

	// The From join cut: a message from before is not there for a newcomer.
	old := reportTestPostRoom(world, fromJoin, alice, "before")
	reportTestExec(
		world,
		"UPDATE room_members SET joined_at = now() + interval '1 minute' " +
		"WHERE room_id = %d AND user_id = %d",
		fromJoin,
		bob.id,
	)
	reportTestExpect(world, old, bob.id, .NotFound, "a message from before the From join cut")
	reportTestExec(
		world,
		"UPDATE chat_messages SET created_at = now() + interval '2 minutes' WHERE id = %d",
		old.messageID,
	)
	reportTestExpect(world, old, bob.id, .Filed, "a message after the cut")

	// Direct messages: the two sides only, and only the recipient has someone else's.
	direct := reportTestPostDirect(world, alice, bob, "psst")
	reportTestExpect(world, direct, carol.id, .NotFound, "a third account")
	reportTestExpect(world, direct, admin.id, .NotFound, "an admin outside the conversation")
	own := direct
	own.conversationID = bob.id
	reportTestExpect(world, own, alice.id, .OwnMessage, "the sender of a direct message")
	wrong = direct
	wrong.conversationID = carol.id
	reportTestExpect(world, wrong, bob.id, .NotFound, "a direct message named as another peer's")
	sealed := reportTestPostDirect(world, alice, bob, "psst", sealed = true)
	keyless := sealed
	keyless.key = {}
	reportTestExpect(world, keyless, bob.id, .Invalid, "a sealed message without its key")

	// The limits: 10 in an hour, and 50 open.
	reportTestExec(world, "UPDATE message_reports SET reported_at = now() - interval '59 minutes'")
	count := reportTestInt(
		world,
		"SELECT count(*)::text FROM message_reports WHERE reporter_user_id = %d",
		bob.id,
	)
	for index in count ..< common.MESSAGE_REPORTS_PER_HOUR {
		more := reportTestPostRoom(world, room, alice, fmt.tprintf("more %d", index))
		reportTestExpect(world, more, bob.id, .Filed, "below the hourly limit")
	}
	reportTestExpect(world, sealed, bob.id, .TooMany, "over the hourly limit")
	reportTestExec(
		world,
		"UPDATE message_reports SET reported_at = now() - interval '61 minutes'; " +
		"INSERT INTO message_reports (room_id, sender_user_id, original_client_message_id, " +
		"client_message_id, message_at, version_at, content, signature, reporter_user_id, " +
		"reason, reported_at) SELECT %d, %d, id.v, id.v, now(), now(), 'x', " +
		"decode(repeat('ab', 64), 'hex'), %d, '', now() - interval '2 hours' FROM " +
		"(SELECT decode(md5(g::text), 'hex') AS v FROM generate_series(1, %d - (SELECT count(*) " +
		"FROM message_reports WHERE reporter_user_id = %d AND closed_at IS NULL)) g) id",
		room,
		alice.id,
		bob.id,
		common.MESSAGE_REPORTS_OPEN_MAX,
		bob.id,
	)
	reportTestExpect(world, sealed, bob.id, .TooManyOpen, "over the open limit")
	reportTestExec(
		world,
		"UPDATE message_reports SET closed_at = now() WHERE id = (SELECT max(id) " +
		"FROM message_reports WHERE reporter_user_id = %d)",
		bob.id,
	)
	reportTestExpect(world, sealed, bob.id, .Filed, "with room for one more")

	// The reported account's own only admin: filed, and nobody to tell.
	adminMessage := reportTestPostDirect(world, admin, carol, "from the admin")
	alone := reportTestExpect(world, adminMessage, carol.id, .Filed, "about the only admin")
	assert(alone.handlers == "", fmt.tprintf("expected no handler, got %q", alone.handlers))
	// Another admin who is banned is none to tell either.
	other := reportTestAccount(world, "rf-other-admin", admin = true)
	reportTestExec(world, "UPDATE users SET banned_at = now() WHERE id = %d", other.id)
	again := reportTestPostDirect(world, admin, carol, "from the admin again")
	alone = reportTestExpect(world, again, carol.id, .Filed, "with the other admin banned")
	assert(alone.handlers == "", fmt.tprintf("expected no banned handler, got %q", alone.handlers))
	reportTestExpectListed(world, other.id, "0:", "a banned admin")
	outcome, _ = reportTestClose(world, other.id, alone.id)
	assert(outcome == .NotFound, fmt.tprintf("expected a banned admin refused, got %v", outcome))
	reportTestExec(world, "UPDATE users SET banned_at = NULL WHERE id = %d", other.id)
	outcome, _ = reportTestClose(world, other.id, alone.id)
	assert(outcome == .Applied, fmt.tprintf("expected it closed once unbanned, got %v", outcome))
}

// The report holds the reported version's signed bytes: copied from the server's rows, and once
// those are gone taken from the reporter only when the sender signed them.
@(test)
testMessageReportEvidenceAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "report_evidence")
	room := reportTestRoom(world, "plain")
	secret := reportTestRoom(world, "secret", encrypted = true)
	rooms := []int{room, secret}
	alice := reportTestAccount(world, "re-alice", rooms)
	bob := reportTestAccount(world, "re-bob", rooms)
	carol := reportTestAccount(world, "re-carol", rooms)
	admin := reportTestAccount(world, "re-admin", admin = true)
	// Carol is only here to be told apart from the sender.
	impostor := reportTestPostRoom(world, room, carol, "carol's words")

	Case :: struct {
		name:    string,
		message: ReportTestMessage,
		edited:  ReportTestMessage,
	}
	cases := make([dynamic]Case, context.temp_allocator)
	plain := reportTestPostRoom(world, room, alice, "plain original")
	append(
		&cases,
		Case{"a plaintext room message", plain, reportTestEdit(world, plain, alice, bob, "edit")},
	)
	sealed := reportTestPostSealedRoom(world, secret, alice, "sealed original", 3)
	append(
		&cases,
		Case {
			"a sealed room message",
			sealed,
			reportTestEdit(world, sealed, alice, bob, "sealed edit", 4),
		},
	)
	direct := reportTestPostDirect(world, alice, bob, "direct original")
	append(
		&cases,
		Case{"a plaintext direct message", direct, reportTestEdit(world, direct, alice, bob, "edit")},
	)
	envelope := reportTestPostDirect(world, alice, bob, "sealed direct", sealed = true)
	append(
		&cases,
		Case {
			"a sealed direct message",
			envelope,
			reportTestEdit(world, envelope, alice, bob, "sealed direct edit"),
		},
	)

	reset :: proc(world: ReportTestWorld) {
		reportTestExec(world, "DELETE FROM message_reports")
	}
	for test in cases {
		// While the rows are there, what the reporter sends as evidence is ignored.
		lying := test.message
		lying.content = len(lying.sealed) > 0 ? "" : "never written"
		lying.signature[5] ~= 1
		if len(lying.sealed) > 0 {
			lying.sealed = []u8{1, 2, 3}
			lying.signature = {}
		}
		reportTestExpect(world, lying, bob.id, .Filed, test.name)
		reportTestExpectEvidence(world, admin.id, alice, test.message, .Verified, test.name)
		reset(world)
		reportTestExpect(world, test.edited, bob.id, .Filed, test.name)
		reportTestExpectEvidence(world, admin.id, alice, test.edited, .Verified, test.name)
		reset(world)

		// The sender deletes it; the server's bytes are gone with it.
		reportTestDelete(
			world,
			test.message,
			alice,
			test.message.kind == .Direct ? bob.id : 0,
		)
		for version, index in ([2]ReportTestMessage{test.message, test.edited}) {
			what := fmt.tprintf("%s, deleted, version %d", test.name, index)
			reportTestExpect(world, version, bob.id, .Filed, what)
			reportTestExpectEvidence(
				world,
				admin.id,
				alice,
				version,
				.Verified,
				what,
				deleted = true,
			)
			reset(world)

			// Nothing the sender did not sign for exactly this gets in.
			forged := version
			if len(forged.sealed) > 0 {
				copied := make([]u8, len(forged.sealed), context.temp_allocator)
				copy(copied, forged.sealed)
				copied[len(copied) - 70] ~= 1
				forged.sealed = copied
			} else {
				forged.content = "never written"
			}
			reportTestExpect(world, forged, bob.id, .NoEvidence, what)
			other := index == 0 ? test.edited : test.message
			forged = version
			forged.content = other.content
			forged.signature = other.signature
			forged.sealed = other.sealed
			forged.key = other.key
			reportTestExpect(world, forged, bob.id, .NoEvidence, what)
			forged = version
			forged.content = impostor.content
			forged.signature = impostor.signature
			forged.sealed = nil
			forged.key = {}
			reportTestExpect(world, forged, bob.id, .NoEvidence, what)
			forged = version
			forged.content = ""
			forged.signature = {}
			forged.sealed = nil
			reportTestExpect(world, forged, bob.id, .NoEvidence, what)
		}
	}

	// Alice seals another text at the position of a deleted message: signed, but not the one the
	// tombstone stands for.
	swapped, key, _ := reportTestSealRoom(
		world,
		secret,
		alice,
		"another text",
		sealed.original,
		9,
	)
	replaced := sealed
	replaced.sealed = swapped
	replaced.key = key
	reportTestExpect(world, replaced, bob.id, .NoEvidence, "another chain position")

	// Deleting after the report changes nothing but the flag.
	late := reportTestPostSealedRoom(world, secret, alice, "too late", 5)
	reportTestExpect(world, late, bob.id, .Filed, "a message deleted later")
	reportTestDelete(world, late, alice)
	reportTestExpectEvidence(
		world,
		admin.id,
		alice,
		late,
		.Verified,
		"deleted after the report",
		deleted = true,
	)
	// So does an edit after it: the report stays on the version it names.
	reset(world)
	early := reportTestPostRoom(world, room, alice, "what bob saw")
	reportTestExpect(world, early, bob.id, .Filed, "a message edited later")
	_ = reportTestEdit(world, early, alice, bob, "harmless")
	reportTestExpectEvidence(world, admin.id, alice, early, .Verified, "edited after the report")

	// The server keeps a made-up key as it came: it cannot tell, but the handler's client can.
	reset(world)
	keyed := reportTestPostDirect(world, alice, bob, "which key", sealed = true)
	keyed.key[0] ~= 1
	reportTestExpect(world, keyed, bob.id, .Filed, "a made-up key")
	reportTestExpectEvidence(world, admin.id, alice, keyed, .WrongKey, "a made-up key")
	reset(world)
	reportTestExpect(world, early, bob.id, .Filed, "the edited message again")

	// What the handler's client would say of a row changed in the database.
	reportTestExec(world, "UPDATE message_reports SET content = 'what the server made up'")
	altered := early
	altered.content = "what the server made up"
	reportTestExpectEvidence(world, admin.id, alice, altered, .NotSigned, "a changed row")
	reportTestExec(
		world,
		"UPDATE message_reports SET content = 'what bob saw', sender_user_id = %d",
		carol.id,
	)
	reportTestExpectEvidence(world, admin.id, carol, early, .NotSigned, "another sender's name")
}

// A direct message's envelope as an earlier client sealed it: version 1, 2 or 3, signed by the
// account's key itself, with a wrap for each of recipients, and the key that opens it.
@(private = "file")
reportTestSealVersion :: proc(
	world: ReportTestWorld,
	sender, recipient: ReportTestAccount,
	recipients: []common.EnvelopeRecipient,
	content: string,
	id: common.ClientMessageID,
	version: int,
) -> (
	envelope: []u8,
	key: common.MessageKey,
) {
	plaintext: [common.DIRECT_MESSAGE_PLAINTEXT_MAX_SIZE]u8
	length, ok := common.encodeSealedMessagePlaintext(content, nil, plaintext[:])
	assert(ok, "expected the plaintext to encode")
	aad := common.makeDirectMessageAAD(reportTestDirectFields(world, sender, recipient, id))
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n: int
	err: common.E2EEError
	text, private := plaintext[:length], sender.privateKey
	switch version {
	case 1:
		n, err = common.sealEnvelope(.DirectMessage, aad[:], text, recipients, private, buffer)
	case 2:
		n, err = common.sealEnvelopeV2(.DirectMessage, aad[:], text, recipients, private, buffer)
	case:
		n, err = common.sealEnvelopeV3(.DirectMessage, aad[:], text, recipients, private, buffer)
	}
	assert(err == .None, fmt.tprintf("expected version %d to seal, got %v", version, err))
	envelope = buffer[:n]
	return envelope, reportTestDirectKey(world, sender, recipient, id, envelope, false)
}

// A report of a direct message keeps the envelope without its wraps, whatever its version and
// however many wraps it has (protocol 49: one for each key of an account): the statement cuts
// where common.directMessageEvidence does, and the handler's client reads the text.
@(test)
testReportEnvelopeCoreSQLAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "report_envelopes")
	alice := reportTestAccount(world, "rv-alice")
	bob := reportTestAccount(world, "rv-bob")
	admin := reportTestAccount(world, "rv-admin", admin = true)
	second := serverTestKeys()
	recipients := [3]common.EnvelopeRecipient {
		{alice.id, alice.keys.encryption.publicKey, alice.keys.kemEncapsulation},
		{bob.id, bob.keys.encryption.publicKey, bob.keys.kemEncapsulation},
		{alice.id, second.encryption.publicKey, second.kemEncapsulation},
	}
	for test in ([4]struct {
			version, wraps: int,
		}{{1, 2}, {2, 2}, {3, 2}, {3, 3}}) {
		what := fmt.tprintf("version %d with %d wraps", test.version, test.wraps)
		content := fmt.tprintf("sealed as %s", what)
		// The server takes only version 3 signed by a device and with one wrap for each current
		// key, and stores it without its wraps (the other tests report those), so the row is
		// changed to what an earlier server stored.
		message := reportTestPostDirect(world, alice, bob, content, sealed = true)
		envelope, key := reportTestSealVersion(
			world,
			alice,
			bob,
			recipients[:test.wraps],
			content,
			message.original,
			test.version,
		)
		reportTestExec(
			world,
			"UPDATE direct_messages SET envelope = decode('%s', 'hex'), signer = NULL, " +
			"wrap_hashes = NULL WHERE id = %d",
			reportTestHex(envelope),
			message.messageID,
		)
		reportTestExec(
			world,
			"DELETE FROM direct_message_wraps WHERE message_id = %d",
			message.messageID,
		)
		message.signer = {}
		evidence, evidenceOK := common.directMessageEvidence(envelope)
		assert(evidenceOK, fmt.tprintf("%s: expected evidence", what))
		assert(
			(len(evidence) == len(envelope)) == (test.version == 1),
			fmt.tprintf("%s: expected only version 1 kept whole", what),
		)
		message.sealed = evidence
		message.key = key

		cut := databaseAdminTestValue(
			world.conn,
			fmt.tprintf(
				"SELECT encode(%sdecode('%s', 'hex')%s, 'hex')",
				DATABASE_REPORT_ENVELOPE_CORE_OPEN_SQL,
				reportTestHex(envelope),
				DATABASE_REPORT_ENVELOPE_CORE_CLOSE_SQL,
			),
		)
		assert(
			cut == reportTestHex(evidence),
			fmt.tprintf("%s: expected %d bytes, got %d", what, len(evidence), len(cut) / 2),
		)

		reportTestExpect(world, message, bob.id, .Filed, what)
		reportTestExpectEvidence(world, admin.id, alice, message, .Verified, what)
		reportTestExec(world, "DELETE FROM message_reports")
		reportTestDelete(world, message, alice, bob.id)
		reportTestExpect(world, message, bob.id, .Filed, what)
		reportTestExpectEvidence(
			world,
			admin.id,
			alice,
			message,
			.Verified,
			what,
			deleted = true,
		)
		reportTestExec(world, "DELETE FROM message_reports")
	}
	// The number of wraps has two bytes. No direct message has 256 wraps, so these are made up.
	cut := databaseAdminTestValue(
		world.conn,
		fmt.tprintf(
			"SELECT octet_length(%sdecode('03' || repeat('00', 34) || '0001' || " +
			"repeat('00', 100 + 256 * %d), 'hex')%s)::text",
			DATABASE_REPORT_ENVELOPE_CORE_OPEN_SQL,
			common.ENVELOPE_V3_WRAP_SIZE,
			DATABASE_REPORT_ENVELOPE_CORE_CLOSE_SQL,
		),
	)
	assert(cut == "137", fmt.tprintf("expected 256 wraps cut off, got %s bytes", cut))
	// Bytes that no server stored are cut to nothing or to too little, never an error.
	for damaged in ([4]string{"", "02", "03", "03010100"}) {
		_ = databaseAdminTestValue(
			world.conn,
			fmt.tprintf(
				"SELECT COALESCE(encode(%sdecode('%s', 'hex')%s, 'hex'), '')",
				DATABASE_REPORT_ENVELOPE_CORE_OPEN_SQL,
				damaged,
				DATABASE_REPORT_ENVELOPE_CORE_CLOSE_SQL,
			),
		)
	}
}

// One rule for reading, being told and closing (DATABASE_HANDLES_REPORT_SQL).
@(test)
testMessageReportHandlersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "report_handlers")
	room := reportTestRoom(world, "covered", history = 1)
	other := reportTestRoom(world, "other")
	rooms := []int{room, other}
	alice := reportTestAccount(world, "rh-alice", rooms)
	bob := reportTestAccount(world, "rh-bob", rooms)
	moderator := reportTestAccount(world, "rh-moderator", rooms)
	second := reportTestAccount(world, "rh-second", rooms)
	outsider := reportTestAccount(world, "rh-outsider", rooms)
	// Three ranks: the senior's role is made first, so it is above the one the two moderators
	// share (#113), and the helper's, without a permission, is below that.
	senior := reportTestAccount(world, "rh-senior", rooms)
	helper := reportTestAccount(world, "rh-helper", rooms)
	reportTestModerates(world, room, senior.id)
	role := reportTestModerates(world, room, moderator.id)
	reportTestExec(
		world,
		"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d); " +
		"INSERT INTO server_roles (name) VALUES ('rh-helpers'); " +
		"INSERT INTO user_server_roles (user_id, role_id) SELECT %d, id FROM server_roles " +
		"WHERE name = 'rh-helpers'",
		second.id,
		role,
		helper.id,
	)
	admin := reportTestAccount(world, "rh-admin", rooms, admin = true)
	boss := reportTestAccount(world, "rh-boss", admin = true)
	ids :: proc(values: ..int) -> string {
		return reportTestIDs(values)
	}

	covered := reportTestExpect(
		world,
		reportTestPostRoom(world, room, alice, "in the covered room"),
		bob.id,
		.Filed,
		"covered",
	)
	assert(
		covered.handlers == ids(moderator.id, second.id, senior.id, admin.id, boss.id),
		fmt.tprintf("expected the moderators and the admins told, got %q", covered.handlers),
	)
	elsewhere := reportTestExpect(
		world,
		reportTestPostRoom(world, other, alice, "elsewhere"),
		bob.id,
		.Filed,
		"elsewhere",
	)
	direct := reportTestExpect(
		world,
		reportTestPostDirect(world, alice, bob, "direct"),
		bob.id,
		.Filed,
		"direct",
	)
	// The moderator reports: a direct message to it is still for admins only.
	toModerator := reportTestExpect(
		world,
		reportTestPostDirect(world, alice, moderator, "direct"),
		moderator.id,
		.Filed,
		"direct to a moderator",
	)
	aboutModerator := reportTestExpect(
		world,
		reportTestPostRoom(world, room, moderator, "a moderator's own"),
		bob.id,
		.Filed,
		"about a moderator",
	)
	aboutAdmin := reportTestExpect(
		world,
		reportTestPostRoom(world, room, admin, "an admin's own"),
		bob.id,
		.Filed,
		"about an admin",
	)
	aboutSenior := reportTestExpect(
		world,
		reportTestPostRoom(world, room, senior, "a senior moderator's own"),
		bob.id,
		.Filed,
		"about a senior moderator",
	)
	aboutHelper := reportTestExpect(
		world,
		reportTestPostRoom(world, room, helper, "a helper's own"),
		bob.id,
		.Filed,
		"about a helper",
	)
	for told in ([3]ReportTestFiled{elsewhere, direct, toModerator}) {
		assert(
			told.handlers == ids(admin.id, boss.id),
			fmt.tprintf("expected only the admins told, got %q", told.handlers),
		)
	}
	// By rank: not the other moderator of the same role, but whoever ranks above it.
	assert(
		aboutModerator.handlers == ids(senior.id, admin.id, boss.id),
		fmt.tprintf("expected who ranks above the moderator, got %q", aboutModerator.handlers),
	)
	assert(
		aboutSenior.handlers == ids(admin.id, boss.id),
		fmt.tprintf("expected no moderator below the senior told, got %q", aboutSenior.handlers),
	)
	assert(
		aboutHelper.handlers == ids(moderator.id, second.id, senior.id, admin.id, boss.id),
		fmt.tprintf("expected everyone above the helper told, got %q", aboutHelper.handlers),
	)
	assert(
		aboutAdmin.handlers == ids(boss.id),
		fmt.tprintf("expected only the other admin told, got %q", aboutAdmin.handlers),
	)

	reportTestExpectListed(
		world,
		moderator.id,
		fmt.tprintf("2:%d,%d", aboutHelper.id, covered.id),
		"a moderator, about its room and not itself",
	)
	reportTestExpectListed(
		world,
		second.id,
		fmt.tprintf("2:%d,%d", aboutHelper.id, covered.id),
		"the other moderator, of the same rank",
	)
	reportTestExpectListed(
		world,
		senior.id,
		fmt.tprintf("3:%d,%d,%d", aboutHelper.id, aboutModerator.id, covered.id),
		"the senior moderator, about those below and not itself",
	)
	reportTestExpectListed(
		world,
		boss.id,
		fmt.tprintf(
			"8:%s",
			ids(
				aboutHelper.id,
				aboutSenior.id,
				aboutAdmin.id,
				aboutModerator.id,
				toModerator.id,
				direct.id,
				elsewhere.id,
				covered.id,
			),
		),
		"an admin in no room",
	)
	reportTestExpectListed(
		world,
		admin.id,
		fmt.tprintf(
			"7:%s",
			ids(
				aboutHelper.id,
				aboutSenior.id,
				aboutModerator.id,
				toModerator.id,
				direct.id,
				elsewhere.id,
				covered.id,
			),
		),
		"the reported admin",
	)
	for nobody in ([3]int{alice.id, bob.id, outsider.id}) {
		reportTestExpectListed(world, nobody, "0:", "an account that handles nothing")
	}

	// Closing: refused as not found for everyone who may not see it.
	for actor in ([4]int{alice.id, bob.id, outsider.id, 0}) {
		outcome, handlers := reportTestClose(world, actor, covered.id)
		assert(
			outcome == .NotFound && handlers == "",
			fmt.tprintf("expected user %d unable to close it, got %v", actor, outcome),
		)
	}
	outcome, _ := reportTestClose(world, moderator.id, aboutModerator.id)
	assert(outcome == .NotFound, "expected a moderator unable to close a report about itself")
	outcome, _ = reportTestClose(world, second.id, aboutModerator.id)
	assert(outcome == .NotFound, "expected a report about an equal out of reach")
	outcome, _ = reportTestClose(world, moderator.id, aboutSenior.id)
	assert(outcome == .NotFound, "expected a report about someone above out of reach")
	outcome, _ = reportTestClose(world, moderator.id, aboutAdmin.id)
	assert(outcome == .NotFound, "expected a moderator unable to close a report about an admin")
	outcome, _ = reportTestClose(world, admin.id, aboutAdmin.id)
	assert(outcome == .NotFound, "expected an admin unable to close a report about itself")
	outcome, _ = reportTestClose(world, moderator.id, direct.id)
	assert(outcome == .NotFound, "expected a moderator unable to close a direct message's")
	closed, told := reportTestClose(world, moderator.id, covered.id, "warned")
	assert(
		closed == .Applied &&
		told == ids(moderator.id, second.id, senior.id, admin.id, boss.id),
		fmt.tprintf("expected it closed and its handlers told, got %v %q", closed, told),
	)
	closed, _ = reportTestClose(world, senior.id, aboutHelper.id)
	assert(closed == .Applied, "expected the senior moderator to close one about the helper")
	outcome, _ = reportTestClose(world, boss.id, covered.id, "again")
	assert(outcome == .AlreadyClosed, fmt.tprintf("expected it closed already, got %v", outcome))
	reportTestExpectListed(world, moderator.id, "0:", "no open report is left")
	reportTestExpectListed(
		world,
		moderator.id,
		fmt.tprintf("0:%d,%d", aboutHelper.id, covered.id),
		"the closed reports",
		closed = true,
	)
	{
		response, listed := reportTestList(world, boss.id, closed = true)
		defer IPC__database_query_response_deinit(response)
		entry := listed.entries[1]
		assert(
			entry.closedById == moderator.id &&
			entry.note == "warned" &&
			len(entry.closedAt) > 0 &&
			entry.reporterId == bob.id &&
			entry.senderId == alice.id &&
			entry.roomName == "covered",
			fmt.tprintf("expected who closed it, when and the note, got %v", entry),
		)
	}

	// The From join cut of the moderator.
	reportTestExec(
		world,
		"UPDATE room_members SET joined_at = now() + interval '1 hour' WHERE room_id = %d " +
		"AND user_id = %d",
		room,
		moderator.id,
	)
	reportTestExpectListed(world, moderator.id, "0:", "from before it joined", closed = true)
	reportTestExec(
		world,
		"UPDATE room_members SET joined_at = now() - interval '1 hour' WHERE room_id = %d " +
		"AND user_id = %d",
		room,
		moderator.id,
	)
	reportTestExpectListed(
		world,
		moderator.id,
		fmt.tprintf("0:%d,%d", aboutHelper.id, covered.id),
		"after the cut again",
		closed = true,
	)
	// The ranks of the moment: moved above the senior's role, the moderators handle reports about
	// the senior and it none about them; moved back, it is as it was.
	swap :: proc(world: ReportTestWorld, a, b: int) {
		reportTestExec(
			world,
			"DO $$ DECLARE upper integer; lower integer; BEGIN " +
			"SELECT min(r.position) INTO upper FROM server_roles r JOIN user_server_roles h " +
			"ON h.role_id = r.id WHERE h.user_id = %d; " +
			"SELECT min(r.position) INTO lower FROM server_roles r JOIN user_server_roles h " +
			"ON h.role_id = r.id WHERE h.user_id = %d; " +
			"UPDATE server_roles SET position = 900 WHERE position = upper; " +
			"UPDATE server_roles SET position = upper WHERE position = lower; " +
			"UPDATE server_roles SET position = lower WHERE position = 900; END $$",
			a,
			b,
		)
	}
	swap(world, senior.id, moderator.id)
	reportTestExpectListed(
		world,
		second.id,
		fmt.tprintf("1:%d", aboutSenior.id),
		"a moderator whose role was moved above the senior's",
	)
	reportTestExpectListed(world, senior.id, "0:", "the senior, now below")
	swap(world, moderator.id, senior.id)
	reportTestExpectListed(world, second.id, "0:", "a moderator below the senior again")
	reportTestExpectListed(
		world,
		senior.id,
		fmt.tprintf("1:%d", aboutModerator.id),
		"the senior above again",
	)
	// Leaving the room, and losing the role.
	reportTestLeave(world, room, moderator.id)
	reportTestExpectListed(world, moderator.id, "0:", "after leaving", closed = true)
	reportTestExec(world, "DELETE FROM user_server_roles WHERE role_id = %d", role)
	reportTestExpectListed(world, second.id, "0:", "without the role")
	outcome, _ = reportTestClose(world, second.id, aboutModerator.id)
	assert(outcome == .NotFound, "expected closing to need the role as well")
	// A server-wide Manage messages covers the rooms its holder is in.
	reportTestExec(
		world,
		"UPDATE server_roles SET permissions = %d WHERE id = %d; " +
		"INSERT INTO user_server_roles (user_id, role_id) VALUES (%d, %d); " +
		"DELETE FROM room_members WHERE room_id = %d AND user_id = %d",
		common.serverPermissionsMask({.ManageMessages}),
		role,
		outsider.id,
		role,
		room,
		outsider.id,
	)
	reportTestExpectListed(
		world,
		outsider.id,
		fmt.tprintf("1:%d", elsewhere.id),
		"the server permission in a room it is in",
	)

	// The room goes: its reports stay, for admins.
	reportTestExec(world, "DELETE FROM rooms WHERE id = %d", other)
	reportTestExpectListed(world, outsider.id, "0:", "a deleted room")
	{
		response, listed := reportTestList(world, boss.id)
		defer IPC__database_query_response_deinit(response)
		found := false
		for entry in listed.entries {
			if entry.id == elsewhere.id {
				found = true
				assert(
					entry.roomId == other &&
					entry.roomName == "" &&
					entry.messageId == 0 &&
					entry.messageDeleted &&
					entry.content == "elsewhere",
					fmt.tprintf("expected the evidence without its room, got %v", entry),
				)
				known := common.KnownDeviceLists {
					accountKey = alice.publicKey,
				}
				finding := common.checkMessageReport(entry, world.serverKey, &known)
				defer common.MessageReportFinding_deinit(&finding)
				assert(finding.verdict == .Verified, "expected it to verify without its room")
			}
		}
		assert(found, "expected the deleted room's report kept for admins")
	}

	// Pages, newest first, and the count without a page.
	reportTestExec(
		world,
		"INSERT INTO message_reports (room_id, sender_user_id, original_client_message_id, " +
		"client_message_id, message_at, version_at, content, signature, reporter_user_id, " +
		"reason) SELECT %d, %d, id.v, id.v, now(), now(), 'x', decode(repeat('ab', 64), 'hex'), " +
		"%d, '' FROM (SELECT decode(md5(g::text), 'hex') AS v " +
		"FROM generate_series(1, %d) g) id",
		room,
		alice.id,
		bob.id,
		common.MESSAGE_REPORTS_PAGE_MAX,
	)
	response, listed := reportTestList(world, boss.id)
	total := listed.openCount
	last := listed.entries[len(listed.entries) - 1].id
	assert(
		total == 6 + common.MESSAGE_REPORTS_PAGE_MAX &&
		listed.hasMore &&
		len(listed.entries) == common.MESSAGE_REPORTS_PAGE_MAX,
		fmt.tprintf("expected a full page of %d reports", total),
	)
	IPC__database_query_response_deinit(response)
	response, listed = reportTestList(world, boss.id, beforeID = last)
	assert(
		listed.openCount == total &&
		!listed.hasMore &&
		len(listed.entries) == 6 &&
		listed.entries[0].id < last,
		fmt.tprintf("expected the rest on the second page, got %d", len(listed.entries)),
	)
	IPC__database_query_response_deinit(response)
	response, listed = reportTestList(world, boss.id, countOnly = true)
	assert(
		listed.openCount == total && len(listed.entries) == 0,
		"expected the count alone",
	)
	IPC__database_query_response_deinit(response)
}

// The files of a reported message: listed in its report, and there for its handlers while both
// exist.
@(test)
testMessageReportFilesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "report_files")
	room := reportTestRoom(world, "files")
	alice := reportTestAccount(world, "rx-alice", []int{room})
	bob := reportTestAccount(world, "rx-bob", []int{room})
	moderator := reportTestAccount(world, "rx-moderator", []int{room})
	reportTestModerates(world, room, moderator.id)
	outsider := reportTestAccount(world, "rx-outsider")
	admin := reportTestAccount(world, "rx-admin", admin = true)

	download :: proc(
		world: ReportTestWorld,
		user: int,
		blob: common.AttachmentBlobID,
	) -> common.DatabaseAttachmentOutcome {
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseAttachmentRequest{action = .DownloadCheck, userId = user, blobId = blob},
		)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseAttachmentResult)
		assert(response.success && ok, response.message)
		return result.outcome
	}
	// A bound file of 5 bytes on a message.
	attach :: proc(
		world: ReportTestWorld,
		message: ReportTestMessage,
		owner: int,
		fill: u8,
	) -> common.AttachmentBlobID {
		blob: common.AttachmentBlobID
		for &value in blob {
			value = fill
		}
		column := message.kind == .Room ? "chat_message_id" : "direct_message_id"
		reportTestExec(
			world,
			"INSERT INTO attachments (blob_id, owner_user_id, room_id, peer_user_id, " +
			"encrypted, state, size, received, sha256, %s, completed_at, bound_at, position, " +
			"name, media_type) SELECT decode('%s', 'hex'), %d, m.room_id, m.recipient, false, 2, " +
			"5, 5, decode(repeat('0b', 32), 'hex'), %d, now(), now(), 0, 'a:b,c.txt', " +
			"'text/plain' FROM (SELECT %s) m",
			column,
			reportTestHex(blob[:]),
			owner,
			message.messageID,
			message.kind == .Room ? fmt.tprintf(
				"%d::bigint AS room_id, NULL::bigint AS recipient",
				message.conversationID,
			) : fmt.tprintf(
				"NULL::bigint AS room_id, (SELECT recipient_user_id FROM direct_messages " +
				"WHERE id = %d) AS recipient",
				message.messageID,
			),
		)
		return blob
	}

	direct := reportTestPostDirect(world, alice, bob, "with a file")
	directBlob := attach(world, direct, alice.id, 0x21)
	inRoom := reportTestPostRoom(world, room, alice, "with a file")
	roomBlob := attach(world, inRoom, alice.id, 0x22)
	unreported := reportTestPostDirect(world, alice, bob, "with another file")
	unreportedBlob := attach(world, unreported, alice.id, 0x23)
	edited := reportTestEdit(world, inRoom, alice, bob, "still with a file")

	assert(
		download(world, admin.id, directBlob) == .NotFound &&
		download(world, admin.id, roomBlob) == .NotFound,
		"expected an admin to get no file before a report",
	)
	// An edit has no files of its own, so reporting it opens none.
	editReport := reportTestExpect(world, edited, bob.id, .Filed, "the edit")
	assert(
		download(world, admin.id, roomBlob) == .NotFound,
		"expected no file from a report of an edit",
	)
	{
		response, listed := reportTestList(world, admin.id)
		defer IPC__database_query_response_deinit(response)
		assert(len(listed.entries[0].attachments) == 0, "expected no file listed on an edit")
	}
	directReport := reportTestExpect(world, direct, bob.id, .Filed, "the direct message")
	roomReport := reportTestExpect(world, inRoom, bob.id, .Filed, "the room message")
	assert(
		download(world, admin.id, directBlob) == .Applied &&
		download(world, admin.id, roomBlob) == .Applied,
		"expected an admin to get the files of a reported message",
	)
	assert(
		download(world, moderator.id, directBlob) == .NotFound &&
		download(world, outsider.id, directBlob) == .NotFound &&
		download(world, outsider.id, roomBlob) == .NotFound,
		"expected nobody else to get them",
	)
	assert(
		download(world, moderator.id, roomBlob) == .Applied,
		"expected the moderator who handles the report to get its file",
	)
	// A handler who is banned while its request waits gets nothing (#113).
	reportTestExec(world, "UPDATE users SET banned_at = now() WHERE id = %d", admin.id)
	assert(
		download(world, admin.id, directBlob) == .NotFound &&
		download(world, admin.id, roomBlob) == .NotFound,
		"expected a banned handler to get no reported file",
	)
	reportTestExec(world, "UPDATE users SET banned_at = NULL WHERE id = %d", admin.id)
	assert(
		download(world, admin.id, unreportedBlob) == .NotFound,
		"expected a file nobody reported to stay closed",
	)
	files := proc(world: ReportTestWorld, actor, report: int, closed := false) -> string {
		response, listed := reportTestList(world, actor, closed)
		defer IPC__database_query_response_deinit(response)
		for entry in listed.entries {
			if entry.id != report {
				continue
			}
			builder := strings.builder_make(context.temp_allocator)
			for file in entry.attachments {
				fmt.sbprintf(
					&builder,
					"%s %s %d %v %v",
					file.name,
					file.mediaType,
					file.size,
					file.removed,
					file.removalKind,
				)
			}
			return strings.to_string(builder)
		}
		return "no report"
	}
	got := files(world, admin.id, directReport.id)
	assert(
		got == "a:b,c.txt text/plain 5 false Unknown",
		fmt.tprintf("expected the file in the report, got %q", got),
	)

	// Closed reports still show theirs; a deleted report does not.
	outcome, _ := reportTestClose(world, admin.id, directReport.id)
	assert(outcome == .Applied, "expected the report closed")
	assert(
		download(world, admin.id, directBlob) == .Applied,
		"expected the file of a closed report",
	)
	reportTestExec(world, "DELETE FROM message_reports WHERE id = %d", directReport.id)
	assert(
		download(world, admin.id, directBlob) == .NotFound,
		"expected the file closed again with its report gone",
	)
	assert(
		reportTestInt(world, "SELECT count(*)::text FROM message_report_files") == 1,
		"expected its file list gone with it",
	)

	// The sender deletes the message: the file stays for the open report that lists it (#316,
	// database_held_files_test.odin). With that one it goes, and the report says so.
	reportTestDelete(world, inRoom, alice)
	got = files(world, admin.id, roomReport.id)
	assert(
		got == "a:b,c.txt text/plain 5 false MessageDeleted",
		fmt.tprintf("expected the file kept for the report, got %q", got),
	)
	for report in ([]int{editReport.id, roomReport.id}) {
		assert(
			download(world, admin.id, roomBlob) == .Applied,
			"expected the kept file for a handler",
		)
		outcome, _ = reportTestClose(world, admin.id, report)
		assert(outcome == .Applied, "expected the reports closed")
	}
	assert(
		download(world, admin.id, roomBlob) == .Removed &&
		download(world, outsider.id, roomBlob) == .NotFound,
		"expected a handler told that the file was removed, and nobody else",
	)
	got = files(world, admin.id, roomReport.id, true)
	assert(
		got == "a:b,c.txt text/plain 5 true MessageDeleted",
		fmt.tprintf("expected the removed file named, got %q", got),
	)
	reportTestExec(world, "DELETE FROM rooms WHERE id = %d", room)
	reportTestExec(
		world,
		"DELETE FROM attachments WHERE blob_id = decode('%s', 'hex')",
		reportTestHex(roomBlob[:]),
	)
	got = files(world, admin.id, roomReport.id, true)
	assert(
		got == "a:b,c.txt text/plain 5 true Missing",
		fmt.tprintf("expected a file whose row is gone missing, got %q", got),
	)
}

// The retention pass, and what deleting an account takes with it.
@(test)
testMessageReportRetentionAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := reportTestWorld(t, "report_retention")
	room := reportTestRoom(world, "kept")
	alice := reportTestAccount(world, "rr-alice", []int{room})
	bob := reportTestAccount(world, "rr-bob", []int{room})
	carol := reportTestAccount(world, "rr-carol", []int{room})
	admin := reportTestAccount(world, "rr-admin", admin = true)
	boss := reportTestAccount(world, "rr-boss", admin = true)

	sweep :: proc(world: ReportTestWorld) -> int {
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseSweepMessageReportsRequest{},
		)
		defer IPC__database_query_response_deinit(response)
		swept, ok := response.result.(common.DatabaseSweepMessageReportsResult)
		assert(response.success && ok, response.message)
		return swept.deleted
	}

	reports: [4]int
	for &report, index in reports {
		report = reportTestExpect(
			world,
			reportTestPostRoom(world, room, alice, fmt.tprintf("message %d", index)),
			bob.id,
			.Filed,
			"a message",
		).id
	}
	reportTestExec(world, "UPDATE message_reports SET reported_at = now() - interval '400 days'")
	for report in reports[:3] {
		outcome, _ := reportTestClose(world, admin.id, report)
		assert(outcome == .Applied, "expected the report closed")
	}
	assert(sweep(world) == 0, "expected nothing old enough")
	reportTestExec(
		world,
		"UPDATE message_reports SET closed_at = now() - interval '%d days' WHERE id = %d; " +
		"UPDATE message_reports SET closed_at = now() - interval '%d days' - interval '1 minute' " +
		"WHERE id = %d",
		common.MESSAGE_REPORTS_RETENTION_DAYS - 1,
		reports[0],
		common.MESSAGE_REPORTS_RETENTION_DAYS,
		reports[1],
	)
	assert(sweep(world) == 1, "expected the one closed 90 days ago gone")
	reportTestExpectListed(
		world,
		admin.id,
		fmt.tprintf("1:%d", reports[3]),
		"an open report stays however old it is",
	)
	reportTestExpectListed(
		world,
		admin.id,
		fmt.tprintf("1:%d,%d", reports[2], reports[0]),
		"the closed ones left",
		closed = true,
	)

	// The reporter and the closer leave the server: the report stays, without their names.
	aboutCarol := reportTestExpect(
		world,
		reportTestPostRoom(world, room, carol, "carol's"),
		bob.id,
		.Filed,
		"about carol",
	)
	reportTestExec(world, "DELETE FROM users WHERE id IN (%d, %d)", bob.id, admin.id)
	{
		response, listed := reportTestList(world, boss.id, closed = true)
		defer IPC__database_query_response_deinit(response)
		assert(len(listed.entries) == 2, "expected the closed reports kept")
		for entry in listed.entries {
			assert(
				entry.reporterId == 0 && entry.closedById == 0 && len(entry.closedAt) > 0,
				fmt.tprintf("expected a nameless reporter and closer, got %v", entry),
			)
		}
	}
	// The reported account goes (its messages first, which no statement of the server does), and
	// its reports with it.
	reportTestExec(
		world,
		"DELETE FROM chat_messages WHERE sender_user_id = %d; DELETE FROM users WHERE id = %d",
		alice.id,
		alice.id,
	)
	reportTestExpectListed(
		world,
		boss.id,
		fmt.tprintf("1:%d", aboutCarol.id),
		"only the report about carol left",
	)
	reportTestExpectListed(world, boss.id, "1:", "no closed one", closed = true)
}
