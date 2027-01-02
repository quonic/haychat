package client

// Video networking (#89 design 2.1, 3, 8.1, V13-V15, #207): the video session of one voice
// session, the network worker's channel 3 receive path into its receive thread, the encode
// threads' send path, and the video control messages. State and actions are in
// video_state.odin; reassembly and decoding in video_receive.odin; fragmenting, pacing and
// sealing in video_send.odin.
//
// Threads and ownership follow voice (voice_network.odin), all under ClientNetworkWorker_lock:
//   - transport.video (ClientTransportVideoBinding) is written only by the UI thread, with the
//     lock held: the session that may receive this server's fragments and send on channel 3, its
//     room, and the transport session it was made for.
//   - transport.transport.videoReceive is used only by the network worker, in
//     ClientServerTransport_receiveVideoDatagram (inside its service pass, lock held).
//   - transport.transport.videoSend is used by the encode threads of this session's streams,
//     each sealing and sending with the lock held (ClientServerTransport_sendVideoFragment), so
//     there is one live send counter and no video nonce is ever reused. The worker rewrites it on
//     a reconnect and wipes it when a session ends, also under the lock.
//   - The session pointer in the binding is safe to use while holding the lock: the UI thread
//     clears the binding under the lock before it stops the session's threads and frees it
//     (State_videoStopSession).
// Lock order: worker mutex, then the receiver's ring mutex (VideoReceiver_pushFragment). The
// video threads never hold a lock of their own while they wait for the worker mutex.

import "../common"
import "base:runtime"
import "core:fmt"
import "core:os"
import "core:strconv"
import "core:sync"
import "core:time"
import "vendor:ENet"

_ :: fmt
_ :: os
_ :: strconv
_ :: sync

// Video datagrams one ClientServerTransport_serviceEstablishedSession call handles on top of
// the voice budget (a keyframe of a few streams per pass).
CLIENT_VIDEO_DATAGRAMS_PER_SERVICE :: 512

// The video side of one voice session. Heap allocated by State_videoStartSession; must not move.
VideoSession :: struct {
	worker:     ^ClientNetworkWorker,
	transport:  ^ClientServerTransport,
	serverID:   int,
	roomID:     int,
	selfUserID: int,
	// Fixed for the session: an encrypted room's frames are sealed and opened, never plaintext.
	encryption: VoiceEngineEncryption,
	keys:       VideoKeyTable,
	// The frame store pictures go to (State.video.store, which outlives the session).
	store:      ^VideoFrameStore,
	receiver:   VideoReceiver,
	// The rates under the relay's per-session caps (videoSessionPaceRates), fixed for the
	// session, and their buckets, shared by the session's streams; the buckets under the worker
	// lock.
	packetsPerSecond: f64,
	bytesPerSecond:   f64,
	packetPacer: VideoPacer,
	bytePacer:   VideoPacer,
	// The server's caps themselves (ServerAuthSuccess.videoSession).
	limits:      common.VideoSessionLimits,
	// When the session began, on time.tick_now's clock: the screen and its sound both stamp their
	// frames with the time since then (#226).
	startNS:    i64,
	// The sound of others' shared screens (sound_playout.odin).
	sound:      SoundPlayout,
	allocator:  runtime.Allocator,
}

// The session that owns this server's video traffic, and what it was made for.
ClientTransportVideoBinding :: struct {
	session:           ^VideoSession,
	roomID:            int,
	sessionGeneration: u64,
}

// Why a video datagram was not delivered to the receive thread.
ClientVideoReceiveDropReason :: enum u8 {
	Malformed, // short datagram, unknown kind, or larger than any video datagram
	Replayed,
	TooOld,
	BadTag,
	Inactive, // no video key in this session
	FragmentMalformed, // opened, but not a valid ServerVideoFragment
	NotJoined, // no video session bound for this transport session
	WrongRoom, // a fragment for a room other than the session's
	SoundNotPlayed, // the sound of a shared screen while this client listens to none (#226)
	FaultDropped, // the test fault hook dropped it (HAYCHAT_TEST_FAULTS builds only)
	BeforeSession, // channel 3 during the handshake
}

