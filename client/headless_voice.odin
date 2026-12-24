package client

// Voice in the headless harness (voice-rooms-design.md 5.4, docs/testing-harness.md "Voice"):
// the voice-* commands, and the voice_status and voice_speaking events, which the harness
// derives from State.voice and the engine snapshot rather than from runtime events.
//
// A harness client's engine template starts as a silent source, a null sink and voice
// activity, so it never initialises SDL audio unless a script asks for a device.
// voice-source, voice-sink and the gate mode change the template, which the next join uses: a
// running engine keeps what it opened with (the result says so with "pendingRejoin":true), so
// a script changes them before voice-join, or leaves and joins again. Mute, deafen,
// push-to-talk and the gate mode also reach a running engine at once.

import "../common"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:time"
import "rnnoise"
import SDL "vendor:sdl3"
import "webrtcapm"

// How long voice-flush waits for the voice thread to serve the flush.
HEADLESS_VOICE_FLUSH_TIMEOUT :: 2 * time.Second

HEADLESS_VOICE_STATUS_NAMES := [VoiceSessionStatus]string {
	.Idle        = "idle",
	.Joining     = "joining",
	.Joined      = "joined",
	.Unavailable = "unavailable",
}

HEADLESS_NOISE_SUPPRESSION_NAMES := [VoiceNoiseSuppressionStatus]string {
	.Off         = "off",
	.Active      = "active",
	.Unavailable = "unavailable",
}

HEADLESS_NOISE_BACKEND_NAMES := [VoiceNoiseBackend]string {
	.None    = "none",
	.RNNoise = "rnnoise",
	.WebRTC  = "webrtc",
}

HEADLESS_ECHO_CANCELLATION_NAMES := [VoiceEchoCancellationStatus]string {
	.Off         = "off",
	.Active      = "active",
	.Unavailable = "unavailable",
}

// What the harness last reported about voice, so it can print edges.
HeadlessVoiceTracker :: struct {
	status:          VoiceSessionStatus,
	// What voice_status last said about the microphone, hashed (0 without an engine).
	microphone:      u64,
	// When status became Joined, for voice-stats' joinedMS.
	joinedAt:        time.Tick,
	// #244: when the last voice-join was sent, and how long after it the engine decoded its
	// first received frame (voice-stats' firstDecodeMS; 0 until then).
	joinRequestedAt: time.Tick,
	firstDecodeMS:   f64,
	// The server and room the speaking flags below belong to.
	serverID:        int,
	roomID:          int,
	selfSpeaking:    bool,
	speakingCount:   int,
	speaking:        [VOICE_MAX_SPEAKERS]u32,
	// voice-gate open: push-to-talk mode with the key held for the script.
	gateOpen:        bool,
}

HeadlessVoiceSpeakingEdge :: struct {
	userID:   int,
	speaking: bool,
	isSelf:   bool,
}

// At most every remote speaker stops and as many start, plus this client itself.
HEADLESS_VOICE_MAX_EDGES :: 2 * VOICE_MAX_SPEAKERS + 1

HeadlessVoiceSpeakingEdges :: struct {
	count: int,
	edges: [HEADLESS_VOICE_MAX_EDGES]HeadlessVoiceSpeakingEdge,
}

@(private = "file")
headlessVoiceAddEdge :: proc(edges: ^HeadlessVoiceSpeakingEdges, edge: HeadlessVoiceSpeakingEdge) {
	if edges.count < len(edges.edges) {
		edges.edges[edges.count] = edge
		edges.count += 1
	}
}

// Compares the speaking flags in snapshot (nil when no engine runs, which means nobody is
// heard and this client sends nothing) with the tracker's, records the new ones and returns
// the changes: stops first, then starts, then this client's own edge. A remote speaker's flag
// is its jitter buffer's talk spurt, which ends on the sender's end-of-spurt flag or after 200
// ms without frames, and this client's is whether its gate sends; both already have their own
// hysteresis, so the edges are stable enough to wait on.
headlessVoiceSpeakingUpdate :: proc(
	tracker: ^HeadlessVoiceTracker,
	snapshot: ^VoiceEngineSnapshot,
	selfUserID: int,
) -> (
	edges: HeadlessVoiceSpeakingEdges,
) {
	current: [VOICE_MAX_SPEAKERS]u32
	currentCount := 0
	selfSpeaking := false
	if snapshot != nil {
		for speaker in snapshot.speakers[:snapshot.speakerCount] {
			if speaker.speaking {
				current[currentCount] = speaker.userID
				currentCount += 1
			}
		}
		selfSpeaking = snapshot.transmitting
	}
	for userID in tracker.speaking[:tracker.speakingCount] {
		found := false
		for other in current[:currentCount] {
			found ||= other == userID
		}
		if !found {
			headlessVoiceAddEdge(&edges, {userID = int(userID), speaking = false})
		}
	}
	for userID in current[:currentCount] {
		found := false
		for other in tracker.speaking[:tracker.speakingCount] {
			found ||= other == userID
		}
		if !found {
			headlessVoiceAddEdge(&edges, {userID = int(userID), speaking = true})
		}
	}
	if selfSpeaking != tracker.selfSpeaking {
		headlessVoiceAddEdge(
			&edges,
			{userID = selfUserID, speaking = selfSpeaking, isSelf = true},
		)
	}
	tracker.speaking = current
	tracker.speakingCount = currentCount
	tracker.selfSpeaking = selfSpeaking
	return edges
}

