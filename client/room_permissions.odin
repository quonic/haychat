package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"

// Room permissions and role rooms (protocol 24, #96). The server decides every request; the
// client only reads what the room list says about this account and offers controls to match:
//
// - RoomSummary.myPermissions (ServerListRooms, ServerAdminRooms, and the creator's
//   ServerCreateRoom) is this account's set in the room. ServerEditRoom carries none, so an
//   edited room keeps the set it had (State_roomEdited). The server resends ServerListRooms
//   whenever a grant, a role or the admin role changes it.
// - State_roomPermissions adds what server permissions imply (ManageRoomMembers:
//   ManageMembers, ManageRooms: EditRoom, ManageMessages: the room's, an admin: every one), as
//   the server does.
// - State_moderatesRoomMessages and State_moderatesRoomMessagesOf (protocol 45, #154) say whether
//   this account may delete other people's messages in a room, and one sender's.
// - Without SendMessages the composer gives way to ROOM_SEND_NOT_PERMITTED_NOTE and a send is
//   refused before it leaves (State_sendChannelChat). Without SpeakInVoice the account still
//   joins voice, but its engine stays muted and the voice bar says why
//   (State_voiceApplySpeakPermission); the relay would drop its frames anyway.
// - The Permissions page (RoomEditorMode.Permissions, view_room_admin.odin) is for ManageRooms
//   and the room's EditRoom: it fetches the grants (ClientAdminFetchRoomPermissions) and saves
//   them (ClientAdminSetRoomPermissions). Only bits this account may grant are offered
//   (State_roomGrantable). ServerAdminRoomPermissions fills ServerRoomCache.roomGrants, which a
//   Role room's edit form also reads its access roles from.
// - An open Permissions page follows other managers (#112). ServerAdminRoomChanged (protocol
//   31) reaches everyone who can have the page open: holders of ManageRooms and
//   ManageRoomMembers and the room's members, and only a member gets EditRoom from a grant. It
//   says neither what changed nor who changed it, and this client's own save causes one too, so
//   the page asks for the grants again and compares: grants that did not change leave it and
//   its unsaved changes alone, changed ones replace what it shows. Unsaved changes would
//   otherwise be saved over the other manager's, so they go, with a note
//   (ROOM_PERMISSIONS_RELOADED_NOTE), and a save waits for the answer (grantsSaveQueued).
// - An answer names only its room, so the page knows what it answers from the order: every
//   request for grants is counted where it is sent, whoever asked (RoomGrantsWait), and a save
//   goes out only when all of them were answered. A protocol error names nothing at all; see
//   State_roomPermissionsProtocolError for what the page does with one.

ROOM_SEND_NOT_PERMITTED_NOTE :: "You cannot send messages in this room"
VOICE_SPEAK_NOT_PERMITTED_NOTE :: "You cannot speak in this room"
ROOM_PERMISSIONS_SAVED_NOTE :: "Saved the room's permissions."
// The Permissions page had unsaved changes when someone else changed the room's grants.
ROOM_PERMISSIONS_RELOADED_NOTE :: "Changed by another manager. Reloaded."
// An Edit form had unsaved changes to what somebody else changed while this client was away.
ROOM_EDITOR_CHANGED_NOTE ::
	"Another manager changed this room while you were away. Check it and save again."
// Someone else's save reached the server while this one was on its way. The server replaces
// the whole set, so theirs is gone, and only this note says so.
ROOM_PERMISSIONS_SAVED_OVER_NOTE ::
	"Saved. Another manager had just changed these permissions, and your save replaced that."

// Every room permission in the order forms and the harness list them.
ROOM_PERMISSION_ORDER := [8]common.RoomPermission {
	.SendMessages,
	.SpeakInVoice,
	.ManageMembers,
	.EditRoom,
	.AttachFiles,
	.ShareCamera,
	.ShareScreen,
	.ManageMessages,
}

roomPermissionLabel :: proc(permission: common.RoomPermission) -> string {
	switch permission {
	case .SendMessages:
		return "Send messages"
	case .SpeakInVoice:
		return "Speak in voice"
	case .ManageMembers:
		return "Manage members"
	case .EditRoom:
		return "Edit room"
	case .AttachFiles:
		return "Attach files"
	case .ShareCamera:
		return "Share camera"
	case .ShareScreen:
		return "Share screen"
	case .ManageMessages:
		return "Manage messages"
	}
	return ""
}

