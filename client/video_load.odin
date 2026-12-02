package client

// The server's video load in Admin → Video (protocol 37, #237). Admins only: the server answers
// ClientAdminVideoLoad with ServerAdminVideoLoad from its router's memory (the streams, their
// viewers, the allocator's egress before and after the budget, and the relay's measured
// egress), or refuses it with "Admin permission required".
//
// - Request: State_requestVideoLoad sends it; the answer (VideoLoadReceived) is kept per server
//   in ServerConnection.videoLoad (State_videoLoad).
// - Refresh: Server settings asks when it opens on an admin's server, and State_videoLoadTick
//   (from State_videoTick) asks again every VIDEO_LOAD_REFRESH_MS while it stays open there;
//   State_videoNextDeadlineMS wakes the frame loop for it. Nothing asks while it is closed.
// - View: buildAdminVideoLoadView turns the load into the lines viewAdminVideo draws.

import "../common"
import "core:fmt"

// How often an open Server settings screen asks for the load again.
VIDEO_LOAD_REFRESH_MS :: 2000

// ── Transport (network worker) ───────────────────────────────────

ClientServerTransport_requestVideoLoad :: proc(transport: ^ClientServerTransport) -> bool {
	return ClientServerTransport_sendEncryptedRuntimeMessage(
		transport,
		.ClientAdminVideoLoad,
		common.ClientAdminVideoLoadPayload{},
	)
}

// ── State (UI thread) ────────────────────────────────────────────

// Asks for the server's video load (admins). The answer arrives as VideoLoadReceived and is
// kept in ServerConnection.videoLoad. Returns "" when the request went out.
State_requestVideoLoad :: proc(state: ^State, serverID: int) -> string {
	transportIndex := State_selectedTransportIndexForServerID(state^, serverID)
	if transportIndex < 0 {
		return "No server transport selected"
	}
	if !State_isServerConnected(state, serverID) {
		return NOT_CONNECTED_MESSAGE
	}
	transport := &state.serverTransports[transportIndex]
	ClientNetworkWorker_lock(state.networkWorker)
	sent := ClientServerTransport_requestVideoLoad(transport)
	ClientNetworkWorker_unlock(state.networkWorker)
	if !sent {
		return "Failed to send the video load request"
	}
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		connection := &state.serverConnections[index]
		connection.videoLoadPending = true
		connection.videoLoadAsked = true
		connection.videoLoadAskedMS = State_videoNowMS(state)
	}
	return ""
}

// The last video load serverID reported, and whether one arrived in this session.
State_videoLoad :: proc(state: ^State, serverID: int) -> (common.VideoLoad, bool) {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 || !state.serverConnections[index].hasVideoLoad {
		return {}, false
	}
	return state.serverConnections[index].videoLoad, true
}

// VideoLoadReceived: keeps the load.
State_videoLoadReceived :: proc(state: ^State, serverID: int, load: common.VideoLoad) {
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return
	}
	connection := &state.serverConnections[index]
	connection.videoLoad = load
	connection.hasVideoLoad = true
	connection.videoLoadPending = false
}

// The server whose load an open Server settings screen shows (an admin's, connected), if any.
@(private = "file")
State_videoLoadWatchedServer :: proc(state: ^State) -> (int, bool) {
	form := &state.serverSettings
	if !form.open || form.serverID == 0 {
		return 0, false
	}
	if !State_isServerAdmin(state, form.serverID) ||
	   !State_isServerConnected(state, form.serverID) {
		return 0, false
	}
	return form.serverID, true
}

// How long until the watched server's load is due again: 0 for now, -1 when nothing watches.
// State_videoNextDeadlineMS bounds the frame loop's wait with it.
State_videoLoadNextDeadlineMS :: proc(state: ^State) -> i64 {
	serverID, watched := State_videoLoadWatchedServer(state)
	if !watched {
		return -1
	}
	index := State_serverConnectionIndex(state^, serverID)
	if index < 0 {
		return -1
	}
	connection := &state.serverConnections[index]
	if !connection.videoLoadAsked {
		return 0
	}
	elapsed := State_videoNowMS(state) - connection.videoLoadAskedMS
	return max(VIDEO_LOAD_REFRESH_MS - elapsed, 0)
}

