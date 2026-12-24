package client

// Unit tests of the transfer worker (attachment_transfer.odin, #139) without a server. The
// harness runs the real worker thread, started as the client starts it, on an established
// transport whose far end is the test:
//
//   - Inbound: the test seals channel 5 packets with the server's half of the session and
//     encodes the control answers, and hands both to the procedures the network worker calls
//     (ClientServerTransport_receiveFilePacket, _receiveAttachmentControl), with the network
//     worker's lock held as there.
//   - Outbound: what the worker sends leaves through ENet to a second host on the loopback
//     interface, where the test opens it with the server's keys. So the worker needs no test
//     hook. ENet's own timeouts are switched off in practice (peer_timeout).
//
// Nothing here measures time. Waits end on a condition, with a limit so generous that only a
// hang reaches it, and "nothing more was sent" is checked after transferTestSettle, which knows
// that the worker handled everything it was given and that everything it sent has arrived.

import "../common"
import "core:crypto/sha2"
import "core:encoding/cbor"
import "core:encoding/endian"
import "core:fmt"
import "core:hash"
import "core:os"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "picture"
import "vendor:ENet"

@(private = "file")
SERVER_ID :: 411
@(private = "file")
CHUNK :: common.ATTACHMENT_CHUNK_BYTES
@(private = "file")
WINDOW :: common.ATTACHMENT_WINDOW_CHUNKS
@(private = "file")
WAIT_LIMIT :: 30 * time.Second
// Sent by the harness itself, unsealed, behind what the worker sent (transferTestSettle).
@(private = "file")
MARKER :: "transfer test marker"
// Never a blob of a test: resuming it only makes the worker answer.
@(private = "file")
UNKNOWN_BLOB :: common.AttachmentBlobID {
	0 ..< common.ATTACHMENT_BLOB_ID_SIZE = 0xEE,
}

// ── Harness ──────────────────────────────────────────────────────

@(private = "file")
TransferTestPacket :: struct {
	kind:   common.AttachmentPacketKind,
	blobId: common.AttachmentBlobID,
	offset: u64,
	data:   []u8, // owned
}

@(private = "file")
TransferTestHarness :: struct {
	config:       Config,
	network:      ^ClientNetworkWorker, // only its lock: no network thread runs
	transports:   [1]ClientServerTransport,
	server:       common.TransportState,
	serverHost:   ^ENet.Host,
	worker:       ^ClientTransferWorker,
	directory:    string,
	// What the worker sent and the test has not looked at yet: control messages in order
	// (payloads owned), and every channel 5 packet ever, with how many were taken.
	control:      [dynamic]common.Packet,
	packets:      [dynamic]TransferTestPacket,
	taken:        int,
	// Upload chunks received and not acknowledged: what the window limits.
	inFlight:     int,
	mostInFlight: int,
	markers:      [STARTUP_AUTH_CHANNEL_COUNT]int,
	events:       [dynamic]ClientTransferEvent,
	// Set while the worker is a client's: its chips get every event too (State_pollTransfers).
	composer:     ^State,
	lossAt:       TransferTestLossAt,
}

// What transferTestLoseSessionBeforeSend hands the worker, and how far it is.
@(private = "file")
TransferTestLossAt :: struct {
	kind:      common.AttachmentPacketKind,
	ready:     bool, // the server's Ready at offset instead of a packet of kind
	blobId:    common.AttachmentBlobID,
	offset:    u64,
	data:      []u8, // borrowed
	reconnect: bool,
	events:    int, // the worker's, since the call
	done:      bool, // atomic
}

@(private = "file")
transferTestStart :: proc() -> ^TransferTestHarness {
	h := new(TransferTestHarness)
	server := Server {
		id   = SERVER_ID,
		name = "Transfer Test",
		host = "localhost",
		port = common.DEFAULT_SERVER_PORT,
	}
	servers := make([dynamic]Server)
	append(&servers, server)
	h.config = testConfigWithServers(servers)
	ok: bool
	h.transports[0], h.server, ok = buildEstablishedTransportPair(server, h.config)
	assert(ok, "expected transport pair setup to succeed")
	transport := &h.transports[0]
	transport.connection.status = .Established
	transport.sessionGeneration = 1

	assert(clientEnsureENetInitialized(), "expected ENet to initialise")
	target := ENet.Address{}
	assert(ENet.address_set_host(&target, "127.0.0.1") == 0, "expected 127.0.0.1 to resolve")
	h.serverHost = ENet.host_create(&target, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	assert(h.serverHost != nil, "expected a loopback ENet host")
	target.port = h.serverHost.address.port
	transport.enetHost = ENet.host_create(nil, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	assert(transport.enetHost != nil, "expected a client ENet host")
	transport.enetPeer = ENet.host_connect(
		transport.enetHost,
		&target,
		STARTUP_AUTH_CHANNEL_COUNT,
		0,
	)
	assert(transport.enetPeer != nil, "expected the client to start connecting")
	NO_TIMEOUT_MS :: 60 * 60 * 1000
	ENet.peer_timeout(transport.enetPeer, 32, NO_TIMEOUT_MS, NO_TIMEOUT_MS)
	clientConnected, serverConnected := false, false
	start := time.tick_now()
	for !clientConnected || !serverConnected {
		event: ENet.Event
		for ENet.host_service(transport.enetHost, &event, 0) > 0 {
			clientConnected ||= event.type == .CONNECT
		}
		for ENet.host_service(h.serverHost, &event, 0) > 0 {
			if event.type == .CONNECT {
				serverConnected = true
				ENet.peer_timeout(event.peer, 32, NO_TIMEOUT_MS, NO_TIMEOUT_MS)
			}
		}
		assert(time.tick_since(start) < WAIT_LIMIT, "expected the loopback ENet connection")
		time.sleep(100 * time.Microsecond)
	}

	h.directory = strings.clone(configTestCreateTempDir("haychat_transfer_test"))
	h.network = new(ClientNetworkWorker)
	h.network.transports = h.transports[:]
	h.worker = ClientTransferWorker_start(h.network, h.transports[:])
	return h
}

@(private = "file")
transferTestStop :: proc(h: ^TransferTestHarness) {
	ClientTransferWorker_stop(h.worker)
	ClientServerTransport_deinit(&h.transports[0])
	common.TransportState_deinit(&h.server)
	ENet.host_destroy(h.serverHost)
	free(h.network)
	Config_deinit(&h.config)
	for packet in h.control {
		delete(packet.payload)
	}
	delete(h.control)
	for packet in h.packets {
		delete(packet.data)
	}
	delete(h.packets)
	for &event in h.events {
		ClientTransferEvent_deinit(&event)
	}
	delete(h.events)
	configTestRemovePathIfExists(h.directory)
	delete(h.directory)
	free(h)
}

// Takes one packet off the wire as the server would.
@(private = "file")
transferTestCapture :: proc(h: ^TransferTestHarness, channelID: u8, data: []u8) {
	if string(data) == MARKER {
		h.markers[channelID] += 1
		return
	}
	switch channelID {
	case STARTUP_AUTH_CHANNEL_CHAT:
		outer: common.Packet
		assert(cbor.unmarshal(data, &outer) == nil, "expected a control packet")
		defer delete(outer.payload)
		inner, ok := common.openPacketForSession(&h.server, outer)
		assert(ok, "expected the server to open the control packet")
		append(&h.control, inner)
	case STARTUP_AUTH_CHANNEL_FILE:
		plaintext := make([]u8, len(data))
		defer delete(plaintext)
		// The strict counter also shows that no packet was sealed out of order or twice.
		n, opened := common.openFilePacket(
			&h.server.fileReceive,
			h.server.sessionID,
			data,
			plaintext,
		)
		assert(opened == .Ok, fmt.tprintf("expected the file packet to open, got %v", opened))
		packet, decoded := common.decodeAttachmentPacket(plaintext[:n])
		assert(decoded == .Ok, fmt.tprintf("expected the packet to decode, got %v", decoded))
		append(
			&h.packets,
			TransferTestPacket {
				kind = packet.kind,
				blobId = packet.blobId,
				offset = packet.offset,
				data = slice.clone(packet.data),
			},
		)
		if packet.kind == .UploadChunk {
			h.inFlight += 1
			h.mostInFlight = max(h.mostInFlight, h.inFlight)
			assert(
				h.inFlight <= WINDOW,
				fmt.tprintf("expected at most %d chunks in flight, got %d", WINDOW, h.inFlight),
			)
		}
	case:
		assert(false, fmt.tprintf("expected nothing on channel %d", channelID))
	}
}

// Moves what is on the wire and in the worker's event queue to the harness.
@(private = "file")
transferTestPump :: proc(h: ^TransferTestHarness) {
	event: ENet.Event
	ClientNetworkWorker_lock(h.network)
	// Only acknowledgements come this way; servicing also sends what ENet still holds back.
	for ENet.host_service(h.transports[0].enetHost, &event, 0) > 0 {
		assert(event.type != .DISCONNECT, "expected the loopback connection to last")
	}
	ClientNetworkWorker_unlock(h.network)
	received := false
	for ENet.host_service(h.serverHost, &event, 0) > 0 {
		assert(event.type != .DISCONNECT, "expected the loopback connection to last")
		if event.type == .RECEIVE {
			received = true
			transferTestCapture(h, event.channelID, event.packet.data[:event.packet.dataLength])
			ENet.packet_destroy(event.packet)
		}
	}
	for {
		transferEvent: ClientTransferEvent
		ok: bool
		if h.composer != nil {
			transferEvent, ok = State_popTransferEvent(h.composer)
		} else {
			transferEvent, ok = ClientTransferWorker_popEvent(h.worker)
		}
		if !ok {
			break
		}
		if h.composer != nil {
			State_attachmentUITransferEvent(h.composer, &transferEvent)
		}
		received = true
		append(&h.events, transferEvent)
	}
	if !received {
		time.sleep(100 * time.Microsecond)
	}
}

// Waits for transfer id's first event of kind and hands it to the caller (deinit it).
@(private = "file")
transferTestWaitEvent :: proc(
	h: ^TransferTestHarness,
	id: int,
	kind: ClientTransferEventKind,
	loc := #caller_location,
) -> ClientTransferEvent {
	start := time.tick_now()
	for {
		for event, index in h.events {
			if event.id == id && event.kind == kind {
				ordered_remove(&h.events, index)
				return event
			}
			// A failure nobody waits for would otherwise look like a hang.
			assert(
				event.id != id || event.kind == .Progress,
				fmt.tprintf("expected %v, got %v: %s", kind, event.kind, event.message),
				loc,
			)
		}
		assert(time.tick_since(start) < WAIT_LIMIT, fmt.tprintf("expected a %v event", kind), loc)
		transferTestPump(h)
	}
}

// Checks what transfer id's Error event says. What it is an answer to was queued before the call,
// so a transfer that goes on is noticed at once.
@(private = "file")
transferTestExpectError :: proc(
	h: ^TransferTestHarness,
	id: int,
	message: string,
	loc := #caller_location,
) {
	transferTestCatchUp(h, loc)
	assert(
		transferTestHasEvent(h, id, .Error) || transferTestHasEvent(h, id, .Done),
		fmt.tprintf("expected the error %q, but the transfer goes on", message),
		loc,
	)
	event := transferTestWaitEvent(h, id, .Error, loc)
	defer ClientTransferEvent_deinit(&event)
	assert(
		event.message == message,
		fmt.tprintf("expected the error %q, got %q", message, event.message),
		loc,
	)
}

@(private = "file")
transferTestHasEvent :: proc(
	h: ^TransferTestHarness,
	id: int,
	kind: ClientTransferEventKind,
) -> bool {
	for event in h.events {
		if event.id == id && event.kind == kind {
			return true
		}
	}
	return false
}

// Returns once the worker has handled everything it was given before the call, connected or not.
//
// The worker takes its commands and its inbound queue in one pass, commands first. The answer to
// one command therefore says that a pass took what was queued before it, and the answer to a
// second one that this pass is over.
@(private = "file")
transferTestCatchUp :: proc(h: ^TransferTestHarness, loc := #caller_location) {
	for _ in 0 ..< 2 {
		id := ClientTransferWorker_resume(h.worker, SERVER_ID, UNKNOWN_BLOB)
		event := transferTestWaitEvent(h, id, .Error, loc)
		ClientTransferEvent_deinit(&event)
	}
}

// Returns once the worker has caught up and everything it sent has arrived. The markers follow the
// worker's own packets on the same channels, which ENet delivers in order.
@(private = "file")
transferTestSettle :: proc(h: ^TransferTestHarness, loc := #caller_location) {
	transferTestCatchUp(h, loc)
	wanted := h.markers
	marker := MARKER
	for channelID in ([?]u8{STARTUP_AUTH_CHANNEL_CHAT, STARTUP_AUTH_CHANNEL_FILE}) {
		wanted[channelID] += 1
		ClientNetworkWorker_lock(h.network)
		sent := ClientServerTransport_sendReliable(
			&h.transports[0],
			channelID,
			transmute([]u8)marker,
		)
		ClientNetworkWorker_unlock(h.network)
		assert(sent, "expected the marker to send", loc)
	}
	start := time.tick_now()
	for h.markers != wanted {
		assert(time.tick_since(start) < WAIT_LIMIT, "expected the markers to arrive", loc)
		transferTestPump(h)
	}
}

// The next control message the worker sent, which must be of messageType, decoded.
@(private = "file")
transferTestTakeControl :: proc(
	h: ^TransferTestHarness,
	messageType: common.MessageType,
	$Payload: typeid,
	loc := #caller_location,
) -> Payload {
	start := time.tick_now()
	for len(h.control) == 0 {
		assert(
			time.tick_since(start) < WAIT_LIMIT,
			fmt.tprintf("expected the worker to send %v", messageType),
			loc,
		)
		transferTestPump(h)
	}
	packet := h.control[0]
	ordered_remove(&h.control, 0)
	defer delete(packet.payload)
	assert(
		packet.messageType == messageType,
		fmt.tprintf("expected %v, got %v", messageType, packet.messageType),
		loc,
	)
	payload: Payload
	assert(
		cbor.unmarshal(packet.payload, &payload, temp_allocator = context.allocator) == nil,
		fmt.tprintf("expected %v to decode", messageType),
		loc,
	)
	return payload
}

// The next channel 5 packet the worker sent, which must be of kind for blobId (borrowed).
@(private = "file")
transferTestTakePacket :: proc(
	h: ^TransferTestHarness,
	kind: common.AttachmentPacketKind,
	blobId: common.AttachmentBlobID,
	loc := #caller_location,
) -> TransferTestPacket {
	start := time.tick_now()
	for h.taken == len(h.packets) {
		assert(time.tick_since(start) < WAIT_LIMIT, fmt.tprintf("expected a %v", kind), loc)
		transferTestPump(h)
	}
	packet := h.packets[h.taken]
	h.taken += 1
	assert(
		packet.kind == kind && packet.blobId == blobId,
		fmt.tprintf("expected a %v, got %v at %d", kind, packet.kind, packet.offset),
		loc,
	)
	return packet
}

// The worker sent nothing the test has not taken, and will not before it hears more.
@(private = "file")
transferTestExpectQuiet :: proc(h: ^TransferTestHarness, loc := #caller_location) {
	transferTestSettle(h, loc)
	if len(h.control) > 0 {
		assert(false, fmt.tprintf("expected no message, got %v", h.control[0].messageType), loc)
	}
	if h.taken < len(h.packets) {
		packet := h.packets[h.taken]
		assert(
			false,
			fmt.tprintf("expected no packet, got %v at %d", packet.kind, packet.offset),
			loc,
		)
	}
}

// Hands the worker one of the server's control answers.
@(private = "file")
transferTestAnswer :: proc(
	h: ^TransferTestHarness,
	messageType: common.MessageType,
	payload: any,
) {
	packet, ok := common.buildPacket(messageType, payload)
	assert(ok, "expected the answer to encode")
	defer delete(packet.payload)
	ClientNetworkWorker_lock(h.network)
	defer ClientNetworkWorker_unlock(h.network)
	ClientServerTransport_receiveAttachmentControl(&h.transports[0], packet)
}

// Hands the worker one channel 5 packet, sealed by the server.
@(private = "file")
transferTestSendPacket :: proc(
	h: ^TransferTestHarness,
	kind: common.AttachmentPacketKind,
	blobId: common.AttachmentBlobID,
	offset: u64,
	data: []u8 = nil,
) {
	plaintext := make([]u8, common.ATTACHMENT_PACKET_MAX_SIZE)
	defer delete(plaintext)
	sealed := make([]u8, common.ATTACHMENT_SEALED_PACKET_MAX_SIZE)
	defer delete(sealed)
	packet := common.AttachmentPacket {
		kind   = kind,
		blobId = blobId,
		offset = offset,
		data   = data,
	}
	n, encoded := common.encodeAttachmentPacket(packet, plaintext)
	assert(encoded, "expected the packet to encode")
	length, sealOK := common.sealFilePacket(
		&h.server.fileSend,
		h.server.sessionID,
		plaintext[:n],
		sealed,
	)
	assert(sealOK, "expected the packet to seal")
	if kind == .UploadAck {
		h.inFlight -= 1
	}
	ClientNetworkWorker_lock(h.network)
	defer ClientNetworkWorker_unlock(h.network)
	assert(
		ClientServerTransport_receiveFilePacket(&h.transports[0], sealed[:length]),
		"expected the client to accept the packet",
	)
}

// The session ends and a new one with keys of its own is up before the worker looks again, as
// after a quick reconnect: only sessionGeneration tells.
@(private = "file")
transferTestReconnect :: proc(h: ^TransferTestHarness) {
	// What the old session sent must be opened with its keys.
	transferTestSettle(h)
	transferTestNewSession(h)
}

// A new session with keys of its own, whatever became of the old one.
@(private = "file")
transferTestNewSession :: proc(h: ^TransferTestHarness) {
	fresh, server, ok := buildEstablishedTransportPair(h.config.servers[0], h.config)
	assert(ok, "expected transport pair setup to succeed")
	transport := &h.transports[0]
	ClientNetworkWorker_lock(h.network)
	common.TransportState_deinit(&transport.transport)
	transport.transport = fresh.transport
	transport.sessionID = fresh.sessionID
	transport.sessionGeneration += 1
	transport.connection.status = .Established
	ClientNetworkWorker_unlock(h.network)
	fresh.transport = {}
	ClientServerTransport_deinit(&fresh)
	common.TransportState_deinit(&h.server)
	h.server = server
	h.inFlight = 0
}

@(private = "file")
transferTestDisconnect :: proc(h: ^TransferTestHarness) {
	ClientNetworkWorker_lock(h.network)
	h.transports[0].connection.status = .Disconnected
	ClientNetworkWorker_unlock(h.network)
}

// Hands the worker a packet of the server's and ends the session (with a new one up at once, if
// reconnect) after the worker took the packet and before it sends what follows from it: the send
// notices the loss, and not the worker's own look at its sessions, which ends every pass.
//
// The worker reports an event before it goes on, and the network worker's onEventQueued runs in
// that moment, on the worker's thread. The first event, an unknown resume's refusal, is in the
// pass before: what is queued there is all taken by the next pass. That one handles commands
// first, so a second refusal is the moment between taking the packet and handling it. The hook is
// taken off in that moment, on the thread that reads it, so later events of the test run without.
@(private = "file")
transferTestLoseSessionBeforeSend :: proc(
	h: ^TransferTestHarness,
	kind: common.AttachmentPacketKind,
	blobId: common.AttachmentBlobID,
	offset: u64,
	data: []u8 = nil,
	reconnect := false,
	ready := false,
) {
	transferTestSettle(h)
	h.lossAt = {
		kind      = kind,
		ready     = ready,
		blobId    = blobId,
		offset    = offset,
		data      = data,
		reconnect = reconnect,
	}
	h.network.onEventQueuedData = h
	h.network.onEventQueued = proc(userdata: rawptr) {
		h := cast(^TransferTestHarness)userdata
		loss := &h.lossAt
		loss.events += 1
		switch loss.events {
		case 1:
			if loss.ready {
				transferTestReady(h, loss.blobId, loss.offset)
			} else {
				transferTestSendPacket(h, loss.kind, loss.blobId, loss.offset, loss.data)
			}
			_ = ClientTransferWorker_resume(h.worker, SERVER_ID, UNKNOWN_BLOB)
		case 2:
			if loss.reconnect {
				transferTestNewSession(h)
			} else {
				transferTestDisconnect(h)
			}
			h.network.onEventQueued = nil
			h.network.onEventQueuedData = nil
			sync.atomic_store(&loss.done, true)
		}
	}
	_ = ClientTransferWorker_resume(h.worker, SERVER_ID, UNKNOWN_BLOB)
	// The harness is the worker's thread's until then.
	start := time.tick_now()
	for !sync.atomic_load(&h.lossAt.done) {
		assert(time.tick_since(start) < WAIT_LIMIT, "expected the worker to take the packet")
		time.sleep(100 * time.Microsecond)
	}
}

// ── Files and blobs ──────────────────────────────────────────────

@(private = "file")
transferTestBlob :: proc(tag: u8) -> common.AttachmentBlobID {
	blobId: common.AttachmentBlobID
	blobId[0] = tag
	blobId[common.ATTACHMENT_BLOB_ID_SIZE - 1] = 1
	return blobId
}

// Bytes that repeat nowhere a chunk could be mixed up with another (owned).
@(private = "file")
transferTestContent :: proc(size: int, seed: u64) -> []u8 {
	content := make([]u8, size)
	random := seed
	for index in 0 ..< size {
		content[index] = u8(voiceNextRandom(&random))
	}
	return content
}

@(private = "file")
transferTestPath :: proc(h: ^TransferTestHarness, name: string) -> string {
	return fmt.tprintf("%s/%s", h.directory, name)
}

@(private = "file")
transferTestWriteFile :: proc(path: string, content: []u8) {
	assert(os.write_entire_file_from_bytes(path, content) == nil, "expected a file written")
}

// Whether path holds exactly content.
@(private = "file")
transferTestFileIs :: proc(path: string, content: []u8) -> bool {
	data, err := os.read_entire_file(path, context.allocator)
	defer delete(data)
	return err == nil && slice.equal(data, content)
}

@(private = "file")
transferTestExpectNoFile :: proc(path: string, loc := #caller_location) {
	part := fmt.tprintf("%s.part", path)
	assert(!os.exists(part), fmt.tprintf("expected no part file %s", part), loc)
	assert(!os.exists(path), fmt.tprintf("expected no file %s", path), loc)
}

@(private = "file")
transferTestHash :: proc(data: []u8) -> common.AttachmentSHA256 {
	digest: common.AttachmentSHA256
	ctx: sha2.Context_256
	sha2.init_256(&ctx)
	sha2.update(&ctx, data)
	sha2.final(&ctx, digest[:])
	return digest
}

@(private = "file")
transferTestFileKey :: proc(seed: u8) -> common.AttachmentFileKey {
	key: common.AttachmentFileKey
	for index in 0 ..< len(key) {
		key[index] = seed + u8(index)
	}
	return key
}

// The stored blob of an encrypted file (owned), sealed here and not by the worker.
@(private = "file")
transferTestSealBlob :: proc(key: common.AttachmentFileKey, content: []u8) -> []u8 {
	sealer, initErr := common.AttachmentSealer_init(key, u64(len(content)))
	assert(initErr == .None, "expected the sealer to start")
	defer common.AttachmentSealer_wipe(&sealer)
	stored := make([dynamic]u8, 0, int(sealer.layout.storedSize))
	scratch := make([]u8, common.ATTACHMENT_E2EE_CHUNK_BYTES)
	defer delete(scratch)
	output := make([]u8, common.ATTACHMENT_E2EE_SEAL_OUTPUT_MAX)
	defer delete(output)
	position := 0
	for {
		count, done := common.AttachmentSealer_nextFileBytes(&sealer)
		if done {
			break
		}
		n, sealErr := common.AttachmentSealer_next(
			&sealer,
			content[position:position + count],
			scratch,
			output,
		)
		assert(sealErr == .None, "expected the chunk to seal")
		append(&stored, ..output[:n])
		position += count
	}
	return stored[:]
}

// Opens a stored blob without the worker; the result is owned.
@(private = "file")
transferTestOpenBlob :: proc(
	key: common.AttachmentFileKey,
	fileSize: int,
	stored: []u8,
	loc := #caller_location,
) -> []u8 {
	buffer := make([]u8, common.ATTACHMENT_E2EE_SEALED_CHUNK_MAX)
	defer delete(buffer)
	output := make([]u8, common.ATTACHMENT_E2EE_CHUNK_BYTES)
	defer delete(output)
	opener, initErr := common.AttachmentOpener_init(
		key,
		u64(fileSize),
		u64(len(stored)),
		buffer,
	)
	assert(initErr == .None, fmt.tprintf("expected the blob's layout, got %v", initErr), loc)
	defer common.AttachmentOpener_wipe(&opener)
	content := make([dynamic]u8, 0, fileSize)
	remaining := stored
	for len(remaining) > 0 {
		consumed, produced, openErr := common.AttachmentOpener_feed(&opener, remaining, output)
		assert(openErr == .None, fmt.tprintf("expected the blob to open, got %v", openErr), loc)
		append(&content, ..output[:produced])
		remaining = remaining[consumed:]
	}
	finishErr := common.AttachmentOpener_finish(&opener, transferTestHash(stored))
	assert(finishErr == .None, fmt.tprintf("expected the whole blob, got %v", finishErr), loc)
	return content[:]
}

// ── The server's side of whole transfers ─────────────────────────

// Starts an upload and answers its begin with Ready. Returns its ID and the size it announced.
@(private = "file")
transferTestBeginUpload :: proc(
	h: ^TransferTestHarness,
	path: string,
	blobId: common.AttachmentBlobID,
	encrypted: bool,
	loc := #caller_location,
) -> (
	id: int,
	size: u64,
) {
	id = ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, encrypted)
	begin := transferTestTakeControl(
		h,
		.ClientAttachmentUploadBegin,
		common.ClientAttachmentUploadBeginPayload,
		loc,
	)
	assert(
		begin.requestId != 0 &&
		begin.roomId == 5 &&
		begin.recipientUserId == 0 &&
		begin.encrypted == encrypted,
		fmt.tprintf("expected a begin for room 5, got %v", begin),
		loc,
	)
	transferTestReady(h, blobId, 0, begin.requestId)
	return id, begin.size
}

@(private = "file")
transferTestReady :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	received: u64,
	requestId: u32 = 0,
) {
	transferTestAnswer(
		h,
		.ServerAttachmentUploadReady,
		common.ServerAttachmentUploadReadyPayload {
			requestId = requestId,
			blobId = blobId,
			received = received,
			chunkBytes = CHUNK,
			windowChunks = WINDOW,
		},
	)
}

