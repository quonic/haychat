package client

// The listener's buffer for one shared screen's sound (#226,
// docs/plan/2027-01-02-shared-sound.md, sections 4 and 5). Pure: no audio, no thread, no
// allocation, and every time comes from the caller, in ms of any one clock. sound_playout.odin
// feeds it and decodes what it says.
//
// Two times run through it. The media time is the sharer's, from the frames' stamps. A frame is due
// at its media time plus the floor, the shortest way any frame took lately. What is given out then
// lags behind what is due by the delay, and the delay is steered to what is wanted:
//   - enough for a lost frame to be asked for and come (SOUND_REPAIR_WAIT_MS and a round trip) and
//     for frames that come late,
//   - more, while the sound would otherwise be ahead of the picture.
// Music has no pause in which the delay could jump, so it is steered by playing up to half a
// percent faster or slower (SoundBuffer_steer). That takes up the drift between two sound cards as
// well. Only in a pause the sharer made, or after the sound ran dry, does it jump.

import "../common"

SOUND_FRAME_MS :: 1000.0 / common.VIDEO_SOUND_FRAMES_PER_SECOND
SOUND_SAMPLES_PER_MS :: SOUND_SAMPLE_RATE / 1000
SOUND_TICKS_PER_MS :: common.VIDEO_TIMESTAMP_RATE / 1000
// Frames between the one that plays next and the newest: 640 ms.
SOUND_BUFFER_SLOTS :: 32

SOUND_DEPTH_MIN_MS :: 40.0
SOUND_DEPTH_MAX_MS :: 120.0
// As far as the buffer grows for the picture's sake.
SOUND_DEPTH_SYNC_MAX_MS :: 300.0
// A lost frame shows with the next one, and is asked for after the time that a changed order may
// take and up to one turn of the voice thread.
SOUND_REPAIR_WAIT_MS :: SOUND_FRAME_MS + VIDEO_REPAIR_REORDER_MS + SOUND_TURN_MS
SOUND_TURN_MS :: 5.0
// The round trip until a repair has measured it: the delay then starts at 60 ms.
SOUND_REPAIR_RTT_START_MS :: 25.0
SOUND_REPAIR_TRIES_MAX :: 3
// Sound may be this much ahead of the picture. Viewers notice 45 (ITU-R BT.1359-1).
SOUND_EARLY_MAX_MS :: 40.0

// Steering: half a percent at most, and that much at 20 ms too many or too few.
SOUND_RATIO_MAX :: 0.005
SOUND_STEER_PER_MS :: 0.00025
// The mean of the delay that is steered, over about half a second of turns of 20 ms.
SOUND_DELAY_SMOOTHING :: 1.0 / 32.0
// The floor is the shortest way of the last one to two of these.
SOUND_FLOOR_WINDOW_MS :: 2000.0
// Concealed frames in a row while nothing comes, before the sound counts as paused. The sharer
// leaves silence out, so this is also how each pause begins; nothing is heard of it.
SOUND_HOLD_FRAMES_MAX :: 5
// Frames in a row that are lost and concealed. Opus has faded out by then.
SOUND_CONCEAL_FRAMES_MAX :: 5
// After a stall much more comes at once than is wanted. In the first second of it, the oldest
// frames beyond this much too many are left out. Later the delay only shrinks by steering, unless
// it is that much over the longest.
SOUND_SURPLUS_MS :: 60.0
SOUND_CATCH_UP_MS :: 1000.0
// The offset to the picture is looked at this often, and not by a picture that is older.
SOUND_SYNC_INTERVAL_MS :: 500.0
SOUND_SYNC_PICTURE_AGE_MAX_MS :: 1000.0

// So many frames in a row from far below are no stragglers.
SOUND_FAR_BEHIND_FRAMES :: 5

SoundSlotState :: enum u8 {
	Empty,
	Missing, // a newer frame has come
	Filled,
}

SoundBufferSlot :: struct {
	state:     SoundSlotState,
	number:    u32,
	// Missing: since when. When a repair was last asked for (0: never), and how often.
	missingMS: f64,
	askedMS:   f64,
	tries:     int,
	mediaMS:   f64,
	length:    int,
	packet:    [common.VIDEO_SOUND_PACKET_MAX_BYTES]u8,
}

