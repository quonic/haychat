package client

import "../common"
import "core:fmt"
import "core:strings"

// The admin's controls for accounts and rooms (plan P4): the Admin section of Server settings
// (view_server_settings.odin) and the admin entries of the user context menus
// (context_menu.odin). They send through the protocol 14 actions in admin.odin, so the server
// still checks the role, the rank and every guard. Since protocol 23 the section also shows to
// holders of a delegated permission (State_hasAdminSection), with only the parts it opens: the
// room list for ManageRooms and ManageRoomMembers; since protocol 47 (#113) the Members table
// for KickMembers, BanMembers, RenameMembers and ManageRoles, each with its own control, and the
// Roles list and form and each account's roles (roles.odin) for ManageRoles. The admin role,
// restrictions, the registration mode, Storage, Removed files, the Moderation log, Member logs
// and Video stay admins' (AdminSectionView.isAdmin).
//
// adminUserControls decides the account controls for both places: without the permission a
// control is hidden, and one the server would refuse is disabled with a sentence saying why:
// for a role other than admin yourself and whoever does not rank below you (role_rank.odin);
// for an admin (plan decision D6) kicking, banning or removing the admin role of yourself,
// kicking or banning another admin (remove the role first), and making a banned account an
// admin. An admin may rename themselves here. The last-admin guard needs no rule of its own: an
// admin who is not you is never the last one.
//
// Actions that need input (Rename: a new name and the lock; Kick and Ban: a reason, which a ban
// needs unless an admin makes it) open an inline confirmation under the member in the Admin
// section. A menu cannot hold a text field, so its Rename…, Kick… and Ban… open Server settings
// → Admin with that confirmation already open (State_openAdminConfirm). Make admin, Remove
// admin and Unban act at once. Stop video… (protocol 58, #230) opens such a confirmation too, but
// only from the menu of a video tile: it is about what somebody shows just then.

AdminConfirmKind :: enum u8 {
	None,
	Rename,
	Kick,
	Ban,
	StopVideo,
}

// The confirmation open under one member in the Admin section. text is edited in place by its
// text input.
AdminConfirm :: struct {
	kind:     AdminConfirmKind,
	userID:   int,
	// Rename: the new name (empty changes only the lock). Kick, Ban and StopVideo: the reason.
	text:     [dynamic]u8,
	// Rename: lock the name so the account's own sign-ins cannot change it (D3). On by
	// default; off with an empty name unlocks the current name.
	lockName: bool,
	// The view scrolls the member's row into view on its next frame (opened from a menu).
	scrollTo: bool,
	// Kick and Ban: opened from a report this client could not verify (#267), which the
	// confirmation says.
	unverifiedReport: bool,
}

AdminConfirm_deinit :: proc(confirm: ^AdminConfirm) {
	delete(confirm.text)
	confirm^ = {}
}

// One admin control for one account: its label and whether it can be used, with the reason
// when it cannot. A hidden one is not drawn at all: this account lacks the permission for it.
// Strings are static.
AdminControl :: struct {
	label:   string,
	enabled: bool,
	reason:  string,
	hidden:  bool,
}

// The admin controls for one account, from the server's user directory.
AdminUserControls :: struct {
	userID:   int,
	isSelf:   bool,
	isAdmin:  bool,
	isBanned: bool,
	isOnline: bool,
	rename:   AdminControl,
	// "Make admin" or "Remove admin"; grant says which.
	role:     AdminControl,
	grant:    bool,
	kick:     AdminControl,
	// "Ban…" or "Unban"; banning says which.
	ban:      AdminControl,
	banning:  bool,
	// Protocol 25 (registration.odin): a restricted account (D11) and "Lift restriction",
	// drawn only for one.
	isRestricted: bool,
	restriction:  AdminControl,
	// Protocol 23, and 47 for ManageRoles: "Roles…".
	roles:        AdminControl,
	// Protocol 62 (replace_account.odin): "Has a new account…", for admins.
	newAccount:   AdminControl,
}

