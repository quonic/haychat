package client

import "core:fmt"
import "core:math"
import "core:math/rand"
import "core:slice"
import "core:testing"
import "core:time"
import "../common"
import "picture"
import "picturehost"
import "ui"

// GIFs that play (#142, picture_play.odin) and the ones that flash (picture_flash.odin), with the
// decoder and the surfaces of picture_show_test.odin and a clock that only the tests move.

@(private = "file")
SERVER_ID :: 1420 // as in pictures_test.odin
@(private = "file")
SENDER :: 60

PlayTest :: struct {
	using show: ShowTest,
	now:        time.Tick,
	active:     bool,
	video:      bool,
}

// A room with a GIF in each message, all of them shown, not playing, and none in view yet.
PlayTest_init :: proc(test: ^PlayTest, messageIDs: []int, width: u16 = 460, height: u16 = 320) {
	ShowTest_init(&test.show)
	test.state.pictures.scale = 1
	test.active = true
	for messageID in messageIDs {
		showTestMessage(&test.show, messageID, width, height)
		picturesTestEntry(&test.state, messageID).files[0].sha256 = {
			0 = u8(messageID),
		}
	}
	showTestLoad(&test.show, messageIDs)
	for _ in 0 ..= len(messageIDs) {
		picturesTestPoll(&test.state)
		for len(test.jobs) > 0 {
			showTestAnswer(&test.show, real = {int(width), int(height)}, animated = true)
		}
	}
	test.now = time.tick_add(time.tick_now(), 2 * time.Hour)
	for messageID in messageIDs {
		showTestExpectRow(&test.show, messageID, .Shown)
	}
}

// What the transcript drew: these messages half in view, the lowest first, and for long enough.
playTestView :: proc(test: ^PlayTest, messageIDs: []int) {
	playTestScroll(test, messageIDs)
	playTestInViewForLong(test)
	State_updatePlayingPictures(&test.state, test.active, test.now)
	// The host says so about what was cancelled before its first picture.
	for id in test.cancelled {
		for job in test.jobs {
			if job.id == id {
				_ = playTestAnswer(test, {id = id, outcome = .Cancelled})
				break
			}
		}
	}
	State_updatePlayingPictures(&test.state, test.active, test.now)
}

// What is half in view has been for long enough.
playTestInViewForLong :: proc(test: ^PlayTest) {
	for &load in test.state.pictures.loads {
		if load.seenSince != nil {
			load.seenSince = time.tick_add(test.now, -PICTURE_IN_VIEW_TIME)
		}
	}
}

// What the transcript drew in the first frame with them.
playTestScroll :: proc(test: ^PlayTest, messageIDs: []int) {
	pictures := &test.state.pictures
	clear(&pictures.halfInView)
	for messageID in messageIDs {
		append(&pictures.halfInView, picturesTestRef(messageID))
	}
	State_updatePlayingPictures(&test.state, test.active, test.now)
}

playTestLoad :: proc(test: ^PlayTest, messageID: int) -> ^PictureLoad {
	return State_picture(&test.state, picturesTestRef(messageID))
}

// What its player changes: the chat's picture, or the larger view's.
@(private = "file")
playTestSurface :: proc(test: ^PlayTest, messageID: int) -> PictureSurface {
	load := playTestLoad(test, messageID)
	isLarge := load.player != nil && load.player.large
	return isLarge ? test.state.pictures.large.surface : load.surface
}

// The decoder sends the message's next picture, a gray of this level.
playTestSend :: proc(
	test: ^PlayTest,
	messageID: int,
	level: u8 = 100,
	delay := 100 * time.Millisecond,
	cost := time.Millisecond,
	surface: Maybe(PictureSurface) = nil, // else the one that it changes
) {
	load := playTestLoad(test, messageID)
	surface := surface.? or_else playTestSurface(test, messageID)
	pixels := make([]u8, surface.width * surface.height * 4)
	slice.fill(slice.reinterpret([][4]u8, pixels), [4]u8{level, level, level, 255})
	_ = playTestAnswer(
		test,
		{
			id = load.player.id,
			outcome = .Shown,
			width = surface.width,
			height = surface.height,
			pixels = pixels,
			delayMS = int(time.duration_milliseconds(delay)),
			processor = cost,
		},
	)
}

playTestAnswer :: proc(test: ^PlayTest, result: picturehost.Result) -> bool {
	for job, index in test.jobs {
		if job.id == result.id {
			ordered_remove(&test.jobs, index)
			break
		}
	}
	append(&test.results, result)
	return State_takeDecodedPictures(&test.state, test.now)
}

playTestDraw :: proc(test: ^PlayTest, drawing := false) -> bool {
	return State_playPictures(&test.state, drawing, test.video, test.now)
}

@(private = "file")
playTestWait :: proc(test: ^PlayTest) -> time.Duration {
	return State_picturesPlayWait(&test.state, test.video, test.now)
}

playTestLevel :: proc(test: ^PlayTest, messageID: int) -> int {
	level, ok := test.levels[playTestSurface(test, messageID).handle]
	return ok ? int(level) : -1
}

playTestExpectMotion :: proc(
	test: ^PlayTest,
	messageID: int,
	motion: PictureMotion,
	loc := #caller_location,
) {
	got := showTestRow(&test.show, messageID).motion
	assert(got == motion, fmt.tprintf("expected %d %v, got %v", messageID, motion, got), loc)
}

// Which messages' GIFs have a player that is not paused.
playTestExpectPlaying :: proc(test: ^PlayTest, messageIDs: []int, loc := #caller_location) {
	playing := make([dynamic]int, context.temp_allocator)
	for load in test.state.pictures.loads {
		if load.player != nil && !load.player.paused {
			append(&playing, load.ref.messageID)
		}
	}
	slice.sort(playing[:])
	assert(
		slice.equal(playing[:], messageIDs),
		fmt.tprintf("expected %v to play, got %v", messageIDs, playing),
		loc,
	)
}

// Each picture for as long as the GIF says, and the next is asked for when one is shown. Once it
// is not to play, nothing moves and nothing is drawn, and after a while its decoder ends.
@(test)
testAGIFPlaysWhileItIsWatched :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1})
	defer ShowTest_destroy(&test.show)
	still := showTestRow(&test.show, 1).surface.handle
	playTestExpectMotion(&test, 1, .Plays)
	testing.expect_value(t, len(test.jobs), 0)
	testing.expect_value(t, playTestWait(&test), -1)

	playTestView(&test, {1})
	testing.expect_value(t, len(test.jobs), 1)
	testing.expect_value(t, test.jobs[0].job.mode, picture.Mode.Play)
	testing.expect_value(t, test.jobs[0].job.boxWidth, 460)
	testing.expect_value(t, test.jobs[0].job.boxHeight, 320)
	testing.expect_value(t, playTestWait(&test), -1)
	playTestView(&test, {1})
	testing.expect_value(t, len(test.jobs), 1)

	playTestSend(&test, 1, 10, 100 * time.Millisecond)
	testing.expect_value(t, playTestWait(&test), 0)
	testing.expect(t, playTestDraw(&test), "expected the first picture shown")
	testing.expect_value(t, playTestLevel(&test, 1), 10)
	testing.expect_value(t, len(test.asked), 1)
	testing.expect_value(t, showTestRow(&test.show, 1).surface.handle, still)
	testing.expect_value(t, playTestWait(&test), -1)

	playTestSend(&test, 1, 20, 50 * time.Millisecond)
	testing.expect_value(t, playTestWait(&test), 100 * time.Millisecond)
	test.now = time.tick_add(test.now, 99 * time.Millisecond)
	testing.expect(t, !playTestDraw(&test) && !playTestDraw(&test, drawing = true))
	testing.expect_value(t, playTestLevel(&test, 1), 10)
	// A little late: the one after it is still due on time.
	test.now = time.tick_add(test.now, 11 * time.Millisecond)
	testing.expect(t, playTestDraw(&test))
	testing.expect_value(t, playTestLevel(&test, 1), 20)
	playTestSend(&test, 1, 30)
	testing.expect_value(t, playTestWait(&test), 40 * time.Millisecond)
	// Very late: what was missed is not caught up.
	test.now = time.tick_add(test.now, time.Second)
	testing.expect(t, playTestDraw(&test))
	playTestSend(&test, 1, 40)
	testing.expect_value(t, playTestWait(&test), 100 * time.Millisecond)

	stops := [?]proc(test: ^PlayTest){
		proc(test: ^PlayTest) {
			playTestView(test, {}) // not half in view, or another conversation
		},
		proc(test: ^PlayTest) {
			test.active = false // another window, or a dialog over the chat
			playTestView(test, {1})
		},
		proc(test: ^PlayTest) {
			State_togglePicture(&test.state, picturesTestRef(1))
			playTestView(test, {1})
		},
		proc(test: ^PlayTest) {
			State_setPicturesPlay(&test.state, false)
			playTestView(test, {1})
		},
	}
	for stop, index in stops {
		test.active = true
		playTestLoad(&test, 1).choice = .None
		State_setPicturesPlay(&test.state, true)
		playTestView(&test, {1})
		playTestExpectPlaying(&test, {1})
		asked, updates := len(test.asked), test.updates
		stop(&test)
		playTestExpectPlaying(&test, {})
		test.now = time.tick_add(test.now, PICTURE_PLAY_KEPT / 2)
		testing.expectf(t, playTestWait(&test) == -1, "%d: a GIF that stands wakes nobody", index)
		testing.expect(t, !playTestDraw(&test) && !playTestDraw(&test, drawing = true))
		testing.expect_value(t, len(test.asked), asked)
		testing.expect_value(t, test.updates, updates)
		left := State_picturesPlayersWait(&test.state, test.now)
		testing.expect_value(t, left, PICTURE_PLAY_KEPT / 2)
	}
	testing.expect_value(t, len(test.cancelled), 0)

	test.now = time.tick_add(test.now, PICTURE_PLAY_KEPT)
	State_updatePlayingPictures(&test.state, true, test.now)
	testing.expect_value(t, len(test.cancelled), 1)
	testing.expect(t, playTestLoad(&test, 1).player == nil)
	testing.expect_value(t, State_picturesPlayersWait(&test.state, test.now), -1)
	testing.expect_value(t, showTestRow(&test.show, 1).surface.handle, still)

	State_setPicturesPlay(&test.state, true)
	playTestView(&test, {1})
	testing.expect_value(t, len(test.jobs), 1)
}

