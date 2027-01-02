package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Devices of a contact whose signed date does not fit what this computer knew before (#442,
// keystore_pin_heard.odin): where their lines stand in the conversation, what the dialog says, and
// that an honest device is not called strange. The times are around now, because the pins go by the
// computer's clock.

@(private = "file")
SERVER_A :: 1401
@(private = "file")
SERVER_B :: 1402
@(private = "file")
SELF :: 1
// Bob has another ID on every server.
@(private = "file")
BOB :: 7
@(private = "file")
BOB_ON_B :: 9
@(private = "file")
DAY :: i64(24 * 60 * 60)

// A profile with its key stores on the disk, on two servers, and Bob, whose devices are those of
// account. There are three messages with him on the first server: 30, 10 and 3 days ago.
@(private = "file")
HeardTest :: struct {
	state:   State,
	dir:     string,
	now:     i64,
	account: TestDeviceAccount,
	// What the first of them published on each server. Other keys from the same second would be
	// refused, and the answer with them.
	bundles: map[int]common.UserKeyBundle,
}

@(private = "file")
HeardTest_init :: proc(test: ^HeardTest, name: string) {
	test.dir = configTestCreateTempDir(name)
	test.now = e2eeNowUnix()
	servers := make([dynamic]Server, 0, 2, context.temp_allocator)
	for id in ([2]int{SERVER_A, SERVER_B}) {
		_, key, _ := common.generateIdentityKeyPair()
		append(&servers, testServer(id, key))
	}
	test.state = testStateWithServers(servers)
	delete(test.state.keyStoreDir)
	test.state.keyStoreDir = strings.clone(test.dir)
	// The key that his messages are signed with.
	test.account = testDeviceAccount(BOB)
	privateKey, publicKey := testMessageIdentity(BOB)
	test.account.first = {privateKey, common.DevicePublicKeyBytes(publicKey)}
	test.account.devices[0].deviceKey = test.account.first.key
	HeardTest_connect(test)
}

@(private = "file")
HeardTest_deinit :: proc(test: ^HeardTest) {
	State_deinit(&test.state)
	delete(test.bundles)
	configTestRemovePathIfExists(test.dir)
}

// Signs in to the first server, and opens the conversation there.
@(private = "file")
HeardTest_connect :: proc(test: ^HeardTest) {
	state := &test.state
	testApplyConnectedAs(state, SERVER_A, SELF, false)
	state.selected_server_id = SERVER_A
	testApplyUserList(state, SERVER_A, {id = BOB, nickname = "Bob"})
	testApplyDirectHistory(state, SERVER_A, SELF, BOB, false, 11, 12, 13)
	// The messages came with a pin that no server has told anything of: the tests begin without.
	if pin := HeardTest_pin(test); len(pin.bundles) == 0 {
		testRemovePin(&State_e2eeServer(state, SERVER_A).store, BOB)
	}
	state.selected_dm_peer_id = BOB
	ages := [3]i64{30, 10, 3}
	for &message, index in testDirectCache(state, SERVER_A, BOB).messages {
		delete(message.timestamp)
		message.timestamp = formatServerTimestampUS((test.now - ages[index] * DAY) * 1_000_000)
	}
}

// The client ends and starts again, with what is on the disk.
@(private = "file")
HeardTest_restart :: proc(test: ^HeardTest) {
	State_e2eeSaveDueStores(&test.state)
	config := Config_clone(test.state.config)
	defer Config_deinit(&config)
	State_deinit(&test.state)
	test.state = State_initFromConfig(config)
	delete(test.state.keyStoreDir)
	test.state.keyStoreDir = strings.clone(test.dir)
	HeardTest_connect(test)
}

@(private = "file")
HeardTest_add :: proc(test: ^HeardTest, addedAt: i64) -> TestDevice {
	return TestDeviceAccount_add(&test.account, u64(addedAt))
}

// The account's next list has another date for the device.
@(private = "file")
HeardTest_date :: proc(test: ^HeardTest, added: TestDevice, addedAt: i64) {
	for &device in test.account.devices {
		if device.deviceKey == added.key {
			device.addedAt = u64(addedAt)
		}
	}
}

// A server's whole answer about Bob, with everything that his account has now.
@(private = "file")
HeardTest_answer :: proc(test: ^HeardTest, serverID := SERVER_A, lists: ..[]u8) {
	answer := lists
	if len(lists) == 0 {
		answer = {TestDeviceAccount_list(test.account, u64(test.now))}
	}
	server, _ := State_serverConfig(&test.state, serverID)
	serverKey, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeysReceived,
		serverID = serverID,
	}
	userID := serverID == SERVER_A ? BOB : BOB_ON_B
	bundle, wasPublished := test.bundles[serverID]
	if !wasPublished || bundle.identityPublicKey != TestDeviceAccount_key(test.account) {
		bundle = testBundleOf(test.account, test.account.first, serverKey, 2_000)
		bundle.userId = userID
		test.bundles[serverID] = bundle
	}
	append(&event.userKeys, bundle)
	for list in answer {
		append(&event.userDeviceLists, common.UserDeviceList{userID, slice.clone(list)})
	}
	State_applyRuntimeEvent(&test.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

// The digest that a server gives at a sign-in when it has what the pin has.
@(private = "file")
HeardTest_sameDigest :: proc(test: ^HeardTest) {
	pin := HeardTest_pin(test)
	bundles := make([dynamic]common.DeviceBundleDigest, context.temp_allocator)
	for bundle in pin.bundles {
		digest := common.encryptionKeyBundleDigest(
			common.IdentityPublicKeyBytes(bundle.deviceKey),
			bundle.encryptionPublicKey,
			bundle.kemAlgorithm,
			bundle.kemDigest,
			bundle.createdAt,
		)
		append(&bundles, common.DeviceBundleDigest{deviceKey = bundle.deviceKey, digest = digest})
	}
	event := ClientTransportRuntimeEvent {
		kind     = .UserKeyDigestsReceived,
		serverID = SERVER_A,
	}
	digest := common.accountKeyDigest(pin.known.accountKey, pin.known.devices[:], bundles[:])
	append(&event.userKeyDigests, common.UserKeyDigest{userId = BOB, digest = digest})
	State_applyRuntimeEvent(&test.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
HeardTest_pin :: proc(test: ^HeardTest, serverID := SERVER_A) -> ^KeyPin {
	pin, _ := KeyStore_pin(
		&State_e2eeServer(&test.state, serverID).store,
		serverID == SERVER_A ? BOB : BOB_ON_B,
	)
	return pin
}

// The last time that the server said everything was so many days ago, in an earlier session.
@(private = "file")
HeardTest_away :: proc(test: ^HeardTest, days: i64, serverID := SERVER_A) {
	State_e2eeConnectionReset(&test.state, serverID)
	pin := HeardTest_pin(test, serverID)
	pin.heardAt = test.now - days * DAY
	pin.firstSeen = min(pin.firstSeen, pin.heardAt)
}

// The server was heard of last at this time.
@(private = "file")
HeardTest_packet :: proc(test: ^HeardTest, at: i64, serverID := SERVER_A) {
	index := State_selectedTransportIndexForServerID(test.state, serverID)
	test.state.serverTransports[index].heardAt = at
}

// The store as it is in the file.
@(private = "file")
HeardTest_heardOnDisk :: proc(test: ^HeardTest) -> i64 {
	store := &State_e2eeServer(&test.state, SERVER_A).store
	return heardInFile(store.path, store.serverPublicKey)
}

@(private = "file")
heardInFile :: proc(path: string, serverKey: common.IdentityPublicKeyBytes) -> i64 {
	data, err := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(err == nil, "expected the key store")
	read := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&read)
	pin, _ := KeyStore_pin(&read, BOB)
	return pin.heardAt
}

@(private = "file")
dayOf :: proc(at: i64) -> string {
	return strings.clone(messageDeviceDate(u64(at)), context.temp_allocator)
}

// The transcript, with "* " before what nobody wrote.
@(private = "file")
expectTranscript :: proc(
	t: ^testing.T,
	test: ^HeardTest,
	what: string,
	expected: ..string,
	loc := #caller_location,
) {
	lines := make([dynamic]string, context.temp_allocator)
	for line in buildDirectConversationView(&test.state).lines {
		append(&lines, line.isEvent ? fmt.tprintf("* %s", line.content) : line.content)
	}
	testing.expectf(
		t,
		slice.equal(lines[:], expected),
		"%s: expected %v, got %v",
		what,
		expected,
		lines,
		loc = loc,
	)
}

// Somebody who has Bob's account key adds a computer and dates it years back. Whoever knew Bob
// without it sees that at the end of the conversation, live and after a restart, and once. A
// second list with an even earlier date changes nothing.
@(test)
testADeviceThatIsDatedBackHasItsLineWhereItWasHeardOf :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_dated_back")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	// The first look: these were there.
	HeardTest_add(&test, test.now - 300 * DAY)
	HeardTest_answer(&test)
	nothing := [?]string{"message 11", "message 12", "message 13"}
	expectTranscript(t, &test, "the first look", ..nothing[:])

	dated := test.now - 200 * DAY
	stranger := HeardTest_add(&test, dated)
	HeardTest_answer(&test)
	said := fmt.tprintf("* Bob added a device, dated %s.", dayOf(dated))
	expected := [?]string{"message 11", "message 12", "message 13", said}
	expectTranscript(t, &test, "heard of it", ..expected[:])
	heardAt := KeyPin_heardLateAt(HeardTest_pin(&test)^, stranger.key)
	lineID := 0
	for line in buildDirectConversationView(&test.state).lines {
		lineID = line.isEvent ? line.messageID : lineID
	}

	HeardTest_restart(&test)
	expectTranscript(t, &test, "after a restart", ..expected[:])
	HeardTest_answer(&test)
	expectTranscript(t, &test, "the same answer again", ..expected[:])
	lines := buildDirectConversationView(&test.state).lines
	testing.expect_value(t, lines[len(lines) - 1].messageID, lineID)
	testing.expect_value(t, KeyPin_heardLateAt(HeardTest_pin(&test)^, stranger.key), heardAt)

	// With an even earlier date it has another text, and the same place.
	earlier := HeardTest_pin(&test).heardLate[0].heardAt - 5 * DAY
	HeardTest_pin(&test).heardLate[0].heardAt = earlier
	dated -= 50 * DAY
	HeardTest_date(&test, stranger, dated)
	HeardTest_answer(&test)
	said = fmt.tprintf("* Bob added a device, dated %s.", dayOf(dated))
	testing.expect_value(t, len(HeardTest_pin(&test).heardLate), 1)
	testing.expect_value(t, KeyPin_heardLateAt(HeardTest_pin(&test)^, stranger.key), earlier)
	expectTranscript(
		t,
		&test,
		"an even earlier date",
		"message 11",
		"message 12",
		said,
		"message 13",
	)
	HeardTest_pin(&test).heardLate[0].heardAt = heardAt

	assert(State_openVerifyDialog(&test.state, SERVER_A, BOB), "expected the dialog")
	testing.expect_value(
		t,
		buildVerifyDialogView(&test.state).devicesText,
		fmt.tprintf(
			"3 devices: since 1970-01-01, since %s, since %s (known here since %s)",
			dayOf(test.now - 300 * DAY),
			dayOf(dated),
			dayOf(heardAt),
		),
	)

	// It goes again, and the list says that it went long ago: not before it came.
	TestDeviceAccount_remove(&test.account, stranger, u64(dated + DAY))
	HeardTest_answer(&test)
	expectTranscript(
		t,
		&test,
		"the removal",
		"message 11",
		"message 12",
		"message 13",
		said,
		"* Bob removed a device.",
	)
}

// Bob adds a computer while this client is connected. That it is dated a moment or some hours
// before this computer heard of it is how clocks are, and nothing is said of it.
@(test)
testADeviceThatComesNowIsOnlyAdded :: proc(t: ^testing.T) {
	for age in ([]i64{2, 20 * 60 * 60, -20 * 60 * 60}) {
		test: HeardTest
		HeardTest_init(&test, "hc442_now")
		defer HeardTest_deinit(&test)
		HeardTest_answer(&test)
		HeardTest_add(&test, test.now - age)
		HeardTest_answer(&test)
		expected := [?]string{"message 11", "message 12", "message 13", "* Bob added a device."}
		expectTranscript(t, &test, fmt.tprintf("%d s before", age), ..expected[:])
		assert(State_openVerifyDialog(&test.state, SERVER_A, BOB), "expected the dialog")
		text := buildVerifyDialogView(&test.state).devicesText
		testing.expectf(t, !strings.contains(text, "known"), "expected only the date, got %q", text)
		HeardTest_restart(&test)
		expectTranscript(t, &test, "after a restart", ..expected[:])
	}
	free_all(context.temp_allocator)
}

// A client that runs for days is told of every change at once, without another whole answer. What
// comes now with a date from before was not there then.
@(test)
testADatedDeviceIsHeardOfInALongSession :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_long_session")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_pin(&test).heardAt = test.now - 14 * DAY
	HeardTest_add(&test, test.now - 7 * DAY)
	HeardTest_answer(&test)
	said := fmt.tprintf("* Bob added a device, dated %s.", dayOf(test.now - 7 * DAY))
	expectTranscript(t, &test, "live", "message 11", "message 12", "message 13", said)
}

// A session lasted for days, and then somebody dates a device into it. However it ended, the next
// one knows that there was no such device. After a crash an hour of it is not known at most.
@(test)
testADeviceCannotBeDatedIntoTheLastSession :: proc(t: ^testing.T) {
	for end in ([]string{"the client's exit", "a lost connection", "a crash"}) {
		test: HeardTest
		HeardTest_init(&test, "hc442_last_session")
		defer HeardTest_deinit(&test)
		test.state.e2eeNowOverrideMS = 1_000
		State_e2eeConnectionReset(&test.state, SERVER_A)
		HeardTest_answer(&test)
		HeardTest_pin(&test).heardAt = test.now - 5 * DAY
		saved, reason := KeyStore_save(&State_e2eeServer(&test.state, SERVER_A).store)
		assert(saved, reason)
		HeardTest_packet(&test, test.now - 60)
		switch end {
		case "a lost connection":
			testApplyDisconnected(&test.state, SERVER_A)
			State_e2eeSaveDueStores(&test.state)
		case "a crash":
			for minutes in ([]i64{59, 61}) {
				test.state.e2eeNowOverrideMS = 1_000 + minutes * 60_000
				State_e2eeTick(&test.state)
				State_e2eeSaveDueStores(&test.state)
				expected := minutes > 60 ? test.now - 60 : test.now - 5 * DAY
				testing.expect_value(t, HeardTest_heardOnDisk(&test), expected)
			}
			HeardTest_pin(&test).isCurrent = false // Nothing moves at the end
		}
		HeardTest_restart(&test)
		testing.expectf(
			t,
			HeardTest_pin(&test).heardAt == test.now - 60,
			"%s: expected the last packet's time, got %d",
			end,
			HeardTest_pin(&test).heardAt - test.now,
		)
		HeardTest_add(&test, test.now - 4 * DAY)
		HeardTest_answer(&test)
		said := fmt.tprintf("* Bob added a device, dated %s.", dayOf(test.now - 4 * DAY))
		expectTranscript(t, &test, end, "message 11", "message 12", "message 13", said)
	}
	free_all(context.temp_allocator)
}

// The computer slept for two days, and the sessions end only when it wakes up. What Bob added
// meanwhile has its date, whichever server tells of it first.
@(test)
testASleepIsNoTimeInWhichTheServerWasHeard :: proc(t: ^testing.T) {
	for first in ([]int{SERVER_A, SERVER_B}) {
		test: HeardTest
		HeardTest_init(&test, "hc442_sleep")
		defer HeardTest_deinit(&test)
		testApplyConnectedAs(&test.state, SERVER_B, SELF, false)
		for serverID in ([]int{SERVER_A, SERVER_B}) {
			HeardTest_answer(&test, serverID)
			HeardTest_pin(&test, serverID).heardAt = test.now - 6 * DAY
			HeardTest_packet(&test, test.now - 5 * DAY, serverID)
		}
		added := HeardTest_add(&test, test.now - 4 * DAY)
		// The first one is connected again before the other one's end is noticed.
		State_e2eeConnectionReset(&test.state, first)
		HeardTest_answer(&test, first)
		for serverID in ([]int{SERVER_A, SERVER_B}) {
			pin := HeardTest_pin(&test, serverID)
			testing.expect(t, len(pin.known.devices) == 2, "expected the device known")
			testing.expect_value(t, KeyPin_heardLateAt(pin^, added.key), 0)
		}
		expectTranscript(
			t,
			&test,
			"added in the sleep",
			"message 11",
			"message 12",
			"* Bob added a device.",
			"message 13",
		)
	}
	free_all(context.temp_allocator)
}

// The server of the conversation has been there for five days and said nothing of a device. Another
// one, where nobody looked for two weeks, has a list with it that is dated into that time.
@(test)
testAnotherServerCannotDateADeviceIntoASession :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_other_server")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	testApplyConnectedAs(&test.state, SERVER_B, SELF, false)
	HeardTest_answer(&test)
	HeardTest_answer(&test, SERVER_B)
	HeardTest_pin(&test).heardAt = test.now - 5 * DAY
	HeardTest_packet(&test, test.now - 1)
	HeardTest_away(&test, 14, SERVER_B)
	HeardTest_add(&test, test.now - 4 * DAY)
	HeardTest_answer(&test, SERVER_B)
	said := fmt.tprintf("* Bob added a device, dated %s.", dayOf(test.now - 4 * DAY))
	expectTranscript(t, &test, "told", "message 11", "message 12", "message 13", said)

	// Two pins that heard of it at different times: the one that tells has the earlier one.
	a := KeyPin_clone(HeardTest_pin(&test)^)
	b := KeyPin_init(BOB, a.known.accountKey)
	defer KeyPin_deinit(&a)
	defer KeyPin_deinit(&b)
	a.heardLate[0].heardAt = test.now - 2 * DAY
	b.heardAt = test.now - DAY
	assert(KeyPin_learnFrom(&b, a), "expected the list learned")
	testing.expect_value(t, len(b.heardLate), 1)
	testing.expect_value(t, b.heardLate[0].heardAt, test.now - 2 * DAY)
}

