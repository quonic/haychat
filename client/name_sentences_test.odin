package client

import "../common"
import "core:fmt"
import "core:log"
import "core:mem/virtual"
import "core:odin/ast"
import "core:odin/parser"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

// Names in our sentences (#333). A name from right to left turns what stands beside it, so every
// sentence has its names through common.nameInText or common.quoteName. testNamesInSentences reads
// the source of the client and the server for places that forgot: arguments of the procedures that
// put sentences together, which by their own name are a name.
//
// A variable is safe when everything that its procedure puts into it is: a name that went through
// one of the two, a sentence, a text of the source, another safe variable. Each declaration is a
// variable of its own, so "name := common.nameInText(name)" says nothing about another name outside
// of its block, and an assignment in the block of the declaration counts as a new one, since it
// replaces whatever was there. Where the test sees less than a reader does, NAME_EXCEPTIONS says
// why the place is right.
//
// It cannot find a name that is called something else, does not follow a value from one procedure
// into another, and does not know what an address of a variable is used for.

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
	"member",
	"owner",
	"peer",
	"people",
	"removedby",
	"sender",
	"server",
	"target",
	"user",
	"who",
}

// The procedures that put sentences together, also the small ones inside others.
@(private = "file")
SENTENCE_PROCEDURES := [?]string {
	"aprint",
	"aprintf",
	"concatenate",
	"ctprintf",
	"join",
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
	file:      string,
	procedure: string,
	argument:  string,
	why:       string,
	found:     bool,
}

@(private = "file")
NAME_EXCEPTIONS := [?]NameException {
	{
		file = "atomic_file.odin",
		procedure = "removeTemporaryFiles",
		argument = "entry.name",
		why = "a file",
	},
	{
		file = "config_error.odin",
		procedure = "ConfigError_text",
		argument = "err.name",
		why = "an entry of config.json",
	},
	{
		file = "config_unknown.odin",
		procedure = "Config_unknownNames",
		argument = "name",
		why = "an entry, only with letters, digits, - and _",
	},
	{
		file = "config_unknown.odin",
		procedure = "Config_unknownNames",
		argument = "names[:]",
		why = "such entries",
	},
	{
		file = "context_menu.odin",
		procedure = "State_runContextMenuAction",
		argument = "file.name",
		why = "copied, with nothing beside it",
	},
	{
		file = "file_dialog.odin",
		procedure = "fileDialogShowSave",
		argument = "suggestedName",
		why = "a path",
	},
	{
		file = "key_backup_messages.odin",
		procedure = "keyBackupStagingOpen",
		argument = "name",
		why = "a path",
	},
	{
		file = "key_backup_profile.odin",
		procedure = "joinPath",
		argument = "name",
		why = "a path",
	},
	{
		file = "message_cache_file.odin",
		procedure = "messageCacheJoinPath",
		argument = "name",
		why = "a path",
	},
	{
		file = "moderation.odin",
		procedure = "adminBanNote",
		argument = "name",
		why = "from moderationAccountName",
	},
	{
		file = "moderation.odin",
		procedure = "buildModerationLogFilterView",
		argument = "actor",
		why = "from its nameOf",
	},
	{
		file = "moderation.odin",
		procedure = "buildModerationLogFilterView",
		argument = "target",
		why = "from its nameOf",
	},
	{
		file = "moderation.odin",
		procedure = "moderationLogDetails",
		argument = "label",
		why = "HayChat's own",
	},
	{
		file = "moderation.odin",
		procedure = "moderationLogTitle",
		argument = "actor",
		why = "from moderationActorName",
	},
	{
		file = "moderation.odin",
		procedure = "moderationLogTitle",
		argument = "target",
		why = "from moderationAccountName",
	},
	{
		file = "roles.odin",
		procedure = "serverPermissionsSummary",
		argument = "label",
		why = "HayChat's own",
	},
	{
		file = "room_log.odin",
		procedure = "State_roomLogAskManagersText",
		argument = "State_roomLogManagerNames(state, serverID, roomID)",
		why = "ready",
	},
	{
		file = "room_log_repair.odin",
		procedure = "buildRoomLogRepairView",
		argument = "State_roomLogRepairRoomName(state, serverID, status.roomId)",
		why = "ready behind its #",
	},
	{
		file = "room_log_repair.odin",
		procedure = "roomLogTruncateConfirmText",
		argument = "roomName",
		why = "ready behind its #",
	},
	{
		file = "router_registration.odin",
		procedure = "MainRouterState_handleRegistrationModeResult",
		argument = "MainRouterState_registrationModeName(result.mode)",
		why = "HayChat's own",
	},
	{
		file = "settings_file.odin",
		procedure = "settingsFileApplyPreferences",
		argument = "names[now.mode]",
		why = "HayChat's own",
	},
	{
		file = "settings_file.odin",
		procedure = "settingsFileApplyPreferences",
		argument = "names[voice.mode]",
		why = "HayChat's own",
	},
	{
		file = "ui_script.odin",
		procedure = "uiScriptParseLine",
		argument = "name",
		why = "a command of a script",
	},
	{
		file = "video_camera.odin",
		procedure = "videoCameraNextFrame",
		argument = "videoCameraFormatName(format)",
		why = "HayChat's own",
	},
	{
		file = "view_direct.odin",
		procedure = "viewDirectEncryptionBanner",
		argument = "composer.switchLabel",
		why = "HayChat's own",
	},
	{
		file = "view_server_settings.odin",
		procedure = "viewAdminRoles",
		argument = "role.permissionsLabel",
		why = "HayChat's own",
	},
	{
		file = "view_server_settings.odin",
		procedure = "viewAdminSection",
		argument = "room.accessLabel",
		why = "HayChat's own",
	},
	{
		file = "view_server_settings.odin",
		procedure = "viewAdminSection",
		argument = "room.typeLabel",
		why = "HayChat's own",
	},
	{
		file = "view_storage.odin",
		procedure = "viewStorageServer",
		argument = "storageServerName(state, usage.fingerprint)",
		why = "ready",
	},
	{
		file = "window_raise.odin",
		procedure = "windowRaiseRemoveLeftovers",
		argument = "entry.name",
		why = "a file",
	},
}

