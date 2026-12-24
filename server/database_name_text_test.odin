package server

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode"
import "core:unicode/utf8"
import "pg"

// Display names that look alike, and names from before the rule (#304), against a real
// PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1 (dev/live-proof.sh --all and --sql).

// Signs a new or known key in under nickname and expects the account's name after it, "" for a
// refused sign-in. Without renameAccount the client does not ask for that name (protocol 50).
// Returns the account's ID.
@(private = "file")
expectSignIn :: proc(
	conn: pg.Conn,
	key: common.IdentityPublicKeyBytes,
	nickname, expected: string,
	renameAccount := true,
	loc := #caller_location,
) -> int {
	identity := databaseIdentityTestResolve(conn, nickname, key, renameAccount)
	defer delete(identity.previousNickname)
	assert(
		identity.nickname == expected && (identity.userId > 0) == (len(expected) > 0),
		fmt.tprintf("expected %q to sign in as %q, got %v", nickname, expected, identity),
		loc,
	)
	return identity.userId
}

// Gives an account a name that could not be given to it today.
@(private = "file")
oldName :: proc(conn: pg.Conn, userID: int, nickname: string) {
	databaseDefaultRoomTestExec(
		conn,
		"give an account an old name",
		fmt.tprintf("UPDATE users SET nickname = '%s' WHERE id = %d", nickname, userID),
	)
}

