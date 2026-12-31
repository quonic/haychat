package client

import "../common"
import "core:crypto"
import "core:fmt"
import "core:math/rand"
import "core:slice"
import "core:strings"
import "core:time"

// Encrypted rooms' member logs (protocol 18, e2ee-design.md 6.1, 6.2). The server's
// room_members decides access to sends and history, but never who an encrypted room's keys
// go to: that is the verified log's member list, which only this file builds.
//
// Verification:
//
// - A room's log is fetched whole (ClientFetchRoomLog after version 0, page by page) the first
//   time this session needs it, and replayed with common.RoomLogState_apply against this
//   profile's pins (E1, key store): every identity key an entry names must equal the pin for
//   that user, and this profile's own key for itself. The head this profile verified before
//   (key store format 3) must be in the log with the same hash (else Fork) and the log must
//   reach it (else Rollback).
// - After that, entries are applied one by one as they arrive (live ServerRoomLog or a fetch
//   after the verified version). An entry at the verified version must hash to the verified
//   head; earlier ones are skipped (the hash chain binds them); a gap fetches what is missing.
// - Users the log names without a pin are fetched (State_e2eeRequestUserKeys), which pins them
//   on first use through E1; once their keys arrive the identities the log accepted are checked
//   against the new pins (State_roomLogsPinsChanged). An account that never published a bundle
//   stays unpinned: the log's own consistency and the stored head hold its key.
// - Every failure is fatal for the room until the client restarts: status Failed, the warning
//   ROOM_LOG_CHANGED_WARNING on the room and its Members page, no signing, nothing retried or
//   accepted later. A restart replays the whole log again, against the same stored head.
//
// Devices (protocol 55, #86, docs/plan/2026-12-24-multi-device.md 8.1):
//
// - The log also says which devices of each account count at which version
//   (common.RoomLogDeviceState). ServerRoomLog brings the device lists that its entries name. An
//   entry whose list is missing cannot be checked, which is the only thing that is not fatal: the
//   log is fetched again after a pause.
// - A list from the log is worth as much as one from anywhere else, because the account key signed
//   it: the pins learn it (State_roomLogLearnLists).
// - Whoever has heard of the removal of a member's device that the log does not show yet writes
//   nothing at a later version than the one at which it heard of it, until the log shows it or none
//   of the account's devices can sign there any more (RoomLogRoom.removals, D34).
// - Key envelopes name the hash of the entry at their epoch (State_roomLogHashAt). Another hash
//   under a valid signature means that the server shows its members different logs, and fails the
//   room like any other failure (State_roomLogDiffers, D35).
//
// Signing (State_roomLogAppend): an entry is built on the verified head, checked locally with
// RoomLogDeviceState_validate (unless the caller is the harness, which wants the server's refusal),
// signed with this device's key over the pinned server key, and sent. Nothing changes locally until
// the server's ServerRoomLog echo arrives and verifies like any other entry. A change that the
// server refuses because it lacks a device list named there is signed once more after the list was
// uploaded (RoomLogSentChange).
//
// Sender chains (room_chains.odin, E4b) use State_roomLogVerified (the members of the current
// epoch = its version), State_roomLogEpoch, State_roomLogWasMember (members of earlier epochs)
// and are told about every verified change or failure (State_roomChainsLogChanged);
// State.roomLogChanged is a hook for tests (nil by default).

ROOM_LOG_CHANGED_WARNING :: "This room's member list was changed on the server"
// Protocol 33 (#195): a room whose only manager was banned.
ROOM_LOG_NO_MANAGER_NOTE :: "This room has no manager left, so nobody can add members."
ROOM_LOG_NO_MANAGER_MEMBERS_NOTE :: "This room has no manager left; only members can add people."
ROOM_LOG_NOT_SET_UP_NOTE :: "This encrypted room's member list has not been set up yet"
// Protocol 55 (#86).
ROOM_LOG_REMOVAL_WAIT_FORMAT ::
	"This server has not recorded that %s removed a device. Your messages wait until it does."
ROOM_LOG_OWN_REMOVAL_WAIT_TEXT ::
	"This server has not recorded that you removed a device. Your messages wait until it does."
// How long messages wait for that before the room says so.
ROOM_LOG_REMOVAL_NOTE_MS :: 30_000
ROOM_LOG_REMOVED_DEVICE_ADDED_FORMAT :: "%s was added by a device that %s has removed since."
ROOM_LOG_OWN_REMOVED_DEVICE_ADDED_FORMAT :: "%s was added by a device that you have removed since."
ROOM_LOG_DEVICES_USED_UP_TEXT ::
	"This device cannot take part in this room. Your account has used up its 64 devices here."
ROOM_LOG_DEVICE_NOT_LISTED_TEXT ::
	"This device cannot take part in this room. The server has not added it to the member list."
#assert(common.DEVICES_EVER_MAX == 64)
ROOM_LOG_LOST_DEVICE_ADDED_FORMAT :: "%s was added by a computer that you lost."
ROOM_LOG_LOST_DEVICE_STAYS_FORMAT ::
	"%s was added by a computer that you lost. You said that this may stay."
ROOM_LOG_LOST_DEVICE_STAYS_ELSEWHERE_FORMAT ::
	"%s was added by a computer that you lost. It was said on %s that this may stay."

RoomLogStatus :: enum u8 {
	Unknown, // Never fetched in this session
	Loading, // A whole-log fetch is collecting pages
	Verified, // state holds the verified log (version 0: the creator has not set it up yet)
	Failed, // Fatal: failure says why; never retried in this run
}

// One verified change, for the room's event lines (roomLogEventText). Who did what is kept,
// not the text, so names follow renames.
RoomLogEventLine :: struct {
	version:         int,
	action:          common.RoomLogAction,
	actorUserID:     int, // 0 for the server
	actorDeviceKey:  common.DevicePublicKeyBytes, // The account key in format 1
	targetUserID:    int,
	actorWasManager: bool,
	access:          common.RoomLogAccess, // Create and SetAccess
	managerCount:    int, // Create
	createdAt:       u64,
}

// One stretch of epochs during which userID was a member: fromEpoch <= epoch < untilEpoch
// (untilEpoch 0 while still a member). Sender chains (room_chains.odin) check a distribution's
// sender, and a key request's requester, against it.
RoomLogMembership :: struct {
	userID:     int,
	fromEpoch:  int,
	untilEpoch: int,
}

// A removal that this profile knows of and the log does not show, of a device that could still sign
// something in the room (common.RoomLogDeviceState_awaitsRemoval).
RoomLogAwaitedRemoval :: struct {
	userID:         int,
	deviceKey:      common.DevicePublicKeyBytes,
	// The version at which this client heard of it: only there it goes on writing. 0 when the log
	// was read or moved on when it was already known.
	heardAtVersion: int,
}

RoomLogRoom :: struct {
	roomID:          int,
	status:          RoomLogStatus,
	state:           common.RoomLogDeviceState,
	// The hash of every verified entry, in version order.
	entryHashes:     [dynamic]common.RoomLogHash,
	// The first entry of format 2, or 0: every envelope of its epoch or a later one names a hash.
	deviceVersion:   int,
	// Who was a member in which epochs, from the verified entries (E4b).
	memberships:     [dynamic]RoomLogMembership,
	failure:         common.RoomLogError,
	failedVersion:   int,
	events:          [dynamic]RoomLogEventLine,
	// A whole-log fetch's pages so far (owned), replayed once the last one arrived, and the device
	// lists that came with them (owned).
	collecting:      [dynamic][]u8,
	collectingLists: [dynamic][]u8,
	fetching:        bool,
	serverHead:      int,
	// #285: the pause after a fetch that failed; then it goes out again while anything waits for
	// the log (State_roomLogsTick).
	fetchRetry:      E2EERetry,
	// Protocol 55: what the log does not show yet, and since when nothing is written because of it
	// (State_e2eeNowMS; 0: it does not wait).
	removals:        [dynamic]RoomLogAwaitedRemoval,
	waitsSinceMS:    i64,
	waitNoteIsDue:   bool, // For ROOM_LOG_REMOVAL_NOTE_MS now
	// The managers that the first entry names, which its line in events does not have.
	founders:        [dynamic]int,
	lost:            RoomLost, // room_lost.odin
}

RoomLogRoom_deinit :: proc(room: ^RoomLogRoom) {
	common.RoomLogDeviceState_deinit(&room.state)
	delete(room.entryHashes)
	delete(room.events)
	delete(room.memberships)
	RoomLogRoom_clearCollecting(room)
	delete(room.removals)
	delete(room.founders)
	RoomLost_deinit(&room.lost)
	room^ = {}
}

RoomLogRoom_clearCollecting :: proc(room: ^RoomLogRoom) {
	common.deviceListsDelete(&room.collecting)
	common.deviceListsDelete(&room.collectingLists)
}

ServerRoomLogs :: struct {
	serverID:        int,
	// The pinned server key the logs were verified with; a new pin starts over.
	serverPublicKey: common.IdentityPublicKeyBytes,
	rooms:           [dynamic]RoomLogRoom,
}

ServerRoomLogs_deinit :: proc(logs: ^ServerRoomLogs) {
	for &room in logs.rooms {
		RoomLogRoom_deinit(&room)
	}
	delete(logs.rooms)
	logs^ = {}
}

// An encrypted room being created: ClientCreateRoom went out (or waits for managers' keys),
// and the Create entry is signed once ServerCreateRoom names the room.
RoomLogPendingCreate :: struct {
	serverID:     int,
	name:         string, // Owned, as sent (validated)
	description:  string, // Owned
	roomType:     common.RoomType,
	access:       common.RoomAccess,
	history:      common.RoomHistoryVisibility,
	creatorJoins: bool,
	managers:     [dynamic]int, // Owned; this account first
	sent:         bool,
}

RoomLogPendingCreate_deinit :: proc(pending: ^RoomLogPendingCreate) {
	delete(pending.name)
	delete(pending.description)
	delete(pending.managers)
	pending^ = {}
}

// A signed change that waits for its target's key (an Add or AddManager of an unpinned user).
RoomLogPendingAction :: struct {
	serverID:     int,
	roomID:       int,
	action:       common.RoomLogAction,
	targetUserID: int,
	checkRights:  bool,
}

// Protocol 55: a change that was sent and has no answer yet (State.roomLogSentChanges). The server
// answers changes in the order in which they were sent, each with its own entry in a ServerRoomLog
// or with a refusal, which does not say what it refuses: it is about the oldest one. The server
// refuses one that names a device list it does not have (ROOM_LOG_LIST_UNKNOWN_MESSAGE): it lost
// the list, or this profile has it from another server. Then the change moves to
// State.roomLogRefusedChanges, the accounts that it names are asked for again, which uploads what
// the server lacks, and the change is signed and sent once more. While it waits there, neither
// another entry of its room nor another change of the user's ends it.
RoomLogSentChange :: struct {
	serverID:      int,
	roomID:        int, // 0: there is none
	action:        common.RoomLogAction,
	targetUserID:  int,
	access:        common.RoomLogAccess,
	checkRights:   bool,
	create:        RoomLogPendingCreate, // Owned; only of a Create
	entryHash:     common.RoomLogHash, // Of the entry that was sent
	isSecondTry:   bool,
	// The server refused something with a sentence that other requests get too, which may have
	// been this change. The next refusal of a change is rather about a later one.
	maybeAnswered: bool,
	// Of room_undo.odin: the user is not told of a refusal, and it is tried again.
	isUndo:        bool,
}

