package server

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "pg"

// Messages of accounts with several devices (#86 package MD3, protocol 54, migration 34) against a
// real PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1. Like database_devices_test.odin these run in a
// normal build: the statements do not know the gate, which is the router's.

@(private = "file")
Device :: struct {
	key:  DevicesTestKey,
	keys: ServerTestKeys,
}

// An account with the lists that it knows itself. The server may know fewer.
@(private = "file")
Account :: struct {
	id:      int,
	key:     DevicesTestKey,
	list:    []u8, // the newest, nil for none
	entries: [dynamic]common.DeviceEntry,
}

@(private = "file")
World :: struct {
	conn:      pg.Conn,
	serverKey: common.IdentityPublicKeyBytes,
	lastID:    ^u8,
}

@(private = "file")
testWorld :: proc(t: ^testing.T, label: string) -> (world: World) {
	world.conn = databaseAdminTestOpen(t, label)
	_, serverKey, ok := common.generateIdentityKeyPair()
	assert(ok, "expected the server's key")
	world.serverKey = serverKey
	world.lastID = new(u8, context.temp_allocator)
	return
}

@(private = "file")
newDevice :: proc() -> Device {
	return {devicesTestKey(), serverTestKeys()}
}

// An account whose only device is its account key.
@(private = "file")
newAccount :: proc(world: World, name: string) -> (account: Account, first: Device) {
	first = newDevice()
	account.key = first.key
	account.id = devicesTestSignIn(world.conn, account.key, first.key, nickname = name).userId
	account.entries.allocator = context.temp_allocator
	append(&account.entries, common.DeviceEntry{first.key.device, DEVICES_TEST_CREATED, 0})
	publishKeys(world, account, first)
	return
}

// Signs the account's next list, one second after the last. The server gets it when stored is set.
@(private = "file")
nextList :: proc(world: World, account: ^Account, stored := true) {
	created := DEVICES_TEST_CREATED
	for entry in account.entries {
		created = max(created, entry.addedAt, entry.removedAt)
	}
	account.list = devicesTestList(account.key, created, ..account.entries[:])
	if stored {
		outcome := devicesTestStore(world.conn, account.id, account.key, account.list).result
		assert(outcome == .Stored, fmt.tprintf("expected the list stored, got %v", outcome))
	}
}

@(private = "file")
addDevice :: proc(world: World, account: ^Account, stored := true) -> (device: Device) {
	device = newDevice()
	addedAt := DEVICES_TEST_CREATED + u64(len(account.entries))
	append(&account.entries, common.DeviceEntry{device.key.device, addedAt, 0})
	nextList(world, account, stored)
	if stored {
		publishKeys(world, account^, device)
	}
	return
}

@(private = "file")
removeDevice :: proc(world: World, account: ^Account, device: Device, stored := true) {
	for &entry in account.entries {
		if entry.deviceKey == device.key.device {
			entry.removedAt = DEVICES_TEST_CREATED + 100
		}
	}
	nextList(world, account, stored)
}

@(private = "file")
listNames :: proc(account: Account) -> common.DeviceListNames {
	if account.list == nil {
		return {}
	}
	return devicesTestNames(account.list)
}

@(private = "file")
publishKeys :: proc(world: World, account: Account, device: Device, createdAt := u64(1)) {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabasePublishEncryptionKeyRequest {
			deviceKey = device.key.device,
			bundle = {
				userId = account.id,
				identityPublicKey = account.key.public,
				encryptionPublicKey = device.keys.encryption.publicKey,
				kemAlgorithm = .MLKEM768,
				kemPublicKey = device.keys.kemPublicKey,
				createdAt = DEVICES_TEST_CREATED + createdAt,
				signature = DATABASE_TEST_SIGNATURE,
				bundleVersion = common.KEY_BUNDLE_VERSION_DEVICE,
				deviceTag = common.deviceTag(device.key.device),
				deviceLists = listNames(account),
			},
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabasePublishEncryptionKeyResult)
	assert(
		response.success && ok && result.stored,
		fmt.tprintf("expected the device's keys stored: %s %v", response.message, result.refusal),
	)
}

@(private = "file")
signingKey :: proc(account: Account, device: Device) -> common.MessageSigningKey {
	return {
		privateKey = device.key.private,
		accountKey = account.key.public,
		lists = listNames(account),
	}
}

@(private = "file")
nextID :: proc(world: World) -> (id: common.ClientMessageID) {
	world.lastID^ += 1
	id[0], id[15] = world.lastID^, 0xD5
	return
}

// Whom a device seals for: the account and the device.
@(private = "file")
To :: struct {
	account: Account,
	device:  Device,
}

