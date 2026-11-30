package client

// Settings → Video's camera preview (#89 design 9.1, #208): a camera source read on its own
// thread, each picture converted (and scaled down to VIDEO_PREVIEW_MAX_*) into the frame store
// under VIDEO_PREVIEW_KEY, so the settings screen draws it through the same surface as a call's
// tiles. Nothing is encoded or sent. It runs only while the user asked for it and the section
// is on screen; while this client's camera stream runs, the section shows its self view instead
// and opens no second camera.

import "core:strings"
import "core:sync"
import "core:thread"
import "vpx"

VIDEO_PREVIEW_MAX_WIDTH :: 640
VIDEO_PREVIEW_MAX_HEIGHT :: 360
VIDEO_PREVIEW_POLL_MS :: 100

// The preview's stream key: no server, room or user, so no call's stream can share it.
VIDEO_PREVIEW_KEY :: VideoStreamKey {
	serverID = -1,
	roomID   = 0,
	userID   = 0,
	kind     = .Camera,
}

VideoPreview :: struct {
	thread:  ^thread.Thread,
	source:  VideoSource,
	slot:    ^VideoFrameSlot,
	stop:    bool,
	// Set by the thread when the source ended or failed; the reason in errorText.
	ended:   bool,
	mutex:   sync.Mutex,
	errorText: [256]u8,
	errorLength: int,
	scratch: []u8,
	fps:     int,
}

@(private = "file")
VideoPreview_setError :: proc(preview: ^VideoPreview, text: string) {
	sync.mutex_lock(&preview.mutex)
	defer sync.mutex_unlock(&preview.mutex)
	preview.errorLength = copy(preview.errorText[:], text)
}

// The reason the preview ended, "" while it runs (temp).
VideoPreview_error :: proc(preview: ^VideoPreview) -> string {
	sync.mutex_lock(&preview.mutex)
	defer sync.mutex_unlock(&preview.mutex)
	return strings.clone(string(preview.errorText[:preview.errorLength]), context.temp_allocator)
}

VideoPreview_hasEnded :: proc(preview: ^VideoPreview) -> bool {
	return sync.atomic_load(&preview.ended)
}

@(private = "file")
videoPreviewThread :: proc(data: rawptr) {
	preview := (^VideoPreview)(data)
	for !sync.atomic_load(&preview.stop) {
		frame: VideoSourceFrame
		switch VideoSource_nextFrame(&preview.source, &frame, VIDEO_PREVIEW_POLL_MS) {
		case .Frame:
		case .NoFrame:
			continue
		case .EndOfStream:
			VideoPreview_setError(preview, VIDEO_SOURCE_ENDED_MESSAGE)
			sync.atomic_store(&preview.ended, true)
			return
		case .Error:
			reason := VideoSource_lastError(&preview.source)
			VideoPreview_setError(preview, len(reason) > 0 ? reason : "The camera failed")
			sync.atomic_store(&preview.ended, true)
			return
		}
		width, height := videoFitSize(
			frame.width,
			frame.height,
			VIDEO_PREVIEW_MAX_WIDTH,
			VIDEO_PREVIEW_MAX_HEIGHT,
		)
		picture := VideoFrameSlot_backPicture(preview.slot, width, height)
		if picture == nil {
			continue
		}
		scratchSize := vpx.convertScratchSize(frame.width, frame.height)
		if len(preview.scratch) < scratchSize {
			delete(preview.scratch)
			preview.scratch = make([]u8, scratchSize)
		}
		source := vpx.SourceImage {
			format  = frame.format,
			width   = i32(frame.width),
			height  = i32(frame.height),
			planes  = frame.planes,
			strides = {i32(frame.strides[0]), i32(frame.strides[1]), i32(frame.strides[2])},
		}
		if !vpx.convertToI420(source, VideoPicture_buffer(picture), preview.scratch) {
			continue
		}
		picture.timestamp = frame.timestamp
		picture.frameNumber = frame.index
		VideoFrameSlot_publish(preview.slot)
	}
}

// Opens the preview on source (taken) into store. false (source closed) when the store already
// has a preview writer or the thread does not start.
VideoPreview_start :: proc(
	preview: ^VideoPreview,
	store: ^VideoFrameStore,
	source: VideoSource,
) -> bool {
	preview^ = {}
	preview.source = source
	preview.fps = source.fps
	preview.slot = VideoFrameStore_openWriter(store, VIDEO_PREVIEW_KEY)
	if preview.slot == nil {
		VideoSource_close(&preview.source)
		return false
	}
	preview.thread = thread.create_and_start_with_data(preview, videoPreviewThread, context)
	if preview.thread == nil {
		VideoFrameStore_closeWriter(preview.slot)
		VideoSource_close(&preview.source)
		preview^ = {}
		return false
	}
	return true
}

// Stops the thread, closes the source and the store writer.
VideoPreview_stop :: proc(preview: ^VideoPreview) {
	if preview.thread != nil {
		sync.atomic_store(&preview.stop, true)
		thread.join(preview.thread)
		thread.destroy(preview.thread)
	}
	VideoSource_close(&preview.source)
	if preview.slot != nil {
		VideoFrameStore_closeWriter(preview.slot)
	}
	delete(preview.scratch)
	preview^ = {}
}
