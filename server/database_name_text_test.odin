package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"
import "pg"

// Display names that look alike, and names from before the rule (#304), against a real
// PostgreSQL when HAYCHAT_DATABASE_SQL_TEST=1 (dev/live-proof.sh --all and --sql).

// Signs a new or known key in under nickname and expects the account's name after it, "" for a
// refused sign-in. Returns the account's ID.
@(private = "file")
expectSignIn :: proc(
	conn: pg.Conn,
	key: common.IdentityPublicKeyBytes,
	nickname, expected: string,
	loc := #caller_location,
) -> int {
	identity := databaseIdentityTestResolve(conn, nickname, key)
	defer delete(identity.previousNickname)
	assert(
		identity.nickname == expected && (identity.userId > 0) == (len(expected) > 0),
		fmt.tprintf("expected %q to sign in as %q, got %v", nickname, expected, identity),
		loc,
	)
	return identity.userId
}

@(test)
testLookAlikeNamesAgainstPostgreSQL :: proc(t: ^testing.T) {
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "names")

	// PostgreSQL takes the same characters out of a name as the client does not show.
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
			if !common.textShows(text) {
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
		"Ａlicé",
		"Bob\u00a0B",
		"BOB  b\u2800",
	}
	for name in lookAlikes {
		expectSignIn(conn, databaseIdentityTestKey(), name, "")
		response := databaseExecuteRequest(
			conn,
			common.DatabaseRegisterRequest {
				publicKey = databaseIdentityTestKey(),
				nickname = common.nameCleaned(name),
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

	// One's own name may change in what is not compared.
	testing.expect_value(t, expectSignIn(conn, aliceKey, "ALICÉ", "ALICÉ"), alice)
	testing.expect_value(t, expectSignIn(conn, aliceKey, "Alicé", "Alicé"), alice)

	// What does not show is taken out of a name at sign-in.
	testing.expect_value(t, expectSignIn(conn, carolKey, " Ca\u202erol\n", "Carol"), carol)
	dave := expectSignIn(conn, databaseIdentityTestKey(), "Da\u200bve\xff", "Dave")
	expectSignIn(conn, databaseIdentityTestKey(), "\u200b\u200b\u200b", "")
	expectSignIn(conn, databaseIdentityTestKey(), "李明", "")

	// Whoever has a name from before keeps the account: under the cleaned name when nobody
	// else has it, else under the old one, and also when no name is left of it.
	oldName :: proc(conn: pg.Conn, userID: int, nickname: string) {
		databaseDefaultRoomTestExec(
			conn,
			"give an account an old name",
			fmt.tprintf("UPDATE users SET nickname = '%s' WHERE id = %d", nickname, userID),
		)
	}
	oldName(conn, bob, "B\u200bob")
	testing.expect_value(t, expectSignIn(conn, bobKey, "B\u200bob", "Bob"), bob)
	oldName(conn, bob, "Al\u200bicé")
	testing.expect_value(t, expectSignIn(conn, bobKey, "Al\u200bicé", "Al\u200bicé"), bob)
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

// normalize() works in a UTF8 database only, so the server says at its start what is wrong.
@(test)
testOnlyAUTF8DatabaseIsUsed :: proc(t: ^testing.T) {
	testing.expect_value(t, databaseEncodingRefusal("UTF8"), "")
	for encoding in ([]string{"SQL_ASCII", "LATIN1", ""}) {
		refusal := databaseEncodingRefusal(encoding)
		defer delete(refusal)
		testing.expect(t, strings.contains(refusal, "needs UTF8"), refusal)
	}
}
