package client

import "../common"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// Settings → Keys as it is drawn and clicked (view_key_backup.odin), on SDL's software renderer:
// no window and no video driver. The clock is the test's: it stands still but where a test, or a
// click that waits for a button to be ready, moves it on.

@(private = "file")
KEYS_RESTORED ::
	"This computer is now a device of your account."

// The section's place in a 1280x600 window, and the pointer in it.
@(private = "file")
KeysViewTest :: struct {
	surface:     ^SDL.Surface,
	renderer:    ^SDL.Renderer,
	ctx:         ui.Context,
	state:       ^State,
	area:        ui.Rect,
	// Draws the whole window instead of the section alone in area.
	wholeWindow: bool,
	// Frames do not take what the job came to.
	jobHeld:     bool,
}

@(private = "file")
KeysViewTest_init :: proc(test: ^KeysViewTest, state: ^State, size := [2]i32{1280, 600}) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(size.x, size.y, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
	ui.Automation_holdClock(test.ctx.automation)
	test.ctx.input.mouseInWindow = true
	test.state = state
	test.area = {432, 132, 480, 444}
}

@(private = "file")
KeysViewTest_destroy :: proc(test: ^KeysViewTest) {
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
}

// One pass of the UI loop: what the job finished first, then a frame with the input so far.
@(private = "file")
KeysViewTest_frame :: proc(test: ^KeysViewTest) {
	if !test.jobHeld {
		State_pollKeyBackup(test.state)
	}
	ui.beginFrame(&test.ctx)
	if test.wholeWindow {
		viewApp(test.state, &test.ctx)
	} else if test.state.settings.tab == .Devices {
		viewDevices(test.state, &test.ctx, test.area)
	} else {
		viewKeyBackup(test.state, &test.ctx, test.area)
	}
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

// Presses at, or lets go there. clicks is 2 for the second half of a double click.
@(private = "file")
KeysViewTest_button :: proc(test: ^KeysViewTest, at: ui.Vec2, down: bool, clicks: u8 = 1) {
	event: SDL.Event
	event.button = SDL.MouseButtonEvent {
		type   = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP,
		button = SDL.BUTTON_LEFT,
		down   = down,
		clicks = clicks,
		x      = at.x,
		y      = at.y,
	}
	_ = ui.handleEvent(&test.ctx, &event)
	KeysViewTest_frame(test)
}

// A click that comes at once, whether what is there is ready or not (ui/guard.odin).
@(private = "file")
KeysViewTest_clickNow :: proc(test: ^KeysViewTest, at: ui.Vec2, clicks: u8 = 1) {
	KeysViewTest_button(test, at, true, clicks)
	KeysViewTest_button(test, at, false, clicks)
	KeysViewTest_frame(test)
}

@(private = "file")
KeysViewTest_click :: proc(test: ^KeysViewTest, at: ui.Vec2) {
	if ui.Automation_heldAt(test.ctx.automation, at) {
		ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
		KeysViewTest_frame(test)
	}
	KeysViewTest_clickNow(test, at)
}

@(private = "file")
KeysViewTest_scroll :: proc(test: ^KeysViewTest, notches: f32) {
	test.ctx.input.mousePos = ui.rectCentre(test.area)
	test.ctx.input.wheel.y = notches
	KeysViewTest_frame(test)
	KeysViewTest_frame(test)
}

@(private = "file")
KeysViewTest_key :: proc(test: ^KeysViewTest, key: SDL.Keycode, repeat: bool) {
	append(&test.ctx.input.events, ui.KeyPress{key = key, repeat = repeat})
	KeysViewTest_frame(test)
}

// Where a widget is, when any of it is in view.
@(private = "file")
KeysViewTest_find :: proc(test: ^KeysViewTest, id: string) -> (rect: ui.Rect, ok: bool) {
	return ui.Automation_findWidget(test.ctx.automation, ui.idOf(id))
}

@(private = "file")
KeysViewTest_shows :: proc(test: ^KeysViewTest, text: string) -> bool {
	for drawn in test.ctx.automation.texts {
		if strings.contains(ui.Automation_text(test.ctx.automation, drawn), text) {
			return true
		}
	}
	return false
}

// Whether what the UI keeps for the next frames has words in it, or some of them as a line: whole
// ones, since the last line of a file's path may be a letter or two.
@(private = "file")
KeysViewTest_keeps :: proc(test: ^KeysViewTest, words: string) -> bool {
	for _, entry in test.ctx.texts {
		if strings.contains(entry.str, words) {
			return true
		}
	}
	spaced := fmt.tprintf(" %s ", words)
	for key in test.ctx.lineTexts {
		if strings.contains(spaced, fmt.tprintf(" %s ", strings.trim_space(key.str))) {
			return true
		}
	}
	return false
}

// Whether the paragraph with text in it is in view from its first line to its last.
@(private = "file")
KeysViewTest_showsWhole :: proc(test: ^KeysViewTest, text: string) -> bool {
	for drawn in test.ctx.automation.texts {
		paragraph := ui.Automation_text(test.ctx.automation, drawn)
		if strings.contains(paragraph, text) {
			height := ui.wrappedTextHeight(&test.ctx, paragraph, drawn.rect.w)
			return drawn.rect.h > height - 1
		}
	}
	return false
}

// Draws until a new page is where it scrolls to by itself.
@(private = "file")
KeysViewTest_settle :: proc(test: ^KeysViewTest) {
	for _ in 0 ..< 4 {
		KeysViewTest_frame(test)
	}
}

// Draws until the job is done and what it came to is on screen.
@(private = "file")
KeysViewTest_wait :: proc(test: ^KeysViewTest) {
	start := time.tick_now()
	for test.state.keyBackup.job != nil {
		assert(time.tick_since(start) < 20 * time.Second, "expected the job to finish")
		time.sleep(time.Millisecond)
		KeysViewTest_frame(test)
	}
	KeysViewTest_settle(test)
}

// Draws until the backup is open.
@(private = "file")
KeysViewTest_opened :: proc(t: ^testing.T, test: ^KeysViewTest) {
	KeysViewTest_wait(test)
	testing.expect_value(t, test.state.keyBackup.importError, "")
	keyBackupTestAnswer(test.state)
}

// Clicks the middle of a widget that is in view.
@(private = "file")
KeysViewTest_clickID :: proc(
	t: ^testing.T,
	test: ^KeysViewTest,
	id: string,
	loc := #caller_location,
) {
	rect, ok := KeysViewTest_find(test, id)
	if testing.expectf(t, ok, "expected %s in view", id, loc = loc) {
		KeysViewTest_click(test, ui.rectCentre(rect))
	}
}

// The same at once, whether it is ready or not. clicks is 2 for the second half of a double click.
@(private = "file")
KeysViewTest_clickIDNow :: proc(
	t: ^testing.T,
	test: ^KeysViewTest,
	id: string,
	clicks: u8,
	loc := #caller_location,
) {
	rect, ok := KeysViewTest_find(test, id)
	if testing.expectf(t, ok, "expected %s in view", id, loc = loc) {
		KeysViewTest_clickNow(test, ui.rectCentre(rect), clicks)
	}
}

// Lets the time pass in which what appeared by itself is held back.
@(private = "file")
KeysViewTest_pass :: proc(test: ^KeysViewTest) {
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	KeysViewTest_frame(test)
}

// Opens the backup in file up to its confirmation, by the page's own button.
@(private = "file")
KeysViewTest_open :: proc(t: ^testing.T, test: ^KeysViewTest, file: string) {
	KeysViewTest_click(test, KeysViewTest_ready(test, file))
	KeysViewTest_opened(t, test)
	testing.expect_value(t, test.state.keyBackup.phase, KeyBackupPhase.Confirming)
}

// The smallest window at 150 %, where little of the section is in view.
@(private = "file")
KeysViewTest_initSmallest :: proc(test: ^KeysViewTest, state: ^State) {
	KeysViewTest_init(test, state, {WINDOW_MIN_WIDTH, WINDOW_MIN_HEIGHT})
	assert(ui.setScale(&test.ctx, 1.5), "expected the fonts at 150 %")
	test.wholeWindow = true
}

// The end of the forms with the file and its passphrase entered, as before a click on Restore….
@(private = "file")
KeysViewTest_ready :: proc(test: ^KeysViewTest, file: string) -> ui.Vec2 {
	State_keyBackupChoose(test.state, file)
	KeysViewTest_scroll(test, -100)
	passphrase := &test.state.keyBackup.importPassphrase
	ui.wipePassword(passphrase)
	append(passphrase, KEY_BACKUP_TEST_PASSPHRASE)
	KeysViewTest_frame(test)
	restore, ok := KeysViewTest_find(test, "keys-restore")
	assert(ok, "expected Restore… in view")
	return ui.rectCentre(restore)
}

// A profile with count servers it has an account on, more than the window can list, opened on
// Settings → Keys, and Alice's backup in file.
@(private = "file")
testKeysState :: proc(root: string, count: int) -> (state: State, file: string) {
	aliceDir, bobDir := keyBackupTestJoin(root, "alice"), keyBackupTestJoin(root, "bob")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	file = keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(alice, aliceDir, file)
	bob := keyBackupTestProfile(bobDir, "Bob", "work server")
	defer Config_deinit(&bob)
	for index in 1 ..< count {
		server := Server {
			id   = 10 + index,
			name = strings.clone(fmt.tprintf("Server %d", index)),
			host = strings.clone(fmt.tprintf("server%d.example", index)),
			port = 12345,
		}
		Server_setPins(&server, bob.servers[0].pinned_server_public_key, "")
		append(&bob.servers, server)
	}
	state = State_initFromConfig(bob)
	state.keyStoreDir = keyStoreDirForProfile(bobDir, bob)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(&state, .Keys)
	return
}

// The confirmation of a profile whose accounts do not fit the window: it opens at its start,
// says what is lost, and neither clicks in the place where Restore… was, nor clicks in any one
// place of its own, nor a held Enter replace the account.
@(test)
testKeyBackupConfirmationIsRead :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_view_confirm")
	defer configTestRemovePathIfExists(root)
	state, file := testKeysState(root, 8)
	defer State_deinit(&state)
	identity := strings.clone(state.config.public_key, context.temp_allocator)
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_init(&test, &state)
	defer KeysViewTest_destroy(&test)
	KeysViewTest_frame(&test)

	// The first place is Restore…'s, the others are in every part of the page.
	restoreAt := KeysViewTest_ready(&test, file)
	KeysViewTest_click(&test, restoreAt)
	KeysViewTest_opened(t, &test)
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect(
		t,
		KeysViewTest_shows(&test, "Replace this profile's account?") &&
		KeysViewTest_shows(&test, "This profile then loses the accounts it has now.") &&
		KeysViewTest_shows(&test, "Bob at home on Home"),
		"expected the confirmation from its start",
	)
	_, confirmShown := KeysViewTest_find(&test, "keys-confirm")
	testing.expect(t, !confirmShown, "expected a page longer than the window")
	for _ in 0 ..< 4 {
		KeysViewTest_click(&test, restoreAt)
	}
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect_value(t, state.config.public_key, identity)

	for repeat in 0 ..< 8 {
		KeysViewTest_key(&test, SDL.K_RETURN, repeat > 0)
		KeysViewTest_key(&test, SDL.K_SPACE, repeat > 0)
	}
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect(t, !form.confirmation.accepted, "expected the box not ticked by a key")

	// At its end, where the buttons are: many clicks in one place, wherever that is.
	KeysViewTest_scroll(&test, -100)
	named := `chat.example.org, named "Home"`
	testing.expect(t, KeysViewTest_shows(&test, named), "expected the address and the name")
	box, boxShown := KeysViewTest_find(&test, "keys-accept")
	confirm: ui.Rect
	confirm, confirmShown = KeysViewTest_find(&test, "keys-confirm")
	assert(boxShown && confirmShown, "expected the box and the button in view")
	testing.expect(t, box.y + box.h <= confirm.y, "expected them apart")
	for place in ([]ui.Rect{confirm, box}) {
		form.confirmation.accepted = false
		for _ in 0 ..< 5 {
			KeysViewTest_click(&test, ui.rectCentre(place))
		}
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
		testing.expect_value(t, state.config.public_key, identity)
	}

	// The two in order do. Neither has moved when the box is ticked.
	form.confirmation.accepted = false
	KeysViewTest_click(&test, ui.rectCentre(box))
	testing.expect(t, form.confirmation.accepted, "expected the box ticked")
	boxAfter, _ := KeysViewTest_find(&test, "keys-accept")
	confirmAfter, _ := KeysViewTest_find(&test, "keys-confirm")
	testing.expect(t, boxAfter == box && confirmAfter == confirm, "expected nothing to move")
	KeysViewTest_click(&test, ui.rectCentre(confirm))
	testing.expect(t, form.restored, "expected the backup restored")
	testing.expect(t, state.config.public_key != identity, "expected Alice")
	testing.expect(t, KeysViewTest_shows(&test, KEYS_RESTORED), "expected it said")
}

