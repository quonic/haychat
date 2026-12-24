package server

import "../common"
import "core:strings"
import "pg"

// Message reports (protocol 48, #267, migration 26; common/message_reports.odin). Every check is
// in the statement that stores, lists or closes a report.
//
// Filing copies the reported version from the server's own rows: the signed bytes, the time and
// the files. The reporter adds the message key and the reason. Only for a version whose bytes
// are gone (its message was deleted) does the worker look at the bytes the reporter sent: the
// first run of the statement answers 'no_evidence' with what is left of the row (sender, chain
// position, files), databaseReportEvidenceIsSigned checks the sender's signature against that,
// and a second run stores them. The second run makes every check again, so nothing rests on the
// first but the signature.
//
// The key of a sealed version is stored as it came. Whether it opens the message is not checked:
// the server has no business opening one, and the handler's client finds out by itself.

// Whether the account h.user_id handles the report mr (a message_reports row, or anything with
// its sender_user_id, room_id and message_at), a boolean. The one rule for listing, closing,
// being told of and downloading from a report:
//
// - never the account the report is about, so nobody closes or even sees one about themselves;
// - never a banned account (DATABASE_ACTING_ACCOUNT_*, which the fragments below bring along);
// - an admin every other;
// - an account that moderates the room's messages (DATABASE_MODERATES_ROOM_MESSAGES_*) those it
//   could delete: the message is past its From join cut, and it outranks the sender
//   (DATABASE_OUTRANKS_*, #113). So a report about an admin is for the other admins, one about a
//   moderator for those who rank higher, and one on a direct message for admins only. It follows
//   the roles, ranks and memberships as they are now: whoever loses the role or leaves the room
//   loses the reports with it.
DATABASE_HANDLES_REPORT_SQL ::
	"(mr.sender_user_id <> h.user_id AND (" + DATABASE_SERVER_PERMISSIONS_OPEN_SQL +
	DATABASE_ACTING_ACCOUNT_OPEN_SQL + "h.user_id" + DATABASE_ACTING_ACCOUNT_CLOSE_SQL +
	DATABASE_SERVER_PERMISSIONS_CLOSE_SQL + " = -1 OR (mr.room_id IS NOT NULL AND " +
	DATABASE_MODERATES_ROOM_MESSAGES_OPEN_SQL + "h.user_id" +
	DATABASE_MODERATES_ROOM_MESSAGES_ROOM_SQL + "mr.room_id" +
	DATABASE_MODERATES_ROOM_MESSAGES_CLOSE_SQL + " AND " + DATABASE_OUTRANKS_OPEN_SQL +
	"h.user_id" + DATABASE_OUTRANKS_TARGET_SQL + "mr.sender_user_id" +
	DATABASE_OUTRANKS_CLOSE_SQL + " AND mr.message_at > COALESCE(" +
	DATABASE_HISTORY_SINCE_OPEN_SQL + "mr.room_id" +
	DATABASE_HISTORY_SINCE_MIDDLE_SQL + "h.user_id" + DATABASE_HISTORY_SINCE_CLOSE_SQL +
	", '-infinity'::timestamptz))))"

// Every account that handles the report in the CTE target, as a scalar "id,id,...". Only an
// account with a role can (Manage messages is never everyone's).
@(private = "file")
DATABASE_REPORT_HANDLERS_SQL ::
	"COALESCE((SELECT string_agg(h.user_id::text, ',' ORDER BY h.user_id) FROM " +
	"(SELECT DISTINCT user_id FROM user_server_roles) h, target mr WHERE " +
	DATABASE_HANDLES_REPORT_SQL + "), '')"

// A stored direct message envelope without the wraps at its end, which are no part of the
// evidence: what common.directMessageEvidence returns for the same bytes
// (testReportEnvelopeCoreSQLAgainstPostgreSQL compares them). OPEN + the envelope + CLOSE.
//
// Version 1 stays whole: its signature covers its wraps. A version 2 envelope has two wraps (both
// sides) of common.ENVELOPE_V2_WRAP_SIZE bytes. A version 3 one says how many it has (u16, little
// endian, at bytes 35 and 36), each common.ENVELOPE_V3_WRAP_SIZE bytes: never assume two, an
// account has one per key. A row from protocol 54 on (wrap_hashes set) has the core alone, and
// needs none of this.
DATABASE_DIRECT_ENVELOPE_V2_WRAPS_SIZE_SQL :: "2288"
DATABASE_DIRECT_ENVELOPE_V3_WRAP_SIZE_SQL :: "1152"

