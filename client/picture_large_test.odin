package client

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "flash"
import "picturehost"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// The larger view of a picture (#142): what it asks of the decoder and keeps (picture_large.odin),
// and what it draws and which keys and clicks it takes (view_picture_large.odin). The decoder, the
// surfaces and the GIFs are those of picture_show_test.odin and picture_play_test.odin.

@(private = "file")
SERVER_ID :: 1420 // as in pictures_test.odin
@(private = "file")
SENDER :: 60
@(private = "file")
SCREEN :: PictureBox{1920, 1080}

@(private = "file")
largeTestOpen :: proc(test: ^ShowTest, messageID: int, loc := #caller_location) {
	opened := State_openLargePicture(&test.state, picturesTestRef(messageID))
	assert(opened, fmt.tprintf("expected picture %d opened", messageID), loc)
	test.state.pictures.large.screen = SCREEN
}

// Which picture the view shows, as message * 10 + index, or 0.
@(private = "file")
largeTestShown :: proc(state: ^State) -> int {
	large := state.pictures.large
	return large.open ? large.ref.messageID * 10 + large.ref.index : 0
}

// The view shows what the chat shows, decoded once more for the whole screen. Its surface is the
// only one more, and goes when the view closes.
@(test)
testTheLargerViewDecodesForTheScreen :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	large := &state.pictures.large
	showTestMessage(&test, 1, 4000, 3000)
	ref := picturesTestRef(1)
	testing.expect(t, !State_openLargePicture(state, ref), "expected nothing without its file")
	showTestLoad(&test, {1})
	testing.expect(t, !State_openLargePicture(state, ref), "expected nothing before the chat's")
	showTestShow(&test, {1})
	testing.expect(t, State_openLargePicture(state, ref))
	small := State_picture(state, ref).surface

	// Nothing is asked for until the view knows the screen. Until its own is there, the chat's
	// shows.
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 0)
	large.screen = SCREEN
	picturesTestPoll(state)
	picturesTestPoll(state)
	assert(len(test.jobs) == 1, "expected one job")
	job := test.jobs[0].job
	testing.expect_value(t, PictureBox{job.boxWidth, job.boxHeight}, SCREEN)
	testing.expect_value(t, job.priority, PICTURE_LARGE_PRIORITY)
	testing.expect(t, job.mode == .Show)
	testing.expect(t, raw_data(job.file) == raw_data(State_picture(state, ref).data))
	view, ok := buildLargePictureView(state)
	testing.expect(t, ok && view.surface == small && !view.failed)
	showTestAnswer(&test)
	picturesTestPoll(state)
	view, ok = buildLargePictureView(state)
	testing.expect(t, ok && view.surface.width == 1440 && view.surface.height == 1080)
	testing.expect_value(t, view.surface.realWidth, 4000)
	testing.expect_value(t, len(test.surfaces), 2)
	testing.expect(t, State_picture(state, ref).surface == small, "expected the chat's as it was")
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 0)

	// Another screen: at most 3840 x 2160, or that upright, and what is there stays until then.
	for item in ([]struct {
			screen, box: PictureBox,
		} {
			{{7680, 4320}, {3840, 2160}},
			{{1080, 1920}, {1080, 1920}},
			{{4320, 7680}, {2160, 3840}},
		}) {
		before := large.surface
		large.screen = item.screen
		picturesTestPoll(state)
		assert(len(test.jobs) == 1, "expected it decoded for the other screen")
		job = test.jobs[0].job
		testing.expect_value(t, PictureBox{job.boxWidth, job.boxHeight}, item.box)
		testing.expect(t, large.surface == before && before.handle in test.surfaces)
		showTestAnswer(&test)
		picturesTestPoll(state)
		testing.expect(t, large.surface != before && len(test.surfaces) == 2)
	}

	// The device was lost, and both are made again.
	State_pictureSurfacesLost(state)
	testing.expect_value(t, len(test.surfaces), 0)
	testing.expect_value(t, largeTestShown(state), 10)
	for _ in 0 ..< 2 {
		picturesTestPoll(state)
		testing.expect_value(t, len(test.jobs), 1)
		showTestAnswer(&test)
	}
	picturesTestPoll(state)
	testing.expect(t, len(test.surfaces) == 2 && large.surface.handle != nil)

	State_closeLargePicture(state)
	testing.expect_value(t, len(test.surfaces), 1)
	testing.expect(t, large^ == {screen = large.screen}, "expected nothing left of it")
	_, ok = buildLargePictureView(state)
	testing.expect(t, !ok)
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 0)

	// What is open when the client ends goes with the rest (ShowTest_destroy).
	largeTestOpen(&test, 1)
	picturesTestPoll(state)
	showTestAnswer(&test)
	picturesTestPoll(state)
	testing.expect_value(t, len(test.surfaces), 2)
}

// The host reads a file until it has answered, so there is one job for a picture at a time.
@(test)
testTheLargerViewIsClosedWhileItIsDecoded :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	showTestMessage(&test, 1)
	showTestShow(&test, {1})
	largeTestOpen(&test, 1)
	picturesTestPoll(state)
	first := test.jobs[0].id
	State_closeLargePicture(state)
	testing.expect(t, slice.equal(test.cancelled[:], []picturehost.JobID{first}))
	largeTestOpen(&test, 1)
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 1)
	showTestAnswer(&test, .Cancelled)
	picturesTestPoll(state)
	testing.expect(t, len(test.jobs) == 1 && test.jobs[0].id != first)
	testing.expect(t, !state.pictures.large.failed)

	// The chat's own picture for another display scale waits as well, and comes.
	state.pictures.scale = 2
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 1)
	showTestAnswer(&test)
	picturesTestPoll(state)
	testing.expect(t, state.pictures.large.surface.handle != nil)
	testing.expect_value(t, len(test.jobs), 1)
	testing.expect(t, test.jobs[0].job.priority != PICTURE_LARGE_PRIORITY)

	// The answer comes after all: it is for nobody, and nothing of it stays.
	State_closeLargePicture(state)
	showTestAnswer(&test)
	picturesTestPoll(state)
	largeTestOpen(&test, 1)
	picturesTestPoll(state)
	State_closeLargePicture(state)
	showTestAnswer(&test)
	picturesTestPoll(state)
	testing.expect_value(t, len(test.surfaces), 1)

	// Nor is it for the picture that the view shows by then, which gets its own.
	showTestMessage(&test, 2, 3000, 4000)
	showTestShow(&test, {2, 1})
	largeTestOpen(&test, 1)
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 1)
	largeTestOpen(&test, 2)
	showTestAnswer(&test)
	picturesTestPoll(state)
	testing.expect(t, state.pictures.large.surface == {} && !state.pictures.large.failed)
	testing.expect_value(t, len(test.surfaces), 2)
	testing.expect(t, len(test.jobs) == 1 && test.jobs[0].job.priority == PICTURE_LARGE_PRIORITY)
	showTestAnswer(&test, real = {3000, 4000})
	picturesTestPoll(state)
	testing.expect_value(t, state.pictures.large.surface.realHeight, 4000)
	State_closeLargePicture(state)
	testing.expect_value(t, len(test.surfaces), 2)

	// The message is deleted: the view closes in the same poll, and the file is wiped once the
	// host has let go of it.
	largeTestOpen(&test, 1)
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 1)
	picturesTestEntry(state, 1).security.protection = .Hidden
	picturesTestPoll(state)
	testing.expect_value(t, largeTestShown(state), 0)
	testing.expect_value(t, len(test.surfaces), 1)
	testing.expect(t, len(state.pictures.jobs) == 1 && len(state.pictures.jobs[0].file) > 0)
	showTestAnswer(&test)
	picturesTestPoll(state)
	testing.expect_value(t, len(state.pictures.jobs), 0)
	testing.expect_value(t, len(test.surfaces), 1)
}

