package server

import "../common"
import "core:slice"
import "core:strings"
import "pg"

// Direct message statements. Like the room statements, each client action is one SQL
// statement, so a check (does the recipient exist?) and the action it guards cannot race.

// Checks that the recipient exists and is not the sender, stores the message only then, and
// reads both nicknames from the same snapshot. $1 sender, $2 recipient, $3 content ('' for an
// encrypted message), $4 client message ID, $5 signature, $6 envelope (hex, '' for none), $7
// the recipient's identity key the envelope was verified against (hex; '' for a plaintext
// message), so an envelope is stored only while the recipient still has that key. A client
// message ID the sender used before stores nothing (direct_messages_sender_client_message_id; for
// an edit, also one since deleted, DATABASE_USED_DIRECT_EDITS_SQL). It always returns exactly one
// row: whether the recipient was accepted, then the stored ID and time (NULL when nothing was
// stored), both nicknames, and (protocol 25, D17) whether the two accounts may exchange messages:
// neither is restricted, they share a room, or one is an admin (database_registration.odin).
// Nothing is stored when they may not. The eighth column (#103) says whether the sender knows the
// recipient (DATABASE_DIRECT_PEER_KNOWN_*: they may meet or already have a conversation); a
// recipient it does not know is refused as unknown, never as restricted, so a restricted account
// cannot tell it from a missing one.
//
// A sender who was banned while the message waited in the queue has no recipient at all: the
// comparison with DATABASE_ACTOR_ACCOUNT_SQL is NULL then, so it is refused as unknown too.
//
// Protocol 27 (attachments plan D1, D11): $8..$12, $15 and $16 list the message's attachments
// (databaseAttachmentBindParams; all '' for none). Every listed blob must be the sender's, Ready
// and unbound, uploaded to this conversation (peer_user_id the recipient), encrypted exactly
// when the message is sealed, with the size and (plaintext) hash the message names: the
// seventh column (bind_ok). The insert stores the count and the bound CTE binds the blobs, in
// this statement.
//
// Protocol 49: $13 and $14 are the accounts and keys the envelope's wraps name
// (databaseWrapKeyParams). Protocol 54: it is stored only while they are the current keys of every
// active device of both accounts, except for those whose keys the sender left out by name ($17);
// the ninth column lists the accounts for which they are not (DATABASE_DEVICE_WRAPS_*). $6 is the
// envelope's core alone, $20 its wraps and $21 their leaf hashes, stored apart
// (direct_message_wraps); the last column says which device each wrap went to. $18 is the
// session's device key and $19 the signer it named, whose verdict is the last column but one
// (DATABASE_SIGNER_*).
//
// Protocol 53: the two columns before those are an encrypted message's change number and the one
// before it in the conversation (database_message_sync.odin), 0 for a plaintext message.
DATABASE_POST_DIRECT_MESSAGE_SQL ::
	"WITH recipient AS (SELECT id, nickname FROM users " +
	"WHERE id = $2::bigint AND id <> " + DATABASE_ACTOR_ACCOUNT_SQL +
	" AND ($7::text = '' OR public_key = decode($7::text, 'hex'))), " +
	"allowed AS (SELECT " + DATABASE_USERS_MAY_MEET_OPEN_SQL + "$1" +
	DATABASE_USERS_MAY_MEET_MIDDLE_SQL + "$2" + DATABASE_USERS_MAY_MEET_CLOSE_SQL + " AS ok), " +
	DATABASE_ATTACHMENT_BIND_INPUT_OPEN_SQL + "$8" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL +
	"$9" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$10" +
	DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$11" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL +
	"$12" + DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$15" +
	DATABASE_ATTACHMENT_BIND_INPUT_NEXT_SQL + "$16" + DATABASE_ATTACHMENT_BIND_INPUT_CLOSE_SQL +
	DATABASE_ATTACHMENT_BIND_CHECK_OPEN_SQL + "$1" + DATABASE_ATTACHMENT_BIND_CHECK_SEALED_SQL +
	"$6::text <> ''" + DATABASE_ATTACHMENT_BIND_CHECK_CONVERSATION_SQL +
	"a.peer_user_id IS DISTINCT FROM $2::bigint" + DATABASE_ATTACHMENT_BIND_CHECK_CLOSE_SQL +
	DATABASE_DEVICE_WRAPS_OPEN_SQL + "$13" + DATABASE_DEVICE_WRAPS_KEYS_SQL + "$14" +
	DATABASE_DEVICE_WRAPS_LEFT_OUT_SQL + "$17" + DATABASE_DEVICE_WRAPS_SENDER_SQL + "$1" +
	DATABASE_DEVICE_WRAPS_RECIPIENT_SQL + "$2" + DATABASE_DEVICE_WRAPS_CLOSE_SQL + ", " +
	DATABASE_SIGNER_OPEN_SQL + "$1" + DATABASE_SIGNER_DEVICE_SQL + "$18" +
	DATABASE_SIGNER_BYTES_SQL + "$19" + DATABASE_SIGNER_CLOSE_SQL + ", " +
	"stored AS (INSERT INTO direct_messages (sender_user_id, recipient_user_id, content, " +
	"client_message_id, signature, envelope, attachment_count, signer, wrap_hashes) " +
	"SELECT $1::bigint, recipient.id, $3::text, decode(NULLIF($4::text, ''), 'hex'), " +
	"decode(NULLIF($5::text, ''), 'hex'), decode(NULLIF($6::text, ''), 'hex'), " +
	"(SELECT count(*) FROM bind_in)::smallint, decode(NULLIF($19::text, ''), 'hex'), " +
	"decode(NULLIF($21::text, ''), 'hex') FROM recipient " +
	"WHERE (SELECT ok FROM allowed) AND (SELECT ok FROM bind_ok) " +
	"AND (SELECT verdict FROM signer) = 'known' " +
	"AND NOT EXISTS (SELECT 1 FROM outdated) " +
	"AND NOT EXISTS (SELECT 1 FROM " + DATABASE_USED_DIRECT_EDITS_SQL +
	" e WHERE e.sender_user_id = $1::bigint " +
	"AND e.client_message_id = decode(NULLIF($4::text, ''), 'hex')) " +
	"ON CONFLICT (sender_user_id, client_message_id) WHERE client_message_id IS NOT NULL " +
	"DO NOTHING RETURNING id, created_at, change_id), " +
	DATABASE_DIRECT_WRAPS_STORE_OPEN_SQL + "$20" + DATABASE_WRAPS_STORE_CLOSE_SQL + ", " +
	DATABASE_ATTACHMENT_BIND_UPDATE_OPEN_SQL + "direct_message_id" +
	DATABASE_ATTACHMENT_BIND_UPDATE_CLOSE_SQL +
	"SELECT EXISTS (SELECT 1 FROM recipient), s.id::text, s.created_at::text, " +
	"COALESCE((SELECT nickname FROM users WHERE id = $1::bigint), ''), " +
	"COALESCE((SELECT nickname FROM recipient), ''), (SELECT ok FROM allowed)::text, " +
	"(SELECT ok FROM bind_ok)::text, " + DATABASE_DIRECT_PEER_KNOWN_OPEN_SQL + "$1" +
	DATABASE_DIRECT_PEER_KNOWN_MIDDLE_SQL + "$2" + DATABASE_DIRECT_PEER_KNOWN_CLOSE_SQL +
	"::text, " + DATABASE_OUTDATED_KEYS_LIST_SQL +
	", CASE WHEN $6::text <> '' THEN COALESCE(s.change_id, 0) ELSE 0 END::text, " +
	"CASE WHEN $6::text <> '' AND s.id IS NOT NULL THEN " + DATABASE_DIRECT_LAST_CHANGE_OPEN_SQL +
	"$1" + DATABASE_DIRECT_LAST_CHANGE_MIDDLE_SQL + "$2" + DATABASE_DIRECT_LAST_CHANGE_CLOSE_SQL +
	" ELSE 0 END::text, (SELECT verdict FROM signer), " + DATABASE_DEVICE_WRAPS_LIST_SQL +
	" FROM (SELECT 1) AS one LEFT JOIN stored s ON true"

