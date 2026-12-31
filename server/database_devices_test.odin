package server

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "pg"

// Runs the device statements (#86, protocol 50, migration 28) against a real PostgreSQL when
// HAYCHAT_DATABASE_SQL_TEST=1 (dev/live-proof.sh --all and --sql). The statements do not know the
// gate (DEVICE_LISTS_ENABLED is the router's), so these run in a normal build.

DEVICES_TEST_CREATED :: u64(1_700_000_000)

// The migration's number is the only thing about it that a merge may change.
DEVICES_VERSION :: 28

DevicesTestKey :: struct {
	private: common.IdentityPrivateKeyBytes,
	public:  common.IdentityPublicKeyBytes,
	device:  common.DevicePublicKeyBytes,
}

devicesTestKey :: proc() -> (key: DevicesTestKey) {
	ok: bool
	key.private, key.public, ok = common.generateIdentityKeyPair()
	assert(ok, "expected a test key")
	key.device = common.DevicePublicKeyBytes(key.public)
	return
}

// A list signed by account, in the temp allocator.
devicesTestList :: proc(
	account: DevicesTestKey,
	createdAt: u64,
	entries: ..common.DeviceEntry,
) -> []u8 {
	sorted := slice.clone(entries, context.temp_allocator)
	slice.sort_by(sorted, proc(a, b: common.DeviceEntry) -> bool {
		a, b := a, b
		return string(a.deviceKey[:]) < string(b.deviceKey[:])
	})
	buffer := make([]u8, common.DEVICE_LIST_MAX_BYTES, context.temp_allocator)
	n, err := common.signDeviceList(account.private, createdAt, sorted, buffer)
	assert(err == .None, fmt.tprintf("expected the list to be signed, got %v", err))
	return buffer[:n]
}

devicesTestNames :: proc(lists: ..[]u8) -> (names: common.DeviceListNames) {
	names.count = len(lists)
	for list, index in lists {
		names.names[index] = common.deviceListName(common.hashDeviceList(list))
	}
	slice.sort_by(names.names[:names.count], proc(a, b: common.DeviceListName) -> bool {
		a, b := a, b
		return string(a[:]) < string(b[:])
	})
	return
}

// The lists in the form of a request, which owns nothing here (temp allocator).
devicesTestLists :: proc(lists: ..[]u8) -> [dynamic][]u8 {
	list := make([dynamic][]u8, 0, len(lists), context.temp_allocator)
	append(&list, ..lists)
	return list
}

// Signs in, and moves what the answer owns to the temp allocator.
devicesTestSignIn :: proc(
	conn: pg.Conn,
	account: DevicesTestKey,
	device: DevicesTestKey,
	lists: ..[]u8,
	nickname := "dev-alice",
	rename := false,
) -> common.DatabaseUserIdentityResult {
	response := databaseExecuteRequest(
		conn,
		common.DatabaseUserIdentityRequest {
			nickname = nickname,
			publicKey = account.public,
			deviceKey = device.device,
			renameAccount = rename,
			deviceLists = devicesTestLists(..lists),
		},
	)
	defer IPC__database_query_response_deinit(response)
	identity, ok := response.result.(common.DatabaseUserIdentityResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the identity statement to run: %s", response.message),
	)
	identity.nickname = strings.clone(identity.nickname, context.temp_allocator)
	identity.previousNickname = ""
	identity.banReason, identity.decisionReason = "", ""
	identity.roleIds = nil
	identity.declinedRequest = {}
	identity.device.signIn.listNames = slice.clone_to_dynamic(
		identity.device.signIn.listNames[:],
		context.temp_allocator,
	)
	identity.device.lists = devicesTestCopy(identity.device.lists[:])
	identity.device.changed.lists = devicesTestCopy(identity.device.changed.lists[:])
	identity.device.changed.devices = slice.clone_to_dynamic(
		identity.device.changed.devices[:],
		context.temp_allocator,
	)
	identity.device.seen = slice.clone_to_dynamic(identity.device.seen[:], context.temp_allocator)
	return identity
}

@(private = "file")
devicesTestCopy :: proc(lists: [][]u8) -> [dynamic][]u8 {
	context.allocator = context.temp_allocator
	return common.deviceListsClone(lists)
}

devicesTestRun :: proc(
	conn: pg.Conn,
	request: common.DatabaseDevicesRequest,
) -> common.DatabaseDevicesResult {
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabaseDevicesResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the devices request to run: %s", response.message),
	)
	result.lists = devicesTestCopy(result.lists[:])
	result.changed.lists = devicesTestCopy(result.changed.lists[:])
	result.changed.devices = slice.clone_to_dynamic(
		result.changed.devices[:],
		context.temp_allocator,
	)
	return result
}

devicesTestStore :: proc(
	conn: pg.Conn,
	requesterID: int,
	account: DevicesTestKey,
	lists: ..[]u8,
) -> common.DatabaseDevicesResult {
	return devicesTestRun(
		conn,
		{
			action = .Store,
			requesterUserId = requesterID,
			accountKey = account.public,
			lists = devicesTestLists(..lists),
		},
	)
}

// The bundle of one device: databaseKeysTestRequest's, for device and with the names of lists.
@(private = "file")
devicesTestBundle :: proc(
	conn: pg.Conn,
	userID: int,
	device: DevicesTestKey,
	fill: u8,
	lists: ..[]u8,
) -> common.DatabasePublishEncryptionKeyRequest {
	request := databaseKeysTestRequest(conn, userID, fill)
	request.deviceKey = device.device
	request.bundle.deviceTag = common.deviceTag(device.device)
	request.bundle.deviceLists = devicesTestNames(..lists)
	return request
}

@(private = "file")
devicesTestPublish :: proc(
	conn: pg.Conn,
	request: common.DatabasePublishEncryptionKeyRequest,
) -> common.DatabasePublishEncryptionKeyResult {
	response := databaseExecuteRequest(conn, request)
	defer IPC__database_query_response_deinit(response)
	result, ok := response.result.(common.DatabasePublishEncryptionKeyResult)
	assert(response.success && ok, fmt.tprintf("expected a publish to run: %s", response.message))
	return result
}

devicesTestExec :: proc(conn: pg.Conn, format: string, args: ..any) {
	databaseDefaultRoomTestExec(conn, "devices test", fmt.tprintf(format, ..args))
}

