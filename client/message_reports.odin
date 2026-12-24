package client

// Message reports (protocol 48, #267, common/message_reports.odin): handing one message to the
// people who moderate, and checking what others handed over. The dialog and the Reports page are
// message_report_ui.odin's.
//
// Reporting:
// - State_messageReportSource copies what a report of a cached message can say: every version
//   this client has verified (the original and the edits it holds), each with the bytes its sender
//   signed and, for a sealed one, the key that opens that version and nothing else. A version is
//   offered only when it passes the very check a handler will run (common.checkMessageReport), so
//   nobody files something that then reads "not verified" through no fault of their own. The copy
//   outlives the cached message: a delete that arrives while somebody writes their reason takes
//   nothing out of the report.
// - State_reportMessage sends one version. The answer is ServerMessageReportResult.
//
// Handling:
// - Who handles reports follows the server's rule closely enough to decide what to show: an
//   admin, or an account that moderates a room (State_messageReportScope), and of the reports in
//   it only those about accounts it outranks (messageReportRanks). The server decides which
//   reports each of them gets. Whenever either changes, what this client holds is dropped and
//   asked for again, so a role taken away takes the reports with it.
// - What this client asks for by itself (a report was filed, a rank changed) is only noted
//   (MessageReportFetch.wanted) and goes out as soon as it may: never while the same request is
//   on its way, and no faster than the server allows for good. So a burst of changes costs a
//   request or two, not one each. A refused one goes out again after a pause, and the user, who
//   did not ask, is not told (State_messageReportsSendWanted). What the user asks for goes out at
//   once.
// - ServerConnection.messageReports holds the pages asked for and the open count. The count is
//   kept for the badge without any page (countOnly); the pages carry other people's words, so
//   they live only while somebody looks at them (State_messageReportsDrop).
// - Every report is checked here, against this profile's pin of the sender and the pinned server
//   key. The server's word that something was said is never shown: without a verified finding the
//   text stays hidden. A sender this client never met is fetched and pinned like any other, and
//   the report is Pending until that is settled.

import "../common"
import "core:crypto"
import "core:encoding/cbor"
import "core:math/rand"
import "core:strings"

MESSAGE_REPORT_NOT_VERIFIED_TEXT :: "Its text is not verified, so a report could prove nothing"
MESSAGE_REPORT_OWN_TEXT :: "This is your own message"
MESSAGE_REPORT_NO_VERSION_TEXT :: "This client no longer has what a report of this message needs"
MESSAGE_REPORT_EDIT_NOT_LOADED_TEXT :: "The version you see is still being loaded"
MESSAGE_REPORT_UNKNOWN_TEXT :: "This report is not in the list any more"
MESSAGE_REPORT_NOT_HANDLER_TEXT :: "This account handles no reports on this server"
MESSAGE_REPORT_REASON_INVALID_TEXT ::
	"The reason must be at most 500 bytes, without control characters"
// After each request this client sent by itself: what it cost has come back by then.
MESSAGE_REPORT_FETCH_PACE_MS :: 1000 / common.MESSAGE_REPORT_REQUESTS_PER_SECOND

// ── Transport (network worker) ───────────────────────────────────

ClientServerTransport_translateMessageReportPacket :: proc(
	transport: ^ClientServerTransport,
	innerPacket: common.Packet,
) -> (
	ClientTransportRuntimeEvent,
	bool,
) {
	// Fixed-size byte fields decode through the temporary allocator; use the heap.
	#partial switch innerPacket.messageType {
	case .ServerMessageReportResult:
		payload: common.ServerMessageReportResultPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   (payload.kind != .Room && payload.kind != .Direct) ||
		   payload.conversationId <= 0 ||
		   payload.messageId <= 0 ||
		   payload.status > max(common.MessageReportStatus) {
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message report result payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .MessageReportResult,
				serverID = transport.serverID,
				messageReportResult = payload,
			},
			true
	case .ServerMessageReports:
		payload: common.ServerMessageReportsPayload
		// The entries hold the keys of the reported messages, so every copy the decoder outgrows
		// is wiped.
		valid :=
			common.unmarshalSecretPayload(innerPacket.payload, &payload) == nil &&
			payload.beforeId >= 0 &&
			payload.openCount >= 0 &&
			len(payload.entries) <= common.MESSAGE_REPORTS_PAGE_MAX
		for entry, index in payload.entries {
			if !valid {
				break
			}
			// Newest first, older than the cursor, and all of the list asked for.
			valid =
				common.messageReportEntryIsValid(entry) &&
				(len(entry.closedAt) > 0) == payload.closed &&
				(payload.beforeId == 0 || entry.id < payload.beforeId) &&
				(index == 0 || entry.id < payload.entries[index - 1].id)
		}
		if !valid {
			common.ServerMessageReportsPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message reports payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .MessageReportsReceived,
				serverID = transport.serverID,
				messageReports = payload,
			},
			true
	case .ServerMessageReportChanged:
		payload: common.ServerMessageReportChangedPayload
		if cbor.unmarshal(innerPacket.payload, &payload, temp_allocator = context.allocator) !=
			   nil ||
		   payload.reportId <= 0 ||
		   payload.closedById < 0 ||
		   (len(payload.closedAt) > 0) != payload.closed ||
		   !common.messageReportTextIsValid(payload.note) {
			common.ServerMessageReportChangedPayload_deinit(&payload)
			return ClientServerTransport_invalidPayloadEvent(
					transport,
					"invalid message report change payload",
				),
				true
		}
		return ClientTransportRuntimeEvent {
				kind = .MessageReportChanged,
				serverID = transport.serverID,
				messageReportChanged = payload,
			},
			true
	}
	return {}, false
}

// One request of this file ready to go out, borrowed for the send.
MessageReportSend :: struct {
	messageType: common.MessageType,
	report:      common.ClientReportMessagePayload,
	list:        common.ClientListMessageReportsPayload,
	close:       common.ClientCloseMessageReportPayload,
}

MessageReportSendBridge :: proc(transport: ^ClientServerTransport, send: MessageReportSend) -> bool

// Tests swap this to observe sends without a live session.
messageReportSendBridge: MessageReportSendBridge = ClientServerTransport_sendMessageReport

