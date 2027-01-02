package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// How the account's passphrase gets to its other computers (#86 MD6, account_passphrase.odin and
// own_messages.odin): whole clients and the servers between them (own_messages_net_test.odin). What
// one computer does with a locked key is in account_passphrase_test.odin.

@(private = "file")
SECOND :: 1_000

// The user sets a passphrase on the computer, now or after the last one.
@(private = "file")
protect :: proc(computer: ^OwnTestComputer, loc := #caller_location) -> LockedAccountKey {
	state := &computer.state
	lockedAt := Config_nextLockedAt(state.config, deviceNow())
	locked := accountTestLock(state.config, lockedAt)
	taken := State_takeLockedKey(state, locked)
	assert(taken == .Taken, fmt.tprintf("expected the locked key taken, got %v", taken), loc)
	return locked
}

// Every computer has just this copy, and the clear key nowhere.
@(private = "file")
expectLocked :: proc(
	t: ^testing.T,
	locked: LockedAccountKey,
	computers: ..^OwnTestComputer,
	loc := #caller_location,
) {
	for computer in computers {
		config := computer.state.config
		name := computer.name
		testing.expectf(t, config.lockedKey == locked, "%s has another copy", name, loc = loc)
		testing.expectf(t, Config_isLocked(config), "%s has the clear key", name, loc = loc)
		open := State_unprotectedDevices(&computer.state, &{})
		testing.expectf(t, len(open) == 0, "%s misses %d others", name, len(open), loc = loc)
	}
}

// The user removes the computer on another one, and the servers delete what was from it or for it.
@(private = "file")
remove :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) {
	TestDeviceAccount_remove(&net.account, computer.device, u64(e2eeNowUnix()))
	net.listed += 1
	net.list = TestDeviceAccount_list(net.account, net.listed)
	#reverse for mail, index in net.mail {
		if mail.from == computer.device.key || mail.to == computer.device.key {
			delete(mail.envelope)
			ordered_remove(&net.mail, index)
		}
	}
	for server in OwnTestServerID {
		OwnTestNet_tellKeys(net, server)
	}
}

// The computer from says items to the other one, whatever it knows itself.
@(private = "file")
hand :: proc(net: ^OwnTestNet, from, to: ^OwnTestComputer, items: ..common.OwnItem) {
	letter := OwnTestNet_say(net, from, .A, items)
	letter.to, letter.envelope = to.device.key, slice.clone(letter.envelope)
	append(&net.mail, letter)
	OwnTestNet_handOut(net, to, .A, {letter})
	OwnTestNet_run(net, 2 * SECOND)
}

// A passphrase that is set on the account's first computer reaches every other one. Once the user
// has said there that it was them, each takes the clear key away and says so. One that was away
// while it was set and while it was changed asks about the last one only. Then nobody says anything
// more.
@(test)
testAPassphraseReachesEveryComputer :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", {.A, .B})
	laptop := OwnTestNet_add(&net, "laptop", {.A, .B})
	tablet := OwnTestNet_add(&net, "tablet", {.A})
	OwnTestNet_run(&net, 60 * SECOND)
	OwnTestComputer_disconnect(&net, tablet, .A)

	account := desktop.device.key
	first := protect(desktop)
	OwnTestNet_run(&net, 10 * SECOND)
	testing.expect(t, !Config_hasPassphrase(laptop.state.config), "expected the laptop to ask")
	testing.expect_value(t, len(State_unprotectedDevices(&desktop.state, &{})), 2)
	OwnTestNet_agree(laptop)
	OwnTestNet_run(&net, 10 * SECOND)
	testing.expect(t, desktop.device.key != account, "expected the desktop to get its own key")
	testing.expect(t, desktop.state.config.lockedKey == first, "expected the first passphrase")
	testing.expect(t, laptop.state.config.lockedKey == first, "expected it on the laptop")
	testing.expect(t, Config_isLocked(laptop.state.config), "expected the laptop locked")
	testing.expect(t, !Config_hasPassphrase(tablet.state.config), "expected nothing on the tablet")
	for computer in ([]^OwnTestComputer{desktop, laptop}) {
		open := State_unprotectedDevices(&computer.state, &{})
		testing.expect_value(t, len(open), 1)
		testing.expect(t, open[0].deviceKey == tablet.device.key, "expected the tablet named")
	}

	// Another one, set on the laptop. The desktop keeps the first until its user has answered.
	second := protect(laptop)
	OwnTestNet_run(&net, 10 * SECOND)
	testing.expect(t, desktop.state.config.lockedKey == first, "expected the first one there")
	OwnTestNet_agree(desktop)
	OwnTestNet_run(&net, 10 * SECOND)
	testing.expect(t, desktop.state.config.lockedKey == second, "expected the second one there")
	testing.expect(t, !State_passphraseWasChanged(&desktop.state), "expected it said only once")

	// Both are in the tablet's mailbox. It asks once, about the last one.
	testing.expect(t, OwnTestNet_waiting(&net, tablet) >= 4, "expected both passphrases to wait")
	OwnTestComputer_connect(&net, tablet, .A)
	OwnTestNet_run(&net, 10 * SECOND)
	OwnTestNet_agree(tablet)
	OwnTestNet_run(&net, 10 * SECOND)
	expectLocked(t, second, desktop, laptop, tablet)
	testing.expect_value(t, len(net.mail), 0)

	// Not after a restart either, and a computer that is added later gets it too.
	OwnTestNet_run(&net, 120 * SECOND)
	sent := net.sent
	OwnTestNet_run(&net, 600 * SECOND)
	testing.expect_value(t, net.sent, sent)
	// It shares no server with the tablet: each has it from the others, and neither says that the
	// other one is without it.
	phone := OwnTestNet_add(&net, "phone", {.B})
	OwnTestNet_run(&net, 10 * SECOND)
	OwnTestNet_agree(phone)
	OwnTestNet_run(&net, 10 * SECOND)
	expectLocked(t, second, desktop, laptop, tablet, phone)
	protection := Config_deviceKeyProtection(phone.state.config, tablet.device.key)
	testing.expect_value(t, protection, DeviceKeyProtection.Unprotected)
}