// Only a pin that a server speaks for in this session is current: not a copy, and not one that the
// user accepted, which may have been offered in an earlier one. Nor does the packet of a session
// count that the client has not heard of yet.
@(test)
testAPinIsCurrentOnlyInItsSession :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_current")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	pin := HeardTest_pin(&test)
	assert(pin.isCurrent, "expected a whole answer")
	copied := KeyPin_clone(pin^)
	testing.expect(t, !copied.isCurrent, "expected a copy to know nothing of the session")
	KeyPin_deinit(&copied)

	pin.heardAt = test.now - DAY
	HeardTest_packet(&test, test.now)
	index := State_selectedTransportIndexForServerID(test.state, SERVER_A)
	test.state.serverTransports[index].sessionGeneration += 1
	State_e2eeConnectionReset(&test.state, SERVER_A)
	testing.expect_value(t, pin.heardAt, test.now - DAY)
	test.state.serverTransports[index].sessionGeneration -= 1

	test.account = testDeviceAccount(BOB)
	HeardTest_answer(&test)
	State_e2eeConnectionReset(&test.state, SERVER_A)
	assert(State_e2eeTrustNewKey(&test.state, SERVER_A, BOB), "expected the new key accepted")
	testing.expect(t, !HeardTest_pin(&test).isCurrent, "expected no session for the new key")
}

