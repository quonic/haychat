package client

import "../common"

// The moderation log and the bans in the headless harness (protocol 47, #113, moderation.odin):
//
// - moderation-log [BEFORE_ID] (admins): a page of the log, answered by moderation_log.
// - admin-bans (ban-members): the bans, answered by admin_bans.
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
}

// moderation_log: a page of the log, newest first; beforeID the cursor it answers (0 for the
// newest page) and hasMore whether older entries follow.
HeadlessModerationLogJSON :: struct {
	event:    string,
	serverID: int,
	beforeID: int,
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

// admin_bans: the banned accounts this one may see, newest first.
HeadlessAdminBansJSON :: struct {
	event:    string,
	serverID: int,
	hasMore:  bool,
	bans:     []HeadlessAdminBanJSON,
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

// The two events' lines; ok false for other kinds.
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
			}
		}
		line = headlessMarshal(
			HeadlessModerationLogJSON {
				event = HEADLESS_EVENT_NAMES[kind],
				serverID = event.serverID,
				beforeID = page.beforeId,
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
				hasMore = event.adminBans.hasMore,
				bans = bans,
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
	if command.argCount > 0 {
		ok: bool
		beforeID, ok = headlessParseNumber(command.args[0])
		if !ok || beforeID < 0 {
			headlessWriteError(harness, command.name, "BEFORE_ID must be an entry ID (0 or more)")
			return
		}
	}
	state := &harness.state
	errorMessage := State_requestModerationLog(state, state.selected_server_id, beforeID)
	headlessWriteModerationRequest(harness, command, errorMessage)
}

headlessCommandAdminBans :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	errorMessage := State_requestAdminBans(state, state.selected_server_id)
	headlessWriteModerationRequest(harness, command, errorMessage)
}