ADMIN_REASON_SELF_REVOKE :: "You cannot remove your own admin role."
ADMIN_REASON_SELF_KICK :: "You cannot kick yourself."
ADMIN_REASON_SELF_BAN :: "You cannot ban yourself."
ADMIN_REASON_ADMIN_KICK :: "Remove their admin role before kicking them."
ADMIN_REASON_ADMIN_BAN :: "Remove their admin role before banning them."
ADMIN_REASON_BANNED_GRANT :: "Unban the account before making it an admin."
// Protocol 47: for an account that is no admin.
ADMIN_REASON_SELF_RENAME :: "Change your own name under Profile, further up."
ADMIN_REASON_SELF_ROLES :: "You cannot change your own roles."
ADMIN_REASON_OUTRANKED :: "They do not rank below you."

// The controls for userID on serverID, or false when the server's directory does not list the
// account (the flags come from its UserSummary).
buildAdminUserControls :: proc(
	state: ^State,
	serverID, userID: int,
) -> (
	controls: AdminUserControls,
	known: bool,
) {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 || userID <= 0 {
		return
	}
	cache := &state.serverDirectCaches[index]
	userIndex := ServerDirectCache_userIndex(cache^, userID)
	if userIndex < 0 {
		return
	}
	user := cache.users[userIndex]
	return adminUserControls(user, State_adminActor(state, serverID, userID)), true
}

// The controls the actor (role_rank.odin) has for one directory entry. Pure.
adminUserControls :: proc(
	user: common.UserSummary,
	actor: AdminActor,
) -> (
	controls: AdminUserControls,
) {
	controls.userID = user.id
	controls.isSelf = actor.isSelf
	controls.isAdmin = user.isAdmin
	controls.isBanned = user.isBanned
	controls.isOnline = user.isOnline
	controls.isRestricted = user.isRestricted
	controls.banning = !user.isBanned
	controls.grant = !user.isAdmin

	controls.rename = AdminActor_control(
		actor,
		"Rename…",
		.RenameMembers,
		ADMIN_REASON_SELF_RENAME,
	)
	controls.kick = AdminActor_control(actor, "Kick…", .KickMembers, ADMIN_REASON_SELF_KICK)
	controls.ban = AdminActor_control(
		actor,
		controls.banning ? "Ban…" : "Unban",
		.BanMembers,
		ADMIN_REASON_SELF_BAN,
	)
	controls.roles = AdminActor_control(actor, "Roles…", .ManageRoles, ADMIN_REASON_SELF_ROLES)
	controls.role = {label = controls.grant ? "Make admin" : "Remove admin", hidden = true}
	controls.restriction = {label = "Lift restriction", hidden = true}
	controls.newAccount = {label = "Has a new account…", hidden = true}
	if !actor.isAdmin {
		return
	}

	// An admin: everything but what the guards between admins and for oneself refuse.
	if !controls.isSelf {
		controls.newAccount = {label = "Has a new account…", enabled = true}
	}
	if user.isRestricted {
		controls.restriction = {label = "Lift restriction", enabled = true}
	}

	if controls.grant {
		controls.role = {label = "Make admin", enabled = !user.isBanned}
		if user.isBanned {
			controls.role.reason = ADMIN_REASON_BANNED_GRANT
		}
	} else {
		controls.role = {label = "Remove admin", enabled = !controls.isSelf}
		if controls.isSelf {
			controls.role.reason = ADMIN_REASON_SELF_REVOKE
		}
	}

	switch {
	case controls.isSelf:
		controls.kick = {label = "Kick…", reason = ADMIN_REASON_SELF_KICK}
	case user.isAdmin:
		controls.kick = {label = "Kick…", reason = ADMIN_REASON_ADMIN_KICK}
	}

	if controls.banning {
		switch {
		case controls.isSelf:
			controls.ban = {label = "Ban…", reason = ADMIN_REASON_SELF_BAN}
		case user.isAdmin:
			controls.ban = {label = "Ban…", reason = ADMIN_REASON_ADMIN_BAN}
		}
	}
	return
}