@(private = "file")
NameScan :: struct {
	file:       ast.File,
	exceptions: []NameException,
	procedure:  string, // The one that is read, not those inside of it
	nodes:      [dynamic]NameNode, // Those that are open
	inSight:    [dynamic]^NameVariable, // The innermost last
	arguments:  [dynamic]NameValue,
	missed:     [dynamic]string,
	seen:       int,
}

@(private = "file")
NameNode :: struct {
	node:    ^ast.Node,
	inSight: int, // How many variables were, or -1 where what is declared stays in sight behind it
}

@(private = "file")
NameVariable :: struct {
	name:   string,
	block:  ^ast.Node, // Where it is declared
	values: [dynamic]NameValue, // All that its procedure puts into it
}

@(private = "file")
NameValue :: struct {
	expression: ^ast.Expr, // nil: not known, as a parameter's
	inSight:    []^NameVariable,
}

// The last name of an expression: b of a.b, a.b[1:] and string(a.b), and of a call the procedure's.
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
	case ^ast.Slice_Expr:
		return lastNameOf(value.expr)
	case ^ast.Index_Expr:
		return lastNameOf(value.expr)
	case ^ast.Deref_Expr:
		return lastNameOf(value.expr)
	case ^ast.Call_Expr:
		called := lastNameOf(value.expr)
		return called == "string" && len(value.args) == 1 ? lastNameOf(value.args[0]) : called
	}
	return ""
}

@(private = "file")
putsSentenceTogether :: proc(call: ^ast.Call_Expr) -> bool {
	called := lastNameOf(call.expr)
	for procedure in SENTENCE_PROCEDURES {
		if called == procedure {
			return true
		}
	}
	return false
}

@(private = "file")
isConstantName :: proc(name: string) -> bool {
	return name == strings.to_upper(name, context.temp_allocator)
}

// The variable of this name that is in sight.
@(private = "file")
nameVariable :: proc(inSight: []^NameVariable, name: string) -> ^NameVariable {
	#reverse for variable in inSight {
		if variable.name == name {
			return variable
		}
	}
	return nil
}

