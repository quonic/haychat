package voice_check

// voice-check: checks a recorded voice file for a test tone, with the same Goertzel analysis
// the client's voice tests use (client/toneanalysis, voice-rooms-design.md 6.1 and 6.2), so
// the live voice proof needs neither sox nor numpy.
//
//   odin run dev/tools/voice-check -- FILE --freq 440 --tolerance 5 --min-seconds 3
//   odin run dev/tools/voice-check -- --write-tone FILE --freq 440 --seconds 8
//   odin run dev/tools/voice-check -- --write-noisy-tone FILE --freq 440 --seconds 30
//   odin run dev/tools/voice-check -- FILE --freq 440 --min-seconds 1 --max-floor -60
//   odin run dev/tools/voice-check -- FILE --freq 440 --tone-level 5 --max-level -40
//   odin run dev/tools/voice-check -- FILE --channels 2 --channel 2 --freq 660 --pause 3
//
// The noisy tone (#170, noise suppression) is tone bursts (--burst seconds on, --gap seconds
// off) over white noise at --noise-db dBFS RMS, from a fixed seed (toneanalysis.NoisyTone).
// --max-floor and --min-floor check the recording's noise floor: the 25th percentile of its
// 20 ms block levels between the first and last tone-loud block, which lies in the gaps.
// --bursts N (#345, delay given back) checks that there are N bursts or more before the last one
// and that none of them is shorter than --burst: one frame missing in a burst shows. It names every
// burst that is.
//
// --pause S (#226, the sound of a shared screen) checks the longest silence between two stretches
// of tone: it has to be S seconds, give or take PAUSE_TOLERANCE_SECONDS.
//
// --tone-level S (#171, echo cancellation) measures instead of checking: the RMS level of
// --freq alone (toneanalysis.toneLevelDB) over the last S seconds, which reads an echo's
// residual even next to a louder near-end tone at another frequency. --max-level and
// --min-level make it pass or fail.
//
// Files are raw F32LE samples at 48 kHz, the format of the client's file sink and source
// (mono) and of SDL's disk audio driver (interleaved, so pass --channels 2 for a playback
// device's output; --channel N says which one is analysed, the first without it). It prints one
// line with the measured frequency, level and SNR, and exits 0 when the tone passes, 1 when it does
// not, and 2 on a usage or file error.

import "../../../client/toneanalysis"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:strconv"

EXIT_PASS :: 0
EXIT_FAIL :: 1
EXIT_USAGE :: 2
DEFAULT_RATE :: 48000
DEFAULT_AMPLITUDE :: 0.5
MAX_CHANNELS :: 8
MAX_TONE_SECONDS :: 600
FREQ_RANGE_ERROR :: "--freq must be inside the analyser's scan range (50 to 4050 Hz)"
#assert(toneanalysis.SCAN_MIN_HZ == 50 && toneanalysis.SCAN_MAX_HZ == 4050, "update USAGE")