// The passphrase is set on a computer that has a key of its own already. The first one still goes
// by the account key, and so it does until its user has answered. Then it does all the steps by
// itself, on two servers that both bring it.
@(test)
testTheFirstComputerIsLockedByAnother :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", {.A, .B})
	laptop := OwnTestNet_add(&net, "laptop", {.A, .B})
	OwnTestNet_run(&net, 60 * SECOND)
	account := desktop.device.key
	assert(State_nameDevice(&laptop.state, account, "Desktop"), "expected a name")
	locked := protect(laptop)
	OwnTestNet_run(&net, 20 * SECOND)
	testing.expect(t, desktop.device.key == account, "expected nothing done without an answer")
	OwnTestNet_agree(desktop)
	OwnTestNet_run(&net, 20 * SECOND)
	expectLocked(t, locked, desktop, laptop)
	testing.expect(t, desktop.device.key != account, "expected the desktop to get its own key")
	testing.expect_value(t, State_deviceTitle(&laptop.state, desktop.device.key), "Desktop")
	testing.expect(t, !State_passphraseWasChanged(&desktop.state), "expected no news of the first")
	OwnTestNet_run(&net, 120 * SECOND)
	testing.expect_value(t, len(net.mail), 0)
}

// As long as the user of the other computer has not said that it was them, the first one does not
// count it as one that has the passphrase, and the two have nothing more to tell each other. The
// same after a no. The next passphrase is asked about again. When both set one in the same second,
// one of the two asks, and in the end each knows what the other has.
@(test)
testAComputerThatDidNotTakeThePassphraseIsNotCounted :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60 * SECOND)
	protect(desktop)
	OwnTestNet_run(&net, 60 * SECOND)
	for answer in ([]OfferedKeyAnswer{.Open, .Refused}) {
		if answer == .Refused {
			offeredKeyTestAnswer(&laptop.state, false)
		}
		sent := net.sent
		for computer in ([]^OwnTestComputer{laptop, desktop}) {
			OwnTestComputer_restart(&net, computer)
			OwnTestNet_run(&net, 300 * SECOND)
			_, is := Config_offeredKey(laptop.state.config)
			testing.expect_value(t, is, answer)
			testing.expect(t, !Config_hasPassphrase(laptop.state.config), "expected it not taken")
			open := State_unprotectedDevices(&desktop.state, &{})
			testing.expect_value(t, len(open), 1)
		}
		testing.expect_value(t, net.sent, sent)
		testing.expect_value(t, len(net.mail), 0)
	}

	next := protect(desktop)
	OwnTestNet_run(&net, 10 * SECOND)
	OwnTestNet_agree(laptop)
	OwnTestNet_run(&net, 20 * SECOND)
	expectLocked(t, next, desktop, laptop)

	// The same second on both.
	at := LockedAccountKey_lockedAt(next) + 1
	copies: [2]LockedAccountKey
	for computer, index in ([2]^OwnTestComputer{desktop, laptop}) {
		copies[index] = accountTestLock(computer.state.config, at)
		taken := State_takeLockedKey(&computer.state, copies[index])
		assert(taken == .Taken, "expected the locked key taken")
		// It may say everything again.
		OwnTestNet_age(&net, computer, OWN_EVERYTHING_INTERVAL_SECONDS)
	}
	wins := lockedKeyCountsMore(copies[1], copies[0]) ? copies[1] : copies[0]
	OwnTestNet_run(&net, 10 * SECOND)
	OwnTestNet_agree(wins == copies[1] ? desktop : laptop)
	OwnTestNet_run(&net, 60 * SECOND)
	expectLocked(t, wins, desktop, laptop)
	for pair in ([2][2]^OwnTestComputer{{desktop, laptop}, {laptop, desktop}}) {
		protection := Config_deviceKeyProtection(pair[0].state.config, pair[1].device.key)
		testing.expect_value(t, protection, DeviceKeyProtection.Protected)
	}
}

