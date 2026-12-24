package client

// Video send (#89 design 1, 3, 4.3, 6 and 8.1, V14, V16, V22, #207): one local stream's network
// half. The engine core's VideoSender (video_engine.odin) captures and encodes on its own
// threads; each encoded frame comes to videoStreamOnEncoded on the encode thread, which seals it
// end to end in an encrypted room (the key derived from this participant's current voice key),
// cuts it into fragments of at most common.VIDEO_FRAGMENT_PAYLOAD_MAX bytes and sends them on
// channel 3, paced, before it returns: one frame's fragments always go before the next frame's.
//
// Pacing (V22, VideoPacer, pure): a frame's fragments are spread over half its frame interval,
// and a token bucket at VIDEO_PACE_RATE_FACTOR times the server's target (payload bytes, a
// burst of one second, the relay's own stream bucket) holds them back further when a keyframe
// would exceed it; two buckets the session's streams share keep them all under the relay's
// per-session caps, which the server announces (videoSessionPaceRates, #231). The encode thread
// waits; the capture mailbox meanwhile keeps only the newest picture, so a slow link drops
// frames instead of queueing them.
//
// What the server says rules (ServerVideoBitrate, State_videoBitrate): the encoder's target,
// the size and rate caps, and paused. A stream starts paused until the first ServerVideoBitrate,
// so nothing goes out before the server accepted the start; un-pausing makes the next frame a
// keyframe, so every run (and every resumption) begins with one. ServerVideoKeyframeRequest asks
// the encoder for one.
//
// Encrypted rooms (design 6): every fragment carries SEALED and the frame starts with the seal's
// version byte; a frame is never sent unsealed. Without a send key (a new epoch waiting for its
// key, a failed log) frames are dropped, and the first frame once a key is back is preceded by a
// keyframe request, since viewers lost the frames in between. The key switches at the next frame
// whenever the voice key changes (its generation's low byte is the frame's keyId).
//
// A frame larger than one may be is never sent (#351, VideoOversizeGate): the frames after it are
// useless until a keyframe has gone out, so they are not sent either, and the encoder is asked
// for a keyframe. The encoder makes nearly every frame small enough itself (client/vpx); what is
// left is a wrapper library from before it did.
//
// frameNumber counts from 0 per run and never repeats, so (key, nonce) never repeats; the stream
// ends itself (exhausted) before the number would wrap.

import "../common"
import "base:runtime"
import "core:crypto"
import "core:sync"
import "core:time"

VIDEO_PACE_RATE_FACTOR :: 1.5
// A frame's fragments go out over this share of its frame interval.
VIDEO_PACE_SPREAD_NUMERATOR :: 1
VIDEO_PACE_SPREAD_DENOMINATOR :: 2
// The longest the encode thread sleeps at once while pacing, so a stop is seen quickly.
VIDEO_PACE_SLEEP_MAX_MS :: 20
// The rate before the server's first target (paused until then anyway).
VIDEO_PACE_DEFAULT_KBPS :: 1000
// How much of the relay's per-session caps a session uses. The relay's buckets have the same
// rate and burst, so at the caps themselves any datagram that travelled faster than the first
// would find them empty and be dropped; 5% leaves room for 50 ms of such jitter.
VIDEO_SESSION_PACE_SHARE :: 0.95
// How much of the paced rate the encoders' targets may add up to: the rest is for headers,
// fragments that are not full, and frames over the target (videoSessionFitTargets).
VIDEO_SESSION_TARGET_SHARE :: 0.85
// The send rate statistics' window.
VIDEO_SEND_RATE_WINDOW_MS :: 1000

// A token bucket over payload bytes, refilled continuously at a rate per second, with a burst
// of one second's worth (the relay's stream bucket, server/video_relay.odin).
VideoPacer :: struct {
	tokens:      f64,
	lastNS:      i64,
	initialized: bool,
}

