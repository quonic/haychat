package client

import "../common"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"

// What the window says and asks about the account's passphrase (#86 MD6, passphrase_window.odin,
// view_account_passphrase.odin), as it is drawn and clicked. Nothing goes to the disk here.

@(private = "file")
SERVER :: 1201
@(private = "file")
SELF :: 1

// An account whose computers have been told about, and nothing put off.
@(private = "file")
initTest :: proc(test: ^DevicesViewTest, others: ..^TestDevice) {
	DevicesViewTest_init(test)
	state := &test.state
	state.config.passphrase_ask_after = 0
	state.passphrase.parameters = KEY_BACKUP_TEST_PARAMETERS
	for other, index in others {
		other^ = TestDeviceAccount_add(&test.account, 2_000 + u64(index))
		Config_knowDevice(&state.config, other.key)
	}
	if len(others) > 0 {
		DevicesViewTest_learn(test, 2_100)
	}
}

// The account gets its passphrase, seconds ago, and a server lets this computer in.
@(private = "file")
lock :: proc(test: ^DevicesViewTest, ago: i64 = 0) {
	state := &test.state
	locked := accountTestLock(state.config, u64(e2eeNowUnix() - ago))
	taken := State_takeLockedKey(state, locked)
	assert(taken == .Taken, "expected the locked key taken")
	testApplyConnectedAs(state, SERVER, SELF, false)
	State_ownDevicesTick(state)
	assert(Config_isLocked(state.config), "expected the account locked")
	DevicesViewTest_follow(test)
}

@(private = "file")
button :: proc(answer: OwnDeviceAnswer) -> ui.ID {
	return ui.idOf("device-notice", int(answer))
}

@(private = "file")
hasWidget :: proc(test: ^DevicesViewTest, id: ui.ID) -> bool {
	_, found := ui.Automation_findWidget(test.ctx.automation, id)
	return found
}

@(private = "file")
expectNotice :: proc(
	t: ^testing.T,
	test: ^DevicesViewTest,
	kind: OwnDeviceNoticeKind,
	loc := #caller_location,
) {
	testing.expect_value(t, State_ownDeviceNotice(&test.state).kind, kind, loc = loc)
}

// Until the job that the last click started is done.
@(private = "file")
finish :: proc(t: ^testing.T, test: ^DevicesViewTest, loc := #caller_location) {
	start := time.tick_now()
	testing.expect(t, test.state.passphrase.job != nil, "expected a job", loc = loc)
	for test.state.passphrase.job != nil {
		State_pollAccountPassphrase(&test.state)
		assert(time.tick_since(start) < 60 * time.Second, "expected the job to finish", loc)
		time.sleep(time.Millisecond)
	}
	DevicesViewTest_settle(test)
}

