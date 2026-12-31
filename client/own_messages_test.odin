package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// What an account's computers tell each other, and when (own_messages.odin, own_messages_facts.-
// odin, own_messages_send.odin). What a computer makes of it is in own_messages_receive_test.odin.

@(private = "file")
expectPinned :: proc(
	what: string,
	net: ^OwnTestNet,
	computer: ^OwnTestComputer,
	server: OwnTestServerID,
	contact: TestDeviceAccount,
	lists := 0,
	loc := #caller_location,
) {
	pin := OwnTestComputer_pin(net, computer, server, contact.userID)
	assert(
		pin != nil &&
		pin.known.accountKey == TestDeviceAccount_key(contact) &&
		len(pin.known.lists) == lists,
		fmt.tprintf("%s: expected %d pinned on %s, got %v", what, contact.userID, computer.name, pin),
		loc,
	)
}

@(private = "file")
markVerified :: proc(computer: ^OwnTestComputer, server: OwnTestServerID, userID: int) {
	marked := State_e2eeMarkVerified(&computer.state, ownTestServerIDs[server], userID)
	assert(marked, "expected the contact marked as verified")
}

// A computer that is added gets all that the first one knows, in as many messages as it takes.
// After that nothing is sent until something changes, and then only that. The new computer does
// not say the same back.
@(test)
testANewComputerGetsEverythingAndThenOnlyWhatChanges :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	contacts: [150]TestDeviceAccount
	lists: [150][]u8
	for &contact, index in contacts {
		contact = ownTestContact(100 + index)
		lists[index] = TestDeviceAccount_list(contact, 1_000)
		OwnTestComputer_meet(&net, desktop, .A, contact, lists[index])
	}
	markVerified(desktop, .A, 100)
	OwnTestNet_run(&net, 60_000)
	assert(
		net.sent == 0 && !desktop.state.ownMessages.isLoaded,
		"expected nothing at all of an account with one computer",
	)

	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 120_000)
	for contact in contacts {
		expectPinned("the first time", &net, laptop, .A, contact, 1)
	}
	assert(
		KeyPin_isVerified(OwnTestComputer_pin(&net, laptop, .A, 100)^) &&
		!KeyPin_isVerified(OwnTestComputer_pin(&net, laptop, .A, 101)^),
		"expected the one mark and no other",
	)
	assert(
		net.sentBy["desktop"] > 2 && net.sentBy["desktop"] < 12,
		fmt.tprintf("expected everything in a few messages, got %v", net.sentBy),
	)
	assert(
		len(net.mail) == 0,
		fmt.tprintf("expected everything confirmed, %d are left", len(net.mail)),
	)

	before := net.sentBy["desktop"]
	fromLaptop := net.sentBy["laptop"]
	OwnTestNet_run(&net, 600_000)
	assert(
		net.sentBy["desktop"] == before && net.sentBy["laptop"] == fromLaptop,
		fmt.tprintf("expected nothing more to be said, got %v", net.sentBy),
	)
	markVerified(desktop, .A, 120)
	OwnTestNet_run(&net, 600_000)
	assert(
		net.sentBy["desktop"] == before + 1 && net.sentBy["laptop"] == fromLaptop,
		fmt.tprintf("expected one message for one change, got %v", net.sentBy),
	)
	assert(
		KeyPin_isVerified(OwnTestComputer_pin(&net, laptop, .A, 120)^),
		"expected the change on the laptop",
	)
}

