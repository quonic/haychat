package repo_lint

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:unicode"

DOCS_INDEX_PATH :: "docs/README.md"
INTERNALS_DIRECTORY :: "docs/internals/"
INTERNALS_INDEX_PATH :: "docs/internals/README.md"
CLIENT_CONFIG_DOCS_PATH :: "docs/client-configuration.md"
CLIENT_CONFIG_PATH :: "client/config.odin"
CLIENT_CONFIG_TYPES := [?]string{"Config", "Server", "ServerUserVoice"}
CLIENT_CONFIG_NOT_KEYS := [?]string{"kem", "device", "unknown"}
CHECK_PATH :: "check.sh"
LIVE_PROOF_PATH :: "dev/live-proof.sh"

// The two pull request templates differ in their first comment and in where CI runs, and nowhere
// else.
TEMPLATE_PATHS := [2]string {
	".forgejo/PULL_REQUEST_TEMPLATE.md",
	".github/PULL_REQUEST_TEMPLATE.md",
}

lintDocs :: proc(lint: ^Lint, files: []SourceFile) {
	texts := make(map[string]string)
	for file in files {
		texts[file.path] = file.text
	}
	for file in files {
		if strings.has_suffix(file.path, ".md") {
			lintLinks(lint, texts, file)
		}
		if slice.contains(AGENT_TEXT_FILES[:], file.path) {
			lintNamedPaths(lint, texts, file)
		}
		if strings.has_prefix(file.path, "docs/") &&
		   strings.has_suffix(file.path, ".md") &&
		   (strings.has_prefix(file.path, INTERNALS_DIRECTORY) ||
				   strings.count(file.path[len("docs/"):], "/") <= 1) {
			lintIndexed(lint, texts, file.path)
		}
	}
	lintAgentText(lint, texts)
	lintConfigDocs(lint, files, texts)
	lintTestsRun(lint, files, texts)
	lintTemplates(lint, texts)
}

lintIndexed :: proc(lint: ^Lint, texts: map[string]string, path: string) {
	indexPath, base := DOCS_INDEX_PATH, "docs/"
	if strings.has_prefix(path, INTERNALS_DIRECTORY) && path != INTERNALS_INDEX_PATH {
		indexPath, base = INTERNALS_INDEX_PATH, INTERNALS_DIRECTORY
	}
	index, hasIndex := texts[indexPath]
	if !hasIndex || path == indexPath {
		return
	}
	if !strings.contains(index, fmt.tprintf("](%s)", path[len(base):])) {
		report(lint, path, 1, "docs-index", "add this document to %s", indexPath)
	}
}

// Every relative link names a file that is there, and a heading that is in it.
lintLinks :: proc(lint: ^Lint, texts: map[string]string, file: SourceFile) {
	rest := file.text
	offset := 0
	for {
		index := strings.index(rest, "](")
		if index < 0 {
			return
		}
		start := index + len("](")
		end := strings.index_byte(rest[start:], ')')
		if end < 0 {
			return
		}
		target := rest[start:][:end]
		line := lineOf(file.text, offset + index)
		rest = rest[start:]
		offset += start
		if strings.contains(target, "://") ||
		   strings.has_prefix(target, "mailto:") ||
		   strings.contains_any(target, " \n`{") ||
		   target == "" {
			continue
		}
		path, _, anchor := strings.partition(target, "#")
		full := path == "" ? file.path : resolvePath(directoryOf(file.path), path)
		text, isText := texts[full]
		if !isText && !pathIsThere(texts, full) {
			if !isAtRoot(full) {
				report(lint, file.path, line, "link", "%s is not there", target)
			}
			continue
		}
		if anchor != "" && isText && strings.has_suffix(full, ".md") && !hasHeading(text, anchor) {
			report(lint, file.path, line, "link", "%s has no heading #%s", full, anchor)
		}
	}
}

// Of the files directly in the root only ROOT_FILES are read, so of LICENSE nothing is known.
isAtRoot :: proc(path: string) -> bool {
	return !strings.contains(path, "/")
}

// A directory is there when a file below it is.
pathIsThere :: proc(texts: map[string]string, path: string) -> bool {
	if path in texts {
		return true
	}
	below := strings.concatenate({strings.trim_right(path, "/"), "/"}, context.temp_allocator)
	for other in texts {
		if strings.has_prefix(other, below) {
			return true
		}
	}
	return false
}

hasHeading :: proc(text, anchor: string) -> bool {
	// The second heading with the same words is "words-1", the third "words-2".
	seen := make(map[string]int, context.temp_allocator)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if !strings.has_prefix(line, "#") {
			continue
		}
		own := headingAnchor(line)
		if own == anchor || fmt.tprintf("%s-%d", own, seen[own]) == anchor && seen[own] > 0 {
			return true
		}
		seen[own] += 1
	}
	return false
}