// With one computer nobody is asked for a passphrase, but it can be set. From the second one on
// HayChat asks, once a month, and never insists.
@(test)
testAPassphraseIsAskedForButNeverForced :: proc(t: ^testing.T) {
	test: DevicesViewTest
	initTest(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	expectNotice(t, &test, .None)
	State_openDevices(state)
	DevicesViewTest_settle(&test)
	testing.expect(t, hasWidget(&test, ui.idOf("passphrase-protect")), "expected the way to set one")
	testing.expect(t, !hasWidget(&test, ui.idOf("passphrase-try")), "expected nothing to try")
	State_closeSettings(state)

	phone := TestDeviceAccount_add(&test.account, 2_000)
	DevicesViewTest_learn(&test, 2_000)
	expectNotice(t, &test, .Added)
	DevicesViewTest_click(t, &test, button(.ItWasMe))
	expectNotice(t, &test, .Protect)
	DevicesViewTest_click(t, &test, button(.NotNow))
	expectNotice(t, &test, .None)
	pause := state.config.passphrase_ask_after - e2eeNowUnix()
	isMonth := pause > ACCOUNT_PASSPHRASE_PAUSE_SECONDS - 60 && pause <= 30 * 86_400
	testing.expectf(t, isMonth, "expected a month, got %d s", pause)
	state.config.passphrase_ask_after = e2eeNowUnix() - 1
	expectNotice(t, &test, .Protect)

	// Five words, typed once.
	DevicesViewTest_click(t, &test, button(.Protect))
	testing.expect_value(t, state.devices.page, DevicesPage.Protect)
	DevicesViewTest_settle(&test)
	words := strings.clone(string(form.fresh[:]), context.temp_allocator)
	for text in ([]string{"Write it down", ACCOUNT_PASSPHRASE_RESET_NOTE}) {
		testing.expectf(t, DevicesViewTest_shows(&test, text), "expected %q", text)
	}
	testing.expect(t, !hasWidget(&test, ui.idOf("passphrase-new")), "expected them typed once")
	testing.expect(t, !hasWidget(&test, ui.idOf("passphrase-current")), "expected no old one")
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-other-words"))
	testing.expect(t, string(form.fresh[:]) != words, "expected other words")

	// One of the user's own, twice, and what makes a good one.
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-own"))
	DevicesViewTest_settle(&test)
	testing.expect(t, hasWidget(&test, ui.idOf("passphrase-new")), "expected a field for it")
	testing.expect(t, DevicesViewTest_shows(&test, "At least 12 characters"), "expected the advice")
	append(&form.fresh, "short")
	append(&form.repeat, "short")
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	testing.expect(t, form.job == nil && len(form.problem) > 0, "expected 12 characters")
	append(&form.fresh, " no longer")
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	testing.expect_value(t, form.problem, KEY_BACKUP_PASSPHRASES_DIFFER_MESSAGE)
	append(&form.repeat, " no longer")
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	testing.expect(t, Config_hasPassphrase(state.config), "expected a passphrase")
	testing.expect(
		t,
		DevicesViewTest_shows(&test, ACCOUNT_PASSPHRASE_SET_TEXT) &&
		DevicesViewTest_shows(&test, "as soon as HayChat has signed in"),
		"expected it said, and that the key is still there",
	)
	testApplyConnectedAs(state, SERVER, SELF, false)
	State_ownDevicesTick(state)
	DevicesViewTest_settle(&test)
	testing.expect(t, hasWidget(&test, ui.idOf("passphrase-try")), "expected it tried when wanted")
	// The phone is not told of on the same day.
	State_closeSettings(state)
	testing.expect(t, State_deviceKeyIsOpen(state, phone.key), "expected the phone without it")
	expectNotice(t, &test, .None)
}

@(private = "file")
State_deviceKeyIsOpen :: proc(state: ^State, device: common.DevicePublicKeyBytes) -> bool {
	return Config_deviceKeyProtection(state.config, device) == .Unprotected
}

// A computer that does not have the passphrase is named after a day: in a notice, in the list, and
// where it is removed.
@(test)
testComputersWithoutThePassphraseAreNamed :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop, phone: TestDevice
	initTest(&test, &laptop, &phone)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	assert(State_nameDevice(state, laptop.key, "Old laptop"), "expected a name")
	lock(&test, 2 * ACCOUNT_PASSPHRASE_ELSEWHERE_SECONDS)
	// One that no server of this computer has seen cannot say whether it has the passphrase.
	expectNotice(t, &test, .None)
	for row in buildDeviceRows(state) {
		isUnknown := strings.contains(row.hint, "on none of this computer's servers")
		testing.expect_value(t, isUnknown, !row.isThis)
	}
	// A server that has seen it is one that both are on, also before its keys are here.
	State_receiveAccountDevices(
		state,
		SERVER,
		{{deviceKey = laptop.key, isOnline = true}, {deviceKey = phone.key}},
	)
	for row in buildDeviceRows(state) {
		isUnknown := strings.contains(row.hint, "on none of this computer's servers")
		testing.expect_value(t, isUnknown, row.deviceKey == phone.key)
	}
	expectNotice(t, &test, .Elsewhere)
	State_receiveAccountDevices(state, SERVER, {})
	expectNotice(t, &test, .None)
	accountKey, _ := common.identityPublicKeyFromHex(state.config.public_key)
	pin := KeyPin_init(SELF, accountKey, 1)
	append(&pin.bundles, KeyPinBundle{deviceKey = laptop.key}, KeyPinBundle{deviceKey = phone.key})
	KeyStore_setPin(&State_e2eeServer(state, SERVER).store, pin)
	expectNotice(t, &test, .Elsewhere)
	title := State_ownDeviceNotice(state).title
	testing.expect(t, strings.contains(title, "2 of your computers"), title)
	lockedAt := LockedAccountKey_lockedAt(state.config.lockedKey)
	Config_lockedKeyDevice(&state.config, phone.key).confirmed_at = lockedAt
	title = State_ownDeviceNotice(state).title
	testing.expect(t, strings.contains(title, "Old laptop"), title)

	DevicesViewTest_click(t, &test, button(.ShowDevices))
	DevicesViewTest_settle(&test)
	hint := "Start HayChat there, and say that it was you who set one."
	hints := 0
	for row in buildDeviceRows(state) {
		hints += strings.contains(row.hint, hint) ? 1 : 0
	}
	testing.expect_value(t, hints, 1)
	Config_lockedKeyDevice(&state.config, laptop.key).confirmed_at = lockedAt - 100
	for row in buildDeviceRows(state) {
		if row.deviceKey == laptop.key {
			testing.expect(t, strings.contains(row.hint, "Your passphrase from before"), row.hint)
		}
	}
	// A removal says what the computer still has.
	Case :: struct {
		confirmedAt: u64,
		warning:     string,
	}
	for entry in ([]Case {
			{0, DEVICE_REMOVAL_UNSURE_WARNING},
			{lockedAt - 100, DEVICE_REMOVAL_OLDER_WARNING},
			{lockedAt, DEVICE_REMOVAL_LOCKED_WARNING},
			{lockedAt + 100, DEVICE_REMOVAL_OTHER_WARNING},
		}) {
		Config_lockedKeyDevice(&state.config, laptop.key).confirmed_at = entry.confirmedAt
		testing.expect_value(t, State_deviceRemovalWarning(state, laptop.key), entry.warning)
	}
	locked := state.config.lockedKey
	state.config.lockedKey = {}
	Config_lockedKeyDevice(&state.config, laptop.key).confirmed_at = 0
	testing.expect_value(t, State_deviceRemovalWarning(state, laptop.key), DEVICE_REMOVAL_WARNING)
	state.config.lockedKey = locked
	Config_lockedKeyDevice(&state.config, laptop.key).confirmed_at = 0
	State_closeSettings(state)
	DevicesViewTest_click(t, &test, button(.NotNow))
	expectNotice(t, &test, .None)
}