// The chat's picture stays where there is nothing better: when it has every pixel already, and when
// the larger one cannot be decoded, which is not tried over and over. A crash counts against its
// sender.
@(test)
testTheLargerViewKeepsTheChatsPicture :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	large := &state.pictures.large
	showTestMessage(&test, 1, 200, 100)
	showTestLoad(&test, {1})
	picturesTestPoll(state)
	showTestAnswer(&test, real = {200, 100})
	picturesTestPoll(state)
	largeTestOpen(&test, 1)
	picturesTestPoll(state)
	testing.expect_value(t, len(test.jobs), 0)

	showTestMessage(&test, 2)
	showTestShow(&test, {2})
	small := State_picture(state, picturesTestRef(2)).surface
	strikes := 0
	for outcome in picturehost.Outcome {
		if outcome == .Shown || outcome == .Cancelled || outcome == .Unavailable {
			continue
		}
		State_closeLargePicture(state)
		largeTestOpen(&test, 2)
		picturesTestPoll(state)
		assert(len(test.jobs) == 1, "expected another try once it is opened again")
		showTestAnswer(&test, outcome)
		picturesTestPoll(state)
		view, ok := buildLargePictureView(state)
		testing.expectf(t, ok && view.failed && view.surface == small, "%v: %v", outcome, view)
		picturesTestPoll(state)
		testing.expectf(t, len(test.jobs) == 0, "%v: expected no second try", outcome)
		strikes = max(strikes, int(outcome == .Crashed || outcome == .TimedOut))
		testing.expect_value(t, len(state.pictures.strikes), strikes)
	}
	testing.expect_value(t, strikes, 1) // one file, however often

	// An answer that is not what was asked for, and a graphics driver without room.
	for wrong in 0 ..< 4 {
		State_closeLargePicture(state)
		largeTestOpen(&test, 2)
		picturesTestPoll(state)
		showTestAnswer(&test)
		result := &test.results[len(test.results) - 1]
		switch wrong {
		case 0:
			result.width = SCREEN.width + 1
		case 1:
			result.height = 0
		case 2:
			result.width -= 1
		case 3:
			test.refuses = true
		}
		picturesTestPoll(state)
		testing.expectf(t, large.failed && large.surface.handle == nil, "wrong %d", wrong)
		testing.expect_value(t, len(test.surfaces), 2)
	}
	// The surfaces of another device may have room.
	test.refuses = false
	surfaces := state.pictures.surfaces
	State_usePictureSurfaces(state, surfaces)
	testing.expect(t, !large.failed)
}

// Left and Right follow the chat: message by message, and file by file within one. What the chat
// does not show is left out.
@(test)
testTheLargerViewGoesToTheOthers :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	for messageID in ([]int{1, 2, 4, 5}) {
		showTestMessage(&test, messageID)
	}
	picturesTestMessage(state, 7, {100, 100, 100})
	picturesTestEntry(state, 7).senderId = SENDER
	showTestShow(&test, {5, 1, 4, 2})
	refs: [3]AttachmentFileRef
	for &ref, index in refs {
		ref = picturesTestRef(7, 2 - index)
	}
	State_setPicturesInView(state, refs[:], time.tick_now())
	for _ in refs {
		picturesTestPoll(state)
		for index in 0 ..< 3 {
			if picturesTestStatus(state, 7, index) == "Loading" {
				picturesTestAnswer(state, 7, index = index)
			}
		}
	}
	for _ in refs {
		picturesTestPoll(state)
		for len(test.jobs) > 0 {
			showTestAnswer(&test)
		}
	}
	picturesTestPoll(state)
	// In memory, but the chat has not shown it: its surface went for others.
	hidden := State_picture(state, picturesTestRef(2))
	picturesForgetSurface(&state.pictures, hidden)
	// The same message and file elsewhere is another picture.
	elsewhere := picturesTestRef(6)
	elsewhere.conversationID += 1
	State_picture(state, picturesTestRef(4)).ref = elsewhere

	walk :: proc(state: ^State, older: bool) -> string {
		shown := make([dynamic]string, context.temp_allocator)
		for step in 0 ..< 10 {
			append(&shown, fmt.tprint(largeTestShown(state)))
			ref, found := State_largePictureBeside(state, older)
			if !found {
				break
			}
			assert(step < 9 && State_openLargePicture(state, ref), "expected it opened")
		}
		return strings.join(shown[:], " ", context.temp_allocator)
	}
	testing.expect(t, State_openLargePicture(state, picturesTestRef(7, 1)))
	testing.expect_value(t, walk(state, true), "71 70 50 10")
	testing.expect_value(t, walk(state, false), "10 50 70 71 72")
	view, ok := buildLargePictureView(state)
	testing.expect(t, ok && view.hasOlder && !view.hasNewer)

	State_picture(state, elsewhere).ref = picturesTestRef(4)

	// Going on frees what was decoded for the one before.
	state.pictures.large.screen = SCREEN
	picturesTestPoll(state)
	showTestAnswer(&test)
	picturesTestPoll(state)
	testing.expect(t, state.pictures.large.surface.handle != nil)
	surfaces := len(test.surfaces)
	testing.expect(t, State_openLargePicture(state, picturesTestRef(5)))
	testing.expect_value(t, len(test.surfaces), surfaces - 1)
	testing.expect(t, state.pictures.large.screen == SCREEN && state.pictures.large.surface == {})
	_, found := State_largePictureBeside(&State{}, true)
	testing.expect(t, !found, "expected nothing while it is closed")
}