@(private = "file")
VideoPacer_refill :: proc(pacer: ^VideoPacer, nowNS: i64, rate: f64) {
	if !pacer.initialized {
		pacer.initialized = true
		pacer.tokens = rate
		pacer.lastNS = nowNS
		return
	}
	elapsed := nowNS - pacer.lastNS
	if elapsed > 0 {
		pacer.tokens = min(rate, pacer.tokens + f64(elapsed) * rate / 1e9)
		pacer.lastNS = nowNS
	}
	// A lower rate shrinks the burst at once.
	pacer.tokens = min(pacer.tokens, rate)
}

// How long until amount bytes may go at rate bytes a second (0: now).
VideoPacer_waitNS :: proc(pacer: ^VideoPacer, nowNS: i64, rate: f64, amount: int) -> i64 {
	VideoPacer_refill(pacer, nowNS, rate)
	missing := f64(amount) - pacer.tokens
	if missing <= 0 || rate <= 0 {
		return 0
	}
	return i64(missing * 1e9 / rate) + 1
}

// Takes amount bytes if they are there.
VideoPacer_take :: proc(pacer: ^VideoPacer, nowNS: i64, rate: f64, amount: int) -> bool {
	VideoPacer_refill(pacer, nowNS, rate)
	if pacer.tokens < f64(amount) {
		return false
	}
	pacer.tokens -= f64(amount)
	return true
}

// The rates (packets and bytes a second, over whole datagrams, with one second's burst) all of a
// session's streams together stay under, for the relay's caps limits (ServerAuthSuccess
// .videoSession, protocol 41). A cap that is not positive is no limit this client can pace to:
// 0, which the buckets pass (the relay's own caps are always positive).
videoSessionPaceRates :: proc(
	limits: common.VideoSessionLimits,
) -> (
	packetsPerSecond: f64,
	bytesPerSecond: f64,
) {
	packetsPerSecond = f64(max(limits.maxPacketsPerSecond, 0)) * VIDEO_SESSION_PACE_SHARE
	bytesPerSecond = f64(max(limits.maxKbps, 0)) * 1000 / 8 * VIDEO_SESSION_PACE_SHARE
	return
}

// The targets the session's streams encode at: the server's (kbps, 0 for a kind that sends
// nothing), scaled down by one factor when together they are more than the session may send.
// Without it the encoder would fill the pacer: a low cap then means a few large frames, each
// waiting seconds, instead of a lower quality (the server lowers a target only for loss, and
// pacing leaves none).
videoSessionFitTargets :: proc(
	targets: [common.VideoStreamKind]int,
	packetsPerSecond, bytesPerSecond: f64,
) -> [common.VideoStreamKind]int {
	total := 0
	for target in targets {
		total += max(target, 0)
	}
	available := max(f64)
	if bytesPerSecond > 0 {
		available = bytesPerSecond
	}
	if packetsPerSecond > 0 {
		available = min(available, packetsPerSecond * common.VIDEO_FRAGMENT_PAYLOAD_MAX)
	}
	availableKbps := available * 8 / 1000 * VIDEO_SESSION_TARGET_SHARE
	if f64(total) <= availableKbps {
		return targets
	}
	fitted: [common.VideoStreamKind]int
	for target, kind in targets {
		if target > 0 {
			fitted[kind] = max(1, int(f64(target) * availableKbps / f64(total)))
		}
	}
	return fitted
}

// The pacer's rate for a target bitrate, in payload bytes a second.
videoPaceRateBytes :: proc(targetKbps: int) -> f64 {
	return f64(max(targetKbps, 1)) * 1000 / 8 * VIDEO_PACE_RATE_FACTOR
}

// When fragment index of count is due, after the frame's first went out at startNS.
videoFragmentDueNS :: proc(startNS: i64, frameIntervalNS: i64, index, count: int) -> i64 {
	if count <= 1 || frameIntervalNS <= 0 {
		return startNS
	}
	spread := frameIntervalNS * VIDEO_PACE_SPREAD_NUMERATOR / VIDEO_PACE_SPREAD_DENOMINATOR
	return startNS + spread * i64(index) / i64(count)
}

