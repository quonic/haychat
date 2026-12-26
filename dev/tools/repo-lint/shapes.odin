package repo_lint

import "core:fmt"
import "core:odin/ast"
import "core:slice"
import "core:strconv"
import "core:strings"

// Shapes that somebody else holds a copy of: what goes over the wire, what is on a user's disk,
// what a decoder that is still running understands. dev/shapes.lock has them as they were when
// their version was last raised, one line for each field and each value of an enum. A change
// without a new version fails here, and so does a value that got another number or the number
// of one that is gone, whatever the version says.
Shape :: struct {
	name:      string,
	directory: string,
	// The constant or variable in that directory that counts the versions.
	version:   string,
	// Types to begin with; "*Payload" is every type whose name ends so. What they are made of
	// is taken along.
	roots:     []string,
	raise:     string,
}

SHAPES_LOCK_PATH :: "dev/shapes.lock"

SHAPES := [?]Shape {
	{
		name = "wire",
		directory = "common",
		version = "protocolVersion",
		roots = {"*Payload", "MessageType", "Packet", "EncryptedPacket", "ClientHello", "ServerHello"},
		raise = "older clients and servers cannot read it: raise protocolVersion (common/protocol.odin), " +
		"say in docs/protocol.md what the new version changes",
	},
	{
		name = "key-store",
		directory = "client",
		version = "KEY_STORE_FORMAT",
		roots = {"KeyStoreFile"},
		raise = "an older client drops what it does not know when it writes the file again: raise " +
		"KEY_STORE_FORMAT (client/keystore.odin)",
	},
	{
		name = "picture-decoder",
		directory = "client/picture",
		version = "PROTOCOL_VERSION",
		roots = {"Request", "Answer", "Frame", "CheckAnswer", "Mode", "Status"},
		raise = "an updated decoder next to a client that is still running has to be noticed: raise " +
		"PROTOCOL_VERSION (client/picture/blocks.odin)",
	},
}

// The lines of dev/shapes.lock as the code has them now.
shapesText :: proc(lint: ^Lint, files: []SourceFile) -> string {
	builder := strings.builder_make()
	strings.write_string(
		&builder,
		"# Written by ./dev/lint.sh --update; see dev/tools/repo-lint/shapes.odin. Never by hand.\n",
	)
	for shape in SHAPES {
		version, lines := shapeLines(lint, files, shape)
		fmt.sbprintf(&builder, "[%s] %s %d\n", shape.name, shape.version, version)
		for line in lines {
			strings.write_string(&builder, line)
			strings.write_byte(&builder, '\n')
		}
	}
	return strings.to_string(builder)
}

lintShapes :: proc(lint: ^Lint, files: []SourceFile) {
	locked, found := "", false
	for file in files {
		if file.path == SHAPES_LOCK_PATH {
			locked, found = file.text, true
		}
	}
	if !found {
		return
	}
	for shape in SHAPES {
		version, lines := shapeLines(lint, files, shape)
		if len(lines) == 0 {
			report(lint, SHAPES_LOCK_PATH, 1, "shape", "%s has no types; its table row is wrong", shape.name)
			continue
		}
		lockedVersion, lockedLines := lockedShape(locked, shape.name)
		compareShape(lint, shape, version, lines, lockedVersion, lockedLines)
	}
}

compareShape :: proc(
	lint: ^Lint,
	shape: Shape,
	version: int,
	lines: []string,
	lockedVersion: int,
	lockedLines: []string,
) {
	renumbered := false
	for line in lockedLines {
		member, isValue := enumMember(line)
		if !isValue || slice.contains(lines, line) {
			continue
		}
		// A value may go with a new version, but what was sent under its number never becomes
		// something else.
		now := ""
		for other in lines {
			name, otherIsValue := enumMember(other)
			if otherIsValue && (name == member || sameNumber(other, line)) {
				now = other
				break
			}
		}
		if now == "" {
			continue
		}
		renumbered = true
		report(
			lint,
			SHAPES_LOCK_PATH,
			1,
			"shape",
			"%s was %q and is %q: values stay what they were, new ones go to the end of the enum",
			member,
			line,
			now,
		)
	}
	if renumbered {
		return
	}
	first := ""
	changes := 0
	for line in lines {
		if !slice.contains(lockedLines, line) {
			changes += 1
			first = first == "" ? fmt.tprintf("+ %s", line) : first
		}
	}
	for line in lockedLines {
		if !slice.contains(lines, line) {
			changes += 1
			first = first == "" ? fmt.tprintf("- %s", line) : first
		}
	}
	switch {
	case changes > 0 && version <= lockedVersion:
		report(
			lint,
			SHAPES_LOCK_PATH,
			1,
			"shape",
			"the %s shape changed (%d lines, first %q) and %s is still %d; %s, then run " +
			"./dev/lint.sh --update. If %d is not merged yet, take %s from main first",
			shape.name,
			changes,
			first,
			shape.version,
			version,
			shape.raise,
			version,
			SHAPES_LOCK_PATH,
		)
	case version != lockedVersion:
		report(
			lint,
			SHAPES_LOCK_PATH,
			1,
			"shape",
			"%s is %d here and %d in the lock: run ./dev/lint.sh --update",
			shape.version,
			version,
			lockedVersion,
		)
	}
}