// It shows the chat's picture only as long as the chat would.
@(test)
testTheLargerViewClosesWithItsConversation :: proc(t: ^testing.T) {
	for ending in 0 ..< 8 {
		test: ShowTest
		ShowTest_init(&test)
		defer ShowTest_destroy(&test)
		state := &test.state
		showTestMessage(&test, 1)
		showTestShow(&test, {1})
		largeTestOpen(&test, 1)
		picturesTestPoll(state)
		showTestAnswer(&test)
		picturesTestPoll(state)
		testing.expect_value(t, largeTestShown(state), 10)
		switch ending {
		case 0:
			picturesTestEntry(state, 1).files[0].removed = true
		case 1:
			State_roomDeleted(state, SERVER_ID, picturesTestRef(1).conversationID)
		case 2:
			state.selected_channel_id += 1
		case 3:
			state.selected_dm_peer_id = picturesTestRef(1).conversationID
		case 4:
			state.settingsOpen = true
		case 5:
			state.selected_server_id += 1
		case 6:
			// A message under it that was edited or came in changes nothing.
			showTestMessage(&test, 2)
		case 7:
			// Nor does leaving the view.
			State_setPicturesInView(state, nil, time.tick_now())
		}
		picturesTestPoll(state)
		stays := ending >= 6
		testing.expectf(t, largeTestShown(state) == (stays ? 10 : 0), "ending %d", ending)
		testing.expectf(t, stays || state.pictures.large.surface == {}, "ending %d", ending)
	}
}

// While it is open, only its GIF plays, from the beginning once it has its own surface. Until then
// it stands still, and that surface does not come within a second of the last picture. The others
// go on when it closes.
@(test)
testTheLargerViewPlaysItsGIF :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3}, 640, 480)
	defer ShowTest_destroy(&test.show)
	state := &test.state
	large := &state.pictures.large
	playTestView(&test, {3, 2})
	playTestExpectPlaying(&test, {2, 3})
	playTestSend(&test, 2)
	playTestSend(&test, 3)
	testing.expect(t, playTestDraw(&test) && playTestLevel(&test, 3) == 100)

	// As the UI loop does it (State_updatePicturesInView). The host says so about what was
	// cancelled before its first picture.
	update :: proc(test: ^PlayTest, half: []int) {
		state := &test.state
		clear(&state.pictures.drawn)
		clear(&state.pictures.halfInView)
		for messageID in half {
			append(&state.pictures.drawn, picturesTestRef(messageID))
			append(&state.pictures.halfInView, picturesTestRef(messageID))
		}
		for _ in 0 ..< 2 {
			_ = State_updatePicturesInView(state, true, test.active, test.now)
			playTestInViewForLong(test)
			State_updatePlayingPictures(state, test.active, test.now)
			State_pollPictures(state, test.now)
			#reverse for job in test.jobs {
				if slice.contains(test.cancelled[:], job.id) {
					_ = playTestAnswer(test, {id = job.id, outcome = .Cancelled})
				}
			}
		}
	}
	largeTestOpen(&test.show, 3)
	large.drawn = {640, 480}
	playTestSend(&test, 3, 110)
	for left in ([]time.Duration{time.Second, 1}) {
		update(&test, {3, 2})
		playTestExpectPlaying(&test, {})
		testing.expect(t, len(test.jobs) == 0 && !playTestLoad(&test, 3).player.large)
		testing.expect_value(t, State_picturesWait(state, test.now), left)
		test.now = time.tick_add(test.now, left == 1 ? 1 : left - 1)
		testing.expect(t, !playTestDraw(&test) && playTestLevel(&test, 3) == 100)
	}
	update(&test, {3, 2})
	playTestExpectPlaying(&test, {})
	assert(len(test.jobs) == 1, "expected it decoded for the screen")
	testing.expect_value(
		t,
		PictureBox{test.jobs[0].job.boxWidth, test.jobs[0].job.boxHeight},
		SCREEN,
	)
	chats := playTestLoad(&test, 3).surface

	// Its own is there: another player, for that size, from the first picture on.
	showTestAnswer(&test.show, real = {640, 480}, animated = true)
	State_pollPictures(state, test.now)
	testing.expect(t, large.surface.width == 640 && large.surface.height == 480)
	update(&test, {3, 2})
	playTestExpectPlaying(&test, {3})
	testing.expect(t, playTestLoad(&test, 3).player.large)
	assert(len(test.jobs) == 1, "expected one player")
	job := test.jobs[0].job
	testing.expect(t, job.mode == .Play)
	testing.expect_value(t, PictureBox{job.boxWidth, job.boxHeight}, SCREEN)
	playTestSend(&test, 3, 120)
	test.now = time.tick_add(test.now, time.Second)
	testing.expect(t, playTestDraw(&test) && playTestLevel(&test, 3) == 120)
	testing.expect_value(t, int(test.levels[chats.handle]), 100)
	// One of the chat's size is refused: it would be written past the surface's end or beside it.
	bad := State_picture(state, picturesTestRef(3)).player.id
	test.now = time.tick_add(test.now, time.Second)
	_ = playTestDraw(&test)
	playTestSend(&test, 3, 130, surface = chats)
	testing.expect(t, playTestLoad(&test, 3).player == nil, "expected its decoder ended")
	testing.expect(t, slice.contains(test.cancelled[:], bad))
	playTestExpectMotion(&test, 3, .None)
	playTestLoad(&test, 3).still = .None

	// The user stops it there, and the chat's stands still too.
	update(&test, {3, 2})
	playTestExpectPlaying(&test, {3})
	State_togglePicture(state, picturesTestRef(3))
	update(&test, {3, 2})
	playTestExpectPlaying(&test, {})
	State_togglePicture(state, picturesTestRef(3))
	update(&test, {3, 2})
	playTestExpectPlaying(&test, {3})

	// Closed: the player for the large surface goes with it, and the chat's play again.
	State_closeLargePicture(state)
	testing.expect(t, playTestLoad(&test, 3).player == nil)
	testing.expect_value(t, len(test.surfaces), 3)
	update(&test, {3, 2})
	playTestExpectPlaying(&test, {2, 3})
	testing.expect(t, !playTestLoad(&test, 3).player.large)

	// One that did not play before waits for the larger picture, so that nothing holds that up.
	largeTestOpen(&test.show, 1)
	_ = State_updatePicturesInView(state, true, test.active, test.now)
	testing.expect(t, playTestLoad(&test, 1).player == nil)
	update(&test, {3, 2})
	wanted := false
	for item in test.jobs {
		wanted ||= item.job.mode == .Show && item.job.boxWidth == SCREEN.width
	}
	testing.expect(t, wanted, "expected it decoded for the screen first")
}