// A restore that has to wait for a file of this profile (#449) says so below its button, and the
// same button goes on with it.
@(test)
testKeyBackupThatHasToWaitSaysSo :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc449_view_wait")
	defer configTestRemovePathIfExists(root)
	bob, file := testKeysState(root, 1)
	State_deinit(&bob)
	dir := keyBackupTestJoin(root, "own")
	config := keyBackupTestProfile(dir, "Carol", "home server")
	defer Config_deinit(&config)
	keyBackupTestExport(config, dir, file)
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	state.keyStoreDir = keyStoreDirForProfile(dir, config)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	keyBackupTestRemoved(&state)
	State_openSettings(&state, .Keys)
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_init(&test, &state)
	defer KeysViewTest_destroy(&test)
	KeysViewTest_frame(&test)
	KeysViewTest_open(t, &test, file)
	KeysViewTest_pass(&test)
	keyBackupTestAnswer(&state)
	form.confirmation.accepted = true
	KeysViewTest_settle(&test)
	KeysViewTest_scroll(&test, -100)

	startTestHold(keyStorePathIn(state))
	defer startTestRelease()
	KeysViewTest_clickID(t, &test, "keys-confirm")
	KeysViewTest_settle(&test)
	startTestRelease()
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	said := keyBackupErrorText(.ProfileFileInUse)
	testing.expect(t, KeysViewTest_showsWhole(&test, said), "expected it said in view")
	KeysViewTest_clickID(t, &test, "keys-confirm")
	testing.expect(t, form.restored, "expected the backup restored")

	keyStorePathIn :: proc(state: State) -> string {
		fingerprint := state.config.servers[0].pinned_server_fingerprint
		path := keyStorePath(state.keyStoreDir, fingerprint)
		defer delete(path)
		return strings.clone(path, context.temp_allocator)
	}
}

// Enter held down in the passphrase box, from before the backup opened until long after.
@(test)
testKeyBackupConfirmationHeldEnter :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc84_view_enter")
	defer configTestRemovePathIfExists(root)
	state, file := testKeysState(root, 1)
	defer State_deinit(&state)
	identity := strings.clone(state.config.public_key, context.temp_allocator)
	test: KeysViewTest
	KeysViewTest_init(&test, &state)
	defer KeysViewTest_destroy(&test)
	KeysViewTest_frame(&test)
	KeysViewTest_ready(&test, file)
	input, shown := KeysViewTest_find(&test, "keys-import-passphrase")
	assert(shown, "expected the passphrase box in view")
	KeysViewTest_click(&test, ui.rectCentre(input))
	KeysViewTest_key(&test, SDL.K_RETURN, false)
	testing.expect_value(t, state.keyBackup.phase, KeyBackupPhase.Opening)
	start := time.tick_now()
	for state.keyBackup.job != nil && time.tick_since(start) < 20 * time.Second {
		KeysViewTest_key(&test, SDL.K_RETURN, true)
	}
	for _ in 0 ..< 20 {
		KeysViewTest_key(&test, SDL.K_RETURN, true)
	}
	testing.expect_value(t, state.keyBackup.phase, KeyBackupPhase.Confirming)
	testing.expect_value(t, state.config.public_key, identity)
}

// A new profile loses nothing, but the page still says where HayChat will connect, address
// first, and who may have made the file, and waits for the box.
@(test)
testKeyBackupConfirmationShowsAddresses :: proc(t: ^testing.T) {
	state := State_initFromConfig(Config{})
	defer State_deinit(&state)
	State_openSettings(&state, .Keys)
	form := &state.keyBackup
	contents := testKeyBackupContents()
	delete(contents.servers[1].host)
	contents.servers[1].host = strings.clone("chat.exampl\u0435.org") // a Cyrillic letter
	form.confirmation = State_keyBackupConfirmation(&state, &contents)
	form.phase = .Confirming
	testing.expect(t, form.confirmation.fresh, "expected a new profile")
	test: KeysViewTest
	KeysViewTest_init(&test, &state)
	defer KeysViewTest_destroy(&test)
	KeysViewTest_frame(&test)
	KeysViewTest_frame(&test)
	for text in ([]string {
			"Restore this backup?",
			"HayChat will connect to:",
			`•  chat.example.org, named "Home"`,
			`•  chat.exampl\xd0\xb5.org:4000, named "Never joined"`,
			"Restore only a backup you made yourself.",
		}) {
		testing.expectf(t, KeysViewTest_shows(&test, text), "expected %q", text)
	}
	_, exportShown := KeysViewTest_find(&test, "keys-confirm-export")
	testing.expect(t, !exportShown, "expected nothing worth a backup")
	KeysViewTest_scroll(&test, -100)
	confirm, confirmShown := KeysViewTest_find(&test, "keys-confirm")
	assert(confirmShown, "expected the button in view")
	KeysViewTest_click(&test, ui.rectCentre(confirm))
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	cancel, _ := KeysViewTest_find(&test, "keys-confirm-cancel")
	KeysViewTest_click(&test, ui.rectCentre(cancel))
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
	testing.expect(t, len(form.confirmation.contents.servers) == 0, "expected the backup gone")
}