RoomLogSentChange_deinit :: proc(change: ^RoomLogSentChange) {
	RoomLogPendingCreate_deinit(&change.create)
	change^ = {}
}

// What the headless harness prints after the event that caused it (recordRoomLogNotes).
RoomLogNote :: struct {
	serverID: int,
	roomID:   int,
}

// Hooks for E4b: called after a room's verified log changed (replayed, advanced, or failed).
RoomLogChangedProc :: #type proc(state: ^State, serverID, roomID: int)

// ── Sending ──────────────────────────────────────────────────────

RoomLogRequestKind :: enum u8 {
	Append,
	Fetch,
}

RoomLogRequest :: struct {
	kind:         RoomLogRequestKind,
	roomID:       int,
	afterVersion: int,
	entry:        []u8, // Borrowed for the call
}

RoomLogSendBridge :: #type proc(transport: ^ClientServerTransport, request: RoomLogRequest) -> bool

// Tests swap it under roomLogSendBridgeTestMutex.
roomLogSendBridge: RoomLogSendBridge = ClientServerTransport_sendRoomLogRequest

ClientServerTransport_sendRoomLogRequest :: proc(
	transport: ^ClientServerTransport,
	request: RoomLogRequest,
) -> bool {
	switch request.kind {
	case .Append:
		return ClientServerTransport_appendRoomLog(transport, request.roomID, request.entry)
	case .Fetch:
		return ClientServerTransport_fetchRoomLog(transport, request.roomID, request.afterVersion)
	}
	return false
}

@(private = "file")
State_sendRoomLogRequest :: proc(state: ^State, serverID: int, request: RoomLogRequest) -> string {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 {
		return "No server transport selected"
	}
	if !State_isServerConnected(state, serverID) {
		return NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	sent := roomLogSendBridge(transport, request)
	sendError := sent ? "" : strings.clone(transport.lastError, context.temp_allocator)
	ClientNetworkWorker_unlock(state.networkWorker)
	if sent {
		return ""
	}
	if len(sendError) > 0 {
		return sendError
	}
	return "Failed to send the member list request"
}

// ── Lookup ───────────────────────────────────────────────────────

State_roomLogsIndex :: proc(state: State, serverID: int) -> int {
	for logs, index in state.roomLogs {
		if logs.serverID == serverID {
			return index
		}
	}
	return -1
}

State_roomLogs :: proc(state: ^State, serverID: int) -> ^ServerRoomLogs {
	if index := State_roomLogsIndex(state^, serverID); index >= 0 {
		return &state.roomLogs[index]
	}
	append(&state.roomLogs, ServerRoomLogs{serverID = serverID})
	return &state.roomLogs[len(state.roomLogs) - 1]
}

// The room's log state, or nil when this session has none. Borrowed from State.
State_findRoomLog :: proc(state: ^State, serverID, roomID: int) -> ^RoomLogRoom {
	index := State_roomLogsIndex(state^, serverID)
	if index < 0 {
		return nil
	}
	for &room in state.roomLogs[index].rooms {
		if room.roomID == roomID {
			return &room
		}
	}
	return nil
}

@(private = "file")
State_roomLogRoom :: proc(state: ^State, serverID, roomID: int) -> ^RoomLogRoom {
	if room := State_findRoomLog(state, serverID, roomID); room != nil {
		return room
	}
	logs := State_roomLogs(state, serverID)
	append(&logs.rooms, RoomLogRoom{roomID = roomID})
	return &logs.rooms[len(logs.rooms) - 1]
}

// Whether the client knows roomID as encrypted (its room list or, for admins, the list of
// every room).
State_roomIsEncrypted :: proc(state: ^State, serverID, roomID: int) -> bool {
	if room := State_knownRoom(state, serverID, roomID); room != nil {
		return room.encrypted
	}
	return false
}

// The verified log of an encrypted room for E4b: members and managers (with the keys the log
// names, which match the pins) at its current epoch (state.version). nil unless Verified.
State_roomLogVerified :: proc(
	state: ^State,
	serverID, roomID: int,
) -> ^common.RoomLogDeviceState {
	room := State_findRoomLog(state, serverID, roomID)
	if room == nil || room.status != .Verified {
		return nil
	}
	return &room.state
}

// Whether userID was a member of roomID in epoch, as the verified log shows (false unless
// Verified, and for an epoch the verified log has not reached).
State_roomLogWasMember :: proc(state: ^State, serverID, roomID, userID, epoch: int) -> bool {
	room := State_findRoomLog(state, serverID, roomID)
	if room == nil || room.status != .Verified || epoch <= 0 || epoch > room.state.version {
		return false
	}
	return roomLogMembershipsInclude(room.memberships[:], userID, epoch)
}

roomLogMembershipsInclude :: proc(memberships: []RoomLogMembership, userID, epoch: int) -> bool {
	for membership in memberships {
		if membership.userID == userID &&
		   membership.fromEpoch <= epoch &&
		   (membership.untilEpoch == 0 || epoch < membership.untilEpoch) {
			return true
		}
	}
	return false
}

// Whether a and b were members at the same time in some epoch (protocol 20: who may forward a
// chain to whom in a Full history room).
roomLogMembershipsOverlap :: proc(memberships: []RoomLogMembership, a, b: int) -> bool {
	for first in memberships {
		if first.userID != a {
			continue
		}
		for second in memberships {
			if second.userID != b {
				continue
			}
			firstEndsAfter := first.untilEpoch == 0 || second.fromEpoch < first.untilEpoch
			secondEndsAfter := second.untilEpoch == 0 || first.fromEpoch < second.untilEpoch
			if firstEndsAfter && secondEndsAfter {
				return true
			}
		}
	}
	return false
}

// After the first entry was applied to state: whom it names as managers.
@(private = "file")
roomLogNoteFounders :: proc(room: ^RoomLogRoom, state: common.RoomLogDeviceState) {
	clear(&room.founders)
	for userID in state.managers {
		append(&room.founders, userID)
	}
}

// After an entry was applied to state: opens or closes the stretches of the users it named.
@(private = "file")
roomLogNoteMemberships :: proc(
	memberships: ^[dynamic]RoomLogMembership,
	state: ^common.RoomLogState,
	line: RoomLogEventLine,
) {
	users := [2]int{line.actorUserID, line.targetUserID}
	for userID in users {
		if userID == 0 {
			continue
		}
		open := -1
		for membership, index in memberships {
			if membership.userID == userID && membership.untilEpoch == 0 {
				open = index
			}
		}
		isMember := userID in state.members
		if open < 0 && isMember {
			append(memberships, RoomLogMembership{userID = userID, fromEpoch = line.version})
		} else if open >= 0 && !isMember {
			memberships[open].untilEpoch = line.version
		}
	}
}

// The room's current epoch (its verified log version), 0 unless Verified.
State_roomLogEpoch :: proc(state: ^State, serverID, roomID: int) -> int {
	if verified := State_roomLogVerified(state, serverID, roomID); verified != nil {
		return verified.version
	}
	return 0
}

// The hash of the verified log's entry of version epoch, which every key envelope of that epoch
// names. False unless the log is Verified and has reached it.
State_roomLogHashAt :: proc(
	state: ^State,
	serverID, roomID, epoch: int,
) -> (
	hash: common.RoomLogHash,
	ok: bool,
) {
	room := State_findRoomLog(state, serverID, roomID)
	if room == nil || room.status != .Verified || epoch < 1 || epoch > len(room.entryHashes) {
		return {}, false
	}
	return room.entryHashes[epoch - 1], true
}

// A key envelope of epoch, signed by a device that may sign, names another entry than the one that
// the server showed this client: its members do not have the same log (D35).
State_roomLogDiffers :: proc(state: ^State, serverID, roomID, epoch: int) {
	room := State_findRoomLog(state, serverID, roomID)
	if room != nil && room.status == .Verified {
		State_roomLogFail(state, serverID, room, .Fork, epoch)
	}
}

// Why this device cannot write in roomID as far as its verified log goes (static), or "". The
// server writes the devices of every member into the log by itself, so there is nothing to do here.
State_roomLogOwnDeviceNote :: proc(state: ^State, serverID, roomID: int) -> string {
	verified := State_roomLogVerified(state, serverID, roomID)
	deviceKey, ok := Config_deviceKey(state.config)
	selfUserID := State_selfUserID(state, serverID)
	if verified == nil ||
	   !ok ||
	   common.RoomLogDeviceState_mayWriteAt(verified, selfUserID, deviceKey, verified.version) {
		return ""
	}
	if len(verified.devices[selfUserID]) >= common.DEVICES_EVER_MAX {
		return ROOM_LOG_DEVICES_USED_UP_TEXT
	}
	return ROOM_LOG_DEVICE_NOT_LISTED_TEXT
}

// ── Removed devices that the log does not show (D34) ─────────────

// How many removed devices of the room's members this profile knows of. A chain or a voice key made
// before another one was learned is not used any more: the removed device has it. Who the members
// are changes only with the version.
State_roomLogKnownRemovals :: proc(state: ^State, serverID, roomID: int) -> (count: int) {
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil {
		return 0
	}
	for userID in verified.members {
		known, ok := State_accountDevices(state, serverID, userID).?
		if !ok {
			continue
		}
		for device in known.devices {
			if device.removedAt != 0 {
				count += 1
			}
		}
	}
	return count
}

// The account whose removed device keeps this client from writing in roomID or giving out keys
// there, or 0.
State_roomLogWaitsForRemoval :: proc(state: ^State, serverID, roomID: int) -> (userID: int) {
	room := State_findRoomLog(state, serverID, roomID)
	if room == nil || room.status != .Verified {
		return 0
	}
	for removal in room.removals {
		if removal.heardAtVersion != room.state.version {
			return removal.userID
		}
	}
	return 0
}

// What the room says when messages have waited for that for a while (temp), or "".
State_roomLogRemovalNote :: proc(state: ^State, serverID, roomID: int) -> string {
	userID := State_roomLogWaitsForRemoval(state, serverID, roomID)
	room := State_findRoomLog(state, serverID, roomID)
	if userID == 0 || !room.waitNoteIsDue {
		return ""
	}
	if userID == State_selfUserID(state, serverID) {
		return ROOM_LOG_OWN_REMOVAL_WAIT_TEXT
	}
	return fmt.tprintf(
		ROOM_LOG_REMOVAL_WAIT_FORMAT,
		common.nameInText(State_roomLogUserName(state, serverID, userID)),
	)
}

// Looks at the removals again after the log (logMoved) or the pins changed.
@(private = "file")
State_roomLogSettleRemovals :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomLogRoom,
	logMoved: bool,
) {
	awaited := make([dynamic]RoomLogAwaitedRemoval)
	for userID in room.state.identities {
		known, ok := State_accountDevices(state, serverID, userID).?
		if !ok {
			continue
		}
		for &device, index in known.devices {
			if device.removedAt == 0 ||
			   !common.RoomLogDeviceState_awaitsRemoval(
					   &room.state,
					   userID,
					   known.devices[index:index + 1],
				   ) {
				continue
			}
			removal := RoomLogAwaitedRemoval {
				userID         = userID,
				deviceKey      = device.deviceKey,
				heardAtVersion = logMoved ? 0 : room.state.version,
			}
			for earlier in room.removals {
				if earlier.userID == userID && earlier.deviceKey == device.deviceKey {
					removal.heardAtVersion = earlier.heardAtVersion
				}
			}
			append(&awaited, removal)
		}
	}
	delete(room.removals)
	room.removals = awaited
	if State_roomLogWaitsForRemoval(state, serverID, room.roomID) == 0 {
		room.waitsSinceMS = 0
		room.waitNoteIsDue = false
	} else if room.waitsSinceMS == 0 {
		room.waitsSinceMS = max(State_e2eeNowMS(state), 1)
	}
}

