package client

import "../common"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "ui"
import SDL "vendor:sdl3"

// Make a new account… (#468, new_account.odin): what of the old account is left, on the disk and in
// the client, whatever happens in between, and what the servers and the account's other computers
// hear of it. Against a real server: dev/new-account-proof.sh.

@(private = "file")
NEW_NAME :: "Alice 2"

// ── The account ──────────────────────────────────────────────────

// The server does not let two accounts have one name, so the new one has another from the start.
@(test)
testTheNewAccountHasAnotherName :: proc(t: ^testing.T) {
	long := strings.repeat("n", common.NICKNAME_MAX_BYTES, context.temp_allocator)
	umlauts := strings.repeat("ü", common.NICKNAME_MAX_BYTES / 2, context.temp_allocator)
	cases := [][2]string {
		{"anna", "anna 2"},
		{"anna 2", "anna 3"},
		{"anna 999", "anna 1000"},
		{"anna 1000", "anna 1000 2"},
		{"anna 1", "anna 1 2"},
		{"anna 02", "anna 02 2"},
		{"anna +2", "anna +2 2"},
		{"anna b", "anna b 2"},
		{"2", "2 2"},
		{long, fmt.tprintf("%s 2", long[:len(long) - 2])},
		{umlauts, fmt.tprintf("%s 2", umlauts[:len(umlauts) - 2])},
	}
	for entry in cases {
		name := newAccountName(entry[0])
		testing.expect_value(t, name, entry[1])
		testing.expectf(t, common.nicknameIsValid(name), "%q is no name", name)
	}
	testing.expect_value(t, newAccountName(""), "")
}

// Every entry of config.json is one that the new account has too, one that it has its own of, or
// one that only the old account had. When this fails for a new entry: decide which, and say so in
// docs/client-configuration.md, "A New Account". What is not about the account stays by itself.
// What is has to go in Config_deinitDevices or keyBackupMakeConfig, as it does for a restore.
@(private = "file")
KEPT := [?]string {
	"config_version",
	"voice_input_device",
	"voice_listen_only",
	"voice_output_device",
	"voice_mode",
	"voice_ptt_key",
	"voice_ptt_global",
	"voice_vad_threshold_db",
	"voice_input_gain",
	"voice_output_volume",
	"voice_bitrate",
	"voice_noise_suppression",
	"voice_echo_cancellation",
	"video_screen_resolution",
	"video_screen_fps",
	"register_url_handler",
	"remove_photo_details",
	"picture_auto_load",
	"picture_play_animations",
	"video_camera_device",
	"video_camera_resolution",
	"video_camera_fps",
	"video_receive_cameras",
	"video_picture_in_picture",
	"share_sound",
	"servers.name",
	"servers.short_name",
	"servers.host",
	"servers.port",
	"servers.pinned_server_public_key",
	"servers.pinned_server_fingerprint",
	"servers.user_voice",
	"servers.video_screen_restore_token",
}
@(private = "file")
OWN := [?]string {
	"private_key",
	"public_key",
	"display_name",
	"servers",
	"restored_key_stores", // Until they are in place.
	"encryption_private_key",
	"encryption_public_key",
	"encryption_key_signature",
	"encryption_key_created_at",
	"encryption_kem_seed",
	"device_lists",
	"own_devices",
	"servers.id",
	"servers.display_name",
}
@(private = "file")
GONE := [?]string {
	"device_private_key",
	"account_key_successor",
	"told_device_names",
	"lost_devices",
	"older_encryption_keys",
	"key_backups",
	"account_key_locked",
	"locked_key_devices",
	"passphrase_changed_at",
	"offered_locked_key",
	"offered_key_refused_at",
	"passphrase_ask_after",
	"passphrase_files_after",
	"passphrase_seek_after",
	"passphrase_try_after",
	"servers.use_invite_code",
	"servers.picture_rooms",
	"servers.picture_people",
	"servers.picture_server_key",
	"servers.copy_question_after",
	"servers.own_devices_awaited",
}

// The values of config.json, a server's first ones as "servers.KEY", as text. Temporary.
@(private = "file")
entriesOf :: proc(config: Config) -> map[string]string {
	data, encodeErr := configEncode(config)
	assert(encodeErr == nil, fmt.tprintf("expected the config written, got %v", encodeErr))
	defer delete(data)
	context.allocator = context.temp_allocator
	value, parseErr := json.parse(data)
	assert(parseErr == .None, "expected the config read")
	entries := make(map[string]string)
	object := value.(json.Object)
	textOf :: proc(value: json.Value) -> string {
		text, err := json.marshal(value, {sort_maps_by_key = true})
		assert(err == nil, "expected the value written")
		return string(text)
	}
	for key, entry in object {
		entries[key] = textOf(entry)
	}
	for key, entry in object["servers"].(json.Array)[0].(json.Object) {
		entries[fmt.aprintf("servers.%s", key)] = textOf(entry)
	}
	return entries
}

