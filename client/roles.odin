package client

import "../common"
import "core:slice"
import "core:strings"

// Roles and server permissions (protocol 23, #95). Every account lists the server's roles
// after it connects (ClientAdminListRoles), so role names can show next to accounts; admins,
// and since protocol 47 (#113) holders of ManageRoles for the roles below their own rank
// (role_rank.odin), also create, edit, order, delete and assign them from Server settings →
// Admin → Roles. The server checks the permission, the rank and every guard (the built-in admin
// role cannot be renamed, moved, deleted or reduced); the client only decides which controls to
// draw:
//
// - State_serverPermissions / State_hasPermission (connection_state.odin) read the account's
//   effective permissions from ServerAuthSuccess and ServerAccountUpdated.
// - ServerRoleCache keeps the role list per server, highest rank first; ServerRoleUpdated,
//   ServerRoleDeleted and, after a move, a new ServerRoleList keep it current, and a deleted
//   role also leaves every directory entry's roleIds.
// - The role form (RoleEditorForm in ServerSettingsForm) and the member role picker
//   (ServerSettingsForm.memberRolesUserID) send through the admin actions of admin.odin
//   (State_sendAdminSaveRole, State_sendAdminDeleteRole, State_sendAdminSetUserRoles), so their
//   answers show as the Admin section's status; so does State_moveRole (Up and Down, and
//   Alt+Up and Alt+Down on the role picked in the list, ServerSettingsForm.selectedRoleID).

// The role list of one server.
ServerRoleCache :: struct {
	serverID: int,
	// By position, the highest rank first, as the server orders them. Names are owned.
	roles:    [dynamic]common.RoleSummary,
	loaded:   bool,
	loading:  bool,
}

ServerRoleCache_deinit :: proc(cache: ^ServerRoleCache) {
	ServerRoleCache_clearRoles(cache)
	delete(cache.roles)
	cache^ = {}
}

@(private = "file")
ServerRoleCache_clearRoles :: proc(cache: ^ServerRoleCache) {
	for &role in cache.roles {
		common.RoleSummary_deinit(&role)
	}
	clear(&cache.roles)
}

@(private = "file")
roleLess :: proc(a, b: common.RoleSummary) -> bool {
	if a.position != b.position {
		return a.position < b.position
	}
	return a.id < b.id
}

State_serverRoleCacheIndex :: proc(state: ^State, serverID: int) -> int {
	for cache, index in state.serverRoles {
		if cache.serverID == serverID {
			return index
		}
	}
	return -1
}

// The server's role cache, created when missing. The pointer is valid until the next cache is
// added or removed.
State_serverRoleCache :: proc(state: ^State, serverID: int) -> ^ServerRoleCache {
	if index := State_serverRoleCacheIndex(state, serverID); index >= 0 {
		return &state.serverRoles[index]
	}
	append(&state.serverRoles, ServerRoleCache{serverID = serverID})
	return &state.serverRoles[len(state.serverRoles) - 1]
}

// The server's roles, borrowed from State; empty before the list arrived.
State_roles :: proc(state: ^State, serverID: int) -> []common.RoleSummary {
	if index := State_serverRoleCacheIndex(state, serverID); index >= 0 {
		return state.serverRoles[index].roles[:]
	}
	return nil
}

State_findRole :: proc(state: ^State, serverID, roleID: int) -> ^common.RoleSummary {
	index := State_serverRoleCacheIndex(state, serverID)
	if index < 0 {
		return nil
	}
	for &role in state.serverRoles[index].roles {
		if role.id == roleID {
			return &role
		}
	}
	return nil
}

State_deinitRoles :: proc(state: ^State) {
	for &cache in state.serverRoles {
		ServerRoleCache_deinit(&cache)
	}
	delete(state.serverRoles)
	state.serverRoles = nil
}

// Tests swap this to observe the role list request without a live session, under
// adminSendBridgeTestMutex.
RoleListSendBridge :: #type proc(transport: ^ClientServerTransport) -> bool
roleListSendBridge: RoleListSendBridge = ClientServerTransport_adminListRoles

