package client

import "../common"
import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"

// A computer of the account that was lost: the user's word about it, and what it had said before is
// taken back (lost_devices.odin, keystore_lost.odin).

@(private = "file")
DAY :: DEVICE_DAY_SECONDS

// The computer that has the account key, and the account.
@(private = "file")
firstComputer :: proc() -> (state: State, account: TestDeviceAccount) {
	_, key, _ := common.generateIdentityKeyPair()
	state = testStateWithServers(slice.clone_to_dynamic([]Server{testServer(41, key)}))
	delete(state.keyStoreDir)
	state.keyStoreDir = ""
	state.e2eeNowOverrideMS = OWN_TEST_START_MS
	return state, testDeviceAccountOf(&state, OWN_TEST_ALICE)
}

@(private = "file")
learn :: proc(state: ^State, list: []u8) {
	learned, ok := Config_learnDeviceLists(&state.config, {list}, deviceNow())
	assert(ok && learned.changed, "expected the list in the config")
}

@(private = "file")
lostWord :: proc(
	account: TestDeviceAccount,
	device: common.DevicePublicKeyBytes,
	since, saidAt: u64,
) -> common.LostDevice {
	lost, ok := common.signLostDevice(account.first.privateKey, device, since, saidAt)
	assert(ok, "expected the word signed")
	return lost
}

// The word counts only as the account said it, and of two the later one. A thief with a computer
// that is on the list cannot say it of another one.
@(test)
testOnlyTheAccountCallsAComputerLost :: proc(t: ^testing.T) {
	state, account := firstComputer()
	defer State_deinit(&state)
	laptop := TestDeviceAccount_add(&account, 2_000)
	learn(&state, TestDeviceAccount_list(account, 2_000))

	forged, _ := common.signLostDevice(laptop.privateKey, account.first.key, 0, 9_000_000)
	changed := lostWord(account, laptop.key, 5_000, 9_000_000)
	changed.since = 0
	next := Config_clone(state.config)
	defer Config_deinit(&next)
	testing.expect(t, !Config_learnLostDevice(&next, forged), "expected a thief's word refused")
	testing.expect(t, !Config_learnLostDevice(&next, changed), "expected a changed one refused")
	testing.expect_value(t, len(next.lost_devices), 0)

	first := lostWord(account, laptop.key, 5_000, 9_000_000)
	later := lostWord(account, laptop.key, 4_000, 9_000_001)
	testing.expect(t, Config_learnLostDevice(&next, first), "expected the word taken")
	testing.expect(t, !Config_learnLostDevice(&next, first), "expected nothing new in it")
	testing.expect(t, Config_learnLostDevice(&next, later), "expected the later one taken")
	testing.expect(t, !Config_learnLostDevice(&next, first), "expected the first one too late")
	// An entry that this account did not sign is none, and is gone with the next word.
	append(&next.lost_devices, lostDeviceToHex(forged), strings.clone("nonsense"))
	known := Config_lostDevices(next)
	defer delete(known)
	testing.expect(t, len(known) == 1 && known[0] == later, "expected the later word alone")

	// It is in the clone of the config, and goes the way of all that is about devices.
	clone := Config_clone(next)
	defer Config_deinit(&clone)
	testing.expect(
		t,
		slice.equal(clone.lost_devices[:], next.lost_devices[:]),
		"expected the words in the clone",
	)
	testing.expect(t, State_changeDevices(&state, &next), "expected the config taken")
	word, isLost := State_lostDevice(&state, laptop.key)
	testing.expect(t, isLost && word == later, "expected the computer known as lost")
	_, isLost = State_lostDevice(&state, account.first.key)
	testing.expect(t, !isLost, "expected the other one not lost")
}

