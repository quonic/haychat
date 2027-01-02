package repo_lint

// The rules as data. Each row's `use` is what the finding tells whoever broke it, so say there what
// to do instead, and why if that is not plain.

ROOT_DIRECTORIES := [?]string {
	"assets",
	"client",
	"common",
	"deploy",
	"dev",
	"docs",
	"link-opener",
	"picture-decoder",
	"server",
	".forgejo",
	".github",
}
ROOT_FILES := [?]string {
	"AGENTS.md",
	"CONTRIBUTING.md",
	"README.md",
	"SECURITY.md",
	"THIRD_PARTY_NOTICES.md",
	"check.sh",
	"dev.sh",
	"build.sh",
	"build.ps1",
}
SOURCE_SUFFIXES := [?]string{".odin", ".md", ".sh", ".sql", ".env", ".ps1", ".lock"}

// Bindings that follow the C library they are for, not this project's style.
BINDING_DIRECTORIES := [?]string{"client/dbus", "server/pg"}

// Only the procedures (or whole files) in `only` may name this. `name` is as it is written in the
// code, with its package: "ENet.peer_send". Tests may name anything. An empty `only` forbids it.
Chokepoint :: struct {
	name: string,
	// Procedures of the package that `below` names, or files ("client/ui/text_edit.odin").
	only: []string,
	// The directories the rule is for, with those below them; empty: all.
	below: []string,
	use:  string,
}

CHOKEPOINTS := [?]Chokepoint {
	{
		name = "ENet.peer_send",
		only = {
			"common/enetdatagram/enetdatagram.odin",
			"ClientServerTransport_sendENetPacket",
			"handleNetworkSendData",
			"handleNetworkBroadcast",
		},
		use = "send control through ClientServerTransport_sendReliable or a NetworkSend, and voice " +
		"and video through enetdatagram.send: ENet's throttle drops them otherwise (#335)",
	},
	{
		name = "ENet.host_flush",
		only = {"server/network.odin"},
		below = {"server"},
		use = "the network loop flushes once after it drained its queue; a flush for each send " +
		"slows every fan-out",
	},
	{
		name = "historyRequestBridge",
		only = {"State_requestRoomHistory", "State_requestDirectHistory"},
		use = "ask through State_requestRoomHistory or State_requestDirectHistory: they tell the " +
		"message cache which page was asked for, or it hides messages",
	},
	{
		name = "pg.error_message",
		only = {
			"server/database.odin",
			"server/database_connection.odin",
			"server/database_migrations.odin",
			"server/database_notifications.odin",
		},
		use = "answer with databaseConnectionError: libpq's text can hold the refused row, with " +
		"message texts and keys",
	},
	{
		name = "pg.result_error_message",
		only = {
			"databaseResultErrorText",
			"server/database.odin",
			"server/database_migrations.odin",
			"server/database_notifications.odin",
		},
		use = "answer with databaseResultError and log databaseResultErrorText: libpq's text can " +
		"hold the refused row, with message texts and keys",
	},
	{
		name = "pg.connectdb",
		only = {"server/database.odin", "server/database_notifications.odin"},
		use = "the worker's connection takes the server lock before any statement (#74); open it " +
		"with databaseOpenConnection",
	},
	{
		name = "utf8.decode_grapheme_iterator_make",
		only = {"client/ui/text_edit.odin", "client/bidi/bidi.odin", "client/main.odin"},
		below = {"client"},
		use = "go through a text with graphemeEnd, nextGraphemeBoundary or prevGraphemeBoundary " +
		"(client/ui/text_edit.odin): the iterator splits a flag after a newline",
	},
	{
		name = "VideoRelay__addCache",
		only = {"server/video_relay.odin"},
		use = "the limit on all caches is counted there",
	},
	{
		name = "linux.wait4",
		only = {
			"client/picturehost/process_linux_amd64.odin",
			"client/dbusload/silentbus/leftovers_linux.odin",
		},
		below = {"client"},
		use = "waiting for any child would collect a picture decoder, and its process ID could " +
		"then belong to a stranger that gets killed (client/picturehost)",
	},
	{
		name = "posix.waitpid",
		below = {"client"},
		use = "waiting for any child would collect a picture decoder, and its process ID could " +
		"then belong to a stranger that gets killed (client/picturehost)",
	},
	{
		name = "posix.wait",
		below = {"client"},
		use = "waiting for any child would collect a picture decoder, and its process ID could " +
		"then belong to a stranger that gets killed (client/picturehost)",
	},
	{
		name = "SDL.OpenAudioDevice",
		only = {"client/voice_devices.odin"},
		use = "voiceSDLOpenCapture and the output there know listen-only and devices that went",
	},
	{
		name = "SDL.OpenAudioDeviceStream",
		only = {"client/voice_devices.odin"},
		use = "voiceSDLOpenCapture and the output there know listen-only and devices that went",
	},
	{
		name = "SDL.HINT_AUDIO_DEVICE_SAMPLE_FRAMES",
		use = "with 480 frames SDL's PipeWire capture lost half its samples (docs/voice-manual-test.md)",
	},
	{
		name = "SDL.OpenURL",
		use = "the client never hands a file or link from a message to another program (D19)",
	},
	{
		name = "dbus.connection_send_with_reply_and_block",
		use = "a bus that never answers would hang the client (#368); ask through dbusload.DBusClient",
	},
	{
		name = "dbus.bus_get",
		use = "the shared connection ends the process when the bus goes; use dbusload.DBusClient",
	},
	{
		name = "json.unmarshal",
		only = {"client/config_error.odin", "client/keystore.odin"},
		below = {"client"},
		use = "it takes null, quoted numbers and unknown keys without a word; a file from somebody " +
		"else is read by hand like client/settings_file.odin",
	},
	{
		name = "os.write_entire_file",
		only = {
			"client/video_camera_probe.odin",
			"client/video_capture_check.odin",
			"client/saved_file_mark.odin",
			"client/systemfont/testfont/testfont.odin",
		},
		below = {"client"},
		use = "write through writeFileAtomically (client/atomic_file.odin): a power cut leaves the " +
		"old file whole, and the mode is 0600",
	},
}

