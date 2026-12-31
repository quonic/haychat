#+private file
package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// Messages between the computers of one account (#86 package MD6, protocol 59, migration 38)
// against a real PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1.

World :: DeviceTestWorld
Account :: DeviceTestAccount
Device :: DeviceTestDevice

fieldsOf :: proc(world: World, account: Account, device: Device) -> common.OwnDeviceAADFields {
	return {world.serverKey, account.key.public, device.key.device}
}

// A message with one item of length bytes, for the devices to of the account.
seal :: proc(world: World, account: Account, from: Device, length: int, to: ..Device) -> []u8 {
	content := make([]u8, length, context.temp_allocator)
	for &value, index in content {
		value = u8(index * 7)
	}
	plaintext := make([]u8, common.OWN_DEVICE_PLAINTEXT_MAX_BYTES, context.temp_allocator)
	items := common.ownItemsWriter(plaintext, 1_800_000_000_000)
	assert(common.OwnItemsWriter_add(&items, {.Contact, content}), "expected the item to fit")
	recipients := make([]common.EnvelopeRecipient, len(to), context.temp_allocator)
	for device, index in to {
		recipients[index] = {
			account.id,
			device.keys.encryption.publicKey,
			device.keys.kemEncapsulation,
		}
	}
	buffer := make([]u8, common.OWN_DEVICE_ENVELOPE_MAX_BYTES, context.temp_allocator)
	n, err := common.sealOwnDeviceMessage(
		fieldsOf(world, account, from),
		common.OwnItemsWriter_plaintext(items),
		recipients,
		deviceTestSigningKey(account, from),
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected the message to seal, got %v", err))
	return buffer[:n]
}

run :: proc(
	world: World,
	request: common.DatabaseOwnDevicesRequest,
) -> common.DatabaseOwnDevicesResult {
	response := databaseExecuteRequest(world.conn, request)
	result, ok := response.result.(common.DatabaseOwnDevicesResult)
	assert(
		response.success && ok && result.action == request.action,
		fmt.tprintf("expected an answer to %v: %s", request.action, response.message),
	)
	delete(response.message)
	return result
}

storeSigned :: proc(
	world: World,
	account: Account,
	from: Device,
	envelope: []u8,
	signer: common.MessageSigner,
	urgent := false,
) -> common.DatabaseOwnDevicesResult {
	return run(
		world,
		{
			action = .Store,
			userId = account.id,
			deviceKey = from.key.device,
			urgent = urgent,
			envelope = envelope,
			signer = signer,
		},
	)
}

store :: proc(
	world: World,
	account: Account,
	from: Device,
	envelope: []u8,
	urgent := false,
) -> common.DatabaseOwnDevicesResult {
	signer := common.MessageSigningKey_signer(deviceTestSigningKey(account, from))
	return storeSigned(world, account, from, envelope, signer, urgent)
}

expectStored :: proc(
	world: World,
	account: Account,
	from: Device,
	envelope: []u8,
	expected: common.OwnDeviceMessageResult,
	what: string,
	urgent := false,
) -> (
	id: int,
) {
	result := store(world, account, from, envelope, urgent)
	defer common.DatabaseOwnDevicesResult_deinit(&result)
	assert(result.result == expected, fmt.tprintf("%s: got %v", what, result.result))
	assert((result.id > 0) == (expected == .Stored), what)
	return result.id
}

fetch :: proc(
	world: World,
	account: Account,
	device: Device,
	afterID := 0,
) -> common.DatabaseOwnDevicesResult {
	return run(
		world,
		{
			action = .Fetch,
			userId = account.id,
			deviceKey = device.key.device,
			afterId = afterID,
		},
	)
}

confirm :: proc(world: World, account: Account, device: Device, missed: bool, ids: ..int) {
	list := make([dynamic]int, context.temp_allocator)
	append(&list, ..ids)
	result := run(
		world,
		{
			action = .Confirm,
			userId = account.id,
			deviceKey = device.key.device,
			ids = list,
			missed = missed,
		},
	)
	common.DatabaseOwnDevicesResult_deinit(&result)
}

// Which messages wait for a device, as "1,2,3", with a "+" when messages were dropped.
expectWaiting :: proc(
	world: World,
	account: Account,
	device: Device,
	expected: string,
	what: string,
) {
	result := fetch(world, account, device)
	defer common.DatabaseOwnDevicesResult_deinit(&result)
	text := strings.builder_make(context.temp_allocator)
	for message, index in result.messages {
		fmt.sbprintf(&text, "%s%d", index > 0 ? "," : "", message.id)
	}
	if result.missed {
		strings.write_byte(&text, '+')
	}
	got := strings.to_string(text)
	assert(got == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, got))
}

