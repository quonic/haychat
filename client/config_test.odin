package client

import "../common"
import "core:crypto/mlkem"
import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

configTestMutex: sync.Mutex

ConfigTestEnvSnapshot :: struct {
	home:                string,
	xdgConfigHome:       string,
	appData:             string,
	globalXdgConfigHome: string,
	globalAppData:       string,
}

configTestJoinPath :: proc(parts: []string) -> string {
	path, err := filepath.join(parts, context.temp_allocator)
	assert(err == nil, "expected test path join to succeed")
	return path
}

@(private = "file")
configTestTempDirs: int

configTestCreateTempDir :: proc(prefix: string) -> string {
	tempRoot, tempRootErr := os.temp_directory(context.temp_allocator)
	assert(tempRootErr == nil, "expected temp directory lookup to succeed")

	// Counted, since tests running at once can read the same time (above all on Windows).
	number := sync.atomic_add(&configTestTempDirs, 1)
	now := time.time_to_unix_nano(time.now())
	tempPath := configTestJoinPath({tempRoot, fmt.tprintf("%s_%d_%d", prefix, now, number)})
	makeErr := os.make_directory(tempPath)
	assert(makeErr == nil, "expected temp directory creation to succeed")
	return tempPath
}

configTestRemovePathIfExists :: proc(path: string) {
	if len(path) == 0 || !os.exists(path) {
		return
	}
	removeErr := os.remove_all(path)
	assert(removeErr == nil, "expected test path removal to succeed")
}

// No write left its temporary file (atomic_file.odin) next to path.
configTestExpectNoTemporaryFile :: proc(path: string) {
	entries, err := os.read_all_directory_by_path(filepath.dir(path), context.temp_allocator)
	assert(err == nil, "expected to list the file's directory")
	for entry in entries {
		left := strings.has_suffix(entry.name, TEMPORARY_FILE_SUFFIX)
		assert(!left, fmt.tprintf("%s was left", entry.name))
	}
}

configTestCaptureEnv :: proc() -> ConfigTestEnvSnapshot {
	return ConfigTestEnvSnapshot {
		home = os.get_env("HOME", context.temp_allocator),
		xdgConfigHome = os.get_env("XDG_CONFIG_HOME", context.temp_allocator),
		appData = os.get_env("APPDATA", context.temp_allocator),
		globalXdgConfigHome = XDG_CONFIG_HOME,
		globalAppData = APP_DATA,
	}
}

configTestSetEnv :: proc(key, value: string) {
	if len(value) == 0 {
		_ = os.unset_env(key)
		return
	}

	err := os.set_env(key, value)
	assert(err == nil, "expected test env update to succeed")
}

configTestRestoreEnv :: proc(snapshot: ConfigTestEnvSnapshot) {
	configTestSetEnv("HOME", snapshot.home)
	configTestSetEnv("XDG_CONFIG_HOME", snapshot.xdgConfigHome)
	configTestSetEnv("APPDATA", snapshot.appData)
	XDG_CONFIG_HOME = snapshot.globalXdgConfigHome
	APP_DATA = snapshot.globalAppData
}

configTestExpectedCurrentLinuxConfigPath :: proc(configHome: string) -> string {
	return strings.concatenate({configHome, "/haychat/config.json"}, context.temp_allocator)
}

configTestExpectedHistoricalLegacyLinuxConfigDir :: proc(home, configHome: string) -> string {
	return strings.concatenate({home, configHome, "/haychat"}, context.temp_allocator)
}

configTestExpectedHistoricalLegacyLinuxConfigPath :: proc(home, configHome: string) -> string {
	return strings.concatenate(
		{home, configHome, "/haychat/config.json"},
		context.temp_allocator,
	)
}

@(test)
testLegacyLinuxConfigPathUsesHistoricalDefaultHomeConfig :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		return
	}

	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})

	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)

	tempDir := configTestCreateTempDir("hc109_client_config_path")
	defer configTestRemovePathIfExists(tempDir)

	homeDir := configTestJoinPath({tempDir, "home"})
	customXdgDir := configTestJoinPath({tempDir, "custom_xdg"})
	assert(os.make_directory(homeDir) == nil, "expected test home directory creation to succeed")
	assert(
		os.make_directory(customXdgDir) == nil,
		"expected custom XDG directory creation to succeed",
	)

	configTestSetEnv("HOME", homeDir)
	configTestSetEnv("XDG_CONFIG_HOME", customXdgDir)
	XDG_CONFIG_HOME = os.get_env("XDG_CONFIG_HOME", context.temp_allocator)

	legacyPath := getLegacyLinuxConfigPath()
	defer delete(legacyPath)
	currentPath := getConfigPath()
	defer delete(currentPath)
	expectedLegacyPath := configTestExpectedHistoricalLegacyLinuxConfigPath(homeDir, customXdgDir)
	expectedCurrentPath := configTestExpectedCurrentLinuxConfigPath(customXdgDir)

	testing.expect(
		t,
		legacyPath == expectedLegacyPath,
		fmt.tprintf("expected legacy config path %q, got %q", expectedLegacyPath, legacyPath),
	)
	testing.expect(
		t,
		currentPath == expectedCurrentPath,
		fmt.tprintf("expected current config path %q, got %q", expectedCurrentPath, currentPath),
	)

	_ = t
}

@(test)
testLoadConfigMigratesHistoricalLegacyLinuxConfigToCurrentXdgPath :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		return
	}

	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})

	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)

	tempDir := configTestCreateTempDir("hc109_client_config_migration")
	defer configTestRemovePathIfExists(tempDir)

	homeDir := configTestJoinPath({tempDir, "home"})
	customXdgDir := configTestJoinPath({tempDir, "custom_xdg"})
	assert(os.make_directory(homeDir) == nil, "expected test home directory creation to succeed")
	assert(
		os.make_directory(customXdgDir) == nil,
		"expected custom XDG directory creation to succeed",
	)

	configTestSetEnv("HOME", homeDir)
	configTestSetEnv("XDG_CONFIG_HOME", customXdgDir)
	XDG_CONFIG_HOME = ""
	APP_DATA = ""

	legacyPath := configTestExpectedHistoricalLegacyLinuxConfigPath(homeDir, customXdgDir)
	legacyDir := configTestExpectedHistoricalLegacyLinuxConfigDir(homeDir, customXdgDir)
	currentPath := configTestExpectedCurrentLinuxConfigPath(customXdgDir)
	assert(
		os.make_directory_all(legacyDir) == nil,
		"expected legacy config directory creation to succeed",
	)
	legacyConfig := Config {
		display_name = "Legacy Linux Tester",
		servers      = {},
	}
	legacyJSON, legacyJSONErr := json.marshal(legacyConfig, allocator = context.temp_allocator)
	assert(legacyJSONErr == nil, "expected legacy config JSON encode to succeed")
	assert(
		os.write_entire_file_from_bytes(legacyPath, legacyJSON) == nil,
		"expected legacy config write to succeed",
	)

	loadedConfig, loadErr := loadConfig()
	defer Config_deinit(&loadedConfig)
	assert(loadErr.kind == .None, "expected the legacy config to load")
	// loadConfig allocates the process-lifetime XDG_CONFIG_HOME global; release it per test.
	defer delete(XDG_CONFIG_HOME)

	testing.expect(
		t,
		loadedConfig.display_name == "Legacy Linux Tester",
		fmt.tprintf(
			"expected migrated config to preserve display name, got %q",
			loadedConfig.display_name,
		),
	)
	testing.expect(
		t,
		os.exists(currentPath),
		"expected migrated config to be written to the current XDG path",
	)

	persistedBytes, persistedErr := os.read_entire_file_from_path(
		currentPath,
		context.temp_allocator,
	)
	assert(persistedErr == nil, "expected migrated config read to succeed")

	persistedConfig: Config
	json.unmarshal(persistedBytes, &persistedConfig)
	defer Config_deinit(&persistedConfig)
	testing.expect(
		t,
		persistedConfig.display_name == "Legacy Linux Tester",
		fmt.tprintf(
			"expected persisted migrated config to preserve display name, got %q",
			persistedConfig.display_name,
		),
	)

	_ = t
}

@(test)
testLoadConfigMigratesHistoricalLegacyLinuxConfigFromDefaultConfigHome :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		return
	}

	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})

	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)

	tempDir := configTestCreateTempDir("hc109_client_config_default_migration")
	defer configTestRemovePathIfExists(tempDir)

	homeDir := configTestJoinPath({tempDir, "home"})
	assert(os.make_directory(homeDir) == nil, "expected test home directory creation to succeed")

	defaultConfigHome := configTestJoinPath({homeDir, ".config"})
	configTestSetEnv("HOME", homeDir)
	configTestSetEnv("XDG_CONFIG_HOME", "")
	XDG_CONFIG_HOME = ""
	APP_DATA = ""

	legacyPath := configTestExpectedHistoricalLegacyLinuxConfigPath(homeDir, defaultConfigHome)
	legacyDir := configTestExpectedHistoricalLegacyLinuxConfigDir(homeDir, defaultConfigHome)
	currentPath := configTestExpectedCurrentLinuxConfigPath(defaultConfigHome)
	assert(
		os.make_directory_all(legacyDir) == nil,
		"expected legacy config directory creation to succeed",
	)

	legacyConfig := Config {
		display_name = "Default Linux Tester",
		servers      = {},
	}
	legacyJSON, legacyJSONErr := json.marshal(legacyConfig, allocator = context.temp_allocator)
	assert(legacyJSONErr == nil, "expected legacy config JSON encode to succeed")
	assert(
		os.write_entire_file_from_bytes(legacyPath, legacyJSON) == nil,
		"expected legacy config write to succeed",
	)

	loadedConfig, loadErr := loadConfig()
	defer Config_deinit(&loadedConfig)
	assert(loadErr.kind == .None, "expected the legacy config to load")
	// loadConfig allocates the process-lifetime XDG_CONFIG_HOME global; release it per test.
	defer delete(XDG_CONFIG_HOME)

	testing.expect(
		t,
		loadedConfig.display_name == "Default Linux Tester",
		fmt.tprintf(
			"expected migrated config to preserve display name, got %q",
			loadedConfig.display_name,
		),
	)
	testing.expect(
		t,
		os.exists(currentPath),
		"expected migrated config to be written to the default XDG path",
	)

	_ = t
}

// Configs written before direct messages existed carry a placeholder `friends` list. The key
// is no longer part of Config, so loading must skip it and keep everything else.
@(test)
testConfigWithRemovedFriendsKeyStillLoads :: proc(t: ^testing.T) {
	data := `{"display_name":"Old Tester","servers":[{"id":3,"name":"Old","short_name":"O",` +
		`"host":"example.org","port":12345}],"friends":[{"id":1,"display_name":"New Friend",` +
		`"public_key":"x","servers":[3],"status":"Online"}]}`
	config: Config
	err := json.unmarshal(transmute([]u8)data, &config)
	defer Config_deinit(&config)
	assert(err == nil, fmt.tprintf("expected the old config to load, got %v", err))
	assert(
		config.display_name == "Old Tester",
		fmt.tprintf("expected display name Old Tester, got %q", config.display_name),
	)
	assert(
		len(config.servers) == 1 && config.servers[0].host == "example.org",
		fmt.tprintf("expected the one saved server, got %v", config.servers),
	)
	_ = t
}

// A config without voice keys (written before voice existed, or a Config literal) gives the
// design's defaults (voice-rooms-design.md 5.3).
@(test)
testVoiceConfigKeysDefaultWhenMissing :: proc(t: ^testing.T) {
	data := `{"display_name":"Old Tester","servers":[]}`
	config: Config
	err := json.unmarshal(transmute([]u8)data, &config)
	defer Config_deinit(&config)
	assert(err == nil, fmt.tprintf("expected the config to load, got %v", err))
	settings := Config_voiceSettings(config)
	assert(
		settings.inputDevice == "" &&
		settings.outputDevice == "" &&
		settings.mode == .VoiceActivity &&
		settings.pttKey == "Left Ctrl" &&
		settings.vadThresholdDB == -45 &&
		settings.inputGain == 1 &&
		settings.outputVolume == 1 &&
		settings.bitrate == 24000,
		fmt.tprintf("expected the default voice settings, got %v", settings),
	)
	assert(
		Config_voiceSettings(Config{}) == settings,
		"expected a Config literal to give the same defaults",
	)
	_ = t
}