// The laptop is away for a while, and the desktop is closed and started again meanwhile. The
// server has everything for it when it comes back.
@(test)
testAComputerThatWasAwayHearsOfItLater :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	OwnTestComputer_disconnect(&net, laptop, .A)

	first, second := ownTestContact(200), ownTestContact(201)
	OwnTestComputer_meet(&net, desktop, .A, first)
	OwnTestNet_run(&net, 60_000)
	assert(OwnTestNet_waiting(&net, laptop) == 1, "expected the contact stored for the laptop")
	sent := net.sent
	OwnTestComputer_restart(&net, desktop)
	OwnTestNet_run(&net, 60_000)
	assert(
		net.sent == sent,
		fmt.tprintf("expected nothing told twice after a restart, got %v", net.sentBy),
	)

	// Not sent before the desktop is closed: it goes out after the next start.
	OwnTestComputer_disconnect(&net, desktop, .A)
	OwnTestComputer_connect(&net, desktop, .A)
	OwnTestComputer_meet(&net, desktop, .A, second)
	OwnTestComputer_restart(&net, desktop)
	OwnTestNet_run(&net, 60_000)
	assert(
		OwnTestNet_waiting(&net, laptop) == 2,
		fmt.tprintf("expected both contacts stored, got %d", OwnTestNet_waiting(&net, laptop)),
	)
	OwnTestComputer_restart(&net, laptop)
	OwnTestComputer_connect(&net, laptop, .A)
	OwnTestNet_run(&net, 10_000)
	expectPinned("afterwards", &net, laptop, .A, first)
	expectPinned("afterwards", &net, laptop, .A, second)
	assert(len(net.mail) == 0, "expected both confirmed")
}

// Something changes twice while there is no connection: the others hear of the last state, once.
@(test)
testAChangeIsToldOnce :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)
	sent := net.sent
	net.isSilent = true
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	OwnTestNet_run(&net, 10_000)
	assert(net.sent == sent + 1, "expected one message on its way")
	markVerified(desktop, .A, OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob, TestDeviceAccount_list(bob, 1_000))
	OwnTestNet_run(&net, 15_000)
	assert(net.sent == sent + 1, "expected the answer waited for")
	net.isSilent = false
	OwnTestNet_run(&net, 30_000)
	assert(
		net.sent == sent + 2,
		fmt.tprintf("expected one more after the lost one, got %d", net.sent - sent),
	)
	expectPinned("the last state", &net, laptop, .A, bob, 1)
	assert(KeyPin_isVerified(OwnTestComputer_pin(&net, laptop, .A, OWN_TEST_BOB)^), "marked")
}

// Everything goes through every server that two computers share, also what is about another server:
// one of them may hold it back. Hearing it twice changes nothing.
@(test)
testEverythingGoesThroughEveryServer :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	both := bit_set[OwnTestServerID]{.A, .B}
	desktop := OwnTestNet_add(&net, "desktop", both)
	laptop := OwnTestNet_add(&net, "laptop", both)
	OwnTestNet_run(&net, 60_000)
	OwnTestComputer_disconnect(&net, laptop, .A)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	OwnTestNet_run(&net, 10_000)
	expectPinned("through the other server", &net, laptop, .A, bob)
	assert(OwnTestNet_waiting(&net, laptop) == 1, "expected it on the first server too")
	sources := slice.clone(
		OwnTestComputer_pin(&net, laptop, .A, OWN_TEST_BOB).sources[:],
		context.temp_allocator,
	)
	sent := net.sent
	OwnTestComputer_connect(&net, laptop, .A)
	OwnTestNet_run(&net, 60_000)
	pin := OwnTestComputer_pin(&net, laptop, .A, OWN_TEST_BOB)
	assert(
		len(sources) == 1 && slice.equal(pin.sources[:], sources) && len(net.mail) == 0,
		fmt.tprintf("expected the same after the second time, got %v", pin.sources),
	)
	assert(net.sent == sent, "expected nothing said about it")
}

// A start with one of two servers is no reason to tell or to ask for anything again, and neither is
// the second server when it comes.
@(test)
testAStartWithoutOneServerTellsNothing :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	both := bit_set[OwnTestServerID]{.A, .B}
	desktop := OwnTestNet_add(&net, "desktop", both, withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", both, withFiles = true)
	bob, carol := ownTestContact(OWN_TEST_BOB), ownTestContact(202)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	OwnTestComputer_meet(&net, desktop, .B, carol)
	OwnTestNet_run(&net, 60_000)
	expectPinned("before", &net, laptop, .A, bob)
	expectPinned("before", &net, laptop, .B, carol)
	for missing in OwnTestServerID {
		sent := net.sent
		OwnTestComputer_disconnect(&net, desktop, missing)
		OwnTestComputer_restart(&net, desktop)
		OwnTestNet_run(&net, 60_000)
		assert(net.sent == sent, fmt.tprintf("without %v: got %v", missing, net.sentBy))
		OwnTestComputer_connect(&net, desktop, missing)
		OwnTestNet_run(&net, 60_000)
		assert(net.sent == sent, fmt.tprintf("with %v again: got %v", missing, net.sentBy))
	}
}