// device can open what it was handed, and the item in it has length bytes.
expectOpens :: proc(
	world: World,
	account: Account,
	from, device: Device,
	message: common.OwnDeviceMessage,
	length: int,
) {
	buffer: [common.SEALED_ENVELOPE_CIPHERTEXT_MAX_BYTES]u8
	key, _ := common.messageSignerKeyOfDevice(
		message.signer,
		account.key.public,
		from.key.device,
	)
	plaintext, err := common.openOwnDeviceMessage(
		message.envelope,
		fieldsOf(world, account, from),
		key,
		account.id,
		device.keys.encryption,
		common.directMessageOwnWrap(message.ownWrap),
		device.keys.kemDecapsulation,
		buffer[:],
	)
	assert(err == .None, fmt.tprintf("expected the message to open, got %v", err))
	items, itemsErr := common.readOwnItems(plaintext)
	item, more := common.OwnItems_next(&items)
	assert(
		itemsErr == .None && more && item.kind == .Contact && len(item.content) == length,
		"expected the item",
	)
}

rowCounts :: proc(world: World) -> string {
	return databaseAdminTestValue(
		world.conn,
		"SELECT (SELECT count(*) FROM own_device_messages) || ' ' || " +
		"(SELECT count(*) FROM own_device_message_wraps)",
	)
}

expectRows :: proc(world: World, expected, what: string) {
	got := rowCounts(world)
	assert(got == expected, fmt.tprintf("%s: expected %q rows, got %q", what, expected, got))
}

@(test)
testOwnDeviceMessagesWaitForEveryDeviceAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "own_devices_store")
	anna, laptop := deviceTestAccount(world, "own-anna")
	desk := deviceTestAdd(world, &anna)
	phone := deviceTestAdd(world, &anna)

	// The answer has what the router hands to each device that is online.
	first := store(world, anna, laptop, seal(world, anna, laptop, 100, desk, phone))
	defer common.DatabaseOwnDevicesResult_deinit(&first)
	assert(
		first.result == .Stored && len(first.recipients) == 2 && len(first.full) == 0,
		fmt.tprintf("expected it stored for two devices, got %v", first.result),
	)
	for device in ([]Device{desk, phone}) {
		live := common.OwnDeviceMessage {
			id       = first.id,
			envelope = first.core,
			ownWrap  = common.directMessageWrapOf(
				first.recipients[:],
				anna.id,
				device.key.device,
			),
			signer   = first.signer,
		}
		expectOpens(world, anna, laptop, device, live, 100)
	}
	expectWaiting(world, anna, laptop, "", "nothing for the sender")

	// The same from the database, oldest first, also a part of what waits.
	second := expectStored(
		world,
		anna,
		phone,
		seal(world, anna, phone, 300, desk),
		.Stored,
		"for one",
	)
	page := fetch(world, anna, desk)
	defer common.DatabaseOwnDevicesResult_deinit(&page)
	assert(
		len(page.messages) == 2 && !page.hasMore && !page.missed &&
		page.messages[0].id == first.id && page.messages[1].id == second,
		"expected both messages in order",
	)
	expectOpens(world, anna, laptop, desk, page.messages[0], 100)
	expectOpens(world, anna, phone, desk, page.messages[1], 300)
	rest := fetch(world, anna, desk, first.id)
	defer common.DatabaseOwnDevicesResult_deinit(&rest)
	assert(len(rest.messages) == 1 && rest.messages[0].id == second, "expected what is newer")

	// Each device confirms for itself, twice does nothing, and what the last one confirms goes.
	expectRows(world, "2 3", "before")
	confirm(world, anna, desk, false, first.id, first.id, 999_999)
	expectWaiting(world, anna, desk, fmt.tprintf("%d", second), "one confirmed")
	expectWaiting(world, anna, phone, fmt.tprintf("%d", first.id), "not for the phone")
	expectRows(world, "2 2", "one confirmed")
	confirm(world, anna, desk, false, first.id)
	confirm(world, anna, laptop, false, first.id, second)
	expectRows(world, "2 2", "nobody confirms for another device")
	confirm(world, anna, phone, false, first.id)
	expectRows(world, "1 1", "the last one confirmed")
	confirm(world, anna, desk, false, second)
	expectRows(world, "0 0", "all confirmed")

	// More than a page.
	last := 0
	for _ in 0 ..= common.OWN_DEVICE_MESSAGES_PAGE_MAX {
		envelope := seal(world, anna, laptop, 10, desk)
		last = expectStored(world, anna, laptop, envelope, .Stored, "a page of them")
	}
	full := fetch(world, anna, desk)
	defer common.DatabaseOwnDevicesResult_deinit(&full)
	assert(
		len(full.messages) == common.OWN_DEVICE_MESSAGES_PAGE_MAX && full.hasMore,
		"expected a full page and more behind it",
	)
	behind := fetch(world, anna, desk, full.messages[len(full.messages) - 1].id)
	defer common.DatabaseOwnDevicesResult_deinit(&behind)
	assert(
		len(behind.messages) == 1 && !behind.hasMore && behind.messages[0].id == last,
		"expected the last one",
	)
}

