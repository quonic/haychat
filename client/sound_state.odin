package client

// The sound of shared screens as the UI thread sees it (#226,
// docs/plan/2027-01-02-shared-sound.md): who shares it, who of them this client listens to, and
// this client's own. What the interface needs to ask and to call is here:
//
//   State_soundCanStart      why this computer's sound cannot be shared now (soundProblemText)
//   State_soundStart, _Stop  share it beside the own screen, and stop
//   State_soundIsShared      whether it goes out
//   State_soundSharedBy      whether somebody shares theirs
//   State_soundHearing       whether this client plays it, and why not (soundHearingNote)
//   State_soundSetVolume, State_soundSetMuted, State_soundUser
//   State_soundSetPlayed     the switch for all of the listener's part
//
// What the user is shown and clicks for it is in sound_ui.odin.
//
// State_initFromConfig calls State_soundSetPlayed; a state without that asks for no sound and plays
// none. With it, watching a screen brings its sound (S10), also while the picture is Paused.
// Deafening, muting it, Stop watching and leaving voice end the forwarding itself (S11), not only
// the playing.
//
// The own sound is the third place of ClientVideoState.local. It belongs to the own screen: it
// starts once the server has taken the screen, ends with it, and comes back with it after a
// reconnect.

import "../common"
import "core:strings"
import "core:time"

// One sound in the joined room, and what the server has of this client's wish for it.
SoundSubscription :: struct {
	userID:          int,
	streamSessionID: common.VideoStreamSessionID,
	sent:            common.VideoQuality,
	// It has one of the SOUND_LISTENS_MAX places.
	placed:          bool,
}

ClientSoundState :: struct {
	// This client plays others' sounds (State_soundSetPlayed).
	played:        bool,
	subscriptions: [dynamic]SoundSubscription,
	// The harness's sound-sink (owned); empty for none.
	sinkPath:      string,
}

ClientSoundState_deinit :: proc(sound: ^ClientSoundState) {
	delete(sound.subscriptions)
	delete(sound.sinkPath)
	sound^ = {}
}

// ── This computer's sound ─────────────────────────────────────────

// Why this computer's sound cannot be shared now, or .None.
State_soundCanStart :: proc(state: ^State) -> SoundProblem {
	voice := &state.voice
	if voice.status != .Joined || voice.roomID == 0 {
		return .NotInVoice
	}
	if !common.videoSettingsKindEnabled(State_videoSettings(state, voice.serverID), .ScreenSound) {
		return .ServerOff
	}
	permission := common.videoStreamKindPermission(.ScreenSound)
	if !State_hasRoomPermission(state, voice.serverID, voice.roomID, permission) {
		return .NoPermission
	}
	if State_soundSourceSpec(state).kind == .System {
		if problem := soundSystemProblem(); problem != .None {
			return problem
		}
	}
	return State_soundHasScreen(state) ? .None : .NoScreen
}

// Whether this client shares its screen, or is about to.
State_soundHasScreen :: proc(state: ^State) -> bool {
	screen := &state.video.local[.Screen]
	return screen.status != .Off || screen.wanted
}

// Whether this computer's sound goes out, or is about to.
State_soundIsShared :: proc(state: ^State) -> bool {
	return state.video.local[.ScreenSound].wanted
}

// Shares this computer's sound beside the own screen, as soon as that one runs. false with
// lastError set when it cannot (State_soundCanStart).
State_soundStart :: proc(state: ^State) -> bool {
	return State_videoStartStream(state, .ScreenSound)
}

State_soundStop :: proc(state: ^State) {
	State_videoStop(state, .ScreenSound)
}

// The source that the next start opens (the harness's sound-source); empty is the computer's own.
// false when spec does not parse.
State_soundSetSourceSpec :: proc(state: ^State, spec: string) -> bool {
	if len(spec) > 0 {
		if _, ok := soundParseSourceSpec(spec); !ok {
			return false
		}
	}
	local := &state.video.local[.ScreenSound]
	delete(local.spec)
	local.spec = strings.clone(spec)
	return true
}