// The desktop and the phone do not share a server. The laptop is on both, and passes on what the
// one says to the other, with whose word it was. Two that share a server are not told again.
@(test)
testAComputerInTheMiddlePassesItOn :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", {.A, .B})
	laptop := OwnTestNet_add(&net, "laptop", {.A, .B})
	phone := OwnTestNet_add(&net, "phone", {.A, .B})
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	OwnTestNet_run(&net, 60_000)
	expectPinned("all share a server", &net, laptop, .A, bob)
	expectPinned("all share a server", &net, phone, .A, bob)
	fromLaptop := net.sentBy["laptop"]
	markVerified(desktop, .A, OWN_TEST_BOB)
	OwnTestNet_run(&net, 60_000)
	assert(
		net.sentBy["laptop"] == fromLaptop,
		fmt.tprintf("expected the laptop silent, got %v", net.sentBy),
	)

	// Now the phone's keys are gone from the server that the desktop is on.
	OwnTestComputer_disconnect(&net, desktop, .B)
	OwnTestComputer_disconnect(&net, phone, .A)
	desktop.servers, phone.servers = {.A}, {.B}
	OwnTestNet_tellKeys(&net, .A)
	OwnTestNet_tellKeys(&net, .B)
	eve := ownTestContact(11)
	OwnTestComputer_meet(&net, desktop, .A, eve)
	markVerified(desktop, .A, eve.userID)
	OwnTestNet_run(&net, 60_000)
	pin := OwnTestComputer_pin(&net, phone, .A, eve.userID)
	assert(pin != nil, "expected the phone told by the laptop")
	source := KeyPin_verifiedBy(pin^)
	assert(
		source != nil &&
		source.deviceKey == laptop.device.key &&
		source.viaCount == 1 &&
		source.via[0] == desktop.device.key,
		fmt.tprintf("expected the laptop's word, which it had from the desktop, got %v", source),
	)
}

// What a server can say to a message, and what comes of it.
@(test)
testRefusedOwnMessagesGoOutAgain :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	cases := [?]struct {
		refusal: common.OwnDeviceMessageResult,
		asks:    bool,
		pauseMS: i64,
	} {
		{.OutdatedKeys, true, OWN_MESSAGE_KEYS_PAUSE_MS},
		{.UnknownDeviceList, true, OWN_MESSAGE_KEYS_PAUSE_MS},
		{.TooFast, false, OWN_MESSAGE_RATE_PAUSE_MS},
		{.Failed, false, OWN_MESSAGE_FAILED_PAUSE_MS},
	}
	for test, index in cases {
		contact := ownTestContact(300 + index)
		clear(&desktop.fetches)
		net.refusal = test.refusal
		sent := net.sent
		OwnTestComputer_meet(&net, desktop, .A, contact)
		for net.sent == sent {
			OwnTestNet_run(&net, 250)
		}
		OwnTestNet_run(&net, test.pauseMS - 1_000)
		assert(net.sent == sent + 1, fmt.tprintf("%v: expected a pause", test.refusal))
		assert(
			slice.contains(desktop.fetches[:], OWN_TEST_ALICE) == test.asks,
			fmt.tprintf("%v: expected own keys asked for %v", test.refusal, test.asks),
		)
		net.refusal = .Stored
		OwnTestNet_run(&net, 5_000)
		assert(net.sent == sent + 2, fmt.tprintf("%v: expected another try", test.refusal))
		expectPinned(fmt.tprint(test.refusal), &net, laptop, .A, contact)
		expectPinned(fmt.tprint(test.refusal), &net, phone, .A, contact)
	}

	// There is no room for the phone: the laptop gets it all the same, the phone when it has read.
	contact := ownTestContact(350)
	append(&net.full, phone.device.key)
	OwnTestComputer_meet(&net, desktop, .A, contact)
	OwnTestNet_run(&net, 60_000)
	expectPinned("the phone's room is full", &net, laptop, .A, contact)
	assert(OwnTestComputer_pin(&net, phone, .A, 350) == nil, "expected the phone to wait")
	sent := net.sent
	clear(&net.full)
	OwnTestNet_run(&net, 60_000)
	assert(net.sent == sent, "expected the phone's room left alone for a while")
	OwnTestComputer_disconnect(&net, phone, .A)
	OwnTestComputer_connect(&net, phone, .A)
	OwnTestNet_run(&net, 10_000)
	expectPinned("there is room again", &net, phone, .A, contact)
}