DATABASE_REPORT_ENVELOPE_CORE_OPEN_SQL :: "(SELECT CASE get_byte(NULLIF(ev.bytes, ''), 0) " +
	"WHEN 2 THEN substring(ev.bytes FROM 1 FOR GREATEST(octet_length(ev.bytes) - " +
	DATABASE_DIRECT_ENVELOPE_V2_WRAPS_SIZE_SQL + ", 0)) " +
	"WHEN 3 THEN CASE WHEN octet_length(ev.bytes) > 36 THEN substring(ev.bytes FROM 1 " +
	"FOR GREATEST(octet_length(ev.bytes) - " + DATABASE_DIRECT_ENVELOPE_V3_WRAP_SIZE_SQL +
	" * (get_byte(ev.bytes, 35) + 256 * get_byte(ev.bytes, 36)), 0)) END " +
	"ELSE ev.bytes END FROM (SELECT "
DATABASE_REPORT_ENVELOPE_CORE_CLOSE_SQL :: " AS bytes) ev)"

// Files a report by $1. $2 the room or the peer, $3 the message, $4 its client message ID (hex),
// $5 the reported version's, $6 the message key (hex, '' for a plaintext version), $7 the
// reason, $8 '1' when the worker checked the reporter's evidence, which is then $9 the content,
// $10 the signature (hex) or $11 the sealed bytes (hex), and $12 who signed it (hex).
//
// The two statements differ in the CTEs target (the message, if $1 may read it: a member past
// the From join cut, or a side of the conversation, and not banned) and version (the reported
// version: the original, an edit, or a removed edit, of which only its ID, chain position and
// signer_tag are left).
// version.stored says whether its bytes are still here.
@(private = "file")
DATABASE_REPORT_ROOM_TARGET_SQL ::
	"WITH target AS (SELECT cm.sender_user_id, cm.room_id, NULL::bigint AS recipient_user_id, " +
	"cm.id AS chat_message_id, NULL::bigint AS direct_message_id, cm.created_at AS message_at " +
	"FROM chat_messages cm WHERE cm.id = $3::bigint AND cm.room_id = $2::bigint " +
	"AND cm.client_message_id = decode($4::text, 'hex') AND EXISTS (SELECT 1 FROM room_members " +
	"WHERE room_id = $2::bigint AND user_id = " + DATABASE_ACTOR_ACCOUNT_SQL +
	") AND cm.created_at > COALESCE(" +
	DATABASE_HISTORY_SINCE_OPEN_SQL + "$2::bigint" + DATABASE_HISTORY_SINCE_MIDDLE_SQL +
	"$1::bigint" + DATABASE_HISTORY_SINCE_CLOSE_SQL + ", '-infinity'::timestamptz)), " +
	"version AS (SELECT v.*, (v.signature IS NOT NULL OR v.sealed IS NOT NULL) AS stored FROM (" +
	"SELECT cm.created_at AS version_at, cm.content, cm.signature, cm.sealed, cm.signer, " +
	"cm.signer_tag, cm.chain_id, cm.chain_index " +
	"FROM target t JOIN chat_messages cm ON cm.id = t.chat_message_id " +
	"WHERE $5::text = $4::text UNION ALL " +
	"SELECT e.created_at, e.content, e.signature, e.sealed, e.signer, NULL, e.chain_id, " +
	"e.chain_index " +
	"FROM target t JOIN chat_message_edits e ON e.message_id = t.chat_message_id " +
	"WHERE $5::text <> $4::text AND e.client_message_id = decode($5::text, 'hex') UNION ALL " +
	"SELECT t.message_at, '', NULL, NULL, NULL, e.signer_tag, e.chain_id, e.chain_index " +
	"FROM target t JOIN chat_message_removed_edits e ON e.message_id = t.chat_message_id " +
	"WHERE $5::text <> $4::text AND e.client_message_id = decode($5::text, 'hex')) v), "

