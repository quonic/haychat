package client

// The video engine core (#89 design 8.1, #206): a send pipeline per local stream (source →
// capture thread → single-slot mailbox → encode thread → encoded frames), a decode stage per
// received stream (whole encoded frames → frame store), and a local loopback that feeds one
// into the other with no network, for tests and a self view. Fragmenting, pacing, sealing and
// the network (V-D) sit behind VideoSenderConfig.onEncoded and VideoDecoderStage_decode; the
// UI (V-E) reads the frame store.
//
// Threads: VideoSender_start runs the capture thread (pulls the source, drops frames above the
// frame rate limit, converts and scales into the mailbox's picture) and the encode thread (takes
// the newest picture, encodes, calls onEncoded). The mailbox holds one picture: a newer one
// replaces an older one that was not encoded yet, so a slow encoder never builds a queue.
// Other threads change a running sender only through its atomic controls (setTargetKbps,
// setLimits, setPaused, requestKeyframe). Tests run a sender without threads: VideoSender_step
// captures and encodes exactly one frame on the calling thread.
//
// No allocation per frame: pictures are allocated when their size grows, and libvpx and libyuv
// allocate inside the wrapper (create, a size change), never on HayChat's heap per frame.

import "base:runtime"
import "core:sync"
import "core:thread"
import "core:time"
import "../common"
import "vpx"

VIDEO_DEFAULT_TEMPORAL_LAYERS :: 3
// A keyframe at least this often in case a keyframe request was lost (design section 3).
VIDEO_CAMERA_KEYFRAME_INTERVAL_SECONDS :: 10
VIDEO_SCREEN_KEYFRAME_INTERVAL_SECONDS :: 30
// How long the capture and encode threads wait before checking whether to stop.
VIDEO_THREAD_POLL_MS :: 50
VIDEO_ERROR_TEXT_SIZE :: 256

// One encoded frame, borrowed for the duration of the onEncoded call.
VideoEncodedFrame :: struct {
	kind:        common.VideoStreamKind,
	// Counts the stream run's encoded frames from 0.
	frameNumber: u32,
	// The capture clock at 90 kHz (wraps).
	timestamp:   u32,
	flags:       vpx.FrameFlags,
	temporalID:  int,
	width:       int,
	height:      int,
	data:        []u8,
}

// vpx.FrameFlags are the fragment header's flag bits 0..2, so a frame's flags go on the wire
// as they are; the decoder's default limit is the largest size a server lets a stream send.
#assert(u8(1) << u8(vpx.FrameFlag.Keyframe) == common.VIDEO_FRAGMENT_FLAG_KEYFRAME)
#assert(u8(1) << u8(vpx.FrameFlag.LayerSync) == common.VIDEO_FRAGMENT_FLAG_LAYER_SYNC)
#assert(u8(1) << u8(vpx.FrameFlag.Discardable) == common.VIDEO_FRAGMENT_FLAG_DISCARDABLE)
// No frame the encoder makes is too large to seal and send (#351); a plain one may have 18 bytes
// more, which nothing gains by using.
#assert(vpx.MAX_FRAME_BYTES == common.VIDEO_E2EE_FRAME_MAX_BYTES)
#assert(vpx.DECODE_DEFAULT_MAX_WIDTH == common.VIDEO_SETTINGS_WIDTH_MAX)
#assert(vpx.DECODE_DEFAULT_MAX_HEIGHT == common.VIDEO_SETTINGS_HEIGHT_MAX)

// Called on the encode thread (or the thread calling VideoSender_step) for each frame.
VideoEncodedFrameProc :: #type proc(userdata: rawptr, frame: ^VideoEncodedFrame)

// ── Frame rate limit ──────────────────────────────────────────────

// Keeps frames at most maxFps apart on the 90 kHz capture clock, with a quarter interval of
// tolerance for capture jitter; a source that falls behind starts over rather than bursting.
VideoRateLimiter :: struct {
	maxFps:  int,
	started: bool,
	next:    i64,
}

VideoRateLimiter_accept :: proc(limiter: ^VideoRateLimiter, timestamp: i64, maxFps: int) -> bool {
	if maxFps <= 0 {
		return true
	}
	if maxFps != limiter.maxFps {
		limiter^ = {maxFps = maxFps}
	}
	interval := i64(common.VIDEO_TIMESTAMP_RATE / maxFps)
	if !limiter.started {
		limiter.started = true
		limiter.next = timestamp + interval
		return true
	}
	if timestamp + interval / 4 < limiter.next {
		return false
	}
	limiter.next += interval
	if limiter.next < timestamp {
		limiter.next = timestamp + interval
	}
	return true
}

// ── Mailbox ───────────────────────────────────────────────────────

// The single slot between the capture thread and the encode thread. Each side owns one
// picture and swaps it with the slot's under the mutex, so a picture is never copied.
VideoCaptureMailbox :: struct {
	mutex:    sync.Mutex,
	cond:     sync.Cond,
	slot:     VideoPicture,
	hasFrame: bool,
	// Pictures replaced before the encode thread took them.
	replaced: u64,
}