// One speaking edge. userID is the speaker's account (this client's own when self is true).
HeadlessVoiceSpeakingJSON :: struct {
	event:    string,
	serverID: int,
	roomID:   int,
	userID:   int,
	speaking: bool,
	self:     bool,
}

// A change of State.voice.status. roomID is the room voice is in or being joined, or the one
// a reconnect will re-join (wantRoomID) while idle; error is why voice last stopped or failed.
// encrypted (protocol 21) says the room's voice is end-to-end encrypted, and sendGeneration is
// the generation of this client's voice key there (-1 while it has none). microphone is the
// recording device in use ("" without one, and for a source that is none), microphoneError why
// there is none, and microphoneFound says that it was taken muted (voice_microphone.odin). muted is
// what the others see in voice, so it is true without a microphone too (#320).
HeadlessVoiceStatusJSON :: struct {
	event:           string,
	serverID:        int,
	roomID:          int,
	status:          string,
	wantRoomID:      int,
	error:           string,
	encrypted:       bool,
	sendGeneration:  int,
	microphone:      string,
	microphoneError: string,
	microphoneFound: bool,
	muted:           bool,
}

// A voice key event (protocol 21): kind is sent (this client's new key, rotation says why),
// accepted or refused (another participant's key; reason and error say why it was refused),
// requested (this client asked userID) or request_received (userID asked this client).
HeadlessVoiceKeyJSON :: struct {
	event:      string,
	serverID:   int,
	roomID:     int,
	kind:       string,
	userID:     int,
	epoch:      int,
	generation: u32,
	rotation:   string,
	reason:     string,
	error:      string,
}

HEADLESS_VOICE_KEY_KIND_NAMES := [VoiceKeyNoteKind]string {
	.Sent            = "sent",
	.Accepted        = "accepted",
	.Refused         = "refused",
	.Requested       = "requested",
	.RequestReceived = "request_received",
}

headlessRenderVoiceKey :: proc(note: VoiceKeyNote, allocator := context.allocator) -> string {
	result := HeadlessVoiceKeyJSON {
		event      = HEADLESS_EVENT_NAMES[.VoiceKey],
		serverID   = note.serverID,
		roomID     = note.roomID,
		kind       = HEADLESS_VOICE_KEY_KIND_NAMES[note.kind],
		userID     = note.userID,
		epoch      = note.epoch,
		generation = note.generation,
		reason     = VOICE_KEY_REFUSAL_NAMES[note.refusal],
	}
	if note.kind == .Sent {
		result.rotation = VOICE_KEY_ROTATION_NAMES[note.rotation]
	}
	if note.error != .None {
		result.error = fmt.tprintf("%v", note.error)
	}
	return headlessMarshal(result, allocator)
}

headlessRenderVoiceSpeaking :: proc(
	serverID, roomID: int,
	edge: HeadlessVoiceSpeakingEdge,
	allocator := context.allocator,
) -> string {
	return headlessMarshal(
		HeadlessVoiceSpeakingJSON {
			event = HEADLESS_EVENT_NAMES[.VoiceSpeaking],
			serverID = serverID,
			roomID = roomID,
			userID = edge.userID,
			speaking = edge.speaking,
			self = edge.isSelf,
		},
		allocator,
	)
}

headlessRenderVoiceStatus :: proc(
	voice: ^ClientVoiceState,
	allocator := context.allocator,
) -> string {
	sendGeneration := -1
	if voice.e2ee.active && voice.e2ee.hasSendKey {
		sendGeneration = int(voice.e2ee.sendGeneration)
	}
	microphone, problem, found := headlessVoiceMicrophone(voice)
	// Out of voice nobody sees anything, and only the user's own mute goes with the next join.
	inVoice := voice.wantVoiceRoomID != 0
	return headlessMarshal(
		HeadlessVoiceStatusJSON {
			event = HEADLESS_EVENT_NAMES[.VoiceStatus],
			serverID = voice.serverID,
			roomID = voice.roomID,
			status = HEADLESS_VOICE_STATUS_NAMES[voice.status],
			wantRoomID = voice.wantVoiceRoomID,
			error = voice.lastError,
			encrypted = voice.encrypted,
			sendGeneration = sendGeneration,
			microphone = microphone,
			microphoneError = problem,
			microphoneFound = found,
			muted = inVoice ? ClientVoiceState_showsMuted(voice) : voice.muted,
		},
		allocator,
	)
}

// The microphone as voice_status shows it. Borrowed, for this pass of the loop.
@(private = "file")
headlessVoiceMicrophone :: proc(
	voice: ^ClientVoiceState,
) -> (
	name: string,
	problem: string,
	found: bool,
) {
	if voice.engine == nil {
		return
	}
	name = VoiceEngine_microphoneName(voice.engine)
	return name, VoiceEngine_microphoneProblem(voice.engine), len(voice.microphone.found) > 0
}

// SDL's news about audio devices, which the window gets with its other events, while voice uses
// one.
@(private = "file")
headlessPollAudioDevices :: proc(state: ^State) {
	engine := state.voice.engine
	if engine == nil ||
	   engine.config.devices != nil ||
	   (engine.config.source.kind != .Device && engine.config.sink.kind != .Device) {
		return
	}
	SDL.PumpEvents()
	changed := false
	event: SDL.Event
	for SDL.PeepEvents(&event, 1, .GETEVENT, .AUDIO_DEVICE_ADDED, .AUDIO_DEVICE_REMOVED) > 0 {
		voiceSDLDeviceEvent(event)
		changed = true
	}
	if changed {
		State_voiceAudioDevicesChanged(state)
	}
}