@(private = "file")
sealTo :: proc(
	world: World,
	sender: Account,
	device: Device,
	recipient: Account,
	id: common.ClientMessageID,
	content: string,
	replaces: Maybe(common.ClientMessageID),
	recipients: []To,
) -> []u8 {
	names := make([]common.EnvelopeRecipient, len(recipients), context.temp_allocator)
	for to, index in recipients {
		names[index] = {
			to.account.id,
			to.device.keys.encryption.publicKey,
			to.device.keys.kemEncapsulation,
		}
	}
	buffer := make([]u8, common.SEALED_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealDirectMessage(
		directFields(world, sender, recipient, id),
		content,
		names,
		signingKey(sender, device),
		buffer,
		replaces = replaces,
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	return buffer[:n]
}

@(private = "file")
directFields :: proc(
	world: World,
	sender, recipient: Account,
	id: common.ClientMessageID,
) -> common.DirectMessageAADFields {
	return {
		serverIdentityPublicKey = world.serverKey,
		senderUserID = sender.id,
		recipientUserID = recipient.id,
		senderIdentityPublicKey = sender.key.public,
		recipientIdentityPublicKey = recipient.key.public,
		clientMessageID = id,
	}
}

// A direct message as a device sends it, and what the server answered; the owned parts are in the
// temp allocator.
@(private = "file")
Posted :: struct {
	outcome:  common.DirectMessagePostOutcome,
	outdated: string, // the accounts, "1,2"
	id:       int,
	changeID: int,
	message:  common.ClientMessageID,
	envelope: []u8, // whole
	wraps:    []common.DirectMessageDeviceWrap,
}

@(private = "file")
post :: proc(
	world: World,
	sender: Account,
	device: Device,
	recipient: Account,
	recipients: []To,
	leftOut: []Device = nil,
) -> (
	posted: Posted,
) {
	posted.message = nextID(world)
	posted.envelope = sealTo(
		world,
		sender,
		device,
		recipient,
		posted.message,
		"for every device",
		nil,
		recipients,
	)
	key := signingKey(sender, device)
	response := databaseExecuteRequest(
		world.conn,
		common.DatabasePostDirectMessageRequest {
			senderId = sender.id,
			recipientId = recipient.id,
			clientMessageId = posted.message,
			envelope = posted.envelope,
			serverIdentityPublicKey = world.serverKey,
			senderIdentityPublicKey = sender.key.public,
			deviceKey = device.key.device,
			signer = common.MessageSigningKey_signer(key),
			leftOutKeys = keyNames(leftOut),
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabasePostDirectMessageResult)
	assert(response.success && ok, fmt.tprintf("expected the post to run: %s", response.message))
	posted.outcome = result.outcome
	posted.id = result.storedMessage.id
	posted.changeID = result.change.id
	posted.outdated = accountList(result.outdatedUserIDs[:])
	posted.wraps = copyWraps(result.wraps[:])
	return
}

@(private = "file")
keyNames :: proc(devices: []Device) -> [dynamic]common.EncryptionKeyID {
	names := make([dynamic]common.EncryptionKeyID, context.temp_allocator)
	for device in devices {
		append(&names, device.keys.keyID)
	}
	return names
}

@(private = "file")
accountList :: proc(ids: []int) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for id, index in ids {
		fmt.sbprintf(&builder, "%s%d", index == 0 ? "" : ",", id)
	}
	return strings.to_string(builder)
}

@(private = "file")
copyWraps :: proc(
	wraps: []common.DirectMessageDeviceWrap,
) -> []common.DirectMessageDeviceWrap {
	copied := slice.clone(wraps, context.temp_allocator)
	for &wrap in copied {
		wrap.ownWrap = slice.clone(wrap.ownWrap, context.temp_allocator)
	}
	return copied
}

// What device reads of the conversation with peer: the newest message's core and its own wrap, and
// the same of its last edit, from the history, the conversation list, the message's edits and a
// sync, which all have to agree. In the temp allocator.
@(private = "file")
Read :: struct {
	core, wrap:         []u8,
	editCore, editWrap: []u8,
	signer, editSigner: common.MessageSigner,
}

@(private = "file")
readLast :: proc(
	world: World,
	account: Account,
	device: Device,
	peer: Account,
	held: []Device = nil,
) -> (
	read: Read,
) {
	copied :: proc(data: []u8) -> []u8 {
		return slice.clone(data, context.temp_allocator)
	}
	same :: proc(a, b: Read) -> bool {
		return(
			string(a.core) == string(b.core) &&
			string(a.wrap) == string(b.wrap) &&
			string(a.editCore) == string(b.editCore) &&
			string(a.editWrap) == string(b.editWrap) &&
			a.signer == b.signer &&
			a.editSigner == b.editSigner \
		)
	}
	reader := common.MessageReaderDevice {
		deviceKey = device.key.device,
		heldKeys  = keyNames(held),
	}
	messageID: int
	message: common.ClientMessageID
	{
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseDirectHistoryRequest {
				userId = account.id,
				peerUserId = peer.id,
				limit = 10,
				reader = reader,
			},
		)
		defer IPC__database_query_response_deinit(response)
		page, ok := response.result.(common.DatabaseDirectHistoryResult)
		assert(
			response.success && ok && len(page.messages) > 0,
			fmt.tprintf("expected a page: %s", response.message),
		)
		last := page.messages[len(page.messages) - 1]
		messageID, message = last.id, last.clientMessageId
		read = {
			core       = copied(last.envelope),
			wrap       = copied(last.ownWrap),
			signer     = last.signer,
			editCore   = copied(last.lastEdit.sealed),
			editWrap   = copied(last.lastEdit.ownWrap),
			editSigner = last.lastEdit.signer,
		}
	}
	{
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseDirectConversationListRequest{userId = account.id, reader = reader},
		)
		defer IPC__database_query_response_deinit(response)
		list, ok := response.result.(common.DatabaseDirectConversationListResult)
		assert(response.success && ok, fmt.tprintf("expected the list: %s", response.message))
		found := false
		for conversation in list.conversations {
			if conversation.peerUserId != peer.id {
				continue
			}
			found = true
			listed := Read {
				core       = conversation.lastEnvelope,
				wrap       = conversation.lastOwnWrap,
				signer     = conversation.lastSigner,
				editCore   = conversation.lastEdit.sealed,
				editWrap   = conversation.lastEdit.ownWrap,
				editSigner = conversation.lastEdit.signer,
			}
			assert(
				same(listed, read),
				fmt.tprintf("expected the list as the history: %v, %v", listed, read),
			)
		}
		assert(found, "expected the conversation listed")
	}
	{
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseSyncMessagesRequest {
				userId = account.id,
				request = {peerUserId = peer.id, limit = common.SYNC_PAGE_MAX_ITEMS},
				reader = reader,
			},
		)
		defer IPC__database_query_response_deinit(response)
		synced, ok := response.result.(common.DatabaseSyncMessagesResult)
		assert(response.success && ok, fmt.tprintf("expected a sync: %s", response.message))
		seen: Read
		for item in synced.answer.items {
			if item.messageId != messageID {
				continue
			}
			#partial switch item.kind {
			case .Message:
				seen.core, seen.wrap, seen.signer = item.sealed, item.ownWrap, item.signer
			case .Edit:
				seen.editCore, seen.editWrap = item.edit.sealed, item.edit.ownWrap
				seen.editSigner = item.edit.signer
			}
		}
		assert(
			same(seen, read),
			fmt.tprintf("expected the sync as the history: %v, %v", seen, read),
		)
	}
	if read.editCore != nil {
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseMessageChangeRequest {
				action = .FetchDirectEdits,
				actorUserId = account.id,
				peerUserId = peer.id,
				messageId = messageID,
				originalClientMessageId = message,
				reader = reader,
			},
		)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseMessageChangeResult)
		assert(
			response.success && ok && result.outcome == .Applied && len(result.edits) > 0,
			fmt.tprintf("expected the edits: %s %v", response.message, result.outcome),
		)
		last := result.edits[len(result.edits) - 1]
		assert(
			string(last.sealed) == string(read.editCore) &&
			string(last.ownWrap) == string(read.editWrap) &&
			last.signer == read.editSigner,
			"expected the message's edits as the history",
		)
	}
	return
}

// The item that a sync has with changeID, the number that the change was announced with.
@(private = "file")
SyncedChange :: struct {
	kind:   common.SyncedItemKind,
	signer: common.MessageSigner, // of the message, the edit or the delete
	items:  int, // in the page
}

@(private = "file")
syncChange :: proc(
	world: World,
	account: Account,
	device: Device,
	roomID, peerID, changeID: int,
	loc := #caller_location,
) -> (
	change: SyncedChange,
) {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseSyncMessagesRequest {
			userId = account.id,
			request = {
				roomId = roomID,
				peerUserId = peerID,
				limit = common.SYNC_PAGE_MAX_ITEMS,
			},
			reader = {deviceKey = device.key.device},
		},
	)
	defer IPC__database_query_response_deinit(response)
	synced, ok := response.result.(common.DatabaseSyncMessagesResult)
	assert(
		response.success && ok && !synced.answer.refused,
		fmt.tprintf("expected a sync: %s", response.message),
		loc,
	)
	change.items = len(synced.answer.items)
	for item in synced.answer.items {
		if item.changeId != changeID {
			continue
		}
		change.kind = item.kind
		switch item.kind {
		case .Message:
			change.signer = item.signer
		case .Edit:
			change.signer = item.edit.signer
		case .Tombstone:
			change.signer = item.deletion.signer
			assert(
				len(item.sealed) == 0 &&
				len(item.ownWrap) == 0 &&
				!common.messageSignerIsSet(item.signer),
				"expected nothing of the message on a tombstone",
				loc,
			)
		case .None:
		}
		return change
	}
	assert(false, fmt.tprintf("expected change %d in the sync", changeID), loc)
	return change
}

// Opens what a device read, as its client does.
@(private = "file")
opens :: proc(
	world: World,
	sender, recipient: Account,
	from: Device,
	reader: Account,
	device: Device,
	message: common.ClientMessageID,
	core, wrap: []u8,
	signer: common.MessageSigner,
) -> common.E2EEError {
	key, keyOK := common.messageSignerKeyOfDevice(signer, sender.key.public, from.key.device)
	if !keyOK {
		return .BadSignature
	}
	opened, err := common.openDirectMessage(
		core,
		directFields(world, sender, recipient, message),
		reader.id,
		device.keys.encryption,
		context.temp_allocator,
		device.keys.kemDecapsulation,
		own = common.directMessageOwnWrap(wrap),
		signer = key,
	)
	common.SealedDirectMessagePlaintext_deinit(&opened, context.temp_allocator)
	return err
}

