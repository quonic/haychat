package client

// The audio devices as voice uses them: listing them, and opening the microphone and the output
// by name with the system default in place of a name that is not there. The engine reaches them
// through VoiceEngineConfig.devices, so tests can plug and unplug devices without any sound: no
// driver of SDL's that works without hardware can be without a microphone.

import "../common"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:strings"
import SDL "vendor:sdl3"

VoiceDevices :: struct {
	// Puts the names of the devices there are now into names.
	list:         proc(devices: ^VoiceDevices, names: ^[dynamic]string, recording: bool),
	// These open a device and start it. name is "" for the system default, which also stands in
	// for a name that is not there: fellBack then. On failure SDL.GetError says why.
	openCapture:  proc(devices: ^VoiceDevices, name: string) -> (^SDL.AudioStream, bool),
	openPlayback: proc(devices: ^VoiceDevices, name: string) -> (SDL.AudioDeviceID, bool),
	// The name of the microphone behind an open capture stream, "" when it is not known. The
	// system may move its default to another one at any time. Borrowed, for this frame.
	capturing:    proc(devices: ^VoiceDevices, stream: ^SDL.AudioStream) -> string,
	// The name of the system's default microphone, "" when it is not known. SDL keeps one that
	// went until the system names another, also after the list has that other one. Borrowed.
	defaultInput: proc(devices: ^VoiceDevices) -> string,
}

// What an engine without config.devices uses.
voiceSDLDevices := VoiceDevices {
	list         = voiceSDLListNames,
	openCapture  = voiceSDLOpenCapture,
	openPlayback = voiceSDLOpenPlayback,
	capturing    = voiceSDLCapturing,
	defaultInput = voiceSDLDefaultInput,
}

@(private = "file")
VOICE_CAPTURE_SPEC :: SDL.AudioSpec {
	format   = .F32,
	channels = 1,
	freq     = common.VOICE_SAMPLE_RATE,
}

// Stereo leaves room for panning later; each speaker's mono stream is converted by SDL.
VOICE_PLAYBACK_SPEC :: SDL.AudioSpec {
	format   = .F32,
	channels = 2,
	freq     = common.VOICE_SAMPLE_RATE,
}

// Lists recording or playback device names, in SDL's order, into names. devices nil is SDL's.
voiceListDeviceNames :: proc(devices: ^VoiceDevices, names: ^[dynamic]string, recording: bool) {
	voiceDeleteNames(names)
	devices := devices == nil ? &voiceSDLDevices : devices
	devices->list(names, recording)
}

@(private = "file")
voiceSDLListNames :: proc(_: ^VoiceDevices, names: ^[dynamic]string, recording: bool) {
	count: c.int
	devices :=
		recording ? SDL.GetAudioRecordingDevices(&count) : SDL.GetAudioPlaybackDevices(&count)
	if devices == nil {
		return
	}
	defer SDL.free(devices)
	for index in 0 ..< int(count) {
		name := SDL.GetAudioDeviceName(devices[index])
		if name != nil && len(name) > 0 {
			append(names, strings.clone(string(name)))
		}
	}
}

// voiceFindDevice maps a device name to its ID, falling back to the default device when
// the name is empty or unknown (IDs are not stable across runs, names are).
@(private = "file")
voiceFindDevice :: proc(name: string, recording: bool) -> (id: SDL.AudioDeviceID, fellBack: bool) {
	defaultID := recording ? SDL.AUDIO_DEVICE_DEFAULT_RECORDING : SDL.AUDIO_DEVICE_DEFAULT_PLAYBACK
	if name == "" {
		return defaultID, false
	}
	count: c.int
	devices :=
		recording ? SDL.GetAudioRecordingDevices(&count) : SDL.GetAudioPlaybackDevices(&count)
	if devices == nil {
		return defaultID, true
	}
	defer SDL.free(devices)
	for index in 0 ..< int(count) {
		if string(SDL.GetAudioDeviceName(devices[index])) == name {
			return devices[index], false
		}
	}
	return defaultID, true
}

@(private = "file")
voiceSDLOpenCapture :: proc(
	_: ^VoiceDevices,
	name: string,
) -> (
	stream: ^SDL.AudioStream,
	fellBack: bool,
) {
	deviceID: SDL.AudioDeviceID
	deviceID, fellBack = voiceFindDevice(name, true)
	spec := VOICE_CAPTURE_SPEC
	stream = SDL.OpenAudioDeviceStream(deviceID, &spec, nil, nil)
	// Device streams open paused.
	if stream != nil && !SDL.ResumeAudioStreamDevice(stream) {
		SDL.DestroyAudioStream(stream)
		stream = nil
	}
	return
}

@(private = "file")
voiceSDLOpenPlayback :: proc(
	_: ^VoiceDevices,
	name: string,
) -> (
	device: SDL.AudioDeviceID,
	fellBack: bool,
) {
	deviceID: SDL.AudioDeviceID
	deviceID, fellBack = voiceFindDevice(name, false)
	spec := VOICE_PLAYBACK_SPEC
	device = SDL.OpenAudioDevice(deviceID, &spec)
	if device != 0 {
		_ = SDL.ResumeAudioDevice(device)
	}
	return
}