@(private = "file")
nameIsReady :: proc(value: NameValue, depth := 0) -> bool {
	if value.expression == nil || depth > 20 { // Two variables may have each other's values.
		return false
	}
	#partial switch inner in value.expression.derived {
	case ^ast.Basic_Lit:
		return true
	case ^ast.Call_Expr:
		switch lastNameOf(inner.expr) {
		case "nameInText", "namesInText", "quoteName":
			return true
		case "clone":
			return len(inner.args) > 0 && nameIsReady({inner.args[0], value.inSight}, depth + 1)
		}
		return putsSentenceTogether(inner) // What goes into that one is looked at by itself.
	case ^ast.Ternary_If_Expr:
		return(
			nameIsReady({inner.x, value.inSight}, depth + 1) &&
			nameIsReady({inner.y, value.inSight}, depth + 1) \
		)
	case ^ast.Ident:
		variable := nameVariable(value.inSight, inner.name)
		if variable == nil {
			return isConstantName(inner.name)
		}
		for other in variable.values {
			if !nameIsReady(other, depth + 1) {
				return false
			}
		}
		return true
	}
	return false
}

// Each part of what is put into a sentence.
@(private = "file")
nameScanArgument :: proc(scan: ^NameScan, argument: ^ast.Expr) {
	#partial switch value in argument.derived {
	case ^ast.Paren_Expr:
		nameScanArgument(scan, value.expr)
	case ^ast.Field_Value:
		nameScanArgument(scan, value.value)
	case ^ast.Comp_Lit:
		for element in value.elems {
			nameScanArgument(scan, element)
		}
	case ^ast.Ternary_If_Expr:
		nameScanArgument(scan, value.x)
		nameScanArgument(scan, value.y)
	case ^ast.Or_Else_Expr:
		nameScanArgument(scan, value.x)
		nameScanArgument(scan, value.y)
	case:
		append(&scan.arguments, NameValue{argument, slice.clone(scan.inSight[:])})
	}
}

// Declares a variable for each name, with the value that belongs to it. Values without names, as of
// a call that returns two, are not known.
@(private = "file")
nameScanDeclare :: proc(scan: ^NameScan, names, values: []^ast.Expr, isKnown: bool) {
	inSight := slice.clone(scan.inSight[:])
	for name, index in names {
		variable := new(NameVariable)
		variable.name = lastNameOf(name)
		variable.block = nameScanBlock(scan)
		if !isKnown || len(values) > 0 {
			value := len(names) == len(values) ? values[index] : nil
			append(&variable.values, NameValue{value, inSight})
		}
		append(&scan.inSight, variable)
	}
}

@(private = "file")
nameScanAssign :: proc(scan: ^NameScan, names, values: []^ast.Expr) {
	inSight := slice.clone(scan.inSight[:])
	for name, index in names {
		if _, isIdent := name.derived.(^ast.Ident); !isIdent {
			continue
		}
		variable := nameVariable(inSight, lastNameOf(name))
		value := len(names) == len(values) ? values[index] : nil
		switch {
		case variable == nil:
		case variable.block == nameScanBlock(scan):
			nameScanDeclare(scan, {name}, {value}, true)
		case:
			append(&variable.values, NameValue{value, inSight})
		}
	}
}

// The innermost block that is open.
@(private = "file")
nameScanBlock :: proc(scan: ^NameScan) -> ^ast.Node {
	#reverse for open in scan.nodes {
		if open.inSight >= 0 {
			return open.node
		}
	}
	return nil
}

@(private = "file")
nameScanNode :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	scan := (^NameScan)(visitor.data)
	if node == nil {
		ended := pop(&scan.nodes)
		if ended.inSight >= 0 {
			resize(&scan.inSight, ended.inSight)
		}
		// Only now, because its own names are not in sight in its values.
		#partial switch value in ended.node.derived {
		case ^ast.Value_Decl:
			nameScanDeclare(scan, value.names, value.values, true)
		case ^ast.Assign_Stmt:
			nameScanAssign(scan, value.lhs, value.rhs)
		}
		return nil
	}
	entry := NameNode{node, -1}
	#partial switch value in node.derived {
	case ^ast.Block_Stmt, ^ast.Case_Clause, ^ast.If_Stmt, ^ast.For_Stmt, ^ast.Switch_Stmt:
		entry.inSight = len(scan.inSight)
	case ^ast.Type_Switch_Stmt:
		entry.inSight = len(scan.inSight)
	case ^ast.Range_Stmt:
		entry.inSight = len(scan.inSight)
		nameScanDeclare(scan, value.vals, nil, false)
	case ^ast.Proc_Lit:
		entry.inSight = len(scan.inSight)
		for field in value.type.params.list {
			nameScanDeclare(scan, field.names, nil, false)
		}
		if value.type.results != nil {
			for field in value.type.results.list {
				nameScanDeclare(scan, field.names, nil, true)
			}
		}
	case ^ast.Call_Expr:
		if putsSentenceTogether(value) {
			for argument in value.args {
				nameScanArgument(scan, argument)
			}
		}
	}
	append(&scan.nodes, entry)
	return visitor
}