@(private = "file")
expectPosted :: proc(
	posted: Posted,
	outcome: common.DirectMessagePostOutcome,
	what: string,
	outdated := "",
) {
	assert(
		posted.outcome == outcome && posted.outdated == outdated,
		fmt.tprintf(
			"%s: expected %v for %q, got %v for %q",
			what,
			outcome,
			outdated,
			posted.outcome,
			posted.outdated,
		),
	)
	assert(
		(posted.id > 0) == (outcome == .Stored),
		fmt.tprintf("%s: expected a message only when it is stored", what),
	)
}

// Every device of both accounts gets the core and its own wrap, wherever it reads the message, and
// nobody else's; an account that added a device later has nothing for it, unless the device holds
// the key of one that had something.
@(test)
testDirectMessageGoesToEveryDeviceAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := testWorld(t, "message_devices")
	alice, desk := newAccount(world, "md-alice")
	bob, bobs := newAccount(world, "md-bob")
	phone := addDevice(world, &alice)
	tablet := addDevice(world, &bob)

	sent := post(
		world,
		alice,
		phone,
		bob,
		{{alice, desk}, {alice, phone}, {bob, bobs}, {bob, tablet}},
	)
	expectPosted(sent, .Stored, "a message for four devices")
	assert(len(sent.wraps) == 4, fmt.tprintf("expected four wraps, got %d", len(sent.wraps)))
	core := sent.envelope[:len(sent.envelope) - 4 * common.ENVELOPE_V3_WRAP_SIZE]
	readers := [4]To{{alice, desk}, {alice, phone}, {bob, bobs}, {bob, tablet}}
	for reader in readers {
		peer := reader.account.id == alice.id ? bob : alice
		read := readLast(world, reader.account, reader.device, peer)
		assert(string(read.core) == string(core), "expected the core as it was sent")
		assert(
			serverTestWrapIsOf(
				read.wrap,
				sent.envelope,
				reader.account.id,
				reader.device.keys.keyID,
			),
			"expected the device's own wrap",
		)
		live := common.directMessageWrapOf(
			sent.wraps,
			reader.account.id,
			reader.device.key.device,
		)
		assert(string(live) == string(read.wrap), "expected the same wrap live")
		err := opens(
			world,
			alice,
			bob,
			phone,
			reader.account,
			reader.device,
			sent.message,
			read.core,
			read.wrap,
			read.signer,
		)
		assert(err == .None, fmt.tprintf("expected the device to open it, got %v", err))
	}

	// An edit from the other device, signed by that one, and the message keeps its signer.
	edited := editDirect(world, alice, desk, bob, sent, readers[:])
	assert(edited.outcome == .Applied, fmt.tprintf("expected the edit, got %v", edited.outcome))
	assert(edited.changeID > sent.changeID, "expected a number above the message's")
	for reader in readers {
		peerID := reader.account.id == alice.id ? bob.id : alice.id
		expected := [2]SyncedChange {
			{.Message, common.MessageSigningKey_signer(signingKey(alice, phone)), 2},
			{.Edit, common.MessageSigningKey_signer(signingKey(alice, desk)), 2},
		}
		for changeID, index in ([2]int{sent.changeID, edited.changeID}) {
			got := syncChange(world, reader.account, reader.device, 0, peerID, changeID)
			assert(
				got == expected[index],
				fmt.tprintf("expected %v in every device's sync, got %v", expected[index], got),
			)
		}
	}
	for reader in readers {
		peer := reader.account.id == alice.id ? bob : alice
		read := readLast(world, reader.account, reader.device, peer)
		assert(
			serverTestWrapIsOf(
				read.editWrap,
				edited.envelope,
				reader.account.id,
				reader.device.keys.keyID,
			),
			"expected the device's own wrap of the edit",
		)
		err := opens(
			world,
			alice,
			bob,
			desk,
			reader.account,
			reader.device,
			edited.message,
			read.editCore,
			read.editWrap,
			read.editSigner,
		)
		assert(err == .None, fmt.tprintf("expected the device to open the edit, got %v", err))
		assert(read.signer != read.editSigner, "expected two signers")
	}

	// A device from later: the core, which says that there is a message, and no wrap.
	laptop := addDevice(world, &bob)
	late := readLast(world, bob, laptop, alice)
	assert(
		string(late.core) == string(core) && len(late.wrap) == 0 && len(late.editWrap) == 0,
		"expected no wrap for a device from after the message",
	)
	// With the key of an earlier device, from a backup, it gets that one's. Naming someone else's
	// key gives nothing.
	{
		read := readLast(world, bob, laptop, alice, {tablet})
		assert(
			serverTestWrapIsOf(read.wrap, sent.envelope, bob.id, tablet.keys.keyID) &&
			serverTestWrapIsOf(read.editWrap, edited.envelope, bob.id, tablet.keys.keyID),
			"expected the wrap for the key that the device holds",
		)
		others := readLast(world, bob, laptop, alice, {phone, desk})
		assert(len(others.wrap) == 0, "expected no wrap for another account's key")
		// Its own comes first where there is one.
		own := readLast(world, bob, bobs, alice, {tablet})
		assert(
			serverTestWrapIsOf(own.wrap, sent.envelope, bob.id, bobs.keys.keyID),
			"expected the device's own wrap before one for a key it holds",
		)
	}
	// Also when the earlier device was removed since.
	removeDevice(world, &bob, tablet)
	read := readLast(world, bob, laptop, alice, {tablet})
	assert(
		serverTestWrapIsOf(read.wrap, sent.envelope, bob.id, tablet.keys.keyID),
		"expected the wrap of a removed device for whoever holds its key",
	)

	// A deleted message takes its wraps along, and its edits'.
	WRAPS :: "SELECT (SELECT count(*) FROM direct_message_wraps) || '+' || " +
		"(SELECT count(*) FROM direct_message_edit_wraps)"
	devicesTestExpect(world.conn, "the wraps", "4+4", WRAPS)
	signer := common.MessageSigningKey_signer(signingKey(alice, phone))
	deletedAs: int
	outcome := deleteDirect(world, alice, phone, bob, sent, signer, &deletedAs)
	assert(outcome == .Applied, fmt.tprintf("expected the delete, got %v", outcome))
	assert(deletedAs > edited.changeID, "expected a new number for the tombstone")
	for reader in ([]To{{alice, desk}, {bob, bobs}, {bob, laptop}}) {
		peerID := reader.account.id == alice.id ? bob.id : alice.id
		got := syncChange(world, reader.account, reader.device, 0, peerID, deletedAs)
		assert(
			got == SyncedChange{.Tombstone, signer, 1},
			fmt.tprintf("expected the tombstone alone with its signer, got %v", got),
		)
	}
	devicesTestExpect(world.conn, "the wraps after the delete", "0+0", WRAPS)
	devicesTestExpect(
		world.conn,
		"the signer of the delete",
		databaseTestSignerHex(signer),
		"SELECT encode(delete_signer, 'hex') || COALESCE(encode(signer, 'hex'), '') " +
		"FROM direct_messages",
	)
}

@(private = "file")
databaseTestSignerHex :: proc(signer: common.MessageSigner) -> string {
	signer := signer
	context.allocator = context.temp_allocator
	return common.encodeBytesToHex(common.messageSignerBytes(&signer))
}

@(private = "file")
Edited :: struct {
	outcome:  common.MessageChangeOutcome,
	changeID: int,
	outdated: string,
	message:  common.ClientMessageID,
	envelope: []u8,
	wraps:    int,
}