// The account this client is on serverID, or 0 when it is not connected there.
@(private = "file")
headlessVoiceSelfUserID :: proc(state: ^State, serverID: int) -> int {
	if index := State_serverConnectionIndex(state^, serverID); index >= 0 {
		return state.serverConnections[index].userID
	}
	return 0
}

// Prints voice_status when State.voice.status or the microphone changed and voice_speaking for
// every edge since the last call. Runs after every applied runtime event and on every pass of the
// loop, so the edges keep coming while a command waits or sleeps.
headlessPollVoice :: proc(harness: ^HeadlessHarness) {
	state := &harness.state
	tracker := &harness.voice
	voice := &state.voice
	headlessPollAudioDevices(state)
	_ = State_voiceDevicesTick(state)
	// Encrypted voice's periodic work, then its notes (protocol 21).
	State_voiceE2EETick(state)
	for note in voice.e2ee.notes {
		line := headlessRenderVoiceKey(note)
		headlessWriteLine(harness, line)
		delete(line)
		headlessRecordEvent(harness, .VoiceKey)
	}
	clear(&voice.e2ee.notes)
	microphone := u64(0)
	if voice.engine != nil {
		name, problem, found := headlessVoiceMicrophone(voice)
		microphone = voiceDeviceNamesHash({name, problem, found ? "found" : ""})
	}
	if voice.status != tracker.status || microphone != tracker.microphone {
		if voice.status == .Joined && voice.status != tracker.status {
			tracker.joinedAt = time.tick_now()
		}
		tracker.status = voice.status
		tracker.microphone = microphone
		line := headlessRenderVoiceStatus(voice)
		headlessWriteLine(harness, line)
		delete(line)
		headlessRecordEvent(harness, .VoiceStatus)
	}

	snapshot: VoiceEngineSnapshot
	snapshotPointer: ^VoiceEngineSnapshot
	if voice.engine != nil {
		snapshot = VoiceEngine_snapshot(voice.engine)
		snapshotPointer = &snapshot
		tracker.serverID = voice.serverID
		tracker.roomID = voice.roomID
		if tracker.joinRequestedAt != {} &&
		   tracker.firstDecodeMS == 0 &&
		   snapshot.stats.framesDecoded > 0 {
			tracker.firstDecodeMS = time.duration_milliseconds(
				time.tick_since(tracker.joinRequestedAt),
			)
		}
	} else if tracker.speakingCount == 0 && !tracker.selfSpeaking {
		return
	}
	edges := headlessVoiceSpeakingUpdate(
		tracker,
		snapshotPointer,
		headlessVoiceSelfUserID(state, tracker.serverID),
	)
	for edge in edges.edges[:edges.count] {
		line := headlessRenderVoiceSpeaking(tracker.serverID, tracker.roomID, edge)
		headlessWriteLine(harness, line)
		delete(line)
		headlessRecordEvent(harness, .VoiceSpeaking)
	}
}

// ── Results ───────────────────────────────────────────────────────

// voice-join and voice-leave: the server and room joined or left (0 when not in voice), and
// the voice status right after the command. A join completes with a voice_participants event
// with recipientJoined true, followed by voice_status "joined".
HeadlessVoiceRoomJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
	roomID:   int,
	status:   string,
}

// voice-source, voice-sink, voice-gate, voice-mute, voice-deafen and voice-ptt: the value
// now set. pendingRejoin is true when an engine is running and keeps its old source or sink
// until the next join.
HeadlessVoiceSettingJSON :: struct {
	ok:            bool,
	cmd:           string,
	value:         string,
	pendingRejoin: bool,
}

HeadlessVoiceSpeakerJSON :: struct {
	userID:         u32,
	// The per-user volume the engine applies to this speaker, in percent (user_voice.odin).
	volumePercent:  int,
	speaking:       bool,
	levelDB:        f32,
	bufferedFrames: int,
	targetDepth:    int,
	jitterMS:       f32,
}

