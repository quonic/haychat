package client

// Video surfaces (#89 design 9.2, #208): the layer between the frame store and the layout.
// A VideoTextureCache belongs to one SDL renderer (one window): per stream an IYUV streaming
// texture, updated with SDL_UpdateYUVTexture only when the store's version moved, and freed
// once the stream was not drawn for VIDEO_TEXTURE_IDLE_MS. viewVideoSurface draws one stream
// into a rectangle and records the size it drew it at in this frame, which the placement layer
// turns into the quality to ask the server for (video_ui.odin).
//
// Nothing here assumes the main window: every procedure takes its ui context and its cache,
// so a pop-out window (a follow-up) brings its own context, renderer and cache.

import "core:math"
import "ui"
import SDL "vendor:sdl3"

// A texture not drawn for this long is freed (a stream that left, or a hidden call area).
VIDEO_TEXTURE_IDLE_MS :: 3000

VideoSurfaceFit :: enum u8 {
	// The whole picture, letterboxed (screens, the stage).
	Fit,
	// The rectangle filled, the picture cropped (camera tiles).
	Fill,
}

// One stream's texture and what was drawn of it.
VideoTextureEntry :: struct {
	key:          VideoStreamKey,
	texture:      ^SDL.Texture,
	width:        int,
	height:       int,
	// The store version the texture holds; 0 before the first upload.
	version:      u64,
	// The cache frame the stream was last drawn in, the size it was drawn at in that frame
	// (the largest, if drawn twice), and when (ms).
	drawnFrame:   u64,
	drawnWidth:   f32,
	drawnHeight:  f32,
	lastDrawnMS:  u64,
	// The frame rate its drawer said it sends, for redraw pacing (0: unknown).
	fps:          int,
}

VideoTextureCache :: struct {
	renderer: ^SDL.Renderer,
	store:    ^VideoFrameStore,
	entries:  [dynamic]VideoTextureEntry,
	// The frame being drawn (VideoTextureCache_beginFrame), and when.
	frame:    u64,
	frameMS:  u64,
	// Tests: no SDL calls (no renderer).
}

VideoTextureCache_init :: proc(
	cache: ^VideoTextureCache,
	renderer: ^SDL.Renderer,
	store: ^VideoFrameStore,
) {
	cache.renderer = renderer
	cache.store = store
}

// Frees every texture. Call it before the renderer goes.
VideoTextureCache_destroy :: proc(cache: ^VideoTextureCache) {
	for entry in cache.entries {
		if entry.texture != nil {
			SDL.DestroyTexture(entry.texture)
		}
	}
	delete(cache.entries)
	cache^ = {}
}

// Starts a frame of the cache's window: frame is the ui context's frame number. Frees the
// textures of streams not drawn for VIDEO_TEXTURE_IDLE_MS.
VideoTextureCache_beginFrame :: proc(cache: ^VideoTextureCache, frame: u64, nowMS: u64) {
	cache.frame = frame
	cache.frameMS = nowMS
	for index := len(cache.entries) - 1; index >= 0; index -= 1 {
		entry := &cache.entries[index]
		if nowMS - entry.lastDrawnMS < VIDEO_TEXTURE_IDLE_MS {
			continue
		}
		if entry.texture != nil {
			SDL.DestroyTexture(entry.texture)
		}
		unordered_remove(&cache.entries, index)
	}
}

VideoTextureCache_find :: proc(
	cache: ^VideoTextureCache,
	key: VideoStreamKey,
) -> ^VideoTextureEntry {
	for &entry in cache.entries {
		if entry.key == key {
			return &entry
		}
	}
	return nil
}

@(private = "file")
VideoTextureCache_entry :: proc(
	cache: ^VideoTextureCache,
	key: VideoStreamKey,
) -> ^VideoTextureEntry {
	if entry := VideoTextureCache_find(cache, key); entry != nil {
		return entry
	}
	append(&cache.entries, VideoTextureEntry{key = key, lastDrawnMS = cache.frameMS})
	return &cache.entries[len(cache.entries) - 1]
}

