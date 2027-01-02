package client

// Sends the sound of this computer beside the shared screen (#226,
// docs/plan/2027-01-02-shared-sound.md section 4). A thread of its own takes 20 ms at a time from
// the capture's ring, encodes, seals and sends them: the voice thread must not wait for the sound
// of a film, and the picture's encoder for neither.
//
// - Each frame goes out twice (S19), the second time just before the next one: the same bytes,
//   sealed once. The relay lets one of them through. Without room for it in the server's caps each
//   goes once (soundCopyFits).
// - Sound does not wait behind the picture's fragments, but both of the session's pacers count it,
//   so the pictures make room (VideoPacer_charge, videoSessionFitTargets).
// - After one second of complete silence nothing is sent (S8), and while nobody listens the server
//   says so (paused): the capture stays open, and what it delivers is thrown away. A capture that
//   delivers nothing in a silence ends the sound before it at once (SoundFramer_next).
// - A frame's time stamp counts from the video session's start, as the screen's do
//   (VideoSender's timestampBase), so the listener can compare the two. It goes on by 20 ms with
//   each captured frame, sent or not, and is set anew when the capture's own stamps are more than
//   10 ms away.

import "../common"
import "core:crypto"
import "core:mem"
import "core:sync"
import "core:thread"
import "core:time"
import "opus"

SOUND_FRAME_NS :: i64(1e9) / common.VIDEO_SOUND_FRAMES_PER_SECOND
SOUND_FRAME_TICKS :: common.VIDEO_TIMESTAMP_RATE / common.VIDEO_SOUND_FRAMES_PER_SECOND
// How far the capture's stamps may go from the counted ones.
SOUND_STAMP_SLACK_NS :: i64(10_000_000)
// The computer plays nothing any more when the next piece is this much later than one as long as
// the last one would be.
SOUND_QUIET_NS :: i64(40_000_000)
// Nothing is sent after this much silence.
SOUND_SILENCE_FRAMES :: common.VIDEO_SOUND_FRAMES_PER_SECOND
// The loudest sample that still counts as silence: half a step of 16 bits.
SOUND_SILENCE_PEAK :: f32(1.0 / 65536.0)
SOUND_SEND_INTERVAL :: 5 * time.Millisecond
// More frames than these in a second come from no clock that runs near ours. The relay drops them
// (its bucket holds little more at the lowest bitrate), so they stay here. What comes late in one
// piece may go at once.
SOUND_SEND_FRAMES_PER_SECOND :: 1.02 * common.VIDEO_SOUND_FRAMES_PER_SECOND
// The part of each cap that sound may take with its copies (soundCopyFits).
SOUND_COPY_SHARE :: 0.25

// ── What sound costs (pure) ───────────────────────────────────────

// Datagrams and their bytes in a second, as the server's caps for a session count them.
SoundRates :: struct {
	packets: f64,
	bytes:   f64,
}

// The bytes of an Opus packet at a constant kbps.
soundPacketBytes :: proc(kbps: int) -> int {
	return clamp(
		kbps * 1000 / 8 / common.VIDEO_SOUND_FRAMES_PER_SECOND,
		1,
		common.VIDEO_SOUND_PACKET_MAX_BYTES,
	)
}

// The bytes of its datagram: a cap counts all that ENet is given, and no IP and UDP headers.
soundDatagramBytes :: proc(packetBytes: int, sealed: bool) -> int {
	return(
		packetBytes +
		(sealed ? common.VIDEO_E2EE_OVERHEAD : 0) +
		common.CLIENT_VIDEO_FRAGMENT_HEADER_SIZE +
		common.VIDEO_DATAGRAM_OVERHEAD \
	)
}

soundRates :: proc(kbps: int, sealed, twice: bool) -> SoundRates {
	packets := f64(common.VIDEO_SOUND_FRAMES_PER_SECOND) * (twice ? 2 : 1)
	return {packets, packets * f64(soundDatagramBytes(soundPacketBytes(kbps), sealed))}
}

// Whether each frame may go out twice: sound with its copies takes at most a quarter of each of the
// session's caps. A cap that is not positive is none.
soundCopyFits :: proc(kbps: int, sealed: bool, limits: common.VideoSessionLimits) -> bool {
	rates := soundRates(kbps, sealed, true)
	if limits.maxPacketsPerSecond > 0 &&
	   rates.packets > f64(limits.maxPacketsPerSecond) * SOUND_COPY_SHARE {
		return false
	}
	return limits.maxKbps <= 0 || rates.bytes * 8 / 1000 <= f64(limits.maxKbps) * SOUND_COPY_SHARE
}