// This computer's clock went back. The line stands after everything that was said before.
@(test)
testALineIsNotBeforeTheLastTimeThatWasHeard :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_clock_back")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_away(&test, -3)
	added := HeardTest_add(&test, test.now - DAY)
	HeardTest_answer(&test)
	testing.expect_value(
		t,
		KeyPin_heardLateAt(HeardTest_pin(&test)^, added.key),
		test.now + 3 * DAY,
	)
}

// The caller of State_disconnectAll puts other key stores in the place of these.
@(test)
testNothingIsLeftToWriteWhenEverySessionEnds :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_disconnect_all")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_pin(&test).heardAt = test.now - 5 * DAY
	HeardTest_packet(&test, test.now - 60)
	State_disconnectAll(&test.state)
	testing.expect_value(t, HeardTest_heardOnDisk(&test), test.now - 60)
	testing.expect(t, !State_e2eeServer(&test.state, SERVER_A).saveDue, "expected it written")
}

// The user removes the server while its session lasts. The key store stays, for when it comes back.
@(test)
testARemovedServersSessionEndsInItsKeyStore :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_removed")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_pin(&test).heardAt = test.now - 5 * DAY
	HeardTest_packet(&test, test.now - 60)
	store := State_e2eeServer(&test.state, SERVER_A).store
	path := strings.clone(store.path, context.temp_allocator)
	Server_deinit(&test.state.config.servers[0])
	ordered_remove(&test.state.config.servers, 0)
	State_reconfigureNetwork(&test.state)
	assert(State_e2eeServerIndex(test.state, SERVER_A) < 0, "expected the server gone")
	testing.expect_value(t, heardInFile(path, store.serverPublicKey), test.now - 60)
}

