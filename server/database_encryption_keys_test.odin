package server

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "pg"

// Runs the protocol 16 statements against a real PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1
// (dev/live-proof.sh --all and --sql): publishing, replacing and fetching encryption key
// bundles, the key columns of the user list and the admin statements, and migration 5 from a
// version 4 database with rows; protocol 39 (#246, migration 21): version 1 rows (no ML-KEM
// key) read as no bundle, and migration 21 from a version 20 database; protocol 43 (#259, #260):
// digests of the bundles, and version 1 rows named as outdated. Each runs in a schema of its own
// that is rolled back.

// A publish request of an account's first device with recognisable bytes; nothing here checks
// signatures.
databaseKeysTestRequest :: proc(
	conn: pg.Conn,
	userID: int,
	fill: u8,
	createdAt := u64(1_700_000_000),
) -> common.DatabasePublishEncryptionKeyRequest {
	keyHex := databaseAdminTestValue(
		conn,
		fmt.tprintf("SELECT encode(public_key, 'hex') FROM users WHERE id = %d", userID),
	)
	accountKey: common.IdentityPublicKeyBytes
	assert(
		common.decodeHexIntoBuffer(keyHex, accountKey[:]),
		fmt.tprintf("expected account %d to have a key", userID),
	)
	deviceKey := common.DevicePublicKeyBytes(accountKey)
	bundle := common.UserKeyBundle {
		userId            = userID,
		identityPublicKey = accountKey,
		createdAt         = createdAt,
		kemAlgorithm      = .MLKEM768,
		bundleVersion     = common.KEY_BUNDLE_VERSION_DEVICE,
		deviceTag         = common.deviceTag(deviceKey),
	}
	for index in 0 ..< len(bundle.encryptionPublicKey) {
		bundle.encryptionPublicKey[index] = fill
	}
	for index in 0 ..< len(bundle.signature) {
		bundle.signature[index] = fill + 1
	}
	for index in 0 ..< len(bundle.kemPublicKey) {
		bundle.kemPublicKey[index] = fill + u8(index)
	}
	return common.DatabasePublishEncryptionKeyRequest{deviceKey = deviceKey, bundle = bundle}
}

@(private = "file")
databaseKeysTestPublish :: proc(
	conn: pg.Conn,
	request: common.DatabasePublishEncryptionKeyRequest,
) -> common.DatabasePublishEncryptionKeyResult {
	response := databaseExecuteRequest(conn, request)
	defer delete(response.message)
	result, ok := response.result.(common.DatabasePublishEncryptionKeyResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the publish statement to run: %s", response.message),
	)
	return result
}

// Runs the fetch; the caller frees the result with IPC__database_query_response_deinit.
@(private = "file")
databaseKeysTestFetch :: proc(conn: pg.Conn, userIDs: ..int) -> common.DatabaseQueryResponse {
	return databaseKeysTestRunFetch(conn, userIDs, false)
}

@(private = "file")
databaseKeysTestFetchDigests :: proc(
	conn: pg.Conn,
	userIDs: ..int,
) -> common.DatabaseQueryResponse {
	return databaseKeysTestRunFetch(conn, userIDs, true)
}

@(private = "file")
databaseKeysTestRunFetch :: proc(
	conn: pg.Conn,
	userIDs: []int,
	digestsOnly: bool,
) -> common.DatabaseQueryResponse {
	ids := make([dynamic]int, 0, len(userIDs))
	defer delete(ids)
	append(&ids, ..userIDs)
	response := databaseExecuteRequest(
		conn,
		common.DatabaseFetchUserKeysRequest{userIds = ids, digestsOnly = digestsOnly},
	)
	_, ok := response.result.(common.DatabaseFetchUserKeysResult)
	assert(
		response.success && ok,
		fmt.tprintf("expected the fetch statement to run: %s", response.message),
	)
	return response
}

