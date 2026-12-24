package common

import "core:crypto"

// Message reports (protocol 48, issue #267): a reader hands one message to the people who
// moderate, in a form they can check themselves.
//
// What makes a report worth anything is the sender's signature over the message, which neither
// the reporter nor the server can make. So a report carries the signed bytes of exactly one
// version of a message (the original, or one edit) and, for a sealed one, the message key that
// opens those bytes and nothing else (e2ee.odin: a sender chain's key of one index, or a direct
// message envelope's own random key). The handler's client checks the signature against its own
// pin of the sender and opens the text itself (checkMessageReport); the server's word for either
// is never shown as proof.
//
// The server copies the signed bytes from its own rows. It never opens a message: whether a
// disclosed key fits is for the handler's client to find out. Only when its row holds the bytes
// no more, because the message was deleted, does it take the ones the reporter sent, and only
// after checking the sender's signature over them.
//
// Who handles a report (DATABASE_HANDLES_REPORT_SQL, one rule for listing, closing, downloading
// and being told): an admin, and for a room's message also an account that could delete it with
// Manage messages (#154): a member whose role covers the room, that can read the message and
// outranks its sender (#113). Never the account the report is about, admin or not.

// Reports one account may file in any 60 minutes, and have open at any time.
MESSAGE_REPORTS_PER_HOUR :: 10
MESSAGE_REPORTS_OPEN_MAX :: 50
// Requests about reports (ClientReportMessage, ClientListMessageReports, ClientCloseMessageReport
// together) one session may send at once, and how many of those come back per second. The limits
// above count only reports that were filed; this one also counts what was refused, so that no
// session keeps the database busy. Far more than people or their clients need.
MESSAGE_REPORT_REQUESTS_BURST :: 60
MESSAGE_REPORT_REQUESTS_PER_SECOND :: 1
// Reports one ServerMessageReports page carries.
MESSAGE_REPORTS_PAGE_MAX :: 20
// How long a closed report is kept, with everything it holds.
MESSAGE_REPORTS_RETENTION_DAYS :: 90
// How long the files of a message whose sender deleted it stay for the open reports that list them,
// from the delete on (#316). They go sooner when the last of those reports is closed.
MESSAGE_REPORT_FILES_KEPT_DAYS :: 30
// A report's reason and a handler's closing note: at most this many bytes of UTF-8 without
// control characters, both optional (messageReportTextIsValid).
MESSAGE_REPORT_TEXT_MAX_BYTES :: ATTACHMENT_REMOVE_REASON_MAX_BYTES

messageReportTextIsValid :: proc(text: string) -> bool {
	return attachmentRemoveReasonIsValid(text)
}

// ClientReportMessage: reports one version of messageId in a room (conversationId its ID) or a
// direct conversation (conversationId the peer's user ID). originalClientMessageId is the
// message's, clientMessageId the reported version's: the same for the original text, an edit's
// for that edit.
//
// messageKey opens a sealed version, and is zero for a plaintext one. With the report stored,
// the server and every handler can read that version, and open its files, from then on.
//
// content and signature (plaintext) or sealed (a SealedRoomMessage, or directMessageEvidence's
// bytes) are the signed bytes as the reporter has them. The server uses them only when its own
// row holds none, and checks them first; it takes the files from its own rows in any case.
ClientReportMessagePayload :: struct {
	kind:                    MessageEditsKind,
	conversationId:          int,
	messageId:               int,
	originalClientMessageId: ClientMessageID,
	clientMessageId:         ClientMessageID,
	messageKey:              MessageKey,
	reason:                  string,
	content:                 string,
	signature:               SignatureBytes,
	sealed:                  []u8,
	// Protocol 54: the signer of these bytes, used only together with them.
	signer:                  MessageSigner `cbor_tag:"signer"`,
}

ClientReportMessagePayload_deinit :: proc(payload: ^ClientReportMessagePayload) {
	crypto.zero_explicit(&payload.messageKey, size_of(payload.messageKey))
	wipeAndDeleteString(&payload.reason)
	wipeAndDeleteString(&payload.content)
	delete(payload.sealed)
	payload^ = {}
}

