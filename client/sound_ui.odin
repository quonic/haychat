package client

// What the user sees and clicks of a shared screen's sound (#226,
// docs/plan/2027-01-02-shared-sound.md section 7). What it does is in sound_state.odin, and
// view_video.odin, view_voice.odin and context_menu.odin draw it.
//
// Who shares a screen:
//   - has the button Sound in a row of its own in the voice bar. It is lit while the sound goes
//     out, and grey, with the reason, where it cannot.
//   - finds the same choice in the monitor picker and in the menu of Screen, for before.
//   - is told once what the others will hear, before the first time: in the picker and the menu
//     beside the box, and by a question after the first click on Sound (share_sound is unset until
//     then).
//   - gets the last choice again with the next screen. Where no dialog of ours came first
//     (Wayland), a note with Turn off says so once the sound goes out, or why it does not.
//
// Who listens has a sign on the screen's tile, which turns its sound off and on, and the volume in
// the menus.

import "../common"
import "core:fmt"

// How long the note about sound that came by itself stays.
SOUND_NOTICE_MS :: 8000

// What everybody who shares sound has to know before the first time.
SOUND_SHARES_TEXT ::
	"Everybody who watches your screen hears everything this computer plays, also notifications " +
	"and other calls. Only the voices from HayChat are left out."
// The same for a tooltip, which has no width of its own.
SOUND_SHARES_LINES ::
	"Everybody who watches your screen hears everything this computer plays,\n" +
	"also notifications and other calls. Only the voices from HayChat are left out."
SOUND_CAME_ALONG_TEXT :: "The sound of this computer is shared too."
SOUND_MISSING_TEXT :: "Your screen is shared without sound."
SOUND_CROWD_TEXT :: "Nobody hears more than 4 screens at once, so some may not hear yours."
#assert(SOUND_LISTENS_MAX == 4)
SOUND_NOT_KEPT_TEXT ::
	"Nothing changed, because HayChat remembers this for at most 256 people on a server."
#assert(SERVER_USER_VOICE_MAX_ENTRIES == 256)

SoundUIState :: struct {
	// The question before the first time stands in the voice bar.
	asking:       bool,
	// A screen was shared with no dialog of ours before it, with the sound on: to be said once it
	// goes out, or that it does not.
	awaited:      bool,
	// The note about it stays until then (the UI's clock), 0 for none.
	untilMS:      u64,
	// The note says that the sound did not come along.
	missing:      bool,
	// The box in the open monitor picker.
	pickerShares: bool,
}

// ── Sharing it ────────────────────────────────────────────────────

// Why sound could not go out with a screen, whether one is shared now or not.
State_soundProblem :: proc(state: ^State) -> SoundProblem {
	problem := State_soundCanStart(state)
	return problem == .NoScreen ? .None : problem
}

// Whether the box Share sound is ticked: what goes out while a screen is shared, else the last
// choice.
State_soundBoxTicked :: proc(state: ^State) -> bool {
	if State_soundHasScreen(state) {
		return State_soundIsShared(state)
	}
	share, _ := Config_shareSound(state.config)
	return share
}

// The user's choice, wherever it was made: kept for the next screen, and done for the one that is
// shared now.
State_soundChoose :: proc(state: ^State, share: bool) {
	State_soundClearNotice(state)
	if before, chosen := Config_shareSound(state.config); !chosen || before != share {
		state.config.share_sound = share
		State_saveConfig(state)
	}
	switch {
	case !share:
		if State_soundIsShared(state) {
			State_soundStop(state)
		}
	case State_soundHasScreen(state):
		_ = State_soundStart(state)
	}
}

@(private = "file")
State_soundClearNotice :: proc(state: ^State) {
	state.videoUI.sound = {
		pickerShares = state.videoUI.sound.pickerShares,
	}
}

// The button Sound.
State_soundToggle :: proc(state: ^State) {
	_, chosen := Config_shareSound(state.config)
	switch {
	case State_soundIsShared(state):
		State_soundChoose(state, false)
	case State_soundProblem(state) != .None:
	// The button is grey and says why.
	case !chosen:
		state.videoUI.sound.asking = !state.videoUI.sound.asking
	case:
		State_soundChoose(state, true)
	}
}