// From State_videoTick: asks for the load again while Server settings stays open on an admin's
// server. A request that fails to go out waits for the next interval like an answered one.
State_videoLoadTick :: proc(state: ^State) {
	if State_videoLoadNextDeadlineMS(state) != 0 {
		return
	}
	serverID, _ := State_videoLoadWatchedServer(state)
	if len(State_requestVideoLoad(state, serverID)) > 0 {
		if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
			state.serverConnections[index].videoLoadAsked = true
			state.serverConnections[index].videoLoadAskedMS = State_videoNowMS(state)
		}
	}
}

// ── View model ───────────────────────────────────────────────────

// Admin → Video's load lines: a label and its value each.
AdminVideoLoadView :: struct {
	hasLoad: bool,
	pending: bool,
	facts:       [4][2]string, // temp strings
	// Whether the budget lowers some stream's target (shown as a warning), and how (temp).
	scaling:     bool,
	scalingText: string,
}

// A rate for people: kbps below 10 000 (or below unitKbps, so two rates shown together share a
// unit), then Mbps with one decimal.
videoLoadFormatKbps :: proc(
	kbps: int,
	unitKbps := 0,
	allocator := context.temp_allocator,
) -> string {
	if max(kbps, unitKbps) < 10_000 {
		return fmt.aprintf("%d kbps", kbps, allocator = allocator)
	}
	return fmt.aprintf("%.1f Mbps", f64(kbps) / 1000, allocator = allocator)
}

@(private = "file")
videoLoadPlural :: proc(count: int, one, many: string) -> string {
	return fmt.tprintf("%d %s", count, count == 1 ? one : many)
}

// The lines for load (temp strings).
videoLoadLines :: proc(
	load: common.VideoLoad,
) -> (
	facts: [4][2]string,
	scaling: bool,
	scalingText: string,
) {
	streams := load.cameraStreams + load.screenStreams
	if streams == 0 {
		facts[0] = {"Streams", "None"}
	} else {
		facts[0] = {
			"Streams",
			fmt.tprintf(
				"%s (%s, %s) in %s",
				videoLoadPlural(streams, "stream", "streams"),
				videoLoadPlural(load.cameraStreams, "camera", "cameras"),
				videoLoadPlural(load.screenStreams, "screen", "screens"),
				videoLoadPlural(load.rooms, "room", "rooms"),
			),
		}
	}
	viewers := fmt.tprintf(
		"%s on %s",
		videoLoadPlural(load.viewers, "viewer", "viewers"),
		videoLoadPlural(streams - load.pausedStreams, "stream", "streams"),
	)
	if load.pausedStreams > 0 {
		viewers = fmt.tprintf("%s, %d paused", viewers, load.pausedStreams)
	}
	facts[1] = {"Viewers", viewers}
	allocated := videoLoadFormatKbps(load.allocatedKbps)
	if load.maxTotalKbps > 0 {
		percent := load.allocatedKbps * 100 / load.maxTotalKbps
		facts[2] = {
			"Budget in use",
			fmt.tprintf(
				"%s of %s (%d%%)",
				videoLoadFormatKbps(load.allocatedKbps, load.maxTotalKbps),
				videoLoadFormatKbps(load.maxTotalKbps),
				percent,
			),
		}
	} else {
		facts[2] = {"Budget in use", fmt.tprintf("%s (no limit)", allocated)}
	}
	sent := videoLoadFormatKbps(load.measuredKbps)
	facts[3] = {"Sent", fmt.tprintf("%s in the last second", sent)}
	scaling = load.scaledStreams > 0
	if !scaling {
		scalingText = "The budget lowers no stream: every watched stream gets its full target."
		return
	}
	scalingText = fmt.tprintf(
		"The budget lowers %s: without it the watched streams would send %s.",
		videoLoadPlural(load.scaledStreams, "stream", "streams"),
		videoLoadFormatKbps(load.demandKbps),
	)
	if load.floorStreams > 0 {
		scalingText = fmt.tprintf(
			"%s %s at the lowest rate allowed.",
			scalingText,
			load.floorStreams == 1 ? "One is" : fmt.tprintf("%d are", load.floorStreams),
		)
	}
	return
}

buildAdminVideoLoadView :: proc(state: ^State, serverID: int) -> AdminVideoLoadView {
	view: AdminVideoLoadView
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		view.pending = state.serverConnections[index].videoLoadPending
	}
	load, ok := State_videoLoad(state, serverID)
	if !ok {
		return view
	}
	view.hasLoad = true
	view.facts, view.scaling, view.scalingText = videoLoadLines(load)
	return view
}