// What a GIF has goes with it, also in the middle of its first picture, and what its decoder still
// sends goes nowhere.
@(test)
testAPlayingGIFGoesWithItsFile :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2})
	defer ShowTest_destroy(&test.show)
	playTestView(&test, {2, 1})
	playTestExpectPlaying(&test, {1, 2})
	playTestSend(&test, 1)
	testing.expect(t, playTestDraw(&test))
	playTestSend(&test, 1)
	first, second := playTestLoad(&test, 1).player.id, playTestLoad(&test, 2).player.id
	for messageID in ([]int{1, 2}) {
		picturesTestEntry(&test.state, messageID).files[0].removed = true
	}
	State_pollPictures(&test.state, test.now)
	testing.expect_value(t, len(test.state.pictures.loads), 0)
	testing.expect_value(t, len(test.surfaces), 0)
	testing.expect(
		t,
		slice.contains(test.cancelled[:], first) && slice.contains(test.cancelled[:], second),
		"expected both decoders ended",
	)
	// The host still reads the second one's file, until it has answered.
	testing.expect_value(t, len(test.state.pictures.jobs), 1)
	late := make([]u8, 4)
	testing.expect(t, !playTestAnswer(&test, {id = second, outcome = .Shown, pixels = late}))
	testing.expect_value(t, len(test.state.pictures.jobs), 0)
	testing.expect_value(t, playTestWait(&test), -1)
}

// The lowest four, and one that the user clicks takes the place of one that was not clicked.
@(test)
testFourGIFsPlayAtOnce :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3, 4, 5, 6})
	defer ShowTest_destroy(&test.show)
	playTestView(&test, {6, 5, 4, 3, 2})
	playTestExpectPlaying(&test, {3, 4, 5, 6})
	playTestExpectMotion(&test, 2, .Stands)
	playTestExpectMotion(&test, 3, .Plays)

	State_togglePicture(&test.state, picturesTestRef(2))
	playTestView(&test, {6, 5, 4, 3, 2})
	playTestExpectPlaying(&test, {2, 4, 5, 6})
	playTestExpectMotion(&test, 3, .Stands)
	testing.expect_value(t, len(test.cancelled), 1) // 3's decoder, whose place was needed

	// Every one clicked: the last four that were clicked to play.
	for messageID in ([]int{3, 6}) {
		State_togglePicture(&test.state, picturesTestRef(messageID))
		playTestView(&test, {6, 5, 4, 3, 2})
	}
	playTestExpectPlaying(&test, {2, 3, 4, 5})
	playTestExpectMotion(&test, 6, .Stands)
	for messageID in ([]int{6, 5, 5, 4}) {
		State_togglePicture(&test.state, picturesTestRef(messageID))
		playTestView(&test, {6, 5, 4, 3, 2})
	}
	playTestExpectPlaying(&test, {3, 4, 5, 6})

	// Scrolled away from: a decoder that waits gives its place to one that is in view.
	playTestView(&test, {1})
	playTestExpectPlaying(&test, {1})
	running := 0
	for load in test.state.pictures.loads {
		running += int(load.player != nil)
	}
	testing.expect_value(t, running, PICTURES_PLAYING_MAX)
}

// Scrolling through many GIFs starts no decoder for those that pass, and ends none that waits.
@(test)
testGIFsThatPassStartNothing :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3, 4, 5, 6})
	defer ShowTest_destroy(&test.show)
	playTestView(&test, {1})
	playTestExpectPlaying(&test, {1})
	for turn in 0 ..< 3 {
		for messageID in 2 ..= 6 {
			// Two frames for each.
			for _ in 0 ..< 2 {
				playTestScroll(&test, {messageID})
				test.now = time.tick_add(test.now, PICTURE_IN_VIEW_TIME / 2 - 1)
				playTestExpectPlaying(&test, {})
				left := State_picturesPlayersWait(&test.state, test.now)
				testing.expectf(t, left > 0 && left <= PICTURE_IN_VIEW_TIME, "%v", left)
			}
		}
		testing.expect_value(t, len(test.jobs), 1)
		testing.expectf(t, playTestLoad(&test, 1).player != nil, "turn %d: it waits", turn)
	}
	// The last one stays.
	playTestScroll(&test, {6})
	test.now = time.tick_add(test.now, 2)
	playTestScroll(&test, {6})
	playTestExpectPlaying(&test, {6})
	testing.expect(t, State_picturesPlayersWait(&test.state, test.now) > PICTURE_IN_VIEW_TIME)
}

// When three pictures of one sender have crashed the decoder, their GIFs wait for a click as well.
@(test)
testGIFsOfAStruckSenderWait :: proc(t: ^testing.T) {
	OTHERS :: 5
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3, 4, OTHERS})
	defer ShowTest_destroy(&test.show)
	picturesTestEntry(&test.state, OTHERS).senderId = SENDER + 1
	for messageID in 1 ..= PICTURE_STRIKES_MAX {
		playTestView(&test, {4})
		playTestExpectPlaying(&test, {4})
		playTestView(&test, {messageID})
		playTestExpectPlaying(&test, {messageID})
		id := playTestLoad(&test, messageID).player.id
		_ = playTestAnswer(&test, {id = id, outcome = .Crashed})
	}
	playTestView(&test, {4, OTHERS})
	playTestExpectPlaying(&test, {OTHERS})
	playTestExpectMotion(&test, 4, .Stands)
	State_togglePicture(&test.state, picturesTestRef(4))
	playTestView(&test, {4, OTHERS})
	playTestExpectPlaying(&test, {4, OTHERS})
}

// The setting is about GIFs that nobody clicked. Until it is set, the desktop's counts.
@(test)
testWhetherGIFsPlay :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2})
	defer ShowTest_destroy(&test.show)
	state := &test.state
	state.pictures.motionReduced = true
	playTestView(&test, {2, 1})
	playTestExpectPlaying(&test, {})
	playTestExpectMotion(&test, 1, .Stands)
	State_togglePicture(state, picturesTestRef(1))
	playTestView(&test, {2, 1})
	playTestExpectPlaying(&test, {1})
	State_togglePicture(state, picturesTestRef(1))

	State_setPicturesPlay(state, true)
	playTestView(&test, {2, 1})
	playTestExpectPlaying(&test, {2})
	playTestExpectMotion(&test, 1, .Stands)

	// What the user chose stays, whatever the desktop says, and before it has said it.
	for reduced in ([]bool{false, true}) {
		for awaited in ([]bool{false, true}) {
			_ = State_desktopMotion(state, reduced, awaited)
			for play in ([]Maybe(bool){nil, false, true}) {
				state.config.picture_play_animations = play
				expected := play.? or_else !reduced && !awaited
				testing.expect_value(t, State_picturesPlay(state), expected)
			}
		}
	}
	for play in ([]bool{false, true}) {
		State_setPicturesPlay(state, play)
		testing.expect_value(t, state.config.picture_play_animations, play)
	}
}