// The identity key of the recipient $2 of a message from $1, as hex ('' for an account without
// one); no row for an unknown account, the sender itself, any recipient of a banned sender, or
// (D17, #103) a peer the sender does not know (DATABASE_DIRECT_PEER_KNOWN_*), which must read as
// unknown. An envelope is checked against it before DATABASE_POST_DIRECT_MESSAGE_SQL stores it
// under the same key.
DATABASE_DIRECT_MESSAGE_RECIPIENT_KEY_SQL ::
	"SELECT COALESCE(encode(public_key, 'hex'), '') FROM users " +
	"WHERE id = $2::bigint AND id <> " + DATABASE_ACTOR_ACCOUNT_SQL + " AND " +
	DATABASE_DIRECT_PEER_KNOWN_OPEN_SQL + "$1" + DATABASE_DIRECT_PEER_KNOWN_MIDDLE_SQL + "$2" +
	DATABASE_DIRECT_PEER_KNOWN_CLOSE_SQL

// The sealed bytes of an encrypted direct message, or of an edit of one, for every statement that
// hands them to a client: a page of history, the conversation list, a message's edits and a sync.
// Two columns, read by databaseGetDirectSealed, which stand behind all others of their statement,
// the message's before its edit's:
//
//   DATABASE_DIRECT_SEALED_OPEN_SQL + envelope + DATABASE_DIRECT_SEALED_HASHES_SQL + wrap_hashes +
//   DATABASE_DIRECT_SEALED_MESSAGE_SQL (or _EDIT_SQL) + the row's ID +
//   DATABASE_DIRECT_SEALED_CLOSE_SQL
//
// The first is what the row has: a message's core, or the whole envelope of one from before
// protocol 54. The second is the reader's own wrap with what its path is computed from, '' for a
// message in one piece or without a wrap for the reader. It is the wrap made for the reader's
// device, or else one that was made for any device of the same account, now or earlier, and names a
// key which the reader says it holds (ClientHeldKeys). A page that leaves the sealed bytes out
// (omitSealed) gives NULL for the envelope and for the ID, so that no wrap is looked for.
//
// The statement has to begin with the CTE reader (DATABASE_READER_*).
DATABASE_DIRECT_SEALED_OPEN_SQL :: "COALESCE(encode("
DATABASE_DIRECT_SEALED_HASHES_SQL ::
	", 'hex'), ''), COALESCE((SELECT encode(int2send(ow.position) || ow.wrap || "
DATABASE_DIRECT_SEALED_MESSAGE_SQL ::
	", 'hex') FROM reader ow_r JOIN direct_message_wraps ow ON ow.device_id = ANY (ow_r.devices) " +
	"WHERE ow.message_id = "
DATABASE_DIRECT_SEALED_EDIT_SQL ::
	", 'hex') FROM reader ow_r JOIN direct_message_edit_wraps ow " +
	"ON ow.device_id = ANY (ow_r.devices) WHERE ow.edit_id = "