// What flashes is as large as the view draws it: a picture that may flash in the chat may not over
// the whole window, and the user can let it.
@(test)
testAGIFThatFlashesInTheLargerView :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1}, 140, 140)
	defer ShowTest_destroy(&test.show)
	state := &test.state
	playTestView(&test, {1})
	_, plays := playTestFlash(&test, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
	testing.expect(t, plays, "expected a small one to play in the chat")
	largeTestOpen(&test.show, 1)
	for side in ([]f32{140, 150}) {
		state.pictures.large.drawn = side
		playTestView(&test, {1})
		_, plays = playTestFlash(&test, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
		testing.expectf(t, plays == (side < 150), "%v points: %v", side, plays)
	}
	view, ok := buildLargePictureView(state)
	testing.expect(t, ok && view.motion == .Flashes)
}

// The flashes are counted from the beginning at another size on screen, and for another player. The
// change to the first picture of a count is in no count. So that one comes when the last one is a
// second old, and the next one a second later.
@(test)
testAGIFRestsWhenItIsCountedAnew :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1}, 640, 480)
	defer ShowTest_destroy(&test.show)
	state := &test.state
	large := &state.pictures.large
	// The next picture, 100 ms after the last one.
	next :: proc(t: ^testing.T, test: ^PlayTest, rests := false, loc := #caller_location) {
		playTestSend(test, 1)
		test.now = time.tick_add(test.now, 100 * time.Millisecond)
		testing.expect(t, playTestDraw(test) != rests, loc = loc)
		if !rests {
			return
		}
		testing.expect_value(t, playTestWait(test), 900 * time.Millisecond, loc = loc)
		test.now = time.tick_add(test.now, 899 * time.Millisecond)
		testing.expect(t, !playTestDraw(test), "expected it to stand still", loc = loc)
		test.now = time.tick_add(test.now, time.Millisecond)
		testing.expect(t, playTestDraw(test), "expected it to go on", loc = loc)
	}
	anew :: proc(t: ^testing.T, test: ^PlayTest, loc := #caller_location) {
		next(t, test, true, loc)
		next(t, test, true, loc)
		next(t, test, false, loc)
		next(t, test, false, loc)
	}
	playTestView(&test, {1})
	next(t, &test)
	next(t, &test)

	// The larger view has not drawn it yet. There is nothing to count by, and no screen to decode
	// it for.
	testing.expect(t, State_openLargePicture(state, picturesTestRef(1)))
	playTestSend(&test, 1)
	test.now = time.tick_add(test.now, 2 * time.Second)
	testing.expect(t, !playTestDraw(&test))
	testing.expect_value(t, playTestWait(&test), PICTURE_PLAY_BEAT)
	test.now = time.tick_add(test.now, PICTURE_PLAY_BEAT)
	large.drawn = {640, 480}
	testing.expect(t, playTestDraw(&test), "expected no more than a second")
	next(t, &test, rests = true)
	next(t, &test)

	// Its own surface, and with it another player.
	large.screen = SCREEN
	playTestView(&test, {1})
	test.now = time.tick_add(test.now, time.Second)
	State_pollPictures(state, test.now)
	showTestAnswer(&test.show, real = {640, 480}, animated = true)
	State_pollPictures(state, test.now)
	playTestView(&test, {1})
	testing.expect(t, playTestLoad(&test, 1).player.large)
	next(t, &test)
	next(t, &test, rests = true)
	next(t, &test)
	large.drawn = {600, 450} // the window got smaller
	anew(t, &test)
	large.top = 20
	next(t, &test)

	State_closeLargePicture(state)
	playTestView(&test, {1})
	anew(t, &test)

	// The same size, but another player: the last one crashed after it had played well for long.
	test.now = time.tick_add(test.now, PICTURE_PLAYED_WELL)
	next(t, &test)
	_ = playTestAnswer(&test, {id = playTestLoad(&test, 1).player.id, outcome = .Crashed})
	playTestView(&test, {1})
	anew(t, &test)

	// One that the user lets flash is not counted.
	playTestLoad(&test, 1).mayFlash = true
	largeTestOpen(&test.show, 1)
	large.failed = true
	large.drawn = {640, 480}
	next(t, &test)
	next(t, &test)
}

// Whenever a count ends and another begins, all that is on screen, with the changes that neither of
// them has, would pass one count. The GIF blinks from some pictures before that until it is
// stopped.
@(test)
testNoFlashIsLostBetweenTwoCounts :: proc(t: ^testing.T) {
	PERIOD :: 50 * time.Millisecond
	Way :: enum {
		TheViewOpens,
		TheViewOpensWithTheChatsPicture,
		TheViewCloses,
		TheWindowGetsSmaller,
		ItsDecoderCrashes,
	}
	MOMENT :: 40
	for way in Way {
		for before in 0 ..= 4 { // it is stopped at the fifth change
			test: PlayTest
			PlayTest_init(&test, {1}, 640, 480, scale = 0.25)
			defer ShowTest_destroy(&test.show)
			state := &test.state
			large := &state.pictures.large
			load := playTestLoad(&test, 1)
			open :: proc(state: ^State, failed: bool) {
				assert(State_openLargePicture(state, picturesTestRef(1)), "expected it open")
				state.pictures.large.screen = {240, 180}
				state.pictures.large.drawn = {640, 480}
				state.pictures.large.failed = failed
			}
			if way == .TheViewCloses || way == .TheWindowGetsSmaller {
				open(state, way == .TheWindowGetsSmaller)
			}
			playTestView(&test, {1})
			all: flash.Window
			defer flash.Window_destroy(&all)
			shown, pictures := -1, 0
			for step in 0 ..< MOMENT + 70 {
				if step == MOMENT {
					testing.expectf(
						t,
						load.player != nil && load.player.large == (way == .TheViewCloses),
						"%v, %d before: expected it to play",
						way,
						before,
					)
					switch way {
					case .TheViewOpens, .TheViewOpensWithTheChatsPicture:
						open(state, way == .TheViewOpensWithTheChatsPicture)
					case .TheViewCloses:
						// This change is the user's own.
						State_closeLargePicture(state)
						flash.Window_destroy(&all)
						shown = -1
					case .TheWindowGetsSmaller:
						large.drawn = {600, 450}
					case .ItsDecoderCrashes:
						load.player.since = time.tick_add(test.now, -PICTURE_PLAYED_WELL)
						_ = playTestAnswer(&test, {id = load.player.id, outcome = .Crashed})
					}
				}
				playTestView(&test, {1})
				State_pollPictures(state, test.now)
				if len(test.jobs) > 0 && test.jobs[0].job.mode == .Show {
					showTestAnswer(&test.show, real = {640, 480}, animated = true)
					State_pollPictures(state, test.now)
					playTestView(&test, {1})
				}
				if load.player != nil && load.player.next == nil {
					level := u8(step < MOMENT - before || shown > 0 ? 0 : 255)
					playTestSend(&test, 1, level, PERIOD)
				}
				pictures += int(playTestDraw(&test))
				// Of a surface without one it is 0.
				onScreen := large.surface.handle != nil ? large.surface : load.surface
				if level := int(test.levels[onScreen.handle]); level != shown {
					shown = level
					pixels: [64 * 48 * 4]u8
					slice.fill(pixels[:], u8(level))
					flash.Window_nextFrame(&all, test.now)
					flashes := flash.Window_show(&all, 1, pixels[:], 64, 48, {640, 480}, 0)
					testing.expectf(
						t,
						!flashes,
						"%v, %d before: flashes at %d",
						way,
						before,
						step,
					)
				}
				test.now = time.tick_add(test.now, PERIOD)
			}
			testing.expectf(t, load.still == .Flashes, "%v, %d before: %v", way, before, load.still)
			testing.expectf(t, pictures > MOMENT, "%v, %d before: %d", way, before, pictures)
		}
	}
}