// Whoever was removed gets no passphrase that is set later. One that was set before and not fetched
// is deleted by the servers.
@(test)
testARemovedComputerGetsNoLockedKey :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	tablet := OwnTestNet_add(&net, "tablet")
	OwnTestNet_run(&net, 60 * SECOND)
	remove(&net, laptop)
	OwnTestNet_run(&net, 10 * SECOND)
	locked := protect(desktop)
	OwnTestNet_run(&net, 20 * SECOND)
	OwnTestNet_agree(tablet)
	OwnTestNet_run(&net, 20 * SECOND)
	expectLocked(t, locked, desktop, tablet)
	testing.expect(t, !Config_hasPassphrase(laptop.state.config), "expected nothing on the laptop")
	testing.expect_value(t, OwnTestNet_waiting(&net, laptop), 0)
}

// A locked key comes to a computer that was just restored from a backup with the clear key, and
// that waits for what the others know. It asks about it, and says that it has it when the wait is
// over and the user has answered.
@(test)
testALockedKeyReachesARestoredComputer :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", {.A, .B})
	laptop := OwnTestNet_add(&net, "laptop", {.A, .B})
	OwnTestNet_run(&net, 60 * SECOND)
	locked := protect(desktop)
	OwnTestNet_run(&net, 60 * SECOND)
	OwnTestNet_agree(laptop)
	OwnTestNet_run(&net, 10 * SECOND)
	// The laptop is off: it never says everything, and the wait takes its minute.
	restored := OwnTestNet_add(&net, "restored", {.A, .B}, online = false)
	for &server in restored.state.config.servers {
		server.own_devices_awaited = true
	}
	net.holdsBack = true
	for server in OwnTestServerID {
		OwnTestComputer_connect(&net, restored, server)
	}
	OwnTestNet_run(&net, 5 * SECOND)
	testing.expect(t, !Config_hasPassphrase(restored.state.config), "expected nothing there yet")
	net.holdsBack = false
	for server in OwnTestServerID {
		OwnTestComputer_disconnect(&net, laptop, server)
		OwnTestComputer_connect(&net, restored, server)
	}
	OwnTestNet_run(&net, 120 * SECOND)
	for server in restored.state.config.servers {
		testing.expect(t, !server.own_devices_awaited, "expected the wait over")
	}
	OwnTestNet_agree(restored)
	for server in OwnTestServerID {
		OwnTestComputer_connect(&net, laptop, server)
	}
	OwnTestNet_run(&net, 20 * SECOND)
	expectLocked(t, locked, desktop, laptop, restored)
}

// account.dat was lost. The other computers have what was in it, and give it back: there is nothing
// to keep, so the user is not asked. While none of them is there, every start asks them again.
@(test)
testALostLockedKeyComesFromTheOthers :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60 * SECOND)
	locked := protect(desktop)
	OwnTestNet_run(&net, 20 * SECOND)
	OwnTestNet_agree(laptop)
	OwnTestNet_run(&net, 20 * SECOND)
	// The desktop has told the laptop everything within the hour, and does not do that again yet.
	OwnTestNet_age(&net, desktop, OWN_EVERYTHING_INTERVAL_SECONDS)
	laptop.state.config.lockedKey = {}
	for server in OwnTestServerID {
		OwnTestComputer_disconnect(&net, desktop, server)
	}
	sent := net.sent
	for _ in 0 ..< 2 {
		OwnTestComputer_restart(&net, laptop)
		testing.expect(t, laptop.state.config.lockedKey == {}, "expected it lost")
		OwnTestNet_run(&net, 20 * SECOND)
		testing.expect(t, net.sent > sent, "expected the other one asked")
		sent = net.sent
	}
	for server in OwnTestServerID {
		OwnTestComputer_connect(&net, desktop, server)
	}
	OwnTestNet_run(&net, 20 * SECOND)
	expectLocked(t, locked, desktop, laptop)
	sent = net.sent
	OwnTestComputer_restart(&net, laptop)
	OwnTestNet_run(&net, 120 * SECOND)
	testing.expect_value(t, net.sent, sent)
}