// Takes the next upload chunk, which must continue stored, and stores it; not acknowledged yet.
@(private = "file")
transferTestStoreChunk :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	stored: ^[dynamic]u8,
	loc := #caller_location,
) {
	packet := transferTestTakePacket(h, .UploadChunk, blobId, loc)
	assert(
		packet.offset == u64(len(stored)),
		fmt.tprintf("expected the chunk at %d, got %d", len(stored), packet.offset),
		loc,
	)
	append(stored, ..packet.data)
}

// Stores and acknowledges the rest of an upload, checks its finish, and answers it.
@(private = "file")
transferTestCompleteUpload :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	stored: ^[dynamic]u8,
	size: u64,
	loc := #caller_location,
) {
	for u64(len(stored)) < size {
		offset := u64(len(stored))
		transferTestStoreChunk(h, blobId, stored, loc)
		assert(len(h.control) == 0, "expected no finish before the last acknowledgement", loc)
		transferTestSendPacket(h, .UploadAck, blobId, offset)
	}
	assert(u64(len(stored)) == size, "expected no byte past the announced size", loc)
	finish := transferTestTakeControl(
		h,
		.ClientAttachmentUploadFinish,
		common.ClientAttachmentUploadFinishPayload,
		loc,
	)
	digest := transferTestHash(stored[:])
	assert(
		finish.blobId == blobId && finish.sha256 == digest,
		"expected the finish to name the blob and the hash of the stored bytes",
		loc,
	)
	transferTestAnswer(
		h,
		.ServerAttachmentUploadDone,
		common.ServerAttachmentUploadDonePayload{blobId = blobId, size = size, sha256 = digest},
	)
}

// Takes the worker's request for a download of blobId.
@(private = "file")
transferTestTakeDownload :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	loc := #caller_location,
) {
	request := transferTestTakeControl(
		h,
		.ClientAttachmentDownload,
		common.ClientAttachmentDownloadPayload,
		loc,
	)
	assert(
		request.blobId == blobId && request.offset == 0,
		fmt.tprintf("expected the whole blob asked for, got %v", request),
		loc,
	)
}

// Takes a download's request and answers it with DownloadBegin.
@(private = "file")
transferTestBeginDownload :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	size: u64,
	offset := u64(0),
	loc := #caller_location,
) {
	transferTestTakeDownload(h, blobId, loc)
	transferTestAnswer(
		h,
		.ServerAttachmentDownloadBegin,
		common.ServerAttachmentDownloadBeginPayload {
			blobId = blobId,
			size = size,
			offset = offset,
		},
	)
}

// Sends stored[offset:] in pieces of at most pieceBytes, each acknowledged before the next.
@(private = "file")
transferTestServeDownload :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	stored: []u8,
	offset := 0,
	pieceBytes := CHUNK,
	loc := #caller_location,
) {
	position := offset
	for position < len(stored) {
		piece := stored[position:min(position + pieceBytes, len(stored))]
		transferTestSendPacket(h, .DownloadChunk, blobId, u64(position), piece)
		ack := transferTestTakePacket(h, .DownloadAck, blobId, loc)
		assert(
			ack.offset == u64(position),
			fmt.tprintf("expected chunk %d acknowledged, got %d", position, ack.offset),
			loc,
		)
		position += len(piece)
	}
}

// ── Uploads ──────────────────────────────────────────────────────

// Eight chunks go out and no ninth until one is acknowledged; every acknowledgement lets exactly
// one more go, and the finish waits for the last one.
@(test)
testTransferUploadKeepsTheWindow :: proc(t: ^testing.T) {
	_ = t
	for encrypted in ([?]bool{false, true}) {
		h := transferTestStart()
		defer transferTestStop(h)
		content := transferTestContent(11 * CHUNK + 100, 1)
		defer delete(content)
		path := transferTestPath(h, "window.bin")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(1)
		id, size := transferTestBeginUpload(h, path, blobId, encrypted)
		chunks := int((size + CHUNK - 1) / CHUNK)
		assert(chunks == 12, fmt.tprintf("expected twelve chunks, got %d", chunks))

		stored := make([dynamic]u8, 0, int(size))
		defer delete(stored)
		transferTestSettle(h)
		assert(
			len(h.packets) == WINDOW,
			fmt.tprintf("expected %d chunks before any ack, got %d", WINDOW, len(h.packets)),
		)
		for acknowledged in 0 ..< chunks {
			offset := u64(len(stored))
			transferTestStoreChunk(h, blobId, &stored)
			assert(len(h.control) == 0, "expected no finish before the last acknowledgement")
			transferTestSendPacket(h, .UploadAck, blobId, offset)
			transferTestSettle(h)
			sent := min(acknowledged + 1 + WINDOW, chunks)
			assert(
				len(h.packets) == sent,
				fmt.tprintf(
					"expected %d chunks after %d acks, got %d",
					sent,
					acknowledged + 1,
					len(h.packets),
				),
			)
		}
		assert(h.mostInFlight == WINDOW, "expected the whole window used")
		transferTestCompleteUpload(h, blobId, &stored, size)
		done := transferTestWaitEvent(h, id, .Done)
		defer ClientTransferEvent_deinit(&done)
		assert(
			done.bytes == size &&
			done.total == size &&
			done.fileSize == u64(len(content)) &&
			done.sha256 == transferTestHash(stored[:]),
			fmt.tprintf("expected the finished upload reported, got %v", done),
		)
		transferTestExpectQuiet(h)
	}
}

// The server acknowledges chunks in order; anything else ends the upload.
@(test)
testTransferUploadRefusesAnUnexpectedAck :: proc(t: ^testing.T) {
	_ = t
	for offset in ([?]u64{CHUNK, 1}) {
		h := transferTestStart()
		defer transferTestStop(h)
		content := transferTestContent(3 * CHUNK, 2)
		defer delete(content)
		path := transferTestPath(h, "ack.bin")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(2)
		id, _ := transferTestBeginUpload(h, path, blobId, false)
		transferTestSettle(h)
		transferTestSendPacket(h, .UploadAck, blobId, offset)
		transferTestExpectError(h, id, "the server acknowledged an unexpected chunk")
	}
}

// The upload is done only when the server stored the bytes that were sent.
@(test)
testTransferUploadChecksWhatTheServerStored :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(100, 3)
	defer delete(content)
	path := transferTestPath(h, "stored.bin")
	transferTestWriteFile(path, content)
	digest := transferTestHash(content)
	otherDigest := digest
	otherDigest[31] ~= 1
	Answer :: struct {
		size:   u64,
		sha256: common.AttachmentSHA256,
	}
	for answer, index in ([?]Answer{{100, otherDigest}, {99, digest}}) {
		blobId := transferTestBlob(u8(10 + index))
		id, size := transferTestBeginUpload(h, path, blobId, false)
		assert(size == 100, "expected the file's size announced")
		_ = transferTestTakePacket(h, .UploadChunk, blobId)
		transferTestSendPacket(h, .UploadAck, blobId, 0)
		_ = transferTestTakeControl(
			h,
			.ClientAttachmentUploadFinish,
			common.ClientAttachmentUploadFinishPayload,
		)
		transferTestAnswer(
			h,
			.ServerAttachmentUploadDone,
			common.ServerAttachmentUploadDonePayload {
				blobId = blobId,
				size = answer.size,
				sha256 = answer.sha256,
			},
		)
		transferTestExpectError(h, id, "the server stored different bytes")
		transferTestSettle(h)
		assert(!transferTestHasEvent(h, id, .Done), "expected no Done for different bytes")
	}
}

@(private = "file")
UNKNOWN_UPLOAD_MESSAGE ::
	"unknown upload: only an upload this process started can be resumed"

// ── Resume ───────────────────────────────────────────────────────

// After a reconnect an upload goes on at the offset the server names, whatever this client had
// heard acknowledged: ahead of it (the acknowledgements were lost), behind it, at the start or
// at the end. The finish still carries the whole file's hash.
@(test)
testTransferResumeContinuesWhereTheServerSays :: proc(t: ^testing.T) {
	_ = t
	content := transferTestContent(12 * CHUNK + 7, 4)
	defer delete(content)
	size := u64(len(content))
	for received in ([?]u64{5 * CHUNK, 3 * CHUNK, 2 * CHUNK, 0, size}) {
		h := transferTestStart()
		defer transferTestStop(h)
		path := transferTestPath(h, "resume.bin")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(3)
		first, _ := transferTestBeginUpload(h, path, blobId, false)
		stored := make([dynamic]u8, 0, len(content))
		defer delete(stored)
		for index in 0 ..< 3 {
			transferTestStoreChunk(h, blobId, &stored)
			transferTestSendPacket(h, .UploadAck, blobId, u64(index) * CHUNK)
		}
		transferTestReconnect(h)
		lost := transferTestWaitEvent(h, first, .Error)
		defer ClientTransferEvent_deinit(&lost)
		assert(
			lost.message == "connection lost" && lost.bytes == 3 * CHUNK,
			fmt.tprintf("expected the upload stopped after three acks, got %v", lost),
		)

		h.taken = len(h.packets)
		second := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		resume := transferTestTakeControl(
			h,
			.ClientAttachmentUploadResume,
			common.ClientAttachmentUploadResumePayload,
		)
		assert(resume.blobId == blobId, "expected the blob resumed")
		transferTestExpectQuiet(h)
		transferTestReady(h, blobId, received)
		progress := transferTestWaitEvent(h, second, .Progress)
		defer ClientTransferEvent_deinit(&progress)
		assert(
			progress.bytes == received,
			fmt.tprintf("expected to go on at %d, got %d", received, progress.bytes),
		)
		transferTestSettle(h)
		sent := len(h.packets) - h.taken
		left := int((size - received + CHUNK - 1) / CHUNK)
		assert(
			sent == min(left, WINDOW),
			fmt.tprintf("expected a new window of %d chunks, got %d", min(left, WINDOW), sent),
		)
		clear(&stored)
		append(&stored, ..content[:received])
		transferTestCompleteUpload(h, blobId, &stored, size)
		done := transferTestWaitEvent(h, second, .Done)
		defer ClientTransferEvent_deinit(&done)
		assert(slice.equal(stored[:], content), "expected the whole file stored")
		assert(done.sha256 == transferTestHash(content), "expected the file's hash reported")
	}
}

// A resume is refused for an upload that is not stopped, unknown, or whose server claims more
// than the file has; without a session it fails and can be tried again.
@(test)
testTransferResumeRefusals :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 5)
	defer delete(content)
	path := transferTestPath(h, "refused.bin")
	transferTestWriteFile(path, content)
	blobId := transferTestBlob(4)
	first, size := transferTestBeginUpload(h, path, blobId, false)
	transferTestSettle(h)
	running := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
	transferTestExpectError(h, running, "the upload is not stopped")
	unknown := ClientTransferWorker_resume(h.worker, SERVER_ID, transferTestBlob(99))
	transferTestExpectError(h, unknown, UNKNOWN_UPLOAD_MESSAGE)

	h.taken = len(h.packets)
	transferTestDisconnect(h)
	transferTestExpectError(h, first, "connection lost")
	offline := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
	transferTestExpectError(h, offline, NOT_CONNECTED_MESSAGE)

	transferTestReconnect(h)
	over := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
	_ = transferTestTakeControl(
		h,
		.ClientAttachmentUploadResume,
		common.ClientAttachmentUploadResumePayload,
	)
	transferTestReady(h, blobId, size + 1)
	transferTestExpectError(h, over, "the server reported more bytes than the file has")
	transferTestExpectQuiet(h)
}

