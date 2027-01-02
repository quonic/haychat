package server

import "../common"
import "base:runtime"
import "core:fmt"
import "core:strings"
import "core:time"

// Admin actions on accounts (protocol 14): ClientAdminSetRole, ClientAdminRenameUser,
// ClientAdminKickUser and ClientAdminBanUser, and the banned sign-in. Each request is checked
// for shape here and then becomes one DatabaseAdminUserRequest, whose statement
// (database_admin.odin) checks the requester's right (the admin role, or since protocol 47 the
// action's permission and rank) and the guards in the same statement as the change. The router
// only fans the result out:
//
// - ServerAdminActionResult to the session that asked; a refusal is a ServerProtocolError with
//   a sentence for people, and the session stays up.
// - ServerUserUpdated (the target's full UserSummary) to every authenticated session when a role,
//   ban, or name changed.
// - ServerAccountUpdated to every session of the target when its role, name, or name lock
//   changed (#41), so its client updates without reconnecting.
// - Kick and ban: ServerSessionEnded and then a disconnect for every session of the target,
//   which also leave voice and go offline (MainRouterState_endUserSessions).
// - Stop video (protocol 58, #230): the target's streams end and it may start none for a while
//   (MainRouterState_videoStopUser, video.odin). Its sessions, voice and chat go on.
// - Ban (protocol 32, #72): for every encrypted room the ban's transaction removed the account
//   from, ServerRoomLog with the server's unsigned Remove and ServerRoomMembershipChanged, as
//   for an admin's ClientRemoveRoomMember; ServerAdminActionResult.failedRoomIds names the
//   encrypted rooms it could not change.
//
// The request outlives its requester's session (removePendingRequestsForPeer): what the database
// applied, and the moderation log lists, is always carried out, and only the answer needs the
// session that asked.

// The ServerAuthFailure message for a banned account, followed by ": reason" when the ban has
// one. Clients match the prefix (client/connection.odin), so keep it stable.
SERVER_BANNED_MESSAGE :: "This account is banned from this server"

ADMIN_INVALID_REQUEST_MESSAGE :: "Invalid admin request"

// Refuses the sign-in of a banned account: ServerAuthFailure with the ban message, then a
// disconnect. The session never counted as authenticated, so there is no presence to settle.
MainRouterState_refuseBannedSignIn :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	reason: string,
) {
	message := len(reason) > 0 ? fmt.aprintf("%s: %s", SERVER_BANNED_MESSAGE, reason) : ""
	defer delete(message)
	MainRouterState_sendAuthFailure(
		pm,
		state,
		peerID,
		len(message) > 0 ? message : SERVER_BANNED_MESSAGE,
	)
	if session, sessionOK := &state.peerSessions[peerID]; sessionOK {
		session.transport.phase = .Failed
	}
	MainRouterState_disconnectPeer(pm, peerID)
}

// Queues the admin statement for an action that passed its shape checks. nickname and reason
// are borrowed and cloned.
@(private = "file")
MainRouterState_enqueueAdminUserAction :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	action: common.AdminAction,
	targetUserID: int,
	flag: bool,
	nickname: string = "",
	reason: string = "",
) {
	actorUserID, ok := MainRouterState_authenticatedUserForAdminRequest(pm, state, peerID)
	if !ok {
		return
	}
	session, _ := MainRouterState_getPeerSession(state, peerID)
	request := common.DatabaseAdminUserRequest {
		action       = action,
		actorUserId  = actorUserID,
		targetUserId = targetUserID,
		nickname     = strings.clone(nickname),
		reason       = strings.clone(reason),
		// Protocol 32: a ban replays the logs of the account's encrypted rooms.
		serverIdentityPublicKey = state.serverIdentityPublicKey,
	}
	#partial switch action {
	case .SetRole:
		request.isAdmin = flag
	case .Rename:
		request.locked = flag
	case .Ban:
		request.banned = flag
	}
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		request,
		PendingDBRequest {
			requestType = .AdminUserAction,
			sessionID = session.sessionID,
			requesterUserID = actorUserID,
			targetUserID = targetUserID,
			adminAction = action,
			adminFlag = flag,
			name = strings.clone(nickname),
			description = strings.clone(reason),
		},
	)
}