// The keys of a computer change while a message is on its way: it is sealed for the new ones.
@(test)
testOwnMessagesFollowTheKeys :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)
	net.hidesKeys = true
	testMoveEncryptionKey(&laptop.state)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	OwnTestNet_run(&net, 4_000)
	assert(
		OwnTestComputer_pin(&net, laptop, .A, OWN_TEST_BOB) == nil &&
		slice.contains(desktop.fetches[:], OWN_TEST_ALICE),
		"expected the old keys refused and the new ones asked for",
	)
	net.hidesKeys = false
	OwnTestNet_tellKeys(&net, .A)
	OwnTestNet_run(&net, 10_000)
	expectPinned("with the new keys", &net, laptop, .A, bob)
}

// The server has a key for one computer that fails its check. The other one hears what there is all
// the same, whichever of the two comes first when the desktop looks for whom it can tell. The one
// without a key hears it once its key is good: at once when it publishes one, which the server
// announces, and within a minute when the server says nothing.
@(test)
testAComputerWithoutAKeyHoldsNobodyUp :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	inOrder: [2]^OwnTestComputer
	buffer: [common.DEVICES_ACTIVE_MAX]^KeyPinBundle
	pin := State_ownPin(&desktop.state, ownTestServerIDs[.A])
	for bundle in KeyPin_sealingBundles(pin, &buffer) {
		if bundle.deviceKey != desktop.device.key {
			index := inOrder[0] == nil ? 0 : 1
			inOrder[index] = bundle.deviceKey == laptop.device.key ? laptop : phone
		}
	}
	for round in 0 ..< 4 {
		bad, good := inOrder[round % 2], inOrder[1 - round % 2]
		isAnnounced := round >= 2
		contact := ownTestContact(300 + round)
		// After a start the keys are not in memory.
		net.spoiled = bad.device.key
		OwnTestComputer_restart(&net, desktop)
		OwnTestComputer_meet(&net, desktop, .A, contact)
		clear(&desktop.fetches)
		OwnTestNet_run(&net, 10_000)
		expectPinned("with a good key", &net, good, .A, contact)
		OwnTestNet_run(&net, 5 * 60_000)
		assert(OwnTestComputer_pin(&net, bad, .A, contact.userID) == nil, "expected no key")
		asked := slice.count(desktop.fetches[:], OWN_TEST_ALICE)
		testing.expectf(t, asked <= 7, "expected few questions, got %d", asked)
		if isAnnounced {
			OwnTestNet_publish(&net, .A, bad)
			OwnTestNet_run(&net, 2_000)
		} else {
			net.spoiled = {}
			OwnTestNet_run(&net, OWN_MESSAGE_FAILED_PAUSE_MS + 2_000)
		}
		expectPinned("once its key is good", &net, bad, .A, contact)
	}
}

// The server did not answer any question for keys for a while, so the next one is most of a minute
// away. Then the phone publishes its new keys, and the server announces them. What is urgent goes
// to it now and does not wait for the rest.
@(test)
testAnAnnouncedKeyEndsTheLongWait :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	phone := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	net.hidesKeys = true
	testMoveEncryptionKey(&phone.state)
	item := common.OwnItem{.RemovedDeviceAnswers, {1}}
	assert(State_queueOwnItem(&desktop.state, item, nil), "expected it queued")
	retry := &State_e2eeServer(&desktop.state, ownTestServerIDs[.A]).keyRetry
	for limit := net.nowMS + 10 * 60_000; retry.dueMS - net.nowMS < 50_000; {
		OwnTestNet_run(&net, net.stepMS)
		assert(net.nowMS < limit, "expected the pauses to grow")
	}
	route := OwnMessages_route(
		&desktop.state.ownMessages,
		net.serverKeys[.A],
		phone.device.key,
	)
	testing.expect_value(t, route.told[.Urgent], 0)
	net.hidesKeys = false
	OwnTestNet_publish(&net, .A, phone)
	OwnTestNet_run(&net, 5_000)
	testing.expect(t, route.told[.Urgent] != 0, "expected the phone told at once")
}