USAGE ::
	"usage: voice-check FILE --freq HZ [--tolerance HZ] [--min-seconds S] [--amplitude A]\n" +
	"                   [--level-tolerance DB] [--min-snr DB] [--channels N] [--rate HZ]\n" +
	"                   [--max-floor DB] [--min-floor DB] [--bursts N --burst S]\n" +
	"                   [--channel N] [--pause S]\n" +
	"       voice-check --write-tone FILE --freq HZ --seconds S [--amplitude A]\n" +
	"                   [--channels N] [--rate HZ]\n" +
	"       voice-check --write-noisy-tone FILE --freq HZ --seconds S [--amplitude A]\n" +
	"                   [--noise-db DB] [--burst S] [--gap S]\n" +
	"       voice-check FILE --freq HZ --tone-level S [--max-level DB] [--min-level DB]\n" +
	"                   [--channels N] [--channel N] [--rate HZ]\n" +
	"  FILE                raw F32LE samples (the client's file sink: mono, 48 kHz)\n" +
	"  --freq HZ           the expected tone, 50 to 4050 Hz (the analyser's scan range)\n" +
	"  --tolerance HZ      how far the dominant frequency may be off (default 5)\n" +
	"  --min-seconds S     the shortest stretch of tone that passes (default 1)\n" +
	"  --amplitude A       the source's peak amplitude, which sets the expected level\n" +
	"                      (default 0.5, -9 dBFS RMS)\n" +
	"  --level-tolerance DB  how far the RMS level may be off (default 6)\n" +
	"  --min-snr DB        the tone bin over the median bin (default 20)\n" +
	"  --channels N        interleaved channels in FILE (default 1)\n" +
	"  --channel N         the one that is analysed (default 1, the first)\n" +
	"  --rate HZ           sample rate (default 48000)\n" +
	"  --write-tone FILE   write a tone instead (for SDL_AUDIO_DISK_INPUT_FILE)\n" +
	"  --write-noisy-tone FILE  write tone bursts over white noise instead (mono)\n" +
	"  --noise-db DB       the noise's RMS level (default -34 dBFS)\n" +
	"  --burst S, --gap S  seconds of tone, then of noise alone (default 1.5 and 1)\n" +
	"  --max-floor DB      fail when the noise floor between the bursts is above DB\n" +
	"  --min-floor DB      fail when it is below DB (the noise must be there)\n" +
	"  --bursts N          fail with fewer than N bursts, or one shorter than --burst S\n" +
	"  --pause S           fail unless the longest pause between tones is S seconds (+-0.03)\n" +
	"  --tone-level S      print the level of --freq alone over the last S seconds instead\n" +
	"  --max-level DB, --min-level DB  fail when that level is above or below DB"

Options :: struct {
	path:             string,
	writeTone:        bool,
	freq:             f64,
	toleranceHz:      f64,
	minSeconds:       f64,
	amplitude:        f64,
	levelTolerance:   f64,
	minSNR:           f64,
	channels:         int,
	channel:          int, // from 1 on
	rate:             f64,
	seconds:          f64,
	writeNoisyTone:   bool,
	noiseDB:          f64,
	burstSeconds:     f64,
	gapSeconds:       f64,
	maxFloor:         Maybe(f64),
	minFloor:         Maybe(f64),
	// --bursts N: how many whole bursts of burstSeconds there must be (0: do not check them).
	bursts:           int,
	// --pause S: how long the longest pause between two tones has to be (0: do not check it).
	pauseSeconds:     f64,
	// --tone-level S: seconds at the end of FILE to measure (0: check the tone instead).
	toneLevelSeconds: f64,
	maxLevel:         Maybe(f64),
	minLevel:         Maybe(f64),
}

DEFAULT_NOISE_DB :: -34.0
DEFAULT_BURST_SECONDS :: 1.5
DEFAULT_GAP_SECONDS :: 1.0
// For the edges of the tones. Half of what a listener buffers, so sound that plays at once after a
// pause shows.
PAUSE_TOLERANCE_SECONDS :: 0.03
// The noisy tone's seed; any fixed value works, this one names the issue.
NOISY_TONE_SEED :: 170