DATABASE_DIRECT_SEALED_CLOSE_SQL ::
	" AND (ow.device_id = ow_r.device_id OR substring(ow.wrap FROM 9 FOR 8) = ANY (ow_r.held)) " +
	"ORDER BY ow.device_id IS NOT DISTINCT FROM ow_r.device_id DESC, ow.position LIMIT 1), '')"
DATABASE_DIRECT_SEALED_COLUMN_COUNT :: 2

// The device that a page is for, as the CTE reader(device_id, devices, held):
//
//   DATABASE_READER_OPEN_SQL + account + DATABASE_READER_DEVICE_SQL + device key (hex) +
//   DATABASE_READER_HELD_SQL + the older keys it holds (bytea array) + DATABASE_READER_CLOSE_SQL
DATABASE_READER_OPEN_SQL ::
	"reader AS (SELECT max(ow_d.id) FILTER (WHERE ow_d.device_key = ow_i.device_key) " +
	"AS device_id, array_agg(ow_d.id) AS devices, ow_i.held FROM (SELECT "
DATABASE_READER_DEVICE_SQL :: "::bigint AS account, decode("
DATABASE_READER_HELD_SQL :: "::text, 'hex') AS device_key, "
DATABASE_READER_CLOSE_SQL ::
	"::bytea[] AS held) ow_i LEFT JOIN user_devices ow_d ON ow_d.user_id = ow_i.account " +
	"GROUP BY ow_i.held)"

// Returns the peer-exists flag on every row, with message columns NULL when the peer does
// not exist or the page is empty. Messages in both directions between $1 and $2 form one
// conversation. The caller passes limit + 1 as $4 to detect older messages. The protocol 17
// columns come as hex, '' when NULL.
//
// Protocol 25 (D17): a peer the requester may not meet (a restricted account on either side,
// no shared room, no admin) counts as missing unless the two already have a conversation, whose
// history stays readable after the last shared room is gone (DATABASE_DIRECT_PEER_KNOWN_*).
//
// Protocol 27: the message's attachments (DATABASE_MESSAGE_ATTACHMENTS_*), then its edit columns.
// Protocol 53: with $5 the envelopes of the message and of its edit are left out, and the column
// before them says that there are some. Protocol 54: $6 is the reader's device key and $7 the older
// keys it holds (DATABASE_READER_*); the message's signer follows its signature.
DATABASE_GET_DIRECT_HISTORY_SQL ::
	"WITH peer AS (SELECT (EXISTS (SELECT 1 FROM users WHERE id = $2::bigint) AND " +
	DATABASE_DIRECT_PEER_KNOWN_OPEN_SQL + "$1" + DATABASE_DIRECT_PEER_KNOWN_MIDDLE_SQL + "$2" +
	DATABASE_DIRECT_PEER_KNOWN_CLOSE_SQL + ") AS ok), " +
	DATABASE_READER_OPEN_SQL + "$1" + DATABASE_READER_DEVICE_SQL + "$6" +
	DATABASE_READER_HELD_SQL + "$7" + DATABASE_READER_CLOSE_SQL + " " +
	"SELECT p.ok, d.id::text, d.sender_user_id::text, d.recipient_user_id::text, " +
	"d.created_at::text, d.content, d.sender_nickname, d.recipient_nickname, " +
	"COALESCE(encode(d.client_message_id, 'hex'), ''), " +
	"COALESCE(encode(d.signature, 'hex'), ''), COALESCE(encode(d.signer, 'hex'), ''), " +
	DATABASE_MESSAGE_ATTACHMENTS_OPEN_SQL + "direct_message_id = d.id" +
	DATABASE_MESSAGE_ATTACHMENTS_CLOSE_SQL + ", " + DATABASE_MESSAGE_EDIT_COLUMNS_SQL +
	", (d.envelope IS NOT NULL)::text, " +
	DATABASE_DIRECT_SEALED_OPEN_SQL + "CASE WHEN $5::boolean THEN NULL ELSE d.envelope END" +
	DATABASE_DIRECT_SEALED_HASHES_SQL + "d.wrap_hashes" + DATABASE_DIRECT_SEALED_MESSAGE_SQL +
	"CASE WHEN $5::boolean THEN NULL ELSE d.id END" + DATABASE_DIRECT_SEALED_CLOSE_SQL + ", " +
	DATABASE_DIRECT_SEALED_OPEN_SQL + "CASE WHEN $5::boolean THEN NULL ELSE le.sealed END" +
	DATABASE_DIRECT_SEALED_HASHES_SQL + "le.wrap_hashes" + DATABASE_DIRECT_SEALED_EDIT_SQL +
	"CASE WHEN $5::boolean THEN NULL ELSE le.id END" + DATABASE_DIRECT_SEALED_CLOSE_SQL +
	" FROM peer p LEFT JOIN LATERAL (" +
	"SELECT dm.id, dm.sender_user_id, dm.recipient_user_id, dm.created_at, dm.content, " +
	"dm.client_message_id, dm.envelope, dm.signature, dm.signer, dm.wrap_hashes, " +
	"su.nickname AS sender_nickname, ru.nickname AS recipient_nickname " +
	"FROM direct_messages dm " +
	"JOIN users su ON su.id = dm.sender_user_id " +
	"JOIN users ru ON ru.id = dm.recipient_user_id " +
	"WHERE p.ok AND (" +
	"(dm.sender_user_id = $1::bigint AND dm.recipient_user_id = $2::bigint) OR " +
	"(dm.sender_user_id = $2::bigint AND dm.recipient_user_id = $1::bigint)) " +
	"AND ($3::bigint = 0 OR dm.id < $3::bigint) " +
	"ORDER BY dm.id DESC LIMIT $4::bigint) d ON true " +
	DATABASE_DIRECT_MESSAGE_EDITS_JOIN_OPEN_SQL + "d.id" +
	DATABASE_DIRECT_MESSAGE_EDITS_JOIN_MIDDLE_SQL + "d.id" + DATABASE_MESSAGE_EDITS_JOIN_CLOSE_SQL +
	"ORDER BY d.id DESC"

