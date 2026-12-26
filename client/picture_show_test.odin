package client

import "../common"
import "core:fmt"
import "core:math"
import "core:mem"
import "core:slice"
import "core:strings"
import "core:testing"
import "core:time"
import "picture"
import "picturehost"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// Decoded pictures (#142, picture_show.odin) and their rows (view_pictures.odin,
// ui/transcript_picture.odin). The decoder here is a list: the tests see what it was asked, and
// answer for it. What keeps the pixels counts what it holds.

@(private = "file")
SERVER_ID :: 1420 // as in pictures_test.odin
@(private = "file")
PEER :: 51
@(private = "file")
ROOM :: 7
@(private = "file")
SENDER :: 60

ShowTest :: struct {
	state:      State,
	lastID:     picturehost.JobID,
	jobs:       [dynamic]ShowTestJob, // not answered yet
	cancelled:  [dynamic]picturehost.JobID,
	results:    [dynamic]picturehost.Result,
	surfaces:   map[rawptr][2]int,
	made:       int,
	refuses:    bool, // the graphics driver has no room
	asked:      [dynamic]picturehost.JobID, // for a GIF's next picture
	updates:    int,
	levels:     map[rawptr]u8, // the first byte that a surface was updated with
}

ShowTestJob :: struct {
	id:  picturehost.JobID,
	job: picturehost.Job,
}

// A room whose pictures load by themselves, in a state that must not move from now on.
ShowTest_init :: proc(test: ^ShowTest) {
	test.state = picturesTestState()
	test.state.pictures.decoder = {
		data = test,
		submit = proc(data: rawptr, job: picturehost.Job) -> picturehost.JobID {
			test := (^ShowTest)(data)
			test.lastID += 1
			append(&test.jobs, ShowTestJob{test.lastID, job})
			return test.lastID
		},
		next = proc(data: rawptr, id: picturehost.JobID) {
			append(&(^ShowTest)(data).asked, id)
		},
		cancel = proc(data: rawptr, id: picturehost.JobID) {
			append(&(^ShowTest)(data).cancelled, id)
		},
		take = proc(data: rawptr) -> (result: picturehost.Result, ok: bool) {
			return pop_front_safe(&(^ShowTest)(data).results)
		},
	}
	State_usePictureSurfaces(&test.state, showTestSurfaces(test))
	test.state.pictures.counting.onThisSide = true
}

@(private = "file")
showTestSurfaces :: proc(test: ^ShowTest) -> PictureSurfaces {
	return {
		data = test,
		create = proc(data: rawptr, pixels: []u8, width, height: int) -> rawptr {
			test := (^ShowTest)(data)
			if test.refuses {
				return nil
			}
			test.made += 1
			handle := rawptr(uintptr(test.made))
			test.surfaces[handle] = {width, height}
			return handle
		},
		update = proc(
			data: rawptr,
			handle: rawptr,
			pixels: []u8,
			width, height: int,
		) -> bool {
			test := (^ShowTest)(data)
			if test.refuses {
				return false
			}
			assert(test.surfaces[handle] == {width, height}, "expected the surface's size")
			assert(len(pixels) == width * height * 4, "expected all of its pixels")
			test.updates += 1
			test.levels[handle] = pixels[0]
			return true
		},
		destroy = proc(data: rawptr, handle: rawptr) {
			test := (^ShowTest)(data)
			assert(handle in test.surfaces, "expected each surface freed once")
			delete_key(&test.surfaces, handle)
		},
	}
}

ShowTest_destroy :: proc(test: ^ShowTest) {
	State_deinit(&test.state)
	assert(len(test.surfaces) == 0, "expected no surface left")
	for result in test.results {
		delete(result.pixels)
	}
	delete(test.results)
	delete(test.jobs)
	delete(test.cancelled)
	delete(test.surfaces)
	delete(test.levels)
	delete(test.asked)
}

// A message from SENDER with one picture, whose size it states.
showTestMessage :: proc(
	test: ^ShowTest,
	messageID: int,
	width: u16 = 0,
	height: u16 = 0,
	sender := SENDER,
) {
	picturesTestMessage(&test.state, messageID, {100})
	message := picturesTestEntry(&test.state, messageID)
	message.senderId = sender
	message.files[0].width = width
	message.files[0].height = height
}

// Brings the pictures into view and into memory. Nothing is decoded yet.
showTestLoad :: proc(test: ^ShowTest, messageIDs: []int) {
	surfaces := test.state.pictures.surfaces
	test.state.pictures.surfaces = {}
	defer test.state.pictures.surfaces = surfaces
	picturesTestView(&test.state, messageIDs)
	for _ in messageIDs {
		picturesTestPoll(&test.state)
		for messageID in messageIDs {
			if picturesTestStatus(&test.state, messageID) == "Loading" {
				picturesTestAnswer(&test.state, messageID)
			}
		}
	}
	for messageID in messageIDs {
		status := picturesTestStatus(&test.state, messageID)
		assert(status == "Loaded", fmt.tprintf("expected %d loaded, got %s", messageID, status))
	}
}

// The message that a waiting job decodes, found by its file: 0 when that picture is gone.
@(private = "file")
showTestJobMessage :: proc(test: ^ShowTest, job: ShowTestJob) -> int {
	for load in test.state.pictures.loads {
		if raw_data(load.data) == raw_data(job.job.file) {
			return load.ref.messageID
		}
	}
	return 0
}

showTestExpectJobs :: proc(test: ^ShowTest, messageIDs: []int, loc := #caller_location) {
	found := make([dynamic]int, context.temp_allocator)
	for job in test.jobs {
		append(&found, showTestJobMessage(test, job))
	}
	assert(
		slice.equal(found[:], messageIDs),
		fmt.tprintf("expected %v decoded now, got %v", messageIDs, found),
		loc,
	)
}

// Answers the oldest job: a picture of real pixels fitted into its box, or another outcome.
showTestAnswer :: proc(
	test: ^ShowTest,
	outcome := picturehost.Outcome.Shown,
	real := [2]int{4000, 3000},
	animated := false,
) {
	job := pop_front(&test.jobs)
	result := picturehost.Result {
		id      = job.id,
		outcome = outcome,
	}
	if outcome == .Shown {
		result.realWidth, result.realHeight = real.x, real.y
		result.width, result.height = picture.fitInBox(
			real.x,
			real.y,
			job.job.boxWidth,
			job.job.boxHeight,
		)
		result.pixels = make([]u8, result.width * result.height * 4)
		result.animated = animated
	}
	append(&test.results, result)
}

showTestRow :: proc(test: ^ShowTest, messageID: int) -> PictureRow {
	row, ok := State_pictureRow(&test.state, picturesTestRef(messageID))
	assert(ok, "expected a picture's row")
	return row
}

showTestExpectRow :: proc(
	test: ^ShowTest,
	messageID: int,
	state: PictureRowState,
	text := "",
	loc := #caller_location,
) {
	row := showTestRow(test, messageID)
	assert(
		row.state == state && row.text == text,
		fmt.tprintf("expected %v %q, got %v %q", state, text, row.state, row.text),
		loc,
	)
}

// Loads and decodes the pictures.
showTestShow :: proc(test: ^ShowTest, messageIDs: []int) {
	showTestLoad(test, messageIDs)
	for _ in 0 ..= len(messageIDs) {
		picturesTestPoll(&test.state)
		for len(test.jobs) > 0 {
			showTestAnswer(test)
		}
	}
	for messageID in messageIDs {
		showTestExpectRow(test, messageID, .Shown)
	}
}

