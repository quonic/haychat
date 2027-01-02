package client

import "../common"

// Rank (protocol 47, #113): what a role other than admin may do to accounts and roles.
//
// The role list is the order: RoleSummary.position, the smaller the higher, admin alone at the
// top. An account ranks by its highest role, below every role without one. Kicking, banning,
// renaming, giving roles and deleting messages need the permission and a target that ranks
// strictly lower; admins act as they always did. The server checks all of it in the statement
// that makes the change; the client decides which controls it offers, and everything that asks
// goes through these procedures:
//
// - State_adminActor / AdminActor_may: may this account use a permission on that account. The
//   Members table, the context menus and the forms they open (adminUserControls, admin_ui.odin)
//   and State_moderatesRoomMessagesOf (room_permissions.odin, for its rank) rest on it.
// - State_roleManageReason: may it change that role; State_roleMoveTarget: where Up and Down
//   would put it.
//
// All of it is read from the directory and the role list each time, so a role that is moved,
// given or taken away changes the controls with the message that says so.

// The permissions that act on accounts: what a role needs to see the Members table.
ADMIN_MEMBERS_PERMISSIONS :: common.ServerPermissions {
	.ManageRoles,
	.KickMembers,
	.BanMembers,
	.RenameMembers,
}

ROLE_REASON_RANK :: "This role does not rank below your own."
ROLE_REASON_NOT_HELD :: "This role gives something you do not have yourself."
ROLE_REASON_TOP :: "No role that you can manage is above it."
ROLE_REASON_BOTTOM :: "It ranks lowest already."

// The rank of user: the smallest position among its roles. A role that roles does not list (the
// list is still on its way) counts as unknownRank.
accountRank :: proc(
	user: common.UserSummary,
	roles: []common.RoleSummary,
	unknownRank: int,
) -> int {
	if user.isAdmin {
		return 0
	}
	rank := common.ACCOUNT_RANK_NONE
	for roleID in user.roleIds {
		position := unknownRank
		for role in roles {
			if role.id == roleID {
				position = role.position
				break
			}
		}
		rank = min(rank, position)
	}
	return rank
}

// The signed-in account's rank on serverID. Its own unknown roles count for nothing, so that no
// control is offered on a guess.
State_selfRank :: proc(state: ^State, serverID: int) -> int {
	if State_isServerAdmin(state, serverID) {
		return 0
	}
	self, known := State_directoryUser(state, serverID, State_selfUserID(state, serverID))
	if !known {
		return common.ACCOUNT_RANK_NONE
	}
	return accountRank(self, State_roles(state, serverID), common.ACCOUNT_RANK_NONE)
}

// Whether the signed-in account outranks userID, as the server's DATABASE_OUTRANKS_* decides: an
// admin always, anyone else only when its rank is strictly higher. An account the directory does
// not list has no role that anyone was told of; an unknown role of a listed one counts as high.
State_outranks :: proc(state: ^State, serverID, userID: int) -> bool {
	if State_isServerAdmin(state, serverID) {
		return true
	}
	rank := common.ACCOUNT_RANK_NONE
	if user, known := State_directoryUser(state, serverID, userID); known {
		rank = accountRank(user, State_roles(state, serverID), 0)
	}
	return State_selfRank(state, serverID) < rank
}

// Who acts, seen from one account: the signed-in account's admin role and permissions, whether
// that account is its own and whether it outranks it.
AdminActor :: struct {
	isAdmin:     bool,
	permissions: common.ServerPermissions,
	isSelf:      bool,
	outranks:    bool,
}

State_adminActor :: proc(state: ^State, serverID, userID: int) -> AdminActor {
	return AdminActor {
		isAdmin = State_isServerAdmin(state, serverID),
		permissions = State_serverPermissions(state, serverID),
		isSelf = userID == State_selfUserID(state, serverID),
		outranks = State_outranks(state, serverID, userID),
	}
}

// Whether the actor may use permission on the account. What an admin still may not do (a kick of
// another admin, say) is the controls' to say.
AdminActor_may :: proc(actor: AdminActor, permission: common.ServerPermission) -> bool {
	return actor.isAdmin || (permission in actor.permissions && !actor.isSelf && actor.outranks)
}

