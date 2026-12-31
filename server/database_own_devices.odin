package server

import "../common"
import "core:fmt"
import "core:strings"
import "pg"

// The statements of the messages between the computers of one account (#86 package MD6, protocol
// 59, migration 38). What they are and how long they stay: common/own_device_protocol.odin. The
// router checked an envelope and its signature (router_own_devices.odin); what only the database
// knows is checked here, in the statement that stores: that the device still counts and its
// account is not banned, that the server has the lists that the signature names, that every wrap
// is for the current key of another active device of the same account, and that there is room.
//
// Aliases start with od.

// The session's device, as the CTE me(id, user_id), without a row if it does not count any more:
// OPEN + account + DEVICE + device key (hex) + CLOSE.
@(private = "file")
DATABASE_OWN_DEVICE_OPEN_SQL ::
	"me AS (SELECT od_d.id, od_d.user_id FROM user_devices od_d " +
	"WHERE od_d.removed_at = 0 AND od_d.user_id = "
@(private = "file")
DATABASE_OWN_DEVICE_KEY_SQL :: "::bigint AND od_d.device_key = decode("
@(private = "file")
DATABASE_OWN_DEVICE_CLOSE_SQL :: "::text, 'hex'))"

// $1 account, $2 device key, $3 signer, $4 the wraps' accounts, $5 their key IDs, $6 the core,
// $7 the leaf hashes, $8 the wraps, $9 urgent, $10 what the message costs each device, $11 how much
// of a device's room this sender may fill with it. One row: what became of it, its ID, whom it
// was stored for (DATABASE_DEVICE_WRAPS_LIST_SQL), and the device keys without room.
//
// Two wraps for one device cannot come from an honest client, and would break the primary key.
DATABASE_OWN_DEVICES_STORE_SQL ::
	"WITH " + DATABASE_OWN_DEVICE_OPEN_SQL + DATABASE_ACTOR_ACCOUNT_SQL +
	DATABASE_OWN_DEVICE_KEY_SQL + "$2" + DATABASE_OWN_DEVICE_CLOSE_SQL + ", " +
	DATABASE_SIGNER_OPEN_SQL + "$1" + DATABASE_SIGNER_DEVICE_SQL + "$2" +
	DATABASE_SIGNER_BYTES_SQL + "$3" + DATABASE_SIGNER_CLOSE_SQL + ", " +
	DATABASE_WRAPPED_OPEN_SQL + "$4" + DATABASE_WRAPPED_KEYS_SQL + "$5" +
	DATABASE_WRAPPED_CLOSE_SQL + ", " +
	"held AS (SELECT od_w.device_id, sum(octet_length(od_m.envelope) + 1152) AS bytes " +
	"FROM own_device_messages od_m JOIN own_device_message_wraps od_w " +
	"ON od_w.message_id = od_m.id WHERE od_m.sender_device_id = (SELECT id FROM me) " +
	"GROUP BY od_w.device_id), " +
	"full_devices AS (SELECT w.device_key FROM wrapped w JOIN held USING (device_id) " +
	"WHERE held.bytes + $10::bigint > $11::bigint), " +
	"verdict AS (SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM me) THEN 'device_refused' " +
	DATABASE_SIGNER_OUTCOME_SQL +
	"WHEN EXISTS (SELECT 1 FROM wrapped WHERE user_id <> $1::bigint " +
	"OR device_id = (SELECT id FROM me)) " +
	"OR (SELECT count(device_id) > count(DISTINCT device_id) FROM wrapped) THEN 'invalid' " +
	"WHEN EXISTS (SELECT 1 FROM wrapped WHERE device_id IS NULL) THEN 'outdated_keys' " +
	"WHEN EXISTS (SELECT 1 FROM full_devices) THEN 'mailbox_full' ELSE 'stored' END AS word), " +
	"stored AS (INSERT INTO own_device_messages (sender_device_id, signer, envelope, " +
	"wrap_hashes, urgent) SELECT me.id, decode($3::text, 'hex'), decode($6::text, 'hex'), " +
	"decode($7::text, 'hex'), $9::boolean FROM me " +
	"WHERE (SELECT word FROM verdict) = 'stored' RETURNING id), " +
	"wraps AS (INSERT INTO own_device_message_wraps (message_id, device_id, position, wrap) " +
	"SELECT s.id, w.device_id, (w.ord - 1)::smallint, " +
	"substring(decode($8::text, 'hex') FROM ((w.ord - 1) * 1152 + 1)::integer FOR 1152) " +
	"FROM stored s CROSS JOIN wrapped w) " +
	"SELECT (SELECT word FROM verdict), COALESCE((SELECT id FROM stored), 0), " +
	DATABASE_DEVICE_WRAPS_LIST_SQL + ", " +
	"COALESCE((SELECT string_agg(encode(device_key, 'hex'), ',') FROM full_devices), '');"