ClientServerTransport_sendMessageReport :: proc(
	transport: ^ClientServerTransport,
	send: MessageReportSend,
) -> bool {
	#partial switch send.messageType {
	case .ClientReportMessage:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.report,
		)
	case .ClientListMessageReports:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.list,
		)
	case .ClientCloseMessageReport:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			send.messageType,
			send.close,
		)
	}
	return false
}

// Sends through the bridge under the worker lock. "" on success, else why.
@(private = "file")
State_sendMessageReportRequest :: proc(
	state: ^State,
	serverID: int,
	send: MessageReportSend,
) -> string {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 || !State_isServerConnected(state, serverID) {
		return NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	defer ClientNetworkWorker_unlock(state.networkWorker)
	if messageReportSendBridge(transport, send) {
		return ""
	}
	return "Could not send the request"
}

// ── Reporting: what a report can say ─────────────────────────────

// One verified version of a message, with everything a report of it sends. Owned; sealed is the
// evidence of a sealed version (a room message's sealed bytes, or directMessageEvidence's part
// of an envelope) and empty for a plaintext one, whose signed text is text.
MessageReportVersion :: struct {
	clientMessageID: common.ClientMessageID,
	editNumber:      int, // 0 for the original, else counted from 1 as in the edit history
	at:              string,
	text:            string,
	fileCount:       int, // The message's files; only the original version carries them
	signature:       common.SignatureBytes,
	sealed:          []u8,
	signer:          common.MessageSigner, // Protocol 54: the device whose signature it is
	ownWrap:         []u8, // Borrowed, and only until messageKey is there
	messageKey:      common.MessageKey,
}

MessageReportVersion_deinit :: proc(version: ^MessageReportVersion) {
	crypto.zero_explicit(&version.messageKey, size_of(version.messageKey))
	common.wipeAndDeleteString(&version.text)
	delete(version.at)
	delete(version.sealed)
	version^ = {}
}

// What a report of one cached message can say: its versions oldest first, and which of them the
// reader sees now. complete is false while edits the server holds are not loaded here.
MessageReportSource :: struct {
	serverID:       int,
	kind:           common.ReadMarkerKind,
	conversationID: int,
	messageID:      int,
	original:       common.ClientMessageID,
	senderID:       int,
	readerID:       int, // This account: the recipient of a direct message it can report
	shown:          common.ClientMessageID,
	versions:       [dynamic]MessageReportVersion,
	complete:       bool,
}

MessageReportSource_deinit :: proc(source: ^MessageReportSource) {
	for &version in source.versions {
		MessageReportVersion_deinit(&version)
	}
	delete(source.versions)
	source^ = {}
}

// The held version with clientMessageID, or nil.
MessageReportSource_version :: proc(
	source: ^MessageReportSource,
	clientMessageID: common.ClientMessageID,
) -> ^MessageReportVersion {
	for &version in source.versions {
		if version.clientMessageID == clientMessageID {
			return &version
		}
	}
	return nil
}

// Why messageID cannot be reported here, for its menu entry; "" when it can.
State_messageReportBlocked :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> string {
	facts, found := State_messageChangeFacts(state, serverID, kind, conversationID, messageID)
	switch {
	case !facts.connected:
		return NOT_CONNECTED_MESSAGE
	case !found:
		return MESSAGE_NOT_LOADED_MESSAGE
	case facts.deleted:
		return MESSAGE_ALREADY_DELETED_TEXT
	case facts.own:
		return MESSAGE_REPORT_OWN_TEXT
	case !facts.opened:
		return MESSAGE_REPORT_NOT_VERIFIED_TEXT
	}
	return ""
}

// The keys a version is checked with before it is offered: the same as a handler's client uses,
// except that they are this profile's own pins.
@(private = "file")
MessageReportSourceKeys :: struct {
	server:    common.IdentityPublicKeyBytes,
	sender:    common.KnownDeviceLists, // Borrowed
	recipient: common.IdentityPublicKeyBytes,
}

// Adds a copy of version (borrowed) to source when a handler's check of it would pass and read
// exactly the text shown here.
@(private = "file")
messageReportAddVersion :: proc(
	source: ^MessageReportSource,
	keys: ^MessageReportSourceKeys,
	version: MessageReportVersion,
	attachments: [dynamic]common.AttachmentRef,
) {
	entry := common.MessageReportEntry {
		kind                       = messageEditsKindOf(source.kind),
		senderId                   = source.senderID,
		messageId                  = source.messageID,
		originalClientMessageId    = source.original,
		clientMessageId            = version.clientMessageID,
		signature                  = version.signature,
		sealed                     = version.sealed,
		signer                     = version.signer,
		messageKey                 = version.messageKey,
		recipientIdentityPublicKey = keys.recipient,
		attachments                = attachments,
	}
	defer crypto.zero_explicit(&entry.messageKey, size_of(entry.messageKey))
	if len(version.sealed) == 0 {
		entry.content = version.text
	}
	if source.kind == .Room {
		entry.roomId = source.conversationID
	} else {
		entry.recipientId = source.readerID
	}
	finding := common.checkMessageReport(entry, keys.server, &keys.sender)
	defer common.MessageReportFinding_deinit(&finding)
	if finding.verdict != .Verified || finding.content != version.text {
		return
	}
	copied := version
	defer crypto.zero_explicit(&copied.messageKey, size_of(copied.messageKey))
	copied.at = strings.clone(version.at)
	copied.text = strings.clone(version.text)
	copied.sealed = nil
	copied.ownWrap = nil
	if len(version.sealed) > 0 {
		copied.sealed = make([]u8, len(version.sealed))
		copy(copied.sealed, version.sealed)
	}
	common.appendWiping(&source.versions, copied)
}

// Fills in what a sealed version's evidence needs: the key that opens it and no other message,
// and for a direct message the part of its envelope the sender signed. false when this client
// cannot (its chain is gone, or its own key is).
@(private = "file")
State_messageReportDisclose :: proc(
	state: ^State,
	source: MessageReportSource,
	open: DirectOpenKeys,
	sender: common.KnownDeviceLists,
	version: ^MessageReportVersion,
	messageID: int, // An edit's own ID with isEdit
	isEdit: bool,
) -> bool {
	if len(version.sealed) == 0 {
		return true
	}
	// #85: what is on this disk says it without the key that opened it once. A history page may have
	// come without a direct message's wraps (message_sync_pages.odin).
	if State_messageCacheDisclose(state, source, version, messageID, isEdit) {
		return true
	}
	if source.kind == .Room {
		keyOK: bool
		version.messageKey, keyOK = State_roomMessageKey(
			state,
			source.serverID,
			source.conversationID,
			source.senderID,
			version.sealed,
		)
		return keyOK
	}
	signedBy := messageSignedBy(sender, version.signer)
	if !open.hasOwnKeyPair || signedBy.verdict != .Check {
		return false
	}
	opened, err := common.openDirectMessage(
		version.sealed,
		common.DirectMessageAADFields {
			serverIdentityPublicKey = open.serverIdentityPublicKey,
			senderUserID = source.senderID,
			recipientUserID = source.readerID,
			senderIdentityPublicKey = sender.accountKey,
			recipientIdentityPublicKey = open.ownIdentityPublicKey,
			clientMessageID = version.clientMessageID,
		},
		open.ownUserID,
		open.ownKeyPair,
		ownKEMKey = open.ownKEMKey,
		disclosedKey = &version.messageKey,
		own = common.directMessageOwnWrap(version.ownWrap),
		signer = signedBy.key,
	)
	common.SealedDirectMessagePlaintext_deinit(&opened)
	if err != .None {
		return false
	}
	evidenceOK: bool
	version.sealed, evidenceOK = common.directMessageEvidence(version.sealed)
	return evidenceOK
}

// Copies what a report of a cached message can say. errorMessage (static) says why there is
// nothing to report; otherwise the caller frees source, which may still lack the shown version
// while complete is false (MessageReportSource).
State_messageReportSource :: proc(
	state: ^State,
	serverID: int,
	kind: common.ReadMarkerKind,
	conversationID, messageID: int,
) -> (
	source: MessageReportSource,
	errorMessage: string,
) {
	if blocked := State_messageReportBlocked(state, serverID, kind, conversationID, messageID);
	   len(blocked) > 0 {
		return {}, blocked
	}
	open := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&open)
	if !open.ready {
		return {}, NOT_CONNECTED_MESSAGE
	}
	source = MessageReportSource {
		serverID       = serverID,
		kind           = kind,
		conversationID = conversationID,
		messageID      = messageID,
		readerID       = open.ownUserID,
	}
	original: MessageReportVersion
	view: ^MessageEditView
	lastEdit: common.MessageEdit
	attachments: [dynamic]common.AttachmentRef
	editCount := 0
	switch kind {
	case .Room:
		entry := State_roomMessageEntry(state, serverID, conversationID, messageID)
		original = MessageReportVersion {
			clientMessageID = entry.clientMessageId,
			at              = entry.timestamp,
			text            = entry.content,
			signature       = entry.signature,
			sealed          = entry.sealed,
			signer          = entry.signer,
		}
		source.senderID = entry.senderId
		view, lastEdit, editCount = &entry.edit, entry.lastEdit, entry.editCount
		attachments = entry.attachments
	case .Direct:
		entry := State_directMessageEntry(state, serverID, conversationID, messageID)
		original = MessageReportVersion {
			clientMessageID = entry.clientMessageId,
			at              = entry.timestamp,
			text            = entry.content,
			signature       = entry.signature,
			sealed          = entry.envelope,
			signer          = entry.signer,
			ownWrap         = entry.ownWrap,
		}
		source.senderID = entry.senderId
		view, lastEdit, editCount = &entry.edit, entry.lastEdit, entry.editCount
		attachments = entry.attachments
	}
	original.fileCount = len(attachments)
	source.original = original.clientMessageID
	source.shown = view.shownEditID > 0 ? view.shownEditClientID : source.original
	source.complete = editCount == 0 || (view.editsLoaded && len(view.edits) >= editCount)

	sender, hasSender := State_senderDevices(
		state,
		serverID,
		kind == .Room ? conversationID : 0,
		source.senderID,
	).?
	if !hasSender {
		MessageReportSource_deinit(&source)
		return {}, MESSAGE_REPORT_NOT_VERIFIED_TEXT
	}
	keys := MessageReportSourceKeys {
		server    = open.serverIdentityPublicKey,
		sender    = sender,
		recipient = open.ownIdentityPublicKey,
	}
	if State_messageReportDisclose(state, source, open, sender, &original, messageID, false) {
		messageReportAddVersion(&source, &keys, original, attachments)
	}
	crypto.zero_explicit(&original.messageKey, size_of(original.messageKey))
	for edit, index in view.edits {
		if view.editStatuses[index] != .Verified {
			continue
		}
		version := messageReportEditVersion(edit, edit.content, index + 1)
		if State_messageReportDisclose(state, source, open, sender, &version, edit.id, true) {
			messageReportAddVersion(&source, &keys, version, nil)
		}
		crypto.zero_explicit(&version.messageKey, size_of(version.messageKey))
	}
	// The latest edit comes with the message, so it is here before the history is.
	if view.status == .Verified &&
	   lastEdit.id == view.shownEditID &&
	   MessageReportSource_version(&source, lastEdit.clientMessageId) == nil {
		version := messageReportEditVersion(lastEdit, view.shownContent, editCount)
		if State_messageReportDisclose(state, source, open, sender, &version, lastEdit.id, true) {
			messageReportAddVersion(&source, &keys, version, nil)
		}
		crypto.zero_explicit(&version.messageKey, size_of(version.messageKey))
	}
	if len(source.versions) == 0 && source.complete {
		MessageReportSource_deinit(&source)
		return {}, MESSAGE_REPORT_NO_VERSION_TEXT
	}
	return source, ""
}

