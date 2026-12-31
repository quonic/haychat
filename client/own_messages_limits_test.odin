package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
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

// Writing own-messages.dat fails while fails is set. tries counts how often it was begun, renamed
// and flushed how often it was replaced and how often with a flush before.
@(private = "file", thread_local)
disk: struct {
	fails:            bool,
	tries:            int,
	renamed, flushed: int,
}

@(private = "file")
useDisk :: proc() {
	disk = {}
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		if !strings.has_suffix(path, OWN_MESSAGES_FILE_NAME) {
			return false
		}
		disk.tries += int(step == .Create)
		disk.renamed += int(step == .Rename)
		disk.flushed += int(step == .Flush)
		return step == .Create && disk.fails
	}
}

// Nobody can make a queued item again. While one is in the file no write of it goes without a
// flush, also the periodic ones that come after the one that stored it.
@(test)
testAFileWithAQueuedItemIsFlushed :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	OwnTestNet_add(&net, "laptop", online = false)
	OwnTestNet_tellKeys(&net, .A)
	OwnTestNet_run(&net, 60_000)
	useDisk()
	defer fileWriteTestHook = nil
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(300))
	OwnTestNet_run(&net, 10_000)
	assert(disk.renamed > 0 && disk.flushed == 0, "expected no flush for what can be made again")

	disk.renamed = 0
	item := common.OwnItem{.RemovedDeviceAnswers, {1}}
	assert(State_queueOwnItem(&desktop.state, item, nil), "expected it queued")
	assert(disk.renamed == 1 && disk.flushed == 1, "expected it on the disk at once")
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(301))
	OwnTestNet_run(&net, 10_000)
	testing.expect(t, disk.renamed > 1, "expected the file written again")
	testing.expect_value(t, disk.flushed, disk.renamed)
}

// What could not be written is not sent, and does not take the place of what was. The caller may
// try again.
@(test)
testWhatIsNotOnTheDiskIsNotSent :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	OwnTestComputer_disconnect(&net, laptop, .A)
	useDisk()
	defer fileWriteTestHook = nil
	state := &desktop.state
	text :: proc(text: string) -> common.OwnItem {
		return {.RemovedDeviceAnswers, transmute([]u8)text}
	}
	queued :: proc(state: ^State) -> (text: string, number: u64) {
		for told in state.ownMessages.told {
			if told.isQueued {
				assert(len(text) == 0, "expected one queued item")
				text, number = string(told.content), told.number
			}
		}
		return
	}
	disk.fails = true
	sent := net.sent
	assert(!State_queueOwnItem(state, text("first"), nil), "expected it refused")
	OwnTestNet_run(&net, 60_000)
	left, _ := queued(state)
	testing.expect_value(t, left, "")
	testing.expect_value(t, net.sent - sent, 0)

	disk.fails = false
	assert(State_queueOwnItem(state, text("first"), nil), "expected it queued")
	_, number := queued(state)
	disk.fails = true
	assert(!State_queueOwnItem(state, text("second"), nil), "expected it refused")
	stays, sameNumber := queued(state)
	testing.expect_value(t, stays, "first")
	testing.expect_value(t, sameNumber, number)
	OwnTestNet_run(&net, 10_000)
	testing.expect_value(t, net.sent - sent, 1)
	disk.fails = false
	assert(State_queueOwnItem(state, text("second"), nil), "expected it queued")
	OwnTestNet_run(&net, 10_000)
	testing.expect_value(t, net.sent - sent, 2)
	OwnTestComputer_restart(&net, desktop)
	State_ownMessages(&desktop.state)
	later, _ := queued(&desktop.state)
	testing.expect_value(t, later, "second")
}

// The disk is full when this computer has to ask the others for everything, as after an update that
// knows more kinds of items, or when the server says that it missed something. It tries again after
// pauses that grow, and everything else goes on meanwhile.
@(test)
testAFullDiskIsTriedLessAndLessOften :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)
	useDisk()
	defer fileWriteTestHook = nil
	disk.fails = true
	desktop.state.ownMessages.kinds = {.SetPart}
	sent := net.sentBy["desktop"]
	OwnTestNet_run(&net, 10 * 60_000)
	testing.expect_value(t, net.sentBy["desktop"] - sent, 0)
	testing.expectf(t, disk.tries >= 4 && disk.tries <= 8, "expected few tries, got %d", disk.tries)
	// What was not queued needs no file, and the periodic writing keeps to the same pauses.
	tries := disk.tries
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(300))
	OwnTestNet_run(&net, 60_000)
	assert(OwnTestComputer_pin(&net, laptop, .A, 300) != nil, "expected a contact told")
	testing.expectf(t, disk.tries - tries <= 2, "got %d tries in a minute", disk.tries - tries)

	asked := laptop.state.ownMessages.devices[0].askedAt
	disk.fails = false
	OwnTestNet_run(&net, OWN_MESSAGES_WAIT_MAX_MS)
	testing.expect_value(t, desktop.state.ownMessages.kinds, OWN_KINDS_KNOWN)
	testing.expect(
		t,
		laptop.state.ownMessages.devices[0].askedAt > asked,
		"expected the question once the disk takes it",
	)

	// The server's word that something was missed is not confirmed before the question is stored.
	disk.fails = true
	OwnTestComputer_disconnect(&net, laptop, .A)
	OwnTestComputer_disconnect(&net, desktop, .A)
	net.missed = true
	OwnTestComputer_connect(&net, desktop, .A)
	OwnTestNet_run(&net, 60_000)
	assert(net.missed, "expected nothing confirmed")
	disk.fails = false
	OwnTestNet_run(&net, OWN_MESSAGES_WAIT_MAX_MS)
	assert(!net.missed, "expected it confirmed in the same session")
}