// What the next start opens; the path is borrowed from the state.
@(private = "file")
State_soundSourceSpec :: proc(state: ^State) -> SoundSourceSpec {
	if text := state.video.local[.ScreenSound].spec; len(text) > 0 {
		if spec, ok := soundParseSourceSpec(text); ok {
			return spec
		}
	}
	return {kind = .System}
}

// Opens the capture once the server has taken the screen. The server hears of it when it is open
// (State_soundTickLocal).
State_soundOpenLocal :: proc(state: ^State) -> bool {
	local := &state.video.local[.ScreenSound]
	session := state.video.session
	if session == nil || local.status != .Off || state.video.local[.Screen].status != .Live {
		return true // State_soundTickLocal comes back to it
	}
	spec := State_soundSourceSpec(state)
	spec.path = strings.clone(spec.path)
	sender := new(SoundSender)
	if !SoundSender_init(sender, session, spec) || !SoundSender_start(sender) {
		delete(spec.path)
		free(sender)
		local.wanted = false
		State_videoSetError(state, soundProblemText(.CaptureEnded))
		return false
	}
	local.sound = sender
	local.status = .Opening
	State_soundBind(state)
	return true
}

// Ends the capture and the sending.
State_soundCloseLocal :: proc(state: ^State) {
	local := &state.video.local[.ScreenSound]
	sender := local.sound
	if sender == nil {
		return
	}
	// The voice thread lets go of the capture first.
	local.sound = nil
	State_soundBind(state)
	SoundSender_stop(sender)
	delete(sender.spec.path)
	free(sender)
}

// State_videoTick's part: announces a capture that has opened, ends one that failed, and starts one
// that waits for the screen.
State_soundTickLocal :: proc(state: ^State) {
	local := &state.video.local[.ScreenSound]
	sender := local.sound
	if sender == nil {
		// A screen that was to come back after a reconnect, and did not, takes its sound along.
		local.wanted &&= State_soundHasScreen(state)
		if local.wanted {
			_ = State_soundOpenLocal(state)
		}
		return
	}
	if problem := SoundCapture_problem(&sender.capture); problem != .None {
		State_videoEndLocal(state, .ScreenSound, soundProblemText(problem))
		return
	}
	if local.status != .Opening || !SoundSender_isOpen(sender) {
		return
	}
	sent := VideoSession_sendControl(
		sender.session,
		VideoControlRequest {
			kind = .Start,
			roomID = sender.session.roomID,
			streamKind = .ScreenSound,
			streamSessionID = sender.streamSessionID,
			temporalLayers = 1,
		},
	)
	if sent {
		local.status = .Starting
	}
}

// What this client's own sound takes of the session's limits, for the pictures to make room, and
// whether its frames go out twice. Tells the sender, too.
State_soundApplyTarget :: proc(state: ^State, session: ^VideoSession) -> SoundRates {
	local := &state.video.local[.ScreenSound]
	if local.sound == nil || !local.hasBitrate {
		return {}
	}
	sealed := session.encryption.enabled
	kbps := local.bitrate.targetKbps
	twice := soundCopyFits(kbps, sealed, session.limits)
	SoundSender_setTarget(local.sound, kbps, twice, local.bitrate.paused)
	return local.bitrate.paused ? {} : soundRates(kbps, sealed, twice)
}

// ── Others' sounds ────────────────────────────────────────────────

// Turns the listener's part on or off: with it, watching a screen brings its sound.
State_soundSetPlayed :: proc(state: ^State, played: bool) {
	state.video.sound.played = played
	State_soundSync(state)
}

// What the server last listed of the sounds in a room (only while this client is in its voice).
// Borrowed until the next video event.
State_soundRoomStreams :: proc(state: ^State, serverID, roomID: int) -> []common.VideoStreamInfo {
	for &entry in state.video.roomStreams {
		if entry.serverID == serverID && entry.roomID == roomID {
			return entry.sounds[:]
		}
	}
	return nil
}

// Whether userID shares sound in this room, watched or not.
State_soundSharedBy :: proc(state: ^State, serverID, roomID, userID: int) -> bool {
	for stream in State_soundRoomStreams(state, serverID, roomID) {
		if stream.userId == userID {
			return true
		}
	}
	return false
}

