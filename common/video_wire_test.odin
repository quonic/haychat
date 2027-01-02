package common

import "core:fmt"
import "core:mem"
import "core:testing"

// Video fragments (protocol 36, video_wire.odin).

@(private = "file")
videoWireTestClientFragment :: proc(payload: []u8) -> ClientVideoFragment {
	return ClientVideoFragment {
		roomId = 0x04030201,
		kind = .Screen,
		flags = VIDEO_FRAGMENT_FLAG_KEYFRAME | VIDEO_FRAGMENT_FLAG_SEALED,
		layer = makeVideoLayer(2, 0),
		codec = .VP9,
		frameNumber = 0x0D0C0B0A,
		fragmentIndex = 0x0102,
		fragmentCount = 0x0300,
		timestamp = 0x14131211,
		payload = payload,
	}
}

@(test)
testVideoWireConstantsAndValues :: proc(t: ^testing.T) {
	_ = t
	assert(CLIENT_VIDEO_FRAGMENT_HEADER_SIZE == 20, "expected a 20-byte client header")
	assert(SERVER_VIDEO_FRAGMENT_HEADER_SIZE == 24, "expected a 24-byte server header")
	assert(VIDEO_FRAGMENT_PAYLOAD_MAX == 1200, "expected at most 1200 payload bytes")
	assert(VIDEO_FRAME_MAX_BYTES == 1024 * 1024, "expected frames of at most 1 MiB")
	assert(VIDEO_FRAME_FRAGMENTS_MAX == 874, "expected at most 874 fragments")
	assert(
		VIDEO_DATAGRAM_MAX_SIZE == 1249,
		fmt.tprintf("expected 1249-byte datagrams at most, got %d", VIDEO_DATAGRAM_MAX_SIZE),
	)
	assert(VIDEO_DATAGRAM_MAX_SIZE < 1392, "expected every datagram under ENet's MTU")
	assert(
		VIDEO_FRAGMENT_FLAG_KEYFRAME == 0x01 &&
		VIDEO_FRAGMENT_FLAG_LAYER_SYNC == 0x02 &&
		VIDEO_FRAGMENT_FLAG_DISCARDABLE == 0x04 &&
		VIDEO_FRAGMENT_FLAG_SEALED == 0x08 &&
		VIDEO_FRAGMENT_FLAG_RESENT == 0x10,
		"expected flags KEYFRAME 1, LAYER_SYNC 2, DISCARDABLE 4, SEALED 8, RESENT 16",
	)
	assert(
		u8(VideoStreamKind.Camera) == 0 &&
		u8(VideoStreamKind.Screen) == 1 &&
		u8(VideoStreamKind.ScreenSound) == 2,
		"expected VideoStreamKind Camera 0, Screen 1, ScreenSound 2",
	)
	assert(u8(VideoCodec.VP9) == 1 && u8(VideoCodec.Opus) == 2, "expected VideoCodec VP9 1, Opus 2")
	assert(VIDEO_STREAM_SESSION_ID_SIZE == 16, "expected 16-byte stream session IDs")
	layer := makeVideoLayer(5, 3)
	assert(layer == 0x1D, fmt.tprintf("expected layer byte 0x1D, got 0x%02x", layer))
	assert(
		videoLayerTemporalID(layer) == 5 && videoLayerSpatialID(layer) == 3,
		"expected the temporal and spatial IDs back",
	)
	count, ok := videoFrameFragmentCount(1200)
	assert(ok && count == 1, "expected 1200 bytes in one fragment")
	count, ok = videoFrameFragmentCount(1201)
	assert(ok && count == 2, "expected 1201 bytes in two fragments")
	count, ok = videoFrameFragmentCount(VIDEO_FRAME_MAX_BYTES)
	assert(ok && count == VIDEO_FRAME_FRAGMENTS_MAX, "expected 1 MiB in 874 fragments")
	_, ok = videoFrameFragmentCount(VIDEO_FRAME_MAX_BYTES + 1)
	assert(!ok, "expected a frame over 1 MiB refused")
	_, ok = videoFrameFragmentCount(0)
	assert(!ok, "expected an empty frame refused")
	first, firstOK := generateVideoStreamSessionID()
	second, secondOK := generateVideoStreamSessionID()
	assert(firstOK && secondOK && first != second, "expected random stream session IDs")
}

