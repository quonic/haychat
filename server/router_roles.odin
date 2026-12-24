package server

import "../common"
import "base:runtime"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"

// Roles and server permissions (protocol 23, #95). Requests are checked for shape here and
// become one DatabaseRoleRequest, whose statement (database_roles.odin) checks the requester's
// right (ManageRoles and its rank, protocol 47) and the guards in the same statement as the
// change. The router fans out:
//
// - ServerRoleList to the requester of ClientAdminListRoles (any authenticated account), and
//   (protocol 47, #113) to every authenticated session when a role was moved: a move changes
//   the position of every role, and a client must never act on half of it.
// - ServerAdminActionResult (SaveRole, DeleteRole, MoveRole, SetUserRoles) to the session that
//   asked; a refusal is a ServerProtocolError sentence (MainRouterState_adminRefusalMessage).
// - ServerRoleUpdated / ServerRoleDeleted to every authenticated session when a role changed.
// - ServerUserUpdated (the account's UserSummary with its new roleIds) to every authenticated
//   session after SetUserRoles changed something.
// - ServerAccountUpdated to every session of each account whose effective permissions changed.

ROLE_INVALID_REQUEST_MESSAGE :: "Invalid role request"

// Whether a ClientAdminSaveRole is well formed: a valid name, a known role ID or 0, and
// permissions inside SERVER_PERMISSIONS_ALL. Whether it may hold more than
// SERVER_PERMISSIONS_ASSIGNABLE (only the built-in role) is the statement's call, since only the
// database knows which role is built in; the router refuses it outright for a create and for
// anything but the whole set.
roleSaveRequestIsValid :: proc(request: common.ClientAdminSaveRolePayload) -> bool {
	if request.roleId < 0 {
		return false
	}
	if !common.roleNameIsValid(request.name) {
		return false
	}
	if request.permissions - common.SERVER_PERMISSIONS_ALL != {} {
		return false
	}
	// Admin-only permissions are only ever sent back whole, for the built-in role; the statement
	// refuses them for any other role (admin_only).
	extra := request.permissions - common.SERVER_PERMISSIONS_ASSIGNABLE
	if extra != {} &&
	   (request.roleId == 0 || request.permissions != common.SERVER_PERMISSIONS_ALL) {
		return false
	}
	return true
}

// Whether a ClientAdminSetUserRoles names a user and at most SERVER_ROLES_MAX distinct positive
// role IDs.
roleSetUserRolesRequestIsValid :: proc(request: common.ClientAdminSetUserRolesPayload) -> bool {
	if request.userId <= 0 || len(request.roleIds) > common.SERVER_ROLES_MAX {
		return false
	}
	for roleID, index in request.roleIds {
		if roleID <= 0 {
			return false
		}
		for other in request.roleIds[:index] {
			if other == roleID {
				return false
			}
		}
	}
	return true
}

@(private = "file")
MainRouterState_enqueueRoleRequest :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	request: common.DatabaseRoleRequest,
	adminAction: common.AdminAction,
) {
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		request,
		PendingDBRequest {
			requestType = .RoleAction,
			targetUserID = request.targetUserId,
			adminAction = adminAction,
			roleAction = request.action,
			roleID = request.roleId,
			name = strings.clone(request.name),
		},
	)
}

MainRouterState_handleClientAdminListRoles :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminListRolesPayload
	if cbor.unmarshal(payload, &req) != nil {
		MainRouterState_sendProtocolError(pm, state, peerID, ROLE_INVALID_REQUEST_MESSAGE)
		return
	}
	actorUserID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoleRequest{action = .List, actorUserId = actorUserID},
		PendingDBRequest{requestType = .ListRoles},
	)
}

MainRouterState_handleClientAdminSaveRole :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminSaveRolePayload
	defer common.ClientAdminSaveRolePayload_deinit(&req)
	decoded := cbor.unmarshal(payload, &req) == nil
	if !decoded || !roleSaveRequestIsValid(req) {
		problem := decoded ? common.nameProblem(req.name) : ""
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			len(problem) > 0 ? problem : ROLE_INVALID_REQUEST_MESSAGE,
		)
		return
	}
	actorUserID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	MainRouterState_enqueueRoleRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoleRequest {
			action = .Save,
			actorUserId = actorUserID,
			roleId = req.roleId,
			name = strings.clone(req.name),
			permissions = req.permissions,
		},
		.SaveRole,
	)
}

