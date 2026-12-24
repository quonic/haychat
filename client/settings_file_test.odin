#+feature dynamic-literals
package client

import "../common"
import "core:fmt"
import "core:math/rand"
import "core:os"
import "core:reflect"
import "core:slice"
import "core:strings"
import "core:testing"

// Settings files (#68, settings_file.odin, settings_file_state.odin). No state here starts the
// network, and only testSettingsImportIsOneWrite saves a config.json, in a temporary profile.

@(private = "file")
testServerKeyHex :: proc(seed: string) -> string {
	hash := common.hashBytes(transmute([]u8)seed)
	key := common.identityPublicKeyToHex(hash)
	defer delete(key)
	return strings.clone(key, context.temp_allocator)
}

@(private = "file")
testPin :: proc(server: ^Server, seed: string) {
	hash := common.hashBytes(transmute([]u8)seed)
	fingerprint := common.fingerprintToHex(common.fingerprintIdentityPublicKey(hash))
	defer delete(fingerprint)
	Server_setPins(server, testServerKeyHex(seed), fingerprint)
}

// A profile whose every key of config.json has a value of its own.
@(private = "file")
testFullConfig :: proc() -> (config: Config) {
	config = testConfigWithServers(
		{
			Server{id = 3, name = "Home", short_name = "HQ", host = "home.example", port = 12345},
			Server{id = 5, name = "work.example:4000", host = "work.example", port = 4000},
		},
	)
	config.voice_input_device = strings.clone("Alice's microphone")
	config.voice_output_device = strings.clone("Alice's speakers")
	config.voice_mode = strings.clone(VOICE_MODE_PUSH_TO_TALK)
	config.voice_ptt_key = strings.clone("F5")
	config.voice_ptt_global = false
	config.voice_vad_threshold_db = -41
	config.voice_input_gain = 1.35
	config.voice_output_volume = 0
	config.voice_bitrate = 32000
	config.voice_noise_suppression = false
	config.voice_echo_cancellation = false
	config.video_screen_resolution = strings.clone("native")
	config.video_screen_fps = 30
	config.register_url_handler = false
	config.video_camera_device = strings.clone("Alice's camera")
	config.video_camera_resolution = strings.clone("360p")
	config.video_camera_fps = 15
	config.video_receive_cameras = false
	config.restored_key_stores = strings.clone("keys-restored-0123456789")
	assert(ensureDeviceID(&config) && ensureEncryptionKey(&config), "expected the profile's keys")
	home := &config.servers[0]
	testPin(home, "home key")
	home.display_name = strings.clone("Alice at home")
	home.use_invite_code = true
	home.video_screen_restore_token = strings.clone("restore-token-123")
	assert(Server_setUserVoice(home, 7, 0.4, false), "expected a volume")
	assert(Server_setUserVoice(home, 8, 1, true), "expected a mute")
	assert(Server_setUserVoice(home, 9, 1.75, true), "expected both")
	return
}

// Another account on another computer.
@(private = "file")
testOtherConfig :: proc(servers: [dynamic]Server) -> (config: Config) {
	config = testConfigWithServers(servers)
	delete(config.display_name)
	config.display_name = strings.clone("Bob")
	config.voice_input_device = strings.clone("Bob's microphone")
	assert(ensureDeviceID(&config) && ensureEncryptionKey(&config), "expected the profile's keys")
	return
}

@(private = "file")
testText :: proc(config: Config) -> string {
	dir := configTestCreateTempDir("haychat_settings_text")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "settings.json"})
	problem := settingsFileExport(config, "", path)
	assert(problem == "", fmt.tprintf("expected the export to work, got %q", problem))
	return string(keyBackupTestReadFile(path))
}

// Parses text and applies it, as an import does.
@(private = "file")
testApply :: proc(
	config: ^Config,
	text: string,
	options := SettingsFileOptions{},
	loc := #caller_location,
) -> SettingsFileSummary {
	file, unknown, problem := settingsFileParse(transmute([]u8)text)
	assert(problem == "", fmt.tprintf("expected a valid file, got %q", problem), loc)
	summary, applyProblem := settingsFileApply(config, file, unknown, options)
	assert(applyProblem == "", fmt.tprintf("expected it applied, got %q", applyProblem), loc)
	return summary
}

@(private = "file")
testHeader :: `{"format": "haychat-settings", "version": 1`

// ── What is in the file ──────────────────────────────────────────