// What waits for the device $2 of the account $1 behind the message $3, at most $4: one row each,
// and always at least one, with whether messages for it were dropped.
DATABASE_OWN_DEVICES_FETCH_SQL ::
	"WITH " + DATABASE_OWN_DEVICE_OPEN_SQL + "$1" + DATABASE_OWN_DEVICE_KEY_SQL + "$2" +
	DATABASE_OWN_DEVICE_CLOSE_SQL + ", " +
	"waiting AS (SELECT od_w.message_id, od_w.position, od_w.wrap FROM own_device_message_wraps od_w " +
	"WHERE od_w.device_id = (SELECT id FROM me) AND od_w.message_id > $3::bigint " +
	"ORDER BY od_w.message_id LIMIT $4::integer) " +
	"SELECT COALESCE((SELECT od_d.own_messages_missed FROM user_devices od_d " +
	"WHERE od_d.id = (SELECT id FROM me)), false), COALESCE(od_m.id, 0), " +
	"encode(od_m.envelope, 'hex'), encode(od_m.signer, 'hex'), encode(od_m.wrap_hashes, 'hex'), " +
	"w.position, encode(w.wrap, 'hex') FROM (SELECT 1) one LEFT JOIN waiting w ON true " +
	"LEFT JOIN own_device_messages od_m ON od_m.id = w.message_id ORDER BY od_m.id;"

// The device $2 of the account $1 has the messages $3, and with $4 knows that it missed some.
DATABASE_OWN_DEVICES_CONFIRM_SQL ::
	"WITH " + DATABASE_OWN_DEVICE_OPEN_SQL + "$1" + DATABASE_OWN_DEVICE_KEY_SQL + "$2" +
	DATABASE_OWN_DEVICE_CLOSE_SQL + ", " +
	"heard AS (UPDATE user_devices SET own_messages_missed = false " +
	"WHERE $4::boolean AND own_messages_missed AND id = (SELECT id FROM me)), " +
	"had AS (DELETE FROM own_device_message_wraps od_w WHERE od_w.device_id = " +
	"(SELECT id FROM me) AND od_w.message_id = ANY ($3::bigint[]) RETURNING od_w.message_id) " +
	"DELETE FROM own_device_messages od_m WHERE od_m.id IN (SELECT message_id FROM had) " +
	"AND NOT EXISTS (SELECT 1 FROM own_device_message_wraps od_w WHERE od_w.message_id = od_m.id " +
	"AND od_w.device_id <> (SELECT id FROM me));"

// Drops up to $2 messages that are older than $1 days, and returns how many. Whoever had not come
// for one hears that it missed something.
DATABASE_OWN_DEVICES_EXPIRE_SQL ::
	"WITH old AS (SELECT id FROM own_device_messages " +
	"WHERE stored_at < now() - $1::integer * interval '1 day' ORDER BY stored_at " +
	"LIMIT $2::integer), " +
	"missed AS (UPDATE user_devices SET own_messages_missed = true WHERE removed_at = 0 " +
	"AND NOT own_messages_missed AND id IN (SELECT od_w.device_id " +
	"FROM own_device_message_wraps od_w WHERE od_w.message_id IN (SELECT id FROM old))), " +
	"gone AS (DELETE FROM own_device_messages WHERE id IN (SELECT id FROM old) RETURNING 1) " +
	"SELECT count(*) FROM gone;"

// How many messages one statement drops for their age. Each has at most 12 KB and four wraps.
DATABASE_OWN_DEVICES_EXPIRE_MAX :: 1000