// The latest message per peer with the requester's read state: DISTINCT ON keeps the highest
// message ID of each peer, the inner query keeps the $2 newest conversations, and only those
// are counted. Unread is every message from the peer above the marker, or every message from
// the peer without one (migration 2), counted on direct_messages_by_sender_and_recipient and
// capped at common.UNREAD_COUNT_CAP ($3). Protocol 27: the message's attachments, then its edit
// columns, and its sealed bytes and its edit's. Protocol 54: $4 and $5 are the reader, as in the
// history.
DATABASE_LIST_DIRECT_CONVERSATIONS_SQL ::
	"WITH " + DATABASE_READER_OPEN_SQL + "$1" + DATABASE_READER_DEVICE_SQL + "$4" +
	DATABASE_READER_HELD_SQL + "$5" + DATABASE_READER_CLOSE_SQL + " " +
	"SELECT c.peer_id::text, u.nickname, c.id::text, c.sender_user_id::text, " +
	"c.created_at::text, c.content, COALESCE(m.last_read_message_id, 0)::text, " +
	"unread.n::text, COALESCE(encode(c.client_message_id, 'hex'), ''), " +
	"COALESCE(encode(c.signature, 'hex'), ''), COALESCE(encode(c.signer, 'hex'), ''), " +
	DATABASE_MESSAGE_ATTACHMENTS_OPEN_SQL + "direct_message_id = c.id" +
	DATABASE_MESSAGE_ATTACHMENTS_CLOSE_SQL + ", " + DATABASE_MESSAGE_EDIT_COLUMNS_SQL + ", " +
	DATABASE_DIRECT_SEALED_OPEN_SQL + "c.envelope" + DATABASE_DIRECT_SEALED_HASHES_SQL +
	"c.wrap_hashes" + DATABASE_DIRECT_SEALED_MESSAGE_SQL + "c.id" +
	DATABASE_DIRECT_SEALED_CLOSE_SQL + ", " + DATABASE_DIRECT_SEALED_OPEN_SQL + "le.sealed" +
	DATABASE_DIRECT_SEALED_HASHES_SQL + "le.wrap_hashes" + DATABASE_DIRECT_SEALED_EDIT_SQL +
	"le.id" + DATABASE_DIRECT_SEALED_CLOSE_SQL + " FROM (" +
	"SELECT * FROM (" +
	"SELECT DISTINCT ON (peer_id) peer_id, id, sender_user_id, created_at, content, " +
	"client_message_id, envelope, signature, signer, wrap_hashes FROM (" +
	"SELECT CASE WHEN sender_user_id = $1::bigint THEN recipient_user_id " +
	"ELSE sender_user_id END AS peer_id, id, sender_user_id, created_at, content, " +
	"client_message_id, envelope, signature, signer, wrap_hashes " +
	"FROM direct_messages " +
	"WHERE sender_user_id = $1::bigint OR recipient_user_id = $1::bigint) mine " +
	"ORDER BY peer_id, id DESC) latest ORDER BY id DESC LIMIT $2::bigint) c " +
	"JOIN users u ON u.id = c.peer_id " +
	"LEFT JOIN direct_read_markers m ON m.user_id = $1::bigint AND m.peer_user_id = c.peer_id " +
	"CROSS JOIN LATERAL (SELECT count(*) AS n FROM (" +
	"SELECT 1 FROM direct_messages d WHERE d.sender_user_id = c.peer_id " +
	"AND d.recipient_user_id = $1::bigint " +
	"AND d.id > COALESCE(m.last_read_message_id, 0) " + DATABASE_UNREAD_DIRECT_NOT_DELETED_SQL +
	"LIMIT $3::bigint) capped) unread " + DATABASE_DIRECT_MESSAGE_EDITS_JOIN_OPEN_SQL + "c.id" +
	DATABASE_DIRECT_MESSAGE_EDITS_JOIN_MIDDLE_SQL + "c.id" + DATABASE_MESSAGE_EDITS_JOIN_CLOSE_SQL +
	"ORDER BY c.id DESC"