MainRouterState_handleClientAdminSetRole :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminSetRolePayload
	if !routerDecode(payload, &req) || req.userId <= 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	MainRouterState_enqueueAdminUserAction(pm, state, peerID, .SetRole, req.userId, req.isAdmin)
}

MainRouterState_handleClientAdminRenameUser :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminRenameUserPayload
	defer common.ClientAdminRenameUserPayload_deinit(&req)
	if !routerDecode(payload, &req) || req.userId <= 0 {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	// Empty keeps the name and changes only the lock.
	if len(req.nickname) > 0 && !common.nicknameIsValid(req.nickname) {
		problem := common.nameProblem(req.nickname)
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			len(problem) > 0 ? problem : ADMIN_INVALID_REQUEST_MESSAGE,
		)
		return
	}
	MainRouterState_enqueueAdminUserAction(
		pm,
		state,
		peerID,
		.Rename,
		req.userId,
		req.locked,
		nickname = req.nickname,
	)
}

MainRouterState_handleClientAdminKickUser :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminKickUserPayload
	defer common.ClientAdminKickUserPayload_deinit(&req)
	if !routerDecode(payload, &req) {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	MainRouterState_requestKickOrVideoStop(pm, state, peerID, .Kick, req.userId, &req.reason)
}

MainRouterState_handleClientAdminStopVideo :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminStopVideoPayload
	defer common.ClientAdminStopVideoPayload_deinit(&req)
	if !routerDecode(payload, &req) {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	MainRouterState_requestKickOrVideoStop(pm, state, peerID, .StopVideo, req.userId, &req.reason)
}

// A kick, or a video stop, which has the same checks and limit. Normalizes reason.
@(private = "file")
MainRouterState_requestKickOrVideoStop :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	action: common.AdminAction,
	userID: int,
	reason: ^string,
) {
	if userID <= 0 || !common.adminReasonIsValid(reason^) {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	if !MainRouterState_allowAdminRemoval(pm, state, peerID) {
		return
	}
	common.normalizeReason(reason)
	MainRouterState_enqueueAdminUserAction(
		pm,
		state,
		peerID,
		action,
		userID,
		false,
		reason = reason^,
	)
}

MainRouterState_handleClientAdminBanUser :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	req: common.ClientAdminBanUserPayload
	defer common.ClientAdminBanUserPayload_deinit(&req)
	if !routerDecode(payload, &req) ||
	   req.userId <= 0 ||
	   !common.adminReasonIsValid(req.reason) {
		MainRouterState_sendProtocolError(pm, state, peerID, ADMIN_INVALID_REQUEST_MESSAGE)
		return
	}
	if !MainRouterState_allowAdminRemoval(pm, state, peerID) {
		return
	}
	common.normalizeReason(&req.reason)
	// Whether a ban needs a reason depends on the requester's role, which the statement knows.
	// An unban's is only written to the moderation log.
	MainRouterState_enqueueAdminUserAction(
		pm,
		state,
		peerID,
		.Ban,
		req.userId,
		req.banned,
		reason = req.reason,
	)
}

// Every kick, video stop and ban writes to the moderation log, also when it changes nothing, so
// a session may ask for only so many. False when the minute's are used up, and refused.
MainRouterState_allowAdminRemoval :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
) -> bool {
	session, ok := &state.peerSessions[peerID]
	if !ok || !session.isAuthenticated {
		return true // MainRouterState_enqueueAdminUserAction refuses it by name.
	}
	if MainRouterState_takeAdminRemoval(session, time.tick_now()) {
		return true
	}
	MainRouterState_sendProtocolError(pm, state, peerID, common.ADMIN_REMOVALS_LIMIT_MESSAGE)
	return false
}