// A removed computer gets nothing more, and what is said to one that was added after it is not
// what the removed one had.
@(test)
testARemovedComputerHearsNothingMore :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	TestDeviceAccount_remove(&net.account, laptop.device, 5_000)
	net.list = TestDeviceAccount_list(net.account, 5_000)
	OwnTestNet_tellKeys(&net, .A)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	OwnTestNet_run(&net, 60_000)
	expectPinned("the phone", &net, phone, .A, bob)
	assert(
		OwnTestComputer_pin(&net, laptop, .A, OWN_TEST_BOB) == nil &&
		OwnTestNet_waiting(&net, laptop) == 0,
		"expected nothing for the removed computer",
	)
	for route in desktop.state.ownMessages.routes {
		assert(route.deviceKey != laptop.device.key, "expected the removed computer forgotten")
	}
}

// What the laptop said is not passed on to the phone, which it reaches itself. If it is removed
// before the phone has read that, the desktop has to say it.
@(test)
testARemovalMakesTheOthersTellEverything :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	phone := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	OwnTestComputer_disconnect(&net, phone, .A)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, laptop, .A, bob)
	OwnTestNet_run(&net, 60_000)
	expectPinned("told by the laptop", &net, desktop, .A, bob)

	// The laptop is removed, and with it goes what it has said to the phone.
	TestDeviceAccount_remove(&net.account, laptop.device, 5_000)
	net.list = TestDeviceAccount_list(net.account, 5_000)
	#reverse for mail, index in net.mail {
		if mail.from == laptop.device.key {
			delete(mail.envelope)
			ordered_remove(&net.mail, index)
		}
	}
	OwnTestNet_tellKeys(&net, .A)
	// Nobody seals anything for the phone before it has a key from after the removal.
	OwnTestComputer_connect(&net, phone, .A)
	OwnTestNet_run(&net, 60_000)
	expectPinned("told by the desktop after the removal", &net, phone, .A, bob)
	sent := net.sentBy["desktop"]
	OwnTestNet_run(&net, 2 * 60 * 60_000)
	testing.expect_value(t, net.sentBy["desktop"], sent)
}

// Two computers each added a fifth one at the same time, and of the six the last does not count. It
// is on the list and was not removed. The server hands out what it asked while it counted again and
// again: nobody tells everything for that. Once it is removed, they do.
@(test)
testAComputerThatDoesNotCountMakesNobodyTellEverything :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_add(&net, "phone")
	OwnTestNet_add(&net, "tablet")
	net.listed += 1
	other := common.DeviceEntry {
		deviceKey = testDevice().key,
		addedAt   = net.listed,
	}
	fifth := OwnTestNet_add(&net, "fifth")
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(OWN_TEST_BOB))
	OwnTestNet_run(&net, 60_000)
	content: [common.OWN_SEND_EVERYTHING_SIZE]u8
	ASKED_AT :: 1_900_000_000_000
	asked := common.OwnItem{.SendEverything, common.encodeOwnSendEverything(ASKED_AT, content[:])}
	question := OwnTestNet_say(&net, fifth, .A, {asked})
	defer delete(question.envelope)
	question.envelope = slice.clone(question.envelope)

	tellList :: proc(net: ^OwnTestNet) {
		net.listed += 1
		net.list = TestDeviceAccount_list(net.account, net.listed)
		OwnTestNet_tellKeys(net, .A)
		OwnTestNet_run(net, 60_000)
	}
	expectListed :: proc(computer, fifth: ^OwnTestComputer, isListed: bool) {
		counts, listed := false, false
		buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
		for device in State_activeDevices(&computer.state, &buffer) {
			counts ||= device.deviceKey == fifth.device.key
		}
		for device in State_ownDeviceLists(&computer.state).devices {
			listed ||= device.deviceKey == fifth.device.key && device.removedAt == 0
		}
		assert(!counts && listed == isListed, "expected the fifth not to count")
	}
	sent := net.sentBy["laptop"]
	common.mergeDeviceEntries(&net.account.devices, {other})
	tellList(&net)
	expectListed(laptop, fifth, true)
	for _ in 0 ..< 3 {
		OwnTestNet_handOut(&net, laptop, .A, {question})
		OwnTestNet_run(&net, 60_000)
	}
	testing.expect_value(t, net.sentBy["laptop"], sent)
	known := OwnMessages_device(&laptop.state.ownMessages, fifth.device.key)
	testing.expect(t, known.askedAt != ASKED_AT, "expected its question not noted")

	TestDeviceAccount_remove(&net.account, fifth.device, 5_000)
	tellList(&net)
	expectListed(laptop, fifth, false)
	testing.expect(t, net.sentBy["laptop"] > sent, "expected everything told after the removal")
}

