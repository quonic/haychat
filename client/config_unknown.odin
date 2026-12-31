package client

import "../common"
import "core:encoding/json"
import "core:fmt"
import "core:mem"
import "core:reflect"
import "core:slice"
import "core:strconv"
import "core:strings"

// The entries of config.json that this version does not know (#307): a newer HayChat wrote them, or
// somebody mistyped a name. An older client that dropped them at its next save would lose what is
// nowhere else, a key maybe, and "server" for "servers" would cost every server with its pinned
// key. So they are kept as the text they are in the file (Config.unknown and Server.unknown) and
// written back into the same object, after the entries this version writes. Nothing else looks at
// them, and as they can be secrets they are wiped, and only their names go to the log.
//
// Those in an entry of servers[].user_voice are not kept.

// The version of config.json this client writes. A client does not start on a newer one
// (ConfigErrorKind.Newer).
//
// Keeping an entry is enough while an older client does no harm by not acting on it, as with a new
// setting. A change where it does harm must raise this number:
//
// - state that has to move on, or to be used, together with something an older client still does
// - a secret of the account: an older client would leave it out of a key backup. It raises
//   KEY_BACKUP_VERSION too (key_backup.odin), because a backup carries no unknown entries. The
//   storage.key next to config.json is none: it only opens this computer's message cache, a
//   profile without one makes one, and no backup has it
// - an entry that is there already but means something else, has another type, or is gone (an older
//   client makes a new key where it finds none)
// - an entry in a server's block that belongs to the server's key and does not carry the pin it
//   belongs to: an older client keeps it when the address changes and the pin is cleared
// - an entry in user_voice that must not be lost
//
// Every save writes the number, and loadConfig saves a file with a lower one, so from the first
// start on no older client starts on the profile: that is a breaking change. A file without a
// number is from before there was one.
CONFIG_VERSION :: 2

// Entries that earlier versions wrote and no version reads any more. A save leaves them out.
@(private = "file")
CONFIG_RETIRED_NAMES := [?]string {
	"friends", // a placeholder from before there were direct messages
	"device_id", // told copies of a profile apart in voice, before each had a key of its own (#86)
}

// ── Reading ──────────────────────────────────────────────────────

// The entries of one object, or the elements of one array, in text that is JSON.
@(private = "file")
ConfigEntries :: struct {
	tokenizer: json.Tokenizer,
	named:     bool,
}

// text is an object or an array, or the entries of an object without its braces.
@(private = "file")
configEntries :: proc(text: string) -> (entries: ConfigEntries) {
	entries.tokenizer = json.make_tokenizer(text)
	inside := entries.tokenizer
	first, _ := json.get_token(&inside)
	if first.kind == .Open_Brace || first.kind == .Open_Bracket {
		entries.tokenizer = inside
	}
	entries.named = first.kind != .Open_Bracket
	return
}

// The next entry, with its value as it is in the text. ok is false after the last one, or where the
// text stops being JSON.
@(private = "file")
ConfigEntries_next :: proc(
	entries: ^ConfigEntries,
) -> (
	name: json.Token,
	value: string,
	ok: bool,
) {
	tokenizer := &entries.tokenizer
	token, _ := json.get_token(tokenizer)
	if token.kind == .Comma {
		token, _ = json.get_token(tokenizer)
	}
	if token.kind == .Close_Brace || token.kind == .Close_Bracket {
		return
	}
	if entries.named {
		colon, _ := json.get_token(tokenizer)
		if colon.kind != .Colon {
			return
		}
		name = token
		token, _ = json.get_token(tokenizer)
	}
	start := token.offset
	for depth := 0;; token, _ = json.get_token(tokenizer) {
		#partial switch token.kind {
		case .EOF, .Invalid:
			return {}, "", false
		case .Open_Brace, .Open_Bracket:
			depth += 1
		case .Close_Brace, .Close_Bracket:
			depth -= 1
		}
		if depth == 0 {
			return name, tokenizer.data[start:token.offset + len(token.text)], true
		}
	}
}

// An entry's name as the JSON reader compares it with the fields: without quotes, and with its
// escapes decoded. Any difference would keep an entry that has been read too, and the next save
// would write it twice. Borrowed, or, with escapes, in the temporary allocator.
@(private = "file")
configEntryName :: proc(token: json.Token) -> string {
	if token.kind != .String {
		return token.text // JSON5 needs no quotes
	}
	if strings.index_byte(token.text, '\\') < 0 {
		return token.text[1:len(token.text) - 1]
	}
	name, _ := json.unquote_string(token, json.DEFAULT_SPECIFICATION, context.temp_allocator)
	return name
}

// The value of object's entry with name, "" without one.
@(private = "file")
configEntryValue :: proc(object, name: string) -> string {
	entries := configEntries(object)
	for entries.named {
		token, value := ConfigEntries_next(&entries) or_break
		if configEntryName(token) == name {
			return value
		}
	}
	return ""
}