// Parses the arguments after the program name. Returns a static error message on failure.
parseOptions :: proc(args: []string) -> (options: Options, err: string) {
	options = {
		toleranceHz    = toneanalysis.TOLERANCE_HZ,
		minSeconds     = 1,
		amplitude      = DEFAULT_AMPLITUDE,
		levelTolerance = toneanalysis.RMS_TOLERANCE_DB,
		minSNR         = toneanalysis.MIN_SNR_DB,
		channels       = 1,
		channel        = 1,
		rate           = DEFAULT_RATE,
		noiseDB        = DEFAULT_NOISE_DB,
		burstSeconds   = DEFAULT_BURST_SECONDS,
		gapSeconds     = DEFAULT_GAP_SECONDS,
	}
	for index := 0; index < len(args); index += 1 {
		arg := args[index]
		if len(arg) == 0 || arg[0] != '-' {
			if len(options.path) > 0 {
				return {}, "more than one FILE"
			}
			options.path = arg
			continue
		}
		if index + 1 >= len(args) {
			return {}, "missing value for an option"
		}
		index += 1
		value := args[index]
		if arg == "--write-tone" || arg == "--write-noisy-tone" {
			if len(options.path) > 0 {
				return {}, "more than one FILE"
			}
			options.path = value
			options.writeTone = true
			options.writeNoisyTone = arg == "--write-noisy-tone"
			continue
		}
		number, ok := strconv.parse_f64(value)
		if !ok {
			return {}, "option values must be numbers"
		}
		switch arg {
		case "--freq":
			ok = number > 0 && number < 24000
			options.freq = number
		case "--tolerance":
			ok = number > 0
			options.toleranceHz = number
		case "--min-seconds":
			ok = number >= 0
			options.minSeconds = number
		case "--amplitude":
			ok = number > 0 && number <= 1
			options.amplitude = number
		case "--level-tolerance":
			ok = number > 0
			options.levelTolerance = number
		case "--min-snr":
			ok = number > 0
			options.minSNR = number
		case "--channels":
			ok = number >= 1 && number <= MAX_CHANNELS && number == f64(int(number))
			options.channels = int(number)
		case "--channel":
			ok = number >= 1 && number <= MAX_CHANNELS && number == f64(int(number))
			options.channel = int(number)
		case "--pause":
			ok = number > 0 && number <= MAX_TONE_SECONDS
			options.pauseSeconds = number
		case "--rate":
			ok = number >= 8000 && number <= 192000
			options.rate = number
		case "--seconds":
			ok = number > 0 && number <= MAX_TONE_SECONDS
			options.seconds = number
		case "--noise-db":
			ok = number >= -120 && number < 0
			options.noiseDB = number
		case "--burst":
			ok = number > 0 && number <= MAX_TONE_SECONDS
			options.burstSeconds = number
		case "--bursts":
			ok = number >= 1 && number == f64(int(number))
			options.bursts = int(number)
		case "--gap":
			ok = number >= 0 && number <= MAX_TONE_SECONDS
			options.gapSeconds = number
		case "--max-floor":
			ok = number <= 0
			options.maxFloor = number
		case "--min-floor":
			ok = number <= 0
			options.minFloor = number
		case "--tone-level":
			ok = number > 0 && number <= MAX_TONE_SECONDS
			options.toneLevelSeconds = number
		case "--max-level":
			ok = number <= 0
			options.maxLevel = number
		case "--min-level":
			ok = number <= 0
			options.minLevel = number
		case:
			return {}, "unknown option"
		}
		if !ok {
			return {}, "an option value is out of range"
		}
	}
	switch {
	case len(options.path) == 0:
		return {}, "missing FILE"
	case options.freq == 0:
		return {}, "--freq is required"
	case options.writeTone && options.seconds == 0:
		return {}, "--write-tone needs --seconds"
	case options.channel > options.channels:
		return {}, "--channel is above --channels"
	case options.rate / 2 <= options.freq:
		return {}, "--freq must be below half of --rate"
	case !options.writeTone &&
	     (options.freq < toneanalysis.SCAN_MIN_HZ || options.freq > toneanalysis.SCAN_MAX_HZ):
		// The analyser only looks for the dominant tone in this band, so a check outside it
		// would always fail for a reason that has nothing to do with the recording.
		return {}, FREQ_RANGE_ERROR
	}
	return options, ""
}

writeToneFile :: proc(options: Options) -> int {
	frames := int(options.seconds * options.rate)
	mono := make([]f32, frames)
	defer delete(mono)
	if options.writeNoisyTone {
		toneanalysis.writeNoisyTone(
			mono,
			options.rate,
			{
				hz = options.freq,
				amplitude = options.amplitude,
				noiseRMSDB = options.noiseDB,
				burstSeconds = options.burstSeconds,
				gapSeconds = options.gapSeconds,
				seed = NOISY_TONE_SEED,
			},
		)
	} else {
		toneanalysis.writeTone(mono, options.rate, options.freq, options.amplitude)
	}
	samples := make([]f32, frames * options.channels)
	defer delete(samples)
	for sample, index in mono {
		for channel in 0 ..< options.channels {
			samples[index * options.channels + channel] = sample
		}
	}
	if err := os.write_entire_file(options.path, mem.slice_to_bytes(samples)); err != nil {
		fmt.eprintfln("voice-check: cannot write %s: %v", options.path, err)
		return EXIT_USAGE
	}
	fmt.printfln(
		"voice-check: wrote %.2f s of %.2f Hz at amplitude %.2f to %s " +
		"(F32LE, %d channel(s), %.0f Hz)",
		options.seconds,
		options.freq,
		options.amplitude,
		options.path,
		options.channels,
		options.rate,
	)
	return EXIT_PASS
}