// The names that a lost computer gave are gone, from the day on that the user named. The lost one
// itself keeps the name by which the user has just picked it.
@(test)
testNamesByALostComputerAreTakenBack :: proc(t: ^testing.T) {
	for since in ([?]u64{0, 10 * DAY}) {
		state, account := firstComputer()
		defer State_deinit(&state)
		laptop := TestDeviceAccount_add(&account, 2_000)
		phone := TestDeviceAccount_add(&account, 2_001)
		tablet := TestDeviceAccount_add(&account, 2_002)
		watch := TestDeviceAccount_add(&account, 2_003)
		learn(&state, TestDeviceAccount_list(account, 2_003))
		tell :: proc(state: ^State, of, by: TestDevice, name: string, at: u64) {
			Config_learnDeviceName(&state.config, of.key, by.key, name, at * 1_000, at * 1_000)
		}
		tell(&state, laptop, laptop, "Laptop", 20 * DAY)
		tell(&state, phone, laptop, "Old phone", 9 * DAY)
		tell(&state, tablet, laptop, "False tablet", 10 * DAY)
		tell(&state, watch, tablet, "Watch", 11 * DAY)

		next := Config_clone(state.config)
		defer Config_deinit(&next)
		err := Config_removeLostDevice(&next, laptop.key, since, 30 * DAY * 1_000)
		testing.expect_value(t, err, common.DeviceListError.None)
		testing.expect_value(t, Config_deviceName(next, laptop.key), "Laptop")
		testing.expect_value(t, Config_deviceName(next, phone.key), since == 0 ? "" : "Old phone")
		testing.expect_value(t, Config_deviceName(next, tablet.key), "")
		testing.expect_value(t, Config_deviceName(next, watch.key), "Watch")

		// Named like one that is left, it does not keep that: nobody could tell them apart.
		tell(&state, laptop, laptop, "Watch", 21 * DAY)
		other := Config_clone(state.config)
		defer Config_deinit(&other)
		Config_removeLostDevice(&other, laptop.key, since, 30 * DAY * 1_000)
		testing.expect_value(t, Config_deviceName(other, laptop.key), "")
	}
}

@(private = "file")
Taken :: struct {
	verified, vouched: bool, // what is left
	isThere:           bool,
	mark, key:         bool, // what the user reads
}

