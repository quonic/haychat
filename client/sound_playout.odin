package client

// Plays the sound of others' shared screens (#226, docs/plan/2027-01-02-shared-sound.md section
// 4). Who listens to what is State's (sound_state.odin); here it becomes samples:
//
//   network worker --inbound ring--> voice thread: open, buffer (sound_buffer.odin), decode,
//                                    converter at the steered speed --> VoiceEngine's output
//
// The voice thread does all of it, so it alone writes the echo canceller's reference, which has no
// lock. It gets at the playout through VoiceEngine_bindSound, and only while this client listens
// to something: for everybody else a turn of the voice thread costs one atomic load. Decoders and
// streams are made when a sound begins; a frame allocates nothing.
//
// The UI thread writes the list of sounds under controlMutex and bumps its version, and reads the
// statistics under statsMutex. The ring has one writer, the worker, and one reader, without a lock.

import "../common"
import "base:runtime"
import "core:crypto"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:time"
import "opus"
import SDL "vendor:sdl3"

// As many sounds are heard at once; State refuses more with a sentence.
SOUND_LISTENS_MAX :: 4
// 640 ms of that many sounds.
SOUND_INBOUND_CAPACITY :: 128
// Of the NACKs that the relay takes in a second, all sounds together ask for 20 %, by a pacer of
// the voice thread's own, and the pictures for what is left of their 90 (videoNackRate).
SOUND_NACK_RATE :: 0.2 * common.VIDEO_NACKS_PER_SECOND

// One sound this client listens to.
SoundListen :: struct {
	userID:          int,
	streamSessionID: common.VideoStreamSessionID,
	gain:            f32,
}

SoundInboundFrame :: struct {
	senderUserID: u32,
	number:       u32,
	stamp:        u32,
	flags:        u8,
	arrivedMS:    f64,
	length:       int,
	payload:      [common.VIDEO_SOUND_PACKET_MAX_BYTES + common.VIDEO_E2EE_OVERHEAD]u8,
}

// Why a frame was not played.
SoundDropReason :: enum u8 {
	NotSealed, // in an encrypted room
	Sealed, // in one without encryption
	OpenFailed,
	NoKey,
	BadPacket, // not 20 ms of Opus
}

SoundPlayStats :: struct {
	userID:          int,
	streamSessionID: common.VideoStreamSessionID,
	playing:         bool,
	frames:          u64, // that came, before any check
	bytes:           u64,
	drops:           [SoundDropReason]u64,
	nacksSent:       u64,
	decodeErrors:    u64,
	delayMS:         f64, // the buffer's, as it is
	wantedMS:        f64, // ... and as it should be
	latenessMS:      f64,
	rttMS:           f64,
	ratio:           f64,
	earlyMS:         f64, // ahead of the picture (negative: behind)
	hasEarly:        bool,
	using buffer:    SoundBufferStats,
}

// One sound while it is listened to. The voice thread's, after the UI thread made the room.
SoundPlayer :: struct {
	active:    bool,
	// Another one each time, so that the engine sees when a place has a new sound.
	serial:    u64,
	listen:    SoundListen,
	buffer:    SoundBuffer,
	decoder:   ^opus.Decoder,
	// Changes the speed a little (SoundBuffer_steer). Bound to no device, but SDL frees it with its
	// audio, so it does not outlive the engine that plays (SoundPlayout_release).
	converter: ^SDL.AudioStream,
	ratio:     f32,
	derived:   VideoDerivedKeys,
	file:      ^os.File,
	stats:     SoundPlayStats,
}

// What listening needs, made the first time.
SoundPlayoutBuffers :: struct {
	inbound: [SOUND_INBOUND_CAPACITY]SoundInboundFrame,
	players: [SOUND_LISTENS_MAX]SoundPlayer,
	pcm:     [SOUND_FRAME_SAMPLES * SOUND_CHANNELS]f32,
	opened:  [common.VIDEO_SOUND_PACKET_MAX_BYTES + common.VIDEO_E2EE_OVERHEAD]u8,
}