// No GIF moves by itself until the desktop has said whether it wants less motion, or has taken too
// long to say it. When it says it after that, they stop.
@(test)
testGIFsWaitForTheDesktop :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1})
	defer ShowTest_destroy(&test.show)
	state := &test.state
	testing.expect(t, State_desktopMotion(state, reduced = false, awaited = true))
	playTestView(&test, {1})
	playTestExpectPlaying(&test, {})
	playTestExpectMotion(&test, 1, .Stands)
	testing.expect(t, State_desktopMotion(state, reduced = false, awaited = false))
	testing.expect(t, !State_desktopMotion(state, reduced = false, awaited = false))
	playTestView(&test, {1})
	playTestExpectPlaying(&test, {1})
	testing.expect(t, State_desktopMotion(state, reduced = true, awaited = false))
	playTestView(&test, {1})
	playTestExpectPlaying(&test, {})
}

// A GIF's menu does what a click on it does, so that the keyboard can.
@(test)
testAGIFsMenu :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1})
	defer ShowTest_destroy(&test.show)
	target := AttachmentMenuTarget{SERVER_ID, .Room, 7, 1, 0}
	REST :: "|Show larger|Save…|Copy file name"
	for label in ([]string{"Pause GIF", "Play GIF", "Pause GIF"}) {
		menu := showTestMenu(&test.state, target)
		testing.expect_value(t, menu, fmt.tprint(label, REST, sep = ""))
		State_runContextMenuAction(&test.state, .TogglePicture, test.now)
		playTestView(&test, {1})
	}
	State_togglePicture(&test.state, picturesTestRef(1))
	playTestView(&test, {1})
	_, _ = playTestFlash(&test, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
	testing.expect_value(t, showTestMenu(&test.state, target), "Play flashing GIF" + REST)
	playTestLoad(&test, 1).still = .Broken
	testing.expect_value(
		t,
		showTestMenu(&test.state, target),
		"Show larger|Save…|Copy file name",
	)
}

// The window draws at most once in a beat because of GIFs, however many play, and with video only
// when a frame of that does not come.
@(test)
testGIFsShareTheirFrames :: proc(t: ^testing.T) {
	IDS :: []int{1, 2, 3, 4}
	test: PlayTest
	PlayTest_init(&test, IDS)
	defer ShowTest_destroy(&test.show)
	playTestView(&test, {4, 3, 2, 1})
	shown, frames := 0, 0
	run :: proc(test: ^PlayTest, period: time.Duration) -> (shown, frames: int) {
		delays := [?]time.Duration{33, 40, 50, 70}
		began := test.now
		updates := test.updates
		last: time.Tick
		for time.tick_diff(began, test.now) < 10 * time.Second {
			for messageID, index in IDS {
				load := playTestLoad(test, messageID)
				if load.player.next == nil {
					playTestSend(test, messageID, delay = delays[index] * time.Millisecond)
				}
			}
			if playTestDraw(test) {
				frames += 1
				assert(
					frames == 1 || time.tick_diff(last, test.now) >= period,
					"expected a beat between two frames",
				)
				last = test.now
			}
			test.now = time.tick_add(test.now, time.Millisecond)
		}
		return test.updates - updates, frames
	}
	shown, frames = run(&test, PICTURE_PLAY_BEAT)
	testing.expectf(t, frames > 250 && frames <= 304, "%d frames in 10 s", frames)
	// 30.3 + 25 + 20 + 14.3 pictures a second, a few fewer where two of one fall into a beat.
	testing.expectf(t, shown > 850 && shown <= 900, "%d pictures in 10 s", shown)

	// Where drawing is slow, each of them once in the longer beat at most.
	test.state.pictures.drawing.slow = true
	shown, frames = run(&test, PICTURE_PLAY_SLOW_BEAT)
	testing.expectf(t, frames > 95 && frames <= 101, "%d slow frames in 10 s", frames)
	test.state.pictures.drawing.slow = false

	// Video draws the window at 30 a second: GIFs change with it and ask for nothing.
	test.video = true
	test.now = time.tick_add(test.now, time.Second)
	_ = playTestDraw(&test, drawing = true)
	own, withVideo := 0, 0
	for step in 0 ..< 3000 {
		for messageID in IDS {
			if playTestLoad(&test, messageID).player.next == nil {
				playTestSend(&test, messageID, delay = 50 * time.Millisecond)
			}
		}
		if step % 33 == 0 {
			withVideo += int(playTestDraw(&test, drawing = true))
		} else {
			own += int(playTestDraw(&test))
		}
		test.now = time.tick_add(test.now, time.Millisecond)
	}
	testing.expectf(t, own <= 2, "%d frames of their own beside video", own)
	testing.expectf(t, withVideo > 50, "%d frames with video's", withVideo)
}

// All of them together stay within their share of the processor, and those that need little are not
// slowed down by those that need much.
@(test)
testGIFsShareTheProcessor :: proc(t: ^testing.T) {
	ms :: time.Millisecond
	for test in ([]struct {
			costs, times, periods: []time.Duration,
		} {
			{{1 * ms}, {33 * ms}, {33 * ms}},
			{{130 * ms}, {33 * ms}, {260 * ms}},
			{{16 * ms}, {33 * ms}, {33 * ms}},
			{{20 * ms}, {33 * ms}, {40 * ms}},
			// Little ones keep their speed. The rest of the half goes to the others in equal parts.
			{{2 * ms, 130 * ms}, {40 * ms, 33 * ms}, {40 * ms, 288888888}},
			{
				{130 * ms, 130 * ms, 130 * ms, 130 * ms},
				{33 * ms, 33 * ms, 33 * ms, 1000 * ms},
				{1040 * ms, 1040 * ms, 1040 * ms, 1040 * ms},
			},
			{
				{130 * ms, 130 * ms, 130 * ms, 130 * ms},
				{33 * ms, 33 * ms, 33 * ms, 2000 * ms},
				{896551724, 896551724, 896551724, 2000 * ms},
			},
		}) {
		sum: f64
		for want, index in test.periods {
			got := picturePlayPeriod(test.costs, test.times, index)
			testing.expectf(
				t,
				abs(got - want) < time.Microsecond && got >= test.times[index],
				"%v, %v: expected %v, got %v",
				test.costs,
				test.times,
				want,
				got,
			)
			sum += f64(test.costs[index]) / f64(got)
		}
		testing.expectf(t, sum <= PICTURE_PLAY_PROCESSOR + 0.0001, "%v of a core", sum)
	}

	// Played: a picture that takes 130 ms is there four times in a second at most.
	test: PlayTest
	PlayTest_init(&test, {1})
	defer ShowTest_destroy(&test.show)
	playTestView(&test, {1})
	shown := 0
	for _ in 0 ..< 10_000 {
		if playTestLoad(&test, 1).player.next == nil {
			playTestSend(&test, 1, delay = 33 * ms, cost = 130 * ms)
		}
		shown += int(playTestDraw(&test))
		test.now = time.tick_add(test.now, ms)
	}
	testing.expectf(t, shown >= 37 && shown <= 39, "%d pictures in 10 s", shown)
}

// Frames that cost much make the beat longer, and it gets short again. A frame that something
// else asked for says nothing, nor does one in a call or one long after the one before it.
@(test)
testSlowDrawingSlowsGIFs :: proc(t: ^testing.T) {
	state := picturesTestState()
	defer State_deinit(&state)
	now := time.tick_now()
	processor := time.Second
	draw :: proc(
		state: ^State,
		count: int,
		cost: time.Duration,
		processor: ^time.Duration,
		now: ^time.Tick,
		forGIFs := true,
		inCall := false,
		pause := 40 * time.Millisecond,
	) -> bool {
		for _ in 0 ..< count {
			processor^ += cost
			now^ = time.tick_add(now^, pause)
			State_notePictureDrawn(state, forGIFs, processor^, inCall, now^)
		}
		return state.pictures.drawing.slow
	}
	SLOW :: 20 * time.Millisecond
	testing.expect(t, !draw(&state, 200, SLOW, &processor, &now, forGIFs = false))
	testing.expect(t, !draw(&state, 200, SLOW, &processor, &now, inCall = true))
	testing.expect(t, !draw(&state, 200, SLOW, &processor, &now, pause = 2 * time.Second))
	testing.expect(t, !draw(&state, 200, 7 * time.Millisecond, &processor, &now))
	testing.expect(t, draw(&state, 100, SLOW, &processor, &now), "expected the longer beat")
	testing.expect(t, draw(&state, 200, 6 * time.Millisecond, &processor, &now))
	testing.expect(t, !draw(&state, 200, 3 * time.Millisecond, &processor, &now))
	// Where the processor time is not known, nothing is concluded.
	for _ in 0 ..< 100 {
		State_notePictureDrawn(&state, true, 0, false, now)
	}
	testing.expect(t, !state.pictures.drawing.slow)
}

