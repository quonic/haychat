package client

// `client --voice-loopback`: a hidden debug mode that runs the VoiceEngine in loopback, from
// the microphone through Opus and the jitter buffer to the speakers, with no window and no
// server. It exists for manual checks of devices and codec settings; see
// docs/testing-harness.md. Sources and sinks can be swapped for tones and raw files, so the
// same mode also works in a container under SDL's disk driver.

import "core:fmt"
import "core:strconv"
import "core:time"
import "rnnoise"
import "webrtcapm"

VOICE_LOOPBACK_FLAG :: "--voice-loopback"
VOICE_LOOPBACK_DEFAULT_SECONDS :: 10
VOICE_LOOPBACK_MAX_SECONDS :: 600
VOICE_LOOPBACK_USAGE ::
	"usage: client --voice-loopback [--seconds N] [--source SPEC] [--sink SPEC] [--loss PCT]\n" +
	"                               [--threshold DB] [--always-on] [--noise-suppression]\n" +
	"                               [--rnnoise] [--echo-cancellation] [--echo-sim MS:GAIN]\n" +
	"  --seconds N      how long to run (default 10, at most 600)\n" +
	"  --source SPEC    device[:NAME] (default), tone:HZ[:AMP], file:PATH (raw F32LE mono\n" +
	"                   48 kHz), or silence\n" +
	"  --sink SPEC      device[:NAME] (default), file:PATH (raw F32LE mono 48 kHz), or null\n" +
	"  --loss PCT       drop this share of loopback frames (0-90) to hear FEC and PLC\n" +
	"  --threshold DB   voice activity threshold in dBFS (default -45)\n" +
	"  --always-on      send every frame (push-to-talk held) instead of voice activity\n" +
	"  --noise-suppression  suppress noise on the microphone before the gate: RNNoise, or\n" +
	"                   WebRTC's suppressor with --echo-cancellation (or without RNNoise)\n" +
	"  --rnnoise        with --noise-suppression, keep RNNoise even behind the echo canceller\n" +
	"  --echo-cancellation  cancel what is played from the microphone with AEC3\n" +
	"                   (libhaychat-webrtc-apm.so or haychat-webrtc-apm.dll)\n" +
	"  --echo-sim MS:GAIN  a file or null sink's playback returns into the capture MS\n" +
	"                   (20-400) later, times GAIN (0-2), like a loudspeaker\n" +
	"Prints the input level every second on stderr and the engine counters as JSON on stdout."

voiceLoopbackRequested :: proc(args: []string) -> bool {
	for arg in args {
		if arg == VOICE_LOOPBACK_FLAG {
			return true
		}
	}
	return false
}

