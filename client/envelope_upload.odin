package client

import "../common"
import "core:slice"
import "vendor:ENet"

// Uploading a large key envelope in parts (protocol 55, #86, common/envelope_parts.odin).
//
// An envelope with more than ENVELOPE_PART_WRAPS_MAX wraps goes up as its core with the leaf
// hashes, and then its wraps in packets of at most 32 KB. ENVELOPE_PARTS_IN_FLIGHT of those are on
// their way at a time, so everything else on the control channel has at most those in front of it.
//
// The server takes one upload of a session at a time, and a new one ends the one before it. A voice
// key goes first, because somebody is not heard until it is there, and in it the wraps for those in
// the call. A chain's upload that it interrupts starts again from its beginning. Uploads end with
// their session. Whoever asked for one hears of it as of any other envelope: a chain comes back,
// a voice key is asked for by whoever lacks it.
//
// All of it needs the network worker's lock.

ENVELOPE_PARTS_IN_FLIGHT :: 2

EnvelopeUploadFirst :: union {
	common.ClientRoomKeyEnvelopePayload,
	common.ClientVoiceKeyPayload,
}

EnvelopeUploadRange :: struct {
	position, count: int,
}

EnvelopeUpload :: struct {
	first:   EnvelopeUploadFirst, // Owned: its envelope is the core
	wraps:   []u8, // Owned
	ranges:  []EnvelopeUploadRange, // Owned: the packets with wraps, in the order they go out
	started: bool, // first is sent
	next:    int, // The range that is sent next
}

EnvelopeUpload_deinit :: proc(upload: ^EnvelopeUpload) {
	switch &first in upload.first {
	case common.ClientRoomKeyEnvelopePayload:
		common.ClientRoomKeyEnvelopePayload_deinit(&first)
	case common.ClientVoiceKeyPayload:
		common.ClientVoiceKeyPayload_deinit(&first)
	}
	delete(upload.wraps)
	delete(upload.ranges)
	upload^ = {}
}

ClientServerTransport_clearEnvelopeUploads :: proc(transport: ^ClientServerTransport) {
	for &upload in transport.envelopeUploads {
		EnvelopeUpload_deinit(&upload)
	}
	delete(transport.envelopeUploads)
	transport.envelopeUploads = nil
}

// Sends a key envelope: at once, or as an upload that ClientServerTransport_sendEnvelopeParts moves
// along. first is borrowed and has the whole envelope. firstUserIDs are the accounts whose wraps go
// before the others.
ClientServerTransport_sendKeyEnvelope :: proc(
	transport: ^ClientServerTransport,
	first: EnvelopeUploadFirst,
	firstUserIDs: []int = nil,
) -> bool {
	messageType := common.MessageType.ClientRoomKeyEnvelope
	envelope: []u8
	isVoice := false
	switch payload in first {
	case common.ClientRoomKeyEnvelopePayload:
		envelope = payload.envelope
	case common.ClientVoiceKeyPayload:
		envelope = payload.envelope
		messageType = .ClientVoiceKey
		isVoice = true
	}
	if isVoice {
		// Whatever key is on its way is an older one.
		ClientServerTransport_dropVoiceUploads(transport)
	}
	decoded, err := common.checkEnvelopeV3Structure(envelope)
	if err != .None {
		ClientServerTransport_setLastError(transport, "Invalid key envelope")
		return false
	}
	if decoded.wrapCount <= common.ENVELOPE_PART_WRAPS_MAX {
		switch payload in first {
		case common.ClientRoomKeyEnvelopePayload:
			return ClientServerTransport_sendEncryptedRuntimeMessage(
				transport,
				messageType,
				payload,
			)
		case common.ClientVoiceKeyPayload:
			return ClientServerTransport_sendEncryptedRuntimeMessage(
				transport,
				messageType,
				payload,
			)
		}
	}
	if !ClientServerTransport_isConnected(transport) {
		ClientServerTransport_setLastError(transport, NOT_CONNECTED_MESSAGE)
		return false
	}
	leafHashes := make([]u8, decoded.wrapCount * common.ENVELOPE_TREE_HASH_SIZE)
	common.envelopeV3LeafHashes(decoded.wraps, leafHashes)
	upload := EnvelopeUpload {
		first  = first,
		wraps  = slice.clone(decoded.wraps),
		ranges = envelopeUploadRanges(decoded.wraps, firstUserIDs),
	}
	core := slice.clone(envelope[:len(envelope) - len(decoded.wraps)])
	switch &payload in upload.first {
	case common.ClientRoomKeyEnvelopePayload:
		payload.envelope, payload.leafHashes = core, leafHashes
	case common.ClientVoiceKeyPayload:
		payload.envelope, payload.leafHashes = core, leafHashes
	}
	if isVoice {
		if len(transport.envelopeUploads) > 0 {
			interrupted := &transport.envelopeUploads[0]
			interrupted.started = false
			interrupted.next = 0
		}
		inject_at(&transport.envelopeUploads, 0, upload)
	} else {
		append(&transport.envelopeUploads, upload)
	}
	return ClientServerTransport_sendEnvelopeParts(transport)
}