// voice-stats. The flat fields first, for scripts: sent (frames this engine encoded and handed to
// the network), received (frames accepted into the jitter buffers), lost (missing at playout: fec
// + plc + silent - held), fec, plc, held (of plc, those that only waited for a late frame),
// givenBack (frames of background left out to give delay back, #345), late, and the largest
// jitterMS and depth over the current speakers;
// maxGapRun (the longest run of frames inside a spurt heard as neither decoded nor FEC-rebuilt),
// playoutDelayMS and playoutDelayMaxMS (mean and largest wait of a received frame between arrival
// and decoding), and injectedLoss (frames the HAYCHAT_TEST_FAULTS hook dropped; 0 in normal
// builds). Then the engine's full counters (VoiceEngineStats and JitterStats), its speakers, and
// the transport's voice counters (ClientVoiceNetworkStats, read under the worker lock). joinedMS
// is the time since the join completed (0 when not joined).
HeadlessVoiceStatsJSON :: struct {
	ok:                bool,
	cmd:               string,
	status:            string,
	serverID:          int,
	roomID:            int,
	running:           bool,
	joinedMS:          int,
	// #244: ms from the last voice-join to the first received frame decoded (0: none yet),
	// within the harness's 5 ms poll.
	firstDecodeMS:     f64,
	sent:              u64,
	received:          u64,
	lost:              u64,
	fec:               u64,
	plc:               u64,
	held:              u64,
	givenBack:         u64,
	late:              u64,
	jitterMS:          f32,
	depth:             int,
	maxGapRun:         u64,
	playoutDelayMS:    f64,
	playoutDelayMaxMS: f64,
	injectedLoss:      u64,
	inputLevelDB:      f32,
	transmitting:      bool,
	frameSequence:     u32,
	// #170: noise suppression ("off", "active" or "unavailable", from the running engine or
	// else the template and the libraries), why RNNoise did not load, the last denoised frame's
	// speech probability, and the capture stage's time per 20 ms frame in microseconds.
	noiseSuppression:  string,
	noiseError:        string,
	speechProbability: f32,
	denoisedFrames:    u64,
	denoiseMeanUS:     f64,
	denoiseMaxUS:      f64,
	// #171: the suppressor ("none", "rnnoise" or "webrtc"), echo cancellation ("off",
	// "active" or "unavailable") and why WebRTC audio processing did not load; frames AEC3
	// processed and the stage's time on them, render frames (10 ms) fed and their time; and
	// AEC3's own statistics once it has them (hasEchoStats): ERLE and ERL in dB and its delay
	// estimate in ms.
	noiseBackend:      string,
	echoCancellation:  string,
	echoError:         string,
	echoFrames:        u64,
	echoMeanUS:        f64,
	echoMaxUS:         f64,
	renderFrames:      u64,
	renderMeanUS:      f64,
	hasEchoStats:      bool,
	erleDB:            f64,
	erlDB:             f64,
	echoDelayMS:       int,
	engine:            VoiceEngineStats,
	jitter:            JitterStats,
	speakers:          []HeadlessVoiceSpeakerJSON,
	network:           ClientVoiceNetworkStats,
	// Per-user volumes and local mutes stored for serverID, and what the running engine holds
	// for each (voice-volume, voice-mute-user).
	userVoice:         []HeadlessUserVoiceJSON,
	// Protocol 21: encrypted voice's counters.
	e2ee:              HeadlessVoiceE2EEJSON,
}

// voice-stats' encrypted voice counters: whether the engine seals and opens and its send key's
// generation (-1 for none); frames sealed and opened and encoded frames held back without a
// key (sendNoKey); inbound drops by reason; voice keys sent, accepted and refused by reason,
// and key requests sent and received.
HeadlessVoiceE2EEJSON :: struct {
	encrypted:        bool,
	sendGeneration:   int,
	framesSealed:     u64,
	framesOpened:     u64,
	sendNoKey:        u64,
	sequenceRefused:  u64,
	dropNoKey:        u64,
	dropUnknownKeyID: u64,
	dropBadTag:       u64,
	dropNotSealed:    u64,
	dropBadDuration:  u64,
	keysSent:         u64,
	keysAccepted:     u64,
	keysRefused:      map[string]u64,
	requestsSent:     u64,
	requestsReceived: u64,
}

// Fills the encrypted voice counters; keysRefused lists only the reasons that happened.
headlessVoiceE2EEJSON :: proc(
	voice: ^ClientVoiceState,
	snapshot: ^VoiceEngineSnapshot,
	allocator := context.allocator,
) -> HeadlessVoiceE2EEJSON {
	stats := voice.e2ee.stats
	result := HeadlessVoiceE2EEJSON {
		encrypted        = voice.encrypted,
		sendGeneration   = -1,
		keysSent         = stats.sent,
		keysAccepted     = stats.accepted,
		keysRefused      = make(map[string]u64, allocator),
		requestsSent     = stats.requestsSent,
		requestsReceived = stats.requestsReceived,
	}
	for count, refusal in stats.refused {
		if count > 0 {
			result.keysRefused[VOICE_KEY_REFUSAL_NAMES[refusal]] = count
		}
	}
	if snapshot == nil {
		return result
	}
	if snapshot.hasSendKey {
		result.sendGeneration = int(snapshot.sendKeyGeneration)
	}
	e2ee := snapshot.stats.e2ee
	result.encrypted ||= snapshot.encrypted
	result.framesSealed = e2ee.framesSealed
	result.framesOpened = e2ee.framesOpened
	result.sendNoKey = e2ee.sendNoKey
	result.sequenceRefused = e2ee.sequenceRefused
	result.dropNoKey = e2ee.drops[.NoKey]
	result.dropUnknownKeyID = e2ee.drops[.UnknownKeyID]
	result.dropBadTag = e2ee.drops[.BadTag]
	result.dropNotSealed = e2ee.drops[.NotSealed]
	result.dropBadDuration = e2ee.drops[.BadDuration]
	return result
}

// One user's voice playback setting on a server: stored is what the config holds (and the
// next engine starts with), engine what the running engine applies (100 and false when no
// engine runs on that server). voice-volume and voice-mute-user print one; voice-stats lists
// every stored one.
HeadlessUserVoiceJSON :: struct {
	userID:              int,
	volumePercent:       int,
	muted:               bool,
	engineRunning:       bool,
	engineVolumePercent: int,
	engineMuted:         bool,
}

// voice-volume and voice-mute-user: the user's setting after the change.
HeadlessUserVoiceResultJSON :: struct {
	ok:       bool,
	cmd:      string,
	serverID: int,
	// Marshalled flat into this object (json flattens `using _` fields).
	using _:  HeadlessUserVoiceJSON,
}