devicesTestExpect :: proc(conn: pg.Conn, what: string, expected: string, query: string) {
	value := databaseAdminTestValue(conn, query)
	assert(value == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, value))
}

// "name added removed|..." of the account's devices, by id.
@(private = "file")
devicesTestRows :: proc(conn: pg.Conn, userID: int) -> string {
	return databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT COALESCE(string_agg(added_at || ' ' || removed_at || ' ' || sign_in_given " +
			"|| ' ' || sign_in_confirmed, '|' ORDER BY id), '') FROM user_devices " +
			"WHERE user_id = %d",
			userID,
		),
	)
}

@(test)
testDevicesMigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[DEVICES_VERSION - 1]
	assert(
		migration.version == DEVICES_VERSION && migration.name == "devices",
		fmt.tprintf("expected the devices migration, got %v", migration),
	)
	assert(
		!strings.contains(migration.sql, "DROP TABLE") &&
		!strings.contains(migration.sql, "DROP COLUMN"),
		"expected the devices migration to drop no table or column",
	)
	// The sizes of a list with one entry and of one with DEVICES_EVER_MAX.
	sizes := fmt.tprintf(
		"octet_length(list) BETWEEN %d AND %d",
		common.deviceListSize(1),
		common.DEVICE_LIST_MAX_BYTES,
	)
	assert(strings.contains(migration.sql, sizes), "expected the sizes of a device list")
	names := fmt.tprintf(
		"octet_length(device_lists) <= %d AND octet_length(device_lists) %% %d = 0",
		common.DEVICE_LISTS_NAMED_MAX * common.DEVICE_LIST_NAME_SIZE,
		common.DEVICE_LIST_NAME_SIZE,
	)
	assert(strings.contains(migration.sql, names), "expected the sizes of a bundle's names")
}

