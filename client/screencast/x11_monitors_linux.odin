#+build linux
package screencast

// The monitors of an X display as RandR knows them at the moment of the call, for the monitor
// picker and screen:x11:N. SDL's own list goes stale: it reads a display's place and mode again
// only when an output comes or goes, so a monitor that was moved, or got another mode, keeps its
// old bounds there until the program restarts (#236).

import "core:c"
import "core:fmt"
import "core:math"
import "core:strings"

// RandR's Connection.
@(private)
X11_RR_DISCONNECTED :: 1
// SDL reads this much of the EDID too; the base block has 128 bytes.
@(private)
X11_EDID_SIZE :: 128
// The longest part of a name that is shown; the size in inches has room behind it.
@(private)
X11_MONITOR_NAME_MAX :: 48

// One monitor that is on. output is what x11Open finds it again by, wherever it is then; 0 is the
// whole root window.
X11ListedMonitor :: struct {
	output:     c.ulong,
	rect:       X11Rect,
	nameBuffer: [64]u8,
	nameLength: int,
}

X11ListResult :: enum {
	Listed,
	// No libXrandr, or a server without RandR 1.3.
	NoRandR,
	// No connection, or the monitors kept changing while they were read.
	Failed,
}

// x11ListMonitors reads the monitors of displayName (empty: $DISPLAY) into monitors: the primary
// one first, then in the server's order. Monitors that mirror each other are one entry each. A
// server without a monitor that is on has one entry, the whole root window.
x11ListMonitors :: proc(
	displayName: string,
	monitors: []X11ListedMonitor,
) -> (
	count: int,
	result: X11ListResult,
) {
	capture: X11Capture
	defer x11Close(&capture)
	message: [256]u8
	if _, ok := x11Connect(&capture, displayName, message[:]); !ok {
		return 0, .Failed
	}
	if !x11StartRandR(&capture) {
		return 0, .NoRandR
	}
	buffer: [X11_MONITORS_MAX]X11Monitor
	read, readable := x11ReadMonitors(&capture, buffer[:])
	if !readable {
		return 0, .Failed
	}
	resources := capture.xrandr.RRGetScreenResourcesCurrent(capture.display, capture.root)
	if resources == nil {
		return 0, .Failed
	}
	defer capture.xrandr.RRFreeScreenResources(resources)
	primary := capture.xrandr.RRGetOutputPrimary(capture.display, capture.root)
	for primaryPass in ([?]bool{true, false}) {
		for monitor in read {
			if (monitor.output == primary) != primaryPass || count == len(monitors) {
				continue
			}
			listed := X11ListedMonitor {
				output = monitor.output,
				rect   = monitor.rect,
			}
			if x11NameMonitor(&capture, resources, &listed) {
				monitors[count] = listed
				count += 1
			}
		}
	}
	if count == 0 && len(monitors) > 0 {
		// It has no output, so a share opens it by its place in the list: when a monitor comes on
		// between the list and the click, that monitor is shared instead.
		width, height, ok := x11RootSize(&capture)
		if !ok {
			return 0, .Failed
		}
		monitors[0] = {
			rect = {0, 0, width, height},
		}
		count = 1
	}
	return count, .Listed
}

X11ListedMonitor_name :: proc(monitor: ^X11ListedMonitor) -> string {
	return string(monitor.nameBuffer[:monitor.nameLength])
}

// Names the monitor as SDL does: the product name of its EDID, or else its output's name, and the
// diagonal in inches. False when nothing is connected there any more.
@(private)
x11NameMonitor :: proc(
	capture: ^X11Capture,
	resources: ^XRRScreenResources,
	monitor: ^X11ListedMonitor,
) -> bool {
	info := capture.xrandr.RRGetOutputInfo(capture.display, resources, monitor.output)
	if info == nil {
		return false
	}
	defer capture.xrandr.RRFreeOutputInfo(info)
	if info.connection == X11_RR_DISCONNECTED {
		return false
	}
	name := string(info.name[:info.nameLength])
	cleaned: [X11_MONITOR_NAME_MAX]u8
	edid: [^]u8
	type, items, bytesAfter: c.ulong
	format: c.int
	// Only an atom that is there already: without it no output has an EDID.
	property := capture.x11.InternAtom(capture.display, "EDID", true)
	if property != 0 &&
	   capture.xrandr.RRGetOutputProperty(
		   capture.display,
		   monitor.output,
		   property,
		   0,
		   X11_EDID_SIZE / 4,
		   false,
		   false,
		   0, // AnyPropertyType
		   &type,
		   &format,
		   &items,
		   &bytesAfter,
		   &edid,
	   ) ==
		   0 &&
	   edid != nil {
		if format == 8 {
			if product := x11EDIDName(edid[:items]); len(product) > 0 {
				name = product
			}
		}
	}
	defer if edid != nil {
		_ = capture.x11.Free(edid)
	}
	width, height := f64(info.widthMM), f64(info.heightMM)
	inches := int(math.sqrt(width * width + height * height) / 25.4 + 0.5)
	name = x11CleanName(cleaned[:], name)
	text: string
	if inches > 0 {
		text = fmt.bprintf(monitor.nameBuffer[:], `%s %d"`, name, inches)
	} else {
		text = fmt.bprint(monitor.nameBuffer[:], name)
	}
	monitor.nameLength = len(text)
	return true
}

// The start of a name from a device or a driver, for the window and JSON lines: such names are
// ASCII, and every other byte (control characters, NUL, half a character of another encoding) is
// a question mark in it. So a name that is cut off stays valid UTF-8.
@(private)
x11CleanName :: proc(buffer: []u8, name: string) -> string {
	length := copy(buffer, name)
	for &character in buffer[:length] {
		if character < ' ' || character > '~' {
			character = '?'
		}
	}
	return string(buffer[:length])
}

// The product name in an EDID's base block (the descriptor with the tag 0xFC), empty without one.
@(private)
x11EDIDName :: proc(edid: []u8) -> string {
	if len(edid) < X11_EDID_SIZE {
		return ""
	}
	for offset := 54; offset < 126; offset += 18 {
		descriptor := edid[offset:][:18]
		if descriptor[0] == 0 && descriptor[1] == 0 && descriptor[3] == 0xfc {
			text, _, _ := strings.partition(string(descriptor[5:]), "\n")
			return strings.trim_space(text)
		}
	}
	return ""
}