// Every key is read, numbers are clamped to their ranges, and invalid values fall back to the
// default instead of breaking voice.
@(test)
testVoiceConfigKeysAreValidatedAndClamped :: proc(t: ^testing.T) {
	data :=
		`{"voice_input_device":"USB Mic","voice_output_device":"Headset",` +
		`"voice_mode":"push_to_talk","voice_ptt_key":"Space","voice_vad_threshold_db":-30.5,` +
		`"voice_input_gain":0,"voice_output_volume":1.5,"voice_bitrate":32000,` +
		`"voice_listen_only":true}`
	config: Config
	err := json.unmarshal(transmute([]u8)data, &config)
	defer Config_deinit(&config)
	assert(err == nil, fmt.tprintf("expected the voice keys to load, got %v", err))
	settings := Config_voiceSettings(config)
	assert(
		settings.inputDevice == "USB Mic" &&
		settings.listenOnly &&
		settings.outputDevice == "Headset" &&
		settings.mode == .PushToTalk &&
		settings.pttKey == "Space" &&
		settings.vadThresholdDB == -30.5 &&
		settings.inputGain == 0 &&
		settings.outputVolume == 1.5 &&
		settings.bitrate == 32000,
		fmt.tprintf("expected every voice key read, a gain of 0 included, got %v", settings),
	)

	high := Config {
		voice_mode             = "shout",
		voice_ptt_key          = "Bad\nKey",
		voice_vad_threshold_db = f32(12),
		voice_input_gain       = f32(9),
		voice_output_volume    = f32(-1),
		voice_bitrate          = 1_000_000,
	}
	clamped := Config_voiceSettings(high)
	assert(
		clamped.mode == .VoiceActivity &&
		clamped.pttKey == "Left Ctrl" &&
		clamped.vadThresholdDB == 0 &&
		clamped.inputGain == 4 &&
		clamped.outputVolume == 0 &&
		clamped.bitrate == 64000,
		fmt.tprintf("expected clamped values and default strings, got %v", clamped),
	)
	low := Config {
		voice_vad_threshold_db = f32(-200),
		voice_bitrate          = 100,
	}
	lowClamped := Config_voiceSettings(low)
	assert(
		lowClamped.vadThresholdDB == -80 && lowClamped.bitrate == 12000,
		fmt.tprintf("expected the low ends of the ranges, got %v", lowClamped),
	)
	_ = t
}

// Saved settings round-trip through config.json, defaults are stored as unset (so a changed
// default still reaches the user), and the clone keeps every voice key.
@(test)
testVoiceConfigKeysRoundTripAndStoreDefaultsAsUnset :: proc(t: ^testing.T) {
	config: Config
	defer Config_deinit(&config)
	Config_setVoiceSettings(&config, VOICE_DEFAULT_SETTINGS)
	defaultJSON, defaultErr := json.marshal(config)
	defer delete(defaultJSON)
	assert(defaultErr == nil, "expected the default config to marshal")
	assert(
		!strings.contains(string(defaultJSON), "voice_"),
		fmt.tprintf("expected no voice keys for the defaults, got %s", string(defaultJSON)),
	)

	chosen := VoiceSettings {
		inputDevice    = "USB Mic",
		outputDevice   = "",
		mode           = .PushToTalk,
		pttKey         = "Right Alt",
		vadThresholdDB = -52,
		inputGain      = 0,
		outputVolume   = 1,
		bitrate        = 40000,
	}
	Config_setVoiceSettings(&config, chosen)
	assert(
		config.voice_output_volume == nil && config.voice_output_device == "",
		"expected the default output volume and device stored as unset",
	)
	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the voice config to marshal")
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(data, &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected %s to load, got %v", data, unmarshalErr))
	expected := voiceSettingsValidate(chosen)
	assert(
		Config_voiceSettings(loaded) == expected,
		fmt.tprintf(
			"expected %v back from %s, got %v",
			expected,
			data,
			Config_voiceSettings(loaded),
		),
	)

	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(
		Config_voiceSettings(clone) == expected,
		"expected Config_clone to keep every voice key",
	)
	// Setting values from the config's own strings must not read freed memory.
	Config_setVoiceSettings(&clone, Config_voiceSettings(clone))
	assert(
		Config_voiceSettings(clone) == expected,
		"expected re-applying the config's own settings to change nothing",
	)
	_ = t
}

// Loads the profile under configHome the way the client starts, and frees the XDG_CONFIG_HOME
// copy loadConfig allocates, so a test can load the same profile several times.
@(private = "file")
configTestLoadFrom :: proc(configHome: string) -> Config {
	config, err := configTestTryLoadFrom(configHome)
	assert(err.kind == .None, ConfigError_text(err))
	return config
}

// The same for a profile that may be refused. The caller frees both.
configTestTryLoadFrom :: proc(configHome: string) -> (config: Config, err: ConfigError) {
	configTestSetEnv("XDG_CONFIG_HOME", configHome)
	XDG_CONFIG_HOME = ""
	config, err = loadConfig()
	delete(XDG_CONFIG_HOME)
	XDG_CONFIG_HOME = ""
	return
}

// Rewrites device_id in configHome's config.json; an empty value removes the key.
@(private = "file")
configTestSetStoredDeviceID :: proc(configHome: string, deviceID: string) {
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	data, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(readErr == nil, "expected the saved config to be readable")
	stored: Config
	defer Config_deinit(&stored)
	assert(json.unmarshal(data, &stored) == nil, "expected the saved config to parse")
	delete(stored.device_id)
	stored.device_id = strings.clone(deviceID)
	encoded, encodeErr := json.marshal(stored, allocator = context.temp_allocator)
	assert(encodeErr == nil, "expected the edited config to encode")
	assert(os.write_entire_file_from_bytes(path, encoded) == nil, "expected the config written")
}

// The voice device ID (protocol 13) is generated once per profile and saved, survives a save
// and a load, comes back new when it is missing or malformed, and differs between profiles that
// share an identity key.
@(test)
testDeviceIDIsGeneratedOnceAndSurvivesSaveAndLoad :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		return
	}

	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	tempDir := configTestCreateTempDir("hc_client_device_id")
	defer configTestRemovePathIfExists(tempDir)
	configHome := configTestJoinPath({tempDir, "xdg"})
	otherHome := configTestJoinPath({tempDir, "other_xdg"})
	assert(os.make_directory(configHome) == nil, "expected the XDG directory created")
	assert(os.make_directory(otherHome) == nil, "expected the other XDG directory created")
	// loadConfig also looks for a legacy profile under HOME; keep that inside the test too.
	configTestSetEnv("HOME", tempDir)

	first := configTestLoadFrom(configHome)
	defer Config_deinit(&first)
	testing.expectf(
		t,
		common.voiceDeviceIDIsValid(first.device_id),
		"expected a new profile to get a valid device ID, got %q",
		first.device_id,
	)

	second := configTestLoadFrom(configHome)
	defer Config_deinit(&second)
	testing.expect(t, second.device_id == first.device_id, "expected the same ID after a load")

	// Saving and loading again, as every settings change does, keeps it.
	saveTarget := Config_clone(second)
	defer Config_deinit(&saveTarget)
	testing.expect(t, saveTarget.device_id == first.device_id, "expected the clone to keep it")
	configTestSetEnv("XDG_CONFIG_HOME", configHome)
	XDG_CONFIG_HOME = configHome
	saveConfig(saveTarget)
	XDG_CONFIG_HOME = ""
	saved := configTestLoadFrom(configHome)
	defer Config_deinit(&saved)
	testing.expect(t, saved.device_id == first.device_id, "expected the ID to survive a save")

	// A malformed or missing value is replaced and saved.
	configTestSetStoredDeviceID(configHome, "NOT-A-DEVICE-ID")
	repaired := configTestLoadFrom(configHome)
	defer Config_deinit(&repaired)
	testing.expectf(
		t,
		common.voiceDeviceIDIsValid(repaired.device_id) && repaired.device_id != first.device_id,
		"expected a malformed ID replaced by a new one, got %q",
		repaired.device_id,
	)
	reloaded := configTestLoadFrom(configHome)
	defer Config_deinit(&reloaded)
	testing.expect(t, reloaded.device_id == repaired.device_id, "expected the new ID saved")
	configTestSetStoredDeviceID(configHome, "")
	reset := configTestLoadFrom(configHome)
	defer Config_deinit(&reset)
	testing.expect(
		t,
		common.voiceDeviceIDIsValid(reset.device_id) && reset.device_id != repaired.device_id,
		"expected deleting the key to reset the ID",
	)

	// Another profile with the same identity key is another device.
	otherPath := configTestExpectedCurrentLinuxConfigPath(otherHome)
	assert(os.make_directory_all(configTestJoinPath({otherHome, "haychat"})) == nil, "mkdir")
	shared := Config {
		private_key = reset.private_key,
		public_key  = reset.public_key,
	}
	sharedJSON, sharedErr := json.marshal(shared, allocator = context.temp_allocator)
	assert(sharedErr == nil, "expected the shared-key profile to encode")
	assert(os.write_entire_file_from_bytes(otherPath, sharedJSON) == nil, "expected it written")
	other := configTestLoadFrom(otherHome)
	defer Config_deinit(&other)
	testing.expectf(
		t,
		other.public_key == reset.public_key &&
		common.voiceDeviceIDIsValid(other.device_id) &&
		other.device_id != reset.device_id,
		"expected the same identity with its own device ID, got %q and %q",
		other.device_id,
		reset.device_id,
	)
}