// The harness's word for a permission.
roomPermissionWord :: proc(permission: common.RoomPermission) -> string {
	switch permission {
	case .SendMessages:
		return "send"
	case .SpeakInVoice:
		return "speak"
	case .ManageMembers:
		return "manage-members"
	case .EditRoom:
		return "edit-room"
	case .AttachFiles:
		return "attach-files"
	case .ShareCamera:
		return "share-camera"
	case .ShareScreen:
		return "share-screen"
	case .ManageMessages:
		return "manage-messages"
	}
	return ""
}

roomPermissionFromWord :: proc(word: string) -> (common.RoomPermission, bool) {
	for permission in common.RoomPermission {
		if roomPermissionWord(permission) == word {
			return permission, true
		}
	}
	return .SendMessages, false
}

// The cached grants of one room, from its last ServerAdminRoomPermissions.
RoomGrants :: struct {
	roomID:        int,
	everyone:      common.RoomPermissions,
	roles:         [dynamic]common.RoomRoleGrant, // owned, by role ID
	accessRoleIDs: [dynamic]int, // owned, ascending
	myPermissions: common.RoomPermissions,
}

RoomGrants_deinit :: proc(grants: ^RoomGrants) {
	delete(grants.roles)
	delete(grants.accessRoleIDs)
	grants^ = {}
}

RoomGrantsList_deinit :: proc(list: ^[dynamic]RoomGrants) {
	for &grants in list {
		RoomGrants_deinit(&grants)
	}
	delete(list^)
	list^ = nil
}

// What this account's server permissions give it in every room.
@(private = "file")
State_impliedRoomPermissions :: proc(state: ^State, serverID: int) -> common.RoomPermissions {
	if State_isServerAdmin(state, serverID) {
		return common.ROOM_PERMISSIONS_ALL
	}
	implied: common.RoomPermissions
	if State_hasPermission(state, serverID, .ManageRoomMembers) {
		implied += {.ManageMembers}
	}
	if State_hasPermission(state, serverID, .ManageRooms) {
		implied += {.EditRoom}
	}
	if State_hasPermission(state, serverID, .ManageMessages) {
		implied += {.ManageMessages}
	}
	return implied
}

// This account's permissions in roomID: the room list's myPermissions plus what server
// permissions imply. A room the client does not know reads as the default grant, so nothing is
// disabled before the list arrives.
State_roomPermissions :: proc(state: ^State, serverID, roomID: int) -> common.RoomPermissions {
	permissions := State_impliedRoomPermissions(state, serverID)
	if room := State_knownRoom(state, serverID, roomID); room != nil {
		return permissions + room.myPermissions
	}
	return permissions + common.ROOM_PERMISSIONS_DEFAULT
}

State_hasRoomPermission :: proc(
	state: ^State,
	serverID, roomID: int,
	permission: common.RoomPermission,
) -> bool {
	return permission in State_roomPermissions(state, serverID, roomID)
}

// Whether this account may moderate roomID's messages (protocol 45, #154), by the rule the
// server's statement checks (DATABASE_MODERATES_ROOM_MESSAGES_*): an admin in every room, anyone
// else with ManageMessages there, as a member. It changes with the room list and the account's
// server permissions, so what it gates appears and goes while the client runs.
State_moderatesRoomMessages :: proc(state: ^State, serverID, roomID: int) -> bool {
	if State_isServerAdmin(state, serverID) {
		return true
	}
	index := State_serverRoomCacheIndex(state^, serverID)
	return(
		index >= 0 &&
		ServerRoomCache_roomIsJoined(&state.server_room_caches[index], roomID) &&
		State_hasRoomPermission(state, serverID, roomID, .ManageMessages) \
	)
}

// Whether this account may moderate senderID's messages in roomID: a holder of ManageMessages
// who is not an admin has a say only over its own and those of accounts that rank below it
// (protocol 47, #113, State_outranks).
State_moderatesRoomMessagesOf :: proc(state: ^State, serverID, roomID, senderID: int) -> bool {
	return(
		State_moderatesRoomMessages(state, serverID, roomID) &&
		(senderID == State_selfUserID(state, serverID) ||
				State_outranks(state, serverID, senderID)) \
	)
}

// Whether this account may edit roomID's name, description and type and its grants:
// ManageRooms, or the room's EditRoom.
State_canEditRoom :: proc(state: ^State, serverID, roomID: int) -> bool {
	return(
		State_hasPermission(state, serverID, .ManageRooms) ||
		State_hasRoomPermission(state, serverID, roomID, .EditRoom) \
	)
}