// The sentence for a failed log, with the rule that failed.
roomLogFailureText :: proc(room: ^RoomLogRoom, allocator := context.temp_allocator) -> string {
	if room == nil || room.status != .Failed {
		return ""
	}
	return fmt.aprintf(
		"%s (%v at version %d).",
		ROOM_LOG_CHANGED_WARNING,
		room.failure,
		room.failedVersion,
		allocator = allocator,
	)
}

// ── Pins ─────────────────────────────────────────────────────────

@(private = "file")
RoomLogPinSource :: struct {
	state:     ^State,
	serverID:  int,
	ownUserID: int,
	ownKey:    common.IdentityPublicKeyBytes,
	hasOwnKey: bool,
	// The device lists that came with the entries, by hash. Borrowed, in the temporary allocator.
	lists:     map[common.DeviceListHash][]u8,
}

// This profile's own key for itself, the key store's pin for everyone else.
@(private = "file")
roomLogLookupPin :: proc(
	userData: rawptr,
	userID: int,
) -> (
	identityKey: common.IdentityPublicKeyBytes,
	pinned: bool,
) {
	source := (^RoomLogPinSource)(userData)
	if source.hasOwnKey && userID == source.ownUserID {
		return source.ownKey, true
	}
	index := State_e2eeServerIndex(source.state^, source.serverID)
	if index < 0 {
		return {}, false
	}
	if pin, ok := KeyStore_pin(&source.state.e2ee[index].store, userID); ok {
		return pin.known.accountKey, true
	}
	return {}, false
}

// A list that an entry names: one that came with the entries, or one of the pins'. The log checks
// what it gets.
@(private = "file")
roomLogLookupList :: proc(
	userData: rawptr,
	hash: common.DeviceListHash,
) -> (
	data: []u8,
	found: bool,
) {
	source := (^RoomLogPinSource)(userData)
	if data, found = source.lists[hash]; found {
		return data, true
	}
	index := State_e2eeServerIndex(source.state^, source.serverID)
	if index < 0 {
		return nil, false
	}
	for pin in source.state.e2ee[index].store.pins {
		for list in pin.known.lists {
			if list.hash == hash {
				return list.data, true
			}
		}
	}
	return nil, false
}

// lists are those that came with the entries to verify (borrowed).
@(private = "file")
State_roomLogPinSource :: proc(
	state: ^State,
	serverID: int,
	lists: [][]u8 = nil,
) -> RoomLogPinSource {
	source := RoomLogPinSource {
		state     = state,
		serverID  = serverID,
		ownUserID = State_selfUserID(state, serverID),
	}
	source.ownKey, source.hasOwnKey = common.identityPublicKeyFromHex(state.config.public_key)
	source.lists = make(map[common.DeviceListHash][]u8, context.temp_allocator)
	for list in lists {
		source.lists[common.hashDeviceList(list)] = list
	}
	return source
}

// The context to verify serverID's logs with, or ok false while the server has no pinned key.
@(private = "file")
State_roomLogContext :: proc(
	state: ^State,
	serverID: int,
	source: ^RoomLogPinSource,
) -> (
	ctx: common.RoomLogDeviceContext,
	ok: bool,
) {
	e2ee, storeOK := State_e2eeEnsureStore(state, serverID)
	if !storeOK || e2ee == nil {
		return {}, false
	}
	return common.RoomLogDeviceContext {
			base = {
				serverIdentityPublicKey = e2ee.store.serverPublicKey,
				lookupPin = roomLogLookupPin,
				pinUserData = source,
			},
			lookupList = roomLogLookupList,
			listUserData = source,
		},
		true
}

// ── Receiving ────────────────────────────────────────────────────

// Asks for the part of roomID's log this session lacks: the whole log the first time, else
// what follows the verified version. A Failed room is never fetched again.
State_requestRoomLog :: proc(
	state: ^State,
	serverID, roomID: int,
	evenPaused := false,
) -> string {
	room := State_roomLogRoom(state, serverID, roomID)
	if room.status == .Failed || room.fetching {
		return ""
	}
	if !evenPaused && E2EERetry_paused(room.fetchRetry, State_e2eeNowMS(state)) {
		return ""
	}
	room.fetchRetry.dueMS = 0
	afterVersion := 0
	if room.status == .Verified {
		afterVersion = room.state.version
	} else {
		RoomLogRoom_clearCollecting(room)
		room.status = .Loading
	}
	errorMessage := State_sendRoomLogRequest(
		state,
		serverID,
		{kind = .Fetch, roomID = roomID, afterVersion = afterVersion},
	)
	if len(errorMessage) == 0 {
		room.fetching = true
		return ""
	}
	E2EERetry_failed(&room.fetchRetry, State_e2eeNowMS(state), rand.float64())
	if room.status == .Loading {
		room.status = .Unknown
	}
	return errorMessage
}

// A room list or the admin's list of every room arrived: fetch the logs of encrypted rooms
// this session has not verified up to the server's version.
State_roomLogsRoomsListed :: proc(state: ^State, serverID: int) {
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	cache := &state.server_room_caches[index]
	State_roomLogsCheckServerKey(state, serverID)
	check :: proc(state: ^State, serverID: int, room: common.RoomSummary) {
		if !room.encrypted {
			return
		}
		log := State_roomLogRoom(state, serverID, room.id)
		log.serverHead = max(log.serverHead, room.logVersion)
		switch log.status {
		case .Failed, .Loading:
		case .Unknown:
			State_requestRoomLog(state, serverID, room.id)
		case .Verified:
			// A list can be older than entries that arrived since (the cached room list after
			// a live entry), so a lower version is no evidence; a log that really ends before
			// the verified head is refused when it is replayed (Rollback).
			if room.logVersion > log.state.version {
				State_requestRoomLog(state, serverID, room.id)
			}
		}
	}
	// Copies: a check can append to the room list caches' neighbours, never to these arrays.
	for room in cache.rooms {
		check(state, serverID, room)
	}
	for entry in cache.adminRooms {
		check(state, serverID, entry.room)
	}
}

// Another device of this account has checked roomID's log up to version (#86,
// own_messages_receive.odin). If the server has said nothing of that here, it is asked.
State_roomLogHeardOf :: proc(state: ^State, serverID, roomID, version: int) {
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 || !State_isServerConnected(state, serverID) {
		return // the next sign-in brings the room list
	}
	for room in state.server_room_caches[index].rooms {
		if room.id == roomID && room.encrypted {
			log := State_roomLogRoom(state, serverID, roomID)
			if log.status == .Unknown ||
			   (log.status == .Verified && log.state.version < version) {
				State_requestRoomLog(state, serverID, roomID)
			}
			return
		}
	}
}

// A new server pin (Trust the new key) starts every log of that server over.
@(private = "file")
State_roomLogsCheckServerKey :: proc(state: ^State, serverID: int) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	if !ok || e2ee == nil {
		return
	}
	logs := State_roomLogs(state, serverID)
	if logs.serverPublicKey == e2ee.store.serverPublicKey {
		return
	}
	if logs.serverPublicKey == {} {
		logs.serverPublicKey = e2ee.store.serverPublicKey
		return
	}
	for &room in logs.rooms {
		RoomLogRoom_deinit(&room)
	}
	clear(&logs.rooms)
	logs.serverPublicKey = e2ee.store.serverPublicKey
}

// Requests in flight died with the session.
State_roomLogsConnectionReset :: proc(state: ^State, serverID: int) {
	index := State_roomLogsIndex(state^, serverID)
	if index < 0 {
		return
	}
	for &room in state.roomLogs[index].rooms {
		RoomLogRoom_endFetch(&room)
		room.fetchRetry = {}
	}
}

@(private = "file")
RoomLogRoom_endFetch :: proc(room: ^RoomLogRoom) {
	room.fetching = false
	if room.status == .Loading {
		RoomLogRoom_clearCollecting(room)
		room.status = .Unknown
	}
}

// A protocol error may answer a fetch ("Not a room member"), so fetches in flight end, and are
// sent again after a pause while something waits for them (#285).
State_roomLogsProtocolError :: proc(state: ^State, serverID: int) {
	index := State_roomLogsIndex(state^, serverID)
	if index < 0 {
		return
	}
	for &room in state.roomLogs[index].rooms {
		if room.fetching {
			E2EERetry_failed(&room.fetchRetry, State_e2eeNowMS(state), rand.float64())
		}
		RoomLogRoom_endFetch(&room)
	}
}

// Fetches again the logs whose fetch failed, once the pause passed and while something waits
// for them (#285). The frame loop and the harness call it (State_e2eeTick). Whether a room has
// something else to say now.
State_roomLogsTick :: proc(state: ^State) -> (changed: bool) {
	nowMS := State_e2eeNowMS(state)
	due := make([dynamic][2]int, context.temp_allocator)
	State_roomLogSendAgain(state)
	for &logs in state.roomLogs {
		if !State_isServerConnected(state, logs.serverID) {
			continue
		}
		for &room in logs.rooms {
			if room.waitsSinceMS != 0 &&
			   !room.waitNoteIsDue &&
			   nowMS - room.waitsSinceMS >= ROOM_LOG_REMOVAL_NOTE_MS {
				room.waitNoteIsDue = true
				changed = true
			}
			if room.fetchRetry.dueMS == 0 || E2EERetry_paused(room.fetchRetry, nowMS) {
				continue
			}
			room.fetchRetry.dueMS = 0
			if State_roomLogIsWaitedFor(state, logs.serverID, room) {
				append(&due, [2]int{logs.serverID, room.roomID})
			} else {
				// Whoever needs it later asks for it.
				room.fetchRetry = {}
			}
		}
	}
	for item in due {
		State_requestRoomLog(state, item[0], item[1])
	}
	changed |= State_roomLostTick(state)
	return changed
}

// Whether something cannot go on without a (newer) log of room: the open room, messages or keys
// of its chains, a member change that waits, its voice, or the message sync.
@(private = "file")
State_roomLogIsWaitedFor :: proc(state: ^State, serverID: int, room: RoomLogRoom) -> bool {
	if state.selected_server_id == serverID && state.selected_channel_id == room.roomID {
		return true
	}
	if chains := State_findRoomChains(state, serverID, room.roomID);
	   chains != nil &&
	   (len(chains.queued) > 0 ||
			   len(chains.pendingEnvelopes) > 0 ||
			   len(chains.pendingAnswers) > 0) {
		return true
	}
	if State_messageSyncWaitsForLog(state, serverID, room.roomID) {
		return true
	}
	for pending in state.roomLogPendingActions {
		if pending.serverID == serverID && pending.roomID == room.roomID {
			return true
		}
	}
	voice := &state.voice.e2ee
	return voice.active && voice.serverID == serverID && voice.roomID == room.roomID
}