// Protocol 47 (#113): a role directly below another, or below admin (the top).
MainRouterState_handleClientAdminMoveRole :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminMoveRolePayload
	if cbor.unmarshal(payload, &req) != nil ||
	   req.roleId <= 0 ||
	   req.belowRoleId <= 0 ||
	   req.roleId == req.belowRoleId {
		MainRouterState_sendProtocolError(pm, state, peerID, ROLE_INVALID_REQUEST_MESSAGE)
		return
	}
	actorUserID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	MainRouterState_enqueueRoleRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoleRequest {
			action = .Move,
			actorUserId = actorUserID,
			roleId = req.roleId,
			belowRoleId = req.belowRoleId,
		},
		.MoveRole,
	)
}

MainRouterState_handleClientAdminDeleteRole :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminDeleteRolePayload
	if cbor.unmarshal(payload, &req) != nil || req.roleId <= 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, ROLE_INVALID_REQUEST_MESSAGE)
		return
	}
	actorUserID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	MainRouterState_enqueueRoleRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoleRequest {
			action = .Delete,
			actorUserId = actorUserID,
			roleId = req.roleId,
		},
		.DeleteRole,
	)
}

MainRouterState_handleClientAdminSetUserRoles :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminSetUserRolesPayload
	defer common.ClientAdminSetUserRolesPayload_deinit(&req)
	if cbor.unmarshal(payload, &req) != nil || !roleSetUserRolesRequestIsValid(req) {
		MainRouterState_sendProtocolError(pm, state, peerID, ROLE_INVALID_REQUEST_MESSAGE)
		return
	}
	actorUserID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	roleIDs := make([dynamic]int, 0, len(req.roleIds))
	append(&roleIDs, ..req.roleIds[:])
	MainRouterState_enqueueRoleRequest(
		pm,
		state,
		peerID,
		common.DatabaseRoleRequest {
			action = .SetUserRoles,
			actorUserId = actorUserID,
			targetUserId = req.userId,
			roleIds = roleIDs,
		},
		.SetUserRoles,
	)
}

MainRouterState_handleRoleListResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseRoleResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	MainRouterState_sendPeerMessage(
		pm,
		state,
		request.peerID,
		.ServerRoleList,
		common.ServerRoleListPayload{roles = result.roles},
	)
}

// Sends every authenticated session the same message.
@(private = "file")
MainRouterState_sendToEveryAuthenticatedSession :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	messageType: common.MessageType,
	payload: any,
) {
	for recipientPeerID, recipientSession in state.peerSessions {
		if recipientSession.isAuthenticated {
			MainRouterState_sendPeerMessage(pm, state, recipientPeerID, messageType, payload)
		}
	}
}

// ServerRoleUpdated to every session: the role is new or changed, by an admin or (#75) in the
// database.
MainRouterState_sendRoleUpdated :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	role: common.RoleSummary,
) {
	MainRouterState_noteKnownRole(state, role)
	MainRouterState_sendToEveryAuthenticatedSession(
		pm,
		state,
		.ServerRoleUpdated,
		common.ServerRoleUpdatedPayload{role = role},
	)
}

// ServerRoleDeleted to every session; clients take the role off its holders themselves.
MainRouterState_sendRoleDeleted :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	roleID: int,
) {
	MainRouterState_noteKnownRoleDeleted(state, roleID)
	MainRouterState_sendToEveryAuthenticatedSession(
		pm,
		state,
		.ServerRoleDeleted,
		common.ServerRoleDeletedPayload{roleId = roleID},
	)
}