// The anchor Forgejo and GitHub give a heading.
headingAnchor :: proc(line: string) -> string {
	builder := strings.builder_make(context.temp_allocator)
	for character in strings.trim_space(strings.trim_left(line, "#")) {
		switch {
		case character == ' ':
			strings.write_byte(&builder, '-')
		case unicode.is_letter(character), unicode.is_digit(character), character == '-', character == '_':
			strings.write_rune(&builder, unicode.to_lower(character))
		}
	}
	return strings.to_string(builder)
}

// Files that the agents' text names in backticks: `client/ui`, `dev/lint.sh`.
lintNamedPaths :: proc(lint: ^Lint, texts: map[string]string, file: SourceFile) {
	parts := strings.split(file.text, "`", context.temp_allocator)
	offset := 0
	for part, index in parts {
		if index % 2 == 1 && isRepositoryPath(part) && !pathIsThere(texts, part) {
			report(lint, file.path, lineOf(file.text, offset), "named-path", "%s is not there", part)
		}
		offset += len(part) + 1
	}
}

@(private = "file")
isRepositoryPath :: proc(text: string) -> bool {
	if strings.contains_any(text, " *<>{}()$\n:=") || !strings.contains(text, "/") {
		return false
	}
	for directory in ROOT_DIRECTORIES {
		if strings.has_prefix(text, directory) && text[len(directory):][:1] == "/" {
			return true
		}
	}
	return false
}

lintAgentText :: proc(lint: ^Lint, texts: map[string]string) {
	total := 0
	for path in AGENT_TEXT_FILES {
		total += len(texts[path] or_else "")
	}
	if total > AGENT_TEXT_MAX_BYTES {
		report(
			lint,
			AGENT_TEXT_FILES[0],
			1,
			"agent-text",
			"agents would read %d bytes in every session, at most %d: put a rule into a check " +
			"(dev/tools/repo-lint, a test, a type) and a description beside its code",
			total,
			AGENT_TEXT_MAX_BYTES,
		)
	}
}

// Every key of config.json has its row in the documentation. (The server's variables have
// theirs by server/config_test.odin.)
lintConfigDocs :: proc(lint: ^Lint, files: []SourceFile, texts: map[string]string) {
	docs, hasDocs := texts[CLIENT_CONFIG_DOCS_PATH]
	config, hasConfig := texts[CLIENT_CONFIG_PATH]
	if !hasDocs || !hasConfig {
		return
	}
	for type in CLIENT_CONFIG_TYPES {
		for key in structKeys(config, type) {
			if slice.contains(CLIENT_CONFIG_NOT_KEYS[:], key.name) {
				continue
			}
			if !strings.contains(docs, fmt.tprintf("%s`", key.name)) &&
			   !strings.contains(docs, fmt.tprintf("%s[]", key.name)) {
				report(
					lint,
					CLIENT_CONFIG_PATH,
					key.line,
					"config-docs",
					"say in %s what %s does",
					CLIENT_CONFIG_DOCS_PATH,
					key.name,
				)
			}
		}
	}
}

// Tests that check.sh does not run, and proofs that dev/live-proof.sh does not, run nowhere.
lintTestsRun :: proc(lint: ^Lint, files: []SourceFile, texts: map[string]string) {
	check, hasCheck := texts[CHECK_PATH]
	proofs, hasProofs := texts[LIVE_PROOF_PATH]
	seen := make(map[string]bool)
	for file in files {
		directory := directoryOf(file.path)
		if hasCheck && strings.has_suffix(file.path, "_test.odin") && !seen[directory] {
			seen[directory] = true
			command := fmt.tprintf("odin test %s ", directory)
			if !strings.contains(check, command) {
				report(lint, file.path, 1, "tests-run", "%s has no %q", CHECK_PATH, command)
			}
		}
		if hasProofs &&
		   directory == "dev" &&
		   file.path != LIVE_PROOF_PATH &&
		   strings.has_suffix(file.path, "-proof.sh") &&
		   !strings.contains(proofs, fmt.tprintf("\t%s ", file.path)) &&
		   !strings.contains(proofs, fmt.tprintf(" %s", file.path)) {
			report(lint, file.path, 1, "tests-run", "%s does not run this proof", LIVE_PROOF_PATH)
		}
	}
}

lintTemplates :: proc(lint: ^Lint, texts: map[string]string) {
	first, hasFirst := texts[TEMPLATE_PATHS[0]]
	second, hasSecond := texts[TEMPLATE_PATHS[1]]
	if !hasFirst || !hasSecond {
		return
	}
	if strings.join(templateItems(first), "\n") != strings.join(templateItems(second), "\n") {
		report(
			lint,
			TEMPLATE_PATHS[1],
			1,
			"templates",
			"its headings and boxes are not those of %s; change both",
			TEMPLATE_PATHS[0],
		)
	}
}

@(private = "file")
templateItems :: proc(text: string) -> []string {
	items := make([dynamic]string)
	rest := text
	for line in strings.split_lines_iterator(&rest) {
		if strings.has_prefix(line, "#") ||
		   strings.has_prefix(line, "- [ ]") && !strings.contains(line, "./dev.sh ci") {
			append(&items, line)
		}
	}
	return items[:]
}
