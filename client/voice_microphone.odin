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
// Voice was without one when none of the microphones that this client saw the last time is there
// any more, also when it finds others in their place: it may not have looked for seconds, because a
// window that is being moved holds its loop up. As long as one of them stays nothing here mutes,
// and the system default follows the system to another one. For a chosen one that goes the default
// stands in at once, but muted if it is not the one used last: whoever chose a microphone wants to
// be heard with that one.
//
// Whoever joined while there was none, or chose to have none (listen only), has not been heard in
// this voice session, so the next one is taken muted whichever it is, their own too (#320).

import "core:strings"
import "core:time"

VoiceMicrophone :: struct {
	used:    string, // Owned. The one used last, by name; "" before the first
	listed:  [dynamic]string, // Owned. Those that the engine before this one saw last
	missing: bool, // Voice was without one since the last one was used
	silent:  bool, // The user joined without one or chose to have none, and none came since
	opened:  bool, // An engine has run since the user joined
	stoodIn: bool, // The engine before this one had the default in place of the chosen one
	found:   string, // Owned. The other one that was taken muted, while the voice bar names it
}

// How long the system gets to name another default before it is tried again.
VOICE_MICROPHONE_RETRY :: 250 * time.Millisecond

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
	voiceDeleteNames(&microphone.listed)
	delete(microphone.listed)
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
	// Not always .Join: the connection may have gone before the server answered the user's.
	first := !microphone.opened
	microphone.opened = true
	if source.kind != .Device {
		microphone.silent = source.kind == .None
		voiceSetOwnedText(&microphone.found, "")
		return
	}
	if opening == .Join {
		// Whoever joins starts anew, however the session before ended: with the microphone there
		// is, and with the mute that the voice bar shows.
		microphone.missing = false
		voiceSetOwnedText(&microphone.found, "")
		voiceDeleteNames(&microphone.listed)
	}
	if first {
		// Whoever joined to listen only and has chosen a microphone since is silent already.
		microphone.silent ||= engine.microphoneMissing
	}
	went := voiceDevicesWent(microphone.listed[:], engine.microphonesSeen[:])
	unasked := microphone.missing || went
	if opening != .Join && len(microphone.used) > 0 {
		// The default that stood in already follows the system like any other.
		stoodIn := opening == .Hotplug && microphone.stoodIn
		unasked ||= opening == .Rejoin || (engine.captureFellBack && !stoodIn)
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
	case microphone.silent || (unasked && !known):
		microphone.silent = false
		State_voiceMicrophoneFound(state, name)
	case len(microphone.found) == 0 || (known && name != microphone.found):
		State_voiceMicrophoneOwn(state, engine, name)
	case:
		// Still the one that was found, or the system's default is yet another one.
		voiceSetOwnedText(&microphone.found, name)
	}
}

// Notes which microphone the engine uses now: the system may have moved its default to another
// one since it was opened. Called when the devices change and before the engine stops. One that the
// engine has not seen in a list was never sent.
State_voiceMicrophoneNoteUsed :: proc(state: ^State) {
	microphone := &state.voice.microphone
	engine := state.voice.engine
	if engine == nil || microphone.missing || len(microphone.found) > 0 {
		return
	}
	name := VoiceEngine_microphoneName(engine)
	if voiceDeviceListed(engine.microphonesSeen[:], name) {
		voiceSetOwnedText(&microphone.used, name)
	}
}

// On every pass of the client's loop, because no event tells that the system moved its default:
// while voice waits for that there may be one to open now, and while a microphone that was found is
// muted, it may be another one, or the user's again. Returns whether the voice bar changed.
State_voiceMicrophoneTick :: proc(state: ^State) -> bool {
	microphone := &state.voice.microphone
	engine := state.voice.engine
	if engine == nil {
		return false
	}
	if engine.microphoneMissing {
		if !engine.microphonePending ||
		   time.tick_since(engine.microphoneTriedAt) < VOICE_MICROPHONE_RETRY {
			return false
		}
		return State_voiceRetryMicrophone(state) || !state.voice.engine.microphonePending
	}
	if len(microphone.found) == 0 {
		return false
	}
	name := VoiceEngine_microphoneName(engine)
	if len(name) == 0 || name == microphone.found {
		return false
	}
	if State_voiceMicrophoneIsUsed(state, name) {
		State_voiceMicrophoneOwn(state, engine, name)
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
// the mute stays: only the user takes it back. SDL may have connected the stream to another one
// since the engine listed them. Of one that is in no list nothing was sent, so nobody has used it
// yet; State_voiceMicrophoneNoteUsed takes it once it is listed.
@(private = "file")
State_voiceMicrophoneOwn :: proc(state: ^State, engine: ^VoiceEngine, name: string) {
	microphone := &state.voice.microphone
	if name == VOICE_UNNAMED_MICROPHONE || voiceDeviceListed(engine.microphonesSeen[:], name) {
		voiceSetOwnedText(&microphone.used, name)
	}
	voiceSetOwnedText(&microphone.found, "")
}