// What a message says about its picture's size decides the space, whatever it says.
@(test)
testPictureSpace :: proc(t: ^testing.T) {
	_ = t
	for test in ([?]struct {
			stated: [2]u16,
			space:  [2]f32,
		} {
			{{0, 0}, {460, 240}},
			{{100, 50}, {100, 50}},
			{{460, 320}, {460, 320}},
			{{920, 640}, {460, 320}},
			{{4000, 3000}, {426.6667, 320}},
			{{3000, 4000}, {240, 320}},
			{{5000, 500}, {460, 46}},
			{{1, 1}, {1, 1}},
			{{1, 65535}, {1, 320}},
			{{65535, 1}, {460, 1}},
			{{65535, 65535}, {320, 320}},
			// Half a size cannot come in a message.
			{{640, 0}, {460, 240}},
		}) {
		width, height := pictureSpace({width = test.stated.x, height = test.stated.y})
		assert(
			abs(width - test.space.x) < 0.01 && abs(height - test.space.y) < 0.01,
			fmt.tprintf(
				"expected %v to get %v, got %v x %v",
				test.stated,
				test.space,
				width,
				height,
			),
		)
	}
	// What the decoder says of the picture's shape is a claim as well.
	for real in ([][2]int{{1, picture.SIDE_MAX}, {picture.SIDE_MAX, 1}, {0, 0}, {-5, 3}}) {
		width, height := pictureFitSpace(real.x, real.y, 1, 320)
		assert(
			width >= 1 && width <= 1 && height >= 1 && height <= 320,
			fmt.tprintf("expected %v inside the space, got %v x %v", real, width, height),
		)
	}
}

// Two at a time, the newest first, each once and for the space its message reserves. A new display
// scale decodes them again, and the old picture stays until the new one is there.
@(test)
testPicturesAreDecodedForTheirSpace :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	showTestMessage(&test, 1, 4000, 3000)
	showTestMessage(&test, 2, 64, 48)
	showTestMessage(&test, 3)
	showTestMessage(&test, 4, 1, picture.SIDE_MAX)
	test.state.pictures.scale = 1.5
	showTestLoad(&test, {1, 2, 3, 4})
	showTestExpectRow(&test, 4, .Loading, PICTURE_LOADING_TEXT)

	// Not while it only scrolls past.
	picturesTestView(&test.state, {})
	picturesTestView(&test.state, {1, 2, 3, 4})
	State_pollPictures(&test.state, time.tick_now())
	showTestExpectJobs(&test, {})
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {4, 3})
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {4, 3})
	box :: proc(job: ShowTestJob) -> [2]int {
		return {job.job.boxWidth, job.job.boxHeight}
	}
	testing.expect_value(t, box(test.jobs[0]), [2]int{2, 480})
	testing.expect_value(t, box(test.jobs[1]), [2]int{690, 360})
	testing.expect_value(t, test.jobs[0].job.mode, picture.Mode.Show)
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {3, 2})
	showTestExpectRow(&test, 4, .Shown)
	testing.expect_value(t, box(test.jobs[1]), [2]int{96, 72})
	showTestAnswer(&test)
	showTestAnswer(&test, real = {64, 48}, animated = true)
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {1})
	testing.expect_value(t, box(test.jobs[0]), [2]int{640, 480})
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {})
	testing.expect_value(t, test.made, 4)
	row := showTestRow(&test, 2)
	testing.expect(t, row.motion == .Plays && row.surface.realWidth == 64)
	testing.expect_value(t, showTestRow(&test, 1).motion, PictureMotion.None)

	picturesTestView(&test.state, {1})
	test.state.pictures.scale = 2
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {1})
	testing.expect_value(t, box(test.jobs[0]), [2]int{854, 640})
	before := showTestRow(&test, 1).surface.handle
	testing.expect(t, before != nil, "expected the old one shown until then")
	showTestAnswer(&test)
	testing.expect(t, picturesTestPollChanged(&test.state), "expected a new frame")
	testing.expect(t, showTestRow(&test, 1).surface.handle != before)
	testing.expect_value(t, len(test.surfaces), 4)
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {})
}

@(private = "file")
picturesTestPollChanged :: proc(state: ^State) -> bool {
	return State_pollPictures(state, time.tick_add(time.tick_now(), time.Hour))
}

// The host reads a file until it has answered. A picture that goes meanwhile leaves the bytes to
// its job, and what comes back is never shown.
@(test)
testPicturesGoWhileTheyAreDecoded :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	for messageID in 1 ..= 3 {
		showTestMessage(&test, messageID)
	}
	showTestLoad(&test, {1, 2, 3})
	for &load in test.state.pictures.loads {
		slice.fill(load.data, u8(load.ref.messageID))
	}
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {3, 2})
	picturesTestEntry(&test.state, 3).files[0].removed = true
	testing.expect(t, picturesTestPollChanged(&test.state), "expected the picture gone at once")
	testing.expect(t, State_picture(&test.state, picturesTestRef(3)) == nil)
	testing.expect(t, slice.equal(test.cancelled[:], []picturehost.JobID{test.jobs[0].id}))
	file := test.jobs[0].job.file
	testing.expect(t, len(file) == 100 && file[0] == 3 && file[99] == 3, "expected it untouched")
	// It holds its place until the host has let go of the file.
	testing.expect_value(t, len(test.jobs), 2)

	// It had finished before it heard.
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	testing.expect_value(t, test.made, 0)
	testing.expect_value(t, len(test.state.pictures.jobs), 2)
	showTestExpectJobs(&test, {2, 1})
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	testing.expect_value(t, test.made, 1)

	// The client ends with a job running and one that is gone: the test runner looks for leaks.
	picturesTestEntry(&test.state, 1).files[0].removed = true
	picturesTestPoll(&test.state)
	testing.expect(t, test.state.pictures.jobs[0].gone)
}

// A surface lives as long as its picture. Without what keeps them none is made, and what the
// device lost is decoded again from memory.
@(test)
testSurfacesGoWithTheirPictures :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	for messageID in 1 ..= 4 {
		showTestMessage(&test, messageID)
	}
	showTestShow(&test, {1, 2, 3, 4})
	testing.expect_value(t, len(test.surfaces), 4)
	picturesTestEntry(&test.state, 1).files[0].removed = true
	picturesTestEntry(&test.state, 2).security.protection = .Hidden
	picturesTestPoll(&test.state)
	testing.expect_value(t, len(test.surfaces), 2)

	// Out of view they stay.
	picturesTestView(&test.state, {})
	picturesTestPoll(&test.state)
	testing.expect_value(t, len(test.surfaces), 2)

	State_pictureSurfacesLost(&test.state)
	testing.expect_value(t, len(test.surfaces), 0)
	showTestExpectRow(&test, 4, .Loading, PICTURE_LOADING_TEXT)
	picturesTestView(&test.state, {4})
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {4})
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	showTestExpectRow(&test, 4, .Shown)

	State_usePictureSurfaces(&test.state, {})
	testing.expect_value(t, len(test.surfaces), 0)
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {})

	State_usePictureSurfaces(&test.state, showTestSurfaces(&test))
	picturesTestPoll(&test.state)
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	testing.expect_value(t, len(test.surfaces), 1)

	// Taken away while the decoder has a picture: its answer goes nowhere, and the picture is
	// decoded again once there is somewhere to put it.
	State_pictureSurfacesLost(&test.state)
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {4})
	State_usePictureSurfaces(&test.state, {})
	showTestAnswer(&test)
	made := test.made
	picturesTestPoll(&test.state)
	testing.expect_value(t, picturesTestStatus(&test.state, 4), "Loaded")
	testing.expect_value(t, len(test.state.pictures.jobs), 0)
	State_usePictureSurfaces(&test.state, showTestSurfaces(&test))
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {4})
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	testing.expect_value(t, test.made, made + 1)
	showTestExpectRow(&test, 4, .Shown)
	State_roomDeleted(&test.state, SERVER_ID, ROOM)
	picturesTestPoll(&test.state)
	testing.expect_value(t, len(test.surfaces), 0)
}

