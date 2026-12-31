package client

import "core:fmt"
import "core:slice"
import "core:strings"
import "core:time"

// Harness commands for measurements (#244, docs/plan/2026-12-04-post-quantum.md 7.2): byte
// counters per ENet channel, wall-clock times on every line, and timings taken inside the
// client, where a script polling the output could not resolve them. dev/e2ee-measure.sh uses
// them; docs/testing-harness.md ("Measurements") documents them.

HEADLESS_MEASURE_TIMEOUT :: 20 * time.Second

// What reconnect-latency and dm-history-time watch for, set by headlessHandleRuntimeEvent.
HeadlessMeasureProbe :: struct {
	// Connected events seen since the harness started.
	connectedEvents:   int,
	// dm-history-time: the peer whose pages it waits for, and the last page's facts.
	historyPeerUserID: int,
	historyPages:      int,
	historyCount:      int,
	historyOpened:     int,
	historyHasOlder:   bool,
	historyOldestID:   int,
	uiWork:            HeadlessUIWork,
}

// What headlessDrainEvents did since the last `ui-work reset`: one step is what the window does in
// one frame besides drawing, so a long step is a window that stands still. The lines that the
// harness prints count too.
HeadlessUIWork :: struct {
	steps:     int,
	totalMS:   f64,
	maxMS:     f64,
	over16MS:  int,
	over100MS: int,
}

HeadlessNetChannelJSON :: struct {
	channel:         int,
	name:            string,
	sentPackets:     u64,
	sentBytes:       u64,
	receivedPackets: u64,
	receivedBytes:   u64,
}

// ENet's own totals for the host since connect: what went over UDP, ENet's headers,
// acknowledgements and resends included (UDP and IP headers not).
HeadlessNetWireJSON :: struct {
	sentPackets:     u64,
	sentBytes:       u64,
	receivedPackets: u64,
	receivedBytes:   u64,
}

HeadlessNetStatsJSON :: struct {
	ok:        bool,
	cmd:       string,
	serverID:  int,
	connected: bool,
	channels:  []HeadlessNetChannelJSON,
	total:     HeadlessNetChannelJSON,
	wire:      HeadlessNetWireJSON,
}

HEADLESS_NET_CHANNEL_NAMES := [STARTUP_AUTH_CHANNEL_COUNT]string {
	"unused",
	"control",
	"voice",
	"video",
	"unused",
	"file",
}

// net-stats: bytes and packets the selected server's session sent and received per ENet
// channel since it connected (the counters start over at every connection attempt).
headlessCommandNetStats :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.selected_server_id
	stats: ClientNetStats
	wire: HeadlessNetWireJSON
	connected := false
	if index := State_selectedTransportIndexForServerID(state^, serverID); index >= 0 {
		ClientNetworkWorker_lock(state.networkWorker)
		transport := &state.serverTransports[index]
		stats = transport.netStats
		connected = ClientServerTransport_isConnected(transport)
		if host := transport.enetHost; host != nil {
			wire = {
				sentPackets     = u64(host.totalSentPackets),
				sentBytes       = u64(host.totalSentData),
				receivedPackets = u64(host.totalReceivedPackets),
				receivedBytes   = u64(host.totalReceivedData),
			}
		}
		ClientNetworkWorker_unlock(state.networkWorker)
	}
	channels: [STARTUP_AUTH_CHANNEL_COUNT]HeadlessNetChannelJSON
	total := HeadlessNetChannelJSON {
		channel = -1,
		name    = "total",
	}
	for counters, index in stats.channels {
		channels[index] = HeadlessNetChannelJSON {
			channel         = index,
			name            = HEADLESS_NET_CHANNEL_NAMES[index],
			sentPackets     = counters.sentPackets,
			sentBytes       = counters.sentBytes,
			receivedPackets = counters.receivedPackets,
			receivedBytes   = counters.receivedBytes,
		}
		total.sentPackets += counters.sentPackets
		total.sentBytes += counters.sentBytes
		total.receivedPackets += counters.receivedPackets
		total.receivedBytes += counters.receivedBytes
	}
	headlessWriteJSON(
		harness,
		HeadlessNetStatsJSON {
			ok = true,
			cmd = command.name,
			serverID = serverID,
			connected = connected,
			channels = channels[:],
			total = total,
			wire = wire,
		},
	)
}