// ServerRoomLog: takes the entries and the lists they name (event.logEntries, event.logLists) when
// it collects a whole log, and clears the event's arrays.
State_receiveRoomLog :: proc(state: ^State, event: ^ClientTransportRuntimeEvent) {
	if State_selectedTransportIndexForServerID(state^, event.serverID) < 0 {
		return
	}
	serverID, roomID := event.serverID, event.roomID
	State_roomLogsCheckServerKey(state, serverID)
	room := State_roomLogRoom(state, serverID, roomID)
	// ServerRoomLog arrives in order on one channel, so its head is the server's head now, even
	// when it is lower than before (#196: an admin truncated a damaged log).
	room.serverHead = event.logHeadVersion
	State_roomLogNote(state, serverID, roomID)
	State_roomLogChangesStored(state, serverID, event.logEntries[:])
	switch room.status {
	case .Failed:
		return
	case .Unknown:
		// A live entry before this session fetched anything: fetch the whole log instead.
		E2EERetry_sooner(&room.fetchRetry, State_e2eeNowMS(state), rand.float64())
		State_requestRoomLog(state, serverID, roomID)
		return
	case .Loading:
		if !room.fetching || event.logAfterVersion != len(room.collecting) {
			return // A live entry while the whole log is on its way, which will include it
		}
		for entry in event.logEntries {
			append(&room.collecting, entry)
		}
		clear(&event.logEntries)
		append(&room.collectingLists, ..event.logLists[:])
		clear(&event.logLists)
		// #196: a head below what this fetch collected (the log was truncated while it was on
		// its way) ends the log there; the replay checks it against the stored head.
		shrunk := event.logHeadVersion < len(room.collecting)
		if shrunk {
			for entry in room.collecting[event.logHeadVersion:] {
				delete(entry)
			}
			resize(&room.collecting, event.logHeadVersion)
		}
		if event.hasOlder && !shrunk {
			room.fetching = false
			State_requestRoomLogPage(state, serverID, room)
			return
		}
		room.fetching = false
		State_roomLogReplayCollected(state, serverID, room)
	case .Verified:
		if event.logHeadVersion < room.state.version {
			// #196: the server's head went back past the version this client verified (an
			// admin truncated the room's log). Like a log that ends before the stored head.
			State_roomLogFail(state, serverID, room, .Rollback, event.logHeadVersion)
			State_roomChainsPump(state, serverID, roomID)
			return
		}
		if event.logAfterVersion <= room.state.version {
			room.fetching = false
		}
		State_roomLogApplyEntries(state, serverID, room, event.logEntries[:], event.logLists[:])
	}
	room = State_findRoomLog(state, serverID, roomID)
	if room != nil && room.status == .Verified && room.state.version < room.serverHead {
		State_requestRoomLog(state, serverID, roomID)
	}
	State_voiceE2EELogAnswered(state, serverID, roomID)
	State_roomChainsPump(state, serverID, roomID)
}

// The next page of a whole-log fetch.
@(private = "file")
State_requestRoomLogPage :: proc(state: ^State, serverID: int, room: ^RoomLogRoom) {
	errorMessage := State_sendRoomLogRequest(
		state,
		serverID,
		{kind = .Fetch, roomID = room.roomID, afterVersion = len(room.collecting)},
	)
	if len(errorMessage) == 0 {
		room.fetching = true
		return
	}
	E2EERetry_failed(&room.fetchRetry, State_e2eeNowMS(state), rand.float64())
	RoomLogRoom_clearCollecting(room)
	room.status = .Unknown
}

// Applies one verified entry to the room (already validated): notes its event line.
@(private = "file")
roomLogEventFor :: proc(
	before: ^common.RoomLogState,
	data: []u8,
) -> (
	line: RoomLogEventLine,
	ok: bool,
) {
	entry, managerCount, err := roomLogDecodeEntry(data)
	if err != .None {
		return {}, false
	}
	return RoomLogEventLine {
			version = entry.version,
			action = entry.action,
			actorUserID = entry.actorUserID,
			actorDeviceKey = entry.actorDeviceKey,
			targetUserID = entry.targetUserID,
			actorWasManager = entry.actorUserID in before.managers,
			access = entry.settings.access,
			managerCount = managerCount,
			createdAt = entry.createdAt,
		},
		true
}

// Decodes an entry of either format, without its managers. One of format 1 is by the account key.
@(private = "file")
roomLogDecodeEntry :: proc(
	data: []u8,
) -> (
	entry: common.RoomLogDeviceEntry,
	managerCount: int,
	err: common.RoomLogError,
) {
	managers := make([]common.RoomLogManager, common.ROOM_LOG_MANAGERS_MAX)
	defer delete(managers)
	if len(data) > 0 && data[0] == common.ROOM_LOG_ENTRY_FORMAT {
		entry.base = common.decodeRoomLogEntry(data, managers) or_return
		entry.actorDeviceKey = common.DevicePublicKeyBytes(entry.actorIdentityKey)
	} else {
		lists: [common.ROOM_LOG_MANAGERS_MAX]common.DeviceListHash
		entry = common.decodeRoomLogDeviceEntry(data, managers, lists[:]) or_return
	}
	managerCount = len(entry.settings.managers)
	entry.settings.managers = nil
	entry.managerLists = nil
	return entry, managerCount, .None
}

// Replays a whole log (room.collecting) against the pins and the stored head.
@(private = "file")
State_roomLogReplayCollected :: proc(state: ^State, serverID: int, room: ^RoomLogRoom) {
	source := State_roomLogPinSource(state, serverID, room.collectingLists[:])
	ctx, ctxOK := State_roomLogContext(state, serverID, &source)
	if !ctxOK {
		RoomLogRoom_clearCollecting(room)
		room.fetchRetry = {}
		room.status = .Unknown
		return
	}
	e2eeIndex := State_e2eeServerIndex(state^, serverID)
	known := KeyStore_roomHead(state.e2ee[e2eeIndex].store, room.roomID)
	replayed := common.RoomLogDeviceState_init(room.roomID)
	hashes := make([dynamic]common.RoomLogHash, 0, len(room.collecting))
	deviceVersion := 0
	events := make([dynamic]RoomLogEventLine, 0, len(room.collecting))
	memberships := make([dynamic]RoomLogMembership, 0, len(room.collecting))
	failure := common.RoomLogError.None
	failedVersion := 0
	for data, index in room.collecting {
		line, lineOK := roomLogEventFor(&replayed, data)
		if _, err := common.RoomLogDeviceState_apply(&replayed, data, ctx);
		   err != .None || !lineOK {
			failure = err != .None ? err : .Truncated
			failedVersion = index + 1
			break
		}
		append(&hashes, replayed.headHash)
		if deviceVersion == 0 && replayed.hasDeviceEntries {
			deviceVersion = replayed.version
		}
		append(&events, line)
		if line.action == .Create {
			roomLogNoteFounders(room, replayed)
		}
		roomLogNoteMemberships(&memberships, &replayed, line)
		if known.version > 0 &&
		   replayed.version == known.version &&
		   replayed.headHash != known.hash {
			failure = .Fork
			failedVersion = replayed.version
			break
		}
	}
	if failure == .None && known.version > replayed.version {
		failure = .Rollback
		failedVersion = replayed.version
	}
	if failure != .None {
		RoomLogRoom_clearCollecting(room)
		common.RoomLogDeviceState_deinit(&replayed)
		delete(hashes)
		delete(events)
		delete(memberships)
		if failure == .UnknownList {
			State_roomLogListMissing(state, room)
			room.status = .Unknown
			return
		}
		State_roomLogFail(state, serverID, room, failure, failedVersion)
		return
	}
	room.fetchRetry = {}
	common.RoomLogDeviceState_deinit(&room.state)
	delete(room.entryHashes)
	delete(room.events)
	delete(room.memberships)
	room.state = replayed
	room.entryHashes = hashes
	room.deviceVersion = deviceVersion
	room.events = events
	room.memberships = memberships
	room.status = .Verified
	room.failure = .None
	roomID := room.roomID
	lists := room.collectingLists
	room.collectingLists = nil
	defer {
		common.deviceListsDelete(&lists)
		delete(lists)
	}
	RoomLogRoom_clearCollecting(room)
	State_roomLogAdvanced(state, serverID, roomID, lists[:])
}

// An entry names a list that did not come with it and that nobody here knows, so nothing can be
// said of it yet: the log is asked for again after a pause.
@(private = "file")
State_roomLogListMissing :: proc(state: ^State, room: ^RoomLogRoom) {
	fmt.printfln(
		"[RoomLog] Room %d: a device list that its member list names is missing",
		room.roomID,
	)
	E2EERetry_failed(&room.fetchRetry, State_e2eeNowMS(state), rand.float64())
}

// The verified log moved on, and lists came with it: the pins learn those, then everything that
// follows from the log, and what follows from the pins.
@(private = "file")
State_roomLogAdvanced :: proc(state: ^State, serverID, roomID: int, lists: [][]u8) {
	learned := State_roomLogLearnLists(state, serverID, lists)
	State_roomLogVerifiedChanged(state, serverID, roomID)
	if learned {
		State_directKeysChanged(state, serverID)
	}
}

// Tells the pins, on every server, what the lists of a verified log say. The keys of whom that is
// news about are asked for again: a new device's are missing, and a removal makes old ones useless.
@(private = "file")
State_roomLogLearnLists :: proc(state: ^State, serverID: int, lists: [][]u8) -> (learned: bool) {
	e2ee, ok := State_e2eeEnsureStore(state, serverID)
	ownKey, keyOK := common.identityPublicKeyFromHex(state.config.public_key)
	if !ok || !keyOK {
		return false
	}
	changed := false
	accounts := make([dynamic]common.IdentityPublicKeyBytes, context.temp_allocator)
	for index in 0 ..< len(lists) {
		accountKey, hasAccount := e2eeAnswerAccount(nil, lists[index:index + 1])
		if !hasAccount {
			continue
		}
		isNew := false
		if accountKey == ownKey {
			isNew = State_ownListsLearn(state, serverID, lists[index:index + 1])
		} else if pin := KeyStore_pinOfAccount(&e2ee.store, accountKey); pin != nil {
			answer := KeyPin_takeKeys(
				pin,
				e2ee.store.serverPublicKey,
				nil,
				lists[index:index + 1],
				false,
			)
			isNew = answer.learned
			changed ||= answer.changed
		}
		if isNew && !slice.contains(accounts[:], accountKey) {
			append(&accounts, accountKey)
		}
	}
	if changed || len(accounts) > 0 {
		State_e2eeSaveStore(state, e2ee)
	}
	for accountKey in accounts {
		State_e2eeShareLists(state, accountKey)
		if accountKey == ownKey {
			State_e2eeAskAgain(state, serverID, State_selfUserID(state, serverID))
			State_e2eeOwnListsChanged(state, serverID)
		} else if pin := KeyStore_pinOfAccount(&e2ee.store, accountKey); pin != nil {
			State_e2eeAskAgain(state, serverID, pin.userID)
		}
	}
	return len(accounts) > 0
}