// The picture of a listened user's screen that was decoded last, from the receive thread.
SoundPicture :: struct {
	userID: u32, // atomic
	// Its time stamp (the high half) and when it was there, in ms of time.tick_now (atomic).
	shown:  u64,
}

SoundNackProc :: #type proc(session: ^VideoSession, nack: common.VideoNack) -> bool

// Lives in the VideoSession. Zero is ready.
SoundPlayout :: struct {
	session:        ^VideoSession,
	sendNack:       SoundNackProc,
	// How many sounds this client listens to (atomic). Without any, nothing here is touched.
	listening:      int,
	buffers:        ^SoundPlayoutBuffers,
	// The UI thread's list.
	controlMutex:   sync.Mutex,
	listens:        [SOUND_LISTENS_MAX]SoundListen,
	listenCount:    int,
	sinkPath:       [VIDEO_SINK_PATH_MAX]u8,
	sinkPathLength: int,
	controlVersion: u64, // atomic
	// The ring: only these two counts are shared (atomic).
	written:        u64,
	read:           u64,
	overflow:       u64, // atomic
	pictures:       [SOUND_LISTENS_MAX]SoundPicture,
	// The voice thread's.
	appliedVersion: u64,
	nextSerial:     u64,
	nackPacer:      VideoPacer,
	// Published each turn.
	statsMutex:     sync.Mutex,
	published:      [SOUND_LISTENS_MAX]SoundPlayStats,
	publishedCount: int,
	allocator:      runtime.Allocator,
}

soundNowMS :: proc() -> f64 {
	return f64(time.tick_now()._nsec) / 1e6
}

SoundPlayout_isListening :: proc "contextless" (playout: ^SoundPlayout) -> bool {
	return sync.atomic_load(&playout.listening) > 0
}

// The rate at which the receive thread may ask for lost pieces of pictures. They give something up
// only while this client listens to a sound, and then at once: the sounds' pacer starts empty, and
// a lower rate shrinks the pictures' burst (VideoPacer_refill), so both together never have more
// than the pictures had alone.
videoNackRate :: proc "contextless" (listening: bool) -> f64 {
	return VIDEO_NACK_RATE - (listening ? SOUND_NACK_RATE : 0)
}

// ── UI thread ─────────────────────────────────────────────────────

// Makes listens all that is listened to, at most SOUND_LISTENS_MAX. Sounds that stay go on. The
// voice thread must be bound after the first one, and unbound before SoundPlayout_destroy.
SoundPlayout_setListens :: proc(playout: ^SoundPlayout, listens: []SoundListen, nowNS: i64) {
	count := min(len(listens), SOUND_LISTENS_MAX)
	if count == 0 && !SoundPlayout_isListening(playout) {
		return
	}
	if playout.buffers == nil {
		playout.buffers = new(SoundPlayoutBuffers, playout.allocator)
	}
	sync.mutex_lock(&playout.controlMutex)
	playout.listenCount = copy(playout.listens[:], listens[:count])
	sync.atomic_add(&playout.controlVersion, 1)
	sync.mutex_unlock(&playout.controlMutex)
	for &picture, index in playout.pictures {
		userID := index < count ? u32(listens[index].userID) : 0
		if sync.atomic_load(&picture.userID) != userID {
			sync.atomic_store(&picture.userID, 0)
			sync.atomic_store(&picture.shown, 0)
			sync.atomic_store(&picture.userID, userID)
		}
	}
	if !SoundPlayout_isListening(playout) {
		// Nobody reads it now. Empty, because the pictures may have used up their burst.
		playout.nackPacer = VideoPacer {
			initialized = true,
			lastNS      = nowNS,
		}
	}
	sync.atomic_store(&playout.listening, count)
}

// Where the sounds also go, as raw stereo floats with silence between them: to path, a point and
// the user's ID. Empty for nowhere. For the next sounds that begin.
SoundPlayout_setSink :: proc(playout: ^SoundPlayout, path: string) -> bool {
	sync.mutex_guard(&playout.controlMutex)
	if len(path) > len(playout.sinkPath) {
		return false
	}
	playout.sinkPathLength = copy(playout.sinkPath[:], path)
	return true
}

