package client

import "../common"

// Per-speaker jitter buffer (voice-rooms-design.md section 5.2). Pure code with no audio and
// no allocation, so every loss and reordering case is unit-tested without a device.
//
// Frames are keyed by the sender's frameSequence, a 20 ms tick counter that keeps counting
// while the sender's gate is closed, so a gap in sequence numbers is either loss or silence.
// All sequence comparisons wrap (voiceSequenceDiff).

JITTER_SLOT_COUNT :: 32
// The depth until a speaker's jitter is measured. dev/voice-manual-test.sh (H8) measured 1.9 to
// 3.4 ms of jitter on loopback with SDL's PipeWire driver, which jitterDepthForJitter also maps
// to 3, with no late or concealed frames (docs/voice-manual-test.md).
JITTER_DEFAULT_DEPTH :: 3
JITTER_MIN_DEPTH :: 2
JITTER_MAX_DEPTH :: 8
// More than this many frames played past the newest arrival ends the spurt.
JITTER_SPURT_TIMEOUT_FRAMES :: 10
// Concealed frames in a row before the buffer gives up and plays silence.
JITTER_MAX_PLC_RUN :: 5
// A frame that is missing while nothing newer has arrived is late, not lost: the path has become
// slower, or the sender's clock runs a little slower than the playback device's. The buffer then
// conceals once and keeps its place, so the frame still plays and every later one has 20 ms more
// to arrive. Without that, frames that come a few milliseconds late are all lost until the
// spurt ends. The delay this adds stays until the spurt ends or, in a long one, until it was not
// needed for a while (JitterBuffer_canGiveBack). It is at most this many frames at once, ...
JITTER_MAX_HELD_FRAMES :: 5
// ... and one more every 50 s, because one is forgotten after this many played frames. Clocks that
// differ by up to 400 ppm need that one, and there it adds no delay, only makes up for the drift.
// Where the path becomes slower for minutes, the delay of an open microphone grows with it.
// This is also the period after which one frame of delay may be given back (#345). Giving back
// faster (one every 10 s) made a path that stalls every 90 s conceal three times as many frames,
// because it needs them again at the next stall (docs/voice-manual-test.md, Delay Given Back).
JITTER_HELD_DECAY_FRAMES :: 2500
// Arrivals measured before the depth adapts; until then it stays at JITTER_DEFAULT_DEPTH.
JITTER_MIN_SAMPLES_TO_ADAPT :: 16
VOICE_FRAME_MS :: 20.0
// A change in transit time larger than the ring (640 ms) is a clock step, not jitter: inside
// a spurt such a frame already resets the buffer, and between spurts it means the sender's
// sequence started over. Counting it would hold the depth at the maximum for many spurts.
JITTER_CLOCK_STEP_MS :: f64(JITTER_SLOT_COUNT) * VOICE_FRAME_MS

// The first frame of a talk spurt from voice activity comes together with the second one, because
// the sender's gate holds it back until the second one opens it (VoiceGateResult.lookBack), so it
// comes one frame late. A second frame that is early by more than this, by the first one's arrival,
// shows that.
JITTER_LOOK_BACK_MIN_MS :: VOICE_FRAME_MS / 2

// Wrapping difference a − b, so sequence 0 comes after 0xFFFF_FFFF.
voiceSequenceDiff :: proc(a, b: u32) -> i32 {
	return i32(a - b)
}

JitterSlot :: struct {
	used:     bool,
	sequence: u32,
	flags:     u8,
	length:    int,
	// The receiver's clock when the frame arrived, for the playout delay.
	arrivalMS: f64,
	data:      [common.VOICE_OPUS_MAX_BYTES]u8,
}

JitterStats :: struct {
	received:   u64, // frames accepted into the buffer
	duplicates: u64,
	late:       u64, // arrived after their playout time
	invalid:    u64, // empty or oversize payloads
	played:     u64, // normal decodes
	fec:        u64, // missing frames rebuilt from the next frame's redundancy
	plc:        u64, // missing frames concealed
	silent:     u64, // missing frames after the PLC limit, played as silence
	held:       u64, // of plc, those that kept the place of a late frame; no frame is missing
	givenBack:  u64, // of played, those that took a frame of delay back (JitterBuffer_giveBack)
	resets:     u64, // far-ahead frames that restarted the buffer
	spurts:     u64,
	// The longest run of frames inside a spurt that the listener heard as neither a decoded
	// nor an FEC-rebuilt frame (concealment, or silence after the PLC limit; not pre-roll).
	// A maximum, not a sum: jitterStatsAdd keeps the larger.
	maxGapRun:  u64,
}

