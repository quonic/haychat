package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"

// What a computer makes of what the account's other ones say (own_messages_receive.odin,
// keystore_pin_sources.odin), whatever a server does with the messages.

@(private = "file")
ids := ownTestServerIDs

@(private = "file")
pinBob :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) -> ^KeyPin {
	return OwnTestComputer_pin(net, computer, .A, OWN_TEST_BOB)
}

@(private = "file")
contactOf :: proc(
	net: ^OwnTestNet,
	account: TestDeviceAccount,
	flags := common.OwnContactFlags{},
	via: ..common.DevicePublicKeyBytes,
) -> common.OwnContact {
	contact := common.OwnContact {
		serverIdentityPublicKey = net.serverKeys[.A],
		userID                  = account.userID,
		accountKey              = TestDeviceAccount_key(account),
		flags                   = flags,
	}
	contact.viaCount = copy(contact.via[:], via)
	return contact
}

// Hands messages to the computer, in this order.
@(private = "file")
hand :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer, mail: ..OwnTestMail) {
	for letter in mail {
		OwnTestNet_handOut(net, computer, letter.server, {letter})
	}
	OwnTestNet_run(net, 1_000)
}

// The server hands messages out twice, late, in another order, to the wrong computer or changed.
// The computer ends up with the same, whatever it does.
@(test)
testAServerCannotChangeWhatComputersSay :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	first := OwnTestNet_add(&net, "laptop")
	second := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	older := TestDeviceAccount_list(bob, 1_000)
	bobsLaptop := TestDeviceAccount_add(&bob, 2_000)
	middle := TestDeviceAccount_list(bob, 2_000)
	TestDeviceAccount_remove(&bob, bobsLaptop, 3_000)
	newest := TestDeviceAccount_list(bob, 3_000)
	plain := contactOf(&net, bob)
	marked := contactOf(&net, bob, {.Verified})
	said := [?]OwnTestMail {
		OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(plain, older)}, 1_000),
		OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(plain, middle)}, 2_000),
		OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(marked, middle)}, 3_000),
		OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(plain, newest)}, 4_000),
	}
	hand(&net, first, said[0], said[1], said[2], said[3])
	hand(&net, second, said[3], said[2], said[3], said[0], said[1], said[0], said[2])
	for computer in ([]^OwnTestComputer{first, second}) {
		pin := pinBob(&net, computer)
		assert(pin != nil, "expected bob pinned")
		index, _ := slice.linear_search_proc(
			pin.known.devices[:],
			proc(device: common.DeviceEntry) -> bool {
				return device.removedAt != 0
			},
		)
		assert(
			KeyPin_isVerified(pin^) &&
			len(pin.known.devices) == 2 &&
			index >= 0 &&
			pin.known.devices[index].deviceKey == bobsLaptop.key,
			fmt.tprintf("%s: expected the mark and the removal, got %v", computer.name, pin),
		)
	}

	// Changed anywhere, it is no message of the desktop's: nothing comes of it.
	eve := ownTestContact(12)
	letter := OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(contactOf(&net, eve))})
	for at := 0; at < len(letter.envelope); at += 37 {
		changed := letter
		changed.id = 1_000 + at
		changed.envelope = slice.clone(letter.envelope, context.temp_allocator)
		changed.envelope[at] ~= 0x40
		hand(&net, first, changed)
		assert(
			OwnTestComputer_pin(&net, first, .A, 12) == nil,
			fmt.tprintf("expected byte %d to spoil it", at),
		)
	}
	hand(&net, first, letter)
	assert(OwnTestComputer_pin(&net, first, .A, 12) != nil, "expected the whole one taken")
}

// Another computer of the account tells of a device of Bob's that he dated long ago. To the laptop,
// which knew him without it, that is new, and the phone, which did not know him, has nothing new
// (#442). Each goes by what it knew itself.
@(test)
testAToldDeviceIsNewOnlyToWhoKnewTheContact :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, laptop, .A, bob)
	now := e2eeNowUnix()
	tablet := TestDeviceAccount_add(&bob, 2_000)
	item := ownTestContactItem(contactOf(&net, bob), TestDeviceAccount_list(bob, 2_000))
	letter := OwnTestNet_say(&net, desktop, .A, {item})
	hand(&net, laptop, letter)
	hand(&net, phone, letter)
	knew, met := pinBob(&net, laptop), pinBob(&net, phone)
	assert(
		knew != nil && KeyPin_heardLateAt(knew^, tablet.key) >= now,
		fmt.tprintf("expected the laptop to hear of it now, got %v", knew),
	)
	assert(
		met != nil && len(met.known.devices) == 2 && len(met.heardLate) == 0,
		fmt.tprintf("expected nothing new for the phone, got %v", met),
	)
}

