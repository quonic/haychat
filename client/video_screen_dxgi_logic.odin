package client

// Screen capture on Windows (#89 design 8.2, V8, #211): the parts of the `screen:dxgi` source
// (video_screen_dxgi.odin, Windows only) that need no Windows API, so they build and are
// tested everywhere: matching a display to a DXGI output, rotating the duplicated image and
// drawing the mouse pointer into it. The spec (screen:dxgi[:INDEX][@FPS]) and the monitor
// list are video_screen.odin's, shared with screen:x11.

import "core:mem"

// How long an unchanged desktop waits before its last picture is delivered again, so a
// viewer who joins (or asks for a keyframe) gets a picture without the screen changing.
VIDEO_DXGI_IDLE_REPEAT_MS :: 500

// ── Displays ──────────────────────────────────────────────────────

// A display as Windows enumerates it (EnumDisplayMonitors and GetMonitorInfoW), or as a DXGI
// output describes it (IDXGIOutput::GetDesc). handle is the HMONITOR; deviceName the GDI
// device name (\\.\DISPLAY1), NUL-terminated UTF-16.
VideoDXGIDisplay :: struct {
	handle:     rawptr,
	deviceName: [32]u16,
	bounds:     VideoScreenRect,
	primary:    bool,
	// Outputs only: which adapter and output (EnumAdapters1, EnumOutputs).
	adapter:    int,
	output:     int,
}

// videoDXGIOrderLikeSDL puts displays listed in EnumDisplayMonitors order into SDL3's order:
// the primary display first, then the others in enumeration order (WIN_AddDisplays). Used
// only when SDL's video subsystem cannot start; otherwise the source takes the display's
// HMONITOR from videoScreenMonitors, which also holds after displays came and went.
videoDXGIOrderLikeSDL :: proc(displays: []VideoDXGIDisplay) {
	ordered := 0
	for index in 0 ..< len(displays) {
		if !displays[index].primary {
			continue
		}
		primary := displays[index]
		copy(displays[ordered + 1:index + 1], displays[ordered:index])
		displays[ordered] = primary
		ordered += 1
	}
}

// videoDXGIMatchOutput finds the DXGI output showing target: the same HMONITOR, else the same
// device name, else the same desktop rectangle. -1 when none does (the display went away).
videoDXGIMatchOutput :: proc(outputs: []VideoDXGIDisplay, target: VideoDXGIDisplay) -> int {
	if target.handle != nil {
		for output, index in outputs {
			if output.handle == target.handle {
				return index
			}
		}
	}
	if target.deviceName[0] != 0 {
		for output, index in outputs {
			if output.deviceName == target.deviceName {
				return index
			}
		}
	}
	if target.bounds.width > 0 && target.bounds.height > 0 {
		for output, index in outputs {
			if output.bounds == target.bounds {
				return index
			}
		}
	}
	return -1
}

// ── Rotation ──────────────────────────────────────────────────────

// DXGI_MODE_ROTATION of a duplicated output: the duplicated image is in the display's scan-out
// orientation, and the desktop is that image rotated (as the DXGI desktop duplication sample
// maps it).
VideoScreenRotation :: enum {
	Identity,
	Rotate90,
	Rotate180,
	Rotate270,
}

// videoScreenRotatedSize is the desktop's size for an image of width × height.
videoScreenRotatedSize :: proc(
	width, height: int,
	rotation: VideoScreenRotation,
) -> (
	desktopWidth, desktopHeight: int,
) {
	if rotation == .Rotate90 || rotation == .Rotate270 {
		return height, width
	}
	return width, height
}