@(private = "file")
testCollectKeys :: proc(keys: ^[dynamic]string, type: typeid, prefix: string) {
	for field in reflect.struct_fields_zipped(type) {
		tag := reflect.struct_tag_get(field.tag, "json")
		if tag == "-" {
			continue // never in config.json
		}
		name := field.name
		if comma := strings.index_byte(tag, ','); comma > 0 {
			name = tag[:comma]
		} else if comma < 0 && len(tag) > 0 {
			name = tag
		}
		element: typeid
		#partial switch info in reflect.type_info_base(field.type).variant {
		case ^reflect.Type_Info_Dynamic_Array:
			element = info.elem.id
		case ^reflect.Type_Info_Slice:
			element = info.elem.id
		}
		key := fmt.tprintf("%s%s", prefix, name)
		if element != nil {
			testCollectKeys(keys, element, fmt.tprintf("%s.", key))
		} else {
			append(keys, key)
		}
	}
}

// Every key of config.json is either in the settings file or left out on purpose, and nothing
// else is in either list. When this fails for a new key: give SettingsFile a field for it when it
// is a preference that makes sense on another computer and tells nothing private (and read, check
// and apply it), else add it to SETTINGS_FILE_LEFT_OUT with the reason.
@(test)
testSettingsFileKeysAreDecided :: proc(t: ^testing.T) {
	configKeys := make([dynamic]string, context.temp_allocator)
	fileKeys := make([dynamic]string, context.temp_allocator)
	testCollectKeys(&configKeys, Config, "")
	testCollectKeys(&fileKeys, SettingsFile, "")
	testing.expectf(t, len(configKeys) > 35, "expected the config's keys, got %v", configKeys)
	for key in configKeys {
		exported := slice.contains(fileKeys[:], key)
		leftOut := slice.contains(SETTINGS_FILE_LEFT_OUT[:], key)
		testing.expectf(
			t,
			exported != leftOut,
			"expected %s in exactly one list, exported %v, left out %v",
			key,
			exported,
			leftOut,
		)
	}
	for key in SETTINGS_FILE_LEFT_OUT {
		testing.expectf(t, slice.contains(configKeys[:], key), "%s is no config key", key)
	}
	for key in fileKeys {
		known := key == "format" || key == "version" || slice.contains(configKeys[:], key)
		testing.expectf(t, known, "%s is no config key", key)
	}
}

// The file of a full profile holds its preferences and nothing of what is left out.
@(test)
testSettingsFileHoldsNoSecret :: proc(t: ^testing.T) {
	config := testFullConfig()
	defer Config_deinit(&config)
	text := testText(config)
	home := config.servers[0]
	secrets := []string {
		config.private_key,
		config.public_key,
		config.encryption_private_key,
		config.encryption_public_key,
		config.encryption_key_signature,
		config.encryption_kem_seed,
		config.device_id,
		config.restored_key_stores,
		config.voice_input_device,
		config.voice_output_device,
		config.video_camera_device,
		home.pinned_server_fingerprint,
		home.video_screen_restore_token,
	}
	for secret in secrets {
		testing.expect(t, len(secret) > 0, "expected the profile to have every value")
		testing.expectf(t, !strings.contains(text, secret), "expected %q left out", secret)
	}
	for key in SETTINGS_FILE_LEFT_OUT {
		name := key[strings.last_index_byte(key, '.') + 1:]
		quoted := fmt.tprintf("\"%s\"", name)
		testing.expectf(t, !strings.contains(text, quoted), "expected no key %s", quoted)
	}
	for wanted in ([]string {
			`"format": "haychat-settings"`,
			`"voice_ptt_key": "F5"`,
			`"host": "home.example"`,
			home.pinned_server_public_key,
		}) {
		testing.expectf(t, strings.contains(text, wanted), "expected %s in %s", wanted, text)
	}
	// The second server's label and short label are the automatic ones.
	testing.expect(t, !strings.contains(text, `"name": "work.example:4000"`), "expected no label")
}

// ── Round trip ───────────────────────────────────────────────────

