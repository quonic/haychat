package client

// Attachment transfers (protocol 26, docs/plan/2026-11-19-file-attachments.md F1): a transfer
// worker thread reads and writes the files, keeps each transfer's running SHA-256 and its D8
// window, and seals channel 5 packets through the server's transport. The network worker only
// moves packets: it opens a channel 5 packet and the attachment control answers and hands them
// here (ClientTransferWorker_deliver). Results come back as ClientTransferEvents, which the
// harness prints as attachment_progress, attachment_done and attachment_error.
//
// Threads and locks:
//   - The UI thread (or the harness) queues commands (ClientTransferWorker_upload, _resume,
//     _download, _cancel) and pops events, under the transfer worker's mutex.
//   - The network worker delivers answers and chunks with its own lock held, then takes the
//     transfer worker's mutex: lock order network worker mutex, then transfer worker mutex.
//   - The transfer thread owns every ClientTransfer and never holds its own mutex while it
//     takes the network worker's lock to send (control messages, or a chunk sealed with
//     transport.transport.fileSend, which only it uses).
//
// Protocol 27 (F2): an upload to an encrypted conversation is sealed here in the read path
// (common/attachment_e2ee.odin, AttachmentSealer): a random file key per file, every chunk
// sealed exactly once, and every sealed wire chunk kept in memory until the server acknowledged
// it, so a resume after a reconnect resends the same bytes and nothing is sealed twice (D12).
// An encrypted upload therefore cannot be resumed after a restart of the client. A download
// for a message (ClientTransferWorker_downloadVerified) checks the stored size and the whole
// blob's SHA-256 against the signed or sealed message and, for an encrypted file, opens it
// chunk by chunk (AttachmentOpener), writing only authenticated file bytes and checking that the
// padding is zero. A download is written to OUT.part next to OUT and renamed when every byte
// arrived and checked (D19); a failed check deletes the part file and reports
// common.ATTACHMENT_CHANGED_MESSAGE. On Windows it is marked before that as a file from the
// internet (saved_file_mark.odin).
//
// Pictures (#142, pictures.odin): ClientTransferWorker_downloadToMemory makes the same checks and
// hands the file's bytes over with the Done event. It stands back for the downloads the user asked
// for, called saves here: one that finds no slot ends a picture's download (GAVE_WAY_MESSAGE), and
// one of a file that is already on its way into memory waits for it and writes the same bytes.
//
// Photos without their details (#287): an upload asked to remove them has client/picture plan which
// ranges of the file to send (clientTransferPlanPhoto), and every read goes through that plan
// (clientTransferReadFile). Sizes, hashes and offsets are those of the cleaned file, which exists
// nowhere: not in memory as a whole, and never on disk. A plan fits only the file it was made
// from, so nothing that was read goes out, and nothing is resumed, once the file has changed.

import "../common"
import "core:crypto"
import "core:crypto/sha2"
import "core:encoding/cbor"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"
import "picture"

// Why an upload failed (#287). The chip offers to attach the photo as it is after the first one,
// and a new upload after the second.
PHOTO_DETAILS_UNREADABLE_MESSAGE :: "the photo's details could not be removed"
PHOTO_CHANGED_MESSAGE :: "the photo changed during the upload"

// At most one attachment_progress event per transfer this often (plus one at Ready).
CLIENT_TRANSFER_PROGRESS_INTERVAL :: 500 * time.Millisecond

// Why a picture's download ended for a save.
GAVE_WAY_MESSAGE :: "gave way to a file being saved"
@(private = "file")
PATH_TAKEN_MESSAGE :: "another download is already saving to this file"

ClientTransferDirection :: enum u8 {
	Upload,
	Download,
}

ClientTransferEventKind :: enum u8 {
	Progress,
	Done,
	Error,
}

// One transfer's progress or result. path and message are owned (free with
// ClientTransferEvent_deinit).
ClientTransferEvent :: struct {
	kind:      ClientTransferEventKind,
	direction: ClientTransferDirection,
	id:        int, // the local transfer ID the command returned
	serverID:  int,
	blobId:    common.AttachmentBlobID,
	hasBlobId: bool,
	bytes:     u64, // acknowledged (upload) or written (download) so far
	total:     u64,
	sha256:    common.AttachmentSHA256, // Done: the stored bytes' hash
	path:      string,
	message:   string, // Error: why
	elapsedMS: i64,
	// Protocol 27: whether the stored bytes are the encrypted format, the file's own size
	// (total is the stored size), and for an upload's Done the file key the sealed message
	// must carry (wiped by ClientTransferEvent_deinit).
	encrypted: bool,
	fileSize:  u64,
	key:       common.AttachmentFileKey,
	// An upload: what was left out of a photo. path has it still, and fileSize is without it.
	detailsRemoved: picture.Details,
	// An upload: a picture's size as shown, which its message states (protocol 52), or 0 and 0.
	width:     u16,
	height:    u16,
	// #142: of a download into memory, whose Done brings the file (owned, and wiped by
	// ClientTransferEvent_deinit unless it was taken).
	toMemory:  bool,
	data:      []u8,
	// Error, of a download: why the file was removed, when the server refused it for that.
	removed:   Maybe(common.AttachmentRemovalKind),
}

ClientTransferEvent_deinit :: proc(event: ^ClientTransferEvent) {
	delete(event.path)
	delete(event.message)
	common.wipeAndDeleteBytes(&event.data)
	crypto.zero_explicit(&event.key, size_of(event.key))
	event.path = ""
	event.message = ""
}

// What a download for a message must find (protocol 27): the stored size and hash the signed or
// sealed message names and, for an encrypted file, its key and size. set false is the raw
// download of F1 (only the owner's own unbound blob is downloadable without a message).
ClientTransferExpect :: struct {
	set:        bool,
	storedSize: u64,
	sha256:     common.AttachmentSHA256,
	encrypted:  bool,
	key:        common.AttachmentFileKey,
	fileSize:   u64,
}

@(private = "file")
ClientTransferCommandKind :: enum u8 {
	Upload,
	Resume,
	Download,
	Cancel,
	// Protocol 28: ends this server's downloads of a blob without telling the server, which
	// already ended them (an admin removed the file).
	Abandon,
	// #142: saves a file that is in memory already.
	Write,
}

@(private = "file")
ClientTransferCommand :: struct {
	kind:            ClientTransferCommandKind,
	id:              int,
	serverID:        int,
	roomID:          int,
	recipientUserID: int,
	path:            string, // owned
	blobId:          common.AttachmentBlobID,
	encrypted:       bool, // Upload: seal the file (protocol 27)
	removeDetails:   bool, // Upload: leave out a photo's details (#287)
	limits:          common.AttachmentLimits, // Upload: what to refuse here, unless disabled
	expect:          ClientTransferExpect, // Download: what to check (protocol 27)
	message:         string, // Abandon: why (static, not owned)
	transferID:      int, // Cancel (F4): the transfer to stop, by its local ID; 0 by blob ID
	toMemory:        bool, // Download: into memory and not to path (#142)
	data:            []u8, // Write: the file (owned)
}

ClientTransferInboundKind :: enum u8 {
	Ready,
	Done,
	DownloadBegin,
	Refused,
	UploadAck,
	DownloadChunk,
}

// What the network worker hands over: a decoded control answer or a channel 5 packet. message
// and data are owned.
ClientTransferInbound :: struct {
	kind:      ClientTransferInboundKind,
	serverID:  int,
	requestId: u32,
	blobId:    common.AttachmentBlobID,
	offset:    u64, // Ready: received; DownloadBegin: the start; chunks and acks: the offset
	size:      u64,
	sha256:    common.AttachmentSHA256,
	message:   string,
	data:      []u8,
	removed:   Maybe(common.AttachmentRemovalKind), // Refused: the file was removed, and why
}

@(private = "file")
ClientTransferInbound_deinit :: proc(inbound: ^ClientTransferInbound) {
	delete(inbound.message)
	delete(inbound.data)
	inbound^ = {}
}

@(private = "file")
ClientTransferState :: enum u8 {
	Beginning, // waiting for Ready or DownloadBegin
	Sending,
	Finishing, // every chunk acknowledged, ClientAttachmentUploadFinish sent
	Receiving,
	// A save of a file that another download is bringing into memory (#142): it gets the bytes
	// from there, or fails with it.
	Waiting,
	Finished, // done or failed; an upload with a blob ID stays for attach-resume
}

// A chunk in flight. An encrypted upload keeps its sealed bytes (owned) until the ack (D12).
@(private = "file")
ClientTransferChunk :: struct {
	offset: u64,
	length: u64,
	data:   []u8,
}

