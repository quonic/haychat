#+build linux
package main

// A fake xdg-desktop-portal for dev/screencast-pipewire-check.sh (#210): client/screencast's
// mock ScreenCast portal (portalmock) on its own private dbus-daemon, whose OpenPipeWireRemote
// connects to a PipeWire socket and whose Start names a given node, so the client's
// screen:portal source can be checked against a private PipeWire without the real portal or
// any real screen. Never run it against the host's session.
//
// Usage: screencast-fake-portal --node ID --remote PATH [--size WxH] [--dir DIR]
// Prints "address=ADDRESS" (the bus to pass to `client --screen-check --bus`) and then reads
// commands on stdin: "close" sends the session's Closed signal (the user stopped sharing from
// the desktop) and prints "closed"; "record" prints what the client asked for; end of input
// stops it.

import "core:bufio"
import "core:fmt"
import "core:io"
import "core:os"
import "core:strconv"
import "core:strings"
import "../../../client/screencast/portalmock"

main :: proc() {
	config := portalmock.CONFIG_DEFAULT
	directory := "/tmp"
	args := os.args[1:]
	for index := 0; index < len(args); index += 1 {
		value := index + 1 < len(args) ? args[index + 1] : ""
		ok := true
		switch args[index] {
		case "--node":
			node, nodeOK := strconv.parse_uint(value)
			config.nodeID = u32(node)
			ok = nodeOK && node > 0
		case "--remote":
			config.remotePath = value
			ok = len(value) > 0
		case "--size":
			widthText, _, heightText := strings.partition(value, "x")
			width, widthOK := strconv.parse_int(widthText)
			height, heightOK := strconv.parse_int(heightText)
			config.width = i32(width)
			config.height = i32(height)
			ok = widthOK && heightOK
		case "--dir":
			directory = value
		case:
			ok = false
		}
		if !ok {
			fmt.eprintfln("screencast-fake-portal: bad argument %s %s", args[index], value)
			os.exit(2)
		}
		index += 1
	}
	if config.nodeID == 0 || len(config.remotePath) == 0 {
		fmt.eprintln(
			"usage: screencast-fake-portal --node ID --remote PATH [--size WxH] [--dir DIR]",
		)
		os.exit(2)
	}
	bus: portalmock.Bus
	started, reason := portalmock.start(&bus, config, directory)
	if !started {
		fmt.eprintfln("screencast-fake-portal: %s", reason)
		os.exit(1)
	}
	defer portalmock.stop(&bus)
	fmt.printfln("address=%s", bus.address)
	os.flush(os.stdout)

	reader: bufio.Reader
	bufio.reader_init(&reader, os.to_stream(os.stdin))
	defer bufio.reader_destroy(&reader)
	for {
		line, err := bufio.reader_read_string(&reader, '\n')
		defer delete(line)
		switch strings.trim_space(line) {
		case "close":
			portalmock.emitClosed(&bus)
			fmt.println("closed")
		case "record":
			record := portalmock.snapshot(&bus)
			fmt.printfln(
				"record create=%d select=%d start=%d remote=%d sessionClose=%d types=%d " +
				"cursor=%d persist=%d token=%s",
				record.createCalls,
				record.selectCalls,
				record.startCalls,
				record.openRemoteCalls,
				record.sessionCloseCalls,
				record.types,
				record.cursorMode,
				record.persistMode,
				portalmock.Record_restoreToken(&record),
			)
		}
		os.flush(os.stdout)
		if err == io.Error.EOF || err != nil {
			break
		}
	}
}
