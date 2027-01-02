package client

import "../common"
import "core:crypto"
import "core:crypto/mlkem"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:time"

XDG_CONFIG_HOME: string = "" // Global variable to store the XDG config home directory path, initialized to an empty string
APP_DATA: string = "" // Global variable to store the APPDATA directory path on Windows, initialized to an empty string
haychatFolder: string = "haychat" // Global variable to store the name of the haychat configuration folder, initialized to "haychat"

// A new key must also go into SettingsFile (settings_file.odin), or into its
// SETTINGS_FILE_LEFT_OUT with the reason; a test fails until it is in one of them.
Config :: struct {
	// CONFIG_VERSION of the client that wrote the file; 0 from before there was one. Every save
	// writes this client's own (configEncode), and loadConfig saves a file with a lower one.
	// First, so that it is there in a file that was cut off.
	config_version:         int `json:"config_version,omitempty"`,
	// The account key. Empty in an account with a passphrase (account_key_locked).
	private_key:            string,
	public_key:             string,
	display_name:           string,
	servers:                [dynamic]Server,
	// Voice settings (voice_settings.odin). Read them through Config_voiceSettings, which
	// validates them and fills in the defaults: an empty string or a missing number means the
	// default, so a config written before voice existed, or a Config literal, behaves the
	// same as a new one. The numbers are Maybe so that 0, a valid gain and threshold, is not
	// mistaken for "not set". omitempty keeps unset keys out of config.json.
	voice_input_device:     string `json:"voice_input_device,omitempty"`,
	voice_listen_only:      Maybe(bool) `json:"voice_listen_only,omitempty"`,
	voice_output_device:    string `json:"voice_output_device,omitempty"`,
	voice_mode:             string `json:"voice_mode,omitempty"`,
	voice_ptt_key:          string `json:"voice_ptt_key,omitempty"`,
	// Whether push-to-talk also works while another window has focus (client/hotkey).
	voice_ptt_global:       Maybe(bool) `json:"voice_ptt_global,omitempty"`,
	voice_vad_threshold_db: Maybe(f32) `json:"voice_vad_threshold_db,omitempty"`,
	voice_input_gain:       Maybe(f32) `json:"voice_input_gain,omitempty"`,
	voice_output_volume:    Maybe(f32) `json:"voice_output_volume,omitempty"`,
	voice_bitrate:          Maybe(int) `json:"voice_bitrate,omitempty"`,
	// Noise suppression on the microphone (#170, #171): RNNoise (client/rnnoise), or WebRTC's
	// suppressor (client/webrtcapm) while echo cancellation runs or without RNNoise; on when
	// unset. It only works when one of them loads; the voice settings say why when neither does.
	voice_noise_suppression: Maybe(bool) `json:"voice_noise_suppression,omitempty"`,
	// Echo cancellation of what HayChat plays (#171, AEC3 in client/webrtcapm); on when unset.
	// It only works when WebRTC audio processing loads; the voice settings say why otherwise.
	voice_echo_cancellation: Maybe(bool) `json:"voice_echo_cancellation,omitempty"`,
	// Screen sharing (#210, video_screen_settings.odin, read through
	// Config_videoScreenSettings): the largest picture sent ("720p", "1080p" or "native";
	// "1080p" when unset or unknown) and the frame rate (5, 15 or 30; 15 when unset or not one
	// of those). The server's caps always win.
	video_screen_resolution: string `json:"video_screen_resolution,omitempty"`,
	video_screen_fps:        Maybe(int) `json:"video_screen_fps,omitempty"`,
	// Whether the window registers this executable as the haychat:// link handler when it
	// starts and the handler points elsewhere (#169, mime-handler.odin); on when unset.
	register_url_handler:    Maybe(bool) `json:"register_url_handler,omitempty"`,
	// Whether photos are uploaded without their location and camera details (#287,
	// client/picture; on when unset). Read it through Config_removePhotoDetails.
	remove_photo_details:    Maybe(bool) `json:"remove_photo_details,omitempty"`,
	// Whether pictures in view load by themselves (#142, picture_settings.odin; on when unset).
	picture_auto_load:       Maybe(bool) `json:"picture_auto_load,omitempty"`,
	// Whether GIFs play by themselves (the desktop's setting for reduced motion when unset). Read
	// it through Config_picturesPlay.
	picture_play_animations: Maybe(bool) `json:"picture_play_animations,omitempty"`,
	// Camera video (#209, video_camera.odin). Read them through Config_videoCameraSettings,
	// which validates them and fills in the defaults; Config_setVideoCameraSettings leaves a
	// default unset. video_camera_device is an SDL camera name, empty for the default camera;
	// video_camera_resolution is "360p", "480p" or "720p" (default); video_camera_fps is 15 or
	// 30 (default). The server's caps always win.
	video_camera_device:     string `json:"video_camera_device,omitempty"`,
	video_camera_resolution: string `json:"video_camera_resolution,omitempty"`,
	video_camera_fps:        Maybe(int) `json:"video_camera_fps,omitempty"`,
	// Whether cameras in the joined voice room play at once (#207, V5; on when unset). Off
	// subscribes to no camera until the user asks for one (Config_videoReceiveCameras).
	video_receive_cameras:   Maybe(bool) `json:"video_receive_cameras,omitempty"`,
	// Whether a small picture of the call shows over the other rooms and screens (#225,
	// video_pip.odin); on by default.
	video_picture_in_picture: Maybe(bool) `json:"video_picture_in_picture,omitempty"`,
	// Whether a shared screen comes with this computer's sound (#226, sound_ui.odin): the last
	// choice. Unset until there was one, and then a shared screen has no sound either. Read it
	// through Config_shareSound.
	share_sound:            Maybe(bool) `json:"share_sound,omitempty"`,
	// The directory next to keys/ that still holds the key stores a key import restored (#84,
	// key_backup_profile.odin), from the moment the import's config.json is written until the
	// directory has become keys/. Only an import sets it. While it is set, the stores in keys/
	// belong to the account the import replaced.
	restored_key_stores:    string `json:"restored_key_stores,omitempty"`,
	// This profile's end-to-end encryption key (e2ee-design.md 2.2, 9.3): an X25519 key pair in
	// hex, a signature over the bundle by this device's key (Config_encryptionKey), and the
	// bundle's creation time (Unix seconds). Like private_key, encryption_private_key is a secret
	// and config.json stays 0600. loadConfig (ensureEncryptionKey) generates a key when there is
	// none, and signs one without a signature; one that is there but not valid is an error
	// (config_error.odin). One key for every server.
	encryption_private_key:    string `json:"encryption_private_key,omitempty"`,
	encryption_public_key:     string `json:"encryption_public_key,omitempty"`,
	encryption_key_signature:  string `json:"encryption_key_signature,omitempty"`,
	encryption_key_created_at: u64 `json:"encryption_key_created_at,omitempty"`,
	// Protocol 39 (#246, post-quantum design 4.1, PQ7): the profile's ML-KEM-768 key as its
	// 64-byte FIPS 203 seed d || z in hex, a secret like encryption_private_key. The bundle
	// (encryption_key_signature) is version 2 and signs the seed's public key too. A profile
	// without a seed gets one at start (ensureEncryptionKey), keeps its X25519 key and signs a
	// new bundle with a newer encryption_key_created_at.
	encryption_kem_seed:       string `json:"encryption_kem_seed,omitempty"`,
	// The seed expanded once (ensureEncryptionKey, Config_ensureKEMKey), in memory only and
	// owned by this config: Config_clone copies it, Config_deinit wipes and frees it. Never
	// written to config.json.
	kem:                       ^ConfigKEMKey `json:"-"`,
	// What this profile has of the account's devices (#86, config_devices.odin). The key that this
	// computer signs with, in hex, when that is not private_key: a secret like it. The account's
	// newest device lists in hex, and the devices on them that the user knows of. The encryption
	// keys that this computer had before, oldest first, for opening only: secrets too.
	device_private_key:        string `json:"device_private_key,omitempty"`,
	device_lists:              [dynamic]string `json:"device_lists,omitempty"`,
	own_devices:               [dynamic]ConfigOwnDevice `json:"own_devices,omitempty"`,
	// Which of them goes on in the account key's place (accountKeySuccessorText).
	account_key_successor:     string `json:"account_key_successor,omitempty"`,
	// What the user calls the devices on the account's other computers (own_messages_receive.odin).
	told_device_names:         [dynamic]ConfigToldName `json:"told_device_names,omitempty"`,
	// The user's word about those that were lost or stolen, each in hex (lost_devices.odin).
	lost_devices:              [dynamic]string `json:"lost_devices,omitempty"`,
	older_encryption_keys:     [dynamic]ConfigOlderKey `json:"older_encryption_keys,omitempty"`,
	// The key backups that this computer wrote, oldest first: files that bring back the account.
	key_backups:               [dynamic]ConfigKeyBackup `json:"key_backups,omitempty"`,
	// The account has a passphrase (#86 MD6, config_account.odin): private_key is empty, and
	// account.dat has the account key, locked. What the account's other computers have of it.
	account_key_locked:        bool `json:"account_key_locked,omitempty"`,
	locked_key_devices:        [dynamic]ConfigLockedKeyDevice `json:"locked_key_devices,omitempty"`,
	// The time in the locked key that came from another computer with another passphrase, until the
	// user has heard of it (State_passphraseWasChanged).
	passphrase_changed_at:     u64 `json:"passphrase_changed_at,omitempty"`,
	// A locked key that another computer of the account sent, in hex, until the user has said
	// whether it was them who set its passphrase, and after they have said no (#463,
	// offered_key.odin). Then the time up to which no copy is asked about any more, else 0.
	offered_locked_key:        string `json:"offered_locked_key,omitempty"`,
	offered_key_refused_at:    u64 `json:"offered_key_refused_at,omitempty"`,
	// Not before then (Unix seconds) HayChat says again: that the account, or one of its computers,
	// has no passphrase; that there are key backups with an older one; and asks whether the user
	// still knows it.
	passphrase_ask_after:      i64 `json:"passphrase_ask_after,omitempty"`,
	passphrase_files_after:    i64 `json:"passphrase_files_after,omitempty"`,
	// Nor does it ask the account's other computers before then whether they have a locked key,
	// when it has none and the lists look as if there was one (State_lacksLockedKey).
	passphrase_seek_after:     i64 `json:"passphrase_seek_after,omitempty"`,
	passphrase_try_after:      i64 `json:"passphrase_try_after,omitempty"`,
	// What account.dat has, in memory only; all zero without one.
	lockedKey:                 LockedAccountKey `json:"-"`,
	// The account key of a locked account, only while something is signed with it, else all zero
	// (State_useAccountKey).
	openedKey:                 common.IdentityPrivateKeyBytes `json:"-"`,
	// device_private_key and older_encryption_keys, expanded once (Config_loadDeviceKeys). In
	// memory only and owned like kem.
	device:                    ConfigDevice `json:"-"`,
	openingKeys:               [dynamic]common.OpeningKey `json:"-"`,
	// The entries of the file that this version does not know, as text, and possibly secret
	// (config_unknown.odin).
	unknown:                   string `json:"-"`,
}