// While the messages are written the page says what leaving it does. If they cannot be kept here,
// it opens again with the reason at its start, and restores nothing before it was answered.
@(test)
testKeyBackupWithoutMessagesOnThePage :: proc(t: ^testing.T) {
	state := State_initFromConfig(Config{})
	defer State_deinit(&state)
	State_openSettings(&state, .Keys)
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_init(&test, &state)
	defer KeysViewTest_destroy(&test)
	form.phase = .Staging
	KeysViewTest_frame(&test)
	leaving := "If you leave this page before, nothing is restored."
	testing.expect(t, KeysViewTest_shows(&test, leaving), "expected what leaving does")

	contents := testKeyBackupContents()
	contents.messages.present = true
	contents.messages.path = strings.clone("a.hckeys")
	contents.messages.summary = {conversations = 1, bytes = 100}
	form.confirmation = State_keyBackupConfirmation(&state, &contents)
	form.confirmation.withoutMessages = true
	form.phase = .Confirming
	KeysViewTest_frame(&test)
	KeysViewTest_frame(&test)
	for text in ([]string {
			"Restore without the messages?",
			"This profile's storage.key cannot be used",
			"Once it can, start HayChat again",
			"It holds the messages of 1 encrypted conversation",
		}) {
		testing.expectf(t, KeysViewTest_shows(&test, text), "expected %q", text)
	}
	KeysViewTest_scroll(&test, -100)
	testing.expect(t, KeysViewTest_shows(&test, "I made this backup myself"), "expected the box")
	confirm, confirmShown := KeysViewTest_find(&test, "keys-confirm")
	assert(confirmShown, "expected the button in view")
	labelled := false
	for drawn in test.ctx.automation.texts {
		text := ui.Automation_text(test.ctx.automation, drawn)
		labelled ||= text == "Restore without the messages"
	}
	testing.expect(t, labelled, "expected the button to say what it does")
	KeysViewTest_click(&test, ui.rectCentre(confirm))
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
}

// Writes a backup of state with its messages.
@(private = "file")
testKeysExportMessages :: proc(t: ^testing.T, state: ^State, path: string) {
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	_, message := State_collectKeyBackup(state, &contents)
	testing.expect_value(t, message, "")
	keyBackupTestOpen(&contents, state.config)
	export := KeyBackupMessageExport {
		worker = state.messageCache.worker,
	}
	err := keyBackupTestWriteFile(
		&contents,
		KEY_BACKUP_TEST_PASSPHRASE,
		KEY_BACKUP_TEST_PARAMETERS,
		path,
		&export,
	)
	testing.expect_value(t, err, KeyBackupError.None)
}

// Makes a directory with a backup of another account with a message. Frees everything that is
// temp-allocated (cacheTestDirectDeinit), so it comes first in a test.
@(private = "file")
testKeysExportOthers :: proc(t: ^testing.T, prefix: string) -> (root, path: string) {
	name :: "messages.hckeys"
	kept := strings.clone(configTestCreateTempDir(prefix))
	defer delete(kept)
	{
		direct: CacheTestDirect
		cacheTestDirectInit(t, &direct, "hc85_view_others")
		defer testReleaseLock(t, &directMessageSendBridgeTestMutex)
		defer cacheTestDirectDeinit(&direct)
		cacheTestDirectSend(&direct, "one")
		cacheTestDirectPage(&direct, direct.rows[:])
		cacheTestPump(&direct.bob)
		importTestExport(&direct.bob, keyBackupTestJoin(kept, name))
	}
	return strings.clone(kept, context.temp_allocator), keyBackupTestJoin(kept, name)
}

// Copies the backup in file with its last chunk damaged, and returns the copy.
@(private = "file")
testKeysDamaged :: proc(file: string) -> string {
	backup := keyBackupTestReadFile(file)
	backup[len(backup) - 1] ~= 1
	damaged := strings.concatenate({file, ".damaged"}, context.temp_allocator)
	assert(os.write_entire_file(damaged, backup) == nil, "expected a damaged copy")
	return damaged
}

// A backup with messages (#85) on the page: the box and the size at the export, and at a backup
// of this account the button that only adds them, which stands out and needs no box ticked.
@(test)
testKeyBackupMessagesOnThePage :: proc(t: ^testing.T) {
	direct: CacheTestDirect
	cacheTestDirectInit(t, &direct, "hc85_view_backup")
	defer cacheTestDirectDeinit(&direct)
	outside := configTestCreateTempDir("hc85_view_backup_outside")
	defer configTestRemovePathIfExists(outside)
	state := &direct.bob
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	cacheTestDirectSend(&direct, "one")
	cacheTestDirectPage(&direct, direct.rows[:])
	cacheTestPump(state)
	path := keyBackupTestJoin(outside, "bob.hckeys")
	test: KeysViewTest
	KeysViewTest_init(&test, state)
	defer KeysViewTest_destroy(&test)

	State_openSettings(state, .Keys)
	KeysViewTest_frame(&test)
	_, boxShown := KeysViewTest_find(&test, "keys-export-messages")
	testing.expect(t, !boxShown, "expected no box before the size is known")
	cacheTestPump(state)
	KeysViewTest_frame(&test)
	KeysViewTest_frame(&test)
	KeysViewTest_scroll(&test, -2)
	size := attachmentSizeText(u64(State_keyBackupMessageBytes(state)))
	label := fmt.tprintf("Include my messages (%s)", size)
	testing.expectf(t, KeysViewTest_shows(&test, label), "expected %q", label)
	KeysViewTest_clickID(t, &test, "keys-export-messages")
	testing.expect(t, state.keyBackup.leaveOutMessages, "expected them left out")
	KeysViewTest_clickID(t, &test, "keys-export-messages")
	testing.expect(t, !state.keyBackup.leaveOutMessages, "expected them taken along")

	testKeysExportMessages(t, state, path)
	importTestForget(state, direct.root)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(state, .Keys)
	KeysViewTest_frame(&test)
	KeysViewTest_click(&test, KeysViewTest_ready(&test, path))
	KeysViewTest_opened(t, &test)
	held := "It holds the messages of 1 encrypted conversation ("
	testing.expect(t, KeysViewTest_shows(&test, held), "expected what the backup holds")
	// This computer has the account already, so there is nothing else to do with the backup.
	testing.expect(t, KeysViewTest_shows(&test, KEY_BACKUP_ACTIVE_NOTE), "expected it said")
	_, acceptShown := KeysViewTest_find(&test, "keys-accept")
	testing.expect(t, !acceptShown, "expected no restore")
	// The other button goes back to the backup, but not with what is known of others (#367).
	keyBackupTestRemoved(state)
	State_keyBackupCancel(state)
	KeysViewTest_frame(&test)
	KeysViewTest_click(&test, KeysViewTest_ready(&test, path))
	KeysViewTest_opened(t, &test)
	for text in ([]string {
			"servers you added since then are forgotten.",
			"What this computer knows of your contacts and encrypted rooms stays.",
		}) {
		testing.expectf(t, KeysViewTest_shows(&test, text), "expected %q", text)
	}
	KeysViewTest_scroll(&test, -100)
	accept := "I accept that newer names and servers are forgotten"
	testing.expectf(t, KeysViewTest_shows(&test, accept), "expected %q", accept)
	KeysViewTest_scroll(&test, 100)
	state.messageCache.worker.lastReport = time.tick_now()
	KeysViewTest_clickID(t, &test, "keys-add-messages")
	KeysViewTest_opened(t, &test)
	testing.expect_value(t, state.keyBackup.added.result.messages, 1)
	// In view without scrolling, though the button was pressed on another page.
	testing.expect(t, KeysViewTest_shows(&test, "1 message was added."), "expected the result")
	// The cache was empty before that, and an export would take the message along again: the box
	// is back at once, not with the worker's next report.
	MessageCacheWorker_pump(state.messageCache.worker, false)
	State_pollMessageCache(state)
	KeysViewTest_frame(&test)
	KeysViewTest_scroll(&test, 100)
	KeysViewTest_scroll(&test, -2)
	_, boxShown = KeysViewTest_find(&test, "keys-export-messages")
	testing.expect(t, boxShown, "expected the box back with the messages")
	testing.expect(t, !state.keyBackup.restored, "expected nothing else restored")

	// A restore that fails after the confirmation says so in view, too.
	KeysViewTest_click(&test, KeysViewTest_ready(&test, path))
	KeysViewTest_opened(t, &test)
	KeysViewTest_scroll(&test, -100)
	KeysViewTest_clickID(t, &test, "keys-accept")
	fileWriteTestHook = keyBackupTestConfigFails
	defer fileWriteTestHook = nil
	KeysViewTest_clickID(t, &test, "keys-confirm")
	fileWriteTestHook = nil
	KeysViewTest_frame(&test)
	reason := keyBackupErrorText(.ProfileWriteFailed)
	testing.expect_value(t, state.keyBackup.importError, reason)
	testing.expect(t, KeysViewTest_shows(&test, reason), "expected the reason in view")
}