// A resume whose file is gone fails under its own ID, which is the one its caller waits for, and
// the upload can still be resumed once the file is back.
@(test)
testTransferResumeWithoutTheFileCanBeTriedAgain :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 20)
	defer delete(content)
	path := transferTestPath(h, "moved.bin")
	transferTestWriteFile(path, content)
	blobId := transferTestBlob(8)
	first, size := transferTestBeginUpload(h, path, blobId, false)
	transferTestReconnect(h)
	transferTestExpectError(h, first, "connection lost")
	h.taken = len(h.packets)

	assert(os.remove(path) == nil, "expected the file removed")
	missing := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
	transferTestExpectError(h, missing, "cannot open the file again")
	transferTestExpectQuiet(h)

	transferTestWriteFile(path, content)
	again := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
	_ = transferTestTakeControl(
		h,
		.ClientAttachmentUploadResume,
		common.ClientAttachmentUploadResumePayload,
	)
	transferTestReady(h, blobId, 0)
	stored := make([dynamic]u8, 0, len(content))
	defer delete(stored)
	transferTestCompleteUpload(h, blobId, &stored, size)
	done := transferTestWaitEvent(h, again, .Done)
	ClientTransferEvent_deinit(&done)
}

// Who notices a lost session first: the worker's look at its sessions while it has nothing to do,
// or a send that no longer goes out, with the session gone or a later one up already.
@(private = "file")
TransferTestNoticed :: enum {
	AtRest,
	BySend,
	BySendAfterReconnect,
}

@(private = "file")
transferTestLoseSession :: proc(
	h: ^TransferTestHarness,
	noticed: TransferTestNoticed,
	kind: common.AttachmentPacketKind,
	blobId: common.AttachmentBlobID,
	offset: u64,
	data: []u8 = nil,
) {
	switch noticed {
	case .AtRest:
		transferTestSendPacket(h, kind, blobId, offset, data)
		transferTestSettle(h)
		transferTestDisconnect(h)
	case .BySend:
		transferTestLoseSessionBeforeSend(h, kind, blobId, offset, data)
	case .BySendAfterReconnect:
		transferTestLoseSessionBeforeSend(h, kind, blobId, offset, data, reconnect = true)
	}
}

// A lost session ends an upload for one reason whoever notices it first, in the middle and before
// its finish, and the upload goes on after it: nothing of the resume depends on it either.
@(test)
testTransferLostUploadHasOneReason :: proc(t: ^testing.T) {
	_ = t
	Case :: struct {
		noticed:   TransferTestNoticed,
		encrypted: bool,
		finish:    bool, // the last acknowledgement came, else more chunks than the window are left
	}
	cases := make([dynamic]Case, context.temp_allocator)
	for noticed in TransferTestNoticed {
		for encrypted in ([?]bool{false, true}) {
			append(&cases, Case{noticed, encrypted, false}, Case{noticed, encrypted, true})
		}
	}
	for test in cases {
		h := transferTestStart()
		defer transferTestStop(h)
		content := transferTestContent(test.finish ? 2 * CHUNK : (WINDOW + 3) * CHUNK, 7)
		defer delete(content)
		path := transferTestPath(h, "lost.bin")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(9)
		first, size := transferTestBeginUpload(h, path, blobId, test.encrypted)
		stored := make([dynamic]u8, 0, int(size))
		defer delete(stored)
		wanted := test.finish ? size : 2 * CHUNK
		offset := u64(0)
		for {
			offset = u64(len(stored))
			transferTestStoreChunk(h, blobId, &stored)
			if u64(len(stored)) >= wanted {
				break
			}
			transferTestSendPacket(h, .UploadAck, blobId, offset)
		}
		transferTestLoseSession(h, test.noticed, .UploadAck, blobId, offset)
		lost := transferTestWaitEvent(h, first, .Error)
		defer ClientTransferEvent_deinit(&lost)
		assert(
			lost.message == CONNECTION_LOST_MESSAGE && lost.bytes == u64(len(stored)),
			fmt.tprintf("expected the connection lost at %d in %v: %v", len(stored), test, lost),
		)
		if test.noticed == .AtRest && test.finish {
			// It went out before the session ended, and its answer was lost.
			_ = transferTestTakeControl(
				h,
				.ClientAttachmentUploadFinish,
				common.ClientAttachmentUploadFinishPayload,
			)
		}
		if test.noticed != .BySendAfterReconnect {
			transferTestNewSession(h)
		}
		// Nothing of the old session's upload reaches the new one before the resume.
		h.taken = len(h.packets)
		transferTestExpectQuiet(h)

		again := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		transferTestTakeResume(h, blobId)
		transferTestReady(h, blobId, u64(len(stored)))
		transferTestCompleteUpload(h, blobId, &stored, size)
		done := transferTestWaitEvent(h, again, .Done)
		defer ClientTransferEvent_deinit(&done)
		if test.encrypted {
			opened := transferTestOpenBlob(done.key, len(content), stored[:])
			defer delete(opened)
			assert(slice.equal(opened, content), fmt.tprintf("expected the file in %v", test))
		} else {
			assert(slice.equal(stored[:], content), fmt.tprintf("expected the file in %v", test))
		}
	}
}

// A resume whose session is lost before its first chunks go out can be resumed again.
@(test)
testTransferLostResumeCanBeResumed :: proc(t: ^testing.T) {
	_ = t
	content := transferTestContent((WINDOW + 3) * CHUNK, 9)
	defer delete(content)
	for encrypted in ([?]bool{false, true}) {
		h := transferTestStart()
		defer transferTestStop(h)
		path := transferTestPath(h, "lost-resume.bin")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(11)
		first, size := transferTestBeginUpload(h, path, blobId, encrypted)
		stored := make([dynamic]u8, 0, int(size))
		defer delete(stored)
		transferTestStoreChunk(h, blobId, &stored)
		transferTestSendPacket(h, .UploadAck, blobId, 0)
		transferTestReconnect(h)
		transferTestExpectError(h, first, CONNECTION_LOST_MESSAGE)
		h.taken = len(h.packets)

		second := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		transferTestTakeResume(h, blobId)
		transferTestLoseSessionBeforeSend(h, {}, blobId, CHUNK, reconnect = true, ready = true)
		transferTestExpectError(h, second, CONNECTION_LOST_MESSAGE)
		transferTestExpectQuiet(h)

		third := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		transferTestTakeResume(h, blobId)
		transferTestReady(h, blobId, CHUNK)
		transferTestCompleteUpload(h, blobId, &stored, size)
		done := transferTestWaitEvent(h, third, .Done)
		defer ClientTransferEvent_deinit(&done)
		if encrypted {
			opened := transferTestOpenBlob(done.key, len(content), stored[:])
			defer delete(opened)
			assert(slice.equal(opened, content), "expected the encrypted file")
		} else {
			assert(slice.equal(stored[:], content), "expected the file")
		}
	}
}

// The same reason for a download, whose part file goes and which starts again.
@(test)
testTransferLostDownloadHasOneReason :: proc(t: ^testing.T) {
	_ = t
	content := transferTestContent(3 * CHUNK, 8)
	defer delete(content)
	for noticed in TransferTestNoticed {
		h := transferTestStart()
		defer transferTestStop(h)
		path := transferTestPath(h, "lost-download.bin")
		blobId := transferTestBlob(10)
		id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
		transferTestBeginDownload(h, blobId, u64(len(content)))
		transferTestServeDownload(h, blobId, content[:CHUNK])
		transferTestLoseSession(
			h,
			noticed,
			.DownloadChunk,
			blobId,
			CHUNK,
			content[CHUNK:2 * CHUNK],
		)
		transferTestExpectError(h, id, CONNECTION_LOST_MESSAGE)
		transferTestExpectNoFile(path)
		if noticed != .BySendAfterReconnect {
			transferTestNewSession(h)
		}
		h.taken = len(h.packets)
		transferTestExpectQuiet(h)

		again := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
		transferTestBeginDownload(h, blobId, u64(len(content)))
		transferTestServeDownload(h, blobId, content)
		done := transferTestWaitEvent(h, again, .Done)
		ClientTransferEvent_deinit(&done)
		assert(transferTestFileIs(path, content), fmt.tprintf("expected the file: %v", noticed))
	}
}

// An encrypted upload seals every chunk once (D12): a second sealing under the same key and
// nonce of bytes that changed would give both away. The file's first part changes on disk while
// the connection is lost, so a chunk read and sealed again would differ from the one sent
// before. What is resent must be the same bytes, and the stored blob the file as it was read.
@(test)
testTransferEncryptedChunksAreSealedOnce :: proc(t: ^testing.T) {
	_ = t
	content := transferTestContent(13 * CHUNK + 77, 6)
	defer delete(content)
	SENT :: 3 + WINDOW // three acknowledged, then the window
	// The server stored what it acknowledged, two chunks more, or everything that was sent.
	for received in ([?]int{3, 5, SENT}) {
		h := transferTestStart()
		defer transferTestStop(h)
		path := transferTestPath(h, "sealed.bin")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(5)
		first, size := transferTestBeginUpload(h, path, blobId, true)
		stored := make([dynamic]u8, 0, int(size))
		defer delete(stored)
		for index in 0 ..< 3 {
			transferTestStoreChunk(h, blobId, &stored)
			transferTestSendPacket(h, .UploadAck, blobId, u64(index) * CHUNK)
		}
		transferTestReconnect(h)
		transferTestExpectError(h, first, "connection lost")
		assert(len(h.packets) == SENT, fmt.tprintf("expected %d chunks sent", SENT))
		for _ in 3 ..< received {
			transferTestStoreChunk(h, blobId, &stored)
		}
		h.taken = len(h.packets)

		// SENT chunks of the blob came from the file's first SENT chunks.
		changed := slice.clone(content)
		defer delete(changed)
		for index in 0 ..< SENT * CHUNK {
			changed[index] ~= 0xFF
		}
		transferTestWriteFile(path, changed)

		second := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		_ = transferTestTakeControl(
			h,
			.ClientAttachmentUploadResume,
			common.ClientAttachmentUploadResumePayload,
		)
		transferTestReady(h, blobId, u64(received) * CHUNK)
		transferTestSettle(h)
		resent := 0
		for packet, index in h.packets {
			for earlier in h.packets[:index] {
				if earlier.offset == packet.offset {
					resent += 1
					assert(
						slice.equal(earlier.data, packet.data),
						fmt.tprintf("expected the chunk at %d resent unchanged", packet.offset),
					)
				}
			}
		}
		assert(
			resent == SENT - received,
			fmt.tprintf("expected %d chunks resent, got %d", SENT - received, resent),
		)
		transferTestCompleteUpload(h, blobId, &stored, size)
		done := transferTestWaitEvent(h, second, .Done)
		defer ClientTransferEvent_deinit(&done)
		opened := transferTestOpenBlob(done.key, len(content), stored[:])
		defer delete(opened)
		assert(slice.equal(opened, content), "expected the file as it was read the first time")
	}
}

// An encrypted upload can go on only at a chunk it still has: any other offset would need a
// chunk sealed again, so it is refused and nothing is sent.
@(test)
testTransferEncryptedResumeRefusesOtherOffsets :: proc(t: ^testing.T) {
	_ = t
	content := transferTestContent(13 * CHUNK + 77, 7)
	defer delete(content)
	// Before the first chunk still held, inside one, and past what was ever sent.
	for received in ([?]u64{2 * CHUNK, 3 * CHUNK + 1, 12 * CHUNK}) {
		h := transferTestStart()
		defer transferTestStop(h)
		path := transferTestPath(h, "offset.bin")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(6)
		first, size := transferTestBeginUpload(h, path, blobId, true)
		stored := make([dynamic]u8, 0, int(size))
		defer delete(stored)
		for index in 0 ..< 3 {
			transferTestStoreChunk(h, blobId, &stored)
			transferTestSendPacket(h, .UploadAck, blobId, u64(index) * CHUNK)
		}
		transferTestReconnect(h)
		transferTestExpectError(h, first, "connection lost")
		h.taken = len(h.packets)
		second := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		_ = transferTestTakeControl(
			h,
			.ClientAttachmentUploadResume,
			common.ClientAttachmentUploadResumePayload,
		)
		transferTestReady(h, blobId, received)
		transferTestExpectError(
			h,
			second,
			"an encrypted upload can only continue where the server stopped acknowledging it",
		)
		transferTestExpectQuiet(h)
	}
	// A first Ready that is not at the start names bytes nobody sent.
	h := transferTestStart()
	defer transferTestStop(h)
	path := transferTestPath(h, "offset.bin")
	transferTestWriteFile(path, content)
	id := ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, true)
	begin := transferTestTakeControl(
		h,
		.ClientAttachmentUploadBegin,
		common.ClientAttachmentUploadBeginPayload,
	)
	transferTestReady(h, transferTestBlob(7), CHUNK, begin.requestId)
	transferTestExpectError(h, id, "the server reported bytes this upload never sent")
	transferTestExpectQuiet(h)
}

// ── Cancel ───────────────────────────────────────────────────────

@(private = "file")
transferTestExpectCancel :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	loc := #caller_location,
) {
	cancel := transferTestTakeControl(
		h,
		.ClientAttachmentCancel,
		common.ClientAttachmentCancelPayload,
		loc,
	)
	assert(cancel.blobId == blobId, "expected the server told to stop this blob", loc)
}

// Cancels a download the server has not answered yet.
@(private = "file")
transferTestCancelDownload :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	id: int,
	byBlob: bool,
	loc := #caller_location,
) {
	if byBlob {
		ClientTransferWorker_cancel(h.worker, SERVER_ID, blobId)
	} else {
		ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
	}
	transferTestExpectError(h, id, "cancelled", loc)
}

// Saves a whole blob, from the request to the file, which it removes again.
@(private = "file")
transferTestSaveAgain :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	content: []u8,
	loc := #caller_location,
) {
	path := transferTestPath(h, "saved-again.bin")
	id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
	transferTestBeginDownload(h, blobId, u64(len(content)), loc = loc)
	transferTestServeDownload(h, blobId, content, loc = loc)
	done := transferTestWaitEvent(h, id, .Done, loc)
	ClientTransferEvent_deinit(&done)
	transferTestExpectQuiet(h, loc)
	assert(transferTestFileIs(path, content), "expected the file saved", loc)
	assert(os.remove(path) == nil, "expected the saved file removed", loc)
}

// A cancelled upload tells the server, sends nothing more (also when an acknowledgement still
// arrives) and cannot be resumed.
@(test)
testTransferCancelStopsAnUpload :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(10 * CHUNK, 8)
	defer delete(content)
	path := transferTestPath(h, "cancel.bin")
	transferTestWriteFile(path, content)
	for index in 0 ..< 4 {
		encrypted := index >= 2
		blobId := transferTestBlob(u8(20 + index))
		id, _ := transferTestBeginUpload(h, path, blobId, encrypted)
		transferTestSettle(h)
		if index % 2 == 0 {
			ClientTransferWorker_cancel(h.worker, SERVER_ID, blobId)
		} else {
			ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
		}
		transferTestExpectCancel(h, blobId)
		transferTestExpectError(h, id, "cancelled")
		h.taken = len(h.packets)
		transferTestSendPacket(h, .UploadAck, blobId, 0)
		transferTestExpectQuiet(h)
		resumed := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		transferTestExpectError(h, resumed, UNKNOWN_UPLOAD_MESSAGE)
		transferTestExpectQuiet(h)
		h.inFlight = 0
	}
}

// An upload cancelled before the server named its blob has nothing to tell the server yet: its
// Ready is answered with the cancel, once, and no chunk goes out.
@(test)
testTransferCancelBeforeReadyStopsTheServer :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(CHUNK, 9)
	defer delete(content)
	path := transferTestPath(h, "early.bin")
	transferTestWriteFile(path, content)
	id := ClientTransferWorker_upload(h.worker, SERVER_ID, 0, 9, path)
	begin := transferTestTakeControl(
		h,
		.ClientAttachmentUploadBegin,
		common.ClientAttachmentUploadBeginPayload,
	)
	assert(begin.recipientUserId == 9 && begin.roomId == 0, "expected a direct upload")
	ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
	transferTestExpectError(h, id, "cancelled")
	transferTestExpectQuiet(h)
	blobId := transferTestBlob(30)
	transferTestReady(h, blobId, 0, begin.requestId)
	transferTestExpectCancel(h, blobId)
	transferTestReady(h, blobId, 0, begin.requestId)
	transferTestExpectQuiet(h)
}

// The server has no download to stop until it has checked the request, so a download cancelled
// before its begin is cancelled there when the begin comes, once. Its chunks go nowhere.
@(test)
testTransferCancelBeforeBeginStopsTheServer :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 22)
	defer delete(content)
	path := transferTestPath(h, "early-save.bin")
	for index in 0 ..< 2 {
		blobId := transferTestBlob(u8(31 + index))
		id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
		transferTestTakeDownload(h, blobId)
		transferTestCancelDownload(h, blobId, id, byBlob = index == 0)
		transferTestExpectQuiet(h)
		transferTestAnswer(
			h,
			.ServerAttachmentDownloadBegin,
			common.ServerAttachmentDownloadBeginPayload{blobId = blobId, size = u64(len(content))},
		)
		transferTestExpectCancel(h, blobId)
		transferTestSendPacket(h, .DownloadChunk, blobId, 0, content[:CHUNK])
		transferTestExpectQuiet(h)
		transferTestExpectNoFile(path)
		// The blob can be saved after all, with a request of its own.
		transferTestSaveAgain(h, blobId, content)
	}
}

// Cancel, then save the same file again before the server answered: one begin comes for the one
// request it got, and it is the new download's. A second request or a cancel for the first would
// race the server's check, which could then refuse or stop the new download.
@(test)
testTransferDownloadAgainBeforeTheBegin :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 23)
	defer delete(content)
	blobId := transferTestBlob(33)
	firstPath := transferTestPath(h, "first-try.bin")
	path := transferTestPath(h, "second-try.bin")
	for byBlob in ([?]bool{true, false}) {
		// Twice, so the request passes on from a download that took it over itself.
		for _ in 0 ..< 2 {
			id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, firstPath)
			transferTestCancelDownload(h, blobId, id, byBlob)
		}
		id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
		transferTestBeginDownload(h, blobId, u64(len(content)))
		transferTestServeDownload(h, blobId, content)
		done := transferTestWaitEvent(h, id, .Done)
		ClientTransferEvent_deinit(&done)
		transferTestExpectQuiet(h)
		assert(transferTestFileIs(path, content), "expected the second try saved")
		transferTestExpectNoFile(firstPath)
		assert(os.remove(path) == nil, "expected the saved file removed")
	}
}