// ── Fragmenting (pure) ────────────────────────────────────────────

// The header every fragment of one frame carries (all but fragmentIndex).
VideoFrameHeader :: struct {
	roomID:      int,
	kind:        common.VideoStreamKind,
	flags:       u8,
	layer:       u8,
	codec:       common.VideoCodec,
	frameNumber: u32,
	timestamp:   u32,
}

// Fragment index of a frame of data: its payload slice of data. ok is false past the end, or
// for an empty or oversized frame.
videoFrameFragment :: proc(
	header: VideoFrameHeader,
	data: []u8,
	index: int,
) -> (
	fragment: common.ClientVideoFragment,
	ok: bool,
) {
	count, countOK := common.videoFrameFragmentCount(len(data))
	if !countOK || index < 0 || index >= count {
		return {}, false
	}
	start := index * common.VIDEO_FRAGMENT_PAYLOAD_MAX
	end := min(start + common.VIDEO_FRAGMENT_PAYLOAD_MAX, len(data))
	return common.ClientVideoFragment {
			roomId = u32(header.roomID),
			kind = header.kind,
			flags = header.flags,
			layer = header.layer,
			codec = header.codec,
			frameNumber = header.frameNumber,
			fragmentIndex = u16(index),
			fragmentCount = u16(count),
			timestamp = header.timestamp,
			payload = data[start:end],
		},
		true
}

// The fragment header flags of an encoded frame: its keyframe, layer sync and discardable
// bits as the encoder set them, and SEALED in an encrypted room.
videoFrameFlags :: proc(frame: ^VideoEncodedFrame, sealed: bool) -> u8 {
	flags: u8
	for flag in frame.flags {
		flags |= u8(1) << u8(flag)
	}
	flags &= common.VIDEO_FRAGMENT_FLAG_KEYFRAME |
		common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC |
		common.VIDEO_FRAGMENT_FLAG_DISCARDABLE
	if sealed {
		flags |= common.VIDEO_FRAGMENT_FLAG_SEALED
	}
	return flags
}

// ── Frames that are too large ─────────────────────────────────────

// While frames are too large, a keyframe is asked for at most this often: each is a whole
// picture to encode, for a stream that shows nothing.
VIDEO_OVERSIZE_KEYFRAME_MS :: 500
// When nothing got through for this long, the user is told (State_videoTick).
VIDEO_OVERSIZE_NOTICE_MS :: 3000

// Decides what happens to each encoded frame around one that is too large (pure, encode thread).
VideoOversizeGate :: struct {
	// A frame that all later ones build on was not sent, and no keyframe has gone out since.
	waiting:     bool,
	sinceNS:     i64,
	requested:   bool,
	requestedNS: i64,
	// Frames have been too large for VIDEO_OVERSIZE_NOTICE_MS, and nothing got through.
	stuck:       bool,
}

VideoOversizeVerdict :: enum {
	Send,
	TooLarge,
	// No viewer could decode it: it builds on a frame that was too large.
	Undecodable,
}

// What to do with a frame of size bytes when limit are allowed.
VideoOversizeGate_check :: proc(
	gate: ^VideoOversizeGate,
	size, limit: int,
	keyframe: bool,
	temporalID: int,
	nowNS: i64,
) -> VideoOversizeVerdict {
	if size > limit {
		// Only frames of its own layer or above build on one above the base layer, and those
		// start over with the next period.
		if !gate.waiting && temporalID == 0 {
			gate.waiting = true
			gate.sinceNS = nowNS
		}
		if gate.waiting && nowNS - gate.sinceNS >= VIDEO_OVERSIZE_NOTICE_MS * 1_000_000 {
			gate.stuck = true
		}
		return .TooLarge
	}
	return gate.waiting && !keyframe ? .Undecodable : .Send
}

