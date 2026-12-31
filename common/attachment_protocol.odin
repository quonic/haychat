package common

import "core:strings"
import "core:unicode/utf8"

// Attachment control messages and database IPC (protocol 26, attachments plan F1). The control
// messages are CBOR on the control channel; the chunks are binary on channel 5
// (attachment_wire.odin). Every refusal is a ServerAttachmentRefused naming the request ID (for
// a begin) or the blob ID, with one of the sentences below.

// Refusal sentences. Clients may match them; never reword one.
ATTACHMENTS_DISABLED_MESSAGE :: "Attachments are disabled on this server"
ATTACHMENT_INVALID_REQUEST_MESSAGE :: "Invalid attachment request"
ATTACHMENT_TOO_LARGE_MESSAGE :: "Attachment is too large"
ATTACHMENT_QUOTA_MESSAGE :: "Attachment storage quota exceeded"
ATTACHMENT_RATE_MESSAGE :: "Attachment upload limit reached; try again later"
ATTACHMENT_STORAGE_FULL_MESSAGE :: "Server storage is full"
ATTACHMENT_NOT_MEMBER_MESSAGE :: "Not a room member"
ATTACHMENT_ENCRYPTION_MISMATCH_MESSAGE :: "Attachment encryption does not match the room"
ATTACHMENT_UNKNOWN_RECIPIENT_MESSAGE :: "Unknown direct message recipient"
ATTACHMENT_TOO_MANY_UPLOADS_MESSAGE :: "Too many uploads at once"
ATTACHMENT_TOO_MANY_DOWNLOADS_MESSAGE :: "Too many downloads at once"
ATTACHMENT_NOT_FOUND_MESSAGE :: "Attachment not found"
ATTACHMENT_ALREADY_ACTIVE_MESSAGE :: "Attachment transfer already in progress"
ATTACHMENT_INCOMPLETE_MESSAGE :: "Upload is incomplete"
ATTACHMENT_MISMATCH_MESSAGE :: "Upload did not match"
ATTACHMENT_FLOW_MESSAGE :: "Attachment chunk out of order"
ATTACHMENT_STORAGE_ERROR_MESSAGE :: "Server storage error"
ATTACHMENT_UNAVAILABLE_MESSAGE :: "Attachments are unavailable"

// Where a blob is in its life (attachments.state). Stored as a number; never renumber.
AttachmentState :: enum u8 {
	Uploading = 0,
	Ready     = 1, // stored and hashed, not yet bound to a message
	Bound     = 2, // bound to exactly one message (F2)
	Removed   = 3, // the file is gone; a tombstone (cancelled, mismatched, or a removal kind)
}

// Why a Removed blob's file is gone (protocol 42, #153, #167; attachments.removal_kind). Set by
// the statement that removes the blob and never changed after it. It travels wherever a client
// learns of a removal: ServerAttachmentRemoved, AttachmentRef.removalKind next to removed, and
// ServerAttachmentRefused, so a file card reads the same live, after a history fetch and when a
// download is refused (attachmentRemovedMessage). It is the server's word, like removed, and no
// signature or seal covers it. Wire and database values; never renumber. A value this build does
// not know (a newer server's) decodes and reads as Unknown does.
AttachmentRemovalKind :: enum u8 {
	// Nobody recorded why: tombstones from before protocol 42 whose cause was not certain, and
	// uploads that were cancelled or did not match (no reader ever sees those).
	Unknown        = 0,
	Admin          = 1, // an admin removed the file (ClientAdminRemoveAttachment)
	Operator       = 2, // deploy/sql/remove-attachment.sql
	Missing        = 3, // the server found the file gone from its storage (#132)
	MessageDeleted = 4, // the message with the file was deleted (#76, D8)
}

// Exactly one of roomId and recipientUserId is positive. size is the exact number of bytes
// the client will upload (ciphertext in encrypted conversations). requestId is the client's,
// echoed in the ready or refused answer.
ClientAttachmentUploadBeginPayload :: struct {
	requestId:       u32,
	roomId:          int,
	recipientUserId: int,
	size:            u64,
	encrypted:       bool,
}

