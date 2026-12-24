package client

import "core:fmt"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// Settings → Keys as it is drawn and clicked (view_key_backup.odin), on SDL's software renderer:
// no window and no video driver.

// The section's place in a 1280x600 window, and the pointer in it.
@(private = "file")
KeysViewTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	state:    ^State,
	area:     ui.Rect,
}

@(private = "file")
KeysViewTest_init :: proc(test: ^KeysViewTest, state: ^State) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(1280, 600, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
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
	State_pollKeyBackup(test.state)
	ui.beginFrame(&test.ctx)
	viewKeyBackup(test.state, &test.ctx, test.area)
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

@(private = "file")
KeysViewTest_click :: proc(test: ^KeysViewTest, at: ui.Vec2) {
	input := &test.ctx.input
	input.mousePos = at
	input.mousePressed[.Left], input.mouseDown[.Left] = true, true
	KeysViewTest_frame(test)
	input.mouseReleased[.Left], input.mouseDown[.Left] = true, false
	KeysViewTest_frame(test)
	KeysViewTest_frame(test)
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

// Draws until the backup is open.
@(private = "file")
KeysViewTest_opened :: proc(t: ^testing.T, test: ^KeysViewTest) {
	start := time.tick_now()
	for test.state.keyBackup.job != nil {
		assert(time.tick_since(start) < 20 * time.Second, "expected the job to finish")
		time.sleep(time.Millisecond)
		KeysViewTest_frame(test)
	}
	KeysViewTest_frame(test)
	testing.expect_value(t, test.state.keyBackup.importError, "")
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
	testing.expect(t, KeysViewTest_shows(&test, "Your keys are restored."), "expected it said")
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
	confirm, confirmShown := KeysViewTest_find(&test, "keys-confirm")
	assert(confirmShown, "expected the button in view")
	KeysViewTest_click(&test, ui.rectCentre(confirm))
	testing.expect_value(t, form.phase, KeyBackupPhase.Confirming)
	cancel, _ := KeysViewTest_find(&test, "keys-confirm-cancel")
	KeysViewTest_click(&test, ui.rectCentre(cancel))
	testing.expect_value(t, form.phase, KeyBackupPhase.Idle)
	testing.expect(t, len(form.confirmation.contents.servers) == 0, "expected the backup gone")
}

// While the messages are written the page says what leaving it does. If they cannot be kept here, it
// opens again with the reason at its start, and restores nothing before it was answered.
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
			"I made this backup myself",
		}) {
		testing.expectf(t, KeysViewTest_shows(&test, text), "expected %q", text)
	}
	KeysViewTest_scroll(&test, -100)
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

// A backup with messages (#85) on the page: the box and the size at the export, and at a backup
// of this account the button that only adds them, which stands out and needs no box ticked.
@(test)
testKeyBackupMessagesOnThePage :: proc(t: ^testing.T) {
	direct: CacheTestDirect
	cacheTestDirectInit(&direct, "hc85_view_backup")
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
	click :: proc(t: ^testing.T, test: ^KeysViewTest, id: string, loc := #caller_location) {
		rect, ok := KeysViewTest_find(test, id)
		if testing.expectf(t, ok, "expected %s in view", id, loc = loc) {
			KeysViewTest_click(test, ui.rectCentre(rect))
		}
	}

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
	click(t, &test, "keys-export-messages")
	testing.expect(t, state.keyBackup.leaveOutMessages, "expected them left out")
	click(t, &test, "keys-export-messages")
	testing.expect(t, !state.keyBackup.leaveOutMessages, "expected them taken along")

	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	_, message := State_collectKeyBackup(state, &contents)
	testing.expect_value(t, message, "")
	export := KeyBackupMessageExport {
		worker = state.messageCache.worker,
	}
	err := keyBackupWriteFile(
		&contents,
		KEY_BACKUP_TEST_PASSPHRASE,
		KEY_BACKUP_TEST_PARAMETERS,
		path,
		&export,
	)
	testing.expect_value(t, err, KeyBackupError.None)
	importTestForget(state, direct.root)
	state.keyBackup.parameters = KEY_BACKUP_TEST_PARAMETERS
	State_openSettings(state, .Keys)
	KeysViewTest_frame(&test)
	KeysViewTest_click(&test, KeysViewTest_ready(&test, path))
	KeysViewTest_opened(t, &test)
	held := "It holds the messages of 1 encrypted conversation ("
	testing.expect(t, KeysViewTest_shows(&test, held), "expected what the backup holds")
	state.messageCache.worker.lastReport = time.tick_now()
	click(t, &test, "keys-add-messages")
	KeysViewTest_opened(t, &test)
	testing.expect_value(t, state.keyBackup.added.result.messages, 1)
	// In view without scrolling, though the button was pressed on another page.
	testing.expect(t, KeysViewTest_shows(&test, "1 message was added."), "expected the result")
	// The cache was empty before that, and an export would take the message along again: the box
	// is back at once, not with the worker's next report.
	MessageCacheWorker_pump(state.messageCache.worker, false)
	State_pollMessageCache(state)
	KeysViewTest_frame(&test)
	KeysViewTest_frame(&test)
	_, boxShown = KeysViewTest_find(&test, "keys-export-messages")
	testing.expect(t, boxShown, "expected the box back with the messages")
	testing.expect(t, !state.keyBackup.restored, "expected nothing else restored")

	// A restore that fails after the confirmation says so in view, too.
	KeysViewTest_click(&test, KeysViewTest_ready(&test, path))
	KeysViewTest_opened(t, &test)
	KeysViewTest_scroll(&test, -100)
	click(t, &test, "keys-accept")
	fileWriteTestHook = keyBackupTestConfigFails
	defer fileWriteTestHook = nil
	click(t, &test, "keys-confirm")
	fileWriteTestHook = nil
	KeysViewTest_frame(&test)
	reason := keyBackupErrorText(.ProfileWriteFailed)
	testing.expect_value(t, state.keyBackup.importError, reason)
	testing.expect(t, KeysViewTest_shows(&test, reason), "expected the reason in view")
}