// "Saved to …" and what went wrong are at the end of a form that is longer than the smallest
// window at 150 % scale (#310): the page scrolls to them.
@(test)
testKeyBackupResultIsInView :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc310_view_result")
	defer configTestRemovePathIfExists(root)
	state, _ := testKeysState(root, 1)
	defer State_deinit(&state)
	form := &state.keyBackup

	test: KeysViewTest
	KeysViewTest_initSmallest(&test, &state)
	defer KeysViewTest_destroy(&test)
	export :: proc(test: ^KeysViewTest) {
		State_requestKeyBackupExport(test.state, nil)
		KeysViewTest_wait(test)
	}
	KeysViewTest_settle(&test)
	testing.expect(t, KeysViewTest_shows(&test, "Back up your keys"), "expected the section")

	export(&test)
	testing.expect_value(t, form.exportError, keyBackupErrorText(.PassphraseTooShort))
	testing.expect(t, KeysViewTest_shows(&test, "at least 12"), "expected the refusal in view")
	testing.expect_value(t, form.scrollTo, KeyBackupResult.None)

	append(&form.exportPassphrase, KEY_BACKUP_TEST_PASSPHRASE)
	append(&form.exportRepeat, KEY_BACKUP_TEST_PASSPHRASE)
	KeysViewTest_scroll(&test, 100)
	testing.expect(t, KeysViewTest_shows(&test, "Back up your keys"), "expected the page's start")
	file := keyBackupTestJoin(root, "a backup.hckeys")
	FileDialogQueue_setNextSavePath(State_fileDialogs(&state), file)
	export(&test)
	testing.expect_value(t, form.exportedPath, file)
	testing.expect(t, KeysViewTest_shows(&test, "Saved to"), "expected \"Saved to …\" in view")
	testing.expect(t, KeysViewTest_shows(&test, "has your account."), "expected the whole note")
	// Once: the user can scroll away.
	KeysViewTest_scroll(&test, 100)
	KeysViewTest_settle(&test)
	testing.expect(t, KeysViewTest_shows(&test, "Back up your keys"), "expected the page left alone")

	State_keyBackupOpen(&state)
	KeysViewTest_settle(&test)
	testing.expect(
		t,
		KeysViewTest_shows(&test, "Choose the backup file first."),
		"expected the import's refusal in view",
	)
}

// The same for what became of adding the messages (#85): where the page begins, on the page of a
// restore too. It is not pulled into view while the user looks at something else, but then it is
// there the next time.
@(test)
testKeyBackupAddedIsInView :: proc(t: ^testing.T) {
	direct: CacheTestDirect
	cacheTestDirectInit(t, &direct, "hc85_view_added")
	defer cacheTestDirectDeinit(&direct)
	outside := configTestCreateTempDir("hc85_view_added_outside")
	defer configTestRemovePathIfExists(outside)
	state := &direct.bob
	cacheTestDirectSend(&direct, "one")
	cacheTestDirectPage(&direct, direct.rows[:])
	cacheTestPump(state)
	path := keyBackupTestJoin(outside, "bob.hckeys")
	testKeysExportMessages(t, state, path)
	importTestForget(state, direct.root)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(state, .Keys)
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_initSmallest(&test, state)
	defer KeysViewTest_destroy(&test)
	KeysViewTest_settle(&test)
	beginning :: "Back up your keys"

	// A damaged backup is called that before it is used, and after.
	KeysViewTest_open(t, &test, testKeysDamaged(path))
	before :: "A part of these messages is damaged. All that can be read is used."
	testing.expect(t, KeysViewTest_showsWhole(&test, before), "expected the damage in view")
	KeysViewTest_scroll(&test, -3)
	KeysViewTest_clickID(t, &test, "keys-add-messages")
	KeysViewTest_wait(&test)
	testing.expect(t, form.added.result.isDamaged, "expected the damage found")
	after :: "A part of the backup is damaged"
	testing.expect(t, KeysViewTest_showsWhole(&test, after), "expected it in view")
	testing.expect_value(t, form.scrollTo, KeyBackupResult.None)
	testing.expect(t, form.added.isSeen, "expected it seen")
	KeysViewTest_scroll(&test, -100)
	KeysViewTest_settle(&test)
	testing.expect(t, !KeysViewTest_shows(&test, after), "expected the page left alone")

	// The user reads on while the messages are added.
	added :: "1 message was added."
	KeysViewTest_open(t, &test, path)
	test.jobHeld = true
	State_keyBackupAddOnly(state)
	KeysViewTest_settle(&test)
	doing := KeysViewTest_shows(&test, "Adding the backup's messages…")
	testing.expect(t, doing, "expected the page from its start")
	KeysViewTest_scroll(&test, -100)
	test.jobHeld = false
	KeysViewTest_wait(&test)
	testing.expect_value(t, form.added.result.messages, 1)
	testing.expect(t, !KeysViewTest_shows(&test, added), "expected the page left alone")
	_, restoreShown := KeysViewTest_find(&test, "keys-restore")
	testing.expect(t, restoreShown, "expected the end of the page still in view")
	testing.expect(t, !form.added.isSeen, "expected it not seen")
	for shown in ([]bool{true, false}) {
		State_closeSettings(state)
		KeysViewTest_settle(&test)
		State_openSettings(state, .Keys)
		KeysViewTest_settle(&test)
		testing.expect_value(t, KeysViewTest_showsWhole(&test, added), shown)
		testing.expect_value(t, form.added.isSeen, shown)
		KeysViewTest_scroll(&test, -100)
		KeysViewTest_settle(&test)
		testing.expect(t, !KeysViewTest_shows(&test, added), "expected it shown once")
	}

	// The progress line was half in view, or Settings were closed before it was done.
	present :: "This computer has them already."
	for closed in ([]bool{false, true}) {
		KeysViewTest_open(t, &test, path)
		test.jobHeld = true
		State_keyBackupAddOnly(state)
		KeysViewTest_settle(&test)
		KeysViewTest_scroll(&test, closed ? -100 : -0.4)
		if closed {
			State_closeSettings(state)
		}
		test.jobHeld = false
		KeysViewTest_wait(&test)
		if closed {
			testing.expect(t, form.added.isDone && !form.added.isSeen, "expected it kept")
			State_openSettings(state, .Keys)
			KeysViewTest_settle(&test)
		}
		testing.expect(t, KeysViewTest_showsWhole(&test, present), "expected all of it in view")
	}

	// Nor does it matter whether anything else was typed on the page since it was opened.
	KeysViewTest_open(t, &test, path)
	test.jobHeld = true
	State_keyBackupAddOnly(state)
	State_closeSettings(state)
	State_keyBackupForget(state)
	State_openSettings(state, .Keys)
	KeysViewTest_settle(&test)
	KeysViewTest_scroll(&test, -100)
	test.jobHeld = false
	KeysViewTest_wait(&test)
	testing.expect(t, !KeysViewTest_shows(&test, present), "expected the page left alone")
	State_closeSettings(state)
	KeysViewTest_settle(&test)
	State_openSettings(state, .Keys)
	KeysViewTest_settle(&test)
	testing.expect(t, KeysViewTest_showsWhole(&test, present), "expected it in view then")

	// The section opens at its top, where a short result is in view by itself. One that is higher
	// than the view never is as a whole: it is shown from its start, and only once as well.
	KeysViewTest_open(t, &test, path)
	test.jobHeld = true
	State_keyBackupAddOnly(state)
	KeysViewTest_settle(&test)
	KeysViewTest_scroll(&test, -100)
	test.jobHeld = false
	KeysViewTest_wait(&test)
	testing.expect(t, form.added.isDone && !form.added.isSeen, "expected it done and not seen")
	form.added.result = {
		messages  = 1,
		removed   = 1,
		refused   = 1,
		isDamaged = true,
	}
	for problem in MessageCacheImportProblem {
		form.added.result.skipped[problem] = problem == .None ? 0 : 1
	}
	for shown in ([]bool{true, false}) {
		State_closeSettings(state)
		KeysViewTest_settle(&test)
		State_openSettings(state, .Keys)
		KeysViewTest_settle(&test)
		testing.expect_value(t, KeysViewTest_shows(&test, added), shown)
		testing.expect(t, !KeysViewTest_showsWhole(&test, added), "expected it too high to fit")
		testing.expect_value(t, form.added.isSeen, shown)
		testing.expect_value(t, form.scrollTo, KeyBackupResult.None)
	}

	// After a restore: together with the note that says so, and before the warning, whose page
	// the messages do not scroll.
	keyBackupTestRemoved(state)
	KeysViewTest_open(t, &test, path)
	State_keyBackupToggleAccepted(state)
	KeysViewTest_scroll(&test, -100)
	KeysViewTest_clickID(t, &test, "keys-confirm")
	// The sessions ended, and the job waits for the next one.
	testApplyConnectedAs(state, state.config.servers[0].id, DM_E2EE_TEST_BOB, false)
	KeysViewTest_wait(&test)
	testing.expect(t, form.restored && form.added.isDone, "expected both done")
	for text in ([]string{KEYS_RESTORED, present}) {
		testing.expectf(t, KeysViewTest_showsWhole(&test, text), "expected %q in view", text)
	}
	testing.expect(t, !KeysViewTest_shows(&test, beginning), "expected nothing below the warning")
}