// After a sleep one server can be back before the end of the other one's session is noticed. Then a
// letter that it carries tells of a device that the contact added meanwhile, which is not late.
@(test)
testAnotherComputerTellsBeforeTheEndOfASessionIsNoticed :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", {.A, .B})
	laptop := OwnTestNet_add(&net, "laptop", {.A, .B})
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, laptop, .A, bob)
	DAY :: i64(24 * 60 * 60)
	now := e2eeNowUnix()
	pin := pinBob(&net, laptop)
	assert(pin.isCurrent, "expected the session with the contact's server to last")
	pin.heardAt = now - 6 * DAY
	for &transport in laptop.state.serverTransports {
		transport.heardAt = now - 5 * DAY
	}
	// One in the sleep, and one that is dated into the session before it.
	tablet := TestDeviceAccount_add(&bob, u64(now - 4 * DAY))
	dated := TestDeviceAccount_add(&bob, u64(now - 5 * DAY - 60))
	list := TestDeviceAccount_list(bob, u64(now - 4 * DAY))
	item := ownTestContactItem(contactOf(&net, bob), list)
	hand(&net, laptop, OwnTestNet_say(&net, desktop, .B, {item}))
	pin = pinBob(&net, laptop)
	testing.expect_value(t, len(pin.known.devices), 3)
	testing.expect_value(t, KeyPin_heardLateAt(pin^, tablet.key), 0)
	testing.expect(t, KeyPin_heardLateAt(pin^, dated.key) >= now, "expected the other one late")
}

// A message that was made for another server does not count on this one, and one that says that it
// is by another device neither.
@(test)
testAnOwnMessageIsForOneServerAndByOneDevice :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", {.A, .B})
	laptop := OwnTestNet_add(&net, "laptop", {.A, .B})
	phone := OwnTestNet_add(&net, "phone", {.A, .B})
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	item := ownTestContactItem(contactOf(&net, bob))
	otherServer := OwnTestNet_say(&net, desktop, .B, {item})
	otherServer.server = .A
	otherDevice := OwnTestNet_say(&net, desktop, .A, {item})
	otherDevice.signer = OwnTestNet_say(&net, phone, .A, {item}).signer
	hand(&net, laptop, otherServer, otherDevice)
	assert(pinBob(&net, laptop) == nil, "expected neither taken")
}

// An account key that is pinned here stays, whatever another computer says. An accepted change is
// not passed on. For the same key the mark is.
@(test)
testAPinIsNeverReplacedByAnotherComputer :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)
	bob, notBob := ownTestContact(OWN_TEST_BOB), ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, laptop, .A, bob)
	hand(
		&net,
		laptop,
		OwnTestNet_say(
			&net,
			desktop,
			.A,
			{ownTestContactItem(contactOf(&net, notBob, {.Verified}))},
		),
		OwnTestNet_say(
			&net,
			desktop,
			.A,
			{ownTestContactItem(contactOf(&net, notBob, {.Verified, .KeyChanged}))},
		),
	)
	pin := pinBob(&net, laptop)
	assert(
		pin.known.accountKey == TestDeviceAccount_key(bob) &&
		!KeyPin_isVerified(pin^) &&
		len(pin.sources) == 0,
		fmt.tprintf("expected the laptop's own pin as it was, got %v", pin),
	)

	// The desktop has accepted a change. The laptop, which has no pin, does not take the new key.
	carol, newCarol := ownTestContact(20), ownTestContact(20)
	OwnTestComputer_meet(&net, desktop, .A, carol)
	laptop.online = {} // and does not hear of the first one
	OwnTestComputer_meet(&net, desktop, .A, newCarol)
	State_e2eeTick(&desktop.state)
	assert(
		State_e2eeTrustNewKey(&desktop.state, ids[.A], 20),
		"expected the changed key accepted on the desktop",
	)
	changed := OwnTestComputer_pin(&net, desktop, .A, 20)
	assert(changed.keyChanged, "expected the change noted")
	contact := KeyPin_ownContact(changed^, net.serverKeys[.A])
	assert(.KeyChanged in contact.flags, "expected the others told that it was a change")
	laptop.online = {.A}
	hand(&net, laptop, OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(contact)}))
	assert(
		OwnTestComputer_pin(&net, laptop, .A, 20) == nil,
		"expected no pin from an accepted change",
	)
	// Once the laptop has the same key by itself, the mark counts.
	OwnTestComputer_meet(&net, laptop, .A, newCarol)
	contact.flags += {.Verified}
	hand(&net, laptop, OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(contact)}))
	assert(
		KeyPin_isVerified(OwnTestComputer_pin(&net, laptop, .A, 20)^),
		"expected the mark for the same key",
	)

	// The account itself is no contact, and a server that this computer is not on is none here.
	own := contactOf(&net, bob)
	own.userID, own.accountKey = 77, TestDeviceAccount_key(net.account)
	elsewhere := contactOf(&net, bob)
	elsewhere.userID, elsewhere.serverIdentityPublicKey = 78, net.serverKeys[.B]
	hand(
		&net,
		laptop,
		OwnTestNet_say(
			&net,
			desktop,
			.A,
			{ownTestContactItem(own), ownTestContactItem(elsewhere)},
		),
	)
	assert(
		OwnTestComputer_pin(&net, laptop, .A, 77) == nil &&
		OwnTestComputer_pin(&net, laptop, .A, 78) == nil,
		"expected neither pinned",
	)
}