// VideoCaptureMailbox_put hands picture over and gives the caller the slot's old picture to
// fill next.
VideoCaptureMailbox_put :: proc(mailbox: ^VideoCaptureMailbox, picture: ^VideoPicture) {
	sync.mutex_lock(&mailbox.mutex)
	mailbox.slot, picture^ = picture^, mailbox.slot
	if mailbox.hasFrame {
		mailbox.replaced += 1
	}
	mailbox.hasFrame = true
	sync.mutex_unlock(&mailbox.mutex)
	sync.cond_signal(&mailbox.cond)
}

// VideoCaptureMailbox_take swaps the newest picture into picture, waiting up to timeoutMS.
VideoCaptureMailbox_take :: proc(
	mailbox: ^VideoCaptureMailbox,
	picture: ^VideoPicture,
	timeoutMS: int,
) -> bool {
	sync.mutex_lock(&mailbox.mutex)
	defer sync.mutex_unlock(&mailbox.mutex)
	if !mailbox.hasFrame && timeoutMS > 0 {
		_ = sync.cond_wait_with_timeout(
			&mailbox.cond,
			&mailbox.mutex,
			time.Duration(timeoutMS) * time.Millisecond,
		)
	}
	if !mailbox.hasFrame {
		return false
	}
	mailbox.slot, picture^ = picture^, mailbox.slot
	mailbox.hasFrame = false
	return true
}

VideoCaptureMailbox_wake :: proc(mailbox: ^VideoCaptureMailbox) {
	sync.cond_broadcast(&mailbox.cond)
}

VideoCaptureMailbox_destroy :: proc(mailbox: ^VideoCaptureMailbox) {
	VideoPicture_destroy(&mailbox.slot)
	mailbox.hasFrame = false
}

// ── Sender ────────────────────────────────────────────────────────

VideoSenderConfig :: struct {
	kind:                    common.VideoStreamKind,
	// Caps from the server (ServerVideoBitrate) and the user's settings; 0 is the source's own.
	maxWidth:                int,
	maxHeight:               int,
	maxFps:                  int,
	targetKbps:              int,
	// 1..vpx.MAX_TEMPORAL_LAYERS; 0 is VIDEO_DEFAULT_TEMPORAL_LAYERS (L1T3).
	temporalLayers:          int,
	// The encoder's threads (0: min(cores, 4)) and cpu-used (0: the kind's default).
	threads:                 int,
	cpuUsed:                 int,
	// 0 takes the kind's default; negative never forces one by time.
	keyframeIntervalSeconds: int,
	onEncoded:               VideoEncodedFrameProc,
	onEncodedUserdata:       rawptr,
	// Since when the stream's time stamps count, on time.tick_now's clock: 0 for the source's own
	// start. A screen and its sound have the same (#226).
	originNS:                i64,
	// Self view: when set, each picture is published here under previewKey before encoding.
	previewStore:            ^VideoFrameStore,
	previewKey:              VideoStreamKey,
}

// Counters, written with relaxed atomics by the sender's threads; read with
// VideoSender_stats.
VideoSenderStats :: struct {
	framesCaptured:  u64,
	// Dropped by the frame rate limit.
	framesRateLimited: u64,
	// Replaced in the mailbox before the encoder took them.
	framesReplaced:  u64,
	// Captured while paused (not encoded).
	framesPaused:    u64,
	framesEncoded:   u64,
	keyframes:       u64,
	bytesEncoded:    u64,
	encodeErrors:    u64,
	// Encodes made on top of one for each picture, because its frame was too large to send
	// (vpx.MAX_FRAME_BYTES, #351).
	encodesRepeated: u64,
	convertErrors:   u64,
	convertTotalUS:  u64,
	// The encoder's own time (wall clock). onEncoded runs inside the encode call and waits for the
	// pacer there, most of a call's time (#236); its time is not in these.
	encodeTotalUS:   u64,
	encodeMaxUS:     u64,
	width:           int,
	height:          int,
	targetKbps:      int,
}

VideoStepResult :: enum {
	Encoded,
	// The frame went to the encoder, which put nothing out.
	NoOutput,
	RateLimited,
	Paused,
	NoFrame,
	EndOfStream,
	Error,
}

VideoSender :: struct {
	config:           VideoSenderConfig,
	source:           VideoSource,
	sourceOpen:       bool,
	encoder:          ^vpx.Encoder,
	encoderConfig:    vpx.EncoderConfig,
	mailbox:          VideoCaptureMailbox,
	// The capture thread's picture to fill, and the encode thread's picture to encode.
	capturePicture:   VideoPicture,
	encodePicture:    VideoPicture,
	scratch:          []u8,
	rateLimiter:      VideoRateLimiter,
	nextFrameNumber:  u32,
	lastKeyframeAt:   i64,
	hasKeyframe:      bool,
	appliedKbps:      int,
	previewSlot:      ^VideoFrameSlot,
	// Live controls (atomics).
	targetKbps:       int,
	maxWidth:         int,
	maxHeight:        int,
	maxFps:           int,
	paused:           bool,
	keyframeWanted:   bool,
	stopping:         bool,
	// Set by the capture thread when the source ended (EndOfStream) or failed (Error); the
	// owner ends the stream (VideoSender_captureEnded).
	captureEnded:     bool,
	captureFailed:    bool,
	stats:            VideoSenderStats,
	captureThread:    ^thread.Thread,
	encodeThread:     ^thread.Thread,
	callbackContext:  runtime.Context,
	// What config.originNS adds to the source's time stamps. The capture thread sets it before it
	// hands over the first picture.
	timestampBase:    i64,
	hasTimestampBase: bool,
	// The frame being reported to onEncoded (encode thread only).
	pendingTimestamp: i64,
	pendingWidth:     int,
	pendingHeight:    int,
	// How long onEncoded took for the picture that is being encoded.
	deliveryTime:     time.Duration,
	errorMutex:       sync.Mutex,
	errorBuffer:      [VIDEO_ERROR_TEXT_SIZE]u8,
	errorLength:      int,
	allocator:        runtime.Allocator,
}