// A copy of what the voice thread published last.
SoundPlayout_stats :: proc(
	playout: ^SoundPlayout,
	stats: ^[SOUND_LISTENS_MAX]SoundPlayStats,
) -> (
	count: int,
) {
	if !SoundPlayout_isListening(playout) {
		return 0
	}
	sync.mutex_guard(&playout.statsMutex)
	stats^ = playout.published
	return playout.publishedCount
}

// Releases everything. No voice thread may be bound, and the worker must not know the session any
// more.
SoundPlayout_destroy :: proc(playout: ^SoundPlayout) {
	sync.atomic_store(&playout.listening, 0)
	if playout.buffers == nil {
		return
	}
	SoundPlayout_rest(playout)
	crypto.zero_explicit(playout.buffers, size_of(SoundPlayoutBuffers))
	free(playout.buffers, playout.allocator)
	playout.buffers = nil
}

// Ends all players, when nothing is listened to any more. No voice thread may be bound.
SoundPlayout_rest :: proc(playout: ^SoundPlayout) {
	if playout.buffers == nil {
		return
	}
	for &player in playout.buffers.players {
		SoundPlayer_close(&player)
	}
	sync.mutex_guard(&playout.statsMutex)
	playout.publishedCount = 0
}

// ── Network worker and receive thread ─────────────────────────────

// Takes one fragment of sound for the voice thread. false while nobody listens. Needs the worker
// lock, which makes its caller the ring's one writer.
SoundPlayout_push :: proc(
	playout: ^SoundPlayout,
	fragment: ^common.ServerVideoFragment,
	arrivedMS: f64,
) -> bool {
	if !SoundPlayout_isListening(playout) {
		return false
	}
	written := sync.atomic_load_explicit(&playout.written, .Relaxed)
	if written - sync.atomic_load_explicit(&playout.read, .Acquire) == SOUND_INBOUND_CAPACITY {
		sync.atomic_add_explicit(&playout.overflow, 1, .Relaxed)
		return true
	}
	frame := &playout.buffers.inbound[written % SOUND_INBOUND_CAPACITY]
	frame.senderUserID = fragment.senderUserId
	frame.number = fragment.frameNumber
	frame.stamp = fragment.timestamp
	frame.flags = fragment.flags
	frame.arrivedMS = arrivedMS
	frame.length = copy(frame.payload[:], fragment.payload)
	sync.atomic_store_explicit(&playout.written, written + 1, .Release)
	return true
}

// Notes that userID's screen shows the picture with this stamp from now on (receive thread).
SoundPlayout_notePicture :: proc(playout: ^SoundPlayout, userID: int, stamp: u32, nowMS: i64) {
	if !SoundPlayout_isListening(playout) {
		return
	}
	for &picture in playout.pictures {
		if sync.atomic_load(&picture.userID) == u32(userID) {
			sync.atomic_store(&picture.shown, u64(stamp) << 32 | u64(u32(nowMS)))
		}
	}
}

// ── Voice thread ──────────────────────────────────────────────────

@(private = "file")
SoundPlayer_close :: proc(player: ^SoundPlayer) {
	if !player.active {
		return
	}
	opus.destroyDecoder(player.decoder)
	SoundPlayer_closeConverter(player)
	if player.file != nil {
		_ = os.close(player.file)
	}
	crypto.zero_explicit(player, size_of(player^))
}