// Every way in which a lost computer can have had a part in a contact's pin.
@(test)
testWhatALostComputerSaidOfContactsIsTakenBack :: proc(t: ^testing.T) {
	account := testDeviceAccount(OWN_TEST_ALICE)
	laptop, phone := TestDeviceAccount_add(&account, 2_000), TestDeviceAccount_add(&account, 2_001)
	accountKey := TestDeviceAccount_key(account)
	known := common.KnownDeviceLists_init(accountKey)
	defer common.KnownDeviceLists_deinit(&known)
	common.KnownDeviceLists_learn(&known, TestDeviceAccount_list(account, 2_001))

	Case :: struct {
		what:     string,
		verified: bool, // compared here
		hasKeys:  bool, // the server has shown a bundle
		sources:  []KeyPinSource,
		// Without a day, and with one that lies between 100 and 200.
		always:   Taken,
		since:    Taken,
	}
	via :: proc(
		device: TestDevice,
		vouchedAt, verifiedAt: i64,
		via: ..TestDevice,
	) -> KeyPinSource {
		source := KeyPinSource {
			deviceKey  = device.key,
			vouchedAt  = vouchedAt,
			verifiedAt = verifiedAt,
			viaCount   = len(via),
		}
		for other, index in via {
			source.via[index] = other.key
		}
		return source
	}
	untouched := Taken{true, false, true, false, false}
	cases := [?]Case {
		{"compared here", true, true, {via(laptop, 0, 200)}, untouched, untouched},
		{
			"the laptop's mark",
			false,
			true,
			{via(laptop, 0, 200)},
			{false, false, true, true, false},
			{false, false, true, true, false},
		},
		{
			"the laptop's mark from before",
			false,
			true,
			{via(laptop, 0, 100)},
			{false, false, true, true, false},
			untouched,
		},
		{
			"the laptop's mark through the phone",
			false,
			true,
			{via(phone, 0, 200, laptop)},
			{false, false, true, true, false},
			{false, false, true, true, false},
		},
		{
			"the phone's own mark too",
			false,
			true,
			{via(laptop, 0, 200), via(phone, 0, 200)},
			untouched,
			untouched,
		},
		{
			"its key, never seen on the server",
			false,
			false,
			{via(laptop, 200, 200)},
			{false, false, false, true, false},
			{false, false, false, true, false},
		},
		{
			"its key without a mark, never seen on the server",
			false,
			false,
			{via(laptop, 200, 0)},
			{},
			{},
		},
		{
			"its key, which the server gave out",
			false,
			true,
			{via(laptop, 200, 0)},
			{false, false, true, false, true},
			{false, false, true, false, true},
		},
		{
			"its key from before and its mark from after",
			false,
			true,
			{via(laptop, 100, 200)},
			{false, false, true, true, true},
			{false, true, true, true, false},
		},
		{
			"its key, which the phone has itself",
			false,
			true,
			{via(laptop, 200, 0), via(phone, 200, 0)},
			{false, true, true, false, false},
			{false, true, true, false, false},
		},
		{
			"the phone's key and the laptop's mark",
			false,
			true,
			{via(phone, 200, 0), via(laptop, 0, 200)},
			{false, true, true, true, false},
			{false, true, true, true, false},
		},
	}
	for test in cases {
		for since in ([?]u64{0, 150}) {
			expected := since == 0 ? test.always : test.since
			contact := ownTestContact(OWN_TEST_BOB)
			store := KeyStore {
				loaded   = true,
				writable = true,
			}
			defer KeyStore_deinit(&store)
			pin := KeyPin_init(OWN_TEST_BOB, TestDeviceAccount_key(contact), 50)
			pin.verified = test.verified
			append(&pin.sources, ..test.sources)
			if test.hasKeys {
				append(&pin.bundles, KeyPinBundle{})
			}
			KeyStore_setPin(&store, pin)
			lost := lostWord(account, laptop.key, since, 300_000)
			what := fmt.tprintf("%s, since %d", test.what, since)
			testing.expect(t, KeyStore_takeBack(&store, &known, {lost}, 301), what)
			testing.expect(t, !KeyStore_takeBack(&store, &known, {lost}, 302), what)
			left, isThere := KeyStore_pin(&store, OWN_TEST_BOB)
			got := Taken {
				isThere = isThere,
			}
			if isThere {
				got.verified, got.vouched = KeyPin_isVerified(left^), KeyPin_isVouched(left^)
				testing.expectf(
					t,
					(left.restoredFrom != 0) == expected.key,
					"%s: expected a pin that only the laptop knew not confirmed",
					what,
				)
			}
			if entry := KeyStore_takenBackOf(&store, OWN_TEST_BOB); entry != nil {
				got.mark, got.key = entry.mark, entry.key
				testing.expect(t, entry.deviceKey == laptop.key && entry.at == 301, what)
			}
			testing.expectf(t, got == expected, "%s: expected %v, got %v", what, expected, got)
		}
	}
	free_all(context.temp_allocator)
}