ClientTransfer :: struct {
	id:           int,
	direction:    ClientTransferDirection,
	serverID:     int,
	path:         string, // owned: the source (upload) or the destination (download)
	partPath:     string, // owned: OUT.part (download)
	// This download made the file at partPath and has not renamed it yet. Only then may it
	// delete it: otherwise the file is someone else's, or another download's.
	ownsPart:     bool,
	blobId:       common.AttachmentBlobID,
	hasBlobId:    bool,
	requestId:    u32,
	state:        ClientTransferState,
	failed:       bool,
	file:         ^os.File,
	size:         u64,
	nextSend:     u64, // upload: the next offset to read and send
	done:         u64, // upload: acknowledged; download: written
	unacked:      [dynamic]ClientTransferChunk,
	hash:         sha2.Context_256,
	// The transport's session generation when the transfer started talking to the server: a
	// later session has no transfer, so a change means the connection was lost.
	generation:   u64,
	started:      time.Tick,
	lastProgress: time.Tick,
	// Protocol 27, an encrypted upload: the sealer (key, layout, chunks sealed so far), the
	// file's size, and the sealed bytes not yet cut into wire chunks (pending, owned, of
	// pendingLength bytes).
	encrypted:     bool,
	sealer:        common.AttachmentSealer,
	fileSize:      u64,
	pending:       []u8,
	pendingLength: int,
	// Protocol 27, a download for a message: what to check, and for an encrypted file the
	// opener (borrowing openerBuffer, owned) and the file bytes written so far.
	expect:        ClientTransferExpect,
	opener:        common.AttachmentOpener,
	openerBuffer:  []u8,
	written:       u64,
	// A download the server was asked for in session generation and has not answered yet. It
	// stays set when the download ends here meanwhile: the answer still comes
	// (clientTransferUnansweredDownload).
	unanswered:    bool,
	// #142: a download into memory (owned, wiped with the transfer), and whether whoever asked for
	// it no longer wants it: it then goes on without events, for the saves that wait for it.
	toMemory:      bool,
	memory:        []u8,
	onlyForSaves:  bool,
	// Set with the refusal of a download: ClientTransferEvent.removed.
	removed:       Maybe(common.AttachmentRemovalKind),
	// F4: an upload cancelled before the server named its blob. Its Ready, if one still
	// comes, is answered with a cancel, so the server does not keep the upload open.
	cancelled:     bool,
	// #287, an upload of a photo without its details: which parts of the file to send, and the
	// file's size and last change when that was decided.
	planned:        bool,
	plan:           picture.CleanPlan,
	photoSize:      u64,
	photoModified:  time.Time,
	detailsRemoved: picture.Details,
	width:          u16, // an upload of a picture: its size as shown
	height:         u16,
}

@(private = "file")
ClientTransferSave :: struct {
	serverID: int,
	id:       int,
}

ClientTransferWorker :: struct {
	mutex:         sync.Mutex,
	cond:          sync.Cond,
	commands:      [dynamic]ClientTransferCommand,
	inbound:       [dynamic]ClientTransferInbound,
	events:        [dynamic]ClientTransferEvent,
	// The downloads to a file that have not ended (ClientTransferWorker_isSaving).
	saves:         [dynamic]ClientTransferSave,
	thread:        ^thread.Thread,
	stopping:      bool,
	// A server's session ended or began since the thread last looked.
	sessionChange: bool,
	nextID:        int,
	// Borrowed: the network worker and its transports (fixed while both workers run).
	network:       ^ClientNetworkWorker,
	transports:    []ClientServerTransport,
	// Owned by the transfer thread.
	transfers:     [dynamic]^ClientTransfer,
	nextRequestID: u32,
	plaintext:     []u8,
	sealed:        []u8,
	chunk:         []u8,
	// Protocol 27: the sealer's scratch plaintext and output, and the opener's output.
	sealScratch:   []u8,
	sealOutput:    []u8,
	openOutput:    []u8,
	// savedFileMark, or a test's. Fixed while the worker runs.
	markSaved:     SavedFileMarkProc,
}

// Starts the transfer worker for the network worker's transports and binds it to each of them.
ClientTransferWorker_start :: proc(
	network: ^ClientNetworkWorker,
	transports: []ClientServerTransport,
) -> ^ClientTransferWorker {
	worker := new(ClientTransferWorker)
	worker.network = network
	worker.transports = transports
	worker.nextID = 1
	worker.nextRequestID = 1
	worker.markSaved = savedFileMark
	worker.commands = make([dynamic]ClientTransferCommand)
	worker.inbound = make([dynamic]ClientTransferInbound)
	worker.events = make([dynamic]ClientTransferEvent)
	worker.transfers = make([dynamic]^ClientTransfer)
	worker.plaintext = make([]u8, common.ATTACHMENT_PACKET_MAX_SIZE)
	worker.sealed = make([]u8, common.ATTACHMENT_SEALED_PACKET_MAX_SIZE)
	worker.chunk = make([]u8, common.ATTACHMENT_CHUNK_BYTES)
	worker.sealScratch = make([]u8, common.ATTACHMENT_E2EE_CHUNK_BYTES)
	worker.sealOutput = make([]u8, common.ATTACHMENT_E2EE_SEAL_OUTPUT_MAX)
	worker.openOutput = make([]u8, common.ATTACHMENT_E2EE_CHUNK_BYTES)
	ClientNetworkWorker_lock(network)
	for index in 0 ..< len(transports) {
		transports[index].transfers = worker
	}
	ClientNetworkWorker_unlock(network)
	worker.thread = thread.create_and_start_with_data(worker, clientTransferRun, context)
	return worker
}

// Unbinds the worker, stops its thread and frees it with every queued event and transfer. A
// download in progress leaves no part file behind, and an unfinished upload is cancelled on
// the server while its session is still there.
ClientTransferWorker_stop :: proc(worker: ^ClientTransferWorker) {
	if worker == nil {
		return
	}
	ClientNetworkWorker_lock(worker.network)
	for index in 0 ..< len(worker.transports) {
		if worker.transports[index].transfers == worker {
			worker.transports[index].transfers = nil
		}
	}
	ClientNetworkWorker_unlock(worker.network)
	sync.mutex_lock(&worker.mutex)
	worker.stopping = true
	sync.cond_broadcast(&worker.cond)
	sync.mutex_unlock(&worker.mutex)
	if worker.thread != nil {
		thread.join(worker.thread)
		thread.destroy(worker.thread)
	}
	for transfer in worker.transfers {
		// Only this worker could go on with an unfinished upload (D9), so the server need not
		// keep it (#140). A session that is gone cannot be told; the server's sweep is left.
		if transfer.direction == .Upload &&
		   transfer.hasBlobId &&
		   (transfer.failed || transfer.state != .Finished) {
			_, _ = clientTransferSendControl(
				worker,
				transfer.serverID,
				.ClientAttachmentCancel,
				common.ClientAttachmentCancelPayload{blobId = transfer.blobId},
			)
		}
		clientTransferClose(transfer, discardPart = true)
		clientTransferFree(transfer)
	}
	delete(worker.transfers)
	delete(worker.saves)
	for &command in worker.commands {
		clientTransferCommandDrop(&command)
	}
	clientTransferCommandsClear(&worker.commands)
	delete(worker.commands)
	for &inbound in worker.inbound {
		ClientTransferInbound_deinit(&inbound)
	}
	delete(worker.inbound)
	for &event in worker.events {
		ClientTransferEvent_deinit(&event)
	}
	delete(worker.events)
	delete(worker.plaintext)
	delete(worker.sealed)
	delete(worker.chunk)
	crypto.zero_explicit(raw_data(worker.sealScratch), len(worker.sealScratch))
	crypto.zero_explicit(raw_data(worker.openOutput), len(worker.openOutput))
	delete(worker.sealScratch)
	delete(worker.sealOutput)
	delete(worker.openOutput)
	free(worker)
}

@(private = "file")
clientTransferQueue :: proc(worker: ^ClientTransferWorker, command: ClientTransferCommand) -> int {
	sync.mutex_lock(&worker.mutex)
	defer sync.mutex_unlock(&worker.mutex)
	queued := command
	queued.id = worker.nextID
	worker.nextID += 1
	common.appendWiping(&worker.commands, queued)
	if queued.kind == .Download && !queued.toMemory {
		append(&worker.saves, ClientTransferSave{serverID = queued.serverID, id = queued.id})
	}
	sync.cond_broadcast(&worker.cond)
	return queued.id
}

// Uploads path to a room (roomID) or a direct conversation (recipientUserID), sealed with a
// fresh file key when encrypted (protocol 27). removeDetails leaves out what a photo says about
// where, when and with what it was taken; one whose details cannot be found fails with
// PHOTO_DETAILS_UNREADABLE_MESSAGE. limits, when enabled, refuse a file that is too large or over
// the quota, by the size it is sent with. Returns the local transfer ID that its events carry; the
// Done event of an encrypted upload carries the key and the file's size.
ClientTransferWorker_upload :: proc(
	worker: ^ClientTransferWorker,
	serverID, roomID, recipientUserID: int,
	path: string,
	encrypted := false,
	removeDetails := false,
	limits := common.AttachmentLimits{},
) -> int {
	return clientTransferQueue(
		worker,
		ClientTransferCommand {
			kind = .Upload,
			serverID = serverID,
			roomID = roomID,
			recipientUserID = recipientUserID,
			path = strings.clone(path),
			encrypted = encrypted,
			removeDetails = removeDetails,
			limits = limits,
		},
	)
}

// Continues an upload of this process at the offset the server acknowledged last (D9).
ClientTransferWorker_resume :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
) -> int {
	return clientTransferQueue(
		worker,
		ClientTransferCommand{kind = .Resume, serverID = serverID, blobId = blobId},
	)
}

// Downloads a blob into path (through path.part).
ClientTransferWorker_download :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
	path: string,
) -> int {
	return clientTransferQueue(
		worker,
		ClientTransferCommand {
			kind = .Download,
			serverID = serverID,
			blobId = blobId,
			path = strings.clone(path),
		},
	)
}

// Downloads a message's file into path (through path.part) and checks it against expect: the
// stored size, the whole blob's hash and, for an encrypted file, every chunk and the padding
// (protocol 27). A failed check deletes the part file and reports
// common.ATTACHMENT_CHANGED_MESSAGE.
ClientTransferWorker_downloadVerified :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
	path: string,
	expect: ClientTransferExpect,
) -> int {
	verified := expect
	verified.set = true
	return clientTransferQueue(
		worker,
		ClientTransferCommand {
			kind = .Download,
			serverID = serverID,
			blobId = blobId,
			path = strings.clone(path),
			expect = verified,
		},
	)
}

// Downloads a message's file into memory (#142), with the checks of downloadVerified. The Done
// event brings the bytes. At most picture.FILE_BYTES_MAX.
ClientTransferWorker_downloadToMemory :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
	expect: ClientTransferExpect,
) -> int {
	verified := expect
	verified.set = true
	return clientTransferQueue(
		worker,
		ClientTransferCommand {
			kind = .Download,
			serverID = serverID,
			blobId = blobId,
			expect = verified,
			toMemory = true,
		},
	)
}

