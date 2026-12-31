package common

import "core:encoding/cbor"
import "core:fmt"
import "core:testing"

// The packets of own_device_protocol.odin.

@(test)
testOwnDevicePacketsRoundTrip :: proc(t: ^testing.T) {
	_ = t
	signer := makeMessageSigner(deviceTag(deviceTestKey("alice-phone").device), {})
	{
		envelope := [3]u8{3, 5, 1}
		sent := ClientOwnDeviceMessagePayload {
			number   = 41,
			urgent   = true,
			envelope = envelope[:],
			signer   = signer,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected the message to encode")
		defer delete(encoded)
		decoded: ClientOwnDeviceMessagePayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the message to decode")
		defer ClientOwnDeviceMessagePayload_deinit(&decoded)
		assert(
			decoded.number == 41 &&
			decoded.urgent &&
			string(decoded.envelope) == string(envelope[:]) &&
			decoded.signer == signer,
			fmt.tprintf("expected the message, got %v", decoded),
		)
	}
	{
		full := make([dynamic]DevicePublicKeyBytes)
		defer delete(full)
		append(&full, deviceTestKey("alice").device)
		encoded, err := cbor.marshal(
			ServerOwnDeviceMessageResultPayload{number = 41, result = .MailboxFull, full = full},
		)
		assert(err == nil, "expected the result to encode")
		defer delete(encoded)
		decoded: ServerOwnDeviceMessageResultPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the result to decode")
		defer ServerOwnDeviceMessageResultPayload_deinit(&decoded)
		assert(decoded.number == 41 && decoded.result == .MailboxFull, "expected the result")
		assert(len(decoded.full) == 1 && decoded.full[0] == full[0], "expected the device")
	}
	{
		core, wrap := [2]u8{3, 5}, [4]u8{0, 0, 9, 9}
		messages := make([dynamic]OwnDeviceMessage)
		defer delete(messages)
		append(&messages, OwnDeviceMessage{7, core[:], wrap[:], signer})
		sent := ServerOwnDeviceMessagesPayload {
			messages = messages,
			isPage   = true,
			missed   = true,
		}
		encoded, err := cbor.marshal(sent)
		assert(err == nil, "expected the page to encode")
		defer delete(encoded)
		decoded: ServerOwnDeviceMessagesPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected the page to decode")
		defer ServerOwnDeviceMessagesPayload_deinit(&decoded)
		assert(decoded.isPage && decoded.missed && !decoded.hasMore, "expected the page's flags")
		assert(len(decoded.messages) == 1, "expected one message")
		message := decoded.messages[0]
		assert(message.id == 7 && message.signer == signer, "expected the message")
		assert(string(message.ownWrap) == string(wrap[:]), "expected the device's part")
	}
	{
		ids := make([dynamic]int)
		defer delete(ids)
		append(&ids, 7, 9)
		confirmation := ClientConfirmOwnDeviceMessagesPayload {
			ids    = ids,
			missed = true,
		}
		encoded, err := cbor.marshal(confirmation)
		assert(err == nil, "expected the confirmation to encode")
		defer delete(encoded)
		decoded: ClientConfirmOwnDeviceMessagesPayload
		assert(cbor.unmarshal(encoded, &decoded) == nil, "expected it to decode")
		defer ClientConfirmOwnDeviceMessagesPayload_deinit(&decoded)
		assert(decoded.missed && len(decoded.ids) == 2 && decoded.ids[1] == 9, "expected both")
	}
}

// The numbers of docs/plan/2026-12-24-multi-device.md, 11.4 and 12.2: what the four other devices
// may store for one is together what a device may have, and a full set of a large account fits.
@(test)
testOwnDeviceMailboxLimits :: proc(t: ^testing.T) {
	_ = t
	assert(OWN_DEVICE_MAILBOX_MAX_BYTES == 4 << 20, "expected 4 MB for each device")
	assert(
		OWN_DEVICE_MAILBOX_SENDER_MAX_BYTES * OWN_DEVICE_RECIPIENTS_MAX ==
		OWN_DEVICE_MAILBOX_MAX_BYTES,
		"expected the others' shares to add up",
	)
	largest := ownDeviceMessageCost(
		sealedEnvelopeV3CoreSize(OWN_DEVICE_PLAINTEXT_MAX_BYTES),
	)
	assert(largest == 9297, fmt.tprintf("expected 9297 bytes for the largest, got %d", largest))
	assert(OWN_DEVICE_MAILBOX_URGENT_BYTES / largest >= 28, "expected room for 28 urgent ones")
	assert(
		sealedEnvelopeV3Size(OWN_DEVICE_RECIPIENTS_MAX, OWN_DEVICE_PLAINTEXT_MAX_BYTES) <=
		OWN_DEVICE_ENVELOPE_MAX_BYTES,
		"expected the largest envelope to be taken",
	)
}