// What a package may import of this repository (core, base and vendor are free). A package that is
// not named may import what it likes. "no HayChat types" in a package's comment means a row here.
ImportRule :: struct {
	directory: string,
	may:       []string,
	why:       string,
}

IMPORT_RULES := [?]ImportRule {
	{"client/bidi", {}, "it is the Unicode algorithm and knows nothing of HayChat"},
	{"client/flash", {}, "it counts flashes and knows nothing of HayChat"},
	{"client/picture", {}, "the locked-down decoder links it"},
	{"client/opus", {}, "a binding knows nothing of HayChat"},
	{"client/rnnoise", {}, "a binding knows nothing of HayChat"},
	{"client/vpx", {}, "a binding knows nothing of HayChat"},
	{"client/webrtcapm", {}, "a binding knows nothing of HayChat"},
	{"client/toneanalysis", {}, "dev/tools/voice-check links it"},
	{
		"client/systemfont",
		{"client/systemfont/testfont", "client/testhost"},
		"it knows nothing of HayChat",
	},
	{"client/motion", {"client/dbusload", "client/testhost"}, "it knows nothing of HayChat"},
	{
		"client/hotkey",
		{"client/dbusload", "client/dbusload/silentbus", "client/testhost"},
		"it knows nothing of HayChat",
	},
	{
		"client/screencast",
		{
			"client/dbusload",
			"client/dbusload/silentbus",
			"client/screencast/monitormock",
			"client/screencast/portalmock",
			"client/testhost",
		},
		"it knows nothing of HayChat",
	},
	{
		"client/ui",
		{
			"client/bidi",
			"client/systemfont",
			"client/systemfont/testfont",
			"client/testhost",
			"common",
		},
		"the toolkit draws; what it draws is the client's",
	},
	{"common", {}, "the server and the client share it, so it can depend on neither"},
	{"common/enetdatagram", {}, "the server and the client share it, so it can depend on neither"},
	{"server", {"common", "common/enetdatagram", "server/pg"}, "it links nothing of the client"},
	{"server/pg", {}, "it is libpq's binding"},
	{
		"picture-decoder",
		{"client/picture", "picture-decoder/attempts"},
		"whatever it links can be attacked with a picture",
	},
}

// A package that links one of these can reach the desktop, the sound or the session bus of the
// computer it runs on, so its tests import TEST_HOST_DIRECTORY, which takes them out of reach.
HOST_IMPORTS := [?]string{"vendor:sdl3\"", "dbusload\""}
TEST_HOST_DIRECTORY :: "client/testhost"

// Of `common` the toolkit takes these names only: plain procedures on text.
UI_COMMON_NAMES := [?]string{"textCleaned", "textWithoutIsolates"}

// Imports that only some packages may have: the collection's path and who.
VENDOR_RULES := [?]struct {
	path: string,
	only: []string,
	why:  string,
} {
	{
		"vendor:ENet",
		{"client", "common/enetdatagram", "dev/tools/many-peers", "server"},
		"nothing else links ENet; common is also in programs without a network",
	},
}

// SQL that changes who an account is or what it may do is logged in the same statement, or a
// crash or a lost connection leaves an action nobody can see. The words are searched in the
// constant and in the DATABASE_ constants it is made of.
LOGGED_SQL := [?]string {
	"UPDATE users SET",
	"INSERT INTO user_server_roles",
	"DELETE FROM user_server_roles",
	"INSERT INTO server_roles",
	"UPDATE server_roles",
	"DELETE FROM server_roles",
}
LOGGED_SQL_NEEDS :: "INSERT INTO moderation_log"

// The schema's history, which holds no actions, and one action of several statements, whose
// transaction begins with its one entry (testReplaceAccountErrorsChangeNothingAgainstPostgreSQL).
LOGGED_SQL_EXCEPT := [?]string {
	"server/database_migrations.odin",
	"server/database_replace_account.odin",
}

LINE_WIDTH_MAX :: 100
TAB_WIDTH :: 4

// What every session of a coding agent reads before it does anything. A rule that a check can
// hold belongs in one, and a description beside the code it describes; docs/agent-text.md has the
// measurement behind the number.
AGENT_TEXT_MAX_BYTES :: 1024
AGENT_TEXT_FILES := [?]string{"AGENTS.md", "CLAUDE.md", "client/AGENTS.md", "server/AGENTS.md"}
