package client

import "../common"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import "ui"

// The question whether it was the user who set the passphrase that another computer has (#463,
// offered_key.odin): what is on the disk until they answer and afterwards, and what the window
// shows. How a copy gets from one computer to another: locked_key_messages_test.odin.

@(private = "file")
OTHER_PASSPHRASE :: "a passphrase of somebody else"

@(private = "file")
offer :: proc(
	state: ^State,
	from: common.DevicePublicKeyBytes,
	lockedAt: u64,
	loc := #caller_location,
) -> LockedAccountKey {
	locked := accountTestLock(state.config, lockedAt, OTHER_PASSPHRASE)
	assert(State_receivedLockedKey(state, from, locked), "expected it done with", loc)
	return locked
}

@(private = "file")
expectOffer :: proc(
	t: ^testing.T,
	state: ^State,
	offered: LockedAccountKey,
	answer: OfferedKeyAnswer,
	loc := #caller_location,
) {
	there, is := Config_offeredKey(state.config)
	testing.expect_value(t, is, answer, loc = loc)
	testing.expect(t, there == offered, "expected another copy", loc = loc)
}

@(private = "file")
restart :: proc(test: ^PassphraseTest) {
	PassphraseTest_stop(test)
	PassphraseTest_start(test, test.dir)
}

// Another profile of Alice, without a passphrase, for the next case of a test.
@(private = "file")
startOver :: proc(test: ^PassphraseTest, name: string) {
	PassphraseTest_stop(test)
	dir := keyBackupTestJoin(test.root, name)
	config := accountTestProfile(dir)
	Config_deinit(&config)
	PassphraseTest_start(test, dir)
}

// Until the user answers, everything stays as it was: also after a restart, on a computer with the
// clear key and on one with a passphrase from before. The question is the first thing that HayChat
// says, and it has no Not now. With a yes the new one is there and the old one nowhere, with a no
// it is the other way round.
@(test)
testNothingChangesWithoutAnAnswer :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_no_answer")
	defer PassphraseTest_deinit(&test)
	for hasPassphrase in ([]bool{false, true}) {
		for isMine in ([]bool{false, true}) {
			what := fmt.tprintf("passphrase %v, mine %v", hasPassphrase, isMine)
			startOver(&test, what)
			state := &test.state
			desktop, gone := testDevice(), testDevice()
			accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
			accountTestAddDevice(&state.config, gone.key, 1_750_000_000)
			if hasPassphrase {
				PassphraseTest_lock(&test)
			}
			PassphraseTest_connect(&test)
			key := accountTestKey(state.config)
			before := state.config.lockedKey
			privateKey := strings.clone(state.config.private_key, context.temp_allocator)
			own, _ := Config_deviceKey(state.config)
			Config_setDeviceGone(&state.config, gone.key)
			State_saveConfig(state)
			offered := offer(state, desktop.key, deviceNow() + 100)
			for restarted in ([]bool{false, true}) {
				if restarted {
					restart(&test)
				}
				PassphraseTest_connect(&test)
				expectOffer(t, state, offered, .Open)
				testing.expectf(t, state.config.lockedKey == before, "%s: another key", what)
				testing.expectf(t, state.config.private_key == privateKey, "%s: clear key", what)
				now, _ := Config_deviceKey(state.config)
				testing.expectf(t, now == own, "%s: another device key", what)
				notice := State_ownDeviceNotice(state)
				testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Offered)
				testing.expect(t, notice.offered == offered, "expected it about that copy")
				day := formatUnixTimeUTC(i64(LockedAccountKey_lockedAt(offered)))
				testing.expect(t, strings.contains(notice.text, day), notice.text)
				protection := Config_deviceKeyProtection(state.config, desktop.key)
				testing.expect_value(t, protection, DeviceKeyProtection.OtherPassphrase)
			}

			State_answerDeviceNotice(state, State_ownDeviceNotice(state), isMine ? .ItWasMe : .No)
			PassphraseTest_connect(&test)
			testing.expect(t, State_ownDeviceNotice(state).kind != .Offered, "expected it answered")
			if isMine {
				testing.expectf(t, state.config.lockedKey == offered, "%s: not taken", what)
				testing.expectf(t, Config_isLocked(state.config), "%s: clear key left", what)
				files := accountTestFilesWith(test.dir, key[:], before[:])
				if before == {} {
					files = accountTestFilesWith(test.dir, key[:])
				}
				testing.expectf(t, len(files) == 0, "%s: still in %v", what, files[:])
				testing.expect_value(t, state.config.offered_locked_key, "")
				testing.expect(t, !State_passphraseWasChanged(state), "expected it said once")
				continue
			}
			for restarted in ([]bool{false, true}) {
				if restarted {
					restart(&test)
				}
				expectOffer(t, state, offered, .Refused)
				testing.expectf(t, state.config.lockedKey == before, "%s: another key", what)
				testing.expectf(t, state.config.private_key == privateKey, "%s: clear key", what)
			}
			// What the user has the key for: the other computer goes.
			if hasPassphrase {
				testing.expect_value(
					t,
					State_removeDevice(state, desktop.key),
					DeviceChange.Locked,
				)
				State_useAccountKey(state, &key, .Remove, desktop.key)
			} else {
				testing.expect_value(t, State_removeDevice(state, desktop.key), DeviceChange.Done)
			}
			testing.expect(t, State_ownDeviceIsRemoved(state, desktop.key), "expected it removed")
		}
	}
}