// Nothing the decoder says reaches the graphics driver unchecked, and none that failed is tried
// again.
@(test)
testDecodedPicturesAreChecked :: proc(t: ^testing.T) {
	Answer :: struct {
		width, height, bytes: int,
		refuses:              bool,
	}
	answers := [?]Answer {
		{461, 10, 461 * 10 * 4, false},
		{10, 241, 10 * 241 * 4, false},
		{0, 0, 0, false},
		{-2, -2, 16, false},
		{10, 10, 396, false},
		{10, 10, 404, false},
		{10, 10, 400, true},
	}
	for answer in answers {
		test: ShowTest
		ShowTest_init(&test)
		defer ShowTest_destroy(&test)
		showTestMessage(&test, 1)
		showTestLoad(&test, {1})
		picturesTestPoll(&test.state)
		job := pop_front(&test.jobs)
		test.refuses = answer.refuses
		result := picturehost.Result {
			id         = job.id,
			outcome    = .Shown,
			width      = answer.width,
			height     = answer.height,
			realWidth  = 10,
			realHeight = 10,
			pixels     = make([]u8, answer.bytes),
		}
		append(&test.results, result)
		picturesTestPoll(&test.state)
		testing.expectf(t, test.made == 0, "expected %v kept from the driver", answer)
		showTestExpectRow(&test, 1, .Problem, PICTURE_BROKEN_MESSAGE)
		picturesTestPoll(&test.state)
		showTestExpectJobs(&test, {})
		load := State_picture(&test.state, picturesTestRef(1))
		testing.expect(t, load.data == nil, "expected its bytes given back")
	}
}

// What the row says for each way a picture may end, in the same space.
@(test)
testPictureRowsKeepTheirSpace :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	connection := State_serverConnection(state, SERVER_ID)
	expect :: proc(
		test: ^ShowTest,
		messageID: int,
		state: PictureRowState,
		text: string,
		canShow := false,
		loc := #caller_location,
	) {
		showTestExpectRow(test, messageID, state, text, loc)
		row := showTestRow(test, messageID)
		assert(row.width == 300 && row.height == 200, "expected the same space", loc)
		assert(row.canShow == canShow, "expected the menu to offer what helps", loc)
	}
	outcomes := [?]struct {
		outcome: picturehost.Outcome,
		text:    string,
	} {
		{.Failed, "This picture could not be shown"},
		{.NotAPicture, "This picture could not be shown"},
		{.Crashed, "This picture could not be shown"},
		{.TimedOut, "This picture could not be shown"},
		{.TooLarge, "This picture is too large to show"},
		{.MissingLibrary, "WebP pictures need libwebp"},
	}
	for entry, index in outcomes {
		messageID := index + 1
		showTestMessage(&test, messageID, 300, 200)
		State_setPictureAutoLoad(state, false)
		expect(&test, messageID, .Waiting, "Show picture (100 bytes)", true)
		State_setPictureAutoLoad(state, true)
		expect(&test, messageID, .Loading, "Loading picture…")
		connection.status = .Disconnected
		expect(&test, messageID, .Loading, "Not connected")
		connection.status = .Established
		picturesTestView(state, {messageID})
		picturesTestPoll(state)
		load := State_picture(state, picturesTestRef(messageID))
		expect(&test, messageID, .Loading, "Loading picture…")
		load.bytes, load.total = 431, 1000
		expect(&test, messageID, .Loading, "Loading picture… 43%")
		picturesTestAnswer(state, messageID)
		picturesTestPoll(state)
		expect(&test, messageID, .Loading, "Loading picture…")
		showTestAnswer(&test, entry.outcome)
		picturesTestPoll(state)
		expect(&test, messageID, .Problem, entry.text)
	}

	// A download that failed can be asked for again.
	showTestMessage(&test, 10, 300, 200)
	picturesTestView(state, {10})
	picturesTestPoll(state)
	picturesTestAnswer(state, 10, common.ATTACHMENT_CHANGED_MESSAGE)
	expect(&test, 10, .Problem, "This attachment was changed on the server", true)
	testing.expect_value(t, State_showPicture(state, picturesTestRef(10)), "")
	expect(&test, 10, .Loading, "Loading picture…")
	picturesTestPoll(state)
	picturesTestAnswer(state, 10)
	picturesTestPoll(state)
	showTestAnswer(&test)
	picturesTestPoll(state)
	expect(&test, 10, .Shown, "")
	// What is shown stays, whatever the rules say now, and also when the decoder has gone.
	State_setPictureAutoLoad(state, false)
	expect(&test, 10, .Shown, "")
	state.pictures.statusOverride = .OtherVersion
	expect(&test, 10, .Shown, "")
	expect(&test, 1, .Problem, "This picture could not be shown")
	state.pictures.statusOverride = .Ready

	// One that is loaded and was not shown yet waits for the user again.
	State_setPictureAutoLoad(state, true)
	showTestMessage(&test, 11, 300, 200)
	showTestLoad(&test, {11})
	State_setPictureAutoLoad(state, false)
	picturesTestPoll(state)
	showTestExpectJobs(&test, {})
	expect(&test, 11, .Waiting, "Show picture (100 bytes)", true)
	testing.expect_value(t, State_showPicture(state, picturesTestRef(11)), "")
	picturesTestPoll(state)
	showTestExpectJobs(&test, {11})

	// Its sender says it is larger than any that is decoded.
	showTestMessage(&test, 12, 6000, 6000)
	row := showTestRow(&test, 12)
	testing.expect(
		t,
		row.state == .Problem && row.text == "This picture is too large to show" && !row.canShow,
	)
	// What is no picture, and what is gone, is a file card.
	picturesTestMessage(state, 13, {100}, "text/plain")
	picturesTestEntry(&test.state, 10).files[0].removed = true
	for messageID in ([]int{10, 13}) {
		_, ok := State_pictureRow(state, picturesTestRef(messageID))
		testing.expect(t, !ok, "expected a file card")
	}
}

// Those in view may hold all the memory for files. The next one does not say that it loads: it has
// the button, which makes room.
@(test)
testPictureWithoutRoomWaitsForTheUser :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	ids: [8]int
	for &messageID, index in ids {
		messageID = index + 1
		picturesTestMessage(&test.state, messageID, {9 * 1024 * 1024})
	}
	showTestLoad(&test, ids[1:])
	picturesTestView(&test.state, ids[:])
	picturesTestPoll(&test.state)
	showTestExpectRow(&test, 1, .Waiting, "Show picture (9.0 MB)")
	testing.expect_value(t, State_showPicture(&test.state, picturesTestRef(1)), "")
	for len(test.jobs) > 0 {
		showTestAnswer(&test)
	}
	picturesTestPoll(&test.state)
	testing.expect_value(t, picturesTestStatus(&test.state, 1), "Loading")
}