// The answer to a begin (requestId set) or a resume (requestId 0): send chunks in order from
// received, at most windowChunks unacknowledged chunks of at most chunkBytes each.
ServerAttachmentUploadReadyPayload :: struct {
	requestId:    u32,
	blobId:       AttachmentBlobID,
	received:     u64,
	chunkBytes:   int,
	windowChunks: int,
}

ClientAttachmentUploadResumePayload :: struct {
	blobId: AttachmentBlobID,
}

// Sent once every chunk is acknowledged. The server compares the hash of what it stored.
ClientAttachmentUploadFinishPayload :: struct {
	blobId: AttachmentBlobID,
	sha256: AttachmentSHA256,
}

ServerAttachmentUploadDonePayload :: struct {
	blobId: AttachmentBlobID,
	size:   u64,
	sha256: AttachmentSHA256,
}

// Download a blob from offset (a resumed download starts where the last one stopped).
ClientAttachmentDownloadPayload :: struct {
	blobId: AttachmentBlobID,
	offset: u64,
}

// DownloadChunk packets from offset to size follow on channel 5; acknowledge each one.
ServerAttachmentDownloadBeginPayload :: struct {
	blobId: AttachmentBlobID,
	size:   u64,
	offset: u64,
}

// Stops this session's upload of the blob (which then cannot be resumed) or its download.
ClientAttachmentCancelPayload :: struct {
	blobId: AttachmentBlobID,
}

// message is owned once decoded. Protocol 42: removed says the download was refused or cut short
// because the blob is a Removed tombstone, and removalKind why; the client then shows
// attachmentRemovedMessage(removalKind), the sentence the file's card shows.
ServerAttachmentRefusedPayload :: struct {
	requestId:   u32,
	blobId:      AttachmentBlobID,
	message:     string,
	removed:     bool,
	removalKind: AttachmentRemovalKind,
}

ServerAttachmentRefusedPayload_deinit :: proc(payload: ^ServerAttachmentRefusedPayload) {
	delete(payload.message)
	payload.message = ""
}

// ── Database IPC ──────────────────────────────────────────────────

DatabaseAttachmentAction :: enum u8 {
	// The begin statement (D11, D21): membership and Send (room) or the direct message
	// recipient and visibility checks, quota, hourly rate, capacity and size, and the insert.
	Begin,
	// The owner's Uploading blob: its declared size and the bytes recorded so far.
	Resume,
	// Records an upload's progress (received, last_chunk_at).
	Progress,
	// Marks an Uploading blob Ready with its hash.
	Finish,
	// Makes the owner's Uploading blob a Removed tombstone (a cancel or a hash mismatch).
	Abandon,
	// Deletes a blob that was never written to (the storage worker refused it at begin).
	DeleteNew,
	// May the requester download the blob? D10 (protocol 27): whoever may read its message's
	// history, or its owner before it is bound; a Removed blob only while it is held for a
	// report (#316) and only for those who handle that report.
	DownloadCheck,
	// Deletes the rows the sweeper may delete (stale uploads, unbound blobs past the pending
	// window, unbound tombstones, bound blobs whose message is gone; never a row younger than an
	// hour) and returns their blob IDs and states, so the storage worker deletes their files.
	Sweep,
	// The state of each blob ID in blobIds that has a row (one batch of the startup orphan scan),
	// and whether the table has no row at all (tableEmpty, #131).
	Known,
	// Protocol 28 (F3, D22): an admin (userId, checked in the statement) makes a Ready or Bound
	// blob a Removed tombstone, keeping every signed field and the message link; the result
	// names the owner, the conversation and every account that may read the message.
	Remove,
	// Protocol 28: storage use (admins only, checked in the statement): the stored bytes and the
	// top ATTACHMENT_USAGE_ACCOUNTS_MAX accounts by bytes, tombstones excluded, but the files held
	// for a report (#316) are in the stored bytes.
	Usage,
	// Protocol 28: a page of the bound tombstones whose file is not known to be gone (limit,
	// before the row ID beforeId, 0 for the newest), for the hourly pass to delete. A removal made
	// in SQL (deploy/sql/remove-attachment.sql) cannot delete the file itself. It also ends the
	// holds for a report (#316) that nothing holds any more.
	TombstoneFiles,
	// Protocol 29 (#138): a page of the removal log (attachment_removals; admins only, checked
	// in the statement), newest first, before the row ID beforeId (0 for the newest), at most
	// limit rows.
	Removals,
	// #132 follow-up: the server found a Ready or Bound blob's file missing from storage and
	// makes it a Removed tombstone like Remove (no admin: removed_by_user_id NULL, userId 0),
	// with the reason in the removal log. A blob no longer Ready or Bound is NotFound.
	MarkMissing,
	// #134: the storage worker found the files of the tombstones blobIds gone, or deleted them:
	// the next pass leaves them out.
	FilesDeleted,
	// #148: deletes up to limit rows of the removal log that are older than keepDays.
	PruneRemovals,
}