// "Stop video…" in the menu of a video tile, by the rules of the kick: hidden, usable or greyed
// with it. A menu has no tooltip, so a greyed one says why in its label.
adminStopVideoControl :: proc(controls: AdminUserControls) -> AdminControl {
	control := controls.kick
	switch {
	case control.enabled:
		control.label = "Stop video…"
	case controls.isSelf:
		control.label = "Stop video (this is yours)"
	case control.reason == ADMIN_REASON_ADMIN_KICK:
		control.label = "Stop video (remove their admin role first)"
	case:
		control.label = "Stop video (they do not rank below you)"
	}
	return control
}

// The permission behind a confirmation.
adminConfirmPermission :: proc(kind: AdminConfirmKind) -> common.ServerPermission {
	switch kind {
	case .Kick, .StopVideo:
		return .KickMembers
	case .Ban:
		return .BanMembers
	case .Rename, .None:
	}
	return .RenameMembers
}

@(private = "file")
adminConfirmAction :: proc(kind: AdminConfirmKind) -> common.AdminAction {
	switch kind {
	case .Kick:
		return .Kick
	case .Ban:
		return .Ban
	case .StopVideo:
		return .StopVideo
	case .Rename, .None:
	}
	return .Rename
}

// Whether the controls allow opening kind's confirmation.
@(private = "file")
adminConfirmAllowed :: proc(controls: AdminUserControls, kind: AdminConfirmKind) -> bool {
	switch kind {
	case .Rename:
		return controls.rename.enabled
	case .Kick, .StopVideo:
		return controls.kick.enabled
	case .Ban:
		return controls.ban.enabled && controls.banning
	case .None:
	}
	return false
}

// Opens kind's confirmation for userID in Server settings → Admin, opening the screen on
// serverID first unless it is already shown there (so fields being edited are kept). Returns
// false for an account the directory does not list, or a hidden or disabled control.
State_openAdminConfirm :: proc(
	state: ^State,
	serverID: int,
	kind: AdminConfirmKind,
	userID: int,
	unverifiedReport := false,
) -> bool {
	controls, known := buildAdminUserControls(state, serverID, userID)
	if !known || !adminConfirmAllowed(controls, kind) {
		return false
	}
	if !State_serverSettingsVisible(state) || state.serverSettings.serverID != serverID {
		if !State_openServerSettings(state, serverID) {
			return false
		}
	}
	confirm := &state.serverSettings.adminConfirm
	confirm.kind = kind
	confirm.userID = userID
	clear(&confirm.text)
	confirm.lockName = true
	confirm.scrollTo = true
	confirm.unverifiedReport = unverifiedReport
	State_noteAdminMemberActed(state, serverID, userID)
	return true
}

State_cancelAdminConfirm :: proc(state: ^State) {
	confirm := &state.serverSettings.adminConfirm
	confirm.kind = .None
	confirm.userID = 0
	clear(&confirm.text)
	confirm.lockName = false
	confirm.scrollTo = false
	confirm.unverifiedReport = false
}

// Rename: toggles the lock.
State_toggleAdminConfirmLock :: proc(state: ^State) {
	confirm := &state.serverSettings.adminConfirm
	if confirm.kind == .Rename {
		confirm.lockName = !confirm.lockName
	}
}