@(test)
testOwnDeviceMessagesAreRefusedAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "own_devices_refuse")
	anna, laptop := deviceTestAccount(world, "own-anna")
	older := anna
	desk := deviceTestAdd(world, &anna)
	bob, bobs := deviceTestAccount(world, "own-bob")

	refuse :: proc(
		world: World,
		account: Account,
		from: Device,
		envelope: []u8,
		expected: common.OwnDeviceMessageResult,
		what: string,
	) {
		expectStored(world, account, from, envelope, expected, what)
		expectRows(world, "0 0", what)
	}

	refuse(world, anna, laptop, seal(world, anna, laptop, 10, laptop), .Invalid, "for itself")
	refuse(
		world,
		anna,
		laptop,
		seal(world, anna, laptop, 10, desk, laptop),
		.Invalid,
		"for itself too",
	)
	// The router sees to it that the wraps name the sender's own account; the statement asks again.
	refuse(
		world,
		anna,
		laptop,
		seal(world, anna, laptop, 10, bobs),
		.OutdatedKeys,
		"for another account's device",
	)
	{
		named := anna
		named.id = bob.id
		envelope := seal(world, named, laptop, 10, bobs)
		refuse(world, anna, laptop, envelope, .Invalid, "for another account")
	}
	unknown := deviceTestDevice()
	refuse(
		world,
		anna,
		laptop,
		seal(world, anna, laptop, 10, desk, unknown),
		.OutdatedKeys,
		"for a device that nobody added",
	)
	// The desk makes a new key; what names the one before is not stored.
	before := seal(world, anna, laptop, 10, desk)
	renewed := desk
	renewed.keys = serverTestKeys()
	deviceTestPublish(world, anna, renewed, 2)
	refuse(world, anna, laptop, before, .OutdatedKeys, "for the key before")

	// A signer without a list although the account has one, and one with a list that nobody has.
	refuse(
		world,
		older,
		laptop,
		seal(world, older, laptop, 10, renewed),
		.UnknownDeviceList,
		"without the list",
	)
	ahead := anna
	ahead.entries = make([dynamic]common.DeviceEntry, context.temp_allocator)
	append(&ahead.entries, ..anna.entries[:])
	deviceTestAdd(world, &ahead, stored = false)
	refuse(
		world,
		ahead,
		laptop,
		seal(world, ahead, laptop, 10, renewed),
		.UnknownDeviceList,
		"with a list that the server does not have",
	)

	// A device that is not on the list, and the account key in place of one that is.
	refuse(
		world,
		anna,
		unknown,
		seal(world, anna, unknown, 10, renewed),
		.Invalid,
		"from a device that nobody added",
	)

	// A banned account stores nothing.
	devicesTestExec(world.conn, "UPDATE users SET banned_at = now() WHERE id = %d", anna.id)
	refuse(
		world,
		anna,
		laptop,
		seal(world, anna, laptop, 10, renewed),
		.Invalid,
		"from a banned account",
	)
}