// Saves a file that is in memory (borrowed, copied) to path like a download, without the server.
// expect is the message's word about it, for the Done event.
ClientTransferWorker_write :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
	path: string,
	expect: ClientTransferExpect,
	bytes: []u8,
) -> int {
	// The key stays behind: nothing is opened any more.
	known := expect
	known.set = true
	crypto.zero_explicit(&known.key, size_of(known.key))
	return clientTransferQueue(
		worker,
		ClientTransferCommand {
			kind = .Write,
			serverID = serverID,
			blobId = blobId,
			path = strings.clone(path),
			expect = known,
			data = slice.clone(bytes),
		},
	)
}

// Whether a file of this server is on its way to where the user saves it. Pictures wait then.
ClientTransferWorker_isSaving :: proc(worker: ^ClientTransferWorker, serverID: int) -> bool {
	sync.guard(&worker.mutex)
	for save in worker.saves {
		if save.serverID == serverID {
			return true
		}
	}
	return false
}

// Stops an upload (which then cannot be resumed) or a download of the blob. An upload that had
// failed already is given up without another event.
ClientTransferWorker_cancel :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
) -> int {
	return clientTransferQueue(
		worker,
		ClientTransferCommand{kind = .Cancel, serverID = serverID, blobId = blobId},
	)
}

// Stops the transfer with local ID transferID (an upload or a download), also an upload the
// server has not named a blob for yet (attachments plan F4: a chip removed while uploading).
// Its Error event says "cancelled".
ClientTransferWorker_cancelTransfer :: proc(
	worker: ^ClientTransferWorker,
	serverID, transferID: int,
) -> int {
	return clientTransferQueue(
		worker,
		ClientTransferCommand{kind = .Cancel, serverID = serverID, transferID = transferID},
	)
}

// Ends every active download of blobId on serverID with an Error event saying message (static),
// and deletes its part file, without telling the server (protocol 28: the server ended them
// when the file was removed). Returns the command's local ID.
ClientTransferWorker_abandonDownloads :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
	message: string,
) -> int {
	return clientTransferQueue(
		worker,
		ClientTransferCommand {
			kind = .Abandon,
			serverID = serverID,
			blobId = blobId,
			message = message,
		},
	)
}

// Moves the oldest event to the caller, who then owns it.
ClientTransferWorker_popEvent :: proc(
	worker: ^ClientTransferWorker,
) -> (
	event: ClientTransferEvent,
	ok: bool,
) {
	if worker == nil {
		return {}, false
	}
	sync.mutex_lock(&worker.mutex)
	defer sync.mutex_unlock(&worker.mutex)
	if len(worker.events) == 0 {
		return {}, false
	}
	event = worker.events[0]
	common.orderedRemoveWiping(&worker.events, 0)
	return event, true
}

// Called by the network worker with its lock held; takes ownership of inbound.
ClientTransferWorker_deliver :: proc(
	worker: ^ClientTransferWorker,
	inbound: ClientTransferInbound,
) {
	sync.mutex_lock(&worker.mutex)
	append(&worker.inbound, inbound)
	sync.cond_broadcast(&worker.cond)
	sync.mutex_unlock(&worker.mutex)
}

// Called with the network worker's lock held when a session ended or began: the thread then looks
// at its transfers' sessions.
ClientTransferWorker_sessionChanged :: proc(worker: ^ClientTransferWorker) {
	sync.mutex_lock(&worker.mutex)
	worker.sessionChange = true
	sync.cond_broadcast(&worker.cond)
	sync.mutex_unlock(&worker.mutex)
}

// ── Network worker side (worker lock held) ───────────────────────

@(private = "file")
clientTransferDeliverOrFree :: proc(
	transport: ^ClientServerTransport,
	inbound: ClientTransferInbound,
) {
	if transport.transfers == nil {
		dropped := inbound
		ClientTransferInbound_deinit(&dropped)
		return
	}
	ClientTransferWorker_deliver(transport.transfers, inbound)
}

// Decodes an attachment control answer (an opened control packet) for the transfer worker.
ClientServerTransport_receiveAttachmentControl :: proc(
	transport: ^ClientServerTransport,
	packet: common.Packet,
) {
	inbound := ClientTransferInbound {
		serverID = transport.serverID,
	}
	// Fixed-size byte fields decode through the temporary allocator; use the heap.
	decoded := false
	#partial switch packet.messageType {
	case .ServerAttachmentUploadReady:
		payload: common.ServerAttachmentUploadReadyPayload
		if cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil {
			decoded = true
			inbound.kind = .Ready
			inbound.requestId = payload.requestId
			inbound.blobId = payload.blobId
			inbound.offset = payload.received
		}
	case .ServerAttachmentUploadDone:
		payload: common.ServerAttachmentUploadDonePayload
		if cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil {
			decoded = true
			inbound.kind = .Done
			inbound.blobId = payload.blobId
			inbound.size = payload.size
			inbound.sha256 = payload.sha256
		}
	case .ServerAttachmentDownloadBegin:
		payload: common.ServerAttachmentDownloadBeginPayload
		if cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil {
			decoded = true
			inbound.kind = .DownloadBegin
			inbound.blobId = payload.blobId
			inbound.size = payload.size
			inbound.offset = payload.offset
		}
	case .ServerAttachmentRefused:
		payload: common.ServerAttachmentRefusedPayload
		if cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil {
			decoded = true
			inbound.kind = .Refused
			inbound.requestId = payload.requestId
			inbound.blobId = payload.blobId
			// Protocol 42: a removed file reads as its card does, from the kind alone, so a kind
			// this client does not know gives the neutral text too.
			if payload.removed {
				inbound.removed = payload.removalKind
				delete(payload.message)
				payload.message = strings.clone(
					common.attachmentRemovedMessage(payload.removalKind),
				)
			}
			inbound.message = payload.message
		} else {
			common.ServerAttachmentRefusedPayload_deinit(&payload)
		}
	}
	if !decoded {
		ClientServerTransport_runtimeProtocolError(transport, "invalid attachment payload")
		return
	}
	clientTransferDeliverOrFree(transport, inbound)
}

// Opens one channel 5 packet with the session's file keys and hands it to the transfer worker.
// Returns false when the packet does not open or decode, which ends the session like a bad
// control packet.
ClientServerTransport_receiveFilePacket :: proc(
	transport: ^ClientServerTransport,
	datagram: []u8,
) -> bool {
	if len(datagram) > common.ATTACHMENT_SEALED_PACKET_MAX_SIZE {
		return false
	}
	plaintext := make([]u8, len(datagram))
	defer delete(plaintext)
	n, result := common.openFilePacket(
		&transport.transport.fileReceive,
		transport.transport.sessionID,
		datagram,
		plaintext,
	)
	if result != .Ok {
		return false
	}
	packet, decodeResult := common.decodeAttachmentPacket(plaintext[:n])
	if decodeResult != .Ok {
		return false
	}
	inbound := ClientTransferInbound {
		serverID = transport.serverID,
		blobId   = packet.blobId,
		offset   = packet.offset,
	}
	#partial switch packet.kind {
	case .UploadAck:
		inbound.kind = .UploadAck
	case .DownloadChunk:
		inbound.kind = .DownloadChunk
		inbound.data = make([]u8, len(packet.data))
		copy(inbound.data, packet.data)
	case:
		return false
	}
	clientTransferDeliverOrFree(transport, inbound)
	return true
}

// ── Transfer thread ──────────────────────────────────────────────

@(private = "file")
clientTransferRun :: proc(data: rawptr) {
	worker := cast(^ClientTransferWorker)data
	commands := make([dynamic]ClientTransferCommand)
	defer delete(commands)
	inbound := make([dynamic]ClientTransferInbound)
	defer delete(inbound)
	for {
		sync.mutex_lock(&worker.mutex)
		for len(worker.commands) == 0 &&
		    len(worker.inbound) == 0 &&
		    !worker.sessionChange &&
		    !worker.stopping {
			sync.cond_wait(&worker.cond, &worker.mutex)
		}
		worker.sessionChange = false
		stopping := worker.stopping
		common.appendWiping(&commands, ..worker.commands[:])
		clientTransferCommandsClear(&worker.commands)
		append(&inbound, ..worker.inbound[:])
		clear(&worker.inbound)
		sync.mutex_unlock(&worker.mutex)
		if stopping {
			for &command in commands {
				clientTransferCommandDrop(&command)
			}
			clientTransferCommandsClear(&commands)
			for &item in inbound {
				ClientTransferInbound_deinit(&item)
			}
			return
		}
		for command in commands {
			clientTransferHandleCommand(worker, command)
		}
		clientTransferCommandsClear(&commands)
		for &item in inbound {
			clientTransferHandleInbound(worker, &item)
			ClientTransferInbound_deinit(&item)
		}
		clear(&inbound)
		clientTransferCheckSessions(worker)
		clientTransferForgetDownloads(worker)
		free_all(context.temp_allocator)
	}
}

// Frees what a command that nobody will follow owns.
@(private = "file")
clientTransferCommandDrop :: proc(command: ^ClientTransferCommand) {
	delete(command.path)
	common.wipeAndDeleteBytes(&command.data)
}

// Frees the downloads that have ended. Pictures make many, and every chunk looks through the list.
// One whose answer from the server is still to come stays for that.
@(private = "file")
clientTransferForgetDownloads :: proc(worker: ^ClientTransferWorker) {
	#reverse for transfer, index in worker.transfers {
		if transfer.direction == .Download &&
		   transfer.state == .Finished &&
		   !transfer.unanswered {
			clientTransferFree(transfer)
			ordered_remove(&worker.transfers, index)
		}
	}
}