// The user reads that numbers have to be compared again until they are, or until it is put away.
@(test)
testWhatWasTakenBackIsSettled :: proc(t: ^testing.T) {
	account := testDeviceAccount(OWN_TEST_ALICE)
	laptop, phone := TestDeviceAccount_add(&account, 2_000), TestDeviceAccount_add(&account, 2_001)
	store := KeyStore {
		loaded = true,
	}
	defer KeyStore_deinit(&store)
	for userID in 11 ..= 14 {
		pin := KeyPin_init(userID, TestDeviceAccount_key(ownTestContact(userID)), 50)
		pin.restoredFrom = 60
		KeyStore_setPin(&store, pin)
		append(&store.takenBack, KeyStoreTakenBack{userID, laptop.key, 70, true, true})
	}
	testing.expect(t, !KeyStore_settleTakenBack(&store), "expected nothing settled yet")

	first, _ := KeyStore_pin(&store, 11)
	first.verified = true
	second, _ := KeyStore_pin(&store, 12)
	append(&second.sources, KeyPinSource{deviceKey = phone.key, verifiedAt = 80})
	third, _ := KeyStore_pin(&store, 13)
	third.restoredFrom = 0 // the phone knows the key itself
	testing.expect(t, KeyStore_settleTakenBack(&store), "expected three settled")
	testing.expect(
		t,
		KeyStore_takenBackOf(&store, 11) == nil &&
		KeyStore_takenBackOf(&store, 12) == nil &&
		first.restoredFrom == 0 &&
		second.restoredFrom == 0,
		"expected compared numbers to end it",
	)
	mark := KeyStore_takenBackOf(&store, 13)
	testing.expect(t, mark != nil && mark.mark && !mark.key, "expected the mark still missing")

	testing.expect(t, KeyStore_putAwayTakenBack(&store), "expected the marks put away")
	testing.expect(
		t,
		len(store.takenBack) == 1 &&
		store.takenBack[0].userID == 14 &&
		store.takenBack[0].key &&
		!store.takenBack[0].mark,
		"expected what the dialog says of the key to stay",
	)
}

// An answer counts by when it was given, whoever tells it and in whatever order.
@(test)
testTheLaterAnswerCounts :: proc(t: ^testing.T) {
	account := testDeviceAccount(OWN_TEST_ALICE)
	laptop, phone := TestDeviceAccount_add(&account, 2_000), TestDeviceAccount_add(&account, 2_001)
	answer :: proc(
		stays: bool,
		at: u64,
		toldBy := common.DevicePublicKeyBytes{},
	) -> KeyStoreLostAnswer {
		return {answer = {5, 9, {.LetIn}, stays, at}, toldBy = toldBy, toldAt = 400}
	}
	store: KeyStore
	defer KeyStore_deinit(&store)
	hear :: proc(store: ^KeyStore, lost: TestDevice, answer: KeyStoreLostAnswer) -> bool {
		answer := answer
		answer.deviceKey = lost.key
		return KeyStore_hearLostAnswer(store, answer)
	}
	testing.expect(t, hear(&store, laptop, answer(true, 100)), "expected the answer")
	testing.expect(t, !hear(&store, laptop, answer(false, 99, phone.key)), "expected it too old")
	testing.expect(t, hear(&store, laptop, answer(false, 100, phone.key)), "expected the safe one")
	testing.expect(t, !hear(&store, laptop, answer(true, 100)), "expected it to stay")
	testing.expect(t, hear(&store, laptop, answer(true, 101)), "expected the later one")
	testing.expect(t, hear(&store, phone, answer(false, 1)), "expected another computer's apart")
	testing.expect_value(t, len(store.lostAnswers), 2)
	bad := answer(true, 200)
	bad.deeds = {}
	testing.expect(t, !hear(&store, laptop, bad), "expected no answer to nothing")

	// The phone is lost in its turn: what it answered is no answer.
	hear(&store, laptop, answer(false, 500, phone.key))
	known := common.KnownDeviceLists_init(TestDeviceAccount_key(account))
	defer common.KnownDeviceLists_deinit(&known)
	common.KnownDeviceLists_learn(&known, TestDeviceAccount_list(account, 2_001))
	KeyStore_takeBack(&store, &known, {lostWord(account, phone.key, 0, 600_000)}, 601)
	_, found := KeyStore_lostAnswer(store, laptop.key, 5, 9)
	testing.expect(t, !found, "expected the lost phone's answer gone")
	_, found = KeyStore_lostAnswer(store, phone.key, 5, 9)
	testing.expect(t, found, "expected the user's own answer about the phone")

	// The tablet is stolen too, and has filled the list with answers. What the user says here goes
	// in all the same, and nothing of another computer's.
	for len(store.lostAnswers) < LOST_ANSWERS_MAX {
		told := answer(true, 1, laptop.key)
		told.roomID, told.deviceKey = 100 + len(store.lostAnswers), phone.key
		append(&store.lostAnswers, told)
	}
	testing.expect(t, !hear(&store, laptop, answer(true, 900, phone.key)), "expected no room")
	testing.expect(t, hear(&store, laptop, answer(false, 900)), "expected the user's own answer")
	testing.expect_value(t, len(store.lostAnswers), LOST_ANSWERS_MAX)
	_, found = KeyStore_lostAnswer(store, phone.key, 5, 9)
	testing.expect(t, found, "expected the user's other answer still there")
	free_all(context.temp_allocator)
}