// A profile's ML-KEM-768 key in memory: the seed it came from (to tell a changed seed), the
// decapsulation key (secret) and the public key the bundle signs.
ConfigKEMKey :: struct {
	seed:             common.KEMSeedBytes,
	decapsulationKey: mlkem.Decapsulation_Key,
	publicKey:        common.KEMPublicKeyBytes,
	// The public key parsed, for the wrap a v2 envelope (protocol 40) seals to this profile
	// itself (a SenderKey distribution's own copy, the sender's side of a direct message).
	encapsulationKey: mlkem.Encapsulation_Key,
}

Server :: struct {
	id:                        int,
	name:                      string,
	short_name:                string,
	host:                      string,
	port:                      i32,
	pinned_server_public_key:  string,
	pinned_server_fingerprint: string,
	// Per-server user settings (server_settings.odin). Kept only in this profile's config: nothing
	// syncs them, a settings file (#68, settings_file.odin) carries them. display_name is the name
	// used on this server only; empty means the global display_name (Server_displayName).
	display_name:              string `json:"display_name,omitempty"`,
	// Voice volume and local mute per user of this server. Only entries that differ from the
	// default (volume 1, not muted) are kept; Config_validateServers drops the rest.
	user_voice:                [dynamic]ServerUserVoice `json:"user_voice,omitempty"`,
	// Protocol 25 (#43 G2): sign up with an invite code even when the server is Open, by
	// setting ClientAuthRequestPayload.registering (Server settings → Use an invite code). It
	// changes nothing for a key that already has an account. Never holds the code itself.
	// (Odin's JSON writer may still write false despite omitempty.)
	use_invite_code:           bool `json:"use_invite_code,omitempty"`,
	// The Wayland screen sharing portal's restore token from the last share on this server
	// (#210, Server_videoScreenRestoreToken): passed to the next share so the desktop can
	// offer the same monitor or window without asking again, and replaced by the new token
	// every share hands out (tokens are single use). Empty asks. Only the portal can use it.
	video_screen_restore_token: string `json:"video_screen_restore_token,omitempty"`,
	// Where pictures load by themselves on this server (#142, picture_settings.odin): rooms the
	// user chose, people the user wrote to or decided about, and the server key (hex) both lists
	// belong to. With another pin they do not count.
	picture_rooms:             [dynamic]int `json:"picture_rooms,omitempty"`,
	picture_people:            [dynamic]ServerPicturePerson `json:"picture_people,omitempty"`,
	picture_server_key:        string `json:"picture_server_key,omitempty"`,
	// The user said that this profile is on one computer only: until then (Unix seconds) nothing
	// asks about a copy again, whatever this server's sign-in numbers say (#86,
	// State_answerCopyQuestion).
	copy_question_after:       i64 `json:"copy_question_after,omitempty"`,
	// This profile was restored from a key backup and has not heard on this server yet what the
	// account's other computers know: until then, or for a minute, nothing is encrypted here
	// (#86, State_ownDevicesAwaited).
	own_devices_awaited:       bool `json:"own_devices_awaited,omitempty"`,
	// The entries of this server's block that this version does not know, like Config.unknown.
	unknown:                   string `json:"-"`,
}