// Asks for the server's roles (any account may). Returns "" when the transport took it.
State_requestRoles :: proc(state: ^State, serverID: int) -> string {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 {
		return "No server transport selected"
	}
	if !State_isServerConnected(state, serverID) {
		return NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	sent := roleListSendBridge(transport)
	sendError := sent ? "" : strings.clone(transport.lastError, context.temp_allocator)
	ClientNetworkWorker_unlock(state.networkWorker)
	if !sent {
		return len(sendError) > 0 ? sendError : "Failed to ask for the roles"
	}
	State_serverRoleCache(state, serverID).loading = true
	return ""
}

// A new session: the old list may be stale, so fetch it again.
State_rolesConnected :: proc(state: ^State, serverID: int) {
	State_serverRoleCache(state, serverID).loading = false
	State_requestRoles(state, serverID)
}

// ServerRoleList: takes ownership of roles and clears the caller's array.
State_receiveRoleList :: proc(state: ^State, serverID: int, roles: ^[dynamic]common.RoleSummary) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 {
		return
	}
	cache := State_serverRoleCache(state, serverID)
	ServerRoleCache_clearRoles(cache)
	delete(cache.roles)
	cache.roles = roles^
	roles^ = nil
	slice.sort_by(cache.roles[:], roleLess)
	cache.loaded = true
	cache.loading = false
	State_closeUnavailableAdminForms(state, serverID)
	State_messageReportsSync(state, serverID)
}

// ServerRoleUpdated: replaces or adds the role. Takes ownership of role's name.
State_roleUpdated :: proc(state: ^State, serverID: int, role: ^common.RoleSummary) {
	if State_selectedTransportIndexForServerID(state^, serverID) < 0 || role.id <= 0 {
		return
	}
	cache := State_serverRoleCache(state, serverID)
	replaced := false
	for &known in cache.roles {
		if known.id == role.id {
			common.RoleSummary_deinit(&known)
			known = role^
			replaced = true
			break
		}
	}
	if !replaced {
		append(&cache.roles, role^)
	}
	role^ = {}
	slice.sort_by(cache.roles[:], roleLess)
	State_closeUnavailableAdminForms(state, serverID)
	State_messageReportsSync(state, serverID)
}

// ServerRoleDeleted: the role leaves the list and every account that held it. The server sends
// no ServerUserUpdated for its holders, so their directory entries are changed here.
State_roleDeleted :: proc(state: ^State, serverID, roleID: int) {
	if index := State_serverRoleCacheIndex(state, serverID); index >= 0 {
		cache := &state.serverRoles[index]
		for &role, roleIndex in cache.roles {
			if role.id == roleID {
				common.RoleSummary_deinit(&role)
				ordered_remove(&cache.roles, roleIndex)
				break
			}
		}
	}
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		for &user in state.serverDirectCaches[index].users {
			for id, idIndex in user.roleIds {
				if id == roleID {
					ordered_remove(&user.roleIds, idIndex)
					break
				}
			}
		}
	}
	form := &state.serverSettings
	if form.serverID == serverID && form.roleEditor.open && form.roleEditor.roleID == roleID {
		State_closeRoleEditor(state)
	}
	// The role's grants in every room went with it, and naming it in a save would be refused.
	State_refreshRoomEditorGrants(state, serverID)
	// It may have been what this account ranked by.
	State_closeUnavailableAdminForms(state, serverID)
	State_messageReportsSync(state, serverID)
}

// The account was handed room permissions while Server settings shows that server: fetch
// every room for the Admin section.
State_noteRoomManagementGained :: proc(state: ^State, serverID: int) {
	if State_serverSettingsVisible(state) && state.serverSettings.serverID == serverID {
		cache := State_serverRoomCache(state, serverID)
		if !cache.adminRoomsLoaded {
			State_requestAdminRooms(state, serverID)
		}
	}
}

// The names of the roles userID holds other than admin (the Admin badge says that), in the
// list's order, in allocator. Unknown role IDs (the list has not arrived) are left out.
State_userRoleNames :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> []string {
	names := make([dynamic]string, 0, allocator)
	user, known := State_directoryUser(state, serverID, userID)
	if !known {
		return names[:]
	}
	for role in State_roles(state, serverID) {
		if role.builtin {
			continue
		}
		if slice.contains(user.roleIds[:], role.id) {
			append(&names, role.name)
		}
	}
	return names[:]
}

// The account's directory entry, borrowed.
State_directoryUser :: proc(
	state: ^State,
	serverID, userID: int,
) -> (
	user: common.UserSummary,
	known: bool,
) {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	cache := &state.serverDirectCaches[index]
	userIndex := ServerDirectCache_userIndex(cache^, userID)
	if userIndex < 0 {
		return
	}
	return cache.users[userIndex], true
}

