#+build linux
package dbusload

// The part of libdbus-1 the desktop portal clients use (client/hotkey's GlobalShortcuts,
// client/screencast's ScreenCast) and their tests' mock portals, loaded at runtime so a system
// without it still starts the client. client/dbus links libdbus-1 at build time instead, which
// would make it a hard dependency, so it is not used here. Like client/opus, this package has
// no HayChat types. One connection is only ever used from one thread at a time.

import "core:c"
import "core:dynlib"
import "core:fmt"

DBUS_LIBRARY :: "libdbus-1.so.3"

DBusConnection :: struct {}
DBusMessage :: struct {}

DBusError :: struct {
	name:     cstring,
	message:  cstring,
	dummy:    c.uint,
	padding1: rawptr,
}

// Layout of DBusMessageIter (dbus-message.h); only libdbus reads the fields.
DBusMessageIter :: struct {
	dummy1:  rawptr,
	dummy2:  rawptr,
	dummy3:  u32,
	dummy4:  c.int,
	dummy5:  c.int,
	dummy6:  c.int,
	dummy7:  c.int,
	dummy8:  c.int,
	dummy9:  c.int,
	dummy10: c.int,
	dummy11: c.int,
	pad1:    c.int,
	pad2:    rawptr,
	pad3:    rawptr,
}

DBUS_BUS_SESSION :: 0
DBUS_MESSAGE_TYPE_METHOD_CALL :: 1
DBUS_MESSAGE_TYPE_METHOD_RETURN :: 2
DBUS_MESSAGE_TYPE_ERROR :: 3
DBUS_MESSAGE_TYPE_SIGNAL :: 4
DBUS_NAME_FLAG_DO_NOT_QUEUE :: 4
DBUS_TIMEOUT_DEFAULT :: -1

DBusType :: enum c.int {
	Invalid    = 0,
	Byte       = 'y',
	Boolean    = 'b',
	Int32      = 'i',
	Uint32     = 'u',
	Uint64     = 't',
	String     = 's',
	ObjectPath = 'o',
	Array      = 'a',
	Variant    = 'v',
	UnixFD     = 'h',
	Struct     = 'r',
	DictEntry  = 'e',
}

// Field names are the C names without the "dbus_" prefix (dynlib.initialize_symbols). Those that
// wait for the bus without a limit are for the tests' mock services only: bus_get_private and
// bus_register (which hold a lock for the whole process meanwhile, and SDL uses the same library),
// bus_add_match with an error, connection_send_with_reply_and_block and connection_flush. A client
// uses DBusClient (client_linux.odin).
DBusSymbols :: struct {
	error_init:                         proc "c" (error: ^DBusError),
	error_free:                         proc "c" (error: ^DBusError),
	error_is_set:                       proc "c" (error: ^DBusError) -> b32,
	bus_get_private:                    proc "c" (
		type: c.int,
		error: ^DBusError,
	) -> ^DBusConnection,
	connection_open_private:            proc "c" (
		address: cstring,
		error: ^DBusError,
	) -> ^DBusConnection,
	bus_register:                       proc "c" (
		connection: ^DBusConnection,
		error: ^DBusError,
	) -> b32,
	bus_get_unique_name:                proc "c" (connection: ^DBusConnection) -> cstring,
	bus_add_match:                      proc "c" (
		connection: ^DBusConnection,
		rule: cstring,
		error: ^DBusError,
	),
	bus_request_name:                   proc "c" (
		connection: ^DBusConnection,
		name: cstring,
		flags: c.uint,
		error: ^DBusError,
	) -> c.int,
	connection_set_exit_on_disconnect:  proc "c" (connection: ^DBusConnection, exit: b32),
	connection_close:                   proc "c" (connection: ^DBusConnection),
	connection_unref:                   proc "c" (connection: ^DBusConnection),
	connection_read_write:              proc "c" (
		connection: ^DBusConnection,
		timeoutMilliseconds: c.int,
	) -> b32,
	connection_pop_message:             proc "c" (connection: ^DBusConnection) -> ^DBusMessage,
	connection_send:                    proc "c" (
		connection: ^DBusConnection,
		message: ^DBusMessage,
		serial: ^u32,
	) -> b32,
	connection_has_messages_to_send:    proc "c" (connection: ^DBusConnection) -> b32,
	connection_flush:                   proc "c" (connection: ^DBusConnection),
	connection_send_with_reply_and_block: proc "c" (
		connection: ^DBusConnection,
		message: ^DBusMessage,
		timeoutMilliseconds: c.int,
		error: ^DBusError,
	) -> ^DBusMessage,
	message_new_method_call:            proc "c" (
		destination, path, iface, method: cstring,
	) -> ^DBusMessage,
	message_new_method_return:          proc "c" (call: ^DBusMessage) -> ^DBusMessage,
	message_new_signal:                 proc "c" (path, iface, name: cstring) -> ^DBusMessage,
	message_new_error:                  proc "c" (
		replyTo: ^DBusMessage,
		name, text: cstring,
	) -> ^DBusMessage,
	message_set_destination:            proc "c" (
		message: ^DBusMessage,
		destination: cstring,
	) -> b32,
	message_ref:                        proc "c" (message: ^DBusMessage) -> ^DBusMessage,
	message_unref:                      proc "c" (message: ^DBusMessage),
	message_get_type:                   proc "c" (message: ^DBusMessage) -> c.int,
	message_get_reply_serial:           proc "c" (message: ^DBusMessage) -> u32,
	message_get_path:                   proc "c" (message: ^DBusMessage) -> cstring,
	message_get_interface:              proc "c" (message: ^DBusMessage) -> cstring,
	message_get_member:                 proc "c" (message: ^DBusMessage) -> cstring,
	message_get_sender:                 proc "c" (message: ^DBusMessage) -> cstring,
	message_iter_init:                  proc "c" (
		message: ^DBusMessage,
		iter: ^DBusMessageIter,
	) -> b32,
	message_iter_init_append:           proc "c" (message: ^DBusMessage, iter: ^DBusMessageIter),
	message_iter_append_basic:          proc "c" (
		iter: ^DBusMessageIter,
		type: DBusType,
		value: rawptr,
	) -> b32,
	message_iter_open_container:        proc "c" (
		iter: ^DBusMessageIter,
		type: DBusType,
		signature: cstring,
		sub: ^DBusMessageIter,
	) -> b32,
	message_iter_close_container:       proc "c" (
		iter: ^DBusMessageIter,
		sub: ^DBusMessageIter,
	) -> b32,
	message_iter_get_arg_type:          proc "c" (iter: ^DBusMessageIter) -> DBusType,
	message_iter_get_basic:             proc "c" (iter: ^DBusMessageIter, value: rawptr),
	message_iter_recurse:               proc "c" (iter: ^DBusMessageIter, sub: ^DBusMessageIter),
	message_iter_next:                  proc "c" (iter: ^DBusMessageIter) -> b32,
	__handle:                           dynlib.Library,
}