// voice-flush: the file sink's path and its size once the flush was served. running is false
// when no engine runs; the file was then closed, complete, when the engine stopped.
HeadlessVoiceFlushJSON :: struct {
	ok:      bool,
	cmd:     string,
	path:    string,
	bytes:   i64,
	seconds: f64,
	running: bool,
}

// Fills the stats result from a snapshot and the transport counters. Pure, for tests; the
// speakers slice is allocated with allocator.
headlessVoiceStatsJSON :: proc(
	voice: ^ClientVoiceState,
	snapshot: ^VoiceEngineSnapshot,
	network: ClientVoiceNetworkStats,
	joinedMS: int,
	allocator := context.allocator,
) -> HeadlessVoiceStatsJSON {
	result := HeadlessVoiceStatsJSON {
		ok       = true,
		cmd      = "voice-stats",
		status   = HEADLESS_VOICE_STATUS_NAMES[voice.status],
		serverID = voice.serverID,
		roomID   = voice.roomID,
		joinedMS = joinedMS,
		network  = network,
	}
	status := VoiceNoiseSuppressionStatus.Off
	backend := VoiceNoiseBackend.None
	echo := VoiceEchoCancellationStatus.Off
	template := voice.engineTemplate
	if snapshot != nil && snapshot.running {
		status = snapshot.noiseSuppression
		backend = snapshot.noiseBackend
		echo = snapshot.echoCancellation
	} else {
		if template.noiseSuppression {
			backend = voiceNoiseBackendFor(
				rnnoise.isLoaded(),
				webrtcapm.isLoaded(),
				template.echoCancellation,
				template.noisePreference,
			)
			status = backend == .None ? .Unavailable : .Active
		}
		if template.echoCancellation {
			echo = webrtcapm.isLoaded() ? .Active : .Unavailable
		}
	}
	result.noiseSuppression = HEADLESS_NOISE_SUPPRESSION_NAMES[status]
	result.noiseBackend = HEADLESS_NOISE_BACKEND_NAMES[backend]
	if status == .Unavailable {
		result.noiseError = rnnoise.loadError()
	}
	result.echoCancellation = HEADLESS_ECHO_CANCELLATION_NAMES[echo]
	if echo == .Unavailable {
		result.echoError = webrtcapm.loadError()
	}
	if snapshot == nil {
		return result
	}
	stats := snapshot.stats
	result.echoFrames = stats.framesEchoCancelled
	if stats.framesEchoCancelled > 0 {
		result.echoMeanUS = stats.echoTotalUS / f64(stats.framesEchoCancelled)
	}
	result.echoMaxUS = stats.echoMaxUS
	result.renderFrames = stats.renderFrames
	if stats.renderFrames > 0 {
		result.renderMeanUS = stats.renderTotalUS / f64(stats.renderFrames)
	}
	if snapshot.hasEchoStats {
		echoStats := snapshot.echoStats
		result.hasEchoStats = true
		result.erleDB = echoStats.echoReturnLossEnhancement
		result.erlDB = echoStats.echoReturnLoss
		result.echoDelayMS = int(echoStats.delayMS)
	}
	result.speechProbability = snapshot.speechProbability
	result.denoisedFrames = snapshot.stats.framesDenoised
	if snapshot.stats.framesDenoised > 0 {
		result.denoiseMeanUS = snapshot.stats.denoiseTotalUS / f64(snapshot.stats.framesDenoised)
	}
	result.denoiseMaxUS = snapshot.stats.denoiseMaxUS
	jitter := snapshot.jitter
	result.running = snapshot.running
	result.sent = snapshot.stats.framesSent
	result.received = jitter.received
	result.lost = jitter.fec + jitter.plc + jitter.silent - jitter.held
	result.fec = jitter.fec
	result.plc = jitter.plc
	result.held = jitter.held
	result.givenBack = jitter.givenBack
	result.late = jitter.late
	result.maxGapRun = jitter.maxGapRun
	if snapshot.stats.playoutDelayFrames > 0 {
		result.playoutDelayMS =
			snapshot.stats.playoutDelayTotalMS / f64(snapshot.stats.playoutDelayFrames)
	}
	result.playoutDelayMaxMS = snapshot.stats.playoutDelayMaxMS
	result.injectedLoss = snapshot.stats.faultDropped
	result.inputLevelDB = snapshot.inputLevelDB
	result.transmitting = snapshot.transmitting
	result.frameSequence = snapshot.frameSequence
	result.engine = snapshot.stats
	result.jitter = jitter
	result.speakers = make([]HeadlessVoiceSpeakerJSON, snapshot.speakerCount, allocator)
	for speaker, index in snapshot.speakers[:snapshot.speakerCount] {
		result.speakers[index] = {
			userID         = speaker.userID,
			volumePercent  = headlessVolumePercent(speaker.gain),
			speaking       = speaker.speaking,
			levelDB        = speaker.levelDB,
			bufferedFrames = speaker.bufferedFrames,
			targetDepth    = speaker.targetDepth,
			jitterMS       = speaker.jitterMS,
		}
		result.jitterMS = max(result.jitterMS, speaker.jitterMS)
		result.depth = max(result.depth, speaker.targetDepth)
	}
	return result
}

// A linear gain as a whole percentage.
headlessVolumePercent :: proc(gain: f32) -> int {
	return int(gain * 100 + 0.5)
}