// ── Permissions for people ────────────────────────────────────────

// What a permission is called in the role form, and what it lets a role do.
serverPermissionLabel :: proc(permission: common.ServerPermission) -> (label, note: string) {
	switch permission {
	case .ManageRooms:
		return "Manage rooms", "Create, edit and delete rooms."
	case .ManageRoomMembers:
		return "Manage room members", "Add and remove members of invite rooms, and see every room."
	case .CreateInvites:
		return "Create invites", "Create invite codes, and revoke their own."
	case .ApproveRegistrations:
		return "Approve sign-ups", "Accept or decline sign-up requests."
	case .ManageRoles:
		return "Manage roles",
			"Create, edit and order roles below their own, with permissions they have " +
			"themselves, and give them to people who rank below them."
	case .ManageRegistration:
		return "Manage sign-up", "Admins only."
	case .KickMembers:
		return "Kick people",
			"End the sessions of people who rank below them, or stop their video for 10 minutes."
	case .BanMembers:
		return "Ban people",
			"Ban, with a reason, and unban people who rank below them. A ban also takes them out " +
			"of every encrypted room; an unban does not bring them back."
	case .RenameMembers:
		return "Rename people", "Rename people who rank below them, and lock the name."
	case .ManageMessages:
		return "Manage messages",
			"Delete messages of people who rank below them, in the rooms they are in, and handle " +
			"reports on them."
	}
	return "Unknown", ""
}

// "Manage rooms, Manage room members", "Every permission" for the built-in role, or "No
// permissions", in allocator.
serverPermissionsSummary :: proc(
	permissions: common.ServerPermissions,
	builtin: bool,
	allocator := context.temp_allocator,
) -> string {
	if builtin {
		return "Every permission"
	}
	builder := strings.builder_make(allocator)
	for permission in common.ServerPermission {
		if permission not_in permissions {
			continue
		}
		if strings.builder_len(builder) > 0 {
			strings.write_string(&builder, ", ")
		}
		label, _ := serverPermissionLabel(permission)
		strings.write_string(&builder, label)
	}
	if strings.builder_len(builder) == 0 {
		return "No permissions"
	}
	return strings.to_string(builder)
}

// ── The role form ─────────────────────────────────────────────────

// The open role form in Server settings → Admin → Roles: a new role (roleID 0) or an edit.
RoleEditorForm :: struct {
	open:          bool,
	roleID:        int,
	name:          [dynamic]u8,
	permissions:   common.ServerPermissions,
	builtin:       bool,
	// Delete takes two clicks.
	confirmDelete: bool,
	// The view scrolls the role and its form into view on its next frame.
	scrollTo:      bool,
}

RoleEditorForm_deinit :: proc(form: ^RoleEditorForm) {
	delete(form.name)
	form^ = {}
}

// Opens the role form for roleID (0 for a new role) on serverID, opening Server settings there
// first unless it is shown already. Needs ManageRoles, and a role that this account can manage.
State_openRoleEditor :: proc(state: ^State, serverID, roleID: int) -> bool {
	if !State_hasPermission(state, serverID, .ManageRoles) {
		return false
	}
	role: common.RoleSummary
	if roleID > 0 {
		found := State_findRole(state, serverID, roleID)
		if found == nil || State_roleManageReason(state, serverID, found^) != "" {
			return false
		}
		role = found^
	}
	if !State_serverSettingsVisible(state) || state.serverSettings.serverID != serverID {
		if !State_openServerSettings(state, serverID) {
			return false
		}
	}
	editor := &state.serverSettings.roleEditor
	editor.open = true
	editor.roleID = roleID
	clear(&editor.name)
	append(&editor.name, common.nameCleaned(role.name))
	editor.permissions = role.permissions
	editor.builtin = role.builtin
	editor.confirmDelete = false
	editor.scrollTo = true
	state.serverSettings.selectedRoleID = roleID
	return true
}

State_closeRoleEditor :: proc(state: ^State) {
	editor := &state.serverSettings.roleEditor
	editor.open = false
	editor.roleID = 0
	clear(&editor.name)
	editor.permissions = {}
	editor.builtin = false
	editor.confirmDelete = false
	editor.scrollTo = false
}