// A device's room is shared out: each of the others has its own quarter, of which the last part is
// for what is urgent.
@(test)
testOwnDeviceMailboxHasRoomForEveryoneAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "own_devices_mailbox")
	anna, laptop := deviceTestAccount(world, "own-anna")
	desk := deviceTestAdd(world, &anna)
	phone := deviceTestAdd(world, &anna)

	envelope := seal(world, anna, laptop, 7000, desk)
	parts: DatabaseDirectEnvelope
	databaseSplitDirectEnvelope(envelope, &parts)
	cost := common.ownDeviceMessageCost(len(parts.core))
	// All but one of them at once: the statement asks for the sum, not for the number.
	fill :: proc(world: World, count: int) {
		devicesTestExec(
			world.conn,
			"WITH one AS (SELECT * FROM own_device_messages ORDER BY id LIMIT 1), " +
			"many AS (INSERT INTO own_device_messages (sender_device_id, signer, envelope, " +
			"wrap_hashes, urgent) SELECT sender_device_id, signer, envelope, wrap_hashes, urgent " +
			"FROM one, generate_series(1, %d) RETURNING id) " +
			"INSERT INTO own_device_message_wraps (device_id, message_id, position, wrap) " +
			"SELECT w.device_id, many.id, 0, w.wrap FROM many, own_device_message_wraps w " +
			"WHERE w.message_id = (SELECT id FROM one)",
			count,
		)
	}
	normal := ownDeviceMailboxRoom(false) / cost
	urgent := ownDeviceMailboxRoom(true) / cost
	assert(
		urgent > normal + 20 &&
		urgent * cost * common.OWN_DEVICE_RECIPIENTS_MAX <= common.OWN_DEVICE_MAILBOX_MAX_BYTES,
		"expected four full quarters to be the room of a device",
	)
	expectStored(world, anna, laptop, envelope, .Stored, "the first")
	fill(world, normal - 2)
	expectStored(world, anna, laptop, envelope, .Stored, "the last with room")

	refused := store(world, anna, laptop, seal(world, anna, laptop, 7000, desk, phone))
	defer common.DatabaseOwnDevicesResult_deinit(&refused)
	assert(
		refused.result == .MailboxFull && refused.id == 0 &&
		len(refused.full) == 1 && refused.full[0] == desk.key.device,
		fmt.tprintf("expected the desk's room to be full, got %v", refused),
	)
	expectWaiting(world, anna, phone, "", "a message without room is not stored for anybody")

	// The phone has a quarter of its own, and so has the laptop for the phone.
	fromPhone := seal(world, anna, phone, 7000, desk)
	expectStored(world, anna, phone, fromPhone, .Stored, "another sender's quarter")
	toPhone := seal(world, anna, laptop, 7000, phone)
	expectStored(world, anna, laptop, toPhone, .Stored, "another device's room")

	expectStored(world, anna, laptop, envelope, .Stored, "what is urgent", urgent = true)
	fill(world, urgent - normal - 1)
	expectStored(world, anna, laptop, envelope, .MailboxFull, "the whole quarter", urgent = true)

	// Room again once the desk has confirmed some.
	page := fetch(world, anna, desk)
	defer common.DatabaseOwnDevicesResult_deinit(&page)
	confirm(world, anna, desk, false, page.messages[0].id)
	expectStored(world, anna, laptop, envelope, .Stored, "room again", urgent = true)
}