// Puts count messages by the computer from into the laptop's mailbox, as if they had come while it
// was off.
@(private = "file")
fillMailbox :: proc(net: ^OwnTestNet, from, to: ^OwnTestComputer, count: int) {
	content: [common.OWN_SEND_EVERYTHING_SIZE]u8
	for index in 0 ..< count {
		item := common.OwnItem{.SendEverything, common.encodeOwnSendEverything(1, content[:])}
		letter := OwnTestNet_say(net, from, .A, {item})
		letter.to = to.device.key
		letter.envelope = slice.clone(letter.envelope)
		append(&net.mail, letter)
	}
}

// A computer that was off for weeks reads a full mailbox. The server takes few requests a second
// and drops what is too much without a word. All of it is read and confirmed all the same.
@(test)
testAFullMailboxIsReadAndConfirmed :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)
	OwnTestComputer_disconnect(&net, laptop, .A)
	fillMailbox(&net, desktop, laptop, 800)
	net.stepMS, net.dropped, net.confirms = 20, 0, 0
	OwnTestComputer_connect(&net, laptop, .A)
	OwnTestNet_run(&net, 5_000)
	testing.expectf(t, net.confirms <= 5 * 4, "got %d confirmations in 5 s", net.confirms)
	OwnTestNet_run(&net, 25_000)
	testing.expect_value(t, OwnTestNet_waiting(&net, laptop), 0)
	testing.expect_value(t, net.dropped, 0)
}

// A confirmation is lost. In the same session the computer sees that the message is still there,
// and confirms it again. A server that never takes one is asked less and less often.
@(test)
testALostConfirmationIsSentAgain :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 120_000)
	net.losesNext = 1
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(300))
	OwnTestNet_run(&net, 10_000)
	assert(net.losesNext == 0 && OwnTestNet_waiting(&net, laptop) == 1, "expected it lost")
	OwnTestNet_run(&net, OWN_MESSAGES_CHECK_MS)
	testing.expect_value(t, OwnTestNet_waiting(&net, laptop), 0)
	OwnTestNet_run(&net, 120_000)
	fetched := net.fetched
	OwnTestNet_run(&net, 60 * 60_000)
	testing.expect_value(t, net.fetched, fetched)

	net.losesNext = max(int)
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(301))
	OwnTestNet_run(&net, 60 * 60_000)
	testing.expectf(
		t,
		net.fetched - fetched >= 5 && net.fetched - fetched <= 12,
		"expected pauses that grow, got %d fetches in an hour",
		net.fetched - fetched,
	)
}

// Messages that this computer cannot open, for instance after its keys changed: it asks the others
// for everything once, however many there are.
@(test)
testMessagesThatDoNotOpenAskOnce :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	fillMailbox(&net, desktop, laptop, 20)
	testMoveEncryptionKey(&laptop.state)
	asked := OwnMessages_device(&desktop.state.ownMessages, laptop.device.key).askedAt
	useDisk()
	defer fileWriteTestHook = nil
	disk.fails = true
	OwnTestComputer_disconnect(&net, laptop, .A)
	number := laptop.state.ownMessages.number
	OwnTestComputer_connect(&net, laptop, .A)
	OwnTestNet_run(&net, 5_000)
	testing.expect_value(t, OwnTestNet_waiting(&net, laptop), 20)
	disk.fails = false
	OwnTestNet_run(&net, 2 * OWN_MESSAGES_WAIT_MIN_MS)
	testing.expect_value(t, OwnTestNet_waiting(&net, laptop), 0)
	testing.expect_value(t, laptop.state.ownMessages.number - number, 1)
	testing.expect(
		t,
		OwnMessages_device(&desktop.state.ownMessages, laptop.device.key).askedAt > asked,
		"expected the desktop asked",
	)
}
