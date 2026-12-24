package client

// The audio devices as voice uses them: listing them, and opening the microphone and the output
// by name with the system default in place of a name that is not there. The engine reaches them
// through VoiceEngineConfig.devices, so tests can plug and unplug devices without any sound: no
// driver of SDL's that works without hardware can be without a microphone.

import "../common"
import "core:c"
import "core:fmt"
import "core:hash"
import "core:slice"
import "core:strings"
import "core:time"
import SDL "vendor:sdl3"

VoiceDevices :: struct {
	// Puts the names of the devices there are now into names.
	list:         proc(devices: ^VoiceDevices, names: ^[dynamic]string, recording: bool),
	// These open a device and start it. name is "" for the system default, which also stands in
	// for a name that is not there: fellBack then. On failure SDL.GetError says why. byName says
	// that the default microphone was opened as the one it is now: SDL does not take the stream
	// along when the system names another, so HayChat has to (voiceEngineDefaultMoved).
	openCapture:  proc(
		devices: ^VoiceDevices,
		name: string,
	) -> (
		stream: ^SDL.AudioStream,
		fellBack, byName: bool,
	),
	openPlayback: proc(devices: ^VoiceDevices, name: string) -> (SDL.AudioDeviceID, bool),
	// The name of the microphone behind an open capture stream, "" when it is not known. The
	// system may move its default to another one at any time. Borrowed, for this frame.
	capturing:    proc(devices: ^VoiceDevices, stream: ^SDL.AudioStream) -> string,
	// Whether device, which was opened by these, went. One of the same name may be back by now. A
	// default that is the system's to move did not.
	lost:         proc(devices: ^VoiceDevices, device: SDL.AudioDeviceID) -> bool,
	// How long no device may have come or gone before one is opened that the user did not just
	// ask for (VOICE_DEVICES_SETTLE). 0 is not at all; else the default microphone is opened by
	// its name.
	settle:       proc(devices: ^VoiceDevices) -> time.Duration,
	// The name of the system's default microphone, "" when it is not known. Borrowed, for this
	// frame.
	defaultInput: proc(devices: ^VoiceDevices) -> string,
}

// What waits until the devices have settled, for voice and for the microphone test.
VoiceDeviceWatch :: struct {
	changedAt:  time.Tick, // the last device event
	askedAt:    time.Tick, // when the default microphone was asked for
	waitsSince: time.Tick, // when the first of the following came, {} while there is none
	reopen:     bool, // voice's engine has to be opened again
	reopenTest: bool, // the test's has
	retry:      bool, // voice, which has no microphone, looks for one again
}

// What an engine without config.devices uses.
voiceSDLDevices := VoiceDevices {
	list         = voiceSDLListNames,
	openCapture  = voiceSDLOpenCapture,
	openPlayback = voiceSDLOpenPlayback,
	capturing    = voiceSDLCapturing,
	lost         = voiceSDLLost,
	settle       = voiceSDLSettle,
	defaultInput = voiceSDLDefaultInput,
}

// On PipeWire SDL can hang for good when two microphones go within milliseconds of each other, as
// they do with a hub or a dock (#362). Two things lead there:
//
// - SDL moves what was opened as the default recording device to the next one on a thread of its
//   own. When that one goes too, the thread waits for an answer that never comes (SDL 3.2 and 3.4)
//   or never gives a lock back (3.5), and our next call waits for the thread.
// - Opening a device that is about to go waits for that answer as well, on our thread.
//
// So HayChat keeps no default microphone open as the default and follows the system's default by
// itself, and what a device event makes it open again it opens once the devices have been left
// alone for a while. Outputs need only the second: SDL moved a default output without trouble in
// every version tried.
//
// Two microphones with one name cannot be told apart. While the default's name is there twice the
// default is opened as such, as with SDL's other drivers.
VOICE_DEVICES_SETTLE :: 300 * time.Millisecond
// Nothing waits longer than this many times that, 3 s, whatever still comes and goes: a hub or a
// headset that connects over and over must not leave voice on a device that is gone. That can still
// hang SDL 3.2, if the microphone it opens goes at that moment: in 4 of 122 tries with two that
// came and went every 130 ms and no other, in none of 74 with 3.4. Waiting for 50 ms without an
// event made it worse: the next one is all the nearer then.
VOICE_DEVICES_WAITS_MAX :: 10
// How often HayChat asks for the system's default microphone.
VOICE_DEFAULT_INPUT_POLL :: 250 * time.Millisecond