// Confirm: sends the open confirmation's request. The confirmation closes once the transport
// took it; the server's answer is shown with the Admin section (AdminSectionView.status). A
// request that could not go out leaves it open with the reason as the status.
State_submitAdminConfirm :: proc(state: ^State) -> bool {
	form := &state.serverSettings
	confirm := &form.adminConfirm
	if !form.open || confirm.kind == .None {
		return false
	}
	serverID, userID, kind := form.serverID, confirm.userID, confirm.kind
	controls, known := buildAdminUserControls(state, serverID, userID)
	if !known || !adminConfirmAllowed(controls, kind) {
		State_adminRequestFailed(
			state,
			serverID,
			adminConfirmAction(kind),
			userID,
			"This action is not available for that account any more.",
		)
		return false
	}
	text := string(confirm.text[:])
	if adminConfirmReasonMissing(kind, text, State_isServerAdmin(state, serverID)) {
		State_adminRequestFailed(state, serverID, .Ban, userID, ADMIN_BAN_REASON_REQUIRED)
		return false
	}
	errorMessage: string
	switch kind {
	case .Rename:
		errorMessage = State_sendAdminRenameUser(state, serverID, userID, text, confirm.lockName)
	case .Kick:
		errorMessage = State_sendAdminKickUser(state, serverID, userID, text)
	case .Ban:
		errorMessage = State_sendAdminBanUser(state, serverID, userID, true, text)
	case .StopVideo:
		errorMessage = State_sendAdminStopVideo(state, serverID, userID, text)
	case .None:
	}
	if len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, adminConfirmAction(kind), userID, errorMessage)
		return false
	}
	State_cancelAdminConfirm(state)
	return true
}

ADMIN_BAN_REASON_REQUIRED :: "Write a reason first: a ban needs one."

// Whether the confirmation lacks the reason it needs: the server refuses a ban without one from
// everyone who is not an admin (#113), and a reason that shows nothing is none.
adminConfirmReasonMissing :: proc(kind: AdminConfirmKind, reason: string, isAdmin: bool) -> bool {
	return kind == .Ban && !isAdmin && !common.textShows(reason)
}

// Make admin (isAdmin true) or Remove admin, from the Admin section or a menu. Returns false,
// with the reason recorded as the Admin section's status, when nothing was sent.
State_adminSetRole :: proc(state: ^State, serverID, userID: int, isAdmin: bool) -> bool {
	controls, known := buildAdminUserControls(state, serverID, userID)
	if !known || !controls.role.enabled || controls.grant != isAdmin {
		return false
	}
	State_noteAdminMemberActed(state, serverID, userID)
	if errorMessage := State_sendAdminSetRole(state, serverID, userID, isAdmin);
	   len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, .SetRole, userID, errorMessage)
		return false
	}
	return true
}

// Unban, from the Admin section or a menu.
State_adminUnban :: proc(state: ^State, serverID, userID: int) -> bool {
	controls, known := buildAdminUserControls(state, serverID, userID)
	if !known || !controls.ban.enabled || controls.banning {
		return false
	}
	State_noteAdminMemberActed(state, serverID, userID)
	if errorMessage := State_sendAdminBanUser(state, serverID, userID, false, "");
	   len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, .Ban, userID, errorMessage)
		return false
	}
	return true
}

// "Text", "Voice" or "Text and voice".
roomTypeLabel :: proc(roomType: common.RoomType) -> string {
	#partial switch roomType {
	case .Chat:
		return "Text"
	case .Voice:
		return "Voice"
	}
	return "Text and voice"
}

// A room's type for what the client shows: an unsupported one (never sent by a protocol 14
// server) counts as text and voice, like a room the cache does not have.
roomTypeShown :: proc(roomType: common.RoomType) -> common.RoomType {
	return common.roomTypeIsSupported(roomType) ? roomType : .ChatAndVoice
}

// Whether the room takes chat (has a composer) and voice (offers Join voice).
// An encrypted room takes sealed messages since protocol 19 (room_chains.odin decides whether
// this account can send there) and end-to-end encrypted voice since protocol 21
// (voice_e2ee.odin decides whether this profile can join it now).
State_roomAllowsChat :: proc(state: ^State, serverID, roomID: int) -> bool {
	return common.roomTypeAllowsChat(roomTypeShown(State_roomType(state, serverID, roomID)))
}

