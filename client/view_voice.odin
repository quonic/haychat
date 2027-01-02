package client

import "../common"
import "core:fmt"
import "ui"

// Voice in the window (voice-rooms-design.md 5.3): participant rows in the channel list, the
// voice bar at the bottom of the sidebar, and the Settings → Voice section. Everything shown
// comes from the view models in voice_view_model.odin; clicks call the State actions after
// drawing, because they can reallocate what was drawn.

VOICE_PARTICIPANT_INDENT :: 24
VOICE_DOT_SIZE :: 10
VOICE_METER_HEIGHT :: 6
VOICE_SETTINGS_METER_HEIGHT :: 10
VOICE_SLIDER_HEIGHT :: 22
// While audio meters move, the frame loop redraws this often (design 5.3: about 100 ms).
VOICE_REDRAW_INTERVAL_MS :: 100
VOICE_SPEAKER_ICON :: "🔊"
VOICE_INDICATOR_END_GAP :: 4

// A round dot; with ring set, a ring of that color around the dot's own fill.
@(private = "file")
viewVoiceDot :: proc(ctx: ^ui.Context, r: ui.Rect, fill: ui.Color, ring: Maybe(ui.Color) = nil) {
	if color, hasRing := ring.?; hasRing {
		ui.fillRoundedRect(ctx, r, r.w / 2, color)
		inner := ui.shrink(r, max(1, ui.dp(ctx, 2)))
		ui.fillRoundedRect(ctx, inner, inner.w / 2, fill)
		return
	}
	ui.fillRoundedRect(ctx, r, r.w / 2, fill)
}

// The speaker icon at the right of a Channel row with anyone in its voice. Takes its width
// from content.
viewChannelVoiceIndicator :: proc(ctx: ^ui.Context, content: ^ui.Rect, voiceUsers: int) {
	if voiceUsers <= 0 {
		return
	}
	text := fmt.tprintf("%s %d", VOICE_SPEAKER_ICON, voiceUsers)
	width := ui.textSize(ui.textGet(ctx, 0, .Regular, text)).x
	// A little room before the row's end, which the selected highlight rounds off.
	endGap := ui.dp(ctx, VOICE_INDICATOR_END_GAP)
	_ = ui.cutRight(content, endGap)
	r := ui.cutRight(content, width)
	// The count's last glyph can draw a pixel past its measured advance; a clip exactly as
	// wide as the text shaved it off, so the clip reaches into the end gap.
	r.w += endGap
	ui.label(ctx, r, text, ctx.theme.fgMuted)
	_ = ui.cutRight(content, ui.dp(ctx, 6))
}