// All of it is in the file, and a damaged entry makes the store one that is only read.
@(test)
testKeyStoreFormat13HasLostComputers :: proc(t: ^testing.T) {
	account := testDeviceAccount(OWN_TEST_ALICE)
	laptop, phone := TestDeviceAccount_add(&account, 2_000), TestDeviceAccount_add(&account, 2_001)
	_, serverKey, _ := common.generateIdentityKeyPair()
	store := KeyStore {
		loaded          = true,
		writable        = true,
		serverPublicKey = serverKey,
	}
	defer KeyStore_deinit(&store)
	append(&store.lostDevices, lostWord(account, laptop.key, 5, 9_000))
	append(&store.takenBack, KeyStoreTakenBack{9, laptop.key, 11, true, false})
	append(&store.takenBack, KeyStoreTakenBack{10, laptop.key, 12, false, true})
	append(
		&store.lostAnswers,
		KeyStoreLostAnswer{laptop.key, {5, 9, {.LetIn, .MadeManager}, false, 77}, {}, 0},
		KeyStoreLostAnswer{laptop.key, {5, 0, {.SetAccess}, true, 78}, phone.key, 13},
	)
	data, encoded := keyStoreEncode(store)
	defer delete(data)
	testing.expect(t, encoded, "expected the store to encode")
	again := keyStoreParse(data, serverKey)
	defer KeyStore_deinit(&again)
	testing.expectf(t, again.writable, "expected a writable store, got %q", again.loadError)
	testing.expect(
		t,
		slice.equal(again.lostDevices[:], store.lostDevices[:]) &&
		slice.equal(again.takenBack[:], store.takenBack[:]) &&
		slice.equal(again.lostAnswers[:], store.lostAnswers[:]),
		"expected the same after a restart",
	)
	for change in ([?][2]string{{`"did": 3`, `"did": 32`}, {`"user_id": 10`, `"user_id": 0`}}) {
		text, wasThere := strings.replace(
			string(data),
			change[0],
			change[1],
			1,
			context.temp_allocator,
		)
		testing.expectf(t, wasThere, "expected %s in the file", change[0])
		damaged := keyStoreParse(transmute([]u8)text, serverKey)
		defer KeyStore_deinit(&damaged)
		testing.expectf(t, !damaged.writable, "expected %s to be damage", change[1])
	}
	free_all(context.temp_allocator)
}

// ── Between the account's computers ──────────────────────────────

// The user calls one of the computers lost on another one, as State_removeLostDevice does it, and
// the server passes the list on.
@(private = "file")
loseOn :: proc(net: ^OwnTestNet, on, computer: ^OwnTestComputer, since: u64 = 0) {
	assert(
		State_removeLostDevice(&on.state, computer.device.key, since) == .Done,
		"expected the computer removed",
	)
	lists := Config_deviceListBytes(on.state.config)
	assert(len(lists) == 1, "expected one list")
	net.list = slice.clone(lists[0], context.temp_allocator)
	clear(&net.account.devices)
	append(&net.account.devices, ..State_ownDeviceLists(&on.state).devices[:])
	for server in computer.online {
		OwnTestComputer_disconnect(net, computer, server)
	}
	OwnTestNet_tellKeys(net, .A)
}