@(private = "file")
VideoSender_setError :: proc(sender: ^VideoSender, text: string) {
	sync.mutex_lock(&sender.errorMutex)
	defer sync.mutex_unlock(&sender.errorMutex)
	sender.errorLength = copy(sender.errorBuffer[:], text)
}

// VideoSender_lastError is the last failure's text (a copy in the temp allocator).
VideoSender_lastError :: proc(sender: ^VideoSender, allocator := context.temp_allocator) -> string {
	sync.mutex_lock(&sender.errorMutex)
	defer sync.mutex_unlock(&sender.errorMutex)
	text := make([]u8, sender.errorLength, allocator)
	copy(text, sender.errorBuffer[:sender.errorLength])
	return string(text)
}

videoKindDefaultKeyframeInterval :: proc(kind: common.VideoStreamKind) -> int {
	if kind == .Screen {
		return VIDEO_SCREEN_KEYFRAME_INTERVAL_SECONDS
	}
	return VIDEO_CAMERA_KEYFRAME_INTERVAL_SECONDS
}

@(private = "file")
videoVpxKind :: proc(kind: common.VideoStreamKind) -> vpx.Kind {
	return kind == .Screen ? .Screen : .Camera
}

// VideoSender_open takes ownership of source (closed by VideoSender_close, also on failure)
// and opens the encoder for the source's size within the caps, on the calling thread, so
// errors come back here. Needs the video library (vpx.load).
VideoSender_open :: proc(
	sender: ^VideoSender,
	config: VideoSenderConfig,
	source: VideoSource,
	allocator := context.allocator,
) -> bool {
	sender^ = {}
	sender.config = config
	sender.source = source
	sender.sourceOpen = true
	sender.allocator = allocator
	if sender.config.temporalLayers == 0 {
		sender.config.temporalLayers = VIDEO_DEFAULT_TEMPORAL_LAYERS
	}
	if sender.config.keyframeIntervalSeconds == 0 {
		sender.config.keyframeIntervalSeconds = videoKindDefaultKeyframeInterval(config.kind)
	}
	sender.targetKbps = config.targetKbps
	sender.maxWidth = config.maxWidth
	sender.maxHeight = config.maxHeight
	sender.maxFps = config.maxFps
	if !vpx.load() {
		VideoSender_setError(sender, vpx.loadError())
		VideoSender_close(sender)
		return false
	}
	width, height := videoFitSize(source.width, source.height, config.maxWidth, config.maxHeight)
	fps := config.maxFps > 0 ? min(config.maxFps, source.fps) : source.fps
	sender.encoderConfig = {
		kind           = videoVpxKind(config.kind),
		width          = i32(width),
		height         = i32(height),
		fps            = i32(max(fps, 1)),
		targetKbps     = i32(clamp(config.targetKbps, vpx.MIN_KBPS, vpx.MAX_KBPS)),
		temporalLayers = i32(sender.config.temporalLayers),
		threads        = i32(config.threads),
		cpuUsed        = i32(config.cpuUsed),
	}
	errorBuffer: [VIDEO_ERROR_TEXT_SIZE]u8
	encoder, errorText := vpx.encoderCreate(sender.encoderConfig, errorBuffer[:])
	if encoder == nil {
		VideoSender_setError(sender, errorText)
		VideoSender_close(sender)
		return false
	}
	sender.encoder = encoder
	sender.appliedKbps = int(sender.encoderConfig.targetKbps)
	scratchSize := vpx.convertScratchSize(source.width, source.height)
	if scratchSize > 0 {
		sender.scratch = make([]u8, scratchSize, allocator)
	}
	if config.previewStore != nil {
		sender.previewSlot = VideoFrameStore_openWriter(config.previewStore, config.previewKey)
	}
	return true
}

// VideoSender_close stops the threads if they run and frees everything. Safe after a failed
// open and twice.
VideoSender_close :: proc(sender: ^VideoSender) {
	VideoSender_stop(sender)
	if sender.encoder != nil {
		vpx.encoderDestroy(sender.encoder)
		sender.encoder = nil
	}
	if sender.sourceOpen {
		VideoSource_close(&sender.source)
		sender.sourceOpen = false
	}
	if sender.previewSlot != nil {
		VideoFrameStore_closeWriter(sender.previewSlot)
		sender.previewSlot = nil
	}
	VideoCaptureMailbox_destroy(&sender.mailbox)
	VideoPicture_destroy(&sender.capturePicture)
	VideoPicture_destroy(&sender.encodePicture)
	if sender.scratch != nil {
		delete(sender.scratch, sender.allocator)
		sender.scratch = nil
	}
}