// Ticks or clears one permission in the open form. The built-in role's are fixed, only the
// delegable ones can be given to another role, and only by an account that holds them itself.
State_toggleRoleEditorPermission :: proc(state: ^State, permission: common.ServerPermission) {
	form := &state.serverSettings
	editor := &form.roleEditor
	if !editor.open ||
	   editor.builtin ||
	   permission not_in common.SERVER_PERMISSIONS_ASSIGNABLE ||
	   !State_hasPermission(state, form.serverID, permission) {
		return
	}
	editor.confirmDelete = false
	if permission in editor.permissions {
		editor.permissions -= {permission}
	} else {
		editor.permissions += {permission}
	}
}

// Create or Save. The form closes once the transport took the request; the answer shows as the
// Admin section's status. Returns false, with the reason as the status, when nothing was sent.
State_submitRoleEditor :: proc(state: ^State) -> bool {
	form := &state.serverSettings
	editor := &form.roleEditor
	if !form.open || !editor.open {
		return false
	}
	serverID := form.serverID
	name := strings.trim_space(string(editor.name[:]))
	permissions := editor.builtin ? common.SERVER_PERMISSIONS_ALL : editor.permissions
	errorMessage := State_sendAdminSaveRole(
		state,
		serverID,
		editor.roleID,
		name,
		permissions,
	)
	if len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, .SaveRole, 0, errorMessage)
		return false
	}
	State_closeRoleEditor(state)
	return true
}

// Delete…, then "Click again to delete". The built-in role has no Delete, and a role that gives
// something this account does not have cannot be deleted by it.
State_deleteRoleEditorRole :: proc(state: ^State) -> bool {
	form := &state.serverSettings
	editor := &form.roleEditor
	if !form.open || !editor.open || editor.roleID <= 0 || editor.builtin {
		return false
	}
	role := State_findRole(state, form.serverID, editor.roleID)
	if role != nil && !State_hasRolePermissions(state, form.serverID, role^) {
		return false
	}
	if !editor.confirmDelete {
		editor.confirmDelete = true
		return false
	}
	serverID, roleID := form.serverID, editor.roleID
	if errorMessage := State_sendAdminDeleteRole(state, serverID, roleID); len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, .DeleteRole, 0, errorMessage)
		return false
	}
	State_closeRoleEditor(state)
	return true
}

// ── The order of the roles (protocol 47) ──────────────────────────

// Up or Down: moves roleID one place in the order. The order on screen changes with the
// server's new list. Returns false when the role cannot move there, or, with the reason as the
// status, when nothing was sent.
State_moveRole :: proc(state: ^State, serverID, roleID: int, up: bool) -> bool {
	belowRoleID, ok := State_roleMoveTarget(state, serverID, roleID, up)
	if !ok {
		return false
	}
	form := &state.serverSettings
	if form.open && form.serverID == serverID {
		form.selectedRoleID = roleID
	}
	// One move at a time: the next one is relative to the order the server sends back.
	request := &state.adminRequest
	if request.pending && request.serverID == serverID && request.action == .MoveRole {
		return false
	}
	if errorMessage := State_sendAdminMoveRole(state, serverID, roleID, belowRoleID);
	   len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, .MoveRole, 0, errorMessage)
		return false
	}
	return true
}

// Picks a role in the list, for the keyboard: the arrow keys pick the next one up or down, with
// Alt they move the picked one.
State_selectRole :: proc(state: ^State, roleID: int) {
	state.serverSettings.selectedRoleID = roleID
}

State_selectNextRole :: proc(state: ^State, serverID: int, up: bool) {
	roles := State_roles(state, serverID)
	if len(roles) == 0 {
		return
	}
	form := &state.serverSettings
	index := -1
	for role, roleIndex in roles {
		if role.id == form.selectedRoleID {
			index = roleIndex
		}
	}
	switch {
	case index < 0:
		index = 0
	case up:
		index = max(index - 1, 0)
	case:
		index = min(index + 1, len(roles) - 1)
	}
	form.selectedRoleID = roles[index].id
}

// ── The member role picker ────────────────────────────────────────