// Three from one sender in one conversation that crashed or hung the decoder, and that sender's
// wait there. Nobody else's do, and the same file counts once.
@(test)
testSendersOfHarmfulPicturesWait :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	fail :: proc(test: ^ShowTest, messageID: int, outcome: picturehost.Outcome) {
		_ = State_showPicture(&test.state, picturesTestRef(messageID))
		picturesTestView(&test.state, {messageID})
		picturesTestPoll(&test.state)
		picturesTestAnswer(&test.state, messageID)
		picturesTestPoll(&test.state)
		showTestAnswer(test, outcome)
		picturesTestPoll(&test.state)
	}
	rule :: proc(test: ^ShowTest, messageID: int) -> PictureRule {
		return State_pictureRule(&test.state, picturesTestRef(messageID))
	}
	for messageID in 1 ..= 9 {
		showTestMessage(&test, messageID, sender = messageID == 9 ? SENDER + 1 : SENDER)
	}
	fail(&test, 1, .Crashed)
	fail(&test, 1, .Crashed)
	fail(&test, 1, .TimedOut)
	fail(&test, 2, .TimedOut)
	// Broken files do no harm.
	fail(&test, 3, .Failed)
	fail(&test, 4, .NotAPicture)
	fail(&test, 5, .TooLarge)
	testing.expect_value(t, rule(&test, 7), PictureRule.Auto)
	fail(&test, 6, .Crashed)
	testing.expect_value(t, rule(&test, 7), PictureRule.Ask)
	testing.expect_value(t, rule(&test, 9), PictureRule.Auto)
	showTestExpectRow(&test, 7, .Waiting, "Show picture (100 bytes)")
	testing.expect_value(t, len(state.pictures.strikes), PICTURE_STRIKES_MAX)

	// The user may still look, and more of them do not pile up.
	fail(&test, 7, .Crashed)
	testing.expect_value(t, len(state.pictures.strikes), PICTURE_STRIKES_MAX)
	testing.expect_value(t, State_showPicture(state, picturesTestRef(8)), "")
	picturesTestView(state, {8, 9})
	picturesTestPoll(state)
	picturesTestExpect(state, {8, 9}, {"Loading", "Loading"})

	// The same account elsewhere has done nothing.
	strike := state.pictures.strikes[0]
	testing.expect(t, strike.kind == .Room && strike.conversationID == ROOM)
	picturesTestMessage(state, 20, {100}, kind = .Direct)
	direct := testDirectCache(state, SERVER_ID, PEER)
	direct.messages[len(direct.messages) - 1].senderId = SENDER
	testing.expect(t, State_setPicturesLoadHere(state, SERVER_ID, .Direct, PEER, true))
	testing.expect_value(
		t,
		State_pictureRule(state, picturesTestRef(20, kind = .Direct)),
		PictureRule.Auto,
	)
}

// Surfaces take at most their share of memory, on any screen. The one longest out of view goes
// first and is decoded again when it is back.
@(test)
testSurfacesKeepToTheirMemory :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	test.state.pictures.scale = 4
	EACH :: 1840 * 1280 * 4
	FIT :: PICTURE_SURFACES_BYTES_MAX / EACH
	COUNT :: FIT + 3
	for messageID in 1 ..= COUNT {
		showTestMessage(&test, messageID, 4600, 3200)
	}
	most := 0
	for messageID in 1 ..= COUNT {
		showTestShow(&test, {messageID})
		bytes := 0
		for _, size in test.surfaces {
			bytes += size.x * size.y * 4
		}
		most = max(most, bytes)
	}
	testing.expectf(t, most <= PICTURE_SURFACES_BYTES_MAX, "expected at most 64 MB, got %d", most)
	testing.expect(t, most > PICTURE_SURFACES_BYTES_MAX - EACH, "expected the memory used")
	testing.expect_value(t, len(test.surfaces), FIT)
	showTestExpectRow(&test, 3, .Loading, PICTURE_LOADING_TEXT)
	showTestExpectRow(&test, 4, .Shown)
	picturesTestView(&test.state, {3})
	picturesTestPoll(&test.state)
	showTestExpectJobs(&test, {3})
	showTestAnswer(&test)
	picturesTestPoll(&test.state)
	showTestExpectRow(&test, 3, .Shown)
	showTestExpectRow(&test, 4, .Loading, PICTURE_LOADING_TEXT)

	// More in view than fit, as no window has them: none that is shown gives way, and none is
	// decoded for nothing.
	all: [COUNT]int
	for &messageID, index in all {
		messageID = index + 1
	}
	picturesTestView(&test.state, all[:])
	made := test.made
	for _ in 0 ..< 5 {
		picturesTestPoll(&test.state)
		for len(test.jobs) > 0 {
			showTestAnswer(&test)
		}
	}
	testing.expect_value(t, test.made, made)
	testing.expect_value(t, len(test.surfaces), FIT)
}

// Nothing starts while nobody can see the window, and the loop is told when something may.
@(test)
testHiddenWindowLoadsNothing :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	showTestMessage(&test, 1)
	showTestMessage(&test, 2)
	showTestLoad(&test, {1})
	append(&state.pictures.drawn, picturesTestRef(1), picturesTestRef(2))
	now := time.tick_now()
	State_pollPictures(state, now)
	testing.expect_value(t, State_updatePicturesInView(state, false, true, now), -1)
	later := time.tick_add(now, time.Hour)
	State_pollPictures(state, later)
	showTestExpectJobs(&test, {})
	testing.expect_value(t, picturesTestStatus(state, 2), "-")

	view :: proc(state: ^State, now: time.Tick) -> time.Duration {
		return State_updatePicturesInView(state, true, true, now)
	}
	testing.expect_value(t, view(state, later), PICTURE_IN_VIEW_TIME)
	soon := time.tick_add(later, 100 * time.Millisecond)
	testing.expect_value(t, view(state, soon), 50 * time.Millisecond)
	State_pollPictures(state, soon)
	showTestExpectJobs(&test, {})
	then := time.tick_add(later, PICTURE_IN_VIEW_TIME)
	testing.expect_value(t, view(state, then), -1)
	State_pollPictures(state, then)
	showTestExpectJobs(&test, {1})
	testing.expect_value(t, picturesTestStatus(state, 2), "Loading")

	// A download that gave way starts again after a pause that no event ends.
	picturesTestAnswer(state, 2, GAVE_WAY_MESSAGE)
	State_pollPictures(state, then)
	testing.expect_value(t, State_picturesWait(state, then), PICTURE_RETRY_PAUSE)
}

// Rows keep a picture's space from the first frame on, while the decoder is still checked, and stay
// when it fails later. Without one, and in a report, there are file cards.
@(test)
testPictureRowsNeedADecoder :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	showTestMessage(&test, 1)
	picturesTestReport(state, 5)
	isPicture :: proc(state: ^State, reportID := 0) -> bool {
		files, _, _ := State_messageFiles(state, SERVER_ID, ROOM, 0, 1)
		cards := buildFileCardViews(state, SERVER_ID, .Room, ROOM, 1, files, reportID = reportID)
		_, ok := cards[0].picture.?
		assert(ok || cards[0].detail == "100 bytes · image/png", "expected the file card as it was")
		assert(!ok || cards[0].detail == "100 bytes", "expected only the size under a picture")
		return ok
	}
	statuses := [?]picturehost.Status {
		.NotChecked,
		.NotOnThisSystem,
		.DecoderMissing,
		.NotLockedDown,
		.SystemTooOld,
	}
	for status in statuses {
		state.pictures.statusOverride = status
		testing.expectf(t, !isPicture(state), "expected a file card with %v", status)
	}
	state.pictures.statusOverride = .Checking
	testing.expect(t, isPicture(state))
	showTestExpectRow(&test, 1, .Loading, PICTURE_LOADING_TEXT)
	state.pictures.statusOverride = .CheckFailed
	testing.expect(t, picturesTestPollChanged(state), "expected a new frame")
	testing.expect(t, !isPicture(state))
	state.pictures.statusOverride = .Ready
	testing.expect(t, isPicture(state))
	testing.expect(t, !isPicture(state, reportID = 5))
	state.pictures.statusOverride = .OtherVersion
	testing.expect(t, isPicture(state))
	showTestExpectRow(&test, 1, .Problem, PICTURE_BROKEN_MESSAGE)
}