// ── Controls (any thread) ─────────────────────────────────────────

VideoSender_setTargetKbps :: proc(sender: ^VideoSender, kbps: int) {
	sync.atomic_store(&sender.targetKbps, clamp(kbps, vpx.MIN_KBPS, vpx.MAX_KBPS))
}

// VideoSender_setLimits caps the encoded size (keeping the aspect ratio) and frame rate; 0 is
// no cap. A new size restarts the encoder at its next frame (a keyframe).
VideoSender_setLimits :: proc(sender: ^VideoSender, maxWidth, maxHeight, maxFps: int) {
	sync.atomic_store(&sender.maxWidth, max(maxWidth, 0))
	sync.atomic_store(&sender.maxHeight, max(maxHeight, 0))
	sync.atomic_store(&sender.maxFps, max(maxFps, 0))
}

// VideoSender_setPaused stops encoding (the source stays open) until unpaused; the first frame
// after a pause is a keyframe.
VideoSender_setPaused :: proc(sender: ^VideoSender, paused: bool) {
	if !sync.atomic_exchange(&sender.paused, paused) || paused {
		return
	}
	sync.atomic_store(&sender.keyframeWanted, true)
}

VideoSender_requestKeyframe :: proc(sender: ^VideoSender) {
	sync.atomic_store(&sender.keyframeWanted, true)
}

// Whether the capture thread stopped because its source ended or failed (the reason of a
// failure is VideoSender_lastError). Any thread.
VideoSender_captureEnded :: proc(sender: ^VideoSender) -> (ended: bool, failed: bool) {
	return sync.atomic_load(&sender.captureEnded), sync.atomic_load(&sender.captureFailed)
}

VideoSender_stats :: proc(sender: ^VideoSender) -> VideoSenderStats {
	stats: VideoSenderStats
	stats.framesCaptured = sync.atomic_load_explicit(&sender.stats.framesCaptured, .Relaxed)
	stats.framesRateLimited = sync.atomic_load_explicit(&sender.stats.framesRateLimited, .Relaxed)
	stats.framesPaused = sync.atomic_load_explicit(&sender.stats.framesPaused, .Relaxed)
	stats.framesEncoded = sync.atomic_load_explicit(&sender.stats.framesEncoded, .Relaxed)
	stats.keyframes = sync.atomic_load_explicit(&sender.stats.keyframes, .Relaxed)
	stats.bytesEncoded = sync.atomic_load_explicit(&sender.stats.bytesEncoded, .Relaxed)
	stats.encodeErrors = sync.atomic_load_explicit(&sender.stats.encodeErrors, .Relaxed)
	stats.encodesRepeated = sync.atomic_load_explicit(&sender.stats.encodesRepeated, .Relaxed)
	stats.convertErrors = sync.atomic_load_explicit(&sender.stats.convertErrors, .Relaxed)
	stats.convertTotalUS = sync.atomic_load_explicit(&sender.stats.convertTotalUS, .Relaxed)
	stats.encodeTotalUS = sync.atomic_load_explicit(&sender.stats.encodeTotalUS, .Relaxed)
	stats.encodeMaxUS = sync.atomic_load_explicit(&sender.stats.encodeMaxUS, .Relaxed)
	stats.width = sync.atomic_load_explicit(&sender.stats.width, .Relaxed)
	stats.height = sync.atomic_load_explicit(&sender.stats.height, .Relaxed)
	stats.targetKbps = sync.atomic_load_explicit(&sender.stats.targetKbps, .Relaxed)
	sync.mutex_lock(&sender.mailbox.mutex)
	stats.framesReplaced = sender.mailbox.replaced
	sync.mutex_unlock(&sender.mailbox.mutex)
	return stats
}

// A time in the unit of the time stamps.
videoTicksFromNS :: proc(ns: i64) -> i64 {
	TICKS_PER_MS :: common.VIDEO_TIMESTAMP_RATE / 1000
	return ns / 1_000_000 * TICKS_PER_MS + ns % 1_000_000 * TICKS_PER_MS / 1_000_000
}

@(private = "file")
videoAddRelaxed :: proc(counter: ^u64, value: u64) {
	sync.atomic_add_explicit(counter, value, .Relaxed)
}

@(private = "file")
videoMaxRelaxed :: proc(counter: ^u64, value: u64) {
	if value > sync.atomic_load_explicit(counter, .Relaxed) {
		sync.atomic_store_explicit(counter, value, .Relaxed)
	}
}

// ── Capture stage ─────────────────────────────────────────────────

@(private = "file")
VideoCaptureResult :: enum {
	Captured,
	RateLimited,
	Paused,
	NoFrame,
	EndOfStream,
	Error,
}