// Counts one kick, video stop, ban or unban against session's limit at now.
MainRouterState_takeAdminRemoval :: proc(session: ^RouterPeerSession, now: time.Tick) -> bool {
	if session.adminRemovals == 0 ||
	   time.tick_diff(session.adminRemovalWindow, now) >= time.Minute {
		session.adminRemovalWindow = now
		session.adminRemovals = 0
	}
	if session.adminRemovals >= common.ADMIN_REMOVALS_PER_MINUTE {
		return false
	}
	session.adminRemovals += 1
	return true
}

// The sentence for a refused admin action.
MainRouterState_adminRefusalMessage :: proc(
	action: common.AdminAction,
	outcome: common.DatabaseAdminOutcome,
) -> string {
	switch outcome {
	case .Applied:
		return ""
	case .NotAdmin:
		return "Admin permission required"
	case .UnknownUser:
		return "Unknown user"
	case .SelfTarget:
		#partial switch action {
		case .Kick:
			return "You cannot kick yourself"
		case .StopVideo:
			return "You cannot stop your own video this way"
		case .Ban:
			return "You cannot ban yourself"
		case .Rename:
			return "You cannot rename yourself here"
		case .SetUserRoles:
			return "You cannot change your own roles"
		case .ReplaceAccount:
			return(
				"This is the account you are using right now. Sign in with your new account and " +
				"do it there, or ask another admin." \
			)
		}
		return "You cannot remove your own admin role"
	case .AdminTarget:
		if action == .SetRestricted {
			return "Admins cannot be restricted"
		}
		if action == .Kick {
			return "Remove the admin role before kicking an admin"
		}
		if action == .StopVideo {
			return "Remove the admin role before stopping an admin's video"
		}
		return "Remove the admin role before banning an admin"
	case .LastAdmin:
		return "The server must keep at least one admin"
	case .NicknameTaken:
		return "That name is already in use on this server"
	case .BannedTarget:
		if action == .ReplaceAccount {
			return "The new account is banned. Unban it first."
		}
		return "Unban the account before making it an admin"
	case .UnknownRole:
		return "Unknown role"
	case .BuiltinRole:
		if action == .DeleteRole {
			return "The admin role cannot be deleted"
		}
		if action == .MoveRole {
			return "The admin role always ranks highest"
		}
		return "The admin role cannot be renamed or given fewer permissions"
	case .RoleNameTaken:
		return "Another role already has that name"
	case .AdminOnlyPermission:
		return "Only the admin role can hold that permission"
	case .TooManyRoles:
		return "The server already has as many roles as it keeps"
	case .NotPermitted:
		#partial switch action {
		case .Kick:
			return "You do not have permission to kick people"
		case .StopVideo:
			return "You do not have permission to stop people's video"
		case .Ban:
			return "You do not have permission to ban or unban people"
		case .Rename:
			return "You do not have permission to rename people"
		}
		return "You do not have permission to manage roles"
	case .Outranked:
		#partial switch action {
		case .Kick:
			return "You can only kick people who rank below you"
		case .StopVideo:
			return "You can only stop the video of people who rank below you"
		case .Ban:
			return "You can only ban or unban people who rank below you"
		case .Rename:
			return "You can only rename people who rank below you"
		}
		return "You can only change the roles of people who rank below you"
	case .ReasonRequired:
		return "A ban needs a reason"
	case .RoleOutranks:
		if action == .SetUserRoles {
			return "You can only give roles that rank below your own"
		}
		return "You can only manage roles that rank below your own"
	case .NotGrantable:
		#partial switch action {
		case .DeleteRole:
			return "This role gives something you do not have yourself, so you cannot delete it"
		case .SetUserRoles:
			return "You can only give a role if you have all of its permissions and rooms yourself"
		}
		return "You can only add or remove permissions that you have yourself"
	case .HolderOutranks:
		if action == .DeleteRole {
			return "Someone who does not rank below you has this role"
		}
		return "This would change what someone who does not rank below you may do"
	case .SameAccount:
		return "This is one account. Choose the new account of the same person."
	case .AlreadyReplaced:
		return REPLACED_ALREADY_MESSAGE
	case .RestrictedRoom:
		return(
			"This account is restricted, and the role opens a room whose members " +
			"you do not manage"
		)
	}
	return "The server refused the admin request"
}