@(private = "file")
SoundPlayer_open :: proc(player: ^SoundPlayer, playout: ^SoundPlayout, listen: SoundListen) {
	decoder, _ := opus.createDecoder(SOUND_SAMPLE_RATE, SOUND_CHANNELS)
	if decoder == nil {
		return
	}
	playout.nextSerial += 1
	player.active = true
	player.serial = playout.nextSerial
	player.listen = listen
	player.decoder = decoder
	player.ratio = 1
	SoundBuffer_init(&player.buffer)
	player.buffer.mayGoBack = !playout.session.encryption.enabled
	if playout.sinkPathLength > 0 {
		path := fmt.tprintf(
			"%s.%d",
			string(playout.sinkPath[:playout.sinkPathLength]),
			listen.userID,
		)
		file, openErr := os.open(path, {.Write, .Create, .Append}, os.Permissions_Default_File)
		if openErr == nil {
			player.file = file
		}
	}
}

@(private = "file")
SoundPlayer_closeConverter :: proc(player: ^SoundPlayer) {
	if player.converter != nil {
		SDL.DestroyAudioStream(player.converter)
		player.converter = nil
	}
}

// Makes the converter when an engine plays player for the first time.
@(private = "file")
SoundPlayer_openConverter :: proc(player: ^SoundPlayer) -> bool {
	if player.converter == nil {
		spec := VOICE_PLAYBACK_SPEC
		player.converter = SDL.CreateAudioStream(&spec, &spec)
		if player.converter != nil {
			_ = SDL.SetAudioStreamFrequencyRatio(player.converter, player.ratio)
		}
	}
	return player.converter != nil
}

// Gives back what belongs to SDL's audio, before an engine lets go of the playout and may end that.
// The sounds go on with the next engine, without the up to 20 ms that were in the converters.
SoundPlayout_release :: proc(playout: ^SoundPlayout) {
	if playout.buffers != nil {
		for &player in playout.buffers.players {
			SoundPlayer_closeConverter(&player)
		}
	}
}

// Takes the UI thread's list when it changed.
@(private = "file")
SoundPlayout_applyControls :: proc(playout: ^SoundPlayout) {
	version := sync.atomic_load(&playout.controlVersion)
	if version == playout.appliedVersion {
		return
	}
	sync.mutex_guard(&playout.controlMutex)
	playout.appliedVersion = sync.atomic_load(&playout.controlVersion)
	listens := playout.listens[:playout.listenCount]
	players := &playout.buffers.players
	for &player in players {
		stays := false
		for listen in listens {
			if player.active &&
			   listen.userID == player.listen.userID &&
			   listen.streamSessionID == player.listen.streamSessionID {
				player.listen.gain = listen.gain
				stays = true
			}
		}
		if !stays {
			SoundPlayer_close(&player)
		}
	}
	for listen in listens {
		free: ^SoundPlayer
		for &player in players {
			if player.active && player.listen.userID == listen.userID {
				free = nil
				break
			}
			if !player.active && free == nil {
				free = &player
			}
		}
		if free != nil {
			SoundPlayer_open(free, playout, listen)
		}
	}
}

// Opens frame, if the room is encrypted, and puts it into its player's buffer.
@(private = "file")
SoundPlayer_take :: proc(
	player: ^SoundPlayer,
	playout: ^SoundPlayout,
	frame: ^SoundInboundFrame,
) {
	stats := &player.stats
	stats.frames += 1
	stats.bytes += u64(frame.length)
	repair := frame.flags & common.VIDEO_FRAGMENT_FLAG_RESENT != 0
	sealed := frame.flags & common.VIDEO_FRAGMENT_FLAG_SEALED != 0
	packet := frame.payload[:frame.length]
	session := playout.session
	if session.encryption.enabled {
		opened, result, _ := videoOpenFrame(
			session,
			&player.derived,
			player.listen.userID,
			player.listen.streamSessionID,
			VideoFrameHeader {
				kind = .ScreenSound,
				codec = .Opus,
				flags = frame.flags &~ common.VIDEO_FRAGMENT_FLAG_RESENT,
				frameNumber = frame.number,
				timestamp = frame.stamp,
			},
			packet,
			playout.buffers.opened[:],
		)
		switch result {
		case .Opened:
		case .NotSealed:
			stats.drops[.NotSealed] += 1
			return
		case .Failed:
			stats.drops[.OpenFailed] += 1
			return
		case .NoKey:
			stats.drops[.NoKey] += 1
			return
		}
		packet = opened
	} else if sealed {
		stats.drops[.Sealed] += 1
		return
	}
	// The relay cannot see into a sealed one, and does not look into the others.
	if opus.packetSampleCount(packet, SOUND_SAMPLE_RATE) != SOUND_FRAME_SAMPLES {
		stats.drops[.BadPacket] += 1
		return
	}
	_ = SoundBuffer_push(
		&player.buffer,
		frame.number,
		frame.stamp,
		packet,
		repair,
		frame.arrivedMS,
	)
}

