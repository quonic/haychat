package client

import "../common"
import "core:crypto/mlkem"
import "core:encoding/cbor"
import "core:encoding/endian"
import "core:fmt"
import "core:slice"
import "core:testing"
import "core:time"
import "vendor:ENet"

// Uploads of large key envelopes in parts (envelope_upload.odin, #86), over ENet on 127.0.0.1. The
// test is the server: it opens the packets and collects the wraps as the router does.

@(private = "file")
USER :: 77
@(private = "file")
MANY :: 70

@(private = "file")
Link :: struct {
	transport: ClientServerTransport,
	server:    common.TransportState,
	host:      ^ENet.Host,
	// What the server got, oldest first. Owned.
	received:  [dynamic]common.Packet,
}

@(private = "file")
linkBegin :: proc(t: ^testing.T, link: ^Link) {
	testing.set_fail_timeout(t, 60 * time.Second)
	assert(clientEnsureENetInitialized(), "expected ENet to initialise")
	servers: [dynamic]Server
	append(&servers, testDirectServer(974))
	config := testConfigWithServers(servers)
	defer Config_deinit(&config)
	ok: bool
	link.transport, link.server, ok = buildEstablishedTransportPair(config.servers[0], config)
	assert(ok, "expected a session")
	address: ENet.Address
	assert(ENet.address_set_host(&address, "127.0.0.1") == 0, "expected 127.0.0.1 to resolve")
	link.host = ENet.host_create(&address, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	transport := &link.transport
	transport.enetHost = ENet.host_create(nil, 1, STARTUP_AUTH_CHANNEL_COUNT, 0, 0)
	assert(link.host != nil && transport.enetHost != nil, "expected two ENet hosts")
	transport.enetPackets = new(ClientENetPackets)
	target := link.host.address
	transport.enetPeer = ENet.host_connect(
		transport.enetHost,
		&target,
		STARTUP_AUTH_CHANNEL_COUNT,
		0,
	)
	transport.connection.status = .Established
	for start := time.tick_now(); !linkService(link); {
		assert(time.tick_since(start) < 15 * time.Second, "expected a connection on 127.0.0.1")
	}
}

@(private = "file")
linkEnd :: proc(link: ^Link) {
	linkForget(link)
	delete(link.received)
	ClientServerTransport_deinit(&link.transport)
	common.TransportState_deinit(&link.server)
	ENet.host_destroy(link.host)
}

@(private = "file")
linkForget :: proc(link: ^Link) {
	for packet in link.received {
		delete(packet.payload)
	}
	clear(&link.received)
}

// Both sides look once. True when the client has just heard that it is connected.
@(private = "file")
linkService :: proc(link: ^Link) -> (connected: bool) {
	event: ENet.Event
	for ENet.host_service(link.transport.enetHost, &event, 0) > 0 {
		connected ||= event.type == .CONNECT
	}
	for ENet.host_service(link.host, &event, 0) > 0 {
		if event.type != .RECEIVE {
			continue
		}
		outer: common.Packet
		data := event.packet.data[:event.packet.dataLength]
		assert(cbor.unmarshal(data, &outer) == nil, "expected a packet")
		inner, opened := common.openPacketForSession(&link.server, outer)
		assert(opened, "expected a packet of the session, in its order")
		append(&link.received, inner)
		delete(outer.payload)
		ENet.packet_destroy(event.packet)
	}
	time.sleep(time.Millisecond)
	return
}

// The network worker's passes, until the server has count packets and nothing more comes.
@(private = "file")
linkRun :: proc(link: ^Link, count: int, loc := #caller_location) {
	start := time.tick_now()
	for len(link.received) < count || len(link.transport.envelopeUploads) > 0 {
		assert(
			time.tick_since(start) < 15 * time.Second,
			fmt.tprintf("expected %d packets, got %d", count, len(link.received)),
			loc,
		)
		assert(ClientServerTransport_sendEnvelopeParts(&link.transport), "expected it sent", loc)
		assert(
			link.transport.enetPackets.envelopeParts <= ENVELOPE_PARTS_IN_FLIGHT,
			"expected few packets on their way",
			loc,
		)
		linkService(link)
	}
	for _ in 0 ..< 20 {
		linkService(link)
	}
	assert(
		len(link.received) == count && link.transport.enetPackets.envelopeParts == 0,
		fmt.tprintf("expected %d packets, got %d", count, len(link.received)),
		loc,
	)
}

// A chain's envelope, or a voice key's, with a wrap for each of the accounts 1..wraps, in the
// temporary allocator. generation tells one from another.
@(private = "file")
sealed :: proc(isVoice: bool, wraps: int, generation: u32 = 0) -> EnvelopeUploadFirst {
	device := testDevice()
	pair, pairOK := common.generateEncryptionKeyPair()
	seed, seedOK := common.generateKEMSeed()
	assert(pairOK && seedOK, "expected encryption keys")
	defer common.EncryptionKeyPair_wipe(&pair)
	kem := new(mlkem.Decapsulation_Key, context.temp_allocator)
	publicKey, kemOK := common.kemKeyPairFromSeed(seed, kem)
	kemKey := new(mlkem.Encapsulation_Key, context.temp_allocator)
	kemOK &&= common.kemPublicKeyParse(.MLKEM768, publicKey, kemKey)
	assert(kemOK, "expected an ML-KEM key")
	recipients := make([]common.EnvelopeRecipient, wraps, context.temp_allocator)
	for &recipient, index in recipients {
		recipient = {index + 1, pair.publicKey, kemKey}
	}
	server := common.IdentityPublicKeyBytes(testDevice().key)
	buffer := e2eeEnvelopeBufferMake(wraps, common.VOICE_KEY_PLAINTEXT_SIZE)
	defer e2eeEnvelopeBufferFree(buffer)
	if isVoice {
		fields := common.VoiceKeyAADFields {
			serverIdentityPublicKey = server,
			roomID                  = 5,
			epoch                   = 3,
			senderUserID            = USER * 100,
			voiceSessionID          = {0 = 1},
			generation              = generation,
			createdAtUnix           = 1_763_200_000,
			logHash                 = {0 = 2},
		}
		size, err := common.sealVoiceKey(fields, {}, recipients, device.privateKey, buffer)
		assert(err == .None, fmt.tprintf("expected a voice key, got %v", err))
		return common.ClientVoiceKeyPayload {
			roomId = fields.roomID,
			epoch = fields.epoch,
			voiceSessionId = fields.voiceSessionID,
			generation = generation,
			createdAt = fields.createdAtUnix,
			logHash = fields.logHash,
			envelope = slice.clone(buffer[:size], context.temp_allocator),
		}
	}
	chain, chainOK := common.SenderChain_create(1)
	assert(chainOK, "expected a chain")
	binding := common.RoomKeyBinding{{0 = 2}, device.key}
	size, err := common.sealSenderKeyDistribution(
		{server, 5, 3, USER * 100, chain.chainID, binding},
		0,
		chain.startKey,
		recipients,
		device.privateKey,
		buffer,
	)
	assert(err == .None, fmt.tprintf("expected a chain's envelope, got %v", err))
	return common.ClientRoomKeyEnvelopePayload {
		roomId = 5,
		epoch = 3,
		chainId = chain.chainID,
		logHash = binding.logHash,
		deviceKey = binding.chainDeviceKey,
		envelope = slice.clone(buffer[:size], context.temp_allocator),
	}
}

@(private = "file")
envelopeOf :: proc(first: EnvelopeUploadFirst) -> []u8 {
	switch payload in first {
	case common.ClientRoomKeyEnvelopePayload:
		return payload.envelope
	case common.ClientVoiceKeyPayload:
		return payload.envelope
	}
	return nil
}

// Reads one upload from packets, which has nothing else in it, and compares it with sent. Returns
// the accounts of its wraps in the order they came.
@(private = "file")
expectUpload :: proc(
	packets: []common.Packet,
	sent: EnvelopeUploadFirst,
	loc := #caller_location,
) -> []int {
	core, leafHashes: []u8
	if _, isVoice := sent.(common.ClientVoiceKeyPayload); isVoice {
		payload: common.ClientVoiceKeyPayload
		assert(
			packets[0].messageType == .ClientVoiceKey &&
			cbor.unmarshal(packets[0].payload, &payload) == nil,
			"expected the voice key first",
			loc,
		)
		assert(
			payload.generation == sent.(common.ClientVoiceKeyPayload).generation,
			"expected the newest voice key",
			loc,
		)
		core, leafHashes = payload.envelope, payload.leafHashes
	} else {
		payload: common.ClientRoomKeyEnvelopePayload
		assert(
			packets[0].messageType == .ClientRoomKeyEnvelope &&
			cbor.unmarshal(packets[0].payload, &payload) == nil,
			"expected the chain first",
			loc,
		)
		core, leafHashes = payload.envelope, payload.leafHashes
	}
	defer delete(core)
	defer delete(leafHashes)
	parts, _, err := common.EnvelopeParts_begin(core, leafHashes, true)
	defer common.EnvelopeParts_deinit(&parts)
	assert(err == .None, fmt.tprintf("expected the first packet good, got %v", err), loc)
	order := make([dynamic]int, context.temp_allocator)
	for packet in packets[1:] {
		payload: common.ClientEnvelopeWrapsPayload
		assert(
			packet.messageType == .ClientEnvelopeWraps &&
			cbor.unmarshal(packet.payload, &payload) == nil,
			fmt.tprintf("expected wraps, got %v", packet.messageType),
			loc,
		)
		defer common.ClientEnvelopeWrapsPayload_deinit(&payload)
		assert(!common.EnvelopeParts_isComplete(parts), "expected no wrap twice", loc)
		assert(
			common.EnvelopeParts_add(&parts, int(payload.position), payload.wraps),
			"expected the wraps that the first packet names",
			loc,
		)
		for index in 0 ..< len(payload.wraps) / common.ENVELOPE_V3_WRAP_SIZE {
			append(
				&order,
				common.envelopeV3WrapUserID(common.envelopeV3Wrap(payload.wraps, index)),
			)
		}
	}
	assert(
		common.EnvelopeParts_isComplete(parts) && slice.equal(parts.envelope, envelopeOf(sent)),
		"expected the whole envelope",
		loc,
	)
	return order[:]
}

// Which wraps go into which packet: those that go first come first, neighbours share a packet, a
// packet has at most ENVELOPE_PART_WRAPS_MAX, and every wrap goes once.
@(test)
testEnvelopeUploadRanges :: proc(t: ^testing.T) {
	Case :: struct {
		userIDs: []int, // Of the wraps, ascending: an account may have several
		first:   []int,
		ranges:  []EnvelopeUploadRange,
	}
	defer free_all(context.temp_allocator)
	users :: proc(count: int) -> []int {
		all := make([]int, count, context.temp_allocator)
		for &userID, index in all {
			userID = index + 1
		}
		return all
	}
	#assert(common.ENVELOPE_PART_WRAPS_MAX == 28)
	for test in ([]Case {
			{users(29), nil, {{0, 28}, {28, 1}}},
			{users(56), nil, {{0, 28}, {28, 28}}},
			{users(5), {1, 2}, {{0, 2}, {2, 3}}},
			{users(5), {2, 5}, {{1, 1}, {4, 1}, {0, 1}, {2, 2}}},
			{{1, 1, 2, 2, 2, 3}, {2}, {{2, 3}, {0, 2}, {5, 1}}},
			{users(30), {99}, {{0, 28}, {28, 2}}},
			{users(30), users(30), {{0, 28}, {28, 2}}},
			{users(40), {30}, {{29, 1}, {0, 28}, {28, 1}, {30, 10}}},
		}) {
		wraps := make(
			[]u8,
			len(test.userIDs) * common.ENVELOPE_V3_WRAP_SIZE,
			context.temp_allocator,
		)
		for userID, index in test.userIDs {
			start := index * common.ENVELOPE_V3_WRAP_SIZE
			assert(endian.put_u64(wraps[start:], .Little, u64(userID)), "expected room")
		}
		ranges := envelopeUploadRanges(wraps, test.first)
		defer delete(ranges)
		testing.expectf(
			t,
			slice.equal(ranges, test.ranges),
			"%d wraps, first %v: got %v",
			len(test.userIDs),
			test.first,
			ranges,
		)
	}
}

// A large envelope goes up in packets with few on their way, so that what is sent meanwhile does
// not wait for all of it. A small one goes up whole.
@(test)
testEnvelopeUploadInParts :: proc(t: ^testing.T) {
	link: Link
	linkBegin(t, &link)
	defer free_all(context.temp_allocator)
	defer linkEnd(&link)
	transport := &link.transport

	small := sealed(false, common.ENVELOPE_PART_WRAPS_MAX)
	assert(ClientServerTransport_sendKeyEnvelope(transport, small), "expected it sent")
	assert(len(transport.envelopeUploads) == 0, "expected no upload for a small one")
	linkRun(&link, 1)
	whole: common.ClientRoomKeyEnvelopePayload
	assert(cbor.unmarshal(link.received[0].payload, &whole) == nil, "expected an envelope")
	defer common.ClientRoomKeyEnvelopePayload_deinit(&whole)
	assert(
		slice.equal(whole.envelope, envelopeOf(small)) && len(whole.leafHashes) == 0,
		"expected the whole envelope",
	)
	linkForget(&link)

	large := sealed(false, MANY)
	assert(ClientServerTransport_sendKeyEnvelope(transport, large), "expected it sent")
	assert(
		transport.enetPackets.envelopeParts == ENVELOPE_PARTS_IN_FLIGHT &&
		len(transport.envelopeUploads) == 1 &&
		transport.envelopeUploads[0].next == ENVELOPE_PARTS_IN_FLIGHT - 1,
		"expected two packets on their way",
	)
	assert(ClientServerTransport_requestRoomList(transport), "expected something else sent")
	linkRun(&link, 5)
	between := link.received[ENVELOPE_PARTS_IN_FLIGHT]
	assert(between.messageType == .ClientListRooms, "expected it behind those two only")
	delete(between.payload)
	ordered_remove(&link.received, ENVELOPE_PARTS_IN_FLIGHT)
	order := expectUpload(link.received[:], large)
	assert(slice.is_sorted(order) && len(order) == MANY, "expected every wrap in its place")
}

// Somebody is not heard until their voice key is there, so it goes before a chain, with the wraps
// of those in the call first. The chain starts again behind it.
@(test)
testEnvelopeUploadOfAVoiceKeyGoesFirst :: proc(t: ^testing.T) {
	link: Link
	linkBegin(t, &link)
	defer free_all(context.temp_allocator)
	defer linkEnd(&link)
	transport := &link.transport
	chain := sealed(false, MANY)
	later := sealed(false, common.ENVELOPE_PART_WRAPS_MAX + 1)
	old, voice := sealed(true, MANY, 1), sealed(true, MANY, 2)
	inCall := []int{40, 41, 60}
	assert(ClientServerTransport_sendKeyEnvelope(transport, chain), "expected it sent")
	assert(ClientServerTransport_sendKeyEnvelope(transport, later), "expected it kept")
	// The key before the newest one is given up, whether it began or not.
	assert(ClientServerTransport_sendKeyEnvelope(transport, old, inCall), "expected it kept")
	assert(ClientServerTransport_sendKeyEnvelope(transport, voice, inCall), "expected it kept")
	assert(len(transport.envelopeUploads) == 3, "expected one voice key and two chains")
	CUT :: ENVELOPE_PARTS_IN_FLIGHT
	// 40..41, 60, 1..28, 29..39, 42..59, 61..70 and the first packet.
	VOICE :: 7
	CHAIN :: 4
	LATER :: 3
	linkRun(&link, CUT + VOICE + CHAIN + LATER)
	received := link.received[:]
	assert(
		received[0].messageType == .ClientRoomKeyEnvelope &&
		received[1].messageType == .ClientEnvelopeWraps,
		"expected the chain's first packets",
	)
	order := expectUpload(received[CUT:][:VOICE], voice)
	assert(slice.equal(order[:3], inCall), fmt.tprintf("expected the call first, got %v", order))
	expectUpload(received[CUT + VOICE:][:CHAIN], chain)
	expectUpload(received[CUT + VOICE + CHAIN:], later)

	// A small voice key needs no upload, but ends the one of an older key.
	linkForget(&link)
	assert(ClientServerTransport_sendKeyEnvelope(transport, chain), "expected it sent")
	assert(ClientServerTransport_sendKeyEnvelope(transport, old, inCall), "expected it kept")
	small := sealed(true, 3, 3)
	assert(ClientServerTransport_sendKeyEnvelope(transport, small, inCall), "expected it sent")
	assert(len(transport.envelopeUploads) == 1, "expected the chain only")
	linkRun(&link, CUT + 1 + CHAIN)
	assert(link.received[CUT].messageType == .ClientVoiceKey, "expected the small key next")
	expectUpload(link.received[CUT + 1:], chain)
}

// Uploads end with their session, whatever was on its way, and none begins without one.
@(test)
testEnvelopeUploadEndsWithTheSession :: proc(t: ^testing.T) {
	link: Link
	linkBegin(t, &link)
	defer free_all(context.temp_allocator)
	defer linkEnd(&link)
	transport := &link.transport
	chain := sealed(false, MANY)
	assert(ClientServerTransport_sendKeyEnvelope(transport, chain), "expected it sent")
	assert(ClientServerTransport_sendKeyEnvelope(transport, sealed(true, MANY)), "expected it kept")
	assert(len(transport.envelopeUploads) == 2, "expected both kept")
	ClientServerTransport_releaseENetSession(transport)
	assert(len(transport.envelopeUploads) == 0, "expected none left")
	assert(
		!ClientServerTransport_sendKeyEnvelope(transport, chain) &&
		len(transport.envelopeUploads) == 0,
		"expected none without a connection",
	)
	assert(ClientServerTransport_sendEnvelopeParts(transport), "expected nothing to do")
}