// Whether to ask the encoder for a keyframe now; true counts as having asked.
VideoOversizeGate_takeRequest :: proc(gate: ^VideoOversizeGate, nowNS: i64) -> bool {
	if !gate.waiting ||
	   gate.requested && nowNS - gate.requestedNS < VIDEO_OVERSIZE_KEYFRAME_MS * 1_000_000 {
		return false
	}
	gate.requested = true
	gate.requestedNS = nowNS
	return true
}

// A keyframe went out whole: viewers can follow again.
VideoOversizeGate_keyframeSent :: proc(gate: ^VideoOversizeGate) {
	gate.waiting = false
	gate.stuck = false
}

// ── The stream sender ─────────────────────────────────────────────

// Counters, written with relaxed atomics on the encode thread.
VideoStreamSendStats :: struct {
	framesSent:      u64,
	keyframesSent:   u64,
	fragmentsSent:   u64,
	bytesSent:       u64, // fragment payload
	// Frames that did not go out whole.
	framesNoKey:     u64, // an encrypted room without a send key
	framesTooLarge:  u64, // larger than a frame may be
	framesUndecodable: u64, // held back after one of those, until a keyframe goes out
	framesSealFailed: u64,
	framesNotJoined: u64, // the session left voice or reconnected
	framesStopped:   u64, // the stream stopped while the frame was being paced
	fragmentsFailed: u64, // sealing or sending a fragment failed
	paceWaits:       u64,
	paceWaitTotalUS: u64,
	// Payload kbit/s over the last VIDEO_SEND_RATE_WINDOW_MS.
	kbps:            int,
}