// The shape a report must have before the server looks at the message.
clientReportMessageIsValid :: proc(payload: ClientReportMessagePayload) -> bool {
	return(
		(payload.kind == .Room || payload.kind == .Direct) &&
		payload.conversationId > 0 &&
		payload.messageId > 0 &&
		clientMessageIDIsSet(payload.originalClientMessageId) &&
		clientMessageIDIsSet(payload.clientMessageId) &&
		messageReportTextIsValid(payload.reason) &&
		len(payload.content) <= CHAT_MESSAGE_MAX_BYTES &&
		len(payload.sealed) <= SEALED_ENVELOPE_CORE_MAX_BYTES \
	)
}

// What became of a report, in the order the server decides. The values are the wire format.
MessageReportStatus :: enum u8 {
	Unknown         = 0,
	Filed           = 1,
	Invalid         = 2, // Malformed, or a key for a plaintext version, or none for a sealed one
	NotFound        = 3, // No such message or version, or none this account can read
	OwnMessage      = 4,
	AlreadyReported = 5, // This account has an open report on this version
	TooMany         = 6, // MESSAGE_REPORTS_PER_HOUR
	TooManyOpen     = 7, // MESSAGE_REPORTS_OPEN_MAX
	// The message was deleted, so the server has nothing to copy, and the bytes sent with the
	// report are not what its sender signed.
	NoEvidence      = 8,
}

// ServerMessageReportResult: the answer to ClientReportMessage, to the asking session only.
// noHandler is set on a filed report nobody can read as things are: its subject is the server's
// only admin (a banned one does not count). It is kept, for an admin made later.
ServerMessageReportResultPayload :: struct {
	kind:            MessageEditsKind,
	conversationId:  int,
	messageId:       int,
	clientMessageId: ClientMessageID,
	status:          MessageReportStatus,
	noHandler:       bool,
}

// ClientListMessageReports: a page of the open or the closed reports this account handles,
// newest first. beforeId is the cursor, as for history: 0 for the newest page, otherwise the
// oldest report ID the client holds. countOnly asks for openCount without any report, which is
// all a badge needs. An account that handles nothing gets an empty page, not a refusal.
ClientListMessageReportsPayload :: struct {
	closed:    bool,
	beforeId:  int,
	countOnly: bool,
}

// One report as its handler gets it. Everything here but the signed bytes is the server's word:
// who reported it, the times, and which message it says this is. checkMessageReport says what
// the bytes prove.
//
// roomId is the room of a room message, with roomName the room's name now ("" once it is gone);
// for a direct message recipientId is the side that reported it. versionAt is when the server
// stored the reported version. attachments are the original's files (an edit has none), blobId
// and size only for a sealed message, with removed set once a file is gone. messageDeleted says
// the message itself was deleted since; the report's copy is not touched by that.
//
// recipientIdentityPublicKey is the recipient's identity key of a sealed direct message, which
// the sender's signature covers, so a wrong one only makes the check fail.
//
// reporterId is 0 once that account is gone. closedAt is "" for an open report; closedById is 0
// for a closed one whose closer's account is gone. Strings and bytes are owned once decoded.
MessageReportEntry :: struct {
	id:                         int,
	kind:                       MessageEditsKind,
	roomId:                     int,
	roomName:                   string,
	senderId:                   int,
	recipientId:                int,
	messageId:                  int,
	originalClientMessageId:    ClientMessageID,
	clientMessageId:            ClientMessageID,
	versionAt:                  string,
	messageDeleted:             bool,
	content:                    string,
	signature:                  SignatureBytes,
	sealed:                     []u8,
	signer:                     MessageSigner `cbor_tag:"signer"`, // Protocol 54
	messageKey:                 MessageKey,
	recipientIdentityPublicKey: IdentityPublicKeyBytes,
	attachments:                [dynamic]AttachmentRef,
	reporterId:                 int,
	reason:                     string,
	reportedAt:                 string,
	closedById:                 int,
	closedAt:                   string,
	note:                       string,
}

