package common

import "core:encoding/endian"

// The member log of an encrypted room with several devices per account: format 2 (#86,
// docs/plan/2026-12-24-multi-device.md, sections 8.1 and 18.2). Since protocol 55 every new entry
// has this format, and server and clients replay logs of both with RoomLogDeviceState.
//
// Members are accounts, as in format 1 (common/e2ee.odin), and the rules for who may do what are
// the same code. New is that the log also says which devices of an account count: an entry that
// lets somebody in names their device list, and the server adds SetDevices when a list changes. So
// everybody who has the same log agrees on who could sign what at every version.
//
//   0       1    format = 2
//   1       8    roomId i64 (> 0)
//   9       8    version i64 (>= 1)
//   17      32   prevHash: SHA-256 of the previous entry's bytes, whatever its format
//   49      1    action: RoomLogAction, or 8 = SetDevices
//   50      8    targetUserId i64
//   58      32   the target's account key
//   90      8    actorUserId i64; 0 for an entry of the server
//   98      32   the actor's account key; zeros for the server
//   130     8    createdAt u64, Unix seconds
//   138     32   the actor's device key; zeros for the server
//   170     1    h u8, 0..DEVICE_LISTS_NAMED_MAX, the number of the actor's newest lists; 0 for the
//                server
//   171     16h  their names, ascending (DeviceListNames)
//   +0      32   targetList: the full hash of a list of the target's, or zeros
//   +32     1    hasSettings: 1 for Create and SetAccess, 0 otherwise
//   +33          (settings, only when hasSettings is 1)
//           1    access
//           1    historyVisibility
//           1    creatorJoins
//           2    managerCount u16
//           72n  managers: userId i64 || account key (32) || the full hash of a list of theirs
//                (32), or zeros
//   end     64   signature: the wrapper of common/device_signature.odin, with the names above, over
//                "haychat-room-log-v2" || serverIdentityPublicKey || all bytes before it; zeros for
//                the server
//
// - SetDevices is the server's: unsigned, for an account that is a member or manager at that
//   version. It needs no signature, because the account key signed the list it names. That list has
//   to bring a device or a removal that the log does not have yet (deviceEntriesAreNews): otherwise
//   a server could repeat a list for ever and start an epoch each time. So an account makes at most
//   2 * DEVICES_EVER_MAX of these entries in a room.
// - targetList is set in Create, Add, AddManager and SetDevices (never zeros there), and zeros in
//   the other actions and for an account without a list, whose only device is its account key. The
//   signer names the account's newest list, of several the one with the smallest hash
//   (KnownDeviceLists_logList), and the server adds each of the others with SetDevices, if it has
//   something new (RoomLogDeviceState_needsList). The creator names one in which the signing device
//   is active.
// - The devices of an account at a version are the merged lists that entries up to that version
//   named for it. An entry's signature counts if its device is active among them before the entry;
//   in Create, before which there is nothing, among those of the list that Create names for its
//   creator.
// - The names of the actor's lists do not decide whether an entry counts, or members with the same
//   log could disagree. They tell a reader that there is a list it lacks (section 5.5).
// - An entry of format 1 counts as signed by the account key as the device. None is accepted after
//   the first one of format 2.

ROOM_LOG_DEVICE_ENTRY_FORMAT :: u8(2)
ROOM_LOG_DEVICE_SIGNATURE_DOMAIN :: "haychat-room-log-v2"

// Everything but the names of the actor's lists, the settings and the signature.
ROOM_LOG_DEVICE_ENTRY_FIXED_SIZE :: ROOM_LOG_ENTRY_FIXED_SIZE + AUTH_IDENTITY_PUBLIC_KEY_SIZE + 1 +
	DEVICE_LIST_HASH_SIZE
ROOM_LOG_DEVICE_MANAGER_SIZE :: ROOM_LOG_MANAGER_SIZE + DEVICE_LIST_HASH_SIZE
ROOM_LOG_DEVICE_ENTRY_MIN_BYTES :: ROOM_LOG_DEVICE_ENTRY_FIXED_SIZE + AUTH_SIGNATURE_SIZE
ROOM_LOG_DEVICE_ENTRY_MAX_BYTES :: ROOM_LOG_DEVICE_ENTRY_MIN_BYTES +
	DEVICE_LISTS_NAMED_MAX * DEVICE_LIST_NAME_SIZE +
	ROOM_LOG_SETTINGS_FIXED_SIZE +
	ROOM_LOG_MANAGERS_MAX * ROOM_LOG_DEVICE_MANAGER_SIZE