// One local stream (camera or screen). Allocated by State_videoStartStream; must not move.
VideoStreamSender :: struct {
	session:         ^VideoSession,
	kind:            common.VideoStreamKind,
	streamSessionID: common.VideoStreamSessionID,
	sender:          VideoSender,
	senderOpen:      bool,
	started:         bool,
	// The server's target, the pacer's rate (atomic); set by State_videoBitrate.
	targetKbps:      int,
	stopping:        bool,
	// The frame number would wrap: the owner ends the stream.
	exhausted:       bool,
	// Frames have been too large to send for VIDEO_OVERSIZE_NOTICE_MS (atomic; State_videoTick
	// tells the user).
	tooDetailed:     bool,
	// Tests and the harness (video-forge): this many next frames go out with a clear header
	// field changed after sealing, so receivers in an encrypted room must fail to open them. In
	// a plaintext room they claim to be sealed, so the relay must drop them (UnexpectedSeal).
	forgeFrames:     int,
	// Encode thread only.
	pacer:           VideoPacer,
	paceTimer:       VideoPaceTimer, // opened and closed by the owner
	keyVersion:      u64,
	hasKeyVersion:   bool,
	sendKey:         VoiceEngineKey,
	derived:         VideoDerivedKeys,
	missedKey:       bool,
	oversize:        VideoOversizeGate,
	sealBuffer:      []u8,
	plaintext:       [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8,
	datagram:        [common.VIDEO_DATAGRAM_MAX_SIZE]u8,
	rateWindowNS:    i64,
	rateWindowBytes: u64,
	stats:           VideoStreamSendStats,
	allocator:       runtime.Allocator,
}

@(private = "file")
videoSendAdd :: proc(counter: ^u64, value: u64) {
	sync.atomic_add_explicit(counter, value, .Relaxed)
}

VideoStreamSender_stats :: proc(stream: ^VideoStreamSender) -> VideoStreamSendStats {
	stats: VideoStreamSendStats
	stats.framesSent = sync.atomic_load_explicit(&stream.stats.framesSent, .Relaxed)
	stats.keyframesSent = sync.atomic_load_explicit(&stream.stats.keyframesSent, .Relaxed)
	stats.fragmentsSent = sync.atomic_load_explicit(&stream.stats.fragmentsSent, .Relaxed)
	stats.bytesSent = sync.atomic_load_explicit(&stream.stats.bytesSent, .Relaxed)
	stats.framesNoKey = sync.atomic_load_explicit(&stream.stats.framesNoKey, .Relaxed)
	stats.framesTooLarge = sync.atomic_load_explicit(&stream.stats.framesTooLarge, .Relaxed)
	stats.framesUndecodable = sync.atomic_load_explicit(
		&stream.stats.framesUndecodable,
		.Relaxed,
	)
	stats.framesSealFailed = sync.atomic_load_explicit(&stream.stats.framesSealFailed, .Relaxed)
	stats.framesNotJoined = sync.atomic_load_explicit(&stream.stats.framesNotJoined, .Relaxed)
	stats.framesStopped = sync.atomic_load_explicit(&stream.stats.framesStopped, .Relaxed)
	stats.fragmentsFailed = sync.atomic_load_explicit(&stream.stats.fragmentsFailed, .Relaxed)
	stats.paceWaits = sync.atomic_load_explicit(&stream.stats.paceWaits, .Relaxed)
	stats.paceWaitTotalUS = sync.atomic_load_explicit(&stream.stats.paceWaitTotalUS, .Relaxed)
	stats.kbps = sync.atomic_load_explicit(&stream.stats.kbps, .Relaxed)
	return stats
}

// Changes the clear header of the next count frames after sealing (video-forge).
VideoStreamSender_forge :: proc(stream: ^VideoStreamSender, count: int) {
	sync.atomic_store(&stream.forgeFrames, max(count, 0))
}

VideoStreamSender_setTarget :: proc(stream: ^VideoStreamSender, targetKbps: int) {
	sync.atomic_store(&stream.targetKbps, targetKbps)
	VideoSender_setTargetKbps(&stream.sender, targetKbps)
}

// Takes the current send key when the table moved (encode thread). false: no key.
@(private = "file")
VideoStreamSender_refreshKey :: proc(stream: ^VideoStreamSender) -> bool {
	keys := &stream.session.keys
	version := VideoKeyTable_version(keys)
	if !stream.hasKeyVersion || version != stream.keyVersion {
		crypto.zero_explicit(&stream.sendKey, size_of(stream.sendKey))
		stream.sendKey, stream.keyVersion = VideoKeyTable_copySendKey(keys)
		stream.hasKeyVersion = true
	}
	return stream.sendKey.set
}

// Seals frame into the seal buffer (encrypted rooms). Returns the sealed frame, or nil.
@(private = "file")
VideoStreamSender_seal :: proc(
	stream: ^VideoStreamSender,
	frame: ^VideoEncodedFrame,
	header: VideoFrameHeader,
) -> []u8 {
	if !VideoStreamSender_refreshKey(stream) {
		videoSendAdd(&stream.stats.framesNoKey, 1)
		stream.missedKey = true
		return nil
	}
	if stream.missedKey {
		// Viewers lost the frames without a key: the next frame starts them over.
		stream.missedKey = false
		VideoSender_requestKeyframe(&stream.sender)
	}
	if stream.sealBuffer == nil {
		stream.sealBuffer = make([]u8, common.VIDEO_FRAME_MAX_BYTES, stream.allocator)
	}
	derived := VideoDerivedKeys_get(
		&stream.derived,
		&stream.sendKey,
		stream.streamSessionID,
		stream.kind,
	)
	encryption := &stream.session.encryption
	fields := common.VideoFrameAADFields {
		serverIdentityPublicKey = encryption.serverIdentityPublicKey,
		roomID                  = stream.session.roomID,
		senderUserID            = encryption.selfUserID,
		epoch                   = stream.sendKey.epoch,
		voiceSessionID          = stream.sendKey.voiceSessionID,
		generation              = stream.sendKey.generation,
		streamSessionID         = stream.streamSessionID,
		kind                    = stream.kind,
		codec                   = header.codec,
		frameNumber             = header.frameNumber,
		timestamp               = header.timestamp,
		flags                   = header.flags,
		layer                   = header.layer,
	}
	n, result := common.sealVideoFrame(&derived.key, fields, frame.data, stream.sealBuffer)
	if result != .Ok {
		videoSendAdd(&stream.stats.framesSealFailed, 1)
		return nil
	}
	return stream.sealBuffer[:n]
}

// What to ask of time.sleep to sleep at least duration. On Windows it counts in milliseconds and
// drops the rest: the end of a wait would return at once, and the loop around it, which takes
// the worker lock every time, would spin until the wait is over. Only for a Windows without the
// timer VideoPaceTimer uses.
videoPaceSleepDuration :: proc(
	duration: time.Duration,
	wholeMilliseconds := ODIN_OS == .Windows,
) -> time.Duration {
	if !wholeMilliseconds {
		return duration
	}
	return (duration + time.Millisecond - 1) / time.Millisecond * time.Millisecond
}

@(private = "file")
videoPaceSleep :: proc(stream: ^VideoStreamSender, waitNS: i64) {
	longest := time.Duration(VIDEO_PACE_SLEEP_MAX_MS) * time.Millisecond
	start := time.tick_now()
	VideoPaceTimer_sleep(&stream.paceTimer, min(time.Duration(waitNS), longest))
	videoSendAdd(&stream.stats.paceWaits, 1)
	videoSendAdd(&stream.stats.paceWaitTotalUS, u64(time.tick_since(start) / time.Microsecond))
}

// How long fragment index of a frame must wait, at nowNS, for its time in the frame's spread,
// the stream's bucket and the session's two buckets (0: it may go now). The session's buckets
// are shared by the session's streams and need the worker lock.
@(private = "file")
VideoStreamSender_fragmentWait :: proc(
	stream: ^VideoStreamSender,
	nowNS, startNS, frameIntervalNS: i64,
	index, count, payloadBytes: int,
	rate: f64,
) -> i64 {
	session := stream.session
	dueNS := videoFragmentDueNS(startNS, frameIntervalNS, index, count)
	wait := max(dueNS - nowNS, VideoPacer_waitNS(&stream.pacer, nowNS, rate, payloadBytes))
	wait = max(
		wait,
		VideoPacer_waitNS(&session.packetPacer, nowNS, session.packetsPerSecond, 1),
	)
	datagramBytes := payloadBytes + common.CLIENT_VIDEO_FRAGMENT_HEADER_SIZE +
		common.VIDEO_DATAGRAM_OVERHEAD
	return max(
		wait,
		VideoPacer_waitNS(&session.bytePacer, nowNS, session.bytesPerSecond, datagramBytes),
	)
}

// Sends one frame's fragments, paced, on the encode thread: everything due and within the
// buckets goes out under one worker lock and one flush, then the thread sleeps until the next
// fragment may go.
@(private = "file")
VideoStreamSender_sendFrame :: proc(
	stream: ^VideoStreamSender,
	header: VideoFrameHeader,
	data: []u8,
) -> bool {
	count, countOK := common.videoFrameFragmentCount(len(data))
	if !countOK {
		videoSendAdd(&stream.stats.framesTooLarge, 1)
		return false
	}
	fps := int(stream.sender.encoderConfig.fps)
	frameIntervalNS := i64(1_000_000_000) / i64(max(fps, 1))
	startNS := time.tick_now()._nsec
	session := stream.session
	index := 0
	for index < count {
		if sync.atomic_load(&stream.stopping) {
			videoSendAdd(&stream.stats.framesStopped, 1)
			return false
		}
		rate := videoPaceRateBytes(sync.atomic_load(&stream.targetKbps))
		ClientNetworkWorker_lock(session.worker)
		transport := session.transport
		if !ClientServerTransport_videoBindingIsLive(transport) ||
		   transport.video.session != session {
			ClientNetworkWorker_unlock(session.worker)
			videoSendAdd(&stream.stats.framesNotJoined, 1)
			return false
		}
		nowNS := time.tick_now()._nsec
		waitNS := i64(0)
		sentAny := false
		for index < count {
			fragment, _ := videoFrameFragment(header, data, index)
			payloadBytes := len(fragment.payload)
			waitNS = VideoStreamSender_fragmentWait(
				stream,
				nowNS,
				startNS,
				frameIntervalNS,
				index,
				count,
				payloadBytes,
				rate,
			)
			if waitNS > 0 {
				break
			}
			_ = VideoPacer_take(&stream.pacer, nowNS, rate, payloadBytes)
			_ = VideoPacer_take(&session.packetPacer, nowNS, session.packetsPerSecond, 1)
			_ = VideoPacer_take(
				&session.bytePacer,
				nowNS,
				session.bytesPerSecond,
				payloadBytes + common.CLIENT_VIDEO_FRAGMENT_HEADER_SIZE +
				common.VIDEO_DATAGRAM_OVERHEAD,
			)
			if ClientServerTransport_sendVideoFragment(
				transport,
				fragment,
				stream.plaintext[:],
				stream.datagram[:],
			) {
				videoSendAdd(&stream.stats.fragmentsSent, 1)
				videoSendAdd(&stream.stats.bytesSent, u64(payloadBytes))
				stream.rateWindowBytes += u64(payloadBytes)
				sentAny = true
			} else {
				videoSendAdd(&stream.stats.fragmentsFailed, 1)
			}
			index += 1
		}
		if sentAny {
			ClientServerTransport_flushVideo(transport)
		}
		ClientNetworkWorker_unlock(session.worker)
		if waitNS > 0 {
			videoPaceSleep(stream, waitNS)
		}
	}
	return true
}

// Whether frame may go out, or is too large or builds on one that was. Asks the encoder for a
// keyframe while viewers need one.
@(private = "file")
VideoStreamSender_checkSize :: proc(
	stream: ^VideoStreamSender,
	frame: ^VideoEncodedFrame,
	limit: int,
) -> bool {
	nowNS := time.tick_now()._nsec
	verdict := VideoOversizeGate_check(
		&stream.oversize,
		len(frame.data),
		limit,
		.Keyframe in frame.flags,
		frame.temporalID,
		nowNS,
	)
	switch verdict {
	case .Send:
		return true
	case .TooLarge:
		videoSendAdd(&stream.stats.framesTooLarge, 1)
	case .Undecodable:
		videoSendAdd(&stream.stats.framesUndecodable, 1)
	}
	sync.atomic_store(&stream.tooDetailed, stream.oversize.stuck)
	if VideoOversizeGate_takeRequest(&stream.oversize, nowNS) {
		VideoSender_requestKeyframe(&stream.sender)
	}
	return false
}

// The engine's onEncoded seam, on the encode thread.
videoStreamOnEncoded :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
	stream := (^VideoStreamSender)(userdata)
	if sync.atomic_load(&stream.stopping) {
		return
	}
	if frame.frameNumber == max(u32) {
		// The next number would repeat one: the owner ends the stream.
		sync.atomic_store(&stream.exhausted, true)
		return
	}
	VideoStreamSender_send(stream, frame)
	nowNS := time.tick_now()._nsec
	if stream.rateWindowNS == 0 {
		stream.rateWindowNS = nowNS
	}
	elapsedNS := nowNS - stream.rateWindowNS
	if elapsedNS >= i64(VIDEO_SEND_RATE_WINDOW_MS) * 1_000_000 {
		kbps := int(stream.rateWindowBytes * 8 * 1_000_000 / u64(elapsedNS))
		sync.atomic_store_explicit(&stream.stats.kbps, kbps, .Relaxed)
		stream.rateWindowNS = nowNS
		stream.rateWindowBytes = 0
	}
}