// From whom a pin and a mark came, and when, is kept: it is what a later removal of a stolen
// computer goes by.
@(test)
testAPinRemembersWhoseWordItIs :: proc(t: ^testing.T) {
	desktop, laptop, phone, here := testDevice(), testDevice(), testDevice(), testDevice()
	bob := ownTestContact(OWN_TEST_BOB)
	key := TestDeviceAccount_key(bob)
	contact := common.OwnContact {
		userID     = OWN_TEST_BOB,
		accountKey = key,
	}
	via :: proc(
		contact: common.OwnContact,
		flags: common.OwnContactFlags,
		devices: ..TestDevice,
	) -> common.OwnContact {
		contact := contact
		contact.flags = flags
		contact.viaCount = len(devices)
		for device, index in devices {
			contact.via[index] = device.key
		}
		return contact
	}

	// First hand here: nobody's word is needed for the key, only for the mark.
	pin := KeyPin_init(OWN_TEST_BOB, key, 100)
	defer KeyPin_deinit(&pin)
	assert(
		!KeyPin_hear(&pin, via(contact, {}), desktop.key, here.key, 1, 1_000) &&
		len(pin.sources) == 0,
		"expected nothing new in what this computer knew",
	)
	assert(
		KeyPin_hear(&pin, via(contact, {.Verified}, laptop), phone.key, here.key, 1, 1_000),
		"expected the mark",
	)
	by := KeyPin_verifiedBy(pin)
	assert(
		by.deviceKey == phone.key && by.verifiedAt == 1_000 && by.vouchedAt == 0,
		fmt.tprintf("expected the phone's word for the mark alone, got %v", by),
	)
	assert(
		!KeyPin_hear(&pin, via(contact, {.Verified}, laptop), phone.key, here.key, 9, 2_000) &&
		by.verifiedAt == 1_000,
		"expected the same again to change nothing",
	)
	assert(
		KeyPin_hear(&pin, via(contact, {.Verified}), laptop.key, here.key, 1, 3_000) &&
		KeyPin_verifiedBy(pin).deviceKey == laptop.key,
		"expected the one that compared the numbers itself to be named",
	)
	told := KeyPin_ownContact(pin, {})
	assert(
		told.flags == {.Verified} &&
		told.viaCount == 1 &&
		told.via[0] == laptop.key,
		fmt.tprintf("expected the mark passed on with its source, got %v", told),
	)

	// This computer's own word does not come back as somebody else's.
	assert(
		!KeyPin_hear(&pin, via(contact, {.Verified}, here), desktop.key, here.key, 1, 1) &&
		!KeyPin_hear(&pin, via(contact, {.Verified}, phone, here), desktop.key, here.key, 1, 1) &&
		!KeyPin_hear(&pin, via(contact, {.Verified}), here.key, here.key, 1, 1),
		"expected its own word ignored",
	)
	// Compared here: what the others said stays noted, and does not count.
	pin.verified = true
	told = KeyPin_ownContact(pin, {})
	assert(
		KeyPin_verifiedBy(pin) == nil && told.viaCount == 0 && .Verified in told.flags,
		"expected this computer's own word",
	)

	// Given by another computer: every one that says the same is noted.
	fresh := KeyPin_init(OWN_TEST_BOB, key, 100)
	defer KeyPin_deinit(&fresh)
	KeyPin_hear(&fresh, via(contact, {}, desktop), phone.key, here.key, 1, 1_000, isNew = true)
	KeyPin_hear(&fresh, via(contact, {}), desktop.key, here.key, 1, 2_000)
	assert(
		KeyPin_isVouched(fresh) &&
		len(fresh.sources) == 2 &&
		fresh.sources[0].vouchedAt == 1_000 &&
		fresh.sources[1].vouchedAt == 2_000,
		fmt.tprintf("expected both noted, got %v", fresh.sources),
	)
	assert(
		!KeyPin_hear(&fresh, via(contact, {.NotConfirmed}), laptop.key, here.key, 1, 1_000),
		"expected no vouching by a computer that is not sure itself",
	)
	other := contact
	other.accountKey = TestDeviceAccount_key(ownTestContact(OWN_TEST_BOB))
	assert(
		!KeyPin_hear(&fresh, via(other, {.Verified}), laptop.key, here.key, 1, 1_000),
		"expected nothing from another account key",
	)

	// A key backup of the desktop has the mark that the desktop had not told: it goes with the rest
	// of its word.
	merged := KeyPin_init(OWN_TEST_BOB, key, 100)
	defer KeyPin_deinit(&merged)
	append(&merged.sources, KeyPinSource{deviceKey = desktop.key, verifiedAt = 5})
	KeyPin_takeSources(&fresh, merged)
	assert(
		len(fresh.sources) == 2 &&
		fresh.sources[1].vouchedAt == 2_000 &&
		KeyPin_verifiedBy(fresh).deviceKey == desktop.key,
		fmt.tprintf("expected the mark added to the desktop's word, got %v", fresh.sources),
	)

	// From a key backup: confirmed by what is said after the restore, not by an older message.
	restored := KeyPin_init(OWN_TEST_BOB, key, 100)
	defer KeyPin_deinit(&restored)
	restored.restoredFrom = 50
	KeyPin_hear(&restored, via(contact, {}), desktop.key, here.key, 50_999, 1_000)
	assert(restored.restoredFrom == 50, "expected a message from before the backup not to count")
	KeyPin_hear(&restored, via(contact, {.NotConfirmed}), desktop.key, here.key, 90_000, 1_000)
	assert(restored.restoredFrom == 50, "expected one that is not sure not to count")
	assert(
		KeyPin_hear(&restored, via(contact, {}), desktop.key, here.key, 51_000, 1_000) &&
		restored.restoredFrom == 0,
		"expected it confirmed",
	)

	// As many devices as can be named, and one more: the key is told, and nothing that could not be
	// taken back.
	far := KeyPin_init(OWN_TEST_BOB, key, 100)
	defer KeyPin_deinit(&far)
	long := via(contact, {.Verified})
	long.viaCount = common.OWN_CONTACT_VIA_MAX
	for &device in long.via {
		device = testDevice().key
	}
	KeyPin_hear(&far, long, desktop.key, here.key, 1, 1_000, isNew = true)
	told = KeyPin_ownContact(far, {})
	assert(
		told.accountKey == key && told.flags == {.NotConfirmed} && told.viaCount == 0,
		fmt.tprintf("expected the key alone, and not as this computer's word, got %v", told),
	)
	KeyPin_hear(&far, via(contact, {}, phone), laptop.key, here.key, 1, 1_000)
	told = KeyPin_ownContact(far, {})
	assert(
		told.flags == {} && told.viaCount == 2 && told.via[0] == laptop.key,
		fmt.tprintf("expected the key by those who can be named, got %v", told),
	)
	KeyPin_hear(&pin, long, desktop.key, here.key, 1, 1_000)
	pin.verified = false
	told = KeyPin_ownContact(pin, {})
	assert(
		told.flags == {.Verified} && told.viaCount == 1,
		fmt.tprintf("expected the mark by those who can be named, got %v", told),
	)
	known := KeyPin_init(OWN_TEST_BOB, key, 100)
	defer KeyPin_deinit(&known)
	KeyPin_hear(&known, long, desktop.key, here.key, 1, 1_000)
	told = KeyPin_ownContact(known, {})
	assert(
		told.flags == {} && told.viaCount == 0 && KeyPin_isVerified(known),
		fmt.tprintf("expected the key as this computer's own word, without the mark, got %v", told),
	)
	free_all(context.temp_allocator)
}

