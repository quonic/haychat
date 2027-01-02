package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:mem"
import "core:strings"

// The moderation log and the bans (protocol 47, #113, common/moderation.odin).
//
// - The log is admins' (Server settings → Admin → Moderation log, after Removed files):
//   State_requestModerationLog asks for a page, newest first, and ServerConnection.moderationLog
//   keeps the pages received, as the removal log does (attachment_moderation.odin). A successful
//   admin request asks for the first page again when the log is loaded.
//   ServerConnection.moderationLogFilter (#303) says whose entries: everybody's, or what was
//   done to one account or by it, picked with a search over the directory. Every request carries
//   it, a change drops the pages held, and an answer for another filter is dropped too.
// - The bans are for admins and holders of BanMembers: State_requestAdminBans asks for all of
//   them, page after page (#303), and the Members table shows a banned account's reason, when
//   and by whom (adminBanNote). They are asked for when Server settings opens, when BanMembers
//   is given while it is open, when an account is banned or unbanned while it is open, and when
//   the connection is back with it open. Only the page asked for last is taken, and a run ends
//   after ADMIN_BANS_PAGES_MAX of them, whatever the server says: what this client asks for and
//   holds is its own decision. The table then says that the list is cut (adminBansCutNote).
//
// The server checks both rights. What is held goes when the right does.

// How many pages of bans one run asks for: 10,000 bans from a server that fills its pages.
ADMIN_BANS_PAGES_MAX :: 20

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
			common.moderationLogFilterIsValid(payload.filter) &&
			len(payload.entries) <= common.MODERATION_LOG_PAGE_MAX
		for entry, index in payload.entries {
			// Newest first, and older than the cursor.
			valid =
				valid &&
				common.moderationLogEntryIsValid(entry) &&
				common.moderationLogFilterMatches(payload.filter, entry) &&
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
			payload.beforeId >= 0 &&
			len(payload.bans) <= common.ADMIN_BANS_PAGE_MAX &&
			// The next page starts after this one's last ban.
			(len(payload.bans) > 0 || !payload.hasMore)
		for ban, index in payload.bans {
			valid =
				valid &&
				common.adminBanIsValid(ban) &&
				(payload.beforeId == 0 || ban.userId < payload.beforeId) &&
				(index == 0 || ban.userId < payload.bans[index - 1].userId)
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
	filter: common.ModerationLogFilter,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminListModerationLog,
		common.ClientAdminListModerationLogPayload{beforeId = beforeID, filter = filter},
	)
}

ClientServerTransport_requestAdminBans :: proc(
	transport: ^ClientServerTransport,
	beforeID: int,
) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminListBans,
		common.ClientAdminListBansPayload{beforeId = beforeID},
	)
}

// ── State (UI thread) ────────────────────────────────────────────

ModerationSend :: enum u8 {
	Log,
	Bans,
	NewAccounts, // Protocol 62 (replace_account.odin)
}

ModerationSendBridge :: #type proc(
	transport: ^ClientServerTransport,
	send: ModerationSend,
	beforeID: int,
	filter: common.ModerationLogFilter,
) -> bool

// Tests swap this to observe requests without a live session, under adminSendBridgeTestMutex.
moderationSendBridge: ModerationSendBridge = ClientServerTransport_sendModerationRequest

ClientServerTransport_sendModerationRequest :: proc(
	transport: ^ClientServerTransport,
	send: ModerationSend,
	beforeID: int,
	filter: common.ModerationLogFilter,
) -> bool {
	switch send {
	case .Log:
		return ClientServerTransport_requestModerationLog(transport, beforeID, filter)
	case .Bans:
		return ClientServerTransport_requestAdminBans(transport, beforeID)
	case .NewAccounts:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientAdminListNewAccounts,
			common.ClientAdminListNewAccountsPayload{},
		)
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
	connection = State_serverConnection(state, serverID)
	filter := send == .Log ? connection.moderationLogFilter : {}
	ClientNetworkWorker_lock(state.networkWorker)
	sent := moderationSendBridge(transport, send, beforeID, filter)
	ClientNetworkWorker_unlock(state.networkWorker)
	if !sent {
		switch send {
		case .Log:
			return nil, "Failed to ask for the moderation log"
		case .Bans:
			return nil, "Failed to ask for the bans"
		case .NewAccounts:
			return nil, "Failed to ask for the newest accounts"
		}
	}
	return connection, ""
}