DatabaseAttachmentRequest :: struct {
	action:          DatabaseAttachmentAction,
	userId:          int, // the owner, or the requester of a download
	blobId:          AttachmentBlobID,
	// Begin.
	roomId:          int,
	recipientUserId: int,
	encrypted:       bool,
	// Begin: the declared size. Progress: received. Finish: the stored size.
	size:            u64,
	sha256:          AttachmentSHA256,
	// Begin's limits, from the server configuration (0 = none, but maxBytes).
	maxBytes:        i64,
	quotaBytes:      i64,
	bytesPerHour:    i64,
	capacityBytes:   i64,
	// Sweep: the pending window, the most rows per pass, and blobs with a live transfer.
	pendingHours:    int,
	limit:           int,
	// PruneRemovals: how old a removal log row gets. 0 keeps every row.
	keepDays:        int,
	// Sweep: blobs never to sweep (live transfers). Known: the blobs to look up. FilesDeleted:
	// the blobs whose files are gone. Owned.
	blobIds:         [dynamic]AttachmentBlobID,
	// Remove (protocol 29): the admin's reason, stored in the removal log ("" for none).
	// MarkMissing: the server's reason (ATTACHMENT_MISSING_REMOVAL_REASON). Owned.
	reason:          string,
	// Removals (protocol 29): the page's cursor, a removal log row ID (0 for the newest).
	// TombstoneFiles: the same with an attachments row ID.
	beforeId:        int,
}

DatabaseAttachmentOutcome :: enum u8 {
	Applied, // the action happened (begin: the blob was created)
	NotFound, // no such blob for this user in the state the action needs
	NotMember,
	SendDenied,
	ChatDisabled, // a voice-only room takes no messages, so no attachments either
	EncryptionMismatch,
	UnknownRecipient, // a direct message recipient that does not exist, or the requester
	Restricted, // a direct message recipient the requester may not meet (D17)
	TooLarge,
	QuotaExceeded,
	RateExceeded,
	CapacityExceeded,
	// Protocol 27 (D20): the requester may send in the room but lacks AttachFiles.
	AttachDenied,
	// Protocol 28: the requester of Remove or Usage is not an admin.
	NotAdmin,
	// Protocol 28: DownloadCheck of a Removed blob, by an account that may read its message (it
	// learns nothing its history does not show). DatabaseAttachmentResult.removalKind says why.
	Removed,
}

DatabaseAttachmentBlob :: struct {
	blobId:      AttachmentBlobID,
	state:       AttachmentState,
	// TombstoneFiles (protocol 42) and a closed report's files (#316): why the blob was removed.
	removalKind: AttachmentRemovalKind,
	// Known (#316): a Removed blob whose file stays for an open message report.
	held:        bool,
}