ClientVideoNetworkStats :: struct {
	datagramsReceived:  u64,
	fragmentsDelivered: u64,
	receiveDropped:     [ClientVideoReceiveDropReason]u64,
	datagramsSent:      u64,
	enetDropped:        u64, // of datagramsSent, those ENet never sent (enetdatagram.send)
	sendFailed:         u64,
	nacksSent:          u64, // of datagramsSent, the VideoNacks
}

// Whether transport.video names a session made in the current transport session. Needs the lock.
ClientServerTransport_videoBindingIsLive :: proc(transport: ^ClientServerTransport) -> bool {
	return(
		transport.video.session != nil &&
		transport.video.sessionGeneration == transport.sessionGeneration &&
		transport.connection.status == .Established &&
		transport.transport.phase == .Established \
	)
}

@(private = "file")
videoReceiveDropReasonForOpen :: proc(
	result: common.VideoOpenResult,
) -> ClientVideoReceiveDropReason {
	switch result {
	case .Ok, .Malformed:
		return .Malformed
	case .Replayed:
		return .Replayed
	case .TooOld:
		return .TooOld
	case .BadTag:
		return .BadTag
	case .Inactive:
		return .Inactive
	}
	return .Malformed
}

// Handles one channel 3 datagram of the established session, on the network worker with the
// lock held: open it with the session's video receive state, decode the ServerVideoFragment,
// check the binding and the room, and copy it into the session's inbound ring. Every drop is
// counted and none ends the session. Allocates nothing.
ClientServerTransport_receiveVideoDatagram :: proc(
	transport: ^ClientServerTransport,
	datagram: []u8,
) {
	stats := &transport.videoStats
	stats.datagramsReceived += 1
	plaintext: [common.SERVER_VIDEO_FRAGMENT_MAX_SIZE]u8
	length, openResult := common.openVideoDatagram(
		&transport.transport.videoReceive,
		transport.transport.sessionID,
		datagram,
		plaintext[:],
	)
	if openResult != .Ok {
		stats.receiveDropped[videoReceiveDropReasonForOpen(openResult)] += 1
		return
	}
	fragment, decodeResult := common.decodeServerVideoFragment(plaintext[:length])
	if decodeResult != .Ok {
		stats.receiveDropped[.FragmentMalformed] += 1
		return
	}
	if !ClientServerTransport_videoBindingIsLive(transport) {
		stats.receiveDropped[.NotJoined] += 1
		return
	}
	if int(fragment.roomId) != transport.video.roomID {
		stats.receiveDropped[.WrongRoom] += 1
		return
	}
	session := transport.video.session
	sound := fragment.kind == .ScreenSound
	if sound && !SoundPlayout_isListening(&session.sound) {
		stats.receiveDropped[.SoundNotPlayed] += 1
		return
	}
	arrivedAtNS := time.tick_now()._nsec
	when HAYCHAT_TEST_FAULTS {
		original := fragment.flags & common.VIDEO_FRAGMENT_FLAG_RESENT == 0
		if videoFaultsDrop(&transport.videoFaults, original) {
			stats.receiveDropped[.FaultDropped] += 1
			return
		}
		arrivedAtNS += transport.videoFaults.delayMS * 1_000_000
	}
	if sound {
		_ = SoundPlayout_push(&session.sound, &fragment, f64(arrivedAtNS) / 1e6)
	} else {
		VideoReceiver_pushFragment(&session.receiver, &fragment, arrivedAtNS / 1_000_000)
	}
	stats.fragmentsDelivered += 1
}

// Hands one sealed datagram to ENet (queued, flushed by ClientServerTransport_flushVideo).
// Tests swap it (under videoDatagramSendBridgeTestMutex) to capture datagrams without ENet.
VideoDatagramSendBridge :: #type proc(transport: ^ClientServerTransport, datagram: []u8) -> bool

videoDatagramSendBridge: VideoDatagramSendBridge = ClientServerTransport_sendVideoDatagram

// Queues a sealed datagram on channel 3, unsequenced: a late fragment is worth nothing, so ENet
// must neither retransmit nor reorder it. Every datagram fits one ENet MTU, so ENet never
// fragments it (which would make it reliable). Needs the lock.
ClientServerTransport_sendVideoDatagram :: proc(
	transport: ^ClientServerTransport,
	datagram: []u8,
) -> bool {
	return ClientServerTransport_queueDatagram(transport, STARTUP_AUTH_CHANNEL_VIDEO, datagram)
}