// Plays what level says for each picture. Returns how many changes there were on screen within a
// second at most, and whether it still plays.
playTestFlash :: proc(
	test: ^PlayTest,
	messageIDs: []int,
	delay: time.Duration,
	level: proc(step: int) -> u8,
) -> (
	changes: int,
	plays: bool,
) {
	times := make([dynamic]time.Tick, context.temp_allocator)
	shown := -1
	for step in 0 ..< 80 {
		for messageID in messageIDs {
			load := playTestLoad(test, messageID)
			if load.player == nil {
				return
			}
			playTestSend(test, messageID, level(step), delay)
		}
		_ = playTestDraw(test)
		if now := playTestLevel(test, messageIDs[0]); now != shown && now >= 0 {
			if shown >= 0 {
				append(&times, test.now)
			}
			shown = now
		}
		within := 0
		for changed in times {
			within += int(time.tick_diff(changed, test.now) < time.Second)
		}
		changes = max(changes, within)
		State_updatePlayingPictures(&test.state, true, test.now)
		test.now = time.tick_add(test.now, delay)
	}
	return changes, true
}

playTestBlackAndWhite :: proc(step: int) -> u8 {
	return step % 2 == 0 ? 0 : 255
}

// A GIF that changes between dark and bright stops before the fourth flash within a second, and
// plays on when the user wants that. Slow changes, small ones and small pictures do no harm.
@(test)
testFlashingGIFsStop :: proc(t: ^testing.T) {
	ms :: time.Millisecond
	Case :: struct {
		name:          string,
		width, height: u16,
		delay:         time.Duration,
		level:         proc(step: int) -> u8,
		plays:         bool,
	}
	for item in ([]Case {
			{"15 a second", 460, 320, 33 * ms, playTestBlackAndWhite, false},
			{"5 a second", 460, 320, 100 * ms, playTestBlackAndWhite, false},
			{"2.5 a second", 460, 320, 200 * ms, playTestBlackAndWhite, true},
			{"small", 140, 140, 50 * ms, playTestBlackAndWhite, true},
			{"just large enough", 150, 150, 50 * ms, playTestBlackAndWhite, false},
			{
				"a little darker",
				460,
				320,
				50 * ms,
				proc(step: int) -> u8 {return step % 2 == 0 ? 120 : 140},
				true,
			},
			{
				"both bright",
				460,
				320,
				50 * ms,
				proc(step: int) -> u8 {return step % 2 == 0 ? 232 : 255},
				true,
			},
			{
				"a lightning now and then",
				460,
				320,
				50 * ms,
				proc(step: int) -> u8 {return step % 20 == 1 || step % 20 == 3 ? 255 : 0},
				true,
			},
			{
				"in steps",
				460,
				320,
				33 * ms,
				proc(step: int) -> u8 {
					levels := [?]u8{0, 90, 160, 255, 160, 90}
					return levels[step % 6]
				},
				false,
			},
		}) {
		test: PlayTest
		PlayTest_init(&test, {1}, item.width, item.height)
		defer ShowTest_destroy(&test.show)
		playTestView(&test, {1})
		changes, plays := playTestFlash(&test, {1}, item.delay, item.level)
		testing.expectf(t, plays == item.plays, "%s: plays %v", item.name, plays)
		if plays {
			continue
		}
		// Three flashes are three there and three back.
		testing.expectf(
			t,
			changes <= (item.name == "in steps" ? 19 : 6),
			"%s: %d changes in a second",
			item.name,
			changes,
		)
		playTestExpectMotion(&test, 1, .Flashes)
		playTestView(&test, {1})
		playTestExpectPlaying(&test, {})
		// The label says what a click does.
		State_togglePicture(&test.state, picturesTestRef(1))
		playTestView(&test, {1})
		playTestExpectMotion(&test, 1, .Plays)
		_, plays = playTestFlash(&test, {1}, item.delay, item.level)
		testing.expectf(t, plays, "%s: expected the user's choice to stay", item.name)
		State_togglePicture(&test.state, picturesTestRef(1))
		playTestView(&test, {1})
		playTestExpectMotion(&test, 1, .Flashes)
	}
}

// The user's click lets a GIF play, not flash: they did not know yet that it does. And several
// small ones are together as large as a big one.
@(test)
testFlashesAreCountedTogether :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3}, 100, 100)
	defer ShowTest_destroy(&test.show)
	State_setPicturesPlay(&test.state, false)
	State_togglePicture(&test.state, picturesTestRef(1))
	playTestView(&test, {1})
	_, plays := playTestFlash(&test, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
	testing.expect(t, plays, "expected a small one to go on")
	State_togglePicture(&test.state, picturesTestRef(1))
	State_setPicturesPlay(&test.state, true)
	playTestLoad(&test, 1).choice = .None
	playTestView(&test, {3, 2, 1})
	playTestExpectPlaying(&test, {1, 2, 3})
	_, plays = playTestFlash(&test, {1, 2, 3}, 50 * time.Millisecond, playTestBlackAndWhite)
	testing.expect(t, !plays, "expected one of three to stop")
	flashing := 0
	for messageID in ([]int{1, 2, 3}) {
		flashing += int(playTestLoad(&test, messageID).still == .Flashes)
	}
	testing.expect_value(t, flashing, 1)
	for messageID in ([]int{1, 2, 3}) {
		load := playTestLoad(&test, messageID)
		load.still = .None
		picturesEndPlayer(&test.state.pictures, load)
	}

	other: PlayTest
	PlayTest_init(&other, {1})
	defer ShowTest_destroy(&other.show)
	State_setPicturesPlay(&other.state, false)
	State_togglePicture(&other.state, picturesTestRef(1))
	playTestView(&other, {1})
	_, plays = playTestFlash(&other, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
	testing.expect(t, !plays, "expected it stopped although it was clicked")
	playTestExpectMotion(&other, 1, .Flashes)
}

// What flashes too often by itself.
@(private = "file")
flashTestTooOften :: proc(
	flashes: ^PictureFlashes,
	pixels: []u8,
	width, height: int,
	drawn: [2]f32,
	now: time.Tick,
) -> f32 {
	screen: PictureScreenFlashes
	tooOften, _ := PictureFlashes_add(flashes, &screen, pixels, width, height, drawn, 0, now)
	return tooOften
}

// What the detector sees in a picture, drawn by paint for each picture (share is of its area).
@(test)
testFlashesInAPicture :: proc(t: ^testing.T) {
	W :: 320
	H :: 240
	RED :: [4]u8{255, 0, 0, 255}
	BLACK :: [4]u8{0, 0, 0, 255}
	WHITE :: [4]u8{255, 255, 255, 255}
	shiver :: proc(step: int, from, by: f32) -> [4]u8 {
		step := min(step, 20)
		light := from + by * f32(step + step % 2 * 3)
		value := u8(math.pow(light, 1 / 2.2) * 255)
		return {value, value, value, 255}
	}
	Case :: struct {
		name:  string,
		paint: proc(step, x, y: int) -> [4]u8,
		share: f32,
	}
	for item in ([]Case {
			{
				"left half",
				proc(step, x, y: int) -> [4]u8 {
					return x < W / 2 && step % 2 == 0 ? WHITE : BLACK
				},
				0.5,
			},
			{
				// The mean of the whole picture stays the same.
				"halves that change places",
				proc(step, x, y: int) -> [4]u8 {
					return (x < W / 2) == (step % 2 == 0) ? WHITE : BLACK
				},
				1,
			},
			{
				"red and black",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? RED : BLACK
				},
				1,
			},
			{
				// About as bright as each other.
				"red and green",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? RED : {0, 148, 0, 255}
				},
				1,
			},
			{
				"blue and green of the same brightness",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {0, 0, 255, 255} : {0, 78, 0, 255}
				},
				0,
			},
			{
				// Red is 77 % of the first and 81 % of the second. Each beside a green as bright.
				"a red that is not strong",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {255, 0, 149, 255} : {0, 155, 0, 255}
				},
				0,
			},
			{
				"a red that is just strong enough",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {255, 0, 134, 255} : {0, 153, 0, 255}
				},
				1,
			},
			{
				"nothing and the gray behind it",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {255, 0, 0, 0} : ui.TRANSCRIPT_PICTURE_BACKGROUND
				},
				0,
			},
			{
				"nothing and white",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {} : WHITE
				},
				1,
			},
			{
				// Something that moves across, as in most GIFs.
				"a white ball on black",
				proc(step, x, y: int) -> [4]u8 {
					off := [2]int{x - step * 8 % W, y - H / 2}
					return off.x * off.x + off.y * off.y < 1600 ? WHITE : BLACK
				},
				0,
			},
			{
				// The sender knows how a picture is looked at.
				"every other column",
				proc(step, x, y: int) -> [4]u8 {
					return x % 2 == 1 && step % 2 == 0 ? WHITE : BLACK
				},
				0.5,
			},
			{
				"a checkerboard that changes places",
				proc(step, x, y: int) -> [4]u8 {
					return (x / 4 + y / 4 + step) % 2 == 0 ? WHITE : BLACK
				},
				1,
			},
			{
				"the same of single pixels, where a fifth stand still",
				proc(step, x, y: int) -> [4]u8 {
					return x % 5 == 0 || (x + y + step) % 2 == 0 ? BLACK : WHITE
				},
				0.8,
			},
			{
				// A line of text with the next one below it, as fast as somebody can read it.
				"lines that scroll by a pixel",
				proc(step, x, y: int) -> [4]u8 {
					return (y + step) % 19 < 13 && x / 3 % 4 == 0 ? BLACK : WHITE
				},
				0,
			},
			{
				// Every pixel changes by an eighth of the brightest, but always the same way.
				"from black to white in eight pictures",
				proc(step, x, y: int) -> [4]u8 {
					value := u8(math.pow(f32(min(step, 8)) / 8, 1 / 2.2) * 255)
					return {value, value, value, 255}
				},
				0,
			},
			{
				// Down by an eighth, up by half of that, and so on: only the way down counts.
				"a fade to black that shivers",
				proc(step, x, y: int) -> [4]u8 {
					return step == 0 ? BLACK : shiver(step, 0.9, -0.03)
				},
				0,
			},
			{
				"a fade to white that shivers",
				proc(step, x, y: int) -> [4]u8 {
					return step == 0 ? WHITE : shiver(step, 0.1, 0.03)
				},
				0,
			},
		}) {
		flashes := new(PictureFlashes, context.temp_allocator)
		defer PictureFlashes_destroy(flashes)
		pixels := make([][4]u8, W * H, context.temp_allocator)
		now := time.tick_now()
		most: f32
		for step in 0 ..< 30 {
			for &pixel, index in pixels {
				pixel = item.paint(step, index % W, index / W)
			}
			bytes := slice.to_bytes(pixels)
			most = max(most, flashTestTooOften(flashes, bytes, W, H, {W, H}, now))
			now = time.tick_add(now, 50 * time.Millisecond)
		}
		share := most / (W * H)
		testing.expectf(
			t,
			abs(share - item.share) < 0.001,
			"%s: %v, expected %v",
			item.name,
			share,
			item.share,
		)
	}

	// Down to a single pixel, and one that is not drawn at all.
	for size in ([][2]int{{1, 1}, {1, 300}, {15, 3}, {17, 16}}) {
		for drawn in ([][2]f32{{300, 200}, {}}) {
			flashes := new(PictureFlashes, context.temp_allocator)
			defer PictureFlashes_destroy(flashes)
			pixels := make([]u8, size.x * size.y * 4, context.temp_allocator)
			now := time.tick_now()
			most: f32
			for step in 0 ..< 10 {
				slice.fill(pixels, playTestBlackAndWhite(step))
				most = max(most, flashTestTooOften(flashes, pixels, size.x, size.y, drawn, now))
				now = time.tick_add(now, 50 * time.Millisecond)
			}
			testing.expectf(t, abs(most - drawn.x * drawn.y) < 1, "%v: %v", size, most)
		}
	}
}