// userID's stored setting on serverID and what the voice engine applies, when one runs there.
headlessUserVoice :: proc(state: ^State, serverID, userID: int) -> HeadlessUserVoiceJSON {
	volume, muted := State_userVoice(state, serverID, userID)
	result := HeadlessUserVoiceJSON {
		userID              = userID,
		volumePercent       = headlessVolumePercent(volume),
		muted               = muted,
		engineVolumePercent = 100,
	}
	if engine := state.voice.engine; engine != nil && state.voice.serverID == serverID {
		gain, engineMuted := VoiceEngine_speakerControl(engine, u32(userID))
		result.engineRunning = true
		result.engineVolumePercent = headlessVolumePercent(gain)
		result.engineMuted = engineMuted
	}
	return result
}

// Every stored setting on serverID, allocated with allocator.
headlessUserVoiceList :: proc(
	state: ^State,
	serverID: int,
	allocator := context.allocator,
) -> []HeadlessUserVoiceJSON {
	server, ok := State_serverConfig(state, serverID)
	if !ok {
		return nil
	}
	list := make([]HeadlessUserVoiceJSON, len(server.user_voice), allocator)
	for entry, index in server.user_voice {
		list[index] = headlessUserVoice(state, serverID, entry.user_id)
	}
	return list
}

// ── Commands ──────────────────────────────────────────────────────

@(private = "file")
headlessVoiceUsage :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	headlessWriteError(harness, command.name, fmt.tprintf("usage: %s", command.command.usage))
}

@(private = "file")
headlessVoiceWriteSetting :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	value: string,
	pendingRejoin := false,
) {
	headlessWriteJSON(
		harness,
		HeadlessVoiceSettingJSON {
			ok = true,
			cmd = command.name,
			value = value,
			pendingRejoin = pendingRejoin,
		},
	)
}

// Parses on or off.
@(private = "file")
headlessParseSwitch :: proc(value: string) -> (on: bool, ok: bool) {
	switch value {
	case "on":
		return true, true
	case "off":
		return false, true
	}
	return false, false
}

headlessCommandVoiceJoin :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	roomID, roomOK := headlessParseNumber(command.args[0])
	if !roomOK || roomID == 0 {
		headlessVoiceUsage(harness, command)
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	harness.voice.joinRequestedAt = time.tick_now()
	harness.voice.firstDecodeMS = 0
	if !State_joinVoice(state, serverID, roomID) {
		message := state.voice.lastError
		if len(message) == 0 {
			message = "failed to join voice"
		}
		headlessWriteError(harness, command.name, message)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessVoiceRoomJSON {
			ok = true,
			cmd = command.name,
			serverID = serverID,
			roomID = roomID,
			status = HEADLESS_VOICE_STATUS_NAMES[state.voice.status],
		},
	)
}

headlessCommandVoiceLeave :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.voice.serverID
	roomID := state.voice.roomID
	State_leaveVoice(state)
	headlessWriteJSON(
		harness,
		HeadlessVoiceRoomJSON {
			ok = true,
			cmd = command.name,
			serverID = serverID,
			roomID = roomID,
			status = HEADLESS_VOICE_STATUS_NAMES[state.voice.status],
		},
	)
}

headlessCommandVoiceSource :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	source, ok := voiceParseSourceSpec(command.args[0])
	if !ok {
		headlessVoiceUsage(harness, command)
		return
	}
	state := &harness.state
	template := state.voice.engineTemplate
	template.source = source
	State_setVoiceEngineTemplate(state, template)
	headlessVoiceWriteSetting(harness, command, command.args[0], state.voice.engine != nil)
}

headlessCommandVoiceSink :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	sink, ok := voiceParseSinkSpec(command.args[0])
	if !ok {
		headlessVoiceUsage(harness, command)
		return
	}
	state := &harness.state
	template := state.voice.engineTemplate
	template.sink = sink
	State_setVoiceEngineTemplate(state, template)
	headlessVoiceWriteSetting(harness, command, command.args[0], state.voice.engine != nil)
}

// voice-noise on|off|rnnoise: noise suppression for the next join and the running engine
// (#170, #171). on is the client's rule (WebRTC's suppressor when WebRTC audio processing
// loads, else RNNoise); rnnoise keeps RNNoise, #170's suppressor, even then. The harness
// starts with it off, so tones stay exactly as sent unless a script asks; the GUI follows the
// voice_noise_suppression setting (on by default). The reply's value is the switch;
// voice-stats says what runs (noiseSuppression, noiseBackend) or why nothing could be loaded.
headlessCommandVoiceNoise :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	preference := VoiceNoisePreference.Auto
	enabled, ok := headlessParseSwitch(command.args[0])
	if command.args[0] == "rnnoise" {
		enabled, ok, preference = true, true, .RNNoise
	}
	if !ok {
		headlessVoiceUsage(harness, command)
		return
	}
	state := &harness.state
	if enabled {
		// Loaded here, so voice-stats can report them before the next join.
		_ = rnnoise.load()
		_ = webrtcapm.load()
	}
	template := state.voice.engineTemplate
	template.noiseSuppression = enabled
	template.noisePreference = preference
	State_setVoiceEngineTemplate(state, template)
	if engine := state.voice.engine; engine != nil {
		VoiceEngine_setNoisePreference(engine, preference)
		VoiceEngine_setNoiseSuppression(engine, enabled)
	}
	headlessVoiceWriteSetting(harness, command, command.args[0])
}

