package client

import "../common"
import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:os"
import "core:strings"
import "core:testing"

// Names in our sentences (#333). A name from right to left turns what stands beside it, so every
// sentence has its names through common.nameInText or common.quoteName. testNamesInSentences reads
// the source of the client and the server for places that forgot: arguments of the procedures that
// put sentences together, which by their own name are a name. It cannot find a name that is called
// something else, and does not follow a value from one procedure into another.

// What the argument is called at its end, in lower case, when it is a name.
@(private = "file")
NAME_ENDINGS := [?]string {
	"name",
	"names",
	"label",
	"account",
	"actor",
	"closer",
	"creator",
	"decider",
	"join",
	"owner",
	"people",
	"removedby",
	"target",
	"who",
}

// The procedures that put sentences together, also the small ones inside others.
@(private = "file")
SENTENCE_PROCEDURES := [?]string {
	"aprint",
	"aprintf",
	"concatenate",
	"ctprintf",
	"line",
	"note",
	"noteChange",
	"sbprint",
	"sbprintf",
	"text",
	"tprint",
	"tprintf",
	"write_string",
}

@(private = "file")
NameException :: struct {
	file:     string,
	argument: string,
	why:      string,
	found:    bool,
}

@(private = "file")
NAME_EXCEPTIONS := [?]NameException {
	{file = "config_error.odin", argument = "err.name", why = "an entry of config.json"},
	{file = "context_menu.odin", argument = "file.name", why = "copied, with nothing beside it"},
	{file = "message_report_ui.odin", argument = "name", why = "Original or Edit 2"},
	{file = "moderation.odin", argument = "actor", why = "from moderationActorName or nameOf"},
	{file = "moderation.odin", argument = "label", why = "HayChat's own"},
	{file = "moderation.odin", argument = "name", why = "from moderationAccountName"},
	{file = "moderation.odin", argument = "target", why = "from moderationAccountName or nameOf"},
	{file = "registration_view_model.odin", argument = "roomName", why = "ready behind its #"},
	{file = "roles.odin", argument = "label", why = "HayChat's own"},
	{
		file = "room_log.odin",
		argument = "State_roomLogManagerNames(state, serverID, roomID)",
		why = "ready",
	},
	{file = "room_log_repair.odin", argument = "roomName", why = "ready behind its #"},
	{
		file = "room_log_repair.odin",
		argument = "State_roomLogRepairRoomName(state, serverID, status.roomId)",
		why = "ready behind its #",
	},
	{file = "room_members.odin", argument = "roomName", why = "ready behind its #"},
	{
		file = "router_registration.odin",
		argument = "MainRouterState_registrationModeName(result.mode)",
		why = "HayChat's own",
	},
	{file = "settings_file.odin", argument = "names", why = "each from settingsFilePerson"},
	{file = "settings_file.odin", argument = "people", why = "how many"},
	{file = "ui_script.odin", argument = "name", why = "a command of a script"},
	{file = "video_camera.odin", argument = "videoCameraFormatName(format)", why = "HayChat's own"},
	{file = "view_direct.odin", argument = "composer.switchLabel", why = "HayChat's own"},
	{file = "view_server_settings.odin", argument = "role.permissionsLabel", why = "HayChat's own"},
	{file = "view_server_settings.odin", argument = "room.accessLabel", why = "HayChat's own"},
	{file = "view_server_settings.odin", argument = "room.typeLabel", why = "HayChat's own"},
	{
		file = "view_storage.odin",
		argument = "storageServerName(state, usage.fingerprint)",
		why = "ready",
	},
	{file = "window_raise.odin", argument = "entry.name", why = "a file"},
}

@(private = "file")
NameScan :: struct {
	file:       ast.File,
	exceptions: []NameException,
	ready:      map[string]bool, // the locals of a procedure that have been through nameInText
	missed:     [dynamic]string,
	seen:       int,
}

// The last name of an expression: b of a.b, and of a call the procedure's.
@(private = "file")
lastNameOf :: proc(expression: ^ast.Expr) -> string {
	if expression == nil {
		return ""
	}
	#partial switch value in expression.derived {
	case ^ast.Ident:
		return value.name
	case ^ast.Selector_Expr:
		return value.field.name
	case ^ast.Call_Expr:
		return lastNameOf(value.expr)
	}
	return ""
}

@(private = "file")
nameIsReady :: proc(expression: ^ast.Expr) -> bool {
	#partial switch value in expression.derived {
	case ^ast.Call_Expr:
		called := lastNameOf(value.expr)
		return called == "nameInText" || called == "namesInText" || called == "quoteName"
	case ^ast.Ternary_If_Expr:
		return nameIsReady(value.x) || nameIsReady(value.y)
	}
	return false
}

@(private = "file")
nameScanLocals :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil {
		return nil
	}
	scan := (^NameScan)(visitor.data)
	names, values: []^ast.Expr
	#partial switch value in node.derived {
	case ^ast.Value_Decl:
		names, values = value.names, value.values
	case ^ast.Assign_Stmt:
		names, values = value.lhs, value.rhs
	}
	if len(names) == len(values) {
		for value, index in values {
			if nameIsReady(value) {
				scan.ready[lastNameOf(names[index])] = true
			}
		}
	}
	return visitor
}