// How one user is played on one server, as only this client hears it. user_id is the server's
// account ID. volume is a linear gain from 0 to SERVER_USER_VOICE_VOLUME_MAX (2, i.e. 200 %); unset
// means 1. muted drops the user's voice before it is decoded. screen_volume and screen_muted are
// the same for the sound of the screens they share (#226); a client before them drops both.
ServerUserVoice :: struct {
	user_id:       int,
	volume:        Maybe(f32) `json:"volume,omitempty"`,
	muted:         bool `json:"muted,omitempty"`,
	screen_volume: Maybe(f32) `json:"screen_volume,omitempty"`,
	screen_muted:  bool `json:"screen_muted,omitempty"`,
}

// Reads where the config lives (APPDATA on Windows, XDG_CONFIG_HOME or ~/.config on Linux).
initConfigHome :: proc() {
	when ODIN_OS == .Windows {
		delete(APP_DATA)
		APP_DATA = os.get_env("APPDATA", context.allocator)
		if APP_DATA == "" {
			fmt.println(
				"[Warning] APPDATA environment variable is not set. Defaulting to current directory.",
			)
			APP_DATA = strings.clone(".")
		}
		// core:os reaches files past 260 characters only by an absolute path (windows_path.odin).
		if absolute, err := os.get_absolute_path(APP_DATA, context.allocator); err == nil {
			delete(APP_DATA)
			APP_DATA = absolute
		}
	} else when ODIN_OS == .Linux {
		delete(XDG_CONFIG_HOME)
		XDG_CONFIG_HOME = os.get_env("XDG_CONFIG_HOME", context.allocator)
		if XDG_CONFIG_HOME == "" {
			delete(XDG_CONFIG_HOME)
			XDG_CONFIG_HOME = getDefaultLinuxConfigHome(os.get_env("HOME", context.temp_allocator))
		}
	}
}

// Loads the profile's config, and completes and saves it where something is missing: a new profile
// gets its keys here. On an error, which is also on stderr, the config is empty, the profile is as
// it was, and the client must not start (config_error.odin). The caller frees both.
@(require_results)
loadConfig :: proc() -> (config: Config, err: ConfigError) {
	initConfigHome()

	if !ensureConfigDirExists() {
		err = {kind = .NoDirectory, path = getConfigDir()}
		fmt.eprintfln("[Error] %s", ConfigError_text(err))
		return
	}

	configDir := getConfigDir()
	defer delete(configDir)
	// Before anything in it is read: without its config.json it would be taken for a new profile.
	if err = profileDeleteFinish(configDir); err.kind != .None {
		fmt.eprintfln("[%s] %s", err.kind == .Deleted ? "Info" : "Error", ConfigError_text(err))
		return
	}

	path := getConfigPath()
	defer delete(path)
	found: bool
	shouldPersist := false
	config, found, err = readConfigFile(path, isStart = true)

	when ODIN_OS == .Linux {
		legacyPath := getLegacyLinuxConfigPath()
		defer delete(legacyPath)
		if !found && legacyPath != path && os.exists(legacyPath) {
			fmt.println("[Info] Migrating config from legacy path: ", legacyPath)
			config, found, err = readConfigFile(legacyPath)
			shouldPersist = true
		}
	}

	if err.kind != .None {
		fmt.eprintfln("[Error] %s", ConfigError_text(err))
		return
	}
	if !found {
		fmt.println("[Info] No config file found at: ", path)
		shouldPersist = true
	} else if !shouldPersist {
		fmt.println("[Info] Loaded config from: ", path)
	}
	if unknown := Config_unknownNames(config); len(unknown) > 0 {
		fmt.println(
			"[Warning] The config has entries this version of HayChat does not know. They have no",
			"effect and are kept as they are:",
			unknown,
		)
	}

	Config_validateServers(&config)
	newKeys := ensureIdentityKeys(&config)
	if ensureEncryptionKey(&config) {
		newKeys = true
	}
	if newKeys {
		shouldPersist = true
	}
	now := u64(max(time.time_to_unix(time.now()), 1))
	accountState, changed, cause := accountFileLoad(configDir, &config, now, isStart = true)
	if changed {
		shouldPersist = true
	}
	if Config_tidyOfferedKey(&config) {
		shouldPersist = true
	}
	// Without one of these the client would take its account or its contacts for new ones.
	#partial switch accountState {
	case .InUse:
		err = startFileError(accountFilePath(configDir, config), .InUse, cause)
	case .Unread:
		err = startFileError(accountFilePath(configDir, config), .Failed, cause)
	case:
		err = Config_unreadKeyStore(config, configDir)
	}
	if err.kind != .None {
		Config_deinit(&config)
		fmt.eprintfln("[Error] %s", ConfigError_text(err))
		return
	}
	if Config_ensureDeviceList(&config, now) {
		shouldPersist = true
	}
	// From here on this client goes by what its version says, so an older one must not start on
	// the profile any more, also when nothing else is ever changed (config_unknown.odin).
	if config.config_version < CONFIG_VERSION {
		shouldPersist = true
	}

	locked := profileLockHeldByProcess()
	// A key import that was cut off after its config.json landed still has to bring its key
	// stores in (#84). Before the config is saved without the field that says so.
	if keyBackupFinishInstall(configDir, &config) {
		shouldPersist = true
	}
	if locked {
		keyBackupDropLeftovers(configDir, config)
		removeLeftoverTemporaryFiles(configDir)
		keyStoreDir := keyStoreDirForProfile(configDir, config)
		defer delete(keyStoreDir)
		removeLeftoverTemporaryFiles(keyStoreDir)
	}

	// Keys that are only in memory are no account: whatever a server or a contact ties to them is
	// lost when the client ends. Anything else that cannot be saved is made or found again.
	if shouldPersist && !saveConfig(config) && newKeys {
		Config_deinit(&config)
		err = {kind = .NotSaved, path = strings.clone(path)}
		fmt.eprintfln("[Error] %s", ConfigError_text(err))
		return
	}
	// It is behind when the client ended between the two files.
	if config.lockedKey != {} && !accountFileIsCurrent(configDir, config) {
		accountFileSave(configDir, config)
	}
	return
}