// The harness decodes only when it is told to, and prints what the pixels are.
@(test)
testHeadlessPictureDecode :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	builder := strings.builder_make()
	harness := HeadlessHarness {
		state    = test.state, // moved
		out      = strings.to_writer(&builder),
		commands = HEADLESS_COMMANDS[:],
		running  = true,
	}
	test.state = {}
	defer ShowTest_destroy(&test)
	defer testHeadlessHarnessDeinit(&harness, &builder)
	state := &harness.state
	State_usePictureSurfaces(state, {})
	state.selected_server_id = SERVER_ID
	picturesTestMessage(state, 1, {100})
	run :: proc(harness: ^HeadlessHarness, builder: ^strings.Builder, line: string) -> string {
		headlessHandleLine(harness, line)
		return testHeadlessTakeOutput(builder)
	}
	for line in ([]string{"picture-decode", "picture-decode maybe"}) {
		output := run(&harness, &builder, line)
		testing.expect(t, strings.contains(output, "usage: picture-decode"), output)
	}
	run(&harness, &builder, "picture-view 7")
	headlessPollPictures(&harness)
	poll :: proc(harness: ^HeadlessHarness) {
		// As headlessPollPictures does, an hour later.
		picturesTestPoll(&harness.state)
		headlessPollPictures(harness)
	}
	poll(&harness)
	picturesTestAnswer(state, 1)
	poll(&harness)
	testing.expect_value(t, len(test.jobs), 0)
	run(&harness, &builder, "picture-decode on")
	poll(&harness)
	testing.expect_value(t, len(test.jobs), 1)
	showTestAnswer(&test, real = {2, 1}, animated = true)
	poll(&harness)
	// The SHA-256 of eight zero bytes.
	SHA :: "af5570f5a1810b7af78caf4bc70a660f0df51e42baf91d4de5b2328de0e83dfc"
	testExpectString(
		t,
		testHeadlessTakeOutput(&builder),
		`{"event":"picture_shown","serverID":1420,"roomID":7,"peerUserID":0,"messageID":1,` +
		`"index":0,"blobID":"01000000000000000000000000000001","width":2,"height":1,` +
		`"realWidth":2,"realHeight":1,"animated":true,"sha256":"` +
		SHA +
		`"}` +
		"\n",
		"the shown picture",
	)
	poll(&harness)
	testing.expect_value(t, testHeadlessTakeOutput(&builder), "")

	picturesTestMessage(state, 2, {100})
	poll(&harness)
	poll(&harness)
	picturesTestAnswer(state, 2)
	poll(&harness)
	testHeadlessTakeOutput(&builder)
	showTestAnswer(&test, .Failed)
	poll(&harness)
	output := testHeadlessTakeOutput(&builder)
	testing.expect(
		t,
		strings.has_prefix(output, `{"event":"picture_failed",`) &&
		strings.contains(output, `"error":"This picture could not be shown"`),
		output,
	)
}

// ── Menus and the keyboard ───────────────────────────────────────

showTestMenu :: proc(state: ^State, target: ContextMenuTarget) -> string {
	State_openContextMenu(state, target, {}, "")
	labels := make([dynamic]string, context.temp_allocator)
	for entry in buildContextMenu(state, {}).entries {
		append(&labels, entry.label)
	}
	return strings.join(labels[:], "|", context.temp_allocator)
}

// The menus offer what the button does, and the choice for a conversation where there is one.
@(test)
testPictureMenus :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	showTestMessage(&test, 1)
	file := AttachmentMenuTarget{SERVER_ID, .Room, ROOM, 1, 0}
	room := ChannelMenuTarget{SERVER_ID, ROOM}
	PLAIN :: "Save…|Copy file name"
	testing.expect_value(t, showTestMenu(state, file), PLAIN)
	testing.expect(t, !strings.contains(showTestMenu(state, room), "pictures"))

	State_roomSummary(state, SERVER_ID, ROOM).access = .Public
	testing.expect_value(
		t,
		showTestMenu(state, file),
		"Show picture|" + PLAIN + "|Always load pictures here",
	)
	State_runContextMenuAction(state, .ShowPicture, time.tick_now())
	testing.expect_value(t, picturesTestStatus(state, 1), "Queued")
	testing.expect_value(t, showTestMenu(state, file), PLAIN + "|Always load pictures here")
	testing.expect(t, strings.contains(showTestMenu(state, room), "|Always load pictures here"))
	State_runContextMenuAction(state, .PicturesLoadHere, time.tick_now())
	testing.expect(t, State_picturesLoadHere(state, SERVER_ID, .Room, ROOM))
	testing.expect_value(t, showTestMenu(state, file), PLAIN + "|Stop loading pictures here")
	State_runContextMenuAction(state, .PicturesAskHere, time.tick_now())
	testing.expect(t, !State_picturesLoadHere(state, SERVER_ID, .Room, ROOM))

	// With pictures off, or none here, the choice says nothing.
	State_setPictureAutoLoad(state, false)
	testing.expect(t, !strings.contains(showTestMenu(state, room), "pictures"))
	State_setPictureAutoLoad(state, true)
	state.pictures.statusOverride = .DecoderMissing
	state.pictures.rowsReserved = false
	testing.expect_value(t, showTestMenu(state, file), PLAIN)
	testing.expect(t, !strings.contains(showTestMenu(state, room), "pictures"))
	state.pictures.statusOverride = .Ready

	peer := ConversationMenuTarget{SERVER_ID, PEER}
	users := ClientTransportRuntimeEvent {
		kind     = .UserListReceived,
		serverID = SERVER_ID,
	}
	append(&users.users, common.UserSummary{id = PEER, nickname = strings.clone("bob")})
	State_applyRuntimeEvent(state, &users)
	ClientTransportRuntimeEvent_deinit(&users)
	testing.expect(t, strings.contains(showTestMenu(state, peer), "|Always load pictures here"))
	State_runContextMenuAction(state, .PicturesLoadHere, time.tick_now())
	testing.expect(t, State_picturesLoadHere(state, SERVER_ID, .Direct, PEER))
	testing.expect(t, strings.contains(showTestMenu(state, peer), "|Stop loading pictures here"))
}

@(test)
testFilePickSteps :: proc(t: ^testing.T) {
	cards := [2]FileCardView{{index = 0}, {index = 1}}
	lines := [?]TranscriptLine {
		{messageID = 3, cards = cards[:1]},
		{messageID = 5},
		{messageID = 7, cards = cards[:]},
		{messageID = -2},
	}
	none := AttachmentFileRef {
		serverID       = SERVER_ID,
		conversationID = ROOM,
	}
	step :: proc(
		lines: []TranscriptLine,
		from: AttachmentFileRef,
		hasFrom, older: bool,
	) -> [2]int {
		next, found := filePickStep(lines, from, hasFrom, older)
		assert(
			next.serverID == SERVER_ID && next.conversationID == ROOM,
			"expected the step to stay in its conversation",
		)
		return found ? {next.messageID, next.index} : {-1, -1}
	}
	at :: proc(none: AttachmentFileRef, messageID, index: int) -> AttachmentFileRef {
		ref := none
		ref.messageID, ref.index = messageID, index
		return ref
	}
	testing.expect_value(t, step(lines[:], none, false, true), [2]int{7, 1})
	testing.expect_value(t, step(lines[:], at(none, 7, 1), true, true), [2]int{7, 0})
	testing.expect_value(t, step(lines[:], at(none, 7, 0), true, true), [2]int{3, 0})
	testing.expect_value(t, step(lines[:], at(none, 3, 0), true, false), [2]int{7, 0})
	testing.expect_value(t, step(lines[:], at(none, 7, 0), true, false), [2]int{7, 1})
	testing.expect_value(t, step(lines[:], at(none, 7, 1), true, false), [2]int{-1, -1})
	testing.expect_value(t, step(lines[1:2], none, false, true), [2]int{-1, -1})
}