// Empties commands and wipes them: a download's holds the file's key (#197). What their other
// fields own was freed or handed over.
@(private = "file")
clientTransferCommandsClear :: proc(commands: ^[dynamic]ClientTransferCommand) {
	crypto.zero_explicit(raw_data(commands^), len(commands) * size_of(ClientTransferCommand))
	clear(commands)
}

@(private = "file")
clientTransferFree :: proc(transfer: ^ClientTransfer) {
	delete(transfer.path)
	delete(transfer.partPath)
	clientTransferDropUnacked(transfer)
	delete(transfer.unacked)
	clientTransferWipe(transfer)
	free(transfer)
}

@(private = "file")
clientTransferDropUnacked :: proc(transfer: ^ClientTransfer) {
	for chunk in transfer.unacked {
		delete(chunk.data)
	}
	clear(&transfer.unacked)
}

// Wipes and frees what only a transfer that goes on needs: an encrypted one's sealer (its key),
// the sealed bytes not yet sent, the opener and its buffer, what came into memory, and a photo's
// plan. Called when the transfer can never continue.
@(private = "file")
clientTransferWipe :: proc(transfer: ^ClientTransfer) {
	common.AttachmentSealer_wipe(&transfer.sealer)
	if len(transfer.pending) > 0 {
		crypto.zero_explicit(raw_data(transfer.pending), len(transfer.pending))
	}
	delete(transfer.pending)
	transfer.pending = nil
	transfer.pendingLength = 0
	common.AttachmentOpener_wipe(&transfer.opener)
	delete(transfer.openerBuffer)
	transfer.openerBuffer = nil
	common.wipeAndDeleteBytes(&transfer.memory)
	crypto.zero_explicit(&transfer.expect.key, size_of(transfer.expect.key))
	picture.CleanPlan_deinit(&transfer.plan)
}

// Bytes of the file as it lies on disk.
@(private = "file")
clientTransferReadOriginal :: proc(data: rawptr, buffer: []u8, offset: u64) -> bool {
	transfer := cast(^ClientTransfer)data
	n, err := os.read_at(transfer.file, buffer, i64(offset))
	return err == nil && n == len(buffer)
}

@(private = "file")
clientTransferPhotoSource :: proc(transfer: ^ClientTransfer) -> picture.Source {
	return {size = transfer.photoSize, data = transfer, readAt = clientTransferReadOriginal}
}

// The open file's size and last change.
@(private = "file")
clientTransferFileState :: proc(file: ^os.File) -> (size: u64, modified: time.Time, ok: bool) {
	info, err := os.fstat(file, context.temp_allocator)
	if err != nil || info.size < 0 {
		return
	}
	return u64(info.size), info.modification_time, true
}

// Whether the open file is still the one the plan was made from, by its size and its time. A
// program that writes the same number of bytes and keeps or sets back the time is not noticed.
@(private = "file")
clientTransferPhotoUnchanged :: proc(transfer: ^ClientTransfer) -> bool {
	size, modified, ok := clientTransferFileState(transfer.file)
	return ok && size == transfer.photoSize && modified == transfer.photoModified
}

// Decides which parts of an upload's file are sent, when it is a photo (#287). Returns why the
// upload cannot go on (static), or "".
@(private = "file")
clientTransferPlanPhoto :: proc(transfer: ^ClientTransfer, maxBytes: u64) -> string {
	ok: bool
	transfer.photoSize, transfer.photoModified, ok = clientTransferFileState(transfer.file)
	if !ok {
		return "cannot read the file"
	}
	plan, planErr := picture.planClean(clientTransferPhotoSource(transfer), maxBytes)
	switch planErr {
	case .None:
	case .NotPicture:
		return ""
	case .TooLarge:
		return common.ATTACHMENT_TOO_LARGE_MESSAGE
	case .ReadFailed:
		return "cannot read the file"
	case .Damaged, .Unsupported:
		return PHOTO_DETAILS_UNREADABLE_MESSAGE
	}
	transfer.planned = true
	transfer.plan = plan
	transfer.fileSize = plan.size
	transfer.detailsRemoved = plan.removed
	return ""
}

// Fills buffer with an upload's bytes from offset on, a photo's without its details. Returns why
// not (static), or "". A photo is checked after each read, before anything of it is sent: were it
// changed, the plan could name the bytes of its new details.
@(private = "file")
clientTransferReadFile :: proc(transfer: ^ClientTransfer, buffer: []u8, offset: u64) -> string {
	if !transfer.planned {
		return clientTransferReadOriginal(transfer, buffer, offset) ? "" : "cannot read the file"
	}
	source := clientTransferPhotoSource(transfer)
	readOK := picture.CleanPlan_read(transfer.plan, source, buffer, offset)
	if !clientTransferPhotoUnchanged(transfer) {
		return PHOTO_CHANGED_MESSAGE
	}
	return readOK ? "" : "cannot read the file"
}

// Reads from an upload's file, as it is sent, how large the picture in it is shown. A file that is
// none, or whose header does not say, has no size and is sent all the same.
@(private = "file")
clientTransferReadPictureSize :: proc(transfer: ^ClientTransfer) {
	readAt :: proc(data: rawptr, buffer: []u8, offset: u64) -> bool {
		return len(clientTransferReadFile(cast(^ClientTransfer)data, buffer, offset)) == 0
	}
	width, height, ok := picture.shownSizeFrom({transfer.fileSize, transfer, readAt})
	if ok && common.attachmentPictureSizeIsValid(width, height) {
		transfer.width = u16(width)
		transfer.height = u16(height)
	}
}

@(private = "file")
clientTransferClose :: proc(transfer: ^ClientTransfer, discardPart := false) {
	if transfer.file != nil {
		os.close(transfer.file)
		transfer.file = nil
	}
	if discardPart && transfer.ownsPart {
		transfer.ownsPart = false
		_ = os.remove(transferFileName(transfer.partPath))
	}
}

@(private = "file")
clientTransferEmit :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
	kind: ClientTransferEventKind,
	message := "",
) {
	transfer.lastProgress = time.tick_now()
	if transfer.onlyForSaves {
		return
	}
	event := ClientTransferEvent {
		kind      = kind,
		direction = transfer.direction,
		id        = transfer.id,
		serverID  = transfer.serverID,
		blobId    = transfer.blobId,
		hasBlobId = transfer.hasBlobId,
		bytes     = transfer.done,
		total     = transfer.size,
		path      = strings.clone(transfer.path),
		message   = strings.clone(message),
		elapsedMS = i64(time.duration_milliseconds(time.tick_since(transfer.started))),
		encrypted = transfer.encrypted || transfer.expect.encrypted,
		fileSize  = transfer.fileSize,
		detailsRemoved = transfer.detailsRemoved,
		width     = transfer.width,
		height    = transfer.height,
		toMemory = transfer.toMemory,
		removed = transfer.removed,
	}
	if kind == .Done {
		if transfer.direction == .Download && transfer.expect.set {
			event.sha256 = transfer.expect.sha256 // the bytes were checked against it
		} else {
			hash := transfer.hash
			sha2.final(&hash, event.sha256[:])
		}
		if transfer.direction == .Upload && transfer.encrypted {
			event.key = transfer.sealer.key
		}
		event.data = transfer.memory
		transfer.memory = nil
	}
	sync.mutex_lock(&worker.mutex)
	common.appendWiping(&worker.events, event)
	if kind != .Progress {
		for save, index in worker.saves {
			if save.id == transfer.id {
				unordered_remove(&worker.saves, index)
				break
			}
		}
	}
	sync.mutex_unlock(&worker.mutex)
	// F4: the GUI draws progress from these events, so they wake its loop like network events
	// do (appWakeFromWorker coalesces wakes and is safe on any thread).
	if network := worker.network; network != nil && network.onEventQueued != nil {
		network.onEventQueued(network.onEventQueuedData)
	}
}

@(private = "file")
clientTransferFail :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
	message: string,
) {
	if transfer.state == .Finished {
		return
	}
	transfer.state = .Finished
	transfer.failed = true
	clientTransferClose(transfer, discardPart = true)
	clientTransferEmit(worker, transfer, .Error, message)
	for save in worker.transfers {
		if clientTransferWaitsFor(save, transfer) {
			clientTransferFail(worker, save, message)
		}
	}
	// Only an upload the server named a blob for can be resumed; nothing else needs its key.
	if transfer.direction == .Download || !transfer.hasBlobId {
		clientTransferWipe(transfer)
	}
}

// Fails a download this client cannot go on with while the server still sends it, and cancels it
// there: the server otherwise waits for acknowledgements until the session ends, and meanwhile
// keeps one of the session's downloads taken and refuses the blob.
@(private = "file")
clientTransferGiveUp :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
	message: string,
) {
	clientTransferFail(worker, transfer, message)
	_, _ = clientTransferSendControl(
		worker,
		transfer.serverID,
		.ClientAttachmentCancel,
		common.ClientAttachmentCancelPayload{blobId = transfer.blobId},
	)
}

// Whether save waits for the file that transfer is bringing into memory.
@(private = "file")
clientTransferWaitsFor :: proc(save, transfer: ^ClientTransfer) -> bool {
	return(
		save.state == .Waiting &&
		transfer.toMemory &&
		save.serverID == transfer.serverID &&
		save.blobId == transfer.blobId \
	)
}

@(private = "file")
clientTransferHasSaves :: proc(worker: ^ClientTransferWorker, transfer: ^ClientTransfer) -> bool {
	for save in worker.transfers {
		if clientTransferWaitsFor(save, transfer) {
			return true
		}
	}
	return false
}