@(private = "file")
DATABASE_REPORT_DIRECT_TARGET_SQL ::
	"WITH target AS (SELECT dm.sender_user_id, NULL::bigint AS room_id, dm.recipient_user_id, " +
	"NULL::bigint AS chat_message_id, dm.id AS direct_message_id, dm.created_at AS message_at " +
	"FROM direct_messages dm WHERE dm.id = $3::bigint " +
	"AND dm.client_message_id = decode($4::text, 'hex') " +
	"AND " + DATABASE_ACTOR_ACCOUNT_SQL + " IN (dm.sender_user_id, dm.recipient_user_id) " +
	"AND ((dm.sender_user_id = $1::bigint AND dm.recipient_user_id = $2::bigint) " +
	"OR (dm.sender_user_id = $2::bigint AND dm.recipient_user_id = $1::bigint))), " +
	"version AS (SELECT v.*, (v.signature IS NOT NULL OR v.sealed IS NOT NULL) AS stored FROM (" +
	"SELECT dm.created_at AS version_at, dm.content, dm.signature, " +
	"CASE WHEN dm.wrap_hashes IS NOT NULL THEN dm.envelope ELSE " +
	DATABASE_REPORT_ENVELOPE_CORE_OPEN_SQL + "dm.envelope" +
	DATABASE_REPORT_ENVELOPE_CORE_CLOSE_SQL + " END AS sealed, dm.signer, " +
	"dm.signer_tag, NULL::bytea AS chain_id, NULL::integer AS chain_index " +
	"FROM target t JOIN direct_messages dm ON dm.id = t.direct_message_id " +
	"WHERE $5::text = $4::text UNION ALL " +
	"SELECT e.created_at, e.content, e.signature, " +
	"CASE WHEN e.wrap_hashes IS NOT NULL THEN e.envelope ELSE " +
	DATABASE_REPORT_ENVELOPE_CORE_OPEN_SQL + "e.envelope" +
	DATABASE_REPORT_ENVELOPE_CORE_CLOSE_SQL + " END, e.signer, NULL, NULL, NULL " +
	"FROM target t JOIN direct_message_edits e ON e.message_id = t.direct_message_id " +
	"WHERE $5::text <> $4::text AND e.client_message_id = decode($5::text, 'hex') UNION ALL " +
	"SELECT t.message_at, '', NULL, NULL, NULL, e.signer_tag, NULL, NULL " +
	"FROM target t JOIN direct_message_removed_edits e ON e.message_id = t.direct_message_id " +
	"WHERE $5::text <> $4::text AND e.client_message_id = decode($5::text, 'hex')) v), "

// What both share. Columns: the outcome, the report ID, its handlers, and for 'no_evidence' what
// the worker checks the reporter's bytes against: the sender and its identity key, the recipient
// and its identity key (0 and '' for a room message), the version's chain position (hex, '' for
// none, and the index), the message's files, the keys of the sender's devices, removed ones too,
// and what is known of the version's signer (signer_tag: hex, '' for the account key without a
// signer, or DATABASE_REPORT_SIGNER_UNKNOWN on a tombstone from before migration 34).
@(private = "file")
DATABASE_REPORT_STORE_SQL ::
	"evidence AS (SELECT CASE WHEN v.stored THEN v.content ELSE $9::text END AS content, " +
	"CASE WHEN v.stored THEN v.signature ELSE decode(NULLIF($10::text, ''), 'hex') END " +
	"AS signature, CASE WHEN v.stored THEN v.sealed " +
	"ELSE decode(NULLIF($11::text, ''), 'hex') END AS sealed, CASE WHEN v.stored " +
	"THEN v.signer ELSE decode(NULLIF($12::text, ''), 'hex') END AS signer FROM version v), " +
	"decision AS (SELECT CASE " +
	"WHEN (SELECT sender_user_id FROM target) = $1::bigint THEN 'own_message' " +
	"WHEN NOT EXISTS (SELECT 1 FROM version) THEN 'not_found' " +
	"WHEN EXISTS (SELECT 1 FROM message_reports o JOIN target t " +
	"ON t.sender_user_id = o.sender_user_id AND (t.room_id IS NULL) = (o.room_id IS NULL) " +
	"WHERE o.reporter_user_id = $1::bigint AND o.closed_at IS NULL " +
	"AND o.client_message_id = decode($5::text, 'hex')) THEN 'already_reported' " +
	"WHEN (SELECT count(*) FROM message_reports o WHERE o.reporter_user_id = $1::bigint " +
	"AND o.reported_at > now() - interval '1 hour') >= 10 THEN 'too_many' " +
	"WHEN (SELECT count(*) FROM message_reports o WHERE o.reporter_user_id = $1::bigint " +
	"AND o.closed_at IS NULL) >= 50 THEN 'too_many_open' " +
	"WHEN NOT (SELECT stored FROM version) AND $8::text = '' THEN 'no_evidence' " +
	"WHEN (SELECT sealed IS NOT NULL FROM evidence) <> ($6::text <> '') THEN 'invalid' " +
	"ELSE 'filed' END AS outcome), " +
	"stored AS (INSERT INTO message_reports (room_id, sender_user_id, recipient_user_id, " +
	"chat_message_id, direct_message_id, original_client_message_id, client_message_id, " +
	"message_at, version_at, content, signature, sealed, message_key, recipient_identity_key, " +
	"reporter_user_id, reason, signer) SELECT t.room_id, t.sender_user_id, t.recipient_user_id, " +
	"t.chat_message_id, t.direct_message_id, decode($4::text, 'hex'), decode($5::text, 'hex'), " +
	"t.message_at, v.version_at, e.content, e.signature, e.sealed, " +
	"decode(NULLIF($6::text, ''), 'hex'), CASE WHEN e.sealed IS NOT NULL THEN " +
	"(SELECT u.public_key FROM users u WHERE u.id = t.recipient_user_id) END, " +
	"$1::bigint, $7::text, e.signer FROM target t, version v, evidence e, decision d " +
	"WHERE d.outcome = 'filed' ON CONFLICT DO NOTHING RETURNING id), " +
	// The files belong to the original (an edit has none and changes none).
	"files AS (INSERT INTO message_report_files (report_id, position, blob_id, size, sha256, " +
	"name, media_type, width, height) " +
	"SELECT s.id, row_number() OVER (ORDER BY a.position, a.id) - 1, " +
	"a.blob_id, a.size, CASE WHEN a.encrypted THEN NULL ELSE a.sha256 END, " +
	"CASE WHEN a.encrypted THEN NULL ELSE a.name END, " +
	"CASE WHEN a.encrypted THEN NULL ELSE a.media_type END, a.width, a.height " +
	"FROM stored s, target t, attachments a WHERE $5::text = $4::text " +
	"AND (a.chat_message_id = t.chat_message_id OR a.direct_message_id = t.direct_message_id)) " +
	"SELECT d.outcome, COALESCE((SELECT id FROM stored), 0)::text, " +
	DATABASE_REPORT_HANDLERS_SQL + ", " +
	"COALESCE((SELECT sender_user_id FROM target), 0)::text, " +
	"COALESCE((SELECT encode(u.public_key, 'hex') FROM users u, target t " +
	"WHERE u.id = t.sender_user_id), ''), " +
	"COALESCE((SELECT recipient_user_id FROM target), 0)::text, " +
	"COALESCE((SELECT encode(u.public_key, 'hex') FROM users u, target t " +
	"WHERE u.id = t.recipient_user_id), ''), " +
	"COALESCE((SELECT encode(chain_id, 'hex') FROM version), ''), " +
	"COALESCE((SELECT chain_index FROM version), 0)::text, CASE WHEN $5::text = $4::text THEN " +
	DATABASE_MESSAGE_ATTACHMENTS_OPEN_SQL + "chat_message_id = (SELECT chat_message_id " +
	"FROM target) OR ma.direct_message_id = (SELECT direct_message_id FROM target)" +
	DATABASE_MESSAGE_ATTACHMENTS_CLOSE_SQL + " ELSE '' END, " +
	"COALESCE((SELECT string_agg(encode(d.device_key, 'hex'), ',') FROM user_devices d, target t " +
	"WHERE d.user_id = t.sender_user_id), ''), COALESCE((SELECT encode(signer_tag, 'hex') " +
	"FROM version), '" + DATABASE_REPORT_SIGNER_UNKNOWN + "') FROM decision d"