// Alt+Up to a picture, Enter for its button, Shift+F10 for its menu, Esc to leave. Everything else
// goes to the composer and ends it.
@(test)
testKeysReachAMessagesFiles :: proc(t: ^testing.T) {
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	State_roomSummary(state, SERVER_ID, ROOM).access = .Public
	showTestMessage(&test, 1)
	showTestMessage(&test, 2)
	ctx: ui.Context
	ctx.scale = 1
	defer delete(ctx.input.events)
	// One key before the composer is drawn. Returns whether the composer still gets it.
	press :: proc(
		state: ^State,
		ctx: ^ui.Context,
		key: SDL.Keycode,
		mod := SDL.Keymod{},
		repeat := false,
	) -> bool {
		lines: [2]TranscriptLine
		for &line, index in lines {
			files, _, _ := State_messageFiles(state, SERVER_ID, ROOM, 0, index + 1)
			line.messageID = index + 1
			line.cards = buildFileCardViews(state, SERVER_ID, .Room, ROOM, index + 1, files)
		}
		clear(&ctx.input.events)
		append(&ctx.input.events, ui.KeyPress{key = key, mod = mod, repeat = repeat})
		viewEditHistoryBeginFrame(state, ctx)
		viewFilePickKeys(state, ctx, lines[:], SERVER_ID, .Room, ROOM)
		return len(ctx.input.events) == 1
	}
	pick := &state.filePick
	ALT :: SDL.KMOD_LALT
	testing.expect(t, press(state, &ctx, SDL.K_RETURN), "expected Enter to send as always")
	testing.expect(t, press(state, &ctx, SDL.K_DOWN, ALT), "expected nothing below the newest")
	testing.expect(t, !press(state, &ctx, SDL.K_UP, ALT))
	testing.expect(t, pick.active && pick.reveal && pick.ref == picturesTestRef(2))
	testing.expect(t, press(state, &ctx, SDL.K_LALT, ALT) && pick.active)
	testing.expect(t, !press(state, &ctx, SDL.K_UP, ALT) && pick.ref == picturesTestRef(1))
	testing.expect(t, !press(state, &ctx, SDL.K_UP, ALT) && pick.ref == picturesTestRef(1))

	// Enter is the picture's button, once.
	testing.expect(t, !press(state, &ctx, SDL.K_RETURN, repeat = true))
	testing.expect_value(t, picturesTestStatus(state, 1), "-")
	testing.expect(t, !press(state, &ctx, SDL.K_RETURN))
	testing.expect_value(t, picturesTestStatus(state, 1), "Queued")
	testing.expect_value(t, picturesTestStatus(state, 2), "-")

	// The menu opens where the file is drawn.
	testing.expect(t, !press(state, &ctx, SDL.K_F10, SDL.KMOD_LSHIFT) && pick.menu)
	viewFilePickDrawn(state, &ctx, {})
	testing.expect(t, pick.menu && state.contextMenu.pending == nil)
	viewFilePickDrawn(state, &ctx, {trackedShown = true, trackedRect = {30, -40, 200, 100}})
	target, isFile := state.contextMenu.pending.(AttachmentMenuTarget)
	testing.expect(t, !pick.menu && isFile && target.messageID == 1)
	testing.expect(t, state.contextMenu.pendingPosition.y >= 0, "expected it in the window")

	// Esc held a little longer does not go on to the inline edit.
	testing.expect(t, !press(state, &ctx, SDL.K_ESCAPE) && !pick.active)
	testing.expect(t, !press(state, &ctx, SDL.K_ESCAPE, repeat = true))
	testing.expect(t, press(state, &ctx, SDL.K_ESCAPE))

	// Another key, a press of the mouse, another conversation and a file that is gone end it.
	for ending in 0 ..< 4 {
		testing.expect(t, !press(state, &ctx, SDL.K_UP, ALT) && pick.active)
		switch ending {
		case 0:
			testing.expect(t, press(state, &ctx, SDL.K_A))
		case 1:
			ctx.input.mousePressed[.Left] = true
			testing.expect(t, press(state, &ctx, SDL.K_RETURN))
			ctx.input.mousePressed = {}
		case 2:
			pick.ref.conversationID += 1
			testing.expect(t, press(state, &ctx, SDL.K_RETURN))
		case 3:
			picturesTestEntry(&test.state, 2).security.protection = .Hidden
			testing.expect(t, press(state, &ctx, SDL.K_RETURN))
		}
		testing.expectf(t, !pick.active, "expected ending %d to end it", ending)
	}
}

// The transcript follows the picked file or the open edit history, so there is only ever one of
// them, whichever way the other came.
@(test)
testAPickAndAnEditHistoryEndEachOther :: proc(t: ^testing.T) {
	testHoldLock(t, &messageChangeSendBridgeTestMutex)
	test: ShowTest
	ShowTest_init(&test)
	defer ShowTest_destroy(&test)
	state := &test.state
	for messageID in 1 ..= 2 {
		showTestMessage(&test, messageID)
	}
	ctx: ui.Context
	ctx.scale = 1
	defer delete(ctx.input.events)
	// One frame: these keys, and the pointer resting on the older message's "(edited)" or not.
	frame :: proc(state: ^State, ctx: ^ui.Context, keys: []ui.KeyPress, hovered := false) {
		lines: [2]TranscriptLine
		for &line, index in lines {
			files, _, _ := State_messageFiles(state, SERVER_ID, ROOM, 0, index + 1)
			line.messageID = index + 1
			line.marker = MESSAGE_EDIT_MARKER
			line.cards = buildFileCardViews(state, SERVER_ID, .Room, ROOM, index + 1, files)
		}
		clear(&ctx.input.events)
		for key in keys {
			append(&ctx.input.events, key)
		}
		viewEditHistoryBeginFrame(state, ctx)
		viewEditHistoryKeys(state, ctx, lines[:], SERVER_ID, .Room, ROOM)
		viewFilePickKeys(state, ctx, lines[:], SERVER_ID, .Room, ROOM)
		marker := ui.Rect{10, 10, 40, 20}
		ctx.input.mouseInWindow = true
		ctx.input.mousePos = hovered ? {20, 20} : {200, 200}
		result := ui.TranscriptResult {
			markerHovered = hovered,
			markerKey     = transcriptUnitKey(1, 0),
			markerRect    = marker,
			markerClicked = hovered && ctx.input.mousePressed[.Left],
		}
		viewTranscriptEditMarker(state, ctx, result, {0, 0, 300, 300}, SERVER_ID, .Room, ROOM)
		ctx.nowMS += MESSAGE_EDIT_HISTORY_HOVER_MS
	}
	altUp := ui.KeyPress {
		key = SDL.K_UP,
		mod = SDL.KMOD_LALT,
	}
	ctrl := ui.KeyPress {
		key = SDL.K_LCTRL,
		mod = SDL.KMOD_LCTRL,
	}
	ctrlUp := ui.KeyPress {
		key = SDL.K_UP,
		mod = SDL.KMOD_LCTRL,
	}
	expect :: proc(
		t: ^testing.T,
		state: ^State,
		picked, history: int,
		loc := #caller_location,
	) {
		pick := state.filePick.active ? state.filePick.ref.messageID : 0
		open := state.editHistory.open ? state.editHistory.messageID : 0
		testing.expectf(
			t,
			pick == picked && open == history,
			"expected file %d and history %d, got %d and %d",
			picked,
			history,
			pick,
			open,
			loc = loc,
		)
	}
	frame(state, &ctx, {altUp})
	expect(t, state, 2, 0)
	frame(state, &ctx, {ctrl})
	expect(t, state, 2, 0)
	frame(state, &ctx, {ctrlUp})
	expect(t, state, 0, 2)
	frame(state, &ctx, {altUp})
	expect(t, state, 2, 0)

	// A pointer that only lies on a marker opens nothing while a file is picked, and does not take
	// the pick away. It opens the history when there is no pick, and a click does either way.
	frame(state, &ctx, {}, hovered = true)
	frame(state, &ctx, {}, hovered = true)
	expect(t, state, 2, 0)
	frame(state, &ctx, {{key = SDL.K_ESCAPE}})
	frame(state, &ctx, {}, hovered = true)
	frame(state, &ctx, {}, hovered = true)
	expect(t, state, 0, 1)
	frame(state, &ctx, {altUp}, hovered = true)
	frame(state, &ctx, {}, hovered = true)
	expect(t, state, 2, 0)
	ctx.input.mousePressed[.Left] = true
	frame(state, &ctx, {}, hovered = true)
	expect(t, state, 0, 1)
}

// ── Drawing ──────────────────────────────────────────────────────

@(private = "file")
ROW_W :: 520
@(private = "file")
ROW_H :: 420

@(private = "file")
RowTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
	result:   ui.TranscriptResult,
}

@(private = "file")
RowTest_init :: proc(test: ^RowTest) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(ROW_W, ROW_H, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
	ui.enableAutomation(&test.ctx)
}