// Asks for a page of the moderation log, of the entries that pass the filter set: beforeID 0 for
// the newest page, otherwise the oldest entry ID held. The answer arrives as
// ModerationLogReceived. Returns "" when the request went out.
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

// Asks when the newest accounts were made (protocol 62). The answer is NewAccountsReceived.
State_requestNewAccounts :: proc(state: ^State, serverID: int) -> string {
	_, errorMessage := State_sendModerationRequest(state, serverID, .NewAccounts)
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

// Whose entries the log shows from now on ({}: everybody's). The pages held are of the filter
// before and go; the caller asks for the new ones.
State_setModerationLogFilter :: proc(
	state: ^State,
	serverID: int,
	filter: common.ModerationLogFilter,
) {
	connection := State_serverConnection(state, serverID)
	if connection.moderationLogFilter == filter {
		return
	}
	ServerConnection_dropModerationLog(connection)
	connection.moderationLogFilter = filter
}

@(private = "file")
ServerConnection_dropModerationLog :: proc(connection: ^ServerConnection) {
	common.ModerationLogEntries_deinit(&connection.moderationLog)
	connection.hasModerationLog = false
	connection.moderationLogHasMore = false
	connection.moderationLogPending = false
	connection.moderationLogFilter = {}
}

// Asks for the bans from the first page on; State_adminBansReceived asks for the pages after it.
// Once at a time: a ban made while the pages are coming asks again after the last one.
//
// After a refusal, which may have been of something else, an answer of the run before can still
// come. Its cursor differs from the new run's and it is dropped, except that of another first
// page: it is taken for the new one's although it may be older than the ban this is asked for,
// so the bans are asked for once more after it.
State_requestAdminBans :: proc(state: ^State, serverID: int) -> string {
	olderFirstPage := false
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		connection := &state.serverConnections[index]
		if connection.adminBansPending {
			connection.adminBansStale = true
			return ""
		}
		olderFirstPage = connection.adminBansPages > 0 && connection.adminBansCursor == 0
	}
	connection, errorMessage := State_sendModerationRequest(state, serverID, .Bans)
	if connection != nil {
		connection.adminBansPending = true
		connection.adminBansPages = 1
		connection.adminBansCursor = 0
		connection.adminBansStale = olderFirstPage
	}
	return errorMessage
}

// No page is waited for any more: one that still comes is dropped.
ServerConnection_endAdminBansRun :: proc(connection: ^ServerConnection) {
	connection.adminBansPending = false
	connection.adminBansPages = 0
	connection.adminBansCursor = 0
	connection.adminBansStale = false
}

// ModerationLogReceived: a first page (beforeId 0) replaces the list; a later page adds the
// entries older than the oldest held, so a page boundary neither drops nor repeats one. A page
// of a filter that was changed since is dropped: the one asked for after it follows. Takes the
// entries.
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
	if page.filter != connection.moderationLogFilter {
		return
	}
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