@(private = "file")
isNothing :: proc(value: string) -> bool {
	return slice.contains([]string{"", `""`, "0", "0.0", "false", "[]", "{}", "null"}, value)
}

@(private = "file")
keysOf :: proc(keys: ^[dynamic]string, type: typeid, prefix: string) {
	for field in reflect.struct_fields_zipped(type) {
		tag := reflect.struct_tag_get(field.tag, "json")
		if tag != "-" {
			append(keys, fmt.tprintf("%s%s", prefix, field.name))
		}
	}
}

@(test)
testEveryEntryOfTheConfigIsDecided :: proc(t: ^testing.T) {
	old := testFullConfig()
	defer Config_deinit(&old)
	hex := strings.clone(old.encryption_private_key, context.temp_allocator)
	append(
		&old.told_device_names,
		ConfigToldName{strings.clone(hex), strings.clone(hex), strings.clone("Desk"), 5, 6},
	)
	append(&old.lost_devices, strings.clone(hex))
	append(
		&old.older_encryption_keys,
		ConfigOlderKey{strings.clone(hex), strings.clone(old.encryption_kem_seed), 7},
	)
	append(&old.key_backups, ConfigKeyBackup{path = strings.clone("/media/alice.hckeys")})
	old.account_key_locked = true
	old.passphrase_changed_at = 11
	old.offered_locked_key = strings.clone(hex)
	old.offered_key_refused_at = 12
	old.passphrase_ask_after = 13
	old.passphrase_files_after = 14
	old.passphrase_seek_after = 15
	old.passphrase_try_after = 16
	old.unknown = strings.clone(`"from_a_later_version": "of Alice"`)
	old.servers[0].copy_question_after = 17
	old.servers[0].own_devices_awaited = true
	old.servers[0].unknown = strings.clone(`"from_a_later_version": "at home"`)

	contents: KeyBackupContents
	defer KeyBackupContents_deinit(&contents)
	testing.expect_value(t, newAccountContents(&contents, old, NEW_NAME), KeyBackupError.None)
	next, err := keyBackupMakeConfig(&contents, old)
	defer Config_deinit(&next)
	testing.expect_value(t, err, KeyBackupError.None)

	before, after := entriesOf(old), entriesOf(next)
	keys := make([dynamic]string, context.temp_allocator)
	keysOf(&keys, Config, "")
	keysOf(&keys, Server, "servers.")
	testing.expect_value(t, len(keys), len(KEPT) + len(OWN) + len(GONE))
	for key in keys {
		was, is := before[key], after[key]
		isKept := slice.contains(KEPT[:], key)
		// For a setting that is on by default, false is a value.
		testing.expectf(t, !isNothing(was) || (isKept && len(was) > 0), "%s: no value", key)
		switch {
		case isKept:
			testing.expectf(t, was == is, "%s was %s and is %s", key, was, is)
		case slice.contains(OWN[:], key):
			testing.expectf(t, was != is && !isNothing(is), "%s is still %s", key, is)
		case slice.contains(GONE[:], key):
			testing.expectf(t, isNothing(is), "%s was %s and is %s", key, was, is)
		case:
			testing.expectf(t, false, "%s is not decided", key)
		}
	}
	testing.expect_value(t, next.unknown, "")
	testing.expect_value(t, next.servers[0].unknown, "")
	testing.expect_value(t, len(next.servers), len(old.servers))
	testing.expect_value(t, next.servers[0].display_name, "Alice at home 2")
	testing.expect_value(t, next.servers[1].display_name, "")
	testing.expect_value(t, next.display_name, NEW_NAME)
}

// ── On the disk ──────────────────────────────────────────────────

// Parts of what only the old account has, to look for in the files.
@(private = "file")
Traces :: [dynamic]string

@(private = "file")
bytesOf :: proc(hex: string) -> []u8 {
	bytes := make([]u8, len(hex) / 2, context.temp_allocator)
	assert(common.decodeHexIntoBuffer(hex, bytes), "expected hex")
	return bytes
}

@(private = "file")
tracesOf :: proc(config: Config, accountKey: common.IdentityPrivateKeyBytes) -> Traces {
	traces := make(Traces, context.temp_allocator)
	add :: proc(traces: ^Traces, secret: string) {
		if len(secret) > 0 {
			append(traces, strings.clone(secret, context.temp_allocator))
			append(traces, string(bytesOf(secret)))
		}
	}
	add(&traces, config.private_key)
	add(&traces, config.public_key)
	add(&traces, config.device_private_key)
	add(&traces, config.encryption_private_key)
	add(&traces, config.encryption_public_key)
	add(&traces, config.encryption_kem_seed)
	add(&traces, config.offered_locked_key)
	for list in config.device_lists {
		add(&traces, list)
	}
	// What the key store has: the contact's keys, the room's head and its chain are all such hashes
	// (keyBackupTestProfile).
	for what in ([]string{"contact", "chain"}) {
		hash := common.hashBytes(transmute([]u8)fmt.tprintf("Alice's %s", what))
		text := common.encodeBytesToHex(hash[:])
		defer delete(text)
		add(&traces, text)
	}
	accountKey := accountKey
	text := common.encodeBytesToHex(accountKey[:])
	defer common.wipeAndDeleteString(&text)
	add(&traces, text)
	return traces
}