@(private = "file")
RowTest_destroy :: proc(test: ^RowTest) {
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
}

// Draws one message's file in a transcript of this width. Returns where its row was, and the
// widget its plate stands for.
@(private = "file")
RowTest_draw :: proc(
	test: ^RowTest,
	row: PictureRow,
	width: f32,
	save := FileCardView{canSave = true},
	picked: ui.ID = 0,
) -> (
	card, plate: ui.Rect,
) {
	ctx := &test.ctx
	ref := picturesTestRef(1)
	line := TranscriptLine {
		messageID = 1,
	}
	view := save
	view.title, view.detail, view.picture = "meme.png", "3.4 MB", row
	line.cards = {view}
	ui.beginFrame(ctx)
	ui.fillRect(ctx, {0, 0, ROW_W, ROW_H}, ctx.theme.bg)
	test.result = ui.transcript(
		ctx,
		ui.idOf("test"),
		{0, 0, width, ROW_H},
		transcriptUnits(ctx, {line}, SERVER_ID, .Room, ROOM, picked),
	)
	ui.endFrame(ctx)
	assert(SDL.FlushRenderer(test.renderer), "expected the frame drawn")
	widget, found := ui.Automation_findWidget(ctx.automation, fileCardID(ref))
	assert(found, "expected the row drawn")
	picture := transcriptPicture(row, ref)
	shown, shownFound := ui.Automation_findWidget(ctx.automation, picture.id)
	assert(shownFound, "expected the state's widget drawn")
	return widget, shown
}

@(private = "file")
RowTest_pixel :: proc(test: ^RowTest, x, y: f32) -> [3]u8 {
	pixel: [4]u8
	offset := int(y) * int(test.surface.pitch) + int(x) * 4
	mem.copy(&pixel, rawptr(uintptr(test.surface.pixels) + uintptr(offset)), 4)
	return pixel.rgb
}

// The row is as large in every state and only a narrow window makes it smaller. The picture is
// upright in the middle of its frame, on gray where it is transparent, and never outside.
@(test)
testPictureRowIsDrawn :: proc(t: ^testing.T) {
	test: RowTest
	RowTest_init(&test)
	defer RowTest_destroy(&test)
	surfaces := pictureTextures(test.renderer)
	RED :: [4]u8{255, 0, 0, 255}
	GREEN :: [4]u8{0, 255, 0, 255}
	BLUE :: [4]u8{0, 0, 255, 255}
	CLEAR :: [4]u8{255, 255, 255, 0}
	W :: 200
	H :: 100
	pixels := make([][4]u8, W * H, context.temp_allocator)
	for &pixel, index in pixels {
		left, top := index % W < W / 2, index / W < H / 2
		pixel = top ? (left ? RED : GREEN) : (left ? BLUE : CLEAR)
	}
	handle := surfaces.create(surfaces.data, slice.to_bytes(pixels), W, H)
	assert(handle != nil, "expected a texture")
	defer surfaces.destroy(surfaces.data, handle)
	shown := PictureRow {
		state   = .Shown,
		width   = W,
		height  = H,
		surface = {handle, W, H, W, H},
	}

	for scale in ([]f32{1, 1.5}) {
		assert(ui.setScale(&test.ctx, scale), "expected the fonts")
		card, picture := RowTest_draw(&test, shown, ROW_W)
		testing.expect(
			t,
			picture.w == math.round(W * scale) && picture.h == math.round(H * scale),
			"expected a pixel for each point",
		)
		quarter := ui.Vec2{picture.w / 4, picture.h / 4}
		middle := ui.Vec2{picture.x + picture.w / 2, picture.y + picture.h / 2}
		for corner in ([]struct {
				side:  ui.Vec2,
				color: [3]u8,
			} {
				{{-1, -1}, RED.rgb},
				{{1, -1}, GREEN.rgb},
				{{-1, 1}, BLUE.rgb},
				{{1, 1}, ui.TRANSCRIPT_PICTURE_BACKGROUND.rgb},
			}) {
			at := middle + corner.side * quarter
			got := RowTest_pixel(&test, at.x, at.y)
			testing.expectf(t, got == corner.color, "%v: got %v", corner, got)
		}
		// Its frame is around it, and then the chat.
		theme := test.ctx.theme
		plate := RowTest_pixel(&test, picture.x - 2, middle.y)
		testing.expect_value(t, plate, theme.elevated.rgb)
		testing.expect_value(t, RowTest_pixel(&test, card.x, middle.y), theme.border.rgb)
		testing.expect_value(t, RowTest_pixel(&test, card.x - 2, middle.y), theme.bg.rgb)

		// Every other state is a plate of the same size, with the same row.
		plates: ui.Rect
		for state in PictureRowState {
			row := shown
			row.state = state
			row.text = "Show picture (3.4 MB)"
			other, otherPlate := RowTest_draw(&test, row, ROW_W)
			testing.expectf(t, other == card, "%v: expected %v, got %v", state, card, other)
			if state != .Shown {
				testing.expect(t, plates == {} || plates == otherPlate)
				plates = otherPlate
			}
		}
		testing.expect(
			t,
			picture.x >= plates.x &&
			picture.y >= plates.y &&
			picture.x + picture.w <= plates.x + plates.w &&
			picture.y + picture.h <= plates.y + plates.h,
		)
	}
	assert(ui.setScale(&test.ctx, 1), "expected the fonts")

	// A narrow window shrinks it in both directions. A picture of another shape than its message
	// said is fitted into the same space.
	card, picture := RowTest_draw(&test, shown, 150)
	testing.expect(t, card.x + card.w <= 150, "expected the row inside the transcript")
	testing.expectf(t, abs(picture.w - picture.h * 2) <= 1, "expected its shape, got %v", picture)
	testing.expect(t, picture.w < W)
	other := shown
	other.surface.realWidth, other.surface.realHeight = 100, 400
	_, picture = RowTest_draw(&test, other, ROW_W)
	testing.expect(t, picture.h == H && picture.w == 25, "expected it fitted into its space")

	// The most a message can claim, whatever the text on the plate.
	for claim in ([][2]u16{{1, 65535}, {65535, 1}, {65535, 65535}, {0, 0}, {1, 1}}) {
		row := PictureRow {
			state = .Problem,
			text  = common.ATTACHMENT_CHANGED_MESSAGE,
		}
		row.width, row.height = pictureSpace({width = claim.x, height = claim.y})
		for width in ([]f32{ROW_W, 300, 60}) {
			card, picture = RowTest_draw(&test, row, width)
			testing.expectf(
				t,
				card.w <= max(width, 1) && card.h >= 60 && card.h <= 320 + 60,
				"%v in %v: got %v",
				claim,
				width,
				card,
			)
		}
	}

	// It is reported while it is within the transcript's height of its view.
	testing.expect_value(t, len(test.result.nearPictures), 1)
}