SoundBufferStats :: struct {
	received:   u64,
	duplicates: u64,
	late:       u64, // came after they were needed
	played:     u64,
	repaired:   u64, // of received, the relay sent them again
	concealed:  u64, // lost: Opus made something up
	held:       u64, // the same while nothing at all came: pauses begin with it
	skipped:    u64, // left out after a stall
	pauses:     u64, // times nothing was there to play
	restarts:   u64, // frame numbers that fit nothing before them
	asked:      u64, // frames that a NACK named
}

SoundBuffer :: struct {
	slots:       [SOUND_BUFFER_SLOTS]SoundBufferSlot,
	// A frame has come, so the numbers and the media time mean something.
	started:     bool,
	// Frames that are numbered from far below begin a new run of the sharer's, after some of the
	// old one came late. Where frames are sealed those never open, and going back would let the
	// server play something again.
	mayGoBack:   bool,
	farBehind:   int,
	// Sound is given out; otherwise the next frame begins it.
	playing:     bool,
	nextNumber:  u32,
	newest:      u32,
	// The media time up to which sound has been given out.
	headMS:      f64,
	// The first frame since a pause has come, and headMS is not set yet.
	unplaced:    bool,
	// Nothing was decoded since a pause: silence comes before frames that are missing.
	beginning:   bool,
	// The sharer's pause is being filled, up to the next frame.
	pausing:     bool,
	heldRun:     int,
	catchUpEndMS: f64,
	// The newest stamp, unwrapped.
	stampTicks:  i64,
	stamp:       u32,
	// The shortest way, as arrival minus media time: in this window and in the one before.
	floorMS:     f64,
	floorPastMS: f64,
	windowEndMS: f64,
	// How late frames come after the floor: follows the latest quickly and forgets slowly.
	latenessMS:  f64,
	rttMS:       f64,
	rttKnown:    bool,
	// What the picture asks for, and how far the sound was ahead of it (negative: behind).
	syncMS:      f64,
	earlyMS:     f64,
	hasEarly:    bool,
	syncAtMS:    f64,
	pictureMS:   f64,
	delayMS:     f64,
	hasDelay:    bool,
	ratio:       f64,
	stats:       SoundBufferStats,
}

SoundBuffer_init :: proc(buffer: ^SoundBuffer) {
	buffer^ = {}
	buffer.rttMS = SOUND_REPAIR_RTT_START_MS
	buffer.ratio = 1
}

@(private = "file")
SoundBuffer_slot :: proc(buffer: ^SoundBuffer, number: u32) -> ^SoundBufferSlot {
	return &buffer.slots[number % SOUND_BUFFER_SLOTS]
}

// What the network asks of the delay.
SoundBuffer_networkMS :: proc(buffer: ^SoundBuffer) -> f64 {
	return clamp(
		SOUND_REPAIR_WAIT_MS + buffer.rttMS + buffer.latenessMS,
		SOUND_DEPTH_MIN_MS,
		SOUND_DEPTH_MAX_MS,
	)
}

// The delay that is steered to.
SoundBuffer_wantedMS :: proc(buffer: ^SoundBuffer) -> f64 {
	return max(SoundBuffer_networkMS(buffer), min(buffer.syncMS, SOUND_DEPTH_SYNC_MAX_MS))
}

// The media time that is due at nowMS.
@(private = "file")
SoundBuffer_dueMS :: proc(buffer: ^SoundBuffer, nowMS: f64) -> f64 {
	return nowMS - min(buffer.floorMS, buffer.floorPastMS)
}

// ── Frames that come ──────────────────────────────────────────────

// The media time of stamp, which may be before or after the newest.
@(private = "file")
SoundBuffer_mediaMS :: proc(buffer: ^SoundBuffer, stamp: u32) -> f64 {
	return f64(buffer.stampTicks + i64(i32(stamp - buffer.stamp))) / SOUND_TICKS_PER_MS
}

@(private = "file")
SoundBuffer_noteWay :: proc(buffer: ^SoundBuffer, mediaMS, nowMS: f64) {
	way := nowMS - mediaMS
	if nowMS >= buffer.windowEndMS {
		// Two windows late, the one before is as good as none.
		stale := nowMS >= buffer.windowEndMS + SOUND_FLOOR_WINDOW_MS
		buffer.floorPastMS = stale ? way : buffer.floorMS
		buffer.floorMS = way
		buffer.windowEndMS = nowMS + SOUND_FLOOR_WINDOW_MS
	}
	buffer.floorMS = min(buffer.floorMS, way)
	late := min(way - min(buffer.floorMS, buffer.floorPastMS), SOUND_DEPTH_MAX_MS)
	share := late > buffer.latenessMS ? 1.0 / 4.0 : 1.0 / 256.0
	buffer.latenessMS += (late - buffer.latenessMS) * share
}