// voice_ptt_global defaults to on, is stored only when turned off, and survives a round trip.
@(test)
testConfigVoicePushToTalkGlobalDefaultsOnAndRoundTrips :: proc(t: ^testing.T) {
	assert(Config_voiceSettings(Config{}).pttGlobal, "expected global push-to-talk on by default")
	config: Config
	defer Config_deinit(&config)
	settings := VOICE_DEFAULT_SETTINGS
	settings.pttGlobal = false
	Config_setVoiceSettings(&config, settings)
	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the config to marshal")
	assert(
		strings.contains(string(data), `"voice_ptt_global":false`),
		fmt.tprintf("expected voice_ptt_global stored as false, got %s", string(data)),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(data, &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected %s to load, got %v", data, unmarshalErr))
	assert(!Config_voiceSettings(loaded).pttGlobal, "expected global push-to-talk off after a load")
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(!Config_voiceSettings(clone).pttGlobal, "expected Config_clone to keep the setting")

	settings.pttGlobal = true
	Config_setVoiceSettings(&config, settings)
	assert(config.voice_ptt_global == nil, "expected the default (on) stored as unset")
	_ = t
}

// voice_noise_suppression (#170) defaults to on, is stored only when turned off, and survives a
// round trip and a clone.
@(test)
testConfigVoiceNoiseSuppressionDefaultsOnAndRoundTrips :: proc(t: ^testing.T) {
	assert(Config_voiceSettings(Config{}).noiseSuppression, "expected noise suppression on")
	config: Config
	defer Config_deinit(&config)
	settings := VOICE_DEFAULT_SETTINGS
	settings.noiseSuppression = false
	Config_setVoiceSettings(&config, settings)
	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the config to marshal")
	assert(
		strings.contains(string(data), `"voice_noise_suppression":false`),
		fmt.tprintf("expected voice_noise_suppression stored as false, got %s", string(data)),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(data, &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected %s to load, got %v", data, unmarshalErr))
	assert(!Config_voiceSettings(loaded).noiseSuppression, "expected it off after a load")
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(!Config_voiceSettings(clone).noiseSuppression, "expected Config_clone to keep it")
	template := voiceDefaultEngineTemplate(clone)
	assert(!template.noiseSuppression, "expected the engine template to follow the setting")

	settings.noiseSuppression = true
	Config_setVoiceSettings(&config, settings)
	assert(config.voice_noise_suppression == nil, "expected the default (on) stored as unset")
	unset, unsetErr := json.marshal(config)
	defer delete(unset)
	assert(
		unsetErr == nil && !strings.contains(string(unset), "voice_noise_suppression"),
		fmt.tprintf("expected the key left out while unset, got %s", string(unset)),
	)
	_ = t
}

// register_url_handler (#169) defaults to on, keeps false through a round trip and a clone, and
// stays out of config.json while unset.
@(test)
testConfigRegisterURLHandlerDefaultsOnAndRoundTrips :: proc(t: ^testing.T) {
	assert(Config_registerURLHandler(Config{}), "expected the startup registration on by default")
	unsetConfig: Config
	unset, unsetErr := json.marshal(unsetConfig)
	defer delete(unset)
	assert(
		unsetErr == nil && !strings.contains(string(unset), "register_url_handler"),
		fmt.tprintf("expected the key left out while unset, got %s", string(unset)),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(transmute([]u8)string(`{"register_url_handler":false}`), &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected the config to load, got %v", unmarshalErr))
	assert(!Config_registerURLHandler(loaded), "expected false to turn it off")
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(!Config_registerURLHandler(clone), "expected Config_clone to keep it off")
	data, marshalErr := json.marshal(clone)
	defer delete(data)
	assert(
		marshalErr == nil && strings.contains(string(data), `"register_url_handler":false`),
		fmt.tprintf("expected register_url_handler stored as false, got %s", string(data)),
	)
	_ = t
}

// remove_photo_details (#287) defaults to on, is stored only when turned off, and survives a
// round trip and a clone. The Files tab's checkbox is State_toggleRemovePhotoDetails.
@(test)
testConfigRemovePhotoDetailsDefaultsOnAndRoundTrips :: proc(t: ^testing.T) {
	_ = t
	state: State
	defer Config_deinit(&state.config)
	assert(Config_removePhotoDetails(state.config), "expected photos cleaned by default")
	State_toggleRemovePhotoDetails(&state)
	assert(!Config_removePhotoDetails(state.config), "expected it turned off")
	data, marshalErr := json.marshal(state.config)
	defer delete(data)
	assert(
		marshalErr == nil && strings.contains(string(data), `"remove_photo_details":false`),
		fmt.tprintf("expected remove_photo_details stored as false, got %s", string(data)),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(data, &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected %s to load, got %v", data, unmarshalErr))
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(
		!Config_removePhotoDetails(loaded) && !Config_removePhotoDetails(clone),
		"expected it off after a load and in a clone",
	)
	State_toggleRemovePhotoDetails(&state)
	unset, unsetErr := json.marshal(state.config)
	defer delete(unset)
	assert(
		Config_removePhotoDetails(state.config) &&
		unsetErr == nil &&
		!strings.contains(string(unset), "remove_photo_details"),
		fmt.tprintf("expected the key left out while on, got %s", string(unset)),
	)
}

// Only a plain false turns it off. A mistyped value must not send photos with their details: no
// client starts on it.
@(test)
testConfigRemovePhotoDetailsMistyped :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	APP_DATA = ""
	root := configTestCreateTempDir("haychat_photo_details")
	defer configTestRemovePathIfExists(root)
	home := configTestJoinPath({root, "home"})
	assert(os.make_directory(home) == nil, "expected a home directory")
	configTestSetEnv("HOME", home)
	cases := [?]struct {
		value: string,
		loads: bool,
		on:    bool,
	} {
		{"false", true, false},
		{"true", true, true},
		{"null", true, true},
		{`"no"`, false, false},
		{`"false"`, false, false},
		{"0", false, false},
		{"{}", false, false},
	}
	for entry, index in cases {
		profile := configTestJoinPath({root, fmt.tprintf("profile%d", index)})
		path := configTestExpectedCurrentLinuxConfigPath(profile)
		directory := os.dir(path)
		assert(os.make_directory_all(directory) == nil, "expected a profile directory")
		content := fmt.tprintf(`{{"remove_photo_details":%s}}`, entry.value)
		assert(os.write_entire_file(path, content) == nil, "expected a config written")
		config, err := configTestTryLoadFrom(profile)
		defer Config_deinit(&config)
		defer ConfigError_deinit(&err)
		assert(
			(err.kind == .None) == entry.loads &&
			(!entry.loads || Config_removePhotoDetails(config) == entry.on),
			fmt.tprintf("expected %s to load: %v, on: %v", content, entry.loads, entry.on),
		)
	}
}

// voice_listen_only (#320) defaults to off, is stored only when chosen, and survives a round trip
// and a clone.
@(test)
testConfigVoiceListenOnlyRoundTrips :: proc(t: ^testing.T) {
	assert(!Config_voiceSettings(Config{}).listenOnly, "expected a microphone by default")
	config: Config
	defer Config_deinit(&config)
	settings := VOICE_DEFAULT_SETTINGS
	settings.listenOnly = true
	Config_setVoiceSettings(&config, settings)
	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(
		marshalErr == nil && strings.contains(string(data), `"voice_listen_only":true`),
		fmt.tprintf("expected voice_listen_only stored, got %s", string(data)),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	assert(json.unmarshal(data, &loaded) == nil, "expected the config to load")
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(
		Config_voiceSettings(loaded).listenOnly && Config_voiceSettings(clone).listenOnly,
		"expected it kept by a load and a clone",
	)
	// It is about the microphone: a test that sends a tone still sends it.
	tone := voiceEngineConfigWithSettings({source = {kind = .Tone}}, settings).source
	device := voiceEngineConfigWithSettings({source = {kind = .Device}}, settings).source
	assert(
		!voiceSourceIsNone(tone) && voiceSourceIsNone(device),
		"expected no microphone, and the tone",
	)
	settings.listenOnly = false
	Config_setVoiceSettings(&config, settings)
	assert(config.voice_listen_only == nil, "expected the default stored as unset")
	_ = t
}

// voice_echo_cancellation (#171) defaults to on, is stored only when turned off, and survives a
// round trip and a clone.
@(test)
testConfigVoiceEchoCancellationDefaultsOnAndRoundTrips :: proc(t: ^testing.T) {
	assert(Config_voiceSettings(Config{}).echoCancellation, "expected echo cancellation on")
	config: Config
	defer Config_deinit(&config)
	settings := VOICE_DEFAULT_SETTINGS
	settings.echoCancellation = false
	Config_setVoiceSettings(&config, settings)
	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the config to marshal")
	assert(
		strings.contains(string(data), `"voice_echo_cancellation":false`),
		fmt.tprintf("expected voice_echo_cancellation stored as false, got %s", string(data)),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(data, &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected %s to load, got %v", data, unmarshalErr))
	assert(!Config_voiceSettings(loaded).echoCancellation, "expected it off after a load")
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(!Config_voiceSettings(clone).echoCancellation, "expected Config_clone to keep it")
	template := voiceDefaultEngineTemplate(clone)
	assert(!template.echoCancellation, "expected the engine template to follow the setting")
	assert(template.noiseSuppression, "expected noise suppression left on")

	settings.echoCancellation = true
	Config_setVoiceSettings(&config, settings)
	assert(config.voice_echo_cancellation == nil, "expected the default (on) stored as unset")
	unset, unsetErr := json.marshal(config)
	defer delete(unset)
	assert(
		unsetErr == nil && !strings.contains(string(unset), "voice_echo_cancellation"),
		fmt.tprintf("expected the key left out while unset, got %s", string(unset)),
	)
	_ = t
}

// Per-server settings (server_settings.odin, user_voice.odin): display_name and user_voice
// survive a JSON round trip and a clone, are left out of config.json while unset, and a
// default volume is stored as unset.
@(test)
testServerSettingsConfigKeysRoundTrip :: proc(t: ^testing.T) {
	config := Config {
		display_name = strings.clone("alice"),
	}
	defer Config_deinit(&config)
	append(
		&config.servers,
		Server{id = 1, name = strings.clone("Plain"), host = strings.clone("a"), port = 1},
	)
	plainJSON, plainErr := json.marshal(config)
	defer delete(plainJSON)
	assert(plainErr == nil, "expected the config to marshal")
	assert(
		!strings.contains(string(plainJSON), "user_voice") &&
		!strings.contains(string(plainJSON), `"display_name":""`),
		fmt.tprintf("expected no per-server keys while unset, got %s", plainJSON),
	)

	server := &config.servers[0]
	server.display_name = strings.clone("alice-at-work")
	assert(Server_setUserVoice(server, 7, 0.5, false), "expected a volume for user 7")
	assert(Server_setUserVoice(server, 9, 1, true), "expected a mute for user 9")
	assert(Server_setUserVoice(server, 11, 1.5, false), "expected a volume for user 11")
	// Back to the default drops the entry.
	assert(Server_setUserVoice(server, 11, 1, false), "expected user 11 reset")
	assert(
		len(server.user_voice) == 2 && server.user_voice[1].volume == nil,
		fmt.tprintf("expected two entries, the mute without a volume, got %v", server.user_voice),
	)
	assert(
		Server_displayName(server^, config) == "alice-at-work",
		"expected the server's own name to win over the global one",
	)

	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the config to marshal")
	// A volume of 1 is not written; the mute-only entry has no volume key.
	assert(
		strings.contains(string(data), `"display_name":"alice-at-work","user_voice":[`) &&
		strings.contains(string(data), `{"user_id":7,"volume":0.5`) &&
		strings.contains(string(data), `{"user_id":9,"muted":true}`),
		fmt.tprintf("unexpected per-server keys in %s", data),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	unmarshalErr := json.unmarshal(data, &loaded)
	assert(unmarshalErr == nil, fmt.tprintf("expected %s to load, got %v", data, unmarshalErr))
	Config_validateServers(&loaded)
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	for copyOf in ([2]^Config{&loaded, &clone}) {
		back := copyOf.servers[0]
		volume7, muted7 := Server_userVoice(back, 7)
		volume9, muted9 := Server_userVoice(back, 9)
		volume11, muted11 := Server_userVoice(back, 11)
		assert(
			back.display_name == "alice-at-work" &&
			volume7 == 0.5 &&
			!muted7 &&
			volume9 == 1 &&
			muted9 &&
			volume11 == 1 &&
			!muted11,
			fmt.tprintf("expected the per-server keys back, got %v", back),
		)
	}
	// The clone owns its own array.
	assert(
		raw_data(clone.servers[0].user_voice) != raw_data(loaded.servers[0].user_voice),
		"expected Config_clone to copy user_voice",
	)
	_ = t
}

// Where pictures load by themselves (#142, picture_settings.odin): left out of config.json while
// unset, back after a round trip and a clone, and worth something only with the pin they were
// chosen under.
@(test)
testPictureConfigKeysRoundTrip :: proc(t: ^testing.T) {
	config := Config{}
	defer Config_deinit(&config)
	append(&config.servers, Server{id = 1, name = strings.clone("One"), host = strings.clone("a")})
	server := &config.servers[0]
	Config_validateServers(&config)
	plain, plainErr := json.marshal(config)
	defer delete(plain)
	assert(
		plainErr == nil && !strings.contains(string(plain), "picture_"),
		fmt.tprintf("expected no picture keys while unset, got %s", plain),
	)
	testing.expect(t, Config_pictureAutoLoad(config), "expected pictures on by default")
	testing.expect(t, !Server_setPictureRoom(server, 3, true), "expected no choice without a pin")

	keys := [2]string{strings.repeat("5e", 32), strings.repeat("6f", 32)}
	defer delete(keys[0])
	defer delete(keys[1])
	Server_setPins(server, keys[0], "")
	Config_setPictureAutoLoad(&config, false)
	config.picture_play_animations = false
	testing.expect(t, Server_setPictureRoom(server, 3, true), "expected room 3 chosen")
	testing.expect(t, !Server_setPictureRoom(server, 3, true), "expected nothing new")
	testing.expect(t, Server_setPictureRoom(server, 4, true), "expected room 4 chosen")
	testing.expect(t, Server_setPictureRoom(server, 4, false), "expected room 4 given up")
	seven, eight := pictureIdentity({0 = 7}), pictureIdentity({0 = 8})
	testing.expect(t, !Server_setPicturePerson(server, 7, "", true), "expected a key needed")
	testing.expect(t, Server_setPicturePerson(server, 7, seven, true), "expected person 7 on")
	testing.expect(t, Server_setPicturePerson(server, 8, eight, true), "expected person 8 on")
	testing.expect(t, Server_setPicturePerson(server, 8, eight, false), "expected person 8 off")
	data, err := json.marshal(config)
	defer delete(data)
	// The SHA-256 of the byte 7 and 31 zeros.
	expected :=
		`"picture_rooms":[3],"picture_people":[{"user_id":7,"load":true,"identity_sha256":"` +
		`f5411ec7e51e46159c654bdbdf3cc20785a217b87384810ed2e541dc0016943a"},` +
		`{"user_id":8,"load":false}],"picture_server_key":"5e`
	assert(
		err == nil &&
		strings.contains(string(data), expected) &&
		strings.contains(string(data), `"picture_auto_load":false`),
		fmt.tprintf("unexpected picture keys in %s", data),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	assert(json.unmarshal(data, &loaded) == nil, "expected the config to load")
	Config_validateServers(&loaded)
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	for copyOf in ([2]^Config{&loaded, &clone}) {
		back := &copyOf.servers[0]
		testing.expect(t, !Config_pictureAutoLoad(copyOf^), "expected the switch off")
		testing.expect_value(t, copyOf.picture_play_animations, false)
		testing.expect(t, Server_pictureRoom(back^, 3) && !Server_pictureRoom(back^, 4))
		testing.expect_value(t, Server_picturePerson(back^, 7, seven), true)
		testing.expect_value(t, Server_picturePerson(back^, 8, eight), false)
		testing.expect_value(t, Server_picturePerson(back^, 9, seven), nil)

		// Somebody else has the ID now, or nobody is known to: the yes was not for them, and a no
		// is nothing they could gain from.
		testing.expect_value(t, Server_picturePerson(back^, 7, eight), nil)
		testing.expect_value(t, Server_picturePerson(back^, 7, ""), nil)
		testing.expect_value(t, Server_picturePerson(back^, 8, seven), false)
		testing.expect_value(t, Server_picturePerson(back^, 8, ""), false)

		// Another server's rooms and people have the same numbers.
		Server_setPins(back, keys[1], "")
		testing.expect(t, !Server_pictureRoom(back^, 3), "expected no choice under another pin")
		testing.expect_value(t, Server_picturePerson(back^, 8, eight), nil)
		Server_setPins(back, keys[0], "")
		testing.expect_value(t, Server_picturePerson(back^, 8, eight), false)
		Server_setPins(back, keys[1], "")
		testing.expect(t, Server_setPicturePerson(back, 7, seven, true), "expected a new choice")
		testing.expect_value(t, len(back.picture_people), 1)
		testing.expect_value(t, len(back.picture_rooms), 0)
	}
	Config_setPictureAutoLoad(&loaded, true)
	testing.expect_value(t, loaded.picture_auto_load, nil)
}

@(test)
testPictureConfigKeysAreValidated :: proc(t: ^testing.T) {
	nine := pictureIdentity({0 = 9})
	text := fmt.tprintf(
		`{{"servers":[{{"id":1,"name":"One","host":"a","port":1,` +
		`"picture_rooms":[4,0,-1,4,5],"picture_people":[` +
		`{{"user_id":0,"load":true,"identity_sha256":"%s"}},` +
		`{{"user_id":6,"load":true,"identity_sha256":"%s"}},` +
		`{{"user_id":7,"identity_sha256":"left"}},{{"user_id":6,"load":false}},` +
		`{{"user_id":8,"load":true}},{{"user_id":5,"load":true,"identity_sha256":"9f"}},` +
		`{{"user_id":9,"load":true,"identity_sha256":"%s"}}]}}]}}`,
		nine,
		nine,
		nine,
	)
	config: Config
	defer Config_deinit(&config)
	assert(json.unmarshal(transmute([]u8)text, &config) == nil, "expected the config to parse")
	Config_validateServers(&config)
	server := &config.servers[0]
	testing.expectf(
		t,
		slice.equal(server.picture_rooms[:], []int{4, 5}),
		"expected rooms 4 and 5, got %v",
		server.picture_rooms,
	)
	testing.expectf(
		t,
		slice.equal(
			server.picture_people[:],
			[]ServerPicturePerson{{user_id = 7}, {user_id = 6}, {9, true, nine}},
		),
		"expected the last word about each person, got %v",
		server.picture_people,
	)

	// Full lists forget the oldest room, and the oldest yes, never a no.
	key := strings.repeat("5e", 32)
	defer delete(key)
	Server_setPins(server, key, "")
	Server_setPicturePerson(server, 1, "", false)
	for id in 2 ..= SERVER_PICTURE_PEOPLE_MAX + 1 {
		testing.expect(t, Server_setPicturePerson(server, id, nine, true), "expected a yes")
	}
	testing.expect_value(t, len(server.picture_people), SERVER_PICTURE_PEOPLE_MAX)
	testing.expect_value(t, Server_picturePerson(server^, 1, nine), false)
	testing.expect_value(t, Server_picturePerson(server^, 2, nine), nil)
	testing.expect_value(t, Server_picturePerson(server^, 3, nine), true)
	for id in 1 ..= SERVER_PICTURE_ROOMS_MAX + 1 {
		testing.expect(t, Server_setPictureRoom(server, id, true), "expected a room stored")
	}
	testing.expect_value(t, len(server.picture_rooms), SERVER_PICTURE_ROOMS_MAX)
	testing.expect(t, !Server_pictureRoom(server^, 1) && Server_pictureRoom(server^, 2))
}

// A hand-edited config is made usable: a blank per-server name means the global one, invalid
// user IDs and default entries go, volumes are clamped, a repeated user keeps its last entry,
// and a name of the wrong length is kept for the transport to refuse visibly.
@(test)
testServerSettingsConfigKeysAreValidated :: proc(t: ^testing.T) {
	text := `{"display_name":"alice","servers":[` +
		`{"id":1,"name":"One","host":"a","port":1,"display_name":"  work  ","user_voice":[` +
		`{"user_id":0,"volume":0.5},{"user_id":-3,"muted":true},{"user_id":4,"volume":9},` +
		`{"user_id":5,"volume":-1},{"user_id":6},{"user_id":7,"volume":1},` +
		`{"user_id":8,"volume":0.25},{"user_id":8,"volume":1.75,"muted":true}]},` +
		`{"id":2,"name":"Two","host":"b","port":1,"display_name":"   "},` +
		`{"id":3,"name":"Three","host":"c","port":1,"display_name":"a"}]}`
	config: Config
	defer Config_deinit(&config)
	unmarshalErr := json.unmarshal(transmute([]u8)text, &config)
	assert(unmarshalErr == nil, fmt.tprintf("expected the config to parse, got %v", unmarshalErr))
	Config_validateServers(&config)

	one := config.servers[0]
	assert(
		one.display_name == "work",
		fmt.tprintf("expected a trimmed name, got %q", one.display_name),
	)
	assert(
		len(one.user_voice) == 3,
		fmt.tprintf("expected users 4, 5 and 8 kept, got %v", one.user_voice),
	)
	volume4, _ := Server_userVoice(one, 4)
	volume5, _ := Server_userVoice(one, 5)
	volume8, muted8 := Server_userVoice(one, 8)
	assert(
		volume4 == SERVER_USER_VOICE_VOLUME_MAX && volume5 == 0,
		fmt.tprintf("expected volumes clamped to 0..2, got %v and %v", volume4, volume5),
	)
	assert(
		volume8 == 1.75 && muted8,
		fmt.tprintf("expected the last entry of user 8, got %v %v", volume8, muted8),
	)
	assert(config.servers[1].display_name == "", "expected a blank name to mean the global one")
	assert(
		Server_displayName(config.servers[1], config) == "alice",
		"expected the global name for a server without its own",
	)
	assert(config.servers[2].display_name == "a", "expected a too short name kept as written")
	transport := ClientServerTransport_initForServer(config.servers[2], config)
	defer ClientServerTransport_deinit(&transport)
	assert(
		transport.configInvalid && transport.lastError == CLIENT_INVALID_NICKNAME_MESSAGE,
		fmt.tprintf("expected the transport to refuse the name, got %q", transport.lastError),
	)

	// The table is bounded; a new user beyond it is refused, an existing one still changes.
	full: Server
	defer Server_deinit(&full)
	for userID in 1 ..= SERVER_USER_VOICE_MAX_ENTRIES {
		assert(Server_setUserVoice(&full, userID, 0.5, false), "expected room in the table")
	}
	assert(
		!Server_setUserVoice(&full, SERVER_USER_VOICE_MAX_ENTRIES + 1, 0.5, false),
		"expected a full table to refuse a new user",
	)
	assert(Server_setUserVoice(&full, 1, 1, true), "expected an existing user to change")
	assert(
		Server_setUserVoice(&full, SERVER_USER_VOICE_MAX_ENTRIES + 1, 1, false),
		"expected a default for an unknown user to need no slot",
	)
	assert(!Server_setUserVoice(&full, 0, 0.5, false), "expected user ID 0 refused")
	_ = t
}

// Rewrites configHome's config.json through edit.
@(private = "file")
configTestEditStored :: proc(configHome: string, edit: proc(config: ^Config)) {
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	data, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(readErr == nil, "expected the saved config to be readable")
	stored: Config
	defer Config_deinit(&stored)
	assert(json.unmarshal(data, &stored) == nil, "expected the saved config to parse")
	edit(&stored)
	encoded, encodeErr := json.marshal(stored, allocator = context.temp_allocator)
	assert(encodeErr == nil, "expected the edited config to encode")
	assert(os.write_entire_file_from_bytes(path, encoded) == nil, "expected the config written")
}

// configHome's config.json as stored, without loadConfig's repairs. The caller frees it.
@(private = "file")
configTestReadStored :: proc(configHome: string) -> Config {
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	data, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(readErr == nil, "expected the saved config to be readable")
	stored: Config
	assert(json.unmarshal(data, &stored) == nil, "expected the saved config to parse")
	return stored
}

// The encryption key (e2ee-design.md 2.2, 9.3) is generated once, signed by the identity key,
// kept across a save and a load, and completed when a part is missing that an older version did
// not write or that the user took out. testConfigNeverOverwritten has what is refused.
@(test)
testEncryptionKeyIsGeneratedOnceAndCompleted :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		_ = t
		return
	}

	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	tempDir := configTestCreateTempDir("hc_client_encryption_key")
	defer configTestRemovePathIfExists(tempDir)
	configHome := configTestJoinPath({tempDir, "xdg"})
	assert(os.make_directory(configHome) == nil, "expected the XDG directory created")
	configTestSetEnv("HOME", tempDir)

	first := configTestLoadFrom(configHome)
	defer Config_deinit(&first)
	keyPair, bundle, ok := Config_encryptionKey(first)
	common.EncryptionKeyPair_wipe(&keyPair)
	identity, _ := common.identityPublicKeyFromHex(first.public_key)
	assert(
		ok &&
		bundle.identityPublicKey == identity &&
		common.verifyEncryptionKeyBundle(bundle) &&
		first.encryption_key_created_at > 0 &&
		len(first.encryption_private_key) == 64 &&
		len(first.encryption_public_key) == 64 &&
		len(first.encryption_key_signature) == 128,
		"expected a new profile to get a valid, signed encryption key",
	)
	// The file stays readable by the user only, and no temporary file is left behind.
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	info, statErr := os.stat(path, context.temp_allocator)
	assert(statErr == nil, "expected the config to exist")
	assert(
		info.mode & os.perm(0o077) == {},
		fmt.tprintf("expected config.json to be 0600, got %v", info.mode),
	)
	configTestExpectNoTemporaryFile(path)

	// Protocol 39 (#246): the bundle is version 2, with the ML-KEM key of the saved seed,
	// expanded once into memory.
	assert(
		len(first.encryption_kem_seed) == 2 * common.KEM_SEED_SIZE &&
		bundle.kemAlgorithm == .MLKEM768,
		"expected a 64-byte ML-KEM seed and a version 2 bundle",
	)
	decapsulationKey, kemOK := Config_kemDecapsulationKey(first)
	assert(kemOK, "expected the ML-KEM key expanded at load")
	ownKEM: common.KEMPublicKeyBytes
	mlkem.decapsulation_key_encaps_bytes(decapsulationKey, ownKEM[:])
	assert(ownKEM == bundle.kemPublicKey, "expected the bundle to sign the seed's ML-KEM key")
	raw, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(
		strings.contains(string(raw), `"encryption_kem_seed"`) &&
		!strings.contains(string(raw), `"kem"`),
		"expected the seed saved and the expanded key kept out of config.json",
	)

	second := configTestLoadFrom(configHome)
	defer Config_deinit(&second)
	assert(
		second.encryption_private_key == first.encryption_private_key &&
		second.encryption_public_key == first.encryption_public_key &&
		second.encryption_key_signature == first.encryption_key_signature &&
		second.encryption_key_created_at == first.encryption_key_created_at &&
		second.encryption_kem_seed == first.encryption_kem_seed,
		"expected the same encryption key and ML-KEM seed after a load",
	)

	Case :: struct {
		label:     string,
		edit:      proc(config: ^Config),
		// Whether the X25519 key and the ML-KEM seed stay: a kept key's bundle is signed again,
		// newer.
		keepsKey:  bool,
		keepsSeed: bool,
	}
	cases := [?]Case {
		{"no encryption key", proc(config: ^Config) {
				common.wipeAndDeleteString(&config.encryption_private_key)
				common.wipeAndDeleteString(&config.encryption_public_key)
				common.wipeAndDeleteString(&config.encryption_key_signature)
				common.wipeAndDeleteString(&config.encryption_kem_seed)
			}, false, false},
		{"a key without a signature", proc(config: ^Config) {
				common.wipeAndDeleteString(&config.encryption_key_signature)
			}, true, true},
		// The way to use the keys under another identity (docs/client-configuration.md).
		{"a key without a signature and another identity", proc(config: ^Config) {
				privateKey, publicKey, _ := common.generateIdentityKeyPair()
				delete(config.private_key)
				delete(config.public_key)
				config.private_key = common.identityPrivateKeyToHex(privateKey)
				config.public_key = common.identityPublicKeyToHex(publicKey)
				common.wipeAndDeleteString(&config.encryption_key_signature)
				for list in config.device_lists {
					delete(list)
				}
				clear(&config.device_lists)
			}, true, true},
		// A profile from before protocol 39: a version 1 bundle and no seed.
		{"a version 1 profile", proc(config: ^Config) {
				identity, _ := common.identityPrivateKeyFromHex(config.private_key)
				encryption: common.EncryptionPublicKeyBytes
				common.decodeHexIntoBuffer(config.encryption_public_key, encryption[:])
				v1, _ := common.signEncryptionKeyBundleV1(identity, encryption,
					config.encryption_key_created_at)
				delete(config.encryption_key_signature)
				config.encryption_key_signature = common.encodeBytesToHex(v1.signature[:])
				delete(config.encryption_kem_seed)
				config.encryption_kem_seed = ""
			}, true, false},
	}
	previous := Config_clone(first)
	defer Config_deinit(&previous)
	for testCase in cases {
		configTestEditStored(configHome, testCase.edit)
		edited := configTestReadStored(configHome)
		defer Config_deinit(&edited)
		complete := configTestLoadFrom(configHome)
		defer Config_deinit(&complete)
		completePair, completeBundle, completeOK := Config_encryptionKey(complete)
		common.EncryptionKeyPair_wipe(&completePair)
		completeIdentity, _ := common.identityPublicKeyFromHex(complete.public_key)
		_, completeKEM := Config_kemDecapsulationKey(complete)
		assert(
			completeOK &&
			completeKEM &&
			completeBundle.identityPublicKey == completeIdentity &&
			completeBundle.kemAlgorithm == .MLKEM768 &&
			(complete.encryption_public_key == previous.encryption_public_key) ==
				testCase.keepsKey &&
			(complete.encryption_kem_seed == previous.encryption_kem_seed) == testCase.keepsSeed,
			fmt.tprintf(
				"expected %s to be completed with a valid bundle (key kept %v, seed kept %v)",
				testCase.label,
				testCase.keepsKey,
				testCase.keepsSeed,
			),
		)
		if testCase.keepsKey {
			// Peers upgrade or replace their pin only for a newer bundle.
			assert(
				complete.encryption_key_created_at > edited.encryption_key_created_at,
				fmt.tprintf("expected %s's new bundle to be newer than the stored one",
					testCase.label),
			)
		}
		// They were saved: the next load keeps them.
		again := configTestLoadFrom(configHome)
		defer Config_deinit(&again)
		assert(
			again.encryption_public_key == complete.encryption_public_key &&
			again.encryption_kem_seed == complete.encryption_kem_seed &&
			again.encryption_key_signature == complete.encryption_key_signature,
			fmt.tprintf("expected the keys completed for %s to be saved", testCase.label),
		)
		Config_deinit(&previous)
		previous = Config_clone(complete)
	}
}

// A finished profile's config.json with one entry on each line, as somebody who edits it by hand
// may have it, and the config in it. The caller frees the config.
@(private = "file")
configTestCompleteProfile :: proc(configHome: string) -> (text: string, config: Config) {
	made := configTestLoadFrom(configHome)
	Config_deinit(&made)
	configTestEditStored(configHome, proc(config: ^Config) {
		config.display_name = strings.clone("Alice")
		for name, index in ([]string{"home", "work"}) {
			server := Server {
				id                        = index + 1,
				name                      = strings.clone(name),
				host                      = strings.clone("127.0.0.1"),
				port                      = 12345,
				pinned_server_public_key  = strings.repeat("5e", 32),
				pinned_server_fingerprint = strings.repeat("c7", 32),
			}
			append(&server.user_voice, ServerUserVoice{user_id = 7, muted = true})
			append(&server.user_voice, ServerUserVoice{user_id = 8, muted = true})
			append(&config.servers, server)
		}
	})
	config = configTestReadStored(configHome)
	encoded, err := json.marshal(config, {pretty = true}, context.temp_allocator)
	assert(err == nil, "expected the config to encode")
	return string(encoded), config
}

// text with the value of its first entry called name replaced; an empty value leaves an empty line.
@(private = "file")
configTestWithValue :: proc(text, name, value: string) -> string {
	key := fmt.tprintf("\"%s\": ", name)
	at := strings.index(text, key)
	assert(at > 0, fmt.tprintf("expected %s in the config", name))
	end := at + strings.index_byte(text[at:], '\n')
	if len(value) == 0 {
		return strings.concatenate({text[:at], text[end:]}, context.temp_allocator)
	}
	comma := text[end - 1] == ',' ? "," : ""
	return strings.concatenate(
		{text[:at], key, value, comma, text[end:]},
		context.temp_allocator,
	)
}

// The line of the first entry called name, or after it.
@(private = "file")
configTestLineOf :: proc(text, name: string, from := 0) -> int {
	at := strings.index(text[from:], fmt.tprintf("\"%s\"", name))
	assert(at >= 0, fmt.tprintf("expected %s in the config", name))
	return 1 + strings.count(text[:from + at], "\n")
}

// Starts on configHome as it is, which must be refused with kind, and the profile must be the same
// afterwards: the same files, the same bytes. Returns what the client says.
@(private = "file")
configTestExpectRefused :: proc(
	configHome: string,
	kind: ConfigErrorKind,
	what: string,
) -> (
	text: string,
	err: ConfigError,
) {
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	directory := os.dir(path)
	before := keyBackupTestNames(directory)
	bytes, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	config: Config
	config, err = configTestTryLoadFrom(configHome)
	defer Config_deinit(&config)
	assert(err.kind == kind, fmt.tprintf("%s: expected %v, got %v", what, kind, err))
	assert(
		len(config.private_key) == 0 && len(config.servers) == 0,
		fmt.tprintf("%s: expected no part of the config", what),
	)
	assert(
		slice.equal(keyBackupTestNames(directory), before),
		fmt.tprintf("%s: expected no other file made or removed", what),
	)
	after, readAgainErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(
		readErr == readAgainErr && slice.equal(after, bytes),
		fmt.tprintf("%s: expected the file as it was", what),
	)
	text = ConfigError_text(err)
	assert(
		strings.contains(text, path) &&
		(kind == .NotSaved || strings.contains(text, "was left as it is")),
		fmt.tprintf("%s: expected the path in %q", what, text),
	)
	return
}

// #298: a client that cannot read all of config.json, or finds keys in it that are not valid, does
// not start and changes nothing. It used to go on with a part of the file, make a new identity key
// for what was missing and save that over the account.
@(test)
testConfigNeverOverwritten :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc298_refused")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	good, config := configTestCompleteProfile(configHome)
	defer Config_deinit(&config)

	otherPrivate, otherPublic, _ := common.generateIdentityKeyPair()
	otherPrivateHex := common.identityPrivateKeyToHex(otherPrivate)
	defer delete(otherPrivateHex)
	otherPublicHex := common.identityPublicKeyToHex(otherPublic)
	defer delete(otherPublicHex)
	quoted :: proc(value: string) -> string {
		return fmt.tprintf("\"%s\"", value)
	}
	replaced :: proc(text, old, new: string) -> string {
		assert(strings.contains(text, old), fmt.tprintf("expected %s in the config", old))
		result, _ := strings.replace(text, old, new, 1, context.temp_allocator)
		return result
	}
	lastLine := 1 + strings.count(good, "\n")
	secondServer := strings.last_index(good, `"pinned_server_public_key"`)
	wide := strings.builder_make(context.temp_allocator)
	for character in transmute([]u8)good {
		strings.write_byte(&wide, character)
		strings.write_byte(&wide, 0)
	}
	utf16 := strings.to_string(wide)
	// What is in own_devices has names of its own, which are not named to the user.
	lastName := len(config.own_devices) > 0 ? "" : "encryption_kem_seed"
	badHex := quoted(strings.concatenate({"zz", config.private_key[2:]}, context.temp_allocator))
	otherSeed := quoted(strings.repeat("ab", common.KEM_SEED_SIZE, context.temp_allocator))

	Case :: struct {
		what: string,
		text: string,
		kind: ConfigErrorKind,
		line: int, // 0: none is named
		name: string,
	}
	cases := []Case {
		// Not all of it is there, or it is not JSON.
		{"an empty file", "", .Empty, 0, ""},
		{"a file of white space", " \r\n\t\n", .Empty, 0, ""},
		{"a file of zeros", strings.repeat("\x00", 900, context.temp_allocator), .Empty, 0, ""},
		{"UTF-16 with its mark", fmt.tprintf("\xff\xfe%s", utf16), .UTF16, 0, ""},
		{"UTF-16 the other way round", fmt.tprintf("\xfe\xff\x00%s", utf16), .UTF16, 0, ""},
		{"UTF-16 without its mark", utf16, .ZeroByte, 1, ""},
		// To the JSON reader the first is only a name it does not know.
		{"zeros in a name", replaced(good, `"device_id"`, "\"device\x00\x00\x00\""), .ZeroByte,
			configTestLineOf(good, "device_id"), ""},
		{"zeros in a value", replaced(good, `"Alice"`, "\"Al\x00ce\""), .ZeroByte,
			configTestLineOf(good, "display_name"), ""},
		{"zeros after the end", fmt.tprintf("%s\n\x00\x00", good), .ZeroByte, lastLine + 1, ""},
		{"a file cut off in a key", good[:strings.index(good, config.public_key) + 20], .Syntax,
			configTestLineOf(good, "public_key"), "public_key"},
		{"a file without its last brace", strings.trim_right(good, "}\n"), .Syntax,
			lastLine - 1, lastName},
		{"a missing comma",
			replaced(good, `"Alice",`, `"Alice"`), .Syntax,
			configTestLineOf(good, "display_name") + 1, "display_name"},
		{"a missing quote",
			replaced(good, quoted(config.private_key), quoted(config.private_key)[1:]), .Syntax,
			configTestLineOf(good, "private_key"), "private_key"},
		{"a value without a colon", replaced(good, `"display_name":`, `"display_name"`), .Syntax,
			configTestLineOf(good, "display_name"), "public_key"},
		{"a key where a name should be",
			replaced(good, `"display_name":`, fmt.tprintf(`"%s"`, config.private_key)), .Syntax,
			configTestLineOf(good, "display_name"), "public_key"},
		{"a key as a name, and later a mistake",
			replaced(good, `"display_name":`, fmt.tprintf(`"%s": 1 1,`, config.private_key)),
			.Syntax, configTestLineOf(good, "display_name"), ""},
		{"something after the end", fmt.tprintf("%s\nx", good), .Syntax, lastLine + 1, lastName},
		{"text that is no JSON at all", config.private_key, .Syntax, 1, ""},

		// It is JSON, but not a config.
		{"a list", "[]", .Value, 1, ""},
		{"a string", quoted(config.private_key), .Value, 1, ""},
		{"nothing, said in JSON", "// was a config\nnull", .Value, 2, ""},
		{"a key that is a number", configTestWithValue(good, "private_key", "12"), .Value,
			configTestLineOf(good, "private_key"), "private_key"},
		{"servers that are a string", replaced(good, `"servers": [`, `"servers": "", "x": [`),
			.Value, configTestLineOf(good, "servers"), "servers"},
		{"a port that is a word", configTestWithValue(good, "port", `"a"`), .Value,
			configTestLineOf(good, "port"), "port"},
		{"a port that does not fit", configTestWithValue(good, "port", "4294979641"), .Value,
			configTestLineOf(good, "port"), "port"},
		{"a mistyped setting", replaced(good, "{", `{"remove_photo_details": "no",`), .Value, 1,
			"remove_photo_details"},
		// Not a microphone opened after all.
		{"a mistyped microphone setting",
			replaced(good, "{", `{"voice_listen_only": "true",`), .Value, 1, "voice_listen_only"},
		{"a second identity key",
			replaced(good, `"display_name"`, `"private_key": "", "display_name"`), .Repeated,
			configTestLineOf(good, "display_name"), "private_key"},
		// Both servers have the names once, and that is fine.
		{"a second pin in one server",
			strings.concatenate(
				{good[:secondServer], `"host": "", `, good[secondServer:]},
				context.temp_allocator,
			),
			.Repeated, configTestLineOf(good, "pinned_server_public_key", secondServer), "host"},

		// The identity key.
		{"no private key", configTestWithValue(good, "private_key", ""), .KeyMissing,
			configTestLineOf(good, "public_key"), "public_key"},
		{"an empty private key", configTestWithValue(good, "private_key", `""`), .KeyMissing,
			configTestLineOf(good, "public_key"), "public_key"},
		{"no public key", configTestWithValue(good, "public_key", ""), .KeyMissing,
			configTestLineOf(good, "private_key"), "private_key"},
		{"a private key that is not hex", configTestWithValue(good, "private_key", badHex),
			.KeyInvalid, configTestLineOf(good, "private_key"), "private_key"},
		{"a private key that is too short",
			configTestWithValue(good, "private_key", quoted(config.private_key[2:])),
			.KeyInvalid, configTestLineOf(good, "private_key"), "private_key"},
		{"a public key that is not hex", configTestWithValue(good, "public_key", badHex),
			.KeyInvalid, configTestLineOf(good, "public_key"), "public_key"},
		{"another account's public key",
			configTestWithValue(good, "public_key", quoted(otherPublicHex)),
			.KeyMismatch, configTestLineOf(good, "public_key"), "public_key"},

		// The encryption keys.
		{"no private encryption key", configTestWithValue(good, "encryption_private_key", ""),
			.KeyMissing, configTestLineOf(good, "encryption_public_key"),
			"encryption_public_key"},
		{"an ML-KEM seed without the other encryption keys",
			configTestWithValue(
				configTestWithValue(good, "encryption_private_key", ""),
				"encryption_public_key",
				"",
			),
			.KeyMissing, configTestLineOf(good, "encryption_kem_seed"), "encryption_kem_seed"},
		{"a signature without the encryption keys",
			configTestWithValue(
				configTestWithValue(
					configTestWithValue(good, "encryption_private_key", ""),
					"encryption_public_key",
					"",
				),
				"encryption_kem_seed",
				`""`,
			),
			.KeyMissing, configTestLineOf(good, "encryption_key_signature"),
			"encryption_key_signature"},
		{"no public encryption key", configTestWithValue(good, "encryption_public_key", ""),
			.KeyMissing, configTestLineOf(good, "encryption_private_key"),
			"encryption_private_key"},
		{"a private encryption key that is not hex",
			configTestWithValue(good, "encryption_private_key", badHex), .KeyInvalid,
			configTestLineOf(good, "encryption_private_key"), "encryption_private_key"},
		{"a public encryption key that is too short",
			configTestWithValue(good, "encryption_public_key", `"ab"`), .KeyInvalid,
			configTestLineOf(good, "encryption_public_key"), "encryption_public_key"},
		{"another public encryption key",
			configTestWithValue(good, "encryption_public_key", quoted(otherPublicHex)),
			.KeyMismatch, configTestLineOf(good, "encryption_public_key"),
			"encryption_public_key"},
		{"an ML-KEM seed that is too short",
			configTestWithValue(good, "encryption_kem_seed", `"abab"`), .KeyInvalid,
			configTestLineOf(good, "encryption_kem_seed"), "encryption_kem_seed"},
		{"another ML-KEM seed", configTestWithValue(good, "encryption_kem_seed", otherSeed),
			.KeyMismatch, configTestLineOf(good, "encryption_key_signature"),
			"encryption_key_signature"},
		{"a lost ML-KEM seed",
			replaced(good, `"encryption_kem_seed"`, `"encryption_kem_sead"`), .KeyMismatch,
			configTestLineOf(good, "encryption_key_signature"), "encryption_key_signature"},
		{"a signature that is not hex",
			configTestWithValue(good, "encryption_key_signature", `"zz"`), .KeyMismatch,
			configTestLineOf(good, "encryption_key_signature"), "encryption_key_signature"},
		{"a signature from another time",
			configTestWithValue(good, "encryption_key_created_at", "1"), .KeyMismatch,
			configTestLineOf(good, "encryption_key_signature"), "encryption_key_signature"},
		{"another account's identity key",
			configTestWithValue(
				configTestWithValue(good, "private_key", quoted(otherPrivateHex)),
				"public_key",
				quoted(otherPublicHex),
			),
			.KeyMismatch, configTestLineOf(good, "encryption_key_signature"),
			"encryption_key_signature"},
	}
	secrets := []string {
		config.private_key,
		config.encryption_private_key,
		config.encryption_kem_seed,
		config.encryption_key_signature,
		otherPrivateHex,
	}
	for entry in cases {
		assert(os.write_entire_file(path, entry.text) == nil, "expected the config written")
		text, err := configTestExpectRefused(configHome, entry.kind, entry.what)
		defer ConfigError_deinit(&err)
		assert(
			err.place.line == entry.line && err.name == entry.name,
			fmt.tprintf(
				"%s: expected line %d and %q, got %q",
				entry.what,
				entry.line,
				entry.name,
				text,
			),
		)
		dialog := ConfigError_dialogText(err)
		words, _ := strings.replace_all(dialog, "\n", " ", context.temp_allocator)
		assert(
			strings.contains(words, text) &&
			strings.contains(words, ConfigError_advice(err)) &&
			strings.contains(words, CONFIG_ERROR_DOCS_SECTION),
			fmt.tprintf("%s: expected the text and the advice in %q", entry.what, dialog),
		)
		for line in strings.split_lines(dialog, context.temp_allocator) {
			assert(
				len(line) <= CONFIG_ERROR_DIALOG_COLUMNS || !strings.contains(line, " "),
				fmt.tprintf("%s: expected short lines, got %q", entry.what, line),
			)
		}
		for secret in secrets {
			for at := 0; at + 8 <= len(secret); at += 1 {
				assert(
					!strings.contains(text, secret[at:at + 8]),
					fmt.tprintf("%s: expected no part of a key in the message", entry.what),
				)
			}
		}
	}

	// Corrected, it is the same account again.
	assert(os.write_entire_file(path, good) == nil, "expected the config written")
	loaded := configTestLoadFrom(configHome)
	defer Config_deinit(&loaded)
	assert(
		loaded.private_key == config.private_key &&
		loaded.encryption_private_key == config.encryption_private_key &&
		loaded.encryption_kem_seed == config.encryption_kem_seed &&
		loaded.encryption_key_signature == config.encryption_key_signature &&
		len(loaded.servers) == 2,
		"expected the account and its servers back",
	)
}

// #298, what is not in the file's text: something else is in its place, it cannot be read, or it
// is a link to a file that is not there now.
@(test)
testConfigThatCannotBeOpenedIsNotReplaced :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc298_unopened")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)

	directoryHome := configTestJoinPath({root, "directory"})
	assert(
		os.make_directory_all(configTestExpectedCurrentLinuxConfigPath(directoryHome)) == nil,
		"expected a directory in the file's place",
	)
	_, directoryErr := configTestExpectRefused(directoryHome, .ReadFailed, "a directory")
	ConfigError_deinit(&directoryErr)

	deniedHome := configTestJoinPath({root, "denied"})
	made := configTestLoadFrom(deniedHome)
	defer Config_deinit(&made)
	deniedPath := configTestExpectedCurrentLinuxConfigPath(deniedHome)
	assert(os.change_mode(deniedPath, os.perm(0o000)) == nil, "expected the mode changed")
	// root, as in the dev container, reads it all the same.
	if _, readErr := os.read_entire_file(deniedPath, context.temp_allocator); readErr != nil {
		text, deniedErr := configTestExpectRefused(deniedHome, .ReadFailed, "a denied file")
		ConfigError_deinit(&deniedErr)
		assert(strings.contains(strings.to_lower(text, context.temp_allocator), "permission"), text)
	}
	assert(os.change_mode(deniedPath, os.perm(0o600)) == nil, "expected the mode changed")
	loaded := configTestLoadFrom(deniedHome)
	defer Config_deinit(&loaded)
	assert(loaded.private_key == made.private_key, "expected the same account again")

	linkHome := configTestJoinPath({root, "link"})
	path := configTestExpectedCurrentLinuxConfigPath(linkHome)
	assert(os.make_directory_all(os.dir(path)) == nil, "expected a profile directory")
	target := configTestJoinPath({root, "not-mounted"})
	assert(os.symlink(target, path) == nil, "expected a link")
	_, linkErr := configTestExpectRefused(linkHome, .ReadFailed, "a link to nowhere")
	ConfigError_deinit(&linkErr)
	points, pointsErr := os.read_link(path, context.temp_allocator)
	assert(pointsErr == nil && points == target, "expected the link as it was")

	// The profile's directory cannot be made: its parent is a file.
	fileHome := configTestJoinPath({root, "file"})
	assert(os.write_entire_file(fileHome, "x") == nil, "expected a file")
	config, err := configTestTryLoadFrom(fileHome)
	defer Config_deinit(&config)
	defer ConfigError_deinit(&err)
	assert(
		err.kind == .NoDirectory && strings.contains(ConfigError_text(err), fileHome),
		fmt.tprintf("expected the directory named, got %q", ConfigError_text(err)),
	)
}

// #298: a config of an old version is not written to when it is moved to its new place, and one
// that cannot be read is no reason to start a new account there. Nor does an old config take the
// place of a broken new one.
@(test)
testLegacyConfigIsNeverOverwritten :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc298_legacy")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	legacyPath := configTestExpectedHistoricalLegacyLinuxConfigPath(root, configHome)
	assert(os.make_directory_all(os.dir(legacyPath)) == nil, "expected the old directory")
	unchanged :: proc(path, text: string) -> bool {
		data, err := os.read_entire_file_from_path(path, context.temp_allocator)
		return err == nil && string(data) == text
	}

	broken := `{"display_name": "Old", "servers": [}`
	assert(os.write_entire_file(legacyPath, broken) == nil, "expected the old config written")
	config, err := configTestTryLoadFrom(configHome)
	Config_deinit(&config)
	assert(
		err.kind == .Syntax && err.path == legacyPath && err.name == "servers",
		fmt.tprintf("expected the old file named, got %v", err),
	)
	ConfigError_deinit(&err)
	assert(!os.exists(path) && unchanged(legacyPath, broken), "expected nothing written")

	old := `{"display_name": "Old"}`
	assert(os.write_entire_file(legacyPath, old) == nil, "expected the old config written")
	assert(os.write_entire_file(path, broken) == nil, "expected the new config written")
	_, newErr := configTestExpectRefused(configHome, .Syntax, "a broken config and an old one")
	assert(newErr.path == path, "expected the new file named")
	ConfigError_deinit(&newErr)

	assert(os.remove(path) == nil, "expected the new config removed")
	moved := configTestLoadFrom(configHome)
	defer Config_deinit(&moved)
	assert(
		moved.display_name == "Old" && os.exists(path) && unchanged(legacyPath, old),
		"expected the old config copied, and kept",
	)
}

// #298: what a newer version wrote and a setting out of its range are no errors, and the keys are
// not made again for them.
@(test)
testConfigWithUnknownAndOutOfRangeSettingsLoads :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc298_loads")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	good, config := configTestCompleteProfile(configHome)
	defer Config_deinit(&config)
	extra := `{"later": {"private_key": [1, {"port": "x"}]}, "later": 1, "voice_input_gain": 900,` +
		` "video_screen_resolution": "9p", "video_camera_fps": -4, // by hand` + "\n"
	text, _ := strings.replace(good, "{", extra, 1, context.temp_allocator)
	// As Notepad saves UTF-8.
	text = strings.concatenate({"\xef\xbb\xbf", text}, context.temp_allocator)
	assert(os.write_entire_file(path, text) == nil, "expected the config written")
	loaded := configTestLoadFrom(configHome)
	defer Config_deinit(&loaded)
	assert(
		loaded.private_key == config.private_key &&
		loaded.encryption_key_signature == config.encryption_key_signature &&
		len(loaded.servers) == 2 &&
		Config_voiceSettings(loaded).inputGain <= VOICE_INPUT_GAIN_MAX &&
		Config_videoCameraSettings(loaded).fps == videoCameraFPSClamp(-4),
		"expected the account, with the settings corrected",
	)
	after, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(readErr == nil && string(after) == text, "expected no save without a change")
}

// A file with entries this version does not know, of all the shapes JSON5 has, at the top and in
// the first of its two servers, and one name written with an escape. Made from good
// (configTestCompleteProfile). secrets are the texts in them that must not go to the log.
@(private = "file")
configTestWithUnknown :: proc(good: string) -> (text: string, secrets: [2]string) {
	secrets = {
		strings.repeat("a7", 32, context.temp_allocator),
		strings.repeat("b9", 32, context.temp_allocator),
	}
	top := strings.concatenate(
		{
			`{"ratchet_root": "`,
			secrets[0],
			`", 'server': [{"host": "typo", "port": 1}, null,], `,
			"later: {\"private_key\": [1, {\"port\": \"}\"}], // by hand\n ",
			`"config_version": 9}, `,
			`"later": 1, "l\u0061test": +.5, "unknown": "u", "kem": null, "Servers": Infinity, "`,
			secrets[1],
			`": true, "friends": [{"id": 1}],`,
		},
		context.temp_allocator,
	)
	text, _ = strings.replace(good, "{", top, 1, context.temp_allocator)
	server := strings.concatenate(
		{`"servers": [ {"device_ratchet": ["`, secrets[1], `"], "unknown": 0x1F,`},
		context.temp_allocator,
	)
	at := strings.index(text, `"servers": [`)
	brace := at + strings.index_byte(text[at:], '{')
	text = strings.concatenate({text[:at], server, text[brace + 1:]}, context.temp_allocator)
	last := strings.last_index_byte(text, '}')
	text = strings.concatenate(
		{text[:last], `, "config_note": 'a "quoted" word'`, "\n} // the end"},
		context.temp_allocator,
	)
	escaped := strings.contains(text, `"display_name": "Alice"`)
	assert(escaped, "expected the display name in the config")
	text, _ = strings.replace(text, `"display_name"`, `"displa\u0079_name"`, 1,
		context.temp_allocator)
	return
}

// #307: what this version does not know stays in config.json through a load, a clone and a save, in
// the object it was in, and what it does know is there once.
@(test)
testConfigKeepsUnknownEntries :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc307_unknown")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	good, complete := configTestCompleteProfile(configHome)
	defer Config_deinit(&complete)
	text, secrets := configTestWithUnknown(good)
	top := strings.concatenate(
		{
			`"ratchet_root":"`,
			secrets[0],
			`",'server':[{"host": "typo", "port": 1}, null,],`,
			"later:{\"private_key\": [1, {\"port\": \"}\"}], // by hand\n ",
			`"config_version": 9},`,
			`"later":1,"l\u0061test":+.5,"unknown":"u","kem":null,"Servers":Infinity,"`,
			secrets[1],
			`":true,"config_note":'a "quoted" word'`,
		},
		context.temp_allocator,
	)
	inServer := fmt.tprintf(`"device_ratchet":["%s"],"unknown":0x1F`, secrets[1])

	assert(os.write_entire_file(path, text) == nil, "expected the config written")
	loaded := configTestLoadFrom(configHome)
	defer Config_deinit(&loaded)
	after, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(readErr == nil && string(after) == text, "expected no save for them")
	expect :: proc(config: Config, top: string, servers: []string, what: string) {
		assert(config.unknown == top, fmt.tprintf("%s: got %s", what, config.unknown))
		assert(len(config.servers) == len(servers), fmt.tprintf("%s: servers", what))
		for unknown, index in servers {
			got := config.servers[index].unknown
			assert(got == unknown, fmt.tprintf("%s: server %d has %s", what, index, got))
		}
	}
	expect(loaded, top, {inServer, ""}, "the file")
	assert(
		loaded.display_name == "Alice" && loaded.private_key == complete.private_key,
		"expected what is known to be read",
	)
	names := Config_unknownNames(loaded)
	assert(
		names == "ratchet_root, server, later, later, latest, unknown, kem, Servers, " +
		"(not a usual name), config_note, servers[0].device_ratchet, servers[0].unknown",
		names,
	)

	many := Config {
		unknown = strings.repeat(`"many":1,`, 25, context.temp_allocator),
	}
	append(&many.servers, Server{unknown = `"a":1,"b":2`})
	defer delete(many.servers)
	first20 := strings.repeat("many, ", 20, context.temp_allocator)
	assert(
		Config_unknownNames(many) == fmt.tprintf("%s and 7 more", first20[:len(first20) - 2]),
		Config_unknownNames(many),
	)
	clear(&many.servers)
	many.unknown = many.unknown[:20 * len(`"many":1,`)]
	assert(Config_unknownNames(many) == first20[:len(first20) - 2], Config_unknownNames(many))
	unusual := Config {
		unknown = `"a key":1,'k"':1,"0123456789abcdef0123456789abcdef012345678":1,"":1,k:1`,
	}
	assert(
		Config_unknownNames(unusual) == strings.concatenate(
			{strings.repeat("(not a usual name), ", 4, context.temp_allocator), "k"},
			context.temp_allocator,
		),
		Config_unknownNames(unusual),
	)

	// As the running client does it: on a copy, with changes to what is around them.
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	expect(clone, top, {inServer, ""}, "a clone")
	delete(clone.display_name)
	clone.display_name = strings.clone("Bob")
	inject_at(&clone.servers, 0, Server{id = 3, name = strings.clone("new"), port = 1})
	assert(writeConfigFile(path, clone), "expected the config saved")
	saved := configTestLoadFrom(configHome)
	defer Config_deinit(&saved)
	expect(saved, top, {"", inServer, ""}, "a saved clone")
	assert(
		saved.display_name == "Bob" &&
		saved.config_version == CONFIG_VERSION &&
		saved.encryption_kem_seed == complete.encryption_kem_seed &&
		saved.servers[1].pinned_server_public_key == complete.servers[0].pinned_server_public_key &&
		len(saved.servers[1].user_voice) == 2,
		"expected the rest of the config saved with them",
	)
	data, _ := os.read_entire_file_from_path(path, context.temp_allocator)
	assert(!strings.contains(string(data), "friends"), "expected a retired entry left out")

	// A server takes its own with it.
	Server_deinit(&saved.servers[1])
	ordered_remove(&saved.servers, 1)
	assert(writeConfigFile(path, saved), "expected the config saved")
	without := configTestLoadFrom(configHome)
	defer Config_deinit(&without)
	expect(without, top, {"", ""}, "after a server was removed")

	// Without any, the file is what it was before there were any, and the version.
	common.wipeAndDeleteString(&without.unknown)
	plain, plainErr := configEncode(without)
	defer common.wipeAndDeleteBytes(&plain)
	encoded, encodeErr := json.marshal(without, allocator = context.temp_allocator)
	assert(
		plainErr == nil && encodeErr == nil && string(plain) == string(encoded),
		"expected nothing added to a config without them",
	)
}

// They may be secrets: no copy of them, in the file's bytes, a config or what is written, goes back
// to the heap as it was.
@(test)
testUnknownEntriesAreWiped :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc307_wiped")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	good, complete := configTestCompleteProfile(configHome)
	defer Config_deinit(&complete)
	text, secrets := configTestWithUnknown(good)
	assert(os.write_entire_file(path, text) == nil, "expected the config written")
	recorder := KeyBackupSecretRecorder {
		backing = context.allocator,
		secrets = make([dynamic]string),
		leaked  = make([dynamic]string),
	}
	defer KeyBackupSecretRecorder_deinit(&recorder)
	KeyBackupSecretRecorder_addConfig(&recorder, complete)
	for secret in secrets {
		append(&recorder.secrets, strings.clone(secret))
	}
	{
		context.allocator = KeyBackupSecretRecorder_allocator(&recorder)
		config := configTestLoadFrom(configHome)
		clone := Config_clone(config)
		assert(writeConfigFile(path, clone), "expected the config saved")
		Config_deinit(&clone)
		Config_deinit(&config)
	}
	assert(recorder.frees > 20, "expected the recorder to see the frees")
	assert(len(recorder.leaked) == 0, fmt.tprintf("%d blocks", len(recorder.leaked)))
}

// #307: a profile that a newer HayChat has saved is not for this one, whatever is in the file, and
// saying that comes before any error in it, which may only be something this version cannot read.
@(test)
testConfigOfANewerVersionIsRefused :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc307_newer")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	good, complete := configTestCompleteProfile(configHome)
	defer Config_deinit(&complete)
	assert(complete.config_version == CONFIG_VERSION, "expected the version in the file")
	newer := fmt.tprint(CONFIG_VERSION + 1)
	text := configTestWithValue(good, "config_version", newer)
	keyless := configTestWithValue(text, "private_key", `{"wrapped": "00"}`)
	for entry in ([][2]string {
			{"the next version", text},
			{"one far ahead", configTestWithValue(good, "config_version", "1e30")},
			{"a number as text",
				configTestWithValue(good, "config_version", fmt.tprintf("\"%s\"", newer))},
			{"a number in hex", configTestWithValue(good, "config_version", fmt.tprintf("0x%x", CONFIG_VERSION + 1))},
			{"with an entry of another type", keyless},
			{"with half of a key pair", configTestWithValue(text, "public_key", "")},
			{"with an entry twice", fmt.tprintf("%s, \"device_id\": \"\"}",
				text[:strings.last_index_byte(text, '}')])},
			{"cut off", text[:len(text) / 2]},
		}) {
		assert(os.write_entire_file(path, entry[1]) == nil, "expected the config written")
		message, err := configTestExpectRefused(configHome, .Newer, entry[0])
		defer ConfigError_deinit(&err)
		assert(
			strings.contains(message, "this profile was used by a newer HayChat") &&
			strings.contains(ConfigError_advice(err), "Start the newer HayChat") &&
			ConfigError_failure(err) == "ConfigNewer",
			fmt.tprintf("%s: got %q", entry[0], message),
		)
	}
	// What is no version is damage like in any other entry.
	for value in ([]string{"-1", `"-1"`, "-1e30", "true"}) {
		assert(
			os.write_entire_file(path, configTestWithValue(good, "config_version", value)) == nil,
			"expected the config written",
		)
		message, err := configTestExpectRefused(configHome, .Value, value)
		defer ConfigError_deinit(&err)
		assert(
			err.name == "config_version" &&
			err.place.line == configTestLineOf(good, "config_version") &&
			ConfigError_failure(err) == "ConfigUnreadable",
			fmt.tprintf("%s: got %q", value, message),
		)
	}
}

// This version's own file is only read. One of an older version, or from before there was a number,
// gets this version's at once, so that no older client starts on what this one goes on with; but
// not when it is refused. A number elsewhere is another entry.
@(test)
testConfigOfAnOlderVersionIsSavedAtStart :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc307_older")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	good, complete := configTestCompleteProfile(configHome)
	defer Config_deinit(&complete)
	complete.unknown = strings.clone(`"later":[1, 2]`)
	expected, encodeErr := configEncode(complete)
	defer common.wipeAndDeleteBytes(&expected)
	assert(encodeErr == nil, "expected the config to encode")
	text := configTestWithValue(good, "device_id",
		fmt.tprintf("\"%s\", \"later\": [1, 2]", complete.device_id))

	defer fileWriteTestHook = nil
	@(thread_local)
	flushed: int
	Case :: struct {
		what:  string,
		text:  string,
		saves: bool,
	}
	for entry in ([]Case {
			{"this version", text, false},
			{"one in a server's block", configTestWithValue(good, "host",
				`"127.0.0.1", "config_version": 99`), false},
			{"no version", configTestWithValue(text, "config_version", ""), true},
			{"version 0", configTestWithValue(text, "config_version", "0"), true},
		}) {
		assert(os.write_entire_file(path, entry.text) == nil, "expected the config written")
		flushed = 0
		fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
			flushed += int(step == .Flush && strings.has_suffix(path, "config.json"))
			return false
		}
		loaded := configTestLoadFrom(configHome)
		defer Config_deinit(&loaded)
		fileWriteTestHook = nil
		after, readErr := os.read_entire_file_from_path(path, context.temp_allocator)
		assert(
			readErr == nil &&
			string(after) == (entry.saves ? string(expected) : entry.text) &&
			flushed == int(entry.saves),
			fmt.tprintf("%s: got %s after %d saves", entry.what, after, flushed),
		)
		assert(
			loaded.private_key == complete.private_key && len(loaded.servers) == 2,
			fmt.tprintf("%s: expected the profile loaded", entry.what),
		)
	}

	older := configTestWithValue(good, "config_version", "")
	assert(
		os.write_entire_file(path, configTestWithValue(older, "public_key", "")) == nil,
		"expected the config written",
	)
	_, err := configTestExpectRefused(configHome, .KeyMissing, "an older one that is damaged")
	ConfigError_deinit(&err)
	// A profile that cannot be written is still good to use.
	assert(os.write_entire_file(path, older) == nil, "expected the config written")
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		return step == .Write
	}
	unsaved := configTestLoadFrom(configHome)
	defer Config_deinit(&unsaved)
	assert(unsaved.private_key == complete.private_key, "expected the older profile loaded")
}

