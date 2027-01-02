package client

// What the sound of a shared screen is taken from (#226, docs/plan/2027-01-02-shared-sound.md
// section 4): the sound of this computer without HayChat's own, or a test source. Whatever it is,
// it hands its pieces with their time stamps to one procedure, SoundCapture_push.
//
// SoundCapture_push may run on a realtime thread (PipeWire's), so it only copies: no lock, no
// allocation, no log, no context. It fills two rings, each with this one writer and one reader:
//   .Send           the send thread (sound_send.odin), which encodes and sends
//   .EchoReference  the voice thread, for the echo canceller's reference
// A reader that stops reading loses the newest pieces, and the other one does not notice.
//
// A source belongs to the send thread: it is opened, asked what is due (poll) and closed there, so
// opening may take its time and the window never waits for it. The system's own source is in
// sound_capture_linux.odin and sound_capture_windows.odin.
//
// Specs, parsed by soundParseSourceSpec for the harness and tests:
//   tone:HZ[:HZ][:AMP]   a sine wave, or one on the left and one on the right; an amplitude is at
//                        most 1, which no tone is
//   file:PATH            raw F32LE stereo samples at 48 kHz, once, and then silence
//   gaps:PATH            the same, but nothing at all where a piece of it is silent, as PipeWire
//                        does while nothing plays
//   system               the computer's sound: never in a script that runs on a host
//   none                 nothing at all, as from a computer that plays nothing
// Strings in a parsed spec are borrowed from the spec text.

import "../common"
import "core:math"
import "core:mem"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

SOUND_SAMPLE_RATE :: 48_000
SOUND_CHANNELS :: 2
// One frame of the stream: 20 ms of each channel.
SOUND_FRAME_SAMPLES :: SOUND_SAMPLE_RATE / common.VIDEO_SOUND_FRAMES_PER_SECOND
SOUND_SAMPLE_NS :: 1e9 / f64(SOUND_SAMPLE_RATE)
// 683 ms of each channel. Both readers come every few milliseconds, and the longest piece that
// PipeWire hands out has 8192 samples.
SOUND_RING_SAMPLES :: 1 << 15
// As many as the ring holds of the shortest ones, 32 samples.
SOUND_RING_PIECES :: 1 << 10

// ── One ring ──────────────────────────────────────────────────────

// Some samples in a row, and when the first of them was played on this computer, on the client's
// own clock (time.tick_now).
SoundPiece :: struct {
	stampNS: i64,
	// Of each channel, and the first one's place among all that came through the ring.
	count:   int,
	start:   i64,
}

// A ring of samples between one writer and one reader, without a lock. The counts only grow; each
// is written by one side and published after what it counts. A piece that is published has its
// samples in the ring.
SoundRing :: struct {
	samples:       [SOUND_RING_SAMPLES * SOUND_CHANNELS]f32,
	pieces:        [SOUND_RING_PIECES]SoundPiece,
	written:       i64, // the writer's: samples of each channel
	read:          i64, // atomic
	piecesWritten: i64, // atomic
	piecesRead:    i64, // atomic
	// Pieces that did not fit, because the reader has stopped (atomic).
	dropped:       u64,
}

// Writer: copies samples, left and right in turn, into the ring. Without room for all of them none
// is taken.
SoundRing_push :: proc "contextless" (ring: ^SoundRing, samples: []f32, stampNS: i64) -> bool {
	count := len(samples) / SOUND_CHANNELS
	if count == 0 {
		return true
	}
	written := ring.written
	pieces := sync.atomic_load_explicit(&ring.piecesWritten, .Relaxed)
	used := int(written - sync.atomic_load_explicit(&ring.read, .Acquire))
	waiting := int(pieces - sync.atomic_load_explicit(&ring.piecesRead, .Acquire))
	if count > SOUND_RING_SAMPLES - used || waiting == SOUND_RING_PIECES {
		sync.atomic_add_explicit(&ring.dropped, 1, .Relaxed)
		return false
	}
	at := int(written % SOUND_RING_SAMPLES) * SOUND_CHANNELS
	length := count * SOUND_CHANNELS
	first := min(length, len(ring.samples) - at)
	copy(ring.samples[at:], samples[:first])
	copy(ring.samples[:], samples[first:length])
	ring.pieces[pieces % SOUND_RING_PIECES] = SoundPiece {
		stampNS = stampNS,
		count   = count,
		start   = written,
	}
	ring.written = written + i64(count)
	sync.atomic_store_explicit(&ring.piecesWritten, pieces + 1, .Release)
	return true
}

