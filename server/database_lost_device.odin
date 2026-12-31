package server

import "../common"
import "core:encoding/endian"
import "core:fmt"
import "pg"

// The server's help against people whom a lost or stolen computer let into an encrypted room
// (#86 package MD6, protocol 60, docs/plan/2026-12-24-multi-device.md, section 8.1, D40). Which
// rules there are and why: common/lost_device.odin, above ClientRemoveAddedByLostPayload.
//
// All of them are checked under the lock of the room's row, against the replayed log and not
// against room_members, before anything is written. What the server itself knows about time comes
// from two columns that nobody but the server fills: room_log_entries.created_at is there since the
// first encrypted room (migration 7) and user_device_lists.stored_at since the first list
// (migration 28), so a database of any age has them, and the help needs no migration.

// The newest Add of an account in room $1 that is not after version $2, and when the server
// received it. $3 is what such an entry has at LOST_DEVICE_ADD_OFFSET (hex), in both formats: the
// action and the target. The caller decodes the entry and checks both again.
DATABASE_LOST_DEVICE_ADD_SQL ::
	"SELECT encode(e.entry, 'hex'), floor(extract(epoch FROM e.created_at))::bigint::text " +
	"FROM room_log_entries e WHERE e.room_id = $1::bigint AND e.version <= $2::bigint " +
	"AND substring(e.entry FROM 50 FOR 9) = decode($3::text, 'hex') " +
	"ORDER BY e.version DESC LIMIT 1"

// Every list of account $1, and when the server first stored it: DATABASE_STORE_DEVICE_LIST_SQL
// leaves the time alone when a list comes again.
DATABASE_LOST_DEVICE_LISTS_SQL ::
	"SELECT encode(l.list, 'hex'), floor(extract(epoch FROM l.stored_at))::bigint::text " +
	"FROM user_device_lists l WHERE l.user_id = $1::bigint ORDER BY l.stored_at, l.list_hash"

// Behind the format, the room, the version and the hash of the entry before. SQL counts from 1.
LOST_DEVICE_ADD_OFFSET :: 1 + 8 + 8 + common.ROOM_LOG_HASH_SIZE
#assert(LOST_DEVICE_ADD_OFFSET == 49)

databaseExecuteRemoveAddedByLost :: proc(
	conn: pg.Conn,
	request: common.DatabaseRemoveAddedByLostRequest,
) -> common.DatabaseQueryResponse {
	transaction, beginOK := databaseRoomLogBegin(conn)
	if !beginOK {
		return databaseConnectionError(conn)
	}
	result, ok := databaseRemoveAddedByLostInTransaction(conn, request)
	if ok && result.result != .Removed {
		databaseRoomLogRollback(conn, transaction)
		return databaseSuccess(result)
	}
	if !ok || !databaseRoomLogCommit(conn, transaction) {
		common.DatabaseRemoveAddedByLostResult_deinit(&result)
		return databaseRoomLogRollbackFailed(conn, transaction)
	}
	return databaseSuccess(result)
}

// ok is false for a database error only.
@(private = "file")
databaseRemoveAddedByLostInTransaction :: proc(
	conn: pg.Conn,
	request: common.DatabaseRemoveAddedByLostRequest,
) -> (
	answer: common.DatabaseRemoveAddedByLostResult,
	ok: bool,
) {
	room, lockOK, _ := databaseRoomLogLock(conn, request.actorUserId, request.roomId)
	if !lockOK {
		return answer, false
	}
	if !room.found || !room.encrypted {
		answer.result = .NotAllowed
		return answer, true
	}
	work, loadOK, damaged := RoomLogWork_load(
		conn,
		request.roomId,
		room.logVersion,
		request.serverIdentityPublicKey,
	)
	if !loadOK {
		return answer, false
	}
	defer RoomLogWork_deinit(&work)
	accountKey, isMember := work.state.members[request.actorUserId]
	if damaged {
		// Whether the requester is a member is the log's to say, and it says nothing.
		answer.result = room.actorIsMember ? .Failed : .NotAllowed
		return answer, true
	}
	if !isMember {
		answer.result = .NotAllowed
		return answer, true
	}
	answer.result = databaseLostDeviceHelpRefusal(conn, request, &work, accountKey) or_return
	if answer.result != .Removed {
		return answer, true
	}
	if !RoomLogWork_addDevices(&work) {
		return answer, false
	}
	refused := RoomLogWork_writeServerEntry(
		&work,
		.Remove,
		request.targetUserId,
		work.state.members[request.targetUserId],
	) or_return
	if refused != .None {
		fmt.eprintfln(
			"[Database] The log of room %d refuses the server's removal: %v",
			request.roomId,
			refused,
		)
		answer.result = .Failed
		return answer, true
	}
	answer.memberUserIDs = roomLogSortedUserIDs(work.state.members)
	answer.update = RoomLogWork_takeUpdate(&work)
	return answer, true
}