// The bits this account may add to or take away from roomID's grants, as the server rules:
// its own room permissions, plus SendMessages, SpeakInVoice, EditRoom, AttachFiles and (protocol
// 36) ShareCamera and ShareScreen with ManageRooms.
State_roomGrantable :: proc(state: ^State, serverID, roomID: int) -> common.RoomPermissions {
	grantable := State_roomPermissions(state, serverID, roomID)
	if State_hasPermission(state, serverID, .ManageRooms) {
		grantable += {
			.SendMessages,
			.SpeakInVoice,
			.EditRoom,
			.AttachFiles,
			.ShareCamera,
			.ShareScreen,
		}
	}
	return grantable
}

// The cached grants of roomID, nil before they arrived. Borrowed from State.
State_findRoomGrants :: proc(state: ^State, serverID, roomID: int) -> ^RoomGrants {
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 {
		return nil
	}
	for &grants in state.server_room_caches[index].roomGrants {
		if grants.roomID == roomID {
			return &grants
		}
	}
	return nil
}

// Drops roomID's cached grants (the room is gone).
State_forgetRoomGrants :: proc(state: ^State, serverID, roomID: int) {
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	list := &state.server_room_caches[index].roomGrants
	for grantsIndex in 0 ..< len(list) {
		if list[grantsIndex].roomID == roomID {
			RoomGrants_deinit(&list[grantsIndex])
			ordered_remove(list, grantsIndex)
			return
		}
	}
}

// Someone changed roomID (ServerAdminRoomChanged, protocol 31): its grants, or with an edit its
// access roles. The grants are fetched again when this client keeps them or the editor shows the
// room, and this account may still read them; State_roomEditorGrantsReceived decides what an
// open Permissions page does with them.
State_roomGrantsChanged :: proc(
	state: ^State,
	serverID, roomID: int,
	change: common.AdminRoomChange,
) {
	editor := &state.roomEditor
	shown := editor.mode != .Closed && editor.serverID == serverID && editor.roomID == roomID
	cached := State_findRoomGrants(state, serverID, roomID)
	if (cached == nil && !shown) || !State_canEditRoom(state, serverID, roomID) {
		return
	}
	if shown && editor.mode == .Permissions {
		// The server answers in order and sends its answer to this client's save before the
		// notice about it, so a notice that comes first is about someone else's save, which this
		// one then replaces.
		if editor.pending == .Permissions && change == .Permissions {
			editor.grantsSavedOver = true
		}
		State_refreshRoomEditorGrants(state, serverID)
		return
	}
	State_requestRoomPermissions(state, serverID, roomID)
}

// Asks for the grants of a Permissions page open on serverID again: a notice came, a role with
// grants may have been deleted, or a new session started (nobody told this client what changed
// while it was away). One request at a time: with an answer on its way, which may predate the
// change, the next request follows that answer.
State_refreshRoomEditorGrants :: proc(state: ^State, serverID: int) {
	editor := &state.roomEditor
	if editor.mode != .Permissions || editor.serverID != serverID {
		return
	}
	editor.grantsStale = true
	if editor.pending == .Permissions ||
	   State_roomGrantsUnanswered(state, serverID, editor.roomID) > 0 {
		return
	}
	errorMessage := State_requestRoomPermissions(state, serverID, editor.roomID)
	if len(errorMessage) == 0 {
		editor.grantsStale = false
	} else if editor.grantsSaveQueued {
		// Nothing would come for it to follow.
		editor.grantsSaveQueued = false
		RoomEditor_setError(editor, errorMessage)
	}
}

// A protocol error on serverID (message is not empty). It says neither which request it answers
// nor what kind: it may be about a chat message, or about any request for grants still
// unanswered. So the open page does not rely on hearing about those any more, nor does it take
// itself for up to date: it asks once more, and a queued save keeps waiting. Only a second error
// before any answer is shown, which leaves asking again to Save or to a new page, since a server
// that refuses every request would otherwise be asked forever.
//
// A save on its way is taken for refused, as every request of the room editor is. When the error
// was another request's, the save's answer still comes (State_roomEditorGrantsReceived).
State_roomPermissionsProtocolError :: proc(state: ^State, serverID: int, message: string) {
	editor := &state.roomEditor
	shown := editor.mode == .Permissions && editor.serverID == serverID
	saving := shown && editor.pending == .Permissions
	waiting := shown && State_roomGrantsUnanswered(state, serverID, editor.roomID) > 0
	State_roomGrantsNoteError(state, serverID)
	if !saving && !waiting {
		return
	}
	editor.pending = .None
	retry := !editor.grantsRetried
	if saving || !retry && (editor.grantsSaveQueued || !editor.grantsLoaded) {
		editor.grantsSaveQueued = false
		RoomEditor_setError(editor, message)
	}
	editor.grantsStale = true
	if retry {
		editor.grantsRetried = true
		State_refreshRoomEditorGrants(state, serverID)
	}
}