// Applies entries that arrived for a verified room, in order.
@(private = "file")
State_roomLogApplyEntries :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomLogRoom,
	entries: [][]u8,
	lists: [][]u8,
) {
	source := State_roomLogPinSource(state, serverID, lists)
	ctx, ctxOK := State_roomLogContext(state, serverID, &source)
	if !ctxOK {
		return
	}
	changed, isMissing := false, false
	roomID := room.roomID
	selfUserID := State_selfUserID(state, serverID)
	// Adds this account signed, (newcomer, epoch): Full history rooms forward older chains.
	signedAdds := make([dynamic][2]int, 0, 1)
	defer delete(signedAdds)
	for data in entries {
		decoded, _, decodeErr := roomLogDecodeEntry(data)
		if decodeErr != .None {
			State_roomLogFail(state, serverID, room, decodeErr, room.state.version + 1)
			return
		}
		if decoded.version < room.state.version {
			continue // Bound by the hash chain the verified head ends
		}
		if decoded.version == room.state.version {
			if common.hashRoomLogEntry(data) != room.state.headHash {
				State_roomLogFail(state, serverID, room, .Fork, decoded.version)
				return
			}
			continue
		}
		if decoded.version > room.state.version + 1 {
			break // A gap: the fetch after the verified version fills it
		}
		line, _ := roomLogEventFor(&room.state, data)
		_, err := common.RoomLogDeviceState_apply(&room.state, data, ctx)
		if err == .UnknownList {
			isMissing = true
			break
		}
		if err != .None {
			State_roomLogFail(state, serverID, room, err, decoded.version)
			return
		}
		append(&room.entryHashes, room.state.headHash)
		if room.deviceVersion == 0 && room.state.hasDeviceEntries {
			room.deviceVersion = room.state.version
		}
		append(&room.events, line)
		if line.action == .Create {
			roomLogNoteFounders(room, room.state)
		}
		roomLogNoteMemberships(&room.memberships, &room.state, line)
		changed = true
		if line.action == .Add && line.actorUserID == selfUserID && selfUserID > 0 {
			append(&signedAdds, [2]int{line.targetUserID, line.version})
		}
	}
	if isMissing {
		State_roomLogListMissing(state, room)
	} else if !room.fetching {
		room.fetchRetry = {}
	}
	if changed {
		State_roomLogAdvanced(state, serverID, roomID, lists)
	}
	for add in signedAdds {
		State_roomChainsForwardHistory(state, serverID, roomID, add[0], add[1])
	}
}

// After a verified change: store the head, fetch unpinned keys, run what waited, tell E4b.
@(private = "file")
State_roomLogVerifiedChanged :: proc(state: ^State, serverID, roomID: int) {
	room := State_findRoomLog(state, serverID, roomID)
	if room == nil || room.status != .Verified {
		return
	}
	State_roomLogSettleRemovals(state, serverID, room, true)
	if e2ee, ok := State_e2eeEnsureStore(state, serverID); ok && e2ee != nil {
		if KeyStore_setRoomHead(&e2ee.store, roomID, common.RoomLogState_head(room.state)) {
			State_e2eeSaveStore(state, e2ee)
		}
	}
	// Pin the users the log named on first use (E1 fetches and pins their bundles).
	selfUserID := State_selfUserID(state, serverID)
	unpinned := make([dynamic]int, 0, len(room.state.identities))
	defer delete(unpinned)
	for userID in room.state.identities {
		if userID == selfUserID {
			continue
		}
		if !State_e2eePeerKeyInfo(state, serverID, userID).hasPin {
			append(&unpinned, userID)
		}
	}
	if len(unpinned) > 0 {
		slice.sort(unpinned[:])
		State_e2eeRequestUserKeys(state, serverID, unpinned[:])
	}
	State_roomMembersChanged(state, serverID, roomID)
	State_roomLogRunPendingActions(state, serverID)
	State_roomLogNote(state, serverID, roomID)
	// Sender chains: what waited for this epoch opens, sends start a chain in it.
	State_roomChainsLogChanged(state, serverID, roomID)
	if state.roomLogChanged != nil {
		state.roomLogChanged(state, serverID, roomID)
	}
}

@(private = "file")
State_roomLogFail :: proc(
	state: ^State,
	serverID: int,
	room: ^RoomLogRoom,
	failure: common.RoomLogError,
	failedVersion: int,
) {
	roomID := room.roomID
	common.RoomLogDeviceState_deinit(&room.state)
	clear(&room.entryHashes)
	clear(&room.removals)
	room.waitsSinceMS = 0
	RoomLogRoom_clearCollecting(room)
	room.status = .Failed
	room.failure = failure
	room.failedVersion = failedVersion
	room.fetching = false
	State_setChatStatus(state, ROOM_LOG_CHANGED_WARNING)
	State_roomLogNote(state, serverID, roomID)
	State_roomMembersChanged(state, serverID, roomID)
	State_roomChainsLogChanged(state, serverID, roomID)
	if state.roomLogChanged != nil {
		state.roomLogChanged(state, serverID, roomID)
	}
}

// Keys arrived or a pin changed: every identity a verified log accepted must still be the pin.
State_roomLogsPinsChanged :: proc(state: ^State, serverID: int) {
	index := State_roomLogsIndex(state^, serverID)
	if index < 0 {
		State_roomLogRunPendingCreates(state, serverID)
		return
	}
	source := State_roomLogPinSource(state, serverID)
	for roomIndex := 0; roomIndex < len(state.roomLogs[index].rooms); roomIndex += 1 {
		room := &state.roomLogs[index].rooms[roomIndex]
		if room.status != .Verified {
			continue
		}
		for userID, key in room.state.identities {
			pin, pinned := roomLogLookupPin(&source, userID)
			if pinned && pin != key {
				State_roomLogFail(state, serverID, room, .PinMismatch, room.state.version)
				break
			}
		}
		if room.status == .Verified {
			State_roomLogSettleRemovals(state, serverID, room, false)
		}
	}
	State_roomLogSendAgain(state)
	State_roomLogRunPendingActions(state, serverID)
	State_roomLogRunPendingCreates(state, serverID)
}

@(private = "file")
State_roomLogNote :: proc(state: ^State, serverID, roomID: int) {
	if !state.recordRoomLogNotes {
		return
	}
	for note in state.roomLogNotes {
		if note.serverID == serverID && note.roomID == roomID {
			return
		}
	}
	append(&state.roomLogNotes, RoomLogNote{serverID = serverID, roomID = roomID})
}

// ── Signing ──────────────────────────────────────────────────────

// Builds, checks, signs and sends one entry on roomID's verified head (Create: on an empty
// log). checkRights false skips the local check of the log's rules, so the server's refusal
// shows (the harness). Returns "" when it went out, else why not. sent describes the change and
// waits for the answer from then on (State.roomLogSentChanges, which takes over sent.create).
@(private = "file")
State_roomLogSignAndSend :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: ^common.RoomLogDeviceEntry,
	checkRights: bool,
	sent: RoomLogSentChange,
) -> string {
	buffer: [common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	n, errorMessage := State_roomLogBuildEntry(
		state,
		serverID,
		roomID,
		entry,
		true,
		checkRights,
		buffer[:],
	)
	if len(errorMessage) > 0 {
		return errorMessage
	}
	errorMessage = State_sendRoomLogRequest(
		state,
		serverID,
		{kind = .Append, roomID = roomID, entry = buffer[:n]},
	)
	if len(errorMessage) == 0 {
		sent := sent
		sent.entryHash = common.hashRoomLogEntry(buffer[:n])
		append(&state.roomLogSentChanges, sent)
	}
	return errorMessage
}

// Fills entry's head fields and device lists, signs it with this device's key (or, unsigned, leaves
// actor, keys and signature zero), encodes it into buffer and, with checkRights, checks it against
// the verified log. entry.managerLists is in the temporary allocator afterwards.
@(private = "file")
State_roomLogBuildEntry :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: ^common.RoomLogDeviceEntry,
	sign: bool,
	checkRights: bool,
	buffer: []u8,
) -> (
	n: int,
	errorMessage: string,
) {
	selfUserID := State_selfUserID(state, serverID)
	if selfUserID <= 0 {
		return 0, NOT_CONNECTED_MESSAGE
	}
	source := State_roomLogPinSource(state, serverID)
	ctx, ctxOK := State_roomLogContext(state, serverID, &source)
	if !ctxOK {
		return 0, NOT_CONNECTED_MESSAGE
	}
	base: ^common.RoomLogDeviceState
	empty: common.RoomLogDeviceState
	if entry.action == .Create {
		empty = common.RoomLogDeviceState_init(roomID)
		base = &empty
	} else {
		room := State_findRoomLog(state, serverID, roomID)
		if room == nil || room.status != .Verified {
			if room != nil && room.status == .Failed {
				return 0, ROOM_LOG_CHANGED_WARNING
			}
			State_requestRoomLog(state, serverID, roomID)
			return 0, "The member list is still loading; try again in a moment."
		}
		base = &room.state
	}
	defer common.RoomLogDeviceState_deinit(&empty)
	entry.roomID = roomID
	entry.version = base.version + 1
	entry.prevHash = base.headHash
	entry.createdAt = u64(max(time.time_to_unix(time.now()), 0))
	State_roomLogNameLists(state, serverID, entry)
	if sign {
		signingKey, signingError := State_messageSigningKey(state, serverID)
		defer MessageSigningKey_wipe(&signingKey)
		if len(signingError) > 0 {
			return 0, signingError
		}
		entry.actorUserID = selfUserID
		entry.actorIdentityKey = signingKey.accountKey
		entry.actorLists = signingKey.lists
		if err := common.signRoomLogDeviceEntry(
			entry,
			ctx.serverIdentityPublicKey,
			signingKey.privateKey,
		); err != .None {
			return 0, fmt.tprintf("The member list entry could not be signed (%v).", err)
		}
	} else {
		entry.actorUserID = 0
		entry.actorIdentityKey = {}
		entry.actorDeviceKey = {}
		entry.actorLists = {}
		entry.signature = {}
	}
	encoded, encodeErr := common.encodeRoomLogDeviceEntry(entry^, buffer)
	if encodeErr != .None {
		return 0, fmt.tprintf("The member list entry could not be encoded (%v).", encodeErr)
	}
	if checkRights {
		if _, err := common.RoomLogDeviceState_validate(base, buffer[:encoded], ctx);
		   err != .None {
			return 0, State_roomLogRefusalText(state, serverID, roomID, entry.base, err)
		}
	}
	return encoded, ""
}

// Names the device lists of those whom entry lets in, as far as this profile knows any.
@(private = "file")
State_roomLogNameLists :: proc(
	state: ^State,
	serverID: int,
	entry: ^common.RoomLogDeviceEntry,
) {
	listOf :: proc(
		state: ^State,
		serverID, userID: int,
		isCreate: bool,
	) -> common.DeviceListHash {
		known, ok := State_accountDevices(state, serverID, userID).?
		if !ok {
			return {}
		}
		creator: common.DevicePublicKeyBytes
		if isCreate && userID == State_selfUserID(state, serverID) {
			creator, _ = Config_deviceKey(state.config)
		}
		return common.KnownDeviceLists_logList(&known, creator)
	}
	#partial switch entry.action {
	case .Create, .Add, .AddManager:
		entry.targetList = listOf(state, serverID, entry.targetUserID, entry.action == .Create)
	}
	if entry.action != .Create {
		return
	}
	lists := make([]common.DeviceListHash, len(entry.settings.managers), context.temp_allocator)
	for manager, index in entry.settings.managers {
		lists[index] = listOf(state, serverID, manager.userID, true)
	}
	entry.managerLists = lists
}