// After a change of its size it is followed as finely as that size needs: squares of 5 points that
// were a point large before.
@(test)
testFlashesAreCountedAnewAtAnotherSize :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1}, 640, 480)
	defer ShowTest_destroy(&test.show)
	large := &test.state.pictures.large
	largeTestOpen(&test.show, 1)
	picturesTestPoll(&test.state)
	showTestAnswer(&test.show, real = {640, 480}, animated = true)
	picturesTestPoll(&test.state)
	playTestView(&test, {1})
	for size in ([][2]f32{{128, 96}, {640, 480}}) {
		large.drawn = size
		test.now = time.tick_add(test.now, time.Second)
		load := playTestLoad(&test, 1)
		for step := 0; step < 50 && load.player != nil; step += 1 {
			// Not while it stands still with the one before.
			if load.player.next == nil {
				level := playTestBlackAndWhite(load.player.pictures)
				playTestSend(&test, 1, level, 50 * time.Millisecond, squares = 5)
			}
			_ = playTestDraw(&test)
			test.now = time.tick_add(test.now, 50 * time.Millisecond)
		}
		still := size.x > 128 ? PictureStill.Flashes : .None
		testing.expectf(t, load.still == still, "%v: %v", size, load.still)
	}
	gifs := test.state.pictures.counting.worker.window.gifs
	assert(len(gifs) > 0, "expected what it showed to count for a second")
	for gif in gifs {
		// Of its own picture, not of the chat's.
		testing.expect_value(t, gif.flashes.width, 640)
	}
}

// ── What it draws and takes ──────────────────────────────────────

@(private = "file")
WINDOW_W :: 900
@(private = "file")
WINDOW_H :: 600

// A window that shows only the larger view.
@(private = "file")
ViewTest :: struct {
	using show: ShowTest,
	surface:    ^SDL.Surface,
	renderer:   ^SDL.Renderer,
	ctx:        ui.Context,
	dialog:     bool, // something else is drawn over it
	dialogKeys: int, // that it got
	// What the chat below got.
	chatKeys:    int,
	chatPresses: int,
}