// Starts the numbers and the media time over with a frame that fits nothing before it.
@(private = "file")
SoundBuffer_restart :: proc(buffer: ^SoundBuffer, number, stamp: u32, nowMS: f64) {
	for &slot in buffer.slots {
		slot = {}
	}
	buffer.started = true
	buffer.playing = false
	buffer.nextNumber = number
	buffer.newest = number
	buffer.stamp = stamp
	buffer.stampTicks = i64(stamp)
	buffer.floorMS = nowMS - f64(buffer.stampTicks) / SOUND_TICKS_PER_MS
	buffer.floorPastMS = buffer.floorMS
	buffer.windowEndMS = nowMS + SOUND_FLOOR_WINDOW_MS
	buffer.hasDelay = false
}

// Stores one opened frame that arrived at nowMS. repair: the relay sent it again for this listener.
// Returns false for one that is not needed (any more).
SoundBuffer_push :: proc(
	buffer: ^SoundBuffer,
	number, stamp: u32,
	packet: []u8,
	repair: bool,
	nowMS: f64,
) -> bool {
	if len(packet) == 0 || len(packet) > common.VIDEO_SOUND_PACKET_MAX_BYTES {
		return false
	}
	ahead := i32(number - buffer.nextNumber)
	buffer.farBehind = ahead < -2 * SOUND_BUFFER_SLOTS ? buffer.farBehind + 1 : 0
	wentBack := buffer.mayGoBack && buffer.farBehind == SOUND_FAR_BEHIND_FRAMES
	if !buffer.started || ahead >= SOUND_BUFFER_SLOTS || wentBack {
		if buffer.started {
			buffer.stats.restarts += 1
		}
		SoundBuffer_restart(buffer, number, stamp, nowMS)
		ahead = 0
	}
	slot := SoundBuffer_slot(buffer, number)
	if repair && slot.number == number && slot.tries == 1 && slot.askedMS > 0 {
		// Also of one that comes too late: that is what the delay has to learn.
		sample := nowMS - slot.askedMS
		buffer.rttMS += (sample - buffer.rttMS) * (buffer.rttKnown ? 1.0 / 8.0 : 1)
		buffer.rttKnown = true
		slot.askedMS = 0
	}
	mediaMS := SoundBuffer_mediaMS(buffer, stamp)
	if !repair {
		SoundBuffer_noteWay(buffer, mediaMS, nowMS)
	}
	if ahead < 0 {
		buffer.stats.late += 1
		return false
	}
	if slot.state == .Filled {
		buffer.stats.duplicates += 1
		return false
	}
	if i32(number - buffer.newest) >= 0 {
		first := i32(buffer.newest - buffer.nextNumber) < 0 ? buffer.nextNumber : buffer.newest + 1
		for missing := first; i32(number - missing) > 0; missing += 1 {
			SoundBuffer_slot(buffer, missing)^ = {
				state     = .Missing,
				number    = missing,
				missingMS = nowMS,
			}
		}
		buffer.newest = number
		buffer.stampTicks += i64(i32(stamp - buffer.stamp))
		buffer.stamp = stamp
	}
	if slot.number != number {
		slot.tries = 0
		slot.askedMS = 0
	}
	slot.state = .Filled
	slot.number = number
	slot.mediaMS = mediaMS
	slot.length = copy(slot.packet[:], packet)
	buffer.stats.received += 1
	if repair {
		buffer.stats.repaired += 1
	}
	if !buffer.playing {
		buffer.playing = true
		buffer.unplaced = true
		buffer.beginning = true
		buffer.pausing = false
		buffer.heldRun = 0
		buffer.hasDelay = false
	}
	return true
}

// ── Sound that is needed ──────────────────────────────────────────

SoundOrderAction :: enum u8 {
	// A pause: there is nothing to play, for any length.
	Nothing,
	Decode, // packet, 20 ms
	Conceal, // 20 ms that Opus makes up
	Silence, // samples of each channel
}