// A cached edit as a version (borrowed); text is its verified, opened text.
@(private = "file")
messageReportEditVersion :: proc(
	edit: common.MessageEdit,
	text: string,
	number: int,
) -> MessageReportVersion {
	return MessageReportVersion {
		clientMessageID = edit.clientMessageId,
		editNumber = number,
		at = edit.timestamp,
		text = text,
		signature = edit.signature,
		sealed = edit.sealed,
		signer = edit.signer,
		ownWrap = edit.ownWrap,
	}
}

// Files a report of one version of source with an optional reason. "" when it went out: the
// answer is a MessageReportResult event. forgeKey is the live proof's: it sends a key that does
// not open the version, which only the handler's client can find out.
State_reportMessage :: proc(
	state: ^State,
	source: ^MessageReportSource,
	clientMessageID: common.ClientMessageID,
	reason: string,
	forgeKey := false,
) -> string {
	version := MessageReportSource_version(source, clientMessageID)
	if version == nil {
		if source.complete {
			return MESSAGE_REPORT_NO_VERSION_TEXT
		}
		return MESSAGE_REPORT_EDIT_NOT_LOADED_TEXT
	}
	trimmed := strings.trim_space(reason)
	if !common.messageReportTextIsValid(trimmed) {
		return MESSAGE_REPORT_REASON_INVALID_TEXT
	}
	send := MessageReportSend {
		messageType = .ClientReportMessage,
		report = common.ClientReportMessagePayload {
			kind = messageEditsKindOf(source.kind),
			conversationId = source.conversationID,
			messageId = source.messageID,
			originalClientMessageId = source.original,
			clientMessageId = version.clientMessageID,
			messageKey = version.messageKey,
			reason = trimmed,
			signature = version.signature,
			sealed = version.sealed,
			signer = version.signer,
		},
	}
	defer crypto.zero_explicit(&send.report.messageKey, size_of(send.report.messageKey))
	if len(version.sealed) == 0 {
		send.report.content = version.text
	} else if forgeKey {
		send.report.messageKey[0] ~= 1
	}
	return State_sendMessageReportRequest(state, source.serverID, send)
}