// An entry for the harness's room-log-entry: action on targetUserID (this account for Leave),
// built on the verified head, signed or not, never sent or checked. entry is hex (owned).
State_roomLogEncodeEntry :: proc(
	state: ^State,
	serverID, roomID: int,
	action: common.RoomLogAction,
	targetUserID: int,
	sign: bool,
) -> (
	entryHex: string,
	version: int,
	errorMessage: string,
) {
	entry := common.RoomLogDeviceEntry {
		base = {action = action, targetUserID = targetUserID},
	}
	key, ok := State_roomLogIdentityFor(state, serverID, targetUserID)
	if !ok {
		if verified := State_roomLogVerified(state, serverID, roomID); verified != nil {
			key, ok = verified.identities[targetUserID]
		}
	}
	if !ok {
		return "", 0, "No pinned key for that account; fetch it first (user-keys)."
	}
	entry.targetIdentityKey = key
	buffer: [common.ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	n, buildError := State_roomLogBuildEntry(
		state,
		serverID,
		roomID,
		&entry,
		sign,
		false,
		buffer[:],
	)
	if len(buildError) > 0 {
		return "", 0, buildError
	}
	return common.encodeBytesToHex(buffer[:n]), entry.version, ""
}

// The sentence for a change the verified log refuses.
@(private = "file")
State_roomLogRefusalText :: proc(
	state: ^State,
	serverID, roomID: int,
	entry: common.RoomLogEntry,
	err: common.RoomLogError,
) -> string {
	target := common.nameInText(State_roomLogUserName(state, serverID, entry.targetUserID))
	#partial switch err {
	case .NotAuthorized:
		if entry.action == .Add {
			return State_roomLogAskManagersText(state, serverID, roomID)
		}
		return "Only this room's managers can make this change."
	case .AlreadyMember:
		return fmt.tprintf("%s is already a member.", target)
	case .NotMember:
		return fmt.tprintf("%s is not a member.", target)
	case .AlreadyManager:
		return fmt.tprintf("%s is already a manager.", target)
	case .NotManager:
		return fmt.tprintf("%s is not a manager.", target)
	case .LastManager:
		return "The last manager cannot be removed while the room has members."
	case .RoomFull:
		return common.ENCRYPTED_ROOM_FULL_MESSAGE + "."
	case .PinMismatch:
		return fmt.tprintf("%s's key does not match the one you pinned.", target)
	case .UnknownDevice, .RemovedDevice:
		if note := State_roomLogOwnDeviceNote(state, serverID, roomID); len(note) > 0 {
			return note
		}
	}
	return fmt.tprintf("The member list does not allow this change (%v).", err)
}

// userLabel of an account from the directory.
State_roomLogUserName :: proc(state: ^State, serverID, userID: int) -> string {
	name := ""
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		name = ServerDirectCache_peerNickname(&state.serverDirectCaches[index], userID)
	}
	return userLabel(name, userID, context.temp_allocator)
}

// Why someone who is not a manager cannot add (temp): whom to ask, or (protocol 33, #195: a
// ban removed the only manager) that nobody can, or only members can.
State_roomLogAskManagersText :: proc(state: ^State, serverID, roomID: int) -> string {
	if verified := State_roomLogVerified(state, serverID, roomID);
	   verified != nil && len(verified.managers) == 0 {
		if verified.access == .MemberInvite {
			return ROOM_LOG_NO_MANAGER_MEMBERS_NOTE
		}
		return ROOM_LOG_NO_MANAGER_NOTE
	}
	return fmt.tprintf(
		"Only this room's managers can add members; ask %s.",
		State_roomLogManagerNames(state, serverID, roomID),
	)
}

// The room's verified members, ascending. Temporary.
State_roomLogMemberIDs :: proc(state: ^State, serverID, roomID: int) -> []int {
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil {
		return nil
	}
	ids := make([dynamic]int, 0, len(verified.members), context.temp_allocator)
	for userID in verified.members {
		append(&ids, userID)
	}
	slice.sort(ids[:])
	return ids[:]
}

// "alice, bob" for the room's verified managers, for a sentence (temp).
State_roomLogManagerNames :: proc(state: ^State, serverID, roomID: int) -> string {
	verified := State_roomLogVerified(state, serverID, roomID)
	if verified == nil {
		return "a manager"
	}
	ids := make([dynamic]int, 0, len(verified.managers), context.temp_allocator)
	for userID in verified.managers {
		append(&ids, userID)
	}
	slice.sort(ids[:])
	names := make([]string, len(ids), context.temp_allocator)
	for userID, index in ids {
		names[index] = State_roomLogUserName(state, serverID, userID)
	}
	return common.namesInText(names)
}

// The identity key to name userID with: this profile's own, or the pin. ok false without one.
@(private = "file")
State_roomLogIdentityFor :: proc(
	state: ^State,
	serverID, userID: int,
) -> (
	key: common.IdentityPublicKeyBytes,
	ok: bool,
) {
	source := State_roomLogPinSource(state, serverID)
	return roomLogLookupPin(&source, userID)
}

// One signed change of roomID's log: Add, Remove, AddManager, RemoveManager, Leave (target
// this account) or SetAccess (access). A target without a pin is fetched first and the change
// waits for it (queued is true then). Returns "" when it went out or was queued.
State_roomLogAppend :: proc(
	state: ^State,
	serverID, roomID: int,
	action: common.RoomLogAction,
	targetUserID := 0,
	access := common.RoomLogAccess.MemberInvite,
	checkRights := true,
	isUndo := false,
) -> (
	errorMessage: string,
	queued: bool,
) {
	entry := common.RoomLogDeviceEntry {
		base = {action = action},
	}
	switch action {
	case .Create:
		return "Rooms are created through the room form.", false
	case .SetDevices:
		return "Only the server writes this entry.", false
	case .SetAccess:
		verified := State_roomLogVerified(state, serverID, roomID)
		if verified == nil {
			return State_roomLogNotReady(state, serverID, roomID), false
		}
		entry.settings = {
			access            = access,
			historyVisibility = verified.historyVisibility,
		}
	case .Leave:
		selfUserID := State_selfUserID(state, serverID)
		key, ok := State_roomLogIdentityFor(state, serverID, selfUserID)
		if !ok {
			return "This profile has no valid identity key", false
		}
		entry.targetUserID = selfUserID
		entry.targetIdentityKey = key
	case .Add, .Remove, .AddManager, .RemoveManager:
		if targetUserID <= 0 {
			return "No account to change.", false
		}
		key, ok := State_roomLogIdentityFor(state, serverID, targetUserID)
		if !ok {
			// Removals name the key the log already holds; additions need a pin first.
			verified := State_roomLogVerified(state, serverID, roomID)
			known, inLog := common.IdentityPublicKeyBytes{}, false
			if verified != nil {
				known, inLog = verified.identities[targetUserID]
			}
			if inLog && (action == .Remove || action == .RemoveManager) {
				key, ok = known, true
			}
		}
		if !ok {
			info := State_e2eePeerKeyInfo(state, serverID, targetUserID)
			if info.state != .Unknown {
				reason := "has no encryption key to pin yet, so they cannot be added"
				if info.state == .Outdated {
					reason = "needs to update HayChat before they can be added" // #260
				}
				name := State_roomLogUserName(state, serverID, targetUserID)
				return fmt.tprintf("%s %s.", common.nameInText(name), reason), false
			}
			State_e2eeRequestUserKeys(state, serverID, {targetUserID})
			append(
				&state.roomLogPendingActions,
				RoomLogPendingAction {
					serverID = serverID,
					roomID = roomID,
					action = action,
					targetUserID = targetUserID,
					checkRights = checkRights,
				},
			)
			return "", true
		}
		entry.targetUserID = targetUserID
		entry.targetIdentityKey = key
	}
	errorMessage = State_roomLogSignAndSend(
		state,
		serverID,
		roomID,
		&entry,
		checkRights,
		RoomLogSentChange {
			serverID = serverID,
			roomID = roomID,
			action = action,
			targetUserID = targetUserID,
			access = access,
			checkRights = checkRights,
			isUndo = isUndo,
		},
	)
	return errorMessage, false
}

@(private = "file")
State_roomLogForgetSent :: proc(state: ^State, index: int) {
	RoomLogSentChange_deinit(&state.roomLogSentChanges[index])
	ordered_remove(&state.roomLogSentChanges, index)
}

// The server sent entries of a member log: a change of this client's among them was stored. Those
// sent before it have their answers too, whatever became of them.
@(private = "file")
State_roomLogChangesStored :: proc(state: ^State, serverID: int, entries: [][]u8) {
	for entry in entries {
		if len(state.roomLogSentChanges) == 0 {
			return
		}
		hash := common.hashRoomLogEntry(entry)
		stored := -1
		for change, index in state.roomLogSentChanges {
			if change.serverID == serverID && change.entryHash == hash {
				stored = index
			}
		}
		for index := stored; index >= 0; index -= 1 {
			if state.roomLogSentChanges[index].serverID == serverID {
				State_roomLogForgetSent(state, index)
			}
		}
	}
}

// The accounts whose device lists a change names, this one first. Temporary.
@(private = "file")
RoomLogSentChange_accounts :: proc(change: RoomLogSentChange, selfUserID: int) -> [dynamic]int {
	userIDs := make([dynamic]int, 0, 2, context.temp_allocator)
	append(&userIDs, selfUserID)
	if change.targetUserID > 0 {
		append(&userIDs, change.targetUserID)
	}
	append(&userIDs, ..change.create.managers[:])
	return userIDs
}

// A ServerProtocolError that names no message, and what it says of the changes that were sent. True
// when the change goes out again by itself: for ROOM_LOG_LIST_UNKNOWN_MESSAGE once the server has
// the lists that it names, and for whatever reason if it is one of room_undo.odin. Otherwise the
// user gets the text.
State_roomLogChangeRefused :: proc(state: ^State, serverID: int, message: string) -> bool {
	listUnknown := message == common.ROOM_LOG_LIST_UNKNOWN_MESSAGE
	// Nothing but a change is refused with these.
	isChange :=
		listUnknown ||
		message == common.ROOM_LOG_CONFLICT_MESSAGE ||
		message == common.ROOM_LOG_NOT_AUTHORIZED_MESSAGE ||
		message == common.ENCRYPTED_ROOM_FULL_MESSAGE ||
		strings.has_prefix(message, common.ROOM_LOG_INVALID_MESSAGE)
	oldest, oldestMaybe := -1, -1
	#reverse for change, index in state.roomLogSentChanges {
		if change.serverID != serverID {
			continue
		}
		if change.maybeAnswered {
			oldestMaybe = index
		} else {
			oldest = index
		}
	}
	if !isChange {
		if oldest >= 0 {
			state.roomLogSentChanges[oldest].maybeAnswered = true
		}
		return false
	}
	if oldest < 0 {
		oldest = oldestMaybe
	}
	if oldest < 0 {
		return false
	}
	if !listUnknown || state.roomLogSentChanges[oldest].isSecondTry {
		isUndo := state.roomLogSentChanges[oldest].isUndo
		State_roomLogForgetSent(state, oldest)
		return isUndo
	}
	refused := state.roomLogSentChanges[oldest]
	ordered_remove(&state.roomLogSentChanges, oldest)
	append(&state.roomLogRefusedChanges, refused)
	for userID in RoomLogSentChange_accounts(refused, State_selfUserID(state, serverID)) {
		State_e2eeAskAgain(state, serverID, userID)
	}
	return true
}