// The server is connected and has not said everything yet: its packets say nothing of what Bob
// added while this computer was away.
@(test)
testPacketsBeforeTheWholeAnswerMoveNothing :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_unsaid")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_away(&test, 14)
	HeardTest_packet(&test, test.now - DAY)
	State_e2eeHeardUntil(&test.state, SERVER_A)
	tablet := HeardTest_add(&test, test.now - 7 * DAY)
	HeardTest_answer(&test)
	testing.expect_value(t, KeyPin_heardLateAt(HeardTest_pin(&test)^, tablet.key), 0)
	said := "* Bob added a device."
	expectTranscript(t, &test, "away", "message 11", "message 12", said, "message 13")
}

// Nobody writes a time from before 1970, so a file with one is not trusted.
@(test)
testAKeyStoreWithANegativeTimeIsNotWritten :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_negative")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	store := &State_e2eeServer(&test.state, SERVER_A).store
	for heardAt in ([]i64{1, -1, min(i64)}) {
		HeardTest_pin(&test).heardAt = heardAt
		data, encoded := keyStoreEncode(store^)
		assert(encoded, "expected the store to encode")
		defer delete(data)
		read := keyStoreParse(data, store.serverPublicKey)
		defer KeyStore_deinit(&read)
		testing.expectf(t, read.writable == (heardAt > 0), "%d: got %v", heardAt, read.writable)
	}
	HeardTest_pin(&test).heardAt = 1
	HeardTest_pin(&test).replacedAt = -1
	data, encoded := keyStoreEncode(store^)
	assert(encoded, "expected the store to encode")
	defer delete(data)
	read := keyStoreParse(data, store.serverPublicKey)
	defer KeyStore_deinit(&read)
	testing.expect(t, !read.writable, "expected a line from before 1970 refused")
}

