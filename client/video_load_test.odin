package client

import "../common"
import "core:fmt"
import "core:strings"
import "core:testing"

// Admin → Video's load (protocol 37, #237, video_load.odin).

// The lines say how many streams run, how much of the budget they use, what the relay sent,
// and whether the budget lowers targets.
@(test)
testVideoLoadLinesDescribeTheLoad :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	{
		facts, scaling, text := videoLoadLines({maxTotalKbps = 100_000})
		assert(facts[0][1] == "None", fmt.tprintf("expected no streams, got %q", facts[0][1]))
		assert(
			facts[2][1] == "0.0 Mbps of 100.0 Mbps (0%)",
			fmt.tprintf("expected an empty budget, got %q", facts[2][1]),
		)
		assert(!scaling && strings.contains(text, "lowers no stream"), "expected no scaling")
	}
	{
		load := common.VideoLoad {
			rooms         = 1,
			cameraStreams = 2,
			screenStreams = 1,
			pausedStreams = 1,
			viewers       = 4,
			maxTotalKbps  = 3000,
			demandKbps    = 6000,
			allocatedKbps = 3000,
			scaledStreams = 2,
			floorStreams  = 1,
			measuredKbps  = 2870,
		}
		facts, scaling, text := videoLoadLines(load)
		expected := [4][2]string {
			{"Streams", "3 streams (2 cameras, 1 screen) in 1 room"},
			{"Viewers", "4 viewers on 2 streams, 1 paused"},
			{"Budget in use", "3000 kbps of 3000 kbps (100%)"},
			{"Sent", "2870 kbps in the last second"},
		}
		assert(facts == expected, fmt.tprintf("expected %v, got %v", expected, facts))
		assert(
			scaling &&
			text ==
				"The budget lowers 2 streams: without it the watched streams would send " +
					"6000 kbps. One is at the lowest rate allowed.",
			fmt.tprintf("expected the scaling sentence, got %q", text),
		)
	}
	{
		unlimited := common.VideoLoad {
			rooms         = 1,
			cameraStreams = 1,
			viewers       = 1,
			allocatedKbps = 1500,
		}
		facts, _, _ := videoLoadLines(unlimited)
		assert(
			facts[2][1] == "1500 kbps (no limit)",
			fmt.tprintf("expected no budget, got %q", facts[2][1]),
		)
	}
}

// ServerAdminVideoLoad becomes VideoLoadReceived, an inconsistent one a protocol error, and
// State keeps the load per server.
@(test)
testVideoLoadReachesState :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	transport := testAdminTransport(951)
	defer ClientServerTransport_deinit(&transport)
	load := common.VideoLoad {
		rooms         = 1,
		cameraStreams = 1,
		viewers       = 2,
		maxTotalKbps  = 3000,
		demandKbps    = 3000,
		allocatedKbps = 3000,
	}
	event := testAdminTranslate(
		&transport,
		.ServerAdminVideoLoad,
		common.ServerAdminVideoLoadPayload{load = load},
	)
	assert(
		event.kind == .VideoLoadReceived && event.videoLoad == load,
		fmt.tprintf("expected the load event, got %v", event.kind),
	)
	bad := testAdminTranslate(
		&transport,
		.ServerAdminVideoLoad,
		common.ServerAdminVideoLoadPayload{load = {cameraStreams = 1, pausedStreams = 2}},
	)
	assert(bad.kind == .ProtocolError, "expected an inconsistent load refused")
	ClientTransportRuntimeEvent_deinit(&bad)

	state := testUpdateStateForServer(testDirectServer(951))
	defer State_deinit(&state)
	_ = State_serverConnection(&state, 951)
	_, before := State_videoLoad(&state, 951)
	assert(!before, "expected no load before the answer")
	State_applyRuntimeEvent(&state, &event)
	ClientTransportRuntimeEvent_deinit(&event)
	kept, ok := State_videoLoad(&state, 951)
	assert(ok && kept == load, fmt.tprintf("expected the load kept, got %v", kept))
	view := buildAdminVideoLoadView(&state, 951)
	assert(view.hasLoad && !view.scaling, "expected the view to show it")
}

// The load is asked for again every VIDEO_LOAD_REFRESH_MS only while Server settings is open on
// an admin's connected server, and the frame loop's wait follows it.
@(test)
testVideoLoadRefreshesWhileSettingsAreOpen :: proc(t: ^testing.T) {
	_ = t
	defer free_all(context.temp_allocator)
	state := testUpdateStateForServer(testDirectServer(952))
	defer State_deinit(&state)
	testApplyConnected(&state, 952, 7)
	connection := State_serverConnection(&state, 952)
	state.video.nowOverrideMS = 10_000
	assert(State_videoLoadNextDeadlineMS(&state) == -1, "expected nothing due while closed")

	state.serverSettings.open = true
	state.serverSettings.serverID = 952
	assert(State_videoLoadNextDeadlineMS(&state) == -1, "expected nothing due for a non-admin")
	connection.isAdmin = true
	assert(State_videoLoadNextDeadlineMS(&state) == 0, "expected the first load due at once")
	assert(State_videoNextDeadlineMS(&state) == 0, "expected the frame loop woken for it")

	State_videoLoadTick(&state)
	assert(
		connection.videoLoadAsked && connection.videoLoadAskedMS == 10_000,
		"expected the tick to ask (or note its failure) now",
	)
	state.video.nowOverrideMS = 10_500
	assert(
		State_videoLoadNextDeadlineMS(&state) == VIDEO_LOAD_REFRESH_MS - 500,
		"expected the next load after the interval",
	)
	State_videoLoadTick(&state)
	assert(connection.videoLoadAskedMS == 10_000, "expected no request inside the interval")
	state.video.nowOverrideMS = 10_000 + VIDEO_LOAD_REFRESH_MS
	assert(State_videoLoadNextDeadlineMS(&state) == 0, "expected the load due again")
	State_videoLoadTick(&state)
	assert(
		connection.videoLoadAskedMS == 10_000 + VIDEO_LOAD_REFRESH_MS,
		"expected the tick to ask again",
	)

	state.serverSettings.open = false
	assert(State_videoLoadNextDeadlineMS(&state) == -1, "expected nothing due once closed")
}