// Writes config.json. Returns whether it did; a failed write leaves the old file.
saveConfig :: proc(config: Config) -> bool {
	if !ensureConfigDirExists() {
		return false
	}
	configPath := getConfigPath()
	defer delete(configPath)
	// Flushed: a power cut must not leave an empty file, which no client would start on. Saves are
	// rare, one for each thing the user changes.
	if !writeConfigFile(configPath, config, {.Flush}) {
		return false
	}
	fmt.println("[Info] Config saved successfully to: ", configPath)
	return true
}

// json.marshal for a file with keys in it (config.json, a key store): the copies the encoder
// outgrows are wiped (#197). The caller frees the result with common.wipeAndDeleteBytes.
marshalSecretJSON :: proc(
	value: any,
	options: json.Marshal_Options = {},
) -> (
	[]u8,
	json.Marshal_Error,
) {
	wiping := common.WipingAllocator {
		backing = context.allocator,
	}
	return json.marshal(value, options, common.WipingAllocator_allocator(&wiping))
}

// Writes config as path's contents, atomically. The file holds the client's private identity
// and encryption keys, so only the user may read it and the bytes are wiped here, with every
// copy the encoder outgrew.
writeConfigFile :: proc(path: string, config: Config, options := FileWriteOptions{}) -> bool {
	jsonData, jsonErr := configEncode(config)
	if jsonErr != nil {
		fmt.println("[Error] Failed to marshal config to JSON: ", jsonErr)
		return false
	}
	defer common.wipeAndDeleteBytes(&jsonData)
	if writeErr := writeFileAtomically(path, jsonData, options); writeErr != nil {
		fmt.println("[Error] Failed to write config file: ", writeErr)
		return false
	}
	return true
}

ensureConfigDirExists :: proc() -> bool {
	configDir := getConfigDir()
	defer delete(configDir)
	if configDir == "" {
		fmt.println("[Error] Config directory could not be determined")
		return false
	}

	when ODIN_OS == .Linux {
		if !os.exists(XDG_CONFIG_HOME) {
			err := os.make_directory(XDG_CONFIG_HOME)
			if err != nil {
				fmt.println("[Error] Failed to create base config directory: ", err)
				return false
			}
		}
	}

	if os.exists(configDir) {
		return true
	}

	err := os.make_directory(configDir)
	if err != nil {
		fmt.println("[Error] Failed to create config directory: ", err)
		return false
	}

	fmt.println("[Info] Created config directory at: ", configDir)
	return true
}

getDefaultLinuxConfigHome :: proc(home: string, allocator := context.allocator) -> string {
	when ODIN_OS == .Linux {
		return strings.concatenate({home, "/.config"}, allocator)
	}
	return ""
}

getLinuxConfigDirForConfigHome :: proc(configHome: string) -> string {
	when ODIN_OS == .Linux {
		return strings.concatenate({configHome, "/", haychatFolder}, context.allocator)
	}
	return ""
}

getLinuxConfigPathForConfigHome :: proc(configHome: string) -> string {
	when ODIN_OS == .Linux {
		configDir := getLinuxConfigDirForConfigHome(configHome)
		defer delete(configDir)
		return strings.concatenate({configDir, "/config.json"}, context.allocator)
	}
	return ""
}

getHistoricalLegacyLinuxConfigPathForConfigHome :: proc(home, configHome: string) -> string {
	when ODIN_OS == .Linux {
		configPath := getLinuxConfigPathForConfigHome(configHome)
		defer delete(configPath)
		return strings.concatenate({home, configPath}, context.allocator)
	}
	return ""
}

getConfigDir :: proc() -> string {
	when ODIN_OS == .Windows {
		return strings.concatenate({APP_DATA, "\\", haychatFolder}, context.allocator)
	} else when ODIN_OS == .Linux {
		return getLinuxConfigDirForConfigHome(XDG_CONFIG_HOME)
	}
	return ""
}

getConfigPath :: proc() -> string {
	// Returns the path to the configuration file based on the operating system
	when ODIN_OS == .Windows {
		configDir := getConfigDir()
		defer delete(configDir)
		return strings.concatenate({configDir, "\\config.json"}, context.allocator)
	} else when ODIN_OS == .Linux {
		return getLinuxConfigPathForConfigHome(XDG_CONFIG_HOME)
	}
	return ""
}

getLegacyLinuxConfigPath :: proc() -> string {
	when ODIN_OS == .Linux {
		home := os.get_env("HOME", context.temp_allocator)
		legacyConfigHome := XDG_CONFIG_HOME
		if legacyConfigHome == "" {
			legacyConfigHome = os.get_env("XDG_CONFIG_HOME", context.temp_allocator)
		}
		if legacyConfigHome == "" {
			legacyConfigHome = getDefaultLinuxConfigHome(home, context.temp_allocator)
		}

		// The original Linux client wrote to HOME + XDG_CONFIG_HOME + /haychat/config.json.
		return getHistoricalLegacyLinuxConfigPathForConfigHome(home, legacyConfigHome)
	}
	return ""
}

// Gives a config without an identity key a new one. Returns true when it did and the config should
// be saved. Keys that are there are never replaced, valid or not (configCheckKeys).
ensureIdentityKeys :: proc(config: ^Config) -> bool {
	if len(config.private_key) > 0 || len(config.public_key) > 0 {
		return false
	}

	privateKeyBytes, publicKeyBytes, ok := common.generateIdentityKeyPair()
	if !ok {
		fmt.println("[Error] Failed to generate client identity key pair")
		return false
	}

	delete(config.private_key)
	delete(config.public_key)
	config.private_key = common.identityPrivateKeyToHex(privateKeyBytes)
	config.public_key = common.identityPublicKeyToHex(publicKeyBytes)
	return true
}

// The config's ML-KEM seed, when encryption_kem_seed is 64 bytes of hex. The caller wipes it.
@(private = "file")
configKEMSeed :: proc(config: Config) -> (seed: common.KEMSeedBytes, ok: bool) {
	if !common.decodeHexIntoBuffer(config.encryption_kem_seed, seed[:]) {
		crypto.zero_explicit(&seed, size_of(seed))
		return {}, false
	}
	return seed, true
}

// The expanded ML-KEM key, when config.kem holds the one encryption_kem_seed names.
Config_kemKey :: proc(config: Config) -> (^ConfigKEMKey, bool) {
	if config.kem == nil {
		return nil, false
	}
	seed, ok := configKEMSeed(config)
	defer crypto.zero_explicit(&seed, size_of(seed))
	if !ok || crypto.compare_constant_time(seed[:], config.kem.seed[:]) != 1 {
		return nil, false
	}
	return config.kem, true
}

