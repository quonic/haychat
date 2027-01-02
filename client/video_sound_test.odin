package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// The sound of a shared screen (protocol 61, #226) in a client that does not play it: a listed
// stream of sound changes nothing that the user sees and nothing that the server hears.

// The client reads a list with sound in it, and refuses one where kind and codec do not fit.
@(test)
testVideoSoundInAStreamList :: proc(t: ^testing.T) {
	transport := testAdminTransport(431)
	defer common.TransportState_deinit(&transport.transport)
	defer delete(transport.lastError)
	kindOf :: proc(
		transport: ^ClientServerTransport,
		stream: common.VideoStreamInfo,
	) -> ClientTransportRuntimeEventKind {
		payload := common.ServerVideoStreamsPayload {
			roomId = 2,
		}
		payload.streams = make([dynamic]common.VideoStreamInfo, context.temp_allocator)
		append(&payload.streams, stream)
		event := testAdminTranslate(transport, .ServerVideoStreams, payload)
		defer ClientTransportRuntimeEvent_deinit(&event)
		return event.kind
	}
	sound := common.VideoStreamInfo {
		userId         = 7,
		kind           = .ScreenSound,
		codec          = .Opus,
		temporalLayers = 1,
	}
	testing.expect_value(
		t,
		kindOf(&transport, sound),
		ClientTransportRuntimeEventKind.VideoStreamsReceived,
	)
	sound.codec = .VP9
	testing.expect_value(
		t,
		kindOf(&transport, sound),
		ClientTransportRuntimeEventKind.ProtocolError,
	)
	sound.kind, sound.codec = .Screen, .Opus
	testing.expect_value(
		t,
		kindOf(&transport, sound),
		ClientTransportRuntimeEventKind.ProtocolError,
	)
	free_all(context.temp_allocator)
}

// What the user sees of the room's video, and what the server was asked for.
@(private = "file")
videoSoundTestView :: proc(state: ^State) -> string {
	_ = State_videoUpdateWanted(state, 10_000)
	state.video.nowOverrideMS += VIDEO_WANTED_DEBOUNCE_MS
	State_videoTick(state)
	view := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&view, "call area %v", videoCallAreaVisible(state, 432, 2))
	for tile in buildVideoTiles(state, 432, 2) {
		fmt.sbprintfln(&view, "tile %v", tile)
	}
	fmt.sbprintfln(&view, "voice bar %v", buildVoiceBarView(state))
	fmt.sbprintfln(&view, "pip %v", State_videoPipUpdate(state, 10_000))
	fmt.sbprintfln(&view, "subscriptions %v", state.video.subscriptions[:])
	for kind in common.VideoStreamKind {
		State_openContextMenu(state, VideoTileMenuTarget{432, 2, 7, kind}, {})
		menu := buildContextMenu(state, {})
		for entry in menu.entries {
			fmt.sbprintfln(&view, "menu %v: %s %v", kind, entry.label, entry.enabled)
		}
		State_closeContextMenu(state)
	}
	return strings.to_string(view)
}

