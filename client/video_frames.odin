package client

// Video pictures and the frame store (#89 design 8.1 and 9.2, #206): decoded I420 pictures by
// stream key, knowing nothing about drawing. Each stream has a triple buffer: its one writer
// (a decode stage, or a local source's self view) fills the back picture and publishes it
// without blocking or locking, and readers on the UI thread take the newest published picture
// when the stream's version moved. After a publish the store wakes the UI loop through one
// callback, coalesced so at most one wake is outstanding (the UI calls
// VideoFrameStore_takeWake when it handles it, as app.odin does for AppWake).

import "core:mem"
import "core:sync"
import "vpx"
import SDL "vendor:sdl3"

VideoStreamKind :: enum u8 {
	Camera = 0,
	Screen = 1,
}

// One stream as the UI names it. serverID is the configured server's index (as in State), so
// equal room and user IDs on two servers stay apart.
VideoStreamKey :: struct {
	serverID: int,
	roomID:   int,
	userID:   int,
	kind:     VideoStreamKind,
}

// An owned I420 picture: Y at width × height, U and V at half the size rounded up, packed in
// one buffer with strides equal to the plane widths.
VideoPicture :: struct {
	width:       int,
	height:      int,
	strides:     [3]int,
	planes:      [3][]u8,
	buffer:      []u8,
	// The capture clock at 90 kHz, carried from the source through encode and decode.
	timestamp:   i64,
	// The stream's frame number (encoded and decoded frames) or the source's frame index.
	frameNumber: u64,
	allocator:   mem.Allocator,
}

videoI420Size :: proc(width, height: int) -> int {
	chromaWidth := (width + 1) / 2
	chromaHeight := (height + 1) / 2
	return width * height + 2 * chromaWidth * chromaHeight
}

// VideoPicture_resize sets the picture's size, allocating only when the buffer must grow. The
// contents are undefined afterwards.
VideoPicture_resize :: proc(
	picture: ^VideoPicture,
	width, height: int,
	allocator := context.allocator,
) -> bool {
	if width <= 0 || height <= 0 {
		return false
	}
	size := videoI420Size(width, height)
	if len(picture.buffer) < size {
		if picture.buffer != nil {
			delete(picture.buffer, picture.allocator)
			picture.buffer = nil
		}
		buffer, err := make([]u8, size, allocator)
		if err != nil {
			return false
		}
		picture.buffer = buffer
		picture.allocator = allocator
	}
	chromaWidth := (width + 1) / 2
	chromaHeight := (height + 1) / 2
	ySize := width * height
	uvSize := chromaWidth * chromaHeight
	picture.width = width
	picture.height = height
	picture.strides = {width, chromaWidth, chromaWidth}
	picture.planes[0] = picture.buffer[:ySize]
	picture.planes[1] = picture.buffer[ySize:][:uvSize]
	picture.planes[2] = picture.buffer[ySize + uvSize:][:uvSize]
	return true
}

VideoPicture_destroy :: proc(picture: ^VideoPicture) {
	if picture.buffer != nil {
		delete(picture.buffer, picture.allocator)
	}
	picture^ = {}
}

// VideoPicture_image borrows the picture as the codec's read-only image.
VideoPicture_image :: proc(picture: ^VideoPicture) -> vpx.Image {
	return {
		planes = {
			raw_data(picture.planes[0]),
			raw_data(picture.planes[1]),
			raw_data(picture.planes[2]),
		},
		strides = {i32(picture.strides[0]), i32(picture.strides[1]), i32(picture.strides[2])},
		width = i32(picture.width),
		height = i32(picture.height),
	}
}

// VideoPicture_buffer borrows the picture as a conversion destination.
VideoPicture_buffer :: proc(picture: ^VideoPicture) -> vpx.I420Buffer {
	image := VideoPicture_image(picture)
	return {
		planes = image.planes,
		strides = image.strides,
		width = image.width,
		height = image.height,
	}
}

// VideoPicture_copyImage copies an I420 image (such as a decoder's output, whose strides
// differ) into the picture, resizing it.
VideoPicture_copyImage :: proc(
	picture: ^VideoPicture,
	image: vpx.Image,
	allocator := context.allocator,
) -> bool {
	width := int(image.width)
	height := int(image.height)
	if !VideoPicture_resize(picture, width, height, allocator) {
		return false
	}
	planeWidths := [3]int{width, (width + 1) / 2, (width + 1) / 2}
	planeHeights := [3]int{height, (height + 1) / 2, (height + 1) / 2}
	for plane in 0 ..< 3 {
		source := image.planes[plane]
		stride := int(image.strides[plane])
		if source == nil || stride < planeWidths[plane] {
			return false
		}
		for row in 0 ..< planeHeights[plane] {
			copy(
				picture.planes[plane][row * picture.strides[plane]:][:planeWidths[plane]],
				source[row * stride:][:planeWidths[plane]],
			)
		}
	}
	return true
}