// #298: new keys that cannot be saved would be lost with whatever a server or a contact ties to
// them, so the client does not start on them. What it can make or find again is no reason to stop.
@(test)
testNewKeysThatCannotBeSaved :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc298_unsaved")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestExpectedCurrentLinuxConfigPath(configHome)
	defer fileWriteTestHook = nil
	diskFull :: proc(step: FileWriteStep, path: string) -> bool {
		return step == .Write
	}

	fileWriteTestHook = diskFull
	config, err := configTestTryLoadFrom(configHome)
	defer Config_deinit(&config)
	defer ConfigError_deinit(&err)
	assert(
		err.kind == .NotSaved &&
		len(config.private_key) == 0 &&
		strings.contains(ConfigError_text(err), path) &&
		ConfigError_failure(err) == "ConfigNotSaved" &&
		len(keyBackupTestNames(os.dir(path))) == 0,
		fmt.tprintf("expected a new profile refused, got %q", ConfigError_text(err)),
	)

	fileWriteTestHook = nil
	good, complete := configTestCompleteProfile(configHome)
	defer Config_deinit(&complete)
	fileWriteTestHook = diskFull
	Case :: struct {
		what:   string,
		text:   string,
		starts: bool,
	}
	for entry in ([]Case {
			{"a whole profile", good, true},
			{"one without a device ID", configTestWithValue(good, "device_id", ""), true},
			{"one with an identity key only",
				configTestWithValue(
					configTestWithValue(
						configTestWithValue(
							configTestWithValue(good, "encryption_private_key", ""),
							"encryption_public_key",
							"",
						),
						"encryption_kem_seed",
						`""`,
					),
					"encryption_key_signature",
					"",
				),
				false},
		}) {
		assert(os.write_entire_file(path, entry.text) == nil, "expected the config written")
		if !entry.starts {
			_, notSaved := configTestExpectRefused(configHome, .NotSaved, entry.what)
			ConfigError_deinit(&notSaved)
			continue
		}
		loaded := configTestLoadFrom(configHome)
		defer Config_deinit(&loaded)
		assert(
			loaded.private_key == complete.private_key &&
			loaded.encryption_kem_seed == complete.encryption_kem_seed,
			fmt.tprintf("expected %s to start with its keys", entry.what),
		)
	}
}