@(test)
testUserEncryptionKeyStatementsAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "encryption_keys")

	aliceKey := databaseIdentityTestKey()
	alice := databaseIdentityTestResolve(conn, "keys-alice", aliceKey)
	defer delete(alice.previousNickname)
	bobKey := databaseIdentityTestKey()
	bob := databaseIdentityTestResolve(conn, "keys-bob", bobKey)
	defer delete(bob.previousNickname)
	keyless := databaseAdminTestUser(conn, "keys-keyless")
	assert(alice.userId > 0 && bob.userId > 0, "expected two accounts")

	// A first publish stores the bundle and returns it with the account's identity key.
	first := databaseKeysTestRequest(conn, alice.userId, 0x11, 1_700_000_000)
	stored := databaseKeysTestPublish(conn, first)
	assert(
		stored.stored &&
		!stored.replaced &&
		stored.refusal == .None &&
		stored.bundle == first.bundle &&
		stored.bundle.identityPublicKey == aliceKey,
		"expected alice's first bundle stored with its ML-KEM key",
	)
	// The identical bundle again changes nothing.
	again := databaseKeysTestPublish(conn, first)
	assert(!again.stored, fmt.tprintf("expected an identical bundle to be a no-op, got %v", again))
	assert(again.bundle == first.bundle, "expected the bundle for the session that published it")
	// A different bundle replaces it.
	second := databaseKeysTestRequest(conn, alice.userId, 0x21, 1_700_000_100)
	replaced := databaseKeysTestPublish(conn, second)
	assert(
		replaced.stored &&
		replaced.replaced &&
		replaced.bundle == second.bundle,
		"expected the new bundle to replace the old one",
	)
	// Keys that are not newer than the device's do not come back, as contacts would refuse them.
	olderKeys := databaseKeysTestRequest(conn, alice.userId, 0x11, 1_700_000_099)
	sameTime := databaseKeysTestRequest(conn, alice.userId, 0x11, 1_700_000_100)
	otherKEMKey := second
	otherKEMKey.bundle.kemPublicKey[0] ~= 0xff
	for request in ([?]common.DatabasePublishEncryptionKeyRequest {
			first,
			olderKeys,
			sameTime,
			otherKEMKey,
		}) {
		older := databaseKeysTestPublish(conn, request)
		assert(
			older.refusal == .Older && !older.stored,
			fmt.tprintf("expected keys from %d refused, got %v", request.bundle.createdAt, older),
		)
	}
	// The same keys signed at another time, as a second copy of the profile does: the newest stays,
	// and nobody hears anything.
	olderSignature := second
	olderSignature.bundle.createdAt -= 50
	olderSignature.bundle.signature[0] ~= 0xff
	quiet := databaseKeysTestPublish(conn, olderSignature)
	assert(
		!quiet.stored && quiet.refusal == .None,
		fmt.tprintf("expected an older signature to change nothing, got %v", quiet),
	)
	expectTime :: proc(conn: pg.Conn, what: string, expected: string) {
		value := databaseAdminTestValue(
			conn,
			"SELECT created_at_unix::text || ' ' || bundle_version::text FROM user_encryption_keys",
		)
		assert(value == expected, fmt.tprintf("%s: expected %q, got %q", what, expected, value))
	}
	expectTime(conn, "refused bundles", "1700000100 3")
	// Except in the place of a bundle from before protocol 50, which contacts cannot use for the
	// device's messages.
	databaseDefaultRoomTestExec(
		conn,
		"a bundle of version 2",
		"UPDATE user_encryption_keys SET bundle_version = 2",
	)
	assert(
		databaseKeysTestPublish(conn, olderSignature).stored,
		"expected the first version 3 bundle in the place of a version 2 one",
	)
	expectTime(conn, "the first version 3 bundle", "1700000050 3")
	// A bundle without an ML-KEM key, from before protocol 39, is no use to anybody, so other keys
	// take its place although they are older.
	databaseDefaultRoomTestExec(
		conn,
		"a bundle of version 1",
		"UPDATE user_encryption_keys SET bundle_version = 2, kem_algorithm = NULL, " +
		"kem_public_key = NULL, created_at_unix = 1700000200",
	)
	assert(
		databaseKeysTestPublish(conn, olderKeys).stored,
		"expected a bundle stored in the place of one without an ML-KEM key",
	)
	expectTime(conn, "the bundle after one without an ML-KEM key", "1700000099 3")
	// A key backup from before the keys changed is restored: its keys are signed again as of then
	// (keyBackupMakeConfig), so they are the device's next ones.
	restored := databaseKeysTestRequest(conn, alice.userId, 0x11, 1_700_000_101)
	assert(
		databaseKeysTestPublish(conn, restored).stored,
		"expected the keys of a restored backup stored",
	)
	second.bundle.createdAt = 1_700_000_102
	assert(databaseKeysTestPublish(conn, second).stored, "expected alice's newer keys again")

	// Only the ML-KEM key differs: still another bundle.
	third := second
	third.bundle.createdAt += 1
	third.bundle.kemPublicKey[0] ~= 0xff
	kemChanged := databaseKeysTestPublish(conn, third)
	assert(
		kemChanged.stored &&
		kemChanged.replaced &&
		kemChanged.bundle == third.bundle,
		"expected a changed ML-KEM key to replace the bundle",
	)
	second = third
	count := databaseAdminTestValue(
		conn,
		"SELECT count(*)::text FROM user_encryption_keys",
	)
	assert(count == "1", fmt.tprintf("expected one row per device, got %s", count))

	// Protocol 39: bob's version 1 row (stored before migration 21, no ML-KEM key) is no bundle,
	// in the fetch and in the directory. Protocol 43 (#260) names it apart from having none.
	databaseDefaultRoomTestExec(
		conn,
		"insert bob's version 1 bundle",
		fmt.tprintf(
			"INSERT INTO user_encryption_keys (device_id, user_id, encryption_public_key, " +
			"created_at_unix, signature) SELECT id, user_id, decode(repeat('cc', 32), 'hex'), 1, " +
			"decode(repeat('dd', 64), 'hex') FROM user_devices WHERE user_id = %d",
			bob.userId,
		),
	)
	// The ML-KEM columns hold both or neither, of the right size.
	for values in ([]string{"1, NULL", "NULL, decode(repeat('ee', 1184), 'hex')",
		"1, decode(repeat('ee', 1183), 'hex')", "2, decode(repeat('ee', 1184), 'hex')"}) {
		databaseDefaultRoomTestExec(
			conn,
			"probe the ML-KEM column check",
			fmt.tprintf(
				"DO $$ BEGIN UPDATE user_encryption_keys SET (kem_algorithm, kem_public_key) = " +
				"(%s) WHERE user_id = %d; RAISE EXCEPTION 'bad ML-KEM key accepted'; " +
				"EXCEPTION WHEN check_violation THEN NULL; END $$",
				values,
				bob.userId,
			),
		)
	}

	// A keyless account (a seeded one) has no device, so it can have no bundle.
	devices := databaseAdminTestValue(
		conn,
		fmt.tprintf("SELECT count(*)::text FROM user_devices WHERE user_id = %d", keyless),
	)
	assert(devices == "0", fmt.tprintf("expected no device without a key, got %s", devices))

	response := databaseKeysTestFetch(conn, bob.userId, 999_999, alice.userId, keyless)
	defer IPC__database_query_response_deinit(response)
	fetched := response.result.(common.DatabaseFetchUserKeysResult)
	assert(
		len(fetched.keys) == 1 && fetched.keys[0] == second.bundle && len(fetched.deviceLists) == 0,
		fmt.tprintf("expected only alice's current bundle, got %d bundles", len(fetched.keys)),
	)
	assert(
		len(fetched.missingUserIds) == 2 &&
		fetched.missingUserIds[0] == 999_999 &&
		fetched.missingUserIds[1] == keyless &&
		len(fetched.outdatedUserIds) == 1 &&
		fetched.outdatedUserIds[0] == bob.userId &&
		len(fetched.digests) == 0,
		fmt.tprintf(
			"expected the unknown ID and the keyless account missing and bob (version 1) " +
			"outdated, got %v and %v",
			fetched.missingUserIds,
			fetched.outdatedUserIds,
		),
	)

	// Protocol 43 (#259): the digest fetch gives the same answer without the bundles. The digest
	// PostgreSQL and the server make from the stored columns is the one a client makes from the
	// bundle itself.
	digestResponse := databaseKeysTestFetchDigests(
		conn,
		bob.userId,
		999_999,
		alice.userId,
		keyless,
	)
	defer IPC__database_query_response_deinit(digestResponse)
	digests := digestResponse.result.(common.DatabaseFetchUserKeysResult)
	assert(
		len(digests.keys) == 0 &&
		len(digests.digests) == 1 &&
		digests.digests[0] == common.UserKeyBundle_digest(fetched.keys[0]) &&
		slice.equal(digests.missingUserIds[:], fetched.missingUserIds[:]) &&
		slice.equal(digests.outdatedUserIds[:], fetched.outdatedUserIds[:]),
		fmt.tprintf("expected the digest of alice's bundle and the same lists, got %v", digests),
	)

	// The directory carries each account's identity key and what the server has of its bundle.
	list := databaseExecuteRequest(
		conn,
		common.DatabaseUserDirectoryRequest{viewerUserId = bob.userId},
	)
	defer IPC__database_query_response_deinit(list)
	directory, listOK := list.result.(common.DatabaseUserDirectoryResult)
	assert(list.success && listOK, fmt.tprintf("expected the user list: %s", list.message))
	seen := 0
	for user in directory.users {
		switch user.id {
		case alice.userId:
			assert(
				user.identityPublicKey == aliceKey && user.encryptionKey == .Current,
				fmt.tprintf("expected alice's key and a bundle, got %v", user),
			)
			seen += 1
		case bob.userId:
			assert(
				user.identityPublicKey == bobKey && user.encryptionKey == .Outdated,
				fmt.tprintf("expected bob's key and an outdated bundle, got %v", user),
			)
			seen += 1
		case keyless:
			assert(
				user.identityPublicKey == {} && user.encryptionKey == .None,
				fmt.tprintf("expected the keyless account with a zero key, got %v", user),
			)
			seen += 1
		}
	}
	assert(seen == 3, fmt.tprintf("expected the three accounts listed, saw %d", seen))

	// The admin statements return the same columns for ServerUserUpdated.
	databaseAdminTestGrant(conn, bob.userId)
	renamed := databaseAdminTestExpect(
		conn,
		common.DatabaseAdminUserRequest {
			action = .Rename,
			actorUserId = bob.userId,
			targetUserId = alice.userId,
			nickname = "keys-alice2",
			locked = true,
		},
		.Applied,
		"a rename of alice",
	)
	assert(
		renamed.user.identityPublicKey == aliceKey &&
		renamed.user.encryptionKey == .Current,
		fmt.tprintf("expected the rename to report alice's key and bundle, got %v", renamed.user),
	)
	kicked := databaseAdminTestExpect(
		conn,
		common.DatabaseAdminUserRequest {
			action = .Kick,
			actorUserId = bob.userId,
			targetUserId = keyless,
		},
		.Applied,
		"a kick of the keyless account",
	)
	assert(
		kicked.user.identityPublicKey == {} && kicked.user.encryptionKey == .None,
		fmt.tprintf("expected a zero key for the keyless account, got %v", kicked.user),
	)

	// So do the reads of accounts changed in the database (#75, #116), whose ServerUserUpdated
	// would otherwise tell clients that the account has no key.
	changedIDs := [3]int{alice.userId, bob.userId, keyless}
	accountsRequest := common.DatabaseAccountChangesRequest{}
	append(&accountsRequest.userIds, ..changedIDs[:])
	defer delete(accountsRequest.userIds)
	accounts := databaseExecuteRequest(conn, accountsRequest)
	defer IPC__database_query_response_deinit(accounts)
	accountChanges, accountsOK := accounts.result.(common.DatabaseAccountChangesResult)
	restrictedRequest := common.DatabaseRestrictedChangesRequest{}
	append(&restrictedRequest.userIds, ..changedIDs[:])
	defer delete(restrictedRequest.userIds)
	restricted := databaseExecuteRequest(conn, restrictedRequest)
	defer IPC__database_query_response_deinit(restricted)
	restrictedChanges, restrictedOK := restricted.result.(common.DatabaseRestrictedChangesResult)
	assert(
		accountsOK &&
		restrictedOK &&
		len(accountChanges.accounts) == 3 &&
		len(restrictedChanges.accounts) == 3,
		fmt.tprintf("expected three accounts: %s %s", accounts.message, restricted.message),
	)
	for index in 0 ..< 3 {
		for user in ([2]common.UserSummary {
				accountChanges.accounts[index].account.user,
				restrictedChanges.accounts[index].user,
			}) {
			expectedKey := common.IdentityPublicKeyBytes{}
			expected := common.EncryptionKeyStatus.None
			switch user.id {
			case alice.userId:
				expectedKey, expected = aliceKey, .Current
			case bob.userId:
				expectedKey, expected = bobKey, .Outdated
			}
			assert(
				user.identityPublicKey == expectedKey && user.encryptionKey == expected,
				fmt.tprintf("expected %v for account %d, got %v", expected, user.id, user),
			)
		}
	}

	// bob's client publishes a version 2 bundle: it replaces the version 1 row and is served.
	bobBundle := databaseKeysTestRequest(conn, bob.userId, 0x31, 1_700_000_200)
	upgraded := databaseKeysTestPublish(conn, bobBundle)
	assert(
		upgraded.stored &&
		upgraded.replaced &&
		upgraded.bundle == bobBundle.bundle,
		"expected bob's version 2 bundle to replace his version 1 row",
	)
	bobFetch := databaseKeysTestFetch(conn, bob.userId)
	defer IPC__database_query_response_deinit(bobFetch)
	bobKeys := bobFetch.result.(common.DatabaseFetchUserKeysResult)
	assert(
		len(bobKeys.keys) == 1 &&
		len(bobKeys.missingUserIds) == 0 &&
		len(bobKeys.outdatedUserIds) == 0 &&
		bobKeys.keys[0] == bobBundle.bundle,
		"expected bob's version 2 bundle served",
	)

	// Deleting an account deletes its bundle.
	databaseDefaultRoomTestExec(
		conn,
		"delete alice",
		fmt.tprintf("DELETE FROM users WHERE id = %d", alice.userId),
	)
	left := databaseAdminTestValue(
		conn,
		fmt.tprintf("SELECT count(*)::text FROM user_encryption_keys WHERE user_id = %d",
			alice.userId),
	)
	assert(left == "0", "expected the bundle to go with the account")
}

