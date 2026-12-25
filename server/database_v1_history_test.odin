package server

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "pg"

// deploy/sql/delete-v1-history.sql (#257) against a real PostgreSQL when
// HAYCHAT_DATABASE_SQL_TEST=1 (dev/live-proof.sh --all and --sql): the helper's own code on a
// database that holds history from before and after protocol 40. dev/e2ee-proof.sh runs the
// whole file with psql and checks what a client shows.

// The DO block of deploy/sql/delete-v1-history.sql, as the file has it.
V1_HISTORY_TEST_HELPER :: #load("../deploy/sql/delete-v1-history.sql", string)

// Runs the helper's block with the setting its psql lines make; "" when it ran, otherwise the
// error PostgreSQL raised (and nothing changed).
@(private = "file")
v1HistoryTestRunHelper :: proc(conn: pg.Conn, confirm: string) -> string {
	helper := V1_HISTORY_TEST_HELPER
	start := strings.index(helper, "DO $$")
	end := strings.last_index(helper, "$$;")
	assert(start >= 0 && end > start, "expected one DO block in delete-v1-history.sql")
	databaseDefaultRoomTestExec(
		conn,
		"set the helper's setting",
		fmt.tprintf("SELECT set_config('haychat.confirm', '%s', false); SAVEPOINT helper", confirm),
	)
	block, _ := strings.clone_to_cstring(helper[start:end + 3], context.temp_allocator)
	result := pg.exec(conn, block)
	defer pg.clear(result)
	if pg.result_status(result) == .Command_OK {
		databaseDefaultRoomTestExec(conn, "keep the helper's change", "RELEASE SAVEPOINT helper")
		return ""
	}
	message := strings.clone_from_cstring(pg.result_error_message(result), context.temp_allocator)
	databaseDefaultRoomTestExec(conn, "undo the helper", "ROLLBACK TO SAVEPOINT helper")
	return message
}

// Everything the helper may touch, as text.
V1_HISTORY_TEST_FINGERPRINT_SQL ::
	"SELECT md5(concat_ws('|', " +
	"(SELECT string_agg(m::text, ',' ORDER BY id) FROM chat_messages m), " +
	"(SELECT string_agg(m::text, ',' ORDER BY id) FROM direct_messages m), " +
	"(SELECT string_agg(e::text, ',' ORDER BY id) FROM chat_message_edits e), " +
	"(SELECT string_agg(e::text, ',' ORDER BY id) FROM direct_message_edits e), " +
	"(SELECT string_agg(e::text, ',' ORDER BY id) FROM room_key_envelopes e), " +
	"(SELECT string_agg(a::text, ',' ORDER BY id) FROM attachments a), " +
	"(SELECT string_agg(r::text, ',' ORDER BY id) FROM attachment_removals r), " +
	"(SELECT count(*) FROM chat_message_removed_edits)::text, " +
	"(SELECT count(*) FROM direct_message_removed_edits)::text))"