// The sentence ServerAdminActionResult carries for a success. managesRooms is whether the
// requester may know which rooms the account is in (ManageRoomMembers); anyone else is told of
// a ban's encrypted rooms only when an admin has to look after them. Heap allocated; the caller
// frees it (the router loop never frees the temporary allocator).
MainRouterState_adminSuccessMessage :: proc(
	request: PendingDBRequest,
	result: common.DatabaseAdminUserResult,
	managesRooms: bool,
) -> string {
	// The router loop never frees the temporary allocator, which nameInText uses.
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	nickname := common.nameInText(result.user.nickname)
	switch request.adminAction {
	case .SetRole:
		if request.adminFlag {
			return fmt.aprintf("%s is an admin", nickname)
		}
		return fmt.aprintf("%s is no longer an admin", nickname)
	case .Rename:
		if result.previousNickname != result.user.nickname {
			return fmt.aprintf(
				"Renamed %s to %s%s",
				common.nameInText(result.previousNickname),
				nickname,
				result.nicknameLocked ? "; the name is locked" : "",
			)
		}
		if result.nicknameLocked {
			return fmt.aprintf("The name %s is locked", nickname)
		}
		return fmt.aprintf("The name %s is no longer locked", nickname)
	case .Kick:
		return fmt.aprintf("Kicked %s", nickname)
	case .StopVideo:
		// Not whether there was any: the requester may not see the room it was in.
		return fmt.aprintf(
			"%s cannot share video for %d minutes",
			nickname,
			common.VIDEO_STOP_BLOCK_MINUTES,
		)
	case .Ban:
		if !request.adminFlag {
			return fmt.aprintf("Unbanned %s", nickname)
		}
		if !managesRooms {
			if len(result.failedRoomIDs) > 0 {
				return fmt.aprintf(
					"Banned %s, but not every encrypted room could be changed: tell an admin",
					nickname,
				)
			}
			return fmt.aprintf("Banned %s", nickname)
		}
		builder := strings.builder_make()
		fmt.sbprintf(&builder, "Banned %s", nickname)
		// Protocol 33 (#195): the manager sets too, and how many rooms have no manager left.
		removed, demoted, unmanaged := 0, 0, 0
		for removal in result.banRemovals {
			if removal.wasMember {
				removed += 1
			}
			if removal.wasManager {
				demoted += 1
				if len(removal.update.managerUserIDs) == 0 {
					unmanaged += 1
				}
			}
		}
		if removed > 0 {
			fmt.sbprintf(
				&builder,
				"; removed from %d encrypted %s",
				removed,
				removed == 1 ? "room" : "rooms",
			)
		}
		if demoted > 0 {
			fmt.sbprintf(
				&builder,
				"; no longer a manager of %d encrypted %s",
				demoted,
				demoted == 1 ? "room" : "rooms",
			)
			if unmanaged > 0 {
				fmt.sbprintf(&builder, " (%d now with no manager)", unmanaged)
			}
		}
		if failed := len(result.failedRoomIDs); failed > 0 {
			fmt.sbprintf(
				&builder,
				"; %d encrypted %s could not be changed",
				failed,
				failed == 1 ? "room" : "rooms",
			)
		}
		return strings.to_string(builder)
	case .SetRestricted:
		if !result.changed {
			return fmt.aprintf(
				"%s is already %s",
				nickname,
				request.adminFlag ? "restricted" : "unrestricted",
			)
		}
		if request.adminFlag {
			return fmt.aprintf("%s is restricted", nickname)
		}
		return fmt.aprintf("%s is no longer restricted", nickname)
	case .SaveRole,
	     .DeleteRole,
	     .SetUserRoles,
	     .RevokeInvite,
	     .SetRegistrationMode,
	     .DecideRegistration,
	     .RemoveAttachment,
	     .TruncateRoomLog,
	     .SetVideoSettings,
	     .MoveRole,
	     .ReplaceAccount:
	}
	return strings.clone("Done")
}

