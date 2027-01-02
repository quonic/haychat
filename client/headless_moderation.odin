package client

import "../common"
import "core:strings"

// The moderation log and the bans in the headless harness (protocol 47, #113, moderation.odin):
//
// - moderation-log [BEFORE_ID] [about=USER_ID] [by=USER_ID] (admins): a page of the log, or of
//   what was done to an account or by one (#303), answered by moderation_log.
// - admin-bans (ban-members): the bans, answered by one admin_bans for every page.
// - admin-new-accounts (admins): when the newest accounts were made, answered by
//   admin_new_accounts; admin-replace-account (admins, protocol 62, #467): a new account in the
//   place of an old one, or what it would change, answered by admin_replaced_account.
//
// Like the other admin commands, the harness checks nothing the server checks, so an agent can
// see the server refuse (protocol_error).

HEADLESS_MODERATION_ACTION_NAMES := [common.ModerationAction]string {
	.Unknown     = "unknown",
	.GrantAdmin  = "grant-admin",
	.RevokeAdmin = "revoke-admin",
	.Rename      = "rename",
	.Kick        = "kick",
	.Ban         = "ban",
	.Unban       = "unban",
	.Restrict    = "restrict",
	.Unrestrict  = "unrestrict",
	.CreateRole  = "create-role",
	.EditRole    = "edit-role",
	.DeleteRole  = "delete-role",
	.MoveRole    = "move-role",
	.SetRoles    = "set-roles",
	.InviteRoles = "invite-roles",
	.StopVideo   = "stop-video",
	.ReplaceAccount = "replace-account",
}

// One entry; actorID 0 for an operator (SQL). What an action does not have is 0, "", false or
// an empty list. The permissions are HEADLESS_PERMISSION_NAMES.
HeadlessModerationEntryJSON :: struct {
	id:                int,
	action:            string,
	createdAt:         string,
	actorID:           int,
	actorName:         string,
	targetID:          int,
	targetName:        string,
	roleID:            int,
	roleName:          string,
	newName:           string,
	nameLocked:        bool,
	reason:            string,
	permissionsBefore: []string,
	permissionsAfter:  []string,
	rolesAdded:        string,
	rolesRemoved:      string,
	placeBefore:       int,
	placeAfter:        int,
	roomsFailed:       string,
	newID:             int,
	newUserName:       string,
	roomsAdded:        int,
}

// moderation_log: a page of the log, newest first; beforeID the cursor it answers (0 for the
// newest page), aboutID and byID the accounts asked for (0 for anybody), and hasMore whether
// older entries follow.
HeadlessModerationLogJSON :: struct {
	event:    string,
	serverID: int,
	beforeID: int,
	aboutID:  int,
	byID:     int,
	hasMore:  bool,
	entries:  []HeadlessModerationEntryJSON,
}

// One ban; bannedByID 0 and bannedByName "" for one made in SQL or before the log.
HeadlessAdminBanJSON :: struct {
	userID:       int,
	reason:       string,
	bannedAt:     string,
	bannedByID:   int,
	bannedByName: string,
}

// admin_bans: a page of the banned accounts this one may see, the highest account ID first;
// hasMore says that another one follows by itself, with the last userID as its beforeID.
HeadlessAdminBansJSON :: struct {
	event:    string,
	serverID: int,
	beforeID: int,
	hasMore:  bool,
	bans:     []HeadlessAdminBanJSON,
}

// admin_new_accounts: newest first, without those from before the server kept the time.
HeadlessAdminNewAccountsJSON :: struct {
	event:    string,
	serverID: int,
	accounts: []HeadlessAdminNewAccountJSON,
}

HeadlessAdminNewAccountJSON :: struct {
	userID:    int,
	createdAt: string,
}