@(private = "file")
editDirect :: proc(
	world: World,
	sender: Account,
	device: Device,
	recipient: Account,
	original: Posted,
	recipients: []To,
	leftOut: []Device = nil,
) -> (
	edited: Edited,
) {
	edited.message = nextID(world)
	edited.envelope = sealTo(
		world,
		sender,
		device,
		recipient,
		edited.message,
		"edited",
		original.message,
		recipients,
	)
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseMessageChangeRequest {
			action = .EditDirect,
			actorUserId = sender.id,
			peerUserId = recipient.id,
			messageId = original.id,
			originalClientMessageId = original.message,
			clientMessageId = edited.message,
			sealed = edited.envelope,
			serverIdentityPublicKey = world.serverKey,
			senderIdentityPublicKey = sender.key.public,
			deviceKey = device.key.device,
			signer = common.MessageSigningKey_signer(signingKey(sender, device)),
			leftOutKeys = keyNames(leftOut),
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseMessageChangeResult)
	assert(response.success && ok, fmt.tprintf("expected the edit to run: %s", response.message))
	edited.outcome, edited.changeID = result.outcome, result.changeId
	edited.outdated = accountList(result.outdatedUserIDs[:])
	edited.wraps = len(result.wraps)
	return
}

@(private = "file")
deleteDirect :: proc(
	world: World,
	sender: Account,
	device: Device,
	recipient: Account,
	original: Posted,
	signer: common.MessageSigner,
	changeID: ^int = nil,
) -> common.MessageChangeOutcome {
	response := databaseExecuteRequest(
		world.conn,
		common.DatabaseMessageChangeRequest {
			action = .DeleteDirect,
			actorUserId = sender.id,
			peerUserId = recipient.id,
			messageId = original.id,
			originalClientMessageId = original.message,
			signature = DATABASE_TEST_SIGNATURE,
			deviceKey = device.key.device,
			signer = signer,
		},
	)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseMessageChangeResult)
	assert(response.success && ok, fmt.tprintf("expected a delete to run: %s", response.message))
	if changeID != nil {
		changeID^ = result.changeId
	}
	return result.outcome
}

// The server compares the wraps with the current keys of every active device of both accounts and
// says whose are missing or outdated. A key that the sender leaves out by name is no reason to
// refuse, and that is how a message gets through when the sender knows of a removal that the
// server does not, as after a restored database.
@(test)
testDirectMessageWrapsAreComparedAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := testWorld(t, "message_wraps")
	alice, desk := newAccount(world, "mw-alice")
	bob, bobs := newAccount(world, "mw-bob")
	carol, _ := newAccount(world, "mw-carol")
	tablet := addDevice(world, &bob)
	bobID, aliceID := fmt.tprintf("%d", bob.id), fmt.tprintf("%d", alice.id)
	both := fmt.tprintf("%s,%s", aliceID, bobID)
	COUNT :: "SELECT count(*)::text FROM direct_messages"

	expectPosted(
		post(world, alice, desk, bob, {{alice, desk}, {bob, bobs}}),
		.OutdatedKeys,
		"without the peer's second device",
		bobID,
	)
	phone := addDevice(world, &alice)
	expectPosted(
		post(world, alice, desk, bob, {{alice, desk}, {bob, bobs}}),
		.OutdatedKeys,
		"without a device of either",
		both,
	)
	expectPosted(
		post(world, alice, desk, bob, {{alice, desk}, {bob, bobs}, {bob, tablet}}),
		.OutdatedKeys,
		"without the sender's own other device",
		aliceID,
	)
	all := [4]To{{alice, desk}, {alice, phone}, {bob, bobs}, {bob, tablet}}
	stored := post(world, alice, desk, bob, all[:])
	expectPosted(stored, .Stored, "with all")

	// A key that is not the device's any more, and one of nobody.
	oldTablet := tablet
	tablet.keys = serverTestKeys()
	publishKeys(world, bob, tablet, createdAt = 2)
	expectPosted(
		post(world, alice, desk, bob, all[:]),
		.OutdatedKeys,
		"an outdated key",
		bobID,
	)
	// Left out by its old name it is still missing under the new one.
	expectPosted(
		post(world, alice, desk, bob, all[:3], {oldTablet}),
		.OutdatedKeys,
		"an outdated name left out",
		bobID,
	)
	all[3].device = tablet
	expectPosted(post(world, alice, desk, bob, all[:]), .Stored, "the new key")
	// Naming a key does not make a wrong wrap right.
	wrong := all
	wrong[3].device = newDevice()
	expectPosted(
		post(world, alice, desk, bob, wrong[:], {tablet, wrong[3].device}),
		.OutdatedKeys,
		"a wrap for no key of the account",
		bobID,
	)

	// The device was removed, and the server lost the list that says so.
	removeDevice(world, &bob, tablet, stored = false)
	expectPosted(
		post(world, alice, desk, bob, all[:3]),
		.OutdatedKeys,
		"without a device that the server still counts",
		bobID,
	)
	devicesTestExpect(world.conn, "the messages so far", "2", COUNT)
	gone := post(world, alice, desk, bob, all[:3], {tablet})
	expectPosted(gone, .Stored, "with the removed device's key left out by name")
	assert(len(gone.wraps) == 3, "expected no wrap for the device left out")
	for wrap in gone.wraps {
		assert(wrap.deviceKey != tablet.key.device, "expected nothing for the removed device")
	}
	// Nothing of it is kept, and the device itself reads that there is nothing for it.
	read := readLast(world, bob, tablet, alice)
	assert(len(read.wrap) == 0, "expected no wrap for the device left out")
	// The same with an edit.
	refused := editDirect(world, alice, desk, bob, gone, all[:3])
	assert(
		refused.outcome == .OutdatedKeys && refused.outdated == bobID && refused.wraps == 0,
		fmt.tprintf("expected the edit refused for bob's keys, got %v", refused),
	)
	edited := editDirect(world, alice, desk, bob, gone, all[:3], {tablet})
	assert(
		edited.outcome == .Applied && edited.wraps == 3,
		fmt.tprintf("expected the edit with the key left out, got %v", edited),
	)
	// A device that was removed for the server too gets no wrap, whoever still seals for it.
	told := devicesTestStore(world.conn, bob.id, bob.key, bob.list)
	assert(told.result == .Stored, fmt.tprintf("expected the list stored, got %v", told.result))
	// Until bob's other device signs its keys again, for the list with the removal, it has none
	// here (section 10.5), and whoever seals to the ones it had is told.
	expectPosted(
		post(world, alice, desk, bob, all[:3]),
		.OutdatedKeys,
		"keys from before the removal",
		bobID,
	)
	publishKeys(world, bob, bobs, createdAt = 2)
	expectPosted(
		post(world, alice, desk, bob, all[:]),
		.OutdatedKeys,
		"a wrap for a removed device",
		bobID,
	)
	expectPosted(post(world, alice, desk, bob, all[:3]), .Stored, "without the removed device")
	// Another account's devices are nobody's business here.
	addDevice(world, &carol)
	expectPosted(post(world, alice, desk, bob, all[:3]), .Stored, "whatever carol has")
}