// config.json is written at a sign-in only when the server's key is new, not at each reconnect.
@(test)
testSignInSavesOnlyANewPin :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc298_pins")
	defer configTestRemovePathIfExists(root)
	XDG_CONFIG_HOME = root
	@(thread_local)
	saves: int
	saves = 0
	defer fileWriteTestHook = nil
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		saves += int(step == .Rename && strings.has_suffix(path, "config.json"))
		return false
	}

	config := Config {
		display_name = strings.clone("Alice"),
	}
	append(&config.servers, Server{id = 1, name = strings.clone("home"), port = 12345})
	defer Config_deinit(&config)
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	state.persistConfig = true
	signIn :: proc(state: ^State, kind: ClientTransportRuntimeEventKind, key: string) {
		event := ClientTransportRuntimeEvent {
			kind              = kind,
			serverID          = 1,
			userID            = 2,
			serverPublicKey   = strings.clone(key),
			serverFingerprint = strings.clone("ccdd"),
		}
		State_applyRuntimeEvent(state, &event)
		ClientTransportRuntimeEvent_deinit(&event)
	}
	kinds := []ClientTransportRuntimeEventKind{.RegistrationRequired, .Connected, .ConnectFailed}
	for kind in kinds {
		Server_setPins(&state.config.servers[0], "", "")
		before := saves
		signIn(&state, kind, "aabb")
		assert(saves == before + 1, fmt.tprintf("%v: expected a new pin saved once", kind))
		signIn(&state, kind, "aabb")
		assert(saves == before + 1, fmt.tprintf("%v: expected no save for the same pin", kind))
		signIn(&state, kind, "0011")
		assert(
			saves == before + 1 && state.config.servers[0].pinned_server_public_key == "aabb",
			fmt.tprintf("%v: expected a pin not replaced", kind),
		)
	}
}