State_roomAllowsVoice :: proc(state: ^State, serverID, roomID: int) -> bool {
	return common.roomTypeAllowsVoice(roomTypeShown(State_roomType(state, serverID, roomID)))
}

// ── View model ────────────────────────────────────────────────────

AdminMemberRow :: struct {
	using controls: AdminUserControls,
	label:          string, // Borrowed from State, or in the view allocator
	// Protocol 23: the names of its roles other than admin (borrowed), and the picker when it is
	// open under this row.
	roleNames:      []string,
	rolesOpen:      bool,
	roleRows:       []AdminMemberRoleRow,
	// Protocol 47: when a banned account was banned, by whom and why (moderation.odin), or "".
	banNote:        string,
	// Protocol 62: the panel that is open under this row.
	newAccountOpen: bool,
	newAccountView: ReplaceAccountView,
}

ADMIN_ROLES_NONE_REASON :: "Create a role under Roles first."

AdminRoomRow :: struct {
	roomID:      int,
	label:       string, // "# name", in the view allocator
	typeLabel:   string, // Static
	// Permissions… opens the room's Permissions page: ManageRooms, or EditRoom in this room,
	// the server's own condition (State_canEditRoom, #112).
	canEditPermissions: bool,
	// Protocol 15: the access mode, "Public · 4 members" or "Admin invite · not joined · 2
	// members" (view allocator), and whether the admin is in it.
	accessLabel: string,
	isMember:    bool,
}

AdminStatusTone :: enum u8 {
	None,
	Pending,
	Success,
	Error,
	// Protocol 32 (#72): a ban that applied but left encrypted rooms naming the account.
	Warning,
}

// The open confirmation, as the view draws it under its member's row.
AdminConfirmView :: struct {
	kind:         AdminConfirmKind,
	userID:       int,
	title:        string, // "Rename bob", "Kick bob", "Ban bob", "Stop the video of bob"
	fieldLabel:   string,
	placeholder:  string,
	note:         string,
	confirmLabel: string,
	danger:       bool,
	maxBytes:     int,
	showLock:     bool,
	lockLabel:    string,
	// Protocol 47: why it cannot be confirmed yet (a ban that needs a reason), or "".
	missing:      string,
}

AdminSectionView :: struct {
	visible:    bool,
	note:       string,
	// Protocol 23: which parts this account may use. Accounts are for the permissions that act on
	// them (ADMIN_MEMBERS_PERMISSIONS, protocol 47) and Roles for ManageRoles; the room list for
	// ManageRooms or ManageRoomMembers, with Members… for the latter and Create, Edit and Delete
	// for the former. isAdmin: the parts no permission opens (Storage, Removed files, Moderation
	// log, Member logs, Video).
	isAdmin:        bool,
	showMembers:    bool,
	showRooms:      bool,
	canManageRooms: bool,
	canManageRoomMembers: bool,
	showRoles:      bool,
	roles:          []AdminRoleRow,
	roleEditor:     RoleEditorView,
	// The accounts of the server's directory, you included, that the filter leaves, one page of
	// them by name (#70, admin_members.odin), with the filter, the count and the page.
	members:     []AdminMemberRow,
	membersView: AdminMembersView,
	rooms:      []AdminRoomRow,
	confirm:    AdminConfirmView,
	// The last admin request on this server: waiting, the server's sentence, or the refusal.
	// The view draws it under statusUserID's row, where the admin is looking, or above the
	// table when that account is not listed. What came of a role's form or move (statusOnRoles)
	// is drawn under the open form, else under statusRoleID's row, else above the role list.
	status:       string,
	statusTone:   AdminStatusTone,
	statusUserID: int,
	statusOnRoles: bool,
	statusRoleID: int,
	// Protocol 25 (registration_view_model.odin): the mode picker, invites and sign-up
	// requests, and the pending count for the badge (D18).
	registration: RegistrationAdminView,
	pendingCount: int,
	// #267 (message_report_ui.odin): this account handles reports.
	showReports:  bool,
	// The open reports, on a line at the top of the section when more than the list follows.
	openReports:  int,
	reportsLine:  bool,
}