// After a no the same copy is not asked about again, nor one from before the answer. A later one
// is. There is never more than one, whatever somebody sends.
@(test)
testARefusedPassphraseIsNotAskedAboutAgain :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_refused")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop, other := testDevice(), testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	accountTestAddDevice(&state.config, other.key, 1_750_000_000)
	now := deviceNow()
	first := offer(state, desktop.key, now - 1_000)
	offeredKeyTestAnswer(state, false)
	assert(State_receivedLockedKey(state, other.key, first), "expected it done with")
	expectOffer(t, state, first, .Refused)
	offer(state, desktop.key, now - 2_000)
	expectOffer(t, state, first, .Refused)
	restart(&test)
	assert(State_receivedLockedKey(state, desktop.key, first), "expected it done with")
	expectOffer(t, state, first, .Refused)

	// Later ones, each in the place of the one before. Only what counts for more is written.
	last: LockedAccountKey
	for index in 0 ..< u64(20) {
		last = offer(state, desktop.key, now - 900 + index)
	}
	expectOffer(t, state, last, .Open)
	path := keyBackupTestJoin(test.dir, "config.json")
	before := keyBackupTestReadFile(path)
	// Without one of the last second: of those two the bytes decide, which are random.
	for index in 0 ..< u64(19) {
		offer(state, desktop.key, now - 900 + index)
	}
	assert(State_receivedLockedKey(state, desktop.key, last), "expected it done with")
	expectOffer(t, state, last, .Open)
	testing.expect(t, slice.equal(keyBackupTestReadFile(path), before), "expected nothing written")

	// Somebody can date a copy years ahead. The user's own next one is asked about all the same.
	farAway := offer(state, desktop.key, LOCKED_ACCOUNT_KEY_LAST_AT)
	offeredKeyTestAnswer(state, false)
	expectOffer(t, state, farAway, .Refused)
	later := offer(state, other.key, deviceNow() + 1)
	expectOffer(t, state, later, .Open)
	testing.expect(t, !Config_hasPassphrase(state.config), "expected nothing taken")
}

// An answer is about the copy that the user saw. One that came a moment before the click is
// another question.
@(test)
testAnAnswerIsAboutTheCopyThatWasShown :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_shown")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop := testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	offer(state, desktop.key, 1_800_000_000)
	shown := State_ownDeviceNotice(state)
	strangers := offer(state, desktop.key, 1_800_000_100)
	for answer in ([]OwnDeviceAnswer{.ItWasMe, .No}) {
		State_answerDeviceNotice(state, shown, answer)
		expectOffer(t, state, strangers, .Open)
		testing.expect(t, !Config_hasPassphrase(state.config), "expected nothing taken")
		testing.expect(t, state.devices.page != .NotMine, "expected nothing said about it")
	}
}

