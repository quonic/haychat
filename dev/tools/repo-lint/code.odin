package repo_lint

import "core:fmt"
import "core:odin/ast"
import "core:odin/parser"
import "core:odin/tokenizer"
import "core:slice"
import "core:strings"

// A parsed file with what the walk needs to know about where it is.
Code :: struct {
	lint:      ^Lint,
	source:    SourceFile,
	directory: string,
	isTest:    bool,
	isBinding: bool,
	procedure: string, // the top-level declaration that is walked
}

lintFiles :: proc(lint: ^Lint, files: []SourceFile) {
	sql := make(map[string]string)
	for file in files {
		if !strings.has_suffix(file.path, ".odin") {
			continue
		}
		lintLayout(lint, file)
		parsed := parseOdin(lint, file)
		if parsed == nil {
			continue
		}
		lintCode(lint, file, parsed)
		if strings.has_prefix(file.path, "server/") && !strings.has_suffix(file.path, "_test.odin") {
			collectSQL(&sql, parsed, file)
		}
	}
	for file in files {
		if !strings.has_prefix(file.path, "server/") ||
		   strings.has_suffix(file.path, "_test.odin") ||
		   slice.contains(LOGGED_SQL_EXCEPT[:], file.path) {
			continue
		}
		if parsed := parseOdin(nil, file); parsed != nil {
			lintLoggedSQL(lint, file, parsed, sql)
		}
	}
	lintShapes(lint, files)
	lintTestHost(lint, files)
	lintDocs(lint, files)
}

parseOdin :: proc(lint: ^Lint, source: SourceFile) -> ^ast.File {
	quiet :: proc(pos: tokenizer.Pos, format: string, args: ..any) {}
	p := parser.default_parser()
	p.err = quiet
	p.warn = quiet
	file := new(ast.File)
	file.src = source.text
	file.fullpath = source.path
	if !parser.parse_file(&p, file) || p.error_count > 0 {
		if lint != nil {
			report(lint, source.path, 1, "parse", "core:odin/parser cannot read this file")
		}
		return nil
	}
	return file
}

// Tabs, and lines of at most LINE_WIDTH_MAX. A line that is one long string or address cannot be
// broken and is left alone.
lintLayout :: proc(lint: ^Lint, source: SourceFile) {
	if slice.contains(BINDING_DIRECTORIES[:], directoryOf(source.path)) {
		return
	}
	text := source.text
	number := 0
	inRaw := false
	for line in strings.split_lines_iterator(&text) {
		number += 1
		wasRaw := inRaw
		if strings.count(line, "`") % 2 == 1 && !strings.contains(line, "//") {
			inRaw = !inRaw
		}
		if wasRaw || strings.contains_any(line, "\"`") || strings.contains(line, "://") {
			continue
		}
		if strings.has_prefix(line, "  ") {
			report(lint, source.path, number, "tabs", "indent with tabs")
		}
		if width := lineWidth(line); width > LINE_WIDTH_MAX {
			report(
				lint,
				source.path,
				number,
				"width",
				"%d columns with tabs of %d; break it at %d",
				width,
				TAB_WIDTH,
				LINE_WIDTH_MAX,
			)
		}
	}
}

lineWidth :: proc(line: string) -> int {
	width := 0
	for character in line {
		width += character == '\t' ? TAB_WIDTH - width % TAB_WIDTH : 1
	}
	return width
}

lintCode :: proc(lint: ^Lint, source: SourceFile, file: ^ast.File) {
	code := Code {
		lint       = lint,
		source     = source,
		directory  = directoryOf(source.path),
		isTest     = strings.has_suffix(source.path, "_test.odin"),
	}
	code.isBinding = slice.contains(BINDING_DIRECTORIES[:], code.directory)
	for declaration in file.decls {
		#partial switch derived in declaration.derived {
		case ^ast.Import_Decl:
			lintImport(&code, derived)
			continue
		case ^ast.Value_Decl:
			code.procedure = len(derived.names) > 0 ? identName(derived.names[0]) : ""
		}
		visitor := ast.Visitor {
			visit = visitNode,
			data  = &code,
		}
		ast.walk(&visitor, declaration)
	}
}

lintImport :: proc(code: ^Code, declaration: ^ast.Import_Decl) {
	path := strings.trim(declaration.relpath.text, "\"`")
	line := declaration.import_tok.pos.line
	if strings.contains(path, ":") {
		for rule in VENDOR_RULES {
			if rule.path == path && !slice.contains(rule.only, code.directory) {
				report(
					code.lint,
					code.source.path,
					line,
					"import",
					"%s may not import %s: %s",
					code.directory,
					path,
					rule.why,
				)
			}
		}
		return
	}
	target := resolvePath(code.directory, path)
	for rule in IMPORT_RULES {
		if rule.directory == code.directory && !slice.contains(rule.may, target) {
			// Tests may reach for a stand-in below their own package.
			if code.isTest && strings.has_prefix(target, code.directory) {
				continue
			}
			report(
				code.lint,
				code.source.path,
				line,
				"import",
				"%s may not import %s: %s",
				code.directory,
				target,
				rule.why,
			)
		}
	}
}