// Bars that flash beside bars that stand still. Lengths are in pixels, times in pictures.
@(private = "file")
FlashTestBars :: struct {
	flashing: int, // how wide the ones are that flash
	still:    int, // and the ones between them
	phases:   int, // the bars change one after the other, in so many groups
	hold:     int, // between two changes of a bar
	levels:   [2]u8,
	upright:  bool,
}

@(private = "file")
FlashTestBars_paint :: proc(bars: FlashTestBars, pixels: [][4]u8, width, step: int) {
	for &pixel, index in pixels {
		at := bars.upright ? index % width : index / width
		bar, inBar := math.divmod(at, bars.flashing + bars.still)
		level := bars.levels[0]
		if inBar < bars.flashing {
			phase := bar % bars.phases * bars.hold * 2 / bars.phases
			level = bars.levels[(step + phase) / bars.hold % 2]
		}
		pixel = {level, level, level, 255}
	}
}

// WCAG's words for each pixel, as plainly as it can be put: its changes one way and back by a tenth
// or more, the darker side under 0.8, more than six of them in the last second; and of those pixels
// the most in any field of this size, in square points. Gray only.
@(private = "file")
FlashTestReference :: struct {
	width, height: int,
	pixels:        []struct {
		from:    f64, // the brightest or darkest since the last change
		way:     f64, // that one was brighter (1) or darker (-1), or there was none
		changes: [dynamic; 40]f64, // when, in seconds
	},
}

@(private = "file")
FlashTestReference_add :: proc(
	reference: ^FlashTestReference,
	pixels: [][4]u8,
	drawn: [2]f64,
	seconds: f64,
	fields: [2][2]f64,
) -> (
	most: [2]f64,
) {
	width, height := reference.width, reference.height
	sums := make([]int, (width + 1) * (height + 1), context.temp_allocator)
	for &pixel, index in reference.pixels {
		byte := f64(pixels[index].r) / 255
		value := byte <= 0.04045 ? byte / 12.92 : math.pow((byte + 0.055) / 1.055, 2.4)
		change := value - pixel.from
		if seconds == 0 || change * pixel.way > 0 {
			pixel.from = value // the first, or further the same way
		} else if abs(change) >= 0.1 && min(value, pixel.from) < 0.8 {
			pixel.from = value
			pixel.way = math.sign(change)
			append(&pixel.changes, seconds)
		}
		inTheLastSecond := 0
		for at in pixel.changes {
			inTheLastSecond += int(seconds - at < 0.9999)
		}
		column, row := index % width + 1, index / width + 1
		stride := width + 1
		sums[row * stride + column] =
			int(inTheLastSecond > 6) +
			sums[(row - 1) * stride + column] +
			sums[row * stride + column - 1] -
			sums[(row - 1) * stride + column - 1]
	}
	for field, index in fields {
		across := min(width, int(field.x * f64(width) / drawn.x))
		down := min(height, int(field.y * f64(height) / drawn.y))
		count := 0
		for row in down ..= height {
			for column in across ..= width {
				below, above := row * (width + 1) + column, (row - down) * (width + 1) + column
				inField := sums[below] - sums[above] - sums[below - across] + sums[above - across]
				count = max(count, inField)
			}
		}
		most[index] = f64(count) * drawn.x * drawn.y / f64(width * height)
	}
	return
}