// ── Frames from pieces (pure) ─────────────────────────────────────

// Cuts the ring's pieces into frames of 20 ms and gives each its time stamp.
SoundFramer :: struct {
	// The start of the video session on time.tick_now's clock.
	originNS:   i64,
	samples:    [SOUND_FRAME_SAMPLES * SOUND_CHANNELS]f32,
	// Of each channel, in samples.
	filled:     int,
	// When the first of them was played.
	stampNS:    i64,
	// Taken of the ring's oldest piece.
	offset:     int,
	// When the last piece was there, and how long it is.
	pieceSeenNS: i64,
	pieceNS:    i64,
	// Something came since the frame of silence that ended the sound before.
	sounding:   bool,
	// The stamp of the whole frame that SoundFramer_next gave, and what the next one's will be.
	timestamp:  i64,
	started:    bool,
}

// Fills samples with the next whole frame of ring. False when there is none at nowNS.
//
// Where the capture delivers nothing while the computer is quiet, a sound ends with what is left of
// it and one frame of silence. Otherwise that rest would wait here, and be heard right before the
// next sound. And without the silence the listener's Opus would go on with the last tone for
// 100 ms: what it makes up when nothing comes follows what came last.
SoundFramer_next :: proc(framer: ^SoundFramer, ring: ^SoundRing, nowNS: i64) -> bool {
	for framer.filled < SOUND_FRAME_SAMPLES {
		piece, ok := SoundRing_peek(ring)
		if !ok {
			quietNS := nowNS - framer.pieceSeenNS - framer.pieceNS
			if !framer.sounding || quietNS <= SOUND_QUIET_NS {
				return false
			}
			if framer.filled == 0 {
				// The rest has gone out.
				framer.sounding = false
				framer.stampNS += SOUND_FRAME_NS
			}
			mem.zero_slice(framer.samples[framer.filled * SOUND_CHANNELS:])
			framer.filled = SOUND_FRAME_SAMPLES
			break
		}
		framer.pieceSeenNS = nowNS
		framer.pieceNS = i64(f64(piece.count) * SOUND_SAMPLE_NS)
		framer.sounding = true
		if framer.offset >= piece.count {
			SoundRing_done(ring)
			framer.offset = 0
			continue
		}
		stampNS := piece.stampNS + i64(f64(framer.offset) * SOUND_SAMPLE_NS)
		if framer.filled == 0 {
			framer.stampNS = stampNS
		} else {
			expected := framer.stampNS + i64(f64(framer.filled) * SOUND_SAMPLE_NS)
			if abs(stampNS - expected) > SOUND_STAMP_SLACK_NS {
				// The computer played nothing in between: this frame ends here.
				mem.zero_slice(framer.samples[framer.filled * SOUND_CHANNELS:])
				framer.filled = SOUND_FRAME_SAMPLES
				break
			}
		}
		count := SoundRing_copy(
			ring,
			piece,
			framer.offset,
			framer.samples[framer.filled * SOUND_CHANNELS:],
		)
		framer.filled += count
		framer.offset += count
	}
	framer.filled = 0
	captured := videoTicksFromNS(framer.stampNS - framer.originNS)
	counted := framer.timestamp + SOUND_FRAME_TICKS
	if !framer.started || abs(captured - counted) > videoTicksFromNS(SOUND_STAMP_SLACK_NS) {
		counted = captured
	}
	framer.started = true
	framer.timestamp = counted
	return true
}

soundIsSilent :: proc(samples: []f32) -> bool {
	for sample in samples {
		if abs(sample) > SOUND_SILENCE_PEAK {
			return false
		}
	}
	return true
}

// ── The sender ────────────────────────────────────────────────────

SoundSendStats :: struct {
	framesCaptured: u64,
	framesSilent:   u64, // not sent after a second of silence
	framesPaused:   u64, // thrown away while nobody listens
	framesTooFast:  u64, // over SOUND_SEND_FRAMES_PER_SECOND
	framesSent:     u64,
	copiesSent:     u64,
	bytesSent:      u64, // payload, copies too
	encodeErrors:   u64,
	framesNoKey:    u64, // an encrypted room without a send key
	framesSealFailed: u64,
	framesNotJoined: u64, // the session left voice or reconnected
	sendsFailed:    u64, // datagrams, copies too
	// HAYCHAT_TEST_FAULTS builds: datagrams lost on purpose (sound-loss), originals and copies.
	framesLost:     u64,
	copiesLost:     u64,
	// There too: how the last packet began before it was sealed, its first byte the highest.
	// dev/sound-proof.sh looks for it in what went over the network.
	lastPacket:     u64,
	encodeTotalUS:  u64,
	encodeMaxUS:    u64,
}