// Loads libdbus-1 into symbols. message gets the reason on failure.
dbusLoad :: proc(symbols: ^DBusSymbols, message: []u8) -> (int, bool) {
	_, loaded := dynlib.initialize_symbols(symbols, DBUS_LIBRARY, "dbus_")
	if loaded && dbusSymbolsComplete(symbols) {
		return 0, true
	}
	length := len(bprint(message, "%s not found (%s)", DBUS_LIBRARY, dynlib.last_error()))
	if symbols.__handle != nil {
		_ = dynlib.unload_library(symbols.__handle)
	}
	symbols^ = {}
	return length, false
}

dbusUnload :: proc(symbols: ^DBusSymbols) {
	if symbols.__handle != nil {
		_ = dynlib.unload_library(symbols.__handle)
	}
	symbols^ = {}
}

dbusSymbolsComplete :: proc(symbols: ^DBusSymbols) -> bool {
	// Every field before __handle is a procedure pointer.
	count :: (size_of(DBusSymbols) - size_of(dynlib.Library)) / size_of(rawptr)
	#assert(offset_of(DBusSymbols, __handle) == count * size_of(rawptr))
	pointers := cast([^]rawptr)rawptr(symbols)
	for index in 0 ..< count {
		if pointers[index] == nil {
			return false
		}
	}
	return true
}

// ── Writing message arguments ─────────────────────────────────────

// Appends arguments to a message. Containers nest up to 11 deep; any failed append makes
// ok false, and the message must then not be sent.
DBusWriter :: struct {
	symbols: ^DBusSymbols,
	stack:   [12]DBusMessageIter,
	depth:   int,
	ok:      bool,
}

dbusWriter :: proc(symbols: ^DBusSymbols, message: ^DBusMessage) -> (writer: DBusWriter) {
	writer.symbols = symbols
	writer.ok = true
	symbols.message_iter_init_append(message, &writer.stack[0])
	return
}

DBusWriter_top :: proc(writer: ^DBusWriter) -> ^DBusMessageIter {
	return &writer.stack[writer.depth]
}

DBusWriter_string :: proc(writer: ^DBusWriter, value: string, type := DBusType.String) {
	buffer: [512]u8
	text := cstringIn(buffer[:], value)
	if !writer.symbols.message_iter_append_basic(DBusWriter_top(writer), type, &text) {
		writer.ok = false
	}
}