// "../../common" from "client/ui" is "common".
resolvePath :: proc(directory, relative: string) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for part in strings.split(directory, "/", context.temp_allocator) {
		if part != "" {
			append(&parts, part)
		}
	}
	for part in strings.split(relative, "/", context.temp_allocator) {
		switch part {
		case "", ".":
		case "..":
			if len(parts) > 0 {
				pop(&parts)
			}
		case:
			append(&parts, part)
		}
	}
	return strings.join(parts[:], "/")
}

identName :: proc(expression: ^ast.Expr) -> string {
	if expression == nil {
		return ""
	}
	if ident, ok := expression.derived.(^ast.Ident); ok {
		return ident.name
	}
	return ""
}

// "package.name" of a selector on a plain name, else "".
selectorName :: proc(selector: ^ast.Selector_Expr) -> string {
	left := identName(selector.expr)
	if left == "" || selector.field == nil {
		return ""
	}
	return fmt.tprintf("%s.%s", left, selector.field.name)
}

visitNode :: proc(visitor: ^ast.Visitor, node: ^ast.Node) -> ^ast.Visitor {
	if node == nil {
		return nil
	}
	code := (^Code)(visitor.data)
	#partial switch derived in node.derived {
	case ^ast.Selector_Expr:
		if name := selectorName(derived); name != "" {
			lintChokepoint(code, name, node.pos.line)
			if code.directory == "client/ui" &&
			   strings.has_prefix(name, "common.") &&
			   !code.isTest &&
			   !slice.contains(UI_COMMON_NAMES[:], name[len("common."):]) {
				report(
					code.lint,
					code.source.path,
					node.pos.line,
					"import",
					"client/ui knows no HayChat types (UI_COMMON_NAMES); hand it %s as plain text or numbers",
					name,
				)
			}
		}
	case ^ast.Call_Expr:
		if name := identName(derived.expr); name != "" {
			lintChokepoint(code, name, node.pos.line)
			lintAssert(code, derived, name)
		}
		lintDecode(code, derived)
	case ^ast.Value_Decl:
		if !code.isBinding {
			for name in derived.names {
				lintAcronyms(code, identName(name), name.pos.line)
			}
		}
	case ^ast.Proc_Type:
		if !code.isBinding && derived.params != nil && !isForeignProc(derived) {
			for field in derived.params.list {
				for name in field.names {
					lintAcronyms(code, identName(name), name.pos.line)
				}
			}
		}
	}
	return visitor
}

isForeignProc :: proc(type: ^ast.Proc_Type) -> bool {
	_, isText := type.calling_convention.(string)
	return isText
}

isBelow :: proc(directory, parent: string) -> bool {
	return directory == parent || strings.has_prefix(directory, strings.concatenate({parent, "/"}))
}

lintChokepoint :: proc(code: ^Code, name: string, line: int) {
	if code.isTest || code.isBinding || strings.has_prefix(code.directory, "dev/") {
		return
	}
	for rule in CHOKEPOINTS {
		// os.write_entire_file has one name for each kind of data.
		same := name == rule.name ||
			(rule.name == "os.write_entire_file" && strings.has_prefix(name, rule.name))
		if !same || name == code.procedure {
			continue
		}
		applies := len(rule.below) == 0
		for parent in rule.below {
			applies ||= isBelow(code.directory, parent)
		}
		if !applies ||
		   slice.contains(rule.only, code.procedure) ||
		   slice.contains(rule.only, code.source.path) {
			continue
		}
		report(
			code.lint,
			code.source.path,
			line,
			"chokepoint",
			"%s names %s; %s",
			code.procedure,
			name,
			rule.use,
		)
	}
}

// assert ends a test at once, so its message is all there is to go by.
lintAssert :: proc(code: ^Code, call: ^ast.Call_Expr, name: string) {
	if code.isTest && name == "assert" && len(call.args) < 2 {
		report(
			code.lint,
			code.source.path,
			call.pos.line,
			"assert",
			"give the assert a message with what was expected",
		)
	}
}