// Everything of a file arrives in an empty profile, which exports the same file then. Its account
// and this computer's own settings stay.
@(test)
testSettingsFileRoundTrip :: proc(t: ^testing.T) {
	alice := testFullConfig()
	defer Config_deinit(&alice)
	text := testText(alice)
	bob := testOtherConfig({})
	defer Config_deinit(&bob)
	before := Config_clone(bob)
	defer Config_deinit(&before)

	// Without the boxes: no server, no name.
	summary := testApply(&bob, text)
	testing.expect_value(t, len(summary[.Changes]), 14)
	testing.expect_value(t, len(summary[.Names]), 2)
	testing.expect_value(t, len(summary[.NewServers]), 2)
	testing.expect_value(t, len(summary[.Skipped]), 0)
	testing.expect_value(t, len(bob.servers), 0)
	testing.expect_value(t, bob.display_name, "Bob")
	SettingsFileSummary_deinit(&summary)
	testing.expect_value(t, Config_voiceSettings(bob).pttKey, "F5")

	summary = testApply(&bob, text, ~{})
	testing.expect_value(t, len(summary[.Changes]), 0)
	SettingsFileSummary_deinit(&summary)
	testing.expect_value(t, testText(bob), text)
	testing.expect_value(t, len(bob.servers), 2)
	testing.expect(t, bob.servers[0].id != bob.servers[1].id, "expected two server IDs")
	testing.expect_value(
		t,
		bob.servers[0].pinned_server_fingerprint,
		alice.servers[0].pinned_server_fingerprint,
	)
	testing.expect(t, !bob.servers[0].use_invite_code, "expected no invite code")

	testing.expect_value(t, bob.private_key, before.private_key)
	testing.expect_value(t, bob.encryption_kem_seed, before.encryption_kem_seed)
	testing.expect_value(t, bob.device_id, before.device_id)
	testing.expect_value(t, bob.voice_input_device, "Bob's microphone")

	// Nothing is left to do then.
	summary = testApply(&bob, text, ~{})
	defer SettingsFileSummary_deinit(&summary)
	testing.expect(t, !SettingsFileSummary_doesAnything(summary, ~{}), "expected no change")
}

// A key that is not in the file, and a person, keep what the profile has. Unknown keys are told.
@(test)
testSettingsFileLeavesTheRest :: proc(t: ^testing.T) {
	config := testFullConfig()
	defer Config_deinit(&config)
	text := fmt.tprintf(
		`%s, "voice_input_gain": 2, "theme": "dark", "private_key": "00", "servers": [{{` +
		`"host": "home.example", "port": 12345, "pinned_server_public_key": "%s", ` +
		`"user_voice": [{{"user_id": 8, "muted": false}}, {{"user_id": 20, "muted": true}}, ` +
		`{{"user_id": 7, "volume": 0.5}}]}}]}}`,
		testHeader,
		config.servers[0].pinned_server_public_key,
	)
	privateKey := strings.clone(config.private_key, context.temp_allocator)
	summary := testApply(&config, text, ~{})
	defer SettingsFileSummary_deinit(&summary)
	expected := []string {
		"Input gain: 200% (now 135%)",
		"Home (home.example): mutes 1 person",
		"Home (home.example): unmutes 1 person",
		"Home (home.example): changes the volume of 1 person",
	}
	testing.expectf(
		t,
		slice.equal(summary[.Changes][:], expected),
		"expected %v, got %v",
		expected,
		summary[.Changes],
	)
	testing.expect_value(t, len(summary[.Skipped]), 1)
	testing.expect(t, strings.has_prefix(summary[.Skipped][0], "2 settings"), "expected 2 unknown")
	testing.expect_value(t, config.private_key, privateKey)
	testing.expect_value(t, Config_voiceSettings(config).pttKey, "F5")
	home := config.servers[0]
	testing.expect_value(t, home.name, "Home")
	testing.expect_value(t, home.short_name, "HQ")
	testing.expect_value(t, home.display_name, "Alice at home")
	expectUser :: proc(t: ^testing.T, server: Server, user: int, volume: f32, muted: bool) {
		gotVolume, gotMuted := Server_userVoice(server, user)
		testing.expectf(
			t,
			gotVolume == volume && gotMuted == muted,
			"expected user %d at %v, muted %v; got %v, %v",
			user,
			volume,
			muted,
			gotVolume,
			gotMuted,
		)
	}
	expectUser(t, home, 7, 0.5, false)
	expectUser(t, home, 8, 1, false)
	expectUser(t, home, 9, 1.75, true)
	expectUser(t, home, 20, 1, true)
}

// ── Refusals ─────────────────────────────────────────────────────

