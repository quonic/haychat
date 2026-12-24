package server

import "../common"
import "core:fmt"

// Changes whose outcome the router was not told (#329): the database connection went while
// PostgreSQL worked on them, so the answer was lost (DATABASE_ANSWER_LOST_MESSAGE). They may be
// stored, and then nobody has heard of them. Only those that nothing else brings to the clients
// are here: messages, edits and deletes, an admin's removal of a file, and the registration mode.
// Of the others clients hear through the lists and reads that follow a new connection
// (router_database_connection.odin, which also says what stays open).
//
// - The router keeps who asked for what: IDs, never a text. It tells the sender of a message that
//   the outcome is not known yet (common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE), on which its client
//   keeps the text out of the draft and waits. Who asked for another change is told to check.
// - Once the worker has a new session, which holds the server lock, the outcome is settled: the old
//   session has ended. The router asks for each (DatabaseUnknownOutcomeRequest), before the lists
//   it sends to everyone, whose unread counts have the message already.
// - The answer is the result the lost request would have had, so it goes the way that one would
//   have gone: every reader hears of the message, the edit or the delete, whether or not its
//   sender is still there. If nothing was stored the session that asked is told so.
// - A lookup that is lost with the next connection is asked again on the one after.
//
// The worker runs one request at a time, so that is one for each outage, and several only when
// outages follow each other faster than a lookup is answered, or when the worker itself was started
// again. Past UNKNOWN_OUTCOMES_MAX, or UNKNOWN_OUTCOMES_PER_ACCOUNT_MAX of one account, the router
// does not take on more: the sender is told to check, as for every other request, and readers find
// the message in the history.

UNKNOWN_OUTCOMES_MAX :: 64
UNKNOWN_OUTCOMES_PER_ACCOUNT_MAX :: 8

// What request looks for when its answer is lost; false for every request that is not one of these.
@(private = "file")
unknownOutcomeKind :: proc(request: PendingDBRequest) -> (common.UnknownOutcomeKind, bool) {
	#partial switch request.requestType {
	case .PostChatMessage:
		return .PostRoom, true
	case .PostDirectMessage:
		return .PostDirect, true
	case .MessageChange:
		switch request.messageChangeAction {
		case .EditRoom:
			return .EditRoom, true
		case .DeleteRoom:
			return .DeleteRoom, true
		case .EditDirect:
			return .EditDirect, true
		case .DeleteDirect:
			return .DeleteDirect, true
		case .FetchRoomEdits, .FetchDirectEdits:
		}
	case .Attachment:
		return .RemoveFile, request.attachmentAction == .Remove
	case .RegistrationMode:
		return .RegistrationMode, true
	}
	return {}, false
}

// How many outcomes are not known yet, of everybody and of userID, those just asked for included.
@(private = "file")
MainRouterState_unknownOutcomeCount :: proc(
	state: ^MainRouterState,
	userID: int,
) -> (
	all, ofUser: int,
) {
	for request in state.unknownOutcomes {
		all += 1
		ofUser += int(request.requesterUserID == userID)
	}
	for _, request in state.pendingDatabaseRequests {
		if request.outcomeLookup {
			all += 1
			ofUser += int(request.requesterUserID == userID)
		}
	}
	return
}

// What the sender of a request is told whose answer will not come.
databaseAnswerLostMessage :: proc(pm: ^ProcessManager) -> string {
	return pm.shouldShutdown ? DATABASE_ANSWER_LOST_STOPPING_MESSAGE : DATABASE_ANSWER_LOST_MESSAGE
}