// Opens the role picker under userID in Server settings → Admin (from the member's Roles…
// button or its context menu), opening the screen on serverID first unless it is shown. Needs
// ManageRoles and, for anyone but an admin, a member who ranks lower.
State_openMemberRoles :: proc(state: ^State, serverID, userID: int) -> bool {
	if !AdminActor_may(State_adminActor(state, serverID, userID), .ManageRoles) {
		return false
	}
	if _, known := State_directoryUser(state, serverID, userID); !known {
		return false
	}
	if !State_serverSettingsVisible(state) || state.serverSettings.serverID != serverID {
		if !State_openServerSettings(state, serverID) {
			return false
		}
	}
	state.serverSettings.memberRolesUserID = userID
	state.serverSettings.adminConfirm.scrollTo = true
	State_noteAdminMemberActed(state, serverID, userID)
	return true
}

State_closeMemberRoles :: proc(state: ^State) {
	state.serverSettings.memberRolesUserID = 0
}

// Why this account cannot give role to someone it may give roles to, or take it away, "" when
// it can. Taking one away needs no more than the rank the account has over its holder.
State_memberRoleReason :: proc(
	state: ^State,
	serverID: int,
	role: common.RoleSummary,
	held: bool,
) -> string {
	if held {
		return ""
	}
	if reason := State_roleManageReason(state, serverID, role); reason != "" {
		return reason
	}
	return State_hasRolePermissions(state, serverID, role) ? "" : ROLE_REASON_NOT_HELD
}

// Gives userID roleID or takes it away, sending the account's whole new set of roles other than
// admin. Returns false, with the reason as the status, when nothing was sent.
State_toggleMemberRole :: proc(state: ^State, serverID, userID, roleID: int) -> bool {
	if !AdminActor_may(State_adminActor(state, serverID, userID), .ManageRoles) {
		return false
	}
	user, known := State_directoryUser(state, serverID, userID)
	role := State_findRole(state, serverID, roleID)
	if !known || role == nil || role.builtin {
		return false
	}
	holds := slice.contains(user.roleIds[:], roleID)
	if State_memberRoleReason(state, serverID, role^, holds) != "" {
		return false
	}
	roleIDs := make([dynamic]int, 0, len(user.roleIds) + 1, context.temp_allocator)
	held := false
	for id in user.roleIds {
		if id == roleID {
			held = true
			continue
		}
		if other := State_findRole(state, serverID, id); other != nil && other.builtin {
			continue
		}
		append(&roleIDs, id)
	}
	if !held {
		append(&roleIDs, roleID)
	}
	if errorMessage := State_sendAdminSetUserRoles(state, serverID, userID, roleIDs[:]);
	   len(errorMessage) > 0 {
		State_adminRequestFailed(state, serverID, .SetUserRoles, userID, errorMessage)
		return false
	}
	return true
}

// ── View model ────────────────────────────────────────────────────

AdminRoleRow :: struct {
	roleID:           int,
	name:             string, // Borrowed from State
	permissionsLabel: string, // In the view allocator
	builtin:          bool,
	holders:          int,
	// Protocol 47: the account's own highest role, whether it can manage this one, and the
	// controls for that, disabled with the reason.
	isOwn:            bool,
	canManage:        bool,
	selected:         bool,
	up:               AdminControl,
	down:             AdminControl,
	edit:             AdminControl,
}

RolePermissionRow :: struct {
	permission: common.ServerPermission,
	label:      string,
	note:       string,
	checked:    bool,
	enabled:    bool,
}

RoleEditorView :: struct {
	open:          bool,
	roleID:        int,
	title:         string,
	builtin:       bool,
	note:          string,
	permissions:   []RolePermissionRow,
	saveLabel:     string,
	canDelete:     bool,
	deleteControl: AdminControl,
	confirmDelete: bool,
}

AdminMemberRoleRow :: struct {
	roleID: int,
	name:   string, // Borrowed from State
	held:   bool,
	// Protocol 47: why it cannot be given, or "".
	reason: string,
}