@(test)
testLookAlikeNamesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "names")

	// PostgreSQL takes the same characters out of a name as the client does not show, and those
	// that would have to follow another one.
	{
		hidden, sum := 0, 0
		for character in rune(1) ..= 0x10ffff {
			if character >= 0xd800 && character <= 0xdfff {
				continue
			}
			bytes, size := utf8.encode_rune(character)
			text := string(bytes[:size])
			if !common.textShows(text) && !common.nameHasHiddenCharacters(text) {
				continue // a space
			}
			follows := character == 0x20e3 || unicode.is_emoji_modifier(character)
			if !common.textShows(text) || follows {
				hidden += 1
				sum += int(character)
			}
		}
		matched := databaseAdminTestValue(
			conn,
			fmt.tprintf(
				"SELECT count(*) || ',' || sum(n) FROM generate_series(1, 1114111) n " +
				"WHERE n NOT BETWEEN 55296 AND 57343 AND chr(n) ~ '%s'",
				common.nameHiddenPattern(context.temp_allocator),
			),
		)
		testing.expect_value(t, matched, fmt.tprintf("%d,%d", hidden, sum))
	}

	aliceKey, bobKey := databaseIdentityTestKey(), databaseIdentityTestKey()
	alice := expectSignIn(conn, aliceKey, "Alicé", "Alicé")
	bob := expectSignIn(conn, bobKey, "Bob B", "Bob B")

	// Nobody else gets a name that looks like one of theirs, however they ask for it.
	lookAlikes := []string {
		"Alicé",
		"aLICÉ",
		"Alice\u0301",
		"Ali\u200dcé",
		"Ali\u200bcé",
		"Alicé\ufe0f",
		"Alicé\u20e3",
		"Ali🏽cé",
		"Ａlicé",
		"Bob\u00a0B",
		"BOB  b\u2800",
	}
	for name in lookAlikes {
		expectSignIn(conn, databaseIdentityTestKey(), name, "")
		key := databaseIdentityTestKey()
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRegisterRequest {
				publicKey = key,
				nickname = common.nameCleaned(name),
				deviceKey = common.DevicePublicKeyBytes(key),
			},
		)
		registered, isRegistered := response.result.(common.DatabaseRegisterResult)
		testing.expectf(
			t,
			isRegistered && registered.outcome == .NameTaken,
			"expected a sign-up as %q refused, got %v",
			name,
			response,
		)
		IPC__database_query_response_deinit(response)
	}
	carolKey := databaseIdentityTestKey()
	carol := expectSignIn(conn, carolKey, "Carol", "Carol")
	expectSignIn(conn, carolKey, "alicé", "")
	// Another letter that looks the same is another name, as before.
	expectSignIn(conn, databaseIdentityTestKey(), "\u0410licé", "\u0410licé")

	// A keycap and a skin color where they show make other names, U+FE0F between them does not.
	expectSignIn(conn, databaseIdentityTestKey(), "Dan 1\ufe0f\u20e3", "Dan 1\ufe0f\u20e3")
	expectSignIn(conn, databaseIdentityTestKey(), "Dan 1\u20e3", "")
	expectSignIn(conn, databaseIdentityTestKey(), "Dan 1", "Dan 1")
	expectSignIn(conn, databaseIdentityTestKey(), "Dan \u261d🏽", "Dan \u261d🏽")
	expectSignIn(conn, databaseIdentityTestKey(), "Dan \u261d\ufe0f🏽", "")
	expectSignIn(conn, databaseIdentityTestKey(), "Dan \u261d🏿", "Dan \u261d🏿")
	expectSignIn(conn, databaseIdentityTestKey(), "Dan \u261d", "Dan \u261d")

	// One's own name may change in what is not compared.
	testing.expect_value(t, expectSignIn(conn, aliceKey, "ALICÉ", "ALICÉ"), alice)
	testing.expect_value(t, expectSignIn(conn, aliceKey, "Alicé", "Alicé"), alice)

	// What does not show is taken out of a name at sign-in.
	testing.expect_value(t, expectSignIn(conn, carolKey, " Ca\u202erol\n", "Carol"), carol)
	dave := expectSignIn(conn, databaseIdentityTestKey(), "Da\u200bve\xff", "Dave")
	expectSignIn(conn, databaseIdentityTestKey(), "\u200b\u200b\u200b", "")

	// Whoever has a name from before keeps the account: under the cleaned name when nobody
	// else has it, else under the old one, and also when no name is left of it.
	oldName(conn, bob, "B\u200bob")
	testing.expect_value(t, expectSignIn(conn, bobKey, "B\u200bob", "Bob"), bob)
	oldName(conn, bob, "Al\u200bicé")
	testing.expect_value(t, expectSignIn(conn, bobKey, "Al\u200bicé", "Al\u200bicé"), bob)
	for name in ([]string{"Eve\u20e3", "Eve🏽", "E🏽ve"}) {
		oldName(conn, bob, name)
		expectSignIn(conn, databaseIdentityTestKey(), "Eve", "")
		testing.expect_value(t, expectSignIn(conn, bobKey, name, "Eve"), bob)
	}
	oldName(conn, bob, "\u200b\u200b\u200b")
	testing.expect_value(
		t,
		expectSignIn(conn, bobKey, "\u200b\u200b\u200b", "\u200b\u200b\u200b"),
		bob,
	)
	// Two accounts whose names were alike before both sign in.
	oldName(conn, bob, "alicé")
	testing.expect_value(t, expectSignIn(conn, bobKey, "alicé", "alicé"), bob)
	testing.expect_value(t, expectSignIn(conn, aliceKey, "Alicé", "Alicé"), alice)

	// An admin's rename follows the same rule, and locking a name is no rename.
	admin := databaseAdminTestUser(conn, "names-admin")
	databaseAdminTestGrant(conn, admin)
	rename := common.DatabaseAdminUserRequest {
		action       = .Rename,
		actorUserId  = admin,
		targetUserId = dave,
		nickname     = "ALICE\u0301",
	}
	databaseAdminTestExpect(conn, rename, .NicknameTaken, "a rename to a look-alike")
	rename.nickname = "DAVE"
	databaseAdminTestExpect(conn, rename, .Applied, "a rename to the same name in capitals")
	rename.targetUserId = bob
	rename.nickname = "alicé"
	rename.locked = true
	databaseAdminTestExpect(conn, rename, .Applied, "locking a name another one looks like")
	rename.nickname = ""
	rename.locked = false
	databaseAdminTestExpect(conn, rename, .Applied, "unlocking it")
}