// Whether the signing device and the lists it names are the account's is asked where the message
// is stored, for every kind of message and change alike.
@(test)
testMessageSignerVerdictsAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := testWorld(t, "message_signers")
	alice, desk := newAccount(world, "ms-alice")
	bob, bobs := newAccount(world, "ms-bob")
	room := databaseAdminTestValue(
		world.conn,
		"INSERT INTO rooms (name, access) VALUES ('signers', 1) RETURNING id::text",
	)
	devicesTestExec(
		world.conn,
		"INSERT INTO room_members (room_id, user_id) VALUES (%s, %d), (%s, %d)",
		room,
		alice.id,
		room,
		bob.id,
	)
	roomID := 0
	for digit in room {
		roomID = roomID * 10 + int(digit - '0')
	}

	// What becomes of a room message with this signer. Its signature is the router's to check, not
	// the database's.
	roomVerdict :: proc(
		world: World,
		roomID: int,
		alice: Account,
		device: Device,
		signer: common.MessageSigner,
	) -> common.MessageSignerVerdict {
		request := databaseTestPlainRoomPost(roomID, alice.id, "who signs?")
		request.clientMessageId = nextID(world)
		request.deviceKey = device.key.device
		request.signer = signer
		response := databaseExecuteRequest(world.conn, request)
		defer IPC__database_query_response_deinit(response)
		posted, ok := response.result.(common.DatabasePostRoomChatMessageResult)
		assert(response.success && ok, response.message)
		return posted.storedMessage.id > 0 ? .Known : posted.signer
	}
	// The same, and of a plaintext direct message and, when to names recipients, a sealed one,
	// whose signature the database does check.
	verdicts :: proc(
		world: World,
		roomID: int,
		alice: Account,
		device: Device,
		bob: Account,
		to: []To,
	) -> string {
		signer := common.MessageSigningKey_signer(signingKey(alice, device))
		posted := roomVerdict(world, roomID, alice, device, signer)
		direct := databaseExecuteRequest(
			world.conn,
			common.DatabasePostDirectMessageRequest {
				senderId = alice.id,
				recipientId = bob.id,
				content = "who signs?",
				clientMessageId = nextID(world),
				signature = DATABASE_TEST_SIGNATURE,
				deviceKey = device.key.device,
				signer = signer,
			},
		)
		defer IPC__database_query_response_deinit(direct)
		sent, sentOK := direct.result.(common.DatabasePostDirectMessageResult)
		assert(direct.success && sentOK, direct.message)
		return fmt.tprintf(
			"%v %v %v",
			posted,
			sent.outcome,
			len(to) > 0 ? post(world, alice, device, bob, to).outcome : sent.outcome,
		)
	}
	expect :: proc(what, expected, got: string) {
		assert(got == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, got))
	}
	KNOWN :: "Known Stored Stored"
	UNKNOWN :: "UnknownList UnknownDeviceList UnknownDeviceList"
	REFUSED :: "Refused DeviceRefused DeviceRefused"

	first := [2]To{{alice, desk}, {bob, bobs}}
	expect(
		"the only device",
		KNOWN,
		verdicts(world, roomID, alice, desk, bob, first[:]),
	)
	// Without a list no key but the account's seals anything, so these two have no sealed one.
	expect("a device of nobody", REFUSED, verdicts(world, roomID, alice, newDevice(), bob, nil))
	expect("another account's device", REFUSED, verdicts(world, roomID, alice, bobs, bob, nil))
	// A list that the server does not have yet, first of an account without one.
	before := alice
	phone := addDevice(world, &alice, stored = false)
	expect(
		"a list that never came",
		UNKNOWN,
		verdicts(world, roomID, alice, desk, bob, first[:]),
	)
	expect(
		"the device that it adds",
		REFUSED,
		verdicts(world, roomID, alice, phone, bob, first[:]),
	)
	nextList(world, &alice)
	publishKeys(world, alice, phone)
	every := [3]To{{alice, desk}, {alice, phone}, {bob, bobs}}
	expect(
		"the list is there",
		KNOWN,
		verdicts(world, roomID, alice, desk, bob, every[:]),
	)
	expect(
		"the new device",
		KNOWN,
		verdicts(world, roomID, alice, phone, bob, every[:]),
	)
	expect(
		"no list although there is one",
		UNKNOWN,
		verdicts(world, roomID, before, desk, bob, every[:]),
	)
	// An older list than the newest is one that the server has.
	older := alice
	removeDevice(world, &alice, phone)
	publishKeys(world, alice, desk, createdAt = 2)
	expect(
		"an older list",
		KNOWN,
		verdicts(world, roomID, older, desk, bob, first[:]),
	)
	expect(
		"a removed device with an older list",
		REFUSED,
		verdicts(world, roomID, older, phone, bob, first[:]),
	)
	expect(
		"a removed device with the list that removes it",
		REFUSED,
		verdicts(world, roomID, alice, phone, bob, first[:]),
	)

	// A list that the server lacks, of an account that has lists: alone, and before and after one
	// that it has.
	missing := alice
	missing.entries = slice.clone_to_dynamic(alice.entries[:], context.temp_allocator)
	addDevice(world, &missing, stored = false)
	expect(
		"an unknown list of an account with lists",
		UNKNOWN,
		verdicts(world, roomID, missing, desk, bob, first[:]),
	)
	known := listNames(alice).names[0]
	lowest: common.DeviceListName
	highest := lowest
	for &value in highest {
		value = 0xff
	}
	for names in ([?][2]common.DeviceListName{{lowest, known}, {known, highest}}) {
		both := common.DeviceListNames{count = 2}
		both.names[0], both.names[1] = names[0], names[1]
		signer := common.makeMessageSigner(common.deviceTag(desk.key.device), both)
		verdict := roomVerdict(world, roomID, alice, desk, signer)
		assert(
			verdict == .UnknownList,
			fmt.tprintf("%x: expected the unknown list found, got %v", names, verdict),
		)
	}

	// Changes ask the same, after everything that they say about the message itself.
	message := post(world, alice, desk, bob, first[:])
	expectPosted(message, .Stored, "the message to change")
	now := common.MessageSigningKey_signer(signingKey(alice, desk))
	old := common.MessageSigningKey_signer(signingKey(before, desk))
	assert(
		editDirect(world, before, desk, bob, message, first[:]).outcome == .UnknownDeviceList,
		"expected an edit without the lists refused",
	)
	ahead := common.MessageSigningKey_signer(signingKey(missing, desk))
	assert(
		editDirect(world, missing, desk, bob, message, first[:]).outcome == .UnknownDeviceList &&
		deleteDirect(world, alice, desk, bob, message, ahead) == .UnknownDeviceList,
		"expected an edit and a delete with a list that the server lacks refused",
	)
	assert(
		editDirect(world, alice, phone, bob, message, first[:]).outcome == .DeviceRefused,
		"expected a removed device's edit refused",
	)
	assert(
		deleteDirect(world, alice, desk, bob, message, old) == .UnknownDeviceList,
		"expected a delete without the lists refused",
	)
	assert(
		deleteDirect(
			world,
			alice,
			phone,
			bob,
			message,
			common.MessageSigningKey_signer(signingKey(alice, phone)),
		) ==
		.DeviceRefused,
		"expected a removed device's delete refused",
	)
	unknown := message
	unknown.id += 1000
	assert(
		deleteDirect(world, alice, desk, bob, unknown, old) == .NotFound,
		"expected a message that is not there said first",
	)
	assert(
		deleteDirect(world, alice, desk, bob, message, now) == .Applied,
		"expected the delete with the lists",
	)
	// Nothing that was refused left a trace: three times three messages were stored, four of the
	// expectations above, and the last one.
	devicesTestExpect(
		world.conn,
		"the messages stored",
		"4 9",
		"SELECT (SELECT count(*) FROM chat_messages) || ' ' || " +
		"(SELECT count(*) FROM direct_messages)",
	)
}