// A disk that takes nothing loses nothing: the copy comes again, and the question stays. The client
// can end between the two files of a yes, and then has what was taken.
@(test)
testAnOfferAndAFullDisk :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_disk")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop := testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	State_saveConfig(state)
	locked := accountTestLock(state.config, 1_800_000_000, OTHER_PASSPHRASE)
	isFull := proc(step: FileWriteStep, _: string) -> bool {
		return step == .Write
	}
	fileWriteTestHook = isFull
	done := State_receivedLockedKey(state, desktop.key, locked)
	testing.expect(t, !done, "expected it to come again")
	expectOffer(t, state, {}, .None)
	fileWriteTestHook = nil
	assert(State_receivedLockedKey(state, desktop.key, locked), "expected it kept")

	for answer in ([]OwnDeviceAnswer{.ItWasMe, .No}) {
		fileWriteTestHook = isFull
		State_answerDeviceNotice(state, State_ownDeviceNotice(state), answer)
		fileWriteTestHook = nil
		testing.expect_value(t, state.devices.problem, DEVICE_CHANGE_NOT_SAVED_TEXT)
		expectOffer(t, state, locked, .Open)
	}

	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Write && strings.contains(path, "config.json")
	}
	State_answerOfferedKey(state, locked, true)
	fileWriteTestHook = nil
	PassphraseTest_stop(&test)
	saved, _, _ := readConfigFile(keyBackupTestJoin(test.dir, "config.json"))
	defer Config_deinit(&saved)
	testing.expect(t, len(saved.offered_locked_key) > 0, "expected config.json behind")
	PassphraseTest_start(&test, test.dir)
	testing.expect(t, state.config.lockedKey == locked, "expected it taken")
	testing.expect_value(t, state.config.offered_locked_key, "")
	PassphraseTest_connect(&test)
	PassphraseTest_connect(&test) // With the key of its own.
	testing.expect(t, Config_isLocked(state.config), "expected the steps done")
}

// What a start finds that is no question: no copy of this account, or none at all.
@(test)
testAStartDropsWhatIsNoOffer :: proc(t: ^testing.T) {
	bob := testConfigWithServers({})
	defer Config_deinit(&bob)
	others := accountTestLock(bob, 1_900_000_000)
	strange := common.encodeBytesToHex(others[:])
	defer delete(strange)
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_start")
	defer PassphraseTest_deinit(&test)
	for text in ([]string{"", "abc", strange}) {
		state := &test.state
		Config_forgetOfferedKey(&state.config)
		state.config.offered_locked_key = strings.clone(text)
		state.config.offered_key_refused_at = 7
		State_saveConfig(state)
		restart(&test)
		testing.expect_value(t, state.config.offered_locked_key, "")
		testing.expect_value(t, state.config.offered_key_refused_at, 0)
	}
}