// admin_replaced_account: what the change did, or (confirmed false) would do. encryptedRooms are
// those that somebody has to add the new account to.
HeadlessAdminReplacedAccountJSON :: struct {
	event:             string,
	serverID:          int,
	oldID:             int,
	newID:             int,
	confirmed:         bool,
	name:              string,
	oldName:           string,
	roleIDs:           []int,
	becomesAdmin:      bool,
	restricted:        bool,
	restrictedChanged: bool,
	roomsAdded:        int,
	wasBanned:         bool,
	inviteCodes:       int,
	encryptedRooms:    []HeadlessReplacedAccountRoomJSON,
	failedRoomIDs:     []int,
}

HeadlessReplacedAccountRoomJSON :: struct {
	roomID:        int,
	name:          string,
	managerIDs:    []int,
	membersCanAdd: bool,
	youCanAdd:     bool,
}

HeadlessModerationRequestJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
}

// A newer server's action is "unknown".
headlessModerationActionName :: proc(action: common.ModerationAction) -> string {
	if int(action) >= len(common.ModerationAction) {
		return HEADLESS_MODERATION_ACTION_NAMES[.Unknown]
	}
	return HEADLESS_MODERATION_ACTION_NAMES[action]
}

// The events' lines; ok false for other kinds.
headlessRenderModerationEvent :: proc(
	event: ^ClientTransportRuntimeEvent,
	allocator := context.allocator,
) -> (
	line: string,
	kind: HeadlessEventKind,
	ok: bool,
) {
	#partial switch event.kind {
	case .ModerationLogReceived:
		kind = .ModerationLog
		page := &event.moderationLog
		entries := make([]HeadlessModerationEntryJSON, len(page.entries), context.temp_allocator)
		for entry, index in page.entries {
			entries[index] = {
				id                = entry.id,
				action            = headlessModerationActionName(entry.action),
				createdAt         = entry.createdAt,
				actorID           = entry.actorUserId,
				actorName         = entry.actorName,
				targetID          = entry.targetUserId,
				targetName        = entry.targetName,
				roleID            = entry.roleId,
				roleName          = entry.roleName,
				newName           = entry.newName,
				nameLocked        = entry.nameLocked,
				reason            = entry.reason,
				permissionsBefore = headlessPermissionNames(entry.permissionsBefore),
				permissionsAfter  = headlessPermissionNames(entry.permissionsAfter),
				rolesAdded        = entry.rolesAdded,
				rolesRemoved      = entry.rolesRemoved,
				placeBefore       = entry.placeBefore,
				placeAfter        = entry.placeAfter,
				roomsFailed       = entry.roomsFailed,
				newID             = entry.newUserId,
				newUserName       = entry.newUserName,
				roomsAdded        = entry.roomsAdded,
			}
		}
		line = headlessMarshal(
			HeadlessModerationLogJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				beforeID = page.beforeId,
				aboutID = page.filter.targetUserId,
				byID = page.filter.actorUserId,
				hasMore = page.hasMore,
				entries = entries,
			},
			allocator,
		)
		return line, kind, true
	case .AdminBansReceived:
		kind = .AdminBans
		bans := make([]HeadlessAdminBanJSON, len(event.adminBans.bans), context.temp_allocator)
		for ban, index in event.adminBans.bans {
			bans[index] = {
				userID       = ban.userId,
				reason       = ban.reason,
				bannedAt     = ban.bannedAt,
				bannedByID   = ban.bannedByUserId,
				bannedByName = ban.bannedByName,
			}
		}
		line = headlessMarshal(
			HeadlessAdminBansJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				beforeID = event.adminBans.beforeId,
				hasMore = event.adminBans.hasMore,
				bans = bans,
			},
			allocator,
		)
		return line, kind, true
	case .NewAccountsReceived:
		kind = .AdminNewAccounts
		accounts := make(
			[]HeadlessAdminNewAccountJSON,
			len(event.newAccounts),
			context.temp_allocator,
		)
		for account, index in event.newAccounts {
			accounts[index] = {
				userID    = account.userId,
				createdAt = account.createdAt,
			}
		}
		line = headlessMarshal(
			HeadlessAdminNewAccountsJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				accounts = accounts,
			},
			allocator,
		)
		return line, kind, true
	case .ReplacedAccount:
		kind = .AdminReplacedAccount
		answer := &event.replacedAccount
		rooms := make(
			[]HeadlessReplacedAccountRoomJSON,
			len(answer.encryptedRooms),
			context.temp_allocator,
		)
		for room, index in answer.encryptedRooms {
			rooms[index] = {
				roomID        = room.roomId,
				name          = room.name,
				managerIDs    = room.managerIds[:],
				membersCanAdd = room.membersCanAdd,
				youCanAdd     = room.youCanAdd,
			}
		}
		line = headlessMarshal(
			HeadlessAdminReplacedAccountJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				oldID = answer.oldUserId,
				newID = answer.newUserId,
				confirmed = answer.confirmed,
				name = answer.name,
				oldName = answer.oldName,
				roleIDs = answer.roleIds[:],
				becomesAdmin = answer.becomesAdmin,
				restricted = answer.isRestricted,
				restrictedChanged = answer.restrictedChanged,
				roomsAdded = answer.roomsAdded,
				wasBanned = answer.wasBanned,
				inviteCodes = answer.inviteCodes,
				encryptedRooms = rooms,
				failedRoomIDs = answer.failedRoomIds[:],
			},
			allocator,
		)
		return line, kind, true
	}
	return "", {}, false
}