// Devices that went: those that HayChat has open, and those that SDL still lists. SDL 3.2 (Debian
// 13, Ubuntu 25) does that with the system's default until the system names another; 3.4 leaves it
// out by itself. An ID is never given to a second device. There are never more than a few at a
// time. Only the main thread, which gets SDL's events, uses these.
@(private = "file")
voiceSDLGone: [16]SDL.AudioDeviceID
@(private = "file")
voiceSDLGoneCount: int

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

// The devices there are now, temp-allocated.
@(private = "file")
voiceSDLDeviceIDs :: proc(recording: bool) -> []SDL.AudioDeviceID {
	count: c.int
	devices :=
		recording ? SDL.GetAudioRecordingDevices(&count) : SDL.GetAudioPlaybackDevices(&count)
	if devices == nil {
		return nil
	}
	defer SDL.free(devices)
	ids := make([dynamic]SDL.AudioDeviceID, 0, int(count), context.temp_allocator)
	for id in devices[:count] {
		if !slice.contains(voiceSDLGone[:], id) {
			append(&ids, id)
		}
	}
	return ids[:]
}

// Takes an audio device event of SDL's, before anything asks for the devices again.
voiceSDLDeviceEvent :: proc(event: SDL.Event) {
	if event.type != .AUDIO_DEVICE_REMOVED {
		return
	}
	id := event.adevice.which
	// Not physical: a device as HayChat opened it.
	if !SDL.IsAudioDevicePhysical(id) ||
	   slice.contains(voiceSDLDeviceIDs(bool(event.adevice.recording)), id) {
		voiceSDLGone[voiceSDLGoneCount % len(voiceSDLGone)] = id
		voiceSDLGoneCount += 1
	}
}