DatabaseAttachmentResult :: struct {
	action:   DatabaseAttachmentAction,
	outcome:  DatabaseAttachmentOutcome,
	size:     u64,
	received: u64,
	sha256:   AttachmentSHA256,
	// Sweep: the deleted rows. Known: the rows found. TombstoneFiles: the tombstones. Owned.
	blobs:    [dynamic]DatabaseAttachmentBlob,
	// Remove (protocol 28): the blob's owner, its conversation as ServerAttachmentRemoved names
	// it, the message it was bound to (0 for none), and the accounts that may read it (owned).
	removal:  DatabaseAttachmentRemoval,
	// Usage (protocol 28): every stored byte (tombstones excluded) and the top accounts (owned).
	usedBytes: u64,
	accounts: [dynamic]AttachmentAccountUsage,
	// Known (#131): the attachments table has no row at all, so the startup scan keeps every
	// file (a database restored after its blob directory, or a fresh one beside an old volume).
	tableEmpty: bool,
	// Removals (protocol 29): the page, newest first, and whether older rows follow (owned).
	removals: [dynamic]AttachmentRemovalEntry,
	hasMore:  bool,
	// TombstoneFiles: beforeId of the next page, 0 after the last one.
	nextBeforeId: int,
	// PruneRemovals: the rows deleted.
	deleted:  int,
	// DownloadCheck answered Removed (protocol 42): why the blob was removed.
	removalKind: AttachmentRemovalKind,
}

DatabaseAttachmentRemoval :: struct {
	ownerUserId:     int,
	roomId:          int,
	senderId:        int,
	recipientId:     int,
	chatMessageId:   int,
	directMessageId: int,
	readerUserIds:   [dynamic]int,
	kind:            AttachmentRemovalKind, // what the statement stored (protocol 42)
	kept:            bool, // The file stays on the disk for an open report (#316)
}

// ── Attachments on messages (protocol 27, attachments plan F2: D14-D16, D18) ──────────────

// Most attachments one message carries (D16), a wire constant.
ATTACHMENTS_PER_MESSAGE_MAX :: 4
// A file name: 1..ATTACHMENT_NAME_MAX_BYTES bytes of UTF-8 with no control characters and no
// path separators (attachmentNameIsValid). A media type: 1..ATTACHMENT_MEDIA_TYPE_MAX_BYTES
// bytes of ASCII "type/subtype" (attachmentMediaTypeIsValid), declared by the sender and never
// trusted for anything but the label on a file card.
ATTACHMENT_NAME_MAX_BYTES :: 255
ATTACHMENT_MEDIA_TYPE_MAX_BYTES :: 100
// The media type a client sends when it knows nothing better.
ATTACHMENT_DEFAULT_MEDIA_TYPE :: "application/octet-stream"

// One file on a message. A plaintext message (an unencrypted room, or the direct message
// fallback) fills every field but removed and signs them (signPlaintextRoomMessage and
// signPlaintextDirectMessage, v2 labels): size and sha256 are the stored bytes', which are the
// file's. A sealed message (an encrypted room or direct message) fills only blobId and size, the
// stored ciphertext's; the file key, the hash, the name and the media type travel inside the
// seal (SealedAttachment, e2ee.odin). removed is the server's (attachments.state Removed, F3)
// and is never signed; a removed attachment cannot be downloaded. removalKind (protocol 42) is
// why, the server's and unsigned as well, and means something only with removed, or in a message
// report, where a kind without removed says that only those who handle it have the file still
// (#316). width and height (protocol 52, #142) are a picture's size as shown, stated by the sender
// and signed (v3 labels); both 0 when it is not known or the file is no picture. A sealed message
// has them inside the seal, and 0 here. They are a claim: use them to lay out a row, never to
// decode. name and mediaType are owned once decoded (AttachmentRef_deinit).
AttachmentRef :: struct {
	blobId:      AttachmentBlobID,
	size:        u64,
	sha256:      AttachmentSHA256,
	name:        string,
	mediaType:   string,
	removed:     bool,
	removalKind: AttachmentRemovalKind,
	width:       u16,
	height:      u16,
}