// What was confirmed and did not work is said where the page begins, once, and what the form says
// after that where it always does. A page that asks again begins with the reason.
@(test)
testKeyBackupConfirmedResultIsInView :: proc(t: ^testing.T) {
	for what in ([]string{"changed", "storage"}) {
		root, path := testKeysExportOthers(t, fmt.tprintf("hc85_view_%s", what))
		defer configTestRemovePathIfExists(root)
		state, _ := testKeysState(root, 1)
		defer State_deinit(&state)
		profile := keyBackupTestJoin(root, "bob")
		state.messageCacheDir = messageCacheDirForProfile(profile, state.config)
		form := &state.keyBackup
		test: KeysViewTest
		KeysViewTest_initSmallest(&test, &state)
		defer KeysViewTest_destroy(&test)
		KeysViewTest_settle(&test)
		if what == "storage" {
			storageKeyPath := keyBackupTestJoin(profile, STORAGE_KEY_FILE_NAME)
			assert(os.make_directory(storageKeyPath) == nil, "expected a directory")
			path = testKeysDamaged(path)
		}

		KeysViewTest_open(t, &test, path)
		title :: "Replace this profile's account?"
		testing.expect(t, KeysViewTest_showsWhole(&test, title), "expected the page's start")
		if what == "changed" {
			messages := form.confirmation.contents.messages
			whole := keyBackupTestReadFile(path)
			assert(os.write_entire_file(path, whole[:messages.offset]) == nil, "expected it cut")
		}
		State_keyBackupToggleAccepted(&state)
		KeysViewTest_scroll(&test, -100)
		test.jobHeld = true
		KeysViewTest_clickID(t, &test, "keys-confirm")
		testing.expect_value(t, form.phase, KeyBackupPhase.Staging)
		if what == "storage" {
			test.jobHeld = false
			KeysViewTest_wait(&test)
			testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
			for text in ([]string{"Restore without the messages?", "storage.key cannot be used"}) {
				testing.expectf(t, KeysViewTest_showsWhole(&test, text), "expected %q", text)
			}
			KeysViewTest_scroll(&test, -6)
			testing.expect(t, KeysViewTest_shows(&test, "It holds the messages"), "expected both")
			// Nothing of these messages is used.
			used := KeysViewTest_shows(&test, "All that can be read is used.")
			testing.expect(t, !used, "expected no word about their damage")
			continue
		}

		// It is looked for even by who scrolled away: this is what the page was waiting for.
		testing.expect(
			t,
			KeysViewTest_showsWhole(&test, KEY_BACKUP_STAGING_NOTE),
			"expected what goes on in view",
		)
		KeysViewTest_scroll(&test, -100)
		test.jobHeld = false
		KeysViewTest_wait(&test)
		changed := keyBackupErrorText(.BackupChanged)
		testing.expect_value(t, form.importError, changed)
		testing.expect(t, KeysViewTest_showsWhole(&test, changed), "expected the reason in view")
		testing.expect_value(t, form.scrollTo, KeyBackupResult.None)
		KeysViewTest_scroll(&test, -100)
		KeysViewTest_settle(&test)
		testing.expect(t, !KeysViewTest_shows(&test, changed), "expected the page left alone")

		// The form's own words are at its end again, by its button and by the file dialog.
		KeysViewTest_clickID(t, &test, "keys-restore")
		KeysViewTest_settle(&test)
		short := keyBackupErrorText(.PassphraseTooShort)
		testing.expect_value(t, form.importError, short)
		testing.expect(t, KeysViewTest_showsWhole(&test, short), "expected the refusal in view")
		_, restoreShown := KeysViewTest_find(&test, "keys-restore")
		testing.expect(t, restoreShown, "expected it next to its button")
		form.confirmedFailed = true
		KeysViewTest_scroll(&test, 100)
		answer := FileDialogAnswer{kind = .OpenKeyBackup, error = "no portal"}
		State_keyBackupDialogAnswered(&state, &answer)
		KeysViewTest_settle(&test)
		testing.expect(t, KeysViewTest_showsWhole(&test, "no portal"), "expected it in view")
		_, restoreShown = KeysViewTest_find(&test, "keys-restore")
		testing.expect(t, restoreShown, "expected it next to its button, too")
	}
}

// #311: pages that open by themselves when a job is done, in a window that shows all of them. What
// comes to lie under the pointer takes neither the second half of a double click nor a click in
// the first half second, and a page that asks something else holds its buttons back again.
@(test)
testKeyBackupHoldsClicksBack :: proc(t: ^testing.T) {
	root, path := testKeysExportOthers(t, "hc85_view_guard_bob")
	defer configTestRemovePathIfExists(root)
	state, _ := testKeysState(root, 1)
	defer State_deinit(&state)
	identity := strings.clone(state.config.public_key, context.temp_allocator)
	profile := keyBackupTestJoin(root, "bob")
	state.messageCacheDir = messageCacheDirForProfile(profile, state.config)
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_init(&test, &state, {1280, 1500})
	defer KeysViewTest_destroy(&test)
	test.area = {432, 20, 480, 1460}
	KeysViewTest_frame(&test)

	// The second half of the double click on Restore…, at once and late, and single clicks.
	KeysViewTest_open(t, &test, path)
	for clicks in ([]u8{2, 1}) {
		form.confirmation.accepted = false
		KeysViewTest_clickIDNow(t, &test, "keys-accept", clicks)
		testing.expect(t, !form.confirmation.accepted, "expected the box held back")
		KeysViewTest_clickIDNow(t, &test, "keys-confirm-export", clicks)
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
		form.confirmation.accepted = true
		KeysViewTest_clickIDNow(t, &test, "keys-confirm", clicks)
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	}
	testing.expect_value(t, state.config.public_key, identity)
	// Cancel changes nothing, and is ready.
	KeysViewTest_clickIDNow(t, &test, "keys-confirm-cancel", 1)
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
	KeysViewTest_open(t, &test, path)
	KeysViewTest_pass(&test)
	form.confirmation.accepted = true
	KeysViewTest_clickIDNow(t, &test, "keys-confirm", 2)
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)

	// Confirmed at last. Done would give the restore up, and Stop too.
	KeysViewTest_pass(&test)
	test.jobHeld = true
	KeysViewTest_clickIDNow(t, &test, "keys-confirm", 1)
	testing.expect_value(t, form.phase, KeyBackupPhase.Staging)
	start := time.tick_now()
	for State_keyBackupPercent(&state) < 0 && time.tick_since(start) < 20 * time.Second {
		time.sleep(time.Millisecond)
	}
	KeysViewTest_frame(&test)
	KeysViewTest_clickIDNow(t, &test, "keys-stop", 2)
	testing.expect(t, !sync.atomic_load(&form.job.progress.cancelled), "expected it to go on")
	KeysViewTest_clickIDNow(t, &test, "keys-done", 2)
	testing.expect(t, state.settingsOpen, "expected Settings open")

	// The warning on the page that opens then is there to be read.
	test.jobHeld = false
	KeysViewTest_wait(&test)
	testing.expect(t, form.restored, "expected the backup restored")
	KeysViewTest_clickIDNow(t, &test, "keys-done", 2)
	testing.expect(t, state.settingsOpen && form.restored, "expected the warning still there")
	KeysViewTest_pass(&test)
	KeysViewTest_clickIDNow(t, &test, "keys-done", 1)
	testing.expect(t, !state.settingsOpen, "expected Settings closed")
}