// Tells each account whose effective permissions changed its new set, on every session.
MainRouterState_sendPermissionsChanged :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	affected: []common.DatabaseAccountPermissions,
) {
	for account in affected {
		MainRouterState_noteKnownPermissions(state, account.userId, account.permissions)
		MainRouterState_sendMessageToUserID(
			pm,
			state,
			account.userId,
			.ServerAccountUpdated,
			common.ServerAccountUpdatedPayload {
				isAdmin = account.isAdmin,
				nickname = account.nickname,
				nicknameLocked = account.nicknameLocked,
				permissions = account.permissions,
				isRestricted = MainRouterState_userIsRestricted(state, account.userId),
			},
		)
		MainRouterState_setUserSessionPermissions(pm, state, account.userId, account.permissions)
	}
}

// The sentence ServerAdminActionResult carries for a role action. Heap allocated; the caller
// frees it.
MainRouterState_roleSuccessMessage :: proc(
	request: PendingDBRequest,
	result: common.DatabaseRoleResult,
) -> string {
	// The router loop never frees the temporary allocator, which nameInText uses.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	roleName := common.nameInText(result.role.name)
	nickname := common.nameInText(result.user.nickname)
	#partial switch request.adminAction {
	case .SaveRole:
		if !result.changed {
			return fmt.aprintf("The role %s is unchanged", roleName)
		}
		if request.roleID == 0 {
			return fmt.aprintf("Created the role %s", roleName)
		}
		return fmt.aprintf("Saved the role %s", roleName)
	case .DeleteRole:
		return strings.clone("Deleted the role")
	case .MoveRole:
		if !result.changed {
			return fmt.aprintf("The role %s is already there", roleName)
		}
		return fmt.aprintf("Moved the role %s", roleName)
	case .SetUserRoles:
		if !result.changed {
			return fmt.aprintf("The roles of %s are unchanged", nickname)
		}
		return fmt.aprintf("Updated the roles of %s", nickname)
	}
	return strings.clone("Done")
}

MainRouterState_handleRoleActionResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseRoleResult)
	if MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK) {
		return
	}
	if result.outcome != .Applied {
		MainRouterState_sendProtocolError(
			pm,
			state,
			request.peerID,
			MainRouterState_adminRefusalMessage(request.adminAction, result.outcome),
		)
		return
	}

	message := MainRouterState_roleSuccessMessage(request, result)
	defer delete(message)
	answer := common.ServerAdminActionResultPayload {
		action  = request.adminAction,
		message = message,
	}
	#partial switch request.roleAction {
	case .Save:
		answer.roleId = result.role.id
	case .Delete, .Move:
		answer.roleId = request.roleID
	case .SetUserRoles:
		answer.userId = result.user.id
	}
	MainRouterState_sendPeerMessage(pm, state, request.peerID, .ServerAdminActionResult, answer)
	if !result.changed {
		return
	}

	#partial switch request.roleAction {
	case .Save:
		MainRouterState_sendRoleUpdated(pm, state, result.role)
	case .Delete:
		MainRouterState_sendRoleDeleted(pm, state, request.roleID)
	case .Move:
		for role in result.roles {
			MainRouterState_noteKnownRole(state, role)
		}
		MainRouterState_sendToEveryAuthenticatedSession(
			pm,
			state,
			.ServerRoleList,
			common.ServerRoleListPayload{roles = result.roles},
		)
	case .SetUserRoles:
		MainRouterState_noteKnownRoleIDs(state, result.user.id, result.user.roleIds[:])
		MainRouterState_broadcastUserUpdated(pm, state, result.user)
	}
	MainRouterState_sendPermissionsChanged(pm, state, result.affected[:])

	// Protocol 24 (#96): the Role room memberships the statement changed, then fresh room lists
	// for every account whose room permissions may have moved: the target or the deleted role's
	// holders (their role grants), and the accounts whose server permissions changed (those imply
	// room ones).
	MainRouterState_sendRoleRoomMembershipChanges(
		pm,
		state,
		result.membershipChanges[:],
		request.peerID,
	)
	resend := make([dynamic]int, 0, len(result.roomPermissionUserIDs) + len(result.affected))
	defer delete(resend)
	append(&resend, ..result.roomPermissionUserIDs[:])
	for account in result.affected {
		if !MainRouterState_hasRecipientUserID(resend[:], account.userId) {
			append(&resend, account.userId)
		}
	}
	MainRouterState_resendRoomLists(pm, state, resend[:])
}
