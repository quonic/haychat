package repo_lint

import "core:strings"
import "core:testing"

// Code that breaks each rule, and the same done right. A rule that no longer finds its case here
// has stopped working, whatever the repository's own run says.
LintCase :: struct {
	rule:  string,
	path:  string,
	wrong: string,
	right: string,
}

CASES := [?]LintCase {
	{
		"chokepoint",
		"client/example.odin",
		"package client\nshow :: proc() {\n\tENet.peer_send(peer, 0, packet)\n}\n",
		"package client\nshow :: proc() {\n\tenetdatagram.send(peer, 0, bytes)\n}\n",
	},
	{
		"chokepoint", // a rule for one directory
		"server/example.odin",
		"package server\nshow :: proc() {\n\tENet.host_flush(host)\n}\n",
		"package server\nshow :: proc() {\n\thost_flush(host)\n}\n",
	},
	{
		"chokepoint",
		"client/example.odin",
		"package client\nshow :: proc() {\n\thistoryRequestBridge(transport, .Room, 1, 0, omits)\n}\n",
		"package client\nState_requestRoomHistory :: proc() {\n\thistoryRequestBridge(a, .Room)\n}\n",
	},
	{
		"chokepoint",
		"client/example.odin",
		"package client\nshow :: proc() {\n\tos.write_entire_file_from_bytes(path, data)\n}\n",
		"package client\nshow :: proc() {\n\twriteFileAtomically(path, data)\n}\n",
	},
	{
		"import",
		"client/bidi/example.odin",
		"package bidi\nimport \"../../common\"\n",
		"package bidi\nimport \"core:fmt\"\n",
	},
	{
		"import",
		"client/ui/example.odin",
		"package ui\nshow :: proc(room: common.RoomSummary) {}\n",
		"package ui\nshow :: proc(name: string) {\n\tcommon.textCleaned(name)\n}\n",
	},
	{
		"import",
		"common/example.odin",
		"package common\nimport \"vendor:ENet\"\n",
		"package common\nimport \"core:net\"\n",
	},
	{
		"decode",
		"server/example.odin",
		"package server\nread :: proc() {\n\tcbor.unmarshal(payload, &request)\n}\n",
		"package server\nread :: proc() {\n\troleDecode(payload, &request)\n}\n",
	},
	{
		"moderation-log",
		"server/example.odin",
		"package server\nDATABASE_MUTE_SQL :: \"UPDATE users SET muted = true\"\n",
		"package server\nDATABASE_MUTE_SQL :: \"UPDATE users SET muted = true \" + DATABASE_LOG_SQL\n" +
		"DATABASE_LOG_SQL :: \"INSERT INTO moderation_log (action) VALUES (1)\"\n",
	},
	{
		"names",
		"client/example.odin",
		"package client\nshow :: proc(baseUrl: string) {}\n",
		"package client\nshow :: proc(baseURL: string, urlText: string) {}\n",
	},
	{
		"assert",
		"client/example_test.odin",
		"package client\ntestIt :: proc() {\n\tassert(1 == 1)\n}\n",
		"package client\ntestIt :: proc() {\n\tassert(1 == 1, \"expected one\")\n}\n",
	},
	{
		"tabs",
		"client/example.odin",
		"package client\nshow :: proc() {\n    return\n}\n",
		"package client\nshow :: proc() {\n\treturn\n}\n",
	},
	{
		"width",
		"client/example.odin",
		"package client\n\t// 45678901234567890123456789012345678901234567890123456789012345678901234567890" +
		"12345678901234567\n",
		"package client\n\t// 45678901234567890123456789012345678901234567890123456789012345678901234567890" +
		"1234567890123456\n",
	},
}

@(test)
testEveryRuleFindsItsCase :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for example in CASES {
		found := findings({{path = example.path, text = example.wrong}})
		testing.expectf(t, hasRule(found, example.rule), "%s: expected %q found, got %v",
			example.rule, example.wrong, found)
		found = findings({{path = example.path, text = example.right}})
		testing.expectf(t, len(found) == 0, "%s: expected nothing in %q, got %v",
			example.rule, example.right, found)
	}
}

// Rows that name a procedure or file that is gone would allow nothing and say so nowhere, and a
// row for a directory that moved would check nothing.
@(test)
testTheTablesNameWhatIsThere :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	files, filesErr := repositoryFiles(#directory + "/../../..")
	assert(filesErr == "", "expected the repository around this package")
	declared := make(map[string]bool)
	paths := make(map[string]bool)
	directories := make(map[string]bool)
	for file in files {
		paths[file.path] = true
		directories[directoryOf(file.path)] = true
		if !strings.has_suffix(file.path, ".odin") {
			continue
		}
		rest := file.text
		for line in strings.split_lines_iterator(&rest) {
			if name, _, after := strings.partition(line, " ::"); after != "" {
				declared[name] = true
			}
		}
	}
	for rule in CHOKEPOINTS {
		for who in rule.only {
			known := strings.contains(who, "/") ? paths[who] : declared[who]
			testing.expectf(t, known, "%s: %s is not there any more", rule.name, who)
		}
	}
	for rule in IMPORT_RULES {
		testing.expectf(t, directories[rule.directory], "%s is no package", rule.directory)
	}
}

WIRE_CASE :: "package common\nprotocolVersion := 7\nMessageType :: enum {\n\tHello,\n\tBye,\n}\n" +
	"SIZE :: 16\nHelloPayload :: struct {\n\tid: [SIZE]u8,\n}\n"