// The same when the page asks again whether to restore the rest, so soon that the window drew no
// other page between the two.
@(test)
testKeyBackupHoldsTheNextQuestionBack :: proc(t: ^testing.T) {
	root, path := testKeysExportOthers(t, "hc85_view_next_bob")
	defer configTestRemovePathIfExists(root)
	state, _ := testKeysState(root, 1)
	defer State_deinit(&state)
	profile := keyBackupTestJoin(root, "bob")
	state.messageCacheDir = messageCacheDirForProfile(profile, state.config)
	storageKeyPath := keyBackupTestJoin(profile, STORAGE_KEY_FILE_NAME)
	assert(os.make_directory(storageKeyPath) == nil, "expected a directory")
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_init(&test, &state, {1280, 1500})
	defer KeysViewTest_destroy(&test)
	test.area = {432, 20, 480, 1460}
	KeysViewTest_frame(&test)

	KeysViewTest_open(t, &test, path)
	KeysViewTest_pass(&test)
	State_keyBackupToggleAccepted(&state)
	State_keyBackupConfirm(&state)
	start := time.tick_now()
	for form.job != nil {
		State_pollKeyBackup(&state)
		assert(time.tick_since(start) < 20 * time.Second, "expected the job to finish")
		time.sleep(time.Millisecond)
	}
	KeysViewTest_frame(&test)
	testing.expect(t, form.confirmation.withoutMessages, "expected the other question")
	form.confirmation.accepted = true
	// A single click first: an ignored one holds the button back for longer by itself.
	for clicks in ([]u8{1, 2}) {
		KeysViewTest_clickIDNow(t, &test, "keys-confirm", clicks)
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	}
	KeysViewTest_pass(&test)
	KeysViewTest_clickIDNow(t, &test, "keys-confirm", 1)
	testing.expect(t, form.restored, "expected the rest restored")
}

// The same for the button that only adds the messages, which needs no box ticked, and for Stop,
// which would undo it.
@(test)
testKeyBackupHoldsOnlyAddBack :: proc(t: ^testing.T) {
	direct: CacheTestDirect
	cacheTestDirectInit(t, &direct, "hc85_view_only_add")
	defer cacheTestDirectDeinit(&direct)
	outside := configTestCreateTempDir("hc85_view_only_add_outside")
	defer configTestRemovePathIfExists(outside)
	state := &direct.bob
	cacheTestDirectSend(&direct, "one")
	cacheTestDirectPage(&direct, direct.rows[:])
	cacheTestPump(state)
	path := keyBackupTestJoin(outside, "bob.hckeys")
	testKeysExportMessages(t, state, path)
	form := &state.keyBackup
	form.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(state, .Keys)
	test: KeysViewTest
	KeysViewTest_init(&test, state, {1280, 1500})
	defer KeysViewTest_destroy(&test)
	test.area = {432, 20, 480, 1460}
	KeysViewTest_frame(&test)

	KeysViewTest_open(t, &test, path)
	for clicks in ([]u8{2, 1}) {
		KeysViewTest_clickIDNow(t, &test, "keys-add-messages", clicks)
		testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	}
	KeysViewTest_pass(&test)
	test.jobHeld = true
	KeysViewTest_clickIDNow(t, &test, "keys-add-messages", 1)
	testing.expect_value(t, form.phase, KeyBackupPhase.Adding)
	KeysViewTest_clickIDNow(t, &test, "keys-stop", 2)
	testing.expect(t, !sync.atomic_load(&form.job.progress.cancelled), "expected it to go on")
	KeysViewTest_pass(&test)
	KeysViewTest_clickIDNow(t, &test, "keys-stop", 1)
	testing.expect(t, sync.atomic_load(&form.job.progress.cancelled), "expected it stopped")
	test.jobHeld = false
	KeysViewTest_wait(&test)
	testing.expect(t, form.added.isDone, "expected it said what was done")
}

// Settings → Devices → Add a computer…: a file with a passphrase that HayChat suggests and the user
// types once. Without the messages it says what will be missing, and leaving forgets the words.
@(test)
testAddAComputer :: proc(t: ^testing.T) {
	direct: CacheTestDirect
	cacheTestDirectInit(t, &direct, "hc86_view_add")
	defer cacheTestDirectDeinit(&direct)
	outside := configTestCreateTempDir("hc86_view_add_outside")
	defer configTestRemovePathIfExists(outside)
	state := &direct.bob
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	cacheTestDirectSend(&direct, "one")
	cacheTestDirectPage(&direct, direct.rows[:])
	cacheTestPump(state)
	test: KeysViewTest
	KeysViewTest_init(&test, state)
	defer KeysViewTest_destroy(&test)
	test.area = {432, 20, 480, 1200}
	form := &state.keyBackup

	State_openDevices(state)
	KeysViewTest_settle(&test)
	KeysViewTest_clickID(t, &test, "devices-add")
	cacheTestPump(state)
	KeysViewTest_settle(&test)
	words := strings.clone(string(form.exportPassphrase[:]), context.temp_allocator)
	testing.expect_value(t, strings.count(words, " "), PASSPHRASE_WORDS - 1)
	testing.expect(t, KeysViewTest_shows(&test, words), "expected the words on screen")
	testing.expect(t, KeysViewTest_keeps(&test, words), "expected them kept while they are")
	_, typesFirst := KeysViewTest_find(&test, "keys-export-passphrase")
	testing.expect(t, !typesFirst, "expected them typed once")
	size := attachmentSizeText(u64(State_keyBackupMessageBytes(state)))
	step := fmt.tprintf("your contacts and your messages (%s)", size)
	testing.expectf(t, KeysViewTest_shows(&test, step), "expected %q", step)

	KeysViewTest_clickID(t, &test, "keys-other-words")
	testing.expect(t, string(form.exportPassphrase[:]) != words, "expected other words")
	KeysViewTest_frame(&test)
	testing.expect(t, !KeysViewTest_keeps(&test, words), "expected nothing of the first ones")
	append(&form.exportRepeat, words)
	KeysViewTest_clickID(t, &test, "keys-export")
	testing.expect(
		t,
		KeysViewTest_shows(&test, "These are not the five words above"),
		"expected the other words asked for",
	)

	KeysViewTest_clickID(t, &test, "keys-export-messages")
	KeysViewTest_frame(&test)
	testing.expect(
		t,
		KeysViewTest_shows(&test, KEY_BACKUP_WITHOUT_OWN_MESSAGES_NOTE),
		"expected what is missing then",
	)
	KeysViewTest_clickID(t, &test, "keys-export-messages")

	// The user's own passphrase is typed twice, and leaving the page wipes what is on it.
	KeysViewTest_clickID(t, &test, "keys-own-passphrase")
	testing.expect(t, !form.suggested && len(form.exportPassphrase) == 0, "expected an empty field")
	KeysViewTest_frame(&test)
	_, typesFirst = KeysViewTest_find(&test, "keys-export-passphrase")
	testing.expect(t, typesFirst, "expected both fields")
	State_keyBackupSuggest(state)
	KeysViewTest_frame(&test)
	KeysViewTest_clickID(t, &test, "keys-done")
	KeysViewTest_frame(&test)
	testing.expect(t, !form.suggested && form.exportPassphrase == nil, "expected the words gone")

	// The Keys tab has the same form, and gets nothing of what was on this page.
	for ownPassphrase in ([?]bool{false, true}) {
		State_openDevices(state)
		KeysViewTest_settle(&test)
		KeysViewTest_clickID(t, &test, "devices-add")
		KeysViewTest_settle(&test)
		words = strings.clone(string(form.exportPassphrase[:]), context.temp_allocator)
		if ownPassphrase {
			KeysViewTest_clickID(t, &test, "keys-own-passphrase")
			words = "typed on the other page"
			append(&form.exportPassphrase, words)
		}
		State_selectSettingsTab(state, .Keys)
		testing.expect(t, !form.suggested && form.exportPassphrase == nil, "expected it forgotten")
		KeysViewTest_frame(&test)
		_, typesFirst = KeysViewTest_find(&test, "keys-export-passphrase")
		testing.expect(t, typesFirst, "expected the tab's own two fields")
		testing.expect(t, !KeysViewTest_keeps(&test, words), "expected nothing of it kept")
	}
	State_selectSettingsTab(state, .Devices)
	testing.expect_value(t, state.devices.page, DevicesPage.List)

	// The file, and with it the account's passphrase.
	KeysViewTest_settle(&test)
	KeysViewTest_clickID(t, &test, "devices-add")
	KeysViewTest_settle(&test)
	file := keyBackupTestJoin(outside, "bob.hckeys")
	ui.wipePassword(&form.exportRepeat)
	append(&form.exportRepeat, ..form.exportPassphrase[:])
	passphrase := strings.clone(string(form.exportPassphrase[:]), context.temp_allocator)
	FileDialogQueue_setNextSavePath(State_fileDialogs(state), file)
	KeysViewTest_clickID(t, &test, "keys-export")
	KeysViewTest_wait(&test)
	testing.expect_value(t, form.exportError, "")
	testing.expect_value(t, form.exportedPath, file)
	testing.expect(t, KeysViewTest_shows(&test, ADD_COMPUTER_SAVED_NOTE), "expected what comes next")
	testing.expect(t, !form.suggested && len(form.exportPassphrase) == 0, "expected the words gone")
	testing.expect(t, !KeysViewTest_keeps(&test, passphrase), "expected nothing of them kept")
	testing.expect_value(t, len(state.config.key_backups), 1)
	testing.expect_value(t, state.config.key_backups[0].path, file)
	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	testing.expect_value(t, keyBackupReadFile(file, passphrase, &contents), KeyBackupError.None)
	testing.expect(t, contents.messages.present, "expected the messages in the file")
	KeysViewTest_clickID(t, &test, "keys-add-computer-done")
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	testing.expect(t, Config_hasPassphrase(state.config), "expected the account's passphrase")

	// From now on it is that one, typed once.
	KeysViewTest_clickID(t, &test, "devices-add")
	KeysViewTest_settle(&test)
	testing.expect(t, !form.suggested && len(form.exportPassphrase) == 0, "expected no words")
	_, ownShown := KeysViewTest_find(&test, "keys-own-passphrase")
	_, repeatShown := KeysViewTest_find(&test, "keys-export-repeat")
	testing.expect(t, !ownShown && !repeatShown, "expected one field")
	append(&form.exportPassphrase, "not the account's")
	FileDialogQueue_setNextSavePath(State_fileDialogs(state), file)
	KeysViewTest_clickID(t, &test, "keys-export")
	KeysViewTest_wait(&test)
	testing.expect_value(t, form.exportError, ACCOUNT_PASSPHRASE_WRONG_TEXT)
	testing.expect_value(t, len(state.config.key_backups), 1)
	ui.wipePassword(&form.exportPassphrase)
	append(&form.exportPassphrase, passphrase)
	FileDialogQueue_setNextSavePath(State_fileDialogs(state), file)
	KeysViewTest_clickID(t, &test, "keys-export")
	KeysViewTest_wait(&test)
	testing.expect_value(t, form.exportError, "")
	testing.expect_value(t, form.exportedPath, file)
}

