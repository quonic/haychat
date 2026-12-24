package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:mem"
import "core:strings"

// The moderation log and the bans (protocol 46, #113, common/moderation.odin).
//
// - The log is admins' (Server settings → Admin → Moderation log, after Removed files):
//   State_requestModerationLog asks for a page, newest first, and ServerConnection.moderationLog
//   keeps the pages received, as the removal log does (attachment_moderation.odin). A successful
//   admin request asks for the first page again when the log is loaded.
// - The bans are for admins and holders of BanMembers: State_requestAdminBans asks for all of
//   them, and the Members table shows a banned account's reason, when and by whom
//   (adminBanNote). They are asked for when Server settings opens, when BanMembers is given
//   while it is open, and when an account is banned or unbanned while it is open.
//
// The server checks both rights. What is held goes when the right does.

// ── Transport (network worker) ───────────────────────────────────

ClientServerTransport_translateModerationPacket :: proc(
	transport: ^ClientServerTransport,
	innerPacket: common.Packet,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	#partial switch innerPacket.messageType {
	case .ServerAdminModerationLog:
		payload: common.ServerAdminModerationLogPayload
		valid :=
			cbor.unmarshal(innerPacket.payload, &payload) == nil &&
			payload.beforeId >= 0 &&
			len(payload.entries) <= common.MODERATION_LOG_PAGE_MAX
		for entry, index in payload.entries {
			// Newest first, and older than the cursor.
			valid =
				valid &&
				common.moderationLogEntryIsValid(entry) &&
				(payload.beforeId == 0 || entry.id < payload.beforeId) &&
				(index == 0 || entry.id < payload.entries[index - 1].id)
		}
		if !valid {
			common.ServerAdminModerationLogPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid moderation log payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .ModerationLogReceived,
				serverID = transport.serverID,
				moderationLog = payload,
			},
			true
	case .ServerAdminBans:
		payload: common.ServerAdminBansPayload
		valid :=
			cbor.unmarshal(innerPacket.payload, &payload) == nil &&
			len(payload.bans) <= common.ADMIN_BANS_MAX
		for ban in payload.bans {
			valid = valid && common.adminBanIsValid(ban)
		}
		if !valid {
			common.ServerAdminBansPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(transport, "invalid bans payload"),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .AdminBansReceived,
				serverID = transport.serverID,
				adminBans = payload,
			},
			true
	}
	return {}, false
}

ClientServerTransport_requestModerationLog :: proc(
	transport: ^ClientServerTransport,
	beforeID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminListModerationLog,
		common.ClientAdminListModerationLogPayload{beforeId = beforeID},
	)
}

ClientServerTransport_requestAdminBans :: proc(transport: ^ClientServerTransport) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminListBans,
		common.ClientAdminListBansPayload{},
	)
}

// ── State (UI thread) ────────────────────────────────────────────

ModerationSend :: enum u8 {
	Log,
	Bans,
}

ModerationSendBridge :: #type proc(
	transport: ^ClientServerTransport,
	send: ModerationSend,
	beforeID: int,
) -> bool

// Tests swap this to observe requests without a live session, under adminSendBridgeTestMutex.
moderationSendBridge: ModerationSendBridge = ClientServerTransport_sendModerationRequest

ClientServerTransport_sendModerationRequest :: proc(
	transport: ^ClientServerTransport,
	send: ModerationSend,
	beforeID: int,
) -> bool {
	switch send {
	case .Log:
		return ClientServerTransport_requestModerationLog(transport, beforeID)
	case .Bans:
		return ClientServerTransport_requestAdminBans(transport)
	}
	return false
}

@(private = "file")
State_sendModerationRequest :: proc(
	state: ^State,
	serverID: int,
	send: ModerationSend,
	beforeID := 0,
) -> (
	connection: ^ServerConnection,
	errorMessage: string,
) {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 {
		return nil, "No server transport selected"
	}
	if !State_isServerConnected(state, serverID) {
		return nil, NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	sent := moderationSendBridge(transport, send, beforeID)
	ClientNetworkWorker_unlock(state.networkWorker)
	if !sent {
		return nil,
			send == .Log ? "Failed to ask for the moderation log" : "Failed to ask for the bans"
	}
	return State_serverConnection(state, serverID), ""
}

// Asks for a page of the moderation log: beforeID 0 for the newest page, otherwise the oldest
// entry ID held. The answer arrives as ModerationLogReceived. Returns "" when the request went
// out.
State_requestModerationLog :: proc(state: ^State, serverID: int, beforeID := 0) -> string {
	connection, errorMessage := State_sendModerationRequest(
		state,
		serverID,
		.Log,
		max(beforeID, 0),
	)
	if connection != nil {
		connection.moderationLogPending = true
	}
	return errorMessage
}

// Load more: the page before the oldest entry held. Returns "" when the request went out.
State_requestMoreModerationLog :: proc(state: ^State, serverID: int) -> string {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return NOT_CONNECTED_MESSAGE
	}
	connection := &state.serverConnections[index]
	if len(connection.moderationLog) == 0 || !connection.moderationLogHasMore {
		return State_requestModerationLog(state, serverID)
	}
	oldest := connection.moderationLog[len(connection.moderationLog) - 1].id
	return State_requestModerationLog(state, serverID, oldest)
}