// A computer that lacks something asks for everything. It gets it at most once an hour, however
// often it asks.
@(test)
testEverythingIsToldAgainOnceAnHour :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)
	expectPinned("the first time", &net, laptop, .A, bob)

	// The server says that it dropped something after a month.
	forget :: proc(net: ^OwnTestNet, laptop: ^OwnTestComputer) {
		e2ee := State_e2eeOfServerKey(&laptop.state, net.serverKeys[.A])
		KeyPin_deinit(OwnTestComputer_pin(net, laptop, .A, OWN_TEST_BOB))
		#reverse for pin, index in e2ee.store.pins {
			if pin.userID == 0 {
				ordered_remove(&e2ee.store.pins, index)
			}
		}
		net.missed = true
		OwnTestComputer_disconnect(net, laptop, .A)
		OwnTestComputer_connect(net, laptop, .A)
	}
	forget(&net, laptop)
	OwnTestNet_run(&net, 60_000)
	assert(!net.missed, "expected it confirmed that something was missed")
	assert(
		OwnTestComputer_pin(&net, laptop, .A, OWN_TEST_BOB) == nil,
		"expected the desktop to wait: it told everything a minute ago",
	)
	device := OwnMessages_device(&desktop.state.ownMessages, laptop.device.key)
	assert(device.isDue, "expected the question noted")
	device.everythingAt -= OWN_EVERYTHING_INTERVAL_SECONDS
	OwnTestNet_run(&net, 10_000)
	expectPinned("after an hour", &net, laptop, .A, bob)
	assert(len(net.mail) == 0, "expected everything confirmed")
	askedAt := device.askedAt
	OwnMessages_everythingAsked(&desktop.state.ownMessages, laptop.device.key, askedAt)
	assert(!device.isDue, "expected the same question not to count twice")
}

