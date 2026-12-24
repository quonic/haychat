package client

import "core:mem"
import "core:testing"
import "ui"
import SDL "vendor:sdl3"
import "vendor:sdl3/ttf"

// Text and what belongs to it on whole pixels (ui.wholePixel): drawn between two, letters lose
// rows, and what is scrolled by a fraction of a pixel wobbles. On SDL's software renderer, at the
// display scales people have.

@(private = "file")
PIXELS_W :: 300
@(private = "file")
PIXELS_H :: 200
@(private = "file")
PIXEL_SCALES := [?]f32{1, 1.25, 1.5, 1.75, 2}

@(private = "file")
Pixels :: [PIXELS_H][PIXELS_W]u32

@(private = "file")
PixelTest :: struct {
	surface:  ^SDL.Surface,
	renderer: ^SDL.Renderer,
	ctx:      ui.Context,
}

@(private = "file")
PixelTest_init :: proc(test: ^PixelTest) {
	assert(ttf.Init(), "expected SDL_ttf")
	test.surface = SDL.CreateSurface(PIXELS_W, PIXELS_H, .RGBA32)
	test.renderer = SDL.CreateSoftwareRenderer(test.surface)
	assert(test.renderer != nil, "expected a software renderer")
	fonts := ui.FontData{FONT_REGULAR, FONT_BOLD, FONT_ITALIC, FONT_EMOJI}
	assert(ui.init(&test.ctx, nil, test.renderer, fonts), "expected the UI context")
}

@(private = "file")
PixelTest_destroy :: proc(test: ^PixelTest) {
	ui.destroy(&test.ctx)
	SDL.DestroyRenderer(test.renderer)
	SDL.DestroySurface(test.surface)
	ttf.Quit()
}

// A frame of draw's at scale, as it comes out. arg is draw's.
@(private = "file")
PixelTest_draw :: proc(
	test: ^PixelTest,
	scale: f32,
	arg: ui.Vec2,
	draw: proc(ctx: ^ui.Context, arg: ui.Vec2),
) -> ^Pixels {
	ui.beginFrame(&test.ctx)
	assert(ui.setScale(&test.ctx, scale), "expected the fonts")
	ui.fillRect(&test.ctx, {0, 0, PIXELS_W, PIXELS_H}, {0, 0, 0, 255})
	draw(&test.ctx, arg)
	ui.endFrame(&test.ctx)
	assert(SDL.FlushRenderer(test.renderer), "expected the frame drawn")
	pixels := new(Pixels, context.temp_allocator)
	for &row, y in pixels {
		from := uintptr(test.surface.pixels) + uintptr(y * int(test.surface.pitch))
		mem.copy(&row, rawptr(from), size_of(row))
	}
	return pixels
}

// Whether moved is still, but by by pixels to the right and down, as far as both show it.
@(private = "file")
pixelsMoved :: proc(still, moved: ^Pixels, by: [2]int) -> bool {
	for y in max(0, by.y) ..< min(PIXELS_H, PIXELS_H + by.y) {
		for x in max(0, by.x) ..< min(PIXELS_W, PIXELS_W + by.x) {
			if moved[y][x] != still[y - by.y][x - by.x] {
				return false
			}
		}
	}
	return true
}

@(private = "file")
pixelsLit :: proc(pixels: ^Pixels) -> (count: int) {
	for row in pixels {
		for pixel in row {
			count += int(pixel != pixels[0][0])
		}
	}
	return
}

@(test)
testWholePixel :: proc(t: ^testing.T) {
	testing.expect_value(t, ui.wholePixel({3, -4}), ui.Vec2{3, -4})
	testing.expect_value(t, ui.wholePixel({3.49, 3.5}), ui.Vec2{3, 4})
	// Not away from zero, or two lines would come closer where the upper one leaves the window.
	testing.expect_value(t, ui.wholePixel({-0.5, -1.5}), ui.Vec2{0, -1})
}