@(private = "file")
ClientServerTransport_dropVoiceUploads :: proc(transport: ^ClientServerTransport) {
	#reverse for &upload, index in transport.envelopeUploads {
		if _, isVoice := upload.first.(common.ClientVoiceKeyPayload); isVoice {
			EnvelopeUpload_deinit(&upload)
			ordered_remove(&transport.envelopeUploads, index)
		}
	}
}

// Whether a part of an upload may go out now.
ClientServerTransport_envelopePartIsDue :: proc(transport: ^ClientServerTransport) -> bool {
	return(
		len(transport.envelopeUploads) > 0 &&
		ClientServerTransport_isConnected(transport) &&
		transport.enetPackets != nil &&
		transport.enetPackets.envelopeParts < ENVELOPE_PARTS_IN_FLIGHT \
	)
}

// Sends what may go out now. The network worker calls it on every pass. False when the connection
// failed over it.
ClientServerTransport_sendEnvelopeParts :: proc(transport: ^ClientServerTransport) -> bool {
	for ClientServerTransport_envelopePartIsDue(transport) {
		upload := &transport.envelopeUploads[0]
		sent := false
		if !upload.started {
			switch payload in upload.first {
			case common.ClientRoomKeyEnvelopePayload:
				sent = ClientServerTransport_sendEnvelopePart(
					transport,
					.ClientRoomKeyEnvelope,
					payload,
				)
			case common.ClientVoiceKeyPayload:
				sent = ClientServerTransport_sendEnvelopePart(transport, .ClientVoiceKey, payload)
			}
		} else {
			range := upload.ranges[upload.next]
			start := range.position * common.ENVELOPE_V3_WRAP_SIZE
			sent = ClientServerTransport_sendEnvelopePart(
				transport,
				.ClientEnvelopeWraps,
				common.ClientEnvelopeWrapsPayload {
					position = u16(range.position),
					wraps = upload.wraps[start:][:range.count * common.ENVELOPE_V3_WRAP_SIZE],
				},
			)
		}
		if !sent {
			// A failed session has dropped the uploads already. Otherwise this one cannot go out.
			if ClientServerTransport_isConnected(transport) {
				EnvelopeUpload_deinit(&transport.envelopeUploads[0])
				ordered_remove(&transport.envelopeUploads, 0)
			}
			return false
		}
		if !upload.started {
			upload.started = true
			continue
		}
		upload.next += 1
		if upload.next == len(upload.ranges) {
			EnvelopeUpload_deinit(upload)
			ordered_remove(&transport.envelopeUploads, 0)
		}
	}
	return true
}

@(private = "file")
ClientServerTransport_sendEnvelopePart :: proc(
	transport: ^ClientServerTransport,
	messageType: common.MessageType,
	payload: any,
) -> bool {
	parts := &transport.enetPackets.envelopeParts
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		messageType,
		payload,
		parts,
	)
}

// Runs when ENet is done with a packet: the server has it, or the connection ended.
clientENetPacketDone :: proc "c" (packet: ^ENet.Packet) {
	if inFlight := cast(^int)packet.userData; inFlight != nil {
		inFlight^ -= 1
	}
}

// The packets that wraps go up in: first those for firstUserIDs, then the others. A packet has
// consecutive wraps, so the first ones may be small.
@(private)
envelopeUploadRanges :: proc(wraps: []u8, firstUserIDs: []int) -> []EnvelopeUploadRange {
	ranges := make([dynamic]EnvelopeUploadRange, 0, 32)
	count := len(wraps) / common.ENVELOPE_V3_WRAP_SIZE
	for goesFirst in ([2]bool{true, false}) {
		isOpen := false
		for index in 0 ..< count {
			userID := common.envelopeV3WrapUserID(common.envelopeV3Wrap(wraps, index))
			if slice.contains(firstUserIDs, userID) != goesFirst {
				isOpen = false
				continue
			}
			if isOpen && ranges[len(ranges) - 1].count < common.ENVELOPE_PART_WRAPS_MAX {
				ranges[len(ranges) - 1].count += 1
			} else {
				append(&ranges, EnvelopeUploadRange{index, 1})
				isOpen = true
			}
		}
	}
	shrink(&ranges)
	return ranges[:]
}