@(private = "file")
ViewTest_init :: proc(test: ^ViewTest) {
	ShowTest_init(&test.show)
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(WINDOW_W, WINDOW_H, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
	ui.Automation_holdClock(test.ctx.automation)
	State_usePictureSurfaces(&test.state, pictureTextures(test.renderer))
}

@(private = "file")
ViewTest_destroy :: proc(test: ^ViewTest) {
	ShowTest_destroy(&test.show)
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
}

// Answers the oldest job with a picture of one colour.
@(private = "file")
viewTestAnswer :: proc(
	test: ^ViewTest,
	color: [4]u8,
	real: [2]int = {4000, 3000},
	animated := false,
) {
	showTestAnswer(&test.show, real = real, animated = animated)
	pixels := test.results[len(test.results) - 1].pixels
	slice.fill(slice.reinterpret([][4]u8, pixels), color)
	picturesTestPoll(&test.state)
}

// One frame, over a chat of one colour. What the user did is gone after it. The view covers the
// chat in every frame until it is closed.
@(private = "file")
viewTestFrame :: proc(test: ^ViewTest, loc := #caller_location) {
	ctx := &test.ctx
	ui.beginFrame(ctx)
	ui.fillRect(ctx, ctx.windowRect, CHAT)
	test.chatKeys += len(ctx.input.events)
	test.chatPresses += int(ui.interact(ctx, ui.idOf("test-chat"), ctx.windowRect).pressed)
	viewLargePicture(&test.state, ctx)
	if test.state.pictures.large.open {
		onTop := ui.overlayIsOnTop(ctx, ui.idOf("picture-large-view"))
		assert(onTop, "expected the view drawn in every frame while it is open", loc)
	}
	if test.dialog {
		id := ui.idOf("test-dialog")
		test.dialogKeys += len(ui.overlayEvents(ctx, id))
		ui.beginOverlay(ctx, id, {300, 250, 300, 100})
		ui.endOverlay(ctx)
	}
	ui.endFrame(ctx)
	assert(SDL.FlushRenderer(test.renderer), "expected the frame drawn")
	if test.state.pictures.large.open {
		beside := viewTestPixel(test, 3, WINDOW_H - 3)
		dark := max(beside.r, beside.g, beside.b) < 40
		assert(dark, fmt.tprintf("expected the cover, got %v", beside), loc)
	}
	ui.Input_reset(&ctx.input)
}

@(private = "file")
CHAT :: ui.Color{200, 30, 200, 255}

// The view takes a key when the frame before drew it.
@(private = "file")
viewTestKey :: proc(test: ^ViewTest, key: SDL.Keycode, mod := SDL.Keymod{}, repeat := false) {
	viewTestFrame(test)
	append(&test.ctx.input.events, ui.KeyPress{key = key, mod = mod, repeat = repeat})
	viewTestFrame(test)
	viewTestFrame(test)
}

// A click once whatever the view holds back (ui/guard.odin) is ready.
@(private = "file")
viewTestClick :: proc(test: ^ViewTest, at: ui.Vec2) {
	viewTestFrame(test)
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	viewTestClickNow(test, at)
}

// clicks is 2 for the second half of a double click.
@(private = "file")
viewTestClickNow :: proc(test: ^ViewTest, at: ui.Vec2, clicks: u8 = 1) {
	input := &test.ctx.input
	input.mouseInWindow = true
	viewTestButton(test, at, true, clicks)
	viewTestButton(test, at, false, clicks)
	input.mouseInWindow = false
	viewTestFrame(test)
}

// The left button goes down or up, and a frame.
@(private = "file")
viewTestButton :: proc(test: ^ViewTest, at: ui.Vec2, down: bool, clicks: u8 = 1) {
	event: SDL.Event
	event.button = SDL.MouseButtonEvent {
		type   = down ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP,
		button = SDL.BUTTON_LEFT,
		down   = down,
		clicks = clicks,
		x      = at.x,
		y      = at.y,
	}
	_ = ui.handleEvent(&test.ctx, &event)
	viewTestFrame(test)
}

@(private = "file")
viewTestWidget :: proc(test: ^ViewTest, name: string) -> (rect: ui.Rect, found: bool) {
	id := ui.idOf(name)
	if ref := test.state.pictures.large.ref; strings.has_prefix(name, "picture-large-dec") ||
	   name == "picture-large" {
		id = ui.idOf(name, ref.serverID, ref.conversationID, ref.messageID, ref.index)
	}
	return ui.Automation_findWidget(test.ctx.automation, id)
}

@(private = "file")
viewTestPixel :: proc(test: ^ViewTest, x, y: f32) -> [3]u8 {
	pitch := int(test.surface.pitch)
	pixels := ([^]u8)(test.surface.pixels)[:pitch * WINDOW_H]
	at := int(y) * pitch + int(x) * 4
	return {pixels[at], pixels[at + 1], pixels[at + 2]}
}

@(private = "file")
viewTestMiddle :: proc(rect: ui.Rect) -> ui.Vec2 {
	return {rect.x + rect.w / 2, rect.y + rect.h / 2}
}

// The picture is below HayChat's bar, whatever its shape, in the middle of the cover, and has at
// most one point for each of its pixels (P25). Nothing of the chat is left to see beside it.
@(test)
testTheLargerViewIsDrawn :: proc(t: ^testing.T) {
	test: ViewTest
	ViewTest_init(&test)
	defer ViewTest_destroy(&test)
	state := &test.state
	GREEN :: [4]u8{0, 200, 0, 255}
	RED :: [4]u8{200, 0, 0, 255}
	sizes := [?][2]int{{4000, 3000}, {100, 9000}, {9000, 100}, {5000, 5000}, {60, 40}, {1, 1}}
	for size, index in sizes {
		messageID := index + 1
		showTestMessage(&test.show, messageID, u16(size.x), u16(size.y))
		showTestLoad(&test.show, {messageID})
		picturesTestPoll(state)
		viewTestAnswer(&test, GREEN, size)
		testing.expect(t, State_openLargePicture(state, picturesTestRef(messageID)))
		for scale in ([]f32{1, 1.5}) {
			assert(ui.setScale(&test.ctx, scale), "expected the fonts")
			viewTestFrame(&test)
			picture, found := viewTestWidget(&test, "picture-large")
			testing.expect(t, found, "expected the picture drawn")
			top := ui.dp(&test.ctx, HEADER_HEIGHT)
			middle := viewTestMiddle(picture)
			testing.expectf(
				t,
				picture.x >= 0 &&
				picture.y > top &&
				picture.x + picture.w <= WINDOW_W &&
				picture.y + picture.h <= WINDOW_H,
				"%v at %v: %v",
				size,
				scale,
				picture,
			)
			testing.expectf(
				t,
				picture.w <= f32(size.x) * scale + 1 && picture.h <= f32(size.y) * scale + 1,
				"%v at %v: %v is larger than it is",
				size,
				scale,
				picture,
			)
			// The flash rule goes by this.
			large := state.pictures.large
			drawn := large.drawn * scale
			testing.expectf(
				t,
				abs(large.top * scale - picture.y) <= 1 &&
				abs(drawn.x - picture.w) <= 1 &&
				abs(drawn.y - picture.h) <= 1,
				"%v at %v: %v, noted as %v at %v",
				size,
				scale,
				picture,
				drawn,
				large.top * scale,
			)
			testing.expect(t, abs(middle.x - WINDOW_W / 2) <= 1)
			testing.expect(t, abs(middle.y - (top + WINDOW_H) / 2) <= 2)
			// Of the larger one, or of the chat's until it is there.
			picturesTestPoll(state)
			for len(test.jobs) > 0 {
				testing.expect_value(t, viewTestPixel(&test, middle.x, middle.y), GREEN.rgb)
				_, found = viewTestWidget(&test, "picture-large-decoded")
				testing.expect(t, !found, "expected it to wait for its own")
				viewTestAnswer(&test, RED, size)
			}
			viewTestFrame(&test)
			_, found = viewTestWidget(&test, "picture-large-decoded")
			testing.expect(t, found, "expected the best there is")
			hasAll := State_picture(state, picturesTestRef(messageID)).surface.width == size.x
			testing.expectf(
				t,
				viewTestPixel(&test, middle.x, middle.y) == (hasAll ? GREEN : RED).rgb,
				"%v: got %v",
				size,
				viewTestPixel(&test, middle.x, middle.y),
			)
			// The bar and the cover. The chat's colour shines through a little, and no more.
			testing.expect_value(
				t,
				viewTestPixel(&test, WINDOW_W / 2, 2),
				test.ctx.theme.surface.rgb,
			)
			beside := viewTestPixel(&test, 3, WINDOW_H - 3)
			testing.expectf(t, max(beside.r, beside.g, beside.b) < 40, "got %v", beside)
		}
		assert(ui.setScale(&test.ctx, 1), "expected the fonts")
		for text in ([]string{"meme", "Close", "Save…"}) {
			at, found := ui.Automation_findText(test.ctx.automation, text)
			testing.expectf(t, found && at.y + at.h <= HEADER_HEIGHT * 1.5, "expected %q", text)
		}
	}
	testing.expect(t, state.pictures.large.drawn.x <= 1 && state.pictures.large.drawn.y <= 1)

	// Its surface went with the device: the bar stays, and says that it is on its way.
	State_pictureSurfacesLost(state)
	viewTestFrame(&test)
	_, found := viewTestWidget(&test, "picture-large")
	testing.expect(t, !found)
	_, found = ui.Automation_findText(test.ctx.automation, PICTURE_LOADING_TEXT)
	testing.expect(t, found)
	_, found = viewTestWidget(&test, "picture-large-close")
	testing.expect(t, found)
}

// Esc, Close or a click beside the picture closes it. The arrows go to the others, and a GIF stops
// or plays with a click or Space. A dialog that opens over it has the keys and the pointer.
@(test)
testTheLargerViewIsUsed :: proc(t: ^testing.T) {
	test: ViewTest
	ViewTest_init(&test)
	defer ViewTest_destroy(&test)
	state := &test.state
	for messageID in 1 ..= 3 {
		showTestMessage(&test.show, messageID)
		showTestLoad(&test.show, {messageID})
		picturesTestPoll(state)
		viewTestAnswer(&test, {0, 200, 0, 255}, animated = messageID == 3)
	}
	expect :: proc(t: ^testing.T, test: ^ViewTest, messageID: int, loc := #caller_location) {
		testing.expect_value(t, largeTestShown(&test.state), messageID * 10, loc = loc)
	}
	open :: proc(test: ^ViewTest, messageID: int) {
		assert(State_openLargePicture(&test.state, picturesTestRef(messageID)), "expected it open")
	}
	press :: proc(test: ^ViewTest, name: string, loc := #caller_location) {
		viewTestFrame(test)
		rect, found := viewTestWidget(test, name)
		assert(found, fmt.tprintf("expected %s drawn", name), loc)
		viewTestClick(test, viewTestMiddle(rect))
	}

	open(&test, 2)
	viewTestKey(&test, SDL.K_ESCAPE)
	expect(t, &test, 0)
	testing.expect(t, state.editHistoryEscHeld, "expected a held Esc to end here")

	open(&test, 2)
	press(&test, "picture-large-close")
	expect(t, &test, 0)

	open(&test, 2)
	viewTestClick(&test, {4, WINDOW_H - 4})
	expect(t, &test, 0)

	// The second half of a double click on the chat's small picture, however late it comes, and a
	// click within half a second change nothing.
	BESIDE :: ui.Vec2{4, WINDOW_H - 4}
	viewTestClickNow(&test, BESIDE) // the first half
	open(&test, 2)
	viewTestFrame(&test)
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS)
	viewTestClickNow(&test, BESIDE, clicks = 2)
	expect(t, &test, 2)
	State_closeLargePicture(state)
	viewTestFrame(&test)
	open(&test, 2)
	viewTestFrame(&test)
	ui.Automation_advanceClock(test.ctx.automation, ui.GUARD_MS - 1)
	viewTestClickNow(&test, BESIDE)
	expect(t, &test, 2)
	viewTestClick(&test, BESIDE)
	expect(t, &test, 0)

	// On the picture and on the bar a click changes nothing.
	open(&test, 2)
	press(&test, "picture-large")
	expect(t, &test, 2)
	viewTestClick(&test, {WINDOW_W / 2, 6})
	expect(t, &test, 2)
	viewTestKey(&test, SDL.K_ESCAPE, SDL.KMOD_LCTRL)
	viewTestKey(&test, SDL.K_A)
	viewTestKey(&test, SDL.K_SPACE)
	expect(t, &test, 2)
	_, found := viewTestWidget(&test, "picture-large-play")
	testing.expect(t, !found, "expected no button for a still picture")

	// Left is the older one, one for each press. At either end the keys and the buttons do nothing.
	for key in ([]SDL.Keycode{SDL.K_LEFT, SDL.K_RIGHT}) {
		viewTestKey(&test, key, repeat = true)
		expect(t, &test, 2)
	}
	viewTestKey(&test, SDL.K_LEFT)
	expect(t, &test, 1)
	viewTestKey(&test, SDL.K_LEFT)
	expect(t, &test, 1)
	_, found = viewTestWidget(&test, "picture-large-older")
	testing.expect(t, !found, "expected nothing to click at the end")
	viewTestKey(&test, SDL.K_RIGHT, SDL.KMOD_LALT)
	expect(t, &test, 1)
	press(&test, "picture-large-newer")
	expect(t, &test, 2)
	press(&test, "picture-large-older")
	expect(t, &test, 1)
	testing.expect(t, !state.filePick.active, "expected no pick when there was none")
	state.filePick = {
		active = true,
		ref    = picturesTestRef(1),
	}
	viewTestKey(&test, SDL.K_RIGHT)
	viewTestKey(&test, SDL.K_RIGHT)
	expect(t, &test, 3)
	testing.expect(t, state.filePick.active && state.filePick.reveal)
	testing.expect_value(t, state.filePick.ref, picturesTestRef(3))

	// The GIF.
	motion :: proc(state: ^State) -> PictureMotion {
		view, _ := buildLargePictureView(state)
		return view.motion
	}
	testing.expect_value(t, motion(state), PictureMotion.Plays)
	viewTestKey(&test, SDL.K_SPACE)
	testing.expect_value(t, motion(state), PictureMotion.Stands)
	viewTestKey(&test, SDL.K_SPACE, repeat = true)
	testing.expect_value(t, motion(state), PictureMotion.Stands)
	press(&test, "picture-large")
	testing.expect_value(t, motion(state), PictureMotion.Plays)
	press(&test, "picture-large-play")
	testing.expect_value(t, motion(state), PictureMotion.Stands)
	expect(t, &test, 3)

	// Under a dialog it is only to be seen, and what plays there stands still.
	testing.expect(t, !viewPicturesAreCovered(state, &test.ctx))
	test.dialog = true
	viewTestFrame(&test)
	testing.expect(t, viewPicturesAreCovered(state, &test.ctx))
	viewTestKey(&test, SDL.K_ESCAPE)
	viewTestKey(&test, SDL.K_LEFT)
	testing.expect_value(t, test.dialogKeys, 2)
	viewTestClick(&test, {4, WINDOW_H - 4})
	viewTestClick(&test, {WINDOW_W / 2, WINDOW_H / 2})
	expect(t, &test, 3)
	testing.expect_value(t, motion(state), PictureMotion.Stands)
	test.dialog = false
	viewTestFrame(&test)
	testing.expect(t, !viewPicturesAreCovered(state, &test.ctx))
	viewTestKey(&test, SDL.K_ESCAPE)
	expect(t, &test, 0)
	viewTestFrame(&test)
	testing.expect(t, !viewPicturesAreCovered(state, &test.ctx))
}

