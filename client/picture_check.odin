package client

// `client --picture-check FILE...` (#142): a diagnostic for pictures that do not show, with no
// window, no server and no profile. It runs the picture decoder's check of itself and then each
// file through a decoder, as the chat will, and prints what came as JSON lines. See
// docs/testing-harness.md.

import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"
import "picture"
import "picturehost"

PICTURE_CHECK_FLAG :: "--picture-check"
PICTURE_CHECK_USAGE ::
	"usage: client --picture-check [--box WxH] [FILE...]\n" +
	"  --box WxH   the space each picture is fitted into, in pixels (default 400x300)\n" +
	"Prints one JSON line about the picture decoder and one for each file. Exit status: 0 when\n" +
	"every file showed, 1 when one did not, 2 usage, 3 when there are no pictures here."

@(private = "file")
EXIT_USAGE :: 2
@(private = "file")
EXIT_NO_PICTURES :: 3

pictureCheckRequested :: proc(args: []string) -> bool {
	for arg in args {
		if arg == PICTURE_CHECK_FLAG {
			return true
		}
	}
	return false
}

@(private = "file")
PictureCheckLine :: struct {
	event:                  string,
	file:                   string,
	bytes:                  int,
	format:                 string,
	result:                 string,
	width:                  int,
	height:                 int,
	shown_width:            int,
	shown_height:           int,
	animated:               bool,
	milliseconds:           f64,
	processor_milliseconds: f64,
	memory_mb:              f64,
}

@(private = "file")
printLine :: proc(value: any) {
	data, err := json.marshal(value, allocator = context.temp_allocator)
	if err == nil {
		fmt.println(string(data))
	}
}

pictureCheckMain :: proc(args: []string) -> int {
	boxWidth, boxHeight := 400, 300
	files := make([dynamic]string, context.temp_allocator)
	for index := 0; index < len(args); index += 1 {
		switch args[index] {
		case PICTURE_CHECK_FLAG:
		case "--box":
			index += 1
			widthText, _, heightText := strings.partition(
				index < len(args) ? args[index] : "",
				"x",
			)
			widthOK, heightOK: bool
			boxWidth, widthOK = strconv.parse_int(widthText, 10)
			boxHeight, heightOK = strconv.parse_int(heightText, 10)
			widthOK &&= boxWidth >= 1 && boxWidth <= picture.BOX_SIDE_MAX
			heightOK &&= boxHeight >= 1 && boxHeight <= picture.BOX_SIDE_MAX
			if !widthOK || !heightOK {
				fmt.eprintln(PICTURE_CHECK_USAGE)
				return EXIT_USAGE
			}
		case:
			if strings.has_prefix(args[index], "--") {
				fmt.eprintln(PICTURE_CHECK_USAGE)
				return EXIT_USAGE
			}
			append(&files, args[index])
		}
	}

	woken: sync.Sema
	host: picturehost.Host
	picturehost.Host_init(
		&host,
		{wake = proc(userdata: rawptr) {
				sync.sema_post((^sync.Sema)(userdata))
			}, wakeUserdata = &woken, measure = true},
	)
	defer picturehost.Host_destroy(&host)
	picturehost.Host_check(&host)
	status, webPVersion := picturehost.Host_status(&host)
	for status == .Checking {
		sync.sema_wait(&woken)
		status, webPVersion = picturehost.Host_status(&host)
	}
	libwebp := "missing"
	if webPVersion != 0 {
		libwebp = fmt.tprintf(
			"%d.%d.%d",
			webPVersion >> 16,
			webPVersion >> 8 & 0xff,
			webPVersion & 0xff,
		)
	}
	printLine(struct {
			event:   string,
			status:  string,
			message: string,
			libwebp: string,
		}{"decoder", fmt.tprint(status), picturehost.STATUS_TEXTS[status], libwebp})
	if status != .Ready {
		return EXIT_NO_PICTURES
	}

	allShown := true
	for path in files {
		line := PictureCheckLine {
			event = "picture",
			file  = path,
		}
		allShown &= checkPicture(&host, &woken, &line, boxWidth, boxHeight)
		printLine(line)
	}
	return allShown ? 0 : 1
}

@(private = "file")
toOneDecimal :: proc(value: f64) -> f64 {
	return math.round(value * 10) / 10
}

@(private = "file")
checkPicture :: proc(
	host: ^picturehost.Host,
	woken: ^sync.Sema,
	line: ^PictureCheckLine,
	boxWidth, boxHeight: int,
) -> bool {
	info, statErr := os.stat(line.file, context.temp_allocator)
	line.bytes = int(info.size)
	switch {
	case statErr != nil || info.type != .Regular:
		line.result = "NotAFile"
		return false
	case info.size > picture.FILE_BYTES_MAX:
		line.result = fmt.tprint(picturehost.Outcome.TooLarge)
		return false
	}
	file, readErr := os.read_entire_file(line.file, context.allocator)
	defer delete(file)
	if readErr != nil {
		line.result = "NotReadable"
		return false
	}
	_ = picturehost.Host_submit(
		host,
		{mode = .Show, file = file, boxWidth = boxWidth, boxHeight = boxHeight},
	)
	result, taken := picturehost.Host_take(host)
	for !taken {
		sync.sema_wait(woken)
		result, taken = picturehost.Host_take(host)
	}
	defer delete(result.pixels)
	line.result = fmt.tprint(result.outcome)
	line.format = fmt.tprint(result.format)
	line.width, line.height = result.realWidth, result.realHeight
	line.shown_width, line.shown_height = result.width, result.height
	line.animated = result.animated
	line.milliseconds = toOneDecimal(time.duration_milliseconds(result.usage.duration))
	line.processor_milliseconds = toOneDecimal(time.duration_milliseconds(result.usage.processor))
	line.memory_mb = toOneDecimal(f64(result.usage.memoryBytes) / (1 << 20))
	return result.outcome == .Shown
}