// Every pattern of bars that flashes by WCAG's words is found, at every size, whatever share of the
// picture it takes and however it is spread. And what does not flash by them is not.
@(test)
testFlashesAreWCAGs :: proc(t: ^testing.T) {
	BLACK_AND_WHITE :: [2]u8{0, 255}
	check :: proc(
		t: ^testing.T,
		bars: FlashTestBars,
		width, height: int,
		drawn: [2]f32,
		steps := 22,
	) -> (
		most, wanted: f32,
	) {
		flashes := new(PictureFlashes, context.temp_allocator)
		defer PictureFlashes_destroy(flashes)
		reference := FlashTestReference {
			width  = width,
			height = height,
		}
		reference.pixels = make(type_of(reference.pixels), width * height, context.temp_allocator)
		pixels := make([][4]u8, width * height, context.temp_allocator)
		start := time.tick_now()
		for step in 0 ..< steps {
			FlashTestBars_paint(bars, pixels, width, step)
			now := time.tick_add(start, time.Duration(step) * 50 * time.Millisecond)
			found := flashTestTooOften(
				flashes,
				slice.to_bytes(pixels),
				width,
				height,
				drawn,
				now,
			)
			// Never less than in a field, and never more than in one with two tiles more each way.
			tile := max(8, f64(drawn.x) / f64(width))
			real := FlashTestReference_add(
				&reference,
				pixels,
				{f64(drawn.x), f64(drawn.y)},
				f64(step) * 0.05,
				{{341, 256}, {341 + 2 * tile, 256 + 2 * tile}},
			)
			good := f64(found) >= real[0] * 0.999 && f64(found) <= real[1] * 1.001
			testing.expectf(t, good, "%v at %v, %d: %v, not %v", bars, drawn, step, found, real)
			most, wanted = max(most, found), max(wanted, f32(real[0]))
			if !good {
				return
			}
		}
		return
	}
	stopped, plays := 0, 0
	run :: proc(
		t: ^testing.T,
		stopped, plays: ^int,
		bars: FlashTestBars,
		width, height: int,
		drawn: [2]f32,
	) {
		_, wanted := check(t, bars, width, height, drawn)
		if wanted >= PICTURE_FLASH_AREA {
			stopped^ += 1
		} else {
			plays^ += 1
		}
		free_all(context.temp_allocator)
	}
	// As large as in the chat: bars that change places in every 32 pixels and keep their mean,
	// and some from black to a gray of a fifth.
	for bars in ([]FlashTestBars {
			{20, 12, 1, 1, BLACK_AND_WHITE, true},
			{10, 6, 2, 1, BLACK_AND_WHITE, true},
			{14, 18, 1, 1, {0, 0x7c}, true},
		}) {
		most, _ := check(t, bars, 460, 320, {460, 320}, 9)
		testing.expectf(t, most >= PICTURE_FLASH_AREA, "%v: %v", bars, most)
	}
	W :: 138
	H :: 96
	// From 5 to 100 % of the picture.
	for width in ([]int{1, 2, 4, 9, 20, 47}) {
		for share in ([]int{5, 15, 24, 30, 45, 62, 100}) {
			bars := FlashTestBars{width, width * (100 - share) / share, 1, 1, BLACK_AND_WHITE, true}
			run(t, &stopped, &plays, bars, W, H, {460, 320})
		}
	}
	// One after the other, and more slowly.
	for phases in 1 ..= 4 {
		for hold in 1 ..= 4 {
			for upright in ([]bool{false, true}) {
				bars := FlashTestBars{3, 4, phases, hold, BLACK_AND_WHITE, upright}
				run(t, &stopped, &plays, bars, W, H, {460, 320})
			}
		}
	}
	// From small to larger than a field, and as little apart as counts or a little less.
	for drawn in ([][2]f32{{140, 97}, {200, 139}, {341, 237}, {920, 640}, {1840, 1280}}) {
		for levels in ([][2]u8{{0, 255}, {0, 0x5a}, {0, 0x58}, {0xe7, 0xff}, {0xe8, 0xff}}) {
			run(t, &stopped, &plays, {5, 3, 2, 1, levels, true}, W, H, drawn)
		}
	}
	testing.expectf(t, stopped >= 30 && plays >= 30, "%d stopped, %d play", stopped, plays)
}

// What flashes in exactly one field is found whole, wherever that lies between the tiles.
@(test)
testFlashesInOneField :: proc(t: ^testing.T) {
	W :: 460
	H :: 320
	FIELD :: [2]int{341, 256}
	pixels := make([][4]u8, W * H, context.temp_allocator)
	for offset in ([][2]int{{0, 0}, {7, 0}, {0, 7}, {1, 3}, {15, 9}, {119, 64}}) {
		for top in ([]f32{0, 5, -3}) {
			flashes: PictureFlashes
			defer PictureFlashes_destroy(&flashes)
			screen: PictureScreenFlashes
			defer PictureScreenFlashes_destroy(&screen)
			start := time.tick_now()
			tooOften: f32
			back: PictureFlashTiles
			for step in 0 ..< 8 {
				for &pixel, index in pixels {
					at := [2]int{index % W, index / W} - offset
					inField := at.x >= 0 && at.y >= 0 && at.x < FIELD.x && at.y < FIELD.y
					level := u8(inField && step % 2 == 1 ? 255 : 0)
					pixel = {level, level, level, 255}
				}
				now := time.tick_add(start, time.Duration(step) * 50 * time.Millisecond)
				bytes := slice.to_bytes(pixels)
				tooOften, back = PictureFlashes_add(
					&flashes,
					&screen,
					bytes,
					W,
					H,
					{W, H},
					top,
					now,
				)
			}
			for area in ([]f32{tooOften, back.most}) {
				testing.expectf(t, abs(area - 341 * 256) < 1, "%v, %v: %v", offset, top, area)
			}
		}
	}
}

// ── The flashes of the window ────────────────────────────────────

// Three moments of enough pixels in a second, and no fourth. What was not shown for that does not
// count for the others.
@(test)
testFlashesOfTheWindow :: proc(t: ^testing.T) {
	screen: PictureScreenFlashes
	defer PictureScreenFlashes_destroy(&screen)
	start := time.tick_now()
	add :: proc(screen: ^PictureScreenFlashes, start: time.Tick, at: int, area: f32) -> bool {
		areas := [1]f32{area}
		back := PictureFlashTiles {
			columns = 1,
			rows    = 1,
			areas   = areas[:],
			most    = area,
		}
		now := time.tick_add(start, time.Duration(at) * time.Millisecond)
		return PictureScreenFlashes_add(screen, back, now)
	}
	for item in ([]struct {
			at:      int, // ms
			area:    f32,
			tooMany: bool,
		} {
			{0, PICTURE_FLASH_AREA, false},
			{100, PICTURE_FLASH_AREA - 1, false},
			// The same moment: then it is one.
			{132, 1, false},
			{140, PICTURE_FLASH_AREA - 1, false},
			{300, PICTURE_FLASH_AREA, false},
			{310, PICTURE_FLASH_AREA, false},
			{400, PICTURE_FLASH_AREA, true},
			{400, PICTURE_FLASH_AREA - 1, false},
			{410, 1, true},
			{999, PICTURE_FLASH_AREA, true},
			{1000, PICTURE_FLASH_AREA, false},
			{1050, PICTURE_FLASH_AREA, true},
			{1100, PICTURE_FLASH_AREA, false},
		}) {
		tooMany := add(&screen, start, item.at, item.area)
		testing.expectf(t, tooMany == item.tooMany, "%v: %v", item, tooMany)
	}

	// Two GIFs whose bright rows fill the height of a field, however the tiles lie: the last 193
	// of 200 rows of one, and six at the top of one below it.
	W :: 341
	for shift in 0 ..< 8 {
		flashes: [2]PictureFlashes
		defer for &one in flashes {
			PictureFlashes_destroy(&one)
		}
		both: PictureScreenFlashes
		defer PictureScreenFlashes_destroy(&both)
		for step in 0 ..< 3 {
			now := time.tick_add(start, time.Duration(step) * 100 * time.Millisecond)
			for &one, index in flashes {
				height := index == 0 ? 200 : 100
				pixels := make([][4]u8, W * height, context.temp_allocator)
				for &pixel, at in pixels {
					row := at / W
					inField := index == 0 ? row >= 7 : row < 6
					level := u8(inField && step == 1 ? 255 : 0)
					pixel = {level, level, level, 255}
				}
				_, back := PictureFlashes_add(
					&one,
					&both,
					slice.to_bytes(pixels),
					W,
					height,
					{W, f32(height)},
					f32(shift + (index == 0 ? 7 : 264)),
					now,
				)
				_ = PictureScreenFlashes_add(&both, back, now)
			}
		}
		area := both.moments[0].area
		testing.expectf(t, abs(area - W * (193 + 6)) < 1, "%d: %v", shift, area)
	}
}