HeadlessLineTimesJSON :: struct {
	ok:      bool,
	cmd:     string,
	enabled: bool,
}

// line-times on|off: with on, every line this harness prints (results and events) ends with
// "atMS", the wall clock in milliseconds since the Unix epoch when it was written, so a script
// can time events across client processes on one host.
headlessCommandLineTimes :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	switch command.args[0] {
	case "on":
		harness.lineTimes = true
	case "off":
		harness.lineTimes = false
	case:
		headlessWriteError(harness, command.name, "usage: line-times on|off")
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessLineTimesJSON{ok = true, cmd = command.name, enabled = harness.lineTimes},
	)
}

// The line with "atMS" added before its closing brace, or nil when it is not a JSON object.
headlessStampLine :: proc(line: string) -> string {
	if len(line) < 2 || line[len(line) - 1] != '}' {
		return ""
	}
	atMS := f64(time.time_to_unix_nano(time.now())) / 1e6
	separator := line[len(line) - 2] == '{' ? "" : ","
	return fmt.aprintf("%s%s\"atMS\":%.3f}", line[:len(line) - 1], separator, atMS)
}

// p50, p95, max and mean of a set of samples in milliseconds.
HeadlessMeasureSummary :: struct {
	p50MS:  f64,
	p95MS:  f64,
	maxMS:  f64,
	meanMS: f64,
}

headlessMeasureSummarise :: proc(samples: []f64) -> HeadlessMeasureSummary {
	if len(samples) == 0 {
		return {}
	}
	sorted := slice.clone(samples)
	defer delete(sorted)
	slice.sort(sorted)
	mean := 0.0
	for sample in sorted {
		mean += sample
	}
	at :: proc(sorted: []f64, fraction: f64) -> f64 {
		index := int(fraction * f64(len(sorted) - 1) + 0.5)
		return sorted[clamp(index, 0, len(sorted) - 1)]
	}
	return HeadlessMeasureSummary {
		p50MS = at(sorted, 0.50),
		p95MS = at(sorted, 0.95),
		maxMS = sorted[len(sorted) - 1],
		meanMS = mean / f64(len(sorted)),
	}
}

HeadlessReconnectLatencyJSON :: struct {
	ok:        bool,
	cmd:       string,
	serverID:  int,
	count:     int,
	connected: int,
	using summary: HeadlessMeasureSummary,
}

// reconnect-latency COUNT [PAUSE_MS]: reconnects COUNT times and reports how long each took
// from the request to the connected event (the server's ServerAuthSuccess): ENet's connect,
// the transport handshake and the sign-in. Waits PAUSE_MS (default 200) after each for the
// sign-in's follow-up traffic. The connected events it causes are taken off `wait`'s count.
headlessCommandReconnectLatency :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	count, countOK := headlessParseNumber(command.args[0], 1000)
	pause, pauseOK := 200, true
	if command.argCount > 1 {
		pause, pauseOK = headlessParseNumber(command.args[1], 60_000)
	}
	if !countOK || count == 0 || !pauseOK {
		headlessWriteError(harness, command.name, "usage: reconnect-latency COUNT [PAUSE_MS]")
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	if _, ok := State_selectedTransport(state); !ok {
		headlessWriteError(harness, command.name, "no server is configured")
		return
	}
	samples := make([dynamic]f64, 0, count)
	defer delete(samples)
	for _ in 0 ..< count {
		before := harness.measure.connectedEvents
		started := time.tick_now()
		State_retryConnection(state, serverID)
		for harness.measure.connectedEvents == before &&
		    time.tick_since(started) < HEADLESS_MEASURE_TIMEOUT &&
		    headlessHarnessStopSignal(harness) == 0 {
			headlessDrainEvents(harness)
			time.sleep(HEADLESS_POLL_INTERVAL)
		}
		if harness.measure.connectedEvents == before {
			break
		}
		append(&samples, time.duration_milliseconds(time.tick_since(started)))
		headlessPumpFor(harness, time.Duration(pause) * time.Millisecond)
	}
	harness.pendingEvents[.Connected] = max(0, harness.pendingEvents[.Connected] - len(samples))
	headlessWriteJSON(
		harness,
		HeadlessReconnectLatencyJSON {
			ok = true,
			cmd = command.name,
			serverID = serverID,
			count = count,
			connected = len(samples),
			summary = headlessMeasureSummarise(samples[:]),
		},
	)
}