@(test)
testDevicesMigrationUpgradesVersion27AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, _ := databaseMigrationTestOpen(t, "devices_migration")
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:DEVICES_VERSION - 1])
	// 1 and 2 have a key and a bundle, 3 a key alone, 4 neither, 5 a bundle that nobody can check,
	// and 6 a key of a size that no key has.
	databaseDefaultRoomTestExec(
		conn,
		"fill the schema before the devices",
		"INSERT INTO users (id, nickname, public_key) VALUES " +
		"(1, 'm-one', sha256('one')), (2, 'm-two', sha256('two')), " +
		"(3, 'm-three', sha256('three')), (4, 'm-four', NULL), (5, 'm-five', NULL), " +
		"(6, 'm-six', '\\x06'); " +
		"SELECT setval(pg_get_serial_sequence('users', 'id'), 6); " +
		"INSERT INTO user_encryption_keys (user_id, encryption_public_key, created_at_unix, " +
		"signature, updated_at, kem_algorithm, kem_public_key) VALUES " +
		"(1, sha256('e1'), 11, decode(repeat('01', 64), 'hex'), '2026-01-01', 1, " +
		"decode(repeat('0a', 1184), 'hex')), " +
		"(2, sha256('e2'), 12, decode(repeat('02', 64), 'hex'), '2026-01-02', NULL, NULL), " +
		"(5, sha256('e5'), 15, decode(repeat('05', 64), 'hex'), '2026-01-05', NULL, NULL)",
	)
	BUNDLES ::
		"SELECT string_agg(concat_ws(':', user_id, encode(encryption_public_key, 'hex'), " +
		"created_at_unix, encode(signature, 'hex'), updated_at, kem_algorithm, " +
		"md5(kem_public_key), 'id', encode(key_id, 'hex')), ',' ORDER BY user_id) " +
		"FROM user_encryption_keys WHERE user_id < 5"
	bundles := databaseMigrationTestValue(conn, BUNDLES)
	devicesTestExpect(
		conn,
		"the key names of protocol 49",
		"1:8,2:0",
		"SELECT string_agg(user_id || ':' || COALESCE(octet_length(key_id), 0), ',' " +
		"ORDER BY user_id) FROM user_encryption_keys WHERE user_id < 5",
	)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:DEVICES_VERSION])
	assert(
		outcome == DatabaseMigrationOutcome {
			previousVersion = DEVICES_VERSION - 1,
			version = DEVICES_VERSION,
		},
		fmt.tprintf("expected only the devices migration to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:DEVICES_VERSION])
	assert(
		databaseMigrationTestValue(conn, BUNDLES) == bundles,
		"expected the bundles of accounts with a key as they were",
	)
	devicesTestExpect(
		conn,
		"one device for every key",
		"1:m-one:0:0,2:m-two:0:0,3:m-three:0:0",
		"SELECT string_agg(concat_ws(':', d.user_id, u.nickname, d.added_at, d.removed_at), ',' " +
		"ORDER BY d.user_id) FROM user_devices d JOIN users u ON u.id = d.user_id " +
		"AND u.public_key = d.device_key",
	)
	devicesTestExpect(
		conn,
		"the bundles belong to those devices",
		"1:2:,2:2:",
		"SELECT string_agg(d.user_id || ':' || k.bundle_version || ':' || " +
		"encode(k.device_lists, 'hex'), ',' ORDER BY d.user_id) FROM user_encryption_keys k " +
		"JOIN user_devices d ON d.id = k.device_id AND d.user_id = k.user_id",
	)

	// The trigger: every way a key comes, changes and goes.
	COUNT :: "SELECT count(*)::text FROM user_devices d JOIN users u ON u.id = d.user_id " +
		"WHERE u.nickname = '%s' AND d.device_key = u.public_key"
	ALL :: "SELECT count(*)::text FROM user_devices d JOIN users u ON u.id = d.user_id " +
		"WHERE u.nickname = '%s'"
	devicesTestExec(conn, "INSERT INTO users (nickname, public_key) VALUES ('m-new', sha256('n'))")
	devicesTestExpect(conn, "a new account", "1", fmt.tprintf(COUNT, "m-new"))
	devicesTestExec(conn, "INSERT INTO users (nickname) VALUES ('m-keyless')")
	devicesTestExpect(conn, "a keyless account", "0", fmt.tprintf(ALL, "m-keyless"))
	devicesTestExec(
		conn,
		"UPDATE users SET public_key = sha256('k') WHERE nickname = 'm-keyless'; " +
		"UPDATE users SET public_key = sha256('s') WHERE nickname = 'm-six'",
	)
	devicesTestExpect(conn, "a keyless account's key", "1", fmt.tprintf(COUNT, "m-keyless"))
	devicesTestExpect(conn, "a key of the right size", "1", fmt.tprintf(COUNT, "m-six"))

	// A changed key: a second device and the lists go, the first is the new key, and the bundle
	// stays for the clients to refuse.
	devicesTestExec(
		conn,
		"INSERT INTO user_devices (user_id, device_key, device_tag, added_at) " +
		"SELECT 1, sha256('phone'), substring(sha256(sha256('phone')) FROM 1 FOR 8), 5; " +
		"UPDATE user_devices SET added_at = 5, sign_in_given = 9, sign_in_confirmed = 8 " +
		"WHERE user_id = 1; " +
		"INSERT INTO user_device_lists (user_id, list_hash, list, newest) " +
		"VALUES (1, sha256('l'), decode(repeat('00', 203), 'hex'), true); " +
		"UPDATE users SET nickname = 'm-uno' WHERE id = 1",
	)
	devicesTestExpect(conn, "a new name changes no device", "2", fmt.tprintf(ALL, "m-uno"))
	devicesTestExec(conn, "UPDATE users SET public_key = sha256('uno') WHERE id = 1")
	devicesTestExpect(conn, "a changed key", "1", fmt.tprintf(COUNT, "m-uno"))
	devicesTestExpect(conn, "only the changed key", "1", fmt.tprintf(ALL, "m-uno"))
	assert(devicesTestRows(conn, 1) == "0 0 0 0", "expected the new key to start from nothing")
	devicesTestExpect(
		conn,
		"the lists of the old key",
		"0",
		"SELECT count(*)::text FROM user_device_lists",
	)
	assert(databaseMigrationTestValue(conn, BUNDLES) == bundles, "expected the bundle to stay")
	devicesTestExec(conn, "UPDATE users SET public_key = NULL WHERE id IN (2, 3)")
	devicesTestExpect(
		conn,
		"no key, no device and no bundle",
		"0:0",
		"SELECT (SELECT count(*) FROM user_devices WHERE user_id IN (2, 3)) || ':' || " +
		"(SELECT count(*) FROM user_encryption_keys WHERE user_id IN (2, 3))",
	)
	devicesTestExec(conn, "DELETE FROM users WHERE id = 1")
	devicesTestExpect(
		conn,
		"a deleted account's rows",
		"0",
		"SELECT count(*)::text FROM user_encryption_keys",
	)

	probes := [?]string {
		"INSERT INTO user_devices (user_id, device_key, device_tag) VALUES (4, '\\x01', '\\x02')",
		"INSERT INTO user_devices (user_id, device_key, device_tag) " +
		"VALUES (4, sha256('x'), decode(repeat('00', 8), 'hex'))",
		"UPDATE user_devices SET removed_at = -1",
		"UPDATE user_devices SET sign_in_given = -1",
		"INSERT INTO user_device_lists (user_id, list_hash, list, newest) " +
		"VALUES (4, sha256('l'), '\\x00', true)",
		"INSERT INTO user_devices (user_id, device_key, device_tag) " +
		"SELECT user_id, device_key, device_tag FROM user_devices",
	}
	for probe in probes {
		refused := databaseMigrationTestValue(
			conn,
			fmt.tprintf(
				"DO $$ BEGIN %s; RAISE EXCEPTION 'accepted'; EXCEPTION WHEN check_violation " +
				"OR unique_violation THEN NULL; END $$; SELECT 'refused'",
				probe,
			),
		)
		assert(refused == "refused", fmt.tprintf("expected the checks to refuse %q", probe))
	}
	// The times are a list's u64 values.
	devicesTestExec(conn, "UPDATE user_devices SET added_at = %d", max(u64))
}

@(test)
testDeviceSignInAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "device_sign_in")
	alice, phone, laptop := devicesTestKey(), devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED

	// A device without a list, for an account that does not exist and for one that does, gets the
	// same answer, and nothing is created.
	stranger := devicesTestSignIn(conn, alice, phone)
	assert(
		stranger.device.status == .NotListed && stranger.userId == 0,
		fmt.tprintf("expected no answer but NotListed, got %v", stranger),
	)
	devicesTestExpect(conn, "no account", "0", "SELECT count(*)::text FROM users")

	first := devicesTestSignIn(conn, alice, alice)
	assert(
		first.created &&
		first.device.status == .Accepted &&
		first.device.signIn.number == 1 &&
		first.device.signIn.confirmed == 0 &&
		len(first.device.signIn.listNames) == 0 &&
		!first.device.changed.stored,
		fmt.tprintf("expected a new account's first sign-in, got %v", first.device),
	)
	userID := first.userId
	known := devicesTestSignIn(conn, alice, phone)
	assert(
		known.userId == 0 && fmt.tprint(known) == fmt.tprint(stranger),
		"expected the same answer for a device of an account that exists",
	)

	// The numbers: given counts, confirmed is what the client said, and never goes back.
	confirm :: proc(conn: pg.Conn, userID: int, device: DevicesTestKey, number: u64) {
		_ = devicesTestRun(
			conn,
			{
				action = .ConfirmSignIn,
				requesterUserId = userID,
				deviceKey = device.device,
				number = number,
			},
		)
	}
	numbers :: proc(conn: pg.Conn, account, device: DevicesTestKey) -> [2]u64 {
		signIn := devicesTestSignIn(conn, account, device).device.signIn
		return {signIn.number, signIn.confirmed}
	}
	assert(numbers(conn, alice, alice) == {2, 0}, "expected the second sign-in")
	confirm(conn, userID, alice, 2)
	assert(numbers(conn, alice, alice) == {3, 2}, "expected the confirmed number")
	confirm(conn, userID, alice, 1)
	assert(numbers(conn, alice, alice) == {4, 2}, "expected a lower number to change nothing")
	confirm(conn, userID, alice, 40)
	assert(numbers(conn, alice, alice) == {41, 40}, "expected to go on from the client's number")
	confirm(conn, userID, phone, 70)
	assert(numbers(conn, alice, alice) == {42, 40}, "expected the other device to count alone")
	confirm(conn, userID, alice, max(u64))
	last := common.SIGN_IN_NUMBER_MAX
	assert(numbers(conn, alice, alice) == {last, last}, "expected the numbers to end")
	assert(numbers(conn, alice, alice) == {last, last}, "expected the numbers to stay at the end")
	devicesTestExec(conn, "UPDATE user_devices SET sign_in_given = 3, sign_in_confirmed = 2")
	devicesTestExec(conn, "SAVEPOINT banned")
	devicesTestExec(conn, "UPDATE users SET banned_at = now()")
	confirm(conn, userID, alice, 5)
	banned := devicesTestSignIn(conn, alice, alice)
	assert(
		banned.banned && banned.device.signIn.number == 0,
		"expected a banned account to get no number",
	)
	assert(devicesTestRows(conn, userID) == "0 0 3 2", "expected a ban to stop the numbers")
	devicesTestExec(conn, "ROLLBACK TO SAVEPOINT banned")

	// The name changes only when the user changed it.
	kept := devicesTestSignIn(conn, alice, alice, nickname = "dev-other")
	assert(kept.nickname == "dev-alice" && !kept.renamed, "expected the account to keep its name")
	renamed := devicesTestSignIn(conn, alice, alice, nickname = "dev-other", rename = true)
	assert(renamed.nickname == "dev-other" && renamed.renamed, "expected the account's new name")

	// The phone brings the list that names it.
	own := common.DeviceEntry{alice.device, created, 0}
	mobile := common.DeviceEntry{phone.device, created + 1, 0}
	second := devicesTestList(alice, created + 1, own, mobile)
	brought := devicesTestSignIn(conn, alice, phone, second)
	change := brought.device.changed
	assert(
		brought.userId == userID &&
		brought.device.status == .Accepted &&
		brought.device.signIn.number == 1 &&
		len(brought.device.signIn.listNames) == 1 &&
		brought.device.signIn.listNames[0] == devicesTestNames(second).names[0],
		fmt.tprintf("expected the phone to sign in, got %v", brought.device),
	)
	assert(
		change.stored &&
		change.userId == userID &&
		change.accountKey == alice.public &&
		len(change.devices) == 2 &&
		len(change.lists) == 1 &&
		string(change.lists[0]) == string(second),
		"expected the change to name both devices and the list",
	)
	again := devicesTestSignIn(conn, alice, phone, second)
	assert(!again.device.changed.stored, "expected the same list to change nothing")

	// When each device was here last: at its last sign-in, or when it left.
	seenDay :: proc(seen: [dynamic]common.AccountDevice, device: DevicesTestKey) -> int {
		assert(len(seen) == 2, fmt.tprintf("expected both devices, got %v", seen))
		for entry in seen {
			if entry.deviceKey == device.device {
				return entry.lastSeenDay
			}
		}
		return -1
	}
	assert(len(first.device.seen) == 0, "expected nothing to tell an account with one device")
	devicesTestExec(conn, "UPDATE user_devices SET last_seen_on = last_seen_on - 40")
	seen := devicesTestSignIn(conn, alice, phone).device.seen
	today := seenDay(seen, phone)
	assert(
		today > 20_000 && seenDay(seen, alice) == today - 40,
		fmt.tprintf("expected the phone seen today and the other one before, got %v", seen),
	)
	left := databaseExecuteRequest(
		conn,
		common.DatabaseDevicesRequest {
			action = .Left,
			requesterUserId = userID,
			deviceKey = alice.device,
		},
	)
	defer IPC__database_query_response_deinit(left)
	leftResult, leftOK := left.result.(common.DatabaseDevicesResult)
	assert(
		left.success && leftOK && leftResult.userId == userID &&
		seenDay(leftResult.seen, alice) == today,
		"expected the day on which the first device left",
	)
	assert(
		devicesTestSignIn(conn, alice, laptop, second).device.status == .NotListed,
		"expected a device that the list does not have to be asked again",
	)

	// A locked account: the account key's own device is removed, and hears with which list.
	locked := devicesTestList(
		alice,
		created + 2,
		{alice.device, created, created + 2},
		mobile,
	)
	lock := devicesTestSignIn(conn, alice, phone, locked)
	assert(lock.device.status == .Accepted && lock.device.changed.stored, "expected the lock")
	removed := devicesTestSignIn(conn, alice, alice)
	assert(
		removed.userId == 0 &&
		removed.device.status == .Removed &&
		len(removed.device.lists) == 1 &&
		string(removed.device.lists[0]) == string(locked),
		fmt.tprintf("expected the account key's device to be refused, got %v", removed.device),
	)

	// A new account that starts with lists has them from the first moment, and a removed or
	// unlisted device creates none.
	bob, tablet := devicesTestKey(), devicesTestKey()
	bobsLocked := devicesTestList(
		bob,
		created,
		{bob.device, created, created},
		{tablet.device, created, 0},
	)
	for device in ([?]DevicesTestKey{bob, laptop}) {
		refused := devicesTestSignIn(conn, bob, device, bobsLocked, nickname = "dev-bob")
		assert(
			refused.userId == 0 && refused.device.status == .NotListed,
			fmt.tprintf("expected no account for that device, got %v", refused.device),
		)
	}
	devicesTestExpect(conn, "still one account", "1", "SELECT count(*)::text FROM users")
	bobs := devicesTestSignIn(conn, bob, tablet, bobsLocked, nickname = "dev-bob")
	assert(
		bobs.created &&
		bobs.device.status == .Accepted &&
		bobs.device.signIn.number == 1 &&
		len(bobs.device.signIn.listNames) == 1 &&
		len(bobs.device.changed.devices) == 2,
		fmt.tprintf("expected bob's account with the lists, got %v", bobs.device),
	)
	assert(
		devicesTestRows(conn, bobs.userId) ==
		fmt.tprintf("%d %d 0 0|%d 0 1 0", created, created, created),
		fmt.tprintf("expected bob's devices, got %s", devicesTestRows(conn, bobs.userId)),
	)
	assert(
		devicesTestSignIn(conn, bob, bob).device.status == .Removed,
		"expected bob's account key to be locked out",
	)
}