// What is from a device of the account $1 that does not count any more, or only for such devices;
// then what else is for one.
DATABASE_OWN_DEVICES_DROP_MESSAGES_SQL ::
	"DELETE FROM own_device_messages od_m USING user_devices od_d " +
	"WHERE od_d.id = od_m.sender_device_id AND od_d.user_id = $1::bigint " +
	"AND (od_d.removed_at <> 0 OR NOT EXISTS (SELECT 1 FROM own_device_message_wraps od_w " +
	"JOIN user_devices od_r ON od_r.id = od_w.device_id " +
	"WHERE od_w.message_id = od_m.id AND od_r.removed_at = 0));"
DATABASE_OWN_DEVICES_DROP_WRAPS_SQL ::
	"DELETE FROM own_device_message_wraps od_w USING user_devices od_d " +
	"WHERE od_d.id = od_w.device_id AND od_d.user_id = $1::bigint AND od_d.removed_at <> 0;"

// For the transaction that stored the list which removes the device (databaseStoreLists).
databaseDropRemovedOwnMessages :: proc(conn: pg.Conn, userID: int) -> bool {
	userParam := fmt.tprintf("%d", userID)
	return(
		databaseRoomLogCommand(conn, DATABASE_OWN_DEVICES_DROP_MESSAGES_SQL, {userParam}) &&
		databaseRoomLogCommand(conn, DATABASE_OWN_DEVICES_DROP_WRAPS_SQL, {userParam}) \
	)
}

databaseExecuteOwnDevices :: proc(
	conn: pg.Conn,
	request: common.DatabaseOwnDevicesRequest,
) -> common.DatabaseQueryResponse {
	switch request.action {
	case .Store:
		return databaseStoreOwnMessage(conn, request)
	case .Fetch:
		return databaseFetchOwnMessages(conn, request)
	case .Confirm:
		return databaseConfirmOwnMessages(conn, request)
	case .Expire:
	}
	return databaseExpireOwnMessages(conn)
}

// How much of a device's room one sender may fill with a message that is urgent or not.
ownDeviceMailboxRoom :: proc(urgent: bool) -> int {
	return(
		common.OWN_DEVICE_MAILBOX_SENDER_MAX_BYTES -
		(urgent ? 0 : common.OWN_DEVICE_MAILBOX_URGENT_BYTES) \
	)
}

@(private = "file")
databaseOwnDevicesResult :: proc(word: string) -> common.OwnDeviceMessageResult {
	switch word {
	case "stored":
		return .Stored
	case "mailbox_full":
		return .MailboxFull
	case "outdated_keys":
		return .OutdatedKeys
	case "unknown_device_list":
		return .UnknownDeviceList
	}
	return .Invalid
}

@(private = "file")
databaseStoreOwnMessage :: proc(
	conn: pg.Conn,
	request: common.DatabaseOwnDevicesRequest,
) -> common.DatabaseQueryResponse {
	deviceKey, signer := request.deviceKey, request.signer
	parts: DatabaseDirectEnvelope
	databaseSplitDirectEnvelope(request.envelope, &parts)
	if len(parts.wraps) == 0 {
		return databaseSuccess(
			common.DatabaseOwnDevicesResult{action = .Store, result = .Invalid},
		)
	}
	wrapUsers, wrapKeys := databaseWrapKeyParams(parts.wraps)
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.userId)
	databaseMessageParamsAddHex(&params, deviceKey[:])
	databaseMessageParamsAddHex(&params, common.messageSignerBytes(&signer))
	databaseMessageParamsAddOwned(&params, wrapUsers)
	databaseMessageParamsAddOwned(&params, wrapKeys)
	databaseMessageParamsAddHex(&params, parts.core)
	databaseMessageParamsAddHex(&params, parts.hashes)
	databaseMessageParamsAddHex(&params, parts.wraps)
	databaseMessageParamsAdd(&params, request.urgent ? "true" : "false")
	databaseMessageParamsAddInt(&params, common.ownDeviceMessageCost(len(parts.core)))
	databaseMessageParamsAddInt(&params, ownDeviceMailboxRoom(request.urgent))
	result := databaseMessageParamsRun(conn, DATABASE_OWN_DEVICES_STORE_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	word := databaseGetText(result, 0, 0)
	defer delete(word)
	answer := common.DatabaseOwnDevicesResult {
		action = .Store,
		result = databaseOwnDevicesResult(word),
	}
	#partial switch answer.result {
	case .Stored:
		answer.id = databaseGetIntOrZero(result, 0, 1)
		answer.core = make([]u8, len(parts.core))
		copy(answer.core, parts.core)
		answer.signer = request.signer
		answer.recipients = databaseGetDeviceWraps(result, 2, &parts)
	case .MailboxFull:
		text := databaseGetText(result, 0, 3)
		defer delete(text)
		remaining := text
		for part in strings.split_iterator(&remaining, ",") {
			key: common.DevicePublicKeyBytes
			if common.decodeHexIntoBuffer(part, key[:]) {
				append(&answer.full, key)
			}
		}
	}
	return databaseSuccess(answer)
}

