package client

import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// Settings → Storage (view_storage.odin) as it is drawn and clicked, and what removing a server
// takes from this device. On SDL's software renderer: no window and no video driver.

@(private = "file")
STORAGE_TEST_UNLISTED :: "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"

@(private = "file")
StorageViewTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	state:    State,
	root:     string,
}

// Bob's profile with a cache of his server, which the pumped worker looks after, and of one that
// is no longer in the list.
@(private = "file")
StorageViewTest_init :: proc(test: ^StorageViewTest, name: string) {
	test.root = configTestCreateTempDir(name)
	dir := keyBackupTestJoin(test.root, "bob")
	config := keyBackupTestProfile(dir, "Bob", "home server")
	defer Config_deinit(&config)
	keyBackupTestAddCache(dir, config, strings.repeat("x", 2048, context.temp_allocator))
	storageKeyData := storageKeyEncode(StorageKey(7))
	storageKeyPath := keyBackupTestJoin(dir, STORAGE_KEY_FILE_NAME)
	assert(os.write_entire_file(storageKeyPath, storageKeyData[:]) == nil, "expected a key")
	unlisted := keyBackupTestJoin(dir, MESSAGE_CACHE_DIR_NAME, STORAGE_TEST_UNLISTED)
	assert(os.make_directory(unlisted) == nil, "expected a directory")
	path := keyBackupTestJoin(unlisted, "r5.hcmsgs")
	assert(os.write_entire_file(path, "messages") == nil, "expected a cache file")
	test.state = State_initFromConfig(config)
	test.state.keyStoreDir = keyStoreDirForProfile(dir, config)
	test.state.messageCacheDir = messageCacheDirForProfile(dir, config)
	test.state.messageCache.unthreaded = true

	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(1280, 600, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
	test.ctx.input.mouseInWindow = true
}

@(private = "file")
StorageViewTest_destroy :: proc(test: ^StorageViewTest) {
	State_deinit(&test.state)
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
	configTestRemovePathIfExists(test.root)
	free_all(context.temp_allocator)
}

@(private = "file")
StorageViewTest_frame :: proc(test: ^StorageViewTest) {
	if test.state.messageCache.worker != nil {
		cacheTestPump(&test.state)
	}
	ui.beginFrame(&test.ctx)
	viewStorage(&test.state, &test.ctx, {432, 100, 480, 480})
	ui.endFrame(&test.ctx)
	ui.Input_reset(&test.ctx.input)
}

@(private = "file")
StorageViewTest_click :: proc(
	t: ^testing.T,
	test: ^StorageViewTest,
	id: string,
	index: int,
	loc := #caller_location,
) {
	rect, ok := ui.Automation_findWidget(test.ctx.automation, ui.idOf(id, index))
	if !testing.expectf(t, ok, "expected %s in view", id, loc = loc) {
		return
	}
	input := &test.ctx.input
	input.mousePos = ui.rectCentre(rect)
	input.mousePressed[.Left], input.mouseDown[.Left] = true, true
	StorageViewTest_frame(test)
	input.mouseReleased[.Left], input.mouseDown[.Left] = true, false
	StorageViewTest_frame(test)
	StorageViewTest_frame(test)
}

@(private = "file")
StorageViewTest_shows :: proc(test: ^StorageViewTest, text: string) -> bool {
	for drawn in test.ctx.automation.texts {
		if strings.contains(ui.Automation_text(test.ctx.automation, drawn), text) {
			return true
		}
	}
	return false
}

@(test)
testStorageDeletesOneServersMessages :: proc(t: ^testing.T) {
	test: StorageViewTest
	StorageViewTest_init(&test, "hc85_storage_view")
	defer StorageViewTest_destroy(&test)
	state := &test.state
	home := state.config.servers[0].pinned_server_fingerprint
	homeFile := keyBackupTestJoin(state.messageCacheDir, home, "d2.hcmsgs")
	State_openSettings(state, .Storage)
	StorageViewTest_frame(&test)
	StorageViewTest_frame(&test)
	testing.expect(
		t,
		StorageViewTest_shows(&test, "Home: 2.0 KB") &&
		StorageViewTest_shows(&test, "A server that is not in your list (01234567…): 8 bytes"),
		"expected both servers with their sizes",
	)

	row := state.messageCache.usage[0].fingerprint == home ? 0 : 1
	StorageViewTest_click(t, &test, "storage-delete", row)
	testing.expect_value(t, state.storage.confirming, home)
	StorageViewTest_click(t, &test, "storage-delete-cancel", row)
	testing.expect_value(t, state.storage.confirming, "")
	testing.expect(t, os.exists(homeFile), "expected nothing deleted yet")

	StorageViewTest_click(t, &test, "storage-delete", row)
	StorageViewTest_click(t, &test, "storage-delete-confirm", row)
	testing.expect(t, !os.exists(homeFile), "expected the messages deleted")
	testing.expect_value(t, len(state.messageCache.usage), 1)
	testing.expect(
		t,
		!StorageViewTest_shows(&test, "Home:") && StorageViewTest_shows(&test, "01234567…"),
		"expected only the other server left",
	)
	StorageViewTest_click(t, &test, "storage-delete", 0)
	StorageViewTest_click(t, &test, "storage-delete-confirm", 0)
	testing.expect(t, StorageViewTest_shows(&test, STORAGE_EMPTY_NOTE), "expected none left")

	// A confirmation does not outlive the page.
	State_storageAskDelete(state, home)
	State_openSettings(state, .Storage)
	testing.expect_value(t, state.storage.confirming, "")
}

// Removing a server takes its messages, which its confirmations say with the size, unless another
// server in the list has the same key and with it the same files.
@(test)
testRemovingAServerTakesItsMessages :: proc(t: ^testing.T) {
	test: StorageViewTest
	StorageViewTest_init(&test, "hc85_remove_server")
	defer StorageViewTest_destroy(&test)
	state := &test.state
	home := state.config.servers[0].pinned_server_fingerprint
	homeFile := keyBackupTestJoin(state.messageCacheDir, home, "d2.hcmsgs")
	first, second := state.config.servers[0].id, state.config.servers[1].id
	State_messageCacheRequestUsage(state)
	cacheTestPump(state)
	testing.expect_value(t, State_messageCacheRemovalSize(state, first), "2.0 KB")
	testing.expect_value(t, State_messageCacheRemovalSize(state, second), "")
	testing.expect(t, State_messageCacheGoesWithServer(state, first), "expected its own files")

	State_openContextMenu(state, ServerMenuTarget{first}, {10, 10})
	state.contextMenu.confirmRemove = true
	entries := buildContextMenu(state, {}).entries
	text := fmt.tprintf(
		"%s, with 2.0 KB of messages on this device",
		CONTEXT_MENU_CONFIRM_REMOVE_TEXT,
	)
	testing.expect_value(t, entries[len(entries) - 1].label, text)

	key := strings.clone(state.config.servers[0].pinned_server_public_key, context.temp_allocator)
	fingerprint := strings.clone(home, context.temp_allocator)
	Server_setPins(&state.config.servers[1], key, fingerprint)
	testing.expect(t, !State_messageCacheGoesWithServer(state, first), "expected them shared")
	State_settingsRemoveServer(state, first)
	cacheTestPump(state)
	testing.expect(t, os.exists(homeFile), "expected the other server's messages kept")
	State_settingsRemoveServer(state, second)
	cacheTestPump(state)
	testing.expect(t, !os.exists(homeFile), "expected the last server's messages deleted")
}

// An older build that saves config.json drops the fields it does not know; the storage key is not
// one of them.
@(test)
testStorageKeyIsNotInTheConfig :: proc(t: ^testing.T) {
	test: StorageViewTest
	StorageViewTest_init(&test, "hc85_storage_key_file")
	defer StorageViewTest_destroy(&test)
	dir := State_profileDir(&test.state)
	path := keyBackupTestJoin(dir, STORAGE_KEY_FILE_NAME)
	before := keyBackupTestReadFile(path)
	configPath := keyBackupTestJoin(dir, "config.json")
	assert(writeConfigFile(configPath, test.state.config), "expected the config saved")
	testing.expect_value(t, string(keyBackupTestReadFile(path)), string(before))
	config := string(keyBackupTestReadFile(configPath))
	testing.expect(t, !strings.contains(config, "storage"), "expected no storage key in it")
	testing.expect_value(t, len(before), STORAGE_KEY_FILE_SIZE)
}
