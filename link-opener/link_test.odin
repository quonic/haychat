package link_opener

import "core:strings"
import "core:testing"

@(test)
testLinkOfArgumentsTakesOneLinkOnly :: proc(t: ^testing.T) {
	good := [?]string {
		"haychat://chat.example.org:12345/join",
		"HayChat://[2001:db8::1]:12345/invite/ABCDE-FGHJK?key=00ff",
		"haychat://",
	}
	for want in good {
		link, ok := linkOfArguments({want})
		testing.expectf(t, ok && link == want, "expected %q passed on, got %q %v", want, link, ok)
	}
	longest := strings.repeat("a", LINK_MAX_BYTES - len(LINK_SCHEME), context.temp_allocator)
	longest = strings.concatenate({LINK_SCHEME, longest}, context.temp_allocator)
	_, longestOK := linkOfArguments({longest})
	testing.expect(t, longestOK, "expected the longest link passed on")

	bad := [?][]string {
		{},
		{""},
		{"haychat:/"},
		{"https://example.org/"},
		{"--headless"},
		{"--config-dir", "haychat://a:1"},
		{"haychat://a:1", "--headless"},
		{"haychat://a:1", "haychat://b:1"},
		{"haychat://a:1\" --headless \""},
		{"haychat://a:1\"b"},
		{"haychat://a:1\\"},
		{"haychat://a:1 b"},
		{"haychat://a:1\nb"},
		{"haychat://a:1\x7f"},
		{"haychat://ä:1"},
		{strings.concatenate({longest, "a"}, context.temp_allocator)},
	}
	for args in bad {
		link, ok := linkOfArguments(args)
		testing.expectf(t, !ok && link == "", "expected %q refused, got %q", args, link)
	}
}

@(test)
testClientCommandLine :: proc(t: ^testing.T) {
	client := clientPathNextTo(
		"C:\\Hay Chat\\ü\\haychat-link-opener.exe",
		context.temp_allocator,
	)
	testing.expectf(t, client == "C:\\Hay Chat\\ü\\haychat-client.exe", "got %q", client)
	folder := folderOf(client)
	testing.expectf(t, folder == "C:\\Hay Chat\\ü\\", "got %q", folder)
	line := clientCommandLine(client, "haychat://a:1/join", context.temp_allocator)
	testing.expectf(
		t,
		line == "\"C:\\Hay Chat\\ü\\haychat-client.exe\" \"haychat://a:1/join\"",
		"got %q",
		line,
	)
}