@(private = "file")
databaseFetchOwnMessages :: proc(
	conn: pg.Conn,
	request: common.DatabaseOwnDevicesRequest,
) -> common.DatabaseQueryResponse {
	deviceKey := request.deviceKey
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.userId)
	databaseMessageParamsAddHex(&params, deviceKey[:])
	databaseMessageParamsAddInt(&params, request.afterId)
	// One more, to know whether there are more.
	databaseMessageParamsAddInt(&params, common.OWN_DEVICE_MESSAGES_PAGE_MAX + 1)
	result := databaseMessageParamsRun(conn, DATABASE_OWN_DEVICES_FETCH_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) == 0 {
		return databaseResultError(&result)
	}
	answer := common.DatabaseOwnDevicesResult {
		action  = .Fetch,
		result  = .Stored,
		missed  = databaseGetBool(result, 0, 0),
		hasMore = pg.n_tuples(result) > common.OWN_DEVICE_MESSAGES_PAGE_MAX,
	}
	for row in 0 ..< min(pg.n_tuples(result), common.OWN_DEVICE_MESSAGES_PAGE_MAX) {
		id := databaseGetIntOrZero(result, row, 1)
		if id == 0 {
			break // nothing waits
		}
		hashes := databaseGetOwnedHexBytes(result, row, 4)
		defer delete(hashes)
		wrap := databaseGetOwnedHexBytes(result, row, 6)
		defer delete(wrap)
		append(
			&answer.messages,
			common.OwnDeviceMessage {
				id = id,
				envelope = databaseGetOwnedHexBytes(result, row, 2),
				ownWrap = common.directMessageWrapFromHashes(
					wrap,
					databaseGetIntOrZero(result, row, 5),
					hashes,
				),
				signer = databaseGetMessageSigner(result, row, 3),
			},
		)
	}
	return databaseSuccess(answer)
}

@(private = "file")
databaseConfirmOwnMessages :: proc(
	conn: pg.Conn,
	request: common.DatabaseOwnDevicesRequest,
) -> common.DatabaseQueryResponse {
	deviceKey := request.deviceKey
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, request.userId)
	databaseMessageParamsAddHex(&params, deviceKey[:])
	databaseMessageParamsAddOwned(&params, databaseIntArrayParam(request.ids[:]))
	databaseMessageParamsAdd(&params, request.missed ? "true" : "false")
	result := databaseMessageParamsRun(conn, DATABASE_OWN_DEVICES_CONFIRM_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Command_OK {
		return databaseResultError(&result)
	}
	return databaseSuccess(
		common.DatabaseOwnDevicesResult{action = .Confirm, result = .Stored},
	)
}

@(private = "file")
databaseExpireOwnMessages :: proc(conn: pg.Conn) -> common.DatabaseQueryResponse {
	params: DatabaseMessageParams
	defer databaseMessageParamsFree(&params)
	databaseMessageParamsAddInt(&params, common.OWN_DEVICE_MESSAGE_DAYS_MAX)
	databaseMessageParamsAddInt(&params, DATABASE_OWN_DEVICES_EXPIRE_MAX)
	result := databaseMessageParamsRun(conn, DATABASE_OWN_DEVICES_EXPIRE_SQL, &params)
	if result == nil {
		return databaseConnectionError(conn)
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK || pg.n_tuples(result) != 1 {
		return databaseResultError(&result)
	}
	return databaseSuccess(
		common.DatabaseOwnDevicesResult {
			action = .Expire,
			result = .Stored,
			expired = databaseGetIntOrZero(result, 0, 0),
		},
	)
}