// A room message and its changes come back with their signers, live and in every page.
@(test)
testRoomMessageSignersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := testWorld(t, "room_signers")
	alice, desk := newAccount(world, "rs-alice")
	phone := addDevice(world, &alice)
	devicesTestExec(world.conn, "INSERT INTO rooms (id, name, access) VALUES (501, 'signed', 1)")
	devicesTestExec(
		world.conn,
		"INSERT INTO room_members (room_id, user_id) VALUES (501, %d)",
		alice.id,
	)
	written := common.MessageSigningKey_signer(signingKey(alice, phone))
	changed := common.MessageSigningKey_signer(signingKey(alice, desk))
	assert(written != changed, "expected two signers")

	request := databaseTestPlainRoomPost(501, alice.id, "from the phone")
	request.deviceKey, request.signer = phone.key.device, written
	posted := databaseExecuteRequest(world.conn, request)
	defer IPC__database_query_response_deinit(posted)
	message := posted.result.(common.DatabasePostRoomChatMessageResult).storedMessage
	assert(
		posted.success && message.id > 0 && message.signer == written,
		fmt.tprintf("expected the message with its signer: %s %v", posted.message, message),
	)
	change :: proc(
		world: World,
		action: common.DatabaseMessageChangeAction,
		alice: Account,
		device: Device,
		message: common.StoredChatMessage,
		signer: common.MessageSigner,
	) -> common.DatabaseQueryResponse {
		editID: common.ClientMessageID
		content := ""
		if action == .EditRoom {
			editID, content = nextID(world), "from the desk"
		}
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseMessageChangeRequest {
				action = action,
				actorUserId = alice.id,
				roomId = 501,
				messageId = message.id,
				originalClientMessageId = message.clientMessageId,
				clientMessageId = editID,
				content = content,
				signature = DATABASE_TEST_SIGNATURE,
				deviceKey = device.key.device,
				signer = signer,
			},
		)
		assert(response.success, response.message)
		return response
	}
	edited := change(world, .EditRoom, alice, desk, message, changed)
	defer IPC__database_query_response_deinit(edited)
	edit := edited.result.(common.DatabaseMessageChangeResult)
	assert(
		edit.outcome == .Applied && edit.edit.signer == changed,
		fmt.tprintf("expected the edit with its signer, got %v", edit),
	)
	page :: proc(world: World, alice: Account) -> common.DatabaseQueryResponse {
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseRoomHistoryRequest{userId = alice.id, roomId = 501, limit = 10},
		)
		result, ok := response.result.(common.DatabaseRoomHistoryResult)
		assert(
			response.success && ok && len(result.messages) == 1,
			fmt.tprintf("expected one message: %s", response.message),
		)
		return response
	}
	{
		response := page(world, alice)
		defer IPC__database_query_response_deinit(response)
		listed := response.result.(common.DatabaseRoomHistoryResult).messages[0]
		assert(
			listed.signer == written && listed.lastEdit.signer == changed,
			fmt.tprintf("expected both signers in the history, got %v", listed),
		)
	}
	{
		response := change(world, .FetchRoomEdits, alice, desk, message, {})
		defer IPC__database_query_response_deinit(response)
		edits := response.result.(common.DatabaseMessageChangeResult).edits
		assert(
			len(edits) == 1 && edits[0].signer == changed,
			fmt.tprintf("expected the edit's signer, got %v", edits),
		)
	}
	// Also where their answers were lost.
	outcome :: proc(
		world: World,
		alice: Account,
		kind: common.UnknownOutcomeKind,
		messageID: int,
		id: common.ClientMessageID,
	) -> common.DatabaseQueryResponse {
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseUnknownOutcomeRequest {
				kind = kind,
				actorUserId = alice.id,
				roomId = 501,
				messageId = messageID,
				clientMessageId = id,
			},
		)
		assert(response.success, response.message)
		return response
	}
	{
		response := outcome(world, alice, .PostRoom, 0, message.clientMessageId)
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabasePostRoomChatMessageResult).storedMessage
		assert(
			found.id == message.id && found.signer == written && found.lastEdit.signer == changed,
			fmt.tprintf("expected both signers of a message found again, got %v", found),
		)
	}
	{
		response := outcome(world, alice, .EditRoom, message.id, edit.edit.clientMessageId)
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabaseMessageChangeResult)
		assert(
			found.outcome == .Applied && found.edit.signer == changed,
			fmt.tprintf("expected the signer of an edit found again, got %v", found),
		)
	}
	removed := change(world, .DeleteRoom, alice, desk, message, changed)
	defer IPC__database_query_response_deinit(removed)
	deletion := removed.result.(common.DatabaseMessageChangeResult)
	assert(
		deletion.outcome == .Applied && deletion.deletion.signer == changed,
		fmt.tprintf("expected the delete with its signer, got %v", deletion),
	)
	{
		response := outcome(world, alice, .DeleteRoom, message.id, {})
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabaseMessageChangeResult)
		assert(
			found.outcome == .Applied && found.deletion.signer == changed,
			fmt.tprintf("expected the signer of a delete found again, got %v", found),
		)
	}
	response := page(world, alice)
	defer IPC__database_query_response_deinit(response)
	listed := response.result.(common.DatabaseRoomHistoryResult).messages[0]
	assert(
		listed.deleted &&
		listed.deletion.signer == changed &&
		!common.messageSignerIsSet(listed.signer),
		fmt.tprintf("expected the tombstone with the delete's signer alone, got %v", listed),
	)
}