MessageReportEntry_deinit :: proc(entry: ^MessageReportEntry) {
	crypto.zero_explicit(&entry.messageKey, size_of(entry.messageKey))
	delete(entry.roomName)
	delete(entry.versionAt)
	wipeAndDeleteString(&entry.content)
	delete(entry.sealed)
	AttachmentRefs_deinit(&entry.attachments)
	wipeAndDeleteString(&entry.reason)
	delete(entry.reportedAt)
	delete(entry.closedAt)
	wipeAndDeleteString(&entry.note)
	entry^ = {}
}

MessageReportEntries_deinit :: proc(entries: ^[dynamic]MessageReportEntry) {
	for &entry in entries {
		MessageReportEntry_deinit(&entry)
	}
	delete(entries^)
	entries^ = nil
}

// ServerMessageReports: the page asked for (closed, beforeId and countOnly echoed), whether
// older ones follow, and openCount, how many open reports this account handles now.
ServerMessageReportsPayload :: struct {
	closed:    bool,
	beforeId:  int,
	countOnly: bool,
	entries:   [dynamic]MessageReportEntry,
	hasMore:   bool,
	openCount: int,
}

ServerMessageReportsPayload_deinit :: proc(payload: ^ServerMessageReportsPayload) {
	MessageReportEntries_deinit(&payload.entries)
}

// Whether a decoded report is well formed enough to list: whatever is wrong with its evidence is
// checkMessageReport's to say, since a handler should see that somebody filed it.
messageReportEntryIsValid :: proc(entry: MessageReportEntry) -> bool {
	conversationOK := false
	#partial switch entry.kind {
	case .Room:
		conversationOK = entry.roomId > 0 && entry.recipientId == 0
	case .Direct:
		conversationOK = entry.roomId == 0 && entry.recipientId > 0
	}
	return(
		conversationOK &&
		entry.id > 0 &&
		entry.senderId > 0 &&
		entry.messageId >= 0 &&
		entry.reporterId >= 0 &&
		entry.closedById >= 0 &&
		len(entry.versionAt) > 0 &&
		len(entry.reportedAt) > 0 &&
		messageReportTextIsValid(entry.reason) &&
		messageReportTextIsValid(entry.note) \
	)
}

// ClientCloseMessageReport: a handler closes an open report with an optional note. A closed
// report is a record and stays closed; the message can be reported again. Refused with a
// ServerProtocolError (MESSAGE_REPORT_NOT_FOUND_MESSAGE also for one this account does not
// handle, MESSAGE_REPORT_CLOSED_MESSAGE, MESSAGE_REPORT_NOTE_INVALID_MESSAGE).
ClientCloseMessageReportPayload :: struct {
	reportId: int,
	note:     string,
}

ClientCloseMessageReportPayload_deinit :: proc(payload: ^ClientCloseMessageReportPayload) {
	wipeAndDeleteString(&payload.note)
}

// ServerMessageReportChanged: a report was filed (closed false) or closed, to every session of
// the accounts that handle it, the one that closed it included. Nobody else hears of it: not the
// reported account, and not the reporter either. The client moves its open count by one, which
// stays exact because every list answer sets it and both arrive in the order the database
// decided them.
ServerMessageReportChangedPayload :: struct {
	reportId:   int,
	closed:     bool,
	closedById: int,
	closedAt:   string,
	note:       string,
}

ServerMessageReportChangedPayload_deinit :: proc(payload: ^ServerMessageReportChangedPayload) {
	delete(payload.closedAt)
	payload.closedAt = ""
	wipeAndDeleteString(&payload.note)
}

// Refusals as ServerProtocolError messages. Clients match them; never reword one.
MESSAGE_REPORT_NOT_FOUND_MESSAGE :: "Report not found"
MESSAGE_REPORT_CLOSED_MESSAGE :: "This report is already closed"
// Past MESSAGE_REPORT_REQUESTS_BURST; nothing of the request was looked at.
MESSAGE_REPORT_LIMIT_MESSAGE :: "Too many report requests; try again in a minute"
MESSAGE_REPORT_NOTE_INVALID_MESSAGE ::
	"The note must be at most 500 bytes, without control characters"

// ── Checking a report ─────────────────────────────────────────────────────────────────────