@(private = "file")
filesWith :: proc(dir: string, traces: Traces) -> []string {
	needles := make([dynamic][]u8, context.temp_allocator)
	for trace in traces {
		append(&needles, transmute([]u8)trace)
	}
	return accountTestFilesWith(dir, ..needles[:])[:]
}

// What a profile with Alice's account has: her key store, with a passphrase account.dat, and one
// message in the cache.
@(private = "file")
oldProfile :: proc(dir: string, isLocked: bool) -> Config {
	config := accountTestProfile(dir)
	keyBackupTestAddCache(dir, config, "a message of Alice")
	if isLocked {
		accountTestLockProfile(&config, dir, 1_800_000_000)
	}
	return config
}

// Whether the next start on dir has the new account. It is that or the old one, and has nothing of
// the other.
@(private = "file")
isNewAccount :: proc(t: ^testing.T, dir: string, old: Config, what: string) -> bool {
	loaded := keyBackupTestLoadConfig(t, dir)
	defer Config_deinit(&loaded)
	message := "a message of Alice"
	cached := accountTestFilesWith(
		keyBackupTestJoin(dir, MESSAGE_CACHE_DIR_NAME),
		transmute([]u8)message,
	)
	if loaded.public_key == old.public_key {
		testing.expectf(t, loaded.private_key == old.private_key, "%s: the clear key", what)
		testing.expectf(t, loaded.lockedKey == old.lockedKey, "%s: the locked key", what)
		testing.expectf(t, loaded.display_name == "Alice", "%s: the name", what)
		pin, _ := keyBackupTestStoredPin(t, dir, loaded.servers[0])
		testing.expectf(t, len(pin) > 0, "%s: the contact", what)
		testing.expectf(t, len(cached) == 1, "%s: the message", what)
		return false
	}
	testing.expectf(t, len(loaded.private_key) > 0, "%s: no key", what)
	testing.expectf(t, loaded.display_name == NEW_NAME, "%s: the name", what)
	testing.expectf(t, len(loaded.servers) == 2, "%s: the servers", what)
	left := filesWith(dir, tracesOf(old, accountTestKey(old)))
	testing.expectf(t, len(left) == 0, "%s: something of the old account is in %v", what, left)
	testing.expectf(t, len(cached) == 0, "%s: the old message is still there", what)
	keys := keyBackupTestNames(keyBackupTestJoin(dir, KEY_STORE_DIR_NAME))
	testing.expectf(t, len(keys) == 0, "%s: key stores %v", what, keys)
	hasFile := os.exists(keyBackupTestJoin(dir, ACCOUNT_FILE_NAME))
	testing.expectf(t, !hasFile, "%s: account.dat is still there", what)
	return true
}

// Every step of the change, and what the next start finds: after a crash, on a disk that is full
// from there on, and with another client that starts there.
@(test)
testANewAccountCutOffAtEveryStep :: proc(t: ^testing.T) {
	for isLocked in ([]bool{false, true}) {
		root := configTestCreateTempDir(fmt.tprintf("hc468_every_step_%v", isLocked))
		defer configTestRemovePathIfExists(root)
		make_ :: proc(
			t: ^testing.T,
			old: Config,
			dir: string,
			test: KeyBackupStepTest,
		) -> (
			steps: int,
			err: KeyBackupError,
		) {
			contents: KeyBackupContents
			defer KeyBackupContents_deinit(&contents)
			testing.expect_value(
				t,
				newAccountContents(&contents, old, NEW_NAME),
				KeyBackupError.None,
			)
			return keyBackupTestInstall(&contents, old, dir, test)
		}

		dir := keyBackupTestJoin(root, "crash")
		old := oldProfile(dir, isLocked)
		defer Config_deinit(&old)
		snapshots := keyBackupTestJoin(root, "snapshots")
		assert(os.make_directory(snapshots) == nil, "expected a directory")
		steps, err := make_(
			t,
			old,
			dir,
			{snapshots = snapshots, otherClient = -1, failFrom = -1},
		)
		testing.expect_value(t, err, KeyBackupError.None)
		testing.expect(t, isNewAccount(t, dir, old, "done"), "expected the new account")
		testing.expect(t, steps > 5, "expected the config and the renames")
		committedAt := -1
		for step in 0 ..< steps {
			what := fmt.tprintf("crash before step %d, locked %v", step, isLocked)
			if isNewAccount(t, keyBackupTestJoin(snapshots, fmt.tprint(step)), old, what) {
				committedAt = committedAt < 0 ? step : committedAt
			} else {
				testing.expectf(t, committedAt < 0, "%s: went back", what)
			}
		}
		testing.expect(t, committedAt > 0, "expected some of the crashes after the commit")

		for step in 0 ..< steps {
			for isFull in ([]bool{false, true}) {
				what := fmt.tprintf("step %d, full %v, locked %v", step, isFull, isLocked)
				dir := keyBackupTestJoin(root, what)
				old := oldProfile(dir, isLocked)
				defer Config_deinit(&old)
				test := KeyBackupStepTest {
					t           = t,
					otherClient = isFull ? -1 : step,
					failFrom    = isFull ? step : -1,
				}
				_, err := make_(t, old, dir, test)
				isNew := isNewAccount(t, dir, old, what)
				testing.expectf(t, isNew == (err == .None), "%s: %v", what, err)
				testing.expectf(t, isNew == (!isFull || step >= committedAt), "%s: %v", what, err)
			}
		}
	}
}