// The folder of a computer is put back as it was before the account had its passphrase. The others
// have told that computer everything, as far as they know. It asks them, and then its user, and is
// locked again.
@(test)
testAnOldFolderIsLockedAgain :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60 * SECOND)
	before := Config_clone(laptop.state.config)
	defer Config_deinit(&before)
	locked := protect(desktop)
	OwnTestNet_run(&net, 60 * SECOND)
	OwnTestNet_agree(laptop)
	OwnTestNet_run(&net, 60 * SECOND)
	expectLocked(t, locked, desktop, laptop)

	// Nobody has asked for anything while the passphrase was set.
	asked :: proc(computer: ^OwnTestComputer) -> (count: int) {
		for device in computer.state.ownMessages.devices {
			count += int(device.askedAt != 0)
		}
		return
	}
	testing.expect_value(t, asked(desktop), 0)
	OwnTestNet_age(&net, desktop, OWN_EVERYTHING_INTERVAL_SECONDS)
	Config_deinit(&laptop.state.config)
	laptop.state.config = Config_clone(before)
	OwnTestComputer_restart(&net, laptop)
	OwnTestNet_run(&net, 30 * SECOND)
	testing.expect(t, !Config_isLocked(laptop.state.config), "expected the clear key there")
	testing.expect_value(t, asked(desktop), 0)
	OwnTestNet_run(&net, 60 * SECOND)
	testing.expect_value(t, asked(desktop), 1)
	OwnTestNet_agree(laptop)
	OwnTestNet_run(&net, 10 * SECOND)
	expectLocked(t, locked, desktop, laptop)
}

// A stolen computer sends whatever it likes as a locked key, as many as fit into its messages. None
// is taken, nobody makes a key from a passphrase for it, and only one of each batch is looked at.
@(test)
testAStolenComputerSendsLockedKeys :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60 * SECOND)
	old := accountTestLock(desktop.state.config, 1_700_000_000)
	locked := protect(desktop)
	OwnTestNet_run(&net, 20 * SECOND)
	OwnTestNet_agree(laptop)
	OwnTestNet_run(&net, 20 * SECOND)
	expectLocked(t, locked, desktop, laptop)
	stranger := testConfigWithServers({})
	defer Config_deinit(&stranger)

	send :: proc(net: ^OwnTestNet, from, to: ^OwnTestComputer, copies: ..[]u8) {
		items := make([dynamic]common.OwnItem, 0, len(copies), context.temp_allocator)
		for content in copies {
			append(&items, common.OwnItem{.LockedAccountKey, content})
		}
		hand(net, from, to, ..items[:])
	}
	broken := locked
	broken[LOCKED_ACCOUNT_KEY_SIZE - 1] ~= 1
	// As if it was made later, and at a cost that no computer has the memory for.
	costly := locked
	for &part in costly[4:8] {
		part = 0xff
	}
	costly[22] = 1
	others := accountTestLock(stranger, u64(e2eeNowUnix()) + 1_000)
	send(&net, laptop, desktop, broken[:], costly[:], others[:], locked[:40], {})
	send(&net, laptop, desktop, old[:])
	expectLocked(t, locked, desktop)
	testing.expect_value(t, OwnTestNet_waiting(&net, desktop), 0)
	_, asks := Config_offeredKey(desktop.state.config)
	testing.expect_value(t, asks, OfferedKeyAnswer.None)

	// Sixty in one message are one signature to look at.
	many: [60]LockedAccountKey
	own := &desktop.state.ownMessages
	for &copied, index in many {
		copied = broken
		copied[16] = u8(index)
		from := OwnItemFrom{ownTestServerIDs[.A], laptop.device.key, 0, index}
		OwnMessages_hearLockedKey(own, from, copied[:])
	}
	testing.expect_value(t, len(own.heardKeys), 1)
	testing.expect_value(t, own.heardKeys[0].message, 59)
	testing.expect_value(t, len(State_takeHeardKeys(&desktop.state)), 0)
	testing.expect_value(t, len(own.heardKeys), 0)

	// It can hide from the others only what it has itself.
	send(&net, laptop, desktop, costly[:], locked[:])
	expectLocked(t, locked, desktop)
}