@(test)
testSettingsFileRefusals :: proc(t: ^testing.T) {
	Case :: struct {
		text:     string, // after testHeader, unless whole
		expected: string,
		whole:    bool,
	}
	server :: `, "servers": [{"host": "a.example", "port": 1`
	cases := []Case {
		{"", "not a HayChat settings file", true},
		{"\x89PNG\r\n\x1a\n", "not a HayChat settings file", true},
		{"[]", "not a HayChat settings file", true},
		{"{}", "not a HayChat settings file", true},
		{`{"format": "other", "version": 1}`, "not a HayChat settings file", true},
		{`{"format": 1, "version": 1}`, "not a HayChat settings file", true},
		{`{"format": "haychat-settings"}`, "not a HayChat settings file", true},
		{`{"format": "haychat-settings", "version": 0}`, "not a HayChat settings", true},
		{`{"format": "haychat-settings", "version": "1"}`, "not a HayChat settings", true},
		{`{"format": "haychat-settings", "version": 2}`, "newer version", true},
		{`, "voice_ptt_key": "F5"`, "or it is damaged", false}, // cut off
		{`, "voice_ptt_key": "F5", "voice_ptt_key": "F6"}`, "or it is damaged", false},
		{`, "voice_ptt_key": "` + "\xff" + `"}`, "or it is damaged", false},
		{`, "display_name": null}`, "display_name", false},
		{`, "display_name": "Al"}`, "your display name", false},
		{`, "display_name": "Al\u001bice"}`, "your display name", false},
		{`, "voice_mode": "shout"}`, "voice_mode", false},
		{`, "voice_mode": true}`, "voice_mode", false},
		{`, "voice_ptt_key": "F\n5"}`, "voice_ptt_key", false},
		{`, "voice_ptt_global": 1}`, "voice_ptt_global", false},
		{`, "voice_vad_threshold_db": 1}`, "voice_vad_threshold_db", false},
		{`, "voice_input_gain": 4.1}`, "voice_input_gain", false},
		{`, "voice_input_gain": 1e999}`, "voice_input_gain", false},
		{`, "voice_input_gain": "1"}`, "voice_input_gain", false},
		{`, "voice_output_volume": -0.1}`, "voice_output_volume", false},
		{`, "voice_bitrate": 11999}`, "voice_bitrate", false},
		{`, "voice_bitrate": 32000.5}`, "voice_bitrate", false},
		{`, "voice_bitrate": 340282366920938463463374607431768243456}`, "voice_bitrate", false},
		{`, "video_screen_resolution": "4k"}`, "video_screen_resolution", false},
		{`, "video_screen_fps": 60}`, "video_screen_fps", false},
		{`, "video_camera_resolution": "native"}`, "video_camera_resolution", false},
		{`, "video_camera_fps": 20}`, "video_camera_fps", false},
		{`, "servers": {}}`, "servers", false},
		{`, "servers": [1]}`, "servers[0]", false},
		{`, "servers": [{"port": 1}]}`, "the address", false},
		{`, "servers": [{"host": "a.example"}]}`, "the port 0", false},
		{`, "servers": [{"host": "a.example", "port": 65536}]}`, "the port 65536", false},
		{`, "servers": [{"host": "a.example/x", "port": 1}]}`, "the address", false},
		{server + `, "pinned_server_public_key": "00ff"}]}`, "the saved key", false},
		{server + `, "name": "a\tb"}]}`, "the name", false},
		{server + `, "short_name": "ABCD"}]}`, "The short label", false},
		{server + `, "display_name": "B"}]}`, "your display name", false},
		{server + `}, {"host": "A.example", "port": 1}]}`, "A.example:1 twice", false},
		{server + `, "user_voice": [{"muted": true}]}]}`, "user_voice[0] (user 0", false},
		{server + `, "user_voice": [{"user_id": 1, "volume": 3}]}]}`, "volume 3", false},
		{server + `, "user_voice": [{"user_id": 1, "muted": 1}]}]}`, "user_voice[0].muted", false},
		{server + `, "user_voice": [{"user_id": 1}, {"user_id": 1}]}]}`, "user 1 of", false},
	}
	for entry in cases {
		text := entry.whole ? entry.text : strings.concatenate(
			{testHeader, entry.text},
			context.temp_allocator,
		)
		_, _, problem := settingsFileParse(transmute([]u8)text)
		testing.expectf(
			t,
			strings.contains(problem, entry.expected),
			"expected %q refused for %q, got %q",
			text,
			entry.expected,
			problem,
		)
	}
}