// ── In the running client ────────────────────────────────────────

// What went to the servers. Guarded by e2eeSendBridgeTestMutex.
@(private = "file")
Sent :: struct {
	serverID: int,
	list:     string, // Owned
	isBundle: bool,
}
@(private = "file")
sent: [dynamic]Sent
// Whether this thread runs the test that holds the lock. Others run beside it, and some of their
// servers have the same numbers.
@(private = "file", thread_local)
isMine: bool

@(private = "file")
NewAccountTest :: struct {
	using profile: PassphraseTest,
	view:          DevicesViewTest, // Draws the state of the profile
	desktop:       TestDevice, // Another computer of the account, if there is one
	// How the old account was.
	old:           Config,
	accountKey:    common.IdentityPrivateKeyBytes,
	traces:        Traces,
}

@(private = "file")
init :: proc(t: ^testing.T, test: ^NewAccountTest, name: string, hasDesktop := true) {
	testHoldLock(t, &e2eeSendBridgeTestMutex, proc() {
		for entry in sent {
			delete(entry.list)
		}
		delete(sent)
		sent = nil
		isMine = false
		e2eeStoreListsBridge = ClientServerTransport_storeDeviceLists
	})
	isMine = true
	e2eeStoreListsBridge = proc(
		transport: ^ClientServerTransport,
		lists: [][]u8,
		bundle: Maybe(common.DeviceKeyBundle),
	) -> bool {
		if !isMine {
			return false
		}
		for list in lists {
			append(
				&sent,
				Sent{transport.serverID, common.encodeBytesToHex(list), bundle != nil},
			)
		}
		return true
	}
	PassphraseTest_init(t, &test.profile, name)
	DevicesViewTest_init(&test.view)
	test.view.other = &test.state
	state := &test.state
	keyBackupTestAddCache(test.dir, state.config, "a message of Alice")
	state.messageCacheDir = messageCacheDirForProfile(test.dir, state.config)
	if hasDesktop {
		test.desktop = testDevice()
		accountTestAddDevice(&state.config, test.desktop.key, 1_750_000_000)
		State_saveConfig(state)
	}
	PassphraseTest_connect(test)
	test.accountKey = accountTestKey(state.config)
	remember(test)
}

// The account as it is now is the old one.
@(private = "file")
remember :: proc(test: ^NewAccountTest) {
	Config_deinit(&test.old)
	test.old = Config_clone(test.state.config)
	test.traces = tracesOf(test.old, test.accountKey)
	clearSent()
}

@(private = "file")
clearSent :: proc() {
	for entry in sent {
		delete(entry.list)
	}
	clear(&sent)
}

@(private = "file")
destroy :: proc(test: ^NewAccountTest) {
	Config_deinit(&test.old)
	DevicesViewTest_destroy(&test.view)
	PassphraseTest_deinit(&test.profile)
}

@(private = "file")
confirm :: proc(test: ^NewAccountTest) {
	state := &test.state
	if state.devices.page != .NewAccount {
		State_openDevices(state)
		State_askNewAccount(state)
	}
	state.newAccount.accepted = true
	State_confirmNewAccount(state)
}