// Nobody was here for two weeks. What Bob added meanwhile stands at its date, between the messages
// of that time. Only what is dated from before that is as new as the day on which it is heard of.
@(test)
testWhoWasAwaySeesDevicesAtTheirDates :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_away")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_away(&test, 14)
	HeardTest_add(&test, test.now - 7 * DAY)
	HeardTest_answer(&test)
	expected := [?]string{"message 11", "message 12", "* Bob added a device.", "message 13"}
	expectTranscript(t, &test, "added while away", ..expected[:])
	HeardTest_restart(&test)
	expectTranscript(t, &test, "after a restart", ..expected[:])

	HeardTest_answer(&test)
	HeardTest_away(&test, 14)
	HeardTest_add(&test, test.now - 15 * DAY)
	HeardTest_answer(&test)
	expectTranscript(
		t,
		&test,
		"dated before",
		"message 11",
		"message 12",
		"* Bob added a device.",
		"message 13",
		fmt.tprintf("* Bob added a device, dated %s.", dayOf(test.now - 15 * DAY)),
	)
}

// Somebody adds a computer with the right date, and then signs a list that dates it back. The line
// stays where it was, or it would be gone from where the user reads.
@(test)
testALineStaysWhenItsDeviceIsDatedBackLater :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_dated_later")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_away(&test, 14)
	added := HeardTest_add(&test, test.now - 7 * DAY)
	HeardTest_answer(&test)
	dated := test.now - 200 * DAY
	HeardTest_date(&test, added, dated)
	HeardTest_answer(&test)
	said := fmt.tprintf("* Bob added a device, dated %s.", dayOf(dated))
	expected := [?]string{"message 11", "message 12", said, "message 13"}
	expectTranscript(t, &test, "dated back", ..expected[:])
	HeardTest_restart(&test)
	expectTranscript(t, &test, "after a restart", ..expected[:])
}

// A pin from before format 15 says only when it was made. What it has is as it was, and what comes
// with a date from before that is new.
@(test)
testAPinOfAnOlderFormatKnowsWhenItWasMade :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_older_format")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_add(&test, test.now - 7 * DAY)
	HeardTest_answer(&test)
	pin := HeardTest_pin(&test)
	pin.firstSeen = test.now - 20 * DAY
	pin.heardAt = 0
	store := &State_e2eeServer(&test.state, SERVER_A).store
	saved, reason := KeyStore_save(store)
	assert(saved, reason)
	data, readErr := os.read_entire_file_from_path(store.path, context.temp_allocator)
	assert(readErr == nil, "expected the key store")
	older, wasThere := strings.replace(
		string(data),
		`"format": 16`,
		`"format": 14`,
		1,
		context.temp_allocator,
	)
	assert(wasThere && !strings.contains(older, "heard_"), "expected a file without the new keys")
	assert(os.write_entire_file(store.path, transmute([]u8)older) == nil, "expected it written")

	HeardTest_restart(&test)
	known := [?]string{"message 11", "message 12", "* Bob added a device.", "message 13"}
	expectTranscript(t, &test, "what the pin has", ..known[:])
	HeardTest_add(&test, test.now - 25 * DAY)
	HeardTest_answer(&test)
	said := fmt.tprintf("* Bob added a device, dated %s.", dayOf(test.now - 25 * DAY))
	expectTranscript(
		t,
		&test,
		"what comes",
		"message 11",
		"message 12",
		"* Bob added a device.",
		"message 13",
		said,
	)
	HeardTest_restart(&test)
	again := HeardTest_pin(&test)
	testing.expect_value(t, len(again.heardLate), 1)
	testing.expect(t, test.now <= again.heardAt, "expected the time of the last answer")
}

// The same contact on another server. What one of them tells counts for both, with the time at
// which the first of them told it. A pin that is made only then has nothing new.
@(test)
testADatedDeviceIsHeardOfOnceForEveryServer :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_servers")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	testApplyConnectedAs(&test.state, SERVER_B, SELF, false)
	HeardTest_answer(&test)
	HeardTest_answer(&test, SERVER_B)
	HeardTest_away(&test, 14, SERVER_B)

	late := HeardTest_add(&test, test.now - 200 * DAY)
	HeardTest_answer(&test)
	a, b := HeardTest_pin(&test), HeardTest_pin(&test, SERVER_B)
	heardAt := KeyPin_heardLateAt(a^, late.key)
	testing.expect(t, heardAt >= test.now, "expected it heard of now")
	testing.expect_value(t, KeyPin_heardLateAt(b^, late.key), heardAt)

	// The other server comes back with what it has: known by now.
	HeardTest_answer(&test, SERVER_B)
	b = HeardTest_pin(&test, SERVER_B)
	testing.expect_value(t, len(b.heardLate), 1)

	testRemovePin(&State_e2eeServer(&test.state, SERVER_B).store, BOB_ON_B)
	HeardTest_answer(&test, SERVER_B)
	b = HeardTest_pin(&test, SERVER_B)
	testing.expect(t, b != nil && len(b.heardLate) == 0, "expected a first look")
}

// Who met Bob anew, because the pin was taken back or his key changed and the user accepted it,
// gets no lines for what he has: the pin begins again.
@(test)
testANewPinBringsNoLines :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_new_pin")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_add(&test, test.now - 200 * DAY)
	testRemovePin(&State_e2eeServer(&test.state, SERVER_A).store, BOB)
	HeardTest_answer(&test)
	nothing := [?]string{"message 11", "message 12", "message 13"}
	expectTranscript(t, &test, "after the pin was gone", ..nothing[:])

	test.account = testDeviceAccount(BOB)
	HeardTest_add(&test, test.now - 200 * DAY)
	HeardTest_answer(&test)
	assert(State_e2eeTrustNewKey(&test.state, SERVER_A, BOB), "expected the new key accepted")
	expectTranscript(t, &test, "another key", ..nothing[:])
	HeardTest_add(&test, test.now - 100 * DAY)
	HeardTest_answer(&test)
	said := fmt.tprintf("* Bob added a device, dated %s.", dayOf(test.now - 100 * DAY))
	expectTranscript(t, &test, "after that", "message 11", "message 12", "message 13", said)
}