// One pull from the source: rate limit, then convert and scale into the capture picture and
// hand it to the mailbox.
@(private = "file")
VideoSender_captureOnce :: proc(sender: ^VideoSender, timeoutMS: int) -> VideoCaptureResult {
	frame: VideoSourceFrame
	switch VideoSource_nextFrame(&sender.source, &frame, timeoutMS) {
	case .Frame:
	case .NoFrame:
		return .NoFrame
	case .EndOfStream:
		return .EndOfStream
	case .Error:
		VideoSender_setError(sender, VideoSource_lastError(&sender.source))
		return .Error
	}
	videoAddRelaxed(&sender.stats.framesCaptured, 1)
	if sender.config.originNS != 0 && !sender.hasTimestampBase {
		// The source counts from about now.
		sinceNS := time.tick_now()._nsec - sender.config.originNS
		sender.timestampBase = videoTicksFromNS(sinceNS) - frame.timestamp
		sender.hasTimestampBase = true
	}
	maxFps := sync.atomic_load(&sender.maxFps)
	if !VideoRateLimiter_accept(&sender.rateLimiter, frame.timestamp, maxFps) {
		videoAddRelaxed(&sender.stats.framesRateLimited, 1)
		return .RateLimited
	}
	if sync.atomic_load(&sender.paused) {
		videoAddRelaxed(&sender.stats.framesPaused, 1)
		return .Paused
	}
	width, height := videoFitSize(
		frame.width,
		frame.height,
		sync.atomic_load(&sender.maxWidth),
		sync.atomic_load(&sender.maxHeight),
	)
	picture := &sender.capturePicture
	if !VideoPicture_resize(picture, width, height, sender.allocator) {
		videoAddRelaxed(&sender.stats.convertErrors, 1)
		return .Error
	}
	scratchSize := vpx.convertScratchSize(frame.width, frame.height)
	if len(sender.scratch) < scratchSize && frame.format != .I420 {
		// The source grew (a camera mode change): the only allocation outside a size change.
		delete(sender.scratch, sender.allocator)
		sender.scratch = make([]u8, scratchSize, sender.allocator)
	}
	started := time.tick_now()
	source := vpx.SourceImage {
		format  = frame.format,
		width   = i32(frame.width),
		height  = i32(frame.height),
		planes  = frame.planes,
		strides = {i32(frame.strides[0]), i32(frame.strides[1]), i32(frame.strides[2])},
	}
	if !vpx.convertToI420(source, VideoPicture_buffer(picture), sender.scratch) {
		videoAddRelaxed(&sender.stats.convertErrors, 1)
		VideoSender_setError(sender, "converting the captured picture failed")
		return .Error
	}
	videoAddRelaxed(
		&sender.stats.convertTotalUS,
		u64(time.duration_microseconds(time.tick_since(started))),
	)
	picture.timestamp = frame.timestamp
	picture.frameNumber = frame.index
	VideoCaptureMailbox_put(&sender.mailbox, picture)
	return .Captured
}

// ── Encode stage ──────────────────────────────────────────────────

@(private = "file")
videoSenderEncodedCallback :: proc "c" (userdata: rawptr, frame: ^vpx.EncodedFrame) {
	sender := (^VideoSender)(userdata)
	context = sender.callbackContext
	if .Keyframe in frame.flags {
		videoAddRelaxed(&sender.stats.keyframes, 1)
		sender.lastKeyframeAt = sender.pendingTimestamp
		sender.hasKeyframe = true
	}
	videoAddRelaxed(&sender.stats.framesEncoded, 1)
	videoAddRelaxed(&sender.stats.bytesEncoded, u64(frame.size))
	// 0 encodes: a library that does not count them.
	videoAddRelaxed(&sender.stats.encodesRepeated, u64(max(frame.encodes - 1, 0)))
	encoded := VideoEncodedFrame {
		kind        = sender.config.kind,
		frameNumber = sender.nextFrameNumber,
		timestamp   = u32((sender.pendingTimestamp + sender.timestampBase) & 0xffff_ffff),
		flags       = frame.flags,
		temporalID  = int(frame.temporalID),
		width       = sender.pendingWidth,
		height      = sender.pendingHeight,
		data        = frame.data[:frame.size],
	}
	sender.nextFrameNumber += 1
	if sender.config.onEncoded != nil {
		started := time.tick_now()
		sender.config.onEncoded(sender.config.onEncodedUserdata, &encoded)
		sender.deliveryTime += time.tick_since(started)
	}
}

