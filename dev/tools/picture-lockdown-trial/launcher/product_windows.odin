package trial_launcher

// HayChat's own picture decoder, started by HayChat's own code (client/picturehost): what the trial
// found, as it went into HayChat (#142, I2). The trial's decoder shows what a lock-down refuses;
// this one shows whether the finished one works on this computer.

import "../../../../client/picture"
import "../../../../client/picturehost"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:time"

PRODUCT_NAME :: picture.PROGRAM_NAME + ".exe"

@(private = "file")
PATIENCE :: 30 * time.Second
@(private = "file")
STARTS :: 200
@(private = "file")
PLAYED_MAX :: 3

@(private = "file")
Example :: struct {
	name: string,
	mode: picture.Mode,
	file: []u8,
}
@(private = "file", rodata)
EXAMPLES := [?]Example {
	{"PNG", .Show, #load("../../../../picture-decoder/testdata/check.png")},
	{"JPEG", .Show, #load("../../../../picture-decoder/testdata/check.jpg")},
	{"GIF", .Show, #load("../../../../picture-decoder/testdata/check.gif")},
	{"WebP", .Show, #load("../../../../picture-decoder/testdata/check.webp")},
	{"a GIF that plays", .Play, #load("../../../../picture-decoder/testdata/gif-background.gif")},
}

// Whether there was a decoder to try.
showProduct :: proc(ownFolder, temporaryFolder: string) -> bool {
	say("\n== HayChat's own picture decoder, started as HayChat starts it\n")
	path := strings.concatenate({ownFolder, "\\", PRODUCT_NAME})
	if !os.is_file(path) {
		expect(false, PRODUCT_NAME + " is beside this program")
		return false
	}
	// What HayChat would write to its log belongs to the result.
	logPath := strings.concatenate({temporaryFolder, "\\log.txt"})
	log, logError := os.open(logPath, {.Write, .Create, .Trunc})
	console := os.stderr
	if logError == nil {
		os.stderr = log
	}
	ready, shown := checkProduct(path)
	os.stderr = console
	if logError == nil {
		os.close(log)
		text, _ := os.read_entire_file(logPath, context.allocator)
		for line in strings.split_lines_iterator((^string)(&text)) {
			say("its log: %s", line)
		}
		os.remove(logPath)
	}
	expect(ready, "HayChat's own decoder is locked down and ready")
	expect(shown, "HayChat's own decoder shows PNG, JPEG, GIF and WebP pictures")
	return true
}

@(private = "file")
checkProduct :: proc(path: string) -> (ready, shown: bool) {
	host: picturehost.Host
	picturehost.Host_init(&host, {decoderPath = path, measure = true})
	defer picturehost.Host_destroy(&host)
	begun := time.tick_now()
	picturehost.Host_check(&host)
	status, webPVersion := picturehost.Host_status(&host)
	for status == .Checking && time.tick_since(begun) < PATIENCE {
		time.sleep(5 * time.Millisecond)
		status, webPVersion = picturehost.Host_status(&host)
	}
	say(
		"its check: %v after %.0f ms, libwebp %d.%d.%d",
		status,
		msSince(begun),
		webPVersion >> 16,
		webPVersion >> 8 & 0xff,
		webPVersion & 0xff,
	)
	if status != .Ready {
		return
	}
	ready, shown = true, true
	for example in EXAMPLES {
		job := picturehost.Job {
			mode      = example.mode,
			file      = example.file,
			boxWidth  = 64,
			boxHeight = 64,
		}
		id := picturehost.Host_submit(&host, job)
		result := takeResult(&host)
		played := 0
		if example.mode == .Play {
			for result.outcome == .Shown && played < PLAYED_MAX {
				played += 1
				picturehost.Host_next(&host, id)
				result = takeResult(&host)
			}
			picturehost.Host_cancel(&host, id)
			takeResult(&host)
		}
		say(
			"%s: %v%s",
			example.name,
			result.outcome,
			played > 0 ? fmt.tprintf(", %d more pictures", played) : "",
		)
		shown &&= result.outcome == .Shown
	}

	count := 0
	slowest: time.Duration
	for _ in 0 ..< STARTS {
		job := picturehost.Job {
			mode      = .Show,
			file      = EXAMPLES[0].file,
			boxWidth  = 64,
			boxHeight = 64,
		}
		picturehost.Host_submit(&host, job)
		result := takeResult(&host)
		count += int(result.outcome == .Shown)
		slowest = max(slowest, result.usage.duration)
	}
	say(
		"%d of %d starts showed a small picture, the slowest after %.0f ms",
		count,
		STARTS,
		time.duration_milliseconds(slowest),
	)
	shown &&= count == STARTS
	return
}

// Without its pixels. TimedOut when nothing comes.
@(private = "file")
takeResult :: proc(host: ^picturehost.Host) -> picturehost.Result {
	begun := time.tick_now()
	for time.tick_since(begun) < PATIENCE {
		if result, ok := picturehost.Host_take(host); ok {
			delete(result.pixels)
			result.pixels = nil
			return result
		}
		time.sleep(time.Millisecond)
	}
	return {outcome = .TimedOut}
}