// Sends the target's directory entry to every authenticated session. isOnline comes from the
// sessions, like ServerUserList.
MainRouterState_broadcastUserUpdated :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	user: common.UserSummary,
) {
	updated := user
	updated.isOnline = MainRouterState_isUserOnline(state, user.id)
	// Protocol 25 (D17): only to sessions that may see the account (router_registration.odin).
	MainRouterState_sendAboutUser(
		pm,
		state,
		user.id,
		user.isRestricted,
		0,
		MainRouterVisibilityPayload{kind = .UserUpdated, user = updated},
	)
}

// Ends every authenticated session of userID with ServerSessionEnded{kind, reason}
// (MainRouterState_endSessions).
MainRouterState_endUserSessions :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	kind: common.SessionEndedKind,
	reason: string,
) -> int {
	// Collected first: the loop below changes the sessions it would be iterating over. Heap
	// scratch, freed here, because the router loop never frees the temporary allocator.
	peerIDs := make([dynamic]u32, 0, 2)
	defer delete(peerIDs)
	for peerID, session in state.peerSessions {
		if session.isAuthenticated && session.authenticatedUserID == userID {
			append(&peerIDs, peerID)
		}
	}
	MainRouterState_endSessions(
		pm,
		state,
		userID,
		peerIDs[:],
		.ServerSessionEnded,
		common.ServerSessionEndedPayload{kind = kind, reason = reason},
	)
	return len(peerIDs)
}

// Ends these authenticated sessions of userID: each gets the message, leaves voice, stops counting
// as authenticated, and is disconnected; then the user is announced offline once, unless another
// session of theirs is left. Pending database answers for those sessions are dropped, so nothing
// else is sent to a session after its message.
MainRouterState_endSessions :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	peerIDs: []u32,
	messageType: common.MessageType,
	payload: any,
) {
	if len(peerIDs) == 0 {
		return
	}
	nickname: string
	for peerID in peerIDs {
		if len(nickname) == 0 {
			session, _ := MainRouterState_getPeerSession(state, peerID)
			nickname = strings.clone(session.clientNickname)
		}
		MainRouterState_sendPeerMessage(pm, state, peerID, messageType, payload)
		// While the session still exists and is authenticated, so the other participants keep
		// its nickname and it is skipped.
		MainRouterState_voiceLeave(pm, state, peerID, skipSelf = true)
		MainRouterState_attachmentsEndSession(pm, state, peerID)
		MainRouterState_removePendingRequestsForPeer(state, peerID)
		if session, sessionOK := &state.peerSessions[peerID]; sessionOK {
			session.transport.phase = .Failed
			session.isAuthenticated = false
		}
		MainRouterState_disconnectPeer(pm, peerID)
	}
	defer delete(nickname)
	MainRouterState_noteSessionEnded(pm, state, peerIDs[0], userID, nickname)
	for peerID in peerIDs {
		if session, sessionOK := MainRouterState_getPeerSession(state, peerID); sessionOK {
			MainRouterState_noteDeviceLeft(pm, state, session)
		}
	}
}