// Closes a Permissions page this account may no longer use: its EditRoom or ManageRooms went.
State_roomEditorPermissionsLost :: proc(state: ^State, serverID: int) {
	editor := &state.roomEditor
	if editor.mode == .Permissions &&
	   editor.serverID == serverID &&
	   !State_canEditRoom(state, serverID, editor.roomID) {
		State_closeRoomEditor(state)
	}
}

// Whether a and b grant the same (a role's empty grant is no grant). The access roles are not
// part of it: the Permissions page does not show them.
roomGrantsEqual :: proc(a, b: RoomGrants) -> bool {
	if a.everyone != b.everyone {
		return false
	}
	for grant in a.roles {
		if roomGrantsRolePermissions(b, grant.roleId) != grant.permissions {
			return false
		}
	}
	for grant in b.roles {
		if roomGrantsRolePermissions(a, grant.roleId) != grant.permissions {
			return false
		}
	}
	return true
}

// Whether the Permissions page shows exactly grants (a role's empty grant is no grant).
roomEditorGrantsMatch :: proc(editor: ^RoomEditor, grants: RoomGrants) -> bool {
	if editor.grantsEveryone != grants.everyone {
		return false
	}
	for grant in editor.grantsRoles {
		if roomGrantsRolePermissions(grants, grant.roleId) != grant.permissions {
			return false
		}
	}
	for grant in grants.roles {
		if State_roomEditorRoleGrant(editor, grant.roleId) != grant.permissions {
			return false
		}
	}
	return true
}

@(private = "file")
roomGrantsRolePermissions :: proc(grants: RoomGrants, roleID: int) -> common.RoomPermissions {
	for grant in grants.roles {
		if grant.roleId == roleID {
			return grant.permissions
		}
	}
	return {}
}

// ── Requests ──────────────────────────────────────────────────────

// How many answers about one room's grants are still to come in this session, to fetches and
// saves alike. State_sendRoomPermissionsRequest counts every request, so it does not matter who
// asked: the page that is open, one closed since, an Edit form, or a notice about cached grants.
// After a protocol error it is the number that is certain (State_roomGrantsNoteError).
RoomGrantsWait :: struct {
	roomID:  int,
	answers: int, // Above 0; a room without any has no entry
}

// How many answers about roomID's grants are still to come.
State_roomGrantsUnanswered :: proc(state: ^State, serverID, roomID: int) -> int {
	index := State_serverRoomCacheIndex(state^, serverID)
	if index < 0 {
		return 0
	}
	for wait in state.server_room_caches[index].roomGrantsWaits {
		if wait.roomID == roomID {
			return wait.answers
		}
	}
	return 0
}

@(private = "file")
State_roomGrantsNoteSent :: proc(state: ^State, serverID, roomID: int) {
	waits := &State_serverRoomCache(state, serverID).roomGrantsWaits
	for &wait in waits {
		if wait.roomID == roomID {
			wait.answers += 1
			return
		}
	}
	append(waits, RoomGrantsWait{roomID = roomID, answers = 1})
}

@(private = "file")
State_roomGrantsNoteAnswered :: proc(state: ^State, serverID, roomID: int) {
	waits := &State_serverRoomCache(state, serverID).roomGrantsWaits
	for &wait, index in waits {
		if wait.roomID == roomID {
			wait.answers -= 1
			if wait.answers == 0 {
				unordered_remove(waits, index)
			}
			return
		}
	}
}

// A protocol error may have been the answer to a request about any room, so each room has one
// certain answer less. Counting on it could wait forever; without it an answer may come that is
// not expected, which State_roomEditorGrantsReceived allows for.
@(private = "file")
State_roomGrantsNoteError :: proc(state: ^State, serverID: int) {
	cacheIndex := State_serverRoomCacheIndex(state^, serverID)
	if cacheIndex < 0 {
		return
	}
	waits := &state.server_room_caches[cacheIndex].roomGrantsWaits
	for index := len(waits) - 1; index >= 0; index -= 1 {
		waits[index].answers -= 1
		if waits[index].answers == 0 {
			unordered_remove(waits, index)
		}
	}
}

// The session ended, and its answers with it.
State_roomGrantsForgetRequests :: proc(state: ^State, serverID: int) {
	if index := State_serverRoomCacheIndex(state^, serverID); index >= 0 {
		clear(&state.server_room_caches[index].roomGrantsWaits)
	}
}