@(private = "file")
DATABASE_REPORT_SIGNER_UNKNOWN :: "unknown"

DATABASE_REPORT_ROOM_MESSAGE_SQL :: DATABASE_REPORT_ROOM_TARGET_SQL + DATABASE_REPORT_STORE_SQL
DATABASE_REPORT_DIRECT_MESSAGE_SQL ::
	DATABASE_REPORT_DIRECT_TARGET_SQL + DATABASE_REPORT_STORE_SQL

// A page of the open ($2 'false') or closed ('true') reports $1 handles, newest first, from
// before the ID $3 (0 for the newest), at most $4. Every row starts with how many open reports
// $1 handles; the rest is NULL when the page is empty. A file is removed when its blob is a
// tombstone that is not held for a report (#316), and, once the blob's row is gone with its room,
// missing from the server (common.AttachmentRemovalKind.Missing). A held file is there, and its
// kind says how its sender made it go for everybody else.
DATABASE_LIST_MESSAGE_REPORTS_SQL ::
	"WITH h AS (SELECT $1::bigint AS user_id), " +
	"page AS (SELECT mr.* FROM message_reports mr, h " +
	"WHERE (mr.closed_at IS NOT NULL) = $2::boolean " +
	"AND ($3::bigint = 0 OR mr.id < $3::bigint) AND " + DATABASE_HANDLES_REPORT_SQL +
	" ORDER BY mr.id DESC LIMIT $4::integer) " +
	"SELECT (SELECT count(*) FROM message_reports mr, h WHERE mr.closed_at IS NULL AND " +
	DATABASE_HANDLES_REPORT_SQL + ")::text, p.id::text, COALESCE(p.room_id, 0)::text, " +
	"COALESCE(r.name, ''), p.sender_user_id::text, COALESCE(p.recipient_user_id, 0)::text, " +
	"COALESCE(p.chat_message_id, p.direct_message_id, 0)::text, " +
	"encode(p.original_client_message_id, 'hex'), encode(p.client_message_id, 'hex'), " +
	"p.version_at::text, (NOT EXISTS (SELECT 1 FROM chat_messages c " +
	"WHERE c.id = p.chat_message_id AND c.deleted_at IS NULL) AND NOT EXISTS (SELECT 1 " +
	"FROM direct_messages c WHERE c.id = p.direct_message_id AND c.deleted_at IS NULL))::text, " +
	"p.content, COALESCE(encode(p.signature, 'hex'), ''), COALESCE(encode(p.sealed, 'hex'), ''), " +
	"COALESCE(encode(p.message_key, 'hex'), ''), " +
	"COALESCE(encode(p.recipient_identity_key, 'hex'), ''), " +
	"COALESCE((SELECT string_agg(encode(f.blob_id, 'hex') || ':' || f.size::text || ':' || " +
	"COALESCE(encode(f.sha256, 'hex'), '') || ':' || " +
	"COALESCE(encode(convert_to(f.name, 'UTF8'), 'hex'), '') || ':' || " +
	"COALESCE(encode(convert_to(f.media_type, 'UTF8'), 'hex'), '') || ':' || " +
	"(a.id IS NULL OR (a.state = 3 AND NOT " + DATABASE_ATTACHMENT_HELD_SQL +
	"))::text || ':' || COALESCE(a.removal_kind, " + DATABASE_ATTACHMENT_REMOVAL_MISSING_SQL +
	")::text || ':' || f.width::text || ':' || f.height::text, ',' ORDER BY f.position) " +
	"FROM message_report_files f LEFT JOIN attachments a ON a.blob_id = f.blob_id " +
	"WHERE f.report_id = p.id), ''), COALESCE(p.reporter_user_id, 0)::text, p.reason, " +
	"p.reported_at::text, COALESCE(p.closed_by_user_id, 0)::text, " +
	"COALESCE(p.closed_at::text, ''), p.note, COALESCE(encode(p.signer, 'hex'), '') " +
	"FROM (SELECT 1) one LEFT JOIN page p ON true LEFT JOIN rooms r ON r.id = p.room_id " +
	"ORDER BY p.id DESC"