// What a handler's client found out about a report by itself.
MessageReportVerdict :: enum u8 {
	None, // Not checked yet
	// The sender signed exactly this version of this message, and this is its text. finding.signer
	// says whether the device that signed it still counts.
	Verified,
	// Protocol 54: signed by a device of the sender's that the client does not know, or that names
	// a device list it does not have. Nothing else was looked at: the client asks for the lists and
	// checks again.
	WaitingForLists,
	// The bytes are not a message, or the sender's identity key did not sign them for this
	// server, conversation, message ID and version: forged, altered, or somebody else's.
	NotSigned,
	// The sender signed the bytes, but the disclosed key does not open them. Nothing is known of
	// the text; the message may still be what the reporter says it is.
	WrongKey,
	// Signed and opened, but it is another version than the report says: an edit reported as the
	// original, or an edit of another message.
	WrongVersion,
}

// A checked report. content (the text) is set only for a Verified one. sealed holds an opened
// sealed message, whose files carry their keys; MessageReportFinding_deinit wipes it.
MessageReportFinding :: struct {
	verdict: MessageReportVerdict,
	// Of a Verified one (protocol 54): Valid, RemovedDevice or AccountKeyRemoved, and the device.
	signer:  DeviceSignatureResult,
	device:  DeviceEntry,
	content: string,
	sealed:  SealedDirectMessagePlaintext,
}

MessageReportFinding_deinit :: proc(
	finding: ^MessageReportFinding,
	allocator := context.allocator,
) {
	wipeAndDeleteString(&finding.content, allocator)
	SealedDirectMessagePlaintext_deinit(&finding.sealed, allocator)
	finding^ = {}
}

// Checks a report against the caller's pins: serverIdentityPublicKey for the server it came from
// and sender, the account key and the device lists of the account it names as the sender. Both must
// be the caller's own; the server's idea of them proves nothing.
//
// The signature binds the server, the room (or both sides), the sender, the version's client
// message ID, an edit's original, and for a sealed room message its epoch, chain and index. So a
// report cannot pass a message off as sent elsewhere, by somebody else, or as another version. A
// sealed edit names its original inside the seal instead, which is why that is checked after it
// opened.
checkMessageReport :: proc(
	entry: MessageReportEntry,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	sender: ^KnownDeviceLists,
	allocator := context.allocator,
) -> MessageReportFinding {
	entry := entry
	defer crypto.zero_explicit(&entry.messageKey, size_of(entry.messageKey))
	if entry.kind != .Room && entry.kind != .Direct {
		return {verdict = .NotSigned}
	}
	signedBy, device, signer := findMessageSigner(sender, entry.signer)
	#partial switch signer {
	case .Valid:
	case .UnknownDevice:
		return {verdict = .WaitingForLists}
	case:
		return {verdict = .NotSigned}
	}
	signer = judgeMessageSigner(sender, entry.signer, device, true)
	isEdit := entry.clientMessageId != entry.originalClientMessageId
	if len(entry.sealed) == 0 {
		if !plaintextEvidenceIsSigned(
			PlaintextEvidence {
				kind = entry.kind,
				conversationID = entry.kind == .Room ? entry.roomId : entry.recipientId,
				senderUserID = entry.senderId,
				original = entry.originalClientMessageId,
				version = entry.clientMessageId,
				content = entry.content,
				signature = entry.signature,
				attachments = entry.attachments[:],
			},
			serverIdentityPublicKey,
			signedBy,
		) {
			return {verdict = .NotSigned}
		}
		if signer == .WaitingForLists {
			return {verdict = .WaitingForLists}
		}
		return {
			verdict = .Verified,
			signer = signer,
			device = device,
			content = cloneText(entry.content, allocator),
		}
	}

	plaintext: SealedDirectMessagePlaintext
	err: E2EEError
	if entry.kind == .Room {
		plaintext, err = openRoomMessageEvidence(
			entry.sealed,
			RoomMessageContext {
				serverIdentityPublicKey = serverIdentityPublicKey,
				roomID = entry.roomId,
				senderUserID = entry.senderId,
				clientMessageID = entry.clientMessageId,
			},
			signedBy,
			entry.messageKey,
			allocator,
		)
	} else {
		plaintext, err = openDirectMessageEvidence(
			entry.sealed,
			DirectMessageAADFields {
				serverIdentityPublicKey = serverIdentityPublicKey,
				senderUserID = entry.senderId,
				recipientUserID = entry.recipientId,
				senderIdentityPublicKey = sender.accountKey,
				recipientIdentityPublicKey = entry.recipientIdentityPublicKey,
				clientMessageID = entry.clientMessageId,
			},
			entry.messageKey,
			allocator,
			signedBy,
		)
	}
	#partial switch err {
	case .None:
	case .BadKeyCommitment, .BadCiphertext, .BadPadding, .BadPlaintext:
		// Past the signature: the sender signed these bytes. A key they do not commit to is the
		// reporter's doing (or the server's). A body that opens but is no message is the sender's,
		// and so is one that does not open with the key the bytes commit to; no client showed
		// either to anybody as text.
		return {verdict = .WrongKey}
	case:
		return {verdict = .NotSigned}
	}
	if signer == .WaitingForLists {
		SealedDirectMessagePlaintext_deinit(&plaintext, allocator)
		return {verdict = .WaitingForLists}
	}
	namesOriginal := plaintext.hasReplaces && plaintext.replaces == entry.originalClientMessageId
	if plaintext.hasReplaces != isEdit || isEdit && !namesOriginal {
		SealedDirectMessagePlaintext_deinit(&plaintext, allocator)
		return {verdict = .WrongVersion}
	}
	content := cloneText(plaintext.content, allocator)
	return {
		verdict = .Verified,
		signer = signer,
		device = device,
		content = content,
		sealed = plaintext,
	}
}