JitterAction :: enum {
	// Not in a talk spurt: produce nothing.
	Idle,
	// Inside a spurt but nothing to decode (pre-roll or after the PLC limit): play 20 ms of
	// silence so the playout clock keeps its place.
	Silence,
	// Decode data normally.
	Decode,
	// Decode data (the following frame) with the FEC flag to rebuild the missing frame.
	DecodeFEC,
	// Conceal the missing frame (decode with no packet); it may still play when it is only late.
	Conceal,
}

JitterOutput :: struct {
	action:    JitterAction,
	sequence:  u32,
	// Borrowed from a slot: valid until the next JitterBuffer_push or JitterBuffer_next.
	data:      []u8,
	// Decode only: when the frame arrived (JitterBuffer_push's arrivalMS).
	arrivalMS: f64,
}

// RFC 3550-style interarrival jitter, in milliseconds.
JitterArrivals :: struct {
	hasTransit:    bool,
	lastTransitMS: f64,
	jitterMS:      f64,
	jitterSamples: int,
}

JitterBuffer :: struct {
	slots:         [JITTER_SLOT_COUNT]JitterSlot,
	inSpurt:       bool,
	// The next sequence JitterBuffer_next plays.
	playoutSeq:    u32,
	// The earliest sequence of this spurt known so far; positions before it are pre-roll.
	spurtStartSeq: u32,
	newestSeq:     u32,
	// Whether that one ended its talk spurt (END_OF_SPURT).
	newestEnds:    bool,
	// The last sequence played in an ended spurt, so stragglers from it are dropped as late.
	hasLastPlayed: bool,
	lastPlayedSeq: u32,
	targetDepth:   int,
	plcRun:        int,
	// Frames in a row heard as neither decoded nor FEC-rebuilt (stats.maxGapRun).
	gapRun:        int,
	// Frames of delay added in this spurt (JITTER_MAX_HELD_FRAMES), how many of them since the
	// last frame that played, and the frames played since the last one was added or forgotten.
	held:          int,
	heldRun:       int,
	playedSince:   int,
	// Whether a frame came too late, since playedSince was 0, for one frame less of delay, and
	// whether a whole period went by without one, so that a frame can be given back.
	delayNeeded:   bool,
	delaySpare:    bool,
	using arrivals: JitterArrivals,
	// Whether only the first frame of a spurt has come so far, which one it is, whether it started
	// the pre-roll, when it came, and what was measured before it (JitterBuffer_noteSecondFrame).
	firstAlone:     bool,
	firstSeq:       u32,
	firstPreroll:   bool,
	firstArrivalMS: f64,
	beforeFirst:    JitterArrivals,
	stats:          JitterStats,
}

JitterBuffer_init :: proc(jb: ^JitterBuffer) {
	jb^ = {}
	jb.targetDepth = JITTER_DEFAULT_DEPTH
}

@(private = "file")
JitterBuffer_clearSlots :: proc(jb: ^JitterBuffer) {
	for &slot in jb.slots {
		slot.used = false
	}
}

// jitterDepthForJitter maps measured jitter to a target depth: two frames of floor plus
// enough frames to cover about three times the mean deviation.
jitterDepthForJitter :: proc(jitterMS: f64) -> int {
	extra := int((3.0 * jitterMS + VOICE_FRAME_MS - 1.0) / VOICE_FRAME_MS)
	return clamp(JITTER_MIN_DEPTH + extra, JITTER_MIN_DEPTH, JITTER_MAX_DEPTH)
}

// Measures from here whether the delay is needed. What was spare before is not any more: a frame
// has just been waited for or given back, or another spurt has another depth.
@(private = "file")
JitterBuffer_startPeriod :: proc(jb: ^JitterBuffer) {
	jb.playedSince = 0
	jb.delayNeeded = false
	jb.delaySpare = false
}

@(private = "file")
JitterBuffer_noteFirstFrame :: proc(
	jb: ^JitterBuffer,
	sequence: u32,
	arrivalMS: f64,
	preroll: bool,
) {
	jb.firstAlone = true
	jb.firstSeq = sequence
	jb.firstPreroll = preroll
	jb.firstArrivalMS = arrivalMS
	jb.beforeFirst = jb.arrivals
}