// One room permissions request. roles[:roleCount] is a fixed array so the request stays
// comparable in tests.
RoomPermissionsRequest :: struct {
	set:       bool,
	roomID:    int,
	everyone:  common.RoomPermissions,
	roles:     [common.SERVER_ROLES_MAX]common.RoomRoleGrant,
	roleCount: int,
}

RoomPermissionsSendBridge :: #type proc(
	transport: ^ClientServerTransport,
	request: RoomPermissionsRequest,
) -> bool

// Tests swap this to observe requests without a live session, under
// roomAdminSendBridgeTestMutex.
roomPermissionsSendBridge: RoomPermissionsSendBridge = ClientServerTransport_sendRoomPermissions

ClientServerTransport_sendRoomPermissions :: proc(
	transport: ^ClientServerTransport,
	request: RoomPermissionsRequest,
) -> bool {
	if !request.set {
		return ClientServerTransport_fetchRoomPermissions(transport, request.roomID)
	}
	request := request
	return ClientServerTransport_setRoomPermissions(
		transport,
		request.roomID,
		request.everyone,
		request.roles[:request.roleCount],
	)
}

@(private = "file")
State_sendRoomPermissionsRequest :: proc(
	state: ^State,
	serverID: int,
	request: RoomPermissionsRequest,
) -> string {
	if request.roomID <= 0 {
		return "No room selected."
	}
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 {
		return "No server transport selected"
	}
	if !State_isServerConnected(state, serverID) {
		return NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	sent := roomPermissionsSendBridge(transport, request)
	sendError := sent ? "" : strings.clone(transport.lastError, context.temp_allocator)
	ClientNetworkWorker_unlock(state.networkWorker)
	if sent {
		State_roomGrantsNoteSent(state, serverID, request.roomID)
		return ""
	}
	return len(sendError) > 0 ? sendError : "Failed to send the room permissions request"
}

// Asks for roomID's grants; they arrive as RoomPermissionsReceived. Returns "" when sent.
State_requestRoomPermissions :: proc(state: ^State, serverID, roomID: int) -> string {
	return State_sendRoomPermissionsRequest(state, serverID, {roomID = roomID})
}

// Replaces roomID's grants with everyone and roles (borrowed; roles without permissions are
// left out). Returns "" when sent; the answer is RoomPermissionsReceived.
State_sendSetRoomPermissions :: proc(
	state: ^State,
	serverID, roomID: int,
	everyone: common.RoomPermissions,
	roles: []common.RoomRoleGrant,
) -> string {
	request := RoomPermissionsRequest {
		set      = true,
		roomID   = roomID,
		everyone = everyone & common.ROOM_PERMISSIONS_ALL,
	}
	for grant in roles {
		if grant.permissions == {} {
			continue
		}
		if request.roleCount == len(request.roles) {
			return "Too many role grants."
		}
		request.roles[request.roleCount] = {
			roleId      = grant.roleId,
			permissions = grant.permissions & common.ROOM_PERMISSIONS_ALL,
		}
		request.roleCount += 1
	}
	return State_sendRoomPermissionsRequest(state, serverID, request)
}

// ServerAdminRoomPermissions: takes ownership of the payload's arrays and clears them. The
// grants replace the room's cached ones, and the Permissions page (or a Role room's edit form)
// open on the room takes them.
State_roomPermissionsReceived :: proc(
	state: ^State,
	serverID: int,
	payload: ^common.ServerAdminRoomPermissionsPayload,
) {
	if State_serverRoomCacheIndex(state^, serverID) < 0 {
		return
	}
	incoming := RoomGrants {
		roomID        = payload.roomId,
		everyone      = payload.everyone,
		roles         = payload.roles,
		accessRoleIDs = payload.accessRoleIds,
		myPermissions = payload.myPermissions,
	}
	payload.roles = nil
	payload.accessRoleIds = nil
	State_roomGrantsNoteAnswered(state, serverID, incoming.roomID)
	grants := State_findRoomGrants(state, serverID, incoming.roomID)
	// What an open Permissions page was filled from is still the cached copy.
	update := RoomGrantsUpdate {
		changed = grants == nil || !roomGrantsEqual(grants^, incoming),
		edited  = grants == nil || !roomEditorGrantsMatch(&state.roomEditor, grants^),
	}
	if grants == nil {
		cache := State_serverRoomCache(state, serverID)
		append(&cache.roomGrants, RoomGrants{})
		grants = &cache.roomGrants[len(cache.roomGrants) - 1]
	}
	RoomGrants_deinit(grants)
	grants^ = incoming
	State_roomEditorGrantsReceived(state, serverID, incoming, update)
}

// ── Voice ─────────────────────────────────────────────────────────

// Whether this account may speak in the voice room it is in (or joining). The engine stays
// muted while it may not, whatever the Mute control says; nobody else is told.
State_voiceApplySpeakPermission :: proc(state: ^State) {
	voice := &state.voice
	denied := false
	if voice.roomID != 0 && voice.status != .Idle && voice.status != .Unavailable {
		denied = !State_hasRoomPermission(state, voice.serverID, voice.roomID, .SpeakInVoice)
	}
	voice.speakDenied = denied
	if voice.engine != nil {
		VoiceEngine_setMuted(voice.engine, voice.muted || denied)
	}
}

// ── Room editor ───────────────────────────────────────────────────

// Asks for the grants of the open editor's room. The Permissions page shows the cached ones until
// they arrive. An Edit form does not: a cached copy may be from before this session, and a save
// would put its access roles back.
State_roomEditorLoadGrants :: proc(state: ^State) {
	editor := &state.roomEditor
	if editor.roomID <= 0 {
		return
	}
	if editor.mode != .Permissions {
		State_roomEditorRequestRoles(state)
		return
	}
	if grants := State_findRoomGrants(state, editor.serverID, editor.roomID); grants != nil {
		State_roomEditorGrantsReceived(state, editor.serverID, grants^, {})
	}
	State_refreshRoomEditorGrants(state, editor.serverID)
}

// Asks for the access roles an open Edit form lacks, unless an answer is on its way.
State_roomEditorRequestRoles :: proc(state: ^State) {
	editor := &state.roomEditor
	if editor.mode != .Edit ||
	   editor.accessRoles == .Current ||
	   State_roomGrantsUnanswered(state, editor.serverID, editor.roomID) > 0 {
		return
	}
	State_requestRoomPermissions(state, editor.serverID, editor.roomID)
}

// An Edit form takes the room's access roles from the server's answer, once in each session (an
// edit by somebody else closes the form). When the form was open while the connection was away, the
// user's unsaved choice stays if the room's roles are still what it was made from.
@(private = "file")
State_roomEditorTakeRoles :: proc(editor: ^RoomEditor, grants: RoomGrants) {
	if editor.accessRoles == .Current {
		return
	}
	served := slice.clone(grants.accessRoleIDs[:], context.temp_allocator)
	slice.sort(served)
	edited :=
		editor.accessRoles == .Outdated &&
		!slice.equal(editor.accessRoleIDs[:], editor.accessRolesServer[:])
	changed := !slice.equal(served, editor.accessRolesServer[:])
	if !edited || changed {
		if edited && !slice.equal(served, editor.accessRoleIDs[:]) {
			RoomEditor_setError(editor, ROOM_EDITOR_CHANGED_NOTE)
		}
		clear(&editor.accessRoleIDs)
		append(&editor.accessRoleIDs, ..served)
	}
	clear(&editor.accessRolesServer)
	append(&editor.accessRolesServer, ..served)
	editor.accessRoles = .Current
}

// How an answer relates to the grants an open Permissions page was filled from.
RoomGrantsUpdate :: struct {
	changed: bool, // The answer differs from them: someone changed the room's grants
	edited:  bool, // The page does: it has unsaved changes
}

// The room's grants arrived (grants is borrowed). An Edit form takes its access roles
// (State_roomEditorTakeRoles). On the Permissions page they answer its save, or a fetch, whose
// grants the page takes unless they are the ones it already had.
//
// A save goes out only when nothing else is unanswered, so the next answer is its own, unless a
// protocol error before it was about something else and an earlier fetch is still to be answered.
// That one shows itself: the server answers an applied save with exactly the grants that were
// saved, so other grants are what the server had before the save.
State_roomEditorGrantsReceived :: proc(
	state: ^State,
	serverID: int,
	grants: RoomGrants,
	update: RoomGrantsUpdate,
) {
	editor := &state.roomEditor
	if editor.serverID != serverID || editor.roomID != grants.roomID {
		return
	}
	#partial switch editor.mode {
	case .Edit:
		State_roomEditorTakeRoles(editor, grants)
	case .Permissions:
		editor.grantsRetried = false
		saving := editor.pending == .Permissions
		matches := roomEditorGrantsMatch(editor, grants)
		if saving && !matches {
			// An earlier fetch's answer (see above). Someone else's change in it is one the
			// save, already on its way, replaces.
			editor.grantsSavedOver ||= update.changed
			return
		}
		switch {
		case saving, editor.grantsLoaded && update.edited && matches && len(editor.error) > 0:
			// The save's answer: also after an error or a lost connection seemed to end it,
			// when the server turns out to have the page's unsaved changes.
			editor.pending = .None
			delete(editor.error)
			editor.error = ""
			RoomEditor_setNotice(
				editor,
				editor.grantsSavedOver \
				? ROOM_PERMISSIONS_SAVED_OVER_NOTE \
				: ROOM_PERMISSIONS_SAVED_NOTE,
			)
			State_roomEditorTakeGrants(editor, grants)
		case !editor.grantsLoaded:
			// An error shown while the page was empty is answered too.
			delete(editor.error)
			editor.error = ""
			State_roomEditorTakeGrants(editor, grants)
		case !update.changed:
			// This client's own save, or an edit of the room: unsaved changes stay.
		case update.edited && !matches:
			RoomEditor_setNotice(editor, ROOM_PERMISSIONS_RELOADED_NOTE)
			State_roomEditorTakeGrants(editor, grants)
			// A queued save was for the changes that are gone now.
			editor.grantsSaveQueued = false
		case:
			// Quietly, but a plain "Saved" is not about these grants. The notes about changes
			// that were dropped or replaced stay until the user goes on.
			if editor.notice == ROOM_PERMISSIONS_SAVED_NOTE {
				RoomEditor_setNotice(editor, "")
			}
			State_roomEditorTakeGrants(editor, grants)
		}
		editor.grantsSavedOver = false
		if editor.grantsStale {
			State_refreshRoomEditorGrants(state, serverID)
		}
		if editor.grantsSaveQueued &&
		   State_roomGrantsUnanswered(state, serverID, editor.roomID) == 0 {
			editor.grantsSaveQueued = false
			State_saveRoomEditorPermissions(state)
		}
	}
}