// ── Handling: what this client holds ─────────────────────────────

// What this client found out about a report by itself.
MessageReportCheck :: enum u8 {
	Pending, // The sender's key, device or device list is being fetched
	Verified, // The sender signed the text in the row
	NotVerified, // MessageReportRow.verdict says why
	CannotCheck, // No key of the sender to check it with
}

// One report as its handler's client holds it. text and files are set only for a Verified one,
// owned and wiped. checkedWith is the pin the check used, so another one checks it again.
MessageReportRow :: struct {
	entry:        common.MessageReportEntry,
	check:        MessageReportCheck,
	verdict:      common.MessageReportVerdict,
	device:       MessageDeviceView, // Verified: what is said of the device that signed it
	// NotVerified, because nobody has heard of the device yet: checked again when keys change.
	noDevice:     bool,
	checkedWith:  common.IdentityPublicKeyBytes,
	text:         string,
	files:        [dynamic]MessageFile,
	// The files the server lists are not those in the sender's signed or sealed list.
	filesChanged: bool,
	// It was Pending when its page arrived and is not any more (the harness prints that).
	settledLate:  bool,
	// The message was deleted or a file of it removed since the server sent this, and what became
	// of its files is not known before the list is there again (State_messageReportsMessageDeleted,
	// State_messageReportsFileRemoved).
	filesUnsure:  bool,
}

@(private = "file")
MessageReportRow_clearFinding :: proc(row: ^MessageReportRow) {
	common.wipeAndDeleteString(&row.text)
	MessageFiles_deinit(&row.files)
	row.filesChanged = false
	row.verdict = .None
	row.device = {}
	row.noDevice = false
	row.checkedWith = {}
}

MessageReportRow_deinit :: proc(row: ^MessageReportRow) {
	MessageReportRow_clearFinding(row)
	common.MessageReportEntry_deinit(&row.entry)
	row^ = {}
}

// The held part of one list, newest first and without gaps. The rows hold the disclosed keys in
// place, so whatever grows, shrinks or merges them wipes what it leaves behind
// (common/wiping_allocator.odin).
MessageReportList :: struct {
	rows:    [dynamic]MessageReportRow,
	loaded:  bool,
	hasMore: bool,
	error:   string, // Why the last request the user made was refused. Owned.
}

@(private = "file")
MessageReportList_clear :: proc(list: ^MessageReportList) {
	for &row in list.rows {
		MessageReportRow_deinit(&row)
	}
	delete(list.rows)
	delete(list.error)
	list^ = {}
}

MessageReportList_setError :: proc(list: ^MessageReportList, message: string) {
	delete(list.error)
	list.error = strings.clone(message)
}

// What ClientListMessageReports asks for: the open list, the closed one, or only how many are
// open.
MessageReportFetchKind :: enum u8 {
	Open,
	Closed,
	Count,
}

// The requests of one kind.
MessageReportFetch :: struct {
	wanted:     bool, // Goes out by itself as soon as it may
	asked:      bool, // The user asked for one on its way, so they are told of a refusal
	unanswered: int,
	// So many of the unanswered ones went out before the list was let go: what they bring may no
	// longer be this account's to see, or nobody looks any more.
	outdated:   int,
}

// The reports of one server (ServerConnection.messageReports): the open list first, then the
// closed one. scope is what this account handled when they were asked for, 0 for nothing, and
// ranks whom it outranked then.
MessageReports :: struct {
	lists:     [2]MessageReportList,
	fetches:   [MessageReportFetchKind]MessageReportFetch,
	// Holds back what goes out by itself, after a request and longer after a refusal.
	pause:     E2EERetry,
	openCount: int,
	scope:     u64,
	ranks:     u64,
	page:      MessageReportsPage, // message_report_ui.odin
}

MessageReports_deinit :: proc(reports: ^MessageReports) {
	for &list in reports.lists {
		MessageReportList_clear(&list)
	}
	MessageReportsPage_deinit(&reports.page)
	reports^ = {}
}

@(private = "file")
messageReportListIndex :: proc(closed: bool) -> int {
	return closed ? 1 : 0
}

messageReportFetchKind :: proc(closed: bool) -> MessageReportFetchKind {
	return closed ? .Closed : .Open
}

// Whether a list is held, or will be once its answer is there. A change to it is then asked for.
@(private = "file")
MessageReports_follows :: proc(reports: ^MessageReports, closed: bool) -> bool {
	fetch := reports.fetches[messageReportFetchKind(closed)]
	return(
		reports.lists[messageReportListIndex(closed)].loaded ||
		fetch.wanted ||
		fetch.unanswered > fetch.outdated 	)
}

// Whether the page shows this list now.
@(private = "file")
State_messageReportsOnScreen :: proc(state: ^State, serverID: int, closed: bool) -> bool {
	settings := state.serverSettings
	reports := State_messageReports(state, serverID)
	return settings.open && settings.serverID == serverID && reports.page.showClosed == closed
}

// Lets both lists go, with every request for them. One already on its way still gets its answer,
// which State_messageReportsReceived then does not take in.
@(private = "file")
MessageReports_letGo :: proc(reports: ^MessageReports) {
	for &list in reports.lists {
		MessageReportList_clear(&list)
	}
	for &fetch in reports.fetches {
		fetch.wanted = false
		fetch.asked = false
		fetch.outdated = fetch.unanswered
	}
}