// A stolen laptop says that bob is verified and that it has this from eight others. Computers that
// the account never had are not believed. With eight that it had once, the mark is taken and goes
// no further, and the others still hear what matters more: the device that bob removed.
@(test)
testNamesOfEightDoNotSilenceAContact :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	before: [common.OWN_CONTACT_VIA_MAX]common.DevicePublicKeyBytes
	for &deviceKey in before {
		net.listed += 1
		old := TestDeviceAccount_add(&net.account, net.listed)
		TestDeviceAccount_remove(&net.account, old, net.listed)
		deviceKey = old.key
	}
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone")
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob, TestDeviceAccount_list(bob, 1_000))
	OwnTestNet_run(&net, 60_000)
	assert(pinBob(&net, phone) != nil, "expected bob told")

	for wrong in ([?]common.DevicePublicKeyBytes{testDevice().key, before[0], laptop.device.key}) {
		via := before
		via[7] = wrong
		contact := contactOf(&net, bob, {.Verified}, ..via[:])
		hand(&net, desktop, OwnTestNet_say(&net, laptop, .A, {ownTestContactItem(contact)}))
		assert(!KeyPin_isVerified(pinBob(&net, desktop)^), "expected names that cannot be refused")
	}
	contact := contactOf(&net, bob, {.Verified}, ..before[:])
	hand(&net, desktop, OwnTestNet_say(&net, laptop, .A, {ownTestContactItem(contact)}))
	assert(KeyPin_isVerified(pinBob(&net, desktop)^), "expected the mark")

	bobsLaptop := TestDeviceAccount_add(&bob, 2_000)
	TestDeviceAccount_remove(&bob, bobsLaptop, 3_000)
	OwnTestComputer_meet(&net, desktop, .A, bob, TestDeviceAccount_list(bob, 3_000))
	OwnTestNet_run(&net, 60_000)
	isKnown := false
	for device in pinBob(&net, phone).known.devices {
		isKnown ||= device.deviceKey == bobsLaptop.key && device.removedAt != 0
	}
	testing.expect(t, isKnown, "expected the phone to hear of the device that bob removed")
	testing.expect(t, !KeyPin_isVerified(pinBob(&net, phone)^), "expected the mark to go no further")
}

// The dialog that compares keys says which computer compared them and when this one heard of it,
// and the user can still do it here.
@(test)
testTheDialogNamesTheComputerThatCompared :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone")
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, laptop, .A, bob)
	state := &laptop.state
	assert(State_openVerifyDialog(state, ids[.A], OWN_TEST_BOB), "expected the dialog")
	view := buildVerifyDialogView(state)
	assert(
		view.stateText == "Not verified yet." && view.markEnabled,
		fmt.tprintf("expected nothing compared yet, got %q", view.stateText),
	)
	marked := contactOf(&net, bob, {.Verified})
	via := contactOf(&net, bob, {.Verified}, phone.device.key)
	hand(&net, laptop, OwnTestNet_say(&net, desktop, .A, {ownTestContactItem(via)}))
	day := messageDeviceDate(u64(e2eeNowUnix()))
	view = buildVerifyDialogView(state)
	assert(
		view.stateText ==
			fmt.tprintf(
				"You compared the numbers on a computer without a name, on %s or earlier. This " +
				"computer has that from a computer without a name.",
				day,
			) &&
		view.markEnabled &&
		view.markLabel == "Mark as verified here too",
		fmt.tprintf("expected both named, got %q", view.stateText),
	)
	hand(&net, laptop, OwnTestNet_say(&net, phone, .A, {ownTestContactItem(marked)}))
	// A name that it gave itself is not taken for one that the user gave it here.
	key := phone.device.key
	assert(Config_learnDeviceName(&state.config, key, key, "Desk", 5, 5), "expected the name")
	view = buildVerifyDialogView(state)
	assert(
		view.stateText ==
		fmt.tprintf(
			"You compared the numbers on Desk (named on that computer itself), on %s or earlier.",
			day,
		),
		fmt.tprintf("expected to read who gave the name, got %q", view.stateText),
	)
	State_nameDevice(state, phone.device.key, "Phone")
	view = buildVerifyDialogView(state)
	assert(
		view.stateText ==
		fmt.tprintf("You compared the numbers on Phone, on %s or earlier.", day),
		fmt.tprintf("expected the phone named, got %q", view.stateText),
	)
	assert(State_verifyDialogMarkVerified(state), "expected it marked here too")
	view = buildVerifyDialogView(state)
	assert(
		view.stateText == "Verified. The keys match what you compared." &&
		!view.markEnabled &&
		view.markLabel == "Verified" &&
		pinBob(&net, laptop).verified,
		fmt.tprintf("expected this computer's own mark, got %q", view.stateText),
	)
}