// The choices about pictures (#142) reach config.json: one save for each the user makes, and one
// for all the messages of a history page.
@(test)
testPictureChoicesAreSaved :: proc(t: ^testing.T) {
	when ODIN_OS != .Linux {
		return
	}
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc142_pictures")
	defer configTestRemovePathIfExists(root)
	XDG_CONFIG_HOME = root
	@(thread_local)
	saves: int
	saves = 0
	defer fileWriteTestHook = nil
	fileWriteTestHook = proc(step: FileWriteStep, path: string) -> bool {
		saves += int(step == .Rename && strings.has_suffix(path, "config.json"))
		return false
	}
	server := Server {
		id                       = 1,
		name                     = strings.clone("home"),
		port                     = 12345,
		pinned_server_public_key = strings.repeat("5e", 32),
	}
	config := Config {
		display_name = strings.clone("Alice"),
	}
	append(&config.servers, server)
	defer Config_deinit(&config)
	state := State_initFromConfig(config)
	defer State_deinit(&state)
	state.persistConfig = true
	// saves is handed over: the compiler cannot build a named procedure that reads a variable of a
	// test that ends early, as this one does for Windows (docs/windows-vm.md builds it there).
	expectSaved :: proc(saves, count: int, text: string, loc := #caller_location) {
		path := getConfigPath()
		defer delete(path)
		data, _ := os.read_entire_file(path, context.temp_allocator)
		compact, _ := strings.remove_all(string(data), " ", context.temp_allocator)
		compact, _ = strings.remove_all(compact, "\n", context.temp_allocator)
		compact, _ = strings.remove_all(compact, "\t", context.temp_allocator)
		assert(
			saves == count && strings.contains(compact, text),
			fmt.tprintf("expected save %d with %s, got save %d", count, text, saves),
			loc,
		)
	}

	State_setPicturesLoadHere(&state, 1, .Room, 3, true)
	expectSaved(saves, 1, `"picture_rooms":[3]`)
	State_setPicturesLoadHere(&state, 1, .Room, 3, true)
	State_setPictureAutoLoad(&state, false)
	expectSaved(saves, 2, `"picture_auto_load":false`)
	// Also what the desktop says anyway.
	State_setPicturesPlay(&state, true)
	expectSaved(saves, 3, `"picture_play_animations":true`)
	State_setPicturesPlay(&state, true)
	expectSaved(saves, 3, "")
	state.pictures.motionReduced = true
	State_setPicturesPlay(&state, false)
	expectSaved(saves, 4, `"picture_play_animations":false`)
	for id in 52 ..= 53 {
		// One key for both, so that the file is easy to compare.
		store := &State_e2eeServer(&state, 1).store
		KeyStore_setPin(store, KeyPin_init(id, {0 = 7}))
	}
	for id in 1 ..= 3 {
		message := common.StoredDirectMessage {
			id          = id,
			senderId    = 50,
			recipientId = 50 + max(id, 2), // 52, 52, 53
		}
		State_pictureNoteOwnMessage(&state, 1, 50, message, .Encrypted)
	}
	expectSaved(saves, 4, "")
	State_pollPictures(&state, {})
	State_pollPictures(&state, {})
	expectSaved(saves, 5, `"picture_people":[{"user_id":52,"load":true,"identity_sha256":"f5411ec7`)
	expectSaved(saves, 5, `{"user_id":53,"load":true,"identity_sha256":"f5411ec7e51e4615`)
}