// Of a deleted message the server has no signature any more, and the reporter brings the evidence.
// It has to be signed by the device that signed the original, or the edit, which the tombstone
// says: whoever has the key of a removed device must not make up what a deleted message said.
@(test)
testReportsOfDeletedMessagesNeedTheirDeviceAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := testWorld(t, "tombstone_signers")
	alice, desk := newAccount(world, "ts-alice")
	phone := addDevice(world, &alice)
	before := alice
	bob, _ := newAccount(world, "ts-bob")
	ROOM :: 503
	devicesTestExec(
		world.conn,
		"INSERT INTO rooms (id, name, access) VALUES (%d, 'gone', 1)",
		ROOM,
	)
	devicesTestExec(
		world.conn,
		"INSERT INTO room_members (room_id, user_id, joined_at) " +
		"VALUES (%d, %d, now() - interval '1 hour'), (%[0]d, %d, now() - interval '1 hour')",
		ROOM,
		alice.id,
		bob.id,
	)

	// A version of a message: the original, or an edit when id is another than original's.
	Version :: struct {
		kind:         common.MessageEditsKind,
		messageID:    int,
		original, id: common.ClientMessageID,
	}
	sign :: proc(
		world: World,
		version: Version,
		alice, bob: Account,
		content: string,
		key: common.SigningKey,
	) -> common.SignatureBytes {
		signature: common.SignatureBytes
		ok: bool
		if version.id != version.original {
			fields := common.MessageChangeFields {
				serverIdentityPublicKey = world.serverKey,
				conversationID          = version.kind == .Room ? ROOM : bob.id,
				senderUserID            = alice.id,
				original                = version.original,
				edit                    = version.id,
			}
			if version.kind == .Room {
				signature, ok = common.signRoomMessageEdit(fields, content, key)
			} else {
				signature, ok = common.signDirectMessageEdit(fields, content, key)
			}
		} else if version.kind == .Room {
			signature, ok = common.signPlaintextRoomMessage(
				common.PlaintextRoomMessageFields {
					serverIdentityPublicKey = world.serverKey,
					roomID = ROOM,
					senderUserID = alice.id,
					clientMessageID = version.id,
				},
				content,
				key,
			)
		} else {
			signature, ok = common.signPlaintextDirectMessage(
				common.PlaintextDirectMessageFields {
					serverIdentityPublicKey = world.serverKey,
					senderUserID = alice.id,
					recipientUserID = bob.id,
					clientMessageID = version.id,
				},
				content,
				key,
			)
		}
		assert(ok, "expected the version signed")
		return signature
	}
	write :: proc(
		world: World,
		kind: common.MessageEditsKind,
		alice, bob: Account,
		device: Device,
	) -> Version {
		id := nextID(world)
		version := Version{kind, 0, id, id}
		key := signingKey(alice, device)
		signature := sign(world, version, alice, bob, "said", key)
		request: common.DatabaseQueryRequest
		if kind == .Room {
			post := databaseTestPlainRoomPost(ROOM, alice.id, "said")
			post.clientMessageId, post.signature = id, signature
			post.deviceKey, post.signer =
				device.key.device, common.MessageSigningKey_signer(key)
			request = post
		} else {
			request = common.DatabasePostDirectMessageRequest {
				senderId        = alice.id,
				recipientId     = bob.id,
				content         = "said",
				clientMessageId = id,
				signature       = signature,
				deviceKey       = device.key.device,
				signer          = common.MessageSigningKey_signer(key),
			}
		}
		response := databaseExecuteRequest(world.conn, request)
		defer IPC__database_query_response_deinit(response)
		#partial switch posted in response.result {
		case common.DatabasePostRoomChatMessageResult:
			version.messageID = posted.storedMessage.id
		case common.DatabasePostDirectMessageResult:
			version.messageID = posted.storedMessage.id
		}
		assert(version.messageID > 0, fmt.tprintf("expected it stored: %s", response.message))
		return version
	}
	// An edit when content is not empty, else the delete.
	change :: proc(
		world: World,
		original: Version,
		alice, bob: Account,
		device: Device,
		content := "",
	) -> Version {
		key := signingKey(alice, device)
		version := original
		request := common.DatabaseMessageChangeRequest {
			action                  = original.kind == .Room ? .DeleteRoom : .DeleteDirect,
			actorUserId             = alice.id,
			roomId                  = original.kind == .Room ? ROOM : 0,
			peerUserId              = original.kind == .Room ? 0 : bob.id,
			messageId               = original.messageID,
			originalClientMessageId = original.id,
			signature               = DATABASE_TEST_SIGNATURE,
			deviceKey               = device.key.device,
			signer                  = common.MessageSigningKey_signer(key),
		}
		if content != "" {
			version.id = nextID(world)
			request.action = original.kind == .Room ? .EditRoom : .EditDirect
			request.clientMessageId, request.content = version.id, content
			request.signature = sign(world, version, alice, bob, content, key)
		}
		response := databaseExecuteRequest(world.conn, request)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseMessageChangeResult)
		assert(
			response.success && ok && result.outcome == .Applied,
			fmt.tprintf("expected %v applied: %s %v", request.action, response.message, result),
		)
		return version
	}
	// Bob reports the version with what key signed as its evidence.
	report :: proc(
		world: World,
		what: string,
		version: Version,
		alice, bob: Account,
		content: string,
		key: common.SigningKey,
		expected: common.MessageReportStatus,
		loc := #caller_location,
	) {
		request := common.DatabaseReportMessageRequest {
			reporterId              = bob.id,
			kind                    = version.kind,
			conversationId          = version.kind == .Room ? ROOM : alice.id,
			messageId               = version.messageID,
			originalClientMessageId = version.original,
			clientMessageId         = version.id,
			content                 = content,
			signature               = sign(world, version, alice, bob, content, key),
			serverIdentityPublicKey = world.serverKey,
		}
		if device, isDevice := key.(common.MessageSigningKey); isDevice {
			request.signer = common.MessageSigningKey_signer(device)
		}
		response := databaseExecuteRequest(world.conn, request)
		defer IPC__database_query_response_deinit(response)
		filed, ok := response.result.(common.DatabaseReportMessageResult)
		assert(response.success && ok, response.message, loc)
		assert(
			filed.status == expected,
			fmt.tprintf("%v, %s: expected %v, got %v", version.kind, what, expected, filed.status),
			loc,
		)
	}

	Kinds :: [2]common.MessageEditsKind{.Room, .Direct}
	Deleted :: struct {
		original, edit, old, earlier, earlierEdit: Version,
	}
	deleted: [2]Deleted
	for kind, index in Kinds {
		it := &deleted[index]
		it.original = write(world, kind, alice, bob, desk)
		it.edit = change(world, it.original, alice, bob, phone, "corrected")
		it.old = write(world, kind, alice, bob, desk)
		it.earlier = write(world, kind, alice, bob, desk)
		// Two from before protocol 54, which the account key signed without a signer.
		devicesTestExec(
			world.conn,
			"UPDATE %s SET signer = NULL WHERE id IN (%d, %d)",
			kind == .Room ? "chat_messages" : "direct_messages",
			it.old.messageID,
			it.earlier.messageID,
		)
		it.earlierEdit = change(world, it.earlier, alice, bob, desk, "corrected")
	}
	removeDevice(world, &alice, phone)
	account := common.SigningKey(alice.key.private)
	stolen := common.SigningKey(signingKey(before, phone))
	genuine := common.SigningKey(signingKey(before, desk))
	for kind, index in Kinds {
		it := &deleted[index]
		for version in ([?]Version{it.original, it.old, it.earlier}) {
			change(world, version, alice, bob, desk)
		}
		// This one was deleted then too, so there is no tag.
		devicesTestExec(
			world.conn,
			"UPDATE %s SET signer_tag = NULL WHERE id = %d",
			kind == .Room ? "chat_messages" : "direct_messages",
			it.earlier.messageID,
		)
		devicesTestExec(
			world.conn,
			"UPDATE %s SET signer_tag = NULL WHERE message_id = %d",
			kind == .Room ? "chat_message_removed_edits" : "direct_message_removed_edits",
			it.earlier.messageID,
		)
		report(world, "forged", it.original, alice, bob, "never said", stolen, .NoEvidence)
		report(world, "without a signer", it.original, alice, bob, "said", account, .NoEvidence)
		report(world, "the message", it.original, alice, bob, "said", genuine, .Filed)
		report(world, "another's edit", it.edit, alice, bob, "never said", genuine, .NoEvidence)
		report(world, "the edit", it.edit, alice, bob, "corrected", stolen, .Filed)
		report(world, "forged, old", it.old, alice, bob, "never said", stolen, .NoEvidence)
		report(world, "the old message", it.old, alice, bob, "said", account, .Filed)
		report(world, "forged, before", it.earlier, alice, bob, "never said", stolen, .NoEvidence)
		report(world, "with a signer", it.earlier, alice, bob, "never said", genuine, .NoEvidence)
		report(world, "deleted before", it.earlier, alice, bob, "said", account, .Filed)
		report(world, "its edit", it.earlierEdit, alice, bob, "never said", stolen, .NoEvidence)
		report(world, "that edit", it.earlierEdit, alice, bob, "corrected", account, .Filed)
	}
}