// The server has the list, and ends the session of the computer that is off it.
@(private = "file")
answer :: proc(test: ^NewAccountTest) {
	event := ClientTransportRuntimeEvent {
		kind          = .SessionEnded,
		serverID      = test.serverID,
		failureKind   = .DeviceRefused,
		message       = strings.clone(common.deviceRefusalMessage(.Removed)),
		deviceRefusal = .Removed,
	}
	State_applyRuntimeEvent(&test.state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
}

@(private = "file")
expectNew :: proc(
	t: ^testing.T,
	test: ^NewAccountTest,
	isStillListed: bool,
	loc := #caller_location,
) {
	state := &test.state
	made := state.newAccount.made
	testing.expect(t, made.isDone, "expected it done", loc = loc)
	testing.expect_value(t, made.err, KeyBackupError.None, loc = loc)
	testing.expect_value(t, made.isStillListed, isStillListed, loc = loc)
	testing.expect_value(t, state.devices.page, DevicesPage.NewAccountDone, loc = loc)
	isNew := state.config.public_key != test.old.public_key
	testing.expect(t, isNew, "expected a new key", loc = loc)
	testing.expect(t, !Config_hasPassphrase(state.config), "expected no passphrase", loc = loc)
	testing.expect_value(t, state.config.display_name, NEW_NAME, loc = loc)
	testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.Active, loc = loc)
	testing.expect(t, !State_newAccountHasOthers(state), "expected one computer", loc = loc)
	left := filesWith(test.dir, test.traces)
	testing.expectf(t, len(left) == 0, "the old account is in %v", left, loc = loc)
	for server, index in state.config.servers {
		old := test.old.servers[index]
		testing.expect(t, server.id > test.old.servers[len(test.old.servers) - 1].id, loc = loc)
		testing.expect_value(t, server.host, old.host, loc = loc)
		testing.expect_value(
			t,
			server.pinned_server_public_key,
			old.pinned_server_public_key,
			loc = loc,
		)
	}
}

// Whether the last list that a server got has this computer as removed from the old account.
@(private = "file")
expectRemovalSent :: proc(t: ^testing.T, test: ^NewAccountTest, loc := #caller_location) {
	accountKey, _ := common.identityPublicKeyFromHex(test.old.public_key)
	own, _ := Config_deviceKey(test.old)
	known := common.KnownDeviceLists_init(accountKey)
	defer common.KnownDeviceLists_deinit(&known)
	testing.expect(t, len(sent) > 0, "expected the list sent", loc = loc)
	for entry in sent {
		testing.expect_value(t, entry.serverID, test.serverID, loc = loc)
		testing.expect(t, !entry.isBundle, "a server takes no key of a removed one", loc = loc)
		_, err := common.KnownDeviceLists_learn(&known, bytesOf(entry.list))
		testing.expect_value(t, err, common.DeviceListError.None, loc = loc)
	}
	_, isActive := common.deviceStatus(accountKey, known.devices[:], own)
	testing.expect(t, !isActive, "expected this computer off the list", loc = loc)
	_, isActive = common.deviceStatus(accountKey, known.devices[:], test.desktop.key)
	testing.expect(t, isActive, "expected the other one on it", loc = loc)
}

// This computer leaves the old account's list before it has the new account, and the other one
// stays. Nothing is made until the server has answered.
@(test)
testANewAccountLeavesTheOldOnesList :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_leaves")
	defer destroy(&test)
	state := &test.state
	testing.expect(t, State_newAccountCanLeave(state), "expected a key to sign with")
	confirm(&test)
	testing.expect_value(t, state.newAccount.problem, "")
	testing.expect(t, State_newAccountIsBusy(state), "expected it to wait")
	expectRemovalSent(t, &test)
	testing.expect_value(t, State_ownDeviceNotice(state).kind, OwnDeviceNoticeKind.None)
	testing.expect(t, !State_pollNewAccount(state), "expected it to wait for the server")
	// The client can end now. Then it has the old account, and is off its list.
	saved, _, _ := readConfigFile(keyBackupTestJoin(test.dir, "config.json"))
	defer Config_deinit(&saved)
	testing.expect_value(t, saved.public_key, test.old.public_key)

	answer(&test)
	testing.expect(t, State_pollNewAccount(state), "expected it made")
	expectNew(t, &test, isStillListed = false)
	testing.expect_value(t, len(keyBackupTestNames(state.messageCacheDir)), 0)

	// What was on the page does not outlive it.
	State_closeSettings(state)
	State_pollNewAccount(state)
	testing.expect(t, !state.newAccount.made.isDone, "expected it forgotten")
}

// A server that does not answer stops nobody.
@(test)
testANewAccountDoesNotWaitForever :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_waits")
	defer destroy(&test)
	state := &test.state
	confirm(&test)
	state.e2eeNowOverrideMS += NEW_ACCOUNT_LEAVE_MS - 1
	testing.expect(t, !State_pollNewAccount(state), "expected it to wait")
	state.e2eeNowOverrideMS += 1
	testing.expect(t, State_pollNewAccount(state), "expected it made")
	expectNew(t, &test, isStillListed = true)
}

// With the account's key behind a passphrase, this computer cannot take itself off the list. That
// stops nobody either, and is said afterwards.
@(test)
testANewAccountWithoutThePassphrase :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_locked")
	defer destroy(&test)
	state := &test.state
	PassphraseTest_lock(&test)
	remember(&test)
	testing.expect(t, !State_newAccountCanLeave(state), "expected nothing to sign with")
	confirm(&test)
	State_pollNewAccount(state)
	testing.expect_value(t, len(sent), 0)
	expectNew(t, &test, isStillListed = true)
}