// videoScreenRotateBGRA copies a 4-byte-per-pixel scan-out image (width × height) into dst in
// desktop orientation (videoScreenRotatedSize). Image pixel (x, y) goes to desktop pixel
// Rotate90: (W - 1 - y, x); Rotate180: (W - 1 - x, H - 1 - y); Rotate270: (y, H - 1 - x),
// W × H being the desktop's size.
videoScreenRotateBGRA :: proc(
	src: [^]u8,
	srcStride, width, height: int,
	dst: [^]u8,
	dstStride: int,
	rotation: VideoScreenRotation,
) {
	desktopWidth, desktopHeight := videoScreenRotatedSize(width, height, rotation)
	for y in 0 ..< height {
		row := ([^]u32)(src[y * srcStride:])
		switch rotation {
		case .Identity:
			mem.copy(dst[y * dstStride:], src[y * srcStride:], width * 4)
		case .Rotate90:
			column := desktopWidth - 1 - y
			for x in 0 ..< width {
				(^u32)(dst[x * dstStride + column * 4:])^ = row[x]
			}
		case .Rotate180:
			out := ([^]u32)(dst[(desktopHeight - 1 - y) * dstStride:])
			for x in 0 ..< width {
				out[desktopWidth - 1 - x] = row[x]
			}
		case .Rotate270:
			for x in 0 ..< width {
				(^u32)(dst[(desktopHeight - 1 - x) * dstStride + y * 4:])^ = row[x]
			}
		}
	}
}

// ── Mouse pointer ─────────────────────────────────────────────────

// DXGI_OUTDUPL_POINTER_SHAPE_TYPE.
VideoPointerShapeType :: enum {
	// 1 bit per pixel: an AND mask, then an XOR mask below it (height is twice the pointer's).
	Monochrome   = 1,
	// BGRA, blended with its alpha.
	Color        = 2,
	// BGRA where alpha 0 replaces the screen's pixel and 0xFF XORs it with the colour.
	MaskedColor  = 4,
}

// A pointer shape from IDXGIOutputDuplication::GetFramePointerShape, borrowed.
VideoPointerShape :: struct {
	type:   VideoPointerShapeType,
	width:  int,
	// As DXGI reports it: for Monochrome twice the drawn height.
	height: int,
	pitch:  int,
	data:   []u8,
}

// videoPointerShapeSize is how large the shape is drawn.
videoPointerShapeSize :: proc(shape: VideoPointerShape) -> (width, height: int) {
	if shape.type == .Monochrome {
		return shape.width, shape.height / 2
	}
	return shape.width, shape.height
}

// videoPointerShapeValid checks that data holds every row the shape says it has.
videoPointerShapeValid :: proc(shape: VideoPointerShape) -> bool {
	if shape.width <= 0 || shape.height <= 0 || shape.width > 1024 || shape.height > 2048 {
		return false
	}
	rowBytes := shape.width * 4
	switch shape.type {
	case .Monochrome:
		rowBytes = (shape.width + 7) / 8
		if shape.height % 2 != 0 {
			return false
		}
	case .Color, .MaskedColor:
	case:
		return false
	}
	return shape.pitch >= rowBytes && len(shape.data) >= (shape.height - 1) * shape.pitch + rowBytes
}

// The pixels a drawn pointer covered, so they can be put back when the pointer moves while the
// desktop does not.
VideoPointerOverlay :: struct {
	saved:  [dynamic]u8,
	rect:   VideoScreenRect,
	active: bool,
}

VideoPointerOverlay_destroy :: proc(overlay: ^VideoPointerOverlay) {
	delete(overlay.saved)
	overlay^ = {}
}

// VideoPointerOverlay_forget drops the saved pixels (the whole picture was replaced).
VideoPointerOverlay_forget :: proc(overlay: ^VideoPointerOverlay) {
	overlay.active = false
}

// VideoPointerOverlay_restore puts back what the last drawn pointer covered.
VideoPointerOverlay_restore :: proc(overlay: ^VideoPointerOverlay, image: [^]u8, stride: int) {
	if !overlay.active {
		return
	}
	rect := overlay.rect
	rowBytes := rect.width * 4
	for row in 0 ..< rect.height {
		mem.copy(
			image[(rect.y + row) * stride + rect.x * 4:],
			&overlay.saved[row * rowBytes],
			rowBytes,
		)
	}
	overlay.active = false
}