HeadlessHistoryTimeJSON :: struct {
	ok:          bool,
	cmd:         string,
	serverID:    int,
	peerUserID:  int,
	pages:       int,
	messages:    int,
	// Encrypted messages that opened, as the direct_history lines report them.
	opened:      int,
	totalMS:     f64,
	firstPageMS: f64,
	using page:  HeadlessMeasureSummary,
}

// dm-history-time USER_ID [MAX_PAGES]: loads the direct conversation with USER_ID page by
// page, newest first, until the server has no older page (or MAX_PAGES, default 1000), and
// reports how long each page took from the request until State had applied it (the
// envelopes opened). Each page is also printed as its direct_history event.
headlessCommandDirectHistoryTime :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	peerUserID, peerOK := headlessParseNumber(command.args[0])
	maxPages, maxOK := 1000, true
	if command.argCount > 1 {
		maxPages, maxOK = headlessParseNumber(command.args[1], 100_000)
	}
	if !peerOK || peerUserID == 0 || !maxOK || maxPages == 0 {
		headlessWriteError(harness, command.name, "usage: dm-history-time USER_ID [MAX_PAGES]")
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	probe := &harness.measure
	probe.historyPeerUserID = peerUserID
	defer probe.historyPeerUserID = 0
	samples := make([dynamic]f64, 0, 16)
	defer delete(samples)
	result := HeadlessHistoryTimeJSON {
		ok         = true,
		cmd        = command.name,
		serverID   = serverID,
		peerUserID = peerUserID,
	}
	cursor := 0
	for result.pages < maxPages {
		conversation := ServerDirectCache_conversationCache(
			State_serverDirectCache(state, serverID),
			peerUserID,
		)
		conversation.isLoadingHistory = false
		pagesBefore := probe.historyPages
		started := time.tick_now()
		State_requestDirectHistory(state, serverID, peerUserID, cursor)
		for probe.historyPages == pagesBefore &&
		    time.tick_since(started) < HEADLESS_MEASURE_TIMEOUT &&
		    headlessHarnessStopSignal(harness) == 0 {
			headlessDrainEvents(harness)
			time.sleep(HEADLESS_POLL_INTERVAL)
		}
		if probe.historyPages == pagesBefore {
			headlessWriteError(harness, command.name, "timed out waiting for a history page")
			return
		}
		append(&samples, time.duration_milliseconds(time.tick_since(started)))
		result.pages += 1
		result.messages += probe.historyCount
		result.opened += probe.historyOpened
		if !probe.historyHasOlder || probe.historyCount == 0 {
			break
		}
		cursor = probe.historyOldestID
	}
	for sample in samples {
		result.totalMS += sample
	}
	result.firstPageMS = samples[0]
	result.page = headlessMeasureSummarise(samples[:])
	headlessWriteJSON(harness, result)
}

// Notes a direct history page for dm-history-time, after State applied it.
headlessMeasureSawDirectHistory :: proc(
	harness: ^HeadlessHarness,
	event: ^ClientTransportRuntimeEvent,
) {
	probe := &harness.measure
	if probe.historyPeerUserID == 0 || event.peerUserID != probe.historyPeerUserID {
		return
	}
	probe.historyCount = len(event.directMessages)
	probe.historyHasOlder = event.hasOlder
	probe.historyOpened = 0
	probe.historyOldestID = 0
	for message in event.directMessages {
		if probe.historyOldestID == 0 || message.id < probe.historyOldestID {
			probe.historyOldestID = message.id
		}
		fields := headlessDirectMessageFields(&harness.state, event.serverID, message)
		if fields.encrypted && len(fields.decryptError) == 0 && fields.protection == "encrypted" {
			probe.historyOpened += 1
		}
	}
	probe.historyPages += 1
}