// One user in a room's voice, indented under the room: a dot ringed green while they speak,
// their name, and mute and deafen marks.
viewVoiceParticipantRow :: proc(ctx: ^ui.Context, serverID: int, row: SidebarRow, rect: ui.Rect) {
	participant := row.voice
	content := ui.shrinkXY(rect, ui.dp(ctx, ctx.theme.padding), 0)
	_ = ui.cutLeft(&content, ui.dp(ctx, VOICE_PARTICIPANT_INDENT - ctx.theme.padding))
	dotSize := ui.dp(ctx, VOICE_DOT_SIZE)
	dot := ui.Rect{content.x, content.y + (content.h - dotSize) / 2, dotSize, dotSize}
	if participant.speaking {
		viewVoiceDot(ctx, dot, ctx.theme.surface, ctx.theme.success)
	} else {
		viewVoiceDot(ctx, dot, ctx.theme.border)
	}
	_ = ui.cutLeft(&content, dotSize + ui.dp(ctx, 8))

	marks := ""
	if participant.deafened {
		marks = "deafened"
	} else if participant.muted {
		marks = "muted"
	} else if len(participant.keyNote) > 0 {
		// Protocol 21: an encrypted room's participant this client cannot hear yet.
		marks = participant.keyNote == VOICE_E2EE_CLOCK_NOTE ? "clock" : "no key"
	}
	if len(marks) > 0 {
		width := ui.textSize(ui.textGet(ctx, 0, .Regular, marks)).x
		marked := participant.muted || participant.deafened
		markColor := marked ? ctx.theme.danger : ctx.theme.fgMuted
		ui.label(ctx, ui.cutRight(&content, width), marks, markColor)
		_ = ui.cutRight(&content, ui.dp(ctx, 6))
	}
	if participant.sharesSound {
		width := ui.textSize(ui.textGet(ctx, 0, .Regular, SOUND_ON_ICON)).x
		ui.label(ctx, ui.cutRight(&content, width), SOUND_ON_ICON, ctx.theme.fgMuted)
		_ = ui.cutRight(&content, ui.dp(ctx, 6))
	}
	color := participant.speaking ? ctx.theme.fg : ctx.theme.fgMuted
	ui.label(ctx, content, row.label, color, participant.isSelf ? .Bold : .Regular)

	status := participant.speaking ? "Speaking" : "In voice"
	if participant.deafened {
		status = fmt.tprintf("%s, deafened", status)
	} else if participant.muted {
		status = fmt.tprintf("%s, muted", status)
	}
	if len(participant.keyNote) > 0 {
		status = fmt.tprintf("%s. %s", status, participant.keyNote)
	}
	if participant.sharesSound {
		status = fmt.tprintf("%s. Shares a screen with sound", status)
	}
	id := ui.idOf("voice-participant", serverID, row.roomID, participant.userID)
	ui.tooltip(ctx, id, rect, status)
}

// The guard (ui/guard.odin) of what stands in the place of the voice controls when voice ended by
// itself, taken over on another device for example: Dismiss where Mute was, and Join voice in the
// room's header where Leave voice was, which would take voice back. 0 without such a notice.
voiceNoticeGuard :: proc(state: ^State) -> ui.ID {
	view := buildVoiceBarView(state)
	if view.kind != .Notice && view.kind != .Unavailable {
		return 0
	}
	return ui.ID(ui.hashString(ui.hashString(0, "voice-notice-guard"), view.text))
}

// The height the voice bar takes for view at width, 0 when hidden.
@(private = "file")
voiceBarHeight :: proc(ctx: ^ui.Context, view: ^VoiceBarView, width: f32) -> f32 {
	if view.kind == .Hidden {
		return 0
	}
	padding := ui.dp(ctx, PANEL_PADDING)
	textW := width - ui.dp(ctx, VOICE_DOT_SIZE + 8)
	height := padding * 3 + ui.wrappedTextHeight(ctx, view.text, textW)
	if view.showLevel {
		height += ui.dp(ctx, VOICE_METER_HEIGHT) + padding
	}
	if len(view.note) > 0 {
		height += ui.wrappedTextHeight(ctx, view.note, width) + padding
	}
	height += viewSoundNoteHeight(ctx, view.sound, width)
	if len(view.soundButton.label) > 0 {
		height += ui.dp(ctx, ROW_HEIGHT) + ui.dp(ctx, 4)
	}
	if view.showVideo {
		// #208: Camera and Screen under Mute, Deafen and Leave, and the last video error.
		height += ui.dp(ctx, ROW_HEIGHT) + ui.dp(ctx, 4)
		if len(view.videoError) > 0 {
			height += ui.wrappedTextHeight(ctx, view.videoError, width) + padding
		}
	}
	return height + ui.dp(ctx, ROW_HEIGHT)
}