// Expands encryption_kem_seed into config.kem, once (about 35 µs), unless it already holds that
// seed's key. False when the seed is missing or not 64 bytes of hex; config.kem is then freed.
Config_ensureKEMKey :: proc(config: ^Config) -> bool {
	if _, ok := Config_kemKey(config^); ok {
		return true
	}
	configKEMKeyFree(config)
	seed, seedOK := configKEMSeed(config^)
	defer crypto.zero_explicit(&seed, size_of(seed))
	if !seedOK {
		return false
	}
	key := new(ConfigKEMKey)
	publicKey, expandOK := common.kemKeyPairFromSeed(seed, &key.decapsulationKey)
	if !expandOK {
		crypto.zero_explicit(key, size_of(ConfigKEMKey))
		free(key)
		return false
	}
	key.seed = seed
	key.publicKey = publicKey
	mlkem.encapsulation_key_set_decaps(&key.encapsulationKey, &key.decapsulationKey)
	config.kem = key
	return true
}

// Wipes and frees config.kem.
@(private = "file")
configKEMKeyFree :: proc(config: ^Config) {
	if config.kem == nil {
		return
	}
	crypto.zero_explicit(config.kem, size_of(ConfigKEMKey))
	free(config.kem)
	config.kem = nil
}

// The profile's ML-KEM public key: config.kem's, else the seed expanded for this call.
@(private = "file")
configKEMPublicKey :: proc(config: Config) -> (common.KEMPublicKeyBytes, bool) {
	if key, ok := Config_kemKey(config); ok {
		return key.publicKey, true
	}
	seed, seedOK := configKEMSeed(config)
	defer crypto.zero_explicit(&seed, size_of(seed))
	if !seedOK {
		return {}, false
	}
	decapsulationKey: mlkem.Decapsulation_Key
	defer mlkem.decapsulation_key_clear(&decapsulationKey)
	return common.kemKeyPairFromSeed(seed, &decapsulationKey)
}

// The profile's ML-KEM-768 decapsulation key (secret; Q3's envelope v2 opens wraps with it),
// when the config holds a valid version 2 key (ensureEncryptionKey made sure of it at load, and
// expanded it once). Valid while the config is and its seed does not change; never copy it out.
Config_kemDecapsulationKey :: proc(config: Config) -> (^mlkem.Decapsulation_Key, bool) {
	key, ok := Config_kemKey(config)
	if !ok {
		return nil, false
	}
	return &key.decapsulationKey, true
}

// The profile's own ML-KEM-768 encapsulation key, for the wrap a v2 envelope seals to this
// profile. Valid while Config_kemDecapsulationKey's is.
Config_kemEncapsulationKey :: proc(config: Config) -> (^mlkem.Encapsulation_Key, bool) {
	key, ok := Config_kemKey(config)
	if !ok {
		return nil, false
	}
	return &key.encapsulationKey, true
}

// The profile's X25519 key pair when encryption_private_key and encryption_public_key hold a
// matching pair. The caller wipes it.
@(private = "file")
configEncryptionKeyPair :: proc(config: Config) -> (common.EncryptionKeyPair, bool) {
	privateKey: common.EncryptionPrivateKeyBytes
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	publicKey: common.EncryptionPublicKeyBytes
	if !common.decodeHexIntoBuffer(config.encryption_private_key, privateKey[:]) ||
	   !common.decodeHexIntoBuffer(config.encryption_public_key, publicKey[:]) {
		return {}, false
	}
	derived := common.encryptionKeyPairFromPrivateKey(privateKey)
	if derived.publicKey != publicKey {
		common.EncryptionKeyPair_wipe(&derived)
		return {}, false
	}
	return derived, true
}

// The profile's encryption key pair and its signed version 2 bundle (with the ML-KEM key), when
// the config holds a valid one (ensureEncryptionKey made sure of it at load). The caller wipes
// keyPair after use.
//
// The bundle is only what this profile checks its own keys with, and no server gets it. This
// device's key signs it, so that a computer whose account key is locked can make a new encryption
// key at any time. A profile from before that has one by the account key.
Config_encryptionKey :: proc(
	config: Config,
) -> (
	keyPair: common.EncryptionKeyPair,
	bundle: common.EncryptionKeyBundle,
	ok: bool,
) {
	accountKey, publicOK := common.identityPublicKeyFromHex(config.public_key)
	if !publicOK || !configAccountKeyFits(config, accountKey) {
		return
	}
	signature: common.SignatureBytes
	if !common.decodeHexIntoBuffer(config.encryption_key_signature, signature[:]) ||
	   config.encryption_key_created_at == 0 {
		return
	}
	derived, pairOK := configEncryptionKeyPair(config)
	if !pairOK {
		return
	}
	kemPublicKey, kemOK := configKEMPublicKey(config)
	if !kemOK {
		common.EncryptionKeyPair_wipe(&derived)
		return
	}
	candidate := common.EncryptionKeyBundle {
		identityPublicKey   = accountKey,
		encryptionPublicKey = derived.publicKey,
		kemAlgorithm        = .MLKEM768,
		kemPublicKey        = kemPublicKey,
		createdAt           = config.encryption_key_created_at,
		signature           = signature,
	}
	if config.device.isSet {
		byDevice := candidate
		byDevice.identityPublicKey = common.IdentityPublicKeyBytes(config.device.publicKey)
		if common.verifyEncryptionKeyBundle(byDevice) {
			return derived, byDevice, true
		}
	}
	if !common.verifyEncryptionKeyBundle(candidate) {
		common.EncryptionKeyPair_wipe(&derived)
		return
	}
	return derived, candidate, true
}

// Whether private_key is accountKey's. Without one the account key is locked, and this device needs
// a key of its own.
@(private = "file")
configAccountKeyFits :: proc(config: Config, accountKey: common.IdentityPublicKeyBytes) -> bool {
	if len(config.private_key) == 0 {
		return config.device.isSet || config.openedKey != {}
	}
	privateKey, ok := common.identityPrivateKeyFromHex(config.private_key)
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	if !ok {
		return false
	}
	publicKey, publicOK := common.identityPublicKeyFromPrivateKey(privateKey)
	return publicOK && publicKey == accountKey
}

// The name of this device's encryption key in the wraps that are for it. Zero without a valid key.
Config_encryptionKeyID :: proc(config: Config) -> common.EncryptionKeyID {
	keyPair, own, ok := Config_encryptionKey(config)
	common.EncryptionKeyPair_wipe(&keyPair)
	if !ok {
		return {}
	}
	return common.encryptionKeyID(
		own.encryptionPublicKey,
		common.kemPublicKeyDigest(own.kemPublicKey),
	)
}

