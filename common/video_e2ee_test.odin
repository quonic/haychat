package common

import "core:fmt"
import "core:mem"
import "core:testing"

// Sealed video frames (protocol 36, video_e2ee.odin). The vectors come from
// dev/tools/e2ee-vectors.py: alice's camera, screen and sound keys derived from the voice key of
// voice_e2ee_test.odin, and a 100-byte VP9 frame sealed under the camera key, with every input
// SHA-256 of a label.

@(private = "file")
KAT_VIDEO_KEY_CAMERA :: "8e79b390eef499ff179203a782e4ef8649afb6673401b09783156283e5df89a9"
@(private = "file")
KAT_VIDEO_KEY_SCREEN :: "ec597a68678845e362ee39196c9d92dd5f6cd789413648e2ca0c4d10ba4dc3ac"
@(private = "file")
KAT_VIDEO_KEY_SOUND :: "53101b5eb78521c306443b93bb17dea0e59162634eabc8b7817032a714e860c5"
@(private = "file")
KAT_VIDEO_FRAME_AAD ::
	"686179636861742d766964656f2d6672616d652d7631bbf324b19315c060c0eeda3cfd001a3c80d5" +
	"29e2dfb89fadc5156a993b996cc62a00000000000000070000000000000003000000000000004788" +
	"cfd808d5097c9ec6b98729af98850700000007f24d9635b7d5e6a0231b05a06b8ef80001e1100000" +
	"b01e040003010107"
@(private = "file")
KAT_VIDEO_FRAME ::
	"01073e49f04c830ee8c8d083b9dde9317877b6c5c1bc03f1aa8a0def758f213acc5670d4f3e1fb75" +
	"32a6e00ade21a8125ab18e35dab9307cfb0baf91821e9b7e0e8f8450e3f17cd60444d7535ecabf95" +
	"6ec61227ea22000c2fe020baa2ed2796930f7e2cf1067fa03bcb8173a42a170e3ad904033e95"

@(private = "file")
videoTestLabel :: proc(label: string) -> [32]u8 {
	return hashBytes(transmute([]u8)label)
}

@(private = "file")
videoTestVoiceKey :: proc() -> VoiceKey {
	return VoiceKey(videoTestLabel("haychat-e2ee-test-voice-key"))
}

@(private = "file")
videoTestStreamSession :: proc() -> VideoStreamSessionID {
	label := videoTestLabel("haychat-e2ee-test-video-stream-session")
	id: VideoStreamSessionID
	copy(id[:], label[:VIDEO_STREAM_SESSION_ID_SIZE])
	return id
}

@(private = "file")
videoTestFields :: proc() -> VideoFrameAADFields {
	serverPrivate := IdentityPrivateKeyBytes(videoTestLabel("haychat-e2ee-test-server-identity"))
	serverPublic, ok := identityPublicKeyFromPrivateKey(serverPrivate)
	assert(ok, "expected the test server key")
	session := videoTestLabel("haychat-e2ee-test-voice-session")
	fields := VideoFrameAADFields {
		serverIdentityPublicKey = serverPublic,
		roomID                  = 42,
		senderUserID            = 7,
		epoch                   = 3,
		generation              = 7,
		streamSessionID         = videoTestStreamSession(),
		kind                    = .Camera,
		codec                   = .VP9,
		frameNumber             = 4321,
		timestamp               = 270000,
		flags                   = VIDEO_FRAGMENT_FLAG_KEYFRAME |
		VIDEO_FRAGMENT_FLAG_LAYER_SYNC |
		VIDEO_FRAGMENT_FLAG_SEALED,
		layer                   = 0x01,
	}
	copy(fields.voiceSessionID[:], session[:VOICE_SESSION_ID_SIZE])
	return fields
}

@(private = "file")
videoTestFrame :: proc() -> [100]u8 {
	frame: [100]u8
	parts := [4]string {
		"haychat-e2ee-test-video-frame",
		"haychat-e2ee-test-video-frame-2",
		"haychat-e2ee-test-video-frame-3",
		"haychat-e2ee-test-video-frame-4",
	}
	for part, index in parts {
		hash := videoTestLabel(part)
		copy(frame[index * 32:], hash[:])
	}
	return frame
}

@(private = "file")
videoTestHex :: proc(hexValue: string, buffer: []u8) -> []u8 {
	bytes := buffer[:len(hexValue) / 2]
	assert(decodeHexIntoBuffer(hexValue, bytes), "expected the vector hex")
	return bytes
}