// Records that key was drawn at width × height pixels in the current frame (the surface
// calls it; tests call it to stand in for drawing).
VideoTextureCache_recordDrawn :: proc(
	cache: ^VideoTextureCache,
	key: VideoStreamKey,
	width, height: f32,
	fps := 0,
) {
	entry := VideoTextureCache_entry(cache, key)
	if entry.drawnFrame != cache.frame {
		entry.drawnFrame = cache.frame
		entry.drawnWidth = 0
		entry.drawnHeight = 0
	}
	entry.drawnWidth = max(entry.drawnWidth, width)
	entry.drawnHeight = max(entry.drawnHeight, height)
	entry.lastDrawnMS = cache.frameMS
	if fps > 0 {
		entry.fps = fps
	}
}

// The largest width key was drawn at in the cache's latest frame (0: not drawn in it), and when
// it was last drawn (ok false: never, or freed).
VideoTextureCache_drawn :: proc(
	cache: ^VideoTextureCache,
	key: VideoStreamKey,
) -> (
	width: f32,
	lastDrawnMS: u64,
	ok: bool,
) {
	entry := VideoTextureCache_find(cache, key)
	if entry == nil {
		return 0, 0, false
	}
	if entry.drawnFrame == cache.frame {
		width = entry.drawnWidth
	}
	return width, entry.lastDrawnMS, true
}

// Whether the latest frame drew any stream, and the fastest frame rate among them.
VideoTextureCache_visible :: proc(cache: ^VideoTextureCache) -> (visible: bool, maxFps: int) {
	for entry in cache.entries {
		if entry.drawnFrame == cache.frame && cache.frame != 0 {
			visible = true
			maxFps = max(maxFps, entry.fps)
		}
	}
	return
}

// Uploads the store's newest picture of key into its texture when the version moved. Returns
// the entry with a texture, or nil while the stream has no picture.
@(private = "file")
VideoTextureCache_update :: proc(
	cache: ^VideoTextureCache,
	key: VideoStreamKey,
) -> ^VideoTextureEntry {
	entry := VideoTextureCache_entry(cache, key)
	if cache.store == nil || cache.renderer == nil {
		return entry.texture != nil ? entry : nil
	}
	slot := VideoFrameStore_acquire(cache.store, key)
	if slot == nil {
		// The writer closed (the stream ended): keep the last picture until the tile goes.
		return entry.texture != nil ? entry : nil
	}
	defer VideoFrameSlot_release(slot)
	if VideoFrameSlot_version(slot) == entry.version && entry.texture != nil {
		return entry
	}
	picture, version := VideoFrameSlot_latest(slot)
	if picture == nil || picture.width <= 0 || picture.height <= 0 {
		return entry.texture != nil ? entry : nil
	}
	if entry.texture == nil || entry.width != picture.width || entry.height != picture.height {
		if entry.texture != nil {
			SDL.DestroyTexture(entry.texture)
		}
		entry.texture = SDL.CreateTexture(
			cache.renderer,
			.IYUV,
			.STREAMING,
			i32(picture.width),
			i32(picture.height),
		)
		entry.width = picture.width
		entry.height = picture.height
		if entry.texture == nil {
			return nil
		}
		_ = SDL.SetTextureScaleMode(entry.texture, .LINEAR)
	}
	if !SDL.UpdateYUVTexture(
		entry.texture,
		nil,
		raw_data(picture.planes[0]),
		i32(picture.strides[0]),
		raw_data(picture.planes[1]),
		i32(picture.strides[1]),
		raw_data(picture.planes[2]),
		i32(picture.strides[2]),
	) {
		return nil
	}
	entry.version = version
	return entry
}