@(private = "file")
headlessWriteModerationRequest :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	errorMessage: string,
) {
	if len(errorMessage) > 0 {
		headlessWriteError(harness, command.name, errorMessage)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessModerationRequestJSON {
			ok = true,
			cmd = command.name,
			serverID = harness.state.selected_server_id,
		},
	)
}

headlessCommandModerationLog :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	beforeID := 0
	filter: common.ModerationLogFilter
	for arg, index in command.args[:command.argCount] {
		ok: bool
		switch {
		case strings.has_prefix(arg, "about="):
			filter.targetUserId, ok = headlessParseNumber(arg[len("about="):])
			ok = ok && filter.targetUserId > 0
		case strings.has_prefix(arg, "by="):
			filter.actorUserId, ok = headlessParseNumber(arg[len("by="):])
			ok = ok && filter.actorUserId > 0
		case index == 0:
			beforeID, ok = headlessParseNumber(arg)
			ok = ok && beforeID >= 0
		}
		if !ok {
			headlessWriteError(
				harness,
				command.name,
				"usage: moderation-log [BEFORE_ID] [about=USER_ID] [by=USER_ID]",
			)
			return
		}
	}
	state := &harness.state
	State_setModerationLogFilter(state, state.selected_server_id, filter)
	errorMessage := State_requestModerationLog(state, state.selected_server_id, beforeID)
	headlessWriteModerationRequest(harness, command, errorMessage)
}

headlessCommandAdminBans :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	errorMessage := State_requestAdminBans(state, state.selected_server_id)
	headlessWriteModerationRequest(harness, command, errorMessage)
}

headlessCommandAdminNewAccounts :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	state := &harness.state
	errorMessage := State_requestNewAccounts(state, state.selected_server_id)
	headlessWriteModerationRequest(harness, command, errorMessage)
}

headlessCommandAdminReplaceAccount :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	oldUserID, oldOK := headlessParseNumber(command.args[0])
	newUserID, newOK := headlessParseNumber(command.args[1])
	confirmed := command.argCount > 2
	if !oldOK || !newOK || (confirmed && command.args[2] != "confirm") {
		headlessWriteError(
			harness,
			command.name,
			"usage: admin-replace-account OLD_USER_ID NEW_USER_ID [confirm]",
		)
		return
	}
	state := &harness.state
	errorMessage := State_sendAdminReplaceAccount(
		state,
		state.selected_server_id,
		oldUserID,
		newUserID,
		confirmed,
	)
	headlessWriteModerationRequest(harness, command, errorMessage)
}