// Every role, highest rank first, with what it allows, how many accounts hold it, and what this
// account can do with it.
buildAdminRoleRows :: proc(
	state: ^State,
	serverID: int,
	allocator := context.temp_allocator,
) -> []AdminRoleRow {
	rows := make([dynamic]AdminRoleRow, 0, allocator)
	users: []common.UserSummary
	if index := State_serverDirectCacheIndex(state^, serverID); index >= 0 {
		users = state.serverDirectCaches[index].users[:]
	}
	selfRank := State_selfRank(state, serverID)
	form := &state.serverSettings
	selectedRoleID := form.open && form.serverID == serverID ? form.selectedRoleID : 0
	for role in State_roles(state, serverID) {
		holders := 0
		for user in users {
			if slice.contains(user.roleIds[:], role.id) {
				holders += 1
			}
		}
		row := AdminRoleRow {
			roleID           = role.id,
			name             = role.name,
			permissionsLabel = serverPermissionsSummary(
				role.permissions,
				role.builtin,
				allocator,
			),
			builtin          = role.builtin,
			holders          = holders,
			isOwn            = role.position == selfRank,
			selected         = role.id == selectedRoleID,
		}
		reason := State_roleManageReason(state, serverID, role)
		row.canManage = reason == ""
		row.edit = {label = "Edit…", enabled = row.canManage, reason = reason}
		row.up = {label = "Up", hidden = role.builtin}
		row.down = {label = "Down", hidden = role.builtin}
		_, row.up.enabled = State_roleMoveTarget(state, serverID, role.id, true)
		_, row.down.enabled = State_roleMoveTarget(state, serverID, role.id, false)
		if !row.up.enabled {
			row.up.reason = row.canManage ? ROLE_REASON_TOP : reason
		}
		if !row.down.enabled {
			row.down.reason = row.canManage ? ROLE_REASON_BOTTOM : reason
		}
		append(&rows, row)
	}
	return rows[:]
}

buildRoleEditorView :: proc(
	state: ^State,
	allocator := context.temp_allocator,
) -> (
	view: RoleEditorView,
) {
	serverID := state.serverSettings.serverID
	editor := &state.serverSettings.roleEditor
	if !editor.open {
		return
	}
	isAdmin := State_isServerAdmin(state, serverID)
	view.open = true
	view.roleID = editor.roleID
	view.builtin = editor.builtin
	switch {
	case editor.builtin:
		view.title = "The admin role"
		view.note =
			"Built in: it holds every permission and cannot be renamed or deleted. Admins " +
			"are given it with Make admin."
	case editor.roleID == 0:
		view.title = "New role"
		view.note =
			"It will rank below every other role. Give it to accounts with their Roles… button."
	case:
		view.title = "Edit role"
		view.note = "Accounts holding the role get the change at once."
	}
	rows := make([dynamic]RolePermissionRow, 0, len(common.ServerPermission), allocator)
	for permission in common.SERVER_PERMISSIONS_ASSIGNABLE {
		label, note := serverPermissionLabel(permission)
		holds := isAdmin || State_hasPermission(state, serverID, permission)
		append(
			&rows,
			RolePermissionRow {
				permission = permission,
				label = label,
				note = holds ? note : ROLE_PERMISSION_NOT_HELD_NOTE,
				checked = editor.builtin || permission in editor.permissions,
				enabled = !editor.builtin && holds,
			},
		)
	}
	view.permissions = rows[:]
	view.saveLabel = editor.roleID == 0 ? "Create" : "Save"
	view.canDelete = editor.roleID > 0 && !editor.builtin
	view.confirmDelete = editor.confirmDelete
	view.deleteControl = {
		label   = editor.confirmDelete ? "Click again to delete" : "Delete…",
		enabled = true,
	}
	if role := State_findRole(state, serverID, editor.roleID);
	   role != nil && !State_hasRolePermissions(state, serverID, role^) {
		view.deleteControl.enabled = false
		view.deleteControl.reason = ROLE_REASON_NOT_HELD
	}
	return
}

// What the role form says of a permission that this account does not hold itself.
ROLE_PERMISSION_NOT_HELD_NOTE :: "You do not have this yourself, so you cannot change it."

// The server's roles, ticked where userID holds them, with why one cannot be given.
buildAdminMemberRoleRows :: proc(
	state: ^State,
	serverID, userID: int,
	allocator := context.temp_allocator,
) -> []AdminMemberRoleRow {
	rows := make([dynamic]AdminMemberRoleRow, 0, allocator)
	user, known := State_directoryUser(state, serverID, userID)
	if !known {
		return rows[:]
	}
	for role in State_roles(state, serverID) {
		if role.builtin {
			continue
		}
		held := slice.contains(user.roleIds[:], role.id)
		append(
			&rows,
			AdminMemberRoleRow {
				roleID = role.id,
				name = role.name,
				held = held,
				reason = State_memberRoleReason(state, serverID, role, held),
			},
		)
	}
	return rows[:]
}
