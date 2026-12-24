package client

import "core:fmt"
import "core:math"
import "core:slice"
import "core:testing"
import "core:time"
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

// What the detector sees in a picture, drawn by paint for each picture (share is of its area).
@(test)
testFlashesInAPicture :: proc(t: ^testing.T) {
	W :: 320
	H :: 240
	RED :: [4]u8{255, 0, 0, 255}
	BLACK :: [4]u8{0, 0, 0, 255}
	WHITE :: [4]u8{255, 255, 255, 255}
	// Lines of text, or what looks like it from a cell's distance: a quarter of 13 rows in 19.
	text :: proc(x, y: int) -> [4]u8 {
		LINE :: 19
		letter := (x / 3 * 7919 + y / LINE * 104729) >> 3
		return y % LINE < 13 && letter & 3 == 1 ? BLACK : WHITE
	}
	noise :: proc(step, x, y: int) -> [4]u8 {
		number := u32(step * W * H + y * W + x)
		for shift in ([?]u32{16, 13, 16}) {
			number = (number ~ number >> shift) * 0x85ebca6b
		}
		return number >> 31 == 1 ? WHITE : BLACK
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
					return x < W / 2 && step % 2 == 0 ? {255, 255, 255, 255} : {0, 0, 0, 255}
				},
				0.5,
			},
			{
				// The mean of the whole picture stays the same.
				"halves that change places",
				proc(step, x, y: int) -> [4]u8 {
					return (x < W / 2) == (step % 2 == 0) ? {255, 255, 255, 255} : {0, 0, 0, 255}
				},
				1,
			},
			{
				"red and black",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? RED : {0, 0, 0, 255}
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
				"nothing and the gray behind it",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {255, 0, 0, 0} : ui.TRANSCRIPT_PICTURE_BACKGROUND
				},
				0,
			},
			{
				"nothing and white",
				proc(step, x, y: int) -> [4]u8 {
					return step % 2 == 0 ? {0, 0, 0, 0} : {255, 255, 255, 255}
				},
				1,
			},
			{
				// Something that moves across, as in most GIFs.
				"a white ball on black",
				proc(step, x, y: int) -> [4]u8 {
					off := [2]int{x - step * 8 % W, y - H / 2}
					inside := off.x * off.x + off.y * off.y < 1600
					return inside ? {255, 255, 255, 255} : {0, 0, 0, 255}
				},
				0,
			},
			{
				// The sender knows how a picture is looked at.
				"every other column",
				proc(step, x, y: int) -> [4]u8 {
					return x % 2 == 1 && step % 2 == 0 ? WHITE : BLACK
				},
				1,
			},
			{
				// Finer than a cell, whose mean stays the same.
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
				1,
			},
			{
				// WCAG leaves out what is as fine and as balanced as this.
				"noise",
				noise,
				0,
			},
			{
				"text that scrolls by 3 pixels",
				proc(step, x, y: int) -> [4]u8 {
					return text(x, y + step * 3)
				},
				0,
			},
			{
				"text that scrolls by 9 pixels",
				proc(step, x, y: int) -> [4]u8 {
					return text(x, y + step * 9)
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
		}) {
		flashes := new(PictureFlashes, context.temp_allocator)
		defer PictureFlashes_destroy(flashes)
		pixels := make([][4]u8, W * H, context.temp_allocator)
		now := time.tick_now()
		most: f32
		for step in 0 ..< 40 {
			for &pixel, index in pixels {
				pixel = item.paint(step, index % W, index / W)
			}
			bytes := slice.to_bytes(pixels)
			most = max(most, PictureFlashes_add(flashes, bytes, W, H, {W, H}, now))
			now = time.tick_add(now, 50 * time.Millisecond)
		}
		testing.expectf(t, most == item.share, "%s: %v, expected %v", item.name, most, item.share)
	}

	// Pictures of fewer pixels than there are cells, down to a single one.
	for size in ([][2]int{{1, 1}, {1, 300}, {15, 3}, {33, 32}}) {
		flashes := new(PictureFlashes, context.temp_allocator)
		defer PictureFlashes_destroy(flashes)
		pixels := make([]u8, size.x * size.y * 4, context.temp_allocator)
		now := time.tick_now()
		most: f32
		for step in 0 ..< 40 {
			slice.fill(pixels, playTestBlackAndWhite(step))
			most = max(most, PictureFlashes_add(flashes, pixels, size.x, size.y, {460, 320}, now))
			now = time.tick_add(now, 50 * time.Millisecond)
		}
		testing.expectf(t, most == 1, "%v: %v", size, most)
	}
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