@(private = "file")
JitterBuffer_startSpurt :: proc(jb: ^JitterBuffer, sequence: u32, arrivalMS: f64) {
	JitterBuffer_clearSlots(jb)
	// The depth only changes here, between spurts, so a running spurt never jumps.
	if jb.jitterSamples >= JITTER_MIN_SAMPLES_TO_ADAPT {
		jb.targetDepth = jitterDepthForJitter(jb.jitterMS)
	}
	jb.inSpurt = true
	jb.playoutSeq = sequence - u32(jb.targetDepth)
	jb.spurtStartSeq = sequence
	jb.newestSeq = sequence
	jb.newestEnds = false
	jb.plcRun = 0
	jb.gapRun = 0
	jb.held = 0
	jb.heldRun = 0
	JitterBuffer_noteFirstFrame(jb, sequence, arrivalMS, true)
	JitterBuffer_startPeriod(jb)
	jb.stats.spurts += 1
}

// Finds out from the frame that came after a spurt's first one whether that one was held back by
// the sender's gate (JITTER_LOOK_BACK_MIN_MS). Then it is no measure of the path: the pre-roll
// counts from the second frame, so the spurt plays no later than without the first one, and the
// jitter estimate leaves its arrival out. Otherwise every spurt would play 20 ms later, and short
// ones would raise the depth. A spurt that came while the one before still played has no pre-roll
// of its own (JitterBuffer_endSpurt), so there only the estimate is put right.
@(private = "file")
JitterBuffer_noteSecondFrame :: proc(jb: ^JitterBuffer, sequence: u32, arrivalMS: f64) {
	if !jb.firstAlone {
		return
	}
	jb.firstAlone = false
	early := jb.firstArrivalMS + VOICE_FRAME_MS - arrivalMS
	if sequence != jb.firstSeq + 1 || early <= JITTER_LOOK_BACK_MIN_MS {
		return
	}
	jb.arrivals = jb.beforeFirst
	if jb.firstPreroll && voiceSequenceDiff(jb.playoutSeq, jb.spurtStartSeq) < 0 {
		jb.playoutSeq += 1
	}
}

// Ends the spurt whose last frame (END_OF_SPURT, or the last before a timeout) was the one
// just before playoutSeq. Frames of that spurt still in the ring are dropped, but frames
// after it already belong to the next spurt: after a quick push-to-talk re-press they arrive
// while the END_OF_SPURT frame still waits its turn behind the buffer's depth. They start the
// next spurt at once and keep the playout position, so they play as far behind their arrival
// as the old spurt did, and the frames the sender's gate skipped play as pre-roll silence.
@(private = "file")
JitterBuffer_endSpurt :: proc(jb: ^JitterBuffer) {
	endedSeq := jb.playoutSeq - 1
	jb.hasLastPlayed = true
	jb.lastPlayedSeq = endedSeq
	hasNext := false
	nextSeq: u32
	for &slot in jb.slots {
		if !slot.used {
			continue
		}
		if voiceSequenceDiff(slot.sequence, endedSeq) <= 0 {
			slot.used = false
			continue
		}
		if !hasNext || voiceSequenceDiff(slot.sequence, nextSeq) < 0 {
			nextSeq = slot.sequence
			hasNext = true
		}
	}
	if !hasNext {
		jb.inSpurt = false
		return
	}
	jb.spurtStartSeq = nextSeq
	jb.plcRun = 0
	jb.gapRun = 0
	jb.heldRun = 0
	jb.stats.spurts += 1
}

@(private = "file")
JitterBuffer_measureArrival :: proc(jb: ^JitterBuffer, sequence: u32, arrivalMS: f64) {
	// Transit is arrival minus media time; only its changes matter, so the sender's clock
	// offset cancels out. u32 media time wraps after 2.7 years, far beyond a session.
	transit := arrivalMS - f64(sequence) * VOICE_FRAME_MS
	if jb.hasTransit && abs(transit - jb.lastTransitMS) > JITTER_CLOCK_STEP_MS {
		// A step no queue could cause: the sender restarted and its sequence started over (a
		// re-join or a new client while this speaker was still held), or the receiver's clock
		// jumped. Only the transit baseline is stale; the jitter measured so far still
		// describes the path, so it is kept.
		jb.hasTransit = false
	}
	if jb.hasTransit {
		deviation := abs(transit - jb.lastTransitMS)
		jb.jitterMS += (deviation - jb.jitterMS) / 16.0
		jb.jitterSamples += 1
	}
	jb.lastTransitMS = transit
	jb.hasTransit = true
}

