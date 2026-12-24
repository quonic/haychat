package client

// The microphone that voice takes without the user having asked for it (#310).
//
// Nobody should be heard without having meant to be. When voice was without a microphone and one
// appears, or when it joins again by itself after a reconnect, the microphone comes back as it
// was, muted or not, if it is the one used last or the one chosen by name. Any other is taken
// muted, and the voice bar names it until the user unmutes or their own comes back. The mute
// stays then: whoever read that they are muted is heard only after Unmute.
//
// Microphones are told apart by name only, so two of one name count as the same.
//
// While voice goes on with the system default nothing here mutes: as long as this client sees a
// microphone in every list, the default follows the system to another one. For a chosen one that
// goes the default stands in at once, but muted if it is not the one used last: whoever chose a
// microphone wants to be heard with that one.

VoiceMicrophone :: struct {
	used:    string, // Owned. The one used last, by name; "" before the first
	missing: bool, // There was none since the last one was used
	found:   string, // Owned. The other one that was taken muted, while the voice bar names it
}

// Why an engine opens the microphone.
VoiceMicrophoneOpening :: enum {
	Join, // the user joined
	Rejoin, // the automatic join after a reconnect
	Settings, // the user changed the voice settings
	Hotplug, // a device came or went
}

// Shown for a microphone that SDL has no name for. It is never taken for the one used before.
VOICE_UNNAMED_MICROPHONE :: "unnamed"

VoiceMicrophone_deinit :: proc(microphone: ^VoiceMicrophone) {
	delete(microphone.used)
	delete(microphone.found)
	microphone^ = {}
}

// Decides whether engine starts muted, and tells the server when that is new. engine is open and
// its thread must not run yet, so that nothing of the microphone has gone out.
State_voiceMicrophoneOpened :: proc(
	state: ^State,
	engine: ^VoiceEngine,
	opening: VoiceMicrophoneOpening,
) {
	assert(engine.thread == nil, "the mute must be decided before the engine's thread runs")
	microphone := &state.voice.microphone
	source := engine.config.source
	if source.kind != .Device {
		return
	}
	if opening == .Join {
		// Whoever joins starts anew, however the session before ended: with the microphone there
		// is, and with the mute that the voice bar shows.
		microphone.missing = false
		voiceSetOwnedText(&microphone.found, "")
	}
	unasked := microphone.missing
	if opening != .Join && len(microphone.used) > 0 {
		unasked ||= opening == .Rejoin || engine.captureFellBack
	}
	if engine.microphoneMissing {
		// While the system is about to name another default, voice still goes on with one.
		microphone.missing = unasked || !engine.microphonePending
		return
	}
	microphone.missing = false
	name := VoiceEngine_microphoneName(engine)
	chosen := len(source.deviceName) > 0 && !engine.captureFellBack
	known := chosen || State_voiceMicrophoneIsUsed(state, name)
	switch {
	case unasked && !known:
		State_voiceMicrophoneFound(state, name)
	case len(microphone.found) == 0 || (known && name != microphone.found):
		State_voiceMicrophoneOwn(state, name)
	case:
		// Still the one that was found, or the system's default is yet another one.
		voiceSetOwnedText(&microphone.found, name)
	}
}

// Notes which microphone the engine uses now: the system may have moved its default to another
// one since it was opened. Called when the devices change and before the engine stops.
State_voiceMicrophoneNoteUsed :: proc(state: ^State) {
	microphone := &state.voice.microphone
	if state.voice.engine == nil || microphone.missing || len(microphone.found) > 0 {
		return
	}
	if name := VoiceEngine_microphoneName(state.voice.engine); len(name) > 0 {
		voiceSetOwnedText(&microphone.used, name)
	}
}

// There is no microphone. The engine is about to be opened without one; until then its stream may
// be connected to the next one, which nobody has decided about.
State_voiceMicrophoneGone :: proc(state: ^State) {
	state.voice.microphone.missing = true
	if !state.voice.engine.microphoneMissing {
		VoiceEngine_setMuted(state.voice.engine, true)
	}
}

// On every pass of the client's loop, because no event tells that the system moved its default:
// without a microphone that may be one to open, and while a microphone that was found is muted, it
// may be another one, or the user's again. Returns whether the voice bar changed.
State_voiceMicrophoneTick :: proc(state: ^State) -> bool {
	microphone := &state.voice.microphone
	engine := state.voice.engine
	if engine == nil {
		return false
	}
	if engine.microphoneMissing {
		seen := voiceDefaultInputHash(engine.config.devices)
		return seen != engine.defaultInputSeen && State_voiceEngineDevicesChanged(state)
	}
	if len(microphone.found) == 0 {
		return false
	}
	name := VoiceEngine_microphoneName(engine)
	if len(name) == 0 || name == microphone.found {
		return false
	}
	if State_voiceMicrophoneIsUsed(state, name) {
		State_voiceMicrophoneOwn(state, name)
	} else {
		voiceSetOwnedText(&microphone.found, name)
	}
	return true
}

// The user unmuted: the microphone that was found is theirs now.
State_voiceMicrophoneAccepted :: proc(state: ^State) {
	microphone := &state.voice.microphone
	if len(microphone.found) > 0 {
		delete(microphone.used)
		microphone.used = microphone.found
		microphone.found = ""
	}
}

@(private = "file")
State_voiceMicrophoneIsUsed :: proc(state: ^State, name: string) -> bool {
	return name == state.voice.microphone.used && name != VOICE_UNNAMED_MICROPHONE
}

// Another microphone than the user's: muted until the user says otherwise.
@(private = "file")
State_voiceMicrophoneFound :: proc(state: ^State, name: string) {
	voiceSetOwnedText(&state.voice.microphone.found, name)
	State_setVoiceMuted(state, true)
}

// The user's own microphone. After another one was found the voice bar names none any more, and
// the mute stays: only the user takes it back.
@(private = "file")
State_voiceMicrophoneOwn :: proc(state: ^State, name: string) {
	microphone := &state.voice.microphone
	voiceSetOwnedText(&microphone.used, name)
	voiceSetOwnedText(&microphone.found, "")
}
