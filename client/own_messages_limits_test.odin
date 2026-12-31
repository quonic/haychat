package client

import "../common"
import "core:fmt"
import "core:testing"

// What this account's computers tell each other when there is more of it than a server takes at
// once, or when something refuses it (own_messages_send.odin).

@(private = "file")
ids := ownTestServerIDs

// Contacts that only the computer knows, half of them with three devices.
@(private = "file")
meetMany :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer, count: int) {
	for index in 0 ..< count {
		contact := ownTestContact(1_000 + index)
		if index % 2 == 0 {
			TestDeviceAccount_add(&contact, 2_000)
			TestDeviceAccount_add(&contact, 2_001)
		}
		list := TestDeviceAccount_list(contact, 2_001)
		OwnTestComputer_meet(net, computer, .A, contact, list)
	}
}

@(private = "file")
pinCount :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) -> int {
	return len(State_e2eeOfServerKey(&computer.state, net.serverKeys[.A]).store.pins)
}

// Hands an urgent item to the account's others, and returns after how long the server has it.
@(private = "file")
urgentTakesMS :: proc(net: ^OwnTestNet, from: ^OwnTestComputer) -> i64 {
	assert(State_askForEverything(&from.state), "expected it queued")
	number, start := from.state.ownMessages.number, net.nowMS
	for net.nowMS - start < 60_000 {
		OwnTestNet_run(net, net.stepMS)
		isStored := true
		for route in from.state.ownMessages.routes {
			isStored &&= route.told[.Urgent] >= number
		}
		if isStored {
			break
		}
	}
	return net.nowMS - start
}

// A restored computer waits for the others for a minute at most (plan 10.4). A thousand contacts
// are more messages than a server takes at once from one computer. They have to be there within
// that minute, and what is urgent does not wait for them.
@(test)
testAThousandContactsWithinTheMinute :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	net.stepMS = 20
	desktop := OwnTestNet_add(&net, "desktop")
	CONTACTS :: 1_000
	meetMany(&net, desktop, CONTACTS)
	OwnTestNet_run(&net, 5_000)
	restored := OwnTestNet_add(&net, "restored", online = false)
	restored.state.config.servers[0].own_devices_awaited = true
	OwnTestComputer_connect(&net, restored, .A)
	start, sent := net.nowMS, net.sent
	waits := i64(max(i64))
	for State_ownDevicesAwaited(&restored.state, ids[.A]) {
		OwnTestNet_run(&net, net.stepMS)
		if waits == max(i64) && net.sent - sent > common.OWN_DEVICE_MESSAGES_BURST {
			waits = urgentTakesMS(&net, desktop)
		}
	}
	tookMS := net.nowMS - start
	testing.expect_value(t, pinCount(&net, restored) - pinCount(&net, desktop), 0)
	testing.expectf(
		t,
		tookMS < OWN_DEVICES_AWAITED_MS / 2 && net.sent - sent > common.OWN_DEVICE_MESSAGES_BURST,
		"expected more than a burst within the minute, got %d messages in %d ms",
		net.sent - sent,
		tookMS,
	)
	testing.expect_value(t, net.tooFast, 0)
	testing.expect(t, waits <= 60, fmt.tprintf("the urgent message waited for %d ms", waits))
}

// A server that takes less than this client thinks is left alone for longer and longer, and one
// that cannot store news is still asked to store what is urgent.
@(test)
testRefusedNewsDoNotHoldUpUrgentItems :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)

	net.refusal = .TooFast
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(300))
	sent := net.sent
	OwnTestNet_run(&net, 5 * 60_000)
	testing.expectf(
		t,
		net.sent - sent <= 14,
		"expected pauses that grow, got %d messages in five minutes",
		net.sent - sent,
	)
	net.refusal = .Stored
	OwnTestNet_run(&net, 60_000)
	assert(OwnTestComputer_pin(&net, laptop, .A, 300) != nil, "expected it told in the end")

	net.refusal = .Failed
	sent = net.sent
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(301))
	for net.sent == sent {
		OwnTestNet_run(&net, net.stepMS)
	}
	net.refusal = .Stored
	testing.expect(t, urgentTakesMS(&net, desktop) <= 1_000, "expected no wait after a failure")
	OwnTestNet_run(&net, 60_000)

	// Little is left of what the server takes at once: that is for what is urgent.
	session := State_ownMessageSession(&desktop.state, ids[.A])
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(303))
	State_retellContacts(&desktop.state)
	session.pace = {common.OWN_DEVICE_MESSAGES_BURST - 2, net.nowMS}
	sent = net.sent
	testing.expect(t, urgentTakesMS(&net, desktop) <= 1_000, "expected room for one more")
	OwnTestNet_run(&net, 2 * net.stepMS)
	testing.expect_value(t, net.sent - sent, 1)
	OwnTestNet_run(&net, 60_000)
	assert(OwnTestComputer_pin(&net, laptop, .A, 303) != nil, "expected the news later")

	// The room that a server keeps for urgent messages is there when there is none for news.
	append(&net.full, laptop.device.key)
	net.fullOfNews = true
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(302))
	OwnTestNet_run(&net, 10_000)
	assert(OwnTestComputer_pin(&net, laptop, .A, 302) == nil, "expected no room for news")
	testing.expect(t, urgentTakesMS(&net, desktop) <= 1_000, "expected room for what is urgent")
}