// JitterBuffer_push stores one received frame. arrivalMS is the receiver's clock when the
// frame arrived. Returns false when the frame was dropped (late, duplicate or invalid).
JitterBuffer_push :: proc(
	jb: ^JitterBuffer,
	sequence: u32,
	flags: u8,
	opus: []u8,
	arrivalMS: f64,
) -> bool {
	if len(opus) == 0 || len(opus) > common.VOICE_OPUS_MAX_BYTES {
		jb.stats.invalid += 1
		return false
	}
	if !jb.inSpurt {
		if jb.hasLastPlayed &&
		   voiceSequenceDiff(sequence, jb.lastPlayedSeq) <= 0 &&
		   voiceSequenceDiff(jb.lastPlayedSeq, sequence) < JITTER_SLOT_COUNT {
			jb.stats.late += 1
			return false
		}
		JitterBuffer_startSpurt(jb, sequence, arrivalMS)
	} else {
		ahead := voiceSequenceDiff(sequence, jb.playoutSeq)
		if ahead < 0 {
			jb.delayNeeded = true
			jb.delaySpare = false
			jb.stats.late += 1
			return false
		}
		if ahead >= JITTER_SLOT_COUNT {
			// Too far ahead to fit the ring: a long stall or a restarted sender. Start over
			// from this frame rather than play a stale window.
			jb.stats.resets += 1
			jb.hasTransit = false
			JitterBuffer_startSpurt(jb, sequence, arrivalMS)
		}
	}
	slot := &jb.slots[sequence % JITTER_SLOT_COUNT]
	if slot.used && slot.sequence == sequence {
		jb.stats.duplicates += 1
		return false
	}
	if sequence != jb.firstSeq {
		JitterBuffer_noteSecondFrame(jb, sequence, arrivalMS)
	}
	newer := voiceSequenceDiff(sequence, jb.newestSeq)
	if newer > 0 && jb.newestEnds {
		JitterBuffer_noteFirstFrame(jb, sequence, arrivalMS, false)
	}
	slot.used = true
	slot.sequence = sequence
	slot.flags = flags
	slot.arrivalMS = arrivalMS
	slot.length = copy(slot.data[:], opus)
	if newer >= 0 {
		jb.newestSeq = sequence
		jb.newestEnds = flags & common.VOICE_FRAME_FLAG_END_OF_SPURT != 0
	}
	if voiceSequenceDiff(sequence, jb.spurtStartSeq) < 0 {
		jb.spurtStartSeq = sequence
	}
	jb.stats.received += 1
	JitterBuffer_measureArrival(jb, sequence, arrivalMS)
	return true
}

@(private = "file")
JitterBuffer_slotFor :: proc(jb: ^JitterBuffer, sequence: u32) -> ^JitterSlot {
	slot := &jb.slots[sequence % JITTER_SLOT_COUNT]
	if slot.used && slot.sequence == sequence {
		return slot
	}
	return nil
}

// JitterBuffer_waiting is true while the next frame of a spurt is not there: JitterBuffer_next
// would give silence, a repair or a concealment for it. Whoever can still wait should, because
// the frame may come.
JitterBuffer_waiting :: proc(jb: ^JitterBuffer) -> bool {
	return jb.inSpurt && JitterBuffer_slotFor(jb, jb.playoutSeq) == nil
}