// This device's bundle for the server with serverKey, as ClientPublishEncryptionKey carries it
// (version 3, protocol 50, #86). The bundle in the config, which has no server in it, is what this
// profile checks its own keys with. lists are the names of the account's newest device lists, none
// for an account without a list.
Config_deviceKeyBundle :: proc(
	config: Config,
	serverKey: common.IdentityPublicKeyBytes,
	lists: common.DeviceListNames = {},
) -> (
	bundle: common.DeviceKeyBundle,
	ok: bool,
) {
	keyPair, own := Config_encryptionKey(config) or_return
	common.EncryptionKeyPair_wipe(&keyPair)
	privateKey, _, accountKey := Config_deviceKeys(config) or_return
	defer crypto.zero_explicit(&privateKey, size_of(privateKey))
	signed, err := common.signDeviceKeyBundle(
		privateKey,
		accountKey,
		lists,
		serverKey,
		own.encryptionPublicKey,
		own.kemPublicKey,
		own.createdAt,
	)
	return signed, err == .None
}

// Gives the config a valid version 2 encryption key bundle unless it holds one (see
// Config.encryption_private_key and encryption_kem_seed), and expands the ML-KEM key into
// config.kem. Run after ensureIdentityKeys. An X25519 key that is there is kept: a profile
// from before protocol 39 only gains an ML-KEM seed and a re-signed bundle with a newer
// encryption_key_created_at. A missing X25519 key or seed is made. One that is there but not
// valid is never replaced, and the config then gets no bundle; loadConfig refuses such a file
// before (configCheckKeys). Returns true when the config changed and should be saved. Never
// prints a key.
ensureEncryptionKey :: proc(config: ^Config) -> bool {
	if keyPair, _, ok := Config_encryptionKey(config^); ok {
		common.EncryptionKeyPair_wipe(&keyPair)
		Config_ensureKEMKey(config)
		return false
	}
	signingKey, _, _, signingOK := Config_deviceKeys(config^)
	defer crypto.zero_explicit(&signingKey, size_of(signingKey))
	if !signingOK {
		return false
	}
	keyPair, keptKey := configEncryptionKeyPair(config^)
	defer common.EncryptionKeyPair_wipe(&keyPair)
	if !keptKey {
		if len(config.encryption_private_key) > 0 || len(config.encryption_public_key) > 0 {
			fmt.println("[Error] The encryption key in the config is not valid")
			return false
		}
		generated, keyOK := common.generateEncryptionKeyPair()
		if !keyOK {
			fmt.println("[Error] Failed to generate an encryption key")
			return false
		}
		keyPair = generated
	}
	seed, keptSeed := configKEMSeed(config^)
	defer crypto.zero_explicit(&seed, size_of(seed))
	if !keptSeed {
		if len(config.encryption_kem_seed) > 0 {
			fmt.println("[Error] The ML-KEM key in the config is not valid")
			return false
		}
		generated, seedOK := common.generateKEMSeed()
		if !seedOK {
			fmt.println("[Error] Failed to generate an ML-KEM key")
			return false
		}
		seed = generated
	}
	// A new bundle must be newer than the one that peers pinned, even with a clock that went back:
	// of a kept key, and of one that takes its place (Config_replaceEncryptionKey).
	createdAt := u64(max(time.time_to_unix(time.now()), 1))
	if config.encryption_key_created_at >= createdAt {
		createdAt = config.encryption_key_created_at + 1
	}
	bundle, signErr := common.signEncryptionKeyBundleFromSeed(
		signingKey,
		keyPair.publicKey,
		seed,
		createdAt,
	)
	if signErr != .None {
		fmt.println("[Error] Failed to sign the encryption key:", signErr)
		return false
	}
	if !keptKey {
		delete(config.encryption_private_key)
		delete(config.encryption_public_key)
		config.encryption_private_key = common.encodeBytesToHex(keyPair.privateKey[:])
		config.encryption_public_key = common.encodeBytesToHex(keyPair.publicKey[:])
	}
	if !keptSeed {
		delete(config.encryption_kem_seed)
		config.encryption_kem_seed = common.encodeBytesToHex(seed[:])
	}
	delete(config.encryption_key_signature)
	config.encryption_key_signature = common.encodeBytesToHex(bundle.signature[:])
	config.encryption_key_created_at = createdAt
	Config_ensureKEMKey(config)
	if keptKey && !keptSeed {
		fmt.println("[Info] Added a post-quantum (ML-KEM-768) key to this profile's encryption key")
	}
	return true
}

// Signs the profile's encryption keys, which stay as they are, with a createdAt of now or, with a
// clock that is behind, one second after the last. Returns whether the config changed and should be
// saved; after a failure it is as before.
Config_signKeysAgain :: proc(config: ^Config) -> bool {
	keyPair, _, ok := Config_encryptionKey(config^)
	common.EncryptionKeyPair_wipe(&keyPair)
	if !ok || config.encryption_key_created_at == max(u64) {
		return false
	}
	// Without a signature ensureEncryptionKey keeps both keys and signs a newer bundle.
	previous := config.encryption_key_signature
	config.encryption_key_signature = ""
	if !ensureEncryptionKey(config) {
		config.encryption_key_signature = previous
		return false
	}
	delete(previous)
	return true
}

// Replaces a server's pins with clones of the given hex key and fingerprint. Returns whether they
// were others.
Server_setPins :: proc(server: ^Server, publicKey, fingerprint: string) -> bool {
	if server.pinned_server_public_key == publicKey &&
	   server.pinned_server_fingerprint == fingerprint {
		return false
	}
	delete(server.pinned_server_public_key)
	delete(server.pinned_server_fingerprint)
	server.pinned_server_public_key = strings.clone(publicKey)
	server.pinned_server_fingerprint = strings.clone(fingerprint)
	return true
}

// Config values are owned: every string and array is heap allocated. Clone before storing a
// config somewhere that frees it, and free it with Config_deinit.
Server_clone :: proc(server: Server) -> Server {
	clone := Server {
		id = server.id,
		name = strings.clone(server.name),
		short_name = strings.clone(server.short_name),
		host = strings.clone(server.host),
		port = server.port,
		pinned_server_public_key = strings.clone(server.pinned_server_public_key),
		pinned_server_fingerprint = strings.clone(server.pinned_server_fingerprint),
		display_name = strings.clone(server.display_name),
		use_invite_code = server.use_invite_code,
		copy_question_after = server.copy_question_after,
		own_devices_awaited = server.own_devices_awaited,
		video_screen_restore_token = strings.clone(server.video_screen_restore_token),
		unknown = strings.clone(server.unknown),
	}
	if len(server.user_voice) > 0 {
		clone.user_voice = make([dynamic]ServerUserVoice, 0, len(server.user_voice))
		append(&clone.user_voice, ..server.user_voice[:])
	}
	Server_copyPictures(&clone, server)
	return clone
}