// Counts are checked before anything is made for them, and a merged list has the same bound.
@(test)
testSettingsFileCountsAreBounded :: proc(t: ^testing.T) {
	list :: proc(entry: string, count: int) -> string {
		builder := strings.builder_make(context.temp_allocator)
		for index in 0 ..< count {
			fmt.sbprintf(&builder, "%s%s%d}}", index == 0 ? "" : ",", entry, index + 1)
		}
		return strings.to_string(builder)
	}
	parse :: proc(text: string) -> string {
		_, _, problem := settingsFileParse(transmute([]u8)text)
		return problem
	}
	servers :: `%s, "servers": [%s]}}`
	entry :: `{"host": "a.example", "port": `
	most := list(entry, SETTINGS_FILE_SERVERS_MAX)
	testing.expect_value(t, parse(fmt.tprintf(servers, testHeader, most)), "")
	tooMany := list(entry, SETTINGS_FILE_SERVERS_MAX + 1)
	problem := parse(fmt.tprintf(servers, testHeader, tooMany))
	testing.expectf(t, strings.contains(problem, "accept servers in it"), "got %q", problem)

	users :: `%s, "servers": [{{"host": "a.example", "port": 1, "user_voice": [%s]}}]}}`
	user :: `{"muted": true, "user_id": `
	full := fmt.tprintf(users, testHeader, list(user, SERVER_USER_VOICE_MAX_ENTRIES))
	testing.expect_value(t, parse(full), "")
	overfull := fmt.tprintf(users, testHeader, list(user, SERVER_USER_VOICE_MAX_ENTRIES + 1))
	problem = parse(overfull)
	testing.expectf(t, strings.contains(problem, "servers[0].user_voice"), "got %q", problem)

	config := testOtherConfig({Server{id = 1, name = "A", host = "a.example", port = 1}})
	defer Config_deinit(&config)
	assert(Server_setUserVoice(&config.servers[0], 9999, 1, true), "expected a mute")
	file, unknown, parseProblem := settingsFileParse(transmute([]u8)full)
	testing.expect_value(t, parseProblem, "")
	summary, applyProblem := settingsFileApply(&config, file, unknown, {})
	SettingsFileSummary_deinit(&summary)
	testing.expectf(t, strings.contains(applyProblem, "256 people"), "got %q", applyProblem)

	huge := make([]u8, SETTINGS_FILE_MAX_BYTES + 1, context.temp_allocator)
	testing.expect_value(t, parse(string(huge)), SETTINGS_FILE_TOO_LARGE_MESSAGE)
}

// What is not a file of a sensible size is not read, and a profile whose names no import would
// take is not written.
@(test)
testSettingsFileOnDisk :: proc(t: ^testing.T) {
	dir := configTestCreateTempDir("haychat_settings_disk")
	defer configTestRemovePathIfExists(dir)
	config := testFullConfig()
	defer Config_deinit(&config)
	path := configTestJoinPath({dir, "settings.json"})
	testing.expect_value(t, settingsFileExport(config, "", path), "")
	configTestExpectNoTemporaryFile(path)
	info, err := os.stat(path, context.temp_allocator)
	assert(err == nil, "expected the file")
	when ODIN_OS != .Windows {
		testing.expect_value(t, info.mode, os.perm(0o600))
	}
	data, problem := settingsFileRead(path)
	testing.expect_value(t, problem, "")
	testing.expect_value(t, len(data), int(info.size))
	delete(data)

	refused := settingsFileExport(config, dir, configTestJoinPath({dir, "config.json"}))
	testing.expect_value(t, refused, keyBackupErrorText(.RefusedPath))
	testing.expect_value(t, settingsFileExport(config, "", dir), keyBackupErrorText(.WriteFailed))
	_, problem = settingsFileRead(dir)
	testing.expect_value(t, problem, keyBackupErrorText(.ReadFailed))
	_, problem = settingsFileRead(configTestJoinPath({dir, "missing.json"}))
	testing.expect_value(t, problem, keyBackupErrorText(.ReadFailed))
	file, openErr := os.open(path, os.O_RDWR)
	assert(openErr == nil, "expected the file opened")
	assert(os.truncate(file, SETTINGS_FILE_MAX_BYTES + 1) == nil, "expected it grown")
	os.close(file)
	_, problem = settingsFileRead(path)
	testing.expect_value(t, problem, SETTINGS_FILE_TOO_LARGE_MESSAGE)

	delete(config.servers[1].short_name)
	config.servers[1].short_name = strings.clone("WORK")
	other := configTestJoinPath({dir, "other.json"})
	problem = settingsFileExport(config, "", other)
	testing.expectf(t, strings.contains(problem, "work.example:4000"), "got %q", problem)
	testing.expect(t, !os.exists(other), "expected nothing written")
}

// ── Which server is which ────────────────────────────────────────