// $1 closes report $2 with the note $3. When no other open report lists the message's files, the
// hold on them ends in the same statement (#316, database_held_files.odin). Columns: 'applied',
// 'closed' (it already was) or 'not_found' (also for a report $1 does not handle), the time, the
// accounts that handle it, and the blobs whose files may go now ("blob:kind", hex and the removal
// kind, comma separated).
DATABASE_CLOSE_MESSAGE_REPORT_SQL ::
	"WITH target AS (SELECT mr.id, mr.sender_user_id, mr.room_id, mr.message_at, mr.closed_at, " +
	"mr.chat_message_id, mr.direct_message_id " +
	"FROM message_reports mr, (SELECT $1::bigint AS user_id) h WHERE mr.id = $2::bigint AND " +
	DATABASE_HANDLES_REPORT_SQL + "), " +
	"done AS (UPDATE message_reports SET closed_at = CURRENT_TIMESTAMP, " +
	"closed_by_user_id = $1::bigint, note = $3::text WHERE closed_at IS NULL " +
	"AND id IN (SELECT id FROM target) RETURNING closed_at), " +
	"released AS (UPDATE attachments a SET held_until = now() FROM target t " +
	"WHERE EXISTS (SELECT 1 FROM done) AND a.held_until > now() " +
	"AND (a.chat_message_id = t.chat_message_id OR a.direct_message_id = t.direct_message_id) " +
	"AND NOT " + DATABASE_ATTACHMENT_REPORT_OPEN_SQL + "o.id <> t.id" +
	DATABASE_ATTACHMENT_REPORT_CLOSE_SQL + " RETURNING a.blob_id, a.removal_kind) " +
	"SELECT CASE WHEN EXISTS (SELECT 1 FROM done) THEN 'applied' " +
	"WHEN EXISTS (SELECT 1 FROM target) THEN 'closed' ELSE 'not_found' END, " +
	"COALESCE((SELECT closed_at::text FROM done), ''), " + DATABASE_REPORT_HANDLERS_SQL + ", " +
	"COALESCE((SELECT string_agg(encode(blob_id, 'hex') || ':' || removal_kind::text, ',') " +
	"FROM released), '')"

// The hourly pass: closed reports past common.MESSAGE_REPORTS_RETENTION_DAYS go, with their
// evidence, keys and file lists.
DATABASE_MESSAGE_REPORTS_SWEEP_SQL ::
	"WITH gone AS (DELETE FROM message_reports WHERE closed_at < now() - interval '90 days' " +
	"RETURNING id) SELECT count(*)::text FROM gone"

@(private = "file")
databaseMessageReportStatus :: proc(word: string) -> common.MessageReportStatus {
	switch word {
	case "filed":
		return .Filed
	case "invalid":
		return .Invalid
	case "not_found":
		return .NotFound
	case "own_message":
		return .OwnMessage
	case "already_reported":
		return .AlreadyReported
	case "too_many":
		return .TooMany
	case "too_many_open":
		return .TooManyOpen
	case "no_evidence":
		return .NoEvidence
	}
	return .Unknown
}