// Looks at what a procedure puts into sentences, once all that its variables get is known.
@(private = "file")
nameScanCheck :: proc(scan: ^NameScan) {
	arguments: for argument in scan.arguments {
		last := lastNameOf(argument.expression)
		if isConstantName(last) {
			continue
		}
		lower := strings.to_lower(last)
		isName := false
		for ending in NAME_ENDINGS {
			isName ||= strings.has_suffix(lower, ending)
		}
		if !isName {
			continue
		}
		scan.seen += 1
		if nameIsReady(argument) {
			continue
		}
		place := argument.expression
		source := scan.file.src[place.pos.offset:place.end.offset]
		for &exception in scan.exceptions {
			if exception.file == scan.file.fullpath &&
			   exception.procedure == scan.procedure &&
			   exception.argument == source {
				exception.found = true
				continue arguments
			}
		}
		append(
			&scan.missed,
			fmt.tprintf(
				"%s(%d) %s: %s",
				scan.file.fullpath,
				place.pos.line,
				scan.procedure,
				source,
			),
		)
	}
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
	for statement in scan.file.decls {
		declaration, isValue := statement.derived.(^ast.Value_Decl)
		if !isValue || len(declaration.values) == 0 {
			continue
		}
		scan.procedure = lastNameOf(declaration.names[0])
		clear(&scan.inSight)
		clear(&scan.arguments)
		visitor := ast.Visitor {
			visit = nameScanNode,
			data  = scan,
		}
		ast.walk(&visitor, declaration.values[0])
		nameScanCheck(scan)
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
			log.errorf(
				"%s: %s has no %s any more",
				exception.file,
				exception.procedure,
				exception.argument,
			)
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

branches :: proc(name: string) -> string {
	if len(name) > 5 {
		name := common.nameInText(name)
		return fmt.tprintf("Hi %s", name)
	}
	who := "nobody"
	if len(name) > 0 {
		who = common.nameInText(name)
	}
	_ = fmt.tprintf("%s and %s", who, name)
	if len(name) > 1 {
		who = name
	}
	_ = fmt.tprintf("Hi %s", who)
	who = common.nameInText(who)
	return fmt.tprintf("Hi %s", who)
}

loops :: proc(names: []string) {
	for name in names {
		label, ok := labelOf(name)
		_ = fmt.tprintf("%s: %s", label, len(name) > 5 ? name : "short")
	}
}

passed :: proc(sender, server: string, peer: User) {
	call(fmt.tprintf("%s on %s: %s", sender, server, string(peer.member[:])))
	call(strings.join({"Hi ", peer.nickname, " (5)"}, ""))
}

excused :: proc(name: string) -> string {
	return fmt.tprintf("Hi %s", name)
}
`
	exceptions := [?]NameException {
		{file = "a.odin", procedure = "excused", argument = "name"},
		{file = "a.odin", procedure = "excused", argument = "label"},
	}
	scan := NameScan {
		exceptions = exceptions[:],
	}
	assert(nameScanSource(&scan, "a.odin", SOURCE), "expected the source read")
	expected := [?]string {
		"a.odin(6) greeting: name",
		"a.odin(9) greeting: state.room.name",
		"a.odin(10) greeting: userLabel(nickname, 1)",
		"a.odin(12) greeting: name",
		// Not the name in the block, and who for what one of two blocks puts into it.
		"a.odin(28) branches: who",
		"a.odin(28) branches: name",
		"a.odin(32) branches: who",
		"a.odin(40) loops: label",
		"a.odin(40) loops: name",
		"a.odin(45) passed: sender",
		"a.odin(45) passed: server",
		"a.odin(45) passed: string(peer.member[:])",
		"a.odin(46) passed: peer.nickname",
	}
	testing.expect_value(t, len(scan.missed), len(expected))
	for missed, index in scan.missed[:min(len(scan.missed), len(expected))] {
		testing.expect_value(t, missed, expected[index])
	}
	testing.expect(t, exceptions[0].found && !exceptions[1].found, "expected one exception used")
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