// How far a download has come, also for the saves that wait for it.
@(private = "file")
clientTransferProgress :: proc(worker: ^ClientTransferWorker, transfer: ^ClientTransfer) {
	clientTransferEmit(worker, transfer, .Progress)
	for save in worker.transfers {
		if clientTransferWaitsFor(save, transfer) {
			save.size = transfer.size
			save.done = transfer.done
			save.fileSize = transfer.fileSize
			clientTransferEmit(worker, save, .Progress)
		}
	}
}

// Ends a picture's download when the session has no slot left for a save. Only one that the server
// has answered: it takes a cancel at once, but knows of no download before (see
// clientTransferUnansweredDownload). There is one, unless several saves started in the same moment
// as the pictures; the server then refuses one of them.
@(private = "file")
clientTransferMakeRoom :: proc(worker: ^ClientTransferWorker, save: ^ClientTransfer) {
	running := 0
	latest: ^ClientTransfer
	for transfer in worker.transfers {
		if transfer == save ||
		   transfer.serverID != save.serverID ||
		   transfer.direction != .Download ||
		   (transfer.state != .Beginning && transfer.state != .Receiving) {
			continue
		}
		running += 1
		// The latest one: it has the least to lose.
		if transfer.toMemory &&
		   transfer.state == .Receiving &&
		   !clientTransferHasSaves(worker, transfer) {
			latest = transfer
		}
	}
	if running >= common.ATTACHMENT_DOWNLOADS_PER_SESSION_MAX && latest != nil {
		clientTransferGiveUp(worker, latest, GAVE_WAY_MESSAGE)
	}
}

// Another download that writes to the same file: both would use one part file.
@(private = "file")
clientTransferPathTaken :: proc(worker: ^ClientTransferWorker, transfer: ^ClientTransfer) -> bool {
	for other in worker.transfers {
		if other != transfer &&
		   other.direction == .Download &&
		   other.state != .Finished &&
		   !other.toMemory &&
		   other.path == transfer.path {
			return true
		}
	}
	return false
}

// Makes a download's part file, marked before anything is in it (saved_file_mark.odin). Returns why
// not (temp), or "".
@(private = "file")
clientTransferOpenPart :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
) -> string {
	name := transferFileName(transfer.partPath)
	file, err := os.open(name, {.Write, .Create, .Trunc}, os.perm(0o600))
	if err != nil {
		return fmt.tprintf("cannot write %s: %v", transfer.partPath, err)
	}
	transfer.file = file
	transfer.ownsPart = true
	// A file system that cannot keep the mark is no reason to lose the file.
	if markErr := worker.markSaved(transfer.partPath); markErr != nil {
		fmt.eprintln("[Warning] A saved file has no mark that it is from the internet:", markErr)
	}
	return ""
}

// Adds the next bytes of a download to its file, or to its memory.
@(private = "file")
clientTransferStore :: proc(transfer: ^ClientTransfer, bytes: []u8) -> bool {
	if transfer.toMemory {
		if u64(len(bytes)) > u64(len(transfer.memory)) - transfer.written {
			return false
		}
		copy(transfer.memory[transfer.written:], bytes)
	} else if n, err := os.write_at(transfer.file, bytes, i64(transfer.written));
	   err != nil || n != len(bytes) {
		return false
	}
	transfer.written += u64(len(bytes))
	return true
}

// Ends a download whose bytes are all there and checked: its part file becomes the file, or its
// memory goes to whoever asked, after the saves that waited for it have written theirs.
@(private = "file")
clientTransferDownloadDone :: proc(worker: ^ClientTransferWorker, transfer: ^ClientTransfer) {
	if transfer.toMemory {
		for save in worker.transfers {
			if clientTransferWaitsFor(save, transfer) {
				clientTransferWriteOut(worker, save, transfer.memory)
			}
		}
	} else {
		err := os.sync(transfer.file)
		clientTransferClose(transfer)
		from, to := transferFileName(transfer.partPath), transferFileName(transfer.path)
		if err == nil {
			err = replaceFile(from, to, .Long)
		}
		if err != nil {
			fmt.eprintln("[Warning] A download could not be saved:", err)
			reason := replaceFileErrorText(to, err)
			clientTransferFail(worker, transfer, fmt.tprintf("cannot save the file: %s", reason))
			return
		}
		transfer.ownsPart = false
	}
	transfer.state = .Finished
	transfer.fileSize = transfer.written
	clientTransferEmit(worker, transfer, .Done)
	clientTransferWipe(transfer)
}

// Saves a file from memory, for a download that never asks the server itself.
@(private = "file")
clientTransferWriteOut :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
	bytes: []u8,
) {
	if problem := clientTransferOpenPart(worker, transfer); len(problem) > 0 {
		clientTransferFail(worker, transfer, problem)
		return
	}
	if !clientTransferStore(transfer, bytes) {
		clientTransferFail(worker, transfer, "cannot write the file")
		return
	}
	transfer.size = transfer.expect.storedSize
	transfer.done = transfer.size
	clientTransferDownloadDone(worker, transfer)
}

// A transfer the command or packet names, newest first. Never one that waits for another.
@(private = "file")
clientTransferFind :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
	direction: ClientTransferDirection,
	activeOnly: bool,
) -> ^ClientTransfer {
	#reverse for transfer in worker.transfers {
		if transfer.serverID == serverID &&
		   transfer.hasBlobId &&
		   transfer.blobId == blobId &&
		   transfer.direction == direction &&
		   transfer.state != .Waiting &&
		   (!activeOnly || transfer.state != .Finished) {
			return transfer
		}
	}
	return nil
}

// The download of blobId whose request the server has not answered yet in this session, also
// when it has ended here meanwhile. The server checks a request before it opens the download, so
// until then a cancel may find nothing to stop, and a second request may be refused as a double:
// nothing is sent for the blob before the answer. A begin nobody waits for is cancelled then, and
// a new download of the blob takes the request over.
@(private = "file")
clientTransferUnansweredDownload :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
) -> ^ClientTransfer {
	ClientNetworkWorker_lock(worker.network)
	defer ClientNetworkWorker_unlock(worker.network)
	transport := clientTransferTransport(worker, serverID)
	if transport == nil || !ClientServerTransport_isConnected(transport) {
		return nil
	}
	for transfer in worker.transfers {
		if transfer.unanswered &&
		   transfer.serverID == serverID &&
		   transfer.blobId == blobId &&
		   transfer.generation == transport.sessionGeneration {
			return transfer
		}
	}
	return nil
}

// The server answered the request for blobId, with a begin or a refusal.
@(private = "file")
clientTransferDownloadAnswered :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
) {
	for transfer in worker.transfers {
		if transfer.serverID == serverID && transfer.blobId == blobId {
			transfer.unanswered = false
		}
	}
}

@(private = "file")
clientTransferTransport :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
) -> ^ClientServerTransport {
	for index in 0 ..< len(worker.transports) {
		if worker.transports[index].serverID == serverID {
			return &worker.transports[index]
		}
	}
	return nil
}

// Sends a control message through the server's session, under the network worker's lock, and
// returns that session's generation. With onlyGeneration it is sent in that session or not at all.
@(private = "file")
clientTransferSendControl :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	messageType: common.MessageType,
	payload: any,
	onlyGeneration: u64 = 0,
) -> (
	generation: u64,
	ok: bool,
) {
	ClientNetworkWorker_lock(worker.network)
	defer ClientNetworkWorker_unlock(worker.network)
	transport := clientTransferTransport(worker, serverID)
	if transport == nil || !ClientServerTransport_isConnected(transport) {
		return 0, false
	}
	if onlyGeneration != 0 && transport.sessionGeneration != onlyGeneration {
		return 0, false
	}
	if !ClientServerTransport_sendEncryptedRuntimeMessage(transport, messageType, payload) {
		return 0, false
	}
	return transport.sessionGeneration, true
}

// Seals an attachment packet with the session's file keys and sends it reliably on channel 5,
// only in the session the transfer started in.
@(private = "file")
clientTransferSendPacket :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
	packet: common.AttachmentPacket,
) -> bool {
	n, encodeOK := common.encodeAttachmentPacket(packet, worker.plaintext)
	if !encodeOK {
		return false
	}
	ClientNetworkWorker_lock(worker.network)
	defer ClientNetworkWorker_unlock(worker.network)
	transport := clientTransferTransport(worker, transfer.serverID)
	if transport == nil ||
	   !ClientServerTransport_isConnected(transport) ||
	   transport.sessionGeneration != transfer.generation {
		return false
	}
	length, sealOK := common.sealFilePacket(
		&transport.transport.fileSend,
		transport.transport.sessionID,
		worker.plaintext[:n],
		worker.sealed,
	)
	if !sealOK {
		return false
	}
	return ClientServerTransport_sendReliable(
		transport,
		STARTUP_AUTH_CHANNEL_FILE,
		worker.sealed[:length],
	)
}