// The buttons are at the picture's own edge, whatever the picture and its save are doing, and what
// the save says is in the row and not on them.
@(test)
testPictureButtonsStayAtItsEdge :: proc(t: ^testing.T) {
	test: RowTest
	RowTest_init(&test)
	defer RowTest_destroy(&test)
	saves := [?]FileCardView {
		{canSave = true},
		{state = .Saving, status = "Saving… 43%", canCancel = true},
		{state = .Saved, status = "Saved as meme.png", canSave = true},
		{state = .Failed, status = "The connection was lost; try again", canSave = true},
		{state = .Choosing, status = ATTACHMENT_SAVE_CHOOSING_TEXT},
	}
	for width in ([]f32{24, 240, 300, 380, 460}) {
		statusX: f32 = -1
		for save in saves {
			for state in ([]PictureRowState{.Loading, .Problem}) {
				row := PictureRow {
					state  = state,
					width  = width,
					height = 100,
					text   = "Loading…",
				}
				card, plate := RowTest_draw(&test, row, ROW_W, save)
				automation := test.ctx.automation
				button: ui.Rect
				if save.canSave || save.canCancel {
					name := save.canSave ? "room-file-save" : "room-file-cancel"
					found: bool
					button, found = ui.Automation_findWidget(
						automation,
						ui.idOf(name, SERVER_ID, ROOM, 1, 0),
					)
					testing.expect(t, found, "expected the button drawn")
					testing.expectf(
						t,
						button.x + button.w == plate.x + plate.w,
						"%v wide, %v: expected the button at %v, got %v",
						width,
						save.state,
						plate,
						button,
					)
				}
				if len(save.status) == 0 {
					continue
				}
				status, found := ui.Automation_findText(automation, save.status)
				testing.expectf(
					t,
					found &&
					status.x >= card.x &&
					status.x + status.w <= card.x + card.w &&
					(status.x + status.w <= button.x || status.x >= button.x + button.w),
					"%v wide: expected %q beside the button, got %v and %v in %v",
					width,
					save.status,
					status,
					button,
					card,
				)
				needs := ui.textSize(ui.textGet(&test.ctx, 0, .Regular, save.status)).x
				testing.expectf(
					t,
					status.w >= min(needs, 180),
					"%v wide: only %v for the %v of %q",
					width,
					status.w,
					needs,
					save.status,
				)
				beside := status.x > plate.x + plate.w
				testing.expectf(
					t,
					statusX < 0 || beside == (statusX == 1),
					"%v wide: expected what it says to stay on its side",
					width,
				)
				statusX = beside ? 1 : 0
			}
		}
	}
}

// SDL copies as many pixels as the texture has, so nothing with fewer may get there.
@(test)
testTexturesTakeOnlyTheirSize :: proc(t: ^testing.T) {
	test: RowTest
	RowTest_init(&test)
	defer RowTest_destroy(&test)
	surfaces := pictureTextures(test.renderer)
	pixels := make([]u8, 20 * 10 * 4, context.temp_allocator)
	testing.expect(t, surfaces.create(surfaces.data, pixels[4:], 20, 10) == nil)
	handle := surfaces.create(surfaces.data, pixels, 20, 10)
	testing.expect(t, handle != nil)
	defer surfaces.destroy(surfaces.data, handle)
	update :: proc(surfaces: PictureSurfaces, handle: rawptr, pixels: []u8, w, h: int) -> bool {
		return surfaces.update(surfaces.data, handle, pixels, w, h)
	}
	testing.expect(t, update(surfaces, handle, pixels, 20, 10))
	testing.expect(t, !update(surfaces, handle, pixels[4:], 20, 10), "a pixel is missing")
	testing.expect(t, !update(surfaces, handle, pixels[:19 * 10 * 4], 19, 10), "narrower")
	testing.expect(t, !update(surfaces, handle, pixels[:20 * 9 * 4], 20, 9), "lower")
	testing.expect(t, !update(surfaces, handle, pixels, 10, 20), "turned")
}

// A GIF's label says what a click does: always when it stands still, and only under the pointer or
// the keyboard while it plays. A picture that does not move is clicked too, and has no label. Half
// of a picture has to be in view, or as much as fits into it.
@(test)
testAGIFIsClicked :: proc(t: ^testing.T) {
	test: RowTest
	RowTest_init(&test)
	defer RowTest_destroy(&test)
	surfaces := pictureTextures(test.renderer)
	pixels := make([]u8, 200 * 100 * 4, context.temp_allocator)
	handle := surfaces.create(surfaces.data, pixels, 200, 100)
	defer surfaces.destroy(surfaces.data, handle)
	slice.fill(slice.reinterpret([][4]u8, pixels), [4]u8{0, 200, 0, 255})
	testing.expect(t, surfaces.update(surfaces.data, handle, pixels, 200, 100))
	row := PictureRow {
		state   = .Shown,
		width   = 200,
		height  = 100,
		surface = {handle, 200, 100, 200, 100},
	}
	input := &test.ctx.input
	for motion in PictureMotion {
		row.motion = motion
		input.mouseInWindow = false
		_, picture := RowTest_draw(&test, row, ROW_W)
		middle := ui.Vec2{picture.x + picture.w / 2, picture.y + picture.h / 2}
		// The pixels that took the place of the first ones.
		testing.expect_value(t, RowTest_pixel(&test, middle.x, middle.y), [3]u8{0, 200, 0})
		text := PICTURE_MOTION_TEXTS[motion]
		_, labelled := ui.Automation_findText(test.ctx.automation, text)
		testing.expect_value(t, labelled, motion == .Stands || motion == .Flashes)

		input.mouseInWindow = true
		input.mousePos = middle
		input.mousePressed[.Left], input.mouseDown[.Left] = true, true
		_, _ = RowTest_draw(&test, row, ROW_W)
		_, labelled = ui.Automation_findText(test.ctx.automation, text)
		testing.expect_value(t, labelled, motion != .None)
		testing.expect(t, !test.result.cardClicked)
		ui.Input_reset(input)
		input.mouseReleased[.Left], input.mouseDown[.Left] = true, false
		_, _ = RowTest_draw(&test, row, ROW_W)
		ui.Input_reset(input)
		testing.expect(t, test.result.cardClicked)
		testing.expect_value(t, test.result.cardAction, ui.TRANSCRIPT_PICTURE_CLICK)
	}
	input.mouseInWindow = false
	row.motion = .Plays
	picked := fileCardID(picturesTestRef(1))
	_, _ = RowTest_draw(&test, row, ROW_W, picked = picked)
	_, labelled := ui.Automation_findText(test.ctx.automation, PICTURE_MOTION_TEXTS[.Plays])
	testing.expect(t, labelled, "expected the keyboard to show it as well")

	// Three rows of 100 points and a line with their name, at the end of the transcript.
	seen :: proc(test: ^RowTest, row: PictureRow, height: f32) -> []int {
		ctx := &test.ctx
		lines: [3]TranscriptLine
		for &line, index in lines {
			line.messageID = index + 1
			line.cards = make([]FileCardView, 1, context.temp_allocator)
			line.cards[0].picture = row
		}
		ui.beginFrame(ctx)
		units := transcriptUnits(ctx, lines[:], SERVER_ID, .Room, ROOM)
		result := ui.transcript(ctx, ui.idOf("seen", int(height)), {0, 0, ROW_W, height}, units)
		ui.endFrame(ctx)
		messageIDs := make([dynamic]int, context.temp_allocator)
		for key in result.seenPictures {
			messageID, _ := transcriptUnitDecode(key)
			append(&messageIDs, messageID)
		}
		// Where each of them is, for the check of what flashes (client/flash): in points,
		// with the lowest at the end of the view.
		state := new(State, context.temp_allocator)
		defer delete(state.pictures.loads)
		defer delete(state.pictures.drawn)
		defer delete(state.pictures.halfInView)
		viewPicturesBeginFrame(state, ctx)
		state.pictures.scale = 2
		for messageID in messageIDs {
			append(&state.pictures.loads, PictureLoad{ref = picturesTestRef(messageID)})
		}
		viewTranscriptPictures(state, result, SERVER_ID, .Room, ROOM)
		below := height / 2
		for load in state.pictures.loads {
			space := below - load.top - row.height / 2
			assert(space >= 0 && space < 40, fmt.tprintf("%v below one at %v", space, load.top))
			below = load.top
		}
		return messageIDs[:]
	}
	expectSeen :: proc(t: ^testing.T, got, want: []int, loc := #caller_location) {
		testing.expectf(t, slice.equal(got, want), "expected %v, got %v", want, got, loc = loc)
	}
	expectSeen(t, seen(&test, row, ROW_H), {3, 2, 1})
	expectSeen(t, seen(&test, row, 260), {3, 2})
	expectSeen(t, seen(&test, row, 200), {3})
	// The last one is taller than the view, and fills it.
	row.height = 320
	row.surface.realHeight = 320
	expectSeen(t, seen(&test, row, 150), {3})
}