// What is stored, in any order and at every limit (section 5.3).
@(test)
testDeviceListStoreAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "device_lists")
	devicesTestExec(conn, "INSERT INTO rooms (name) VALUES ('lobby')")
	alice, bob := devicesTestKey(), devicesTestKey()
	phone, laptop, stranger := devicesTestKey(), devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	aliceID := devicesTestSignIn(conn, alice, alice).userId
	bobID := devicesTestSignIn(conn, bob, bob, nickname = "dev-bob").userId
	own := common.DeviceEntry{alice.device, created, 0}

	unknown := devicesTestStore(
		conn,
		aliceID,
		stranger,
		devicesTestList(stranger, created, {stranger.device, created, 0}),
	)
	assert(
		unknown.result == .Unknown && unknown.userId == 0 && !unknown.changed.stored,
		"expected the lists of nobody's account to be Unknown",
	)

	// Two changes made at once: both lists are newest, and the devices are what they say together.
	withPhone := devicesTestList(alice, created + 1, own, {phone.device, created + 1, 0})
	withLaptop := devicesTestList(alice, created + 2, own, {laptop.device, created + 2, 0})
	stored := devicesTestStore(conn, aliceID, alice, withPhone)
	assert(
		stored.result == .Stored && stored.userId == aliceID && len(stored.lists) == 0,
		fmt.tprintf("expected the first list stored, got %v", stored.result),
	)
	// Bob, who shares a room with alice, brings the other one.
	other := devicesTestStore(conn, bobID, alice, withLaptop)
	assert(
		other.result == .Stored &&
		other.userId == aliceID &&
		len(other.changed.devices) == 3 &&
		len(other.changed.lists) == 2 &&
		len(other.lists) == 1 &&
		string(other.lists[0]) == string(withPhone),
		fmt.tprintf("expected the other list and the one that bob lacks, got %v", other.result),
	)
	NEWEST :: "SELECT count(*) || ':' || count(*) FILTER (WHERE newest) FROM user_device_lists"
	devicesTestExpect(conn, "two newest lists", "2:2", NEWEST)
	nothing := devicesTestStore(conn, bobID, alice, withPhone, withLaptop)
	assert(
		nothing.result == .NothingNew && !nothing.changed.stored && len(nothing.lists) == 0,
		"expected known lists to be nothing new",
	)
	merged := devicesTestList(
		alice,
		created + 3,
		own,
		{phone.device, created + 1, 0},
		{laptop.device, created + 2, 0},
	)
	assert(devicesTestStore(conn, aliceID, alice, merged).result == .Stored, "expected the merge")
	devicesTestExpect(conn, "one newest list", "3:1", NEWEST)

	// Fetching by name: the older ones too, only from accounts one may see, and only that many.
	fetch :: proc(
		conn: pg.Conn,
		requesterID, userID: int,
		lists: ..[]u8,
	) -> common.DatabaseDevicesResult {
		listNames := devicesTestNames(..lists)
		names := make([dynamic]common.DeviceListName, context.temp_allocator)
		append(&names, ..listNames.names[:listNames.count])
		return devicesTestRun(
			conn,
			{action = .Fetch, requesterUserId = requesterID, userId = userID, names = names},
		)
	}
	fetched := fetch(conn, bobID, aliceID, withPhone, merged)
	assert(
		fetched.result == .Fetched && fetched.userId == aliceID && len(fetched.lists) == 2,
		fmt.tprintf("expected both lists, got %v and %d", fetched.result, len(fetched.lists)),
	)
	none := fetch(conn, bobID, aliceID, devicesTestList(bob, created, {bob.device, created, 0}))
	assert(none.result == .Fetched && len(none.lists) == 0, "expected no list for a wrong name")
	assert(fetch(conn, bobID, 999, merged).result == .Unknown, "expected no such account")
	devicesTestExec(conn, "SAVEPOINT hidden")
	devicesTestExec(conn, "DELETE FROM room_members")
	devicesTestExec(conn, "UPDATE users SET restricted = true WHERE id = %d", bobID)
	hidden := fetch(conn, bobID, aliceID, merged)
	assert(
		hidden.result == .Unknown && hidden.userId == 0 && len(hidden.lists) == 0,
		"expected an account that bob may not see to be like none",
	)
	assert(
		devicesTestStore(conn, bobID, alice, merged).result == .Unknown,
		"expected bringing the lists of such an account to be refused alike",
	)
	assert(fetch(conn, aliceID, aliceID, merged).result == .Fetched, "expected one's own lists")
	devicesTestExec(conn, "ROLLBACK TO SAVEPOINT hidden")

	// A ban keeps no list out: direct messages to a banned account are still encrypted.
	devicesTestExec(conn, "SAVEPOINT banned")
	devicesTestExec(conn, "UPDATE users SET banned_at = now() WHERE id = %d", aliceID)
	removal := devicesTestList(
		alice,
		created + 4,
		own,
		{phone.device, created + 1, created + 4},
		{laptop.device, created + 2, 0},
	)
	assert(
		devicesTestStore(conn, bobID, alice, removal).result == .Stored,
		"expected a banned account's removal to be stored",
	)
	devicesTestExec(conn, "ROLLBACK TO SAVEPOINT banned")

	// A list that somebody damaged in the database counts for nothing, and the devices stay as they
	// are. Whoever has the real one brings it back.
	devicesTestExec(conn, "SAVEPOINT damaged")
	devicesTestExec(
		conn,
		"UPDATE user_device_lists SET list = decode(repeat('00', 155), 'hex') WHERE newest",
	)
	assert(
		devicesTestSignIn(conn, alice, phone).device.status == .Accepted,
		"expected the phone to sign in beside a damaged list",
	)
	assert(
		devicesTestStore(conn, aliceID, alice, merged).result == .Stored,
		"expected the real list to replace a damaged one",
	)
	devicesTestExpect(conn, "the real list is back", "3:1", NEWEST)
	devicesTestExec(conn, "ROLLBACK TO SAVEPOINT damaged")

	// 256 lists: no more, except for one that removes a device.
	devicesTestExec(
		conn,
		"INSERT INTO user_device_lists (user_id, list_hash, list, newest, stored_at) " +
		"SELECT %d, sha256(('filler' || n)::bytea), decode(repeat('00', 155), 'hex'), false, " +
		"now() - interval '1 day' FROM generate_series(1, %d) n",
		aliceID,
		common.DEVICE_LISTS_KNOWN_MAX - 3,
	)
	tablet := devicesTestKey()
	withTablet := devicesTestList(alice, created + 5, own, {tablet.device, created + 5, 0})
	assert(
		devicesTestStore(conn, aliceID, alice, withTablet).result == .Full,
		"expected no 257th list",
	)
	locked := devicesTestStore(conn, aliceID, alice, withTablet, removal)
	assert(
		locked.result == .Stored && len(locked.changed.devices) == 3,
		fmt.tprintf("expected the removal and nothing else, got %v", locked.result),
	)
}