// The voice bar at the bottom of the sidebar, shown while voice is active, on its way, or
// reporting a problem.
viewVoiceBar :: proc(state: ^State, ctx: ^ui.Context, area: ^ui.Rect) {
	view := buildVoiceBarView(state)
	inner := ui.dp(ctx, 16)
	height := voiceBarHeight(ctx, &view, area.w - inner * 2)
	if height <= 0 {
		return
	}
	bar := ui.cutBottom(area, height)
	ui.fillRect(ctx, bar, ctx.theme.elevated)
	ui.divider(ctx, ui.Rect{bar.x, bar.y, bar.w, 1})
	padding := ui.dp(ctx, PANEL_PADDING)
	// In a low window it does not all fit. Then the text at the top goes, never Leave below it.
	content := ui.shrinkXY({bar.x, bar.y + bar.h - height, bar.w, height}, inner, 0)
	ui.pushClip(ctx, bar)
	defer ui.popClip(ctx)
	_ = ui.cutTop(&content, padding * 1.5)

	// Status line: a dot that is green while you speak, then the text.
	textColor := view.isError ? ctx.theme.danger : ctx.theme.fg
	dotSize := ui.dp(ctx, VOICE_DOT_SIZE)
	textW := content.w - dotSize - ui.dp(ctx, 8)
	textH := ui.wrappedTextHeight(ctx, view.text, textW)
	line := ui.cutTop(&content, textH)
	dot := ui.Rect{line.x, line.y + (ui.lineHeight(ctx) - dotSize) / 2, dotSize, dotSize}
	dotColor := ctx.theme.warning
	switch view.kind {
	case .Joined:
		dotColor = view.speaking ? ctx.theme.success : ctx.theme.border
	case .Unavailable, .Notice:
		dotColor = ctx.theme.danger
	case .Joining, .Rejoining, .Hidden:
	}
	if view.kind == .Joined && view.speaking {
		viewVoiceDot(ctx, dot, ctx.theme.elevated, ctx.theme.success)
	} else {
		viewVoiceDot(ctx, dot, dotColor)
	}
	_ = ui.cutLeft(&line, dotSize + ui.dp(ctx, 8))
	ui.wrappedLabel(ctx, line, view.text, textColor)
	_ = ui.cutTop(&content, padding)

	if view.showLevel {
		meter := ui.cutTop(&content, ui.dp(ctx, VOICE_METER_HEIGHT))
		fraction := ui.rangeFraction(view.levelDB, VOICE_METER_FLOOR_DB, VOICE_METER_CEILING_DB)
		meterColor := view.speaking ? ctx.theme.success : ctx.theme.fgMuted
		ui.levelMeter(ctx, meter, fraction, {color = meterColor})
		_ = ui.cutTop(&content, padding)
	}
	if len(view.note) > 0 {
		noteH := ui.wrappedTextHeight(ctx, view.note, content.w)
		ui.wrappedLabel(ctx, ui.cutTop(&content, noteH), view.note, ctx.theme.fgMuted)
		_ = ui.cutTop(&content, padding)
	}

	// #226: what this computer's sound does, above the other buttons: the bar grows upwards, so
	// none of them moves when a screen is shared and when that ends.
	soundAnswer := viewSoundNote(ctx, &content, view.sound)
	soundClicked := false
	if len(view.soundButton.label) > 0 {
		soundRow := ui.cutTop(&content, ui.dp(ctx, ROW_HEIGHT))
		_ = ui.cutTop(&content, ui.dp(ctx, 4))
		soundID := ui.idOf("voice-screen-sound")
		// It comes when the screen is shared, which may be a while after the click, and the sound
		// may end by itself. A click that turns the sound off always counts: a guard starts again
		// with the window's focus, so it would hold back somebody who comes from the film.
		if !view.soundButton.active {
			ui.beginGuard(ctx, soundID)
		}
		soundClicked = viewVoiceBarToggle(ctx, soundID, soundRow, view.soundButton)
		ui.endGuard(ctx)
	}

	buttons := ui.cutTop(&content, ui.dp(ctx, ROW_HEIGHT))
	gap := ui.dp(ctx, 4)
	muteClicked, deafenClicked, leaveClicked, dismissClicked := false, false, false, false
	if view.showControls {
		buttonW := (buttons.w - gap * 2) / 3
		muteOptions := ui.ButtonOptions {
			align      = .Center,
			selected   = view.muted,
			background = view.muted ? ctx.theme.selected : ctx.theme.hover,
			color      = view.muted ? ctx.theme.danger : ctx.theme.fg,
		}
		deafenOptions := muteOptions
		if len(view.muteBlocker) > 0 {
			muteOptions.color = ctx.theme.fgMuted
		}
		muteText := view.muted ? "Unmute" : "Mute"
		muteRect := ui.cutLeft(&buttons, buttonW)
		muteID := ui.idOf("voice-mute")
		muteClicked = ui.button(ctx, muteID, muteRect, muteText, muteOptions)
		if len(view.muteBlocker) > 0 {
			ui.tooltip(ctx, muteID, muteRect, view.muteBlocker)
		}
		_ = ui.cutLeft(&buttons, gap)
		deafenOptions.selected = view.deafened
		deafenOptions.background = view.deafened ? ctx.theme.selected : ctx.theme.hover
		deafenOptions.color = view.deafened ? ctx.theme.danger : ctx.theme.fg
		deafenText := view.deafened ? "Undeafen" : "Deafen"
		deafenClicked = ui.button(
			ctx,
			ui.idOf("voice-deafen"),
			ui.cutLeft(&buttons, buttonW),
			deafenText,
			deafenOptions,
		)
		_ = ui.cutLeft(&buttons, gap)
		leaveOptions := ui.ButtonOptions {
			align      = .Center,
			color      = ctx.theme.onPrimary,
			background = ctx.theme.danger,
		}
		leaveClicked = ui.button(ctx, ui.idOf("voice-leave"), buttons, "Leave", leaveOptions)
	} else {
		dismissOptions := ui.ButtonOptions {
			align      = .Center,
			background = ctx.theme.hover,
		}
		ui.beginGuard(ctx, voiceNoticeGuard(state))
		dismissClicked = ui.button(
			ctx,
			ui.idOf("voice-dismiss"),
			ui.cutLeft(&buttons, ui.dp(ctx, 96)),
			"Dismiss",
			dismissOptions,
		)
		ui.endGuard(ctx)
	}

	cameraClicked, screenClicked := false, false
	if view.showVideo {
		_ = ui.cutTop(&content, ui.dp(ctx, 4))
		videoRow := ui.cutTop(&content, ui.dp(ctx, ROW_HEIGHT))
		cameraClicked, screenClicked = viewVoiceBarVideoButtons(state, ctx, videoRow)
		if len(view.videoError) > 0 {
			_ = ui.cutTop(&content, padding)
			errorH := ui.wrappedTextHeight(ctx, view.videoError, content.w)
			ui.wrappedLabel(ctx, ui.cutTop(&content, errorH), view.videoError, ctx.theme.warning)
		}
	}

	switch {
	case cameraClicked:
		State_videoToggleCamera(state)
	case screenClicked:
		State_videoToggleScreen(state)
	case soundClicked:
		State_soundToggle(state)
	case soundAnswer == .Share:
		State_soundChoose(state, true)
	case soundAnswer == .TurnOff:
		State_soundChoose(state, false)
	case soundAnswer == .Cancel:
		state.videoUI.sound.asking = false
	case muteClicked:
		State_voiceToggleMuted(state)
	case deafenClicked:
		State_setVoiceDeafened(state, !state.voice.deafened)
	case leaveClicked, dismissClicked:
		// Dismiss uses the same action: it clears the error, and there is nothing to leave.
		State_leaveVoice(state)
	}
}