@(test)
testSettingsFileServerMatching :: proc(t: ^testing.T) {
	Case :: struct {
		name:                string,
		profileKey, fileKey: string, // "" for none
		fileHost:            string,
		mutes:               bool, // the file's mute arrives at the profile's server
		added:               bool, // else a second server is offered
		reason:              string,
	}
	same, moved :: "a.example", "b.example"
	cases := []Case {
		{"equal keys", "one", "one", same, true, false, ""},
		{"equal keys, moved", "one", "one", moved, true, false, "the file has it at b.example"},
		{"different keys", "one", "two", same, false, false, "another key"},
		{"different keys and addresses", "one", "two", moved, false, true, ""},
		{"no keys", "", "", same, true, false, ""},
		{"no keys, moved", "", "", moved, false, true, ""},
		{"key only here", "one", "", same, false, false, "the file has no key"},
		{"key only in the file", "", "one", same, false, false, "Connect to it once"},
	}
	for entry in cases {
		config := testOtherConfig({Server{id = 4, name = "Mine", host = same, port = 7}})
		defer Config_deinit(&config)
		if len(entry.profileKey) > 0 {
			testPin(&config.servers[0], entry.profileKey)
		}
		pinned := strings.clone(config.servers[0].pinned_server_public_key, context.temp_allocator)
		text := fmt.tprintf(
			`%s, "servers": [{{"host": "%s", "port": 7, "pinned_server_public_key": "%s", ` +
			`"user_voice": [{{"user_id": 6, "muted": true}}]}}]}}`,
			testHeader,
			entry.fileHost,
			len(entry.fileKey) > 0 ? testServerKeyHex(entry.fileKey) : "",
		)
		summary := testApply(&config, text, {.AddServers})
		defer SettingsFileSummary_deinit(&summary)
		_, muted := Server_userVoice(config.servers[0], 6)
		testing.expectf(t, muted == entry.mutes, "%s: muted %v", entry.name, muted)
		testing.expectf(
			t,
			len(config.servers) == (entry.added ? 2 : 1) &&
			len(summary[.NewServers]) == int(entry.added),
			"%s: %d servers, new %v",
			entry.name,
			len(config.servers),
			summary[.NewServers],
		)
		if len(entry.reason) > 0 {
			told := len(summary[.Skipped]) == 1
			told &&= strings.contains(summary[.Skipped][0], entry.reason)
			testing.expectf(t, told, "%s: got %v", entry.name, summary[.Skipped])
		} else {
			testing.expect_value(t, len(summary[.Skipped]), 0)
		}
		// Whatever the file says, the server that was here keeps its address and key.
		testing.expect_value(t, config.servers[0].host, same)
		testing.expect_value(t, config.servers[0].pinned_server_public_key, pinned)
	}
}

// One server under two addresses: each entry of the file goes to the one with its address, and a
// server of the profile is never taken twice.
@(test)
testSettingsFileMatchesEachServerOnce :: proc(t: ^testing.T) {
	config := testOtherConfig(
		{
			Server{id = 1, name = "Inside", host = "10.0.0.1", port = 7},
			Server{id = 2, name = "Outside", host = "a.example", port = 7},
		},
	)
	defer Config_deinit(&config)
	testPin(&config.servers[0], "one")
	testPin(&config.servers[1], "one")
	key := testServerKeyHex("one")
	text := fmt.tprintf(
		`%s, "servers": [{{"host": "a.example", "port": 7, "pinned_server_public_key": "%s", ` +
		`"name": "Out"}}, {{"host": "c.example", "port": 7, "pinned_server_public_key": "%s", ` +
		`"name": "In"}}, {{"host": "d.example", "port": 7, "pinned_server_public_key": "%s"}}]}}`,
		testHeader,
		key,
		key,
		key,
	)
	summary := testApply(&config, text)
	defer SettingsFileSummary_deinit(&summary)
	testing.expect_value(t, config.servers[0].name, "In")
	testing.expect_value(t, config.servers[1].name, "Out")
	// The automatic short labels follow.
	testing.expect_value(t, config.servers[1].short_name, "Ou")
	testing.expect_value(t, len(summary[.NewServers]), 1)
	line := summary[.NewServers][0]
	testing.expectf(t, strings.has_prefix(line, "d.example:7, key fingerprint "), "got %q", line)
}

// An address that is made to look like another one is spelled out where it is asked about.
@(test)
testSettingsFileSpellsOutAddresses :: proc(t: ^testing.T) {
	config := testOtherConfig({})
	defer Config_deinit(&config)
	text := testHeader + `, "servers": [{"host": "ch\u0430t.example", "port": 12345, "name": "x"}]}`
	summary := testApply(&config, text)
	defer SettingsFileSummary_deinit(&summary)
	testing.expect_value(t, summary[.NewServers][0], `ch\xd0\xb0t.example, named "x"`)
}