MainRouterState_handleAdminUserResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	result, resultOK := response.result.(common.DatabaseAdminUserResult)
	session, asking := MainRouterState_askingSession(state, request.peerID, request.sessionID)
	if !response.success || !resultOK {
		if asking {
			MainRouterState_databaseFailed(pm, state, request.peerID, response, resultOK)
		}
		return
	}
	if result.outcome != .Applied {
		if asking {
			MainRouterState_sendProtocolError(
				pm,
				state,
				request.peerID,
				MainRouterState_adminRefusalMessage(request.adminAction, result.outcome),
			)
		}
		return
	}

	// The encrypted rooms a ban reached, and their log entries, go only to a requester who may
	// see every room: a moderator (protocol 47) hears of the ban, not of the account's rooms.
	roomRequesterPeerID := u32(ROUTER_NO_PEER_ID)
	if asking {
		managesRooms := .ManageRoomMembers in session.permissions
		if managesRooms {
			roomRequesterPeerID = request.peerID
		}
		message := MainRouterState_adminSuccessMessage(request, result, managesRooms)
		defer delete(message)
		answer := common.ServerAdminActionResultPayload {
			action  = request.adminAction,
			userId  = result.user.id,
			message = message,
		}
		if managesRooms {
			answer.failedRoomIds = result.failedRoomIDs
		}
		MainRouterState_sendPeerMessage(pm, state, request.peerID, .ServerAdminActionResult, answer)
	}
	if len(result.failedRoomIDs) > 0 {
		fmt.printfln(
			"[Admin] Account %d was banned by account %d, but encrypted room(s) %v could not be " +
			"changed and still list it",
			result.user.id,
			request.requesterUserID,
			result.failedRoomIDs[:],
		)
	}

	userID := result.user.id
	switch request.adminAction {
	case .SetRole, .Rename:
		if !result.changed {
			return
		}
		// #75: noted as announced, so the notification these statements fire finds nothing.
		if request.adminAction == .Rename {
			MainRouterState_noteKnownNickname(state, userID, result.user.nickname)
			MainRouterState_noteKnownNicknameLock(state, userID, result.nicknameLocked)
		} else {
			MainRouterState_noteKnownRoleIDs(state, userID, result.user.roleIds[:])
			MainRouterState_noteKnownPermissions(state, userID, result.permissions)
		}
		renamed := request.adminAction == .Rename && result.previousNickname != result.user.nickname
		if renamed {
			// Like a rename at sign-in: the sessions take the new name, so presence, voice lists
			// and the offline notice carry it.
			MainRouterState_renameUserSessions(state, userID, result.user.nickname)
		}
		MainRouterState_broadcastUserUpdated(pm, state, result.user)
		MainRouterState_sendMessageToUserID(
			pm,
			state,
			userID,
			.ServerAccountUpdated,
			common.ServerAccountUpdatedPayload {
				isAdmin = result.user.isAdmin,
				nickname = result.user.nickname,
				nicknameLocked = result.nicknameLocked,
				permissions = result.permissions,
				isRestricted = result.user.isRestricted,
			},
		)
		MainRouterState_setUserSessionPermissions(pm, state, userID, result.permissions)
		if renamed && MainRouterState_isUserOnline(state, userID) {
			MainRouterState_broadcastPresence(pm, state, userID, result.user.nickname, true, 0)
			MainRouterState_voiceRefreshUserRooms(pm, state, userID)
		}
		// Protocol 24: an admin holds every room permission, so the account's room
		// permissions moved with the role.
		if request.adminAction == .SetRole {
			MainRouterState_resendRoomLists(pm, state, []int{userID})
		}
	case .Kick:
		MainRouterState_endUserSessions(pm, state, userID, .Kicked, request.description)
	case .StopVideo:
		MainRouterState_videoStopUser(pm, state, userID, request.description)
	case .Ban:
		if request.adminFlag {
			MainRouterState_endUserSessions(pm, state, userID, .Banned, request.description)
		}
		if result.changed {
			MainRouterState_noteKnownBan(state, userID, result.user.isBanned)
			MainRouterState_broadcastUserUpdated(pm, state, result.user)
		}
		MainRouterState_sendBanRemovals(
			pm,
			state,
			userID,
			result.banRemovals[:],
			roomRequesterPeerID,
		)
	case .SetRestricted:
		if !result.changed {
			return
		}
		// The statement fires the users_restricted_notify trigger too (#116); by the time its
		// notification is read back the set is current, and it sends nothing more.
		if MainRouterState_applyRestrictedChange(pm, state, result) {
			// Who sees the account, and whom it sees, changed for everyone.
			MainRouterState_resendAllUserLists(pm, state)
		}
	case .SaveRole,
	     .DeleteRole,
	     .SetUserRoles,
	     .RevokeInvite,
	     .SetRegistrationMode,
	     .DecideRegistration,
	     .RemoveAttachment,
	     .TruncateRoomLog,
	     .SetVideoSettings,
	     .MoveRole,
	     .ReplaceAccount:
	// Role actions are DatabaseRoleRequests (router_roles.odin), registration ones
	// router_registration.odin's, attachment removal router_attachment_moderation.odin's,
	// (protocol 35) a member log truncation router_room_log_repair.odin's, (protocol 36) the
	// video settings video.odin's, and (protocol 62) a new account for an old one
	// router_replace_account.odin's.
	}
}