// --tone-level: the level of --freq alone over the file's last toneLevelSeconds.
measureToneLevel :: proc(options: Options) -> int {
	bytes, readErr := os.read_entire_file_from_path(options.path, context.allocator)
	if readErr != nil {
		fmt.eprintfln("voice-check: cannot read %s: %v", options.path, readErr)
		return EXIT_USAGE
	}
	defer delete(bytes)
	interleaved := mem.slice_data_cast([]f32, bytes[:len(bytes) / 4 * 4])
	frames := len(interleaved) / options.channels
	wanted := min(int(options.toneLevelSeconds * options.rate), frames)
	samples := make([]f32, wanted)
	defer delete(samples)
	for &sample, index in samples {
		sample = interleaved[(frames - wanted + index) * options.channels + options.channel - 1]
	}
	level, blocks := toneanalysis.toneLevelDB(samples, options.rate, options.freq)
	free_all(context.temp_allocator)
	failure := ""
	if maxLevel, has := options.maxLevel.?; has && level > maxLevel {
		failure = "the tone is above --max-level"
	}
	if minLevel, has := options.minLevel.?; has && level < minLevel {
		failure = "the tone is below --min-level"
	}
	fmt.printfln(
		"voice-check: %s %s: %.2f Hz at %.2f dBFS RMS over the last %.2f s (%d block(s); " +
		"max %v, min %v)",
		len(failure) == 0 ? "PASS" : "FAIL",
		options.path,
		options.freq,
		level,
		f64(wanted) / options.rate,
		blocks,
		options.maxLevel,
		options.minLevel,
	)
	if len(failure) > 0 || blocks == 0 {
		fmt.printfln("voice-check: %s", blocks == 0 ? "the file is too short" : failure)
		return EXIT_FAIL
	}
	return EXIT_PASS
}