// Messages by a device that is not known, that is on no list, or that was removed.
@(test)
testWhoseMessagesCount :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)

	// The phone is new, and the server hides that from the laptop.
	net.hidesKeys = true
	laptop.online -= {.A}
	phone := OwnTestNet_add(&net, "phone")
	laptop.online += {.A}
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, phone, .A, bob)
	// The phone's keys and list are all that the laptop lacks.
	letter := OwnTestNet_say(&net, phone, .A, {ownTestContactItem(contactOf(&net, bob))})
	letter.to = laptop.device.key
	letter.envelope = slice.clone(letter.envelope)
	append(&net.mail, letter)
	clear(&laptop.fetches)
	hand(&net, laptop, letter)
	assert(
		pinBob(&net, laptop) == nil && slice.contains(laptop.fetches[:], OWN_TEST_ALICE),
		"expected the laptop to ask who that is",
	)
	OwnTestNet_run(&net, OWN_MESSAGES_WAIT_MIN_MS + 5_000)
	assert(OwnTestNet_waiting(&net, laptop) >= 1, "expected the message to stay on the server")
	net.hidesKeys = false
	OwnTestNet_tellKeys(&net, .A)
	OwnTestNet_run(&net, 2_000)
	assert(
		pinBob(&net, laptop) != nil,
		"expected the message read at once when the list has come",
	)
	OwnTestNet_run(&net, 60_000)
	assert(OwnTestNet_waiting(&net, laptop) == 0, "expected it confirmed")

	// A message made before the removal, and one after it: neither counts any more.
	before := OwnTestNet_say(
		&net,
		phone,
		.A,
		{ownTestContactItem(contactOf(&net, ownTestContact(30)))},
	)
	TestDeviceAccount_remove(&net.account, phone.device, 6_000)
	net.list = TestDeviceAccount_list(net.account, 6_000)
	OwnTestNet_tellKeys(&net, .A)
	OwnTestNet_run(&net, 60_000)
	confirmed := net.confirmed
	before.to, before.envelope = laptop.device.key, slice.clone(before.envelope)
	append(&net.mail, before)
	hand(&net, laptop, before)
	assert(
		OwnTestComputer_pin(&net, laptop, .A, 30) == nil && net.confirmed == confirmed + 1,
		"expected a removed computer's message dropped",
	)
}

// Another version's item is skipped, and so is one that does not read. The others of the message
// count, and it is confirmed.
@(test)
testUnknownItemsAreSkipped :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	items := []common.OwnItem {
		{common.OwnItemKind(99), {1, 2, 3}},
		{.Contact, {1, 2, 3}},
		{.RoomHead, {}},
		{.DeviceName, {4}},
		{.SetPart, {5}},
		{.SendEverything, {6}},
		{.LockedAccountKey, {7}},
		{.RemovedDeviceAnswers, {8}},
		ownTestContactItem(contactOf(&net, bob, {.Verified})),
	}
	letter := OwnTestNet_say(&net, desktop, .A, items)
	letter.to, letter.envelope = laptop.device.key, slice.clone(letter.envelope)
	append(&net.mail, letter)
	hand(&net, laptop, letter)
	pin := pinBob(&net, laptop)
	assert(pin != nil && KeyPin_isVerified(pin^), "expected the item behind the others taken")
	assert(OwnTestNet_waiting(&net, laptop) == 0, "expected the message confirmed")
}