// What the first computer had compared, named and told stays its own when it gets another key, and
// what the others have from it stays its word: by the new key, once, and since the same day. It
// tells them everything once more, because the servers have deleted what nobody had fetched. The
// others tell each other only whose word it is now.
@(test)
testWhatTheFirstComputerSaidFollowsItsKey :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	tablet := OwnTestNet_add(&net, "tablet", withFiles = true)
	bob, carol := ownTestContact(OWN_TEST_BOB), ownTestContact(40)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	marked := State_e2eeMarkVerified(&desktop.state, ownTestServerIDs[.A], OWN_TEST_BOB)
	assert(marked, "expected the contact marked as verified")
	account := desktop.device.key
	assert(State_nameDevice(&desktop.state, account, "Desktop"), "expected a name")
	assert(State_nameDevice(&desktop.state, tablet.device.key, "Slate"), "expected a name")
	addedOn := messageDeviceDate(net.account.devices[0].addedAt)
	OwnTestNet_run(&net, 60 * SECOND)
	// As if it had come a day ago.
	since := e2eeNowUnix() - 86_400
	for computer in ([]^OwnTestComputer{laptop, tablet}) {
		for &source in OwnTestComputer_pin(&net, computer, .A, OWN_TEST_BOB).sources {
			source.verifiedAt = since
		}
	}

	// The tablet is away, and has not fetched what the desktop says of Carol.
	OwnTestComputer_disconnect(&net, tablet, .A)
	OwnTestComputer_meet(&net, desktop, .A, carol)
	OwnTestNet_run(&net, 10 * SECOND)
	testing.expect_value(t, OwnTestNet_waiting(&net, tablet), 1)
	before := [?]int{net.sentBy["desktop"], net.sentBy["laptop"]}
	protect(desktop)
	OwnTestNet_run(&net, 60 * SECOND)
	OwnTestComputer_connect(&net, tablet, .A)
	OwnTestNet_run(&net, 120 * SECOND)
	current := desktop.device.key
	assert(current != account, "expected the desktop to get its own key")

	check :: proc(t: ^testing.T, net: ^OwnTestNet, computer: ^OwnTestComputer, since: i64) {
		desktop := net.computers[0]
		name := computer.name
		if computer == desktop {
			pin := OwnTestComputer_pin(net, computer, .A, OWN_TEST_BOB)
			testing.expect(t, pin.verified, "expected its own mark still its own")
			testing.expect_value(t, len(pin.sources), 0)
			title, from := Config_deviceNameFrom(computer.state.config, desktop.device.key)
			testing.expect_value(t, title, "Desktop")
			testing.expect(t, from == nil, "expected its own name still given here")
			return
		}
		pin := OwnTestComputer_pin(net, computer, .A, OWN_TEST_BOB)
		words := 0
		for source in pin.sources {
			if source.deviceKey == desktop.device.key {
				words += 1
				testing.expectf(t, source.viaCount == 0, "%s: from another one", name)
				at := source.verifiedAt
				testing.expectf(t, at == since, "%s: %d, and not since %d", name, at, since)
				continue
			}
			isPassedOn := source.viaCount == 1 && source.via[0] == desktop.device.key
			testing.expectf(t, isPassedOn, "%s: another's word: %v", name, source)
		}
		testing.expectf(t, words == 1, "%s: %d words of the desktop", name, words)
		isThere := OwnTestComputer_pin(net, computer, .A, 40) != nil
		testing.expectf(t, isThere, "%s: expected what was not fetched", name)
		title, from := Config_deviceNameFrom(computer.state.config, desktop.device.key)
		testing.expectf(t, title == "Desktop", "%s: %q", name, title)
		testing.expectf(t, from == desktop.device.key, "%s: named by %v", name, from)
		testing.expect_value(t, len(computer.state.config.told_device_names), 2)
	}
	for computer in net.computers {
		check(t, &net, computer, since)
	}

	// The user has named nothing on the laptop, which says who called the tablet so: the computer
	// that is on the list for as long as the account, and not since it has its new key.
	named := false
	for row in buildDeviceRows(&laptop.state) {
		if row.deviceKey == tablet.device.key {
			named = strings.contains(row.about, fmt.tprintf("the computer added on %s", addedOn))
			testing.expect(t, named, row.about)
		}
	}
	testing.expect(t, named, "expected the tablet's row")

	// The desktop's file goes on: a start says nothing again.
	own := &desktop.state.ownMessages
	testing.expect(t, own.deviceKey == current, "expected the file to have the new key")
	sent := net.sent
	for computer in net.computers {
		OwnTestComputer_restart(&net, computer)
	}
	OwnTestNet_run(&net, 120 * SECOND)
	testing.expect_value(t, net.sent, sent)
	for computer in net.computers {
		check(t, &net, computer, since)
	}

	for route in laptop.state.ownMessages.routes {
		isWhole := route.set == 0 && route.deviceKey != account
		testing.expect(t, isWhole, "expected no route to the old key, and nothing left to say")
	}
	// A set and the passphrase for each of the two, and the name by its new key. The laptop has a
	// set for the new key, and none for the tablet: that device was told everything when it was
	// added, and is not again.
	testing.expect(t, net.sentBy["desktop"] - before[0] <= 5, "expected one set for each")
	testing.expect(t, net.sentBy["laptop"] - before[1] <= 3, "expected no set for the tablet")

	// The tablet wrote this before it heard of the new key: the desktop knows its own word, and
	// the laptop whose it is.
	late := common.OwnContact {
		serverIdentityPublicKey = net.serverKeys[.A],
		userID                  = OWN_TEST_BOB,
		accountKey              = TestDeviceAccount_key(bob),
		flags                   = {.Verified},
		via                     = {0 = account},
		viaCount                = 1,
	}
	for &source in OwnTestComputer_pin(&net, laptop, .A, OWN_TEST_BOB).sources {
		source.viaCount += int(source.deviceKey == tablet.device.key) // so that this says more
	}
	hand(&net, tablet, desktop, ownTestContactItem(late))
	hand(&net, tablet, laptop, ownTestContactItem(late))
	for computer in ([]^OwnTestComputer{desktop, laptop}) {
		check(t, &net, computer, since)
	}
}