// What the user answered to the note about this computer's sound (sound_ui.odin).
@(private = "file")
SoundNoteAnswer :: enum u8 {
	None,
	Share,
	Cancel,
	TurnOff,
}

@(private = "file")
viewSoundNoteHeight :: proc(ctx: ^ui.Context, note: SoundBarNote, width: f32) -> f32 {
	if len(note.text) == 0 {
		return 0
	}
	height := ui.wrappedTextHeight(ctx, note.text, width) + ui.dp(ctx, PANEL_PADDING)
	if note.asks || note.offers {
		height += ui.dp(ctx, ROW_HEIGHT) + ui.dp(ctx, PANEL_PADDING)
	}
	return height
}

// Above the toggle Sound. Widget IDs: voice-sound-share and voice-sound-cancel for the question,
// voice-sound-off for the note.
@(private = "file")
viewSoundNote :: proc(
	ctx: ^ui.Context,
	content: ^ui.Rect,
	note: SoundBarNote,
) -> (
	answer: SoundNoteAnswer,
) {
	if len(note.text) == 0 {
		return .None
	}
	padding, gap := ui.dp(ctx, PANEL_PADDING), ui.dp(ctx, 4)
	height := ui.wrappedTextHeight(ctx, note.text, content.w)
	ui.wrappedLabel(ctx, ui.cutTop(content, height), note.text, ctx.theme.fg)
	_ = ui.cutTop(content, padding)
	if !note.asks && !note.offers {
		return .None
	}
	row := ui.cutTop(content, ui.dp(ctx, ROW_HEIGHT))
	_ = ui.cutTop(content, padding)
	plain := ui.ButtonOptions {
		align      = .Center,
		background = ctx.theme.hover,
	}
	half := (row.w - gap) / 2
	if note.offers {
		// It appears by itself.
		ui.beginGuard(ctx, ui.idOf("voice-sound-note"))
		defer ui.endGuard(ctx)
		if ui.button(ctx, ui.idOf("voice-sound-off"), ui.cutLeft(&row, half), "Turn off", plain) {
			return .TurnOff
		}
		return .None
	}
	share := ui.ButtonOptions {
		align      = .Center,
		color      = ctx.theme.onPrimary,
		background = ctx.theme.primary,
	}
	shareRect := ui.cutLeft(&row, half)
	_ = ui.cutLeft(&row, gap)
	if ui.button(ctx, ui.idOf("voice-sound-share"), shareRect, SOUND_SHARE_LABEL, share) {
		answer = .Share
	}
	if ui.button(ctx, ui.idOf("voice-sound-cancel"), row, "Cancel", plain) {
		answer = .Cancel
	}
	return answer
}

