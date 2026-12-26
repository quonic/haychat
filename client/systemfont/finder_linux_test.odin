#+build linux
package systemfont

import _ "../testhost"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import "testfont"

// fontconfig with nothing but a test's own fonts. Without the library the test skips;
// HAYCHAT_REQUIRE_SYSTEM_FONT_TESTS=1 (check.sh sets it) makes that a failure.
SYSTEM_FONT_TEST_REQUIRE_ENV :: "HAYCHAT_REQUIRE_SYSTEM_FONT_TESTS"

@(test)
testFontconfig :: proc(t: ^testing.T) {
	fontconfig := new(Fontconfig)
	defer fontconfigDestroy(fontconfig)
	if !fontconfigLoad(fontconfig) {
		if os.get_env(SYSTEM_FONT_TEST_REQUIRE_ENV, context.temp_allocator) == "1" {
			testing.fail_now(t, FONTCONFIG_LIBRARY + " is required")
		}
		fmt.println("[SKIP] no", FONTCONFIG_LIBRARY)
		return
	}
	directory := testDirectory()
	defer os.remove_all(directory)
	regular, bold := testPath(directory, "regular.ttf"), testPath(directory, "bold.ttf")
	hebrew := testPath(directory, "hebrew.ttf")
	testfont.write(regular, {'中', '国'}, 500)
	testfont.write(bold, {'中', '国'}, 500, bold = true)
	testfont.write(hebrew, {'א'}, 500)
	fontconfig.config = fontconfig.ConfigCreate()
	for name in ([]string{regular, bold, hebrew}) {
		path := strings.clone_to_cstring(name, context.temp_allocator)
		added := fontconfig.ConfigAppFontAddFile(fontconfig.config, path)
		testing.expectf(t, bool(added), "expected %q taken", name)
	}

	file, ok := fontconfigFind(fontconfig, '国', .ChineseSimplified, false)
	testing.expectf(t, ok && file == {regular, 0}, "expected the regular font, got %v", file)
	file, ok = fontconfigFind(fontconfig, '国', .Japanese, true)
	testing.expectf(t, ok && file == {bold, 0}, "expected the bold font, got %v", file)
	file, ok = fontconfigFind(fontconfig, 'א', .Any, true)
	testing.expectf(t, ok && file == {hebrew, 0}, "expected the Hebrew font, got %v", file)
	// fontconfig names its best match even so.
	file, ok = fontconfigFind(fontconfig, 'ก', .Any, false)
	testing.expectf(t, !ok, "expected no font with a Thai letter, got %v", file)
	free_all(context.temp_allocator)
}

// A system without fontconfig: no fonts, and it is said once.
@(test)
testFontconfigIsMissing :: proc(t: ^testing.T) {
	fontconfig := new(Fontconfig)
	defer fontconfigDestroy(fontconfig)
	testing.expect(t, !fontconfigLoad(fontconfig, "libhaychat-nothing.so.1"), "expected no library")
	_, ok := fontconfigFind(fontconfig, '国', .Any, false)
	testing.expect(t, !ok, "expected no font without the library")
}