AttachmentRef_deinit :: proc(ref: ^AttachmentRef) {
	wipeAndDeleteString(&ref.name)
	delete(ref.mediaType)
	ref.mediaType = ""
}

// Frees every reference's strings and the array itself.
AttachmentRefs_deinit :: proc(refs: ^[dynamic]AttachmentRef) {
	for &ref in refs {
		AttachmentRef_deinit(&ref)
	}
	delete(refs^)
	refs^ = nil
}

// A deep copy of refs with allocator (nil for none).
AttachmentRefs_clone :: proc(
	refs: []AttachmentRef,
	allocator := context.allocator,
) -> [dynamic]AttachmentRef {
	if len(refs) == 0 {
		return nil
	}
	cloned := make([dynamic]AttachmentRef, 0, len(refs), allocator)
	for ref in refs {
		copied := ref
		copied.name = strings.clone(ref.name, allocator)
		copied.mediaType = strings.clone(ref.mediaType, allocator)
		append(&cloned, copied)
	}
	return cloned
}

// What ServerAuthSuccess announces (D18): whether uploads are on, the largest stored blob, the
// account quota (0 = none) and how much of it the account uses now. A client refuses a file
// that is too large or over quota before it uploads; the server enforces every limit anyway.
AttachmentLimits :: struct {
	enabled:    bool,
	maxBytes:   u64,
	quotaBytes: u64,
	usedBytes:  u64,
}

// Refusals of a message with attachments (protocol 27), as ServerProtocolError messages.
// Clients may match them; never reword one.
ATTACHMENT_REFS_INVALID_MESSAGE :: "Invalid message attachments"
ATTACHMENT_BIND_REFUSED_MESSAGE :: "An attachment cannot be sent with this message"
ATTACHMENT_SEND_NOT_PERMITTED_MESSAGE :: "You cannot attach files in this room"

// A file name a message may carry (D16): 1..ATTACHMENT_NAME_MAX_BYTES bytes of valid UTF-8,
// no control character (C0, DEL or C1), no '/' or '\\', and not "." or "..". A client still
// sanitizes the name it suggests when saving (D19).
attachmentNameIsValid :: proc(name: string) -> bool {
	if len(name) == 0 || len(name) > ATTACHMENT_NAME_MAX_BYTES || !utf8.valid_string(name) {
		return false
	}
	if name == "." || name == ".." {
		return false
	}
	for r in name {
		if r < 0x20 || (r >= 0x7F && r <= 0x9F) || r == '/' || r == '\\' {
			return false
		}
	}
	return true
}

// A media type a message may carry (D16): 1..ATTACHMENT_MEDIA_TYPE_MAX_BYTES bytes of
// "type/subtype", each side a non-empty run of letters, digits and !#$&^_.+-, with no
// parameters.
attachmentMediaTypeIsValid :: proc(mediaType: string) -> bool {
	if len(mediaType) == 0 || len(mediaType) > ATTACHMENT_MEDIA_TYPE_MAX_BYTES {
		return false
	}
	slash := strings.index_byte(mediaType, '/')
	if slash <= 0 || slash == len(mediaType) - 1 {
		return false
	}
	for index in 0 ..< len(mediaType) {
		c := mediaType[index]
		if index == slash {
			continue
		}
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9':
		case '!', '#', '$', '&', '^', '_', '.', '+', '-':
		case:
			return false
		}
	}
	return true
}

// The longest side of a picture a message can state (protocol 52, #142).
ATTACHMENT_PICTURE_SIDE_MAX :: 65_535

// A picture's stated size: both sides, or 0 and 0 for a file without one.
attachmentPictureSizeIsValid :: proc(#any_int width, height: u64) -> bool {
	if width == 0 && height == 0 {
		return true
	}
	return(
		width >= 1 &&
		width <= ATTACHMENT_PICTURE_SIDE_MAX &&
		height >= 1 &&
		height <= ATTACHMENT_PICTURE_SIDE_MAX \
	)
}