// Whatever changes it, no frame shows the chat or a place without a picture, and the next key and
// click do not go to the chat.
@(test)
testTheLargerViewStaysWhileItChanges :: proc(t: ^testing.T) {
	@(static, rodata)
	COLORS := [4][4]u8{{}, {200, 0, 0, 255}, {0, 200, 0, 255}, {0, 0, 200, 255}} // by message
	test: ViewTest
	ViewTest_init(&test)
	defer ViewTest_destroy(&test)
	state := &test.state
	for messageID in 1 ..= 3 {
		showTestMessage(&test.show, messageID)
		showTestLoad(&test.show, {messageID})
		picturesTestPoll(state)
		viewTestAnswer(&test, COLORS[messageID], animated = messageID == 3)
	}
	// Opens it with a surface of its own, which goes with the picture.
	open :: proc(test: ^ViewTest, messageID: int) {
		State_closeLargePicture(&test.state)
		assert(State_openLargePicture(&test.state, picturesTestRef(messageID)), "expected it open")
		viewTestFrame(test)
		picturesTestPoll(&test.state)
		viewTestAnswer(test, COLORS[messageID], animated = messageID == 3)
		assert(test.state.pictures.large.surface.handle != nil, "expected its own surface")
		viewTestFrame(test)
		test.chatKeys, test.chatPresses = 0, 0
	}
	// What is in the middle of the last frame.
	shown :: proc(test: ^ViewTest) -> int {
		pixel := viewTestPixel(test, WINDOW_W / 2, WINDOW_H / 2)
		for color, messageID in COLORS {
			if messageID > 0 && pixel == color.rgb {
				return messageID
			}
		}
		return 0
	}
	EMPTY_IN_BAR :: ui.Vec2{WINDOW_W / 2, 6}

	for item in ([]struct {
			key:        SDL.Keycode,
			from, goes: int,
		}{{SDL.K_LEFT, 2, 1}, {SDL.K_RIGHT, 2, 3}, {SDL.K_SPACE, 3, 3}}) {
		for click in ([]bool{false, true}) {
			open(&test, item.from)
			append(&test.ctx.input.events, ui.KeyPress{key = item.key})
			viewTestFrame(&test)
			testing.expect_value(t, largeTestShown(state), item.goes * 10)
			testing.expect_value(t, shown(&test), item.goes)
			testing.expect(t, !viewPicturesAreCovered(state, &test.ctx))
			if click {
				viewTestClickNow(&test, EMPTY_IN_BAR)
			} else {
				append(&test.ctx.input.events, ui.KeyPress{key = SDL.K_A})
				append(&test.ctx.input.events, "a")
				viewTestFrame(&test)
			}
			testing.expect_value(t, test.chatKeys, 0)
			testing.expect_value(t, test.chatPresses, 0)
			testing.expect_value(t, shown(&test), item.goes)
		}
	}

	// Several keys in one frame: each counts, and Esc is the last.
	open(&test, 1)
	for key in ([]SDL.Keycode{SDL.K_RIGHT, SDL.K_RIGHT, SDL.K_SPACE}) {
		append(&test.ctx.input.events, ui.KeyPress{key = key})
	}
	playing := State_pictureMotion(state, State_picture(state, picturesTestRef(3))^)
	viewTestFrame(&test)
	testing.expect_value(t, largeTestShown(state), 30)
	now := State_pictureMotion(state, State_picture(state, picturesTestRef(3))^)
	testing.expect(t, now != playing, "expected Space to be for the GIF")
	open(&test, 1)
	for key in ([]SDL.Keycode{SDL.K_RIGHT, SDL.K_ESCAPE, SDL.K_LEFT}) {
		append(&test.ctx.input.events, ui.KeyPress{key = key})
	}
	viewTestFrame(&test)
	testing.expect_value(t, largeTestShown(state), 0)
	testing.expect(t, viewTestPixel(&test, 3, WINDOW_H - 3) == CHAT.rgb, "expected the chat")
	testing.expect_value(t, test.chatKeys, 0)

	// The buttons, and a click on the GIF. Close too shows the picture until it is gone.
	for item in ([]struct {
			name:       string,
			from, goes: int,
		} {
			{"picture-large-older", 2, 1},
			{"picture-large-newer", 2, 3},
			{"picture-large-play", 3, 3},
			{"picture-large", 3, 3},
			{"picture-large-close", 2, 0},
		}) {
		open(&test, item.from)
		rect, found := viewTestWidget(&test, item.name)
		testing.expectf(t, found, "expected %s", item.name)
		test.ctx.input.mouseInWindow = true
		for down in ([]bool{true, false}) {
			viewTestButton(&test, viewTestMiddle(rect), down)
			testing.expectf(t, shown(&test) == item.from, "%s: %d", item.name, shown(&test))
		}
		testing.expect_value(t, largeTestShown(state), item.goes * 10)
		viewTestFrame(&test)
		testing.expectf(t, shown(&test) == item.goes, "%s: then %d", item.name, shown(&test))
		testing.expect_value(t, test.chatPresses, 0)
	}

	// A dialog over it that opens and closes.
	open(&test, 2)
	for dialog in ([]bool{true, true, false, false}) {
		test.dialog = dialog
		viewTestFrame(&test)
		testing.expect_value(t, shown(&test), 2)
	}
}