@(private = "file")
State_roomEditorTakeGrants :: proc(editor: ^RoomEditor, grants: RoomGrants) {
	editor.grantsEveryone = grants.everyone
	clear(&editor.grantsRoles)
	append(&editor.grantsRoles, ..grants.roles[:])
	editor.grantsLoaded = true
}

// Opens the Permissions page of roomID (ManageRooms or the room's EditRoom).
State_openRoomPermissions :: proc(state: ^State, serverID, roomID: int) {
	if !State_canEditRoom(state, serverID, roomID) ||
	   State_knownRoom(state, serverID, roomID) == nil {
		return
	}
	State_closeDirectConversation(state)
	State_closeServerSettings(state)
	State_resetRoomEditor(state, .Permissions, serverID, roomID)
	State_roomEditorLoadGrants(state)
}

// The grant of roleID on the Permissions page (empty without one).
State_roomEditorRoleGrant :: proc(editor: ^RoomEditor, roleID: int) -> common.RoomPermissions {
	for grant in editor.grantsRoles {
		if grant.roleId == roleID {
			return grant.permissions
		}
	}
	return {}
}

// Turns one bit of the everyone grant (roleID 0) or of a role's grant on or off. Only bits this
// account may grant change, and in the everyone grant only those it may hold.
State_toggleRoomEditorGrant :: proc(
	state: ^State,
	roleID: int,
	permission: common.RoomPermission,
) {
	editor := &state.roomEditor
	if editor.mode != .Permissions ||
	   editor.pending != .None ||
	   editor.grantsSaveQueued ||
	   !editor.grantsLoaded {
		return
	}
	if permission not_in State_roomGrantable(state, editor.serverID, editor.roomID) ||
	   (roleID == 0 && permission not_in common.ROOM_PERMISSIONS_EVERYONE) {
		return
	}
	RoomEditor_setNotice(editor, "")
	if roleID == 0 {
		editor.grantsEveryone ~= {permission}
		return
	}
	for &grant in editor.grantsRoles {
		if grant.roleId == roleID {
			grant.permissions ~= {permission}
			return
		}
	}
	append(&editor.grantsRoles, common.RoomRoleGrant{roleId = roleID, permissions = {permission}})
}