// Where a width × height picture goes in r: the whole picture centred (Fit), or r covered and
// the picture's centre cut out (Fill). source is in picture pixels. Pure.
videoSurfaceRects :: proc(
	r: ui.Rect,
	width, height: int,
	fit: VideoSurfaceFit,
) -> (
	source: ui.Rect,
	target: ui.Rect,
) {
	source = ui.Rect{0, 0, f32(width), f32(height)}
	target = r
	if width <= 0 || height <= 0 || r.w <= 0 || r.h <= 0 {
		return
	}
	pictureAspect := f32(width) / f32(height)
	rectAspect := r.w / r.h
	switch fit {
	case .Fit:
		if pictureAspect > rectAspect {
			h := r.w / pictureAspect
			target = ui.Rect{r.x, r.y + (r.h - h) / 2, r.w, h}
		} else {
			w := r.h * pictureAspect
			target = ui.Rect{r.x + (r.w - w) / 2, r.y, w, r.h}
		}
		target = ui.Rect {
			math.round(target.x),
			math.round(target.y),
			math.round(target.w),
			math.round(target.h),
		}
	case .Fill:
		if pictureAspect > rectAspect {
			w := f32(height) * rectAspect
			source = ui.Rect{(f32(width) - w) / 2, 0, w, f32(height)}
		} else {
			h := f32(width) / rectAspect
			source = ui.Rect{0, (f32(height) - h) / 2, f32(width), h}
		}
	}
	return
}

// What viewVideoSurface drew.
VideoSurfaceResult :: struct {
	// A picture was drawn (false: the placeholder).
	hasPicture: bool,
	// Where the picture went (r for the placeholder).
	target:     ui.Rect,
}

// Draws stream key into r from cache's frame store: the newest picture (fit or fill), or a
// placeholder with note ("Waiting for key", "Waiting for video") until the first picture.
// Records the drawn size in cache for the wanted quality. fps is what the stream sends, for
// redraw pacing.
viewVideoSurface :: proc(
	ctx: ^ui.Context,
	cache: ^VideoTextureCache,
	r: ui.Rect,
	key: VideoStreamKey,
	fit: VideoSurfaceFit,
	note := "",
	fps := 0,
) -> VideoSurfaceResult {
	result := VideoSurfaceResult {
		target = r,
	}
	if r.w <= 0 || r.h <= 0 {
		return result
	}
	entry := VideoTextureCache_update(cache, key)
	ui.fillRect(ctx, r, ui.Color{0, 0, 0, 255})
	if entry == nil || entry.texture == nil {
		VideoTextureCache_recordDrawn(cache, key, r.w, r.h, fps)
		text := len(note) > 0 ? note : VIDEO_WAITING_FOR_PICTURE_NOTE
		ui.label(ctx, r, text, ctx.theme.fgMuted, align = .Center)
		return result
	}
	source, target := videoSurfaceRects(r, entry.width, entry.height, fit)
	ui.pushClip(ctx, r)
	sourceRect := SDL.FRect{source.x, source.y, source.w, source.h}
	targetRect := SDL.FRect{target.x, target.y, target.w, target.h}
	_ = SDL.RenderTexture(ctx.renderer, entry.texture, &sourceRect, &targetRect)
	ui.popClip(ctx)
	// Fill draws the picture over the whole rectangle; what is visible is r.
	drawnW := fit == .Fill ? r.w : target.w
	drawnH := fit == .Fill ? r.h : target.h
	VideoTextureCache_recordDrawn(cache, key, drawnW, drawnH, fps)
	if len(note) > 0 {
		// A note over a stale picture (the key went away): a band along the bottom.
		band := ui.Rect{r.x, r.y + r.h - ui.lineHeight(ctx) * 1.5, r.w, ui.lineHeight(ctx) * 1.5}
		ui.fillRect(ctx, band, ui.Color{0, 0, 0, 160})
		ui.label(ctx, band, note, ctx.theme.fg, align = .Center)
	}
	result.hasPicture = true
	result.target = target
	return result
}