// The Admin section for serverID; visible only to an admin of it and to holders of a permission
// that is used there. Strings borrow from State or the view allocator, so the result is valid
// only until State next changes.
buildAdminSectionView :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> (
	view: AdminSectionView,
) {
	if !State_hasAdminSection(state, serverID) {
		return
	}
	isAdmin := State_isServerAdmin(state, serverID)
	view.visible = true
	view.registration = buildRegistrationAdminView(state, serverID, allocator)
	view.pendingCount = State_pendingRegistrationCount(state, serverID)
	permissions := State_serverPermissions(state, serverID)
	view.isAdmin = isAdmin
	view.showMembers = permissions & ADMIN_MEMBERS_PERMISSIONS != {}
	view.showRoles = .ManageRoles in permissions
	view.showReports = State_handlesMessageReports(state, serverID)
	view.openReports = State_openMessageReportCount(state, serverID)
	// A moderator may have nothing above the reports, whose own heading shows the count.
	view.reportsLine =
		view.showReports &&
		(view.showMembers || view.registration.showInvites || view.registration.showRequests)
	view.canManageRooms = State_hasPermission(state, serverID, .ManageRooms)
	view.canManageRoomMembers = State_hasPermission(state, serverID, .ManageRoomMembers)
	view.showRooms = view.canManageRooms || view.canManageRoomMembers
	if isAdmin {
		view.note =
			"Only admins and accounts with a role that opens a part of it see this section. The " +
			"server checks every change; renaming locks the name so the account cannot " +
			"change it back."
	} else {
		view.note =
			"A role you were given lets you use the parts below. The server checks every change."
		if view.showMembers {
			highest := common.nameInText(State_selfHighestRoleName(state, serverID))
			view.note = fmt.aprintf(
				"%s You can act on people and roles that rank below your highest role%s%s.",
				view.note,
				len(highest) > 0 ? ", " : "",
				highest,
				allocator = allocator,
			)
		}
	}
	selfUserID := State_selfUserID(state, serverID)
	members := make([dynamic]AdminMemberRow, 0, allocator)
	assignable := 0
	for role in State_roles(state, serverID) {
		if !role.builtin {
			assignable += 1
		}
	}
	if view.showMembers {
		users: []^common.UserSummary
		view.membersView, users = buildAdminMembersView(state, serverID, allocator)
		for user in users {
			controls := adminUserControls(user^, State_adminActor(state, serverID, user.id))
			label := userLabel(user.nickname, user.id, allocator)
			if user.id == selfUserID {
				label = fmt.aprintf("%s (you)", common.nameInText(label), allocator = allocator)
			}
			row := AdminMemberRow {
				controls  = controls,
				label     = label,
				roleNames = State_userRoleNames(state, serverID, user.id, allocator),
			}
			if row.controls.roles.enabled && assignable == 0 {
				row.controls.roles.enabled = false
				row.controls.roles.reason = ADMIN_ROLES_NONE_REASON
			}
			if state.serverSettings.memberRolesUserID == user.id {
				row.rolesOpen = true
				row.roleRows = buildAdminMemberRoleRows(state, serverID, user.id, allocator)
			}
			row.newAccountView, row.newAccountOpen = buildReplaceAccountView(
				state,
				serverID,
				user.id,
				allocator,
			)
			if user.isBanned {
				row.banNote = adminBanNote(state, serverID, user.id, allocator)
			}
			append(&members, row)
		}
	}
	view.members = members[:]
	if view.showRoles {
		view.roles = buildAdminRoleRows(state, serverID, allocator)
		if form := &state.serverSettings; form.open && form.serverID == serverID {
			view.roleEditor = buildRoleEditorView(state, allocator)
		}
	}

	// Every room from ServerAdminRooms (protocol 15), joined or not; until it arrives, the
	// rooms this admin is in.
	rooms := make([dynamic]AdminRoomRow, 0, allocator)
	if index := State_serverRoomCacheIndex(state^, serverID); view.showRooms && index >= 0 {
		cache := &state.server_room_caches[index]
		if cache.adminRoomsLoaded {
			for entry in cache.adminRooms {
				room := entry.room
				access := roomAccessLabel(room.access)
				members := fmt.aprintf(
					"%d %s",
					entry.memberCount,
					entry.memberCount == 1 ? "member" : "members",
					allocator = allocator,
				)
				joined := entry.isMember ? "" : " · not joined"
				label := fmt.aprintf("%s%s · %s", access, joined, members, allocator = allocator)
				append(
					&rooms,
					AdminRoomRow {
						roomID = room.id,
						label = fmt.aprintf(
							"# %s",
							common.nameInText(room.name),
							allocator = allocator,
						),
						typeLabel = roomTypeLabel(roomTypeShown(room.roomType)),
						accessLabel = label,
						canEditPermissions = State_canEditRoom(state, serverID, room.id),
						isMember = entry.isMember,
					},
				)
			}
		} else {
			for room in cache.rooms {
				append(
					&rooms,
					AdminRoomRow {
						roomID = room.id,
						label = fmt.aprintf(
							"# %s",
							common.nameInText(room.name),
							allocator = allocator,
						),
						typeLabel = roomTypeLabel(roomTypeShown(room.roomType)),
						accessLabel = roomAccessLabel(room.access),
						canEditPermissions = State_canEditRoom(state, serverID, room.id),
						isMember = true,
					},
				)
			}
		}
	}
	view.rooms = rooms[:]

	if form := &state.serverSettings; form.open && form.serverID == serverID {
		view.confirm = buildAdminConfirmView(state, serverID, form.adminConfirm, allocator)
	}

	request := &state.adminRequest
	// What became of the open panel's request is shown there.
	if request.serverID == serverID && !State_replaceAccountShowsRequest(state) {
		view.statusUserID = request.userID
		#partial switch request.action {
		case .SaveRole, .DeleteRole, .MoveRole:
			view.statusOnRoles = view.showRoles
			view.statusRoleID = request.roleID
		}
		switch {
		case request.pending:
			view.status = "Waiting for the server…"
			view.statusTone = .Pending
		case len(request.error) > 0:
			view.status = request.error
			view.statusTone = .Error
		case len(request.result) > 0 && len(request.failedRoomIDs) > 0:
			view.status = adminBanFailedRoomsStatus(
				state,
				serverID,
				request.result,
				request.failedRoomIDs[:],
				allocator,
			)
			view.statusTone = .Warning
		case len(request.result) > 0:
			view.status = request.result
			view.statusTone = .Success
		}
	}
	return
}