// A frame as it goes out.
SoundPacket :: struct {
	header:  VideoFrameHeader,
	length:  int,
	payload: [common.VIDEO_SOUND_PACKET_MAX_BYTES + common.VIDEO_E2EE_OVERHEAD]u8,
}

// One share's sound. Allocated by State_soundOpenLocal; must not move.
SoundSender :: struct {
	session:         ^VideoSession,
	streamSessionID: common.VideoStreamSessionID,
	capture:         SoundCapture,
	spec:            SoundSourceSpec, // path owned
	thread:          ^thread.Thread,
	// The capture runs (atomic). One that did not open says why in capture.problem.
	open:            bool,
	stopping:        bool, // atomic
	// The server's word (atomic): nobody listens, or it has not answered yet.
	paused:          bool,
	targetKbps:      int, // atomic
	twice:           bool, // atomic
	// Send thread only.
	source:          SoundSource,
	paceTimer:       VideoPaceTimer,
	encoder:         ^opus.Encoder,
	encoderKbps:     int,
	encoderStale:    bool, // what came last was not encoded
	framer:          SoundFramer,
	silentFrames:    int,
	pacer:           VideoPacer, // in frames
	nextFrameNumber: u32,
	packet:          SoundPacket,
	// The last one, until its copy has gone out, which is due at copyAtNS.
	sent:            SoundPacket,
	copyWaits:       bool,
	copyAtNS:        i64,
	keyVersion:      u64,
	hasKeyVersion:   bool,
	sendKey:         VoiceEngineKey,
	derived:         VideoDerivedKeys,
	plaintext:       [common.CLIENT_VIDEO_FRAGMENT_MAX_SIZE]u8,
	datagram:        [common.VIDEO_DATAGRAM_MAX_SIZE]u8,
	stats:           SoundSendStats,
	allocator:       mem.Allocator,
}

@(private = "file")
soundSendAdd :: proc(counter: ^u64, value: u64 = 1) {
	sync.atomic_add_explicit(counter, value, .Relaxed)
}

// A copy of the counters, from any thread.
SoundSender_stats :: proc(sender: ^SoundSender) -> (stats: SoundSendStats) {
	from := mem.slice_data_cast([]u64, mem.ptr_to_bytes(&sender.stats))
	to := mem.slice_data_cast([]u64, mem.ptr_to_bytes(&stats))
	for &counter, index in from {
		to[index] = sync.atomic_load_explicit(&counter, .Relaxed)
	}
	return
}

// Prepares a sender for session; nothing is opened before SoundSender_start (or _open, in tests).
// false without randomness for the stream's ID.
SoundSender_init :: proc(
	sender: ^SoundSender,
	session: ^VideoSession,
	spec: SoundSourceSpec,
	allocator := context.allocator,
) -> bool {
	sender.session = session
	sender.spec = spec
	sender.allocator = allocator
	sender.paused = true
	sender.targetKbps = common.VIDEO_SETTINGS_SOUND_KBPS_MIN
	sender.framer.originNS = session.startNS
	sessionID, ok := common.generateVideoStreamSessionID()
	sender.streamSessionID = sessionID
	return ok
}

// Opens the source and the encoder, on the thread that then steps the sender.
SoundSender_open :: proc(sender: ^SoundSender) -> bool {
	VideoPaceTimer_open(&sender.paceTimer)
	problem := SoundProblem.NoOpus
	if opus.load() {
		sender.encoderKbps = sync.atomic_load(&sender.targetKbps)
		sender.encoder, _ = opus.createSoundEncoder(
			SOUND_SAMPLE_RATE,
			i32(sender.encoderKbps * 1000),
		)
	}
	if sender.encoder != nil {
		sender.source, problem = soundOpenSource(&sender.capture, sender.spec, sender.allocator)
	}
	if problem != .None {
		SoundCapture_fail(&sender.capture, problem)
		return false
	}
	sync.atomic_store(&sender.open, true)
	return true
}

// Releases what SoundSender_open opened, on the same thread.
SoundSender_finish :: proc(sender: ^SoundSender) {
	SoundSource_close(&sender.source)
	opus.destroyEncoder(sender.encoder)
	sender.encoder = nil
	VideoPaceTimer_close(&sender.paceTimer)
	crypto.zero_explicit(&sender.sendKey, size_of(sender.sendKey))
	VideoDerivedKeys_wipe(&sender.derived)
}