@(private = "file")
clientTransferHandleCommand :: proc(worker: ^ClientTransferWorker, command: ClientTransferCommand) {
	switch command.kind {
	case .Upload:
		transfer := new(ClientTransfer)
		transfer^ = ClientTransfer {
			id        = command.id,
			direction = .Upload,
			serverID  = command.serverID,
			path      = command.path,
			started   = time.tick_now(),
			unacked   = make([dynamic]ClientTransferChunk),
		}
		append(&worker.transfers, transfer)
		file, err := os.open(command.path, {.Read})
		if err != nil {
			clientTransferFail(worker, transfer, fmt.tprintf("cannot open the file: %v", err))
			return
		}
		transfer.file = file
		size, sizeErr := os.file_size(file)
		if sizeErr != nil || size < 0 || (size == 0 && !command.encrypted) {
			clientTransferFail(worker, transfer, "the file is empty or unreadable")
			return
		}
		transfer.fileSize = u64(size)
		if command.removeDetails {
			maxBytes := command.limits.enabled ? command.limits.maxBytes : 0
			if message := clientTransferPlanPhoto(transfer, maxBytes); len(message) > 0 {
				clientTransferFail(worker, transfer, message)
				return
			}
		}
		transfer.size = transfer.fileSize
		if command.encrypted {
			// A fresh key for this file only (D12); the stored size is the sealed layout's.
			key, keyOK := common.generateAttachmentFileKey()
			sealer, sealerErr := common.AttachmentSealer_init(key, transfer.fileSize)
			crypto.zero_explicit(&key, size_of(key))
			if !keyOK || sealerErr != .None {
				clientTransferFail(worker, transfer, "cannot encrypt the file")
				return
			}
			transfer.encrypted = true
			transfer.sealer = sealer
			transfer.size = sealer.layout.storedSize
			transfer.pending = make(
				[]u8,
				common.ATTACHMENT_CHUNK_BYTES + common.ATTACHMENT_E2EE_SEAL_OUTPUT_MAX,
			)
		}
		if refusal := attachmentLimitRefusal(command.limits, transfer.size); len(refusal) > 0 {
			clientTransferFail(worker, transfer, refusal)
			return
		}
		// Only of a file that goes: a header may be as long as its file.
		clientTransferReadPictureSize(transfer)
		transfer.requestId = worker.nextRequestID
		worker.nextRequestID += 1
		generation, sent := clientTransferSendControl(
			worker,
			command.serverID,
			.ClientAttachmentUploadBegin,
			common.ClientAttachmentUploadBeginPayload {
				requestId = transfer.requestId,
				roomId = command.roomID,
				recipientUserId = command.recipientUserID,
				size = transfer.size,
				encrypted = command.encrypted,
			},
		)
		if !sent {
			clientTransferFail(worker, transfer, NOT_CONNECTED_MESSAGE)
			return
		}
		transfer.generation = generation
	case .Resume:
		transfer := clientTransferFind(worker, command.serverID, command.blobId, .Upload, false)
		if transfer == nil {
			fake := ClientTransfer {
				id        = command.id,
				direction = .Upload,
				serverID  = command.serverID,
				blobId    = command.blobId,
				hasBlobId = true,
				started   = time.tick_now(),
			}
			clientTransferEmit(
				worker,
				&fake,
				.Error,
				"unknown upload: only an upload this process started can be resumed",
			)
			return
		}
		// What the resume's own error events carry: its ID, which its caller waits for.
		refused := transfer^
		refused.id = command.id
		if transfer.state != .Finished || !transfer.failed {
			clientTransferEmit(worker, &refused, .Error, "the upload is not stopped")
			return
		}
		file, err := os.open(transfer.path, {.Read})
		if err != nil {
			clientTransferEmit(worker, &refused, .Error, "cannot open the file again")
			return
		}
		transfer.file = file
		if transfer.planned && !clientTransferPhotoUnchanged(transfer) {
			clientTransferClose(transfer)
			clientTransferEmit(worker, &refused, .Error, PHOTO_CHANGED_MESSAGE)
			return
		}
		transfer.id = command.id
		transfer.started = time.tick_now()
		transfer.state = .Beginning
		transfer.failed = false
		transfer.requestId = 0
		// A plaintext upload reads its chunks again from the file; an encrypted one keeps the
		// sealed chunks in flight and resends exactly those (D12).
		if !transfer.encrypted {
			clientTransferDropUnacked(transfer)
		}
		generation, sent := clientTransferSendControl(
			worker,
			transfer.serverID,
			.ClientAttachmentUploadResume,
			common.ClientAttachmentUploadResumePayload{blobId = transfer.blobId},
		)
		if !sent {
			clientTransferFail(worker, transfer, NOT_CONNECTED_MESSAGE)
			return
		}
		transfer.generation = generation
	case .Download:
		// Looked up before this one joins the list, which it would find.
		active := clientTransferFind(worker, command.serverID, command.blobId, .Download, true)
		transfer := new(ClientTransfer)
		transfer^ = ClientTransfer {
			id        = command.id,
			direction = .Download,
			serverID  = command.serverID,
			path      = command.path,
			partPath  = strings.concatenate({command.path, ".part"}),
			blobId    = command.blobId,
			hasBlobId = true,
			started   = time.tick_now(),
			expect    = command.expect,
			toMemory  = command.toMemory,
		}
		append(&worker.transfers, transfer)
		// A save by blob ID alone (expect.set is false) asks for the bytes as they are stored.
		// Those of an unencrypted picture are the file's.
		waits :=
			active != nil &&
			active.toMemory &&
			(command.expect == active.expect ||
					(!command.expect.set && !active.expect.encrypted))
		if active != nil && (command.toMemory || !waits) {
			clientTransferFail(worker, transfer, "this blob is already downloading")
			return
		}
		if !command.toMemory {
			if clientTransferPathTaken(worker, transfer) {
				clientTransferFail(worker, transfer, PATH_TAKEN_MESSAGE)
				return
			}
			if waits {
				transfer.state = .Waiting
				transfer.expect = active.expect
				clientTransferProgress(worker, active)
				return
			}
			clientTransferMakeRoom(worker, transfer)
		}
		// Cancelled and asked for again before the server answered: its answer is this one's.
		if earlier := clientTransferUnansweredDownload(worker, command.serverID, command.blobId);
		   earlier != nil {
			earlier.unanswered = false
			transfer.unanswered = true
			transfer.generation = earlier.generation
			return
		}
		generation, sent := clientTransferSendControl(
			worker,
			command.serverID,
			.ClientAttachmentDownload,
			common.ClientAttachmentDownloadPayload{blobId = command.blobId},
		)
		if !sent {
			clientTransferFail(worker, transfer, NOT_CONNECTED_MESSAGE)
			return
		}
		transfer.generation = generation
		transfer.unanswered = true
	case .Write:
		transfer := new(ClientTransfer)
		transfer^ = ClientTransfer {
			id        = command.id,
			direction = .Download,
			serverID  = command.serverID,
			path      = command.path,
			partPath  = strings.concatenate({command.path, ".part"}),
			blobId    = command.blobId,
			hasBlobId = true,
			started   = time.tick_now(),
			expect    = command.expect,
		}
		append(&worker.transfers, transfer)
		bytes := command.data
		defer common.wipeAndDeleteBytes(&bytes)
		if clientTransferPathTaken(worker, transfer) {
			clientTransferFail(worker, transfer, PATH_TAKEN_MESSAGE)
			return
		}
		clientTransferWriteOut(worker, transfer, bytes)
	case .Cancel:
		if command.transferID != 0 {
			clientTransferCancelByID(worker, command.serverID, command.transferID)
			return
		}
		// Sent for a blob unknown here too: it may be an upload an earlier run of this client
		// left. Not while the server owes the answer to a download of it: its begin is cancelled.
		if clientTransferFind(worker, command.serverID, command.blobId, .Upload, true) != nil ||
		   clientTransferUnansweredDownload(worker, command.serverID, command.blobId) == nil {
			_, _ = clientTransferSendControl(
				worker,
				command.serverID,
				.ClientAttachmentCancel,
				common.ClientAttachmentCancelPayload{blobId = command.blobId},
			)
		}
		for direction in ClientTransferDirection {
			serverID := command.serverID
			if transfer := clientTransferFind(worker, serverID, command.blobId, direction, true);
			   transfer != nil {
				clientTransferFail(worker, transfer, "cancelled")
				// A cancelled upload is a tombstone on the server: it cannot be resumed.
				transfer.hasBlobId = direction == .Download
				clientTransferDropUnacked(transfer)
				clientTransferWipe(transfer)
			}
		}
		if stopped := clientTransferFind(
			worker,
			command.serverID,
			command.blobId,
			.Upload,
			false,
		); stopped != nil && stopped.failed {
			clientTransferForgetUpload(stopped)
		}
	case .Abandon:
		for transfer in worker.transfers {
			if transfer.serverID == command.serverID &&
			   transfer.direction == .Download &&
			   transfer.hasBlobId &&
			   transfer.blobId == command.blobId &&
			   transfer.state != .Finished {
				clientTransferFail(worker, transfer, command.message)
			}
		}
	}
}

// An upload that had failed already ends for good (#140): its chip is gone, or a new upload of
// the file replaces it. There is no event, since it reported its end.
@(private = "file")
clientTransferForgetUpload :: proc(transfer: ^ClientTransfer) {
	transfer.hasBlobId = false
	clientTransferDropUnacked(transfer)
	clientTransferWipe(transfer)
}

// Cancel by local transfer ID: the server is told when it named the blob already; an upload
// still waiting for its Ready is marked so that Ready is answered with a cancel, and so is a
// download's begin (clientTransferUnansweredDownload). An upload may have failed before its
// caller heard of it; the server is told then too.
@(private = "file")
clientTransferCancelByID :: proc(worker: ^ClientTransferWorker, serverID, transferID: int) {
	for transfer in worker.transfers {
		if transfer.serverID != serverID || transfer.id != transferID {
			continue
		}
		if transfer.state == .Finished {
			if transfer.direction == .Upload && transfer.failed && transfer.hasBlobId {
				_, _ = clientTransferSendControl(
					worker,
					serverID,
					.ClientAttachmentCancel,
					common.ClientAttachmentCancelPayload{blobId = transfer.blobId},
				)
				clientTransferForgetUpload(transfer)
			}
			continue
		}
		if transfer.state == .Waiting {
			clientTransferFail(worker, transfer, "cancelled")
			clientTransferStopUnwanted(worker, serverID, transfer.blobId)
			return
		}
		if transfer.toMemory && clientTransferHasSaves(worker, transfer) {
			clientTransferEmit(worker, transfer, .Error, "cancelled")
			transfer.onlyForSaves = true
			return
		}
		if transfer.hasBlobId && !transfer.unanswered {
			_, _ = clientTransferSendControl(
				worker,
				serverID,
				.ClientAttachmentCancel,
				common.ClientAttachmentCancelPayload{blobId = transfer.blobId},
			)
		} else if transfer.direction == .Upload {
			transfer.cancelled = true
		}
		clientTransferFail(worker, transfer, "cancelled")
		if transfer.direction == .Upload {
			// A cancelled upload is a tombstone on the server: it cannot be resumed.
			transfer.hasBlobId = false
		}
		clientTransferDropUnacked(transfer)
		clientTransferWipe(transfer)
		return
	}
}