// Removing one asks for the passphrase on the page that asks what became of the computer.
@(test)
testARemovalAsksForThePassphrase :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop: TestDevice
	initTest(&test, &laptop)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	assert(State_nameDevice(state, laptop.key, "Old laptop"), "expected a name")
	lock(&test)
	State_openDevices(state)
	State_devicesAskRemove(state, laptop.key)
	DevicesViewTest_settle(&test)
	testing.expect(t, DevicesViewTest_shows(&test, "Remove Old laptop?"), "expected what it is for")
	currentID := ui.idOf("passphrase-current")
	_, asks := ui.Automation_findWidget(test.ctx.automation, currentID)
	testing.expect(t, !asks, "expected one question at a time")
	DevicesViewTest_click(t, &test, ui.idOf("remove-unused"))
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	testing.expect_value(t, form.problem, "Type the passphrase first.")
	append(&form.current, "not my passphrase")
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	finish(t, &test)
	testing.expect(t, DevicesViewTest_shows(&test, ACCOUNT_PASSPHRASE_WRONG_TEXT), "expected it said")
	testing.expect_value(t, state.devices.page, DevicesPage.Remove)
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("devices-remove-confirm"))
	finish(t, &test)
	testing.expect(t, DevicesViewTest_shows(&test, DEVICES_REMOVED_TEXT), "expected it said")
	testing.expect_value(t, len(buildDeviceRows(state)), 1)

	// Cancel goes back to the list with nothing kept.
	State_askPassphrase(state, .Try)
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-cancel"))
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	State_pollAccountPassphrase(state)
	testing.expect(t, cap(form.current) == 0, "expected it wiped")
}

