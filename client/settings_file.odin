package client

// Settings files (#68): the preferences of this profile in one readable JSON file, to carry them
// to another computer or to go back to them. Settings → General and the harness's
// settings-export and settings-import share this file and settings_file_state.odin. A key backup
// (key_backup.odin) is the other file: it holds the account and nothing of this one but the
// server list.
//
// - What is in the file is an allow-list: only what SettingsFile and its servers have fields for
//   is written or read. SETTINGS_FILE_LEFT_OUT names every other key of config.json, and
//   testSettingsFileKeysAreDecided fails for a key that is in neither place.
// - A file may come from anybody. Its size is checked before it is read and its counts before
//   anything is made for them, and every value goes through the checks its setting has
//   (settingsFileCheck). A file with one value that HayChat does not take is refused as a whole.
// - settingsFileApply is the only way in, on a copy of the config for showing what an import does
//   and on the real one for doing it, so what is shown is what is done.
// - A key that is missing in the file leaves its setting as it is, and nothing is ever cleared:
//   people muted here and not in the file stay muted.
// - Names in a line for the user are quoted (common.quoteName), also this profile's own, which may
//   come from an earlier file; a new server's name, which could say anything, ends its line.

import "../common"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"
import "ui"

SETTINGS_FILE_FORMAT :: "haychat-settings"
SETTINGS_FILE_VERSION :: 1
// Room for some forty servers with the most people each may have a volume for.
SETTINGS_FILE_MAX_BYTES :: 1024 * 1024
SETTINGS_FILE_SERVERS_MAX :: 64
// Of what a refused file has in the place of an address or a name, so much is shown.
SETTINGS_FILE_REFUSED_TEXT_MAX_BYTES :: 300
// So many people are named in one line, and the others counted.
SETTINGS_FILE_PEOPLE_NAMED_MAX :: 20

// The file. An empty text, and an unset number, is a key that is not there.
SettingsFile :: struct {
	format:                  string,
	version:                 int,
	display_name:            string `json:"display_name,omitempty"`,
	voice_mode:              string `json:"voice_mode,omitempty"`,
	voice_ptt_key:           string `json:"voice_ptt_key,omitempty"`,
	voice_ptt_global:        Maybe(bool) `json:"voice_ptt_global,omitempty"`,
	voice_vad_threshold_db:  Maybe(f32) `json:"voice_vad_threshold_db,omitempty"`,
	voice_input_gain:        Maybe(f32) `json:"voice_input_gain,omitempty"`,
	voice_output_volume:     Maybe(f32) `json:"voice_output_volume,omitempty"`,
	voice_bitrate:           Maybe(int) `json:"voice_bitrate,omitempty"`,
	voice_noise_suppression: Maybe(bool) `json:"voice_noise_suppression,omitempty"`,
	voice_echo_cancellation: Maybe(bool) `json:"voice_echo_cancellation,omitempty"`,
	video_screen_resolution: string `json:"video_screen_resolution,omitempty"`,
	video_screen_fps:        Maybe(int) `json:"video_screen_fps,omitempty"`,
	video_camera_resolution: string `json:"video_camera_resolution,omitempty"`,
	video_camera_fps:        Maybe(int) `json:"video_camera_fps,omitempty"`,
	video_receive_cameras:   Maybe(bool) `json:"video_receive_cameras,omitempty"`,
	video_picture_in_picture: Maybe(bool) `json:"video_picture_in_picture,omitempty"`,
	servers:                 []SettingsFileServer,
}

// A server's label and short label are left out while they are the automatic ones.
SettingsFileServer :: struct {
	host:                     string,
	port:                     int,
	pinned_server_public_key: string `json:"pinned_server_public_key,omitempty"`,
	name:                     string `json:"name,omitempty"`,
	short_name:               string `json:"short_name,omitempty"`,
	display_name:             string `json:"display_name,omitempty"`,
	user_voice:               []SettingsFileUserVoice `json:"user_voice,omitempty"`,
}

SettingsFileUserVoice :: struct {
	user_id:       int,
	volume:        Maybe(f32) `json:"volume,omitempty"`,
	muted:         Maybe(bool) `json:"muted,omitempty"`,
	screen_volume: Maybe(f32) `json:"screen_volume,omitempty"`,
	screen_muted:  Maybe(bool) `json:"screen_muted,omitempty"`,
}

// The keys of a file that HayChat does not take.
SettingsFileIgnored :: struct {
	unknown: int, // keys that this version does not know
	leftOut: [dynamic]string, // of SETTINGS_FILE_LEFT_OUT, each once
}

// The keys of config.json that never go into a settings file. A server's are written
// "servers.KEY", a user's "servers.user_voice.KEY".
SETTINGS_FILE_LEFT_OUT := [?]string {
	// The account: a key backup has it.
	"private_key",
	"public_key",
	"encryption_private_key",
	"encryption_public_key",
	"encryption_key_signature",
	"encryption_key_created_at",
	"encryption_kem_seed",
	// The account's computers, and what only this one has.
	"device_private_key",
	"device_lists",
	"own_devices",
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
	// What the user said of copies of this very profile.
	"servers.copy_question_after",
	// Of a key restore that has just been made here.
	"servers.own_devices_awaited",
	// Of config.json's format; this file has a version of its own.
	"config_version",
	// This installation: a key restore that is not finished.
	"restored_key_stores",
	// This computer's devices. Another one has others, perhaps with the same name, and the names
	// tell what hardware somebody has.
	"voice_input_device",
	"voice_listen_only",
	"voice_output_device",
	"video_camera_device",
	// Which installed HayChat opens haychat:// links on this computer.
	"register_url_handler",
	// Protects the user: a file must not switch it off, and one that switched it off here would
	// say so only among many other lines.
	"remove_photo_details",
	// The same: the others would hear what this computer plays (#226).
	"share_sound",
	// The same: whether pictures load by themselves, and the rooms where they do although anyone
	// can post there (#142).
	"picture_auto_load",
	// The same: movement and flashes can do harm (#142).
	"picture_play_animations",
	"servers.picture_rooms",
	// Whom the user has written to.
	"servers.picture_people",
	// Only says whose the two lists are.
	"servers.picture_server_key",
	// Means something in this profile only.
	"servers.id",
	// Made from the key.
	"servers.pinned_server_fingerprint",
	// About one sign-up.
	"servers.use_invite_code",
	// Lets this desktop share a screen again without asking.
	"servers.video_screen_restore_token",
}