// The screen that the monitor picker chose has started: its box decides.
State_soundPicked :: proc(state: ^State) {
	if State_soundProblem(state) != .None {
		return // the box was grey, and the choice stays as it was
	}
	share := state.videoUI.sound.pickerShares
	if _, chosen := Config_shareSound(state.config); share || chosen {
		State_soundChoose(state, share)
	}
}

// A screen has started without a dialog of ours: the sound comes along if it did the last time.
State_soundComeAlong :: proc(state: ^State) {
	if share, _ := Config_shareSound(state.config); !share {
		return
	}
	if State_soundProblem(state) == .None {
		_ = State_soundStart(state)
	}
	state.videoUI.sound.awaited = true
}

// Once a frame (State_videoUpdateViewing): says that the sound came along, or that it did not, once
// the screen is there, and takes down what is no longer true. dueMS says when to draw again, 0 for
// not until something changes.
State_soundUpdateNotice :: proc(state: ^State, windowSeen: bool, nowMS: u64) -> (dueMS: u64) {
	notice := &state.videoUI.sound
	if !State_soundHasScreen(state) {
		State_soundClearNotice(state)
		return 0
	}
	shared := State_soundIsShared(state)
	problem := State_soundProblem(state)
	notice.asking &&= !shared && problem == .None
	if notice.awaited && windowSeen && state.video.local[.Screen].status == .Live {
		switch {
		case !shared:
			notice.awaited = false
			// Without a problem it was there and ended, which has a message of its own.
			notice.missing = problem != .None
			notice.untilMS = problem != .None ? nowMS + SOUND_NOTICE_MS : 0
		case state.video.local[.ScreenSound].status == .Live:
			notice.awaited = false
			notice.untilMS = nowMS + SOUND_NOTICE_MS
		}
	}
	if nowMS >= notice.untilMS || (notice.missing ? problem == .None : !shared) {
		notice.untilMS = 0
		notice.missing = false
	}
	return notice.untilMS
}

// ── View models ───────────────────────────────────────────────────

SOUND_BUTTON_LABEL :: "Sound"
// The box in the picker and the menu, and the question's yes.
SOUND_SHARE_LABEL :: "Share sound"
SOUND_ON_LABEL :: "Sound on"
SOUND_STARTING_LABEL :: "Sound…"

// The voice bar's Sound; no label while no screen is shared.
soundBarButton :: proc(state: ^State) -> (button: VoiceBarVideoButton) {
	#partial switch state.video.local[.Screen].status {
	case .Starting, .Live:
	case:
		return
	}
	button.label = SOUND_BUTTON_LABEL
	button.enabled = true
	if State_soundIsShared(state) {
		button.active = true
		button.busy = state.video.local[.ScreenSound].status != .Live
		button.label = button.busy ? SOUND_STARTING_LABEL : SOUND_ON_LABEL
		button.reason = SOUND_SHARES_LINES + "\nClick to turn it off."
		return
	}
	if problem := State_soundProblem(state); problem != .None {
		button.enabled = false
		button.reason = soundProblemText(problem)
		return
	}
	button.reason = "Share the sound of this computer too.\n" + SOUND_SHARES_LINES
	return
}

// What the voice bar says above its buttons about this computer's sound. Static or temp.
SoundBarNote :: struct {
	text:   string, // "" for nothing
	// The question before the first time: Share sound and Cancel.
	asks:   bool,
	// It came by itself: Turn off.
	offers: bool,
}

buildSoundBarNote :: proc(state: ^State) -> SoundBarNote {
	notice := &state.videoUI.sound
	switch {
	case notice.asking:
		return {text = SOUND_SHARES_TEXT, asks = true}
	case notice.untilMS != 0 && notice.missing:
		text := soundProblemText(State_soundProblem(state))
		return {text = fmt.tprintf("%s %s", SOUND_MISSING_TEXT, text)}
	case notice.untilMS != 0:
		return {text = SOUND_CAME_ALONG_TEXT, offers = true}
	case State_soundIsShared(state) && State_soundOthersSharing(state) >= SOUND_LISTENS_MAX:
		return {text = SOUND_CROWD_TEXT}
	}
	return {}
}