SoundOrder :: struct {
	action:  SoundOrderAction,
	// Borrowed until the next SoundBuffer_push.
	packet:  []u8,
	samples: int,
}

@(private = "file")
SoundBuffer_firstFilled :: proc(buffer: ^SoundBuffer) -> ^SoundBufferSlot {
	for number := buffer.nextNumber; i32(buffer.newest - number) >= 0; number += 1 {
		if slot := SoundBuffer_slot(buffer, number); slot.state == .Filled {
			return slot
		}
	}
	return nil
}

// Says what comes next after all that was given out. Called when that runs out, and not before: up
// to then a missing frame may still come. turnMS is how much is played at once.
SoundBuffer_next :: proc(buffer: ^SoundBuffer, nowMS, turnMS: f64) -> SoundOrder {
	if !buffer.playing {
		return {}
	}
	if buffer.unplaced {
		// Nothing is heard yet, so the delay may begin as it should be. A frame that is later than
		// that plays at once.
		buffer.unplaced = false
		buffer.headMS = SoundBuffer_dueMS(buffer, nowMS) - SoundBuffer_wantedMS(buffer) - turnMS
		if frame := SoundBuffer_firstFilled(buffer); frame.mediaMS < buffer.headMS {
			buffer.headMS = frame.mediaMS
			buffer.catchUpEndMS = nowMS + SOUND_CATCH_UP_MS
		}
	}
	for {
		frame := SoundBuffer_firstFilled(buffer)
		if frame == nil {
			// Late, or the sharer pauses. The place is kept, so a late frame still plays, and all
			// after it have 20 ms more to come.
			if buffer.heldRun == SOUND_HOLD_FRAMES_MAX {
				buffer.playing = false
				buffer.stats.pauses += 1
				return {}
			}
			buffer.heldRun += 1
			buffer.stats.held += 1
			return {action = .Conceal}
		}
		heldMS := f64(buffer.heldRun) * SOUND_FRAME_MS
		buffer.heldRun = 0
		missing := int(frame.number - buffer.nextNumber)
		if missing > SOUND_CONCEAL_FRAMES_MAX {
			buffer.nextNumber = frame.number - SOUND_CONCEAL_FRAMES_MAX
			missing = SOUND_CONCEAL_FRAMES_MAX
		}
		// The time between what was given out and this frame that no missing one fills. A step that
		// is a little longer or shorter than a frame is the sharer's clock put right.
		pauseMS := frame.mediaMS - buffer.headMS - f64(missing) * SOUND_FRAME_MS
		if pauseMS >= SOUND_FRAME_MS {
			buffer.pausing = true
			// The sharer paused, so what was made up while nothing came was part of that.
			buffer.headMS += min(heldMS, pauseMS)
			pauseMS -= min(heldMS, pauseMS)
		}
		newest := SoundBuffer_slot(buffer, buffer.newest)
		waitingMS := newest.mediaMS + SOUND_FRAME_MS - buffer.headMS
		enoughMS :=
			nowMS < buffer.catchUpEndMS ? SoundBuffer_wantedMS(buffer) : SOUND_DEPTH_SYNC_MAX_MS
		surplus := waitingMS > enoughMS + SOUND_FRAME_MS + SOUND_SURPLUS_MS
		samples := int(pauseMS * SOUND_SAMPLES_PER_MS + 0.5)
		if samples > 0 && (buffer.beginning || buffer.pausing && missing == 0) {
			if surplus && !buffer.beginning {
				buffer.headMS = frame.mediaMS
				continue
			}
			samples = min(samples, SOUND_FRAME_SAMPLES)
			buffer.headMS += f64(samples) / SOUND_SAMPLES_PER_MS
			return {action = .Silence, samples = samples}
		}
		buffer.beginning = false
		if missing > 0 {
			SoundBuffer_slot(buffer, buffer.nextNumber).state = .Empty
			buffer.nextNumber += 1
			buffer.headMS += SOUND_FRAME_MS
			buffer.stats.concealed += 1
			return {action = .Conceal}
		}
		buffer.pausing = false
		frame.state = .Empty
		buffer.nextNumber = frame.number + 1
		buffer.headMS = frame.mediaMS + SOUND_FRAME_MS
		if surplus {
			buffer.stats.skipped += 1
			continue
		}
		buffer.stats.played += 1
		return {action = .Decode, packet = frame.packet[:frame.length]}
	}
}