// What an import may do beyond the preferences, each only when the user asks for it.
SettingsFileOption :: enum u8 {
	// Add the servers that are not in the list, and connect to them.
	AddServers,
	// Take the display names. That renames the account, and a server refuses a name that another
	// account has there: with another account than the file's, it would lock the user out.
	TakeNames,
}
SettingsFileOptions :: bit_set[SettingsFileOption;u8]

SettingsFileSection :: enum u8 {
	Changes,
	Names, // done only with TakeNames
	NewServers, // done only with AddServers
	Skipped, // in the file, but not taken, with the reason
}

// What an import does, in owned lines for the user. It does not depend on the options.
SettingsFileSummary :: [SettingsFileSection][dynamic]string

SettingsFileSummary_deinit :: proc(summary: ^SettingsFileSummary) {
	for &lines in summary {
		for line in lines {
			delete(line)
		}
		delete(lines)
	}
	summary^ = {}
}

SettingsFileSummary_equal :: proc(a, b: SettingsFileSummary) -> bool {
	b := b
	for lines, section in a {
		if len(lines) != len(b[section]) {
			return false
		}
		for line, index in lines {
			if line != b[section][index] {
				return false
			}
		}
	}
	return true
}

// Whether an import with options changes anything.
SettingsFileSummary_doesAnything :: proc(
	summary: SettingsFileSummary,
	options: SettingsFileOptions,
) -> bool {
	return(
		len(summary[.Changes]) > 0 ||
		(.TakeNames in options && len(summary[.Names]) > 0) ||
		(.AddServers in options && len(summary[.NewServers]) > 0) \
	)
}

// ── Export ───────────────────────────────────────────────────────

// config's preferences as a file, temp-allocated; its strings borrow from config. Every setting
// is written, also one that has its default, so importing the file brings back all of them.
settingsFileFromConfig :: proc(config: Config) -> (file: SettingsFile) {
	voice := Config_voiceSettings(config)
	screen := Config_videoScreenSettings(config)
	camera := Config_videoCameraSettings(config)
	file = {
		format                  = SETTINGS_FILE_FORMAT,
		version                 = SETTINGS_FILE_VERSION,
		display_name            = config.display_name,
		voice_mode              = voiceModeConfigValue(voice.mode),
		voice_ptt_key           = voice.pttKey,
		voice_ptt_global        = voice.pttGlobal,
		voice_vad_threshold_db  = voice.vadThresholdDB,
		voice_input_gain        = voice.inputGain,
		voice_output_volume     = voice.outputVolume,
		voice_bitrate           = voice.bitrate,
		voice_noise_suppression = voice.noiseSuppression,
		voice_echo_cancellation = voice.echoCancellation,
		video_screen_resolution = videoScreenResolutionName(screen.resolution),
		video_screen_fps        = screen.fps,
		video_camera_resolution = VIDEO_CAMERA_RESOLUTION_VALUES[camera.resolution],
		video_camera_fps        = camera.fps,
		video_receive_cameras   = Config_videoReceiveCameras(config),
		video_picture_in_picture = Config_videoPip(config),
	}
	file.servers = make([]SettingsFileServer, len(config.servers), context.temp_allocator)
	for server, index in config.servers {
		entry := &file.servers[index]
		entry^ = {
			host                     = server.host,
			port                     = int(server.port),
			pinned_server_public_key = server.pinned_server_public_key,
			display_name             = server.display_name,
		}
		if server.name != serverLabel(server.host, server.port, context.temp_allocator) {
			entry.name = server.name
		}
		if server.short_name != getShortServerName(server.name, context.temp_allocator) {
			entry.short_name = server.short_name
		}
		entry.user_voice = make(
			[]SettingsFileUserVoice,
			len(server.user_voice),
			context.temp_allocator,
		)
		for user, userIndex in server.user_voice {
			entry.user_voice[userIndex] = {
				user_id       = user.user_id,
				volume        = serverUserVoiceVolume(user),
				muted         = user.muted,
				screen_volume = serverUserScreenVolume(user),
				screen_muted  = user.screen_muted,
			}
		}
	}
	return
}

// Writes config's preferences to path, 0600 where the file system knows modes, through a
// temporary file and a rename. problem (temp-allocated or static) says why nothing was written.
settingsFileExport :: proc(config: Config, profileDir, path: string) -> (problem: string) {
	if !keyBackupExportPathIsAllowed(path, profileDir) {
		return keyBackupErrorText(.RefusedPath)
	}
	file := settingsFileFromConfig(config)
	// No import would take it either.
	if what, ok := settingsFileCheck(file); !ok {
		return fmt.tprintf(
			"A settings file cannot hold %s, so nothing was exported. Change it in the settings " +
			"first.",
			what,
		)
	}
	options := json.Marshal_Options {
		pretty     = true,
		use_spaces = true,
		spaces     = 2,
	}
	data, err := json.marshal(file, options, context.temp_allocator)
	if err != nil || len(data) > SETTINGS_FILE_MAX_BYTES {
		return "These settings are too large for a settings file."
	}
	if os.is_directory(path) {
		return keyBackupErrorText(.WriteFailed)
	}
	if writeErr := writeFileAtomically(path, data, {.Flush}); writeErr != nil {
		blocked := fileErrorIsBlocked(writeErr)
		return keyBackupErrorText(.FileBlocked if blocked else .WriteFailed)
	}
	return ""
}