@(test)
testVideoE2EEConstants :: proc(t: ^testing.T) {
	_ = t
	assert(VIDEO_E2EE_VERSION == 1, "expected sealed video version 1")
	assert(VIDEO_E2EE_OVERHEAD == 18, "expected 18 bytes of overhead (version, keyId, tag)")
	assert(
		VIDEO_FRAME_AAD_SIZE == 128,
		fmt.tprintf("expected a 128-byte AAD, got %d", VIDEO_FRAME_AAD_SIZE),
	)
	assert(
		VIDEO_E2EE_FRAME_MAX_BYTES + VIDEO_E2EE_OVERHEAD == VIDEO_FRAME_MAX_BYTES,
		"expected a sealed frame of the largest size to fit VIDEO_FRAME_MAX_BYTES",
	)
	assert(VIDEO_KEY_INFO == "haychat-video-key-v1", "expected the video key info label")
	assert(VIDEO_FRAME_AAD_DOMAIN == "haychat-video-frame-v1", "expected the frame AAD label")
}

@(test)
testVideoKeyDerivationVectors :: proc(t: ^testing.T) {
	_ = t
	voiceKey := videoTestVoiceKey()
	session := videoTestStreamSession()
	expected: [3][VIDEO_KEY_SIZE]u8
	videoTestHex(KAT_VIDEO_KEY_CAMERA, expected[0][:])
	videoTestHex(KAT_VIDEO_KEY_SCREEN, expected[1][:])
	videoTestHex(KAT_VIDEO_KEY_SOUND, expected[2][:])

	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	camera, screen, sound: VideoKey
	{
		context.allocator = mem.tracking_allocator(&tracking)
		camera = deriveVideoKey(&voiceKey, session, .Camera)
		screen = deriveVideoKey(&voiceKey, session, .Screen)
		sound = deriveVideoKey(&voiceKey, session, .ScreenSound)
	}
	assert(tracking.total_allocation_count == 0, "expected the derivation not to allocate")
	assert(
		string(camera[:]) == string(expected[0][:]),
		"expected the camera key vector",
	)
	assert(
		string(screen[:]) == string(expected[1][:]),
		"expected the screen key vector",
	)
	assert(
		string(sound[:]) == string(expected[2][:]),
		"expected the key vector of a screen's sound",
	)

	// Another stream run or another voice key gives another key.
	otherSession := session
	otherSession[0] ~= 1
	other := deriveVideoKey(&voiceKey, otherSession, .Camera)
	assert(string(other[:]) != string(camera[:]), "expected a new run to derive a new key")
	otherVoice := voiceKey
	otherVoice[31] ~= 1
	other = deriveVideoKey(&otherVoice, session, .Camera)
	assert(string(other[:]) != string(camera[:]), "expected a new voice key to derive a new key")
	VideoKey_wipe(&other)
	zero: VideoKey
	assert(other == zero, "expected VideoKey_wipe to zero the key")
}

@(test)
testVideoFrameVectorAndRoundTripWithoutAllocating :: proc(t: ^testing.T) {
	_ = t
	voiceKey := videoTestVoiceKey()
	fields := videoTestFields()
	key := deriveVideoKey(&voiceKey, fields.streamSessionID, fields.kind)
	frame := videoTestFrame()
	sealed: [256]u8
	opened: [256]u8
	katBuffer: [256]u8
	kat := videoTestHex(KAT_VIDEO_FRAME, katBuffer[:])
	aadBuffer: [VIDEO_FRAME_AAD_SIZE]u8
	katAAD := videoTestHex(KAT_VIDEO_FRAME_AAD, aadBuffer[:])
	aad := makeVideoFrameAAD(fields)
	assert(string(aad[:]) == string(katAAD), "expected the AAD vector bytes")

	tracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tracking)
	tempTracking: mem.Tracking_Allocator
	mem.tracking_allocator_init(&tempTracking, context.allocator)
	defer mem.tracking_allocator_destroy(&tempTracking)
	n: int
	sealResult, openResult: VideoFrameSealResult
	plaintext: []u8
	{
		context.allocator = mem.tracking_allocator(&tracking)
		context.temp_allocator = mem.tracking_allocator(&tempTracking)
		n, sealResult = sealVideoFrame(&key, fields, frame[:], sealed[:])
		plaintext, openResult = openVideoFrame(&key, fields, sealed[:n], opened[:])
	}
	assert(
		tracking.total_allocation_count == 0 && tempTracking.total_allocation_count == 0,
		fmt.tprintf(
			"expected no allocation, got %d and %d",
			tracking.total_allocation_count,
			tempTracking.total_allocation_count,
		),
	)
	assert(sealResult == .Ok && n == len(frame) + VIDEO_E2EE_OVERHEAD, "expected the seal")
	assert(len(kat) == n && string(sealed[:n]) == string(kat), "expected the frame vector bytes")
	assert(openResult == .Ok && string(plaintext) == string(frame[:]), "expected the frame back")
	assert(videoFragmentLooksSealed(sealed[:n]), "expected the relay to see a sealed frame")
	version, keyID, peekOK := peekVideoFrameHeader(sealed[:n])
	assert(peekOK && version == 1 && keyID == 7, "expected version 1 and keyId 7")
}