// A name has two characters or more once it is cleaned, at sign-in, at sign-up and in an admin's
// rename. A new account without such a name is refused, and one that exists keeps its own.
@(test)
testNamesOfTwoCharactersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "names_short")
	// What is sent, and the name that is left of it, "" when it is too short for one.
	names := [?][2]string {
		{"李", ""},
		{"李\u200b", ""},
		{"\u200bA\n", ""},
		{"é", ""},
		{"李明", "李明"},
		{"王\u200b芳", "王芳"},
		{"A\u202el", "Al"},
		{"e\u0301", "e\u0301"}, // an accent of its own is a character
		{"李小明", "李小明"},
		{"Bo\u200bb", "Bob"},
	}
	keptKey := databaseIdentityTestKey()
	kept := expectSignIn(conn, keptKey, "Kept", "Kept")
	for name in names {
		userID := expectSignIn(conn, databaseIdentityTestKey(), name[0], name[1])
		if len(name[1]) == 0 {
			testing.expect_value(t, expectSignIn(conn, keptKey, name[0], "Kept"), kept)
			continue
		}
		// It is taken now, and free again once its account has another one.
		expectSignIn(conn, keptKey, name[0], "")
		oldName(conn, userID, fmt.tprintf("gone %d", userID))
		testing.expect_value(t, expectSignIn(conn, keptKey, name[0], name[1]), kept)
		testing.expect_value(t, expectSignIn(conn, keptKey, "Kept", "Kept"), kept)
	}

	register := common.DatabaseRegisterRequest {
		publicKey = databaseIdentityTestKey(),
		nickname  = "李明",
	}
	register.deviceKey = common.DevicePublicKeyBytes(register.publicKey)
	response := databaseExecuteRequest(conn, register)
	defer IPC__database_query_response_deinit(response)
	registered, isRegistered := response.result.(common.DatabaseRegisterResult)
	testing.expectf(
		t,
		isRegistered && registered.outcome == .Created && registered.nickname == "李明",
		"expected a sign-up as 李明, got %v",
		response,
	)

	admin := databaseAdminTestUser(conn, "names-admin")
	databaseAdminTestGrant(conn, admin)
	rename := common.DatabaseAdminUserRequest {
		action       = .Rename,
		actorUserId  = admin,
		targetUserId = kept,
		nickname     = "Al",
	}
	databaseAdminTestExpect(conn, rename, .Applied, "a rename to two characters")
	rename.nickname = "李明"
	databaseAdminTestExpect(conn, rename, .NicknameTaken, "a rename to a taken one")
}

// A sign-in that does not ask for its name (protocol 50, #86) leaves the account's as it is,
// whatever it sent, and one that does gets the cleaned name.
@(test)
testRenameWhenAskedWithHiddenCharactersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "names_asked")
	key := databaseIdentityTestKey()
	alice := expectSignIn(conn, key, "Alice", "Alice")
	expectSignIn(conn, databaseIdentityTestKey(), "Bob", "Bob")

	// Another name, one that somebody has, one of which nothing is left, and one too short.
	sent := []string {
		"Ca\u200brol",
		"B\u202eob",
		"Al\u200bice",
		"\u200b\u200b\u200b",
		"\xff\u200b",
		"李",
	}
	oldNames := []string{"Alice", "Al\u200bice", "\u200b\u200b\u200b", "bob"}
	for stored in oldNames {
		oldName(conn, alice, stored)
		for name in sent {
			userID := expectSignIn(conn, key, name, stored, renameAccount = false)
			testing.expect_value(t, userID, alice)
		}
	}

	oldName(conn, alice, "Al\u200bice")
	testing.expect_value(t, expectSignIn(conn, key, "Ca\u200brol", "Carol"), alice)
	oldName(conn, alice, "Al\u200bice")
	testing.expect_value(t, expectSignIn(conn, key, "Al\u200bice", "Alice"), alice)
	// Asked for a name of which nothing is left, the account keeps its own; one that somebody
	// has is refused, as without hidden characters.
	testing.expect_value(t, expectSignIn(conn, key, "\u200b\u200b\u200b", "Alice"), alice)
	expectSignIn(conn, key, "B\u202eob", "")

	// A new account has a name either way, and not one that looks like another's.
	expectSignIn(conn, databaseIdentityTestKey(), "Da\u200bna", "Dana", renameAccount = false)
	expectSignIn(conn, databaseIdentityTestKey(), "ALI\u200bCE", "", renameAccount = false)
}

// The rows of users that sign-ins read one after another, so far in this test's transaction.
@(private = "file")
usersScanned :: proc(conn: pg.Conn) -> int {
	value := databaseAdminTestValue(
		conn,
		"SELECT seq_tup_read::text FROM pg_stat_xact_user_tables WHERE relid = 'users'::regclass",
	)
	count, ok := databaseParseTestInt(value)
	return ok ? count : 0
}