DBusWriter_u32 :: proc(writer: ^DBusWriter, value: u32) {
	value := value
	if !writer.symbols.message_iter_append_basic(DBusWriter_top(writer), .Uint32, &value) {
		writer.ok = false
	}
}

DBusWriter_u64 :: proc(writer: ^DBusWriter, value: u64) {
	value := value
	if !writer.symbols.message_iter_append_basic(DBusWriter_top(writer), .Uint64, &value) {
		writer.ok = false
	}
}

DBusWriter_open :: proc(writer: ^DBusWriter, type: DBusType, signature: cstring = nil) {
	if writer.depth + 1 >= len(writer.stack) {
		writer.ok = false
		return
	}
	parent := DBusWriter_top(writer)
	writer.depth += 1
	if !writer.symbols.message_iter_open_container(
		parent,
		type,
		signature,
		DBusWriter_top(writer),
	) {
		writer.ok = false
	}
}

DBusWriter_close :: proc(writer: ^DBusWriter) {
	if writer.depth == 0 {
		writer.ok = false
		return
	}
	sub := DBusWriter_top(writer)
	writer.depth -= 1
	if !writer.symbols.message_iter_close_container(DBusWriter_top(writer), sub) {
		writer.ok = false
	}
}

// One a{sv} entry whose value is a string (or object path, with type).
DBusWriter_entryString :: proc(
	writer: ^DBusWriter,
	key, value: string,
	type := DBusType.String,
) {
	DBusWriter_open(writer, .DictEntry)
	DBusWriter_string(writer, key)
	DBusWriter_open(writer, .Variant, type == .ObjectPath ? "o" : "s")
	DBusWriter_string(writer, value, type)
	DBusWriter_close(writer)
	DBusWriter_close(writer)
}

// ── Reading message arguments ─────────────────────────────────────

dbusReadString :: proc(symbols: ^DBusSymbols, iter: ^DBusMessageIter) -> (string, bool) {
	type := symbols.message_iter_get_arg_type(iter)
	if type != .String && type != .ObjectPath {
		return "", false
	}
	text: cstring
	symbols.message_iter_get_basic(iter, &text)
	return string(text), true
}

dbusReadU32 :: proc(symbols: ^DBusSymbols, iter: ^DBusMessageIter) -> (u32, bool) {
	if symbols.message_iter_get_arg_type(iter) != .Uint32 {
		return 0, false
	}
	value: u32
	symbols.message_iter_get_basic(iter, &value)
	return value, true
}

// Finds key in the a{sv} at iter and points value at its variant's content.
dbusFindEntry :: proc(
	symbols: ^DBusSymbols,
	iter: ^DBusMessageIter,
	key: string,
	value: ^DBusMessageIter,
) -> bool {
	if symbols.message_iter_get_arg_type(iter) != .Array {
		return false
	}
	entries: DBusMessageIter
	symbols.message_iter_recurse(iter, &entries)
	for symbols.message_iter_get_arg_type(&entries) == .DictEntry {
		entry: DBusMessageIter
		symbols.message_iter_recurse(&entries, &entry)
		name, ok := dbusReadString(symbols, &entry)
		if ok && name == key && symbols.message_iter_next(&entry) {
			if symbols.message_iter_get_arg_type(&entry) != .Variant {
				return false
			}
			symbols.message_iter_recurse(&entry, value)
			return true
		}
		if !symbols.message_iter_next(&entries) {
			break
		}
	}
	return false
}

dbusMessageIs :: proc(
	symbols: ^DBusSymbols,
	message: ^DBusMessage,
	type: c.int,
	iface, member: string,
) -> bool {
	if symbols.message_get_type(message) != type {
		return false
	}
	return(
		string(symbols.message_get_interface(message)) == iface &&
		string(symbols.message_get_member(message)) == member \
	)
}

@(private)
dbusReadInt :: proc(symbols: ^DBusSymbols, iter: ^DBusMessageIter, type: DBusType) -> (i64, bool) {
	if symbols.message_iter_get_arg_type(iter) != type {
		return 0, false
	}
	switch type {
	case .Uint64:
		value: u64
		symbols.message_iter_get_basic(iter, &value)
		return i64(value), true
	case .Int32, .UnixFD:
		value: i32
		symbols.message_iter_get_basic(iter, &value)
		return i64(value), true
	case .Boolean:
		value: b32
		symbols.message_iter_get_basic(iter, &value)
		return value ? 1 : 0, true
	case .Invalid, .Byte, .Uint32, .String, .ObjectPath, .Array, .Variant, .Struct, .DictEntry:
	}
	return 0, false
}