// ── Reading ──────────────────────────────────────────────────────

SETTINGS_FILE_NOT_ONE_MESSAGE :: "This file is not a HayChat settings file, or it is damaged."
SETTINGS_FILE_TOO_LARGE_MESSAGE :: "This file is too large to be a settings file."
SETTINGS_FILE_NEWER_MESSAGE ::
	"This settings file was made by a newer version of HayChat. Update HayChat to import it."

// Reads the file at path, whose size is checked first. data is owned by the caller.
settingsFileRead :: proc(path: string) -> (data: []u8, problem: string) {
	info, statErr := os.stat(path, context.temp_allocator)
	// A pipe or a device has no size to check and may never end.
	if statErr != nil || info.type != .Regular {
		return nil, keyBackupErrorText(.ReadFailed)
	}
	if info.size > SETTINGS_FILE_MAX_BYTES {
		return nil, SETTINGS_FILE_TOO_LARGE_MESSAGE
	}
	handle, openErr := os.open(path)
	if openErr != nil {
		return nil, keyBackupErrorText(.ReadFailed)
	}
	defer os.close(handle)
	data = make([]u8, int(info.size))
	if _, readErr := os.read_full(handle, data); readErr != nil && len(data) > 0 {
		// It became shorter, or cannot be read.
		delete(data)
		return nil, keyBackupErrorText(.ReadFailed)
	}
	return data, ""
}

@(private = "file")
SettingsReader :: struct {
	ignored: SettingsFileIgnored,
	refused: string, // temp-allocated: where the first value is that is not of its kind
}

@(private = "file")
SettingsObject :: struct {
	values: json.Object,
	path:   string, // "servers[2]." before its keys' names
	kind:   string, // "servers." before them in SETTINGS_FILE_LEFT_OUT
	known:  int,
}

@(private = "file")
refuse :: proc(reader: ^SettingsReader, object: ^SettingsObject, key: string) {
	if len(reader.refused) == 0 {
		reader.refused = fmt.tprintf("%s%s", object.path, key)
	}
}

@(private = "file")
take :: proc(
	reader: ^SettingsReader,
	object: ^SettingsObject,
	key: string,
	$T: typeid,
) -> (
	value: T,
	found: bool,
) {
	entry: json.Value
	entry, found = object.values[key]
	if !found {
		return
	}
	object.known += 1
	value, found = entry.(T)
	if !found {
		refuse(reader, object, key)
	}
	return
}

@(private = "file")
takeText :: proc(reader: ^SettingsReader, object: ^SettingsObject, key: string) -> string {
	value, _ := take(reader, object, key, json.String)
	return value
}

@(private = "file")
takeSwitch :: proc(reader: ^SettingsReader, object: ^SettingsObject, key: string) -> Maybe(bool) {
	if value, ok := take(reader, object, key, json.Boolean); ok {
		return value
	}
	return nil
}

@(private = "file")
takeNumber :: proc(reader: ^SettingsReader, object: ^SettingsObject, key: string) -> Maybe(f32) {
	if value, ok := take(reader, object, key, json.Float); ok {
		return f32(value)
	}
	return nil
}

@(private = "file")
takeWhole :: proc(reader: ^SettingsReader, object: ^SettingsObject, key: string) -> Maybe(int) {
	value, ok := take(reader, object, key, json.Float)
	if !ok {
		return nil
	}
	// Nothing here is counted in more than 32 bits. This also keeps the conversion defined.
	if value != math.trunc(value) || abs(value) > f64(max(u32)) {
		refuse(reader, object, key)
		return nil
	}
	return int(value)
}

// Takes a list of objects. Its length is checked against most before anything is made for it.
@(private = "file")
takeList :: proc(
	reader: ^SettingsReader,
	object: ^SettingsObject,
	key: string,
	most: int,
) -> (
	list: []SettingsObject,
) {
	values, ok := take(reader, object, key, json.Array)
	if !ok {
		return nil
	}
	if len(values) > most {
		refuse(reader, object, key)
		return nil
	}
	list = make([]SettingsObject, len(values), context.temp_allocator)
	kind := fmt.tprintf("%s%s.", object.kind, key)
	for value, index in values {
		list[index].path = fmt.tprintf("%s%s[%d].", object.path, key, index)
		list[index].kind = kind
		entry, isObject := value.(json.Object)
		if !isObject {
			refuse(reader, object, fmt.tprintf("%s[%d]", key, index))
			return nil
		}
		list[index].values = entry
	}
	return
}

// Notes the keys of object that nothing took.
@(private = "file")
noteIgnored :: proc(reader: ^SettingsReader, object: SettingsObject) {
	ignored := &reader.ignored
	ignored.unknown += len(object.values) - object.known
	for key in SETTINGS_FILE_LEFT_OUT {
		if !strings.has_prefix(key, object.kind) || key[len(object.kind):] not_in object.values {
			continue
		}
		ignored.unknown -= 1
		if !slice.contains(ignored.leftOut[:], key) {
			append(&ignored.leftOut, key)
		}
	}
}