// A save that waited for blobId was cancelled: the download into memory ends too, if it went on
// only for that.
@(private = "file")
clientTransferStopUnwanted :: proc(
	worker: ^ClientTransferWorker,
	serverID: int,
	blobId: common.AttachmentBlobID,
) {
	transfer := clientTransferFind(worker, serverID, blobId, .Download, true)
	if transfer == nil ||
	   !transfer.onlyForSaves ||
	   clientTransferHasSaves(worker, transfer) {
		return
	}
	if transfer.unanswered {
		clientTransferFail(worker, transfer, "cancelled") // the begin is answered with a cancel
	} else {
		clientTransferGiveUp(worker, transfer, "cancelled")
	}
}

@(private = "file")
clientTransferHandleInbound :: proc(
	worker: ^ClientTransferWorker,
	inbound: ^ClientTransferInbound,
) {
	switch inbound.kind {
	case .Ready:
		transfer: ^ClientTransfer
		for candidate in worker.transfers {
			if candidate.serverID != inbound.serverID ||
			   candidate.direction != .Upload ||
			   candidate.state != .Beginning {
				continue
			}
			byRequest := inbound.requestId != 0 && candidate.requestId == inbound.requestId
			byBlob :=
				inbound.requestId == 0 && candidate.hasBlobId && candidate.blobId == inbound.blobId
			if byRequest || byBlob {
				transfer = candidate
				break
			}
		}
		if transfer == nil {
			// An upload cancelled before this Ready came (F4): the server stops it too.
			for candidate in worker.transfers {
				if candidate.cancelled &&
				   candidate.serverID == inbound.serverID &&
				   inbound.requestId != 0 &&
				   candidate.requestId == inbound.requestId {
					candidate.cancelled = false
					_, _ = clientTransferSendControl(
						worker,
						inbound.serverID,
						.ClientAttachmentCancel,
						common.ClientAttachmentCancelPayload{blobId = inbound.blobId},
					)
					break
				}
			}
			return
		}
		if inbound.offset > transfer.size {
			clientTransferFail(worker, transfer, "the server reported more bytes than the file has")
			return
		}
		transfer.blobId = inbound.blobId
		transfer.hasBlobId = true
		if transfer.encrypted {
			clientTransferResumeSealed(worker, transfer, inbound.offset)
			return
		}
		// The running hash covers every byte from the start: rebuild it up to the server's
		// offset on a resume (D9).
		sha2.init_256(&transfer.hash)
		position := u64(0)
		for position < inbound.offset {
			length := min(u64(len(worker.chunk)), inbound.offset - position)
			problem := clientTransferReadFile(transfer, worker.chunk[:length], position)
			if len(problem) > 0 {
				clientTransferFail(worker, transfer, problem)
				return
			}
			sha2.update(&transfer.hash, worker.chunk[:length])
			position += length
		}
		transfer.nextSend = inbound.offset
		transfer.done = inbound.offset
		transfer.state = .Sending
		clientTransferEmit(worker, transfer, .Progress)
		clientTransferPumpUpload(worker, transfer)
	case .UploadAck:
		transfer := clientTransferFind(worker, inbound.serverID, inbound.blobId, .Upload, true)
		if transfer == nil || transfer.state != .Sending {
			return
		}
		if len(transfer.unacked) == 0 || transfer.unacked[0].offset != inbound.offset {
			clientTransferFail(worker, transfer, "the server acknowledged an unexpected chunk")
			return
		}
		transfer.done += transfer.unacked[0].length
		delete(transfer.unacked[0].data)
		ordered_remove(&transfer.unacked, 0)
		clientTransferPumpUpload(worker, transfer)
	case .Done:
		transfer := clientTransferFind(worker, inbound.serverID, inbound.blobId, .Upload, true)
		if transfer == nil || transfer.state != .Finishing {
			return
		}
		transfer.state = .Finished
		clientTransferClose(transfer)
		mine: common.AttachmentSHA256
		hash := transfer.hash
		sha2.final(&hash, mine[:])
		if inbound.sha256 != mine || inbound.size != transfer.size {
			transfer.failed = true
			clientTransferEmit(worker, transfer, .Error, "the server stored different bytes")
			clientTransferWipe(transfer)
			return
		}
		clientTransferEmit(worker, transfer, .Done)
		clientTransferWipe(transfer)
	case .DownloadBegin:
		clientTransferDownloadAnswered(worker, inbound.serverID, inbound.blobId)
		transfer := clientTransferFind(worker, inbound.serverID, inbound.blobId, .Download, true)
		if transfer == nil {
			// The download ended here before the server answered: now there is one to stop.
			_, _ = clientTransferSendControl(
				worker,
				inbound.serverID,
				.ClientAttachmentCancel,
				common.ClientAttachmentCancelPayload{blobId = inbound.blobId},
			)
			return
		}
		if transfer.state != .Beginning {
			return
		}
		if inbound.offset != 0 || inbound.size == 0 {
			clientTransferGiveUp(worker, transfer, "unexpected download start")
			return
		}
		transfer.fileSize = inbound.size
		if transfer.expect.set {
			// The message names the stored size; for an encrypted file the layout of the
			// sealed size must give it too (AttachmentOpener_init).
			if inbound.size != transfer.expect.storedSize {
				clientTransferGiveUp(worker, transfer, common.ATTACHMENT_CHANGED_MESSAGE)
				return
			}
			if transfer.expect.encrypted {
				transfer.openerBuffer = make([]u8, common.ATTACHMENT_E2EE_SEALED_CHUNK_MAX)
				opener, openerErr := common.AttachmentOpener_init(
					transfer.expect.key,
					transfer.expect.fileSize,
					inbound.size,
					transfer.openerBuffer,
				)
				if openerErr != .None {
					clientTransferGiveUp(worker, transfer, common.ATTACHMENT_CHANGED_MESSAGE)
					return
				}
				transfer.opener = opener
				transfer.fileSize = transfer.expect.fileSize
			}
		}
		if transfer.toMemory {
			if transfer.fileSize > picture.FILE_BYTES_MAX {
				clientTransferGiveUp(worker, transfer, common.ATTACHMENT_TOO_LARGE_MESSAGE)
				return
			}
			transfer.memory = make([]u8, int(transfer.fileSize))
		} else if problem := clientTransferOpenPart(worker, transfer); len(problem) > 0 {
			clientTransferGiveUp(worker, transfer, problem)
			return
		}
		transfer.size = inbound.size
		transfer.done = 0
		sha2.init_256(&transfer.hash)
		transfer.state = .Receiving
		clientTransferProgress(worker, transfer)
	case .DownloadChunk:
		transfer := clientTransferFind(worker, inbound.serverID, inbound.blobId, .Download, true)
		if transfer == nil || transfer.state != .Receiving {
			return
		}
		length := u64(len(inbound.data))
		if inbound.offset != transfer.done || transfer.done + length > transfer.size {
			clientTransferGiveUp(worker, transfer, "the server sent an unexpected chunk")
			return
		}
		if transfer.expect.set && transfer.expect.encrypted {
			// Only authenticated file bytes reach the part file or memory; padding is checked, not
			// written.
			remaining := inbound.data
			for len(remaining) > 0 {
				consumed, produced, openErr := common.AttachmentOpener_feed(
					&transfer.opener,
					remaining,
					worker.openOutput,
				)
				if openErr != .None {
					clientTransferGiveUp(worker, transfer, common.ATTACHMENT_CHANGED_MESSAGE)
					return
				}
				if produced > 0 {
					stored := clientTransferStore(transfer, worker.openOutput[:produced])
					crypto.zero_explicit(raw_data(worker.openOutput), produced)
					if !stored {
						clientTransferGiveUp(worker, transfer, "cannot write the file")
						return
					}
				}
				remaining = remaining[consumed:]
			}
		} else if !clientTransferStore(transfer, inbound.data) {
			clientTransferGiveUp(worker, transfer, "cannot write the file")
			return
		}
		sha2.update(&transfer.hash, inbound.data)
		transfer.done += length
		if !clientTransferSendPacket(
			worker,
			transfer,
			common.AttachmentPacket {
				kind = .DownloadAck,
				blobId = transfer.blobId,
				offset = inbound.offset,
			},
		) {
			clientTransferFail(worker, transfer, CONNECTION_LOST_MESSAGE)
			return
		}
		if transfer.done == transfer.size {
			if transfer.expect.set && !clientTransferDownloadChecks(transfer) {
				clientTransferFail(worker, transfer, common.ATTACHMENT_CHANGED_MESSAGE)
				return
			}
			clientTransferDownloadDone(worker, transfer)
		} else if time.tick_since(transfer.lastProgress) >= CLIENT_TRANSFER_PROGRESS_INTERVAL {
			clientTransferProgress(worker, transfer)
		}
	case .Refused:
		if inbound.requestId == 0 {
			clientTransferDownloadAnswered(worker, inbound.serverID, inbound.blobId)
		}
		for transfer in worker.transfers {
			if transfer.serverID != inbound.serverID ||
			   transfer.state == .Waiting ||
			   transfer.state == .Finished {
				continue
			}
			byRequest :=
				inbound.requestId != 0 &&
				transfer.direction == .Upload &&
				transfer.requestId == inbound.requestId &&
				!transfer.hasBlobId
			byBlob :=
				inbound.requestId == 0 && transfer.hasBlobId && transfer.blobId == inbound.blobId
			if byRequest || byBlob {
				transfer.removed = inbound.removed
				if transfer.state == .Receiving {
					// The server ended this download, or it refused another request for the
					// blob and still sends it. Which one, the refusal does not say, and a
					// cancel of a download that has ended does nothing.
					clientTransferGiveUp(worker, transfer, inbound.message)
				} else {
					clientTransferFail(worker, transfer, inbound.message)
				}
				return
			}
		}
	}
}