// Sends what the encode thread queued. Needs the lock.
ClientServerTransport_flushVideo :: proc(transport: ^ClientServerTransport) {
	if transport.enetHost != nil {
		ENet.host_flush(transport.enetHost)
		ClientServerTransport_collectENetDrops(transport)
	}
}

// Encodes, seals and queues one fragment with the session's videoSend, into the caller's
// buffers. The caller holds the lock and checked the binding. Allocates nothing.
ClientServerTransport_sendVideoFragment :: proc(
	transport: ^ClientServerTransport,
	fragment: common.ClientVideoFragment,
	plaintext: []u8,
	datagram: []u8,
) -> bool {
	stats := &transport.videoStats
	plaintextLength, encodeOK := common.encodeClientVideoFragment(fragment, plaintext)
	if !encodeOK {
		stats.sendFailed += 1
		return false
	}
	sealedLength, sealOK := common.sealVideoDatagram(
		&transport.transport.videoSend,
		transport.transport.sessionID,
		plaintext[:plaintextLength],
		datagram,
	)
	if !sealOK || !videoDatagramSendBridge(transport, datagram[:sealedLength]) {
		stats.sendFailed += 1
		return false
	}
	stats.datagramsSent += 1
	return true
}

// Sends nack on channel 3 of session's transport while the binding is still this session's,
// under the worker lock, and flushes it: a repair is worth its round trip only. It counts against
// the session's packet and byte limits like a fragment, and is not sent when they are used up.
// Receive thread.
VideoSession_sendNack :: proc(session: ^VideoSession, nack: common.VideoNack) -> bool {
	plaintext: [common.VIDEO_NACK_MAX_SIZE]u8
	datagram: [common.VIDEO_NACK_DATAGRAM_MAX_SIZE]u8
	plaintextLength, encodeOK := common.encodeVideoNack(nack, plaintext[:])
	if !encodeOK {
		return false
	}
	datagramLength := plaintextLength + common.VIDEO_DATAGRAM_OVERHEAD

	ClientNetworkWorker_lock(session.worker)
	defer ClientNetworkWorker_unlock(session.worker)
	transport := session.transport
	if !ClientServerTransport_videoBindingIsLive(transport) || transport.video.session != session {
		return false
	}
	nowNS := time.tick_now()._nsec
	packets, bytes := session.packetsPerSecond, session.bytesPerSecond
	if VideoPacer_waitNS(&session.packetPacer, nowNS, packets, 1) > 0 ||
	   VideoPacer_waitNS(&session.bytePacer, nowNS, bytes, datagramLength) > 0 {
		return false
	}
	_ = VideoPacer_take(&session.packetPacer, nowNS, packets, 1)
	_ = VideoPacer_take(&session.bytePacer, nowNS, bytes, datagramLength)
	stats := &transport.videoStats
	when HAYCHAT_TEST_FAULTS {
		// A lossy network loses what asks for repairs as often as what it asks for.
		if videoFaultsDrop(&transport.videoFaults, false) {
			stats.datagramsSent += 1
			stats.nacksSent += 1
			return true
		}
	}
	sealedLength, sealOK := common.sealVideoNackDatagram(
		&transport.transport.videoSend,
		transport.transport.sessionID,
		plaintext[:plaintextLength],
		datagram[:],
	)
	if !sealOK || !videoDatagramSendBridge(transport, datagram[:sealedLength]) {
		stats.sendFailed += 1
		return false
	}
	stats.datagramsSent += 1
	stats.nacksSent += 1
	ClientServerTransport_flushVideo(transport)
	return true
}

// ── Test faults (HAYCHAT_TEST_FAULTS builds only) ─────────────────

// HAYCHAT_TEST_VIDEO_LOSS=0.05 drops that share of the video datagrams the network worker
// receives (after they opened), as a lossy network would; the harness's `video-loss FRACTION`
// changes it at run time. HAYCHAT_TEST_VIDEO_SEED sets the generator's seed (default 1).
//
// Each datagram is lost by chance, so a few seconds of a stream may lose twice the share that was
// asked for. `video-loss FRACTION even` spreads the loss of the original fragments instead: of 20
// in a row at 0.05 exactly one, at a random place among them. A proof that says what the server
// does at some loss needs that. Repairs and NACKs are lost by chance either way: a repair that
// follows its loss in the same 20 would otherwise always arrive.
//
// HAYCHAT_TEST_VIDEO_DELAY_MS=100 (`video-delay MS`) hands each on that much later: to the relay
// and the receiver the same as a round trip that much longer, since a repair is only ever asked
// for after its original should have arrived.
//
// The harness's `sound-loss FRACTION` drops that share of the sound this client sends, as a lossy
// way to the server would. Without the define none of it is compiled, and ClientVideoFaults is
// empty.
VIDEO_FAULTS_DELAY_MAX_MS :: 2000