// Saves the Permissions page; RoomPermissionsReceived answers it. With answers about the grants
// still to come, or grants to ask for again, the save waits for them, so it never replaces a
// change this client heard of and the page has not shown; it is dropped when an answer drops the
// unsaved changes.
State_saveRoomEditorPermissions :: proc(state: ^State) {
	editor := &state.roomEditor
	if editor.mode != .Permissions || editor.pending != .None || !editor.grantsLoaded {
		return
	}
	unanswered := State_roomGrantsUnanswered(state, editor.serverID, editor.roomID)
	if unanswered > 0 || editor.grantsStale {
		delete(editor.error)
		editor.error = ""
		editor.grantsSaveQueued = true
		if unanswered == 0 {
			State_refreshRoomEditorGrants(state, editor.serverID)
		}
		return
	}
	errorMessage := State_sendSetRoomPermissions(
		state,
		editor.serverID,
		editor.roomID,
		editor.grantsEveryone,
		editor.grantsRoles[:],
	)
	if len(errorMessage) > 0 {
		RoomEditor_setError(editor, errorMessage)
		return
	}
	delete(editor.error)
	editor.error = ""
	RoomEditor_setNotice(editor, "")
	editor.pending = .Permissions
}

// Checks or unchecks an access role of a Role room (Create, or Edit with ManageRooms).
State_toggleRoomEditorAccessRole :: proc(state: ^State, roleID: int) {
	editor := &state.roomEditor
	if (editor.mode != .Create && editor.mode != .Edit) ||
	   editor.pending != .None ||
	   editor.access != .Role ||
	   roleID <= 0 {
		return
	}
	if editor.mode == .Edit &&
	   (editor.accessRoles != .Current ||
			   !State_hasPermission(state, editor.serverID, .ManageRooms)) {
		return // Without the room's roles a click would change a list the user has not seen
	}
	for existing, index in editor.accessRoleIDs {
		if existing == roleID {
			ordered_remove(&editor.accessRoleIDs, index)
			return
		}
	}
	append(&editor.accessRoleIDs, roleID)
	slice.sort(editor.accessRoleIDs[:])
}