// videoPointerClip is the part of a width × height shape at (x, y) inside the picture.
@(private = "file")
videoPointerClip :: proc(
	x, y, width, height, imageWidth, imageHeight: int,
) -> (
	rect: VideoScreenRect,
	ok: bool,
) {
	left := max(x, 0)
	top := max(y, 0)
	right := min(x + width, imageWidth)
	bottom := min(y + height, imageHeight)
	if right <= left || bottom <= top {
		return {}, false
	}
	return {left, top, right - left, bottom - top}, true
}

// VideoPointerOverlay_draw draws shape with its top-left at (x, y) (DXGI's pointer position)
// into a BGRA or BGRx picture, clipped to it, after saving the pixels it covers. The picture's
// fourth byte is left as it was.
VideoPointerOverlay_draw :: proc(
	overlay: ^VideoPointerOverlay,
	image: [^]u8,
	stride, imageWidth, imageHeight: int,
	shape: VideoPointerShape,
	x, y: int,
) {
	VideoPointerOverlay_restore(overlay, image, stride)
	if !videoPointerShapeValid(shape) {
		return
	}
	shapeWidth, shapeHeight := videoPointerShapeSize(shape)
	rect, inside := videoPointerClip(x, y, shapeWidth, shapeHeight, imageWidth, imageHeight)
	if !inside {
		return
	}
	rowBytes := rect.width * 4
	resize(&overlay.saved, rect.height * rowBytes)
	for row in 0 ..< rect.height {
		mem.copy(
			&overlay.saved[row * rowBytes],
			image[(rect.y + row) * stride + rect.x * 4:],
			rowBytes,
		)
	}
	overlay.rect = rect
	overlay.active = true
	for row in 0 ..< rect.height {
		shapeY := rect.y + row - y
		pixels := image[(rect.y + row) * stride + rect.x * 4:]
		for column in 0 ..< rect.width {
			shapeX := rect.x + column - x
			pixel := pixels[column * 4:]
			switch shape.type {
			case .Monochrome:
				videoPointerMonochromePixel(shape, shapeX, shapeY, shapeHeight, pixel)
			case .Color:
				source := shape.data[shapeY * shape.pitch + shapeX * 4:]
				alpha := u32(source[3])
				for channel in 0 ..< 3 {
					blended := (u32(source[channel]) * alpha +
						u32(pixel[channel]) * (255 - alpha) +
						127) / 255
					pixel[channel] = u8(blended)
				}
			case .MaskedColor:
				source := shape.data[shapeY * shape.pitch + shapeX * 4:]
				if source[3] == 0 {
					pixel[0], pixel[1], pixel[2] = source[0], source[1], source[2]
				} else {
					pixel[0] ~= source[0]
					pixel[1] ~= source[1]
					pixel[2] ~= source[2]
				}
			}
		}
	}
}

// A monochrome pointer pixel: AND 0 XOR 0 black, AND 0 XOR 1 white, AND 1 XOR 0 the screen,
// AND 1 XOR 1 the screen inverted.
@(private = "file")
videoPointerMonochromePixel :: proc(
	shape: VideoPointerShape,
	x, y, drawnHeight: int,
	pixel: [^]u8,
) {
	mask := u8(0x80) >> uint(x % 8)
	andBit := shape.data[y * shape.pitch + x / 8] & mask != 0
	xorBit := shape.data[(y + drawnHeight) * shape.pitch + x / 8] & mask != 0
	switch {
	case !andBit && !xorBit:
		pixel[0], pixel[1], pixel[2] = 0, 0, 0
	case !andBit && xorBit:
		pixel[0], pixel[1], pixel[2] = 255, 255, 255
	case andBit && xorBit:
		pixel[0], pixel[1], pixel[2] = ~pixel[0], ~pixel[1], ~pixel[2]
	}
}