// What is said of a device that took the place of Bob's first one, with ", dated <day>" or "".
@(private = "file")
replacedLine :: proc(dated := "") -> string {
	return fmt.tprintf(
		"* A device with a new key took the place of Bob's first one%s. That happens when " +
		"somebody sets a passphrase for their account.",
		dated,
	)
}

// A device goes on in the place of Bob's first one from that time on, as his account's list says.
@(private = "file")
HeardTest_replace :: proc(test: ^HeardTest, at: i64) -> TestDevice {
	successor := HeardTest_add(test, at)
	TestDeviceAccount_remove(&test.account, test.account.first, u64(at))
	// The servers have its keys from then on, and none of the account key's.
	list := TestDeviceAccount_list(test.account, u64(test.now))
	for serverID in ([2]int{SERVER_A, SERVER_B}) {
		server, _ := State_serverConfig(&test.state, serverID)
		serverKey, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)
		bundle := testBundleOf(test.account, successor, serverKey, 3_000, list)
		bundle.userId = serverID == SERVER_A ? BOB : BOB_ON_B
		test.bundles[serverID] = bundle
	}
	return successor
}

// A device with a new key took the first one's place (#453). Who was away sees that at its date,
// once, and a list that dates it back later does not move the line.
@(test)
testADeviceInTheFirstOnesPlaceHasItsLineOnce :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc453_line")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	HeardTest_away(&test, 14)
	at := test.now - 7 * DAY
	successor := HeardTest_replace(&test, at)
	HeardTest_answer(&test)
	expected := [?]string{"message 11", "message 12", replacedLine(), "message 13"}
	expectTranscript(t, &test, "while away", ..expected[:])
	assert(State_openVerifyDialog(&test.state, SERVER_A, BOB), "expected the dialog")
	testing.expect_value(
		t,
		buildVerifyDialogView(&test.state).devicesText,
		fmt.tprintf("1 device: since 1970-01-01 (with a new key since %s)", dayOf(at)),
	)
	HeardTest_restart(&test)
	HeardTest_answer(&test)
	expectTranscript(t, &test, "after a restart", ..expected[:])

	dated := test.now - 200 * DAY
	HeardTest_date(&test, successor, dated)
	HeardTest_answer(&test)
	expected[2] = replacedLine(fmt.tprintf(", dated %s", dayOf(dated)))
	expectTranscript(t, &test, "dated back", ..expected[:])

	// It is a computer like any other when it goes.
	HeardTest_add(&test, test.now - 2 * DAY)
	TestDeviceAccount_remove(&test.account, successor, u64(test.now - DAY))
	HeardTest_away(&test, 5)
	HeardTest_answer(&test)
	expectTranscript(
		t,
		&test,
		"the removal",
		"message 11",
		"message 12",
		expected[2],
		"message 13",
		"* Bob added a device.",
		"* Bob removed a device.",
	)
}

// The profile of a client before key store format 16 knew already that a device had taken the
// first one's place, and did not say so. The update brings no line for it, or there would be one
// for every contact with a passphrase, somewhere in what the user has read. The dialog says it.
// What comes after the update is said.
@(test)
testAnUpdateBringsNoLineAboutWhatWasKnown :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc453_update")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	at := test.now - DAY
	HeardTest_replace(&test, at)
	HeardTest_answer(&test)
	State_e2eeSaveDueStores(&test.state)
	path := State_e2eeServer(&test.state, SERVER_A).store.path
	data, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(readErr == nil, "expected the key store")
	older := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines(string(data), context.temp_allocator) {
		if !strings.contains(line, `"account_key_replaced_at"`) {
			append(&older, line)
		}
	}
	text := strings.join(older[:], "\n", context.temp_allocator)
	text, _ = strings.replace(text, `"format": 16`, `"format": 15`, 1, context.temp_allocator)
	assert(len(text) < len(data) && strings.contains(text, `"format": 15`), "both changed")
	assert(os.write_entire_file(path, transmute([]u8)text) == nil, "expected it written")

	nothing := [?]string{"message 11", "message 12", "message 13"}
	for what in ([]string{"the update", "after another restart"}) {
		HeardTest_restart(&test)
		store := State_e2eeServer(&test.state, SERVER_A).store
		testing.expectf(t, store.writable, "%s: got %q", what, store.loadError)
		HeardTest_answer(&test)
		expectTranscript(t, &test, what, ..nothing[:])
		assert(State_openVerifyDialog(&test.state, SERVER_A, BOB), "expected the dialog")
		testing.expect_value(
			t,
			buildVerifyDialogView(&test.state).devicesText,
			fmt.tprintf("1 device: since 1970-01-01 (with a new key since %s)", dayOf(at)),
		)
	}

	// Another server's pin that hears it from this one says nothing either.
	other := KeyPin_init(BOB_ON_B, TestDeviceAccount_key(test.account))
	defer KeyPin_deinit(&other)
	assert(KeyPin_learnFrom(&other, HeardTest_pin(&test)^), "expected the list learned")
	testing.expect_value(t, other.replacedAt, 0)

	HeardTest_add(&test, test.now)
	HeardTest_answer(&test)
	added := "* Bob added a device."
	expectTranscript(t, &test, "what comes", "message 11", "message 12", "message 13", added)
}