// The only computer of an account cannot be taken off its list, and there is no other one to do it.
@(test)
testANewAccountOnTheOnlyComputer :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_only", hasDesktop = false)
	defer destroy(&test)
	state := &test.state
	confirm(&test)
	testing.expect(t, State_pollNewAccount(state), "expected it made at once")
	testing.expect_value(t, len(sent), 0)
	expectNew(t, &test, isStillListed = false)
}

// Somebody else has the account and took this computer off it.
@(test)
testANewAccountOnARemovedComputer :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_removed")
	defer destroy(&test)
	state := &test.state
	keyBackupTestRemoved(state)
	State_saveConfig(state)
	remember(&test)
	State_openDevices(state)
	DevicesViewTest_click(t, &test.view, ui.idOf("devices-new-account"))
	testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
	confirm(&test)
	State_pollNewAccount(state)
	testing.expect_value(t, len(sent), 0)
	expectNew(t, &test, isStillListed = false)
}

// A disk that takes nothing: no server hears that this computer leaves, and nothing else is
// different. If the disk is full only after that, the old account is still here, and the new one
// can be made later.
@(test)
testANewAccountAndAFullDisk :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_disk")
	defer destroy(&test)
	state := &test.state
	isFull := proc(step: FileWriteStep, _: string) -> bool {
		return step == .Write
	}
	fileWriteTestHook = isFull
	confirm(&test)
	testing.expect_value(t, state.newAccount.problem, DEVICE_CHANGE_NOT_SAVED_TEXT)
	testing.expect(t, !State_newAccountIsBusy(state), "expected it stopped")
	testing.expect_value(t, len(sent), 0)
	testing.expect_value(t, State_ownDeviceStanding(state), OwnDeviceStanding.Active)
	fileWriteTestHook = nil

	confirm(&test)
	testing.expect_value(t, state.newAccount.problem, "")
	expectRemovalSent(t, &test)
	answer(&test)
	fileWriteTestHook = isFull
	State_pollNewAccount(state)
	fileWriteTestHook = nil
	testing.expect_value(t, state.newAccount.failure, NEW_ACCOUNT_FAILED_LATE_TEXT)
	testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
	testing.expect_value(t, state.config.public_key, test.old.public_key)
	testing.expect(t, len(filesWith(test.dir, test.traces)) > 0, "expected the old account there")

	clearSent()
	confirm(&test)
	State_pollNewAccount(state)
	expectNew(t, &test, isStillListed = false)
}

// It can fail while the user looks at something else. Then the page comes back and says so. After
// that the notice says that this computer has no new account, until there is one or the computer is
// on the list again.
@(test)
testANewAccountThatFailsIsShown :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_fails")
	defer destroy(&test)
	state := &test.state
	view := &test.view
	for wasAddedAgain in ([]bool{true, false}) {
		confirm(&test)
		State_openSettings(state, .Keys)
		answer(&test)
		fileWriteTestHook = proc(step: FileWriteStep, _: string) -> bool {
			return step == .Write
		}
		State_pollNewAccount(state)
		fileWriteTestHook = nil
		State_pollNewAccount(state)
		DevicesViewTest_settle(view)
		testing.expect_value(t, state.settings.tab, SettingsTab.Devices)
		testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
		isShown := DevicesViewTest_shows(view, NEW_ACCOUNT_FAILED_LATE_TEXT)
		testing.expect(t, isShown, "expected why")
		scrollAndClick(t, view, "new-account-cancel")
		State_closeSettings(state)
		State_pollNewAccount(state)
		testing.expect_value(t, len(state.newAccount.name), 0)
		testing.expect_value(t, State_ownDeviceNotice(state).title, NEW_ACCOUNT_MISSING_TITLE)
		if !wasAddedAgain {
			break
		}
		testing.expect_value(t, State_becomeDevice(state), DeviceChange.Done)
		State_pollNewAccount(state)
		testing.expect(t, !State_newAccountIsMissing(state), "expected it forgotten")
		PassphraseTest_connect(&test)
		clearSent()
	}
	// The notice leads back to the page.
	DevicesViewTest_settle(view)
	DevicesViewTest_click(t, view, ui.idOf("device-notice", int(OwnDeviceAnswer.NewAccount)))
	testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
	testing.expect(t, State_newAccountShown(state), "expected the page on the screen")
	// A server has the list already, so nobody has to remove this computer on the other one.
	confirm(&test)
	State_pollNewAccount(state)
	expectNew(t, &test, isStillListed = false)
	notice := State_ownDeviceNotice(state)
	testing.expect(t, notice.title != NEW_ACCOUNT_MISSING_TITLE, "expected another notice")
}