// ── Damaged files ────────────────────────────────────────────────

// Whatever a file holds, it is refused, or taken with values the settings have.
@(test)
testSettingsFileRandomDamage :: proc(t: ^testing.T) {
	original := testFullConfig()
	defer Config_deinit(&original)
	text := testText(original)
	target := testOtherConfig({Server{id = 1, name = "A", host = "home.example", port = 12345}})
	defer Config_deinit(&target)
	testPin(&target.servers[0], "home key")
	pieces := []string{"null", "-1", "1e999", "\"", "[", "]", "{", "}", ",", ":", "true", "\\u0000"}

	generator := rand.create(0x5E771265)
	context.random_generator = rand.default_random_generator(&generator)
	taken := 0
	for round in 0 ..< 3000 {
		data := make([dynamic]u8)
		defer delete(data)
		append(&data, text)
		for _ in 0 ..= rand.int_max(3) {
			at := rand.int_max(len(data))
			switch rand.int_max(5) {
			case 0:
				data[at] ~= u8(1 << uint(rand.int_max(8)))
			case 1:
				data[at] = u8('0' + rand.int_max(10))
			case 2:
				resize(&data, max(at, 1))
			case 3:
				remove_range(&data, at, min(at + 1 + rand.int_max(40), len(data)))
				if len(data) == 0 {
					append(&data, ' ')
				}
			case 4:
				inject_at_elem_string(&data, at, pieces[rand.int_max(len(pieces))])
			}
		}
		file, unknown, problem := settingsFileParse(data[:])
		if len(problem) > 0 {
			continue
		}
		taken += 1
		config := Config_clone(target)
		defer Config_deinit(&config)
		summary, applyProblem := settingsFileApply(&config, file, unknown, ~{})
		defer SettingsFileSummary_deinit(&summary)
		testing.expect_value(t, applyProblem, "")
		// It is a profile that can be exported again, with the account it had.
		what, ok := settingsFileCheck(settingsFileFromConfig(config))
		testing.expectf(t, ok, "round %d: %s in %s", round, what, string(data[:]))
		testing.expect_value(t, config.private_key, target.private_key)
	}
	testing.expectf(t, taken > 100, "expected some files taken, got %d", taken)
}

// ── The running client ───────────────────────────────────────────

// An import reaches the settings the client works with at once: the voice engine, the people it
// plays, and the name in the open form.
@(test)
testSettingsImportAppliesLive :: proc(t: ^testing.T) {
	dir := configTestCreateTempDir("haychat_settings_live")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "settings.json"})
	alice := testFullConfig()
	defer Config_deinit(&alice)
	testing.expect_value(t, settingsFileExport(alice, "", path), "")

	bob := testOtherConfig({Server{id = 40, name = "Home", host = "home.example", port = 12345}})
	defer Config_deinit(&bob)
	testPin(&bob.servers[0], "home key")
	assert(Server_setUserVoice(&bob.servers[0], 8, 0.2, false), "expected a volume")
	assert(Server_setUserVoice(&bob.servers[0], 30, 0.3, false), "expected a volume")
	state := State_initFromConfig(bob)
	defer State_deinit(&state)
	engine := VoiceEngine_create({sink = {kind = .Null}, unpaced = true})
	defer VoiceEngine_destroy(engine)
	State_voiceApplyUserVoice(&state, engine, 40)
	state.voice.engine, state.voice.serverID = engine, 40
	defer state.voice.engine, state.voice.serverID = nil, 0

	State_openSettings(&state)
	State_settingsFileChoose(&state, path)
	form := &state.settingsFile
	testing.expect_value(t, form.error, "")
	testing.expect(t, form.confirming, "expected the confirmation")
	testing.expect_value(t, state.config.voice_ptt_key, "")
	State_settingsImportToggle(&state, .TakeNames)
	State_settingsImportConfirm(&state)
	testing.expect(t, !form.confirming, "expected the confirmation gone")
	testing.expect_value(t, form.notice, "The settings are imported.")

	testing.expect_value(t, State_voiceSettings(&state).pttKey, "F5")
	testing.expect_value(t, State_voiceSettings(&state).inputDevice, "Bob's microphone")
	testing.expect_value(t, state.voice.engineTemplate.inputGain, 1.35)
	testing.expect_value(t, state.voice.engineTemplate.gateMode, VoiceGateMode.PushToTalk)
	volume, muted := VoiceEngine_speakerControl(engine, 8)
	testing.expectf(t, volume == 1 && muted, "expected user 8 muted, got %v %v", volume, muted)
	volume, _ = VoiceEngine_speakerControl(engine, 7)
	testing.expect_value(t, volume, 0.4)
	volume, _ = VoiceEngine_speakerControl(engine, 30)
	testing.expect_value(t, volume, 0.3)
	testing.expect_value(t, state.config.display_name, "Tester")
	testing.expect_value(t, string(state.settings.displayName[:]), "Tester")
	// The other server waited for its box.
	testing.expect_value(t, len(state.config.servers), 1)
}