#assert(ROOM_LOG_DEVICE_ENTRY_MAX_BYTES <= SEALED_ENVELOPE_CORE_MAX_BYTES)

RoomLogDeviceEntry :: struct {
	// identityKey fields hold account keys.
	using base:     RoomLogEntry,
	actorDeviceKey: DevicePublicKeyBytes,
	actorLists:     DeviceListNames,
	targetList:     DeviceListHash,
	// Create only: the list of each of settings.managers. Borrowed like them.
	managerLists:   []DeviceListHash,
}

roomLogDeviceEntrySize :: proc(entry: RoomLogDeviceEntry) -> int {
	size := ROOM_LOG_DEVICE_ENTRY_MIN_BYTES + entry.actorLists.count * DEVICE_LIST_NAME_SIZE
	if roomLogActionHasSettings(entry.action) {
		size += ROOM_LOG_SETTINGS_FIXED_SIZE
		size += len(entry.settings.managers) * ROOM_LOG_DEVICE_MANAGER_SIZE
	}
	return size
}

// Writes entry, signature included as it stands, into dst. Refuses what the decoder would refuse.
// The server writes its own unsigned entries with this.
encodeRoomLogDeviceEntry :: proc(
	entry: RoomLogDeviceEntry,
	dst: []u8,
) -> (
	n: int,
	err: RoomLogError,
) {
	checkRoomLogDeviceEntryShape(entry) or_return
	total := roomLogDeviceEntrySize(entry)
	if len(dst) < total {
		return 0, .BufferTooSmall
	}
	writeRoomLogDeviceEntry(entry, dst[:total])
	return total, .None
}

// Sets entry.actorDeviceKey to the key of devicePrivateKey and entry.signature to its signature.
// The caller sets every other field first, the actor's account key and lists included.
signRoomLogDeviceEntry :: proc(
	entry: ^RoomLogDeviceEntry,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	devicePrivateKey: IdentityPrivateKeyBytes,
) -> RoomLogError {
	deviceKey, ok := identityPublicKeyFromPrivateKey(devicePrivateKey)
	if !ok {
		return .BadSigningKey
	}
	entry.actorDeviceKey = DevicePublicKeyBytes(deviceKey)
	checkRoomLogDeviceEntryShape(entry^) or_return
	if entry.actorUserID == 0 {
		return .Unsigned
	}
	if entry.action == .SetDevices {
		return .SignedSetDevices
	}
	if entry.actorLists.count == 0 && deviceKey != entry.actorIdentityKey {
		return .NoListAllowed
	}
	buffer: [ROOM_LOG_DEVICE_ENTRY_MAX_BYTES]u8
	total := roomLogDeviceEntrySize(entry^)
	writeRoomLogDeviceEntry(entry^, buffer[:total])
	domain := ROOM_LOG_DEVICE_SIGNATURE_DOMAIN
	serverKey := serverIdentityPublicKey
	signed, signOK := signWithDevice(
		devicePrivateKey,
		entry.actorIdentityKey,
		entry.actorLists,
		transmute([]u8)domain,
		serverKey[:],
		buffer[:total - AUTH_SIGNATURE_SIZE],
	)
	if !signOK {
		return .BadSigningKey
	}
	entry.signature = signed.signature
	return .None
}