// The reports held for serverID, or nil.
State_messageReports :: proc(state: ^State, serverID: int) -> ^MessageReports {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return nil
	}
	return &state.serverConnections[index].messageReports
}

// Which reports this account handles, as one number that changes when the set does: 0 for none,
// 1 for an admin, else a hash of the rooms it moderates. Asked for every frame; whose reports
// it gets in them is messageReportRanks'.
State_messageReportScope :: proc(state: ^State, serverID: int) -> u64 {
	if State_isServerAdmin(state, serverID) {
		return 1
	}
	cacheIndex := State_serverRoomCacheIndex(state^, serverID)
	if cacheIndex < 0 || !State_isServerConnected(state, serverID) {
		return 0
	}
	hash := u64(0xcbf29ce484222325)
	found := false
	for room in state.server_room_caches[cacheIndex].rooms {
		if State_moderatesRoomMessages(state, serverID, room.id) {
			found = true
			hash = (hash ~ u64(room.id)) * 0x100000001b3
		}
	}
	return found ? hash | 2 : 0
}

State_handlesMessageReports :: proc(state: ^State, serverID: int) -> bool {
	return State_messageReportScope(state, serverID) != 0
}

// The open reports this account handles, for a badge; 0 for everybody else.
State_openMessageReportCount :: proc(state: ^State, serverID: int) -> int {
	reports := State_messageReports(state, serverID)
	if reports == nil || reports.scope == 0 || !State_isServerConnected(state, serverID) {
		return 0
	}
	return reports.openCount
}

// The accounts of the directory that this one does not outrank, as one number: a moderator gets
// no reports about them (rank, #113). It changes with a role that is given, taken away,
// moved or deleted, this account's own or somebody else's, and with nothing else.
@(private = "file")
messageReportRanks :: proc(state: ^State, serverID: int) -> (ranks: u64) {
	index := State_serverDirectCacheIndex(state^, serverID)
	if index < 0 {
		return
	}
	roles := State_roles(state, serverID)
	selfRank := State_selfRank(state, serverID)
	for user in state.serverDirectCaches[index].users {
		// As in State_outranks: a role this client was not told of counts as high.
		if selfRank < accountRank(user, roles, 0) {
			continue
		}
		// Mixed, so that the sum says who they are and not only how many, in any order.
		mixed := u64(user.id) * 0x9e3779b97f4a7c15
		ranks += (mixed ~ (mixed >> 29)) * 0xbf58476d1ce4e5b9
	}
	return
}

// After anything that may change what this account handles (sign-in, the room list, its own
// permissions, anybody's roles and their order): a changed scope or rank drops every report held
// and asks again, for the count alone unless a list was held or the page is open.
State_messageReportsSync :: proc(state: ^State, serverID: int) {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return
	}
	scope := State_messageReportScope(state, serverID)
	ranks := scope > 1 ? messageReportRanks(state, serverID) : 0
	if scope == reports.scope && ranks == reports.ranks {
		return
	}
	// The page draws what is held, so with it on screen the list it shows is asked for again,
	// also after a reconnect or for somebody who began to handle reports while looking.
	showClosed := reports.page.showClosed
	openWanted :=
		MessageReports_follows(reports, false) ||
		State_messageReportsOnScreen(state, serverID, false)
	closedWanted :=
		MessageReports_follows(reports, true) ||
		State_messageReportsOnScreen(state, serverID, true)
	MessageReports_letGo(reports)
	if scope != reports.scope {
		// Only while somebody's rank is all that changed does a note being written stay with its
		// form, which goes if its report does not come back (State_messageReportsReceived).
		MessageReportsPage_deinit(&reports.page)
		reports.page.showClosed = scope != 0 && showClosed
		reports.openCount = 0
	}
	reports.scope = scope
	reports.ranks = ranks
	if scope == 0 {
		return
	}
	reports.fetches[.Open].wanted = openWanted
	reports.fetches[.Closed].wanted = closedWanted
	reports.fetches[.Count].wanted = !openWanted && !closedWanted
	State_messageReportsSendWanted(state, serverID)
}

// The session ended: what was held may no longer be this account's to see.
State_messageReportsConnectionReset :: proc(state: ^State, serverID: int) {
	if reports := State_messageReports(state, serverID); reports != nil {
		MessageReports_deinit(reports)
	}
	State_messageReportDialogConnectionLost(state, serverID)
}

// Nobody looks at the reports any more: their words go, the count stays.
State_messageReportsDrop :: proc(state: ^State, serverID: int) {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return
	}
	// A list that never went out would have brought the count along.
	countWanted := false
	for fetch in reports.fetches {
		countWanted ||= fetch.wanted
	}
	MessageReports_letGo(reports)
	reports.fetches[.Count].wanted = countWanted
	MessageReportsPage_deinit(&reports.page)
}

// Sends one request of a kind and counts it. "" when it went out.
@(private = "file")
State_sendMessageReportsFetch :: proc(
	state: ^State,
	serverID: int,
	kind: MessageReportFetchKind,
	beforeID := 0,
) -> string {
	errorMessage := State_sendMessageReportRequest(
		state,
		serverID,
		MessageReportSend {
			messageType = .ClientListMessageReports,
			list = common.ClientListMessageReportsPayload {
				closed = kind == .Closed,
				beforeId = max(beforeID, 0),
				countOnly = kind == .Count,
			},
		},
	)
	if len(errorMessage) > 0 {
		return errorMessage
	}
	reports := State_messageReports(state, serverID)
	reports.fetches[kind].unanswered += 1
	if beforeID <= 0 {
		// The newest page has everything that was waited for, and every page the count.
		reports.fetches[kind].wanted = false
		reports.fetches[.Count].wanted = false
	}
	return ""
}