// Every account the requester ($1) may see, the requester included. Online flags are not
// stored; the router adds them.
//
// Protocol 25 (D17): admins and holders of ApproveRegistrations see every account; anyone else
// sees an account unless one of the two is restricted, and then only when they share a room or
// the account is an admin. The eighth column is the account's restriction.
DATABASE_LIST_USERS_SQL ::
	"WITH viewer AS (SELECT u.id, u.restricted, ((" + DATABASE_ACTOR_PERMISSIONS_SQL + " & " +
	DATABASE_PERMISSION_APPROVE_REGISTRATIONS_SQL + ") <> 0) AS sees_all " +
	"FROM users u WHERE u.id = $1::bigint) " +
	"SELECT u.id::text, u.nickname, EXISTS (SELECT 1 FROM user_server_roles usr " +
	"JOIN server_roles sr ON sr.id = usr.role_id WHERE usr.user_id = u.id " +
	"AND sr.name = 'admin')::text, (u.banned_at IS NOT NULL)::text, " +
	"COALESCE(encode(u.public_key, 'hex'), ''), " +
	DATABASE_ENCRYPTION_KEY_STATUS_SQL + "::text, " +
	// Protocol 23: the account's role IDs, comma separated.
	"COALESCE((SELECT string_agg(usr.role_id::text, ',' ORDER BY usr.role_id) " +
	"FROM user_server_roles usr WHERE usr.user_id = u.id), ''), u.restricted::text " +
	"FROM users u CROSS JOIN viewer v WHERE u.id = v.id OR v.sees_all " +
	"OR (NOT v.restricted AND NOT u.restricted) " +
	"OR EXISTS (SELECT 1 FROM room_members ma JOIN room_members mb ON mb.room_id = ma.room_id " +
	"WHERE ma.user_id = v.id AND mb.user_id = u.id) " +
	"OR EXISTS (SELECT 1 FROM user_server_roles ah JOIN server_roles ar ON ar.id = ah.role_id " +
	"WHERE ah.user_id = u.id AND ar.builtin) " +
	"ORDER BY lower(u.nickname), u.id"

databaseExecutePostDirectMessage :: proc(
	conn: pg.Conn,
	request: common.DatabasePostDirectMessageRequest,
) -> common.DatabaseQueryResponse {
	senderIDParam := databaseIntParam(request.senderId)
	defer delete(senderIDParam)
	recipientIDParam := databaseIntParam(request.recipientId)
	defer delete(recipientIDParam)

	// An envelope is checked against the recipient's identity key first, and stored only under
	// that key (the insert's $7).
	recipientKeyHex := ""
	if len(request.envelope) > 0 {
		recipientKey, outcome, response, failed := databaseDirectMessageRecipientKey(
			conn,
			senderIDParam,
			recipientIDParam,
		)
		if failed {
			return response
		}
		if outcome == .Stored {
			outcome = databaseCheckSealedDirectMessage(request, recipientKey)
		}
		if outcome != .Stored {
			return databaseSuccess(common.DatabasePostDirectMessageResult{outcome = outcome})
		}
		recipientKeyHex = common.encodeBytesToHex(recipientKey[:])
	}
	defer delete(recipientKeyHex)

	clientMessageID, signature := request.clientMessageId, request.signature
	deviceKey, signer := request.deviceKey, request.signer
	sealed := len(request.envelope) > 0
	parts: DatabaseDirectEnvelope
	databaseSplitDirectEnvelope(request.envelope, &parts)
	bindParams := databaseAttachmentBindParams(request.attachments[:], sealed)
	wrapUsersParam, wrapKeysParam := databaseWrapKeyParams(parts.wraps)
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.senderId)
	databaseMessageParamsAddInt(&params, request.recipientId)
	databaseMessageParamsAdd(&params, request.content)
	databaseMessageParamsAddHex(
		&params,
		common.clientMessageIDIsSet(clientMessageID) ? clientMessageID[:] : nil,
	)
	databaseMessageParamsAddHex(&params, sealed || signature == {} ? nil : signature[:])
	databaseMessageParamsAddHex(&params, parts.core)
	databaseMessageParamsAdd(&params, recipientKeyHex)
	for param in bindParams[:5] {
		databaseMessageParamsAddOwned(&params, param)
	}
	databaseMessageParamsAddOwned(&params, wrapUsersParam)
	databaseMessageParamsAddOwned(&params, wrapKeysParam)
	for param in bindParams[5:] {
		databaseMessageParamsAddOwned(&params, param)
	}
	databaseMessageParamsAddOwned(&params, databaseKeyIDArrayParam(request.leftOutKeys[:]))
	databaseMessageParamsAddHex(&params, deviceKey[:])
	databaseMessageParamsAddHex(&params, common.messageSignerBytes(&signer))
	databaseMessageParamsAddHex(&params, parts.wraps)
	databaseMessageParamsAddHex(&params, parts.hashes)
	result := databaseMessageParamsRun(conn, DATABASE_POST_DIRECT_MESSAGE_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}

	if databaseGetBool(result, 0, 0) && !databaseGetBool(result, 0, 5) {
		// D17, #103: only a peer the sender knows hears why.
		outcome := common.DirectMessagePostOutcome.UnknownRecipient
		if databaseGetBool(result, 0, 7) {
			outcome = .Restricted
		}
		return databaseSuccess(common.DatabasePostDirectMessageResult{outcome = outcome})
	}
	if !databaseGetBool(result, 0, 0) {
		// The recipient checked above lost the key the envelope names in between.
		outcome := common.DirectMessagePostOutcome.UnknownRecipient
		if len(request.envelope) > 0 {
			outcome = .InvalidEnvelope
		}
		return databaseSuccess(common.DatabasePostDirectMessageResult{outcome = outcome})
	}
	if !databaseGetBool(result, 0, 6) {
		return databaseSuccess(
			common.DatabasePostDirectMessageResult{outcome = .AttachmentsRefused},
		)
	}
	switch databaseGetMessageSignerVerdict(result, 0, 11) {
	case .Known:
	case .UnknownList:
		return databaseSuccess(
			common.DatabasePostDirectMessageResult{outcome = .UnknownDeviceList},
		)
	case .Refused:
		return databaseSuccess(common.DatabasePostDirectMessageResult{outcome = .DeviceRefused})
	}
	if outdated := databaseGetOutdatedUserIDs(result, 8); len(outdated) > 0 {
		return databaseSuccess(
			common.DatabasePostDirectMessageResult {
				outcome = .OutdatedKeys,
				outdatedUserIDs = outdated,
			},
		)
	} else {
		delete(outdated)
	}
	if pg.get_is_null(result, 0, 1) {
		return databaseSuccess(common.DatabasePostDirectMessageResult{outcome = .Duplicate})
	}
	messageID, messageIDOK := databaseGetInt(result, 0, 1)
	if !messageIDOK {
		return databaseErrorResponse(strings.clone("database returned invalid message ID"))
	}
	envelope: []u8
	if sealed {
		envelope = slice.clone(parts.core)
	}
	return databaseSuccess(
		common.DatabasePostDirectMessageResult {
			outcome = .Stored,
			storedMessage = {
				id = messageID,
				senderId = request.senderId,
				senderNickname = databaseGetText(result, 0, 3),
				recipientId = request.recipientId,
				recipientNickname = databaseGetText(result, 0, 4),
				timestamp = databaseGetText(result, 0, 2),
				content = strings.clone(request.content),
				clientMessageId = request.clientMessageId,
				envelope = envelope,
				signature = sealed ? {} : request.signature,
				signer = request.signer,
				// Bound as listed: the statement checked each size (and plaintext hash).
				attachments = common.AttachmentRefs_clone(request.attachments[:]),
			},
			change = {
				id = databaseGetIntOrZero(result, 0, 9),
				previousId = databaseGetIntOrZero(result, 0, 10),
			},
			wraps = databaseGetDeviceWraps(result, 12, &parts),
		},
	)
}