// Letters, an emoji (drawn another way), a selection and a button's centred label look the same
// wherever between two pixels they are asked for.
@(test)
testTextIsDrawnOnWholePixels :: proc(t: ^testing.T) {
	test: PixelTest
	PixelTest_init(&test)
	defer PixelTest_destroy(&test)
	draw :: proc(ctx: ^ui.Context, at: ui.Vec2) {
		text := ui.textGet(ctx, 0, .Regular, "Settings gjpq 🦀 Ä")
		ui.fillTextRange(ctx, text, at, 2, 8, {0, 0, 200, 255})
		ui.drawText(ctx, text, at, {255, 255, 255, 255})
	}
	for scale in PIXEL_SCALES {
		still := PixelTest_draw(&test, scale, {20, 30}, draw)
		testing.expectf(t, pixelsLit(still) > 300, "expected text at scale %v", scale)
		for x in ([]f32{-0.5, -0.25, 0, 0.25, 0.5, 0.75}) {
			for y in ([]f32{-0.5, 0, 0.49, 0.5, 0.75}) {
				moved := PixelTest_draw(&test, scale, {20 + x, 30 + y}, draw)
				by := [2]int{x >= 0.5 ? 1 : 0, y >= 0.5 ? 1 : 0}
				same := pixelsMoved(still, moved, by)
				testing.expectf(t, same, "scale %v: the text differs at %v, %v", scale, x, y)
			}
		}
	}

	// One pixel more height moves a label by half a pixel.
	button :: proc(ctx: ^ui.Context, size: ui.Vec2) {
		ui.label(ctx, {20, 30, size.x, size.y}, "Export", {255, 255, 255, 255}, .Bold, .Center)
	}
	for scale in PIXEL_SCALES {
		even := PixelTest_draw(&test, scale, {200, 60}, button)
		odd := PixelTest_draw(&test, scale, {201, 61}, button)
		more := PixelTest_draw(&test, scale, {202, 62}, button)
		testing.expectf(t, pixelsMoved(even, more, {1, 1}), "scale %v: a pixel", scale)
		same := pixelsMoved(even, odd, {0, 0}) || pixelsMoved(even, odd, {1, 1})
		same ||= pixelsMoved(even, odd, {1, 0}) || pixelsMoved(even, odd, {0, 1})
		testing.expectf(t, same, "scale %v: the centred label differs by half a pixel", scale)
	}
}

// The selection, the caret and the text of an input stay together between two pixels.
@(test)
testTextInputIsDrawnOnWholePixels :: proc(t: ^testing.T) {
	test: PixelTest
	PixelTest_init(&test)
	defer PixelTest_destroy(&test)
	@(thread_local)
	buffer: [dynamic]u8
	buffer = make([dynamic]u8, 0, 32)
	defer delete(buffer)
	append(&buffer, "Settings gjpq")
	draw :: proc(ctx: ^ui.Context, at: ui.Vec2) {
		id := ui.idOf("pixels")
		ctx.focus, ctx.editOwner = id, id
		ctx.edit = {caret = 9, anchor = 2}
		ctx.caretBlinkStartMS = ctx.nowMS
		// Its frame is cut off: round corners may well lie between two pixels.
		border := ui.dp(ctx, ctx.theme.cornerRadius + 1)
		h := ui.textInputHeight(ctx, id, buffer[:], 200)
		inside := ui.wholePixel(at) + border
		ui.pushClip(ctx, {inside.x, inside.y, 200 - border * 2, h - border * 2})
		_ = ui.textInput(ctx, id, {at.x, at.y, 200, h}, &buffer, "", 32)
		ui.popClip(ctx)
	}
	for scale in PIXEL_SCALES {
		still := PixelTest_draw(&test, scale, {20, 30}, draw)
		testing.expectf(t, pixelsLit(still) > 300, "expected an input at scale %v", scale)
		for by in ([]f32{0.25, 0.5, 0.75}) {
			moved := PixelTest_draw(&test, scale, {20 + by, 30 + by}, draw)
			whole := by >= 0.5 ? 1 : 0
			same := pixelsMoved(still, moved, {whole, whole})
			testing.expectf(t, same, "scale %v: the input differs at %v", scale, by)
		}
	}
}

// Scrolled by fractions of a pixel, as a touchpad does, everything moves together: rows that lie
// on a whole pixel and rows that lie on a half one never change their distance.
@(test)
testScrollingMovesByWholePixels :: proc(t: ^testing.T) {
	test: PixelTest
	PixelTest_init(&test)
	defer PixelTest_destroy(&test)
	draw :: proc(ctx: ^ui.Context, notches: ui.Vec2) {
		id := ui.idOf("pixels-scroll")
		area := ui.Rect{0, 0, PIXELS_W - 20, PIXELS_H}
		ctx.input.mousePos = {100, 100}
		ctx.input.mouseInWindow = true
		ctx.input.wheel.y = -notches.y
		offset := ui.scrollBegin(ctx, id, {0, 0, PIXELS_W, PIXELS_H}, 2000)
		for index in 0 ..< 60 {
			y := f32(index) * 30 - offset + f32(index % 4) * 0.25
			ui.label(ctx, {10, y, area.w, 24}, "Settings gjpq", {255, 255, 255, 255})
		}
		ui.scrollEnd(ctx, id, {0, 0, PIXELS_W, PIXELS_H})
		// The scrollbar moves by itself.
		ui.fillRect(ctx, {area.w, 0, 20, PIXELS_H}, {0, 0, 0, 255})
	}
	last := PixelTest_draw(&test, 1, {}, draw)
	moves := 0
	for step in 0 ..< 60 {
		next := PixelTest_draw(&test, 1, {0, 0.007}, draw)
		stays, moved := pixelsMoved(last, next, {0, 0}), pixelsMoved(last, next, {0, -1})
		testing.expectf(t, stays || moved, "step %d: rows moved by different distances", step)
		moves += int(moved && !stays)
		last = next
	}
	testing.expectf(t, moves > 10 && moves < 50, "expected less than a pixel a step: %d", moves)
}