// The answer to request, or to the lookup of one, did not come: remembers it until the database is
// back. Returns whether that answers the request. It does not for a request that is not one of
// these, nor past the limits.
MainRouterState_outcomeLost :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
) -> bool {
	if _, ok := unknownOutcomeKind(request); !ok {
		return false
	}
	if request.outcomeLookup {
		// It was counted when it was taken on, and its sender was told.
		append(&state.unknownOutcomes, request)
		return true
	}
	all, ofUser := MainRouterState_unknownOutcomeCount(state, request.requesterUserID)
	if all >= UNKNOWN_OUTCOMES_MAX || ofUser >= UNKNOWN_OUTCOMES_PER_ACCOUNT_MAX {
		return false
	}
	// The copy owns no memory: the only text there is, why a file was removed, is in the removal
	// log.
	lost := request
	lost.description = ""
	append(&state.unknownOutcomes, lost)
	if _, live := attachmentSession(state, request.peerID, request.sessionID); live {
		MainRouterState_sendProtocolError(
			pm,
			state,
			request.peerID,
			request.requestType == .PostChatMessage || request.requestType == .PostDirectMessage \
			? common.MESSAGE_OUTCOME_UNKNOWN_MESSAGE \
			: databaseAnswerLostMessage(pm),
			request.clientMessageID,
		)
	}
	return true
}

// Takes the answers that say nothing of the outcome. Returns whether response was one, and is
// dealt with.
MainRouterState_outcomeStaysUnknown :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) -> bool {
	if response.success {
		return false
	}
	if !request.outcomeLookup {
		return(
			response.message == DATABASE_ANSWER_LOST_MESSAGE &&
			MainRouterState_outcomeLost(pm, state, request) \
		)
	}
	// A lookup changes nothing, so one that never reached the database is asked again too.
	if databaseFailedByOutage(response) {
		return MainRouterState_outcomeLost(pm, state, request)
	}
	// PostgreSQL would not say. The sender decides, as after any other lost answer.
	line := databaseErrorLine(response.message)
	defer delete(line)
	fmt.printfln(
		"[Main] Could not find out what became of a request of user %d (%v): %s",
		request.requesterUserID,
		request.requestType,
		line,
	)
	if _, live := attachmentSession(state, request.peerID, request.sessionID); live {
		MainRouterState_sendProtocolError(
			pm,
			state,
			request.peerID,
			DATABASE_ANSWER_LOST_MESSAGE,
			request.clientMessageID,
		)
	}
	return true
}

// The database is back: asks what became of each.
MainRouterState_askUnknownOutcomes :: proc(pm: ^ProcessManager, state: ^MainRouterState) {
	for request in state.unknownOutcomes {
		kind, _ := unknownOutcomeKind(request)
		lookup := request
		lookup.outcomeLookup = true
		peerUserID := 0
		clientMessageID := request.clientMessageID
		#partial switch request.requestType {
		case .PostDirectMessage:
			peerUserID = request.targetUserID
		case .MessageChange:
			peerUserID = request.messageChangePeerID
			clientMessageID = request.editClientMessageID
		}
		MainRouterState_enqueueChannelDatabaseRequest(
			pm,
			state,
			request.peerID,
			common.DatabaseUnknownOutcomeRequest {
				kind = kind,
				actorUserId = request.requesterUserID,
				roomId = request.roomID,
				peerUserId = peerUserID,
				messageId = request.messageID,
				clientMessageId = clientMessageID,
				blobId = request.blobID,
				registrationMode = request.registrationMode,
			},
			lookup,
		)
	}
	clear(&state.unknownOutcomes)
}

// The readers of a message that was looked up have just heard of it. If it was edited before they
// did, which takes a second outage in between, they hear of the edit now, with its change number
// and the one before it for each of them (protocol 53). wraps are those of a sealed direct
// message's edit, for each device its own (protocol 54). Everything is borrowed.
MainRouterState_sendMissedEdit :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	messageID, editCount: int,
	edit: common.MessageEdit,
	readerUserIDs: [dynamic]int,
	changeID: int,
	previousChangeIDs: [dynamic]int,
	wraps: [dynamic]common.DirectMessageDeviceWrap = nil,
) {
	direct := request.requestType == .PostDirectMessage
	MainRouterState_handleMessageChangeResult(
		pm,
		state,
		PendingDBRequest {
			messageChangeAction = direct ? .EditDirect : .EditRoom,
			roomID = request.roomID,
			messageID = messageID,
		},
		databaseSuccess(
			common.DatabaseMessageChangeResult {
				senderId = request.requesterUserID,
				recipientId = direct ? request.targetUserID : 0,
				editCount = editCount,
				edit = edit,
				readerUserIds = readerUserIDs,
				changeId = changeID,
				previousChangeIds = previousChangeIDs,
				wraps = wraps,
			},
		),
	)
}