// Reads the identity key of the recipient. outcome is UnknownRecipient for no such account (or
// the sender itself) and InvalidEnvelope for an account without a valid identity key, which no
// envelope can name; failed means the query failed and response says why.
@(private = "file")
databaseDirectMessageRecipientKey :: proc(
	conn: pg.Conn,
	senderIDParam, recipientIDParam: cstring,
) -> (
	key: common.IdentityPublicKeyBytes,
	outcome: common.DirectMessagePostOutcome,
	response: common.DatabaseQueryResponse,
	failed: bool,
) {
	params := [?][^]byte{transmute([^]byte)senderIDParam, transmute([^]byte)recipientIDParam}
	result := databaseExecParams(conn, DATABASE_DIRECT_MESSAGE_RECIPIENT_KEY_SQL, params[:])
	if result == nil {
		return {}, .Stored, databaseConnectionError(conn), true
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return {}, .Stored, databaseResultError(&result), true
	}
	if pg.n_tuples(result) == 0 {
		return {}, .UnknownRecipient, {}, false
	}
	if !databaseGetHexBytes(result, 0, 0, key[:]) || key == {} {
		return {}, .InvalidEnvelope, {}, false
	}
	return key, .Stored, {}, false
}

// The server's check of an envelope (design 4.5): every AAD field is known here, the sender's
// identity key is the session's and the recipient's is the database's, so a valid envelope is
// one the sender sealed for exactly this conversation on this server. Pure, for tests.
// Protocol 49: only a version 3 envelope (at most SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES).
databaseCheckSealedDirectMessage :: proc(
	request: common.DatabasePostDirectMessageRequest,
	recipientIdentityPublicKey: common.IdentityPublicKeyBytes,
) -> common.DirectMessagePostOutcome {
	valid := databaseDirectEnvelopeIsValid(
		request.envelope,
		common.DirectMessageAADFields {
			serverIdentityPublicKey = request.serverIdentityPublicKey,
			senderUserID = request.senderId,
			recipientUserID = request.recipientId,
			senderIdentityPublicKey = request.senderIdentityPublicKey,
			recipientIdentityPublicKey = recipientIdentityPublicKey,
			clientMessageID = request.clientMessageId,
		},
		request.signer,
		request.deviceKey,
	)
	return valid ? .Stored : .InvalidEnvelope
}

// The same for an edit too: a whole envelope that the device deviceKey signed (protocol 54) for
// what aad says, sealed for both sides.
databaseDirectEnvelopeIsValid :: proc(
	envelope: []u8,
	aad: common.DirectMessageAADFields,
	signer: common.MessageSigner,
	deviceKey: common.DevicePublicKeyBytes,
) -> bool {
	if len(envelope) == 0 ||
	   envelope[0] != common.SEALED_ENVELOPE_V3_VERSION ||
	   len(envelope) > common.SEALED_DIRECT_MESSAGE_ENVELOPE_MAX_BYTES ||
	   !common.clientMessageIDIsSet(aad.clientMessageID) ||
	   aad.recipientIdentityPublicKey == {} {
		return false
	}
	signedBy, signedOK := common.messageSignerKeyOfDevice(
		signer,
		aad.senderIdentityPublicKey,
		deviceKey,
	)
	return signedOK && common.verifyDirectMessageEnvelope(envelope, aad, signedBy) == .None
}