// ── Permissions page view model ───────────────────────────────────

// One row of the Permissions page: Everyone (roleID 0) or a role, with a cell per permission
// in ROOM_PERMISSION_ORDER.
RoomPermissionsRow :: struct {
	roleID: int,
	label:  string, // Static or borrowed from State
	cells:  [len(ROOM_PERMISSION_ORDER)]RoomPermissionsCell,
}

RoomPermissionsCell :: struct {
	checked: bool,
	// This account may grant or take away the bit (State_roomGrantable), and Everyone may hold
	// it (common.ROOM_PERMISSIONS_EVERYONE).
	enabled: bool,
}

RoomPermissionsView :: struct {
	visible:   bool,
	title:     string,
	intro:     string,
	loaded:    bool,
	busy:      bool,
	rows:      []RoomPermissionsRow,
	saveLabel: string,
	notice:    string, // Borrowed from State
	error:     string, // Borrowed from State
}

ROOM_PERMISSIONS_INTRO ::
	"Permissions add up and nothing denies one: a member may do what the Everyone row or any " +
	"of their roles allows. Admins may do everything; Manage rooms implies Edit room and " +
	"Manage room members implies Manage members in every room. Manage messages lets a role " +
	"delete messages of people who rank below it here; Everyone cannot have it."

buildRoomPermissionsView :: proc(
	state: ^State,
	allocator := context.temp_allocator,
) -> (
	view: RoomPermissionsView,
) {
	editor := &state.roomEditor
	if !State_roomEditorVisible(state) || editor.mode != .Permissions {
		return
	}
	view.visible = true
	view.intro = ROOM_PERMISSIONS_INTRO
	view.title = "Room permissions"
	if room := State_knownRoom(state, editor.serverID, editor.roomID); room != nil {
		view.title = fmt.aprintf(
			"Permissions of #%s",
			common.nameInText(room.name),
			allocator = allocator,
		)
	}
	view.loaded = editor.grantsLoaded
	view.busy = editor.pending != .None || editor.grantsSaveQueued
	view.saveLabel = view.busy ? "Saving…" : "Save"
	view.notice = editor.notice
	view.error = editor.error
	if !view.loaded {
		return
	}
	grantable := State_roomGrantable(state, editor.serverID, editor.roomID)
	rows := make([dynamic]RoomPermissionsRow, 0, allocator)
	fill :: proc(
		row: ^RoomPermissionsRow,
		permissions, grantable: common.RoomPermissions,
		busy: bool,
	) {
		for permission, index in ROOM_PERMISSION_ORDER {
			row.cells[index] = {
				checked = permission in permissions,
				enabled = permission in grantable && !busy,
			}
		}
	}
	everyone := RoomPermissionsRow {
		label = "Everyone",
	}
	fill(
		&everyone,
		editor.grantsEveryone,
		grantable & common.ROOM_PERMISSIONS_EVERYONE,
		view.busy,
	)
	append(&rows, everyone)
	for role in State_roles(state, editor.serverID) {
		if role.builtin {
			continue
		}
		row := RoomPermissionsRow {
			roleID = role.id,
			label  = role.name,
		}
		fill(&row, State_roomEditorRoleGrant(editor, role.id), grantable, view.busy)
		append(&rows, row)
	}
	view.rows = rows[:]
	return
}