// The name's key is made for every account only when the sign-in could give it a new name: not
// for whoever has no account and gets none, however often they ask (#304).
@(test)
testUnknownKeysReadNoUsersAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	USERS :: 2000
	conn := databaseAdminTestOpen(t, "names_scan")
	key, lockedKey, bannedKey :=
		databaseIdentityTestKey(), databaseIdentityTestKey(), databaseIdentityTestKey()
	expectSignIn(conn, key, "Alice", "Alice")
	locked := expectSignIn(conn, lockedKey, "Locked", "Locked")
	banned := expectSignIn(conn, bannedKey, "Banned", "Banned")
	databaseDefaultRoomTestExec(
		conn,
		"add accounts and take only invited ones",
		fmt.tprintf(
			"INSERT INTO users (nickname) SELECT 'user ' || n FROM generate_series(1, %d) n; " +
			"UPDATE users SET nickname_locked = true WHERE id = %d; " +
			"UPDATE users SET banned_at = CURRENT_TIMESTAMP WHERE id = %d; " +
			"UPDATE server_settings SET registration_mode = %d; ANALYZE users",
			USERS,
			locked,
			banned,
			int(common.RegistrationMode.InviteOnly),
		),
	)
	before := usersScanned(conn)
	expectSignIn(conn, databaseIdentityTestKey(), "Bob", "")
	expectSignIn(conn, key, "Alice", "Alice")
	expectSignIn(conn, lockedKey, "Other", "Locked")
	expectSignIn(conn, bannedKey, "Other", "Banned")
	expectSignIn(conn, key, "Alicia", "Alice", renameAccount = false)
	testing.expect_value(t, usersScanned(conn) - before, 0)

	// A new name is compared with every other.
	expectSignIn(conn, key, "Alicia", "Alicia")
	testing.expect(t, usersScanned(conn) - before >= USERS, "expected the names compared")
	expectSignIn(conn, key, "User 7", "")
}

// The key of name, a string or an expression in SQL.
@(private = "file")
nameKeySQL :: proc(name: string) -> string {
	return fmt.tprintf(
		"%s%s%s'%s'%s",
		DATABASE_NAME_KEY_OPEN_SQL,
		name,
		DATABASE_NAME_KEY_PATTERN_SQL,
		common.nameHiddenPattern(context.temp_allocator),
		DATABASE_NAME_KEY_CLOSE_SQL,
	)
}

// PostgreSQL compares names by what sign-in leaves of them, but for what sign-in keeps though it
// may do nothing: a keycap and a skin color count where the rule for names has them, and nowhere
// else (#347).
@(test)
testNameKeyIsOfTheCleanedNameAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "names_key")
	pieces := []string {
		"a", "1", "#", "*", "\u0663", "👍", "👋", "🧑", "\u261d", "🦀", "\u2764", "\u20e3", "\u20e3",
		"🏽", "🏿", "\ufe0f", "\ufe0f", "\ufe0e", "\u200d", "\u200b", "1\u0301", "👍\u0301",
	}
	// Only a name from before the rule has a color behind a style that is out of its place.
	stored := []string{"👋\ufe0f🏽", "🧑\ufe0e🏽"}
	names := strings.builder_make(context.temp_allocator)
	for index in 0 ..< 3000 {
		name := strings.builder_make(context.temp_allocator)
		if index < len(stored) {
			strings.write_string(&name, stored[index])
		} else {
			// Not as the end of the loop, which Odin would ask for again each time
			count := 1 + rand.int_max(6)
			for _ in 0 ..< count {
				strings.write_string(&name, rand.choice(pieces))
			}
		}
		key := common.nameCleaned(strings.to_string(name))
		for selector in ([]string{"\u200d", "\ufe0e", "\ufe0f"}) {
			key, _ = strings.remove_all(key, selector, context.temp_allocator)
		}
		separator := index == 0 ? "" : ", "
		fmt.sbprintf(&names, "%s('%s', '%s')", separator, strings.to_string(name), key)
	}
	wrong := databaseAdminTestValue(
		conn,
		fmt.tprintf(
			"SELECT coalesce(min(name || ' has the key ' || %s), '') " +
			"FROM (VALUES %s) n(name, key) WHERE %s <> normalize(key, NFKC)",
			nameKeySQL("name"),
			strings.to_string(names),
			nameKeySQL("name"),
		),
	)
	testing.expect_value(t, wrong, "")
}