// The settings file in data, checked. Everything is temp-allocated. problem says why data is
// refused.
settingsFileParse :: proc(
	data: []u8,
) -> (
	file: SettingsFile,
	ignored: SettingsFileIgnored,
	problem: string,
) {
	if len(data) > SETTINGS_FILE_MAX_BYTES {
		return {}, {}, SETTINGS_FILE_TOO_LARGE_MESSAGE
	}
	if !utf8.valid_string(string(data)) {
		return {}, {}, SETTINGS_FILE_NOT_ONE_MESSAGE
	}
	// Numbers stay floats: json.parse would wrap an integer that does not fit.
	value, err := json.parse(data, .JSON, false, context.temp_allocator)
	values, isObject := value.(json.Object)
	if err != nil || !isObject {
		return {}, {}, SETTINGS_FILE_NOT_ONE_MESSAGE
	}
	reader: SettingsReader
	reader.ignored.leftOut.allocator = context.temp_allocator
	root := SettingsObject {
		values = values,
	}
	file.format = takeText(&reader, &root, "format")
	if file.format != SETTINGS_FILE_FORMAT {
		return {}, {}, SETTINGS_FILE_NOT_ONE_MESSAGE
	}
	file.version = takeWhole(&reader, &root, "version").? or_else 0
	if file.version > SETTINGS_FILE_VERSION {
		return {}, {}, SETTINGS_FILE_NEWER_MESSAGE
	}
	if file.version < 1 {
		return {}, {}, SETTINGS_FILE_NOT_ONE_MESSAGE
	}

	file.display_name = takeText(&reader, &root, "display_name")
	file.voice_mode = takeText(&reader, &root, "voice_mode")
	file.voice_ptt_key = takeText(&reader, &root, "voice_ptt_key")
	file.voice_ptt_global = takeSwitch(&reader, &root, "voice_ptt_global")
	file.voice_vad_threshold_db = takeNumber(&reader, &root, "voice_vad_threshold_db")
	file.voice_input_gain = takeNumber(&reader, &root, "voice_input_gain")
	file.voice_output_volume = takeNumber(&reader, &root, "voice_output_volume")
	file.voice_bitrate = takeWhole(&reader, &root, "voice_bitrate")
	file.voice_noise_suppression = takeSwitch(&reader, &root, "voice_noise_suppression")
	file.voice_echo_cancellation = takeSwitch(&reader, &root, "voice_echo_cancellation")
	file.video_screen_resolution = takeText(&reader, &root, "video_screen_resolution")
	file.video_screen_fps = takeWhole(&reader, &root, "video_screen_fps")
	file.video_camera_resolution = takeText(&reader, &root, "video_camera_resolution")
	file.video_camera_fps = takeWhole(&reader, &root, "video_camera_fps")
	file.video_receive_cameras = takeSwitch(&reader, &root, "video_receive_cameras")
	file.video_picture_in_picture = takeSwitch(&reader, &root, "video_picture_in_picture")

	servers := takeList(&reader, &root, "servers", SETTINGS_FILE_SERVERS_MAX)
	noteIgnored(&reader, root)
	file.servers = make([]SettingsFileServer, len(servers), context.temp_allocator)
	for &object, index in servers {
		file.servers[index] = {
			host                     = takeText(&reader, &object, "host"),
			port                     = takeWhole(&reader, &object, "port").? or_else 0,
			pinned_server_public_key = takeText(&reader, &object, "pinned_server_public_key"),
			name                     = takeText(&reader, &object, "name"),
			short_name               = takeText(&reader, &object, "short_name"),
			display_name             = takeText(&reader, &object, "display_name"),
		}
		users := takeList(&reader, &object, "user_voice", SERVER_USER_VOICE_MAX_ENTRIES)
		voices := make([]SettingsFileUserVoice, len(users), context.temp_allocator)
		for &user, userIndex in users {
			voices[userIndex] = {
				user_id       = takeWhole(&reader, &user, "user_id").? or_else 0,
				volume        = takeNumber(&reader, &user, "volume"),
				muted         = takeSwitch(&reader, &user, "muted"),
				screen_volume = takeNumber(&reader, &user, "screen_volume"),
				screen_muted  = takeSwitch(&reader, &user, "screen_muted"),
			}
			noteIgnored(&reader, user)
		}
		file.servers[index].user_voice = voices
		noteIgnored(&reader, object)
	}

	what, ok := reader.refused, len(reader.refused) == 0
	if ok {
		what, ok = settingsFileCheck(file)
	}
	if !ok {
		return {}, {}, fmt.tprintf(
			"This settings file cannot be imported: HayChat does not accept %s in it.",
			what,
		)
	}
	return file, reader.ignored, ""
}

// The voice settings file asks for: base with what the file has. Strings borrow from both.
@(private = "file")
settingsFileVoice :: proc(file: SettingsFile, base: VoiceSettings) -> VoiceSettings {
	voice := base
	if len(file.voice_mode) > 0 {
		voice.mode = voiceModeFromConfigValue(file.voice_mode)
	}
	if len(file.voice_ptt_key) > 0 {
		voice.pttKey = file.voice_ptt_key
	}
	voice.pttGlobal = file.voice_ptt_global.? or_else voice.pttGlobal
	voice.vadThresholdDB = file.voice_vad_threshold_db.? or_else voice.vadThresholdDB
	voice.inputGain = file.voice_input_gain.? or_else voice.inputGain
	voice.outputVolume = file.voice_output_volume.? or_else voice.outputVolume
	voice.bitrate = file.voice_bitrate.? or_else voice.bitrate
	voice.noiseSuppression = file.voice_noise_suppression.? or_else voice.noiseSuppression
	voice.echoCancellation = file.voice_echo_cancellation.? or_else voice.echoCancellation
	return voice
}