// AdminBansReceived: the page asked for last, which replaces the bans held of the accounts it
// covers: from its cursor to its last ban, or to the end when no page follows. So the bans of the
// other pages stay on screen while they are asked for again. Asks for the page after it, up to
// ADMIN_BANS_PAGES_MAX; bans beyond that are not held either, those of an earlier run included.
// Any other page is dropped. Takes the bans.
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
	if connection.adminBansPages == 0 || payload.beforeId != connection.adminBansCursor {
		return
	}
	if !State_hasPermission(state, serverID, .BanMembers) {
		ServerConnection_endAdminBansRun(connection)
		return
	}
	last := payload.hasMore ? payload.bans[len(payload.bans) - 1].userId : 0
	cut := last > 0 && connection.adminBansPages >= ADMIN_BANS_PAGES_MAX
	bans := make([dynamic]common.AdminBan, 0, len(connection.adminBans) + len(payload.bans))
	for &ban in connection.adminBans {
		if payload.beforeId > 0 && ban.userId >= payload.beforeId {
			append(&bans, ban)
			ban = {}
		}
	}
	append(&bans, ..payload.bans[:])
	clear(&payload.bans)
	for &ban in connection.adminBans {
		if ban.userId > 0 && ban.userId < last && !cut {
			append(&bans, ban)
			ban = {}
		}
	}
	common.AdminBans_deinit(&connection.adminBans)
	connection.adminBans = bans
	if last == 0 || cut {
		connection.adminBansCut = cut
	} else {
		if next, _ := State_sendModerationRequest(state, serverID, .Bans, last); next != nil {
			connection.adminBansPending = true
			connection.adminBansPages += 1
			connection.adminBansCursor = last
			return
		}
		// It could not be sent, so the connection is going. The bans below the cursor stay as
		// they were until the next run, which starts when the connection is back at the latest.
	}
	stale := connection.adminBansStale
	ServerConnection_endAdminBansRun(connection)
	if stale {
		_ = State_requestAdminBans(state, serverID)
	}
}