// A restore asks on the page what became of the computer that wrote the file, and which one goes
// when there are five. Nothing is preselected, and it goes on only with an answer to each. Then it
// says what this computer has now.
@(test)
testARestoreAsksOnThePage :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_view_restore")
	defer configTestRemovePathIfExists(root)
	aliceDir := keyBackupTestJoin(root, "alice")
	alice := keyBackupTestProfile(aliceDir, "Alice", "home server")
	defer Config_deinit(&alice)
	known, _ := Config_deviceLists(alice, context.temp_allocator)
	account := TestDeviceAccount {
		devices = known.devices,
	}
	account.first.privateKey, _ = common.identityPrivateKeyFromHex(alice.private_key)
	account.first.key, _ = Config_deviceKey(alice)
	now := u64(time.time_to_unix(time.now()))
	last: TestDevice
	for index in 1 ..< common.DEVICES_ACTIVE_MAX {
		last = TestDeviceAccount_add(&account, u64(index * DEVICE_DAY_SECONDS))
	}
	lists := [1][]u8{TestDeviceAccount_list(account, now)}
	_, learnt := Config_learnDeviceLists(&alice, lists[:], now)
	assert(learnt && Config_isFull(alice), "expected five computers")
	Config_nameDevice(&alice, last.key, "Kitchen")
	file := keyBackupTestJoin(root, "alice.hckeys")
	keyBackupTestExport(alice, aliceDir, file)

	bobDir := keyBackupTestJoin(root, "bob")
	bob := keyBackupTestProfile(bobDir, "Bob", "work server")
	defer Config_deinit(&bob)
	state := State_initFromConfig(bob)
	defer State_deinit(&state)
	delete(state.keyStoreDir)
	state.keyStoreDir = keyStoreDirForProfile(bobDir, bob)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(&state, .Keys)
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_init(&test, &state, {1280, 1600})
	defer KeysViewTest_destroy(&test)
	test.area = {432, 20, 480, 1500}
	KeysViewTest_frame(&test)
	KeysViewTest_click(&test, KeysViewTest_ready(&test, file))
	KeysViewTest_wait(&test)
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect(t, KeysViewTest_shows(&test, KEY_BACKUP_WRITER_QUESTION), "expected it asked")
	testing.expect(t, !KeysViewTest_shows(&test, "This file is"), "expected a new file")
	testing.expect_value(t, form.confirmation.writer, KeyBackupWriterAnswer.None)
	replaceShown := KeysViewTest_shows(&test, KEY_BACKUP_REPLACE_QUESTION)
	testing.expect(t, !replaceShown, "expected one question after the other")
	form.confirmation.age = 5 * 7 * DEVICE_DAY_SECONDS
	KeysViewTest_frame(&test)
	KeysViewTest_clickID(t, &test, "keys-accept")
	testing.expect(t, form.confirmation.accepted, "expected the box ticked")
	KeysViewTest_clickID(t, &test, "keys-confirm")
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	testing.expect(
		t,
		KeysViewTest_shows(&test, "This file is 5 weeks old. Messages from these 5 weeks can"),
		"expected how old it is",
	)

	KeysViewTest_clickID(t, &test, "keys-writer-in-use")
	testing.expect(t, KeysViewTest_shows(&test, KEY_BACKUP_REPLACE_QUESTION), "expected five of them")
	KeysViewTest_clickID(t, &test, "keys-confirm")
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	buffer: [common.DEVICES_ACTIVE_MAX]common.DeviceEntry
	offered := KeyBackupConfirmation_replaceable(&form.confirmation, &buffer)
	testing.expect_value(t, len(offered), common.DEVICES_ACTIVE_MAX - 1)
	place := -1
	for device, index in offered {
		testing.expect(t, device.deviceKey != account.first.key, "expected the one in use kept")
		if device.deviceKey == last.key {
			place = index
		}
	}
	testing.expect(t, KeysViewTest_shows(&test, "Kitchen, added on 1970-01-05"), "expected its name")
	rect, found := ui.Automation_findWidget(test.ctx.automation, ui.idOf("keys-replace", place))
	assert(found, "expected the computer in view")
	KeysViewTest_click(&test, ui.rectCentre(rect))
	testing.expect(t, KeysViewTest_shows(&test, DEVICES_CHOICE_TEXT), "expected what comes of it")
	// The other answer makes room by itself. It leads to another question.
	KeysViewTest_clickID(t, &test, "keys-writer-gone")
	testing.expect(t, form.confirmation.removed == nil, "expected nothing else removed")
	testing.expect(t, !keyBackupIsAnswered(form.confirmation), "expected it asked what became of it")
	testing.expect(t, KeysViewTest_shows(&test, "Was it lost or stolen?"), "expected the question")
	KeysViewTest_clickID(t, &test, "remove-lost")
	madeOn := localDayText(form.confirmation.contents.createdAt)
	testing.expect(t, KeysViewTest_shows(&test, madeOn), "expected the day of the file")
	KeysViewTest_clickID(t, &test, "remove-day")
	clear(&form.confirmation.removal.day)
	KeysViewTest_frame(&test)
	testing.expect(t, KeysViewTest_shows(&test, DEVICE_DAY_BAD_TEXT), "expected the day asked for")
	KeysViewTest_clickID(t, &test, "keys-confirm")
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	KeysViewTest_clickID(t, &test, "remove-unused")
	testing.expect(
		t,
		KeysViewTest_shows(&test, DEVICE_REMOVAL_SELL_TEXT),
		"expected what comes of it",
	)
	replaceShown = KeysViewTest_shows(&test, KEY_BACKUP_REPLACE_QUESTION)
	testing.expect(t, !replaceShown, "expected no other question")
	testing.expect(t, keyBackupIsAnswered(form.confirmation), "expected it to go on now")
	KeysViewTest_clickID(t, &test, "keys-writer-in-use")
	KeysViewTest_click(&test, ui.rectCentre(rect))
	KeysViewTest_clickID(t, &test, "keys-confirm")
	KeysViewTest_wait(&test)
	testing.expect(t, form.restored, form.importError)
	for text in ([]string {
			"This computer is now a device of your account. You are Alice here, on 2 servers.",
			"The file had no encrypted messages in it",
			KEY_BACKUP_DONE_WITH_FILE_NOTE,
		}) {
		testing.expectf(t, KeysViewTest_shows(&test, text), "expected %q", text)
	}
	testing.expect(
		t,
		!KeysViewTest_shows(&test, KEY_BACKUP_WRITER_GOES_NOTE),
		"expected both computers to stay",
	)
	for device in State_ownDeviceLists(&state).devices {
		testing.expect_value(t, device.removedAt != 0, device.deviceKey == last.key)
	}

	// Now it is one of the account's computers, so the file has nothing for it.
	State_closeSettings(&state)
	KeysViewTest_frame(&test)
	State_openSettings(&state, .Keys)
	KeysViewTest_frame(&test)
	KeysViewTest_click(&test, KeysViewTest_ready(&test, file))
	KeysViewTest_wait(&test)
	testing.expect(
		t,
		KeysViewTest_shows(&test, KEY_BACKUP_ACTIVE_NOTE) &&
		KeysViewTest_shows(&test, KEY_BACKUP_ACTIVE_WITHOUT_MESSAGES_NOTE),
		"expected nothing to restore",
	)
	for id in ([]string{"keys-accept", "keys-confirm", "keys-add-messages", "keys-writer-gone"}) {
		_, shown := KeysViewTest_find(&test, id)
		testing.expectf(t, !shown, "expected no %s", id)
	}
	KeysViewTest_clickID(t, &test, "keys-confirm-cancel")
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
}