// Sends what is wanted, unless the same is on its way or a pause holds it back: its answer, or
// State_messageReportsTick once the pause is over, comes back here.
@(private = "file")
State_messageReportsSendWanted :: proc(state: ^State, serverID: int) {
	reports := State_messageReports(state, serverID)
	nowMS := State_e2eeNowMS(state)
	if reports == nil || reports.scope == 0 || E2EERetry_paused(reports.pause, nowMS) {
		return
	}
	for kind in MessageReportFetchKind {
		fetch := reports.fetches[kind]
		if !fetch.wanted || fetch.unanswered > 0 {
			continue
		}
		if len(State_sendMessageReportsFetch(state, serverID, kind)) > 0 {
			E2EERetry_failed(&reports.pause, nowMS, rand.float64())
			return
		}
		reports.pause.dueMS = max(reports.pause.dueMS, nowMS) + MESSAGE_REPORT_FETCH_PACE_MS
	}
}

// Periodic work (the frame loop and the harness call it): what waited for a pause goes out.
State_messageReportsTick :: proc(state: ^State) {
	for &connection in state.serverConnections {
		wanted := false
		for fetch in connection.messageReports.fetches {
			wanted ||= fetch.wanted
		}
		if wanted && State_isServerConnected(state, connection.serverID) {
			State_messageReportsSendWanted(state, connection.serverID)
		}
	}
}

// The server refused something, and it may have been a request for reports: message is shown for
// one the user made, and one this client made by itself goes out again after a pause.
State_messageReportsFetchRefused :: proc(state: ^State, serverID: int, message: string) {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return
	}
	again := false
	for &fetch, kind in reports.fetches {
		if fetch.unanswered == 0 {
			continue
		}
		switch {
		case fetch.asked:
			MessageReportList_setError(&reports.lists[kind == .Closed ? 1 : 0], message)
		case fetch.outdated == fetch.unanswered:
			// Nobody waits for its rows, but its count was good.
			reports.fetches[.Count].wanted = true
			again = true
		case:
			fetch.wanted = true
			again = true
		}
		fetch.asked = false
		fetch.unanswered = 0
		fetch.outdated = 0
	}
	if again {
		E2EERetry_failed(&reports.pause, State_e2eeNowMS(state), rand.float64())
	}
}

// Asks for a page of the open or the closed reports, for the user: beforeID 0 for the newest. ""
// when it went out.
State_requestMessageReports :: proc(
	state: ^State,
	serverID: int,
	closed: bool,
	beforeID := 0,
) -> string {
	if !State_handlesMessageReports(state, serverID) {
		if !State_isServerConnected(state, serverID) {
			return NOT_CONNECTED_MESSAGE
		}
		return MESSAGE_REPORT_NOT_HANDLER_TEXT
	}
	kind := messageReportFetchKind(closed)
	errorMessage := State_sendMessageReportsFetch(state, serverID, kind, beforeID)
	if len(errorMessage) == 0 {
		reports := State_messageReports(state, serverID)
		reports.fetches[kind].asked = true
		MessageReportList_setError(&reports.lists[messageReportListIndex(closed)], "")
	}
	return errorMessage
}

// Load more: the page after the oldest report held.
State_requestMoreMessageReports :: proc(state: ^State, serverID: int, closed: bool) -> string {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return NOT_CONNECTED_MESSAGE
	}
	list := &reports.lists[messageReportListIndex(closed)]
	if len(list.rows) == 0 || !list.hasMore {
		return State_requestMessageReports(state, serverID, closed)
	}
	oldest := list.rows[len(list.rows) - 1].entry.id
	return State_requestMessageReports(state, serverID, closed, oldest)
}

// The held report reportID and whether it is in the closed list, or nil.
State_messageReportRow :: proc(
	state: ^State,
	serverID, reportID: int,
) -> (
	row: ^MessageReportRow,
	closed: bool,
) {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return nil, false
	}
	for &list, listIndex in reports.lists {
		for &candidate in list.rows {
			if candidate.entry.id == reportID {
				return &candidate, listIndex == 1
			}
		}
	}
	return nil, false
}

// ServerMessageReports: sets the open count, and puts the page's reports in place of whatever
// was held of the same range. A page says everything there is between its cursor and its last
// report, so a held one missing from that range is gone. Takes the entries.
State_messageReportsReceived :: proc(
	state: ^State,
	serverID: int,
	page: ^common.ServerMessageReportsPayload,
) {
	defer common.ServerMessageReportsPayload_deinit(page)
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return
	}
	list := &reports.lists[messageReportListIndex(page.closed)]
	fetch := &reports.fetches[page.countOnly ? .Count : messageReportFetchKind(page.closed)]
	// Without a request left, the refusal that ended the wait was of something else (refusals do
	// not say of what), and which requests were outdated is forgotten. So a list that is not held
	// takes nothing from such an answer when nobody looks at it, or when it is about to be asked
	// for again.
	unasked := fetch.unanswered == 0 && !list.loaded
	outdated :=
		fetch.outdated > 0 ||
		(unasked &&
				(fetch.wanted || !State_messageReportsOnScreen(state, serverID, page.closed)))
	fetch.outdated = max(fetch.outdated - 1, 0)
	fetch.unanswered = max(fetch.unanswered - 1, 0)
	fetch.asked &&= fetch.unanswered > 0
	if reports.pause.failures > 0 {
		// The server works again, also when it says so by itself (#276).
		E2EERetry_sooner(&reports.pause, State_e2eeNowMS(state), rand.float64())
		reports.pause.failures = 0
	}
	defer State_messageReportsSendWanted(state, serverID)
	if reports.scope == 0 {
		// The account lost its rights while the answer was on its way.
		return
	}
	reports.openCount = page.openCount
	if page.countOnly || outdated {
		return
	}
	MessageReportList_setError(list, "")

	high := page.beforeId == 0 ? max(int) : page.beforeId
	low := 0
	if page.hasMore && len(page.entries) > 0 {
		low = page.entries[len(page.entries) - 1].id
	}
	held := list.rows
	merged := make([dynamic]MessageReportRow, 0, len(held) + len(page.entries))
	// The newest page reaches nothing that is held: more reports came than one page has. What is
	// held would leave a gap, so it goes.
	gap := page.beforeId == 0 && len(held) > 0 && low > held[0].entry.id
	keptOlder := false
	for &row in held {
		if row.entry.id >= high {
			common.appendWiping(&merged, row)
			row = {}
		}
	}
	senders := make([dynamic]int, 0, len(page.entries), context.temp_allocator)
	first := len(merged)
	for &entry in page.entries {
		common.appendWiping(&merged, MessageReportRow{entry = entry})
		append(&senders, entry.senderId)
		entry = {}
	}
	last := len(merged)
	for &row in held {
		if row.entry.id > 0 && row.entry.id < low && !gap {
			common.appendWiping(&merged, row)
			row = {}
			keptOlder = true
		}
	}
	for &row in held {
		MessageReportRow_deinit(&row)
	}
	delete(held)
	list.rows = merged
	list.loaded = true
	if !keptOlder {
		list.hasMore = page.hasMore
	}
	State_messageReportsFetchSenders(state, serverID, senders[:])
	for &row in list.rows[first:last] {
		State_messageReportCheckRow(state, serverID, &row)
	}
	// A form whose report is not there any more, out of this account's reach now perhaps.
	if closing := reports.page.closing; !page.closed && closing != 0 {
		if row, _ := State_messageReportRow(state, serverID, closing); row == nil {
			MessageReportsPage_closed(&reports.page, closing)
		}
	}
}