// Once a year: do you still know it? Whoever does not is told what still works, and what a key
// backup can do.
@(test)
testTheUserIsAskedWhetherTheyKnowIt :: proc(t: ^testing.T) {
	test: DevicesViewTest
	initTest(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	lock(&test)
	expectNotice(t, &test, .None)
	year := state.config.passphrase_try_after - e2eeNowUnix()
	testing.expect(t, year > ACCOUNT_PASSPHRASE_TRY_SECONDS - 60, "expected a year")
	state.config.passphrase_try_after = 1
	expectNotice(t, &test, .Try)
	DevicesViewTest_click(t, &test, button(.NotNow))
	expectNotice(t, &test, .None)
	state.config.passphrase_try_after = 1
	DevicesViewTest_click(t, &test, button(.Try))
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	testing.expect(t, DevicesViewTest_shows(&test, ACCOUNT_PASSPHRASE_RIGHT_TEXT), "expected it said")
	State_closeSettings(state)
	expectNotice(t, &test, .None)

	State_askPassphrase(state, .Try)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-forgotten"))
	DevicesViewTest_settle(&test)
	testing.expect(
		t,
		DevicesViewTest_shows(&test, ACCOUNT_PASSPHRASE_FORGOTTEN_NOTE) &&
		DevicesViewTest_shows(&test, ACCOUNT_PASSPHRASE_WITHOUT_BACKUP_NOTE),
		"expected what is left",
	)
	testing.expect(t, hasWidget(&test, ui.idOf("passphrase-choose")), "expected a file asked for")
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-forgotten"))
	testing.expect(t, !form.fromBackup, "expected the way back")
	testing.expect_value(t, state.devices.page, DevicesPage.Protect)
}

// Key backups from before the account had the passphrase of now are named, until the user says
// that they are deleted.
@(test)
testOlderKeyBackupsAreNamed :: proc(t: ^testing.T) {
	test: DevicesViewTest
	initTest(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	now := u64(e2eeNowUnix())
	// The second was written here before this computer had heard of the passphrase of now, which
	// was set on another one before that.
	Config_noteKeyBackup(&state.config, "/backups/open.hckeys", now - 1000, 0)
	Config_noteKeyBackup(&state.config, "/backups/first.hckeys", now - 50, now - 900)
	expectNotice(t, &test, .None)
	lock(&test, 100)
	lockedAt := LockedAccountKey_lockedAt(state.config.lockedKey)
	Config_noteKeyBackup(&state.config, "/new.hckeys", now, lockedAt)
	expectNotice(t, &test, .OldFiles)
	DevicesViewTest_click(t, &test, button(.NotNow))
	expectNotice(t, &test, .None)
	state.config.passphrase_files_after = 0
	DevicesViewTest_click(t, &test, button(.ShowFiles))
	testing.expect_value(t, state.devices.page, DevicesPage.OldFiles)
	DevicesViewTest_settle(&test)
	for path in ([]string{"/backups/open.hckeys", "/backups/first.hckeys"}) {
		testing.expectf(t, DevicesViewTest_shows(&test, path), "expected %s", path)
	}
	testing.expect(t, !DevicesViewTest_shows(&test, "/new.hckeys"), "expected not the new one")
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-files-back"))
	testing.expect_value(t, len(state.config.key_backups), 3)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-files"))
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-files-deleted"))
	testing.expect_value(t, len(state.config.key_backups), 1)
	testing.expect_value(t, state.config.key_backups[0].path, "/new.hckeys")
	State_closeSettings(state)
	expectNotice(t, &test, .None)
}

// The account got its passphrase on another computer, and that has a key of its own since. It is
// not a computer that came, so the notice names it, and it keeps its name. It is asked about all
// the same: somebody else who has the account's key could have done that.
@(test)
testTheComputerThatSetThePassphraseIsKnown :: proc(t: ^testing.T) {
	test: DevicesViewTest
	initTest(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	desktop := test.account.first
	// This computer is the second one.
	assert(State_becomeDevice(state) == .Done, "expected a device of its own")
	assert(State_nameDevice(state, desktop.key, "Desktop"), "expected a name")
	state.config.passphrase_ask_after = max(i64)
	DevicesViewTest_follow(&test)
	now := deviceNow() + 10
	successor := TestDeviceAccount_add(&test.account, now)
	TestDeviceAccount_remove(&test.account, desktop, now)
	DevicesViewTest_learn(&test, now)
	expectNotice(t, &test, .NewKey)
	title := State_ownDeviceNotice(state).title
	testing.expect(t, strings.has_prefix(title, "Desktop got a key of its own"), title)
	text := State_ownDeviceNotice(state).text
	testing.expect(t, strings.contains(text, "this account is no longer safe"), text)
	keys := len(state.config.older_encryption_keys)
	DevicesViewTest_click(t, &test, button(.ItWasMe))
	testing.expect_value(t, State_deviceTitle(state, successor.key), "Desktop")
	expectNotice(t, &test, .None)
	testing.expect_value(t, len(state.config.older_encryption_keys), keys)

	// Two of them in that second: one is not the user's, so both are computers that came.
	DevicesViewTest_follow(&test)
	other := TestDeviceAccount_add(&test.account, now)
	DevicesViewTest_learn(&test, now + 10)
	notice := State_ownDeviceNotice(state)
	testing.expect_value(t, notice.kind, OwnDeviceNoticeKind.Added)
	testing.expect(t, notice.device == other.key, "expected the one that nobody said is theirs")
}

// The user's only computer, which goes by the account key and has a name. Somebody with a copy of
// its profile sets a passphrase, and their computer takes its place (#453). The first thing that
// the user reads says that, and not that both can go on, nor that it was the computer with this
// one's name.
@(test)
testTheOnlyComputerSaysThatAnotherOneHasItsPlace :: proc(t: ^testing.T) {
	test: DevicesViewTest
	initTest(&test)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	first := test.account.first
	assert(State_nameDevice(state, first.key, "Desktop"), "expected a name")
	DevicesViewTest_follow(&test)
	now := deviceNow()
	stranger := TestDeviceAccount_add(&test.account, now)
	TestDeviceAccount_remove(&test.account, first, now)
	DevicesViewTest_learn(&test, now)
	State_ownDevicesTick(state)
	assert(state.config.device.isSet, "expected a key of its own")
	expectNotice(t, &test, .NewKey)
	notice := State_ownDeviceNotice(state)
	testing.expect(t, notice.device == stranger.key, "expected the one in its place")
	testing.expect_value(
		t,
		notice.title,
		"Another computer has taken this one's place in your account.",
	)
	testing.expect(t, strings.contains(notice.text, "this account is no longer safe"), notice.text)
	testing.expect(t, !strings.contains(notice.text, "Desktop"), notice.text)

	// Or it was the user, and this one is a copy: then it says what it is now.
	DevicesViewTest_click(t, &test, button(.ItWasMe))
	expectNotice(t, &test, .BecameDevice)
	DevicesViewTest_click(t, &test, button(.ShowDevices))
	#partial switch State_ownDeviceNotice(state).kind {
	case .BecameDevice, .NewKey, .Added:
		testing.expect(t, false, "expected it said once")
	}
}

// Five computers and no place: the user says first which one goes, and types the passphrase then.
@(test)
testWhichOneGoesComesBeforeThePassphrase :: proc(t: ^testing.T) {
	test: DevicesViewTest
	others: [4]TestDevice
	initTest(&test, &others[0], &others[1], &others[2], &others[3])
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	lock(&test)
	own, _ := Config_deviceKey(state.config)
	state.ownDevices.copyServerID = SERVER
	DevicesViewTest_click(t, &test, button(.Yes))
	expectNotice(t, &test, .WhichGoes)
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	DevicesViewTest_click(t, &test, ui.idOf("devices-choose", 2))
	chosen, _ := state.devices.chosen.?
	DevicesViewTest_click(t, &test, ui.idOf("devices-choose-confirm"))
	testing.expect_value(t, state.devices.page, DevicesPage.Passphrase)
	testing.expect_value(t, form.use, AccountKeyUse.Replace)
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	testing.expect(t, DevicesViewTest_shows(&test, DEVICES_REPLACED_TEXT), "expected it said")
	now, _ := Config_deviceKey(state.config)
	testing.expect(t, now != own, "expected a key of its own")
	testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.Active)
	for device in State_ownDeviceLists(state).devices {
		testing.expect(t, (device.removedAt != 0) == (device.deviceKey == chosen ||
			device.deviceKey == test.account.first.key), "expected the chosen one gone")
	}
	expectNotice(t, &test, .None)

	// A copy that waits while somebody else makes room needs the passphrase before it goes on.
	DevicesViewTest_follow(&test)
	last := TestDevice {
		key = own,
	}
	for &device in test.account.devices {
		if device.removedAt == 0 && device.deviceKey != own && device.deviceKey != now {
			last.key = device.deviceKey
		}
	}
	state.ownDevices.choosing = true
	State_ownDevicesTick(state)
	expectNotice(t, &test, .WhichGoes)
	TestDeviceAccount_remove(&test.account, last, deviceNow() + 1)
	DevicesViewTest_learn(&test, deviceNow() + 10)
	State_ownDevicesTick(state)
	expectNotice(t, &test, .PlaceFree)
	State_closeSettings(state)
	DevicesViewTest_click(t, &test, button(.EnterPassphrase))
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	third, _ := Config_deviceKey(state.config)
	testing.expect(t, third != now, "expected a key of its own")
	testing.expect(t, !state.ownDevices.choosing, "expected no question left")
	expectNotice(t, &test, .None)
}

// More lists than a signature can name: nothing is encrypted until they are one again, and that
// needs the passphrase (plan 5.4).
@(test)
testListsAreJoinedWithThePassphrase :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop: TestDevice
	initTest(&test, &laptop)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	lock(&test)
	base := test.account.devices[:]
	for index in 0 ..< common.DEVICE_LISTS_NAMED_MAX + 1 {
		branch := test.account
		branch.devices = make([dynamic]common.DeviceEntry, context.temp_allocator)
		append(&branch.devices, ..base)
		phone := TestDeviceAccount_add(&branch, 1_900_000_000 + u64(index))
		if index > 0 {
			TestDeviceAccount_remove(&branch, phone, 1_900_000_100)
		}
		Config_knowDevice(&state.config, phone.key)
		lists := [1][]u8{TestDeviceAccount_list(branch, 1_900_000_200 + u64(index))}
		_, ok := Config_learnDeviceLists(&state.config, lists[:], 1_900_000_300)
		assert(ok, "expected the list learned")
	}
	OwnDevices_forgetLists(&state.ownDevices)
	testing.expect_value(t, len(state.config.device_lists), common.DEVICE_LISTS_NAMED_MAX + 1)
	State_ownDevicesTick(state)
	expectNotice(t, &test, .Join)
	DevicesViewTest_click(t, &test, button(.EnterPassphrase))
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	testing.expect_value(t, len(state.config.device_lists), 1)
	testing.expect(t, DevicesViewTest_shows(&test, ACCOUNT_PASSPHRASE_JOINED_TEXT), "expected it said")
	State_closeSettings(state)
	expectNotice(t, &test, .None)
}