// What becomes of another user's shared sound here.
SoundHearing :: enum u8 {
	None, // they share none
	NotPlayed, // State_soundSetPlayed is off
	NotWatching, // it comes with their screen
	Muted,
	Deafened,
	TooMany, // SOUND_LISTENS_MAX others are heard
	Heard,
}

// A sentence for the user where there is something to say, or "".
soundHearingNote :: proc(hearing: SoundHearing) -> string {
	#partial switch hearing {
	case .TooMany:
		return "You already hear 4 screens. Stop watching one of them to hear this one too."
	}
	return ""
}
#assert(SOUND_LISTENS_MAX == 4)

State_soundHearing :: proc(state: ^State, serverID, roomID, userID: int) -> SoundHearing {
	if !State_soundSharedBy(state, serverID, roomID, userID) {
		return .None
	}
	if hearing := State_soundWish(state, serverID, roomID, userID); hearing != .Heard {
		return hearing
	}
	for sub in state.video.sound.subscriptions {
		if sub.userID == userID && sub.placed {
			return .Heard
		}
	}
	return .TooMany
}

// The same without a look at how many there are.
@(private = "file")
State_soundWish :: proc(state: ^State, serverID, roomID, userID: int) -> SoundHearing {
	if !state.video.sound.played {
		return .NotPlayed
	}
	screen := State_videoSubscription(state, {serverID, roomID, userID, .Screen})
	if screen == nil || !screen.watched {
		return .NotWatching
	}
	if _, muted := State_soundUser(state, serverID, userID); muted {
		return .Muted
	}
	return state.voice.deafened ? .Deafened : .Heard
}

// How loud userID's shared sound is here (1: as it is sent), and whether the user muted it. Kept in
// the server's config entry, beside the same for the voice (user_voice.odin).
State_soundUser :: proc(state: ^State, serverID, userID: int) -> (volume: f32, muted: bool) {
	server, ok := State_serverConfig(state, serverID)
	if !ok {
		return 1, false
	}
	return Server_userScreen(server^, userID)
}

// persist is false while a slider is dragged, as for State_setUserVoiceVolume.
State_soundSetVolume :: proc(
	state: ^State,
	serverID, userID: int,
	volume: f32,
	persist := true,
) -> bool {
	_, muted := State_soundUser(state, serverID, userID)
	return State_soundSetUser(state, serverID, userID, volume, muted, persist)
}

State_soundSetMuted :: proc(state: ^State, serverID, userID: int, muted: bool) -> bool {
	volume, _ := State_soundUser(state, serverID, userID)
	return State_soundSetUser(state, serverID, userID, volume, muted)
}

// Takes effect at once, for a sound that plays too. false when nothing was stored: an unknown
// server, an invalid user ID, or SERVER_USER_VOICE_MAX_ENTRIES others have something of their own.
@(private = "file")
State_soundSetUser :: proc(
	state: ^State,
	serverID, userID: int,
	volume: f32,
	muted: bool,
	persist := true,
) -> bool {
	server, ok := State_serverConfig(state, serverID)
	if !ok || !Server_setUserScreen(server, userID, volume, muted) {
		return false
	}
	if persist {
		State_saveConfig(state)
	}
	State_soundSync(state)
	return true
}
#assert(SERVER_USER_VOICE_VOLUME_MAX == VOICE_SPEAKER_GAIN_MAX)