@(test)
testClientVideoFragmentLayoutAndRoundTrip :: proc(t: ^testing.T) {
	_ = t
	payload := [3]u8{0xAA, 0xBB, 0xCC}
	fragment := videoWireTestClientFragment(payload[:])
	buffer: [CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8

	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	n: int
	ok: bool
	decoded: ClientVideoFragment
	result: VideoFragmentDecodeResult
	{
		context.allocator = mem.tracking_allocator(&tracking)
		n, ok = encodeClientVideoFragment(fragment, buffer[:])
		decoded, result = decodeClientVideoFragment(buffer[:n])
	}
	assert(tracking.total_allocation_count == 0, "expected encode and decode not to allocate")
	assert(ok && n == 23, fmt.tprintf("expected 20 + 3 bytes, got %d", n))
	expected := [23]u8 {
		0x01, 0x02, 0x03, 0x04, // roomId
		0x01, // kind Screen
		0x09, // KEYFRAME | SEALED
		0x02, // layer: temporal 2
		0x01, // codec VP9
		0x0A, 0x0B, 0x0C, 0x0D, // frameNumber
		0x02, 0x01, // fragmentIndex
		0x00, 0x03, // fragmentCount
		0x11, 0x12, 0x13, 0x14, // timestamp
		0xAA, 0xBB, 0xCC,
	}
	assert(
		string(buffer[:n]) == string(expected[:]),
		fmt.tprintf("expected the pinned client layout, got %x", buffer[:n]),
	)
	assert(result == .Ok, fmt.tprintf("expected the fragment to decode, got %v", result))
	assert(
		decoded.roomId == fragment.roomId &&
		decoded.kind == fragment.kind &&
		decoded.flags == fragment.flags &&
		decoded.layer == fragment.layer &&
		decoded.codec == fragment.codec &&
		decoded.frameNumber == fragment.frameNumber &&
		decoded.fragmentIndex == fragment.fragmentIndex &&
		decoded.fragmentCount == fragment.fragmentCount &&
		decoded.timestamp == fragment.timestamp,
		"expected every header field back",
	)
	assert(string(decoded.payload) == string(payload[:]), "expected the payload back")
	assert(
		raw_data(decoded.payload) == &buffer[CLIENT_VIDEO_FRAGMENT_HEADER_SIZE],
		"expected the decoded payload to borrow the input",
	)
}

@(test)
testServerVideoFragmentLayoutAndRelayRewrite :: proc(t: ^testing.T) {
	_ = t
	payload := [2]u8{0x55, 0x66}
	client := videoWireTestClientFragment(payload[:])
	buffer: [SERVER_VIDEO_FRAGMENT_MAX_SIZE]u8
	n, ok := encodeClientVideoFragment(client, buffer[:])
	assert(ok, "expected the client fragment to encode")
	decodedClient, clientResult := decodeClientVideoFragment(buffer[:n])
	assert(clientResult == .Ok, "expected the client fragment to decode")

	// The relay rewrites into the same buffer: the payload is moved before the header.
	server := serverVideoFragmentFromClient(decodedClient, 0x24232221)
	n, ok = encodeServerVideoFragment(server, buffer[:])
	assert(ok && n == 26, fmt.tprintf("expected 24 + 2 bytes, got %d", n))
	expected := [26]u8 {
		0x01, 0x02, 0x03, 0x04, // roomId
		0x21, 0x22, 0x23, 0x24, // senderUserId
		0x01, 0x09, 0x02, 0x01, // kind, flags, layer, codec
		0x0A, 0x0B, 0x0C, 0x0D, // frameNumber
		0x02, 0x01, 0x00, 0x03, // fragmentIndex, fragmentCount
		0x11, 0x12, 0x13, 0x14, // timestamp
		0x55, 0x66,
	}
	assert(
		string(buffer[:n]) == string(expected[:]),
		fmt.tprintf("expected the pinned server layout, got %x", buffer[:n]),
	)
	decoded, result := decodeServerVideoFragment(buffer[:n])
	assert(result == .Ok, fmt.tprintf("expected the server fragment to decode, got %v", result))
	assert(
		decoded.senderUserId == 0x24232221 &&
		decoded.roomId == client.roomId &&
		decoded.frameNumber == client.frameNumber &&
		decoded.timestamp == client.timestamp &&
		string(decoded.payload) == string(payload[:]),
		"expected the rewritten fields back",
	)
}

// The sound of a shared screen (protocol 61, #226): its bytes, and what only a picture may have.
@(test)
testVideoSoundFragmentLayoutAndRules :: proc(t: ^testing.T) {
	_ = t
	payload: [VIDEO_FRAGMENT_PAYLOAD_MAX]u8
	for &value, index in payload {
		value = u8(index + 1)
	}
	sound := ClientVideoFragment {
		roomId        = 0x04030201,
		kind          = .ScreenSound,
		flags         = VIDEO_FRAGMENT_FLAG_SEALED,
		codec         = .Opus,
		frameNumber   = 0x0D0C0B0A,
		fragmentCount = 1,
		timestamp     = 0x14131211,
		payload       = payload[:3],
	}
	clientBuffer: [CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8
	serverBuffer: [SERVER_VIDEO_FRAGMENT_MAX_SIZE]u8
	n, ok := encodeClientVideoFragment(sound, clientBuffer[:])
	want := [?]u8 {
		0x01, 0x02, 0x03, 0x04, // roomId
		2, 0x08, 0, 2, // kind, flags, layer, codec
		0x0A, 0x0B, 0x0C, 0x0D, // frameNumber
		0, 0, 1, 0, // fragment 0 of 1
		0x11, 0x12, 0x13, 0x14, // timestamp
		1, 2, 3,
	}
	assert(ok && string(clientBuffer[:n]) == string(want[:]), "expected the sound's bytes")
	decoded, result := decodeClientVideoFragment(clientBuffer[:n])
	assert(result == .Ok && decoded.kind == .ScreenSound && decoded.codec == .Opus, "its fields")
	server := serverVideoFragmentFromClient(decoded, 0x24232221)
	n, ok = encodeServerVideoFragment(server, serverBuffer[:])
	wantServer := [?]u8 {
		0x01, 0x02, 0x03, 0x04, // roomId
		0x21, 0x22, 0x23, 0x24, // senderUserId
		2, 0x08, 0, 2,
		0x0A, 0x0B, 0x0C, 0x0D,
		0, 0, 1, 0,
		0x11, 0x12, 0x13, 0x14,
		1, 2, 3,
	}
	assert(ok && string(serverBuffer[:n]) == string(wantServer[:]), "expected the server's bytes")

	// The rules, by an encoder that refuses and by decoders that say why, in both directions.
	expect :: proc(fragment: ClientVideoFragment, want: VideoFragmentDecodeResult, what: string) {
		buffer: [SERVER_VIDEO_FRAGMENT_MAX_SIZE]u8
		_, encoded := encodeClientVideoFragment(fragment, buffer[:])
		assert(encoded == (want == .Ok), fmt.tprintf("%s: the encoder", what))
		server := serverVideoFragmentFromClient(fragment, 1)
		_, encoded = encodeServerVideoFragment(server, buffer[:])
		assert(encoded == (want == .Ok), fmt.tprintf("%s: the server's encoder", what))

		// The same header by hand, as a client that does not use this encoder sends it.
		for server in ([2]bool{false, true}) {
			buffer = {}
			at := server ? 8 : 4
			size := server ? SERVER_VIDEO_FRAGMENT_HEADER_SIZE : CLIENT_VIDEO_FRAGMENT_HEADER_SIZE
			buffer[at] = u8(fragment.kind)
			buffer[at + 1] = fragment.flags
			buffer[at + 2] = fragment.layer
			buffer[at + 3] = u8(fragment.codec)
			buffer[at + 8] = u8(fragment.fragmentIndex)
			buffer[at + 10] = u8(fragment.fragmentCount)
			data := buffer[:size + len(fragment.payload)]
			got: VideoFragmentDecodeResult
			if server {
				_, got = decodeServerVideoFragment(data)
			} else {
				_, got = decodeClientVideoFragment(data)
			}
			assert(got == want, fmt.tprintf("%s: expected %v, got %v", what, want, got))
		}
	}
	with :: proc(
		base: ClientVideoFragment,
		flags: u8 = 0,
		layer: u8 = 0,
		index: u16 = 0,
		count: u16 = 1,
		payload: []u8 = nil,
	) -> ClientVideoFragment {
		fragment := base
		fragment.flags, fragment.layer = flags, layer
		fragment.fragmentIndex, fragment.fragmentCount = index, count
		fragment.payload = payload if payload != nil else base.payload
		return fragment
	}
	SEALED :: VIDEO_FRAGMENT_FLAG_SEALED
	expect(with(sound), .Ok, "a plain packet")
	expect(with(sound, flags = VIDEO_FRAGMENT_FLAG_RESENT | SEALED), .Ok, "a repair")
	expect(with(sound, flags = VIDEO_FRAGMENT_FLAG_KEYFRAME), .BadSoundHeader, "a keyframe")
	expect(with(sound, flags = VIDEO_FRAGMENT_FLAG_LAYER_SYNC), .BadSoundHeader, "a layer sync")
	expect(with(sound, flags = VIDEO_FRAGMENT_FLAG_DISCARDABLE), .BadSoundHeader, "a discardable")
	for flag in ([]u8{0x20, 0x40, 0x80}) {
		expect(with(sound, flags = flag), .BadSoundHeader, "a flag without a name")
		expect(with(sound, flags = flag | SEALED), .BadSoundHeader, "one on a sealed packet")
	}
	expect(with(sound, layer = makeVideoLayer(1, 0)), .BadSoundHeader, "a temporal layer")
	expect(with(sound, layer = makeVideoLayer(0, 1)), .BadSoundHeader, "a spatial layer")
	expect(with(sound, count = 2), .BadFragmentIndex, "the first of two")
	expect(with(sound, index = 1, count = 2), .BadFragmentIndex, "the second of two")
	longest := VIDEO_SOUND_PACKET_MAX_BYTES
	expect(with(sound, payload = payload[:longest]), .Ok, "the largest packet")
	expect(with(sound, payload = payload[:longest + 1]), .PayloadTooLarge, "one byte more")
	longest += VIDEO_E2EE_OVERHEAD
	expect(with(sound, flags = SEALED, payload = payload[:longest]), .Ok, "the largest sealed")
	expect(
		with(sound, flags = SEALED, payload = payload[:longest + 1]),
		.PayloadTooLarge,
		"one byte more sealed",
	)
	assert(longest == 718, "expected 700 bytes, and 18 for the seal")
}

@(test)
testVideoFragmentDecodeErrors :: proc(t: ^testing.T) {
	_ = t
	payload: [VIDEO_FRAGMENT_PAYLOAD_MAX + 1]u8
	clientBuffer: [CLIENT_VIDEO_FRAGMENT_MAX_SIZE + 1]u8
	serverBuffer: [SERVER_VIDEO_FRAGMENT_MAX_SIZE + 1]u8

	// Valid fragments of the largest payload in both directions.
	fragment := videoWireTestClientFragment(payload[:VIDEO_FRAGMENT_PAYLOAD_MAX])
	fragment.fragmentIndex = VIDEO_FRAME_FRAGMENTS_MAX - 1
	fragment.fragmentCount = VIDEO_FRAME_FRAGMENTS_MAX
	n, ok := encodeClientVideoFragment(fragment, clientBuffer[:])
	assert(ok && n == CLIENT_VIDEO_FRAGMENT_MAX_SIZE, "expected the largest client fragment")
	_, result := decodeClientVideoFragment(clientBuffer[:n])
	assert(result == .Ok, fmt.tprintf("expected the largest client fragment to decode: %v", result))
	server := serverVideoFragmentFromClient(fragment, 7)
	serverN, serverOK := encodeServerVideoFragment(server, serverBuffer[:])
	assert(serverOK && serverN == SERVER_VIDEO_FRAGMENT_MAX_SIZE, "expected the largest server one")

	// Truncated: shorter than the header.
	_, result = decodeClientVideoFragment(clientBuffer[:CLIENT_VIDEO_FRAGMENT_HEADER_SIZE - 1])
	assert(result == .Truncated, fmt.tprintf("expected Truncated, got %v", result))
	_, serverResult := decodeServerVideoFragment(
		serverBuffer[:SERVER_VIDEO_FRAGMENT_HEADER_SIZE - 1],
	)
	assert(serverResult == .Truncated, fmt.tprintf("expected Truncated, got %v", serverResult))
	// EmptyPayload: exactly a header.
	_, result = decodeClientVideoFragment(clientBuffer[:CLIENT_VIDEO_FRAGMENT_HEADER_SIZE])
	assert(result == .EmptyPayload, fmt.tprintf("expected EmptyPayload, got %v", result))
	_, serverResult = decodeServerVideoFragment(serverBuffer[:SERVER_VIDEO_FRAGMENT_HEADER_SIZE])
	assert(serverResult == .EmptyPayload, fmt.tprintf("expected EmptyPayload: %v", serverResult))
	// PayloadTooLarge: one byte over.
	_, result = decodeClientVideoFragment(clientBuffer[:CLIENT_VIDEO_FRAGMENT_MAX_SIZE + 1])
	assert(result == .PayloadTooLarge, fmt.tprintf("expected PayloadTooLarge, got %v", result))
	_, serverResult = decodeServerVideoFragment(serverBuffer[:SERVER_VIDEO_FRAGMENT_MAX_SIZE + 1])
	assert(serverResult == .PayloadTooLarge, fmt.tprintf("expected too large: %v", serverResult))

	// Header fields, each on an otherwise valid client fragment (offsets of the layout).
	small := videoWireTestClientFragment(payload[:4])
	small.fragmentIndex = 0
	small.fragmentCount = 1
	base: [CLIENT_VIDEO_FRAGMENT_HEADER_SIZE + 4]u8
	baseN, baseOK := encodeClientVideoFragment(small, base[:])
	assert(baseOK && baseN == len(base), "expected the small fragment to encode")
	Case :: struct {
		offset: int,
		value:  u8,
		want:   VideoFragmentDecodeResult,
	}
	cases := [?]Case {
		{4, 2, .UnknownCodec}, // ScreenSound with VP9
		{4, 3, .UnknownKind},
		{4, 0xFF, .UnknownKind},
		{7, 0, .UnknownCodec},
		{7, 2, .UnknownCodec}, // a screen with Opus
		{7, 3, .UnknownCodec},
		{14, 0, .BadFragmentIndex}, // fragmentCount 0
		{12, 1, .BadFragmentIndex}, // fragmentIndex 1 of 1
	}
	for testCase in cases {
		data := base
		data[testCase.offset] = testCase.value
		_, got := decodeClientVideoFragment(data[:])
		assert(
			got == testCase.want,
			fmt.tprintf(
				"byte %d = %d: expected %v, got %v",
				testCase.offset,
				testCase.value,
				testCase.want,
				got,
			),
		)
	}
	// fragmentCount 875 is over the maximum.
	data := base
	data[14] = u8(875 & 0xFF)
	data[15] = u8(875 >> 8)
	data[12] = 0
	data[13] = 0
	_, result = decodeClientVideoFragment(data[:])
	assert(result == .BadFragmentIndex, fmt.tprintf("expected 875 fragments refused: %v", result))
	// Unknown flag bits are kept, not refused.
	data = base
	data[5] = 0xF0
	decoded, flagResult := decodeClientVideoFragment(data[:])
	assert(flagResult == .Ok && decoded.flags == 0xF0, "expected unknown flag bits kept")
	// The same checks on the server layout, shifted by senderUserId.
	serverSmall := serverVideoFragmentFromClient(small, 9)
	serverBase: [SERVER_VIDEO_FRAGMENT_HEADER_SIZE + 4]u8
	_, serverBaseOK := encodeServerVideoFragment(serverSmall, serverBase[:])
	assert(serverBaseOK, "expected the small server fragment to encode")
	for testCase in cases {
		serverData := serverBase
		serverData[testCase.offset + 4] = testCase.value
		_, got := decodeServerVideoFragment(serverData[:])
		assert(
			got == testCase.want,
			fmt.tprintf(
				"server byte %d: expected %v, got %v",
				testCase.offset + 4,
				testCase.want,
				got,
			),
		)
	}

	// The encoders refuse what the decoders would.
	bad := small
	bad.payload = nil
	_, ok = encodeClientVideoFragment(bad, clientBuffer[:])
	assert(!ok, "expected an empty payload refused")
	bad = small
	bad.payload = payload[:]
	_, ok = encodeClientVideoFragment(bad, clientBuffer[:])
	assert(!ok, "expected an oversized payload refused")
	bad = small
	bad.fragmentIndex = 1
	_, ok = encodeClientVideoFragment(bad, clientBuffer[:])
	assert(!ok, "expected a bad index refused")
	bad = small
	bad.kind = VideoStreamKind(5)
	_, ok = encodeClientVideoFragment(bad, clientBuffer[:])
	assert(!ok, "expected an unknown kind refused")
	bad = small
	bad.codec = VideoCodec(0)
	_, ok = encodeServerVideoFragment(serverVideoFragmentFromClient(bad, 1), serverBuffer[:])
	assert(!ok, "expected an unknown codec refused")
	_, ok = encodeClientVideoFragment(small, clientBuffer[:CLIENT_VIDEO_FRAGMENT_HEADER_SIZE + 3])
	assert(!ok, "expected a short destination refused")
}

@(test)
testVideoNackLayoutAndRoundTrip :: proc(t: ^testing.T) {
	_ = t
	assert(VIDEO_NACK_BLOCKS_MAX == 14, "expected 874 fragments in 14 blocks of 64")
	assert(VIDEO_NACK_MAX_SIZE == 218, "expected a NACK of at most 218 bytes")
	nack := VideoNack {
		roomId       = 0x04030201,
		senderUserId = 0x08070605,
		kind         = .Screen,
	}
	// Fragments of one block share an entry; another block or frame starts a new one.
	assert(VideoNack_add(&nack, 0x0D0C0B0A, 0), "expected room for the first fragment")
	assert(VideoNack_add(&nack, 0x0D0C0B0A, 63), "expected room for the second fragment")
	assert(VideoNack_add(&nack, 0x0D0C0B0A, 64 + 9), "expected room for another block")
	assert(VideoNack_add(&nack, 0x0D0C0B0B, 1), "expected room for another frame")
	assert(nack.entryCount == 3, fmt.tprintf("expected 3 entries, got %d", nack.entryCount))

	buffer: [VIDEO_NACK_MAX_SIZE]u8
	n, ok := encodeVideoNack(nack, buffer[:])
	assert(ok && n == 10 + 3 * 13, fmt.tprintf("expected 49 bytes, got %d", n))
	expected := [?]u8 {
		0x01, 0x02, 0x03, 0x04, // roomId
		0x05, 0x06, 0x07, 0x08, // senderUserId
		0x01, // kind
		0x03, // entryCount
		0x0A, 0x0B, 0x0C, 0x0D, 0x00, 0x01, 0, 0, 0, 0, 0, 0, 0x80,
		0x0A, 0x0B, 0x0C, 0x0D, 0x01, 0x00, 0x02, 0, 0, 0, 0, 0, 0,
		0x0B, 0x0B, 0x0C, 0x0D, 0x00, 0x02, 0, 0, 0, 0, 0, 0, 0,
	}
	assert(mem.compare(buffer[:n], expected[:]) == 0, "expected the documented NACK layout")
	decoded, decodeOK := decodeVideoNack(buffer[:n])
	assert(decodeOK && decoded == nack, fmt.tprintf("expected the NACK back, got %v", decoded))

	// The largest NACK, and one entry more than it holds.
	full := VideoNack {
		kind = .Camera,
	}
	for index in 0 ..< VIDEO_NACK_ENTRIES_MAX {
		block := u8(VIDEO_NACK_BLOCKS_MAX - 1)
		assert(VideoNack_addMask(&full, u32(index), block, max(u64)), "expected room")
	}
	assert(!VideoNack_add(&full, 99, 0), "expected a full NACK to refuse another entry")
	last := (VIDEO_NACK_BLOCKS_MAX - 1) * VIDEO_NACK_BLOCK_FRAGMENTS
	assert(
		VideoNack_add(&full, VIDEO_NACK_ENTRIES_MAX - 1, last),
		"expected a full NACK to take a fragment its last entry covers",
	)
	n, ok = encodeVideoNack(full, buffer[:])
	assert(ok && n == VIDEO_NACK_MAX_SIZE, "expected the largest NACK to fill the buffer")
	decoded, decodeOK = decodeVideoNack(buffer[:n])
	assert(decodeOK && decoded == full, "expected the largest NACK back")
}

// Everything but exactly the announced, meaningful entries is refused whole.
@(test)
testVideoNackMalformed :: proc(t: ^testing.T) {
	_ = t
	nack := VideoNack {
		roomId       = 1,
		senderUserId = 2,
		kind         = .Camera,
	}
	assert(VideoNack_add(&nack, 5, 3) && VideoNack_add(&nack, 6, 3), "expected two entries")
	base: [VIDEO_NACK_HEADER_SIZE + 2 * VIDEO_NACK_ENTRY_SIZE]u8
	n, ok := encodeVideoNack(nack, base[:])
	assert(ok && n == len(base), "expected the NACK to encode")

	for length in 0 ..< len(base) {
		_, decodeOK := decodeVideoNack(base[:length])
		assert(!decodeOK, fmt.tprintf("expected a NACK cut to %d bytes refused", length))
	}
	long: [len(base) + 1]u8
	copy(long[:], base[:])
	_, longOK := decodeVideoNack(long[:])
	assert(!longOK, "expected trailing bytes refused")

	Case :: struct {
		offset: int,
		value:  u8,
		reason: string,
	}
	cases := [?]Case {
		{8, 3, "an unknown kind"},
		{9, 0, "no entries"},
		{9, 1, "fewer entries than bytes"},
		{9, 3, "more entries than bytes"},
		{9, VIDEO_NACK_ENTRIES_MAX + 1, "too many entries"},
		{14, VIDEO_NACK_BLOCKS_MAX, "a block no frame has"},
		{15, 0, "an empty mask"},
	}
	for testCase in cases {
		data := base
		data[testCase.offset] = testCase.value
		_, decodeOK := decodeVideoNack(data[:])
		assert(!decodeOK, fmt.tprintf("expected %s refused", testCase.reason))
	}

	// The encoder refuses what the decoder would, and a destination that is too short.
	bad := nack
	bad.entryCount = 0
	_, ok = encodeVideoNack(bad, base[:])
	assert(!ok, "expected an empty NACK refused")
	bad = nack
	bad.entries[1].mask = 0
	_, ok = encodeVideoNack(bad, base[:])
	assert(!ok, "expected an empty mask refused")
	bad = nack
	bad.entries[0].block = VIDEO_NACK_BLOCKS_MAX
	_, ok = encodeVideoNack(bad, base[:])
	assert(!ok, "expected a bad block refused")
	bad = nack
	bad.kind = VideoStreamKind(7)
	_, ok = encodeVideoNack(bad, base[:])
	assert(!ok, "expected an unknown kind refused")
	_, ok = encodeVideoNack(nack, base[:len(base) - 1])
	assert(!ok, "expected a short destination refused")
}