databaseExecuteReportMessage :: proc(
	conn: pg.Conn,
	request: common.DatabaseReportMessageRequest,
) -> common.DatabaseQueryResponse {
	result := databaseRunReportMessage(conn, request, false)
	defer if result != nil {
		pg.clear(result)
	}
	if result != nil &&
	   databaseReportStatusOf(result) == .NoEvidence &&
	   databaseReportEvidenceIsSigned(result, request) {
		pg.clear(result)
		result = databaseRunReportMessage(conn, request, true)
	}
	if result == nil {
		return databaseConnectionError(conn)
	}
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	filed := common.DatabaseReportMessageResult {
		status   = databaseReportStatusOf(result),
		reportId = databaseGetIntOrZero(result, 0, 1),
	}
	if filed.status == .Unknown {
		return databaseErrorResponse(strings.clone("unknown message report outcome"))
	}
	if filed.status != .Filed {
		return databaseSuccess(filed)
	}
	if filed.reportId <= 0 {
		// Another connection's report of the same version got in between (ON CONFLICT).
		filed.status = .AlreadyReported
		return databaseSuccess(filed)
	}
	handlers := databaseGetText(result, 0, 2)
	defer delete(handlers)
	filed.handlerUserIds = databaseParseIDList(handlers)
	return databaseSuccess(filed)
}

@(private = "file")
databaseReportStatusOf :: proc(result: pg.Result) -> common.MessageReportStatus {
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return .Unknown
	}
	word := databaseGetText(result, 0, 0)
	defer delete(word)
	return databaseMessageReportStatus(word)
}

@(private = "file")
databaseRunReportMessage :: proc(
	conn: pg.Conn,
	request: common.DatabaseReportMessageRequest,
	evidenceChecked: bool,
) -> pg.Result {
	request := request
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.reporterId)
	databaseMessageParamsAddInt(&params, request.conversationId)
	databaseMessageParamsAddInt(&params, request.messageId)
	databaseMessageParamsAddHex(&params, request.originalClientMessageId[:])
	databaseMessageParamsAddHex(&params, request.clientMessageId[:])
	databaseMessageParamsAddHex(
		&params,
		request.messageKey == {} ? nil : request.messageKey[:],
	)
	databaseMessageParamsAdd(&params, request.reason)
	sealed := len(request.sealed) > 0
	databaseMessageParamsAdd(&params, evidenceChecked ? "1" : "")
	databaseMessageParamsAdd(&params, evidenceChecked && !sealed ? request.content : "")
	databaseMessageParamsAddHex(
		&params,
		evidenceChecked && !sealed ? request.signature[:] : nil,
	)
	databaseMessageParamsAddHex(&params, evidenceChecked ? request.sealed : nil)
	databaseMessageParamsAddHex(
		&params,
		evidenceChecked ? common.messageSignerBytes(&request.signer) : nil,
	)
	query: cstring = DATABASE_REPORT_DIRECT_MESSAGE_SQL
	if request.kind == .Room {
		query = DATABASE_REPORT_ROOM_MESSAGE_SQL
	}
	return databaseMessageParamsRun(conn, query, &params)
}

// Whether the bytes the reporter sent are the version whose own the server no longer has: signed
// by the message's sender for this server, conversation and client message ID, by the device that
// the tombstone names, and a sealed room message at the chain position the tombstone keeps.
// Without the device, whoever has the key of one that was removed could make up what a deleted
// message said. result is the first run's 'no_evidence'.
@(private = "file")
databaseReportEvidenceIsSigned :: proc(
	result: pg.Result,
	request: common.DatabaseReportMessageRequest,
) -> bool {
	senderKey: common.IdentityPublicKeyBytes
	if databaseGetIntOrZero(result, 0, 3) <= 0 ||
	   !databaseGetHexBytes(result, 0, 4, senderKey[:]) ||
	   senderKey == {} ||
	   !databaseReportSignerIsTheOriginals(result, request.signer) {
		return false
	}
	if !common.messageSignerIsSet(request.signer) {
		return databaseReportEvidenceIsSignedBy(result, request, senderKey, senderKey)
	}
	// The sender's device whose tag the signer has, also one that was removed since: whether it
	// may have signed is for the reader's client to judge. Two devices with one tag (64 bits) are
	// as good as impossible, and then both are tried.
	devices := databaseGetText(result, 0, 10)
	defer delete(devices)
	remaining := devices
	for text in strings.split_iterator(&remaining, ",") {
		deviceKey: common.DevicePublicKeyBytes
		if !common.decodeHexIntoBuffer(text, deviceKey[:]) {
			continue
		}
		signer, ok := common.messageSignerKeyOfDevice(request.signer, senderKey, deviceKey)
		if ok && databaseReportEvidenceIsSignedBy(result, request, senderKey, signer) {
			return true
		}
	}
	return false
}