// ── Settings → Voice ──────────────────────────────────────────────

@(private = "file")
voiceSettingsLabel :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string, value := "") {
	row := ui.cutTop(column, ui.lineHeight(ctx))
	if len(value) > 0 {
		ui.label(ctx, row, value, ctx.theme.fg, align = .Right)
	}
	ui.label(ctx, row, text, ctx.theme.fgMuted, .Bold)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

@(private = "file")
voiceSettingsWrapped :: proc(ctx: ^ui.Context, column: ^ui.Rect, text: string, color: ui.Color) {
	if len(text) == 0 {
		return
	}
	height := ui.wrappedTextHeight(ctx, text, column.w)
	ui.wrappedLabel(ctx, ui.cutTop(column, height), text, color)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_LABEL_GAP))
}

// A list of devices as selectable rows. Returns the index clicked, or -1.
@(private = "file")
voiceSettingsDeviceList :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	idName: string,
	options: []VoiceDeviceOption,
) -> int {
	clicked := -1
	for option, index in options {
		row := ui.cutTop(column, ui.dp(ctx, ROW_HEIGHT))
		buttonOptions := ui.ButtonOptions {
			selected = option.selected,
			color    = option.selected ? ctx.theme.fg : ctx.theme.fgMuted,
		}
		if ui.button(ctx, ui.idOf(idName, index), row, option.label, buttonOptions) {
			clicked = index
		}
		_ = ui.cutTop(column, ui.dp(ctx, ROW_SPACING))
	}
	return clicked
}

// A labelled slider. Returns its result; the caller applies the value.
@(private = "file")
voiceSettingsSlider :: proc(
	ctx: ^ui.Context,
	column: ^ui.Rect,
	id: ui.ID,
	label, valueText: string,
	value, low, high, step: f32,
) -> ui.SliderResult {
	voiceSettingsLabel(ctx, column, label, valueText)
	track := ui.cutTop(column, ui.dp(ctx, VOICE_SLIDER_HEIGHT))
	result := ui.slider(ctx, id, track, value, low, high, step)
	_ = ui.cutTop(column, ui.dp(ctx, SETTINGS_SECTION_GAP) * 0.75)
	return result
}