// A computer that is gone, whose removal could not be signed while the account key was here: the
// notice says so, and its button leads to the passphrase.
@(test)
testAComputerThatIsGoneAsksForThePassphrase :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop: TestDevice
	initTest(&test, &laptop)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	lock(&test)
	Config_setDeviceGone(&state.config, laptop.key)
	expectNotice(t, &test, .Gone)
	DevicesViewTest_settle(&test)
	title := "A computer that you do not use any more is still on your account."
	testing.expect(t, DevicesViewTest_shows(&test, title), "expected it said")
	DevicesViewTest_click(t, &test, button(.EnterPassphrase))
	testing.expect_value(t, state.devices.page, DevicesPage.Passphrase)
	title = "Remove the computer that you do not use any more?"
	testing.expect(t, DevicesViewTest_shows(&test, title), "expected what it is for")
	append(&form.current, KEY_BACKUP_TEST_PASSPHRASE)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	finish(t, &test)
	testing.expect(t, DevicesViewTest_shows(&test, DEVICES_GONE_TEXT), "expected it said")
	State_ownDevicesTick(state)
	testing.expect_value(t, len(buildDeviceRows(state)), 1)
	expectNotice(t, &test, .None)
}

// account.dat is lost. The notice leads to a key backup, can be put off, and whatever needs the
// passphrase leads to the same page, because there is nothing that the passphrase could open.
@(test)
testAMissingKeyCanBePutOff :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop: TestDevice
	initTest(&test, &laptop)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	lock(&test)
	state.config.lockedKey = {}
	expectNotice(t, &test, .KeyMissing)
	DevicesViewTest_settle(&test)
	testing.expect(t, DevicesViewTest_shows(&test, "Choose a key backup…"), "expected what it does")
	DevicesViewTest_click(t, &test, button(.Protect))
	DevicesViewTest_settle(&test)
	testing.expect_value(t, state.devices.page, DevicesPage.Protect)
	testing.expect(t, form.fromBackup, "expected a key backup asked for")
	title := "Take your account's key from a key backup"
	testing.expect(t, DevicesViewTest_shows(&test, title), "expected the page for it")

	State_closeSettings(state)
	DevicesViewTest_click(t, &test, button(.NotNow))
	expectNotice(t, &test, .None)
	State_openDevices(state)
	DevicesViewTest_settle(&test)
	testing.expect(t, DevicesViewTest_shows(&test, "account.dat"), "expected it said in the tab")
	State_closeSettings(state)
	state.config.passphrase_ask_after = e2eeNowUnix() - 1
	expectNotice(t, &test, .KeyMissing)

	State_openDevices(state)
	State_devicesAskRemove(state, laptop.key, .Lost)
	State_devicesRemove(state)
	testing.expect_value(t, state.devices.page, DevicesPage.Remove)
	testing.expect(t, form.fromBackup, "expected a key backup asked for before a removal")
	testing.expect_value(t, form.problem, "Choose the backup file first.")
}