// The words of the first computer in a key store, when it gets another key: two of one computer
// become one, that says all of both, and whoever it went through is named by the key of now.
@(test)
testWordsOfOneComputerAreJoined :: proc(t: ^testing.T) {
	config := testConfigWithServers({})
	defer Config_deinit(&config)
	account, _ := Config_deviceKey(config)
	laptop, tablet := testDevice().key, testDevice().key
	store: KeyStore
	defer KeyStore_deinit(&store)
	contact := ownTestContact(OWN_TEST_BOB)
	KeyStore_setPin(&store, KeyPin_init(OWN_TEST_BOB, TestDeviceAccount_key(contact), 1))
	pin, _ := KeyStore_pin(&store, OWN_TEST_BOB)
	before, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&before)
	testing.expect(t, !KeyStore_sourcesFollow(&store, &before), "expected nothing to follow yet")

	assert(Config_leaveAccountKey(&config, 1_800_000_000) == .None, "expected a key of its own")
	desktop, _ := Config_deviceKey(config)
	known, _ := Config_deviceLists(config)
	defer common.KnownDeviceLists_deinit(&known)
	// The desktop's first word is its own. The later one, a mark, it had from the laptop.
	append(
		&pin.sources,
		KeyPinSource{deviceKey = account, vouchedAt = 100},
		KeyPinSource {
			deviceKey = desktop,
			via = {0 = laptop},
			viaCount = 1,
			vouchedAt = 200,
			verifiedAt = 300,
		},
		KeyPinSource {
			deviceKey = tablet,
			via = {0 = account, 1 = laptop, 2 = desktop},
			viaCount = 3,
			verifiedAt = 400,
		},
	)
	testing.expect(t, KeyStore_sourcesFollow(&store, &known), "expected them changed")
	testing.expect_value(t, len(pin.sources), 2)
	testing.expect_value(
		t,
		pin.sources[0],
		KeyPinSource {
			deviceKey = desktop,
			via = {0 = laptop},
			viaCount = 1,
			vouchedAt = 100,
			verifiedAt = 300,
		},
	)
	testing.expect_value(
		t,
		pin.sources[1],
		KeyPinSource {
			deviceKey = tablet,
			via = {0 = desktop, 1 = laptop},
			viaCount = 2,
			verifiedAt = 400,
		},
	)
	testing.expect(t, !KeyStore_sourcesFollow(&store, &known), "expected nothing the second time")

	// Of two marks the one from fewer devices counts, and of both the earlier day.
	pin.sources[0] = {deviceKey = desktop, vouchedAt = 500, verifiedAt = 500}
	pin.sources[1] = {
		deviceKey  = account,
		via        = {0 = tablet},
		viaCount   = 1,
		verifiedAt = 450,
	}
	testing.expect(t, KeyStore_sourcesFollow(&store, &known), "expected them changed")
	testing.expect_value(t, len(pin.sources), 1)
	only := KeyPinSource{deviceKey = desktop, vouchedAt = 500, verifiedAt = 450}
	testing.expect_value(t, pin.sources[0], only)
}

// The words in the key stores follow the new key, also in a store that is to be written already.
@(test)
testWordsFollowTheKeyInAStoreThatIsDue :: proc(t: ^testing.T) {
	SERVER :: 1601
	for isDue in ([]bool{false, true}) {
		_, serverKey, _ := common.generateIdentityKeyPair()
		servers := make([dynamic]Server, 0, 1, context.temp_allocator)
		append(&servers, testServer(SERVER, serverKey))
		state := testStateWithServers(servers)
		defer State_deinit(&state)
		e2ee, loaded := State_e2eeEnsureStore(&state, SERVER)
		assert(loaded, "expected a key store")
		account, _ := Config_deviceKey(state.config)
		contact := ownTestContact(OWN_TEST_BOB)
		pin := KeyPin_init(OWN_TEST_BOB, TestDeviceAccount_key(contact), 1)
		append(&pin.sources, KeyPinSource{deviceKey = account, vouchedAt = 100})
		KeyStore_setPin(&e2ee.store, pin)

		next := Config_clone(state.config)
		defer Config_deinit(&next)
		assert(Config_leaveAccountKey(&next, 1_800_000_000) == .None, "expected another key")
		e2ee.saveDue = isDue
		assert(State_changeDevices(&state, &next), "expected the config taken")
		current, _ := Config_deviceKey(state.config)
		assert(current != account, "expected a key of its own")
		testing.expect_value(t, e2ee.store.pins[0].sources[0].deviceKey, current)
		testing.expect(t, e2ee.saveDue, "expected the store written")
	}
	free_all(context.temp_allocator)
}