checkFile :: proc(options: Options) -> int {
	bytes, readErr := os.read_entire_file_from_path(options.path, context.allocator)
	if readErr != nil {
		fmt.eprintfln("voice-check: cannot read %s: %v", options.path, readErr)
		return EXIT_USAGE
	}
	defer delete(bytes)
	interleaved := mem.slice_data_cast([]f32, bytes[:len(bytes) / 4 * 4])
	frames := len(interleaved) / options.channels
	samples := make([]f32, frames)
	defer delete(samples)
	for &sample, index in samples {
		sample = interleaved[index * options.channels + options.channel - 1]
	}

	expectedRMSDB := toneanalysis.sineRMSDB(options.amplitude)
	check := toneanalysis.checkRecording(
		samples,
		options.rate,
		{
			targetHz = options.freq,
			expectedRMSDB = expectedRMSDB,
			toleranceHz = options.toleranceHz,
			minSNRDB = options.minSNR,
			rmsToleranceDB = options.levelTolerance,
		},
		options.minSeconds,
	)
	activeLevel := expectedRMSDB - toneanalysis.ACTIVE_BELOW_EXPECTED_DB
	floorDB, floorBlocks := toneanalysis.noiseFloorDB(samples, options.rate, activeLevel)
	free_all(context.temp_allocator)
	bursts := toneanalysis.toneBursts(samples, options.rate, activeLevel)
	// Half a voice frame: a burst cannot be told more exactly than its edges.
	shortBelow := options.burstSeconds - 0.01
	shortest := len(bursts) > 0 ? max(f64) : 0
	for burst in bursts {
		shortest = min(shortest, burst.length)
	}
	if options.bursts > 0 && check.passed {
		if len(bursts) < options.bursts {
			check.passed = false
			check.failure = "there are fewer bursts than --bursts"
		} else if shortest < shortBelow {
			check.passed = false
			check.failure = "a burst is shorter than --burst"
		}
	}
	pause := toneanalysis.longestPause(samples, options.rate, activeLevel)
	wrongPause := abs(pause - options.pauseSeconds) > PAUSE_TOLERANCE_SECONDS
	if options.pauseSeconds > 0 && check.passed && wrongPause {
		check.passed = false
		check.failure = "the longest pause is not --pause"
	}
	floorFailure := ""
	if maxFloor, has := options.maxFloor.?; has && floorDB > maxFloor {
		floorFailure = "the noise floor between the bursts is above --max-floor"
	}
	if minFloor, has := options.minFloor.?; has && floorDB < minFloor {
		floorFailure = "the noise floor between the bursts is below --min-floor"
	}
	if check.passed && len(floorFailure) > 0 {
		check.passed = false
		check.failure = floorFailure
	}
	verdict := check.passed ? "PASS" : "FAIL"
	fmt.printfln(
		"voice-check: %s %s: %.2f s recorded, %.2f s of tone from %.2f s (%d run(s), " +
		"%d window(s)); %.2f Hz (worst %+.2f Hz, target %.2f ± %.2f); level %.2f dBFS " +
		"(expected %.2f ± %.2f); SNR %.1f dB (worst %.1f, min %.1f)",
		verdict,
		options.path,
		check.totalSeconds,
		check.toneSeconds,
		check.toneStart,
		check.runs,
		check.windows,
		check.dominantHz,
		check.worstOffsetHz,
		options.freq,
		options.toleranceHz,
		check.rmsDB,
		expectedRMSDB,
		options.levelTolerance,
		check.snrDB,
		check.worstSNRDB,
		options.minSNR,
	)
	if options.maxFloor != nil || options.minFloor != nil {
		fmt.printfln(
			"voice-check: noise floor %.2f dBFS over %d block(s) (max %v, min %v)",
			floorDB,
			floorBlocks,
			options.maxFloor,
			options.minFloor,
		)
	}
	if options.pauseSeconds > 0 {
		fmt.printfln(
			"voice-check: the longest pause between two tones is %.3f s (wanted %.3f ± %.3f)",
			pause,
			options.pauseSeconds,
			PAUSE_TOLERANCE_SECONDS,
		)
	}
	if options.bursts > 0 {
		fmt.printfln(
			"voice-check: %d burst(s) before the last one, the shortest %.3f s (min %d of %.3f s)",
			len(bursts),
			shortest,
			options.bursts,
			options.burstSeconds,
		)
		// Which one it is and the pauses beside it say what happened: a frame that is missing makes
		// the recording shorter, a device that ran dry puts a pause into the burst.
		for burst, index in bursts {
			if burst.length >= shortBelow {
				continue
			}
			before := burst.start
			if index > 0 {
				before -= bursts[index - 1].start + bursts[index - 1].length
			}
			fmt.printfln(
				"voice-check: burst %d at %.3f s is %.3f s long, after a pause of %.3f s",
				index + 1,
				burst.start,
				burst.length,
				before,
			)
		}
	}
	if !check.passed {
		fmt.printfln("voice-check: %s (needs %.2f s of tone)", check.failure, options.minSeconds)
		return EXIT_FAIL
	}
	return EXIT_PASS
}

main :: proc() {
	options, err := parseOptions(os.args[1:])
	if len(err) > 0 {
		fmt.eprintln("voice-check:", err)
		fmt.eprintln(USAGE)
		os.exit(EXIT_USAGE)
	}
	status: int
	switch {
	case options.writeTone:
		status = writeToneFile(options)
	case options.toneLevelSeconds > 0:
		status = measureToneLevel(options)
	case:
		status = checkFile(options)
	}
	os.exit(status)
}
