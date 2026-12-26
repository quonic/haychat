package repo_lint

import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"

// One file of the repository: its path below the root, with '/', and its text (none for a file that
// is no text of SOURCE_SUFFIXES).
SourceFile :: struct {
	path: string,
	text: string,
}

Lint :: struct {
	findings: [dynamic]string,
}

report :: proc(lint: ^Lint, path: string, line: int, rule: string, format: string, args: ..any) {
	message := fmt.tprintf(format, ..args)
	append(&lint.findings, fmt.aprintf("%s:%d: [%s] %s", path, line, rule, message))
}

sortedFindings :: proc(lint: ^Lint) -> []string {
	slice.sort(lint.findings[:])
	return lint.findings[:]
}

// Every file below the directories that hold the project's, whether git knows it yet or not: the
// dev container has a copy of the tree without git.
repositoryFiles :: proc(root: string) -> (files: []SourceFile, error: string) {
	found := make([dynamic]SourceFile)
	for directory in ROOT_DIRECTORIES {
		collectFiles(&found, root, directory)
	}
	for name in ROOT_FILES {
		data, readErr := os.read_entire_file(joinPath(root, name), context.allocator)
		if readErr != nil {
			return nil, fmt.aprintf("cannot read %s: is %q the repository?", name, root)
		}
		append(&found, SourceFile{path = name, text = string(data)})
	}
	return found[:], ""
}

joinPath :: proc(root, path: string) -> string {
	return strings.concatenate({root, "/", path})
}

@(private = "file")
collectFiles :: proc(found: ^[dynamic]SourceFile, root, directory: string) {
	infos, readErr := os.read_all_directory_by_path(joinPath(root, directory), context.allocator)
	if readErr != nil {
		return
	}
	for info in infos {
		path := joinPath(directory, info.name)
		#partial switch info.type {
		case .Directory:
			collectFiles(found, root, path)
		case .Regular:
			if !hasAnySuffix(path, SOURCE_SUFFIXES[:]) {
				append(found, SourceFile{path = path}) // only that it is there
				continue
			}
			data, fileErr := os.read_entire_file(joinPath(root, path), context.allocator)
			if fileErr == nil {
				append(found, SourceFile{path = path, text = string(data)})
			}
		}
	}
}

hasAnySuffix :: proc(text: string, suffixes: []string) -> bool {
	for suffix in suffixes {
		if strings.has_suffix(text, suffix) {
			return true
		}
	}
	return false
}

// The directory of a path below the root: a package's name in the tables of rules.odin.
directoryOf :: proc(path: string) -> string {
	index := strings.last_index_byte(path, '/')
	return index < 0 ? "" : path[:index]
}

lineOf :: proc(text: string, offset: int) -> int {
	return 1 + strings.count(text[:offset], "\n")
}