// What was queued goes on when the first computer gets its key: what it had to say itself, also
// over a restart, and what was for it by the old one.
@(test)
testQueuedItemsFollowTheFirstComputersKey :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	tablet := OwnTestNet_add(&net, "tablet", withFiles = true)
	OwnTestNet_run(&net, 60 * SECOND)
	account := desktop.device.key
	OwnTestComputer_disconnect(&net, desktop, .A)
	OwnTestComputer_disconnect(&net, laptop, .A)
	queue :: proc(computer: ^OwnTestComputer, text: string, to: common.DevicePublicKeyBytes) {
		item := common.OwnItem{.RemovedDeviceAnswers, transmute([]u8)text}
		subject := transmute([]u8)text
		queued := State_queueOwnItem(&computer.state, item, subject, {to}, once = true)
		assert(queued, "expected it queued")
	}
	queuedBy :: proc(computer: ^OwnTestComputer) -> (count: int) {
		for told in computer.state.ownMessages.told {
			count += int(told.isQueued)
		}
		return
	}
	queue(desktop, "from the first one", laptop.device.key)
	queue(laptop, "for the first one", account)

	protect(desktop)
	testing.expect(t, State_ownMessagesSave(&desktop.state), "expected the file written")
	number := desktop.state.ownMessages.number
	OwnTestComputer_restart(&net, desktop)
	own, _ := State_ownMessages(&desktop.state)
	testing.expect_value(t, queuedBy(desktop), 1)
	testing.expect_value(t, own.number, number)
	testing.expect(t, own.deviceKey != account, "expected the file to have the new key")
	OwnTestComputer_connect(&net, desktop, .A)
	OwnTestNet_run(&net, 10 * SECOND)
	current := desktop.device.key
	assert(current != account, "expected the desktop to get its own key")
	testing.expect_value(t, queuedBy(desktop), 0)
	// The laptop's was on its disk already, and it hears of the new key only now.
	testing.expect_value(t, queuedBy(laptop), 1)
	OwnTestComputer_restart(&net, laptop)
	received := OwnTestNet_waiting(&net, laptop)
	testing.expect(t, received > 0, "expected the desktop's messages")
	OwnTestComputer_connect(&net, laptop, .A)
	OwnTestNet_run(&net, 10 * SECOND)
	testing.expect_value(t, queuedBy(laptop), 0)
	testing.expect_value(t, len(net.mail), 0)
	OwnTestNet_agree(laptop, tablet)
	OwnTestNet_run(&net, 20 * SECOND)
	for device in laptop.state.ownMessages.devices {
		testing.expect(t, device.deviceKey != account, "expected nothing left of the old key")
	}
	expectLocked(t, protectedKey(desktop), desktop, laptop, tablet)
}

@(private = "file")
protectedKey :: proc(computer: ^OwnTestComputer) -> LockedAccountKey {
	return computer.state.config.lockedKey
}