// A changed header field, flag (other than SEALED), layer, codec, timestamp or streamSessionId
// must fail to open (design 6).
@(test)
testVideoFrameBindsEveryAADField :: proc(t: ^testing.T) {
	_ = t
	voiceKey := videoTestVoiceKey()
	fields := videoTestFields()
	key := deriveVideoKey(&voiceKey, fields.streamSessionID, fields.kind)
	katBuffer: [256]u8
	kat := videoTestHex(KAT_VIDEO_FRAME, katBuffer[:])
	opened: [256]u8

	changed: [17]VideoFrameAADFields
	for &field in changed {
		field = fields
	}
	changed[0].serverIdentityPublicKey[0] ~= 1
	changed[1].roomID += 1
	changed[2].senderUserID += 1
	changed[3].epoch += 1
	changed[4].voiceSessionID[15] ~= 0x80
	changed[5].generation += 0x100 // the same keyId: only the AAD tells them apart
	changed[6].streamSessionID[0] ~= 1
	changed[7].kind = .Screen
	changed[8].codec = VideoCodec(2)
	changed[9].frameNumber += 1
	changed[10].timestamp += 3000
	changed[11].flags ~= VIDEO_FRAGMENT_FLAG_KEYFRAME
	changed[12].flags ~= VIDEO_FRAGMENT_FLAG_LAYER_SYNC
	changed[13].flags ~= VIDEO_FRAGMENT_FLAG_DISCARDABLE
	changed[14].flags ~= 0x80 // an unknown bit is ignored by readers, but still bound
	changed[15].layer = makeVideoLayer(2, 0)
	changed[16].layer = makeVideoLayer(1, 1)
	for field, index in changed {
		_, result := openVideoFrame(&key, field, kat, opened[:])
		assert(result == .BadTag, fmt.tprintf("AAD field %d: expected BadTag: %v", index, result))
	}

	// SEALED is the one flag the AAD leaves out: the seal decides it, not the header.
	unsealedFlag := fields
	unsealedFlag.flags &~= VIDEO_FRAGMENT_FLAG_SEALED
	frame, result := openVideoFrame(&key, unsealedFlag, kat, opened[:])
	assert(result == .Ok && len(frame) == 100, fmt.tprintf("expected SEALED ignored: %v", result))

	// A key ID that names another generation, with or without the matching generation.
	other := fields
	other.generation += 1
	_, result = openVideoFrame(&key, other, kat, opened[:])
	assert(result == .WrongKeyID, fmt.tprintf("expected WrongKeyID, got %v", result))
	copied: [256]u8
	data := copied[:len(kat)]
	copy(data, kat)
	data[1] = videoKeyIDForGeneration(other.generation)
	_, result = openVideoFrame(&key, other, data, opened[:])
	assert(result == .BadTag, fmt.tprintf("expected a changed keyId to fail: %v", result))
	copy(data, kat)
	data[0] = 2
	_, result = openVideoFrame(&key, fields, data, opened[:])
	assert(result == .UnsupportedVersion, fmt.tprintf("expected version 2 refused, got %v", result))

	// The screen key, another stream run's key, the ciphertext and the tag.
	screenKey := deriveVideoKey(&voiceKey, fields.streamSessionID, .Screen)
	_, result = openVideoFrame(&screenKey, fields, kat, opened[:])
	assert(result == .BadTag, fmt.tprintf("expected the screen key to fail, got %v", result))
	copy(data, kat)
	data[50] ~= 1
	_, result = openVideoFrame(&key, fields, data, opened[:])
	assert(result == .BadTag, fmt.tprintf("expected a changed ciphertext to fail, got %v", result))
	for value in opened[:len(kat) - VIDEO_E2EE_OVERHEAD] {
		assert(value == 0, "expected no plaintext left behind after a failed open")
	}
	copy(data, kat)
	data[len(data) - 1] ~= 1
	_, result = openVideoFrame(&key, fields, data, opened[:])
	assert(result == .BadTag, fmt.tprintf("expected a changed tag to fail, got %v", result))
	// A frame cut short (a lost last fragment the receiver did not notice) fails too.
	_, result = openVideoFrame(&key, fields, kat[:len(kat) - 1], opened[:])
	assert(result == .BadTag, fmt.tprintf("expected a short frame to fail, got %v", result))
}