// Asks for the bans. One request at a time: a ban made while an answer is on its way asks again
// once it is there.
State_requestAdminBans :: proc(state: ^State, serverID: int) -> string {
	if index := State_serverConnectionIndex(state^, serverID);
	   index >= 0 && state.serverConnections[index].adminBansPending {
		state.serverConnections[index].adminBansStale = true
		return ""
	}
	connection, errorMessage := State_sendModerationRequest(state, serverID, .Bans)
	if connection != nil {
		connection.adminBansPending = true
		connection.adminBansStale = false
	}
	return errorMessage
}

// ModerationLogReceived: a first page (beforeId 0) replaces the list; a later page adds the
// entries older than the oldest held, so a page boundary neither drops nor repeats one. Takes
// the entries.
State_moderationLogReceived :: proc(
	state: ^State,
	serverID: int,
	page: ^common.ServerAdminModerationLogPayload,
) {
	defer common.ServerAdminModerationLogPayload_deinit(page)
	index := State_serverConnectionIndex(state^, serverID)
	// An answer that comes after the admin role was taken away is not kept.
	if index < 0 || !State_isServerAdmin(state, serverID) {
		return
	}
	connection := &state.serverConnections[index]
	connection.moderationLogPending = false
	if page.beforeId == 0 {
		common.ModerationLogEntries_deinit(&connection.moderationLog)
		connection.moderationLog = page.entries
		page.entries = nil
	} else {
		held := connection.moderationLog[:]
		oldest := len(held) > 0 ? held[len(held) - 1].id : max(int)
		for &entry in page.entries {
			if entry.id < oldest {
				append(&connection.moderationLog, entry)
				oldest = entry.id
				entry = {}
			}
		}
	}
	connection.hasModerationLog = true
	connection.moderationLogHasMore = page.hasMore
}

// AdminBansReceived: replaces the bans held. Takes them.
State_adminBansReceived :: proc(
	state: ^State,
	serverID: int,
	payload: ^common.ServerAdminBansPayload,
) {
	defer common.ServerAdminBansPayload_deinit(payload)
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return
	}
	connection := &state.serverConnections[index]
	connection.adminBansPending = false
	if !State_hasPermission(state, serverID, .BanMembers) {
		return
	}
	common.AdminBans_deinit(&connection.adminBans)
	connection.adminBans = payload.bans
	payload.bans = nil
	if connection.adminBansStale {
		_ = State_requestAdminBans(state, serverID)
	}
}

// The ban of userID on serverID, borrowed; nil when it is not banned or not known.
State_adminBan :: proc(state: ^State, serverID, userID: int) -> ^common.AdminBan {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return nil
	}
	for &ban in state.serverConnections[index].adminBans {
		if ban.userId == userID {
			return &ban
		}
	}
	return nil
}

// Server settings opened on serverID: the log and the bans this account may see, fresh.
State_moderationSettingsOpened :: proc(state: ^State, serverID: int) {
	if !State_isServerConnected(state, serverID) {
		return
	}
	if State_isServerAdmin(state, serverID) {
		_ = State_requestModerationLog(state, serverID)
	}
	if State_hasPermission(state, serverID, .BanMembers) {
		_ = State_requestAdminBans(state, serverID)
	}
}

// ServerUserUpdated may have banned or unbanned someone: the bans on screen are asked for again.
State_moderationBanChanged :: proc(state: ^State, serverID: int) {
	form := &state.serverSettings
	if form.open &&
	   form.serverID == serverID &&
	   State_hasPermission(state, serverID, .BanMembers) {
		_ = State_requestAdminBans(state, serverID)
	}
}