// The accounts 1 and 2, and what they wrote before (an hour ago or more) and after migration
// 22, which this database applied half an hour ago. An envelope's bytes after its version do
// not matter here.
V1_HISTORY_TEST_ROWS_SQL ::
	"UPDATE schema_migrations SET applied_at = now() - interval '30 minutes' WHERE version = 22; " +
	"INSERT INTO users (id, nickname) VALUES (1, 'v1-alice'), (2, 'v1-bob'); " +
	"INSERT INTO rooms (id, name, access, encrypted, log_version) " +
	"VALUES (1, 'v1-room', 3, true, 1), (2, 'v1-plain', 1, false, 0); " +
	"INSERT INTO room_members (room_id, user_id, joined_at) " +
	"SELECT r, u, now() - interval '1 day' FROM generate_series(1, 2) r, " +
	"generate_series(1, 2) u; " +
	// Chain a1 has only a version 1 envelope, a2 also a forward since, a3 only a version 2
	// one; a4 and a5 have none, one from before protocol 40 and one from after.
	"INSERT INTO room_key_envelopes (id, room_id, epoch, sender_user_id, chain_id, " +
	"recipient_user_ids, envelope, forwarder_user_id) VALUES " +
	"(11, 1, 1, 1, decode(repeat('a1', 16), 'hex'), '{1,2}', '\\x01aa', NULL), " +
	"(12, 1, 1, 1, decode(repeat('a2', 16), 'hex'), '{1}', '\\x01aa', NULL), " +
	"(13, 1, 1, 1, decode(repeat('a2', 16), 'hex'), '{2}', '\\x02aa', 2), " +
	"(14, 1, 1, 1, decode(repeat('a3', 16), 'hex'), '{1,2}', '\\x02aa', NULL); " +
	"INSERT INTO chat_messages (id, room_id, sender_user_id, content, client_message_id, sealed, " +
	"epoch, chain_id, chain_index, edit_count, edited_at, attachment_count, created_at) " +
	"OVERRIDING SYSTEM VALUE VALUES " +
	"(101, 1, 1, '', decode(repeat('01', 16), 'hex'), '\\x01', 1, " +
	"decode(repeat('a1', 16), 'hex'), 0, 0, NULL, 1, now() - interval '2 hours'), " +
	"(102, 1, 1, '', decode(repeat('02', 16), 'hex'), '\\x01', 1, " +
	"decode(repeat('a1', 16), 'hex'), 1, 2, now(), 0, now() - interval '2 hours'), " +
	"(103, 1, 1, '', decode(repeat('03', 16), 'hex'), '\\x01', 1, " +
	"decode(repeat('a2', 16), 'hex'), 0, 2, now(), 0, now() - interval '2 hours'), " +
	"(104, 1, 1, '', decode(repeat('04', 16), 'hex'), '\\x01', 1, " +
	"decode(repeat('a4', 16), 'hex'), 0, 0, NULL, 0, now() - interval '1 hour'), " +
	"(105, 1, 1, '', decode(repeat('05', 16), 'hex'), '\\x01', 1, " +
	"decode(repeat('a3', 16), 'hex'), 0, 2, now(), 0, now() - interval '10 minutes'), " +
	"(106, 1, 1, '', decode(repeat('06', 16), 'hex'), '\\x01', 1, " +
	"decode(repeat('a5', 16), 'hex'), 0, 0, NULL, 0, now() - interval '5 minutes'); " +
	"INSERT INTO chat_messages (id, room_id, sender_user_id, content, client_message_id, " +
	"signature, edit_count, edited_at, created_at) OVERRIDING SYSTEM VALUE VALUES " +
	"(107, 2, 1, 'plain', decode(repeat('07', 16), 'hex'), decode(repeat('ab', 64), 'hex'), " +
	"1, now(), now() - interval '2 hours'); " +
	// 102 was edited on its own chain and on a3; 105 on a1 (which no client does) and on a3; 103,
	// which stays, on the two chains without any envelope, before protocol 40 and after.
	"INSERT INTO chat_message_edits (id, message_id, room_id, sender_user_id, " +
	"client_message_id, sealed, chain_id, chain_index, created_at) " +
	"OVERRIDING SYSTEM VALUE VALUES " +
	"(201, 102, 1, 1, decode(repeat('21', 16), 'hex'), '\\x01', decode(repeat('a1', 16), 'hex'), " +
	"2, now() - interval '1 hour'), " +
	"(202, 102, 1, 1, decode(repeat('22', 16), 'hex'), '\\x01', decode(repeat('a3', 16), 'hex'), " +
	"1, now()), " +
	"(203, 105, 1, 1, decode(repeat('23', 16), 'hex'), '\\x01', decode(repeat('a3', 16), 'hex'), " +
	"2, now() - interval '9 minutes'), " +
	"(204, 105, 1, 1, decode(repeat('24', 16), 'hex'), '\\x01', decode(repeat('a1', 16), 'hex'), " +
	"3, now()), " +
	"(206, 103, 1, 1, decode(repeat('26', 16), 'hex'), '\\x01', decode(repeat('a4', 16), 'hex'), " +
	"1, now() - interval '1 hour'), " +
	"(207, 103, 1, 1, decode(repeat('27', 16), 'hex'), '\\x01', decode(repeat('a5', 16), 'hex'), " +
	"1, now() - interval '4 minutes'); " +
	"INSERT INTO chat_message_edits (id, message_id, room_id, sender_user_id, " +
	"client_message_id, content, signature, created_at) OVERRIDING SYSTEM VALUE VALUES " +
	"(205, 107, 2, 1, decode(repeat('25', 16), 'hex'), 'plain, edited', " +
	"decode(repeat('ab', 64), 'hex'), now() - interval '1 hour'); " +
	"INSERT INTO direct_messages (id, sender_user_id, recipient_user_id, content, " +
	"client_message_id, envelope, signature, edit_count, edited_at, attachment_count, " +
	"created_at) OVERRIDING SYSTEM VALUE VALUES " +
	"(301, 1, 2, '', decode(repeat('31', 16), 'hex'), '\\x01aa', NULL, 2, now(), 1, " +
	"now() - interval '2 hours'), " +
	"(302, 2, 1, '', decode(repeat('32', 16), 'hex'), '\\x02aa', NULL, 2, now(), 0, " +
	"now() - interval '10 minutes'), " +
	"(303, 1, 2, 'plain', decode(repeat('33', 16), 'hex'), NULL, " +
	"decode(repeat('ab', 64), 'hex'), 0, NULL, 1, now() - interval '2 hours'), " +
	"(304, 2, 1, '', decode(repeat('34', 16), 'hex'), '\\x02aa', NULL, 1, now(), 0, " +
	"now() - interval '9 minutes'); " +
	"INSERT INTO direct_message_edits (id, message_id, sender_user_id, recipient_user_id, " +
	"client_message_id, envelope, created_at) OVERRIDING SYSTEM VALUE VALUES " +
	"(401, 301, 1, 2, decode(repeat('41', 16), 'hex'), '\\x01aa', now() - interval '1 hour'), " +
	"(402, 301, 1, 2, decode(repeat('42', 16), 'hex'), '\\x02aa', now()), " +
	"(403, 302, 2, 1, decode(repeat('43', 16), 'hex'), '\\x02aa', now() - interval '8 minutes'), " +
	"(404, 302, 2, 1, decode(repeat('44', 16), 'hex'), '\\x01aa', now()), " +
	"(405, 304, 2, 1, decode(repeat('45', 16), 'hex'), '\\x01aa', now()); " +
	// A file on 101, on 301 and on the plaintext 303 (state 2, Bound).
	"INSERT INTO attachments (blob_id, owner_user_id, room_id, peer_user_id, encrypted, state, " +
	"size, received, sha256, chat_message_id, direct_message_id, completed_at, bound_at) VALUES " +
	"(decode(repeat('b1', 16), 'hex'), 1, 1, NULL, true, 2, 5, 5, NULL, 101, NULL, " +
	"now(), now()), " +
	"(decode(repeat('b2', 16), 'hex'), 1, NULL, 2, true, 2, 5, 5, NULL, NULL, 301, " +
	"now(), now()), " +
	"(decode(repeat('b3', 16), 'hex'), 1, NULL, 2, false, 2, 5, 5, " +
	"decode(repeat('cd', 32), 'hex'), NULL, 303, now(), now())"

