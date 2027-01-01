package client

import "core:fmt"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import "../common"
import "flash"
import "picture"
import "picturehost"

// GIFs that play (#142, picture_play.odin) and the ones that flash (client/flash), with the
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
PlayTest_init :: proc(
	test: ^PlayTest,
	messageIDs: []int,
	width: u16 = 460,
	height: u16 = 320,
	scale: f32 = 1,
) {
	ShowTest_init(&test.show)
	test.state.pictures.scale = scale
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
	squares := 0, // of so many pixels each way, every other one of 255 - level
) {
	load := playTestLoad(test, messageID)
	surface := surface.? or_else playTestSurface(test, messageID)
	pixels := make([]u8, surface.width * surface.height * 4)
	all := slice.reinterpret([][4]u8, pixels)
	slice.fill(all, [4]u8{level, level, level, 255})
	for &pixel, at in all {
		x, y := at % surface.width, at / surface.width
		if squares > 0 && (x / squares + y / squares) % 2 == 1 {
			pixel.rgb = 255 - level
		}
	}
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
	// Counting flashes is not drawing.
	for _ in 0 ..< 200 {
		processor += SLOW
		now = time.tick_add(now, 40 * time.Millisecond)
		state.pictures.drawing.counted += SLOW - time.Millisecond
		State_notePictureDrawn(&state, true, processor, false, now)
	}
	testing.expect(t, !state.pictures.drawing.slow, "expected the count left out")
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
			// Not while it stands still with the one before.
			if load.player.next == nil {
				playTestSend(test, messageID, level(step), delay)
			}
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
			{"2 a second", 460, 320, 250 * ms, playTestBlackAndWhite, true},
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

// Several GIFs are counted together: four, each a little more than a quarter of a field, that flash
// three times each, one after the other. The one that would make the fourth flash stops, and so do
// the next ones, wherever they are in the window.
@(test)
testGIFsFlashInTurn :: proc(t: ^testing.T) {
	test: PlayTest
	PlayTest_init(&test, {1, 2, 3, 4}, 150, 150)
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
	testing.expect_value(t, flashes, flash.FLASHES_MAX)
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

// A quarter of a field is 21,824 square points, not pixels: on a display with a scale of 2 a GIF is
// no larger for whoever looks at it. These two are drawn 460 wide, and 46 and 69 high,
// of which a field has 341.
@(test)
testFlashesAreCountedInPoints :: proc(t: ^testing.T) {
	for item in ([]struct {
			height: u16,
			plays:  bool,
		}{{200, true}, {300, false}}) {
		for scale in ([]f32{1, 2}) {
			test: PlayTest
			PlayTest_init(&test, {1}, 2000, item.height, scale)
			defer ShowTest_destroy(&test.show)
			playTestView(&test, {1})
			testing.expect_value(t, playTestLoad(&test, 1).surface.width, int(460 * scale))
			_, plays := playTestFlash(&test, {1}, 50 * time.Millisecond, playTestBlackAndWhite)
			testing.expectf(t, plays == item.plays, "%v at %v: %v", item, scale, plays)
		}
	}
}

// The worker's thread, as far as the window knows. The test answers for it.
@(private = "file")
PlayTestCounter :: struct {
	thread: thread.Thread,
	worker: ^PictureFlashWorker,
}

@(private = "file")
PlayTestCounter_init :: proc(counter: ^PlayTestCounter, test: ^PlayTest) {
	counter.worker = PictureFlashWorker_create(nil, nil, threaded = false)
	counter.worker.thread = &counter.thread
	test.state.pictures.counting.worker = counter.worker
}

@(private = "file")
PlayTestCounter_answer :: proc(counter: ^PlayTestCounter, took: time.Duration = 0) {
	assert(counter.worker.turn == .Thread, "expected pictures to count")
	PictureFlashWorker_count(counter.worker)
	for &one in counter.worker.batch {
		one.took = took
	}
	counter.worker.turn = .Counted
}

// A picture is not shown before it was counted, however long that takes and whatever else makes the
// window draw. What the GIF misses meanwhile is not caught up.
@(test)
testPicturesWaitForTheirCount :: proc(t: ^testing.T) {
	ms :: time.Millisecond
	test: PlayTest
	PlayTest_init(&test, {1, 2})
	defer ShowTest_destroy(&test.show)
	counter: PlayTestCounter
	PlayTestCounter_init(&counter, &test)
	defer counter.worker.thread = nil // before the state goes
	playTestView(&test, {1})
	before := playTestLevel(&test, 1)

	playTestSend(&test, 1, 10, 100 * ms)
	testing.expect(t, !playTestDraw(&test), "expected nothing new before it was counted")
	testing.expect_value(t, len(test.asked), 1) // the next one is decoded meanwhile
	playTestSend(&test, 1, 20, 100 * ms)
	for _ in 0 ..< 10 {
		testing.expect_value(t, playTestWait(&test), -1)
		testing.expect(t, !playTestDraw(&test) && !playTestDraw(&test, drawing = true))
		testing.expect_value(t, playTestLevel(&test, 1), before)
		testing.expect_value(t, len(counter.worker.batch), 1)
		test.now = time.tick_add(test.now, 50 * ms)
	}
	PlayTestCounter_answer(&counter, took = 200 * ms)
	testing.expect_value(t, playTestWait(&test), 0)
	testing.expect(t, playTestDraw(&test))
	testing.expect_value(t, playTestLevel(&test, 1), 10)
	testing.expect_value(t, counter.worker.shown.? or_else {}, test.now)
	testing.expect_value(t, playTestWait(&test), 100 * ms)

	// What the count took is part of what the GIF may use of the processor, a mean of four.
	player := playTestLoad(&test, 1).player
	testing.expect_value(t, player.counting, 50 * ms)
	testing.expect_value(t, test.state.pictures.drawing.counted, 200 * ms)
	test.now = time.tick_add(test.now, 100 * ms)
	testing.expect(t, !playTestDraw(&test))
	testing.expect_value(t, time.tick_diff(test.now, player.due), 102 * ms)

	// One that is paused meanwhile shows it all the same: it counts as shown.
	State_togglePicture(&test.state, picturesTestRef(1))
	playTestView(&test, {1})
	testing.expect(t, player.paused)
	PlayTestCounter_answer(&counter)
	testing.expect(t, playTestDraw(&test))
	testing.expect_value(t, playTestLevel(&test, 1), 20)
	testing.expect_value(t, playTestWait(&test), -1)

	// And of one that is gone nothing is left.
	playTestView(&test, {2, 1})
	playTestSend(&test, 2)
	test.now = time.tick_add(test.now, PICTURE_PLAY_BEAT)
	testing.expect(t, !playTestDraw(&test))
	id := playTestLoad(&test, 2).player.id
	picturesTestEntry(&test.state, 2).files[0].removed = true
	State_pollPictures(&test.state, test.now)
	testing.expect(t, playTestLoad(&test, 2) == nil)
	testing.expect(t, slice.contains(counter.worker.ended[:], id))
	PlayTestCounter_answer(&counter)
	testing.expect(t, !playTestDraw(&test))
	testing.expect_value(t, len(counter.worker.batch), 0)
	testing.expect_value(t, counter.worker.turn, PictureFlashTurn.Window)
}

// When the window draws anyway, the pictures that are due are counted for one of its next frames:
// with video for the next frame of that, and otherwise at the latest when the beat is over.
@(test)
testCountedPicturesShareAFrame :: proc(t: ^testing.T) {
	ms :: time.Millisecond
	test: PlayTest
	PlayTest_init(&test, {1})
	defer ShowTest_destroy(&test.show)
	counter: PlayTestCounter
	PlayTestCounter_init(&counter, &test)
	defer counter.worker.thread = nil
	playTestView(&test, {1})
	test.video = true
	for step in 0 ..< 10 {
		// Each frame of the video shows the picture that was counted since the one before.
		playTestSend(&test, 1, u8(step), 33 * ms)
		testing.expect_value(t, playTestDraw(&test, drawing = true), step > 0)
		testing.expect_value(t, playTestLevel(&test, 1), step - 1)
		testing.expect_value(t, playTestWait(&test), -1)
		test.now = time.tick_add(test.now, 5 * ms)
		PlayTestCounter_answer(&counter)
		testing.expect_value(t, playTestWait(&test), 2 * PICTURE_PLAY_BEAT - 5 * ms)
		testing.expect(t, !playTestDraw(&test))
		test.now = time.tick_add(test.now, 28 * ms)
	}
	// The video has stopped.
	test.now = time.tick_add(test.now, PICTURE_PLAY_BEAT)
	testing.expect(t, playTestDraw(&test))
	test.video = false

	// A frame shortly after the one before asks for nothing, and one a little later has it counted
	// before the beat is over.
	playTestSend(&test, 1, 100, 33 * ms)
	test.now = time.tick_add(test.now, 100 * ms)
	testing.expect(t, !playTestDraw(&test))
	PlayTestCounter_answer(&counter)
	testing.expect(t, playTestDraw(&test))
	playTestSend(&test, 1, 101, 33 * ms)
	playTestLoad(&test, 1).player.due = test.now
	test.now = time.tick_add(test.now, PICTURE_PLAY_GAP - ms)
	testing.expect(t, !playTestDraw(&test, drawing = true))
	testing.expect_value(t, len(counter.worker.batch), 0)
	test.now = time.tick_add(test.now, ms)
	testing.expect(t, !playTestDraw(&test, drawing = true))
	PlayTestCounter_answer(&counter)
	testing.expect_value(t, playTestWait(&test), PICTURE_PLAY_BEAT - PICTURE_PLAY_GAP)
	testing.expect(t, !playTestDraw(&test))
	testing.expect(t, playTestDraw(&test, drawing = true))
	testing.expect_value(t, playTestLevel(&test, 1), 101)
}

// The thread itself: it wakes the window for each batch, a GIF that flashes stops as early as
// without it, one the user lets flash goes on, and it ends in the middle of its work.
@(test)
testFlashesAreCountedOnAThread :: proc(t: ^testing.T) {
	woken: int
	for lets in ([]bool{false, true}) {
		test: PlayTest
		PlayTest_init(&test, {1, 2})
		defer ShowTest_destroy(&test.show)
		test.state.pictures.counting.onThisSide = false
		test.state.networkWake = proc(data: rawptr) {
			sync.atomic_add((^int)(data), 1)
		}
		test.state.networkWakeData = &woken
		sync.atomic_store(&woken, 0)
		playTestLoad(&test, 1).mayFlash = lets
		playTestView(&test, {2, 1})
		counting := &test.state.pictures.counting
		shown := 0
		for step in 0 ..< 12 {
			for messageID in 1 ..= 2 {
				if load := playTestLoad(&test, messageID); load.player != nil {
					level := messageID == 1 ? playTestBlackAndWhite(step) : u8(100)
					playTestSend(&test, messageID, level, 100 * time.Millisecond)
				}
			}
			// The thread may have answered before this returns, and then it is shown already.
			isShown := playTestDraw(&test)
			assert(
				counting.asked != isShown && counting.worker.thread != nil,
				"expected the count asked for and its thread running",
			)
			if step == 11 {
				break // the state goes while it counts
			}
			began := time.tick_now()
			for !isShown && !PictureFlashWorker_counted(counting.worker) {
				assert(time.tick_since(began) < time.Minute, "expected an answer")
				time.sleep(time.Millisecond)
			}
			shown += int(isShown || playTestDraw(&test))
			State_updatePlayingPictures(&test.state, true, test.now)
			test.now = time.tick_add(test.now, 100 * time.Millisecond)
		}
		testing.expect_value(t, shown, 11)
		testing.expect(t, sync.atomic_load(&woken) >= 10)
		playTestExpectMotion(&test, 1, lets ? .Plays : .Flashes)
		playTestExpectMotion(&test, 2, .Plays)
	}
}

// A second's pictures are megabytes, which nobody needs when nothing plays any more.
@(test)
testTheThreadForgetsWhatEnded :: proc(t: ^testing.T) {
	worker := PictureFlashWorker_create(nil, nil)
	defer PictureFlashWorker_destroy(worker)
	wait :: proc(worker: ^PictureFlashWorker, done: proc(worker: ^PictureFlashWorker) -> bool) {
		began := time.tick_now()
		for !done(worker) {
			assert(time.tick_since(began) < time.Minute, "expected the thread to be done")
			time.sleep(time.Millisecond)
		}
	}
	pixels := make([]u8, 20 * 20 * 4)
	append(
		&worker.batch,
		PictureToCount{id = 1, pixels = pixels, width = 20, height = 20, drawn = {20, 20}},
	)
	PictureFlashWorker_ask(worker, time.tick_add(time.tick_now(), -2 * flash.TIME))
	wait(worker, PictureFlashWorker_counted)
	testing.expect_value(t, len(worker.window.gifs), 1)
	PictureFlashWorker_shown(worker, worker.asked)
	PictureFlashWorker_forget(worker, 1)
	wait(worker, proc(worker: ^PictureFlashWorker) -> bool {
		sync.guard(&worker.mutex)
		return len(worker.ended) == 0
	})
	// It ends only after it has done what it was asked for.
	{
		sync.guard(&worker.mutex)
		worker.stopping = true
		sync.cond_signal(&worker.cond)
	}
	thread.join(worker.thread)
	testing.expect_value(t, len(worker.window.gifs), 0)
}

// The same where the computer had no thread to give: the next batch finds it ended.
@(test)
testWhatEndedIsForgottenWithoutAThread :: proc(t: ^testing.T) {
	worker := PictureFlashWorker_create(nil, nil, threaded = false)
	defer PictureFlashWorker_destroy(worker)
	now := time.tick_now()
	for id in 1 ..= 2 {
		append(
			&worker.batch,
			PictureToCount {
				id = picturehost.JobID(id),
				pixels = make([]u8, 20 * 20 * 4),
				width = 20,
				height = 20,
				drawn = {20, 20},
			},
		)
	}
	PictureFlashWorker_ask(worker, now)
	PictureFlashWorker_shown(worker, now)
	PictureFlashWorker_forget(worker, 1)
	testing.expect_value(t, len(worker.window.gifs), 2)
	PictureFlashWorker_ask(worker, time.tick_add(now, 2 * flash.TIME))
	testing.expect_value(t, len(worker.window.gifs), 1)
	testing.expect_value(t, worker.window.gifs[0].id, 2)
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
			assert(
				!removed || len(test.state.pictures.loads) == 0,
				"expected the loads gone with their files",
			)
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

	// A thousand others do not make it forget one.
	own := hash(&test, 3)
	for number in 0 ..< 1000 {
		own^ = {
			0 = 98,
			1 = u8(number),
			2 = u8(number / 256),
		}
		State_pictureNoteFlashing(state, picturesTestRef(3))
	}
	testing.expect(t, State_pictureIsKnownToFlash(state, picturesTestRef(1)))
	testing.expect(t, State_pictureIsKnownToFlash(state, picturesTestRef(3)))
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

	// Not after a long time of playing well: then it starts again, but only once.
	for second in ([]time.Duration{0, 2 * PICTURE_PLAYED_WELL}) {
		test: PlayTest
		PlayTest_init(&test, {1})
		defer ShowTest_destroy(&test.show)
		for played, turn in ([]time.Duration{PICTURE_PLAYED_WELL, second}) {
			playTestView(&test, {1})
			playTestExpectPlaying(&test, {1})
			playTestSend(&test, 1, 10)
			_ = playTestDraw(&test)
			test.now = time.tick_add(test.now, played)
			playTestSend(&test, 1, 20)
			_ = playTestAnswer(&test, {id = playTestLoad(&test, 1).player.id, outcome = .Crashed})
			testing.expect_value(t, len(test.state.pictures.strikes), turn)
			playTestExpectMotion(&test, 1, turn == 0 ? .Plays : .None)
		}
		playTestView(&test, {1})
		playTestExpectPlaying(&test, {})
	}
	// A moment sooner is too soon, also for one that took long to begin.
	{
		test: PlayTest
		PlayTest_init(&test, {1})
		defer ShowTest_destroy(&test.show)
		playTestView(&test, {1})
		test.now = time.tick_add(test.now, PICTURE_PLAYED_WELL)
		playTestSend(&test, 1, 10)
		test.now = time.tick_add(test.now, PICTURE_PLAYED_WELL - 1)
		_ = playTestAnswer(&test, {id = playTestLoad(&test, 1).player.id, outcome = .Crashed})
		testing.expect_value(t, len(test.state.pictures.strikes), 1)
		playTestExpectMotion(&test, 1, .None)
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
