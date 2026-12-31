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
	TestDeviceAccount_remove(&account, laptop, 2_500)
	learn(&state, TestDeviceAccount_list(account, 2_500))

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

// An answer counts by when it was given, whoever tells it and in whatever order. What the user says
// here counts whatever there was before.
@(test)
testTheLaterAnswerCounts :: proc(t: ^testing.T) {
	account := testDeviceAccount(OWN_TEST_ALICE)
	laptop, phone := TestDeviceAccount_add(&account, 2_000), TestDeviceAccount_add(&account, 2_001)
	NOW :: 1_000_000
	HOUR :: 60 * 60 * 1_000
	store: KeyStore
	defer KeyStore_deinit(&store)
	hear :: proc(
		store: ^KeyStore,
		lost: TestDevice,
		stays: bool,
		at: u64,
		toldBy: common.DevicePublicKeyBytes,
		heardAt: u64,
	) -> bool {
		answer := common.LostAnswer{5, 9, {.LetIn}, stays, at}
		return KeyStore_hearLostAnswer(store, {lost.key, answer, toldBy, heardAt})
	}
	give :: proc(store: ^KeyStore, lost: TestDevice, stays: bool, now: u64) -> u64 {
		KeyStore_giveLostAnswer(store, lost.key, {5, 9, {.LetIn}, stays, 0}, now)
		answer, found := KeyStore_lostAnswer(store^, lost.key, 5, 9)
		assert(
			found && answer.toldBy == {} && answer.stays == stays && answer.heardAt == now,
			"expected what the user just said to count",
		)
		return answer.answeredAt
	}
	expect :: proc(
		t: ^testing.T,
		store: KeyStore,
		lost: TestDevice,
		stays: bool,
		toldBy: common.DevicePublicKeyBytes,
		loc := #caller_location,
	) {
		answer, found := KeyStore_lostAnswer(store, lost.key, 5, 9)
		testing.expect(t, found && answer.stays == stays && answer.toldBy == toldBy, loc = loc)
	}
	desktop := common.DevicePublicKeyBytes{} // this one
	tablet := common.DevicePublicKeyBytes{0 = 7}

	testing.expect_value(t, give(&store, laptop, true, NOW), u64(NOW))
	hear(&store, laptop, false, NOW - 1, phone.key, NOW + 10)
	expect(t, store, laptop, true, desktop)
	hear(&store, laptop, false, NOW, phone.key, NOW + 10)
	expect(t, store, laptop, false, phone.key) // the safe one of two
	hear(&store, laptop, true, NOW + 5, tablet, NOW + 10)
	expect(t, store, laptop, true, tablet)
	testing.expect(
		t,
		!hear(&store, laptop, false, NOW - 1, phone.key, NOW + 20),
		"expected an old message of the phone's to change nothing",
	)
	testing.expect(t, hear(&store, phone, false, 1, tablet, NOW), "expected that one apart")
	testing.expect_value(t, len(store.lostAnswers), 4)
	bad := KeyStoreLostAnswer{laptop.key, {5, 9, {}, true, NOW + 30}, tablet, NOW + 30}
	testing.expect(t, !KeyStore_hearLostAnswer(&store, bad), "expected no answer to nothing")

	// The phone's clock is an hour ahead. What the user changes here is later for the phone too,
	// and an old message of it that the server hands out again is not.
	hear(&store, laptop, false, NOW + HOUR, phone.key, NOW + 40)
	expect(t, store, laptop, false, phone.key)
	testing.expect_value(t, give(&store, laptop, true, NOW + 50), u64(NOW + HOUR + 1))
	hear(&store, laptop, false, NOW + HOUR, phone.key, NOW + 2 * HOUR)
	expect(t, store, laptop, true, desktop)

	// The phone is in a thief's hands, and nobody has missed it. It says something that is to
	// outrank everything. It is no later than when it came, and what the user says next counts
	// here and on the others, also when this computer's clock was put back.
	THEN :: NOW + 3 * HOUR
	hear(&store, laptop, false, common.LOST_ANSWER_AT_MAX, phone.key, THEN)
	expect(t, store, laptop, false, phone.key)
	hear(&store, laptop, true, THEN + 1, tablet, THEN + 2)
	expect(t, store, laptop, true, tablet)
	testing.expect_value(t, give(&store, laptop, true, THEN - 5), u64(THEN + 2))
	testing.expect_value(t, give(&store, laptop, false, THEN + 5), u64(THEN + 5))

	// The phone is lost in its turn. Its answers are none, and what it had outranked counts again.
	hear(&store, laptop, true, common.LOST_ANSWER_AT_MAX, tablet, THEN + 6)
	hear(&store, phone, true, 2, tablet, NOW)
	hear(&store, laptop, true, THEN + 20, phone.key, THEN + 20)
	KeyStore_giveLostAnswer(&store, phone.key, {5, 9, {.LetIn}, true, 0}, NOW)
	known := common.KnownDeviceLists_init(TestDeviceAccount_key(account))
	defer common.KnownDeviceLists_deinit(&known)
	common.KnownDeviceLists_learn(&known, TestDeviceAccount_list(account, 2_001))
	KeyStore_takeBack(&store, &known, {lostWord(account, phone.key, 0, 600_000)}, 601)
	expect(t, store, laptop, true, tablet)
	expect(t, store, phone, true, desktop)
	free_all(context.temp_allocator)
}