// Sends an upload's next chunks while the window allows, and the finish once all are acked.
@(private = "file")
clientTransferPumpUpload :: proc(worker: ^ClientTransferWorker, transfer: ^ClientTransfer) {
	for transfer.encrypted &&
	    transfer.nextSend < transfer.size &&
	    len(transfer.unacked) < common.ATTACHMENT_WINDOW_CHUNKS {
		data, problem := clientTransferNextSealedChunk(worker, transfer)
		if len(problem) > 0 {
			clientTransferFail(worker, transfer, problem)
			return
		}
		// Kept before it is sent, so a lost connection resends exactly these bytes (D12).
		chunk := ClientTransferChunk {
			offset = transfer.nextSend,
			length = u64(len(data)),
			data   = data,
		}
		append(&transfer.unacked, chunk)
		sha2.update(&transfer.hash, data)
		transfer.nextSend += chunk.length
		if !clientTransferSendChunk(worker, transfer, chunk) {
			clientTransferFail(worker, transfer, CONNECTION_LOST_MESSAGE)
			return
		}
	}
	for !transfer.encrypted &&
	    transfer.nextSend < transfer.size &&
	    len(transfer.unacked) < common.ATTACHMENT_WINDOW_CHUNKS {
		length := min(u64(common.ATTACHMENT_CHUNK_BYTES), transfer.size - transfer.nextSend)
		problem := clientTransferReadFile(transfer, worker.chunk[:length], transfer.nextSend)
		if len(problem) > 0 {
			clientTransferFail(worker, transfer, problem)
			return
		}
		if !clientTransferSendPacket(
			worker,
			transfer,
			common.AttachmentPacket {
				kind = .UploadChunk,
				blobId = transfer.blobId,
				offset = transfer.nextSend,
				data = worker.chunk[:length],
			},
		) {
			clientTransferFail(worker, transfer, CONNECTION_LOST_MESSAGE)
			return
		}
		sha2.update(&transfer.hash, worker.chunk[:length])
		append(&transfer.unacked, ClientTransferChunk{offset = transfer.nextSend, length = length})
		transfer.nextSend += length
	}
	if transfer.done == transfer.size && len(transfer.unacked) == 0 {
		final: common.AttachmentSHA256
		hash := transfer.hash
		sha2.final(&hash, final[:])
		if transfer.encrypted {
			sealed, finishErr := common.AttachmentSealer_finish(&transfer.sealer)
			if finishErr != .None || sealed != final {
				clientTransferFail(worker, transfer, "cannot encrypt the file")
				return
			}
		}
		// Not in a later session: the server would refuse the blob there, and the client would take
		// that for the answer to its resume.
		if _, sent := clientTransferSendControl(
			worker,
			transfer.serverID,
			.ClientAttachmentUploadFinish,
			common.ClientAttachmentUploadFinishPayload{blobId = transfer.blobId, sha256 = final},
			onlyGeneration = transfer.generation,
		); !sent {
			clientTransferFail(worker, transfer, CONNECTION_LOST_MESSAGE)
			return
		}
		transfer.state = .Finishing
	} else if time.tick_since(transfer.lastProgress) >= CLIENT_TRANSFER_PROGRESS_INTERVAL {
		clientTransferEmit(worker, transfer, .Progress)
	}
}

// Sends one chunk of an upload on channel 5 (data borrowed).
@(private = "file")
clientTransferSendChunk :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
	chunk: ClientTransferChunk,
) -> bool {
	return clientTransferSendPacket(
		worker,
		transfer,
		common.AttachmentPacket {
			kind = .UploadChunk,
			blobId = transfer.blobId,
			offset = chunk.offset,
			data = chunk.data,
		},
	)
}

// The next wire chunk of an encrypted upload's stored bytes (owned): seals file chunks, each
// exactly once and in order, until enough sealed bytes are pending, and cuts the chunk off. problem
// (static) says why there is none, "" when there is.
@(private = "file")
clientTransferNextSealedChunk :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
) -> (
	data: []u8,
	problem: string,
) {
	need := int(min(u64(common.ATTACHMENT_CHUNK_BYTES), transfer.size - transfer.nextSend))
	for transfer.pendingLength < need {
		count, done := common.AttachmentSealer_nextFileBytes(&transfer.sealer)
		if done {
			return nil, "cannot encrypt the file"
		}
		fileBytes := worker.chunk[:count]
		if count > 0 {
			problem = clientTransferReadFile(transfer, fileBytes, transfer.sealer.fileBytes)
			if len(problem) > 0 {
				crypto.zero_explicit(raw_data(fileBytes), count)
				return nil, problem
			}
		}
		sealedLength, sealErr := common.AttachmentSealer_next(
			&transfer.sealer,
			fileBytes,
			worker.sealScratch,
			worker.sealOutput,
		)
		crypto.zero_explicit(raw_data(worker.chunk), count)
		if sealErr != .None ||
		   transfer.pendingLength + sealedLength > len(transfer.pending) {
			return nil, "cannot encrypt the file"
		}
		copy(transfer.pending[transfer.pendingLength:], worker.sealOutput[:sealedLength])
		transfer.pendingLength += sealedLength
	}
	data = make([]u8, need)
	copy(data, transfer.pending[:need])
	copy(transfer.pending, transfer.pending[need:transfer.pendingLength])
	transfer.pendingLength -= need
	return data, ""
}

// Ready for an encrypted upload: the first one starts at 0; a resume (D9) must start at the
// first chunk still in flight (or at the next one when none is), whose sealed bytes are resent
// unchanged. Anything else cannot be resumed, since no chunk is ever sealed twice.
@(private = "file")
clientTransferResumeSealed :: proc(
	worker: ^ClientTransferWorker,
	transfer: ^ClientTransfer,
	offset: u64,
) {
	if transfer.nextSend == 0 && len(transfer.unacked) == 0 {
		if offset != 0 {
			clientTransferFail(worker, transfer, "the server reported bytes this upload never sent")
			return
		}
		sha2.init_256(&transfer.hash)
	}
	// The server may have stored chunks whose acks were lost with the session.
	for len(transfer.unacked) > 0 &&
	    transfer.unacked[0].offset + transfer.unacked[0].length <= offset {
		transfer.done += transfer.unacked[0].length
		delete(transfer.unacked[0].data)
		ordered_remove(&transfer.unacked, 0)
	}
	expected := transfer.nextSend
	if len(transfer.unacked) > 0 {
		expected = transfer.unacked[0].offset
	}
	if offset != expected || offset != transfer.done {
		clientTransferFail(
			worker,
			transfer,
			"an encrypted upload can only continue where the server stopped acknowledging it",
		)
		return
	}
	transfer.state = .Sending
	clientTransferEmit(worker, transfer, .Progress)
	for chunk in transfer.unacked {
		if !clientTransferSendChunk(worker, transfer, chunk) {
			clientTransferFail(worker, transfer, CONNECTION_LOST_MESSAGE)
			return
		}
	}
	clientTransferPumpUpload(worker, transfer)
}

// The checks a download for a message makes once every byte arrived (D2, D12): the whole
// stored blob's SHA-256 is the message's and, for an encrypted file, the last chunk was opened
// and every byte of the layout consumed. The hash says nothing about what was written, so the
// written size must be the file's too: an encrypted file is saved without its padding.
clientTransferDownloadChecks :: proc(transfer: ^ClientTransfer) -> bool {
	if transfer.expect.encrypted {
		opened := common.AttachmentOpener_finish(&transfer.opener, transfer.expect.sha256)
		return opened == .None && transfer.written == transfer.expect.fileSize
	}
	digest: common.AttachmentSHA256
	hash := transfer.hash
	sha2.final(&hash, digest[:])
	return digest == transfer.expect.sha256 && transfer.written == transfer.expect.storedSize
}

// Fails every transfer whose session is gone: the server ended its side with the session (an
// upload can be resumed with attach-resume once connected again).
@(private = "file")
clientTransferCheckSessions :: proc(worker: ^ClientTransferWorker) {
	active := false
	for transfer in worker.transfers {
		if transfer.state != .Finished {
			active = true
			break
		}
	}
	if !active {
		return
	}
	lost := make([dynamic]^ClientTransfer, context.temp_allocator)
	ClientNetworkWorker_lock(worker.network)
	for transfer in worker.transfers {
		if transfer.state == .Waiting || transfer.state == .Finished {
			continue
		}
		transport := clientTransferTransport(worker, transfer.serverID)
		if transport == nil ||
		   !ClientServerTransport_isConnected(transport) ||
		   transport.sessionGeneration != transfer.generation {
			append(&lost, transfer)
		}
	}
	ClientNetworkWorker_unlock(worker.network)
	for transfer in lost {
		clientTransferFail(worker, transfer, CONNECTION_LOST_MESSAGE)
	}
}

// Parses 32 hex characters into a blob ID.
attachmentBlobIDFromHex :: proc(text: string) -> (common.AttachmentBlobID, bool) {
	blobId: common.AttachmentBlobID
	if len(text) != 2 * common.ATTACHMENT_BLOB_ID_SIZE {
		return {}, false
	}
	ok := common.decodeHexIntoBuffer(text, blobId[:])
	return blobId, ok && common.attachmentBlobIDIsSet(blobId)
}

