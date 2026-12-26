package repo_lint

// repo-lint: the project's rules that neither the compiler nor a test can see, read from the
// parsed code instead of written down for people to remember. check.sh runs it, and on its own it
// takes about a second:
//
//   ./dev/lint.sh [--update]            (or: odin run dev/tools/repo-lint -- [--update] [ROOT])
//
// --update writes dev/shapes.lock again after a version was raised (shapes.odin).
//
// Every finding is one line, "FILE:LINE: [RULE] what is wrong; what to do instead", and any
// finding makes it exit 1. rules.odin has the tables: to add a rule of the kind "only X may call
// Y" add a row there. A rule must hold for the whole repository when it is added, and
// repo_lint_test.odin has code that breaks each one.
//
// What it does not see: a call through a variable that holds the procedure, and anything that a
// name in another package hides behind an alias of its own.

import "core:fmt"
import "core:os"
import "core:strings"

main :: proc() {
	root := "."
	update := false
	for argument in os.args[1:] {
		if argument == "--update" {
			update = true
		} else {
			root = argument
		}
	}
	files, filesErr := repositoryFiles(root)
	if filesErr != "" {
		fmt.eprintln(filesErr)
		os.exit(2)
	}
	lint: Lint
	if update {
		updateShapes(&lint, root, files)
		return
	}
	lintFiles(&lint, files)
	for finding in sortedFindings(&lint) {
		fmt.eprintln(finding)
	}
	if len(lint.findings) > 0 {
		fmt.eprintfln("repo-lint: %d findings", len(lint.findings))
		os.exit(1)
	}
	fmt.printfln("repo-lint: %d files, nothing found", len(files))
}

// Writes the lock, unless the shapes changed under the version it has.
updateShapes :: proc(lint: ^Lint, root: string, files: []SourceFile) {
	lintShapes(lint, files)
	refused := false
	for finding in sortedFindings(lint) {
		if !strings.has_suffix(finding, "--update") {
			fmt.eprintln(finding)
			refused = true
		}
	}
	if refused {
		os.exit(1)
	}
	path := joinPath(root, SHAPES_LOCK_PATH)
	if err := os.write_entire_file(path, shapesText(lint, files)); err != nil {
		fmt.eprintfln("cannot write %s: %v", path, err)
		os.exit(2)
	}
	fmt.printfln("wrote %s", SHAPES_LOCK_PATH)
}
