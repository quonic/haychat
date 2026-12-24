package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:strings"
import "core:time"

// Message reports (protocol 48, #267; common/message_reports.odin, the statements in
// database_message_reports.odin). The router checks shapes and carries answers; who may report,
// read and close what is decided in the statements alone.
//
// - ClientReportMessage -> .MessageReport -> ServerMessageReportResult to the asking session, and
//   for a filed report ServerMessageReportChanged to every session of its handlers;
// - ClientListMessageReports -> ServerMessageReports, empty for an account that handles nothing;
// - ClientCloseMessageReport -> ServerMessageReportChanged to the handlers, the asker included,
//   or a ServerProtocolError.
//
// The handlers are the accounts the statement named, so the reported account hears nothing: no
// message, no count, and no change to its message. Neither does the reporter once the answer is
// out. The log lines name accounts and IDs, never the text, the reason or the key.
//
// A filed or closed report is announced even when the session that asked is gone, so the pending
// requests outlive their peer's disconnect like .MessageChange ones.

// How often reports closed too long ago are deleted (also once at startup).
MESSAGE_REPORTS_SWEEP_INTERVAL :: time.Hour

MESSAGE_REPORT_INVALID_REQUEST_MESSAGE :: "Invalid message report request"

// What of a request its answer needs back.
MessageReportPending :: struct {
	action:          MessageReportAction,
	kind:            common.MessageEditsKind,
	conversationID:  int,
	clientMessageID: common.ClientMessageID,
	reportID:        int,
	closed:          bool,
	beforeID:        int,
	countOnly:       bool,
}

MessageReportAction :: enum u8 {
	File,
	List,
	Close,
	Sweep, // no peer
}

// One session's requests of one kind, a token each: burst at once, refilled at perSecond. spent
// counts the tokens gone, so a new session's zero value is a full bucket.
RequestBucket :: struct {
	spent: f64,
	at:    time.Tick,
}

// Takes one token at now: false when there is none left.
RequestBucket_take :: proc(
	bucket: ^RequestBucket,
	burst: f64,
	perSecond: f64,
	now: time.Tick,
) -> bool {
	if elapsed := time.tick_diff(bucket.at, now); elapsed > 0 {
		bucket.spent = max(bucket.spent - time.duration_seconds(elapsed) * perSecond, 0)
		bucket.at = now
	}
	if bucket.spent + 1 > burst {
		return false
	}
	bucket.spent += 1
	return true
}

MainRouterState_takeMessageReportRequest :: proc(
	session: ^RouterPeerSession,
	now: time.Tick,
) -> bool {
	return RequestBucket_take(
		&session.messageReportRequests,
		common.MESSAGE_REPORT_REQUESTS_BURST,
		common.MESSAGE_REPORT_REQUESTS_PER_SECOND,
		now,
	)
}

// The session a request about reports came from. ok is false once the request was refused: for
// a peer that is not signed in, or a session past its limit, which costs neither a decode nor a
// statement.
@(private = "file")
MainRouterState_messageReportSession :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
) -> (
	session: RouterPeerSession,
	ok: bool,
) {
	held, known := &state.peerSessions[peerID]
	if !known || !held.isAuthenticated {
		MainRouterState_sendProtocolError(pm, state, peerID, "Unauthenticated message report")
		return {}, false
	}
	if !MainRouterState_takeMessageReportRequest(held, time.tick_now()) {
		MainRouterState_sendProtocolError(pm, state, peerID, common.MESSAGE_REPORT_LIMIT_MESSAGE)
		return {}, false
	}
	return held^, true
}

MainRouterState_handleClientReportMessage :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := MainRouterState_messageReportSession(pm, state, peerID)
	if !ok {
		return
	}
	req: common.ClientReportMessagePayload
	defer common.ClientReportMessagePayload_deinit(&req)
	// It carries the key of the reported message.
	if common.unmarshalSecretPayload(payload, &req) != nil {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			MESSAGE_REPORT_INVALID_REQUEST_MESSAGE,
		)
		return
	}
	pending := MessageReportPending {
		action          = .File,
		kind            = req.kind,
		conversationID  = req.conversationId,
		clientMessageID = req.clientMessageId,
	}
	if !common.clientReportMessageIsValid(req) {
		MainRouterState_sendMessageReportResult(
			pm,
			state,
			peerID,
			pending,
			req.messageId,
			.Invalid,
		)
		return
	}
	common.normalizeReason(&req.reason)
	request := common.DatabaseReportMessageRequest {
		reporterId              = session.authenticatedUserID,
		kind                    = req.kind,
		conversationId          = req.conversationId,
		messageId               = req.messageId,
		originalClientMessageId = req.originalClientMessageId,
		clientMessageId         = req.clientMessageId,
		messageKey              = req.messageKey,
		reason                  = req.reason,
		content                 = req.content,
		signature               = req.signature,
		signer                  = req.signer,
		sealed                  = req.sealed,
		serverIdentityPublicKey = state.serverIdentityPublicKey,
	}
	// The database request owns them now.
	req.reason = ""
	req.content = ""
	req.sealed = nil
	MainRouterState_enqueueMessageReport(pm, state, peerID, session, request, pending, req.messageId)
}