// Whether every value of file is one its setting has, by the checks the settings themselves use:
// a value they would replace or clamp is not. what (temp-allocated) names the first that is not.
// Both sides ask, so no export makes a file that no import takes.
settingsFileCheck :: proc(file: SettingsFile) -> (what: string, ok: bool) {
	wanted := settingsFileVoice(file, VOICE_DEFAULT_SETTINGS)
	valid := voiceSettingsValidate(wanted)
	switch {
	case len(file.voice_mode) > 0 && voiceModeConfigValue(valid.mode) != file.voice_mode:
		return "voice_mode", false
	case valid.pttKey != wanted.pttKey || common.nameHasHiddenCharacters(wanted.pttKey):
		return "voice_ptt_key", false
	case valid.vadThresholdDB != wanted.vadThresholdDB:
		return "voice_vad_threshold_db", false
	case valid.inputGain != wanted.inputGain:
		return "voice_input_gain", false
	case valid.outputVolume != wanted.outputVolume:
		return "voice_output_volume", false
	case valid.bitrate != wanted.bitrate:
		return "voice_bitrate", false
	}
	if len(file.video_screen_resolution) > 0 {
		if _, known := videoScreenResolutionParse(file.video_screen_resolution); !known {
			return "video_screen_resolution", false
		}
	}
	if fps, has := file.video_screen_fps.?; has && !videoScreenFpsIsValid(fps) {
		return "video_screen_fps", false
	}
	if len(file.video_camera_resolution) > 0 {
		if _, known := videoCameraResolutionFromConfigValue(file.video_camera_resolution);
		   !known {
			return "video_camera_resolution", false
		}
	}
	if fps, has := file.video_camera_fps.?; has && videoCameraFPSClamp(fps) != fps {
		return "video_camera_fps", false
	}
	return settingsFileCheckServers(file)
}

@(private = "file")
SETTINGS_FILE_UNCLEAR_NAME ::
	" (it has a space at an end, two in a row, or characters that do not show)"

// Whether a name shows what it is. An empty one is a key that is not there.
@(private = "file")
settingsFileNameIsClear :: proc(name: string) -> bool {
	return common.nameIsClear(name)
}

@(private = "file")
settingsFileCheckServers :: proc(file: SettingsFile) -> (what: string, ok: bool) {
	if len(file.servers) > SETTINGS_FILE_SERVERS_MAX {
		return fmt.tprintf("more than %d servers", SETTINGS_FILE_SERVERS_MAX), false
	}
	if !settingsFileNameIsClear(file.display_name) {
		return "your display name" + SETTINGS_FILE_UNCLEAR_NAME, false
	}
	names := KeyBackupContents {
		displayName = file.display_name,
		servers     = make([dynamic]KeyBackupServer, 0, len(file.servers), context.temp_allocator),
	}
	for server in file.servers {
		append(
			&names.servers,
			KeyBackupServer {
				name = server.name,
				shortName = server.short_name,
				host = server.host,
				port = i32(clamp(server.port, 0, 65536)),
				displayName = server.display_name,
			},
		)
	}
	if what, ok = keyBackupCheckNames(&names); !ok {
		if len(what) > SETTINGS_FILE_REFUSED_TEXT_MAX_BYTES {
			cut := ui.textCut(what, SETTINGS_FILE_REFUSED_TEXT_MAX_BYTES)
			what = fmt.tprintf("%s…", cut)
		}
		return
	}

	for server, index in file.servers {
		called := keyBackupServerAddress(names.servers[index])
		// The lengths of the labels, which a key backup leaves alone.
		if _, problem := validateServerSettings(
			server.display_name,
			server.name,
			server.short_name,
			server.host,
			"",
		); len(problem) > 0 {
			reason := strings.trim_right(problem, ".")
			return fmt.tprintf("the names of the server %s (%s)", called, reason), false
		}
		for name in ([]string{server.display_name, server.name, server.short_name}) {
			if !settingsFileNameIsClear(name) {
				unclear :: "a name of the server %s" + SETTINGS_FILE_UNCLEAR_NAME
				return fmt.tprintf(unclear, called), false
			}
		}
		if len(server.pinned_server_public_key) > 0 {
			if _, valid := common.identityPublicKeyFromHex(server.pinned_server_public_key);
			   !valid {
				return fmt.tprintf("the saved key of the server %s", called), false
			}
		}
		for earlier in file.servers[:index] {
			if earlier.port == server.port && strings.equal_fold(earlier.host, server.host) {
				return fmt.tprintf("the server %s twice", called), false
			}
		}
		for user, userIndex in server.user_voice {
			volume := user.volume.? or_else 1
			if user.user_id < 1 ||
			   user.user_id > int(max(u32)) ||
			   serverUserVoiceVolume({volume = volume}) != volume {
				return fmt.tprintf(
					"servers[%d].user_voice[%d] (user %d, volume %v)",
					index,
					userIndex,
					user.user_id,
					volume,
				), false
			}
			if loud := user.screen_volume.? or_else 1;
			   serverUserScreenVolume({screen_volume = loud}) != loud {
				return fmt.tprintf(
					"servers[%d].user_voice[%d] (user %d, screen volume %v)",
					index,
					userIndex,
					user.user_id,
					loud,
				), false
			}
			for earlier in server.user_voice[:userIndex] {
				if earlier.user_id == user.user_id {
					return fmt.tprintf("user %d of the server %s twice", user.user_id, called),
						false
				}
			}
		}
	}
	return "", true
}

// ── Import ───────────────────────────────────────────────────────

@(private = "file")
note :: proc(summary: ^SettingsFileSummary, section: SettingsFileSection, line: string) {
	append(&summary[section], strings.clone(line))
}

@(private = "file")
noteChange :: proc(
	summary: ^SettingsFileSummary,
	section: SettingsFileSection,
	what, next, now: string,
) {
	note(summary, section, fmt.tprintf("%s: %s (now %s)", what, next, now))
}