@(private = "file")
bobOn :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) -> (verified, takenBack: bool) {
	pin := OwnTestComputer_pin(net, computer, .A, OWN_TEST_BOB)
	assert(pin != nil, "expected a pin")
	e2ee := State_e2eeOfServerKey(&computer.state, net.serverKeys[.A])
	entry := KeyStore_takenBackOf(&e2ee.store, OWN_TEST_BOB)
	return KeyPin_isVerified(pin^), entry != nil && entry.mark
}

// The stolen laptop marks bob as verified, and all the others take that over. Once the user has
// called it lost on the desktop, the mark is gone on each of them, also on the tablet that was off
// all the while, and also from what the phone had passed on before it knew.
@(test)
testAStolenComputersMarksAreGoneEverywhere :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone", withFiles = true)
	tablet := OwnTestNet_add(&net, "tablet", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	others := [?]^OwnTestComputer{desktop, phone, tablet}
	for computer in others {
		OwnTestComputer_meet(&net, computer, .A, bob)
	}
	OwnTestComputer_meet(&net, laptop, .A, bob)
	OwnTestComputer_disconnect(&net, tablet, .A)
	assert(
		State_e2eeMarkVerified(&laptop.state, ownTestServerIDs[.A], OWN_TEST_BOB),
		"expected the laptop to mark bob",
	)
	OwnTestNet_run(&net, 60_000)
	for computer in others[:2] {
		verified, _ := bobOn(&net, computer)
		assert(verified, "expected the mark taken over")
	}
	// What the phone says of it is on its way to the tablet.
	contact := common.OwnContact {
		serverIdentityPublicKey = net.serverKeys[.A],
		userID                  = OWN_TEST_BOB,
		accountKey              = TestDeviceAccount_key(bob),
		flags                   = {.Verified},
		viaCount                = 1,
	}
	contact.via[0] = laptop.device.key
	late := OwnTestNet_say(&net, phone, .A, {ownTestContactItem(contact)})
	late.to, late.envelope = tablet.device.key, slice.clone(late.envelope)

	loseOn(&net, desktop, laptop)
	OwnTestNet_run(&net, 60_000)
	for computer in others[:2] {
		verified, takenBack := bobOn(&net, computer)
		assert(!verified && takenBack, fmt.tprintf("expected no mark on the %s", computer.name))
		_, isLost := State_lostDevice(&computer.state, laptop.device.key)
		assert(isLost, "expected the word on every computer")
	}
	assert(
		len(net.mail) > 0 && OwnTestNet_waiting(&net, laptop) == 0,
		"expected nothing sent to the lost one",
	)

	// The tablet comes back, and the server hands it the old message last.
	OwnTestComputer_connect(&net, tablet, .A)
	OwnTestNet_run(&net, 60_000)
	append(&net.mail, late)
	OwnTestNet_handOut(&net, tablet, .A, {late})
	OwnTestNet_run(&net, 60_000)
	verified, _ := bobOn(&net, tablet)
	assert(!verified, "expected the mark not taken from what the phone had said before")
	assert(OwnTestNet_waiting(&net, tablet) == 0, "expected the message confirmed")

	// It stays so after a restart, and the user can compare the numbers again.
	OwnTestComputer_restart(&net, desktop)
	OwnTestComputer_meet(&net, desktop, .A, bob)
	verified, _ = bobOn(&net, desktop)
	assert(!verified, "expected no mark after a restart")
	assert(
		State_e2eeMarkVerified(&desktop.state, ownTestServerIDs[.A], OWN_TEST_BOB),
		"expected bob compared again",
	)
	OwnTestNet_run(&net, 60_000)
	for computer in others {
		isVerified, takenBack := bobOn(&net, computer)
		assert(
			isVerified && !takenBack,
			fmt.tprintf("expected the desktop's mark on the %s", computer.name),
		)
	}
}