// Reader: the oldest piece, or ok = false. It stays in the ring until SoundRing_done.
SoundRing_peek :: proc "contextless" (ring: ^SoundRing) -> (piece: SoundPiece, ok: bool) {
	read := sync.atomic_load_explicit(&ring.piecesRead, .Relaxed)
	if read == sync.atomic_load_explicit(&ring.piecesWritten, .Acquire) {
		return {}, false
	}
	return ring.pieces[read % SOUND_RING_PIECES], true
}

// Reader: copies samples of piece from offset on (of each channel) into out, as many as there are
// and fit, and returns how many of each channel that was.
SoundRing_copy :: proc "contextless" (
	ring: ^SoundRing,
	piece: SoundPiece,
	offset: int,
	out: []f32,
) -> int {
	count := min(piece.count - offset, len(out) / SOUND_CHANNELS)
	if count <= 0 {
		return 0
	}
	at := int((piece.start + i64(offset)) % SOUND_RING_SAMPLES) * SOUND_CHANNELS
	length := count * SOUND_CHANNELS
	first := min(length, len(ring.samples) - at)
	copy(out, ring.samples[at:at + first])
	copy(out[first:], ring.samples[:length - first])
	return count
}

// Reader: gives the oldest piece's room back.
SoundRing_done :: proc "contextless" (ring: ^SoundRing) {
	piece, ok := SoundRing_peek(ring)
	if !ok {
		return
	}
	sync.atomic_store_explicit(&ring.read, piece.start + i64(piece.count), .Release)
	sync.atomic_add_explicit(&ring.piecesRead, 1, .Release)
}

// Reader: throws away all that is there, for a reader that begins later than the writer.
SoundRing_clear :: proc "contextless" (ring: ^SoundRing) {
	for {
		if _, ok := SoundRing_peek(ring); !ok {
			return
		}
		SoundRing_done(ring)
	}
}

// ── The capture ───────────────────────────────────────────────────

SoundRingReader :: enum u8 {
	Send,
	EchoReference,
}

// Made for one share and freed after it; must not move.
SoundCapture :: struct {
	rings:   [SoundRingReader]SoundRing,
	// The source came to an end by itself, with a reason for the user (atomic; SoundCapture_fail).
	problem: SoundProblem,
	// The share ends: a source that is still opening gives up (atomic).
	closing: bool,
}

// The one door for captured sound, from any one thread: samples are left and right in turn at
// 48 kHz, and stampNS is when the first of them was played on this computer, on the client's clock
// (soundStampFromSystem makes it from the system's). Pieces may have any length up to the ring's;
// where the computer plays nothing, none need to come. While it plays, the next one should be there
// SOUND_QUIET_NS after its time at the latest: otherwise the sound counts as ended.
SoundCapture_push :: proc "contextless" (capture: ^SoundCapture, samples: []f32, stampNS: i64) {
	for &ring in capture.rings {
		_ = SoundRing_push(&ring, samples, stampNS)
	}
}

// From any thread: nothing more comes, and why. The share ends, and the user is told.
SoundCapture_fail :: proc "contextless" (capture: ^SoundCapture, problem: SoundProblem) {
	sync.atomic_store(&capture.problem, problem)
}

SoundCapture_problem :: proc "contextless" (capture: ^SoundCapture) -> SoundProblem {
	return sync.atomic_load(&capture.problem)
}

// ── Why there is no sound ─────────────────────────────────────────