@(private = "file")
noteSwitch :: proc(summary: ^SettingsFileSummary, what: string, next, now: bool) {
	if next != now {
		noteChange(summary, .Changes, what, next ? "on" : "off", now ? "on" : "off")
	}
}

@(private = "file")
noteNumber :: proc(summary: ^SettingsFileSummary, what: string, next, now: int, unit: string) {
	if next != now {
		noteChange(
			summary,
			.Changes,
			what,
			fmt.tprintf("%d %s", next, unit),
			fmt.tprintf("%d %s", now, unit),
		)
	}
}

// Puts file, which settingsFileParse has checked, into config, and says what that changes. With
// a problem (temp-allocated) config must be thrown away, so it is always tried on a copy first.
// state, which may be nil, knows the names of the people on the servers.
settingsFileApply :: proc(
	config: ^Config,
	file: SettingsFile,
	ignored: SettingsFileIgnored,
	options: SettingsFileOptions,
	state: ^State = nil,
) -> (
	summary: SettingsFileSummary,
	problem: string,
) {
	settingsFileApplyPreferences(config, file, &summary)
	if len(file.display_name) > 0 && file.display_name != config.display_name {
		next := common.quoteName(file.display_name)
		now := len(config.display_name) > 0 ? common.quoteName(config.display_name) : "none"
		noteChange(&summary, .Names, "Your name", next, now)
		if .TakeNames in options {
			delete(config.display_name)
			config.display_name = strings.clone(file.display_name)
		}
	}
	matches := settingsFileMatch(config^, file)
	for &entry, index in file.servers {
		match := matches[index]
		switch {
		case match.server >= 0:
			server := &config.servers[match.server]
			problem = settingsFileApplyServer(server, &entry, options, state, &summary)
			if len(problem) > 0 {
				SettingsFileSummary_deinit(&summary)
				return
			}
		case len(match.skipped) > 0:
			note(&summary, .Skipped, match.skipped)
		case:
			settingsFileAddServer(config, &entry, options, &summary)
		}
	}
	for key in ignored.leftOut {
		line := fmt.tprintf("%s: HayChat does not take this setting from a file", key)
		note(&summary, .Skipped, line)
	}
	if ignored.unknown > 0 {
		what :=
			ignored.unknown == 1 ? "One setting" : fmt.tprintf("%d settings", ignored.unknown)
		note(&summary, .Skipped, fmt.tprintf("%s that this version of HayChat does not have", what))
	}
	return
}

@(private = "file")
settingsFileApplyPreferences :: proc(
	config: ^Config,
	file: SettingsFile,
	summary: ^SettingsFileSummary,
) {
	now := Config_voiceSettings(config^)
	voice := settingsFileVoice(file, now)
	if voice.mode != now.mode {
		names := [VoiceGateMode]string {
			.VoiceActivity = "voice activity",
			.PushToTalk    = "push-to-talk",
		}
		noteChange(summary, .Changes, "Voice mode", names[voice.mode], names[now.mode])
	}
	if voice.pttKey != now.pttKey {
		next, before := common.quoteName(voice.pttKey), common.quoteName(now.pttKey)
		noteChange(summary, .Changes, "Push-to-talk key", next, before)
	}
	noteSwitch(summary, "Push-to-talk in other windows", voice.pttGlobal, now.pttGlobal)
	if voice.vadThresholdDB != now.vadThresholdDB {
		noteChange(
			summary,
			.Changes,
			"Voice activity threshold",
			// As Settings → Voice shows it.
			fmt.tprintf("%d dBFS", int(voice.vadThresholdDB)),
			fmt.tprintf("%d dBFS", int(now.vadThresholdDB)),
		)
	}
	if voice.inputGain != now.inputGain {
		next, before := voicePercentText(voice.inputGain), voicePercentText(now.inputGain)
		noteChange(summary, .Changes, "Input gain", next, before)
	}
	if voice.outputVolume != now.outputVolume {
		next, before := voicePercentText(voice.outputVolume), voicePercentText(now.outputVolume)
		noteChange(summary, .Changes, "Output volume", next, before)
	}
	noteNumber(summary, "Voice bitrate", voice.bitrate, now.bitrate, "bit/s")
	noteSwitch(summary, "Noise suppression", voice.noiseSuppression, now.noiseSuppression)
	noteSwitch(summary, "Echo cancellation", voice.echoCancellation, now.echoCancellation)
	Config_setVoiceSettings(config, voice)

	screenNow := Config_videoScreenSettings(config^)
	screen := screenNow
	if resolution, ok := videoScreenResolutionParse(file.video_screen_resolution); ok {
		screen.resolution = resolution
	}
	screen.fps = file.video_screen_fps.? or_else screen.fps
	if screen.resolution != screenNow.resolution {
		next := videoScreenResolutionName(screen.resolution)
		before := videoScreenResolutionName(screenNow.resolution)
		noteChange(summary, .Changes, "Screen sharing resolution", next, before)
	}
	noteNumber(summary, "Screen sharing frame rate", screen.fps, screenNow.fps, "fps")
	Config_setVideoScreenSettings(config, screen)

	cameraNow := Config_videoCameraSettings(config^)
	camera := cameraNow
	if resolution, ok := videoCameraResolutionFromConfigValue(file.video_camera_resolution); ok {
		camera.resolution = resolution
	}
	camera.fps = file.video_camera_fps.? or_else camera.fps
	if camera.resolution != cameraNow.resolution {
		next := VIDEO_CAMERA_RESOLUTION_VALUES[camera.resolution]
		before := VIDEO_CAMERA_RESOLUTION_VALUES[cameraNow.resolution]
		noteChange(summary, .Changes, "Camera resolution", next, before)
	}
	noteNumber(summary, "Camera frame rate", camera.fps, cameraNow.fps, "fps")
	Config_setVideoCameraSettings(config, camera)

	receiveNow := Config_videoReceiveCameras(config^)
	receive := file.video_receive_cameras.? or_else receiveNow
	noteSwitch(summary, "Show cameras automatically", receive, receiveNow)
	Config_setVideoReceiveCameras(config, receive)

	pipNow := Config_videoPip(config^)
	pip := file.video_picture_in_picture.? or_else pipNow
	noteSwitch(summary, "Small picture of the call", pip, pipNow)
	Config_setVideoPip(config, pip)
}