// The shape every message's attachment list must have, checked by the router before the
// database and by clients before they show a message: at most ATTACHMENTS_PER_MESSAGE_MAX, each
// with a set blob ID (no two alike) and a positive size, and removed false with no removalKind
// (only the server sets them, on what it sends). A plaintext message's (sealed false) references
// carry a set hash, a valid name, a valid media type and a valid picture size; a sealed message's
// carry none of the four, which travel inside the seal. fromServer allows removed and any
// removalKind.
attachmentRefsAreValid :: proc(refs: []AttachmentRef, sealed: bool, fromServer := false) -> bool {
	if len(refs) > ATTACHMENTS_PER_MESSAGE_MAX {
		return false
	}
	for ref, index in refs {
		if !attachmentBlobIDIsSet(ref.blobId) || ref.size == 0 {
			return false
		}
		if !fromServer && (ref.removed || ref.removalKind != .Unknown) {
			return false
		}
		for earlier in refs[:index] {
			if earlier.blobId == ref.blobId {
				return false
			}
		}
		if sealed {
			if ref.sha256 != {} ||
			   len(ref.name) != 0 ||
			   len(ref.mediaType) != 0 ||
			   ref.width != 0 ||
			   ref.height != 0 {
				return false
			}
		} else if ref.sha256 == {} ||
		   !attachmentNameIsValid(ref.name) ||
		   !attachmentMediaTypeIsValid(ref.mediaType) ||
		   !attachmentPictureSizeIsValid(ref.width, ref.height) {
			return false
		}
	}
	return true
}

// Whether a message's text is acceptable with this many attachments (D15): 1..
// CHAT_MESSAGE_MAX_BYTES bytes, or empty when the message has 1..ATTACHMENTS_PER_MESSAGE_MAX
// attachments.
messageContentLengthIsValid :: proc(contentLength: int, attachmentCount: int) -> bool {
	if contentLength > CHAT_MESSAGE_MAX_BYTES ||
	   attachmentCount < 0 ||
	   attachmentCount > ATTACHMENTS_PER_MESSAGE_MAX {
		return false
	}
	return contentLength > 0 || attachmentCount > 0
}

// ── Moderation (protocol 28, attachments plan F3, D22) ───────────────────────────────────

// Admins only, with no assignable permission: the server checks the admin role in the statement
// that reads or changes, and refuses anyone else with a ServerProtocolError.

// Most accounts ServerAdminAttachmentUsage lists, by stored bytes.
ATTACHMENT_USAGE_ACCOUNTS_MAX :: 100
// A removal's optional reason: at most this many bytes of UTF-8 with no control characters.
// The server logs it with the blob, the admin and the owner, and (protocol 29) keeps it in the
// removal log, which admins list (ServerAdminAttachmentRemovals); no one else ever sees it.
ATTACHMENT_REMOVE_REASON_MAX_BYTES :: 500
// Most removal log entries one ServerAdminAttachmentRemovals page carries (protocol 29).
ATTACHMENT_REMOVALS_PAGE_MAX :: 50

// What a removed file's card says, and the refusal of its download (ServerAttachmentRefused), by
// AttachmentRemovalKind (protocol 42; attachmentRemovedMessage picks). Clients may match them;
// never reword one.
ATTACHMENT_REMOVED_MESSAGE :: "Attachment removed by an admin"
ATTACHMENT_REMOVED_MISSING_MESSAGE :: "This file is no longer on the server"
ATTACHMENT_REMOVED_MESSAGE_DELETED_MESSAGE :: "The message with this file was deleted"
// The neutral text: an operator's removal, or a cause nobody recorded or this build does not
// know.
ATTACHMENT_REMOVED_OTHER_MESSAGE :: "Attachment removed"
ATTACHMENT_REMOVE_REASON_INVALID_MESSAGE ::
	"The reason must be at most 500 bytes, without control characters"