// DATABASE_DIRECT_SEALED_*'s columns, starting at first: an envelope, nil for none or a malformed
// one, which clients refuse, and the reader's own part of it in the form that travels
// (common/direct_message_wraps.odin), nil for a message in one piece, for one without a wrap for
// this device, and for a damaged row, which the client then cannot open. Both owned. The column
// has the wrap's position (two bytes, big-endian, as int2send writes it), the wrap, and the hashes
// of all of the envelope's wraps.
databaseGetDirectSealed :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
) -> (
	envelope: []u8,
	ownWrap: []u8,
) {
	envelope = databaseGetOwnedHexBytes(result, row, first)
	wrap := databaseGetOwnedHexBytes(result, row, first + 1)
	defer delete(wrap)
	if len(wrap) <= 2 + common.ENVELOPE_V3_WRAP_SIZE {
		return envelope, nil
	}
	return envelope,
		common.directMessageWrapFromHashes(
			wrap[2:][:common.ENVELOPE_V3_WRAP_SIZE],
			int(wrap[0]) << 8 | int(wrap[1]),
			wrap[2 + common.ENVELOPE_V3_WRAP_SIZE:],
		)
}

// The client message ID, the signature and the signer of a history or conversation row, starting
// at first, each hex ('' for NULL). A malformed value reads as absent.
@(private = "file")
databaseGetDirectMessageSecurity :: proc(
	result: pg.Result,
	row: i32,
	first: i32,
) -> (
	clientMessageID: common.ClientMessageID,
	signature: common.SignatureBytes,
	signer: common.MessageSigner,
) {
	if !databaseGetHexBytes(result, row, first, clientMessageID[:]) {
		clientMessageID = {}
	}
	if !databaseGetHexBytes(result, row, first + 1, signature[:]) {
		signature = {}
	}
	signer = databaseGetMessageSigner(result, row, first + 2)
	return
}

// The first column behind those of databaseGetStoredDirectMessage.
DATABASE_STORED_DIRECT_MESSAGE_COLUMNS_END :: 12 + DATABASE_MESSAGE_EDIT_COLUMN_COUNT

// A direct message (owned) from columns 1 to 22 of DATABASE_GET_DIRECT_HISTORY_SQL, which
// DATABASE_DIRECT_OUTCOME_SQL has in the same places, and the sealed bytes of the message and of
// its edit from sealedFirst on (DATABASE_DIRECT_SEALED_*).
databaseGetStoredDirectMessage :: proc(
	result: pg.Result,
	row: i32,
	sealedFirst: i32,
) -> (
	message: common.StoredDirectMessage,
	ok: bool,
) {
	messageID := databaseGetInt(result, row, 1) or_return
	senderID := databaseGetInt(result, row, 2) or_return
	recipientID := databaseGetInt(result, row, 3) or_return
	clientMessageID, signature, signer := databaseGetDirectMessageSecurity(result, row, 8)
	attachmentsText := databaseGetText(result, row, 11)
	attachments := databaseParseAttachmentRefs(attachmentsText)
	delete(attachmentsText)
	// Protocol 30: a tombstone carries no attachments (its files are Removed rows).
	editCount, lastEdit, deleted, deletion := databaseGetMessageEditColumns(result, row, 12)
	if deleted {
		common.AttachmentRefs_deinit(&attachments)
	}
	if lastEdit.id > 0 {
		lastEdit.sealed, lastEdit.ownWrap = databaseGetDirectSealed(
			result,
			row,
			sealedFirst + DATABASE_DIRECT_SEALED_COLUMN_COUNT,
		)
	}
	envelope, ownWrap := databaseGetDirectSealed(result, row, sealedFirst)
	return common.StoredDirectMessage {
			editCount = editCount,
			lastEdit = lastEdit,
			deleted = deleted,
			deletion = deletion,
			id = messageID,
			senderId = senderID,
			senderNickname = databaseGetText(result, row, 6),
			recipientId = recipientID,
			recipientNickname = databaseGetText(result, row, 7),
			timestamp = databaseGetText(result, row, 4),
			content = databaseGetText(result, row, 5),
			clientMessageId = clientMessageID,
			envelope = envelope,
			ownWrap = ownWrap,
			signature = signature,
			signer = signer,
			attachments = attachments,
		},
		true
}

databaseExecuteGetDirectHistory :: proc(
	conn: pg.Conn,
	request: common.DatabaseDirectHistoryRequest,
) -> common.DatabaseQueryResponse {
	limit := request.limit
	if limit < 1 || limit > common.HISTORY_PAGE_MAX_MESSAGES {
		limit = common.HISTORY_PAGE_MAX_MESSAGES
	}
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	peerUserIDParam := databaseIntParam(request.peerUserId)
	defer delete(peerUserIDParam)
	beforeMessageIDParam := databaseIntParam(request.beforeMessageID)
	defer delete(beforeMessageIDParam)
	limitParam := databaseIntParam(limit + 1)
	defer delete(limitParam)
	omitSealedParam: cstring = request.omitSealed ? "true" : "false"
	deviceParam, heldParam := databaseReaderParams(request.reader)
	defer delete(deviceParam)
	defer delete(heldParam)
	params := [?][^]byte {
		transmute([^]byte)userIDParam,
		transmute([^]byte)peerUserIDParam,
		transmute([^]byte)beforeMessageIDParam,
		transmute([^]byte)limitParam,
		transmute([^]byte)omitSealedParam,
		transmute([^]byte)deviceParam,
		transmute([^]byte)heldParam,
	}
	result := databaseExecParams(conn, DATABASE_GET_DIRECT_HISTORY_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) < 1 {
		return databaseResultError(&result)
	}
	if !databaseGetBool(result, 0, 0) {
		return databaseSuccess(common.DatabaseDirectHistoryResult{peerExists = false})
	}

	// Rows arrive newest first; drop the probe row and return the page oldest first.
	rowCount := 0
	for row in 0 ..< pg.n_tuples(result) {
		if !pg.get_is_null(result, row, 1) {
			rowCount += 1
		}
	}
	messageCount := min(rowCount, limit)
	messages := make([dynamic]common.StoredDirectMessage, 0, messageCount)
	for offset in 0 ..< messageCount {
		row := i32(messageCount - offset - 1)
		if message, ok := databaseGetStoredDirectMessage(
			result,
			row,
			DATABASE_STORED_DIRECT_MESSAGE_COLUMNS_END + 1,
		); ok {
			message.sealedOmitted =
				request.omitSealed &&
				databaseGetBool(result, row, DATABASE_STORED_DIRECT_MESSAGE_COLUMNS_END)
			append(&messages, message)
		}
	}
	return databaseSuccess(
		common.DatabaseDirectHistoryResult {
			peerExists = true,
			messages = messages,
			hasOlder = rowCount > limit,
		},
	)
}

