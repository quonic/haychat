package repo_lint

import "core:slice"
import "core:strings"

// A package whose tests could reach the user's session takes them out of its reach
// (client/testhost).
lintTestHost :: proc(lint: ^Lint, files: []SourceFile) {
	reaches := make(map[string]bool)
	guarded := make(map[string]bool)
	tests := make(map[string]string)
	for file in files {
		if !strings.has_prefix(file.path, "client") || !strings.has_suffix(file.path, ".odin") {
			continue
		}
		directory := directoryOf(file.path)
		if strings.has_suffix(file.path, "_test.odin") && directory not_in tests {
			tests[directory] = file.path
		}
		rest := file.text
		for line in strings.split_lines_iterator(&rest) {
			if !strings.has_prefix(line, "import ") {
				continue
			}
			for ending in HOST_IMPORTS {
				reaches[directory] |= strings.has_suffix(line, ending)
			}
			guarded[directory] |= strings.has_suffix(line, "testhost\"")
		}
	}
	directories, _ := slice.map_keys(tests)
	for directory in directories {
		if reaches[directory] && !guarded[directory] {
			report(
				lint,
				tests[directory],
				1,
				"test-host",
				"these tests could open the user's microphone, screen or session bus: import _ %s",
				TEST_HOST_DIRECTORY,
			)
		}
	}
}