@(test)
testShapesAreHeldByTheirVersion :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	lock :: proc(text: string) -> []string {
		lint: Lint
		version, lines := shapeLines(&lint, {{path = "common/a.odin", text = WIRE_CASE}}, SHAPES[0])
		newVersion, newLines := shapeLines(&lint, {{path = "common/a.odin", text = text}}, SHAPES[0])
		compareShape(&lint, SHAPES[0], newVersion, newLines, version, lines)
		return sortedFindings(&lint)
	}
	change :: proc(from, to: string) -> string {
		text, _ := strings.replace_all(WIRE_CASE, from, to)
		return text
	}
	testing.expect_value(t, len(lock(WIRE_CASE)), 0)

	field := change("id: [SIZE]u8,", "id: [SIZE]u8,\n\tname: string,")
	testing.expect(t, says(lock(field), "raise protocolVersion"), "expected a new field noticed")
	raised, _ := strings.replace_all(field, "protocolVersion := 7", "protocolVersion := 8")
	testing.expect(t, says(lock(raised), "--update"), "expected only the update to be missing")
	size := change("SIZE :: 16", "SIZE :: 32")
	testing.expect(t, says(lock(size), "raise protocolVersion"), "expected the size noticed")
	appended := change("\tBye,", "\tBye,\n\tAgain,")
	testing.expect(t, says(lock(appended), "raise protocolVersion"), "expected the value noticed")

	// A new version does not make a renumbered value right.
	inserted := change("\tHello,\n", "\tFirst,\n\tHello,\n")
	inserted, _ = strings.replace_all(inserted, "protocolVersion := 7", "protocolVersion := 8")
	testing.expect(t, says(lock(inserted), "values stay what they were"), "expected it refused")

	// A value may go with a new version; its number stays unused.
	gone := change("\tHello,\n\tBye,", "\tBye = 1,")
	testing.expect(t, says(lock(gone), "raise protocolVersion"), "expected the lost value noticed")
	gone, _ = strings.replace_all(gone, "protocolVersion := 7", "protocolVersion := 8")
	testing.expect(t, says(lock(gone), "8 here and 7 in the lock"), "expected it accepted")
	reused := change("\tHello,\n\tBye,", "\tOther,\n\tBye,")
	reused, _ = strings.replace_all(reused, "protocolVersion := 7", "protocolVersion := 8")
	testing.expect(t, says(lock(reused), "values stay what they were"), "expected it refused")
}

@(test)
testTestsStayAwayFromTheHost :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	code := SourceFile{"client/new/new.odin", "package new\nimport \"vendor:sdl3\"\n"}
	open := SourceFile{"client/new/new_test.odin", "package new\nimport \"core:testing\"\n"}
	testing.expect(t, hasRule(findings({code, open}), "test-host"), "expected the tests unguarded")
	guarded := SourceFile{open.path, "package new\nimport _ \"../testhost\"\n"}
	testing.expect(t, !hasRule(findings({code, guarded}), "test-host"), "expected no finding")
}

@(test)
testDocumentsAreChecked :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	index := SourceFile{"docs/README.md", "# Docs\n\n[a](a.md)\n"}
	a := SourceFile{"docs/a.md", "# A\n\n## Two words\n\n[here](#two-words) [there](README.md#docs)\n"}
	testing.expect_value(t, len(findings({index, a})), 0)
	lost := SourceFile{"docs/a.md", "[x](b.md) [y](README.md#nothing)\n"}
	testing.expect_value(t, len(findings({index, lost})), 2)
	other := SourceFile{"docs/other.md", "# Other\n"}
	testing.expect(t, hasRule(findings({index, a, other}), "docs-index"), "expected it missed")

	long := SourceFile{"AGENTS.md", strings.repeat("x", AGENT_TEXT_MAX_BYTES + 1)}
	testing.expect(t, hasRule(findings({long}), "agent-text"), "expected the text too long")
	moved := SourceFile{"AGENTS.md", "See `client/gone.odin`.\n"}
	testing.expect(t, hasRule(findings({moved}), "named-path"), "expected the path missed")

	config := SourceFile{CLIENT_CONFIG_PATH, "package client\nConfig :: struct {\n\tnew_key: bool,\n}\n"}
	docs := SourceFile{CLIENT_CONFIG_DOCS_PATH, "# Keys\n\n| `old_key` |\n"}
	indexed := SourceFile{"docs/README.md", "[c](client-configuration.md)\n"}
	found := findings({config, docs, indexed})
	testing.expect(t, hasRule(found, "config-docs"), "expected the key without a row")

	test := SourceFile{"client/new/new_test.odin", "package new\n"}
	check := SourceFile{CHECK_PATH, "odin test client \n"}
	testing.expect(t, hasRule(findings({test, check}), "tests-run"), "expected the tests unrun")
}

@(private = "file")
findings :: proc(files: []SourceFile) -> []string {
	lint: Lint
	lintFiles(&lint, files)
	return sortedFindings(&lint)
}

@(private = "file")
hasRule :: proc(found: []string, rule: string) -> bool {
	return says(found, strings.concatenate({"[", rule, "]"}))
}

@(private = "file")
says :: proc(found: []string, words: string) -> bool {
	for finding in found {
		if strings.contains(finding, words) {
			return true
		}
	}
	return false
}