// What the server may say instead of a begin also answers the request: nothing is left to
// cancel, and the next download asks again. So it does in a new session, whose server side
// never heard of the first request.
@(test)
testTransferDownloadAsksAgainOnceAnswered :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(CHUNK + 5, 24)
	defer delete(content)
	path := transferTestPath(h, "asked-again.bin")
	refusal := common.ServerAttachmentRefusedPayload {
		blobId  = transferTestBlob(34),
		message = common.ATTACHMENT_NOT_FOUND_MESSAGE,
	}
	id := ClientTransferWorker_download(h.worker, SERVER_ID, refusal.blobId, path)
	transferTestCancelDownload(h, refusal.blobId, id, byBlob = false)
	transferTestTakeDownload(h, refusal.blobId)
	transferTestAnswer(h, .ServerAttachmentRefused, refusal)
	transferTestExpectQuiet(h)
	transferTestSaveAgain(h, refusal.blobId, content)

	// The refusal reaches a download that took the request over.
	for index in 0 ..< 2 {
		id = ClientTransferWorker_download(h.worker, SERVER_ID, refusal.blobId, path)
		if index == 0 {
			transferTestCancelDownload(h, refusal.blobId, id, byBlob = true)
		}
	}
	transferTestTakeDownload(h, refusal.blobId)
	transferTestAnswer(h, .ServerAttachmentRefused, refusal)
	transferTestExpectError(h, id, common.ATTACHMENT_NOT_FOUND_MESSAGE)
	transferTestExpectQuiet(h)

	lost := transferTestBlob(35)
	id = ClientTransferWorker_download(h.worker, SERVER_ID, lost, path)
	transferTestCancelDownload(h, lost, id, byBlob = false)
	transferTestTakeDownload(h, lost)
	transferTestExpectQuiet(h)
	transferTestReconnect(h)
	transferTestSaveAgain(h, lost, content)
}

// Protocol 42: a refused download says whether its file was removed, and why, before it began and
// while it runs.
@(test)
testTransferRefusalSaysThatTheFileWasRemoved :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 25)
	defer delete(content)
	for removed, index in ([]Maybe(common.AttachmentRemovalKind){.Operator, .Missing, nil}) {
		blobId := transferTestBlob(u8(60 + index))
		id := ClientTransferWorker_downloadToMemory(
			h.worker,
			SERVER_ID,
			blobId,
			{set = true, storedSize = u64(len(content)), fileSize = u64(len(content))},
		)
		running := index == 1
		if running {
			transferTestBeginDownload(h, blobId, u64(len(content)))
			transferTestServeDownload(h, blobId, content[:CHUNK])
		} else {
			transferTestTakeDownload(h, blobId)
		}
		transferTestAnswer(
			h,
			.ServerAttachmentRefused,
			common.ServerAttachmentRefusedPayload {
				blobId = blobId,
				message = common.ATTACHMENT_NOT_FOUND_MESSAGE,
				removed = removed != nil,
				removalKind = removed.? or_else .Unknown,
			},
		)
		event := transferTestWaitEvent(h, id, .Error)
		defer ClientTransferEvent_deinit(&event)
		assert(
			event.removed == removed && event.toMemory,
			fmt.tprintf("expected the refusal to say %v, got %v", removed, event.removed),
		)
		if running {
			transferTestExpectCancel(h, blobId)
		}
	}
}

// A refusal names only its blob. One about a download cancelled earlier is taken for the answer
// to the request that is still open, so the next save asks a second time, takes the begin of the
// first and hears the refusal of the second. The download the server then sends is cancelled.
@(test)
testTransferRefusalWhileReceivingStopsTheServer :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 25)
	defer delete(content)
	blobId := transferTestBlob(36)
	path := transferTestPath(h, "refused-late.bin")
	refuse :: proc(h: ^TransferTestHarness, blobId: common.AttachmentBlobID, message: string) {
		transferTestAnswer(
			h,
			.ServerAttachmentRefused,
			common.ServerAttachmentRefusedPayload{blobId = blobId, message = message},
		)
	}
	id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content[:CHUNK])
	ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
	transferTestExpectCancel(h, blobId)
	transferTestExpectError(h, id, "cancelled")

	id = ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
	transferTestTakeDownload(h, blobId)
	refuse(h, blobId, "The server could not read this file")
	transferTestExpectError(h, id, "The server could not read this file")
	transferTestExpectQuiet(h)

	id = ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content[:CHUNK])
	refuse(h, blobId, "This file is already being transferred")
	transferTestExpectError(h, id, "This file is already being transferred")
	transferTestExpectCancel(h, blobId)
	transferTestExpectQuiet(h)
	transferTestExpectNoFile(path)
	transferTestSaveAgain(h, blobId, content)
}

// ── Downloads: the part file ─────────────────────────────────────

// A download grows in OUT.part beside its target. The target keeps what it had until every byte
// has arrived, and then the part file becomes it.
@(test)
testTransferPartFileIsRenamedWhenComplete :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK + 10, 10)
	defer delete(content)
	older := transferTestContent(50, 11)
	defer delete(older)
	path := transferTestPath(h, "saved.bin")
	part := transferTestPath(h, "saved.bin.part")
	transferTestWriteFile(path, older)
	blobId := transferTestBlob(40)
	id := ClientTransferWorker_downloadVerified(
		h.worker,
		SERVER_ID,
		blobId,
		path,
		{storedSize = u64(len(content)), sha256 = transferTestHash(content)},
	)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content[:2 * CHUNK])
	transferTestSettle(h)
	assert(transferTestFileIs(part, content[:2 * CHUNK]), "expected what arrived in the part file")
	assert(transferTestFileIs(path, older), "expected the target untouched before the end")
	assert(!transferTestHasEvent(h, id, .Done), "expected the download still running")
	transferTestServeDownload(h, blobId, content, offset = 2 * CHUNK)
	done := transferTestWaitEvent(h, id, .Done)
	defer ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(path, content), "expected the file saved")
	assert(!os.exists(part), "expected the part file renamed away")
	assert(
		done.fileSize == u64(len(content)) && done.sha256 == transferTestHash(content),
		fmt.tprintf("expected the saved file reported, got %v", done),
	)
	transferTestExpectQuiet(h)
}

@(private = "file")
TransferTestEnding :: enum {
	CancelBlob,
	CancelTransfer,
	Refused,
	ChunkBeyondTheEnd,
	ChunkOutOfOrder,
	ConnectionLost,
	WorkerStopped,
}

// However a download ends early, its part file goes with it and the target stays as it was.
@(test)
testTransferPartFileIsGoneAfterEveryEarlyEnd :: proc(t: ^testing.T) {
	_ = t
	content := transferTestContent(3 * CHUNK, 12)
	defer delete(content)
	older := transferTestContent(50, 13)
	defer delete(older)
	for ending in TransferTestEnding {
		h := transferTestStart()
		defer transferTestStop(h)
		path := transferTestPath(h, "ended.bin")
		part := transferTestPath(h, "ended.bin.part")
		transferTestWriteFile(path, older)
		blobId := transferTestBlob(41)
		id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
		transferTestBeginDownload(h, blobId, u64(len(content)))
		transferTestServeDownload(h, blobId, content[:CHUNK])
		assert(os.exists(part), "expected a part file while the download runs")
		switch ending {
		case .CancelBlob:
			ClientTransferWorker_cancel(h.worker, SERVER_ID, blobId)
			transferTestExpectCancel(h, blobId)
			transferTestExpectError(h, id, "cancelled")
		case .CancelTransfer:
			ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
			transferTestExpectCancel(h, blobId)
			transferTestExpectError(h, id, "cancelled")
		case .Refused:
			transferTestAnswer(
				h,
				.ServerAttachmentRefused,
				common.ServerAttachmentRefusedPayload {
					blobId = blobId,
					message = common.ATTACHMENT_REMOVED_MESSAGE,
				},
			)
			transferTestExpectError(h, id, common.ATTACHMENT_REMOVED_MESSAGE)
			transferTestExpectCancel(h, blobId)
		case .ChunkBeyondTheEnd:
			// The last chunk, one byte too long.
			transferTestServeDownload(h, blobId, content[:2 * CHUNK + 1], offset = CHUNK)
			transferTestSendPacket(
				h,
				.DownloadChunk,
				blobId,
				2 * CHUNK + 1,
				content[:CHUNK],
			)
			transferTestExpectError(h, id, "the server sent an unexpected chunk")
		case .ChunkOutOfOrder:
			transferTestSendPacket(h, .DownloadChunk, blobId, 2 * CHUNK, content[2 * CHUNK:])
			transferTestExpectError(h, id, "the server sent an unexpected chunk")
		case .ConnectionLost:
			transferTestDisconnect(h)
			transferTestExpectError(h, id, "connection lost")
		case .WorkerStopped:
			ClientTransferWorker_stop(h.worker)
			h.worker = nil
		}
		assert(!os.exists(part), fmt.tprintf("expected no part file after %v", ending))
		assert(transferTestFileIs(path, older), fmt.tprintf("expected the target kept: %v", ending))
	}
}

// A blob that is downloading is not asked for again: the server would refuse it by blob ID, which
// also names the download that runs. The second one fails here and the first goes on.
@(test)
testTransferSecondDownloadOfABlobIsRefused :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 21)
	defer delete(content)
	path := transferTestPath(h, "first.bin")
	otherPath := transferTestPath(h, "second.bin")
	blobId := transferTestBlob(45)
	id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content[:CHUNK])
	again := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, otherPath)
	transferTestExpectError(h, again, "this blob is already downloading")
	transferTestExpectQuiet(h)
	transferTestServeDownload(h, blobId, content, offset = CHUNK)
	done := transferTestWaitEvent(h, id, .Done)
	ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(path, content), "expected the first download saved")
	transferTestExpectNoFile(otherPath)
	// Once it has ended the blob can be saved again.
	later := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, otherPath)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content)
	done = transferTestWaitEvent(h, later, .Done)
	ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(otherPath, content), "expected the later download saved")
}

// OUT.part belongs to the download that made it: one that fails before it made any, or whose
// target another download is writing, leaves it alone.
@(test)
testTransferFailureLeavesOthersPartFiles :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 17)
	defer delete(content)
	other := transferTestContent(300, 18)
	defer delete(other)

	// A file of that name which was there before, and a download the server refuses.
	refusedPath := transferTestPath(h, "refused.bin")
	refusedPart := transferTestPath(h, "refused.bin.part")
	transferTestWriteFile(refusedPart, other)
	refused := transferTestBlob(42)
	refusedID := ClientTransferWorker_download(h.worker, SERVER_ID, refused, refusedPath)
	_ = transferTestTakeControl(
		h,
		.ClientAttachmentDownload,
		common.ClientAttachmentDownloadPayload,
	)
	transferTestAnswer(
		h,
		.ServerAttachmentRefused,
		common.ServerAttachmentRefusedPayload {
			blobId = refused,
			message = common.ATTACHMENT_NOT_FOUND_MESSAGE,
		},
	)
	transferTestExpectError(h, refusedID, common.ATTACHMENT_NOT_FOUND_MESSAGE)
	assert(transferTestFileIs(refusedPart, other), "expected a file it never wrote kept")

	// The same blob again, and another blob to the same target, while the first one runs.
	path := transferTestPath(h, "shared.bin")
	part := transferTestPath(h, "shared.bin.part")
	blobId := transferTestBlob(43)
	id := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content[:CHUNK])
	again := ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
	transferTestExpectError(h, again, "this blob is already downloading")
	assert(transferTestFileIs(part, content[:CHUNK]), "expected the running download's part file")
	second := ClientTransferWorker_download(h.worker, SERVER_ID, transferTestBlob(44), path)
	transferTestExpectError(h, second, "another download is already saving to this file")
	assert(transferTestFileIs(part, content[:CHUNK]), "expected the running download's part file")
	transferTestExpectQuiet(h)
	transferTestServeDownload(h, blobId, content, offset = CHUNK)
	done := transferTestWaitEvent(h, id, .Done)
	ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(path, content), "expected the first download saved")

	// Later files of that name are not the finished download's either.
	transferTestWriteFile(part, other)
	ClientTransferWorker_stop(h.worker)
	h.worker = nil
	assert(transferTestFileIs(part, other), "expected a file made after the download kept")
}

// Abandoning (an admin removed the file, so the server already ended its downloads) ends this
// server's active downloads of the blob and nothing else, and tells the server nothing.
@(test)
testTransferAbandonEndsOnlyThatBlobsDownloads :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 14)
	defer delete(content)
	removed, kept := transferTestBlob(50), transferTestBlob(51)
	removedPath, keptPath := transferTestPath(h, "removed.bin"), transferTestPath(h, "kept.bin")
	removedID := ClientTransferWorker_download(h.worker, SERVER_ID, removed, removedPath)
	transferTestBeginDownload(h, removed, u64(len(content)))
	keptID := ClientTransferWorker_download(h.worker, SERVER_ID, kept, keptPath)
	transferTestBeginDownload(h, kept, u64(len(content)))
	transferTestServeDownload(h, removed, content[:CHUNK])
	transferTestServeDownload(h, kept, content[:CHUNK])

	message := common.ATTACHMENT_REMOVED_MESSAGE
	ClientTransferWorker_abandonDownloads(h.worker, SERVER_ID + 1, removed, message)
	transferTestExpectQuiet(h)
	assert(!transferTestHasEvent(h, removedID, .Error), "expected another server's blob left alone")

	ClientTransferWorker_abandonDownloads(h.worker, SERVER_ID, removed, message)
	transferTestExpectError(h, removedID, message)
	transferTestExpectNoFile(removedPath)
	// A chunk that was already on its way is neither written nor acknowledged.
	transferTestSendPacket(h, .DownloadChunk, removed, CHUNK, content[CHUNK:])
	transferTestExpectQuiet(h)
	transferTestExpectNoFile(removedPath)

	transferTestServeDownload(h, kept, content, offset = CHUNK)
	done := transferTestWaitEvent(h, keptID, .Done)
	ClientTransferEvent_deinit(&done)
	// Too late for a file already saved.
	ClientTransferWorker_abandonDownloads(h.worker, SERVER_ID, kept, message)
	transferTestExpectQuiet(h)
	assert(!transferTestHasEvent(h, keptID, .Error), "expected a finished download left alone")
	assert(transferTestFileIs(keptPath, content), "expected the saved file kept")

	// One the server has not answered yet ends too: its late begin is cancelled and makes no file.
	waiting := transferTestBlob(52)
	waitingPath := transferTestPath(h, "waiting.bin")
	waitingID := ClientTransferWorker_download(h.worker, SERVER_ID, waiting, waitingPath)
	ClientTransferWorker_abandonDownloads(h.worker, SERVER_ID, waiting, message)
	transferTestExpectError(h, waitingID, message)
	transferTestBeginDownload(h, waiting, u64(len(content)))
	transferTestExpectCancel(h, waiting)
	transferTestExpectQuiet(h)
	transferTestExpectNoFile(waitingPath)
}

// ── Downloads into memory: pictures (#142) ───────────────────────

// What a message says about a plaintext file with this content.
@(private = "file")
transferTestExpect :: proc(content: []u8) -> ClientTransferExpect {
	return {storedSize = u64(len(content)), sha256 = transferTestHash(content)}
}

@(private = "file")
transferTestIsSaving :: proc(h: ^TransferTestHarness) -> bool {
	return ClientTransferWorker_isSaving(h.worker, SERVER_ID)
}

// A picture's bytes arrive with its Done event, plain or opened, and no file appears.
@(test)
testTransferIntoMemory :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK + 77, 70)
	defer delete(content)
	key := transferTestFileKey(7)
	sealed := transferTestSealBlob(key, content)
	defer delete(sealed)
	for encrypted, index in ([?]bool{false, true}) {
		stored := encrypted ? sealed : content
		expect := transferTestExpect(stored)
		if encrypted {
			expect.encrypted = true
			expect.key = key
			expect.fileSize = u64(len(content))
		}
		blobId := transferTestBlob(u8(70 + index))
		id := ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, expect)
		transferTestBeginDownload(h, blobId, u64(len(stored)))
		transferTestServeDownload(h, blobId, stored)
		done := transferTestWaitEvent(h, id, .Done)
		defer ClientTransferEvent_deinit(&done)
		assert(done.toMemory, "expected the event to say where the file went")
		assert(slice.equal(done.data, content), "expected the file's bytes in memory")
		assert(
			done.fileSize == u64(len(content)) && done.sha256 == expect.sha256,
			fmt.tprintf("expected the file reported, got %v bytes", done.fileSize),
		)
		transferTestExpectQuiet(h)
	}
	files, _ := os.read_all_directory_by_path(h.directory, context.temp_allocator)
	assert(len(files) == 0, fmt.tprintf("expected no file, got %d", len(files)))
	// Pictures are many, so the worker keeps nothing of one that has ended.
	assert(len(h.worker.transfers) == 0, "expected the worker to forget its downloads")
}

// The checks of a saved file hold for one in memory too, and one that is too large never starts.
@(test)
testTransferIntoMemoryIsChecked :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(CHUNK + 300, 72)
	defer delete(content)
	changed := slice.clone(content)
	defer delete(changed)
	changed[5] ~= 1
	blobId := transferTestBlob(72)
	expect := transferTestExpect(content)
	id := ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, expect)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, changed)
	refused := transferTestWaitEvent(h, id, .Error)
	defer ClientTransferEvent_deinit(&refused)
	assert(
		refused.message == common.ATTACHMENT_CHANGED_MESSAGE && refused.data == nil,
		fmt.tprintf("expected changed bytes refused, got %q", refused.message),
	)

	// The server's word about the size counts for nothing next to the message's.
	for size, index in ([?]u64{expect.storedSize - 1, expect.storedSize + 1}) {
		other := transferTestBlob(u8(66 + index))
		id = ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, other, expect)
		transferTestBeginDownload(h, other, size)
		transferTestExpectError(h, id, common.ATTACHMENT_CHANGED_MESSAGE)
		transferTestExpectCancel(h, other)
	}

	expect.storedSize = picture.FILE_BYTES_MAX + 1
	large := transferTestBlob(73)
	id = ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, large, expect)
	transferTestBeginDownload(h, large, expect.storedSize)
	transferTestExpectError(h, id, common.ATTACHMENT_TOO_LARGE_MESSAGE)
	transferTestExpectCancel(h, large)
	transferTestExpectQuiet(h)
}