// The phone's clock is two minutes ahead. The user says "Take out" there and then "May stay" on the
// tablet, and this computer hears both when it starts, in one millisecond. The later one counts, in
// whatever order they come. A date that no clock can have wins nothing by that.
@(test)
testOfTwoAnswersHeardAtOnceTheLaterCounts :: proc(t: ^testing.T) {
	laptop := common.DevicePublicKeyBytes{0 = 7}
	phone, tablet := common.DevicePublicKeyBytes{0 = 8}, common.DevicePublicKeyBytes{0 = 9}
	NOW :: 1_000_000_000
	MINUTE :: 60 * 1_000
	DAY :: 24 * 60 * MINUTE
	Case :: struct {
		what:        string,
		phoneAt:     u64,
		phoneStays:  bool,
		tabletAt:    u64,
		tabletStays: bool,
		expected:    common.DevicePublicKeyBytes,
	}
	for entry in ([]Case {
			{"both ahead", NOW + 2 * MINUTE, false, NOW + 2 * MINUTE + 1, true, tablet},
			{"the other way round", NOW + 2 * MINUTE, true, NOW + 2 * MINUTE + 1, false, tablet},
			{"at once: the safe one", NOW + MINUTE, false, NOW + MINUTE, true, phone},
			{"a year ahead", NOW + 365 * DAY, true, NOW + MINUTE, false, tablet},
			{"as far as there are dates", common.LOST_ANSWER_AT_MAX, true, NOW, false, tablet},
			{"just too far", NOW + DAY + 1, true, NOW + 1, false, tablet},
			{"just not", NOW + DAY, true, NOW + 1, false, phone},
			{"both a year ahead", NOW + 366 * DAY, true, NOW + 365 * DAY, false, tablet},
		}) {
		for isTurned in ([2]bool{false, true}) {
			store: KeyStore
			defer KeyStore_deinit(&store)
			answers := [2]KeyStoreLostAnswer {
				{laptop, {5, 9, {.LetIn}, entry.phoneStays, entry.phoneAt}, phone, NOW},
				{laptop, {5, 9, {.LetIn}, entry.tabletStays, entry.tabletAt}, tablet, NOW},
			}
			for index in 0 ..< len(answers) {
				KeyStore_hearLostAnswer(&store, answers[isTurned ? 1 - index : index])
			}
			answer, _ := KeyStore_lostAnswer(store, laptop, 5, 9)
			testing.expect(t, answer.toldBy == entry.expected, entry.what)
		}
	}
	free_all(context.temp_allocator)
}