// One turn: what came goes into the buffers, what is missing is asked for, and the picture is
// looked at. nowMS is the clock of SoundPlayout_push; unheardMS is how much of what was pulled the
// output has not played yet.
SoundPlayout_service :: proc(
	playout: ^SoundPlayout,
	nowMS: f64,
	unheardMS: [SOUND_LISTENS_MAX]f64,
) {
	buffers := playout.buffers
	// Before the list changes: what is in the ring belongs to the sounds of before.
	written := sync.atomic_load_explicit(&playout.written, .Acquire)
	for read := sync.atomic_load_explicit(&playout.read, .Relaxed); read < written; read += 1 {
		frame := &buffers.inbound[read % SOUND_INBOUND_CAPACITY]
		if frame.arrivedMS > nowMS {
			break // it came a moment ago, or a test delays it (video-delay)
		}
		for &player in buffers.players {
			if player.active && player.listen.userID == int(frame.senderUserID) {
				SoundPlayer_take(&player, playout, frame)
				break
			}
		}
		sync.atomic_store_explicit(&playout.read, read + 1, .Release)
	}
	SoundPlayout_applyControls(playout)
	for &player, index in buffers.players {
		if player.active {
			SoundPlayout_repair(playout, &player, nowMS)
			SoundPlayout_comparePicture(playout, &player, nowMS, unheardMS[index])
		}
	}
	SoundPlayout_publish(playout)
}

@(private = "file")
SoundPlayout_repair :: proc(playout: ^SoundPlayout, player: ^SoundPlayer, nowMS: f64) {
	nack := common.VideoNack {
		roomId       = u32(playout.session.roomID),
		senderUserId = u32(player.listen.userID),
		kind         = .ScreenSound,
	}
	if !SoundBuffer_collectNack(&player.buffer, nowMS, &nack) ||
	   !VideoPacer_take(&playout.nackPacer, i64(nowMS * 1e6), SOUND_NACK_RATE, 1) {
		return
	}
	send := playout.sendNack
	if send == nil {
		send = VideoSession_sendNack
	}
	if send(playout.session, nack) {
		player.stats.nacksSent += 1
	}
	// One that did not go out is as good as lost.
	SoundBuffer_asked(&player.buffer, nowMS, &nack)
}

@(private = "file")
SoundPlayout_comparePicture :: proc(
	playout: ^SoundPlayout,
	player: ^SoundPlayer,
	nowMS, unheardMS: f64,
) {
	for &picture in playout.pictures {
		if sync.atomic_load(&picture.userID) != u32(player.listen.userID) {
			continue
		}
		shown := sync.atomic_load(&picture.shown)
		if shown == 0 {
			return
		}
		ageMS := f64(u32(i64(nowMS)) - u32(shown))
		if ageMS > SOUND_SYNC_PICTURE_AGE_MAX_MS {
			return // or it came a moment after this turn began
		}
		SoundBuffer_comparePicture(
			&player.buffer,
			u32(shown >> 32),
			nowMS - ageMS,
			nowMS,
			unheardMS + SoundPlayer_leftMS(player),
		)
		return
	}
}

// What the converter has taken in and not given out.
@(private = "file")
SoundPlayer_leftMS :: proc(player: ^SoundPlayer) -> f64 {
	if player.converter == nil {
		return 0
	}
	queued := int(SDL.GetAudioStreamQueued(player.converter))
	return f64(queued / (size_of(f32) * SOUND_CHANNELS)) / SOUND_SAMPLES_PER_MS
}