// Somebody whose only computer was stolen has a key backup left. The restore locks the computer
// out, and then says the same and asks for the same as after a removal in Settings → Devices.
//
// The file can be from an earlier computer than the stolen one, which it does not know. So the
// question names the computer that it is about, and the page after the restore lists the others
// that are still on the account when a server has told of them.
@(test)
testARestoreAfterTheComputerWasStolen :: proc(t: ^testing.T) {
	root := configTestCreateTempDir("hc86_view_stolen")
	defer configTestRemovePathIfExists(root)
	state, file := testKeysState(root, 1)
	defer State_deinit(&state)
	state.passphrase.parameters = KEY_BACKUP_TEST_PARAMETERS
	form := &state.keyBackup
	test: KeysViewTest
	KeysViewTest_init(&test, &state, {1280, 1600})
	defer KeysViewTest_destroy(&test)
	test.area = {432, 20, 480, 1500}
	KeysViewTest_frame(&test)
	KeysViewTest_click(&test, KeysViewTest_ready(&test, file))
	KeysViewTest_wait(&test)
	writer := form.confirmation.contents.device
	form.confirmation.contents.createdAt -= 60 // It was made a while ago.
	assert(len(form.confirmation.contents.devices) == 1, "expected one computer in the file")
	inFile := &form.confirmation.contents.devices[0]
	made := localDayText(form.confirmation.contents.createdAt)
	added: string
	for device in form.confirmation.known.devices {
		if device.deviceKey == writer {
			added = messageDeviceDate(device.addedAt)
		}
	}
	unnamed := fmt.tprintf(
		"It has no name and was added on %s. The file was made on %s.",
		added,
		made,
	)
	KeysViewTest_frame(&test)
	testing.expectf(t, KeysViewTest_shows(&test, unnamed), "expected %q", unnamed)
	delete(inFile.name)
	inFile.name = strings.clone("Old tower")
	KeysViewTest_frame(&test)
	named := fmt.tprintf("It is Old tower, added on %s. The file was made on %s.", added, made)
	testing.expectf(t, KeysViewTest_shows(&test, named), "expected %q", named)
	KeysViewTest_clickID(t, &test, "keys-writer-gone")
	KeysViewTest_frame(&test)
	testing.expect(t, KeysViewTest_shows(&test, KEY_BACKUP_WRITER_ONLY_NOTE), "expected the note")
	KeysViewTest_clickID(t, &test, "remove-lost")
	KeysViewTest_clickID(t, &test, "keys-accept")
	KeysViewTest_clickID(t, &test, "keys-confirm")
	KeysViewTest_wait(&test)
	testing.expect(t, form.restored, form.importError)
	testing.expect(
		t,
		!KeysViewTest_shows(&test, KEY_BACKUP_WRITER_GOES_NOTE),
		"expected the computer to be gone already",
	)
	testing.expect(t, State_ownDeviceIsRemoved(&state, writer), "expected it off the account")
	lost, isLost := State_lostDevice(&state, writer)
	testing.expect(t, isLost && lost.since > 0, "expected it called lost, since the file was made")

	KeysViewTest_clickID(t, &test, "keys-done")
	testing.expect_value(t, state.settings.tab, SettingsTab.Devices)
	testing.expect_value(t, state.devices.page, DevicesPage.LockedOut)
	KeysViewTest_frame(&test)
	// No server knows of it before the first sign-in.
	testing.expect(t, KeysViewTest_shows(&test, "is removed from your account."), "expected it said")
	testing.expect(t, KeysViewTest_shows(&test, "HayChat is not signed in to"), "expected it said")
	// The file cannot say whether that computer has the key only locked since.
	warned := KeysViewTest_shows(&test, DEVICE_REMOVAL_UNSURE_WARNING)
	testing.expect(t, warned, "expected the warning")
	testing.expect(t, KeysViewTest_shows(&test, DEVICES_OTHERS_AWAITED_TEXT), "expected it said")
	testing.expect(t, !KeysViewTest_shows(&test, DEVICES_OTHERS_TEXT), "expected none yet")

	// The first sign-in brings a laptop, which was added after the file was made.
	laptop := testDevice()
	accountTestAddDevice(&state.config, laptop.key, u64(e2eeNowUnix()) + 60)
	assert(State_nameDevice(&state, laptop.key, "Laptop"), "expected a name")
	KeysViewTest_frame(&test)
	testing.expect(t, KeysViewTest_shows(&test, DEVICES_OTHERS_TEXT), "expected the others")
	testing.expect(t, KeysViewTest_shows(&test, "Laptop"), "expected the laptop")
	for row, index in buildDeviceRows(&state) {
		id := ui.idOf("others-remove", index)
		rect, canRemove := ui.Automation_findWidget(test.ctx.automation, id)
		testing.expect_value(t, canRemove, !row.isThis)
		if row.deviceKey == laptop.key {
			KeysViewTest_click(&test, ui.rectCentre(rect))
			break
		}
	}
	testing.expect_value(t, state.devices.page, DevicesPage.Remove)
	testing.expect_value(t, state.devices.device, laptop.key)
	State_showLockedOut(&state, writer)
	KeysViewTest_frame(&test)
	// The account has the passphrase of the file since.
	KeysViewTest_clickID(t, &test, "contacts-later")
	testing.expect_value(t, state.devices.page, DevicesPage.List)

	// The user takes the server out. Then nobody has told any list, and the page still cannot know.
	for &server in state.config.servers {
		Server_deinit(&server)
	}
	clear(&state.config.servers)
	warning := State_deviceRemovalWarning(&state, writer)
	testing.expect_value(t, warning, DEVICE_REMOVAL_UNSURE_WARNING)
}

// How old a file is, in words.
@(test)
testKeyBackupAgeText :: proc(t: ^testing.T) {
	Case :: struct {
		days: i64,
		text: string,
	}
	for test in ([]Case {
			{0, ""},
			{1, "1 day"},
			{2, "2 days"},
			{13, "13 days"},
			{14, "2 weeks"},
			{62, "8 weeks"},
			{63, "2 months"},
			{729, "24 months"},
			{730, "2 years"},
		}) {
		testing.expect_value(t, keyBackupAgeText(test.days * DEVICE_DAY_SECONDS), test.text)
	}
	testing.expect_value(t, keyBackupAgeText(DEVICE_DAY_SECONDS - 1), "")
}