// The tablet is stolen too, and has filled the list with answers. What the user says here goes in
// all the same, and nothing of another computer's.
@(test)
testAnswersOfTheUsersOwnHaveRoom :: proc(t: ^testing.T) {
	tablet, laptop := common.DevicePublicKeyBytes{0 = 7}, common.DevicePublicKeyBytes{0 = 8}
	store: KeyStore
	defer KeyStore_deinit(&store)
	KeyStore_giveLostAnswer(&store, laptop, {4, 9, {.LetIn}, true, 0}, 100)
	for len(store.lostAnswers) < LOST_ANSWERS_MAX {
		answer := common.LostAnswer{100 + len(store.lostAnswers), 9, {.LetIn}, true, 1}
		append(&store.lostAnswers, KeyStoreLostAnswer{laptop, answer, tablet, 400})
	}
	more := KeyStoreLostAnswer{laptop, {5, 9, {.LetIn}, true, 900}, tablet, 900}
	testing.expect(t, !KeyStore_hearLostAnswer(&store, more), "expected no room")
	KeyStore_giveLostAnswer(&store, laptop, {5, 9, {.LetIn}, false, 0}, 900)
	testing.expect_value(t, len(store.lostAnswers), LOST_ANSWERS_MAX)
	for roomID in 4 ..= 5 {
		answer, found := KeyStore_lostAnswer(store, laptop, roomID, 9)
		testing.expect(t, found && answer.toldBy == {}, "expected the user's own answers there")
	}
	free_all(context.temp_allocator)
}

// The tablet is stolen, nobody has missed it, and it sends more answers than there are people. The
// phone's still go in, and the tablet can change those that it gave.
@(test)
testOneComputerDoesNotTakeAllThePlaces :: proc(t: ^testing.T) {
	phone, tablet := common.DevicePublicKeyBytes{0 = 6}, common.DevicePublicKeyBytes{0 = 7}
	laptop := common.DevicePublicKeyBytes{0 = 8}
	store: KeyStore
	defer KeyStore_deinit(&store)
	for index in 0 ..= LOST_ANSWERS_OF_ONE_MAX {
		answer := common.LostAnswer{100 + index, 9, {.LetIn}, true, 1}
		isNew := KeyStore_hearLostAnswer(&store, {laptop, answer, tablet, 400})
		testing.expect_value(t, isNew, index < LOST_ANSWERS_OF_ONE_MAX)
	}
	changed := KeyStoreLostAnswer{laptop, {100, 9, {.LetIn}, false, 2}, tablet, 500}
	testing.expect(t, KeyStore_hearLostAnswer(&store, changed), "expected its own changed")
	honest := KeyStoreLostAnswer{laptop, {5, 9, {.LetIn}, false, 300}, phone, 500}
	testing.expect(t, KeyStore_hearLostAnswer(&store, honest), "expected room for the phone's")
	_, found := KeyStore_lostAnswer(store, laptop, 5, 9)
	testing.expect(t, found, "expected the phone's answer there")
	free_all(context.temp_allocator)
}