// ── Frame store ───────────────────────────────────────────────────

VideoWakeProc :: #type proc(userdata: rawptr)

// The index of the published picture in VideoFrameSlot.middle, with this bit set while the
// reader has not taken it.
@(private = "file")
VIDEO_SLOT_FRESH :: u32(1 << 8)
@(private = "file")
VIDEO_SLOT_INDEX_MASK :: u32(0xff)

// One stream's triple buffer. back is the writer's, front the reader's; middle is exchanged
// atomically between them, so neither side ever waits.
VideoFrameSlot :: struct {
	store:    ^VideoFrameStore,
	key:      VideoStreamKey,
	pictures: [3]VideoPicture,
	middle:   u32,
	back:     int,
	front:    int,
	// Publishes so far; 0 until the first. Readers compare it to the version they drew.
	version:  u64,
	// The store's list, the writer and each acquiring reader hold one each.
	refs:     i32,
	// Set once the writer closed; readers may still take the last picture.
	closed:   bool,
}

VideoFrameStore :: struct {
	mutex:        sync.Mutex,
	slots:        [dynamic]^VideoFrameSlot,
	allocator:    mem.Allocator,
	wake:         VideoWakeProc,
	wakeUserdata: rawptr,
	wakePending:  bool,
	// Counters for tests and stats (relaxed atomics).
	publishes:    u64,
	wakes:        u64,
}

VideoFrameStore_init :: proc(store: ^VideoFrameStore, allocator := context.allocator) {
	store^ = {}
	store.allocator = allocator
	store.slots = make([dynamic]^VideoFrameSlot, allocator)
}

// VideoFrameStore_destroy frees every stream. Every writer must have closed and every reader
// released its slots first.
VideoFrameStore_destroy :: proc(store: ^VideoFrameStore) {
	sync.mutex_lock(&store.mutex)
	slots := store.slots
	store.slots = nil
	sync.mutex_unlock(&store.mutex)
	for slot in slots {
		VideoFrameSlot_release(slot)
	}
	delete(slots)
}

// VideoFrameStore_setWake sets what a publish calls (on the writer's thread) to wake the UI
// loop: appWakeFromWorker-style, such as videoSDLWakePush. Set it before any writer opens.
VideoFrameStore_setWake :: proc(store: ^VideoFrameStore, wake: VideoWakeProc, userdata: rawptr) {
	sync.mutex_lock(&store.mutex)
	defer sync.mutex_unlock(&store.mutex)
	store.wake = wake
	store.wakeUserdata = userdata
}

// VideoFrameStore_takeWake re-arms the wake; the UI loop calls it when it handles one, before
// reading the store. Returns whether a wake was pending.
VideoFrameStore_takeWake :: proc(store: ^VideoFrameStore) -> bool {
	return sync.atomic_exchange(&store.wakePending, false)
}

// VideoFrameStore_openWriter makes the stream's slot and returns it with the writer's
// reference. Nil when the stream already has an open writer.
VideoFrameStore_openWriter :: proc(
	store: ^VideoFrameStore,
	key: VideoStreamKey,
) -> ^VideoFrameSlot {
	sync.mutex_lock(&store.mutex)
	defer sync.mutex_unlock(&store.mutex)
	for slot in store.slots {
		if slot.key == key {
			return nil
		}
	}
	slot := new(VideoFrameSlot, store.allocator)
	slot.store = store
	slot.key = key
	slot.back = 0
	slot.middle = 1
	slot.front = 2
	slot.refs = 2
	append(&store.slots, slot)
	return slot
}

// VideoFrameStore_closeWriter ends the stream: it leaves the store, and its memory goes once
// the last reader released it. The writer must not use slot afterwards.
VideoFrameStore_closeWriter :: proc(slot: ^VideoFrameSlot) {
	if slot == nil {
		return
	}
	store := slot.store
	sync.atomic_store(&slot.closed, true)
	sync.mutex_lock(&store.mutex)
	listed := false
	for candidate, index in store.slots {
		if candidate == slot {
			ordered_remove(&store.slots, index)
			listed = true
			break
		}
	}
	sync.mutex_unlock(&store.mutex)
	if listed {
		VideoFrameSlot_release(slot)
	}
	VideoFrameSlot_release(slot)
}