// Asks for the keys of senders this client has no pin of.
@(private = "file")
State_messageReportsFetchSenders :: proc(state: ^State, serverID: int, senders: []int) {
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	unknown := make([dynamic]int, 0, len(senders), context.temp_allocator)
	for userID in senders {
		if _, known := State_directIdentityFor(state, serverID, keys, userID).?; !known {
			append(&unknown, userID)
		}
	}
	_ = State_e2eeRequestUserKeys(state, serverID, unknown[:])
}

// Checks a report against this profile's pin of its sender. Everything shown of what somebody
// said comes from here.
@(private = "file")
State_messageReportCheckRow :: proc(state: ^State, serverID: int, row: ^MessageReportRow) {
	MessageReportRow_clearFinding(row)
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	sender, known := State_accountDevices(state, serverID, row.entry.senderId).?
	if !keys.ready || !known {
		mayArrive :=
			!keys.ready ||
			State_e2eeIsFetching(state, serverID, row.entry.senderId) ||
			State_directKeyMayArrive(state, serverID, row.entry.senderId)
		row.check = mayArrive ? .Pending : .CannotCheck
		return
	}
	finding := common.checkMessageReport(row.entry, keys.serverIdentityPublicKey, &sender)
	defer common.MessageReportFinding_deinit(&finding)
	row.verdict = finding.verdict
	row.checkedWith = sender.accountKey
	if finding.verdict == .WaitingForLists {
		if State_messageSignerWaits(state, serverID, row.entry.senderId, row.entry.signer) {
			row.check = .Pending
			return
		}
		// The server has nothing to say about that device, so it is nobody's.
		row.verdict = .NotSigned
		row.noDevice = true
	}
	if finding.verdict != .Verified {
		row.check = .NotVerified
		return
	}
	row.check = .Verified
	#partial switch finding.signer {
	case .RemovedDevice:
		row.device = {.Removed, finding.device.removedAt}
	case .AccountKeyRemoved:
		row.device = {.AccountKeyRemoved, finding.device.removedAt}
	}
	// isKept in every conversation: a removed device is always said, whatever the server's date,
	// because somebody is judged by it.
	messageDeviceSettle(&row.device, row.entry.versionAt, isLive = false, isKept = true)
	row.text = finding.content
	finding.content = ""
	if len(row.entry.sealed) == 0 {
		// The signature covers a plaintext message's files; an edit has none.
		row.files = messageFilesFromPlain(row.entry.attachments[:])
	} else {
		row.files, row.filesChanged = messageFilesFromSealed(
			row.entry.attachments[:],
			finding.sealed.attachments[:],
		)
	}
}

// Keys changed on serverID: checks what waited for one, and what was checked with another pin.
State_messageReportsKeysChanged :: proc(state: ^State, serverID: int) {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return
	}
	keys := State_directOpenKeys(state, serverID)
	defer DirectOpenKeys_wipe(&keys)
	for &list in reports.lists {
		for &row in list.rows {
			identity, _ := State_directIdentityFor(state, serverID, keys, row.entry.senderId).?
			settled := row.check == .Verified || row.check == .NotVerified
			if settled && identity == row.checkedWith && !row.noDevice {
				continue
			}
			before := row.check
			State_messageReportCheckRow(state, serverID, &row)
			row.settledLate ||= before == .Pending && row.check != .Pending
		}
	}
}

// ServerMessageReportChanged: a report this account handles was filed or closed.
State_messageReportChanged :: proc(
	state: ^State,
	serverID: int,
	change: ^common.ServerMessageReportChangedPayload,
) {
	reports := State_messageReports(state, serverID)
	if reports == nil || reports.scope == 0 {
		return
	}
	if !change.closed {
		reports.openCount += 1
		if MessageReports_follows(reports, false) {
			reports.fetches[.Open].wanted = true
			State_messageReportsSendWanted(state, serverID)
		}
		return
	}
	reports.openCount = max(reports.openCount - 1, 0)
	MessageReportsPage_closed(&reports.page, change.reportId)
	open, closed := &reports.lists[0], &reports.lists[1]
	moved: MessageReportRow
	defer crypto.zero_explicit(&moved.entry.messageKey, size_of(moved.entry.messageKey))
	for &row, index in open.rows {
		if row.entry.id == change.reportId {
			moved = row
			common.orderedRemoveWiping(&open.rows, index)
			break
		}
	}
	if !MessageReports_follows(reports, true) {
		MessageReportRow_deinit(&moved)
		return
	}
	if moved.entry.id == 0 || !closed.loaded {
		// Not held here, or its list still on its way: the server has it.
		MessageReportRow_deinit(&moved)
		reports.fetches[.Closed].wanted = true
		State_messageReportsSendWanted(state, serverID)
		return
	}
	moved.entry.closedById = change.closedById
	delete(moved.entry.closedAt)
	moved.entry.closedAt = change.closedAt
	change.closedAt = ""
	delete(moved.entry.note)
	moved.entry.note = change.note
	change.note = ""
	position := len(closed.rows)
	for &row, index in closed.rows {
		if row.entry.id < moved.entry.id {
			position = index
			break
		}
	}
	if position == len(closed.rows) && closed.hasMore {
		// Older than everything held: Load more brings it.
		MessageReportRow_deinit(&moved)
		return
	}
	// #316: files that are kept for a report go with the last one that lists them. Whether another
	// one is open only the server knows.
	askAgain := moved.filesUnsure || MessageReportRow_keptFiles(&moved) != {}
	moved.filesUnsure = askAgain
	common.reserveWiping(&closed.rows, len(closed.rows) + 1)
	inject_at(&closed.rows, position, moved)
	if askAgain {
		reports.fetches[.Closed].wanted = true
		State_messageReportsSendWanted(state, serverID)
	}
}