// Fills out with the next of player's sound, left and right in turn, at its own volume. nowMS is
// when the output needs it, a fixed time before it is heard. Returns false in a pause, when out is
// silent.
SoundPlayer_pull :: proc(
	player: ^SoundPlayer,
	playout: ^SoundPlayout,
	nowMS: f64,
	out: []f32,
) -> (
	heard: bool,
) {
	size := len(out) * size_of(f32)
	turnMS := f64(len(out) / SOUND_CHANNELS) / SOUND_SAMPLES_PER_MS
	pcm := playout.buffers.pcm[:]
	if !SoundPlayer_openConverter(player) {
		mem.zero_slice(out)
		return false
	}
	for int(SDL.GetAudioStreamAvailable(player.converter)) < size {
		order := SoundBuffer_next(&player.buffer, nowMS, turnMS)
		samples := SOUND_FRAME_SAMPLES
		decoded := -1
		switch order.action {
		case .Nothing:
			// What is left is the end of a silence, or has faded out.
			got := int(SDL.GetAudioStreamData(player.converter, raw_data(out), i32(size)))
			mem.zero_slice(out[max(got, 0) / size_of(f32):])
			_ = SDL.ClearAudioStream(player.converter)
			SoundPlayer_finishTurn(player, out)
			return got > 0
		case .Decode:
			decoded = int(
				opus.decodeFloat(player.decoder, order.packet, pcm, channels = SOUND_CHANNELS),
			)
		case .Conceal:
			decoded = int(opus.decodeFloat(player.decoder, nil, pcm, channels = SOUND_CHANNELS))
		case .Silence:
			samples = order.samples
			decoded = samples
			mem.zero_slice(pcm[:samples * SOUND_CHANNELS])
		}
		if decoded != samples {
			player.stats.decodeErrors += 1
			mem.zero_slice(pcm)
		}
		_ = SDL.PutAudioStreamData(
			player.converter,
			raw_data(pcm),
			i32(samples * SOUND_CHANNELS * size_of(f32)),
		)
	}
	_ = SDL.GetAudioStreamData(player.converter, raw_data(out), i32(size))
	ratio := f32(SoundBuffer_steer(&player.buffer, nowMS, SoundPlayer_leftMS(player)))
	if abs(ratio - player.ratio) > SOUND_RATIO_STEP {
		player.ratio = ratio
		_ = SDL.SetAudioStreamFrequencyRatio(player.converter, ratio)
	}
	SoundPlayer_finishTurn(player, out)
	return true
}

// A smaller change of the speed is not worth a call: 36 ms in an hour.
SOUND_RATIO_STEP :: f32(1e-5)

@(private = "file")
SoundPlayer_finishTurn :: proc(player: ^SoundPlayer, out: []f32) {
	if player.listen.gain != 1 {
		for &sample in out {
			sample *= player.listen.gain
		}
	}
	if player.file != nil {
		_, _ = os.write(player.file, mem.slice_to_bytes(out))
	}
}

@(private = "file")
SoundPlayout_publish :: proc(playout: ^SoundPlayout) {
	sync.mutex_guard(&playout.statsMutex)
	playout.publishedCount = 0
	for &player in playout.buffers.players {
		if !player.active {
			continue
		}
		stats := &playout.published[playout.publishedCount]
		playout.publishedCount += 1
		buffer := &player.buffer
		stats^ = player.stats
		stats.userID = player.listen.userID
		stats.streamSessionID = player.listen.streamSessionID
		stats.playing = buffer.playing
		stats.delayMS = buffer.delayMS
		stats.wantedMS = SoundBuffer_wantedMS(buffer)
		stats.latenessMS = buffer.latenessMS
		stats.rttMS = buffer.rttMS
		stats.ratio = buffer.ratio
		stats.earlyMS = buffer.earlyMS
		stats.hasEarly = buffer.hasEarly
		stats.buffer = buffer.stats
	}
}
