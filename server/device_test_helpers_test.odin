package server

import "../common"
import "core:fmt"
import "core:testing"
import "pg"

// Accounts with several devices, whose lists and keys a real PostgreSQL has, for the tests of
// messages (database_message_devices_test.odin) and rooms (database_room_devices_test.odin).

DeviceTestDevice :: struct {
	key:  DevicesTestKey,
	keys: ServerTestKeys,
}

// An account with the lists that it knows itself. The server may know fewer.
DeviceTestAccount :: struct {
	id:      int,
	key:     DevicesTestKey,
	list:    []u8, // the newest, nil for none
	entries: [dynamic]common.DeviceEntry,
}

DeviceTestWorld :: struct {
	conn:      pg.Conn,
	serverKey: common.IdentityPublicKeyBytes,
	lastID:    ^u8,
}

deviceTestWorld :: proc(t: ^testing.T, label: string) -> (world: DeviceTestWorld) {
	world.conn = databaseAdminTestOpen(t, label)
	_, serverKey, ok := common.generateIdentityKeyPair()
	assert(ok, "expected the server's key")
	world.serverKey = serverKey
	world.lastID = new(u8, context.temp_allocator)
	return
}

deviceTestDevice :: proc() -> DeviceTestDevice {
	return {devicesTestKey(), serverTestKeys()}
}

// An account whose only device is its account key.
deviceTestAccount :: proc(
	world: DeviceTestWorld,
	name: string,
) -> (
	account: DeviceTestAccount,
	first: DeviceTestDevice,
) {
	first = deviceTestDevice()
	account.key = first.key
	account.id = devicesTestSignIn(world.conn, account.key, first.key, nickname = name).userId
	account.entries.allocator = context.temp_allocator
	append(&account.entries, common.DeviceEntry{first.key.device, DEVICES_TEST_CREATED, 0})
	deviceTestPublish(world, account, first)
	return
}

// Signs the account's next list, one second after the last. The server gets it when stored is set.
deviceTestNextList :: proc(world: DeviceTestWorld, account: ^DeviceTestAccount, stored := true) {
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

deviceTestAdd :: proc(
	world: DeviceTestWorld,
	account: ^DeviceTestAccount,
	stored := true,
) -> (
	device: DeviceTestDevice,
) {
	device = deviceTestDevice()
	addedAt := DEVICES_TEST_CREATED + u64(len(account.entries))
	append(&account.entries, common.DeviceEntry{device.key.device, addedAt, 0})
	deviceTestNextList(world, account, stored)
	if stored {
		deviceTestPublish(world, account^, device)
	}
	return
}

deviceTestRemove :: proc(
	world: DeviceTestWorld,
	account: ^DeviceTestAccount,
	device: DeviceTestDevice,
	stored := true,
) {
	for &entry in account.entries {
		if entry.deviceKey == device.key.device {
			entry.removedAt = DEVICES_TEST_CREATED + 100
		}
	}
	deviceTestNextList(world, account, stored)
}

deviceTestListNames :: proc(account: DeviceTestAccount) -> common.DeviceListNames {
	if account.list == nil {
		return {}
	}
	return devicesTestNames(account.list)
}

deviceTestPublish :: proc(
	world: DeviceTestWorld,
	account: DeviceTestAccount,
	device: DeviceTestDevice,
	createdAt := u64(1),
) {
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
				deviceLists = deviceTestListNames(account),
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

deviceTestSigningKey :: proc(
	account: DeviceTestAccount,
	device: DeviceTestDevice,
) -> common.MessageSigningKey {
	return {
		privateKey = device.key.private,
		accountKey = account.key.public,
		lists = deviceTestListNames(account),
	}
}

// Lets account's device write in a room without a real member log, on chain: the statements ask
// room_log_devices and room_key_envelopes.
deviceTestStoreChain :: proc(
	world: DeviceTestWorld,
	roomID, epoch: int,
	account: DeviceTestAccount,
	device: DeviceTestDevice,
	chain: common.ChainID,
) {
	key, chain := device.key.device, chain
	devicesTestExec(
		world.conn,
		"INSERT INTO room_log_devices (room_id, user_id, device_key, from_version) " +
		"VALUES (%d, %d, decode('%s', 'hex'), 0) ON CONFLICT DO NOTHING; " +
		"INSERT INTO room_key_envelopes (room_id, epoch, sender_user_id, chain_id, " +
		"recipient_user_ids, envelope, wrap_hashes, log_hash, device_key, signer) " +
		"VALUES (%[0]d, %[3]d, %[1]d, decode('%[4]s', 'hex'), ARRAY[%[1]d]::bigint[], " +
		"'\\x03', sha256(''), sha256('entry'), decode('%[2]s', 'hex'), '\\x0102030405060708')",
		roomID,
		account.id,
		databaseTempHex(key[:]),
		epoch,
		databaseTempHex(chain[:]),
	)
}

deviceTestNextID :: proc(world: DeviceTestWorld) -> (id: common.ClientMessageID) {
	world.lastID^ += 1
	id[0], id[15] = world.lastID^, 0xD5
	return
}
