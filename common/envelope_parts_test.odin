package common

import "core:fmt"
import "core:testing"

// Uploading a large key envelope in parts (envelope_parts.odin).

PARTS_TEST_WRAPS :: 2 * ENVELOPE_PART_WRAPS_MAX + 5

// A signed envelope for PARTS_TEST_WRAPS accounts, as a client has it before it uploads it. core is
// part of whole; everything is freed with it.
@(private = "file")
TestPartsEnvelope :: struct {
	whole:      []u8,
	core:       []u8,
	wraps:      []u8,
	leafHashes: []u8,
}

@(private = "file")
testPartsEnvelope :: proc() -> (test: TestPartsEnvelope) {
	privateKey, _, keysOK := generateIdentityKeyPair()
	assert(keysOK, "expected an identity key pair")
	recipients: [PARTS_TEST_WRAPS]EnvelopeRecipient
	recipient := testRecipient("alice", 1)
	for &entry, index in recipients {
		entry = recipient
		entry.userID = index + 1
	}
	plaintext := [4]u8{1, 2, 3, 4}
	size := sealedEnvelopeV3Size(PARTS_TEST_WRAPS, len(plaintext))
	test.whole = make([]u8, size, context.temp_allocator)
	aad := [?]u8{9}
	n, err := sealEnvelopeV3(
		.VoiceKey,
		aad[:],
		plaintext[:],
		recipients[:],
		privateKey,
		test.whole,
	)
	assert(err == .None && n == size, fmt.tprintf("expected the envelope to seal, got %v", err))
	coreLength := size - PARTS_TEST_WRAPS * ENVELOPE_V3_WRAP_SIZE
	test.core = test.whole[:coreLength]
	test.wraps = test.whole[coreLength:]
	test.leafHashes = make([]u8, PARTS_TEST_WRAPS * ENVELOPE_TREE_HASH_SIZE, context.temp_allocator)
	envelopeV3LeafHashes(test.wraps, test.leafHashes)
	return
}

@(private = "file")
testPartsWraps :: proc(test: TestPartsEnvelope, position, count: int) -> []u8 {
	return test.wraps[position * ENVELOPE_V3_WRAP_SIZE:][:count * ENVELOPE_V3_WRAP_SIZE]
}

@(test)
testEnvelopePartsInAnyOrder :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test := testPartsEnvelope()
	parts, envelope, err := EnvelopeParts_begin(test.core, test.leafHashes, true)
	defer EnvelopeParts_deinit(&parts)
	assert(err == .None, fmt.tprintf("expected the first packet taken, got %v", err))
	assert(envelope.wrapCount == PARTS_TEST_WRAPS, "expected the core's number of wraps")
	assert(!EnvelopeParts_isComplete(parts), "expected all wraps to be missing")

	last := 2 * ENVELOPE_PART_WRAPS_MAX
	assert(EnvelopeParts_add(&parts, last, testPartsWraps(test, last, 5)), "the last ones first")
	assert(
		EnvelopeParts_add(&parts, 0, testPartsWraps(test, 0, ENVELOPE_PART_WRAPS_MAX)),
		"the first ones",
	)
	// The same again changes nothing, and neither does an overlap.
	assert(EnvelopeParts_add(&parts, 3, testPartsWraps(test, 3, 10)), "some a second time")
	assert(
		parts.missing == ENVELOPE_PART_WRAPS_MAX && !EnvelopeParts_isComplete(parts),
		fmt.tprintf("expected the middle to be missing, got %d wraps", parts.missing),
	)
	middle := ENVELOPE_PART_WRAPS_MAX
	assert(
		EnvelopeParts_add(&parts, middle, testPartsWraps(test, middle, ENVELOPE_PART_WRAPS_MAX)),
		"the middle",
	)
	assert(EnvelopeParts_isComplete(parts), "expected every wrap")
	assert(string(parts.envelope) == string(test.whole), "expected the envelope as it was sealed")
	_, err = checkEnvelopeV3Structure(parts.envelope)
	assert(err == .None, fmt.tprintf("expected a whole envelope, got %v", err))
}

@(test)
testEnvelopePartsRefusals :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	test := testPartsEnvelope()

	// The first packet: another number of hashes, another hash, and no version 3 core.
	parts, _, err := EnvelopeParts_begin(
		test.core,
		test.leafHashes[:len(test.leafHashes) - ENVELOPE_TREE_HASH_SIZE],
		true,
	)
	assert(err == .BadWrapCount && parts.envelope == nil, fmt.tprintf("one hash less: %v", err))
	test.leafHashes[40] ~= 1
	parts, _, err = EnvelopeParts_begin(test.core, test.leafHashes, true)
	assert(err == .BadWrapRoot && parts.envelope == nil, fmt.tprintf("a changed hash: %v", err))
	test.leafHashes[40] ~= 1
	parts, _, err = EnvelopeParts_begin(nil, nil, true)
	assert(err == .UnsupportedVersion, fmt.tprintf("nothing at all: %v", err))
	parts, _, err = EnvelopeParts_begin(test.whole[:len(test.whole) - 1], test.leafHashes, true)
	assert(err != .None && parts.envelope == nil, "expected a core with something after it refused")

	parts, _, err = EnvelopeParts_begin(test.core, test.leafHashes, true)
	assert(err == .None, fmt.tprintf("expected the first packet taken, got %v", err))
	defer EnvelopeParts_deinit(&parts)
	refused :: proc(parts: ^EnvelopeParts, position: int, wraps: []u8, what: string) {
		assert(!EnvelopeParts_add(parts, position, wraps), fmt.tprintf("refused: %s", what))
		assert(parts.missing == PARTS_TEST_WRAPS, fmt.tprintf("nothing kept: %s", what))
	}
	refused(&parts, 0, nil, "no wraps")
	refused(&parts, 0, test.wraps[:ENVELOPE_V3_WRAP_SIZE - 1], "a part of a wrap")
	refused(&parts, 0, test.wraps[:ENVELOPE_V3_WRAP_SIZE + 1], "a wrap and a byte")
	refused(&parts, 0, testPartsWraps(test, 0, ENVELOPE_PART_WRAPS_MAX + 1), "too many")
	refused(&parts, 1, testPartsWraps(test, 0, 2), "at another position")
	refused(&parts, -1, testPartsWraps(test, 0, 2), "before the first")
	refused(&parts, PARTS_TEST_WRAPS - 1, testPartsWraps(test, 0, 2), "past the last")
	// One changed byte in the last wrap of a packet: the ones before it are not kept either.
	test.wraps[5 * ENVELOPE_V3_WRAP_SIZE - 1] ~= 1
	refused(&parts, 0, testPartsWraps(test, 0, 5), "a changed wrap")
	assert(!EnvelopeParts_isComplete(parts), "expected nothing complete")
	assert(!EnvelopeParts_isComplete({}), "expected no upload to be none that is complete")
}