// The signers of an encrypted room's messages, whose members read them by a sync.
@(test)
testSealedRoomSignersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := testWorld(t, "sealed_room_signers")
	alice, desk := newAccount(world, "sr-alice")
	phone := addDevice(world, &alice)
	bob, bobs := newAccount(world, "sr-bob")
	ROOM :: 502
	devicesTestExec(
		world.conn,
		"INSERT INTO rooms (id, name, access, history_visibility, encrypted, log_version) " +
		"VALUES (%d, 'sealed', 3, 2, true, 2)",
		ROOM,
	)
	devicesTestExec(
		world.conn,
		"INSERT INTO room_members (room_id, user_id) VALUES (%d, %d), (%[0]d, %d)",
		ROOM,
		alice.id,
		bob.id,
	)
	signers := [3]common.MessageSigner {
		common.MessageSigningKey_signer(signingKey(alice, phone)),
		common.MessageSigningKey_signer(signingKey(alice, desk)),
		common.MessageSigningKey_signer(signingKey(alice, phone)),
	}
	request := databaseTestPlainRoomPost(ROOM, alice.id, "")
	request.signature = {}
	request.sealed = slice.clone([]u8{2, 7, 1})
	defer delete(request.sealed)
	request.epoch, request.chainId = 2, common.ChainID(databaseTestClientMessageID())
	request.deviceKey, request.signer = phone.key.device, signers[0]
	response := databaseExecuteRequest(world.conn, request)
	defer IPC__database_query_response_deinit(response)
	posted := response.result.(common.DatabasePostRoomChatMessageResult)
	assert(response.success && posted.storedMessage.id > 0, response.message)

	kinds := [3]common.SyncedItemKind{.Message, .Edit, .Tombstone}
	for kind, step in kinds {
		changeID := posted.changeId
		if step > 0 {
			changeRequest := common.DatabaseMessageChangeRequest {
				action                  = .EditRoom,
				actorUserId             = alice.id,
				roomId                  = ROOM,
				messageId               = posted.storedMessage.id,
				originalClientMessageId = request.clientMessageId,
				clientMessageId         = nextID(world),
				sealed                  = {2, 9, 1},
				epoch                   = 2,
				chainId                 = common.ChainID(databaseTestClientMessageID()),
				deviceKey               = step == 1 ? desk.key.device : phone.key.device,
				signer                  = signers[step],
			}
			if kind == .Tombstone {
				changeRequest.action = .DeleteRoom
				changeRequest.clientMessageId = {}
				changeRequest.sealed = nil
				changeRequest.epoch, changeRequest.chainId = 0, {}
				changeRequest.signature = DATABASE_TEST_SIGNATURE
			}
			changed := databaseExecuteRequest(world.conn, changeRequest)
			defer IPC__database_query_response_deinit(changed)
			result := changed.result.(common.DatabaseMessageChangeResult)
			assert(
				changed.success && result.outcome == .Applied,
				fmt.tprintf("expected %v applied: %s %v", kind, changed.message, result.outcome),
			)
			changeID = result.changeId
		}
		for reader in ([]To{{alice, desk}, {bob, bobs}}) {
			got := syncChange(world, reader.account, reader.device, ROOM, 0, changeID)
			expected := SyncedChange{kind, signers[step], step == 1 ? 2 : 1}
			assert(got == expected, fmt.tprintf("expected %v, got %v", expected, got))
		}
	}
}

// What the server finds of a message or an edit whose answer was lost with the connection
// (database_unknown_outcomes.odin) is what that answer had: the sealed bytes without anybody's own
// wrap, the signer, and every device's wrap.
@(test)
testLostAnswersKeepEveryDevicesWrapAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := testWorld(t, "lost_device_answers")
	alice, desk := newAccount(world, "lost-alice")
	bob, bobs := newAccount(world, "lost-bob")
	phone := addDevice(world, &alice)
	tablet := addDevice(world, &bob)
	everyone := []To{{alice, desk}, {alice, phone}, {bob, bobs}, {bob, tablet}}

	lookup :: proc(
		world: World,
		alice, bob: Account,
		kind: common.UnknownOutcomeKind,
		id: common.ClientMessageID,
		messageID := 0,
	) -> common.DatabaseQueryResponse {
		response := databaseExecuteRequest(
			world.conn,
			common.DatabaseUnknownOutcomeRequest {
				kind = kind,
				actorUserId = alice.id,
				peerUserId = bob.id,
				messageId = messageID,
				clientMessageId = id,
			},
		)
		assert(response.success, fmt.tprintf("expected a lookup: %s", response.message))
		return response
	}
	// wraps are those of envelope, one for each of readers and in their order.
	expectWraps :: proc(
		wraps: []common.DirectMessageDeviceWrap,
		envelope: []u8,
		readers: []To,
		what: string,
	) {
		assert(
			len(wraps) == len(readers),
			fmt.tprintf("%s: expected %d wraps, got %d", what, len(readers), len(wraps)),
		)
		for reader in readers {
			wrap := common.directMessageWrapOf(wraps, reader.account.id, reader.device.key.device)
			assert(
				serverTestWrapIsOf(wrap, envelope, reader.account.id, reader.device.keys.keyID),
				fmt.tprintf("%s: expected the wrap of a device of %d", what, reader.account.id),
			)
		}
	}
	sent := post(world, alice, phone, bob, everyone)
	expectPosted(sent, .Stored, "a message for four devices")
	core := sent.envelope[:len(sent.envelope) - 4 * common.ENVELOPE_V3_WRAP_SIZE]
	byPhone := common.MessageSigningKey_signer(signingKey(alice, phone))
	{
		response := lookup(world, alice, bob, .PostDirect, sent.message)
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabasePostDirectMessageResult)
		assert(
			found.outcome == .Stored &&
			found.storedMessage.id == sent.id &&
			string(found.storedMessage.envelope) == string(core) &&
			len(found.storedMessage.ownWrap) == 0 &&
			found.storedMessage.signer == byPhone,
			fmt.tprintf("expected the message as it was answered, got %v", found),
		)
		expectWraps(found.wraps[:], sent.envelope, everyone, "the message")
		assert(len(found.editWraps) == 0, "expected no wraps of an edit there is not")
		for wrap, index in found.wraps {
			answered := sent.wraps[index]
			assert(
				wrap.userId == answered.userId &&
				wrap.deviceKey == answered.deviceKey &&
				string(wrap.ownWrap) == string(answered.ownWrap),
				fmt.tprintf("expected wrap %d as it was answered", index),
			)
		}
	}

	// An edit by the other device, which leaves bob's tablet out.
	three := everyone[:3]
	edited := editDirect(world, alice, desk, bob, sent, three, {tablet})
	assert(edited.outcome == .Applied, fmt.tprintf("expected the edit, got %v", edited.outcome))
	editCore := edited.envelope[:len(edited.envelope) - 3 * common.ENVELOPE_V3_WRAP_SIZE]
	byDesk := common.MessageSigningKey_signer(signingKey(alice, desk))
	{
		response := lookup(world, alice, bob, .EditDirect, edited.message, sent.id)
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabaseMessageChangeResult)
		assert(
			found.outcome == .Applied &&
			string(found.edit.sealed) == string(editCore) &&
			len(found.edit.ownWrap) == 0 &&
			found.edit.signer == byDesk,
			fmt.tprintf("expected the edit as it was answered, got %v", found),
		)
		expectWraps(found.wraps[:], edited.envelope, three, "the edit")
	}
	// The message, for readers who heard of neither.
	{
		response := lookup(world, alice, bob, .PostDirect, sent.message)
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabasePostDirectMessageResult)
		expectWraps(found.wraps[:], sent.envelope, everyone, "the edited message")
		expectWraps(found.editWraps[:], edited.envelope, three, "the edit with its message")
		assert(
			found.storedMessage.signer == byPhone && found.storedMessage.lastEdit.signer == byDesk,
			"expected both signers",
		)
	}

	deleted := deleteDirect(world, alice, desk, bob, sent, byDesk)
	assert(deleted == .Applied, fmt.tprintf("expected the delete, got %v", deleted))
	{
		response := lookup(world, alice, bob, .DeleteDirect, {}, sent.id)
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabaseMessageChangeResult)
		assert(
			found.outcome == .Applied && found.deletion.signer == byDesk && len(found.wraps) == 0,
			fmt.tprintf("expected the delete with its signer, got %v", found),
		)
	}
	{
		response := lookup(world, alice, bob, .PostDirect, sent.message)
		defer IPC__database_query_response_deinit(response)
		found := response.result.(common.DatabasePostDirectMessageResult)
		assert(
			found.storedMessage.deleted &&
			len(found.storedMessage.envelope) == 0 &&
			!common.messageSignerIsSet(found.storedMessage.signer) &&
			len(found.wraps) == 0 &&
			len(found.editWraps) == 0,
			fmt.tprintf("expected nothing of a deleted message, got %v", found),
		)
	}
}