// Sends the changes that wait for lists again, each once the server has been given what it lacked
// and no other change of its room is on its way: both would name the same version of the log, and
// the server would refuse the second.
@(private = "file")
State_roomLogSendAgain :: proc(state: ^State) {
	for index := 0; index < len(state.roomLogRefusedChanges); {
		change := state.roomLogRefusedChanges[index]
		isUploaded := true
		for userID in RoomLogSentChange_accounts(
			change,
			State_selfUserID(state, change.serverID),
		) {
			isUploaded &&= State_e2eeListsUploaded(state, change.serverID, userID)
		}
		if !isUploaded || State_roomLogChangeOnItsWay(state, change.serverID, change.roomID) {
			index += 1
			continue
		}
		ordered_remove(&state.roomLogRefusedChanges, index)
		State_roomLogSendChangeAgain(state, change)
	}
}

State_roomLogChangeOnItsWay :: proc(state: ^State, serverID, roomID: int) -> bool {
	for change in state.roomLogSentChanges {
		if change.serverID == serverID && change.roomID == roomID && !change.maybeAnswered {
			return true
		}
	}
	return false
}

// Takes over change.create.
@(private = "file")
State_roomLogSendChangeAgain :: proc(state: ^State, change: RoomLogSentChange) {
	serverID := change.serverID
	errorMessage := ""
	queued := false
	if change.action == .Create {
		errorMessage = State_roomLogSendCreate(state, change.roomID, change.create)
	} else {
		errorMessage, queued = State_roomLogAppend(
			state,
			serverID,
			change.roomID,
			change.action,
			change.targetUserID,
			change.access,
			change.checkRights,
			change.isUndo,
		)
	}
	if len(errorMessage) == 0 && !queued {
		state.roomLogSentChanges[len(state.roomLogSentChanges) - 1].isSecondTry = true
	}
	if !change.isUndo {
		State_roomLogActionAnswered(state, serverID, change.roomID, errorMessage)
	}
}

@(private = "file")
State_roomLogNotReady :: proc(state: ^State, serverID, roomID: int) -> string {
	if room := State_findRoomLog(state, serverID, roomID); room != nil && room.status == .Failed {
		return ROOM_LOG_CHANGED_WARNING
	}
	State_requestRoomLog(state, serverID, roomID)
	return "The member list is still loading; try again in a moment."
}

// Sends the changes that waited for a key, once their target is pinned or cannot be.
@(private = "file")
State_roomLogRunPendingActions :: proc(state: ^State, serverID: int) {
	for index := 0; index < len(state.roomLogPendingActions); {
		pending := state.roomLogPendingActions[index]
		if pending.serverID != serverID {
			index += 1
			continue
		}
		info := State_e2eePeerKeyInfo(state, serverID, pending.targetUserID)
		if !info.hasPin && info.state == .Unknown {
			index += 1 // Still being fetched
			continue
		}
		if State_roomLogVerified(state, serverID, pending.roomID) == nil {
			index += 1
			continue
		}
		ordered_remove(&state.roomLogPendingActions, index)
		errorMessage, _ := State_roomLogAppend(
			state,
			serverID,
			pending.roomID,
			pending.action,
			pending.targetUserID,
			checkRights = pending.checkRights,
		)
		State_roomLogActionAnswered(state, serverID, pending.roomID, errorMessage)
	}
}

// Shows a change's local refusal on the Members page when it shows the room, else as the chat
// status.
State_roomLogActionAnswered :: proc(state: ^State, serverID, roomID: int, errorMessage: string) {
	if len(errorMessage) == 0 {
		return
	}
	editor := &state.roomEditor
	if editor.mode == .Members && editor.serverID == serverID && editor.roomID == roomID {
		RoomEditor_setError(editor, errorMessage)
		return
	}
	State_setChatStatus(state, errorMessage)
}

// ── Creating ─────────────────────────────────────────────────────

// Every admin this client sees on serverID (the create form's managers, Q10), this account
// first, then by name. Temp.
State_roomLogAdminCandidates :: proc(state: ^State, serverID: int) -> []int {
	ids := make([dynamic]int, 0, context.temp_allocator)
	selfUserID := State_selfUserID(state, serverID)
	if selfUserID > 0 {
		append(&ids, selfUserID)
	}
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		users := slice.clone(state.serverDirectCaches[index].users[:], context.temp_allocator)
		slice.sort_by(users, proc(a, b: common.UserSummary) -> bool {
			if a.nickname != b.nickname {
				return a.nickname < b.nickname
			}
			return a.id < b.id
		})
		for user in users {
			if user.isAdmin && user.id != selfUserID && !user.isBanned {
				append(&ids, user.id)
			}
		}
	}
	return ids[:]
}

// Whether userID can be named as a manager now: this account, or a pinned key that is not
// blocked.
State_roomLogManagerReady :: proc(state: ^State, serverID, userID: int) -> bool {
	if userID == State_selfUserID(state, serverID) {
		return true
	}
	info := State_e2eePeerKeyInfo(state, serverID, userID)
	return info.hasPin && (info.state == .Unverified || info.state == .Verified)
}

// Starts creating an encrypted room: the managers' keys are fetched first when needed, then
// ClientCreateRoom goes out (encrypted), and the Create entry follows ServerCreateRoom. The
// name and description are validated by the caller (State_sendCreateRoom).
State_roomLogBeginCreate :: proc(
	state: ^State,
	serverID: int,
	name, description: string,
	roomType: common.RoomType,
	access: common.RoomAccess,
	history: common.RoomHistoryVisibility,
	creatorJoins: bool,
	managers: []int,
) -> string {
	if access != .MemberInvite && access != .AdminInvite {
		return common.ENCRYPTED_ROOM_PUBLIC_MESSAGE + "."
	}
	selfUserID := State_selfUserID(state, serverID)
	if selfUserID <= 0 {
		return NOT_CONNECTED_MESSAGE
	}
	if _, storeOK := State_e2eeEnsureStore(state, serverID); !storeOK {
		return NOT_CONNECTED_MESSAGE
	}
	pending := RoomLogPendingCreate {
		serverID     = serverID,
		name         = strings.clone(name),
		description  = strings.clone(description),
		roomType     = roomType,
		access       = access,
		history      = history,
		creatorJoins = creatorJoins,
		managers     = make([dynamic]int, 0, len(managers) + 1),
	}
	append(&pending.managers, selfUserID)
	for userID in managers {
		if userID > 0 && !slice.contains(pending.managers[:], userID) {
			append(&pending.managers, userID)
		}
	}
	if len(pending.managers) > common.ROOM_LOG_MANAGERS_MAX {
		RoomLogPendingCreate_deinit(&pending)
		return "An encrypted room can name at most 100 managers."
	}
	missing := make([dynamic]int, 0, len(pending.managers), context.temp_allocator)
	for userID in pending.managers {
		if !State_roomLogManagerReady(state, serverID, userID) {
			info := State_e2eePeerKeyInfo(state, serverID, userID)
			if info.state != .Unknown {
				name := State_roomLogUserName(state, serverID, userID)
				errorMessage := fmt.tprintf(
					"%s cannot be a manager: %s",
					common.nameInText(name),
					e2eeKeyStateText(info, name),
				)
				RoomLogPendingCreate_deinit(&pending)
				return errorMessage
			}
			append(&missing, userID)
		}
	}
	append(&state.roomLogPendingCreates, pending)
	if len(missing) > 0 {
		State_e2eeRequestUserKeys(state, serverID, missing[:])
		return ""
	}
	return State_roomLogSendPendingCreate(state, len(state.roomLogPendingCreates) - 1)
}

@(private = "file")
State_roomLogSendPendingCreate :: proc(state: ^State, index: int) -> string {
	pending := &state.roomLogPendingCreates[index]
	errorMessage := State_sendRoomAdminCreate(
		state,
		pending.serverID,
		pending.name,
		pending.description,
		pending.roomType,
		pending.access,
		pending.history,
		pending.creatorJoins,
		true,
	)
	if len(errorMessage) > 0 {
		RoomLogPendingCreate_deinit(pending)
		ordered_remove(&state.roomLogPendingCreates, index)
		return errorMessage
	}
	pending.sent = true
	return ""
}

// Keys arrived: creates that waited for their managers go out, or end with the reason.
@(private = "file")
State_roomLogRunPendingCreates :: proc(state: ^State, serverID: int) {
	for index := 0; index < len(state.roomLogPendingCreates); {
		pending := &state.roomLogPendingCreates[index]
		if pending.serverID != serverID || pending.sent {
			index += 1
			continue
		}
		waiting := false
		blocked := ""
		for userID in pending.managers {
			if State_roomLogManagerReady(state, serverID, userID) {
				continue
			}
			info := State_e2eePeerKeyInfo(state, serverID, userID)
			if info.state == .Unknown {
				waiting = true
			} else {
				name := State_roomLogUserName(state, serverID, userID)
				blocked = fmt.tprintf(
					"%s cannot be a manager: %s",
					common.nameInText(name),
					e2eeKeyStateText(info, name),
				)
			}
		}
		if waiting && len(blocked) == 0 {
			index += 1
			continue
		}
		if len(blocked) > 0 {
			RoomLogPendingCreate_deinit(pending)
			ordered_remove(&state.roomLogPendingCreates, index)
			State_roomLogCreateFailed(state, serverID, blocked)
			continue
		}
		if errorMessage := State_roomLogSendPendingCreate(state, index); len(errorMessage) > 0 {
			State_roomLogCreateFailed(state, serverID, errorMessage)
			continue
		}
		index += 1
	}
}

@(private = "file")
State_roomLogCreateFailed :: proc(state: ^State, serverID: int, message: string) {
	editor := &state.roomEditor
	if editor.mode == .Create && editor.serverID == serverID && editor.pending == .Create {
		editor.pending = .None
		RoomEditor_setError(editor, message)
		return
	}
	State_setChatStatus(state, message)
}