// Nothing starts without the box, with a name that no server takes, or twice.
@(test)
testANewAccountNeedsANameAndTheBox :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_form")
	defer destroy(&test)
	state := &test.state
	State_openDevices(state)
	State_askNewAccount(state)
	form := &state.newAccount
	testing.expect_value(t, string(form.name[:]), NEW_NAME)
	State_confirmNewAccount(state)
	testing.expect(t, !State_newAccountIsBusy(state), "expected the box needed")
	form.accepted = true
	clear(&form.name)
	append(&form.name, " a ")
	State_confirmNewAccount(state)
	testing.expect_value(t, form.problem, NEW_ACCOUNT_NAME_TEXT)
	testing.expect_value(t, len(sent), 0)
	clear(&form.name)
	append(&form.name, "  " + NEW_NAME + " ")
	State_confirmNewAccount(state)
	testing.expect_value(t, form.problem, "")
	count := len(sent)
	State_confirmNewAccount(state)
	testing.expect_value(t, len(sent), count)
	// What is typed after that is not the name that was confirmed.
	append(&form.name, "\n")
	answer(&test)
	State_pollNewAccount(state)
	expectNew(t, &test, isStillListed = false)
}

// The backup first, on the way that the page offers. The passphrase that it needs also takes this
// computer off the account's list, with an account that had one and with one that gets its first.
// The file brings the old account back on another computer, with its contacts.
@(test)
testTheOldAccountIsBackedUpFirst :: proc(t: ^testing.T) {
	for wasLocked in ([]bool{false, true}) {
		test: NewAccountTest
		init(t, &test, fmt.tprintf("hc468_backup_%v", wasLocked))
		defer {
			destroy(&test)
			testReleaseLock(t, &configTestMutex)
			testReleaseLock(t, &e2eeSendBridgeTestMutex)
		}
		state := &test.state
		if wasLocked {
			PassphraseTest_lock(&test)
			remember(&test)
		}
		State_openDevices(state)
		State_askNewAccount(state)
		// The box was for going on without a backup, so it is not ticked any more after Cancel.
		scrollAndClick(t, &test.view, "new-account-accept")
		testing.expect(t, state.newAccount.accepted, "expected the box ticked")
		scrollAndClick(t, &test.view, "new-account-backup")
		testing.expect_value(t, state.devices.page, DevicesPage.NewAccountBackup)
		scrollAndClick(t, &test.view, "keys-done")
		testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
		testing.expect(t, !state.newAccount.accepted, "expected the box empty")
		scrollAndClick(t, &test.view, "new-account-backup")
		DevicesViewTest_settle(&test.view)
		for text in ([]string{"The old account's passphrase", NEW_ACCOUNT_PASSPHRASE_NOTE}) {
			testing.expectf(t, DevicesViewTest_shows(&test.view, text), "expected %q", text)
		}
		// Only a passphrase that is new makes the others ask.
		isSaid := DevicesViewTest_shows(&test.view, NEW_ACCOUNT_OTHERS_ASK_NOTE)
		testing.expect_value(t, isSaid, !wasLocked)
		path := keyBackupTestJoin(test.root, "alice.hckeys")
		export := &state.keyBackup
		passphrase := KEY_BACKUP_TEST_PASSPHRASE
		if wasLocked {
			append(&export.exportPassphrase, passphrase)
		} else {
			// The words that HayChat suggests, typed once.
			passphrase = strings.clone(
				string(export.exportPassphrase[:]),
				context.temp_allocator,
			)
			append(&export.exportRepeat, passphrase)
		}
		State_keyBackupExportTo(state, path)
		start := time.tick_now()
		for state.keyBackup.job != nil && time.tick_since(start) < 20 * time.Second {
			State_pollKeyBackup(state)
			// What HayChat does by itself when the account gets its passphrase.
			PassphraseTest_tick(&test)
			time.sleep(time.Millisecond)
		}
		testing.expect_value(t, state.keyBackup.exportError, "")
		PassphraseTest_connect(&test)
		scrollAndClick(t, &test.view, "new-account-go-on")
		testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
		testing.expect_value(t, state.newAccount.backup, path)
		testing.expect(t, Config_isLocked(state.config), "expected the account locked")
		remember(&test)
		DevicesViewTest_settle(&test.view)
		testing.expect(t, DevicesViewTest_shows(&test.view, "alice.hckeys"), "expected the file")
		// The test's cache file is no real one, and the page with the box says so again.
		skipped := "The kept messages of 1 conversation could not be read and are not in it."
		testing.expect(t, DevicesViewTest_shows(&test.view, skipped), "expected what is missing")

		scrollAndClick(t, &test.view, "new-account-accept")
		scrollAndClick(t, &test.view, "new-account-confirm")
		testing.expect_value(t, state.newAccount.problem, "")
		expectRemovalSent(t, &test)
		answer(&test)
		State_pollNewAccount(state)
		expectNew(t, &test, isStillListed = false)
		testing.expect_value(t, state.newAccount.made.backup, path)

		contents: KeyBackupContents
		defer KeyBackupContents_deinit(&contents)
		testing.expect_value(
			t,
			keyBackupReadFile(path, passphrase, &contents),
			KeyBackupError.None,
		)
		dir := keyBackupTestJoin(test.root, "other computer")
		assert(os.make_directory(dir) == nil, "expected a profile")
		fresh := testConfigWithServers({})
		defer Config_deinit(&fresh)
		ensureEncryptionKey(&fresh)
		restored, err := keyBackupInstall(&contents, fresh, dir, true)
		defer Config_deinit(&restored)
		testing.expect_value(t, err, KeyBackupError.None)
		testing.expect_value(t, restored.public_key, test.old.public_key)
		server := restored.servers[0]
		serverKey, _ := common.identityPublicKeyFromHex(server.pinned_server_public_key)
		keys := keyBackupTestJoin(dir, KEY_STORE_DIR_NAME)
		store := keyStoreLoad(keyStorePath(keys, server.pinned_server_fingerprint), serverKey)
		defer KeyStore_deinit(&store)
		verified := 0
		for pin in store.pins {
			verified += int(KeyPin_isVerified(pin))
		}
		testing.expect_value(t, verified, 1)
	}
}