// A message is confirmed when what it changed is on the disk, and not before: with the message
// cache its worker writes, without it the client itself.
@(test)
testAMessageIsConfirmedOnceItIsStored :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	state := &laptop.state

	// The key store cannot be written.
	store := &State_e2eeOfServerKey(state, net.serverKeys[.A]).store
	store.writable = false
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(40))
	OwnTestNet_run(&net, 60_000)
	assert(OwnTestNet_waiting(&net, laptop) == 1, "expected it on the server until it is stored")
	store.writable = true
	OwnTestNet_run(&net, 2 * OWN_MESSAGES_WAIT_MAX_MS)
	assert(OwnTestNet_waiting(&net, laptop) == 0, "expected it confirmed after another try")
	OwnTestComputer_restart(&net, laptop)
	assert(OwnTestComputer_pin(&net, laptop, .A, 40) != nil, "expected it in the file")

	// With the message cache.
	state.messageCacheDir = strings.clone(configTestJoinPath({laptop.dir, "cache"}))
	state.messageCache.unthreaded = true
	worker := State_messageCacheWorker(state)
	pump :: proc(state: ^State) {
		MessageCacheWorker_pump(state.messageCache.worker, true)
		State_pollMessageCache(state)
	}
	OwnTestNet_run(&net, 5_000)
	pump(state)
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(41))
	OwnTestNet_run(&net, 5_000)
	assert(
		OwnTestComputer_pin(&net, laptop, .A, 41) != nil &&
		OwnTestNet_waiting(&net, laptop) == 1 &&
		!MessageCacheWorker_keyStoresAreWritten(worker),
		"expected it not confirmed before the worker has written it",
	)
	pump(state)
	OwnTestNet_run(&net, 1_000)
	assert(OwnTestNet_waiting(&net, laptop) == 0, "expected it confirmed then")

	// The worker fails: the message is read again, and confirmed when a later write is through.
	path := State_e2eeOfServerKey(state, net.serverKeys[.A]).store.path
	good := strings.clone(path, context.temp_allocator)
	setPath :: proc(state: ^State, key: common.IdentityPublicKeyBytes, path: string) {
		store := &State_e2eeOfServerKey(state, key).store
		delete(store.path)
		store.path = strings.clone(path)
	}
	setPath(state, net.serverKeys[.A], configTestJoinPath({good, "not", "a", "directory"}))
	OwnTestComputer_meet(&net, desktop, .A, ownTestContact(42))
	OwnTestNet_run(&net, 5_000)
	pump(state)
	OwnTestNet_run(&net, 1_000)
	assert(OwnTestNet_waiting(&net, laptop) == 1, "expected it kept by the server")
	setPath(state, net.serverKeys[.A], good)
	State_e2eeSaveStore(state, State_e2eeOfServerKey(state, net.serverKeys[.A]))
	pump(state)
	OwnTestNet_run(&net, OWN_MESSAGES_WAIT_MAX_MS)
	pump(state)
	OwnTestNet_run(&net, 1_000)
	assert(OwnTestNet_waiting(&net, laptop) == 0, "expected it confirmed after the write")
}

// The names that the user gives to computers are the same on all of them, and one that was given
// here stays.
@(test)
testDeviceNamesReachTheOthers :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	phone := OwnTestNet_add(&net, "phone")
	name :: proc(computer, of: ^OwnTestComputer, name: string) {
		named := State_nameDevice(&computer.state, of.device.key, name)
		assert(named, "expected the computer named")
	}
	expectName :: proc(computer, of: ^OwnTestComputer, name: string, loc := #caller_location) {
		title := State_deviceTitle(&computer.state, of.device.key)
		assert(title == name, fmt.tprintf("expected %q, got %q", name, title), loc)
	}
	expectName(laptop, desktop, DEVICE_WITHOUT_NAME)
	name(desktop, desktop, "The one under the desk")
	name(desktop, laptop, "Work laptop")
	OwnTestNet_run(&net, 60_000)
	for computer in ([]^OwnTestComputer{laptop, phone}) {
		expectName(computer, desktop, "The one under the desk")
		expectName(computer, laptop, "Work laptop")
		expectName(computer, phone, computer == phone ? THIS_DEVICE_NAME : DEVICE_WITHOUT_NAME)
	}

	// A later name from there takes the place of the first. One that was given here goes before
	// all, and what a computer calls itself before what others call it.
	name(laptop, laptop, "My laptop")
	name(desktop, desktop, "Old desktop")
	OwnTestNet_run(&net, 60_000)
	expectName(laptop, desktop, "Old desktop")
	expectName(laptop, laptop, "My laptop")
	expectName(desktop, laptop, "Work laptop")
	expectName(phone, laptop, "My laptop")

	// No name with characters that a name cannot have, and none for a computer that is no other's.
	stranger := testDevice()
	bad := [?]common.OwnDeviceName {
		{phone.device.key, 1_900_000_000_000, "line\nbreak"},
		{stranger.key, 1_900_000_000_000, "who is that"},
	}
	for named in bad {
		buffer: [256]u8
		content := common.encodeOwnDeviceName(named, buffer[:])
		if content != nil {
			letter := OwnTestNet_say(&net, desktop, .A, {{.DeviceName, content}})
			hand(&net, laptop, letter)
		}
	}
	expectName(laptop, phone, DEVICE_WITHOUT_NAME)
	assert(
		len(Config_deviceName(laptop.state.config, stranger.key)) == 0,
		"expected no name for a device that is on no list",
	)
	OwnTestComputer_restart(&net, laptop)
	expectName(laptop, desktop, "Old desktop")
}