// Brings what is listened to, and what the server is asked for, in line with the room's list, the
// watched screens, the mutes and deafening. Whatever changes one of them calls it, and each tick
// (State_videoFlushSubscriptions).
State_soundSync :: proc(state: ^State) {
	sound := &state.video.sound
	session := state.video.session
	if session == nil {
		clear(&sound.subscriptions)
		return
	}
	streams := State_soundRoomStreams(state, session.serverID, session.roomID)
	for index := len(sound.subscriptions) - 1; index >= 0; index -= 1 {
		sub := &sound.subscriptions[index]
		found := false
		for stream in streams {
			if stream.userId == sub.userID {
				found = true
				if stream.streamSessionId != sub.streamSessionID {
					// A new run, which the server starts at Off again.
					sub.streamSessionID = stream.streamSessionId
					sub.sent = .Off
				}
			}
		}
		if !found {
			ordered_remove(&sound.subscriptions, index)
		}
	}
	add: for stream in streams {
		if stream.userId == session.selfUserID {
			continue
		}
		for sub in sound.subscriptions {
			if sub.userID == stream.userId {
				continue add
			}
		}
		append(
			&sound.subscriptions,
			SoundSubscription {
				userID = stream.userId,
				streamSessionID = stream.streamSessionId,
				sent = .Off,
			},
		)
	}

	// Who is heard already keeps their place.
	listens: [SOUND_LISTENS_MAX]SoundListen
	count := 0
	for &sub in sound.subscriptions {
		wish := State_soundWish(state, session.serverID, session.roomID, sub.userID)
		sub.placed &&= wish == .Heard
		if sub.placed {
			count += 1
		}
	}
	for &sub in sound.subscriptions {
		if !sub.placed && count < SOUND_LISTENS_MAX {
			wish := State_soundWish(state, session.serverID, session.roomID, sub.userID)
			sub.placed = wish == .Heard
			if sub.placed {
				count += 1
			}
		}
	}
	count = 0
	for sub in sound.subscriptions {
		if sub.placed {
			volume, _ := State_soundUser(state, session.serverID, sub.userID)
			listens[count] = {sub.userID, sub.streamSessionID, volume}
			count += 1
		}
	}
	State_soundListen(state, session, listens[:count])

	// The playout is ready before the first frame can come.
	for &sub in sound.subscriptions {
		quality := common.VideoQuality.Full if sub.placed else .Off
		if quality != sub.sent &&
		   VideoSession_sendControl(
			   session,
			   VideoControlRequest {
				   kind = .Subscribe,
				   roomID = session.roomID,
				   userID = sub.userID,
				   streamKind = .ScreenSound,
				   quality = quality,
			   },
		   ) {
			sub.sent = quality
		}
	}
}

// Gives the playout its list when it changed, and the voice thread the playout while there is one.
@(private = "file")
State_soundListen :: proc(state: ^State, session: ^VideoSession, listens: []SoundListen) {
	playout := &session.sound
	same := len(listens) == playout.listenCount
	for listen, index in listens {
		same &&= listen == playout.listens[index]
	}
	if !same {
		SoundPlayout_setListens(playout, listens, time.tick_now()._nsec)
	}
	State_soundBind(state)
	if len(listens) == 0 && !same {
		SoundPlayout_rest(playout)
	}
}

// Tells the voice engine what there is to play and what is shared. After each change of it, and of
// the engine.
State_soundBind :: proc(state: ^State) {
	engine := state.voice.engine
	if engine == nil {
		return
	}
	playout: ^SoundPlayout
	if session := state.video.session; session != nil && SoundPlayout_isListening(&session.sound) {
		playout = &session.sound
	}
	capture: ^SoundCapture
	if sender := state.video.local[.ScreenSound].sound; sender != nil {
		capture = &sender.capture
	}
	// Only this thread binds.
	if engine.soundPlayout != playout || engine.soundCapture != capture {
		VoiceEngine_bindSound(engine, playout, capture)
	}
}

// Ends all of it with the video session, before that is freed and while the engine may still run.
State_soundStopSession :: proc(state: ^State, session: ^VideoSession) {
	State_soundListen(state, session, {})
	clear(&state.video.sound.subscriptions)
}

// Where the sounds also go (the harness's sound-sink): see SoundPlayout_setSink.
State_soundSetSink :: proc(state: ^State, path: string) -> bool {
	if len(path) > VIDEO_SINK_PATH_MAX {
		return false
	}
	delete(state.video.sound.sinkPath)
	state.video.sound.sinkPath = strings.clone(path)
	if session := state.video.session; session != nil {
		return SoundPlayout_setSink(&session.sound, path)
	}
	return true
}