// Turns the wheel until the button is in view, and clicks it.
@(private = "file")
scrollAndClick :: proc(
	t: ^testing.T,
	view: ^DevicesViewTest,
	id: string,
	loc := #caller_location,
) {
	DevicesViewTest_settle(view)
	for _ in 0 ..< 30 {
		if _, found := ui.Automation_findWidget(view.ctx.automation, ui.idOf(id)); found {
			break
		}
		event: SDL.Event
		event.wheel = {
			type    = .MOUSE_WHEEL,
			y       = -1,
			mouse_x = 600,
			mouse_y = 400,
		}
		_ = ui.handleEvent(&view.ctx, &event)
		DevicesViewTest_settle(view)
	}
	DevicesViewTest_click(t, view, ui.idOf(id), loc)
}

// ── The pages ────────────────────────────────────────────────────

// From the list to the page after it, as it is drawn and clicked. What is lost is on the page, and
// so is that an admin is none any more.
@(test)
testThePagesOfANewAccount :: proc(t: ^testing.T) {
	test: NewAccountTest
	init(t, &test, "hc468_pages")
	defer destroy(&test)
	state := &test.state
	view := &test.view
	testApplyConnectedAs(state, test.serverID, 1, true)
	remember(&test)
	State_openDevices(state)
	DevicesViewTest_click(t, view, ui.idOf("devices-new-account"))
	testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
	DevicesViewTest_settle(view)
	for text in ([]string {
			NEW_ACCOUNT_TITLE,
			"Your servers.",
			"The encrypted messages of the old account.",
			"Your roles and rooms",
			"You are an admin on Home.",
			"Your other computers keep the old account, and this one is taken off",
			"On Home you had a name of its own. The new account is Alice at home 2 there.",
		}) {
		testing.expectf(t, DevicesViewTest_shows(view, text), "expected %q", text)
	}
	// The button does nothing without the box.
	scrollAndClick(t, view, "new-account-confirm")
	testing.expect(t, !State_newAccountIsBusy(state), "expected nothing begun")
	scrollAndClick(t, view, "new-account-cancel")
	testing.expect_value(t, state.devices.page, DevicesPage.List)
	testing.expect_value(t, state.config.public_key, test.old.public_key)

	// The page after "No, it was not me" leads here too.
	offered := accountTestLock(state.config, deviceNow() + 100, "a passphrase of somebody else")
	assert(State_receivedLockedKey(state, test.desktop.key, offered), "expected it kept")
	offeredKeyTestAnswer(state, false)
	State_showNotMine(state)
	testing.expect_value(t, state.devices.page, DevicesPage.NotMine)
	remember(&test)
	scrollAndClick(t, view, "not-mine-new-account")
	testing.expect_value(t, state.devices.page, DevicesPage.NewAccount)
	scrollAndClick(t, view, "new-account-accept")
	scrollAndClick(t, view, "new-account-confirm")
	testing.expect(t, State_newAccountIsBusy(state), "expected it begun")
	DevicesViewTest_settle(view)
	testing.expect(t, DevicesViewTest_shows(view, "One moment…"), "expected it to say so")
	_, canCancel := ui.Automation_findWidget(view.ctx.automation, ui.idOf("new-account-cancel"))
	testing.expect(t, !canCancel, "expected no way back")
	state.e2eeNowOverrideMS += NEW_ACCOUNT_LEAVE_MS
	State_pollNewAccount(state)
	expectNew(t, &test, isStillListed = true)
	DevicesViewTest_settle(view)
	for text in ([]string {
			NEW_ACCOUNT_DONE_TITLE,
			"Now call the person who runs your server",
			"Tell them the name of your new account: Alice 2. On Home it is Alice at home 2.",
			NEW_ACCOUNT_STRANGER_TEXT,
			"Your other computers still have this one on their list.",
		}) {
		testing.expectf(t, DevicesViewTest_shows(view, text), "expected %q", text)
	}
	scrollAndClick(t, view, "new-account-done")
	testing.expect_value(t, state.devices.page, DevicesPage.List)
}