// Encodes the encode picture: applies a new bitrate or size first, publishes the self view,
// decides on a keyframe.
@(private = "file")
VideoSender_encodePicture :: proc(sender: ^VideoSender) -> VideoStepResult {
	picture := &sender.encodePicture
	if sync.atomic_load(&sender.paused) {
		videoAddRelaxed(&sender.stats.framesPaused, 1)
		return .Paused
	}
	kbps := sync.atomic_load(&sender.targetKbps)
	width := i32(picture.width)
	height := i32(picture.height)
	maxFps := sync.atomic_load(&sender.maxFps)
	fps := i32(maxFps > 0 ? min(maxFps, sender.source.fps) : sender.source.fps)
	if width != sender.encoderConfig.width ||
	   height != sender.encoderConfig.height ||
	   fps != sender.encoderConfig.fps {
		sender.encoderConfig.width = width
		sender.encoderConfig.height = height
		sender.encoderConfig.fps = max(fps, 1)
		sender.encoderConfig.targetKbps = i32(kbps)
		if !vpx.encoderReconfigure(sender.encoder, sender.encoderConfig) {
			videoAddRelaxed(&sender.stats.encodeErrors, 1)
			VideoSender_setError(sender, vpx.encoderError(sender.encoder))
			return .Error
		}
		sender.appliedKbps = kbps
	} else if kbps != sender.appliedKbps {
		if vpx.encoderSetBitrate(sender.encoder, kbps) {
			sender.encoderConfig.targetKbps = i32(kbps)
			sender.appliedKbps = kbps
		} else {
			videoAddRelaxed(&sender.stats.encodeErrors, 1)
			VideoSender_setError(sender, vpx.encoderError(sender.encoder))
		}
	}
	sync.atomic_store_explicit(&sender.stats.width, int(width), .Relaxed)
	sync.atomic_store_explicit(&sender.stats.height, int(height), .Relaxed)
	sync.atomic_store_explicit(&sender.stats.targetKbps, sender.appliedKbps, .Relaxed)
	if sender.previewSlot != nil {
		if preview := VideoFrameSlot_backPicture(sender.previewSlot, picture.width, picture.height);
		   preview != nil {
			copy(preview.buffer, picture.buffer[:videoI420Size(picture.width, picture.height)])
			preview.timestamp = picture.timestamp
			preview.frameNumber = picture.frameNumber
			VideoFrameSlot_publish(sender.previewSlot)
		}
	}
	forceKeyframe := sync.atomic_exchange(&sender.keyframeWanted, false)
	interval := sender.config.keyframeIntervalSeconds
	if interval > 0 &&
	   sender.hasKeyframe &&
	   picture.timestamp - sender.lastKeyframeAt >=
		   i64(interval) * common.VIDEO_TIMESTAMP_RATE {
		forceKeyframe = true
	}
	sender.pendingTimestamp = picture.timestamp
	sender.pendingWidth = picture.width
	sender.pendingHeight = picture.height
	sender.callbackContext = context
	sender.deliveryTime = 0
	started := time.tick_now()
	result := vpx.encoderEncode(
		sender.encoder,
		VideoPicture_image(picture),
		picture.timestamp,
		forceKeyframe,
		videoSenderEncodedCallback,
		sender,
	)
	encodeTime := time.tick_since(started) - sender.deliveryTime
	elapsedUS := u64(time.duration_microseconds(encodeTime))
	videoAddRelaxed(&sender.stats.encodeTotalUS, elapsedUS)
	videoMaxRelaxed(&sender.stats.encodeMaxUS, elapsedUS)
	if result < 0 {
		videoAddRelaxed(&sender.stats.encodeErrors, 1)
		VideoSender_setError(sender, vpx.encoderError(sender.encoder))
		return .Error
	}
	return result > 0 ? .Encoded : .NoOutput
}

// VideoSender_step captures and encodes one frame on the calling thread, for tests and tools
// that run without the sender's threads (use an unpaced source). onEncoded is called before it
// returns.
VideoSender_step :: proc(sender: ^VideoSender) -> VideoStepResult {
	switch VideoSender_captureOnce(sender, 0) {
	case .Captured:
	case .RateLimited:
		return .RateLimited
	case .Paused:
		return .Paused
	case .NoFrame:
		return .NoFrame
	case .EndOfStream:
		return .EndOfStream
	case .Error:
		return .Error
	}
	if !VideoCaptureMailbox_take(&sender.mailbox, &sender.encodePicture, 0) {
		return .NoFrame
	}
	return VideoSender_encodePicture(sender)
}

// ── Threads ───────────────────────────────────────────────────────

@(private = "file")
videoSenderCaptureThread :: proc(data: rawptr) {
	sender := (^VideoSender)(data)
	common.setThreadName("hc-vcapture")
	for !sync.atomic_load(&sender.stopping) {
		switch VideoSender_captureOnce(sender, VIDEO_THREAD_POLL_MS) {
		case .Captured, .RateLimited, .Paused, .NoFrame:
		case .EndOfStream:
			// The encode thread drains what is in the mailbox; the stream stays open until
			// stopped (the owner ends it and says why: VideoSender_captureEnded).
			sync.atomic_store(&sender.captureEnded, true)
			return
		case .Error:
			sync.atomic_store(&sender.captureFailed, true)
			sync.atomic_store(&sender.captureEnded, true)
			return
		}
	}
}

@(private = "file")
videoSenderEncodeThread :: proc(data: rawptr) {
	sender := (^VideoSender)(data)
	common.setThreadName("hc-vencode")
	for !sync.atomic_load(&sender.stopping) {
		if !VideoCaptureMailbox_take(&sender.mailbox, &sender.encodePicture, VIDEO_THREAD_POLL_MS) {
			continue
		}
		_ = VideoSender_encodePicture(sender)
	}
}

// VideoSender_start runs the capture and encode threads (use a paced source). onEncoded is
// then called on the encode thread.
VideoSender_start :: proc(sender: ^VideoSender) -> bool {
	if sender.encoder == nil || sender.captureThread != nil {
		return false
	}
	sync.atomic_store(&sender.stopping, false)
	sender.encodeThread = thread.create_and_start_with_data(
		sender,
		videoSenderEncodeThread,
		context,
	)
	sender.captureThread = thread.create_and_start_with_data(
		sender,
		videoSenderCaptureThread,
		context,
	)
	return sender.captureThread != nil && sender.encodeThread != nil
}