// Whether signer is of the device that signed the version, as far as its tombstone says.
@(private = "file")
databaseReportSignerIsTheOriginals :: proc(
	result: pg.Result,
	signer: common.MessageSigner,
) -> bool {
	expected := databaseGetText(result, 0, 11)
	defer delete(expected)
	if expected == DATABASE_REPORT_SIGNER_UNKNOWN {
		return true
	}
	tag, _, isDevice := common.MessageSigner_read(signer) or_return
	if !isDevice {
		return expected == ""
	}
	original: common.DeviceTag
	return common.decodeHexIntoBuffer(expected, original[:]) && tag == original
}

@(private = "file")
databaseReportEvidenceIsSignedBy :: proc(
	result: pg.Result,
	request: common.DatabaseReportMessageRequest,
	senderKey: common.IdentityPublicKeyBytes,
	signer: common.VerifyingKey,
) -> bool {
	senderID := databaseGetIntOrZero(result, 0, 3)
	recipientID := databaseGetIntOrZero(result, 0, 5)
	chainID: common.ChainID
	hasChain := databaseGetHexBytes(result, 0, 7, chainID[:]) && chainID != {}
	if len(request.sealed) == 0 {
		if hasChain {
			return false
		}
		attachmentsText := databaseGetText(result, 0, 9)
		defer delete(attachmentsText)
		attachments := databaseParseAttachmentRefs(attachmentsText)
		defer common.AttachmentRefs_deinit(&attachments)
		return common.plaintextEvidenceIsSigned(
			common.PlaintextEvidence {
				kind = request.kind,
				conversationID = request.kind == .Room ? request.conversationId : recipientID,
				senderUserID = senderID,
				original = request.originalClientMessageId,
				version = request.clientMessageId,
				content = request.content,
				signature = request.signature,
				attachments = attachments[:],
			},
			request.serverIdentityPublicKey,
			signer,
		)
	}
	if request.kind == .Room {
		message, err := common.decodeSealedRoomMessage(request.sealed)
		if err != .None ||
		   !hasChain ||
		   message.header.chainID != chainID ||
		   int(message.header.index) != databaseGetIntOrZero(result, 0, 8) {
			return false
		}
		return common.verifyRoomMessageSignature(
			message,
			common.RoomMessageContext {
				serverIdentityPublicKey = request.serverIdentityPublicKey,
				roomID = request.conversationId,
				senderUserID = senderID,
				clientMessageID = request.clientMessageId,
			},
			signer,
		) == .None
	}
	recipientKey: common.IdentityPublicKeyBytes
	if !databaseGetHexBytes(result, 0, 6, recipientKey[:]) || recipientKey == {} {
		return false
	}
	return common.verifyDirectMessageEvidence(
		request.sealed,
		common.DirectMessageAADFields {
			serverIdentityPublicKey = request.serverIdentityPublicKey,
			senderUserID = senderID,
			recipientUserID = recipientID,
			senderIdentityPublicKey = senderKey,
			recipientIdentityPublicKey = recipientKey,
			clientMessageID = request.clientMessageId,
		},
		signer,
	) == .None
}

databaseExecuteListMessageReports :: proc(
	conn: pg.Conn,
	request: common.DatabaseListMessageReportsRequest,
) -> common.DatabaseQueryResponse {
	// One more than a page tells whether another follows.
	limit := request.countOnly ? 0 : common.MESSAGE_REPORTS_PAGE_MAX + 1
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.actorUserId)
	databaseMessageParamsAdd(&params, request.closed ? "true" : "false")
	databaseMessageParamsAddInt(&params, request.beforeId)
	databaseMessageParamsAddInt(&params, limit)
	result := databaseMessageParamsRun(conn, DATABASE_LIST_MESSAGE_REPORTS_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	rows := pg.n_tuples(result)
	if pg.result_status(result) != .Tuples_OK || rows < 1 {
		return databaseResultError(&result)
	}
	listed := common.DatabaseListMessageReportsResult {
		openCount = databaseGetIntOrZero(result, 0, 0),
	}
	if pg.get_is_null(result, 0, 1) {
		return databaseSuccess(listed)
	}
	listed.hasMore = int(rows) > common.MESSAGE_REPORTS_PAGE_MAX
	count := min(rows, common.MESSAGE_REPORTS_PAGE_MAX)
	// Read into place: the entries hold keys, of which no copy should be left behind.
	listed.entries = make([dynamic]common.MessageReportEntry, count)
	for &entry, row in listed.entries {
		databaseGetMessageReportEntry(result, i32(row), &entry)
	}
	return databaseSuccess(listed)
}