// voice-echo on|off: AEC3 echo cancellation for the next join and the running engine (#171).
// Off in the harness until a script asks, like voice-noise; the GUI follows the
// voice_echo_cancellation setting (on by default). voice-stats says whether it runs
// (echoCancellation) or why WebRTC audio processing could not be loaded (echoError).
headlessCommandVoiceEcho :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	enabled, ok := headlessParseSwitch(command.args[0])
	if !ok {
		headlessVoiceUsage(harness, command)
		return
	}
	state := &harness.state
	if enabled {
		_ = webrtcapm.load()
	}
	template := state.voice.engineTemplate
	template.echoCancellation = enabled
	State_setVoiceEngineTemplate(state, template)
	if engine := state.voice.engine; engine != nil {
		VoiceEngine_setEchoCancellation(engine, enabled)
	}
	headlessVoiceWriteSetting(harness, command, command.args[0])
}

// voice-echo-sim DELAY_MS GAIN | voice-echo-sim off: from the next join, a file or null sink's
// playback comes back into this client's capture DELAY_MS (20..400) later, times GAIN
// (0..2), like a loudspeaker next to the microphone (VoiceEchoSimulation). For proofs of the
// echo canceller without audio devices.
headlessCommandVoiceEchoSim :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	simulation: VoiceEchoSimulation
	if command.args[0] != "off" || command.argCount != 1 {
		delayMS, delayOK := headlessParseNumber(command.args[0])
		gain, gainOK := strconv.parse_f32(command.argCount > 1 ? command.args[1] : "")
		if !delayOK ||
		   !gainOK ||
		   delayMS < VOICE_ECHO_SIMULATION_MIN_DELAY_MS ||
		   delayMS > VOICE_ECHO_SIMULATION_MAX_DELAY_MS ||
		   !(gain > 0 && gain <= VOICE_ECHO_SIMULATION_MAX_GAIN) {
			headlessVoiceUsage(harness, command)
			return
		}
		simulation = {delayMS = delayMS, gain = gain}
	}
	state := &harness.state
	template := state.voice.engineTemplate
	template.echoSimulation = simulation
	State_setVoiceEngineTemplate(state, template)
	value := "off"
	if simulation.gain != 0 {
		value = fmt.tprintf("%d %g", simulation.delayMS, simulation.gain)
	}
	headlessVoiceWriteSetting(harness, command, value, state.voice.engine != nil)
}

// voice-gate vad [THRESHOLD_DB] | ptt | open. open is push-to-talk with the key held for the
// script, so every captured frame is sent (until `voice-ptt up`).
headlessCommandVoiceGate :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	mode: VoiceGateMode
	open := false
	switch command.args[0] {
	case "vad":
		mode = .VoiceActivity
	case "ptt":
		mode = .PushToTalk
	case "open":
		mode = .PushToTalk
		open = true
	case:
		headlessVoiceUsage(harness, command)
		return
	}
	threshold: f32
	if command.argCount > 1 {
		parsed, parsedOK := strconv.parse_f32(command.args[1])
		if mode != .VoiceActivity || !parsedOK || parsed < -100 || parsed >= 0 {
			headlessVoiceUsage(harness, command)
			return
		}
		threshold = parsed
	}
	state := &harness.state
	template := state.voice.engineTemplate
	template.gateMode = mode
	if threshold != 0 {
		template.vadThresholdDB = threshold
	}
	State_setVoiceEngineTemplate(state, template)
	if engine := state.voice.engine; engine != nil {
		VoiceEngine_setGateMode(engine, mode)
		if threshold != 0 {
			VoiceEngine_setVADThreshold(engine, threshold)
		}
	}
	// Leaving open releases the key it held; entering it presses the key.
	if open || harness.voice.gateOpen {
		State_setVoicePushToTalk(state, open)
	}
	harness.voice.gateOpen = open
	headlessVoiceWriteSetting(harness, command, command.args[0])
}

headlessCommandVoiceMute :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	muted, ok := headlessParseSwitch(command.args[0])
	if !ok {
		headlessVoiceUsage(harness, command)
		return
	}
	blocker := State_voiceUnmuteBlocker(&harness.state)
	if !muted && len(blocker) > 0 {
		headlessWriteError(harness, command.name, blocker)
		return
	}
	State_setVoiceMuted(&harness.state, muted)
	headlessVoiceWriteSetting(harness, command, command.args[0])
}

headlessCommandVoiceDeafen :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	deafened, ok := headlessParseSwitch(command.args[0])
	if !ok {
		headlessVoiceUsage(harness, command)
		return
	}
	State_setVoiceDeafened(&harness.state, deafened)
	headlessVoiceWriteSetting(harness, command, command.args[0])
}

headlessCommandVoicePushToTalk :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
) {
	held: bool
	switch command.args[0] {
	case "down":
		held = true
	case "up":
		held = false
	case:
		headlessVoiceUsage(harness, command)
		return
	}
	State_setVoicePushToTalk(&harness.state, held)
	headlessVoiceWriteSetting(harness, command, command.args[0])
}