// The account key is here in no form: there is nothing to keep, so nobody is asked. But the copy
// that the user did not want stays away, and a later one is asked about, however often it comes.
// The user's own comes back all the same, and a yes works without a key here.
@(test)
testALostKeyIsTakenWithoutAQuestion :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_lost")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop := testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	PassphraseTest_lock(&test)
	PassphraseTest_connect(&test)
	own := state.config.lockedKey
	refused := offer(state, desktop.key, deviceNow() + 100)
	offeredKeyTestAnswer(state, false)
	laters := [2]LockedAccountKey {
		accountTestLock(state.config, deviceNow() + 200, OTHER_PASSPHRASE),
		accountTestLock(state.config, deviceNow() + 300, OTHER_PASSPHRASE),
	}
	PassphraseTest_stop(&test)
	path := keyBackupTestJoin(test.dir, ACCOUNT_FILE_NAME)
	assert(os.remove(path) == nil, "expected it gone")
	PassphraseTest_start(&test, test.dir)
	testing.expect(t, State_accountKeyIsMissing(state), "expected it missing")
	assert(State_receivedLockedKey(state, desktop.key, refused), "expected it done with")
	testing.expect(t, State_accountKeyIsMissing(state), "expected the refused one not taken")
	expectOffer(t, state, refused, .Refused)
	for later, index in laters {
		isMine := index == 1
		for _ in 0 ..< 2 {
			assert(State_receivedLockedKey(state, desktop.key, later), "expected it done with")
		}
		testing.expect(t, State_accountKeyIsMissing(state), "expected the later one not taken")
		expectOffer(t, state, later, .Open)
		notice := State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Offered)
		testing.expect(t, !strings.contains(notice.text, "Until you answer"), notice.text)
		if isMine {
			State_answerDeviceNotice(state, notice, .ItWasMe)
			testing.expect(t, state.config.lockedKey == later, "expected it taken after a yes")
			testing.expect(t, !State_accountKeyIsMissing(state), "expected a key here")
			expectOffer(t, state, {}, .None)
			break
		}
		State_answerDeviceNotice(state, notice, .No)
		assert(State_receivedLockedKey(state, desktop.key, own), "expected it taken")
		testing.expect(t, state.config.lockedKey == own, "expected the user's own back")
		expectOffer(t, state, later, .Refused)
		// And it is lost once more.
		PassphraseTest_stop(&test)
		assert(os.remove(path) == nil, "expected it gone")
		PassphraseTest_start(&test, test.dir)
	}
	PassphraseTest_stop(&test)
	PassphraseTest_start(&test, test.dir)
	testing.expect(t, !State_accountKeyIsMissing(state), "expected it on the disk")
}

// Somebody sets a passphrase on a copy of the user's only computer, and theirs takes its place.
// That is one event, and the user is asked once: a yes knows the other computer too, and after a no
// its notice says what to do. If that one comes first, the
// answer about it does not count for the passphrase.
@(test)
testAPassphraseAndItsComputerAreAskedAboutOnce :: proc(t: ^testing.T) {
	Case :: enum {
		Yes,
		No,
		NoAndThenYes,
		ComputerFirst,
	}
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_once")
	defer PassphraseTest_deinit(&test)
	for what in Case {
		startOver(&test, fmt.tprint(what))
		state := &test.state
		account, _ := Config_deviceKey(state.config)
		key := accountTestKey(state.config)
		stranger := testDevice()
		at := deviceNow()
		list := accountTestForgedList(
			key,
			State_ownDeviceLists(state).devices[:],
			stranger.key,
			at + 1,
		)
		assert(State_keepOwnLists(state, {list}), "expected the list kept")
		PassphraseTest_connect(&test)
		own, _ := Config_deviceKey(state.config)
		assert(own != account, "expected a key of its own")
		locked := accountTestLock(state.config, at, OTHER_PASSPHRASE)
		if what == .ComputerFirst {
			notice := State_ownDeviceNotice(state)
			testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.NewKey)
			State_answerDeviceNotice(state, notice, .ItWasMe)
			assert(State_receivedLockedKey(state, stranger.key, locked), "expected it kept")
			expectOffer(t, state, locked, .Open)
			testing.expect(t, state.config.lockedKey == {}, "expected nothing taken")
			continue
		}
		assert(State_receivedLockedKey(state, stranger.key, locked), "expected it kept")
		notice := State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Offered)
		testing.expect(t, notice.device == stranger.key, "expected the computer in the question")
		taken := strings.contains(notice.text, "taken this one's place in your account")
		testing.expect(t, taken, notice.text)
		if what == .Yes {
			State_answerDeviceNotice(state, notice, .ItWasMe)
			testing.expect(t, state.config.lockedKey == locked, "expected it taken")
			testing.expect(t, State_ownDeviceNotice(state).kind != .NewKey, "expected one question")
			continue
		}
		State_answerDeviceNotice(state, notice, .No)
		testing.expect_value(t, state.devices.page, DevicesPage.NotMine)
		notice = State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.NewKey)
		testing.expect_value(t, notice.text, OFFERED_KEY_REFUSED_NOTICE_TEXT)
		if what == .NoAndThenYes {
			State_answerDeviceNotice(state, notice, .ItWasMe)
			testing.expect(t, state.config.lockedKey == locked, "expected it taken after all")
			testing.expect(t, State_ownDeviceNotice(state).kind != .NewKey, "expected it known")
			continue
		}
		State_answerDeviceNotice(state, notice, .RemoveIt)
		testing.expect(t, state.devices.device == stranger.key, "expected the page about it")
		testing.expect_value(t, State_removeDevice(state, stranger.key), DeviceChange.Done)
		testing.expect(t, State_ownDeviceIsRemoved(state, stranger.key), "expected it removed")
	}
}