// chat-latency @USER_ID: one direct message of the probe, through the same actions as `dm`.
// Returns false when the message did not go out.
headlessLatencySendDirect :: proc(
	harness: ^HeadlessHarness,
	peerUserID: int,
	content: string,
) -> bool {
	state := &harness.state
	serverID := state.selected_server_id
	conversation := ServerDirectCache_conversationCache(
		State_serverDirectCache(state, serverID),
		peerUserID,
	)
	clear(&conversation.draft)
	append(&conversation.draft, ..transmute([]u8)content)
	State_clearChatStatus(state)
	State_sendDirectMessageTo(state, serverID, peerUserID, nil)
	draft := &ServerDirectCache_conversationCache(
		State_serverDirectCache(state, serverID),
		peerUserID,
	).draft
	sent := len(draft) == 0
	clear(draft)
	return sent
}

// Parses chat-latency's target: ROOM_ID, or @USER_ID for a direct conversation.
headlessLatencyTarget :: proc(value: string) -> (roomID: int, peerUserID: int, ok: bool) {
	if strings.has_prefix(value, "@") {
		peerUserID, ok = headlessParseNumber(value[1:])
		return 0, peerUserID, ok && peerUserID > 0
	}
	roomID, ok = headlessParseNumber(value)
	return roomID, 0, ok && roomID > 0
}

// ── Joining a room with many chains (#79) ────────────────────────

headlessMeasureUIWork :: proc(harness: ^HeadlessHarness, duration: time.Duration) {
	work := &harness.measure.uiWork
	ms := time.duration_milliseconds(duration)
	work.steps += 1
	work.totalMS += ms
	work.maxMS = max(work.maxMS, ms)
	work.over16MS += ms > 16 ? 1 : 0
	work.over100MS += ms > 100 ? 1 : 0
}

HeadlessUIWorkJSON :: struct {
	ok:         bool,
	cmd:        string,
	using work: HeadlessUIWork,
}

headlessCommandUIWork :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	reset := command.argCount > 0 && len(command.args[0]) > 0
	if reset && command.args[0] != "reset" {
		headlessWriteError(harness, command.name, "usage: ui-work [reset]")
		return
	}
	work := harness.measure.uiWork
	if reset {
		harness.measure.uiWork = {}
	}
	headlessWriteJSON(harness, HeadlessUIWorkJSON{ok = true, cmd = command.name, work = work})
}

HeadlessRoomChainsSeedJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
	roomID:   int,
	sent:     int,
}

// Every message goes the normal way, on a new chain: the one before is dropped, as the end of the
// program drops it. Each waits until the server has stored the last.
headlessCommandRoomChainsSeed :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	roomID, roomOK := headlessParseNumber(command.args[0])
	count, countOK := headlessParseNumber(command.args[1], 100_000)
	if !roomOK || roomID == 0 || !countOK || count == 0 {
		headlessWriteError(harness, command.name, "usage: room-chains-seed ROOM_ID COUNT")
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	for number in 0 ..< count {
		RoomChainRoom_dropSending(State_roomChainRoom(state, serverID, roomID))
		text := fmt.tprintf("seed %d", number)
		outcome, reason := State_roomChainsSend(state, serverID, roomID, text)
		if outcome == .Refused || outcome == .GivenBack {
			headlessWriteError(harness, command.name, len(reason) > 0 ? reason : "refused")
			return
		}
		started := time.tick_now()
		for {
			room := State_roomChainRoom(state, serverID, roomID)
			if len(room.queued) == 0 && len(room.inFlight) == 0 {
				break
			}
			if time.tick_since(started) >= HEADLESS_MEASURE_TIMEOUT ||
			   headlessHarnessStopSignal(harness) != 0 {
				headlessWriteError(harness, command.name, "a message was not stored")
				return
			}
			headlessDrainEvents(harness)
			time.sleep(time.Millisecond)
		}
		free_all(context.temp_allocator)
	}
	headlessWriteJSON(
		harness,
		HeadlessRoomChainsSeedJSON {
			ok = true,
			cmd = "room-chains-seed",
			serverID = serverID,
			roomID = roomID,
			sent = count,
		},
	)
}