// The disk does not take the locked key. The message stays on the server until it does, and so does
// the question after the answer. Then the clear key cannot be taken off it: the others are not told
// that this computer has the passphrase.
@(test)
testALockedKeyThatIsNotStoredComesAgain :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	testHoldLock(t, &configTestMutex, keyBackupTestForgetProfile)
	root := configTestCreateTempDir("haychat_locked_key_disk")
	defer configTestRemovePathIfExists(root)
	profile := keyBackupTestJoin(root, "laptop")
	assert(os.make_directory(profile) == nil, "expected the profile")
	snapshot := keyBackupTestEnterProfile(profile)
	defer keyBackupTestLeaveProfile(profile, snapshot)
	initConfigHome()
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60 * SECOND)

	// Only the laptop has a profile on the disk.
	laptop.state.persistConfig = true
	defer laptop.state.persistConfig = false
	noConfig := proc(step: FileWriteStep, path: string) -> bool {
		return step == .Write && strings.contains(path, "config.json")
	}
	fileWriteTestHook = noConfig
	defer fileWriteTestHook = nil
	locked := protect(desktop)
	OwnTestNet_run(&net, 60 * SECOND)
	offered, answer := Config_offeredKey(laptop.state.config)
	testing.expect_value(t, answer, OfferedKeyAnswer.None)
	testing.expect_value(t, OwnTestNet_waiting(&net, laptop), 1)
	testing.expect_value(t, len(State_unprotectedDevices(&desktop.state, &{})), 1)

	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Write && strings.contains(path, ACCOUNT_FILE_NAME)
	}
	OwnTestNet_run(&net, OWN_MESSAGES_WAIT_MAX_MS)
	offered, answer = Config_offeredKey(laptop.state.config)
	testing.expect(t, answer == .Open && offered == locked, "expected the question")
	testing.expect_value(t, OwnTestNet_waiting(&net, laptop), 0)
	change := State_answerOfferedKey(&laptop.state, offered, true)
	testing.expect_value(t, change, DeviceChange.NotSaved)
	testing.expect(t, !Config_hasPassphrase(laptop.state.config), "expected it not taken")
	_, answer = Config_offeredKey(laptop.state.config)
	testing.expect_value(t, answer, OfferedKeyAnswer.Open)

	fileWriteTestHook = noConfig
	change = State_answerOfferedKey(&laptop.state, offered, true)
	testing.expect_value(t, change, DeviceChange.Done)
	OwnTestNet_run(&net, 60 * SECOND)
	testing.expect(t, laptop.state.config.lockedKey == locked, "expected it taken")
	testing.expect(t, !Config_isLocked(laptop.state.config), "expected the clear key still there")
	testing.expect_value(t, len(State_unprotectedDevices(&desktop.state, &{})), 1)

	fileWriteTestHook = nil
	OwnTestNet_run(&net, OWN_MESSAGES_WAIT_MAX_MS)
	expectLocked(t, locked, desktop, laptop)
	testing.expect_value(t, len(net.mail), 0)
	saved, isThere, err := readConfigFile(keyBackupTestJoin(profile, "config.json"))
	defer Config_deinit(&saved)
	assert(isThere && err.kind == .None, ConfigError_text(err))
	state, _, _ := accountFileLoad(profile, &saved, deviceNow())
	testing.expect(t, state == .Loaded && saved.lockedKey == locked, "expected it on the disk")
	testing.expect_value(t, saved.private_key, "")
	testing.expect_value(t, saved.offered_locked_key, "")
}

// Before accounts had passphrases another device could take the place of the first computer in its
// lists. They look as if there was a passphrase, so the others ask each other for the locked key.
// That nobody has one is asked once, and not again before the servers have deleted the question.
@(test)
testAnAccountWithoutAPassphraseIsNotAskedForItAgain :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	tablet := OwnTestNet_add(&net, "tablet", withFiles = true)
	OwnTestNet_run(&net, 60 * SECOND)
	restart :: proc(net: ^OwnTestNet, computers: ..^OwnTestComputer) -> (sent: int) {
		sent = net.sent
		for computer in computers {
			// It may tell everything again.
			OwnTestNet_age(net, computer, OWN_EVERYTHING_INTERVAL_SECONDS)
			OwnTestComputer_restart(net, computer)
		}
		OwnTestNet_run(net, 300 * SECOND)
		return net.sent - sent
	}
	testing.expect_value(t, restart(&net, laptop, tablet), 0)

	for server in OwnTestServerID {
		OwnTestComputer_disconnect(&net, desktop, server)
	}
	net.listed += 1
	TestDeviceAccount_add(&net.account, net.listed)
	TestDeviceAccount_remove(&net.account, desktop.device, net.listed)
	net.list = TestDeviceAccount_list(net.account, net.listed)
	for server in OwnTestServerID {
		OwnTestNet_tellKeys(&net, server)
	}
	testing.expect(t, restart(&net, laptop, tablet) > 0, "expected the others asked")
	testing.expect(t, !Config_hasPassphrase(laptop.state.config), "expected no passphrase")
	for _ in 0 ..< 2 {
		testing.expect_value(t, restart(&net, laptop, tablet), 0)
	}

	for computer in ([]^OwnTestComputer{laptop, tablet}) {
		computer.state.config.passphrase_seek_after -= OWN_KEY_ASK_SECONDS
	}
	testing.expect(t, restart(&net, laptop, tablet) > 0, "expected the others asked again")
	testing.expect_value(t, restart(&net, laptop, tablet), 0)
	// The clock was wrong when it asked.
	tablet.state.config.passphrase_seek_after = max(i64)
	testing.expect(t, restart(&net, tablet) > 0, "expected the others asked again")

	// The account gets its passphrase after all, and nothing is left of the question.
	locked := protect(laptop)
	OwnTestNet_run(&net, 60 * SECOND)
	OwnTestNet_agree(tablet)
	OwnTestNet_run(&net, 60 * SECOND)
	expectLocked(t, locked, laptop, tablet)
	testing.expect_value(t, tablet.state.config.passphrase_seek_after, 0)
}