headlessCommandVoiceStats :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	serverID := state.voice.serverID
	if serverID == 0 {
		serverID = state.selected_server_id
	}
	network: ClientVoiceNetworkStats
	if index := State_selectedTransportIndexForServerID(state^, serverID); index >= 0 {
		// The worker and the voice thread update these under the lock.
		ClientNetworkWorker_lock(state.networkWorker)
		network = state.serverTransports[index].voiceStats
		ClientNetworkWorker_unlock(state.networkWorker)
	}
	snapshot: VoiceEngineSnapshot
	snapshotPointer: ^VoiceEngineSnapshot
	if state.voice.engine != nil {
		snapshot = VoiceEngine_snapshot(state.voice.engine)
		snapshotPointer = &snapshot
	}
	joinedMS := 0
	if state.voice.status == .Joined && harness.voice.joinedAt != {} {
		joinedMS = int(time.duration_milliseconds(time.tick_since(harness.voice.joinedAt)))
	}
	result := headlessVoiceStatsJSON(&state.voice, snapshotPointer, network, joinedMS)
	defer delete(result.speakers)
	result.firstDecodeMS = harness.voice.firstDecodeMS
	result.userVoice = headlessUserVoiceList(state, serverID)
	defer delete(result.userVoice)
	result.e2ee = headlessVoiceE2EEJSON(&state.voice, snapshotPointer)
	defer delete(result.e2ee.keysRefused)
	result.cmd = command.name
	headlessWriteJSON(harness, result)
}

// voice-key-rotate SECONDS: the voice key rotation period of this process (protocol 21, design
// 4.1 step 4), so a proof can see a timed rotation; the GUI keeps VOICE_KEY_ROTATE_SECONDS.
headlessCommandVoiceKeyRotate :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	seconds, ok := headlessParseNumber(command.args[0])
	if !ok || seconds < 1 || seconds > common.VOICE_KEY_ROTATE_SECONDS {
		headlessVoiceUsage(harness, command)
		return
	}
	harness.state.voice.e2ee.rotateSeconds = seconds
	headlessVoiceWriteSetting(harness, command, command.args[0])
}

headlessCommandVoiceFlush :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	state := &harness.state
	engine := state.voice.engine
	sink := engine != nil ? engine.config.sink : state.voice.engineTemplate.sink
	if sink.kind != .File {
		headlessWriteError(
			harness,
			command.name,
			"voice-flush needs a file sink (voice-sink file:PATH)",
		)
		return
	}
	if engine != nil {
		ticket := VoiceEngine_requestSinkFlush(engine)
		start := time.tick_now()
		for VoiceEngine_sinkFlushCompleted(engine) < ticket {
			if time.tick_since(start) >= HEADLESS_VOICE_FLUSH_TIMEOUT ||
			   !sync.atomic_load(&engine.opened) {
				headlessWriteError(harness, command.name, "the voice engine did not flush its sink")
				return
			}
			time.sleep(HEADLESS_POLL_INTERVAL)
		}
	}
	info, statErr := os.stat(sink.path, context.temp_allocator)
	if statErr != nil {
		headlessWriteError(
			harness,
			command.name,
			fmt.tprintf("cannot read the voice sink %s: %v", sink.path, statErr),
		)
		return
	}
	headlessWriteJSON(
		harness,
		HeadlessVoiceFlushJSON {
			ok = true,
			cmd = command.name,
			path = sink.path,
			bytes = info.size,
			seconds = f64(info.size) / f64(VOICE_FRAME_BYTES) * VOICE_FRAME_MS / 1000,
			running = engine != nil,
		},
	)
}

@(private = "file")
headlessWriteUserVoice :: proc(
	harness: ^HeadlessHarness,
	command: ^HeadlessParsedCommand,
	serverID, userID: int,
) {
	result := HeadlessUserVoiceResultJSON {
		ok       = true,
		cmd      = command.name,
		serverID = serverID,
	}
	result.userID = userID
	user := headlessUserVoice(&harness.state, serverID, userID)
	result.volumePercent = user.volumePercent
	result.muted = user.muted
	result.engineRunning = user.engineRunning
	result.engineVolumePercent = user.engineVolumePercent
	result.engineMuted = user.engineMuted
	headlessWriteJSON(harness, result)
}

// voice-volume USER_ID PERCENT: how loud this client plays that user on the selected server,
// 0 to 200 %, through the same action as the Server settings slider. Stored in the server's
// config entry and applied at once to a running engine; local only, the server is not told.
headlessCommandVoiceVolume :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	userID, userOK := headlessParseNumber(command.args[0])
	percent, percentOK := headlessParseNumber(command.args[1], 200)
	if !userOK || userID == 0 || !percentOK {
		headlessVoiceUsage(harness, command)
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	if !State_setUserVoiceVolume(state, serverID, userID, f32(percent) / 100) {
		headlessWriteError(harness, command.name, "could not store the volume for that user")
		return
	}
	headlessWriteUserVoice(harness, command, serverID, userID)
}

// voice-mute-user USER_ID on|off: Mute for me. This client stops playing that user's voice
// (frames are dropped before decoding); the server and the user are not told.
headlessCommandVoiceMuteUser :: proc(harness: ^HeadlessHarness, command: ^HeadlessParsedCommand) {
	userID, userOK := headlessParseNumber(command.args[0])
	muted, mutedOK := headlessParseSwitch(command.args[1])
	if !userOK || userID == 0 || !mutedOK {
		headlessVoiceUsage(harness, command)
		return
	}
	state := &harness.state
	serverID := state.selected_server_id
	if !State_setUserVoiceMuted(state, serverID, userID, muted) {
		headlessWriteError(harness, command.name, "could not store the mute for that user")
		return
	}
	headlessWriteUserVoice(harness, command, serverID, userID)
}