// The user gives the computer that has taken the account key's place a name, or says "It was me" of
// it. That says nothing of a passphrase, and whoever has the account key chooses when a copy comes
// and which time is in it. So with a key here each one is asked about: after a no, while another
// one waits, and when there was none before.
@(test)
testAKnownComputerBringsNoPassphraseUnasked :: proc(t: ^testing.T) {
	Case :: enum {
		Refused,
		Open,
		NoneBefore,
	}
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_known")
	defer PassphraseTest_deinit(&test)
	for what in Case {
		startOver(&test, fmt.tprint(what))
		state := &test.state
		stranger := testDevice()
		at := deviceNow()
		list := accountTestForgedList(
			accountTestKey(state.config),
			State_ownDeviceLists(state).devices[:],
			stranger.key,
			at + 1,
		)
		assert(State_keepOwnLists(state, {list}), "expected the list kept")
		PassphraseTest_connect(&test)
		fits := accountTestLock(state.config, at, OTHER_PASSPHRASE)
		expected, answer := fits, OfferedKeyAnswer.Open
		switch what {
		case .Refused:
			assert(State_receivedLockedKey(state, stranger.key, fits), "expected it kept")
			offeredKeyTestAnswer(state, false)
			answer = .Refused
		case .Open:
			expected = offer(state, stranger.key, at + 500)
		case .NoneBefore:
		}
		assert(State_nameDevice(state, stranger.key, "which one is this"), "expected a name")
		assert(State_receivedLockedKey(state, stranger.key, fits), "expected it done with")
		expectOffer(t, state, expected, answer)
		PassphraseTest_connect(&test)
		PassphraseTest_connect(&test)
		testing.expectf(t, state.config.lockedKey == {}, "%v: taken unasked", what)
		testing.expectf(t, len(state.config.private_key) > 0, "%v: no clear key", what)
	}
}

// The time in a copy is the word of whoever made it. So a stranger can choose one that counts for
// more than the user's own, and after a no to that one the user's own is not asked about either.
// What is said of their computer is true all the same, and another passphrase is asked about again.
@(test)
testANoAlsoSilencesAnEarlierPassphrase :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_shadow")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop, other := testDevice(), testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	accountTestAddDevice(&state.config, other.key, 1_750_000_000)
	now := deviceNow()
	owners := offer(state, desktop.key, now - 100)
	strangers := offer(state, other.key, now - 99)
	expectOffer(t, state, strangers, .Open)
	offeredKeyTestAnswer(state, false)
	assert(State_receivedLockedKey(state, desktop.key, owners), "expected it done with")
	expectOffer(t, state, strangers, .Refused)
	hints := 0
	for row in buildDeviceRows(state) {
		if row.deviceKey == desktop.key {
			hints += 1
			expected := "It has a passphrase that this computer did not take."
			testing.expect(t, strings.has_prefix(row.hint, expected), row.hint)
		}
	}
	testing.expect_value(t, hints, 1)
	changed := offer(state, desktop.key, now)
	expectOffer(t, state, changed, .Open)
}