// Keys in a config built elsewhere (a key import) are not replaced either.
@(test)
testEnsureKeysNeverReplacesKeys :: proc(t: ^testing.T) {
	_ = t
	privateKey, publicKey, _ := common.generateIdentityKeyPair()
	config := Config {
		private_key = common.identityPrivateKeyToHex(privateKey),
		public_key  = common.identityPublicKeyToHex(publicKey),
	}
	defer Config_deinit(&config)
	assert(!ensureIdentityKeys(&config), "expected the identity key kept")
	assert(ensureEncryptionKey(&config), "expected an encryption key made")

	Case :: struct {
		what: string,
		edit: proc(config: ^Config),
	}
	for entry in ([]Case {
			{"half an identity key", proc(config: ^Config) {
					common.wipeAndDeleteString(&config.public_key)
				}},
			{"a bad identity key", proc(config: ^Config) {
					common.wipeAndDeleteString(&config.private_key)
					config.private_key = strings.clone("zz")
				}},
			{"half an encryption key", proc(config: ^Config) {
					common.wipeAndDeleteString(&config.encryption_private_key)
				}},
			{"a bad encryption key", proc(config: ^Config) {
					common.wipeAndDeleteString(&config.encryption_public_key)
					config.encryption_public_key = strings.repeat("09", 32)
				}},
			{"a bad ML-KEM seed", proc(config: ^Config) {
					common.wipeAndDeleteString(&config.encryption_kem_seed)
					config.encryption_kem_seed = strings.clone("ab")
				}},
		}) {
		edited := Config_clone(config)
		defer Config_deinit(&edited)
		entry.edit(&edited)
		before := Config_clone(edited)
		defer Config_deinit(&before)
		ensureIdentityKeys(&edited)
		ensureEncryptionKey(&edited)
		assert(
			edited.private_key == before.private_key &&
			edited.public_key == before.public_key &&
			edited.encryption_private_key == before.encryption_private_key &&
			edited.encryption_public_key == before.encryption_public_key &&
			edited.encryption_kem_seed == before.encryption_kem_seed,
			fmt.tprintf("expected %s left as it is", entry.what),
		)
	}
}