@(test)
testVideoFrameSizes :: proc(t: ^testing.T) {
	_ = t
	voiceKey := videoTestVoiceKey()
	fields := videoTestFields()
	key := deriveVideoKey(&voiceKey, fields.streamSessionID, fields.kind)
	dst: [64]u8
	_, result := sealVideoFrame(&key, fields, nil, dst[:])
	assert(result == .EmptyFrame, fmt.tprintf("expected an empty frame refused, got %v", result))
	frame: [47]u8
	_, result = sealVideoFrame(&key, fields, frame[:], dst[:])
	assert(result == .BufferTooSmall, fmt.tprintf("expected a small dst refused, got %v", result))
	n: int
	n, result = sealVideoFrame(&key, fields, frame[:46], dst[:])
	assert(result == .Ok && n == 64, fmt.tprintf("expected 46 + 18 bytes, got %d %v", n, result))
	small: [45]u8
	_, result = openVideoFrame(&key, fields, dst[:n], small[:])
	assert(result == .BufferTooSmall, fmt.tprintf("expected a small open dst refused: %v", result))
	_, result = openVideoFrame(&key, fields, dst[:VIDEO_E2EE_OVERHEAD], small[:])
	assert(result == .Truncated, fmt.tprintf("expected an empty sealed frame refused: %v", result))

	// The largest frame and one byte more, without allocating the buffers on the stack.
	big := make([]u8, VIDEO_FRAME_MAX_BYTES + 1)
	defer delete(big)
	bigDst := make([]u8, VIDEO_FRAME_MAX_BYTES + 1)
	defer delete(bigDst)
	n, result = sealVideoFrame(&key, fields, big[:VIDEO_E2EE_FRAME_MAX_BYTES], bigDst)
	assert(
		result == .Ok && n == VIDEO_FRAME_MAX_BYTES,
		fmt.tprintf("expected the largest frame to seal to 1 MiB, got %d %v", n, result),
	)
	_, result = sealVideoFrame(&key, fields, big[:VIDEO_E2EE_FRAME_MAX_BYTES + 1], bigDst)
	assert(result == .FrameTooLarge, fmt.tprintf("expected one byte more refused, got %v", result))
	count, countOK := videoFrameFragmentCount(n)
	assert(
		countOK && count == VIDEO_FRAME_FRAGMENTS_MAX,
		fmt.tprintf("expected the largest frame in 874 fragments, got %d", count),
	)
	assert(!videoFragmentLooksSealed(nil), "expected an empty payload not to look sealed")
	plain := [3]u8{0x82, 0x49, 0x83} // a VP9 frame header starts with the frame marker bits
	assert(!videoFragmentLooksSealed(plain[:]), "expected a VP9 frame not to look sealed")
}

// Sealing or opening in place (or into any overlapping dst) is refused before anything is
// written, as the voice datagram procedures do.
@(test)
testVideoFrameRefusesOverlappingBuffers :: proc(t: ^testing.T) {
	_ = t
	voiceKey := videoTestVoiceKey()
	fields := videoTestFields()
	key := deriveVideoKey(&voiceKey, fields.streamSessionID, fields.kind)
	buffer: [128]u8
	for &b, i in buffer {
		b = u8(i)
	}
	before := buffer
	_, result := sealVideoFrame(&key, fields, buffer[:32], buffer[:])
	assert(result == .BuffersOverlap, fmt.tprintf("expected in-place seal refused, got %v", result))
	_, result = sealVideoFrame(&key, fields, buffer[40:72], buffer[:64])
	assert(result == .BuffersOverlap, fmt.tprintf("expected an overlap refused, got %v", result))
	assert(buffer == before, "expected a refused seal to leave the buffer unchanged")

	sealed: [64]u8
	n, sealResult := sealVideoFrame(&key, fields, buffer[:32], sealed[:])
	assert(sealResult == .Ok, fmt.tprintf("expected a separate dst to seal, got %v", sealResult))
	copy(buffer[:], sealed[:n])
	_, result = openVideoFrame(&key, fields, buffer[:n], buffer[:])
	assert(result == .BuffersOverlap, fmt.tprintf("expected in-place open refused, got %v", result))
	_, result = openVideoFrame(&key, fields, buffer[:n], buffer[n - 1:])
	assert(result == .BuffersOverlap, fmt.tprintf("expected an overlap refused, got %v", result))
	opened: [64]u8
	frame, openResult := openVideoFrame(&key, fields, buffer[:n], opened[:])
	assert(
		openResult == .Ok && len(frame) == 32,
		fmt.tprintf("expected a separate dst to open, got %v", openResult),
	)
	// Adjacent but not overlapping buffers are fine.
	frame, openResult = openVideoFrame(&key, fields, buffer[:n], buffer[n:])
	assert(openResult == .Ok, fmt.tprintf("expected an adjacent dst to open, got %v", openResult))
}