// A stolen laptop that is still on the list says that the desktop is the laptop and the other way
// round, as of a time that nothing can be newer than. The desktop has named itself, so that name
// stays. What the laptop says of others lasts until the user names them again, and it can say it
// once more. Only a name that was given on the phone lasts there. The page says who gave a name,
// and does not call that one what it calls itself.
@(test)
testAStolenComputerCannotSwapNames :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	net.listed += DEVICE_DAY_SECONDS
	laptop := OwnTestNet_add(&net, "laptop")
	net.listed += DEVICE_DAY_SECONDS
	phone := OwnTestNet_add(&net, "phone", withFiles = true)
	tablet := OwnTestNet_add(&net, "tablet")
	// Of two names the newer one counts, by the computer's clock, so they must not be from the same
	// millisecond.
	name :: proc(computer, of: ^OwnTestComputer, name: string) {
		time.sleep(2 * time.Millisecond)
		named := State_nameDevice(&computer.state, of.device.key, name)
		assert(named, "expected the computer named")
	}
	say :: proc(net: ^OwnTestNet, from, to, of: ^OwnTestComputer, name: string, at: u64) {
		time.sleep(2 * time.Millisecond)
		buffer: [256]u8
		content := common.encodeOwnDeviceName({of.device.key, at, name}, buffer[:])
		letter := OwnTestNet_say(net, from, .A, {{.DeviceName, content}})
		hand(net, to, letter)
	}
	name(desktop, desktop, "Desktop")
	name(desktop, laptop, "Laptop")
	name(desktop, tablet, "Tablet")
	OwnTestNet_run(&net, 60_000)
	title :: proc(computer, of: ^OwnTestComputer) -> string {
		return State_deviceTitle(&computer.state, of.device.key)
	}
	testing.expect_value(t, title(phone, desktop), "Desktop")
	testing.expect_value(t, title(phone, laptop), "Laptop")

	LAST :: max(u64)
	say(&net, laptop, phone, desktop, "Laptop", LAST)
	say(&net, laptop, phone, tablet, "Laptop", LAST - 2)
	testing.expect_value(t, title(phone, desktop), "Desktop")
	// The tablet has not said what it is called.
	testing.expect_value(t, title(phone, tablet), "Laptop")
	OwnTestNet_run(&net, 1_000)
	name(desktop, tablet, "Our tablet")
	OwnTestNet_run(&net, 60_000)
	testing.expect_value(t, title(phone, tablet), "Our tablet")

	// It can call itself anything, and the page says that it did so itself.
	say(&net, laptop, phone, laptop, "Desktop", LAST)
	testing.expect_value(t, title(phone, laptop), "Desktop")
	OwnTestComputer_restart(&net, phone)
	// Without namedOn the row must not say that the name comes from anywhere else.
	expectRow :: proc(
		t: ^testing.T,
		phone, of: ^OwnTestComputer,
		title, namedOn: string,
		loc := #caller_location,
	) {
		for row in buildDeviceRows(&phone.state) {
			if row.deviceKey != of.device.key {
				continue
			}
			testing.expect_value(t, row.title, title, loc)
			_, _, said := strings.partition(row.about, " · named on ")
			said, _, _ = strings.partition(said, " · ")
			testing.expect_value(t, said, namedOn, loc)
			return
		}
		testing.fail_now(t, "expected a row for the computer", loc)
	}
	expectRow(t, phone, laptop, "Desktop", "that computer itself")
	expectRow(t, phone, tablet, "Our tablet", "the computer added on 1970-01-01")
	say(&net, laptop, phone, tablet, "Laptop", LAST - 1)
	expectRow(t, phone, tablet, "Laptop", "the computer added on 1970-01-02")

	name(phone, laptop, "The stolen one")
	expectRow(t, phone, laptop, "The stolen one", "")
	expectRow(t, phone, tablet, "Laptop", "The stolen one")
	name(phone, tablet, "Tablet")
	say(&net, laptop, phone, tablet, "Laptop too", LAST)
	expectRow(t, phone, tablet, "Tablet", "")
}

// Another computer has checked a room's member log further than this one: this one asks the server
// for the rest, once, and believes nobody.
@(test)
testRoomHeadsMakeAComputerAskForTheLog :: proc(t: ^testing.T) {
	testHoldLock(t, &roomLogSendBridgeTestMutex, proc() {
		roomLogSendBridge = ClientServerTransport_sendRoomLogRequest
		delete(logRequests)
		logRequests = nil
	})
	roomLogSendBridge = proc(
		transport: ^ClientServerTransport,
		request: RoomLogRequest,
	) -> bool {
		append(&logRequests, request)
		return true
	}
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop")
	laptop := OwnTestNet_add(&net, "laptop")
	OwnTestNet_run(&net, 120_000)
	ROOM :: 5
	knows :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer, head: common.RoomLogHead) {
		state := &computer.state
		testApplyNamedRooms(state, ids[.A], common.RoomSummary{id = ROOM, name = "secret"})
		for &room in state.server_room_caches[0].rooms {
			room.encrypted ||= room.id == ROOM
		}
		if State_findRoomLog(state, ids[.A], ROOM) == nil {
			append(&State_roomLogs(state, ids[.A]).rooms, RoomLogRoom{roomID = ROOM})
		}
		log := State_findRoomLog(state, ids[.A], ROOM)
		log.status = .Verified
		log.state.version = head.version
		e2ee := State_e2eeOfServerKey(state, net.serverKeys[.A])
		assert(KeyStore_setRoomHead(&e2ee.store, ROOM, head), "expected the head")
		State_e2eeSaveStore(state, e2ee)
	}
	hash := net.serverKeys[.A] // any will do
	knows(&net, laptop, {3, net.serverKeys[.B]})
	OwnTestNet_run(&net, 120_000)
	knows(&net, desktop, {4, hash})
	assert(len(logRequests) == 0, "expected no question before")
	OwnTestNet_run(&net, 120_000)
	assert(
		len(logRequests) == 1 &&
		logRequests[0].kind == .Fetch &&
		logRequests[0].roomID == ROOM &&
		logRequests[0].afterVersion == 3,
		fmt.tprintf("expected the laptop to ask for what follows, got %v", logRequests),
	)
	store := State_e2eeOfServerKey(&laptop.state, net.serverKeys[.A]).store
	assert(KeyStore_roomHead(store, ROOM).version == 3, "expected nothing taken unchecked")
	// It has checked the same now, and does not tell the desktop.
	sent := net.sentBy["laptop"]
	knows(&net, laptop, {4, hash})
	OwnTestNet_run(&net, 120_000)
	assert(net.sentBy["laptop"] == sent, "expected the same head not said back")
}

@(private = "file")
logRequests: [dynamic]RoomLogRequest