// Protocol 32 (#72): the server's sentence for a ban, followed by the encrypted rooms whose
// member log the ban could not change, by name where this client knows the room, so the admin
// can deal with each of them.
adminBanFailedRoomsStatus :: proc(
	state: ^State,
	serverID: int,
	result: string,
	roomIDs: []int,
	allocator := context.temp_allocator,
) -> string {
	builder := strings.builder_make(allocator)
	strings.write_string(&builder, result)
	single := len(roomIDs) == 1
	strings.write_string(
		&builder,
		single \
		? ". This encrypted room still lists them: " \
		: ". These encrypted rooms still list them: ",
	)
	index := State_serverRoomCacheIndex(state^, serverID)
	for roomID, position in roomIDs {
		if position > 0 {
			strings.write_string(&builder, ", ")
		}
		name := ""
		if index >= 0 {
			cache := &state.server_room_caches[index]
			for entry in cache.adminRooms {
				if entry.room.id == roomID {
					name = entry.room.name
					break
				}
			}
			if len(name) == 0 {
				for room in cache.rooms {
					if room.id == roomID {
						name = room.name
						break
					}
				}
			}
		}
		if len(name) > 0 {
			fmt.sbprintf(&builder, "# %s", common.nameInText(name))
		} else {
			fmt.sbprintf(&builder, "room %d", roomID)
		}
	}
	strings.write_string(
		&builder,
		single \
		? ". Its member list is damaged or was busy: ban them again to retry, and if it " +
		  "stays, use Check member logs under Member logs to repair it." \
		: ". Their member lists are damaged or were busy: ban them again to retry, and if " +
		  "one stays, use Check member logs under Member logs to repair it.",
	)
	return strings.to_string(builder)
}