// How many others share sound in the call's room.
@(private = "file")
State_soundOthersSharing :: proc(state: ^State) -> (count: int) {
	voice := &state.voice
	selfUserID := State_selfUserID(state, voice.serverID)
	for stream in State_soundRoomStreams(state, voice.serverID, voice.roomID) {
		count += stream.userId != selfUserID ? 1 : 0
	}
	return count
}

// What the tile of userID's screen says of its sound: a mute also before the screen is watched, and
// nothing where this client plays no sound at all.
soundTileHearing :: proc(state: ^State, serverID, roomID, userID: int) -> SoundHearing {
	hearing := State_soundHearing(state, serverID, roomID, userID)
	#partial switch hearing {
	case .NotPlayed:
		return .None
	case .NotWatching:
		if _, muted := State_soundUser(state, serverID, userID); muted {
			return .Muted
		}
	}
	return hearing
}

// The sign for a tile's sound. click says that a click turns it off or on.
SoundSign :: struct {
	icon:  string, // "" for none
	// Beside the icon where there is room: why a sound is not heard.
	word:  string,
	hint:  string,
	click: bool,
}

SOUND_ON_ICON :: VOICE_SPEAKER_ICON
SOUND_OFF_ICON :: "🔇"

soundSign :: proc(hearing: SoundHearing, isSelf: bool) -> SoundSign {
	if isSelf {
		if hearing == .None {
			return {}
		}
		return {icon = SOUND_ON_ICON, hint = "The others hear what this computer plays."}
	}
	switch hearing {
	case .None, .NotPlayed:
	case .Heard:
		return {SOUND_ON_ICON, "", "Click to turn the sound of this screen off.", true}
	case .NotWatching:
		return {SOUND_ON_ICON, "", "This screen has sound. Click to turn it off before you watch.", true}
	case .Muted:
		hint := "You turned the sound of this screen off. Click to turn it on."
		return {SOUND_OFF_ICON, "sound off", hint, true}
	case .Deafened:
		return {SOUND_OFF_ICON, "", "You hear nothing while you are deafened.", false}
	case .TooMany:
		return {SOUND_OFF_ICON, "", soundHearingNote(.TooMany), false}
	}
	return {}
}

// A click on the sign of userID's screen.
State_soundSignClicked :: proc(state: ^State, serverID, userID: int) {
	_, muted := State_soundUser(state, serverID, userID)
	stored := State_soundSetMuted(state, serverID, userID, !muted)
	State_soundSayWhetherKept(state, stored)
}

// After the user set the volume or the mute of somebody's screen: says in the voice bar that it was
// not stored, and takes that back once it was.
State_soundSayWhetherKept :: proc(state: ^State, stored: bool) {
	if !stored {
		State_videoSetError(state, SOUND_NOT_KEPT_TEXT)
	} else if state.video.lastError == SOUND_NOT_KEPT_TEXT {
		State_videoSetError(state, "")
	}
}

// Marks who shares sound, watched or not.
soundMarkSharers :: proc(
	state: ^State,
	serverID, roomID: int,
	rows: []VoiceParticipantRow,
) {
	if !state.video.sound.played {
		return
	}
	for &row in rows {
		row.sharesSound = State_soundSharedBy(state, serverID, roomID, row.userID)
	}
}

// Whether the menus of userID have the entries for their screens' sound: while they share some, and
// where the user has set something for it.
State_soundHasMenu :: proc(state: ^State, serverID, userID: int) -> bool {
	volume, muted := State_soundUser(state, serverID, userID)
	if muted || volume != 1 {
		return true
	}
	voice := &state.voice
	return(
		state.video.sound.played &&
		voice.serverID == serverID &&
		State_soundSharedBy(state, serverID, voice.roomID, userID) \
	)
}