// Why this client's sound cannot be shared. The button is grey then, and its hint says so.
SoundProblem :: enum u8 {
	None,
	NotInVoice,
	NoScreen,
	ServerOff,
	NoPermission,
	// The system.
	NoCapture, // this build has nothing to capture sound with here
	NeedsPipeWire,
	NeedsNewerWindows,
	OtherHayChat, // another HayChat of this user runs, and both would be heard
	NoOpus,
	// While it ran.
	CaptureEnded,
}

soundProblemText :: proc(problem: SoundProblem) -> string {
	switch problem {
	case .None:
		return ""
	case .NotInVoice:
		return VIDEO_NOT_IN_VOICE_MESSAGE
	case .NoScreen:
		return "Share your screen first."
	case .ServerOff:
		return "Sharing sound is turned off on this server. An admin can turn it on."
	case .NoPermission:
		return VIDEO_NO_SCREEN_PERMISSION_MESSAGE
	case .NoCapture:
		return "HayChat cannot share the sound of this computer yet."
	case .NeedsPipeWire:
		return(
			"Sharing sound does not work on this computer. It needs PipeWire, the sound system " +
			"of newer Linux versions." \
		)
	case .NeedsNewerWindows:
		return(
			"Sharing sound does not work on this computer. It needs Windows 11, or Windows 10 " +
			"with the update 22H2." \
		)
	case .OtherHayChat:
		return(
			"HayChat is open twice on this computer. Close the other one to share sound." \
		)
	case .NoOpus:
		return(
			"HayChat cannot share sound, because a part of it is missing: the library Opus." \
		)
	case .CaptureEnded:
		return(
			"HayChat does not get the sound of this computer any more, so nobody hears it now. " +
			"Click Sound to try again." \
		)
	}
	return ""
}

// ── Time ──────────────────────────────────────────────────────────

// stampNS of another clock on the client's own, from what both show now. They may run at different
// speeds, so both are read for each piece.
soundConvertStamp :: proc "contextless" (stampNS, theirNowNS, ourNowNS: i64) -> i64 {
	return ourNowNS - (theirNowNS - stampNS)
}

// A time stamp of the system's sound (CLOCK_MONOTONIC on Linux, the performance counter in ns on
// Windows) on the client's clock.
soundStampFromSystem :: proc "contextless" (stampNS: i64) -> i64 {
	return soundConvertStamp(stampNS, soundSystemClockNS(), time.tick_now()._nsec)
}

// ── Sources ───────────────────────────────────────────────────────

SoundSourceKind :: enum u8 {
	None,
	Tone,
	File,
	System,
}

SoundSourceSpec :: struct {
	kind:      SoundSourceKind,
	// Left and right.
	toneHz:    [SOUND_CHANNELS]f64,
	amplitude: f32,
	path:      string,
	// A file's silence does not come at all.
	gaps:      bool,
}

// What the send thread does with a source. data is the source's own state.
SoundSource :: struct {
	data:  rawptr,
	// Hands over what is due by nowNS (time.tick_now). nil for one that pushes from a thread of its
	// own.
	poll:  proc(data: rawptr, nowNS: i64),
	// Nothing is pushed any more once it has returned. Frees data.
	close: proc(data: rawptr),
}

SoundSource_poll :: proc(source: ^SoundSource, nowNS: i64) {
	if source.poll != nil {
		source.poll(source.data, nowNS)
	}
}

SoundSource_close :: proc(source: ^SoundSource) {
	if source.close != nil {
		source.close(source.data)
	}
	source^ = {}
}

soundParseSourceSpec :: proc(text: string) -> (spec: SoundSourceSpec, ok: bool) {
	kind, _, rest := strings.partition(text, ":")
	switch kind {
	case "none", "system":
		spec.kind = kind == "none" ? .None : .System
		return spec, text == kind
	case "file", "gaps":
		spec.kind = .File
		spec.path = rest
		spec.gaps = kind == "gaps"
		return spec, len(rest) > 0
	case "tone":
	case:
		return {}, false
	}
	spec.kind = .Tone
	spec.amplitude = SOUND_TONE_AMPLITUDE
	tones := 0
	for field in strings.split_iterator(&rest, ":") {
		value, isNumber := strconv.parse_f64(field)
		switch {
		case !isNumber || value <= 0 || value > SOUND_SAMPLE_RATE / 2 || spec.amplitude < 0:
			return {}, false
		case value > 1 && tones < SOUND_CHANNELS:
			spec.toneHz[tones] = value
			tones += 1
		case value <= 1 && tones > 0 && len(rest) == 0:
			spec.amplitude = f32(value)
		case:
			return {}, false
		}
	}
	if tones == 1 {
		spec.toneHz[1] = spec.toneHz[0]
	}
	return spec, tones > 0
}