// A config without an identity key gets no encryption key, and Config_clone keeps the keys.
@(test)
testEncryptionKeyNeedsAnIdentityKeyAndIsCloned :: proc(t: ^testing.T) {
	_ = t
	empty: Config
	assert(!ensureEncryptionKey(&empty), "expected no encryption key without an identity key")
	_, _, emptyOK := Config_encryptionKey(empty)
	assert(!emptyOK, "expected no valid encryption key without an identity key")

	privateKey, publicKey, _ := common.generateIdentityKeyPair()
	config := Config {
		private_key = common.identityPrivateKeyToHex(privateKey),
		public_key  = common.identityPublicKeyToHex(publicKey),
	}
	defer Config_deinit(&config)
	assert(ensureEncryptionKey(&config), "expected a key to be made")
	assert(!ensureEncryptionKey(&config), "expected a valid key to be kept")
	clone := Config_clone(config)
	defer Config_deinit(&clone)
	assert(
		clone.encryption_private_key == config.encryption_private_key &&
		clone.encryption_public_key == config.encryption_public_key &&
		clone.encryption_key_signature == config.encryption_key_signature &&
		clone.encryption_key_created_at == config.encryption_key_created_at &&
		clone.encryption_kem_seed == config.encryption_kem_seed,
		"expected the clone to keep the encryption key",
	)
	_, _, cloneOK := Config_encryptionKey(clone)
	assert(cloneOK, "expected the cloned key to be valid")
	// The clone owns its own expanded ML-KEM key.
	original, originalOK := Config_kemDecapsulationKey(config)
	cloned, clonedOK := Config_kemDecapsulationKey(clone)
	assert(
		originalOK && clonedOK && original != cloned,
		"expected the clone to hold its own copy of the ML-KEM key",
	)
}

// Protocol 25 (#43 G2): Use an invite code is stored per server as use_invite_code (false or
// left out while off, as the JSON writer decides) and survives a round trip and a clone. The
// code itself is never in the config.
@(test)
testUseInviteCodeConfigKeyRoundTrips :: proc(t: ^testing.T) {
	config := Config {
		display_name = strings.clone("alice"),
	}
	defer Config_deinit(&config)
	append(
		&config.servers,
		Server{id = 1, name = strings.clone("Plain"), host = strings.clone("a"), port = 1},
	)
	plainJSON, plainErr := json.marshal(config)
	defer delete(plainJSON)
	assert(plainErr == nil, "expected the config to marshal")
	assert(
		!strings.contains(string(plainJSON), `"use_invite_code":true`),
		fmt.tprintf("expected use_invite_code off, got %s", plainJSON),
	)

	config.servers[0].use_invite_code = true
	data, marshalErr := json.marshal(config)
	defer delete(data)
	assert(marshalErr == nil, "expected the config to marshal")
	assert(
		strings.contains(string(data), `"use_invite_code":true`),
		fmt.tprintf("expected use_invite_code in %s", data),
	)
	loaded: Config
	defer Config_deinit(&loaded)
	assert(json.unmarshal(data, &loaded) == nil, fmt.tprintf("expected %s to load", data))
	Config_validateServers(&loaded)
	clone := Config_clone(loaded)
	defer Config_deinit(&clone)
	assert(
		loaded.servers[0].use_invite_code && clone.servers[0].use_invite_code,
		"expected use_invite_code back from the file and the clone",
	)
	_ = t
}

// Camera video keys (#209): defaults when missing, validation (an unknown resolution is the
// default, a rate other than 15 or 30 the nearest), and a round trip that stores defaults as
// unset and survives the clone.
@(test)
testVideoCameraConfigKeysDefaultValidateAndRoundTrip :: proc(t: ^testing.T) {
	empty: Config
	defaults := Config_videoCameraSettings(empty)
	assert(
		defaults.device == "" && defaults.resolution == .P720 && defaults.fps == 30,
		fmt.tprintf("expected the default camera at 720p and 30 fps, got %v", defaults),
	)

	data := `{"video_camera_device":"USB Camera","video_camera_resolution":"480p",` +
		`"video_camera_fps":15}`
	loaded: Config
	defer Config_deinit(&loaded)
	err := json.unmarshal(transmute([]u8)data, &loaded)
	assert(err == nil, fmt.tprintf("expected the camera keys to load, got %v", err))
	settings := Config_videoCameraSettings(loaded)
	assert(
		settings.device == "USB Camera" && settings.resolution == .P480 && settings.fps == 15,
		fmt.tprintf("expected USB Camera at 480p and 15 fps, got %v", settings),
	)

	bad := Config {
		video_camera_resolution = "1080p",
		video_camera_fps        = 60,
	}
	badSettings := Config_videoCameraSettings(bad)
	assert(
		badSettings.resolution == .P720 && badSettings.fps == 30,
		fmt.tprintf("expected 1080p and 60 fps to read as 720p and 30, got %v", badSettings),
	)
	lowRates := [?][2]int{{0, 15}, {1, 15}, {20, 15}, {22, 15}, {23, 30}, {29, 30}, {-5, 15}}
	for pair in lowRates {
		rateConfig := Config {
			video_camera_fps = pair[0],
		}
		got := Config_videoCameraSettings(rateConfig).fps
		assert(got == pair[1], fmt.tprintf("expected %d fps to read as %d, got %d", pair[0],
			pair[1], got))
	}
	for value in ([?]string{"360P", " 720p", "720", "4k"}) {
		resolution, known := videoCameraResolutionFromConfigValue(value)
		assert(!known && resolution == .P720, fmt.tprintf("expected %q refused", value))
	}

	config: Config
	defer Config_deinit(&config)
	Config_setVideoCameraSettings(&config, VIDEO_CAMERA_DEFAULT_SETTINGS)
	defaultJSON, defaultErr := json.marshal(config)
	defer delete(defaultJSON)
	assert(defaultErr == nil, "expected the default config to marshal")
	assert(
		!strings.contains(string(defaultJSON), "video_camera"),
		fmt.tprintf("expected no camera keys for the defaults, got %s", defaultJSON),
	)

	Config_setVideoCameraSettings(&config, {device = "Integrated Camera", resolution = .P360,
		fps = 15})
	// Setting the settings it holds again must not free the name it borrows.
	Config_setVideoCameraSettings(&config, Config_videoCameraSettings(config))
	saved, savedErr := json.marshal(config)
	defer delete(saved)
	assert(savedErr == nil, "expected the camera config to marshal")
	for key in ([?]string {
			`"video_camera_device":"Integrated Camera"`,
			`"video_camera_resolution":"360p"`,
			`"video_camera_fps":15`,
		}) {
		assert(strings.contains(string(saved), key), fmt.tprintf("expected %s in %s", key, saved))
	}
	reloaded: Config
	defer Config_deinit(&reloaded)
	assert(json.unmarshal(saved, &reloaded) == nil, fmt.tprintf("expected %s to load", saved))
	clone := Config_clone(reloaded)
	defer Config_deinit(&clone)
	for copyConfig in ([?]Config{reloaded, clone}) {
		back := Config_videoCameraSettings(copyConfig)
		assert(
			back.device == "Integrated Camera" && back.resolution == .P360 && back.fps == 15,
			fmt.tprintf("expected the saved camera settings back, got %v", back),
		)
	}

	spec := videoCameraSettingsSourceSpec(Config_videoCameraSettings(clone))
	assert(
		spec.kind == .Camera && spec.device == "Integrated Camera" && spec.width == 640 &&
		spec.height == 360 && spec.fps == 15,
		fmt.tprintf("expected a 640x360@15 camera spec, got %v", spec),
	)
	_ = t
}

// video_receive_cameras (#207): on when unset, only off is stored, and it survives a load and a
// clone.
@(test)
testVideoReceiveCamerasConfigKeyDefaultsOnAndRoundTrips :: proc(t: ^testing.T) {
	empty: Config
	assert(Config_videoReceiveCameras(empty), "expected cameras received by default")

	config: Config
	defer Config_deinit(&config)
	Config_setVideoReceiveCameras(&config, true)
	defaultJSON, defaultErr := json.marshal(config)
	defer delete(defaultJSON)
	assert(defaultErr == nil, "expected the default config to marshal")
	assert(
		!strings.contains(string(defaultJSON), "video_receive_cameras"),
		fmt.tprintf("expected the default left unset, got %s", defaultJSON),
	)

	Config_setVideoReceiveCameras(&config, false)
	saved, savedErr := json.marshal(config)
	defer delete(saved)
	assert(savedErr == nil, "expected the config to marshal")
	assert(
		strings.contains(string(saved), `"video_receive_cameras":false`),
		fmt.tprintf("expected video_receive_cameras false in %s", saved),
	)
	reloaded: Config
	defer Config_deinit(&reloaded)
	assert(json.unmarshal(saved, &reloaded) == nil, fmt.tprintf("expected %s to load", saved))
	clone := Config_clone(reloaded)
	defer Config_deinit(&clone)
	assert(
		!Config_videoReceiveCameras(reloaded) && !Config_videoReceiveCameras(clone),
		"expected off to survive the load and the clone",
	)
	on: Config
	defer Config_deinit(&on)
	assert(json.unmarshal(transmute([]u8)string(`{"video_receive_cameras":true}`), &on) == nil, "on")
	assert(Config_videoReceiveCameras(on), "expected an explicit true read as on")
}