// Signs and sends the Create entry of a room that the server has made. Takes over create.
@(private = "file")
State_roomLogSendCreate :: proc(
	state: ^State,
	roomID: int,
	create: RoomLogPendingCreate,
) -> (
	errorMessage: string,
) {
	create := create
	serverID := create.serverID
	defer if len(errorMessage) > 0 {
		RoomLogPendingCreate_deinit(&create)
	}
	managers := make([dynamic]common.RoomLogManager, 0, len(create.managers))
	defer delete(managers)
	for userID in create.managers {
		key, ok := State_roomLogIdentityFor(state, serverID, userID)
		if !ok {
			name := common.nameInText(State_roomLogUserName(state, serverID, userID))
			return fmt.tprintf("%s's key is no longer pinned.", name)
		}
		append(&managers, common.RoomLogManager{userID = userID, identityKey = key})
	}
	selfUserID := State_selfUserID(state, serverID)
	entry := common.RoomLogDeviceEntry {
		base = {
			action = .Create,
			targetUserID = selfUserID,
			settings = {
				access = common.RoomLogAccess(u8(create.access)),
				historyVisibility = common.RoomLogHistoryVisibility(u8(create.history)),
				creatorJoins = create.creatorJoins,
				managers = managers[:],
			},
		},
	}
	entry.targetIdentityKey, _ = State_roomLogIdentityFor(state, serverID, selfUserID)
	errorMessage = State_roomLogSignAndSend(
		state,
		serverID,
		roomID,
		&entry,
		true,
		{serverID = serverID, roomID = roomID, action = .Create, create = create},
	)
	return errorMessage
}

// ServerCreateRoom for an encrypted room at version 0: if this session asked for it, sign and
// send its Create entry.
State_roomLogRoomCreated :: proc(state: ^State, serverID: int, room: common.RoomSummary) {
	if !room.encrypted || room.logVersion != 0 {
		return
	}
	for index in 0 ..< len(state.roomLogPendingCreates) {
		pending := &state.roomLogPendingCreates[index]
		if pending.serverID != serverID || !pending.sent || pending.name != room.name {
			continue
		}
		create := pending^
		ordered_remove(&state.roomLogPendingCreates, index)
		errorMessage := State_roomLogSendCreate(state, room.id, create)
		// The room starts as Verified at version 0 until its Create comes back.
		log := State_roomLogRoom(state, serverID, room.id)
		if log.status == .Unknown {
			common.RoomLogDeviceState_deinit(&log.state)
			log.state = common.RoomLogDeviceState_init(room.id)
			log.status = .Verified
		}
		if len(errorMessage) > 0 {
			State_setChatStatus(
				state,
				fmt.tprintf("The encrypted room could not be set up: %s", errorMessage),
			)
		}
		return
	}
}

// Requests in flight died with the session; creates that waited for keys end too.
State_roomLogPendingConnectionReset :: proc(state: ^State, serverID: int) {
	for index := len(state.roomLogPendingCreates) - 1; index >= 0; index -= 1 {
		if state.roomLogPendingCreates[index].serverID == serverID {
			RoomLogPendingCreate_deinit(&state.roomLogPendingCreates[index])
			ordered_remove(&state.roomLogPendingCreates, index)
		}
	}
	for index := len(state.roomLogPendingActions) - 1; index >= 0; index -= 1 {
		if state.roomLogPendingActions[index].serverID == serverID {
			ordered_remove(&state.roomLogPendingActions, index)
		}
	}
	for index := len(state.roomLogSentChanges) - 1; index >= 0; index -= 1 {
		if state.roomLogSentChanges[index].serverID == serverID {
			State_roomLogForgetSent(state, index)
		}
	}
	for index := len(state.roomLogRefusedChanges) - 1; index >= 0; index -= 1 {
		if state.roomLogRefusedChanges[index].serverID == serverID {
			RoomLogSentChange_deinit(&state.roomLogRefusedChanges[index])
			ordered_remove(&state.roomLogRefusedChanges, index)
		}
	}
}

State_roomLogDeinit :: proc(state: ^State) {
	for &logs in state.roomLogs {
		ServerRoomLogs_deinit(&logs)
	}
	delete(state.roomLogs)
	for &pending in state.roomLogPendingCreates {
		RoomLogPendingCreate_deinit(&pending)
	}
	delete(state.roomLogPendingCreates)
	delete(state.roomLogPendingActions)
	for &change in state.roomLogSentChanges {
		RoomLogSentChange_deinit(&change)
	}
	delete(state.roomLogSentChanges)
	for &change in state.roomLogRefusedChanges {
		RoomLogSentChange_deinit(&change)
	}
	delete(state.roomLogRefusedChanges)
	delete(state.roomLogNotes)
}

State_removeServerRoomLogs :: proc(state: ^State, serverID: int) {
	if index := State_roomLogsIndex(state^, serverID); index >= 0 {
		ServerRoomLogs_deinit(&state.roomLogs[index])
		ordered_remove(&state.roomLogs, index)
	}
	State_roomLogPendingConnectionReset(state, serverID)
}

// ── Rights and text ──────────────────────────────────────────────

// What this account may do to an encrypted room's members, from the verified log and the
// admin flag; the server checks again (an add needs its permission and a valid signature).
RoomLogRights :: struct {
	status:            RoomLogStatus,
	isMember:          bool, // In the verified log
	isManager:         bool,
	isAdmin:           bool, // Holds ManageRoomMembers (protocol 23)
	managesRooms:      bool, // Holds ManageRooms
	access:            common.RoomLogAccess,
	canAdd:            bool,
	// Why Add is not offered to an admin who may not sign it.
	addNote:           string,
	canRemove:         bool, // A manager signs; an admin who is not one asks the server
	removeViaServer:   bool,
	canLeave:          bool,
	canManageManagers: bool,
	canSetAccess:      bool,
}

roomLogRights :: proc(state: ^State, serverID, roomID: int) -> (rights: RoomLogRights) {
	// Protocol 23: the server's add and remove rules read ManageRoomMembers, SetAccess
	// ManageRooms (admins hold both). Protocol 24: ManageMembers in the room, which
	// ManageRoomMembers implies.
	rights.isAdmin = State_hasRoomPermission(state, serverID, roomID, .ManageMembers)
	rights.managesRooms = State_hasPermission(state, serverID, .ManageRooms)
	room := State_findRoomLog(state, serverID, roomID)
	if room == nil {
		return
	}
	rights.status = room.status
	if room.status != .Verified || room.state.version == 0 {
		rights.canRemove = rights.isAdmin && room.status == .Verified
		rights.removeViaServer = rights.canRemove
		return
	}
	selfUserID := State_selfUserID(state, serverID)
	rights.isMember = common.RoomLogState_isMember(room.state, selfUserID)
	rights.isManager = common.RoomLogState_isManager(room.state, selfUserID)
	rights.access = room.state.access
	memberInvite := room.state.access == .MemberInvite
	// The log's rule and the server's (an admin, or a member of a Member invite room).
	logAllows := rights.isManager || (memberInvite && rights.isMember)
	serverAllows := rights.isAdmin || (memberInvite && rights.isMember)
	rights.canAdd = logAllows && serverAllows
	if rights.canAdd && len(room.state.members) >= common.ENCRYPTED_ROOM_MEMBERS_MAX {
		// The Members page says so before anything is sent (design 6.1).
		rights.canAdd = false
		rights.addNote = common.ENCRYPTED_ROOM_FULL_MESSAGE + "."
	} else if !rights.canAdd && (rights.isAdmin || len(room.state.managers) == 0) {
		// Protocol 33 (#195): everyone is told when a ban left the room with no manager.
		rights.addNote = State_roomLogAskManagersText(state, serverID, roomID)
	}
	rights.canRemove = rights.isManager || rights.isAdmin
	rights.removeViaServer = !rights.isManager && rights.isAdmin
	rights.canLeave = rights.isMember
	rights.canManageManagers = rights.isManager
	rights.canSetAccess = rights.isManager && rights.managesRooms
	return
}

// The grey line below an event line (temp), or "": the device that let somebody in has been removed
// by its owner since, so perhaps it was somebody else who did it (D33). The account key is not one
// of these devices: before an account had others it signed everything, and locking it says nothing
// about that. The account's own computers know more when it was lost (room_lost.odin).
State_roomLogRemovedDeviceText :: proc(
	state: ^State,
	serverID, roomID: int,
	line: RoomLogEventLine,
) -> string {
	if line.action != .Add || line.actorUserID == 0 {
		return ""
	}
	if line.actorUserID == State_selfUserID(state, serverID) {
		if _, isLost := State_lostDevice(state, line.actorDeviceKey); isLost {
			target := common.nameInText(State_roomLogUserName(state, serverID, line.targetUserID))
			stays, toldBy := State_roomLostEntryStays(state, serverID, roomID, line.version)
			switch {
			case stays && toldBy != {}:
				return fmt.tprintf(
					ROOM_LOG_LOST_DEVICE_STAYS_ELSEWHERE_FORMAT,
					target,
					State_otherDeviceTitle(state, toldBy),
				)
			case stays:
				return fmt.tprintf(ROOM_LOG_LOST_DEVICE_STAYS_FORMAT, target)
			}
			return fmt.tprintf(ROOM_LOG_LOST_DEVICE_ADDED_FORMAT, target)
		}
	}
	known, ok := State_accountDevices(state, serverID, line.actorUserID).?
	if !ok || common.IdentityPublicKeyBytes(line.actorDeviceKey) == known.accountKey {
		return ""
	}
	for device in known.devices {
		if device.deviceKey != line.actorDeviceKey || device.removedAt == 0 {
			continue
		}
		target := common.nameInText(State_roomLogUserName(state, serverID, line.targetUserID))
		if line.actorUserID == State_selfUserID(state, serverID) {
			return fmt.tprintf(ROOM_LOG_OWN_REMOVED_DEVICE_ADDED_FORMAT, target)
		}
		actor := common.nameInText(State_roomLogUserName(state, serverID, line.actorUserID))
		return fmt.tprintf(ROOM_LOG_REMOVED_DEVICE_ADDED_FORMAT, target, actor)
	}
	return ""
}

// The text of one event line (temp): "alice added carol", "the server removed dave", "erin
// (manager) added themselves". None for a change of somebody's devices, which contacts are not
// told either.
State_roomLogEventText :: proc(state: ^State, serverID: int, line: RoomLogEventLine) -> string {
	actor := common.nameInText(State_roomLogUserName(state, serverID, line.actorUserID))
	target := common.nameInText(State_roomLogUserName(state, serverID, line.targetUserID))
	switch line.action {
	case .Create:
		return fmt.tprintf(
			"%s created this encrypted room (%s, %d manager%s)",
			actor,
			line.access == .MemberInvite ? "members invite" : "admins invite",
			line.managerCount,
			line.managerCount == 1 ? "" : "s",
		)
	case .Add:
		if line.actorUserID == line.targetUserID {
			if line.actorWasManager {
				return fmt.tprintf("%s (manager) added themselves", actor)
			}
			return fmt.tprintf("%s added themselves", actor)
		}
		return fmt.tprintf("%s added %s", actor, target)
	case .Remove:
		if line.actorUserID == 0 {
			return fmt.tprintf("the server removed %s", target)
		}
		return fmt.tprintf("%s removed %s", actor, target)
	case .AddManager:
		return fmt.tprintf("%s made %s a manager", actor, target)
	case .RemoveManager:
		if line.actorUserID == 0 {
			return fmt.tprintf("the server removed %s as a manager", target)
		}
		return fmt.tprintf("%s removed %s as a manager", actor, target)
	case .Leave:
		return fmt.tprintf("%s left", target)
	case .SetAccess:
		if line.access == .MemberInvite {
			return fmt.tprintf("%s let members invite people", actor)
		}
		return fmt.tprintf("%s let only admins who manage the room invite people", actor)
	case .SetDevices:
	}
	return ""
}