// Saving a picture that is on its way asks the server for nothing: both get the same bytes.
@(test)
testTransferSaveWaitsForThePicture :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK + 5, 74)
	defer delete(content)
	expect := transferTestExpect(content)
	path := transferTestPath(h, "waits.bin")
	for beforeBegin, index in ([?]bool{false, true}) {
		blobId := transferTestBlob(u8(74 + index))
		shown := ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, expect)
		assert(!transferTestIsSaving(h), "expected a picture not to count as a save")
		saved: int
		if beforeBegin {
			saved = ClientTransferWorker_downloadVerified(
				h.worker,
				SERVER_ID,
				blobId,
				path,
				expect,
			)
		}
		transferTestBeginDownload(h, blobId, u64(len(content)))
		transferTestServeDownload(h, blobId, content[:CHUNK])
		if !beforeBegin {
			saved = ClientTransferWorker_downloadVerified(
				h.worker,
				SERVER_ID,
				blobId,
				path,
				expect,
			)
		}
		transferTestExpectQuiet(h)
		assert(transferTestIsSaving(h), "expected the save known while it waits")
		transferTestExpectNoFile(path)
		transferTestServeDownload(h, blobId, content, offset = CHUNK)
		file := transferTestWaitEvent(h, saved, .Done)
		defer ClientTransferEvent_deinit(&file)
		assert(!file.toMemory && file.data == nil, "expected the save's event without the bytes")
		assert(transferTestFileIs(path, content), "expected the file saved")
		memory := transferTestWaitEvent(h, shown, .Done)
		defer ClientTransferEvent_deinit(&memory)
		assert(slice.equal(memory.data, content), "expected the picture as well")
		assert(!transferTestIsSaving(h), "expected no save left")
		transferTestExpectQuiet(h)
		assert(os.remove(path) == nil, "expected the saved file removed")
	}

	// A message that says something else about the blob gets no bytes another one vouched for.
	blobId := transferTestBlob(76)
	shown := ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, expect)
	transferTestTakeDownload(h, blobId)
	other := expect
	other.sha256[0] ~= 1
	id := ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, other)
	transferTestExpectError(h, id, "this blob is already downloading")

	// What ends the picture ends the save.
	id = ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, expect)
	transferTestRefuse(h, blobId, "Attachment not found")
	transferTestExpectError(h, shown, "Attachment not found")
	transferTestExpectError(h, id, "Attachment not found")
	transferTestExpectNoFile(path)
	assert(!transferTestIsSaving(h), "expected the failed saves forgotten")

	// A save that names only the blob gets it as it is stored: the picture's bytes, unless the
	// file is encrypted.
	for encrypted, index in ([?]bool{false, true}) {
		blobId = transferTestBlob(u8(78 + index))
		known := expect
		if encrypted {
			known.encrypted = true
			known.key = transferTestFileKey(7)
			known.fileSize = 5
		}
		shown = ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, known)
		transferTestTakeDownload(h, blobId)
		id = ClientTransferWorker_download(h.worker, SERVER_ID, blobId, path)
		if encrypted {
			transferTestExpectError(h, id, "this blob is already downloading")
			continue
		}
		transferTestExpectQuiet(h)
		transferTestAnswer(
			h,
			.ServerAttachmentDownloadBegin,
			common.ServerAttachmentDownloadBeginPayload {
				blobId = blobId,
				size = u64(len(content)),
			},
		)
		transferTestServeDownload(h, blobId, content)
		done := transferTestWaitEvent(h, id, .Done)
		defer ClientTransferEvent_deinit(&done)
		assert(
			done.sha256 == expect.sha256 && done.fileSize == u64(len(content)),
			fmt.tprintf("expected the stored bytes reported, got %v", done),
		)
		assert(transferTestFileIs(path, content), "expected the file saved")
	}
}

// Counts the blocks of one size given back to it, by whether they were wiped before. Everything
// goes on to backing, so what one side makes the other may free.
@(private = "file")
TransferTestWipeCounter :: struct {
	backing: mem.Allocator,
	size:    int,
	wiped:   int,
	left:    int,
}

@(private = "file")
transferTestWipeCounterProc :: proc(
	data: rawptr,
	mode: mem.Allocator_Mode,
	size, alignment: int,
	oldMemory: rawptr,
	oldSize: int,
	loc := #caller_location,
) -> (
	[]byte,
	mem.Allocator_Error,
) {
	counter := (^TransferTestWipeCounter)(data)
	if mode == .Free && oldMemory != nil && oldSize == counter.size {
		zeros := mem.check_zero(([^]u8)(oldMemory)[:oldSize])
		sync.atomic_add(zeros ? &counter.wiped : &counter.left, 1)
	}
	backing := counter.backing
	return backing.procedure(backing.data, mode, size, alignment, oldMemory, oldSize, loc)
}

@(private = "file")
TransferTestEnd :: enum {
	Cancelled,
	CancelledByBlob,
	Refused,
	Changed,
	RemovedByAdmin,
	ForTheSaveOnly,
	Written,
	WriteFailed,
	ConnectionLost, // the last one: the connection stays lost
}

// #142: what the worker holds of a decrypted file is wiped, however its download ends, and so is
// the copy that a save from memory brings.
@(test)
testTransferLeavesNoPictureBehind :: proc(t: ^testing.T) {
	_ = t
	content := transferTestContent(2 * CHUNK + 4321, 60)
	defer delete(content)
	counter := TransferTestWipeCounter {
		backing = context.allocator,
		size    = len(content),
	}
	h: ^TransferTestHarness
	{
		// The worker's thread takes this allocator with it.
		context.allocator = mem.Allocator {
			procedure = transferTestWipeCounterProc,
			data      = &counter,
		}
		h = transferTestStart()
	}
	defer transferTestStop(h)
	expect := transferTestExpect(content)
	for end, index in TransferTestEnd {
		blobId := transferTestBlob(u8(100 + index))
		path := transferTestPath(h, fmt.tprintf("%v.bin", end))
		id: int
		message := "cancelled"
		#partial switch end {
		case .Written:
			id = ClientTransferWorker_write(h.worker, SERVER_ID, blobId, path, expect, content)
			done := transferTestWaitEvent(h, id, .Done)
			ClientTransferEvent_deinit(&done)
			message = ""
		case .WriteFailed:
			path = transferTestPath(h, "missing/written.bin")
			id = ClientTransferWorker_write(h.worker, SERVER_ID, blobId, path, expect, content)
			failed := transferTestWaitEvent(h, id, .Error)
			ClientTransferEvent_deinit(&failed)
			message = ""
		case:
			id = ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, expect)
			transferTestBeginDownload(h, blobId, u64(len(content)))
			transferTestServeDownload(h, blobId, content[:CHUNK])
		}
		switch end {
		case .Cancelled:
			ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
		case .CancelledByBlob:
			ClientTransferWorker_cancel(h.worker, SERVER_ID, blobId)
		case .Refused:
			message = "Attachment not found"
			transferTestRefuse(h, blobId, message)
		case .Changed:
			message = common.ATTACHMENT_CHANGED_MESSAGE
			changed := slice.clone(content, context.temp_allocator)
			changed[CHUNK] ~= 1
			transferTestServeDownload(h, blobId, changed, offset = CHUNK)
		case .RemovedByAdmin:
			message = common.attachmentRemovedMessage(.Admin)
			ClientTransferWorker_abandonDownloads(h.worker, SERVER_ID, blobId, message)
		case .ForTheSaveOnly:
			saved := ClientTransferWorker_downloadVerified(
				h.worker,
				SERVER_ID,
				blobId,
				path,
				expect,
			)
			ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
			transferTestServeDownload(h, blobId, content, offset = CHUNK)
			done := transferTestWaitEvent(h, saved, .Done)
			ClientTransferEvent_deinit(&done)
		case .Written, .WriteFailed:
		case .ConnectionLost:
			message = CONNECTION_LOST_MESSAGE
			transferTestDisconnect(h)
		}
		if message != "" {
			transferTestExpectError(h, id, message)
		}
		transferTestCatchUp(h)
		if end != .ConnectionLost {
			// Some of these tell the server, which is no matter here.
			transferTestSettle(h)
			for packet in h.control {
				delete(packet.payload)
			}
			clear(&h.control)
		}
		wiped, left := sync.atomic_load(&counter.wiped), sync.atomic_load(&counter.left)
		assert(
			left == 0 && wiped == index + 1,
			fmt.tprintf(
				"expected the bytes wiped after %v, got %d wiped of %d and %d left",
				end,
				wiped,
				index + 1,
				left,
			),
		)
	}
}

// The picture and the save that waits for it are given up one by one: the download stops with the
// last of them.
@(test)
testTransferPictureAndSaveAreCancelledAlone :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 77)
	defer delete(content)
	expect := transferTestExpect(content)
	path := transferTestPath(h, "alone.bin")
	begin :: proc(
		h: ^TransferTestHarness,
		blobId: common.AttachmentBlobID,
		path: string,
		expect: ClientTransferExpect,
		content: []u8,
	) -> (
		shown, saved: int,
	) {
		shown = ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, expect)
		transferTestBeginDownload(h, blobId, u64(len(content)))
		transferTestServeDownload(h, blobId, content[:CHUNK])
		saved = ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, expect)
		transferTestSettle(h)
		return
	}

	// The picture is no longer wanted: the save goes on.
	blobId := transferTestBlob(77)
	shown, saved := begin(h, blobId, path, expect, content)
	ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, shown)
	transferTestExpectError(h, shown, "cancelled")
	transferTestExpectQuiet(h)
	transferTestServeDownload(h, blobId, content, offset = CHUNK)
	done := transferTestWaitEvent(h, saved, .Done)
	ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(path, content), "expected the file saved")
	transferTestExpectQuiet(h)
	assert(!transferTestHasEvent(h, shown, .Done), "expected no picture after its end")
	assert(os.remove(path) == nil, "expected the saved file removed")

	// The save is cancelled: the picture goes on.
	blobId = transferTestBlob(78)
	shown, saved = begin(h, blobId, path, expect, content)
	ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, saved)
	transferTestExpectError(h, saved, "cancelled")
	transferTestExpectQuiet(h)
	transferTestServeDownload(h, blobId, content, offset = CHUNK)
	done = transferTestWaitEvent(h, shown, .Done)
	assert(slice.equal(done.data, content), "expected the picture")
	ClientTransferEvent_deinit(&done)
	transferTestExpectNoFile(path)

	// Both: the server is told once nobody wants the file.
	blobId = transferTestBlob(79)
	shown, saved = begin(h, blobId, path, expect, content)
	ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, shown)
	transferTestExpectError(h, shown, "cancelled")
	ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, saved)
	transferTestExpectError(h, saved, "cancelled")
	transferTestExpectCancel(h, blobId)
	transferTestExpectQuiet(h)
	transferTestExpectNoFile(path)
}

// A save finds a slot while pictures use all of them: the latest picture gives up its own, unless
// a save waits for it.
@(test)
testTransferPictureGivesWayToASave :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 80)
	defer delete(content)
	expect := transferTestExpect(content)
	pictures: [common.ATTACHMENT_DOWNLOADS_PER_SESSION_MAX]int
	for &id, index in pictures {
		blobId := transferTestBlob(u8(80 + index))
		id = ClientTransferWorker_downloadToMemory(h.worker, SERVER_ID, blobId, expect)
		transferTestBeginDownload(h, blobId, u64(len(content)))
	}
	LAST :: common.ATTACHMENT_DOWNLOADS_PER_SESSION_MAX - 1
	waiting := ClientTransferWorker_downloadVerified(
		h.worker,
		SERVER_ID,
		transferTestBlob(80 + LAST),
		transferTestPath(h, "waiting.bin"),
		expect,
	)
	transferTestExpectQuiet(h)

	blobId := transferTestBlob(90)
	path := transferTestPath(h, "slot.bin")
	saved := ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, expect)
	transferTestExpectError(h, pictures[LAST - 1], GAVE_WAY_MESSAGE)
	transferTestExpectCancel(h, transferTestBlob(80 + LAST - 1))
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content)
	done := transferTestWaitEvent(h, saved, .Done)
	ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(path, content), "expected the file saved")
	// With a slot free, nothing gives way.
	blobId = transferTestBlob(91)
	saved = ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, expect)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestExpectQuiet(h)
	for id, index in pictures {
		assert(
			index == LAST - 1 || !transferTestHasEvent(h, id, .Error),
			fmt.tprintf("expected picture %d to go on", index),
		)
	}
	assert(!transferTestHasEvent(h, waiting, .Error), "expected the waiting save to go on")
}

// A picture that is in memory is saved from there, also with no connection.
@(test)
testTransferWriteFromMemory :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(3 * CHUNK + 1, 92)
	defer delete(content)
	older := transferTestContent(50, 93)
	defer delete(older)
	expect := transferTestExpect(content)
	path := transferTestPath(h, "written.bin")
	transferTestWriteFile(path, older)
	blobId := transferTestBlob(92)

	running := ClientTransferWorker_downloadVerified(
		h.worker,
		SERVER_ID,
		transferTestBlob(93),
		path,
		expect,
	)
	transferTestBeginDownload(h, transferTestBlob(93), u64(len(content)))
	id := ClientTransferWorker_write(h.worker, SERVER_ID, blobId, path, expect, content)
	transferTestExpectError(h, id, "another download is already saving to this file")
	transferTestDisconnect(h)
	transferTestExpectError(h, running, "connection lost")
	assert(transferTestFileIs(path, older), "expected the target untouched")

	id = ClientTransferWorker_write(h.worker, SERVER_ID, blobId, path, expect, content)
	done := transferTestWaitEvent(h, id, .Done)
	defer ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(path, content), "expected the file saved")
	assert(!os.exists(transferTestPath(h, "written.bin.part")), "expected no part file left")
	assert(
		done.fileSize == u64(len(content)) &&
		done.sha256 == expect.sha256 &&
		done.bytes == done.total &&
		!done.toMemory,
		fmt.tprintf("expected a save's event, got %v", done),
	)
	id = ClientTransferWorker_write(
		h.worker,
		SERVER_ID,
		blobId,
		transferTestPath(h, "missing/written.bin"),
		expect,
		content,
	)
	failed := transferTestWaitEvent(h, id, .Error)
	ClientTransferEvent_deinit(&failed)
}

// #352: a file somebody else sent is marked once, before any of its bytes is on the disk, whether
// it comes from the server or from memory: a client that is killed leaves no part file without the
// mark. A mark that cannot be written costs no file. And no name makes a saved file one that can be
// started.
@(test)
testTransferMarksWhatItSaves :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	// On the worker's thread: NAME.part.marked says how large the file was, for each mark.
	h.worker.markSaved = proc(path: string) -> os.Error {
		marked := strings.concatenate({path, ".marked"}, context.temp_allocator)
		earlier, _ := os.read_entire_file(marked, context.temp_allocator)
		size: i64 = -1
		if info, err := os.stat(path, context.temp_allocator); err == nil {
			size = info.size
		}
		_ = os.write_entire_file(marked, fmt.tprintf("%s%d;", earlier, size))
		return .Unsupported
	}
	content := transferTestContent(CHUNK + 1, 94)
	defer delete(content)
	expect := transferTestExpect(content)
	expectMark :: proc(h: ^TransferTestHarness, name: string, loc := #caller_location) {
		path := transferTestPath(h, name)
		marked := strings.concatenate({path, ".part.marked"}, context.temp_allocator)
		marks, _ := os.read_entire_file(marked, context.temp_allocator)
		assert(
			string(marks) == "0;",
			fmt.tprintf("expected one mark, on the empty part file, got %q", string(marks)),
			loc,
		)
	}
	check :: proc(h: ^TransferTestHarness, id: int, name: string, content: []u8) {
		done := transferTestWaitEvent(h, id, .Done)
		defer ClientTransferEvent_deinit(&done)
		path := transferTestPath(h, name)
		assert(transferTestFileIs(path, content), "expected the file saved without its mark")
		expectMark(h, name)
		when ODIN_OS != .Windows {
			info, err := os.stat(path, context.temp_allocator)
			assert(err == nil, "expected the saved file's mode")
			mode := transmute(u32)info.mode
			assert(mode & 0o111 == 0, fmt.tprintf("expected no start, got mode %o", mode))
		}
	}

	blobId := transferTestBlob(94)
	path := transferTestPath(h, "loaded.sh")
	id := ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, expect)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, content[:CHUNK])
	transferTestSettle(h)
	part := transferTestPath(h, "loaded.sh.part")
	assert(transferTestFileIs(part, content[:CHUNK]), "expected the first bytes on the disk")
	expectMark(h, "loaded.sh")
	transferTestServeDownload(h, blobId, content, offset = CHUNK)
	check(h, id, "loaded.sh", content)

	path = transferTestPath(h, "kept.sh")
	id = ClientTransferWorker_write(h.worker, SERVER_ID, blobId, path, expect, content)
	check(h, id, "kept.sh", content)
}