// An account that has had all the devices it can have, on the computer that goes by the account
// key: it cannot get a key of its own, so the account key could not go from it. Everything that
// would take a passphrase says so before that, and nothing changes.
@(test)
testAFullAccountIsRefusedAPassphrase :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop: TestDevice
	initTest(&test, &laptop)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	form := &state.passphrase
	expectNotice(t, &test, .Protect)
	// The page is open while the last ones are added.
	DevicesViewTest_click(t, &test, button(.Protect))
	State_passphraseOwn(state)
	append(&form.fresh, KEY_BACKUP_TEST_PASSPHRASE)
	append(&form.repeat, KEY_BACKUP_TEST_PASSPHRASE)
	at := u64(3_000)
	for len(test.account.devices) < common.DEVICES_EVER_MAX {
		phone := TestDeviceAccount_add(&test.account, at)
		TestDeviceAccount_remove(&test.account, phone, at + 1)
		at += 2
	}
	DevicesViewTest_learn(&test, at)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-confirm"))
	testing.expect_value(t, form.problem, ACCOUNT_PASSPHRASE_NO_PLACE_TEXT)
	testing.expect(t, form.job == nil, "expected no key made")

	State_closeSettings(state)
	expectNotice(t, &test, .None)
	State_openDevices(state)
	DevicesViewTest_settle(&test)
	DevicesViewTest_click(t, &test, ui.idOf("passphrase-protect"))
	DevicesViewTest_settle(&test)
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	said := DevicesViewTest_shows(&test, "No passphrase can be set on this computer.")
	testing.expect(t, said, "expected the reason")
	// The first key backup would set one too.
	testing.expect_value(t, State_keyBackupExportProblem(state), ACCOUNT_PASSPHRASE_NO_PLACE_TEXT)
	DevicesViewTest_click(t, &test, ui.idOf("devices-add"))
	DevicesViewTest_settle(&test)
	said = DevicesViewTest_shows(&test, "No passphrase can be set on this computer.")
	testing.expect(t, said, "expected the reason instead of a passphrase to type")
	testing.expect(t, !hasWidget(&test, ui.idOf("keys-export")), "expected nothing to write")
	DevicesViewTest_click(t, &test, ui.idOf("keys-done"))
	harness := new(HeadlessHarness, context.temp_allocator)
	harness.state = state^
	refusal := headlessUseAccountKey(harness, .Protect, newPassphrase = KEY_BACKUP_TEST_PASSPHRASE)
	testing.expect_value(t, refusal, ACCOUNT_PASSPHRASE_NO_PLACE_TEXT)
	testing.expect(t, !Config_hasPassphrase(state.config), "expected no passphrase")
	testing.expect(t, Config_canSignLists(state.config), "expected the account key still here")

	// Another computer, which has a key of its own, can set one. This one keeps it, and says what
	// that does not do.
	taken := State_takeLockedKey(state, accountTestLock(state.config, u64(e2eeNowUnix())))
	testing.expect_value(t, taken, LockedKeyTaken.Taken)
	testApplyConnectedAs(state, SERVER, SELF, false)
	State_ownDevicesTick(state)
	testing.expect(t, !Config_isLocked(state.config), "expected no place for a key of its own")
	State_openDevices(state)
	DevicesViewTest_settle(&test)
	said = DevicesViewTest_shows(&test, "its key stays on this computer without one")
	testing.expect(t, said, "expected the truth about this computer")
}

// A version before #463 took a passphrase from another computer without asking, and its profile can
// still have that to say. It is said before the passphrase is asked for.
@(test)
testAChangedPassphraseIsSaidFirst :: proc(t: ^testing.T) {
	test: DevicesViewTest
	laptop: TestDevice
	initTest(&test, &laptop)
	defer DevicesViewTest_destroy(&test)
	state := &test.state
	lock(&test, 60)
	Config_setDeviceGone(&state.config, laptop.key)
	expectNotice(t, &test, .Gone)
	state.config.passphrase_changed_at = LockedAccountKey_lockedAt(state.config.lockedKey)
	expectNotice(t, &test, .Changed)
	DevicesViewTest_settle(&test)
	title := "Your account has a new passphrase."
	testing.expect(t, DevicesViewTest_shows(&test, title), "expected it said")
	testing.expect(t, !hasWidget(&test, button(.EnterPassphrase)), "expected one thing at a time")
	DevicesViewTest_click(t, &test, button(.NotNow))
	expectNotice(t, &test, .Gone)
}
