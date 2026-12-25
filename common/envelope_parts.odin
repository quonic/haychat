package common

// Uploading a large key envelope in parts (#86 package MD4, protocol 55,
// docs/plan/2026-12-24-multi-device.md, section 7.1).
//
// An envelope of a sender chain or a voice key has a wrap for every device in a room, up to 576 KB
// together. In one packet on the control channel that would hold up everything behind it. So from
// ENVELOPE_PART_WRAPS_MAX wraps on, ClientRoomKeyEnvelope and ClientVoiceKey carry only the core
// in envelope and the leaf hashes of all wraps in leafHashes, and the wraps follow in
// ClientEnvelopeWraps packets, with other packets in between.
//
// The signed core names the root over the leaf hashes, so the server checks the signature and the
// hashes with the first packet and every wrap when it comes, in whatever order. A session has one
// upload at a time: a new first packet ends the one before it, and wraps without an upload are
// dropped, because the server may have refused the first packet while they were on their way. One
// that stands still for ENVELOPE_PARTS_SECONDS is dropped too. Neither has an answer: a chain is
// used only when its envelope came back, and a voice key's listeners ask for it.

// The most wraps in one packet, and in an envelope that goes up whole: 32 KB.
ENVELOPE_PART_WRAPS_MAX :: 28
ENVELOPE_PARTS_SECONDS :: 30

// ClientEnvelopeWraps: consecutive wraps of the session's upload from position on, 1..
// ENVELOPE_PART_WRAPS_MAX of ENVELOPE_V3_WRAP_SIZE bytes. wraps is owned once decoded.
ClientEnvelopeWrapsPayload :: struct {
	position: u16,
	wraps:    []u8,
}

ClientEnvelopeWrapsPayload_deinit :: proc(payload: ^ClientEnvelopeWrapsPayload) {
	delete(payload.wraps)
	payload.wraps = nil
}

// One upload as the server collects it. Zero is none; free it with EnvelopeParts_deinit.
EnvelopeParts :: struct {
	envelope:   []u8, // owned: the core, and after it room for all wraps if they are kept
	coreLength: int,
	tree:       ^EnvelopeTree, // owned, over the leaf hashes
	received:   []bool, // owned, one for each wrap
	missing:    int,
}

EnvelopeParts_deinit :: proc(parts: ^EnvelopeParts) {
	delete(parts.envelope)
	free(parts.tree)
	delete(parts.received)
	parts^ = {}
}

// Begins an upload with its first packet. The caller checks the signature over the core, which
// envelope (borrowed from parts) is for. With keepWraps the wraps are put behind the core as they
// come; without it the caller does with them what it likes.
EnvelopeParts_begin :: proc(
	core: []u8,
	leafHashes: []u8,
	keepWraps: bool,
) -> (
	parts: EnvelopeParts,
	envelope: SealedEnvelope,
	err: E2EEError,
) {
	if len(core) == 0 || core[0] != SEALED_ENVELOPE_V3_VERSION {
		return {}, {}, .UnsupportedVersion
	}
	decoded := decodeSealedEnvelope(core) or_return
	if decoded.wrapCount * ENVELOPE_TREE_HASH_SIZE != len(leafHashes) {
		return {}, {}, .BadWrapCount
	}
	tree := new(EnvelopeTree)
	if !EnvelopeTree_build(tree, leafHashes) || EnvelopeTree_root(tree) != decoded.wrapRoot {
		free(tree)
		return {}, {}, .BadWrapRoot
	}
	kept := keepWraps ? decoded.wrapCount * ENVELOPE_V3_WRAP_SIZE : 0
	parts = EnvelopeParts {
		envelope   = make([]u8, len(core) + kept),
		coreLength = len(core),
		tree       = tree,
		received   = make([]bool, decoded.wrapCount),
		missing    = decoded.wrapCount,
	}
	copy(parts.envelope, core)
	envelope, err = decodeSealedEnvelope(EnvelopeParts_core(parts))
	return
}

EnvelopeParts_core :: proc(parts: EnvelopeParts) -> []u8 {
	return parts.envelope[:parts.coreLength]
}

// Takes the wraps of one packet. False if any of them is not the one that the core names there;
// nothing of the packet is taken then. One that came before is taken again without harm.
EnvelopeParts_add :: proc(parts: ^EnvelopeParts, position: int, wraps: []u8) -> bool {
	count := len(wraps) / ENVELOPE_V3_WRAP_SIZE
	if count == 0 ||
	   count > ENVELOPE_PART_WRAPS_MAX ||
	   len(wraps) != count * ENVELOPE_V3_WRAP_SIZE ||
	   position < 0 ||
	   position + count > len(parts.received) {
		return false
	}
	for index in 0 ..< count {
		hash := envelopeTreeLeafHash(envelopeV3Wrap(wraps, index))
		if hash != parts.tree.hashes[position + index] {
			return false
		}
	}
	if kept := parts.envelope[parts.coreLength:]; len(kept) > 0 {
		copy(kept[position * ENVELOPE_V3_WRAP_SIZE:], wraps)
	}
	for index in position ..< position + count {
		if !parts.received[index] {
			parts.received[index] = true
			parts.missing -= 1
		}
	}
	return true
}

// Whether every wrap is there. If they were kept, envelope is a whole one now, which
// checkEnvelopeV3Structure still has to accept: the order of the wraps shows only now.
EnvelopeParts_isComplete :: proc(parts: EnvelopeParts) -> bool {
	return len(parts.received) > 0 && parts.missing == 0
}