// The mark itself. Where a file has no other streams, what would be one is a file beside it.
@(test)
testSavedFileMark :: proc(t: ^testing.T) {
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(10, 95)
	defer delete(content)
	path := transferTestPath(h, "marked.exe")
	transferTestWriteFile(path, content)
	stream := strings.concatenate({path, ":Zone.Identifier"}, context.temp_allocator)
	assert(savedFileMark(path) == nil, "expected no error")
	assert(os.exists(stream) == (ODIN_OS == .Windows), "expected a mark on Windows only")
	assert(savedFileMarkWrite(path) == nil, "expected the mark written")
	mark := "[ZoneTransfer]\r\nZoneId=3\r\n"
	assert(transferTestFileIs(stream, transmute([]u8)mark), "expected the zone and nothing else")
	assert(transferTestFileIs(path, content), "expected the file's bytes untouched")
	missing := transferTestPath(h, "missing/marked.exe")
	assert(savedFileMarkWrite(missing) != nil, "expected an error without a place for the mark")

	// Only a long name on a share is written in another way: core:os leaves it as it is, and
	// Windows does not open it then. 260 is the first length that it refuses.
	name := strings.repeat("n", 260 - len(`\\host\share\`) - len(":Zone.Identifier"))
	defer delete(name)
	cases := [?][2]string {
		{`\\host\share\` + "%s", `\\?\UNC\host\share\` + "%s:Zone.Identifier"},
		{`\\host/share/` + "%s", `\\?\UNC\host\share\` + "%s:Zone.Identifier"},
		{`\\?\UNC\host\share\` + "%s", `\\?\UNC\host\share\` + "%s:Zone.Identifier"},
		{`\\.\pipe\long\` + "%s", `\\.\pipe\long\` + "%s:Zone.Identifier"},
		{`C:\folder\file\` + "%s", `C:\folder\file\` + "%s:Zone.Identifier"},
	}
	for entry in cases {
		given, _ := strings.replace(entry[0], "%s", name, 1, context.temp_allocator)
		expected, _ := strings.replace(entry[1], "%s", name, 1, context.temp_allocator)
		testExpectString(t, savedFileMarkStream(given), expected, "the mark of a long name")
	}
	shorter := strings.concatenate({`\\host\share\`, name[1:]}, context.temp_allocator)
	expected := strings.concatenate({shorter, ":Zone.Identifier"}, context.temp_allocator)
	testExpectString(t, savedFileMarkStream(shorter), expected, "the mark of a name just in reach")
}

// ── Downloads: what a message says about its file ────────────────

// A plaintext file whose bytes are not the ones the message signed never appears: another size
// is refused before a part file exists, another hash once every byte has arrived.
@(test)
testTransferWrongHashIsRefused :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(CHUNK + 200, 15)
	defer delete(content)
	expect := ClientTransferExpect {
		storedSize = u64(len(content)),
		sha256     = transferTestHash(content),
	}
	path := transferTestPath(h, "signed.bin")

	resized := transferTestBlob(60)
	id := ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, resized, path, expect)
	transferTestBeginDownload(h, resized, u64(len(content)) + 1)
	transferTestExpectError(h, id, common.ATTACHMENT_CHANGED_MESSAGE)
	transferTestExpectCancel(h, resized)
	transferTestExpectNoFile(path)

	changed := slice.clone(content)
	defer delete(changed)
	changed[CHUNK + 199] ~= 1
	blobId := transferTestBlob(61)
	id = ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, expect)
	transferTestBeginDownload(h, blobId, u64(len(content)))
	transferTestServeDownload(h, blobId, changed)
	transferTestExpectError(h, id, common.ATTACHMENT_CHANGED_MESSAGE)
	transferTestExpectNoFile(path)
	transferTestSettle(h)
	assert(!transferTestHasEvent(h, id, .Done), "expected no Done for changed bytes")
}

@(private = "file")
TransferTestTampering :: enum {
	Header,
	SecondChunk,
	LastTag,
	SwappedChunks,
	WrongKey,
	WrongHash,
}

// An encrypted file that was changed anywhere is refused and nothing of it stays on disk; until
// then the part file holds only bytes that were authenticated.
@(test)
testTransferTamperedEncryptedDownloadIsRefused :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK + 500, 16)
	defer delete(content)
	key := transferTestFileKey(3)
	SEALED_CHUNK :: common.ATTACHMENT_E2EE_SEALED_CHUNK_MAX
	HEADER :: common.ATTACHMENT_E2EE_HEADER_SIZE
	path := transferTestPath(h, "tampered.bin")
	part := transferTestPath(h, "tampered.bin.part")
	for tampering, index in TransferTestTampering {
		stored := transferTestSealBlob(key, content)
		defer delete(stored)
		expect := ClientTransferExpect {
			storedSize = u64(len(stored)),
			sha256     = transferTestHash(stored),
			encrypted  = true,
			key        = key,
			fileSize   = u64(len(content)),
		}
		// The file chunks that still open before the first bad one.
		intact := 0
		switch tampering {
		case .Header:
			stored[0] += 1
		case .SecondChunk:
			stored[HEADER + SEALED_CHUNK + 1000] ~= 1
			intact = 1
		case .LastTag:
			stored[len(stored) - 1] ~= 1
			intact = 2
		case .SwappedChunks:
			first := stored[HEADER:HEADER + SEALED_CHUNK]
			second := stored[HEADER + SEALED_CHUNK:HEADER + 2 * SEALED_CHUNK]
			slice.swap_between(first, second)
		case .WrongKey:
			expect.key = transferTestFileKey(4)
		case .WrongHash:
			expect.sha256[0] ~= 1
			intact = 3
		}
		blobId := transferTestBlob(u8(70 + index))
		id := ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, expect)
		transferTestBeginDownload(h, blobId, u64(len(stored)))
		// The server sends without waiting; the worker stops acknowledging at the bad chunk.
		written := 0
		for position := 0; position < len(stored); position += CHUNK {
			end := min(position + CHUNK, len(stored))
			transferTestSendPacket(h, .DownloadChunk, blobId, u64(position), stored[position:end])
			transferTestSettle(h)
			if transferTestHasEvent(h, id, .Error) {
				break
			}
			assert(
				!transferTestHasEvent(h, id, .Done),
				fmt.tprintf("expected a changed file refused (%v)", tampering),
			)
			data, err := os.read_entire_file(part, context.allocator)
			defer delete(data)
			assert(err == nil, "expected the part file of a running download")
			written = len(data)
			assert(
				slice.equal(data, content[:written]),
				fmt.tprintf("expected only authenticated bytes on disk (%v)", tampering),
			)
		}
		assert(
			written <= intact * CHUNK,
			fmt.tprintf("expected at most %d chunks written, got %d bytes", intact, written),
		)
		transferTestExpectError(h, id, common.ATTACHMENT_CHANGED_MESSAGE)
		transferTestExpectNoFile(path)
		if tampering != .WrongHash {
			transferTestExpectCancel(h, blobId)
		}
	}
}

// The hash covers the stored blob, not what was written: a file saved with a part of its padding
// (or without its end) is refused by its size, although the blob is the message's.
@(test)
testTransferSavedSizeIsChecked :: proc(t: ^testing.T) {
	content := transferTestContent(CHUNK + 500, 17)
	defer delete(content)
	key := transferTestFileKey(5)
	stored := transferTestSealBlob(key, content)
	defer delete(stored)
	fileSize := u64(len(content))
	for written in ([?]u64{fileSize - 1, fileSize, fileSize + 1, u64(len(stored))}) {
		buffer := make([]u8, common.ATTACHMENT_E2EE_SEALED_CHUNK_MAX)
		defer delete(buffer)
		output := make([]u8, common.ATTACHMENT_E2EE_CHUNK_BYTES)
		defer delete(output)
		opener, openerErr := common.AttachmentOpener_init(key, fileSize, u64(len(stored)), buffer)
		assert(openerErr == .None, "expected the opener to start")
		for position := 0; position < len(stored); {
			consumed, _, err := common.AttachmentOpener_feed(&opener, stored[position:], output)
			assert(err == .None, "expected the blob to open")
			position += consumed
		}
		transfer := ClientTransfer {
			opener  = opener,
			written = written,
			expect  = {
				set        = true,
				storedSize = u64(len(stored)),
				sha256     = transferTestHash(stored),
				encrypted  = true,
				key        = key,
				fileSize   = fileSize,
			},
		}
		testing.expectf(
			t,
			clientTransferDownloadChecks(&transfer) == (written == fileSize),
			"expected only %d written bytes accepted, not %d",
			fileSize,
			written,
		)
	}
}

@(private = "file")
TransferTestLocalFailure :: enum {
	EmptyStart,
	LateStart,
	OtherSize,
	OtherLayout,
	NoPartFile,
	UnexpectedChunk,
	TamperedChunk,
	WrongHash, // the last byte has arrived, so the server is done with it already
}

// The server keeps a download open until its last chunk is acknowledged, holds one of the
// session's slots for it and refuses the blob again meanwhile. So a download this client gives
// up on is cancelled there too, and saving the file again works.
@(test)
testTransferFailedDownloadIsCancelledOnTheServer :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(3 * CHUNK, 19)
	defer delete(content)
	key := transferTestFileKey(5)
	stored := transferTestSealBlob(key, content)
	defer delete(stored)
	expect := ClientTransferExpect {
		storedSize = u64(len(stored)),
		sha256     = transferTestHash(stored),
		encrypted  = true,
		key        = key,
		fileSize   = u64(len(content)),
	}
	for failure, index in TransferTestLocalFailure {
		blobId := transferTestBlob(u8(90 + index))
		path := transferTestPath(h, "given-up.bin")
		wanted := expect
		message := common.ATTACHMENT_CHANGED_MESSAGE
		beginSize, beginOffset := u64(len(stored)), u64(0)
		#partial switch failure {
		case .EmptyStart:
			beginSize = 0
			message = "unexpected download start"
		case .LateStart:
			beginOffset = CHUNK
			message = "unexpected download start"
		case .OtherSize:
			beginSize += 1
		case .OtherLayout:
			// The stored size is the message's, but no file of that size seals to it.
			wanted.fileSize = 1
		case .NoPartFile:
			path = transferTestPath(h, "no-such-directory/given-up.bin")
			message = fmt.tprintf("cannot write %s.part: %v", path, os.General_Error.Not_Exist)
		case .UnexpectedChunk:
			message = "the server sent an unexpected chunk"
		case .WrongHash:
			wanted.sha256[0] ~= 1
		}
		id := ClientTransferWorker_downloadVerified(h.worker, SERVER_ID, blobId, path, wanted)
		transferTestBeginDownload(h, blobId, beginSize, beginOffset)
		#partial switch failure {
		case .UnexpectedChunk:
			transferTestSendPacket(h, .DownloadChunk, blobId, CHUNK, stored[CHUNK:2 * CHUNK])
		case .TamperedChunk:
			changed := slice.clone(stored[:CHUNK])
			defer delete(changed)
			transferTestServeDownload(h, blobId, changed)
			// The first file chunk ends in the second wire chunk.
			changed[0] ~= 1
			transferTestSendPacket(h, .DownloadChunk, blobId, CHUNK, changed)
		case .WrongHash:
			transferTestServeDownload(h, blobId, stored)
		}
		transferTestExpectError(h, id, message)
		if failure != .WrongHash {
			transferTestExpectCancel(h, blobId)
		}
		transferTestExpectQuiet(h)
		transferTestExpectNoFile(path)
	}
}

// ── Round trips ──────────────────────────────────────────────────

// File sizes on and beside the borders of a chunk and of the window.
@(private = "file")
TRANSFER_TEST_SIZES := [?]int {
	0,
	1,
	CHUNK - 1,
	CHUNK,
	CHUNK + 1,
	2 * CHUNK - 1,
	2 * CHUNK,
	2 * CHUNK + 1,
	WINDOW * CHUNK,
	WINDOW * CHUNK + 1,
	4 * 1024 * 1024 + 1, // sealed, its last chunk holds only padding
}

// #197: once a file's key went through the worker's queues (the upload's Done event, the
// download's command), no copy is left in them, not even behind their end.
@(private = "file")
transferTestQueuesHoldNoKey :: proc(
	h: ^TransferTestHarness,
	key: common.AttachmentFileKey,
	loc := #caller_location,
) {
	if key == {} {
		return // a plaintext file
	}
	sync.mutex_lock(&h.worker.mutex)
	defer sync.mutex_unlock(&h.worker.mutex)
	for event in raw_data(h.worker.events)[:cap(h.worker.events)] {
		assert(event.key != key, "expected no file key left among the events", loc)
	}
	for command in raw_data(h.worker.commands)[:cap(h.worker.commands)] {
		assert(command.expect.key != key, "expected no file key left among the commands", loc)
	}
}

// What an upload stores, a download for a message saves again, byte for byte. The download
// arrives once in whole chunks and once in pieces that fit no chunk border.
@(private = "file")
transferTestRoundTrips :: proc(encrypted: bool) {
	h := transferTestStart()
	defer transferTestStop(h)
	for size, index in TRANSFER_TEST_SIZES {
		if size == 0 && !encrypted {
			continue // refused: testTransferRefusesAnEmptyPlaintextFile
		}
		content := transferTestContent(size, u64(100 + size))
		defer delete(content)
		path := transferTestPath(h, fmt.tprintf("source-%d.bin", size))
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(u8(80 + index))
		id, storedSize := transferTestBeginUpload(h, path, blobId, encrypted)
		expectedSize := u64(size)
		if encrypted {
			layout, layoutOK := common.attachmentEncryptedLayout(u64(size))
			assert(layoutOK, "expected a layout")
			expectedSize = layout.storedSize
		}
		assert(
			storedSize == expectedSize,
			fmt.tprintf("expected %d bytes announced, got %d", expectedSize, storedSize),
		)
		stored := make([dynamic]u8, 0, int(storedSize))
		defer delete(stored)
		transferTestCompleteUpload(h, blobId, &stored, storedSize)
		uploaded := transferTestWaitEvent(h, id, .Done)
		defer ClientTransferEvent_deinit(&uploaded)
		transferTestQueuesHoldNoKey(h, uploaded.key)
		assert(
			uploaded.encrypted == encrypted && uploaded.fileSize == u64(size),
			fmt.tprintf("expected the upload of %d bytes reported, got %v", size, uploaded),
		)
		if !encrypted {
			assert(slice.equal(stored[:], content), "expected the file itself stored")
		}

		for pieceBytes in ([?]int{CHUNK, 40_009}) {
			saved := transferTestPath(h, fmt.tprintf("saved-%d-%d.bin", size, pieceBytes))
			saveID := ClientTransferWorker_downloadVerified(
				h.worker,
				SERVER_ID,
				blobId,
				saved,
				{
					storedSize = storedSize,
					sha256 = uploaded.sha256,
					encrypted = encrypted,
					key = uploaded.key,
					fileSize = u64(size),
				},
			)
			transferTestBeginDownload(h, blobId, storedSize)
			transferTestServeDownload(h, blobId, stored[:], pieceBytes = pieceBytes)
			downloaded := transferTestWaitEvent(h, saveID, .Done)
			defer ClientTransferEvent_deinit(&downloaded)
			transferTestQueuesHoldNoKey(h, uploaded.key)
			assert(
				transferTestFileIs(saved, content),
				fmt.tprintf("expected the %d byte file back", size),
			)
			assert(
				downloaded.encrypted == encrypted &&
				downloaded.fileSize == u64(size) &&
				downloaded.sha256 == uploaded.sha256,
				fmt.tprintf("expected the download of %d bytes reported, got %v", size, downloaded),
			)
			assert(!os.exists(fmt.tprintf("%s.part", saved)), "expected no part file left")
		}
	}
	transferTestExpectQuiet(h)
}

@(test)
testTransferPlaintextRoundTrip :: proc(t: ^testing.T) {
	_ = t
	transferTestRoundTrips(false)
}

@(test)
testTransferEncryptedRoundTrip :: proc(t: ^testing.T) {
	_ = t
	transferTestRoundTrips(true)
}

// The server stores no empty blob, so an empty file goes up only sealed (its blob has a header
// and a tag); as plaintext it is refused before the server hears of it.
@(test)
testTransferRefusesAnEmptyPlaintextFile :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	path := transferTestPath(h, "empty.bin")
	transferTestWriteFile(path, nil)
	id := ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path)
	transferTestExpectError(h, id, "the file is empty or unreadable")
	transferTestExpectQuiet(h)
}

// ── Pictures (#142, pictures.odin) ───────────────────────────────

// From a message in view to its bytes in memory, and to a file: saved while the picture loads,
// with one download for both, and later from memory, when the server is gone.
@(test)
testTransferShowsAndSavesAPicture :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	State_roomSummary(&state, SERVER_ID, 5).access = .MemberInvite
	state.pictures.statusOverride = .Ready

	content := transferTestContent(2 * CHUNK + 9, 95)
	defer delete(content)
	key := transferTestFileKey(9)
	stored := transferTestSealBlob(key, content)
	defer delete(stored)
	blobId := transferTestBlob(95)
	entry := RoomMessageEntry {
		security = {protection = .Encrypted},
	}
	entry.id = 12
	append(
		&entry.files,
		MessageFile {
			blobId = blobId,
			storedSize = u64(len(stored)),
			fileSize = u64(len(content)),
			sha256 = transferTestHash(stored),
			name = strings.clone("meme.png"),
			mediaType = strings.clone("image/png"),
			encrypted = true,
			key = key,
		},
	)
	room := ServerRoomCache_roomCache(State_serverRoomCache(&state, SERVER_ID), 5)
	append(&room.messages, entry)

	ref := AttachmentFileRef {
		serverID       = SERVER_ID,
		kind           = .Room,
		conversationID = 5,
		messageID      = 12,
	}
	now := time.tick_now()
	State_setPicturesInView(&state, {ref}, now)
	State_pollPictures(&state, time.tick_add(now, time.Second))
	transferTestBeginDownload(h, blobId, u64(len(stored)))
	transferTestServeDownload(h, blobId, stored[:CHUNK])
	path := transferTestPath(h, "meme.png")
	first, problem := State_downloadMessageAttachment(&state, SERVER_ID, 5, 0, 12, 0, path)
	assert(problem == "", problem)
	transferTestExpectQuiet(h)
	transferTestServeDownload(h, blobId, stored, offset = CHUNK)
	done := transferTestWaitEvent(h, first, .Done)
	ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(path, content), "expected the opened file saved")
	transferTestSettle(h)
	assert(slice.equal(State_pictureBytes(&state, ref), content), "expected the picture's bytes")
	load := State_picture(&state, ref)
	assert(
		load.status == .Loaded && load.bytes == u64(len(stored)) && load.total == load.bytes,
		fmt.tprintf("expected the whole picture loaded, got %v of %v", load.bytes, load.total),
	)
	for event in h.events {
		assert(!event.toMemory, "expected a picture's events kept from the attachments")
	}

	transferTestDisconnect(h)
	later := transferTestPath(h, "later.png")
	second, laterProblem := State_downloadMessageAttachment(&state, SERVER_ID, 5, 0, 12, 0, later)
	assert(laterProblem == "", laterProblem)
	done = transferTestWaitEvent(h, second, .Done)
	ClientTransferEvent_deinit(&done)
	assert(transferTestFileIs(later, content), "expected the file saved from memory")
}

// ── The composer's Retry (#140) ──────────────────────────────────

// A client in room 5 whose chips use the harness's worker.
@(private = "file")
transferTestComposer :: proc(h: ^TransferTestHarness, state: ^State) {
	state^ = testUpdateStateForServer(testDirectServer(SERVER_ID))
	testPrepareRoomSend(state, SERVER_ID, 9)
	uiTestListRooms(state, common.ROOM_PERMISSIONS_DEFAULT, {5}, serverID = SERVER_ID)
	State_serverConnection(state, SERVER_ID).attachmentLimits = {
		enabled  = true,
		maxBytes = 100 * CHUNK,
	}
	state.transferWorker = h.worker
	h.composer = state
}

@(private = "file")
transferTestComposerEnd :: proc(h: ^TransferTestHarness, state: ^State) {
	h.composer = nil
	// The harness stops the worker.
	state.transferWorker = nil
	State_deinit(state)
}

// Room 5's only chip once it has status.
@(private = "file")
transferTestWaitChip :: proc(
	h: ^TransferTestHarness,
	status: ComposerFileStatus,
	loc := #caller_location,
) -> ^ComposerFile {
	start := time.tick_now()
	for {
		assert(len(h.composer.composerFiles) == 1, "expected one chip", loc)
		file := &h.composer.composerFiles[0]
		if file.status == status {
			return file
		}
		assert(
			time.tick_since(start) < WAIT_LIMIT,
			fmt.tprintf("expected a chip that is %v, got %v", status, file^),
			loc,
		)
		transferTestPump(h)
	}
}

// Attaches path to room 5 and answers its begin with Ready. Returns the size it announced.
@(private = "file")
transferTestAttach :: proc(
	h: ^TransferTestHarness,
	path: string,
	blobId: common.AttachmentBlobID,
	loc := #caller_location,
) -> u64 {
	reason := State_composerAddFile(h.composer, SERVER_ID, 5, 0, path)
	assert(len(reason) == 0, fmt.tprintf("expected the file attached, got %q", reason), loc)
	return transferTestAnswerBegin(h, blobId, loc)
}

@(private = "file")
transferTestAnswerBegin :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	loc := #caller_location,
) -> u64 {
	begin := transferTestTakeControl(
		h,
		.ClientAttachmentUploadBegin,
		common.ClientAttachmentUploadBeginPayload,
		loc,
	)
	assert(begin.roomId == 5, "expected an upload to room 5", loc)
	transferTestReady(h, blobId, 0, begin.requestId)
	return begin.size
}

@(private = "file")
transferTestTakeResume :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	loc := #caller_location,
) {
	resume := transferTestTakeControl(
		h,
		.ClientAttachmentUploadResume,
		common.ClientAttachmentUploadResumePayload,
		loc,
	)
	assert(resume.blobId == blobId, "expected the same blob resumed", loc)
}

@(private = "file")
transferTestRefuse :: proc(
	h: ^TransferTestHarness,
	blobId: common.AttachmentBlobID,
	message: string,
) {
	transferTestAnswer(
		h,
		.ServerAttachmentRefused,
		common.ServerAttachmentRefusedPayload{blobId = blobId, message = message},
	)
}

// Whether the worker still holds an upload it could resume. Call it after a settle.
@(private = "file")
transferTestHoldsUpload :: proc(h: ^TransferTestHarness, blobId: common.AttachmentBlobID) -> bool {
	for transfer in h.worker.transfers {
		if transfer.direction == .Upload && transfer.hasBlobId && transfer.blobId == blobId {
			return true
		}
	}
	return false
}

// While this process still has the transfer, Retry goes on where the server stopped, with the
// same blob; a server that has not let go of the old transfer yet only means another Retry.
@(test)
testComposerRetryResumesTheUpload :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	content := transferTestContent(3 * CHUNK, 31)
	defer delete(content)
	path := transferTestPath(h, "notes.txt")
	transferTestWriteFile(path, content)
	blobId := transferTestBlob(41)
	size := transferTestAttach(h, path, blobId)
	stored := make([dynamic]u8, 0, len(content))
	defer delete(stored)
	transferTestStoreChunk(h, blobId, &stored)
	transferTestReconnect(h)
	file := transferTestWaitChip(h, .Failed)
	assert(
		file.retry == .Resume && State_composerCanRetryFile(&state, file),
		fmt.tprintf("expected Retry after a lost connection, got %v", file^),
	)
	h.taken = len(h.packets)

	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	transferTestTakeResume(h, blobId)
	transferTestRefuse(h, blobId, common.ATTACHMENT_ALREADY_ACTIVE_MESSAGE)
	file = transferTestWaitChip(h, .Failed)
	assert(
		file.retry == .Resume && file.error == common.ATTACHMENT_ALREADY_ACTIVE_MESSAGE,
		fmt.tprintf("expected the upload still there to resume, got %v", file^),
	)
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	// A second click before the chip is drawn again changes nothing.
	resumedID := state.composerFiles[0].transferID
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	file = &state.composerFiles[0]
	assert(
		file.transferID == resumedID && file.status == .Uploading && file.blobId == blobId,
		fmt.tprintf("expected the one resume to go on, got %v", file^),
	)
	transferTestTakeResume(h, blobId)
	transferTestReady(h, blobId, CHUNK)
	transferTestCompleteUpload(h, blobId, &stored, size)
	file = transferTestWaitChip(h, .Ready)
	upload := State_findUploadedAttachment(&state, SERVER_ID, blobId)
	assert(
		file.blobId == blobId &&
		upload != nil &&
		upload.name == "notes.txt" &&
		len(state.attachmentPendingUploads) == 0 &&
		slice.equal(stored[:], content),
		fmt.tprintf("expected the resumed upload ready to send, got %v", file^),
	)
	transferTestExpectQuiet(h)
}

// The chip says the same about a lost connection whoever notices it first, and Retry goes on.
@(test)
testComposerLostConnectionReadsTheSame :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	for noticed in TransferTestNoticed {
		h := transferTestStart()
		defer transferTestStop(h)
		state: State
		transferTestComposer(h, &state)
		defer transferTestComposerEnd(h, &state)
		content := transferTestContent((WINDOW + 3) * CHUNK, 32)
		defer delete(content)
		path := transferTestPath(h, "notes.txt")
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(42)
		size := transferTestAttach(h, path, blobId)
		stored := make([dynamic]u8, 0, len(content))
		defer delete(stored)
		transferTestStoreChunk(h, blobId, &stored)
		transferTestLoseSession(h, noticed, .UploadAck, blobId, 0)
		file := transferTestWaitChip(h, .Failed)
		assert(
			file.error == "The connection was lost; try again" && file.retry == .Resume,
			fmt.tprintf("expected the lost connection on the chip (%v), got %v", noticed, file^),
		)
		if noticed != .BySendAfterReconnect {
			transferTestNewSession(h)
		}
		h.taken = len(h.packets)
		State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
		transferTestTakeResume(h, blobId)
		transferTestReady(h, blobId, CHUNK)
		transferTestCompleteUpload(h, blobId, &stored, size)
		_ = transferTestWaitChip(h, .Ready)
		assert(slice.equal(stored[:], content), fmt.tprintf("expected the file: %v", noticed))
	}
}

// What cannot be resumed is uploaded again: the server gave the blob up meanwhile (the new
// upload then starts by itself), or the file changed, whose rest must not follow the start of
// the old one. The old blob is cancelled either way, and the worker forgets it.
@(test)
testComposerRetryUploadsAgainWhenItCannotResume :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	content := transferTestContent(2 * CHUNK, 32)
	defer delete(content)
	path := transferTestPath(h, "notes.txt")
	transferTestWriteFile(path, content)
	first, second, third := transferTestBlob(42), transferTestBlob(43), transferTestBlob(44)
	_ = transferTestAttach(h, path, first)
	transferTestReconnect(h)
	_ = transferTestWaitChip(h, .Failed)
	h.taken = len(h.packets)

	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	transferTestTakeResume(h, first)
	transferTestRefuse(h, first, common.ATTACHMENT_NOT_FOUND_MESSAGE)
	transferTestExpectCancel(h, first)
	_ = transferTestAnswerBegin(h, second)
	transferTestSettle(h)
	file := transferTestWaitChip(h, .Uploading)
	assert(
		file.blobId == second &&
		len(state.attachmentPendingUploads) == 1 &&
		!transferTestHoldsUpload(h, first),
		fmt.tprintf("expected a new upload in the old one's place, got %v", file^),
	)

	// The file changes while the connection is lost.
	transferTestReconnect(h)
	_ = transferTestWaitChip(h, .Failed)
	h.taken = len(h.packets)
	changed := transferTestContent(CHUNK + 10, 33)
	defer delete(changed)
	transferTestWriteFile(path, changed)
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	transferTestExpectCancel(h, second)
	size := transferTestAnswerBegin(h, third)
	assert(size == u64(len(changed)), fmt.tprintf("expected the new size, got %d", size))
	stored := make([dynamic]u8, 0, len(changed))
	defer delete(stored)
	transferTestCompleteUpload(h, third, &stored, size)
	file = transferTestWaitChip(h, .Ready)
	assert(
		file.blobId == third &&
		file.fileSize == u64(len(changed)) &&
		slice.equal(stored[:], changed) &&
		len(state.attachmentUploads) == 1 &&
		len(state.attachmentPendingUploads) == 0,
		fmt.tprintf("expected the changed file uploaded, got %v", file^),
	)
	transferTestExpectQuiet(h)
}

// Either sign of another file, its size or the time of its last change, is enough for a new
// upload.
@(test)
testComposerRetryNeverResumesAChangedFile :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	content := transferTestContent(2 * CHUNK, 36)
	defer delete(content)
	path := transferTestPath(h, "notes.txt")
	for sizeChanges, index in ([?]bool{true, false}) {
		transferTestWriteFile(path, content)
		first, second := transferTestBlob(u8(51 + 2 * index)), transferTestBlob(u8(52 + 2 * index))
		_ = transferTestAttach(h, path, first)
		transferTestReconnect(h)
		modified := transferTestWaitChip(h, .Failed).modified
		h.taken = len(h.packets)
		if sizeChanges {
			transferTestWriteFile(path, content[:len(content) - 1])
		} else {
			modified = time.time_add(modified, time.Second)
		}
		timeErr := os.change_times(path, modified, modified)
		assert(timeErr == nil, fmt.tprintf("expected the file's time set, got %v", timeErr))

		State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
		file := &state.composerFiles[0]
		assert(
			(file.fileSize != u64(len(content))) == sizeChanges && file.modified == modified,
			fmt.tprintf("expected only one of the two changed, got %v", file^),
		)
		transferTestExpectCancel(h, first)
		size := transferTestAnswerBegin(h, second)
		assert(size == file.fileSize, fmt.tprintf("expected the whole file again, got %d", size))
		for !state.composerFiles[0].hasBlobId {
			transferTestPump(h)
		}
		State_composerRemoveFile(&state, SERVER_ID, 5, 0, 0)
		transferTestExpectCancel(h, second)
		transferTestSettle(h)
		h.taken = len(h.packets)
		h.inFlight = 0
	}
}

// A direct conversation: its file was sealed while the peer's key was on its way, and the peer
// turned out to have none. While nothing can be sent there is no Retry; with the plaintext
// switch on, Retry uploads the file again, signed, since the sealed upload fits no message.
@(test)
testComposerRetryFollowsTheConversationsEncryption :: proc(t: ^testing.T) {
	_ = t
	// The key answer below must not meet another test's bridge.
	sync.mutex_lock(&e2eeSendBridgeTestMutex)
	defer sync.mutex_unlock(&e2eeSendBridgeTestMutex)
	defer free_all(context.temp_allocator)
	PEER :: 12
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	content := transferTestContent(2 * CHUNK, 37)
	defer delete(content)
	path := transferTestPath(h, "notes.txt")
	transferTestWriteFile(path, content)
	takeBegin :: proc(h: ^TransferTestHarness, encrypted: bool, loc := #caller_location) -> u32 {
		begin := transferTestTakeControl(
			h,
			.ClientAttachmentUploadBegin,
			common.ClientAttachmentUploadBeginPayload,
			loc,
		)
		assert(
			begin.recipientUserId == PEER && begin.encrypted == encrypted,
			fmt.tprintf("expected an upload with encrypted %v, got %v", encrypted, begin),
			loc,
		)
		return begin.requestId
	}

	sealed, signed := transferTestBlob(55), transferTestBlob(56)
	reason := State_composerAddFile(&state, SERVER_ID, 0, PEER, path)
	assert(len(reason) == 0, fmt.tprintf("expected the file attached, got %q", reason))
	transferTestReady(h, sealed, 0, takeBegin(h, true))
	transferTestReconnect(h)
	file := transferTestWaitChip(h, .Failed)
	assert(
		file.retry == .Resume && file.encrypted && State_composerCanRetryFile(&state, file),
		fmt.tprintf("expected a sealed upload to resume, got %v", file^),
	)
	h.taken = len(h.packets)

	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = SERVER_ID,
	}
	append(&event.missingUserIDs, PEER)
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	assert(!State_directCanSend(&state, SERVER_ID, PEER), "expected the conversation blocked")
	assert(!State_composerCanRetryFile(&state, file), "expected no Retry while nothing can be sent")
	State_composerRetryFile(&state, SERVER_ID, 0, PEER, 0)
	transferTestExpectQuiet(h)
	assert(file.status == .Failed, fmt.tprintf("expected the chip left alone, got %v", file^))

	State_setDirectFallback(&state, SERVER_ID, PEER, true)
	State_confirmDirectFallback(&state, SERVER_ID, PEER)
	assert(State_composerCanRetryFile(&state, file), "expected Retry with the switch on")
	State_composerRetryFile(&state, SERVER_ID, 0, PEER, 0)
	transferTestExpectCancel(h, sealed)
	transferTestReady(h, signed, 0, takeBegin(h, false))
	stored := make([dynamic]u8, 0, len(content))
	defer delete(stored)
	transferTestCompleteUpload(h, signed, &stored, u64(len(content)))
	file = transferTestWaitChip(h, .Ready)
	assert(
		file.blobId == signed && !file.encrypted && slice.equal(stored[:], content),
		fmt.tprintf("expected the file uploaded as it is, got %v", file^),
	)
	transferTestExpectQuiet(h)
}

// The server swept a finished upload that waited too long for its message, so it refuses the
// message for its files: the chip comes back with Retry, which uploads the file again.
@(test)
testRefusedFilesUploadAgain :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	content := transferTestContent(CHUNK + 5, 38)
	defer delete(content)
	path := transferTestPath(h, "notes.txt")
	transferTestWriteFile(path, content)
	stored := make([dynamic]u8, 0, len(content))
	defer delete(stored)
	swept, fresh := transferTestBlob(57), transferTestBlob(58)
	// Room for the file once, beside 3 bytes of others.
	quota := &State_serverConnection(&state, SERVER_ID).attachmentLimits
	quota.usedBytes = 3
	quota.quotaBytes = 3 + u64(len(content))
	size := transferTestAttach(h, path, swept)
	transferTestCompleteUpload(h, swept, &stored, size)
	file := transferTestWaitChip(h, .Ready)

	// Sent, and refused by the server.
	messageID := common.ClientMessageID{0 = 7}
	State_noteSentMessage(&state, SERVER_ID, 5, 0, messageID, "see the notes", {swept})
	ComposerFile_deinit(file)
	clear(&state.composerFiles)
	State_messageRefused(&state, SERVER_ID, messageID, common.ATTACHMENT_BIND_REFUSED_MESSAGE)
	file = &state.composerFiles[0]
	blocked, reason := State_composerSendGate(&state, SERVER_ID, 5, 0)
	assert(
		len(state.composerFiles) == 1 &&
		file.status == .Failed &&
		file.name == "notes.txt" &&
		file.error == ATTACHMENT_RETURNED_REFUSED_TEXT &&
		State_composerCanRetryFile(&state, file) &&
		blocked &&
		reason == "Retry or remove the file that could not be uploaded to send",
		fmt.tprintf("expected the file back with Retry, got %v and %q", file^, reason),
	)
	assert(
		len(state.attachmentUploads) == 0,
		"expected the refused upload forgotten with its file key",
	)
	// The server does not have it any more, so its quota has room for it again.
	limits := &State_serverConnection(&state, SERVER_ID).attachmentLimits
	assert(
		limits.usedBytes == 3,
		fmt.tprintf("expected only the other files counted, got %d", limits.usedBytes),
	)

	clear(&stored)
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	size = transferTestAnswerBegin(h, fresh)
	transferTestCompleteUpload(h, fresh, &stored, size)
	file = transferTestWaitChip(h, .Ready)
	assert(
		file.blobId == fresh &&
		slice.equal(stored[:], content) &&
		len(state.attachmentUploads) == 1 &&
		state.attachmentUploads[0].blobId == fresh,
		fmt.tprintf("expected the file uploaded again, got %v", file^),
	)
	transferTestExpectQuiet(h)
}

// ── Photos without their details (#287) ──────────────────────────

// A PNG that says it is width x height, of pixelBytes image bytes in two chunks, with a text that
// says SECRET before, between and after them, and the same file without the texts. Both are owned.
@(private = "file")
transferTestPhoto :: proc(
	pixelBytes: int,
	seed: u64,
	width: u32 = 8,
	height: u32 = 6,
) -> (
	photo, clean: []u8,
) {
	chunk :: proc(file: ^[dynamic]u8, kind: string, data: []u8) {
		length := u32(len(data))
		append(file, u8(length >> 24), u8(length >> 16), u8(length >> 8), u8(length))
		start := len(file)
		append(file, kind)
		append(file, ..data)
		sum := hash.crc32(file[start:])
		append(file, u8(sum >> 24), u8(sum >> 16), u8(sum >> 8), u8(sum))
	}
	pixels := transferTestContent(pixelBytes, seed)
	defer delete(pixels)
	secret := strings.repeat("SECRET place, ", 700, context.temp_allocator)
	text := strings.concatenate({"Comment\x00", secret}, context.temp_allocator)
	header := [13]u8{8 = 8, 9 = 2}
	endian.unchecked_put_u32be(header[0:], width)
	endian.unchecked_put_u32be(header[4:], height)
	files: [2][dynamic]u8
	for &file, index in files {
		append(&file, 0x89, 'P', 'N', 'G', '\r', '\n', 0x1A, '\n')
		chunk(&file, "IHDR", header[:])
		for part in 0 ..< 3 {
			if index == 0 {
				chunk(&file, "tEXt", transmute([]u8)text)
			}
			if part < 2 {
				half := pixelBytes / 2
				chunk(&file, "IDAT", part == 0 ? pixels[:half] : pixels[half:])
			}
		}
		chunk(&file, "IEND", nil)
	}
	return files[0][:], files[1][:]
}

// Starts an upload without details to room 5 and answers its begin.
@(private = "file")
transferTestBeginPhoto :: proc(
	h: ^TransferTestHarness,
	path: string,
	blobId: common.AttachmentBlobID,
	encrypted: bool,
	loc := #caller_location,
) -> (
	id: int,
	size: u64,
) {
	id = ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, encrypted, true)
	return id, transferTestAnswerBegin(h, blobId, loc)
}

// The size and hash the server gets are the cleaned file's, plaintext or sealed, also when most
// chunks lie across a place where something was left out. The file on disk stays as it was.
@(test)
testPhotosGoUpWithoutTheirDetails :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	path := transferTestPath(h, "holiday.png")
	tag := u8(120)
	for pixelBytes in ([?]int{10, CHUNK, 3 * CHUNK + 17}) {
		photo, clean := transferTestPhoto(pixelBytes, u64(pixelBytes))
		defer delete(photo)
		defer delete(clean)
		transferTestWriteFile(path, photo)
		for encrypted in ([?]bool{false, true}) {
			tag += 1
			blobId := transferTestBlob(tag)
			id, size := transferTestBeginPhoto(h, path, blobId, encrypted)
			stored := make([dynamic]u8, 0, int(size))
			defer delete(stored)
			transferTestCompleteUpload(h, blobId, &stored, size)
			done := transferTestWaitEvent(h, id, .Done)
			defer ClientTransferEvent_deinit(&done)
			assert(
				done.fileSize == u64(len(clean)) && done.detailsRemoved == {.Text},
				fmt.tprintf("expected the text reported as left out, got %v", done),
			)
			assert(
				done.width == 8 && done.height == 6,
				fmt.tprintf("expected the picture's size, got %d x %d", done.width, done.height),
			)
			sent := stored[:]
			if encrypted {
				sent = transferTestOpenBlob(done.key, len(clean), stored[:])
			}
			defer if encrypted {
				delete(sent)
			}
			assert(slice.equal(sent, clean), "expected the cleaned photo stored")
			assert(transferTestFileIs(path, photo), "expected the photo on disk unchanged")
		}
	}

	// Asked for as it is, and a file that is no picture, go up byte for byte.
	photo, clean := transferTestPhoto(100, 1)
	defer delete(photo)
	defer delete(clean)
	notes := transmute([]u8)string("SECRET notes that are no picture")
	for content, index in ([?][]u8{photo, notes}) {
		transferTestWriteFile(path, content)
		blobId := transferTestBlob(u8(130 + index))
		id := ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, false, index == 1)
		size := transferTestAnswerBegin(h, blobId)
		stored := make([dynamic]u8, 0, int(size))
		defer delete(stored)
		transferTestCompleteUpload(h, blobId, &stored, size)
		done := transferTestWaitEvent(h, id, .Done)
		defer ClientTransferEvent_deinit(&done)
		assert(
			slice.equal(stored[:], content) && done.detailsRemoved == {},
			"expected the file sent as it is",
		)
	}
	transferTestExpectQuiet(h)
}

// The size a message states is the picture's as it is shown, whether its details went or not. A
// file that is no picture, one that ends too early and one with a side no message can state have
// none, and are sent all the same.
@(test)
testUploadsKnowTheirPicturesSize :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	long, longClean := transferTestPhoto(100, 7, 65_535, 1)
	defer delete(long)
	defer delete(longClean)
	tooLong, tooLongClean := transferTestPhoto(100, 7, 65_536, 1)
	defer delete(tooLong)
	defer delete(tooLongClean)
	turned := #load("picture/testdata/photo.jpg", []u8)
	path := transferTestPath(h, "holiday.jpg")
	for test, index in ([?]struct {
			file:          []u8,
			cleaned:       bool,
			width, height: u16,
		} {
			{turned, true, 16, 24},
			{turned, false, 16, 24},
			{long, true, 65_535, 1},
			{tooLong, true, 0, 0},
			{tooLong, false, 0, 0},
			{turned[:20], false, 0, 0},
			{transmute([]u8)string("notes that are no picture"), true, 0, 0},
			{{'G'}, false, 0, 0},
		}) {
		transferTestWriteFile(path, test.file)
		blobId := transferTestBlob(u8(190 + index))
		id := ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, false, test.cleaned)
		size := transferTestAnswerBegin(h, blobId)
		stored := make([dynamic]u8, 0, int(size))
		defer delete(stored)
		transferTestCompleteUpload(h, blobId, &stored, size)
		done := transferTestWaitEvent(h, id, .Done)
		defer ClientTransferEvent_deinit(&done)
		assert(
			done.width == test.width && done.height == test.height,
			fmt.tprintf("file %d: got %d x %d", index, done.width, done.height),
		)
	}
	// One that is too large is refused without a look at its header, which may be as long.
	transferTestWriteFile(path, turned)
	limits := common.AttachmentLimits{enabled = true, maxBytes = u64(len(turned)) - 1}
	id := ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, false, false, limits)
	refused := transferTestWaitEvent(h, id, .Error)
	defer ClientTransferEvent_deinit(&refused)
	assert(refused.message == common.ATTACHMENT_TOO_LARGE_MESSAGE, "expected it too large")
	assert(refused.width == 0 && refused.height == 0, "expected its size not read")
	transferTestExpectQuiet(h)
}

// A photo whose details cannot be found is refused before the server hears of it, and so is one
// that is too large or over the quota. It counts with the size it is sent with.
@(test)
testPhotosAreRefusedBeforeTheServerHears :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	photo, clean := transferTestPhoto(1000, 2)
	defer delete(photo)
	defer delete(clean)
	path := transferTestPath(h, "holiday.png")
	transferTestWriteFile(path, photo[:len(photo) - 1])
	id := ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, false, true)
	transferTestExpectError(h, id, PHOTO_DETAILS_UNREADABLE_MESSAGE)

	transferTestWriteFile(path, photo)
	size := u64(len(clean))
	layout, layoutOK := common.attachmentEncryptedLayout(size)
	assert(layoutOK, "expected a layout")
	for encrypted in ([?]bool{false, true}) {
		stored := encrypted ? layout.storedSize : size
		cases := [?]struct {
			limits:  common.AttachmentLimits,
			message: string,
		} {
			{{enabled = true, maxBytes = stored - 1}, common.ATTACHMENT_TOO_LARGE_MESSAGE},
			{
				{enabled = true, maxBytes = stored, quotaBytes = stored + 9, usedBytes = 10},
				common.ATTACHMENT_QUOTA_MESSAGE,
			},
			{{enabled = true, maxBytes = stored, quotaBytes = stored + 10, usedBytes = 10}, ""},
			// The harness leaves both checks to the server.
			{{maxBytes = 1, quotaBytes = 1}, ""},
		}
		for entry, index in cases {
			id = ClientTransferWorker_upload(
				h.worker,
				SERVER_ID,
				5,
				0,
				path,
				encrypted,
				true,
				entry.limits,
			)
			if len(entry.message) > 0 {
				transferTestExpectError(h, id, entry.message)
				continue
			}
			blobId := transferTestBlob(u8(140 + index + (encrypted ? 10 : 0)))
			begun := transferTestAnswerBegin(h, blobId)
			assert(begun == stored, fmt.tprintf("expected %d bytes begun, got %d", stored, begun))
			ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
			transferTestExpectCancel(h, blobId)
			transferTestExpectError(h, id, "cancelled")
			transferTestSettle(h)
			h.taken = len(h.packets)
			h.inFlight = 0
		}
	}
	transferTestExpectQuiet(h)
}

// The parts to send were chosen for the photo as it was. Once it changes, nothing more of it goes
// out: neither in the running upload, nor in a resume, plaintext or sealed.
@(test)
testChangedPhotosAreNotSent :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	photo, clean := transferTestPhoto(12 * CHUNK, 3)
	defer delete(photo)
	defer delete(clean)
	changed := slice.clone(photo)
	defer delete(changed)
	slice.fill(changed, 'S')
	for encrypted in ([?]bool{false, true}) {
		for resumes in ([?]bool{false, true}) {
			h := transferTestStart()
			defer transferTestStop(h)
			path := transferTestPath(h, "holiday.png")
			transferTestWriteFile(path, photo)
			blobId := transferTestBlob(160)
			id, size := transferTestBeginPhoto(h, path, blobId, encrypted)
			stored := make([dynamic]u8, 0, int(size))
			defer delete(stored)
			transferTestStoreChunk(h, blobId, &stored)
			transferTestSettle(h)
			sent := len(h.packets)
			if resumes {
				transferTestReconnect(h)
				transferTestExpectError(h, id, "connection lost")
			}
			info, statErr := os.stat(path, context.temp_allocator)
			assert(statErr == nil, "expected the photo's time")
			transferTestWriteFile(path, changed)
			later := time.time_add(info.modification_time, time.Second)
			assert(os.change_times(path, later, later) == nil, "expected the time set")
			if resumes {
				id = ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
			} else {
				transferTestSendPacket(h, .UploadAck, blobId, 0)
			}
			transferTestExpectError(h, id, PHOTO_CHANGED_MESSAGE)
			transferTestSettle(h)
			assert(len(h.packets) == sent, "expected nothing of the changed photo sent")
		}
	}
}

// Retry on a photo's chip goes on with the upload after a lost connection, and the chip tells
// what was left out and how large the photo is without it.
@(test)
testPhotoChipsResumeAndTellWhatWent :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	photo, clean := transferTestPhoto(2 * CHUNK, 4)
	defer delete(photo)
	defer delete(clean)
	path := transferTestPath(h, "holiday.png")
	transferTestWriteFile(path, photo)
	// The size it is sent with counts: one byte less is too little for it, and the photo as it is
	// on disk would not fit.
	limits := &State_serverConnection(&state, SERVER_ID).attachmentLimits
	limits.maxBytes = u64(len(clean)) - 1
	State_composerAddFile(&state, SERVER_ID, 5, 0, path)
	refused := transferTestWaitChip(h, .Failed)
	assert(
		refused.error == common.ATTACHMENT_TOO_LARGE_MESSAGE && refused.retry == .No,
		fmt.tprintf("expected the photo too large, got %v", refused^),
	)
	State_composerRemoveFile(&state, SERVER_ID, 5, 0, 0)
	limits.maxBytes += 1
	blobId, again := transferTestBlob(170), transferTestBlob(171)
	size := transferTestAttach(h, path, blobId)
	stored := make([dynamic]u8, 0, len(clean))
	defer delete(stored)
	transferTestStoreChunk(h, blobId, &stored)
	transferTestReconnect(h)
	file := transferTestWaitChip(h, .Failed)
	assert(
		file.fileSize == u64(len(clean)) && file.diskSize == u64(len(photo)),
		fmt.tprintf("expected the size it is sent with, got %v", file^),
	)
	h.taken = len(h.packets)
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	transferTestTakeResume(h, blobId)
	transferTestReady(h, blobId, CHUNK)
	transferTestCompleteUpload(h, blobId, &stored, size)
	file = transferTestWaitChip(h, .Ready)
	view := buildComposerAttachmentsView(&state, SERVER_ID, 5, 0)
	assert(
		slice.equal(stored[:], clean) &&
		view.chips[0].detail == "128.1 KB · details removed" &&
		view.chips[0].tooltip == PHOTO_DETAILS_REMOVED_TOOLTIP &&
		!view.sendBlocked,
		fmt.tprintf("expected the resumed photo without details, got %v", view),
	)
	uploaded := State_findUploadedAttachment(&state, SERVER_ID, blobId)
	assert(
		uploaded != nil && uploaded.width == 8 && uploaded.height == 6,
		"expected the photo's size kept for the message",
	)

	// It comes back with a message the server refused, and still says so.
	ComposerFile_deinit(file)
	clear(&state.composerFiles)
	State_composerReturnFiles(&state, SERVER_ID, 5, 0, {{blobId, "holiday.png"}})
	view = buildComposerAttachmentsView(&state, SERVER_ID, 5, 0)
	assert(
		view.chips[0].detail == "128.1 KB · details removed",
		fmt.tprintf("expected the returned chip to say so too, got %v", view),
	)
	State_composerRemoveFile(&state, SERVER_ID, 5, 0, 0)

	// The setting turned off while the connection was lost: Retry begins again, with everything.
	limits.maxBytes = u64(len(photo))
	h.inFlight = 0
	_ = transferTestAttach(h, path, blobId)
	transferTestReconnect(h)
	file = transferTestWaitChip(h, .Failed)
	h.taken = len(h.packets)
	Config_setRemovePhotoDetails(&state.config, false)
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	transferTestExpectCancel(h, blobId)
	size = transferTestAnswerBegin(h, again)
	clear(&stored)
	transferTestCompleteUpload(h, again, &stored, size)
	file = transferTestWaitChip(h, .Ready)
	assert(
		slice.equal(stored[:], photo) && file.detailsRemoved == {},
		fmt.tprintf("expected the photo with everything, got %v", file^),
	)
	transferTestExpectQuiet(h)
}

// A photo whose details cannot be found stays with the user, who may send it as it is. That holds
// for the file they saw refused, not for another one that took its place.
@(test)
testUnreadablePhotosWaitForTheUser :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	photo, clean := transferTestPhoto(CHUNK, 5)
	defer delete(photo)
	defer delete(clean)
	damaged := photo[:len(photo) - 1]
	path := transferTestPath(h, "holiday.png")
	blobId, mended := transferTestBlob(180), transferTestBlob(181)

	transferTestWriteFile(path, damaged)
	reason := State_composerAddFile(&state, SERVER_ID, 5, 0, path)
	assert(len(reason) == 0, fmt.tprintf("expected the photo attached, got %q", reason))
	file := transferTestWaitChip(h, .Failed)
	view := buildComposerAttachmentsView(&state, SERVER_ID, 5, 0)
	assert(
		file.retry == .AsItIs &&
		view.sendBlocked &&
		view.gateReason == PHOTO_DETAILS_GATE_TEXT &&
		view.chips[0].canRetry &&
		view.chips[0].retryText == PHOTO_ATTACH_AS_IS_TEXT &&
		view.chips[0].retryTooltip == PHOTO_ATTACH_AS_IS_TOOLTIP &&
		view.chips[0].detail == PHOTO_DETAILS_KEPT_BACK_TEXT &&
		view.chips[0].tooltip == "The photo's details could not be removed",
		fmt.tprintf("expected the photo kept back with a question, got %v", view),
	)
	transferTestExpectQuiet(h)

	// The user says yes. The choice holds for a retry after a lost connection too.
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	size := transferTestAnswerBegin(h, blobId)
	transferTestReconnect(h)
	file = transferTestWaitChip(h, .Failed)
	h.taken = len(h.packets)
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	transferTestTakeResume(h, blobId)
	transferTestReady(h, blobId, 0)
	stored := make([dynamic]u8, 0, len(photo))
	defer delete(stored)
	transferTestCompleteUpload(h, blobId, &stored, size)
	file = transferTestWaitChip(h, .Ready)
	view = buildComposerAttachmentsView(&state, SERVER_ID, 5, 0)
	assert(
		slice.equal(stored[:], damaged) &&
		view.chips[0].detail == attachmentSizeText(u64(len(damaged))) &&
		len(view.chips[0].tooltip) == 0,
		fmt.tprintf("expected the photo as it is, got %v", view),
	)
	State_composerRemoveFile(&state, SERVER_ID, 5, 0, 0)

	// Another photo lies there by the time the user says yes: its details go.
	State_composerAddFile(&state, SERVER_ID, 5, 0, path)
	_ = transferTestWaitChip(h, .Failed)
	transferTestWriteFile(path, photo)
	State_composerRetryFile(&state, SERVER_ID, 5, 0, 0)
	size = transferTestAnswerBegin(h, mended)
	clear(&stored)
	transferTestCompleteUpload(h, mended, &stored, size)
	file = transferTestWaitChip(h, .Ready)
	assert(
		slice.equal(stored[:], clean) && file.detailsRemoved == {.Text},
		fmt.tprintf("expected the new photo without details, got %v", file^),
	)
	transferTestExpectQuiet(h)
}

// A chip that is removed takes its upload along: stopped or failed, the server is told and
// this client keeps neither the transfer nor its file key.
@(test)
testRemovedChipsCancelTheirUploads :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	h := transferTestStart()
	defer transferTestStop(h)
	state: State
	transferTestComposer(h, &state)
	defer transferTestComposerEnd(h, &state)
	content := transferTestContent(2 * CHUNK, 34)
	defer delete(content)
	path := transferTestPath(h, "notes.txt")
	transferTestWriteFile(path, content)
	for failed, index in ([?]bool{false, true}) {
		blobId := transferTestBlob(u8(45 + index))
		_ = transferTestAttach(h, path, blobId)
		// Not before the chip knows its blob.
		for !state.composerFiles[0].hasBlobId {
			transferTestPump(h)
		}
		if failed {
			transferTestReconnect(h)
			_ = transferTestWaitChip(h, .Failed)
		}
		State_composerRemoveFile(&state, SERVER_ID, 5, 0, 0)
		transferTestExpectCancel(h, blobId)
		h.taken = len(h.packets)
		transferTestExpectQuiet(h)
		assert(
			len(state.composerFiles) == 0 &&
			len(state.attachmentPendingUploads) == 0 &&
			!transferTestHoldsUpload(h, blobId),
			"expected nothing left of the upload",
		)
		h.inFlight = 0
	}
}

// An upload that failed already is given up by its blob or its own ID, without another event.
@(test)
testTransferCancelGivesUpAFailedUpload :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 35)
	defer delete(content)
	path := transferTestPath(h, "failed.bin")
	transferTestWriteFile(path, content)
	for byBlob, index in ([?]bool{true, false}) {
		blobId := transferTestBlob(u8(47 + index))
		id, _ := transferTestBeginUpload(h, path, blobId, encrypted = true)
		transferTestReconnect(h)
		transferTestExpectError(h, id, "connection lost")
		h.taken = len(h.packets)
		if byBlob {
			ClientTransferWorker_cancel(h.worker, SERVER_ID, blobId)
		} else {
			ClientTransferWorker_cancelTransfer(h.worker, SERVER_ID, id)
		}
		transferTestExpectCancel(h, blobId)
		transferTestExpectQuiet(h)
		assert(!transferTestHasEvent(h, id, .Error), "expected no second end of the upload")
		resumed := ClientTransferWorker_resume(h.worker, SERVER_ID, blobId)
		transferTestExpectError(h, resumed, UNKNOWN_UPLOAD_MESSAGE)
		for transfer in h.worker.transfers {
			assert(
				transfer.id != id || transfer.sealer.key == (common.AttachmentFileKey{}),
				"expected the file key wiped",
			)
		}
	}
}

// An upload that fails before the server named its blob can never be resumed, so its file key
// goes at once.
@(test)
testTransferFailureWithoutABlobWipesTheKey :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(CHUNK, 37)
	defer delete(content)
	path := transferTestPath(h, "unnamed.bin")
	transferTestWriteFile(path, content)
	id := ClientTransferWorker_upload(h.worker, SERVER_ID, 5, 0, path, true)
	begin := transferTestTakeControl(
		h,
		.ClientAttachmentUploadBegin,
		common.ClientAttachmentUploadBeginPayload,
	)
	transferTestAnswer(
		h,
		.ServerAttachmentRefused,
		common.ServerAttachmentRefusedPayload {
			requestId = begin.requestId,
			message = common.ATTACHMENT_RATE_MESSAGE,
		},
	)
	transferTestExpectError(h, id, common.ATTACHMENT_RATE_MESSAGE)
	transferTestExpectQuiet(h)
	found := false
	for transfer in h.worker.transfers {
		if transfer.id == id {
			found = true
			assert(
				transfer.sealer.key == (common.AttachmentFileKey{}),
				"expected the file key wiped",
			)
		}
	}
	assert(found, "expected the failed upload still listed")
}

// Only this process could go on with an unfinished upload, so stopping the worker cancels
// them; a finished one may already be on a message.
@(test)
testTransferStopCancelsUnfinishedUploads :: proc(t: ^testing.T) {
	_ = t
	h := transferTestStart()
	defer transferTestStop(h)
	content := transferTestContent(2 * CHUNK, 36)
	defer delete(content)
	path := transferTestPath(h, "stopped.bin")
	transferTestWriteFile(path, content)
	stored := make([dynamic]u8, 0, len(content))
	defer delete(stored)
	finished := transferTestBlob(49)
	done, size := transferTestBeginUpload(h, path, finished, false)
	transferTestCompleteUpload(h, finished, &stored, size)
	event := transferTestWaitEvent(h, done, .Done)
	ClientTransferEvent_deinit(&event)
	running := transferTestBlob(50)
	_, _ = transferTestBeginUpload(h, path, running, false)
	transferTestSettle(h)
	h.taken = len(h.packets)

	ClientTransferWorker_stop(h.worker)
	h.worker = ClientTransferWorker_start(h.network, h.transports[:])
	transferTestExpectCancel(h, running)
	h.inFlight = 0
	transferTestExpectQuiet(h)
}