@(test)
testUserEncryptionKeysMigrationUpgradesVersion4AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "keys_v4")

	// A database a version 4 server migrated and used.
	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:4])
	databaseDefaultRoomTestExec(conn, "fill version 4 schema", DATABASE_MIGRATION_TEST_RC1_ROWS_SQL)
	before := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:5])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 4, version = 5},
		fmt.tprintf("expected only migration 5 to run, got %v", outcome),
	)
	assert(
		databaseMigrationTestRecorded(conn) ==
		"1:baseline,2:read markers,3:admin,4:room access,5:user encryption keys",
		"expected version 5 recorded",
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:5])
	after := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_FINGERPRINT_SQL)
	assert(
		after == before,
		fmt.tprintf("expected every row intact:\nbefore %q\nafter  %q", before, after),
	)
	empty := databaseMigrationTestValue(conn, "SELECT count(*)::text FROM user_encryption_keys")
	assert(empty == "0", "expected every existing account to start without a bundle")

	// The size checks refuse a key or signature of the wrong length and a negative createdAt.
	for values in ([]string {
			"1, decode(repeat('aa', 31), 'hex'), 1, decode(repeat('bb', 64), 'hex')",
			"1, decode(repeat('aa', 32), 'hex'), 1, decode(repeat('bb', 63), 'hex')",
			"1, decode(repeat('aa', 32), 'hex'), -1, decode(repeat('bb', 64), 'hex')",
		}) {
		databaseDefaultRoomTestExec(
			conn,
			"probe the user_encryption_keys checks",
			fmt.tprintf(
				"DO $$ BEGIN INSERT INTO user_encryption_keys (user_id, " +
				"encryption_public_key, created_at_unix, signature) VALUES (%s); " +
				"RAISE EXCEPTION 'bad bundle accepted'; " +
				"EXCEPTION WHEN check_violation THEN NULL; END $$",
				values,
			),
		)
	}
}

