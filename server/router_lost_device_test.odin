#+private file
package server

import "../common"
import "core:encoding/cbor"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// A member asks for the server's help against somebody whom the member's lost computer let into an
// encrypted room (#86 package MD6, protocol 60). What the database decides is in
// database_room_devices_test.odin.

ROOM :: 7

lostWord :: proc(client: RouterVoiceTestClient) -> common.LostDevice {
	_, device, _ := common.generateIdentityKeyPair()
	now := time.time_to_unix(time.now())
	lost, ok := common.signLostDevice(
		client.identityKey,
		common.DevicePublicKeyBytes(device),
		u64(now - 86_400),
		u64(now) * 1_000,
	)
	assert(ok, "expected the word about the lost computer")
	return lost
}

ask :: proc(h: ^RouterTestHarness, client: ^RouterVoiceTestClient, lost: []u8, userID := 9) {
	routerTestSendSealed(
		h,
		&client.transport,
		client.peerID,
		.ClientRemoveAddedByLost,
		common.ClientRemoveAddedByLostPayload{roomId = ROOM, userId = userID, lost = lost},
	)
}

expectAnswer :: proc(
	drain: ^RouterVoiceTestDrain,
	peerID: u32,
	expected: common.AddedByLostResult,
) {
	answer := routerAdminTestDecode(
		drain,
		peerID,
		.ServerRemoveAddedByLostResult,
		common.ServerRemoveAddedByLostResultPayload,
	)
	assert(
		answer.roomId == ROOM && answer.userId == 9 && answer.result == expected,
		fmt.tprintf("expected %v, got %v", expected, answer),
	)
}

// The types of what one peer got, in order, each with a space behind it.
packetsOf :: proc(drain: RouterVoiceTestDrain, peerID: u32) -> string {
	types := strings.builder_make(context.temp_allocator)
	for entry in drain.packets {
		if entry.peerID == peerID {
			fmt.sbprintf(&types, "%v ", entry.packet.messageType)
		}
	}
	return strings.to_string(types)
}

removedResult :: proc() -> common.DatabaseRemoveAddedByLostResult {
	result := common.DatabaseRemoveAddedByLostResult {
		result = .Removed,
		update = {roomId = ROOM, afterVersion = 4},
	}
	append(&result.update.entries, slice.clone([]u8{1, 2, 3}))
	append(&result.memberUserIDs, 42, 43)
	append(&result.update.memberUserIDs, 42, 43)
	append(&result.update.managerUserIDs, 43)
	return result
}

// What the server writes to its log when the database answers. Temporary.
answerAndReadLog :: proc(
	h: ^RouterTestHarness,
	query: DatabaseQuery,
	result: common.DatabaseRemoveAddedByLostResult,
) -> string {
	read, write, pipeErr := os.pipe()
	assert(pipeErr == nil, fmt.tprintf("expected a pipe: %v", pipeErr))
	stdout := os.stdout
	os.stdout = write
	routerDevicesTestAnswer(h, query, result)
	os.stdout = stdout
	os.close(write)
	log, readErr := os.read_entire_file(read, context.temp_allocator)
	os.close(read)
	assert(readErr == nil, fmt.tprintf("expected the log: %v", readErr))
	return string(log)
}

@(test)
testRemovalOfWhomALostComputerLetIn :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient {
		{peerID = 1, userID = 42},
		{peerID = 2, userID = 43},
		{peerID = 3, userID = 9},
		{peerID = 4, userID = 50},
	}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])

	lost := lostWord(clients[0])
	encoded := common.encodeLostDevice(lost)
	ask(&h, &clients[0], encoded[:])
	query := routerPollDatabaseQuery(&h)
	request, ok := query.request.(common.DatabaseRemoveAddedByLostRequest)
	assert(
		ok &&
		request.actorUserId == 42 &&
		request.roomId == ROOM &&
		request.targetUserId == 9 &&
		request.lost == lost &&
		request.serverIdentityPublicKey == h.state.serverIdentityPublicKey,
		"expected the request with the session's own account",
	)
	log := answerAndReadLog(&h, query, removedResult())
	assert(
		strings.contains(log, "[RoomLog] User 42 had user 9 taken out of room"),
		fmt.tprintf("expected who asked in the server's log, got %q", log),
	)
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	// The one who asked finds the entry in the log before the answer; who is gone hears it too.
	expected := [?]string {
		"ServerRoomLog ServerRoomMembershipChanged ServerRemoveAddedByLostResult ",
		"ServerRoomLog ServerRoomMembershipChanged ",
		"ServerRoomLog ServerRoomMembershipChanged ",
		"",
	}
	for client, index in clients {
		got := packetsOf(drain, client.peerID)
		assert(
			got == expected[index],
			fmt.tprintf("peer %d: expected %s, got %s", client.peerID, expected[index], got),
		)
	}
	expectAnswer(&drain, 1, .Removed)

	// Who asked is gone by then: the others hear of the entry all the same, and nothing goes to a
	// session that may have the same peer ID by now.
	ask(&h, &clients[0], encoded[:])
	pending := routerPollDatabaseQuery(&h)
	MainRouterState_handlePeerDisconnected(&h.pm, &h.state, 1)
	offline := routerVoiceTestDrain(&h, clients[:]) // the others hear that they left
	RouterVoiceTestDrain_deinit(&offline)
	routerDevicesTestAnswer(&h, pending, removedResult())
	after := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&after)
	assert(
		packetsOf(after, 1) == "" && packetsOf(after, 2) == expected[1],
		"expected the members told, and nobody at the place of the one who left",
	)
}