// A computer that was removed offers the way back with the key that it has, while a passphrase
// waits for an answer there or was refused. Else only another computer brings it back: also a lost
// one with the clear key, which was off while the user set a passphrase on another one and removed
// it.
@(test)
testARemovedComputerComesBackWithItsKey :: proc(t: ^testing.T) {
	for hasOffer in ([]bool{false, true}) {
		test: DevicesViewTest
		DevicesViewTest_init(&test)
		defer DevicesViewTest_destroy(&test)
		state := &test.state
		other := TestDeviceAccount_add(&test.account, 2_000)
		DevicesViewTest_learn(&test, 2_000)
		if hasOffer {
			offer(state, other.key, 2_050)
		}
		TestDeviceAccount_remove(&test.account, test.account.first, 2_100)
		DevicesViewTest_learn(&test, 2_100)
		notice := State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Removed)
		testing.expect_value(t, notice.canReturn, hasOffer)
		DevicesViewTest_settle(&test)
		button := ui.idOf("device-notice", int(OwnDeviceAnswer.AddAgain))
		_, found := ui.Automation_findWidget(test.ctx.automation, button)
		testing.expect_value(t, found, hasOffer)
		if !hasOffer {
			continue
		}
		DevicesViewTest_click(t, &test, button)
		testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.Active)
		testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.Offered)
	}
}

// The same with another computer in the account key's place: the user set the passphrase there
// while this one was off, and removed this one as lost. Whoever has it gets no button for the way
// back. Only if it has heard of the passphrase before that, and nobody has answered, it is there.
@(test)
testALostComputerDoesNotComeBackWithOneClick :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_lost_computer")
	defer PassphraseTest_deinit(&test)
	for hasHeard in ([]bool{false, true}) {
		startOver(&test, fmt.tprint(hasHeard))
		state := &test.state
		key := accountTestKey(state.config)
		testing.expect_value(t, State_becomeDevice(state), DeviceChange.Done)
		own, _ := Config_deviceKey(state.config)
		PassphraseTest_connect(&test)
		owners := testDevice()
		at := deviceNow() + 5
		if hasHeard {
			offer(state, owners.key, at - 1)
		}
		entries := make([dynamic]common.DeviceEntry, context.temp_allocator)
		append(&entries, ..State_ownDeviceLists(state).devices[:])
		assert(common.removeDevice(&entries, own, at + 1) == .None, "expected it removed")
		list := accountTestForgedList(key, entries[:], owners.key, at)
		assert(State_keepOwnLists(state, {list}), "expected the list kept")

		notice := State_ownDeviceNotice(state)
		testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Removed)
		testing.expect_value(t, notice.canReturn, hasHeard)
		testing.expect_value(t, strings.contains(notice.text, "add it again"), hasHeard)
	}
}

// The question and what follows from it, as they are drawn and clicked.
@(test)
testTheQuestionAndThePageAfterANo :: proc(t: ^testing.T) {
	test: DevicesViewTest
	DevicesViewTest_init(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	state.passphrase.parameters = KEY_BACKUP_TEST_PARAMETERS
	laptop := TestDeviceAccount_add(&test.account, 2_000)
	DevicesViewTest_learn(&test, 2_000)
	assert(State_nameDevice(state, laptop.key, "Old laptop"), "expected a name")
	button :: proc(answer: OwnDeviceAnswer) -> ui.ID {
		return ui.idOf("device-notice", int(answer))
	}
	has :: proc(test: ^DevicesViewTest, id: ui.ID) -> bool {
		_, found := ui.Automation_findWidget(test.ctx.automation, id)
		return found
	}

	locked := offer(state, laptop.key, deviceNow())
	DevicesViewTest_settle(&test)
	testing.expect(t, DevicesViewTest_shows(&test, OFFERED_KEY_TITLE), "expected the question")
	testing.expect(t, !has(&test, button(.NotNow)), "expected no way to put it off")
	State_openDevices(state)
	DevicesViewTest_settle(&test)
	said := DevicesViewTest_shows(&test, "Another computer has a new one.")
	testing.expect(t, said, "expected it said of this computer")
	said = DevicesViewTest_shows(&test, "It has a passphrase that this computer has not taken.")
	testing.expect(t, said, "expected it said of the other one")
	testing.expect(t, !has(&test, ui.idOf("passphrase-not-mine")), "expected no page yet")

	DevicesViewTest_click(t, &test, button(.No))
	testing.expect_value(t, state.devices.page, DevicesPage.NotMine)
	DevicesViewTest_settle(&test)
	for text in ([]string{NOT_MINE_TITLE, "Old laptop"}) {
		testing.expectf(t, DevicesViewTest_shows(&test, text), "expected %q", text)
	}
	DevicesViewTest_click(t, &test, ui.idOf("not-mine-back"))
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-not-mine"))
	testing.expect_value(t, state.devices.page, DevicesPage.NotMine)
	// HayChat does not ask for a passphrase for an account that the user is to leave.
	state.config.passphrase_ask_after = 0
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)

	DevicesViewTest_click(t, &test, ui.idOf("not-mine-remove", 1))
	testing.expect_value(t, state.devices.page, DevicesPage.Remove)
	testing.expect(t, state.devices.device == laptop.key, "expected the laptop")
	State_showNotMine(state)
	DevicesViewTest_click(t, &test, ui.idOf("not-mine-it-was-me"))
	testing.expect(t, state.config.lockedKey == locked, "expected it taken after all")
	testing.expect_value(t, state.devices.page, DevicesPage.List)
}