// 64 devices, and the five that count.
@(test)
testDeviceLimitsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "device_limits")
	alice := devicesTestKey()
	created := DEVICES_TEST_CREATED
	aliceID := devicesTestSignIn(conn, alice, alice).userId
	own := common.DeviceEntry{alice.device, created, 0}

	devices: [6]DevicesTestKey
	devices[0] = alice
	entries: [6]common.DeviceEntry
	entries[0] = own
	for index in 1 ..< len(devices) {
		devices[index] = devicesTestKey()
		entries[index] = {devices[index].device, created + u64(index), 0}
	}
	// Six active devices come about when two of them add one at once: no list may say so.
	five := devicesTestList(alice, created + 9, ..entries[:5])
	sixth := devicesTestList(alice, created + 9, own, entries[5])
	bundles: [6]common.DatabasePublishEncryptionKeyRequest
	assert(devicesTestStore(conn, aliceID, alice, five).result == .Stored, "expected five devices")
	for index in 0 ..< 5 {
		bundles[index] = devicesTestBundle(conn, aliceID, devices[index], u8(16 * index + 1), five)
		published := devicesTestPublish(conn, bundles[index])
		assert(
			published.stored && !published.replaced && published.refusal == .None,
			fmt.tprintf("expected the bundle of device %d, got %v", index, published.refusal),
		)
	}
	assert(devicesTestStore(conn, aliceID, alice, sixth).result == .Stored, "expected the sixth")
	tooMany := devicesTestSignIn(conn, alice, devices[5])
	assert(
		tooMany.device.status == .TooMany &&
		len(tooMany.device.lists) == 2 &&
		tooMany.userId == 0,
		fmt.tprintf("expected the sixth device to wait, got %v", tooMany.device.status),
	)
	bundles[5] = devicesTestBundle(conn, aliceID, devices[5], 0x71, five, sixth)
	assert(
		devicesTestPublish(conn, bundles[5]).refusal == .NotADevice,
		"expected no bundle of a device that does not count",
	)
	devicesTestExpect(
		conn,
		"the bundles of the five",
		"5",
		"SELECT count(*)::text FROM user_encryption_keys",
	)

	// A device that was added earlier, on a computer whose list comes late, takes a place: the
	// fifth's bundle goes at once.
	early := devicesTestKey()
	late := devicesTestList(
		alice,
		created + 10,
		own,
		{early.device, created, 0},
	)
	assert(devicesTestStore(conn, aliceID, alice, late).result == .Stored, "expected the late list")
	assert(
		devicesTestSignIn(conn, alice, early).device.status == .Accepted &&
		devicesTestSignIn(conn, alice, devices[4]).device.status == .TooMany,
		"expected the earlier device in the place of the fifth",
	)
	devicesTestExpect(
		conn,
		"the bundles of those that count",
		"4",
		"SELECT count(*)::text FROM user_encryption_keys",
	)

	// 64 devices ever.
	all := make([]common.DeviceEntry, common.DEVICES_EVER_MAX, context.temp_allocator)
	all[0] = own
	for index in 1 ..< len(all) {
		all[index] = {devicesTestKey().device, created + 20, created + 20}
	}
	bob := devicesTestKey()
	bobID := devicesTestSignIn(conn, bob, bob, nickname = "dev-bob").userId
	all[0].deviceKey = bob.device
	assert(
		devicesTestStore(conn, bobID, bob, devicesTestList(bob, created + 20, ..all)).result ==
		.Stored,
		"expected 64 devices",
	)
	more := devicesTestList(bob, created + 21, all[0], {devicesTestKey().device, created + 21, 0})
	assert(devicesTestStore(conn, bobID, bob, more).result == .Full, "expected no 65th device")
	devicesTestExpect(
		conn,
		"64 devices",
		"64",
		fmt.tprintf("SELECT count(*)::text FROM user_devices WHERE user_id = %d", bobID),
	)

	// A new account whose device brings two lists with 72 devices. A reader takes in as many of the
	// second one's as fit, the phone among them, but only the first one is stored. That decides, so
	// there is no account, neither from a sign-in nor from an invite code.
	carol, carolsPhone := devicesTestKey(), devicesTestKey()
	all[0].deviceKey = carol.device
	full := devicesTestList(carol, created + 20, ..all[:40])
	others: [33]common.DeviceEntry
	copy(others[:], all[len(all) - len(others):])
	others[0] = all[0]
	others[1] = {carolsPhone.device, created + 1, 0}
	for &other in others[2:10] {
		other.deviceKey = devicesTestKey().device
	}
	overflow := devicesTestList(carol, created + 21, ..others[:])
	{
		known := common.KnownDeviceLists_init(carol.public)
		defer common.KnownDeviceLists_deinit(&known)
		for list in ([2][]u8{full, overflow}) {
			_, err := common.KnownDeviceLists_learn(&known, list)
			assert(err == .None, fmt.tprintf("expected a valid list, got %v", err))
		}
		assert(
			len(known.devices) == common.DEVICES_EVER_MAX &&
			common.signInDeviceStatus(carol.public, known.devices[:], carolsPhone.device) ==
			.Accepted,
			"expected the phone to count for whoever merges both lists",
		)
	}
	noAccount :: proc(conn: pg.Conn, what: string) {
		devicesTestExpect(
			conn,
			what,
			"2 2 0",
			"SELECT (SELECT count(*) FROM users) || ' ' || " +
			"(SELECT count(DISTINCT user_id) FROM user_device_lists WHERE user_id IN " +
			"(SELECT id FROM users)) || ' ' || COALESCE((SELECT sum(uses) FROM invites), 0)",
		)
	}
	signedIn := devicesTestSignIn(conn, carol, carolsPhone, full, overflow, nickname = "dev-carol")
	assert(
		signedIn.userId == 0 &&
		!signedIn.created &&
		signedIn.device.status == .NotListed &&
		!signedIn.device.changed.stored,
		fmt.tprintf("expected no account for a 65th device, got %v", signedIn.device.status),
	)
	noAccount(conn, "after the sign-in")
	code, _ := registrationTestCode(conn)
	register :: proc(
		conn: pg.Conn,
		account, device: DevicesTestKey,
		code: common.InviteCodeBytes,
		lists: ..[]u8,
	) -> (
		outcome: common.DatabaseRegisterOutcome,
		stored: bool,
	) {
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRegisterRequest {
				publicKey = account.public,
				nickname = "dev-carol",
				hasCode = true,
				codeHash = common.inviteCodeHash(code),
				deviceKey = device.device,
				deviceLists = devicesTestLists(..lists),
			},
		)
		defer IPC__database_query_response_deinit(response)
		result, ok := response.result.(common.DatabaseRegisterResult)
		assert(response.success && ok, fmt.tprintf("expected a sign-up: %s", response.message))
		return result.outcome, result.device.changed.stored
	}
	outcome, stored := register(conn, carol, carolsPhone, code, full, overflow)
	assert(
		outcome == .DeviceNotListed && !stored,
		fmt.tprintf("expected no sign-up for a 65th device, got %v", outcome),
	)
	noAccount(conn, "after the sign-up")
	outcome, stored = register(conn, carol, carolsPhone, code, overflow)
	assert(
		outcome == .Created && stored,
		fmt.tprintf("expected the sign-up with the one list, got %v", outcome),
	)
}