dbusReadBool :: proc(symbols: ^DBusSymbols, iter: ^DBusMessageIter) -> (bool, bool) {
	value, ok := dbusReadInt(symbols, iter, .Boolean)
	return value != 0, ok
}

dbusReadI32 :: proc(symbols: ^DBusSymbols, iter: ^DBusMessageIter) -> (i32, bool) {
	value, ok := dbusReadInt(symbols, iter, .Int32)
	return i32(value), ok
}

// A Unix file descriptor argument: libdbus hands out a duplicate the caller owns and closes.
dbusReadUnixFD :: proc(symbols: ^DBusSymbols, iter: ^DBusMessageIter) -> (i32, bool) {
	value, ok := dbusReadInt(symbols, iter, .UnixFD)
	return i32(value), ok
}

DBusWriter_bool :: proc(writer: ^DBusWriter, value: bool) {
	value := b32(value)
	if !writer.symbols.message_iter_append_basic(DBusWriter_top(writer), .Boolean, &value) {
		writer.ok = false
	}
}

DBusWriter_i32 :: proc(writer: ^DBusWriter, value: i32) {
	value := value
	if !writer.symbols.message_iter_append_basic(DBusWriter_top(writer), .Int32, &value) {
		writer.ok = false
	}
}

// Appends a Unix file descriptor; libdbus sends a duplicate, so fd stays the caller's.
DBusWriter_unixFD :: proc(writer: ^DBusWriter, fd: i32) {
	value := fd
	if !writer.symbols.message_iter_append_basic(DBusWriter_top(writer), .UnixFD, &value) {
		writer.ok = false
	}
}

// One a{sv} entry whose value is a u32.
DBusWriter_entryU32 :: proc(writer: ^DBusWriter, key: string, value: u32) {
	DBusWriter_open(writer, .DictEntry)
	DBusWriter_string(writer, key)
	DBusWriter_open(writer, .Variant, "u")
	DBusWriter_u32(writer, value)
	DBusWriter_close(writer)
	DBusWriter_close(writer)
}

// One a{sv} entry whose value is a boolean.
DBusWriter_entryBool :: proc(writer: ^DBusWriter, key: string, value: bool) {
	DBusWriter_open(writer, .DictEntry)
	DBusWriter_string(writer, key)
	DBusWriter_open(writer, .Variant, "b")
	DBusWriter_bool(writer, value)
	DBusWriter_close(writer)
	DBusWriter_close(writer)
}

// Opens a private connection to busAddress (a dbus-daemon's) and registers it, for the mock
// services of the tests: it waits as long as the bus takes. A client uses DBusClient_open, which
// can give up. message gets the reason on failure.
dbusOpen :: proc(
	symbols: ^DBusSymbols,
	busAddress: string,
	message: []u8,
) -> (
	connection: ^DBusConnection,
	length: int,
) {
	error: DBusError
	symbols.error_init(&error)
	defer symbols.error_free(&error)
	address: [512]u8
	connection = symbols.connection_open_private(cstringIn(address[:], busAddress), &error)
	if connection != nil && !symbols.bus_register(connection, &error) {
		dbusCloseConnection(symbols, connection)
		connection = nil
	}
	if connection == nil {
		reason := symbols.error_is_set(&error) ? string(error.message) : "no reply"
		return nil, len(bprint(message, "no bus (%s)", reason))
	}
	symbols.connection_set_exit_on_disconnect(connection, false)
	return connection, 0
}

// Closes and releases a private connection; nil is none.
dbusCloseConnection :: proc(symbols: ^DBusSymbols, connection: ^DBusConnection) {
	if connection != nil {
		symbols.connection_close(connection)
		symbols.connection_unref(connection)
	}
}

// ── Text helpers ──────────────────────────────────────────────────

// fmt.bprintf into buffer, truncated to fit.
bprint :: proc(buffer: []u8, format: string, args: ..any) -> string {
	return fmt.bprintf(buffer, format, ..args)
}

// Copies text into buffer with a terminating NUL (truncating it to fit) and returns it as a
// C string borrowing buffer.
cstringIn :: proc(buffer: []u8, text: string) -> cstring {
	if len(buffer) == 0 {
		return nil
	}
	length := copy(buffer[:len(buffer) - 1], text)
	buffer[length] = 0
	return cstring(raw_data(buffer))
}

// The length of the NUL-terminated text at the start of buffer.
cstringLength :: proc(buffer: []u8) -> int {
	for value, index in buffer {
		if value == 0 {
			return index
		}
	}
	return len(buffer)
}