// Whatever flashes in turn is counted together, however the pixels do it. What moves is not.
@(test)
testFlashesInTurn :: proc(t: ^testing.T) {
	W :: 460
	H :: 320
	Case :: struct {
		name:    string,
		beat:    [2]int, // from each picture to the next, in ms, in turn
		// Of the picture after so many: whether the pixel is bright.
		bright:  proc(step, x, y: int) -> bool,
		stopsAt: int, // the picture that would end the fourth flash, or -1
	}
	for item in ([]Case {
			{
				// Each half 2.9 times a second.
				"two halves",
				{80, 90},
				proc(step, x, y: int) -> bool {
					return (step + (x < W / 2 ? 1 : 0)) / 2 % 2 == 1
				},
				8,
			},
			{
				"three groups of columns",
				{60, 60},
				proc(step, x, y: int) -> bool {return (step + 2 - x % 3) / 3 % 2 == 1},
				10,
			},
			{
				// Each of them is less than a quarter, which is no flash.
				"five groups of columns",
				{40, 40},
				proc(step, x, y: int) -> bool {return (step + 4 - x % 5) / 5 % 2 == 1},
				-1,
			},
			{
				// As many pixels become darker as brighter, each less than a quarter.
				"two halves with columns in counterphase",
				{80, 90},
				proc(step, x, y: int) -> bool {
					other := (step + (x < W / 2 ? 1 : 0)) / 2 % 2 == 1
					return x % 4 == 0 ? other : x % 4 == 1 ? !other : false
				},
				8,
			},
			{
				// They become bright one after the other, each less than a quarter, and dark at
				// the same moment.
				"two halves that rise in two steps",
				{85, 85},
				proc(step, x, y: int) -> bool {
					phase := (step + (x < W / 2 ? 0 : 2)) % 4
					return x % 3 == 0 ? phase == 1 || phase == 2 : x % 3 == 1 ? phase == 2 : false
				},
				9,
			},
			{
				// After two flashes, 26 % go back on their change two pictures ago, half of them
				// up, and are the third. 18 % go back with them on the picture before, too few for
				// one, and can still be in the fourth with the next picture.
				"pixels beside a flash",
				{60, 60},
				proc(step, x, y: int) -> bool {
					share := (x + y * 37) % 100
					changes: int
					switch {
					case share < 26:
						changes = int(step >= 5) + int(step >= 7)
					case share < 44:
						changes = clamp(step - 4, 0, 4)
					case share < 56:
						changes = clamp(step - 6, 0, 2)
					case share < 86:
						return step == 1 || step == 3
					}
					return (changes + share) % 2 == 1
				},
				8,
			},
			{
				// A third of all pixels goes back with each picture, half of them up, on changes of
				// two to five pictures ago.
				"pixels that change when they like",
				{100, 100},
				proc(step, x, y: int) -> bool {
					chance := (x * 7919 + y * 104729) / 8
					every := 2 + chance % 4
					return (step + chance / 4 % (every * 2)) / every % 2 == 1
				},
				-1,
			},
		}) {
		flashes: PictureFlashes
		defer PictureFlashes_destroy(&flashes)
		screen: PictureScreenFlashes
		defer PictureScreenFlashes_destroy(&screen)
		pixels := make([][4]u8, W * H, context.temp_allocator)
		now := time.tick_now()
		stopsAt := -1
		for step in 0 ..< 40 {
			for &pixel, index in pixels {
				level := u8(item.bright(step, index % W, index / W) ? 255 : 0)
				pixel = {level, level, level, 255}
			}
			tooOften, back := PictureFlashes_add(
				&flashes,
				&screen,
				slice.to_bytes(pixels),
				W,
				H,
				{W, H},
				0,
				now,
			)
			testing.expectf(t, tooOften == 0, "%s: too often by itself", item.name)
			if PictureScreenFlashes_add(&screen, back, now) {
				stopsAt = step
				break
			}
			now = time.tick_add(now, time.Duration(item.beat[step % 2]) * time.Millisecond)
		}
		testing.expectf(t, stopsAt == item.stopsAt, "%s: stops at %d", item.name, stopsAt)
	}
}

// The same rule for GIFs made by chance, against its words put as plainly as can be.
@(test)
testFlashesOfTheWindowByChance :: proc(t: ^testing.T) {
	W :: 16
	H :: 12
	GROUPS :: 6
	Pixel :: struct {
		group:  int, // or none
		other:  bool, // it is bright while its group is dark
		bright: bool,
		// Its last change: when, in which picture, in which the one before that was, and whether
		// it ended a flash.
		at:     f64,
		last:   int,
		before: int,
		ended:  bool,
	}
	stopped := 0
	for _ in 0 ..< 400 {
		flashes: PictureFlashes
		defer PictureFlashes_destroy(&flashes)
		screen: PictureScreenFlashes
		defer PictureScreenFlashes_destroy(&screen)
		reference: [W * H]Pixel
		still, others := rand.float32(), rand.float32()
		groups := 1 + rand.int_max(GROUPS)
		for &pixel in reference {
			pixel.group = rand.float32() < still / 2 ? -1 : rand.int_max(groups)
			pixel.other = rand.float32() < others / 2
			pixel.at = -10
		}
		often := 0.1 + rand.float32() * 0.4
		bright: [GROUPS]bool
		flashed := make([dynamic]f64, context.temp_allocator)
		pixels: [W * H][4]u8
		start := time.tick_now()
		milliseconds := 0
		for step in 0 ..< 60 {
			for &group in bright {
				group ~= step > 0 && rand.float32() < often
			}
			seconds := f64(milliseconds) / 1000
			// By the way they go, and by the picture of the change before.
			ways: [2]int
			since: [60]int
			back: [W * H]bool
			for &pixel, index in reference {
				is := pixel.group >= 0 && bright[pixel.group] != pixel.other
				if step > 0 && is != pixel.bright {
					back[index] = seconds - pixel.at < 0.9999 && !pixel.ended
					if back[index] {
						ways[int(is)] += 1
						since[pixel.last] += 1
					}
					pixel.before, pixel.last, pixel.at = pixel.last, step, seconds
					pixel.ended = false
				}
				pixel.bright = is
				level := u8(is ? 255 : 0)
				pixels[index] = {level, level, level, 255}
			}
			most := max(ways[0], ways[1], slice.max(since[:]))
			// Drawn within one field.
			isFlash := f32(most) * 320 * 240 / (W * H) >= PICTURE_FLASH_AREA
			before := 0
			for at in flashed {
				before += int(seconds - at < 0.9999)
			}

			now := time.tick_add(start, time.Duration(milliseconds) * time.Millisecond)
			_, areas := PictureFlashes_add(
				&flashes,
				&screen,
				slice.to_bytes(pixels[:]),
				W,
				H,
				{320, 240},
				0,
				now,
			)
			stops := PictureScreenFlashes_add(&screen, areas, now)
			testing.expectf(
				t,
				stops == (isFlash && before >= 3),
				"%d: %v, although %d pixels went back after %d flashes",
				step,
				stops,
				most,
				before,
			)
			if stops {
				stopped += 1
				break
			}
			if isFlash {
				append(&flashed, seconds)
				// Those that made it, the first of these if as many did.
				for &pixel, index in reference {
					switch {
					case !back[index]:
					case ways[1] == most:
						pixel.ended = pixel.bright
					case ways[0] == most:
						pixel.ended = !pixel.bright
					case:
						newest := 0
						for count, picture in since {
							newest = count == most ? picture : newest
						}
						pixel.ended = pixel.before == newest
					}
				}
			}
			milliseconds += 34 + rand.int_max(120)
		}
	}
	testing.expectf(t, stopped > 100 && stopped < 390, "%d of 400 stopped", stopped)
}

// Several GIFs are counted together: four that flash three times each, one after the other. The one
// that would make the fourth flash stops, and so do the next ones.
@(test)
testGIFsFlashInTurn :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3, 4})
	defer ShowTest_destroy(&test.show)
	for messageID in 1 ..= 4 {
		playTestLoad(&test, messageID).top = f32(messageID) * 350
	}
	playTestView(&test, {4, 3, 2, 1})
	playTestExpectPlaying(&test, {1, 2, 3, 4})
	shown: [4]int
	flashes := 0
	for step in 0 ..< 26 {
		for messageID in 1 ..= 4 {
			if playTestLoad(&test, messageID).player != nil {
				own := step - (messageID - 1) * 6
				level := u8(own >= 1 && own <= 6 && own % 2 == 1 ? 255 : 0)
				playTestSend(&test, messageID, level, 40 * time.Millisecond)
			}
		}
		_ = playTestDraw(&test)
		for messageID in 1 ..= 4 {
			level := playTestLevel(&test, messageID)
			flashes += int(level < shown[messageID - 1])
			shown[messageID - 1] = level
		}
		State_updatePlayingPictures(&test.state, true, test.now)
		test.now = time.tick_add(test.now, 40 * time.Millisecond)
	}
	testing.expect_value(t, flashes, PICTURE_FLASHES_MAX)
	playTestExpectPlaying(&test, {1})
	for messageID in 2 ..= 4 {
		playTestExpectMotion(&test, messageID, .Flashes)
	}
}