@(test)
testRequestsAboutALostComputerAreChecked :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient{{peerID = 1, userID = 42}, {peerID = 2, userID = 43}}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])

	own := lostWord(clients[0])
	otherDay := own
	otherDay.since -= 1
	for lost in ([?]common.LostDevice{lostWord(clients[1]), otherDay, {}}) {
		encoded := common.encodeLostDevice(lost)
		ask(&h, &clients[0], encoded[:])
		routerTestExpectNoDatabaseQuery(&h, "expected nothing asked for a word that is not valid")
		drain := routerVoiceTestDrain(&h, clients[:])
		defer RouterVoiceTestDrain_deinit(&drain)
		expectAnswer(&drain, 1, .Invalid)
	}
	encoded := common.encodeLostDevice(own)
	ask(&h, &clients[0], encoded[:40])
	short := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&short)
	expectAnswer(&short, 1, .Invalid)

	ask(&h, &clients[0], encoded[:], userID = 0)
	routerTestExpectNoDatabaseQuery(&h, "expected nothing asked about nobody")
	nobody := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&nobody)
	assert(packetsOf(nobody, 1) == "ServerProtocolError ", "expected it refused")

	// A refusal reaches only who asked, and so does a database that does not answer.
	for failed in ([?]bool{false, true}) {
		ask(&h, &clients[0], encoded[:])
		query := routerPollDatabaseQuery(&h)
		if failed {
			MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "gone")
			IPC__database_query_request_deinit(query.request)
		} else {
			log := answerAndReadLog(&h, query, {result = .OtherAdded})
			assert(!strings.contains(log, "[RoomLog]"), log)
		}
		drain := routerVoiceTestDrain(&h, clients[:])
		defer RouterVoiceTestDrain_deinit(&drain)
		assert(len(drain.packets) == 1, "expected one answer")
		expectAnswer(&drain, 1, failed ? .Failed : .OtherAdded)
	}
}

// Each request has the database go through a whole log under the room's lock. Past its limit a
// session hears that it did not work, and the database hears nothing. The limit is the session's
// own, and comes back with time.
@(test)
testRequestsAboutALostComputerAreLimited :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	clients := [?]RouterVoiceTestClient{{peerID = 1, userID = 42}, {peerID = 2, userID = 43}}
	routerVoiceTestConnect(&h, clients[:])
	defer routerVoiceTestDisconnectAll(clients[:])
	words: [2][common.LOST_DEVICE_SIZE]u8
	for client, index in clients {
		words[index] = common.encodeLostDevice(lostWord(client))
	}
	asks :: proc(h: ^RouterTestHarness, client: ^RouterVoiceTestClient, word: []u8) {
		ask(h, client, word)
		IPC__database_query_request_deinit(routerPollDatabaseQuery(h).request)
	}
	for _ in 0 ..< common.LOST_DEVICE_HELP_REQUESTS_BURST {
		asks(&h, &clients[0], words[0][:])
	}
	ask(&h, &clients[0], words[0][:])
	routerTestExpectNoDatabaseQuery(&h, "expected nothing asked past the limit")
	drain := routerVoiceTestDrain(&h, clients[:])
	defer RouterVoiceTestDrain_deinit(&drain)
	assert(len(drain.packets) == 1, "expected one answer")
	expectAnswer(&drain, 1, .Failed)

	asks(&h, &clients[1], words[1][:])
	bucket := &(&h.state.peerSessions[1]).lostDeviceHelpRequests
	bucket.at = time.tick_add(bucket.at, -5 * time.Second)
	for _ in 0 ..< 2 {
		asks(&h, &clients[0], words[0][:])
	}
	MainRouterState_failPendingDatabaseRequests(&h.pm, &h.state, "gone")
	rest := routerVoiceTestDrain(&h, clients[:])
	RouterVoiceTestDrain_deinit(&rest)
}

@(test)
testRequestAboutALostComputerNeedsASignIn :: proc(t: ^testing.T) {
	routerTestLock(t)
	h := routerTestHarness_init()
	defer routerTestHarness_deinit(&h)
	h.state.connectedPeers[1] = true
	payload, err := cbor.marshal(common.ClientRemoveAddedByLostPayload{roomId = 1, userId = 2})
	assert(err == nil, "expected the payload to encode")
	defer delete(payload)
	MainRouterState_handleClientRemoveAddedByLost(&h.pm, &h.state, 1, payload)
	routerTestExpectNoDatabaseQuery(&h, "expected nothing for a session that is not signed in")
}