// ServerAdminActionResult: whatever this account did is in the log now, so a log that is loaded
// is asked for again.
State_moderationActionApplied :: proc(state: ^State, serverID: int) {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 ||
	   !state.serverConnections[index].hasModerationLog ||
	   !State_isServerAdmin(state, serverID) {
		return
	}
	_ = State_requestModerationLog(state, serverID)
}

// ServerAccountUpdated: what this account may no longer see goes, and the bans are asked for
// when it was handed BanMembers with Server settings open.
State_moderationAccountUpdated :: proc(state: ^State, serverID: int, hadBan: bool) {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return
	}
	connection := &state.serverConnections[index]
	if !State_isServerAdmin(state, serverID) {
		common.ModerationLogEntries_deinit(&connection.moderationLog)
		connection.hasModerationLog = false
		connection.moderationLogHasMore = false
		connection.moderationLogPending = false
	}
	switch hasBan := State_hasPermission(state, serverID, .BanMembers); {
	case !hasBan:
		common.AdminBans_deinit(&connection.adminBans)
	case !hadBan:
		State_moderationBanChanged(state, serverID)
	}
}

// ── View model ────────────────────────────────────────────────────

// "Banned 2026-12-24 10:00 UTC by mira: spam", or "" while the ban's details are not known. A
// ban made in SQL, or before the server kept the log, names nobody.
adminBanNote :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> string {
	ban := State_adminBan(state, serverID, userID)
	if ban == nil {
		return ""
	}
	builder := strings.builder_make(allocator)
	strings.write_string(&builder, "Banned")
	if len(ban.bannedAt) > 0 {
		fmt.sbprintf(&builder, " %s", attachmentRemovalTimeText(ban.bannedAt))
	}
	if ban.bannedByUserId > 0 {
		name := moderationAccountName(
			state,
			serverID,
			ban.bannedByUserId,
			ban.bannedByName,
			context.temp_allocator,
		)
		fmt.sbprintf(&builder, " by %s", name)
	}
	if len(ban.reason) > 0 {
		fmt.sbprintf(&builder, ": %s", ban.reason)
	} else {
		strings.write_string(&builder, ", without a reason")
	}
	return strings.to_string(builder)
}

// One entry of the log as it is drawn: what happened in one sentence, and the lines under it.
ModerationLogRow :: struct {
	id:      int,
	time:    string,
	title:   string,
	details: []string,
}

ModerationLogView :: struct {
	loaded:  bool,
	pending: bool,
	hasMore: bool,
	rows:    []ModerationLogRow,
}

// An account by the name it had then, with today's name when that is another one.
@(private = "file")
moderationAccountName :: proc(
	state: ^State,
	serverID, userID: int,
	name: string,
	allocator := context.temp_allocator,
) -> string {
	then := userLabel(name, userID, allocator)
	user, known := State_directoryUser(state, serverID, userID)
	if !known || len(user.nickname) == 0 || user.nickname == name || len(name) == 0 {
		return then
	}
	return fmt.aprintf("%s (now %s)", then, user.nickname, allocator = allocator)
}

// Who did it, at the start of a sentence.
@(private = "file")
moderationActorName :: proc(
	state: ^State,
	serverID: int,
	entry: common.ModerationLogEntry,
	allocator := context.temp_allocator,
) -> string {
	switch entry.actorUserId {
	case 0:
		return "An operator"
	case State_selfUserID(state, serverID):
		return "You"
	}
	return moderationAccountName(state, serverID, entry.actorUserId, entry.actorName, allocator)
}

// What happened, in one sentence.
moderationLogTitle :: proc(
	actor, target: string,
	entry: common.ModerationLogEntry,
	allocator := context.temp_allocator,
) -> string {
	text :: proc(allocator: mem.Allocator, format: string, args: ..any) -> string {
		return fmt.aprintf(format, ..args, allocator = allocator)
	}
	switch entry.action {
	case .GrantAdmin:
		return text(allocator, "%s made %s an admin", actor, target)
	case .RevokeAdmin:
		return text(allocator, "%s took the admin role from %s", actor, target)
	case .Rename:
		if len(entry.newName) > 0 {
			return text(allocator, "%s renamed %s to %s", actor, target, entry.newName)
		}
		verb := entry.nameLocked ? "locked" : "unlocked"
		return text(allocator, "%s %s the name of %s", actor, verb, target)
	case .Kick:
		return text(allocator, "%s kicked %s", actor, target)
	case .Ban:
		return text(allocator, "%s banned %s", actor, target)
	case .Unban:
		return text(allocator, "%s unbanned %s", actor, target)
	case .Restrict:
		return text(allocator, "%s restricted %s", actor, target)
	case .Unrestrict:
		return text(allocator, "%s lifted the restriction on %s", actor, target)
	case .CreateRole:
		return text(allocator, "%s created the role %s", actor, entry.roleName)
	case .EditRole:
		return text(allocator, "%s edited the role %s", actor, entry.roleName)
	case .DeleteRole:
		return text(allocator, "%s deleted the role %s", actor, entry.roleName)
	case .MoveRole:
		return text(
			allocator,
			"%s moved the role %s from place %d to place %d",
			actor,
			entry.roleName,
			entry.placeBefore,
			entry.placeAfter,
		)
	case .SetRoles:
		return text(allocator, "%s changed the roles of %s", actor, target)
	case .Unknown:
	}
	// A newer server's action.
	return text(allocator, "%s did something this version of HayChat cannot show", actor)
}