HeadlessRoomJoinTimeJSON :: struct {
	ok:         bool,
	cmd:        string,
	serverID:   int,
	roomID:     int,
	// Unix times in ms: the member log verified, the newest page came (not yet readable), all of
	// it was readable, and every message was opened.
	joinedAtMS: f64,
	pageAtMS:   f64,
	newestAtMS: f64,
	allAtMS:    f64,
	page:       int, // Messages on the newest page
	items:      int, // What the message sync fetched
	chains:     int, // The room's chains this profile holds
	requested:  int, // Chains it asked the members for in this session
}

// The time runs from outside: a script compares the Unix times with the one of the Add or of the
// sign-in.
headlessCommandRoomJoinTime :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	roomID, roomOK := headlessParseNumber(command.args[0])
	messages, messagesOK := headlessParseNumber(command.args[1])
	timeoutMS, timeoutOK := 60_000, true
	if command.argCount > 2 {
		timeoutMS, timeoutOK = headlessParseNumber(command.args[2], 600_000)
	}
	if !roomOK || roomID == 0 || !messagesOK || messages == 0 || !timeoutOK {
		headlessWriteError(
			harness,
			command.name,
			"usage: room-join-time ROOM_ID MESSAGES [TIMEOUT_MS]",
		)
		return
	}
	nowMS :: proc() -> f64 {
		return f64(time.time_to_unix_nano(time.now())) / 1e6
	}
	state := &harness.state
	serverID := state.selected_server_id
	result := HeadlessRoomJoinTimeJSON {
		cmd      = "room-join-time",
		serverID = serverID,
		roomID   = roomID,
	}
	started := time.tick_now()
	for !result.ok {
		if time.tick_since(started) >= time.Duration(timeoutMS) * time.Millisecond ||
		   headlessHarnessStopSignal(harness) != 0 {
			break
		}
		headlessDrainEvents(harness)
		log := State_findRoomLog(state, serverID, roomID)
		if log == nil || log.status != .Verified {
			time.sleep(HEADLESS_POLL_INTERVAL)
			free_all(context.temp_allocator)
			continue
		}
		if result.joinedAtMS == 0 {
			result.joinedAtMS = nowMS()
			State_requestRoomHistory(state, serverID, roomID, 0)
		}
		cache := ServerRoomCache_roomCache(State_serverRoomCache(state, serverID), roomID)
		if result.newestAtMS == 0 && len(cache.messages) > 0 {
			result.pageAtMS = result.pageAtMS == 0 ? nowMS() : result.pageAtMS
			result.page = len(cache.messages)
			readable := 0
			for entry in cache.messages {
				readable += entry.security.protection == .Encrypted ? 1 : 0
			}
			if readable == len(cache.messages) {
				result.newestAtMS = nowMS()
			}
		}
		serverSync := State_messageSync(state, serverID)
		if serverSync != nil {
			result.items = serverSync.stats.items
			if conversation, ok := serverSync.byKey[{.Room, roomID}];
			   ok && result.newestAtMS != 0 && result.items >= messages {
				result.ok =
					conversation.readTo >= conversation.latest &&
					len(conversation.open) == 0 &&
					len(conversation.leftBehind) == 0
			}
		}
		if result.ok {
			result.allAtMS = nowMS()
		}
		time.sleep(HEADLESS_POLL_INTERVAL)
		free_all(context.temp_allocator)
	}
	result.requested = len(State_roomChainRoom(state, serverID, roomID).requested)
	if e2ee, storeOK := State_e2eeEnsureStore(state, serverID); storeOK && e2ee != nil {
		for chain in e2ee.store.roomChains {
			result.chains += chain.roomID == roomID ? 1 : 0
		}
	}
	headlessWriteJSON(harness, result)
}