// Decodes an entry's structure. managers and managerLists receive Create's
// (ROOM_LOG_MANAGERS_MAX of each always suffice), and the entry's are slices of them. Verifies no
// signature and no list: applying the entry does that.
decodeRoomLogDeviceEntry :: proc(
	data: []u8,
	managers: []RoomLogManager,
	managerLists: []DeviceListHash,
) -> (
	entry: RoomLogDeviceEntry,
	err: RoomLogError,
) {
	if len(data) > ROOM_LOG_DEVICE_ENTRY_MAX_BYTES {
		return {}, .TooLarge
	}
	if len(data) < ROOM_LOG_DEVICE_ENTRY_MIN_BYTES {
		return {}, .Truncated
	}
	if data[0] != ROOM_LOG_DEVICE_ENTRY_FORMAT {
		return {}, .UnsupportedFormat
	}
	reader := e2eeReader(data[:len(data) - AUTH_SIGNATURE_SIZE])
	reader.offset = 1
	decoded: RoomLogDeviceEntry
	decoded.roomID = e2eeReadInt(&reader)
	decoded.version = e2eeReadInt(&reader)
	copy(decoded.prevHash[:], e2eeReadBytes(&reader, ROOM_LOG_HASH_SIZE))
	decoded.action = RoomLogAction(e2eeReadU8(&reader))
	if decoded.action < .Create || decoded.action > .SetDevices {
		return {}, .UnknownAction
	}
	decoded.targetUserID = e2eeReadInt(&reader)
	copy(decoded.targetIdentityKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	decoded.actorUserID = e2eeReadInt(&reader)
	copy(decoded.actorIdentityKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	decoded.createdAt = e2eeReadU64(&reader)
	copy(decoded.actorDeviceKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
	nameCount := int(e2eeReadU8(&reader))
	if nameCount > DEVICE_LISTS_NAMED_MAX {
		return {}, .BadListNames
	}
	decoded.actorLists.count = nameCount
	for &name in decoded.actorLists.names[:nameCount] {
		copy(name[:], e2eeReadBytes(&reader, DEVICE_LIST_NAME_SIZE))
	}
	copy(decoded.targetList[:], e2eeReadBytes(&reader, DEVICE_LIST_HASH_SIZE))
	hasSettings := e2eeReadU8(&reader)
	if reader.failed {
		return {}, .Truncated
	}
	if hasSettings > 1 || (hasSettings == 1) != roomLogActionHasSettings(decoded.action) {
		return {}, .BadSettings
	}
	if hasSettings == 1 {
		settings := &decoded.settings
		access := e2eeReadU8(&reader)
		historyVisibility := e2eeReadU8(&reader)
		creatorJoins := e2eeReadU8(&reader)
		managerCount := int(endian.unchecked_get_u16le(e2eeReadBytes(&reader, 2)))
		if reader.failed {
			return {}, .Truncated
		}
		if creatorJoins > 1 {
			return {}, .BadSettings
		}
		if managerCount > ROOM_LOG_MANAGERS_MAX {
			return {}, .TooManyManagers
		}
		if managerCount > len(managers) || managerCount > len(managerLists) {
			return {}, .BufferTooSmall
		}
		// checkRoomLogDeviceEntryShape refuses other values than the two of each.
		settings.access = RoomLogAccess(access)
		settings.historyVisibility = RoomLogHistoryVisibility(historyVisibility)
		settings.creatorJoins = creatorJoins == 1
		settings.managers = managers[:managerCount]
		decoded.managerLists = managerLists[:managerCount]
		for &manager, index in settings.managers {
			manager.userID = e2eeReadInt(&reader)
			copy(manager.identityKey[:], e2eeReadBytes(&reader, AUTH_IDENTITY_PUBLIC_KEY_SIZE))
			copy(managerLists[index][:], e2eeReadBytes(&reader, DEVICE_LIST_HASH_SIZE))
		}
	}
	if reader.failed {
		return {}, .Truncated
	}
	if reader.offset != len(reader.data) {
		return {}, .TrailingBytes
	}
	copy(decoded.signature[:], data[len(data) - AUTH_SIGNATURE_SIZE:])
	checkRoomLogDeviceEntryShape(decoded) or_return
	return decoded, .None
}

// ---------------------------------------------------------------------------------------------
// Replay.

// Finds a device list by its hash. The log checks what it returns (the hash, the account and the
// signature), so it may come from anywhere. The bytes are borrowed until the caller returns.
RoomLogListLookup :: #type proc(userData: rawptr, hash: DeviceListHash) -> (
	data: []u8,
	found: bool,
)

RoomLogDeviceContext :: struct {
	using base:   RoomLogContext,
	lookupList:   RoomLogListLookup, // nil: no lists (every entry that names one is UnknownList)
	listUserData: rawptr,
}

// The state that a verified log of either format proves. Free it with RoomLogDeviceState_deinit.
RoomLogDeviceState :: struct {
	using base:       RoomLogState,
	// An entry of format 2 was applied, so none of format 1 may follow.
	hasDeviceEntries: bool,
	// The merged device lists (mergeDeviceEntries) that the log named for each account, also after
	// it left. An account that is not here has its account key as its only device.
	devices:          map[int][dynamic]DeviceEntry,
	// The same devices by version (RoomLogDeviceState_mayWriteAt), for the accounts in devices.
	spans:            map[int][dynamic]RoomLogDeviceSpan,
}

// The versions after which the log shows a device as one that may sign for its account. An account
// can take a device out only once, but another one with the same tag can take its place earlier or
// later (deviceStatus), so a device may have several.
RoomLogDeviceSpan :: struct {
	deviceKey: DevicePublicKeyBytes,
	from:      int, // the first of them; 0 for an account key, which counts from the beginning
	until:     int, // the first version after which it no longer may, or 0
}

RoomLogDeviceState_init :: proc(
	roomID: int,
	allocator := context.allocator,
) -> RoomLogDeviceState {
	return RoomLogDeviceState {
		base = RoomLogState_init(roomID, allocator),
		devices = make(map[int][dynamic]DeviceEntry, allocator),
		spans = make(map[int][dynamic]RoomLogDeviceSpan, allocator),
	}
}

RoomLogDeviceState_deinit :: proc(state: ^RoomLogDeviceState) {
	for _, devices in state.devices {
		delete(devices)
	}
	delete(state.devices)
	for _, spans in state.spans {
		delete(spans)
	}
	delete(state.spans)
	RoomLogState_deinit(&state.base)
	state^ = {}
}

// Checks that data is the valid next entry without changing state, and returns it decoded
// (settings.managers and managerLists are cleared: they pointed into a buffer of this procedure).
RoomLogDeviceState_validate :: proc(
	state: ^RoomLogDeviceState,
	data: []u8,
	ctx: RoomLogDeviceContext,
) -> (
	entry: RoomLogDeviceEntry,
	err: RoomLogError,
) {
	buffers := new(RoomLogDeviceBuffers)
	defer free(buffers)
	named := make([dynamic]NamedDevices)
	defer namedDevicesDelete(named)
	entry = validateRoomLogDeviceEntry(state, data, ctx, buffers, &named) or_return
	entry.settings.managers = nil
	entry.managerLists = nil
	return entry, .None
}

// Validates data as the next entry and applies it. On failure state is unchanged.
RoomLogDeviceState_apply :: proc(
	state: ^RoomLogDeviceState,
	data: []u8,
	ctx: RoomLogDeviceContext,
) -> (
	entry: RoomLogDeviceEntry,
	err: RoomLogError,
) {
	buffers := new(RoomLogDeviceBuffers)
	defer free(buffers)
	named := make([dynamic]NamedDevices)
	defer namedDevicesDelete(named)
	entry = validateRoomLogDeviceEntry(state, data, ctx, buffers, &named) or_return

	RoomLogState_commit(&state.base, entry.base, hashRoomLogEntry(data))
	state.hasDeviceEntries ||= data[0] == ROOM_LOG_DEVICE_ENTRY_FORMAT
	for account in named {
		if account.userID not_in state.devices {
			state.devices[account.userID] = make([dynamic]DeviceEntry, state.devices.allocator)
		}
		mergeDeviceEntries(&state.devices[account.userID], account.entries)
		updateDeviceSpans(state, account.userID)
	}
	entry.settings.managers = nil
	entry.managerLists = nil
	return entry, .None
}

// replayRoomLog for a log of both formats: entries of format 1 first, then of format 2.
replayRoomLogDevices :: proc(
	roomID: int,
	entries: [][]u8,
	ctx: RoomLogDeviceContext,
	knownHead := RoomLogHead{},
	allocator := context.allocator,
) -> (
	state: RoomLogDeviceState,
	err: RoomLogError,
	failedIndex: int,
) {
	if len(entries) == 0 {
		return {}, .EmptyLog, 0
	}
	replayed := RoomLogDeviceState_init(roomID, allocator)
	for data, index in entries {
		_, applyErr := RoomLogDeviceState_apply(&replayed, data, ctx)
		if applyErr == .None &&
		   knownHead.version > 0 &&
		   replayed.version == knownHead.version &&
		   replayed.headHash != knownHead.hash {
			applyErr = .Fork
		}
		if applyErr != .None {
			RoomLogDeviceState_deinit(&replayed)
			return {}, applyErr, index
		}
	}
	if knownHead.version > replayed.version {
		RoomLogDeviceState_deinit(&replayed)
		return {}, .Rollback, len(entries)
	}
	return replayed, .None, 0
}

// Whether a list of an account, given its entries, belongs into the log with a SetDevices: exactly
// then is the entry valid. The server asks this for each of the account's lists whenever it stores
// one, appends an entry or starts, and again after every SetDevices, until none is left.
RoomLogDeviceState_needsList :: proc(
	state: ^RoomLogDeviceState,
	userID: int,
	entries: []DeviceEntry,
) -> bool {
	if userID not_in state.members && userID not_in state.managers {
		return false
	}
	return deviceEntriesAreNews(state.identities[userID], state.devices[userID][:], entries)
}

// The devices of an account that the log shows as counting, without those that the reader knows
// as removed (removed ones in known, the account's merged lists; empty if it knows none). A chain
// key of this version is sealed for these. In ascending order of the device key, in the front of
// buffer; none for an account that is no member.
RoomLogDeviceState_recipients :: proc(
	state: ^RoomLogDeviceState,
	userID: int,
	known: []DeviceEntry,
	buffer: ^[DEVICES_ACTIVE_MAX]DeviceEntry,
) -> []DeviceEntry {
	accountKey, isMember := state.members[userID]
	if !isMember {
		return nil
	}
	count := 0
	for device in activeDevices(accountKey, state.devices[userID][:], buffer) {
		index, found := deviceEntryIndex(known, device.deviceKey)
		if found && known[index].removedAt != 0 {
			continue
		}
		buffer[count] = device
		count += 1
	}
	return buffer[:count]
}

// Whether deviceKey could sign for the account at an epoch, which is the state after the entry of
// that version. A message, an edit and a delete of an epoch count only if its device could. It says
// nothing about whether the account was a member then.
RoomLogDeviceState_mayWriteAt :: proc(
	state: ^RoomLogDeviceState,
	userID: int,
	deviceKey: DevicePublicKeyBytes,
	epoch: int,
) -> bool {
	accountKey, isNamed := state.identities[userID]
	return(
		isNamed &&
		epoch >= 1 &&
		epoch <= state.version &&
		roomLogSpansInclude(state.spans[userID][:], accountKey, deviceKey, epoch) 	)
}

// The same for a device of which the reader has only the tag that a message or edit names
// (MessageSigner_read), because it lacks the lists that say more. False says that no list can
// change anything about it: which devices counts at an epoch is settled with the log's entry.
RoomLogDeviceState_tagMayWriteAt :: proc(
	state: ^RoomLogDeviceState,
	userID: int,
	tag: DeviceTag,
	epoch: int,
) -> bool {
	accountKey, isNamed := state.identities[userID]
	if !isNamed || epoch < 1 || epoch > state.version {
		return false
	}
	spans := state.spans[userID][:]
	if len(spans) == 0 {
		return deviceTag(DevicePublicKeyBytes(accountKey)) == tag
	}
	for span in spans {
		if deviceTag(span.deviceKey) == tag &&
		   roomLogSpansInclude(spans, accountKey, span.deviceKey, epoch) {
			return true
		}
	}
	return false
}

// RoomLogDeviceState_mayWriteAt for a copy of RoomLogDeviceState.spans[userID], which is empty for an
// account of which the log has named no list. The caller has checked the epoch.
roomLogSpansInclude :: proc(
	spans: []RoomLogDeviceSpan,
	accountKey: IdentityPublicKeyBytes,
	deviceKey: DevicePublicKeyBytes,
	epoch: int,
) -> bool {
	if len(spans) == 0 {
		return IdentityPublicKeyBytes(deviceKey) == accountKey
	}
	for span in spans {
		if span.deviceKey == deviceKey &&
		   span.from <= epoch &&
		   (span.until == 0 || epoch < span.until) {
			return true
		}
	}
	return false
}

// Whether a device that the reader knows as removed (known: the account's merged lists) could still
// sign something in this room: the log does not show the removal, and the account is a member or
// manager. While that is so, whoever knows of the removal writes nothing at a later version than
// the one it was at when it heard of it (section 8.1, D34).
RoomLogDeviceState_awaitsRemoval :: proc(
	state: ^RoomLogDeviceState,
	userID: int,
	known: []DeviceEntry,
) -> bool {
	accountKey, isMember := state.members[userID]
	if !isMember {
		isManager: bool
		accountKey, isManager = state.managers[userID]
		if !isManager {
			return false
		}
	}
	for device in known {
		if device.removedAt == 0 {
			continue
		}
		_, active := deviceStatus(accountKey, state.devices[userID][:], device.deviceKey)
		if active {
			return true
		}
	}
	return false
}

// ---------------------------------------------------------------------------------------------
// Internals.

@(private = "file")
RoomLogDeviceBuffers :: struct {
	managers:     [ROOM_LOG_MANAGERS_MAX]RoomLogManager,
	managerLists: [ROOM_LOG_MANAGERS_MAX]DeviceListHash,
}

// After an entry that named a list of the account: ends the spans of devices that may no longer
// sign, and begins those of the ones that may from now on.
@(private = "file")
updateDeviceSpans :: proc(state: ^RoomLogDeviceState, userID: int) {
	accountKey := state.identities[userID]
	devices := state.devices[userID][:]
	if userID not_in state.spans {
		spans := make([dynamic]RoomLogDeviceSpan, state.spans.allocator)
		append(&spans, RoomLogDeviceSpan{deviceKey = DevicePublicKeyBytes(accountKey)})
		state.spans[userID] = spans
	}
	spans := &state.spans[userID]
	for &span in spans {
		if _, active := deviceStatus(accountKey, devices, span.deviceKey);
		   span.until == 0 && !active {
			span.until = state.version
		}
	}
	adding: for device in devices {
		if _, active := deviceStatus(accountKey, devices, device.deviceKey); !active {
			continue
		}
		for span in spans {
			if span.until == 0 && span.deviceKey == device.deviceKey {
				continue adding
			}
		}
		append(spans, RoomLogDeviceSpan{deviceKey = device.deviceKey, from = state.version})
	}
}

// Calls visit for the hash of every list that an entry names, for whoever has to have them before
// the log can be replayed. An entry of format 1 names none, and one that does not decode is left
// to the replay.
roomLogEntryLists :: proc(
	data: []u8,
	userData: rawptr,
	visit: proc(userData: rawptr, hash: DeviceListHash),
) {
	if len(data) == 0 || data[0] != ROOM_LOG_DEVICE_ENTRY_FORMAT {
		return
	}
	buffers := new(RoomLogDeviceBuffers)
	defer free(buffers)
	entry, err := decodeRoomLogDeviceEntry(data, buffers.managers[:], buffers.managerLists[:])
	if err != .None {
		return
	}
	if entry.targetList != {} {
		visit(userData, entry.targetList)
	}
	for hash in entry.managerLists {
		if hash != {} {
			visit(userData, hash)
		}
	}
}

// What of entries goes into one ServerRoomLog, which ends with the entry that brings it over
// ROOM_LOG_PAGE_BYTES: the first count of them, and those of lists that they name, each once. named
// borrows from lists; the caller deletes the array.
roomLogPage :: proc(entries: [][]u8, lists: [][]u8) -> (count: int, named: [dynamic][]u8) {
	Page :: struct {
		lists:  map[DeviceListHash][]u8, // those that no entry has named yet
		named:  [dynamic][]u8,
		length: int,
	}
	page: Page
	defer delete(page.lists)
	for list in lists {
		page.lists[hashDeviceList(list)] = list
	}
	for entry in entries {
		count += 1
		page.length += len(entry)
		roomLogEntryLists(entry, &page, proc(userData: rawptr, hash: DeviceListHash) {
			page := (^Page)(userData)
			if list, found := page.lists[hash]; found {
				append(&page.named, list)
				page.length += len(list)
				delete_key(&page.lists, hash)
			}
		})
		if page.length > ROOM_LOG_PAGE_BYTES {
			break
		}
	}
	return count, page.named
}

// What a list that an entry names says: the entries are owned.
@(private = "file")
NamedDevices :: struct {
	userID:  int,
	entries: []DeviceEntry,
}

@(private = "file")
namedDevicesDelete :: proc(named: [dynamic]NamedDevices) {
	for account in named {
		delete(account.entries)
	}
	delete(named)
}

// named receives the devices of every list that the entry names.
@(private = "file")
validateRoomLogDeviceEntry :: proc(
	state: ^RoomLogDeviceState,
	data: []u8,
	ctx: RoomLogDeviceContext,
	buffers: ^RoomLogDeviceBuffers,
	named: ^[dynamic]NamedDevices,
) -> (
	entry: RoomLogDeviceEntry,
	err: RoomLogError,
) {
	if len(data) > 0 && data[0] == ROOM_LOG_ENTRY_FORMAT {
		if state.hasDeviceEntries {
			return {}, .FormatNotAllowed
		}
		// No list has been named yet, so the account key is every account's only device.
		older := validateRoomLogEntry(
			&state.base,
			data,
			ctx.base,
			buffers.managers[:],
		) or_return
		entry.base = older
		entry.actorDeviceKey = DevicePublicKeyBytes(older.actorIdentityKey)
		return entry, .None
	}
	decoded := decodeRoomLogDeviceEntry(
		data,
		buffers.managers[:],
		buffers.managerLists[:],
	) or_return
	checkRoomLogEntryPosition(&state.base, decoded.base) or_return

	if decoded.actorUserID == 0 {
		#partial switch decoded.action {
		case .Remove, .RemoveManager, .SetDevices:
		case:
			return {}, .Unsigned
		}
		if decoded.actorIdentityKey != {} ||
		   decoded.actorDeviceKey != {} ||
		   decoded.actorLists.count != 0 ||
		   decoded.signature != {} {
			return {}, .MalformedUnsigned
		}
	} else {
		if decoded.action == .SetDevices {
			return {}, .SignedSetDevices
		}
		devices := state.devices[decoded.actorUserID][:]
		if decoded.action == .Create {
			collectNamedDevices(
				ctx,
				decoded.targetUserID,
				decoded.targetIdentityKey,
				decoded.targetList,
				named,
			) or_return
			devices = len(named) > 0 ? named[0].entries : nil
		}
		checkRoomLogDeviceSignature(&decoded, devices, ctx.serverIdentityPublicKey, data) or_return
	}
	checkRoomLogEntryNames(&state.base, decoded.base, ctx.base) or_return
	checkRoomLogEntryRules(&state.base, decoded.base) or_return

	if decoded.action != .Create {
		collectNamedDevices(
			ctx,
			decoded.targetUserID,
			decoded.targetIdentityKey,
			decoded.targetList,
			named,
		) or_return
	}
	if decoded.action == .SetDevices &&
	   !RoomLogDeviceState_needsList(state, decoded.targetUserID, named[0].entries) {
		return {}, .NoDeviceChange
	}
	for manager, index in decoded.settings.managers {
		// The creator's own list is there already, and is the same (checkRoomLogDeviceEntryShape).
		if manager.userID != decoded.targetUserID {
			collectNamedDevices(
				ctx,
				manager.userID,
				manager.identityKey,
				decoded.managerLists[index],
				named,
			) or_return
		}
	}
	return decoded, .None
}

// devices are the merged lists that the log names for the actor before this entry.
//
// UnknownDevice and RemovedDevice come before the signature is checked, so they say only that the
// entry does not count. Anybody can have made it: nobody may take from it that the device signed
// something, or anything about the account.
@(private = "file")
checkRoomLogDeviceSignature :: proc(
	entry: ^RoomLogDeviceEntry,
	devices: []DeviceEntry,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	data: []u8,
) -> RoomLogError {
	accountKey := entry.actorIdentityKey
	if entry.actorLists.count == 0 && IdentityPublicKeyBytes(entry.actorDeviceKey) != accountKey {
		return .NoListAllowed
	}
	known, active := deviceStatus(accountKey, devices, entry.actorDeviceKey)
	if !known {
		return .UnknownDevice
	}
	if !active {
		return .RemovedDevice
	}
	domain := ROOM_LOG_DEVICE_SIGNATURE_DOMAIN
	serverKey := serverIdentityPublicKey
	if !verifyWithDeviceKey(
		entry.actorDeviceKey,
		accountKey,
		entry.actorLists.names[:entry.actorLists.count],
		entry.signature,
		transmute([]u8)domain,
		serverKey[:],
		data[:len(data) - AUTH_SIGNATURE_SIZE],
	) {
		return .BadSignature
	}
	return .None
}

// Looks up the list that an entry names for an account, checks it, and appends its devices. A zero
// hash names none.
@(private = "file")
collectNamedDevices :: proc(
	ctx: RoomLogDeviceContext,
	userID: int,
	accountKey: IdentityPublicKeyBytes,
	hash: DeviceListHash,
	named: ^[dynamic]NamedDevices,
) -> RoomLogError {
	if hash == {} {
		return .None
	}
	if ctx.lookupList == nil {
		return .UnknownList
	}
	data, found := ctx.lookupList(ctx.listUserData, hash)
	if !found {
		return .UnknownList
	}
	buffer: [DEVICES_EVER_MAX]DeviceEntry
	if hashDeviceList(data) != hash {
		return .BadList
	}
	list, err := verifyDeviceList(data, accountKey, buffer[:])
	if err != .None {
		return .BadList
	}
	entries := make([]DeviceEntry, len(list.entries))
	copy(entries, list.entries)
	append(named, NamedDevices{userID = userID, entries = entries})
	return .None
}

// Whether an entry with this action names a list for its target.
@(private = "file")
roomLogActionNamesList :: proc(action: RoomLogAction) -> bool {
	#partial switch action {
	case .Create, .Add, .AddManager, .SetDevices:
		return true
	}
	return false
}