// Which bundles are stored, which go with a list, and what others get of them.
@(test)
testDeviceBundlesAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "device_bundles")
	devicesTestExec(conn, "INSERT INTO rooms (name) VALUES ('lobby')")
	alice, bob := devicesTestKey(), devicesTestKey()
	phone, desk := devicesTestKey(), devicesTestKey()
	created := DEVICES_TEST_CREATED
	aliceID := devicesTestSignIn(conn, alice, alice).userId
	bobID := devicesTestSignIn(conn, bob, bob, nickname = "dev-bob").userId
	own := common.DeviceEntry{alice.device, created, 0}
	mobile := common.DeviceEntry{phone.device, created + 1, 0}

	alone := devicesTestBundle(conn, aliceID, alice, 0x11)
	assert(devicesTestPublish(conn, alone).stored, "expected a bundle without a list")
	list := devicesTestList(alice, created + 1, own, mobile)
	early := devicesTestBundle(conn, aliceID, phone, 0x31, list)
	assert(
		devicesTestPublish(conn, early).refusal == .NotADevice,
		"expected no bundle of a device whose list is not here",
	)
	assert(devicesTestStore(conn, aliceID, alice, list).result == .Stored, "expected the list")
	// A new device alone makes no bundle outdated: names that lack it are still good.
	devicesTestExpect(
		conn,
		"the bundle from before the list",
		"1",
		"SELECT count(*)::text FROM user_encryption_keys",
	)
	assert(
		devicesTestPublish(conn, alone).refusal == .Lists,
		"expected a new bundle without a list to be refused once there is one",
	)
	stranger := devicesTestList(alice, created + 7, own)
	assert(
		devicesTestPublish(conn, devicesTestBundle(conn, aliceID, phone, 0x31, stranger)).refusal ==
		.Lists,
		"expected a bundle that names an unknown list to be refused",
	)
	alices := devicesTestBundle(conn, aliceID, alice, 0x11, list)
	// A wrap that was made for these keys stays good when only the signature is new.
	devicesTestExec(conn, "UPDATE user_encryption_keys SET updated_at = '2026-01-01'")
	replaced := devicesTestPublish(conn, alices)
	assert(replaced.stored && replaced.replaced, "expected the new signature stored")
	YEAR :: "SELECT string_agg(to_char(updated_at, 'YYYY-MM-DD'), ',') FROM user_encryption_keys " +
		"WHERE updated_at = '2026-01-01'"
	devicesTestExpect(conn, "the time of the same keys", "2026-01-01", YEAR)
	assert(
		devicesTestPublish(conn, devicesTestBundle(conn, aliceID, phone, 0x11, list)).refusal ==
		.OtherDevice,
		"expected one key for two devices to be refused",
	)
	assert(devicesTestPublish(conn, early).stored, "expected the phone's bundle")

	keys :: proc(
		conn: pg.Conn,
		requesterID, userID: int,
		digestsOnly := false,
	) -> common.DatabaseFetchUserKeysResult {
		ids := make([dynamic]int, context.temp_allocator)
		append(&ids, userID)
		response := databaseExecuteRequest(
			conn,
			common.DatabaseFetchUserKeysRequest {
				requesterUserId = requesterID,
				userIds = ids,
				digestsOnly = digestsOnly,
			},
		)
		result, ok := response.result.(common.DatabaseFetchUserKeysResult)
		assert(response.success && ok, fmt.tprintf("expected the keys: %s", response.message))
		return result
	}
	expectKeys :: proc(
		conn: pg.Conn,
		what: string,
		requesterID, userID: int,
		account: DevicesTestKey,
		bundles: []common.DatabasePublishEncryptionKeyRequest,
		lists: [][]u8,
	) {
		fetched := keys(conn, requesterID, userID)
		defer common.DatabaseFetchUserKeysResult_deinit(&fetched)
		assert(
			len(fetched.keys) == len(bundles) && len(fetched.deviceLists) == len(lists),
			fmt.tprintf(
				"%s: got %d bundles and %d lists",
				what,
				len(fetched.keys),
				len(fetched.deviceLists),
			),
		)
		for bundle in bundles {
			assert(
				slice.contains(fetched.keys[:], bundle.bundle),
				fmt.tprintf("%s: a bundle is missing", what),
			)
		}
		// The digest is what the client computes from exactly this answer.
		known := common.KnownDeviceLists_init(account.public)
		defer common.KnownDeviceLists_deinit(&known)
		for list, index in fetched.deviceLists {
			assert(
				list.userId == userID && string(list.list) == string(lists[index]),
				fmt.tprintf("%s: expected list %d", what, index),
			)
			_, err := common.KnownDeviceLists_learn(&known, list.list)
			assert(err == .None, fmt.tprintf("%s: a list does not verify: %v", what, err))
		}
		digests: [8]common.DeviceBundleDigest
		for bundle, index in bundles {
			digests[index] = {
				deviceKey = bundle.deviceKey,
				digest    = common.encryptionKeyBundleDigest(
					common.IdentityPublicKeyBytes(bundle.deviceKey),
					bundle.bundle.encryptionPublicKey,
					bundle.bundle.kemAlgorithm,
					common.kemPublicKeyDigest(bundle.bundle.kemPublicKey),
					bundle.bundle.createdAt,
				),
			}
		}
		digest := common.accountKeyDigest(
			account.public,
			known.devices[:],
			digests[:len(bundles)],
		)
		answered := keys(conn, requesterID, userID, true)
		defer common.DatabaseFetchUserKeysResult_deinit(&answered)
		assert(
			len(answered.digests) == 1 &&
			answered.digests[0].digest == digest &&
			len(answered.deviceLists) == 0,
			fmt.tprintf("%s: expected the digest that a client computes", what),
		)
	}
	// Which of the wraps made for these bundles name no current key of the account any more, as the
	// statements that store an envelope ask it (protocol 49).
	expectOutdated :: proc(
		conn: pg.Conn,
		what: string,
		userID: int,
		bundles: []common.DatabasePublishEncryptionKeyRequest,
		expected: []bool,
	) {
		for bundle, index in bundles {
			wrap: [common.ENVELOPE_V3_WRAP_SIZE]u8
			keyID := common.encryptionKeyID(
				bundle.bundle.encryptionPublicKey,
				common.kemPublicKeyDigest(bundle.bundle.kemPublicKey),
			)
			serverTestWrapV3(wrap[:], userID, keyID, 0x77)
			userIDs, keyIDs := databaseWrapKeyParams(wrap[:])
			defer delete(userIDs)
			defer delete(keyIDs)
			devicesTestExpect(
				conn,
				fmt.tprintf("%s: the wrap for bundle %d", what, index),
				expected[index] ? fmt.tprint(userID) : "",
				fmt.tprintf(
					"WITH " +
					DATABASE_OUTDATED_KEYS_OPEN_SQL +
					"'%s'" +
					DATABASE_OUTDATED_KEYS_MIDDLE_SQL +
					"'%s'" +
					DATABASE_OUTDATED_KEYS_CLOSE_SQL +
					" SELECT " +
					DATABASE_OUTDATED_KEYS_LIST_SQL,
					userIDs,
					keyIDs,
				),
			)
		}
	}
	expectKeys(conn, "both devices", bobID, aliceID, alice, {alices, early}, {list})
	expectOutdated(conn, "both devices", aliceID, {alices, early}, {false, false})
	expectOutdated(conn, "somebody else's key", bobID, {alices}, {true})

	// Alice adds a third device. The bundles still name the list before, which goes out as well.
	third := devicesTestList(alice, created + 2, own, mobile, {desk.device, created + 2, 0})
	desk3 := devicesTestStore(conn, aliceID, alice, third)
	assert(
		desk3.result == .Stored && desk3.changed.stored && !desk3.changed.droppedBundles,
		"expected the desk, and no bundle to go",
	)
	expectKeys(conn, "an older list", bobID, aliceID, alice, {alices, early}, {list, third})
	outdated := devicesTestBundle(conn, aliceID, desk, 0x51, third)
	assert(devicesTestPublish(conn, outdated).stored, "expected the desk's bundle")
	expectOutdated(conn, "three", aliceID, {alices, early, outdated}, {false, false, false})

	// The account is locked: one request brings the list and the new device's bundle. Every other
	// bundle goes, also the desk's, which still counts but names only lists from before the
	// removal, until it makes a key that no removed device knew.
	fresh := devicesTestKey()
	locked := devicesTestList(
		alice,
		created + 3,
		{alice.device, created, created + 3},
		{phone.device, created + 1, created + 3},
		{desk.device, created + 2, 0},
		{fresh.device, created + 3, 0},
	)
	// The phone's old encryption key, to see that a removed device's key does not stand in the way.
	freshBundle := devicesTestBundle(conn, aliceID, fresh, 0x31, locked)
	lock := devicesTestRun(
		conn,
		{
			action = .Store,
			requesterUserId = aliceID,
			accountKey = alice.public,
			lists = devicesTestLists(locked),
			bundle = freshBundle.bundle,
			hasBundle = true,
			deviceKey = fresh.device,
		},
	)
	assert(
		lock.result == .Stored &&
		lock.changed.droppedBundles &&
		lock.published.stored &&
		lock.published.bundle == freshBundle.bundle &&
		lock.published.refusal == .None,
		fmt.tprintf("expected the list and the bundle, got %v", lock.published.refusal),
	)
	expectKeys(conn, "a locked account", bobID, aliceID, alice, {freshBundle}, {locked})
	// Nobody can seal to the keys that went, from the moment the list is there.
	expectOutdated(
		conn,
		"a locked account",
		aliceID,
		{alices, outdated, freshBundle},
		{true, true, false},
	)
	assert(
		devicesTestPublish(conn, early).refusal == .NotADevice,
		"expected no bundle of a removed device",
	)
	assert(
		devicesTestPublish(conn, outdated).refusal == .Lists,
		"expected a bundle that does not name the removal to be refused",
	)
	desks := devicesTestBundle(conn, aliceID, desk, 0x51, locked)
	assert(devicesTestPublish(conn, desks).stored, "expected the third device's new bundle")
	expectKeys(conn, "both new keys", bobID, aliceID, alice, {freshBundle, desks}, {locked})
	expectOutdated(conn, "both new keys", aliceID, {alices, desks}, {true, false})

	// Without any bundle left the lists still go out, and so does a digest.
	devicesTestExec(conn, "DELETE FROM user_encryption_keys WHERE user_id = %d", aliceID)
	expectKeys(conn, "no bundle", bobID, aliceID, alice, {}, {locked})
	missing := keys(conn, bobID, aliceID)
	defer common.DatabaseFetchUserKeysResult_deinit(&missing)
	assert(
		len(missing.missingUserIds) == 1 && missing.missingUserIds[0] == aliceID,
		"expected the account to have no key",
	)
	none := keys(conn, aliceID, bobID, true)
	defer common.DatabaseFetchUserKeysResult_deinit(&none)
	assert(
		len(none.digests) == 0 && len(none.missingUserIds) == 1,
		"expected no digest of an account without a list and without a bundle",
	)

	// A bundle in somebody else's name is not stored, whatever the router let through.
	foreigner := devicesTestRun(
		conn,
		{
			action = .Store,
			requesterUserId = bobID,
			accountKey = alice.public,
			lists = devicesTestLists(locked),
			bundle = freshBundle.bundle,
			hasBundle = true,
			deviceKey = fresh.device,
		},
	)
	assert(!foreigner.published.stored, "expected no bundle for another account")
	devicesTestExec(conn, "UPDATE users SET banned_at = now() WHERE id = %d", aliceID)
	assert(!devicesTestPublish(conn, freshBundle).stored, "expected no bundle for a banned account")
}