@(private = "file")
SoundSender_run :: proc(data: rawptr) {
	sender := (^SoundSender)(data)
	common.setThreadName("hc-sound")
	if SoundSender_open(sender) {
		for !sync.atomic_load(&sender.stopping) {
			nowNS := time.tick_now()._nsec
			SoundSource_poll(&sender.source, nowNS)
			SoundSender_step(sender, nowNS)
			VideoPaceTimer_sleep(&sender.paceTimer, SOUND_SEND_INTERVAL)
		}
	}
	SoundSender_finish(sender)
}

SoundSender_start :: proc(sender: ^SoundSender) -> bool {
	sender.thread = thread.create_and_start_with_data(sender, SoundSender_run, context)
	return sender.thread != nil
}

// Ends the thread and the capture. The sender may be freed then.
SoundSender_stop :: proc(sender: ^SoundSender) {
	sync.atomic_store(&sender.capture.closing, true)
	sync.atomic_store(&sender.stopping, true)
	if sender.thread != nil {
		thread.join(sender.thread)
		thread.destroy(sender.thread)
		sender.thread = nil
	}
}

SoundSender_isOpen :: proc(sender: ^SoundSender) -> bool {
	return sync.atomic_load(&sender.open)
}

// What the server said (ServerVideoBitrate), from the UI thread.
SoundSender_setTarget :: proc(sender: ^SoundSender, kbps: int, twice, paused: bool) {
	sync.atomic_store(&sender.targetKbps, kbps)
	sync.atomic_store(&sender.twice, twice)
	sync.atomic_store(&sender.paused, paused)
}

// Sends all that the capture has delivered by nowNS, and a copy that is due.
SoundSender_step :: proc(sender: ^SoundSender, nowNS: i64) {
	for SoundFramer_next(&sender.framer, &sender.capture.rings[.Send], nowNS) {
		soundSendAdd(&sender.stats.framesCaptured)
		if SoundSender_wantsFrame(sender, nowNS) && SoundSender_encode(sender) {
			SoundSender_deliver(sender, &sender.packet, nowNS)
		} else {
			sender.encoderStale = true
		}
	}
	if sender.copyWaits && nowNS >= sender.copyAtNS {
		SoundSender_deliver(sender, nil, nowNS)
	}
}

// Whether the framer's frame is one to send.
@(private = "file")
SoundSender_wantsFrame :: proc(sender: ^SoundSender, nowNS: i64) -> bool {
	if soundIsSilent(sender.framer.samples[:]) {
		sender.silentFrames += 1
	} else {
		sender.silentFrames = 0
	}
	if sync.atomic_load(&sender.paused) {
		soundSendAdd(&sender.stats.framesPaused)
		return false
	}
	if sender.silentFrames > SOUND_SILENCE_FRAMES {
		soundSendAdd(&sender.stats.framesSilent)
		return false
	}
	if !VideoPacer_take(&sender.pacer, nowNS, SOUND_SEND_FRAMES_PER_SECOND, 1) {
		soundSendAdd(&sender.stats.framesTooFast)
		return false
	}
	return true
}