// The structural rules shared by the encoder and the decoder: those of format 1, and format 2's.
@(private = "file")
checkRoomLogDeviceEntryShape :: proc(entry: RoomLogDeviceEntry) -> RoomLogError {
	entry := entry
	if entry.action == .SetDevices && entry.targetList == {} {
		return .BadTargetList
	}
	checkRoomLogEntryShape(entry.base) or_return
	if entry.actorLists.count < 0 ||
	   entry.actorLists.count > DEVICE_LISTS_NAMED_MAX ||
	   !deviceListNamesAreValid(entry.actorLists.names[:entry.actorLists.count]) {
		return .BadListNames
	}
	if entry.targetList != {} && !roomLogActionNamesList(entry.action) {
		return .BadTargetList
	}
	if len(entry.managerLists) != len(entry.settings.managers) &&
	   roomLogActionHasSettings(entry.action) {
		return .BadSettings
	}
	if entry.action == .Create {
		for manager, index in entry.settings.managers {
			if manager.userID == entry.targetUserID &&
			   entry.managerLists[index] != entry.targetList {
				return .BadTargetList
			}
		}
	}
	return .None
}

// Writes the whole entry. out is exactly its size.
@(private = "file")
writeRoomLogDeviceEntry :: proc(entry: RoomLogDeviceEntry, out: []u8) {
	entry := entry
	writer := e2eeWriter(out)
	e2eeWriteU8(&writer, ROOM_LOG_DEVICE_ENTRY_FORMAT)
	e2eeWriteInt(&writer, entry.roomID)
	e2eeWriteInt(&writer, entry.version)
	e2eeWriteBytes(&writer, entry.prevHash[:])
	e2eeWriteU8(&writer, u8(entry.action))
	e2eeWriteInt(&writer, entry.targetUserID)
	e2eeWriteBytes(&writer, entry.targetIdentityKey[:])
	e2eeWriteInt(&writer, entry.actorUserID)
	e2eeWriteBytes(&writer, entry.actorIdentityKey[:])
	e2eeWriteU64(&writer, entry.createdAt)
	e2eeWriteBytes(&writer, entry.actorDeviceKey[:])
	e2eeWriteU8(&writer, u8(entry.actorLists.count))
	for &name in entry.actorLists.names[:entry.actorLists.count] {
		e2eeWriteBytes(&writer, name[:])
	}
	e2eeWriteBytes(&writer, entry.targetList[:])
	if roomLogActionHasSettings(entry.action) {
		e2eeWriteU8(&writer, 1)
		e2eeWriteU8(&writer, u8(entry.settings.access))
		e2eeWriteU8(&writer, u8(entry.settings.historyVisibility))
		e2eeWriteU8(&writer, entry.settings.creatorJoins ? 1 : 0)
		e2eeWriteU16(&writer, u16(len(entry.settings.managers)))
		for manager, index in entry.settings.managers {
			manager := manager
			list := entry.managerLists[index]
			e2eeWriteInt(&writer, manager.userID)
			e2eeWriteBytes(&writer, manager.identityKey[:])
			e2eeWriteBytes(&writer, list[:])
		}
	} else {
		e2eeWriteU8(&writer, 0)
	}
	e2eeWriteBytes(&writer, entry.signature[:])
	assert(writer.offset == len(out), "room log device entry size mismatch")
}