// Which server of the profile an entry of the file is about: an index into config.servers, else
// -1, with the reason (temp-allocated) when it cannot be added to the list either.
@(private = "file")
SettingsFileMatch :: struct {
	server:  int,
	skipped: string,
}

// A server is its key, never its address: account 7 of another server is somebody else. Only
// when neither side has a key, because neither ever connected, the address decides. A server of
// the profile belongs to at most one entry, the one with the same address first.
@(private = "file")
settingsFileMatch :: proc(config: Config, file: SettingsFile) -> (matches: []SettingsFileMatch) {
	Pass :: enum {
		KeyAndAddress,
		Key,
		Address,
	}
	sameAddress :: proc(server: Server, entry: SettingsFileServer) -> bool {
		return int(server.port) == entry.port && strings.equal_fold(server.host, entry.host)
	}
	sameKey :: proc(server: Server, entry: SettingsFileServer) -> bool {
		a, aOK := common.identityPublicKeyFromHex(server.pinned_server_public_key)
		b, bOK := common.identityPublicKeyFromHex(entry.pinned_server_public_key)
		return aOK && bOK && a == b
	}

	matches = make([]SettingsFileMatch, len(file.servers), context.temp_allocator)
	for &match in matches {
		match.server = -1
	}
	used := make([]bool, len(config.servers), context.temp_allocator)
	for pass in Pass {
		for entry, index in file.servers {
			for server, serverIndex in config.servers {
				if matches[index].server >= 0 || used[serverIndex] {
					continue
				}
				same := false
				switch pass {
				case .KeyAndAddress:
					same = sameKey(server, entry) && sameAddress(server, entry)
				case .Key:
					same = sameKey(server, entry)
				case .Address:
					same =
						len(server.pinned_server_public_key) == 0 &&
						len(entry.pinned_server_public_key) == 0 &&
						sameAddress(server, entry)
				}
				if same {
					matches[index].server = serverIndex
					used[serverIndex] = true
				}
			}
		}
	}
	for entry, index in file.servers {
		if matches[index].server >= 0 {
			continue
		}
		for server in config.servers {
			if !sameAddress(server, entry) {
				continue
			}
			reason := "the file has another key for this address, so it may be another server"
			switch {
			case len(server.pinned_server_public_key) == 0:
				reason = "this profile has no key of it yet. Connect to it once, then import again"
			case len(entry.pinned_server_public_key) == 0:
				reason = "the file has no key of it, so it may be another server"
			}
			called := settingsFileServerText(server)
			matches[index].skipped = fmt.tprintf("%s: %s", called, reason)
		}
	}
	return
}

// `"Home" (chat.example.com)`, or the address alone while that is the label. Temp-allocated.
@(private = "file")
settingsFileServerText :: proc(server: Server) -> string {
	address := keyBackupServerAddress({host = server.host, port = server.port})
	if server.name == address || len(server.name) == 0 {
		return address
	}
	return fmt.tprintf("%s (%s)", common.quoteName(server.name), address)
}

// `"bob"`, or "user 7" when state does not know the account, because the server was not
// connected since the client started. Temp-allocated.
@(private = "file")
settingsFilePerson :: proc(state: ^State, serverID, userID: int) -> string {
	if state != nil {
		user, _ := State_directoryUser(state, serverID, userID)
		if len(user.nickname) > 0 {
			return common.quoteName(user.nickname)
		}
	}
	return fmt.tprintf("user %d", userID)
}

// Sets a label, or a name on one server, unless the file has none.
@(private = "file")
settingsFileSetText :: proc(field: ^string, value: string) {
	if len(value) > 0 && field^ != value {
		delete(field^)
		field^ = strings.clone(value)
	}
}