// ── Steering ──────────────────────────────────────────────────────

// How fast to play from now on (1: as it was captured), after a turn that was played at nowMS.
// leftMS is how much was given out and that turn did not take. What the turn took had to be there
// by now, so the delay counts from its end.
SoundBuffer_steer :: proc(buffer: ^SoundBuffer, nowMS, leftMS: f64) -> f64 {
	if !buffer.playing || buffer.unplaced {
		buffer.ratio = 1
		return 1
	}
	delay := SoundBuffer_dueMS(buffer, nowMS) - (buffer.headMS - leftMS)
	if !buffer.hasDelay {
		buffer.hasDelay = true
		buffer.delayMS = delay
	}
	buffer.delayMS += (delay - buffer.delayMS) * SOUND_DELAY_SMOOTHING
	error := buffer.delayMS - SoundBuffer_wantedMS(buffer)
	buffer.ratio = 1 + clamp(error * SOUND_STEER_PER_MS, -SOUND_RATIO_MAX, SOUND_RATIO_MAX)
	return buffer.ratio
}

// Compares the picture that was put on show at shownMS, with the sharer's stamp on it, with the
// sound that was heard then. unheardMS is how much of what was given out is not heard yet. Nothing
// is compared twice, nor with a picture from long ago: a still one says nothing about the time.
SoundBuffer_comparePicture :: proc(
	buffer: ^SoundBuffer,
	stamp: u32,
	shownMS, nowMS, unheardMS: f64,
) {
	if !buffer.playing ||
	   !buffer.hasDelay ||
	   shownMS <= buffer.pictureMS ||
	   nowMS < buffer.syncAtMS ||
	   nowMS - shownMS > SOUND_SYNC_PICTURE_AGE_MAX_MS {
		return
	}
	buffer.pictureMS = shownMS
	buffer.syncAtMS = nowMS + SOUND_SYNC_INTERVAL_MS
	heardMS := buffer.headMS - unheardMS - (nowMS - shownMS)
	buffer.earlyMS = heardMS - SoundBuffer_mediaMS(buffer, stamp)
	buffer.hasEarly = true
	// The delay with which the sound would be as early as it may be.
	needed := buffer.delayMS + buffer.earlyMS - SOUND_EARLY_MAX_MS
	wanted := clamp(needed, 0, SOUND_DEPTH_SYNC_MAX_MS)
	buffer.syncMS += (wanted - buffer.syncMS) / 2
}

// ── Repairs ───────────────────────────────────────────────────────

// Adds to nack the frames that are missing, have had their time to come in another order, and are
// still worth asking for. Returns whether there are any.
SoundBuffer_collectNack :: proc(buffer: ^SoundBuffer, nowMS: f64, nack: ^common.VideoNack) -> bool {
	if !buffer.playing {
		return false
	}
	for number := buffer.nextNumber; i32(buffer.newest - number) > 0; number += 1 {
		slot := SoundBuffer_slot(buffer, number)
		if slot.state != .Missing || nowMS - slot.missingMS < VIDEO_REPAIR_REORDER_MS {
			continue
		}
		if slot.tries > 0 {
			// Only when it is surely lost again, and a second one can still be in time.
			neededMS :=
				SoundBuffer_slot(buffer, buffer.newest).mediaMS -
				f64(buffer.newest - number) * SOUND_FRAME_MS -
				buffer.headMS
			if slot.tries == SOUND_REPAIR_TRIES_MAX ||
			   nowMS - slot.askedMS < 1.5 * buffer.rttMS + VIDEO_REPAIR_REORDER_MS ||
			   neededMS < buffer.rttMS {
				continue
			}
		}
		if !common.VideoNack_add(nack, number, 0) {
			break
		}
	}
	return nack.entryCount > 0
}

// Notes that nack went out at nowMS.
SoundBuffer_asked :: proc(buffer: ^SoundBuffer, nowMS: f64, nack: ^common.VideoNack) {
	for entry in nack.entries[:nack.entryCount] {
		slot := SoundBuffer_slot(buffer, entry.frameNumber)
		slot.tries += 1
		slot.askedMS = nowMS
		buffer.stats.asked += 1
	}
}