// Opens a sealed room message with the message key a member disclosed: the signature against
// the sender's pin, then the body, then its plaintext. The key is one index of a sender chain:
// neither the chain key nor any other index follows from it (deriveSenderMessageKey is one-way).
openRoomMessageEvidence :: proc(
	sealed: []u8,
	roomContext: RoomMessageContext,
	signer: VerifyingKey,
	messageKey: MessageKey,
	allocator := context.allocator,
) -> (
	plaintext: SealedDirectMessagePlaintext,
	err: E2EEError,
) {
	message := decodeSealedRoomMessage(sealed) or_return
	buffer: [SEALED_ROOM_MESSAGE_MAX_BYTES]u8
	defer crypto.zero_explicit(&buffer, size_of(buffer))
	opened := openRoomMessage(
		message,
		roomContext,
		signer,
		messageKey,
		buffer[:],
	) or_return
	return decodeSealedDirectMessagePlaintext(opened, allocator)
}

// One version of a plaintext message with what its signature must bind. conversationID is the
// room, or a direct message's recipient. attachments are the message's files, which only the
// original version signs.
PlaintextEvidence :: struct {
	kind:           MessageEditsKind,
	conversationID: int,
	senderUserID:   int,
	original:       ClientMessageID,
	version:        ClientMessageID,
	content:        string,
	signature:      SignatureBytes,
	attachments:    []AttachmentRef,
}

// Whether signer signed evidence. Shared by the handler's client (with a device of its pin) and the
// server (with one of the account's, for a message it no longer has).
plaintextEvidenceIsSigned :: proc(
	evidence: PlaintextEvidence,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
	signer: VerifyingKey,
) -> bool {
	if evidence.version != evidence.original {
		fields := MessageChangeFields {
			serverIdentityPublicKey = serverIdentityPublicKey,
			conversationID          = evidence.conversationID,
			senderUserID            = evidence.senderUserID,
			original                = evidence.original,
			edit                    = evidence.version,
		}
		verify := evidence.kind == .Room ? verifyRoomMessageEdit : verifyDirectMessageEdit
		return verify(fields, evidence.content, signer, evidence.signature)
	}
	if evidence.kind == .Room {
		return verifyPlaintextRoomMessage(
			PlaintextRoomMessageFields {
				serverIdentityPublicKey = serverIdentityPublicKey,
				roomID = evidence.conversationID,
				senderUserID = evidence.senderUserID,
				clientMessageID = evidence.version,
			},
			evidence.content,
			signer,
			evidence.signature,
			evidence.attachments,
		)
	}
	return verifyPlaintextDirectMessage(
		PlaintextDirectMessageFields {
			serverIdentityPublicKey = serverIdentityPublicKey,
			senderUserID = evidence.senderUserID,
			recipientUserID = evidence.conversationID,
			clientMessageID = evidence.version,
		},
		evidence.content,
		signer,
		evidence.signature,
		evidence.attachments,
	)
}