// Encodes and seals the framer's frame into packet.
@(private = "file")
SoundSender_encode :: proc(sender: ^SoundSender) -> bool {
	kbps := sync.atomic_load(&sender.targetKbps)
	if kbps != sender.encoderKbps &&
	   opus.encoderSetBitrate(sender.encoder, i32(kbps * 1000)) == opus.OK {
		sender.encoderKbps = kbps
	}
	if sender.encoderStale {
		// It would take the last frame that it saw for the one before this.
		_ = opus.encoderReset(sender.encoder)
		sender.encoderStale = false
	}
	encrypted := sender.session.encryption.enabled
	packet := &sender.packet
	encoded: [common.VIDEO_SOUND_PACKET_MAX_BYTES]u8
	defer if encrypted {
		crypto.zero_explicit(&encoded, size_of(encoded))
	}
	started := time.tick_now()
	length := opus.encodeFloat(
		sender.encoder,
		sender.framer.samples[:],
		encoded[:],
		SOUND_CHANNELS,
	)
	elapsedUS := u64(time.duration_microseconds(time.tick_since(started)))
	soundSendAdd(&sender.stats.encodeTotalUS, elapsedUS)
	if elapsedUS > sync.atomic_load_explicit(&sender.stats.encodeMaxUS, .Relaxed) {
		sync.atomic_store_explicit(&sender.stats.encodeMaxUS, elapsedUS, .Relaxed)
	}
	if length <= 0 {
		soundSendAdd(&sender.stats.encodeErrors)
		return false
	}
	when HAYCHAT_TEST_FAULTS {
		beginning: [8]u8
		copy(beginning[:], encoded[:length])
		sync.atomic_store_explicit(
			&sender.stats.lastPacket,
			u64(transmute(u64be)beginning),
			.Relaxed,
		)
	}
	packet.header = VideoFrameHeader {
		roomID      = sender.session.roomID,
		kind        = .ScreenSound,
		codec       = .Opus,
		frameNumber = sender.nextFrameNumber,
		timestamp   = u32(sender.framer.timestamp & 0xffff_ffff),
	}
	if !encrypted {
		packet.length = copy(packet.payload[:], encoded[:length])
		return true
	}
	packet.header.flags = common.VIDEO_FRAGMENT_FLAG_SEALED
	if !SoundSender_refreshKey(sender) {
		soundSendAdd(&sender.stats.framesNoKey)
		return false
	}
	sealed, ok := videoSealFrame(
		sender.session,
		&sender.sendKey,
		&sender.derived,
		sender.streamSessionID,
		packet.header,
		encoded[:length],
		packet.payload[:],
	)
	if !ok {
		soundSendAdd(&sender.stats.framesSealFailed)
		return false
	}
	packet.length = len(sealed)
	return true
}

// Takes the current send key when the table moved. false: no key.
@(private = "file")
SoundSender_refreshKey :: proc(sender: ^SoundSender) -> bool {
	keys := &sender.session.keys
	if version := VideoKeyTable_version(keys);
	   !sender.hasKeyVersion || version != sender.keyVersion {
		crypto.zero_explicit(&sender.sendKey, size_of(sender.sendKey))
		sender.sendKey, sender.keyVersion = VideoKeyTable_copySendKey(keys)
		sender.hasKeyVersion = true
	}
	return sender.sendKey.set
}

// Sends the last frame's copy, if it still waits, and then packet, if there is one. Its number is
// used up from then on, whatever comes of it: nothing may be sealed twice under one.
@(private = "file")
SoundSender_deliver :: proc(sender: ^SoundSender, packet: ^SoundPacket, nowNS: i64) {
	session := sender.session
	if packet != nil {
		sender.nextFrameNumber += 1
	}
	copyWaited := sender.copyWaits
	sender.copyWaits = false
	ClientNetworkWorker_lock(session.worker)
	defer ClientNetworkWorker_unlock(session.worker)
	transport := session.transport
	if !ClientServerTransport_videoBindingIsLive(transport) || transport.video.session != session {
		soundSendAdd(&sender.stats.framesNotJoined)
		return
	}
	if copyWaited {
		SoundSender_put(sender, transport, &sender.sent, true, nowNS)
	}
	if packet != nil {
		SoundSender_put(sender, transport, packet, false, nowNS)
		if sync.atomic_load(&sender.twice) {
			sender.sent = packet^
			sender.copyWaits = true
			sender.copyAtNS = nowNS + SOUND_FRAME_NS
		}
	}
	ClientServerTransport_flushVideo(transport)
}

// Queues one datagram. Needs the worker lock.
@(private = "file")
SoundSender_put :: proc(
	sender: ^SoundSender,
	transport: ^ClientServerTransport,
	packet: ^SoundPacket,
	again: bool,
	nowNS: i64,
) {
	session := sender.session
	VideoPacer_charge(&session.packetPacer, nowNS, session.packetsPerSecond, 1)
	VideoPacer_charge(
		&session.bytePacer,
		nowNS,
		session.bytesPerSecond,
		packet.length +
		common.CLIENT_VIDEO_FRAGMENT_HEADER_SIZE +
		common.VIDEO_DATAGRAM_OVERHEAD,
	)
	stats := &sender.stats
	when HAYCHAT_TEST_FAULTS {
		if videoFaultsDropSound(&transport.videoFaults) {
			soundSendAdd(again ? &stats.copiesLost : &stats.framesLost)
			return
		}
	}
	fragment, _ := videoFrameFragment(packet.header, packet.payload[:packet.length], 0)
	if !ClientServerTransport_sendVideoFragment(
		transport,
		fragment,
		sender.plaintext[:],
		sender.datagram[:],
	) {
		soundSendAdd(&stats.sendsFailed)
		return
	}
	soundSendAdd(again ? &stats.copiesSent : &stats.framesSent)
	soundSendAdd(&stats.bytesSent, u64(packet.length))
}