// Two and two small GIFs in turn. Two of them are large enough together for a flash when they lie
// within ten degrees, and not when they do not.
@(test)
testSmallGIFsFlashInTurn :: proc(t: ^testing.T) {
	for item in ([]struct {
			tops:  [4]f32,
			plays: bool,
		} {
			{{-20, 110, 240, 370}, false},
			{{0, 130, 800, 930}, false},
			{{0, 800, 130, 930}, true},
			{{0, 280, 560, 840}, true},
		}) {
		test: PlayTest
		PlayTest_init(&test, {1, 2, 3, 4}, 120, 120)
		defer ShowTest_destroy(&test.show)
		for top, index in item.tops {
			playTestLoad(&test, index + 1).top = top
		}
		playTestView(&test, {4, 3, 2, 1})
		playing := 4
		for step in 0 ..< 40 {
			for messageID in 1 ..= 4 {
				if playTestLoad(&test, messageID).player != nil {
					level := u8((step + messageID / 3) / 2 % 2 * 255)
					playTestSend(&test, messageID, level, 85 * time.Millisecond)
				}
			}
			_ = playTestDraw(&test)
			State_updatePlayingPictures(&test.state, true, test.now)
			test.now = time.tick_add(test.now, 85 * time.Millisecond)
		}
		for messageID in 1 ..= 4 {
			playing -= int(playTestLoad(&test, messageID).still == .Flashes)
		}
		testing.expectf(t, (playing == 4) == item.plays, "%v: %d play", item.tops, playing)
	}
}

// One that flashed does not start again by itself: not when it was dropped from memory and is
// loaded again, and not from another message. The user can still play it.
@(test)
testAFlashingGIFIsRemembered :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3})
	defer ShowTest_destroy(&test.show)
	state := &test.state
	pictures := &state.pictures
	hash :: proc(test: ^PlayTest, messageID: int) -> ^common.AttachmentSHA256 {
		return &picturesTestEntry(&test.state, messageID).files[0].sha256
	}
	hash(&test, 2)^ = hash(&test, 1)^
	again :: proc(test: ^PlayTest) {
		for removed in ([]bool{true, false}) {
			for messageID in 1 ..= 3 {
				picturesTestEntry(&test.state, messageID).files[0].removed = removed
			}
			picturesTestPoll(&test.state)
			assert(!removed || len(test.state.pictures.loads) == 0)
		}
		showTestLoad(&test.show, {1, 2, 3})
		for _ in 0 ..< 4 {
			picturesTestPoll(&test.state)
			for len(test.jobs) > 0 {
				showTestAnswer(&test.show, real = {460, 320}, animated = true)
			}
		}
		playTestView(test, {3, 2, 1})
	}
	// The list is full of others.
	for number in 0 ..< PICTURES_FLASHING_MAX {
		other := common.AttachmentSHA256 {
			0 = 99,
			1 = u8(number),
			2 = u8(number / 256),
		}
		append(&pictures.flashing, other)
	}
	playTestView(&test, {1})
	_, plays := playTestFlash(&test, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
	testing.expect(t, !plays)
	testing.expect_value(t, len(pictures.flashing), PICTURES_FLASHING_MAX)
	testing.expect_value(t, pictures.flashing[0][1], 1)
	again(&test)
	playTestExpectMotion(&test, 1, .Flashes)
	playTestExpectMotion(&test, 2, .Flashes)
	playTestExpectPlaying(&test, {3})
	State_togglePicture(state, picturesTestRef(1))
	playTestView(&test, {3, 2, 1})
	playTestExpectPlaying(&test, {1, 3})
	_, plays = playTestFlash(&test, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
	testing.expect(t, plays, "expected the user's choice to stay")
	testing.expect_value(t, len(pictures.flashing), PICTURES_FLASHING_MAX)
	again(&test)
	playTestExpectPlaying(&test, {3})
	playTestExpectMotion(&test, 1, .Flashes)
}

// Of a large picture one pixel in each small square is followed, and nobody knows which: whatever a
// sender keeps still, the area is found as it is.
@(test)
testFlashesInALargePicture :: proc(t: ^testing.T) {
	W :: 1999
	H :: 1200
	flashes: [2]PictureFlashes
	defer for &one in flashes {
		PictureFlashes_destroy(&one)
	}
	pixels := make([][4]u8, W * H)
	defer delete(pixels)
	start := time.tick_now()
	most: [2]f32
	for step in 0 ..< 9 {
		for &pixel, index in pixels {
			// One pixel in each 2 x 2, whichever it is.
			at := [2]int{index % W, index / W}
			level := u8(at.x % 2 == 1 && at.y % 2 == 1 && step % 2 == 1 ? 255 : 0)
			pixel = {level, level, level, 255}
		}
		now := time.tick_add(start, time.Duration(step) * 50 * time.Millisecond)
		for &one, index in flashes {
			area := flashTestTooOften(&one, slice.to_bytes(pixels), W, H, {W, H}, now)
			most[index] = max(most[index], area)
		}
	}
	// A quarter of a field, and of the tiles around it.
	for area in most {
		testing.expectf(
			t,
			area > PICTURE_FLASH_AREA * 0.97 && area < PICTURE_FLASH_AREA * 1.2,
			"%v",
			area,
		)
	}
	testing.expect(t, flashes[0].columns * flashes[0].rows <= PICTURE_FLASH_PIXELS_MAX)
	different := false
	for group, index in flashes[0].pixels {
		different ||= group.indices != flashes[1].pixels[index].indices
	}
	testing.expect(t, different, "expected other pixels for another GIF")
}

// A decoder that fails leaves the GIF as it stands, and is not started again. A crash is the
// sender's doing, and a slow computer is not.
@(test)
testGIFsWhoseDecoderFails :: proc(t: ^testing.T) {
	for outcome in picturehost.Outcome {
		test: PlayTest
		PlayTest_init(&test, {1})
		defer ShowTest_destroy(&test.show)
		playTestView(&test, {1})
		playTestSend(&test, 1, 10)
		testing.expect(t, playTestDraw(&test))
		playTestSend(&test, 1, 20)
		load := playTestLoad(&test, 1)
		// .Shown without what belongs to it, as from a decoder in someone's hands.
		_ = playTestAnswer(&test, {id = load.player.id, outcome = outcome})
		testing.expectf(t, load.player == nil, "%v: expected its player ended", outcome)
		testing.expect_value(t, len(test.cancelled), 1)
		testing.expect_value(t, playTestLevel(&test, 1), 10)
		showTestExpectRow(&test.show, 1, .Shown)
		testing.expect_value(t, len(test.state.pictures.strikes), outcome == .Crashed ? 1 : 0)
		playTestView(&test, {1})
		again := outcome == .Cancelled || outcome == .Unavailable
		testing.expect_value(t, load.player != nil, again)
		playTestExpectMotion(&test, 1, again ? .Plays : .None)
		State_togglePicture(&test.state, load.ref)
		playTestExpectMotion(&test, 1, again ? .Stands : .None)
	}

	// One picture with one thing wrong, which the host should have refused.
	for wrong in 0 ..< 8 {
		test: PlayTest
		PlayTest_init(&test, {1}, 40, 30)
		defer ShowTest_destroy(&test.show)
		playTestView(&test, {1})
		load := playTestLoad(&test, 1)
		result := picturehost.Result {
			id      = load.player.id,
			outcome = .Shown,
			width   = load.surface.width,
			height  = load.surface.height,
			delayMS = picture.ANIMATION_BEAT_MS,
		}
		// Smaller with as many pixels as it says: SDL would read past them.
		switch wrong {
		case 1:
			result.width -= 1
		case 2:
			result.height -= 1
		case 3:
			result.width, result.height = result.height, result.width
		}
		bytes := result.width * result.height * 4
		switch wrong {
		case 4:
			result.delayMS -= 1
		case 5:
			result.width -= 1
		case 6:
			result.height += 1
		case 7:
			bytes -= 4
		}
		result.pixels = make([]u8, bytes)
		_ = playTestAnswer(&test, result)
		testing.expectf(t, (load.player != nil) == (wrong == 0), "wrong: %d", wrong)
	}

	// A second one that nobody has asked for.
	{
		test: PlayTest
		PlayTest_init(&test, {1})
		defer ShowTest_destroy(&test.show)
		playTestView(&test, {1})
		playTestSend(&test, 1, 10)
		testing.expect(t, playTestLoad(&test, 1).player != nil)
		playTestSend(&test, 1, 20)
		testing.expect(t, playTestLoad(&test, 1).player == nil, "expected it ended")
		playTestExpectMotion(&test, 1, .None)
	}

	test: PlayTest
	PlayTest_init(&test, {1})
	defer ShowTest_destroy(&test.show)
	playTestView(&test, {1})
	playTestSend(&test, 1)
	test.refuses = true
	testing.expect(t, playTestDraw(&test))
	playTestExpectMotion(&test, 1, .None)
	testing.expect(t, playTestLoad(&test, 1).player == nil)
}