// type's name (static) for the entry of config.json that is called text, or "" when it has none.
configFieldName :: proc(type: typeid, text: string) -> string {
	for field in reflect.struct_fields_zipped(type) {
		name, _, _ := strings.partition(reflect.struct_tag_get(field.tag, "json"), ",")
		if len(name) == 0 {
			name = field.name
		}
		if name == text && name != "-" {
			return name
		}
	}
	return ""
}

// The entries of object that type has no field for, `"name":value,"name":value`. The caller frees
// them with common.wipeAndDeleteString.
@(private = "file")
configUnknownEntries :: proc(object: string, type: typeid) -> string {
	// Parts of object, so that the only copy is the result.
	parts := make([dynamic]string, context.temp_allocator)
	entries := configEntries(object)
	for {
		token, value := ConfigEntries_next(&entries) or_break
		name := configEntryName(token)
		if len(configFieldName(type, name)) > 0 ||
		   (type == Config && slice.contains(CONFIG_RETIRED_NAMES[:], name)) {
			continue
		}
		if len(parts) > 0 {
			append(&parts, ",")
		}
		append(&parts, token.text, ":", value)
	}
	return strings.concatenate(parts[:])
}

// Fills in what this version does not know of data, the file config was just read from without an
// error.
Config_keepUnknown :: proc(config: ^Config, data: []u8) {
	config.unknown = configUnknownEntries(string(data), Config)
	servers := configEntries(configEntryValue(string(data), "servers"))
	for &server in config.servers {
		_, object := ConfigEntries_next(&servers) or_break
		server.unknown = configUnknownEntries(object, Server)
	}
}

// Whether a newer HayChat wrote data, which may be damaged, or not be what this version expects:
// that is then no reason to call it damaged.
configIsNewer :: proc(data: []u8) -> bool {
	version, ok := strconv.parse_f64(configEntryValue(string(data), "config_version"))
	return ok && version > CONFIG_VERSION
}

// ── Writing ──────────────────────────────────────────────────────

// config.json's contents: config, with the entries it keeps for other versions back in their
// objects. The caller frees them with common.wipeAndDeleteBytes.
configEncode :: proc(config: Config) -> (data: []u8, err: json.Marshal_Error) {
	current := config
	current.config_version = CONFIG_VERSION
	encoded := marshalSecretJSON(current) or_return
	hasUnknown := len(config.unknown) > 0
	for server in config.servers {
		hasUnknown ||= len(server.unknown) > 0
	}
	if !hasUnknown {
		return encoded, nil
	}
	defer common.wipeAndDeleteBytes(&encoded)

	text := string(encoded)
	parts := make([dynamic]string, context.temp_allocator)
	written := 0
	// Adds what comes before the closing brace of object, a part of text, and then unknown.
	putInto :: proc(
		parts: ^[dynamic]string,
		text: string,
		written: ^int,
		object, unknown: string,
	) {
		if len(unknown) == 0 {
			return
		}
		end := mem.ptr_sub(raw_data(object), raw_data(text)) + len(object) - 1
		// With a comma, because every object has entries that are always written.
		append(parts, text[written^:end], ",", unknown)
		written^ = end
	}
	servers := configEntries(configEntryValue(text, "servers"))
	for server in config.servers {
		_, object := ConfigEntries_next(&servers) or_break
		putInto(&parts, text, &written, object, server.unknown)
	}
	putInto(&parts, text, &written, text, config.unknown)
	append(&parts, text[written:])
	return transmute([]u8)strings.concatenate(parts[:]), nil
}

// ── The log ──────────────────────────────────────────────────────

CONFIG_UNKNOWN_NAME_MAX_BYTES :: 40
CONFIG_UNKNOWN_NAMES_MAX :: 20

// The names of the entries in config that this version does not know, for the log, in the temporary
// allocator: "server, servers[0].notes", at most CONFIG_UNKNOWN_NAMES_MAX of them and then "and N
// more". "" without any. In a file that was changed by hand anything can stand where a name should,
// a key too, so one that does not look like a name is not in it.
Config_unknownNames :: proc(config: Config) -> string {
	names := make([dynamic]string, context.temp_allocator)
	more := 0
	add :: proc(names: ^[dynamic]string, more: ^int, prefix, unknown: string) {
		entries := configEntries(unknown)
		for {
			token, _ := ConfigEntries_next(&entries) or_break
			if len(names) == CONFIG_UNKNOWN_NAMES_MAX {
				more^ += 1
				continue
			}
			name := configEntryName(token)
			usual := len(name) > 0 && len(name) <= CONFIG_UNKNOWN_NAME_MAX_BYTES
			for character in transmute([]u8)name {
				switch character {
				case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '-':
				case:
					usual = false
				}
			}
			append(names, fmt.tprintf("%s%s", prefix, usual ? name : "(not a usual name)"))
		}
	}
	add(&names, &more, "", config.unknown)
	for server, index in config.servers {
		if len(server.unknown) > 0 {
			add(&names, &more, fmt.tprintf("servers[%d].", index), server.unknown)
		}
	}
	text := strings.join(names[:], ", ", context.temp_allocator)
	return more > 0 ? fmt.tprintf("%s and %d more", text, more) : text
}