@(test)
testOwnDeviceMessagesGoWithAgeAndDevicesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	world := deviceTestWorld(t, "own_devices_cleanup")
	anna, laptop := deviceTestAccount(world, "own-anna")
	desk := deviceTestAdd(world, &anna)
	phone := deviceTestAdd(world, &anna)
	expire :: proc(world: World) -> int {
		result := run(world, {action = .Expire})
		defer common.DatabaseOwnDevicesResult_deinit(&result)
		return result.expired
	}
	envelope := seal(world, anna, laptop, 10, desk, phone)
	old := expectStored(world, anna, laptop, envelope, .Stored, "an old one")
	young := expectStored(world, anna, laptop, envelope, .Stored, "a young one")
	confirm(world, anna, phone, false, old)
	devicesTestExec(
		world.conn,
		"UPDATE own_device_messages SET stored_at = now() - interval '29 days 23 hours' " +
		"WHERE id = %d",
		old,
	)
	assert(expire(world) == 0, "expected everything to stay for 30 days")
	devicesTestExec(
		world.conn,
		"UPDATE own_device_messages SET stored_at = now() - interval '30 days 1 minute' " +
		"WHERE id = %d",
		old,
	)
	assert(expire(world) == 1, "expected the old one to go")
	assert(expire(world) == 0, "expected nothing more")

	// Only the device that had not come for it missed something, until it says that it knows.
	expectWaiting(world, anna, phone, fmt.tprintf("%d", young), "the phone had it")
	expectWaiting(world, anna, desk, fmt.tprintf("%d+", young), "the desk missed it")
	confirm(world, anna, desk, false, young)
	expectWaiting(world, anna, desk, "+", "it did not say that it knows")
	confirm(world, anna, phone, true)
	expectWaiting(world, anna, desk, "+", "another device said it")
	confirm(world, anna, desk, true)
	expectWaiting(world, anna, desk, "", "it knows")
	expectRows(world, "1 1", "the young one still waits for the phone")

	// A removed device takes along what is for it, and what it sent.
	fromPhone := seal(world, anna, phone, 10, laptop, desk)
	expectStored(world, anna, phone, fromPhone, .Stored, "from the phone")
	both := expectStored(world, anna, laptop, envelope, .Stored, "for both")
	expectRows(world, "3 5", "before the removal")
	deviceTestRemove(world, &anna, phone)
	expectRows(world, "1 1", "after it")
	expectWaiting(world, anna, desk, fmt.tprintf("%d", both), "what was for both stays for one")
	expectWaiting(world, anna, laptop, "", "nothing from the removed device")
	expectWaiting(world, anna, phone, "", "nothing for the removed device")
	{
		envelope := seal(world, anna, laptop, 10, phone)
		expectStored(world, anna, laptop, envelope, .OutdatedKeys, "to a removed device")
		envelope = seal(world, anna, phone, 10, desk)
		expectStored(world, anna, phone, envelope, .Invalid, "from a removed device")
	}

	// The account takes the rest along.
	devicesTestExec(world.conn, "DELETE FROM users WHERE id = %d", anna.id)
	expectRows(world, "0 0", "no account")
}

// The migration adds to a database in use and changes nothing in it.
@(test)
testOwnDeviceMessagesMigrationAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	VERSION :: 38
	conn, _ := databaseMigrationTestOpen(t, "own_devices_before")
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:VERSION - 1])
	databaseDefaultRoomTestExec(
		conn,
		"fill version 37",
		"INSERT INTO users (nickname, public_key) VALUES ('before', sha256('before')); " +
		"INSERT INTO user_devices (user_id, device_key, device_tag) SELECT id, sha256('second'), " +
		"substring(sha256(sha256('second')) FROM 1 FOR 8) FROM users",
	)
	ROWS_SQL ::
		"SELECT string_agg((to_jsonb(d) - 'own_messages_missed')::text, ',' ORDER BY id) " +
		"FROM user_devices d"
	kept := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)
	rows := databaseMigrationTestValue(conn, ROWS_SQL)
	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:VERSION])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = VERSION - 1, version = VERSION},
		fmt.tprintf("expected only this migration to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:VERSION])
	assert(
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL) == kept &&
		databaseMigrationTestValue(conn, ROWS_SQL) == rows,
		"expected every message and device as it was",
	)
	missed := databaseMigrationTestValue(
		conn,
		"SELECT string_agg(own_messages_missed::text, ',') FROM user_devices",
	)
	assert(missed == "false" || missed == "false,false", "expected that nobody missed anything")
}