// A request was refused, and the error does not say which: Refresh works again, and the next ban
// asks for the bans. Until then an answer that was on its way all the same is taken when it
// arrives, and the run of the bans goes on.
State_moderationProtocolError :: proc(state: ^State, serverID: int) {
	index := State_serverConnectionIndex(state^, serverID)
	if index >= 0 {
		state.serverConnections[index].moderationLogPending = false
		state.serverConnections[index].adminBansPending = false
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
		State_setModerationLogFilter(state, serverID, {})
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

// ServerAccountUpdated, or a new session (hadBan false): what this account may no longer see goes,
// and the bans are asked for when it was handed BanMembers with Server settings open.
State_moderationAccountUpdated :: proc(state: ^State, serverID: int, hadBan: bool) {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return
	}
	connection := &state.serverConnections[index]
	if !State_isServerAdmin(state, serverID) {
		ServerConnection_dropModerationLog(connection)
	}
	switch hasBan := State_hasPermission(state, serverID, .BanMembers); {
	case !hasBan:
		common.AdminBans_deinit(&connection.adminBans)
		ServerConnection_endAdminBansRun(connection)
		connection.adminBansCut = false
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

// Why some banned accounts of the Members table have no adminBanNote, or "" when every ban is
// held. The pages start with the newest accounts.
adminBansCutNote :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> string {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 || !state.serverConnections[index].adminBansCut {
		return ""
	}
	return fmt.aprintf(
		"This server has more bans than HayChat loads (%d). Older banned accounts are listed " +
		"without the date, the name and the reason.",
		len(state.serverConnections[index].adminBans),
		allocator = allocator,
	)
}

// One entry of the log as it is drawn: what happened in one sentence, and the lines under it.
ModerationLogRow :: struct {
	id:      int,
	time:    string,
	title:   string,
	details: []string,
}

// Which of a person's entries the log shows.
ModerationLogSide :: enum u8 {
	About, // What was done to them
	By, // What they did
}

ModerationLogView :: struct {
	loaded:     bool,
	pending:    bool,
	hasMore:    bool,
	rows:       []ModerationLogRow,
	// Why there are no rows, or "".
	emptyNote:  string,
	// The accounts that the search finds, by name (id the account), and a note about them. None
	// while the search is empty or a person is picked.
	people:     []AdminInviteChoice,
	peopleNote: string,
	// The person the log is about, 0 for everybody, with the sentence that says so.
	personID:   int,
	filterText: string,
	sides:      []AdminInviteChoice, // id is the ModerationLogSide
}

// An account by the name it had then, with today's name when that is another one, for a sentence
// (common.nameInText).
@(private = "file")
moderationAccountName :: proc(
	state: ^State,
	serverID, userID: int,
	name: string,
	allocator := context.temp_allocator,
) -> string {
	then := common.nameInText(userLabel(name, userID, allocator), allocator)
	user, known := State_directoryUser(state, serverID, userID)
	if !known || len(user.nickname) == 0 || user.nickname == name || len(name) == 0 {
		return then
	}
	return fmt.aprintf(
		"%s (now %s)",
		then,
		common.nameInText(user.nickname),
		allocator = allocator,
	)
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

// What happened, in one sentence. actor and target are ready for it (moderationAccountName).
moderationLogTitle :: proc(
	actor, target: string,
	entry: common.ModerationLogEntry,
	allocator := context.temp_allocator,
) -> string {
	text :: proc(allocator: mem.Allocator, format: string, args: ..any) -> string {
		return fmt.aprintf(format, ..args, allocator = allocator)
	}
	newName, roleName := common.nameInText(entry.newName), common.nameInText(entry.roleName)
	switch entry.action {
	case .GrantAdmin:
		return text(allocator, "%s made %s an admin", actor, target)
	case .RevokeAdmin:
		return text(allocator, "%s took the admin role from %s", actor, target)
	case .Rename:
		if len(entry.newName) > 0 {
			return text(allocator, "%s renamed %s to %s", actor, target, newName)
		}
		verb := entry.nameLocked ? "locked" : "unlocked"
		return text(allocator, "%s %s the name of %s", actor, verb, target)
	case .Kick:
		return text(allocator, "%s kicked %s", actor, target)
	case .StopVideo:
		return text(allocator, "%s stopped the video of %s", actor, target)
	case .Ban:
		return text(allocator, "%s banned %s", actor, target)
	case .Unban:
		return text(allocator, "%s unbanned %s", actor, target)
	case .Restrict:
		return text(allocator, "%s restricted %s", actor, target)
	case .Unrestrict:
		return text(allocator, "%s lifted the restriction on %s", actor, target)
	case .CreateRole:
		return text(allocator, "%s created the role %s", actor, roleName)
	case .EditRole:
		return text(allocator, "%s edited the role %s", actor, roleName)
	case .DeleteRole:
		return text(allocator, "%s deleted the role %s", actor, roleName)
	case .MoveRole:
		return text(
			allocator,
			"%s moved the role %s from place %d to place %d",
			actor,
			roleName,
			entry.placeBefore,
			entry.placeAfter,
		)
	case .SetRoles:
		return text(allocator, "%s changed the roles of %s", actor, target)
	case .InviteRoles:
		return text(allocator, "%s gave %s roles with an invite code", actor, target)
	case .ReplaceAccount:
		return text(
			allocator,
			"%s put the new account %s in the place of %s",
			actor,
			common.nameInText(userLabel(entry.newUserName, entry.newUserId)),
			target,
		)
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
	case .ReplaceAccount:
		append(&details, "The old account is banned.")
		if len(entry.newName) > 0 {
			line(&details, "The old account is called", common.nameInText(entry.newName))
		}
		if len(entry.rolesAdded) > 0 {
			line(&details, "Given", common.nameInText(entry.rolesAdded))
		}
		if entry.roomsAdded > 0 {
			line(&details, "Rooms", fmt.tprint(entry.roomsAdded))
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
	case .EditRole, .SetRoles, .InviteRoles, .GrantAdmin, .RevokeAdmin:
		if entry.action == .EditRole && len(entry.newName) > 0 {
			line(&details, "New name", common.nameInText(entry.newName))
		}
		if len(entry.rolesAdded) > 0 {
			line(&details, "Given", common.nameInText(entry.rolesAdded))
		}
		if len(entry.rolesRemoved) > 0 {
			line(&details, "Taken away", common.nameInText(entry.rolesRemoved))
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
		rooms := common.nameInText(entry.roomsFailed)
		line(&details, "Encrypted rooms that still listed them", rooms)
		append(&details, "Ban them again to take them out of these rooms.")
	}
	return details[:]
}

// Whom the log is about, and what the search finds. Everything is in allocator or borrowed from
// State.
@(private = "file")
buildModerationLogFilterView :: proc(
	state: ^State,
	serverID: int,
	filter: common.ModerationLogFilter,
	view: ^ModerationLogView,
	allocator := context.temp_allocator,
) {
	nameOf :: proc(state: ^State, serverID, userID: int, allocator: mem.Allocator) -> string {
		user, _ := State_directoryUser(state, serverID, userID)
		return common.nameInText(userLabel(user.nickname, userID, allocator), allocator)
	}
	if filter != {} {
		view.personID = filter.targetUserId > 0 ? filter.targetUserId : filter.actorUserId
		target := nameOf(state, serverID, filter.targetUserId, allocator)
		actor := nameOf(state, serverID, filter.actorUserId, allocator)
		what: string
		switch {
		case filter.actorUserId == 0:
			what = fmt.aprintf("was done to %s", target, allocator = allocator)
		case filter.targetUserId == 0:
			what = fmt.aprintf("was done by %s", actor, allocator = allocator)
		case:
			what = fmt.aprintf("was done to %s by %s", target, actor, allocator = allocator)
		}
		view.filterText = fmt.aprintf("Only what %s.", what, allocator = allocator)
		view.emptyNote = fmt.aprintf("Nothing %s.", what, allocator = allocator)
		// One of the two buttons is pressed; both sides at once is no choice of the screen's.
		view.sides = make([]AdminInviteChoice, len(ModerationLogSide), allocator)
		for side in ModerationLogSide {
			view.sides[int(side)] = {
				id      = int(side),
				label   = side == .About ? "What was done to them" : "What they did",
				checked = side == .About ? filter.targetUserId > 0 : filter.actorUserId > 0,
				enabled = true,
			}
		}
		return
	}
	view.emptyNote = "Nothing has been done yet."
	form := &state.serverSettings
	if !form.open ||
	   form.serverID != serverID ||
	   len(strings.trim_space(string(form.moderationSearch[:]))) == 0 {
		return
	}
	directory: []common.UserSummary
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		directory = state.serverDirectCaches[index].users[:]
	}
	page := buildAdminMemberPage(
		directory,
		{search = form.moderationSearch},
		nil,
		nil,
		allocator,
	)
	view.people = make([]AdminInviteChoice, len(page.users), allocator)
	for user, index in page.users {
		view.people[index] = {
			id      = user.id,
			label   = userLabel(user.nickname, user.id, allocator),
			enabled = true,
		}
	}
	if page.matches == 0 {
		view.peopleNote = "No account matches."
	} else if page.matches > len(page.users) {
		view.peopleNote = fmt.aprintf(
			"%d of %d accounts that match: type more of the name.",
			len(page.users),
			page.matches,
			allocator = allocator,
		)
	}
}

// The log pages held, and the filter they are of. The strings are in allocator.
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
	buildModerationLogFilterView(state, serverID, connection.moderationLogFilter, &view, allocator)
	rows := make([]ModerationLogRow, len(connection.moderationLog), allocator)
	for entry, entryIndex in connection.moderationLog {
		target := ""
		if entry.targetUserId > 0 {
			target = common.nameInText(
				userLabel(entry.targetName, entry.targetUserId, allocator),
				allocator,
			)
			// Its new name is in the sentence already.
			user, known := State_directoryUser(state, serverID, entry.targetUserId)
			renames := entry.action == .Rename || entry.action == .ReplaceAccount
			if !(known && renames && user.nickname == entry.newName) {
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