// Checks, seals (encrypted rooms) and sends one frame, or drops it and counts why.
@(private = "file")
VideoStreamSender_send :: proc(stream: ^VideoStreamSender, frame: ^VideoEncodedFrame) {
	encrypted := stream.session.encryption.enabled
	limit := encrypted ? common.VIDEO_E2EE_FRAME_MAX_BYTES : common.VIDEO_FRAME_MAX_BYTES
	if !VideoStreamSender_checkSize(stream, frame, limit) {
		return
	}
	header := VideoFrameHeader {
		roomID      = stream.session.roomID,
		kind        = stream.kind,
		flags       = videoFrameFlags(frame, encrypted),
		layer       = common.makeVideoLayer(
			u8(clamp(frame.temporalID, 0, common.VIDEO_LAYER_ID_MAX)),
			0,
		),
		codec       = .VP9,
		frameNumber = frame.frameNumber,
		timestamp   = frame.timestamp,
	}
	data := frame.data
	if encrypted {
		data = VideoStreamSender_seal(stream, frame, header)
		if data == nil {
			return
		}
	}
	if sync.atomic_load(&stream.forgeFrames) > 0 {
		sync.atomic_sub(&stream.forgeFrames, 1)
		if header.flags & common.VIDEO_FRAGMENT_FLAG_SEALED != 0 {
			// The seal bound the real timestamp; the relay forwards the changed one.
			header.timestamp ~= 1
		} else {
			header.flags |= common.VIDEO_FRAGMENT_FLAG_SEALED
		}
	}
	if VideoStreamSender_sendFrame(stream, header, data) {
		videoSendAdd(&stream.stats.framesSent, 1)
		if header.flags & common.VIDEO_FRAGMENT_FLAG_KEYFRAME != 0 {
			videoSendAdd(&stream.stats.keyframesSent, 1)
			VideoOversizeGate_keyframeSent(&stream.oversize)
			sync.atomic_store(&stream.tooDetailed, false)
		}
	}
}