// A click opens a still picture and stops a GIF. With the keyboard Enter opens both, and is the
// button of one that waits.
@(test)
testWhatOpensTheLargerView :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2})
	defer ShowTest_destroy(&test.show)
	state := &test.state
	playTestLoad(&test, 1).animated = false
	State_roomSummary(state, SERVER_ID, 7).access = .Public
	showTestMessage(&test.show, 3)
	ctx: ui.Context
	ctx.scale = 1
	defer delete(ctx.input.events)
	lines :: proc(state: ^State) -> []TranscriptLine {
		result := make([]TranscriptLine, 3, context.temp_allocator)
		for &line, index in result {
			files, _, _ := State_messageFiles(state, SERVER_ID, 7, 0, index + 1)
			line.messageID = index + 1
			line.cards = buildFileCardViews(state, SERVER_ID, .Room, 7, index + 1, files)
		}
		return result
	}
	click :: proc(state: ^State, ctx: ^ui.Context, messageID: int) {
		result := ui.TranscriptResult {
			cardClicked = true,
			cardKey     = transcriptUnitKey(messageID, TRANSCRIPT_SLOT_FIRST_CARD),
			cardAction  = ui.TRANSCRIPT_PICTURE_CLICK,
		}
		viewTranscriptCardAction(state, ctx, result, lines(state), SERVER_ID, .Room, 7)
	}
	key :: proc(state: ^State, ctx: ^ui.Context, key: SDL.Keycode, mod := SDL.Keymod{}) {
		clear(&ctx.input.events)
		append(&ctx.input.events, ui.KeyPress{key = key, mod = mod})
		viewFilePickKeys(state, ctx, lines(state), SERVER_ID, .Room, 7)
	}
	click(state, &ctx, 1)
	testing.expect_value(t, largeTestShown(state), 10)
	State_closeLargePicture(state)
	playTestExpectMotion(&test, 2, .Plays)
	click(state, &ctx, 2)
	testing.expect_value(t, largeTestShown(state), 0)
	playTestExpectMotion(&test, 2, .Stands)

	key(state, &ctx, SDL.K_UP, SDL.KMOD_LALT)
	testing.expect_value(t, state.filePick.ref, picturesTestRef(3))
	key(state, &ctx, SDL.K_RETURN)
	testing.expect_value(t, largeTestShown(state), 0)
	testing.expect_value(t, picturesTestStatus(state, 3), "Queued")
	for messageID := 2; messageID >= 1; messageID -= 1 {
		key(state, &ctx, SDL.K_UP, SDL.KMOD_LALT)
		key(state, &ctx, SDL.K_RETURN)
		testing.expect_value(t, largeTestShown(state), messageID * 10)
		testing.expect(t, state.filePick.active, "expected the keyboard to stay on it")
		playTestExpectMotion(&test, 2, .Stands)
		State_closeLargePicture(state)

		target := AttachmentMenuTarget{SERVER_ID, .Room, 7, messageID, 0}
		testing.expect(t, strings.contains(showTestMenu(state, target), "Show larger|Save…"))
		State_runContextMenuAction(state, .ShowPictureLarger, test.now)
		testing.expect_value(t, largeTestShown(state), messageID * 10)
		State_closeLargePicture(state)
	}
}