// JitterBuffer_next decides what to play for the next 20 ms of this speaker. Call it once
// per frame of output; it advances the playout position whenever it returns anything but
// Idle or a concealment that keeps the place of a late frame (JITTER_MAX_HELD_FRAMES).
//
// playsAtMS is when the output will be heard, on the clock of arrivalMS: now, plus what the sink
// still has to play before it. sinkMS is how much earlier than that a frame has to be there for the
// sink. Both only decide whether delay can be given back; without them none is.
JitterBuffer_next :: proc(jb: ^JitterBuffer, playsAtMS: f64 = 0, sinkMS: f64 = 0) -> JitterOutput {
	if !jb.inSpurt {
		return {action = .Idle}
	}
	pastNewest := int(voiceSequenceDiff(jb.playoutSeq, jb.newestSeq)) + jb.heldRun
	if pastNewest > JITTER_SPURT_TIMEOUT_FRAMES {
		// Nothing has arrived for a while: the sender stopped without an END_OF_SPURT (mute,
		// a lost last frame, or a disconnect).
		JitterBuffer_endSpurt(jb)
		return {action = .Idle}
	}
	sequence := jb.playoutSeq
	jb.playoutSeq += 1
	if slot := JitterBuffer_slotFor(jb, sequence); slot != nil {
		slot.used = false
		jb.plcRun = 0
		jb.gapRun = 0
		jb.heldRun = 0
		// The buffer's own fill level would not do: a device sink keeps two frames or more in
		// SDL's queue, and how many depends on the device.
		needed := max(f64(jb.targetDepth) * VOICE_FRAME_MS, sinkMS)
		if playsAtMS - slot.arrivalMS < needed + VOICE_FRAME_MS {
			jb.delayNeeded = true
			jb.delaySpare = false
		}
		jb.playedSince += 1
		if jb.playedSince >= jitterPeriodFrames {
			spare := !jb.delayNeeded
			JitterBuffer_startPeriod(jb)
			jb.delaySpare = spare
			jb.held = max(jb.held - 1, 0)
		}
		jb.stats.played += 1
		output := JitterOutput {
			action    = .Decode,
			sequence  = sequence,
			data      = slot.data[:slot.length],
			arrivalMS = slot.arrivalMS,
		}
		if slot.flags & common.VOICE_FRAME_FLAG_END_OF_SPURT != 0 {
			// The slot's bytes stay in place until the next push, so data is still valid.
			JitterBuffer_endSpurt(jb)
		}
		return output
	}
	if voiceSequenceDiff(sequence, jb.spurtStartSeq) < 0 {
		// Pre-roll before the first frame of the spurt: silence, not loss.
		return {action = .Silence, sequence = sequence}
	}
	if next := JitterBuffer_slotFor(jb, sequence + 1); next != nil {
		jb.plcRun = 0
		jb.gapRun = 0
		jb.stats.fec += 1
		return {action = .DecodeFEC, sequence = sequence, data = next.data[:next.length]}
	}
	jb.gapRun += 1
	jb.stats.maxGapRun = max(jb.stats.maxGapRun, u64(jb.gapRun))
	if jb.plcRun < JITTER_MAX_PLC_RUN {
		jb.plcRun += 1
		jb.stats.plc += 1
		if voiceSequenceDiff(sequence, jb.newestSeq) > 0 && jb.held < JITTER_MAX_HELD_FRAMES {
			jb.playoutSeq = sequence
			jb.held += 1
			jb.heldRun += 1
			JitterBuffer_startPeriod(jb)
			jb.stats.held += 1
		}
		return {action = .Conceal, sequence = sequence}
	}
	jb.stats.silent += 1
	return {action = .Silence, sequence = sequence}
}

// JitterBuffer_canGiveBack is true when the frame JitterBuffer_next returned last can be left out
// for the one after it, to give back 20 ms of delay (#345). Delay grows in a spurt because late
// frames are waited for, or because the sender's clock runs a little faster than the playback
// device's (6 ms a minute at 100 ppm). The next pause takes it back, but an open microphone has
// none. So one frame may go for each period (JITTER_HELD_DECAY_FRAMES) in which every frame had at
// least 20 ms more than it needed. A path that stalls more often than that keeps its delay.
JitterBuffer_canGiveBack :: proc(jb: ^JitterBuffer) -> bool {
	return jb.delaySpare && jb.inSpurt && JitterBuffer_slotFor(jb, jb.playoutSeq) != nil
}

// JitterBuffer_giveBack returns the next frame, for the place of the one returned last. Only after
// JitterBuffer_canGiveBack; the last output's data is not valid any more. A period starts with it:
// the frames before it had 20 ms more, so they say nothing about giving back another.
JitterBuffer_giveBack :: proc(jb: ^JitterBuffer, playsAtMS, sinkMS: f64) -> JitterOutput {
	JitterBuffer_startPeriod(jb)
	jb.held = max(jb.held - 1, 0)
	jb.stats.givenBack += 1
	return JitterBuffer_next(jb, playsAtMS, sinkMS)
}

// JitterBuffer_buffered is how many frames are waiting at or after the playout position.
JitterBuffer_buffered :: proc(jb: ^JitterBuffer) -> int {
	if !jb.inSpurt {
		return 0
	}
	count := 0
	for slot in jb.slots {
		if slot.used && voiceSequenceDiff(slot.sequence, jb.playoutSeq) >= 0 {
			count += 1
		}
	}
	return count
}