// The Voice section of the settings screen, in column. It scrolls, because the device lists
// can be long.
viewVoiceSettings :: proc(state: ^State, ctx: ^ui.Context, area: ui.Rect) {
	panel := &state.voicePanel
	// A captured key arrives as an ordinary key press, before anything is drawn.
	if panel.capturingKey {
		for event in ctx.input.events {
			if press, isKey := event.(ui.KeyPress); isKey && !press.repeat {
				State_captureVoicePushToTalkKey(state, press.key)
				break
			}
		}
	}
	view := buildVoiceSettingsView(state)
	settings := view.settings
	sectionGap := ui.dp(ctx, SETTINGS_SECTION_GAP)
	gap := ui.dp(ctx, PANEL_PADDING)

	scrollID := ui.idOf("settings-voice")
	offset := ui.scrollBegin(ctx, scrollID, area, panel.contentH)
	column := ui.Rect{area.x, area.y - offset, area.w - ui.dp(ctx, 12), max(f32(1e6), area.h)}
	top := column.y

	if view.echoNotice != "" {
		voiceSettingsWrapped(ctx, &column, view.echoNotice, ctx.theme.fgMuted)
		_ = ui.cutTop(&column, sectionGap)
	}

	voiceSettingsLabel(ctx, &column, "Input device")
	voiceSettingsWrapped(ctx, &column, view.devicesNote, ctx.theme.warning)
	voiceSettingsWrapped(ctx, &column, view.microphoneNote, ctx.theme.warning)
	inputClicked := voiceSettingsDeviceList(ctx, &column, "voice-input-device", view.inputOptions)
	_ = ui.cutTop(&column, sectionGap)
	voiceSettingsLabel(ctx, &column, "Output device")
	outputClicked := voiceSettingsDeviceList(
		ctx,
		&column,
		"voice-output-device",
		view.outputOptions,
	)
	_ = ui.cutTop(&column, sectionGap)

	// #170: RNNoise on the microphone, offered only when the library loads.
	voiceSettingsLabel(ctx, &column, "Noise suppression")
	noiseRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT))
	noiseOn := view.noiseAvailable && settings.noiseSuppression
	noiseOptions := ui.ButtonOptions {
		selected = noiseOn,
		color    = noiseOn ? ctx.theme.fg : ctx.theme.fgMuted,
	}
	noiseClicked := ui.button(
		ctx,
		ui.idOf("voice-noise-suppression"),
		noiseRow,
		view.noiseText,
		noiseOptions,
	)
	noiseClicked &&= view.noiseAvailable
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	noiseNoteColor := view.noiseAvailable ? ctx.theme.fgMuted : ctx.theme.warning
	voiceSettingsWrapped(ctx, &column, view.noiseNote, noiseNoteColor)
	_ = ui.cutTop(&column, sectionGap)

	// #171: AEC3, offered only when WebRTC audio processing loads.
	voiceSettingsLabel(ctx, &column, "Echo cancellation")
	echoRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT))
	echoOn := view.echoAvailable && settings.echoCancellation
	echoOptions := ui.ButtonOptions {
		selected = echoOn,
		color    = echoOn ? ctx.theme.fg : ctx.theme.fgMuted,
	}
	echoClicked := ui.button(
		ctx,
		ui.idOf("voice-echo-cancellation"),
		echoRow,
		view.echoText,
		echoOptions,
	)
	echoClicked &&= view.echoAvailable
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	echoNoteColor := view.echoAvailable ? ctx.theme.fgMuted : ctx.theme.warning
	voiceSettingsWrapped(ctx, &column, view.echoNote, echoNoteColor)
	_ = ui.cutTop(&column, sectionGap)

	voiceSettingsLabel(ctx, &column, "Mode")
	modeRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT))
	modeW := (modeRow.w - gap) / 2
	vadOptions := ui.ButtonOptions {
		align    = .Center,
		selected = settings.mode == .VoiceActivity,
		color    = settings.mode == .VoiceActivity ? ctx.theme.fg : ctx.theme.fgMuted,
	}
	vadClicked := ui.button(
		ctx,
		ui.idOf("voice-mode-vad"),
		ui.cutLeft(&modeRow, modeW),
		"Voice activity",
		vadOptions,
	)
	_ = ui.cutLeft(&modeRow, gap)
	pttOptions := vadOptions
	pttOptions.selected = settings.mode == .PushToTalk
	pttOptions.color = settings.mode == .PushToTalk ? ctx.theme.fg : ctx.theme.fgMuted
	pttClicked := ui.button(ctx, ui.idOf("voice-mode-ptt"), modeRow, "Push-to-talk", pttOptions)
	_ = ui.cutTop(&column, sectionGap)

	keyClicked, globalClicked, shortcutClicked := false, false, false
	if settings.mode == .PushToTalk {
		voiceSettingsLabel(ctx, &column, "Push-to-talk key")
		keyRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT))
		keyOptions := ui.ButtonOptions {
			selected   = view.capturingKey,
			background = ctx.theme.hover,
			font       = .Bold,
		}
		keyText := view.pttKeyLabel
		if !view.capturingKey {
			keyText = fmt.tprintf("%s  (change)", common.nameInText(view.pttKeyLabel))
		}
		keyClicked = ui.button(ctx, ui.idOf("voice-ptt-key"), keyRow, keyText, keyOptions)
		if view.pttGlobalOffered {
			_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
			globalRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT))
			globalOptions := ui.ButtonOptions {
				selected = settings.pttGlobal,
				color    = settings.pttGlobal ? ctx.theme.fg : ctx.theme.fgMuted,
			}
			if view.pttCanConfigure {
				shortcutW := min(globalRow.w / 3, ui.dp(ctx, 180))
				shortcutRow := ui.cutRight(&globalRow, shortcutW)
				_ = ui.cutRight(&globalRow, gap)
				shortcutClicked = ui.button(
					ctx,
					ui.idOf("voice-ptt-shortcut"),
					shortcutRow,
					"Change shortcut",
					{align = .Center},
				)
			}
			globalText := "In other windows too: off"
			if settings.pttGlobal {
				globalText = "In other windows too: on"
			}
			globalClicked = ui.button(
				ctx,
				ui.idOf("voice-ptt-global"),
				globalRow,
				globalText,
				globalOptions,
			)
		}
		_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
		voiceSettingsWrapped(ctx, &column, view.pttNotice, ctx.theme.fgMuted)
		_ = ui.cutTop(&column, sectionGap)
	}

	// The live input level, with the gate threshold marked on it in voice activity mode.
	voiceSettingsLabel(ctx, &column, "Input level")
	meter := ui.cutTop(&column, ui.dp(ctx, VOICE_SETTINGS_METER_HEIGHT))
	marker: Maybe(f32)
	if settings.mode == .VoiceActivity {
		marker = ui.rangeFraction(
			settings.vadThresholdDB,
			VOICE_METER_FLOOR_DB,
			VOICE_METER_CEILING_DB,
		)
	}
	meterColor := view.transmitting ? ctx.theme.success : ctx.theme.fgMuted
	ui.levelMeter(
		ctx,
		meter,
		ui.rangeFraction(view.levelDB, VOICE_METER_FLOOR_DB, VOICE_METER_CEILING_DB),
		{color = meterColor, markerFraction = marker},
	)
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	voiceSettingsWrapped(ctx, &column, view.meterNote, ctx.theme.fgMuted)
	testRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT))
	testOptions := ui.ButtonOptions {
		align      = .Center,
		font       = .Bold,
		color      = view.testEnabled ? ctx.theme.onPrimary : ctx.theme.fgMuted,
		background = view.testEnabled ? ctx.theme.primary : ctx.theme.hover,
	}
	testClicked := ui.button(
		ctx,
		ui.idOf("voice-test"),
		ui.cutLeft(&testRow, ui.dp(ctx, 160)),
		view.testButtonText,
		testOptions,
	)
	testClicked &&= view.testEnabled
	_ = ui.cutTop(&column, ui.dp(ctx, SETTINGS_LABEL_GAP))
	voiceSettingsWrapped(ctx, &column, view.testError, ctx.theme.danger)
	_ = ui.cutTop(&column, sectionGap)

	threshold := voiceSettingsSlider(
		ctx,
		&column,
		ui.idOf("voice-threshold"),
		"Voice activity threshold",
		view.thresholdText,
		settings.vadThresholdDB,
		VOICE_VAD_THRESHOLD_MIN_DB,
		VOICE_VAD_THRESHOLD_MAX_DB,
		1,
	)
	gain := voiceSettingsSlider(
		ctx,
		&column,
		ui.idOf("voice-input-gain"),
		"Input gain",
		view.inputGainText,
		settings.inputGain,
		0,
		VOICE_INPUT_GAIN_MAX,
		0.05,
	)
	volume := voiceSettingsSlider(
		ctx,
		&column,
		ui.idOf("voice-output-volume"),
		"Output volume",
		view.outputVolumeText,
		settings.outputVolume,
		0,
		VOICE_OUTPUT_VOLUME_MAX,
		0.05,
	)
	bitrate := voiceSettingsSlider(
		ctx,
		&column,
		ui.idOf("voice-bitrate"),
		"Bitrate",
		view.bitrateText,
		f32(settings.bitrate),
		VOICE_BITRATE_MIN,
		VOICE_BITRATE_MAX,
		1000,
	)

	doneOptions := ui.ButtonOptions {
		align      = .Center,
		background = ctx.theme.hover,
	}
	doneRow := ui.cutTop(&column, ui.dp(ctx, ROW_HEIGHT + 4))
	doneClicked := ui.button(
		ctx,
		ui.idOf("settings-voice-done"),
		ui.cutLeft(&doneRow, ui.dp(ctx, 120)),
		"Done",
		doneOptions,
	)
	contentH := column.y + sectionGap - top
	ui.scrollEnd(ctx, scrollID, area)
	if contentH != panel.contentH {
		panel.contentH = contentH
		ui.requestFrame(ctx)
	}

	// Actions last: they replace the config strings and device lists drawn above.
	next := settings
	changed, persist := false, true
	switch {
	case inputClicked >= 0:
		next.inputDevice = view.inputOptions[inputClicked].name
		next.listenOnly = view.inputOptions[inputClicked].listenOnly
		changed = true
	case outputClicked >= 0:
		next.outputDevice = view.outputOptions[outputClicked].name
		changed = true
	case vadClicked:
		next.mode = .VoiceActivity
		changed = next.mode != settings.mode
	case pttClicked:
		next.mode = .PushToTalk
		changed = next.mode != settings.mode
	case globalClicked:
		next.pttGlobal = !settings.pttGlobal
		changed = true
	case noiseClicked:
		next.noiseSuppression = !settings.noiseSuppression
		changed = true
	case echoClicked:
		next.echoCancellation = !settings.echoCancellation
		changed = true
	}
	for result, index in ([4]ui.SliderResult{threshold, gain, volume, bitrate}) {
		if !result.changed && !result.released {
			continue
		}
		switch index {
		case 0:
			next.vadThresholdDB = result.value
		case 1:
			next.inputGain = result.value
		case 2:
			next.outputVolume = result.value
		case 3:
			next.bitrate = int(result.value + 0.5)
		}
		changed = true
		// Saved once, when the slider is let go, not on every frame of a drag.
		persist = result.released
	}
	if changed {
		State_applyVoiceSettings(state, next, persist)
	}
	switch {
	case keyClicked:
		State_setVoiceKeyCapture(state, !panel.capturingKey)
	case shortcutClicked:
		State_configureGlobalPushToTalk(state)
	case testClicked:
		if panel.testEngine != nil {
			State_stopVoiceTest(state)
		} else {
			State_startVoiceTest(state)
		}
	case doneClicked:
		State_closeSettings(state)
	}
}