// Another server of the user's tells it first, or a key backup has it: the place is where the first
// of them heard of it.
@(test)
testThePlaceOfTheLineIsTheSameOnEveryServer :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc453_servers")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	testApplyConnectedAs(&test.state, SERVER_B, SELF, false)
	HeardTest_answer(&test)
	HeardTest_answer(&test, SERVER_B)
	HeardTest_away(&test, 14)
	dated := test.now - 200 * DAY
	HeardTest_replace(&test, dated)
	HeardTest_answer(&test, SERVER_B)
	a, b := HeardTest_pin(&test), HeardTest_pin(&test, SERVER_B)
	testing.expect(t, b.replacedAt >= test.now, "expected it heard of now")
	testing.expect_value(t, a.replacedAt, b.replacedAt)
	said := replacedLine(fmt.tprintf(", dated %s", dayOf(dated)))
	expectTranscript(t, &test, "told", "message 11", "message 12", "message 13", said)

	b.replacedAt = test.now - 3 * DAY
	backup, knew := KeyPin_clone(b^), KeyPin_clone(a^)
	defer KeyPin_deinit(&backup)
	defer KeyPin_deinit(&knew)
	here := KeyPin_init(BOB, a.known.accountKey)
	defer KeyPin_deinit(&here)
	here.heardAt = test.now - DAY
	KeyPin_catchUp(&here, backup)
	testing.expect_value(t, here.replacedAt, test.now - 3 * DAY)
	KeyPin_catchUp(&knew, backup)
	testing.expect_value(t, knew.replacedAt, a.replacedAt)
}

// As testAnotherServerCannotDateADeviceIntoASession: the date fits on the server that tells it, and
// not on the one of the conversation, which was there on that day. A key backup is no different.
@(test)
testAnotherServerCannotDateANewKeyIntoASession :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc453_other_server")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	testApplyConnectedAs(&test.state, SERVER_B, SELF, false)
	HeardTest_answer(&test)
	HeardTest_answer(&test, SERVER_B)
	HeardTest_pin(&test).heardAt = test.now - 5 * DAY
	HeardTest_packet(&test, test.now - 1)
	HeardTest_away(&test, 14, SERVER_B)
	dated := test.now - 4 * DAY
	HeardTest_replace(&test, dated)
	HeardTest_answer(&test, SERVER_B)
	a, b := HeardTest_pin(&test), HeardTest_pin(&test, SERVER_B)
	testing.expect_value(t, b.replacedAt, dated)
	testing.expect(t, a.replacedAt >= test.now - 1, "expected it heard of now")
	said := replacedLine(fmt.tprintf(", dated %s", dayOf(dated)))
	expectTranscript(t, &test, "told", "message 11", "message 12", "message 13", said)
	assert(State_openVerifyDialog(&test.state, SERVER_A, BOB), "expected the dialog")
	testing.expect_value(
		t,
		buildVerifyDialogView(&test.state).devicesText,
		fmt.tprintf(
			"1 device: since 1970-01-01 (with a new key since %s, known here since %s)",
			dayOf(dated),
			dayOf(a.replacedAt),
		),
	)

	// Restored over a pin that was last told everything after that day, and over one before it.
	backup := KeyPin_clone(b^)
	defer KeyPin_deinit(&backup)
	for days in ([]i64{2, 9}) {
		here := KeyPin_init(BOB, backup.known.accountKey)
		defer KeyPin_deinit(&here)
		here.heardAt = test.now - days * DAY
		KeyPin_catchUp(&here, backup)
		if days == 2 {
			testing.expect(t, here.replacedAt >= test.now, "expected it heard of now")
		} else {
			testing.expect_value(t, here.replacedAt, dated)
		}
	}
}

// Bob's account got its passphrase long ago by its date, and this client hears of it now, although
// it knew Bob after that day. The line stands where it is heard of, like that of an added one.
@(test)
testAPassphraseThatIsHeardOfLateHasItsLineNow :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_passphrase")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	at := test.now - 200 * DAY
	HeardTest_replace(&test, at)
	HeardTest_answer(&test)
	said := replacedLine(fmt.tprintf(", dated %s", dayOf(at)))
	expected := [?]string{"message 11", "message 12", "message 13", said}
	expectTranscript(t, &test, "a passphrase", ..expected[:])
	testing.expect_value(t, len(HeardTest_pin(&test).heardLate), 0)
	heardAt := HeardTest_pin(&test).replacedAt
	assert(State_openVerifyDialog(&test.state, SERVER_A, BOB), "expected the dialog")
	testing.expect_value(
		t,
		buildVerifyDialogView(&test.state).devicesText,
		fmt.tprintf(
			"1 device: since 1970-01-01 (with a new key since %s, known here since %s)",
			dayOf(at),
			dayOf(heardAt),
		),
	)
	HeardTest_restart(&test)
	HeardTest_answer(&test)
	expectTranscript(t, &test, "after a restart", ..expected[:])
	testing.expect_value(t, HeardTest_pin(&test).replacedAt, heardAt)
}