// VideoSender_stop joins the threads; the sender stays open (start again, or close).
VideoSender_stop :: proc(sender: ^VideoSender) {
	sync.atomic_store(&sender.stopping, true)
	VideoCaptureMailbox_wake(&sender.mailbox)
	if sender.captureThread != nil {
		thread.join(sender.captureThread)
		thread.destroy(sender.captureThread)
		sender.captureThread = nil
	}
	if sender.encodeThread != nil {
		thread.join(sender.encodeThread)
		thread.destroy(sender.encodeThread)
		sender.encodeThread = nil
	}
}

// ── Decode stage ──────────────────────────────────────────────────

VideoDecodeOutcome :: enum {
	// Decoded and published.
	Picture,
	// The frame showed no picture.
	NoPicture,
	// Decoded against a missing reference: not published; ask for a keyframe.
	Corrupted,
	// The decoder refused the frame: ask for a keyframe.
	Error,
	// The frame declares a picture above the stage's size limit and was refused before libvpx
	// read it (design 7: frames come from other peers). Not published; a keyframe request
	// would bring the same size again, so the stream is the sender's problem.
	TooLarge,
}

VideoDecoderStats :: struct {
	framesDecoded: u64,
	noPicture:     u64,
	corrupted:     u64,
	errors:        u64,
	tooLarge:      u64,
	decodeTotalUS: u64,
	decodeMaxUS:   u64,
	width:         int,
	height:        int,
}

// Called with each decoded picture before it is published (sinks: the harness's pattern
// reader, counters, a file); the picture is valid only during the call.
VideoPictureProc :: #type proc(userdata: rawptr, key: VideoStreamKey, picture: ^VideoPicture)

// One received stream's decoder. Used by one thread (the receive thread, or the loopback's
// encode thread); with a store it is the stream's frame store writer.
VideoDecoderStage :: struct {
	key:               VideoStreamKey,
	decoder:           ^vpx.Decoder,
	// The largest picture the stage accepts (VideoDecoderStage_open).
	maxWidth:          int,
	maxHeight:         int,
	slot:              ^VideoFrameSlot,
	// Without a store, pictures land here.
	picture:           VideoPicture,
	onPicture:         VideoPictureProc,
	onPictureUserdata: rawptr,
	stats:             VideoDecoderStats,
	errorBuffer:       [VIDEO_ERROR_TEXT_SIZE]u8,
	errorLength:       int,
	allocator:         runtime.Allocator,
}

// VideoDecoderStage_open makes the decoder; with store set it opens the stream's writer there
// (false when the stream already has one). The decoder refuses any frame wider than maxWidth or
// taller than maxHeight before libvpx reads it; the default is the largest size a server lets a
// stream send (common.VIDEO_SETTINGS_WIDTH_MAX x VIDEO_SETTINGS_HEIGHT_MAX).
VideoDecoderStage_open :: proc(
	stage: ^VideoDecoderStage,
	key: VideoStreamKey,
	store: ^VideoFrameStore,
	threads := 0,
	allocator := context.allocator,
	maxWidth := common.VIDEO_SETTINGS_WIDTH_MAX,
	maxHeight := common.VIDEO_SETTINGS_HEIGHT_MAX,
) -> bool {
	stage^ = {}
	stage.key = key
	stage.allocator = allocator
	stage.maxWidth = maxWidth
	stage.maxHeight = maxHeight
	if !vpx.load() {
		stage.errorLength = copy(stage.errorBuffer[:], vpx.loadError())
		return false
	}
	errorBuffer: [VIDEO_ERROR_TEXT_SIZE]u8
	decoder, errorText := vpx.decoderCreate(threads, errorBuffer[:], maxWidth, maxHeight)
	if decoder == nil {
		stage.errorLength = copy(stage.errorBuffer[:], errorText)
		return false
	}
	stage.decoder = decoder
	if store != nil {
		stage.slot = VideoFrameStore_openWriter(store, key)
		if stage.slot == nil {
			stage.errorLength = copy(stage.errorBuffer[:], "the stream already has a writer")
			VideoDecoderStage_close(stage)
			return false
		}
	}
	return true
}

VideoDecoderStage_close :: proc(stage: ^VideoDecoderStage) {
	if stage.decoder != nil {
		vpx.decoderDestroy(stage.decoder)
		stage.decoder = nil
	}
	if stage.slot != nil {
		VideoFrameStore_closeWriter(stage.slot)
		stage.slot = nil
	}
	VideoPicture_destroy(&stage.picture)
}

VideoDecoderStage_lastError :: proc(stage: ^VideoDecoderStage) -> string {
	return string(stage.errorBuffer[:stage.errorLength])
}

