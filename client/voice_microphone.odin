package client

// The microphone that voice takes without the user having asked for it (#310).
//
// Nobody should be heard without having meant to be. When voice was without a microphone and one
// appears, or when it joins again by itself after a reconnect, the microphone comes back as it
// was, muted or not, if it is the one used last or the one chosen by name. Any other is taken
// muted, and the voice bar names it until the user unmutes.
//
// While voice goes on with a microphone nothing here mutes: the system default follows the
// system, and stands in at once for a chosen one that goes (VOICE_DEVICE_FALLBACK_NOTE).

VoiceMicrophone :: struct {
	used:        string, // Owned. The one used last, by name; "" before the first
	missing:     bool, // The last engine ran without one
	found:       string, // Owned. The other one that was taken muted, until the user unmutes
	mutedBefore: bool, // The user's own choice when it was found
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
// its thread does not run yet, so nothing of the microphone has gone out.
State_voiceMicrophoneOpened :: proc(
	state: ^State,
	engine: ^VoiceEngine,
	opening: VoiceMicrophoneOpening,
) {
	microphone := &state.voice.microphone
	source := engine.config.source
	if source.kind != .Device {
		return
	}
	// Whoever joins starts anew, whatever the session before was without.
	unasked :=
		(microphone.missing && opening != .Join) ||
		(opening == .Rejoin && len(microphone.used) > 0)
	microphone.missing = engine.microphoneMissing
	if microphone.missing {
		return
	}
	name := VoiceEngine_microphoneName(engine)
	chosen := len(source.deviceName) > 0 && !engine.captureFellBack
	known := chosen || State_voiceMicrophoneIsUsed(state, name)
	switch {
	case unasked && !known:
		State_voiceMicrophoneFound(state, name)
	case len(microphone.found) == 0:
		voiceSetOwnedText(&microphone.used, name)
	case known && name != microphone.found && (opening == .Rejoin || opening == .Hotplug):
		State_voiceMicrophoneBack(state, name)
	case:
		// Still the one that was found, or another one the user picked: only Unmute unmutes.
		voiceSetOwnedText(&microphone.found, name)
	}
}

// Notes which microphone the engine uses now: the system may have moved its default to another
// one since it was opened. Called when the devices change and before the engine stops.
State_voiceMicrophoneNoteUsed :: proc(state: ^State) {
	microphone := &state.voice.microphone
	if state.voice.engine == nil || len(microphone.found) > 0 {
		return
	}
	if name := VoiceEngine_microphoneName(state.voice.engine); len(name) > 0 {
		voiceSetOwnedText(&microphone.used, name)
	}
}

// On every pass of the client's loop: while a microphone that was found is muted, the system may
// move its default to another one, or back to the user's. Returns whether the voice bar changed.
State_voiceMicrophoneTick :: proc(state: ^State) -> bool {
	microphone := &state.voice.microphone
	if state.voice.engine == nil || len(microphone.found) == 0 {
		return false
	}
	name := VoiceEngine_microphoneName(state.voice.engine)
	if len(name) == 0 || name == microphone.found {
		return false
	}
	if State_voiceMicrophoneIsUsed(state, name) {
		State_voiceMicrophoneBack(state, name)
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
	microphone := &state.voice.microphone
	if len(microphone.found) == 0 {
		microphone.mutedBefore = state.voice.muted
	}
	voiceSetOwnedText(&microphone.found, name)
	State_setVoiceMuted(state, true)
}

// The user's microphone again after another was found, and with it the user's own choice.
@(private = "file")
State_voiceMicrophoneBack :: proc(state: ^State, name: string) {
	microphone := &state.voice.microphone
	voiceSetOwnedText(&microphone.used, name)
	voiceSetOwnedText(&microphone.found, "")
	State_setVoiceMuted(state, microphone.mutedBefore)
}