// A viewer whose client plays no shared sound (State_soundSetPlayed) sees the same with and without
// the sound beside a screen: no tile, no button, no line, no subscription. That holds for the sound
// alone, too.
@(test)
testVideoSoundIsNotShown :: proc(t: ^testing.T) {
	testHoldLock(t, &videoControlSendBridgeTestMutex, testVideoUIRestore)
	camera := common.VideoStreamInfo{userId = 7, kind = .Camera, codec = .VP9, fps = 30}
	screen := common.VideoStreamInfo{userId = 7, kind = .Screen, codec = .VP9, fps = 15}
	sound := common.VideoStreamInfo {
		userId          = 7,
		kind            = .ScreenSound,
		codec           = .Opus,
		streamSessionId = {0 = 9},
		temporalLayers  = 1,
	}
	own := sound
	own.userId = TEST_VIDEO_UI_SELF_USER_ID
	Case :: struct {
		without, with: []common.VideoStreamInfo,
	}
	cases := [?]Case {
		{{camera, screen}, {camera, screen, sound}},
		{{camera, screen}, {camera, sound, screen, own}},
		{{}, {sound}},
		{{}, {own}},
	}
	for testCase, index in cases {
		views: [2]string
		for streams, side in ([2][]common.VideoStreamInfo{testCase.without, testCase.with}) {
			testVideoUIUseStub()
			state := testVideoUIState(432, 2)
			State_soundSetPlayed(&state, false)
			state.video.nowOverrideMS = 1000
			testVideoUIStreams(&state, 432, 2, ..streams)
			views[side] = videoSoundTestView(&state)
			for userID in ([2]int{7, TEST_VIDEO_UI_SELF_USER_ID}) {
				asked := testVideoUISubscribes(userID, .ScreenSound)
				testing.expectf(t, len(asked) == 0, "case %d: asked for sound: %v", index, asked)
			}
			// The sender is told about its sound; a client that shares none says nothing of it.
			over := [2]ClientTransportRuntimeEventKind{.VideoStreamEnded, .VideoStartRejected}
			for kind in over {
				event := ClientTransportRuntimeEvent {
					kind      = kind,
					serverID  = 432,
					roomID    = 2,
					videoKind = .ScreenSound,
					message   = strings.clone("sound"),
				}
				State_applyRuntimeEvent(&state, &event)
				ClientTransportRuntimeEvent_deinit(&event)
			}
			testing.expect_value(t, state.video.lastError, "")
			testVideoUIStateEnd(&state)
		}
		testing.expectf(
			t,
			len(views[0]) > 0 && views[0] == views[1],
			"case %d: without the sound\n%s\nwith it\n%s",
			index,
			views[0],
			views[1],
		)
	}
	free_all(context.temp_allocator)
}

// Sound has no button while there is no shared screen, and does not start without one: a slip in a
// caller must not open a camera for it.
@(test)
testVideoSoundHasNoButton :: proc(t: ^testing.T) {
	state := testVideoUIState(433, 2)
	defer testVideoUIStateEnd(&state)
	buttons := buildVoiceBarVideoButtons(&state)
	testing.expect_value(t, buttons[.ScreenSound], VoiceBarVideoButton{})
	testing.expect(t, buttons[.Camera].label != "" && buttons[.Screen].label != "", "pictures")
	testing.expect(t, !State_videoStartStream(&state, .ScreenSound), "expected no start")
	testing.expect_value(t, state.video.local[.ScreenSound].status, VideoLocalStatus.Off)
	quality, change := videoWantedQuality(.ScreenSound, true, true, 640, 0)
	testing.expect(t, quality == .Off && !change, "expected a drawn size to ask for no sound")
}

// Admin → Video has both settings, and the harness's words change them.
@(test)
testVideoSoundSettings :: proc(t: ^testing.T) {
	form: VideoAdminForm
	defer VideoAdminForm_deinit(&form)
	VideoAdminForm_load(&form, 1, common.VIDEO_SETTINGS_DEFAULT)
	testing.expect_value(t, string(form.fields[.SoundKbps][:]), "128")
	form.screenSoundEnabled = false
	clear(&form.fields[.SoundKbps])
	append(&form.fields[.SoundKbps], "96")
	settings, errorText := videoAdminParse(&form)
	expected := common.VIDEO_SETTINGS_DEFAULT
	expected.screenSoundEnabled = false
	expected.screenSoundMaxKbps = 96
	testing.expect_value(t, errorText, "")
	testing.expect_value(t, settings, expected)

	fromWords := common.VIDEO_SETTINGS_DEFAULT
	for word in ([]string{"sound=off", "sound-kbps=96"}) {
		testing.expect(t, headlessApplyVideoSetting(&fromWords, word), word)
	}
	testing.expect_value(t, fromWords, expected)
	testing.expect(t, !headlessApplyVideoSetting(&fromWords, "sound=loud"), "on or off")
	body := headlessVideoSettingsBody(expected)
	testing.expect(t, !body.screenSoundEnabled && body.screenSoundMaxKbps == 96, "in the JSON")
}