SOUND_TONE_AMPLITUDE :: f32(0.5)
// The test sources hand over pieces of 10 ms, as Windows does.
SOUND_TEST_PIECE_SAMPLES :: SOUND_SAMPLE_RATE / 100
// A send thread that stood still for longer than this missed the rest, as it would of a real
// source.
SOUND_TEST_BACKLOG_NS :: i64(200_000_000)

// The source of tone:, file: and gaps:.
@(private = "file")
SoundTestSource :: struct {
	capture:   ^SoundCapture,
	spec:      SoundSourceSpec,
	bytes:     []u8, // owned file contents
	samples:   []f32, // view of bytes
	started:   bool,
	startNS:   i64,
	// Of each channel, handed over so far.
	position:  i64,
	allocator: mem.Allocator,
}

// Opens what spec names for capture (send thread). On failure problem says why.
soundOpenSource :: proc(
	capture: ^SoundCapture,
	spec: SoundSourceSpec,
	allocator := context.allocator,
) -> (
	source: SoundSource,
	problem: SoundProblem,
) {
	switch spec.kind {
	case .None:
		return {}, .None
	case .System:
		return soundSystemOpen(capture)
	case .Tone, .File:
	}
	test := new(SoundTestSource, allocator)
	test.capture = capture
	test.spec = spec
	test.allocator = allocator
	if spec.kind == .File {
		bytes, readErr := os.read_entire_file_from_path(spec.path, allocator)
		if readErr != nil {
			free(test, allocator)
			return {}, .CaptureEnded
		}
		test.bytes = bytes
		test.samples = mem.slice_data_cast([]f32, bytes[:len(bytes) / 8 * 8])
	}
	return SoundSource{data = test, poll = soundTestSourcePoll, close = soundTestSourceClose}, .None
}

@(private = "file")
soundTestSourcePoll :: proc(data: rawptr, nowNS: i64) {
	test := (^SoundTestSource)(data)
	if !test.started {
		test.started = true
		test.startNS = nowNS
	}
	stampOf :: proc(test: ^SoundTestSource, position: i64) -> i64 {
		return test.startNS + i64(f64(position) * SOUND_SAMPLE_NS)
	}
	// A piece is there when its last sample has been played.
	for stampOf(test, test.position + SOUND_TEST_PIECE_SAMPLES) <= nowNS {
		stampNS := stampOf(test, test.position)
		piece: [SOUND_TEST_PIECE_SAMPLES * SOUND_CHANNELS]f32
		for &sample, index in piece {
			at := test.position + i64(index / SOUND_CHANNELS)
			channel := index % SOUND_CHANNELS
			if test.spec.kind == .Tone {
				turns := f64(at) * test.spec.toneHz[channel] / SOUND_SAMPLE_RATE
				turns -= math.floor(turns)
				sample = test.spec.amplitude * f32(math.sin(turns * 2 * math.PI))
			} else if place := at * SOUND_CHANNELS + i64(channel); place < i64(len(test.samples)) {
				sample = test.samples[place]
			}
		}
		quiet := test.spec.gaps && soundIsSilent(piece[:])
		if !quiet && nowNS - stampNS <= SOUND_TEST_BACKLOG_NS {
			SoundCapture_push(test.capture, piece[:], stampNS)
		}
		test.position += SOUND_TEST_PIECE_SAMPLES
	}
}

@(private = "file")
soundTestSourceClose :: proc(data: rawptr) {
	test := (^SoundTestSource)(data)
	delete(test.bytes, test.allocator)
	free(test, test.allocator)
}