// VideoDecoderStage_decode decodes one whole encoded frame and publishes its picture with
// frameNumber and timestamp.
VideoDecoderStage_decode :: proc(
	stage: ^VideoDecoderStage,
	data: []u8,
	frameNumber: u64,
	timestamp: i64,
) -> VideoDecodeOutcome {
	if stage.decoder == nil {
		return .Error
	}
	started := time.tick_now()
	image, result, corrupted := vpx.decoderDecode(stage.decoder, data)
	elapsedUS := u64(time.duration_microseconds(time.tick_since(started)))
	stage.stats.decodeTotalUS += elapsedUS
	stage.stats.decodeMaxUS = max(stage.stats.decodeMaxUS, elapsedUS)
	switch result {
	case .Error:
		stage.stats.errors += 1
		stage.errorLength = copy(stage.errorBuffer[:], vpx.decoderError(stage.decoder))
		return .Error
	case .TooLarge:
		stage.stats.tooLarge += 1
		stage.errorLength = copy(stage.errorBuffer[:], vpx.decoderError(stage.decoder))
		return .TooLarge
	case .NoPicture:
		stage.stats.noPicture += 1
		return .NoPicture
	case .Picture:
	}
	// The wrapper checked every header, so this cannot happen; a picture above the limit still
	// never reaches the frame store.
	if image.width <= 0 ||
	   image.height <= 0 ||
	   int(image.width) > stage.maxWidth ||
	   int(image.height) > stage.maxHeight {
		stage.stats.tooLarge += 1
		stage.errorLength = copy(stage.errorBuffer[:], "the decoded picture is above the limit")
		return .TooLarge
	}
	if corrupted {
		stage.stats.corrupted += 1
		return .Corrupted
	}
	picture := &stage.picture
	if stage.slot != nil {
		picture = VideoFrameSlot_backPicture(stage.slot, int(image.width), int(image.height))
		if picture == nil {
			stage.stats.errors += 1
			return .Error
		}
	}
	if !VideoPicture_copyImage(picture, image, stage.allocator) {
		stage.stats.errors += 1
		return .Error
	}
	picture.frameNumber = frameNumber
	picture.timestamp = timestamp
	stage.stats.framesDecoded += 1
	stage.stats.width = picture.width
	stage.stats.height = picture.height
	if stage.onPicture != nil {
		stage.onPicture(stage.onPictureUserdata, stage.key, picture)
	}
	if stage.slot != nil {
		VideoFrameSlot_publish(stage.slot)
	}
	return .Picture
}

// ── Local loopback ────────────────────────────────────────────────

// Encode straight into decode, no network: the sender's onEncoded decodes each frame on the
// encode thread and publishes it under the decoder's key. maxTemporalLayer drops the layers
// above it before decoding, as the relay does for a viewer on a lower layer (-1 keeps all).
VideoLoopback :: struct {
	sender:            VideoSender,
	decoder:           VideoDecoderStage,
	maxTemporalLayer:  int,
	// The caller's own onEncoded, called before the frame is decoded.
	onEncoded:         VideoEncodedFrameProc,
	onEncodedUserdata: rawptr,
	lastOutcome:       VideoDecodeOutcome,
	framesDropped:     u64,
	decodeErrors:      u64,
}

@(private = "file")
videoLoopbackOnEncoded :: proc(userdata: rawptr, frame: ^VideoEncodedFrame) {
	loopback := (^VideoLoopback)(userdata)
	if loopback.onEncoded != nil {
		loopback.onEncoded(loopback.onEncodedUserdata, frame)
	}
	if loopback.maxTemporalLayer >= 0 && frame.temporalID > loopback.maxTemporalLayer {
		loopback.framesDropped += 1
		return
	}
	loopback.lastOutcome = VideoDecoderStage_decode(
		&loopback.decoder,
		frame.data,
		u64(frame.frameNumber),
		i64(frame.timestamp),
	)
	if loopback.lastOutcome == .Error ||
	   loopback.lastOutcome == .Corrupted ||
	   loopback.lastOutcome == .TooLarge {
		loopback.decodeErrors += 1
	}
}

// VideoLoopback_open opens the sender (taking source) and a decoder writing to store under
// key (store may be nil: then set decoder.onPicture). config.onEncoded is called before each
// frame is decoded. The loopback must not move while open.
VideoLoopback_open :: proc(
	loopback: ^VideoLoopback,
	config: VideoSenderConfig,
	source: VideoSource,
	store: ^VideoFrameStore,
	key: VideoStreamKey,
	allocator := context.allocator,
) -> bool {
	loopback^ = {}
	loopback.maxTemporalLayer = -1
	loopback.onEncoded = config.onEncoded
	loopback.onEncodedUserdata = config.onEncodedUserdata
	senderConfig := config
	senderConfig.onEncoded = videoLoopbackOnEncoded
	senderConfig.onEncodedUserdata = loopback
	if !VideoDecoderStage_open(&loopback.decoder, key, store, 0, allocator) {
		source := source
		VideoSource_close(&source)
		return false
	}
	if !VideoSender_open(&loopback.sender, senderConfig, source, allocator) {
		VideoDecoderStage_close(&loopback.decoder)
		return false
	}
	return true
}

VideoLoopback_step :: proc(loopback: ^VideoLoopback) -> VideoStepResult {
	return VideoSender_step(&loopback.sender)
}

VideoLoopback_start :: proc(loopback: ^VideoLoopback) -> bool {
	return VideoSender_start(&loopback.sender)
}

VideoLoopback_stop :: proc(loopback: ^VideoLoopback) {
	VideoSender_stop(&loopback.sender)
}

VideoLoopback_close :: proc(loopback: ^VideoLoopback) {
	VideoSender_close(&loopback.sender)
	VideoDecoderStage_close(&loopback.decoder)
}