// The control for something permission allows: hidden without the permission, and disabled with
// the reason when the account is out of reach.
AdminActor_control :: proc(
	actor: AdminActor,
	label: string,
	permission: common.ServerPermission,
	selfReason: string,
) -> AdminControl {
	switch {
	case AdminActor_may(actor, permission):
		return {label = label, enabled = true}
	case permission not_in actor.permissions:
		return {label = label, hidden = true}
	case actor.isSelf:
		return {label = label, reason = selfReason}
	}
	return {label = label, reason = ADMIN_REASON_OUTRANKED}
}

// Why the signed-in account cannot edit, move or delete role, or "" when it can: ManageRoles
// reaches the roles strictly below one's own rank. An admin may open the built-in role too,
// where nothing can be changed.
State_roleManageReason :: proc(state: ^State, serverID: int, role: common.RoleSummary) -> string {
	if State_isServerAdmin(state, serverID) {
		return ""
	}
	if !State_hasPermission(state, serverID, .ManageRoles) ||
	   role.position <= State_selfRank(state, serverID) {
		return ROLE_REASON_RANK
	}
	return ""
}

// Whether the signed-in account has every server permission role gives, which it needs to give
// the role to someone or to delete it. The role's grants in rooms are the server's to check.
State_hasRolePermissions :: proc(state: ^State, serverID: int, role: common.RoleSummary) -> bool {
	return role.permissions <= State_serverPermissions(state, serverID)
}

// The role below which roleID lands when it moves one place up or down, and whether it may: not
// above the highest place below one's own rank, not below the last, and admin never.
State_roleMoveTarget :: proc(
	state: ^State,
	serverID, roleID: int,
	up: bool,
) -> (
	belowRoleID: int,
	ok: bool,
) {
	roles := State_roles(state, serverID)
	index := -1
	for role, roleIndex in roles {
		if role.id == roleID {
			index = roleIndex
			break
		}
	}
	if index < 0 ||
	   roles[index].builtin ||
	   !State_hasPermission(state, serverID, .ManageRoles) ||
	   State_roleManageReason(state, serverID, roles[index]) != "" {
		return 0, false
	}
	if !up {
		return index + 1 < len(roles) ? roles[index + 1].id : 0, index + 1 < len(roles)
	}
	// One up is below the role above the next one, which may be one's own highest role.
	if index < 2 || roles[index - 2].position < State_selfRank(state, serverID) {
		return 0, false
	}
	return roles[index - 2].id, true
}

// The signed-in account's highest role, or "" without one.
State_selfHighestRoleName :: proc(state: ^State, serverID: int) -> string {
	rank := State_selfRank(state, serverID)
	for role in State_roles(state, serverID) {
		if role.position == rank {
			return role.name
		}
	}
	return ""
}

// A role, a rank or a permission changed: close the forms of Server settings that this account
// may not use any more, so that nobody fills in one that can only be refused.
State_closeUnavailableAdminForms :: proc(state: ^State, serverID: int) {
	form := &state.serverSettings
	if !form.open || form.serverID != serverID {
		return
	}
	confirm := &form.adminConfirm
	if confirm.kind != .None {
		actor := State_adminActor(state, serverID, confirm.userID)
		if !AdminActor_may(actor, adminConfirmPermission(confirm.kind)) {
			State_cancelAdminConfirm(state)
		}
	}
	if form.memberRolesUserID > 0 {
		actor := State_adminActor(state, serverID, form.memberRolesUserID)
		if !AdminActor_may(actor, .ManageRoles) {
			State_closeMemberRoles(state)
		}
	}
	if !State_isServerAdmin(state, serverID) {
		State_closeReplaceAccount(state)
	}
	if editor := &form.roleEditor; editor.open {
		allowed := State_hasPermission(state, serverID, .ManageRoles)
		if role := State_findRole(state, serverID, editor.roleID); role != nil {
			allowed &&= State_roleManageReason(state, serverID, role^) == ""
		}
		if !allowed {
			State_closeRoleEditor(state)
		}
	}
}