voiceLoopbackMain :: proc(args: []string) -> int {
	config := VoiceEngineConfig {
		source = {kind = .Device},
		sink = {kind = .Device},
		loopback = true,
	}
	seconds := VOICE_LOOPBACK_DEFAULT_SECONDS
	alwaysOn := false
	for index := 0; index < len(args); index += 1 {
		arg := args[index]
		value := index + 1 < len(args) ? args[index + 1] : ""
		ok := true
		switch arg {
		case VOICE_LOOPBACK_FLAG:
			continue
		case "--always-on":
			alwaysOn = true
			continue
		case "--noise-suppression":
			config.noiseSuppression = true
			continue
		case "--rnnoise":
			config.noisePreference = .RNNoise
			continue
		case "--echo-cancellation":
			config.echoCancellation = true
			continue
		case "--echo-sim":
			config.echoSimulation, ok = voiceParseEchoSimulation(value)
		case "--help", "-h":
			fmt.println(VOICE_LOOPBACK_USAGE)
			return 0
		case "--seconds":
			parsed, parsedOK := strconv.parse_int(value)
			ok = parsedOK && parsed > 0 && parsed <= VOICE_LOOPBACK_MAX_SECONDS
			seconds = parsed
		case "--source":
			config.source, ok = voiceParseSourceSpec(value)
		case "--sink":
			config.sink, ok = voiceParseSinkSpec(value)
		case "--loss":
			parsed, parsedOK := strconv.parse_int(value)
			ok = parsedOK && parsed >= 0 && parsed <= 90
			config.loopbackFaults = {
				lossPercent = parsed,
				seed        = u64(time.time_to_unix_nano(time.now())),
			}
		case "--threshold":
			parsed, parsedOK := strconv.parse_f32(value)
			ok = parsedOK && parsed >= -100 && parsed < 0
			config.vadThresholdDB = parsed
		case:
			ok = false
		}
		if !ok {
			fmt.eprintfln("[Error] bad voice loopback option: %s %s", arg, value)
			fmt.eprintln(VOICE_LOOPBACK_USAGE)
			return 1
		}
		index += 1
	}
	if alwaysOn {
		config.gateMode = .PushToTalk
	}

	engine := VoiceEngine_create(config)
	defer VoiceEngine_destroy(engine)
	VoiceEngine_setPushToTalk(engine, alwaysOn)
	if !VoiceEngine_start(engine) {
		fmt.eprintln("[Error] voice loopback:", VoiceEngine_lastError(engine))
		return 1
	}
	if VoiceEngine_usedDeviceFallback(engine) {
		fmt.eprintln("[Warn] a named audio device was not found; using the system default")
	}
	fmt.eprintfln("[Info] voice loopback for %d s; speak into the microphone", seconds)
	for second in 1 ..= seconds {
		time.sleep(time.Second)
		level, transmitting := VoiceEngine_inputLevel(engine)
		fmt.eprintfln(
			"[Info] %3d s  input %6.1f dBFS  %s",
			second,
			level,
			transmitting ? "sending" : "gated",
		)
	}
	snapshot := VoiceEngine_snapshot(engine)
	VoiceEngine_stop(engine)
	if snapshot.noiseSuppression == .Unavailable {
		fmt.eprintln("[Warn] noise suppression unavailable:", rnnoise.loadError())
	}
	if snapshot.echoCancellation == .Unavailable {
		fmt.eprintln("[Warn] echo cancellation unavailable:", webrtcapm.loadError())
	}
	denoiseMeanUS: f64
	if snapshot.stats.framesDenoised > 0 {
		denoiseMeanUS = snapshot.stats.denoiseTotalUS / f64(snapshot.stats.framesDenoised)
	}
	stats := snapshot.stats
	jitter := snapshot.jitter
	echoMeanUS, renderMeanUS: f64
	if stats.framesEchoCancelled > 0 {
		echoMeanUS = stats.echoTotalUS / f64(stats.framesEchoCancelled)
	}
	if stats.renderFrames > 0 {
		renderMeanUS = stats.renderTotalUS / f64(stats.renderFrames)
	}
	fmt.printfln(
		`{{"result":"voice-loopback","captured":%d,"sent":%d,"gated":%d,"captureDropped":%d,` +
		`"loopbackDropped":%d,"decoded":%d,"fec":%d,"plc":%d,"late":%d,"decodeErrors":%d,` +
		`"noiseSuppression":"%s","noiseBackend":"%s","denoised":%d,"denoiseMeanUS":%.1f,` +
		`"denoiseMaxUS":%.1f,"echoCancellation":"%s","echoFrames":%d,"echoMeanUS":%.1f,` +
		`"echoMaxUS":%.1f,"renderFrames":%d,"renderMeanUS":%.1f,"erleDB":%.1f,` +
		`"echoDelayMS":%d}}`,
		stats.framesCaptured,
		stats.framesSent,
		stats.framesGated,
		stats.captureDropped,
		stats.loopbackDropped,
		stats.framesDecoded,
		jitter.fec,
		jitter.plc,
		jitter.late,
		stats.decodeErrors,
		HEADLESS_NOISE_SUPPRESSION_NAMES[snapshot.noiseSuppression],
		HEADLESS_NOISE_BACKEND_NAMES[snapshot.noiseBackend],
		stats.framesDenoised,
		denoiseMeanUS,
		stats.denoiseMaxUS,
		HEADLESS_ECHO_CANCELLATION_NAMES[snapshot.echoCancellation],
		stats.framesEchoCancelled,
		echoMeanUS,
		stats.echoMaxUS,
		stats.renderFrames,
		renderMeanUS,
		snapshot.echoStats.echoReturnLossEnhancement,
		snapshot.echoStats.delayMS,
	)
	return 0
}