@(private = "file")
voiceSDLListNames :: proc(_: ^VoiceDevices, names: ^[dynamic]string, recording: bool) {
	for id in voiceSDLDeviceIDs(recording) {
		name := SDL.GetAudioDeviceName(id)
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
	for device in voiceSDLDeviceIDs(recording) {
		if string(SDL.GetAudioDeviceName(device)) == name {
			return device, false
		}
	}
	return defaultID, true
}

@(private = "file")
voiceSDLLost :: proc(_: ^VoiceDevices, device: SDL.AudioDeviceID) -> bool {
	return device != 0 && slice.contains(voiceSDLGone[:], device)
}

@(private = "file")
voiceSDLSettle :: proc(_: ^VoiceDevices) -> time.Duration {
	return SDL.GetCurrentAudioDriver() == "pipewire" ? VOICE_DEVICES_SETTLE : 0
}

// The name of SDL's default microphone. SDL 3.2 only tells it of an open device: opened is that
// one, which the caller closes. While the same microphone is in use that costs next to nothing.
@(private = "file")
voiceSDLDefaultInputOpened :: proc() -> (name: string, opened: SDL.AudioDeviceID) {
	name = string(SDL.GetAudioDeviceName(SDL.AUDIO_DEVICE_DEFAULT_RECORDING))
	if name == "" {
		spec := VOICE_CAPTURE_SPEC
		opened = SDL.OpenAudioDevice(SDL.AUDIO_DEVICE_DEFAULT_RECORDING, &spec)
		if opened != 0 {
			name = string(SDL.GetAudioDeviceName(opened))
		}
	}
	return
}

@(private = "file")
voiceSDLDefaultInput :: proc(_: ^VoiceDevices) -> string {
	name, opened := voiceSDLDefaultInputOpened()
	if opened != 0 {
		SDL.CloseAudioDevice(opened)
	}
	return name
}

// The one microphone with this name, 0 when there is none or more than one.
@(private = "file")
voiceSDLOnlyInput :: proc(name: string) -> (only: SDL.AudioDeviceID) {
	if name == "" {
		return 0
	}
	for device in voiceSDLDeviceIDs(true) {
		if string(SDL.GetAudioDeviceName(device)) == name {
			if only != 0 {
				return 0
			}
			only = device
		}
	}
	return
}

@(private = "file")
voiceSDLOpenCapture :: proc(
	devices: ^VoiceDevices,
	name: string,
) -> (
	stream: ^SDL.AudioStream,
	fellBack, byName: bool,
) {
	deviceID, opened: SDL.AudioDeviceID
	deviceID, fellBack = voiceFindDevice(name, true)
	if deviceID == SDL.AUDIO_DEVICE_DEFAULT_RECORDING && devices->settle() > 0 {
		defaultName: string
		defaultName, opened = voiceSDLDefaultInputOpened()
		if only := voiceSDLOnlyInput(defaultName); only != 0 {
			deviceID, byName = only, true
		}
	}
	// Only after the stream: so the system opens the microphone once.
	defer if opened != 0 {
		SDL.CloseAudioDevice(opened)
	}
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

// SDL's words for a system without a microphone.
VOICE_NO_MICROPHONE_PROBLEM :: "No default audio device available"
// There is one, but the system's default is still the one that went.
VOICE_MICROPHONE_PENDING_PROBLEM :: "your system is still switching to another one"

// The user chose to have none.
VOICE_LISTEN_ONLY_PROBLEM :: "No microphone is chosen in Settings → Voice"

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

// Whether there were devices before and none of them is there now.
voiceDevicesWent :: proc(before, now: []string) -> bool {
	for name in before {
		if voiceDeviceListed(now, name) {
			return false
		}
	}
	return len(before) > 0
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
// default) follows the system by itself, unless HayChat opened it by its name.
voiceDeviceNeedsReopen :: proc(use: VoiceDeviceUse) -> bool {
	return use.named && use.present == use.fellBack
}

// Whether the system has another default microphone than the one that engine opened by its name
// (captureByName). One that is not in the list, which SDL 3.2 has for a moment after the default
// went, is none.
voiceEngineDefaultMoved :: proc(engine: ^VoiceEngine) -> bool {
	devices := engine.config.devices == nil ? &voiceSDLDevices : engine.config.devices
	name := devices->defaultInput()
	return(
		name != devices->capturing(engine.captureStream) &&
		voiceDeviceListed(engine.microphonesSeen[:], name) \
	)
}

// Whether engine should reopen now that the devices changed. microphonesWent says that none of the
// microphones it saw before is there any more.
voiceEngineNeedsReopen :: proc(engine: ^VoiceEngine) -> (needsReopen, microphonesWent: bool) {
	devices := engine.config.devices
	// The engine holds the audio subsystem while it uses a device; without it there is no
	// list to compare with, and nothing to reopen.
	if devices == nil && .AUDIO not_in SDL.WasInit({.AUDIO}) {
		return
	}
	devices = devices == nil ? &voiceSDLDevices : devices
	inputs, outputs: [dynamic]string
	defer {
		voiceDeleteNames(&inputs)
		voiceDeleteNames(&outputs)
		delete(inputs)
		delete(outputs)
	}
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
	// Any microphone will do for an engine that has none, but only once the list is another one:
	// opening the engine makes SDL report every device again, and one that could not be opened
	// (refused, or about to go) must not be tried over and over.
	found := len(inputs) > 0 && !slice.equal(inputs[:], engine.microphonesSeen[:])
	// SDL would keep the system default's stream and connect it to the next microphone by itself,
	// whichever that is (voice_microphone.odin).
	microphonesWent = VoiceEngine_noteMicrophones(engine, &inputs)
	needsReopen = voiceDeviceNeedsReopen(output) || devices->lost(engine.playbackDevice)
	if engine.microphoneMissing {
		needsReopen ||= found
	} else {
		needsReopen ||= microphonesWent || voiceDeviceNeedsReopen(input)
		needsReopen ||= devices->lost(SDL.GetAudioStreamDevice(engine.captureStream))
	}
	if engine.captureByName {
		// SDL can tell microphones of one name apart, HayChat cannot.
		name := devices->capturing(engine.captureStream)
		needsReopen ||= slice.count(engine.microphonesSeen[:], name) > 1
	}
	return
}