// The lines under it: what changed, and the reason.
@(private = "file")
moderationLogDetails :: proc(
	entry: common.ModerationLogEntry,
	allocator := context.temp_allocator,
) -> []string {
	details := make([dynamic]string, 0, 4, allocator)
	line :: proc(details: ^[dynamic]string, label, text: string) {
		append(details, fmt.aprintf("%s: %s", label, text, allocator = details.allocator))
	}
	added := entry.permissionsAfter - entry.permissionsBefore
	removed := entry.permissionsBefore - entry.permissionsAfter
	#partial switch entry.action {
	case .Rename:
		if len(entry.newName) > 0 {
			append(&details, entry.nameLocked ? "The name is locked." : "The name is not locked.")
		}
	case .CreateRole:
		line(
			&details,
			"Permissions",
			serverPermissionsSummary(entry.permissionsAfter, false, allocator),
		)
	case .DeleteRole:
		line(
			&details,
			"Permissions",
			serverPermissionsSummary(entry.permissionsBefore, false, allocator),
		)
	case .EditRole, .SetRoles, .GrantAdmin, .RevokeAdmin:
		if entry.action == .EditRole && len(entry.newName) > 0 {
			line(&details, "New name", entry.newName)
		}
		if len(entry.rolesAdded) > 0 {
			line(&details, "Given", entry.rolesAdded)
		}
		if len(entry.rolesRemoved) > 0 {
			line(&details, "Taken away", entry.rolesRemoved)
		}
		if entry.action == .GrantAdmin || entry.action == .RevokeAdmin {
			// Every permission, or all but those of its other roles: the title says enough.
			break
		}
		if added != {} {
			line(
				&details,
				"Permissions added",
				serverPermissionsSummary(added, false, allocator),
			)
		}
		if removed != {} {
			line(
				&details,
				"Permissions removed",
				serverPermissionsSummary(removed, false, allocator),
			)
		}
	}
	if len(entry.reason) > 0 {
		line(&details, "Reason", entry.reason)
	}
	if len(entry.roomsFailed) > 0 {
		// Who banned the account may be no admin, and was told that an admin has to look.
		line(&details, "Encrypted rooms that still listed them", entry.roomsFailed)
		append(&details, "Ban them again to take them out of these rooms.")
	}
	return details[:]
}

// The log pages held. The strings are in allocator.
buildModerationLogView :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> (
	view: ModerationLogView,
) {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return
	}
	connection := &state.serverConnections[index]
	view.loaded = connection.hasModerationLog
	view.pending = connection.moderationLogPending
	view.hasMore = connection.moderationLogHasMore
	rows := make([]ModerationLogRow, len(connection.moderationLog), allocator)
	for entry, entryIndex in connection.moderationLog {
		target := ""
		if entry.targetUserId > 0 {
			target = userLabel(entry.targetName, entry.targetUserId, allocator)
			// Its new name is in the sentence already.
			user, known := State_directoryUser(state, serverID, entry.targetUserId)
			if !(known && entry.action == .Rename && user.nickname == entry.newName) {
				target = moderationAccountName(
					state,
					serverID,
					entry.targetUserId,
					entry.targetName,
					allocator,
				)
			}
		}
		rows[entryIndex] = ModerationLogRow {
			id      = entry.id,
			time    = attachmentRemovalTimeText(entry.createdAt, allocator),
			title   = moderationLogTitle(
				moderationActorName(state, serverID, entry, allocator),
				target,
				entry,
				allocator,
			),
			details = moderationLogDetails(entry, allocator),
		}
	}
	view.rows = rows
	return
}