// ── Handling: actions ────────────────────────────────────────────

// Closes an open report with an optional note. "" when it went out: a MessageReportChanged event
// says it is closed, a protocol error why not.
State_closeMessageReport :: proc(
	state: ^State,
	serverID, reportID: int,
	note: string,
) -> string {
	trimmed := strings.trim_space(note)
	if !common.messageReportTextIsValid(trimmed) {
		return common.MESSAGE_REPORT_NOTE_INVALID_MESSAGE
	}
	return State_sendMessageReportRequest(
		state,
		serverID,
		MessageReportSend {
			messageType = .ClientCloseMessageReport,
			close = common.ClientCloseMessageReportPayload{reportId = reportID, note = trimmed},
		},
	)
}

// Whether this account may delete a report's message: a room's that is still there, by the rule
// for every message (State_moderatesRoomMessagesOf).
State_mayDeleteReportedMessage :: proc(
	state: ^State,
	serverID: int,
	entry: common.MessageReportEntry,
) -> bool {
	return(
		entry.kind == .Room &&
		!entry.messageDeleted &&
		State_moderatesRoomMessagesOf(state, serverID, entry.roomId, entry.senderId) 	)
}

// Deletes a reported room message for everyone, as from its menu. An admin who is not in the
// room hears nothing of the delete, so the report is asked for again: the server answers in
// order, and the answer says whether the message is gone. "" when both went out.
State_deleteReportedMessage :: proc(state: ^State, serverID, reportID: int) -> string {
	row, closed := State_messageReportRow(state, serverID, reportID)
	if row == nil {
		return MESSAGE_REPORT_UNKNOWN_TEXT
	}
	if !State_mayDeleteReportedMessage(state, serverID, row.entry) {
		return MESSAGE_DELETE_NOT_MODERATOR_MESSAGE
	}
	errorMessage := State_deleteRoomMessage(
		state,
		serverID,
		row.entry.roomId,
		row.entry.messageId,
		asAdmin = true,
	)
	if len(errorMessage) > 0 {
		return errorMessage
	}
	return State_requestMessageReports(state, serverID, closed, reportID + 1)
}

// File index of a verified report, or nil (borrowed).
State_messageReportFile :: proc(state: ^State, serverID, reportID, index: int) -> ^MessageFile {
	row, _ := State_messageReportRow(state, serverID, reportID)
	if row == nil || row.filesChanged || index < 0 || index >= len(row.files) {
		return nil
	}
	return &row.files[index]
}

// A file is gone from the server: reports that list it say so. One that was deleted with its
// message may be there still for whoever handles a report about it (#316):
// State_messageReportsMessageDeleted, which hears of the same delete, finds out. So may one that
// an admin removed, when it was that admin's own. The notice does not say whose hand it was, so
// the lists that name the file are asked for again. byThisAccount: this admin removed it, so it is
// somebody else's and gone.
State_messageReportsFileRemoved :: proc(
	state: ^State,
	serverID: int,
	blobID: common.AttachmentBlobID,
	kind: common.AttachmentRemovalKind,
	byThisAccount := false,
) {
	reports := State_messageReports(state, serverID)
	if reports == nil || kind == .MessageDeleted {
		return
	}
	if kind == .Admin && !byThisAccount {
		State_messageReportsAskAboutFile(state, serverID, blobID)
		return
	}
	for &list in reports.lists {
		for &row in list.rows {
			for &file in row.files {
				if file.blobId == blobID {
					file.removed = true
					file.removalKind = kind
				}
			}
			for &ref in row.entry.attachments {
				if ref.blobId == blobID {
					ref.removed = true
					ref.removalKind = kind
				}
			}
		}
	}
}

// Asks again for the lists that name a file which may have stayed for its report (#316).
@(private = "file")
State_messageReportsAskAboutFile :: proc(
	state: ^State,
	serverID: int,
	blobID: common.AttachmentBlobID,
) {
	reports := State_messageReports(state, serverID)
	askAgain := false
	for &list, listIndex in reports.lists {
		for &row in list.rows {
			for ref in row.entry.attachments {
				if ref.blobId == blobID && !ref.removed {
					row.filesUnsure = true
					reports.fetches[messageReportFetchKind(listIndex == 1)].wanted = true
					askAgain = true
				}
			}
		}
	}
	if askAgain {
		State_messageReportsSendWanted(state, serverID)
	}
}

// A message was deleted in front of this client: its reports say so, and keep their copy. Its
// files stay when its sender deleted it and a report that lists them is open (#316), and go when
// somebody who moderates did. Only the server knows which, so the lists that name them are asked
// for again.
State_messageReportsMessageDeleted :: proc(
	state: ^State,
	serverID: int,
	kind: common.MessageEditsKind,
	messageID: int,
) {
	reports := State_messageReports(state, serverID)
	if reports == nil {
		return
	}
	askAgain := false
	for &list, listIndex in reports.lists {
		for &row in list.rows {
			if row.entry.kind != kind || row.entry.messageId != messageID {
				continue
			}
			row.entry.messageDeleted = true
			if MessageReportRow_hasFiles(&row) {
				row.filesUnsure = true
				reports.fetches[messageReportFetchKind(listIndex == 1)].wanted = true
				askAgain = true
			}
		}
	}
	if askAgain {
		State_messageReportsSendWanted(state, serverID)
	}
}

// How the sender made the files go that the server keeps for a report (#316): with the message
// (MessageDeleted), or by hand as an admin (Admin). Empty when it keeps none.
MessageReportRow_keptFiles :: proc(
	row: ^MessageReportRow,
) -> (
	kinds: bit_set[common.AttachmentRemovalKind],
) {
	for file in row.files {
		if MessageFile_isKept(file) {
			kinds += {file.removalKind}
		}
	}
	return
}

// Whether a reported file is on the server only for those who handle the report.
MessageFile_isKept :: proc(file: MessageFile) -> bool {
	return !file.removed && file.removalKind != .Unknown
}

// Whether a report lists a file that is on the server still, as far as this client knows.
MessageReportRow_hasFiles :: proc(row: ^MessageReportRow) -> bool {
	for file in row.files {
		if !file.removed {
			return true
		}
	}
	return false
}