@(private = "file")
cloneText :: proc(text: string, allocator := context.allocator) -> string {
	copied := make([]u8, len(text), allocator)
	copy(copied, text)
	return string(copied)
}

// ── Database IPC (server router ↔ database worker) ───────────────────────────────────────

// Files a report (server/database_message_reports.odin). The router checked the shape; every
// other check is in the statement that stores it. reason, content and sealed are owned.
DatabaseReportMessageRequest :: struct {
	reporterId:              int,
	kind:                    MessageEditsKind,
	conversationId:          int,
	messageId:               int,
	originalClientMessageId: ClientMessageID,
	clientMessageId:         ClientMessageID,
	messageKey:              MessageKey,
	reason:                  string,
	content:                 string,
	signature:               SignatureBytes,
	sealed:                  []u8,
	signer:                  MessageSigner,
	serverIdentityPublicKey: IdentityPublicKeyBytes,
}

DatabaseReportMessageRequest_deinit :: proc(request: ^DatabaseReportMessageRequest) {
	crypto.zero_explicit(&request.messageKey, size_of(request.messageKey))
	wipeAndDeleteString(&request.reason)
	wipeAndDeleteString(&request.content)
	delete(request.sealed)
	request.sealed = nil
}

// handlerUserIds (owned) are the accounts that handle the filed report.
DatabaseReportMessageResult :: struct {
	status:         MessageReportStatus,
	reportId:       int,
	handlerUserIds: [dynamic]int,
}

DatabaseReportMessageResult_deinit :: proc(result: ^DatabaseReportMessageResult) {
	delete(result.handlerUserIds)
	result.handlerUserIds = nil
}

DatabaseListMessageReportsRequest :: struct {
	actorUserId: int,
	closed:      bool,
	beforeId:    int,
	countOnly:   bool,
}

DatabaseListMessageReportsResult :: struct {
	entries:   [dynamic]MessageReportEntry,
	hasMore:   bool,
	openCount: int,
}

DatabaseListMessageReportsResult_deinit :: proc(result: ^DatabaseListMessageReportsResult) {
	MessageReportEntries_deinit(&result.entries)
}

DatabaseCloseMessageReportRequest :: struct {
	actorUserId: int,
	reportId:    int,
	note:        string,
}

DatabaseCloseMessageReportRequest_deinit :: proc(request: ^DatabaseCloseMessageReportRequest) {
	wipeAndDeleteString(&request.note)
}

MessageReportCloseOutcome :: enum u8 {
	NotFound, // No such report, or none the account handles
	AlreadyClosed,
	Applied,
}

// closedAt and note are owned; handlerUserIds (owned) as in DatabaseReportMessageResult.
// releasedBlobs (owned) are the files that stayed for this report alone (#316) and go now, with
// the kind of removal that everybody else has seen.
DatabaseCloseMessageReportResult :: struct {
	outcome:        MessageReportCloseOutcome,
	closedAt:       string,
	note:           string,
	handlerUserIds: [dynamic]int,
	releasedBlobs:  [dynamic]DatabaseAttachmentBlob,
}

DatabaseCloseMessageReportResult_deinit :: proc(result: ^DatabaseCloseMessageReportResult) {
	delete(result.closedAt)
	wipeAndDeleteString(&result.note)
	delete(result.handlerUserIds)
	delete(result.releasedBlobs)
	result^ = {}
}

// The hourly pass: deletes the reports closed more than MESSAGE_REPORTS_RETENTION_DAYS ago.
DatabaseSweepMessageReportsRequest :: struct {}

DatabaseSweepMessageReportsResult :: struct {
	deleted: int,
}