MainRouterState_handleClientListMessageReports :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := MainRouterState_messageReportSession(pm, state, peerID)
	if !ok {
		return
	}
	req: common.ClientListMessageReportsPayload
	if cbor.unmarshal(payload, &req, temp_allocator = context.allocator) != nil ||
	   req.beforeId < 0 {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			MESSAGE_REPORT_INVALID_REQUEST_MESSAGE,
		)
		return
	}
	MainRouterState_enqueueMessageReport(
		pm,
		state,
		peerID,
		session,
		common.DatabaseListMessageReportsRequest {
			actorUserId = session.authenticatedUserID,
			closed = req.closed,
			beforeId = req.beforeId,
			countOnly = req.countOnly,
		},
		MessageReportPending {
			action = .List,
			closed = req.closed,
			beforeID = req.beforeId,
			countOnly = req.countOnly,
		},
	)
}

MainRouterState_handleClientCloseMessageReport :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	payload: []u8,
) {
	session, ok := MainRouterState_messageReportSession(pm, state, peerID)
	if !ok {
		return
	}
	req: common.ClientCloseMessageReportPayload
	defer common.ClientCloseMessageReportPayload_deinit(&req)
	if cbor.unmarshal(payload, &req, temp_allocator = context.allocator) != nil ||
	   req.reportId <= 0 {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			MESSAGE_REPORT_INVALID_REQUEST_MESSAGE,
		)
		return
	}
	if !common.messageReportTextIsValid(req.note) {
		MainRouterState_sendProtocolError(
			pm,
			state,
			peerID,
			common.MESSAGE_REPORT_NOTE_INVALID_MESSAGE,
		)
		return
	}
	common.normalizeReason(&req.note)
	MainRouterState_enqueueMessageReport(
		pm,
		state,
		peerID,
		session,
		common.DatabaseCloseMessageReportRequest {
			actorUserId = session.authenticatedUserID,
			reportId = req.reportId,
			note = strings.clone(req.note),
		},
		MessageReportPending{action = .Close, reportID = req.reportId},
	)
}

@(private = "file")
MainRouterState_enqueueMessageReport :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	session: RouterPeerSession,
	request: common.DatabaseQueryRequest,
	pending: MessageReportPending,
	messageID := 0,
) {
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		peerID,
		request,
		PendingDBRequest {
			requestType = .MessageReport,
			sessionID = session.transport.sessionID,
			targetUserID = session.authenticatedUserID,
			messageID = messageID,
			messageReport = pending,
		},
	)
}

@(private = "file")
MainRouterState_sendMessageReportResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	peerID: u32,
	pending: MessageReportPending,
	messageID: int,
	status: common.MessageReportStatus,
	noHandler := false,
) {
	MainRouterState_sendPeerMessage(
		pm,
		state,
		peerID,
		.ServerMessageReportResult,
		common.ServerMessageReportResultPayload {
			kind = pending.kind,
			conversationId = pending.conversationID,
			messageId = messageID,
			clientMessageId = pending.clientMessageID,
			status = status,
			noHandler = noHandler,
		},
	)
}