// Whether two values of one enum have the same number.
sameNumber :: proc(a, b: string) -> bool {
	enumA, _, _ := strings.partition(a, ".")
	enumB, _, _ := strings.partition(b, ".")
	_, _, numberA := strings.partition(a, " = ")
	_, _, numberB := strings.partition(b, " = ")
	return enumA == enumB && numberA == numberB
}

// "MessageType.ClientHello = 0" is a value; the lines of fields have a colon.
enumMember :: proc(line: string) -> (name: string, ok: bool) {
	index := strings.index(line, " = ")
	if index < 0 || strings.contains(line[:index], ":") || strings.has_prefix(line, "const ") {
		return "", false
	}
	return line[:index], true
}

lockedShape :: proc(text, name: string) -> (version: int, lines: []string) {
	found := make([dynamic]string)
	within := false
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "[") {
			within = strings.has_prefix(line, fmt.tprintf("[%s] ", name))
			if within {
				version, _ = strconv.parse_int(line[strings.last_index_byte(line, ' ') + 1:])
			}
			continue
		}
		if within && line != "" && !strings.has_prefix(line, "#") {
			append(&found, line)
		}
	}
	return version, found[:]
}

@(private = "file")
Declared :: struct {
	value: ^ast.Expr,
	text:  string, // of the file it is in
}

@(private = "file")
Shaping :: struct {
	declared: map[string]Declared,
	taken:    map[string]bool,
	waiting:  [dynamic]string,
	lines:    [dynamic]string,
}

shapeLines :: proc(
	lint: ^Lint,
	files: []SourceFile,
	shape: Shape,
) -> (
	version: int,
	lines: []string,
) {
	shaping: Shaping
	versionText := ""
	for file in files {
		if directoryOf(file.path) != shape.directory ||
		   !strings.has_suffix(file.path, ".odin") ||
		   strings.has_suffix(file.path, "_test.odin") {
			continue
		}
		parsed := parseOdin(nil, file)
		if parsed == nil {
			continue
		}
		for declaration in parsed.decls {
			value, isValue := declaration.derived.(^ast.Value_Decl)
			if !isValue || len(value.names) != 1 || len(value.values) != 1 {
				continue
			}
			name := identName(value.names[0])
			if name == shape.version {
				versionText = nodeText(file.text, value.values[0])
			}
			if _, isProcedure := value.values[0].derived.(^ast.Proc_Lit); isProcedure ||
			   value.is_mutable {
				continue
			}
			shaping.declared[name] = {value.values[0], file.text}
		}
	}
	versionOK: bool
	version, versionOK = strconv.parse_int(versionText)
	if !versionOK {
		report(lint, SHAPES_LOCK_PATH, 1, "shape", "%s is no plain number", shape.version)
	}
	for name in shaping.declared {
		for root in shape.roots {
			if name == root || root[0] == '*' && strings.has_suffix(name, root[1:]) {
				takeName(&shaping, name)
			}
		}
	}
	for len(shaping.waiting) > 0 {
		name := pop(&shaping.waiting)
		shapeOf(&shaping, name, shaping.declared[name])
	}
	slice.sort(shaping.lines[:])
	return version, shaping.lines[:]
}

@(private = "file")
takeName :: proc(shaping: ^Shaping, name: string) {
	if name in shaping.declared && !shaping.taken[name] {
		shaping.taken[name] = true
		append(&shaping.waiting, name)
	}
}

@(private = "file")
shapeOf :: proc(shaping: ^Shaping, name: string, declared: Declared) {
	#partial switch derived in declared.value.derived {
	case ^ast.Struct_Type:
		if derived.fields == nil {
			return
		}
		for field in derived.fields.list {
			takeNames(shaping, field.type)
			for fieldName in field.names {
				append(
					&shaping.lines,
					strings.trim_right_space(
						fmt.aprintf(
							"%s.%s: %s %s",
							name,
							nodeText(declared.text, fieldName),
							nodeText(declared.text, field.type),
							field.tag.text,
						),
					),
				)
			}
		}
	case ^ast.Enum_Type:
		next := 0
		for member in derived.fields {
			memberName := identName(member)
			if value, hasValue := member.derived.(^ast.Field_Value); hasValue {
				memberName = identName(value.field)
				given, isNumber := strconv.parse_int(nodeText(declared.text, value.value))
				if !isNumber {
					// Counted from another member or a constant: its words are what is kept.
					append(
						&shaping.lines,
						fmt.aprintf(
							"%s.%s = %s",
							name,
							memberName,
							nodeText(declared.text, value.value),
						),
					)
					continue
				}
				next = given
			}
			append(&shaping.lines, fmt.aprintf("%s.%s = %d", name, memberName, next))
			next += 1
		}
	case:
		takeNames(shaping, declared.value)
		append(
			&shaping.lines,
			fmt.aprintf("const %s = %s", name, nodeText(declared.text, declared.value)),
		)
	}
}

@(private = "file")
takeNames :: proc(shaping: ^Shaping, expression: ^ast.Expr) {
	if expression == nil {
		return
	}
	visitor := ast.Visitor {
		data = shaping,
		visit = proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
			if node == nil {
				return nil
			}
			if ident, isIdent := node.derived.(^ast.Ident); isIdent {
				takeName((^Shaping)(visitor.data), ident.name)
			}
			return visitor
		},
	}
	ast.walk(&visitor, expression)
}

// The words of a node with one space for every run of white space.
nodeText :: proc(text: string, node: ^ast.Expr) -> string {
	words := strings.fields(text[node.pos.offset:node.end.offset], context.temp_allocator)
	return strings.join(words, " ")
}