// The sentence for a removed file. A kind this build does not know, from a newer server, reads
// as Unknown does; the default case is what catches it, so keep one.
attachmentRemovedMessage :: proc(kind: AttachmentRemovalKind) -> string {
	switch kind {
	case .Admin:
		return ATTACHMENT_REMOVED_MESSAGE
	case .Missing:
		return ATTACHMENT_REMOVED_MISSING_MESSAGE
	case .MessageDeleted:
		return ATTACHMENT_REMOVED_MESSAGE_DELETED_MESSAGE
	case .Operator, .Unknown:
		return ATTACHMENT_REMOVED_OTHER_MESSAGE
	case:
		return ATTACHMENT_REMOVED_OTHER_MESSAGE
	}
}

// ClientAdminAttachmentUsage: asks for ServerAdminAttachmentUsage.
ClientAdminAttachmentUsagePayload :: struct {}

// One account's stored attachments: bytes and blobs that are not Removed (uploads in progress
// count, since their declared size is reserved).
AttachmentAccountUsage :: struct {
	userId: int,
	bytes:  u64,
	count:  int,
}

// ServerAdminAttachmentUsage: usedBytes is every stored byte that is not a tombstone,
// capacityBytes HAYCHAT_ATTACHMENT_CAPACITY_BYTES (0 = no cap), freeBytes the free space on the
// blob directory's volume (freeBytesKnown false when the server could not read it), and
// accounts the top ATTACHMENT_USAGE_ACCOUNTS_MAX by bytes, largest first (owned once decoded).
ServerAdminAttachmentUsagePayload :: struct {
	usedBytes:      u64,
	capacityBytes:  u64,
	freeBytes:      u64,
	freeBytesKnown: bool,
	accounts:       [dynamic]AttachmentAccountUsage,
}

ServerAdminAttachmentUsagePayload_deinit :: proc(payload: ^ServerAdminAttachmentUsagePayload) {
	delete(payload.accounts)
	payload.accounts = nil
}

// ClientAdminRemoveAttachment: makes a Ready or Bound blob a Removed tombstone and deletes its
// file. The message stays, with every signed field, and lists the file as removed. Answered by
// ServerAdminActionResult{RemoveAttachment, userId = the owner, blobId}, or a
// ServerProtocolError ("Admin permission required", ATTACHMENT_NOT_FOUND_MESSAGE for an
// unknown, Uploading or already Removed blob). reason is optional (attachmentRemoveReasonIsValid)
// and owned once decoded.
ClientAdminRemoveAttachmentPayload :: struct {
	blobId: AttachmentBlobID,
	reason: string,
}

ClientAdminRemoveAttachmentPayload_deinit :: proc(payload: ^ClientAdminRemoveAttachmentPayload) {
	delete(payload.reason)
	payload.reason = ""
}

// ServerAttachmentRemoved: blobId is a Removed tombstone now, and kind (protocol 42) says why:
// an admin removed it, its message was deleted, or the server found its file missing. It goes to
// every session of each account that may read the message: a room message's members who may read
// its history (From join members who joined after it get nothing), both sides of a direct
// message, and the owner of an unbound Ready blob. roomId names a room message's room; senderId
// and recipientId a direct message's two sides (senderId is the owner for a room message, and
// recipientId 0). An unbound blob names the conversation it was uploaded to. Protocol 29 (#138):
// chatMessageId or directMessageId is the message the file was on, so a client finds it without
// scanning its caches; both are 0 for a blob no message holds.
ServerAttachmentRemovedPayload :: struct {
	blobId:          AttachmentBlobID,
	roomId:          int,
	senderId:        int,
	recipientId:     int,
	chatMessageId:   int,
	directMessageId: int,
	kind:            AttachmentRemovalKind,
}

// ── Removal log (protocol 29, #138) ───────────────────────────────────────────────────────