// Names of the same letters in upper and lower case are the same in every database, whatever
// locale it was made with (#304).
@(test)
testNameCaseIgnoresTheLocaleAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "names_case")
	key :: proc(name, collation: string) -> string {
		return nameKeySQL(fmt.tprintf("('%s' COLLATE \"%s\")", name, collation))
	}
	pairs := [][3]string {
		{"Éric", "éric", "C"},
		{"ISTANBUL", "istanbul", "tr-x-icu"},
		{"ДИМА", "дима", "C"},
	}
	for pair in pairs {
		testing.expect_value(
			t,
			databaseAdminTestValue(
				conn,
				fmt.tprintf("SELECT (%s = %s)::text", key(pair[0], pair[2]), key(pair[1], pair[2])),
			),
			"true",
		)
	}
}

// Two accounts from before the rule whose names differ only in what is not compared: whoever may
// claim the one without a key claims exactly that one (#304).
@(test)
testClaimBesideALookAlikeAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "names_claim")
	databaseDefaultRoomTestExec(
		conn,
		"add accounts from before the rule",
		"INSERT INTO users (nickname, public_key) " +
		"VALUES ('Admin', sha256('other')), ('Guest', sha256('guest'))",
	)
	admin := databaseAdminTestUser(conn, "admin")
	databaseAdminTestGrant(conn, admin)
	guest := databaseAdminTestUser(conn, "guest")

	claim :: proc(conn: pg.Conn, nickname: string) -> (userID: int, isAdmin: bool) {
		key := databaseIdentityTestKey()
		response := databaseExecuteRequest(
			conn,
			common.DatabaseUserIdentityRequest {
				nickname = nickname,
				publicKey = key,
				adminPublicKey = key,
				hasAdminPublicKey = true,
				deviceKey = common.DevicePublicKeyBytes(key),
				renameAccount = true,
			},
		)
		defer IPC__database_query_response_deinit(response)
		identity, ok := response.result.(common.DatabaseUserIdentityResult)
		assert(response.success && ok, response.message)
		return identity.userId, identity.isAdmin
	}
	// Not under a third spelling, nor an account that has a key.
	refused, _ := claim(conn, "ADMIN")
	testing.expect_value(t, refused, 0)
	refused, _ = claim(conn, "Admin")
	testing.expect_value(t, refused, 0)
	claimed, isAdmin := claim(conn, "admin")
	testing.expect_value(t, claimed, admin)
	testing.expect(t, isAdmin, "expected the claimed account to be the admin's")
	// The same for an account without roles, which any key may claim.
	expectSignIn(conn, databaseIdentityTestKey(), "GUEST", "")
	testing.expect_value(t, expectSignIn(conn, databaseIdentityTestKey(), "guest", "guest"), guest)
	// It joined nothing: only a new account does.
	rooms := databaseIdentityTestMemberships(conn, guest)
	defer delete(rooms)
	testing.expect_value(t, rooms, "")
}

// Names cannot be compared in another encoding or by an older PostgreSQL, so the server says at its
// start what is wrong.
@(test)
testOnlyAUTF8DatabaseOfPostgreSQL17IsUsed :: proc(t: ^testing.T) {
	testing.expect_value(t, databaseServerRefusal(17_00_00, "UTF8"), "")
	testing.expect_value(t, databaseServerRefusal(18_00_01, "UTF8"), "")
	for encoding in ([]string{"SQL_ASCII", "LATIN1", ""}) {
		refusal := databaseServerRefusal(17_00_04, encoding)
		defer delete(refusal)
		testing.expect(t, strings.contains(refusal, "needs UTF8"), refusal)
	}
	refusal := databaseServerRefusal(16_00_09, "UTF8")
	defer delete(refusal)
	testing.expect(t, strings.contains(refusal, "PostgreSQL 16, and"), refusal)
}