Server_deinit :: proc(server: ^Server) {
	delete(server.name)
	delete(server.short_name)
	delete(server.host)
	delete(server.pinned_server_public_key)
	delete(server.pinned_server_fingerprint)
	delete(server.display_name)
	delete(server.user_voice)
	delete(server.video_screen_restore_token)
	delete(server.picture_rooms)
	Server_clearPicturePeople(server)
	delete(server.picture_people)
	delete(server.picture_server_key)
	common.wipeAndDeleteString(&server.unknown)
	server^ = {}
}

// The name this client signs in with on server: its own display_name when set, otherwise the
// profile's global one. Borrowed from server or config.
Server_displayName :: proc(server: Server, config: Config) -> string {
	if len(server.display_name) > 0 {
		return server.display_name
	}
	return config.display_name
}

SERVER_USER_VOICE_VOLUME_MAX :: f32(2)
// At most this many users per server keep a volume or mute. It matches the voice engine's
// table (VOICE_SPEAKER_CONTROL_CAPACITY), which holds one server's entries.
SERVER_USER_VOICE_MAX_ENTRIES :: 256

// A user's voice entry made valid: the volume clamped to 0..SERVER_USER_VOICE_VOLUME_MAX
// (unset or NaN is 1).
serverUserVoiceVolume :: proc(entry: ServerUserVoice) -> f32 {
	return serverUserVolume(entry.volume)
}

// The same for the sound of the user's shared screens.
serverUserScreenVolume :: proc(entry: ServerUserVoice) -> f32 {
	return serverUserVolume(entry.screen_volume)
}

@(private = "file")
serverUserVolume :: proc(stored: Maybe(f32)) -> f32 {
	volume, hasVolume := stored.?
	if !hasVolume || math.is_nan(volume) {
		return 1
	}
	return clamp(volume, 0, SERVER_USER_VOICE_VOLUME_MAX)
}

// entry as it is stored: valid volumes, and 1 as unset.
@(private = "file")
serverUserVoiceClean :: proc(entry: ServerUserVoice) -> ServerUserVoice {
	clean := ServerUserVoice {
		user_id      = entry.user_id,
		muted        = entry.muted,
		screen_muted = entry.screen_muted,
	}
	if volume := serverUserVoiceVolume(entry); volume != 1 {
		clean.volume = volume
	}
	if volume := serverUserScreenVolume(entry); volume != 1 {
		clean.screen_volume = volume
	}
	return clean
}

// Whether a clean entry changes anything; default entries are not stored.
@(private = "file")
serverUserVoiceIsDefault :: proc(clean: ServerUserVoice) -> bool {
	return clean == {user_id = clean.user_id}
}

// Makes the per-server settings of a loaded or hand-edited config usable: trims the per-server
// display name (blank means "use the global one"), gives a short label that Server settings would
// refuse to save one it takes (shortLabelForConfig), and for user_voice drops entries without a
// valid user ID, clamps volumes, stores a volume of 1 as unset, drops default entries and repeats
// of a user (the last one wins), and keeps at most SERVER_USER_VOICE_MAX_ENTRIES. A per-server
// name of the wrong length is kept: the transport refuses it with the same "invalid name" failure
// as a bad global name, and the banner points to Server settings.
Config_validateServers :: proc(config: ^Config) {
	for &server in config.servers {
		trimmed := strings.trim_space(server.display_name)
		if trimmed != server.display_name {
			clean := strings.clone(trimmed)
			delete(server.display_name)
			server.display_name = clean
		}
		if len(server.display_name) == 0 {
			delete(server.display_name)
			server.display_name = ""
		}
		shortLabel := shortLabelForConfig(server.name, server.short_name)
		if shortLabel != server.short_name {
			clean := strings.clone(shortLabel)
			delete(server.short_name)
			server.short_name = clean
		}
		kept := 0
		for index in 0 ..< len(server.user_voice) {
			entry := server.user_voice[index]
			if entry.user_id <= 0 {
				continue
			}
			repeated := false
			for later in server.user_voice[index + 1:] {
				repeated ||= later.user_id == entry.user_id
			}
			entry = serverUserVoiceClean(entry)
			if repeated || serverUserVoiceIsDefault(entry) {
				continue
			}
			if kept == SERVER_USER_VOICE_MAX_ENTRIES {
				break
			}
			server.user_voice[kept] = entry
			kept += 1
		}
		resize(&server.user_voice, kept)
		if kept == 0 {
			delete(server.user_voice)
			server.user_voice = nil
		}
		Server_validatePictures(&server)
	}
}

// What server's config has for userID; an entry with nothing but the ID when there is none.
@(private = "file")
Server_userEntry :: proc(server: Server, userID: int) -> ServerUserVoice {
	for entry in server.user_voice {
		if entry.user_id == userID {
			return entry
		}
	}
	return {user_id = userID}
}

// Stores next in the place of what server has for that user, and drops the entry when everything in
// it is the default. Returns false when the user is new and the server already has
// SERVER_USER_VOICE_MAX_ENTRIES.
@(private = "file")
Server_setUserEntry :: proc(server: ^Server, next: ServerUserVoice) -> bool {
	if next.user_id <= 0 {
		return false
	}
	clean := serverUserVoiceClean(next)
	isDefault := serverUserVoiceIsDefault(clean)
	for &entry, index in server.user_voice {
		if entry.user_id != clean.user_id {
			continue
		}
		if isDefault {
			ordered_remove(&server.user_voice, index)
		} else {
			entry = clean
		}
		return true
	}
	if isDefault {
		return true
	}
	if len(server.user_voice) >= SERVER_USER_VOICE_MAX_ENTRIES {
		return false
	}
	append(&server.user_voice, clean)
	return true
}

// The volume and local mute this client applies to userID's voice on server.
Server_userVoice :: proc(server: Server, userID: int) -> (volume: f32, muted: bool) {
	entry := Server_userEntry(server, userID)
	return serverUserVoiceVolume(entry), entry.muted
}

// Stores userID's volume and mute on server; false as Server_setUserEntry says.
Server_setUserVoice :: proc(server: ^Server, userID: int, volume: f32, muted: bool) -> bool {
	entry := Server_userEntry(server^, userID)
	entry.volume = volume
	entry.muted = muted
	return Server_setUserEntry(server, entry)
}

// The volume and local mute of the sound of the screens that userID shares on server (#226).
Server_userScreen :: proc(server: Server, userID: int) -> (volume: f32, muted: bool) {
	entry := Server_userEntry(server, userID)
	return serverUserScreenVolume(entry), entry.screen_muted
}