// ClientAdminListAttachmentRemovals: a page of the removal log (admins only), newest first.
// beforeId is the cursor, as for history: 0 for the newest page, otherwise the oldest entry ID
// the client holds. Answered by ServerAdminAttachmentRemovals, or a ServerProtocolError
// ("Admin permission required", "Invalid admin request" for a negative cursor).
ClientAdminListAttachmentRemovalsPayload :: struct {
	beforeId: int,
}

// One removal: id the log row (the page cursor), the blob and its owner, removedByUserId the
// admin (0 for a removal made in SQL with deploy/sql/remove-attachment.sql, or an admin account
// since deleted), removedAt the time as PostgreSQL timestamptz text, reason the admin's ("" for
// none). roomId is the room the file was for (0 for a direct message or a room since deleted),
// direct whether it was for a direct conversation, chatMessageId or directMessageId the message
// it was on (0 for none: never sent, or the message is gone). name is a plaintext file's name;
// an encrypted file's name is inside its message's seal, which the server cannot open, so it is
// "" with encrypted set. A plaintext file never sent has no name either. Strings are owned once
// decoded (AttachmentRemovalEntry_deinit).
AttachmentRemovalEntry :: struct {
	id:              int,
	blobId:          AttachmentBlobID,
	ownerUserId:     int,
	removedByUserId: int,
	removedAt:       string,
	reason:          string,
	roomId:          int,
	direct:          bool,
	encrypted:       bool,
	chatMessageId:   int,
	directMessageId: int,
	name:            string,
}

AttachmentRemovalEntry_deinit :: proc(entry: ^AttachmentRemovalEntry) {
	delete(entry.removedAt)
	delete(entry.reason)
	delete(entry.name)
	entry.removedAt = ""
	entry.reason = ""
	entry.name = ""
}

AttachmentRemovalEntries_deinit :: proc(entries: ^[dynamic]AttachmentRemovalEntry) {
	for &entry in entries {
		AttachmentRemovalEntry_deinit(&entry)
	}
	delete(entries^)
	entries^ = nil
}

// ServerAdminAttachmentRemovals: the page asked for (beforeId echoed, so a client tells a first
// page from a continuation), at most ATTACHMENT_REMOVALS_PAGE_MAX entries newest first, and
// whether older entries follow. Owned once decoded.
ServerAdminAttachmentRemovalsPayload :: struct {
	beforeId: int,
	entries:  [dynamic]AttachmentRemovalEntry,
	hasMore:  bool,
}

ServerAdminAttachmentRemovalsPayload_deinit :: proc(
	payload: ^ServerAdminAttachmentRemovalsPayload,
) {
	AttachmentRemovalEntries_deinit(&payload.entries)
}

// Whether a decoded removal log entry is well formed: positive IDs, a set blob, a valid reason
// and, when present, a valid file name.
attachmentRemovalEntryIsValid :: proc(entry: AttachmentRemovalEntry) -> bool {
	return(
		entry.id > 0 &&
		attachmentBlobIDIsSet(entry.blobId) &&
		entry.ownerUserId > 0 &&
		entry.removedByUserId >= 0 &&
		entry.roomId >= 0 &&
		entry.chatMessageId >= 0 &&
		entry.directMessageId >= 0 &&
		(entry.chatMessageId == 0 || entry.directMessageId == 0) &&
		len(entry.removedAt) <= 64 &&
		attachmentRemoveReasonIsValid(entry.reason) &&
		(len(entry.name) == 0 || attachmentNameIsValid(entry.name))
	)
}

// A removal reason: 0..ATTACHMENT_REMOVE_REASON_MAX_BYTES bytes of valid UTF-8 with no control
// character (C0, DEL or C1), so it fits one log line.
attachmentRemoveReasonIsValid :: proc(reason: string) -> bool {
	if len(reason) > ATTACHMENT_REMOVE_REASON_MAX_BYTES || !utf8.valid_string(reason) {
		return false
	}
	for r in reason {
		if r < 0x20 || (r >= 0x7F && r <= 0x9F) {
			return false
		}
	}
	return true
}