// The time of the last whole answer is written at most once an hour, and not at all for an answer
// that leaves something out.
@(test)
testTheLastWholeAnswerIsWrittenOnceAnHour :: proc(t: ^testing.T) {
	test: HeardTest
	HeardTest_init(&test, "hc442_writes")
	defer HeardTest_deinit(&test)
	defer free_all(context.temp_allocator)
	HeardTest_answer(&test)
	State_e2eeSaveDueStores(&test.state)
	e2ee := State_e2eeServer(&test.state, SERVER_A)
	testing.expect(t, HeardTest_heardOnDisk(&test) >= test.now, "expected the first answer's time")

	for minutes in ([]i64{59, 61}) {
		State_e2eeConnectionReset(&test.state, SERVER_A)
		pin := HeardTest_pin(&test)
		earlier := e2eeNowUnix() - minutes * 60
		pin.heardAt = earlier
		saved, reason := KeyStore_save(&e2ee.store)
		assert(saved, reason)
		HeardTest_sameDigest(&test)
		testing.expect_value(t, e2ee.saveDue, minutes > 60)
		testing.expect(t, pin.isCurrent, "expected the server to have said everything")
		State_e2eeSaveDueStores(&test.state)
		written := HeardTest_heardOnDisk(&test)
		testing.expectf(
			t,
			minutes > 60 ? written >= test.now : written == earlier,
			"%d minutes: got %d after %d",
			minutes,
			written,
			earlier,
		)
	}

	// An answer with nothing new but the time.
	State_e2eeConnectionReset(&test.state, SERVER_A)
	HeardTest_pin(&test).heardAt = test.now - DAY
	HeardTest_answer(&test)
	testing.expect(t, e2ee.saveDue, "expected the answer's time to be written")
	State_e2eeSaveDueStores(&test.state)
	testing.expect(t, HeardTest_heardOnDisk(&test) >= test.now, "expected the answer's time")
	// The same later in the session writes nothing: its time moves up by itself.
	HeardTest_pin(&test).heardAt = test.now - DAY
	HeardTest_answer(&test)
	testing.expect(t, !e2ee.saveDue, "expected nothing written for an answer in the session")

	// A clock that was ahead is not kept.
	pin := HeardTest_pin(&test)
	pin.heardAt = test.now + 300 * DAY
	HeardTest_sameDigest(&test)
	testing.expect(t, pin.heardAt <= e2eeNowUnix(), "expected the time of now")

	// Somebody else's list among the answer's: nothing of it says that this was all.
	HeardTest_away(&test, 14)
	HeardTest_answer(&test, lists = {TestDeviceAccount_list(testDeviceAccount(BOB), 5_000)})
	pin = HeardTest_pin(&test)
	testing.expect_value(t, pin.heardAt, test.now - 14 * DAY)
	testing.expect(t, !pin.isCurrent, "expected no whole answer")
}

// A restore over this computer's own profile keeps what either side had heard of, and a pin that
// only the backup has comes as it was. The times of what was heard of late do not change.
@(test)
testARestoreKeepsWhatWasHeardOfLate :: proc(t: ^testing.T) {
	_ = t
	root := configTestCreateTempDir("hc442_restore")
	defer configTestRemovePathIfExists(root)
	defer free_all(context.temp_allocator)
	serverKey := keyBackupTestServerKey("home server")
	bob, carol := testDeviceAccount(2), testDeviceAccount(3)
	now := e2eeNowUnix()
	LateOf :: proc(pin: ^KeyPin, device: TestDevice) -> i64 {
		return KeyPin_heardLateAt(pin^, device.key)
	}
	learn :: proc(pin: ^KeyPin, serverKey: common.IdentityPublicKeyBytes, list: []u8) {
		KeyPin_takeKeys(pin, serverKey, nil, {list}, false)
	}

	backedUp, here := keyBackupTestStore(), keyBackupTestStore()
	defer KeyStore_deinit(&backedUp)
	defer KeyStore_deinit(&here)
	ofBob := testBundleOf(bob, bob.first, serverKey, 1_600)
	ofCarol := testBundleOf(carol, carol.first, serverKey, 1_600)
	keyBackupTestPin(&backedUp, carol, {ofCarol})
	keyBackupTestPin(&backedUp, bob, {ofBob})
	keyBackupTestPin(&here, bob, {ofBob})

	// Each side heard late of one, and both of the third.
	both := TestDeviceAccount_add(&bob, u64(now - 300 * DAY))
	shared := TestDeviceAccount_list(bob, 1_000)
	onlyThere, onlyHere := bob, bob
	onlyThere.devices = slice.clone_to_dynamic(bob.devices[:], context.temp_allocator)
	there := TestDeviceAccount_add(&onlyThere, u64(now - 200 * DAY))
	mine := TestDeviceAccount_add(&onlyHere, u64(now - 100 * DAY))
	pin, _ := KeyStore_pin(&backedUp, 2)
	learn(pin, serverKey, shared)
	learn(pin, serverKey, TestDeviceAccount_list(onlyThere, 2_000))
	for &late in pin.heardLate {
		late.heardAt = late.deviceKey == both.key ? now - 50 * DAY : now - 40 * DAY
	}
	pin.heardAt = now - 5 * DAY
	pin, _ = KeyStore_pin(&here, 2)
	learn(pin, serverKey, shared)
	learn(pin, serverKey, TestDeviceAccount_list(onlyHere, 3_000))
	for &late in pin.heardLate {
		late.heardAt = late.deviceKey == both.key ? now - 20 * DAY : now - 10 * DAY
	}
	pin.heardAt = now - 30 * DAY
	tablet := TestDeviceAccount_add(&carol, u64(now - 90 * DAY))
	pin, _ = KeyStore_pin(&backedUp, 3)
	learn(pin, serverKey, TestDeviceAccount_list(carol, 4_000))
	pin.heardLate[0].heardAt = now - 60 * DAY

	restored, config := keyBackupTestRestoreOver(root, "restore", &backedUp, &here)
	defer KeyStore_deinit(&restored)
	defer Config_deinit(&config)
	pin, _ = KeyStore_pin(&restored, 2)
	assert(
		len(pin.heardLate) == 3 &&
		LateOf(pin, both) == now - 20 * DAY &&
		LateOf(pin, mine) == now - 10 * DAY &&
		LateOf(pin, there) == now - 40 * DAY &&
		pin.heardAt == now - 5 * DAY,
		fmt.tprintf("expected this computer's times and the backup's one, got %v", pin),
	)
	pin, _ = KeyStore_pin(&restored, 3)
	assert(
		len(pin.heardLate) == 1 && LateOf(pin, tablet) == now - 60 * DAY,
		fmt.tprintf("expected carol's as in the backup, got %v", pin),
	)
}