// Stores them; false as Server_setUserEntry says.
Server_setUserScreen :: proc(server: ^Server, userID: int, volume: f32, muted: bool) -> bool {
	entry := Server_userEntry(server^, userID)
	entry.screen_volume = volume
	entry.screen_muted = muted
	return Server_setUserEntry(server, entry)
}

Config_clone :: proc(config: Config) -> Config {
	clone := Config {
		config_version = config.config_version,
		private_key  = strings.clone(config.private_key),
		public_key   = strings.clone(config.public_key),
		display_name = strings.clone(config.display_name),
		servers      = make([dynamic]Server, 0, len(config.servers)),
		voice_input_device = strings.clone(config.voice_input_device),
		voice_listen_only = config.voice_listen_only,
		voice_output_device = strings.clone(config.voice_output_device),
		voice_mode = strings.clone(config.voice_mode),
		voice_ptt_key = strings.clone(config.voice_ptt_key),
		voice_ptt_global = config.voice_ptt_global,
		voice_vad_threshold_db = config.voice_vad_threshold_db,
		voice_input_gain = config.voice_input_gain,
		voice_output_volume = config.voice_output_volume,
		voice_bitrate = config.voice_bitrate,
		voice_noise_suppression = config.voice_noise_suppression,
		voice_echo_cancellation = config.voice_echo_cancellation,
		video_screen_resolution = strings.clone(config.video_screen_resolution),
		video_screen_fps = config.video_screen_fps,
		register_url_handler = config.register_url_handler,
		remove_photo_details = config.remove_photo_details,
		picture_auto_load = config.picture_auto_load,
		picture_play_animations = config.picture_play_animations,
		video_camera_device = strings.clone(config.video_camera_device),
		video_camera_resolution = strings.clone(config.video_camera_resolution),
		video_camera_fps = config.video_camera_fps,
		video_receive_cameras = config.video_receive_cameras,
		video_picture_in_picture = config.video_picture_in_picture,
		share_sound = config.share_sound,
		restored_key_stores = strings.clone(config.restored_key_stores),
		encryption_private_key = strings.clone(config.encryption_private_key),
		encryption_public_key = strings.clone(config.encryption_public_key),
		encryption_key_signature = strings.clone(config.encryption_key_signature),
		encryption_key_created_at = config.encryption_key_created_at,
		encryption_kem_seed = strings.clone(config.encryption_kem_seed),
		unknown = strings.clone(config.unknown),
		passphrase_changed_at = config.passphrase_changed_at,
		passphrase_ask_after = config.passphrase_ask_after,
		passphrase_seek_after = config.passphrase_seek_after,
		passphrase_try_after = config.passphrase_try_after,
		passphrase_files_after = config.passphrase_files_after,
	}
	if config.kem != nil {
		clone.kem = new(ConfigKEMKey)
		clone.kem^ = config.kem^
	}
	Config_cloneDevices(&clone, config)
	for server in config.servers {
		append(&clone.servers, Server_clone(server))
	}
	return clone
}

// Whether the window registers the haychat:// handler at startup (register_url_handler, #169).
Config_registerURLHandler :: proc(config: Config) -> bool {
	return config.register_url_handler.? or_else true
}

// Whether photos are uploaded without their location and camera details (remove_photo_details,
// #287).
Config_removePhotoDetails :: proc(config: Config) -> bool {
	return config.remove_photo_details.? or_else true
}

// Only off is stored, so config.json says nothing about a default.
Config_setRemovePhotoDetails :: proc(config: ^Config, remove: bool) {
	config.remove_photo_details = nil
	if !remove {
		config.remove_photo_details = false
	}
}

// Frees the config, wiping its secrets.
Config_deinit :: proc(config: ^Config) {
	common.wipeAndDeleteString(&config.private_key)
	delete(config.public_key)
	delete(config.display_name)
	for index in 0 ..< len(config.servers) {
		Server_deinit(&config.servers[index])
	}
	delete(config.servers)
	delete(config.voice_input_device)
	delete(config.voice_output_device)
	delete(config.voice_mode)
	delete(config.voice_ptt_key)
	delete(config.video_screen_resolution)
	delete(config.video_camera_device)
	delete(config.video_camera_resolution)
	Config_deinitDevices(config)
	delete(config.restored_key_stores)
	common.wipeAndDeleteString(&config.encryption_private_key)
	delete(config.encryption_public_key)
	delete(config.encryption_key_signature)
	wipeString(config.encryption_kem_seed)
	delete(config.encryption_kem_seed)
	common.wipeAndDeleteString(&config.unknown)
	configKEMKeyFree(config)
	config^ = {}
}

LOCAL_DEFAULT_DISPLAY_NAME :: "Test User"
LOCAL_DEFAULT_SERVER_NAME :: "Test Server"
LOCAL_DEFAULT_SERVER_HOST :: "localhost"

// Fills an empty display name and an empty server list with the local development profile
// ("Test User" on localhost:12345). The GUI never does this: it shows the first-run screen
// instead. Tests and tools that want a ready-to-connect default call it explicitly.
Config_fillLocalDefaults :: proc(config: ^Config) {
	if len(config.display_name) == 0 {
		delete(config.display_name)
		config.display_name = strings.clone(LOCAL_DEFAULT_DISPLAY_NAME)
	}
	if len(config.servers) == 0 {
		append(
			&config.servers,
			Server {
				id = 1,
				name = strings.clone(LOCAL_DEFAULT_SERVER_NAME),
				short_name = getShortServerName(LOCAL_DEFAULT_SERVER_NAME),
				host = strings.clone(LOCAL_DEFAULT_SERVER_HOST),
				port = common.DEFAULT_SERVER_PORT,
			},
		)
	}
}

// Whether the call's picture-in-picture may show (video_picture_in_picture, #225).
Config_videoPip :: proc(config: Config) -> bool {
	return config.video_picture_in_picture.? or_else true
}

// Only off is stored, so config.json says nothing about a default.
Config_setVideoPip :: proc(config: ^Config, on: bool) {
	config.video_picture_in_picture = nil
	if !on {
		config.video_picture_in_picture = false
	}
}

// Whether a shared screen comes with this computer's sound, and whether the user ever said so.
Config_shareSound :: proc(config: Config) -> (share, chosen: bool) {
	return config.share_sound.?
}

// Config_videoReceiveCameras reads video_receive_cameras: on when unset (#207, V5).
Config_videoReceiveCameras :: proc(config: Config) -> bool {
	if value, ok := config.video_receive_cameras.?; ok {
		return value
	}
	return true
}

// Config_setVideoReceiveCameras stores the choice, leaving the default (on) unset.
Config_setVideoReceiveCameras :: proc(config: ^Config, on: bool) {
	config.video_receive_cameras = nil
	if !on {
		config.video_receive_cameras = false
	}
}