databaseExecuteListDirectConversations :: proc(
	conn: pg.Conn,
	request: common.DatabaseDirectConversationListRequest,
) -> common.DatabaseQueryResponse {
	userIDParam := databaseIntParam(request.userId)
	defer delete(userIDParam)
	limitParam := databaseIntParam(common.DIRECT_CONVERSATIONS_MAX)
	defer delete(limitParam)
	capParam := databaseIntParam(common.UNREAD_COUNT_CAP)
	defer delete(capParam)
	deviceParam, heldParam := databaseReaderParams(request.reader)
	defer delete(deviceParam)
	defer delete(heldParam)
	params := [?][^]byte {
		transmute([^]byte)userIDParam,
		transmute([^]byte)limitParam,
		transmute([^]byte)capParam,
		transmute([^]byte)deviceParam,
		transmute([^]byte)heldParam,
	}
	result := databaseExecParams(conn, DATABASE_LIST_DIRECT_CONVERSATIONS_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}

	conversations := make([dynamic]common.DirectConversationSummary, 0, pg.n_tuples(result))
	for row in 0 ..< pg.n_tuples(result) {
		peerUserID, peerUserIDOK := databaseGetInt(result, row, 0)
		messageID, messageIDOK := databaseGetInt(result, row, 2)
		senderID, senderIDOK := databaseGetInt(result, row, 3)
		if !peerUserIDOK || !messageIDOK || !senderIDOK {
			continue
		}
		lastRead, _ := databaseGetInt(result, row, 6)
		unread, _ := databaseGetInt(result, row, 7)
		clientMessageID, signature, signer := databaseGetDirectMessageSecurity(result, row, 8)
		attachmentsText := databaseGetText(result, row, 11)
		lastAttachments := databaseParseAttachmentRefs(attachmentsText)
		delete(attachmentsText)
		editCount, lastEdit, deleted, deletion := databaseGetMessageEditColumns(result, row, 12)
		if deleted {
			common.AttachmentRefs_deinit(&lastAttachments)
		}
		sealedFirst := i32(12 + DATABASE_MESSAGE_EDIT_COLUMN_COUNT)
		if lastEdit.id > 0 {
			lastEdit.sealed, lastEdit.ownWrap = databaseGetDirectSealed(
				result,
				row,
				sealedFirst + DATABASE_DIRECT_SEALED_COLUMN_COUNT,
			)
		}
		envelope, ownWrap := databaseGetDirectSealed(result, row, sealedFirst)
		append(
			&conversations,
			common.DirectConversationSummary {
				lastEditCount = editCount,
				lastEdit = lastEdit,
				lastDeleted = deleted,
				lastDeletion = deletion,
				peerUserId = peerUserID,
				peerNickname = databaseGetText(result, row, 1),
				lastMessageID = messageID,
				lastSenderId = senderID,
				lastTimestamp = databaseGetText(result, row, 4),
				lastContent = databaseGetText(result, row, 5),
				lastReadMessageId = lastRead,
				unreadCount = unread,
				lastClientMessageId = clientMessageID,
				lastEnvelope = envelope,
				lastOwnWrap = ownWrap,
				lastSignature = signature,
				lastSigner = signer,
				lastAttachments = lastAttachments,
			},
		)
	}
	return databaseSuccess(
		common.DatabaseDirectConversationListResult{conversations = conversations},
	)
}

databaseExecuteListUsers :: proc(
	conn: pg.Conn,
	request: common.DatabaseUserDirectoryRequest,
) -> common.DatabaseQueryResponse {
	viewerParam := databaseIntParam(request.viewerUserId)
	defer delete(viewerParam)
	params := [?][^]byte{transmute([^]byte)viewerParam}
	result := databaseExecParams(conn, DATABASE_LIST_USERS_SQL, params[:])
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return databaseResultError(&result)
	}

	users := make([dynamic]common.UserSummary, 0, pg.n_tuples(result))
	for row in 0 ..< pg.n_tuples(result) {
		userID, userIDOK := databaseGetInt(result, row, 0)
		if !userIDOK {
			continue
		}
		roleIDs := databaseGetText(result, row, 6)
		defer delete(roleIDs)
		append(
			&users,
			common.UserSummary {
				roleIds = databaseParseIDList(roleIDs),
				id = userID,
				nickname = databaseGetText(result, row, 1),
				isAdmin = databaseGetBool(result, row, 2),
				isBanned = databaseGetBool(result, row, 3),
				identityPublicKey = databaseGetIdentityPublicKey(result, row, 4),
				encryptionKey = databaseGetEncryptionKeyStatus(result, row, 5),
				isRestricted = databaseGetBool(result, row, 7),
			},
		)
	}
	return databaseSuccess(common.DatabaseUserDirectoryResult{users = users})
}