// After a restore from a key backup nothing is encrypted until the other computers have said what
// they know, at most a minute. An account without another computer does not wait.
@(test)
testARestoredComputerWaitsForTheOthers :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	restore :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) {
		for &server in computer.state.config.servers {
			server.own_devices_awaited = true
		}
		OwnTestComputer_restart(net, computer)
	}
	canWrite :: proc(computer: ^OwnTestComputer) -> bool {
		info := State_directKeyInfo(&computer.state, ids[.A], OWN_TEST_BOB)
		return info.canEncrypt
	}
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	bob := ownTestContact(OWN_TEST_BOB)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	restore(&net, desktop)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	assert(
		State_ownDevicesAwaited(&desktop.state, ids[.A]),
		"expected the wait to be on until the server has answered",
	)
	OwnTestNet_run(&net, 2 * net.stepMS)
	assert(
		!State_ownDevicesAwaited(&desktop.state, ids[.A]) && canWrite(desktop),
		"expected an account with one computer not to wait",
	)

	// The laptop is offline: a minute, and no more.
	laptop := OwnTestNet_add(&net, "laptop", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	OwnTestComputer_disconnect(&net, laptop, .A)
	restore(&net, desktop)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	OwnTestNet_run(&net, 5_000)
	assert(
		!State_ownDevicesAwaited(&desktop.state, ids[.A]) && canWrite(desktop),
		"expected nobody waited for who is not there",
	)

	// A restored computer is a new one for the others. The laptop is online, and has a newer list
	// of bob's than the backup, which the server hides.
	OwnTestComputer_connect(&net, laptop, .A)
	bobsLaptop := TestDeviceAccount_add(&bob, 2_000)
	with := TestDeviceAccount_list(bob, 2_000)
	TestDeviceAccount_remove(&bob, bobsLaptop, 3_000)
	without := TestDeviceAccount_list(bob, 3_000)
	OwnTestComputer_disconnect(&net, desktop, .A)
	OwnTestComputer_meet(&net, laptop, .A, bob, without)
	for index in 0 ..< 200 {
		OwnTestComputer_meet(&net, laptop, .A, ownTestContact(1_000 + index))
	}
	OwnTestNet_run(&net, 10_000)
	net.holdsBack = true
	restored := OwnTestNet_add(&net, "restored", withFiles = true, online = false)
	restored.state.config.servers[0].own_devices_awaited = true
	OwnTestComputer_connect(&net, restored, .A)
	OwnTestComputer_meet(&net, restored, .A, bob, with)
	OwnTestNet_run(&net, 30_000)
	assert(
		State_ownDevicesAwaited(&restored.state, ids[.A]) && !canWrite(restored),
		"expected the restored computer to wait for the laptop",
	)
	composer := buildDirectComposerView(&restored.state, ids[.A], OWN_TEST_BOB, "bob")
	assert(
		composer.mode == .SettingUp && composer.note == DIRECT_ASKING_OWN_TEXT,
		fmt.tprintf("expected the user told what it waits for, got %v", composer),
	)
	parts := make([dynamic]OwnTestMail, 0, 8, context.temp_allocator)
	for mail in net.mail {
		if mail.to == restored.device.key {
			append(&parts, mail)
		}
	}
	assert(len(parts) > 2, fmt.tprintf("expected several parts, got %d", len(parts)))
	hand(&net, restored, ..parts[:len(parts) - 1])
	assert(
		State_ownDevicesAwaited(&restored.state, ids[.A]),
		"expected the wait to go on until the last part",
	)
	net.holdsBack = false
	hand(&net, restored, parts[len(parts) - 1])
	assert(
		!State_ownDevicesAwaited(&restored.state, ids[.A]),
		"expected the wait over as soon as the laptop has said everything",
	)
	// It asks for bob's keys again. The server hides the removal again, and nothing is sealed for
	// the keys from before it. With what bob made after it the way is free.
	OwnTestComputer_meet(&net, restored, .A, bob, with)
	info := State_directKeyInfo(&restored.state, ids[.A], OWN_TEST_BOB)
	assert(
		!info.canEncrypt && info.blockReason == .AwaitingNewKey,
		fmt.tprintf("expected nothing sealed for keys from before the removal, got %v", info),
	)
	OwnTestComputer_meet(&net, restored, .A, bob, without)
	assert(canWrite(restored), "expected bob's other computer sealed for")
	composer = buildDirectComposerView(&restored.state, ids[.A], OWN_TEST_BOB, "bob")
	assert(composer.mode == .Encrypted, "expected the note gone")
	removed := false
	for device in pinBob(&net, restored).known.devices {
		removed ||= device.deviceKey == bobsLaptop.key && device.removedAt != 0
	}
	assert(removed, "expected the removal known")

	// It holds everything back: a minute.
	net.holdsBack = true
	OwnTestComputer_connect(&net, desktop, .A)
	restore(&net, desktop)
	OwnTestComputer_meet(&net, desktop, .A, bob, with)
	OwnTestNet_run(&net, 59_000)
	assert(
		State_ownDevicesAwaited(&desktop.state, ids[.A]) && !canWrite(desktop),
		"expected the wait to last",
	)
	OwnTestNet_run(&net, 2_000)
	assert(
		!State_ownDevicesAwaited(&desktop.state, ids[.A]) && canWrite(desktop),
		"expected the wait over after a minute",
	)
	config := desktop.state.config
	assert(!config.servers[0].own_devices_awaited, "expected it over for good")
}
