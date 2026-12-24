package client

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:testing"

// ServerSealRefused on its way in (protocol 49, seal_refused.odin): decoding and the harness's
// event. What the client does about one is tested where each kind of envelope is
// (direct_messages_e2ee_test.odin, room_chains_test.odin).

@(test)
testSealRefusedDecodesAndPrints :: proc(t: ^testing.T) {
	transport := ClientServerTransport {
		serverID = 988,
	}
	defer ClientServerTransport_deinit(&transport)
	receive :: proc(
		transport: ^ClientServerTransport,
		refused: common.ServerSealRefusedPayload,
		userIDs: []int,
	) -> ClientTransportRuntimeEvent {
		payload := refused
		payload.userIds = make([dynamic]int, 0, len(userIDs), context.temp_allocator)
		append(&payload.userIds, ..userIDs)
		data, err := cbor.marshal(payload, cbor.ENCODE_SMALL, context.temp_allocator)
		assert(err == nil, "expected the payload to encode")
		event, ok := ClientServerTransport_translateRuntimeOpenedPacket(
			transport,
			{messageType = .ServerSealRefused, payload = data},
		)
		assert(ok, "expected an event")
		return event
	}
	id := common.ClientMessageID{0 = 0xAB, 15 = 0x01}
	chain := common.ChainID{0 = 0xCD, 15 = 0x02}

	message := receive(&transport, {clientMessageId = id}, {7, 9})
	defer ClientTransportRuntimeEvent_deinit(&message)
	testing.expect(
		t,
		message.kind == .SealRefused &&
		message.serverID == 988 &&
		message.sealRefused.clientMessageId == id &&
		len(message.sealRefused.userIds) == 2 &&
		message.sealRefused.userIds[1] == 9,
		fmt.tprintf("expected the refused message, got %v", message.sealRefused),
	)
	line, kind, printed := headlessRenderRuntimeEvent(&message)
	defer delete(line)
	testing.expect(t, printed && kind == .SealRefused, "expected a seal_refused event")
	testExpectString(
		t,
		line,
		`{"event":"seal_refused","serverID":988,` +
		`"clientMessageID":"ab000000000000000000000000000001","roomID":0,"epoch":0,` +
		`"chainID":"","userIDs":[7,9]}`,
		"the refused message's JSON",
	)

	key := receive(&transport, {roomId = 3, epoch = 4, chainId = chain}, {7})
	defer ClientTransportRuntimeEvent_deinit(&key)
	keyLine, _, _ := headlessRenderRuntimeEvent(&key)
	defer delete(keyLine)
	testExpectString(
		t,
		keyLine,
		`{"event":"seal_refused","serverID":988,"clientMessageID":"","roomID":3,"epoch":4,` +
		`"chainID":"cd000000000000000000000000000002","userIDs":[7]}`,
		"the refused chain's JSON",
	)

	// One that names nobody, both a message and a chain, or neither is a protocol error.
	Bad :: struct {
		refused: common.ServerSealRefusedPayload,
		userIDs: []int,
	}
	for bad in ([]Bad {
			{{clientMessageId = id}, {}},
			{{clientMessageId = id}, {9, 7}},
			{{clientMessageId = id, roomId = 3, epoch = 4, chainId = chain}, {7}},
			{{chainId = chain}, {7}},
		}) {
		event := receive(&transport, bad.refused, bad.userIDs)
		defer ClientTransportRuntimeEvent_deinit(&event)
		testing.expect(
			t,
			event.kind == .ProtocolError && len(event.sealRefused.userIds) == 0,
			fmt.tprintf("expected %v refused, got %v", bad, event.kind),
		)
	}
}