// VideoFrameSlot_backPicture is the writer's picture to fill, sized width × height. Nil when
// the size is invalid or memory runs out.
VideoFrameSlot_backPicture :: proc(slot: ^VideoFrameSlot, width, height: int) -> ^VideoPicture {
	picture := &slot.pictures[slot.back]
	if !VideoPicture_resize(picture, width, height, slot.store.allocator) {
		return nil
	}
	return picture
}

// VideoFrameSlot_publish makes the back picture the newest one, never blocking, and wakes the
// UI loop unless a wake is already outstanding.
VideoFrameSlot_publish :: proc(slot: ^VideoFrameSlot) {
	previous := sync.atomic_exchange(&slot.middle, u32(slot.back) | VIDEO_SLOT_FRESH)
	slot.back = int(previous & VIDEO_SLOT_INDEX_MASK)
	sync.atomic_add(&slot.version, 1)
	store := slot.store
	sync.atomic_add_explicit(&store.publishes, 1, .Relaxed)
	if !sync.atomic_exchange(&store.wakePending, true) {
		wake := store.wake
		if wake != nil {
			sync.atomic_add_explicit(&store.wakes, 1, .Relaxed)
			wake(store.wakeUserdata)
		}
	}
}

// VideoFrameStore_acquire finds a stream for reading and takes a reference; release it with
// VideoFrameSlot_release. Nil when the stream is not in the store.
VideoFrameStore_acquire :: proc(store: ^VideoFrameStore, key: VideoStreamKey) -> ^VideoFrameSlot {
	sync.mutex_lock(&store.mutex)
	defer sync.mutex_unlock(&store.mutex)
	for slot in store.slots {
		if slot.key == key {
			sync.atomic_add(&slot.refs, 1)
			return slot
		}
	}
	return nil
}

// VideoFrameStore_keys lists the streams in the store (the writers that are open).
VideoFrameStore_keys :: proc(
	store: ^VideoFrameStore,
	allocator := context.allocator,
) -> []VideoStreamKey {
	sync.mutex_lock(&store.mutex)
	defer sync.mutex_unlock(&store.mutex)
	keys := make([]VideoStreamKey, len(store.slots), allocator)
	for slot, index in store.slots {
		keys[index] = slot.key
	}
	return keys
}

// VideoFrameSlot_latest gives the reader the newest published picture and its version, nil
// before the first publish. The picture stays the reader's (unchanged) until its next call.
// Readers of one slot must all be on one thread (the UI thread).
VideoFrameSlot_latest :: proc(slot: ^VideoFrameSlot) -> (picture: ^VideoPicture, version: u64) {
	version = sync.atomic_load(&slot.version)
	if version == 0 {
		return nil, 0
	}
	if sync.atomic_load(&slot.middle) & VIDEO_SLOT_FRESH != 0 {
		previous := sync.atomic_exchange(&slot.middle, u32(slot.front))
		slot.front = int(previous & VIDEO_SLOT_INDEX_MASK)
	}
	return &slot.pictures[slot.front], version
}

VideoFrameSlot_version :: proc(slot: ^VideoFrameSlot) -> u64 {
	return sync.atomic_load(&slot.version)
}

VideoFrameSlot_isClosed :: proc(slot: ^VideoFrameSlot) -> bool {
	return sync.atomic_load(&slot.closed)
}

VideoFrameSlot_release :: proc(slot: ^VideoFrameSlot) {
	if slot == nil {
		return
	}
	if sync.atomic_sub(&slot.refs, 1) != 1 {
		return
	}
	allocator := slot.store.allocator
	for &picture in slot.pictures {
		VideoPicture_destroy(&picture)
	}
	free(slot, allocator)
}

// ── SDL wake ──────────────────────────────────────────────────────

// An SDL user event the frame store pushes to wake the UI loop, like AppWake for the network
// worker. The UI loop calls VideoFrameStore_takeWake when it sees eventType.
VideoSDLWake :: struct {
	eventType: u32,
}

// VideoSDLWake_init registers the event type (SDL must be initialised); false without one.
VideoSDLWake_init :: proc(wake: ^VideoSDLWake) -> bool {
	wake.eventType = SDL.RegisterEvents(1)
	return wake.eventType != 0
}

// videoSDLWakePush is a VideoWakeProc for VideoFrameStore_setWake. SDL_PushEvent is thread
// safe; the store already coalesces.
videoSDLWakePush :: proc(userdata: rawptr) {
	wake := (^VideoSDLWake)(userdata)
	if wake.eventType == 0 {
		return
	}
	event: SDL.Event
	event.type = SDL.EventType(wake.eventType)
	_ = SDL.PushEvent(&event)
}