// What was changed on another computer since is told by that one, and a store that came with a file
// has the answers as the word of whoever wrote it, never from later than now.
@(test)
testWhoseAnswersTheyAre :: proc(t: ^testing.T) {
	tablet, laptop := common.DevicePublicKeyBytes{0 = 7}, common.DevicePublicKeyBytes{0 = 8}
	store: KeyStore
	defer KeyStore_deinit(&store)
	for userID in 1 ..= 3 {
		KeyStore_giveLostAnswer(&store, laptop, {5, userID, {.LetIn}, true, 0}, 1_000)
	}
	changed := KeyStoreLostAnswer{laptop, {5, 2, {.LetIn}, false, 1_500}, tablet, 9_000}
	KeyStore_hearLostAnswer(&store, changed)
	told := KeyStore_lostAnswersToTell(store, laptop)
	testing.expect(
		t,
		len(told) == 2 && told[0].userID == 1 && told[1].userID == 3,
		"expected those told that were given here and count",
	)

	testing.expect(t, KeyStore_answersCameFrom(&store, tablet, 2, 5_000), "expected them moved")
	testing.expect_value(t, len(store.lostAnswers), 3)
	for answer in store.lostAnswers {
		testing.expect_value(t, answer.toldBy, tablet)
		testing.expect_value(t, answer.heardAt, answer.userID == 2 ? 5_000 : 2_999)
		testing.expect_value(t, answer.stays, answer.userID != 2)
	}
	testing.expect(t, !KeyStore_answersCameFrom(&store, tablet, 2, 5_000), "expected no more")
	testing.expect(t, KeyStore_answersAreOwn(&store, tablet), "expected them this one's own")
	testing.expect_value(t, len(KeyStore_lostAnswersToTell(store, laptop)), 3)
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
		KeyStoreLostAnswer{laptop.key, {5, 9, {.LetIn, .MadeManager}, false, 77}, {}, 78},
		KeyStoreLostAnswer{laptop.key, {5, 0, {.SetAccess}, true, 78}, phone.key, 1_300},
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

// The server hands the phone the word that the laptop was lost and keeps back the list that removes
// it. The laptop is still a computer of the account then, and what it said stands, also over a
// restart. With the list the word counts. A word about the phone itself is none at all.
@(test)
testAWordCountsOnceItsComputerIsOffTheList :: proc(t: ^testing.T) {
	net: OwnTestNet
	OwnTestNet_begin(t, &net)
	defer OwnTestNet_end(&net)
	desktop := OwnTestNet_add(&net, "desktop", withFiles = true)
	laptop := OwnTestNet_add(&net, "laptop")
	phone := OwnTestNet_add(&net, "phone", withFiles = true)
	OwnTestNet_run(&net, 60_000)
	bob := ownTestContact(OWN_TEST_BOB)
	for computer in ([?]^OwnTestComputer{desktop, laptop, phone}) {
		OwnTestComputer_meet(&net, computer, .A, bob)
	}
	State_e2eeMarkVerified(&laptop.state, ownTestServerIDs[.A], OWN_TEST_BOB)
	State_nameDevice(&laptop.state, desktop.device.key, "Tower")
	OwnTestNet_run(&net, 60_000)
	stands :: proc(net: ^OwnTestNet, phone, desktop, laptop: ^OwnTestComputer, stands: bool) {
		verified, takenBack := bobOn(net, phone)
		_, isLost := State_lostDevice(&phone.state, laptop.device.key)
		name := Config_deviceName(phone.state.config, desktop.device.key)
		assert(
			verified == stands && takenBack == !stands && isLost == !stands,
			fmt.tprintf("expected %v, got %v %v %v", stands, verified, takenBack, isLost),
		)
		assert((name == "Tower") == stands, name)
	}
	stands(&net, phone, desktop, laptop, true)

	hear :: proc(net: ^OwnTestNet, from, to: ^OwnTestComputer, lost: ^OwnTestComputer) {
		buffer: [OWN_TOLD_MAX_BYTES]u8
		word := lostWord(net.account, lost.device.key, 0, 1_000)
		content, _ := common.encodeLostAnswers(word, {}, nil, buffer[:])
		letter := OwnTestNet_say(net, from, .A, {{.RemovedDeviceAnswers, content}})
		letter.to, letter.envelope = to.device.key, slice.clone(letter.envelope)
		append(&net.mail, letter)
		OwnTestNet_handOut(net, to, .A, {letter})
		OwnTestNet_run(net, 60_000)
		assert(OwnTestNet_waiting(net, to) == 0, "expected the message confirmed")
	}
	hear(&net, desktop, phone, phone)
	assert(len(phone.state.config.lost_devices) == 0, "expected nothing about the phone itself")
	hear(&net, desktop, phone, laptop)
	stands(&net, phone, desktop, laptop, true)
	assert(len(desktop.state.config.lost_devices) == 0, "expected the word not passed on")
	OwnTestComputer_restart(&net, phone)
	stands(&net, phone, desktop, laptop, true)

	lists := slice.clone(phone.state.config.device_lists[:], context.temp_allocator)
	account := net.account
	account.devices = slice.clone_to_dynamic(net.account.devices[:], context.temp_allocator)
	TestDeviceAccount_remove(&account, laptop.device, deviceNow())
	list := TestDeviceAccount_list(account, deviceNow())
	assert(State_keepOwnLists(&phone.state, {list}), "expected the list kept")
	assert(!slice.equal(phone.state.config.device_lists[:], lists), "expected another list")
	stands(&net, phone, desktop, laptop, false)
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
			answer.heardAt > 0 &&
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