// The file: what was told stays told, a damaged one or one of another device starts anew, and what
// was queued is in it before anything is sent.
@(test)
testTheOwnMessagesFile :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 120_000)
	path := configTestJoinPath({desktop.dir, OWN_MESSAGES_FILE_NAME})
	expectRestart :: proc(
		what: string,
		net: ^OwnTestNet,
		desktop: ^OwnTestComputer,
		tellsAgain: bool,
		loc := #caller_location,
	) {
		sent := net.sentBy["desktop"]
		OwnTestComputer_restart(net, desktop)
		OwnTestNet_run(net, 120_000)
		assert(
			(net.sentBy["desktop"] > sent) == tellsAgain,
			fmt.tprintf("%s: expected told again %v", what, tellsAgain),
			loc,
		)
	}
	expectRestart("a good file", &net, desktop, false)
	data, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(readErr == nil && len(data) > 100, "expected the file")
	assert(
		!strings.contains(string(data), net.privateKey),
		"expected no private key in the file",
	)
	for at in ([?]int{0, 4, 40, len(data) / 2, len(data) - 1}) {
		damaged := slice.clone(data, context.temp_allocator)
		damaged[at] ~= 1
		OwnTestComputer_disconnect(&net, desktop, .A)
		State_ownMessagesClose(&desktop.state)
		assert(os.write_entire_file(path, damaged) == nil, "expected the file written")
		OwnTestComputer_connect(&net, desktop, .A)
		expectRestart(fmt.tprintf("byte %d changed", at), &net, desktop, true)
	}
	for length in ([?]int{0, 1, 31, 32, 80, len(data) - 1}) {
		OwnTestComputer_disconnect(&net, desktop, .A)
		State_ownMessagesClose(&desktop.state)
		assert(os.write_entire_file(path, data[:length]) == nil, "expected the file written")
		OwnTestComputer_connect(&net, desktop, .A)
		expectRestart(fmt.tprintf("%d bytes long", length), &net, desktop, true)
	}

	// Queued for the laptop, which is away, and the program ends at once.
	OwnTestComputer_disconnect(&net, laptop, .A)
	OwnTestComputer_disconnect(&net, desktop, .A)
	item := common.OwnItem {
		kind    = .LockedAccountKey,
		content = transmute([]u8)string("not a real one"),
	}
	assert(
		State_queueOwnItem(&desktop.state, item, nil, {laptop.device.key}, once = true),
		"expected the item queued",
	)
	stored, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(
		strings.contains(string(stored), "not a real one"),
		"expected it on the disk at once",
	)
	OwnTestComputer_restart(&net, desktop)
	OwnTestComputer_connect(&net, desktop, .A)
	OwnTestNet_run(&net, 10_000)
	assert(OwnTestNet_waiting(&net, laptop) == 1, "expected it sent after the start")
	assert(net.mail[0].urgent, "expected it marked as urgent")
	OwnTestNet_run(&net, 10_000)
	stored, _ = os.read_entire_file_from_path(path, context.temp_allocator)
	assert(
		!strings.contains(string(stored), "not a real one"),
		"expected it forgotten once the server has it",
	)

	// Another device key: this is a copy, which has told nobody anything.
	copied := testDevice()
	desktop.state.config.device = {true, copied.privateKey, copied.key}
	own, ok := State_ownMessages(&desktop.state)
	assert(
		ok && len(own.routes) == 0 && own.deviceKey == copied.key,
		"expected nothing taken over from another device",
	)
	desktop.state.config.device = {true, desktop.device.privateKey, desktop.device.key}
}

// What State_queueOwnItem promises to the parts that use it.
@(test)
testQueuedItems :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	text :: proc(text: string) -> common.OwnItem {
		return {.RemovedDeviceAnswers, transmute([]u8)text}
	}
	state := &desktop.state
	subject := [2][]u8{{1}, {2}}
	assert(
		State_queueOwnItem(state, text("nobody is there"), subject[0], once = true) &&
		len(state.ownMessages.told) == 0,
		"expected an item for the others of this moment dropped when there are none",
	)
	assert(State_queueOwnItem(state, text("first"), subject[0]), "expected it queued")
	assert(State_queueOwnItem(state, text("other"), subject[1]), "expected it queued")
	assert(State_queueOwnItem(state, text("the second one"), subject[0]), "expected it queued")
	told := state.ownMessages.told
	assert(
		len(told) == 2 &&
		string(told[0].content) == "other" &&
		string(told[1].content) == "the second one" &&
		told[1].number > told[0].number,
		"expected the later one of a subject in place of the first",
	)
	number := state.ownMessages.number
	assert(
		State_queueOwnItem(state, text("the second one"), subject[0]) &&
		state.ownMessages.number == number,
		"expected the same again to be nothing new",
	)
	long := make([]u8, OWN_TOLD_MAX_BYTES + 1, context.temp_allocator)
	assert(
		!State_queueOwnItem(state, {.RemovedDeviceAnswers, long}, subject[0]),
		"expected one refused that fits into no message",
	)
	assert(
		State_queueOwnItem(state, {.RemovedDeviceAnswers, long[1:]}, subject[1]),
		"expected the longest one taken",
	)

	// A computer that is added later gets what was for everybody, and what is urgent first.
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(OWN_TEST_BOB))
	laptop := OwnTestNet_add(&net, "laptop", online = false)
	OwnTestNet_tellKeys(&net, .A)
	OwnTestNet_run(&net, 30_000)
	urgent := 0
	for mail in net.mail {
		urgent += int(mail.to == laptop.device.key && mail.urgent)
	}
	assert(
		urgent == 2 && len(net.mail) > 2 && net.mail[0].urgent && net.mail[1].urgent,
		fmt.tprintf("expected both sent, one after the other, before the news, got %d", urgent),
	)
	assert(len(state.ownMessages.told) >= 2, "expected them kept for the next computer")
}