when HAYCHAT_TEST_FAULTS {
	VIDEO_FAULTS_MILLION :: 1_000_000

	ClientVideoFaults :: struct {
		initialized: bool,
		// Parts per million, atomic.
		lossPPM:     u64,
		random:      u64,
		// Under the worker lock, as all below.
		delayMS:     i64,
		// Even loss: every original fragment covers lossPPM of an interval of a million, and the
		// one that covers the interval's random place is lost.
		even:        bool,
		covered:     u64,
		place:       u64,
		// Of the sound of a shared screen that this client sends, copies too.
		soundLossPPM: u64,
		soundRandom:  u64,
	}

	videoFaultsInit :: proc(faults: ^ClientVideoFaults) {
		faults.initialized = true
		faults.random = 1
		if text := os.get_env("HAYCHAT_TEST_VIDEO_SEED", context.temp_allocator); len(text) > 0 {
			if value, ok := strconv.parse_u64(text); ok {
				faults.random = value
			} else {
				fmt.eprintfln("video faults: ignoring HAYCHAT_TEST_VIDEO_SEED=%q", text)
			}
		}
		if text := os.get_env("HAYCHAT_TEST_VIDEO_LOSS", context.temp_allocator); len(text) > 0 {
			if value, ok := strconv.parse_f64(text); ok && value >= 0 && value <= 1 {
				sync.atomic_store(&faults.lossPPM, u64(value * VIDEO_FAULTS_MILLION))
			} else {
				fmt.eprintfln("video faults: ignoring HAYCHAT_TEST_VIDEO_LOSS=%q", text)
			}
		}
		text := os.get_env("HAYCHAT_TEST_VIDEO_DELAY_MS", context.temp_allocator)
		if len(text) > 0 {
			value, ok := strconv.parse_i64(text)
			if ok && value >= 0 && value <= VIDEO_FAULTS_DELAY_MAX_MS {
				faults.delayMS = value
			} else {
				fmt.eprintfln("video faults: ignoring HAYCHAT_TEST_VIDEO_DELAY_MS=%q", text)
			}
		}
	}

	// Needs the worker lock. What sound this client sends is lost by chance from now on, by a
	// generator of its own that starts over, so a share of it gives the same losses each time.
	videoFaultsSetSoundLoss :: proc(faults: ^ClientVideoFaults, fraction: f64) {
		faults.soundLossPPM = u64(clamp(fraction, 0, 1) * VIDEO_FAULTS_MILLION)
		faults.soundRandom = 1
	}

	// Whether the next datagram of sound that this client sends is lost. Needs the worker lock.
	videoFaultsDropSound :: proc(faults: ^ClientVideoFaults) -> bool {
		if faults.soundLossPPM == 0 {
			return false
		}
		return videoFaultsNextPPM(&faults.soundRandom) < faults.soundLossPPM
	}

	// Needs the worker lock.
	videoFaultsSetLoss :: proc(faults: ^ClientVideoFaults, fraction: f64, even: bool) {
		sync.atomic_store(&faults.lossPPM, u64(clamp(fraction, 0, 1) * VIDEO_FAULTS_MILLION))
		faults.even = even
		if even {
			faults.covered = 0
			faults.place = videoFaultsRandomPPM(faults)
		}
	}

	// Whether the next datagram is lost: an original fragment, or a repair or NACK. Network
	// worker, lock held.
	videoFaultsDrop :: proc(faults: ^ClientVideoFaults, original: bool) -> bool {
		if !faults.initialized {
			videoFaultsInit(faults)
		}
		loss := sync.atomic_load(&faults.lossPPM)
		if loss == 0 {
			return false
		}
		if !faults.even || !original {
			return videoFaultsRandomPPM(faults) < loss
		}
		start := faults.covered
		end := start + loss
		dropped := faults.place >= start && faults.place < end
		if end >= VIDEO_FAULTS_MILLION {
			// The rest of what it covers is the next interval's.
			end -= VIDEO_FAULTS_MILLION
			faults.place = videoFaultsRandomPPM(faults)
			dropped ||= faults.place < end
		}
		faults.covered = end
		return dropped
	}

	// 0 to 999,999: splitmix64, as voice_faults.odin.
	videoFaultsRandomPPM :: proc(faults: ^ClientVideoFaults) -> u64 {
		return videoFaultsNextPPM(&faults.random)
	}

	videoFaultsNextPPM :: proc(random: ^u64) -> u64 {
		random^ += 0x9E3779B97F4A7C15
		z := random^
		z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
		z = (z ~ (z >> 27)) * 0x94D049BB133111EB
		z = z ~ (z >> 31)
		return z % VIDEO_FAULTS_MILLION
	}
} else {
	ClientVideoFaults :: struct {}
}