@(test)
testUserEncryptionKeysMigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[4]
	assert(
		migration.version == 5 && migration.name == "user encryption keys",
		fmt.tprintf("expected migration 5 to be user encryption keys, got %v", migration),
	)
	for required in ([]string {
			"CREATE TABLE user_encryption_keys (",
			"user_id BIGINT PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE",
			"encryption_public_key BYTEA NOT NULL",
			"created_at_unix BIGINT NOT NULL",
			"signature BYTEA NOT NULL",
			"updated_at TIMESTAMPTZ NOT NULL DEFAULT now()",
			"octet_length(encryption_public_key) = 32",
			"octet_length(signature) = 64",
		}) {
		assert(
			strings.contains(migration.sql, required),
			fmt.tprintf("expected migration 5 to contain %q", required),
		)
	}
	assert(!strings.contains(migration.sql, "DROP "), "expected migration 5 to drop nothing")
	assert(
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "user_encryption_keys table"),
		"expected schema validation to require migration 5's table",
	)
	assert(
		common.ENCRYPTION_PUBLIC_KEY_SIZE == 32 && common.AUTH_SIGNATURE_SIZE == 64,
		"expected the column checks to match the key and signature sizes",
	)
}

// Migration 21 (#246): a version 20 database's bundles stay as version 1 rows (NULL ML-KEM
// columns), which read as no bundle.
@(test)
testEncryptionKeyBundleV2MigrationUpgradesVersion20AgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn, schema := databaseMigrationTestOpen(t, "keys_v20")
	_ = schema

	databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:20])
	databaseDefaultRoomTestExec(
		conn,
		"fill version 20 schema",
		DATABASE_MIGRATION_TEST_SIGNED_ROWS_SQL +
		"; INSERT INTO user_encryption_keys (user_id, encryption_public_key, created_at_unix, " +
		"signature) SELECT id, decode(repeat('aa', 32), 'hex'), 1, " +
		"decode(repeat('bb', 64), 'hex') FROM users",
	)
	kept := databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL)
	rows := databaseMigrationTestValue(conn, "SELECT count(*)::text FROM user_encryption_keys")

	outcome := databaseMigrationTestMigrate(conn, DATABASE_MIGRATIONS[:21])
	assert(
		outcome == DatabaseMigrationOutcome{previousVersion = 20, version = 21},
		fmt.tprintf("expected only migration 21 to run, got %v", outcome),
	)
	databaseMigrationTestValidationPassesFor(conn, DATABASE_MIGRATIONS[:21])
	assert(
		databaseMigrationTestValue(conn, DATABASE_MIGRATION_TEST_KEPT_FINGERPRINT_SQL) == kept,
		"expected every account, room and membership intact",
	)
	versionOne := databaseMigrationTestValue(
		conn,
		"SELECT count(*)::text FROM user_encryption_keys " +
		"WHERE kem_algorithm IS NULL AND kem_public_key IS NULL",
	)
	assert(
		rows != "0" && versionOne == rows,
		fmt.tprintf("expected all %s bundles kept as version 1, got %s", rows, versionOne),
	)
	// Those with an identity key to check one against are outdated (protocol 43, #260).
	outdated := databaseMigrationTestValue(
		conn,
		"SELECT count(*)::text FROM user_encryption_keys k JOIN users u ON u.id = k.user_id " +
		"WHERE u.public_key IS NOT NULL",
	)
	statuses := databaseMigrationTestValue(
		conn,
		"SELECT count(*) FILTER (WHERE s.status = 1)::text || ' ' || " +
		"count(*) FILTER (WHERE s.status = 2)::text FROM users u CROSS JOIN LATERAL " +
		"(SELECT " +
		DATABASE_ENCRYPTION_KEY_STATUS_SQL +
		" AS status) s",
	)
	assert(
		outdated != "0" && statuses == fmt.tprintf("%s 0", outdated),
		fmt.tprintf("expected %s outdated bundles, no current one, got %s", outdated, statuses),
	)
}

@(test)
testEncryptionKeyBundleV2MigrationKeepsItsShape :: proc(t: ^testing.T) {
	_ = t
	migration := DATABASE_MIGRATIONS[20]
	assert(
		migration.version == 21 && migration.name == "encryption key bundle v2",
		fmt.tprintf("expected migration 21 to be the bundle v2, got %v", migration),
	)
	assert(!strings.contains(migration.sql, "DROP "), "expected migration 21 to drop nothing")
	for required in ([]string {
			"ADD COLUMN kem_algorithm SMALLINT NULL",
			"ADD COLUMN kem_public_key BYTEA NULL",
			fmt.tprintf("kem_algorithm = %d", int(common.KEMAlgorithm.MLKEM768)),
			fmt.tprintf("octet_length(kem_public_key) = %d", common.KEM_PUBLIC_KEY_SIZE),
		}) {
		assert(
			strings.contains(migration.sql, required),
			fmt.tprintf("expected migration 21 to contain %q", required),
		)
	}
	assert(
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "user encryption keys kem columns") &&
		strings.contains(DATABASE_SCHEMA_VALIDATION_SQL, "user encryption keys kem check"),
		"expected schema validation to require migration 21's checks",
	)
}