@(private = "file")
voiceSDLCapturing :: proc(_: ^VoiceDevices, stream: ^SDL.AudioStream) -> string {
	device := SDL.GetAudioStreamDevice(stream)
	return device == 0 ? "" : string(SDL.GetAudioDeviceName(device))
}

@(private = "file")
voiceSDLDefaultInput :: proc(_: ^VoiceDevices) -> string {
	return string(SDL.GetAudioDeviceName(SDL.AUDIO_DEVICE_DEFAULT_RECORDING))
}

// SDL's words for a system without a microphone.
VOICE_NO_MICROPHONE_PROBLEM :: "No default audio device available"

// Why there is no microphone, for the voice bar, temp-allocated. problem is SDL's error; refused
// says that Windows' privacy settings keep the microphone from programs, which SDL's words
// ("Access is denied.") do not.
voiceMicrophoneProblemText :: proc(problem: string, refused: bool) -> string {
	if refused {
		return(
			"Microphone not available: Windows keeps it from programs. Allow it in Windows' " +
			"Settings → Privacy & security → Microphone, \"Let desktop apps access your " +
			"microphone\"" \
		)
	}
	return fmt.tprintf("Microphone not available: %s", problem)
}

// Tells one list of device names from another.
voiceDeviceNamesHash :: proc(names: []string) -> u64 {
	seed := hash.fnv64a(nil)
	for name in names {
		seed = hash.fnv64a(transmute([]u8)name, seed)
		seed = hash.fnv64a({0}, seed)
	}
	return seed
}

// The same of the system's default microphone. devices nil is SDL's.
voiceDefaultInputHash :: proc(devices: ^VoiceDevices) -> u64 {
	devices := devices == nil ? &voiceSDLDevices : devices
	return voiceDeviceNamesHash({devices->defaultInput()})
}

// How a source or sink with a device name stands.
VoiceDeviceUse :: struct {
	named:    bool, // a device source or sink with a device name
	present:  bool, // that name is in the current list
	fellBack: bool, // the system default stands in for it since the engine opened
}

// Whether an engine should reopen after a hotplug event for one of its devices: the named one it
// uses went away (SDL would leave that stream silent, while a reopen falls back to the system
// default), or is back after the default stood in for it. One that is not named (the system
// default) follows the system by itself.
voiceDeviceNeedsReopen :: proc(use: VoiceDeviceUse) -> bool {
	return use.named && use.present == use.fellBack
}

// Whether engine should reopen now that the devices changed. microphoneGone says that there is no
// microphone at all.
voiceEngineNeedsReopen :: proc(engine: ^VoiceEngine) -> (needsReopen, microphoneGone: bool) {
	devices := engine.config.devices
	// The engine holds the audio subsystem while it uses a device; without it there is no
	// list to compare with, and nothing to reopen.
	if devices == nil && .AUDIO not_in SDL.WasInit({.AUDIO}) {
		return
	}
	inputs, outputs: [dynamic]string
	defer {
		voiceDeleteNames(&inputs)
		voiceDeleteNames(&outputs)
		delete(inputs)
		delete(outputs)
	}
	// The default first: a move after this is another one than was seen here.
	defaultSeen := voiceDefaultInputHash(devices)
	voiceListDeviceNames(devices, &inputs, true)
	voiceListDeviceNames(devices, &outputs, false)
	source := engine.config.source
	sink := engine.config.sink
	input := VoiceDeviceUse {
		named    = source.kind == .Device && len(source.deviceName) > 0,
		present  = voiceDeviceListed(inputs[:], source.deviceName),
		fellBack = engine.captureFellBack,
	}
	output := VoiceDeviceUse {
		named    = sink.kind == .Device && len(sink.deviceName) > 0,
		present  = voiceDeviceListed(outputs[:], sink.deviceName),
		fellBack = engine.playbackFellBack,
	}
	inputNeedsReopen := voiceDeviceNeedsReopen(input)
	seen := voiceDeviceNamesHash(inputs[:])
	changed := seen != engine.microphonesSeen || defaultSeen != engine.defaultInputSeen
	engine.microphonesSeen = seen
	engine.defaultInputSeen = defaultSeen
	microphoneGone = source.kind == .Device && len(inputs) == 0
	if engine.microphoneMissing {
		// Any microphone will do, but only once the list or the default is another one: opening
		// the engine makes SDL report every device again, and one that could not be opened
		// (refused, or about to go) must not be tried over and over.
		inputNeedsReopen = len(inputs) > 0 && changed
	} else if microphoneGone {
		// SDL would keep the system default's stream and connect it to the next microphone by
		// itself, whichever that is (voice_microphone.odin).
		inputNeedsReopen = true
	}
	needsReopen = inputNeedsReopen || voiceDeviceNeedsReopen(output)
	return
}