// Opens the stream's sender on source (taken; closed on failure too), paused until the server's
// first ServerVideoBitrate. The caller starts it with VideoStreamSender_start.
VideoStreamSender_open :: proc(
	stream: ^VideoStreamSender,
	session: ^VideoSession,
	kind: common.VideoStreamKind,
	source: VideoSource,
	config: VideoSenderConfig,
	allocator := context.allocator,
) -> bool {
	stream^ = {}
	stream.session = session
	stream.kind = kind
	stream.allocator = allocator
	sessionID, idOK := common.generateVideoStreamSessionID()
	if !idOK {
		source := source
		VideoSource_close(&source)
		return false
	}
	stream.streamSessionID = sessionID
	senderConfig := config
	senderConfig.kind = kind
	senderConfig.onEncoded = videoStreamOnEncoded
	senderConfig.onEncodedUserdata = stream
	if senderConfig.targetKbps <= 0 {
		senderConfig.targetKbps = VIDEO_PACE_DEFAULT_KBPS
	}
	stream.targetKbps = senderConfig.targetKbps
	if !VideoSender_open(&stream.sender, senderConfig, source, allocator) {
		return false
	}
	stream.senderOpen = true
	VideoPaceTimer_open(&stream.paceTimer)
	VideoSender_setPaused(&stream.sender, true)
	return true
}

VideoStreamSender_start :: proc(stream: ^VideoStreamSender) -> bool {
	if !stream.senderOpen {
		return false
	}
	stream.started = VideoSender_start(&stream.sender)
	return stream.started
}

// Stops the threads (a frame being paced is abandoned) and frees everything, wiping the keys.
VideoStreamSender_close :: proc(stream: ^VideoStreamSender) {
	sync.atomic_store(&stream.stopping, true)
	if stream.senderOpen {
		VideoSender_close(&stream.sender)
		stream.senderOpen = false
	}
	VideoPaceTimer_close(&stream.paceTimer)
	crypto.zero_explicit(&stream.sendKey, size_of(stream.sendKey))
	VideoDerivedKeys_wipe(&stream.derived)
	if stream.sealBuffer != nil {
		crypto.zero_explicit(raw_data(stream.sealBuffer), len(stream.sealBuffer))
		delete(stream.sealBuffer, stream.allocator)
		stream.sealBuffer = nil
	}
}

VideoStreamSender_lastError :: proc(stream: ^VideoStreamSender) -> string {
	return VideoSender_lastError(&stream.sender)
}