// One row of DATABASE_LIST_MESSAGE_REPORTS_SQL into an empty entry. Owned strings and bytes.
@(private = "file")
databaseGetMessageReportEntry :: proc(
	result: pg.Result,
	row: i32,
	entry: ^common.MessageReportEntry,
) {
	entry^ = common.MessageReportEntry {
		id             = databaseGetIntOrZero(result, row, 1),
		roomId         = databaseGetIntOrZero(result, row, 2),
		roomName       = databaseGetText(result, row, 3),
		senderId       = databaseGetIntOrZero(result, row, 4),
		recipientId    = databaseGetIntOrZero(result, row, 5),
		messageId      = databaseGetIntOrZero(result, row, 6),
		versionAt      = databaseGetText(result, row, 9),
		messageDeleted = databaseGetBool(result, row, 10),
		content        = databaseGetText(result, row, 11),
		sealed         = databaseGetOwnedHexBytes(result, row, 13),
		reporterId     = databaseGetIntOrZero(result, row, 17),
		reason         = databaseGetText(result, row, 18),
		reportedAt     = databaseGetText(result, row, 19),
		closedById     = databaseGetIntOrZero(result, row, 20),
		closedAt       = databaseGetText(result, row, 21),
		note           = databaseGetText(result, row, 22),
	}
	entry.kind = entry.roomId > 0 ? .Room : .Direct
	// A malformed column leaves zeros, which no signature and no key matches.
	_ = databaseGetHexBytes(result, row, 7, entry.originalClientMessageId[:])
	_ = databaseGetHexBytes(result, row, 8, entry.clientMessageId[:])
	_ = databaseGetHexBytes(result, row, 12, entry.signature[:])
	_ = databaseGetHexBytes(result, row, 14, entry.messageKey[:])
	_ = databaseGetHexBytes(result, row, 15, entry.recipientIdentityPublicKey[:])
	entry.signer = databaseGetMessageSigner(result, row, 23)
	attachments := databaseGetText(result, row, 16)
	defer delete(attachments)
	entry.attachments = databaseParseAttachmentRefs(attachments)
}

databaseExecuteCloseMessageReport :: proc(
	conn: pg.Conn,
	request: common.DatabaseCloseMessageReportRequest,
) -> common.DatabaseQueryResponse {
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.actorUserId)
	databaseMessageParamsAddInt(&params, request.reportId)
	databaseMessageParamsAdd(&params, request.note)
	result := databaseMessageParamsRun(conn, DATABASE_CLOSE_MESSAGE_REPORT_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	word := databaseGetText(result, 0, 0)
	defer delete(word)
	switch word {
	case "applied":
		handlers := databaseGetText(result, 0, 2)
		defer delete(handlers)
		return databaseSuccess(
			common.DatabaseCloseMessageReportResult {
				outcome = .Applied,
				closedAt = databaseGetText(result, 0, 1),
				note = strings.clone(request.note),
				handlerUserIds = databaseParseIDList(handlers),
				releasedBlobs = databaseParseReleasedBlobs(result, 3),
			},
		)
	case "closed":
		return databaseSuccess(
			common.DatabaseCloseMessageReportResult{outcome = .AlreadyClosed},
		)
	}
	return databaseSuccess(common.DatabaseCloseMessageReportResult{outcome = .NotFound})
}

// The files DATABASE_CLOSE_MESSAGE_REPORT_SQL lets go. Owned.
@(private = "file")
databaseParseReleasedBlobs :: proc(
	result: pg.Result,
	column: i32,
) -> [dynamic]common.DatabaseAttachmentBlob {
	text := databaseGetText(result, 0, column)
	defer delete(text)
	blobs := make([dynamic]common.DatabaseAttachmentBlob)
	remaining := text
	for part in strings.split_iterator(&remaining, ",") {
		blob := common.DatabaseAttachmentBlob {
			state = .Removed,
		}
		hexLength := 2 * len(blob.blobId)
		if len(part) < hexLength + 1 ||
		   !common.decodeHexIntoBuffer(part[:hexLength], blob.blobId[:]) {
			continue
		}
		blob.removalKind, _ = databaseAttachmentRemovalKind(part[hexLength + 1:])
		append(&blobs, blob)
	}
	return blobs
}

databaseExecuteSweepMessageReports :: proc(conn: pg.Conn) -> common.DatabaseQueryResponse {
	params: DatabaseMessageParams
	result := databaseMessageParamsRun(conn, DATABASE_MESSAGE_REPORTS_SWEEP_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	return databaseSuccess(
		common.DatabaseSweepMessageReportsResult{deleted = databaseGetIntOrZero(result, 0, 0)},
	)
}