// Cancel changes nothing, and Import does only what is on screen: when the settings changed
// behind the confirmation, it shows the difference first.
@(test)
testSettingsImportDoesWhatItShows :: proc(t: ^testing.T) {
	dir := configTestCreateTempDir("haychat_settings_shown")
	defer configTestRemovePathIfExists(dir)
	path := configTestJoinPath({dir, "settings.json"})
	alice := testFullConfig()
	defer Config_deinit(&alice)
	testing.expect_value(t, settingsFileExport(alice, "", path), "")
	bob := testOtherConfig({Server{id = 1, name = "Other", host = "other.example", port = 1}})
	defer Config_deinit(&bob)
	state := State_initFromConfig(bob)
	defer State_deinit(&state)
	before := testText(state.config)
	form := &state.settingsFile

	State_openSettings(&state)
	State_dropFile(&state, path)
	testing.expect(t, form.confirming, "expected a dropped file asked about")
	State_settingsImportToggle(&state, .AddServers)
	State_settingsImportCancel(&state)
	State_settingsImportConfirm(&state)
	testing.expect_value(t, testText(state.config), before)

	State_settingsFileChoose(&state, path)
	voice := State_voiceSettings(&state)
	voice.inputGain = 3
	State_applyVoiceSettings(&state, voice)
	State_settingsImportConfirm(&state)
	testing.expect(t, form.confirming, "expected the new difference shown first")
	testing.expect_value(t, State_voiceSettings(&state).inputGain, 3)
	State_settingsImportConfirm(&state)
	testing.expect(t, !form.confirming, "expected it imported")
	testing.expect_value(t, State_voiceSettings(&state).inputGain, 1.35)

	// The same file again has nothing left but what the boxes stand for.
	State_settingsFileChoose(&state, path)
	testing.expect_value(t, len(form.summary[.Changes]), 0)
	State_settingsImportConfirm(&state)
	testing.expect(t, form.confirming, "expected Import to do nothing without a box")
	State_settingsImportToggle(&state, .AddServers)
	State_settingsImportConfirm(&state)
	testing.expect_value(t, len(state.config.servers), 3)
	testing.expect_value(t, len(state.serverTransports), 3)
	testing.expect_value(t, state.config.display_name, "Bob")
}

// The config file is written once and first: when it cannot be, the client keeps its settings.
@(test)
testSettingsImportIsOneWrite :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	dir := configTestCreateTempDir("haychat_settings_write")
	defer configTestRemovePathIfExists(dir)
	alice := testFullConfig()
	defer Config_deinit(&alice)
	text := testText(alice)
	bob := testOtherConfig({})
	defer Config_deinit(&bob)
	profile := keyBackupTestJoin(dir, "profile")
	assert(os.make_directory(profile) == nil, "expected the profile")
	snapshot := keyBackupTestEnterProfile(profile)
	defer keyBackupTestLeaveProfile(profile, snapshot)
	initConfigHome()
	state := State_initFromConfig(bob)
	defer State_deinit(&state)
	state.persistConfig = true
	defer state.persistConfig = false

	home := XDG_CONFIG_HOME
	XDG_CONFIG_HOME = "/dev/null/nowhere"
	summary, problem := State_importSettings(&state, transmute([]u8)text, ~{})
	XDG_CONFIG_HOME = home
	testing.expect(t, strings.contains(problem, "Nothing was changed"), problem)
	testing.expect_value(t, len(summary[.Changes]), 0)
	testing.expect_value(t, testText(state.config), testText(bob))

	summary, problem = State_importSettings(&state, transmute([]u8)text, ~{})
	SettingsFileSummary_deinit(&summary)
	testing.expect_value(t, problem, "")
	saved := loadConfig()
	defer Config_deinit(&saved)
	testing.expect_value(t, testText(saved), text)
	testing.expect_value(t, testText(state.config), text)
	testing.expect_value(t, saved.private_key, bob.private_key)
}