@(private = "file")
settingsFileApplyServer :: proc(
	server: ^Server,
	entry: ^SettingsFileServer,
	options: SettingsFileOptions,
	state: ^State,
	summary: ^SettingsFileSummary,
) -> (
	problem: string,
) {
	called := settingsFileServerText(server^)
	if int(server.port) != entry.port || !strings.equal_fold(server.host, entry.host) {
		other := keyBackupServerAddress({host = entry.host, port = i32(entry.port)})
		line := fmt.tprintf("%s: the file has it at %s. Its address here stays", called, other)
		note(summary, .Skipped, line)
	}
	if len(entry.name) > 0 && entry.name != server.name {
		what := fmt.tprintf("%s: label", called)
		next, now := common.quoteName(entry.name), common.quoteName(server.name)
		noteChange(summary, .Changes, what, next, now)
	}
	automatic := server.short_name == getShortServerName(server.name, context.temp_allocator)
	settingsFileSetText(&server.name, entry.name)
	short := entry.short_name
	if len(short) == 0 && automatic {
		// It follows the label, as in Server settings.
		short = getShortServerName(server.name, context.temp_allocator)
	} else if len(short) > 0 && short != server.short_name {
		what := fmt.tprintf("%s: short label", called)
		next, now := common.quoteName(short), common.quoteName(server.short_name)
		noteChange(summary, .Changes, what, next, now)
	}
	settingsFileSetText(&server.short_name, short)
	if len(entry.display_name) > 0 && entry.display_name != server.display_name {
		next, now := common.quoteName(entry.display_name), "the same as everywhere"
		if len(server.display_name) > 0 {
			now = common.quoteName(server.display_name)
		}
		what := fmt.tprintf("Your name on %s", called)
		noteChange(summary, .Names, what, next, now)
		if .TakeNames in options {
			settingsFileSetText(&server.display_name, entry.display_name)
		}
	}

	Change :: enum {
		Mutes,
		Unmutes,
		Volume,
		ScreenMutes,
		ScreenUnmutes,
		ScreenVolume,
	}
	people: [Change][dynamic]string
	for &list in people {
		list.allocator = context.temp_allocator
	}
	for user in entry.user_voice {
		volumeNow, mutedNow := Server_userVoice(server^, user.user_id)
		volume, mute := user.volume.? or_else volumeNow, user.muted.? or_else mutedNow
		person := settingsFilePerson(state, server.id, user.user_id)
		if mute != mutedNow {
			append(&people[mute ? .Mutes : .Unmutes], person)
		}
		if volume != volumeNow {
			append(&people[.Volume], person)
		}
		loudNow, silentNow := Server_userScreen(server^, user.user_id)
		loud, silent := user.screen_volume.? or_else loudNow, user.screen_muted.? or_else silentNow
		if silent != silentNow {
			append(&people[silent ? .ScreenMutes : .ScreenUnmutes], person)
		}
		if loud != loudNow {
			append(&people[.ScreenVolume], person)
		}
		if !Server_setUserVoice(server, user.user_id, volume, mute) ||
		   !Server_setUserScreen(server, user.user_id, loud, silent) {
			return fmt.tprintf(
				"This settings file cannot be imported: on %s, more than %d people would have a " +
				"volume of their own or be muted.",
				called,
				SERVER_USER_VOICE_MAX_ENTRIES,
			)
		}
	}
	does := [Change]string {
		.Mutes         = "mutes",
		.Unmutes       = "unmutes",
		.Volume        = "changes the volume of",
		.ScreenMutes   = "turns off the sound of the shared screens of",
		.ScreenUnmutes = "turns on the sound of the shared screens of",
		.ScreenVolume  = "changes the volume of the shared screens of",
	}
	for list, change in people {
		if len(list) > 0 {
			named := list[:min(len(list), SETTINGS_FILE_PEOPLE_NAMED_MAX)]
			names := strings.join(named, ", ", context.temp_allocator)
			if others := len(list) - len(named); others > 0 {
				names = fmt.tprintf("%s and %d more", names, others)
			}
			note(summary, .Changes, fmt.tprintf("%s: %s %s", called, does[change], names))
		}
	}
	return ""
}

// The line of a server that would be new has its address first and spelled out, as HayChat would
// connect to it, and the key it would be pinned to: whoever made the file chose all of it. The
// name is last, so that whatever it says comes after what HayChat says.
@(private = "file")
settingsFileAddServer :: proc(
	config: ^Config,
	entry: ^SettingsFileServer,
	options: SettingsFileOptions,
	summary: ^SettingsFileSummary,
) {
	server := Server {
		host = entry.host,
		port = i32(entry.port),
	}
	address := settingsFileServerText(server)
	line := fmt.tprintf("%s, no key: HayChat trusts the first one it sees", address)
	fingerprint := ""
	key, pinned := common.identityPublicKeyFromHex(entry.pinned_server_public_key)
	if pinned {
		fingerprint = common.fingerprintToHex(common.fingerprintIdentityPublicKey(key))
		line = fmt.tprintf("%s, key fingerprint %s", address, fingerprint)
	}
	defer delete(fingerprint)
	if count := len(entry.user_voice); count > 0 {
		people := count == 1 ? "1 person" : fmt.tprintf("%d people", count)
		line = fmt.tprintf("%s, with the volume or mute of %s", line, people)
	}
	if len(entry.name) > 0 {
		line = fmt.tprintf("%s, named %s", line, common.quoteName(entry.name))
	}
	note(summary, .NewServers, line)
	if len(entry.display_name) > 0 {
		name := common.quoteName(entry.display_name)
		note(summary, .Names, fmt.tprintf("Your name on %s: %s", address, name))
	}
	if .AddServers not_in options {
		return
	}

	server.host = strings.clone(entry.host)
	server.id = 1
	for existing in config.servers {
		server.id = max(server.id, existing.id + 1)
	}
	if len(entry.name) > 0 {
		server.name = strings.clone(entry.name)
	} else {
		server.name = serverLabel(server.host, server.port)
	}
	if len(entry.short_name) > 0 {
		server.short_name = strings.clone(entry.short_name)
	} else {
		server.short_name = getShortServerName(server.name)
	}
	if .TakeNames in options {
		server.display_name = strings.clone(entry.display_name)
	}
	if pinned {
		// Written as HayChat writes it, whatever the letters' case in the file.
		publicKey := common.identityPublicKeyToHex(key)
		defer delete(publicKey)
		Server_setPins(&server, publicKey, fingerprint)
	}
	for user in entry.user_voice {
		// At most SERVER_USER_VOICE_MAX_ENTRIES of them, so there is room.
		volume, mute := user.volume.? or_else 1, user.muted.? or_else false
		_ = Server_setUserVoice(&server, user.user_id, volume, mute)
		loud, silent := user.screen_volume.? or_else 1, user.screen_muted.? or_else false
		_ = Server_setUserScreen(&server, user.user_id, loud, silent)
	}
	append(&config.servers, server)
}