MainRouterState_handleMessageReportResult :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	request: PendingDBRequest,
	response: common.DatabaseQueryResponse,
) {
	pending := request.messageReport
	if pending.action == .Sweep {
		swept, ok := response.result.(common.DatabaseSweepMessageReportsResult)
		if !response.success || !ok {
			fmt.printfln("[Reports] Deleting old reports failed: %s", response.message)
		} else if swept.deleted > 0 {
			fmt.printfln(
				"[Reports] Deleted %d reports closed more than %d days ago",
				swept.deleted,
				common.MESSAGE_REPORTS_RETENTION_DAYS,
			)
		}
		return
	}
	_, live := attachmentSession(state, request.peerID, request.sessionID)
	#partial switch result in response.result {
	case common.DatabaseReportMessageResult:
		if !response.success {
			break
		}
		if result.status == .Filed {
			fmt.printfln(
				"[Reports] Report %d filed by user %d (message %d, %v %d)",
				result.reportId,
				request.targetUserID,
				request.messageID,
				pending.kind,
				pending.conversationID,
			)
			MainRouterState_announceMessageReport(
				pm,
				state,
				result.handlerUserIds[:],
				common.ServerMessageReportChangedPayload{reportId = result.reportId},
			)
		}
		if live {
			MainRouterState_sendMessageReportResult(
				pm,
				state,
				request.peerID,
				pending,
				request.messageID,
				result.status,
				result.status == .Filed && len(result.handlerUserIds) == 0,
			)
		}
		return
	case common.DatabaseListMessageReportsResult:
		if !response.success {
			break
		}
		if live {
			MainRouterState_sendPeerMessage(
				pm,
				state,
				request.peerID,
				.ServerMessageReports,
				common.ServerMessageReportsPayload {
					closed = pending.closed,
					beforeId = pending.beforeID,
					countOnly = pending.countOnly,
					entries = result.entries,
					hasMore = result.hasMore,
					openCount = result.openCount,
				},
			)
		}
		return
	case common.DatabaseCloseMessageReportResult:
		if !response.success {
			break
		}
		switch result.outcome {
		case .Applied:
			fmt.printfln(
				"[Reports] Report %d closed by user %d",
				pending.reportID,
				request.targetUserID,
			)
			// #316: what stayed for this report alone goes now, and the downloads through it end.
			released := make([]common.AttachmentBlobID, len(result.releasedBlobs))
			defer delete(released)
			for blob, index in result.releasedBlobs {
				MainRouterState_attachmentCancelDownloads(
					pm,
					state,
					blob.blobId,
					blob.removalKind,
				)
				released[index] = blob.blobId
			}
			MainRouterState_attachmentDeleteRemovedFiles(pm, state, released)
			MainRouterState_announceMessageReport(
				pm,
				state,
				result.handlerUserIds[:],
				common.ServerMessageReportChangedPayload {
					reportId = pending.reportID,
					closed = true,
					closedById = request.targetUserID,
					closedAt = result.closedAt,
					note = result.note,
				},
			)
		case .AlreadyClosed, .NotFound:
			message := common.MESSAGE_REPORT_NOT_FOUND_MESSAGE
			if result.outcome == .AlreadyClosed {
				message = common.MESSAGE_REPORT_CLOSED_MESSAGE
			}
			if live {
				MainRouterState_sendProtocolError(
					pm,
					state,
					request.peerID,
					message,
				)
			}
		}
		return
	}
	if live {
		MainRouterState_databaseFailed(pm, state, request.peerID, response, false)
	}
}

@(private = "file")
MainRouterState_announceMessageReport :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	handlerUserIDs: []int,
	notice: common.ServerMessageReportChangedPayload,
) {
	for userID in handlerUserIDs {
		MainRouterState_sendMessageToUserID(
			pm,
			state,
			userID,
			.ServerMessageReportChanged,
			notice,
		)
	}
}

// Once a lost database connection is back (#276): the one request whose answer was lost may have
// filed or closed a report that nobody was told of, and a count asked for in the outage was
// refused, so every session gets its count again (0 for everybody who handles none). The
// retention pass may have been refused too, and runs again.
MainRouterState_messageReportsDatabaseBack :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	now: time.Tick,
) {
	for peerID, session in state.peerSessions {
		if !session.isAuthenticated {
			continue
		}
		MainRouterState_enqueueMessageReport(
			pm,
			state,
			peerID,
			session,
			common.DatabaseListMessageReportsRequest {
				actorUserId = session.authenticatedUserID,
				countOnly = true,
			},
			MessageReportPending{action = .List, countOnly = true},
		)
	}
	state.nextMessageReportSweep = now
}

// Runs on every main loop pass: starts the retention pass at startup and then hourly, but not
// while there is no database to do it in.
MainRouterState_messageReportsTick :: proc(
	pm: ^ProcessManager,
	state: ^MainRouterState,
	now: time.Tick,
) {
	if state.databaseDisconnected || time.tick_diff(state.nextMessageReportSweep, now) < 0 {
		return
	}
	state.nextMessageReportSweep = time.tick_add(now, MESSAGE_REPORTS_SWEEP_INTERVAL)
	MainRouterState_enqueueChannelDatabaseRequest(
		pm,
		state,
		0,
		common.DatabaseSweepMessageReportsRequest{},
		PendingDBRequest {
			requestType = .MessageReport,
			messageReport = MessageReportPending{action = .Sweep},
		},
	)
}