@(test)
testDeleteV1HistoryHelperAgainstPostgreSQL :: proc(t: ^testing.T) {
	_ = t
	if os.get_env(DATABASE_SQL_TEST_ENV, context.temp_allocator) != "1" {
		return
	}
	conn := databaseAdminTestOpen(t, "v1_history")
	databaseDefaultRoomTestExec(conn, "history of both versions", V1_HISTORY_TEST_ROWS_SQL)
	// One edit from since protocol 54.
	databaseDefaultRoomTestExec(
		conn,
		"an edit by a device",
		"UPDATE chat_message_edits SET signer = " +
		"'\\x0102030405060708090a0b0c0d0e0f101112131415161718' " +
		"WHERE id = 202",
	)
	expect :: proc(conn: pg.Conn, what, query, expected: string) {
		got := databaseAdminTestValue(conn, query)
		assert(got == expected, fmt.tprintf("expected %s %q, got %q", what, expected, got))
	}

	// Without confirm=1 it only counts; anything else is refused.
	before := databaseAdminTestValue(conn, V1_HISTORY_TEST_FINGERPRINT_SQL)
	for confirm in ([]string{"", "0"}) {
		err := v1HistoryTestRunHelper(conn, confirm)
		assert(err == "", fmt.tprintf("expected the dry run to work, got %s", err))
	}
	refused := v1HistoryTestRunHelper(conn, "yes")
	assert(
		strings.contains(refused, "confirm must be 1"),
		fmt.tprintf("expected another confirm refused, got %q", refused),
	)
	expect(conn, "a dry run to change nothing", V1_HISTORY_TEST_FINGERPRINT_SQL, before)

	err := v1HistoryTestRunHelper(conn, "1")
	assert(err == "", fmt.tprintf("expected the deletion to work, got %s", err))
	// ID, deleted, still has its content, edits counted, edited, files counted.
	expect(
		conn,
		"the room messages",
		"SELECT string_agg(concat_ws(':', id, deleted_at IS NOT NULL, " +
		"sealed IS NOT NULL OR content <> '', edit_count, edited_at IS NOT NULL, " +
		"attachment_count), ',' ORDER BY id) FROM chat_messages",
		"101:t:f:0:f:0,102:t:f:0:f:0,103:f:t:1:t:0,104:t:f:0:f:0,105:f:t:1:t:0,106:f:t:0:f:0," +
		"107:f:t:1:t:0",
	)
	expect(
		conn,
		"the direct messages",
		"SELECT string_agg(concat_ws(':', id, deleted_at IS NOT NULL, " +
		"envelope IS NOT NULL OR content <> '', edit_count, edited_at IS NOT NULL, " +
		"attachment_count), ',' ORDER BY id) FROM direct_messages",
		"301:t:f:0:f:0,302:f:t:1:t:0,303:f:t:0:f:1,304:f:t:0:f:0",
	)
	expect(
		conn,
		"nobody named or signed for on the tombstones, their IDs and chain positions kept",
		"SELECT (SELECT count(*) FROM chat_messages WHERE deleted_at IS NOT NULL " +
		"AND deleted_by_user_id IS NULL AND delete_signature IS NULL " +
		"AND client_message_id IS NOT NULL AND chain_index IS NOT NULL) || '/' || " +
		"(SELECT count(*) FROM direct_messages WHERE deleted_at IS NOT NULL " +
		"AND deleted_by_user_id IS NULL AND delete_signature IS NULL " +
		"AND client_message_id IS NOT NULL)",
		"3/1",
	)
	expect(
		conn,
		"the edits left",
		"SELECT (SELECT string_agg(id::text, ',' ORDER BY id) FROM chat_message_edits) || ' ' || " +
		"(SELECT string_agg(id::text, ',' ORDER BY id) FROM direct_message_edits)",
		"203,205,207 403",
	)
	// The message kept with one edit less shows the time of the edit left.
	expect(
		conn,
		"the edit times to follow",
		"SELECT ((SELECT edited_at FROM chat_messages WHERE id = 105) = " +
		"(SELECT created_at FROM chat_message_edits WHERE id = 203) AND " +
		"(SELECT edited_at FROM chat_messages WHERE id = 103) = " +
		"(SELECT created_at FROM chat_message_edits WHERE id = 207) AND " +
		"(SELECT edited_at FROM direct_messages WHERE id = 302) = " +
		"(SELECT created_at FROM direct_message_edits WHERE id = 403))::text",
		"true",
	)
	expect(
		conn,
		"the deleted edits' IDs reserved",
		"SELECT (SELECT string_agg(encode(substring(client_message_id FROM 1 FOR 1), 'hex') " +
		"|| ':' || message_id || ':' || chain_index, ',' ORDER BY client_message_id) " +
		"FROM chat_message_removed_edits) || ' ' || " +
		"(SELECT string_agg(encode(substring(client_message_id FROM 1 FOR 1), 'hex') " +
		"|| ':' || message_id, ',' ORDER BY client_message_id) FROM direct_message_removed_edits)",
		"21:102:2,22:102:1,24:105:3,26:103:1 41:301,42:301,44:302,45:304",
	)
	expect(
		conn,
		"who signed what is gone, and nothing on what stays",
		"SELECT (SELECT string_agg(COALESCE(encode(signer_tag, 'hex'), '-'), ',' ORDER BY id) " +
		"FROM chat_messages) || ' ' || (SELECT string_agg(" +
		"COALESCE(encode(signer_tag, 'hex'), '-'), ',' ORDER BY id) FROM direct_messages) || " +
		"' ' || (SELECT string_agg(COALESCE(encode(signer_tag, 'hex'), '-'), ',' " +
		"ORDER BY client_message_id) FROM chat_message_removed_edits) || ' ' || " +
		"(SELECT count(*) FROM direct_message_removed_edits WHERE signer_tag = '')",
		",,-,,-,-,- ,-,-,- ,0102030405060708,, 4",
	)
	expect(
		conn,
		"only version 2 envelopes",
		"SELECT string_agg(id::text, ',' ORDER BY id) FROM room_key_envelopes",
		"13,14",
	)
	expect(
		conn,
		"the files of the deleted messages removed and logged",
		"SELECT (SELECT string_agg(encode(substring(blob_id FROM 1 FOR 1), 'hex') || ':' || " +
		"state || ':' || (removed_at IS NOT NULL) || ':' || removal_kind, ',' ORDER BY blob_id) " +
		"FROM attachments) " +
		"|| ' ' || (SELECT string_agg(concat_ws(':', " +
		"encode(substring(blob_id FROM 1 FOR 1), 'hex'), COALESCE(removed_by_user_id, 0), " +
		"reason, COALESCE(room_id, 0), direct, encrypted, " +
		"COALESCE(chat_message_id, direct_message_id)), ',' ORDER BY id) " +
		"FROM attachment_removals)",
		"b1:3:true:4,b2:3:true:4,b3:2:false:0 " +
		"b1:0:" + DATABASE_MESSAGE_DELETED_REMOVAL_REASON + ":1:f:t:101," +
		"b2:0:" + DATABASE_MESSAGE_DELETED_REMOVAL_REASON + ":0:t:t:301",
	)

	// The server's own statements: histories list tombstones without files or edits, and the
	// deleted messages' and edits' IDs are not taken again.
	direct := databaseSQLTestHistory(conn, 2, 1, 0, 50)
	defer IPC__database_query_response_deinit(direct)
	conversation := direct.result.(common.DatabaseDirectHistoryResult)
	found := false
	for message in conversation.messages {
		if message.id == 301 {
			found = true
			assert(
				message.deleted &&
				len(message.envelope) == 0 &&
				message.editCount == 0 &&
				len(message.attachments) == 0 &&
				message.deletion.signature == {},
				fmt.tprintf("expected an unsigned tombstone, got %v", message),
			)
		}
	}
	assert(found, "expected the tombstone in the history")
	for fill in ([]u8{0x31, 0x41, 0x42}) {
		id: common.ClientMessageID
		for &b in id {
			b = fill
		}
		response := databaseExecuteRequest(
			conn,
			common.DatabasePostDirectMessageRequest {
				senderId = 1,
				recipientId = 2,
				content = "again",
				clientMessageId = id,
				signature = DATABASE_TEST_SIGNATURE,
			},
		)
		defer IPC__database_query_response_deinit(response)
		posted, ok := response.result.(common.DatabasePostDirectMessageResult)
		assert(
			response.success && ok && posted.outcome == .Duplicate,
			fmt.tprintf("expected ID %x refused, got %v", fill, posted.outcome),
		)
	}

	// Nothing is left to find.
	after := databaseAdminTestValue(conn, V1_HISTORY_TEST_FINGERPRINT_SQL)
	err = v1HistoryTestRunHelper(conn, "1")
	assert(err == "", fmt.tprintf("expected a second deletion to work, got %s", err))
	expect(conn, "a second run to change nothing", V1_HISTORY_TEST_FINGERPRINT_SQL, after)

	databaseDefaultRoomTestExec(
		conn,
		"an older database",
		"DELETE FROM schema_migrations WHERE version = 24",
	)
	older := v1HistoryTestRunHelper(conn, "")
	assert(
		strings.contains(older, "older than this helper"),
		fmt.tprintf("expected an older schema refused, got %q", older),
	)
}