@(private = "file")
nameScanCalls :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil {
		return nil
	}
	call, isCall := node.derived.(^ast.Call_Expr)
	if !isCall {
		return visitor
	}
	called := lastNameOf(call.expr)
	puts := false
	for procedure in SENTENCE_PROCEDURES {
		puts ||= called == procedure
	}
	if !puts {
		return visitor
	}
	scan := (^NameScan)(visitor.data)
	arguments: for argument in call.args {
		last := lastNameOf(argument)
		lower := strings.to_lower(last)
		isName := false
		if last == strings.to_upper(last) {
			continue // A constant
		}
		for ending in NAME_ENDINGS {
			isName ||= strings.has_suffix(lower, ending)
		}
		if !isName {
			continue
		}
		scan.seen += 1
		_, isLocal := argument.derived.(^ast.Ident)
		if nameIsReady(argument) || isLocal && scan.ready[last] {
			continue
		}
		source := scan.file.src[argument.pos.offset:argument.end.offset]
		for &exception in scan.exceptions {
			if exception.file == scan.file.fullpath && exception.argument == source {
				exception.found = true
				continue arguments
			}
		}
		missed := fmt.tprintf("%s(%d): %s", scan.file.fullpath, argument.pos.line, source)
		append(&scan.missed, missed)
	}
	return visitor
}

@(private = "file")
nameScanSource :: proc(scan: ^NameScan, path, source: string) -> bool {
	scan.file = ast.File {
		fullpath = path,
		src      = source,
	}
	reader := parser.default_parser()
	if !parser.parse_file(&reader, &scan.file) {
		return false
	}
	for declaration in scan.file.decls {
		clear(&scan.ready)
		visitor := ast.Visitor {
			visit = nameScanLocals,
			data  = scan,
		}
		ast.walk(&visitor, declaration)
		visitor.visit = nameScanCalls
		ast.walk(&visitor, declaration)
	}
	return true
}

@(test)
testNamesInSentences :: proc(t: ^testing.T) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil, "expected an arena for the syntax trees")
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	scan := NameScan {
		exceptions = NAME_EXCEPTIONS[:],
	}
	files := 0
	// Of the server only the router writes to people; the rest is for the log.
	places := [?][2]string{{#directory, ""}, {#directory + "/../server", "router"}}
	for place in places {
		folder, prefix := place[0], place[1]
		infos, problem := os.read_all_directory_by_path(folder, context.allocator)
		assert(problem == nil, "expected the folder of the source")
		for info in infos {
			// The harness's answers have plain names.
			if !strings.has_suffix(info.name, ".odin") ||
			   !strings.has_prefix(info.name, prefix) ||
			   strings.has_suffix(info.name, "_test.odin") ||
			   strings.has_prefix(info.name, "headless") {
				continue
			}
			source, readProblem := os.read_entire_file(info.fullpath, context.allocator)
			assert(readProblem == nil, "expected a file of the source")
			parsed := nameScanSource(&scan, info.name, string(source))
			assert(parsed, fmt.tprintf("expected to read %s", info.name))
			files += 1
		}
	}
	log.infof("%d names in the sentences of %d files", scan.seen, files)
	for missed in scan.missed {
		log.errorf("%s is put into a sentence without common.nameInText", missed)
	}
	for exception in scan.exceptions {
		if !exception.found {
			log.errorf("%s has no %s any more", exception.file, exception.argument)
		}
	}
	free_all(context.temp_allocator)
}

@(test)
testNamesInSentencesFindsThem :: proc(t: ^testing.T) {
	arena: virtual.Arena
	assert(virtual.arena_init_growing(&arena) == nil, "expected an arena for the syntax trees")
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	SOURCE :: `package client
greeting :: proc(state: ^State, name, nickname: string) -> string {
	ready := common.nameInText(name)
	first, second := common.quoteName(name), len(name) > 0 ? common.nameInText(name) : "nobody"
	_ = fmt.tprintf("%s %s %s %s", ready, first, second, common.nameInText(room.name))
	_ = fmt.tprintf("%s %d %s", name, len(name), MAX_NAME)
	builder := strings.builder_make()
	if true {
		fmt.sbprintf(&builder, "In %s", state.room.name)
		strings.write_string(&builder, userLabel(nickname, 1))
	}
	return fmt.aprintf("Hello %s", strings.join({name}, ", "), allocator = context.allocator)
}

another :: proc(ready: string, called: string) -> string {
	return strings.concatenate({"Hello ", called, ready})
}
`
	scan: NameScan
	assert(nameScanSource(&scan, "a.odin", SOURCE), "expected the source read")
	expected := [?]string {
		"a.odin(6): name",
		"a.odin(9): state.room.name",
		"a.odin(10): userLabel(nickname, 1)",
		`a.odin(12): strings.join({name}, ", ")`,
	}
	testing.expect_value(t, len(scan.missed), len(expected))
	for missed, index in scan.missed[:min(len(scan.missed), len(expected))] {
		testing.expect_value(t, missed, expected[index])
	}
	free_all(context.temp_allocator)
}

@(test)
testSentencesKeepNamesApart :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	HEBREW :: "\u05d0\u05d1\u05d9"
	NAME :: "\u2068" + HEBREW + "\u2069"
	changed := e2eeKeyStateText({state = .KeyChanged}, HEBREW)
	testing.expect_value(t, changed, NAME + "'s key changed")
	testing.expect_value(t, videoTileLabel(HEBREW, .Screen, false), NAME + "'s screen")
	// Alone it is as it is.
	testing.expect_value(t, videoTileLabel(HEBREW, .Camera, false), HEBREW)

	entry := common.ModerationLogEntry {
		action   = .CreateRole,
		roleName = HEBREW,
	}
	testing.expect_value(t, moderationLogTitle("You", "", entry), "You created the role " + NAME)
	entry = {
		action  = .Rename,
		newName = "abi",
	}
	title := moderationLogTitle("An operator", common.nameInText(HEBREW), entry)
	testing.expect_value(t, title, "An operator renamed " + NAME + " to abi")
}