// Removed when the server may help. work is the room's log, which names accountKey as the
// requester's.
@(private = "file")
databaseLostDeviceHelpRefusal :: proc(
	conn: pg.Conn,
	request: common.DatabaseRemoveAddedByLostRequest,
	work: ^RoomLogWork,
	accountKey: common.IdentityPublicKeyBytes,
) -> (
	result: common.AddedByLostResult,
	ok: bool,
) {
	if !common.verifyLostDevice(request.lost, accountKey) {
		return .Invalid, true
	}
	if request.lost.since == 0 {
		return .DayUnknown, true
	}
	if request.actorUserId in work.state.managers {
		return .RequesterManages, true
	}
	if request.targetUserId not_in work.state.members {
		return .NotMember, true
	}
	if request.targetUserId in work.state.managers {
		return .TargetManages, true
	}
	signer, receivedAt, found := databaseLostDeviceLastAdd(
		conn,
		request.roomId,
		work.state.version,
		request.targetUserId,
	) or_return
	if !found ||
	   signer.actorUserID != request.actorUserId ||
	   signer.actorIdentityKey != accountKey ||
	   signer.actorDeviceKey != request.lost.deviceKey {
		return .OtherAdded, true
	}
	removalStoredAt, removed := databaseLostDeviceRemovedAt(
		conn,
		request.actorUserId,
		accountKey,
		request.lost.deviceKey,
	) or_return
	if !removed {
		return .DeviceNotRemoved, true
	}
	if receivedAt < i64(request.lost.since) {
		return .AddedBefore, true
	}
	if receivedAt < common.lostDeviceHelpFrom(request.lost.since, removalStoredAt) {
		return .AddedTooLongAgo, true
	}
	return .Removed, true
}

// The newest Add of targetUserID, whose signature the replay has checked, and when the server
// received it, in Unix seconds. found is false without one: the target created the room.
@(private = "file")
databaseLostDeviceLastAdd :: proc(
	conn: pg.Conn,
	roomID, version, targetUserID: int,
) -> (
	entry: common.RoomLogDeviceEntry,
	receivedAt: i64,
	found: bool,
	ok: bool,
) {
	context.allocator = context.temp_allocator
	addOf := [9]u8 {
		0 = u8(common.RoomLogAction.Add),
	}
	endian.unchecked_put_u64le(addOf[1:], u64(targetUserID))
	result := databaseRoomLogQuery(
		conn,
		DATABASE_LOST_DEVICE_ADD_SQL,
		{
			fmt.tprintf("%d", roomID),
			fmt.tprintf("%d", version),
			common.encodeBytesToHex(addOf[:]),
		},
	)
	if result == nil {
		return
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return
	}
	if pg.n_tuples(result) == 0 {
		return {}, 0, false, true
	}
	data := databaseGetOwnedHexBytes(result, 0, 0)
	defer delete(data)
	receivedAt = i64(databaseGetIntOrZero(result, 0, 1))
	err: common.RoomLogError
	if len(data) > 0 && data[0] == common.ROOM_LOG_ENTRY_FORMAT {
		entry.base, err = common.decodeRoomLogEntry(data, nil)
		// Before the room heard of devices the account key was every account's only one.
		entry.actorDeviceKey = common.DevicePublicKeyBytes(entry.actorIdentityKey)
	} else {
		entry, err = common.decodeRoomLogDeviceEntry(data, nil, nil)
	}
	found = err == .None && entry.action == .Add && entry.targetUserID == targetUserID
	return entry, receivedAt, found, true
}

// When the server first stored a list of the account that removes the device, in Unix seconds.
@(private = "file")
databaseLostDeviceRemovedAt :: proc(
	conn: pg.Conn,
	userID: int,
	accountKey: common.IdentityPublicKeyBytes,
	deviceKey: common.DevicePublicKeyBytes,
) -> (
	storedAt: i64,
	found: bool,
	ok: bool,
) {
	result := databaseRoomLogQuery(
		conn,
		DATABASE_LOST_DEVICE_LISTS_SQL,
		{fmt.tprintf("%d", userID)},
	)
	if result == nil {
		return
	}
	defer pg.clear(result)
	if pg.result_status(result) != .Tuples_OK {
		return
	}
	for row in 0 ..< pg.n_tuples(result) {
		data := databaseGetOwnedHexBytes(result, row, 0)
		defer delete(data)
		buffer: [common.DEVICES_EVER_MAX]common.DeviceEntry
		list, err := common.verifyDeviceList(data, accountKey, buffer[:])
		if err != .None {
			continue // somebody changed it in the database
		}
		for entry in list.entries {
			if entry.deviceKey == deviceKey && entry.removedAt != 0 {
				return i64(databaseGetIntOrZero(result, row, 1)), true, true
			}
		}
	}
	return 0, false, true
}
