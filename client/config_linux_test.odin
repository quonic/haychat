#+build linux
package client

import "core:encoding/json"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"

// Where config.json is on Linux, and the place that the first version had it in.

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
	expectedCurrentPath := configTestPath(customXdgDir)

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
	currentPath := configTestPath(customXdgDir)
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
	currentPath := configTestPath(defaultConfigHome)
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

// #298: a config of an old version is not written to when it is moved to its new place, and one
// that cannot be read is no reason to start a new account there. Nor does an old config take the
// place of a broken new one.
@(test)
testLegacyConfigIsNeverOverwritten :: proc(t: ^testing.T) {
	testHoldLock(t, &configTestMutex, proc() {XDG_CONFIG_HOME = ""})
	snapshot := configTestCaptureEnv()
	defer configTestRestoreEnv(snapshot)
	root := configTestCreateTempDir("hc298_legacy")
	defer configTestRemovePathIfExists(root)
	configTestSetEnv("HOME", root)
	configHome := configTestJoinPath({root, "xdg"})
	path := configTestPath(configHome)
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