// The passphrase of the other computer does not open the key that is here. The user may have set
// it, so they hear why.
@(test)
testAWrongPassphraseWhileOneIsOffered :: proc(t: ^testing.T) {
	test: PassphraseTest
	PassphraseTest_init(t, &test, "hc463_wrong")
	defer PassphraseTest_deinit(&test)
	state := &test.state
	desktop := testDevice()
	accountTestAddDevice(&state.config, desktop.key, 1_750_000_000)
	PassphraseTest_lock(&test)
	for isOffered in ([]bool{false, true}) {
		if isOffered {
			offer(state, desktop.key, deviceNow() + 100)
		}
		State_askPassphrase(state, .Try)
		append(&state.passphrase.current, OTHER_PASSPHRASE)
		PassphraseTest_confirm(t, state)
		expected := isOffered ? OFFERED_KEY_WRONG_TEXT : ACCOUNT_PASSPHRASE_WRONG_TEXT
		testing.expect_value(t, state.passphrase.problem, expected)
	}
}

// A restored key backup brings its own key, whose passphrase was just typed. So it is taken, and
// the question is over if that was the one. Another account's backup leaves nothing of it.
@(test)
testARestoreAndAnOffer :: proc(t: ^testing.T) {
	current := testConfigWithServers({})
	defer Config_deinit(&current)
	assert(ensureEncryptionKey(&current), "expected encryption keys")
	Config_ensureDeviceList(&current, 1_700_000_000)
	offered := accountTestLock(current, 1_800_000_000, OTHER_PASSPHRASE)
	writer := Config_clone(current)
	defer Config_deinit(&writer)
	current.offered_locked_key = common.encodeBytesToHex(offered[:])
	other := testConfigWithServers({})
	defer Config_deinit(&other)
	assert(ensureEncryptionKey(&other), "expected encryption keys")
	Config_ensureDeviceList(&other, 1_700_000_000)

	Case :: struct {
		config:    ^Config,
		lockedKey: LockedAccountKey,
		answer:    OfferedKeyAnswer,
	}
	for entry in ([]Case {
			{&writer, accountTestLock(writer, 1_790_000_000), .Open},
			{&writer, offered, .None},
			{&other, accountTestLock(other, 1_790_000_000), .None},
		}) {
		entry.config.lockedKey = entry.lockedKey
		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		err, _ := keyBackupTestCollect(&contents, entry.config^, nil, "")
		assert(err == .None, "expected a backup")
		restored, restoreErr := keyBackupMakeConfig(&contents, current)
		assert(restoreErr == .None, "expected the restore")
		defer Config_deinit(&restored)
		testing.expect(t, restored.lockedKey == entry.lockedKey, "expected the file's key")
		_, answer := Config_offeredKey(restored)
		testing.expect_value(t, answer, entry.answer)
		testing.expect_value(t, len(restored.offered_locked_key) > 0, entry.answer != .None)
	}
}