// ── Video control messages (CBOR, control channel) ─────────────────

VideoControlRequestKind :: enum u8 {
	Start, // ClientVideoStart
	Stop, // ClientVideoStop
	Subscribe, // ClientVideoSubscribe
	KeyframeRequest, // ClientVideoKeyframeRequest
	ReceiverReport, // ClientVideoReceiverReport
}

VideoControlRequest :: struct {
	kind:            VideoControlRequestKind,
	roomID:          int,
	streamKind:      common.VideoStreamKind,
	// Start.
	streamSessionID: common.VideoStreamSessionID,
	width:           int,
	height:          int,
	fps:             int,
	temporalLayers:  int,
	// Subscribe and KeyframeRequest: the stream's sender.
	userID:          int,
	quality:         common.VideoQuality,
	// ReceiverReport: borrowed for the call.
	reportEntries:   []common.VideoReceiverReportEntry,
}

VideoControlSendBridge :: #type proc(
	transport: ^ClientServerTransport,
	request: VideoControlRequest,
) -> bool

// Tests swap this (under videoControlSendBridgeTestMutex) to observe requests without a live
// session. It runs with the worker lock held, on the UI thread or the receive thread.
videoControlSendBridge: VideoControlSendBridge = ClientServerTransport_sendVideoControl

ClientServerTransport_sendVideoControl :: proc(
	transport: ^ClientServerTransport,
	request: VideoControlRequest,
) -> bool {
	switch request.kind {
	case .Start:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientVideoStart,
			common.ClientVideoStartPayload {
				roomId = request.roomID,
				kind = request.streamKind,
				streamSessionId = request.streamSessionID,
				codec = request.streamKind == .ScreenSound ? .Opus : .VP9,
				width = request.width,
				height = request.height,
				fps = request.fps,
				temporalLayers = request.temporalLayers,
			},
		)
	case .Stop:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientVideoStop,
			common.ClientVideoStopPayload{roomId = request.roomID, kind = request.streamKind},
		)
	case .Subscribe:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientVideoSubscribe,
			common.ClientVideoSubscribePayload {
				roomId = request.roomID,
				userId = request.userID,
				kind = request.streamKind,
				quality = request.quality,
			},
		)
	case .KeyframeRequest:
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientVideoKeyframeRequest,
			common.ClientVideoKeyframeRequestPayload {
				roomId = request.roomID,
				userId = request.userID,
				kind = request.streamKind,
			},
		)
	case .ReceiverReport:
		entries := make([dynamic]common.VideoReceiverReportEntry, 0, len(request.reportEntries))
		defer delete(entries)
		append(&entries, ..request.reportEntries)
		return ClientServerTransport_sendEncryptedRuntimeMessage(
			transport,
			.ClientVideoReceiverReport,
			common.ClientVideoReceiverReportPayload{roomId = request.roomID, entries = entries},
		)
	}
	return false
}

// Sends request through session's transport while the binding is still this session's, under
// the worker lock. Any thread that holds no other video lock.
VideoSession_sendControl :: proc(session: ^VideoSession, request: VideoControlRequest) -> bool {
	ClientNetworkWorker_lock(session.worker)
	defer ClientNetworkWorker_unlock(session.worker)
	transport := session.transport
	if !ClientServerTransport_videoBindingIsLive(transport) || transport.video.session != session {
		return false
	}
	return videoControlSendBridge(transport, request)
}