// Protocol 32 (#72): the encrypted rooms a ban removed userID from, sent as an admin's removal
// is (router_room_access.odin), and the remaining members move to the new epoch. The account
// has no session left; the eviction only drops it from the room's voice members. Protocol 33
// (#195): then its RemoveManager. requesterPeerID is the requester's session, or
// ROUTER_NO_PEER_ID for one who may not see the rooms and for a ban made in the database (#75).
MainRouterState_sendBanRemovals :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	userID: int,
	removals: []common.DatabaseBanRoomRemoval,
	requesterPeerID: u32,
) {
	for removal in removals {
		if removal.wasMember {
			MainRouterState_voiceEvictUser(
				pm,
				state,
				removal.update.roomId,
				userID,
				VOICE_LEFT_REMOVED_FROM_ROOM,
			)
		}
		MainRouterState_sendRoomLogUpdate(pm, state, removal.update, userID, requesterPeerID)
		if removal.wasMember {
			MainRouterState_sendRoomMembershipChange(
				pm,
				state,
				removal.update.roomId,
				userID,
				false,
				removal.update.memberUserIDs[:],
				requesterPeerID,
			)
		}
	}
}

// Applies one account's restriction as the database now has it (an admin's SetRestricted, or
// #116 a change made in the database): the router's set first, so the fan-outs below filter
// by it (D17), then ServerAccountUpdated to the account's sessions, the Public rooms a lifted
// restriction joined, and ServerUserUpdated to every session that may see the account. The
// caller resends the user lists once (MainRouterState_resendAllUserLists), also for several
// accounts. false, and nothing sent, when the set already matches and no room was joined, so
// a change applied once is never applied twice.
MainRouterState_applyRestrictedChange :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	account: common.DatabaseAdminUserResult,
) -> bool {
	userID := account.user.id
	if MainRouterState_userIsRestricted(state, userID) == account.user.isRestricted &&
	   len(account.addedRoomIDs) == 0 {
		return false
	}
	MainRouterState_setUserRestricted(state, userID, account.user.isRestricted)
	MainRouterState_sendMessageToUserID(
		pm,
		state,
		userID,
		.ServerAccountUpdated,
		common.ServerAccountUpdatedPayload {
			isAdmin = account.user.isAdmin,
			nickname = account.user.nickname,
			nicknameLocked = account.nicknameLocked,
			permissions = account.permissions,
			isRestricted = account.user.isRestricted,
		},
	)
	for roomID in account.addedRoomIDs {
		MainRouterState_roomMembersAdded(pm, state, roomID, []int{userID})
	}
	MainRouterState_broadcastUserUpdated(pm, state, account.user)
	return true
}