// URL, API, HTTP and ID keep their capitals in names of this code: serverID, baseURL. A name of a
// wire field is its key in CBOR and keeps the Id it was published with, and locals often are
// named after their field, so of ID only the constants' and procedures' spelling is left to
// review; "Url", "Api" and "Http" are nowhere.
lintAcronyms :: proc(code: ^Code, name: string, line: int) {
	for wrong in ([]string{"Url", "Api", "Http"}) {
		index := strings.index(name, wrong)
		if index < 0 {
			continue
		}
		after := index + len(wrong)
		if after < len(name) && name[after] >= 'a' && name[after] <= 'z' && name[after] != 's' {
			continue
		}
		upper := strings.to_upper(wrong, context.temp_allocator)
		report(
			code.lint,
			code.source.path,
			line,
			"names",
			"%s: write %s, not %s",
			name,
			upper,
			wrong,
		)
	}
}

// ── Decoding in the router ────────────────────────────────────────

// core:encoding/cbor puts every field name and every [N]u8 it reads into the temporary allocator,
// and the server's threads never free that: each ClientHello left 3.4 KB behind, before anybody
// had signed in. The client's threads free theirs in every pass.
lintDecode :: proc(code: ^Code, call: ^ast.Call_Expr) {
	if (code.directory != "server" && code.directory != "common") || code.isTest {
		return
	}
	selector, isSelector := call.expr.derived.(^ast.Selector_Expr)
	if !isSelector || !strings.has_prefix(selectorName(selector), "cbor.unmarshal") {
		return
	}
	for argument in call.args {
		if value, isNamed := argument.derived.(^ast.Field_Value);
		   isNamed && identName(value.field) == "temp_allocator" {
			return
		}
	}
	report(
		code.lint,
		code.source.path,
		call.pos.line,
		"decode",
		"pass temp_allocator = context.allocator: the server's threads never free the temporary " +
		"allocator, so what CBOR puts there is lost memory for each packet",
	)
}

// ── SQL ───────────────────────────────────────────────────────────

// The text of every DATABASE_ constant, with the names of the constants it is made of between.
collectSQL :: proc(sql: ^map[string]string, file: ^ast.File, source: SourceFile) {
	for declaration in file.decls {
		value, isValue := declaration.derived.(^ast.Value_Decl)
		if !isValue || value.is_mutable || len(value.values) != 1 {
			continue
		}
		name := identName(value.names[0])
		if strings.has_prefix(name, "DATABASE_") {
			sql[name] = source.text[value.pos.offset:value.end.offset]
		}
	}
}

lintLoggedSQL :: proc(
	lint: ^Lint,
	source: SourceFile,
	file: ^ast.File,
	sql: map[string]string,
) {
	for declaration in file.decls {
		value, isValue := declaration.derived.(^ast.Value_Decl)
		if !isValue || len(value.names) == 0 {
			continue
		}
		name := identName(value.names[0])
		text := source.text[value.pos.offset:value.end.offset]
		for words in LOGGED_SQL {
			if !strings.contains(text, words) {
				continue
			}
			if !sqlContains(sql, text, LOGGED_SQL_NEEDS, 0) {
				report(
					lint,
					source.path,
					value.pos.line,
					"moderation-log",
					"%s has %q and no %q: log the action in the statement that makes it, like " +
					"DATABASE_ADMIN_RENAME_SQL",
					name,
					words,
					LOGGED_SQL_NEEDS,
				)
			}
			break
		}
	}
}

sqlContains :: proc(sql: map[string]string, text, words: string, depth: int) -> bool {
	if strings.contains(text, words) {
		return true
	}
	if depth > 4 {
		return false
	}
	rest := text
	for {
		index := strings.index(rest, "DATABASE_")
		if index < 0 {
			return false
		}
		end := index
		for end < len(rest) && (rest[end] == '_' || isUpperOrDigit(rest[end])) {
			end += 1
		}
		if inner, known := sql[rest[index:end]]; known && inner != text {
			if sqlContains(sql, inner, words, depth + 1) {
				return true
			}
		}
		rest = rest[end:]
	}
}

@(private = "file")
isUpperOrDigit :: proc(character: u8) -> bool {
	return character >= 'A' && character <= 'Z' || character >= '0' && character <= '9'
}

// ── Fields of a structure ─────────────────────────────────────────

FieldKey :: struct {
	name: string,
	line: int,
}

structKeys :: proc(text, type: string) -> []FieldKey {
	keys := make([dynamic]FieldKey)
	file := parseOdin(nil, SourceFile{text = text})
	if file == nil {
		return nil
	}
	for declaration in file.decls {
		value, isValue := declaration.derived.(^ast.Value_Decl)
		if !isValue || len(value.values) != 1 || identName(value.names[0]) != type {
			continue
		}
		structure, isStruct := value.values[0].derived.(^ast.Struct_Type)
		if !isStruct || structure.fields == nil {
			continue
		}
		for field in structure.fields.list {
			for name in field.names {
				append(&keys, FieldKey{identName(name), name.pos.line})
			}
		}
	}
	return keys[:]
}