// The answers about rooms reach the others, whatever the lost computer says about itself. Those of
// a computer that is lost later are gone.
@(test)
testAnswersReachTheOthers :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	storeOf :: proc(net: ^OwnTestNet, computer: ^OwnTestComputer) -> ^KeyStore {
		return &State_e2eeOfServerKey(&computer.state, net.serverKeys[.A]).store
	}
	itemOf :: proc(
		net: ^OwnTestNet,
		lost: common.LostDevice,
		answers: ..common.LostAnswer,
	) -> common.OwnItem {
		buffer := make([]u8, OWN_TOLD_MAX_BYTES, context.temp_allocator)
		content, told := common.encodeLostAnswers(lost, net.serverKeys[.A], answers, buffer)
		assert(told == len(answers), "expected the answers to fit")
		return {.RemovedDeviceAnswers, content}
	}
	stays := common.LostAnswer{5, 9, {.LetIn}, true, 1_000}

	// The laptop answers for itself while it is still on the list, without the account's word.
	forged, _ := common.signLostDevice(laptop.device.privateKey, laptop.device.key, 0, 1_000)
	letter := OwnTestNet_say(&net, laptop, .A, {itemOf(&net, forged, stays)})
	letter.to, letter.envelope = phone.device.key, slice.clone(letter.envelope)
	append(&net.mail, letter)
	OwnTestNet_handOut(&net, phone, .A, {letter})
	OwnTestNet_run(&net, 1_000)
	assert(
		len(storeOf(&net, phone).lostAnswers) == 0 && len(phone.state.config.lost_devices) == 0,
		"expected nothing from the laptop about itself",
	)

	// The same with the user's own word, which it may have got hold of. It was sent before the
	// removal, and the server hands it out after that.
	word := lostWord(net.account, laptop.device.key, 0, 1_000)
	letter = OwnTestNet_say(&net, laptop, .A, {itemOf(&net, word, stays)})
	letter.to, letter.envelope = phone.device.key, slice.clone(letter.envelope)
	loseOn(&net, desktop, laptop)
	OwnTestNet_run(&net, 60_000)
	append(&net.mail, letter)
	OwnTestNet_handOut(&net, phone, .A, {letter})
	OwnTestNet_run(&net, 1_000)
	assert(len(storeOf(&net, phone).lostAnswers) == 0, "expected no answer by the lost computer")

	// Four hundred answers do not fit into one item.
	store := storeOf(&net, desktop)
	for userID in 100 ..< 500 {
		answer := common.LostAnswer{5, userID, {.LetIn}, userID % 2 == 0, 2_000}
		KeyStore_hearLostAnswer(store, {deviceKey = laptop.device.key, answer = answer})
	}
	desktop.state.ownMessages.knowsLost = false
	OwnTestNet_run(&net, 60_000)
	heard := storeOf(&net, phone).lostAnswers
	assert(len(heard) == 400, fmt.tprintf("expected all answers there, got %d", len(heard)))
	for answer in heard {
		assert(
			answer.toldBy == desktop.device.key &&
			answer.toldAt > 0 &&
			answer.deviceKey == laptop.device.key &&
			answer.stays == (answer.userID % 2 == 0),
			"expected the answer as it was given",
		)
	}
	// They are the desktop's to tell. The phone keeps them over a restart, and has none of its own.
	OwnTestComputer_restart(&net, phone)
	OwnTestNet_run(&net, 60_000)
	assert(len(storeOf(&net, phone).lostAnswers) == 400, "expected them on the disk")
	items := 0
	for told in phone.state.ownMessages.told {
		items += int(told.kind == .RemovedDeviceAnswers)
	}
	assert(items == 1, fmt.tprintf("expected the word alone told by the phone, got %d", items))
}