@(private = "file")
buildAdminConfirmView :: proc(
	state: ^State,
	serverID: int,
	confirm: AdminConfirm,
	allocator := context.temp_allocator,
) -> (
	view: AdminConfirmView,
) {
	if confirm.kind == .None {
		return
	}
	name := ""
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		name = ServerDirectCache_peerNickname(&state.serverDirectCaches[index], confirm.userID)
	}
	name = common.nameInText(userLabel(name, confirm.userID, allocator), allocator)
	view.kind = confirm.kind
	view.userID = confirm.userID
	switch confirm.kind {
	case .Rename:
		view.title = fmt.aprintf("Rename %s", name, allocator = allocator)
		view.fieldLabel = "New name"
		view.placeholder = fmt.aprintf("Empty keeps \"%s\"", name, allocator = allocator)
		view.maxBytes = common.NICKNAME_MAX_BYTES
		view.confirmLabel = "Rename"
		view.showLock = true
		view.lockLabel = confirm.lockName ? "Lock name: on" : "Lock name: off"
		if confirm.lockName {
			view.note =
				"A locked name stays whatever name their client signs in with. Leave the " +
				"field empty to lock the name they have now."
		} else {
			view.note =
				"Unlocked, they can change the name again. Leave the field empty to unlock the " +
				"name they have now."
		}
	case .Kick:
		view.title = fmt.aprintf("Kick %s", name, allocator = allocator)
		view.fieldLabel = "Reason (optional)"
		view.placeholder = "Shown to them"
		view.maxBytes = common.ADMIN_REASON_MAX_BYTES
		view.confirmLabel = "Kick"
		view.danger = true
		view.note =
			"Ends every session of the account. They can connect again when they press Retry."
	case .Ban:
		view.title = fmt.aprintf("Ban %s", name, allocator = allocator)
		view.fieldLabel = "Reason (optional)"
		view.placeholder = "Shown to them"
		if isAdmin := State_isServerAdmin(state, serverID); !isAdmin {
			view.fieldLabel = "Reason (required)"
			view.placeholder = "Shown to them, and kept in the moderation log"
			if adminConfirmReasonMissing(.Ban, string(confirm.text[:]), isAdmin) {
				view.missing = ADMIN_BAN_REASON_REQUIRED
			}
		}
		view.maxBytes = common.ADMIN_REASON_MAX_BYTES
		view.confirmLabel = "Ban"
		view.danger = true
		view.note =
			"Ends every session of the account and refuses its sign-in until you unban it. " +
			"Sign-up is open, so they can still join with a new key as a new account."
	case .StopVideo:
		view.title = fmt.aprintf("Stop the video of %s", name, allocator = allocator)
		view.fieldLabel = "Reason (optional)"
		view.placeholder = "Shown to them"
		view.maxBytes = common.ADMIN_REASON_MAX_BYTES
		view.confirmLabel = "Stop video"
		view.danger = true
		view.note = fmt.aprintf(
			"Ends their camera and screen share. They cannot share either for %d minutes, in any " +
			"room. Voice and chat go on. You cannot take this back early.",
			common.VIDEO_STOP_BLOCK_MINUTES,
			allocator = allocator,
		)
	case .None:
	}
	if confirm.unverifiedReport {
		view.note = fmt.aprintf(
			"%s %s",
			MESSAGE_REPORT_UNVERIFIED_TEXT,
			view.note,
			allocator = allocator,
		)
	}
	return
}
